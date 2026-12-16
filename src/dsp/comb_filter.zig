const std = @import("std");
const builtin = @import("builtin");
const fractional_delay = @import("utilities/fractional_delay.zig");

// -- Comb Filter (WP-032) ----------------------------------------------------
// Delay-based feedback comb filter for resonant/metallic timbres.
// No heap allocation in audio path: delay line is fully preallocated.
// Buffer size is power-of-2 so read/write wrap uses a cheap bit mask.

pub const MAX_DELAY: u32 = 4096; // Power-of-2 for fast modulo via mask.
pub const BLOCK_SIZE: usize = 128;

// -- Tuned comb ---------------------------------------------------------------
// The comb above runs on a whole number of samples. As a filter that is set
// by frequency this is not enough: sample_rate / frequency is rounded down,
// so the resonance sits at 3200 Hz when 3100 Hz is asked for (+55 cents), a
// keytracked comb is out of tune in the upper octaves, and a sweep moves in
// audible steps. The damping lowpass in the loop adds its own delay on top
// (four samples at a damping of 0.8, about 60 cents flat at 440 Hz).
//
// The tuned comb reads the delay line at a fractional position with a
// fifth-order Lagrange interpolator (six points: flat within 0.05 dB up to
// 8 kHz at any fraction, so the brightness of the resonance does not depend
// on where the pitch falls between two samples), takes its delay per sample,
// and shortens the line by the phase delay of the damping lowpass at the
// fundamental, so the pitch stays where the frequency says.

/// Shortest loop the six-point interpolator can read (16 kHz at 48 kHz).
pub const MIN_TUNED_DELAY: f32 = 3.0;
/// Longest loop: three points beyond the read position stay inside the line.
pub const MAX_TUNED_DELAY: f32 = @as(f32, @floatFromInt(MAX_DELAY)) - 4.0;
/// Largest pole of the damping lowpass (damping of 0.99 and above).
const MAX_DAMPING_POLE: f32 = 0.99;

/// Phase delay in samples of the damping lowpass y += (1 - a) (x - y) at
/// `omega` radians per sample, where the pole `a` is the damping amount.
pub fn dampingPhaseDelay(damping: f32, omega: f32) f32 {
    const a = std.math.clamp(damping, 0.0, MAX_DAMPING_POLE);
    if (a < 1.0e-5 or omega < 1.0e-6) return a / (1.0 - a);
    return std.math.atan2(a * @sin(omega), 1.0 - a * @cos(omega)) / omega;
}

pub const CombFilter = struct {
    const Self = @This();

    delay_line: [MAX_DELAY]f32,
    write_pos: u32,
    delay_samples: u32,
    feedback: f32,
    max_delay: u32,
    /// LP filter state for Karplus-Strong mode (string damping)
    lp_state: f32 = 0.0,
    /// Phase delay of the damping lowpass the tuned loop was last shortened
    /// by; negative until the first tuned block.
    loop_filter_delay: f32 = -1.0,
    /// Started into a signal that is already sounding (a change of the filter
    /// type, #539): the line is empty, and one period in the first echo would
    /// set in with the input of a period ago, a step. It fades in over the
    /// period after it; `since_start` counts the samples.
    into_signal: bool = false,
    since_start: u32 = 0,

    /// What sounded in the middle goes on at two sides: this one is the left
    /// from here on, `right` the other, each as loud as its side is.
    pub fn part(self: *Self, right: *Self, to_left: f32, to_right: f32) void {
        right.* = self.*;
        inline for (.{ self, right }, .{ to_left, to_right }) |side, gain| {
            for (&side.delay_line) |*x| x.* *= gain;
            side.lp_state *= gain;
        }
    }

    /// max_delay is clamped into [1, MAX_DELAY-1].
    pub fn init(max_delay: u32) Self {
        const clamped_max = std.math.clamp(max_delay, @as(u32, 1), MAX_DELAY - 1);
        return .{
            .delay_line = [_]f32{0.0} ** MAX_DELAY,
            .write_pos = 0,
            .delay_samples = @min(@as(u32, 256), clamped_max),
            .feedback = 0.5,
            .max_delay = clamped_max,
        };
    }

    pub fn reset(self: *Self) void {
        self.delay_line = [_]f32{0.0} ** MAX_DELAY;
        self.write_pos = 0;
        self.lp_state = 0.0;
        self.loop_filter_delay = -1.0;
        self.into_signal = false;
        self.since_start = 0;
    }

    /// After a reset: the comb comes into a signal that is already sounding,
    /// not at the start of a note (where its first echo is the pluck).
    pub fn start_into_signal(self: *Self) void {
        self.into_signal = true;
        self.since_start = 0;
    }

    pub fn set_delay(self: *Self, samples: u32) void {
        self.delay_samples = @min(samples, self.max_delay);
    }

    pub fn set_feedback(self: *Self, fb: f32) void {
        self.feedback = std.math.clamp(fb, -1.0, 1.0);
    }

    /// Fast tanh for feedback saturation.
    inline fn fast_tanh(x: f32) f32 {
        const x2 = x * x;
        return x * (15.0 + x2) / (15.0 + 6.0 * x2);
    }

    pub inline fn process_sample(self: *Self, input: f32) f32 {
        const mask: u32 = MAX_DELAY - 1;
        const write_idx = self.write_pos & mask;
        const read_idx = (self.write_pos -% self.delay_samples) & mask;

        // Read from delay line (the loop signal)
        const delayed = self.delay_line[read_idx];

        // Feedback path: saturation + gain clamp (prevents runaway)
        const fb_signal = fast_tanh(delayed) * self.feedback;

        // Input trim -6dB: exciter enters gently, loop dominates
        const trimmed_input = input * 0.5;

        // Write ONLY the conditioned loop signal back (not dry+wet sum)
        // This is the key fix: exciter feeds IN, loop circulates SEPARATELY
        self.delay_line[write_idx] = fb_signal + trimmed_input;

        // Output: mix of exciter and resonant loop
        self.write_pos = (self.write_pos +% 1) & mask;
        return delayed + trimmed_input;
    }

    pub fn process_block(self: *Self, in_buf: *const [BLOCK_SIZE]f32, out_buf: *[BLOCK_SIZE]f32) void {
        for (in_buf, out_buf) |sample, *out| {
            out.* = self.process_sample(sample);
        }
    }

    /// Karplus-Strong variant: 1-pole LP in feedback path creates string damping.
    /// damping: 0.0 = no damping (infinite sustain), 1.0 = maximum damping (fast decay).
    /// This turns the comb filter into a physical string model.
    pub inline fn process_sample_ks(self: *Self, input: f32, damping: f32) f32 {
        const mask: u32 = MAX_DELAY - 1;
        const write_idx = self.write_pos & mask;
        const read_idx = (self.write_pos -% self.delay_samples) & mask;

        // Read loop signal
        const delayed = self.delay_line[read_idx];

        // Damping LP in feedback path (KS string model)
        // alpha controls how much high-frequency content survives each loop
        const alpha = std.math.clamp(1.0 - damping, 0.01, 1.0);
        self.lp_state = self.lp_state + alpha * (delayed - self.lp_state);

        // Feedback: saturated + gain-clamped loop signal
        const fb_signal = fast_tanh(self.lp_state) * self.feedback;

        // Input trim -6dB
        const trimmed_input = input * 0.5;

        // Write conditioned loop signal back (exciter + damped feedback)
        self.delay_line[write_idx] = fb_signal + trimmed_input;

        // Output: damped loop + exciter
        self.write_pos = (self.write_pos +% 1) & mask;
        return delayed + trimmed_input;
    }

    pub fn process_block_ks(self: *Self, in_buf: []const f32, out_buf: []f32, damping: f32) void {
        for (in_buf, out_buf) |sample, *out| {
            out.* = self.process_sample_ks(sample, damping);
        }
    }

    /// The delay line `delay` samples back, `delay` in
    /// [MIN_TUNED_DELAY, MAX_TUNED_DELAY] with any fraction.
    inline fn read_fractional(self: *const Self, delay: f32) f32 {
        return fractional_delay.read(MAX_DELAY, &self.delay_line, self.write_pos, delay);
    }

    /// One sample of the tuned comb. `delay` is the length of the delay line
    /// in samples, `damping` 0..1 the lowpass in the loop (0 = plain comb),
    /// `drive` 0..1 how hard the loop is driven into its saturation.
    pub inline fn process_sample_tuned(self: *Self, input: f32, delay: f32, damping: f32, drive: f32) f32 {
        const push = 1.0 + 3.0 * std.math.clamp(drive, 0.0, 1.0);
        return self.tick_tuned(input, delay, damping, push, 1.0 / push);
    }

    /// process_sample_tuned with the drive already turned into the gain into
    /// the saturation and its inverse (constant over a block).
    inline fn tick_tuned(self: *Self, input: f32, delay: f32, damping: f32, push: f32, inv_push: f32) f32 {
        const mask: u32 = MAX_DELAY - 1;
        const read_delay = std.math.clamp(delay, MIN_TUNED_DELAY, MAX_TUNED_DELAY);
        var delayed = self.read_fractional(read_delay);
        if (self.into_signal) {
            // The first echo fades in over the period after it arrives.
            const n: f32 = @floatFromInt(self.since_start);
            delayed *= std.math.clamp((n - read_delay) / read_delay, 0.0, 1.0);
            self.since_start += 1;
            if (n >= 2.0 * read_delay) self.into_signal = false;
        }

        // Damping lowpass; with a pole of zero it passes the sample through.
        const pole = std.math.clamp(damping, 0.0, MAX_DAMPING_POLE);
        self.lp_state += (1.0 - pole) * (delayed - self.lp_state);

        // Saturation in the loop. The drive raises the level the loop meets
        // the curve with and takes the gain out again, so the small-signal
        // loop gain stays `feedback` and only the saturation sets in earlier.
        const fb_signal = fast_tanh(self.lp_state * push) * (inv_push * self.feedback);

        const trimmed_input = input * 0.5;
        self.delay_line[self.write_pos & mask] = fb_signal + trimmed_input;
        self.write_pos = (self.write_pos +% 1) & mask;
        // The output is taken behind the damping lowpass. The Karplus-Strong
        // variant above says so in its comment and returns the undamped line:
        // there the damping reached the feedback only, the sound hardly got
        // darker, and the teeth of the direct path (set by the line alone)
        // and of the feedback (line plus lowpass) drifted apart.
        return self.lp_state + trimmed_input;
    }

    /// A block of the tuned comb with the resonance at `freq_hz[i]`.
    /// `damping` and `freq_hz` may move from sample to sample.
    pub fn process_block_tuned(
        self: *Self,
        in_buf: []const f32,
        out_buf: []f32,
        freq_hz: []const f32,
        damping: []const f32,
        drive: f32,
        sample_rate: f32,
    ) void {
        const n = in_buf.len;
        if (n == 0) return;
        const two_pi: f32 = 2.0 * std.math.pi;
        // The delay of the damping lowpass at the fundamental moves slowly:
        // computed for the end of the block and approached in a straight line.
        const target = dampingPhaseDelay(damping[n - 1], two_pi * freq_hz[n - 1] / sample_rate);
        var compensation = if (self.loop_filter_delay < 0.0) target else self.loop_filter_delay;
        const step = (target - compensation) / @as(f32, @floatFromInt(n));
        const push = 1.0 + 3.0 * std.math.clamp(drive, 0.0, 1.0);
        const inv_push = 1.0 / push;
        for (in_buf, out_buf, freq_hz, damping) |sample, *out, freq, damp| {
            compensation += step;
            const period = sample_rate / @max(freq, 1.0);
            out.* = self.tick_tuned(sample, period - compensation, damp, push, inv_push);
        }
        self.loop_filter_delay = target;
    }
};

// -- Tests --------------------------------------------------------------------

// The input enters the loop at half level (-6 dB) and is heard directly at
// the same level; the output is that direct part plus what comes back out of
// the delay line. The feedback acts on what is written back, through the
// saturation, so the first echo is the input itself and the feedback shows
// from the second echo on.

test "AC-1: impulse echoes exactly at delay_samples" {
    var comb = CombFilter.init(MAX_DELAY - 1);
    comb.set_delay(32);
    comb.set_feedback(0.75);
    comb.reset();

    try std.testing.expectApproxEqAbs(@as(f32, 0.5), comb.process_sample(1.0), 1e-6);
    for (0..31) |_| {
        try std.testing.expectApproxEqAbs(@as(f32, 0.0), comb.process_sample(0.0), 1e-6);
    }
    // First echo: the trimmed input, one delay later.
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), comb.process_sample(0.0), 1e-6);
    for (0..31) |_| {
        try std.testing.expectApproxEqAbs(@as(f32, 0.0), comb.process_sample(0.0), 1e-6);
    }
    // Second echo: once through the saturation and the feedback gain.
    const once_round = 0.5 * (15.0 + 0.25) / (15.0 + 6.0 * 0.25) * 0.75;
    try std.testing.expectApproxEqAbs(@as(f32, once_round), comb.process_sample(0.0), 1e-6);
}

test "comb: started into a sounding signal, its first echo fades in instead of jumping (#539)" {
    // A sine mid-cycle and an empty line: one period in, the echo of the
    // input of a period ago set in at once.
    const sr: f32 = 48000.0;
    const period: f32 = 32.0;
    var freq: [256]f32 = undefined;
    var damp: [256]f32 = undefined;
    var in: [256]f32 = undefined;
    for (&freq, &damp, &in, 0..) |*f, *d, *x, i| {
        f.* = sr / period;
        d.* = 0.0;
        x.* = 0.3 * @sin(2.0 * std.math.pi * 330.0 * @as(f32, @floatFromInt(i)) / sr + 1.0);
    }
    var worst = [2]f32{ 0.0, 0.0 };
    for ([_]bool{ false, true }, 0..) |into, k| {
        var comb = CombFilter.init(MAX_DELAY - 1);
        comb.set_feedback(0.33);
        comb.reset();
        if (into) comb.start_into_signal();
        var out: [256]f32 = undefined;
        comb.process_block_tuned(&in, &out, &freq, &damp, 0.0, sr);
        var i: usize = 4;
        while (i < out.len) : (i += 1) {
            const d4 = out[i] - 4.0 * out[i - 1] + 6.0 * out[i - 2] - 4.0 * out[i - 3] + out[i - 4];
            worst[k] = @max(worst[k], @abs(d4));
        }
    }
    // Into the signal it stands out no more than a tenth of the jump.
    try std.testing.expect(worst[1] < 0.1 * worst[0]);
}

test "AC-2: feedback=0 gives one echo and no more" {
    var comb = CombFilter.init(MAX_DELAY - 1);
    comb.set_delay(48);
    comb.set_feedback(0.0);
    comb.reset();

    try std.testing.expectApproxEqAbs(@as(f32, 0.5), comb.process_sample(1.0), 1e-6);
    for (0..47) |_| {
        try std.testing.expectApproxEqAbs(@as(f32, 0.0), comb.process_sample(0.0), 1e-6);
    }
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), comb.process_sample(0.0), 1e-6);
    for (0..200) |_| {
        try std.testing.expectApproxEqAbs(@as(f32, 0.0), comb.process_sample(0.0), 1e-6);
    }
}

test "AC-N1: feedback is clamped to [-1.0, 1.0]" {
    var comb = CombFilter.init(MAX_DELAY - 1);
    comb.set_feedback(5.0);
    try std.testing.expectEqual(@as(f32, 1.0), comb.feedback);

    comb.set_feedback(-5.0);
    try std.testing.expectEqual(@as(f32, -1.0), comb.feedback);
}

test "AC-N2: no NaN/Inf with high feedback over long run" {
    var comb = CombFilter.init(MAX_DELAY - 1);
    comb.set_delay(64);
    comb.set_feedback(0.99);
    comb.reset();

    for (0..10_000) |i| {
        const input: f32 = if (i == 0) 1.0 else 0.0;
        const out = comb.process_sample(input);
        try std.testing.expect(!std.math.isNan(out));
        try std.testing.expect(!std.math.isInf(out));
    }
}

test "process_block matches process_sample loop" {
    var comb_block = CombFilter.init(MAX_DELAY - 1);
    var comb_sample = CombFilter.init(MAX_DELAY - 1);
    comb_block.set_delay(37);
    comb_sample.set_delay(37);
    comb_block.set_feedback(0.62);
    comb_sample.set_feedback(0.62);

    var input: [BLOCK_SIZE]f32 = undefined;
    var phase: f32 = 0.0;
    for (&input) |*s| {
        s.* = @sin(2.0 * std.math.pi * phase) * 0.25;
        phase += 440.0 / 48000.0;
        if (phase >= 1.0) phase -= 1.0;
    }

    var out_block: [BLOCK_SIZE]f32 = undefined;
    comb_block.process_block(&input, &out_block);

    var out_sample: [BLOCK_SIZE]f32 = undefined;
    for (input, &out_sample) |s, *o| {
        o.* = comb_sample.process_sample(s);
    }

    for (out_block, out_sample) |a, b| {
        try std.testing.expectApproxEqAbs(a, b, 1e-6);
    }
}

test "benchmark: comb fixed delay 128 samples" {
    var comb = CombFilter.init(MAX_DELAY - 1);
    comb.set_delay(240);
    comb.set_feedback(0.7);

    var input: [BLOCK_SIZE]f32 = undefined;
    var phase: f32 = 0.0;
    for (&input) |*s| {
        s.* = @sin(2.0 * std.math.pi * phase) * 0.4;
        phase += 220.0 / 48000.0;
        if (phase >= 1.0) phase -= 1.0;
    }
    var output: [BLOCK_SIZE]f32 = undefined;

    for (0..2000) |_| comb.process_block(&input, &output);

    const iterations: u64 = switch (builtin.mode) {
        .Debug => 80_000,
        .ReleaseSafe => 150_000,
        .ReleaseFast, .ReleaseSmall => 300_000,
    };
    var timer = std.time.Timer.start() catch unreachable;
    for (0..iterations) |_| {
        comb.process_block(&input, &output);
        std.mem.doNotOptimizeAway(&output);
    }
    const ns_per_block = timer.read() / iterations;

    const budget_ns: u64 = switch (builtin.mode) {
        .Debug => 130_000,
        .ReleaseSafe => 10_000,
        .ReleaseFast, .ReleaseSmall => 400,
    };
    std.debug.print("\n[WP-032] comb fixed delay: {}ns/block (budget: {}ns, mode={s})\n", .{
        ns_per_block,
        budget_ns,
        @tagName(builtin.mode),
    });
    try std.testing.expect(ns_per_block < budget_ns);
}

test "benchmark: comb modulated delay 128 samples" {
    var comb = CombFilter.init(MAX_DELAY - 1);
    comb.set_delay(240);
    comb.set_feedback(0.5);

    var input: [BLOCK_SIZE]f32 = undefined;
    var phase: f32 = 0.0;
    for (&input) |*s| {
        s.* = @sin(2.0 * std.math.pi * phase) * 0.35;
        phase += 330.0 / 48000.0;
        if (phase >= 1.0) phase -= 1.0;
    }
    var output: [BLOCK_SIZE]f32 = undefined;

    for (0..2000) |i| {
        comb.set_delay(80 + @as(u32, @intCast(i & 255)));
        comb.process_block(&input, &output);
    }

    const iterations: u64 = switch (builtin.mode) {
        .Debug => 70_000,
        .ReleaseSafe => 120_000,
        .ReleaseFast, .ReleaseSmall => 250_000,
    };
    var timer = std.time.Timer.start() catch unreachable;
    for (0..iterations) |i| {
        comb.set_delay(80 + @as(u32, @intCast(i & 255)));
        comb.process_block(&input, &output);
        std.mem.doNotOptimizeAway(&output);
    }
    const ns_per_block = timer.read() / iterations;

    const budget_ns: u64 = switch (builtin.mode) {
        .Debug => 120_000,
        .ReleaseSafe => 15_000,
        .ReleaseFast, .ReleaseSmall => 600,
    };
    std.debug.print("\n[WP-032] comb modulated delay: {}ns/block (budget: {}ns, mode={s})\n", .{
        ns_per_block,
        budget_ns,
        @tagName(builtin.mode),
    });
    try std.testing.expect(ns_per_block < budget_ns);
}

test "benchmark: comb feedback 0.99 128 samples" {
    var comb = CombFilter.init(MAX_DELAY - 1);
    comb.set_delay(200);
    comb.set_feedback(0.99);

    var input: [BLOCK_SIZE]f32 = [_]f32{0.0} ** BLOCK_SIZE;
    input[0] = 1.0;
    var output: [BLOCK_SIZE]f32 = undefined;

    for (0..2000) |_| comb.process_block(&input, &output);

    const iterations: u64 = switch (builtin.mode) {
        .Debug => 70_000,
        .ReleaseSafe => 120_000,
        .ReleaseFast, .ReleaseSmall => 250_000,
    };
    var timer = std.time.Timer.start() catch unreachable;
    for (0..iterations) |_| {
        comb.process_block(&input, &output);
        std.mem.doNotOptimizeAway(&output);
    }
    const ns_per_block = timer.read() / iterations;

    const budget_ns: u64 = switch (builtin.mode) {
        .Debug => 120_000,
        .ReleaseSafe => 12_000,
        .ReleaseFast, .ReleaseSmall => 500,
    };
    std.debug.print("\n[WP-032] comb feedback 0.99: {}ns/block (budget: {}ns, mode={s})\n", .{
        ns_per_block,
        budget_ns,
        @tagName(builtin.mode),
    });
    try std.testing.expect(ns_per_block < budget_ns);
}

test "benchmark: comb 64 voices scaling" {
    const voice_count: usize = 64;
    var voices: [voice_count]CombFilter = undefined;
    for (&voices, 0..) |*v, i| {
        v.* = CombFilter.init(MAX_DELAY - 1);
        v.set_delay(120 + @as(u32, @intCast(i)));
        v.set_feedback(0.6);
    }

    var input: [BLOCK_SIZE]f32 = undefined;
    var phase: f32 = 0.0;
    for (&input) |*s| {
        s.* = @sin(2.0 * std.math.pi * phase) * 0.2;
        phase += 110.0 / 48000.0;
        if (phase >= 1.0) phase -= 1.0;
    }

    var output: [BLOCK_SIZE]f32 = undefined;

    for (0..500) |_| {
        for (&voices) |*v| v.process_block(&input, &output);
    }

    const iterations: u64 = switch (builtin.mode) {
        .Debug => 600,
        .ReleaseSafe => 1_500,
        .ReleaseFast, .ReleaseSmall => 4_000,
    };
    var timer = std.time.Timer.start() catch unreachable;
    for (0..iterations) |_| {
        for (&voices) |*v| {
            v.process_block(&input, &output);
        }
        std.mem.doNotOptimizeAway(&output);
    }
    const ns_total = timer.read() / iterations;

    const budget_ns: u64 = switch (builtin.mode) {
        .Debug => 8_000_000,
        .ReleaseSafe => 400_000,
        .ReleaseFast, .ReleaseSmall => 25_000,
    };
    std.debug.print("\n[WP-032] comb 64 voices: {}ns/block (budget: {}ns, mode={s})\n", .{
        ns_total,
        budget_ns,
        @tagName(builtin.mode),
    });
    try std.testing.expect(ns_total < budget_ns);
}

test "benchmark: comb delay modulation discontinuities" {
    var comb = CombFilter.init(MAX_DELAY - 1);
    comb.set_delay(32);
    comb.set_feedback(0.35);
    comb.reset();

    var phase: f32 = 0.0;
    var prev = comb.process_sample(0.0);
    var discontinuities: u32 = 0;
    var delay: u32 = 32;
    var direction: i32 = 1;

    // 1 second at 48kHz
    for (0..48_000) |i| {
        if ((i % 256) == 0) {
            if (delay >= 40) direction = -1;
            if (delay <= 24) direction = 1;
            delay = @as(u32, @intCast(@as(i32, @intCast(delay)) + direction));
            comb.set_delay(delay);
        }

        const input = @sin(2.0 * std.math.pi * phase) * 0.2;
        phase += 440.0 / 48000.0;
        if (phase >= 1.0) phase -= 1.0;

        const out = comb.process_sample(input);
        const jump = @abs(out - prev);
        if (jump > 0.8) discontinuities += 1;
        prev = out;
    }

    std.debug.print("\n[WP-032] comb modulation discontinuities: {}\n", .{discontinuities});
    try std.testing.expectEqual(@as(u32, 0), discontinuities);
}

test "KS: impulse decays exponentially" {
    var comb = CombFilter.init(MAX_DELAY - 1);
    comb.set_delay(100);
    comb.set_feedback(0.9);
    comb.reset();

    // Feed impulse
    // The direct part: the input at half level.
    const first = comb.process_sample_ks(1.0, 0.5);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), first, 1e-6);

    // Let it ring — measure amplitude at 1000 and 5000 samples
    for (0..999) |_| _ = comb.process_sample_ks(0.0, 0.5);
    var amp_1k: f32 = 0;
    for (0..100) |_| {
        const out = comb.process_sample_ks(0.0, 0.5);
        if (@abs(out) > amp_1k) amp_1k = @abs(out);
    }

    for (0..3900) |_| _ = comb.process_sample_ks(0.0, 0.5);
    var amp_5k: f32 = 0;
    for (0..100) |_| {
        const out = comb.process_sample_ks(0.0, 0.5);
        if (@abs(out) > amp_5k) amp_5k = @abs(out);
    }

    // Later amplitude must be smaller (exponential decay)
    try std.testing.expect(amp_5k < amp_1k);
}

test "KS: damping=0 decays slower than damping=0.8" {
    // With damping=0 (clean feedback), decay should be slower than damping=0.8
    var comb_clean = CombFilter.init(MAX_DELAY - 1);
    var comb_damp = CombFilter.init(MAX_DELAY - 1);
    comb_clean.set_delay(100);
    comb_clean.set_feedback(0.95);
    comb_damp.set_delay(100);
    comb_damp.set_feedback(0.95);
    comb_clean.reset();
    comb_damp.reset();

    _ = comb_clean.process_sample_ks(1.0, 0.0); // no damping
    _ = comb_damp.process_sample_ks(1.0, 0.8); // heavy damping

    // After 2000 samples, measure amplitude
    for (0..1999) |_| {
        _ = comb_clean.process_sample_ks(0.0, 0.0);
        _ = comb_damp.process_sample_ks(0.0, 0.8);
    }
    var amp_clean: f32 = 0;
    var amp_damp: f32 = 0;
    for (0..200) |_| {
        const c = comb_clean.process_sample_ks(0.0, 0.0);
        const d = comb_damp.process_sample_ks(0.0, 0.8);
        if (@abs(c) > amp_clean) amp_clean = @abs(c);
        if (@abs(d) > amp_damp) amp_damp = @abs(d);
    }
    // Clean should be louder than damped (slower decay)
    try std.testing.expect(amp_clean > amp_damp);
}

// -- Tuned comb: tests ----------------------------------------------------------

/// Frequency of the strongest partial near `guess_hz`, from the phase advance
/// of a windowed single-bin transform between two positions `hop` apart.
fn measure_frequency(samples: []const f32, sample_rate: f64, guess_hz: f64) f64 {
    const window: usize = 4096;
    const hop: usize = 48;
    std.debug.assert(samples.len >= window + hop);
    const omega = 2.0 * std.math.pi * guess_hz / sample_rate;
    var phases: [2]f64 = undefined;
    for (&phases, 0..) |*phase, k| {
        var re: f64 = 0.0;
        var im: f64 = 0.0;
        for (0..window) |i| {
            const w = 0.5 - 0.5 * @cos(2.0 * std.math.pi * @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(window)));
            const x = @as(f64, samples[k * hop + i]) * w;
            const arg = omega * @as(f64, @floatFromInt(k * hop + i));
            re += x * @cos(arg);
            im -= x * @sin(arg);
        }
        phase.* = std.math.atan2(im, re);
    }
    var advance = phases[1] - phases[0];
    while (advance > std.math.pi) advance -= 2.0 * std.math.pi;
    while (advance < -std.math.pi) advance += 2.0 * std.math.pi;
    return guess_hz + advance * sample_rate / (2.0 * std.math.pi * @as(f64, @floatFromInt(hop)));
}

fn cents(measured_hz: f64, wanted_hz: f64) f64 {
    return 1200.0 * std.math.log2(measured_hz / wanted_hz);
}

/// Ring the comb with a small impulse and return its fundamental.
fn ring_frequency(comptime tuned: bool, freq: f32, damping: f32) f64 {
    const sr: f32 = 48_000.0;
    var comb = CombFilter.init(MAX_DELAY - 1);
    comb.set_feedback(0.999);
    var buf: [6000]f32 = undefined;
    if (!tuned) comb.set_delay(@intFromFloat(sr / freq)); // what the engine did
    for (&buf, 0..) |*out, i| {
        const in: f32 = if (i == 0) 0.02 else 0.0; // small: the loop stays linear
        if (tuned) {
            var one_out: [1]f32 = undefined;
            comb.process_block_tuned(&[_]f32{in}, &one_out, &[_]f32{freq}, &[_]f32{damping}, 0.0, sr);
            out.* = one_out[0];
        } else if (damping > 0.01) {
            out.* = comb.process_sample_ks(in, damping);
        } else {
            out.* = comb.process_sample(in);
        }
    }
    return measure_frequency(buf[512..], sr, freq);
}

test "tuned comb resonates where its frequency says" {
    std.debug.print("\n[WP-032] comb tuning, cents off the requested frequency (whole-sample delay -> tuned):\n", .{});
    var worst: f64 = 0.0;
    for ([_]f32{ 110.0, 440.0, 1000.0, 1760.0, 2500.0, 3100.0, 5000.0, 7040.0 }) |freq| {
        const old = cents(ring_frequency(false, freq, 0.0), freq);
        const new = cents(ring_frequency(true, freq, 0.0), freq);
        std.debug.print("    {d:>6.0} Hz: {d:>7.2} -> {d:>6.3}\n", .{ freq, old, new });
        worst = @max(worst, @abs(new));
    }
    try std.testing.expect(worst < 0.5);
}

test "tuned comb stays in tune when it is damped" {
    std.debug.print("\n[WP-032] comb tuning with damping, cents (whole-sample delay -> tuned):\n", .{});
    var worst: f64 = 0.0;
    for ([_]f32{ 0.3, 0.6, 0.8 }) |damping| {
        for ([_]f32{ 220.0, 440.0, 1000.0 }) |freq| {
            const old = cents(ring_frequency(false, freq, damping), freq);
            const new = cents(ring_frequency(true, freq, damping), freq);
            std.debug.print("    damping {d:.1}, {d:>5.0} Hz: {d:>7.2} -> {d:>6.3}\n", .{ damping, freq, old, new });
            worst = @max(worst, @abs(new));
        }
    }
    // The loop is shortened by the delay of the lowpass at the fundamental as
    // a driven comb sees it (on the unit circle). A ringing comb decays, and
    // its pole sees the lowpass slightly differently: under two cents at the
    // heaviest damping, where the resonance itself is some eighty cents wide.
    try std.testing.expect(worst < 2.0);
}

/// Brightness of what rings after a click: energy of the sample-to-sample
/// differences over the energy, 2 for white noise, near 0 for a low tone.
fn ring_brightness(damping: f32) f64 {
    var comb = CombFilter.init(MAX_DELAY - 1);
    comb.set_feedback(0.95);
    var diff: f64 = 0.0;
    var total: f64 = 0.0;
    var prev: f32 = 0.0;
    for (0..6000) |i| {
        const in: f32 = if (i == 0) 0.05 else 0.0; // a click: all frequencies at once
        const out = comb.process_sample_tuned(in, 48_000.0 / 220.0, damping, 0.0);
        if (i >= 2000) { // nine round trips later
            diff += @as(f64, out - prev) * (out - prev);
            total += @as(f64, out) * out;
        }
        prev = out;
    }
    return diff / @max(total, 1e-30);
}

test "damping takes the highs out of what rings" {
    const open = ring_brightness(0.0);
    const light = ring_brightness(0.2);
    const heavy = ring_brightness(0.8);
    std.debug.print("\n[WP-032] comb ring brightness at damping 0 / 0.2 / 0.8: {d:.4} / {d:.4} / {d:.4}\n", .{ open, light, heavy });
    try std.testing.expect(light < open * 0.5);
    try std.testing.expect(heavy < light * 0.5);
}

test "tuned comb equals the plain comb at whole-sample delays" {
    var plain = CombFilter.init(MAX_DELAY - 1);
    var tuned = CombFilter.init(MAX_DELAY - 1);
    plain.set_delay(100);
    plain.set_feedback(0.7);
    tuned.set_feedback(0.7);
    var seed: u32 = 12345;
    for (0..4000) |_| {
        seed = seed *% 1664525 +% 1013904223;
        const in = (@as(f32, @floatFromInt(seed >> 8)) / 8388608.0 - 1.0) * 0.3;
        try std.testing.expectApproxEqAbs(plain.process_sample(in), tuned.process_sample_tuned(in, 100.0, 0.0, 0.0), 1e-6);
    }
}

/// A 5 kHz sine through the comb without feedback while the delay glides from
/// 100 to 110 samples in one second. The output should be two tones a hertz
/// apart (the direct one and the delayed one, shifted by the glide). Returns
/// the energy of everything else relative to the output, in dB: what a delay
/// that moves in steps adds.
fn glide_residual_db(comptime tuned: bool) f64 {
    const sr: f64 = 48_000.0;
    const tone: f64 = 5_000.0;
    const total: usize = 48_000;
    const width: usize = 96; // two moving averages of this length: nulls every 500 Hz
    var comb = CombFilter.init(MAX_DELAY - 1);
    comb.set_feedback(0.0);

    const allocator = std.testing.allocator;
    const out = allocator.alloc(f64, total) catch unreachable;
    defer allocator.free(out);
    const stage = allocator.alloc([2]f64, total) catch unreachable;
    defer allocator.free(stage);
    const base = allocator.alloc([2]f64, total) catch unreachable;
    defer allocator.free(base);

    for (0..total) |i| {
        const t = @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(total));
        const in: f32 = @floatCast(0.5 * @sin(2.0 * std.math.pi * tone * @as(f64, @floatFromInt(i)) / sr));
        const delay: f32 = @floatCast(100.0 + 10.0 * t);
        if (tuned) {
            out[i] = comb.process_sample_tuned(in, delay, 0.0, 0.0);
        } else {
            // As the engine did: whole samples, set once per block of 128.
            if (i % 128 == 0) comb.set_delay(@intFromFloat(delay));
            out[i] = comb.process_sample(in);
        }
    }
    // Demodulate at the tone, lowpass twice, modulate back: the part of the
    // output within a few hundred hertz of the tone.
    var acc = [2]f64{ 0.0, 0.0 };
    for (0..total) |i| {
        const arg = 2.0 * std.math.pi * tone * @as(f64, @floatFromInt(i)) / sr;
        const z = [2]f64{ out[i] * @cos(arg), -out[i] * @sin(arg) };
        acc[0] += z[0];
        acc[1] += z[1];
        stage[i] = z;
        if (i >= width) {
            acc[0] -= stage[i - width][0];
            acc[1] -= stage[i - width][1];
        }
        base[i] = .{ acc[0] / width, acc[1] / width };
    }
    acc = .{ 0.0, 0.0 };
    for (0..total) |i| {
        acc[0] += base[i][0];
        acc[1] += base[i][1];
        stage[i] = base[i];
        if (i >= width) {
            acc[0] -= stage[i - width][0];
            acc[1] -= stage[i - width][1];
        }
        base[i] = .{ acc[0] / width, acc[1] / width };
    }
    var residual: f64 = 0.0;
    var signal: f64 = 0.0;
    // The two averages delay by `width - 1` samples in total.
    for (4 * width..total) |i| {
        const j = i - (width - 1);
        const arg = 2.0 * std.math.pi * tone * @as(f64, @floatFromInt(j)) / sr;
        const in_band = 2.0 * (base[i][0] * @cos(arg) - base[i][1] * @sin(arg));
        const rest = out[j] - in_band;
        residual += rest * rest;
        signal += out[j] * out[j];
    }
    return 10.0 * std.math.log10(residual / signal + 1e-30);
}

test "gliding the tuned comb adds no steps" {
    const old = glide_residual_db(false);
    const new = glide_residual_db(true);
    std.debug.print("\n[WP-032] comb glide, energy outside the tone relative to the output: {d:.1} dB -> {d:.1} dB\n", .{ old, new });
    try std.testing.expect(new < old - 40.0);
}

test "tuned comb: no NaN at the limits" {
    var comb = CombFilter.init(MAX_DELAY - 1);
    comb.set_feedback(1.0);
    for ([_]f32{ 0.0, 1.0, 20.0, 30_000.0, std.math.inf(f32) }) |freq| {
        for (0..2000) |i| {
            var out: [1]f32 = undefined;
            const in: f32 = if (i % 7 == 0) 1.0 else -1.0;
            comb.process_block_tuned(&[_]f32{in}, &out, &[_]f32{freq}, &[_]f32{1.0}, 1.0, 48_000.0);
            try std.testing.expect(std.math.isFinite(out[0]));
        }
    }
}

test "benchmark: comb tuned 128 samples" {
    var comb = CombFilter.init(MAX_DELAY - 1);
    comb.set_feedback(0.7);
    var input: [BLOCK_SIZE]f32 = undefined;
    var freq: [BLOCK_SIZE]f32 = undefined;
    var damping: [BLOCK_SIZE]f32 = undefined;
    var phase: f32 = 0.0;
    for (&input, &freq, &damping, 0..) |*s, *f, *d, i| {
        s.* = @sin(2.0 * std.math.pi * phase) * 0.4;
        phase += 220.0 / 48000.0;
        if (phase >= 1.0) phase -= 1.0;
        f.* = 200.0 + @as(f32, @floatFromInt(i)); // moving, as under modulation
        d.* = 0.3;
    }
    var output: [BLOCK_SIZE]f32 = undefined;
    for (0..2000) |_| comb.process_block_tuned(&input, &output, &freq, &damping, 0.2, 48_000.0);

    const iterations: u64 = switch (builtin.mode) {
        .Debug => 20_000,
        .ReleaseSafe => 100_000,
        .ReleaseFast, .ReleaseSmall => 300_000,
    };
    var timer = std.time.Timer.start() catch unreachable;
    for (0..iterations) |_| {
        comb.process_block_tuned(&input, &output, &freq, &damping, 0.2, 48_000.0);
        std.mem.doNotOptimizeAway(&output);
    }
    const ns_per_block = timer.read() / iterations;
    // One voice. Measured 1.2 to 1.6 us on the appliance; the budget stays
    // below the cheapest other resonant filter (Moog ladder, 3.2 us).
    const budget_ns: u64 = switch (builtin.mode) {
        .Debug => 2_000_000,
        .ReleaseSafe => 30_000,
        .ReleaseFast, .ReleaseSmall => 3_000,
    };
    std.debug.print("\n[WP-032] comb tuned: {}ns/block (budget: {}ns, mode={s})\n", .{ ns_per_block, budget_ns, @tagName(builtin.mode) });
    try std.testing.expect(ns_per_block < budget_ns);
}
