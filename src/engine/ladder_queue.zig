//! The ladders of several voices at once.
//!
//! A ladder waits on its own chain from sample to sample (a division, a
//! Pade tanh, four stages): four of them one after another took 18.3 us a
//! block, side by side in the lanes of a vector 5.5. So an ordinary voice
//! whose filter is the ladder does not filter itself: what its oscillators
//! made and what is left to do with it waits here, until four chains are
//! together (four mono voices, or two with a left and a right) or a voice
//! comes that goes its own way. Then the chains run together and each voice
//! is brought to an end as the voice loop does it: envelope, level, place,
//! the bus.
//!
//! Voices reach the bus in the order the loop met them, with the same
//! arithmetic: the sum is the same to the bit, where the lanes are the
//! ladder to the bit (ladder.zig's tests: within an ulp, 0 measured).
//!
//! Ordinary is: filter 1 the ladder, in the signal, its drive at rest, its
//! type not fading, filter 2 off; the voice neither fading nor with a
//! filter, a level or a place of its own; the matrix moving neither level
//! nor place. One thread renders the voices of an engine one after another;
//! groups of voices on threads of their own need a queue each.

const std = @import("std");
const ladder = @import("../dsp/ladder.zig");
const voice = @import("../dsp/voice.zig");
const envelope = @import("../dsp/envelope.zig");
const filter_track = @import("../dsp/filter_track.zig");

pub const BLOCK: usize = @import("../dsp/utilities/block.zig").SIZE;
pub const CHAINS: usize = 4;

/// A voice that waits for its ladder.
pub const Waiting = struct {
    /// What goes into the filter, left (or mono) and right; its output after.
    sound: [2][BLOCK]f32,
    stereo: bool,
    /// The coefficients while the filter's values rest (the voice's own with
    /// key tracking); while they move, the part's, sample by sample.
    coeffs: ladder.LadderCoeffs,
    state: [2]*[16]f64,
    /// The type's output gain, on its line over the block.
    filter_gain: filter_track.GainLine,
    /// Velocity and the level of a voice; the matrix's level.
    amp: f32,
    level: f32,
    /// A mono voice's place, and how much of its last sample goes to the sides.
    pan_l: f32,
    pan_r: f32,
    spread: f32,
    env: *envelope.Envelope,
    hot: *voice.VoiceHot,
    si: usize,
    choke_pos: *f32,
    /// Let go before its first block: it keeps that for the next.
    let_go_later: bool,
};

pub const Queue = struct {
    voices: [CHAINS]Waiting = undefined,
    count: usize = 0,
    chains: usize = 0,
    /// Tests: how many chains ran in lanes of four.
    ran_in_four: if (@import("builtin").is_test) usize else void = if (@import("builtin").is_test) 0 else {},
    /// Tests: how many ran one or two at a time.
    ran_short: if (@import("builtin").is_test) usize else void = if (@import("builtin").is_test) 0 else {},

    /// Whether a voice with `chains` chains still fits.
    pub inline fn has_room(self: *const Queue, chains: usize) bool {
        return self.chains + chains <= CHAINS;
    }

    /// The place of the next voice; the caller fills it. There is room.
    pub inline fn add(self: *Queue, stereo: bool) *Waiting {
        const w = &self.voices[self.count];
        w.stereo = stereo;
        self.count += 1;
        self.chains += if (stereo) 2 else 1;
        std.debug.assert(self.chains <= CHAINS);
        return w;
    }

    /// Filters the voices that wait and brings them onto `bus`, in the order
    /// they came. `moving`: the part's coefficients sample by sample, null
    /// while the filter's values rest.
    pub noinline fn flush(self: *Queue, moving: ?[*]const ladder.LadderCoeffs, bus: *[2][BLOCK]f32, frames: usize) void {
        if (self.count == 0) return;
        var sounds: [CHAINS][*]f32 = undefined;
        var states: [CHAINS]*[16]f64 = undefined;
        var coeffs: [CHAINS]ladder.LadderCoeffs = undefined;
        var n: usize = 0;
        for (self.voices[0..self.count]) |*w| {
            const sides: usize = if (w.stereo) 2 else 1;
            for (0..sides) |side| {
                sounds[n] = &w.sound[side];
                states[n] = w.state[side];
                coeffs[n] = w.coeffs;
                n += 1;
            }
        }
        switch (n) {
            1 => run(1, sounds[0..1].*, states[0..1].*, coeffs[0..1].*, moving, frames),
            2 => run(2, sounds[0..2].*, states[0..2].*, coeffs[0..2].*, moving, frames),
            else => {
                // Three chains: the fourth lane filters silence.
                var still: [BLOCK]f32 = undefined;
                var at_rest: [16]f64 = undefined;
                if (n == 3) {
                    @memset(still[0..frames], 0.0);
                    at_rest = [_]f64{0.0} ** 16;
                    sounds[3] = &still;
                    states[3] = &at_rest;
                    coeffs[3] = coeffs[0];
                }
                run(4, sounds, states, coeffs, moving, frames);
                if (@import("builtin").is_test) self.ran_in_four += n;
            },
        }
        if (@import("builtin").is_test and n < 3) self.ran_short += n;
        for (self.voices[0..self.count]) |*w| finish(w, bus, frames);
        self.count = 0;
        self.chains = 0;
    }
};

/// `n` chains of `frames` samples through their ladders, in place. How many
/// samples there are, and the coefficients, come from the caller: a filter
/// at twice the rate hands in twice the samples with coefficients of that
/// rate. `moving` holds coefficients for every sample, or null where each
/// chain keeps its own for all of them.
pub fn run(comptime n: usize, sounds: [n][*]f32, states: [n]*[16]f64, coeffs: [n]ladder.LadderCoeffs, moving: ?[*]const ladder.LadderCoeffs, frames: usize) void {
    var lanes = ladder.Lanes(n).load(states);
    if (moving) |each| {
        for (0..frames) |i| step(n, &lanes, &sounds, i, ladder.LaneCoeffs(n).splat(each[i]));
    } else {
        const still = ladder.LaneCoeffs(n).of(coeffs);
        for (0..frames) |i| step(n, &lanes, &sounds, i, still);
    }
    lanes.store(states);
}

inline fn step(comptime n: usize, lanes: *ladder.Lanes(n), sounds: *const [n][*]f32, i: usize, coeffs: ladder.LaneCoeffs(n)) void {
    var in: [n]f32 = undefined;
    inline for (0..n) |l| in[l] = sounds[l][i];
    const out: [n]f32 = lanes.step(in, coeffs);
    inline for (0..n) |l| sounds[l][i] = out[l];
}

/// What the voice loop does with an ordinary voice behind its filter: the
/// same arithmetic in the same order.
fn finish(w: *Waiting, bus: *[2][BLOCK]f32, frames: usize) void {
    const hot = w.hot;
    const si = w.si;
    const env = w.env;
    w.filter_gain.apply(w.sound[0][0..frames]);
    if (w.stereo) w.filter_gain.apply(w.sound[1][0..frames]);
    if (w.stereo) {
        for (0..frames) |i| {
            const env_val = env.process_sample();
            const gain = w.amp * env_val * w.level;
            bus[0][i] += w.sound[0][i] * gain;
            bus[1][i] += w.sound[1][i] * gain;
        }
    } else {
        for (0..frames) |i| {
            const env_val = env.process_sample();
            const sample = w.sound[0][i] * w.amp * env_val * w.level;
            const side = hot.prev_output[si] * w.spread;
            hot.prev_output[si] = sample;
            bus[0][i] += sample * w.pan_l + side;
            bus[1][i] += sample * w.pan_r - side;
        }
    }
    hot.env_stage[si] = if (env.stage == .idle) .idle else if (w.let_go_later) .release else env.stage;
    hot.env_value[si] = env.value;
    if (env.stage == .idle) {
        hot.active[si] = false;
        w.choke_pos.* = 0.0;
    }
}
