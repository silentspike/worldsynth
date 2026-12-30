const std = @import("std");
const builtin = @import("builtin");
const oscillator = @import("../oscillator.zig");
const formant_filter = @import("../formant_filter.zig");
const filter = @import("../filter.zig");
const k_weighting = @import("../utilities/k_weighting.zig");

// ── Formant Engine (WP-056) ─────────────────────────────────────────
// Vowel synthesis combining a harmonically rich exciter waveform
// (Saw or Pulse) with the 5-band Formant Filter from WP-033.
// Morph parameter interpolates formant frequencies between vowels
// for smooth "talking" sound transitions (A/E/I/O/U).
// No heap allocation — all state is inline.

pub const BLOCK_SIZE: usize = oscillator.BLOCK_SIZE;
pub const Vowel = formant_filter.Vowel;

pub const ExciterType = enum { saw, pulse };

pub const FormantEngine = struct {
    const Self = @This();

    phase: f32,
    phase_inc: f32,
    sample_rate: f32,
    exciter: ExciterType,
    formant: formant_filter.FormantFilter,
    /// The gain that brings the vowel to the loudness of a saw on the same
    /// note (K-weighted, BS.1770): the bands' peaks (1/k, up to 30 dB) put
    /// the voice 10 to 14 dB over every other engine, and by how much went
    /// with the note (whether an overtone fell on a formant).
    level: f32 = 1.0,
    /// What the level was worked out for: the pitch, the vowel, the exciter.
    level_hz: f32 = 0.0,
    level_key: Voicing = .{},
    /// The vowel and the exciter as they stand.
    voicing: Voicing = .{},
    /// The level the last sample was given; null before the first.
    level_now: ?f32 = null,
    weighting: k_weighting.Weighting = undefined,

    /// The vowel (from, to, how far) and the exciter.
    const Voicing = struct {
        from: Vowel = .a,
        to: Vowel = .a,
        way: f32 = 0.0,
        exciter: ExciterType = .saw,
    };

    /// Initialize with default: Saw exciter, vowel A, 440Hz.
    pub fn init(sample_rate: f32) Self {
        return .{
            .phase = 0.0,
            .phase_inc = 440.0 / sample_rate,
            .sample_rate = sample_rate,
            .exciter = .saw,
            .formant = formant_filter.FormantFilter.init(sample_rate),
            .weighting = k_weighting.Weighting.init(sample_rate),
        };
    }

    /// The loudness of the filtered exciter against a saw's on `hz`: the
    /// sum over the overtones up to 20 kHz (or 0.45 of the rate) of their
    /// power, K-weighted, through the five bands (summed as the filter sums
    /// them, with their phases). A saw's overtone n has the power
    /// 2 / (pi n)^2, a pulse's (odd n) 8 / (pi n)^2.
    ///
    /// In t = tan(pi f / rate) a band is the analog band-pass, with x = t / g
    /// j x / (1 - x^2 + j k x), and sixteen overtones go side by side: overtone
    /// by overtone through sines it was 43 us on the lowest C, for each voice
    /// of a chord in the block it begins. f32 is enough for it: the sum is
    /// within 0.00003 dB of the one in f64, in half the time at the lowest notes.
    fn update_level(self: *Self, hz: f32) void {
        const N = 16;
        const V = @Vector(N, f32);
        const one: V = @splat(1.0);
        const rate: f64 = self.sample_rate;
        const f0: f64 = @max(hz, 1.0);
        const top = @min(20000.0, 0.45 * rate);
        // What a band gives at x: filter.process_sample lifts its band-pass
        // by 1 + 0.15 (2 - k) (its bass compensation), 2.2 dB for the narrow
        // formants.
        var per_g: [formant_filter.NUM_BANDS]V = undefined;
        var damping: [formant_filter.NUM_BANDS]V = undefined;
        var gain: [formant_filter.NUM_BANDS]V = undefined;
        for (self.formant.coeffs, self.formant.gains, &per_g, &damping, &gain) |c, g, *p, *k, *to| {
            p.* = @splat(@floatCast(1.0 / c.g));
            k.* = @splat(@floatCast(c.k));
            to.* = @splat(@floatCast(@as(f64, g) * (1.0 + (2.0 - c.k) * 0.15)));
        }
        const pulse = self.exciter == .pulse;
        // The angle pi f / rate of the first sixteen, and sixteen overtones on.
        var n: V = std.simd.iota(f32, N) + one;
        const angle = std.math.pi * f0 / rate;
        var c: V = undefined;
        var s: V = undefined;
        for (0..N) |k| {
            const of = @as(f64, @floatFromInt(k + 1)) * angle;
            c[k] = @floatCast(@cos(of));
            s[k] = @floatCast(@sin(of));
        }
        const turn_c: V = @splat(@floatCast(@cos(N * angle)));
        const turn_s: V = @splat(@floatCast(@sin(N * angle)));
        const first: V = @splat(@floatCast(f0));
        const end: V = @splat(@floatCast(top));
        // The pulse's even overtones are none, its odd ones twice the saw's.
        const excite: V = if (pulse) .{ 4, 0, 4, 0, 4, 0, 4, 0, 4, 0, 4, 0, 4, 0, 4, 0 } else one;
        const none: V = @splat(0.0);
        var ref: V = @splat(0.0);
        var out: V = @splat(0.0);
        while (n[0] * first[0] < end[0]) : (n += @splat(N)) {
            const t = s / c;
            const next = c * turn_c - s * turn_s;
            s = s * turn_c + c * turn_s;
            c = next;
            // The sixteen may reach past the top, and one of them may fall on
            // half the rate, where t has no value: what is not heard is
            // dropped from the sums, not taken times 0.
            const heard = n * first < end;
            const w = self.weighting.power_of_tan(V, t) / (n * n);
            ref += @select(f32, heard, w, none);
            var re: V = @splat(0.0);
            var im: V = @splat(0.0);
            for (per_g, damping, gain) |p, k, to| {
                const x = t * p;
                const x2 = x * x;
                const under = one - x2;
                const by = to / (under * under + k * k * x2);
                re += by * k * x2;
                im += by * x * under;
            }
            out += @select(f32, heard, w * excite * (re * re + im * im), none);
        }
        const og: f64 = self.formant.output_gain;
        const loud = @as(f64, @reduce(.Add, out)) * og * og;
        self.level = if (loud > 1e-30) @floatCast(@sqrt(@as(f64, @reduce(.Add, ref)) / loud)) else 1.0;
        self.level_hz = hz;
    }

    /// How far the pitch may go before the level is worked out anew, in
    /// octaves: a cent. Where an overtone passes over a formant the level
    /// goes by up to 23 dB a semitone (modelled over every vowel, C1 to C8),
    /// so a cent keeps it within 0.23 dB, under half of the 0.5 dB a voice
    /// may be off. (Half a semitone, as it was, is 3.6 dB with the vowel the
    /// oscillator sings.)
    const LEVEL_STEP = 1.0 / 1200.0;

    /// Below this the level stays what it is here. The overtones lie closer
    /// than any formant is wide (50 Hz), so none of them stands out: from here
    /// down to 8 Hz the level moves by 0.05 dB at most, over every vowel and
    /// both exciters, and the sum over the overtones grows as 1 / f.
    const LEVEL_LOWEST_HZ = 20.0;

    /// The level anew if the pitch moved on from where it was worked out, or
    /// the vowel or the exciter changed.
    fn follow_level(self: *Self, sounding: f32) void {
        const hz = @max(sounding, LEVEL_LOWEST_HZ);
        const moved = self.level_hz <= 0.0 or @abs(@log2(hz / self.level_hz)) > LEVEL_STEP;
        if (moved or !std.meta.eql(self.voicing, self.level_key)) {
            self.level_key = self.voicing;
            self.update_level(hz);
        }
    }

    /// `out`, which ends at `hz`, at the loudness of a saw there: from the
    /// level of the last sample in a straight line to the one of now.
    fn take_level(self: *Self, out: []f32, hz: f32) void {
        self.follow_level(hz);
        const from = self.level_now orelse self.level;
        self.level_now = self.level;
        if (from == self.level) {
            for (out) |*v| v.* *= from;
            return;
        }
        const step = (self.level - from) / @as(f32, @floatFromInt(out.len));
        for (out, 1..) |*v, i| v.* *= from + step * @as(f32, @floatFromInt(i));
    }

    /// A note begins: at its own level, not on the way from the last one's.
    pub fn start(self: *Self) void {
        self.level_now = null;
    }

    /// Set exciter frequency from MIDI note or Hz.
    pub fn set_note(self: *Self, freq: f32) void {
        self.phase_inc = freq / self.sample_rate;
    }

    /// Set exciter waveform type (saw or pulse).
    pub fn set_exciter(self: *Self, exciter_type: ExciterType) void {
        self.exciter = exciter_type;
        self.voicing.exciter = exciter_type;
    }

    /// Set a fixed vowel target (no morphing).
    pub fn set_vowel(self: *Self, vowel: Vowel) void {
        self.formant.set_vowel(vowel);
        self.voicing = .{ .from = vowel, .to = vowel, .exciter = self.exciter };
    }

    /// Morph between two vowels. t=0.0 → from, t=1.0 → to.
    /// Linearly interpolates formant frequencies and recalculates SVF coefficients.
    pub fn set_morph(self: *Self, from: Vowel, to: Vowel, t: f32) void {
        const clamped = @max(0.0, @min(1.0, t));
        const inv = 1.0 - clamped;
        const freqs_from = formant_filter.VOWEL_FORMANTS[@intFromEnum(from)];
        const freqs_to = formant_filter.VOWEL_FORMANTS[@intFromEnum(to)];
        const gains_from = formant_filter.VOWEL_GAINS[@intFromEnum(from)];
        const gains_to = formant_filter.VOWEL_GAINS[@intFromEnum(to)];
        for (0..formant_filter.NUM_BANDS) |b| {
            const freq = freqs_from[b] * inv + freqs_to[b] * clamped;
            self.formant.coeffs[b] = formant_filter.band_coeffs(freq, self.sample_rate);
            // The gain of the vowel at this point, at the band's level (#529).
            self.formant.gains[b] = (gains_from[b] * inv + gains_to[b] * clamped) * formant_filter.band_level(b, self.formant.coeffs[b]);
        }
        self.voicing = .{ .from = from, .to = to, .way = clamped, .exciter = self.exciter };
    }

    /// Process a block of BLOCK_SIZE samples at the note's pitch.
    pub fn process_block(self: *Self, out_buf: *[BLOCK_SIZE]f32) void {
        self.process(out_buf, null, null);
    }

    /// The next samples, at most BLOCK_SIZE: the exciter through the
    /// formants, at the loudness of a saw on the note. `pitch` (as long as
    /// `out`) is what the note's pitch is multiplied by, sample by sample;
    /// null: it stands. As many samples as are asked for and no more: a
    /// block shorter than BLOCK_SIZE goes on where the last one ended.
    /// `slow` is `pitch` without what moves in it at audio rate: by the pitch
    /// at the end of a block the loudness would jump about under such an LFO.
    pub fn process(self: *Self, out: []f32, pitch: ?[]const f32, slow: ?[]const f32) void {
        if (out.len == 0) return;
        var exciter_buf: [BLOCK_SIZE]f32 = undefined;
        const exciter = exciter_buf[0..out.len];
        const wave: oscillator.WaveType = switch (self.exciter) {
            .saw => .saw,
            .pulse => .square,
        };
        if (pitch) |ramp| {
            oscillator.process_block_ramp_n(&self.phase, self.phase_inc, ramp, wave, exciter);
        } else {
            oscillator.process_block_n(&self.phase, self.phase_inc, wave, exciter);
        }
        for (exciter, out) |x, *y| y.* = self.formant.process_sample(x);
        // At the pitch that sounds, the bend and the glide in it.
        self.take_level(out, self.phase_inc * self.sample_rate * (if (slow) |ramp| ramp[out.len - 1] else 1.0));
    }

    /// Reset all state (phase + filter).
    pub fn reset(self: *Self) void {
        self.phase = 0.0;
        self.formant.reset();
        self.level_now = null;
    }
};

// ── Tests ────────────────────────────────────────────────────────────

/// Goertzel algorithm: compute magnitude of a specific frequency bin.
fn goertzel_magnitude(buf: []const f32, target_freq: f32, sample_rate: f32) f32 {
    const n: f32 = @floatFromInt(buf.len);
    const k = target_freq * n / sample_rate;
    const w = 2.0 * std.math.pi * k / n;
    const coeff = 2.0 * @cos(w);

    var s0: f64 = 0.0;
    var s1: f64 = 0.0;
    var s2: f64 = 0.0;

    for (buf) |sample| {
        s0 = @as(f64, sample) + coeff * s1 - s2;
        s2 = s1;
        s1 = s0;
    }

    const power = s1 * s1 + s2 * s2 - coeff * s1 * s2;
    return @floatCast(@sqrt(@max(0.0, power)) / n);
}

test "AC-1: vowel A vs E have different spectral peaks" {
    const sr: f32 = 44100.0;
    const num_samples = 8192;

    // Engine with vowel A
    var eng_a = FormantEngine.init(sr);
    eng_a.set_note(220.0); // Rich harmonics at lower fundamental
    eng_a.set_vowel(.a);

    var out_a: [num_samples]f32 = undefined;
    // Settle filter state
    for (0..10) |_| {
        var tmp: [BLOCK_SIZE]f32 = undefined;
        eng_a.process_block(&tmp);
    }
    // Collect analysis buffer
    var offset: usize = 0;
    while (offset < num_samples) {
        var tmp: [BLOCK_SIZE]f32 = undefined;
        eng_a.process_block(&tmp);
        const remaining = num_samples - offset;
        const copy_len = @min(BLOCK_SIZE, remaining);
        @memcpy(out_a[offset..][0..copy_len], tmp[0..copy_len]);
        offset += copy_len;
    }

    // Engine with vowel E
    var eng_e = FormantEngine.init(sr);
    eng_e.set_note(220.0);
    eng_e.set_vowel(.e);

    var out_e: [num_samples]f32 = undefined;
    for (0..10) |_| {
        var tmp: [BLOCK_SIZE]f32 = undefined;
        eng_e.process_block(&tmp);
    }
    offset = 0;
    while (offset < num_samples) {
        var tmp: [BLOCK_SIZE]f32 = undefined;
        eng_e.process_block(&tmp);
        const remaining = num_samples - offset;
        const copy_len = @min(BLOCK_SIZE, remaining);
        @memcpy(out_e[offset..][0..copy_len], tmp[0..copy_len]);
        offset += copy_len;
    }

    // Vowel A: F1=730Hz, F2=1090Hz
    // Vowel E: F1=530Hz, F2=1840Hz
    // Measured on the overtones of 220 Hz next to the formants (#529): 730
    // and 1840 Hz lie between overtones, where there is only leakage.
    // At 660 Hz (next to A's F1) A should be louder than E
    const mag_a_at_730 = goertzel_magnitude(&out_a, 660.0, sr);
    const mag_e_at_730 = goertzel_magnitude(&out_e, 660.0, sr);

    // At 1760 Hz (next to E's F2) E should be louder than A
    const mag_a_at_1840 = goertzel_magnitude(&out_a, 1760.0, sr);
    const mag_e_at_1840 = goertzel_magnitude(&out_e, 1760.0, sr);

    std.debug.print("\n[AC-1] A@660Hz={d:.4}, E@660Hz={d:.4}, A@1760Hz={d:.4}, E@1760Hz={d:.4}\n", .{
        mag_a_at_730, mag_e_at_730, mag_a_at_1840, mag_e_at_1840,
    });

    // A has stronger peak at its own F1 (730Hz)
    try std.testing.expect(mag_a_at_730 > mag_e_at_730);
    // E has stronger peak at its own F2 (1840Hz)
    try std.testing.expect(mag_e_at_1840 > mag_a_at_1840);
}

test "AC-2: morph t=0 to t=1 interpolates smoothly" {
    const sr: f32 = 44100.0;
    var eng = FormantEngine.init(sr);
    eng.set_note(220.0);

    // Settle the filter
    eng.set_morph(.a, .e, 0.0);
    for (0..20) |_| {
        var tmp: [BLOCK_SIZE]f32 = undefined;
        eng.process_block(&tmp);
    }

    // Process blocks at various morph positions and check smoothness
    const steps = 11;
    var rms_values: [steps]f32 = undefined;

    for (0..steps) |step| {
        const t: f32 = @as(f32, @floatFromInt(step)) / @as(f32, @floatFromInt(steps - 1));
        eng.set_morph(.a, .e, t);

        // Process several blocks to let filter settle after coefficient change
        for (0..5) |_| {
            var tmp: [BLOCK_SIZE]f32 = undefined;
            eng.process_block(&tmp);
        }

        // Measure RMS of one block
        var out: [BLOCK_SIZE]f32 = undefined;
        eng.process_block(&out);
        var sum_sq: f64 = 0.0;
        for (out) |s| {
            sum_sq += @as(f64, s) * @as(f64, s);
        }
        rms_values[step] = @floatCast(@sqrt(sum_sq / BLOCK_SIZE));
    }

    // Check that consecutive RMS values don't jump by more than 50%
    // (smooth morph = gradual timbral change, not abrupt)
    var max_ratio: f32 = 0.0;
    for (1..steps) |step| {
        if (rms_values[step - 1] > 0.001 and rms_values[step] > 0.001) {
            const ratio = if (rms_values[step] > rms_values[step - 1])
                rms_values[step] / rms_values[step - 1]
            else
                rms_values[step - 1] / rms_values[step];
            if (ratio > max_ratio) max_ratio = ratio;
        }
    }

    std.debug.print("\n[AC-2] morph smoothness: max RMS ratio={d:.3} (threshold: 3.0)\n", .{max_ratio});
    // A smooth morph should not have RMS jumps > 3x between adjacent steps
    try std.testing.expect(max_ratio < 3.0);
}

test "AC-N1: uses FormantFilter from WP-033 (compile-time verification)" {
    // If formant_filter import or types changed, this would fail to compile.
    const ff = formant_filter.FormantFilter.init(44100.0);
    _ = ff;
    // Also verify the engine embeds a FormantFilter
    const eng = FormantEngine.init(44100.0);
    _ = eng.formant;
}

test "all 5 vowels produce non-silent output" {
    const sr: f32 = 44100.0;
    const vowels = [_]Vowel{ .a, .e, .i, .o, .u };

    for (vowels) |vowel| {
        var eng = FormantEngine.init(sr);
        eng.set_note(220.0);
        eng.set_vowel(vowel);

        // Settle
        for (0..5) |_| {
            var tmp: [BLOCK_SIZE]f32 = undefined;
            eng.process_block(&tmp);
        }

        var out: [BLOCK_SIZE]f32 = undefined;
        eng.process_block(&out);

        var has_nonzero = false;
        for (out) |s| {
            if (s != 0.0) {
                has_nonzero = true;
                break;
            }
        }
        try std.testing.expect(has_nonzero);
    }
}

test "pulse exciter produces different timbre than saw" {
    const sr: f32 = 44100.0;

    var eng_saw = FormantEngine.init(sr);
    eng_saw.set_note(220.0);
    eng_saw.set_vowel(.a);

    var eng_pulse = FormantEngine.init(sr);
    eng_pulse.set_note(220.0);
    eng_pulse.set_vowel(.a);
    eng_pulse.set_exciter(.pulse);

    // Settle
    for (0..10) |_| {
        var tmp: [BLOCK_SIZE]f32 = undefined;
        eng_saw.process_block(&tmp);
        eng_pulse.process_block(&tmp);
    }

    var out_saw: [BLOCK_SIZE]f32 = undefined;
    var out_pulse: [BLOCK_SIZE]f32 = undefined;
    eng_saw.process_block(&out_saw);
    eng_pulse.process_block(&out_pulse);

    // Outputs should differ (different exciter harmonics)
    var differs = false;
    for (out_saw, out_pulse) |s, p| {
        if (@abs(s - p) > 0.001) {
            differs = true;
            break;
        }
    }
    try std.testing.expect(differs);
}

test "reset clears all state" {
    var eng = FormantEngine.init(44100.0);
    eng.set_note(440.0);

    // Feed signal
    for (0..20) |_| {
        var tmp: [BLOCK_SIZE]f32 = undefined;
        eng.process_block(&tmp);
    }

    // Phase should have advanced
    try std.testing.expect(eng.phase != 0.0);

    eng.reset();

    try std.testing.expectEqual(@as(f32, 0.0), eng.phase);
    // Filter state should be zero
    for (eng.formant.z1) |z| try std.testing.expectEqual(@as(f64, 0.0), z);
    for (eng.formant.z2) |z| try std.testing.expectEqual(@as(f64, 0.0), z);
}

test "set_morph at t=0 matches vowel from, t=1 matches vowel to" {
    const sr: f32 = 44100.0;

    // Engine with morph t=0 (= vowel A)
    var eng_morph = FormantEngine.init(sr);
    eng_morph.set_note(220.0);
    eng_morph.set_morph(.a, .e, 0.0);

    // Engine with fixed vowel A
    var eng_fixed = FormantEngine.init(sr);
    eng_fixed.set_note(220.0);
    eng_fixed.set_vowel(.a);

    // Coefficients should match
    for (0..formant_filter.NUM_BANDS) |b| {
        try std.testing.expectApproxEqAbs(eng_fixed.formant.coeffs[b].g, eng_morph.formant.coeffs[b].g, 1e-10);
    }
}

test "morph clamps t to [0, 1]" {
    // t=-1 should produce same coeffs as t=0
    var eng_neg = FormantEngine.init(44100.0);
    eng_neg.set_morph(.a, .e, -1.0);

    var eng_zero = FormantEngine.init(44100.0);
    eng_zero.set_morph(.a, .e, 0.0);

    for (0..formant_filter.NUM_BANDS) |b| {
        try std.testing.expectApproxEqAbs(eng_zero.formant.coeffs[b].g, eng_neg.formant.coeffs[b].g, 1e-10);
    }

    // t=2 should produce same coeffs as t=1
    var eng_over = FormantEngine.init(44100.0);
    eng_over.set_morph(.a, .e, 2.0);

    var eng_one = FormantEngine.init(44100.0);
    eng_one.set_morph(.a, .e, 1.0);

    for (0..formant_filter.NUM_BANDS) |b| {
        try std.testing.expectApproxEqAbs(eng_one.formant.coeffs[b].g, eng_over.formant.coeffs[b].g, 1e-10);
    }
}

// ── Benchmarks ──────────────────────────────────────────────────────

test "benchmark: formant engine static vowel 128 samples" {
    const strict = builtin.mode == .ReleaseFast or builtin.mode == .ReleaseSmall;
    var eng = FormantEngine.init(44100.0);
    eng.set_note(220.0);
    eng.set_vowel(.a);

    var out: [BLOCK_SIZE]f32 = undefined;

    // Warmup
    const warmup: usize = if (strict) 1000 else 100;
    for (0..warmup) |_| {
        eng.process_block(&out);
    }

    const iterations: u64 = if (strict) 500_000 else 1_000;
    var timer = std.time.Timer.start() catch unreachable;
    for (0..iterations) |_| {
        eng.process_block(&out);
        std.mem.doNotOptimizeAway(&out);
    }
    const elapsed_ns = timer.read();
    const ns_per_block = elapsed_ns / iterations;

    // Debug budget: exciter (~3000ns) + formant filter (~25000ns) = ~28000ns
    // 4x headroom for build server variability
    const budget_ns: u64 = 120000;
    std.debug.print("\n[WP-056] formant_engine static vowel A: {}ns/block (budget: {}ns)\n", .{ ns_per_block, budget_ns });
    try std.testing.expect(ns_per_block < budget_ns);
}

test "benchmark: formant engine morph A→E 128 samples" {
    const strict = builtin.mode == .ReleaseFast or builtin.mode == .ReleaseSmall;
    var eng = FormantEngine.init(44100.0);
    eng.set_note(220.0);

    var out: [BLOCK_SIZE]f32 = undefined;

    // Warmup
    const warmup: usize = if (strict) 1000 else 100;
    for (0..warmup) |_| {
        eng.set_morph(.a, .e, 0.5);
        eng.process_block(&out);
    }

    const iterations: u64 = if (strict) 500_000 else 1_000;
    var timer = std.time.Timer.start() catch unreachable;
    for (0..iterations) |iter| {
        // Continuously morph to include coefficient recalculation cost
        const t: f32 = @as(f32, @floatFromInt(iter % 100)) / 100.0;
        eng.set_morph(.a, .e, t);
        eng.process_block(&out);
        std.mem.doNotOptimizeAway(&out);
    }
    const elapsed_ns = timer.read();
    const ns_per_block = elapsed_ns / iterations;

    // Morph adds set_morph() overhead (5x make_coeffs) per block
    const budget_ns: u64 = 150000;
    std.debug.print("\n[WP-056] formant_engine morph A→E: {}ns/block (budget: {}ns)\n", .{ ns_per_block, budget_ns });
    try std.testing.expect(ns_per_block < budget_ns);
}

test "benchmark: formant engine 64 voices" {
    const strict = builtin.mode == .ReleaseFast or builtin.mode == .ReleaseSmall;
    var engines: [64]FormantEngine = undefined;
    for (&engines, 0..) |*eng, vi| {
        eng.* = FormantEngine.init(44100.0);
        // Spread across different notes (C2..C7 range)
        const freq = 65.41 * std.math.pow(f32, 2.0, @as(f32, @floatFromInt(vi)) / 12.0);
        eng.set_note(freq);
        // Alternate vowels
        const vowels = [_]Vowel{ .a, .e, .i, .o, .u };
        eng.set_vowel(vowels[vi % 5]);
    }

    var out: [BLOCK_SIZE]f32 = undefined;

    // Warmup
    for (0..100) |_| {
        for (&engines) |*eng| {
            eng.process_block(&out);
        }
    }

    const iterations: u64 = if (strict) 10_000 else 1_000;
    var timer = std.time.Timer.start() catch unreachable;
    for (0..iterations) |_| {
        for (&engines) |*eng| {
            eng.process_block(&out);
            std.mem.doNotOptimizeAway(&out);
        }
    }
    const elapsed_ns = timer.read();
    const ns_per_iteration = elapsed_ns / iterations;

    // 64 voices × ~28000ns/voice (debug) = ~1.8M ns, ×4 headroom
    const budget_ns: u64 = 8_000_000;
    const ns_per_voice = ns_per_iteration / 64;
    std.debug.print("\n[WP-056] formant_engine 64 voices: {}ns total, {}ns/voice (budget: {}ns total)\n", .{
        ns_per_iteration, ns_per_voice, budget_ns,
    });
    try std.testing.expect(ns_per_iteration < budget_ns);
}

test "formant engine: each vowel on each note at the loudness of the saw it filters, its pitch at rest and bent (K-weighted, within 0.5 dB)" {
    const sr: f32 = 48000.0;
    const w = k_weighting.Weighting.init(sr);
    const loud = struct {
        fn f(x: []const f32, weighting: k_weighting.Weighting) f64 {
            // BS.1770's two stages in the time domain.
            var s = weighting.shelf;
            var h = weighting.highpass;
            var zs = [2]f64{ 0, 0 };
            var zh = [2]f64{ 0, 0 };
            var p: f64 = 0.0;
            for (x, 0..) |v, i| {
                const a = s.b[0] * v + zs[0];
                zs[0] = s.b[1] * v - s.a[0] * a + zs[1];
                zs[1] = s.b[2] * v - s.a[1] * a;
                const b = h.b[0] * a + zh[0];
                zh[0] = h.b[1] * a - h.a[0] * b + zh[1];
                zh[1] = h.b[2] * a - h.a[1] * b;
                if (i >= 9600) p += b * b;
            }
            _ = &s;
            _ = &h;
            return 10.0 * std.math.log10(p / @as(f64, @floatFromInt(x.len - 9600)));
        }
    }.f;
    const total = 48000;
    var out: [total]f32 = undefined;
    var saw: [total]f32 = undefined;
    // Bent: the pitch moves in every block, by next to nothing or from two
    // semitones away. The level went missing there: 10 to 14 dB louder.
    for ([_]f32{ 65.41, 130.81, 261.63, 523.25 }) |hz| for ([_]?f32{ null, 1.0, 1.1224621, 0.8908987 }) |bend| {
        for ([_][2]Vowel{ .{ .a, .e }, .{ .i, .u }, .{ .o, .a } }) |pair| {
            var e = FormantEngine.init(sr);
            var ramp: [BLOCK_SIZE]f32 = undefined;
            @memset(&ramp, bend orelse 1.0);
            const sounds = hz * (bend orelse 1.0);
            var phase: f32 = 0.0;
            var at: usize = 0;
            while (at + BLOCK_SIZE <= total) : (at += BLOCK_SIZE) {
                e.set_note(hz);
                e.set_morph(pair[0], pair[1], 0.35);
                e.process(out[at..][0..BLOCK_SIZE], if (bend != null) &ramp else null, if (bend != null) &ramp else null);
                oscillator.process_block(&phase, sounds / sr, .saw, saw[at..][0..BLOCK_SIZE]);
            }
            const diff = loud(&out, w) - loud(&saw, w);
            if (@abs(diff) >= 0.5 or bend == null) std.debug.print("\n[formant] {s}/{s} at {d:.0} Hz, {s}: {d:.2} dB against the saw\n", .{ @tagName(pair[0]), @tagName(pair[1]), sounds, if (bend == null) "at rest" else "bent", diff });
            try std.testing.expect(@abs(diff) < 0.5);
        }
    };
}

test "formant engine: while its pitch goes, its level goes in a straight line from block to block" {
    // Up an octave from C3 in half a second and back. What the level does is
    // the output over the same filters' output without it.
    const sr: f32 = 48000.0;
    const blocks = 376;
    var e = FormantEngine.init(sr);
    var steepest: f64 = 0.0;
    var highest: f64 = 0.0;
    var lowest: f64 = 1e9;
    var last: f64 = 0.0;
    for (0..blocks) |b| {
        const way = @as(f32, @floatFromInt(if (b < blocks / 2) b else blocks - b)) / (blocks / 2);
        const next = @as(f32, @floatFromInt(if (b + 1 < blocks / 2) b + 1 else blocks - b - 1)) / (blocks / 2);
        var ramp: [BLOCK_SIZE]f32 = undefined;
        for (&ramp, 1..) |*r, i| r.* = std.math.exp2(way + (next - way) * @as(f32, @floatFromInt(i)) / BLOCK_SIZE);
        e.set_note(130.81);
        e.set_morph(.a, .e, 0.35);
        var bare = e;
        var exciter: [BLOCK_SIZE]f32 = undefined;
        var dry: [BLOCK_SIZE]f32 = undefined;
        oscillator.process_block_ramp_n(&bare.phase, bare.phase_inc, &ramp, .saw, &exciter);
        bare.formant.process_block(&exciter, &dry);
        var out: [BLOCK_SIZE]f32 = undefined;
        e.process(&out, &ramp, &ramp);
        for (out, dry, 0..) |y, x, i| {
            // Where the sound crosses zero there is no telling.
            if (@abs(x) < 0.01) {
                last = 0.0;
                continue;
            }
            const gain = @as(f64, y) / x;
            highest = @max(highest, gain);
            lowest = @min(lowest, gain);
            if (last > 0.0 and b + i > 0) steepest = @max(steepest, @abs(gain / last - 1.0));
            last = gain;
        }
    }
    std.debug.print("\n[formant] an octave up and back: the level between {d:.2} and {d:.2} dB, at most {d:.6} of itself a sample\n", .{ 20.0 * std.math.log10(lowest), 20.0 * std.math.log10(highest), steepest });
    // It does move: otherwise the rest says nothing.
    try std.testing.expect(highest > 1.1 * lowest);
    // The level is worked out anew once a block, for every cent. Were the
    // whole way between the lowest and the highest done in one block, it
    // would go by this much a sample; a jump is that 128 times over.
    try std.testing.expect(steepest <= (highest / lowest - 1.0) / BLOCK_SIZE * 1.01);
}

test "formant engine: short blocks give what whole blocks give, sample for sample" {
    // It ran through BLOCK_SIZE samples whatever was asked for: of a block of
    // 32 the other 96 were lost, three quarters of the sound.
    const total = 64 * BLOCK_SIZE;
    var whole: [total]f32 = undefined;
    var short: [total]f32 = undefined;
    for ([_]*[total]f32{ &whole, &short }, [_][]const usize{ &.{BLOCK_SIZE}, &.{ 32, 1, 63, 17, 128 } }) |out, lengths| {
        var e = FormantEngine.init(48000.0);
        e.set_note(130.81);
        e.set_morph(.a, .e, 0.35);
        var at: usize = 0;
        var turn: usize = 0;
        while (at < total) : (turn += 1) {
            const n = @min(lengths[turn % lengths.len], total - at);
            e.process(out[at..][0..n], null, null);
            at += n;
        }
    }
    var peak: f32 = 0.0;
    for (whole) |v| peak = @max(peak, @abs(v));
    try std.testing.expect(peak > 0.1);
    try std.testing.expectEqualSlices(f32, &whole, &short);
}

test "formant engine: below its lowest note the level stays what it is there, and is what a lower note needs" {
    // Within a tenth of a decibel of what the sum itself gives at 4 Hz.
    const pairs = [_][2]Vowel{ .{ .a, .e }, .{ .e, .i }, .{ .i, .o }, .{ .o, .u } };
    var worst: f64 = 0.0;
    for ([_]ExciterType{ .saw, .pulse }) |exciter| for (pairs) |pair| for (0..5) |k| {
        var e = FormantEngine.init(48000.0);
        e.set_exciter(exciter);
        e.set_morph(pair[0], pair[1], 0.25 * @as(f32, @floatFromInt(k)));
        e.follow_level(1.0);
        const held = e.level;
        e.update_level(FormantEngine.LEVEL_LOWEST_HZ);
        try std.testing.expectEqual(e.level, held);
        e.update_level(4.0);
        worst = @max(worst, @abs(20.0 * std.math.log10(@as(f64, e.level) / held)));
    };
    std.debug.print("\n[formant] the level held below {d:.0} Hz is {d:.3} dB off that of 4 Hz at most\n", .{ FormantEngine.LEVEL_LOWEST_HZ, worst });
    try std.testing.expect(worst < 0.1);
}

test "formant engine: the level where an overtone falls on half the rate is the one a cent beside it" {
    // There the overtone's tangent has no value. It is not heard (the sum
    // ends at 20 kHz or 0.45 of the rate), and it must not be felt either.
    var worst: f64 = 0.0;
    var worst_hz: f64 = 0.0;
    var checked: usize = 0;
    for ([_]f32{ 44100.0, 48000.0, 88200.0, 96000.0, 176400.0, 192000.0 }) |rate| for ([_]ExciterType{ .saw, .pulse }) |exciter| {
        var e = FormantEngine.init(rate);
        e.set_exciter(exciter);
        e.set_morph(.a, .e, 0.35);
        const cent: f32 = @floatCast(@exp2(@as(f64, 1.0) / 1200.0));
        var k: f32 = 1.0;
        while (rate / 2.0 / k >= FormantEngine.LEVEL_LOWEST_HZ) : (k += 1.0) {
            const hz = rate / 2.0 / k;
            // Above there is no overtone to take a level from.
            if (hz * cent >= @min(20000.0, 0.45 * rate)) continue;
            e.update_level(hz);
            const here: f64 = e.level;
            for ([_]f32{ hz / cent, hz * cent }) |beside| {
                e.update_level(beside);
                const off = @abs(20.0 * std.math.log10(here / e.level));
                if (off > worst) {
                    worst = off;
                    worst_hz = hz;
                }
            }
            checked += 1;
        }
    };
    std.debug.print("\n[formant] {d} pitches with an overtone on half the rate: {d:.3} dB beside their neighbours at most, at {d:.2} Hz\n", .{ checked, worst, worst_hz });
    try std.testing.expect(checked > 10_000);
    // What a cent may change (LEVEL_STEP).
    try std.testing.expect(worst <= 0.23);
}
