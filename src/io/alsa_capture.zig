//! The modulator input of the standalone engine on ALSA (#451): the first
//! input of the interface the engine plays on, read period by period
//! beside the playback, only when the engine was started with
//! `--modulator-input`.
//!
//! Only then: the measuring rig records the UR22's inputs with arecord, and
//! a capture the engine held would take the device from it (and the
//! running capture keeps its clock, #538).
//!
//! The capture is opened on the same card with the playback's rate, period
//! and sample format, and linked to it: the two start and stop together, so
//! a period read is the period played. It is read without blocking; what
//! is not there yet is silence, and counted.

const std = @import("std");
const alsa = @import("alsa.zig");

const snd_pcm_t = alsa.snd_pcm_t;
const snd_pcm_hw_params_t = alsa.snd_pcm_hw_params_t;
const snd_pcm_uframes_t = alsa.snd_pcm_uframes_t;
const snd_pcm_sframes_t = alsa.snd_pcm_sframes_t;

const SND_PCM_STREAM_CAPTURE: c_int = 1;
const SND_PCM_NONBLOCK: c_int = 1;
const EAGAIN: c_long = 11;

extern "asound" fn snd_pcm_open(pcm: *?*snd_pcm_t, name: [*:0]const u8, stream: c_int, mode: c_int) c_int;
extern "asound" fn snd_pcm_close(pcm: *snd_pcm_t) c_int;
extern "asound" fn snd_pcm_link(a: *snd_pcm_t, b: *snd_pcm_t) c_int;
extern "asound" fn snd_pcm_readi(pcm: *snd_pcm_t, buffer: [*]u8, size: snd_pcm_uframes_t) snd_pcm_sframes_t;
extern "asound" fn snd_pcm_recover(pcm: *snd_pcm_t, err: c_int, silent: c_int) c_int;
extern "asound" fn snd_pcm_prepare(pcm: *snd_pcm_t) c_int;
extern "asound" fn snd_pcm_hw_params_malloc(ptr: *?*snd_pcm_hw_params_t) c_int;
extern "asound" fn snd_pcm_hw_params_free(obj: *snd_pcm_hw_params_t) void;
extern "asound" fn snd_pcm_hw_params_any(pcm: *snd_pcm_t, params: *snd_pcm_hw_params_t) c_int;
extern "asound" fn snd_pcm_hw_params_set_access(pcm: *snd_pcm_t, params: *snd_pcm_hw_params_t, access: c_int) c_int;
extern "asound" fn snd_pcm_hw_params_set_format(pcm: *snd_pcm_t, params: *snd_pcm_hw_params_t, format: c_int) c_int;
extern "asound" fn snd_pcm_hw_params_set_channels(pcm: *snd_pcm_t, params: *snd_pcm_hw_params_t, val: c_uint) c_int;
extern "asound" fn snd_pcm_hw_params_set_rate(pcm: *snd_pcm_t, params: *snd_pcm_hw_params_t, val: c_uint, dir: c_int) c_int;
extern "asound" fn snd_pcm_hw_params_set_period_size(pcm: *snd_pcm_t, params: *snd_pcm_hw_params_t, val: snd_pcm_uframes_t, dir: c_int) c_int;
extern "asound" fn snd_pcm_hw_params_set_buffer_size_near(pcm: *snd_pcm_t, params: *snd_pcm_hw_params_t, val: *snd_pcm_uframes_t) c_int;
extern "asound" fn snd_pcm_hw_params(pcm: *snd_pcm_t, params: *snd_pcm_hw_params_t) c_int;

/// The sample formats the playback may run in, as alsa.zig names them.
pub const Format = enum { float_le, s32_le, s24_3le };

fn alsa_format(format: Format) c_int {
    return switch (format) {
        .float_le => alsa.SND_PCM_FORMAT_FLOAT_LE,
        .s32_le => alsa.SND_PCM_FORMAT_S32_LE,
        .s24_3le => alsa.SND_PCM_FORMAT_S24_3LE,
    };
}

fn bytes_per_sample(format: Format) usize {
    return switch (format) {
        .float_le, .s32_le => 4,
        .s24_3le => 3,
    };
}

/// Off by default: `--modulator-input` sets it before the device opens.
pub var wanted: bool = false;

pub const Capture = struct {
    pcm: *snd_pcm_t,
    format: Format,
    /// The interleaved stereo period as it came, and its first channel.
    raw: [alsa.MAX_PERIOD * 2 * 4]u8 = undefined,
    first: [alsa.MAX_PERIOD]f32 = [_]f32{0.0} ** alsa.MAX_PERIOD,
    /// Periods that were not there in time, or broke and were recovered.
    missed: u64 = 0,

    /// The capture of card `name` beside `playback`, in its rate, period
    /// and format; null (and why, printed) where the card cannot.
    pub fn open(name: [*:0]const u8, playback: *snd_pcm_t, rate: u32, period: u32, buffer: u32, format: Format) ?Capture {
        var pcm_ptr: ?*snd_pcm_t = null;
        if (snd_pcm_open(&pcm_ptr, name, SND_PCM_STREAM_CAPTURE, SND_PCM_NONBLOCK) < 0) {
            std.debug.print("modulator input: {s} has no capture (or it is in use)\n", .{name});
            return null;
        }
        const pcm = pcm_ptr orelse return null;
        if (!configure(pcm, rate, period, buffer, format)) {
            std.debug.print("modulator input: the capture of {s} does not take {d} Hz, {d} frames, {s}\n", .{ name, rate, period, @tagName(format) });
            _ = snd_pcm_close(pcm);
            return null;
        }
        if (snd_pcm_link(playback, pcm) < 0) {
            std.debug.print("modulator input: the capture of {s} cannot be linked to the playback\n", .{name});
            _ = snd_pcm_close(pcm);
            return null;
        }
        std.debug.print("modulator input: the first input of {s}, {d} Hz, {d} frames\n", .{ name, rate, period });
        return .{ .pcm = pcm, .format = format };
    }

    fn configure(pcm: *snd_pcm_t, rate: u32, period: u32, buffer: u32, format: Format) bool {
        var hw: ?*snd_pcm_hw_params_t = null;
        if (snd_pcm_hw_params_malloc(&hw) < 0) return false;
        const hw_p = hw orelse return false;
        defer snd_pcm_hw_params_free(hw_p);
        if (snd_pcm_hw_params_any(pcm, hw_p) < 0) return false;
        if (snd_pcm_hw_params_set_access(pcm, hw_p, alsa.SND_PCM_ACCESS_RW_INTERLEAVED) < 0) return false;
        if (snd_pcm_hw_params_set_format(pcm, hw_p, alsa_format(format)) < 0) return false;
        if (snd_pcm_hw_params_set_channels(pcm, hw_p, 2) < 0) return false;
        if (snd_pcm_hw_params_set_rate(pcm, hw_p, rate, 0) < 0) return false;
        if (snd_pcm_hw_params_set_period_size(pcm, hw_p, period, 0) < 0) return false;
        var buf: snd_pcm_uframes_t = buffer;
        if (snd_pcm_hw_params_set_buffer_size_near(pcm, hw_p, &buf) < 0) return false;
        return snd_pcm_hw_params(pcm, hw_p) >= 0;
    }

    /// The first input of the next `frames`, without waiting: what is not
    /// there yet is silence.
    pub fn read(self: *Capture, frames: u32) []const f32 {
        const n: usize = @min(frames, alsa.MAX_PERIOD);
        const got = snd_pcm_readi(self.pcm, &self.raw, n);
        if (got < 0) {
            if (got != -EAGAIN) _ = snd_pcm_recover(self.pcm, @intCast(got), 1);
            self.missed += 1;
            @memset(self.first[0..n], 0.0);
            return self.first[0..n];
        }
        const have: usize = @intCast(got);
        decode_first(self.format, self.raw[0 .. have * 2 * bytes_per_sample(self.format)], self.first[0..have]);
        if (have < n) {
            self.missed += 1;
            @memset(self.first[have..n], 0.0);
        }
        return self.first[0..n];
    }

    pub fn close(self: *Capture) void {
        _ = snd_pcm_close(self.pcm);
    }
};

/// The first channel of interleaved stereo `raw` in `format`, as floats.
pub fn decode_first(format: Format, raw: []const u8, out: []f32) void {
    const width = bytes_per_sample(format);
    for (out, 0..) |*v, i| {
        const p = raw[i * 2 * width ..];
        v.* = switch (format) {
            .float_le => @bitCast(std.mem.readInt(u32, p[0..4], .little)),
            .s32_le => @as(f32, @floatFromInt(std.mem.readInt(i32, p[0..4], .little))) / 2147483648.0,
            .s24_3le => @as(f32, @floatFromInt(std.mem.readInt(i24, p[0..3], .little))) / 8388608.0,
        };
    }
}

test "modulator input: the first channel of what the interface gives, in each of its formats" {
    var raw: [2 * 2 * 4]u8 = undefined;
    var out: [2]f32 = undefined;
    // float: 0.5 | -0.25 on the first channel, 9 on the second (ignored)
    std.mem.writeInt(u32, raw[0..4], @bitCast(@as(f32, 0.5)), .little);
    std.mem.writeInt(u32, raw[4..8], @bitCast(@as(f32, 9.0)), .little);
    std.mem.writeInt(u32, raw[8..12], @bitCast(@as(f32, -0.25)), .little);
    decode_first(.float_le, &raw, &out);
    try std.testing.expectEqual(@as(f32, 0.5), out[0]);
    try std.testing.expectEqual(@as(f32, -0.25), out[1]);
    std.mem.writeInt(i32, raw[0..4], 1 << 30, .little);
    std.mem.writeInt(i32, raw[8..12], -(1 << 29), .little);
    decode_first(.s32_le, &raw, &out);
    try std.testing.expectEqual(@as(f32, 0.5), out[0]);
    try std.testing.expectEqual(@as(f32, -0.25), out[1]);
    std.mem.writeInt(i24, raw[0..3], 1 << 22, .little);
    std.mem.writeInt(i24, raw[6..9], -(1 << 21), .little);
    decode_first(.s24_3le, &raw, &out);
    try std.testing.expectEqual(@as(f32, 0.5), out[0]);
    try std.testing.expectEqual(@as(f32, -0.25), out[1]);
}
