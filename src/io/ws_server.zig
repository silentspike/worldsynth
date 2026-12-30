const std = @import("std");
const build_options = @import("build_options");
const param_mod = @import("../engine/param.zig");
const ws_auth = @import("ws_auth.zig");
const queue_mod = @import("../platform/midi_inbox.zig");
const builtin = @import("builtin");
const voice_mod = @import("../dsp/voice.zig");
const ParamID = param_mod.ParamID;
const ParamState = param_mod.ParamState;
const scenes_mod = @import("../engine/scenes.zig");
const preset_format = @import("../presets/format.zig");
const preset_library = @import("preset_library.zig");
const midi_map_file = @import("midi_map_file.zig");
const grain_scope_mod = @import("../engine/grain_scope.zig");
const stereo_meter = @import("stereo_meter.zig");
const input_pitch_mod = @import("../engine/input_pitch.zig");
const ws_input_pitch = @import("ws_input_pitch.zig");
const ws_clock = @import("ws_clock.zig");
const osc_scope_mod = @import("../engine/osc_scope.zig");
const midi_learn_mod = @import("midi_learn.zig");
const ws_shapes = @import("ws_shapes.zig");
const midi_timing = @import("midi_timing.zig");
const live_picture = @import("live_picture.zig");
const mod_shapes_mod = @import("../engine/mod_shapes.zig");
const seq_patterns_mod = @import("../engine/seq_patterns.zig");
const ctl_socket = @import("ctl_socket.zig");
const audio_in_mod = @import("../engine/audio_in.zig");
const microtuning_mod = @import("../engine/microtuning.zig");
const ws_tuning = @import("ws_tuning.zig");
const ws_samples = @import("ws_samples.zig");
const sample_paths_mod = @import("../engine/sample_paths.zig");
const undo_mod = @import("../engine/undo.zig");
const mseg_mod = @import("../dsp/mseg.zig");
const MeteringSource = ctl_socket.MeteringSource;

const ws = if (build_options.enable_websocket) @import("websocket") else struct {};
const ws_listener = @import("ws_listener.zig");
const ServerMemory = @import("ws_memory.zig").ServerMemory;
const audio_period = @import("audio_period.zig");

const log = std.log.scoped(.ws_server);
const error_queue_mod = @import("../platform/error_queue.zig");

// -- Constants ----------------------------------------------------------------

/// Clients served at the same time. A measuring run holds several connections
/// next to the UI (parameters, test harness, counters), eight were too few.
const MAX_CLIENTS: usize = 16;
/// Limit handed to the WebSocket library. It must never be reached: at its
/// limit the library stops accepting, and its single worker then no longer
/// handles the closing of connections either. Once eight connections had
/// been open, the server took no new one until the engine was restarted
/// (measured: 246 connects against 238 disconnects, eleven waiting in the
/// backlog). Surplus clients are refused by addClient instead.
const LIBRARY_MAX_CONN: usize = MAX_CLIENTS * 4;
/// A pattern of the sequencer with all its locks is up to 9 kB (#540).
const RESP_BUF_SIZE: usize = 16384;
const METERING_INTERVAL_MS: u64 = 50; // 20 Hz broadcast

// -- WP-193 Scene Push-Queue --------------------------------------------------
// SPSC Lock-Free Queue: Producer = Scene-Worker-Thread (scenes.zig),
// Consumer = Metering-Broadcast-Thread (drains via broadcastTextToAll).
// Event-by-value (no Slice-Handoff) — Worker überschreibt seine lokalen
// Arrays im nächsten Tick.

pub const PushEvent = union(enum) {
    scene_state: struct {
        /// Whose scenes (WP-499: each layer has its own).
        layer: u8 = 0,
        saved: [4]bool,
        dominant: u2,
        all_saved: bool,
    },
    param_values: struct {
        count: u8,
        ids: [scenes_mod.PUSH_COUNT]u16,
        values: [scenes_mod.PUSH_COUNT]f64,
    },
};

const PUSH_QUEUE_CAPACITY: u32 = 64;

// -- What one client sets, for the others (#537) -------------------------------

/// Values clients set, for the other clients. A second UI, a suite or a
/// controller script set a value with `set_param` and no UI showed it until
/// a full sync (#537, found at #527). Each period the metering thread sends
/// every client the values others set since, as one `param_values`; the
/// sender does not get its own back, which would pull at the knob it turns.
pub const ParamEchoes = struct {
    mutex: std.Thread.Mutex = .{},
    changed: [param_mod.LAYER_COUNT][param_mod.PARAM_WORDS]u64 = [_][param_mod.PARAM_WORDS]u64{[_]u64{0} ** param_mod.PARAM_WORDS} ** param_mod.LAYER_COUNT,
    value: [param_mod.LAYER_COUNT][param_mod.PARAM_COUNT]f64 = undefined,
    from: [param_mod.LAYER_COUNT][param_mod.PARAM_COUNT]?*const anyopaque = [_][param_mod.PARAM_COUNT]?*const anyopaque{[_]?*const anyopaque{null} ** param_mod.PARAM_COUNT} ** param_mod.LAYER_COUNT,
    /// The calls of `take` so far, and the one each value was noted before.
    period: u32 = CROSSING_PERIODS + 1,
    noted: [param_mod.LAYER_COUNT][param_mod.PARAM_COUNT]u32 = [_][param_mod.PARAM_COUNT]u32{[_]u32{0} ** param_mod.PARAM_COUNT} ** param_mod.LAYER_COUNT,
    /// Set by a client while another value for it may still have been on its
    /// way there (another client's, or one no client set: a scene, an undo, a
    /// MIDI controller): that one arrives after its own and stays in its window.
    /// Said once more, to it too, as soon as the parameter stands still for a
    /// period (at once, it would meet a hand that is still turning it).
    crossed: [param_mod.LAYER_COUNT][param_mod.PARAM_WORDS]u64 = [_][param_mod.PARAM_WORDS]u64{[_]u64{0} ** param_mod.PARAM_WORDS} ** param_mod.LAYER_COUNT,

    /// How long a value may be on its way to a window: a second of periods.
    pub const CROSSING_PERIODS: u32 = 1000 / METERING_INTERVAL_MS;
    /// At most this many values a period; the rest go with the next.
    pub const MAX_TAKEN: usize = 256;

    pub const Taken = struct {
        count: usize = 0,
        number: [MAX_TAKEN]u32 = undefined,
        value: [MAX_TAKEN]f64 = undefined,
        from: [MAX_TAKEN]?*const anyopaque = undefined,
    };

    /// `from` set parameter `id` of `layer` to `value` (null: no client).
    pub fn note(self: *ParamEchoes, layer: usize, id: usize, value: f64, from: ?*const anyopaque) void {
        if (layer >= param_mod.LAYER_COUNT or id >= param_mod.PARAM_COUNT) return;
        self.mutex.lock();
        defer self.mutex.unlock();
        self.put(layer, id, value, from);
    }

    /// `note`, under the lock.
    fn put(self: *ParamEchoes, layer: usize, id: usize, value: f64, from: ?*const anyopaque) void {
        const bit = @as(u64, 1) << @intCast(id % 64);
        const others = self.from[layer][id] != from;
        if (from != null and others and self.period -% self.noted[layer][id] <= CROSSING_PERIODS) self.crossed[layer][id / 64] |= bit;
        self.changed[layer][id / 64] |= bit;
        self.value[layer][id] = value;
        self.from[layer][id] = from;
        self.noted[layer][id] = self.period;
    }

    /// `from` has just set parameter `id` of `layer` in `state` to `value`.
    /// Commands come on several threads, and another may have set it since:
    /// the clients are told what it holds now, not what this one set, and
    /// `from` is told too. Whoever sets last notes after that, so the last
    /// word the clients get is the value that stays. Null: no client set it.
    pub fn note_set(self: *ParamEchoes, state: *ParamState, layer: usize, id: usize, value: f64, from: ?*const anyopaque) void {
        if (layer >= param_mod.LAYER_COUNT or id >= param_mod.PARAM_COUNT) return;
        self.mutex.lock();
        defer self.mutex.unlock();
        const holds = state.latest_value(id);
        self.put(layer, id, holds, if (holds == value) from else null);
    }

    /// What parameter `id` of `layer` in `state` holds now, as a value no
    /// client set: to every client.
    pub fn note_held(self: *ParamEchoes, state: *ParamState, layer: usize, id: usize) void {
        self.note_set(state, layer, id, 0.0, null);
    }

    /// What was set since the last call (the last value and sender of each).
    pub fn take(self: *ParamEchoes, out: *Taken) void {
        out.count = 0;
        self.mutex.lock();
        defer self.mutex.unlock();
        for (&self.changed, &self.crossed, 0..) |*words, *crossings, layer| {
            for (words, crossings, 0..) |*word, *crossed, w| {
                // Those that stood still since the last call, as values no client set.
                var still = crossed.* & ~word.*;
                crossed.* &= word.*;
                while (still != 0) : (still &= still - 1) {
                    const id = w * 64 + @ctz(still);
                    self.put(layer, id, self.value[layer][id], null);
                }
                while (word.* != 0 and out.count < MAX_TAKEN) {
                    const id = w * 64 + @ctz(word.*);
                    word.* &= word.* - 1;
                    out.number[out.count] = @intCast(layer * param_mod.LAYER_STRIDE + id);
                    out.value[out.count] = self.value[layer][id];
                    out.from[out.count] = self.from[layer][id];
                    out.count += 1;
                }
            }
        }
        self.period +%= 1;
    }

    /// The `param_values` for `client`: what others set. 0 when that is nothing.
    pub fn format_for(taken: *const Taken, client: ?*const anyopaque, buf: []u8) usize {
        var stream = std.io.fixedBufferStream(buf);
        const w = stream.writer();
        w.writeAll("{\"type\":\"param_values\",\"ids\":[") catch return 0;
        var any = false;
        for (taken.number[0..taken.count], taken.from[0..taken.count]) |number, from| {
            if (client != null and from == client) continue;
            if (any) w.writeAll(",") catch return 0;
            any = true;
            w.print("{d}", .{number}) catch return 0;
        }
        if (!any) return 0;
        w.writeAll("],\"values\":[") catch return 0;
        any = false;
        for (taken.value[0..taken.count], taken.from[0..taken.count]) |value, from| {
            if (client != null and from == client) continue;
            if (any) w.writeAll(",") catch return 0;
            any = true;
            write_state_value(w, value) catch return 0;
        }
        w.writeAll("]}") catch return 0;
        return stream.pos;
    }
};

/// Scene states and parameter values for the WebSocket clients. Five
/// threads push (four scene workers, the WebSocket threads): it was a ring
/// for one writer, and two at once wrote the same slot of 600 bytes (#537).
pub const PushQueue = queue_mod.BoundedQueue(PushEvent, PUSH_QUEUE_CAPACITY);

// -- Param name lookup (reuse ctl_socket pattern) -----------------------------

const param_fields = @typeInfo(ParamID).@"enum".fields;

fn lookupParamId(name: []const u8) ?ParamID {
    inline for (param_fields) |field| {
        if (std.mem.eql(u8, field.name, name)) {
            return @enumFromInt(field.value);
        }
    }
    return null;
}

fn paramIdName(id: ParamID) ?[]const u8 {
    inline for (param_fields) |field| {
        if (field.value == @intFromEnum(id)) {
            return field.name;
        }
    }
    return null;
}

// -- WsApp: Shared application state ------------------------------------------

/// What a plugin instance does with its window's messages (#524).
pub const PluginHooks = struct {
    ctx: *anyopaque,
    /// A MIDI message to the instance (from its window's keyboard).
    midi: *const fn (*anyopaque, *const [3]u8) void,
    /// A control taken (`begin`) or let go.
    gesture: *const fn (*anyopaque, layer: u8, id: u16, begin: bool) void,
    /// A message was handled: something may have changed.
    changed: *const fn (*anyopaque) void,
    /// A command changed what the host keeps only in the plugin's state
    /// (COMMAND_EFFECTS .state): it is to mark its project modified. From
    /// the window's thread, not the host's main thread.
    state_changed: *const fn (*anyopaque) void,
};

/// What each command of the WebSocket does to what a host keeps (#535).
/// `state`: something only the plugin's state holds (scenes, the MSEGs'
/// shapes, the sequencer's patterns, sample paths, the tuning, a whole
/// patch); the host is told so (clap.state mark_dirty), or closing a
/// project would not ask to save it. `params`: parameters, which the host
/// follows through clap.params and marks itself. `none`: nothing it keeps
/// (notes, queries, files of their own, the engine's settings, tests).
/// Every command the dispatcher knows is here: a test reads the dispatcher
/// and fails on one that is not, so a new command is decided, not missed.
pub const Effect = enum { state, params, none };

pub const COMMAND_EFFECTS = [_]struct { name: []const u8, effect: Effect }{
    // Only the state holds it.
    .{ .name = "mseg_set", .effect = .state },
    .{ .name = "seq_set", .effect = .state },
    .{ .name = "sample_file", .effect = .state },
    .{ .name = "tuning_load", .effect = .state },
    .{ .name = "tuning_off", .effect = .state },
    .{ .name = "scene_save", .effect = .state },
    .{ .name = "preset_load", .effect = .state },
    .{ .name = "reset", .effect = .state },
    // A step back or forward can be any of the above.
    .{ .name = "undo", .effect = .state },
    .{ .name = "redo", .effect = .state },
    // Parameters: the host follows them.
    .{ .name = "set_param", .effect = .params },
    .{ .name = "gesture", .effect = .params },
    .{ .name = "undo_gesture", .effect = .params },
    .{ .name = "scene_recall", .effect = .params },
    // Played: notes and controllers, as from a keyboard.
    .{ .name = "note_on", .effect = .none },
    .{ .name = "notes_plan", .effect = .none },
    .{ .name = "note_off", .effect = .none },
    .{ .name = "notes_on", .effect = .none },
    .{ .name = "notes_off", .effect = .none },
    .{ .name = "pitch_bend", .effect = .none },
    .{ .name = "mod_wheel", .effect = .none },
    .{ .name = "control_change", .effect = .none },
    .{ .name = "midi_panic", .effect = .none },
    .{ .name = "audio_in_file", .effect = .none },
    // Kept elsewhere: preset files, the MIDI map's file, recordings.
    .{ .name = "preset_save", .effect = .none },
    .{ .name = "preset_delete", .effect = .none },
    .{ .name = "preset_upgrade", .effect = .none },
    .{ .name = "midi_learn_start", .effect = .none },
    .{ .name = "midi_learn_stop", .effect = .none },
    .{ .name = "midi_map_set", .effect = .none },
    .{ .name = "midi_map_clear", .effect = .none },
    .{ .name = "midi_unmap", .effect = .none },
    .{ .name = "record", .effect = .none },
    // The engine's and the window's settings of this run.
    .{ .name = "set_buffer_size", .effect = .none },
    .{ .name = "set_buffer_periods", .effect = .none },
    .{ .name = "set_metering", .effect = .none },
    .{ .name = "live_pictures", .effect = .none },
    .{ .name = "rt_stats_reset", .effect = .none },
    // Questions.
    .{ .name = "ping", .effect = .none },
    .{ .name = "engine_info", .effect = .none },
    .{ .name = "state", .effect = .none },
    .{ .name = "sync_params", .effect = .none },
    .{ .name = "metering", .effect = .none },
    .{ .name = "rt_stats", .effect = .none },
    .{ .name = "rt_stats_detail", .effect = .none },
    .{ .name = "preset_list", .effect = .none },
    .{ .name = "midi_map_get", .effect = .none },
    .{ .name = "mseg_get", .effect = .none },
    .{ .name = "seq_get", .effect = .none },
    .{ .name = "sample_state", .effect = .none },
    .{ .name = "audio_in_state", .effect = .none },
    .{ .name = "tuning_get", .effect = .none },
    .{ .name = "clock_get", .effect = .none },
    .{ .name = "undo_get", .effect = .none },
    // The test harness.
    .{ .name = "ui_test", .effect = .none },
    .{ .name = "ui_test_result", .effect = .none },
};

pub fn effect_of(name: []const u8) ?Effect {
    for (COMMAND_EFFECTS) |c| {
        if (std.mem.eql(u8, c.name, name)) return c.effect;
    }
    return null;
}

pub const WsApp = struct {
    param_state: *ParamState,
    /// Held while a list of the presets is made and sent (sendPresetList).
    list_mutex: std.Thread.Mutex = .{},
    /// The parameters of every layer, A first (WP-499). Without them only
    /// layer A has parameters here.
    layer_states: ?[param_mod.LAYER_COUNT]*ParamState = null,
    /// WP-193: SceneManager-Pointer (in Engine, geshared mit Scene-Worker-Thread).
    /// Nullable für Tests/Headless-Build. Commands scene_save/recall nutzen das.
    scene_manager: ?*scenes_mod.SceneManager = null,
    /// The scenes of every layer, A first (WP-499); without them only A's.
    layer_scenes: ?[param_mod.LAYER_COUNT]*scenes_mod.SceneManager = null,
    /// WP-193: SPSC Push-Queue fuer Scene→UI Events. Producer = Worker-Thread,
    /// Consumer = Metering-Broadcast-Thread.
    push_queue: PushQueue = .{},
    /// What clients set, for the other clients (#537).
    echoes: ParamEchoes = .{},
    /// The shapes of the MSEGs and where they stand (#540, ws_shapes.zig).
    mod_shapes: ?*mod_shapes_mod.ShapeStore = null,
    mod_shown: ?*const [mod_shapes_mod.LAYERS][mod_shapes_mod.COUNT]std.atomic.Value(u32) = null,
    seq_patterns: ?*seq_patterns_mod.PatternStore = null,
    seq_shown: ?*const [seq_patterns_mod.LAYERS]std.atomic.Value(u32) = null,
    shape_pusher: ws_shapes.Pusher = .{},
    /// The engine's tuning (#535, ws_tuning.zig); null: none (tests, plugin
    /// before its engine runs).
    tuning: ?*microtuning_mod.TuningStore = null,
    tuning_pusher: ws_tuning.Pusher = .{},
    /// The engine's history of changes (#535, engine/undo.zig): one for
    /// every client, kept while UIs come and go.
    history: undo_mod.History = undo_mod.History.init(std.heap.smp_allocator),
    /// The version of the history the clients were last told of (metering thread's).
    undo_sent: u32 = std.math.maxInt(u32),
    /// The user's presets (#540): save, load, list, delete. Null: none (tests, plugin).
    presets: ?*preset_library.PresetLibrary = null,
    /// The modulator input of the vocoders (#451), for `audio_in_file`;
    /// null: none (tests, plugin).
    audio_in: ?*audio_in_mod.AudioIn = null,
    /// When the running binary was written (Unix seconds; 0: unknown),
    /// for engine_info.
    binary_written: i64 = 0,
    /// Loads a file into the sample engine of an oscillator and holds what
    /// each has (ws_samples.zig); null: none (tests).
    sample_loader: ?ws_samples.Loader = null,
    sample_pusher: ws_samples.Pusher = .{},
    /// The file the vocoders hear, as `audio_in_state` names it.
    audio_in_shown: AudioInShown = .{},
    /// Commands come on several threads. `files_loading` is held while a
    /// file is loaded and noted: what is shown is what plays, and a step of
    /// the history goes from the file that was to the one that is.
    /// `files_shown` is held while the names are read and sent, so that every
    /// window is told the changes in their order. Taken in this order, and
    /// both before `mutex`.
    files_loading: std.Thread.Mutex = .{},
    files_shown: std.Thread.Mutex = .{},
    /// Where the controller mappings are kept (#540); null: not kept.
    midi_map_path: ?[]const u8 = null,
    /// What the clients were last told of the mappings (`shown_seq` and
    /// `learning_shown` of the MidiLearn); the metering thread's own.
    midi_map_sent_seq: u32 = MIDI_NOTHING_SENT,
    midi_learning_sent: u32 = MIDI_NOTHING_SENT,
    /// How often each controller had been applied at the last look.
    midi_applied_seen: [128]u32 = [_]u32{0} ** 128,
    /// Periods a moved controller's parameter is still sent for.
    midi_echo_left: [128]u8 = [_]u8{0} ** 128,
    midi_learn: *midi_learn_mod.MidiLearn,
    metering: MeteringSource,
    inject_midi_fn: *const fn (*const [3]u8) void,
    /// The same with the time the message counts as come at (ns, as
    /// midi_timing.nowNs): the notes of a chord, stamped once, begin on one
    /// sample (#513). Null where messages are not stamped (the plugin).
    inject_midi_at_ns: ?*const fn (*const [3]u8, i64) void = null,
    /// A message of a plan: its time, the plan's number and its distance in
    /// samples from the plan's first message (the audio thread places the
    /// first by its time and the others at that distance). False when the
    /// queue to the audio thread is full.
    inject_midi_plan: ?*const fn (*const [3]u8, i64, u32, u32) bool = null,
    /// The number of the last plan (notes_plan), from 1 upward. Commands
    /// come from several threads, and each plan needs a number of its own.
    plan_number: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    /// The plugin's hooks (#524); the standalone leaves them null. A plugin
    /// runs one server for each instance, and what its window plays,
    /// begins and ends goes to that instance, not to a global.
    plugin: ?PluginHooks = null,
    /// The plugin's: which sound was loaded last, by its host past this server
    /// or here, for a window that opens later (host_load.zig).
    host_load: ?*@import("host_load.zig").Told = null,
    running: std.atomic.Value(bool),
    metering_enabled: std.atomic.Value(bool) = std.atomic.Value(bool).init(true),

    // Client tracking. The mutex is held while the list changes and while a
    // broadcast walks it: the library releases a connection only after
    // `removeClient` has returned, so a connection found in the list under
    // the mutex is still alive.
    clients: [MAX_CLIENTS]ClientSlot,
    client_count: std.atomic.Value(u32),
    mutex: std.Thread.Mutex,
    /// The connections past their handshake, for the server's stop.
    handlers: ws_listener.Handlers = .{},

    // Waveform/FFT + active notes data (written by monitor thread via seqlock)
    waveform_buf: *const [512]f32,
    fft_buf: *const [512]f32,
    metering_seq: *std.atomic.Value(u64),
    active_notes: *const [16]u8,
    /// The pictures between two metering frames, for the windows that ask
    /// (metering thread's). Null: none (tests, nothing to read them from).
    live: ?live_picture.LivePicture = null,
    /// The small scopes as the windows that ask saw them last (metering thread's).
    small_scopes: [SMALL_SCOPES_SIZE]u8 = [_]u8{0} ** SMALL_SCOPES_SIZE,

    // MIDI CC forwarding (written by audio thread via voice_manager atomics)
    last_cc_num: *std.atomic.Value(u8),
    last_cc_val: *std.atomic.Value(u8),
    last_cc_channel: *std.atomic.Value(u8),
    last_cc_seq: *std.atomic.Value(u32),
    prev_cc_seq: u32 = 0,

    // Audio latency info (updated dynamically when ALSA adapts period size)
    audio_period_us: *std.atomic.Value(u32),
    /// The sample rate the engine runs at (0: not known). Set after init;
    /// the spectrum of the UI places its bins by it (#539).
    sample_rate: u32 = 0,
    /// The audio backend's period in frames (#538), set by main; ALSA keeps
    /// it current when the period changes. `audio_period_us` is not one
    /// period but all that is queued in front of the converter.
    audio_period_frames: ?*std.atomic.Value(u32) = null,
    /// What takes another buffer size; null in the plugin, where it is the host's.
    period_control: ?audio_period.PeriodControl = null,
    /// Where the mod recorder of the engine stands in its gesture (the bits
    /// of an f32, 0 to 1; -1: it does not play). Set after init.
    recorder_phase: ?*const std.atomic.Value(u32) = null,
    /// Where the recorders of layers B to D stand (WP-499).
    layer_recorder_phases: ?[param_mod.LAYER_COUNT - 1]*const std.atomic.Value(u32) = null,
    /// The tempo in effect in the engine (the bits of an f32, beats a
    /// minute; below zero: it is the host's). Set after init.
    tempo_shown: ?*const std.atomic.Value(u32) = null,
    /// The oscillators of the note played last, for the UI's three scopes (#540).
    /// Read by the metering thread alone (it is the scopes' one reader).
    osc_scope: ?*osc_scope_mod.OscScope = null,
    /// The token a client has to bring (#536). Null: nobody is let in.
    token: ?*const ws_auth.Token = null,
    /// Origins of browser pages taken besides the UI's own (--ws-allow-origin).
    allowed_origins: []const []const u8 = &.{},
    /// What the audio callback measures (main.zig's monitors), for the CPU
    /// display (#540): the frames of its last block, its longest block since
    /// the start, the underruns of the device. Null: not known (tests).
    block_frames: ?*const std.atomic.Value(u32) = null,
    /// The callback's own time (MIDI, rendering, the monitor's copy), beside
    /// the whole period in cb_ns: what of the period is rendering and
    /// what the device's conversion and write. Null, 0, where nobody sets it.
    render_ns: ?*const std.atomic.Value(u64) = null,
    block_max_ns: ?*const std.atomic.Value(u64) = null,
    device_xruns: ?*const std.atomic.Value(u32) = null,
    /// What the audio thread reports going wrong (a block with NaN in it):
    /// read here, logged and sent to every client.
    audio_errors: ?*error_queue_mod.ErrorQueue = null,
    audio_error_digest: error_queue_mod.Digest = .{},
    /// The grains of the newest note (#540); the metering thread is its one reader.
    grain_scope: ?*grain_scope_mod.GrainScope = null,
    /// The last picture taken, sent again until the next is ready.
    grains_shown: [grain_scope_mod.MAX_GRAINS]grain_scope_mod.Grain = undefined,
    grains_shown_count: u32 = 0,
    /// The pitch of the audio input (#535); the metering thread reads it.
    input_pitch: ?*const input_pitch_mod.InputPitch = null,
    input_pitch_pusher: ws_input_pitch.Pusher = .{},
    /// The MIDI clock that comes into the standalone; null in a plugin,
    /// where the host's transport is the clock.
    clock: ?ws_clock.Source = null,
    clock_pusher: ws_clock.Pusher = .{},

    const Conn = ws.server.Conn;

    const ClientSlot = struct {
        conn: ?*Conn = null,
        /// In the list, but the answer to its handshake is still to be written: no frame may go out before it.
        unanswered: bool = false,
        /// A descriptor of its own for the client's socket. The library closes the socket first and tells the list
        /// after that; its number may belong to the next client by then, and a frame, or the shutdown of one that
        /// takes no data, went to that one. This number is the list's until the client has left it.
        fd: std.posix.fd_t = NO_FD,
        /// It asked for the pictures between the metering frames.
        live: bool = false,

        const NO_FD: std.posix.fd_t = -1;
        const ON_LINUX = @import("builtin").os.tag == .linux;

        fn enter(conn: *Conn) !ClientSlot {
            if (comptime !ON_LINUX) return .{ .conn = conn, .unanswered = true };
            const F_DUPFD_CLOEXEC = 1030; // linux/fcntl.h; std.posix.F has no name for it
            const fd = try std.posix.fcntl(conn.stream.handle, F_DUPFD_CLOEXEC, 0);
            return .{ .conn = conn, .unanswered = true, .fd = @intCast(fd) };
        }

        fn leave(slot: *ClientSlot) void {
            if (slot.fd != NO_FD) std.posix.close(slot.fd);
            slot.* = .{};
        }
    };

    pub fn init(
        param_state: *ParamState,
        midi_learn: *midi_learn_mod.MidiLearn,
        metering: MeteringSource,
        inject_midi_fn: *const fn (*const [3]u8) void,
        waveform_buf: *const [512]f32,
        fft_buf: *const [512]f32,
        metering_seq: *std.atomic.Value(u64),
        active_notes: *const [16]u8,
        audio_period_us: *std.atomic.Value(u32),
        last_cc_num: *std.atomic.Value(u8),
        last_cc_val: *std.atomic.Value(u8),
        last_cc_channel: *std.atomic.Value(u8),
        last_cc_seq: *std.atomic.Value(u32),
    ) WsApp {
        return .{
            .param_state = param_state,
            .scene_manager = null, // wird via set_scene_manager() nach Init gesetzt
            .push_queue = .{},
            .midi_learn = midi_learn,
            .metering = metering,
            .inject_midi_fn = inject_midi_fn,
            .running = std.atomic.Value(bool).init(false),
            .clients = [_]ClientSlot{.{}} ** MAX_CLIENTS,
            .client_count = std.atomic.Value(u32).init(0),
            .mutex = .{},
            .waveform_buf = waveform_buf,
            .fft_buf = fft_buf,
            .metering_seq = metering_seq,
            .active_notes = active_notes,
            .audio_period_us = audio_period_us,
            .last_cc_num = last_cc_num,
            .last_cc_val = last_cc_val,
            .last_cc_channel = last_cc_channel,
            .last_cc_seq = last_cc_seq,
        };
    }

    /// MIDI stamped with the time it came at (the standalone's audio callback places it by that).
    pub fn set_inject_midi_at_ns(self: *WsApp, f: *const fn (*const [3]u8, i64) void) void {
        self.inject_midi_at_ns = f;
    }

    pub fn set_inject_midi_plan(self: *WsApp, f: *const fn (*const [3]u8, i64, u32, u32) bool) void {
        self.inject_midi_plan = f;
    }

    /// The engine's MSEG shapes and the positions it shows (#540).
    pub fn set_mod_shapes(self: *WsApp, store: *mod_shapes_mod.ShapeStore, shown: *const [mod_shapes_mod.LAYERS][mod_shapes_mod.COUNT]std.atomic.Value(u32)) void {
        self.mod_shapes = store;
        self.mod_shown = shown;
    }

    // ── The history (#535, engine/undo.zig) ──

    /// Everything a step of the history can hold, as it stands: the
    /// parameters of every layer, the MSEG shapes, the patterns, the tuning,
    /// the files of the sample engines (a preset brings its own: root, start
    /// and loop came back over the preset's file) and the scenes (undone, the
    /// morph went on with those of the preset).
    const Whole = struct {
        snaps: [param_mod.LAYER_COUNT]param_mod.ParamSnapshot,
        shapes: mod_shapes_mod.Shapes,
        patterns: seq_patterns_mod.Patterns,
        tuning: microtuning_mod.Definition,
        samples: sample_paths_mod.Paths,
        scenes: [param_mod.LAYER_COUNT]scenes_mod.Kept,
    };

    /// The morphs stand still: the parameters and what each morph knows of
    /// them belong together.
    fn holdScenes(self: *WsApp) void {
        for (0..param_mod.LAYER_COUNT) |l| if (self.scenesOf(l)) |sm| sm.mutex.lock();
    }

    fn releaseScenes(self: *WsApp) void {
        for (0..param_mod.LAYER_COUNT) |l| if (self.scenesOf(l)) |sm| sm.mutex.unlock();
    }

    /// The state before a change of the whole (on the heap: some 200 KB).
    /// Null when there is no memory for it (then the change is no step).
    fn captureWhole(self: *WsApp) ?*Whole {
        const w = std.heap.page_allocator.create(Whole) catch return null;
        {
            self.holdScenes();
            defer self.releaseScenes();
            for (0..param_mod.LAYER_COUNT) |l| {
                if (self.stateOf(l)) |state| state.copy_latest(&w.snaps[l]) else w.snaps[l] = param_mod.ParamSnapshot.init_defaults_of(l);
                w.scenes[l] = if (self.scenesOf(l)) |sm| sm.kept() else .{};
            }
        }
        for (0..mod_shapes_mod.LAYERS) |l| for (0..mod_shapes_mod.COUNT) |k| {
            w.shapes[l][k] = if (self.mod_shapes) |store| store.get(l, k).? else .{};
        };
        for (0..seq_patterns_mod.LAYERS) |l| for (0..seq_patterns_mod.PATTERNS) |k| {
            w.patterns[l][k] = if (self.seq_patterns) |store| store.get(l, k).? else std.mem.zeroes(@TypeOf(w.patterns[l][k]));
        };
        if (self.tuning) |store| store.get(&w.tuning) else w.tuning = .{};
        w.samples = if (self.sample_loader) |l| l.paths.snapshot() else [_][sample_paths_mod.OSCS]sample_paths_mod.Path{[_]sample_paths_mod.Path{.{}} ** sample_paths_mod.OSCS} ** sample_paths_mod.LAYERS;
        return w;
    }

    /// The step of a change of the whole: what differs from `before` now
    /// (`before` is freed).
    fn recordWhole(self: *WsApp, kind: undo_mod.Kind, label: []const u8, before: *Whole) void {
        defer std.heap.page_allocator.destroy(before);
        const after = self.captureWhole() orelse return;
        defer std.heap.page_allocator.destroy(after);
        const alloc = self.history.allocator;
        var step = undo_mod.Step{ .kind = kind };
        step.set_label(label);
        var b: [param_mod.LAYER_COUNT]*const param_mod.ParamSnapshot = undefined;
        var a: [param_mod.LAYER_COUNT]*const param_mod.ParamSnapshot = undefined;
        for (0..param_mod.LAYER_COUNT) |l| {
            b[l] = &before.snaps[l];
            a[l] = &after.snaps[l];
        }
        undo_mod.diff_params(&step, alloc, &b, &a) catch return step.deinit(alloc);
        for (0..mod_shapes_mod.LAYERS) |l| for (0..mod_shapes_mod.COUNT) |k| {
            const x = &before.shapes[l][k];
            const y = &after.shapes[l][k];
            if (!mseg_mod.Shape.eql(x, y)) step.add_object(alloc, .mseg, @intCast(l), @intCast(k), std.mem.asBytes(x), std.mem.asBytes(y)) catch return step.deinit(alloc);
        };
        for (0..seq_patterns_mod.LAYERS) |l| for (0..seq_patterns_mod.PATTERNS) |k| {
            const x = std.mem.asBytes(&before.patterns[l][k]);
            const y = std.mem.asBytes(&after.patterns[l][k]);
            if (!std.mem.eql(u8, x, y)) step.add_object(alloc, .pattern, @intCast(l), @intCast(k), x, y) catch return step.deinit(alloc);
        };
        if (!microtuning_mod.same(&before.tuning, &after.tuning))
            step.add_object(alloc, .tuning, 0, 0, std.mem.asBytes(&before.tuning), std.mem.asBytes(&after.tuning)) catch return step.deinit(alloc);
        for (&before.samples, &after.samples, 0..) |*was, *is, l| for (was, is, 0..) |*x, *y, o| {
            if (!std.mem.eql(u8, x.text(), y.text())) step.add_object(alloc, .sample, @intCast(l), @intCast(o), x.text(), y.text()) catch return step.deinit(alloc);
        };
        // A tuning changes none of it.
        if (kind != .tuning) for (&before.scenes, &after.scenes, 0..) |*x, *y, l| {
            if (!scenes_mod.Kept.same(x, y)) step.add_object(alloc, .scenes, @intCast(l), 0, std.mem.asBytes(x), std.mem.asBytes(y)) catch return step.deinit(alloc);
        };
        self.history.commit(&step);
    }

    /// Where undo and redo put the values back: the ways a client sets them,
    /// and every client hears of them (as values no client set).
    fn undoTarget(self: *WsApp) undo_mod.Target {
        return .{ .ctx = self, .set_param = undoSetParam, .set_object = undoSetObject, .hold = undoHold };
    }

    fn undoHold(ctx: *anyopaque, held: bool) void {
        const self: *WsApp = @ptrCast(@alignCast(ctx));
        if (held) self.holdScenes() else self.releaseScenes();
    }

    fn undoSetParam(ctx: *anyopaque, layer: u8, id: u16, value: f64, morphs: ?bool) void {
        const self: *WsApp = @ptrCast(@alignCast(ctx));
        const state = self.stateOf(layer) orelse return;
        state.set_param(@enumFromInt(id), value);
        if (morphs) |its| if (self.scenesOf(layer)) |sm| sm.put_back(@enumFromInt(id), value, its);
        self.echoes.note_held(state, layer, id);
    }

    fn undoSetObject(ctx: *anyopaque, kind: undo_mod.ObjectKind, layer: u8, idx: u8, bytes: []const u8) void {
        const self: *WsApp = @ptrCast(@alignCast(ctx));
        switch (kind) {
            .mseg => if (self.mod_shapes) |store| {
                var shape: mseg_mod.Shape = undefined;
                if (bytes.len != @sizeOf(mseg_mod.Shape)) return;
                @memcpy(std.mem.asBytes(&shape), bytes);
                _ = store.set(layer, idx, shape);
            },
            .pattern => if (self.seq_patterns) |store| {
                var pattern = store.get(0, 0).?;
                if (bytes.len != @sizeOf(@TypeOf(pattern))) return;
                @memcpy(std.mem.asBytes(&pattern), bytes);
                _ = store.set(layer, idx, pattern);
            },
            .tuning => if (self.tuning) |store| {
                var def: microtuning_mod.Definition = undefined;
                if (bytes.len != @sizeOf(microtuning_mod.Definition)) return;
                @memcpy(std.mem.asBytes(&def), bytes);
                store.set(&def);
            },
            .sample => if (self.sample_loader) |l| l.restore(l.ctx, layer, idx, bytes),
            .scenes => if (self.scenesOf(layer)) |sm| {
                var kept: scenes_mod.Kept = undefined;
                if (bytes.len != @sizeOf(scenes_mod.Kept)) return;
                @memcpy(std.mem.asBytes(&kept), bytes);
                const state = self.stateOf(layer) orelse return;
                sm.keep(&kept, state);
                self.echoSceneValues(layer, state);
                self.emit_scene_state(sm);
            },
        }
    }

    fn handleUndo(self: *WsApp, undo: bool, buf: []u8) usize {
        const did = if (undo) self.history.undo(self.undoTarget()) else self.history.redo(self.undoTarget());
        if (!did) return writeError(buf, if (undo) "undo: nothing to undo" else "redo: nothing to redo");
        return writeOk(buf, if (undo) "undo" else "redo");
    }

    /// `undo_state`, to client `to` (to all when there is none).
    fn sendUndoStateTo(self: *WsApp, to: ?*const anyopaque) void {
        var msg: [1024]u8 = undefined;
        const len = undo_mod.format_status(self.history.status(), &msg);
        if (len > 0) self.sendTextTo(to, msg[0..len]);
    }

    /// The engine's tuning (#535).
    pub fn set_tuning(self: *WsApp, store: *microtuning_mod.TuningStore) void {
        self.tuning = store;
    }

    /// tuning_load / tuning_off: the reply; a mapping's root and reference go to every client.
    fn handleTuning(self: *WsApp, data: []const u8, buf: []u8) usize {
        const store = self.tuning orelse return writeError(buf, "no tuning here");
        const before = self.captureWhole();
        const out = ws_tuning.command(store, self.param_state, data, buf);
        // A tuning loaded or turned off is one step, with what a mapping set (#535).
        if (before) |b| {
            var def: microtuning_mod.Definition = undefined;
            store.get(&def);
            self.recordWhole(.tuning, if (def.active) def.name_str() else "12-TET", b);
        }
        if (out.set_reference) |values| {
            var msg: [256]u8 = undefined;
            const len = ws_tuning.format_reference_values(values, &msg);
            if (len > 0) self.broadcastTextToAll(msg[0..len]);
        }
        return out.reply_len;
    }

    /// The tuning as it stands, to client `to` (to all when there is none).
    fn sendTuningTo(self: *WsApp, to: ?*const anyopaque) void {
        const store = self.tuning orelse return;
        const msg = std.heap.page_allocator.alloc(u8, ws_tuning.STATE_ROOM) catch return;
        defer std.heap.page_allocator.free(msg);
        const len = ws_tuning.format_current(store, self.param_state, msg);
        if (len > 0) self.sendTextTo(to, msg[0..len]);
    }

    /// The engine's sequencer patterns and the steps it shows (#540).
    pub fn set_seq_patterns(self: *WsApp, store: *seq_patterns_mod.PatternStore, shown: *const [seq_patterns_mod.LAYERS]std.atomic.Value(u32)) void {
        self.seq_patterns = store;
        self.seq_shown = shown;
    }

    /// seq_set / seq_get: answered with the pattern as it plays.
    fn handleSeq(self: *WsApp, set: bool, data: []const u8, buf: []u8, from: ?*const anyopaque) usize {
        const store = self.seq_patterns orelse return writeError(buf, "no sequencer here");
        var layer: usize = 0;
        var idx: usize = 0;
        const pattern = if (set) blk: {
            const asked = ws_shapes.parse_seq_set(data, &layer, &idx) catch |err| return writeError(buf, if (err == error.TooManyPoints) "more than 64 steps or 256 locks" else "invalid seq_set");
            const before = store.get(layer, idx) orelse return writeError(buf, "no such layer or pattern");
            const after = store.set(layer, idx, asked) orelse return writeError(buf, "no such layer or pattern");
            // A step of the history (#535); compared as the pusher does.
            if (!std.mem.eql(u8, std.mem.asBytes(&before), std.mem.asBytes(&after)))
                self.history.object(from, .pattern, @intCast(layer), @intCast(idx), std.mem.asBytes(&before), std.mem.asBytes(&after), nowMs());
            break :blk after;
        } else blk: {
            ws_shapes.parse_seq_get(data, &layer, &idx) catch return writeError(buf, "invalid seq_get");
            break :blk store.get(layer, idx) orelse return writeError(buf, "no such layer or pattern");
        };
        return ws_shapes.format_seq_state(buf, layer, idx, &pattern);
    }

    /// mseg_set / mseg_get: answered with the shape as it plays.
    fn handleMseg(self: *WsApp, set: bool, data: []const u8, buf: []u8, from: ?*const anyopaque) usize {
        const store = self.mod_shapes orelse return writeError(buf, "no MSEG shapes here");
        var layer: usize = 0;
        var idx: usize = 0;
        const shape = if (set) blk: {
            const asked = ws_shapes.parse_set(data, &layer, &idx) catch |err| return writeError(buf, if (err == error.TooManyPoints) "more than 64 points" else "invalid mseg_set");
            const before = store.get(layer, idx) orelse return writeError(buf, "no such layer or MSEG");
            const after = store.set(layer, idx, asked) orelse return writeError(buf, "no such layer or MSEG");
            if (!mseg_mod.Shape.eql(&before, &after))
                self.history.object(from, .mseg, @intCast(layer), @intCast(idx), std.mem.asBytes(&before), std.mem.asBytes(&after), nowMs());
            break :blk after;
        } else blk: {
            ws_shapes.parse_get(data, &layer, &idx) catch return writeError(buf, "invalid mseg_get");
            break :blk store.get(layer, idx) orelse return writeError(buf, "no such layer or MSEG");
        };
        return ws_shapes.format_state(buf, layer, idx, &shape);
    }

    /// The scenes of every layer, A first.
    pub fn set_scene_managers(self: *WsApp, managers: [param_mod.LAYER_COUNT]*scenes_mod.SceneManager) void {
        self.scene_manager = managers[0];
        self.layer_scenes = managers;
    }

    /// The scenes of a layer, if this server has them.
    fn scenesOf(self: *WsApp, layer: usize) ?*scenes_mod.SceneManager {
        if (layer == 0) return self.scene_manager;
        const managers = self.layer_scenes orelse return null;
        return managers[layer];
    }

    pub fn set_layer_states(self: *WsApp, states: [param_mod.LAYER_COUNT]*ParamState) void {
        self.layer_states = states;
    }

    /// The parameters of a layer, if this server has them.
    fn stateOf(self: *WsApp, layer: usize) ?*ParamState {
        if (layer == 0) return self.param_state;
        const states = self.layer_states orelse return null;
        return states[layer];
    }

    /// What parameter `id` of `layer` holds now, to every client (as a value
    /// no client set).
    pub fn tellHeld(self: *WsApp, layer: usize, id: usize) void {
        if (self.stateOf(layer)) |state| self.echoes.note_held(state, layer, id);
    }

    /// WP-193: Nach WsApp-Init + Engine-Init den Scene-Manager-Pointer setzen.
    /// Muss VOR dem ersten Scene-Command gesetzt sein.
    pub fn set_scene_manager(self: *WsApp, sm: *scenes_mod.SceneManager) void {
        self.scene_manager = sm;
    }

    pub fn set_layer_recorder_phases(self: *WsApp, phases: [param_mod.LAYER_COUNT - 1]*const std.atomic.Value(u32)) void {
        self.layer_recorder_phases = phases;
    }

    pub fn set_recorder_phase(self: *WsApp, phase: *const std.atomic.Value(u32)) void {
        self.recorder_phase = phase;
    }

    pub fn set_tempo_shown(self: *WsApp, tempo: *const std.atomic.Value(u32)) void {
        self.tempo_shown = tempo;
    }

    pub fn set_osc_scope(self: *WsApp, scope: *osc_scope_mod.OscScope) void {
        self.osc_scope = scope;
    }

    /// Where the views of the three oscillators begin in a metering frame.
    pub const METERING_OSC_SCOPES_AT: usize = 4160;
    /// Where what the audio callback measured begins (#540): eight u32, see
    /// formatMeteringBinary.
    pub const METERING_RUNTIME_AT: usize = METERING_OSC_SCOPES_AT + osc_scope_mod.OSC_COUNT * osc_scope_mod.POINTS * 4;
    pub const METERING_RUNTIME_WORDS: usize = 8;
    /// Where the grains of the grain cloud begin (#540): their count (u32),
    /// then MAX_GRAINS of position, octaves, pan, level (f32 each).
    pub const METERING_GRAINS_AT: usize = METERING_RUNTIME_AT + METERING_RUNTIME_WORDS * 4;
    /// Where the stereo image begins: the correlation of the channels
    /// and the side against mid in dB (f32 each); NaN in silence
    /// or an engine that does not measure it.
    pub const METERING_STEREO_AT: usize = METERING_GRAINS_AT + 4 + grain_scope_mod.MAX_GRAINS * @sizeOf(grain_scope_mod.Grain);
    /// A metering frame in bytes (see formatMeteringBinary). A field is only
    /// ever added at the end: a reader takes the fields the length covers.
    pub const METERING_FRAME_SIZE: usize = METERING_STEREO_AT + 2 * 4;
    /// Flags of a metering frame: the tempo is the host's (the tempo parameter does nothing).
    pub const METERING_TEMPO_FROM_HOST: u32 = 1;

    /// A write to a client that has stopped reading gives up after this time.
    pub const CLIENT_SEND_TIMEOUT_MS: u32 = 500;
    /// A client with more than this many unsent bytes in its socket gets no
    /// metering frame (four frames, 200 ms behind). Metering is a stream of
    /// snapshots: the next frame replaces the missed one. Scripts that only
    /// send commands read their socket every few seconds; queueing 83 kB per
    /// second for them filled the socket and then blocked the metering
    /// thread, and with it the relay of test commands.
    pub const METERING_BACKLOG_LIMIT: usize = 4 * METERING_FRAME_SIZE;

    /// The same for the pictures between the frames: with two unread it is
    /// behind, and the next it gets is the newest.
    pub const LIVE_BACKLOG_LIMIT: usize = 2 * live_picture.SIZE;

    /// What the small scopes show, between two frames: the views of the
    /// three oscillators, the count of the grains (u32) and MAX_GRAINS of
    /// them, as they stand in a frame. Shorter than live_picture.SIZE, and
    /// so than any metering frame.
    pub const SMALL_SCOPES_SIZE: usize = osc_scope_mod.OSC_COUNT * osc_scope_mod.POINTS * 4 + 4 + GRAIN_BYTES;
    const GRAIN_BYTES: usize = grain_scope_mod.MAX_GRAINS * @sizeOf(grain_scope_mod.Grain);

    /// Bytes the kernel still holds for this client, null if unknown.
    fn unsentBytes(fd: std.posix.fd_t) ?usize {
        if (@import("builtin").os.tag != .linux) return null;
        var queued: c_int = 0;
        const SIOCOUTQ: u32 = 0x5411;
        const rc = std.os.linux.ioctl(fd, SIOCOUTQ, @intFromPtr(&queued));
        if (std.os.linux.E.init(rc) != .SUCCESS or queued < 0) return null;
        return @intCast(queued);
    }

    /// Opcode of a WebSocket data frame.
    const FrameKind = enum(u8) { text = 0x1, binary = 0x2 };

    /// Header of an unfragmented, unmasked frame as a server sends it.
    fn frameHeader(buf: *[10]u8, kind: FrameKind, len: usize) []const u8 {
        buf[0] = 0x80 | @intFromEnum(kind);
        if (len < 126) {
            buf[1] = @intCast(len);
            return buf[0..2];
        }
        if (len <= std.math.maxInt(u16)) {
            buf[1] = 126;
            std.mem.writeInt(u16, buf[2..4], @intCast(len), .big);
            return buf[0..4];
        }
        buf[1] = 127;
        std.mem.writeInt(u64, buf[2..10], len, .big);
        return buf[0..10];
    }

    const SendError = error{ Closed, NotASocket, Timeout, Failed };

    /// All of `bytes` with send(2). Raw system call: the wrappers of the
    /// standard library treat "not a socket" as unreachable.
    fn sendAll(fd: std.posix.fd_t, bytes: []const u8) SendError!void {
        const linux = std.os.linux;
        var sent: usize = 0;
        while (sent < bytes.len) {
            const rc = linux.sendto(fd, bytes[sent..].ptr, bytes.len - sent, linux.MSG.NOSIGNAL, null, 0);
            switch (linux.E.init(rc)) {
                .SUCCESS => sent += rc,
                .INTR => {},
                .AGAIN => return error.Timeout,
                .NOTSOCK, .BADF => return error.NotASocket,
                else => return error.Failed,
            }
        }
    }

    /// Send one frame to a client.
    ///
    /// The frame goes out with send(2) instead of the write(2) of the
    /// library, because send fails on anything that is not a socket. A
    /// descriptor number is reused as soon as it is closed: when a broadcast
    /// wrote to a connection whose socket had just been closed, the 20
    /// metering frames per second went into whatever file had been opened
    /// next. That was the capture of the test suites (every recording 21 %
    /// too long, a frame of 4140 bytes inserted every 50 ms); it could have
    /// been a preset.
    fn sendFrame(conn: *Conn, fd: std.posix.fd_t, kind: FrameKind, data: []const u8) SendError!void {
        if (comptime @import("builtin").os.tag != .linux) {
            if (conn.isClosed()) return error.Closed;
            (switch (kind) {
                .text => conn.writeText(data),
                .binary => conn.writeBin(data),
            }) catch return error.Failed;
            return;
        }
        var header_buf: [10]u8 = undefined;
        const header = frameHeader(&header_buf, kind, data.len);
        // The lock of the library for this connection: its own writes
        // (answers to commands, pongs) must not interleave with this frame.
        conn.lock.lock();
        defer conn.lock.unlock();
        if (conn.isClosed()) return error.Closed;
        try sendAll(fd, header);
        try sendAll(fd, data);
    }

    /// Broadcast one frame to the client in `slot`; the caller holds the
    /// mutex of the list.
    ///
    /// The library switches the client sockets to blocking, and a broadcast
    /// goes to the clients one after the other: a client that no longer reads
    /// (a send-only connection of a test script, a hung UI) would hold up the
    /// metering thread and the relay of test commands for all the others.
    /// With the send timeout set in addClient its write fails instead. The
    /// frame may be half written by then, so the client is dropped; it can
    /// connect again.
    ///
    /// Dropping means: out of the list first, then shut the socket down. The
    /// socket is not closed here. Its reader thread is blocked in read(2) and
    /// does not notice a close from another thread, so the entry would stay
    /// in the list while the descriptor number goes to the next file that is
    /// opened. The shutdown wakes the reader, and the reader closes the
    /// socket where the library expects it. It goes to the descriptor of the
    /// list, which no other socket can have got meanwhile.
    fn sendOrDrop(client_count: *std.atomic.Value(u32), slot: *ClientSlot, kind: FrameKind, data: []const u8) void {
        const conn = slot.conn orelse return;
        if (slot.unanswered) return;
        sendFrame(conn, slot.fd, kind, data) catch |err| {
            defer slot.leave();
            _ = client_count.fetchSub(1, .release);
            if (err == error.Closed or conn.isClosed()) return;
            log.warn("client does not take data ({s}), dropping it", .{@errorName(err)});
            if (comptime ClientSlot.ON_LINUX) _ = std.os.linux.shutdown(slot.fd, std.os.linux.SHUT.RDWR);
        };
    }

    /// Take a connection into the list. False when the list is full; the
    /// caller then rejects the handshake and the library closes the socket.
    pub fn addClient(self: *WsApp, conn: *Conn) bool {
        const send_timeout = std.posix.timeval{ .sec = 0, .usec = @as(i64, CLIENT_SEND_TIMEOUT_MS) * 1000 };
        std.posix.setsockopt(conn.stream.handle, std.posix.SOL.SOCKET, std.posix.SO.SNDTIMEO, std.mem.asBytes(&send_timeout)) catch |err| {
            log.warn("could not set the send timeout of a client: {s}", .{@errorName(err)});
        };
        self.mutex.lock();
        defer self.mutex.unlock();
        for (&self.clients) |*slot| {
            if (slot.conn == null) {
                slot.* = ClientSlot.enter(conn) catch |err| {
                    log.warn("no descriptor for another client ({s}), rejecting connection", .{@errorName(err)});
                    return false;
                };
                _ = self.client_count.fetchAdd(1, .release);
                log.info("client connected ({d} total)", .{self.client_count.load(.acquire)});
                return true;
            }
        }
        log.warn("max clients reached ({d}), rejecting connection", .{MAX_CLIENTS});
        return false;
    }

    /// The answer to the handshake of `conn` is written: from now on it gets what goes to all.
    ///
    /// The list takes a client before that answer, because a full list has to refuse the handshake. A metering frame
    /// sent in between arrived in front of the HTTP answer, and a browser gives such a connection up.
    fn clientAnswered(self: *WsApp, conn: *Conn) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        for (&self.clients) |*slot| {
            if (slot.conn != conn) continue;
            slot.unanswered = false;
            // What was loaded before this window was open.
            const told = self.host_load orelse continue;
            var buf: [CURRENT_ROOM]u8 = undefined;
            const current = told.copy(&buf);
            if (current.len > 0) sendOrDrop(&self.client_count, slot, .text, current);
        }
    }

    pub fn removeClient(self: *WsApp, conn: *Conn) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        // What it had open in the history is a step, also when a send that failed has taken it off the list before.
        self.history.forget(conn);
        for (&self.clients) |*slot| {
            if (slot.conn == conn) {
                slot.leave();
                _ = self.client_count.fetchSub(1, .release);
                log.info("client disconnected ({d} remaining)", .{self.client_count.load(.acquire)});
                return;
            }
        }
    }

    /// Process an incoming message from a client. Returns response length in buf.
    /// Binary frames ≤3 bytes are treated as raw MIDI (zero-overhead forwarding).
    /// Text frames (starting with '{') are parsed as JSON commands.
    fn handleAudioInFile(self: *WsApp, cmd: WsCommand, buf: []u8) usize {
        self.files_loading.lock();
        defer self.files_loading.unlock();
        const len = audioInFileReply(self.audio_in, self.sample_rate, cmd, buf);
        if (std.mem.indexOf(u8, buf[0..len], "\"ok\":true") != null) {
            {
                self.files_shown.lock();
                defer self.files_shown.unlock();
                self.audio_in_shown.note(cmd.path);
            }
            self.sendAudioInState(null);
        }
        return len;
    }

    pub fn processCommand(self: *WsApp, data: []const u8, buf: []u8) usize {
        return self.processCommandFrom(null, data, buf);
    }

    /// A MIDI message from a client: to the instance's queue in a plugin,
    /// else to the engine's soft MIDI.
    fn injectMidi(self: *WsApp, bytes: *const [3]u8) void {
        if (self.plugin) |hooks| return hooks.midi(hooks.ctx, bytes);
        self.inject_midi_fn(bytes);
    }

    /// `processCommandFrom`, and the plugin told that a client may have set something.
    pub fn processAndTell(self: *WsApp, from: ?*const anyopaque, data: []const u8, buf: []u8) usize {
        const len = self.processCommandFrom(from, data, buf);
        if (self.plugin) |hooks| hooks.changed(hooks.ctx);
        return len;
    }

    /// `processCommand` for a message of client `from`: what it sets goes
    /// to the other clients (#537).
    pub fn processCommandFrom(self: *WsApp, from: ?*const anyopaque, data: []const u8, buf: []u8) usize {
        // Raw binary MIDI: 1-3 bytes, first byte has high bit set (status byte)
        if (data.len >= 1 and data.len <= 3 and data[0] & 0x80 != 0 and data[0] != '{') {
            var midi3: [3]u8 = .{ data[0], 0, 0 };
            if (data.len >= 2) midi3[1] = data[1];
            if (data.len >= 3) midi3[2] = data[2];
            // A MIDI clock from a client (the forwarder, a tool) as from the
            // device: with the time it came at.
            if (self.clock) |clock| if (data[0] >= 0xF2) clock.clients.offer_shared(data, midi_timing.nowNs());
            self.injectMidi(&midi3);
            return 0; // no response for binary MIDI (minimal latency)
        }

        // Zero-heap JSON parse via FixedBufferAllocator
        var fba_buf: [4096]u8 = undefined;
        var fba = std.heap.FixedBufferAllocator.init(&fba_buf);

        const parsed = std.json.parseFromSlice(
            WsCommand,
            fba.allocator(),
            data,
            .{ .ignore_unknown_fields = true },
        ) catch {
            return writeError(buf, "invalid JSON");
        };
        const cmd = parsed.value;
        const len = self.dispatch(cmd, from, data, buf);
        // A change the host keeps only in its state (#535): it is told, to
        // mark its project modified (a parameter's change it learns itself).
        if (self.plugin) |hooks| {
            if (effect_of(cmd.cmd) == .state and len > 0 and std.mem.indexOf(u8, buf[0..len], "\"ok\":false") == null)
                hooks.state_changed(hooks.ctx);
        }
        return len;
    }

    fn dispatch(self: *WsApp, cmd: WsCommand, from: ?*const anyopaque, data: []const u8, buf: []u8) usize {
        // Dispatch by command string
        if (std.mem.eql(u8, cmd.cmd, "set_param")) {
            return self.handleSetParam(cmd, buf, from);
        } else if (std.mem.eql(u8, cmd.cmd, "gesture")) {
            return self.handleGesture(cmd, buf);
        } else if (std.mem.eql(u8, cmd.cmd, "note_on")) {
            return self.handleNoteOn(cmd, buf);
        } else if (std.mem.eql(u8, cmd.cmd, "pitch_bend")) {
            const midi = pitch_bend_bytes(cmd.val orelse return writeError(buf, "pitch_bend requires 'val' (-1 to 1)")) orelse
                return writeError(buf, "pitch_bend: val must be -1 to 1");
            self.injectMidi(&midi);
            return writeOk(buf, "pitch_bend");
        } else if (std.mem.eql(u8, cmd.cmd, "mod_wheel")) {
            const midi = mod_wheel_bytes(cmd.val orelse return writeError(buf, "mod_wheel requires 'val' (0 to 1)")) orelse
                return writeError(buf, "mod_wheel: val must be 0 to 1");
            self.injectMidi(&midi[0]);
            self.injectMidi(&midi[1]);
            return writeOk(buf, "mod_wheel");
        } else if (std.mem.eql(u8, cmd.cmd, "control_change")) {
            // A controller as a MIDI device sends it: the sustain pedal
            // (64), reset all controllers (121) and the others (#533).
            const midi = control_change_bytes(cmd.cc, cmd.val) orelse
                return writeError(buf, "control_change requires 'cc' (0 to 127) and 'val' (0 to 127)");
            self.injectMidi(&midi);
            return writeOk(buf, "control_change");
        } else if (std.mem.eql(u8, cmd.cmd, "note_off")) {
            return self.handleNoteOff(cmd, buf);
        } else if (std.mem.eql(u8, cmd.cmd, "audio_in_file")) {
            return self.handleAudioInFile(cmd, buf);
        } else if (std.mem.eql(u8, cmd.cmd, "audio_in_state")) {
            self.sendAudioInState(from);
            return 0;
        } else if (std.mem.eql(u8, cmd.cmd, "sample_file")) {
            return self.handleSampleFile(cmd, buf, from);
        } else if (std.mem.eql(u8, cmd.cmd, "sample_state")) {
            self.sendSampleState(from);
            return 0;
        } else if (std.mem.eql(u8, cmd.cmd, "metering")) {
            return self.handleMetering(buf);
        } else if (std.mem.eql(u8, cmd.cmd, "set_buffer_periods")) {
            const periods_f = cmd.val orelse return writeError(buf, "set_buffer_periods requires 'val'");
            if (!(periods_f >= 0 and periods_f <= 64)) return writeError(buf, "buffer periods must be 0 (default) or 2..8");
            const control = self.period_control orelse return writeError(buf, HOSTS_BUFFER);
            return switch (control.ask_periods(control.ctx, @intFromFloat(periods_f))) {
                .asked => writeOk(buf, "set_buffer_periods"),
                .out_of_range => writeError(buf, "buffer periods must be 0 (default) or 2..8"),
                .not_ours => writeError(buf, "the device's buffer is the audio server's"),
            };
        } else if (std.mem.eql(u8, cmd.cmd, "rt_stats")) {
            return @import("rt_stats.zig").formatJson(buf);
        } else if (std.mem.eql(u8, cmd.cmd, "rt_stats_detail")) {
            // val > 0 switches the per-callback CPU time on; val is also the
            // outlier threshold in microseconds when it is above 1.
            const v = cmd.val orelse 0;
            @import("rt_stats.zig").detail.store(v > 0, .release);
            if (v > 1) @import("rt_stats.zig").outlier_threshold_ns.store(@intFromFloat(v * 1000.0), .release);
            return writeOk(buf, "rt_stats_detail");
        } else if (std.mem.eql(u8, cmd.cmd, "rt_stats_reset")) {
            @import("rt_stats.zig").reset();
            return writeOk(buf, "rt_stats_reset");
        } else if (std.mem.eql(u8, cmd.cmd, "set_metering")) {
            const enabled = if (cmd.val) |v| v > 0.5 else true;
            self.metering_enabled.store(enabled, .release);
            return writeOk(buf, if (enabled) "metering_on" else "metering_off");
        } else if (std.mem.eql(u8, cmd.cmd, "live_pictures")) {
            // A window that shows its scopes asks for sixty pictures a second (live_picture.zig).
            self.askLive(from, (cmd.val orelse 1) > 0.5);
            return writeOk(buf, "live_pictures");
        } else if (std.mem.eql(u8, cmd.cmd, "state")) {
            // The files of the sample engines go with the full state (#530).
            self.sendSampleState(from);
            return self.handleState(buf);
        } else if (std.mem.eql(u8, cmd.cmd, "engine_info")) {
            return self.handleEngineInfo(buf);
        } else if (std.mem.eql(u8, cmd.cmd, "ping")) {
            return self.handlePing(cmd, buf);
        } else if (std.mem.eql(u8, cmd.cmd, "set_buffer_size")) {
            return self.handleSetBufferSize(cmd, buf);
        } else if (std.mem.eql(u8, cmd.cmd, "record")) {
            return handleRecord(cmd, buf);
        } else if (std.mem.eql(u8, cmd.cmd, "midi_panic")) {
            return self.handleMidiPanic(buf);
        } else if (std.mem.eql(u8, cmd.cmd, "reset")) {
            return self.handleReset(buf, "reset");
        } else if (std.mem.eql(u8, cmd.cmd, "sync_params")) {
            // A UI that connects to a running engine asks for the values its
            // controls should show; without it they all stood at zero. The
            // answer is the asker's: sent to every client, each UI rebuilt
            // its sections on it, and a choice made in that moment went to
            // a control being replaced and was lost (#537, found at #531).
            // The others keep up through what clients set (ParamEchoes).
            self.sendParamValuesTo(from);
            // And what the scenes of every layer hold: the engine keeps them
            // while the UI comes and goes, and a UI loaded anew showed them
            // empty (#540 A8).
            self.emitAllSceneStates();
            // And the tuning (#535): name, degrees, the keys as they sound;
            // and what the history holds (a UI loaded anew shows its arrows).
            self.sendTuningTo(from);
            self.sendUndoStateTo(from);
            // And the files it plays: a window opened while one played took
            // the vocoders to hear the live input and the sample engines to
            // hold nothing.
            self.sendAudioInState(from);
            self.sendSampleState(from);
            return writeOk(buf, "sync_params");
        } else if (std.mem.eql(u8, cmd.cmd, "preset_load")) {
            return self.handlePresetLoad(cmd, buf);
        } else if (std.mem.eql(u8, cmd.cmd, "preset_save")) {
            return self.handlePresetSave(cmd, buf);
        } else if (std.mem.eql(u8, cmd.cmd, "preset_delete")) {
            return self.handlePresetDelete(cmd, buf);
        } else if (std.mem.eql(u8, cmd.cmd, "preset_list")) {
            self.sendPresetList(from);
            return 0;
        } else if (std.mem.eql(u8, cmd.cmd, "preset_upgrade")) {
            return self.handlePresetUpgrade(buf);
        } else if (std.mem.eql(u8, cmd.cmd, "midi_learn_start")) {
            return self.handleMidiLearnStart(cmd, buf);
        } else if (std.mem.eql(u8, cmd.cmd, "midi_learn_stop")) {
            return self.handleMidiLearnStop(buf);
        } else if (std.mem.eql(u8, cmd.cmd, "midi_map_set")) {
            return self.handleMidiMapSet(cmd, buf);
        } else if (std.mem.eql(u8, cmd.cmd, "midi_map_clear")) {
            return self.handleMidiMapClear(buf);
        } else if (std.mem.eql(u8, cmd.cmd, "midi_unmap")) {
            return self.handleMidiUnmap(cmd, buf);
        } else if (std.mem.eql(u8, cmd.cmd, "midi_map_get")) {
            return self.handleMidiMapGet(buf);
        } else if (std.mem.eql(u8, cmd.cmd, "notes_on") or std.mem.eql(u8, cmd.cmd, "notes_off")) {
            return self.handleNotes(std.mem.eql(u8, cmd.cmd, "notes_on"), cmd, data, buf);
        } else if (std.mem.eql(u8, cmd.cmd, "notes_plan")) {
            return self.handleNotesPlan(data, buf);
        } else if (std.mem.eql(u8, cmd.cmd, "mseg_set") or std.mem.eql(u8, cmd.cmd, "mseg_get")) {
            return self.handleMseg(std.mem.eql(u8, cmd.cmd, "mseg_set"), data, buf, from);
        } else if (std.mem.eql(u8, cmd.cmd, "seq_set") or std.mem.eql(u8, cmd.cmd, "seq_get")) {
            return self.handleSeq(std.mem.eql(u8, cmd.cmd, "seq_set"), data, buf, from);
        } else if (std.mem.eql(u8, cmd.cmd, "ui_test") or std.mem.eql(u8, cmd.cmd, "ui_test_result")) {
            // Broadcast passthrough: forward to all connected clients (not processed by engine)
            return 0; // Response handled by broadcastText in clientMessage
        } else if (std.mem.eql(u8, cmd.cmd, "tuning_load") or std.mem.eql(u8, cmd.cmd, "tuning_off")) {
            return self.handleTuning(data, buf);
        } else if (std.mem.eql(u8, cmd.cmd, "clock_get")) {
            return ws_clock.format_state(self.clock, midi_timing.nowNs(), buf);
        } else if (std.mem.eql(u8, cmd.cmd, "tuning_get")) {
            self.sendTuningTo(from);
            return 0;
        } else if (std.mem.eql(u8, cmd.cmd, "undo") or std.mem.eql(u8, cmd.cmd, "redo")) {
            return self.handleUndo(std.mem.eql(u8, cmd.cmd, "undo"), buf);
        } else if (std.mem.eql(u8, cmd.cmd, "undo_gesture")) {
            // A client takes a control (val 1) or lets it go (0): what it
            // changes in between is one step of the history (#535).
            self.history.gesture(from, (cmd.val orelse 0.0) >= 0.5, nowMs());
            return writeOk(buf, "undo_gesture");
        } else if (std.mem.eql(u8, cmd.cmd, "undo_get")) {
            self.sendUndoStateTo(from);
            return 0;
        } else if (std.mem.eql(u8, cmd.cmd, "scene_save")) {
            return self.handleSceneSave(cmd, buf);
        } else if (std.mem.eql(u8, cmd.cmd, "scene_recall")) {
            return self.handleSceneRecall(cmd, buf);
        } else {
            return writeError(buf, "unknown command");
        }
    }

    /// The layer a scene command names (`layer`, A when it names none), its
    /// scenes and its parameters.
    fn sceneTarget(self: *WsApp, cmd: WsCommand) ?struct { sm: *scenes_mod.SceneManager, state: *ParamState } {
        const layer = cmd.layer orelse 0;
        if (layer >= param_mod.LAYER_COUNT) return null;
        return .{ .sm = self.scenesOf(layer) orelse return null, .state = self.stateOf(layer) orelse return null };
    }

    fn handleSceneSave(self: *WsApp, cmd: WsCommand, buf: []u8) usize {
        const target = self.sceneTarget(cmd) orelse return writeError(buf, "scene_manager not initialized");
        const idx_raw = cmd.idx orelse return writeError(buf, "scene_save requires 'idx'");
        if (idx_raw >= 4) return writeError(buf, "idx must be 0-3");
        const idx: u2 = @intCast(idx_raw);
        target.sm.save_scene(idx, target.state);
        // scene_state-Event erzeugen und in Push-Queue legen (wird im Metering-Loop gesendet).
        self.emit_scene_state(target.sm);
        return writeOk(buf, "scene_saved");
    }

    fn handleSceneRecall(self: *WsApp, cmd: WsCommand, buf: []u8) usize {
        const target = self.sceneTarget(cmd) orelse return writeError(buf, "scene_manager not initialized");
        const idx_raw = cmd.idx orelse return writeError(buf, "scene_recall requires 'idx'");
        if (idx_raw >= 4) return writeError(buf, "idx must be 0-3");
        const idx: u2 = @intCast(idx_raw);
        const before = self.captureWhole();
        target.sm.recall_scene(idx, target.state);
        if (before) |b| {
            var label: [16]u8 = undefined;
            const text = std.fmt.bufPrint(&label, "Scene {c}{d}", .{ @as(u8, 'A') + @as(u8, @intCast(cmd.layer orelse 0)), @as(u8, idx) + 1 }) catch "Scene";
            self.recordWhole(.scene, text, b);
        }
        // The values the scene set, to every client: only the morph worker
        // sent them, and with the morph off a recall changed the sound while
        // the controls stayed where they were (#540 A9).
        self.echoSceneValues(cmd.layer orelse 0, target.state);
        self.emit_scene_state(target.sm);
        return writeOk(buf, "scene_recalled");
    }

    /// The parameters a scene holds, and the morph position, as they stand
    /// now in `state`, to every client (as values no client set).
    fn echoSceneValues(self: *WsApp, layer: usize, state: *ParamState) void {
        const scene_ids = scenes_mod.CONTINUOUS_IDS ++ scenes_mod.DISCRETE_IDS ++ [_]param_mod.ParamID{ .scene_morph_x, .scene_morph_y };
        inline for (scene_ids) |id| self.echoes.note_held(state, layer, @intFromEnum(id));
    }

    /// Pusht ein scene_state-Event in die Queue. Wird bei save/recall
    /// und vom Worker-Notifier bei Dominanzwechseln aufgerufen.
    fn emit_scene_state(self: *WsApp, sm: *const scenes_mod.SceneManager) void {
        const ev = PushEvent{ .scene_state = .{
            .layer = sm.layer,
            .saved = sm.saved,
            .dominant = sm.visual_dominant_current,
            .all_saved = sm.all_saved(),
        } };
        _ = self.push_queue.push(ev); // drop-on-full (state wird ohnehin bei nächstem Save/Recall neu gepusht)
    }

    /// A control of the UI is taken (`val` 1) or let go (0): `id` is its
    /// parameter, layer * 1000 + the number within the layer. A plugin tells
    /// its host (CLAP_EVENT_PARAM_GESTURE_BEGIN/END, #524 AC-2); the
    /// standalone has no one to tell.
    fn handleGesture(self: *WsApp, cmd: WsCommand, buf: []u8) usize {
        const id = cmd.id orelse return writeError(buf, "gesture requires 'id'");
        const val = cmd.val orelse return writeError(buf, "gesture requires 'val' (1 begin, 0 end)");
        const named = param_mod.numbered(id) orelse return writeError(buf, "param id out of range");
        if (self.plugin) |hooks| hooks.gesture(hooks.ctx, @intCast(named.layer), @intFromEnum(named.id), val >= 0.5);
        return writeOk(buf, "gesture");
    }

    fn handleSetParam(self: *WsApp, cmd: WsCommand, buf: []u8, from: ?*const anyopaque) usize {
        const val = cmd.val orelse return writeError(buf, "set_param requires 'val'");

        // id can be numeric (from UI bridge) or string name (from CLI)
        if (cmd.id_str) |name| {
            const found = lookupParamId(name) orelse return writeError(buf, "unknown param name");
            const param_id = (param_mod.numbered(@intFromEnum(found)) orelse return writeError(buf, "unknown param name")).id;
            return self.setParamOf(0, self.param_state, param_id, val, buf, from);
        }

        // Numeric ID path (UI bridge sends numeric IDs): layer * 1000 + the
        // number within the layer.
        const id = cmd.id orelse return writeError(buf, "set_param requires 'id' or 'id_str'");
        const named = param_mod.numbered(id) orelse return writeError(buf, "param id out of range");
        const state = self.stateOf(named.layer) orelse return writeError(buf, "param id out of range");
        return self.setParamOf(named.layer, state, named.id, val, buf, from);
    }

    /// The other clients and the history get the value the parameter took,
    /// and the one that asked for another gets it too.
    fn setParamOf(self: *WsApp, layer: usize, state: *ParamState, id: param_mod.ParamID, asked: f64, buf: []u8, from: ?*const anyopaque) usize {
        const number = @intFromEnum(id);
        const val = param_mod.within_range(number, asked) orelse return writeError(buf, if (std.math.isNan(asked)) "val is not a number" else "val is none of the parameter's choices");
        const before, const morphs = taken: {
            // No tick of the morph between what it was and what it is.
            const sm = self.scenesOf(layer);
            if (sm) |m| m.mutex.lock();
            defer if (sm) |m| m.mutex.unlock();
            const was = state.latest_value(number);
            const its = if (sm) |m| m.moves(id, was) else null;
            state.set_param(id, val);
            break :taken .{ was, its };
        };
        self.echoes.note_set(state, layer, number, val, if (val == asked) from else null);
        self.history.param(from, @intCast(layer), number, before, val, morphs, nowMs());
        return writeOk(buf, "param_set");
    }

    fn handleNoteOn(self: *WsApp, cmd: WsCommand, buf: []u8) usize {
        const note = cmd.id orelse return writeError(buf, "note_on requires 'id' (note number)");
        const velocity = cmd.val orelse 100.0;
        if (note > 127) return writeError(buf, "note must be 0-127");

        const vel_u8 = noteVelocity(velocity);
        const midi_bytes = [3]u8{ 0x90, @intCast(note), vel_u8 };
        self.injectMidi(&midi_bytes);
        return writeOk(buf, "note_on");
    }

    /// `notes_on` / `notes_off`: a chord in one message, {"cmd":"notes_on",
    /// "notes":[60,64,67],"val":100}. Its notes go to the engine one right
    /// after the other and begin in the same block; as single `note_on`s a
    /// few milliseconds apart, the phases of the partials they share (an
    /// octave's, a fifth's) came out different every time, and so did the
    /// spectrum of a chord (#513: a golden patch of twelve notes drifted by
    /// 4 to 8 dB between two runs of the same engine).
    fn handleNotes(self: *WsApp, on: bool, cmd: WsCommand, data: []const u8, buf: []u8) usize {
        var fba_buf: [2048]u8 = undefined;
        var fba = std.heap.FixedBufferAllocator.init(&fba_buf);
        const parsed = std.json.parseFromSlice(struct { notes: []const u32 = &.{} }, fba.allocator(), data, .{ .ignore_unknown_fields = true }) catch
            return writeError(buf, "notes_on/notes_off require 'notes' (note numbers)");
        const notes = parsed.value.notes;
        if (notes.len == 0 or notes.len > 128) return writeError(buf, "notes: 1 to 128 note numbers");
        for (notes) |n| if (n > 127) return writeError(buf, "note must be 0-127");
        const vel_u8 = noteVelocity(cmd.val orelse 100.0);
        // One stamp for all: each message stamped as it came put the notes a
        // sample or two apart, differently each time.
        const stamp = midi_timing.nowNs();
        for (notes) |n| {
            const midi_bytes = if (on) [3]u8{ 0x90, @intCast(n), vel_u8 } else [3]u8{ 0x80, @intCast(n), 0 };
            if (self.plugin == null) {
                if (self.inject_midi_at_ns) |at| {
                    at(&midi_bytes, stamp);
                    continue;
                }
            }
            self.injectMidi(&midi_bytes);
        }
        return writeOk(buf, if (on) "notes_on" else "notes_off");
    }

    /// The most messages of one plan: the engine holds what is due in a
    /// later block in a list of 256 (`midi_timing.Held`), and played notes
    /// need room in it next to a plan.
    pub const NOTES_PLAN_MAX = 128;
    const PLAN_WAIT_MS = 200;

    /// `notes_plan`: the notes of a whole take in one message, each at its
    /// time from one base, {"cmd":"notes_plan","events":[{"ms":0,"on":true,
    /// "notes":[60],"val":100},{"ms":500,"on":false,"notes":[60]}]}. Sent
    /// one by one in real time, every note after the first landed in a
    /// block of its own each take, and two takes of the same patch parted
    /// at the first note-off. Stamped ahead, the engine holds each
    /// until its time and plays it on the same sample in every take. Not in
    /// the plugin: the host's notes are the only ones with a time there.
    fn handleNotesPlan(self: *WsApp, data: []const u8, buf: []u8) usize {
        const at = self.inject_midi_at_ns orelse return writeError(buf, "notes_plan: no engine clock to plan against");
        if (self.plugin != null) return writeError(buf, "notes_plan: not in the plugin, the host plays the notes");
        const Event = struct { ms: f64 = 0.0, on: bool = true, notes: []const u32 = &.{}, val: f64 = 100.0 };
        var fba_buf: [16384]u8 = undefined;
        var fba = std.heap.FixedBufferAllocator.init(&fba_buf);
        const parsed = std.json.parseFromSlice(struct { events: []const Event = &.{} }, fba.allocator(), data, .{ .ignore_unknown_fields = true }) catch |err|
            return writeError(buf, if (err == error.OutOfMemory) "notes_plan: 1 to 128 notes in all" else "notes_plan requires 'events' ({ms, on, notes, val})");
        const events = parsed.value.events;
        // All checked before anything is played: half a plan is no take.
        var messages: usize = 0;
        for (events) |e| {
            if (e.notes.len == 0) return writeError(buf, "notes_plan: an event without notes");
            if (!(e.ms >= 0.0 and e.ms <= 600_000.0)) return writeError(buf, "notes_plan: ms 0 to 600000");
            for (e.notes) |n| if (n > 127) return writeError(buf, "note must be 0-127");
            messages += e.notes.len;
        }
        if (events.len == 0 or messages > NOTES_PLAN_MAX) return writeError(buf, "notes_plan: 1 to 128 notes in all");
        // In the order they sound (every event has a note, so at most 128):
        // the engine places the first by its time and the others at their
        // distance in samples from it, so the first has to come first.
        var order: [NOTES_PLAN_MAX]u8 = undefined;
        for (0..events.len) |i| order[i] = @intCast(i);
        std.sort.insertion(u8, order[0..events.len], events, struct {
            fn lessThan(evs: []const Event, a: u8, b: u8) bool {
                return evs[a].ms < evs[b].ms;
            }
        }.lessThan);
        const first_samples = planSamples(events[order[0]].ms, self.sample_rate);
        var plan = self.plan_number.fetchAdd(1, .monotonic) +% 1;
        if (plan == 0) plan = self.plan_number.fetchAdd(1, .monotonic) +% 1; // 0 is no plan
        const base = midi_timing.nowNs();
        for (order[0..events.len]) |i| {
            const e = events[i];
            const t_ns = base + planOffsetNs(e.ms, self.sample_rate);
            const vel_u8 = noteVelocity(e.val);
            for (e.notes) |n| {
                const midi_bytes = if (e.on) [3]u8{ 0x90, @intCast(n), vel_u8 } else [3]u8{ 0x80, @intCast(n), 0 };
                if (self.inject_midi_plan) |planned| {
                    if (self.sample_rate != 0) {
                        // The audio thread empties the queue every block. Full for
                        // longer than this, it does not run, and nothing sounds.
                        const plan_at: u32 = @intCast(planSamples(e.ms, self.sample_rate) - first_samples);
                        var tries: u32 = 0;
                        while (!planned(&midi_bytes, t_ns, plan, plan_at)) : (tries += 1) {
                            if (tries == PLAN_WAIT_MS) return writeError(buf, "notes_plan: the engine takes no notes (is the audio running?)");
                            std.Thread.sleep(std.time.ns_per_ms);
                        }
                        continue;
                    }
                }
                at(&midi_bytes, t_ns);
            }
        }
        return writeOk(buf, "notes_plan");
    }

    /// An event's time in whole samples of the engine's rate (0: no rate).
    fn planSamples(ms: f64, rate: u32) u64 {
        if (rate == 0) return 0;
        return @intFromFloat(@round(ms * @as(f64, @floatFromInt(rate)) / 1000.0));
    }

    /// Where an event of a plan lies from its base, in ns: in whole samples
    /// of the engine's rate. The engine places a message at the sample its
    /// time falls in, counted from the block; the base lies elsewhere in a
    /// block every take, and offsets in ns put a later note one sample
    /// earlier or later each take (two takes of vocal_stab parted at the
    /// second note, 247.85 ms in). Whole samples keep every note at the
    /// same number of samples from the first. Without a rate (tests, a
    /// host not started), ns as they are.
    fn planOffsetNs(ms: f64, rate: u32) i64 {
        if (rate == 0) return @intFromFloat(@round(ms * std.time.ns_per_ms));
        const r: f64 = @floatFromInt(rate);
        const samples = @round(ms * r / 1000.0);
        return @intFromFloat(@round(samples * std.time.ns_per_s / r));
    }

    /// The MIDI velocity of a `note_on`'s `val`: a MIDI velocity 1..127, or a
    /// fraction below 1 (of 127) from an older client. The fraction 100/127
    /// came out as 99.99… and was cut to 99, and a velocity of 1 was read
    /// as the fraction 1.0, i.e. 127 (#513).
    fn noteVelocity(val: f64) u8 {
        if (!std.math.isFinite(val)) return 100;
        const midi = if (val < 1.0) val * 127.0 else val;
        return @intFromFloat(@min(127.0, @max(1.0, @round(midi))));
    }

    fn handleMidiPanic(self: *WsApp, buf: []u8) usize {
        // All Notes Off (CC 123) on all 16 channels + All Sound Off (CC 120)
        for (0..16) |ch| {
            const channel: u8 = @intCast(ch);
            // CC 120 = All Sound Off (immediate silence)
            const sound_off = [3]u8{ 0xB0 | channel, 120, 0 };
            self.injectMidi(&sound_off);
            // CC 123 = All Notes Off (release envelopes)
            const notes_off = [3]u8{ 0xB0 | channel, 123, 0 };
            self.injectMidi(&notes_off);
        }
        return writeOk(buf, "midi_panic");
    }

    /// Restore the init patch: silence all voices and put every parameter back
    /// to its default. The new values are broadcast so connected UIs follow.
    fn handleReset(self: *WsApp, buf: []u8, ack: []const u8) usize {
        // INIT is one step of the history (#535): the sound before it comes back with undo.
        const before = self.captureWhole();
        defer if (before) |b| self.recordWhole(.init, "INIT", b);
        _ = self.handleMidiPanic(buf);
        // MIDI System Reset: the engine restores its power-up DSP state (the
        // source material of the granular and spectral engines).
        const system_reset = [3]u8{ 0xFF, 0, 0 };
        self.injectMidi(&system_reset);
        for (0..param_mod.LAYER_COUNT) |layer| {
            if (self.stateOf(layer)) |state| state.reset_to_defaults();
        }
        // A new sound: switched on again, the morph moves all of it.
        self.holdScenes();
        for (0..param_mod.LAYER_COUNT) |layer| if (self.scenesOf(layer)) |sm| {
            sm.take_all = true;
        };
        self.releaseScenes();
        // The init patch has the default MSEG shapes and empty sequencer
        // patterns too (#540: INIT kept the old ones, and a new sound played
        // the last one's pattern). A zeroed shape is the default triangle,
        // a zeroed pattern an empty one; the UIs hear of them as of any
        // change (ws_shapes.Pusher).
        if (self.mod_shapes) |store| for (0..mod_shapes_mod.LAYERS) |l| for (0..mod_shapes_mod.COUNT) |k| {
            _ = store.set(l, k, .{});
        };
        if (self.seq_patterns) |store| for (0..seq_patterns_mod.LAYERS) |l| for (0..seq_patterns_mod.PATTERNS) |k| {
            _ = store.set(l, k, .{});
        };
        // And standard tuning (#535); the UIs hear of it from the pusher.
        if (self.tuning) |store| store.set(null);
        // And no file in the sample engines: the next sound that
        // chose one played the last one's file.
        if (self.sample_loader) |l| for (0..sample_paths_mod.LAYERS) |layer| for (0..sample_paths_mod.OSCS) |osc| l.restore(l.ctx, layer, osc, "");
        if (self.host_load) |told| told.keep("");
        self.broadcastParamValues();
        return writeOk(buf, ack);
    }

    /// `preset_load`: `id` 0 is the init patch (the INIT button); `id_str`
    /// names one of the user's presets (#540). Every client gets the new
    /// state, one message a layer, and what the scenes hold.
    fn handlePresetLoad(self: *WsApp, cmd: WsCommand, buf: []u8) usize {
        if (cmd.id_str) |name| {
            const library = self.presets orelse return writeError(buf, "presets: none in this engine");
            const bank = preset_library.Bank.of(cmd.bank orelse "user") orelse return writeError(buf, "preset_load: 'bank' is \"user\" or \"factory\"");
            const before = self.captureWhole();
            library.loadFrom(bank, name) catch |err| {
                if (before) |b| std.heap.page_allocator.destroy(b);
                return writeError(buf, presetError(err));
            };
            // Loading a preset is one step of the history (#535).
            if (before) |b| self.recordWhole(.preset, name, b);
            // The chance of the notes from its start (#513): the same preset
            // with the same notes sounds the same on every load. Only the
            // chance: what sounds rings on (System Reset with 1).
            const chance_only = [3]u8{ 0xFF, 1, 0 };
            self.injectMidi(&chance_only);
            var current_buf: [CURRENT_ROOM]u8 = undefined;
            const current = currentMessage(name, bank, &library.last_report, &current_buf);
            if (self.host_load) |told| told.keep(current);
            self.tellLoaded(current);
            return writePresetOk(buf, "preset_loaded", name);
        }
        const id = cmd.id orelse return writeError(buf, "preset_load requires 'id_str' (a name) or 'id' 0 (init)");
        if (id != 0) return writeError(buf, "preset_load: 'id' is 0 (init) or a preset is named with 'id_str'");
        return self.handleReset(buf, "preset_loaded");
    }

    /// Another sound is loaded, by a client or by the plugin's host: every UI
    /// gets its values and what its scenes hold, shows which preset it is and
    /// what of that was not taken as it stands (values clamped, names this
    /// build lacks). `current` is a `currentMessage`; empty when a later load
    /// has told its own.
    pub fn tellLoaded(self: *WsApp, current: []const u8) void {
        self.broadcastParamValues();
        self.emitAllSceneStates();
        if (current.len > 0) self.broadcastTextToAll(current);
    }

    /// Every sound file of a preset missing, each at its longest.
    pub const CURRENT_ROOM: usize = 1024 + 12 * 400;

    /// `preset_current`: which preset sounds, how much of it was not taken
    /// as it stands, and the sound files its bank does not have.
    pub fn currentMessage(name: []const u8, bank: preset_library.Bank, report: *const preset_format.Report, buf: []u8) []const u8 {
        var w = std.Io.Writer.fixed(buf);
        w.print("{{\"type\":\"preset_current\",\"name\":{f},\"bank\":\"{s}\",\"issues\":{d}", .{ std.json.fmt(name, .{}), @tagName(bank), report.count }) catch return "";
        var missing: usize = 0;
        for (report.list()) |*issue| {
            if (issue.kind != .missing_sample) continue;
            w.writeAll(if (missing == 0) ",\"missing_samples\":[" else ",") catch return "";
            w.print("{{\"layer\":{d},\"osc\":{d},\"name\":{f}}}", .{ issue.layer, @as(u32, @intFromFloat(issue.value)), std.json.fmt(issue.name(), .{}) }) catch return "";
            missing += 1;
        }
        w.writeAll(if (missing > 0) "]}" else "}") catch return "";
        return w.buffered();
    }

    fn handlePresetSave(self: *WsApp, cmd: WsCommand, buf: []u8) usize {
        const library = self.presets orelse return writeError(buf, "presets: none in this engine");
        const name = cmd.id_str orelse return writeError(buf, "preset_save requires 'id_str' (the name)");
        const saved = library.saveFound(name, .{
            .category = cmd.category,
            .tags = cmd.tags,
            .author = cmd.author,
            .description = cmd.description,
        }) catch |err| return writeError(buf, presetError(err));
        self.sendPresetList(null);
        // It is the preset that sounds now, in every window, and still lacks
        // the sound files that are not there.
        var current_buf: [CURRENT_ROOM]u8 = undefined;
        const current = currentMessage(name, .user, &saved.lacks, &current_buf);
        if (self.host_load) |told| told.keep(current);
        self.broadcastTextToAll(current);
        // Its character: kept, or being measured beside the save;
        // `preset_measured` then says how that went (hearMeasured).
        var w = std.Io.Writer.fixed(buf);
        w.print("{{\"ok\":true,\"action\":\"preset_saved\",\"name\":{f},\"character\":\"{s}\"", .{ std.json.fmt(name, .{}), saved.character.outcome.name() }) catch return writeError(buf, "preset: reply too long");
        // Sound files in no bank: the preset has their paths on this machine.
        if (saved.outside > 0) w.print(",\"outside_samples\":{d}", .{saved.outside}) catch return writeError(buf, "preset: reply too long");
        if (saved.character.err) |err| w.print(",\"character_error\":\"{s}\"", .{@errorName(err)}) catch return writeError(buf, "preset: reply too long");
        w.writeAll("}") catch return writeError(buf, "preset: reply too long");
        return w.buffered().len;
    }

    /// `preset_upgrade`: the user's older presets rewritten as the current version
    /// (the originals kept in the folder's `.v1-backup`).
    fn handlePresetUpgrade(self: *WsApp, buf: []u8) usize {
        const library = self.presets orelse return writeError(buf, "presets: none in this engine");
        const result = library.upgrade() catch |err| return writeError(buf, presetError(err));
        self.sendPresetList(null);
        const text = std.fmt.bufPrint(buf, "{{\"ok\":true,\"action\":\"preset_upgraded\",\"name\":\"\",\"converted\":{d},\"current\":{d},\"unreadable\":{d},\"kept\":{d},\"measuring\":{}}}", .{ result.converted, result.current, result.unreadable, result.kept, result.measuring }) catch return writeError(buf, "preset: reply too long");
        return text.len;
    }

    /// The user's presets; a preset measured after its save is told to every
    /// window while the server runs.
    pub fn set_presets(self: *WsApp, library: ?*preset_library.PresetLibrary) void {
        self.presets = library;
        if (self.running.load(.acquire)) self.listenToPresets(true);
    }

    fn listenToPresets(self: *WsApp, on: bool) void {
        const library = self.presets orelse return;
        library.measurer.setListener(if (on) .{ .ctx = self, .hear = hearMeasured } else null);
    }

    /// `preset_measured`: the character of `name` is in its file now, or
    /// could not be found (`character` and `character_error` as a save
    /// names them); or, without a name, how many of the folder were
    /// measured after an upgrade. The list follows with what is new.
    fn hearMeasured(ctx: *anyopaque, event: @import("preset_measure.zig").Event) void {
        const self: *WsApp = @ptrCast(@alignCast(ctx));
        var buf: [1024]u8 = undefined;
        var w = std.Io.Writer.fixed(&buf);
        switch (event) {
            .preset => |p| {
                w.print("{{\"type\":\"preset_measured\",\"name\":{f},\"character\":\"{s}\"", .{ std.json.fmt(p.name, .{}), p.found.outcome.name() }) catch return;
                if (p.found.err) |err| w.print(",\"character_error\":\"{s}\"", .{@errorName(err)}) catch return;
                w.writeAll("}") catch return;
            },
            .folder => |f| w.print("{{\"type\":\"preset_measured\",\"name\":\"\",\"measured\":{d},\"failed\":{d}}}", .{ f.measured, f.failed }) catch return,
        }
        self.broadcastTextToAll(w.buffered());
        self.sendPresetList(null);
    }

    fn handlePresetDelete(self: *WsApp, cmd: WsCommand, buf: []u8) usize {
        const library = self.presets orelse return writeError(buf, "presets: none in this engine");
        const name = cmd.id_str orelse return writeError(buf, "preset_delete requires 'id_str' (the name)");
        library.delete(name) catch |err| return writeError(buf, presetError(err));
        self.sendPresetList(null);
        return writePresetOk(buf, "preset_deleted", name);
    }

    /// `sample_file`: a file loaded or emptied is a step of the history;
    /// every client hears of it from the pusher.
    fn handleSampleFile(self: *WsApp, cmd: WsCommand, buf: []u8, from: ?*const anyopaque) usize {
        const l = self.sample_loader orelse return ws_samples.command(null, null, null, null, buf);
        const layer: usize = cmd.layer orelse 0;
        const osc: usize = cmd.osc orelse 0;
        self.files_loading.lock();
        defer self.files_loading.unlock();
        const before = l.paths.path_of(layer, osc);
        const len = ws_samples.command(l, cmd.layer, cmd.osc, cmd.path, buf);
        // What the command did, not what stands there by now: the host may
        // have given the project another state meanwhile.
        if (!std.mem.startsWith(u8, buf[0..len], "{\"ok\":true")) return len;
        const after = ws_samples.wanted(cmd.path) orelse "";
        if (!std.mem.eql(u8, before.text(), after))
            self.history.object(from, .sample, @intCast(layer), @intCast(osc), before.text(), after, nowMs());
        return len;
    }

    /// The file the vocoders hear to client `to`, or to all of them: a window
    /// opened while one played took it for the live input.
    fn sendAudioInState(self: *WsApp, to: ?*const anyopaque) void {
        var buf: [AudioInShown.NAME_ROOM * 6 + 64]u8 = undefined;
        self.files_shown.lock();
        defer self.files_shown.unlock();
        const text = self.audio_in_shown.format(&buf);
        if (text.len > 0) self.sendTextTo(to, text);
    }

    /// The sample engines' files to client `to`, or to all of them (#530).
    fn sendSampleState(self: *WsApp, to: ?*const anyopaque) void {
        const l = self.sample_loader orelse return;
        self.files_shown.lock();
        defer self.files_shown.unlock();
        const buf = std.heap.page_allocator.alloc(u8, ws_samples.STATE_ROOM) catch return;
        defer std.heap.page_allocator.free(buf);
        const text = ws_samples.format_state(l.paths, buf);
        if (text.len > 0) self.sendTextTo(to, text);
    }

    /// The presets of both banks as `preset_list`, to client `to` (all when
    /// null): after a save, a delete or an upgrade every UI shows the new list.
    fn sendPresetList(self: *WsApp, to: ?*const anyopaque) void {
        const library = self.presets orelse return;
        // Made and sent under one lock: of two threads the later list is
        // the one the windows keep.
        self.list_mutex.lock();
        defer self.list_mutex.unlock();
        // On the heap: the room of both banks at their longest (preset_library.LIST_ROOM).
        const list_buf = std.heap.page_allocator.alloc(u8, PRESET_LIST_ROOM) catch return;
        defer std.heap.page_allocator.free(list_buf);
        var w = std.Io.Writer.fixed(list_buf);
        library.writeList(&w) catch return; // the room holds both banks at their longest
        self.sendTextTo(to, w.buffered());
    }

    /// Text to client `to`, or to all of them when there is none.
    fn sendTextTo(self: *WsApp, to: ?*const anyopaque, data: []const u8) void {
        const client = to orelse return self.broadcastTextToAll(data);
        self.mutex.lock();
        defer self.mutex.unlock();
        for (&self.clients) |*slot| {
            const conn = slot.conn orelse continue;
            if (@as(*const anyopaque, conn) == client) sendOrDrop(&self.client_count, slot, .text, data);
        }
    }

    /// What the scenes of every layer hold, to all clients (queued like the
    /// others, sent by the metering thread).
    fn emitAllSceneStates(self: *WsApp) void {
        for (0..param_mod.LAYER_COUNT) |layer| {
            if (self.scenesOf(layer)) |sm| self.emit_scene_state(sm);
        }
    }

    /// Send the current value of every named parameter to all clients as one
    /// `param_values` message (the format the UI already applies to its stores).
    /// One message for each layer, its numbers those of the layer.
    /// The whole state, one message a layer, to client `to` alone (to all
    /// when there is none, as for a command that came without a client).
    fn sendParamValuesTo(self: *WsApp, to: ?*const anyopaque) void {
        const client = to orelse return self.broadcastParamValues();
        var json_buf: [FULL_STATE_ROOM]u8 = undefined;
        for (0..param_mod.LAYER_COUNT) |layer| {
            const state = self.stateOf(layer) orelse continue;
            var copy: param_mod.ParamSnapshot = undefined;
            state.copy_latest(&copy);
            const len = formatParamValuesOf(&copy, layer, &json_buf);
            if (len == 0) continue;
            self.mutex.lock();
            defer self.mutex.unlock();
            for (&self.clients) |*slot| {
                const conn = slot.conn orelse continue;
                if (@as(*const anyopaque, conn) == client) sendOrDrop(&self.client_count, slot, .text, json_buf[0..len]);
            }
        }
    }

    fn broadcastParamValues(self: *WsApp) void {
        var json_buf: [FULL_STATE_ROOM]u8 = undefined;
        for (0..param_mod.LAYER_COUNT) |layer| {
            const state = self.stateOf(layer) orelse continue;
            // The server's thread: a copy under the lock (#533).
            var copy: param_mod.ParamSnapshot = undefined;
            state.copy_latest(&copy);
            const len = formatParamValuesOf(&copy, layer, &json_buf);
            if (len > 0) self.broadcastTextToAll(json_buf[0..len]);
        }
    }

    fn handleNoteOff(self: *WsApp, cmd: WsCommand, buf: []u8) usize {
        const note = cmd.id orelse return writeError(buf, "note_off requires 'id' (note number)");
        if (note > 127) return writeError(buf, "note must be 0-127");

        const midi_bytes = [3]u8{ 0x80, @intCast(note), 0 };
        self.injectMidi(&midi_bytes);
        return writeOk(buf, "note_off");
    }

    fn handleMetering(self: *WsApp, buf: []u8) usize {
        // Single snapshot (same format as CtlServer)
        return self.formatMeteringJson(buf);
    }

    fn handleState(self: *WsApp, buf: []u8) usize {
        @setEvalBranchQuota(5000);
        var stream = std.io.fixedBufferStream(buf);
        const w = stream.writer();

        w.writeAll("{\"ok\":true,\"data\":{") catch return 0;

        var first = true;
        var copy: param_mod.ParamSnapshot = undefined;
        self.param_state.copy_latest(&copy);
        inline for (param_fields) |field| {
            const val = copy.values[field.value];
            if (!first) {
                w.writeAll(",") catch return 0;
            }
            first = false;
            w.print("\"{s}\":{d}", .{ field.name, val }) catch return 0;
        }

        w.print(",\"version\":{d}}}}}", .{copy.version}) catch return 0;

        return stream.pos;
    }

    /// What engine this is (#547): how it was built, how many voices it has
    /// and at what rate it runs. A suite measures a debug build without
    /// knowing it otherwise; the UI's spectrum needs the rate (#539).
    /// The period and the latency are what the device runs at, not what
    /// was asked for: a suite checks that a change of either arrived (#538).
    /// The latency was sent as `period_us` and read as one period.
    fn handleEngineInfo(self: *WsApp, buf: []u8) usize {
        const period_frames: u32 = if (self.audio_period_frames) |p| p.load(.acquire) else 0;
        // The commit and the time the binary was written (#538): a
        // measurement names the build it measured.
        const result = std.fmt.bufPrint(buf, "{{\"cmd\":\"engine_info\",\"build\":\"{s}\",\"commit\":{f},\"built\":{d},\"voices\":{d},\"period_frames\":{d},\"latency_us\":{d},\"sample_rate\":{d}}}", .{
            @tagName(builtin.mode),
            std.json.fmt(build_options.commit, .{}),
            self.binary_written,
            voice_mod.MAX_VOICES,
            period_frames,
            self.audio_period_us.load(.acquire),
            self.sample_rate,
        }) catch return 0;
        return result.len;
    }

    fn handlePing(_: *WsApp, cmd: WsCommand, buf: []u8) usize {
        // Echo back the client's timestamp for RTT measurement
        const t = cmd.val orelse 0;
        const result = std.fmt.bufPrint(buf, "{{\"cmd\":\"pong\",\"t\":{d}}}", .{@as(u64, @intFromFloat(t))}) catch return 0;
        return result.len;
    }

    fn handleRecord(cmd: WsCommand, buf: []u8) usize {
        const alsa = @import("alsa.zig");
        const duration_ms = recordDurationMs(cmd.val);
        const secs: f64 = @as(f64, @floatFromInt(duration_ms)) / 1000.0;
        if (cmd.id_str) |id| {
            // Into /srv/ears and nowhere else (#536).
            if (!alsa.AlsaClient.isCaptureId(id)) return writeError(buf, "record: id_str takes letters, digits, _ and -, at most 64");
        }
        const why: ?[]const u8 = switch (alsa.AlsaClient.requestRecording(duration_ms, cmd.id_str)) {
            .accepted => null,
            .busy => "capture busy",
            .bad_id => "bad id",
            // The instance's directory below /srv/ears is a link or no directory (#536).
            .no_own_dir => "no directory of its own below /srv/ears",
        };
        if (why) |reason| {
            const refused = std.fmt.bufPrint(buf, "{{\"ok\":false,\"cmd\":\"record\",\"error\":\"{s}\"}}", .{reason}) catch return 0;
            return refused.len;
        }
        const result = std.fmt.bufPrint(buf, "{{\"ok\":true,\"cmd\":\"record\",\"val\":{d}}}", .{secs}) catch return 0;
        return result.len;
    }

    const HOSTS_BUFFER = "the buffer size is the host's";

    fn handleSetBufferSize(self: *WsApp, cmd: WsCommand, buf: []u8) usize {
        const asked = cmd.val orelse return writeError(buf, "set_buffer_size requires 'val'");
        const size: u32 = for (audio_period.SIZES) |size| {
            if (asked == @as(f64, @floatFromInt(size))) break size;
        } else return writeError(buf, "buffer size must be 32/64/128/256/512/1024");
        const control = self.period_control orelse return writeError(buf, HOSTS_BUFFER);
        if (!control.ask(control.ctx, size)) return writeError(buf, "the audio server did not take the buffer size");
        const result = std.fmt.bufPrint(buf, "{{\"ok\":true,\"cmd\":\"buffer_size_set\",\"val\":{d}}}", .{size}) catch return 0;
        return result.len;
    }

    // ── MIDI Learn WS Commands ──────────────────────────────────────────

    fn handleMidiLearnStart(self: *WsApp, cmd: WsCommand, buf: []u8) usize {
        const param_id = cmd.id orelse return writeError(buf, "midi_learn_start requires 'id'");
        const min: f32 = if (cmd.min) |m| @floatCast(m) else 0.0;
        const max: f32 = if (cmd.max) |m| @floatCast(m) else 1.0;
        // The audio thread owns the mappings: it is asked (#537).
        if (!self.midi_learn.post(.{ .start = .{ .param_id = param_id, .min = min, .max = max } })) return writeError(buf, "midi learn busy");
        return writeOk(buf, "midi_learn_started");
    }

    fn handleMidiLearnStop(self: *WsApp, buf: []u8) usize {
        if (!self.midi_learn.post(.cancel)) return writeError(buf, "midi learn busy");
        return writeOk(buf, "midi_learn_stopped");
    }

    fn handleMidiMapSet(self: *WsApp, cmd: WsCommand, buf: []u8) usize {
        const cc_raw = cmd.cc orelse return writeError(buf, "midi_map_set requires 'cc'");
        const param_id = cmd.id orelse return writeError(buf, "midi_map_set requires 'id'");
        if (cc_raw > 127) return writeError(buf, "cc must be 0-127");
        const min: f32 = if (cmd.min) |m| @floatCast(m) else 0.0;
        const max: f32 = if (cmd.max) |m| @floatCast(m) else 1.0;
        if (!self.midi_learn.post(.{ .map = .{ .cc = @intCast(cc_raw), .mapping = .{ .param_id = param_id, .min = min, .max = max } } })) return writeError(buf, "midi learn busy");
        return writeOk(buf, "midi_map_set");
    }

    fn handleMidiMapClear(self: *WsApp, buf: []u8) usize {
        if (!self.midi_learn.post(.clear)) return writeError(buf, "midi learn busy");
        return writeOk(buf, "midi_map_cleared");
    }

    fn handleMidiUnmap(self: *WsApp, cmd: WsCommand, buf: []u8) usize {
        const cc_raw = cmd.cc orelse return writeError(buf, "midi_unmap requires 'cc'");
        if (cc_raw > 127) return writeError(buf, "cc must be 0-127");
        if (!self.midi_learn.post(.{ .unmap = @intCast(cc_raw) })) return writeError(buf, "midi learn busy");
        return writeOk(buf, "midi_unmapped");
    }

    fn handleMidiMapGet(self: *WsApp, buf: []u8) usize {
        // As the audio thread has them, read whole (it may change them meanwhile).
        var map: [128]?midi_learn_mod.CcMapping = undefined;
        var tries: u32 = 0;
        while (!self.midi_learn.mappings(&map)) : (tries += 1) {
            if (tries >= 1000) return writeError(buf, "midi map changing");
            std.atomic.spinLoopHint();
        }
        return formatMidiMap(&map, self.midi_learn.learning(), buf);
    }

    /// Format metering data as JSON (reuses CtlServer pattern).
    pub fn formatMeteringJson(self: *WsApp, buf: []u8) usize {
        const peak_l_raw = self.metering.peak_l.load(.acquire);
        const peak_r_raw = self.metering.peak_r.load(.acquire);
        const rms_raw = self.metering.rms.load(.acquire);
        const dc_raw = self.metering.dc_offset.load(.acquire);
        const voices_val = self.metering.voices.load(.acquire);
        const cb_ns = self.metering.cb_last_ns.load(.acquire);
        const render_ns: u64 = if (self.render_ns) |r| r.load(.acquire) else 0;
        const xruns = self.metering.xrun_count.load(.acquire);
        const true_peak_raw = self.metering.true_peak.load(.acquire);
        const clips = self.metering.clip_count.load(.acquire);
        const device_xruns = @import("alsa.zig").AlsaClient.device_xruns.load(.acquire);

        const scale: f64 = 10000.0;
        const scale_dc: f64 = 1000000.0;

        // The load: the last block's time against its frames at the engine's
        // rate (it was against 128 frames at 48 kHz, #540 A15); 0 unknown.
        const frames_now: u32 = if (self.block_frames) |f| f.load(.acquire) else 0;
        const budget_ns: f64 = if (frames_now > 0 and self.sample_rate > 0)
            @as(f64, @floatFromInt(frames_now)) / @as(f64, @floatFromInt(self.sample_rate)) * 1_000_000_000.0
        else
            0.0;
        const cpu_pct: f64 = if (budget_ns > 0)
            @as(f64, @floatFromInt(cb_ns)) / budget_ns * 100.0
        else
            0.0;

        const result = std.fmt.bufPrint(buf, "{{\"type\":\"metering\"," ++
            "\"peak_l\":{d:.4},\"peak_r\":{d:.4}," ++
            "\"rms\":{d:.4},\"dc_offset\":{d:.6}," ++
            "\"true_peak\":{d:.4}," ++
            "\"voices\":{d},\"cb_ns\":{d},\"render_ns\":{d}," ++
            "\"xruns\":{d},\"device_xruns\":{d},\"midi_losses\":{d},\"clips\":{d}," ++
            "\"cpu\":{d:.1}}}", .{
            @as(f64, @floatFromInt(peak_l_raw)) / scale,
            @as(f64, @floatFromInt(peak_r_raw)) / scale,
            @as(f64, @floatFromInt(rms_raw)) / scale,
            @as(f64, @floatFromInt(dc_raw)) / scale_dc,
            @as(f64, @floatFromInt(true_peak_raw)) / scale,
            voices_val,
            cb_ns,
            render_ns,
            xruns,
            device_xruns,
            @import("raw_midi_in.zig").losses.load(.acquire),
            clips,
            cpu_pct,
        }) catch return 0;
        return result.len;
    }

    /// Format metering as binary frame matching MeteringData layout from user_message.zig.
    /// Layout: level_l(f32) level_r(f32) peak_l(f32) peak_r(f32) fft[512](f32) waveform[512](f32) cpu(f32) active_notes[16](u8) audio_period_us(u32) recorder_phase(f32) tempo(f32) flags(u32) recorder_phase of layers B to D (3 x f32)
    /// To here 4+4+4+4+(512*4)+(512*4)+4+16+4+4+4+4+12 = 4160 bytes; then the
    /// three oscillators of the note played last, 128 values (f32) each, two
    /// periods of each (#540): 5696 bytes in all. Readers take what they know
    /// by its offset: a field is only ever added at the end.
    pub fn formatMeteringBinary(self: *WsApp, out: []u8) usize {
        const FRAME_SIZE = METERING_FRAME_SIZE;
        if (out.len < FRAME_SIZE) return 0;

        const scale: f32 = 10000.0;
        const peak_l: f32 = @as(f32, @floatFromInt(self.metering.peak_l.load(.acquire))) / scale;
        const peak_r: f32 = @as(f32, @floatFromInt(self.metering.peak_r.load(.acquire))) / scale;
        const rms: f32 = @as(f32, @floatFromInt(self.metering.rms.load(.acquire))) / scale;
        // The level now, not the mean since the start: after one note that
        // stayed at the note's share for good, and the meters and the signal
        // flow showed sound in silence (#539 B2).
        const level_l: f32 = if (self.metering.level_l) |l| @as(f32, @floatFromInt(l.load(.acquire))) / scale else rms;
        const level_r: f32 = if (self.metering.level_r) |r| @as(f32, @floatFromInt(r.load(.acquire))) / scale else rms;

        // The load is the last block's time against the time it had: its
        // frames at the engine's rate. It was against 128 frames at 48 kHz
        // whatever the engine ran (#540 A15).
        const cb_ns_val = self.metering.cb_last_ns.load(.acquire);
        const frames_now: u32 = if (self.block_frames) |f| f.load(.acquire) else 0;
        const budget_ns: f32 = if (frames_now > 0 and self.sample_rate > 0)
            @as(f32, @floatFromInt(frames_now)) / @as(f32, @floatFromInt(self.sample_rate)) * 1_000_000_000.0
        else
            0.0;
        const cpu: f32 = if (budget_ns > 0.0) @as(f32, @floatFromInt(cb_ns_val)) / budget_ns else 0.0;

        // Write header floats: level_l, level_r, peak_l, peak_r
        var pos: usize = 0;
        inline for ([_]f32{ level_l, level_r, peak_l, peak_r }) |v| {
            @memcpy(out[pos..][0..4], std.mem.asBytes(&v));
            pos += 4;
        }

        // Read FFT + waveform with seqlock
        var seq1: u64 = 0;
        var seq2: u64 = 1;
        var attempts: u32 = 0;
        while (seq1 != seq2 or (seq1 & 1) != 0) : (attempts += 1) {
            if (attempts > 100) break; // stale data better than spinning forever
            seq1 = self.metering_seq.load(.acquire);
            @memcpy(out[pos..][0 .. 512 * 4], std.mem.sliceAsBytes(self.fft_buf));
            @memcpy(out[pos + 512 * 4 ..][0 .. 512 * 4], std.mem.sliceAsBytes(self.waveform_buf));
            seq2 = self.metering_seq.load(.acquire);
        }
        pos += 512 * 4 + 512 * 4;

        // CPU total
        @memcpy(out[pos..][0..4], std.mem.asBytes(&cpu));
        pos += 4;

        // Active notes bitmask (128-bit = 16 bytes, protected by same seqlock)
        @memcpy(out[pos..][0..16], self.active_notes);
        pos += 16;

        // Audio period latency in microseconds (u32, updated dynamically)
        const period_us = self.audio_period_us.load(.acquire);
        @memcpy(out[pos..][0..4], std.mem.asBytes(&period_us));
        pos += 4;

        // Where the mod recorder stands, for the playhead of the UI.
        const not_playing: u32 = @bitCast(@as(f32, -1.0));
        const phase_bits: u32 = if (self.recorder_phase) |phase| phase.load(.acquire) else not_playing;
        @memcpy(out[pos..][0..4], std.mem.asBytes(&phase_bits));
        pos += 4;

        // The tempo in effect, and whose it is: the UI shows it and fits a
        // gesture to it. (It can only see the tempo parameter otherwise,
        // which does nothing while a host gives the tempo.)
        const tempo_said: f32 = if (self.tempo_shown) |tempo| @bitCast(tempo.load(.acquire)) else 0.0;
        const tempo: f32 = @abs(tempo_said);
        const flags: u32 = if (tempo_said < 0.0) METERING_TEMPO_FROM_HOST else 0;
        @memcpy(out[pos..][0..4], std.mem.asBytes(&tempo));
        pos += 4;
        @memcpy(out[pos..][0..4], std.mem.asBytes(&flags));
        pos += 4;

        // Where the recorders of layers B to D stand (WP-499).
        for (0..param_mod.LAYER_COUNT - 1) |i| {
            const bits: u32 = if (self.layer_recorder_phases) |phases| phases[i].load(.acquire) else not_playing;
            @memcpy(out[pos..][0..4], std.mem.asBytes(&bits));
            pos += 4;
        }

        // What each oscillator plays (#540); silence without an engine.
        std.debug.assert(pos == METERING_OSC_SCOPES_AT);
        pos += self.writeOscViews(out[pos..]);

        // What the audio callback measured (#540): frames of its last block,
        // the rate, the last block's time and the longest since the start
        // (ns), the blocks that took longer than they had, the underruns of
        // the device, the voices playing, and a word kept free (0). The UI
        // showed a CPU figure against a fixed block, "XR:0" for ever and a
        // made-up share for each module.
        std.debug.assert(pos == METERING_RUNTIME_AT);
        const max_ns: u64 = if (self.block_max_ns) |m| m.load(.acquire) else 0;
        const runtime = [METERING_RUNTIME_WORDS]u32{
            frames_now,
            self.sample_rate,
            @intCast(@min(cb_ns_val, std.math.maxInt(u32))),
            @intCast(@min(max_ns, std.math.maxInt(u32))),
            self.metering.xrun_count.load(.acquire),
            if (self.device_xruns) |d| d.load(.acquire) else 0,
            self.metering.voices.load(.acquire),
            0,
        };
        for (runtime) |word| {
            std.mem.writeInt(u32, out[pos..][0..4], word, .little);
            pos += 4;
        }

        // The grains of the newest note (#540): the last picture until the
        // next is ready; none without a scope.
        std.debug.assert(pos == METERING_GRAINS_AT);
        pos += self.writeGrains(out[pos..]);

        // The stereo image of the last half second.
        std.debug.assert(pos == METERING_STEREO_AT);
        const stereo = [2]f32{
            if (self.metering.stereo_correlation) |c| stereo_meter.unscaled(c.load(.acquire)) else std.math.nan(f32),
            if (self.metering.stereo_width) |w| stereo_meter.unscaled(w.load(.acquire)) else std.math.nan(f32),
        };
        for (stereo) |value| {
            std.mem.writeInt(u32, out[pos..][0..4], @bitCast(value), .little);
            pos += 4;
        }

        return pos;
    }

    /// Broadcast binary metering frame to all connected clients.
    /// Called from dedicated metering thread at 20 Hz.
    /// Frame includes active notes bitmask — no separate MIDI events needed.
    /// Broadcast a text message to ALL connected clients (for ui_test passthrough).
    pub fn broadcastTextToAll(self: *WsApp, data: []const u8) void {
        const count = self.client_count.load(.acquire);
        if (count == 0) return;
        self.mutex.lock();
        defer self.mutex.unlock();
        for (&self.clients) |*slot| {
            sendOrDrop(&self.client_count, slot, .text, data);
        }
    }

    pub fn broadcastMetering(self: *WsApp) void {
        if (!self.metering_enabled.load(.acquire)) return;
        const count = self.client_count.load(.acquire);
        if (count == 0) return;

        var bin_buf: [METERING_FRAME_SIZE]u8 = undefined;
        const bin_len = self.formatMeteringBinary(&bin_buf);
        if (bin_len == 0) return;
        // A window that gets the pictures in between gets the frame with the
        // picture of now: the frame's own was drawn up to 50 ms ago, and the
        // scopes would step back in time with each of them.
        var live_buf: [METERING_FRAME_SIZE]u8 = undefined;
        const with_picture = self.wantsLive();
        if (with_picture) {
            const picture = &self.live.?;
            _ = picture.draw();
            @memcpy(live_buf[0..live_picture.SIZE], &picture.shown);
            @memcpy(live_buf[live_picture.SIZE..], bin_buf[live_picture.SIZE..]);
        }

        self.mutex.lock();
        defer self.mutex.unlock();
        for (&self.clients) |*slot| {
            const frame = if (with_picture and slot.live) &live_buf else &bin_buf;
            sendSnapshot(&self.client_count, slot, METERING_BACKLOG_LIMIT, frame[0..bin_len]);
        }
    }

    /// The picture between two metering frames, to the windows that asked
    /// for them; none while it shows what the last one did (silence).
    pub fn broadcastLive(self: *WsApp) void {
        if (!self.metering_enabled.load(.acquire) or !self.wantsLive()) return;
        const picture = &self.live.?;
        if (picture.draw()) self.sendLive(&picture.shown);
        var small: [SMALL_SCOPES_SIZE]u8 = undefined;
        const views = self.writeOscViews(&small);
        std.debug.assert(views + self.writeGrains(small[views..]) == small.len);
        if (std.mem.eql(u8, &small, &self.small_scopes)) return;
        self.small_scopes = small;
        self.sendLive(&small);
    }

    fn sendLive(self: *WsApp, data: []const u8) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        for (&self.clients) |*slot| {
            if (slot.live) sendSnapshot(&self.client_count, slot, LIVE_BACKLOG_LIMIT, data);
        }
    }

    /// What each oscillator plays; silence without an engine. The bytes written.
    fn writeOscViews(self: *WsApp, out: []u8) usize {
        var views = [_][osc_scope_mod.POINTS]f32{[_]f32{0.0} ** osc_scope_mod.POINTS} ** osc_scope_mod.OSC_COUNT;
        if (self.osc_scope) |scope| scope.views(&views);
        const bytes = std.mem.sliceAsBytes(&views);
        @memcpy(out[0..bytes.len], bytes);
        return bytes.len;
    }

    /// The grains of the newest note: the last picture until the next is
    /// ready; none without a scope. The bytes written.
    fn writeGrains(self: *WsApp, out: []u8) usize {
        if (self.grain_scope) |scope| {
            if (scope.take(&self.grains_shown)) |n| self.grains_shown_count = n;
        } else self.grains_shown_count = 0;
        const shown = self.grains_shown_count;
        std.mem.writeInt(u32, out[0..4], shown, .little);
        @memset(out[4..][0..GRAIN_BYTES], 0);
        @memcpy(out[4..][0 .. shown * @sizeOf(grain_scope_mod.Grain)], std.mem.sliceAsBytes(self.grains_shown[0..shown]));
        return 4 + GRAIN_BYTES;
    }

    /// One of a stream of snapshots: a client with more than `limit` bytes
    /// unread is behind and gets a later one instead of a queue. The mutex is held.
    fn sendSnapshot(client_count: *std.atomic.Value(u32), slot: *ClientSlot, limit: usize, data: []const u8) void {
        const conn = slot.conn orelse return;
        if (!conn.isClosed()) {
            if (unsentBytes(slot.fd)) |queued| if (queued > limit) return;
        }
        sendOrDrop(client_count, slot, .binary, data);
    }

    /// Client `from` wants the pictures between the metering frames, or no longer.
    fn askLive(self: *WsApp, from: ?*const anyopaque, on: bool) void {
        const who = from orelse return;
        self.mutex.lock();
        defer self.mutex.unlock();
        for (&self.clients) |*slot| {
            const conn = slot.conn orelse continue;
            if (@as(*const anyopaque, conn) == who) slot.live = on;
        }
    }

    /// Whether there are pictures to draw and a window that asked for them.
    fn wantsLive(self: *WsApp) bool {
        if (self.live == null) return false;
        self.mutex.lock();
        defer self.mutex.unlock();
        for (&self.clients) |*slot| if (slot.conn != null and slot.live) return true;
        return false;
    }

    /// Check for new CC events and broadcast as JSON text to all clients.
    /// Called from metering thread at 20 Hz. Only sends when CC sequence changes.
    pub fn broadcastCc(self: *WsApp) void {
        const seq = self.last_cc_seq.load(.acquire);
        if (seq == self.prev_cc_seq) return;
        self.prev_cc_seq = seq;

        const count = self.client_count.load(.acquire);
        if (count == 0) return;

        const cc = self.last_cc_num.load(.acquire);
        const val = self.last_cc_val.load(.acquire);
        const ch = self.last_cc_channel.load(.acquire);

        var buf: [64]u8 = undefined;
        const json = std.fmt.bufPrint(&buf, "{{\"type\":\"midi_cc\",\"cc\":{d},\"val\":{d},\"ch\":{d}}}", .{ cc, val, ch }) catch return;

        self.mutex.lock();
        defer self.mutex.unlock();
        for (&self.clients) |*slot| {
            sendOrDrop(&self.client_count, slot, .text, json);
        }
    }
};

// -- Command JSON schema ------------------------------------------------------

/// Duration of a `record` command in milliseconds. `val` is seconds and may be
/// fractional; missing or non-finite values fall back to 5 s.
fn recordDurationMs(val: ?f64) u32 {
    const secs = val orelse 5.0;
    if (!std.math.isFinite(secs)) return 5000;
    return @intFromFloat(@round(std.math.clamp(secs, 0.1, 30.0) * 1000.0));
}

/// Raw ids of all named parameters, in declaration order.
const named_param_ids: [param_fields.len]u16 = blk: {
    var ids: [param_fields.len]u16 = undefined;
    for (param_fields, 0..) |field, i| ids[i] = field.value;
    break :blk ids;
};

/// Number of raw parameters that belong to the reported state.
const raw_state_count: usize = blk: {
    var n: usize = 0;
    for (param_mod.RAW_STATE_RANGES) |range| n += range[1];
    break :blk n;
};

/// Ids of the complete state: every named parameter, then the raw buses
/// (modulation matrix, arpeggiator, chaos, second LFO, step and drawn LFO).
const state_param_ids: [param_fields.len + raw_state_count]u16 = blk: {
    // Every raw id against every named one: some 400 times 270 steps, over
    // the 100 000 once the layer's output was named (#537).
    @setEvalBranchQuota(1_000_000);
    var ids: [param_fields.len + raw_state_count]u16 = undefined;
    @memcpy(ids[0..param_fields.len], &named_param_ids);
    var n: usize = param_fields.len;
    for (param_mod.RAW_STATE_RANGES) |range| {
        for (0..range[1]) |k| {
            const id = range[0] + k;
            for (named_param_ids) |named| {
                if (named == id) @compileError("a raw state range covers a named parameter");
            }
            ids[n] = id;
            n += 1;
        }
    }
    break :blk ids;
};

/// Write `{"type":"param_values","full":true,"ids":[...],"values":[...]}` for
/// the complete state of `snap`: every named parameter and the raw buses. `full` tells the UI that this is the whole
/// state (after a reset or on request) and not the stream of morphed values,
/// so it rebuilds the controls that keep state of their own. Returns the
/// length, or 0 if `buf` is too small.
fn formatParamValues(snap: *const param_mod.ParamSnapshot, buf: []u8) usize {
    return formatParamValuesOf(snap, 0, buf);
}

/// The state of one layer: the numbers are those of the layer (layer * 1000
/// + the number within it), and what the layers share is only in layer A's.
fn formatParamValuesOf(snap: *const param_mod.ParamSnapshot, layer: usize, buf: []u8) usize {
    var stream = std.io.fixedBufferStream(buf);
    const w = stream.writer();
    w.writeAll("{\"type\":\"param_values\",\"full\":true,\"ids\":[") catch return 0;
    var first = true;
    for (state_param_ids) |id| {
        if (layer > 0 and param_mod.is_shared(id)) continue;
        if (!first) w.writeAll(",") catch return 0;
        first = false;
        w.print("{d}", .{@as(u32, @intCast(layer)) * param_mod.LAYER_STRIDE + id}) catch return 0;
    }
    w.writeAll("],\"values\":[") catch return 0;
    first = true;
    for (state_param_ids) |id| {
        if (layer > 0 and param_mod.is_shared(id)) continue;
        if (!first) w.writeAll(",") catch return 0;
        first = false;
        write_state_value(w, snap.values[id]) catch return 0;
    }
    w.writeAll("]}") catch return 0;
    return stream.pos;
}

/// The longest a value of the state is written: sign, 17 digits, the point
/// and up to six zeros in front of them, or an exponent.
const STATE_VALUE_ROOM: usize = 26;
/// Room for the whole state, whatever its values are. The message used to
/// be written into 16 KB: enough for values like 0.5, not for 650 values of
/// 17 digits (a recorded gesture, a drawn wave), and a state that did not
/// fit was not sent at all.
pub const FULL_STATE_ROOM: usize = 64 + state_param_ids.len * (5 + 1 + STATE_VALUE_ROOM + 1);

/// A value of the state as JSON, in STATE_VALUE_ROOM bytes at most. What is
/// no number (JSON has no word for it) is written as 0, and so is what is
/// too small to be one (a subnormal: a thread that has them switched off
/// takes it for zero, and written out it has 320 digits); what is very large
/// or very small with an exponent, the rest as it is read.
fn write_state_value(w: anytype, value: f64) !void {
    if (!std.math.isFinite(value)) return w.writeAll("0");
    const size = @abs(value);
    if (size < std.math.floatMin(f64)) return w.writeAll("0");
    if (size >= 1e-6 and size < 1e15) return w.print("{d}", .{value});
    return w.print("{e}", .{value});
}

/// The pitch wheel of the UI, -1 to 1, as the pitch bend of MIDI: 14 bits,
/// 8192 the middle, 0 and 16383 the ends.
pub fn pitch_bend_bytes(value: f64) ?[3]u8 {
    if (!(value >= -1.0 and value <= 1.0)) return null;
    const steps = if (value >= 0.0) value * 8191.0 else value * 8192.0;
    const raw: u16 = @intFromFloat(@round(8192.0 + steps));
    return .{ 0xE0, @intCast(raw & 0x7F), @intCast(raw >> 7) };
}

/// The modulation wheel of the UI, 0 to 1, as CC 1 (coarse) followed by
/// CC 33 (fine): 14 bits.
/// A control change on channel 1: controller `cc` to `value`, both 0 to 127.
pub fn control_change_bytes(cc: ?u32, value: ?f64) ?[3]u8 {
    const number = cc orelse return null;
    const v = value orelse return null;
    if (number > 127 or !(v >= 0.0 and v <= 127.0) or v != @round(v)) return null;
    return .{ 0xB0, @intCast(number), @intFromFloat(v) };
}

test "a control change from the WebSocket is the MIDI a device would send, and what is none is refused (#533)" {
    try std.testing.expectEqual([3]u8{ 0xB0, 64, 127 }, control_change_bytes(64, 127.0).?);
    try std.testing.expectEqual([3]u8{ 0xB0, 121, 0 }, control_change_bytes(121, 0.0).?);
    try std.testing.expectEqual(@as(?[3]u8, null), control_change_bytes(null, 1.0));
    try std.testing.expectEqual(@as(?[3]u8, null), control_change_bytes(64, null));
    try std.testing.expectEqual(@as(?[3]u8, null), control_change_bytes(128, 0.0));
    try std.testing.expectEqual(@as(?[3]u8, null), control_change_bytes(64, 128.0));
    try std.testing.expectEqual(@as(?[3]u8, null), control_change_bytes(64, 0.5));
    try std.testing.expectEqual(@as(?[3]u8, null), control_change_bytes(64, std.math.nan(f64)));
}

pub fn mod_wheel_bytes(value: f64) ?[2][3]u8 {
    if (!(value >= 0.0 and value <= 1.0)) return null;
    const raw: u16 = @intFromFloat(@round(value * 16383.0));
    return .{ .{ 0xB0, 1, @intCast(raw >> 7) }, .{ 0xB0, 33, @intCast(raw & 0x7F) } };
}

test "the wheels of the UI become MIDI: ends, middle, and what is no value" {
    try std.testing.expectEqual([3]u8{ 0xE0, 0x00, 0x40 }, pitch_bend_bytes(0.0).?);
    try std.testing.expectEqual([3]u8{ 0xE0, 0x7F, 0x7F }, pitch_bend_bytes(1.0).?);
    try std.testing.expectEqual([3]u8{ 0xE0, 0x00, 0x00 }, pitch_bend_bytes(-1.0).?);
    try std.testing.expectEqual([3]u8{ 0xE0, 0x00, 0x20 }, pitch_bend_bytes(-0.5).?);
    try std.testing.expect(pitch_bend_bytes(1.01) == null);
    try std.testing.expect(pitch_bend_bytes(std.math.nan(f64)) == null);
    try std.testing.expectEqual([2][3]u8{ .{ 0xB0, 1, 0 }, .{ 0xB0, 33, 0 } }, mod_wheel_bytes(0.0).?);
    try std.testing.expectEqual([2][3]u8{ .{ 0xB0, 1, 127 }, .{ 0xB0, 33, 127 } }, mod_wheel_bytes(1.0).?);
    try std.testing.expectEqual([2][3]u8{ .{ 0xB0, 1, 64 }, .{ 0xB0, 33, 0 } }, mod_wheel_bytes(8192.0 / 16383.0).?);
    try std.testing.expect(mod_wheel_bytes(-0.1) == null);
}

const WsCommand = struct {
    cmd: []const u8,
    id: ?u32 = null,
    id_str: ?[]const u8 = null,
    val: ?f64 = null,
    // MIDI Learn fields
    cc: ?u32 = null,
    min: ?f64 = null,
    max: ?f64 = null,
    // WP-193 Scene-Commands (scene_save/scene_recall)
    idx: ?u32 = null,
    /// The layer of a scene command (WP-499; A when not given).
    layer: ?u32 = null,
    /// A file (`audio_in_file`, #451; `sample_file`, #530).
    path: ?[]const u8 = null,
    /// The oscillator of `sample_file` (0 to 2).
    osc: ?u32 = null,
    /// Presets (#202): the bank of `preset_load` ("user", the default, or
    /// "factory", whose preset `id_str` names by its path), and what
    /// `preset_save` says about the sound (null: what the preset said before).
    bank: ?[]const u8 = null,
    category: ?[]const u8 = null,
    tags: ?[]const []const u8 = null,
    author: ?[]const u8 = null,
    description: ?[]const u8 = null,
};

// -- WsHandler: Per-connection handler (websocket.zig API contract) -----------

pub const WsHandler = struct {
    conn: *ws.server.Conn,
    app: *WsApp,

    pub fn init(h: *const ws.Handshake, conn: *ws.server.Conn, app: *WsApp) !WsHandler {
        // Only who brings the engine's token, and from a browser only the
        // UI's own pages (#536).
        const origin = h.headers.get("origin");
        switch (ws_auth.admit(h.url, origin, app.token, app.allowed_origins)) {
            .admitted => {},
            .no_token => {
                std.debug.print("WS: refused {f}: no token or a wrong one\n", .{conn.address});
                return refuse(conn, "HTTP/1.1 401 Unauthorized\r\nConnection: Close\r\nContent-Length: 0\r\n\r\n");
            },
            .foreign_origin => {
                std.debug.print("WS: refused {f}: origin {s} (--ws-allow-origin to take it)\n", .{ conn.address, origin orelse "" });
                return refuse(conn, "HTTP/1.1 403 Forbidden\r\nConnection: Close\r\nContent-Length: 0\r\n\r\n");
            },
        }
        if (!app.addClient(conn)) return refuse(conn, "HTTP/1.1 503 Service Unavailable\r\nConnection: Close\r\nContent-Length: 0\r\n\r\n");
        std.debug.print("WS: client {f} (origin {s})\n", .{ conn.address, origin orelse "none" });
        app.handlers.came();
        return .{ .conn = conn, .app = app };
    }

    /// Called by the library right after its answer to the handshake.
    pub fn afterInit(self: *WsHandler) !void {
        self.app.clientAnswered(self.conn);
    }

    /// Answer a refused handshake and let the library close without one.
    /// The library's own way (a handler's handshakeErrorResponse) does not
    /// compile in the version we use (it calls preHandOffWrite without the
    /// connection), and for an error it does not know it answers
    /// "400 unknown". Written as preHandOffWrite would, under the lock.
    pub fn refuse(conn: *ws.server.Conn, response: []const u8) error{Close} {
        conn.lock.lock();
        defer conn.lock.unlock();
        if (!conn.isClosed()) {
            var pos: usize = 0;
            while (pos < response.len) {
                const n = std.posix.write(conn.stream.handle, response[pos..]) catch break;
                if (n == 0) break;
                pos += n;
            }
        }
        return error.Close;
    }

    pub fn clientMessage(self: *WsHandler, data: []const u8) !void {
        // Check for ui_test/ui_test_result → broadcast to ALL clients (including sender)
        if (data.len > 10 and data.len < 64 * 1024) { // commands + layout data
            if (std.mem.indexOf(u8, data[0..@min(data.len, 40)], "\"ui_test")) |_| {
                self.app.broadcastTextToAll(data);
                return;
            }
        }
        var resp_buf: [RESP_BUF_SIZE]u8 = undefined;
        const resp_len = self.app.processAndTell(self.conn, data, &resp_buf);
        if (resp_len > 0) {
            try self.conn.write(resp_buf[0..resp_len]);
        }
    }

    pub fn close(self: *WsHandler) void {
        const app = self.app;
        defer app.handlers.went();
        app.removeClient(self.conn);
    }
};

// -- WsServer: Lifecycle wrapper ----------------------------------------------

pub const WsServer = struct {
    server: ws.server.Server(WsHandler),
    app: *WsApp,
    metering_thread: ?std.Thread,
    /// Set: the metering thread ends, out of its sleep too.
    metering_stop: std.Thread.ResetEvent = .{},
    listener: ws_listener.Listener,

    pub fn init(allocator: std.mem.Allocator, app: *WsApp, port: u16) !WsServer {
        return initAt(allocator, app, "0.0.0.0", port);
    }

    /// `init` on one address: a plugin's server takes only its own machine
    /// (127.0.0.1), where its window runs (#524).
    pub fn initAt(allocator: std.mem.Allocator, app: *WsApp, address: []const u8, port: u16) !WsServer {
        const memory = try ServerMemory.create(allocator);
        errdefer memory.destroy();
        var server = try ws.server.Server(WsHandler).init(memory.allocator(), .{
            .port = port,
            .address = address,
            .max_conn = LIBRARY_MAX_CONN,
            // WS BUFFER SIZES — changing these affects ALL clients and memory usage.
            // DO NOT increase for screenshots — screenshots go via local HTTP, not WS.
            // 64KB is needed for get_layout JSON responses.
            .max_message_size = 64 * 1024,
            .buffers = .{
                .small_size = 4096,
                .large_pool = 4,
                .large_size = 64 * 1024,
            },
        });
        errdefer server.deinit();

        return .{
            .server = server,
            .app = app,
            .metering_thread = null,
            .listener = .{ .memory = memory },
        };
    }

    /// Start the WebSocket server + metering broadcast thread.
    /// server.listen() blocks: it has a thread of its own (ws_listener.zig).
    pub fn start(self: *WsServer) !void {
        self.app.running.store(true, .release);

        // Start metering broadcast thread
        self.metering_stop.reset();
        self.metering_thread = try std.Thread.spawn(.{}, meteringLoop, .{ self.app, &self.metering_stop });

        self.listener.start(&self.server, self.app) catch |err| {
            self.stopMetering();
            return err;
        };
        self.app.listenToPresets(true);
    }

    fn stopMetering(self: *WsServer) void {
        self.app.running.store(false, .release);
        self.metering_stop.set();
        if (self.metering_thread) |t| t.join();
        self.metering_thread = null;
    }

    pub fn stop(self: *WsServer) void {
        self.app.running.store(false, .release);
        self.metering_stop.set();
        // Back from here, no measured preset is told any more.
        self.app.listenToPresets(false);
        self.listener.stop(&self.server);

        // Join metering thread
        if (self.metering_thread) |t| {
            t.join();
            self.metering_thread = null;
        }
    }

    pub fn deinit(self: *WsServer) void {
        self.stop();
        self.listener.deinit(&self.server);
    }
};

// -- Metering broadcast loop (dedicated thread, 20 Hz) ------------------------

/// `{"type":"audio_error","code":"nan_detected","reports":R,"detail":N}` and a
/// line in the log for what the audio thread reports: the first at once, a
/// fault that stays once a second with its reports added up.
fn drainAudioErrors(app: *WsApp) void {
    const queue = app.audio_errors orelse return;
    while (queue.pop()) |entry| app.audio_error_digest.add(entry);
    while (app.audio_error_digest.due(std.time.milliTimestamp())) |sum| {
        log.warn("audio thread: {s}, {d} reports ({d})", .{ @tagName(sum.code), sum.reports, sum.detail });
        var buf: [128]u8 = undefined;
        const text = formatAudioError(sum, &buf);
        if (text.len > 0) app.broadcastTextToAll(text);
    }
}

fn formatAudioError(sum: error_queue_mod.Digest.Sum, buf: []u8) []const u8 {
    return std.fmt.bufPrint(buf, "{{\"type\":\"audio_error\",\"code\":\"{s}\",\"reports\":{d},\"detail\":{d}}}", .{ @tagName(sum.code), sum.reports, sum.detail }) catch "";
}

test "audio errors: a report of the audio thread becomes a message for the clients" {
    var buf: [128]u8 = undefined;
    const text = formatAudioError(.{ .code = .nan_detected, .reports = 2, .detail = 3 }, &buf);
    try std.testing.expectEqualStrings("{\"type\":\"audio_error\",\"code\":\"nan_detected\",\"reports\":2,\"detail\":3}", text);
    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, text, .{});
    defer parsed.deinit();
    // The longest there can be fits.
    const longest = formatAudioError(.{ .code = .rt_setup_degraded, .reports = std.math.maxInt(u32), .detail = std.math.maxInt(u64) }, &buf);
    try std.testing.expect(longest.len > 0);
}

test "audio errors: what the audio thread pushed reaches a client once, and is out of the queue" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var state: ParamState = .{ .snapshots = undefined, .latest = undefined, .reading = undefined, .mutex = .{} };
    state.init();
    var learn = midi_learn_mod.MidiLearn{};
    var atoms = ctl_socket.makeDummyMetering();
    var wave = [_]f32{0.0} ** 512;
    var fft = [_]f32{0.0} ** 512;
    var seq = std.atomic.Value(u64).init(0);
    var notes = [_]u8{0} ** 16;
    var period = std.atomic.Value(u32).init(2667);
    var cc_num = std.atomic.Value(u8).init(0);
    var cc_val = std.atomic.Value(u8).init(0);
    var cc_channel = std.atomic.Value(u8).init(0);
    var cc_seq = std.atomic.Value(u32).init(0);
    var app = WsApp.init(&state, &learn, atoms.source(), ignore_midi, &wave, &fft, &seq, &notes, &period, &cc_num, &cc_val, &cc_channel, &cc_seq);
    defer app.history.deinit();
    const pair = try TestPair.open();
    defer pair.close();
    var conn = testConn(pair.ours);
    try std.testing.expect(app.addClient(&conn));
    app.clientAnswered(&conn);

    // Without a queue there is nothing to read.
    drainAudioErrors(&app);
    var queue: error_queue_mod.ErrorQueue = .{};
    app.audio_errors = &queue;
    for (0..3) |_| queue.push(.{ .code = .nan_detected, .detail = 2 });
    drainAudioErrors(&app);
    // The second call has nothing to tell.
    drainAudioErrors(&app);
    try std.testing.expectEqual(@as(u32, 0), queue.len());
    try WsApp.sendFrame(&conn, conn.stream.handle, .text, "end");

    const said = "{\"type\":\"audio_error\",\"code\":\"nan_detected\",\"reports\":3,\"detail\":6}";
    const wanted = [_]u8{ 0x81, said.len } ++ said ++ [_]u8{ 0x81, 3 } ++ "end";
    // All of it was written above: one read has it, and one that finds less fails instead of waiting.
    var got: [2 * wanted.len]u8 = undefined;
    try std.testing.expectEqualStrings(wanted, got[0..try std.posix.read(pair.peer, &got)]);
}

/// The sizes of the binary frames `data` holds, as the server writes them (no mask, a 16-bit length).
fn binarySizes(data: []const u8, sizes: []usize) []usize {
    var at: usize = 0;
    var n: usize = 0;
    while (at + 4 <= data.len and n < sizes.len) : (n += 1) {
        std.debug.assert(data[at] == 0x82 and data[at + 1] == 126);
        sizes[n] = std.mem.readInt(u16, data[at + 2 ..][0..2], .big);
        at += 4 + sizes[n];
    }
    return sizes[0..n];
}

test "a window that asks gets a picture between the metering frames, any other client only the frames" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var state: ParamState = .{ .snapshots = undefined, .latest = undefined, .reading = undefined, .mutex = .{} };
    state.init();
    var learn = midi_learn_mod.MidiLearn{};
    var feed = @import("meter_feed.zig").MeterFeed{};
    var notes = [_]u8{0} ** 16;
    var period = std.atomic.Value(u32).init(2667);
    var cc_num = std.atomic.Value(u8).init(0);
    var cc_val = std.atomic.Value(u8).init(0);
    var cc_channel = std.atomic.Value(u8).init(0);
    var cc_seq = std.atomic.Value(u32).init(0);
    var app = WsApp.init(&state, &learn, feed.source(), ignore_midi, &feed.waveform, &feed.fft, &feed.seq, &notes, &period, &cc_num, &cc_val, &cc_channel, &cc_seq);
    defer app.history.deinit();
    app.live = live_picture.LivePicture.init(live_picture.Ring.of(&feed.ring_l, &feed.ring_r, &feed.head), 48000);
    const window = try TestPair.open();
    defer window.close();
    const script = try TestPair.open();
    defer script.close();
    var window_conn = testConn(window.ours);
    var script_conn = testConn(script.ours);
    for ([_]*WsApp.Conn{ &window_conn, &script_conn }) |conn| {
        try std.testing.expect(app.addClient(conn));
        app.clientAnswered(conn);
    }
    const FRAME = WsApp.METERING_FRAME_SIZE;
    const PICTURE = live_picture.SIZE;
    var block = [_]f32{0.25} ** 800;
    var got: [8 * (FRAME + 4)]u8 = undefined;
    var sizes: [8]usize = undefined;

    // Nobody asked: no picture is drawn.
    feed.push(&block, &block, 0, 1);
    app.broadcastLive();
    app.broadcastMetering();
    try std.testing.expectEqualSlices(usize, &.{FRAME}, binarySizes(came(window.peer, &got), &sizes));
    try std.testing.expectEqualSlices(usize, &.{FRAME}, binarySizes(came(script.peer, &got), &sizes));

    var answer: [RESP_BUF_SIZE]u8 = undefined;
    _ = app.processCommandFrom(&window_conn, "{\"cmd\":\"live_pictures\",\"val\":1}", &answer);
    for ([_]f32{ 0.5, 0.75 }) |level| {
        @memset(&block, level);
        feed.push(&block, &block, 0, 1);
        app.broadcastLive();
        const data = came(window.peer, &got);
        try std.testing.expectEqualSlices(usize, &.{PICTURE}, binarySizes(data, &sizes));
        try std.testing.expectEqual(level, std.mem.bytesToValue(f32, data[4 + PICTURE - 4 ..][0..4]));
    }
    // The frame after it: the window's holds the picture of now, the script's what the meters published.
    @memset(&block, 0.9);
    feed.push(&block, &block, 0, 1);
    app.broadcastMetering();
    var data = came(window.peer, &got);
    try std.testing.expectEqualSlices(usize, &.{FRAME}, binarySizes(data, &sizes));
    try std.testing.expectEqual(@as(f32, 0.9), std.mem.bytesToValue(f32, data[4 + PICTURE - 4 ..][0..4]));
    data = came(script.peer, &got);
    try std.testing.expectEqualSlices(usize, &.{FRAME}, binarySizes(data, &sizes));
    try std.testing.expectEqual(@as(f32, 0.0), std.mem.bytesToValue(f32, data[4 + PICTURE - 4 ..][0..4]));

    // Nothing new to show: nothing between the frames.
    app.broadcastLive();
    try std.testing.expectEqual(@as(usize, 0), came(window.peer, &got).len);

    // A window that does not read: what waits for it stays bounded, and what it gets next is of now.
    for (0..200) |i| {
        @memset(&block, @as(f32, @floatFromInt(i)) / 200.0);
        feed.push(&block, &block, 0, 1);
        app.broadcastLive();
    }
    try std.testing.expect(binarySizes(came(window.peer, &got), &sizes).len <= 3);
    @memset(&block, 0.125);
    feed.push(&block, &block, 0, 1);
    app.broadcastLive();
    data = came(window.peer, &got);
    try std.testing.expectEqual(@as(f32, 0.125), std.mem.bytesToValue(f32, data[4 + PICTURE - 4 ..][0..4]));

    // No longer.
    _ = app.processCommandFrom(&window_conn, "{\"cmd\":\"live_pictures\",\"val\":0}", &answer);
    @memset(&block, 0.3);
    feed.push(&block, &block, 0, 1);
    app.broadcastLive();
    try std.testing.expectEqual(@as(usize, 0), came(window.peer, &got).len);
}

test "the small scopes go out between the frames while a window asks, and the engine writes nothing for them otherwise" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var state: ParamState = .{ .snapshots = undefined, .latest = undefined, .reading = undefined, .mutex = .{} };
    state.init();
    var learn = midi_learn_mod.MidiLearn{};
    var feed = @import("meter_feed.zig").MeterFeed{};
    var notes = [_]u8{0} ** 16;
    var period = std.atomic.Value(u32).init(2667);
    var cc_num = std.atomic.Value(u8).init(0);
    var cc_val = std.atomic.Value(u8).init(0);
    var cc_channel = std.atomic.Value(u8).init(0);
    var cc_seq = std.atomic.Value(u32).init(0);
    var app = WsApp.init(&state, &learn, feed.source(), ignore_midi, &feed.waveform, &feed.fft, &feed.seq, &notes, &period, &cc_num, &cc_val, &cc_channel, &cc_seq);
    defer app.history.deinit();
    app.live = live_picture.LivePicture.init(live_picture.Ring.of(&feed.ring_l, &feed.ring_r, &feed.head), 48000);
    var scope = osc_scope_mod.OscScope{};
    app.set_osc_scope(&scope);
    var grains = grain_scope_mod.GrainScope{};
    app.grain_scope = &grains;
    const pair = try TestPair.open();
    defer pair.close();
    var conn = testConn(pair.ours);
    try std.testing.expect(app.addClient(&conn));
    app.clientAnswered(&conn);
    app.askLive(&conn, true);
    var stop: std.Thread.ResetEvent = .{};
    var pace = live_picture.Pace{ .due_ns = midi_timing.nowNs() };
    // The audio thread's side: a note of 100 samples a period, and one grain.
    const Note = struct {
        fn play(s: *osc_scope_mod.OscScope, g: *grain_scope_mod.GrainScope, level: f32) void {
            // Longer than a view and what it lies behind the newest sample.
            for (0..16) |_| {
                if (s.begin_block(128)) {
                    s.follow(100);
                    s.set_pitch(0, 0.01);
                    var block: [128]f32 = undefined;
                    for (&block, 0..) |*b, i| b.* = level * @sin(0.02 * std.math.pi * @as(f32, @floatFromInt(s.block_at +% @as(u32, @intCast(i)))));
                    s.put_block(0, &block);
                }
                s.end_block();
            }
            if (!g.wanted()) return;
            g.capture(null);
            g.count = 1;
            g.grains[0] = .{ .position = level, .octaves = 0.0, .pan = 0.0, .level = 1.0 };
        }
    };
    var got: [16 * (WsApp.METERING_FRAME_SIZE + 4)]u8 = undefined;
    var sizes: [16]usize = undefined;
    // A period with nothing new sends nothing; it turns the running views on.
    try std.testing.expect(!waitPeriod(&app, &stop, &pace));
    _ = came(pair.peer, &got);
    for ([_]f32{ 0.5, 0.75 }) |level| {
        Note.play(&scope, &grains, level);
        app.broadcastLive();
        const data = came(pair.peer, &got);
        try std.testing.expectEqualSlices(usize, &.{WsApp.SMALL_SCOPES_SIZE}, binarySizes(data, &sizes));
        var values: [WsApp.SMALL_SCOPES_SIZE / 4]f32 = undefined;
        @memcpy(std.mem.sliceAsBytes(&values), data[4..][0..WsApp.SMALL_SCOPES_SIZE]);
        var peak: f32 = 0.0;
        for (values[0..osc_scope_mod.POINTS]) |v| peak = @max(peak, @abs(v));
        try std.testing.expectApproxEqAbs(level, peak, 0.01);
        try std.testing.expectEqual(@as(u32, 1), @as(u32, @bitCast(values[osc_scope_mod.OSC_COUNT * osc_scope_mod.POINTS])));
        try std.testing.expectEqual(level, values[osc_scope_mod.OSC_COUNT * osc_scope_mod.POINTS + 1]);
    }
    // No sound comes any more: the view goes on to its end, ten periods at most. Then the picture is the same, and nothing goes out.
    for (0..11) |_| app.broadcastLive();
    _ = came(pair.peer, &got);
    app.broadcastLive();
    try std.testing.expectEqual(@as(usize, 0), came(pair.peer, &got).len);

    // The window goes: the capture that runs ends, and no block is written after it.
    app.removeClient(&conn);
    try std.testing.expect(!waitPeriod(&app, &stop, &pace));
    Note.play(&scope, &grains, 0.5);
    const head = scope.head.load(.acquire);
    Note.play(&scope, &grains, 0.5);
    try std.testing.expectEqual(head, scope.head.load(.acquire));
}

test "the small scopes are written for nobody once the server has ended under a window that asks" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var state: ParamState = .{ .snapshots = undefined, .latest = undefined, .reading = undefined, .mutex = .{} };
    state.init();
    var learn = midi_learn_mod.MidiLearn{};
    var feed = @import("meter_feed.zig").MeterFeed{};
    var notes = [_]u8{0} ** 16;
    var period = std.atomic.Value(u32).init(2667);
    var cc_num = std.atomic.Value(u8).init(0);
    var cc_val = std.atomic.Value(u8).init(0);
    var cc_channel = std.atomic.Value(u8).init(0);
    var cc_seq = std.atomic.Value(u32).init(0);
    var app = WsApp.init(&state, &learn, feed.source(), ignore_midi, &feed.waveform, &feed.fft, &feed.seq, &notes, &period, &cc_num, &cc_val, &cc_channel, &cc_seq);
    defer app.history.deinit();
    app.live = live_picture.LivePicture.init(live_picture.Ring.of(&feed.ring_l, &feed.ring_r, &feed.head), 48000);
    var scope = osc_scope_mod.OscScope{};
    app.set_osc_scope(&scope);
    var grains = grain_scope_mod.GrainScope{};
    app.grain_scope = &grains;
    const pair = try TestPair.open();
    defer pair.close();
    var conn = testConn(pair.ours);
    try std.testing.expect(app.addClient(&conn));
    app.clientAnswered(&conn);
    app.askLive(&conn, true);
    var stop: std.Thread.ResetEvent = .{};
    const loop = try std.Thread.spawn(.{}, meteringLoop, .{ &app, &stop });
    var during = false;
    for (0..200) |_| {
        during = scope.live.load(.acquire);
        if (during) break;
        std.Thread.sleep(10 * std.time.ns_per_ms);
    }
    stop.set();
    loop.join();
    try std.testing.expect(during);
    try std.testing.expect(!scope.live.load(.acquire));
}

test "a metering period lasts 50 ms with and without the pictures in it" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var state: ParamState = .{ .snapshots = undefined, .latest = undefined, .reading = undefined, .mutex = .{} };
    state.init();
    var learn = midi_learn_mod.MidiLearn{};
    var feed = @import("meter_feed.zig").MeterFeed{};
    var notes = [_]u8{0} ** 16;
    var period = std.atomic.Value(u32).init(2667);
    var cc_num = std.atomic.Value(u8).init(0);
    var cc_val = std.atomic.Value(u8).init(0);
    var cc_channel = std.atomic.Value(u8).init(0);
    var cc_seq = std.atomic.Value(u32).init(0);
    var app = WsApp.init(&state, &learn, feed.source(), ignore_midi, &feed.waveform, &feed.fft, &feed.seq, &notes, &period, &cc_num, &cc_val, &cc_channel, &cc_seq);
    defer app.history.deinit();
    app.live = live_picture.LivePicture.init(live_picture.Ring.of(&feed.ring_l, &feed.ring_r, &feed.head), 48000);
    const pair = try TestPair.open();
    defer pair.close();
    var conn = testConn(pair.ours);
    try std.testing.expect(app.addClient(&conn));
    app.clientAnswered(&conn);
    var stop: std.Thread.ResetEvent = .{};
    for ([_]bool{ false, true }) |live| {
        app.askLive(&conn, live);
        const began = midi_timing.nowNs();
        var pace = live_picture.Pace{ .due_ns = began };
        for (0..4) |_| try std.testing.expect(!waitPeriod(&app, &stop, &pace));
        // Never early; how late depends on the machine, and the next period is still due at its time.
        try std.testing.expect(midi_timing.nowNs() - began >= 4 * 50 * std.time.ns_per_ms - 1000);
        try std.testing.expect(pace.due_ns - began >= 4 * 50 * std.time.ns_per_ms - 1000);
    }
    stop.set();
    var pace = live_picture.Pace{ .due_ns = midi_timing.nowNs() };
    try std.testing.expect(waitPeriod(&app, &stop, &pace));
}

/// One metering period, with the pictures in between for the windows that
/// asked. What is counted in periods below keeps its 50 ms. True: stop.
fn waitPeriod(app: *WsApp, stop: *std.Thread.ResetEvent, pace: *live_picture.Pace) bool {
    const live = app.wantsLive();
    // The oscillators' views too (osc_scope.zig): from the running ring while a window asks, and not a sample written for them otherwise.
    if (app.osc_scope) |scope| scope.set_live(live);
    const pictures: u32 = if (live) live_picture.PER_FRAME else 1;
    const interval: i64 = @intCast(METERING_INTERVAL_MS * std.time.ns_per_ms / pictures);
    for (1..pictures + 1) |nth| {
        if (stop.timedWait(pace.next(midi_timing.nowNs(), interval))) return true else |_| {}
        if (nth < pictures) app.broadcastLive();
    }
    return false;
}

fn meteringLoop(app: *WsApp, stop: *std.Thread.ResetEvent) void {
    log.info("metering broadcast thread started ({}ms interval)", .{METERING_INTERVAL_MS});
    // The engine outlives the server where a plugin's window closes: without a reader it writes nothing.
    defer if (app.osc_scope) |scope| scope.set_live(false);
    var pace = live_picture.Pace{ .due_ns = midi_timing.nowNs() };
    while (!waitPeriod(app, stop, &pace)) {
        app.broadcastMetering();
        app.broadcastCc();
        drainAudioErrors(app);
        // WP-193: Scene-Push-Queue leeren. Worker-Thread ist Producer,
        // dieser Thread ist einziger Consumer (SPSC-Regel gewahrt).
        drainSceneQueue(app);
        // Before the echoes: the values a controller moved go with them.
        drainMidiMap(app);
        drainParamEchoes(app);
        // The MSEGs: a shape that changed, where they stand (#540).
        if (app.mod_shapes) |store| if (app.mod_shown) |shown| app.shape_pusher.tick(store, shown, app.seq_shown, app, WsApp.broadcastTextToAll);
        if (app.seq_patterns) |store| app.shape_pusher.tick_patterns(store, app, WsApp.broadcastTextToAll);
        // The tuning, when it or its reference changed (#535).
        if (app.tuning) |store| app.tuning_pusher.tick(store, app.param_state, app, WsApp.broadcastTextToAll);
        // The files of the sample engines, when one changed.
        if (app.sample_loader) |l| {
            app.files_shown.lock();
            defer app.files_shown.unlock();
            app.sample_pusher.tick(l.paths, app, WsApp.broadcastTextToAll);
        }
        // The pitch of the audio input, while something uses it (#535).
        if (app.input_pitch) |ip| app.input_pitch_pusher.tick(ip, app, WsApp.broadcastTextToAll);
        // The MIDI clock: one came or went, started or stopped, its tempo.
        if (app.clock) |clock| app.clock_pusher.tick(clock, midi_timing.nowNs(), app, WsApp.broadcastTextToAll);
        // The history: idle steps close, and what it holds when that changed (#535).
        app.history.tick(nowMs());
        const undo_version = app.history.version.load(.acquire);
        if (undo_version != app.undo_sent) {
            app.undo_sent = undo_version;
            app.sendUndoStateTo(null);
        }
    }
    log.info("metering broadcast thread stopped", .{});
}

// -- The controller mappings, to the clients (#540) ------------------------------

/// Nothing told yet: the first look tells.
const MIDI_NOTHING_SENT: u32 = std.math.maxInt(u32);
/// Periods the parameter of a moved controller is sent for.
const MIDI_ECHO_PERIODS: u8 = 2;
/// The room of a `midi_map` message: 128 mappings at their longest.
const MIDI_MAP_ROOM: usize = 96 + 128 * 80;

/// `{"type":"midi_map","learning":id|null,"mappings":[{cc,id,min,max},…]}`.
fn formatMidiMap(map: *const [128]?midi_learn_mod.CcMapping, learning: ?midi_learn_mod.ParamId, buf: []u8) usize {
    var w = std.Io.Writer.fixed(buf);
    if (learning) |id| {
        w.print("{{\"type\":\"midi_map\",\"learning\":{d},\"mappings\":[", .{id}) catch return 0;
    } else {
        w.writeAll("{\"type\":\"midi_map\",\"learning\":null,\"mappings\":[") catch return 0;
    }
    var first = true;
    for (map, 0..) |entry, cc| {
        const mapping = entry orelse continue;
        if (!first) w.writeByte(',') catch return 0;
        first = false;
        w.print("{{\"cc\":{d},\"id\":{d},\"min\":{d:.4},\"max\":{d:.4}}}", .{ cc, mapping.param_id, mapping.min, mapping.max }) catch return 0;
    }
    w.writeAll("]}") catch return 0;
    return w.buffered().len;
}

/// What the clients should hear of the controllers, once a metering period:
/// the mappings and what is being learned when either changed (a learn the
/// engine finished, a mapping set or removed; until #540 nobody was told),
/// kept in the mapping file then; and the parameters a controller moved,
/// as values no client set (a knob of the UI follows its controller).
/// Values the UI sets itself are not sent back: they move no controller.
fn drainMidiMap(app: *WsApp) void {
    var map: [128]?midi_learn_mod.CcMapping = undefined;
    if (!app.midi_learn.mappings(&map)) return; // being written: the next period
    const seq = app.midi_learn.shown_seq.load(.acquire);
    const learning = app.midi_learn.learning_shown.load(.acquire);
    if (seq != app.midi_map_sent_seq or learning != app.midi_learning_sent) {
        if (app.client_count.load(.acquire) > 0) {
            var buf: [MIDI_MAP_ROOM]u8 = undefined;
            const len = formatMidiMap(&map, app.midi_learn.learning(), &buf);
            if (len > 0) app.broadcastTextToAll(buf[0..len]);
        }
        // Changed since the engine started (not the mappings it read at its start).
        if (seq != app.midi_map_sent_seq and app.midi_map_sent_seq != MIDI_NOTHING_SENT) {
            if (app.midi_map_path) |path| midi_map_file.save(path, &map) catch |err| log.warn("midi map not kept in {s}: {}", .{ path, err });
        }
        app.midi_map_sent_seq = seq;
        app.midi_learning_sent = learning;
    }
    for (map, 0..) |entry, cc| {
        const count = app.midi_learn.applied[cc].load(.acquire);
        if (count != app.midi_applied_seen[cc]) {
            app.midi_applied_seen[cc] = count;
            // The engine hands a value to the state it publishes without
            // waiting, so it may stand there a period later: sent twice.
            app.midi_echo_left[cc] = MIDI_ECHO_PERIODS;
        }
        if (app.midi_echo_left[cc] == 0) continue;
        app.midi_echo_left[cc] -= 1;
        const mapping = entry orelse continue;
        const named = param_mod.numbered(mapping.param_id) orelse continue;
        const state = app.stateOf(named.layer) orelse continue;
        app.echoes.note_held(state, named.layer, @intFromEnum(named.id));
    }
}

// -- What one client set, to the others (#537) ---------------------------------

fn drainParamEchoes(app: *WsApp) void {
    var taken: ParamEchoes.Taken = .{};
    app.echoes.take(&taken);
    if (taken.count == 0 or app.client_count.load(.acquire) == 0) return;
    var buf: [16 * 1024]u8 = undefined;
    app.mutex.lock();
    defer app.mutex.unlock();
    for (&app.clients) |*slot| {
        const conn = slot.conn orelse continue;
        const len = ParamEchoes.format_for(&taken, conn, &buf);
        if (len > 0) WsApp.sendOrDrop(&app.client_count, slot, .text, buf[0..len]);
    }
}

// -- WP-193: Scene-Push-Queue Consumer ----------------------------------------

fn drainSceneQueue(app: *WsApp) void {
    var buf: [4096]u8 = undefined;
    while (app.push_queue.pop()) |ev| {
        switch (ev) {
            .scene_state => |s| {
                const json = std.fmt.bufPrint(
                    &buf,
                    "{{\"type\":\"scene_state\",\"layer\":{d},\"saved\":[{s},{s},{s},{s}],\"dominant\":{d},\"all_saved\":{s}}}",
                    .{
                        s.layer,
                        if (s.saved[0]) "true" else "false",
                        if (s.saved[1]) "true" else "false",
                        if (s.saved[2]) "true" else "false",
                        if (s.saved[3]) "true" else "false",
                        s.dominant,
                        if (s.all_saved) "true" else "false",
                    },
                ) catch continue;
                app.broadcastTextToAll(json);
            },
            .param_values => |pv| {
                // {"type":"param_values","ids":[...],"values":[...]}
                var fbs = std.io.fixedBufferStream(&buf);
                const w = fbs.writer();
                w.writeAll("{\"type\":\"param_values\",\"ids\":[") catch continue;
                var i: usize = 0;
                while (i < pv.count) : (i += 1) {
                    if (i > 0) w.writeByte(',') catch continue;
                    std.fmt.format(w, "{d}", .{pv.ids[i]}) catch continue;
                }
                w.writeAll("],\"values\":[") catch continue;
                i = 0;
                while (i < pv.count) : (i += 1) {
                    if (i > 0) w.writeByte(',') catch continue;
                    std.fmt.format(w, "{d:.6}", .{pv.values[i]}) catch continue;
                }
                w.writeAll("]}") catch continue;
                app.broadcastTextToAll(fbs.getWritten());
            },
        }
    }
}

// -- WP-193: Notifier-Factory -------------------------------------------------
// Scene-Worker-Thread ruft Callbacks SYNC auf (ist Producer der SPSC-Queue).
// broadcastTextToAll wird im Metering-Thread gerufen — Sender-Thread bleibt
// konsistent mit dem bestehenden Metering-Broadcast-Pfad.

fn notifier_on_state(ctx: ?*anyopaque, sm: *const scenes_mod.SceneManager, event_json: []const u8) void {
    const app = opaquePtrCast(*WsApp, ctx) orelse return;
    _ = event_json; // der Worker gibt schon einen JSON-String, wir lesen aber aus sm direkt
    app.emit_scene_state(sm);
}

fn notifier_on_values(ctx: ?*anyopaque, ids: []const u16, values: []const f64) void {
    const app = opaquePtrCast(*WsApp, ctx) orelse return;
    std.debug.assert(ids.len == values.len);
    std.debug.assert(ids.len <= scenes_mod.PUSH_COUNT);
    var ev = PushEvent{ .param_values = .{
        .count = @intCast(ids.len),
        .ids = undefined,
        .values = undefined,
    } };
    for (ids, 0..) |id, i| ev.param_values.ids[i] = id;
    for (values, 0..) |v, i| ev.param_values.values[i] = v;
    _ = app.push_queue.push(ev); // drop-on-full: nächster Tick liefert neue Werte
}

fn opaquePtrCast(comptime T: type, ptr: ?*anyopaque) ?T {
    const p = ptr orelse return null;
    return @ptrCast(@alignCast(p));
}

/// Baut einen SceneStateNotifier, der in die WsApp-Push-Queue schreibt.
/// Standalone-Pfad ruft das nach WsApp-Init + Engine-Init auf.
pub fn make_notifier(app: *WsApp) scenes_mod.SceneStateNotifier {
    return .{
        .ctx = app,
        .on_state = notifier_on_state,
        .on_values = notifier_on_values,
    };
}

// -- JSON response helpers (zero-alloc) ----------------------------------------

/// `{"ok":false,"error":…}`, the message as a JSON string: a message with a
/// quote or a backslash made the reply no JSON, and the UI dropped it (#540).
/// `{"cmd":"audio_in_file","path":"/abs/speech.wav"}`: the vocoders hear
/// that WAV file from now on, from its start and over again (16 or 24-bit
/// PCM or 32-bit float at the engine's rate, its channels summed);
/// `"path":"off"` or none: the live input again, or silence (#451).
fn audioInFileReply(audio_in: ?*audio_in_mod.AudioIn, rate: u32, cmd: WsCommand, buf: []u8) usize {
    const in = audio_in orelse return writeError(buf, "audio_in_file: this engine has no modulator input");
    const path = cmd.path;
    const off = path == null or std.mem.eql(u8, path.?, "off");
    in.set_file(if (off) null else path, rate) catch |err| return writeError(buf, switch (err) {
        error.FileNotFound => "audio_in_file: no such file",
        error.WrongRate => "audio_in_file: the file is not at the engine's sample rate",
        error.UnsupportedFormat => "audio_in_file: only 16 or 24-bit PCM or 32-bit float WAV",
        error.NotWave => "audio_in_file: not a WAV file",
        error.Empty => "audio_in_file: the file holds no samples",
        error.OutOfMemory => "audio_in_file: out of memory",
        else => "audio_in_file: the file could not be read",
    });
    return writeOk(buf, if (off) "audio_in_file off" else "audio_in_file");
}

fn writeError(buf: []u8, msg: []const u8) usize {
    const result = std.fmt.bufPrint(buf, "{{\"ok\":false,\"error\":{f}}}", .{std.json.fmt(msg, .{})}) catch return 0;
    return result.len;
}

test "an error reply is JSON whatever its message holds (#540)" {
    var buf: [256]u8 = undefined;
    const len = writeError(&buf, "a \"quoted\" \\ word");
    const parsed = try std.json.parseFromSlice(struct { ok: bool, @"error": []const u8 }, std.testing.allocator, buf[0..len], .{});
    defer parsed.deinit();
    try std.testing.expect(!parsed.value.ok);
    try std.testing.expectEqualStrings("a \"quoted\" \\ word", parsed.value.@"error");
}

/// The room of a `preset_list` message: every name of `LIST_MAX` at its
/// longest, with its time.
const PRESET_LIST_ROOM: usize = preset_library.LIST_ROOM;

/// `{"ok":true,"action":…,"name":…}`: which preset a command did.
fn writePresetOk(buf: []u8, action: []const u8, name: []const u8) usize {
    var w = std.Io.Writer.fixed(buf);
    w.print("{{\"ok\":true,\"action\":\"{s}\",\"name\":{f}}}", .{ action, std.json.fmt(name, .{}) }) catch return writeError(buf, "preset: reply too long");
    return w.buffered().len;
}

fn presetError(err: preset_library.Error) []const u8 {
    return switch (err) {
        error.InvalidName => "preset: the name is empty or longer than 64 bytes, starts with a dot or a space, or holds a slash, backslash, quote or control character",
        error.InvalidMeta => "preset: a category or tag the library does not have, or an author or description too long",
        error.NotFound => "preset: no preset of that name",
        error.TooLarge => "preset: the file is larger than any state",
        error.NotAState => "preset: the file holds no state this engine reads",
        error.Io => "preset: the preset folder cannot be read or written",
    };
}

/// The file the vocoders hear, by its name without its folder; none: the
/// live input, or silence.
pub const AudioInShown = struct {
    pub const NAME_ROOM: usize = 128;
    name: [NAME_ROOM]u8 = undefined,
    name_len: usize = 0,

    /// After a successful `audio_in_file`.
    pub fn note(self: *AudioInShown, path: ?[]const u8) void {
        const p = path orelse "off";
        self.name_len = 0;
        if (std.mem.eql(u8, p, "off")) return;
        const name = std.fs.path.basename(p);
        self.name_len = @min(name.len, self.name.len);
        // Not within a letter of more than one byte.
        while (self.name_len < name.len and self.name_len > 0 and name[self.name_len] & 0xC0 == 0x80) self.name_len -= 1;
        @memcpy(self.name[0..self.name_len], name[0..self.name_len]);
    }

    /// `{"type":"audio_in_state","file":"speech.wav"}`, or null for none.
    pub fn format(self: *const AudioInShown, buf: []u8) []const u8 {
        const file: ?[]const u8 = if (self.name_len > 0) self.name[0..self.name_len] else null;
        return std.fmt.bufPrint(buf, "{{\"type\":\"audio_in_state\",\"file\":{f}}}", .{std.json.fmt(file, .{})}) catch "";
    }
};

test "audio in state: the name of the file the vocoders hear, null without one, whole letters at the longest" {
    var shown = AudioInShown{};
    var buf: [AudioInShown.NAME_ROOM * 6 + 64]u8 = undefined;
    try std.testing.expectEqualStrings("{\"type\":\"audio_in_state\",\"file\":null}", shown.format(&buf));
    shown.note("/x/y/speech \"a\".wav");
    try std.testing.expectEqualStrings("{\"type\":\"audio_in_state\",\"file\":\"speech \\\"a\\\".wav\"}", shown.format(&buf));
    shown.note("off");
    try std.testing.expectEqualStrings("{\"type\":\"audio_in_state\",\"file\":null}", shown.format(&buf));
    shown.note("/x/a" ++ "\u{e4}" ** AudioInShown.NAME_ROOM);
    try std.testing.expect(std.unicode.utf8ValidateSlice(shown.name[0..shown.name_len]));
    try std.testing.expectEqual(AudioInShown.NAME_ROOM - 1, shown.name_len);
    // A name of letters that JSON writes in six bytes each still fits.
    shown.note("/x/" ++ "\x01" ** AudioInShown.NAME_ROOM);
    try std.testing.expect(shown.format(&buf).len > 0);
    shown.note(null);
    try std.testing.expectEqualStrings("{\"type\":\"audio_in_state\",\"file\":null}", shown.format(&buf));
}

fn writeOk(buf: []u8, action: []const u8) usize {
    const result = std.fmt.bufPrint(buf, "{{\"ok\":true,\"action\":\"{s}\"}}", .{action}) catch return 0;
    return result.len;
}

// -- Tests --------------------------------------------------------------------

test "command parse: set_param numeric" {
    // Can't instantiate full WsApp without engine, just test JSON parse + helpers
    var buf: [256]u8 = undefined;
    const len = writeOk(&buf, "param_set");
    try std.testing.expect(len > 0);
    const json = buf[0..len];
    try std.testing.expect(std.mem.indexOf(u8, json, "\"ok\":true") != null);
}

test "command parse: error response" {
    var buf: [256]u8 = undefined;
    const len = writeError(&buf, "test error");
    try std.testing.expect(len > 0);
    const json = buf[0..len];
    try std.testing.expect(std.mem.indexOf(u8, json, "\"error\":\"test error\"") != null);
}

test "param name lookup" {
    try std.testing.expectEqual(ParamID.filter_cutoff, lookupParamId("filter_cutoff").?);
    try std.testing.expect(lookupParamId("nonexistent") == null);
}

test "param id to name" {
    try std.testing.expectEqualStrings("filter_cutoff", paramIdName(.filter_cutoff).?);
}

// -- WP-193 PushQueue Tests --------------------------------------------------

test "PushQueue: push + pop FIFO" {
    var q: PushQueue = .{};
    const ev1 = PushEvent{ .scene_state = .{ .saved = .{ true, false, false, false }, .dominant = 0, .all_saved = false } };
    const ev2 = PushEvent{ .scene_state = .{ .saved = .{ true, true, false, false }, .dominant = 1, .all_saved = false } };
    try std.testing.expect(q.push(ev1));
    try std.testing.expect(q.push(ev2));

    const out1 = q.pop() orelse return error.ExpectedEvent;
    try std.testing.expectEqual(@as(u2, 0), out1.scene_state.dominant);
    const out2 = q.pop() orelse return error.ExpectedEvent;
    try std.testing.expectEqual(@as(u2, 1), out2.scene_state.dominant);
    try std.testing.expect(q.pop() == null);
}

test "PushQueue: drop-on-full" {
    var q: PushQueue = .{};
    const ev = PushEvent{ .scene_state = .{ .saved = .{ false, false, false, false }, .dominant = 0, .all_saved = false } };
    // A bounded queue after Vyukov (#537): every one of its slots holds an
    // event (the ring before kept one free to tell full from empty).
    var ok_count: u32 = 0;
    for (0..PUSH_QUEUE_CAPACITY) |_| {
        if (q.push(ev)) ok_count += 1;
    }
    try std.testing.expectEqual(PUSH_QUEUE_CAPACITY, ok_count);
    // Weiterer Push schlaegt fehl (queue full)
    try std.testing.expect(!q.push(ev));
}

test "PushQueue: five threads push parameter values at once, none of them is torn, lost or out of its writer's order" {
    const q = try std.testing.allocator.create(PushQueue);
    defer std.testing.allocator.destroy(q);
    q.* = .{};
    const per_writer: u32 = 2000;
    // Set before the writers are joined: a queue that stayed full would keep them.
    var over = std.atomic.Value(bool).init(false);
    var threads: [5]std.Thread = undefined;
    for (&threads, 0..) |*t, w| {
        t.* = try std.Thread.spawn(.{}, struct {
            fn run(queue: *PushQueue, writer: u16, done: *const std.atomic.Value(bool)) void {
                var n: u32 = 0;
                while (n < per_writer and !done.load(.monotonic)) {
                    // Every one of its 600 bytes says who wrote it and which it is.
                    var ev = PushEvent{ .param_values = .{ .count = 1, .ids = undefined, .values = undefined } };
                    @memset(&ev.param_values.ids, writer);
                    @memset(&ev.param_values.values, @floatFromInt(n));
                    if (queue.push(ev)) n += 1 else std.atomic.spinLoopHint();
                }
            }
        }.run, .{ q, @as(u16, @intCast(w)), &over });
    }
    var seen = [_]u32{0} ** 5;
    var total: u32 = 0;
    var torn: u32 = 0;
    var empty: u64 = 0;
    // A lost event would leave this waiting: a thousand million empty looks are many seconds.
    while (total < 5 * per_writer and empty < 1_000_000_000) {
        const ev = q.pop() orelse {
            empty += 1;
            std.atomic.spinLoopHint();
            continue;
        };
        empty = 0;
        total += 1;
        const pv = ev.param_values;
        const writer = pv.ids[0];
        if (writer >= 5) {
            torn += 1;
            continue;
        }
        const whole = std.mem.allEqual(u16, &pv.ids, writer) and std.mem.allEqual(f64, &pv.values, @floatFromInt(seen[writer]));
        if (!whole) torn += 1;
        seen[writer] += 1;
    }
    over.store(true, .monotonic);
    for (&threads) |*t| t.join();
    std.debug.print("\n    [audio thread] five writers, {d} events: {d} taken, {d} torn or out of order\n", .{ 5 * per_writer, total, torn });
    try std.testing.expectEqual(@as(u32, 0), torn);
    try std.testing.expectEqual(5 * per_writer, total);
    try std.testing.expect(!q.ready());
}

test "PushQueue: param_values roundtrip preserves count/ids/values" {
    var q: PushQueue = .{};
    var ev = PushEvent{ .param_values = .{ .count = 3, .ids = undefined, .values = undefined } };
    ev.param_values.ids[0] = 10;
    ev.param_values.ids[1] = 210;
    ev.param_values.ids[2] = 212;
    ev.param_values.values[0] = 1.5;
    ev.param_values.values[1] = 0.5;
    ev.param_values.values[2] = 1.0;
    try std.testing.expect(q.push(ev));

    const out = q.pop() orelse return error.ExpectedEvent;
    try std.testing.expectEqual(@as(u8, 3), out.param_values.count);
    try std.testing.expectEqual(@as(u16, 10), out.param_values.ids[0]);
    try std.testing.expectEqual(@as(u16, 210), out.param_values.ids[1]);
    try std.testing.expectEqual(@as(u16, 212), out.param_values.ids[2]);
    try std.testing.expectApproxEqAbs(@as(f64, 1.5), out.param_values.values[0], 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 0.5), out.param_values.values[1], 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 1.0), out.param_values.values[2], 1e-9);
}

test "formatParamValues lists every named parameter once" {
    var snap = param_mod.ParamSnapshot.init_defaults();
    // A raw parameter: the amount of the third slot of the modulation matrix.
    snap.values[param_mod.MOD_MATRIX_BASE + 2 * param_mod.MOD_MATRIX_SLOT_STRIDE + 2] = 0.75;
    var buf: [16 * 1024]u8 = undefined;
    const len = formatParamValues(&snap, &buf);
    try std.testing.expect(len > 0);
    const json = buf[0..len];
    try std.testing.expect(std.mem.startsWith(u8, json, "{\"type\":\"param_values\",\"full\":true,\"ids\":["));
    try std.testing.expect(std.mem.endsWith(u8, json, "]}"));

    const parsed = try std.json.parseFromSlice(struct {
        type: []const u8,
        full: bool,
        ids: []const u32,
        values: []const f64,
    }, std.testing.allocator, json, .{});
    defer parsed.deinit();
    try std.testing.expectEqual(param_fields.len + raw_state_count, parsed.value.ids.len);
    try std.testing.expectEqual(parsed.value.ids.len, parsed.value.values.len);
    var seen = [_]bool{false} ** param_mod.PARAM_COUNT;
    for (parsed.value.ids, parsed.value.values) |id, value| {
        try std.testing.expectEqual(snap.values[id], value);
        try std.testing.expect(!seen[id]);
        seen[id] = true;
    }
    // The raw buses are part of the state: modulation matrix, second LFO, drawn LFO.
    try std.testing.expect(seen[228] and seen[130] and seen[463]);
}

fn ignore_midi(_: *const [3]u8) void {}

test "buffer size: a command goes to what plays and says what it answered; without one, or with no size, it is refused" {
    var state: ParamState = .{ .snapshots = undefined, .latest = undefined, .reading = undefined, .mutex = .{} };
    state.init();
    var learn = midi_learn_mod.MidiLearn{};
    var atoms = ctl_socket.makeDummyMetering();
    var wave = [_]f32{0.0} ** 512;
    var fft = [_]f32{0.0} ** 512;
    var seq = std.atomic.Value(u64).init(0);
    var notes = [_]u8{0} ** 16;
    var period = std.atomic.Value(u32).init(0);
    var cc_num = std.atomic.Value(u8).init(0);
    var cc_val = std.atomic.Value(u8).init(0);
    var cc_channel = std.atomic.Value(u8).init(0);
    var cc_seq = std.atomic.Value(u32).init(0);
    var app = WsApp.init(&state, &learn, atoms.source(), ignore_midi, &wave, &fft, &seq, &notes, &period, &cc_num, &cc_val, &cc_channel, &cc_seq);
    var buf: [512]u8 = undefined;
    const said = struct {
        fn ok(a: *WsApp, out: []u8, command: []const u8) bool {
            return std.mem.indexOf(u8, out[0..a.processCommand(command, out)], "\"ok\":true") != null;
        }
    }.ok;
    // In a plugin the buffer is the host's.
    try std.testing.expect(!said(&app, &buf, "{\"cmd\":\"set_buffer_size\",\"val\":256}"));
    try std.testing.expect(!said(&app, &buf, "{\"cmd\":\"set_buffer_periods\",\"val\":2}"));
    const Server = struct {
        takes: bool = true,
        frames: u32 = 0,
        fn ask(ctx: *anyopaque, frames: u32) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (self.takes) self.frames = frames;
            return self.takes;
        }
        fn ask_periods(_: *anyopaque, _: u32) audio_period.PeriodControl.Periods {
            return .not_ours;
        }
    };
    var server = Server{};
    app.period_control = .{ .ctx = &server, .ask = Server.ask, .ask_periods = Server.ask_periods };
    try std.testing.expect(said(&app, &buf, "{\"cmd\":\"set_buffer_size\",\"val\":256}"));
    try std.testing.expectEqual(@as(u32, 256), server.frames);
    // No size of a buffer: none of them reaches it, and none takes the engine down.
    for ([_][]const u8{ "0", "-64", "100", "64.5", "1e30" }) |value| {
        var command: [64]u8 = undefined;
        try std.testing.expect(!said(&app, &buf, try std.fmt.bufPrint(&command, "{{\"cmd\":\"set_buffer_size\",\"val\":{s}}}", .{value})));
    }
    try std.testing.expectEqual(@as(u32, 256), server.frames);
    try std.testing.expect(!said(&app, &buf, "{\"cmd\":\"set_buffer_periods\",\"val\":2}"));
    server.takes = false;
    try std.testing.expect(!said(&app, &buf, "{\"cmd\":\"set_buffer_size\",\"val\":512}"));
}

test "engine_info says how the engine was built, how many voices it has and what period it runs at (#547, #538)" {
    var state: ParamState = .{ .snapshots = undefined, .latest = undefined, .reading = undefined, .mutex = .{} };
    state.init();
    var learn = midi_learn_mod.MidiLearn{};
    var atoms = ctl_socket.makeDummyMetering();
    var wave = [_]f32{0.0} ** 512;
    var fft = [_]f32{0.0} ** 512;
    var seq = std.atomic.Value(u64).init(0);
    var notes = [_]u8{0} ** 16;
    var period = std.atomic.Value(u32).init(2667);
    var cc_num = std.atomic.Value(u8).init(0);
    var cc_val = std.atomic.Value(u8).init(0);
    var cc_channel = std.atomic.Value(u8).init(0);
    var cc_seq = std.atomic.Value(u32).init(0);
    var app = WsApp.init(&state, &learn, atoms.source(), ignore_midi, &wave, &fft, &seq, &notes, &period, &cc_num, &cc_val, &cc_channel, &cc_seq);
    app.sample_rate = 48000;
    var buf: [256]u8 = undefined;
    var expected: [256]u8 = undefined;
    // Without a period atomic (a backend that does not report one): 0.
    var len = app.processCommand("{\"cmd\":\"engine_info\"}", &buf);
    var want = try std.fmt.bufPrint(&expected, "{{\"cmd\":\"engine_info\",\"build\":\"{s}\",\"commit\":{f},\"built\":0,\"voices\":{d},\"period_frames\":0,\"latency_us\":2667,\"sample_rate\":48000}}", .{ @tagName(builtin.mode), std.json.fmt(build_options.commit, .{}), voice_mod.MAX_VOICES });
    try std.testing.expectEqualStrings(want, buf[0..len]);
    // The period as the device runs it, apart from what is queued: 64
    // frames in two periods are 2667 us of latency, not 1333.
    var period_frames = std.atomic.Value(u32).init(64);
    app.audio_period_frames = &period_frames;
    len = app.processCommand("{\"cmd\":\"engine_info\"}", &buf);
    want = try std.fmt.bufPrint(&expected, "{{\"cmd\":\"engine_info\",\"build\":\"{s}\",\"commit\":{f},\"built\":0,\"voices\":{d},\"period_frames\":64,\"latency_us\":2667,\"sample_rate\":48000}}", .{ @tagName(builtin.mode), std.json.fmt(build_options.commit, .{}), voice_mod.MAX_VOICES });
    // A commit is named: from git, or `-Dcommit`, or "unknown".
    try std.testing.expect(build_options.commit.len > 0);
    try std.testing.expectEqualStrings(want, buf[0..len]);
}

test "every command the dispatcher knows says what it does to the host's state, and the table names no command it does not know (#535)" {
    // The dispatcher's own text: each `cmd.cmd, "name"` it compares.
    const source = @embedFile("ws_server.zig");
    const from = std.mem.indexOf(u8, source, "fn dispatch(self: *WsApp").?;
    const to = from + std.mem.indexOf(u8, source[from..], "unknown command").?;
    const needle = "cmd.cmd, \"";
    var known: usize = 0;
    var at = from;
    while (std.mem.indexOfPos(u8, source[0..to], at, needle)) |hit| {
        const begin = hit + needle.len;
        const end = std.mem.indexOfScalarPos(u8, source, begin, '"').?;
        const name = source[begin..end];
        if (effect_of(name) == null) {
            std.debug.print("command '{s}' is not in COMMAND_EFFECTS: decide what it does to the host's state\n", .{name});
            return error.CommandWithoutEffect;
        }
        known += 1;
        at = end;
    }
    try std.testing.expect(known >= COMMAND_EFFECTS.len);
    for (COMMAND_EFFECTS) |c| {
        var quoted: [64]u8 = undefined;
        const q = try std.fmt.bufPrint(&quoted, "cmd.cmd, \"{s}\"", .{c.name});
        if (std.mem.indexOf(u8, source[from..to], q) == null) {
            std.debug.print("COMMAND_EFFECTS names '{s}', which the dispatcher does not know\n", .{c.name});
            return error.EffectWithoutCommand;
        }
    }
}

test "a plugin's window: a command that changes the state tells the host, once; a question, a parameter and a refused command do not (#535)" {
    var state: ParamState = .{ .snapshots = undefined, .latest = undefined, .reading = undefined, .mutex = .{} };
    state.init();
    var learn = midi_learn_mod.MidiLearn{};
    var atoms = ctl_socket.makeDummyMetering();
    var wave = [_]f32{0.0} ** 512;
    var fft = [_]f32{0.0} ** 512;
    var seq = std.atomic.Value(u64).init(0);
    var notes = [_]u8{0} ** 16;
    var period = std.atomic.Value(u32).init(2667);
    var cc_num = std.atomic.Value(u8).init(0);
    var cc_val = std.atomic.Value(u8).init(0);
    var cc_channel = std.atomic.Value(u8).init(0);
    var cc_seq = std.atomic.Value(u32).init(0);
    var app = WsApp.init(&state, &learn, atoms.source(), ignore_midi, &wave, &fft, &seq, &notes, &period, &cc_num, &cc_val, &cc_channel, &cc_seq);
    const Count = struct {
        dirty: u32 = 0,
        fn midi(_: *anyopaque, _: *const [3]u8) void {}
        fn gesture(_: *anyopaque, _: u8, _: u16, _: bool) void {}
        fn changed(_: *anyopaque) void {}
        fn state_changed(ctx: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.dirty += 1;
        }
    };
    var count = Count{};
    app.plugin = .{ .ctx = &count, .midi = Count.midi, .gesture = Count.gesture, .changed = Count.changed, .state_changed = Count.state_changed };
    var buf: [RESP_BUF_SIZE]u8 = undefined;
    _ = app.processCommand("{\"cmd\":\"ping\"}", &buf);
    _ = app.processCommand("{\"cmd\":\"set_param\",\"id\":1,\"val\":0.5}", &buf);
    _ = app.processCommand("{\"cmd\":\"note_on\",\"note\":60,\"vel\":100}", &buf);
    try std.testing.expectEqual(@as(u32, 0), count.dirty);
    // Refused (no stores without an engine): nothing changed.
    const refused = app.processCommand("{\"cmd\":\"mseg_set\",\"layer\":0,\"idx\":0,\"points\":[]}", &buf);
    try std.testing.expect(std.mem.indexOf(u8, buf[0..refused], "\"ok\":false") != null);
    try std.testing.expectEqual(@as(u32, 0), count.dirty);
    // INIT: the whole patch.
    const done = app.processCommand("{\"cmd\":\"reset\"}", &buf);
    try std.testing.expect(std.mem.indexOf(u8, buf[0..done], "\"ok\":true") != null);
    try std.testing.expectEqual(@as(u32, 1), count.dirty);
}

test "set_param: whatever number a client sends, every parameter stays within its range, and what is no number or no choice changes nothing" {
    var state: ParamState = .{ .snapshots = undefined, .latest = undefined, .reading = undefined, .mutex = .{} };
    state.init();
    var learn = midi_learn_mod.MidiLearn{};
    var atoms = ctl_socket.makeDummyMetering();
    var wave = [_]f32{0.0} ** 512;
    var fft = [_]f32{0.0} ** 512;
    var seq = std.atomic.Value(u64).init(0);
    var notes = [_]u8{0} ** 16;
    var period = std.atomic.Value(u32).init(2667);
    var cc_num = std.atomic.Value(u8).init(0);
    var cc_val = std.atomic.Value(u8).init(0);
    var cc_channel = std.atomic.Value(u8).init(0);
    var cc_seq = std.atomic.Value(u32).init(0);
    var app = WsApp.init(&state, &learn, atoms.source(), ignore_midi, &wave, &fft, &seq, &notes, &period, &cc_num, &cc_val, &cc_channel, &cc_seq);
    var buf: [RESP_BUF_SIZE]u8 = undefined;
    var line: [96]u8 = undefined;
    const client: u32 = 0;
    for (std.enums.values(param_mod.ParamID)) |number| {
        const id = param_mod.numbered(@intFromEnum(number)).?.id; // the quality has two numbers
        const s = param_mod.spec(id);
        for ([_]struct { text: []const u8, want: f64 }{ .{ .text = "1e999", .want = s.max }, .{ .text = "-1e999", .want = s.min }, .{ .text = "1e30", .want = s.max }, .{ .text = "-1e30", .want = s.min } }) |sent| {
            const before = state.latest_value(@intFromEnum(id));
            const cmd = try std.fmt.bufPrint(&line, "{{\"cmd\":\"set_param\",\"id\":{d},\"val\":{s}}}", .{ @intFromEnum(number), sent.text });
            const len = app.processCommandFrom(&client, cmd, &buf);
            const taken = std.mem.indexOf(u8, buf[0..len], "\"ok\":true") != null;
            const now = state.read_snapshot().values[@intFromEnum(id)];
            // A number too large for the reader of the command may be refused;
            // then the parameter keeps what it has.
            if (param_mod.is_choice(id)) try std.testing.expect(!taken);
            try std.testing.expectEqual(if (taken) sent.want else before, now);
            try std.testing.expect(now >= s.min and now <= s.max);
        }
    }

    // A choice, an amount and a switch, each from a value of its own: the
    // output that is none is refused, the voices are held at the most there
    // are, and what is over on is on.
    for ([_]struct { id: ParamID, from: f64, ask: f64, taken: bool, want: f64 }{
        .{ .id = .layer_output, .from = 3.0, .ask = 99.0, .taken = false, .want = 3.0 },
        .{ .id = .osc1_uni_count, .from = 5.0, .ask = 99.0, .taken = true, .want = 16.0 },
        .{ .id = .layer_on, .from = 0.0, .ask = 127.0, .taken = true, .want = 1.0 },
    }) |case| {
        state.set_param(case.id, case.from);
        const len = app.processCommandFrom(&client, try std.fmt.bufPrint(&line, "{{\"cmd\":\"set_param\",\"id\":{d},\"val\":{d}}}", .{ @intFromEnum(case.id), case.ask }), &buf);
        try std.testing.expectEqual(case.taken, std.mem.indexOf(u8, buf[0..len], "\"ok\":true") != null);
        try std.testing.expectEqual(case.want, state.latest_value(@intFromEnum(case.id)));
    }

    // By its name alone, the whole name: nothing shorter, longer or written otherwise.
    const detune = @intFromEnum(ParamID.osc1_detune);
    _ = app.processCommand("{\"cmd\":\"set_param\",\"id_str\":\"osc1_detune\",\"val\":5}", &buf);
    try std.testing.expectEqual(@as(f64, 5.0), state.latest_value(detune));
    var long: [300]u8 = undefined;
    @memset(&long, 'a');
    @memcpy(long[0.."osc1_detune".len], "osc1_detune");
    var named: [400]u8 = undefined;
    for ([_][]const u8{ "osc1_detun", "osc1_detuneX", "OSC1_DETUNE", "", "osc1_detune\\u0000", &long }) |name| {
        const len = app.processCommand(try std.fmt.bufPrint(&named, "{{\"cmd\":\"set_param\",\"id_str\":\"{s}\",\"val\":-50}}", .{name}), &buf);
        try std.testing.expect(std.mem.indexOf(u8, buf[0..len], "\"ok\":true") == null);
        try std.testing.expectEqual(@as(f64, 5.0), state.latest_value(detune));
    }
    const neither = app.processCommand("{\"cmd\":\"set_param\",\"val\":1}", &buf);
    try std.testing.expect(std.mem.indexOf(u8, buf[0..neither], "requires 'id' or 'id_str'") != null);
}

test "mseg_set and seq_set are answered with what plays; get gives it back; too much is refused (#540)" {
    var state: ParamState = .{ .snapshots = undefined, .latest = undefined, .reading = undefined, .mutex = .{} };
    state.init();
    var learn = midi_learn_mod.MidiLearn{};
    var atoms = ctl_socket.makeDummyMetering();
    var wave = [_]f32{0.0} ** 512;
    var fft = [_]f32{0.0} ** 512;
    var seq = std.atomic.Value(u64).init(0);
    var notes = [_]u8{0} ** 16;
    var period = std.atomic.Value(u32).init(2667);
    var cc_num = std.atomic.Value(u8).init(0);
    var cc_val = std.atomic.Value(u8).init(0);
    var cc_channel = std.atomic.Value(u8).init(0);
    var cc_seq = std.atomic.Value(u32).init(0);
    var app = WsApp.init(&state, &learn, atoms.source(), ignore_midi, &wave, &fft, &seq, &notes, &period, &cc_num, &cc_val, &cc_channel, &cc_seq);
    var buf: [RESP_BUF_SIZE]u8 = undefined;
    // Without the engine's stores: an error, not a crash.
    var len = app.processCommand("{\"cmd\":\"mseg_get\",\"layer\":0,\"idx\":0}", &buf);
    try std.testing.expect(std.mem.indexOf(u8, buf[0..len], "\"ok\":false") != null);
    const shapes = try std.testing.allocator.create(mod_shapes_mod.ShapeStore);
    defer std.testing.allocator.destroy(shapes);
    shapes.* = std.mem.zeroes(mod_shapes_mod.ShapeStore);
    const patterns = try std.testing.allocator.create(seq_patterns_mod.PatternStore);
    defer std.testing.allocator.destroy(patterns);
    patterns.* = std.mem.zeroes(seq_patterns_mod.PatternStore);
    var shown: [mod_shapes_mod.LAYERS][mod_shapes_mod.COUNT]std.atomic.Value(u32) = std.mem.zeroes([mod_shapes_mod.LAYERS][mod_shapes_mod.COUNT]std.atomic.Value(u32));
    var steps: [seq_patterns_mod.LAYERS]std.atomic.Value(u32) = std.mem.zeroes([seq_patterns_mod.LAYERS]std.atomic.Value(u32));
    app.set_mod_shapes(shapes, &shown);
    app.set_seq_patterns(patterns, &steps);
    len = app.processCommand("{\"cmd\":\"mseg_set\",\"layer\":1,\"idx\":2,\"points\":[[0,0,0,0,0],[0.5,2,0,0,0],[0.9,0,0,0,0]],\"loop\":null,\"release\":0}", &buf);
    try std.testing.expect(std.mem.startsWith(u8, buf[0..len], "{\"type\":\"mseg_state\",\"layer\":1,\"idx\":2,\"points\":[[0.000000,0.000000,0.000000,0.000000,0],[0.500000,1.000000,"));
    try std.testing.expect(std.mem.indexOf(u8, buf[0..len], "[1.000000,0.000000,0.000000,0.000000,0]],\"loop\":null") != null);
    try std.testing.expectEqual(@as(f32, 1.0), shapes.get(1, 2).?.points[1].y);
    len = app.processCommand("{\"cmd\":\"mseg_get\",\"layer\":3,\"idx\":3}", &buf);
    // Never set: the default triangle.
    try std.testing.expect(std.mem.indexOf(u8, buf[0..len], "[0.500000,1.000000,0.000000,0.000000,0]") != null);
    len = app.processCommand("{\"cmd\":\"mseg_set\",\"layer\":9,\"idx\":0,\"points\":[]}", &buf);
    try std.testing.expect(std.mem.indexOf(u8, buf[0..len], "no such layer") != null);
    len = app.processCommand("{\"cmd\":\"seq_set\",\"layer\":2,\"pattern\":7,\"length\":2,\"next\":-1,\"steps\":[[1,3,90,1,50,0,1,2,0,2,10,0],[2,0,0,0.5,100,0,1,2,0,1,0,0]],\"locks\":[[1,12,640]]}", &buf);
    try std.testing.expect(std.mem.startsWith(u8, buf[0..len], "{\"type\":\"seq_state\",\"layer\":2,\"pattern\":7,\"length\":2,\"next\":-1,\"steps\":[[1,3,90,1.0000,50,0,1,2,0,2,10,0],[2,0,100,0.5000,100,0,1,2,0,1,0,0]],\"locks\":[[1,12,640.000000]]}"));
    len = app.processCommand("{\"cmd\":\"seq_get\",\"layer\":0,\"pattern\":0}", &buf);
    try std.testing.expect(std.mem.startsWith(u8, buf[0..len], "{\"type\":\"seq_state\",\"layer\":0,\"pattern\":0,\"length\":16,\"next\":-1,"));
    // INIT: the shape and the pattern set above are the defaults again.
    len = app.processCommand("{\"cmd\":\"preset_load\",\"id\":0}", &buf);
    try std.testing.expect(std.mem.indexOf(u8, buf[0..len], "\"ok\":true") != null);
    len = app.processCommand("{\"cmd\":\"mseg_get\",\"layer\":1,\"idx\":2}", &buf);
    try std.testing.expect(std.mem.indexOf(u8, buf[0..len], "\"points\":[[0.000000,0.000000,0.000000,0.000000,0],[0.500000,1.000000,0.000000,0.000000,0],[1.000000,0.000000,0.000000,0.000000,0]]") != null);
    len = app.processCommand("{\"cmd\":\"seq_get\",\"layer\":2,\"pattern\":7}", &buf);
    try std.testing.expect(std.mem.startsWith(u8, buf[0..len], "{\"type\":\"seq_state\",\"layer\":2,\"pattern\":7,\"length\":16,\"next\":-1,\"steps\":[[0,0,100,"));
    try std.testing.expect(std.mem.endsWith(u8, buf[0..len], "\"locks\":[]}"));
}

test "preset current: a preset whose bank lacks a sound file names it and the oscillator" {
    var report = preset_format.Report{};
    var buf: [WsApp.CURRENT_ROOM]u8 = undefined;
    try std.testing.expectEqualStrings("{\"type\":\"preset_current\",\"name\":\"A\",\"bank\":\"user\",\"issues\":0}", WsApp.currentMessage("A", .user, &report, &buf));
    report.add(.out_of_range, 0, "filter_cutoff", 9);
    report.add(.missing_sample, 1, "drums/\x01k.wav", 2);
    report.add(.missing_sample, 3, "x" ** 47 ++ "\u{e4}.wav", 0);
    try std.testing.expectEqualStrings("{\"type\":\"preset_current\",\"name\":\"A\",\"bank\":\"factory\",\"issues\":3,\"missing_samples\":[{\"layer\":1,\"osc\":2,\"name\":\"drums/\\u0001k.wav\"},{\"layer\":3,\"osc\":0,\"name\":\"" ++ "x" ** 47 ++ "\"}]}", WsApp.currentMessage("A", .factory, &report, &buf));
    // All twelve, at the length that takes the most room.
    report = .{};
    for (0..12) |i| report.add(.missing_sample, i / 3, "\x01" ** 60, @floatFromInt(i % 3));
    try std.testing.expect(std.mem.endsWith(u8, WsApp.currentMessage("\x01" ** 64, .factory, &report, &buf), "}]}"));
}

test "preset commands: save with what the sound is, load from either bank, upgrade older files; wrong ones are refused with their reason (#202)" {
    var state: ParamState = .{ .snapshots = undefined, .latest = undefined, .reading = undefined, .mutex = .{} };
    state.init();
    var learn = midi_learn_mod.MidiLearn{};
    var atoms = ctl_socket.makeDummyMetering();
    var wave = [_]f32{0.0} ** 512;
    var fft = [_]f32{0.0} ** 512;
    var seq = std.atomic.Value(u64).init(0);
    var notes = [_]u8{0} ** 16;
    var period = std.atomic.Value(u32).init(2667);
    var cc_num = std.atomic.Value(u8).init(0);
    var cc_val = std.atomic.Value(u8).init(0);
    var cc_channel = std.atomic.Value(u8).init(0);
    var cc_seq = std.atomic.Value(u32).init(0);
    var app = WsApp.init(&state, &learn, atoms.source(), ignore_midi, &wave, &fft, &seq, &notes, &period, &cc_num, &cc_val, &cc_channel, &cc_seq);
    var buf: [RESP_BUF_SIZE]u8 = undefined;

    // The library's layers and scenes, a user folder and a factory folder.
    const layers = try std.testing.allocator.create([param_mod.LAYER_COUNT]ParamState);
    defer std.testing.allocator.destroy(layers);
    var managers = [_]@import("../engine/scenes.zig").SceneManager{.{}} ** param_mod.LAYER_COUNT;
    var host = preset_library.Host{ .states = undefined, .managers = undefined };
    for (layers, &host.states, &managers, &host.managers, 0..) |*s, *sp, *m, *mp, i| {
        s.init_of(i);
        sp.* = s;
        mp.* = m;
    }
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.makePath("user");
    try tmp.dir.makePath("factory/init");
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = try tmp.dir.realpath(".", &root_buf);
    var user_buf: [std.fs.max_path_bytes]u8 = undefined;
    var factory_buf: [std.fs.max_path_bytes]u8 = undefined;
    const library = try preset_library.PresetLibrary.init(std.testing.allocator, host, try std.fmt.bufPrint(&user_buf, "{s}/user", .{root}));
    defer library.deinit();
    try std.testing.expect(library.addFactoryDir(try std.fmt.bufPrint(&factory_buf, "{s}/factory", .{root})));
    app.presets = library;

    layers[0].set_param(.filter_cutoff, 1500);
    var len = app.processCommand("{\"cmd\":\"preset_save\",\"id_str\":\"Warm\",\"category\":\"pad\",\"tags\":[\"warm\",\"wide\"],\"author\":\"Ada\",\"description\":\"soft\"}", &buf);
    // Saved at once, its character measured beside it.
    try std.testing.expectEqualStrings("{\"ok\":true,\"action\":\"preset_saved\",\"name\":\"Warm\",\"character\":\"measuring\"}", buf[0..len]);
    library.measurer.waitIdle();
    const text = try tmp.dir.readFileAlloc(std.testing.allocator, "user/Warm.wsp", preset_library.FILE_MAX);
    defer std.testing.allocator.free(text);
    try std.testing.expect(std.mem.indexOf(u8, text, "\"character\": {\"brightness\": ") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "\"category\": \"pad\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "\"tags\": [\"warm\", \"wide\"]") != null);

    len = app.processCommand("{\"cmd\":\"preset_save\",\"id_str\":\"x\",\"category\":\"drone\"}", &buf);
    try std.testing.expect(std.mem.indexOf(u8, buf[0..len], "category or tag") != null);

    // A factory preset, loaded by its path.
    try tmp.dir.copyFile("user/Warm.wsp", tmp.dir, "factory/init/init-subtractive.wsp", .{});
    layers[0].set_param(.filter_cutoff, 20000);
    len = app.processCommand("{\"cmd\":\"preset_load\",\"id_str\":\"init/init-subtractive.wsp\",\"bank\":\"factory\"}", &buf);
    try std.testing.expectEqualStrings("{\"ok\":true,\"action\":\"preset_loaded\",\"name\":\"init/init-subtractive.wsp\"}", buf[0..len]);
    var snap: param_mod.ParamSnapshot = undefined;
    layers[0].copy_latest(&snap);
    try std.testing.expectEqual(@as(f64, 1500), snap.values[@intFromEnum(param_mod.ParamID.filter_cutoff)]);
    len = app.processCommand("{\"cmd\":\"preset_load\",\"id_str\":\"Warm\",\"bank\":\"cloud\"}", &buf);
    try std.testing.expect(std.mem.indexOf(u8, buf[0..len], "'bank' is") != null);
    len = app.processCommand("{\"cmd\":\"preset_load\",\"id_str\":\"../user/Warm.wsp\",\"bank\":\"factory\"}", &buf);
    try std.testing.expect(std.mem.indexOf(u8, buf[0..len], "\"ok\":false") != null);

    // An older file (a state) upgraded.
    var state_bytes: [@import("clap_state.zig").STATE_SIZE]u8 = undefined;
    const old = @import("clap_state.zig").encode_state(host.states, host.managers, null, &state_bytes).?;
    try tmp.dir.writeFile(.{ .sub_path = "user/Old.wsp", .data = old });
    len = app.processCommand("{\"cmd\":\"preset_upgrade\"}", &buf);
    try std.testing.expectEqualStrings("{\"ok\":true,\"action\":\"preset_upgraded\",\"name\":\"\",\"converted\":1,\"current\":1,\"unreadable\":0,\"kept\":0,\"measuring\":true}", buf[0..len]);
    library.measurer.waitIdle();

    // A window is told what was measured after its save, then the list.
    if (@import("builtin").os.tag == .linux) {
        const pair = try TestPair.open();
        defer pair.close();
        var conn = testConn(pair.ours);
        try std.testing.expect(app.addClient(&conn));
        defer app.removeClient(&conn);
        app.clientAnswered(&conn);
        app.listenToPresets(true);
        layers[0].set_param(.filter_cutoff, 3000);
        try library.save("Told");
        var got: [1 << 16]u8 = undefined;
        var n: usize = 0;
        while (std.mem.indexOf(u8, got[0..n], "\"type\":\"preset_list\"") == null) {
            var wait = [_]std.posix.pollfd{.{ .fd = pair.peer, .events = std.posix.POLL.IN, .revents = 0 }};
            if (try std.posix.poll(&wait, 60_000) == 0) return error.NothingTold;
            const read = try std.posix.read(pair.peer, got[n..]);
            if (read == 0 or n + read == got.len) return error.TestUnexpectedResult;
            n += read;
        }
        const told = std.mem.indexOf(u8, got[0..n], "{\"type\":\"preset_measured\",\"name\":\"Told\",\"character\":\"measured\"}") orelse return error.TestUnexpectedResult;
        try std.testing.expect(told < std.mem.indexOf(u8, got[0..n], "\"type\":\"preset_list\"").?);
        library.measurer.waitIdle();
        // Stopped, it hears nothing more.
        app.listenToPresets(false);
        var rest: [1 << 16]u8 = undefined;
        while (true) {
            var fds = [_]std.posix.pollfd{.{ .fd = pair.peer, .events = std.posix.POLL.IN, .revents = 0 }};
            if (try std.posix.poll(&fds, 0) == 0) break;
            _ = try std.posix.read(pair.peer, &rest);
        }
        layers[0].set_param(.filter_cutoff, 4000);
        try library.save("Told");
        library.measurer.waitIdle();
        var fds = [_]std.posix.pollfd{.{ .fd = pair.peer, .events = std.posix.POLL.IN, .revents = 0 }};
        try std.testing.expectEqual(@as(usize, 0), try std.posix.poll(&fds, 0));
        try library.delete("Told");
    }

    // Nothing older left: nothing to measure.
    len = app.processCommand("{\"cmd\":\"preset_upgrade\"}", &buf);
    try std.testing.expectEqualStrings("{\"ok\":true,\"action\":\"preset_upgraded\",\"name\":\"\",\"converted\":0,\"current\":2,\"unreadable\":0,\"kept\":0,\"measuring\":false}", buf[0..len]);
}

test "set_param takes the number of a layer, reset puts every layer back, and the state of each layer is its own message (WP-499)" {
    const allocator = std.testing.allocator;
    const states = try allocator.alloc(ParamState, param_mod.LAYER_COUNT);
    defer allocator.free(states);
    var pointers: [param_mod.LAYER_COUNT]*ParamState = undefined;
    for (states, 0..) |*state, layer| {
        state.* = .{ .snapshots = undefined, .latest = undefined, .reading = undefined, .mutex = .{} };
        state.init_of(layer);
        pointers[layer] = state;
    }
    var learn = midi_learn_mod.MidiLearn{};
    var atoms = ctl_socket.makeDummyMetering();
    var wave = [_]f32{0.0} ** 512;
    var fft = [_]f32{0.0} ** 512;
    var seq = std.atomic.Value(u64).init(0);
    var notes = [_]u8{0} ** 16;
    var period = std.atomic.Value(u32).init(0);
    var cc_num = std.atomic.Value(u8).init(0);
    var cc_val = std.atomic.Value(u8).init(0);
    var cc_channel = std.atomic.Value(u8).init(0);
    var cc_seq = std.atomic.Value(u32).init(0);
    var app = WsApp.init(&states[0], &learn, atoms.source(), ignore_midi, &wave, &fft, &seq, &notes, &period, &cc_num, &cc_val, &cc_channel, &cc_seq);
    app.set_layer_states(pointers);

    var buf: [512]u8 = undefined;
    const ok = "\"ok\":true";
    var len = app.processCommand("{\"cmd\":\"set_param\",\"id\":1031,\"val\":777}", &buf);
    try std.testing.expect(std.mem.indexOf(u8, buf[0..len], ok) != null);
    len = app.processCommand("{\"cmd\":\"set_param\",\"id\":3264,\"val\":77}", &buf);
    try std.testing.expect(std.mem.indexOf(u8, buf[0..len], ok) != null);
    // The master volume under layer C's number, and a number beyond the layers.
    for ([_][]const u8{ "{\"cmd\":\"set_param\",\"id\":2005,\"val\":0.3}", "{\"cmd\":\"set_param\",\"id\":4031,\"val\":1}" }) |refused| {
        len = app.processCommand(refused, &buf);
        try std.testing.expect(std.mem.indexOf(u8, buf[0..len], ok) == null);
    }
    // What was set goes to the clients under the number it came with (#537);
    // what was refused does not.
    var echoed: ParamEchoes.Taken = .{};
    app.echoes.take(&echoed);
    try std.testing.expectEqualSlices(u32, &.{ 1031, 3264 }, echoed.number[0..echoed.count]);
    try std.testing.expectEqualSlices(f64, &.{ 777.0, 77.0 }, echoed.value[0..echoed.count]);
    const cutoff = @intFromEnum(ParamID.filter_cutoff);
    try std.testing.expectEqual(@as(f64, 777.0), states[1].read_snapshot().values[cutoff]);
    try std.testing.expect(states[0].read_snapshot().values[cutoff] != 777.0);
    try std.testing.expectEqual(@as(f64, 77.0), states[3].read_snapshot().values[@intFromEnum(ParamID.fx_order)]);
    try std.testing.expectEqual(param_mod.ParamSnapshot.init_defaults().values[@intFromEnum(ParamID.master_volume)], states[2].read_snapshot().values[@intFromEnum(ParamID.master_volume)]);

    // Layer C's state: its numbers are 2000 and up, the shared ones are not in it.
    var json_buf: [FULL_STATE_ROOM]u8 = undefined;
    states[2].set_param(.filter_resonance, 0.61);
    const length = formatParamValuesOf(states[2].read_snapshot(), 2, &json_buf);
    try std.testing.expect(length > 0);
    const parsed = try std.json.parseFromSlice(struct { type: []const u8, full: bool, ids: []const u32, values: []const f64 }, allocator, json_buf[0..length], .{});
    defer parsed.deinit();
    var shared: usize = 0;
    for (state_param_ids) |id| shared += @intFromBool(param_mod.is_shared(id));
    try std.testing.expectEqual(state_param_ids.len - shared, parsed.value.ids.len);
    for (parsed.value.ids, parsed.value.values) |number, value| {
        const named = param_mod.numbered(number) orelse return error.TestUnexpectedResult;
        try std.testing.expectEqual(@as(usize, 2), named.layer);
        try std.testing.expectEqual(states[2].read_snapshot().values[@intFromEnum(named.id)], value);
    }

    // The scenes of layer C: saved from C's parameters, recalled into C's.
    var managers: [param_mod.LAYER_COUNT]scenes_mod.SceneManager = undefined;
    var manager_pointers: [param_mod.LAYER_COUNT]*scenes_mod.SceneManager = undefined;
    for (&managers, 0..) |*sm, layer| {
        sm.* = .{ .layer = @intCast(layer) };
        manager_pointers[layer] = sm;
    }
    app.set_scene_managers(manager_pointers);
    // The first value a scene holds (scenes_mod.CONTINUOUS_IDS[0]).
    const held = scenes_mod.CONTINUOUS_IDS[0];
    states[2].set_param(held, 0.61);
    len = app.processCommand("{\"cmd\":\"scene_save\",\"idx\":1,\"layer\":2}", &buf);
    try std.testing.expect(std.mem.indexOf(u8, buf[0..len], ok) != null);
    try std.testing.expect(managers[2].saved[1] and !managers[0].saved[1]);
    try std.testing.expectEqual(@as(f64, 0.61), managers[2].scenes[1].values[0]);
    states[2].set_param(held, 0.1);
    len = app.processCommand("{\"cmd\":\"scene_recall\",\"idx\":1,\"layer\":2}", &buf);
    try std.testing.expect(std.mem.indexOf(u8, buf[0..len], ok) != null);
    try std.testing.expectEqual(@as(f64, 0.61), states[2].read_snapshot().values[@intFromEnum(held)]);
    try std.testing.expect(states[0].read_snapshot().values[@intFromEnum(held)] != 0.61);
    // The event says whose scenes they are.
    var event: ?PushEvent = null;
    while (app.push_queue.pop()) |ev| event = ev;
    try std.testing.expectEqual(@as(u8, 2), event.?.scene_state.layer);

    // Reset: every layer its defaults, B to D off.
    len = app.processCommand("{\"cmd\":\"reset\"}", &buf);
    for (states, 0..) |*state, layer| {
        const defaults = param_mod.ParamSnapshot.init_defaults_of(layer);
        for (state_param_ids) |id| try std.testing.expectEqual(defaults.values[id], state.read_snapshot().values[id]);
    }
    try std.testing.expectEqual(@as(f64, 0.0), states[1].read_snapshot().values[@intFromEnum(ParamID.layer_on)]);
}

test "the whole state fits its message whatever the values are, and what is no number is written as 0" {
    // 650 values of 17 digits were about as much as the 16 KB the message
    // had; a state that did not fit was not sent, and the UI stayed as it was.
    const worst = [_]f64{
        -0.30000000000000004,     -1.2345678901234567e-7, -123456789012345.67,   1.7976931348623157e308,
        -4.9406564584124654e-324, std.math.nan(f64),      std.math.inf(f64),     -std.math.inf(f64),
        0.0,                      1.0e15,                 -9.999999999999999e-7, -2.2250738585072014e-308,
    };
    var longest: usize = 0;
    for (worst) |value| {
        var one: [512]u8 = undefined;
        var stream = std.io.fixedBufferStream(&one);
        try write_state_value(stream.writer(), value);
        longest = @max(longest, stream.pos);
        if (stream.pos > STATE_VALUE_ROOM) std.debug.print("\n  too long ({} bytes): {s}\n", .{ stream.pos, one[0..stream.pos] });
        try std.testing.expect(stream.pos <= STATE_VALUE_ROOM);
    }
    var snap = param_mod.ParamSnapshot.init_defaults();
    for (worst) |value| {
        for (&snap.values) |*slot| slot.* = value;
        var buf: [FULL_STATE_ROOM]u8 = undefined;
        const len = formatParamValues(&snap, &buf);
        try std.testing.expect(len > 0);
        const parsed = try std.json.parseFromSlice(struct {
            type: []const u8,
            full: bool,
            ids: []const u32,
            values: []const f64,
        }, std.testing.allocator, buf[0..len], .{});
        defer parsed.deinit();
        try std.testing.expectEqual(state_param_ids.len, parsed.value.values.len);
        const expected: f64 = if (std.math.isFinite(value) and @abs(value) >= std.math.floatMin(f64)) value else 0.0;
        for (parsed.value.values) |got| try std.testing.expectEqual(expected, got);
    }
    std.debug.print("\n[WP-497] the whole state: {} values, the longest written in {} bytes, room for {} bytes\n", .{ state_param_ids.len, longest, FULL_STATE_ROOM });
}

test "formatParamValues reports a too small buffer" {
    const snap = param_mod.ParamSnapshot.init_defaults();
    var buf: [32]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 0), formatParamValues(&snap, &buf));
}

test "recordDurationMs keeps fractional seconds" {
    try std.testing.expectEqual(@as(u32, 1800), recordDurationMs(1.8));
    try std.testing.expectEqual(@as(u32, 800), recordDurationMs(0.8));
    try std.testing.expectEqual(@as(u32, 100), recordDurationMs(0.0));
    try std.testing.expectEqual(@as(u32, 30_000), recordDurationMs(120.0));
    try std.testing.expectEqual(@as(u32, 5000), recordDurationMs(null));
    try std.testing.expectEqual(@as(u32, 5000), recordDurationMs(std.math.nan(f64)));
}

// -- Frames to clients ---------------------------------------------------------

const TestPair = struct {
    ours: std.posix.fd_t,
    peer: std.posix.fd_t,

    fn open() !TestPair {
        var fds: [2]i32 = undefined;
        const rc = std.os.linux.socketpair(std.os.linux.AF.UNIX, std.os.linux.SOCK.STREAM | std.os.linux.SOCK.CLOEXEC, 0, &fds);
        if (std.os.linux.E.init(rc) != .SUCCESS) return error.SkipZigTest;
        return .{ .ours = fds[0], .peer = fds[1] };
    }

    /// The peer goes away for every holder of its socket. A test beside this
    /// one starts a program: from its fork on it holds a copy, and closing
    /// this one alone leaves the peer there.
    fn leave(self: TestPair) void {
        std.posix.shutdown(self.peer, .both) catch {};
        std.posix.close(self.peer);
    }

    fn close(self: TestPair) void {
        std.posix.close(self.ours);
        std.posix.close(self.peer);
    }
};

fn testConn(fd: std.posix.fd_t) WsApp.Conn {
    return .{ ._closed = false, .started = 0, .stream = .{ .handle = fd }, .address = undefined };
}

/// What has come for the client since the last call.
fn came(peer: std.posix.fd_t, into: []u8) []const u8 {
    var n: usize = 0;
    while (n < into.len) {
        const rc = std.os.linux.recvfrom(peer, into[n..].ptr, into.len - n, std.os.linux.MSG.DONTWAIT, null, null);
        if (std.os.linux.E.init(rc) != .SUCCESS or rc == 0) break;
        n += rc;
    }
    return into[0..n];
}

test "a window that connects while a file plays is told its name, and every window when it changes" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const wav = [_]u8{ 'R', 'I', 'F', 'F', 44, 0, 0, 0, 'W', 'A', 'V', 'E', 'f', 'm', 't', ' ', 16, 0, 0, 0, 1, 0, 1, 0, 0x80, 0xBB, 0, 0, 0, 0x77, 1, 0, 2, 0, 16, 0, 'd', 'a', 't', 'a', 8, 0, 0, 0, 0, 0x40, 0, 0xC0, 0, 0x20, 0, 0 };
    try tmp.dir.writeFile(.{ .sub_path = "speech.wav", .data = &wav });
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = try tmp.dir.realpath(".", &dir_buf);

    var state: ParamState = .{ .snapshots = undefined, .latest = undefined, .reading = undefined, .mutex = .{} };
    state.init();
    var learn = midi_learn_mod.MidiLearn{};
    var atoms = ctl_socket.makeDummyMetering();
    var wave = [_]f32{0.0} ** 512;
    var fft = [_]f32{0.0} ** 512;
    var seq = std.atomic.Value(u64).init(0);
    var notes = [_]u8{0} ** 16;
    var period = std.atomic.Value(u32).init(2667);
    var cc_num = std.atomic.Value(u8).init(0);
    var cc_val = std.atomic.Value(u8).init(0);
    var cc_channel = std.atomic.Value(u8).init(0);
    var cc_seq = std.atomic.Value(u32).init(0);
    var app = WsApp.init(&state, &learn, atoms.source(), ignore_midi, &wave, &fft, &seq, &notes, &period, &cc_num, &cc_val, &cc_channel, &cc_seq);
    defer app.history.deinit();
    var in = audio_in_mod.AudioIn{};
    defer in.deinit(std.heap.page_allocator);
    app.audio_in = &in;
    app.sample_rate = 48_000;
    const sampler = try allocator.create(TestSampler);
    defer allocator.destroy(sampler);
    sampler.* = .{};
    sampler.sample_paths.set(0, 1, "/x/piano.wav", .{ .missing = true });
    app.sample_loader = ws_samples.Loader.of(sampler);

    const first = try TestPair.open();
    defer first.close();
    var first_conn = testConn(first.ours);
    try std.testing.expect(app.addClient(&first_conn));
    app.clientAnswered(&first_conn);
    const got = try allocator.alloc(u8, 1 << 18);
    defer allocator.free(got);
    const reply = try allocator.alloc(u8, RESP_BUF_SIZE);
    defer allocator.free(reply);
    const playing = "{\"type\":\"audio_in_state\",\"file\":\"speech.wav\"}";
    const none = "{\"type\":\"audio_in_state\",\"file\":null}";

    var cmd_buf: [std.fs.max_path_bytes + 64]u8 = undefined;
    const load = try std.fmt.bufPrint(&cmd_buf, "{{\"cmd\":\"audio_in_file\",\"path\":\"{s}/speech.wav\"}}", .{dir});
    const len = app.processCommandFrom(&first_conn, load, reply);
    try std.testing.expect(std.mem.indexOf(u8, reply[0..len], "\"ok\":true") != null);
    try std.testing.expect(std.mem.indexOf(u8, came(first.peer, got), playing) != null);

    // Another window, opened while it plays: what it asks for as it connects.
    const second = try TestPair.open();
    defer second.close();
    var second_conn = testConn(second.ours);
    try std.testing.expect(app.addClient(&second_conn));
    app.clientAnswered(&second_conn);
    _ = app.processCommandFrom(&second_conn, "{\"cmd\":\"sync_params\"}", reply);
    const told = came(second.peer, got);
    try std.testing.expect(std.mem.indexOf(u8, told, playing) != null);
    try std.testing.expect(std.mem.indexOf(u8, told, "\"osc\":1,\"name\":\"piano.wav\"") != null);
    // Asked for alone, it is the asker's.
    _ = came(first.peer, got);
    _ = app.processCommandFrom(&second_conn, "{\"cmd\":\"audio_in_state\"}", reply);
    try std.testing.expect(std.mem.indexOf(u8, came(second.peer, got), playing) != null);
    try std.testing.expectEqual(@as(usize, 0), came(first.peer, got).len);

    // A file that is refused changes nothing; none, and both are told.
    _ = app.processCommandFrom(&first_conn, "{\"cmd\":\"audio_in_file\",\"path\":\"/nonexistent/x.wav\"}", reply);
    try std.testing.expectEqual(@as(usize, 0), came(second.peer, got).len);
    _ = app.processCommandFrom(&first_conn, "{\"cmd\":\"audio_in_file\",\"path\":\"off\"}", reply);
    try std.testing.expect(std.mem.indexOf(u8, came(first.peer, got), none) != null);
    try std.testing.expect(std.mem.indexOf(u8, came(second.peer, got), none) != null);
    // Two windows load in turns, each on its thread: no name is put together
    // from two, and what is told last is what is shown.
    var long: [2][AudioInShown.NAME_ROOM - 4]u8 = undefined;
    var loads: [2][]const u8 = undefined;
    var load_bufs: [2][std.fs.max_path_bytes + 256]u8 = undefined;
    for (&long, &loads, &load_bufs, "ab") |*name, *cmd, *cmd_room, letter| {
        @memset(name, letter);
        var file_buf: [AudioInShown.NAME_ROOM]u8 = undefined;
        try tmp.dir.writeFile(.{ .sub_path = try std.fmt.bufPrint(&file_buf, "{s}.wav", .{name}), .data = &wav });
        cmd.* = try std.fmt.bufPrint(cmd_room, "{{\"cmd\":\"audio_in_file\",\"path\":\"{s}/{s}.wav\"}}", .{ dir, name });
    }
    const Window = struct {
        fn run(a: *WsApp, conn: *WsApp.Conn, cmd: []const u8, out: []u8) void {
            for (0..40) |_| _ = a.processCommandFrom(conn, cmd, out);
        }
    };
    const other_reply = try allocator.alloc(u8, RESP_BUF_SIZE);
    defer allocator.free(other_reply);
    {
        const other = try std.Thread.spawn(.{}, Window.run, .{ &app, &second_conn, loads[1], other_reply });
        defer other.join();
        Window.run(&app, &first_conn, loads[0], reply);
    }
    const heard = came(first.peer, got);
    var state_buf: [AudioInShown.NAME_ROOM * 6 + 64]u8 = undefined;
    var told_of: usize = 0;
    var told_last: usize = 0;
    for (&long) |*name| {
        const one = try std.fmt.bufPrint(&state_buf, "{{\"type\":\"audio_in_state\",\"file\":\"{s}.wav\"}}", .{name});
        told_of += std.mem.count(u8, heard, one);
        if (std.mem.endsWith(u8, heard, one)) told_last += 1;
    }
    try std.testing.expectEqual(@as(usize, 80), told_of);
    try std.testing.expectEqual(@as(usize, 1), told_last);
    try std.testing.expect(std.mem.endsWith(u8, heard, app.audio_in_shown.format(&state_buf)));
    app.removeClient(&first_conn);
    app.removeClient(&second_conn);
}

test "a broadcast frame reaches the client as one WebSocket frame" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const pair = try TestPair.open();
    defer pair.close();
    var conn = testConn(pair.ours);

    var payload: [300]u8 = undefined;
    for (&payload, 0..) |*b, i| b.* = @truncate(i *% 7);
    try WsApp.sendFrame(&conn, conn.stream.handle, .binary, &payload);
    try WsApp.sendFrame(&conn, conn.stream.handle, .text, "ok");

    var got: [400]u8 = undefined;
    var n: usize = 0;
    while (n < 4 + 300 + 2 + 2) n += try std.posix.read(pair.peer, got[n..]);
    // FIN + binary, 16-bit length 300, payload; then FIN + text, length 2.
    try std.testing.expectEqualSlices(u8, &.{ 0x82, 126, 0x01, 0x2C }, got[0..4]);
    try std.testing.expectEqualSlices(u8, &payload, got[4..304]);
    try std.testing.expectEqualSlices(u8, &.{ 0x81, 2, 'o', 'k' }, got[304..308]);

    var header: [10]u8 = undefined;
    try std.testing.expectEqualSlices(u8, &.{ 0x82, 125 }, WsApp.frameHeader(&header, .binary, 125));
    try std.testing.expectEqualSlices(u8, &.{ 0x82, 127, 0, 0, 0, 0, 0, 1, 0, 0 }, WsApp.frameHeader(&header, .binary, 65536));
}

test "ws server: the answer to the handshake is the first thing a client gets, however much goes to all clients meanwhile" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var state: ParamState = .{ .snapshots = undefined, .latest = undefined, .reading = undefined, .mutex = .{} };
    state.init();
    var learn = midi_learn_mod.MidiLearn{};
    var atoms = ctl_socket.makeDummyMetering();
    var wave = [_]f32{0.0} ** 512;
    var fft = [_]f32{0.0} ** 512;
    var seq = std.atomic.Value(u64).init(0);
    var notes = [_]u8{0} ** 16;
    var period = std.atomic.Value(u32).init(0);
    var cc_num = std.atomic.Value(u8).init(0);
    var cc_val = std.atomic.Value(u8).init(0);
    var cc_channel = std.atomic.Value(u8).init(0);
    var cc_seq = std.atomic.Value(u32).init(0);
    var app = WsApp.init(&state, &learn, atoms.source(), ignore_midi, &wave, &fft, &seq, &notes, &period, &cc_num, &cc_val, &cc_channel, &cc_seq);
    const token = [_]u8{'a'} ** ws_auth.TOKEN_LEN;
    app.token = &token;
    const probe = try std.posix.socket(std.posix.AF.INET, std.posix.SOCK.STREAM, 0);
    var addr = std.net.Address.initIp4(.{ 127, 0, 0, 1 }, 0);
    try std.posix.bind(probe, &addr.any, addr.getOsSockLen());
    var len: std.posix.socklen_t = addr.getOsSockLen();
    try std.posix.getsockname(probe, &addr.any, &len);
    std.posix.close(probe);
    var server = try WsServer.initAt(std.testing.allocator, &app, "127.0.0.1", addr.getPort());
    defer server.deinit();
    try server.start();

    var done = std.atomic.Value(bool).init(false);
    const sender = try std.Thread.spawn(.{}, struct {
        fn run(a: *WsApp, stop: *std.atomic.Value(bool)) void {
            while (!stop.load(.acquire)) a.broadcastTextToAll("to all");
        }
    }.run, .{ &app, &done });
    defer {
        done.store(true, .release);
        sender.join();
    }
    const asked = "GET /?token=" ++ token ++ " HTTP/1.1\r\nHost: 127.0.0.1\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n" ++
        "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n" ++ // gitleaks:allow (the sample nonce of RFC 6455, no secret)
        "Sec-WebSocket-Version: 13\r\n\r\n";
    for (0..50) |_| {
        const client = try std.net.tcpConnectToAddress(addr);
        defer client.close();
        try client.writeAll(asked);
        // The answer, and the start of a frame behind it: it is in the list for good. Which frame is open: the server
        // sends meters and states of its own, and one of those (5.7 kB) may be the first.
        var got: [512]u8 = undefined;
        var n: usize = 0;
        const end = while (n < got.len) {
            const more = try client.read(got[n..]);
            if (more == 0) return error.ConnectionClosed;
            n += more;
            const blank = std.mem.indexOf(u8, got[0..n], "\r\n\r\n") orelse continue;
            if (n > blank + 4) break blank + 4;
        } else return error.NoAnswer;
        try std.testing.expectStringStartsWith(got[0..n], "HTTP/1.1 101 ");
        // A whole message of text or of bytes.
        try std.testing.expect(got[end] == 0x81 or got[end] == 0x82);
    }
}

test "a frame for a client never lands in a file" {
    // The descriptor of a closed client socket is handed to the next file
    // that is opened. Metering frames of a client that was still in the list
    // went into the capture file that got its number.
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile("capture.raw", .{ .read = true });
    defer file.close();

    var conn = testConn(file.handle);
    var slot = try WsApp.ClientSlot.enter(&conn);
    defer slot.leave();
    slot.unanswered = false;
    var count = std.atomic.Value(u32).init(1);
    const frame = [_]u8{0xAB} ** 4136;
    WsApp.sendOrDrop(&count, &slot, .binary, &frame);

    try std.testing.expectEqual(@as(u64, 0), (try file.stat()).size);
    try std.testing.expect(slot.conn == null);
    try std.testing.expectEqual(@as(u32, 0), count.load(.acquire));
}

test "a frame for a client, and its end, never reach the next one that got its number" {
    // What the library does as a client goes: it closes the socket, and tells the list a moment later. In between
    // the next client is accepted, with the number that has just become free.
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const gone = try TestPair.open();
    defer std.posix.close(gone.peer);
    const next = try TestPair.open();
    defer next.close();
    var conn = testConn(gone.ours);
    var slot = try WsApp.ClientSlot.enter(&conn);
    defer slot.leave();
    slot.unanswered = false;
    // The number of the first is now a socket of the second client. In one step: a test running beside this one
    // opens files of its own.
    try std.posix.dup2(next.ours, gone.ours);
    defer std.posix.close(gone.ours);

    var count = std.atomic.Value(u32).init(1);
    WsApp.sendOrDrop(&count, &slot, .text, "first");
    var got: [64]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 0), waiting(next.peer, &got));
    try std.testing.expectEqualStrings("\x81\x05first", got[0..waiting(gone.peer, &got)]);

    // The first takes no more: it is dropped, and the second still hears and is heard.
    try std.posix.shutdown(gone.peer, .both);
    WsApp.sendOrDrop(&count, &slot, .text, "more");
    try std.testing.expect(slot.conn == null);
    try std.testing.expectEqual(@as(u32, 0), count.load(.acquire));
    try std.testing.expectEqual(@as(usize, 2), try std.posix.write(next.ours, "ok"));
    try std.testing.expectEqualStrings("ok", got[0..waiting(next.peer, &got)]);
}

/// What has come for `fd`, without waiting for more.
fn waiting(fd: std.posix.fd_t, into: []u8) usize {
    const rc = std.os.linux.recvfrom(fd, into.ptr, into.len, std.os.linux.MSG.DONTWAIT, null, null);
    return if (std.os.linux.E.init(rc) == .SUCCESS) rc else 0;
}

test "a client that stopped reading leaves the list and keeps its descriptor" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const pair = try TestPair.open();
    defer pair.close();
    const timeout = std.posix.timeval{ .sec = 0, .usec = 20_000 };
    try std.posix.setsockopt(pair.ours, std.posix.SOL.SOCKET, std.posix.SO.SNDTIMEO, std.mem.asBytes(&timeout));

    var conn = testConn(pair.ours);
    var slot = try WsApp.ClientSlot.enter(&conn);
    defer slot.leave();
    slot.unanswered = false;
    var count = std.atomic.Value(u32).init(1);
    const frame = [_]u8{0x55} ** 4136;
    // Nobody reads the peer: the socket fills and a send times out.
    var frames: usize = 0;
    while (slot.conn != null and frames < 10_000) : (frames += 1) {
        WsApp.sendOrDrop(&count, &slot, .binary, &frame);
    }
    try std.testing.expect(slot.conn == null);
    try std.testing.expectEqual(@as(u32, 0), count.load(.acquire));

    // Not closed here: the number must not become free while the reader
    // thread of the library still owns the socket.
    try std.testing.expect(!conn.isClosed());
    _ = try std.posix.fcntl(pair.ours, std.posix.F.GETFD, 0);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const next_file = try tmp.dir.createFile("next.raw", .{});
    defer next_file.close();
    try std.testing.expect(next_file.handle != pair.ours);

    // Shut down, so that a reader blocked in read(2) wakes up: the peer
    // sees the end of the stream after what was already queued.
    var sink: [8192]u8 = undefined;
    var drained: usize = 0;
    while (true) {
        const n = try std.posix.read(pair.peer, &sink);
        if (n == 0) break;
        drained += n;
    }
    try std.testing.expect(drained > 0);
    var own: [16]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 0), try std.posix.read(pair.ours, &own));
}

test "ws server: two clients that set one parameter at a time are both told the value that stays" {
    const cutoff = @intFromEnum(param_mod.ParamID.filter_cutoff);
    const state = try std.testing.allocator.create(ParamState);
    defer std.testing.allocator.destroy(state);
    state.* = .{ .snapshots = undefined, .latest = undefined, .reading = undefined, .mutex = .{} };
    state.init();
    var echoes = ParamEchoes{};
    var taken: ParamEchoes.Taken = .{};
    var buf: [512]u8 = undefined;
    var ids = [2]u8{ 0, 1 }; // two places, for two clients
    const clients = [2]*const u8{ &ids[0], &ids[1] };

    // The order that went wrong: a sets, b sets and notes, then a notes.
    state.set_param(.filter_cutoff, 500.0);
    state.set_param(.filter_cutoff, 900.0);
    echoes.note_set(state, 0, cutoff, 900.0, clients[1]);
    echoes.note_set(state, 0, cutoff, 500.0, clients[0]);
    echoes.take(&taken);
    try std.testing.expectEqual(@as(usize, 1), taken.count);
    try std.testing.expectEqual(@as(f64, 900.0), taken.value[0]);
    for (clients) |client| try std.testing.expect(ParamEchoes.format_for(&taken, client, &buf) > 0);

    // The same on two threads: what each client knows at the end, its own
    // last value or what it was told after it, is what the parameter holds.
    const Client = struct {
        fn run(app: *ParamEchoes, s: *ParamState, me: *const u8, value: f64, start: *std.Thread.ResetEvent) void {
            start.wait();
            s.set_param(.filter_cutoff, value);
            app.note_set(s, 0, @intFromEnum(param_mod.ParamID.filter_cutoff), value, me);
        }
    };
    for (0..300) |round| {
        const first = 100.0 + @as(f64, @floatFromInt(round));
        const values = [2]f64{ first, first + 5000.0 };
        var start: std.Thread.ResetEvent = .{};
        var threads: [2]std.Thread = undefined;
        threads[0] = try std.Thread.spawn(.{}, Client.run, .{ &echoes, state, clients[0], values[0], &start });
        threads[1] = try std.Thread.spawn(.{}, Client.run, .{ &echoes, state, clients[1], values[1], &start });
        start.set();
        for (threads) |t| t.join();
        echoes.take(&taken);
        const holds = state.latest_value(cutoff);
        try std.testing.expectEqual(@as(usize, 1), taken.count);
        try std.testing.expectEqual(holds, taken.value[0]);
        for (clients, values) |client, value| {
            if (taken.from[0] == @as(?*const anyopaque, client)) try std.testing.expectEqual(holds, value);
        }
    }
}

test "ws server: a client that sets a parameter while another's value is on its way to it is told the one that stays" {
    const cutoff = @intFromEnum(param_mod.ParamID.filter_cutoff);
    var echoes = ParamEchoes{};
    var taken: ParamEchoes.Taken = .{};
    var buf: [512]u8 = undefined;
    var ids = [2]u8{ 0, 1 };
    const a: *const u8 = &ids[0];
    const b: *const u8 = &ids[1];
    // A's value has left for B. B sets its own, and then A's arrives there.
    echoes.note(0, cutoff, 500.0, a);
    echoes.take(&taken);
    try std.testing.expect(ParamEchoes.format_for(&taken, b, &buf) > 0);
    for ([_]f64{ 800.0, 900.0 }) |value| {
        // Not while it turns the control: its own value would come back late.
        echoes.note(0, cutoff, value, b);
        echoes.take(&taken);
        try std.testing.expectEqual(@as(usize, 0), ParamEchoes.format_for(&taken, b, &buf));
    }
    // At rest for a period, and once.
    echoes.take(&taken);
    try std.testing.expectEqual(@as(usize, 1), taken.count);
    try std.testing.expectEqual(@as(f64, 900.0), taken.value[0]);
    try std.testing.expect(ParamEchoes.format_for(&taken, b, &buf) > 0);
    echoes.take(&taken);
    try std.testing.expectEqual(@as(usize, 0), taken.count);
    // What was on its way has long arrived: nothing to say to the one that sets.
    for (0..ParamEchoes.CROSSING_PERIODS) |_| echoes.take(&taken);
    echoes.note(0, cutoff, 700.0, b);
    for (0..2) |_| {
        echoes.take(&taken);
        try std.testing.expectEqual(@as(usize, 0), ParamEchoes.format_for(&taken, b, &buf));
    }
}

test "what one client sets reaches the others, not itself, once a period with the last value (#537)" {
    var echoes: ParamEchoes = .{};
    var a: u8 = 0;
    var b: u8 = 0;
    var c: u8 = 0;
    const cutoff = @intFromEnum(ParamID.filter_cutoff);
    const reso = @intFromEnum(ParamID.filter_resonance);
    echoes.note(0, cutoff, 500.0, &a);
    echoes.note(0, cutoff, 900.0, &a); // the last value counts
    echoes.note(2, reso, 0.7, &b);
    var taken: ParamEchoes.Taken = .{};
    echoes.take(&taken);
    try std.testing.expectEqual(@as(usize, 2), taken.count);
    var buf: [1024]u8 = undefined;
    const Msg = struct { type: []const u8, ids: []const u32, values: []const f64 };
    // A gets B's, B gets A's, C both; no one gets its own.
    const cases = [_]struct { who: *const anyopaque, ids: []const u32, values: []const f64 }{
        .{ .who = &a, .ids = &.{2 * param_mod.LAYER_STRIDE + reso}, .values = &.{0.7} },
        .{ .who = &b, .ids = &.{cutoff}, .values = &.{900.0} },
        .{ .who = &c, .ids = &.{ cutoff, 2 * param_mod.LAYER_STRIDE + reso }, .values = &.{ 900.0, 0.7 } },
    };
    for (cases) |case| {
        const len = ParamEchoes.format_for(&taken, case.who, &buf);
        const parsed = try std.json.parseFromSlice(Msg, std.testing.allocator, buf[0..len], .{});
        defer parsed.deinit();
        try std.testing.expectEqualStrings("param_values", parsed.value.type);
        try std.testing.expectEqualSlices(u32, case.ids, parsed.value.ids);
        try std.testing.expectEqualSlices(f64, case.values, parsed.value.values);
    }
    // Taken once: the next period has nothing, and nothing goes out.
    echoes.take(&taken);
    try std.testing.expectEqual(@as(usize, 0), taken.count);
    try std.testing.expectEqual(@as(usize, 0), ParamEchoes.format_for(&taken, &c, &buf));
    // Only A set something: A gets no message at all.
    echoes.note(0, cutoff, 1.0, &a);
    echoes.take(&taken);
    try std.testing.expectEqual(@as(usize, 0), ParamEchoes.format_for(&taken, &a, &buf));
}

test "a metering frame ends with the views of the three oscillators, and is silence there without an engine (#540)" {
    var state: ParamState = .{ .snapshots = undefined, .latest = undefined, .reading = undefined, .mutex = .{} };
    state.init();
    var learn = midi_learn_mod.MidiLearn{};
    var atoms = ctl_socket.makeDummyMetering();
    var wave = [_]f32{0.0} ** 512;
    var fft = [_]f32{0.0} ** 512;
    var seq = std.atomic.Value(u64).init(0);
    var notes = [_]u8{0} ** 16;
    var period = std.atomic.Value(u32).init(2667);
    var cc_num = std.atomic.Value(u8).init(0);
    var cc_val = std.atomic.Value(u8).init(0);
    var cc_channel = std.atomic.Value(u8).init(0);
    var cc_seq = std.atomic.Value(u32).init(0);
    var app = WsApp.init(&state, &learn, atoms.source(), ignore_midi, &wave, &fft, &seq, &notes, &period, &cc_num, &cc_val, &cc_channel, &cc_seq);

    const POINTS = osc_scope_mod.POINTS;
    var frame: [WsApp.METERING_FRAME_SIZE]u8 = undefined;
    @memset(&frame, 0xAA);
    try std.testing.expectEqual(@as(usize, 6764), app.formatMeteringBinary(&frame));
    for (frame[WsApp.METERING_OSC_SCOPES_AT..WsApp.METERING_RUNTIME_AT]) |byte| try std.testing.expectEqual(@as(u8, 0), byte);

    // A voice whose second oscillator plays a sine of 64 samples a period
    // (the other two are off), captured as the audio thread does.
    var scope = osc_scope_mod.OscScope{};
    for (0..40) |block| {
        if (scope.begin_block(128)) {
            scope.follow(7);
            scope.set_pitch(1, 1.0 / 64.0);
            var samples: [128]f32 = undefined;
            for (&samples, 0..) |*x, i| x.* = @sin(2.0 * std.math.pi * @as(f32, @floatFromInt(block * 128 + i)) / 64.0);
            scope.put_block(1, &samples);
        }
        scope.end_block();
    }
    app.set_osc_scope(&scope);
    try std.testing.expectEqual(@as(usize, 6764), app.formatMeteringBinary(&frame));
    var views: [osc_scope_mod.OSC_COUNT][POINTS]f32 = undefined;
    @memcpy(std.mem.sliceAsBytes(&views), frame[WsApp.METERING_OSC_SCOPES_AT..WsApp.METERING_RUNTIME_AT]);
    for (views[0], views[2]) |a, c| {
        try std.testing.expectEqual(@as(f32, 0.0), a);
        try std.testing.expectEqual(@as(f32, 0.0), c);
    }
    // Two periods from the rise through zero: a quarter of a period in, the crest.
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), views[1][POINTS / 8], 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, -1.0), views[1][3 * POINTS / 8], 0.01);
    // What stood before the views is where it was (the recorders of B to D rest).
    const rest_bits: u32 = @bitCast(@as(f32, -1.0));
    try std.testing.expectEqual(rest_bits, std.mem.readInt(u32, frame[4156..4160], .little));
}

test "the meters of a metering frame show the level of the last interval per channel, not the mean since the start (#539 B2)" {
    var state: ParamState = .{ .snapshots = undefined, .latest = undefined, .reading = undefined, .mutex = .{} };
    state.init();
    var learn = midi_learn_mod.MidiLearn{};
    var atoms = ctl_socket.makeDummyMetering();
    var wave = [_]f32{0.0} ** 512;
    var fft = [_]f32{0.0} ** 512;
    var seq = std.atomic.Value(u64).init(0);
    var notes = [_]u8{0} ** 16;
    var period = std.atomic.Value(u32).init(2667);
    var cc_num = std.atomic.Value(u8).init(0);
    var cc_val = std.atomic.Value(u8).init(0);
    var cc_channel = std.atomic.Value(u8).init(0);
    var cc_seq = std.atomic.Value(u32).init(0);
    // One note long ago: the mean since the start is 0.0116; now it is
    // silent on the left and quiet on the right.
    atoms.rms.store(116, .release);
    var level_l = std.atomic.Value(u32).init(0);
    var level_r = std.atomic.Value(u32).init(500);
    var source = atoms.source();
    source.level_l = &level_l;
    source.level_r = &level_r;
    var app = WsApp.init(&state, &learn, source, ignore_midi, &wave, &fft, &seq, &notes, &period, &cc_num, &cc_val, &cc_channel, &cc_seq);

    var frame: [WsApp.METERING_FRAME_SIZE]u8 = undefined;
    _ = app.formatMeteringBinary(&frame);
    try std.testing.expectEqual(@as(f32, 0.0), @as(f32, @bitCast(std.mem.readInt(u32, frame[0..4], .little))));
    try std.testing.expectApproxEqAbs(@as(f32, 0.05), @as(f32, @bitCast(std.mem.readInt(u32, frame[4..8], .little))), 1e-6);

    // A source without them (the plugin) still shows the mean.
    var plain = WsApp.init(&state, &learn, atoms.source(), ignore_midi, &wave, &fft, &seq, &notes, &period, &cc_num, &cc_val, &cc_channel, &cc_seq);
    _ = plain.formatMeteringBinary(&frame);
    try std.testing.expectApproxEqAbs(@as(f32, 0.0116), @as(f32, @bitCast(std.mem.readInt(u32, frame[0..4], .little))), 1e-6);
}

test "a note's velocity is the MIDI velocity it was sent as, and an older client's fraction rounds to it (#513)" {
    try std.testing.expectEqual(@as(u8, 100), WsApp.noteVelocity(100.0));
    try std.testing.expectEqual(@as(u8, 1), WsApp.noteVelocity(1.0));
    try std.testing.expectEqual(@as(u8, 127), WsApp.noteVelocity(127.0));
    try std.testing.expectEqual(@as(u8, 127), WsApp.noteVelocity(300.0));
    try std.testing.expectEqual(@as(u8, 1), WsApp.noteVelocity(0.0));
    try std.testing.expectEqual(@as(u8, 100), WsApp.noteVelocity(std.math.nan(f64)));
    // What the UI sent before: velocity / 127.
    for (1..128) |v| {
        const fraction = @as(f64, @floatFromInt(v)) / 127.0;
        if (fraction < 1.0) try std.testing.expectEqual(@as(u8, @intCast(v)), WsApp.noteVelocity(fraction));
    }
}

threadlocal var chord_seen: [16][3]u8 = undefined;
threadlocal var chord_count: usize = 0;
threadlocal var chord_stamps: [16]i64 = undefined;

fn record_chord_at(bytes: *const [3]u8, t_ns: i64) void {
    if (chord_count < chord_stamps.len) chord_stamps[chord_count] = t_ns;
    record_chord(bytes);
}

fn record_chord(bytes: *const [3]u8) void {
    if (chord_count < chord_seen.len) chord_seen[chord_count] = bytes.*;
    chord_count += 1;
}

test "notes_on and notes_off bring a chord in one message, every note in order; what is no chord is refused (#513)" {
    var state: ParamState = .{ .snapshots = undefined, .latest = undefined, .reading = undefined, .mutex = .{} };
    state.init();
    var learn = midi_learn_mod.MidiLearn{};
    var atoms = ctl_socket.makeDummyMetering();
    var wave = [_]f32{0.0} ** 512;
    var fft = [_]f32{0.0} ** 512;
    var seq = std.atomic.Value(u64).init(0);
    var notes = [_]u8{0} ** 16;
    var period = std.atomic.Value(u32).init(2667);
    var cc_num = std.atomic.Value(u8).init(0);
    var cc_val = std.atomic.Value(u8).init(0);
    var cc_channel = std.atomic.Value(u8).init(0);
    var cc_seq = std.atomic.Value(u32).init(0);
    var app = WsApp.init(&state, &learn, atoms.source(), record_chord, &wave, &fft, &seq, &notes, &period, &cc_num, &cc_val, &cc_channel, &cc_seq);
    var buf: [RESP_BUF_SIZE]u8 = undefined;
    chord_count = 0;
    var len = app.processCommand("{\"cmd\":\"notes_on\",\"notes\":[48,55,60,64],\"val\":90}", &buf);
    try std.testing.expect(std.mem.indexOf(u8, buf[0..len], "\"ok\":true") != null);
    try std.testing.expectEqual(@as(usize, 4), chord_count);
    for ([_]u8{ 48, 55, 60, 64 }, 0..) |n, i| try std.testing.expectEqual([3]u8{ 0x90, n, 90 }, chord_seen[i]);
    len = app.processCommand("{\"cmd\":\"notes_off\",\"notes\":[48,55,60,64]}", &buf);
    try std.testing.expectEqual(@as(usize, 8), chord_count);
    try std.testing.expectEqual([3]u8{ 0x80, 64, 0 }, chord_seen[7]);
    // Stamped where the engine stamps its messages: one time for all of a
    // chord, so that its notes begin on one sample.
    app.set_inject_midi_at_ns(record_chord_at);
    chord_count = 0;
    len = app.processCommand("{\"cmd\":\"notes_on\",\"notes\":[36,40,43,48,52,55,60,64]}", &buf);
    try std.testing.expectEqual(@as(usize, 8), chord_count);
    for (chord_stamps[1..8]) |t| try std.testing.expectEqual(chord_stamps[0], t);
    len = app.processCommand("{\"cmd\":\"notes_off\",\"notes\":[36,40,43,48,52,55,60,64]}", &buf);
    chord_count = 8;
    // Nothing is played of a message with a note out of range, or none.
    len = app.processCommand("{\"cmd\":\"notes_on\",\"notes\":[60,200]}", &buf);
    try std.testing.expect(std.mem.indexOf(u8, buf[0..len], "\"ok\":false") != null);
    len = app.processCommand("{\"cmd\":\"notes_on\",\"notes\":[]}", &buf);
    try std.testing.expect(std.mem.indexOf(u8, buf[0..len], "\"ok\":false") != null);
    try std.testing.expectEqual(@as(usize, 8), chord_count);
}

test "audio_in_file: a WAV at the engine's rate is the modulator from then on, 'off' ends it, a wrong one is refused (#451)" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // A mono 16-bit WAV of four samples at 48 kHz, and one at 44.1 kHz.
    const wav = [_]u8{ 'R', 'I', 'F', 'F', 44, 0, 0, 0, 'W', 'A', 'V', 'E', 'f', 'm', 't', ' ', 16, 0, 0, 0, 1, 0, 1, 0, 0x80, 0xBB, 0, 0, 0, 0x77, 1, 0, 2, 0, 16, 0, 'd', 'a', 't', 'a', 8, 0, 0, 0, 0, 0x40, 0, 0xC0, 0, 0x20, 0, 0 };
    try tmp.dir.writeFile(.{ .sub_path = "speech.wav", .data = &wav });
    var other = wav;
    other[24] = 0x44;
    other[25] = 0xAC;
    try tmp.dir.writeFile(.{ .sub_path = "other.wav", .data = &other });
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = try tmp.dir.realpath(".", &dir_buf);
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;

    var in = audio_in_mod.AudioIn{};
    defer in.deinit(std.heap.page_allocator);
    var buf: [256]u8 = undefined;
    const good = try std.fmt.bufPrint(&path_buf, "{s}/speech.wav", .{dir});
    var len = audioInFileReply(&in, 48_000, .{ .cmd = "audio_in_file", .path = good }, &buf);
    try std.testing.expect(std.mem.indexOf(u8, buf[0..len], "\"ok\":true") != null);
    in.take(null, null, 8);
    try std.testing.expect(in.live);
    try std.testing.expectEqual(@as(f32, 0.5), in.block[0]);
    try std.testing.expectEqual(@as(f32, -0.5), in.block[1]);
    try std.testing.expectEqual(@as(f32, 0.5), in.block[4]); // over again

    const wrong = try std.fmt.bufPrint(&path_buf, "{s}/other.wav", .{dir});
    len = audioInFileReply(&in, 48_000, .{ .cmd = "audio_in_file", .path = wrong }, &buf);
    try std.testing.expect(std.mem.indexOf(u8, buf[0..len], "sample rate") != null);
    len = audioInFileReply(&in, 48_000, .{ .cmd = "audio_in_file", .path = "/nonexistent/x.wav" }, &buf);
    try std.testing.expect(std.mem.indexOf(u8, buf[0..len], "no such file") != null);
    // The good one still plays; "off" ends it.
    len = audioInFileReply(&in, 48_000, .{ .cmd = "audio_in_file", .path = "off" }, &buf);
    try std.testing.expect(std.mem.indexOf(u8, buf[0..len], "audio_in_file off") != null);
    in.take(null, null, 8);
    try std.testing.expect(!in.live);
    len = audioInFileReply(null, 48_000, .{ .cmd = "audio_in_file", .path = good }, &buf);
    try std.testing.expect(std.mem.indexOf(u8, buf[0..len], "no modulator input") != null);
}

test {
    _ = ws_tuning;
    _ = ws_samples;
    _ = ws_input_pitch;
    _ = ws_clock;
}

test "undo and redo through the commands: a value, a gesture of two values, an MSEG shape, INIT and a tuning, each one step (#535)" {
    const allocator = std.testing.allocator;
    const states = try allocator.alloc(ParamState, param_mod.LAYER_COUNT);
    defer allocator.free(states);
    var pointers: [param_mod.LAYER_COUNT]*ParamState = undefined;
    for (states, 0..) |*state, layer| {
        state.* = .{ .snapshots = undefined, .latest = undefined, .reading = undefined, .mutex = .{} };
        state.init_of(layer);
        pointers[layer] = state;
    }
    var learn = midi_learn_mod.MidiLearn{};
    var atoms = ctl_socket.makeDummyMetering();
    var wave = [_]f32{0.0} ** 512;
    var fft = [_]f32{0.0} ** 512;
    var seq = std.atomic.Value(u64).init(0);
    var notes = [_]u8{0} ** 16;
    var period = std.atomic.Value(u32).init(0);
    var cc_num = std.atomic.Value(u8).init(0);
    var cc_val = std.atomic.Value(u8).init(0);
    var cc_channel = std.atomic.Value(u8).init(0);
    var cc_seq = std.atomic.Value(u32).init(0);
    var app = WsApp.init(&states[0], &learn, atoms.source(), ignore_midi, &wave, &fft, &seq, &notes, &period, &cc_num, &cc_val, &cc_channel, &cc_seq);
    app.history = undo_mod.History.init(allocator);
    defer app.history.deinit();
    app.set_layer_states(pointers);
    const shapes = try allocator.create(mod_shapes_mod.ShapeStore);
    defer allocator.destroy(shapes);
    shapes.* = std.mem.zeroes(mod_shapes_mod.ShapeStore);
    const patterns = try allocator.create(seq_patterns_mod.PatternStore);
    defer allocator.destroy(patterns);
    patterns.* = std.mem.zeroes(seq_patterns_mod.PatternStore);
    var shown = std.mem.zeroes([mod_shapes_mod.LAYERS][mod_shapes_mod.COUNT]std.atomic.Value(u32));
    var steps = std.mem.zeroes([seq_patterns_mod.LAYERS]std.atomic.Value(u32));
    app.set_mod_shapes(shapes, &shown);
    app.set_seq_patterns(patterns, &steps);
    const tuning = try allocator.create(microtuning_mod.TuningStore);
    defer allocator.destroy(tuning);
    tuning.* = .{};
    tuning.init();
    app.set_tuning(tuning);

    var buf: [RESP_BUF_SIZE]u8 = undefined;
    const ok = "\"ok\":true";
    const client_a: u8 = 1;
    const cutoff = @intFromEnum(ParamID.filter_cutoff);
    const reso = @intFromEnum(ParamID.filter_resonance);
    const cutoff_default = states[0].read_snapshot().values[cutoff];

    // One value of layer B, then a gesture that moves two values of layer A.
    var len = app.processCommandFrom(&client_a, "{\"cmd\":\"set_param\",\"id\":1031,\"val\":777}", &buf);
    try std.testing.expect(std.mem.indexOf(u8, buf[0..len], ok) != null);
    _ = app.processCommandFrom(&client_a, "{\"cmd\":\"undo_gesture\",\"val\":1}", &buf);
    _ = app.processCommandFrom(&client_a, "{\"cmd\":\"set_param\",\"id\":31,\"val\":500}", &buf);
    _ = app.processCommandFrom(&client_a, "{\"cmd\":\"set_param\",\"id\":31,\"val\":600}", &buf);
    _ = app.processCommandFrom(&client_a, "{\"cmd\":\"set_param\",\"id\":32,\"val\":0.5}", &buf);
    _ = app.processCommandFrom(&client_a, "{\"cmd\":\"undo_gesture\",\"val\":0}", &buf);
    try std.testing.expectEqual(@as(usize, 2), app.history.status().undo);
    // An MSEG shape of layer B.
    len = app.processCommandFrom(&client_a, "{\"cmd\":\"mseg_set\",\"layer\":1,\"idx\":2,\"points\":[[0,0,0,0,0],[0.5,1,0,0,0],[0.9,0,0,0,0]],\"loop\":null,\"release\":0}", &buf);
    try std.testing.expect(std.mem.indexOf(u8, buf[0..len], "mseg_state") != null);
    const set_shape = shapes.get(1, 2).?;
    // A tuning, then INIT (which takes the tuning, the shape and every value back to their defaults).
    len = app.processCommandFrom(&client_a, "{\"cmd\":\"tuning_load\",\"factory\":\"19-EDO\"}", &buf);
    try std.testing.expect(std.mem.indexOf(u8, buf[0..len], ok) != null);
    len = app.processCommandFrom(&client_a, "{\"cmd\":\"preset_load\",\"id\":0}", &buf);
    try std.testing.expect(std.mem.indexOf(u8, buf[0..len], ok) != null);
    try std.testing.expectEqual(cutoff_default, states[0].read_snapshot().values[cutoff]);
    var def: microtuning_mod.Definition = undefined;
    tuning.get(&def);
    try std.testing.expect(!def.active);
    try std.testing.expectEqual(@as(usize, 5), app.history.status().undo);
    try std.testing.expectEqual(undo_mod.Kind.init, app.history.status().next_undo.?.kind);

    // Undo INIT: the values, the shape and the tuning are back, in one step.
    len = app.processCommandFrom(&client_a, "{\"cmd\":\"undo\"}", &buf);
    try std.testing.expect(std.mem.indexOf(u8, buf[0..len], ok) != null);
    try std.testing.expectEqual(@as(f64, 600.0), states[0].read_snapshot().values[cutoff]);
    try std.testing.expectEqual(@as(f64, 777.0), states[1].read_snapshot().values[cutoff]);
    try std.testing.expect(mseg_mod.Shape.eql(&shapes.get(1, 2).?, &set_shape));
    tuning.get(&def);
    try std.testing.expectEqualStrings("19-EDO", def.name_str());
    // Undo the tuning, the shape, the gesture (both values at once), the value of layer B.
    _ = app.processCommandFrom(&client_a, "{\"cmd\":\"undo\"}", &buf);
    tuning.get(&def);
    try std.testing.expect(!def.active);
    _ = app.processCommandFrom(&client_a, "{\"cmd\":\"undo\"}", &buf);
    try std.testing.expect(mseg_mod.Shape.eql(&shapes.get(1, 2).?, &mseg_mod.Shape{}));
    _ = app.processCommandFrom(&client_a, "{\"cmd\":\"undo\"}", &buf);
    try std.testing.expectEqual(cutoff_default, states[0].read_snapshot().values[cutoff]);
    try std.testing.expectEqual(param_mod.ParamSnapshot.init_defaults().values[reso], states[0].read_snapshot().values[reso]);
    try std.testing.expectEqual(@as(f64, 777.0), states[1].read_snapshot().values[cutoff]);
    _ = app.processCommandFrom(&client_a, "{\"cmd\":\"undo\"}", &buf);
    try std.testing.expect(states[1].read_snapshot().values[cutoff] != 777.0);
    len = app.processCommandFrom(&client_a, "{\"cmd\":\"undo\"}", &buf);
    try std.testing.expect(std.mem.indexOf(u8, buf[0..len], "nothing to undo") != null);
    // Every value undo set goes to every client, the one that asked too.
    var echoed: ParamEchoes.Taken = .{};
    app.echoes.take(&echoed);
    try std.testing.expect(echoed.count > 0);
    for (echoed.from[0..echoed.count]) |f| try std.testing.expect(f == null or f == @as(?*const anyopaque, &client_a));
    // Redo all five: the sound after INIT again.
    for (0..5) |_| {
        len = app.processCommandFrom(&client_a, "{\"cmd\":\"redo\"}", &buf);
        try std.testing.expect(std.mem.indexOf(u8, buf[0..len], ok) != null);
    }
    try std.testing.expectEqual(cutoff_default, states[0].read_snapshot().values[cutoff]);
    var msg: [1024]u8 = undefined;
    const n = undo_mod.format_status(app.history.status(), &msg);
    try std.testing.expect(std.mem.startsWith(u8, msg[0..n], "{\"type\":\"undo_state\",\"undo\":5,\"redo\":0,\"next_undo\":{\"kind\":\"init\",\"label\":\"INIT\""));
}

/// The sample engines of a test: the slots and paths of `Engine`, without it.
const TestSampler = struct {
    const sample_slots = @import("../engine/sample_slots.zig");
    const Layer = struct { samples: sample_slots.Slots = .{ .{}, .{}, .{} } };
    layers: [sample_paths_mod.LAYERS]Layer = [_]Layer{.{}} ** sample_paths_mod.LAYERS,
    sample_paths: sample_paths_mod.PathStore = .{},

    pub fn part_at(self: *TestSampler, layer: usize) *Layer {
        return &self.layers[layer];
    }

    pub fn set_sample_file(self: *TestSampler, layer: usize, osc: usize, path: ?[]const u8) !sample_slots.Loaded {
        if (layer >= sample_paths_mod.LAYERS or osc >= sample_paths_mod.OSCS) return error.OutOfRange;
        return sample_slots.load(&self.part_at(layer).samples[osc], &self.sample_paths, layer, osc, path);
    }

    /// The length of what the oscillator plays (0: nothing).
    fn plays(self: *TestSampler, layer: usize, osc: usize) usize {
        return if (self.part_at(layer).samples[osc].current.load(.seq_cst)) |sample| sample.frames else 0;
    }

    // The part of a state this test needs, as engine/state_tail.zig reads it.
    fn write_tail(ctx: *anyopaque, out: []u8) usize {
        const self: *TestSampler = @ptrCast(@alignCast(ctx));
        return self.sample_paths.write_section(out);
    }
    fn read_tail(ctx: *anyopaque, bytes: []const u8) void {
        const self: *TestSampler = @ptrCast(@alignCast(ctx));
        var paths: sample_paths_mod.Paths = undefined;
        _ = sample_paths_mod.read_paths(bytes, &paths);
        sample_slots.load_paths(self, &paths);
    }
};

/// A mono 16-bit WAV of `frames` samples; its whole path, the caller's.
fn write_test_wav(dir: std.fs.Dir, name: []const u8, comptime frames: u32) ![]u8 {
    var bytes = [_]u8{0} ** (44 + 2 * frames);
    @memcpy(bytes[0..4], "RIFF");
    std.mem.writeInt(u32, bytes[4..8], 36 + 2 * frames, .little);
    @memcpy(bytes[8..16], "WAVEfmt ");
    std.mem.writeInt(u32, bytes[16..20], 16, .little);
    std.mem.writeInt(u16, bytes[20..22], 1, .little);
    std.mem.writeInt(u16, bytes[22..24], 1, .little);
    std.mem.writeInt(u32, bytes[24..28], 48_000, .little);
    std.mem.writeInt(u32, bytes[28..32], 96_000, .little);
    std.mem.writeInt(u16, bytes[32..34], 2, .little);
    std.mem.writeInt(u16, bytes[34..36], 16, .little);
    @memcpy(bytes[36..40], "data");
    std.mem.writeInt(u32, bytes[40..44], 2 * frames, .little);
    for (0..frames) |i| std.mem.writeInt(i16, bytes[44 + 2 * i ..][0..2], if (i % 2 == 0) 8000 else -8000, .little);
    try dir.writeFile(.{ .sub_path = name, .data = &bytes });
    return dir.realpathAlloc(std.testing.allocator, name);
}

test "the morph after undo, INIT, a varied sound, a scene recalled and a preset" {
    const allocator = std.testing.allocator;
    const states = try allocator.create([param_mod.LAYER_COUNT]ParamState);
    defer allocator.destroy(states);
    const managers = try allocator.create([param_mod.LAYER_COUNT]scenes_mod.SceneManager);
    defer allocator.destroy(managers);
    var host = preset_library.Host{ .states = undefined, .managers = undefined };
    for (states, managers, &host.states, &host.managers, 0..) |*s, *m, *sp, *mp, i| {
        s.* = .{ .snapshots = undefined, .latest = undefined, .reading = undefined, .mutex = .{} };
        s.init_of(i);
        m.* = .{ .layer = @intCast(i) };
        sp.* = s;
        mp.* = m;
    }
    var learn = midi_learn_mod.MidiLearn{};
    var atoms = ctl_socket.makeDummyMetering();
    var wave = [_]f32{0.0} ** 512;
    var fft = [_]f32{0.0} ** 512;
    var seq = std.atomic.Value(u64).init(0);
    var notes = [_]u8{0} ** 16;
    var period = std.atomic.Value(u32).init(0);
    var cc_num = std.atomic.Value(u8).init(0);
    var cc_val = std.atomic.Value(u8).init(0);
    var cc_channel = std.atomic.Value(u8).init(0);
    var cc_seq = std.atomic.Value(u32).init(0);
    var app = WsApp.init(&states[0], &learn, atoms.source(), ignore_midi, &wave, &fft, &seq, &notes, &period, &cc_num, &cc_val, &cc_channel, &cc_seq);
    app.history = undo_mod.History.init(allocator);
    defer app.history.deinit();
    app.set_layer_states(host.states);
    app.set_scene_managers(host.managers);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const library = try preset_library.PresetLibrary.init(allocator, host, try tmp.dir.realpath(".", &root_buf));
    defer library.deinit();
    app.presets = library;

    // The detune and the place of oscillator 1 on layer C, by the commands a window sends.
    const At = struct {
        app: *WsApp,
        state: *ParamState,
        sm: *scenes_mod.SceneManager,
        const who: u8 = 1;
        const Both = [2]f64;

        fn send(self: @This(), comptime text: []const u8) !void {
            var buf: [RESP_BUF_SIZE]u8 = undefined;
            const len = self.app.processCommandFrom(&who, text, &buf);
            if (std.mem.indexOf(u8, buf[0..len], "\"ok\":true") == null) {
                std.debug.print("\n  {s}: {s}\n", .{ text, buf[0..len] });
                return error.TestUnexpectedResult;
            }
        }
        fn turn(self: @This(), comptime id: ParamID, comptime to: []const u8) !void {
            try self.send(std.fmt.comptimePrint("{{\"cmd\":\"set_param\",\"id\":{d},\"val\":{s}}}", .{ 2000 + @intFromEnum(id), to }));
            self.app.history.tick(nowMs() + 10 * undo_mod.IDLE_MS); // a step of its own
        }
        fn rest(self: @This()) Both {
            for (0..50) |_| _ = self.sm.tick_once(self.state, 2.0);
            return .{ self.state.latest_value(@intFromEnum(ParamID.osc1_detune)), self.state.latest_value(@intFromEnum(ParamID.osc1_pan)) };
        }
        fn ride(self: @This(), x: f64) Both {
            self.state.set_param(.scene_morph_x, x);
            return self.rest();
        }
        fn is(want: Both, got: Both) !void {
            for (want, got) |w, g| try std.testing.expectApproxEqAbs(w, g, 1e-6);
        }
    };
    const c = At{ .app = &app, .state = &states[2], .sm = &managers[2] };
    inline for (.{ "0", "20", "40", "60" }, .{ "0", "0.4", "-0.4", "0.8" }, .{ "0", "1", "2", "3" }) |detune, place, idx| {
        try c.turn(.osc1_detune, detune);
        try c.turn(.osc1_pan, place);
        try c.send("{\"cmd\":\"scene_save\",\"layer\":2,\"idx\":" ++ idx ++ "}");
    }
    states[2].set_param(.scene_morph_enable, 1.0);
    try At.is(.{ 4.0, 0.08 }, c.ride(0.2));

    // A knob turned stays; undone it is the morph's again, where the morph is by now; done again, not.
    try c.turn(.osc1_detune, "44");
    try At.is(.{ 44.0, 0.2 }, c.ride(0.5));
    try c.send("{\"cmd\":\"undo\"}");
    try At.is(.{ 10.0, 0.2 }, c.rest());
    try At.is(.{ 14.0, 0.28 }, c.ride(0.7));
    try c.send("{\"cmd\":\"redo\"}");
    try At.is(.{ 44.0, 0.2 }, c.ride(0.5));
    // A second turn undone: the first one holds.
    try c.turn(.osc1_detune, "55");
    _ = c.rest();
    try c.send("{\"cmd\":\"undo\"}");
    try At.is(.{ 44.0, 0.28 }, c.ride(0.7));
    try c.send("{\"cmd\":\"undo\"}");
    try At.is(.{ 10.0, 0.2 }, c.ride(0.5));

    // A varied sound sets many at once, in one gesture: what it set stays, undone all of it is the morph's.
    try c.send("{\"cmd\":\"undo_gesture\",\"val\":1}");
    try c.turn(.osc1_detune, "-31");
    try c.turn(.osc1_pan, "-0.9");
    try c.send("{\"cmd\":\"undo_gesture\",\"val\":0}");
    try At.is(.{ -31.0, -0.9 }, c.ride(0.2));
    try c.send("{\"cmd\":\"undo\"}");
    try At.is(.{ 14.0, 0.28 }, c.ride(0.7));

    // A scene recalled is all the morph's; undone, the knob turned before is where it was and stays there.
    try c.turn(.osc1_detune, "44");
    _ = c.rest();
    try c.send("{\"cmd\":\"scene_recall\",\"layer\":2,\"idx\":1}");
    try At.is(.{ 10.0, 0.2 }, c.ride(0.5));
    try c.send("{\"cmd\":\"undo\"}");
    try At.is(.{ 44.0, 0.28 }, c.rest());
    try At.is(.{ 44.0, 0.2 }, c.ride(0.5));

    // The same with the morph gone on before the undo: what it moved meanwhile goes back as well.
    try c.send("{\"cmd\":\"scene_recall\",\"layer\":2,\"idx\":0}");
    _ = c.ride(0.9);
    try c.send("{\"cmd\":\"undo\"}");
    try At.is(.{ 44.0, 0.2 }, c.rest());

    // INIT switches the morph off; undone, the sound is what it was and nothing moves it.
    try c.send("{\"cmd\":\"reset\"}");
    _ = c.rest();
    try c.send("{\"cmd\":\"undo\"}");
    const undone = states[2].latest_version();
    try At.is(.{ 44.0, 0.2 }, c.rest());
    try std.testing.expectEqual(undone, states[2].latest_version());
    try At.is(.{ 44.0, 0.28 }, c.ride(0.7));
    // INIT and the morph on again: it moves all of it.
    try c.send("{\"cmd\":\"reset\"}");
    states[2].set_param(.scene_morph_enable, 1.0);
    try At.is(.{ 10.0, 0.2 }, c.ride(0.5));
    try c.send("{\"cmd\":\"undo\"}");
    try At.is(.{ 44.0, 0.28 }, c.rest());

    // A preset with scenes of its own is all the morph's; undone, the sound has its own scenes back.
    try c.send("{\"cmd\":\"preset_save\",\"id_str\":\"First\",\"category\":\"keys\"}");
    library.measurer.waitIdle();
    try c.turn(.osc1_detune, "-50");
    try c.turn(.osc1_pan, "-1");
    try c.send("{\"cmd\":\"scene_save\",\"layer\":2,\"idx\":0}");
    try At.is(.{ -15.0, -0.3 }, c.ride(0.5));
    try c.send("{\"cmd\":\"preset_load\",\"id_str\":\"First\"}");
    try At.is(.{ 10.0, 0.2 }, c.ride(0.5));
    try c.send("{\"cmd\":\"undo\"}");
    try At.is(.{ -15.0, -0.3 }, c.rest());
    try At.is(.{ 6.0, 0.12 }, c.ride(0.8));
    try c.send("{\"cmd\":\"redo\"}");
    try At.is(.{ 10.0, 0.2 }, c.ride(0.5));
}

test "the files of the sample engines go with a preset, INIT and undo, and every client is told which play now" {
    const allocator = std.testing.allocator;
    const layers = try allocator.create([param_mod.LAYER_COUNT]ParamState);
    defer allocator.destroy(layers);
    const managers = try allocator.create([param_mod.LAYER_COUNT]scenes_mod.SceneManager);
    defer allocator.destroy(managers);
    const sampler = try allocator.create(TestSampler);
    defer allocator.destroy(sampler);
    sampler.* = .{};
    defer for (&sampler.layers) |*s| TestSampler.sample_slots.deinit(&s.samples);
    var host = preset_library.Host{ .states = undefined, .managers = undefined, .tail = .{ .ctx = sampler, .write = TestSampler.write_tail, .read = TestSampler.read_tail } };
    for (layers, managers, &host.states, &host.managers, 0..) |*s, *m, *sp, *mp, i| {
        s.* = .{ .snapshots = undefined, .latest = undefined, .reading = undefined, .mutex = .{} };
        s.init_of(i);
        m.* = .{};
        sp.* = s;
        mp.* = m;
    }
    var learn = midi_learn_mod.MidiLearn{};
    var atoms = ctl_socket.makeDummyMetering();
    var wave = [_]f32{0.0} ** 512;
    var fft = [_]f32{0.0} ** 512;
    var seq = std.atomic.Value(u64).init(0);
    var notes = [_]u8{0} ** 16;
    var period = std.atomic.Value(u32).init(0);
    var cc_num = std.atomic.Value(u8).init(0);
    var cc_val = std.atomic.Value(u8).init(0);
    var cc_channel = std.atomic.Value(u8).init(0);
    var cc_seq = std.atomic.Value(u32).init(0);
    var app = WsApp.init(&layers[0], &learn, atoms.source(), ignore_midi, &wave, &fft, &seq, &notes, &period, &cc_num, &cc_val, &cc_channel, &cc_seq);
    app.history = undo_mod.History.init(allocator);
    defer app.history.deinit();
    app.set_layer_states(host.states);
    app.set_scene_managers(host.managers);
    app.sample_loader = ws_samples.Loader.of(sampler);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.makePath("user");
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = try tmp.dir.realpath(".", &root_buf);
    var user_buf: [std.fs.max_path_bytes]u8 = undefined;
    const library = try preset_library.PresetLibrary.init(allocator, host, try std.fmt.bufPrint(&user_buf, "{s}/user", .{root}));
    defer library.deinit();
    app.presets = library;
    const piano = try write_test_wav(tmp.dir, "piano.wav", 300);
    defer allocator.free(piano);
    const drum = try write_test_wav(tmp.dir, "drum.wav", 120);
    defer allocator.free(drum);

    // What the clients are told, by the thread that tells them.
    const Told = struct {
        text: [8192]u8 = undefined,
        len: usize = 0,
        count: usize = 0,
        fn send(self: *@This(), data: []const u8) void {
            self.len = @min(data.len, self.text.len);
            @memcpy(self.text[0..self.len], data[0..self.len]);
            self.count += 1;
        }
        fn holds(self: *const @This(), what: []const u8) bool {
            return std.mem.indexOf(u8, self.text[0..self.len], what) != null;
        }
    };
    var told = Told{};
    const tick = struct {
        fn run(a: *WsApp, t: *Told) void {
            a.sample_pusher.tick(a.sample_loader.?.paths, t, Told.send);
        }
    }.run;
    const ok = "\"ok\":true";
    var buf: [RESP_BUF_SIZE]u8 = undefined;
    var cmd_buf: [2 * std.fs.max_path_bytes]u8 = undefined;

    // A file loaded by hand: a step of its own, answered with its path, told to all.
    var len = app.processCommand(try std.fmt.bufPrint(&cmd_buf, "{{\"cmd\":\"sample_file\",\"osc\":0,\"path\":\"{s}\"}}", .{piano}), &buf);
    try std.testing.expect(std.mem.indexOf(u8, buf[0..len], ok) != null);
    try std.testing.expect(std.mem.indexOf(u8, buf[0..len], piano) != null);
    try std.testing.expectEqual(@as(usize, 300), sampler.plays(0, 0));
    tick(&app, &told);
    try std.testing.expect(told.holds(piano) and told.holds("\"frames\":300,\"rate\":48000,\"missing\":false"));
    app.history.tick(nowMs() + 10 * undo_mod.IDLE_MS);
    try std.testing.expectEqual(@as(usize, 1), app.history.status().undo);
    try std.testing.expectEqual(undo_mod.ObjectKind.sample, app.history.status().next_undo.?.object_kind.?);
    // Nothing changed: nothing told. A refused file is no step and no change.
    tick(&app, &told);
    len = app.processCommand("{\"cmd\":\"sample_file\",\"osc\":0,\"path\":\"/nonexistent/x.wav\"}", &buf);
    try std.testing.expect(std.mem.indexOf(u8, buf[0..len], "no such file") != null);
    tick(&app, &told);
    try std.testing.expectEqual(@as(usize, 1), told.count);

    // A preset with the piano; then the drum on layer B and none on A.
    len = app.processCommand("{\"cmd\":\"preset_save\",\"id_str\":\"Piano\",\"category\":\"keys\"}", &buf);
    try std.testing.expect(std.mem.indexOf(u8, buf[0..len], ok) != null);
    len = app.processCommand("{\"cmd\":\"sample_file\",\"osc\":0,\"path\":\"off\"}", &buf);
    try std.testing.expect(std.mem.indexOf(u8, buf[0..len], "sample_file off") != null);
    len = app.processCommand(try std.fmt.bufPrint(&cmd_buf, "{{\"cmd\":\"sample_file\",\"layer\":1,\"osc\":2,\"path\":\"{s}\"}}", .{drum}), &buf);
    try std.testing.expect(std.mem.indexOf(u8, buf[0..len], ok) != null);
    tick(&app, &told);
    try std.testing.expect(told.holds("drum.wav") and !told.holds("piano.wav"));

    // The preset: its file plays and is told, the drum is gone. One undo: the other way round.
    len = app.processCommand("{\"cmd\":\"preset_load\",\"id_str\":\"Piano\"}", &buf);
    try std.testing.expect(std.mem.indexOf(u8, buf[0..len], ok) != null);
    tick(&app, &told);
    try std.testing.expectEqual(@as(usize, 300), sampler.plays(0, 0));
    try std.testing.expectEqual(@as(usize, 0), sampler.plays(1, 2));
    try std.testing.expect(told.holds("piano.wav") and !told.holds("drum.wav"));
    _ = app.processCommand("{\"cmd\":\"undo\"}", &buf);
    tick(&app, &told);
    try std.testing.expectEqual(@as(usize, 0), sampler.plays(0, 0));
    try std.testing.expectEqual(@as(usize, 120), sampler.plays(1, 2));
    try std.testing.expect(told.holds("drum.wav") and !told.holds("piano.wav"));
    _ = app.processCommand("{\"cmd\":\"redo\"}", &buf);
    try std.testing.expectEqual(@as(usize, 300), sampler.plays(0, 0));
    try std.testing.expectEqual(@as(usize, 0), sampler.plays(1, 2));

    // INIT holds no file; its undo brings the preset's back.
    _ = app.processCommand("{\"cmd\":\"reset\"}", &buf);
    tick(&app, &told);
    try std.testing.expectEqual(@as(usize, 0), sampler.plays(0, 0));
    try std.testing.expect(told.holds("\"files\":[]"));
    // The file moved away meanwhile: silent, but named as missing, and saved so.
    try tmp.dir.rename("piano.wav", "elsewhere.wav");
    _ = app.processCommand("{\"cmd\":\"undo\"}", &buf);
    tick(&app, &told);
    try std.testing.expectEqual(@as(usize, 0), sampler.plays(0, 0));
    try std.testing.expect(told.holds(piano) and told.holds("\"missing\":true"));
    try std.testing.expectEqualStrings(piano, sampler.sample_paths.path_of(0, 0).text());
    // Back in its place, the preset plays it again.
    try tmp.dir.rename("elsewhere.wav", "piano.wav");
    _ = app.processCommand("{\"cmd\":\"preset_load\",\"id_str\":\"Piano\"}", &buf);
    tick(&app, &told);
    try std.testing.expectEqual(@as(usize, 300), sampler.plays(0, 0));
    try std.testing.expect(told.holds("\"missing\":false"));
}

test "files loaded on two threads at once: the one that is named is the one that plays" {
    const allocator = std.testing.allocator;
    const sampler = try allocator.create(TestSampler);
    defer allocator.destroy(sampler);
    sampler.* = .{};
    defer for (&sampler.layers) |*s| TestSampler.sample_slots.deinit(&s.samples);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const piano = try write_test_wav(tmp.dir, "piano.wav", 300);
    defer allocator.free(piano);
    const drum = try write_test_wav(tmp.dir, "drum.wav", 120);
    defer allocator.free(drum);
    const Loads = struct {
        fn run(s: *TestSampler, path: []const u8) void {
            for (0..20) |_| TestSampler.sample_slots.restore(s, 0, 0, path);
        }
    };
    for (0..20) |_| {
        const other = try std.Thread.spawn(.{}, Loads.run, .{ sampler, drum });
        Loads.run(sampler, piano);
        other.join();
        const named = sampler.sample_paths.path_of(0, 0);
        const frames: usize = if (std.mem.eql(u8, named.text(), piano)) 300 else 120;
        try std.testing.expectEqual(frames, sampler.plays(0, 0));
    }
}

test "a client dropped for a send that failed leaves no gesture open in the history" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const state = try allocator.create(ParamState);
    defer allocator.destroy(state);
    state.* = .{ .snapshots = undefined, .latest = undefined, .reading = undefined, .mutex = .{} };
    state.init();
    var learn = midi_learn_mod.MidiLearn{};
    var atoms = ctl_socket.makeDummyMetering();
    var wave = [_]f32{0.0} ** 512;
    var fft = [_]f32{0.0} ** 512;
    var seq = std.atomic.Value(u64).init(0);
    var notes = [_]u8{0} ** 16;
    var period = std.atomic.Value(u32).init(0);
    var cc_num = std.atomic.Value(u8).init(0);
    var cc_val = std.atomic.Value(u8).init(0);
    var cc_channel = std.atomic.Value(u8).init(0);
    var cc_seq = std.atomic.Value(u32).init(0);
    var app = WsApp.init(state, &learn, atoms.source(), ignore_midi, &wave, &fft, &seq, &notes, &period, &cc_num, &cc_val, &cc_channel, &cc_seq);
    app.history = undo_mod.History.init(allocator);
    defer app.history.deinit();

    const pair = try TestPair.open();
    var conn = testConn(pair.ours);
    try std.testing.expect(app.addClient(&conn));
    app.clientAnswered(&conn);
    var buf: [RESP_BUF_SIZE]u8 = undefined;
    _ = app.processCommandFrom(&conn, "{\"cmd\":\"undo_gesture\",\"val\":1}", &buf);
    _ = app.processCommandFrom(&conn, "{\"cmd\":\"set_param\",\"id\":31,\"val\":500}", &buf);
    // The window is gone: the next frame finds nobody and takes it off the list.
    pair.leave();
    for (0..2) |_| WsApp.sendOrDrop(&app.client_count, &app.clients[0], .text, "x");
    try std.testing.expect(app.clients[0].conn == null);
    // Then the library's reader ends and says so.
    app.removeClient(&conn);
    std.posix.close(pair.ours);
    try std.testing.expectEqual(@as(u32, 0), app.client_count.load(.acquire));
    for (app.history.open) |open| try std.testing.expect(open == null);
    try std.testing.expectEqual(@as(usize, 1), app.history.status().undo);
}

test "undo pressed with the mouse: the gesture its click opens is empty and no step; one undo takes exactly one step back (#535)" {
    var state: ParamState = .{ .snapshots = undefined, .latest = undefined, .reading = undefined, .mutex = .{} };
    state.init();
    var learn = midi_learn_mod.MidiLearn{};
    var atoms = ctl_socket.makeDummyMetering();
    var wave = [_]f32{0.0} ** 512;
    var fft = [_]f32{0.0} ** 512;
    var seq = std.atomic.Value(u64).init(0);
    var notes = [_]u8{0} ** 16;
    var period = std.atomic.Value(u32).init(0);
    var cc_num = std.atomic.Value(u8).init(0);
    var cc_val = std.atomic.Value(u8).init(0);
    var cc_channel = std.atomic.Value(u8).init(0);
    var cc_seq = std.atomic.Value(u32).init(0);
    var app = WsApp.init(&state, &learn, atoms.source(), ignore_midi, &wave, &fft, &seq, &notes, &period, &cc_num, &cc_val, &cc_channel, &cc_seq);
    app.history = undo_mod.History.init(std.testing.allocator);
    defer app.history.deinit();
    const tuning = try std.testing.allocator.create(microtuning_mod.TuningStore);
    defer std.testing.allocator.destroy(tuning);
    tuning.* = .{};
    tuning.init();
    app.set_tuning(tuning);
    var buf: [RESP_BUF_SIZE]u8 = undefined;
    const ui: u8 = 1;
    const cutoff = @intFromEnum(ParamID.filter_cutoff);
    // Two knob moves, each a gesture of its own (pointer down, values, pointer up).
    for ([_][]const u8{ "{\"cmd\":\"set_param\",\"id\":31,\"val\":500}", "{\"cmd\":\"set_param\",\"id\":31,\"val\":700}" }) |move| {
        _ = app.processCommandFrom(&ui, "{\"cmd\":\"undo_gesture\",\"val\":1}", &buf);
        _ = app.processCommandFrom(&ui, move, &buf);
        _ = app.processCommandFrom(&ui, "{\"cmd\":\"undo_gesture\",\"val\":0}", &buf);
    }
    // A tuning chosen with the mouse: the list's pointer down opens a gesture, the choice comes inside it.
    _ = app.processCommandFrom(&ui, "{\"cmd\":\"undo_gesture\",\"val\":1}", &buf);
    _ = app.processCommandFrom(&ui, "{\"cmd\":\"tuning_load\",\"factory\":\"Vallotti\"}", &buf);
    _ = app.processCommandFrom(&ui, "{\"cmd\":\"undo_gesture\",\"val\":0}", &buf);
    try std.testing.expectEqual(@as(usize, 3), app.history.status().undo);
    // The undo arrow clicked: pointer down (a gesture), undo, pointer up.
    _ = app.processCommandFrom(&ui, "{\"cmd\":\"undo_gesture\",\"val\":1}", &buf);
    var len = app.processCommandFrom(&ui, "{\"cmd\":\"undo\"}", &buf);
    try std.testing.expect(std.mem.indexOf(u8, buf[0..len], "\"ok\":true") != null);
    _ = app.processCommandFrom(&ui, "{\"cmd\":\"undo_gesture\",\"val\":0}", &buf);
    var def: microtuning_mod.Definition = undefined;
    tuning.get(&def);
    try std.testing.expect(!def.active);
    try std.testing.expectEqual(@as(f64, 700.0), state.read_snapshot().values[cutoff]);
    try std.testing.expectEqual(@as(usize, 2), app.history.status().undo);
    try std.testing.expectEqual(@as(usize, 1), app.history.status().redo);
    // Once more: one knob move back, the first stays.
    _ = app.processCommandFrom(&ui, "{\"cmd\":\"undo_gesture\",\"val\":1}", &buf);
    len = app.processCommandFrom(&ui, "{\"cmd\":\"undo\"}", &buf);
    _ = app.processCommandFrom(&ui, "{\"cmd\":\"undo_gesture\",\"val\":0}", &buf);
    try std.testing.expectEqual(@as(f64, 500.0), state.read_snapshot().values[cutoff]);
    try std.testing.expectEqual(@as(usize, 1), app.history.status().undo);
    try std.testing.expectEqual(@as(usize, 2), app.history.status().redo);
}

fn nowMs() i64 {
    return std.time.milliTimestamp();
}

test "ws server: a port another socket holds is an error at start, and stop and deinit after it close nothing that is not theirs (#535)" {
    // Another socket listens on the port, without SO_REUSEPORT (a port a
    // client's connection or another program holds): the library's bind
    // fails in its listener thread. Before 2026-12-02 start returned as if
    // it listened and stop closed an unset descriptor (a panic in close).
    const fd = try std.posix.socket(std.posix.AF.INET, std.posix.SOCK.STREAM, 0);
    defer std.posix.close(fd);
    var addr = std.net.Address.initIp4(.{ 127, 0, 0, 1 }, 0);
    try std.posix.bind(fd, &addr.any, addr.getOsSockLen());
    try std.posix.listen(fd, 1);
    var len: std.posix.socklen_t = addr.getOsSockLen();
    try std.posix.getsockname(fd, &addr.any, &len);

    var state: ParamState = .{ .snapshots = undefined, .latest = undefined, .reading = undefined, .mutex = .{} };
    state.init();
    var learn = midi_learn_mod.MidiLearn{};
    var atoms = ctl_socket.makeDummyMetering();
    var wave = [_]f32{0.0} ** 512;
    var fft = [_]f32{0.0} ** 512;
    var seq = std.atomic.Value(u64).init(0);
    var notes = [_]u8{0} ** 16;
    var period = std.atomic.Value(u32).init(0);
    var cc_num = std.atomic.Value(u8).init(0);
    var cc_val = std.atomic.Value(u8).init(0);
    var cc_channel = std.atomic.Value(u8).init(0);
    var cc_seq = std.atomic.Value(u32).init(0);
    var app = WsApp.init(&state, &learn, atoms.source(), ignore_midi, &wave, &fft, &seq, &notes, &period, &cc_num, &cc_val, &cc_channel, &cc_seq);
    var server = try WsServer.initAt(std.testing.allocator, &app, "127.0.0.1", addr.getPort());
    // As every caller does: deinit (which stops) whatever start said.
    defer server.deinit();
    try std.testing.expectError(error.ListenFailed, server.start());
    try std.testing.expect(!app.running.load(.acquire));
    server.stop();
}

test "ws server: start waits for its listener; a wake-up without it up, or meant for another, is no failure, and a failed listener is (#650)" {
    // What start waits on, with a condition woken again and again while the
    // listener is neither up nor failed. Before #650 start waited once (the
    // library's listenInNewThread): such a wake-up was taken for a failed
    // listener, which was joined while it went on listening (the host hung).
    const Waiter = struct {
        mutex: std.Thread.Mutex = .{},
        cond: std.Thread.Condition = .{},
        signals: [1]std.posix.fd_t = .{ws_listener.NOT_LISTENING},
        failed: bool = false,
        result: ?bool = null,
        done: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
        fn run(self: *@This()) void {
            self.result = ws_listener.awaitListening(&self.mutex, &self.cond, &self.signals, &self.failed);
            self.done.store(true, .release);
        }
        fn wake(self: *@This()) void {
            self.mutex.lock();
            defer self.mutex.unlock();
            self.cond.broadcast();
        }
    };
    for ([_]bool{ true, false }) |comes_up| {
        var w = Waiter{};
        const t = try std.Thread.spawn(.{}, Waiter.run, .{&w});
        // Wake-ups without the listener up, for 60 ms.
        for (0..12) |_| {
            std.Thread.sleep(5 * std.time.ns_per_ms);
            w.wake();
        }
        try std.testing.expect(!w.done.load(.acquire));
        // Up (its slot holds a descriptor), or failed.
        {
            w.mutex.lock();
            defer w.mutex.unlock();
            if (comes_up) w.signals[0] = 7 else w.failed = true;
            w.cond.broadcast();
        }
        t.join();
        try std.testing.expectEqual(comes_up, w.result.?);
    }
}

test "ws server: a second WorldSynth on the same port is ListenFailed, not a silent sharer (SO_REUSEPORT), and the first keeps it alone (#650)" {
    // The library's listener sets SO_REUSEPORT: a second listener with it
    // binds the same port without an error and the kernel shares the
    // connections between them. Two servers as two instances would be.
    var state: ParamState = .{ .snapshots = undefined, .latest = undefined, .reading = undefined, .mutex = .{} };
    state.init();
    var learn = midi_learn_mod.MidiLearn{};
    var atoms = ctl_socket.makeDummyMetering();
    var wave = [_]f32{0.0} ** 512;
    var fft = [_]f32{0.0} ** 512;
    var seq = std.atomic.Value(u64).init(0);
    var notes = [_]u8{0} ** 16;
    var period = std.atomic.Value(u32).init(0);
    var cc_num = std.atomic.Value(u8).init(0);
    var cc_val = std.atomic.Value(u8).init(0);
    var cc_channel = std.atomic.Value(u8).init(0);
    var cc_seq = std.atomic.Value(u32).init(0);
    var app_a = WsApp.init(&state, &learn, atoms.source(), ignore_midi, &wave, &fft, &seq, &notes, &period, &cc_num, &cc_val, &cc_channel, &cc_seq);
    var app_b = WsApp.init(&state, &learn, atoms.source(), ignore_midi, &wave, &fft, &seq, &notes, &period, &cc_num, &cc_val, &cc_channel, &cc_seq);
    // A port nobody listens on.
    const probe = try std.posix.socket(std.posix.AF.INET, std.posix.SOCK.STREAM, 0);
    var addr = std.net.Address.initIp4(.{ 127, 0, 0, 1 }, 0);
    try std.posix.bind(probe, &addr.any, addr.getOsSockLen());
    var len: std.posix.socklen_t = addr.getOsSockLen();
    try std.posix.getsockname(probe, &addr.any, &len);
    std.posix.close(probe);
    const port = addr.getPort();

    var a = try WsServer.initAt(std.testing.allocator, &app_a, "127.0.0.1", port);
    defer a.deinit();
    try a.start();
    try std.testing.expectEqual(@as(?usize, 1), ws_listener.listenersOn("127.0.0.1", port));
    var b = try WsServer.initAt(std.testing.allocator, &app_b, "127.0.0.1", port);
    defer b.deinit();
    try std.testing.expectError(error.ListenFailed, b.start());
    // The first alone on it, and still answering.
    try std.testing.expectEqual(@as(?usize, 1), ws_listener.listenersOn("127.0.0.1", port));
    const client = try std.net.tcpConnectToAddress(std.net.Address.initIp4(.{ 127, 0, 0, 1 }, port));
    client.close();
}

/// Whether this machine has [::1], asked with a socket of the test's own and
/// not with the server's code. Only the two answers "no IPv6" count as none.
fn has_ipv6_loopback() !bool {
    const fd = std.posix.socket(std.posix.AF.INET6, std.posix.SOCK.STREAM | std.posix.SOCK.CLOEXEC, 0) catch |err| return if (err == error.AddressFamilyNotSupported) false else err;
    defer std.posix.close(fd);
    const any_port = std.net.Address.initIp6(.{0} ** 15 ++ .{1}, 0, 0, 0);
    std.posix.bind(fd, &any_port.any, any_port.getOsSockLen()) catch |err| return if (err == error.AddressNotAvailable) false else err;
    return true;
}

test "ws server: of the kernel's listeners those on 127.0.0.1, 0.0.0.0, :: and ::ffff:127.0.0.1 take a client of 127.0.0.1, one on [::1] does not (#650 review)" {
    // As the kernel writes them.
    const own: u32 = 0x0100007F;
    try std.testing.expect(ws_listener.meets("0100007F", false, own));
    try std.testing.expect(ws_listener.meets("00000000", false, own));
    try std.testing.expect(ws_listener.meets("0200007F", false, 0));
    try std.testing.expect(!ws_listener.meets("0200007F", false, own));
    try std.testing.expect(ws_listener.meets("00000000000000000000000000000000", true, own));
    try std.testing.expect(ws_listener.meets("0000000000000000FFFF00000100007F", true, own));
    try std.testing.expect(!ws_listener.meets("0000000000000000FFFF00000200007F", true, own));
    try std.testing.expect(!ws_listener.meets("00000000000000000000000001000000", true, own));
}

test "ws server: a program listening on [::1] at the same port does not take it from a server on 127.0.0.1 or 0.0.0.0 (#650 review)" {
    if (!try has_ipv6_loopback()) {
        std.debug.print("\n[#650] skipped: no [::1] on this machine (no IPv6), so nothing can listen there\n", .{});
        return error.SkipZigTest;
    }
    // A port nobody listens on.
    const probe = try std.posix.socket(std.posix.AF.INET, std.posix.SOCK.STREAM, 0);
    var addr = std.net.Address.initIp4(.{ 127, 0, 0, 1 }, 0);
    try std.posix.bind(probe, &addr.any, addr.getOsSockLen());
    var len: std.posix.socklen_t = addr.getOsSockLen();
    try std.posix.getsockname(probe, &addr.any, &len);
    std.posix.close(probe);
    const port = addr.getPort();
    try std.testing.expectEqual(@as(?usize, 0), ws_listener.listenersOn("127.0.0.1", port));
    // A pure IPv6 listener on [::1] at that port.
    const six = try std.posix.socket(std.posix.AF.INET6, std.posix.SOCK.STREAM | std.posix.SOCK.CLOEXEC, 0);
    defer std.posix.close(six);
    try std.posix.setsockopt(six, std.posix.IPPROTO.IPV6, std.os.linux.IPV6.V6ONLY, &std.mem.toBytes(@as(c_int, 1)));
    const loop6 = std.net.Address.initIp6(.{0} ** 15 ++ .{1}, port, 0, 0);
    try std.posix.bind(six, &loop6.any, loop6.getOsSockLen());
    try std.posix.listen(six, 1);
    try std.testing.expectEqual(@as(?usize, 0), ws_listener.listenersOn("127.0.0.1", port));
    try std.testing.expectEqual(@as(?usize, 0), ws_listener.listenersOn("0.0.0.0", port));
    // And a server on 127.0.0.1 starts on the port the [::1] listener has.
    var state: ParamState = .{ .snapshots = undefined, .latest = undefined, .reading = undefined, .mutex = .{} };
    state.init();
    var learn = midi_learn_mod.MidiLearn{};
    var atoms = ctl_socket.makeDummyMetering();
    var wave = [_]f32{0.0} ** 512;
    var fft = [_]f32{0.0} ** 512;
    var seq = std.atomic.Value(u64).init(0);
    var notes = [_]u8{0} ** 16;
    var period = std.atomic.Value(u32).init(0);
    var cc_num = std.atomic.Value(u8).init(0);
    var cc_val = std.atomic.Value(u8).init(0);
    var cc_channel = std.atomic.Value(u8).init(0);
    var cc_seq = std.atomic.Value(u32).init(0);
    var app = WsApp.init(&state, &learn, atoms.source(), ignore_midi, &wave, &fft, &seq, &notes, &period, &cc_num, &cc_val, &cc_channel, &cc_seq);
    var server = try WsServer.initAt(std.testing.allocator, &app, "127.0.0.1", port);
    defer server.deinit();
    try server.start();
    try std.testing.expectEqual(@as(?usize, 1), ws_listener.listenersOn("127.0.0.1", port));
    const client = try std.net.tcpConnectToAddress(std.net.Address.initIp4(.{ 127, 0, 0, 1 }, port));
    client.close();
}

test "ws server: a program started while a server listens holds none of its stop pipes: they are kept from programs (FD_CLOEXEC); a window program held them and stop never returned; after stop neither end is open (#650)" {
    var state: ParamState = .{ .snapshots = undefined, .latest = undefined, .reading = undefined, .mutex = .{} };
    state.init();
    var learn = midi_learn_mod.MidiLearn{};
    var atoms = ctl_socket.makeDummyMetering();
    var wave = [_]f32{0.0} ** 512;
    var fft = [_]f32{0.0} ** 512;
    var seq = std.atomic.Value(u64).init(0);
    var notes = [_]u8{0} ** 16;
    var period = std.atomic.Value(u32).init(0);
    var cc_num = std.atomic.Value(u8).init(0);
    var cc_val = std.atomic.Value(u8).init(0);
    var cc_channel = std.atomic.Value(u8).init(0);
    var cc_seq = std.atomic.Value(u32).init(0);
    var app = WsApp.init(&state, &learn, atoms.source(), ignore_midi, &wave, &fft, &seq, &notes, &period, &cc_num, &cc_val, &cc_channel, &cc_seq);
    var server = try WsServer.initAt(std.testing.allocator, &app, "127.0.0.1", 0);
    defer server.deinit();
    try server.start();
    try std.testing.expect(server.server._signals.len >= 1);
    // Each stop pipe as the kernel names it, "pipe:[inode]".
    var names: [16][32]u8 = undefined;
    var named: [16][]const u8 = undefined;
    for (server.server._signals, 0..) |fd, i| {
        try std.testing.expect(fd >= 0);
        const st = try std.posix.fstat(fd);
        named[i] = try std.fmt.bufPrint(&names[i], "pipe:[{d}]", .{st.ino});
    }
    // What a program started now (fork and exec, as the window is) holds.
    const run = try std.process.Child.run(.{ .allocator = std.testing.allocator, .argv = &.{ "/bin/ls", "-l", "/proc/self/fd" } });
    defer std.testing.allocator.free(run.stdout);
    defer std.testing.allocator.free(run.stderr);
    try std.testing.expect(run.term == .Exited and run.term.Exited == 0);
    // The listing is read: its own standard streams are there.
    try std.testing.expect(std.mem.indexOf(u8, run.stdout, " 0 -> ") != null);
    for (named[0..server.server._signals.len]) |name| {
        if (std.mem.indexOf(u8, run.stdout, name) != null) {
            std.debug.print("a started program holds the stop pipe {s}:\n{s}\n", .{ name, run.stdout });
            return error.StopPipeInherited;
        }
    }
    // This process holds both ends of each while it listens, and neither
    // after stop: the library never closes the reading one.
    var table = try std.fs.openDirAbsolute("/proc/self/fd", .{ .iterate = true });
    defer table.close();
    const ends = struct {
        fn of(dir: std.fs.Dir, name: []const u8) !usize {
            var count: usize = 0;
            var it = dir.iterate();
            while (try it.next()) |entry| {
                const fd = std.fmt.parseInt(std.posix.fd_t, entry.name, 10) catch continue;
                var buf: [64]u8 = undefined;
                if (ws_listener.pipeName(dir, fd, &buf)) |n| count += @intFromBool(std.mem.eql(u8, n, name));
            }
            return count;
        }
    }.of;
    const pipes = server.server._signals.len;
    for (named[0..pipes]) |name| try std.testing.expectEqual(@as(usize, 2), try ends(table, name));
    server.stop();
    for (named[0..pipes]) |name| try std.testing.expectEqual(@as(usize, 0), try ends(table, name));
}

test "a metering frame ends with the stereo image, NaN without a measurement" {
    var state: ParamState = .{ .snapshots = undefined, .latest = undefined, .reading = undefined, .mutex = .{} };
    state.init();
    var learn = midi_learn_mod.MidiLearn{};
    var atoms = ctl_socket.makeDummyMetering();
    var wave = [_]f32{0.0} ** 512;
    var fft = [_]f32{0.0} ** 512;
    var seq = std.atomic.Value(u64).init(0);
    var notes = [_]u8{0} ** 16;
    var period = std.atomic.Value(u32).init(2667);
    var cc_num = std.atomic.Value(u8).init(0);
    var cc_val = std.atomic.Value(u8).init(0);
    var cc_channel = std.atomic.Value(u8).init(0);
    var cc_seq = std.atomic.Value(u32).init(0);
    var frame: [WsApp.METERING_FRAME_SIZE]u8 = undefined;
    const at = WsApp.METERING_STEREO_AT;

    // A source without the stereo meter: both NaN.
    var bare = WsApp.init(&state, &learn, atoms.source(), ignore_midi, &wave, &fft, &seq, &notes, &period, &cc_num, &cc_val, &cc_channel, &cc_seq);
    try std.testing.expectEqual(WsApp.METERING_FRAME_SIZE, bare.formatMeteringBinary(&frame));
    try std.testing.expect(std.math.isNan(@as(f32, @bitCast(std.mem.readInt(u32, frame[at..][0..4], .little)))));
    try std.testing.expect(std.math.isNan(@as(f32, @bitCast(std.mem.readInt(u32, frame[at + 4 ..][0..4], .little)))));

    // Measured: the right channel half as loud as the left, and then silence.
    var corr = std.atomic.Value(i32).init(0);
    var width = std.atomic.Value(i32).init(0);
    var source = atoms.source();
    source.stereo_correlation = &corr;
    source.stereo_width = &width;
    var app = WsApp.init(&state, &learn, source, ignore_midi, &wave, &fft, &seq, &notes, &period, &cc_num, &cc_val, &cc_channel, &cc_seq);
    var acc: stereo_meter.Accum = .{};
    acc.add(0.5, 0.25);
    acc.add(-0.5, -0.25);
    var image: stereo_meter.Image = .{};
    image.publish(acc, &corr, &width);
    _ = app.formatMeteringBinary(&frame);
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), @as(f32, @bitCast(std.mem.readInt(u32, frame[at..][0..4], .little))), 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, -9.5424), @as(f32, @bitCast(std.mem.readInt(u32, frame[at + 4 ..][0..4], .little))), 1e-3);
    var quiet: stereo_meter.Accum = .{};
    quiet.add(0.0, 0.0);
    image.publish(quiet, &corr, &width);
    _ = app.formatMeteringBinary(&frame);
    try std.testing.expect(std.math.isNan(@as(f32, @bitCast(std.mem.readInt(u32, frame[at..][0..4], .little)))));
}

test "notes_plan stamps a take's notes ahead from one base; a plan with a bad event plays nothing" {
    var state: ParamState = .{ .snapshots = undefined, .latest = undefined, .reading = undefined, .mutex = .{} };
    state.init();
    var learn = midi_learn_mod.MidiLearn{};
    var atoms = ctl_socket.makeDummyMetering();
    var wave = [_]f32{0.0} ** 512;
    var fft = [_]f32{0.0} ** 512;
    var seq = std.atomic.Value(u64).init(0);
    var notes = [_]u8{0} ** 16;
    var period = std.atomic.Value(u32).init(2667);
    var cc_num = std.atomic.Value(u8).init(0);
    var cc_val = std.atomic.Value(u8).init(0);
    var cc_channel = std.atomic.Value(u8).init(0);
    var cc_seq = std.atomic.Value(u32).init(0);
    var app = WsApp.init(&state, &learn, atoms.source(), record_chord, &wave, &fft, &seq, &notes, &period, &cc_num, &cc_val, &cc_channel, &cc_seq);
    var buf: [RESP_BUF_SIZE]u8 = undefined;
    // Without the engine's clock there is nothing to plan against.
    var len = app.processCommand("{\"cmd\":\"notes_plan\",\"events\":[{\"ms\":0,\"notes\":[60]}]}", &buf);
    try std.testing.expect(std.mem.indexOf(u8, buf[0..len], "\"ok\":false") != null);
    app.set_inject_midi_at_ns(record_chord_at);
    // In a plugin the host plays the notes: refused, and nothing reaches the queue.
    var host: u32 = 0;
    const Host = struct {
        fn midi(_: *anyopaque, _: *const [3]u8) void {}
        fn gesture(_: *anyopaque, _: u8, _: u16, _: bool) void {}
        fn changed(_: *anyopaque) void {}
    };
    app.plugin = .{ .ctx = &host, .midi = Host.midi, .gesture = Host.gesture, .changed = Host.changed, .state_changed = Host.changed };
    chord_count = 0;
    len = app.processCommand("{\"cmd\":\"notes_plan\",\"events\":[{\"ms\":0,\"notes\":[60]}]}", &buf);
    try std.testing.expect(std.mem.indexOf(u8, buf[0..len], "not in the plugin") != null);
    try std.testing.expectEqual(@as(usize, 0), chord_count);
    app.plugin = null;
    chord_count = 0;
    len = app.processCommand("{\"cmd\":\"notes_plan\",\"events\":[" ++
        "{\"ms\":0,\"on\":true,\"notes\":[48,60],\"val\":90}," ++
        "{\"ms\":250.5,\"on\":false,\"notes\":[48,60]}," ++
        "{\"ms\":500,\"on\":true,\"notes\":[67]}]}", &buf);
    try std.testing.expect(std.mem.indexOf(u8, buf[0..len], "\"ok\":true") != null);
    try std.testing.expectEqual(@as(usize, 5), chord_count);
    try std.testing.expectEqual([3]u8{ 0x90, 48, 90 }, chord_seen[0]);
    try std.testing.expectEqual([3]u8{ 0x80, 60, 0 }, chord_seen[3]);
    try std.testing.expectEqual([3]u8{ 0x90, 67, 100 }, chord_seen[4]);
    // One base: the times apart are the plan's to the nanosecond.
    try std.testing.expectEqual(chord_stamps[0], chord_stamps[1]);
    try std.testing.expectEqual(@as(i64, 250_500_000), chord_stamps[2] - chord_stamps[0]);
    try std.testing.expectEqual(chord_stamps[2], chord_stamps[3]);
    try std.testing.expectEqual(@as(i64, 500_000_000), chord_stamps[4] - chord_stamps[0]);
    // At the engine's rate an event lies a whole number of samples from the
    // base: 250.51 ms at 48 kHz is 12024.48 samples, it goes at 12024, the
    // same sample from the first note in every take.
    app.sample_rate = 48_000;
    chord_count = 0;
    len = app.processCommand("{\"cmd\":\"notes_plan\",\"events\":[{\"ms\":0,\"notes\":[60]},{\"ms\":250.51,\"notes\":[62]},{\"ms\":1000.003,\"notes\":[64]}]}", &buf);
    try std.testing.expect(std.mem.indexOf(u8, buf[0..len], "\"ok\":true") != null);
    try std.testing.expectEqual(@as(i64, 250_500_000), chord_stamps[1] - chord_stamps[0]);
    try std.testing.expectEqual(@as(i64, 1_000_000_000), chord_stamps[2] - chord_stamps[0]);
    // As many events as a plan may have, each a note, all of them arrive; a full queue is tried again.
    const planned = struct {
        var count: usize = 0;
        var refuse: usize = 0;
        var numbers: [2]u32 = undefined;
        fn take(_: *const [3]u8, _: i64, plan: u32, plan_at: u32) bool {
            if (refuse > 0) {
                refuse -= 1;
                return false;
            }
            if (plan_at == 0) numbers = .{ numbers[1], plan };
            count += 1;
            return true;
        }
    };
    app.set_inject_midi_plan(planned.take);
    var many: [16384]u8 = undefined;
    for ([_]usize{ 128, 129 }) |events| {
        var w = std.Io.Writer.fixed(&many);
        try w.writeAll("{\"cmd\":\"notes_plan\",\"events\":[");
        for (0..events) |i| try w.print("{s}{{\"ms\":{d}.125,\"on\":{},\"notes\":[{d}],\"val\":100}}", .{ if (i == 0) "" else ",", i * 250, i % 2 == 0, 36 + i / 2 % 60 });
        try w.writeAll("]}");
        for (0..2) |_| {
            planned.count = 0;
            planned.refuse = 3;
            len = app.processCommand(w.buffered(), &buf);
            try std.testing.expectEqual(events == 128, std.mem.indexOf(u8, buf[0..len], "\"ok\":true") != null);
            try std.testing.expectEqual(if (events == 128) @as(usize, 128) else 0, planned.count);
        }
    }
    try std.testing.expectEqual(planned.numbers[0] + 1, planned.numbers[1]);
    // The audio thread does not run: the answer says so.
    planned.refuse = std.math.maxInt(usize);
    len = app.processCommand("{\"cmd\":\"notes_plan\",\"events\":[{\"ms\":0,\"notes\":[60]}]}", &buf);
    try std.testing.expect(std.mem.indexOf(u8, buf[0..len], "\"ok\":false") != null);
    app.inject_midi_plan = null;
    app.sample_rate = 0;
    chord_count = 5;
    // A bad event anywhere: nothing of the plan is played.
    for ([_][]const u8{
        "{\"cmd\":\"notes_plan\",\"events\":[{\"ms\":0,\"notes\":[60]},{\"ms\":10,\"notes\":[200]}]}",
        "{\"cmd\":\"notes_plan\",\"events\":[{\"ms\":0,\"notes\":[60]},{\"ms\":-1,\"notes\":[61]}]}",
        "{\"cmd\":\"notes_plan\",\"events\":[{\"ms\":0,\"notes\":[]}]}",
        "{\"cmd\":\"notes_plan\",\"events\":[]}",
    }) |bad| {
        len = app.processCommand(bad, &buf);
        try std.testing.expect(std.mem.indexOf(u8, buf[0..len], "\"ok\":false") != null);
    }
    try std.testing.expectEqual(@as(usize, 5), chord_count);
}
