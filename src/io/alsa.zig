const std = @import("std");
const jack_mod = @import("jack.zig");
const rt = @import("rt.zig");
const midi_timing = @import("midi_timing.zig");
const midi_clock = @import("midi_clock.zig");
const raw_midi_in = @import("raw_midi_in.zig");
const rt_stats = @import("rt_stats.zig");
const alsa_capture = @import("alsa_capture.zig");

/// Where the first input of the interface goes, period by period, when the
/// engine was started with `--modulator-input` (#451): set by the
/// standalone, which hands it to the engine; null after the period.
pub var modulator_sink: ?*const fn (?[]const f32) void = null;
pub const capture = @import("capture_writer.zig");
const instance = @import("instance.zig");

// ── Raw ALSA hw: mmap Audio + MIDI Backend ────────────────────────────
// Hand-written libasound bindings for zero-copy DMA audio output.
// No @cImport — Zig extern declarations directly on the ALSA C API.
// Audio thread uses SCHED_FIFO RT priority + mlockall + mmap for minimum latency.
// Rawmidi for sub-ms MIDI input (no snd_seq overhead).

// ── Shared callback types (same across all backends) ──────────────────

pub const ProcessFn = jack_mod.ProcessFn;
pub const MidiEventFn = jack_mod.MidiEventFn;

// ── ALSA Constants ────────────────────────────────────────────────────

pub const SND_PCM_STREAM_PLAYBACK: c_int = 0;
pub const SND_PCM_ACCESS_MMAP_INTERLEAVED: c_int = 0;
pub const SND_PCM_ACCESS_RW_INTERLEAVED: c_int = 3;
pub const SND_PCM_FORMAT_S24_3LE: c_int = 32; // 24-bit packed (3 bytes/sample) — Steinberg UR22 etc.
pub const SND_PCM_FORMAT_S32_LE: c_int = 10;
pub const SND_PCM_FORMAT_FLOAT_LE: c_int = 14;

const SCHED_FIFO: c_int = 1;
const MCL_CURRENT: c_int = 1;
const MCL_FUTURE: c_int = 2;

/// Maximum period size for preallocated conversion buffers.
/// 2048 frames covers all common period sizes (64..2048).
pub const MAX_PERIOD: usize = 2048;

/// Periods the device buffer holds. The write loop refills the buffer as soon
/// as one period is free, so the audio queued in front of the converter is
/// between one period less than the buffer and the whole buffer: this is the
/// output latency. With 4 periods of 256 frames the loopback measured 25.1 ms
/// (21.3 ms buffer + 3.8 ms for converters and USB); the period shown as
/// "latency" was 5.3 ms.
pub const PERIODS_PER_BUFFER: u32 = 2;
/// At 32 frames a period lasts 0.67 ms. With 128 voices a block takes about
/// 0.15 ms, but in one of five 90 s runs 20 blocks took longer than a
/// period and two periods of buffer gave 18 device xruns. The cause was not
/// found (not reproduced, also not under a compile on the same node), so the
/// smallest period keeps one more period of margin.
pub const PERIODS_PER_BUFFER_SMALL: u32 = 3;
pub const SMALL_PERIOD_FRAMES: u32 = 32;

/// Periods per buffer set at run time (0 = the default for the period size).
/// More periods trade latency for margin; see `requestBufferPeriods`.
pub var buffer_periods_override = std.atomic.Value(u32).init(0);
pub const MAX_PERIODS_PER_BUFFER: u32 = 8;

/// Periods the device buffer holds for a period size.
pub fn periodsPerBufferFor(period: u32) u32 {
    const override = buffer_periods_override.load(.acquire);
    if (override != 0) return override;
    return if (period <= SMALL_PERIOD_FRAMES) PERIODS_PER_BUFFER_SMALL else PERIODS_PER_BUFFER;
}

/// Device buffer in frames for a period size.
pub fn bufferFramesFor(period: u32) u32 {
    return period * periodsPerBufferFor(period);
}

// ── Opaque Types ──────────────────────────────────────────────────────

pub const snd_pcm_t = opaque {};
pub const snd_pcm_hw_params_t = opaque {};
pub const snd_pcm_sw_params_t = opaque {};
pub const snd_rawmidi_t = opaque {};

// ── ALSA C Types ──────────────────────────────────────────────────────

pub const snd_pcm_uframes_t = c_ulong;
pub const snd_pcm_sframes_t = c_long;

/// ALSA channel area descriptor — maps one channel in the mmap buffer.
/// Layout: addr(8) + first(4) + step(4) = 16 bytes on x86_64.
pub const snd_pcm_channel_area_t = extern struct {
    addr: ?*anyopaque,
    first: c_uint, // offset to first sample in bits
    step: c_uint, // inter-sample distance in bits
};

const sched_param_t = extern struct {
    sched_priority: c_int,
};

// ── PCM Extern Declarations (hand-written, NO @cImport) ──────────────

extern "asound" fn snd_pcm_open(pcm: *?*snd_pcm_t, name: [*:0]const u8, stream: c_int, mode: c_int) c_int;
extern "asound" fn snd_pcm_close(pcm: *snd_pcm_t) c_int;
extern "asound" fn snd_pcm_prepare(pcm: *snd_pcm_t) c_int;
extern "asound" fn snd_pcm_start(pcm: *snd_pcm_t) c_int;
extern "asound" fn snd_pcm_drop(pcm: *snd_pcm_t) c_int;
extern "asound" fn snd_pcm_wait(pcm: *snd_pcm_t, timeout: c_int) c_int;
extern "asound" fn snd_pcm_recover(pcm: *snd_pcm_t, err: c_int, silent: c_int) c_int;
extern "asound" fn snd_pcm_avail_update(pcm: *snd_pcm_t) snd_pcm_sframes_t;

extern "asound" fn snd_pcm_mmap_begin(
    pcm: *snd_pcm_t,
    areas: *?[*]const snd_pcm_channel_area_t,
    offset: *snd_pcm_uframes_t,
    frames: *snd_pcm_uframes_t,
) c_int;
extern "asound" fn snd_pcm_mmap_commit(
    pcm: *snd_pcm_t,
    offset: snd_pcm_uframes_t,
    frames: snd_pcm_uframes_t,
) snd_pcm_sframes_t;

// RW (non-mmap) write
extern "asound" fn snd_pcm_writei(pcm: *snd_pcm_t, buffer: [*]const u8, size: snd_pcm_uframes_t) snd_pcm_sframes_t;

// HW params
extern "asound" fn snd_pcm_hw_params_malloc(ptr: *?*snd_pcm_hw_params_t) c_int;
extern "asound" fn snd_pcm_hw_params_free(obj: *snd_pcm_hw_params_t) void;
extern "asound" fn snd_pcm_hw_params_any(pcm: *snd_pcm_t, params: *snd_pcm_hw_params_t) c_int;
extern "asound" fn snd_pcm_hw_params_set_access(pcm: *snd_pcm_t, params: *snd_pcm_hw_params_t, access: c_int) c_int;
extern "asound" fn snd_pcm_hw_params_set_format(pcm: *snd_pcm_t, params: *snd_pcm_hw_params_t, format: c_int) c_int;
extern "asound" fn snd_pcm_hw_params_set_channels(pcm: *snd_pcm_t, params: *snd_pcm_hw_params_t, val: c_uint) c_int;
extern "asound" fn snd_pcm_hw_params_set_rate_near(pcm: *snd_pcm_t, params: *snd_pcm_hw_params_t, val: *c_uint, dir: ?*c_int) c_int;
extern "asound" fn snd_pcm_hw_params_set_period_size_near(pcm: *snd_pcm_t, params: *snd_pcm_hw_params_t, val: *snd_pcm_uframes_t, dir: ?*c_int) c_int;
extern "asound" fn snd_pcm_hw_params_set_buffer_size_near(pcm: *snd_pcm_t, params: *snd_pcm_hw_params_t, val: *snd_pcm_uframes_t) c_int;
extern "asound" fn snd_pcm_hw_params(pcm: *snd_pcm_t, params: *snd_pcm_hw_params_t) c_int;
extern "asound" fn snd_pcm_hw_params_get_period_size(params: *snd_pcm_hw_params_t, val: *snd_pcm_uframes_t, dir: ?*c_int) c_int;
extern "asound" fn snd_pcm_hw_params_get_buffer_size(params: *snd_pcm_hw_params_t, val: *snd_pcm_uframes_t) c_int;

// SW params
extern "asound" fn snd_pcm_sw_params_malloc(ptr: *?*snd_pcm_sw_params_t) c_int;
extern "asound" fn snd_pcm_sw_params_free(obj: *snd_pcm_sw_params_t) void;
extern "asound" fn snd_pcm_sw_params_current(pcm: *snd_pcm_t, params: *snd_pcm_sw_params_t) c_int;
extern "asound" fn snd_pcm_sw_params_set_start_threshold(pcm: *snd_pcm_t, params: *snd_pcm_sw_params_t, val: snd_pcm_uframes_t) c_int;
extern "asound" fn snd_pcm_sw_params_set_avail_min(pcm: *snd_pcm_t, params: *snd_pcm_sw_params_t, val: snd_pcm_uframes_t) c_int;
extern "asound" fn snd_pcm_sw_params(pcm: *snd_pcm_t, params: *snd_pcm_sw_params_t) c_int;
// Time stamps of the device pointer (#543).
const SND_PCM_TSTAMP_ENABLE: c_int = 1;
const SND_PCM_TSTAMP_TYPE_MONOTONIC: c_int = 1;
extern "asound" fn snd_pcm_sw_params_set_tstamp_mode(pcm: *snd_pcm_t, params: *snd_pcm_sw_params_t, val: c_int) c_int;
extern "asound" fn snd_pcm_sw_params_set_tstamp_type(pcm: *snd_pcm_t, params: *snd_pcm_sw_params_t, val: c_int) c_int;
extern "asound" fn snd_pcm_poll_descriptors(pcm: *snd_pcm_t, pfds: [*]std.posix.pollfd, space: c_uint) c_int;

/// The kernel's status page of a PCM as it maps it for a 64-bit process
/// (struct snd_pcm_mmap_status, uapi/sound/asound.h): what the driver last
/// set the pointer to, and when.
const MmapStatus = extern struct {
    state: c_int,
    pad1: c_int,
    hw_ptr: c_ulong,
    tstamp: std.os.linux.timespec,
    suspended_state: c_int,
    pad3: c_int,
    audio_tstamp: std.os.linux.timespec,
};
const SNDRV_PCM_MMAP_OFFSET_STATUS: u64 = 0x80000000;

/// The status page of `pcm`, mapped read-only, or null where the kernel or
/// the plugin does not allow it. snd-usb-audio in its low-latency mode
/// (the default) asks for SYNC_APPLPTR: the kernel then refuses to map the
/// control page, alsa-lib looks at the pointer through a system call each
/// time, and snd_pcm_htimestamp (which looks until two looks agree) cost
/// the audio thread 1 to 3 µs a period. The status page stays mappable
/// (sound/core/pcm_native.c, pcm_status_mmap_allowed).
fn mapStatusPage(pcm: *snd_pcm_t) ?*const volatile MmapStatus {
    var pfd: [1]std.posix.pollfd = undefined;
    if (snd_pcm_poll_descriptors(pcm, &pfd, 1) != 1) return null;
    const page = std.posix.mmap(null, std.heap.pageSize(), std.posix.PROT.READ, .{ .TYPE = .SHARED }, pfd[0].fd, SNDRV_PCM_MMAP_OFFSET_STATUS) catch return null;
    return @ptrCast(@alignCast(page.ptr));
}

/// The pointer and its stamp as the status page holds them, read until two
/// reads agree. Null without a stamp, or while the stream does not run (a
/// stream just prepared, after a change of the period, holds the stamp of
/// the run before).
const PageStamp = struct { hw_ptr: u64, ns: i128 };
const SND_PCM_STATE_RUNNING: c_int = 3;
fn readStatusPage(page: *const volatile MmapStatus) ?PageStamp {
    if (page.state != SND_PCM_STATE_RUNNING) return null;
    var tries: u8 = 0;
    while (tries < 4) : (tries += 1) {
        const sec = page.tstamp.sec;
        const nsec = page.tstamp.nsec;
        const hw_ptr = page.hw_ptr;
        if (sec != page.tstamp.sec or nsec != page.tstamp.nsec or hw_ptr != page.hw_ptr) continue;
        if (sec == 0 and nsec == 0) return null;
        return .{ .hw_ptr = hw_ptr, .ns = @as(i128, sec) * std.time.ns_per_s + nsec };
    }
    return null;
}

/// The stamp that belongs to what snd_pcm_avail_update saw: the page read
/// just before and just after it, and the same both times. The kernel
/// writes the pointer before its stamp; a move between the two reads (an
/// interrupt in between) leaves the period unmeasured rather than pairing
/// a stamp with the wrong pointer.
fn pairedStamp(before: ?PageStamp, after: ?PageStamp) ?PageStamp {
    const b = before orelse return null;
    const a = after orelse return null;
    if (b.hw_ptr != a.hw_ptr or b.ns != a.ns) return null;
    return b;
}

test "alsa: a stamp is taken only when the page read the same before and after the pointer was looked at (#543)" {
    const s1: PageStamp = .{ .hw_ptr = 1280, .ns = 5_000_000 };
    const s2: PageStamp = .{ .hw_ptr = 1328, .ns = 6_000_000 };
    try std.testing.expectEqual(@as(?PageStamp, s1), pairedStamp(s1, s1));
    // An interrupt moved the pointer in between: not this pointer's stamp.
    try std.testing.expectEqual(@as(?PageStamp, null), pairedStamp(s1, s2));
    // The pointer moved and its stamp was not yet written (the kernel
    // writes the pointer first): caught by the pointer.
    try std.testing.expectEqual(@as(?PageStamp, null), pairedStamp(s1, .{ .hw_ptr = 1328, .ns = 5_000_000 }));
    try std.testing.expectEqual(@as(?PageStamp, null), pairedStamp(null, s1));
    try std.testing.expectEqual(@as(?PageStamp, null), pairedStamp(s1, null));
}

/// The software parameters of a stream: start once a period is written,
/// wake when a period is free, stamp the pointer on the monotonic clock
/// (#543). Set after every hw_params, which puts alsa-lib's defaults back.
/// Without stamps the lateness of the wake is not measured; the audio is
/// the same.
fn applySwParams(pcm: *snd_pcm_t, period: snd_pcm_uframes_t) bool {
    var sw: ?*snd_pcm_sw_params_t = null;
    if (snd_pcm_sw_params_malloc(&sw) < 0) return false;
    const sw_p = sw orelse return false;
    defer snd_pcm_sw_params_free(sw_p);
    if (snd_pcm_sw_params_current(pcm, sw_p) < 0) return false;
    if (snd_pcm_sw_params_set_start_threshold(pcm, sw_p, period) < 0) return false;
    if (snd_pcm_sw_params_set_avail_min(pcm, sw_p, period) < 0) return false;
    if (snd_pcm_sw_params_set_tstamp_mode(pcm, sw_p, SND_PCM_TSTAMP_ENABLE) < 0 or
        snd_pcm_sw_params_set_tstamp_type(pcm, sw_p, SND_PCM_TSTAMP_TYPE_MONOTONIC) < 0)
    {
        std.debug.print("ALSA: no time stamps of the device pointer; the lateness of the wake is not measured\n", .{});
    }
    return snd_pcm_sw_params(pcm, sw_p) >= 0;
}

/// What a stamp of the device pointer says about a wake.
const WakeStamp = union(enum) {
    /// `free_ns`: when the first free period became free in the time of the
    /// device (CLOCK_MONOTONIC, ns), the anchor of the MIDI of its block.
    /// `late_ns`: how late the thread runs after the driver moved the pointer
    /// (null when the stamp lies after now): the wake, which deep sleep
    /// states and the scheduler delay. `beyond_frames`: how far past the
    /// period the driver moved the pointer at once; USB moves it a URB at a
    /// time, so the period was free that much earlier in the device, but
    /// the thread could not know before the driver did.
    timed: struct { free_ns: i64, late_ns: ?u64, beyond_frames: u32 },
    /// Older than the whole buffer: the device would have run dry long
    /// before, so the stamp is not of this wake (stamps switched off, or left
    /// from an earlier start). Neither counted nor an anchor.
    stale,
};

/// From the stamp `ts_ns` of the pointer, at which `ts_avail` frames were
/// free, the moment the first free period became free and how late `now_ns`
/// is after it: with more than a period free, the first was free earlier by
/// what is beyond it.
fn wakeFromStamp(now_ns: i128, ts_ns: i128, ts_avail: u64, period: u32, buffer: u32, rate: u32) WakeStamp {
    const r: u64 = @max(1, rate);
    const beyond: u64 = ts_avail -| period;
    const earlier_ns: i128 = @intCast(beyond * std.time.ns_per_s / r);
    const late = now_ns - ts_ns;
    const buffer_ns: i128 = @intCast((@as(u64, buffer) + period) * std.time.ns_per_s / r);
    if (late + earlier_ns > buffer_ns) return .stale;
    return .{ .timed = .{
        .free_ns = @intCast(ts_ns - earlier_ns),
        .late_ns = if (late >= 0) @intCast(late) else null,
        .beyond_frames = @intCast(@min(beyond, std.math.maxInt(u32))),
    } };
}

test "alsa: a stamp of the pointer gives the moment the period became free and the lateness (#543)" {
    const rate: u32 = 48_000;
    const urb_ns: i128 = @as(i128, 48) * std.time.ns_per_s / rate;
    // One period free, stamped 40 us ago.
    const one = wakeFromStamp(1_000_000_000, 1_000_000_000 - 40_000, 128, 128, 384, rate);
    try std.testing.expectEqual(@as(i64, 1_000_000_000 - 40_000), one.timed.free_ns);
    try std.testing.expectEqual(@as(?u64, 40_000), one.timed.late_ns);
    try std.testing.expectEqual(@as(u32, 0), one.timed.beyond_frames);
    // The driver moved the pointer a URB of 48 frames past the period: the
    // period was free 1 ms earlier in the device (the anchor of its MIDI),
    // but the thread woke 40 us after the driver could tell it.
    const urb = wakeFromStamp(1_000_000_000, 1_000_000_000 - 40_000, 128 + 48, 128, 384, rate);
    try std.testing.expectEqual(@as(i64, @intCast(1_000_000_000 - 40_000 - urb_ns)), urb.timed.free_ns);
    try std.testing.expectEqual(@as(?u64, 40_000), urb.timed.late_ns);
    try std.testing.expectEqual(@as(u32, 48), urb.timed.beyond_frames);
    // A stamp after now (clock reads in another order): an anchor, no count.
    const ahead = wakeFromStamp(1_000_000_000, 1_000_000_500, 128, 128, 384, rate);
    try std.testing.expectEqual(@as(?u64, null), ahead.timed.late_ns);
}

test "benchmark: the measurement of a wake, under 1 us a period (#543)" {
    // What the audio thread adds to each period to measure its wake: the
    // status page read before and after the look at the pointer, the clock
    // read once, the lateness worked out and counted. The clock read is
    // measured alone as well: where the vDSO is missing it is a system call
    // and would be most of it.
    const now = midi_timing.nowNs();
    var page: MmapStatus = .{
        .state = SND_PCM_STATE_RUNNING,
        .pad1 = 0,
        .hw_ptr = 1280,
        .tstamp = .{ .sec = @intCast(@divTrunc(now, std.time.ns_per_s)), .nsec = @intCast(@mod(now, std.time.ns_per_s)) },
        .suspended_state = 0,
        .pad3 = 0,
        .audio_tstamp = .{ .sec = 0, .nsec = 0 },
    };
    const iterations: usize = 100_000;
    var sink: i128 = 0;
    var timer = try std.time.Timer.start();
    for (0..iterations) |_| sink +%= midi_timing.nowNs();
    const clock_ns = timer.read() / iterations;
    std.mem.doNotOptimizeAway(sink);

    var measured: usize = 0;
    timer.reset();
    for (0..iterations) |_| {
        const before = readStatusPage(&page);
        const looked = midi_timing.nowNs();
        const after = readStatusPage(&page);
        const stamp = pairedStamp(before, after) orelse continue;
        // The stamp is set once, before both loops, and grows older with
        // them. With a buffer of 4096 frames (85 ms) a full Debug run
        // measured 52 625 of 100 000: the clock loop and this one took
        // longer than 85 ms (2026-11-25). The cost does not depend on the
        // buffer; one of 2^31 frames (12 h) leaves the loop's time out.
        switch (wakeFromStamp(looked, stamp.ns, 128, 128, 1 << 31, 48_000)) {
            .timed => |w| {
                if (w.late_ns) |late| rt_stats.recordWake(late);
                rt_stats.recordPointerBeyond(w.beyond_frames);
                measured += 1;
            },
            .stale => rt_stats.recordStaleWake(),
        }
    }
    const per_period_ns = timer.read() / iterations;
    rt_stats.reset();
    std.debug.print("\n[#543] the measurement of a wake: {d} ns a period, the clock read alone {d} ns ({d} of {d} measured)\n", .{ per_period_ns, clock_ns, measured, iterations });
    try std.testing.expectEqual(iterations, measured);
    const mode = @import("builtin").mode;
    const optimized = mode == .ReleaseFast or mode == .ReleaseSmall;
    if (optimized) try std.testing.expect(per_period_ns < 1_000);
}

test "alsa: a stamp older than the buffer is not of this wake: not counted, no MIDI anchor (#543, #537)" {
    const rate: u32 = 48_000;
    // The stamp of the start, 150 s before: what a change of the period left
    // when hw_params switched the stamps off.
    try std.testing.expect(wakeFromStamp(151 * std.time.ns_per_s, 1 * std.time.ns_per_s, 128, 128, 384, rate) == .stale);
    // Just inside the buffer and a period, the pointer past the period
    // counted with it: still this wake.
    const edge_ns: i128 = @as(i128, 512) * std.time.ns_per_s / rate;
    try std.testing.expect(wakeFromStamp(1_000_000_000 + edge_ns, 1_000_000_000, 128, 128, 384, rate) == .timed);
    try std.testing.expect(wakeFromStamp(1_000_000_000 + edge_ns + 1_000, 1_000_000_000, 128, 128, 384, rate) == .stale);
}

// Rawmidi (pub for midi_forward.zig)
/// snd_rawmidi_open comes back at once where the port is taken (alsa/rawmidi.h).
pub const SND_RAWMIDI_NONBLOCK: c_int = 2;
pub extern "asound" fn snd_rawmidi_open(in_rmidi: ?*?*snd_rawmidi_t, out_rmidi: ?*?*snd_rawmidi_t, name: [*:0]const u8, mode: c_int) c_int;
pub extern "asound" fn snd_rawmidi_close(rmidi: *snd_rawmidi_t) c_int;
pub extern "asound" fn snd_rawmidi_write(rmidi: *snd_rawmidi_t, buffer: [*]const u8, size: usize) c_long;
pub extern "asound" fn snd_rawmidi_read(rmidi: *snd_rawmidi_t, buffer: [*]u8, size: usize) c_long;
extern "asound" fn snd_rawmidi_drain(rmidi: *snd_rawmidi_t) c_int;
pub extern "asound" fn snd_rawmidi_nonblock(rmidi: *snd_rawmidi_t, nonblock: c_int) c_int;
pub extern "asound" fn snd_rawmidi_poll_descriptors_count(rmidi: *snd_rawmidi_t) c_int;
pub extern "asound" fn snd_rawmidi_poll_descriptors(rmidi: *snd_rawmidi_t, pfds: [*]std.posix.pollfd, space: c_uint) c_int;
const snd_rawmidi_params_t = opaque {};
const snd_rawmidi_status_t = opaque {};
extern "asound" fn snd_rawmidi_params_malloc(ptr: *?*snd_rawmidi_params_t) c_int;
extern "asound" fn snd_rawmidi_params_free(val: *snd_rawmidi_params_t) void;
extern "asound" fn snd_rawmidi_params_current(rmidi: *snd_rawmidi_t, params: *snd_rawmidi_params_t) c_int;
extern "asound" fn snd_rawmidi_params_set_buffer_size(rmidi: *snd_rawmidi_t, params: *snd_rawmidi_params_t, val: usize) c_int;
extern "asound" fn snd_rawmidi_params_get_buffer_size(params: *const snd_rawmidi_params_t) usize;
extern "asound" fn snd_rawmidi_params(rmidi: *snd_rawmidi_t, params: *snd_rawmidi_params_t) c_int;
extern "asound" fn snd_rawmidi_status_malloc(ptr: *?*snd_rawmidi_status_t) c_int;
extern "asound" fn snd_rawmidi_status_free(obj: *snd_rawmidi_status_t) void;
extern "asound" fn snd_rawmidi_status(rmidi: *snd_rawmidi_t, status: *snd_rawmidi_status_t) c_int;
extern "asound" fn snd_rawmidi_status_get_xruns(obj: *const snd_rawmidi_status_t) usize;

// Error string (for debugging)
extern "asound" fn snd_strerror(errnum: c_int) [*:0]const u8;

// POSIX RT scheduling (in libc)
extern "c" fn sched_setscheduler(pid: c_int, policy: c_int, param: *const sched_param_t) c_int;
extern "c" fn mlockall(flags: c_int) c_int;

// ── AlsaClient ────────────────────────────────────────────────────────

/// Sample format detected during card configuration.
pub const SampleFormat = enum { float_le, s32_le, s24_3le };

pub const AlsaClient = struct {
    pcm: *snd_pcm_t,
    process_fn: ?ProcessFn,
    midi_fn: ?MidiEventFn,
    sample_rate: u32,
    period_size: u32,
    buffer_size: u32,
    channels: u32,
    format: SampleFormat,
    running: std.atomic.Value(bool),
    audio_thread: ?std.Thread,
    conv_buf_l: [MAX_PERIOD]f32,
    conv_buf_r: [MAX_PERIOD]f32,
    write_buf: [MAX_PERIOD * 8]u8 align(4), // interleaved output buffer (aligned for f32/i32 casts)
    rawmidi: ?*snd_rawmidi_t,
    midi_thread: ?std.Thread,
    /// The kernel's status page of the stream (#543), or null.
    status_page: ?*const volatile MmapStatus = null,
    /// The first input of the card, linked to the playback, with
    /// `--modulator-input` only (#451, alsa_capture.zig).
    modulator: ?alsa_capture.Capture = null,
    card: u8 = 0,

    // RT diagnostics (written by audio thread, read by main thread for reporting)
    rt_diag: rt.RtDiagnostics = .{},

    /// XRuns of the device since start (the audio thread's own count).
    xrun_count: u32 = 0,

    /// The period sizes the device may be asked for (the UI's choice).
    /// The period is never changed by itself (#537): an adaptation meant to
    /// be off came on after 999 XRuns, grew the period for good and changed
    /// the latency of every measurement after it.
    const PERIOD_SIZES = [_]u32{ 32, 64, 128, 256, 512, 1024 };

    /// Requested period size from UI (0 = no request). Set via requestPeriodSize().
    var requested_period_size: std.atomic.Value(u32) = std.atomic.Value(u32).init(0);

    /// Request a new period size from the UI. Thread-safe (atomic).
    /// The audio thread picks this up on the next callback cycle.
    /// Period size of the running device, for requests that keep it.
    var active_period_size: std.atomic.Value(u32) = std.atomic.Value(u32).init(0);

    /// Set how many periods the device buffer holds (2..8, 0 = default for
    /// the period size) and reopen the buffer with the current period.
    pub fn requestBufferPeriods(periods: u32) bool {
        if (periods != 0 and (periods < 2 or periods > MAX_PERIODS_PER_BUFFER)) return false;
        buffer_periods_override.store(periods, .release);
        const period = active_period_size.load(.acquire);
        if (period != 0) requested_period_size.store(period, .release);
        return true;
    }

    pub fn requestPeriodSize(new_period: u32) void {
        requested_period_size.store(new_period, .release);
        std.debug.print("ALSA: period size change requested → {d} frames\n", .{new_period});
    }
    /// Engine capture to disk. The audio thread only pushes samples; file
    /// I/O happens on the writer thread of `capture_writer`.
    pub var capture_writer: capture.CaptureWriter = .{};

    /// Device xruns (the PCM ran empty and had to be recovered; under PipeWire
    /// a gap of cycles without us, graph_cycles.zig) since start.
    /// These are audible gaps. They are not the same as `mon_xrun_count` in
    /// main.zig, which counts callbacks that exceeded their time budget.
    pub var device_xruns: std.atomic.Value(u32) = std.atomic.Value(u32).init(0);

    pub const RECORD_MIN_MS: u32 = 100;
    pub const RECORD_MAX_MS: u32 = 30_000;
    const CAPTURE_FALLBACK_BASE = "/tmp/synth-recording";

    /// Number of frames for a recording of `duration_ms` at `sample_rate`.
    pub fn recordFrames(duration_ms: u32, sample_rate: u32) u32 {
        return capture.CaptureWriter.framesFor(duration_ms, sample_rate);
    }

    /// The longest run id a recording takes.
    pub const CAPTURE_ID_MAX: usize = 64;

    /// Whether `run_id` names a recording in its directory and nothing outside
    /// it (#536): letters, digits, '_' and '-', 1 to 64 of them. The id
    /// came from the network into a path; "../" took the recording wherever
    /// the engine's user may write.
    pub fn isCaptureId(run_id: []const u8) bool {
        if (run_id.len == 0 or run_id.len > CAPTURE_ID_MAX) return false;
        for (run_id) |c| {
            if (!std.ascii.isAlphanumeric(c) and c != '_' and c != '-') return false;
        }
        return true;
    }

    const RECORD_DIR_MAX = instance.EARS_ROOT.len + 1 + instance.NAME_MAX;
    pub const RECORD_PATH_MAX = RECORD_DIR_MAX + 1 + CAPTURE_ID_MAX + ".raw".len;

    /// The length a recording asked to be `duration_ms` long gets.
    pub fn recordMs(duration_ms: u32) u32 {
        return std.math.clamp(duration_ms, RECORD_MIN_MS, RECORD_MAX_MS);
    }

    /// Where `requestRecording` writes for `run_id` (`isCaptureId`, or null).
    pub fn recordingPath(out: *[RECORD_PATH_MAX]u8, run_id: ?[]const u8) []const u8 {
        const inst = &instance.current;
        const rid = run_id orelse return inst.path(out, CAPTURE_FALLBACK_BASE, ".raw") catch unreachable;
        var dir_buf: [RECORD_DIR_MAX]u8 = undefined;
        const dir = inst.ears_dir(&dir_buf, instance.EARS_ROOT) catch unreachable;
        return std.fmt.bufPrint(out, "{s}/{s}.raw", .{ dir, rid }) catch unreachable;
    }

    /// Request a recording of `duration_ms` milliseconds into
    /// `/srv/ears/{run_id}.raw` (`/srv/ears/{instance}/{run_id}.raw` for a
    /// named instance, instance.zig), with a `.ready` marker when it is
    /// complete, or, without a run id, into `/tmp/synth-recording.raw`
    /// (`-{instance}` before `.raw`).
    /// Refused if the id is not one (`isCaptureId`), the instance's
    /// directory is not its own or a recording is still running.
    pub const RecordAnswer = enum { accepted, bad_id, no_own_dir, busy };

    pub fn requestRecording(duration_ms: u32, run_id: ?[]const u8) RecordAnswer {
        const inst = &instance.current;
        if (run_id) |rid| {
            if (!isCaptureId(rid)) return .bad_id;
            if (!inst.ears_dir_ready(instance.EARS_ROOT)) {
                std.debug.print("ALSA: recording refused: {s}/{s} is no directory of its own\n", .{ instance.EARS_ROOT, inst.name() orelse "" });
                return .no_own_dir;
            }
        }
        const ms = recordMs(duration_ms);
        var path_buf: [RECORD_PATH_MAX]u8 = undefined;
        const path = recordingPath(&path_buf, run_id);
        const accepted = capture_writer.request(path, ms);
        if (accepted) {
            std.debug.print("ALSA: recording requested ({d}ms) → {s}\n", .{ ms, path });
        } else {
            std.debug.print("ALSA: recording request refused ({d}ms → {s}): capture busy or writer not running\n", .{ ms, path });
        }
        return if (accepted) .accepted else .busy;
    }

    /// Maximum cards to scan for probe/init.
    const MAX_CARDS: u8 = 8;

    /// Build "hw:N" device name string for card index.
    fn cardName(idx: u8) [8]u8 {
        var buf: [8]u8 = .{ 'h', 'w', ':', '0', 0, 0, 0, 0 };
        if (idx < 10) {
            buf[3] = '0' + idx;
            buf[4] = 0;
        } else {
            buf[3] = '0' + (idx / 10);
            buf[4] = '0' + (idx % 10);
            buf[5] = 0;
        }
        return buf;
    }

    /// Build "hw:N,0" rawmidi device name string for card index.
    fn midiName(idx: u8) [10]u8 {
        var buf: [10]u8 = .{ 'h', 'w', ':', '0', ',', '0', 0, 0, 0, 0 };
        if (idx < 10) {
            buf[3] = '0' + idx;
            buf[4] = ',';
            buf[5] = '0';
            buf[6] = 0;
        } else {
            buf[3] = '0' + (idx / 10);
            buf[4] = '0' + (idx % 10);
            buf[5] = ',';
            buf[6] = '0';
            buf[7] = 0;
        }
        return buf;
    }

    /// Probe for any ALSA hw:N playback device (scans cards 7→0).
    /// Reverse scan prefers USB audio interfaces (higher card numbers).
    /// Non-blocking open + immediate close — no resources held.
    pub fn probe() bool {
        var i: u8 = MAX_CARDS;
        while (i > 0) {
            i -= 1;
            const name = cardName(i);
            var pcm_ptr: ?*snd_pcm_t = null;
            if (snd_pcm_open(&pcm_ptr, @ptrCast(&name), SND_PCM_STREAM_PLAYBACK, 1) == 0) {
                if (pcm_ptr) |p| _ = snd_pcm_close(p);
                return true;
            }
        }
        return false;
    }

    /// Try to fully configure one ALSA hw:N card with mmap + stereo + 48kHz.
    /// Returns null if this card doesn't support our requirements.
    const CardConfig = struct {
        pcm: *snd_pcm_t,
        rate: u32,
        period_size: u32,
        buffer_size: u32,
        format: SampleFormat,
    };

    fn tryConfigureCard(idx: u8) ?CardConfig {
        const name = cardName(idx);
        var pcm_ptr: ?*snd_pcm_t = null;
        if (snd_pcm_open(&pcm_ptr, @ptrCast(&name), SND_PCM_STREAM_PLAYBACK, 0) < 0)
            return null;
        const pcm = pcm_ptr orelse return null;

        // HW params
        var hw: ?*snd_pcm_hw_params_t = null;
        if (snd_pcm_hw_params_malloc(&hw) < 0) {
            _ = snd_pcm_close(pcm);
            return null;
        }
        const hw_p = hw orelse {
            _ = snd_pcm_close(pcm);
            return null;
        };
        defer snd_pcm_hw_params_free(hw_p);

        if (snd_pcm_hw_params_any(pcm, hw_p) < 0) {
            _ = snd_pcm_close(pcm);
            return null;
        }
        if (snd_pcm_hw_params_set_access(pcm, hw_p, SND_PCM_ACCESS_RW_INTERLEAVED) < 0) {
            _ = snd_pcm_close(pcm);
            return null;
        }

        // Format: try FLOAT_LE → S32_LE → S24_3LE (UR22 etc.)
        var format: SampleFormat = .float_le;
        if (snd_pcm_hw_params_set_format(pcm, hw_p, SND_PCM_FORMAT_FLOAT_LE) < 0) {
            if (snd_pcm_hw_params_set_format(pcm, hw_p, SND_PCM_FORMAT_S32_LE) < 0) {
                if (snd_pcm_hw_params_set_format(pcm, hw_p, SND_PCM_FORMAT_S24_3LE) < 0) {
                    _ = snd_pcm_close(pcm);
                    return null;
                }
                format = .s24_3le;
            } else {
                format = .s32_le;
            }
        }
        if (snd_pcm_hw_params_set_channels(pcm, hw_p, 2) < 0) {
            _ = snd_pcm_close(pcm);
            return null;
        }
        var rate: c_uint = @intCast(preferred_sample_rate);
        if (snd_pcm_hw_params_set_rate_near(pcm, hw_p, &rate, null) < 0) {
            _ = snd_pcm_close(pcm);
            return null;
        }
        var period: snd_pcm_uframes_t = preferred_period;
        if (snd_pcm_hw_params_set_period_size_near(pcm, hw_p, &period, null) < 0) {
            _ = snd_pcm_close(pcm);
            return null;
        }
        var buf_size: snd_pcm_uframes_t = bufferFramesFor(@intCast(period));
        if (snd_pcm_hw_params_set_buffer_size_near(pcm, hw_p, &buf_size) < 0) {
            _ = snd_pcm_close(pcm);
            return null;
        }
        if (snd_pcm_hw_params(pcm, hw_p) < 0) {
            _ = snd_pcm_close(pcm);
            return null;
        }

        // Read back actual values
        var actual_period: snd_pcm_uframes_t = 0;
        var actual_buf: snd_pcm_uframes_t = 0;
        _ = snd_pcm_hw_params_get_period_size(hw_p, &actual_period, null);
        _ = snd_pcm_hw_params_get_buffer_size(hw_p, &actual_buf);

        if (actual_period > MAX_PERIOD) {
            _ = snd_pcm_close(pcm);
            return null;
        }

        if (!applySwParams(pcm, actual_period)) {
            _ = snd_pcm_close(pcm);
            return null;
        }

        return .{
            .pcm = pcm,
            .rate = @intCast(rate),
            .period_size = @intCast(actual_period),
            .buffer_size = @intCast(actual_buf),
            .format = format,
        };
    }

    /// Preferred audio output card index.
    /// Set via setPreferredCard() before init(), or falls back to reverse scan.
    /// TODO(WP-UI): Replace with runtime device selector in GUI.
    var preferred_pcm_card: u8 = 3;
    /// Preferred ALSA sample rate for headless test runs.
    /// O27 explicitly exercises 44.1/48/96k engine starts.
    var preferred_sample_rate: u32 = 48000;

    /// The card was named (--device): when it does not open as asked, no
    /// other card is taken (#538). With the UR22 held at 48 kHz by a capture,
    /// a start at 44.1 kHz went to the onboard chip (hw:2) and ran there.
    var pcm_card_named: bool = false;

    /// Override the preferred PCM card index (call before init).
    pub fn setPreferredCard(card: u8) void {
        preferred_pcm_card = card;
        pcm_card_named = true;
    }

    /// True when the card was named: no other card and no other backend
    /// stands in for it.
    pub fn cardNamed() bool {
        return pcm_card_named;
    }

    /// Override the preferred ALSA sample rate (call before init).
    pub fn setPreferredSampleRate(rate: u32) void {
        preferred_sample_rate = rate;
    }

    /// Period the device is opened with. 128 frames (2.7 ms at 48 kHz) is
    /// the block the performance budgets are written for. Loopback through
    /// the UR22: 9.4 ms round trip, against 14.5 ms with the 256 frames used
    /// before; with 128 voices the queue still held 1.7 ms at every refill.
    pub const DEFAULT_PERIOD_FRAMES: u32 = 128;
    var preferred_period: u32 = DEFAULT_PERIOD_FRAMES;

    /// Override the period the device is opened with (call before init).
    /// Only the sizes the engine can switch between are accepted.
    pub fn setPreferredPeriod(frames: u32) bool {
        for (PERIOD_SIZES) |size| {
            if (size == frames) {
                preferred_period = frames;
                return true;
            }
        }
        return false;
    }

    pub fn preferredPeriod() u32 {
        return preferred_period;
    }

    /// Preferred MIDI input card index.
    /// Set via setPreferredMidiCard() before init(), or falls back to forward scan.
    var preferred_midi_card: u8 = 0xFF; // 0xFF = auto-scan

    /// Override the preferred MIDI card index (call before init).
    pub fn setPreferredMidiCard(card: u8) void {
        preferred_midi_card = card;
    }

    /// What the device gave instead of what was asked (#538). A stream on the
    /// same clock holds its rate and period: on the UR22 a running capture
    /// (arecord) kept the playback at 48 kHz and 128 frames, and a request
    /// for 44.1 kHz or 32 frames was reported as done.
    fn reportDeviceChoice(what: []const u8, asked: u32, got: u32) void {
        if (asked == got) return;
        std.debug.print("ALSA: the device gave {s} {d}, not the {d} asked for (a stream on the same clock holds it)\n", .{ what, got, asked });
    }

    /// Period of the running device in frames, for engine_info (#538).
    var period_frames_ptr: ?*std.atomic.Value(u32) = null;

    /// Set the shared period atomic (call after init, before start).
    pub fn setPeriodAtomic(ptr: *std.atomic.Value(u32)) void {
        period_frames_ptr = ptr;
    }

    /// Shared atomic for reporting current audio latency to UI.
    /// Updated dynamically when period size changes (XRun adaptation).
    var latency_us_ptr: ?*std.atomic.Value(u32) = null;

    /// Set shared latency atomic (call after init, before start).
    pub fn setLatencyAtomic(ptr: *std.atomic.Value(u32)) void {
        latency_us_ptr = ptr;
    }

    /// Open ALSA hw:N with mmap interleaved access.
    /// Tries preferred card first, then reverse-scans 7→0 as fallback.
    /// Format fallback: FLOAT_LE → S32_LE → S24_3LE.
    pub fn init(process_fn: ?ProcessFn, midi_fn: ?MidiEventFn) !AlsaClient {
        // Try preferred card first (UR22), then fall back to reverse scan
        var cfg: ?CardConfig = null;
        var card_idx: u8 = preferred_pcm_card;
        cfg = tryConfigureCard(preferred_pcm_card);
        if (cfg == null and pcm_card_named) {
            std.debug.print("ALSA: hw:{d}, named with --device, does not open at {d} Hz and {d} frames; no other card is taken\n", .{
                preferred_pcm_card, preferred_sample_rate, preferred_period,
            });
            return error.AlsaOpenFailed;
        }
        if (cfg == null) {
            // Fallback: reverse scan (7→0) — prefers USB audio (higher card numbers)
            card_idx = MAX_CARDS;
            while (card_idx > 0) {
                card_idx -= 1;
                if (tryConfigureCard(card_idx)) |c| {
                    cfg = c;
                    break;
                }
            }
        }
        const config = cfg orelse return error.AlsaOpenFailed;

        // ── Rawmidi (try preferred card first, then scan all) ──
        const found = openRawMidi();
        const rawmidi = found.rawmidi;
        const midi_card = found.card;

        const fmt_name: []const u8 = switch (config.format) {
            .float_le => "FLOAT_LE",
            .s32_le => "S32_LE",
            .s24_3le => "S24_3LE",
        };
        std.debug.print("ALSA: opened hw:{d} ({s}, period={d}, buf={d}, rate={d}Hz)\n", .{
            card_idx, fmt_name, config.period_size, config.buffer_size, config.rate,
        });
        reportDeviceChoice("a rate of", preferred_sample_rate, config.rate);
        reportDeviceChoice("a period of", preferred_period, config.period_size);
        if (midi_card != 0xFF) {
            std.debug.print("ALSA: rawmidi hw:{d},0 opened for MIDI input\n", .{midi_card});
        } else {
            std.debug.print("ALSA: no rawmidi device found — MIDI input disabled\n", .{});
        }

        return AlsaClient{
            .pcm = config.pcm,
            .process_fn = process_fn,
            .midi_fn = midi_fn,
            .sample_rate = config.rate,
            .period_size = config.period_size,
            .buffer_size = config.buffer_size,
            .channels = 2,
            .format = config.format,
            .running = std.atomic.Value(bool).init(false),
            .audio_thread = null,
            .conv_buf_l = [_]f32{0.0} ** MAX_PERIOD,
            .conv_buf_r = [_]f32{0.0} ** MAX_PERIOD,
            .write_buf = [_]u8{0} ** (MAX_PERIOD * 8),
            .rawmidi = rawmidi,
            .midi_thread = null,
            .status_page = mapStatusPage(config.pcm),
            .card = card_idx,
            .modulator = openModulator(card_idx, config),
        };
    }

    fn captureFormat(format: SampleFormat) alsa_capture.Format {
        return switch (format) {
            .float_le => .float_le,
            .s32_le => .s32_le,
            .s24_3le => .s24_3le,
        };
    }

    fn openModulator(card_idx: u8, config: CardConfig) ?alsa_capture.Capture {
        if (!alsa_capture.wanted) return null;
        const name = cardName(card_idx);
        return alsa_capture.Capture.open(@ptrCast(&name), config.pcm, config.rate, config.period_size, config.buffer_size, captureFormat(config.format));
    }

    /// Spawn RT audio thread + optional MIDI thread. Returns immediately
    /// (like JACK — caller must spin-wait on a running flag).
    pub fn start(self: *AlsaClient) !void {
        active_period_size.store(self.period_size, .release);
        self.running.store(true, .release);
        // Without the writer thread recording requests are refused; audio is not affected.
        capture_writer.start() catch |err| {
            std.debug.print("ALSA: capture writer thread failed to start: {s}\n", .{@errorName(err)});
        };
        self.audio_thread = std.Thread.spawn(.{}, audioThreadFn, .{self}) catch
            return error.AlsaThreadFailed;
        if (self.rawmidi != null and self.midi_fn != null) {
            self.midi_thread = std.Thread.spawn(.{ .stack_size = rt.WORKER_STACK_SIZE }, midiThreadFn, .{self}) catch null;
        }
    }

    /// Stop audio processing and release all resources.
    pub fn deinit(self: *AlsaClient) void {
        self.running.store(false, .release);
        if (self.audio_thread) |t| t.join();
        if (self.midi_thread) |t| t.join();
        capture_writer.stop();
        _ = snd_pcm_drop(self.pcm);
        if (self.modulator) |*m| m.close();
        self.modulator = null;
        if (self.status_page) |page| {
            const bytes: [*]align(std.heap.page_size_min) const u8 = @ptrCast(@alignCast(@volatileCast(page)));
            std.posix.munmap(bytes[0..std.heap.pageSize()]);
            self.status_page = null;
        }
        _ = snd_pcm_close(self.pcm);
        if (self.rawmidi) |rm| _ = snd_rawmidi_close(rm);
    }

    // ── RT Audio Thread (writei — simpler + more robust than mmap for USB) ──

    fn audioThreadFn(self: *AlsaClient) void {
        // ── RT-Hardening (WP-028) ──
        // setupAudioThread: mlockall → SCHED_FIFO/RR fallback → CPU pinning → stack pre-fault
        self.rt_diag = rt.setupAudioThread(.{
            .preferred_core = null, // auto-detect best core
        });

        // Pre-fault audio buffers (struct fields — touch every page)
        rt.prefaultBuffer(&self.conv_buf_l);
        rt.prefaultBuffer(&self.conv_buf_r);

        if (snd_pcm_prepare(self.pcm) < 0) return;

        const bytes_per_frame: u32 = switch (self.format) {
            .float_le, .s32_le => 8, // 4 bytes × 2 channels
            .s24_3le => 6, // 3 bytes × 2 channels
        };

        std.debug.print("ALSA: audio thread started (writei, {d}B/frame, period={d}, sched={s})\n", .{
            bytes_per_frame, self.period_size, self.rt_diag.scheduler.label(),
        });

        while (self.running.load(.acquire)) {
            // Check for UI-requested period size change
            const req_period = requested_period_size.load(.acquire);
            if (req_period != 0) {
                requested_period_size.store(0, .release);
                const old_period = self.period_size;
                // The capture goes with the playback's period: closed, and
                // opened again with the new one.
                if (self.modulator) |*m| {
                    m.close();
                    self.modulator = null;
                }
                if (self.reconfigurePcm(req_period)) {
                    self.xrun_count = 0;
                    std.debug.print("ALSA: period changed {d} → {d} (UI request)\n", .{ old_period, self.period_size });
                    reportDeviceChoice("a period of", req_period, self.period_size);
                    if (alsa_capture.wanted) {
                        const name = cardName(self.card);
                        self.modulator = alsa_capture.Capture.open(@ptrCast(&name), self.pcm, self.sample_rate, self.period_size, self.buffer_size, captureFormat(self.format));
                        if (self.modulator != null) _ = snd_pcm_prepare(self.pcm);
                    }
                } else {
                    std.debug.print("ALSA: period change to {d} failed, keeping {d}\n", .{ req_period, self.period_size });
                }
            }

            // Block until one period of space is available (1s timeout)
            const wait_ret = snd_pcm_wait(self.pcm, 1000);
            if (wait_ret == 0) continue; // timeout, check running flag
            if (wait_ret < 0) {
                if (snd_pcm_recover(self.pcm, wait_ret, 1) < 0) break;
                self.handleXrun();
                continue;
            }

            // The period's work starts here, at the wake: what follows
            // until the last write is the thread's work, the wait above is not.
            const woke = rt_stats.nowNs();
            var frames_done: u64 = 0;
            defer if (frames_done > 0) rt_stats.periodDone(rt_stats.nowNs() -| woke, frames_done, self.period_size, self.sample_rate);

            // The status page just before and after the look at the pointer:
            // the stamp of the pointer avail_update saw (#543).
            const probe_start = midi_timing.nowNs();
            const page_before = if (self.status_page) |page| readStatusPage(page) else null;
            const probe_mid = midi_timing.nowNs();
            const avail_raw = snd_pcm_avail_update(self.pcm);
            const looked = midi_timing.nowNs();
            if (avail_raw < 0) {
                if (snd_pcm_recover(self.pcm, @intCast(avail_raw), 1) < 0) break;
                self.handleXrun();
                continue;
            }
            const page_after = if (self.status_page) |page| readStatusPage(page) else null;

            // How late this wake is (#543): from the driver's move of the
            // pointer to the thread running. With more than a period free,
            // the period was free earlier by what is beyond it.
            const free_ns = self.recordWakeLateness(pairedStamp(page_before, page_after), @intCast(avail_raw), looked);
            rt_stats.recordWakeProbe(@intCast(@max(0, (probe_mid - probe_start) + (midi_timing.nowNs() - looked))));
            var period_index: i64 = 0;

            // Process one period at a time until buffer is adequately filled
            var avail: snd_pcm_uframes_t = @intCast(avail_raw);
            // What is still waiting to be played is the margin against an underrun.
            rt_stats.recordQueue(self.buffer_size -| @as(u32, @intCast(@min(avail, self.buffer_size))), self.period_size);
            while (avail >= self.period_size and self.running.load(.monotonic)) {
                const chunk: u32 = self.period_size;

                // Where this period starts in time, for the MIDI of the block
                // (#537): the first free period became free at free_ns, each
                // further one a period later.
                if (free_ns) |first| {
                    midi_timing.setAnchor(first + period_index * @as(i64, @intCast(@as(u64, chunk) * std.time.ns_per_s / @max(1, self.sample_rate))));
                }
                period_index += 1;

                // The first input of the period, for the vocoders (#451).
                if (self.modulator) |*m| {
                    if (modulator_sink) |sink| sink(m.read(chunk));
                }
                // Generate audio into planar conv buffers
                if (self.process_fn) |process| {
                    process(&self.conv_buf_l, &self.conv_buf_r, chunk);
                } else {
                    @memset(self.conv_buf_l[0..chunk], 0.0);
                    @memset(self.conv_buf_r[0..chunk], 0.0);
                }

                if (self.modulator != null) {
                    if (modulator_sink) |sink| sink(null);
                }
                // Interleave planar → write_buf
                self.interleaveToWriteBuf(chunk);

                // Engine capture: copies into a ring, the writer thread does the file I/O.
                capture_writer.push(self.conv_buf_l[0..chunk], self.conv_buf_r[0..chunk], self.sample_rate);

                // Write interleaved samples to ALSA (handles ring buffer wrap internally)
                const ret = snd_pcm_writei(self.pcm, &self.write_buf, chunk);
                if (ret < 0) {
                    _ = snd_pcm_recover(self.pcm, @intCast(ret), 1);
                    self.handleXrun();
                    break; // re-enter outer loop (wait + avail_update)
                }
                frames_done += @intCast(ret);
                avail -|= @intCast(ret);
            }
        }
    }

    /// Records how late this wake is and returns when the first free period
    /// became free (CLOCK_MONOTONIC, ns), or null without a stamp that
    /// belongs to `avail`.
    fn recordWakeLateness(self: *AlsaClient, stamp: ?PageStamp, avail: snd_pcm_uframes_t, now_ns: i128) ?i64 {
        const ts = stamp orelse return null;
        return switch (wakeFromStamp(now_ns, ts.ns, avail, self.period_size, self.buffer_size, self.sample_rate)) {
            .stale => blk: {
                rt_stats.recordStaleWake();
                break :blk null;
            },
            .timed => |w| blk: {
                if (w.late_ns) |late| rt_stats.recordWake(late);
                rt_stats.recordPointerBeyond(w.beyond_frames);
                break :blk w.free_ns;
            },
        };
    }

    /// Count an XRun of the device.
    fn handleXrun(self: *AlsaClient) void {
        self.xrun_count += 1;
        _ = device_xruns.fetchAdd(1, .monotonic);
    }

    /// Reconfigure PCM with a new period size. Returns true on success.
    /// Requires: PCM must be in a recoverable state (after snd_pcm_recover).
    fn reconfigurePcm(self: *AlsaClient, new_period: u32) bool {
        // Drop current playback state
        _ = snd_pcm_drop(self.pcm);

        // Reconfigure HW params with new period
        var hw_p: ?*snd_pcm_hw_params_t = null;
        if (snd_pcm_hw_params_malloc(&hw_p) < 0) return false;
        defer snd_pcm_hw_params_free(hw_p.?);

        if (snd_pcm_hw_params_any(self.pcm, hw_p.?) < 0) return false;

        const access: c_int = SND_PCM_ACCESS_RW_INTERLEAVED;
        if (snd_pcm_hw_params_set_access(self.pcm, hw_p.?, access) < 0) return false;

        const fmt: c_int = switch (self.format) {
            .float_le => SND_PCM_FORMAT_FLOAT_LE,
            .s32_le => SND_PCM_FORMAT_S32_LE,
            .s24_3le => SND_PCM_FORMAT_S24_3LE,
        };
        if (snd_pcm_hw_params_set_format(self.pcm, hw_p.?, fmt) < 0) return false;
        if (snd_pcm_hw_params_set_channels(self.pcm, hw_p.?, 2) < 0) return false;

        var rate: c_uint = @intCast(self.sample_rate);
        if (snd_pcm_hw_params_set_rate_near(self.pcm, hw_p.?, &rate, null) < 0) return false;

        var period: snd_pcm_uframes_t = new_period;
        if (snd_pcm_hw_params_set_period_size_near(self.pcm, hw_p.?, &period, null) < 0) return false;

        var buf_size: snd_pcm_uframes_t = bufferFramesFor(new_period);
        if (snd_pcm_hw_params_set_buffer_size_near(self.pcm, hw_p.?, &buf_size) < 0) return false;

        if (snd_pcm_hw_params(self.pcm, hw_p.?) < 0) return false;
        // hw_params puts alsa-lib's software defaults back: start at the first
        // frame and no time stamps, the stamp left as it was at the last
        // trigger. The lateness of the wake and the MIDI anchor read a moment
        // minutes old after every change of the period (#543, #537).
        if (!applySwParams(self.pcm, period)) return false;

        // Update internal state
        self.period_size = @intCast(period);
        self.buffer_size = @intCast(buf_size);
        active_period_size.store(self.period_size, .release);

        if (period_frames_ptr) |ptr| ptr.store(self.period_size, .release);

        // Update shared latency atomic for UI
        if (latency_us_ptr) |ptr| {
            // What is queued in front of the converter, not one period.
            const new_us: u32 = @intCast(@as(u64, self.buffer_size) * 1_000_000 / @as(u64, self.sample_rate));
            ptr.store(new_us, .release);
        }

        // Prepare for playback
        if (snd_pcm_prepare(self.pcm) < 0) return false;

        return true;
    }

    /// Interleave planar conv_buf_l/conv_buf_r into write_buf for snd_pcm_writei.
    fn interleaveToWriteBuf(self: *AlsaClient, frames: u32) void {
        switch (self.format) {
            .float_le => {
                const buf: [*]f32 = @ptrCast(@alignCast(&self.write_buf));
                for (0..frames) |i| {
                    buf[i * 2] = self.conv_buf_l[i];
                    buf[i * 2 + 1] = self.conv_buf_r[i];
                }
            },
            .s32_le => {
                const buf: [*]i32 = @ptrCast(@alignCast(&self.write_buf));
                for (0..frames) |i| {
                    buf[i * 2] = f32ToS32(self.conv_buf_l[i]);
                    buf[i * 2 + 1] = f32ToS32(self.conv_buf_r[i]);
                }
            },
            .s24_3le => {
                // S24_3LE: 3 bytes per sample, 6 bytes per stereo frame
                for (0..frames) |i| {
                    const raw_l: u24 = f32ToS24(self.conv_buf_l[i]);
                    const raw_r: u24 = f32ToS24(self.conv_buf_r[i]);
                    const wl: u32 = raw_l;
                    const wr: u32 = raw_r;
                    const off = i * 6;
                    // L channel (bytes 0,1,2)
                    self.write_buf[off + 0] = @truncate(wl);
                    self.write_buf[off + 1] = @truncate(wl >> 8);
                    self.write_buf[off + 2] = @truncate(wl >> 16);
                    // R channel (bytes 3,4,5)
                    self.write_buf[off + 3] = @truncate(wr);
                    self.write_buf[off + 4] = @truncate(wr >> 8);
                    self.write_buf[off + 5] = @truncate(wr >> 16);
                }
            },
        }
    }

    // ── MIDI Thread (rawmidi non-blocking read) ───────────────────────

    fn midiThreadFn(self: *AlsaClient) void {
        const rm = self.rawmidi orelse return;
        const midi_handler = self.midi_fn orelse return;
        readRawMidi(rm, midi_handler, &self.running, "ALSA");
    }
};

// ── Rawmidi input, for ALSA and PipeWire ──────────────────────────────

/// The rawmidi device of the MIDI input, non-blocking: the card asked for
/// (`--midi`), or else the first that opens.
pub fn openRawMidi() struct { rawmidi: ?*snd_rawmidi_t, card: u8 } {
    var rawmidi: ?*snd_rawmidi_t = null;
    const preferred = AlsaClient.preferred_midi_card;
    if (preferred != 0xFF) {
        const mname = AlsaClient.midiName(preferred);
        if (snd_rawmidi_open(&rawmidi, null, @ptrCast(&mname), 0) == 0) {
            prepare_midi_input(rawmidi.?);
            return .{ .rawmidi = rawmidi, .card = preferred };
        }
    }
    for (0..AlsaClient.MAX_CARDS) |mi| {
        const mname = AlsaClient.midiName(@intCast(mi));
        if (snd_rawmidi_open(&rawmidi, null, @ptrCast(&mname), 0) == 0) {
            prepare_midi_input(rawmidi.?);
            return .{ .rawmidi = rawmidi, .card = @intCast(mi) };
        }
    }
    return .{ .rawmidi = null, .card = 0xFF };
}

/// Where a MIDI clock is sent (midi_clock.Sender): the rawmidi output of
/// the card asked for (`--midi`), or else the first that opens.
pub const clock_port: midi_clock.Port = .{ .open = open_clock_out, .write = write_clock_byte, .close = close_clock_out };

/// A MIDI output for writing that waits (a byte is out when the write is
/// back). Opened without waiting: where another program holds the port, the
/// open would come back only when that one lets go, and the sender could not
/// be stopped until then.
fn open_out(out: *?*snd_rawmidi_t, name: [*:0]const u8) bool {
    if (snd_rawmidi_open(null, out, name, SND_RAWMIDI_NONBLOCK) != 0) return false;
    if (snd_rawmidi_nonblock(out.*.?, 0) == 0) return true;
    _ = snd_rawmidi_close(out.*.?);
    out.* = null;
    return false;
}

fn open_clock_out() ?*anyopaque {
    var out: ?*snd_rawmidi_t = null;
    const preferred = AlsaClient.preferred_midi_card;
    if (preferred != 0xFF) {
        const mname = AlsaClient.midiName(preferred);
        if (open_out(&out, @ptrCast(&mname))) return out;
    }
    for (0..AlsaClient.MAX_CARDS) |mi| {
        const mname = AlsaClient.midiName(@intCast(mi));
        if (open_out(&out, @ptrCast(&mname))) {
            std.debug.print("midi clock: sending to hw:{d},0\n", .{mi});
            return out;
        }
    }
    return null;
}

fn write_clock_byte(port: *anyopaque, byte: u8) bool {
    // Blocking: one byte goes out in 320 us on a DIN cable, at once on USB.
    return snd_rawmidi_write(@ptrCast(port), @ptrCast(&byte), 1) == 1;
}

fn close_clock_out(port: *anyopaque) void {
    _ = snd_rawmidi_close(@ptrCast(port));
}

/// What a device keeps while the reader is not scheduled. The kernel's own
/// 4096 bytes are 1.3 s on a wire of 31250 baud, but a USB keyboard or a
/// program sends as fast as it can, and an exclusive message of a few
/// kilobytes fills them at once.
const MIDI_BUFFER: usize = 64 * 1024;

/// How much `rm` keeps from now on (at most `size`; what it had, if it does
/// not take more).
fn enlarge_midi_buffer(rm: *snd_rawmidi_t, size: usize) usize {
    var made: ?*snd_rawmidi_params_t = null;
    if (snd_rawmidi_params_malloc(&made) < 0) return 0;
    const params = made orelse return 0;
    defer snd_rawmidi_params_free(params);
    if (snd_rawmidi_params_current(rm, params) < 0) return 0;
    const before = snd_rawmidi_params_get_buffer_size(params);
    if (before >= size) return before;
    if (snd_rawmidi_params_set_buffer_size(rm, params, size) < 0 or snd_rawmidi_params(rm, params) < 0) return before;
    return snd_rawmidi_params_get_buffer_size(params);
}

/// A device just opened, made ready for `readRawMidi`. Not by the reader
/// itself: making the buffer larger drops what is in it, and a key may be
/// struck between the opening and the thread's first look.
fn prepare_midi_input(rm: *snd_rawmidi_t) void {
    _ = snd_rawmidi_nonblock(rm, 1);
    const keeps = enlarge_midi_buffer(rm, MIDI_BUFFER);
    if (keeps < MIDI_BUFFER) std.debug.print("rawmidi: the device keeps {d} bytes at the most\n", .{keeps});
}

/// A device as `raw_midi_in.read` reads it.
const DevicePort = struct {
    rm: *snd_rawmidi_t,
    /// A device that ran over does not say so when it is read: it counts the
    /// bytes it had to drop, and forgets the count once asked.
    status: ?*snd_rawmidi_status_t = null,
    fds: [4]std.posix.pollfd = undefined,
    count: usize = 0,

    fn of(rm: *snd_rawmidi_t) DevicePort {
        var port = DevicePort{ .rm = rm };
        _ = snd_rawmidi_status_malloc(&port.status);
        // Wait for the device instead of looking every millisecond:
        // a message is stamped when it comes, not up to 1 ms later.
        const count = snd_rawmidi_poll_descriptors(rm, &port.fds, port.fds.len);
        if (count > 0) port.count = @intCast(count);
        return port;
    }

    pub fn read(self: *DevicePort, buf: []u8) c_long {
        return snd_rawmidi_read(self.rm, buf.ptr, buf.len);
    }

    pub fn lost(self: *DevicePort) bool {
        const status = self.status orelse return false;
        return snd_rawmidi_status(self.rm, status) == 0 and snd_rawmidi_status_get_xruns(status) > 0;
    }

    pub fn wait(self: *DevicePort) bool {
        return raw_midi_in.wait_for(self.fds[0..self.count]);
    }
};

/// Read MIDI from `rm` until `running` falls or the device is gone, each
/// message handed on as it comes. `who` names the backend in the log.
pub fn readRawMidi(rm: *snd_rawmidi_t, handler: MidiEventFn, running: *const std.atomic.Value(bool), who: []const u8) void {
    // Stamped when it comes (#537): the reader runs at real-time priority,
    // below the audio thread, or a busy host stamps it late.
    const fifo = rt.setThreadFifo(60);
    std.debug.print("{s}: MIDI thread started (reading rawmidi, {s})\n", .{ who, if (fifo) "SCHED_FIFO 60" else "normal priority" });
    var port = DevicePort.of(rm);
    defer if (port.status) |status| snd_rawmidi_status_free(status);
    raw_midi_in.read(&port, handler, running, who);
}

/// MIDI from a rawmidi device on a thread of its own, for a backend that
/// has no MIDI of its own (PipeWire, #537): the keyboard reached the engine
/// only through the UI there.
pub const RawMidiInput = struct {
    rawmidi: ?*snd_rawmidi_t = null,
    card: u8 = 0xFF,
    handler: ?MidiEventFn = null,
    running: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    thread: ?std.Thread = null,

    pub fn open(handler: ?MidiEventFn) RawMidiInput {
        if (handler == null) return .{};
        const found = openRawMidi();
        if (found.rawmidi == null) {
            std.debug.print("rawmidi: no device found, MIDI input disabled\n", .{});
        } else {
            std.debug.print("rawmidi: hw:{d},0 opened for MIDI input\n", .{found.card});
        }
        return .{ .rawmidi = found.rawmidi, .card = found.card, .handler = handler };
    }

    /// `self` at its final address: the thread keeps it.
    pub fn start(self: *RawMidiInput) void {
        if (self.rawmidi == null or self.handler == null or self.thread != null) return;
        self.running.store(true, .release);
        self.thread = std.Thread.spawn(.{ .stack_size = rt.WORKER_STACK_SIZE }, run, .{self}) catch blk: {
            self.running.store(false, .release);
            break :blk null;
        };
    }

    fn run(self: *RawMidiInput) void {
        readRawMidi(self.rawmidi.?, self.handler.?, &self.running, "PipeWire");
    }

    pub fn close(self: *RawMidiInput) void {
        self.running.store(false, .release);
        if (self.thread) |t| t.join();
        self.thread = null;
        if (self.rawmidi) |rm| _ = snd_rawmidi_close(rm);
        self.rawmidi = null;
    }
};

// ── Format Conversion Helpers ─────────────────────────────────────────

/// Convert f32 [-1.0, +1.0] to S32_LE [-2^31, +2^31-1].
/// Clamped at boundaries to prevent overflow. Used in RT audio thread.
pub inline fn f32ToS32(x: f32) i32 {
    if (x >= 1.0) return std.math.maxInt(i32);
    if (x <= -1.0) return std.math.minInt(i32);
    return @intFromFloat(x * 2147483648.0);
}

/// Convert S32_LE to f32. Inverse of f32ToS32 (within f32 precision).
pub inline fn s32ToF32(x: i32) f32 {
    return @as(f32, @floatFromInt(x)) / 2147483648.0;
}

/// Convert f32 [-1.0, +1.0] to S24_3LE [0, 0xFFFFFF] (unsigned 24-bit packed).
/// Returns u24 as u32 for byte extraction. Clamped at boundaries.
pub inline fn f32ToS24(x: f32) u24 {
    const scaled: i32 = if (x >= 1.0)
        std.math.maxInt(i24)
    else if (x <= -1.0)
        std.math.minInt(i24)
    else
        @intFromFloat(x * 8388608.0); // 2^23
    return @bitCast(@as(i24, @intCast(std.math.clamp(scaled, std.math.minInt(i24), std.math.maxInt(i24)))));
}

/// Expected byte count for a MIDI channel message given its status byte.
/// A channel message taken out of a raw MIDI byte stream.
pub const RawMidiMessage = struct {
    bytes: [3]u8,
    len: u8,
};

/// Channel messages out of a raw MIDI byte stream, as the MIDI 1.0
/// specification has it (#533).
///
/// It used to skip every byte from 0xF0 up and keep the last status: the
/// data of a system exclusive message (a Launchkey sends them) and of a
/// system common one went on as the data of the last note or controller,
/// and came out as notes nobody played and never let go of.
///
/// - Real-time bytes (0xF8 to 0xFF) may stand anywhere, even inside another
///   message; they change nothing.
/// - System exclusive (0xF0 to 0xF7) and system common (0xF1 to 0xF6)
///   messages end the running status. The data of an exclusive message, up
///   to its 0xF7, and the one or two data bytes of 0xF1, 0xF2 and 0xF3, are
///   dropped.
/// - Data bytes with no status before them are dropped.
pub const RawMidiParser = struct {
    status: u8 = 0,
    data: [2]u8 = .{ 0, 0 },
    have: u8 = 0,
    in_exclusive: bool = false,
    /// Data bytes of a system common message still to drop.
    skip: u8 = 0,

    pub fn feed(self: *RawMidiParser, byte: u8) ?RawMidiMessage {
        if (byte >= 0xF8) return null;
        if (byte >= 0xF0) {
            self.status = 0;
            self.have = 0;
            self.in_exclusive = byte == 0xF0;
            self.skip = switch (byte) {
                0xF1, 0xF3 => 1,
                0xF2 => 2,
                else => 0,
            };
            return null;
        }
        if (byte & 0x80 != 0) {
            self.status = byte;
            self.have = 0;
            self.in_exclusive = false;
            self.skip = 0;
            return null;
        }
        if (self.in_exclusive) return null;
        if (self.skip > 0) {
            self.skip -= 1;
            return null;
        }
        if (self.status == 0) return null;
        const wanted: u8 = @intCast(midiMsgLen(self.status) - 1);
        self.data[self.have] = byte;
        self.have += 1;
        if (self.have < wanted) return null;
        // Complete; the status stays for running status.
        self.have = 0;
        return .{ .bytes = .{ self.status, self.data[0], if (wanted == 2) self.data[1] else 0 }, .len = wanted + 1 };
    }
};

fn feed_all(parser: *RawMidiParser, bytes: []const u8, out: []RawMidiMessage) usize {
    var n: usize = 0;
    for (bytes) |byte| {
        if (parser.feed(byte)) |message| {
            out[n] = message;
            n += 1;
        }
    }
    return n;
}

test "record: a run id names a file in /srv/ears and nothing outside it (#536)" {
    const ok = AlsaClient.isCaptureId;
    try std.testing.expect(ok("run_20261122T123456_0001"));
    try std.testing.expect(ok("osc-saw_1"));
    try std.testing.expect(ok("a" ** 64));
    try std.testing.expect(!ok("a" ** 65));
    try std.testing.expect(!ok(""));
    try std.testing.expect(!ok("../../etc/hosts"));
    try std.testing.expect(!ok(".."));
    try std.testing.expect(!ok("a/b"));
    try std.testing.expect(!ok("run.raw"));
    try std.testing.expect(!ok("run\x00"));
    try std.testing.expect(!ok("run id"));
    // Refused before anything is asked of the writer.
    try std.testing.expectEqual(AlsaClient.RecordAnswer.bad_id, AlsaClient.requestRecording(1000, "../x"));
}

test "raw MIDI: the data of a system exclusive message after a note is no note (#533)" {
    var parser: RawMidiParser = .{};
    var out: [16]RawMidiMessage = undefined;
    // A note on, then an exclusive message of a Launchkey (its bytes would
    // have been three more notes on), then the note's off by running status.
    const stream = [_]u8{ 0x90, 60, 100, 0xF0, 0x00, 0x20, 0x29, 0x02, 0x0F, 0x00, 0x7F, 0xF7, 0x80, 60, 0 };
    const n = feed_all(&parser, &stream, &out);
    try std.testing.expectEqual(@as(usize, 2), n);
    try std.testing.expectEqualSlices(u8, &.{ 0x90, 60, 100 }, out[0].bytes[0..out[0].len]);
    try std.testing.expectEqualSlices(u8, &.{ 0x80, 60, 0 }, out[1].bytes[0..out[1].len]);
}

test "raw MIDI: running status, real time bytes anywhere, system common data dropped (#533)" {
    var parser: RawMidiParser = .{};
    var out: [16]RawMidiMessage = undefined;
    // Two notes by running status, a clock in the middle of the second;
    // then a song position (two data bytes), whose data is no note; then
    // data with no status before it; then a program change.
    const stream = [_]u8{ 0x90, 60, 100, 62, 0xF8, 90, 0xF2, 0x10, 0x20, 64, 70, 0xC1, 5 };
    const n = feed_all(&parser, &stream, &out);
    try std.testing.expectEqual(@as(usize, 3), n);
    try std.testing.expectEqualSlices(u8, &.{ 0x90, 60, 100 }, out[0].bytes[0..out[0].len]);
    try std.testing.expectEqualSlices(u8, &.{ 0x90, 62, 90 }, out[1].bytes[0..out[1].len]);
    try std.testing.expectEqualSlices(u8, &.{ 0xC1, 5 }, out[2].bytes[0..out[2].len]);
}

test "raw MIDI: an exclusive message ended by a status byte, and a clock inside it (#533)" {
    var parser: RawMidiParser = .{};
    var out: [16]RawMidiMessage = undefined;
    // No F7: a new status ends the exclusive message (as the spec allows).
    const stream = [_]u8{ 0xF0, 0x7E, 0xF8, 0x7F, 0x06, 0xB0, 64, 127, 0xF0, 0x01, 0xF7, 1, 2 };
    const n = feed_all(&parser, &stream, &out);
    try std.testing.expectEqual(@as(usize, 1), n);
    try std.testing.expectEqualSlices(u8, &.{ 0xB0, 64, 127 }, out[0].bytes[0..out[0].len]);
}

pub fn midiMsgLen(status: u8) usize {
    return switch (status & 0xF0) {
        0x80, 0x90, 0xA0, 0xB0, 0xE0 => 3, // Note Off/On, Poly AT, CC, Pitch Bend
        0xC0, 0xD0 => 2, // Program Change, Channel AT
        else => 0,
    };
}

// ── Card lookup by id ─────────────────────────────────────────────────

/// Kernel table of ALSA cards: one "<index> [<id>]: <driver> - <name>" line per card.
const proc_cards_path = "/proc/asound/cards";

/// Find the index of the card with the given id in the text of
/// `/proc/asound/cards`. Card indices follow driver probe order and change
/// across reboots; the id (e.g. "UR22") is stable.
pub fn findCardIndexById(cards: []const u8, id: []const u8) ?u8 {
    if (id.len == 0) return null;
    var lines = std.mem.splitScalar(u8, cards, '\n');
    while (lines.next()) |line| {
        const open = std.mem.indexOfScalar(u8, line, '[') orelse continue;
        const close = std.mem.indexOfScalarPos(u8, line, open, ']') orelse continue;
        const card_id = std.mem.trim(u8, line[open + 1 .. close], " ");
        if (!std.mem.eql(u8, card_id, id)) continue;
        const index_text = std.mem.trim(u8, line[0..open], " ");
        return std.fmt.parseInt(u8, index_text, 10) catch continue;
    }
    return null;
}

/// Resolve the id of an ALSA card (e.g. "UR22") to its current index.
/// Startup-only: reads `/proc/asound/cards` into a stack buffer, no heap.
pub fn resolveCardId(id: []const u8) ?u8 {
    var buf: [4096]u8 = undefined;
    const file = std.fs.openFileAbsolute(proc_cards_path, .{}) catch return null;
    defer file.close();
    const len = file.readAll(&buf) catch return null;
    return findCardIndexById(buf[0..len], id);
}

// ── Tests ─────────────────────────────────────────────────────────────

test "snd_pcm_channel_area_t layout matches C ABI" {
    // C: void* addr (8) + unsigned int first (4) + unsigned int step (4) = 16
    try std.testing.expectEqual(@as(usize, 16), @sizeOf(snd_pcm_channel_area_t));
    try std.testing.expectEqual(@as(usize, 0), @offsetOf(snd_pcm_channel_area_t, "addr"));
    try std.testing.expectEqual(@as(usize, 8), @offsetOf(snd_pcm_channel_area_t, "first"));
    try std.testing.expectEqual(@as(usize, 12), @offsetOf(snd_pcm_channel_area_t, "step"));
}

test "snd_pcm_uframes_t is c_ulong" {
    try std.testing.expectEqual(@sizeOf(c_ulong), @sizeOf(snd_pcm_uframes_t));
}

test "ALSA format constants match libasound" {
    try std.testing.expectEqual(@as(c_int, 14), SND_PCM_FORMAT_FLOAT_LE);
    try std.testing.expectEqual(@as(c_int, 10), SND_PCM_FORMAT_S32_LE);
    try std.testing.expectEqual(@as(c_int, 0), SND_PCM_ACCESS_MMAP_INTERLEAVED);
    try std.testing.expectEqual(@as(c_int, 0), SND_PCM_STREAM_PLAYBACK);
}

test "f32ToS32 boundary values" {
    try std.testing.expectEqual(std.math.maxInt(i32), f32ToS32(1.0));
    try std.testing.expectEqual(std.math.minInt(i32), f32ToS32(-1.0));
    try std.testing.expectEqual(@as(i32, 0), f32ToS32(0.0));
    // Clipping beyond [-1, +1]
    try std.testing.expectEqual(std.math.maxInt(i32), f32ToS32(2.0));
    try std.testing.expectEqual(std.math.minInt(i32), f32ToS32(-2.0));
}

test "f32ToS32 mid-range accuracy" {
    const half = f32ToS32(0.5);
    // 0.5 * 2^31 = 1073741824
    try std.testing.expectEqual(@as(i32, 1073741824), half);
    const neg_half = f32ToS32(-0.5);
    try std.testing.expectEqual(@as(i32, -1073741824), neg_half);
}

test "s32ToF32 inverse" {
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), s32ToF32(0), 0.0001);
    try std.testing.expectApproxEqAbs(@as(f32, -1.0), s32ToF32(std.math.minInt(i32)), 0.0001);
    try std.testing.expect(s32ToF32(std.math.maxInt(i32)) > 0.999);
}

test "f32 → S32 → f32 roundtrip" {
    const values = [_]f32{ 0.0, 0.5, -0.5, 0.25, -0.75, 0.001, -0.001 };
    for (values) |v| {
        const roundtrip = s32ToF32(f32ToS32(v));
        try std.testing.expectApproxEqAbs(v, roundtrip, 0.001);
    }
}

test "midiMsgLen for standard messages" {
    try std.testing.expectEqual(@as(usize, 3), midiMsgLen(0x90)); // Note On
    try std.testing.expectEqual(@as(usize, 3), midiMsgLen(0x80)); // Note Off
    try std.testing.expectEqual(@as(usize, 3), midiMsgLen(0xB0)); // CC
    try std.testing.expectEqual(@as(usize, 2), midiMsgLen(0xC0)); // Program Change
    try std.testing.expectEqual(@as(usize, 2), midiMsgLen(0xD0)); // Channel AT
    try std.testing.expectEqual(@as(usize, 3), midiMsgLen(0xE0)); // Pitch Bend
}

test "midiMsgLen channel independence" {
    try std.testing.expectEqual(@as(usize, 3), midiMsgLen(0x9F)); // Note On ch15
    try std.testing.expectEqual(@as(usize, 2), midiMsgLen(0xC7)); // Program Change ch7
}

test "ProcessFn type matches backend ProcessFn" {
    try std.testing.expect(ProcessFn == jack_mod.ProcessFn);
}

/// Convert S24_3LE bytes back to f32 for roundtrip testing.
fn s24BytesToF32(b0: u8, b1: u8, b2: u8) f32 {
    // Reconstruct 24-bit value from LE bytes
    const raw: u32 = @as(u32, b0) | (@as(u32, b1) << 8) | (@as(u32, b2) << 16);
    // Sign-extend from 24-bit to 32-bit
    const signed: i32 = if (raw & 0x800000 != 0)
        @as(i32, @bitCast(raw | 0xFF000000)) // negative: set upper bits
    else
        @intCast(raw);
    return @as(f32, @floatFromInt(signed)) / 8388608.0;
}

test "f32 → S24_3LE → f32 roundtrip accuracy" {
    // Test with a 440Hz sine wave — the same signal we use in --test-sine
    const SAMPLES = 256;
    var input: [SAMPLES]f32 = undefined;
    var output: [SAMPLES]f32 = undefined;

    // Generate sine wave
    for (0..SAMPLES) |i| {
        const phase: f32 = @as(f32, @floatFromInt(i)) / 48000.0 * 440.0;
        input[i] = @sin(phase * 2.0 * std.math.pi) * 0.5; // -0.5..+0.5
    }

    // Convert through full S24_3LE pipeline
    var write_buf: [SAMPLES * 6]u8 = undefined;
    for (0..SAMPLES) |i| {
        const raw: u24 = f32ToS24(input[i]);
        const w: u32 = raw;
        const off = i * 6;
        // Stereo: same value in both channels for this test
        write_buf[off + 0] = @truncate(w);
        write_buf[off + 1] = @truncate(w >> 8);
        write_buf[off + 2] = @truncate(w >> 16);
        write_buf[off + 3] = @truncate(w);
        write_buf[off + 4] = @truncate(w >> 8);
        write_buf[off + 5] = @truncate(w >> 16);
    }

    // Convert back from S24_3LE bytes to f32
    for (0..SAMPLES) |i| {
        const off = i * 6;
        output[i] = s24BytesToF32(write_buf[off + 0], write_buf[off + 1], write_buf[off + 2]);
    }

    // Compute error statistics
    var max_err: f32 = 0;
    var sum_sq_err: f64 = 0;
    var sum_sq_sig: f64 = 0;
    for (0..SAMPLES) |i| {
        const err = @abs(input[i] - output[i]);
        if (err > max_err) max_err = err;
        sum_sq_err += @as(f64, err) * @as(f64, err);
        sum_sq_sig += @as(f64, input[i]) * @as(f64, input[i]);
    }
    const rms_err = @sqrt(sum_sq_err / SAMPLES);
    const rms_sig = @sqrt(sum_sq_sig / SAMPLES);
    const snr_db: f64 = if (rms_err > 0) 20.0 * @log10(rms_sig / rms_err) else 200.0;

    std.debug.print("\n  [ALSA] S24_3LE roundtrip accuracy ({d} samples, 440Hz sine):\n", .{SAMPLES});
    std.debug.print("    max error:  {d:.9}\n", .{max_err});
    std.debug.print("    RMS error:  {e}\n", .{rms_err});
    std.debug.print("    SNR:        {d:.1} dB\n", .{snr_db});
    std.debug.print("    24-bit theoretical SNR: 144 dB\n\n", .{});

    // 24-bit quantization noise should give ~144 dB SNR
    // Allow some margin for floating-point rounding: > 130 dB
    try std.testing.expect(snr_db > 130.0);
    // Max error should be < 1 LSB (1/2^23 = ~0.000000119)
    try std.testing.expect(max_err < 0.0002); // generous bound
}

test "f32ToS24 boundary values" {
    // Zero
    try std.testing.expectEqual(@as(u24, 0), f32ToS24(0.0));
    // Positive max
    const pos = f32ToS24(1.0);
    try std.testing.expectEqual(@as(u24, @bitCast(@as(i24, std.math.maxInt(i24)))), pos);
    // Negative max (clamp)
    const neg = f32ToS24(-1.0);
    try std.testing.expectEqual(@as(u24, @bitCast(@as(i24, std.math.minInt(i24)))), neg);
    // Beyond range
    const over = f32ToS24(2.0);
    try std.testing.expectEqual(@as(u24, @bitCast(@as(i24, std.math.maxInt(i24)))), over);
}

test "S24_3LE interleave produces correct byte pattern" {
    // Known values: 0.5 and -0.5
    const half_raw: u24 = f32ToS24(0.5);
    const neg_half_raw: u24 = f32ToS24(-0.5);

    // 0.5 * 2^23 = 4194304 = 0x400000
    try std.testing.expectEqual(@as(u32, 0x400000), @as(u32, half_raw));

    // -0.5 * 2^23 = -4194304. As u24: 2^24 - 4194304 = 12582912 = 0xC00000
    try std.testing.expectEqual(@as(u32, 0xC00000), @as(u32, neg_half_raw));

    // Verify byte packing (LE)
    const wl: u32 = half_raw;
    try std.testing.expectEqual(@as(u8, 0x00), @as(u8, @truncate(wl)));
    try std.testing.expectEqual(@as(u8, 0x00), @as(u8, @truncate(wl >> 8)));
    try std.testing.expectEqual(@as(u8, 0x40), @as(u8, @truncate(wl >> 16)));
}

test "bench: f32ToS32 throughput (128 samples)" {
    const RUNS = 5;
    const SAMPLES = 128;

    var input: [SAMPLES]f32 = undefined;
    for (0..SAMPLES) |i| {
        input[i] = @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(SAMPLES)) * 2.0 - 1.0;
    }

    var times: [RUNS]u64 = undefined;
    for (&times) |*t| {
        var output: [SAMPLES]i32 = undefined;
        const start_time = std.time.nanoTimestamp();
        for (0..SAMPLES) |i| {
            output[i] = f32ToS32(input[i]);
        }
        const end_time = std.time.nanoTimestamp();
        std.mem.doNotOptimizeAway(&output);
        t.* = @intCast(end_time - start_time);
    }

    std.mem.sort(u64, &times, {}, std.sort.asc(u64));
    const median = times[RUNS / 2];

    std.debug.print(
        "\n  [ALSA] f32→S32 conversion — {d} samples, {d} Runs\n" ++
            "    median: {d}ns total | {d}ns/sample\n" ++
            "    Schwelle: < 1000ns total (ReleaseFast)\n\n",
        .{ SAMPLES, RUNS, median, median / SAMPLES },
    );

    if (@import("builtin").mode == .ReleaseFast) {
        if (median > 1000) {
            std.debug.print("  FAIL: {d}ns > 1000ns\n", .{median});
            return error.BenchmarkFailed;
        }
    }
}

test "findCardIndexById resolves card ids independent of probe order" {
    const usb_last =
        \\ 0 [PCH            ]: HDA-Intel - HDA Intel PCH
        \\                      HDA Intel PCH at 0xfbf20000 irq 62
        \\ 1 [HDMI           ]: HDA-Intel - HDA ATI HDMI
        \\                      HDA ATI HDMI at 0xfbe60000 irq 61
        \\ 2 [UR22           ]: USB-Audio - Steinberg UR22
        \\                      Yamaha Corporation Steinberg UR22 at usb-vhci_hcd.0-1, high speed
        \\
    ;
    try std.testing.expectEqual(@as(?u8, 2), findCardIndexById(usb_last, "UR22"));
    try std.testing.expectEqual(@as(?u8, 0), findCardIndexById(usb_last, "PCH"));
    try std.testing.expectEqual(@as(?u8, 1), findCardIndexById(usb_last, "HDMI"));

    const usb_first =
        \\ 0 [UR22           ]: USB-Audio - Steinberg UR22
        \\                      Yamaha Corporation Steinberg UR22 at usb-vhci_hcd.0-1, high speed
        \\11 [PCH            ]: HDA-Intel - HDA Intel PCH
        \\                      HDA Intel PCH at 0xfbf20000 irq 62
        \\
    ;
    try std.testing.expectEqual(@as(?u8, 0), findCardIndexById(usb_first, "UR22"));
    try std.testing.expectEqual(@as(?u8, 11), findCardIndexById(usb_first, "PCH"));
}

test "findCardIndexById rejects unknown, partial and empty ids" {
    const cards =
        \\ 0 [PCH            ]: HDA-Intel - HDA Intel PCH
        \\                      HDA Intel PCH [rev 05] at 0xfbf20000 irq 62
        \\ 2 [UR22           ]: USB-Audio - Steinberg UR22
        \\
    ;
    try std.testing.expectEqual(@as(?u8, null), findCardIndexById(cards, "UR44"));
    try std.testing.expectEqual(@as(?u8, null), findCardIndexById(cards, "UR2"));
    try std.testing.expectEqual(@as(?u8, null), findCardIndexById(cards, "ur22"));
    try std.testing.expectEqual(@as(?u8, null), findCardIndexById(cards, "rev 05"));
    try std.testing.expectEqual(@as(?u8, null), findCardIndexById(cards, ""));
    try std.testing.expectEqual(@as(?u8, null), findCardIndexById("", "UR22"));
}

test {
    _ = capture;
}

test "device buffer holds two periods, three at 32 frames" {
    // The queue in front of the converter is the output latency: at 48 kHz
    // 64 frames per period give at most 2.7 ms, 256 frames 10.7 ms.
    try std.testing.expectEqual(@as(u32, 96), bufferFramesFor(32)); // three periods at the smallest size
    try std.testing.expectEqual(@as(u32, 128), bufferFramesFor(64));
    try std.testing.expectEqual(@as(u32, 512), bufferFramesFor(256));
    try std.testing.expect(bufferFramesFor(1024) <= MAX_PERIOD * 8 / 4);

    // Run-time override, and back to the default.
    try std.testing.expect(AlsaClient.requestBufferPeriods(4));
    try std.testing.expectEqual(@as(u32, 256), bufferFramesFor(64));
    try std.testing.expect(!AlsaClient.requestBufferPeriods(1));
    try std.testing.expect(!AlsaClient.requestBufferPeriods(9));
    try std.testing.expectEqual(@as(u32, 256), bufferFramesFor(64));
    try std.testing.expect(AlsaClient.requestBufferPeriods(0));
    try std.testing.expectEqual(@as(u32, 128), bufferFramesFor(64));
}

test "device opens with 128 frames unless another supported period is asked for" {
    try std.testing.expectEqual(@as(u32, 128), AlsaClient.preferredPeriod());
    try std.testing.expect(AlsaClient.setPreferredPeriod(64));
    try std.testing.expectEqual(@as(u32, 64), AlsaClient.preferredPeriod());
    // Not a size the engine switches between: refused, the last one stays.
    try std.testing.expect(!AlsaClient.setPreferredPeriod(100));
    try std.testing.expect(!AlsaClient.setPreferredPeriod(0));
    try std.testing.expectEqual(@as(u32, 64), AlsaClient.preferredPeriod());
    try std.testing.expect(AlsaClient.setPreferredPeriod(AlsaClient.DEFAULT_PERIOD_FRAMES));
}

test "device: its period stays what it is however many xruns come, and nothing asks for another [serial]" {
    // It was grown after 999 xruns, for good, by an adaptation meant to be
    // off, and with it the latency of everything measured after.
    const client = try std.testing.allocator.create(AlsaClient);
    defer std.testing.allocator.destroy(client);
    // ALSA's own device without hardware takes every period: one that asked
    // for another would get it.
    var pcm: ?*snd_pcm_t = null;
    try std.testing.expectEqual(@as(c_int, 0), snd_pcm_open(&pcm, "null", SND_PCM_STREAM_PLAYBACK, 0));
    defer _ = snd_pcm_close(pcm.?);
    const active_before = AlsaClient.active_period_size.load(.acquire);
    defer AlsaClient.active_period_size.store(active_before, .release);
    const requested_before = AlsaClient.requested_period_size.load(.acquire);
    defer AlsaClient.requested_period_size.store(requested_before, .release);
    client.pcm = pcm.?;
    client.format = .float_le;
    client.sample_rate = 48_000;
    client.xrun_count = 0;
    AlsaClient.requested_period_size.store(0, .release);
    try std.testing.expect(client.reconfigurePcm(256));
    try std.testing.expectEqual(@as(u32, 256), client.period_size);
    try std.testing.expect(client.reconfigurePcm(128));
    try std.testing.expectEqual(@as(u32, 128), client.period_size);
    const before = AlsaClient.device_xruns.load(.monotonic);
    for (0..3000) |_| client.handleXrun();
    try std.testing.expectEqual(@as(u32, 128), client.period_size);
    try std.testing.expectEqual(@as(u32, 256), client.buffer_size);
    try std.testing.expectEqual(@as(u32, 0), AlsaClient.requested_period_size.load(.acquire));
    // Every one is counted, for the thread and for engine_info.
    try std.testing.expectEqual(@as(u32, 3000), client.xrun_count);
    try std.testing.expectEqual(@as(u32, 3000), @as(u32, @intCast(AlsaClient.device_xruns.load(.monotonic) - before)));
}

test "recordFrames converts milliseconds exactly" {
    try std.testing.expectEqual(@as(u32, 86_400), AlsaClient.recordFrames(1800, 48_000));
    try std.testing.expectEqual(@as(u32, 48_000), AlsaClient.recordFrames(1000, 48_000));
    try std.testing.expectEqual(@as(u32, 4_800), AlsaClient.recordFrames(AlsaClient.RECORD_MIN_MS, 48_000));
    try std.testing.expectEqual(@as(u32, 1_440_000), AlsaClient.recordFrames(AlsaClient.RECORD_MAX_MS, 48_000));
    try std.testing.expectEqual(@as(u32, 79_380), AlsaClient.recordFrames(1800, 44_100));
}

/// Opens a virtual port of the ALSA sequencer (a client of its own) as a
/// raw MIDI device and says which client it is.
fn open_virtual_midi(input: bool) !struct { port: *snd_rawmidi_t, client: u32 } {
    const clients = struct {
        /// The sequencer's clients of user programs, by number.
        fn list() !std.StaticBitSet(256) {
            var buf: [16384]u8 = undefined;
            const file = try std.fs.openFileAbsolute("/proc/asound/seq/clients", .{});
            defer file.close();
            const text = buf[0..try file.readAll(&buf)];
            var set = std.StaticBitSet(256).initEmpty();
            var lines = std.mem.splitScalar(u8, text, '\n');
            while (lines.next()) |line| {
                if (!std.mem.startsWith(u8, line, "Client ")) continue;
                const number = std.mem.trim(u8, line[7..@min(line.len, 11)], " :");
                set.set(std.fmt.parseInt(u8, number, 10) catch continue);
            }
            return set;
        }
    };
    const before = try clients.list();
    var port: ?*snd_rawmidi_t = null;
    const rc = if (input) snd_rawmidi_open(&port, null, "virtual", 0) else snd_rawmidi_open(null, &port, "virtual", 0);
    if (rc < 0) return error.SkipZigTest;
    const after = try clients.list();
    var fresh = after.differenceWith(before).iterator(.{});
    return .{ .port = port.?, .client = @intCast(fresh.next() orelse return error.NoClient) };
}

/// Waits until the sequencer has handed on everything that was played to
/// `client`: it keeps 200 cells for each and drops what comes on top, which
/// a wire of 31250 baud never reaches and a test that plays at once does.
fn await_virtual_midi_read(client: u32) !void {
    var name: [16]u8 = undefined;
    const head = try std.fmt.bufPrint(&name, "Client {d: >3} :", .{client});
    var waited: usize = 0;
    while (waited < 5000) : (waited += 1) {
        var buf: [16384]u8 = undefined;
        const file = try std.fs.openFileAbsolute("/proc/asound/seq/clients", .{});
        defer file.close();
        const text = buf[0..try file.readAll(&buf)];
        const from = std.mem.indexOf(u8, text, head) orelse return error.NoClient;
        const until = std.mem.indexOfPos(u8, text, from + 1, "\nClient ") orelse text.len;
        const at = std.mem.indexOfPos(u8, text[0..until], from, "Input pool") orelse return error.NoPool;
        const used = std.mem.indexOfPos(u8, text[0..until], at, "Cells in use") orelse return error.NoPool;
        const line = text[used .. std.mem.indexOfScalarPos(u8, text, used, '\n') orelse text.len];
        if (std.mem.eql(u8, std.mem.trim(u8, line["Cells in use".len..], " :"), "0")) return;
        std.Thread.sleep(std.time.ns_per_ms);
    }
    return error.NotRead;
}

// With WORLDSYNTH_VIRTUAL_MIDI=1, as the test below.
test "raw MIDI: with nothing played the reader sleeps until the device wakes it, at most to look ten times a second whether it should end" {
    if (std.posix.getenv("WORLDSYNTH_VIRTUAL_MIDI") == null) return error.SkipZigTest;
    const reader = struct {
        var tid = std.atomic.Value(i32).init(0);
        fn run(rm: *snd_rawmidi_t, running: *const std.atomic.Value(bool)) void {
            tid.store(@intCast(std.Thread.getCurrentId()), .release);
            readRawMidi(rm, nothing, running, "test");
        }
        fn nothing(_: jack_mod.MidiEvent) bool {
            return true;
        }
        /// How often the thread has gone to sleep by itself.
        fn sleeps() !u64 {
            var name: [64]u8 = undefined;
            const file = try std.fs.openFileAbsolute(try std.fmt.bufPrint(&name, "/proc/self/task/{d}/status", .{tid.load(.acquire)}), .{});
            defer file.close();
            var buf: [8192]u8 = undefined;
            const text = buf[0..try file.readAll(&buf)];
            const field = "\nvoluntary_ctxt_switches:";
            const from = (std.mem.indexOf(u8, text, field) orelse return error.NoField) + field.len;
            const until = std.mem.indexOfScalarPos(u8, text, from, '\n') orelse text.len;
            return std.fmt.parseInt(u64, std.mem.trim(u8, text[from..until], " \t"), 10);
        }
    };
    const in = try open_virtual_midi(true);
    defer _ = snd_rawmidi_close(in.port);
    prepare_midi_input(in.port);
    var running = std.atomic.Value(bool).init(true);
    const thread = try std.Thread.spawn(.{}, reader.run, .{ in.port, &running });
    defer {
        running.store(false, .release);
        thread.join();
    }
    std.Thread.sleep(200 * std.time.ns_per_ms); // it has begun
    const before = try reader.sleeps();
    std.Thread.sleep(std.time.ns_per_s);
    const woken = try reader.sleeps() - before;
    std.debug.print("\n  nothing played for a second: the reader slept {d} times\n", .{woken});
    // Ten waits of 100 ms, and one that began before the second did.
    try std.testing.expect(woken >= 1 and woken <= 11);
}

// With WORLDSYNTH_VIRTUAL_MIDI=1 on a machine with the ALSA sequencer and
// `aconnect`: the engine's own reader (`readRawMidi`, its thread, its packets
// of 256 bytes) behind a port another program plays into.
test "raw MIDI: over a virtual port the reader hears every note and none out of the exclusive messages between them" {
    if (std.posix.getenv("WORLDSYNTH_VIRTUAL_MIDI") == null) return error.SkipZigTest;
    const heard = struct {
        var events: [8192]jack_mod.MidiEvent = undefined;
        var count = std.atomic.Value(usize).init(0);
        fn take(event: jack_mod.MidiEvent) bool {
            const n = count.load(.monotonic);
            if (n < events.len) events[n] = event;
            count.store(n + 1, .release);
            return true;
        }
    };
    const in = try open_virtual_midi(true);
    defer _ = snd_rawmidi_close(in.port);
    const out = try open_virtual_midi(false);
    defer _ = snd_rawmidi_close(out.port);
    prepare_midi_input(in.port);
    var names: [2][16]u8 = undefined;
    const connect = try std.process.Child.run(.{ .allocator = std.testing.allocator, .argv = &.{
        "aconnect",
        try std.fmt.bufPrint(&names[0], "{d}:0", .{out.client}),
        try std.fmt.bufPrint(&names[1], "{d}:0", .{in.client}),
    } });
    defer std.testing.allocator.free(connect.stdout);
    defer std.testing.allocator.free(connect.stderr);
    try std.testing.expect(connect.term == .Exited and connect.term.Exited == 0);

    var running = std.atomic.Value(bool).init(true);
    const thread = try std.Thread.spawn(.{}, readRawMidi, .{ in.port, @as(MidiEventFn, heard.take), &running, "test" });
    defer {
        running.store(false, .release);
        thread.join();
    }

    const lengths = [_]usize{ 1, 2, 3, 7, 8, 63, 64, 255, 256, 257, 1023, 1024, 4096 };
    const rounds = 4; // whole, with a clock after every eighth byte, without its end, whole
    var buf: [8192]u8 = undefined;
    var sent: usize = 0;
    for (0..rounds) |round| for (lengths) |len| {
        const key: u8 = @intCast(36 + sent / 2 % 60);
        var n: usize = 0;
        const add = struct {
            fn bytes(to: []u8, at: *usize, what: []const u8) void {
                @memcpy(to[at.*..][0..what.len], what);
                at.* += what.len;
            }
        }.bytes;
        add(&buf, &n, &.{ 0x90, key, 100, 0xF0 });
        for (0..len) |i| {
            add(&buf, &n, &.{if (i % 2 == 0) 0x3C else 0x64});
            if (round == 1 and i % 8 == 7) add(&buf, &n, &.{0xF8});
        }
        if (round != 2) add(&buf, &n, &.{0xF7});
        add(&buf, &n, &.{ 0x80, key, 0 });
        var at: usize = 0;
        while (at < n) {
            const wrote = snd_rawmidi_write(out.port, buf[at..].ptr, @min(n - at, 100));
            try std.testing.expect(wrote > 0);
            at += @intCast(wrote);
            _ = snd_rawmidi_drain(out.port);
            try await_virtual_midi_read(in.client);
        }
        sent += 2;
        var waited: usize = 0;
        while (heard.count.load(.acquire) < sent and waited < 2000) : (waited += 1) std.Thread.sleep(std.time.ns_per_ms);
    };
    // Whatever else the exclusive messages had left would come now.
    std.Thread.sleep(200 * std.time.ns_per_ms);
    const got = heard.count.load(.acquire);
    std.debug.print("\n  virtual port {d}:0 to {d}:0: {d} messages sent around {d} exclusive ones, {d} heard\n", .{ out.client, in.client, sent, rounds * lengths.len, got });
    for (heard.events[0..@min(got, heard.events.len)], 0..) |event, i| {
        const status: jack_mod.MidiStatus = if (i % 2 == 0) .note_on else .note_off;
        if (event.status == status and event.data1 == 36 + i / 2 % 60) continue;
        std.debug.print("  message {d}, of round {d} around {d} bytes, is {any} {d} {d}\n", .{ i, i / 2 / lengths.len, lengths[i / 2 % lengths.len], event.status, event.data1, event.data2 });
        break;
    }
    try std.testing.expectEqual(sent, got);
    for (heard.events[0..got], 0..) |event, i| {
        try std.testing.expectEqual(if (i % 2 == 0) jack_mod.MidiStatus.note_on else jack_mod.MidiStatus.note_off, event.status);
        try std.testing.expectEqual(@as(u7, @intCast(36 + i / 2 % 60)), event.data1);
    }
}
