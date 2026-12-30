// ── Oscillator scopes (WP-540) ──────────────────────────────────────
//
// What each of the three oscillators of one voice plays, for the mini
// scopes of the UI. The UI had three scopes named OSC 1 to 3 that drew the
// master's waveform, shifted by 30 and 60 samples: the engine had nothing
// else to give them.
//
// As an oscilloscope takes a single shot: the one reader (the metering
// thread) asks for a capture (`want`); the audio thread then writes the
// three oscillators of the note played last into a ring each, before their
// level and pan and after their warps, sync and modulation, until each has
// as many samples as its view needs, and stops. The reader makes the views
// from the finished capture and asks for the next. Reader and writer never
// touch the ring at the same time, and without a reader (a plugin in a
// host, a measurement) nothing is written at all.
//
// Four periods of a low note take longer than a picture of a window that
// shows sixty a second. While one does (`live`), the voice shown is written
// block after block, and the reader works from the running ring: `claimed`
// says before a block how far it will write, `head` after it how far it has.
// A view whose samples were claimed again while it was made is thrown away,
// and the last one stays. Nobody waits for the other.
// (A view begins at a rise through zero, so a note under 60 Hz has a new one
// each period and not more.)
// Blocks do not come evenly: between two looks there may be less than a
// period of new sound, and the view would be the one before. So the reader
// stays a little behind the newest sample (LAG) and has the next period then.
//
// Writing every block cost one voice 3.3 % of its time, and 16 synced
// voices 5 %: the stores through the engine in the voice loop, and a ring
// of 96 KB whose lines had to be fetched again for every block.
//
// A view: two periods of an oscillator, begun where its wave rises through
// zero after its lowest point (found between two samples), as POINTS
// values. The same place of the wave every time: the picture stands still.

const std = @import("std");
const builtin = @import("builtin");

/// The oscillators of a voice.
pub const OSC_COUNT: usize = 3;
/// The samples kept of each oscillator: two periods of the lowest note and
/// what it takes to find where they begin.
pub const RING: usize = 8192;
const RING_MASK: u32 = RING - 1;
/// The values of a view: what the UI is sent of one oscillator.
pub const POINTS: usize = 128;
/// The periods a view shows.
pub const PERIODS_SHOWN: f32 = 2.0;
/// The samples a view shows of an oscillator without a period (noise).
pub const SPAN_WITHOUT_PERIOD: f32 = 512.0;
/// How far a live view lies behind the newest sample at most: 21 ms at 48 kHz,
/// a little more than from one look to the next.
const LAG: u32 = 1024;
/// What the ring keeps free of a view for the blocks written while it is made.
const LAG_SPARE: u32 = 1024;
/// The age of no note: any note is newer (the voice manager's ages fall).
pub const NO_TAP: u32 = std.math.maxInt(u32);
/// All three oscillators written.
const ALL_WRITTEN: u8 = (1 << OSC_COUNT) - 1;

comptime {
    std.debug.assert(std.math.isPowerOfTwo(RING));
}

/// What a view of an oscillator with this period takes of the ring.
const Reach = struct {
    /// Samples searched for the lowest point (a period).
    search_n: u32,
    /// Samples shown.
    span: f32,
    /// Samples behind the end of a capture the view begins at.
    total: u32,
};

fn reach_of(period: f32) Reach {
    if (!(period >= 2.0)) {
        const span: u32 = @intFromFloat(SPAN_WITHOUT_PERIOD);
        return .{ .search_n = 0, .span = SPAN_WITHOUT_PERIOD, .total = span + 1 };
    }
    // A period to find the lowest point in, at most a period more to the
    // rise through zero after it, and the span shown.
    const search: f32 = @min(period, @as(f32, RING / 4));
    const span: f32 = @min(PERIODS_SHOWN * period, @as(f32, RING) - 2.0 * search - 2.0);
    const search_n: u32 = @intFromFloat(@ceil(search));
    return .{ .search_n = search_n, .span = span, .total = @as(u32, @intFromFloat(@ceil(span))) + 2 * search_n + 1 };
}

pub const OscScope = struct {
    ring: [OSC_COUNT][RING]f32 = [_][RING]f32{[_]f32{0.0} ** RING} ** OSC_COUNT,
    /// Where the capture ends (the samples written so far).
    head: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    /// The period of each oscillator in samples (the bits of an f32); 0 for
    /// one that has none, or that does not play.
    period_bits: [OSC_COUNT]std.atomic.Value(u32) = [_]std.atomic.Value(u32){std.atomic.Value(u32).init(0)} ** OSC_COUNT,
    /// From where on each oscillator's ring is the oscillator of the note
    /// shown, in this capture: before it lies another note, or nothing.
    valid_from: [OSC_COUNT]std.atomic.Value(u32) = [_]std.atomic.Value(u32){std.atomic.Value(u32).init(0)} ** OSC_COUNT,
    /// The engine is at rest: no block is written, and the views are silence.
    resting: std.atomic.Value(bool) = std.atomic.Value(bool).init(true),
    /// The reader asks for a capture; the audio thread clears it when the
    /// capture has what the views need.
    want: std.atomic.Value(bool) = std.atomic.Value(bool).init(true),
    /// The reader makes its views from the running ring (`set_live`).
    live: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    /// How far the block being written reaches; `head` between two blocks.
    claimed: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),

    // The reader's.
    /// Tests: what the audio thread does while a view is between its first two looks at the ring.
    test_between: if (builtin.is_test) ?*const fn (*OscScope) void else void = if (builtin.is_test) null else {},
    /// Where in the ring the last live view of each oscillator was looked for.
    shown_from: [OSC_COUNT]u32 = [_]u32{0} ** OSC_COUNT,
    /// The views of the last finished capture.
    shown: [OSC_COUNT][POINTS]f32 = [_][POINTS]f32{[_]f32{0.0} ** POINTS} ** OSC_COUNT,

    // The audio thread's.
    /// The age of the note whose voice is shown (a newer note has a smaller
    /// age); NO_TAP for none.
    tap_age: u32 = NO_TAP,
    at_rest: bool = true,
    /// Whether this block is written.
    capturing: bool = false,
    /// The oscillators written in this block (a bit each).
    written: u8 = 0,
    block_at: u32 = 0,
    block_len: u32 = 0,
    /// `valid_from` and the periods, as this thread last set them.
    own_from: [OSC_COUNT]u32 = [_]u32{0} ** OSC_COUNT,
    periods: [OSC_COUNT]f32 = [_]f32{0.0} ** OSC_COUNT,

    /// On the zero pages of a new engine (Engine.create), the defaults of
    /// the fields are not there: what does not begin at zero. (Without it
    /// the first capture waits for the reader's first frame.)
    pub fn init_on_zero(self: *OscScope) void {
        self.tap_age = NO_TAP;
        self.at_rest = true;
        self.resting.store(true, .release);
        self.want.store(true, .release);
    }

    /// Before the voices of a block: whether it is written (a capture runs).
    /// When it is, `follow` names the note before the voices write.
    pub inline fn begin_block(self: *OscScope, frames: usize) bool {
        if (self.at_rest) {
            self.at_rest = false;
            self.resting.store(false, .release);
        }
        self.written = 0;
        const was = self.capturing;
        self.capturing = self.want.load(.acquire) or self.live.load(.acquire);
        if (!self.capturing) return false;
        self.block_at = self.head.load(.monotonic);
        self.block_len = @intCast(@min(frames, RING));
        // An exchange, not a store: the samples must not be written before it.
        _ = self.claimed.swap(self.block_at +% self.block_len, .acq_rel);
        // A new capture: nothing written before it is shown in it.
        if (!was) self.own_from_here();
        return true;
    }

    noinline fn own_from_here(self: *OscScope) void {
        for (&self.own_from, &self.valid_from, &self.periods, &self.period_bits) |*own, *from, *period, *bits| {
            own.* = self.block_at;
            from.store(self.block_at, .release);
            period.* = 0.0;
            bits.store(0, .release);
        }
    }

    /// In a block that is written: the age of the newest note that sounds
    /// (NO_TAP for none). Another note than so far (a newer one, or an older
    /// one when the newest has ended): the capture begins again with it.
    pub inline fn follow(self: *OscScope, age: u32) void {
        if (age == self.tap_age) return;
        self.tap_age = age;
        self.own_from_here();
    }

    /// The block of one oscillator of the note followed.
    pub inline fn put_block(self: *OscScope, osc: usize, samples: []const f32) void {
        const n: u32 = @intCast(@min(samples.len, self.block_len));
        const at = self.block_at & RING_MASK;
        // Up to the ring's end, and the rest from its start.
        const first = @min(n, @as(u32, RING) - at);
        @memcpy(self.ring[osc][at..][0..first], samples[0..first]);
        @memcpy(self.ring[osc][0 .. n - first], samples[first..n]);
        self.written |= @as(u8, 1) << @intCast(osc);
    }

    /// The pitch of an oscillator of the note followed, as the phase it
    /// gains a sample (cycles); 0 for one without a pitch.
    pub inline fn set_pitch(self: *OscScope, osc: usize, phase_inc: f32) void {
        const period: f32 = if (phase_inc > 0.0) 1.0 / phase_inc else 0.0;
        self.periods[osc] = period;
        self.period_bits[osc].store(@bitCast(period), .release);
    }

    /// After the voices of a block. An oscillator not written is silent:
    /// its ring is its own only after this block. The capture ends when
    /// every oscillator has what its view needs (with no note at once).
    pub inline fn end_block(self: *OscScope) void {
        if (!self.capturing) return;
        const end = self.block_at +% self.block_len;
        var done = true;
        for (&self.own_from, &self.valid_from, self.periods, 0..) |*own, *from, period, osc| {
            if (self.written & (@as(u8, 1) << @intCast(osc)) == 0) {
                own.* = end;
                from.store(end, .release);
            } else if (end -% own.* < reach_of(period).total) {
                done = false;
            }
        }
        self.head.store(end, .release);
        if (done) self.want.store(false, .release);
    }

    /// A block at rest: the engine renders no voices, and nothing is written.
    pub inline fn rest(self: *OscScope) void {
        if (self.at_rest) return;
        self.at_rest = true;
        self.tap_age = NO_TAP;
        self.capturing = false;
        self.resting.store(true, .release);
    }

    /// For the one reader: the views of the last finished capture. When a
    /// capture has finished since, the views are made from it first, and
    /// the next one is asked for.
    pub fn views(self: *OscScope, out: *[OSC_COUNT][POINTS]f32) void {
        if (self.resting.load(.acquire)) {
            for (&self.shown) |*v| @memset(v, 0.0);
        } else if (self.live.load(.monotonic)) {
            for (&self.shown, 0..) |*v, osc| self.live_view(osc, v);
        } else if (!self.want.load(.acquire)) {
            for (&self.shown, 0..) |*v, osc| self.view(osc, v);
            self.want.store(true, .release);
        }
        out.* = self.shown;
    }

    /// The one reader: whether it shows the views as fast as they change.
    pub fn set_live(self: *OscScope, on: bool) void {
        if (self.live.load(.monotonic) != on) self.live.store(on, .release);
    }

    /// Where a view lies in the running ring.
    const Place = struct { from: u32, valid_from: u32, reach: Reach };

    /// The view of oscillator `osc` from the running ring into `out`. It
    /// stays as it is while the note has not played long enough for a view
    /// of its own, and when the audio thread overtook this one.
    fn live_view(self: *OscScope, osc: usize, out: *[POINTS]f32) void {
        const claimed = self.claimed.load(.acquire);
        // Where the note begins before where the ring ends: were it read after
        // it, a note begun between the two would lie behind the end.
        const valid_from = self.valid_from[osc].load(.acquire);
        if (builtin.is_test) if (self.test_between) |do| do(self);
        const head = self.head.load(.acquire);
        const period: f32 = @bitCast(self.period_bits[osc].load(.acquire));
        if (head == valid_from) {
            // Nothing of it before the block's end: the oscillator is silent, or a block of a new note is on its way.
            if (claimed == head and self.claimed_now() == head) @memset(out, 0.0);
            return;
        }
        // Its beginning lies behind the head: `end_block` says so of a silent
        // oscillator before it moves the head there. The view stays as it is.
        if (valid_from -% head <= RING) return;
        const reach = reach_of(period);
        if (head -% valid_from < reach.total) return;
        const newest = head -% reach.total;
        const place = Place{ .from = newest -% self.lag_of(osc, newest, valid_from, reach), .valid_from = valid_from, .reach = reach };
        var made: [POINTS]f32 = undefined;
        self.draw(osc, place.from, reach, &made);
        if (!self.holds(osc, place)) return;
        out.* = made;
        self.shown_from[osc] = place.from;
    }

    /// How far before `newest`, the last place a view fits, the next one is
    /// looked for: LAG, or as much less as it takes to be a period on from the
    /// last. Never before the note, nor where the next blocks go.
    fn lag_of(self: *const OscScope, osc: usize, newest: u32, valid_from: u32, reach: Reach) u32 {
        const most = @min(LAG, newest -% valid_from, (RING - LAG_SPARE) -| reach.total);
        const period = if (reach.search_n > 0) reach.search_n else @as(u32, @intFromFloat(SPAN_WITHOUT_PERIOD)) / 4;
        // Negative where a deeper pitch has moved `newest` back.
        const since: i32 = @bitCast(newest -% self.shown_from[osc]);
        return @min(most, @as(u32, @intCast(@max(since, 0))) -| period);
    }

    /// After a view was made at `place`: none of its samples was written
    /// over meanwhile, and they are all of the note it was begun with.
    fn holds(self: *OscScope, osc: usize, place: Place) bool {
        return self.claimed_now() -% place.from <= RING and self.valid_from[osc].load(.acquire) == place.valid_from;
    }

    /// `claimed`, read after everything read before it (an exchange that
    /// changes nothing: a load alone may be done earlier).
    fn claimed_now(self: *OscScope) u32 {
        return self.claimed.fetchOr(0, .acq_rel);
    }

    /// The view of oscillator `osc` in the finished capture: PERIODS_SHOWN
    /// periods (or, without a period, the last SPAN_WITHOUT_PERIOD samples)
    /// as POINTS values; silence where they would reach before what is the
    /// oscillator's own.
    pub fn view(self: *const OscScope, osc: usize, out: *[POINTS]f32) void {
        if (self.resting.load(.acquire)) return @memset(out, 0.0);
        const head = self.head.load(.acquire);
        const period: f32 = @bitCast(self.period_bits[osc].load(.acquire));
        const own = head -% self.valid_from[osc].load(.acquire);
        const reach = reach_of(period);
        if (own < reach.total) return @memset(out, 0.0);
        self.draw(osc, head -% reach.total, reach, out);
    }

    /// The view that lies in the ring from `from` on.
    fn draw(self: *const OscScope, osc: usize, from: u32, reach: Reach, out: *[POINTS]f32) void {
        const ring = &self.ring[osc];
        if (reach.search_n == 0) return resample(ring, from, 0.0, reach.span, out);

        var lowest_at: u32 = 0;
        var lowest: f32 = std.math.inf(f32);
        for (0..reach.search_n) |i| {
            const s = ring[(from +% @as(u32, @intCast(i))) & RING_MASK];
            if (s < lowest) {
                lowest = s;
                lowest_at = @intCast(i);
            }
        }
        // The first rise through zero after the lowest point; a wave that
        // has none (it lies on one side of zero) begins at its lowest point.
        var start = lowest_at;
        // Where between two samples the wave is zero: begun at the sample
        // after it, the picture would stand a sample to and fro.
        var between: f32 = 0.0;
        for (0..reach.search_n) |i| {
            const at = from +% lowest_at +% @as(u32, @intCast(i));
            const below = ring[at & RING_MASK];
            const above = ring[(at +% 1) & RING_MASK];
            if (below < 0.0 and above >= 0.0) {
                start = lowest_at + @as(u32, @intCast(i));
                between = below / (below - above);
                break;
            }
        }
        resample(ring, from +% start, between, reach.span, out);
    }
};

/// `span` samples of `ring` from `from` + `between` on, as POINTS values
/// (straight lines between the samples).
fn resample(ring: *const [RING]f32, from: u32, between: f32, span: f32, out: *[POINTS]f32) void {
    const step = span / @as(f32, POINTS);
    for (out, 0..) |*o, i| {
        const pos = between + @as(f32, @floatFromInt(i)) * step;
        const whole: u32 = @intFromFloat(pos);
        const part = pos - @as(f32, @floatFromInt(whole));
        const a = ring[(from +% whole) & RING_MASK];
        const b = ring[(from +% whole +% 1) & RING_MASK];
        o.* = a + (b - a) * part;
    }
}

// ── Tests ───────────────────────────────────────────────────────────

const testing = std.testing;

/// Blocks of `frames` of a voice with the note `age`, as the engine writes
/// them: sines of the periods given (0: an oscillator that does not play).
fn play(scope: *OscScope, age: u32, periods: [OSC_COUNT]f32, n: *u32, blocks: usize, frames: usize) void {
    for (0..blocks) |_| {
        if (scope.begin_block(frames)) {
            scope.follow(age);
            for (0..OSC_COUNT) |osc| {
                if (periods[osc] == 0.0) continue;
                scope.set_pitch(osc, 1.0 / periods[osc]);
                var block: [128]f32 = undefined;
                for (block[0..frames], 0..) |*b, i| {
                    b.* = @sin(2.0 * std.math.pi * @as(f32, @floatFromInt(n.* + @as(u32, @intCast(i)))) / periods[osc]);
                }
                scope.put_block(osc, block[0..frames]);
            }
        }
        scope.end_block();
        n.* += @intCast(frames);
    }
}

/// What the reader sees after `blocks` more blocks.
fn look(scope: *OscScope, age: u32, periods: [OSC_COUNT]f32, n: *u32, blocks: usize) [OSC_COUNT][POINTS]f32 {
    var out: [OSC_COUNT][POINTS]f32 = undefined;
    scope.views(&out);
    play(scope, age, periods, n, blocks, 128);
    scope.views(&out);
    return out;
}

test "osc scope #540: a view is two periods of its oscillator, begun at the rise through zero" {
    var scope = OscScope{};
    var n: u32 = 0;
    const out = look(&scope, 100, .{ 100.0, 37.5, 0.0 }, &n, 80);
    inline for (.{ 0, 1 }) |osc| {
        // Two periods of a sine from its rise through zero: sin(4 pi i / POINTS).
        var worst: f32 = 0.0;
        for (out[osc], 0..) |v, i| {
            const expected = @sin(4.0 * std.math.pi * @as(f32, @floatFromInt(i)) / @as(f32, POINTS));
            worst = @max(worst, @abs(v - expected));
        }
        // Straight lines between the samples of a sine of 37.5 samples a period.
        try testing.expect(worst < 0.02);
    }
    // An oscillator that does not play is silence.
    for (out[2]) |v| try testing.expectEqual(@as(f32, 0.0), v);
}

test "osc scope #540: the view stands still from capture to capture" {
    var scope = OscScope{};
    var n: u32 = 0;
    const first = look(&scope, 100, .{ 109.3, 0.0, 0.0 }, &n, 20);
    var worst: f32 = 0.0;
    for (0..40) |k| {
        // Captures begun at every place of the wave.
        play(&scope, 100, .{ 109.3, 0.0, 0.0 }, &n, 1, 37 + k);
        const now = look(&scope, 100, .{ 109.3, 0.0, 0.0 }, &n, 20);
        for (now[0], first[0]) |a, b| worst = @max(worst, @abs(a - b));
    }
    // The rise is found between the samples: the picture does not move.
    try testing.expect(worst < 0.01);
}

test "osc scope #540: a capture ends when the views have what they need, and nothing is written until the next is asked for" {
    var scope = OscScope{};
    var n: u32 = 0;
    // A period of 100: a view takes 2 x 100 + 2 x 100 + 1 samples, four blocks of 128.
    play(&scope, 100, .{ 100.0, 0.0, 0.0 }, &n, 3, 128);
    try testing.expect(scope.want.load(.acquire));
    play(&scope, 100, .{ 100.0, 0.0, 0.0 }, &n, 1, 128);
    try testing.expect(!scope.want.load(.acquire));
    const head = scope.head.load(.acquire);
    play(&scope, 100, .{ 100.0, 0.0, 0.0 }, &n, 30, 128);
    try testing.expectEqual(head, scope.head.load(.acquire));

    // The reader takes the views and asks again: the next capture runs.
    var out: [OSC_COUNT][POINTS]f32 = undefined;
    scope.views(&out);
    try testing.expect(scope.want.load(.acquire));
    play(&scope, 100, .{ 100.0, 0.0, 0.0 }, &n, 1, 128);
    try testing.expectEqual(head +% 128, scope.head.load(.acquire));
}

test "osc scope #540: while a capture runs the reader keeps the views it has" {
    var scope = OscScope{};
    var n: u32 = 0;
    const first = look(&scope, 100, .{ 100.0, 0.0, 0.0 }, &n, 10);
    // A new capture has begun and has not finished: its first block is half a period of something else.
    try testing.expect(scope.begin_block(128));
    scope.follow(100);
    scope.set_pitch(0, 1.0 / 100.0);
    scope.put_block(0, &([_]f32{-0.5} ** 128));
    scope.end_block();
    try testing.expect(scope.want.load(.acquire));
    var out: [OSC_COUNT][POINTS]f32 = undefined;
    scope.views(&out);
    try testing.expectEqualSlices(f32, &first[0], &out[0]);
}

test "osc scope #540: a scope on zero pages, set up, captures the first note" {
    var scope: OscScope = undefined;
    @memset(std.mem.asBytes(&scope), 0);
    scope.init_on_zero();
    var n: u32 = 0;
    const out = look(&scope, 4000, .{ 100.0, 0.0, 0.0 }, &n, 10);
    var peak: f32 = 0.0;
    for (out[0]) |v| peak = @max(peak, @abs(v));
    try testing.expect(peak > 0.9);
}

test "osc scope #540: when the note shown ends while an older one sounds, the capture begins again with it" {
    var scope = OscScope{};
    var n: u32 = 0;
    _ = look(&scope, 300, .{ 50.0, 0.0, 0.0 }, &n, 10);
    // The newer note (300) has ended; the older (500) sounds on, a capture runs.
    var out: [OSC_COUNT][POINTS]f32 = undefined;
    play(&scope, 500, .{ 100.0, 0.0, 0.0 }, &n, 1, 128);
    try testing.expect(scope.want.load(.acquire));
    out = look(&scope, 500, .{ 100.0, 0.0, 0.0 }, &n, 10);
    var peak: f32 = 0.0;
    for (out[0]) |v| peak = @max(peak, @abs(v));
    try testing.expect(peak > 0.9);
    try testing.expectApproxEqRel(@as(f32, 100.0), @as(f32, @bitCast(scope.period_bits[0].load(.acquire))), 1e-5);
}

test "osc scope #540: another note than the one followed begins the capture again, the same note does not" {
    var scope = OscScope{};
    var n: u32 = 0;
    play(&scope, 500, .{ 100.0, 0.0, 0.0 }, &n, 2, 128);
    const from_500 = scope.valid_from[0].load(.acquire);

    try testing.expect(scope.begin_block(128));
    scope.follow(500);
    try testing.expectEqual(from_500, scope.valid_from[0].load(.acquire));
    scope.follow(300);
    try testing.expectEqual(scope.block_at, scope.valid_from[0].load(.acquire));
    try testing.expectEqual(@as(u32, 0), scope.period_bits[0].load(.acquire));
    scope.end_block();
}

test "osc scope #540: what an older note wrote is not the newer note's" {
    var scope = OscScope{};
    var n: u32 = 0;
    // The older note's oscillators 2 and 3, half way into a capture.
    var out: [OSC_COUNT][POINTS]f32 = undefined;
    scope.views(&out);
    play(&scope, 500, .{ 0.0, 64.0, 64.0 }, &n, 1, 128);
    try testing.expect(scope.want.load(.acquire));

    // A newer note writes oscillator 1 alone.
    out = look(&scope, 300, .{ 64.0, 0.0, 0.0 }, &n, 20);
    try testing.expect(out[0][POINTS / 8] > 0.9);
    inline for (.{ 1, 2 }) |osc| {
        for (out[osc]) |v| try testing.expectEqual(@as(f32, 0.0), v);
    }
}

test "osc scope #540: a block wrapping round the ring's end is written whole" {
    var scope = OscScope{};
    scope.head.store(RING - 50, .release);
    try testing.expect(scope.begin_block(128));
    scope.follow(1);
    var block: [128]f32 = undefined;
    for (&block, 0..) |*b, i| b.* = @floatFromInt(i + 1);
    scope.put_block(0, &block);
    scope.end_block();
    try testing.expectEqual(@as(f32, 1.0), scope.ring[0][RING - 50]);
    try testing.expectEqual(@as(f32, 50.0), scope.ring[0][RING - 1]);
    try testing.expectEqual(@as(f32, 51.0), scope.ring[0][0]);
    try testing.expectEqual(@as(f32, 128.0), scope.ring[0][77]);
    try testing.expectEqual(@as(u32, 78), scope.head.load(.acquire) & RING_MASK);
}

test "osc scope #540: a period longer than the ring has room for is shown as far as it goes" {
    var scope = OscScope{};
    var n: u32 = 0;
    const out = look(&scope, 100, .{ 6000.0, 0.0, 0.0 }, &n, 100);
    var peak: f32 = 0.0;
    for (out[0]) |v| {
        try testing.expect(std.math.isFinite(v) and @abs(v) <= 1.0);
        peak = @max(peak, @abs(v));
    }
    try testing.expect(peak > 0.5);
}

test "osc scope #540: at rest the views are silence, and a block ends the rest" {
    var scope = OscScope{};
    var n: u32 = 0;
    var out = look(&scope, 100, .{ 100.0, 0.0, 0.0 }, &n, 10);
    var peak: f32 = 0.0;
    for (out[0]) |v| peak = @max(peak, @abs(v));
    try testing.expect(peak > 0.9);

    scope.rest();
    scope.views(&out);
    for (out[0]) |v| try testing.expectEqual(@as(f32, 0.0), v);

    out = look(&scope, 90, .{ 100.0, 0.0, 0.0 }, &n, 10);
    peak = 0.0;
    for (out[0]) |v| peak = @max(peak, @abs(v));
    try testing.expect(peak > 0.9);
}

test "osc scope #540: an oscillator without a period shows its last samples, once it has as many" {
    var scope = OscScope{};
    var block: [128]f32 = undefined;
    for (0..8) |k| {
        try testing.expect(scope.begin_block(128));
        scope.follow(100);
        scope.set_pitch(0, 0.0);
        for (&block, 0..) |*b, i| b.* = @floatFromInt(k * 128 + i);
        scope.put_block(0, &block);
        scope.end_block();
        // 512 samples and one: the capture ends after the fifth block.
        try testing.expectEqual(k < 4, scope.want.load(.acquire));
        if (k == 4) break;
    }
    var out: [OSC_COUNT][POINTS]f32 = undefined;
    scope.views(&out);
    // 512 samples from 513 before the end of 640, four to a value.
    try testing.expectEqual(@as(f32, 127.0), out[0][0]);
    try testing.expectEqual(@as(f32, 635.0), out[0][POINTS - 1]);
}

test "osc scope: shown live, sixty looks a second are sixty pictures from 60 Hz on, and one for every period below" {
    // A view begins where the wave rises through zero, once a period. A
    // capture of its own for each showed 68 Hz no more than 17 times a second.
    const LOOKS = 60;
    const BLOCKS = 6; // of 128 at 48 kHz: 16 ms
    for ([_]f32{ 100.0, 700.0, 1170.0 }) |period| {
        var scope = OscScope{};
        var n: u32 = 0;
        scope.set_live(true);
        play(&scope, 100, .{ period, 0.0, 0.0 }, &n, 40, 128);
        var out: [OSC_COUNT][POINTS]f32 = undefined;
        scope.views(&out);
        var last = out[0];
        var different: usize = 0;
        for (0..LOOKS) |k| {
            // The sound changes all the time: another level in each look.
            const level = 1.0 - @as(f32, @floatFromInt(k)) * 0.01;
            for (0..BLOCKS) |_| {
                try testing.expect(scope.begin_block(128));
                scope.follow(100);
                scope.set_pitch(0, 1.0 / period);
                var block: [128]f32 = undefined;
                for (&block, 0..) |*b, i| b.* = level * @sin(2.0 * std.math.pi * @as(f32, @floatFromInt(n + @as(u32, @intCast(i)))) / period);
                scope.put_block(0, &block);
                scope.end_block();
                n += 128;
            }
            scope.views(&out);
            if (!std.mem.eql(f32, &last, &out[0])) different += 1;
            last = out[0];
            for (out[2]) |v| try testing.expectEqual(@as(f32, 0.0), v);
        }
        const periods = @as(f32, LOOKS * BLOCKS * 128) / period;
        try testing.expect(different >= @min(LOOKS, @as(usize, @intFromFloat(periods)) - 1));
    }
}

test "osc scope: a look with less than a period of new sound shows the next period, and no view lies more than LAG behind" {
    // A ramp has another value in each sample: what a view shows says where it lies.
    const Ramp = struct {
        n: u32 = 0,
        fn blocks(self: *@This(), scope: *OscScope, period: f32, count: usize) !void {
            for (0..count) |_| {
                try testing.expect(scope.begin_block(128));
                scope.follow(100);
                scope.set_pitch(0, if (period > 0.0) 1.0 / period else 0.0);
                var block: [128]f32 = undefined;
                for (&block, 0..) |*b, i| b.* = @floatFromInt(self.n + @as(u32, @intCast(i)));
                scope.put_block(0, &block);
                scope.end_block();
                self.n += 128;
            }
        }
    };
    // 82, 160 and 262 Hz at 48 kHz, and noise. The blocks before each look, six on average, as they came on a real machine.
    for ([_]f32{ 582.5, 300.0, 183.5, 0.0 }) |period| {
        var scope = OscScope{};
        scope.set_live(true);
        var ramp = Ramp{};
        try ramp.blocks(&scope, period, 60);
        var out: [OSC_COUNT][POINTS]f32 = undefined;
        scope.views(&out);
        const total: f32 = @floatFromInt(reach_of(period).total);
        for (0..5) |_| {
            for ([_]usize{ 6, 6, 1, 6, 11, 6, 2, 9, 7, 4, 6, 8, 0, 12, 6 }) |count| {
                const last = out[0][0];
                try ramp.blocks(&scope, period, count);
                scope.views(&out);
                try testing.expect(out[0][0] > last);
                try testing.expect(@as(f32, @floatFromInt(ramp.n)) - out[0][0] <= total + @as(f32, LAG));
            }
        }
        // No sound comes any more: the view goes on to the end of it and stays there.
        for (0..20) |_| scope.views(&out);
        try testing.expectEqual(@as(f32, @floatFromInt(ramp.n)) - total, out[0][0]);
    }
}

test "osc scope: a lag reaches neither into the note before nor into the blocks being written" {
    // The newer note has just enough for a view, and a little more each time.
    var scope = OscScope{};
    var n: u32 = 0;
    scope.set_live(true);
    play(&scope, 500, .{ 100.0, 0.0, 0.0 }, &n, 80, 128);
    var out: [OSC_COUNT][POINTS]f32 = undefined;
    scope.views(&out);
    for (0..12) |k| {
        try testing.expect(scope.begin_block(128));
        scope.follow(300);
        scope.set_pitch(0, 1.0 / 100.0);
        scope.put_block(0, &([_]f32{0.5} ** 128));
        scope.end_block();
        scope.views(&out);
        // 401 samples: the fourth block. All of it is the newer note's.
        if (k >= 3) for (out[0]) |v| try testing.expectEqual(@as(f32, 0.5), v);
    }
    // Long periods leave less room in the ring, and the longest none.
    for ([_]f32{ 100.0, 1500.0, 1700.0, 1791.0, 2040.0 }) |period| {
        const reach = reach_of(period);
        scope.shown_from[0] = 0;
        const lag = scope.lag_of(0, 100_000, 0, reach);
        try testing.expect(lag <= LAG and (lag == 0 or reach.total + lag <= RING - LAG_SPARE));
        try testing.expectEqual(period <= 1500.0, lag == LAG);
    }
}

test "osc scope: a view the audio thread overtook is thrown away, and the last one stays" {
    var scope = OscScope{};
    var n: u32 = 0;
    scope.set_live(true);
    play(&scope, 100, .{ 100.0, 0.0, 0.0 }, &n, 80, 128);
    var out: [OSC_COUNT][POINTS]f32 = undefined;
    scope.views(&out);
    const head = scope.head.load(.acquire);
    const reach = reach_of(100.0);
    const place = OscScope.Place{ .from = head -% reach.total, .valid_from = scope.valid_from[0].load(.acquire), .reach = reach };
    try testing.expect(scope.holds(0, place));
    // As long as the block being written ends a ring behind its first sample, it is whole; one block more, and it is not.
    const room = (RING - reach.total) / 128;
    play(&scope, 100, .{ 100.0, 0.0, 0.0 }, &n, room, 128);
    try testing.expect(scope.holds(0, place));
    // Claimed, and not a sample of it written yet.
    try testing.expect(scope.begin_block(128));
    try testing.expect(!scope.holds(0, place));
    scope.end_block();
    // A view that needs more than the ring keeps free beside a block: the block on its way makes it wait for the next look.
    var low = OscScope{};
    n = 0;
    low.set_live(true);
    play(&low, 100, .{ 2040.0, 0.0, 0.0 }, &n, 100, 128);
    low.views(&out);
    const whole = out[0];
    try testing.expect(low.begin_block(128));
    low.follow(100);
    low.views(&out);
    try testing.expectEqualSlices(f32, &whole, &out[0]);
}

test "osc scope: a note that begins while a view looks for its place does not get into it" {
    var scope = OscScope{};
    var n: u32 = 0;
    scope.set_live(true);
    play(&scope, 500, .{ 100.0, 0.0, 0.0 }, &n, 80, 128);
    var out: [OSC_COUNT][POINTS]f32 = undefined;
    scope.views(&out);
    const before = out[0];
    scope.test_between = &struct {
        // A block of the note shown, and one of a newer note.
        fn blocks(s: *OscScope) void {
            for ([_]u32{ 500, 300 }) |age| {
                if (!s.begin_block(128)) return;
                s.follow(age);
                s.set_pitch(0, if (age == 500) 1.0 / 100.0 else 1.0 / 50.0);
                s.put_block(0, &([_]f32{0.5} ** 128));
                s.end_block();
            }
        }
    }.blocks;
    scope.views(&out);
    try testing.expectEqualSlices(f32, &before, &out[0]);
}

test "osc scope: a new note keeps the picture until it has one of its own, silence ends it" {
    var scope = OscScope{};
    var n: u32 = 0;
    scope.set_live(true);
    play(&scope, 500, .{ 100.0, 100.0, 0.0 }, &n, 20, 128);
    var out: [OSC_COUNT][POINTS]f32 = undefined;
    scope.views(&out);
    const before = out;
    // The newer note's first block is on its way, then written; its view takes four.
    try testing.expect(scope.begin_block(128));
    scope.follow(300);
    scope.views(&out);
    try testing.expectEqualSlices(f32, &before[0], &out[0]);
    scope.set_pitch(0, 1.0 / 100.0);
    scope.put_block(0, &([_]f32{0.5} ** 128));
    scope.end_block();
    scope.views(&out);
    try testing.expectEqualSlices(f32, &before[0], &out[0]);
    // Its second oscillator does not play: silence at once.
    for (out[1]) |v| try testing.expectEqual(@as(f32, 0.0), v);
    play(&scope, 300, .{ 50.0, 0.0, 0.0 }, &n, 8, 128);
    scope.views(&out);
    try testing.expect(!std.mem.eql(f32, &before[0], &out[0]));
    // At rest: silence. And without a window a capture is written and no more.
    scope.rest();
    scope.views(&out);
    for (out[0]) |v| try testing.expectEqual(@as(f32, 0.0), v);
    scope.set_live(false);
    play(&scope, 300, .{ 50.0, 0.0, 0.0 }, &n, 20, 128);
    const head = scope.head.load(.acquire);
    play(&scope, 300, .{ 50.0, 0.0, 0.0 }, &n, 20, 128);
    try testing.expectEqual(head, scope.head.load(.acquire));
}

test "osc scope: a silent oscillator stays silent while its block ends" {
    var scope = OscScope{};
    var n: u32 = 0;
    scope.set_live(true);
    play(&scope, 500, .{ 100.0, 100.0, 0.0 }, &n, 80, 128);
    // The newer note plays the first oscillator alone.
    play(&scope, 300, .{ 100.0, 0.0, 0.0 }, &n, 2, 128);
    var out: [OSC_COUNT][POINTS]f32 = undefined;
    scope.views(&out);
    for (out[1]) |v| try testing.expectEqual(@as(f32, 0.0), v);
    // Its next block, as far as the first store of `end_block` for the second:
    // the ring still holds what the older note played there.
    try testing.expect(scope.begin_block(128));
    scope.follow(300);
    scope.valid_from[1].store(scope.block_at +% 128, .release);
    scope.views(&out);
    for (out[1]) |v| try testing.expectEqual(@as(f32, 0.0), v);
}

test "osc scope: a reader beside a writer that never waits sees whole views of one note only" {
    // One note after another, forty blocks each. The odd ones play a ramp up
    // from their first sample on, the even ones a ramp down: samples of two
    // times or of two notes in one view would be no even steps.
    const Writer = struct {
        fn run(scope: *OscScope, stop: *std.atomic.Value(bool)) void {
            var n: u32 = 0;
            while (!stop.load(.acquire)) : (n +%= 1) {
                const note = n / 40;
                if (scope.begin_block(128)) {
                    scope.follow(note);
                    scope.set_pitch(0, 1.0 / 500.0);
                    const sign: f32 = if (note & 1 == 1) 1.0 else -1.0;
                    var block: [128]f32 = undefined;
                    for (&block, 0..) |*b, i| b.* = sign * @as(f32, @floatFromInt(1 + n % 40 * 128 + @as(u32, @intCast(i))));
                    scope.put_block(0, &block);
                }
                scope.end_block();
            }
        }
    };
    const scope = try testing.allocator.create(OscScope);
    defer testing.allocator.destroy(scope);
    scope.* = OscScope{};
    scope.set_live(true);
    // The second oscillator never plays; its ring holds what a note before left.
    @memset(&scope.ring[1], 1.0);
    var stop = std.atomic.Value(bool).init(false);
    const writer = try std.Thread.spawn(.{}, Writer.run, .{ scope, &stop });
    defer writer.join();
    defer stop.store(true, .release);
    var seen: usize = 0;
    var last: f32 = 0.0;
    var out: [OSC_COUNT][POINTS]f32 = undefined;
    const began = try std.time.Instant.now();
    // Where both share a core with other work, a look gets a view only every
    // few milliseconds: until enough are looked at, and not for a fixed time.
    while (true) {
        const ns = (try std.time.Instant.now()).since(began);
        if (ns > 30 * std.time.ns_per_s or (ns > 300 * std.time.ns_per_ms and seen > 100)) {
            std.debug.print("\n[osc scope] {d} different views looked at in {d} ms\n", .{ seen, ns / std.time.ns_per_ms });
            break;
        }
        scope.views(&out);
        if (out[0][0] != last) seen += 1;
        last = out[0][0];
        const step = std.math.sign(last) * 1000.0 / @as(f32, POINTS);
        for (out[0][1..], out[0][0 .. POINTS - 1]) |b, a| {
            try testing.expectApproxEqAbs(step, b - a, 0.01);
        }
        for (out[1]) |v| try testing.expectEqual(@as(f32, 0.0), v);
    }
    try testing.expect(seen > 100);
}
