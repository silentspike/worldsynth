//! The modulator input (#451): what the vocoders hear, one mono buffer a
//! block, read by every layer's vocoder and written by nothing else.
//!
//! Where it comes from, the first that is there:
//! 1. a sound file, for measurements (`audio_in_file <path>` over the
//!    WebSocket), played from its start and over again;
//! 2. what comes in live: the plugin's sidechain port, or in the standalone
//!    engine the first input of the interface when it was started with
//!    `--modulator-input`;
//! 3. silence.
//!
//! A file is read and decoded off the audio thread, into memory of its own
//! (the page allocator, safe from any thread), and handed over by one atomic
//! pointer; the audio thread only reads it.
//! The clip it replaces is freed by the next load, once the audio thread
//! has been seen to play the new one (or has not run at all since).

const std = @import("std");
const builtin = @import("builtin");
const handoff = @import("handoff.zig");

/// Where clips live: any thread may load one, and the engine frees them.
const clip_allocator = std.heap.page_allocator;

pub const BLOCK_SIZE: usize = @import("../dsp/utilities/block.zig").SIZE;

/// +120 dBFS: no signal, a fault of who sends it. The vocoders square and
/// sum what they hear and keep the sums; its square over a thousand samples
/// still fits single precision by far.
const LOUDEST: f32 = 1e6;

/// Samples that are no number, infinite or beyond LOUDEST to silence. One of
/// them stays in the filters and the sums of a vocoder for good: it would be
/// silent until its mix goes to zero.
pub fn only_sound(samples: []f32) void {
    for (samples) |*x| {
        // Not a number compares false as well.
        x.* = if (@abs(x.*) <= LOUDEST) x.* else 0.0;
    }
}

/// A decoded sound file, mono, at the rate it was recorded at.
pub const Clip = struct {
    samples: []f32,
    rate: u32,
};

pub const AudioIn = struct {
    /// What the vocoders read for this block; `live` says whether it holds
    /// a signal (a file or an input) or the silence of none.
    block: [BLOCK_SIZE]f32 = [_]f32{0.0} ** BLOCK_SIZE,
    live: bool = false,

    /// The file to play, set off the audio thread (handoff.zig).
    clip: handoff.Handoff(Clip, free_clip) = .{},
    /// The audio thread's own: the clip it played in the last block, and
    /// where it is in it.
    played: ?*Clip = null,
    position: usize = 0,

    /// The audio thread, at the start of a block of `frames`: the file if
    /// one is set, else the live input (`left`/`right` null where there is
    /// none, a mono input as `left` alone), else silence.
    pub fn take(self: *AudioIn, left: ?[]const f32, right: ?[]const f32, frames: usize) void {
        std.debug.assert(frames <= BLOCK_SIZE);
        const clip = self.clip.take();
        if (clip != self.played) {
            self.played = clip;
            self.position = 0;
        }
        if (clip) |c| {
            if (c.samples.len > 0) {
                for (self.block[0..frames]) |*out| {
                    out.* = c.samples[self.position];
                    self.position += 1;
                    if (self.position == c.samples.len) self.position = 0;
                }
                only_sound(self.block[0..frames]);
                self.live = true;
                return;
            }
        }
        if (left) |l| {
            if (right) |r| {
                for (self.block[0..frames], l[0..frames], r[0..frames]) |*out, a, b| out.* = 0.5 * (a + b);
            } else {
                @memcpy(self.block[0..frames], l[0..frames]);
            }
            only_sound(self.block[0..frames]);
            self.live = true;
            return;
        }
        if (self.live) @memset(&self.block, 0.0);
        self.live = false;
    }

    /// The samples of this block (the first `frames` of `block`).
    pub fn samples(self: *const AudioIn, frames: usize) []const f32 {
        return self.block[0..frames];
    }

    /// Off the audio thread: the WAV file at `path` from now on, played
    /// over again (null: no file).
    pub fn set_file(self: *AudioIn, path: ?[]const u8, rate: u32) LoadError!void {
        const clip = if (path) |p| try load_wav(clip_allocator, p, rate) else null;
        self.set_clip(clip_allocator, clip);
    }

    /// Off the audio thread: play `clip` from now on (null: no file). It is
    /// owned by `allocator` from here on.
    pub fn set_clip(self: *AudioIn, allocator: std.mem.Allocator, clip: ?*Clip) void {
        self.clip.set(allocator, clip);
    }

    /// Off the audio thread, when the engine goes: everything it holds.
    pub fn deinit(self: *AudioIn, allocator: std.mem.Allocator) void {
        self.clip.deinit(allocator);
    }
};

pub fn free_clip(allocator: std.mem.Allocator, clip: *Clip) void {
    allocator.free(clip.samples);
    allocator.destroy(clip);
}

pub const LoadError = error{
    NotWave,
    UnsupportedFormat,
    WrongRate,
    Empty,
} || std.mem.Allocator.Error || std.fs.File.OpenError || std.fs.File.ReadError;

/// The longest file taken: ten minutes at 48 kHz, mono.
const MAX_SAMPLES: usize = 10 * 60 * 48_000;

/// Off the audio thread: a WAV file (PCM of 16 or 24 bits, or 32-bit
/// float; any number of channels, summed to mono), decoded. With a `rate`
/// only a file at that rate (the modulator plays it as it is); null takes
/// any (the sample engine plays it at its pitch).
pub fn load_wav(allocator: std.mem.Allocator, path: []const u8, rate: ?u32) LoadError!*Clip {
    // Looked at before it is opened: a preset or a state names the path, and
    // opening a pipe waits until somebody writes to it.
    const there = std.fs.cwd().statFile(path) catch |err| return switch (err) {
        error.FileNotFound, error.AccessDenied => |e| e,
        else => error.NotWave,
    };
    if (there.kind != .file) return error.NotWave;
    const file = try std.fs.cwd().openFile(path, .{});
    defer file.close();
    const size = (file.stat() catch return error.NotWave).size;
    if (size < 44 or size > 64 * 1024 * 1024 * 16) return error.NotWave;
    const bytes = try allocator.alloc(u8, @intCast(size));
    defer allocator.free(bytes);
    const got = try file.readAll(bytes);
    return decode_wav(allocator, bytes[0..got], rate);
}

pub fn decode_wav(allocator: std.mem.Allocator, bytes: []const u8, rate: ?u32) LoadError!*Clip {
    if (bytes.len < 12 or !std.mem.eql(u8, bytes[0..4], "RIFF") or !std.mem.eql(u8, bytes[8..12], "WAVE")) return error.NotWave;
    var at: usize = 12;
    var format: u16 = 0;
    var channels: u16 = 0;
    var file_rate: u32 = 0;
    var bits: u16 = 0;
    var data: ?[]const u8 = null;
    while (at + 8 <= bytes.len) {
        const id = bytes[at..][0..4];
        const len = std.mem.readInt(u32, bytes[at + 4 ..][0..4], .little);
        const body_start = at + 8;
        const body_end = @min(bytes.len, body_start + len);
        const body = bytes[body_start..body_end];
        if (std.mem.eql(u8, id, "fmt ")) {
            if (body.len < 16) return error.NotWave;
            format = std.mem.readInt(u16, body[0..2], .little);
            channels = std.mem.readInt(u16, body[2..4], .little);
            file_rate = std.mem.readInt(u32, body[4..8], .little);
            bits = std.mem.readInt(u16, body[14..16], .little);
            // WAVE_FORMAT_EXTENSIBLE: the format is in the sub-format GUID.
            if (format == 0xFFFE and body.len >= 26) format = std.mem.readInt(u16, body[24..26], .little);
        } else if (std.mem.eql(u8, id, "data")) {
            data = body;
        }
        at = body_start + len + (len & 1);
    }
    const raw = data orelse return error.NotWave;
    if (channels == 0 or file_rate == 0) return error.NotWave;
    if (rate) |wanted| if (file_rate != wanted) return error.WrongRate;
    const width: usize = switch (format) {
        1 => switch (bits) {
            16 => 2,
            24 => 3,
            else => return error.UnsupportedFormat,
        },
        3 => if (bits == 32) 4 else return error.UnsupportedFormat,
        else => return error.UnsupportedFormat,
    };
    const frame_bytes = width * channels;
    const frames = @min(raw.len / frame_bytes, MAX_SAMPLES);
    if (frames == 0) return error.Empty;
    const out = try allocator.alloc(f32, frames);
    errdefer allocator.free(out);
    const scale: f32 = 1.0 / @as(f32, @floatFromInt(channels));
    for (out, 0..) |*sample, frame| {
        var sum: f32 = 0.0;
        for (0..channels) |ch| {
            const p = raw[frame * frame_bytes + ch * width ..];
            sum += switch (width) {
                2 => @as(f32, @floatFromInt(std.mem.readInt(i16, p[0..2], .little))) / 32768.0,
                3 => @as(f32, @floatFromInt(std.mem.readInt(i24, p[0..3], .little))) / 8388608.0,
                else => @bitCast(std.mem.readInt(u32, p[0..4], .little)),
            };
        }
        // A file is a measurement's input: what is not a number is silence.
        sample.* = if (std.math.isFinite(sum)) sum * scale else 0.0;
    }
    const clip = try allocator.create(Clip);
    clip.* = .{ .samples = out, .rate = file_rate };
    return clip;
}

// ── Tests ─────────────────────────────────────────────────────────────

const testing = std.testing;

fn wav_bytes(allocator: std.mem.Allocator, format: u16, bits: u16, channels: u16, rate: u32, frames: []const []const f32) ![]u8 {
    const width: usize = bits / 8;
    const data_len = frames.len * channels * width;
    var out = try allocator.alloc(u8, 44 + data_len);
    @memcpy(out[0..4], "RIFF");
    std.mem.writeInt(u32, out[4..8], @intCast(36 + data_len), .little);
    @memcpy(out[8..16], "WAVEfmt ");
    std.mem.writeInt(u32, out[16..20], 16, .little);
    std.mem.writeInt(u16, out[20..22], format, .little);
    std.mem.writeInt(u16, out[22..24], channels, .little);
    std.mem.writeInt(u32, out[24..28], rate, .little);
    std.mem.writeInt(u32, out[28..32], @intCast(rate * channels * width), .little);
    std.mem.writeInt(u16, out[32..34], @intCast(channels * width), .little);
    std.mem.writeInt(u16, out[34..36], bits, .little);
    @memcpy(out[36..40], "data");
    std.mem.writeInt(u32, out[40..44], @intCast(data_len), .little);
    var at: usize = 44;
    for (frames) |frame| {
        for (frame) |v| {
            switch (bits) {
                16 => std.mem.writeInt(i16, out[at..][0..2], @intFromFloat(v * 32767.0), .little),
                24 => std.mem.writeInt(i24, out[at..][0..3], @intFromFloat(v * 8388607.0), .little),
                else => std.mem.writeInt(u32, out[at..][0..4], @bitCast(v), .little),
            }
            at += width;
        }
    }
    return out;
}

test "audio in: a WAV of 16, 24 or 32-bit float, any channels, is decoded to mono at its rate" {
    const a = testing.allocator;
    const frames = [_][]const f32{ &.{ 0.5, -0.5 }, &.{ 0.25, 0.25 }, &.{ -1.0, 0.0 } };
    for ([_][2]u16{ .{ 1, 16 }, .{ 1, 24 }, .{ 3, 32 } }) |fb| {
        const bytes = try wav_bytes(a, fb[0], fb[1], 2, 48_000, &frames);
        defer a.free(bytes);
        const clip = try decode_wav(a, bytes, 48_000);
        defer free_clip(a, clip);
        try testing.expectEqual(@as(usize, 3), clip.samples.len);
        try testing.expectApproxEqAbs(@as(f32, 0.0), clip.samples[0], 1e-4);
        try testing.expectApproxEqAbs(@as(f32, 0.25), clip.samples[1], 1e-4);
        try testing.expectApproxEqAbs(@as(f32, -0.5), clip.samples[2], 1e-4);
    }
    // Another rate is refused, not resampled unheard.
    const bytes = try wav_bytes(a, 1, 16, 1, 44_100, &.{&.{0.1}});
    defer a.free(bytes);
    try testing.expectError(error.WrongRate, decode_wav(a, bytes, 48_000));
    try testing.expectError(error.NotWave, decode_wav(a, "RIFF....WAVX", 48_000));
}

test "audio in: a file comes before the live input, the live input before silence; a file plays over again" {
    const a = testing.allocator;
    var in = AudioIn{};
    defer in.deinit(a);
    const live_l = [_]f32{0.4} ** BLOCK_SIZE;
    const live_r = [_]f32{0.2} ** BLOCK_SIZE;
    // Nothing: silence, not live.
    in.take(null, null, BLOCK_SIZE);
    try testing.expect(!in.live);
    try testing.expectEqual(@as(f32, 0.0), in.block[5]);
    // Live, stereo: the mean; mono: as it is.
    in.take(&live_l, &live_r, BLOCK_SIZE);
    try testing.expect(in.live);
    try testing.expectApproxEqAbs(@as(f32, 0.3), in.block[5], 1e-7);
    in.take(&live_l, null, 64);
    try testing.expectEqual(@as(f32, 0.4), in.block[5]);
    // A file of 200 samples: it wins over the live input and starts again after its end.
    const clip = try a.create(Clip);
    clip.* = .{ .samples = try a.alloc(f32, 200), .rate = 48_000 };
    for (clip.samples, 0..) |*s, i| s.* = @floatFromInt(i);
    in.set_clip(a, clip);
    in.take(&live_l, &live_r, BLOCK_SIZE);
    try testing.expectEqual(@as(f32, 0.0), in.block[0]);
    try testing.expectEqual(@as(f32, 127.0), in.block[127]);
    in.take(&live_l, &live_r, BLOCK_SIZE);
    try testing.expectEqual(@as(f32, 199.0), in.block[71]);
    try testing.expectEqual(@as(f32, 0.0), in.block[72]);
    // No file: the live input again; then nothing: silence.
    in.set_clip(a, null);
    in.take(&live_l, &live_r, BLOCK_SIZE);
    try testing.expectApproxEqAbs(@as(f32, 0.3), in.block[0], 1e-7);
    in.take(null, null, BLOCK_SIZE);
    try testing.expect(!in.live);
    try testing.expectEqual(@as(f32, 0.0), in.block[0]);
}

test "audio in: what is no number, infinite or beyond +120 dBFS is silence, from the input and from a file" {
    const a = testing.allocator;
    var in = AudioIn{};
    defer in.deinit(a);
    const faults = [_]f32{ std.math.nan(f32), std.math.inf(f32), -std.math.inf(f32), 1e30, -1e30 };
    var live = [_]f32{0.4} ** BLOCK_SIZE;
    @memcpy(live[10..][0..faults.len], &faults);
    const good = [_]f32{0.4} ** BLOCK_SIZE;
    const clip = try a.create(Clip);
    clip.* = .{ .samples = try a.dupe(f32, &live), .rate = 48_000 };
    for (0..3) |from| {
        switch (from) {
            0 => in.take(&live, null, BLOCK_SIZE),
            1 => in.take(&good, &live, BLOCK_SIZE),
            else => {
                in.set_clip(a, clip);
                in.take(null, null, BLOCK_SIZE);
            },
        }
        for (in.block, 0..) |x, i| {
            const fault = i >= 10 and i < 10 + faults.len;
            try testing.expectEqual(@as(f32, if (fault) 0.0 else 0.4), x);
        }
    }
}

test "audio in: a replaced clip is freed once the audio thread plays another (no leak, no use after free)" {
    // The testing allocator reports a leak and a double free at the end.
    const a = testing.allocator;
    var in = AudioIn{};
    defer in.deinit(a);
    for (0..5) |n| {
        const clip = try a.create(Clip);
        clip.* = .{ .samples = try a.alloc(f32, 10 + n), .rate = 48_000 };
        @memset(clip.samples, @floatFromInt(n));
        in.set_clip(a, clip);
        in.take(null, null, 8);
        try testing.expectEqual(@as(f32, @floatFromInt(n)), in.block[0]);
    }
}

test "audio in: what is no ordinary file is refused, and a pipe is not waited for" {
    const linux = std.os.linux;
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try std.testing.expectEqual(@as(usize, 0), linux.mknodat(tmp.dir.fd, "pipe.wav", linux.S.IFIFO | 0o600, 0));
    try tmp.dir.makeDir("folder.wav");
    try tmp.dir.symLink("pipe.wav", "link.wav", .{});
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = try tmp.dir.realpath(".", &dir_buf);
    // A loader that waits at the pipe is let go after a second, so that the
    // test fails and does not hang.
    const Helper = struct {
        done: std.Thread.ResetEvent = .{},
        waited: bool = false,

        fn run(self: *@This(), at: std.fs.Dir) void {
            self.done.timedWait(std.time.ns_per_s) catch {
                self.waited = true;
                const pipe = at.openFile("pipe.wav", .{ .mode = .read_write }) catch return;
                defer pipe.close();
                self.done.wait();
            };
        }
    };
    for ([_][]const u8{ "pipe.wav", "link.wav", "folder.wav" }) |name| {
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const path = try std.fmt.bufPrint(&buf, "{s}/{s}", .{ dir, name });
        var helper = Helper{};
        const thread = try std.Thread.spawn(.{}, Helper.run, .{ &helper, tmp.dir });
        const got = load_wav(std.testing.allocator, path, null);
        helper.done.set();
        thread.join();
        try std.testing.expectError(error.NotWave, got);
        try std.testing.expect(!helper.waited);
    }
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    try std.testing.expectError(error.FileNotFound, load_wav(std.testing.allocator, try std.fmt.bufPrint(&buf, "{s}/gone.wav", .{dir}), null));
}
