const std = @import("std");
const param = @import("param.zig");
const audio_in = @import("audio_in.zig");
const classic_mod = @import("../dsp/effects/vocoder_classic.zig");
const clear_mod = @import("../dsp/effects/vocoder_clear.zig");
const dispersion = @import("../dsp/utilities/dispersion.zig");
const glide = @import("../dsp/utilities/glide.zig");

// ── The vocoder of a layer's effect chain (WP-451) ───────────────────────
// The carrier is the layer's sound where the vocoder stands in the chain;
// the modulator is the engine's audio input (eng.modulator(): the plugin's
// side chain, the UR22's input 1 with --modulator-input, or a file for the
// measurements). Two kinds: Classic (a filter bank) and Clear (linear
// prediction on a warped scale). At a mix of zero it is out of the signal
// and rests; a change of kind fades over SWITCH_S.

/// A change of kind or of the number of bands fades over this: longer than a
/// frame of Clear (23 ms), whose analysis the incoming kind starts afresh.
pub const SWITCH_S: f32 = 0.03;
/// The mix glides to where it is set (a step at each block was a zipper),
/// behind two lowpasses of this time each (behind one it set off at full
/// speed, with a kink): nine tenths of the way in 31 ms, as a change of kind.
/// Twice the time of the delay's and the reverb's mix: the wet sound here can
/// have the opposite phase of the dry one, and what they cancel to on the way
/// is 15 dB less of a click (computed) over twice the time.
pub const MIX_GLIDE_S: f32 = 0.008;
const MIX_CONTROL_PERIOD: u32 = 16;
/// The powers of the dry and the wet sound and what they have in common, for
/// the mix: over this while the wet one is on its way (a fade, the start),
/// and over this while both stand (a low note's own beat stays out of it).
pub const POWER_FAST_S: f32 = 0.01;
pub const POWER_SLOW_S: f32 = 0.2;
/// What comes in starts from rest and runs unheard until it sounds at its
/// level, then the fade starts (a fade from the first sample left a hole of
/// up to 17 dB; after a fixed 25 ms Clear, whose gain and level match settle
/// over about 60 ms, still stood 1.1 dB under). Clear: until its level match
/// is set, has come in over a hop and has left its dispersion (begun in the
/// hop that sets it, the fade let the last of a start 12 dB over through).
/// Classic: until its bank and its followers have settled
/// (classic_mod.settled_s), at least WARM_MIN_S. Never longer than WARM_MAX_S.
/// The narrowest band there is, the lowest of 40, is 29.8 Hz wide and takes
/// 110 ms of it, its followers 30.
pub const WARM_MIN_S: f32 = 0.025;
/// While it is unheard its followers are no slower than this, and take the
/// time the knob says as it comes in: at 200 ms they would have needed
/// 600 ms, and the new bank came in 5 dB low.
const WARM_RESPONSE_MS: f32 = 10.0;
/// A voice whose key is down is held for the vocoder while its envelope is over
/// this share of its own peak (-20 dB; velocity and level come after it). A
/// plucked note has died away long before its key comes up, and the next one,
/// played into it, begins as after one let go. Of 108 pairs of notes 59 come in
/// right that way where 25 dB are left of the last, and 67 where 35 are; taken
/// for held 15 and 13. A soft sound that stays under it loses nothing: of 88
/// that beat or swing none did so wider for it.
pub const HELD_OVER: f32 = 0.1;
pub const WARM_MAX_S: f32 = 0.15;

pub const Kind = enum(u1) { classic, clear };

/// The weights of what comes in and what goes out with `left` of `len`
/// samples of the fade to go (beyond `len`: still warming, all the old).
/// Equal power: the weight at t is the other's at 1 - t.
fn fade_weights(left: u32, len: u32) [2]f32 {
    const t = @min(1.0, @as(f32, @floatFromInt(left)) / @as(f32, @floatFromInt(len)));
    return .{ @cos(0.5 * std.math.pi * t), @sin(0.5 * std.math.pi * t) };
}

/// The gain that brings a sum of two sounds from the power it has (`is`) to
/// the power asked for (`want`). Two that cancel meet a zero on the way, and
/// there no gain helps. Down to LEAST_SHARE of the power the gain is what is
/// asked for; under it, it goes on as a cubic with the same value, slope and
/// curvature, to 2 at the zero (2.4 at most on the way). Stopped hard at 2,
/// it had a corner, and Clear going out of a held sine of nearly opposite
/// phase clicked.
fn level_gain(want: f32, is: f32) f32 {
    if (!(want > 1e-12)) return 1.0;
    const share = @max(is, 0.0) / want;
    if (share >= LEAST_SHARE) return @sqrt(1.0 / share);
    const value = 1.0 / @sqrt(LEAST_SHARE);
    const slope = -0.5 * value / LEAST_SHARE;
    const curvature = 0.75 * value / (LEAST_SHARE * LEAST_SHARE);
    const cubic = (value - slope * LEAST_SHARE + 0.5 * curvature * LEAST_SHARE * LEAST_SHARE - 2.0) / (LEAST_SHARE * LEAST_SHARE * LEAST_SHARE);
    const u = share - LEAST_SHARE;
    return value + u * (slope + u * (0.5 * curvature + u * cubic));
}
/// Two sounds of one level and a correlation of -0.4 have 0.3 midway.
const LEAST_SHARE = 0.28;

/// The powers of two sounds and their cross power: the dry sound and the wet
/// one, or what goes out in a fade (`dry`) and what comes in (`wet`).
const Powers = struct {
    dry: f32 = 0.0,
    wet: f32 = 0.0,
    cross: f32 = 0.0,

    fn towards(a: Powers, b: Powers, t: f32) Powers {
        return .{ .dry = a.dry + (b.dry - a.dry) * t, .wet = a.wet + (b.wet - a.wet) * t, .cross = a.cross + (b.cross - a.cross) * t };
    }

    /// The gain that brings (1 - m) dry + m wet to the power on the straight
    /// line from the dry sound's to the wet one's. 1 at both ends, and never
    /// under 1: the sum has at most that power, when the two go together, and
    /// half of it midway when they have nothing in common (the hole of 3 dB
    /// in the middle of the knob, or on its way up).
    fn mix_gain(p: Powers, m: f32) f32 {
        const d = 1.0 - m;
        const want = d * p.dry + m * p.wet;
        const is = d * d * p.dry + m * m * p.wet + 2.0 * m * d * p.cross;
        return level_gain(want, is);
    }

    /// The gain that brings the fade `out` dry + `in` wet to the power of its
    /// weighted parts, whatever the two have in common.
    fn fade_gain(p: Powers, in: f32, out: f32) f32 {
        const want = out * out * p.dry + in * in * p.wet;
        const is = want + 2.0 * in * out * p.cross;
        return level_gain(want, is);
    }
};

/// The powers of two stereo sounds as they go by, over the last `span`
/// samples or so, from the first block on their plain mean.
const Follower = struct {
    now: Powers = .{},
    seen: f32 = 0.0,

    /// One block more, over `span` samples (0: this block alone); returns
    /// what it knew before.
    fn hear(self: *Follower, dry_l: []const f32, dry_r: []const f32, wet_l: []const f32, wet_r: []const f32, span: f32) Powers {
        const before = self.now;
        var sum: Powers = .{};
        for (wet_l, wet_r, dry_l, dry_r) |wl, wr, dl, dr| {
            sum.dry += dl * dl + dr * dr;
            sum.wet += wl * wl + wr * wr;
            sum.cross += dl * wl + dr * wr;
        }
        const nf: f32 = @floatFromInt(@max(wet_l.len, 1));
        self.seen = @min(self.seen, span) + nf;
        self.now = before.towards(.{ .dry = sum.dry / nf, .wet = sum.wet / nf, .cross = sum.cross / nf }, nf / self.seen);
        return before;
    }
};

/// Under -100 dBFS.
fn is_silent(samples: []const f32) bool {
    var peak: f32 = 0.0;
    for (samples) |x| peak = @max(peak, @abs(x));
    return peak < 1e-5;
}

/// What fades out: the other kind, or the filter bank of before a change of
/// its number of bands.
const Source = enum { classic, clear, classic_old };

pub const VocoderFx = struct {
    const Self = @This();

    classic: classic_mod.ClassicVocoder = .{},
    /// The bank of before a change of the number of bands, while it fades.
    classic_old: classic_mod.ClassicVocoder = .{},
    clear: clear_mod.ClearVocoder = .{},
    kind: Kind = .classic,
    /// What fades out, and how far the fade is (samples left).
    fading: ?Source = null,
    fade_left: u32 = 0,
    fade_len: u32 = 1,
    /// While what comes in runs unheard, and how long it may still.
    warming: bool = false,
    warm_left: u32 = 0,
    /// In the signal, or on its way in or out. A vocoder of zeroes rests: a
    /// new engine writes nothing here.
    awake: bool = false,
    /// Whether nothing sounded in front of the vocoder before this block (the
    /// layer's, set by the engine): then it is in the signal from the first
    /// sample on when its mix is turned up.
    quiet_before: bool = true,
    /// The keys of the layer (set by the engine): a note starts with this
    /// stretch while every other is let go; of those that started before one
    /// is in its attack, one is held.
    note_starts: bool = false,
    note_rises: bool = false,
    note_held: bool = true,
    /// The mix was turned up under a sound: both kinds started from rest, the
    /// dry sound stays until the one that plays has its level.
    waking: bool = false,
    rate: f32 = 44100.0,
    /// What goes out in a fade and what comes in, heard since the warming.
    pair: Follower = .{},
    /// Samples Clear has run with its level match set, while it warms.
    settled_for: usize = 0,
    /// As many until what it was before is out of it.
    clear_arrives: usize = 0,
    /// The mix as it glides (MIX_GLIDE_S), the samples until its next
    /// control step, and the share of the way a lowpass goes in one. In f64:
    /// in f32 the lowpasses stand still 1.3e-6 short of a mix of 1 (at 8 ms
    /// and 44.1 kHz, more at higher rates), and it never was the wet sound.
    mix_line: glide.Line(f64, MIX_CONTROL_PERIOD) = .{},
    mix_countdown: u32 = 0,
    mix_alpha: f64 = 1.0,
    /// What the mix knows of the dry sound and the wet one.
    powers: Follower = .{},
    dry_l: [clear_mod.BLOCK]f32 = undefined,
    dry_r: [clear_mod.BLOCK]f32 = undefined,
    old_l: [clear_mod.BLOCK]f32 = undefined,
    old_r: [clear_mod.BLOCK]f32 = undefined,

    /// `taps`: dispersion.for_rate(rate), worked out off the audio thread.
    pub fn init(self: *Self, rate: f32, taps: *const dispersion.Taps) void {
        self.rate = rate;
        self.classic = classic_mod.ClassicVocoder.init(rate);
        self.classic_old = self.classic;
        self.clear.init_in(rate, taps);
        self.fade_len = @max(1, @as(u32, @intFromFloat(SWITCH_S * rate)));
        self.clear_arrives = clear_mod.BLOCK + @as(usize, @intFromFloat(@ceil((dispersion.LEAD_S + dispersion.SPREAD_S) * rate)));
        self.mix_alpha = glide.alpha(f64, MIX_CONTROL_PERIOD, MIX_GLIDE_S, rate);
        self.put_mix(0.0);
        self.fading = null;
        self.awake = false;
        self.waking = false;
        self.warming = false;
    }

    /// The mix at `value` at once.
    fn put_mix(self: *Self, value: f32) void {
        self.mix_line.put(value);
        self.mix_countdown = 0;
    }

    /// Out of the signal at once, on the audio thread: what has sounded is
    /// gone when the mix is turned up again (`wake` starts both kinds from
    /// rest). What the rate sets stays (`init`).
    pub fn halt(self: *Self) void {
        self.put_mix(0.0);
        self.fading = null;
        self.awake = false;
        self.waking = false;
        self.warming = false;
    }

    fn settings_of(values: []const f64) struct { kind: Kind, classic: classic_mod.Settings, clear: clear_mod.Settings } {
        // Every setting within its range, and what is no number at its
        // default (set_param does not clamp: a sibilance over 1 took the
        // root of a negative number, and the NaN stayed in the lattice).
        const at = struct {
            fn f(v: []const f64, id: param.ParamID) f32 {
                const sp = param.spec(id);
                const x = v[@intFromEnum(id)];
                const y = if (std.math.isFinite(x)) std.math.clamp(x, sp.min, sp.max) else sp.default;
                return @floatCast(y);
            }
        }.f;
        const formant = at(values, .fx_vocoder_formant);
        const sibilance = at(values, .fx_vocoder_sibilance);
        const flatten = at(values, .fx_vocoder_flatten);
        return .{
            .kind = if (at(values, .fx_vocoder_mode) >= 0.5) .clear else .classic,
            .classic = .{
                .bands = @intFromFloat(@round(at(values, .fx_vocoder_bands))),
                .formant = formant,
                .response_ms = at(values, .fx_vocoder_response),
                .sibilance = sibilance,
                .flatten = flatten,
            },
            .clear = .{ .formant = formant, .sibilance = sibilance, .flatten = flatten },
        };
    }

    fn run_source(self: *Self, src: Source, left: []f32, right: []f32, modulator: []const f32) void {
        switch (src) {
            .classic => self.classic.process(left, right, modulator),
            .clear => {
                self.clear.keys(self.note_starts, self.note_rises, self.note_held);
                self.clear.process(left, right, modulator);
            },
            .classic_old => self.classic_old.process(left, right, modulator),
        }
    }

    /// What comes in runs unheard (WARM_MIN_S, WARM_MAX_S).
    fn start_warm(self: *Self, response_ms: f32) void {
        const s: f32 = switch (self.kind) {
            .classic => std.math.clamp(classic_mod.settled_s(self.classic.count, @min(response_ms, WARM_RESPONSE_MS), self.rate), WARM_MIN_S, WARM_MAX_S),
            .clear => WARM_MAX_S,
        };
        self.warming = true;
        self.settled_for = 0;
        self.pair = .{};
        self.warm_left = @intFromFloat(s * self.rate);
        self.fade_left = self.fade_len;
    }

    /// Both kinds from rest with these settings, out of the signal.
    fn wake(self: *Self, kind: Kind, classic: classic_mod.Settings, clear: clear_mod.Settings) void {
        self.classic.configure(classic);
        self.clear.configure(clear);
        self.classic.reset();
        self.clear.reset();
        self.kind = kind;
        self.fading = null;
        self.put_mix(0.0);
        self.powers = .{};
        self.awake = true;
        self.start_warm(classic.response_ms);
    }

    /// The settings to both kinds. While the filter bank sounds it keeps its
    /// number of bands: with another one it starts from rest, 7 to 11 dB of a
    /// hole for each step of the knob during a fade. The number asked for
    /// comes in with a fade of its own once this one is over.
    fn configure(self: *Self, classic: classic_mod.Settings, clear: clear_mod.Settings) void {
        var held = classic;
        if (self.kind == .classic or self.fading == .classic) held.bands = self.classic.count;
        if (self.warming and self.kind == .classic) held.response_ms = @min(held.response_ms, WARM_RESPONSE_MS);
        self.classic.configure(held);
        self.clear.configure(clear);
    }

    fn source_of(kind: Kind) Source {
        return switch (kind) {
            .classic => .classic,
            .clear => .clear,
        };
    }

    /// The wet sound in `left` and `right` against the dry one, the mix
    /// gliding to `heard`: at 0 the dry sound and at 1 the wet one to the
    /// bit, and between them never quieter than the quieter of the two nor
    /// louder than the louder one, whatever they have in common.
    fn mix(self: *Self, left: []f32, right: []f32, heard: f32, on_its_way: bool) void {
        const n = left.len;
        const nf: f32 = @floatFromInt(n);
        const before = self.powers.hear(self.dry_l[0..n], self.dry_r[0..n], left, right, (if (on_its_way) POWER_FAST_S else POWER_SLOW_S) * self.rate);
        // There: the wet sound as it is, or the dry one.
        if (self.mix_line.is_at(heard)) {
            if (heard == 1.0) return;
            if (heard == 0.0) {
                @memcpy(left, self.dry_l[0..n]);
                @memcpy(right, self.dry_r[0..n]);
                return;
            }
        }
        var mixes: [clear_mod.BLOCK]f32 = undefined;
        for (mixes[0..n]) |*m| {
            if (self.mix_countdown == 0) {
                self.mix_line.aim(heard, self.mix_alpha);
                self.mix_countdown = MIX_CONTROL_PERIOD;
            }
            self.mix_countdown -= 1;
            m.* = @floatCast(self.mix_line.advance());
        }
        for (left, right, self.dry_l[0..n], self.dry_r[0..n], mixes[0..n], 1..) |*l, *r, dl, dr, m, i| {
            const g = before.towards(self.powers.now, @as(f32, @floatFromInt(i)) / nf).mix_gain(m);
            l.* = g * ((1.0 - m) * dl + m * l.*);
            r.* = g * ((1.0 - m) * dr + m * r.*);
        }
    }

    /// One stretch of the layer's sound through the vocoder; returns the mix
    /// (0: out of the signal). `modulator` is null without an input.
    pub fn run(self: *Self, values: []const f64, left: []f32, right: []f32, modulator: ?[]const f32) f32 {
        const raw = values[@intFromEnum(param.ParamID.fx_vocoder_mix)];
        const target: f32 = if (std.math.isFinite(raw) and raw > 0.0005) @floatCast(@min(raw, 1.0)) else 0.0;
        if (target == 0.0 and !self.awake) return 0.0;
        // As the modulator's input does: one sample that is no number would
        // silence the vocoder until its mix goes to zero.
        audio_in.only_sound(left);
        audio_in.only_sound(right);
        const s = settings_of(values);
        const bands = std.math.clamp(s.classic.bands, classic_mod.MIN_BANDS, classic_mod.MAX_BANDS);
        if (!self.awake) {
            self.wake(s.kind, s.classic, s.clear);
            self.waking = !self.quiet_before;
            self.warming = self.waking;
            // From silence it is there with the first sample: gliding in, it
            // let the attack of the first note through dry.
            if (!self.waking) self.put_mix(target);
        } else if (self.waking and (s.kind != self.kind or (s.kind == .classic and bands != self.classic.count))) {
            // Nothing of it is heard yet: afresh with what is asked for now.
            self.wake(s.kind, s.classic, s.clear);
        } else if (s.kind != self.kind) {
            if (self.fading) |old| {
                if (old == source_of(s.kind)) {
                    if (self.warming) {
                        // Still warming: what went out never left.
                        self.fading = null;
                        self.warming = false;
                        self.fade_left = 0;
                    } else {
                        // Back to the kind that was fading out: the fade
                        // turns where it is (the weight at t is the other's
                        // at 1 - t).
                        self.fading = source_of(self.kind);
                        self.fade_left = self.fade_len - self.fade_left;
                        std.mem.swap(f32, &self.pair.now.dry, &self.pair.now.wet);
                    }
                    self.kind = s.kind;
                }
            } else {
                // The incoming kind starts from rest (its state was of the
                // last time it ran), the bank with the bands asked for.
                switch (s.kind) {
                    .classic => {
                        self.classic.configure(s.classic);
                        self.classic.reset();
                    },
                    .clear => self.clear.reset(),
                }
                self.fading = source_of(self.kind);
                self.kind = s.kind;
                self.start_warm(s.classic.response_ms);
            }
            self.configure(s.classic, s.clear);
        } else if (self.kind == .classic and self.fading == null and self.classic.count != bands) {
            // Another number of bands: the new bank from rest, the old one
            // fading out (a new bank alone fell silent for 10 to 20 ms).
            self.classic_old = self.classic;
            self.classic.configure(s.classic);
            self.clear.configure(s.clear);
            self.fading = .classic_old;
            self.start_warm(s.classic.response_ms);
        } else {
            self.configure(s.classic, s.clear);
        }
        const n = left.len;
        // Silence in front of it: no dry sound to hold.
        if (self.waking and is_silent(left) and is_silent(right)) {
            self.waking = false;
            self.warming = false;
        }
        // Silence in place of a missing input: the wet sound is silent then.
        var silence: [clear_mod.BLOCK]f32 = .{0.0} ** clear_mod.BLOCK;
        const m = if (modulator) |input| input[0..n] else silence[0..n];
        @memcpy(self.dry_l[0..n], left);
        @memcpy(self.dry_r[0..n], right);
        if (self.fading) |old| {
            @memcpy(self.old_l[0..n], left);
            @memcpy(self.old_r[0..n], right);
            self.run_source(old, self.old_l[0..n], self.old_r[0..n], m);
        }
        const there = self.settled_for >= self.clear_arrives;
        if (self.clear.agc_settled) self.settled_for +|= n;
        self.run_source(source_of(self.kind), left, right, m);
        if (self.warming) {
            const ready = switch (self.kind) {
                .clear => there and self.clear.fade_len == 0.0,
                .classic => false,
            };
            if (ready or self.warm_left <= n) {
                // What it was while it woke says nothing about the mix.
                if (self.waking) self.powers = .{};
                self.warming = false;
                self.waking = false;
                self.fade_left = self.fade_len;
            } else self.warm_left -= @intCast(n);
        }
        // Unheard while it wakes under a sound.
        const heard: f32 = if (self.waking) 0.0 else target;
        // The fade: equal-power weights, and a gain that holds the power
        // whatever the two have in common. The two kinds (and two banks)
        // pass the carrier's partials partly in phase: weights summing to 1
        // lost 2 dB midway, equal-power weights alone gave 2.8 dB more. The
        // powers glide over the block and the gain follows from them at
        // every sample: a gain that glided itself, from a block they cancel
        // in (1.54), met the loud one after it, 3.7 dB over for a block and
        // 1.4 over 23 ms. The block alone says enough: the powers followed
        // over 10 ms gave the same within 0.3 dB, blocks of 16 to 128
        // samples and carriers from 27.5 to 220 Hz.
        if (self.fading != null) {
            const nf: f32 = @floatFromInt(@max(n, 1));
            const before = self.pair.hear(self.old_l[0..n], self.old_r[0..n], left, right, 0.0);
            for (left, right, self.old_l[0..n], self.old_r[0..n], 1..) |*l, *r, ol, or_, i| {
                const w = fade_weights(self.fade_left, self.fade_len);
                const g = before.towards(self.pair.now, @as(f32, @floatFromInt(i)) / nf).fade_gain(w[0], w[1]);
                l.* = g * (w[0] * l.* + w[1] * ol);
                r.* = g * (w[0] * r.* + w[1] * or_);
                if (!self.warming) self.fade_left -|= 1;
            }
        }
        self.mix(left, right, heard, self.waking or self.fading != null);
        if (self.fading != null and !self.warming and self.fade_left == 0) self.fading = null;
        // At rest only once the mix has glided down.
        if (target == 0.0 and self.mix_line.now < 1e-4) {
            self.put_mix(0.0);
            self.awake = false;
            self.waking = false;
            self.warming = false;
            self.fading = null;
        }
        return @max(target, @as(f32, @floatCast(self.mix_line.now)));
    }
};

// ── Tests ─────────────────────────────────────────────────────────────

test "vocoder mix: the gain is what the two powers ask for, and has no corner on the way there" {
    // Two sounds of one level, halfway, from the same sound (a share of 1) to
    // opposite ones (0): the share is what is left of the power.
    var before: f64 = 0.0;
    var slope: f64 = 0.0;
    var bend: f64 = 0.0;
    const STEPS = 2000;
    for (0..STEPS + 1) |k| {
        const share = 1.0 - @as(f32, @floatFromInt(k)) / STEPS;
        const p: Powers = .{ .dry = 0.1, .wet = 0.1, .cross = 0.1 * (2.0 * share - 1.0) };
        const g: f64 = p.mix_gain(0.5);
        try std.testing.expect(g >= 1.0 - 1e-6 and g <= 2.4);
        if (share >= LEAST_SHARE) try std.testing.expectApproxEqAbs(@as(f64, 0.0), 20.0 * std.math.log10(g * @sqrt(@as(f64, share))), 1e-4);
        if (k > 1) bend = @max(bend, @abs((g - before) - slope));
        slope = g - before;
        before = g;
    }
    try std.testing.expectApproxEqAbs(@as(f64, 2.0), before, 1e-4);
    // Stopped hard at 2 the slope breaks off by 4 per share there, in one
    // step of 1 / 2000; here it turns over many.
    try std.testing.expect(bend < 0.25 * 4.0 / @as(f64, STEPS));
    // The ends: the sound as it is.
    const p: Powers = .{ .dry = 0.07, .wet = 0.31, .cross = -0.1 };
    try std.testing.expectEqual(@as(f32, 1.0), p.mix_gain(0.0));
    try std.testing.expectEqual(@as(f32, 1.0), p.mix_gain(1.0));
}

test "vocoder mix: the dry sound at 0 and the wet one at 1 to the bit, and in between their power on a straight line, whatever they have in common (WP-451)" {
    const fx = try std.testing.allocator.create(VocoderFx);
    defer std.testing.allocator.destroy(fx);
    var prng = std.Random.DefaultPrng.init(0x451);
    const random = prng.random();
    for ([_]f32{ 1.0, 0.7, 0.0, -0.4 }) |common| {
        for ([_]f32{ 0.0, 0.25, 0.5, 0.75, 1.0 }) |m| {
            fx.* = .{};
            fx.init(44100.0, try dispersion.for_rate(44100.0));
            fx.put_mix(m);
            var power = [_]f64{0.0} ** 3;
            for (0..400) |_| {
                var l: [clear_mod.BLOCK]f32 = undefined;
                var r: [clear_mod.BLOCK]f32 = undefined;
                for (&l, &r, &fx.dry_l, &fx.dry_r) |*wl, *wr, *dl, *dr| {
                    dl.* = 0.2 * random.floatNorm(f32);
                    dr.* = 0.2 * random.floatNorm(f32);
                    wl.* = 0.5 * (common * dl.* + @sqrt(1.0 - common * common) * 0.2 * random.floatNorm(f32));
                    wr.* = 0.5 * (common * dr.* + @sqrt(1.0 - common * common) * 0.2 * random.floatNorm(f32));
                }
                const wet = [2][clear_mod.BLOCK]f32{ l, r };
                fx.mix(&l, &r, m, false);
                if (m == 0.0) {
                    try std.testing.expectEqualSlices(f32, &fx.dry_l, &l);
                    try std.testing.expectEqualSlices(f32, &fx.dry_r, &r);
                }
                if (m == 1.0) {
                    try std.testing.expectEqualSlices(f32, &wet[0], &l);
                    try std.testing.expectEqualSlices(f32, &wet[1], &r);
                }
                for (l, r, fx.dry_l, fx.dry_r, wet[0], wet[1]) |a, b, da, db, wa, wb| {
                    power[0] += @as(f64, a) * a + @as(f64, b) * b;
                    power[1] += @as(f64, da) * da + @as(f64, db) * db;
                    power[2] += @as(f64, wa) * wa + @as(f64, wb) * wb;
                }
            }
            const want = (1.0 - @as(f64, m)) * power[1] + @as(f64, m) * power[2];
            try std.testing.expect(power[2] > 1.0);
            try std.testing.expectApproxEqAbs(@as(f64, 0.0), 10.0 * @log10(power[0] / want), 0.1);
        }
    }
}
