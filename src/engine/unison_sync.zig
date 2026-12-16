//! Hard sync of the side voices of a unison (#530): every voice is reset
//! by the master's wrap, not only the centre. On the minimum-phase path
//! each side voice runs its own sync step; on the table path a reset is a
//! step of the difference, added band-limited. The state lives beside the
//! voice pool (Engine.uni_sync, Engine.side_blep): megabytes, touched only
//! under sync.

const std = @import("std");
const oscillator = @import("../dsp/oscillator.zig");
const blep_mod = @import("../dsp/blep.zig");
const voice = @import("../dsp/voice.zig");

/// The sync state of the side voices of oscillators 2 and 3 of one voice.
pub const Sides = [2][voice.MAX_UNISON - 1]blep_mod.SyncBlep;
/// Their steps on the table path, each oscillator's as the mono sum (what the
/// scopes show), left and right.
pub const Steps = [2][3]blep_mod.BlepState;

/// The side voices start the note with nothing pending.
pub fn note_start(sides: *Sides, steps: *Steps) void {
    sides.* = std.mem.zeroes(Sides);
    steps.* = std.mem.zeroes(Steps);
}

/// One side voice on the minimum-phase path: its sample at `phase`.
pub inline fn naive_side(wave: oscillator.WaveType, phase: f32, inc: f32, state: *blep_mod.SyncBlep) f32 {
    const sw = oscillator.sync_wave_of(wave) orelse .saw;
    return oscillator.naive_sync_sample(sw, phase, inc, state);
}

/// Its phase after the sample, reset where the master wrapped
/// `master_since` samples ago.
pub inline fn naive_advance(wave: oscillator.WaveType, phase: f32, inc: f32, master_since: ?f32, state: *blep_mod.SyncBlep) f32 {
    const sw = oscillator.sync_wave_of(wave) orelse .saw;
    return oscillator.naive_sync_advance(sw, phase, inc, master_since, state);
}

/// On the table path, where the master wrapped: the fraction of the sample
/// the reset lies at, and the side voice's phase after it (where the
/// master's overshoot puts it at its own pitch). `since` is how many samples
/// ago that was, by the step the master made there: against the step at the
/// end of the block a glide put the reset beside its place.
pub const Reset = struct { frac: f32, phase: f32 };

pub inline fn table_reset(overshoot: f32, since: f32, master_inc: f32, side_inc: f32) Reset {
    var phase = overshoot * (side_inc / @max(master_inc, 1e-10));
    phase -= @floor(phase);
    return .{ .frac = 1.0 - since, .phase = phase };
}

/// The step of a reset from `pre` to `post`, band-limited, at the voice's
/// gain in the mono sum, left and right.
pub inline fn table_step(steps: *[3]blep_mod.BlepState, frac: f32, pre: f32, post: f32, gains: [3]f32) void {
    if (@abs(post - pre) <= 1e-6) return;
    for (steps, gains) |*s, gain| s.insert(@max(0.0, @min(1.0 - 1e-6, frac)), (post - pre) * gain);
}

/// This sample of the steps: mono sum, left, right.
pub inline fn read_steps(steps: *[3]blep_mod.BlepState) [3]f32 {
    return .{ steps[0].read(), steps[1].read(), steps[2].read() };
}
