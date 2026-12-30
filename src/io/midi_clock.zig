//! MIDI clock, the receiving side: tempo and song position from a clock
//! that comes in, and the engine led by it. And the sending side: a clock
//! at the tempo in effect (`Sender`).
//!
//! 24 ticks a quarter note (0xF8), Start (0xFA), Continue (0xFB), Stop
//! (0xFC) and the Song Position Pointer (0xF2, sixteenths). The ticks of a
//! hardware clock or a DAW jitter by a millisecond and more (USB frames,
//! the sender's own thread): a tempo taken from the last interval jumps by
//! several bpm from tick to tick. A delay-locked loop (F. Adriaensen,
//! "Using a DLL to filter time", LAC 2005) filters them: a second-order
//! loop that predicts the next tick, corrects by the error with a bandwidth
//! well below the tick rate, and so gives a tempo steady to a hundredth of
//! a bpm. A tempo that moves (a ramp, a jump) is followed: a jump from 120
//! to 140 bpm is told by the way the error grows, the tick it began at is
//! found, and the loop starts anew from there, within a few ticks rather
//! than seconds.
//!
//! Whoever receives a byte puts it with its time (CLOCK_MONOTONIC, the
//! `midi_timing.nowNs` the standalone stamps notes with) into an `Inbox`, a
//! queue without a lock; the audio thread alone takes them out and runs the
//! loop (`lead`), so it never waits for another thread. The others read
//! what it shows (a sequence lock: a retry, never a wait for the writer).
//!
//! The first tick after Start (or Continue, or a song position) is the one
//! Start names: until it comes the beat stands just before it, and it is
//! never passed on an estimate. So the first step of an arpeggiator falls on
//! the one, once, wherever between two ticks Start was sent.

const std = @import("std");
const RingBuffer = @import("../platform/ring_buffer.zig").RingBuffer;

pub const TICKS_PER_BEAT: f64 = 24.0;
/// The tempo the loop starts from before two ticks have come.
pub const DEFAULT_BPM: f64 = 120.0;
/// Below and above: no clock (a tick every 2.5 s, or 2000 a second).
pub const MIN_BPM: f64 = 1.0;
pub const MAX_BPM: f64 = 5000.0;
/// The loop's bandwidth against the tick rate: an error is corrected over
/// some 1/(2 pi B) ticks (about 16 at 0.01), smoothing the jitter of each
/// tick by about that much.
pub const BANDWIDTH: f64 = 0.01;
/// After this many tick periods without a tick the clock is lost.
pub const LOST_PERIODS: f64 = 4.0;
/// The tempi the engine plays (engine.zig TEMPO_MIN, TEMPO_MAX).
pub const ENGINE_MIN_BPM: f64 = 20.0;
pub const ENGINE_MAX_BPM: f64 = 300.0;
/// How long a clock that was started is waited for while its tempo is not
/// known (its first tick, its second): two ticks of the slowest tempo.
pub const UNSURE_NS: i64 = @intFromFloat(2.0 * 60e9 / (TICKS_PER_BEAT * ENGINE_MIN_BPM));
/// Two intervals this near one another (a share of them), each too long for
/// the tempo held, are a slow clock and no two pauses.
const SAME_INTERVAL: f64 = 0.15;
/// The ticks of the catching phase (a beat).
pub const ACQUIRE_TICKS: u32 = 24;
/// The intervals the jump test averages. Ticks can come late in bursts (a
/// USB host polls every millisecond, a busy thread passes several at once):
/// 12 ms late at either end move a mean of 16 intervals at 150 bpm by 4.5 %.
pub const JUMP_WINDOW: usize = 16;
/// A mean of JUMP_WINDOW intervals this far off the period, twice in a row,
/// is a new tempo, the sure test for a change under jitter or one too small
/// for the early test (JUMP_ERROR_MIN_NS): a jump of 14 % (120 to 140 bpm)
/// is seen by it within 8 ticks, by the early test within 3.
pub const JUMP_SHARE: f64 = 0.06;
/// The early test of a jump: the first of three growing errors beyond
/// twice the jitter of a USB clock (a millisecond either way).
pub const JUMP_ERROR_MIN_NS: f64 = 2.0e6;
/// The same for a source whose jitter is known by now, where that is small:
/// from this on, or from NOISE_FACTOR times its jitter. With the two
/// milliseconds for every source the loop crept after a change of up to 8 %
/// (120 to 130 bpm: 12 ms behind, 9 ms of them a beat later). A change below
/// this is at most 0.73 ms behind (the loop's answer to a ramp: e^(-pi/4) /
/// (2 pi BANDWIDTH) times the change of the period).
const STEADY_ERROR_MIN_NS: f64 = 1.0e5;
/// How much each of the three errors must outgrow the one before.
const JUMP_GROWTH = [2]f64{ 1.6, 1.3 };
/// The early test's first error beyond this many times the source's mean
/// |error|: uniform jitter reaches twice its mean at most, a burst of
/// 0 to 12 ms (mean |error| about 3 ms) puts the test at 12 ms, out of
/// reach of chance; the window test still tells its jumps.
const NOISE_FACTOR: f64 = 4.0;
/// The ticks the mean |error| goes over (a running mean up to them).
const NOISE_TICKS: u8 = 32;

/// What the audio thread reads: the loop's last prediction.
pub const Snapshot = struct {
    /// The time of the last tick as the loop places it (ns).
    tick_ns: i64 = 0,
    /// The length of a tick (ns); the tempo is 60e9 / (24 * period_ns).
    period_ns: f64 = 60e9 / (TICKS_PER_BEAT * DEFAULT_BPM),
    /// Ticks since Start, or since the song position; the beat is ticks / 24.
    /// After Start -1: the tick that comes next is beat 0.
    ticks: i64 = 0,
    /// Every tick that came, started or not.
    count: i64 = 0,
    /// Two ticks or more came, the last within LOST_PERIODS.
    locked: bool = false,
    /// Start or Continue came, no Stop since.
    running: bool = false,
    /// Start, Continue or a song position came, and no tick since: the next
    /// is the one it names.
    waiting: bool = false,
    /// Stop came last, no Start or Continue since.
    stopped: bool = false,
    /// How many of those came, when the last did, and the number (`ticks`)
    /// of the first tick after it.
    moves: u32 = 0,
    moved_ns: i64 = 0,
    entry: i64 = 0,

    pub fn bpm(self: *const Snapshot) f64 {
        return 60e9 / (TICKS_PER_BEAT * self.period_ns);
    }

    /// The beat at time `t_ns`, between ticks by the predicted period, and
    /// on past a tick that is late, up to LOST_PERIODS ticks (beyond them
    /// the clock is lost): the beat does not stand still for a late tick.
    /// Before the last tick it runs back as far as the block that asks
    /// reaches (1024 frames can hold two ticks at 120 bpm; held at one tick
    /// back, the One came 1.5 ms early).
    pub fn beat_at(self: *const Snapshot, t_ns: i64) f64 {
        const since: f64 = @floatFromInt(t_ns - self.tick_ns);
        // The loop predicts the ticks: between them, and past one that is
        // late (a burst), the beat runs on at the period rather than wait.
        const frac = @min(since / self.period_ns, LOST_PERIODS);
        return (@as(f64, @floatFromInt(self.ticks)) + frac) / TICKS_PER_BEAT;
    }

    /// Whether the clock still comes at `t_ns`: ticks at a tempo known.
    pub fn heard_at(self: *const Snapshot, t_ns: i64) bool {
        if (!self.locked) return false;
        const since: f64 = @floatFromInt(t_ns - self.tick_ns);
        return since <= LOST_PERIODS * self.period_ns;
    }

    /// Whether it leads at `t_ns`: it is heard, or it was started and the
    /// tick that says more is still to come (the first; the second, which
    /// gives the tempo).
    pub fn alive_at(self: *const Snapshot, t_ns: i64) bool {
        if (self.heard_at(t_ns)) return true;
        if (!self.running or (self.locked and !self.waiting)) return false;
        return t_ns - @max(self.tick_ns, self.moved_ns) <= UNSURE_NS;
    }

    /// Whether another source must leave it alone: it is heard, or anything
    /// came from it lately, be it one tick that gives no tempo yet. (Two
    /// clocks that both run without a Start took the place from one
    /// another at every tick, and none was ever caught.)
    pub fn comes_at(self: *const Snapshot, t_ns: i64) bool {
        if (self.heard_at(t_ns)) return true;
        if (self.count == 0 and self.moves == 0) return false;
        return t_ns - @max(self.tick_ns, self.moved_ns) <= UNSURE_NS;
    }
};

/// A message of a clock, whole, and when it came.
pub const Message = struct {
    status: u8,
    /// The song position in sixteenths (0xF2).
    sixteenths: u16 = 0,
    at_ns: i64,
    /// What an inbox that was full had to drop before this one.
    gap: ?Gap = null,

    pub const Gap = struct {
        ticks: u32 = 0,
        /// Where the song stood before this message, if a Start, Stop,
        /// Continue or song position was among the dropped.
        song: ?Song = null,
    };
};

/// Where a clock's song stands, from its messages alone.
pub const Song = struct {
    running: bool = false,
    /// Stop came last, no Start or Continue since.
    stopped: bool = false,
    /// Start, Continue or a song position came, and no tick since.
    waiting: bool = false,
    /// The number of the last tick; after Start -1.
    ticks: i64 = 0,
    /// The number of the first tick after the last Start (Continue, position).
    entry: i64 = 0,
    /// How many Starts, Continues and song positions came.
    moves: u32 = 0,

    pub fn take(self: *Song, m: Message) void {
        if (m.gap) |gap| {
            if (gap.song) |song| {
                const moves = self.moves +% 1;
                self.* = song;
                self.moves = moves;
            } else self.advance(gap.ticks);
        }
        switch (m.status) {
            0xF8 => self.advance(1),
            0xFA => {
                self.running = true;
                self.stopped = false;
                self.move_to(0);
            },
            0xFB => {
                self.running = true;
                self.stopped = false;
                self.move_to(self.ticks + 1);
            },
            0xFC => {
                self.running = false;
                self.stopped = true;
            },
            // Sixteenths, six ticks each: the position of the next tick.
            0xF2 => self.move_to(@as(i64, m.sixteenths) * 6),
            else => {},
        }
    }

    /// The next tick is number `next`.
    fn move_to(self: *Song, next: i64) void {
        self.ticks = next - 1;
        self.waiting = true;
        self.moves +%= 1;
    }

    /// `n` ticks on. Stopped, the clock still gives the tempo; only a
    /// running one moves the song.
    fn advance(self: *Song, n: i64) void {
        if (!self.running or n == 0) return;
        if (self.waiting) {
            self.waiting = false;
            self.entry = self.ticks + 1;
        }
        self.ticks += n;
    }
};

/// Puts the bytes of one MIDI stream together to a clock's messages.
pub const Assembler = struct {
    in_spp: bool = false,
    low: ?u7 = null,

    pub const Taken = struct {
        /// The byte was a clock's (its status, or a song position's data).
        clock: bool,
        message: ?Message = null,
    };

    pub fn take(self: *Assembler, byte: u8, t_ns: i64) Taken {
        if (byte < 0x80) {
            if (!self.in_spp) return .{ .clock = false };
            const low = self.low orelse {
                self.low = @intCast(byte);
                return .{ .clock = true };
            };
            self.in_spp = false;
            return .{ .clock = true, .message = .{ .status = 0xF2, .sixteenths = @as(u16, byte) << 7 | low, .at_ns = t_ns } };
        }
        // A status ends a song position; a real-time byte (0xF8 on) may stand within it.
        if (byte < 0xF8) self.in_spp = false;
        switch (byte) {
            0xF2 => {
                self.in_spp = true;
                self.low = null;
                return .{ .clock = true };
            },
            0xF8, 0xFA, 0xFB, 0xFC => return .{ .clock = true, .message = .{ .status = byte, .at_ns = t_ns } },
            else => return .{ .clock = false },
        }
    }
};

/// The way of a clock's bytes to the audio thread: one thread writes, the
/// audio thread reads (`receive`), and neither waits for the other.
pub const Inbox = struct {
    ring: RingBuffer(Message, 512) = .{},
    stream: Assembler = .{},
    /// Where more than one thread may write (the WebSocket's clients): among
    /// themselves. The audio thread never takes it.
    writers: std.Thread.Mutex = .{},
    /// The writer's: where the song stands, and what was dropped since a
    /// message last went in.
    song: Song = .{},
    gap: ?Message.Gap = null,
    /// Messages dropped (clock_state shows it).
    dropped: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),

    /// A byte as it came. It never waits: full (no audio runs), the message
    /// is dropped and counted, and the next that goes in says what is
    /// missing, so that the song is not a tick off afterwards.
    pub fn offer(self: *Inbox, byte: u8, t_ns: i64) void {
        var m = self.stream.take(byte, t_ns).message orelse return;
        defer {
            m.gap = null;
            self.song.take(m);
        }
        if (self.gap) |gap| m.gap = .{ .ticks = gap.ticks, .song = if (gap.song != null) self.song else null };
        if (self.ring.write(m)) {
            self.gap = null;
            return;
        }
        _ = self.dropped.fetchAdd(1, .monotonic);
        var gap = self.gap orelse Message.Gap{};
        if (m.status == 0xF8) gap.ticks += 1 else gap.song = self.song;
        self.gap = gap;
    }

    /// `offer` of a whole message, from one of several threads.
    pub fn offer_shared(self: *Inbox, bytes: []const u8, t_ns: i64) void {
        self.writers.lock();
        defer self.writers.unlock();
        for (bytes) |byte| self.offer(byte, t_ns);
    }
};

/// The receiving side: one thread runs it (the audio thread), others read it.
pub const ClockIn = struct {
    // ── The loop (the feeding thread's alone) ──
    /// The predicted time of the next tick (ns, as f64 for the filter).
    next_ns: f64 = 0,
    /// The time the loop placed the last tick at.
    last_ns: f64 = 0,
    /// The period the loop holds (ns).
    period: f64 = 60e9 / (TICKS_PER_BEAT * DEFAULT_BPM),
    /// The raw time of the last tick (for a fresh start from intervals).
    raw_last: i64 = 0,
    seen: u32 = 0,
    /// The interval before the last tick when it was too long for the period
    /// held (0: it was not): the next one as long is a slow clock's.
    long_interval: f64 = 0,
    /// Where the song stands; every tick that came; when the last Start came.
    song: Song = .{},
    count: i64 = 0,
    moved_ns: i64 = 0,
    /// For bytes given to it directly (`feed`).
    stream: Assembler = .{},
    /// Catching the clock: for its first beat the ticks are fitted by a
    /// straight line (least squares over their times, relative to
    /// `acq_t0`): its slope is the period, its value at the last tick the
    /// tick's time. One late tick moves neither by much; the loop takes
    /// over after ACQUIRE_TICKS.
    acq_t0: i64 = 0,
    acq_n: u32 = 0,
    acq_sk: f64 = 0,
    acq_st: f64 = 0,
    acq_skk: f64 = 0,
    acq_skt: f64 = 0,
    /// The raw times of the last JUMP_WINDOW + 1 ticks (the newest at `recent_at`).
    recent: [JUMP_WINDOW + 1]i64 = .{0} ** (JUMP_WINDOW + 1),
    recent_at: u8 = 0,
    recent_n: u8 = 0,
    /// Window means off the period by more than JUMP_SHARE, in a row.
    off_count: u8 = 0,
    /// The loop's last errors (ns, oldest first) and how many are known.
    errs: [3]f64 = .{ 0, 0, 0 },
    errs_n: u8 = 0,
    /// The source's jitter: the mean of |error| over the last ticks (ns),
    /// and how many it has seen (to NOISE_TICKS). The early test of a jump
    /// waits for errors beyond it: under jitter of 12 ms three growing
    /// errors are chance, under 1 ms a new tempo.
    noise: f64 = 0,
    noise_n: u8 = 0,
    /// Tempo changes told (both tests), for the tests and diagnostics.
    jumps: u32 = 0,
    /// Ticks counted that never came (a lost byte), and how many the last
    /// tick counted until the one after it confirms them.
    lost: u32 = 0,
    drop_pending: u32 = 0,

    // ── What readers see ──
    seq: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    // The snapshot as atomics (a sequence lock without fences: the
    // odd count is taken with an acquiring read-modify-write, so the
    // stores below cannot move before it; a reader's loads acquire, so
    // its second look at the count cannot move before them).
    shown_tick_ns: std.atomic.Value(i64) = std.atomic.Value(i64).init(0),
    shown_period: std.atomic.Value(u64) = std.atomic.Value(u64).init(@bitCast(@as(f64, 60e9 / (TICKS_PER_BEAT * DEFAULT_BPM)))),
    shown_ticks: std.atomic.Value(i64) = std.atomic.Value(i64).init(0),
    shown_count: std.atomic.Value(i64) = std.atomic.Value(i64).init(0),
    shown_moves: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    shown_moved_ns: std.atomic.Value(i64) = std.atomic.Value(i64).init(0),
    shown_entry: std.atomic.Value(i64) = std.atomic.Value(i64).init(0),
    shown_flags: std.atomic.Value(u8) = std.atomic.Value(u8).init(0),

    /// One byte of a MIDI stream at time `t_ns`. Bytes that are no clock's
    /// are let through (false); a clock's is taken (true).
    pub fn feed(self: *ClockIn, byte: u8, t_ns: i64) bool {
        const taken = self.stream.take(byte, t_ns);
        if (taken.message) |m| self.take(m);
        return taken.clock;
    }

    pub fn take(self: *ClockIn, m: Message) void {
        if (m.gap) |gap| {
            // Ticks that came and were dropped: the loop begins anew from
            // the next (the tempo held stays), the song knows its place.
            self.count += gap.ticks;
            self.seen = 0;
            self.drop_pending = 0;
        }
        const moves = self.song.moves;
        const awaited = self.song.running and self.song.waiting;
        self.song.take(m);
        if (self.song.moves != moves) self.moved_ns = m.at_ns;
        if (m.status == 0xF8) self.tick(m.at_ns, awaited) else self.publish();
    }

    /// Another source leads from now on, its song where `song` says.
    fn take_over(self: *ClockIn, song: Song) void {
        const moves = self.song.moves +% 1;
        self.song = song;
        self.song.moves = moves;
        self.seen = 0;
        self.drop_pending = 0;
    }

    /// `n` ticks on.
    fn advance(self: *ClockIn, n: i64) void {
        self.count += n;
        self.song.advance(n);
    }

    /// A tick came. `awaited`: the first after Start, Continue or a song
    /// position, which gave it its number.
    fn tick(self: *ClockIn, at_ns: i64, awaited: bool) void {
        self.count += 1;
        // Two ticks of one read carry one time, and two threads may stamp a
        // hair out of order: a late tick, whose time is that of the one
        // before, and no pause. Only a step back by periods is another clock.
        const back: f64 = @floatFromInt(self.raw_last - at_ns);
        const together = self.seen >= 2 and back >= 0 and back <= LOST_PERIODS * self.period;
        const t_ns = if (together) self.raw_last else at_ns;
        const interval: f64 = @floatFromInt(t_ns - self.raw_last);
        // The first tick, or one after a gap of many periods (the clock
        // stopped and came back): catch it from here, the tempo held stays.
        // The one awaited lies where Start puts it. Before it the clock may
        // have stood (many tick only while their song runs): nothing was lost
        // and the tempo is no other. Counted as lost, 50 ms between Stop and
        // Start made the one the third tick; read as an error of the loop,
        // it bent the tempo for a beat.
        const off = @abs(@as(f64, @floatFromInt(t_ns)) - self.next_ns);
        if (awaited and self.seen >= 2 and self.acq_n >= ACQUIRE_TICKS and interval > 0 and interval <= LOST_PERIODS * self.period and
            off > @max(JUMP_ERROR_MIN_NS, NOISE_FACTOR * self.noise))
        {
            self.drop_pending = 0;
            self.long_interval = 0;
            self.off_count = 0;
            self.errs_n = 0;
            self.recent_n = 0;
            self.remember(t_ns);
            self.raw_last = t_ns;
            self.last_ns = @floatFromInt(t_ns);
            self.next_ns = self.last_ns + self.period;
            self.publish();
            return;
        }
        // With the tempo not known well yet, it is caught from here.
        const stood = awaited and interval > 1.5 * self.period;
        if (self.seen == 0 or stood or interval > LOST_PERIODS * self.period or (interval <= 0 and !together)) {
            if (stood) self.drop_pending = 0;
            // The second interval in a row too long for the tempo held, and
            // as long as the one before: no pause but a clock that slow. (It
            // was taken for a first tick every time: under 30 bpm at first,
            // and under a quarter of the tempo before, no clock was ever
            // caught.)
            const before = self.long_interval;
            if (self.seen == 1 and interval > 0 and @abs(interval - before) <= SAME_INTERVAL * before) {
                self.long_interval = 0;
                self.recent_n = 0;
                self.remember(self.raw_last - @as(i64, @intFromFloat(before)));
                self.remember(self.raw_last);
                self.remember(t_ns);
                self.raw_last = t_ns;
                self.seen = 2;
                self.acquire_from_recent(3);
                return;
            }
            self.long_interval = if (self.seen == 0 or interval <= 0) 0 else interval;
            self.seen = 1;
            self.raw_last = t_ns;
            self.recent_n = 0;
            // Perhaps another source: its jitter is learnt anew.
            self.noise = 0;
            self.noise_n = 0;
            self.remember(t_ns);
            self.acquire_from_recent(1);
            return;
        }
        // A tick taken for lost, and another within half a period: it was
        // late, not lost, and here it is. Its place is taken already.
        if (self.drop_pending > 0 and interval < 0.5 * self.period) {
            self.drop_pending -= 1;
            self.lost -|= 1;
            self.advance(-1);
            self.publish();
            return;
        }
        // The tick after one that was taken for a lost tick decides it: in
        // the old period, a byte was lost; another whole period or more
        // later, the tempo fell to a whole fraction (half, a third) and
        // nothing was lost: the count is taken back, the clock caught anew
        // from the two ticks of the new tempo.
        if (self.drop_pending > 0) {
            const k = self.drop_pending;
            self.drop_pending = 0;
            if (@abs(interval - self.period) >= self.drop_tolerance()) {
                self.advance(-@as(i64, k));
                self.lost -|= k;
                self.jumps +|= 1;
                self.raw_last = t_ns;
                self.recent_n = 1;
                self.remember(t_ns);
                self.seen = 2;
                self.acquire_from_recent(2);
                return;
            }
        }
        // A tick that did not come: the next lies a whole number of periods
        // after the prediction, to within the source's jitter. From a steady
        // source it is counted and its time put in the window, so position,
        // tempo and window go on as if it had come (the next tick confirms
        // it). From a source of bursts a lost tick and a late one cannot be
        // told apart: nothing is counted there.
        if (self.acq_n >= ACQUIRE_TICKS and NOISE_FACTOR * self.noise < 0.25 * self.period) {
            const lag = @as(f64, @floatFromInt(t_ns)) - self.next_ns;
            const whole = @round(lag / self.period);
            // And the gap itself is of that many periods more: a tempo that
            // fell a little falls behind by a whole period in a few ticks,
            // none of them missing (300 to 251 bpm counted one too many).
            const gap_is_longer = @round(interval / self.period) == whole + 1.0;
            if (whole >= 1.0 and whole <= LOST_PERIODS - 1.0 and gap_is_longer and @abs(lag - whole * self.period) < self.drop_tolerance()) {
                const k: u32 = @intFromFloat(whole);
                for (0..k) |_| {
                    self.remember(@intFromFloat(self.next_ns));
                    self.advance(1);
                    self.last_ns = self.next_ns;
                    self.next_ns += self.period;
                }
                self.lost +|= k;
                self.drop_pending = k;
            }
        }
        self.raw_last = t_ns;
        self.remember(t_ns);
        self.long_interval = 0;
        self.seen = 2;
        // Catching: the line through the phase's ticks.
        if (self.acq_n < ACQUIRE_TICKS) {
            // The jitter, against the line through the ticks so far.
            if (self.acq_n >= 2) self.learn_noise(@as(f64, @floatFromInt(t_ns)) - self.next_ns);
            self.acq_add(t_ns);
            self.acq_fit();
            return;
        }
        const t: f64 = @floatFromInt(t_ns);
        const err = t - self.next_ns;
        // Kept apart before they are assigned (a tuple written in place
        // reads what it already overwrote).
        const older = self.errs[1];
        const newer = self.errs[2];
        self.errs = .{ older, newer, err };
        self.errs_n +|= 1;
        // A new tempo, told early: the prediction falls behind by more each
        // tick, the same way (3, 6, 9 ms at 120 to 140 bpm). Jitter does
        // not grow, and a burst comes late once and then catches up.
        if (self.errs_n >= 3 and growing(self.errs, self.period, self.noise, self.noise_n >= ACQUIRE_TICKS)) {
            self.jumps +|= 1;
            self.acquire_from_recent(self.ticks_since_change());
            return;
        }
        // A new tempo, told late but surely: the mean of the window is far
        // off, twice in a row (a smaller change, or one under jitter).
        if (self.recent_n == JUMP_WINDOW + 1) {
            const oldest = self.recent[(self.recent_at + 1) % (JUMP_WINDOW + 1)];
            const mean: f64 = @as(f64, @floatFromInt(t_ns - oldest)) / @as(f64, @floatFromInt(JUMP_WINDOW));
            if (@abs(mean - self.period) > JUMP_SHARE * self.period) {
                self.off_count +|= 1;
                if (self.off_count >= 2) {
                    self.jumps +|= 1;
                    // Caught anew from the tick the tempo changed at: the
                    // window's older ticks are of the old tempo, and a line
                    // through both (a fixed number of the last ticks) was
                    // a tempo between them for a whole beat (suite
                    // clock_sync 2-Change).
                    self.acquire_from_recent(self.ticks_since_change());
                    return;
                }
            } else {
                self.off_count = 0;
            }
        }
        self.learn_noise(err);
        // The loop: omega = 2 pi B per tick, critically damped. A late
        // tick (a burst) moves the prediction by b of its lateness only.
        const omega = 2.0 * std.math.pi * BANDWIDTH;
        const b = std.math.sqrt2 * omega;
        const c = omega * omega;
        self.last_ns = self.next_ns;
        self.next_ns += b * err + self.period;
        self.period = clamp_period(self.period + c * err);
        self.publish();
    }

    fn remember(self: *ClockIn, t_ns: i64) void {
        self.recent_at = @intCast((@as(usize, self.recent_at) + 1) % (JUMP_WINDOW + 1));
        self.recent[self.recent_at] = t_ns;
        if (self.recent_n < JUMP_WINDOW + 1) self.recent_n += 1;
    }

    /// How near a whole number of periods a tick must come to be taken for
    /// one after lost ticks: 15 % of a period, or the source's jitter.
    fn drop_tolerance(self: *const ClockIn) f64 {
        return @max(0.15 * self.period, NOISE_FACTOR * self.noise);
    }

    fn learn_noise(self: *ClockIn, err: f64) void {
        if (self.noise_n < NOISE_TICKS) self.noise_n += 1;
        self.noise += (@abs(err) - self.noise) / @as(f64, @floatFromInt(self.noise_n));
    }

    /// Three errors of the loop that grow the same way, each well beyond
    /// jitter: a tempo that changed. The first above JUMP_ERROR_MIN_NS (or
    /// 4 % of a period, for a fast clock, or NOISE_FACTOR times the
    /// source's mean jitter), each next one at least
    /// JUMP_GROWTH times the one before (a linear fall behind gives 2 and 1.5).
    /// `known`: the jitter was learnt over a beat, and a steady source's
    /// errors count from less (STEADY_ERROR_MIN_NS).
    fn growing(e: [3]f64, period: f64, noise: f64, known: bool) bool {
        const any = @max(@max(JUMP_ERROR_MIN_NS, 0.04 * period), NOISE_FACTOR * noise);
        const floor = if (known) @min(any, @max(STEADY_ERROR_MIN_NS, NOISE_FACTOR * noise)) else any;
        if (@abs(e[0]) < floor) return false;
        if ((e[0] > 0) != (e[1] > 0) or (e[1] > 0) != (e[2] > 0)) return false;
        return @abs(e[1]) >= JUMP_GROWTH[0] * @abs(e[0]) and @abs(e[2]) >= JUMP_GROWTH[1] * @abs(e[1]);
    }

    /// Where the tempo changed within the window: the tick at which a line
    /// through the ticks before it and one through the ticks after it fit
    /// best together (two-phase regression, least squares; the knee tick
    /// belongs to both). Returns how many ticks from there to the last, at
    /// least three. Bursts of late ticks scatter about both lines and do
    /// not move the knee as one late tick would move a threshold.
    fn ticks_since_change(self: *const ClockIn) usize {
        const n: usize = self.recent_n;
        if (n < 6) return n;
        const first = (@as(usize, self.recent_at) + (JUMP_WINDOW + 1) + 1 - n) % (JUMP_WINDOW + 1);
        const t0 = self.recent[first];
        var t: [JUMP_WINDOW + 1]f64 = undefined;
        for (0..n) |k| t[k] = @floatFromInt(self.recent[(first + k) % (JUMP_WINDOW + 1)] - t0);
        var knee: usize = n - 3;
        var least = std.math.inf(f64);
        var s: usize = 2;
        while (s + 3 <= n) : (s += 1) {
            const sse = line_sse(t[0 .. s + 1]) + line_sse(t[s..n]);
            if (sse < least) {
                least = sse;
                knee = s;
            }
        }
        return n - knee;
    }

    /// The squared distance of the points (k, t[k]) from their least-squares line.
    fn line_sse(t: []const f64) f64 {
        const n: f64 = @floatFromInt(t.len);
        var sk: f64 = 0;
        var st: f64 = 0;
        var skk: f64 = 0;
        var skt: f64 = 0;
        var stt: f64 = 0;
        for (t, 0..) |v, i| {
            const k: f64 = @floatFromInt(i);
            sk += k;
            st += v;
            skk += k * k;
            skt += k * v;
            stt += v * v;
        }
        const vk = skk - sk * sk / n;
        if (vk <= 0) return 0;
        const ckt = skt - sk * st / n;
        return @max(0.0, stt - st * st / n - ckt * ckt / vk);
    }

    /// The catching phase anew, from the last `count` ticks remembered.
    fn acquire_from_recent(self: *ClockIn, count: usize) void {
        const n = @min(count, @as(usize, self.recent_n));
        const first = (@as(usize, self.recent_at) + JUMP_WINDOW + 1 - (n - 1)) % (JUMP_WINDOW + 1);
        self.acq_t0 = self.recent[first];
        self.acq_n = 0;
        self.acq_sk = 0;
        self.acq_st = 0;
        self.acq_skk = 0;
        self.acq_skt = 0;
        self.off_count = 0;
        self.errs_n = 0;
        for (0..n) |k| self.acq_add(self.recent[(first + k) % (JUMP_WINDOW + 1)]);
        self.acq_fit();
        // The window keeps only the new tempo's ticks: its test would tell
        // the same change again while older ones are in it.
        self.recent_n = @intCast(n);
    }

    fn acq_add(self: *ClockIn, t_ns: i64) void {
        const k: f64 = @floatFromInt(self.acq_n);
        const x: f64 = @floatFromInt(t_ns - self.acq_t0);
        self.acq_sk += k;
        self.acq_st += x;
        self.acq_skk += k * k;
        self.acq_skt += k * x;
        self.acq_n += 1;
    }

    /// The period and the last tick's time from the line through the phase's ticks.
    fn acq_fit(self: *ClockIn) void {
        const n: f64 = @floatFromInt(self.acq_n);
        const t0: f64 = @floatFromInt(self.acq_t0);
        if (self.acq_n >= 2) {
            const den = n * self.acq_skk - self.acq_sk * self.acq_sk;
            const slope = (n * self.acq_skt - self.acq_sk * self.acq_st) / den;
            const at0 = (self.acq_st - slope * self.acq_sk) / n;
            self.period = clamp_period(slope);
            self.last_ns = t0 + at0 + slope * (n - 1.0);
        } else {
            self.last_ns = t0;
        }
        self.next_ns = self.last_ns + self.period;
        self.publish();
    }

    fn publish(self: *ClockIn) void {
        const s = self.seq.fetchAdd(1, .acquire); // odd: writing
        self.shown_tick_ns.store(@intFromFloat(self.last_ns), .monotonic);
        self.shown_period.store(@bitCast(self.period), .monotonic);
        self.shown_ticks.store(self.song.ticks, .monotonic);
        self.shown_count.store(self.count, .monotonic);
        self.shown_moves.store(self.song.moves, .monotonic);
        self.shown_moved_ns.store(self.moved_ns, .monotonic);
        self.shown_entry.store(self.song.entry, .monotonic);
        self.shown_flags.store(@as(u8, @intFromBool(self.seen >= 2)) | @as(u8, @intFromBool(self.song.running)) << 1 | @as(u8, @intFromBool(self.song.waiting)) << 2 | @as(u8, @intFromBool(self.song.stopped)) << 3, .monotonic);
        self.seq.store(s +% 2, .release);
    }

    /// The state for the thread that runs the clock.
    pub fn now(self: *const ClockIn) Snapshot {
        return .{
            .tick_ns = @intFromFloat(self.last_ns),
            .period_ns = self.period,
            .ticks = self.song.ticks,
            .count = self.count,
            .locked = self.seen >= 2,
            .running = self.song.running,
            .waiting = self.song.waiting,
            .stopped = self.song.stopped,
            .moves = self.song.moves,
            .moved_ns = self.moved_ns,
            .entry = self.song.entry,
        };
    }

    /// The latest snapshot (any other thread). Null only if the writer kept
    /// writing through every try (it writes once a tick: never in practice).
    pub fn read(self: *const ClockIn) ?Snapshot {
        for (0..64) |_| {
            const before = self.seq.load(.acquire);
            if (before & 1 != 0) {
                std.atomic.spinLoopHint();
                continue;
            }
            const flags = self.shown_flags.load(.acquire);
            const copy = Snapshot{
                .tick_ns = self.shown_tick_ns.load(.acquire),
                .period_ns = @bitCast(self.shown_period.load(.acquire)),
                .ticks = self.shown_ticks.load(.acquire),
                .count = self.shown_count.load(.acquire),
                .moves = self.shown_moves.load(.acquire),
                .moved_ns = self.shown_moved_ns.load(.acquire),
                .entry = self.shown_entry.load(.acquire),
                .locked = flags & 1 != 0,
                .running = flags & 2 != 0,
                .waiting = flags & 4 != 0,
                .stopped = flags & 8 != 0,
            };
            if (self.seq.load(.monotonic) == before) return copy;
        }
        return null;
    }
};

fn clamp_period(p: f64) f64 {
    return std.math.clamp(p, 60e9 / (TICKS_PER_BEAT * MAX_BPM), 60e9 / (TICKS_PER_BEAT * MIN_BPM));
}

fn period_of(bpm: f64) f64 {
    return 60e9 / (TICKS_PER_BEAT * bpm);
}

/// The clock that comes into the standalone (one a process; the audio
/// thread runs it, `lead`).
pub var input: ClockIn = .{};
/// What the MIDI device's thread (or JACK's callback) received, and what the
/// WebSocket's clients sent.
pub var device: Inbox = .{};
pub var clients: Inbox = .{};
/// Whether a clock that comes in leads the standalone's tempo (the window's
/// SYNC switch; on: a clock that is sent is followed).
pub var follow: std.atomic.Value(bool) = std.atomic.Value(bool).init(true);
/// Whether the last block followed it, for those who show it.
pub var leading: std.atomic.Value(bool) = std.atomic.Value(bool).init(false);
/// What leads the standalone's engine (the audio thread's own).
var leader: Follower = .{};

/// The audio thread, each block of the standalone (`Follower.lead`).
pub fn lead(engine: anytype, anchor_ns: i64, frames: u32) void {
    leader.lead(engine, anchor_ns, frames);
}

/// The audio thread's side of a clock that comes in: it takes the messages
/// out of the inboxes and runs the loop.
pub const Receiver = struct {
    clock: *ClockIn = &input,
    device: *Inbox = &device,
    clients: *Inbox = &clients,
    /// Whether the clock comes from the clients (else from the device):
    /// while the clock of the one comes, the other's is passed over. Two
    /// clocks at once would be the ticks of both in one loop.
    from_clients: bool = false,
    /// Where the song of each stands, also of the one passed over.
    songs: [2]Song = .{ .{}, .{} },

    pub fn receive(self: *Receiver) void {
        for ([_]*Inbox{ self.device, self.clients }, [_]bool{ false, true }) |from, are_clients| {
            while (from.ring.read()) |m| {
                const song = &self.songs[@intFromBool(are_clients)];
                if (are_clients != self.from_clients) {
                    if (self.clock.now().comes_at(m.at_ns)) {
                        song.take(m);
                        continue;
                    }
                    // Its song may have begun while it was passed over.
                    self.from_clients = are_clients;
                    self.clock.take_over(song.*);
                }
                song.take(m);
                self.clock.take(m);
            }
        }
    }
};

/// How far before a tick that has not come a block that must not reach it ends.
const JUST_BEFORE: f64 = 1e-6;
/// How far after a tick a block that must not play it again begins: more
/// than the arpeggiator and the sequencer take for on the grid (1e-6 of a
/// step, the longest 4 beats).
const JUST_AFTER: f64 = 1e-5;
/// A clock this much (a share) outside the engine's tempi gives no position:
/// the engine runs at its slowest or fastest, and a beat that ran at another
/// tempo would be set anew again and again, steps left out or played twice.
/// Within it the pull (MAX_PULL_BEATS) makes up for it, up to blocks of
/// 1024 frames at 48 kHz and 300 bpm.
const RANGE_MARGIN: f64 = 0.004;

/// Below this the beat lead() gives is pulled to the clock's; beyond it (a
/// new tempo, told a tick or two after it began) the song runs slower or
/// faster until it is there.
pub const RESYNC_BEATS: f64 = 0.5 / TICKS_PER_BEAT;
/// Beyond this (ticks lost by the dozen) the beat is set anew.
const CATCH_UP_BEATS: f64 = 0.25;
/// The most the song hurries to catch up, as a share of the tempo.
const MAX_RUN: f64 = 2.0;
/// The most the beat is pulled towards the clock in one block. The engine
/// takes a host's position that differs from its own count by more than
/// ARP_JUMP_BEATS (1e-3 beat, engine.zig) as a relocation of the
/// arpeggiator and sequencer: a clock's estimate that jitters by a
/// millisecond from block to block would relocate them every block (steps
/// played twice or left out). Pulled by at most this, the engine's count
/// runs on with the tempo and is never relocated by jitter; 0.18 beat a
/// second at 128 frames and 48 kHz.
pub const MAX_PULL_BEATS: f64 = 5e-4;
/// The share of the difference taken each block (about 60 ms at 2.7 ms blocks).
const PULL: f64 = 0.05;

/// What the engine is told of a block: the beat of its first sample, and the
/// share of the tempo the song runs through it with (0 stands, 1 the tempo).
pub const Place = struct { beat: f64, run: f64 = 1.0 };

/// The place of a block whose first sample is at `target` on the clock, from
/// `predicted`, where the engine's own count stands (the last block's beat
/// moved on). `step`: the beats the tempo takes it on.
///
/// Where the two are far apart the beat does not jump: set back it would play
/// a step again, set on it would leave one out, and either cuts the note that
/// sounds. The song stands, or runs up to twice as fast, until they meet.
pub fn steer(predicted: f64, target: f64, step: f64) Place {
    const err = target - predicted;
    if (@abs(err) > CATCH_UP_BEATS) return .{ .beat = target };
    if (@abs(err) > RESYNC_BEATS) return .{ .beat = predicted, .run = std.math.clamp(1.0 + err / step, 0.0, MAX_RUN) };
    return .{ .beat = predicted + std.math.clamp(err * PULL, -MAX_PULL_BEATS, MAX_PULL_BEATS) };
}

/// Gives the engine tempo and beat of the clock the receiver reads.
pub const Follower = struct {
    receiver: Receiver = .{},
    follow: *const std.atomic.Value(bool) = &follow,
    shown: *std.atomic.Value(bool) = &leading,
    /// Whether the last block followed it.
    was_leading: bool = false,
    /// The beat for the next block by the engine's tempo, and whether there
    /// is one (see `steer`); the beat given last.
    next_beat: f64 = 0,
    have_beat: bool = false,
    given_beat: f64 = 0,
    /// The last Start (Continue, song position) it knows of, and whether the
    /// first tick after that has yet to be played.
    known_moves: ?u32 = null,
    entering: bool = false,
    /// What the engine was told last: the clock that led it was stopped.
    stopped: bool = false,

    /// Each block: the clock's tempo and beat for `engine` (anything with
    /// `set_host_tempo` and `set_host_position`, as the plugin feeds them
    /// from its host, `set_host_run` and `set_host_stopped`), while a clock
    /// comes and `follow` is on; the engine's own tempo again once it stops
    /// coming. `anchor_ns` ends the period the block stands for.
    pub fn lead(self: *Follower, engine: anytype, anchor_ns: i64, frames: u32) void {
        self.receiver.receive();
        const rate: f64 = @max(@as(f64, @floatCast(engine.sample_rate)), 1.0);
        const span_ns: i64 = @intFromFloat(@as(f64, @floatFromInt(frames)) * 1e9 / rate);
        const start_ns = anchor_ns - span_ns;
        const clock = self.receiver.clock.now();
        if (!self.follow.load(.monotonic) or !clock.alive_at(start_ns)) {
            self.have_beat = false;
            self.known_moves = null;
            // A clock that sends Stop and then no more ticks is gone, but
            // its Stop holds: nothing starts by itself because of it.
            const stopped = self.follow.load(.monotonic) and clock.stopped and (self.was_leading or self.stopped);
            if (stopped != self.stopped) {
                engine.set_host_stopped(stopped);
                self.stopped = stopped;
            }
            if (self.was_leading) {
                engine.set_host_tempo(0.0);
                engine.set_host_position(null);
                self.was_leading = false;
                self.shown.store(false, .monotonic);
            }
            return;
        }
        const bpm = clock.bpm();
        engine.set_host_tempo(bpm);
        const in_range = bpm >= ENGINE_MIN_BPM * (1.0 - RANGE_MARGIN) and bpm <= ENGINE_MAX_BPM * (1.0 + RANGE_MARGIN);
        if (clock.running and in_range) {
            // The engine's tempo is the clock's, clamped as set_host_tempo clamps it.
            const tempo = std.math.clamp(bpm, ENGINE_MIN_BPM, ENGINE_MAX_BPM);
            const step = @as(f64, @floatFromInt(frames)) * tempo / (60.0 * rate);
            const at = self.place(clock, start_ns, step);
            self.given_beat = at.beat;
            engine.set_host_position(at.beat);
            engine.set_host_run(at.run);
            self.next_beat = at.beat + step * at.run;
            self.have_beat = true;
        } else {
            engine.set_host_position(null);
            self.have_beat = false;
        }
        self.was_leading = true;
        self.shown.store(true, .monotonic);
    }

    /// Where a block that begins at `start_ns` stands, and how fast the song
    /// runs through it, where the tempo alone would take it `step` beats on.
    fn place(self: *Follower, clock: Snapshot, start_ns: i64, step: f64) Place {
        if (clock.moves != self.known_moves) {
            // Start, Continue, a song position: the one place the beat may jump.
            self.known_moves = clock.moves;
            self.entering = true;
            self.have_beat = false;
        }
        const on_clock = clock.beat_at(start_ns);
        const next_tick = @as(f64, @floatFromInt(clock.ticks + 1)) / TICKS_PER_BEAT;
        // After the tick before the one awaited: that one was played, or is none of the song's.
        const after_last = next_tick - 1.0 / TICKS_PER_BEAT + JUST_AFTER;
        if (clock.waiting) {
            // It stands a block before the tick awaited, so that the block
            // the tick falls in plays it at the clock's time for it.
            const stand = @max(after_last, next_tick - step - JUST_BEFORE);
            const beat = std.math.clamp(if (self.have_beat) self.next_beat else on_clock, after_last, stand);
            return .{ .beat = beat, .run = std.math.clamp((stand - beat) / step, 0.0, 1.0) };
        }
        if (self.entering) {
            // It came: the block plays it, at the clock's time for it, or at
            // its own start when that has passed.
            self.entering = false;
            const first = @as(f64, @floatFromInt(clock.entry)) / TICKS_PER_BEAT;
            // Or long ago: the clock is taken up while its song runs.
            if (on_clock - first > step + 1.0 / TICKS_PER_BEAT) return .{ .beat = on_clock };
            const from = @max(@min(on_clock, first), first - 1.0 / TICKS_PER_BEAT + JUST_AFTER, if (self.have_beat) self.given_beat else -std.math.inf(f64));
            // A block longer than a tick begins later in the song than the
            // clock has it: slower, it still plays the tick at its time.
            return .{ .beat = from, .run = if (on_clock < from and from < first) (first - from) / (first - on_clock) else 1.0 };
        }
        if (!self.have_beat) return .{ .beat = @min(on_clock, next_tick) };
        // One tick came, its tempo is the next one's to say: on at the tempo
        // held, and it waits just before the next.
        if (!clock.locked) return up_to(self.next_beat, next_tick, step);
        return steer(self.next_beat, on_clock, step);
    }

    /// On from `beat` at the tempo, but not as far as `tick`.
    fn up_to(beat: f64, tick: f64, step: f64) Place {
        return .{ .beat = beat, .run = std.math.clamp((tick - JUST_BEFORE - beat) / step, 0.0, 1.0) };
    }
};

/// Whether the standalone sends a clock of its own (the window's CLK OUT
/// switch; off until switched on).
pub var send: std.atomic.Value(bool) = std.atomic.Value(bool).init(false);

/// The first tick comes at least so long after Start: devices take that long
/// to get ready (recommended by the MIDI 1.0 specification).
pub const START_LEAD_NS: f64 = 1.0e6;

/// When the ticks of a clock that is sent fall: the sending thread asks
/// for the next byte and the time to send it at, sleeps until then
/// (an absolute deadline, so no error adds up) and sends it. Kept apart
/// from the thread so it can be tested without one.
pub const Schedule = struct {
    /// The time of the next tick (ns, CLOCK_MONOTONIC), kept as f64 so the
    /// rounding of each period to a nanosecond does not add up.
    next_ns: f64 = 0,
    sending: bool = false,
    /// When the last tick actually went out (`sent`), -inf before the first.
    last_ns: f64 = -std.math.inf(f64),
    /// When that tick was planned: its lateness is last_ns less this.
    last_planned: f64 = -std.math.inf(f64),

    pub const Step = struct { byte: u8, at_ns: i64 };

    /// What to send next, given whether sending is on, the tempo the engine
    /// runs with and the time now. Start (0xFA) when sending begins, then a
    /// tick every 1/24 beat at the tempo of the moment each is sent; Stop
    /// (0xFC) when sending ends; null while off (look again later).
    pub fn next(self: *Schedule, on: bool, bpm: f64, now_ns: i64) ?Step {
        if (!on) {
            if (!self.sending) return null;
            self.sending = false;
            return .{ .byte = 0xFC, .at_ns = now_ns };
        }
        if (!self.sending) {
            self.sending = true;
            // The first tick is beat 0.
            self.next_ns = @as(f64, @floatFromInt(now_ns)) + START_LEAD_NS;
            self.last_ns = -std.math.inf(f64);
            self.last_planned = -std.math.inf(f64);
            return .{ .byte = 0xFA, .at_ns = now_ns };
        }
        var planned = self.next_ns;
        const held = std.math.clamp(if (bpm == bpm) bpm else DEFAULT_BPM, MIN_BPM, MAX_BPM);
        const period = period_of(held);
        // The ticks keep their plan: a tick that went out late (the thread
        // woke late from its sleep, the machine was busy) is followed by
        // the next at its planned time, but never sooner than half a
        // period after the late one; the plan itself does not move, so the
        // tempo a follower reads does not fall under load. A thread that
        // asks a whole period or more late (a tick missed) goes on from
        // now instead, the next a whole period on: catching up the missed
        // ticks would be a burst, a jump of tempo to whoever follows the
        // clock (ticks bunched by a late wake of 50 ms read as 5000
        // instead of 600 bpm); a late tick is one longer period, which a
        // follower's filter smooths. Every tick is still sent.
        const now: f64 = @floatFromInt(now_ns);
        // The tick before went out a whole period or more after its plan
        // (a wake from the sleep that late): the plan goes on from it.
        if (self.last_ns - self.last_planned >= period) planned = @max(planned, self.last_ns + period);
        self.next_ns = if (now - planned >= period) now + period else planned + period;
        const soonest = self.last_ns + @floor(period / 2.0) + 1.0;
        const at: i64 = @intFromFloat(@round(@max(planned, soonest)));
        self.last_planned = planned;
        return .{ .byte = 0xF8, .at_ns = at };
    }

    /// The time a byte actually went out: the thread asks `next` before it
    /// sleeps to the tick's time, and a late wake from that sleep is seen
    /// only here (under load a wake 2.6 ms late put two ticks 1.6 ms apart
    /// at 600 bpm).
    /// Only ticks count: the first keeps its own distance from Start.
    pub fn sent(self: *Schedule, byte: u8, at_ns: i64) void {
        if (byte == 0xF8) self.last_ns = @floatFromInt(at_ns);
    }
};

/// Where a clock that is sent goes: opened when sending is switched on,
/// closed again when it is off (a MIDI port held open by the synth while
/// it sends nothing would be taken from other programs).
pub const Port = struct {
    open: *const fn () ?*anyopaque,
    /// False when the byte did not go out: the device is gone.
    write: *const fn (port: *anyopaque, byte: u8) bool,
    close: *const fn (port: *anyopaque) void,
};

/// The thread that sends the clock to `port`; the tempo is read from the
/// engine's `tempo_shown` (the bits of an f32, below zero while a host or
/// a clock leads it).
pub const Sender = struct {
    port: Port,
    tempo: *const std.atomic.Value(u32),
    /// The switch it follows: the window's CLOCK OUT (`send`); a test its own.
    on: *const std.atomic.Value(bool) = &send,
    running: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    thread: ?std.Thread = null,
    /// Whether there is a port the clock goes out through (UI).
    port_open: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    /// Whether its thread runs at SCHED_FIFO (false without the right: a
    /// busy machine then wakes it late).
    fifo: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    /// When the byte now written was planned (the schedule's at_ns).
    planned_ns: std.atomic.Value(i64) = std.atomic.Value(i64).init(0),

    pub fn start(self: *Sender) void {
        self.running.store(true, .release);
        self.thread = std.Thread.spawn(.{}, run, .{self}) catch |err| blk: {
            std.debug.print("midi clock: no sending thread ({s})\n", .{@errorName(err)});
            break :blk null;
        };
    }

    pub fn stop(self: *Sender) void {
        self.running.store(false, .release);
        if (self.thread) |t| t.join();
        self.thread = null;
    }

    /// The device does not take a byte any more.
    fn lose(self: *Sender, out: *?*anyopaque, port: *anyopaque) void {
        std.debug.print("midi clock: the MIDI output is gone\n", .{});
        self.port.close(port);
        out.* = null;
        self.port_open.store(false, .release);
    }

    fn run(self: *Sender) void {
        // Below the audio thread, beside the MIDI reader.
        self.fifo.store(@import("rt.zig").setThreadFifo(60), .release);
        var schedule = Schedule{};
        var out: ?*anyopaque = null;
        var said_none = false;
        var open_next_ns: i64 = 0;
        while (self.running.load(.acquire)) {
            const on = self.on.load(.acquire);
            // None there, or it was unplugged: looked for again each second.
            if (on and out == null and nowNs() >= open_next_ns) {
                open_next_ns = nowNs() + std.time.ns_per_s;
                out = self.port.open();
                self.port_open.store(out != null, .release);
                if (out == null and !said_none) std.debug.print("midi clock: no MIDI output to send the clock to\n", .{});
                said_none = out == null;
            }
            if (!on) {
                open_next_ns = 0;
                said_none = false;
            }
            const port = out orelse {
                std.Thread.sleep(20 * std.time.ns_per_ms);
                continue;
            };
            const bpm: f64 = @abs(@as(f32, @bitCast(self.tempo.load(.acquire))));
            const step = schedule.next(on, bpm, nowNs()) orelse {
                self.port.close(port);
                out = null;
                self.port_open.store(false, .release);
                continue;
            };
            sleep_until(step.at_ns);
            self.planned_ns.store(step.at_ns, .release);
            if (!self.port.write(port, step.byte)) {
                // Whoever is there when it comes back is started anew.
                self.lose(&out, port);
                schedule = .{};
                continue;
            }
            schedule.sent(step.byte, nowNs());
        }
        if (out) |port| {
            // Stopped while sending: the receivers stop as well.
            if (schedule.sending) _ = self.port.write(port, 0xFC);
            self.port.close(port);
        }
        self.port_open.store(false, .release);
    }
};

fn nowNs() i64 {
    const ts = std.posix.clock_gettime(.MONOTONIC) catch return 0;
    return @as(i64, ts.sec) * std.time.ns_per_s + ts.nsec;
}

fn sleep_until(t_ns: i64) void {
    if (t_ns <= nowNs()) return;
    const ts = std.os.linux.timespec{ .sec = @divTrunc(t_ns, std.time.ns_per_s), .nsec = @rem(t_ns, std.time.ns_per_s) };
    while (true) {
        const rc = std.os.linux.clock_nanosleep(.MONOTONIC, .{ .ABSTIME = true }, &ts, null);
        // Interrupted by a signal: sleep on to the same deadline.
        if (std.os.linux.E.init(rc) != .INTR) return;
    }
}

// ── Tests ─────────────────────────────────────────────────────────────

const testing = std.testing;

test "midi clock: a jump from 150 to 100 bpm is caught from the tick it changed at: the new tempo at once, no beat of a tempo between" {
    for ([_]i64{ 0, 1_000_000 }) |jitter| {
        var c = ClockIn{};
        _ = c.feed(0xFA, 0);
        const t = send_ticks(&c, 0, 150.0, 96, jitter, 5);
        // Six ticks of 100 bpm: the jump is seen (twice off) and caught
        // from its knee, not from a line through both tempi.
        const t2 = send_ticks(&c, t, 100.0, 6, jitter, 6);
        const tol: f64 = if (jitter == 0) 0.05 else 2.0;
        const after6 = c.read().?.bpm();
        try testing.expectApproxEqAbs(@as(f64, 100.0), after6, tol);
        // A beat later, still catching from the knee: within a tenth of a bpm (no jitter: a hundredth).
        _ = send_ticks(&c, t2, 100.0, 24, jitter, 7);
        std.debug.print("\n  150 to 100 bpm, jitter {d} ms: after 6 ticks {d:.4} bpm, a beat later {d:.4}\n", .{ @divTrunc(jitter, 1_000_000), after6, c.read().?.bpm() });
        try testing.expectApproxEqAbs(@as(f64, 100.0), c.read().?.bpm(), @as(f64, if (jitter == 0) 0.01 else 0.3));
    }
}

test "midi clock: the knee of two tempi in the window is the tick they meet at" {
    for ([_]usize{ 3, 4, 6, 9 }) |after| {
        var c = ClockIn{};
        const before = JUMP_WINDOW + 1 - after;
        var tt: i64 = 1_000_000_000;
        for (0..before) |_| {
            c.remember(tt);
            tt += @intFromFloat(period_of(150.0));
        }
        // The last tick of 150 bpm is the knee; `after - 1` intervals of 100 bpm follow.
        tt -= @intFromFloat(period_of(150.0));
        for (1..after) |_| {
            tt += @intFromFloat(period_of(100.0));
            c.remember(tt);
        }
        try testing.expectEqual(after, c.ticks_since_change());
    }
}

test "midi clock: a tick 15 ms late does not stop the beat: it runs on between the ticks and stays within a tenth of a tick of the clock's" {
    var c = ClockIn{};
    _ = c.feed(0xFA, 0);
    const period = period_of(120.0);
    const due = send_ticks(&c, 0, 120.0, 48, 0, 8);
    // From half a tick before the next tick is due until it comes, 15 ms
    // (0.72 of a tick) late. Held at the next tick (the old reading), the
    // beat would stand still from `due` on and fall 0.72 tick behind.
    const from = due - @as(i64, @intFromFloat(period / 2.0));
    const r0 = c.read().?.beat_at(from);
    const beat_per_ns = 1.0 / (24.0 * period);
    var last = r0;
    var worst: f64 = 0;
    var at = from + 1_000_000;
    while (at <= due + 15_000_000) : (at += 1_000_000) {
        const beat = c.read().?.beat_at(at);
        try testing.expect(beat > last);
        last = beat;
        worst = @max(worst, @abs(beat - (r0 + @as(f64, @floatFromInt(at - from)) * beat_per_ns)));
    }
    try testing.expect(worst < 0.1 / 24.0);
    // The late tick comes, then the clock on time: the beat stays with it.
    _ = c.feed(0xF8, due + 15_000_000);
    _ = send_ticks(&c, due + @as(i64, @intFromFloat(period)), 120.0, 4, 0, 9);
    const check = due + @as(i64, @intFromFloat(4.5 * period));
    const want = r0 + @as(f64, @floatFromInt(check - from)) * beat_per_ns;
    try testing.expectApproxEqAbs(want, c.read().?.beat_at(check), 0.1 / 24.0);
}

test "midi clock: a lost tick: the beat runs on within a 24th of a beat while it is missing, and is the clock's again from the next tick that comes" {
    for ([_]i64{ 0, 1_000_000 }) |jitter| {
        var c = ClockIn{};
        _ = c.feed(0xFA, 0);
        const period = period_of(120.0);
        var rng = std.Random.DefaultPrng.init(21);
        // Tick i is due at i periods; tick 60 never comes.
        var i: usize = 0;
        while (i < 90) : (i += 1) {
            if (i == 60) continue;
            const j: i64 = if (jitter > 0) rng.random().intRangeAtMost(i64, -jitter, jitter) else 0;
            const at = @as(i64, @intFromFloat(period * @as(f64, @floatFromInt(i)))) + j;
            // While tick 60 is missing (from when it was due until 61
            // comes): the beat read every ms against the clock's.
            if (i == 61) {
                var t: i64 = @intFromFloat(period * 60.0);
                while (t < at) : (t += 1_000_000) {
                    const truth = @as(f64, @floatFromInt(t)) / (24.0 * period);
                    try testing.expect(@abs(c.read().?.beat_at(t) - truth) <= 1.0 / 24.0);
                }
            }
            _ = c.feed(0xF8, at);
            if (i == 61) {
                // From the next tick that comes: the clock's position.
                const t = at + @as(i64, @intFromFloat(period / 2.0));
                const truth = @as(f64, @floatFromInt(t)) / (24.0 * period);
                try testing.expectApproxEqAbs(truth, c.read().?.beat_at(t), 0.1 / 24.0);
            }
        }
        // Ticks 1 to 89 (the first is the start's), the lost one counted.
        try testing.expectEqual(@as(i64, 89), c.read().?.ticks);
        try testing.expectEqual(@as(u32, 1), c.lost);
        try testing.expectEqual(@as(u32, 0), c.jumps);
        try testing.expectApproxEqAbs(@as(f64, 120.0), c.read().?.bpm(), 0.1);
    }
}

test "midi clock: the tempo halved looks like a lost tick for one tick; the next tells it, the count is taken back" {
    var c = ClockIn{};
    _ = c.feed(0xFA, 0);
    const t = send_ticks(&c, 0, 120.0, 60, 0, 5);
    const before = c.read().?.ticks;
    _ = send_ticks(&c, t + @as(i64, @intFromFloat(period_of(60.0))) - @as(i64, @intFromFloat(period_of(120.0))), 60.0, 8, 0, 6);
    try testing.expectEqual(before + 8, c.read().?.ticks);
    try testing.expectEqual(@as(u32, 0), c.lost);
    try testing.expectApproxEqAbs(@as(f64, 60.0), c.read().?.bpm(), 0.5);
}

test "midi clock: a late tick read together with the next, or just before it, stops neither tempo nor count" {
    const period = period_of(120.0);
    // How long after the late ones the next comes: at the same time (one
    // read gives all its bytes one time), or 0.1 ms on; how many are late.
    for ([_]i64{ 0, 100_000 }) |apart| for ([_]usize{ 1, 2 }) |late| {
        var c = ClockIn{};
        _ = c.feed(0xFA, 0);
        var off: f64 = 0;
        var ahead: i64 = 0;
        for (0..480) |i| {
            // Of sixteen ticks the last `late` before the sixteenth wait for it.
            const waits = if (i % 16 >= 15 - late and i % 16 < 15) 15 - i % 16 else 0;
            const at = period * @as(f64, @floatFromInt(i + waits + 1));
            _ = c.feed(0xF8, @as(i64, @intFromFloat(at)) - apart * @as(i64, @intCast(waits)));
            if (i < 96) continue;
            const s = c.read().?;
            try testing.expect(s.locked);
            off = @max(off, @abs(s.bpm() - 120.0));
            // The first late one says that its time is the next one's: no tick more than those on the way.
            ahead = @max(ahead, s.ticks - @as(i64, @intCast(i)));
            if (waits == 0) try testing.expectEqual(@as(i64, @intCast(i)), s.ticks);
        }
        std.debug.print("\n  {d} late, {d} us apart: at most {d:.4} bpm off, {d} ticks ahead, {d} taken for lost\n", .{ late, @divTrunc(apart, 1000), off, ahead, c.lost });
        // One error of a period moves the loop's period by omega squared of
        // it: the late ones' waits, 1 to `late` periods, add up to this at most.
        const omega = 2.0 * std.math.pi * BANDWIDTH;
        const waited: f64 = @floatFromInt(late * (late + 1) / 2);
        try testing.expect(off <= 120.0 * omega * omega * waited);
        // And back: the loop's errors fall by exp(-omega / sqrt 2) a tick
        // (damping 0.707), the period's own and what the phase left behind,
        // b times the waits. Four beats of ticks in time leave this.
        for (480..480 + 96) |i| _ = c.feed(0xF8, @intFromFloat(period * @as(f64, @floatFromInt(i + 1))));
        const left = 120.0 * omega * omega * waited * (1.0 + std.math.sqrt2) * @exp(-96.0 * omega / std.math.sqrt2);
        const after = @abs(c.read().?.bpm() - 120.0);
        std.debug.print("  four beats later {d:.5} bpm off (at most {d:.5})\n", .{ after, left });
        try testing.expect(after <= left);
        try testing.expect(ahead <= @as(i64, @intCast(late)));
        try testing.expectEqual(@as(u32, 0), c.lost);
        try testing.expectEqual(@as(u32, 0), c.jumps);
    };
}

/// A clock at `bpm` with a jitter of up to `jitter_ns` either way (a fixed
/// pseudo-random sequence), `count` ticks from `t0`, fed to `c`.
fn send_ticks(c: *ClockIn, t0: i64, bpm: f64, count: usize, jitter_ns: i64, seed: u64) i64 {
    var rng = std.Random.DefaultPrng.init(seed);
    const period = period_of(bpm);
    var t: i64 = t0;
    for (0..count) |i| {
        const ideal = t0 + @as(i64, @intFromFloat(period * @as(f64, @floatFromInt(i))));
        const j: i64 = if (jitter_ns > 0) rng.random().intRangeAtMost(i64, -jitter_ns, jitter_ns) else 0;
        t = ideal + j;
        _ = c.feed(0xF8, t);
    }
    return t0 + @as(i64, @intFromFloat(period * @as(f64, @floatFromInt(count))));
}

test "midi clock: 120 bpm with a millisecond of jitter on every tick is read to a tenth of a bpm" {
    var c = ClockIn{};
    _ = c.feed(0xFA, 0);
    // Four seconds of ticks, each up to 1 ms early or late (a USB clock).
    _ = send_ticks(&c, 1_000_000, 120.0, 192, 1_000_000, 1);
    const s = c.read().?;
    try testing.expect(s.locked and s.running);
    try testing.expectApproxEqAbs(@as(f64, 120.0), s.bpm(), 0.1);
    // The last interval alone would be off by up to 2 ms in 20.8: 10 %.
    // 192 ticks after Start: beat 191/24 at the last tick.
    try testing.expectEqual(@as(i64, 191), s.ticks);
}

test "midi clock: a jump from 120 to 140 bpm is taken within 6 ticks, not seconds" {
    var c = ClockIn{};
    _ = c.feed(0xFA, 0);
    const t = send_ticks(&c, 0, 120.0, 96, 0, 2);
    const t2 = send_ticks(&c, t, 140.0, 6, 0, 3);
    const after6 = c.read().?.bpm();
    try testing.expectApproxEqAbs(@as(f64, 140.0), after6, 0.5);
    // Told once, and not again while the old tempo's ticks leave the window.
    _ = send_ticks(&c, t2, 140.0, 30, 0, 4);
    std.debug.print("\n  120 to 140 bpm: after 6 ticks {d:.4} bpm, 30 ticks later {d:.4}, told {d} time(s)\n", .{ after6, c.read().?.bpm(), c.jumps });
    try testing.expectEqual(@as(u32, 1), c.jumps);
    try testing.expectApproxEqAbs(@as(f64, 140.0), c.read().?.bpm(), 0.05);
    // And a ramp: 100 to 110 over 4 s, followed to a bpm as it moves.
    var r = ClockIn{};
    _ = r.feed(0xFA, 0);
    var tt: f64 = 0;
    for (0..400) |i| {
        const bpm = 100.0 + 10.0 * @as(f64, @floatFromInt(i)) / 400.0;
        tt += period_of(bpm);
        _ = r.feed(0xF8, @intFromFloat(tt));
    }
    try testing.expectApproxEqAbs(@as(f64, 110.0), r.read().?.bpm(), 1.0);
}

test "midi clock: start, the song position, stop and continue; a clock that stops is lost" {
    var c = ClockIn{};
    // The Song Position Pointer: sixteenth 32 is beat 8 (bar 3 in 4/4).
    _ = c.feed(0xF2, 0);
    _ = c.feed(32, 0);
    _ = c.feed(0, 0);
    // The pointer names the next tick: the one before it is shown.
    try testing.expectEqual(@as(i64, 191), c.read().?.ticks);
    _ = c.feed(0xFB, 0);
    const t = send_ticks(&c, 0, 120.0, 24, 0, 4);
    var s = c.read().?;
    try testing.expect(s.running);
    // A beat on: the tick before beat 9.
    try testing.expectEqual(@as(i64, 9 * 24 - 1), s.ticks);
    _ = c.feed(0xFC, t);
    s = c.read().?;
    try testing.expect(!s.running);
    // No tick for a second at 120 bpm (48 periods): lost.
    try testing.expect(s.heard_at(t));
    try testing.expect(!s.heard_at(t + std.time.ns_per_s));
    // Other bytes are not the clock's; a note between the pointer's bytes ends it.
    try testing.expect(!c.feed(0x90, 0));
    try testing.expect(c.feed(0xF8, t + 2 * std.time.ns_per_s));
}

test "midi clock: the reader gets a whole snapshot while the writer feeds" {
    var c = ClockIn{};
    const Writer = struct {
        fn run(clock: *ClockIn) void {
            var t: i64 = 0;
            for (0..20000) |_| {
                t += 20_833_333;
                _ = clock.feed(0xF8, t);
            }
        }
    };
    const th = try std.Thread.spawn(.{}, Writer.run, .{&c});
    var reads: usize = 0;
    while (reads < 20000) : (reads += 1) {
        const s = c.read() orelse continue;
        // A torn snapshot would pair a tick count with another's time.
        if (s.locked) try testing.expect(s.period_ns > 20_000_000 and s.period_ns < 21_700_000);
    }
    th.join();
    try testing.expectApproxEqAbs(@as(f64, 120.0), c.read().?.bpm(), 0.01);
}

test "midi clock: every tempo from 20 to 300 bpm is caught within two beats, fresh, after a pause and after a jump from any other" {
    const p: i64 = std.time.ns_per_s;
    var caught: usize = 0;
    var worst: f64 = 0;
    for ([_]i64{ 0, 1_000_000 }) |jitter| {
        // From: 0 is a fresh clock (it holds 120). Pause: none, or 5 s.
        for ([_]f64{ 0, 20, 45, 120, 174, 200, 240, 300 }) |from| for ([_]i64{ 0, 5 * p }) |pause| {
            var bpm: f64 = 20.0;
            while (bpm <= 300.0) : (bpm += 7.0) {
                var c = ClockIn{};
                var t: i64 = p;
                var count: i64 = 0;
                _ = c.feed(0xFA, t);
                if (from > 0) {
                    t = send_ticks(&c, t, from, 72, jitter, 31) + pause;
                    count += 72;
                }
                // Two beats: the ticks' own jitter moves a line through a
                // beat by 0.2 % at 300 bpm; a listener hears some 2 %.
                _ = send_ticks(&c, t, bpm, 48, jitter, 32);
                count += 48;
                const s = c.read().?;
                const off = @abs(s.bpm() - bpm) / bpm;
                if (!s.locked or off > 0.01 or s.ticks != count - 1) {
                    std.debug.print("\n  from {d:.0} bpm, pause {d} s, jitter {d} ms, to {d:.0} bpm: locked {}, {d:.3} bpm, tick {d} of {d}\n", .{ from, @divTrunc(pause, p), @divTrunc(jitter, 1_000_000), bpm, s.locked, s.bpm(), s.ticks, count - 1 });
                    return error.TestUnexpectedResult;
                }
                worst = @max(worst, off);
                caught += 1;
            }
        };
    }
    std.debug.print("\n  {d} tempo changes caught, at most {d:.4} % off after two beats\n", .{ caught, worst * 100.0 });
    try testing.expectEqual(@as(usize, 2 * 8 * 2 * 41), caught);
}

test "midi clock: a message goes through an inbox whole while the audio thread reads, none is lost or torn" {
    var box = Inbox{};
    const Writer = struct {
        fn run(b: *Inbox) void {
            for (0..20_000) |i| {
                const n: u14 = @intCast(i % 16384);
                while (b.ring.len() > 500) std.Thread.yield() catch {};
                for ([_]u8{ 0xF2, @intCast(n & 0x7F), @intCast(n >> 7) }) |byte| b.offer(byte, @intCast(i));
            }
        }
    };
    const th = try std.Thread.spawn(.{}, Writer.run, .{&box});
    defer th.join();
    var i: usize = 0;
    var idle: usize = 0;
    while (i < 20_000) {
        const m = box.ring.read() orelse {
            idle += 1;
            if (idle > 100_000_000) return error.NothingCame;
            std.Thread.yield() catch {};
            continue;
        };
        try testing.expectEqual(@as(i64, @intCast(i)), m.at_ns);
        try testing.expectEqual(@as(u16, @intCast(i % 16384)), m.sixteenths);
        i += 1;
    }
}

/// A receiver with a clock and inboxes of its own.
pub const TestRig = struct {
    clock: ClockIn = .{},
    device: Inbox = .{},
    clients: Inbox = .{},
    receiver: Receiver = .{},
    follow: std.atomic.Value(bool) = std.atomic.Value(bool).init(true),
    shown: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    follower: Follower = .{},

    /// Where it stands from now on (it points into itself).
    pub fn setup(self: *TestRig) void {
        self.receiver.clock = &self.clock;
        self.receiver.device = &self.device;
        self.receiver.clients = &self.clients;
        self.follower = .{ .receiver = self.receiver, .follow = &self.follow, .shown = &self.shown };
    }
};

test "midi clock: two sources at once are never one loop: the first that comes is read, the other takes over when it is gone" {
    // The second as fast as the first, each of its ticks between two of the
    // other: while one tick was not enough to hold the place, each took it
    // from the other at every tick, and neither ever gave a tempo.
    for ([_]f64{ 90.0, 120.0 }) |other_bpm| {
        var rig = TestRig{};
        rig.setup();
        const span: i64 = 2_666_667;
        const bpms = [2]f64{ 120.0, other_bpm };
        var next = [2]f64{ 0, 0.5 * period_of(120.0) };
        var at: i64 = 0;
        while (at < 6 * std.time.ns_per_s) : (at += span) {
            for (&next, bpms, 0..) |*tick, bpm, k| {
                // The device's clock ends after three seconds.
                while (tick.* <= @as(f64, @floatFromInt(at))) : (tick.* += period_of(bpm)) {
                    if (k == 0 and at < 3 * std.time.ns_per_s) rig.device.offer(0xF8, @intFromFloat(tick.*));
                    if (k == 1) rig.clients.offer_shared(&.{0xF8}, @intFromFloat(tick.*));
                }
            }
            rig.receiver.receive();
            const s = rig.clock.read().?;
            if (at > std.time.ns_per_s and at < 3 * std.time.ns_per_s) {
                try testing.expect(!rig.receiver.from_clients and s.heard_at(at));
                try testing.expectApproxEqAbs(@as(f64, 120.0), s.bpm(), 0.01);
            }
            if (at > 4 * std.time.ns_per_s) {
                try testing.expect(rig.receiver.from_clients and s.heard_at(at));
                try testing.expectApproxEqAbs(other_bpm, s.bpm(), 0.01);
            }
        }
    }
}

test "midi clock: an inbox nobody empties never holds its writer up: what does not fit is dropped and counted, and the song is in its place again afterwards" {
    const Lost = enum { ticks, restart, position };
    for ([_]Lost{ .ticks, .restart, .position }) |lost| {
        var rig = TestRig{};
        rig.setup();
        // The other inbox's lock held: this writer must not need it.
        rig.clients.writers.lock();
        defer rig.clients.writers.unlock();
        // The clock's song with no message missing.
        var truth = Song{};
        var all = Assembler{};
        const put = struct {
            fn put(r: *TestRig, song: *Song, a: *Assembler, byte: u8, t: i64) void {
                r.device.offer(byte, t);
                if (a.take(byte, t).message) |m| song.take(m);
            }
        }.put;
        const period: i64 = @intFromFloat(period_of(120.0));
        var t: i64 = std.time.ns_per_s;
        put(&rig, &truth, &all, 0xFA, t - 1_000_000);
        // No audio: 511 messages have room, the rest has none.
        var offered: u32 = 1;
        for (0..2000) |k| {
            if (k == 1200) switch (lost) {
                .ticks => {},
                .restart => for ([_]u8{ 0xFC, 0xFA }) |b| {
                    put(&rig, &truth, &all, b, t - 1_000_000);
                    offered += 1;
                },
                .position => {
                    for ([_]u8{ 0xFC, 0xF2, 5, 3, 0xFB }) |b| put(&rig, &truth, &all, b, t - 1_000_000);
                    offered += 3;
                },
            };
            put(&rig, &truth, &all, 0xF8, t);
            t += period;
            offered += 1;
        }
        try testing.expectEqual(offered - 511, rig.device.dropped.load(.monotonic));
        // Audio again: two beats later all is as if nothing had been dropped.
        rig.receiver.receive();
        for (0..48) |_| {
            put(&rig, &truth, &all, 0xF8, t);
            t += period;
            rig.receiver.receive();
        }
        const s = rig.clock.read().?;
        try testing.expect(s.running and s.locked);
        try testing.expectEqual(truth.ticks, s.ticks);
        try testing.expectApproxEqAbs(@as(f64, 120.0), s.bpm(), 0.01);
        try testing.expectEqual(offered - 511, rig.device.dropped.load(.monotonic));
    }
}

test "midi clock: a clock that comes leads the engine's tempo and beat, and lets go when it stops" {
    var rig = TestRig{};
    rig.setup();
    var eng = Told{ .bpm = -1 };
    _ = rig.clock.feed(0xFA, 0);
    const t = send_ticks(&rig.clock, 0, 125.0, 48, 0, 5);
    // A block of 128 (2.667 ms) that begins half a tick after the last tick.
    const last = rig.clock.read().?;
    const anchor = last.tick_ns + @as(i64, @intFromFloat(last.period_ns * 0.5)) + 2_666_667;
    rig.follower.lead(&eng, anchor, 128);
    try testing.expectApproxEqAbs(@as(f64, 125.0), eng.bpm, 0.01);
    // 47 ticks played, the block starts half a tick after the last.
    try testing.expectApproxEqAbs((47.0 + 0.5) / 24.0, eng.beat.?, 1e-3);
    // Stopped: the tempo still, no position.
    _ = rig.clock.feed(0xFC, t);
    rig.follower.lead(&eng, anchor, 128);
    try testing.expect(eng.beat == null and eng.bpm > 0);
    try testing.expect(!eng.stopped);
    // Gone for a second: the engine's own tempo again, and the Stop holds.
    rig.follower.lead(&eng, anchor + std.time.ns_per_s, 128);
    try testing.expectEqual(@as(f64, 0.0), eng.bpm);
    try testing.expect(eng.stopped);
    // Off: never led.
    rig.follow.store(false, .monotonic);
    eng.bpm = -1;
    _ = send_ticks(&rig.clock, t, 125.0, 4, 0, 6);
    rig.follower.lead(&eng, t + 4 * 20_000_000, 128);
    try testing.expectEqual(@as(f64, -1), eng.bpm);
    try testing.expect(!eng.stopped);
}

test "midi clock: lead's beat runs on with the tempo; jitter pulls it by less than a relocation, a new tempo is met without a jump" {
    // 150 bpm, 128 frames at 48 kHz: 0.00667 beat a block.
    const step = 128.0 * 150.0 / (60.0 * 48000.0);
    var beat: f64 = 10.0;
    var prng = std.Random.DefaultPrng.init(7);
    const r = prng.random();
    var worst: f64 = 0.0;
    for (0..2000) |i| {
        const predicted = beat + step;
        // The clock's estimate of the true beat, a millisecond of jitter (0.0025 beat).
        const truth = 10.0 + @as(f64, @floatFromInt(i + 1)) * step;
        const target = truth + (r.float(f64) - 0.5) * 0.005;
        const at = steer(predicted, target, step);
        try testing.expectEqual(@as(f64, 1.0), at.run);
        beat = at.beat;
        worst = @max(worst, @abs(beat - predicted));
        try testing.expect(@abs(beat - truth) < 0.004);
    }
    // engine.zig ARP_JUMP_BEATS is 1e-3: no block's correction reaches it.
    try testing.expect(worst <= MAX_PULL_BEATS);
    try testing.expect(MAX_PULL_BEATS < 1e-3);
    // A tick ahead or behind: no jump, the song stands or hurries until they meet.
    for ([_]f64{ -1.0, 1.0 }) |side| {
        const truth = beat + side / 24.0;
        var at = Place{ .beat = beat };
        var k: f64 = 0;
        while (k < 20) : (k += 1) {
            const went = at.beat + step * at.run;
            at = steer(went, truth + k * step, step);
            try testing.expect(@abs(at.beat - went) <= MAX_PULL_BEATS);
            try testing.expect(at.run >= 0.0 and at.run <= MAX_RUN);
        }
        try testing.expectApproxEqAbs(truth + (k - 1.0) * step, at.beat, RESYNC_BEATS);
    }
    // Dozens of ticks off: set where the clock says.
    try testing.expectEqual(@as(f64, -1.0 / 24.0), steer(beat + step, -1.0 / 24.0, step).beat);
}

test "midi clock: ticks that come late in bursts (up to 12 ms) leave the tempo and the beat steady" {
    // 150 bpm: a tick every 16.7 ms. Each arrives up to 12 ms late, never
    // before the one before it (a thread that was busy passes several at
    // once). The beat read must stay within half a tick (8.3 ms) of the
    // clock's, or lead() sets it anew and the arpeggiator relocates; a steady lateness of the mean delay is the
    // path's latency, as with any MIDI.
    var c = ClockIn{};
    _ = c.feed(0xFA, 0);
    var rng = std.Random.DefaultPrng.init(11);
    const period = period_of(150.0);
    var arrived: i64 = 0;
    var worst_bpm: f64 = 0;
    var worst_ms: f64 = 0;
    for (0..24 * 16) |i| {
        const ideal: i64 = 1_000_000 + @as(i64, @intFromFloat(period * @as(f64, @floatFromInt(i))));
        arrived = @max(arrived, ideal + rng.random().intRangeAtMost(i64, 0, 12_000_000));
        _ = c.feed(0xF8, arrived);
        if (i < 48) continue; // two beats to catch it
        const snap = c.read().?;
        worst_bpm = @max(worst_bpm, @abs(snap.bpm() - 150.0));
        // Half a period after the true tick: the clock's beat there.
        const at = ideal + @as(i64, @intFromFloat(period / 2.0));
        const truth = (@as(f64, @floatFromInt(i)) + 0.5) / TICKS_PER_BEAT;
        if (at >= arrived) worst_ms = @max(worst_ms, @abs(snap.beat_at(at) - truth) * 60_000.0 / 150.0);
    }
    try testing.expect(worst_bpm < 1.0);
    try testing.expect(worst_ms < 8.0);
    // No tempo change told: the bursts are jitter, not a new tempo; and
    // no late tick taken for a lost one.
    try testing.expectEqual(@as(u32, 0), c.jumps);
    try testing.expectEqual(@as(u32, 0), c.lost);
}

const Told = struct {
    sample_rate: f32 = 48000.0,
    bpm: f64 = 0,
    beat: ?f64 = null,
    run: f64 = 1.0,
    stopped: bool = false,
    fn set_host_run(self: *@This(), share: f64) void {
        self.run = share;
    }
    fn set_host_stopped(self: *@This(), stopped: bool) void {
        self.stopped = stopped;
    }
    fn set_host_tempo(self: *@This(), bpm: f64) void {
        self.bpm = bpm;
    }
    fn set_host_position(self: *@This(), beat: ?f64) void {
        self.beat = beat;
        self.run = 1.0;
    }
};

test "midi clock: from Start to the first tick the beat stands before the one and never goes back, wherever Start falls, also where the clock begins with it" {
    const period = period_of(120.0);
    for ([_]u32{ 128, 1024 }) |frames| for ([_]f64{ 0.02, 0.5, 0.9, 0.98 }) |share| for ([_]bool{ true, false }) |ran_before| {
        var rig = TestRig{};
        rig.setup();
        var eng = Told{};
        const block: f64 = @as(f64, @floatFromInt(frames)) * 1e9 / 48000.0;
        const t0: f64 = 1e9;
        const zero = t0 + 48.0 * period;
        const start = zero - period + share * period;
        var tick: usize = if (ran_before) 0 else 48;
        var started = false;
        var last: f64 = -1.0;
        var b: usize = 0;
        while (b * frames < 96000) : (b += 1) {
            const from = t0 + @as(f64, @floatFromInt(b)) * block;
            const to = from + block;
            while (true) {
                const at = t0 + @as(f64, @floatFromInt(tick)) * period;
                if (!started and start <= @min(to, at)) {
                    rig.device.offer(0xFA, @intFromFloat(start));
                    started = true;
                } else if (at <= to) {
                    rig.device.offer(0xF8, @intFromFloat(at));
                    tick += 1;
                } else break;
            }
            rig.follower.lead(&eng, @intFromFloat(to), frames);
            const beat = eng.beat orelse {
                try testing.expect(!started);
                continue;
            };
            const span = 2.0 * block / 1e9; // beats of a block at 120 bpm
            const truth = (from - zero) / (24.0 * period);
            try testing.expect(beat >= last);
            last = beat;
            // The block that plays the one is the block it falls in.
            // (A block may end on it to the rounding; times are whole
            // nanoseconds, 2e-9 beats each.)
            if (to <= zero) try testing.expect(beat + span * eng.run <= 1e-8);
            // It plays the one at its time (a block longer than a tick begins
            // after the tick before it, and runs slower).
            if (from < zero and to > zero) try testing.expectApproxEqAbs(truth, beat / eng.run, 1e-6);
            if (from > zero) try testing.expectApproxEqAbs(truth, beat, 1e-3);
        }
        try testing.expect(last > 1.0);
    };
}

test "midi clock: Continue just after a tick: the block it comes in begins after the tick that was played, and does not reach the next" {
    const period = period_of(120.0);
    for ([_]u32{ 128, 1024 }) |frames| for ([_]f64{ 0.05e6, 0.5e6, 2e6, 12e6 }) |after| for (0..9) |lag| {
        const block = @as(f64, @floatFromInt(frames)) * 1e9 / 48000.0;
        var rig = TestRig{};
        rig.setup();
        var eng = Told{};
        // Stopped after tick 24, a beat; the ticks run on through the pause.
        rig.device.offer(0xFA, 999_000_000);
        for (0..25) |k| rig.device.offer(0xF8, @intFromFloat(1e9 + @as(f64, @floatFromInt(k)) * period));
        rig.device.offer(0xFC, @intFromFloat(1e9 + 24.5 * period));
        for (25..40) |k| rig.device.offer(0xF8, @intFromFloat(1e9 + @as(f64, @floatFromInt(k)) * period));
        const again = 1e9 + 39.0 * period + after;
        // The block before it, and the one Continue comes in, `lag` tenths of a block before its end.
        const to = again + block * @as(f64, @floatFromInt(lag)) / 10.0;
        rig.follower.lead(&eng, @intFromFloat(to - block), frames);
        try testing.expect(eng.beat == null);
        rig.device.offer(0xFB, @intFromFloat(again));
        rig.follower.lead(&eng, @intFromFloat(to), frames);
        errdefer std.debug.print("\n  {d} frames, Continue {d} ns after a tick, {d}/10 of a block before its end: beat {?d:.6}, run {d:.3}\n", .{ frames, after, lag, eng.beat, eng.run });
        try testing.expect(eng.beat.? > 1.0 + 4e-6); // what the arpeggiator takes for on the grid
        try testing.expect(eng.beat.? + 2.0 * block / 1e9 * eng.run < 25.0 / 24.0);
    };
}

test "midi clock: a clock that ticks only while its song runs, stopped and started again: the first tick is the one it names, however short the pause" {
    for ([_]f64{ 60.0, 120.0, 174.0 }) |bpm| for ([_]f64{ 0.1, 0.35, 0.42, 0.48, 0.55, 0.6, 1.0, 1.4, 2.0, 2.5, 3.0, 3.4, 20.0 }) |pause| for ([_]u8{ 0xFA, 0xFB }) |how| {
        const period = period_of(bpm);
        // A pause that moves the ticks by less than JUMP_ERROR_MIN_NS cannot be
        // told from jitter, and the loop takes it up: a step E of the phase
        // bends its period by at most 2 pi BANDWIDTH e^(-pi/4) E, 0.029 E (in
        // steps of a tick 0.030 E). 0.41 % at 174 bpm. Any other leaves the
        // tempo as it was.
        const moved = @abs(pause - 0.5) * period; // the tick comes at 29.5 + pause, tick 30 was due
        const bend = if (moved <= JUMP_ERROR_MIN_NS) 0.030 * moved / period else 0.0;
        var c = ClockIn{};
        _ = c.feed(0xFA, 999_000_000);
        for (0..30) |k| _ = c.feed(0xF8, @intFromFloat(1e9 + @as(f64, @floatFromInt(k)) * period));
        const stop = 1e9 + 29.4 * period;
        _ = c.feed(0xFC, @intFromFloat(stop));
        _ = c.feed(how, @intFromFloat(stop + pause * period));
        const first: i64 = if (how == 0xFA) 0 else 30;
        errdefer std.debug.print("\n  {d} bpm, {d:.2} periods stopped, {X}: at tick {d}, {d:.2} bpm\n", .{ bpm, pause, how, c.song.ticks, c.now().bpm() });
        for (0..30) |k| {
            _ = c.feed(0xF8, @intFromFloat(stop + (pause + 0.1 + @as(f64, @floatFromInt(k))) * period));
            try testing.expectEqual(first + @as(i64, @intCast(k)), c.song.ticks);
            // The tempo was known and is the same.
            try testing.expectApproxEqRel(bpm, c.now().bpm(), bend + 1e-5);
        }
        try testing.expectEqual(@as(u32, 0), c.lost);
    };
}

test "midi clock: a new tempo without jitter, small or large: known at the third tick, and the song within a block of the clock a beat later" {
    for ([_][2]f64{ .{ 120.0, 121.0 }, .{ 120.0, 124.0 }, .{ 120.0, 130.0 }, .{ 120.0, 113.0 }, .{ 120.0, 180.0 }, .{ 174.0, 184.0 }, .{ 60.0, 62.0 }, .{ 180.0, 90.0 } }) |bpm| for ([_]u32{ 64, 128, 1024 }) |frames| {
        const before = period_of(bpm[0]);
        const after = period_of(bpm[1]);
        const block = @as(f64, @floatFromInt(frames)) * 1e9 / 48000.0;
        const change = 1e9 + 96.0 * before;
        var rig = TestRig{};
        rig.setup();
        var eng = Told{};
        rig.device.offer(0xFA, 999_000_000);
        var tick: usize = 0;
        var worst: f64 = 0.0;
        var to: f64 = 1e9;
        while (to < change + 60.0 * after) : (to += block) {
            while (true) : (tick += 1) {
                const k: f64 = @floatFromInt(tick);
                const at = if (tick <= 96) 1e9 + k * before else change + (k - 96.0) * after;
                if (at > to) break;
                rig.device.offer(0xF8, @intFromFloat(at));
            }
            rig.follower.lead(&eng, @intFromFloat(to), frames);
            errdefer std.debug.print("\n  {d} to {d} bpm, {d} frames, tick {d}: {d:.3} bpm\n", .{ bpm[0], bpm[1], frames, tick, eng.bpm });
            // Halved it looks like a lost tick first, and is told a tick later.
            if (tick > 96 + 5) try testing.expectApproxEqRel(bpm[1], eng.bpm, 1e-4);
            const from = to - block;
            if (from < change + 30.0 * after) continue;
            const truth = 4.0 + (from - change) / (24.0 * after);
            worst = @max(worst, @abs(eng.beat.? - truth) * 24.0 * after);
        }
        errdefer std.debug.print("\n  {d} to {d} bpm, {d} frames: {d:.3} ms off a beat later\n", .{ bpm[0], bpm[1], frames, worst / 1e6 });
        try testing.expect(worst <= block);
    };
}

test "midi clock: what is followed and not caught: a small new tempo under jitter, and a tempo that glides, with the song a few ms behind" {
    // What a loop of the second order lags by, omega = 2 pi BANDWIDTH a tick:
    // after a step D of the period at most 0.456 D / omega ticks' worth, and
    // behind a period that changes by a each tick a / omega squared (a where
    // the glide begins, the steepest). On top the jitter, and a block: the
    // song is set once in each.
    const omega = 2.0 * std.math.pi * BANDWIDTH;
    const step = period_of(120.0) - period_of(124.0);
    const steepest = period_of(120.0) * (20.0 / 192.0) / 120.0;
    const Case = struct { name: []const u8, to: f64, glide: usize, jitter: f64, lag: f64, most: f64 };
    var over = false;
    for ([_]Case{
        .{ .name = "120 to 124 bpm at once, 0.3 ms of jitter", .to = 124.0, .glide = 0, .jitter = 0.3e6, .lag = 0.456 * step / omega, .most = 7e6 },
        .{ .name = "120 to 140 bpm within eight beats", .to = 140.0, .glide = 192, .jitter = 0.0, .lag = steepest / (omega * omega), .most = 6e6 },
    }) |case| for ([_]u32{ 128, 64, 16 }) |frames| {
        var worst: f64 = 0.0;
        var least: f64 = std.math.inf(f64);
        for (0..8) |seed| {
            // Where the ticks belong; they come up to `jitter` beside it.
            var due: [480]f64 = undefined;
            var t: f64 = 1e9;
            for (&due, 0..) |*d, k| {
                d.* = t;
                const on: f64 = if (k < 96) 0.0 else if (case.glide == 0) 1.0 else @min(1.0, @as(f64, @floatFromInt(k - 96)) / @as(f64, @floatFromInt(case.glide)));
                t += period_of(120.0 + (case.to - 120.0) * on);
            }
            var prng = std.Random.DefaultPrng.init(seed);
            var rig = TestRig{};
            rig.setup();
            var eng = Told{};
            rig.device.offer(0xFA, 999_000_000);
            const block = @as(f64, @floatFromInt(frames)) * 1e9 / 48000.0;
            var tick: usize = 0;
            var here: f64 = 0.0;
            var at = due[0];
            var now: usize = 0; // the tick the song is at
            var to: f64 = 1e9;
            while (to < due[460]) : (to += block) {
                while (tick < due.len and at <= to) {
                    rig.device.offer(0xF8, @intFromFloat(at));
                    tick += 1;
                    if (tick < due.len) at = due[tick] + (prng.random().float(f64) * 2.0 - 1.0) * case.jitter;
                }
                rig.follower.lead(&eng, @intFromFloat(to), frames);
                const from = to - block;
                while (due[now + 1] <= from) now += 1;
                if (now < 96) continue;
                const period = due[now + 1] - due[now];
                const truth = (@as(f64, @floatFromInt(now)) + (from - due[now]) / period) / 24.0;
                here = @max(here, @abs(eng.beat.? - truth) * 24.0 * period);
            }
            worst = @max(worst, here);
            least = @min(least, here);
            try testing.expectApproxEqRel(case.to, eng.bpm, 0.005);
        }
        std.debug.print("\n  {s}, blocks of {d}: at most {d:.2} ms beside the clock ({d:.2} in the best of eight runs)\n", .{ case.name, frames, worst / 1e6, least / 1e6 });
        if (worst > @min(case.most, case.lag + case.jitter + @as(f64, @floatFromInt(frames)) * 1e9 / 48000.0)) over = true;
    };
    try testing.expect(!over);
}

test "midi clock: how long the song takes to catch up: to half a tick in the time of the way itself, to a block within half a beat; from a quarter of a beat on it is set at once" {
    for ([_]f64{ 20.0, 60.0, 120.0, 174.0, 300.0 }) |bpm| for ([_]f64{ 32.0, 128.0, 1024.0 }) |frames| for ([_]f64{ 0.021, 1.0 / 24.0, 0.125, 0.2499 }) |off| for ([_]f64{ -1.0, 1.0 }) |side| {
        const step = frames * bpm / (60.0 * 48000.0);
        var err = side * off; // what is left of the way, the clock moving on
        var near: ?f64 = null;
        var blocks: f64 = 0;
        while (@abs(err) > step) : (blocks += 1) {
            if (near == null and @abs(err) <= RESYNC_BEATS) near = blocks;
            const at = steer(0.0, err, step);
            try testing.expect(at.run >= 0.0 and at.run <= MAX_RUN and @abs(at.beat) <= MAX_PULL_BEATS);
            err += step - (at.beat + step * at.run);
            errdefer std.debug.print("\n  {d} bpm, {d} frames, {d:.4} beats off: {d:.5} left after {d} blocks\n", .{ bpm, frames, side * off, err, blocks + 1 });
            try testing.expect((blocks + 1) * step <= 0.5 + step);
        }
        // Standing or at twice the tempo, the way goes by at the tempo.
        if (near) |n| try testing.expect(n <= @ceil(off / step));
    };
    for ([_]f64{ -0.26, 0.26, -8.0, 8.0 }) |off| {
        const at = steer(10.0, 10.0 + off, 0.005);
        try testing.expectEqual(10.0 + off, at.beat);
        try testing.expectEqual(@as(f64, 1.0), at.run);
    }
}

test "midi clock: Continue and a song position are no way to catch up: the tick after them is played at its time, at the place they name" {
    const period = period_of(120.0);
    const Where = enum { on, position, start };
    for ([_]u32{ 64, 128, 1024 }) |frames| for ([_]Where{ .on, .position, .start }) |where| for ([_]f64{ 0.1, 0.5, 0.9 }) |share| {
        const block = @as(f64, @floatFromInt(frames)) * 1e9 / 48000.0;
        var rig = TestRig{};
        rig.setup();
        var eng = Told{};
        rig.device.offer(0xFA, 999_000_000);
        // The song stops after tick 47; the clock ticks on.
        const stop = 1e9 + 47.5 * period;
        const again = 1e9 + (60.0 + share) * period;
        const first = 1e9 + 61.0 * period;
        const place: f64 = switch (where) {
            .on => 2.0,
            .position => 64.0,
            .start => 0.0,
        };
        var tick: usize = 0;
        var stopped = false;
        var went = false;
        var played = false;
        var to: f64 = 1e9;
        while (to < first + 24.0 * period) : (to += block) {
            while (true) {
                const at = 1e9 + @as(f64, @floatFromInt(tick)) * period;
                if (!stopped and stop <= @min(at, to)) {
                    rig.device.offer(0xFC, @intFromFloat(stop));
                    stopped = true;
                } else if (!went and again <= @min(at, to)) {
                    // 64 beats are 256 sixteenths: two sevens of bits.
                    if (where == .position) for ([_]u8{ 0xF2, 0, 2 }) |byte| rig.device.offer(byte, @intFromFloat(again));
                    rig.device.offer(if (where == .start) 0xFA else 0xFB, @intFromFloat(again));
                    went = true;
                } else if (at <= to) {
                    rig.device.offer(0xF8, @intFromFloat(at));
                    tick += 1;
                } else break;
            }
            rig.follower.lead(&eng, @intFromFloat(to), frames);
            if (!went) continue;
            const from = to - block;
            const beat = eng.beat.? - place;
            const truth = (from - first) / (24.0 * period);
            errdefer std.debug.print("\n  {s}, {d} frames, {d:.1} of a tick after one: {d:.6} where the clock has {d:.6}, run {d:.3}\n", .{ @tagName(where), frames, share, beat, truth, eng.run });
            if (from < first and to > first) {
                try testing.expectApproxEqAbs(truth, beat / eng.run, 1e-6);
                played = true;
            }
            // The block after it already stands where the clock does.
            if (from > first) try testing.expectApproxEqAbs(truth, beat, 1e-3);
        }
        try testing.expect(played);
    };
}

test "midi clock: blocks that grow while the first tick is waited for do not play the one before it" {
    const period = period_of(120.0);
    var rig = TestRig{};
    rig.setup();
    var eng = Told{};
    const zero = 1e9 + 48.0 * period;
    for (0..48) |k| rig.device.offer(0xF8, @intFromFloat(1e9 + @as(f64, @floatFromInt(k)) * period));
    rig.device.offer(0xFA, @intFromFloat(zero - 0.9 * period));
    // The tick of the one is late: small blocks run up to it, then larger ones.
    var at = zero - 0.9 * period;
    for ([_]u32{ 64, 128, 256, 512, 1024 }) |frames| for (0..if (frames == 64) @as(usize, 16) else 2) |_| {
        const block = @as(f64, @floatFromInt(frames)) * 1e9 / 48000.0;
        at += block;
        rig.follower.lead(&eng, @intFromFloat(at), frames);
        const beat = eng.beat orelse return error.TestUnexpectedResult;
        try testing.expect(beat + 2.0 * block / 1e9 * eng.run < 0.0);
    };
    // It comes: the block it falls in begins at the one or before it, and reaches it.
    rig.device.offer(0xF8, @intFromFloat(at + 1e6));
    at += 128.0 * 1e9 / 48000.0;
    rig.follower.lead(&eng, @intFromFloat(at), 128);
    const beat = eng.beat orelse return error.TestUnexpectedResult;
    try testing.expect(beat <= 0.0 and beat + 2.0 * 128.0 / 48000.0 >= 0.0);
}

test "midi clock: above 300 and below 20 bpm the engine gets its own limit and no position; within them both" {
    for ([_]struct { bpm: f64, position: bool }{ .{ .bpm = 320.0, .position = false }, .{ .bpm = 300.0, .position = true }, .{ .bpm = 20.0, .position = true }, .{ .bpm = 15.0, .position = false } }) |case| {
        var rig = TestRig{};
        rig.setup();
        var eng = Told{};
        _ = rig.clock.feed(0xFA, 0);
        const t = send_ticks(&rig.clock, 0, case.bpm, 48, 0, 8);
        rig.follower.lead(&eng, t, 128);
        try testing.expectApproxEqAbs(case.bpm, eng.bpm, 0.01);
        try testing.expectEqual(case.position, eng.beat != null);
    }
}

test "midi clock out: Start, then a tick every 1/24 beat at the tempo of the moment, Stop at the end" {
    var sch = Schedule{};
    try testing.expect(sch.next(false, 120.0, 0) == null);
    const t0: i64 = 1_000_000_000;
    const start = sch.next(true, 120.0, t0).?;
    try testing.expectEqual(@as(u8, 0xFA), start.byte);
    // 48 ticks at 120 bpm: the first 1 ms after Start, one every 20.833 ms,
    // no error adding up.
    var last: i64 = 0;
    for (0..48) |i| {
        const step = sch.next(true, 120.0, t0 + @as(i64, @intCast(i)) * 20_833_333).?;
        try testing.expectEqual(@as(u8, 0xF8), step.byte);
        const exact = @as(f64, @floatFromInt(t0)) + START_LEAD_NS + @as(f64, @floatFromInt(i)) * 60e9 / (24.0 * 120.0);
        try testing.expectEqual(@as(i64, @intFromFloat(@round(exact))), step.at_ns);
        last = step.at_ns;
    }
    try testing.expectApproxEqAbs(START_LEAD_NS + 47 * 20_833_333.33, @as(f64, @floatFromInt(last - t0)), 48);
    // The tempo changes: the next interval is the new tempo's.
    const a = sch.next(true, 150.0, last).?;
    const b = sch.next(true, 150.0, a.at_ns).?;
    try testing.expect(@abs(b.at_ns - a.at_ns - 16_666_667) <= 1);
    const stop = sch.next(false, 150.0, b.at_ns).?;
    try testing.expectEqual(@as(u8, 0xFC), stop.byte);
    try testing.expect(sch.next(false, 150.0, b.at_ns) == null);
    // A clock read back from what was sent: 150 bpm.
    var c = ClockIn{};
    var s2 = Schedule{};
    var t: i64 = 0;
    for (0..100) |_| {
        const step = s2.next(true, 150.0, t).?;
        _ = c.feed(step.byte, step.at_ns);
        t = step.at_ns;
    }
    try testing.expectApproxEqAbs(@as(f64, 150.0), c.read().?.bpm(), 0.001);
    try testing.expect(c.read().?.running);
}

test "midi clock out: no burst after a late wake: the late tick goes out, the next a whole period after it, none is lost" {
    var sch = Schedule{};
    const period: i64 = 4_166_667; // 600 bpm
    var now: i64 = 1_000_000_000;
    _ = sch.next(true, 600.0, now).?; // Start
    var sent: [64]i64 = undefined;
    var n: usize = 0;
    for (0..60) |i| {
        // The thread asks right after it sent the last; once it wakes 50 ms late.
        if (i == 20) now += 50_000_000;
        const step = sch.next(true, 600.0, now).?;
        try testing.expectEqual(@as(u8, 0xF8), step.byte);
        const at = @max(step.at_ns, now); // sleep_until returns at once when late
        sent[n] = at;
        n += 1;
        now = at;
    }
    try testing.expectEqual(@as(usize, 60), n);
    var closest: i64 = std.math.maxInt(i64);
    for (1..n) |i| closest = @min(closest, sent[i] - sent[i - 1]);
    try testing.expect(closest >= period - 1);
}

/// As Sender.run: each step asked for, slept to (returning at once when
/// late), sent; the wake from the sleep `late_ns` late at tick `late_at`.
/// The times the 300 ticks after Start went out, into `out`: one tick for
/// every step (none is lost).
fn send_with_late_wake(late_at: usize, late_ns: i64, out: *[300]i64) !void {
    var sch = Schedule{};
    var now: i64 = 1_000_000_000;
    sch.sent(sch.next(true, 600.0, now).?.byte, now); // Start
    for (out, 0..) |*o, i| {
        const step = sch.next(true, 600.0, now).?;
        try testing.expectEqual(@as(u8, 0xF8), step.byte);
        var woke = @max(step.at_ns, now);
        if (i == late_at) woke += late_ns;
        o.* = woke;
        sch.sent(step.byte, woke);
        now = woke;
    }
}

test "midi clock out: a wake from the sleep 3 ms late: no two ticks closer than half a period, the ticks keep their plan, none is lost" {
    // 600 bpm: a period of 4.17 ms; 3 ms late is more than half of it, a
    // wake late under load, no tick missed.
    const period: f64 = 60e9 / (24.0 * 600.0);
    var sent: [300]i64 = undefined;
    try send_with_late_wake(30, 3_000_000, &sent);
    var closest: i64 = std.math.maxInt(i64);
    for (1..sent.len) |i| closest = @min(closest, sent[i] - sent[i - 1]);
    // 96 ticks over the late one (from the tick before it): their mean
    // period, and the last on the plan of the first.
    const mean = @as(f64, @floatFromInt(sent[29 + 96] - sent[29])) / 96.0;
    const plan = @as(f64, @floatFromInt(sent[0])) + 125.0 * period;
    const off_plan = @as(f64, @floatFromInt(sent[29 + 96])) - plan;
    std.debug.print("  clock out, a wake 3 ms late: closest ticks {d} ns apart, mean period over 96 {d:.1} ns ({d:.4} %), tick 125 {d:.1} ns off its plan\n", .{ closest, mean, 100.0 * (mean - period) / period, off_plan });
    // No tick lost: over a second (half a period before the first tick to
    // half a period before the 241st), 24 a beat at 600 bpm, exactly 240.
    const from = @as(f64, @floatFromInt(sent[0])) - period / 2.0;
    var in_second: usize = 0;
    for (sent) |t| {
        const at: f64 = @floatFromInt(t);
        if (at >= from and at < from + 1e9) in_second += 1;
    }
    std.debug.print("  clock out, a wake 3 ms late: {d} ticks in a second\n", .{in_second});
    try testing.expect(closest > 2_083_333);
    try testing.expect(@abs(mean - period) <= 0.001 * period);
    try testing.expect(@abs(off_plan) <= 1.0);
    try testing.expectEqual(@as(usize, 240), in_second);
}

test "midi clock out: a wake from the sleep 6 ms late, more than a period: the plan goes on from the late tick, a whole period after it, no burst" {
    // 600 bpm: 6 ms is a period and a half; catching up on the plan would
    // put the next ticks half a period apart (a burst to every follower).
    const period: f64 = 60e9 / (24.0 * 600.0);
    var sent: [300]i64 = undefined;
    try send_with_late_wake(30, 6_000_000, &sent);
    var closest: i64 = std.math.maxInt(i64);
    for (1..sent.len) |i| closest = @min(closest, sent[i] - sent[i - 1]);
    // After the late tick, every tick a period after the one before.
    var after_off: f64 = 0.0;
    for (31..sent.len) |i| after_off = @max(after_off, @abs(@as(f64, @floatFromInt(sent[i] - sent[i - 1])) - period));
    std.debug.print("  clock out, a wake 6 ms late: closest ticks {d} ns apart, after it at most {d:.1} ns off a period\n", .{ closest, after_off });
    try testing.expect(@as(f64, @floatFromInt(closest)) >= period - 1.0);
    try testing.expect(after_off <= 1.0);
}

test "midi clock out: the thread opens the port, sends Start, ticks at the tempo and Stop, and closes it" {
    const Sink = struct {
        var bytes: [512]u8 = undefined;
        var times: [512]i64 = undefined;
        /// The plan of each byte, as the sender gave it (its at_ns).
        var planned: [512]i64 = undefined;
        var of: ?*const Sender = null;
        var n: std.atomic.Value(usize) = std.atomic.Value(usize).init(0);
        /// The last byte, also one the record has no place for any more (the
        /// sender runs on for as long as this test's own thread does not).
        var last: std.atomic.Value(u8) = std.atomic.Value(u8).init(0);
        var opened: std.atomic.Value(u32) = std.atomic.Value(u32).init(0);
        var closed: std.atomic.Value(u32) = std.atomic.Value(u32).init(0);
        var token: u8 = 0;
        fn open() ?*anyopaque {
            _ = opened.fetchAdd(1, .monotonic);
            return &token;
        }
        fn write(_: *anyopaque, byte: u8) bool {
            last.store(byte, .release);
            const i = n.load(.monotonic);
            if (i < bytes.len) {
                bytes[i] = byte;
                times[i] = nowNs();
                planned[i] = if (of) |s| s.planned_ns.load(.acquire) else 0;
                n.store(i + 1, .release);
            }
            return true;
        }
        fn close(_: *anyopaque) void {
            _ = closed.fetchAdd(1, .monotonic);
        }
    };
    const tempo = std.atomic.Value(u32).init(@bitCast(@as(f32, -600.0)));
    // A switch of its own: the tests run in parallel, and others set `send`.
    var on = std.atomic.Value(bool).init(false);
    var sender = Sender{ .port = .{ .open = Sink.open, .write = Sink.write, .close = Sink.close }, .tempo = &tempo, .on = &on };
    Sink.of = &sender;
    sender.start();
    std.Thread.sleep(50 * std.time.ns_per_ms);
    // Off: nothing opened, nothing sent.
    try testing.expectEqual(@as(u32, 0), Sink.opened.load(.acquire));
    on.store(true, .release);
    // 600 bpm (a host's, below zero): a tick every 4.17 ms. Until 60 ticks
    // are in (a quarter second at that tempo), at most 3 s: a machine that
    // runs the thread seldom takes longer, a thread that sends nothing fails.
    var waited: usize = 0;
    while (Sink.n.load(.acquire) < 61 and waited < 600) : (waited += 1) std.Thread.sleep(5 * std.time.ns_per_ms);
    // Why it waited: the machine's load against its cores, when above them.
    {
        var lbuf: [64]u8 = undefined;
        const cores = std.Thread.getCpuCount() catch 1;
        if (std.fs.cwd().readFile("/proc/loadavg", &lbuf)) |text| {
            var it = std.mem.tokenizeScalar(u8, text, ' ');
            const load = std.fmt.parseFloat(f64, it.next() orelse "0") catch 0.0;
            if (load > @as(f64, @floatFromInt(cores)))
                std.debug.print("  clock out thread: load {d:.2} over {d} cores; {d} ms for {d} bytes\n", .{ load, cores, waited * 5, Sink.n.load(.acquire) });
        } else |_| {}
    }
    try testing.expect(sender.port_open.load(.acquire));
    on.store(false, .release);
    std.Thread.sleep(60 * std.time.ns_per_ms);
    sender.stop();
    const n = Sink.n.load(.acquire);
    try testing.expectEqual(@as(u32, 1), Sink.opened.load(.acquire));
    try testing.expectEqual(@as(u32, 1), Sink.closed.load(.acquire));
    try testing.expect(n > 40);
    try testing.expectEqual(@as(u8, 0xFA), Sink.bytes[0]);
    try testing.expectEqual(@as(u8, 0xFC), Sink.last.load(.acquire));
    // No burst: no two ticks closer than half a period (4.17 ms at 600
    // bpm), however late the thread woke.
    var closest: i64 = std.math.maxInt(i64);
    for (1..n - 1) |i| {
        if (Sink.bytes[i] == 0xF8 and Sink.bytes[i - 1] == 0xF8) closest = @min(closest, Sink.times[i] - Sink.times[i - 1]);
    }
    // What went out: the intervals of the ticks on the wall clock, and the
    // plan the sender gave each.
    const period: f64 = 60e9 / (24.0 * 600.0);
    var intervals: [512]i64 = undefined;
    var k: usize = 0;
    var last_tick: ?usize = null;
    var longest: i64 = 0;
    for (0..n) |i| {
        if (Sink.bytes[i] != 0xF8) continue;
        if (last_tick) |l| {
            intervals[k] = Sink.times[i] - Sink.times[l];
            longest = @max(longest, intervals[k]);
            k += 1;
        }
        last_tick = i;
    }
    // At least 40 ticks went out (the thread ran, whatever the scheduler).
    try testing.expect(k + 1 >= 40);
    std.mem.sort(i64, intervals[0..k], {}, std.sort.asc(i64));
    const median: f64 = if (k % 2 == 1) @floatFromInt(intervals[k / 2]) else @as(f64, @floatFromInt(intervals[k / 2 - 1] + intervals[k / 2])) / 2.0;
    const median_bpm = 60e9 / (24.0 * median);
    // Read back by the receiver from the plan: the tempo the sender meant,
    // whatever the scheduler of this machine did to the thread.
    var c = ClockIn{};
    for (Sink.bytes[0 .. n - 1], Sink.planned[0 .. n - 1]) |byte, at| _ = c.feed(byte, at);
    const fifo = sender.fifo.load(.acquire);
    std.debug.print("  clock out thread: {d} ticks, median interval {d:.0} ns ({d:.2} bpm), shortest {d} ns, longest {d} ns, read back from the plan {d:.2} bpm, SCHED_FIFO {}\n", .{ k + 1, median, median_bpm, closest, longest, c.read().?.bpm(), fifo });
    try testing.expect(closest > 2_083_333);
    // Without real-time priority a busy machine can leave the thread
    // unscheduled for longer than a period; the grid then moves (no
    // burst), and the tempo it went out at is the scheduler's: shown, not
    // judged here. The wall clock is judged where the thread runs at
    // SCHED_FIFO; the tempo itself by the
    // simulated wakes above.
    if (!fifo and @as(f64, @floatFromInt(longest)) > 1.5 * period) {
        std.debug.print("  FINDING, not scored: clock out thread without SCHED_FIFO, longest interval {d} ns, {d:.2} periods; tempo {d:.2} bpm (median), {d:.2} bpm (plan)\n", .{ longest, @as(f64, @floatFromInt(longest)) / period, median_bpm, c.read().?.bpm() });
        return;
    }
    try testing.expectApproxEqAbs(@as(f64, 600.0), median_bpm, 6.0);
    try testing.expectApproxEqAbs(@as(f64, 600.0), c.read().?.bpm(), 6.0);
}

test "midi clock out: a device that is unplugged is said to be gone, and one that comes back is started anew" {
    const Device = struct {
        var there: std.atomic.Value(bool) = std.atomic.Value(bool).init(true);
        var bytes: [4096]u8 = undefined;
        var n: std.atomic.Value(usize) = std.atomic.Value(usize).init(0);
        var closed: std.atomic.Value(u32) = std.atomic.Value(u32).init(0);
        var token: u8 = 0;
        fn open() ?*anyopaque {
            return if (there.load(.acquire)) &token else null;
        }
        fn write(_: *anyopaque, byte: u8) bool {
            if (!there.load(.acquire)) return false;
            const i = n.load(.monotonic);
            if (i < bytes.len) {
                bytes[i] = byte;
                n.store(i + 1, .release);
            }
            return true;
        }
        fn close(_: *anyopaque) void {
            _ = closed.fetchAdd(1, .monotonic);
        }
        /// At most 5 s: the sender looks for a device each second.
        fn until(open_wanted: bool, s: *const Sender, more_than: usize) !void {
            for (0..1000) |_| {
                if (s.port_open.load(.acquire) == open_wanted and n.load(.acquire) > more_than) return;
                std.Thread.sleep(5 * std.time.ns_per_ms);
            }
            return error.NeverHappened;
        }
    };
    const tempo = std.atomic.Value(u32).init(@bitCast(@as(f32, 300.0)));
    var on = std.atomic.Value(bool).init(true);
    var sender = Sender{ .port = .{ .open = Device.open, .write = Device.write, .close = Device.close }, .tempo = &tempo, .on = &on };
    sender.start();
    defer sender.stop();
    try Device.until(true, &sender, 4);
    Device.there.store(false, .release);
    try Device.until(false, &sender, 0);
    try testing.expectEqual(@as(u32, 1), Device.closed.load(.acquire));
    const before = Device.n.load(.acquire);
    Device.there.store(true, .release);
    try Device.until(true, &sender, before + 4);
    try testing.expectEqual(@as(u8, 0xFA), Device.bytes[0]);
    try testing.expectEqualSlices(u8, &.{ 0xFA, 0xF8, 0xF8 }, Device.bytes[before..][0..3]);
}
