const std = @import("std");

// ── The step sequencer of a layer (#540) ──────────────────────────────
// Eight patterns of up to 64 steps, as on Elektron's machines, which alone
// have most of this; no software synth checked does (marktvergleich-17.md):
//
//   - a step is a note trig, a lock trig (its locks without a note) or off;
//     its note (from the key held, or from C3), velocity and length in
//     steps (a length over 1 ties into the steps after);
//   - trig conditions: a probability, and one of A:B (on pass A of every B
//     of the pattern), FILL / not FILL, PRE / not PRE (the last condition
//     on this sequencer was true / false), 1ST / not 1ST (the first pass);
//   - micro-timing, ±½ step in 128ths of a step; ratchets, 1 to 8 notes in
//     the step, with a ramp of velocity over them; slide: the note glides
//     from the one before, which it takes over;
//   - parameter locks: values of any parameters of the layer for a step,
//     from its trig to the next trig (the engine applies them);
//   - each pattern names the next of a chain; a change of pattern is taken
//     at the end of the pattern that plays.
//
// Time is in beats, as for the arpeggiator: `advance(from, to)` gives the
// note-ons and note-offs in the stretch, `next_event_beat` where the next
// one falls (the engine cuts its block there, so each note begins on its
// own sample), `relocate` follows a jump of the host's timeline. How the
// time is cut into stretches changes nothing in what comes out.

pub const MAX_STEPS: usize = 64;
pub const PATTERNS: usize = 8;
pub const MAX_LOCKS: usize = 256;
pub const DEFAULT_LENGTH: u8 = 16;
/// The note a step's offset is counted from when no key is held (C3).
pub const ROOT_NOTE: i32 = 60;
/// The lengths of a step, in beats, for the parameter seq_rate: 1/32,
/// 1/16T, 1/16, 1/8T, 1/8, 1/4T, 1/4, 1/2, 1/1.
pub const RATE_BEATS = [_]f64{ 0.125, 1.0 / 6.0, 0.25, 1.0 / 3.0, 0.5, 2.0 / 3.0, 1.0, 2.0, 4.0 };
pub const RATE_DEFAULT: usize = 2;

pub const Trig = enum(u8) { off = 0, note = 1, lock = 2 };

pub const Cond = enum(u8) {
    always = 0,
    ratio = 1,
    not_ratio = 2,
    fill = 3,
    not_fill = 4,
    pre = 5,
    not_pre = 6,
    first = 7,
    not_first = 8,
};

pub const Step = extern struct {
    trig: u8 = 0,
    /// Semitones from the key held (or C3), -48 to 48.
    note: i8 = 0,
    velocity: u8 = 0,
    /// The chance it plays, 0 to 100 (%); a zeroed step's 0 is read as 100.
    prob: u8 = 0,
    cond: u8 = 0,
    cond_a: u8 = 0,
    cond_b: u8 = 0,
    ratchet: u8 = 0,
    /// Off the grid, in 128ths of a step, -64 to 63.
    micro: i8 = 0,
    /// How the velocity changes over the ratchets, -127 to 127 (from the
    /// first to the last).
    ratchet_vel: i8 = 0,
    slide: u8 = 0,
    _pad: u8 = 0,
    /// In steps, 0.05 to 16 (a zeroed step's 0 is read as 0.5).
    length: f32 = 0.0,

    // A zeroed step is an empty one with the defaults: what is 0 here
    // reads as the default (memory that came zeroed, a pattern never set).
    pub fn chance(self: Step) u8 {
        return if (self.prob == 0) 100 else self.prob - 1;
    }

    pub fn vel(self: Step) u8 {
        return if (self.velocity == 0) 100 else self.velocity;
    }

    pub fn ratchets(self: Step) u8 {
        return if (self.ratchet == 0) 1 else self.ratchet;
    }

    /// The B of A:B (0: 2), and its A (0: 1), A within 1 to B.
    pub fn cond_b_of(self: Step) u8 {
        return if (self.cond_b == 0) 2 else self.cond_b;
    }

    pub fn cond_a_of(self: Step) u8 {
        return std.math.clamp(if (self.cond_a == 0) 1 else self.cond_a, 1, self.cond_b_of());
    }

    pub fn steps_long(self: Step) f32 {
        return if (self.length > 0.0) self.length else 0.5;
    }
};

pub const Lock = extern struct {
    step: u8 = 0,
    _pad: u8 = 0,
    /// A parameter of the layer (param.ParamID's number).
    param: u16 = 0,
    value: f32 = 0.0,
};

pub const Pattern = extern struct {
    steps: [MAX_STEPS]Step = [_]Step{.{}} ** MAX_STEPS,
    /// The locks, by step.
    locks: [MAX_LOCKS]Lock = [_]Lock{.{}} ** MAX_LOCKS,
    lock_count: u16 = 0,
    /// Steps in use, 1 to 64 (0: DEFAULT_LENGTH).
    length: u8 = 0,
    /// The next pattern of the chain plus 1 (0: it repeats).
    next: u8 = 0,

    pub fn steps_in_use(self: *const Pattern) usize {
        return if (self.length == 0 or self.length > MAX_STEPS) DEFAULT_LENGTH else self.length;
    }

    pub fn locks_of(self: *const Pattern, step: usize) []const Lock {
        const all = self.locks[0..@min(self.lock_count, MAX_LOCKS)];
        var lo: usize = 0;
        while (lo < all.len and all[lo].step < step) lo += 1;
        var hi = lo;
        while (hi < all.len and all[hi].step == step) hi += 1;
        return all[lo..hi];
    }
};

/// The values with a byte for "how many": the probability is stored plus
/// one, so that a zeroed step plays always. What the UI sends is a chance
/// of 0 to 100.
pub fn prob_stored(chance: u8) u8 {
    return @min(chance, 100) + 1;
}

/// A pattern as the sequencer plays it, from one anyone may send: values in
/// range, locks in order of their steps, within the pattern, each parameter
/// once a step, none beyond `param_count`.
pub fn sanitize(in: Pattern, param_count: usize) Pattern {
    var p = in;
    if (p.length > MAX_STEPS) p.length = MAX_STEPS;
    if (p.next > PATTERNS) p.next = 0;
    for (&p.steps) |*s| {
        if (s.trig > @intFromEnum(Trig.lock)) s.trig = 0;
        s.note = std.math.clamp(s.note, -48, 48);
        // Zero stays zero: it reads as the default (Step.vel and the others).
        if (s.velocity > 127) s.velocity = 127;
        if (s.prob > 101) s.prob = 101;
        if (s.cond > @intFromEnum(Cond.not_first)) s.cond = 0;
        if (s.cond_b > 8) s.cond_b = 8;
        if (s.cond_a > s.cond_b_of()) s.cond_a = s.cond_b_of();
        if (s.ratchet > 8) s.ratchet = 8;
        s.micro = std.math.clamp(s.micro, -64, 63);
        if (s.ratchet_vel == -128) s.ratchet_vel = -127;
        s.slide = @intFromBool(s.slide != 0);
        s._pad = 0;
        s.length = if (std.math.isFinite(s.length) and s.length > 0.0) std.math.clamp(s.length, 0.05, 16.0) else 0.0;
    }
    const n = p.steps_in_use();
    var kept: usize = 0;
    var locks: [MAX_LOCKS]Lock = undefined;
    for (p.locks[0..@min(p.lock_count, MAX_LOCKS)]) |l| {
        if (l.step >= n or l.param >= param_count or !std.math.isFinite(l.value)) continue;
        // No parameter reaches beyond a million (the frequencies stop at 20 kHz).
        locks[kept] = .{ .step = l.step, .param = l.param, .value = std.math.clamp(l.value, -1e6, 1e6) };
        kept += 1;
    }
    // Stable: of two locks of a parameter in a step the one sent last stays.
    std.sort.insertion(Lock, locks[0..kept], {}, struct {
        fn less(_: void, a: Lock, b: Lock) bool {
            return if (a.step != b.step) a.step < b.step else a.param < b.param;
        }
    }.less);
    // The same parameter twice in a step: the last one sent.
    var out: usize = 0;
    for (locks[0..kept]) |l| {
        if (out > 0 and p.locks[out - 1].step == l.step and p.locks[out - 1].param == l.param) {
            p.locks[out - 1] = l;
            continue;
        }
        p.locks[out] = l;
        out += 1;
    }
    for (p.locks[out..]) |*l| l.* = .{};
    p.lock_count = @intCast(out);
    return p;
}

pub const PlayMode = enum(u1) {
    /// While a key is held, from the key struck last.
    keys = 0,
    /// While the host plays (or, without one, while the sequencer is on), from C3.
    always = 1,
};

pub const Event = struct {
    /// Where in the stretch asked for, in beats.
    beat: f64,
    note: u7,
    velocity: u7,
    on: bool,
    /// A note-on that slides from this note (the one before, which it takes over).
    slide_from: ?u7 = null,
    /// A trig (note or lock) that plays: the locks of `step` of `pattern` apply from here.
    locks: bool = false,
    step: u8 = 0,
    pattern: u8 = 0,
};

pub const MAX_EVENTS: usize = 24;
/// Notes that may sound at once from long steps, and note-ons waiting
/// within a step (micro-timing, ratchets).
const MAX_SOUNDING: usize = 16;
const MAX_PENDING: usize = 16;

const Pending = struct { event: Event, off: f64 };
const Sounding = struct { note: u7, off: f64 };

pub const Sequencer = struct {
    // Set by the engine from the layer's parameters.
    step_beats: f64 = 0.25,
    /// 0 to 1: the odd steps later by up to half a step (50 % to 75 %).
    swing: f32 = 0.0,
    /// The lengths of the steps times this (0.1 to 2).
    gate: f32 = 1.0,
    fill: bool = false,
    mode: PlayMode = .keys,
    /// The pattern asked for: taken at the end of the one that plays.
    asked: u8 = 0,
    /// The note the steps are counted from (the key struck last; C3).
    root: i32 = ROOT_NOTE,

    running: bool = false,
    /// The pattern that plays, its step that comes next, the steps begun
    /// since the start, the passes of the pattern ended since it began.
    pattern: u8 = 0,
    step: u8 = 0,
    count: u64 = 0,
    pass: u32 = 0,
    /// Where step `count` lies on the grid (before swing and micro-timing).
    next_grid: f64 = 0.0,
    /// The first step after a start falls at once; the grid of the host's
    /// timeline is taken after it.
    snap: bool = false,
    pre: bool = true,
    rng: u32 = SEED,
    pending: [MAX_PENDING]Pending = undefined,
    pending_count: u8 = 0,
    sounding: [MAX_SOUNDING]Sounding = undefined,
    sounding_count: u8 = 0,
    /// The note the last note-on played (a slide starts from it).
    last_note: ?u7 = null,
    /// The last step of a pass was taken: which pattern comes next is
    /// decided when the next step is taken (a change asked for in the
    /// last half step still comes in time).
    pass_ended: bool = false,

    fn swing_of(self: *const Sequencer, count: u64) f64 {
        if ((count & 1) == 0) return 0.0;
        return @as(f64, std.math.clamp(self.swing, 0.0, 1.0)) * 0.5 * self.step_beats;
    }

    /// Where the next step is taken: half a step before its grid point, so
    /// that its micro-timing may put a note before it.
    fn take_at(self: *const Sequencer) f64 {
        return self.next_grid + self.swing_of(self.count) - 0.5 * self.step_beats;
    }

    /// Start at `beat` with the first step of the pattern asked for.
    /// `synced`: the steps after the first go on the grid of the host's timeline.
    pub fn start(self: *Sequencer, beat: f64, synced: bool) void {
        self.running = true;
        self.pattern = self.asked;
        self.step = 0;
        self.count = 0;
        self.pass = 0;
        self.pre = true;
        self.next_grid = beat;
        self.snap = synced;
        self.pending_count = 0;
        self.last_note = null;
        self.pass_ended = false;
    }

    const SEED: u32 = 0x6D2B79F5;

    /// The chances of its steps from their start (Engine.reset_chance).
    pub fn reset_chance(self: *Sequencer) void {
        self.rng = SEED;
    }

    /// Stop: what sounds ends at `beat`, nothing more begins.
    pub fn stop(self: *Sequencer, beat: f64) void {
        self.running = false;
        self.pending_count = 0;
        for (self.sounding[0..self.sounding_count]) |*s| s.off = @min(s.off, beat);
    }

    /// The host's timeline stands at `beat` (it started, jumped or came round
    /// a loop): what sounds ends there, and the step on the grid there or
    /// next plays. In `always` its place in the pattern is counted from the
    /// start of the song, so the pattern lines up with the bars.
    pub fn relocate(self: *Sequencer, patterns: *const [PATTERNS]Pattern, beat: f64) void {
        if (!self.running) return;
        for (self.sounding[0..self.sounding_count]) |*s| s.off = @min(s.off, beat);
        self.pending_count = 0;
        self.snap = false;
        const g = self.step_beats;
        const on = @abs(beat / g - @round(beat / g)) < 1e-6;
        const k: f64 = if (on) @round(beat / g) else @floor(beat / g) + 1.0;
        self.next_grid = k * g;
        if (self.mode == .always and k >= 0.0) {
            const steps: u64 = @intFromFloat(@min(k, 1e15));
            const len: u64 = patterns[self.pattern].steps_in_use();
            self.count = steps;
            self.step = @intCast(steps % len);
            self.pass = @intCast(@min(steps / len, std.math.maxInt(u32)));
        }
    }

    /// The note-ons and note-offs between `from` (included) and `to`
    /// (excluded), in the order they sound.
    pub fn advance(self: *Sequencer, patterns: *const [PATTERNS]Pattern, from: f64, to: f64, out: *[MAX_EVENTS]Event) usize {
        var n: usize = 0;
        // A note-on may need four entries: the note-offs of its key and of
        // the note it slides from, one of the oldest when all are sounding,
        // and itself.
        while (n + 4 <= MAX_EVENTS) {
            const What = enum { none, off, pending, step };
            var best: f64 = std.math.inf(f64);
            var what: What = .none;
            var which: usize = 0;
            for (self.sounding[0..self.sounding_count], 0..) |s, i| {
                if (s.off < best) {
                    best = s.off;
                    what = .off;
                    which = i;
                }
            }
            for (self.pending[0..self.pending_count], 0..) |p, i| {
                // At the same beat a note-off goes first.
                if (p.event.beat < best) {
                    best = p.event.beat;
                    what = .pending;
                    which = i;
                }
            }
            if (self.running and self.take_at() < best) {
                best = self.take_at();
                what = .step;
            }
            if (what == .none or best >= to) break;
            const at = @max(best, from);
            switch (what) {
                .none => unreachable,
                .off => {
                    out[n] = .{ .beat = at, .note = self.sounding[which].note, .velocity = 0, .on = false };
                    n += 1;
                    self.drop_sounding(which);
                },
                .pending => {
                    const p = self.pending[which];
                    self.pending[which] = self.pending[self.pending_count - 1];
                    self.pending_count -= 1;
                    var e = p.event;
                    e.beat = at;
                    if (e.on) {
                        // The same key, or the note slid from, ends here first.
                        var i: usize = 0;
                        while (i < self.sounding_count) {
                            const s = self.sounding[i];
                            const ends = s.note == e.note or (e.slide_from != null and s.note == e.slide_from.?);
                            if (!ends) {
                                i += 1;
                                continue;
                            }
                            out[n] = .{ .beat = at, .note = s.note, .velocity = 0, .on = false };
                            n += 1;
                            self.drop_sounding(i);
                        }
                        // All taken (long notes over many steps): the one that
                        // would end first ends now, so no note is left without its off.
                        if (self.sounding_count == MAX_SOUNDING) {
                            var first: usize = 0;
                            for (self.sounding[0..self.sounding_count], 0..) |snd, j| {
                                if (snd.off < self.sounding[first].off) first = j;
                            }
                            out[n] = .{ .beat = at, .note = self.sounding[first].note, .velocity = 0, .on = false };
                            n += 1;
                            self.drop_sounding(first);
                        }
                        self.sounding[self.sounding_count] = .{ .note = e.note, .off = @max(p.off, at) };
                        self.sounding_count += 1;
                    }
                    out[n] = e;
                    n += 1;
                },
                .step => self.take_step(patterns),
            }
        }
        return n;
    }

    fn drop_sounding(self: *Sequencer, i: usize) void {
        self.sounding[i] = self.sounding[self.sounding_count - 1];
        self.sounding_count -= 1;
    }

    fn push(self: *Sequencer, event: Event, off: f64) void {
        if (self.pending_count >= MAX_PENDING) return;
        self.pending[self.pending_count] = .{ .event = event, .off = off };
        self.pending_count += 1;
    }

    /// The step at the grid: its note-ons wait in pending; the grid moves on.
    fn take_step(self: *Sequencer, patterns: *const [PATTERNS]Pattern) void {
        if (self.pass_ended) {
            // The end of the pattern: the one asked for, or the next of the chain.
            self.pass_ended = false;
            const ended = &patterns[self.pattern];
            if (self.asked != self.pattern) {
                self.pattern = self.asked;
                self.pass = 0;
            } else if (ended.next != 0 and ended.next - 1 != self.pattern) {
                self.pattern = ended.next - 1;
                self.asked = self.pattern;
                self.pass = 0;
            }
        }
        const pat = &patterns[self.pattern];
        const len = pat.steps_in_use();
        const idx: usize = @min(self.step, len - 1);
        const s = pat.steps[idx];
        const grid_at = self.next_grid + self.swing_of(self.count);
        if (s.trig != @intFromEnum(Trig.off) and self.plays(s)) {
            const at = grid_at + @as(f64, @floatFromInt(s.micro)) / 128.0 * self.step_beats;
            if (s.trig == @intFromEnum(Trig.lock)) {
                self.push(.{ .beat = at, .note = 0, .velocity = 0, .on = false, .locks = true, .step = @intCast(idx), .pattern = self.pattern }, at);
            } else {
                const note: u7 = @intCast(std.math.clamp(self.root + s.note, 0, 127));
                const steps_long: f64 = s.steps_long();
                const gate: f64 = std.math.clamp(self.gate, 0.1, 2.0);
                const long = @max(steps_long * self.step_beats * gate, 0.01 * self.step_beats);
                const r: usize = s.ratchets();
                const sub = self.step_beats / @as(f64, @floatFromInt(r));
                for (0..r) |i| {
                    const ramp: i32 = if (r > 1) @divTrunc(@as(i32, s.ratchet_vel) * @as(i32, @intCast(i)), @as(i32, @intCast(r - 1))) else 0;
                    const vel: u7 = @intCast(std.math.clamp(@as(i32, s.vel()) + ramp, 1, 127));
                    const on_at = at + sub * @as(f64, @floatFromInt(i));
                    // Each ratchet but the last sounds half its part of the
                    // step; the last to the step's length (from its start).
                    const off_at = if (i + 1 < r) on_at + 0.5 * sub else @max(at + long, on_at + 0.01 * self.step_beats);
                    const slide_from: ?u7 = if (i == 0 and s.slide != 0) self.last_note else null;
                    self.push(.{ .beat = on_at, .note = note, .velocity = vel, .on = true, .slide_from = slide_from, .locks = i == 0, .step = @intCast(idx), .pattern = self.pattern }, off_at);
                }
                self.last_note = note;
            }
        }
        self.count += 1;
        self.next_grid += self.step_beats;
        if (self.snap) {
            self.snap = false;
            self.next_grid = (@floor(grid_at / self.step_beats + 1e-9) + 1.0) * self.step_beats;
        }
        if (idx + 1 < len) {
            self.step = @intCast(idx + 1);
            return;
        }
        self.step = 0;
        self.pass +%= 1;
        self.pass_ended = true;
    }

    /// A step's trig conditions and its probability.
    fn plays(self: *Sequencer, s: Step) bool {
        const cond: Cond = if (s.cond <= @intFromEnum(Cond.not_first)) @enumFromInt(s.cond) else .always;
        const b: u32 = s.cond_b_of();
        const a: u32 = s.cond_a_of();
        var result = switch (cond) {
            .always => true,
            .ratio => self.pass % b == a - 1,
            .not_ratio => self.pass % b != a - 1,
            .fill => self.fill,
            .not_fill => !self.fill,
            .pre => self.pre,
            .not_pre => !self.pre,
            .first => self.pass == 0,
            .not_first => self.pass != 0,
        };
        const chance = s.chance();
        if (result and chance < 100) {
            // Memory that came zeroed has no seed.
            var x = if (self.rng == 0) SEED else self.rng;
            x ^= x << 13;
            x ^= x >> 17;
            x ^= x << 5;
            self.rng = x;
            result = (x % 100) < chance;
        }
        // PRE asks for the last step with a condition (or a chance) of its own.
        if ((cond != .always or chance < 100) and cond != .pre and cond != .not_pre) self.pre = result;
        return result;
    }

    /// The beat of the next event (or of the next step to take), if any.
    pub fn next_event_beat(self: *const Sequencer) ?f64 {
        var best: f64 = std.math.inf(f64);
        for (self.sounding[0..self.sounding_count]) |s| best = @min(best, s.off);
        for (self.pending[0..self.pending_count]) |p| best = @min(best, p.event.beat);
        if (self.running) best = @min(best, self.take_at());
        return if (std.math.isInf(best)) null else best;
    }

    /// Whether anything still sounds or waits.
    pub fn busy(self: *const Sequencer) bool {
        return self.running or self.sounding_count > 0 or self.pending_count > 0;
    }
};

// ── Tests ─────────────────────────────────────────────────────────────

const testing = std.testing;

fn run(seq: *Sequencer, pats: *const [PATTERNS]Pattern, from: f64, to: f64, stretch: f64, out: []Event) usize {
    var n: usize = 0;
    var at = from;
    var buf: [MAX_EVENTS]Event = undefined;
    while (at < to) {
        const end = @min(at + stretch, to);
        const got = seq.advance(pats, at, end, &buf);
        for (buf[0..got]) |e| {
            if (n < out.len) out[n] = e;
            n += 1;
        }
        // Like the engine: a stretch ends where the next event falls.
        at = if (got == MAX_EVENTS - 1 or got == MAX_EVENTS) at else end;
    }
    return n;
}

fn ons(events: []const Event, out: []f64) usize {
    var n: usize = 0;
    for (events) |e| {
        if (!e.on) continue;
        out[n] = e.beat;
        n += 1;
    }
    return n;
}

fn pattern_of(notes: []const ?i8) Pattern {
    var p = Pattern{};
    p.length = @intCast(notes.len);
    for (notes, 0..) |maybe, i| if (maybe) |n| {
        p.steps[i] = .{ .trig = 1, .note = n, .velocity = 100, .length = 0.5 };
    };
    return p;
}

test "sequencer: the notes of a pattern on the grid, each its length long, the same however the time is cut" {
    var pats = [_]Pattern{.{}} ** PATTERNS;
    pats[0] = pattern_of(&.{ 0, null, 7, 12 });
    pats[0].steps[3].length = 2.5;
    var events: [64]Event = undefined;
    var seq = Sequencer{};
    seq.start(0.0, false);
    const n = run(&seq, &pats, 0.0, 2.0, 0.01, &events);
    // Two passes of 4 sixteenths: notes at 0, .5, .75, then 1, 1.5, 1.75.
    var at: [16]f64 = undefined;
    const k = ons(events[0..n], &at);
    try testing.expectEqual(@as(usize, 6), k);
    try testing.expectEqualSlices(f64, &.{ 0.0, 0.5, 0.75, 1.0, 1.5, 1.75 }, at[0..6]);
    try testing.expectEqual(@as(u7, 72), events[n - 1].note);
    // C3 off after half a step; the C4 tied over 2.5 steps off at 0.75 + 0.625.
    var off_c3: f64 = -1.0;
    var off_c4: f64 = -1.0;
    for (events[0..n]) |e| {
        if (!e.on and e.note == 60 and off_c3 < 0.0) off_c3 = e.beat;
        if (!e.on and e.note == 72 and off_c4 < 0.0) off_c4 = e.beat;
    }
    try testing.expectApproxEqAbs(@as(f64, 0.125), off_c3, 1e-9);
    try testing.expectApproxEqAbs(@as(f64, 1.375), off_c4, 1e-9);
    for ([_]f64{ 0.25, 0.0625, 0.3 }) |stretch| {
        var other: [64]Event = undefined;
        var again = Sequencer{};
        again.start(0.0, false);
        const m = run(&again, &pats, 0.0, 2.0, stretch, &other);
        try testing.expectEqual(n, m);
        for (events[0..n], other[0..m]) |a, b| {
            try testing.expectEqual(a.on, b.on);
            try testing.expectEqual(a.note, b.note);
            try testing.expectApproxEqAbs(a.beat, b.beat, 1e-9);
        }
    }
}

test "sequencer: micro-timing puts a note before and after its step; swing delays the odd steps" {
    var pats = [_]Pattern{.{}} ** PATTERNS;
    pats[0] = pattern_of(&.{ 0, 0, 0, 0 });
    pats[0].steps[1].micro = -32; // a quarter step early
    pats[0].steps[2].micro = 64 - 1;
    var events: [32]Event = undefined;
    var seq = Sequencer{};
    seq.start(1.0, false);
    const n = run(&seq, &pats, 1.0, 2.0, 0.05, &events);
    var at: [8]f64 = undefined;
    _ = ons(events[0..n], &at);
    try testing.expectApproxEqAbs(@as(f64, 1.25 - 0.0625), at[1], 1e-9);
    try testing.expectApproxEqAbs(@as(f64, 1.5 + 63.0 / 128.0 * 0.25), at[2], 1e-9);
    pats[0] = pattern_of(&.{ 0, 0, 0, 0 });
    var sw = Sequencer{ .swing = 1.0 };
    sw.start(0.0, false);
    const m = run(&sw, &pats, 0.0, 1.0, 0.05, &events);
    const k = ons(events[0..m], &at);
    try testing.expectEqual(@as(usize, 4), k);
    try testing.expectEqualSlices(f64, &.{ 0.0, 0.375, 0.5, 0.875 }, at[0..4]);
}

test "sequencer: ratchets divide the step, the velocity ramps over them" {
    var pats = [_]Pattern{.{}} ** PATTERNS;
    pats[0] = pattern_of(&.{ 0, null });
    pats[0].steps[0].ratchet = 4;
    pats[0].steps[0].velocity = 40;
    pats[0].steps[0].ratchet_vel = 60;
    var events: [32]Event = undefined;
    var seq = Sequencer{};
    seq.start(0.0, false);
    const n = run(&seq, &pats, 0.0, 0.5, 0.05, &events);
    var vels: [8]u7 = undefined;
    var beats: [8]f64 = undefined;
    var k: usize = 0;
    for (events[0..n]) |e| if (e.on) {
        vels[k] = e.velocity;
        beats[k] = e.beat;
        k += 1;
    };
    try testing.expectEqual(@as(usize, 4), k);
    try testing.expectEqualSlices(u7, &.{ 40, 60, 80, 100 }, vels[0..4]);
    try testing.expectEqualSlices(f64, &.{ 0.0, 0.0625, 0.125, 0.1875 }, beats[0..4]);
}

test "sequencer: A:B, FILL, PRE, 1ST and a probability decide which trigs play" {
    var pats = [_]Pattern{.{}} ** PATTERNS;
    pats[0] = pattern_of(&.{ 0, 1, 2, 3 });
    pats[0].steps[0].cond = @intFromEnum(Cond.ratio);
    pats[0].steps[0].cond_a = 2;
    pats[0].steps[0].cond_b = 3;
    pats[0].steps[1].cond = @intFromEnum(Cond.pre);
    pats[0].steps[2].cond = @intFromEnum(Cond.fill);
    pats[0].steps[3].cond = @intFromEnum(Cond.first);
    var events: [64]Event = undefined;
    var seq = Sequencer{};
    seq.start(0.0, false);
    const n = run(&seq, &pats, 0.0, 6.0, 0.1, &events);
    var played = [_]usize{0} ** 4;
    var played_in_pass = [_][6]bool{[_]bool{false} ** 6} ** 4;
    for (events[0..n]) |e| if (e.on) {
        const i: usize = @as(usize, e.note) - 60;
        played[i] += 1;
        played_in_pass[i][@intFromFloat(@floor(e.beat))] = true;
    };
    // Pass 2 and 5 of 6 (A = 2 of every 3).
    try testing.expectEqualSlices(bool, &.{ false, true, false, false, true, false }, &played_in_pass[0]);
    // PRE: where step 0 played.
    try testing.expectEqualSlices(bool, &played_in_pass[0], &played_in_pass[1]);
    try testing.expectEqual(@as(usize, 0), played[2]);
    try testing.expectEqual(@as(usize, 1), played[3]);
    // With the fill on, the fill step plays every pass.
    var f = Sequencer{ .fill = true };
    f.start(0.0, false);
    const m = run(&f, &pats, 0.0, 6.0, 0.1, &events);
    var fills: usize = 0;
    for (events[0..m]) |e| if (e.on and e.note == 62) {
        fills += 1;
    };
    try testing.expectEqual(@as(usize, 6), fills);
    // 30 %: about 30 of 100 passes, the same for the same seed.
    var q = [_]Pattern{.{}} ** PATTERNS;
    q[0] = pattern_of(&.{0});
    q[0].steps[0].prob = prob_stored(30);
    var many: [256]Event = undefined;
    var p1 = Sequencer{};
    p1.start(0.0, false);
    const c1 = run(&p1, &q, 0.0, 25.0, 0.5, &many);
    var p2 = Sequencer{};
    p2.start(0.0, false);
    const c2 = run(&p2, &q, 0.0, 25.0, 0.5, &many);
    try testing.expectEqual(c1, c2);
    try testing.expect(c1 / 2 >= 18 and c1 / 2 <= 42);
}

test "sequencer: a slide starts from the note before and ends it there; a lock trig gives its locks without a note" {
    var pats = [_]Pattern{.{}} ** PATTERNS;
    pats[0] = pattern_of(&.{ 0, 5 });
    pats[0].steps[0].length = 4.0;
    pats[0].steps[1].slide = 1;
    pats[1] = pattern_of(&.{null});
    pats[1].steps[0].trig = @intFromEnum(Trig.lock);
    var events: [32]Event = undefined;
    var seq = Sequencer{};
    seq.start(0.0, false);
    const n = run(&seq, &pats, 0.0, 0.5, 0.05, &events);
    var slid = false;
    for (events[0..n], 0..) |e, i| {
        if (e.on and e.note == 65) {
            try testing.expectEqual(@as(?u7, 60), e.slide_from);
            // The note before ends at the same beat, before it.
            try testing.expect(!events[i - 1].on and events[i - 1].note == 60);
            try testing.expectApproxEqAbs(e.beat, events[i - 1].beat, 1e-12);
            slid = true;
        }
    }
    try testing.expect(slid);
    var lk = Sequencer{ .asked = 1 };
    lk.start(0.0, false);
    const m = run(&lk, &pats, 0.0, 0.25, 0.05, &events);
    try testing.expectEqual(@as(usize, 1), m);
    try testing.expect(events[0].locks and !events[0].on and events[0].step == 0);
}

test "sequencer: a pattern asked for plays from the end of the one that plays; a chain goes on to its next" {
    var pats = [_]Pattern{.{}} ** PATTERNS;
    pats[0] = pattern_of(&.{ 0, 0 });
    pats[1] = pattern_of(&.{ 1, 1 });
    pats[1].next = 3; // then pattern 2
    pats[2] = pattern_of(&.{ 2, 2 });
    var events: [32]Event = undefined;
    var seq = Sequencer{};
    seq.start(0.0, false);
    _ = run(&seq, &pats, 0.0, 0.25, 0.05, &events);
    seq.asked = 1;
    const n = run(&seq, &pats, 0.25, 1.5, 0.05, &events);
    var notes: [16]u7 = undefined;
    var k: usize = 0;
    for (events[0..n]) |e| if (e.on) {
        notes[k] = e.note;
        k += 1;
    };
    // The last step of pattern 0, pattern 1, then the chain's pattern 2.
    try testing.expectEqualSlices(u7, &.{ 60, 61, 61, 62, 62 }, notes[0..k]);
}

test "sequencer: in `always`, a jump of the host puts the pattern where the song's position says" {
    var pats = [_]Pattern{.{}} ** PATTERNS;
    pats[0] = pattern_of(&.{ 0, 1, 2, 3, 4, 5, 6, 7 });
    var seq = Sequencer{ .mode = .always };
    seq.start(0.0, true);
    var events: [16]Event = undefined;
    seq.relocate(&pats, 9.5); // step 38 of the song: step 6 of the pattern
    const n = run(&seq, &pats, 9.5, 9.75, 0.05, &events);
    try testing.expect(n >= 1 and events[0].on);
    try testing.expectEqual(@as(u7, 66), events[0].note);
    try testing.expectApproxEqAbs(@as(f64, 9.5), events[0].beat, 1e-9);
}

test "sequencer: with every slot of the sounding notes taken, the oldest ends and no note hangs (review R5)" {
    var pats = [_]Pattern{.{}} ** PATTERNS;
    pats[0].length = 20;
    for (0..20) |i| pats[0].steps[i] = .{ .trig = 1, .note = @intCast(i), .length = 16.0 };
    var seq = Sequencer{ .gate = 2.0 };
    seq.start(0.0, false);
    var events: [256]Event = undefined;
    const n = run(&seq, &pats, 0.0, 5.0, 0.05, &events);
    seq.stop(5.0);
    const m = run(&seq, &pats, 5.0, 6.0, 0.05, events[n..]);
    var on = [_]i32{0} ** 128;
    for (events[0 .. n + m]) |e| {
        if (e.locks and !e.on) continue;
        on[e.note] += if (e.on) 1 else -1;
    }
    for (on) |c| try testing.expectEqual(@as(i32, 0), c);
}

test "sequencer: sanitize holds steps and locks to their ranges, the locks in order, one a parameter and step" {
    var p = Pattern{};
    p.length = 99;
    p.next = 40;
    p.steps[3] = .{ .trig = 9, .note = 100, .velocity = 0, .prob = 250, .cond = 77, .cond_a = 9, .cond_b = 0, .ratchet = 0, .length = std.math.inf(f32) };
    p.locks[0] = .{ .step = 5, .param = 10, .value = 1.0 };
    p.locks[1] = .{ .step = 2, .param = 3, .value = 2.0 };
    p.locks[2] = .{ .step = 5, .param = 10, .value = 3.0 };
    p.locks[3] = .{ .step = 70, .param = 1, .value = 0.0 };
    p.locks[4] = .{ .step = 1, .param = 2000, .value = 0.0 };
    p.lock_count = 5;
    const s = sanitize(p, 1000);
    try testing.expectEqual(@as(u8, 64), s.length);
    try testing.expectEqual(@as(u8, 0), s.next);
    try testing.expectEqual(@as(u8, 0), s.steps[3].trig);
    try testing.expectEqual(@as(i8, 48), s.steps[3].note);
    // Zero reads as the default; an A beyond B (here the default 2) is B.
    try testing.expectEqual(@as(u8, 100), s.steps[3].vel());
    try testing.expectEqual(@as(u8, 2), s.steps[3].cond_b_of());
    try testing.expectEqual(@as(u8, 2), s.steps[3].cond_a);
    try testing.expectEqual(@as(u8, 1), s.steps[3].ratchets());
    // An empty pattern stays all zeros.
    const none = sanitize(.{}, 1000);
    try testing.expect(std.mem.allEqual(u8, std.mem.asBytes(&none), 0));
    try testing.expectEqual(@as(f32, 0.0), s.steps[3].length);
    try testing.expectEqual(@as(u16, 2), s.lock_count);
    try testing.expectEqual(@as(u8, 2), s.locks[0].step);
    try testing.expectEqual(@as(f32, 3.0), s.locks[1].value);
    try testing.expectEqual(@as(usize, 1), s.locks_of(5).len);
    try testing.expectEqual(@as(usize, 0), s.locks_of(4).len);
}
