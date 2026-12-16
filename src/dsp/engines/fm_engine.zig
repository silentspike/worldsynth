const std = @import("std");
const in_cycle = @import("../oscillator.zig").in_cycle;
const builtin = @import("builtin");
const tables = @import("../../engine/tables.zig");

// ── FM Engine 3x3 (WP-052) ─────────────────────────────────────────
// 3-operator FM/PM synthesis with free 3x3 modulation matrix.
// Each operator can modulate any other (and itself via feedback).
// Uses sine LUT from engine/tables.zig for fast oscillation.
// Phase accumulators use f64 for low-frequency precision.
// Last operator (index 2) is the carrier output by convention.

pub const BLOCK_SIZE: usize = @import("../utilities/block.zig").SIZE;

/// The carrier at the RMS of a saw (1/sqrt(3)) as every engine stands
/// (#44): a sine of full scale has 1/sqrt(2), 1.76 dB over it. The engine
/// scales what it takes from the carrier by this.
pub const OUTPUT_LEVEL: f32 = 0.81649658; // sqrt(2/3)

pub const FmOperator = struct {
    phase: f64 = 0.0,
    freq_ratio: f32 = 1.0,
    level: f32 = 1.0,
    output: f32 = 0.0, // last output for feedback
};

pub const FmEngine = struct {
    const Self = @This();

    ops: [3]FmOperator,
    /// matrix[src][dst] = modulation amount from operator src to operator dst.
    /// matrix[i][i] = self-feedback amount.
    matrix: [3][3]f32,
    sample_rate: f32,
    note_freq: f32,

    pub fn init(sample_rate: f32) Self {
        return .{
            .ops = [_]FmOperator{.{}} ** 3,
            .matrix = [_][3]f32{[_]f32{0.0} ** 3} ** 3,
            .sample_rate = sample_rate,
            .note_freq = 440.0,
        };
    }

    pub fn set_note(self: *Self, freq: f32) void {
        self.note_freq = freq;
    }

    pub fn set_ratio(self: *Self, op: u2, ratio: f32) void {
        self.ops[op].freq_ratio = ratio;
    }

    pub fn set_level(self: *Self, op: u2, level: f32) void {
        self.ops[op].level = level;
    }

    pub fn set_matrix(self: *Self, src: u2, dst: u2, amount: f32) void {
        self.matrix[src][dst] = amount;
    }

    /// Process a single sample. Returns carrier output (operator 2).
    pub inline fn process_sample(self: *Self) f32 {
        @setFloatMode(.optimized);
        var outputs: [3]f32 = undefined;

        inline for (0..3) |i| {
            // Sum modulation from all operators (using previous outputs)
            var mod_sum: f32 = 0.0;
            inline for (0..3) |j| {
                mod_sum += self.ops[j].output * self.matrix[j][i];
            }

            // Phase modulation: add modulation to current phase
            const freq = self.note_freq * self.ops[i].freq_ratio;
            const phase_inc: f64 = @as(f64, @floatCast(freq)) / @as(f64, @floatCast(self.sample_rate));
            const modulated_phase: f32 = @floatCast(self.ops[i].phase + @as(f64, @floatCast(mod_sum)));

            // Use fast sine LUT (wraps phase internally)
            outputs[i] = tables.sine_fast(modulated_phase) * self.ops[i].level;

            // Advance phase
            self.ops[i].phase += phase_inc;
            // Whole turns: an operator of a high key at a ratio of 16 goes round more than once a sample.
            self.ops[i].phase = in_cycle(self.ops[i].phase);
        }

        // Update stored outputs for next sample's feedback
        inline for (0..3) |i| {
            self.ops[i].output = outputs[i];
        }

        return outputs[2]; // Carrier = last operator
    }

    /// Process a block of 128 samples.
    pub fn process_block(self: *Self, out: *[BLOCK_SIZE]f32) void {
        for (out) |*s| {
            s.* = self.process_sample();
        }
    }

    pub fn reset(self: *Self) void {
        for (&self.ops) |*op| {
            op.phase = 0.0;
            op.output = 0.0;
        }
    }
};

// ── Tests ────────────────────────────────────────────────────────────

test "AC-1: Ratio 2:1 FM produces sidebands (output != pure sine)" {
    var fm = FmEngine.init(44100.0);
    fm.set_note(440.0);
    // Op 0 modulates Op 2 (carrier) with ratio 2:1
    fm.ops[0].freq_ratio = 2.0;
    fm.ops[0].level = 1.0;
    fm.matrix[0][2] = 1.0; // modulator → carrier

    var out_fm: [BLOCK_SIZE]f32 = undefined;
    fm.process_block(&out_fm);

    // Compare with pure sine (no modulation)
    var fm_pure = FmEngine.init(44100.0);
    fm_pure.set_note(440.0);
    fm_pure.ops[2].level = 1.0;

    var out_pure: [BLOCK_SIZE]f32 = undefined;
    fm_pure.process_block(&out_pure);

    // FM output should differ from pure sine (sidebands present)
    var diff: f32 = 0.0;
    for (out_fm, out_pure) |fm_s, pure_s| {
        diff += @abs(fm_s - pure_s);
    }
    std.debug.print("\n[WP-052] FM vs Pure Sine diff: {d:.4}\n", .{diff});
    try std.testing.expect(diff > 0.1);
}

test "AC-2: No modulation + feedback=0 → pure sine" {
    var fm = FmEngine.init(44100.0);
    fm.set_note(440.0);
    fm.ops[2].level = 1.0;
    // No modulation (matrix all zeros by default)

    var out: [BLOCK_SIZE]f32 = undefined;
    fm.process_block(&out);

    // Compare with reference sine
    const phase_inc: f64 = 440.0 / 44100.0;
    var ref_phase: f64 = 0.0;
    var max_err: f32 = 0.0;
    for (out) |s| {
        const ref = tables.sine_fast(@floatCast(ref_phase));
        max_err = @max(max_err, @abs(s - ref));
        ref_phase += phase_inc;
        if (ref_phase >= 1.0) ref_phase -= 1.0;
    }
    std.debug.print("\n[WP-052] Pure sine max error: {d:.8}\n", .{max_err});
    try std.testing.expect(max_err < 1e-5);
}

test "AC-N1: No NaN/Inf at high modulation (matrix=10.0)" {
    var fm = FmEngine.init(44100.0);
    fm.set_note(440.0);
    for (&fm.ops) |*op| op.level = 1.0;
    // Extreme modulation: all operators modulate all others
    for (&fm.matrix) |*row| {
        for (row) |*v| v.* = 10.0;
    }

    var out: [BLOCK_SIZE]f32 = undefined;
    // Process multiple blocks to stress-test stability
    for (0..345) |_| {
        fm.process_block(&out);
        for (out) |s| {
            try std.testing.expect(!std.math.isNan(s));
            try std.testing.expect(!std.math.isInf(s));
        }
    }
}

test "self-feedback creates noise-like texture" {
    var fm = FmEngine.init(44100.0);
    fm.set_note(440.0);
    fm.ops[2].level = 1.0;
    fm.matrix[2][2] = 3.0; // strong self-feedback on carrier

    var out: [BLOCK_SIZE]f32 = undefined;
    fm.process_block(&out);

    // With self-feedback, output should differ from pure sine
    var fm_pure = FmEngine.init(44100.0);
    fm_pure.set_note(440.0);
    fm_pure.ops[2].level = 1.0;

    var out_pure: [BLOCK_SIZE]f32 = undefined;
    fm_pure.process_block(&out_pure);

    var diff: f32 = 0.0;
    for (out, out_pure) |fb, pure| {
        diff += @abs(fb - pure);
    }
    try std.testing.expect(diff > 0.1);
}

test "process_block matches sequential process_sample" {
    var fm1 = FmEngine.init(44100.0);
    fm1.set_note(440.0);
    fm1.ops[0].freq_ratio = 2.0;
    fm1.ops[0].level = 1.0;
    fm1.ops[2].level = 1.0;
    fm1.matrix[0][2] = 0.5;

    var fm2 = fm1; // copy state

    var block_out: [BLOCK_SIZE]f32 = undefined;
    fm1.process_block(&block_out);

    for (block_out) |b| {
        const s = fm2.process_sample();
        try std.testing.expectApproxEqAbs(b, s, 1e-6);
    }
}

test "reset clears phase and output" {
    var fm = FmEngine.init(44100.0);
    fm.set_note(440.0);
    fm.ops[2].level = 1.0;

    var out: [BLOCK_SIZE]f32 = undefined;
    fm.process_block(&out);

    // After processing, phases should be non-zero
    try std.testing.expect(fm.ops[2].phase > 0.0);

    fm.reset();
    for (fm.ops) |op| {
        try std.testing.expectEqual(@as(f64, 0.0), op.phase);
        try std.testing.expectEqual(@as(f32, 0.0), op.output);
    }
}

// ── Benchmarks ──────────────────────────────────────────────────────

test "benchmark: 3 Ops full matrix" {
    const strict = builtin.mode == .ReleaseFast or builtin.mode == .ReleaseSmall;
    var fm = FmEngine.init(44100.0);
    fm.set_note(440.0);
    for (&fm.ops) |*op| op.level = 1.0;
    fm.ops[0].freq_ratio = 1.0;
    fm.ops[1].freq_ratio = 2.0;
    fm.ops[2].freq_ratio = 1.0;
    // Full matrix: everyone modulates everyone
    fm.matrix = [_][3]f32{
        .{ 0.0, 0.5, 0.3 },
        .{ 0.2, 0.0, 1.0 },
        .{ 0.1, 0.3, 0.0 },
    };

    var out: [BLOCK_SIZE]f32 = undefined;
    const warmup: usize = if (strict) 1000 else 100;
    for (0..warmup) |_| fm.process_block(&out);

    const iterations: u64 = if (strict) 1_000_000 else 1_000;
    var timer = std.time.Timer.start() catch unreachable;
    for (0..iterations) |_| {
        fm.process_block(&out);
        std.mem.doNotOptimizeAway(&out);
    }
    const ns = timer.read() / iterations;

    const budget: u64 = if (strict) 4000 else 200_000;
    const pass = ns < budget;
    std.debug.print("\n[WP-052] 3 Ops full matrix: {}ns/block (budget: {}ns) {s}\n", .{ ns, budget, if (pass) "PASS" else "<<< FAIL >>>" });
    if (strict) try std.testing.expect(pass);
}

test "benchmark: 3 Ops + self-feedback" {
    const strict = builtin.mode == .ReleaseFast or builtin.mode == .ReleaseSmall;
    var fm = FmEngine.init(44100.0);
    fm.set_note(440.0);
    for (&fm.ops) |*op| op.level = 1.0;
    fm.ops[0].freq_ratio = 1.0;
    fm.ops[1].freq_ratio = 2.0;
    fm.ops[2].freq_ratio = 1.0;
    fm.matrix = [_][3]f32{
        .{ 0.5, 0.5, 0.3 }, // op0 self-feedback
        .{ 0.2, 0.5, 1.0 }, // op1 self-feedback
        .{ 0.1, 0.3, 0.5 }, // op2 self-feedback
    };

    var out: [BLOCK_SIZE]f32 = undefined;
    const warmup: usize = if (strict) 1000 else 100;
    for (0..warmup) |_| fm.process_block(&out);

    const iterations: u64 = if (strict) 1_000_000 else 1_000;
    var timer = std.time.Timer.start() catch unreachable;
    for (0..iterations) |_| {
        fm.process_block(&out);
        std.mem.doNotOptimizeAway(&out);
    }
    const ns = timer.read() / iterations;

    const budget: u64 = if (strict) 5000 else 250_000;
    const pass = ns < budget;
    std.debug.print("\n[WP-052] 3 Ops + feedback: {}ns/block (budget: {}ns) {s}\n", .{ ns, budget, if (pass) "PASS" else "<<< FAIL >>>" });
    if (strict) try std.testing.expect(pass);
}

test "benchmark: 1 Op sine only" {
    const strict = builtin.mode == .ReleaseFast or builtin.mode == .ReleaseSmall;
    var fm = FmEngine.init(44100.0);
    fm.set_note(440.0);
    fm.ops[2].level = 1.0;
    // Only carrier active, no modulation

    var out: [BLOCK_SIZE]f32 = undefined;
    const warmup: usize = if (strict) 1000 else 100;
    for (0..warmup) |_| fm.process_block(&out);

    const iterations: u64 = if (strict) 1_000_000 else 1_000;
    var timer = std.time.Timer.start() catch unreachable;
    for (0..iterations) |_| {
        fm.process_block(&out);
        std.mem.doNotOptimizeAway(&out);
    }
    const ns = timer.read() / iterations;

    const budget: u64 = if (strict) 4000 else 200_000;
    const pass = ns < budget;
    std.debug.print("\n[WP-052] 1 Op sine: {}ns/block (budget: {}ns) {s}\n", .{ ns, budget, if (pass) "PASS" else "<<< FAIL >>>" });
    if (strict) try std.testing.expect(pass);
}
