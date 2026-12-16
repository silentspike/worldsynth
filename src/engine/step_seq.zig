const std = @import("std");
const param = @import("param.zig");
const sequencer = @import("../dsp/sequencer.zig");
const mono = @import("mono.zig");

// ── The step sequencer of a layer in the engine (#540) ────────────────
// What dsp/sequencer.zig decides, done: the layer's parameters set it, the
// keys of the layer go to it (from the key struck last it counts its notes)
// while it is on and plays with the keys, its notes go to the layer's
// voices at the beat they fall on (the engine cuts its block there, as for
// the arpeggiator), a slide glides from the note before in the sequencer's
// time, and the locks of a trig are written into the layer's parameters
// until the next trig, where the values they had come back.

const P = param.ParamID;

/// Parameters a lock may not set: the sequencer's own.
fn lockable(id: u16) bool {
    return id < param.PARAM_COUNT and (id < @intFromEnum(P.seq_on) or id > @intFromEnum(P.seq_gate));
}

pub const MAX_ACTIVE_LOCKS: usize = 64;

pub const PartSeq = struct {
    seq: sequencer.Sequencer = .{},
    /// The patterns the audio thread plays (seq_patterns.zig sends them).
    patterns: [sequencer.PATTERNS]sequencer.Pattern = std.mem.zeroes([sequencer.PATTERNS]sequencer.Pattern),
    keys: mono.KeyStack = .{},
    on: bool = false,
    /// It was switched on (or to play without keys) since a clock last led:
    /// it plays, also where that clock was stopped.
    by_hand: bool = false,
    /// The sequencer's time, in beats (the host's while its transport plays).
    beat: f64 = 0.0,
    // The locks written into the layer's parameters, and what was there.
    lock_ids: [MAX_ACTIVE_LOCKS]u16 = undefined,
    lock_base: [MAX_ACTIVE_LOCKS]f64 = undefined,
    lock_vals: [MAX_ACTIVE_LOCKS]f64 = undefined,
    lock_count: u8 = 0,
    /// The parameters a trig set or gave back since the last stretch: their
    /// smoothers hurry (hurry_locked).
    jump_ids: [2 * MAX_ACTIVE_LOCKS]u16 = undefined,
    jump_count: u16 = 0,
    /// The smoothers on the fast coefficient (bits, SMOOTHED), their own
    /// coefficients, and the samples they stay so.
    hurried: u32 = 0,
    own_coeff: [32]f32 = undefined,
    hurry_left: u32 = 0,
    /// The pattern the parameter asked for last: a change of it is asked
    /// of the sequencer, a chain goes on without it.
    pattern_param: u8 = 0,

    pub fn busy(self: *const PartSeq) bool {
        return self.on or self.seq.busy() or self.lock_count > 0;
    }

    /// The step that plays for the UI: pattern * 256 + step; all ones while it does not run.
    pub fn shown(self: *const PartSeq) u32 {
        if (!self.seq.running) return std.math.maxInt(u32);
        const len = self.patterns[self.seq.pattern].steps_in_use();
        const step = (@as(usize, self.seq.step) + len - 1) % len;
        return @as(u32, self.seq.pattern) * 256 + @as(u32, @intCast(step));
    }
};

/// The layer's keys while the sequencer is on and plays with them: they go
/// to it, not to the voices. False where they are not its.
pub fn take_key(ps: *PartSeq, values: *const [param.PARAM_COUNT]f64, on: bool, note: u7, velocity: u7) bool {
    // Switched on in this very block, it takes the key as well: `run` starts
    // it before the block's first sample.
    const is_on = ps.on or values[@intFromEnum(P.seq_on)] >= 0.5;
    if (!is_on or values[@intFromEnum(P.seq_play)] >= 0.5) return false;
    if (on) {
        ps.keys.press(.{ .key = note, .velocity = velocity });
        return true;
    }
    return ps.keys.let_go(note);
}

fn index_of(value: f64, count: usize, rest: usize) usize {
    if (value != value) return rest;
    return @intFromFloat(std.math.clamp(@round(value), 0.0, @as(f64, @floatFromInt(count - 1))));
}

/// The sequencer at the start of a stretch: the controls, the notes that fall
/// on its first frame, and how many frames the stretch may have before the
/// next one falls. `eng` is the engine (part_note, seq_note, the host's
/// clock), `part` the layer.
pub fn run(eng: anytype, part: anytype, frames: usize, jump_beats: f64) usize {
    const ps: *PartSeq = &part.seq;
    const v = &part.params_local.values;
    const on = v[@intFromEnum(P.seq_on)] >= 0.5;
    if (!on and !ps.busy()) return frames;
    const s = &ps.seq;
    s.step_beats = sequencer.RATE_BEATS[index_of(v[@intFromEnum(P.seq_rate)], sequencer.RATE_BEATS.len, sequencer.RATE_DEFAULT)];
    s.swing = @floatCast(std.math.clamp(if (v[@intFromEnum(P.seq_swing)] == v[@intFromEnum(P.seq_swing)]) v[@intFromEnum(P.seq_swing)] else 0.0, 0.0, 1.0));
    s.gate = @floatCast(std.math.clamp(if (v[@intFromEnum(P.seq_gate)] == v[@intFromEnum(P.seq_gate)]) v[@intFromEnum(P.seq_gate)] else 1.0, 0.1, 2.0));
    s.fill = v[@intFromEnum(P.seq_fill)] >= 0.5;
    const pattern: u8 = @intCast(index_of(v[@intFromEnum(P.seq_pattern)], sequencer.PATTERNS, 0));
    if (pattern != ps.pattern_param) {
        ps.pattern_param = pattern;
        s.asked = pattern;
    }
    // Keys it held that go to the voices, after its own notes have ended.
    var hand_over = false;
    const mode: sequencer.PlayMode = if (v[@intFromEnum(P.seq_play)] >= 0.5) .always else .keys;
    if (mode != s.mode) {
        s.stop(ps.beat);
        s.mode = mode;
        ps.by_hand = true;
        // The keys it held from now on sound as they are (it plays from C3
        // without them, and their note-offs go to the voices).
        hand_over = true;
    }

    // While the host's transport plays, its timeline is the clock (as for the arpeggiator).
    if (eng.host_playing and eng.host_beat_fresh) {
        if (@abs(eng.host_beat - ps.beat) > jump_beats) s.relocate(&ps.patterns, eng.host_beat);
        ps.beat = eng.host_beat;
    }

    if (on != ps.on) {
        ps.on = on;
        ps.by_hand = on;
        if (!on) {
            s.stop(ps.beat);
            // The keys it held sound as they are.
            hand_over = true;
        }
    }
    if (ps.on) {
        const keys = ps.keys.count > 0;
        if (s.mode == .keys) {
            if (keys) {
                s.root = ps.keys.pick(.last).?.key;
                if (!s.running) s.start(ps.beat, eng.host_playing);
            } else if (s.running) {
                s.stop(ps.beat);
            }
        } else {
            s.root = sequencer.ROOT_NOTE;
            // With the host: while it plays, from the song's position;
            // without one: while on, unless it was a clock and its last word was Stop.
            const led = eng.host_bpm > 0.0;
            if (led) ps.by_hand = false;
            const should = eng.host_playing or (!led and (ps.by_hand or !eng.host_stopped));
            if (should and !s.running) {
                s.start(ps.beat, eng.host_playing);
                if (eng.host_playing) s.relocate(&ps.patterns, ps.beat);
            } else if (!should and s.running) {
                s.stop(ps.beat);
            }
        }
    }

    const frames_per_beat = 60.0 * @as(f64, eng.sample_rate) / eng.song_bpm();
    var events: [sequencer.MAX_EVENTS]sequencer.Event = undefined;
    const count = s.advance(&ps.patterns, ps.beat, ps.beat + 1.0 / frames_per_beat, &events);
    const slide_s: f32 = @floatCast(std.math.clamp(if (v[@intFromEnum(P.seq_slide_time)] == v[@intFromEnum(P.seq_slide_time)]) v[@intFromEnum(P.seq_slide_time)] else 0.05, 0.001, 2.0));
    for (events[0..count]) |e| {
        if (e.locks) set_locks(eng, part, &ps.patterns[e.pattern], e.step);
        if (e.on) {
            eng.seq_note(part, e.note, e.velocity, e.slide_from, slide_s);
        } else if (!e.locks) {
            eng.part_note(part, false, e.note, 0, -1);
        }
    }
    if (hand_over) {
        for (ps.keys.keys[0..ps.keys.count]) |h| eng.part_note(part, true, h.key, h.velocity, -1);
        ps.keys.clear();
    }
    if (!s.running and !s.busy() and ps.lock_count > 0) clear_locks(eng, part);
    const next = s.next_event_beat() orelse return frames;
    const at = @floor((next - ps.beat) * frames_per_beat);
    if (!(at < @as(f64, @floatFromInt(frames)))) return frames;
    return @intFromFloat(@max(at, 1.0));
}

/// After a stretch of `beats`.
pub fn advance_time(ps: *PartSeq, beats: f64) void {
    if (ps.busy()) ps.beat += beats;
}

/// The locks of `step` of a pattern into the layer's parameters, in place
/// of the last trig's (a trig without locks clears them).
fn set_locks(eng: anytype, part: anytype, pattern: *const sequencer.Pattern, step: u8) void {
    const had = part.seq.lock_count > 0;
    restore(part);
    const ps: *PartSeq = &part.seq;
    const values = &part.params_local.values;
    for (pattern.locks_of(step)) |lk| {
        if (!lockable(lk.param) or ps.lock_count >= MAX_ACTIVE_LOCKS) continue;
        const value = param.within_range(lk.param, lk.value) orelse continue;
        const i = ps.lock_count;
        ps.lock_ids[i] = lk.param;
        ps.lock_base[i] = values[lk.param];
        ps.lock_vals[i] = value;
        values[lk.param] = value;
        ps.lock_count += 1;
        jumped(ps, lk.param);
    }
    // A trig without locks after one without: nothing changed.
    if (had or ps.lock_count > 0) changed(eng, part);
}

fn clear_locks(eng: anytype, part: anytype) void {
    restore(part);
    changed(eng, part);
}

/// The values the locks replaced come back. (A new version of the
/// parameters gets the locks written in again, reapply; so the locked
/// values are always the ones in place here.)
fn restore(part: anytype) void {
    const ps: *PartSeq = &part.seq;
    for (ps.lock_ids[0..ps.lock_count], ps.lock_base[0..ps.lock_count]) |id, base| {
        part.params_local.values[id] = base;
        jumped(ps, id);
    }
    ps.lock_count = 0;
}

fn jumped(ps: *PartSeq, id: u16) void {
    if (ps.jump_count < ps.jump_ids.len) {
        ps.jump_ids[ps.jump_count] = id;
        ps.jump_count += 1;
    }
}

/// How fast the smoother of a locked parameter follows at its trig: a lock
/// holds from the trig, as a p-lock does, with no click. The layer's own
/// smoothers take 20 to 56 ms (a cutoff locked 4.7 octaves down reached 650
/// cents of it in a step of 125 ms, and the step after was 395 cents too
/// dark: mod_shapes, 8-SeqLock, 2026-11-26).
pub const LOCK_SMOOTH_MS: f32 = 0.4;
/// How long they stay so: seven of that, 99.9 % of the way.
pub const LOCK_HURRY_MS: f32 = 3.0;

/// The parameters with a smoother of the layer's, in the order of the bits
/// of `hurried`: the filters' and the oscillators' warp amounts.
const FILTER_SMOOTHED = [_]param.ParamID{ .filter_cutoff, .filter_resonance, .filter_drive, .filter_morph, .filter2_cutoff, .filter2_resonance, .filter2_drive };

fn smoother_of(part: anytype, k: usize) *@TypeOf(part.cutoff_smoother) {
    return switch (k) {
        0 => &part.cutoff_smoother,
        1 => &part.reso_smoother,
        2 => &part.drive_smoother,
        3 => &part.morph_smoother,
        4 => &part.f2_cutoff_smoother,
        5 => &part.f2_reso_smoother,
        6 => &part.f2_drive_smoother,
        else => blk: {
            const slots = part.warp_smoothers[0].len;
            break :blk &part.warp_smoothers[(k - FILTER_SMOOTHED.len) / slots][(k - FILTER_SMOOTHED.len) % slots];
        },
    };
}

/// Before a stretch of `frames`: the smoothers of the parameters a trig set
/// or gave back go on LOCK_SMOOTH_MS for LOCK_HURRY_MS, then back to their
/// own pace. `warp_ids` are the warp amounts' parameters ([osc][slot]).
pub fn hurry_locked(part: anytype, warp_ids: anytype, sample_rate: f32, frames: usize) void {
    const ps: *PartSeq = &part.seq;
    const warp_count = warp_ids.len * warp_ids[0].len;
    const count = FILTER_SMOOTHED.len + warp_count;
    comptime std.debug.assert(FILTER_SMOOTHED.len + 3 * 8 <= 32);
    if (ps.hurried != 0 and ps.hurry_left == 0) {
        for (0..count) |k| {
            if (ps.hurried & (@as(u32, 1) << @intCast(k)) != 0) smoother_of(part, k).coeff = ps.own_coeff[k];
        }
        ps.hurried = 0;
    }
    if (ps.jump_count > 0) {
        const tau = LOCK_SMOOTH_MS * 0.001 * sample_rate;
        const fast = 1.0 - @exp(-1.0 / tau);
        for (0..count) |k| {
            const id: u16 = if (k < FILTER_SMOOTHED.len)
                @intFromEnum(FILTER_SMOOTHED[k])
            else
                @intFromEnum(warp_ids[(k - FILTER_SMOOTHED.len) / warp_ids[0].len][(k - FILTER_SMOOTHED.len) % warp_ids[0].len]);
            if (std.mem.indexOfScalar(u16, ps.jump_ids[0..ps.jump_count], id) == null) continue;
            const bit = @as(u32, 1) << @intCast(k);
            const s = smoother_of(part, k);
            if (ps.hurried & bit == 0) ps.own_coeff[k] = s.coeff;
            s.coeff = fast;
            ps.hurried |= bit;
        }
        ps.jump_count = 0;
        if (ps.hurried != 0) ps.hurry_left = @intFromFloat(@ceil(LOCK_HURRY_MS * 0.001 * sample_rate));
    }
    ps.hurry_left -|= @intCast(frames);
}

/// A parameter set on the audio thread (a host's automation, set_param_rt_of):
/// while a lock holds it, the value is the one it comes back to, and the
/// lock stays in place until its step ends.
pub fn automated(part: anytype, id: u16, value: f64) void {
    const ps: *PartSeq = &part.seq;
    for (ps.lock_ids[0..ps.lock_count], 0..) |lid, i| {
        if (lid != id) continue;
        ps.lock_base[i] = value;
        part.params_local.values[id] = ps.lock_vals[i];
    }
}

/// The engine is told the layer's parameters changed (as a new version would).
fn changed(eng: anytype, part: anytype) void {
    eng.layer_params_changed(part);
}

/// A new version of the parameters came in (sync_params): the locks of the
/// trig in play are written into it again.
pub fn reapply(part: anytype) void {
    const ps: *PartSeq = &part.seq;
    const values = &part.params_local.values;
    for (ps.lock_ids[0..ps.lock_count], ps.lock_base[0..ps.lock_count], ps.lock_vals[0..ps.lock_count]) |id, *base, val| {
        base.* = values[id];
        values[id] = val;
    }
}

// ── Tests ─────────────────────────────────────────────────────────────

test "step seq: a lock may set any parameter of the layer but the sequencer's own" {
    try std.testing.expect(lockable(@intFromEnum(P.filter_cutoff)));
    try std.testing.expect(!lockable(@intFromEnum(P.seq_pattern)));
    try std.testing.expect(!lockable(@intCast(param.PARAM_COUNT)));
}
