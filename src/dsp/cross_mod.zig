const std = @import("std");

// ── Cross-Modulation Bus (WP-179) ────────────────────────────────────
// Feed-forward cross-modulation between oscillators.
// PM (Phase Modulation): pitch-stable, modifies lookup phase before wavetable read.
// RM (Ring Modulation): carrier × modulator, sum/difference sidebands.
// AM (Amplitude Modulation): unipolar, subtler than RM.
// Source: OSC1 output, 1-sample delayed (prev_osc1_out), pre-level/pan/mix, [-1,+1].

pub const Mode = enum(u2) {
    off = 0,
    pm = 1,
    rm = 2,
    am = 3,
};

/// Result of cross-mod computation.
/// PM: add phase_mod to lookup phase BEFORE wavetable read.
/// RM/AM: multiply sample by sample_mod AFTER wavetable read.
pub const Result = struct {
    phase_mod: f32,
    sample_mod: f32,
};

/// Compute cross-modulation effect for one sample.
/// source: modulator signal [-1, +1] (prev_osc1_out, 1-sample delayed)
/// amount: modulation depth [0, 1]
pub inline fn compute(mode: Mode, source: f32, amount: f32) Result {
    return switch (mode) {
        .off => .{ .phase_mod = 0.0, .sample_mod = 1.0 },
        .pm => .{
            // Phase offset: amount 0-1 maps to 0-0.5 phase (half cycle max)
            .phase_mod = source * amount * 0.5,
            .sample_mod = 1.0,
        },
        .rm => .{
            // Ring: crossfade dry→ring. At amount=1: pure multiplication.
            .phase_mod = 0.0,
            .sample_mod = 1.0 - amount + amount * source,
        },
        .am => .{
            // AM: unipolar source mapping [-1,+1] → [0,1], then crossfade.
            .phase_mod = 0.0,
            .sample_mod = 1.0 - amount + amount * (source + 1.0) * 0.5,
        },
    };
}

/// Wrap phase to [0, 1) range after PM offset.
pub inline fn wrap_phase(phase: f32) f32 {
    return phase - @floor(phase);
}

// ── Tests ─────────────────────────────────────────────────────────────

test "off mode is identity" {
    const r = compute(.off, 0.7, 0.9);
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), r.phase_mod, 1e-10);
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), r.sample_mod, 1e-10);
}

test "PM phase offset" {
    // source=1.0, amount=0.8 → phase_mod = 1.0 * 0.8 * 0.5 = 0.4
    const r = compute(.pm, 1.0, 0.8);
    try std.testing.expectApproxEqAbs(@as(f32, 0.4), r.phase_mod, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), r.sample_mod, 1e-6);
}

test "PM negative source" {
    // source=-1.0, amount=1.0 → phase_mod = -1.0 * 1.0 * 0.5 = -0.5
    const r = compute(.pm, -1.0, 1.0);
    try std.testing.expectApproxEqAbs(@as(f32, -0.5), r.phase_mod, 1e-6);
}

test "PM phase wrap" {
    // phase=0.8 + phase_mod=0.4 → 1.2 → wrap to 0.2
    const r = compute(.pm, 1.0, 0.8);
    const wrapped = wrap_phase(0.8 + r.phase_mod);
    try std.testing.expectApproxEqAbs(@as(f32, 0.2), wrapped, 1e-6);
}

test "RM at full amount" {
    // source=0.5, amount=1.0 → 1-1 + 1*0.5 = 0.5
    const r = compute(.rm, 0.5, 1.0);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), r.sample_mod, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), r.phase_mod, 1e-10);
}

test "RM at zero amount is bypass" {
    const r = compute(.rm, 0.5, 0.0);
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), r.sample_mod, 1e-6);
}

test "RM bipolar source" {
    // source=-1.0, amount=1.0 → 0 + 1*(-1) = -1.0
    const r = compute(.rm, -1.0, 1.0);
    try std.testing.expectApproxEqAbs(@as(f32, -1.0), r.sample_mod, 1e-6);
}

test "AM unipolar negative source" {
    // source=-1 → unipolar=0 → sample_mod = 1-1 + 1*0 = 0
    const r = compute(.am, -1.0, 1.0);
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), r.sample_mod, 1e-6);
}

test "AM unipolar positive source" {
    // source=+1 → unipolar=1 → sample_mod = 1-1 + 1*1 = 1
    const r = compute(.am, 1.0, 1.0);
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), r.sample_mod, 1e-6);
}

test "AM at zero amount is bypass" {
    const r = compute(.am, -1.0, 0.0);
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), r.sample_mod, 1e-6);
}

test "AM center source at full amount" {
    // source=0 → unipolar=0.5 → sample_mod = 0 + 1*0.5 = 0.5
    const r = compute(.am, 0.0, 1.0);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), r.sample_mod, 1e-6);
}
