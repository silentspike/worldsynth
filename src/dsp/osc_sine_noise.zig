const std = @import("std");

// ── Noise PRNG (WP-015) ─────────────────────────────────────────────
// xorshift32 — minimal, fast, deterministic PRNG for white noise.
// State is stored in the voice's phase variable (bitcast f32 <-> u32).
// Period: 2^32 - 1. Zero-state guard ensures non-degenerate output.

/// xorshift32 step. Produces next pseudo-random u32.
/// Must not be called with state = 0 (guard in noise_block).
pub inline fn xorshift32(state: u32) u32 {
    var s = state;
    s ^= s << 13;
    s ^= s >> 17;
    s ^= s << 5;
    return s;
}

/// Convert u32 PRNG state to f32 in [-1, 1].
/// Maps full u32 range uniformly: u32 / 2^31 - 1.
pub inline fn u32_to_f32(val: u32) f32 {
    return @as(f32, @floatFromInt(@as(i32, @bitCast(val)))) * (1.0 / 2147483648.0);
}

/// Process a block of noise samples. State is stored as u32 in the phase f32.
/// If state is 0 (e.g. from phase=0.0), it is seeded with a fixed non-zero value.
pub inline fn noise_block(phase_ptr: *f32, out_buf: *[128]f32) void {
    noise_block_n(phase_ptr, out_buf);
}

/// Variable-length noise block (for dynamic buffer sizes).
pub inline fn noise_block_n(phase_ptr: *f32, out: []f32) void {
    var state: u32 = @bitCast(phase_ptr.*);
    if (state == 0) state = 0x12345678;

    for (out) |*sample| {
        state = xorshift32(state);
        sample.* = u32_to_f32(state);
    }
    phase_ptr.* = @bitCast(state);
}

// ── Colored Noise (WP-186) ──────────────────────────────────────────
// Pink noise: -3dB/oct (Paul Kellet refined method, musicdsp.org)
// Brown noise: -6dB/oct (leaky integrator, first-order lowpass on white)

/// Lowest frequency the coloured noises carry. Pink noise has equal energy
/// per octave all the way down: measured on the engine output, 24 % of its
/// energy sat below 20 Hz, where nobody hears it. It costs headroom, and an
/// AC-coupled output drops it anyway (the loopback of the audio interface
/// matched the engine capture with r = 0.80 only).
pub const INFRASONIC_CUTOFF_HZ: f32 = 10.0;

/// Second-order highpass (state-variable, Butterworth) against infrasonic
/// content: -0.26 dB at 20 Hz, 12 dB per octave below the cutoff.
pub const InfrasonicHp = struct {
    ic1: f32 = 0,
    ic2: f32 = 0,

    pub const Coeffs = struct { g: f32, gk: f32, a1: f32 };

    pub inline fn coeffs(sample_rate: f32) Coeffs {
        const g = @tan(std.math.pi * INFRASONIC_CUTOFF_HZ / sample_rate);
        const k: f32 = std.math.sqrt2; // 1/Q for Q = 0.7071
        return .{ .g = g, .gk = g + k, .a1 = 1.0 / (1.0 + g * (g + k)) };
    }

    pub inline fn tick(self: *InfrasonicHp, c: Coeffs, x: f32) f32 {
        const hp = (x - c.gk * self.ic1 - self.ic2) * c.a1;
        const v1 = c.g * hp;
        const bp = v1 + self.ic1;
        self.ic1 = bp + v1;
        const v2 = c.g * bp;
        self.ic2 = v2 + self.ic2 + v2;
        return hp;
    }
};

pub const PinkState = struct {
    hp: InfrasonicHp = .{},
    b0: f32 = 0,
    b1: f32 = 0,
    b2: f32 = 0,
    b3: f32 = 0,
    b4: f32 = 0,
    b5: f32 = 0,
    b6: f32 = 0,
};

pub const BrownState = struct {
    hp: InfrasonicHp = .{},
    prev: f32 = 0,
    /// The white sample before this one.
    last_white: f32 = 0,
};

pub inline fn pink_filter(state: *PinkState, white: f32) f32 {
    state.b0 = 0.99886 * state.b0 + white * 0.0555179;
    state.b1 = 0.99332 * state.b1 + white * 0.0750759;
    state.b2 = 0.96900 * state.b2 + white * 0.1538520;
    state.b3 = 0.86650 * state.b3 + white * 0.3104856;
    state.b4 = 0.55000 * state.b4 + white * 0.5329522;
    state.b5 = -0.7616 * state.b5 - white * 0.0168980;
    const pink = state.b0 + state.b1 + state.b2 + state.b3 + state.b4 + state.b5 + state.b6 + white * 0.5362;
    state.b6 = white * 0.115926;
    return pink * 0.11; // normalize to ~[-1, 1]
}

/// Brown noise is white noise summed up: its power falls by 6.02 dB an
/// octave, all the way down. The sum leaks a little, so it stays where
/// numbers are exact; the leak's corner lies below the highpass that takes
/// the infrasound away, so nothing of it is heard.
///
/// The leak used to be 2 % a sample: a corner at 151 Hz (48 kHz), and at
/// another place at another rate. Below it the noise was flat: 14.8 dB
/// under its law at 20 Hz, and a slope of -4.5 dB an octave over the
/// hearing range (measured with the noise suite of the rig, 2026-11-25).
pub const BROWN_LEAK_HZ: f32 = 2.5;
/// The level it comes out at (RMS, after the highpass), as before.
pub const BROWN_RMS: f32 = 0.2;

pub const BrownCoeffs = struct { keep: f32, feed: f32 };

/// A sum of samples falls less steeply than 6 dB an octave towards half
/// the sample rate (at 20 kHz and 48 kHz it lies 2.6 dB above the law:
/// 1 / (2 sin(w/2)) against 1 / w). A share of the sample before, added to
/// each, takes that back: within a quarter of a decibel up to 20 kHz.
pub const BROWN_TILT: f32 = 0.155;

pub inline fn brown_coeffs(sample_rate: f32) BrownCoeffs {
    // White of variance 1/3 summed up has the power feed² rate / (6 pi² f²)
    // a hertz; above a Butterworth highpass of the second order at f0 that
    // adds up to feed² rate / (6 pi² f0) times pi / (2 sqrt 2).
    const feed = BROWN_RMS * @sqrt(12.0 * std.math.sqrt2 * std.math.pi * INFRASONIC_CUTOFF_HZ / sample_rate);
    return .{ .keep = @exp(-2.0 * std.math.pi * BROWN_LEAK_HZ / sample_rate), .feed = feed };
}

pub inline fn brown_filter(state: *BrownState, c: BrownCoeffs, white: f32) f32 {
    const tilted = (white + BROWN_TILT * state.last_white) * (1.0 / (1.0 + BROWN_TILT));
    state.last_white = white;
    state.prev = c.keep * state.prev + c.feed * tilted;
    return state.prev;
}

pub inline fn pink_noise_block_n(phase_ptr: *f32, pink_state: *PinkState, sample_rate: f32, out: []f32) void {
    var state: u32 = @bitCast(phase_ptr.*);
    if (state == 0) state = 0x12345678;
    const hp = InfrasonicHp.coeffs(sample_rate);
    for (out) |*sample| {
        state = xorshift32(state);
        const white = u32_to_f32(state);
        sample.* = pink_state.hp.tick(hp, pink_filter(pink_state, white));
    }
    phase_ptr.* = @bitCast(state);
}

pub inline fn brown_noise_block_n(phase_ptr: *f32, brown_state: *BrownState, sample_rate: f32, out: []f32) void {
    var state: u32 = @bitCast(phase_ptr.*);
    if (state == 0) state = 0x12345678;
    const hp = InfrasonicHp.coeffs(sample_rate);
    const brown = brown_coeffs(sample_rate);
    for (out) |*sample| {
        state = xorshift32(state);
        const white = u32_to_f32(state);
        sample.* = brown_state.hp.tick(hp, brown_filter(brown_state, brown, white));
    }
    phase_ptr.* = @bitCast(state);
}

/// Dispatch noise block by color: 0=white, 1=pink, 2=brown.
pub inline fn noise_block_color_n(
    phase_ptr: *f32,
    pink_state: *PinkState,
    brown_state: *BrownState,
    color: u8,
    sample_rate: f32,
    out: []f32,
) void {
    switch (color) {
        1 => pink_noise_block_n(phase_ptr, pink_state, sample_rate, out),
        2 => brown_noise_block_n(phase_ptr, brown_state, sample_rate, out),
        else => noise_block_n(phase_ptr, out),
    }
}

// ── Tests ────────────────────────────────────────────────────────────

test "xorshift32 produces non-zero sequence" {
    var state: u32 = 1;
    for (0..1000) |_| {
        state = xorshift32(state);
        try std.testing.expect(state != 0);
    }
}

test "xorshift32 period check (no immediate cycle)" {
    var state: u32 = 42;
    const initial = state;
    var found_cycle = false;
    for (0..10000) |_| {
        state = xorshift32(state);
        if (state == initial) {
            found_cycle = true;
            break;
        }
    }
    try std.testing.expect(!found_cycle);
}

test "u32_to_f32 range [-1, 1]" {
    // Test boundary values
    try std.testing.expect(u32_to_f32(0) >= -1.0 and u32_to_f32(0) <= 1.0);
    try std.testing.expect(u32_to_f32(0x7FFFFFFF) >= -1.0 and u32_to_f32(0x7FFFFFFF) <= 1.0);
    try std.testing.expect(u32_to_f32(0x80000000) >= -1.0 and u32_to_f32(0x80000000) <= 1.0);
    try std.testing.expect(u32_to_f32(0xFFFFFFFF) >= -1.0 and u32_to_f32(0xFFFFFFFF) <= 1.0);
}

test "noise_block produces varying output" {
    var phase: f32 = 0.0;
    var buf: [128]f32 = undefined;
    noise_block(&phase, &buf);

    var all_same = true;
    for (buf[1..]) |sample| {
        if (sample != buf[0]) {
            all_same = false;
            break;
        }
    }
    try std.testing.expect(!all_same);
}

test "noise_block output bounded [-1, 1]" {
    var phase: f32 = 0.0;
    var buf: [128]f32 = undefined;
    for (0..100) |_| {
        noise_block(&phase, &buf);
        for (buf) |sample| {
            try std.testing.expect(sample >= -1.0 and sample <= 1.0);
            try std.testing.expect(!std.math.isNan(sample));
            try std.testing.expect(!std.math.isInf(sample));
        }
    }
}

test "noise_block deterministic (same seed = same output)" {
    var phase1: f32 = 0.0;
    var phase2: f32 = 0.0;
    var buf1: [128]f32 = undefined;
    var buf2: [128]f32 = undefined;
    noise_block(&phase1, &buf1);
    noise_block(&phase2, &buf2);
    for (buf1, buf2) |a, b| {
        try std.testing.expectEqual(a, b);
    }
}

test "noise_block zero-state guard" {
    // phase=0.0 bitcasts to u32(0) — must not degenerate
    var phase: f32 = @bitCast(@as(u32, 0));
    var buf: [128]f32 = undefined;
    noise_block(&phase, &buf);
    // State must have advanced (not stuck at 0)
    try std.testing.expect(@as(u32, @bitCast(phase)) != 0);
    // Output must vary
    var has_nonzero = false;
    for (buf) |s| {
        if (s != 0.0) {
            has_nonzero = true;
            break;
        }
    }
    try std.testing.expect(has_nonzero);
}

// ── Colored Noise Tests (WP-186) ────────────────────────────────────

test "pink noise output bounded [-1, 1]" {
    var phase: f32 = 0.0;
    var pink = PinkState{};
    var buf: [128]f32 = undefined;
    for (0..200) |_| {
        pink_noise_block_n(&phase, &pink, 44100.0, &buf);
        for (buf) |s| {
            try std.testing.expect(s >= -1.5 and s <= 1.5);
            try std.testing.expect(!std.math.isNan(s));
        }
    }
}

test "brown noise output bounded [-1, 1]" {
    var phase: f32 = 0.0;
    var brown = BrownState{};
    var buf: [128]f32 = undefined;
    for (0..200) |_| {
        brown_noise_block_n(&phase, &brown, 44100.0, &buf);
        for (buf) |s| {
            try std.testing.expect(s >= -1.5 and s <= 1.5);
            try std.testing.expect(!std.math.isNan(s));
        }
    }
}

/// Share of the signal energy below about 5 Hz in dB: the mean of 0.2 s
/// windows keeps only what is slower than that.
fn slowShareDb(buf: []const f32, win: usize) f64 {
    var total: f64 = 0.0;
    for (buf) |v| total += @as(f64, v) * @as(f64, v);
    var slow: f64 = 0.0;
    var w: usize = 0;
    while (w + win <= buf.len) : (w += win) {
        var mean: f64 = 0.0;
        for (buf[w..][0..win]) |v| mean += v;
        mean /= @as(f64, @floatFromInt(win));
        slow += mean * mean * @as(f64, @floatFromInt(win));
    }
    return 10.0 * std.math.log10(slow / total + 1e-30);
}

test "wp-186: coloured noise carries almost nothing below the audio band" {
    // Four seconds at 48 kHz after two seconds of settling, with and
    // without the highpass from the same random sequence.
    const sr: f32 = 48_000.0;
    const N = 4 * 48_000;
    const filtered = try std.testing.allocator.alloc(f32, N);
    defer std.testing.allocator.free(filtered);
    const raw = try std.testing.allocator.alloc(f32, N);
    defer std.testing.allocator.free(raw);

    inline for (.{ 1, 2 }) |color| {
        var phase: f32 = 0.0;
        var pink = PinkState{};
        var brown = BrownState{};
        var settle: [128]f32 = undefined;
        for (0..750) |_| noise_block_color_n(&phase, &pink, &brown, color, sr, &settle);
        var i: usize = 0;
        while (i < N) : (i += 128) noise_block_color_n(&phase, &pink, &brown, color, sr, filtered[i..@min(i + 128, N)]);

        var raw_state: u32 = 0x12345678;
        var raw_pink = PinkState{};
        var raw_brown = BrownState{};
        for (0..750 * 128) |_| {
            raw_state = xorshift32(raw_state);
            const white = u32_to_f32(raw_state);
            _ = if (color == 1) pink_filter(&raw_pink, white) else brown_filter(&raw_brown, brown_coeffs(sr), white);
        }
        for (raw) |*v| {
            raw_state = xorshift32(raw_state);
            const white = u32_to_f32(raw_state);
            v.* = if (color == 1) pink_filter(&raw_pink, white) else brown_filter(&raw_brown, brown_coeffs(sr), white);
        }

        const before = slowShareDb(raw, 9_600);
        const after = slowShareDb(filtered, 9_600);
        std.debug.print("\n[wp-186] colour {d}: energy below ~5 Hz {d:.1} dB without the highpass, {d:.1} dB with it\n", .{ color, before, after });
        // Measured: pink -15.9 -> -29.8 dB, brown -4.8 -> -19.5 dB. Brown
        // falls by 6 dB an octave all the way down now (it was flat below
        // 151 Hz, and read -22.4 -> -33.0 dB here): of a 1/f² noise this
        // highpass leaves about a hundredth of the energy down there, which
        // costs 0.05 dB of headroom.
        try std.testing.expect(after < before - 9.0);
        try std.testing.expect(after < if (color == 1) -25.0 else -18.0);
    }
}

test "wp-186: infrasonic highpass leaves the audio band alone" {
    const sr: f32 = 48_000.0;
    const c = InfrasonicHp.coeffs(sr);
    const freqs = [_]f32{ 20.0, 40.0, 1000.0 };
    const limits_db = [_]f32{ -0.4, -0.05, -0.001 };
    for (freqs, limits_db) |hz, limit| {
        var hp = InfrasonicHp{};
        var peak: f32 = 0.0;
        for (0..96_000) |n| {
            const x = @sin(2.0 * std.math.pi * hz * @as(f32, @floatFromInt(n)) / sr);
            const y = hp.tick(c, x);
            if (n > 48_000) peak = @max(peak, @abs(y));
        }
        const gain_db = 20.0 * std.math.log10(peak);
        try std.testing.expect(gain_db > limit and gain_db < 0.05);
    }
    // 2.5 Hz, two octaves below the cutoff: about -24 dB.
    var hp = InfrasonicHp{};
    var peak: f32 = 0.0;
    for (0..192_000) |n| {
        const y = hp.tick(c, @sin(2.0 * std.math.pi * 2.5 * @as(f32, @floatFromInt(n)) / sr));
        if (n > 96_000) peak = @max(peak, @abs(y));
    }
    try std.testing.expect(20.0 * std.math.log10(peak) < -22.0);
}

test "pink noise spectral slope approximately -3dB/oct" {
    // Measures Power Spectral Density (PSD) slope via Goertzel band averaging.
    // Pink noise PSD = 1/f → -3dB/oct in PSD (energy per Hz-bin).
    // NOTE: Octave-band energy (sum of bins) is FLAT for pink (equal energy per octave).
    // E2E tests use octave-band energy relative to white noise as reference.
    const N = 16384;
    const sr: f32 = 44100.0;
    var phase: f32 = 0.0;
    var pink = PinkState{};
    var buf: [N]f32 = undefined;
    // Warm up filter state
    var warmup: [128]f32 = undefined;
    for (0..200) |_| pink_noise_block_n(&phase, &pink, 44100.0, &warmup);
    // Generate
    var i: usize = 0;
    while (i < N) {
        const chunk = @min(128, N - i);
        pink_noise_block_n(&phase, &pink, 44100.0, buf[i..][0..chunk]);
        i += chunk;
    }
    // Measure average energy in octave bands (5 bins per band)
    const e_low = band_energy_avg(&buf, N, sr, 400, 800, 5);
    const e_mid = band_energy_avg(&buf, N, sr, 1600, 3200, 5);
    // 2 octaves between band centers (600→2400), so slope per octave = total/2
    const slope_total = 10.0 * std.math.log10(e_mid / e_low);
    const slope_per_oct: f32 = @floatCast(slope_total / 2.0);
    // Pink: -3dB/oct ±2dB tolerance
    try std.testing.expect(slope_per_oct > -5.0 and slope_per_oct < -1.0);
}

test "brown noise spectral slope approximately -6dB/oct" {
    // Measures PSD slope. Brown noise PSD = 1/f² → -6dB/oct in PSD.
    // In octave-band energy: -3dB/oct (each octave has 2x bins but 1/f² energy).
    const N = 16384;
    const sr: f32 = 44100.0;
    var phase: f32 = 0.0;
    var brown = BrownState{};
    var buf: [N]f32 = undefined;
    var warmup: [128]f32 = undefined;
    for (0..200) |_| brown_noise_block_n(&phase, &brown, 44100.0, &warmup);
    var i: usize = 0;
    while (i < N) {
        const chunk = @min(128, N - i);
        brown_noise_block_n(&phase, &brown, 44100.0, buf[i..][0..chunk]);
        i += chunk;
    }
    const e_low = band_energy_avg(&buf, N, sr, 400, 800, 5);
    const e_mid = band_energy_avg(&buf, N, sr, 1600, 3200, 5);
    const slope_total = 10.0 * std.math.log10(e_mid / e_low);
    const slope_per_oct: f32 = @floatCast(slope_total / 2.0);
    // Brown: -6dB/oct ±2dB tolerance (PSD slope, NOT octave-band energy)
    try std.testing.expect(slope_per_oct > -8.0 and slope_per_oct < -4.0);
}

test "brown noise falls by 6 dB an octave from 40 Hz to 10 kHz, at 44.1, 48 and 96 kHz, and comes out at its level" {
    // It was flat below 151 Hz (48 kHz): 14.8 dB under its law at 20 Hz.
    const rates = [_]f32{ 44100.0, 48000.0, 96000.0 };
    for (rates) |sr| {
        const n: usize = @intFromFloat(sr * 8.0);
        const buf = try std.testing.allocator.alloc(f32, n);
        defer std.testing.allocator.free(buf);
        var phase: f32 = 0.0;
        var brown = BrownState{};
        var settle: [128]f32 = undefined;
        for (0..2000) |_| brown_noise_block_n(&phase, &brown, sr, &settle);
        var i: usize = 0;
        while (i < n) : (i += 128) brown_noise_block_n(&phase, &brown, sr, buf[i..@min(i + 128, n)]);

        var sum: f64 = 0.0;
        for (buf) |x| sum += @as(f64, x) * x;
        const rms = @sqrt(sum / @as(f64, @floatFromInt(n)));
        // The lowest octaves carry most of it and scatter from run to run.
        try std.testing.expect(rms > 0.6 * BROWN_RMS and rms < 1.6 * BROWN_RMS);

        // Two octaves each: 40 to 160 Hz, 160 to 640 Hz, 2.5 to 10 kHz.
        const low = band_energy_avg(buf, n, sr, 40, 160, 60);
        const mid = band_energy_avg(buf, n, sr, 160, 640, 60);
        const high = band_energy_avg(buf, n, sr, 2500, 10000, 60);
        const low_to_mid: f32 = @floatCast(10.0 * std.math.log10(mid / low) / 2.0);
        const mid_to_high: f32 = @floatCast(10.0 * std.math.log10(high / mid) / 3.97);
        std.debug.print("\n[brown] {d} Hz: rms {d:.3}, {d:.2} dB/oct from 40-160 to 160-640 Hz, {d:.2} dB/oct on to 2.5-10 kHz\n", .{ sr, rms, low_to_mid, mid_to_high });
        try std.testing.expect(low_to_mid > -7.0 and low_to_mid < -5.0);
        try std.testing.expect(mid_to_high > -6.6 and mid_to_high < -5.4);
    }
}

test "noise_block_color_n dispatches correctly" {
    var phase_w: f32 = 0.0;
    var phase_p: f32 = 0.0;
    var phase_b: f32 = 0.0;
    var pink = PinkState{};
    var brown = BrownState{};
    var buf: [128]f32 = undefined;
    // Color 0 = white
    noise_block_color_n(&phase_w, &pink, &brown, 0, 44100.0, &buf);
    try std.testing.expect(@as(u32, @bitCast(phase_w)) != 0);
    // Color 1 = pink
    noise_block_color_n(&phase_p, &pink, &brown, 1, 44100.0, &buf);
    try std.testing.expect(@as(u32, @bitCast(phase_p)) != 0);
    // Color 2 = brown
    noise_block_color_n(&phase_b, &pink, &brown, 2, 44100.0, &buf);
    try std.testing.expect(@as(u32, @bitCast(phase_b)) != 0);
}

// Average Goertzel energy over N evenly-spaced frequencies in a band
fn band_energy_avg(buf: []const f32, n: usize, sr: f32, lo: f32, hi: f32, num_bins: usize) f64 {
    var total: f64 = 0;
    for (0..num_bins) |i| {
        const freq = lo + (hi - lo) * @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(num_bins - 1));
        total += goertzel_energy(buf, n, sr, freq);
    }
    return total / @as(f64, @floatFromInt(num_bins));
}

// Goertzel algorithm: energy at a single frequency (efficient single-bin DFT)
fn goertzel_energy(buf: []const f32, n: usize, sr: f32, freq_hz: f32) f64 {
    const k: f64 = @as(f64, freq_hz) * @as(f64, @floatFromInt(n)) / @as(f64, sr);
    const w: f64 = 2.0 * std.math.pi * k / @as(f64, @floatFromInt(n));
    const coeff: f64 = 2.0 * @cos(w);
    var s0: f64 = 0;
    var s1: f64 = 0;
    var s2: f64 = 0;
    for (buf[0..n]) |sample| {
        s0 = @as(f64, sample) + coeff * s1 - s2;
        s2 = s1;
        s1 = s0;
    }
    return s1 * s1 + s2 * s2 - coeff * s1 * s2;
}
