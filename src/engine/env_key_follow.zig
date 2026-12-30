//! How long the envelopes of a voice take for its key (env_key_follow).
//!
//! A struck or plucked instrument rings shorter the higher the key: recorded
//! pianos, harpsichords and harps lose about a third of their decay with
//! every octave. The decay and release of the three envelopes of a voice
//! (amp, filter, mod) are multiplied by
//!
//!     2^(-follow * (key - 60) / 12)
//!
//! 0 leaves every key as the controls say, 1 halves the times with each
//! octave up and doubles them with each octave down, C4 is always what the
//! controls show. The attack is nobody's but the player's and stays. No time
//! leaves the range the controls have: a low key rings no longer, and holds
//! its voice no longer, than a sound could ask for without this.
//!
//! The factor is the voice's from the strike on: a decay or release turned
//! while the note sounds goes on with it, the follow turned itself is for
//! the notes after. A legato step to another key is no strike and keeps it;
//! a mono voice that strikes again takes the new key's.

const std = @import("std");
const mod_envelope = @import("../dsp/mod_envelope.zig");
const param = @import("param.zig");

/// The key whose times are what the controls say.
pub const CENTRE: f32 = 60.0;
/// The shortest and the longest decay or release the controls give (param.zig);
/// no key goes beyond. At 10 s the rounding of the amp envelope's multiplier
/// (f32) is 0.3 % of its rate, at the 80 s of two octaves more it would be 2 %.
pub const SHORTEST_S: f32 = 0.001;
pub const LONGEST_S: f32 = 10.0;

/// What the decay and release of a note on `key` are multiplied by.
pub fn factor(follow: f32, key: u7) f32 {
    if (follow == 0.0) return 1.0;
    return std.math.exp2(-follow * (@as(f32, @floatFromInt(key)) - CENTRE) / 12.0);
}

/// A decay or release of `seconds` in a voice of the factor `by`.
pub inline fn time(seconds: f32, by: f32) f32 {
    if (by == 1.0) return seconds;
    return std.math.clamp(seconds * by, @min(seconds, SHORTEST_S), @max(seconds, LONGEST_S));
}

/// The filter or mod envelope's controls in a voice of the factor `by`.
pub inline fn params(p: mod_envelope.Params, by: f32) mod_envelope.Params {
    if (by == 1.0) return p;
    var own = p;
    own.decay_s = time(p.decay_s, by);
    own.release_s = time(p.release_s, by);
    return own;
}

test "env key follow: the factor halves with each octave at 1, is exactly 1 at C4 and at 0" {
    for (0..128) |k| {
        const key: u7 = @intCast(k);
        try std.testing.expectEqual(@as(f32, 1.0), factor(0.0, key));
        const octaves = (@as(f64, @floatFromInt(k)) - 60.0) / 12.0;
        for ([_]f32{ 0.25, 0.5, 1.0 }) |follow| {
            const want: f64 = std.math.exp2(-@as(f64, follow) * octaves);
            try std.testing.expectApproxEqRel(want, @as(f64, factor(follow, key)), 1e-6);
        }
    }
    try std.testing.expectEqual(@as(f32, 1.0), factor(1.0, 60));
}

test "env key follow: decay and release follow, attack, sustain and curves stay, 1 ms is the shortest and 10 s the longest" {
    const p = mod_envelope.Params{ .attack_s = 0.2, .decay_s = 0.4, .sustain = 0.3, .release_s = 0.004, .curve = 0.5, .attack_curve = -0.2 };
    try std.testing.expect(mod_envelope.Params.eql(p, params(p, 1.0)));
    const high = params(p, 0.125);
    try std.testing.expectEqual(@as(f32, 0.05), high.decay_s);
    try std.testing.expectEqual(SHORTEST_S, high.release_s);
    var same = high;
    same.decay_s = p.decay_s;
    same.release_s = p.release_s;
    try std.testing.expect(mod_envelope.Params.eql(p, same));
    try std.testing.expectEqual(LONGEST_S, time(2.0, 8.0));
    // A time beyond them already stays what it is.
    try std.testing.expectEqual(@as(f32, 0.0005), time(0.0005, 0.5));
    try std.testing.expectEqual(@as(f32, 12.0), time(12.0, 2.0));
    // They are the range of the controls.
    for ([_]param.ParamID{ .env_decay, .env_release, .fenv_decay, .fenv_release, .menv_decay, .menv_release }) |id| {
        try std.testing.expectEqual(SHORTEST_S, @as(f32, @floatCast(param.spec(id).min)));
        try std.testing.expectEqual(LONGEST_S, @as(f32, @floatCast(param.spec(id).max)));
    }
}
