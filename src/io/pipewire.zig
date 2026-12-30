const std = @import("std");
const build_options = @import("build_options");
// MIDI comes from a rawmidi device beside the stream (#537); without ALSA
// in the build there is none.
const alsa = if (build_options.enable_alsa) @import("alsa.zig") else struct {};
const rt_stats = @import("rt_stats.zig");
const audio_period = @import("audio_period.zig");
const Cycles = @import("graph_cycles.zig").Cycles;

// ── PipeWire Native Audio Client (WP-011) ───────────────────────────
// Hand-written PipeWire C-Bindings fuer Audio-Output (Stereo).
// Kein @cImport — Zig extern Deklarationen direkt auf die PipeWire C-API.
// process_callback ist RT-safe: KEIN malloc/mutex/print erlaubt.

// ── SPA Types ────────────────────────────────────────────────────────

pub const spa_list = extern struct {
    next: *spa_list,
    prev: *spa_list,
};

pub const spa_callbacks = extern struct {
    funcs: ?*const anyopaque,
    data: ?*anyopaque,
};

pub const spa_hook = extern struct {
    link: spa_list,
    cb: spa_callbacks,
    removed: ?*const fn (*spa_hook) callconv(.c) void,
    priv: ?*anyopaque,
};

pub const spa_dict_item = extern struct {
    key: [*:0]const u8,
    value: [*:0]const u8,
};

pub const spa_dict = extern struct {
    flags: u32,
    n_items: u32,
    items: ?[*]const spa_dict_item,
};

pub const spa_pod = extern struct {
    size: u32,
    type: u32,
};

pub const spa_chunk = extern struct {
    offset: u32,
    size: u32,
    stride: i32,
    flags: i32,
};

pub const spa_data = extern struct {
    type: u32,
    flags: u32,
    fd: i64,
    mapoffset: u32,
    maxsize: u32,
    data: ?*anyopaque,
    chunk: ?*spa_chunk,
};

pub const spa_meta = extern struct {
    type: u32,
    size: u32,
    data: ?*anyopaque,
};

pub const spa_buffer = extern struct {
    n_metas: u32,
    n_datas: u32,
    metas: ?[*]spa_meta,
    datas: ?[*]spa_data,
};

// ── SPA Constants ────────────────────────────────────────────────────

const SPA_TYPE_Id: u32 = 3;
const SPA_TYPE_Int: u32 = 4;
const SPA_TYPE_Object: u32 = 15;

const SPA_PARAM_EnumFormat: u32 = 3;
const SPA_TYPE_OBJECT_Format: u32 = 0x40003;

const SPA_FORMAT_mediaType: u32 = 1;
const SPA_FORMAT_mediaSubtype: u32 = 2;
const SPA_FORMAT_AUDIO_format: u32 = 0x10001;
const SPA_FORMAT_AUDIO_rate: u32 = 0x10003;
const SPA_FORMAT_AUDIO_channels: u32 = 0x10004;

const SPA_MEDIA_TYPE_audio: u32 = 1;
const SPA_MEDIA_SUBTYPE_raw: u32 = 1;
pub const SPA_AUDIO_FORMAT_F32_LE: u32 = 283;
pub const SPA_AUDIO_FORMAT_F32P: u32 = 518;

const SPA_FORMAT_AUDIO_position: u32 = 0x10005;

const SPA_AUDIO_CHANNEL_FL: u32 = 3;
const SPA_AUDIO_CHANNEL_FR: u32 = 4;

const SPA_TYPE_Array: u32 = 13;

// ── PipeWire Opaque Types ────────────────────────────────────────────

pub const pw_main_loop = opaque {};

/// A PipeWire interface: a table of functions and the object they are called with.
pub const spa_interface = extern struct {
    type: ?[*:0]const u8,
    version: u32,
    cb: spa_callbacks,
};

/// The loop's own structure: PipeWire 0.3 and 1.x keep these four first, and
/// calls what is in them by inline functions of its headers.
pub const pw_loop = extern struct {
    system: ?*anyopaque,
    loop: ?*anyopaque,
    control: ?*anyopaque,
    utils: ?*spa_interface,
};

pub const spa_source = opaque {};

/// The functions of `pw_loop.utils` (spa_loop_utils_methods); those not used
/// here only hold their places.
pub const spa_loop_utils_methods = extern struct {
    version: u32,
    add_io: ?*const anyopaque,
    update_io: ?*const anyopaque,
    add_idle: ?*const anyopaque,
    enable_idle: ?*const anyopaque,
    add_event: ?*const fn (?*anyopaque, *const fn (?*anyopaque, u64) callconv(.c) void, ?*anyopaque) callconv(.c) ?*spa_source,
    signal_event: ?*const fn (?*anyopaque, *spa_source) callconv(.c) c_int,
};

/// A call into a loop from any thread: `signal` wakes the loop, which calls
/// the function on its own thread.
const LoopEvent = struct {
    utils: *const spa_interface,
    methods: *const spa_loop_utils_methods,
    source: *spa_source,

    fn add(loop: *const pw_loop, func: *const fn (?*anyopaque, u64) callconv(.c) void, data: ?*anyopaque) ?LoopEvent {
        const utils = loop.utils orelse return null;
        const methods: *const spa_loop_utils_methods = @ptrCast(@alignCast(utils.cb.funcs orelse return null));
        const add_event = methods.add_event orelse return null;
        const source = add_event(utils.cb.data, func, data) orelse return null;
        return .{ .utils = utils, .methods = methods, .source = source };
    }

    fn signal(self: *const LoopEvent) bool {
        const signal_event = self.methods.signal_event orelse return false;
        return signal_event(self.utils.cb.data, self.source) >= 0;
    }
};
pub const pw_stream = opaque {};
pub const pw_properties = opaque {};

// ── PipeWire Types ───────────────────────────────────────────────────

pub const pw_buffer = extern struct {
    buffer: *spa_buffer,
    user_data: ?*anyopaque,
    size: u64,
    requested: u64,
    time: u64,
};

/// Where the graph stands (pw_stream_get_time_n, which may be asked by the
/// audio thread). A server older than the last fields fills those it knows:
/// it is told the size.
pub const pw_time = extern struct {
    now: i64 = 0,
    /// Seconds a tick, as a fraction.
    rate_num: u32 = 0,
    rate_denom: u32 = 0,
    ticks: u64 = 0,
    delay: i64 = 0,
    queued: u64 = 0,
    buffered: u64 = 0,
    queued_buffers: u32 = 0,
    avail_buffers: u32 = 0,
    size: u64 = 0,
};

pub const pw_stream_state = enum(i32) {
    ERROR = -1,
    UNCONNECTED = 0,
    CONNECTING = 1,
    PAUSED = 2,
    STREAMING = 3,
};

pub const pw_direction = enum(u32) {
    INPUT = 0,
    OUTPUT = 1,
};

pub const PW_ID_ANY: u32 = 0xffffffff;

pub const PW_STREAM_FLAG_AUTOCONNECT: u32 = 1 << 0;
pub const PW_STREAM_FLAG_MAP_BUFFERS: u32 = 1 << 2;
pub const PW_STREAM_FLAG_RT_PROCESS: u32 = 1 << 4;

pub const PW_VERSION_STREAM_EVENTS: u32 = 2;

// pw_stream_events: callback vtable for stream events.
// Only `version` and `process` are required; all others are optional.
pub const pw_stream_events = extern struct {
    version: u32,
    _pad: u32 = 0,
    destroy: ?*const fn (?*anyopaque) callconv(.c) void = null,
    state_changed: ?*const fn (?*anyopaque, pw_stream_state, pw_stream_state, ?[*:0]const u8) callconv(.c) void = null,
    control_info: ?*const fn (?*anyopaque, u32, ?*anyopaque) callconv(.c) void = null,
    io_changed: ?*const fn (?*anyopaque, u32, ?*anyopaque, u32) callconv(.c) void = null,
    param_changed: ?*const fn (?*anyopaque, u32, ?*const spa_pod) callconv(.c) void = null,
    add_buffer: ?*const fn (?*anyopaque, ?*pw_buffer) callconv(.c) void = null,
    remove_buffer: ?*const fn (?*anyopaque, ?*pw_buffer) callconv(.c) void = null,
    process: ?*const fn (?*anyopaque) callconv(.c) void = null,
    drained: ?*const fn (?*anyopaque) callconv(.c) void = null,
    command: ?*const fn (?*anyopaque, ?*const spa_pod) callconv(.c) void = null,
    trigger_done: ?*const fn (?*anyopaque) callconv(.c) void = null,
};

// ── PipeWire Key Constants ───────────────────────────────────────────

pub const PW_KEY_MEDIA_TYPE = "media.type";
pub const PW_KEY_MEDIA_CATEGORY = "media.category";
pub const PW_KEY_MEDIA_ROLE = "media.role";
pub const PW_KEY_NODE_NAME = "node.name";
pub const PW_KEY_APP_NAME = "application.name";
pub const PW_KEY_NODE_LATENCY = "node.latency";

/// The quantum asked of the graph at the start, and its rate (#537): without
/// `node.latency` a graph with no other client took its default quantum
/// (1024, 21.3 ms at 48 kHz). PipeWire may still give another one; the
/// period the engine is called with is what the stream gives.
pub const REQUESTED_QUANTUM: u32 = 128;
pub const STREAM_RATE: u32 = 48000;

/// `node.latency` as PipeWire reads it: frames and their rate.
fn node_latency(buf: *[32]u8, frames: u32, rate: u32) [:0]const u8 {
    return std.fmt.bufPrintZ(buf, "{d}/{d}", .{ frames, rate }) catch unreachable; // two u32 take 21
}

// ── Extern Declarations (hand-written, NO @cImport) ─────────────────

// PipeWire init/deinit
extern "pipewire-0.3" fn pw_init(argc: ?*c_int, argv: ?*?[*]?[*:0]u8) void;
extern "pipewire-0.3" fn pw_deinit() void;

// Main loop
extern "pipewire-0.3" fn pw_main_loop_new(props: ?*const spa_dict) ?*pw_main_loop;
extern "pipewire-0.3" fn pw_main_loop_destroy(loop: *pw_main_loop) void;
extern "pipewire-0.3" fn pw_main_loop_get_loop(loop: *pw_main_loop) *pw_loop;
extern "pipewire-0.3" fn pw_main_loop_run(loop: *pw_main_loop) c_int;
extern "pipewire-0.3" fn pw_main_loop_quit(loop: *pw_main_loop) c_int;

// Stream (pw_stream_new_simple handles listener setup internally)
extern "pipewire-0.3" fn pw_stream_new_simple(
    loop: *pw_loop,
    name: [*:0]const u8,
    props: *pw_properties,
    events: *const pw_stream_events,
    data: ?*anyopaque,
) ?*pw_stream;

extern "pipewire-0.3" fn pw_stream_destroy(stream: *pw_stream) void;

extern "pipewire-0.3" fn pw_stream_connect(
    stream: *pw_stream,
    direction: pw_direction,
    target_id: u32,
    flags: u32,
    params: [*]const *const spa_pod,
    n_params: u32,
) c_int;

extern "pipewire-0.3" fn pw_stream_disconnect(stream: *pw_stream) c_int;
extern "pipewire-0.3" fn pw_stream_dequeue_buffer(stream: *pw_stream) ?*pw_buffer;
extern "pipewire-0.3" fn pw_stream_queue_buffer(stream: *pw_stream, buffer: *pw_buffer) c_int;
extern "pipewire-0.3" fn pw_stream_get_time_n(stream: *pw_stream, time: *pw_time, size: usize) c_int;
extern "pipewire-0.3" fn pw_stream_get_node_id(stream: *pw_stream) u32;
extern "pipewire-0.3" fn pw_stream_update_properties(stream: *pw_stream, dict: *const spa_dict) c_int;

// Properties
extern "pipewire-0.3" fn pw_properties_new(
    key: ?[*:0]const u8,
    ...,
) ?*pw_properties;
extern "pipewire-0.3" fn pw_properties_free(properties: *pw_properties) void;

// ── SPA Audio Format Pod Builder (comptime) ──────────────────────────
// Build a static SPA pod for F32_LE stereo audio at a given sample rate.
// This replaces the C spa_format_audio_raw_build() which is inline-only.

const AudioFormatPod = struct {
    // Object header
    pod: spa_pod,
    body_type: u32,
    body_id: u32,
    // Property 1: mediaType = audio
    p1_key: u32,
    p1_flags: u32,
    p1_pod: spa_pod,
    p1_value: u32,
    p1_pad: u32,
    // Property 2: mediaSubtype = raw
    p2_key: u32,
    p2_flags: u32,
    p2_pod: spa_pod,
    p2_value: u32,
    p2_pad: u32,
    // Property 3: audio.format = F32_LE
    p3_key: u32,
    p3_flags: u32,
    p3_pod: spa_pod,
    p3_value: u32,
    p3_pad: u32,
    // Property 4: audio.rate
    p4_key: u32,
    p4_flags: u32,
    p4_pod: spa_pod,
    p4_value: u32,
    p4_pad: u32,
    // Property 5: audio.channels = 2
    p5_key: u32,
    p5_flags: u32,
    p5_pod: spa_pod,
    p5_value: u32,
    p5_pad: u32,
    // Property 6: audio.position = [FL, FR]
    // SPA Array: pod header + child type descriptor + elements
    p6_key: u32,
    p6_flags: u32,
    p6_pod: spa_pod, // Array pod: size = child(8) + 2*4 = 16
    p6_child: spa_pod, // Element type: Id, size 4
    p6_fl: u32, // SPA_AUDIO_CHANNEL_FL
    p6_fr: u32, // SPA_AUDIO_CHANNEL_FR

    fn build(sample_rate: u32) AudioFormatPod {
        const body_size = @sizeOf(AudioFormatPod) - @sizeOf(spa_pod);
        return .{
            .pod = .{ .size = body_size, .type = SPA_TYPE_Object },
            .body_type = SPA_TYPE_OBJECT_Format,
            .body_id = SPA_PARAM_EnumFormat,
            // mediaType = audio (enum value 1, NOT 0)
            .p1_key = SPA_FORMAT_mediaType,
            .p1_flags = 0,
            .p1_pod = .{ .size = 4, .type = SPA_TYPE_Id },
            .p1_value = SPA_MEDIA_TYPE_audio,
            .p1_pad = 0,
            // mediaSubtype = raw
            .p2_key = SPA_FORMAT_mediaSubtype,
            .p2_flags = 0,
            .p2_pod = .{ .size = 4, .type = SPA_TYPE_Id },
            .p2_value = SPA_MEDIA_SUBTYPE_raw,
            .p2_pad = 0,
            // audio.format = F32P (planar float — one port per channel)
            .p3_key = SPA_FORMAT_AUDIO_format,
            .p3_flags = 0,
            .p3_pod = .{ .size = 4, .type = SPA_TYPE_Id },
            .p3_value = SPA_AUDIO_FORMAT_F32P,
            .p3_pad = 0,
            // audio.rate
            .p4_key = SPA_FORMAT_AUDIO_rate,
            .p4_flags = 0,
            .p4_pod = .{ .size = 4, .type = SPA_TYPE_Int },
            .p4_value = sample_rate,
            .p4_pad = 0,
            // audio.channels = 2
            .p5_key = SPA_FORMAT_AUDIO_channels,
            .p5_flags = 0,
            .p5_pod = .{ .size = 4, .type = SPA_TYPE_Int },
            .p5_value = 2,
            .p5_pad = 0,
            // audio.position = [FL, FR]
            .p6_key = SPA_FORMAT_AUDIO_position,
            .p6_flags = 0,
            .p6_pod = .{ .size = 16, .type = SPA_TYPE_Array },
            .p6_child = .{ .size = 4, .type = SPA_TYPE_Id },
            .p6_fl = SPA_AUDIO_CHANNEL_FL,
            .p6_fr = SPA_AUDIO_CHANNEL_FR,
        };
    }
};

// ── PipeWireClient ───────────────────────────────────────────────────

const jack = @import("jack.zig");

pub const ProcessFn = jack.ProcessFn;
pub const MidiEventFn = jack.MidiEventFn;

pub const PipeWireClient = struct {
    main_loop: *pw_main_loop,
    stream: ?*pw_stream = null,
    process_fn: ?ProcessFn,
    sample_rate: u32,

    // Stream events vtable — must live as long as the stream
    stream_events: pw_stream_events,
    // Format pod — must live until stream is connected
    format_pod: AudioFormatPod,
    /// Frames of the last call of the stream: the period the UI and the
    /// log show (they showed 256 whatever the graph ran at).
    period: audio_period.Period = .{ .frames = std.atomic.Value(u32).init(REQUESTED_QUANTUM) },
    /// Whether the graph went on without a call (the audio thread's own), and
    /// that the stream paused or began since the last one.
    cycles: Cycles = .{},
    interrupted: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    /// The quantum asked for while the stream runs, and the event that takes
    /// it to the loop's thread: a stream's properties are changed there only.
    asked_quantum: std.atomic.Value(u32) = std.atomic.Value(u32).init(REQUESTED_QUANTUM),
    quantum_event: LoopEvent = undefined,
    /// `quantum_event` is there (set last, by `start`).
    takes_quantum: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    midi: if (build_options.enable_alsa) alsa.RawMidiInput else void = if (build_options.enable_alsa) .{} else {},

    /// Check if PipeWire daemon is reachable by probing stream connect.
    /// Initializes and deinitializes PipeWire — call before init().
    pub fn probe() bool {
        pw_init(null, null);
        const loop = pw_main_loop_new(null) orelse {
            pw_deinit();
            return false;
        };
        const props = pw_properties_new(
            PW_KEY_NODE_NAME,
            "probe",
            @as(?[*:0]const u8, null),
        ) orelse {
            pw_main_loop_destroy(loop);
            pw_deinit();
            return false;
        };
        var events = pw_stream_events{ .version = PW_VERSION_STREAM_EVENTS };
        const stream = pw_stream_new_simple(
            pw_main_loop_get_loop(loop),
            "probe",
            props,
            &events,
            null,
        ) orelse {
            pw_main_loop_destroy(loop);
            pw_deinit();
            return false;
        };
        var pod = AudioFormatPod.build(44100);
        const params = [_]*const spa_pod{@ptrCast(&pod)};
        const ok = pw_stream_connect(
            stream,
            .OUTPUT,
            PW_ID_ANY,
            PW_STREAM_FLAG_AUTOCONNECT | PW_STREAM_FLAG_MAP_BUFFERS,
            &params,
            1,
        ) >= 0;
        _ = pw_stream_disconnect(stream);
        pw_stream_destroy(stream);
        pw_main_loop_destroy(loop);
        pw_deinit();
        return ok;
    }

    /// Initialize PipeWire and create main loop.
    /// Stream is created lazily in start() to ensure stable self pointer.
    /// Default sample rate 48000 matches the PipeWire daemon default — no resampling.
    pub fn init(process_fn: ?ProcessFn, midi_fn: ?MidiEventFn) !PipeWireClient {
        pw_init(null, null);

        const main_loop = pw_main_loop_new(null) orelse {
            pw_deinit();
            return error.PipeWireMainLoopFailed;
        };

        const rate: u32 = STREAM_RATE;
        return .{
            .midi = if (build_options.enable_alsa) alsa.RawMidiInput.open(midi_fn) else {},
            .main_loop = main_loop,
            .stream = null,
            .process_fn = process_fn,
            .sample_rate = rate,
            .stream_events = .{
                .version = PW_VERSION_STREAM_EVENTS,
                .state_changed = stateChanged,
                .process = processCallback,
            },
            .format_pod = AudioFormatPod.build(rate),
        };
    }

    /// Create stream, connect, and run the main loop (blocks).
    /// self must be at a stable address (not on a temporary stack frame).
    pub fn start(self: *PipeWireClient) !void {
        var latency_buf: [32]u8 = undefined;
        const latency = node_latency(&latency_buf, self.asked_quantum.load(.monotonic), self.sample_rate);
        const props = pw_properties_new(
            PW_KEY_NODE_NAME,
            "worldsynth",
            PW_KEY_MEDIA_TYPE,
            "Audio",
            PW_KEY_MEDIA_CATEGORY,
            "Playback",
            PW_KEY_MEDIA_ROLE,
            "Music",
            PW_KEY_NODE_LATENCY,
            latency.ptr,
            @as(?[*:0]const u8, null),
        ) orelse return error.PipeWirePropertiesFailed;

        self.stream = pw_stream_new_simple(
            pw_main_loop_get_loop(self.main_loop),
            "worldsynth",
            props,
            &self.stream_events,
            @ptrCast(self),
        ) orelse return error.PipeWireStreamFailed;

        self.format_pod = AudioFormatPod.build(self.sample_rate);
        const params = [_]*const spa_pod{@ptrCast(&self.format_pod)};

        if (pw_stream_connect(
            self.stream.?,
            .OUTPUT,
            PW_ID_ANY,
            PW_STREAM_FLAG_AUTOCONNECT | PW_STREAM_FLAG_MAP_BUFFERS | PW_STREAM_FLAG_RT_PROCESS,
            &params,
            1,
        ) < 0) {
            return error.PipeWireConnectFailed;
        }

        // MIDI beside the stream, on a thread of its own (self is stable here).
        if (build_options.enable_alsa) self.midi.start();
        // Recordings (record, into /srv/ears) as under ALSA: without the
        // writer thread they are refused, the sound is not affected. They
        // went under ALSA only, so an engine on PipeWire refused every one
        // (#536, engines side by side on the desktop).
        if (build_options.enable_alsa) alsa.AlsaClient.capture_writer.start() catch |err| {
            std.debug.print("PipeWire: capture writer thread failed to start: {s}\n", .{@errorName(err)});
        };

        if (LoopEvent.add(pw_main_loop_get_loop(self.main_loop), quantumAsked, @ptrCast(self))) |event| {
            self.quantum_event = event;
            self.takes_quantum.store(true, .release);
        }

        // pw_main_loop_run blocks — run in a thread or use signal to quit
        _ = pw_main_loop_run(self.main_loop);
    }

    /// Ask the graph for another quantum, from any thread but the audio's;
    /// false: the stream does not run. The graph takes the smallest that any
    /// of its clients asks for, within its own limits, so it may give
    /// another one: `period` has what came.
    pub fn request_quantum(self: *PipeWireClient, frames: u32) bool {
        if (!self.takes_quantum.load(.acquire)) return false;
        self.asked_quantum.store(frames, .release);
        return self.quantum_event.signal();
    }

    /// The loop's thread: the stream says what it was asked to ask for.
    fn quantumAsked(userdata: ?*anyopaque, _: u64) callconv(.c) void {
        const self: *PipeWireClient = @ptrCast(@alignCast(userdata orelse return));
        const stream = self.stream orelse return;
        var buf: [32]u8 = undefined;
        const item = spa_dict_item{ .key = PW_KEY_NODE_LATENCY, .value = node_latency(&buf, self.asked_quantum.load(.acquire), self.sample_rate).ptr };
        const dict = spa_dict{ .flags = 0, .n_items = 1, .items = @ptrCast(&item) };
        if (pw_stream_update_properties(stream, &dict) < 0) std.debug.print("PipeWire: the stream did not take node.latency {s}\n", .{item.value});
    }

    /// Destroy stream (if created), main loop, and deinit PipeWire.
    pub fn deinit(self: *PipeWireClient) void {
        self.takes_quantum.store(false, .release); // its event goes with the loop
        if (build_options.enable_alsa) self.midi.close();
        if (build_options.enable_alsa) alsa.AlsaClient.capture_writer.stop();
        if (self.stream) |s| {
            pw_stream_destroy(s);
        }
        pw_main_loop_destroy(self.main_loop);
        pw_deinit();
    }

    /// Signal the main loop to stop (call from another thread or signal handler).
    pub fn quit(self: *PipeWireClient) void {
        _ = pw_main_loop_quit(self.main_loop);
    }

    /// The loop's thread: the stream paused, began or was cut off.
    fn stateChanged(userdata: ?*anyopaque, _: pw_stream_state, _: pw_stream_state, _: ?[*:0]const u8) callconv(.c) void {
        const self: *PipeWireClient = @ptrCast(@alignCast(userdata orelse return));
        self.interrupted.store(true, .release);
    }

    /// Cycles the graph went through without calling us are a gap in what is
    /// heard: counted with the underruns of a device.
    fn countMissed(self: *PipeWireClient, stream: *pw_stream, n_frames: u32) void {
        if (self.interrupted.swap(false, .acquire)) self.cycles.forget();
        var time = pw_time{};
        if (pw_stream_get_time_n(stream, &time, @sizeOf(pw_time)) < 0) return self.cycles.forget();
        const missed = self.cycles.missed(.{
            .now_ns = time.now,
            .ticks = time.ticks,
            .ticks_rate = if (time.rate_num == 0) 0 else @as(f64, @floatFromInt(time.rate_denom)) / @as(f64, @floatFromInt(time.rate_num)),
            .frames = n_frames,
            .rate = self.sample_rate,
        });
        if (missed and build_options.enable_alsa) _ = alsa.AlsaClient.device_xruns.fetchAdd(1, .monotonic);
    }

    /// PipeWire process callback — called from the RT audio thread.
    /// MUST NOT: malloc, free, lock mutex, print, syscall.
    /// F32P planar format: datas[0] = FL channel, datas[1] = FR channel.
    fn processCallback(userdata: ?*anyopaque) callconv(.c) void {
        const self: *PipeWireClient = @ptrCast(@alignCast(userdata orelse return));
        const stream = self.stream orelse return;
        const begun_ns = rt_stats.nowNs();
        const buf = pw_stream_dequeue_buffer(stream) orelse return;
        const spa_buf = buf.buffer;

        // F32P stereo requires at least 2 data planes (FL, FR)
        if (spa_buf.n_datas < 2) {
            _ = pw_stream_queue_buffer(stream, buf);
            return;
        }

        const datas = spa_buf.datas orelse {
            _ = pw_stream_queue_buffer(stream, buf);
            return;
        };

        const d_fl = &datas[0];
        const d_fr = &datas[1];
        const chunk_fl = d_fl.chunk orelse {
            _ = pw_stream_queue_buffer(stream, buf);
            return;
        };
        const chunk_fr = d_fr.chunk orelse {
            _ = pw_stream_queue_buffer(stream, buf);
            return;
        };

        const n_frames: u32 = if (buf.requested > 0)
            @intCast(@min(buf.requested, d_fl.maxsize / @sizeOf(f32)))
        else
            d_fl.maxsize / @sizeOf(f32);

        // Planar F32P: separate buffer per channel
        const out_fl: [*]f32 = @ptrCast(@alignCast(d_fl.data orelse {
            _ = pw_stream_queue_buffer(stream, buf);
            return;
        }));
        const out_fr: [*]f32 = @ptrCast(@alignCast(d_fr.data orelse {
            _ = pw_stream_queue_buffer(stream, buf);
            return;
        }));

        self.period.called(n_frames, self.sample_rate);
        self.countMissed(stream, n_frames);
        if (self.process_fn) |process| {
            process(out_fl, out_fr, n_frames);
        } else {
            for (0..n_frames) |i| {
                out_fl[i] = 0.0;
                out_fr[i] = 0.0;
            }
        }
        // Engine capture: copies into a ring, the writer thread does the file I/O.
        if (build_options.enable_alsa) alsa.AlsaClient.capture_writer.push(out_fl[0..n_frames], out_fr[0..n_frames], self.sample_rate);

        const byte_size = n_frames * @sizeOf(f32);
        chunk_fl.offset = 0;
        chunk_fl.stride = @sizeOf(f32);
        chunk_fl.size = byte_size;
        chunk_fr.offset = 0;
        chunk_fr.stride = @sizeOf(f32);
        chunk_fr.size = byte_size;
        _ = pw_stream_queue_buffer(stream, buf);
        // The period's work in this callback, to the queued buffer.
        rt_stats.periodDone(rt_stats.nowNs() -| begun_ns, n_frames, n_frames, self.sample_rate);
    }
};

// ── Tests ────────────────────────────────────────────────────────────
// Note: Integration tests (AC-2, AC-3) require a running PipeWire server.
// Unit tests below verify structural properties and pod format.

test "spa_chunk layout matches C ABI" {
    try std.testing.expectEqual(@as(usize, 16), @sizeOf(spa_chunk));
    try std.testing.expectEqual(@as(usize, 0), @offsetOf(spa_chunk, "offset"));
    try std.testing.expectEqual(@as(usize, 4), @offsetOf(spa_chunk, "size"));
    try std.testing.expectEqual(@as(usize, 8), @offsetOf(spa_chunk, "stride"));
    try std.testing.expectEqual(@as(usize, 12), @offsetOf(spa_chunk, "flags"));
}

test "spa_data layout matches C ABI" {
    try std.testing.expectEqual(@as(usize, 40), @sizeOf(spa_data));
    try std.testing.expectEqual(@as(usize, 0), @offsetOf(spa_data, "type"));
    try std.testing.expectEqual(@as(usize, 4), @offsetOf(spa_data, "flags"));
    try std.testing.expectEqual(@as(usize, 8), @offsetOf(spa_data, "fd"));
    try std.testing.expectEqual(@as(usize, 16), @offsetOf(spa_data, "mapoffset"));
    try std.testing.expectEqual(@as(usize, 20), @offsetOf(spa_data, "maxsize"));
    try std.testing.expectEqual(@as(usize, 24), @offsetOf(spa_data, "data"));
    try std.testing.expectEqual(@as(usize, 32), @offsetOf(spa_data, "chunk"));
}

test "spa_buffer layout matches C ABI" {
    try std.testing.expectEqual(@as(usize, 24), @sizeOf(spa_buffer));
    try std.testing.expectEqual(@as(usize, 0), @offsetOf(spa_buffer, "n_metas"));
    try std.testing.expectEqual(@as(usize, 4), @offsetOf(spa_buffer, "n_datas"));
    try std.testing.expectEqual(@as(usize, 8), @offsetOf(spa_buffer, "metas"));
    try std.testing.expectEqual(@as(usize, 16), @offsetOf(spa_buffer, "datas"));
}

test "pw_buffer layout matches C ABI" {
    try std.testing.expectEqual(@as(usize, 40), @sizeOf(pw_buffer));
    try std.testing.expectEqual(@as(usize, 0), @offsetOf(pw_buffer, "buffer"));
    try std.testing.expectEqual(@as(usize, 8), @offsetOf(pw_buffer, "user_data"));
    try std.testing.expectEqual(@as(usize, 16), @offsetOf(pw_buffer, "size"));
    try std.testing.expectEqual(@as(usize, 24), @offsetOf(pw_buffer, "requested"));
    try std.testing.expectEqual(@as(usize, 32), @offsetOf(pw_buffer, "time"));
}

test "pw_time layout matches C ABI" {
    try std.testing.expectEqual(@as(usize, 64), @sizeOf(pw_time));
    try std.testing.expectEqual(@as(usize, 0), @offsetOf(pw_time, "now"));
    try std.testing.expectEqual(@as(usize, 8), @offsetOf(pw_time, "rate_num"));
    try std.testing.expectEqual(@as(usize, 16), @offsetOf(pw_time, "ticks"));
    try std.testing.expectEqual(@as(usize, 32), @offsetOf(pw_time, "queued"));
    try std.testing.expectEqual(@as(usize, 48), @offsetOf(pw_time, "queued_buffers"));
    try std.testing.expectEqual(@as(usize, 56), @offsetOf(pw_time, "size"));
}

test "spa_hook layout matches C ABI" {
    try std.testing.expectEqual(@as(usize, 48), @sizeOf(spa_hook));
    try std.testing.expectEqual(@as(usize, 0), @offsetOf(spa_hook, "link"));
    try std.testing.expectEqual(@as(usize, 16), @offsetOf(spa_hook, "cb"));
    try std.testing.expectEqual(@as(usize, 32), @offsetOf(spa_hook, "removed"));
    try std.testing.expectEqual(@as(usize, 40), @offsetOf(spa_hook, "priv"));
}

test "AudioFormatPod builds valid F32P stereo pod" {
    const pod = AudioFormatPod.build(44100);
    // Object header
    try std.testing.expectEqual(SPA_TYPE_Object, pod.pod.type);
    try std.testing.expectEqual(SPA_TYPE_OBJECT_Format, pod.body_type);
    try std.testing.expectEqual(SPA_PARAM_EnumFormat, pod.body_id);
    // mediaType = audio
    try std.testing.expectEqual(SPA_FORMAT_mediaType, pod.p1_key);
    try std.testing.expectEqual(SPA_MEDIA_TYPE_audio, pod.p1_value);
    // mediaSubtype = raw
    try std.testing.expectEqual(SPA_FORMAT_mediaSubtype, pod.p2_key);
    try std.testing.expectEqual(SPA_MEDIA_SUBTYPE_raw, pod.p2_value);
    // audio.format = F32P (planar)
    try std.testing.expectEqual(SPA_FORMAT_AUDIO_format, pod.p3_key);
    try std.testing.expectEqual(SPA_AUDIO_FORMAT_F32P, pod.p3_value);
    // audio.rate = 44100
    try std.testing.expectEqual(SPA_FORMAT_AUDIO_rate, pod.p4_key);
    try std.testing.expectEqual(@as(u32, 44100), pod.p4_value);
    // audio.channels = 2
    try std.testing.expectEqual(SPA_FORMAT_AUDIO_channels, pod.p5_key);
    try std.testing.expectEqual(@as(u32, 2), pod.p5_value);
    // audio.position = [FL, FR]
    try std.testing.expectEqual(SPA_FORMAT_AUDIO_position, pod.p6_key);
    try std.testing.expectEqual(SPA_TYPE_Array, pod.p6_pod.type);
    try std.testing.expectEqual(SPA_AUDIO_CHANNEL_FL, pod.p6_fl);
    try std.testing.expectEqual(SPA_AUDIO_CHANNEL_FR, pod.p6_fr);
    // Body size = total - header
    const expected_body_size = @sizeOf(AudioFormatPod) - @sizeOf(spa_pod);
    try std.testing.expectEqual(@as(u32, expected_body_size), pod.pod.size);
}

test "AudioFormatPod custom sample rate" {
    const pod = AudioFormatPod.build(48000);
    try std.testing.expectEqual(@as(u32, 48000), pod.p4_value);
}

test "pw_stream_events has correct version" {
    const events = pw_stream_events{
        .version = PW_VERSION_STREAM_EVENTS,
    };
    try std.testing.expectEqual(@as(u32, 2), events.version);
    // All optional callbacks should be null
    try std.testing.expectEqual(@as(?*const fn (?*anyopaque) callconv(.c) void, null), events.destroy);
    try std.testing.expectEqual(@as(?*const fn (?*anyopaque) callconv(.c) void, null), events.process);
}

test "PipeWire key strings are correct" {
    try std.testing.expectEqualStrings("node.name", PW_KEY_NODE_NAME);
    try std.testing.expectEqualStrings("media.type", PW_KEY_MEDIA_TYPE);
    try std.testing.expectEqualStrings("media.category", PW_KEY_MEDIA_CATEGORY);
    try std.testing.expectEqualStrings("media.role", PW_KEY_MEDIA_ROLE);
}

test "the stream asks the graph for a quantum of 128 (#537)" {
    try std.testing.expectEqualStrings("node.latency", PW_KEY_NODE_LATENCY);
    var buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings("128/48000", node_latency(&buf, REQUESTED_QUANTUM, STREAM_RATE));
    const most = std.math.maxInt(u32);
    try std.testing.expectEqualStrings("4294967295/4294967295", node_latency(&buf, most, most));
}
