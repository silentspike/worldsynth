//! What the UI's meters and scopes are fed from (#524).
//!
//! The standalone engine computes them in its monitor thread from a ring
//! the audio callback fills (main.zig). A plugin has no such thread and no
//! globals of one: each instance has a MeterFeed. The host's audio thread
//! copies each block into its ring (no lock, no heap), and a thread of the
//! instance turns the ring, every 50 ms, into what the WebSocket server
//! sends: levels and peaks of the interval, the last 512 samples, the
//! spectrum of the last 1024.
const std = @import("std");
const ctl_socket = @import("ctl_socket.zig");
const stereo_meter = @import("stereo_meter.zig");

pub const RING: usize = 8192; // a power of two, more than one interval at 192 kHz in blocks
const MASK: usize = RING - 1;
pub const INTERVAL_MS: u64 = 50;

/// The spectrum the UI shows: 512 bins of the last 1024 samples, Hann
/// windowed, as peak amplitudes. A sine of amplitude A on a bin reads A
/// (a full-scale sine 0 dBFS): the window's coherent gain (0.5) and the
/// half of the energy in the negative bins are made up for. Divided by N
/// alone it read A / 4, every peak 12 dB low (#539).
pub fn displaySpectrum(samples: *const [1024]f32, out: *[512]f32) void {
    var fft_re: [1024]f32 = undefined;
    var fft_im: [1024]f32 = [_]f32{0.0} ** 1024;
    for (samples, 0..) |x, i| {
        // Hann window: 0.5 * (1 - cos(2*pi*n/N))
        const fi: f32 = @floatFromInt(i);
        fft_re[i] = x * 0.5 * (1.0 - @cos(2.0 * std.math.pi * fi / 1024.0));
    }

    // In-place Radix-2 DIT FFT
    // Bit-reversal permutation
    var j: u32 = 0;
    for (0..1024) |ii| {
        const i_u32: u32 = @intCast(ii);
        if (i_u32 < j) {
            std.mem.swap(f32, &fft_re[i_u32], &fft_re[j]);
            std.mem.swap(f32, &fft_im[i_u32], &fft_im[j]);
        }
        var m: u32 = 512;
        while (m >= 1 and j >= m) {
            j -= m;
            m >>= 1;
        }
        j += m;
    }

    // Butterfly stages
    var stage: u32 = 1;
    while (stage < 1024) : (stage <<= 1) {
        const angle: f32 = -std.math.pi / @as(f32, @floatFromInt(stage));
        const wr: f32 = @cos(angle);
        const wi: f32 = @sin(angle);
        var k: u32 = 0;
        while (k < 1024) : (k += stage * 2) {
            var tw_r: f32 = 1.0;
            var tw_i: f32 = 0.0;
            for (0..stage) |s| {
                const s_u32: u32 = @intCast(s);
                const idx1 = k + s_u32;
                const idx2 = idx1 + stage;
                const t_r = tw_r * fft_re[idx2] - tw_i * fft_im[idx2];
                const t_i = tw_r * fft_im[idx2] + tw_i * fft_re[idx2];
                fft_re[idx2] = fft_re[idx1] - t_r;
                fft_im[idx2] = fft_im[idx1] - t_i;
                fft_re[idx1] = fft_re[idx1] + t_r;
                fft_im[idx1] = fft_im[idx1] + t_i;
                const new_tw_r = tw_r * wr - tw_i * wi;
                tw_i = tw_r * wi + tw_i * wr;
                tw_r = new_tw_r;
            }
        }
    }

    // One-sided amplitude: 2 / (N * coherent gain 0.5).
    const fft_scale: f32 = 4.0 / 1024.0;
    for (out, 0..) |*bin, i| {
        const re = fft_re[i] * fft_scale;
        const im = fft_im[i] * fft_scale;
        bin.* = @sqrt(re * re + im * im);
    }
}

pub const MeterFeed = struct {
    ring_l: [RING]f32 = [_]f32{0.0} ** RING,
    ring_r: [RING]f32 = [_]f32{0.0} ** RING,
    /// Samples written by the audio thread (wraps).
    head: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
    read_pos: usize = 0,

    // What MeteringSource points to (scaled as in main.zig: * 10000).
    peak_l: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    peak_r: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    rms: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    level_l: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    level_r: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    dc_offset: std.atomic.Value(i32) = std.atomic.Value(i32).init(0),
    voices: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    cb_last_ns: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    /// The frames of the last block and the longest a block took: with them
    /// the window's server reckons the load (block_frames, block_max_ns of
    /// the standalone). Without, a host's window showed no CPU figure (#524).
    frames: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    max_ns: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    xrun_count: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    true_peak: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    clip_count: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    /// [meter thread] The stereo image of the last intervals, see stereo_meter.zig, and its two figures.
    image: stereo_meter.Image = .{},
    stereo_correlation: std.atomic.Value(i32) = std.atomic.Value(i32).init(stereo_meter.SILENT),
    stereo_width: std.atomic.Value(i32) = std.atomic.Value(i32).init(stereo_meter.SILENT),

    waveform: [512]f32 = [_]f32{0.0} ** 512,
    fft: [512]f32 = [_]f32{0.0} ** 512,
    /// Seqlock of `waveform` and `fft` (odd while they are written).
    seq: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),

    /// [audio thread] One block of output, and what it took and how many voices sound.
    pub fn push(self: *MeterFeed, left: []const f32, right: []const f32, block_ns: u64, voices: u32) void {
        const n = @min(left.len, right.len);
        const head = self.head.load(.monotonic);
        for (0..n) |i| {
            self.ring_l[(head +% i) & MASK] = left[i];
            self.ring_r[(head +% i) & MASK] = right[i];
        }
        self.head.store(head +% n, .release);
        self.cb_last_ns.store(block_ns, .release);
        if (block_ns > self.max_ns.load(.monotonic)) self.max_ns.store(block_ns, .monotonic);
        self.frames.store(@intCast(@min(n, std.math.maxInt(u32))), .release);
        self.voices.store(voices, .release);
    }

    /// [meter thread] What came since the last call, as the meters show it.
    pub fn publish(self: *MeterFeed) void {
        const head = self.head.load(.acquire);
        var count = head -% self.read_pos;
        // Behind by more than the ring (the thread was held up): the newest ring only.
        if (count > RING) {
            self.read_pos = head -% RING;
            count = RING;
        }
        var peak_l: f32 = 0.0;
        var peak_r: f32 = 0.0;
        var sq_l: f64 = 0.0;
        var sq_r: f64 = 0.0;
        var interval: stereo_meter.Accum = .{};
        while (self.read_pos != head) : (self.read_pos +%= 1) {
            const l = self.ring_l[self.read_pos & MASK];
            const r = self.ring_r[self.read_pos & MASK];
            interval.add(l, r);
            peak_l = @max(peak_l, @abs(l));
            peak_r = @max(peak_r, @abs(r));
            sq_l += @as(f64, l) * l;
            sq_r += @as(f64, r) * r;
        }
        const n: f64 = @floatFromInt(@max(count, 1));
        const lvl_l: f32 = @floatCast(@sqrt(sq_l / n));
        const lvl_r: f32 = @floatCast(@sqrt(sq_r / n));
        self.peak_l.store(scaled(peak_l), .release);
        self.peak_r.store(scaled(peak_r), .release);
        self.level_l.store(scaled(lvl_l), .release);
        self.level_r.store(scaled(lvl_r), .release);
        self.rms.store(scaled(0.5 * (lvl_l + lvl_r)), .release);
        self.image.publish(interval, &self.stereo_correlation, &self.stereo_width);
        const top = @max(peak_l, peak_r);
        if (top > @as(f32, @floatFromInt(self.true_peak.load(.monotonic))) / 10000.0) self.true_peak.store(scaled(top), .release);
        if (top >= 1.0) _ = self.clip_count.fetchAdd(1, .monotonic);

        var last: [1024]f32 = undefined;
        for (&last, 0..) |*x, i| x.* = self.ring_l[(head -% 1024 +% i) & MASK];
        self.seq.store(self.seq.load(.monotonic) +% 1, .release);
        @memcpy(&self.waveform, last[512..]);
        displaySpectrum(&last, &self.fft);
        self.seq.store(self.seq.load(.monotonic) +% 1, .release);
    }

    /// What the WebSocket server reads its meters from.
    pub fn source(self: *MeterFeed) ctl_socket.MeteringSource {
        return .{
            .peak_l = &self.peak_l,
            .peak_r = &self.peak_r,
            .rms = &self.rms,
            .level_l = &self.level_l,
            .level_r = &self.level_r,
            .dc_offset = &self.dc_offset,
            .voices = &self.voices,
            .cb_last_ns = &self.cb_last_ns,
            .xrun_count = &self.xrun_count,
            .true_peak = &self.true_peak,
            .clip_count = &self.clip_count,
            .stereo_correlation = &self.stereo_correlation,
            .stereo_width = &self.stereo_width,
        };
    }
};

fn scaled(x: f32) u32 {
    if (!std.math.isFinite(x)) return 0;
    return @intFromFloat(@min(@max(x, 0.0), 400000.0) * 10000.0);
}

test "a block of the host's output reaches the meters: level, peak and the last samples of the interval (#524)" {
    var feed = MeterFeed{};
    var l: [256]f32 = undefined;
    var r: [256]f32 = undefined;
    for (&l, &r, 0..) |*a, *b, i| {
        const x = @sin(2.0 * std.math.pi * @as(f32, @floatFromInt(i)) / 64.0);
        a.* = 0.5 * x;
        b.* = 0.25 * x;
    }
    for (0..8) |_| feed.push(&l, &r, 12_000, 3);
    feed.publish();
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), @as(f32, @floatFromInt(feed.peak_l.load(.acquire))) / 10000.0, 1e-3);
    // The RMS of a sine is its amplitude / sqrt 2.
    try std.testing.expectApproxEqAbs(@as(f32, 0.5 / std.math.sqrt2), @as(f32, @floatFromInt(feed.level_l.load(.acquire))) / 10000.0, 1e-3);
    try std.testing.expectApproxEqAbs(@as(f32, 0.25 / std.math.sqrt2), @as(f32, @floatFromInt(feed.level_r.load(.acquire))) / 10000.0, 1e-3);
    try std.testing.expectEqual(@as(u32, 3), feed.voices.load(.acquire));
    try std.testing.expectEqual(@as(u64, 2), feed.seq.load(.acquire));
    try std.testing.expectEqual(l[255], feed.waveform[511]);
    // The spectrum: the sine sits on bin 1024 / 64 = 16 at its amplitude.
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), feed.fft[16], 0.02);
    // In silence the next interval reads silence, not the last one again.
    const zeros = [_]f32{0.0} ** 256;
    for (0..8) |_| feed.push(&zeros, &zeros, 12_000, 0);
    feed.publish();
    try std.testing.expectEqual(@as(u32, 0), feed.level_l.load(.acquire));
    try std.testing.expectEqual(@as(u32, 0), feed.peak_l.load(.acquire));
}

test "a meter thread held up past the whole ring reads the newest ring, not stale samples" {
    var feed = MeterFeed{};
    const ones = [_]f32{1.0} ** 1024;
    const halves = [_]f32{0.5} ** 1024;
    for (0..16) |_| feed.push(&ones, &ones, 0, 0);
    for (0..RING / 1024) |_| feed.push(&halves, &halves, 0, 0);
    feed.publish();
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), @as(f32, @floatFromInt(feed.peak_l.load(.acquire))) / 10000.0, 1e-4);
}

test "a block's frames and the longest block reach the window's server (#524)" {
    var feed: MeterFeed = .{};
    var left = [_]f32{0.0} ** 128;
    var right = [_]f32{0.0} ** 128;
    feed.push(&left, &right, 40_000, 2);
    feed.push(left[0..64], right[0..64], 90_000, 2);
    feed.push(&left, &right, 30_000, 2);
    try std.testing.expectEqual(@as(u32, 128), feed.frames.load(.acquire));
    try std.testing.expectEqual(@as(u64, 90_000), feed.max_ns.load(.monotonic));
    try std.testing.expectEqual(@as(u64, 30_000), feed.cb_last_ns.load(.acquire));
}

test "the meter thread measures the stereo image of what the plugin played" {
    var feed: MeterFeed = .{};
    var left = [_]f32{0.0} ** 128;
    var right = [_]f32{0.0} ** 128;
    for (&left, &right, 0..) |*l, *r, i| {
        const ph = 2.0 * std.math.pi * @as(f32, @floatFromInt(i)) / 32.0;
        l.* = 0.5 * @sin(ph);
        r.* = -0.5 * @sin(ph);
    }
    feed.push(&left, &right, 1000, 1);
    feed.publish();
    const src = feed.source();
    try std.testing.expectApproxEqAbs(@as(f32, -1.0), stereo_meter.unscaled(src.stereo_correlation.?.load(.acquire)), 1e-3);
    try std.testing.expectEqual(stereo_meter.WIDTH_LIMIT_DB, stereo_meter.unscaled(src.stereo_width.?.load(.acquire)));
    // No block since: the reading stands. A silent block: none.
    feed.publish();
    try std.testing.expectApproxEqAbs(@as(f32, -1.0), stereo_meter.unscaled(src.stereo_correlation.?.load(.acquire)), 1e-3);
    @memset(&left, 0.0);
    feed.push(&left, &left, 1000, 1);
    feed.publish();
    try std.testing.expect(std.math.isNan(stereo_meter.unscaled(src.stereo_correlation.?.load(.acquire))));
}
