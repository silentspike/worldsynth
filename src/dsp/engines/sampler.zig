//! The sample engine (#530): a sound file played as an oscillator, at the
//! pitch of the note, once or in a loop.
//!
//! The file is read at any step through it, so it is resampled: every
//! output sample is the band-limited reconstruction of the file at the
//! position reached (a windowed sinc), and above a step of one the kernel is
//! widened by the step so that what would fold back is gone first.
//!
//! The arithmetic:
//! - Kernel: a Kaiser-windowed sinc of 2·HALF taps (β 8.96, about -90 dB),
//!   cut off at CUTOFF of the slower of the two rates; it passes up to about
//!   0.41 of that rate and stops from 0.5. Held as a table of PHASES + 1
//!   rows of the fraction between two samples; between two rows the result
//!   is interpolated linearly (two dot products, mixed).
//! - Steps above one: a step r through the file plays its content r times
//!   higher, so it has to be cut at 0.5 / r first. The file is kept in
//!   levels, each half the rate of the one before (decimated by a half-band
//!   filter when it is loaded, off the audio thread); a step r reads level
//!   k = floor(log2 r) at a step s = r / 2^k in [1, 2), with the kernel
//!   widened by s (rounded up to one of STRETCHES steps an octave). The
//!   kernel never grows beyond twice its width, and the cost of a sample
//!   stays between 2·HALF and 4·HALF multiply-adds, twice.
//! - Positions are in samples of the file (f64); a level reads at the
//!   position over its factor. Loops never index around: a read near a loop
//!   point sees the file's own samples beyond it, and the jump at the loop
//!   point is the jump between the two positions, as in the file. A
//!   crossfade blends the end of the loop with what comes before its start
//!   (or the start with what comes after its end, when there is nothing
//!   before), with gains that sum to one.
//! - A loop turned under a note is taken over where nothing is heard of it:
//!   outside the crossfade of the loop so far and the one to come. A note
//!   that stands behind the new end goes back by whole loops, faded over
//!   JUMP samples; back and forth it turns round where it is.
//!
//! Nothing here allocates on the audio thread. A `Sample` is built off it.

const std = @import("std");

pub const HALF: usize = 32;
pub const PHASES: usize = 256;
pub const STRETCHES: usize = 16;
/// Half the kernel at its widest (a stretch of two), and the silence kept
/// before and after every level so that no read leaves it.
pub const MAX_HALF: usize = 2 * HALF;
pub const PAD: usize = MAX_HALF + 16;
pub const MAX_LEVELS: usize = 12;

const KAISER_BETA: f64 = 8.96;
/// The cutoff (-6 dB) of the kernel in cycles per sample of the slower rate:
/// the transition of a 64-tap Kaiser kernel at -90 dB is about 0.09 wide,
/// so it ends at 0.5.
const CUTOFF: f64 = 0.4547;

/// The half-band filter between two levels: passes to 0.205 of the higher
/// rate (0.41 of the lower), stops from 0.295, what folds back lands above
/// 0.41 of the lower rate, where the kernel no longer passes.
const HB_TAPS: usize = 79;
const HB_CENTER: usize = (HB_TAPS - 1) / 2;

const V = @Vector(8, f32);

pub const Loop = enum(u2) { off = 0, forward = 1, pingpong = 2 };

// ── Kernels ───────────────────────────────────────────────────────────

pub const Kernel = struct {
    /// Taps a row (a multiple of 8).
    taps: usize,
    /// (PHASES + 1) rows of `taps`: row p holds the weights for a position
    /// p / PHASES past a sample; weight j belongs to the sample j - (taps/2 - 1)
    /// from it.
    rows: []f32,
};

var kernels: [STRETCHES + 1]Kernel = undefined;
var kernels_ready: std.atomic.Value(bool) = .init(false);
var kernels_lock: std.Thread.Mutex = .{};

fn bessel_i0(x: f64) f64 {
    var sum: f64 = 1.0;
    var term: f64 = 1.0;
    const q = x * x / 4.0;
    var k: f64 = 1.0;
    while (k < 200.0) : (k += 1.0) {
        term *= q / (k * k);
        sum += term;
        if (term < sum * 1e-17) break;
    }
    return sum;
}

/// The prototype kernel at a distance `u` (samples) from its center.
fn prototype(u: f64) f64 {
    const reach: f64 = @floatFromInt(HALF);
    if (@abs(u) >= reach) return 0.0;
    const w = u / reach;
    const window = bessel_i0(KAISER_BETA * @sqrt(1.0 - w * w)) / bessel_i0(KAISER_BETA);
    const x = 2.0 * CUTOFF * u;
    const sinc = if (@abs(x) < 1e-12) 1.0 else @sin(std.math.pi * x) / (std.math.pi * x);
    return 2.0 * CUTOFF * sinc * window;
}

/// The widening of kernel `q`.
pub fn stretch_of(q: usize) f64 {
    return std.math.pow(f64, 2.0, @as(f64, @floatFromInt(q)) / @as(f64, @floatFromInt(STRETCHES)));
}

/// Off the audio thread, once: the kernels. Kept for the life of the process.
pub fn build_kernels() !void {
    if (kernels_ready.load(.acquire)) return;
    kernels_lock.lock();
    defer kernels_lock.unlock();
    if (kernels_ready.load(.acquire)) return;
    const allocator = std.heap.page_allocator;
    for (&kernels, 0..) |*kernel, q| {
        const s = stretch_of(q);
        const half_taps: usize = @intFromFloat(@ceil(@as(f64, @floatFromInt(HALF)) * s));
        const taps = std.mem.alignForward(usize, 2 * half_taps, 8);
        const rows = try allocator.alloc(f32, (PHASES + 1) * taps);
        const first: f64 = @floatFromInt(taps / 2 - 1);
        var row_f64: [2 * MAX_HALF + 8]f64 = undefined;
        for (0..PHASES + 1) |p| {
            const frac: f64 = @as(f64, @floatFromInt(p)) / @as(f64, @floatFromInt(PHASES));
            var sum: f64 = 0.0;
            for (0..taps) |j| {
                const u = @as(f64, @floatFromInt(j)) - first - frac;
                row_f64[j] = prototype(u / s) / s;
                sum += row_f64[j];
            }
            // Each row passes a constant whole: no ripple of the level
            // with the fraction.
            for (0..taps) |j| rows[p * taps + j] = @floatCast(row_f64[j] / sum);
        }
        kernel.* = .{ .taps = taps, .rows = rows };
    }
    kernels_ready.store(true, .release);
}

// ── The file ──────────────────────────────────────────────────────────

pub const Sample = struct {
    /// Its rate (Hz) and its length in samples.
    rate: f32,
    frames: usize,
    /// Each level with PAD samples of silence before and after.
    levels: [MAX_LEVELS][]f32,
    lengths: [MAX_LEVELS]usize,
    level_count: usize,
    /// Where all of it lives.
    store: []f32,

    /// Off the audio thread: `samples` at `rate`, in levels. Builds the
    /// kernels if they are not there yet.
    pub fn build(allocator: std.mem.Allocator, samples: []const f32, rate: u32) !*Sample {
        try build_kernels();
        if (samples.len == 0 or rate == 0) return error.Empty;
        var lengths: [MAX_LEVELS]usize = undefined;
        var count: usize = 0;
        var total: usize = 0;
        var len = samples.len;
        while (count < MAX_LEVELS) {
            lengths[count] = len;
            total += len + 2 * PAD;
            count += 1;
            if (len < 2 * HB_TAPS) break;
            len = (len + 1) / 2;
        }
        const store = try allocator.alloc(f32, total);
        errdefer allocator.free(store);
        @memset(store, 0.0);
        const self = try allocator.create(Sample);
        self.* = .{
            .rate = @floatFromInt(rate),
            .frames = samples.len,
            .levels = undefined,
            .lengths = lengths,
            .level_count = count,
            .store = store,
        };
        var at: usize = 0;
        for (0..count) |k| {
            self.levels[k] = store[at .. at + lengths[k] + 2 * PAD];
            at += lengths[k] + 2 * PAD;
        }
        @memcpy(self.levels[0][PAD .. PAD + samples.len], samples);
        const hb = half_band();
        for (1..count) |k| {
            const from = self.levels[k - 1];
            const from_len = lengths[k - 1];
            const to = self.levels[k][PAD..];
            // Centered: sample i of this level is at sample 2i of the one
            // before, so every level keeps the same time.
            for (0..lengths[k]) |i| {
                var acc: f64 = 0.0;
                const center: isize = @intCast(2 * i);
                for (hb, 0..) |h, m| {
                    if (h == 0.0) continue;
                    const idx = center + @as(isize, @intCast(m)) - @as(isize, @intCast(HB_CENTER));
                    if (idx < 0 or idx >= @as(isize, @intCast(from_len))) continue;
                    acc += h * from[PAD + @as(usize, @intCast(idx))];
                }
                to[i] = @floatCast(acc);
            }
        }
        return self;
    }

    pub fn destroy(allocator: std.mem.Allocator, self: *Sample) void {
        allocator.free(self.store);
        allocator.destroy(self);
    }

    /// The band-limited reconstruction of level `k` at `pos` (its own
    /// samples) with kernel `kernel`.
    inline fn read(self: *const Sample, k: usize, kernel: *const Kernel, pos: f64) f32 {
        const n0f = @floor(pos);
        const len: f64 = @floatFromInt(self.lengths[k]);
        // Beyond the silence on either side there is nothing to hear.
        if (n0f < -@as(f64, @floatFromInt(PAD - MAX_HALF)) or n0f > len + @as(f64, @floatFromInt(PAD - MAX_HALF - 8))) return 0.0;
        const frac = pos - n0f;
        const phase = frac * @as(f64, @floatFromInt(PHASES));
        const ip: usize = @min(PHASES - 1, @as(usize, @intFromFloat(phase)));
        const t: f32 = @floatCast(phase - @as(f64, @floatFromInt(ip)));
        const taps = kernel.taps;
        const row0 = kernel.rows[ip * taps ..][0..taps];
        const row1 = kernel.rows[(ip + 1) * taps ..][0..taps];
        const start: usize = @intCast(@as(isize, @intFromFloat(n0f)) + @as(isize, @intCast(PAD)) - @as(isize, @intCast(taps / 2 - 1)));
        const x = self.levels[k][start..][0..taps];
        var acc0: V = @splat(0.0);
        var acc1: V = @splat(0.0);
        var j: usize = 0;
        while (j < taps) : (j += 8) {
            const xv: V = x[j..][0..8].*;
            acc0 = @mulAdd(V, row0[j..][0..8].*, xv, acc0);
            acc1 = @mulAdd(V, row1[j..][0..8].*, xv, acc1);
        }
        const a = @reduce(.Add, acc0);
        const b = @reduce(.Add, acc1);
        return a + t * (b - a);
    }
};

var hb_coefs: [HB_TAPS]f64 = undefined;
var hb_ready = false;

/// The half-band filter, made with the kernels (under their lock).
fn half_band() *const [HB_TAPS]f64 {
    if (!hb_ready) {
        kernels_lock.lock();
        defer kernels_lock.unlock();
        if (!hb_ready) {
            var sum: f64 = 0.0;
            for (&hb_coefs, 0..) |*h, m| {
                const u = @as(f64, @floatFromInt(m)) - @as(f64, @floatFromInt(HB_CENTER));
                const w = u / @as(f64, @floatFromInt(HB_CENTER + 1));
                const window = bessel_i0(KAISER_BETA * @sqrt(@max(0.0, 1.0 - w * w))) / bessel_i0(KAISER_BETA);
                const x = 0.5 * u;
                const sinc = if (@abs(x) < 1e-12) 1.0 else @sin(std.math.pi * x) / (std.math.pi * x);
                // Every second tap away from the center is zero by itself.
                h.* = 0.5 * sinc * window;
                sum += h.*;
            }
            for (&hb_coefs) |*h| h.* /= sum;
            hb_ready = true;
        }
    }
    return &hb_coefs;
}

// ── Playing it ────────────────────────────────────────────────────────

/// Where a note is in the file, its own.
pub const Voice = struct {
    pos: f64 = 0.0,
    forward: bool = true,
    /// Gone past the end of a file played once.
    done: bool = true,
    /// Has come round its loop at least once.
    looped: bool = false,
    /// The loop it is in: the controls' own once it can take them over (`turn_to`).
    round: Round = .{},
    /// Samples it still fades out from the place it was called back from,
    /// that place, and whether it is read backwards there.
    leaving: u16 = 0,
    left_back: bool = false,
    left: f64 = 0.0,

    pub fn start(self: *Voice, sample: ?*const Sample, settings: Settings) void {
        self.* = .{ .done = sample == null, .round = .of(settings) };
        if (sample) |s| self.pos = settings.start * @as(f64, @floatFromInt(s.frames));
    }
};

/// The controls of the engine for one oscillator, as fractions of the file
/// where they are places in it.
pub const Settings = struct {
    /// The key the file sounds at as it is (MIDI note).
    root: f32 = 60.0,
    start: f64 = 0.0,
    loop: Loop = .off,
    loop_start: f64 = 0.0,
    loop_end: f64 = 1.0,
    /// The crossfade at the loop point, a share of the loop (0 to 0.5).
    xfade: f64 = 0.0,
};

/// The controls that make the loop.
pub const Round = struct {
    loop: Loop = .off,
    start: f64 = 0.0,
    end: f64 = 0.0,
    xfade: f64 = 0.0,

    fn of(settings: Settings) Round {
        return .{ .loop = settings.loop, .start = settings.loop_start, .end = settings.loop_end, .xfade = settings.xfade };
    }
};

/// The samples a note is faded over when its loop's end is moved to before it.
const JUMP: u16 = 512;

/// The loop in samples of the file, made safe: at least MIN_LOOP long,
/// inside the file, the crossfade no longer than there is room for.
const Places = struct {
    start: f64,
    end: f64,
    length: f64,
    fade: f64,
    /// The fade blends with what lies before the loop's start (else after
    /// its end).
    fade_before: bool,

    /// Whether a note at `p` is in the crossfade, where two places are heard.
    inline fn mixes(self: *const Places, round: Round, looped: bool, p: f64) bool {
        if (round.loop != .forward or self.fade <= 0.0) return false;
        if (self.fade_before) return p >= self.end - self.fade and p < self.end;
        return looped and p >= self.start and p < self.start + self.fade;
    }
};

const MIN_LOOP: f64 = 16.0;

fn places_of(sample: *const Sample, round: Round) Places {
    const frames: f64 = @floatFromInt(sample.frames);
    var a = std.math.clamp(round.start, 0.0, 1.0) * frames;
    var b = std.math.clamp(round.end, 0.0, 1.0) * frames;
    if (b < a) std.mem.swap(f64, &a, &b);
    if (b - a < MIN_LOOP) {
        b = @min(frames, a + MIN_LOOP);
        a = @max(0.0, b - MIN_LOOP);
    }
    const length = b - a;
    const wanted = std.math.clamp(round.xfade, 0.0, 0.5) * length;
    const before = @min(wanted, a);
    const after = @min(wanted, frames - b);
    return .{
        .start = a,
        .end = b,
        .length = length,
        .fade = @max(before, after),
        .fade_before = before >= after,
    };
}

/// The voice takes over the loop the controls ask for, if that makes no step
/// where it stands; whether it did. `came_round`: it has come to the end of
/// its loop with this sample and is not kept waiting any longer. A loop of a
/// few samples may be met in its crossfade every time, and one within the
/// crossfade of the next would never leave it.
fn turn_to(voice: *Voice, places: *Places, sample: *const Sample, wanted: Round, step: f64, came_round: bool) bool {
    if (voice.leaving > 0) return false;
    const p = voice.pos;
    if (!came_round and places.mixes(voice.round, voice.looped, p)) return false;
    const next = places_of(sample, wanted);
    // The end of what is heard of the loop as it is in the file.
    const plain_end = if (next.fade_before) next.end - next.fade else next.end;
    if (wanted.loop == .forward and p >= plain_end) {
        if (p < next.end and !came_round) return false;
        // Back by whole loops: at least `fade` before the loop's start, inside the file.
        voice.pos = p - next.length * @max(1.0, @ceil((p - plain_end + 1e-9) / next.length));
        voice.left = p;
        voice.leaving = JUMP;
        // The file may end before the fade does: then back from here.
        voice.left_back = !voice.forward or p + step * @as(f64, JUMP) >= @as(f64, @floatFromInt(sample.frames));
    }
    if (wanted.loop != .pingpong) voice.forward = true;
    voice.looped = false;
    voice.round = wanted;
    places.* = next;
    return true;
}

/// The rising half of a crossfade at `g` (0 to 1): sin², so the two halves
/// sum to one (a loop is crossfaded between two places of the same sound,
/// which are alike: equal power would lift them by up to 3 dB in the middle)
/// and both start and end without a kink.
inline fn fade_in(g: f32) f32 {
    const s = @sin(g * std.math.pi / 2.0);
    return s * s;
}

/// The level and kernel for steps up to `step` (samples of the file per
/// output sample).
const Reading = struct { level: usize, kernel: *const Kernel, scale: f64 };

fn reading_for(sample: *const Sample, step: f64) Reading {
    if (step <= 1.0) return .{ .level = 0, .kernel = &kernels[0], .scale = 1.0 };
    var k: usize = @intFromFloat(@floor(std.math.log2(step)));
    k = @min(k, sample.level_count - 1);
    const scale = std.math.pow(f64, 2.0, -@as(f64, @floatFromInt(k)));
    const s = step * scale;
    const q_f = @ceil(std.math.log2(@max(1.0, s)) * @as(f64, @floatFromInt(STRETCHES)) - 1e-9);
    const q: usize = @intFromFloat(std.math.clamp(q_f, 0.0, @as(f64, @floatFromInt(STRETCHES))));
    return .{ .level = k, .kernel = &kernels[q], .scale = scale };
}

/// The step through the file for a note whose oscillator runs at `inc`
/// cycles per output sample, at `engine_rate`.
pub fn step_for(sample: *const Sample, settings: Settings, inc: f32, engine_rate: f32) f64 {
    const root_hz = 440.0 * std.math.pow(f64, 2.0, (@as(f64, settings.root) - 69.0) / 12.0);
    const note_hz = @as(f64, inc) * @as(f64, engine_rate);
    return note_hz / root_hz * @as(f64, sample.rate) / @as(f64, engine_rate);
}

/// A block of the note into `out`: `step` samples of the file per output
/// sample, times `pitch` sample by sample where it moves.
pub fn render(voice: *Voice, sample: *const Sample, settings: Settings, step: f64, pitch: ?[]const f32, out: []f32) void {
    if (voice.done) {
        @memset(out, 0.0);
        return;
    }
    var most: f64 = step;
    if (pitch) |p| {
        var top: f32 = 0.0;
        for (p[0..out.len]) |v| top = @max(top, v);
        most = step * @as(f64, top);
    }
    const how = reading_for(sample, most);
    const wanted = Round.of(settings);
    var waits = !std.meta.eql(voice.round, wanted);
    var places = places_of(sample, voice.round);
    const frames: f64 = @floatFromInt(sample.frames);
    for (out, 0..) |*o, i| {
        if (voice.done) {
            o.* = 0.0;
            continue;
        }
        if (waits and turn_to(voice, &places, sample, wanted, most, false)) waits = false;
        const p = voice.pos;
        var y = sample.read(how.level, how.kernel, p * how.scale);
        if (places.mixes(voice.round, voice.looped, p)) {
            // The place a loop further back, or on, and how much of it.
            const other = sample.read(how.level, how.kernel, (if (places.fade_before) p - places.length else p + places.length) * how.scale);
            const in_gain = fade_in(@floatCast((p - if (places.fade_before) places.end - places.fade else places.start) / places.fade));
            y = if (places.fade_before) y * (1.0 - in_gain) + other * in_gain else y * in_gain + other * (1.0 - in_gain);
        }
        const d = if (pitch) |pr| step * @as(f64, pr[i]) else step;
        if (voice.leaving > 0) {
            const old = sample.read(how.level, how.kernel, voice.left * how.scale);
            const gain = fade_in(@as(f32, @floatFromInt(voice.leaving)) / @as(f32, JUMP));
            y = y * (1.0 - gain) + old * gain;
            voice.left = if (voice.left_back) voice.left - d else voice.left + d;
            voice.leaving -= 1;
        }
        o.* = y;
        var next = if (voice.forward) p + d else p - d;
        var came_round = false;
        switch (voice.round.loop) {
            .off => if (next >= frames) {
                voice.done = true;
            },
            .forward => if (p < places.end and next >= places.end) {
                came_round = waits and voice.leaving == 0;
                // A crossfade that comes after the jump begins with what lies
                // behind the end: a voice that turns to another loop here
                // does so from there.
                if (!came_round or places.fade_before or next >= frames) {
                    next -= places.length * @ceil((next - places.end + 1e-12) / places.length);
                    voice.looped = true;
                }
            },
            .pingpong => {
                came_round = waits and voice.leaving == 0 and if (voice.forward) next >= places.end else next < places.start;
                // Behind an end that was moved it turns where it stands.
                if (voice.forward and next >= places.end) {
                    next = if (p < places.end) @max(places.start, 2.0 * places.end - next) else p - d;
                    voice.forward = false;
                } else if (!voice.forward and next < places.start) {
                    next = if (p >= places.start) @min(places.end, 2.0 * places.start - next) else p + d;
                    voice.forward = true;
                }
            },
        }
        if (voice.round.loop != .off and next >= frames) voice.done = true;
        voice.pos = next;
        if (came_round and turn_to(voice, &places, sample, wanted, most, true)) waits = false;
    }
}

// ── Tests ─────────────────────────────────────────────────────────────

const testing = std.testing;

fn sine_file(allocator: std.mem.Allocator, len: usize, cycles_per_sample: f64) ![]f32 {
    const out = try allocator.alloc(f32, len);
    for (out, 0..) |*v, i| v.* = @floatCast(@sin(2.0 * std.math.pi * cycles_per_sample * @as(f64, @floatFromInt(i))));
    return out;
}

/// The level (dB re its strongest) of everything in `x` but the sine at
/// `f` (cycles per sample), fitted and taken out by least squares over a
/// Blackman-Harris window. Small: the reading is clean.
fn residue_db(x: []const f32, f: f64) f64 {
    var ss: f64 = 0;
    var sc: f64 = 0;
    var cc: f64 = 0;
    var xs: f64 = 0;
    var xc: f64 = 0;
    const n: f64 = @floatFromInt(x.len);
    for (x, 0..) |v, i| {
        const t = @as(f64, @floatFromInt(i));
        const w = 0.35875 - 0.48829 * @cos(2 * std.math.pi * t / n) + 0.14128 * @cos(4 * std.math.pi * t / n) - 0.01168 * @cos(6 * std.math.pi * t / n);
        const s = @sin(2 * std.math.pi * f * t);
        const c = @cos(2 * std.math.pi * f * t);
        ss += w * s * s;
        sc += w * s * c;
        cc += w * c * c;
        xs += w * v * s;
        xc += w * v * c;
    }
    const det = ss * cc - sc * sc;
    const a = (xs * cc - xc * sc) / det;
    const b = (xc * ss - xs * sc) / det;
    var rest: f64 = 0;
    var sig: f64 = 0;
    for (x, 0..) |v, i| {
        const t = @as(f64, @floatFromInt(i));
        const w = 0.35875 - 0.48829 * @cos(2 * std.math.pi * t / n) + 0.14128 * @cos(4 * std.math.pi * t / n) - 0.01168 * @cos(6 * std.math.pi * t / n);
        const fit = a * @sin(2 * std.math.pi * f * t) + b * @cos(2 * std.math.pi * f * t);
        rest += w * (v - fit) * (v - fit);
        sig += w * fit * fit;
    }
    return 10.0 * std.math.log10(rest / sig);
}

test "sampler: a sine read at a step of one comes out as it went in" {
    const a = testing.allocator;
    const file = try sine_file(a, 20_000, 0.0123);
    defer a.free(file);
    const s = try Sample.build(a, file, 48_000);
    defer Sample.destroy(a, s);
    var v = Voice{};
    v.start(s, .{});
    var out: [4096]f32 = undefined;
    render(&v, s, .{}, 1.0, null, &out);
    var worst: f32 = 0;
    for (out[100..], file[100..4096]) |y, x| worst = @max(worst, @abs(y - x));
    try testing.expect(worst < 2e-5);
}

test "sampler: a sine played at other pitches is the sine at that pitch and nothing else (-90 dB)" {
    // The arithmetic of the kernel and the levels: at a step r a sine of f
    // becomes a sine of r·f; what is not that sine (images, folded content,
    // the interpolation between table rows) stays under -90 dB while r·f
    // is in the passband (below 0.41).
    const a = testing.allocator;
    const f_file: f64 = 0.031;
    const file = try sine_file(a, 1 << 18, f_file);
    defer a.free(file);
    const s = try Sample.build(a, file, 48_000);
    defer Sample.destroy(a, s);
    var out: [16384]f32 = undefined;
    const steps = [_]f64{ 0.5, 0.7491, 1.0, 1.2345, 1.98, 2.0, 3.3, 5.77, 9.1 };
    for (steps) |r| {
        var v = Voice{};
        v.start(s, .{});
        v.pos = 512.0;
        render(&v, s, .{}, r, null, &out);
        const db = residue_db(&out, f_file * r);
        std.debug.print("\n  step {d:.4}: residue {d:.1} dB", .{ r, db });
        try testing.expect(db < -90.0);
    }
}

test "sampler: content above the output's half rate is gone before it can fold back" {
    // A sine at 0.3 of the file's rate played two and a half times faster
    // would sound at 0.75 and fold to 0.25: it has to be gone (-90 dB of the
    // file's level).
    const a = testing.allocator;
    const file = try sine_file(a, 1 << 16, 0.3);
    defer a.free(file);
    const s = try Sample.build(a, file, 48_000);
    defer Sample.destroy(a, s);
    for ([_]f64{ 1.7, 2.5, 4.3 }) |r| {
        var v = Voice{};
        v.start(s, .{});
        v.pos = 512.0;
        var out: [8192]f32 = undefined;
        render(&v, s, .{}, r, null, &out);
        var peak: f32 = 0;
        for (out) |y| peak = @max(peak, @abs(y));
        const db = 20.0 * std.math.log10(@max(peak, 1e-20));
        std.debug.print("\n  step {d:.1}: what folds back {d:.1} dB", .{ r, db });
        try testing.expect(db < -90.0);
    }
}

test "sampler: once to the end and then silence, a loop forward and back and forth stay inside" {
    const a = testing.allocator;
    const file = try sine_file(a, 4000, 0.01);
    defer a.free(file);
    const s = try Sample.build(a, file, 44_100);
    defer Sample.destroy(a, s);
    var out: [8192]f32 = undefined;
    // Once: silence from the end on.
    var v = Voice{};
    v.start(s, .{});
    render(&v, s, .{}, 1.0, null, &out);
    try testing.expect(v.done);
    for (out[4001..]) |y| try testing.expectEqual(@as(f32, 0.0), y);
    // Forward: round and round between the loop points, never done.
    const fwd = Settings{ .loop = .forward, .loop_start = 0.25, .loop_end = 0.75 };
    v.start(s, fwd);
    for (0..10) |_| {
        render(&v, s, fwd, 1.37, null, &out);
        try testing.expect(!v.done);
        try testing.expect(v.pos >= 0.0 and v.pos < 3000.0);
    }
    // Back and forth: inside the loop once it is reached.
    const pp = Settings{ .loop = .pingpong, .loop_start = 0.25, .loop_end = 0.75 };
    v.start(s, pp);
    var turned = false;
    for (0..10) |_| {
        render(&v, s, pp, 0.9, null, &out);
        if (!v.forward) turned = true;
        try testing.expect(v.pos >= 1000.0 and v.pos <= 3000.0 or v.pos < 1000.0 and !turned);
    }
    try testing.expect(turned);
}

test "sampler: back and forth plays what lies before the loop first" {
    const a = testing.allocator;
    const file = try sine_file(a, 4000, 0.01);
    defer a.free(file);
    const s = try Sample.build(a, file, 48_000);
    defer Sample.destroy(a, s);
    const set = Settings{ .loop = .pingpong, .loop_start = 0.25, .loop_end = 0.75 };
    var v = Voice{};
    v.start(s, set);
    var out: [900]f32 = undefined;
    render(&v, s, set, 1.0, null, &out);
    std.debug.print("\n  after 900 samples at {d:.1} of the file, the loop begins at 1000\n", .{v.pos});
    try testing.expectApproxEqAbs(@as(f64, 900.0), v.pos, 1e-6);
}

test "sampler: another kind of loop chosen while the note runs backwards goes on inside the file" {
    const a = testing.allocator;
    const file = try sine_file(a, 4000, 0.01);
    defer a.free(file);
    const s = try Sample.build(a, file, 48_000);
    defer Sample.destroy(a, s);
    var set = Settings{ .loop = .pingpong, .loop_start = 0.25, .loop_end = 0.75 };
    var out: [128]f32 = undefined;
    for ([_]Loop{ .off, .forward }) |then| {
        var v = Voice{};
        set.loop = .pingpong;
        v.start(s, set);
        while (v.forward) render(&v, s, set, 1.0, null, &out);
        set.loop = then;
        for (0..100) |_| {
            render(&v, s, set, 1.0, null, &out);
            if (v.done) break;
            if (v.pos < 0.0) break;
        }
        std.debug.print("\n  back and forth, then {s}: at {d:.1} of the file, over: {}\n", .{ @tagName(then), v.pos, v.done });
        try testing.expect(v.pos >= 0.0);
        try testing.expectEqual(then == .off, v.done);
    }
}

test "sampler: a loop's end moved to before the note calls it back into the loop" {
    // It ran on to the end of the file and was silent from there.
    const a = testing.allocator;
    const file = try sine_file(a, 40_000, 0.01);
    defer a.free(file);
    const s = try Sample.build(a, file, 48_000);
    defer Sample.destroy(a, s);
    var out: [128]f32 = undefined;
    for ([_]Loop{ .forward, .pingpong }) |loop| {
        var set = Settings{ .loop = loop, .loop_start = 0.25, .loop_end = 0.75 };
        var v = Voice{};
        v.start(s, set);
        while (v.pos < 25_000.0) render(&v, s, set, 1.0, null, &out);
        set.loop_end = 0.5;
        for (0..400) |_| render(&v, s, set, 1.0, null, &out);
        std.debug.print("\n  {s}: at {d:.0} of the file, the loop from 10000 to 20000, over: {}\n", .{ @tagName(loop), v.pos, v.done });
        try testing.expect(!v.done and v.pos >= 10_000.0 and v.pos <= 20_000.0);
    }
}

test "sampler: a loop that lies within the crossfade of the one asked for does not keep the note" {
    const a = testing.allocator;
    const file = try sine_file(a, 40_000, 0.01);
    defer a.free(file);
    const s = try Sample.build(a, file, 48_000);
    defer Sample.destroy(a, s);
    var out: [128]f32 = undefined;
    for ([_]Loop{ .forward, .pingpong }) |loop| {
        const small = Settings{ .loop = loop, .loop_start = 0.3875, .loop_end = 0.4125 };
        const wanted = Settings{ .loop = .forward, .loop_start = 0.25, .loop_end = 0.5, .xfade = 0.5 };
        var v = Voice{};
        v.start(s, small);
        while (v.pos < 15_600.0) render(&v, s, small, 1.0, null, &out);
        var blocks: usize = 0;
        while (blocks < 1000 and !std.meta.eql(v.round, Round.of(wanted))) : (blocks += 1) render(&v, s, wanted, 1.0, null, &out);
        std.debug.print("\n  {s}: the loop asked for after {d} blocks\n", .{ @tagName(loop), blocks });
        try testing.expect(blocks < 20);
    }
}

test "sampler: whatever loop is asked for from block to block, the sound goes on without a step and stays in the file" {
    // One period in 48000 samples: turning round in it, crossfading and
    // going back all bend it by less than 1/1000 of its peak from sample to
    // sample; a mix or a place taken over at once steps out of that.
    const a = testing.allocator;
    const file = try sine_file(a, 96_000, 1.0 / 48_000.0);
    defer a.free(file);
    const s = try Sample.build(a, file, 48_000);
    defer Sample.destroy(a, s);
    var prng = std.Random.DefaultPrng.init(0x679);
    const random = prng.random();
    var out: [128]f32 = undefined;
    for ([_]f64{ 0.5, 1.0, 2.7 }) |step| {
        var v = Voice{};
        var set = Settings{ .loop = .forward, .loop_start = 0.2, .loop_end = 0.6, .xfade = 0.3 };
        v.start(s, set);
        var before: ?[2]f32 = null;
        var worst: f32 = 0.0;
        var turned: usize = 0;
        var last = set;
        var waited: usize = 0;
        var longest: usize = 0;
        for (0..60_000) |_| {
            if (random.uintLessThan(u8, 40) == 0) {
                last = set;
                // Room for a crossfade on either side; to the end of the file only now and then.
                set.loop_start = 0.1 + 0.6 * random.float(f64);
                set.loop_end = @min(0.9, set.loop_start + 0.1 + 0.5 * random.float(f64));
                set.xfade = 0.1 + 0.4 * random.float(f64);
                set.loop = if (random.uintLessThan(u8, 20) == 0) .off else if (random.boolean()) .forward else .pingpong;
                turned += 1;
            } else if (random.uintLessThan(u8, 80) == 0) set = last; // and back again, whatever has come of it
            render(&v, s, set, step, null, &out);
            waited = if (std.meta.eql(v.round, Round.of(set))) 0 else waited + 1;
            longest = @max(longest, waited);
            // Past the end of the file: the next note.
            if (v.done) {
                v.start(s, set);
                before = null;
                continue;
            }
            for (out) |x| {
                if (before) |b| worst = @max(worst, @abs(x - 2.0 * b[1] + b[0]));
                const one_back = if (before) |b| b[1] else x;
                before = .{ one_back, x };
            }
            try testing.expect(v.pos >= 0.0 and v.pos < 96_000.0);
        }
        std.debug.print("\n  step {d:.1}: {d} loops asked for, the sharpest bend {d:.6} of the peak, the longest wait {d} blocks\n", .{ step, turned, worst, longest });
        try testing.expect(worst < 1e-3);
        // No longer than the file lasts.
        try testing.expect(@as(f64, @floatFromInt(longest * out.len)) * step < 96_000.0);
    }
}

test "sampler: a loop over a whole number of periods with a crossfade runs on without a jump" {
    // A sine of period 100 looped from 1000 to 3000 (twenty periods): the
    // loop point is where the wave goes on as it was, so the output is the
    // sine, clean, across many rounds.
    const a = testing.allocator;
    const file = try sine_file(a, 4000, 0.01);
    defer a.free(file);
    const s = try Sample.build(a, file, 48_000);
    defer Sample.destroy(a, s);
    const set = Settings{ .loop = .forward, .loop_start = 0.25, .loop_end = 0.75, .xfade = 0.1 };
    var v = Voice{};
    v.start(s, set);
    var out: [16384]f32 = undefined;
    render(&v, s, set, 1.0, null, &out);
    const db = residue_db(out[4096..], 0.01);
    std.debug.print("\n  looped sine: residue {d:.1} dB", .{db});
    try testing.expect(db < -80.0);
}

fn bench_block_ns(step: f64) !u64 {
    const builtin = @import("builtin");
    const a = std.heap.page_allocator;
    const file = try sine_file(a, 1 << 20, 0.01);
    defer a.free(file);
    const s = try Sample.build(a, file, 48_000);
    defer Sample.destroy(a, s);
    var v = Voice{};
    const set = Settings{ .loop = .forward, .loop_start = 0.1, .loop_end = 0.9 };
    v.start(s, set);
    var out: [128]f32 = undefined;
    for (0..200) |_| render(&v, s, set, step, null, &out);
    const iterations: u64 = if (builtin.mode == .Debug) 200 else 20_000;
    var timer = try std.time.Timer.start();
    for (0..iterations) |_| {
        render(&v, s, set, step, null, &out);
        std.mem.doNotOptimizeAway(&out);
    }
    return timer.read() / iterations;
}

test "benchmark: sampler, one voice, a block at a step of one and at the widest kernel" {
    // The arithmetic: at a step up to one, 64 taps twice (two table rows)
    // a sample; at a step just under two (the widest kernel, 128 taps) twice
    // that. Every step above lands between those two on its level.
    const builtin = @import("builtin");
    const narrow = try bench_block_ns(0.9);
    const wide = try bench_block_ns(1.98);
    const budget: u64 = switch (builtin.mode) {
        .Debug => 2_000_000,
        .ReleaseSafe => 40_000,
        .ReleaseFast, .ReleaseSmall => 6_000,
    };
    std.debug.print("\n[#530] sampler: {d} ns/block at a step of 0.9, {d} ns at 1.98 (budget {d}, {s})\n", .{ narrow, wide, budget, @tagName(builtin.mode) });
    try testing.expect(narrow < budget and wide < budget);
}
