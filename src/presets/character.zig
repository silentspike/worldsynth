//! What a preset sounds like, in five numbers (#201): brightness, warmth,
//! movement, richness and attack, each 0 to 1, measured on one held note
//! (render.Phrase.held, the same for every category, so they compare). The browser draws them as the
//! radar, the semantic search (#316) compares them, and the tool proposes
//! tags from them.
//!
//! Each axis is one measurement with fixed anchors, so a number means the
//! same for every preset of every build:
//!
//!   brightness  spectral centroid of the held sound, on a log scale from
//!               150 Hz (0) to 6 kHz (1)
//!   warmth      energy below 500 Hz (and half of 500 Hz to 2 kHz) against
//!               2 to 10 kHz: 0 dB difference is 0, 50 dB is 1 (at 30 dB
//!               every dark bass of the first measurements stood at 1)
//!   movement    how much the sound strays from its trend after the attack:
//!               the spread of the centroid around its line (half an octave
//!               is 1) or of the level (6 dB is 1), whichever is larger; a
//!               decay or a filter closing steadily is not movement
//!   richness    spectral entropy of the held sound between 30 Hz and
//!               16 kHz, normalised (one partial near 0, white noise 1)
//!   attack      time from the onset to 3 dB below the loudest moment, on a
//!               log scale from 5 ms (1, sharp) to 2 s (0, slow)
//!
//! Also kept: the centroid in Hz, the attack in ms, the spectral flatness
//! (geometric over arithmetic mean of the power: tonal near 0, noise near 1),
//! from which the tag `noisy` is proposed, and the rolloff: the frequency
//! below which ROLLOFF_SHARE of the power lies. Centroid, flatness and rolloff
//! are those of the same spectrum, 20 Hz to 16 kHz.
//!
//! Two more measurements for the bank gate (#202), not axes of the stored
//! character (the radar and the search keep their five):
//!
//!   width       how much of the sound is not one source: the smaller over
//!               the larger eigenvalue of the covariance of left and right
//!               over the held sound. One source anywhere in the panorama
//!               (mono, panned, or one side inverted) is 0, left and right
//!               independent at equal level 1, a correlation r between
//!               equal channels (1 - r) / (1 + r). `correlation` is kept
//!               beside it: -1 tells an inverted side from a wide sound.
//!   mod_rate    the rate of the periodic part of the movement, on the curve
//!               of the level (40 ms Hann windows every 10 ms) and of the
//!               centroid (the frames): the rate whose sine, fitted together
//!               with a parabola by least squares, explains most of what the
//!               curve does beside the parabola, searched from two cycles in
//!               the held sound (at least 0.25 Hz) to 20 Hz. It counts when
//!               that sine explains at least MOD_SHARE of it and the curve
//!               strays from its parabola at least a tenth of the movement scale
//!               (0.6 dB or 0.05 octave); of level and centroid the one that
//!               strays more. On a log scale from 0.25 Hz (0) to 20 Hz (1);
//!               0 with `mod_rate_hz` 0 when nothing moves periodically
//!               (a decay, a sweep once, noise).
//!   movement_hold  the movement again, in the same arithmetic, but only
//!               where the sound is held: from the same start (50 ms after
//!               the level first comes within 3 dB of its loudest) until
//!               it last lies within 12 dB of the loudest before the key is
//!               let go. A sound that still stands when the key is let go is
//!               measured from there, however loud it was struck and however
//!               slowly it rose (`standing`). What comes back has not ended: a beating, a
//!               tremolo and a gate stay inside, their silences as 30 dB
//!               down; a decay does not, which over the whole note counts
//!               as movement. Null where the sound is held for less than
//!               half a second.
//!   decay       how fast the sound falls while its key is down, in dB a
//!               second (`decay_db_s`): the slope of a resistant line through
//!               its level from where it first comes within 12 dB of its loudest
//!               until it last lies within them. What is struck or plucked
//!               falls, what is bowed or blown does not; how a player ends
//!               a note lies outside that part, and what rises is 0. On a
//!               log scale, because decay times are heard as ratios: 0 at
//!               0 dB a second, 1 at 240 (12 dB in 50 ms).
//!   fundamental whether a bass carries its fundamental: the power up to two
//!               and a half times the pitch (the fundamental, its octave and
//!               what a sub-oscillator adds below them) against all of it
//!               from 20 Hz on (`fundamental_db`); 1 where nothing else sounds, 0
//!               from 30 dB under the whole on. Only for a note whose pitch is
//!               known (`fundamentalDb`), because a range of it counts for a
//!               bass in its own register alone.
//! The spectrum is the power of both
//! channels from the frames within 20 dB of the loudest (a decay into
//! silence or a reverb tail is not what a sound is). Not for the
//! audio thread: it allocates (offline analysis).

const std = @import("std");
const measuring = @import("../dsp/utilities/spectrum.zig");
const taxonomy = @import("taxonomy.zig");
const format = @import("format.zig");

/// The axes in the order of `Meta.character` (format.zig).
pub const AXES = format.CHARACTER_AXES;

pub const ModSource = enum { none, level, centroid };

pub const Character = struct {
    brightness: f64,
    warmth: f64,
    movement: f64,
    richness: f64,
    attack: f64,
    centroid_hz: f64,
    attack_ms: f64,
    flatness: f64,
    rolloff_hz: f64 = 0,
    width: f64 = 0,
    correlation: f64 = 1,
    /// The same below LOW_HZ alone; null where hardly anything sounds there.
    correlation_low: ?f64 = null,
    mod_rate: f64 = 0,
    mod_rate_hz: f64 = 0,
    mod_source: ModSource = .none,
    /// The movement where the sound is held; null where that is under half a second.
    movement_hold: ?f64 = null,
    hold_s: f64 = 0,
    decay: f64 = 0,
    decay_db_s: f64 = 0,
    /// Only of a note whose pitch is known, see `fundamentalDb`.
    fundamental_db: ?f64 = null,

    pub fn fundamental(self: *const Character) ?f64 {
        return clamp01(1 + (self.fundamental_db orelse return null) / LOW_FLOOR_DB);
    }

    /// What a file keeps of it (format.Meta).
    pub fn analysis(self: *const Character) format.Analysis {
        return .{
            .axes = self.axes(),
            .width = self.width,
            .mod_rate_hz = self.mod_rate_hz,
            .centroid_hz = self.centroid_hz,
            .flatness = self.flatness,
            .rolloff_hz = self.rolloff_hz,
        };
    }

    pub fn axes(self: *const Character) [AXES.len]f64 {
        return .{ self.brightness, self.warmth, self.movement, self.richness, self.attack };
    }
};

pub const Error = error{ Silent, OutOfMemory };

/// What of the power lies below the rolloff.
const ROLLOFF_SHARE = 0.85;

const FRAME = 2048;
const HOP = 1024;
/// The level is followed in 2 ms windows (the attack's resolution).
const ENV_MS = 2.0;
/// The modulation rate is searched up to this rate, and from two cycles in
/// the held sound but not below MOD_LO_HZ; the axis spans MOD_LO_HZ to MOD_HI_HZ.
const MOD_LO_HZ = 0.25;
const MOD_HI_HZ = 20.0;
/// The share of a curve's movement (beside its parabola) the best sine must
/// explain: a pure sine explains 1, a curve of noise a few hundredths.
const MOD_SHARE = 0.4;
/// The spread (in the units of the movement scale) a curve needs before its
/// rate counts: a tenth of 6 dB or of half an octave.
const MOD_MIN_SPREAD = 0.1;

/// The held part of a sound ends where it last lies within HOLD_DROP_DB of
/// its loudest; it counts from HOLD_MIN_S on. What is quieter than
/// HOLD_FLOOR_DB under its loudest (the silence of a gate) counts as that.
const HOLD_DROP_DB = 12.0;
const HOLD_FLOOR_DB = 30.0;
const HOLD_MIN_S = 0.5;

/// A level is reached where it first comes within this of the loudest; the
/// attack is over SETTLE_WINDOWS (50 ms) later.
const REACHED_DB = 3.0;
const SETTLE_WINDOWS = 25;

/// The fastest decay told apart: HOLD_DROP_DB within SETTLE_WINDOWS.
const DECAY_MAX_DB_S = HOLD_DROP_DB / (@as(comptime_float, SETTLE_WINDOWS) * ENV_MS / 1000.0);

/// A bass that is gone in mono hides in the correlation of the whole sound:
/// below LOW_HZ left and right are compared again, where the sound has more
/// than LOW_FLOOR_DB under its whole power there.
const LOW_HZ = 150.0;
const LOW_FLOOR_DB = 30.0;

/// Frames that tell the partials of a C1 apart (a bin of 5 to 6 Hz; those of
/// FRAME have 21), and how far the fundamental and its octave reach.
const LONG_FRAME = 8192;
const FUNDAMENTAL_TO = 2.5;

/// The sound begins where it first comes within this of its loudest.
const ONSET_DB = 40.0;

/// A part of the note while its key is down, in windows of the level.
const Part = struct {
    from: usize,
    to: usize,

    fn len(self: Part) usize {
        return self.to - self.from;
    }
};

/// As many windows as a sound has to be held for.
const HOLD_MIN_WINDOWS: usize = @intFromFloat(HOLD_MIN_S * 1000.0 / ENV_MS);

/// One past the last window from `from` on that lies within HOLD_DROP_DB of `level`.
fn lastWithin(smooth: []const f64, from: usize, level: f64) usize {
    var to = smooth.len;
    while (to > from and smooth[to - 1] < level - HOLD_DROP_DB) to -= 1;
    return to;
}

/// The held part of the level `smooth`, which ends where the key is let go.
fn heldPart(smooth: []const f64, reached: usize, peak: f64) Part {
    const from = @min(smooth.len, reached + SETTLE_WINDOWS);
    const held = Part{ .from = from, .to = lastWithin(smooth, from, peak) };
    if (held.to == smooth.len and held.len() >= HOLD_MIN_WINDOWS) return held;
    const other = standing(smooth, peak) orelse return held;
    return if (other.len() > held.len()) other else held;
}

/// The held part of a sound measured from its end: one struck so loud that
/// what it holds lies more than HOLD_DROP_DB under it, or one that rises
/// until the key is let go. It stands over its longest end, of twice
/// HOLD_MIN_S at least, whose second half comes within REACHED_DB of the
/// loudest of its first: half against half and not a fixed time, because a
/// slow tremolo has its crest in both only where each is about as long as
/// its period. What falls by more than 6 dB a second does not stand. It is
/// held from where it has come within HOLD_DROP_DB of its level until it
/// last lies within it.
fn standing(smooth: []const f64, peak: f64) ?Part {
    const n = smooth.len;
    var start: usize = 0;
    while (start + 2 * HOLD_MIN_WINDOWS <= n) : (start += 1) {
        const middle = start + (n - start) / 2;
        const level = std.mem.max(f64, smooth[middle..]);
        if (level < std.mem.max(f64, smooth[start..middle]) - REACHED_DB) continue;
        if (level < peak - HOLD_FLOOR_DB) return null;
        var from = start;
        while (smooth[from] < level - HOLD_DROP_DB) from += 1;
        from = @min(n, from + SETTLE_WINDOWS);
        return .{ .from = from, .to = lastWithin(smooth, from, level) };
    }
    return null;
}

/// How fast the level `smooth`, which ends where the key is let go, falls in dB
/// a second where it lies within HOLD_DROP_DB of its loudest. Tukey's resistant
/// line: the median of its first third against that of its last, so that the end
/// a player gives a note does not count as decay (a least-squares line through
/// 1.5 s falls by 1 dB a second from that alone).
fn decayOf(allocator: std.mem.Allocator, smooth: []const f64, peak: f64, window_s: f64) !f64 {
    var from: usize = 0;
    while (from < smooth.len and smooth[from] < peak - HOLD_DROP_DB) from += 1;
    const to = lastWithin(smooth, from, peak);
    // Too short for a line: gone at once, or still rising when the key is let go.
    if (to - from < SETTLE_WINDOWS) return if (to == smooth.len) 0 else DECAY_MAX_DB_S;
    const third = (to - from) / 3;
    const levels = try allocator.alloc(f64, third);
    defer allocator.free(levels);
    var medians: [2]f64 = undefined;
    for (&medians, [_]usize{ from, to - third }) |*m, at| {
        @memcpy(levels, smooth[at..][0..third]);
        std.mem.sort(f64, levels, {}, std.sort.asc(f64));
        m.* = 0.5 * (levels[(third - 1) / 2] + levels[third / 2]);
    }
    const apart_s = @as(f64, @floatFromInt(to - from - third)) * window_s;
    return std.math.clamp((medians[0] - medians[1]) / apart_s, 0, DECAY_MAX_DB_S);
}

/// Movement: how far the centroid and the level stray from their trend (a
/// decay or a filter closing steadily is not movement; a wobble is).
fn movementOf(centroids: []const f64, levels: []const f64) f64 {
    if (centroids.len < 3) return 0;
    return @max(detrendedSpread(centroids) / 0.5, detrendedSpread(levels) / 6.0);
}

/// The spectrum of one frame of both channels, in buffers of the caller.
const Spectrum = struct {
    re: []f64,
    im: []f64,
    /// The power of each bin from lo_bin to hi_bin (one past it).
    power: []f64,
    bin_hz: f64,
    lo_bin: usize,
    hi_bin: usize,

    /// The level (dB) of a frame and its centroid in octaves.
    const Frame = struct { level: f64, centroid: f64 };

    fn of(rate: u32, re: []f64, im: []f64, power: []f64) Spectrum {
        const bin_hz = @as(f64, @floatFromInt(rate)) / FRAME;
        return .{
            .re = re,
            .im = im,
            .power = power,
            .bin_hz = bin_hz,
            // From the first bin above 20 Hz: the fundamental of C1 (32.7 Hz) is in.
            .lo_bin = @max(1, @as(usize, @intFromFloat(@ceil(20.0 / bin_hz)))),
            .hi_bin = @min(FRAME / 2, @as(usize, @intFromFloat(format.SPECTRUM_MAX_HZ / bin_hz))),
        };
    }

    /// The frame from sample `at` on, its spectrum in `power`; null when it is silent.
    fn frame(self: *const Spectrum, left: []const f32, right: []const f32, at: usize) ?Frame {
        @memset(self.power, 0);
        for ([_][]const f32{ left, right }) |channel| {
            for (0..FRAME) |i| {
                self.re[i] = channel[at + i] * hann(i);
                self.im[i] = 0;
            }
            measuring.transform(self.re, self.im);
            for (self.lo_bin..self.hi_bin) |b| self.power[b] += 0.5 * (self.re[b] * self.re[b] + self.im[b] * self.im[b]);
        }
        var sum: f64 = 0;
        var weighted: f64 = 0;
        for (self.lo_bin..self.hi_bin) |b| {
            sum += self.power[b];
            weighted += self.power[b] * @as(f64, @floatFromInt(b)) * self.bin_hz;
        }
        if (!(sum > 0)) return null;
        return .{ .level = db(sum), .centroid = std.math.log2(@max(weighted / sum, 1.0)) };
    }

    /// What left and right have in common below LOW_HZ, in the units of `power`.
    const Low = struct { ll: f64 = 0, rr: f64 = 0, lr: f64 = 0 };

    /// The covariance of both channels below LOW_HZ in the frame from `at` on, added to `to`.
    fn low(self: *const Spectrum, left: []const f32, right: []const f32, at: usize, to: *Low) void {
        // Both in one transform: left is its even part, right its odd one.
        for (0..FRAME) |i| {
            self.re[i] = left[at + i] * hann(i);
            self.im[i] = right[at + i] * hann(i);
        }
        measuring.transform(self.re, self.im);
        const end = @min(self.hi_bin, @as(usize, @intFromFloat(LOW_HZ / self.bin_hz)) + 1);
        for (self.lo_bin..end) |b| {
            const m = FRAME - b;
            const l_re = 0.5 * (self.re[b] + self.re[m]);
            const l_im = 0.5 * (self.im[b] - self.im[m]);
            const r_re = 0.5 * (self.im[b] + self.im[m]);
            const r_im = 0.5 * (self.re[m] - self.re[b]);
            to.ll += l_re * l_re + l_im * l_im;
            to.rr += r_re * r_re + r_im * r_im;
            to.lr += l_re * r_re + l_im * r_im;
        }
    }
};

/// The movement from sample `from` to `to`. A silence in between is
/// movement: its frames count as HOLD_FLOOR_DB under the loudest.
fn movementHeld(allocator: std.mem.Allocator, spectrum: *const Spectrum, left: []const f32, right: []const f32, from: usize, to: usize) !f64 {
    const levels = try allocator.alloc(f64, (to - from - FRAME) / HOP + 1);
    defer allocator.free(levels);
    const centroids = try allocator.alloc(f64, levels.len);
    defer allocator.free(centroids);
    var loudest: f64 = -300;
    for (levels, centroids, 0..) |*level, *centroid, k| {
        const frame = spectrum.frame(left, right, from + k * HOP) orelse Spectrum.Frame{ .level = -300, .centroid = 0 };
        level.* = frame.level;
        centroid.* = frame.centroid;
        loudest = @max(loudest, frame.level);
    }
    var heard: usize = 0;
    for (levels, centroids) |*level, centroid| {
        if (level.* < loudest - HOLD_FLOOR_DB) {
            level.* = loudest - HOLD_FLOOR_DB;
            continue;
        }
        centroids[heard] = centroid;
        heard += 1;
    }
    return clamp01(movementOf(centroids[0..heard], levels));
}

/// How much of the power of a note of `hz` is its fundamental and octave, in
/// dB, over the frames within 20 dB of the loudest before the key is let go.
/// Null for a sound shorter than one frame, or without any power.
pub fn fundamentalDb(allocator: std.mem.Allocator, left: []const f32, right: []const f32, rate: u32, release_frame: usize, hz: f64) !?f64 {
    const n = @min(release_frame, left.len);
    if (n < LONG_FRAME) return null;
    const re = try allocator.alloc(f64, LONG_FRAME);
    defer allocator.free(re);
    const im = try allocator.alloc(f64, LONG_FRAME);
    defer allocator.free(im);
    const hop = LONG_FRAME / 2;
    const frames = try allocator.alloc(struct { low: f64, all: f64 }, (n - LONG_FRAME) / hop + 1);
    defer allocator.free(frames);
    const bin_hz = @as(f64, @floatFromInt(rate)) / LONG_FRAME;
    const from: usize = @intFromFloat(@ceil(20.0 / bin_hz));
    const cut: usize = @intFromFloat(FUNDAMENTAL_TO * hz / bin_hz);
    var loudest: f64 = 0;
    for (frames, 0..) |*f, k| {
        for (re, im, 0..) |*a, *b, i| {
            const w = 0.5 - 0.5 * @cos(2 * std.math.pi * @as(f64, @floatFromInt(i)) / LONG_FRAME);
            a.* = w * left[k * hop + i];
            b.* = w * right[k * hop + i];
        }
        // Both channels in one transform: a bin and its mirror hold the power of both.
        measuring.transform(re, im);
        f.* = .{ .low = 0, .all = 0 };
        for (from..LONG_FRAME / 2) |b| {
            const m = LONG_FRAME - b;
            const p = re[b] * re[b] + im[b] * im[b] + re[m] * re[m] + im[m] * im[m];
            f.all += p;
            if (b <= cut) f.low += p;
        }
        loudest = @max(loudest, f.all);
    }
    if (loudest < 1e-12) return null;
    var low: f64 = 0;
    var all: f64 = 0;
    for (frames) |f| if (f.all >= 0.01 * loudest) {
        low += f.low;
        all += f.all;
    };
    return 10 * std.math.log10(@max(low / all, 1e-12));
}

fn clamp01(x: f64) f64 {
    if (!std.math.isFinite(x)) return 0;
    return std.math.clamp(x, 0.0, 1.0);
}

fn db(power: f64) f64 {
    return 10.0 * std.math.log10(@max(power, 1e-30));
}

/// The character of a take. `release_frame` is where the last note was let
/// go (the held sound is measured before it, or its decay when it falls
/// silent earlier); the take's length when unknown.
pub fn measure(allocator: std.mem.Allocator, left: []const f32, right: []const f32, rate: u32, release_frame: usize) Error!Character {
    const n = left.len;

    // The level of both channels (their power, so a wide sound is not
    // measured thinner than it is) in 2 ms windows: onset, loudest, attack.
    const win: usize = @max(1, @as(usize, @intFromFloat(@as(f64, @floatFromInt(rate)) * ENV_MS / 1000.0)));
    const windows = n / win;
    if (windows < 8) return error.Silent;
    const env = try allocator.alloc(f64, windows);
    defer allocator.free(env);
    const smooth = try allocator.alloc(f64, windows);
    defer allocator.free(smooth);
    for (env, 0..) |*e, w| {
        var p: f64 = 0;
        for (left[w * win ..][0..win], right[w * win ..][0..win]) |l, r| p += 0.5 * (@as(f64, l) * l + @as(f64, r) * r);
        e.* = db(p / @as(f64, @floatFromInt(win)));
    }
    // The loudest while the key is down: a release or an echo that grows
    // louder than the note moves neither its attack nor its held part. A
    // sound that only begins when the key is let go has its own loudest.
    const loudest_of_all = std.mem.max(f64, env);
    if (loudest_of_all < -90) return error.Silent;
    const key_down = env[0..@min(windows, release_frame / win)];
    var peak = if (key_down.len > 0) std.mem.max(f64, key_down) else loudest_of_all;
    if (peak < loudest_of_all - ONSET_DB) peak = loudest_of_all;
    var onset: usize = 0;
    while (onset < windows and env[onset] < peak - ONSET_DB) onset += 1;
    // A 2 ms window holds a quarter period of 130 Hz: the level of a window
    // is the largest of the five around it (centred, so the attack's end
    // is not moved earlier).
    for (smooth, 0..) |*sm, w| {
        var top: f64 = env[w];
        for (env[w -| 2..@min(windows, w + 3)]) |e| top = @max(top, e);
        sm.* = top;
    }
    var reached = onset;
    while (reached < windows and smooth[reached] < peak - REACHED_DB) reached += 1;
    // In steps of the windows; a tone at full level within its first window: 1 ms.
    const attack_ms = @max(1.0, @as(f64, @floatFromInt(reached - onset)) * ENV_MS);

    // The frames after the attack (50 ms on) up to the release, or to the
    // end where the note is too short for three of them.
    const release = @min(release_frame, n);
    const from = @min(n, (reached + SETTLE_WINDOWS) * win);
    var to = release;
    if (to < from + FRAME + 2 * HOP) to = n;
    if (to < from + FRAME) return error.Silent;
    const count = (to - from - FRAME) / HOP + 1;

    // First the level of each frame (Hann-weighted power), to keep only
    // the sound: the spectrum from frames within 20 dB of the loudest, the
    // movement from those within 30 dB (a decay into silence or a reverb
    // tail is not what a sound is).
    const frame_db = try allocator.alloc(f64, count);
    defer allocator.free(frame_db);
    var loudest: f64 = -300;
    for (frame_db, 0..) |*fd, k| {
        const at = from + k * HOP;
        var p: f64 = 0;
        for (0..FRAME) |i| {
            const w = hann(i);
            p += w * w * 0.5 * (@as(f64, left[at + i]) * left[at + i] + @as(f64, right[at + i]) * right[at + i]);
        }
        fd.* = db(p);
        loudest = @max(loudest, fd.*);
    }

    // Held to the end of the take: to its last sample, not its last whole window.
    const before_release = smooth[0..@min(windows, release / win)];
    const held = heldPart(before_release, reached, peak);
    const decay_db_s = try decayOf(allocator, before_release, peak, @as(f64, @floatFromInt(win)) / @as(f64, @floatFromInt(rate)));
    const hold_from = held.from * win;
    const hold_to = if (held.to == before_release.len) release else held.to * win;
    const hold_s = @as(f64, @floatFromInt(hold_to -| hold_from)) / @as(f64, @floatFromInt(rate));

    const re = try allocator.alloc(f64, FRAME);
    defer allocator.free(re);
    const im = try allocator.alloc(f64, FRAME);
    defer allocator.free(im);
    const power = try allocator.alloc(f64, FRAME / 2 + 1);
    defer allocator.free(power);
    const mean = try allocator.alloc(f64, FRAME / 2 + 1);
    defer allocator.free(mean);
    @memset(mean, 0);
    var centroids: std.ArrayList(f64) = .empty;
    defer centroids.deinit(allocator);
    var levels: std.ArrayList(f64) = .empty;
    defer levels.deinit(allocator);

    const spectrum = Spectrum.of(rate, re, im, power);
    const bin_hz = spectrum.bin_hz;
    const lo_bin = spectrum.lo_bin;
    const hi_bin = spectrum.hi_bin;
    var spectral_frames: usize = 0;
    // The centroid of every frame in time order, for the modulation rate
    // (NaN where a frame is too quiet; filled from its neighbour below).
    const centroid_curve = try allocator.alloc(f64, count);
    defer allocator.free(centroid_curve);
    @memset(centroid_curve, std.math.nan(f64));
    // The covariance of left and right over the held sound (the width),
    // over the first hop of each frame so no sample counts twice.
    var cov_ll: f64 = 0;
    var cov_rr: f64 = 0;
    var cov_lr: f64 = 0;
    var below = Spectrum.Low{};
    for (frame_db, 0..) |fd, k| {
        if (fd < loudest - 30) continue;
        const at = from + k * HOP;
        const frame = spectrum.frame(left, right, at) orelse continue;
        try levels.append(allocator, frame.level);
        try centroids.append(allocator, frame.centroid);
        centroid_curve[k] = frame.centroid;
        if (fd >= loudest - 20) {
            for (lo_bin..hi_bin) |b| mean[b] += power[b];
            spectral_frames += 1;
            for (left[at..][0..HOP], right[at..][0..HOP]) |l, r| {
                cov_ll += @as(f64, l) * l;
                cov_rr += @as(f64, r) * r;
                cov_lr += @as(f64, l) * r;
            }
            spectrum.low(left, right, at, &below);
        }
    }
    if (spectral_frames == 0) return error.Silent;

    // Brightness, warmth, richness, flatness of the mean spectrum.
    var total: f64 = 0;
    var weighted: f64 = 0;
    var low: f64 = 0;
    var mid_band: f64 = 0;
    var high: f64 = 0;
    var log_sum: f64 = 0;
    const bins = hi_bin - lo_bin;
    for (lo_bin..hi_bin) |b| {
        const p = mean[b];
        const f = @as(f64, @floatFromInt(b)) * bin_hz;
        total += p;
        weighted += p * f;
        if (f < 500) low += p else if (f < 2000) mid_band += p else if (f < 10000) high += p;
        log_sum += @log(@max(p, 1e-30));
    }
    if (!(total > 0)) return error.Silent;
    const centroid = weighted / total;
    var entropy: f64 = 0;
    for (lo_bin..hi_bin) |b| {
        const q = mean[b] / total;
        if (q > 0) entropy -= q * @log(q);
    }
    const arith = total / @as(f64, @floatFromInt(bins));
    const flatness = @exp(log_sum / @as(f64, @floatFromInt(bins))) / arith;
    const rolloff = rolloffOf(mean, lo_bin, hi_bin, total) * bin_hz;

    const movement = movementOf(centroids.items, levels.items);
    const movement_hold = if (hold_s >= HOLD_MIN_S) try movementHeld(allocator, &spectrum, left, right, hold_from, hold_to) else null;

    // Width: the smaller over the larger eigenvalue of the covariance.
    var width: f64 = 0;
    var correlation: f64 = 1;
    {
        const half_trace = 0.5 * (cov_ll + cov_rr);
        const disc = @sqrt(0.25 * (cov_ll - cov_rr) * (cov_ll - cov_rr) + cov_lr * cov_lr);
        if (half_trace + disc > 0) width = @max(0.0, half_trace - disc) / (half_trace + disc);
        if (cov_ll > 0 and cov_rr > 0) correlation = cov_lr / @sqrt(cov_ll * cov_rr) else correlation = 0;
    }
    var correlation_low: ?f64 = null;
    if (db(0.5 * (below.ll + below.rr)) > db(total) - LOW_FLOOR_DB) {
        const both = @sqrt(below.ll * below.rr);
        correlation_low = if (both > 0) std.math.clamp(below.lr / both, -1.0, 1.0) else 0;
    }

    // The modulation rate: of the level curve and of the centroid curve.
    var mod = Periodic{};
    var mod_source: ModSource = .none;
    {
        // The level: 40 ms Hann windows every 10 ms over the held sound,
        // only as long as it stays within 30 dB of its loudest.
        const lw: usize = @max(16, @as(usize, @intFromFloat(@as(f64, @floatFromInt(rate)) * 0.040)));
        const lh: usize = @max(4, @as(usize, @intFromFloat(@as(f64, @floatFromInt(rate)) * 0.010)));
        const lcount = if (to - from >= lw) (to - from - lw) / lh + 1 else 0;
        const level_curve = try allocator.alloc(f64, lcount);
        defer allocator.free(level_curve);
        var level_top: f64 = -300;
        for (level_curve, 0..) |*lc, k| {
            const at = from + k * lh;
            var p: f64 = 0;
            for (0..lw) |i| {
                const w = 0.5 - 0.5 * @cos(2.0 * std.math.pi * @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(lw)));
                p += w * w * 0.5 * (@as(f64, left[at + i]) * left[at + i] + @as(f64, right[at + i]) * right[at + i]);
            }
            lc.* = db(p);
            level_top = @max(level_top, lc.*);
        }
        var level_len: usize = lcount;
        while (level_len > 0 and level_curve[level_len - 1] < level_top - 30) level_len -= 1;
        const frame_rate_level = @as(f64, @floatFromInt(rate)) / @as(f64, @floatFromInt(lh));
        const by_level = try periodic(allocator, level_curve[0..level_len], frame_rate_level, 6.0);

        // The centroid: the frames, a quiet one taking its neighbour's value.
        var first_valid: ?f64 = null;
        for (centroid_curve) |c| {
            if (!std.math.isNan(c)) {
                first_valid = c;
                break;
            }
        }
        var by_centroid = Periodic{};
        if (first_valid) |fv| {
            var last = fv;
            var centroid_len: usize = 0;
            for (centroid_curve, 0..) |*c, k| {
                if (std.math.isNan(c.*)) c.* = last else {
                    last = c.*;
                    centroid_len = k + 1;
                }
            }
            const frame_rate_centroid = @as(f64, @floatFromInt(rate)) / HOP;
            by_centroid = try periodic(allocator, centroid_curve[0..centroid_len], frame_rate_centroid, 0.5);
        }
        if (by_level.counts() and (!by_centroid.counts() or by_level.spread >= by_centroid.spread)) {
            mod = by_level;
            mod_source = .level;
        } else if (by_centroid.counts()) {
            mod = by_centroid;
            mod_source = .centroid;
        }
    }

    return .{
        .width = clamp01(width),
        .correlation = std.math.clamp(correlation, -1.0, 1.0),
        .correlation_low = correlation_low,
        .mod_rate = if (mod_source == .none) 0 else clamp01(std.math.log2(mod.hz / MOD_LO_HZ) / std.math.log2(MOD_HI_HZ / MOD_LO_HZ)),
        .mod_rate_hz = if (mod_source == .none) 0 else mod.hz,
        .mod_source = mod_source,
        .brightness = clamp01(std.math.log2(@max(centroid, 1.0) / 150.0) / std.math.log2(6000.0 / 150.0)),
        .warmth = clamp01((db(low + 0.5 * mid_band) - db(high)) / 50.0),
        .movement = clamp01(movement),
        .movement_hold = movement_hold,
        .hold_s = hold_s,
        .decay = std.math.log2(1 + decay_db_s) / std.math.log2(1 + DECAY_MAX_DB_S),
        .decay_db_s = decay_db_s,
        .richness = clamp01(entropy / @log(@as(f64, @floatFromInt(bins)))),
        .attack = clamp01(1.0 - std.math.log10(attack_ms / 5.0) / std.math.log10(2000.0 / 5.0)),
        .centroid_hz = centroid,
        .attack_ms = attack_ms,
        .flatness = clamp01(flatness),
        .rolloff_hz = rolloff,
    };
}

/// The bin below which ROLLOFF_SHARE of the power `total` lies. A bin's power
/// is spread evenly over it, from half a bin below its frequency to half a
/// bin above: noise that grows brighter moves the rolloff without steps.
fn rolloffOf(power: []const f64, lo_bin: usize, hi_bin: usize, total: f64) f64 {
    const wanted = ROLLOFF_SHARE * total;
    var sum: f64 = 0;
    for (power[lo_bin..hi_bin], lo_bin..) |p, b| {
        if (sum + p >= wanted and p > 0) return @as(f64, @floatFromInt(b)) - 0.5 + (wanted - sum) / p;
        sum += p;
    }
    return @floatFromInt(hi_bin - 1);
}

fn hann(i: usize) f64 {
    return 0.5 - 0.5 * @cos(2.0 * std.math.pi * @as(f64, @floatFromInt(i)) / FRAME);
}

/// The periodic part of a curve: the rate of its periodogram peak, the
/// share of the curve's variance at it, and how far the curve strays from
/// its quadratic trend in units of `scale` (6 dB or half an octave).
const Periodic = struct {
    hz: f64 = 0,
    share: f64 = 0,
    spread: f64 = 0,

    fn counts(self: Periodic) bool {
        return self.hz > 0 and self.share >= MOD_SHARE and self.spread >= MOD_MIN_SPREAD;
    }
};

fn periodic(allocator: std.mem.Allocator, ys: []const f64, frame_rate: f64, scale: f64) !Periodic {
    const n = ys.len;
    if (n < 8) return .{};
    const duration = @as(f64, @floatFromInt(n)) / frame_rate;
    const lo = @max(MOD_LO_HZ, 2.0 / duration);
    const hi = @min(MOD_HI_HZ, 0.45 * frame_rate);
    if (!(hi > lo)) return .{};
    // The residual from the least-squares parabola (a decay, a swell, a
    // filter closing on a curve are trends, not modulation).
    const r = try allocator.alloc(f64, n);
    defer allocator.free(r);
    quadraticResidual(ys, r);
    var rss: f64 = 0;
    for (r) |v| rss += v * v;
    if (!(rss > 1e-24)) return .{};
    // At each rate, parabola and sine fitted together by least squares:
    // the share is the part of the residual the sine explains (a pure sine
    // on any trend: 1), with no bias from a window or from the trend taken
    // away first. A step of a tenth of the resolution 1 / duration, the
    // peak refined by a parabola through its neighbours.
    const step = @max(0.002, 0.1 / duration);
    const steps: usize = @intFromFloat(@floor((hi - lo) / step) + 1);
    var best: f64 = -1;
    var best_k: usize = 0;
    var shares: [3]f64 = .{ 0, 0, 0 };
    var prev: f64 = 0;
    for (0..steps) |k| {
        const f = lo + @as(f64, @floatFromInt(k)) * step;
        const sh = explained(r, frame_rate, f) / rss;
        if (sh > best) {
            best = sh;
            best_k = k;
            shares = .{ prev, sh, -1 };
        } else if (k == best_k + 1) shares[2] = sh;
        prev = sh;
    }
    var hz = lo + @as(f64, @floatFromInt(best_k)) * step;
    if (best_k > 0 and shares[2] >= 0) {
        const den = shares[0] - 2 * shares[1] + shares[2];
        if (den < 0) hz += step * 0.5 * (shares[0] - shares[2]) / den;
    }
    return .{
        .hz = hz,
        .share = @max(best, explained(r, frame_rate, hz) / rss),
        .spread = @sqrt(rss / @as(f64, @floatFromInt(n))) / scale,
    };
}

/// How much of the residual `r` a sine of `f` Hz explains beside a
/// parabola: r'r minus the residual sum of squares of the joint fit of
/// [1, x, x^2, sin, cos] (x from -1 to 1 over the curve).
fn explained(r: []const f64, frame_rate: f64, f: f64) f64 {
    const n = r.len;
    const half = 0.5 * @as(f64, @floatFromInt(n - 1));
    var g = [_][6]f64{[_]f64{0} ** 6} ** 5; // the normal equations, r in column 5
    const w = 2.0 * std.math.pi * f / frame_rate;
    for (r, 0..) |y, i| {
        const x = (@as(f64, @floatFromInt(i)) - half) / half;
        const a = w * @as(f64, @floatFromInt(i));
        const b = [5]f64{ 1, x, x * x, @sin(a), @cos(a) };
        for (0..5) |row| {
            for (0..5) |col| g[row][col] += b[row] * b[col];
            g[row][5] += b[row] * y;
        }
    }
    // Gaussian elimination with partial pivoting; the fitted part is beta'B'r.
    const rhs = [5]f64{ g[0][5], g[1][5], g[2][5], g[3][5], g[4][5] };
    for (0..5) |col| {
        var pivot = col;
        for (col + 1..5) |row| {
            if (@abs(g[row][col]) > @abs(g[pivot][col])) pivot = row;
        }
        if (@abs(g[pivot][col]) < 1e-12) return 0;
        const tmp = g[col];
        g[col] = g[pivot];
        g[pivot] = tmp;
        for (col + 1..5) |row| {
            const m = g[row][col] / g[col][col];
            for (col..6) |c| g[row][c] -= m * g[col][c];
        }
    }
    var beta = [_]f64{0} ** 5;
    var row: usize = 5;
    while (row > 0) {
        row -= 1;
        var v = g[row][5];
        for (row + 1..5) |c| v -= g[row][c] * beta[c];
        beta[row] = v / g[row][row];
    }
    var fitted: f64 = 0;
    for (beta, rhs) |b, t| fitted += b * t;
    return @max(0.0, fitted);
}

/// The residual of `ys` from its least-squares parabola, into `out`.
fn quadraticResidual(ys: []const f64, out: []f64) void {
    // On x in [-1, 1] for a well-conditioned system.
    const n = ys.len;
    const half = 0.5 * @as(f64, @floatFromInt(n - 1));
    var s = [_]f64{0} ** 5;
    var t = [_]f64{0} ** 3;
    for (ys, 0..) |y, i| {
        const x = if (half > 0) (@as(f64, @floatFromInt(i)) - half) / half else 0;
        var xp: f64 = 1;
        for (0..5) |p| {
            s[p] += xp;
            if (p < 3) t[p] += xp * y;
            xp *= x;
        }
    }
    // Normal equations [[s0 s1 s2] [s1 s2 s3] [s2 s3 s4]] c = t, by Cramer.
    const m = [3][3]f64{ .{ s[0], s[1], s[2] }, .{ s[1], s[2], s[3] }, .{ s[2], s[3], s[4] } };
    const d = det3(m);
    var c = [_]f64{ 0, 0, 0 };
    if (d != 0) {
        for (0..3) |col| {
            var mc = m;
            for (0..3) |row| mc[row][col] = t[row];
            c[col] = det3(mc) / d;
        }
    } else c[0] = t[0] / @as(f64, @floatFromInt(n));
    for (ys, out, 0..) |y, *o, i| {
        const x = if (half > 0) (@as(f64, @floatFromInt(i)) - half) / half else 0;
        o.* = y - (c[0] + c[1] * x + c[2] * x * x);
    }
}

fn det3(m: [3][3]f64) f64 {
    return m[0][0] * (m[1][1] * m[2][2] - m[1][2] * m[2][1]) -
        m[0][1] * (m[1][0] * m[2][2] - m[1][2] * m[2][0]) +
        m[0][2] * (m[1][0] * m[2][1] - m[1][1] * m[2][0]);
}

/// The spread of the values around their least-squares line.
fn detrendedSpread(ys: []const f64) f64 {
    const n: f64 = @floatFromInt(ys.len);
    var sx: f64 = 0;
    var sy: f64 = 0;
    var sxx: f64 = 0;
    var sxy: f64 = 0;
    for (ys, 0..) |y, i| {
        const x: f64 = @floatFromInt(i);
        sx += x;
        sy += y;
        sxx += x * x;
        sxy += x * y;
    }
    const denom = n * sxx - sx * sx;
    const slope = if (denom != 0) (n * sxy - sx * sy) / denom else 0;
    const offset = (sy - slope * sx) / n;
    var v: f64 = 0;
    for (ys, 0..) |y, i| {
        const r = y - (offset + slope * @as(f64, @floatFromInt(i)));
        v += r * r;
    }
    return @sqrt(v / n);
}

/// Tags of the vocabulary the character speaks for (#201), at most `out.len`.
pub fn suggestTags(c: *const Character, out: [][]const u8) []const []const u8 {
    var n: usize = 0;
    const Rule = struct { tag: []const u8, holds: bool };
    const rules = [_]Rule{
        .{ .tag = "bright", .holds = c.brightness > 0.7 },
        .{ .tag = "dark", .holds = c.brightness < 0.25 },
        .{ .tag = "warm", .holds = c.warmth > 0.6 and c.brightness < 0.6 },
        .{ .tag = "thin", .holds = c.warmth < 0.15 and c.flatness < 0.5 },
        .{ .tag = "noisy", .holds = c.flatness > 0.5 },
        .{ .tag = "evolving", .holds = c.movement > 0.5 },
        .{ .tag = "static", .holds = c.movement < 0.1 },
        .{ .tag = "percussive", .holds = c.attack > 0.85 },
        .{ .tag = "swell", .holds = c.attack < 0.3 },
        .{ .tag = "wide", .holds = c.width > 0.5 },
        .{ .tag = "pulsing", .holds = c.mod_source == .level and c.mod_rate_hz >= 1.0 },
        .{ .tag = "wobble", .holds = c.mod_source == .centroid },
    };
    for (rules) |r| {
        if (!r.holds or n == out.len) continue;
        std.debug.assert(taxonomy.facetOf(r.tag) != null);
        out[n] = r.tag;
        n += 1;
    }
    return out[0..n];
}

// ── Tests ────────────────────────────────────────────────────────────

const testing = std.testing;
const RATE: u32 = 44100;

fn render(comptime f: fn (t: f64, i: usize) f64, seconds: f64) ![]f32 {
    const n: usize = @intFromFloat(seconds * RATE);
    const out = try testing.allocator.alloc(f32, n);
    for (out, 0..) |*v, i| v.* = @floatCast(f(@as(f64, @floatFromInt(i)) / RATE, i));
    return out;
}

fn sine220(t: f64, _: usize) f64 {
    return 0.3 * @sin(2 * std.math.pi * 220 * t);
}

fn saw220(t: f64, _: usize) f64 {
    // Band-limited: the partials below 18 kHz, 1/k each.
    var v: f64 = 0;
    var k: f64 = 1;
    while (k * 220 < 18000) : (k += 1) v += @sin(2 * std.math.pi * 220 * k * t) / k;
    return 0.15 * v;
}

// What the sounds of the tests are made with. Each thread has its own: the
// runner plays several tests at once, and one set the rate another was measuring.
threadlocal var noise_state = std.Random.DefaultPrng.init(42);
fn noise(_: f64, _: usize) f64 {
    return 0.2 * (noise_state.random().float(f64) * 2 - 1);
}

fn swellSine(t: f64, _: usize) f64 {
    return @min(t / 1.2, 1.0) * 0.3 * @sin(2 * std.math.pi * 220 * t);
}

threadlocal var sweep_phase: f64 = 0;
fn sweptSine(t: f64, _: usize) f64 {
    // The pitch swings between 220 Hz and 880 Hz once in two seconds; the
    // phase is the running sum of the frequency (render calls in order).
    const f = 220.0 * std.math.pow(f64, 2.0, 1.0 + @sin(std.math.pi * t));
    sweep_phase += f / RATE;
    return 0.3 * @sin(2 * std.math.pi * sweep_phase);
}

fn measureOf(x: []const f32) !Character {
    return measure(testing.allocator, x, x, RATE, x.len);
}

test "character: a sine is dark, warm, poor and static; a saw brighter and richer; noise bright, cold and flat (#201)" {
    const s = try render(sine220, 2);
    defer testing.allocator.free(s);
    const w = try render(saw220, 2);
    defer testing.allocator.free(w);
    const z = try render(noise, 2);
    defer testing.allocator.free(z);
    const cs = try measureOf(s);
    const cw = try measureOf(w);
    const cz = try measureOf(z);
    std.debug.print("\n[#201] sine  b {d:.2} w {d:.2} m {d:.2} r {d:.2} a {d:.2} c {d:.0} Hz f {d:.3}\n", .{ cs.brightness, cs.warmth, cs.movement, cs.richness, cs.attack, cs.centroid_hz, cs.flatness });
    std.debug.print("[#201] saw   b {d:.2} w {d:.2} m {d:.2} r {d:.2} a {d:.2} c {d:.0} Hz f {d:.3}\n", .{ cw.brightness, cw.warmth, cw.movement, cw.richness, cw.attack, cw.centroid_hz, cw.flatness });
    std.debug.print("[#201] noise b {d:.2} w {d:.2} m {d:.2} r {d:.2} a {d:.2} c {d:.0} Hz f {d:.3}\n", .{ cz.brightness, cz.warmth, cz.movement, cz.richness, cz.attack, cz.centroid_hz, cz.flatness });
    try testing.expectApproxEqAbs(@as(f64, 220), cs.centroid_hz, 10);
    try testing.expect(cs.brightness < 0.25);
    try testing.expect(cs.warmth > 0.9);
    try testing.expect(cs.movement < 0.1);
    try testing.expect(cs.flatness < 0.1);
    try testing.expect(cw.brightness > cs.brightness + 0.2);
    try testing.expect(cw.richness > cs.richness + 0.1);
    try testing.expect(cz.brightness > 0.75);
    try testing.expect(cz.warmth < 0.05);
    try testing.expect(cz.flatness > 0.5);
    try testing.expect(cz.richness > cw.richness);
    // A tone that begins at once: a sharp attack.
    try testing.expect(cs.attack > 0.9);

    // The rolloff, 85 % of the power: a sine is at its frequency (within a bin
    // of 21.5 Hz), a saw's partials of 1 / k^2 reach 83.4 % with the third and
    // 87.3 % with the fourth, and white noise lies evenly from 20 Hz to 16 kHz.
    std.debug.print("[character] rolloff  sine {d:.1} Hz, saw {d:.1} Hz, noise {d:.1} Hz\n", .{ cs.rolloff_hz, cw.rolloff_hz, cz.rolloff_hz });
    try testing.expectApproxEqAbs(@as(f64, 220), cs.rolloff_hz, 22);
    try testing.expectApproxEqAbs(@as(f64, 880), cw.rolloff_hz, 22);
    try testing.expectApproxEqAbs(@as(f64, 20.0 + 0.85 * (16000.0 - 20.0)), cz.rolloff_hz, 200);

    var tags_buf: [12][]const u8 = undefined;
    const sine_tags = suggestTags(&cs, &tags_buf);
    try testing.expect(contains(sine_tags, "dark") and contains(sine_tags, "warm") and contains(sine_tags, "static"));
    const noise_tags = suggestTags(&cz, &tags_buf);
    try testing.expect(contains(noise_tags, "bright") and contains(noise_tags, "noisy"));
}

test "character: the rolloff lies inside a bin, and at the last one at most" {
    const even = [_]f64{0} ++ [_]f64{2} ** 10;
    // Ten bins of the same power from 0.5 to 10.5: 85 % of the way.
    try testing.expectApproxEqAbs(@as(f64, 0.5 + 8.5), rolloffOf(&even, 1, 11, 20), 1e-12);
    const last = [_]f64{ 0, 0, 0, 7 };
    try testing.expectApproxEqAbs(@as(f64, 2.5 + 0.85), rolloffOf(&last, 1, 4, 7), 1e-12);
    // A total the bins do not reach, by its rounding: the last bin.
    try testing.expectEqual(@as(f64, 3), rolloffOf(&last, 1, 4, 9));
}

fn contains(list: []const []const u8, tag: []const u8) bool {
    for (list) |t| {
        if (std.mem.eql(u8, t, tag)) return true;
    }
    return false;
}

fn pluck220(t: f64, _: usize) f64 {
    // Struck and let ring away, no sustain: decays 60 dB in a second.
    return 0.4 * @exp(-6.9 * t) * @sin(2 * std.math.pi * 220 * t);
}

fn tremolo220(t: f64, _: usize) f64 {
    // A level wobbling 12 dB at 4 Hz.
    const g = std.math.pow(f64, 10.0, (-6.0 + 6.0 * @sin(2 * std.math.pi * 4 * t)) / 20.0);
    return 0.3 * g * @sin(2 * std.math.pi * 220 * t);
}

test "character: a pluck that decays to nothing is measured, and its decay is not movement; a tremolo is (#201)" {
    const p = try render(pluck220, 2);
    defer testing.allocator.free(p);
    // As a take: the key let go at 1.5 s, long after the sound is gone.
    const cp = try measure(testing.allocator, p, p, RATE, RATE * 3 / 2);
    try testing.expectApproxEqAbs(@as(f64, 220), cp.centroid_hz, 15);
    try testing.expect(cp.movement < 0.15);
    try testing.expect(cp.attack > 0.9);
    var tags_buf: [12][]const u8 = undefined;
    try testing.expect(!contains(suggestTags(&cp, &tags_buf), "evolving"));
    const w = try render(tremolo220, 3);
    defer testing.allocator.free(w);
    const cw = try measureOf(w);
    std.debug.print("\n[#201] pluck movement {d:.2}, tremolo movement {d:.2}\n", .{ cp.movement, cw.movement });
    try testing.expect(cw.movement > 0.5);
}

test "character: a swell has a slow attack; a sweep moves; silence has no character (#201)" {
    const s = try render(swellSine, 3);
    defer testing.allocator.free(s);
    const cs = try measureOf(s);
    // A linear ramp over 1.2 s is 3 dB below its end at 0.707 of it (0.85 s),
    // counted from the onset at -40 dB (0.012 s).
    try testing.expect(cs.attack_ms > 780 and cs.attack_ms < 900);
    try testing.expect(cs.attack < 0.3);
    var tags_buf: [12][]const u8 = undefined;
    try testing.expect(contains(suggestTags(&cs, &tags_buf), "swell"));

    const m = try render(sweptSine, 4);
    defer testing.allocator.free(m);
    const cm = try measureOf(m);
    std.debug.print("\n[#201] sweep movement {d:.2}\n", .{cm.movement});
    try testing.expect(cm.movement > 0.5);

    const z = try testing.allocator.alloc(f32, RATE);
    defer testing.allocator.free(z);
    @memset(z, 0);
    try testing.expectError(error.Silent, measureOf(z));
}

// ── Width and modulation rate (#202, the bank gate) ─────────────────

threadlocal var stereo_a = std.Random.DefaultPrng.init(7);
threadlocal var stereo_b = std.Random.DefaultPrng.init(8);

fn stereoNoise(left: []f32, right: []f32, r: f64) void {
    // Left a, right r * a + sqrt(1 - r^2) * b: equal level, correlation r.
    for (left, right) |*l, *rt| {
        const a = stereo_a.random().floatNorm(f64) * 0.1;
        const b = stereo_b.random().floatNorm(f64) * 0.1;
        l.* = @floatCast(a);
        rt.* = @floatCast(r * a + @sqrt(1 - r * r) * b);
    }
}

/// A low tone and a high one, the right channel of each times a factor.
fn twoTones(left: []f32, right: []f32, low: f64, low_right: f64, high: f64, high_right: f64) void {
    for (left, right, 0..) |*l, *rt, i| {
        const t = @as(f64, @floatFromInt(i)) / @as(f64, RATE);
        const a = low * @sin(2 * std.math.pi * 65.4 * t);
        const b = high * @sin(2 * std.math.pi * 1046.5 * t);
        l.* = @floatCast(a + b);
        rt.* = @floatCast(low_right * a + high_right * b);
    }
}

test "character: a bass that is gone in mono is heard below 150 Hz alone, where the whole sound hides it" {
    const n = RATE * 5 / 2;
    const l = try testing.allocator.alloc(f32, n);
    defer testing.allocator.free(l);
    const r = try testing.allocator.alloc(f32, n);
    defer testing.allocator.free(r);

    twoTones(l, r, 0.1, -1, 0.3, 1);
    const gone = try measure(testing.allocator, l, r, RATE, n);
    twoTones(l, r, 0.3, 1, 0.1, -1);
    const kept = try measure(testing.allocator, l, r, RATE, n);
    twoTones(l, r, 0.3, 0, 0.1, 1);
    const one_side = try measure(testing.allocator, l, r, RATE, n);
    // 40 dB under the sound: what is left there is no bass.
    twoTones(l, r, 0.003, -1, 0.3, 1);
    const none = try measure(testing.allocator, l, r, RATE, n);
    std.debug.print("\nbass inverted: whole {d:.3}, below 150 Hz {d:.3}; highs inverted: whole {d:.3}, below {d:.3}; bass on one side: below {d:.3}; no bass: {?d}\n", .{ gone.correlation, gone.correlation_low.?, kept.correlation, kept.correlation_low.?, one_side.correlation_low.?, none.correlation_low });
    // 0.1 against 0.3: (0.09 - 0.01) / (0.09 + 0.01).
    try testing.expectApproxEqAbs(@as(f64, 0.8), gone.correlation, 0.01);
    try testing.expect(gone.correlation_low.? < -0.99);
    try testing.expect(kept.correlation_low.? > 0.99);
    try testing.expectApproxEqAbs(@as(f64, 0), one_side.correlation_low.?, 0.02);
    try testing.expectEqual(@as(?f64, null), none.correlation_low);
}

test "character: width is 0 for one source anywhere in the panorama, 1 for independent channels, (1 - r) / (1 + r) between (#202)" {
    const n = RATE * 5 / 2;
    const l = try testing.allocator.alloc(f32, n);
    defer testing.allocator.free(l);
    const r = try testing.allocator.alloc(f32, n);
    defer testing.allocator.free(r);
    const w = try render(saw220, 2.5);
    defer testing.allocator.free(w);

    const mono = try measure(testing.allocator, w, w, RATE, n);
    @memset(r, 0);
    const panned = try measure(testing.allocator, w, r, RATE, n);
    for (r, w) |*x, y| x.* = -0.5 * y;
    const inverted = try measure(testing.allocator, w, r, RATE, n);
    stereoNoise(l, r, 0);
    const independent = try measure(testing.allocator, l, r, RATE, n);
    stereoNoise(l, r, 0.5);
    const half = try measure(testing.allocator, l, r, RATE, n);
    stereoNoise(l, r, 0.9);
    const close = try measure(testing.allocator, l, r, RATE, n);
    std.debug.print("\n[#202] width: mono {d:.4} (r {d:.3}), panned hard {d:.4}, one side inverted {d:.4} (r {d:.3}), independent {d:.3} (r {d:.3}), r 0.5 {d:.3}, r 0.9 {d:.3}\n", .{ mono.width, mono.correlation, panned.width, inverted.width, inverted.correlation, independent.width, independent.correlation, half.width, close.width });
    try testing.expect(mono.width < 0.001 and mono.correlation > 0.999);
    try testing.expect(panned.width < 0.001);
    try testing.expect(inverted.width < 0.001 and inverted.correlation < -0.999);
    try testing.expect(independent.width > 0.97);
    try testing.expectApproxEqAbs(@as(f64, 1.0 / 3.0), half.width, 0.02);
    try testing.expectApproxEqAbs(@as(f64, 0.1 / 1.9), close.width, 0.01);
    var tags_buf: [12][]const u8 = undefined;
    try testing.expect(contains(suggestTags(&independent, &tags_buf), "wide"));
    try testing.expect(!contains(suggestTags(&mono, &tags_buf), "wide"));
}

threadlocal var tremolo_hz: f64 = 0;
fn tremoloAt(t: f64, _: usize) f64 {
    // 220 Hz, its level wobbling 6 dB either way at tremolo_hz.
    const g = std.math.pow(f64, 10.0, (-6.0 + 6.0 * @sin(2 * std.math.pi * tremolo_hz * t)) / 20.0);
    return 0.3 * g * @sin(2 * std.math.pi * 220 * t);
}

threadlocal var cutoff_curve: *const fn (t: f64) f64 = undefined;
fn filteredSaw(t: f64, _: usize) f64 {
    // A saw of 220 Hz through a one-pole low-pass whose cutoff follows
    // cutoff_curve: partial k is weighted 1 / sqrt(1 + (k f / fc)^2).
    const fc = cutoff_curve(t);
    var v: f64 = 0;
    var k: f64 = 1;
    while (k * 220 < 12000) : (k += 1) {
        const x = k * 220 / fc;
        v += @sin(2 * std.math.pi * 220 * k * t) / k / @sqrt(1 + x * x);
    }
    return 0.2 * v;
}

fn wobble3(t: f64) f64 {
    return 600.0 * std.math.pow(f64, 2.0, 1.5 + 1.5 * @sin(2 * std.math.pi * 3 * t));
}

fn closing(t: f64) f64 {
    return 150.0 + 8000.0 * @exp(-t / 0.7);
}

threadlocal var random_level_state = std.Random.DefaultPrng.init(99);
threadlocal var random_level: f64 = 0;
fn randomLevel(t: f64, _: usize) f64 {
    // The level follows noise low-passed at about 10 Hz: it moves, not periodically.
    const target = random_level_state.random().floatNorm(f64) * 200.0;
    random_level += (target - random_level) * (2 * std.math.pi * 10.0 / @as(f64, RATE));
    const g = std.math.pow(f64, 10.0, std.math.clamp(random_level, -12.0, 12.0) / 20.0);
    return 0.1 * g * @sin(2 * std.math.pi * 220 * t);
}

test "character: the rate of a tremolo and of a filter wobble is measured within 3 %; a decay, a closing filter, a steady tone and a random level have none (#202)" {
    for ([_]f64{ 0.8, 3.0, 7.0, 15.0 }) |hz| {
        tremolo_hz = hz;
        const x = try render(tremoloAt, 3);
        defer testing.allocator.free(x);
        const c = try measureOf(x);
        std.debug.print("\n[#202] tremolo {d:.1} Hz: measured {d:.3} Hz ({s}), axis {d:.3}", .{ hz, c.mod_rate_hz, @tagName(c.mod_source), c.mod_rate });
        try testing.expectEqual(ModSource.level, c.mod_source);
        try testing.expectApproxEqRel(hz, c.mod_rate_hz, 0.03);
        try testing.expectApproxEqAbs(std.math.log2(hz / MOD_LO_HZ) / std.math.log2(MOD_HI_HZ / MOD_LO_HZ), c.mod_rate, 0.01);
    }
    {
        cutoff_curve = wobble3;
        const x = try render(filteredSaw, 3);
        defer testing.allocator.free(x);
        const c = try measureOf(x);
        std.debug.print("\n[#202] filter wobble 3 Hz: measured {d:.3} Hz ({s}), movement {d:.2}", .{ c.mod_rate_hz, @tagName(c.mod_source), c.movement });
        try testing.expectEqual(ModSource.centroid, c.mod_source);
        try testing.expectApproxEqRel(@as(f64, 3.0), c.mod_rate_hz, 0.03);
        var tags_buf: [12][]const u8 = undefined;
        try testing.expect(contains(suggestTags(&c, &tags_buf), "wobble"));
    }
    {
        cutoff_curve = closing;
        const x = try render(filteredSaw, 3);
        defer testing.allocator.free(x);
        const c = try measureOf(x);
        std.debug.print("\n[#202] filter closing: {d:.3} Hz ({s}), movement {d:.2}", .{ c.mod_rate_hz, @tagName(c.mod_source), c.movement });
        try testing.expectEqual(ModSource.none, c.mod_source);
        try testing.expectEqual(@as(f64, 0), c.mod_rate);
    }
    {
        const x = try render(saw220, 3);
        defer testing.allocator.free(x);
        const c = try measureOf(x);
        const p = try render(pluck220, 2);
        defer testing.allocator.free(p);
        const cp = try measure(testing.allocator, p, p, RATE, RATE * 3 / 2);
        const z = try render(randomLevel, 3);
        defer testing.allocator.free(z);
        const cz = try measureOf(z);
        std.debug.print("\n[#202] steady saw {s}, pluck {s}, random level {s} (movement {d:.2})\n", .{ @tagName(c.mod_source), @tagName(cp.mod_source), @tagName(cz.mod_source), cz.movement });
        try testing.expectEqual(ModSource.none, c.mod_source);
        try testing.expectEqual(ModSource.none, cp.mod_source);
        try testing.expect(cz.movement > 0.3);
        try testing.expectEqual(ModSource.none, cz.mod_source);
    }
}

// ── The held part ────────────────────────────────────────────────────

fn heldThenFalling(t: f64, _: usize) f64 {
    // 220 Hz at one level for 1.5 s, then falling by 60 dB a second.
    const g = std.math.pow(f64, 10.0, -60.0 * @max(0.0, t - 1.5) / 20.0);
    return 0.3 * g * @sin(2 * std.math.pi * 220 * t);
}

/// How far a gate of 2 Hz shuts (dB): open and shut for 250 ms each.
threadlocal var gate_db: f64 = 20.0;
fn gated(t: f64, _: usize) f64 {
    const shut = @mod(t * 2.0, 1.0) >= 0.5;
    return 0.3 * (if (shut) std.math.pow(f64, 10.0, -gate_db / 20.0) else 1.0) * @sin(2 * std.math.pi * 220 * t);
}

fn struck(t: f64, _: usize) f64 {
    // Falling by 60 dB a second from the start: 12 dB down after 0.2 s.
    return 0.3 * std.math.pow(f64, 10.0, -60.0 * t / 20.0) * @sin(2 * std.math.pi * 220 * t);
}

test "character: a gate of 2 Hz moves, however deep it shuts, and its held part ends with its last pulse" {
    for ([_]f64{ 20.0, 120.0 }) |deep| {
        gate_db = deep;
        const x = try render(gated, 3);
        defer testing.allocator.free(x);
        const c = try measureOf(x);
        std.debug.print("\ngate of 2 Hz, {d:.0} dB deep: held part {d:.3} s, movement {d:.3} whole, {d:.3} held\n", .{ deep, c.hold_s, c.movement, c.movement_hold orelse -1.0 });
        // The last pulse ends at 2.75 s; the held part starts some 50 ms in.
        try testing.expectApproxEqAbs(@as(f64, 2.70), c.hold_s, 0.03);
        // As long open as shut, a level strays from its middle by half the
        // depth: 10 dB at 20 dB, 15 dB in silence (30 dB down). The scale
        // ends at 6 dB, so both are 1 (the frames across the edges take 3 %
        // off: 1.61 and 2.42 before the end of the scale). Without its
        // silent frames the deep gate would come to 0.82.
        try testing.expectEqual(@as(f64, 1.0), c.movement_hold.?);
    }
}

fn louderWhenLetGo(t: f64, _: usize) f64 {
    // A tremolo of 3 Hz for 2 s, then a tone 20 dB above it.
    const g: f64 = if (t < 2.0) 0.03 * (1.0 + 0.5 * @sin(2 * std.math.pi * 3.0 * t)) else 0.3;
    return g * @sin(2 * std.math.pi * 220 * t);
}

test "character: what grows louder after the key is let go does not end the held part" {
    const x = try render(louderWhenLetGo, 3);
    defer testing.allocator.free(x);
    const c = try measure(testing.allocator, x, x, RATE, 2 * RATE);
    std.debug.print("\ntremolo, 20 dB louder when let go: held part {d:.3} s, movement {d:.3} held\n", .{ c.hold_s, c.movement_hold orelse -1.0 });
    // From the first crest (within 3 dB of it, and 50 ms) to the release.
    try testing.expect(c.hold_s > 1.85 and c.hold_s < 2.0);
    // The same as of the note by itself.
    const alone = try measure(testing.allocator, x[0 .. 2 * RATE], x[0 .. 2 * RATE], RATE, 2 * RATE);
    try testing.expectApproxEqAbs(alone.movement_hold.?, c.movement_hold.?, 1e-9);
    try testing.expect(c.movement_hold.? > 0.3);
    // A sound that only begins when the key is let go is measured there.
    const late = try measure(testing.allocator, x, x, RATE, 0);
    try testing.expectEqual(@as(?f64, null), late.movement_hold);
}

test "character: the held part ends where the sound falls 12 dB; a tremolo stays inside; a struck sound is not held" {
    const f = try render(heldThenFalling, 3);
    defer testing.allocator.free(f);
    const cf = try measureOf(f);
    std.debug.print("\nheld 1.5 s, then falling: held part {d:.3} s, movement {d:.3} whole, {d:.3} held\n", .{ cf.hold_s, cf.movement, cf.movement_hold.? });
    // It starts 50 ms (and the 2 ms window the level is reached in) after
    // the beginning and ends 12 dB down, 0.2 s into the fall: 1.65 s.
    try testing.expectApproxEqAbs(@as(f64, 1.65), cf.hold_s, 0.02);
    try testing.expect(cf.movement_hold.? < cf.movement);

    // A tremolo of 12 dB in all comes back each time: the same frames as
    // the whole note, the same movement.
    tremolo_hz = 3.0;
    const x = try render(tremoloAt, 3);
    defer testing.allocator.free(x);
    const ct = try measureOf(x);
    try testing.expect(ct.movement > 0.3);
    try testing.expectApproxEqAbs(ct.movement, ct.movement_hold.?, 1e-9);

    const d = try render(struck, 2);
    defer testing.allocator.free(d);
    const cd = try measureOf(d);
    try testing.expectEqual(@as(?f64, null), cd.movement_hold);
    try testing.expect(cd.hold_s < 0.5);
}

/// Struck at 0.3 and down to a tenth of it (20 dB) with a time constant of
/// 50 ms, under a tremolo, 6 dB either way; `strike` 0: without the strike.
threadlocal var strike: f64 = 1.0;
threadlocal var under_hz: f64 = 5.0;
fn struckAndHeld(t: f64, _: usize) f64 {
    const g = 0.1 + 0.9 * strike * @exp(-t / 0.05);
    const tremolo = std.math.pow(f64, 10.0, 6.0 * (@sin(2 * std.math.pi * under_hz * t) - 1.0) / 20.0);
    return 0.3 * g * tremolo * @sin(2 * std.math.pi * 220 * t);
}

fn swelling(t: f64, _: usize) f64 {
    // Up by 12 dB a second, to its end at 5 s.
    return 0.3 * std.math.pow(f64, 10.0, 12.0 * (t - 5.0) / 20.0) * @sin(2 * std.math.pi * 220 * t);
}

test "character: a sound is held while it stands, however loud it was struck and however slowly it rose" {
    under_hz = 5.0;
    var moves: [2]f64 = undefined;
    for (&moves, [_]f64{ 1.0, 0.0 }) |*m, s| {
        strike = s;
        const x = try render(struckAndHeld, 3);
        defer testing.allocator.free(x);
        const c = try measureOf(x);
        std.debug.print("\nstruck by {d:.0}, held 20 dB down with a tremolo: held part {d:.3} s, movement {d:.3} held\n", .{ s, c.hold_s, c.movement_hold orelse -1.0 });
        try testing.expect(c.hold_s > 2.5);
        m.* = c.movement_hold.?;
    }
    // The strike is no movement: closer than 0.02 is one to the gate.
    try testing.expectApproxEqAbs(moves[1], moves[0], 0.02);
    try testing.expect(moves[1] > 0.5);

    // The last 12 dB of the rise take a second, the first 50 ms of it are
    // left out; a steady rise is a trend and no movement.
    const r = try render(swelling, 5);
    defer testing.allocator.free(r);
    const cr = try measureOf(r);
    std.debug.print("\nrising by 12 dB a second: held part {d:.3} s, movement {d:.3} held\n", .{ cr.hold_s, cr.movement_hold orelse -1.0 });
    try testing.expectApproxEqAbs(@as(f64, 0.95), cr.hold_s, 0.02);
    try testing.expect(cr.movement_hold.? < 0.02);
}

threadlocal var falling_db_s: f64 = 8.0;
fn decaying(t: f64, _: usize) f64 {
    return 0.3 * std.math.pow(f64, 10.0, -falling_db_s * t / 20.0) * @sin(2 * std.math.pi * 220 * t);
}

test "character: a steady decay is held until it lies 12 dB down, whether or not it stands when the key is let go" {
    // At 8 dB a second it falls 4 dB in half a second and does not stand. At
    // 5 it falls 2.5 and does, but what is held from its end is 3 dB and
    // half a second, 1.05 s, and the 12 dB from the start are longer.
    for ([_]f64{ 8.0, 5.0 }) |rate| {
        falling_db_s = rate;
        const x = try render(decaying, 3);
        defer testing.allocator.free(x);
        const c = try measureOf(x);
        std.debug.print("\nfalling by {d:.0} dB a second: held part {d:.3} s, movement {d:.3} held\n", .{ rate, c.hold_s, c.movement_hold orelse -1.0 });
        // Less the 50 ms after the attack.
        try testing.expectApproxEqAbs(12.0 / rate - 0.05, c.hold_s, 0.03);
        // A steady fall is a trend and no movement.
        try testing.expect(c.movement_hold.? < 0.02);
    }
}

/// A tone held for a second and a half that its player then ends.
fn endedByItsPlayer(t: f64, _: usize) f64 {
    return if (t < 1.5) 0.3 * @sin(2 * std.math.pi * 220 * t) else 0.3 * @exp(-(t - 1.5) / 0.05) * @sin(2 * std.math.pi * 220 * t);
}

test "character: how fast a sound falls is measured within 3 %; what stands, rises, trembles or is ended by its player does not fall" {
    for ([_]f64{ 2, 8, 30, 120 }) |rate| {
        falling_db_s = rate;
        const x = try render(decaying, 3);
        defer testing.allocator.free(x);
        const c = try measureOf(x);
        std.debug.print("\nfalling by {d:.0} dB a second: measured {d:.2}, on the axis {d:.3}\n", .{ rate, c.decay_db_s, c.decay });
        try testing.expectApproxEqRel(rate, c.decay_db_s, 0.03);
        try testing.expectApproxEqAbs(std.math.log2(1 + rate) / std.math.log2(241.0), c.decay, 0.01);
    }
    for ([_]*const fn (f64, usize) f64{ sine220, swellSine, tremolo220, endedByItsPlayer }, [_][]const u8{ "a steady tone", "a swell", "a tremolo", "a tone its player ends" }) |f, name| {
        const x = try testing.allocator.alloc(f32, 3 * RATE);
        defer testing.allocator.free(x);
        for (x, 0..) |*v, i| v.* = @floatCast(f(@as(f64, @floatFromInt(i)) / RATE, i));
        const c = try measureOf(x);
        std.debug.print("\n{s}: falls by {d:.2} dB a second\n", .{ name, c.decay_db_s });
        try testing.expect(c.decay_db_s < 0.5);
    }
}

/// The first four partials of a C1, equally loud: half their power is the fundamental and its octave.
fn fourPartials(t: f64, _: usize) f64 {
    var y: f64 = 0;
    for (1..5) |k| y += 0.1 * @sin(2 * std.math.pi * 32.703 * @as(f64, @floatFromInt(k)) * t);
    return y;
}

/// A C2 as a harpsichord has it: the third partial to the tenth, and no fundamental.
fn withoutFundamental(t: f64, _: usize) f64 {
    var y: f64 = 0;
    for (3..11) |k| y += 0.05 * @sin(2 * std.math.pi * 65.406 * @as(f64, @floatFromInt(k)) * t);
    return y;
}

/// A C2 that is all in the octave under it.
fn subOnly(t: f64, _: usize) f64 {
    return 0.3 * @sin(2 * std.math.pi * 32.703 * t);
}

test "character: what of a note is its fundamental and octave is measured down to C1, and an octave under it belongs to them" {
    const Case = struct { f: *const fn (f64, usize) f64, hz: f64, db: f64, axis: f64, name: []const u8 };
    for ([_]Case{
        .{ .f = fourPartials, .hz = 32.703, .db = -3.01, .axis = 0.900, .name = "four partials alike on C1" },
        .{ .f = withoutFundamental, .hz = 65.406, .db = -std.math.inf(f64), .axis = 0, .name = "no fundamental" },
        .{ .f = subOnly, .hz = 65.406, .db = 0, .axis = 1, .name = "a sub alone" },
    }) |case| {
        const x = try testing.allocator.alloc(f32, 2 * RATE);
        defer testing.allocator.free(x);
        for (x, 0..) |*v, i| v.* = @floatCast(case.f(@as(f64, @floatFromInt(i)) / RATE, i));
        const got = (try fundamentalDb(testing.allocator, x, x, RATE, x.len, case.hz)).?;
        const c = Character{ .brightness = 0, .warmth = 0, .movement = 0, .richness = 0, .attack = 0, .centroid_hz = 0, .attack_ms = 0, .flatness = 0, .fundamental_db = got };
        std.debug.print("\n{s}: {d:.2} dB, on the axis {d:.3}\n", .{ case.name, got, c.fundamental().? });
        if (std.math.isFinite(case.db)) try testing.expectApproxEqAbs(case.db, got, 0.05) else try testing.expect(got < -40);
        try testing.expectApproxEqAbs(case.axis, c.fundamental().?, 0.005);
        // One channel alone is the same note.
        const still = try testing.allocator.alloc(f32, x.len);
        defer testing.allocator.free(still);
        @memset(still, 0);
        try testing.expectApproxEqAbs(@max(got, -40), @max((try fundamentalDb(testing.allocator, still, x, RATE, x.len, case.hz)).?, -40), 0.01);
        // Shorter than a frame, or silent: no value, and not a zero.
        try testing.expectEqual(@as(?f64, null), try fundamentalDb(testing.allocator, x[0..4000], x[0..4000], RATE, 4000, case.hz));
        try testing.expectEqual(@as(?f64, null), try fundamentalDb(testing.allocator, still, still, RATE, still.len, case.hz));
    }
}

test "character: a struck sound under a slow tremolo is held whole, wherever in the tremolo the key is let go" {
    strike = 1.0;
    for ([_]f64{ 1.0, 0.5 }) |rate| {
        under_hz = rate;
        for ([_]f64{ 3.0, 3.25, 3.5, 3.75, 4.0, 5.0 }) |seconds| {
            const x = try render(struckAndHeld, seconds);
            defer testing.allocator.free(x);
            const c = try measureOf(x);
            std.debug.print("\nstruck, tremolo of {d:.1} Hz, let go at {d:.2} s: held part {d:.3} s\n", .{ rate, seconds, c.hold_s });
            // The strike is over after a fifth of a second, the rest is the sound.
            try testing.expect(c.hold_s > seconds - 0.5);
        }
    }
}
