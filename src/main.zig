const std = @import("std");

pub const engine = struct {
    pub const tables = @import("engine/tables.zig");
    pub const audio_in = @import("engine/audio_in.zig");
    pub const handoff = @import("engine/handoff.zig");
    pub const sample_paths = @import("engine/sample_paths.zig");
    pub const state_tail = @import("engine/state_tail.zig");
    pub const tables_approx = @import("engine/tables_approx.zig");
    pub const param = @import("engine/param.zig");
    pub const param_smooth = @import("engine/param_smooth.zig");
    pub const undo = @import("engine/undo.zig");
    pub const quality_governor = @import("engine/quality_governor.zig");
    pub const microtuning = @import("engine/microtuning.zig");
    pub const master_eq = @import("engine/master_eq.zig");
    pub const bench = @import("engine/bench.zig");
    pub const engine_core = @import("engine/engine.zig");
    pub const optimal_transport = @import("engine/optimal_transport.zig");
    pub const voice_freeze = @import("engine/voice_freeze.zig");
    pub const wavetable_builder = @import("engine/wavetable_builder.zig");
    pub const driven_offset = @import("engine/driven_offset.zig");
    pub const filter_two = @import("engine/filter_two.zig");
    pub const genome = @import("engine/genome.zig");
    pub const mod_recorder = @import("engine/mod_recorder.zig");
    pub const osc_scope = @import("engine/osc_scope.zig");
    pub const grain_scope = @import("engine/grain_scope.zig");
    pub const live_recorder = @import("engine/live_recorder.zig");
    pub const preset_migration = @import("engine/preset_migration.zig");
    pub const scenes = @import("engine/scenes.zig");
    pub const morph_space = @import("engine/morph_space.zig");
    pub const randomize = @import("engine/randomize.zig");
    pub const voice_mod = @import("engine/voice_mod.zig");
    pub const mono = @import("engine/mono.zig");
    pub const mpe = @import("engine/mpe.zig");
};

pub const dsp = struct {
    pub const voice = @import("dsp/voice.zig");
    pub const drift = @import("dsp/drift.zig");
    pub const comb_filter = @import("dsp/comb_filter.zig");
    pub const oscillator = @import("dsp/oscillator.zig");
    pub const osc_sine_noise = @import("dsp/osc_sine_noise.zig");
    pub const noise_track = @import("dsp/noise_track.zig");
    pub const filter = @import("dsp/filter.zig");
    pub const formant_filter = @import("dsp/formant_filter.zig");
    pub const phaser_filter = @import("dsp/phaser_filter.zig");
    pub const diode_filter = @import("dsp/diode_filter.zig");
    pub const ladder = @import("dsp/ladder.zig");
    pub const waveshaper = @import("dsp/waveshaper.zig");
    pub const envelope = @import("dsp/envelope.zig");
    pub const mod_envelope = @import("dsp/mod_envelope.zig");
    pub const filter_track = @import("dsp/filter_track.zig");
    pub const voice_manager = @import("dsp/voice_manager.zig");
    pub const mod_matrix = @import("dsp/mod_matrix.zig");
    pub const lfo = @import("dsp/lfo.zig");
    pub const mseg = @import("dsp/mseg.zig");
    pub const chaos = @import("dsp/chaos.zig");
    pub const engines = struct {
        pub const formant_engine = @import("dsp/engines/formant_engine.zig");
        pub const fm_engine = @import("dsp/engines/fm_engine.zig");
        pub const neural = @import("dsp/engines/neural.zig");
        pub const spectral = @import("dsp/engines/spectral.zig");
        pub const spectral_mask = @import("dsp/engines/spectral_mask.zig");
        pub const physical = @import("dsp/engines/physical.zig");
        pub const sampler = @import("dsp/engines/sampler.zig");
        pub const wavetable = @import("dsp/engines/wavetable.zig");
        pub const granular = @import("dsp/engines/granular.zig");
        pub const phase_distortion = @import("dsp/engines/phase_distortion.zig");
        pub const engine_interface = @import("dsp/engines/engine_interface.zig");
    };
    pub const effects = struct {
        pub const eq = @import("dsp/effects/eq.zig");
        pub const eq_classic = @import("dsp/effects/eq_classic.zig");
        pub const formant = @import("dsp/effects/formant.zig");
        pub const reverb_fdn = @import("dsp/effects/reverb_fdn.zig");
        pub const delay = @import("dsp/effects/delay.zig");
        pub const reverb_conv = @import("dsp/effects/reverb_conv.zig");
        pub const chorus = @import("dsp/effects/chorus.zig");
        pub const distortion = @import("dsp/effects/distortion.zig");
        pub const output_stage = @import("dsp/effects/output_stage.zig");
        pub const stereo = @import("dsp/effects/stereo.zig");
        pub const phaser = @import("dsp/effects/phaser.zig");
        pub const vocoder_classic = @import("dsp/effects/vocoder_classic.zig");
        pub const vocoder_clear = @import("dsp/effects/vocoder_clear.zig");
        pub const fx_chain = @import("dsp/effects/fx_chain.zig");
    };
    pub const utilities = struct {
        pub const halfband_eq = @import("dsp/utilities/halfband_eq.zig");
        pub const dc_blocker = @import("dsp/utilities/dc_blocker.zig");
        pub const k_weighting = @import("dsp/utilities/k_weighting.zig");
        pub const glide = @import("dsp/utilities/glide.zig");
        pub const dc_block = @import("dsp/utilities/dc_block.zig");
        pub const halfband = @import("dsp/utilities/halfband.zig");
        pub const dispersion = @import("dsp/utilities/dispersion.zig");
        pub const spectrum = @import("dsp/utilities/spectrum.zig");
        pub const oversampling = @import("dsp/utilities/oversampling.zig");
        pub const fast_math = @import("dsp/utilities/fast_math.zig");
        pub const band_edge = @import("dsp/utilities/band_edge.zig");
        pub const fractional_delay = @import("dsp/utilities/fractional_delay.zig");
    };
    pub const sub_harmonics = @import("dsp/sub_harmonics.zig");
    pub const env_follower = @import("dsp/env_follower.zig");
    pub const pitch_follower = @import("dsp/pitch_follower.zig");
    pub const arpeggiator = @import("dsp/arpeggiator.zig");
    pub const sequencer = @import("dsp/sequencer.zig");
    pub const chord_memory = @import("dsp/chord_memory.zig");
    pub const blep = @import("dsp/blep.zig");
    pub const warp = @import("dsp/warp.zig");
    pub const warp_edges = @import("dsp/warp_edges.zig");
    pub const mip_tables = @import("dsp/mip_tables.zig");
    pub const unison_edges = @import("dsp/unison_edges.zig");
    pub const unison = @import("dsp/unison.zig");
};

pub const platform = struct {
    pub const ring_buffer = @import("platform/ring_buffer.zig");
    pub const midi_inbox = @import("platform/midi_inbox.zig");
    pub const cpu_features = @import("platform/cpu_features.zig");
    pub const barrier = @import("platform/barrier.zig");
    pub const thread_pool = @import("platform/thread_pool.zig");
    pub const clap_thread_pool = @import("platform/clap_thread_pool.zig");
    pub const hw_detect = @import("platform/hw_detect.zig");
    pub const logging = @import("platform/logging.zig");
    pub const error_queue = @import("platform/error_queue.zig");
    pub const zero_pages = @import("platform/zero_pages.zig");
};

pub const io = struct {
    pub const jack = @import("io/jack.zig");
    pub const pipewire = @import("io/pipewire.zig");
    pub const alsa = @import("io/alsa.zig");
    pub const alsa_capture = @import("io/alsa_capture.zig");
    pub const rt_stats = @import("io/rt_stats.zig");
    pub const midi_timing = @import("io/midi_timing.zig");
    pub const rt = @import("io/rt.zig");
    pub const onnx_runtime = @import("io/onnx_runtime.zig");
    pub const cuda = @import("io/cuda.zig");
    pub const tensorrt = @import("io/tensorrt.zig");
    pub const audio_backend = @import("io/audio_backend.zig");
    pub const audio_period = @import("io/audio_period.zig");
    pub const osc = @import("io/osc.zig");
    pub const midi_learn = @import("io/midi_learn.zig");
    pub const meter_feed = @import("io/meter_feed.zig");
    pub const stereo_meter = @import("io/stereo_meter.zig");
    pub const window_io = @import("io/window_io.zig");
    pub const plugin_window = @import("io/plugin_window.zig");
    pub const spawn_clean = @import("io/spawn_clean.zig");
    pub const x11_embed = if (build_options.enable_webkit) @import("io/x11_embed.zig") else struct {};
    pub const midi = @import("io/midi.zig");
    pub const ableton_link = @import("io/ableton_link.zig");
    pub const triple_buffer = @import("io/triple_buffer.zig");
    pub const ws_shapes = @import("io/ws_shapes.zig");
    pub const ctl_socket = @import("io/ctl_socket.zig");
    pub const ws_server = if (build_options.enable_websocket) @import("io/ws_server.zig") else struct {};
    pub const ws_samples = if (build_options.enable_websocket) @import("io/ws_samples.zig") else struct {};
    pub const ws_auth = @import("io/ws_auth.zig");
    pub const instance = @import("io/instance.zig");
    pub const gtk_window = if (build_options.enable_webkit) @import("io/gtk_window.zig") else struct {};
    pub const page_uri = @import("io/page_uri.zig");
    pub const webkit_bridge = if (build_options.enable_webkit) @import("io/webkit_bridge.zig") else struct {};
    pub const ui_control_client = if (build_options.enable_websocket) @import("io/ui_control_client.zig") else struct {
        pub const DEFAULT_PORT: u16 = 9099;
    };
    pub const ui_control_server = if (build_options.enable_websocket and build_options.enable_webkit) @import("io/ui_control_server.zig") else struct {};
    pub const midi_forward = @import("io/midi_forward.zig");
    pub const raw_midi_in = @import("io/raw_midi_in.zig");
    pub const midi_clock = @import("io/midi_clock.zig");
    pub const ws_clock = @import("io/ws_clock.zig");
    pub const io_uring = @import("io/io_uring.zig");
    pub const flatbuf = @import("io/flatbuf.zig");
    pub const cas = @import("io/cas.zig");
    pub const build_info = @import("io/build_info.zig");
    pub const clap_plugin = @import("io/clap_plugin.zig");
    pub const clap_ports = @import("io/clap_ports.zig");
    pub const clap_params = @import("io/clap_params.zig");
    pub const clap_process = @import("io/clap_process.zig");
    pub const clap_state = @import("io/clap_state.zig");
    pub const host_load = @import("io/host_load.zig");
    pub const clap_latency = @import("io/clap_latency.zig");
    pub const clap_multi_out = @import("io/clap_multi_out.zig");
    pub const clap_note_mod = @import("io/clap_note_mod.zig");
    pub const clap_note_end = @import("io/clap_note_end.zig");
    pub const clap_gui = @import("io/clap_gui.zig");
    pub const preset_io = @import("io/preset_io.zig");
    pub const preset_library = @import("io/preset_library.zig");
    pub const midi_map_file = @import("io/midi_map_file.zig");
};

// The CLAP shared library is built from this root module. Re-export the
// entry symbol here so it is guaranteed to end up in the final plugin binary.
pub export const clap_entry = io.clap_plugin.clap_entry;

const build_options = @import("build_options");
const Engine = @import("engine/engine.zig").Engine;
const jack_mod = @import("io/jack.zig");

// ── Global Engine reference for RT callbacks ─────────────────────────
// JACK/PipeWire callbacks are plain function pointers without context.
// Set BEFORE backend.start(), cleared AFTER backend.stop().
var global_engine: ?*Engine = null;

/// The first input of the interface, for the vocoders (#451): handed to the
/// engine for the period that follows (alsa.modulator_sink).
fn modulatorSink(input: ?[]const f32) void {
    const eng = global_engine orelse return;
    eng.set_live_source(if (input) |in| in.ptr else null, null);
}

// ── Global backend reference for signal handler ──────────────────────
// PipeWire blocks in pw_main_loop_run — signal handler must call quit().
var global_backend: ?*io.audio_backend.AudioBackend = null;

// ── Signal handler for clean shutdown ────────────────────────────────
var running = std.atomic.Value(bool).init(true);

// WP-193: Globale WebkitBridge-Instanz (braucht stabilen Pointer als Notifier-ctx).
// Nur aktiv wenn WORLDSYNTH_TRANSPORT=webkit + enable_webkit.
var webkit_bridge_instance: if (build_options.enable_webkit) ?io.webkit_bridge.WebkitBridge else void =
    if (build_options.enable_webkit) null else {};

fn switchToWebkitTransportIfRequested(eng: *EngineModule.Engine) void {
    if (comptime !build_options.enable_webkit) return;
    const env = std.process.getEnvVarOwned(std.heap.page_allocator, "WORLDSYNTH_TRANSPORT") catch return;
    defer std.heap.page_allocator.free(env);
    const transport = std.mem.trim(u8, env, " \t\r\n");
    if (!std.mem.eql(u8, transport, "webkit")) return;

    const view = io.gtk_window.getWebView() orelse {
        std.debug.print("WP-193: WORLDSYNTH_TRANSPORT=webkit but no WebView — WS-Notifier bleibt aktiv\n", .{});
        return;
    };

    // Worker stoppen (WS-Notifier), WebkitBridge installieren, mit WebKit-Notifier restart.
    eng.stop_scene_workers();
    webkit_bridge_instance = io.webkit_bridge.WebkitBridge{
        .view = view,
        .scene_manager = &eng.scene_manager, // Finding-3 fix: Notifier liest typed state
    };
    const wk_notifier = io.webkit_bridge.make_webkit_notifier(&webkit_bridge_instance.?);
    eng.start_scene_workers(wk_notifier) catch |err| {
        std.debug.print("WP-193: Worker-Restart (webkit) failed: {} (Morph-Scenes deaktiviert)\n", .{err});
        return;
    };
    std.debug.print("WP-193: Transport=WEBKIT aktiviert (opt-in via WORLDSYNTH_TRANSPORT=webkit)\n", .{});
}

fn sighandler(_: c_int) callconv(.c) void {
    running.store(false, .release);
    // Unblock PipeWire's pw_main_loop_run (signal-safe)
    if (global_backend) |b| b.quit();
}

// ══════════════════════════════════════════════════════════════════════
// ZERO-OVERHEAD MONITORING — SPSC Ring Buffer Architecture
// ══════════════════════════════════════════════════════════════════════
// Audio callback writes ONLY to ring buffer + 3 atomics (~150ns total).
// ALL analysis (peak, RMS, clips, stutters, noise floor) runs in the
// monitor thread, reading from the ring buffer. Zero impact on audio.
// ══════════════════════════════════════════════════════════════════════

// ── SPSC ring buffer: audio thread → monitor thread ──
// Power-of-2 size for fast modular arithmetic (& mask).
const MON_RING_BITS: u5 = 16;
const MON_RING_SIZE: u32 = 1 << MON_RING_BITS; // 65536 = 1.36s at 48kHz
const MON_RING_MASK: u32 = MON_RING_SIZE - 1;
var mon_ring_l: [MON_RING_SIZE]f32 = [_]f32{0.0} ** MON_RING_SIZE;
var mon_ring_r: [MON_RING_SIZE]f32 = [_]f32{0.0} ** MON_RING_SIZE;
var mon_ring_head = std.atomic.Value(u32).init(0); // write position (audio thread ONLY)

// ── Atomics written by audio callback (minimal — 3 stores + timing) ──
var mon_voices = std.atomic.Value(u32).init(0);
var mon_n_frames = std.atomic.Value(u32).init(0);
var mon_cb_last_ns = std.atomic.Value(u64).init(0); // last callback process time (ns)
var mon_cb_count = std.atomic.Value(u64).init(0); // callback count
var mon_cb_sum_ns = std.atomic.Value(u64).init(0); // cumulative ns (for avg)
var mon_cb_max_ns = std.atomic.Value(u64).init(0); // worst-case ns
/// The callback's own time alone (MIDI, rendering, monitor copy), beside the
/// whole period in mon_cb_last_ns.
var mon_render_ns = std.atomic.Value(u64).init(0);
var mon_xrun_count = std.atomic.Value(u32).init(0); // callbacks exceeding budget

// ── Atomics written by monitor thread (all analysis results) ──
var mon_peak_l = std.atomic.Value(u32).init(0); // interval peak * 10000
var mon_peak_r = std.atomic.Value(u32).init(0);
var mon_true_peak = std.atomic.Value(u32).init(0); // session max peak * 10000
var mon_clip_count = std.atomic.Value(u32).init(0); // cumulative clipped samples
// The stereo image of the last intervals (io/stereo_meter.zig), * 10000.
var mon_stereo_corr = std.atomic.Value(i32).init(io.stereo_meter.SILENT);
var mon_stereo_width = std.atomic.Value(i32).init(io.stereo_meter.SILENT);
var mon_dropout_count = std.atomic.Value(u32).init(0); // audio→silence transitions
var mon_silent_blocks = std.atomic.Value(u32).init(0); // silence while voices active
var mon_discontinuities = std.atomic.Value(u32).init(0); // large sample jumps
var mon_stutter_count = std.atomic.Value(u32).init(0); // silence gaps >1ms during playback
var mon_stutter_max_samples = std.atomic.Value(u32).init(0); // longest stutter in samples
var mon_noise_floor = std.atomic.Value(u32).init(0); // max |sample|*1e6 when voices=0
var mon_rms_val = std.atomic.Value(u32).init(0); // RMS * 10000
var mon_level_l = std.atomic.Value(u32).init(0); // RMS of the last interval * 10000
var mon_level_r = std.atomic.Value(u32).init(0);
var mon_dc_offset = std.atomic.Value(i32).init(0); // DC offset * 1e6

// ── WebSocket metering buffers (seqlock-protected, written by monitor thread) ──
var ws_waveform_buf: [512]f32 = [_]f32{0.0} ** 512;
var ws_fft_buf: [512]f32 = [_]f32{0.0} ** 512;
var ws_metering_seq = std.atomic.Value(u64).init(0); // odd=writing, even=consistent

// ── Active notes bitmask (monitor thread → WS broadcast, seqlock-protected) ──
// 128-bit bitmask of currently sounding MIDI notes, updated every 50ms in monitorThread.
var ws_active_notes: [16]u8 = [_]u8{0} ** 16;

// ── Live capture (--capture mode, streaming WAV writer in monitor thread) ──
var capture_enabled: bool = false; // set in main(), read in monitorThread
/// Length limit of the live capture in minutes (--capture-minutes), 0 = none.
var capture_limit_minutes: u32 = CAPTURE_DEFAULT_MINUTES;
/// The file lies in /tmp, which is memory on most systems: stereo float at
/// 48 kHz takes 1.4 GB per hour. Without a limit an engine left running with
/// --capture used up the memory of its host.
const CAPTURE_DEFAULT_MINUTES: u32 = 10;

/// Frames the live capture may hold.
fn liveCaptureFrameLimit(minutes: u32, sample_rate: u32) u64 {
    if (minutes == 0) return std.math.maxInt(u64);
    return @as(u64, minutes) * 60 * sample_rate;
}

// ── MIDI-to-audio latency measurement ──
var mon_midi_arrival_ns = std.atomic.Value(i64).init(0); // timestamp of last Note On (MIDI thread)
var mon_midi_latency_ns = std.atomic.Value(u64).init(0); // MIDI→dispatch latency (ns)
var mon_midi_latency_max_ns = std.atomic.Value(u64).init(0); // worst-case MIDI→dispatch (ns)
var mon_midi_latency_count = std.atomic.Value(u32).init(0); // count of measurements

// ── Waveform capture (1s of audio for analysis) ──
// Armed by test thread, captured in audio callback (RT-safe: just array writes).
// Written to WAV file from test thread after capture completes.
const WAVE_CAP_SIZE: usize = 24000; // 0.5 s at 48 kHz, enough for spectral analysis

/// The rate of a captured wave: the engine's (it was written as 48 kHz
/// whatever the engine ran at, #537).
fn waveCapRate() usize {
    return if (global_engine) |e| @intFromFloat(@max(1.0, e.sample_rate)) else 48000;
}
var wave_cap_l: [WAVE_CAP_SIZE]f32 = [_]f32{0.0} ** WAVE_CAP_SIZE;
var wave_cap_r: [WAVE_CAP_SIZE]f32 = [_]f32{0.0} ** WAVE_CAP_SIZE;
var wave_cap_pos: usize = 0;
var wave_cap_armed = std.atomic.Value(bool).init(false);
var wave_cap_done = std.atomic.Value(bool).init(false);
var wave_cap_n_frames: u32 = 0;

/// The files of this engine (io/instance.zig: `--instance NAME` puts the
/// name in each, so that engines side by side keep their own). Set by
/// setInstancePaths before any thread starts.
const InstancePath = struct {
    buf: [128]u8 = undefined,
    len: usize = 0,

    fn of(self: *InstancePath, base: []const u8, suffix: []const u8) void {
        // One byte kept for the terminating zero (getZ).
        self.len = (io.instance.current.path(self.buf[0 .. self.buf.len - 1], base, suffix) catch unreachable).len;
        self.buf[self.len] = 0;
    }

    fn get(self: *const InstancePath) []const u8 {
        return self.buf[0..self.len];
    }

    fn getZ(self: *const InstancePath) [:0]const u8 {
        return self.buf[0..self.len :0];
    }
};
var lock_path: InstancePath = .{};
var socket_path: InstancePath = .{};
var wave_cap_path: InstancePath = .{};
var live_wav_path: InstancePath = .{};
var wave_cap_64v_path: InstancePath = .{};
var single_wav_path: InstancePath = .{};

fn setInstancePaths() void {
    lock_path.of("/tmp/worldsynth", ".lock");
    socket_path.of("/tmp/synth", ".sock");
    wave_cap_path.of("/tmp/worldsynth-capture", ".wav");
    live_wav_path.of("/tmp/worldsynth-live", ".wav");
    wave_cap_64v_path.of("/tmp/worldsynth-capture-64v", ".wav");
    single_wav_path.of("/tmp/worldsynth-single", ".wav");
}

test "main: the files of an instance carry its name, those of the engine without one stay where they were (#536)" {
    const saved = io.instance.current;
    defer {
        io.instance.current = saved;
        setInstancePaths();
    }
    io.instance.current = .default;
    setInstancePaths();
    try std.testing.expectEqualStrings("/tmp/worldsynth.lock", lock_path.get());
    try std.testing.expectEqualStrings("/tmp/synth.sock", socket_path.get());
    try std.testing.expectEqualStrings("/tmp/worldsynth-live.wav", live_wav_path.get());
    io.instance.current = try io.instance.Instance.of("ears");
    setInstancePaths();
    try std.testing.expectEqualStrings("/tmp/worldsynth-ears.lock", lock_path.get());
    try std.testing.expectEqualStrings("/tmp/synth-ears.sock", socket_path.get());
    try std.testing.expectEqualStrings("/tmp/worldsynth-capture-ears.wav", wave_cap_path.get());
    try std.testing.expectEqualStrings("/tmp/worldsynth-live-ears.wav", live_wav_path.get());
    try std.testing.expectEqualStrings("/tmp/worldsynth-capture-64v-ears.wav", wave_cap_64v_path.get());
    try std.testing.expectEqualStrings("/tmp/worldsynth-single-ears.wav", single_wav_path.get());
    try std.testing.expectEqualStrings("/tmp/worldsynth-single-ears.wav", std.mem.span(single_wav_path.getZ().ptr));
}

// ── Sine test mode: bypass engine, pure 440Hz sine → ALSA output ──
// Tests the ALSA conversion + output path in isolation.
var test_sine_mode = std.atomic.Value(bool).init(false);
var sine_phase: f32 = 0.0; // audio-thread only

// ── Software MIDI injection (test thread → audio callback, RT-safe) ──
// MIDI for the audio thread from any thread (the MIDI reader, the WebSocket
// and control servers): dispatched to the engine INSIDE the audio callback,
// so that nothing else touches the engine's state. Several writers at once
// (#533): the ring before was for one, and lost a note-off when two wrote.
const SOFT_MIDI_SIZE = 256;
var soft_midi: platform.midi_inbox.BoundedQueue(io.midi_timing.Timed, SOFT_MIDI_SIZE) = .{};
/// Messages that came after the start of the block being rendered: they
/// belong to the next (#537). The audio thread's own.
var held_midi: io.midi_timing.Held = .{};

/// Inject a MIDI event from any thread. RT-safe on the read side. Stamped
/// now: it sounds one period after it came, at the same place (#537).
fn injectMidi(bytes: *const [3]u8) void {
    push_midi(.{ .bytes = bytes.*, .t_ns = io.midi_timing.nowNs() });
}

/// Into the queue, or counted as lost.
fn push_midi(message: io.midi_timing.Timed) void {
    if (!soft_midi.push(message)) _ = io.raw_midi_in.losses.fetchAdd(1, .release);
}

/// What the reader of a device hands on: it waits for room, stamped with
/// the time the message came. The reader's own.
var reader_patience: io.raw_midi_in.Patience = .{};

/// A message stamped with the time it counts as come at: the notes of a
/// chord from the WebSocket, one stamp for all, begin on one sample (#513).
fn injectMidiStamped(bytes: *const [3]u8, t_ns: i64) void {
    push_midi(.{ .bytes = bytes.*, .t_ns = t_ns });
}

/// A message of a plan (notes_plan): the first of the plan by its time,
/// the others at their distance in samples from it. False: no room.
fn injectMidiPlanned(bytes: *const [3]u8, t_ns: i64, plan: u32, plan_at: u32) bool {
    return soft_midi.push(.{ .bytes = bytes.*, .t_ns = t_ns, .plan = plan, .plan_at = plan_at });
}

/// A message at a sample of the next block (JACK's time in its cycle).
fn injectMidiAt(bytes: *const [3]u8, sample: u32) void {
    push_midi(.{ .bytes = bytes.*, .at = sample });
}

/// What the audio callback hands the engine between the messages of a block.
const BlockRender = struct {
    eng: *EngineModule.Engine,
    out_l: [*]f32,
    out_r: [*]f32,

    pub fn process(self: *BlockRender, from: u32, len: u32) void {
        self.eng.process(self.out_l[from..][0..len], self.out_r[from..][0..len], len);
    }

    pub fn handle(self: *BlockRender, bytes: [3]u8) void {
        self.eng.handle_midi_event(&bytes);
    }
};

// ── Audio callback: Engine.process wrapper ───────────────────────────
// Engine.process handles at most BLOCK_SIZE (128) samples at a time.
// JACK/PipeWire may request larger buffers — process in chunks.
const EngineModule = @import("engine/engine.zig");

/// Fast tanh approximation for soft clipping — Padé[1,1] approximant.
/// Maps any input smoothly to [-1, +1]. No branches in normal range.
/// Max error vs std.math.tanh: < 0.004 for |x| < 2.0.
inline fn softClip(x: f32) f32 {
    const x2 = x * x;
    if (x2 > 9.0) return if (x > 0) @as(f32, 1.0) else @as(f32, -1.0);
    return x * (27.0 + x2) / (27.0 + 9.0 * x2);
}

/// Sends the MIDI clock, from the server's start to the end of the process.
var clock_sender: ?io.midi_clock.Sender = null;

fn audioCallback(out_l: [*]f32, out_r: [*]f32, n_frames: u32) void {
    // The callback's own time: MIDI, capture, rendering and the
    // monitor's copy, as `mon_render_ns`. The load of the period is booked by
    // the device's loop, from its wake to its last write (record_period
    // through rt_stats.period_sink): the format conversion and the write to
    // the card are outside this function.
    const t_entry = std.time.Instant.now() catch null;
    const stats_detail = io.rt_stats.detail.load(.monotonic);
    const cpu0: u64 = if (stats_detail) io.rt_stats.threadCpuNs() else 0;

    // A capture requested before now starts with this block.
    if (comptime build_options.enable_alsa) io.alsa.AlsaClient.capture_writer.startBlock();

    // ── Sine test mode: pure 440Hz sine, bypass engine entirely ──
    if (test_sine_mode.load(.monotonic)) {
        const sr: f32 = if (global_engine) |e| e.sample_rate else 48000.0;
        const inc: f32 = 440.0 / sr;
        for (0..n_frames) |i| {
            const val: f32 = @sin(sine_phase * 2.0 * std.math.pi) * 0.5;
            out_l[i] = val;
            out_r[i] = val;
            sine_phase += inc;
            if (sine_phase >= 1.0) sine_phase -= 1.0;
        }
        // Ring buffer write even in sine mode (monitor needs data)
        const w0 = mon_ring_head.load(.monotonic);
        for (0..n_frames) |i| {
            mon_ring_l[(w0 +% @as(u32, @intCast(i))) & MON_RING_MASK] = out_l[i];
            mon_ring_r[(w0 +% @as(u32, @intCast(i))) & MON_RING_MASK] = out_r[i];
        }
        mon_ring_head.store(w0 +% @as(u32, @intCast(n_frames)), .release);
        mon_n_frames.store(n_frames, .release);
        return;
    }

    if (global_engine) |eng| {
        // 1. The MIDI of this block, each message at its sample (#537):
        // those of the period before, one period after they came. They all
        // went to the start of the block.
        var placed: [SOFT_MIDI_SIZE]io.midi_timing.Placed = undefined;
        const anchor = io.midi_timing.takeAnchor();
        const placed_count = io.midi_timing.collect(@TypeOf(soft_midi), &soft_midi, &held_midi, anchor, n_frames, eng.sample_rate, &placed);
        if (comptime build_options.enable_alsa) io.alsa.AlsaClient.capture_writer.notesPlaced(placed[0..placed_count]);
        var had_note_on = false;
        for (placed[0..placed_count]) |m| {
            if (m.bytes[0] & 0xF0 == 0x90 and m.bytes[2] > 0) had_note_on = true;
        }
        // MIDI→audio latency: time from MIDI arrival to audio dispatch
        if (had_note_on) {
            const arrival = mon_midi_arrival_ns.load(.acquire);
            if (arrival > 0) {
                const now: i64 = @truncate(std.time.nanoTimestamp());
                const delta = now - arrival;
                if (delta > 0 and delta < 100_000_000) { // sanity: < 100ms
                    const latency: u64 = @intCast(delta);
                    mon_midi_latency_ns.store(latency, .release);
                    const old_max = mon_midi_latency_max_ns.load(.monotonic);
                    if (latency > old_max) mon_midi_latency_max_ns.store(latency, .monotonic);
                    _ = mon_midi_latency_count.fetchAdd(1, .monotonic);
                }
                mon_midi_arrival_ns.store(0, .release); // consumed
            }
        }

        // 1b. A MIDI clock that comes in leads tempo and beat, as a plugin's
        // host does: synced LFOs, delays and the arpeggiator follow it. The
        // block stands for the period that ended at the anchor, so its first
        // sample is the clock's beat one period before: a tick and a note
        // sent together are heard together.
        io.midi_clock.lead(eng, anchor, n_frames);

        // 2. Process audio in chunks.
        var block = BlockRender{ .eng = eng, .out_l = out_l, .out_r = out_r };
        io.midi_timing.render(&block, placed[0..placed_count], n_frames, EngineModule.BLOCK_SIZE);
        _ = mon_cb_count.fetchAdd(1, .monotonic);

        // 3. Copy output to monitor ring buffer (~100ns for 256 samples)
        //    This is the ONLY output-touching code after process().
        const w = mon_ring_head.load(.monotonic);
        for (0..n_frames) |i| {
            mon_ring_l[(w +% @as(u32, @intCast(i))) & MON_RING_MASK] = out_l[i];
            mon_ring_r[(w +% @as(u32, @intCast(i))) & MON_RING_MASK] = out_r[i];
        }
        mon_ring_head.store(w +% @as(u32, @intCast(n_frames)), .release);

        // 4. Publish voice count + buffer size (2 atomic stores)
        mon_voices.store(eng.voice_manager.active_count(), .release);
        mon_n_frames.store(n_frames, .release);

        // 5. The callback's own time, start to here.
        if (t_entry) |start| {
            if (std.time.Instant.now()) |end| {
                const elapsed = end.since(start);
                mon_render_ns.store(elapsed, .release);
                if (stats_detail) io.rt_stats.recordOutlier(elapsed, io.rt_stats.threadCpuNs() -| cpu0);
            } else |_| {}
        }
    } else {
        @memset(out_l[0..n_frames], 0);
        @memset(out_r[0..n_frames], 0);
    }
}

/// What one period of the audio thread took, from its wake to its
/// last write, as the device's loop measured it (rt_stats.period_sink): its
/// time, the longest, the sum for the mean, and a late period when it took
/// longer than its frames last at the rate (`rate` the device's; it was 48 kHz
/// whatever the device ran at).
///
/// A wake that catches up writes several periods of `period` frames. Its
/// readers hold the time against one of them, so the last and the longest time
/// are those of one period: the whole time against one period showed a load
/// twice too high. The sum stays whole, its mean is over the callbacks.
fn record_period(elapsed: u64, n_frames: u64, period: u64, rate: u64) void {
    const each = if (n_frames > period) elapsed * period / n_frames else elapsed;
    mon_cb_last_ns.store(each, .release);
    io.rt_stats.recordDuration(each);
    _ = mon_cb_sum_ns.fetchAdd(elapsed, .monotonic);
    const old_max = mon_cb_max_ns.load(.monotonic);
    if (each > old_max) mon_cb_max_ns.store(each, .monotonic);
    const budget = @as(u64, n_frames) * 1_000_000_000 / @max(rate, 1);
    if (elapsed > budget) _ = mon_xrun_count.fetchAdd(1, .monotonic);
}

// ── MIDI callbacks: MidiEvent → software MIDI ring buffer ────────────
// Events are dispatched to engine INSIDE audioCallback (single-threaded access).

/// What a reader of a raw MIDI port calls, on a thread of its own: it may
/// wait for room. Its messages are stamped when they come.
fn readerMidiCallback(event: jack_mod.MidiEvent) bool {
    return reader_patience.hand_over(&soft_midi, io.midi_timing.Timed{ .bytes = arrived(event), .t_ns = io.midi_timing.nowNs() });
}

/// What JACK calls, on its audio thread: it never waits. JACK says where in
/// its cycle a message lies (#537).
fn jackMidiCallback(event: jack_mod.MidiEvent) bool {
    injectMidiAt(&arrived(event), event.time);
    return true;
}

/// The bytes of a message that came just now; a note's time is taken for the
/// latency measurement.
fn arrived(event: jack_mod.MidiEvent) [3]u8 {
    if (event.status == .note_on and event.data2 > 0) {
        mon_midi_arrival_ns.store(@truncate(std.time.nanoTimestamp()), .release);
    }
    return .{ (@as(u8, @intFromEnum(event.status)) << 4) | event.channel, event.data1, event.data2 };
}

// ── Monitor thread: reads ring buffer, performs ALL analysis ──────────
// Zero impact on audio thread. Runs every 50ms, processes all new samples
// from the SPSC ring buffer. Detects peaks, clips, stutters, noise floor,
// dropouts, discontinuities, DC offset — all outside the RT path.
fn monitorThread(sample_rate_val: u32) void {
    const sr: f64 = @floatFromInt(sample_rate_val);

    // ── Local analysis state (never touched by audio thread) ──
    var ring_read_pos: u32 = 0;
    var image: io.stereo_meter.Image = .{};
    var prev_sl: f32 = 0.0;
    var prev_sr: f32 = 0.0;
    var prev_had_audio: bool = false;

    // Cumulative counters (published to atomics for health report)
    var total_clips: u32 = 0;
    var total_dropouts: u32 = 0;
    var total_silent_active: u32 = 0;
    var total_disc: u32 = 0;
    var total_stutters: u32 = 0;
    var max_stutter_len: u32 = 0;
    var true_peak: f32 = 0.0;
    var rms_sum: f64 = 0.0;
    var rms_count: u64 = 0;
    var dc_sum: f64 = 0.0;
    var noise_floor_max: f32 = 0.0;

    // Stutter detection: consecutive near-zero samples during active playback
    var zero_run_len: u32 = 0;
    const STUTTER_THRESH: u32 = 48; // >1ms at 48kHz = stutter

    // ── Streaming WAV capture (--capture mode) ──
    var cap_file: ?std.fs.File = null;
    var cap_written: u64 = 0;
    const CAP_BUF_SAMPLES = 2048;
    var cap_buf: [CAP_BUF_SAMPLES * 8]u8 = undefined; // 2048 stereo f32 frames
    var cap_buf_pos: usize = 0;
    const cap_max_frames = liveCaptureFrameLimit(capture_limit_minutes, sample_rate_val);
    var cap_limit_reported = false;
    if (capture_enabled) {
        if (std.fs.cwd().createFile(live_wav_path.get(), .{})) |f| {
            cap_file = f;
            // Write placeholder WAV header (44 bytes, data_size updated at shutdown)
            var hdr: [44]u8 = undefined;
            @memcpy(hdr[0..4], "RIFF");
            std.mem.writeInt(u32, hdr[4..8], 36, .little);
            @memcpy(hdr[8..12], "WAVE");
            @memcpy(hdr[12..16], "fmt ");
            std.mem.writeInt(u32, hdr[16..20], 16, .little);
            std.mem.writeInt(u16, hdr[20..22], 3, .little); // IEEE float
            std.mem.writeInt(u16, hdr[22..24], 2, .little); // stereo
            std.mem.writeInt(u32, hdr[24..28], sample_rate_val, .little);
            std.mem.writeInt(u32, hdr[28..32], sample_rate_val * 2 * 4, .little);
            std.mem.writeInt(u16, hdr[32..34], 8, .little); // block align
            std.mem.writeInt(u16, hdr[34..36], 32, .little); // bits
            @memcpy(hdr[36..40], "data");
            std.mem.writeInt(u32, hdr[40..44], 0, .little);
            f.writeAll(&hdr) catch {};
            std.debug.print("  [CAPTURE] Recording to {s} — Ctrl+C to stop\n", .{live_wav_path.get()});
        } else |err| {
            std.debug.print("  [CAPTURE] Failed to create WAV: {}\n", .{err});
        }
    }

    while (running.load(.acquire)) {
        // ── Read ring buffer: process ALL new samples ──
        const head = mon_ring_head.load(.acquire);
        const voices = mon_voices.load(.acquire);
        const n_fr = mon_n_frames.load(.acquire);

        var interval_peak_l: f32 = 0.0;
        var interval_peak_r: f32 = 0.0;
        var interval_clips: u32 = 0;
        var interval_has_audio: bool = false;
        var interval_disc: u32 = 0;
        var interval_stutters: u32 = 0;
        var interval_silent_active: u32 = 0;
        var interval_samples: u32 = 0;
        var interval_sq_l: f64 = 0.0;
        var interval_sq_r: f64 = 0.0;
        var interval_image: io.stereo_meter.Accum = .{};

        while (ring_read_pos != head) {
            const pos = ring_read_pos & MON_RING_MASK;
            const sl = mon_ring_l[pos];
            const sr_s = mon_ring_r[pos];
            interval_image.add(sl, sr_s);

            const al = @abs(sl);
            const ar = @abs(sr_s);

            // Peak
            if (al > interval_peak_l) interval_peak_l = al;
            if (ar > interval_peak_r) interval_peak_r = ar;

            // Clip
            if (al >= 1.0 or ar >= 1.0) interval_clips += 1;

            // Has audio (above noise threshold)
            const sample_has_audio = (al > 0.00001 or ar > 0.00001);
            if (sample_has_audio) {
                // End of zero run — check if stutter
                if (zero_run_len >= STUTTER_THRESH and voices > 0) {
                    interval_stutters += 1;
                    if (zero_run_len > max_stutter_len) max_stutter_len = zero_run_len;
                }
                zero_run_len = 0;
                interval_has_audio = true;
            } else {
                zero_run_len += 1;
                // Silent sample while voices active
                if (voices > 0) interval_silent_active += 1;
            }

            // Discontinuity (large jump between consecutive samples)
            if (@abs(sl - prev_sl) > 0.5) interval_disc += 1;

            // RMS + DC accumulation
            rms_sum += @as(f64, sl) * @as(f64, sl) + @as(f64, sr_s) * @as(f64, sr_s);
            rms_count += 2;
            interval_sq_l += @as(f64, sl) * @as(f64, sl);
            interval_sq_r += @as(f64, sr_s) * @as(f64, sr_s);
            dc_sum += @as(f64, sl) + @as(f64, sr_s);

            // Noise floor: max |sample| when NO voices are active
            // (should be exactly 0.0 — any non-zero value = noise)
            if (voices == 0) {
                if (al > noise_floor_max) noise_floor_max = al;
                if (ar > noise_floor_max) noise_floor_max = ar;
            }

            // Wave capture (in monitor thread — no RT impact)
            if (wave_cap_armed.load(.monotonic) and !wave_cap_done.load(.monotonic)) {
                if (wave_cap_pos < WAVE_CAP_SIZE) {
                    wave_cap_l[wave_cap_pos] = sl;
                    wave_cap_r[wave_cap_pos] = sr_s;
                    wave_cap_pos += 1;
                    if (wave_cap_pos >= WAVE_CAP_SIZE) {
                        wave_cap_n_frames = n_fr;
                        wave_cap_done.store(true, .release);
                        wave_cap_armed.store(false, .release);
                    }
                }
            }

            prev_sl = sl;
            prev_sr = sr_s;
            interval_samples += 1;

            // Streaming capture to WAV file (--capture mode)
            if (cap_file) |f| {
                if (cap_written < cap_max_frames) {
                    @memcpy(cap_buf[cap_buf_pos..][0..4], std.mem.asBytes(&sl));
                    cap_buf_pos += 4;
                    @memcpy(cap_buf[cap_buf_pos..][0..4], std.mem.asBytes(&sr_s));
                    cap_buf_pos += 4;
                    cap_written += 1;
                    if (cap_buf_pos >= CAP_BUF_SAMPLES * 8) {
                        f.writeAll(cap_buf[0..cap_buf_pos]) catch {};
                        cap_buf_pos = 0;
                    }
                } else if (!cap_limit_reported) {
                    cap_limit_reported = true;
                    f.writeAll(cap_buf[0..cap_buf_pos]) catch {};
                    cap_buf_pos = 0;
                    std.debug.print("\n  [CAPTURE] Limit of {d} min reached, live capture stops (--capture-minutes N, 0 = no limit)\n", .{capture_limit_minutes});
                }
            }

            ring_read_pos +%= 1;
        }

        // ── Update cumulative counters ──
        total_clips += interval_clips;
        total_disc += interval_disc;
        total_stutters += interval_stutters;
        total_silent_active += interval_silent_active;
        if (interval_peak_l > true_peak) true_peak = interval_peak_l;
        if (interval_peak_r > true_peak) true_peak = interval_peak_r;

        // Dropout detection (had audio → silence while voices active)
        if (!interval_has_audio and voices > 0 and prev_had_audio) {
            total_dropouts += 1;
        }
        prev_had_audio = interval_has_audio;

        // ── Publish to atomics (for health report + VU display) ──
        mon_peak_l.store(@intFromFloat(interval_peak_l * 10000.0), .release);
        const interval_n: f64 = @floatFromInt(@max(interval_samples, 1));
        mon_level_l.store(@intFromFloat(@min(@sqrt(interval_sq_l / interval_n), 400000.0) * 10000.0), .release);
        mon_level_r.store(@intFromFloat(@min(@sqrt(interval_sq_r / interval_n), 400000.0) * 10000.0), .release);
        mon_peak_r.store(@intFromFloat(interval_peak_r * 10000.0), .release);
        mon_true_peak.store(@intFromFloat(true_peak * 10000.0), .release);
        mon_clip_count.store(total_clips, .release);
        image.publish(interval_image, &mon_stereo_corr, &mon_stereo_width);
        mon_dropout_count.store(total_dropouts, .release);
        mon_silent_blocks.store(total_silent_active, .release);
        mon_discontinuities.store(total_disc, .release);
        mon_stutter_count.store(total_stutters, .release);
        mon_stutter_max_samples.store(max_stutter_len, .release);
        mon_noise_floor.store(@intFromFloat(noise_floor_max * 1000000.0), .release);
        if (rms_count > 0) {
            const rms_linear: f32 = @floatCast(@sqrt(rms_sum / @as(f64, @floatFromInt(rms_count))));
            mon_rms_val.store(@intFromFloat(rms_linear * 10000.0), .release);
            const dc_off: f32 = @floatCast(dc_sum / @as(f64, @floatFromInt(rms_count)));
            mon_dc_offset.store(@intFromFloat(dc_off * 1000000.0), .release);
        }

        // ── WebSocket waveform/FFT publish (seqlock) ──
        if (comptime build_options.enable_websocket) {
            // Seqlock: odd sequence = write in progress
            ws_metering_seq.store(ws_metering_seq.load(.monotonic) +% 1, .release);

            // Waveform: copy last 512 samples from ring buffer (L channel)
            const wf_start = head -% 512;
            for (0..512) |i| {
                const pos = (wf_start +% @as(u32, @intCast(i))) & MON_RING_MASK;
                ws_waveform_buf[i] = mon_ring_l[pos];
            }

            // Spectrum of the last 1024 samples for the UI.
            var fft_in: [1024]f32 = undefined;
            const fft_start = head -% 1024;
            for (&fft_in, 0..) |*x, i| {
                x.* = mon_ring_l[(fft_start +% @as(u32, @intCast(i))) & MON_RING_MASK];
            }
            displaySpectrum(&fft_in, &ws_fft_buf);

            // Active notes bitmask (128-bit, from voice manager)
            if (global_engine) |e| {
                ws_active_notes = e.voice_manager.activeNotesBitmask();
            }

            // Seqlock: even sequence = consistent
            ws_metering_seq.store(ws_metering_seq.load(.monotonic) +% 1, .release);
        }

        // ── VU meter display ──
        const pk_l = interval_peak_l;
        const pk_r = interval_peak_r;
        const bar_len: usize = 40;
        var bar_l: [bar_len]u8 = [_]u8{'.'} ** bar_len;
        var bar_r: [bar_len]u8 = [_]u8{'.'} ** bar_len;
        const fill_l: usize = @intFromFloat(@min(@as(f32, @floatFromInt(bar_len)), pk_l * @as(f32, @floatFromInt(bar_len))));
        const fill_r: usize = @intFromFloat(@min(@as(f32, @floatFromInt(bar_len)), pk_r * @as(f32, @floatFromInt(bar_len))));
        for (0..fill_l) |i| bar_l[i] = if (i >= bar_len - 4) '!' else '#';
        for (0..fill_r) |i| bar_r[i] = if (i >= bar_len - 4) '!' else '#';

        const db_l: f32 = if (pk_l > 0.00001) 20.0 * @log10(pk_l) else -120.0;
        const db_r: f32 = if (pk_r > 0.00001) 20.0 * @log10(pk_r) else -120.0;
        const buf_lat_ms: f64 = @as(f64, @floatFromInt(n_fr)) / sr * 1000.0;
        const true_pk_db: f32 = if (true_peak > 0.00001) 20.0 * @log10(true_peak) else -120.0;

        // Callback timing (from audio thread atomics)
        const cb_us = mon_cb_last_ns.load(.acquire) / 1000;
        const cb_max_us = mon_cb_max_ns.load(.acquire) / 1000;
        // Callbacks over budget plus device xruns (audible gaps).
        const xruns = mon_xrun_count.load(.acquire) + io.alsa.AlsaClient.device_xruns.load(.acquire);
        const nf_raw = mon_noise_floor.load(.acquire);
        const nf_val: f32 = @as(f32, @floatFromInt(nf_raw)) / 1000000.0;
        const midi_lat_us: u64 = mon_midi_latency_ns.load(.acquire) / 1000;

        // Alert tags
        const clip_tag: []const u8 = if (total_clips > 0) " CLIP!" else "";
        const xrun_tag: []const u8 = if (xruns > 0) " XRUN!" else "";
        const stut_tag: []const u8 = if (total_stutters > 0) " STUT!" else "";
        const nf_tag: []const u8 = if (nf_val > 0.0001) " NOISE!" else "";

        std.debug.print("\r  VU L[{s}] {d:6.1}dB  R[{s}] {d:6.1}dB  v={d} buf={d}({d:.1}ms) proc={d}us max={d}us pk={d:.1}dB c={d} x={d} st={d} nf={d:.0}u d={d} ml={d}us{s}{s}{s}{s}      ", .{
            &bar_l,         db_l,
            &bar_r,         db_r,
            voices,         n_fr,
            buf_lat_ms,     cb_us,
            cb_max_us,      true_pk_db,
            total_clips,    xruns,
            total_stutters,
            nf_val * 1000000.0, // noise floor in micro-units
            total_dropouts,
            midi_lat_us,
            clip_tag,
            xrun_tag,
            stut_tag,
            nf_tag,
        });

        std.Thread.sleep(50 * std.time.ns_per_ms); // 50ms interval (faster than 100ms for stutter visibility)
    }

    // ── Finalize streaming capture ──
    if (cap_file) |f| {
        // Flush remaining buffer
        if (cap_buf_pos > 0) f.writeAll(cap_buf[0..cap_buf_pos]) catch {};
        // Update WAV header with actual data size
        const data_bytes: u32 = @intCast(@min(cap_written * 2 * 4, std.math.maxInt(u32)));
        var sz4: [4]u8 = undefined;
        // RIFF chunk size (offset 4)
        f.seekTo(4) catch {};
        std.mem.writeInt(u32, &sz4, 36 + data_bytes, .little);
        f.writeAll(&sz4) catch {};
        // data chunk size (offset 40)
        f.seekTo(40) catch {};
        std.mem.writeInt(u32, &sz4, data_bytes, .little);
        f.writeAll(&sz4) catch {};
        f.close();
        const dur_s: f64 = @as(f64, @floatFromInt(cap_written)) / sr;
        std.debug.print("\n  [CAPTURE] Saved {s} ({d} samples, {d:.1}s, stereo f32)\n", .{
            live_wav_path.get(), cap_written, dur_s,
        });

        // ── Capture session summary ──
        const ml_final = mon_midi_latency_ns.load(.acquire);
        const ml_max_final = mon_midi_latency_max_ns.load(.acquire);
        const ml_cnt_final = mon_midi_latency_count.load(.acquire);
        const xruns_final = mon_xrun_count.load(.acquire);
        const pk_final = @as(f32, @floatFromInt(mon_true_peak.load(.acquire))) / 10000.0;
        const pk_db_final: f32 = if (pk_final > 0.00001) 20.0 * @log10(pk_final) else -120.0;
        std.debug.print("  ── Session Summary ──\n", .{});
        std.debug.print("  Duration        : {d:.1}s\n", .{dur_s});
        std.debug.print("  True peak       : {d:.1} dBFS\n", .{pk_db_final});
        std.debug.print("  XRuns           : {d}\n", .{xruns_final});
        std.debug.print("  Device xruns    : {d}\n", .{io.alsa.AlsaClient.device_xruns.load(.acquire)});
        if (ml_cnt_final > 0) {
            const nf_lat = mon_n_frames.load(.acquire);
            const out_ms: f64 = @as(f64, @floatFromInt(nf_lat)) / sr * 1000.0;
            std.debug.print("  MIDI→dispatch   : {d}us (max {d}us, {d} measurements)\n", .{
                ml_final / 1000, ml_max_final / 1000, ml_cnt_final,
            });
            std.debug.print("  Output latency  : {d:.1}ms ({d} frames)\n", .{ out_ms, nf_lat });
            const total_ms: f64 = @as(f64, @floatFromInt(ml_final)) / 1_000_000.0 + out_ms;
            std.debug.print("  Total latency   : {d:.1}ms\n", .{total_ms});
        }
    }
}

// ── WAV file writer (32-bit float, stereo, for audio analysis) ────────
// Called from test thread (not audio thread) — disk I/O is safe here.
fn writeWav(path: [*:0]const u8, left: []const f32, right: []const f32, n_samples: usize, sample_rate: usize) void {
    const channels: u32 = 2;
    const bits: u32 = 32;
    const data_size: u32 = @intCast(n_samples * channels * (bits / 8));
    const file_size: u32 = 36 + data_size;
    const byte_rate: u32 = @intCast(sample_rate * channels * (bits / 8));
    const block_align: u16 = @intCast(channels * (bits / 8));

    const file = std.fs.cwd().createFileZ(path, .{}) catch |err| {
        std.debug.print("  [WAV-CAP] Failed to create {s}: {}\n", .{ path, err });
        return;
    };
    defer file.close();

    // Build 44-byte WAV header (IEEE float format tag = 3)
    var header: [44]u8 = undefined;
    @memcpy(header[0..4], "RIFF");
    std.mem.writeInt(u32, header[4..8], file_size, .little);
    @memcpy(header[8..12], "WAVE");
    @memcpy(header[12..16], "fmt ");
    std.mem.writeInt(u32, header[16..20], 16, .little); // fmt chunk size
    std.mem.writeInt(u16, header[20..22], 3, .little); // IEEE float
    std.mem.writeInt(u16, header[22..24], @intCast(channels), .little);
    std.mem.writeInt(u32, header[24..28], @intCast(sample_rate), .little);
    std.mem.writeInt(u32, header[28..32], byte_rate, .little);
    std.mem.writeInt(u16, header[32..34], block_align, .little);
    std.mem.writeInt(u16, header[34..36], @intCast(bits), .little);
    @memcpy(header[36..40], "data");
    std.mem.writeInt(u32, header[40..44], data_size, .little);

    file.writeAll(&header) catch return;

    // Write interleaved f32 samples in chunks (avoid huge single write)
    const CHUNK = 1024;
    var i: usize = 0;
    while (i < n_samples) {
        const end = @min(i + CHUNK, n_samples);
        var chunk_buf: [CHUNK * 2 * 4]u8 = undefined; // 2 channels × 4 bytes
        var pos: usize = 0;
        for (i..end) |s| {
            @memcpy(chunk_buf[pos..][0..4], std.mem.asBytes(&left[s]));
            pos += 4;
            @memcpy(chunk_buf[pos..][0..4], std.mem.asBytes(&right[s]));
            pos += 4;
        }
        file.writeAll(chunk_buf[0..pos]) catch return;
        i = end;
    }

    std.debug.print("  [WAV-CAP] Written {s} ({d} samples, {d}Hz, stereo f32)\n", .{
        path, n_samples, sample_rate,
    });
}

// ── Software MIDI test (bypasses keyboard/USB/driver entirely) ───────
// Injects Note-On/Off events via ring buffer → audio callback dispatches to engine.
// Phases: 1) Individual notes  2) Chord  3) Rapid fire stress test
fn testMidiThread() void {
    const note_names = [_][]const u8{ "C", "C#", "D", "D#", "E", "F", "F#", "G", "G#", "A", "A#", "B" };

    std.debug.print("\n  ═══════════════════════════════════════════════════\n", .{});
    std.debug.print("  [TEST-MIDI] Software MIDI test — bypasses keyboard/USB/driver\n", .{});
    std.debug.print("  ═══════════════════════════════════════════════════\n", .{});
    std.debug.print("  [TEST-MIDI] Waiting 1s for audio to stabilize...\n", .{});
    std.Thread.sleep(1 * std.time.ns_per_s);

    // Phase 0: Waveform capture — play C4 saw for 1s, write WAV for analysis
    std.debug.print("\n  [TEST-MIDI] Phase 0: WAV capture (C4 saw, {d} samples = 0.5s)\n", .{WAVE_CAP_SIZE});
    injectMidi(&.{ 0x90, 60, 100 }); // C4 Note On
    std.Thread.sleep(50 * std.time.ns_per_ms); // let oscillator settle
    wave_cap_armed.store(true, .release);

    // Wait for capture to complete (max 3s for 1s of audio)
    var capture_wait: u32 = 0;
    while (!wave_cap_done.load(.acquire) and capture_wait < 300) : (capture_wait += 1) {
        std.Thread.sleep(10 * std.time.ns_per_ms);
    }
    injectMidi(&.{ 0x80, 60, 0 }); // C4 Note Off

    if (wave_cap_done.load(.acquire)) {
        std.debug.print("  [WAV-CAP] Captured {d} samples (callback n_frames={d})\n", .{ WAVE_CAP_SIZE, wave_cap_n_frames });

        // Quick inline analysis (first 32 samples + discontinuities)
        std.debug.print("  [WAV-CAP] First 16 samples:\n", .{});
        for (0..16) |si| {
            std.debug.print("    [{d:3}] L={d:10.6}  R={d:10.6}\n", .{ si, wave_cap_l[si], wave_cap_r[si] });
        }
        var jumps: u32 = 0;
        var zeros: u32 = 0;
        var dupes: u32 = 0;
        for (1..WAVE_CAP_SIZE) |si| {
            if (@abs(wave_cap_l[si] - wave_cap_l[si - 1]) > 0.1) jumps += 1;
            if (wave_cap_l[si] == 0.0 and wave_cap_r[si] == 0.0) zeros += 1;
            if (wave_cap_l[si] == wave_cap_l[si - 1]) dupes += 1;
        }
        std.debug.print("  [WAV-CAP] Quick: jumps={d}, zeros={d}, dupes={d}\n", .{ jumps, zeros, dupes });

        // Write WAV file (32-bit float, stereo)
        writeWav(wave_cap_path.getZ(), &wave_cap_l, &wave_cap_r, WAVE_CAP_SIZE, waveCapRate());
    } else {
        std.debug.print("  [WAV-CAP] TIMEOUT — capture incomplete (audio thread problem?)\n", .{});
    }
    std.Thread.sleep(1 * std.time.ns_per_s); // release envelope

    // Phase 1: Individual notes — each 400ms on, 600ms off
    const test_notes = [_]u8{ 60, 64, 67, 72, 48 }; // C4, E4, G4, C5, C3
    std.debug.print("\n  [TEST-MIDI] Phase 1: Individual notes (5 notes)\n", .{});
    for (test_notes, 0..) |note, i| {
        const name = note_names[note % 12];
        const oct: i8 = @as(i8, @intCast(note / 12)) - 1;

        injectMidi(&.{ 0x90, note, 100 });
        std.debug.print("  [TEST-MIDI] [{d}/5] ON  {s}{d} (note={d})\n", .{ i + 1, name, oct, note });
        std.Thread.sleep(400 * std.time.ns_per_ms);

        injectMidi(&.{ 0x80, note, 0 });
        std.debug.print("  [TEST-MIDI] [{d}/5] OFF {s}{d}\n", .{ i + 1, name, oct });
        std.Thread.sleep(600 * std.time.ns_per_ms);
    }

    // Wait for envelopes to finish
    std.debug.print("  [TEST-MIDI] Waiting 2s for envelope release...\n", .{});
    std.Thread.sleep(2 * std.time.ns_per_s);
    var voices = mon_voices.load(.acquire);
    std.debug.print("  [TEST-MIDI] Phase 1 result: {d} active voices (expected: 0)\n\n", .{voices});

    // Phase 2: Chord (3 notes simultaneously)
    std.debug.print("  [TEST-MIDI] Phase 2: Chord C4+E4+G4\n", .{});
    injectMidi(&.{ 0x90, 60, 100 });
    injectMidi(&.{ 0x90, 64, 100 });
    injectMidi(&.{ 0x90, 67, 100 });
    std.debug.print("  [TEST-MIDI] ON  C4+E4+G4\n", .{});
    std.Thread.sleep(1 * std.time.ns_per_s);

    voices = mon_voices.load(.acquire);
    std.debug.print("  [TEST-MIDI] Voices during chord: {d} (expected: 3)\n", .{voices});

    injectMidi(&.{ 0x80, 60, 0 });
    injectMidi(&.{ 0x80, 64, 0 });
    injectMidi(&.{ 0x80, 67, 0 });
    std.debug.print("  [TEST-MIDI] OFF C4+E4+G4\n", .{});
    std.Thread.sleep(2 * std.time.ns_per_s);

    voices = mon_voices.load(.acquire);
    std.debug.print("  [TEST-MIDI] Phase 2 result: {d} active voices (expected: 0)\n\n", .{voices});

    // Phase 3: Rapid fire stress test (20 notes, 50ms each)
    std.debug.print("  [TEST-MIDI] Phase 3: Rapid fire (20 notes, 50ms each)\n", .{});
    for (0..20) |i| {
        const note: u8 = @intCast(48 + i); // C3 → G#4
        injectMidi(&.{ 0x90, note, 100 });
        std.Thread.sleep(50 * std.time.ns_per_ms);
        injectMidi(&.{ 0x80, note, 0 });
    }
    std.debug.print("  [TEST-MIDI] Rapid fire done. Waiting 3s for envelopes...\n", .{});
    std.Thread.sleep(3 * std.time.ns_per_s);

    voices = mon_voices.load(.acquire);
    std.debug.print("  [TEST-MIDI] Phase 3 result: {d} active voices (expected: 0)\n\n", .{voices});

    // Phase 4: Polyphony stress — 8 simultaneous voices held for 2s
    std.debug.print("  [TEST-MIDI] Phase 4: Polyphony stress (8 voices, 2s hold)\n", .{});
    const poly_notes = [_]u8{ 48, 52, 55, 59, 60, 64, 67, 71 }; // Cmaj7 + Cmaj7 octave up
    for (poly_notes) |note| {
        injectMidi(&.{ 0x90, note, 100 });
    }
    std.Thread.sleep(500 * std.time.ns_per_ms);
    voices = mon_voices.load(.acquire);
    std.debug.print("  [TEST-MIDI] Voices during poly hold: {d} (expected: 8)\n", .{voices});
    std.Thread.sleep(1500 * std.time.ns_per_ms);
    for (poly_notes) |note| {
        injectMidi(&.{ 0x80, note, 0 });
    }
    std.debug.print("  [TEST-MIDI] OFF all 8 notes. Waiting 3s for release...\n", .{});
    std.Thread.sleep(3 * std.time.ns_per_s);
    voices = mon_voices.load(.acquire);
    std.debug.print("  [TEST-MIDI] Phase 4 result: {d} active voices (expected: 0)\n\n", .{voices});

    // Phase 5: Velocity dynamics — same note at different velocities
    std.debug.print("  [TEST-MIDI] Phase 5: Velocity dynamics (C4 @ vel 20,60,100,127)\n", .{});
    const velocities = [_]u8{ 20, 60, 100, 127 };
    for (velocities, 0..) |vel, i| {
        injectMidi(&.{ 0x90, 60, vel });
        std.debug.print("  [TEST-MIDI] [{d}/4] C4 vel={d}\n", .{ i + 1, vel });
        std.Thread.sleep(500 * std.time.ns_per_ms);
        injectMidi(&.{ 0x80, 60, 0 });
        std.Thread.sleep(500 * std.time.ns_per_ms);
    }
    std.debug.print("  [TEST-MIDI] Waiting 2s for release...\n", .{});
    std.Thread.sleep(2 * std.time.ns_per_s);
    voices = mon_voices.load(.acquire);
    std.debug.print("  [TEST-MIDI] Phase 5 result: {d} active voices (expected: 0)\n\n", .{voices});

    // Phase 6: 128-voice sustained load test (60s)
    std.debug.print("  [TEST-MIDI] Phase 6: 128-voice sustained load (60s hold)\n", .{});
    // Activate all 128 voices across full MIDI range (notes 0..127)
    for (0..128) |i| {
        const note: u8 = @intCast(i); // 0..127 — no duplicates
        injectMidi(&.{ 0x90, note, 100 });
    }
    std.Thread.sleep(500 * std.time.ns_per_ms);
    voices = mon_voices.load(.acquire);
    std.debug.print("  [TEST-MIDI] Voices active: {d} (expected: 128)\n", .{voices});

    // Capture 64-voice WAV for analysis (re-arm capture after settling)
    std.Thread.sleep(2 * std.time.ns_per_s); // let voices stabilize
    wave_cap_pos = 0;
    wave_cap_done.store(false, .release);
    wave_cap_armed.store(true, .release);
    var cap6_wait: u32 = 0;
    while (!wave_cap_done.load(.acquire) and cap6_wait < 300) : (cap6_wait += 1) {
        std.Thread.sleep(10 * std.time.ns_per_ms);
    }
    if (wave_cap_done.load(.acquire)) {
        std.debug.print("  [WAV-CAP] 128-voice capture: {d} samples\n", .{WAVE_CAP_SIZE});
        // Inline analysis
        var pk64: f32 = 0;
        var rms64: f64 = 0;
        var jumps64: u32 = 0;
        var zeros64: u32 = 0;
        for (0..WAVE_CAP_SIZE) |si| {
            const al = @abs(wave_cap_l[si]);
            if (al > pk64) pk64 = al;
            rms64 += @as(f64, wave_cap_l[si]) * @as(f64, wave_cap_l[si]);
            if (si > 0 and @abs(wave_cap_l[si] - wave_cap_l[si - 1]) > 0.3) jumps64 += 1;
            if (wave_cap_l[si] == 0.0 and wave_cap_r[si] == 0.0) zeros64 += 1;
        }
        const rms64f: f32 = @floatCast(@sqrt(rms64 / @as(f64, WAVE_CAP_SIZE)));
        const crest64: f32 = if (rms64f > 0.0001) pk64 / rms64f else 0.0;
        std.debug.print("  [WAV-CAP] 64v: pk={d:.4} rms={d:.4} crest={d:.1} jumps={d} zeros={d}\n", .{
            pk64, rms64f, crest64, jumps64, zeros64,
        });
        writeWav(wave_cap_64v_path.getZ(), &wave_cap_l, &wave_cap_r, WAVE_CAP_SIZE, waveCapRate());
    }

    // Hold for 60 seconds, report status every 10s
    for (0..6) |tick| {
        std.Thread.sleep(10 * std.time.ns_per_s);
        const t_clips = mon_clip_count.load(.acquire);
        const t_xruns = mon_xrun_count.load(.acquire);
        const t_stutters = mon_stutter_count.load(.acquire);
        const t_dropouts = mon_dropout_count.load(.acquire);
        const t_peak_raw = mon_true_peak.load(.acquire);
        const t_peak: f32 = @as(f32, @floatFromInt(t_peak_raw)) / 10000.0;
        const t_voices = mon_voices.load(.acquire);
        std.debug.print("  [TEST-MIDI] @{d}s: v={d} pk={d:.1}dBFS c={d} x={d} st={d} d={d}\n", .{
            (tick + 1) * 10,
            t_voices,
            if (t_peak > 0.0001) 20.0 * @log10(t_peak) else -120.0,
            t_clips,
            t_xruns,
            t_stutters,
            t_dropouts,
        });
    }

    // Release all 128 voices
    for (0..128) |i| {
        const note: u8 = @intCast(i);
        injectMidi(&.{ 0x80, note, 0 });
    }
    std.debug.print("  [TEST-MIDI] OFF all 128 notes. Waiting 3s for release...\n", .{});
    std.Thread.sleep(3 * std.time.ns_per_s);
    voices = mon_voices.load(.acquire);
    std.debug.print("  [TEST-MIDI] Phase 6 result: {d} active voices (expected: 0)\n\n", .{voices});

    // ════════════════════════════════════════════════════════════════
    // COMPREHENSIVE AUDIO HEALTH REPORT
    // ════════════════════════════════════════════════════════════════
    const final_clips = mon_clip_count.load(.acquire);
    const final_silent = mon_silent_blocks.load(.acquire);
    const final_xruns = mon_xrun_count.load(.acquire);
    const final_dropouts = mon_dropout_count.load(.acquire);
    const final_stutters = mon_stutter_count.load(.acquire);
    const final_stutter_max = mon_stutter_max_samples.load(.acquire);
    const final_noise_raw = mon_noise_floor.load(.acquire);
    const final_noise: f32 = @as(f32, @floatFromInt(final_noise_raw)) / 1000000.0;
    const final_true_pk = @as(f32, @floatFromInt(mon_true_peak.load(.acquire))) / 10000.0;
    const final_true_pk_db: f32 = if (final_true_pk > 0.00001) 20.0 * @log10(final_true_pk) else -120.0;
    const total_cb = mon_cb_count.load(.acquire);
    const total_ns = mon_cb_sum_ns.load(.acquire);
    const max_cb_us = mon_cb_max_ns.load(.acquire) / 1000;
    const avg_cb_us: u64 = if (total_cb > 0) total_ns / total_cb / 1000 else 0;

    std.debug.print("\n  ═══════════════════════════════════════════════════════════\n", .{});
    std.debug.print("  ██ AUDIO HEALTH REPORT ██\n", .{});
    std.debug.print("  ═══════════════════════════════════════════════════════════\n", .{});
    std.debug.print("  ── Timing ──\n", .{});
    std.debug.print("  Callbacks total     : {d}\n", .{total_cb});
    std.debug.print("  Avg proc time       : {d} us\n", .{avg_cb_us});
    std.debug.print("  Max proc time       : {d} us (worst case)\n", .{max_cb_us});
    std.debug.print("  XRuns (over budget)  : {d}{s}\n", .{ final_xruns, if (final_xruns > 0) @as([]const u8, " *** FAIL ***") else @as([]const u8, " OK") });
    std.debug.print("  ── Signal ──\n", .{});
    std.debug.print("  True peak            : {d:.4} ({d:.1} dBFS)\n", .{ final_true_pk, final_true_pk_db });
    std.debug.print("  Clipped samples      : {d}{s}\n", .{ final_clips, if (final_clips > 0) @as([]const u8, " *** WARN ***") else @as([]const u8, " OK") });
    // RMS + Crest from monitor thread
    const rms_linear: f32 = @as(f32, @floatFromInt(mon_rms_val.load(.acquire))) / 10000.0;
    const rms_db: f32 = if (rms_linear > 0.00001) 20.0 * @log10(rms_linear) else -120.0;
    std.debug.print("  RMS level            : {d:.4} ({d:.1} dBFS)\n", .{ rms_linear, rms_db });
    const crest: f32 = if (rms_linear > 0.0001) final_true_pk / rms_linear else 0.0;
    const crest_db: f32 = if (crest > 0.01) 20.0 * @log10(crest) else 0.0;
    std.debug.print("  Crest factor         : {d:.1} ({d:.1} dB){s}\n", .{
        crest,                                                                                                   crest_db,
        if (crest > 0.01 and crest < 1.5) @as([]const u8, " *** WARN: compressed ***") else @as([]const u8, ""),
    });
    // DC offset
    const dc_off_raw = mon_dc_offset.load(.acquire);
    const dc_offset_val: f32 = @as(f32, @floatFromInt(dc_off_raw)) / 1000000.0;
    std.debug.print("  DC offset            : {d:.6}{s}\n", .{
        dc_offset_val,
        if (@abs(dc_offset_val) > 0.01) @as([]const u8, " *** WARN ***") else @as([]const u8, " OK"),
    });
    std.debug.print("  ── Glitch Detection ──\n", .{});
    std.debug.print("  Dropouts (glitch)    : {d}{s}\n", .{ final_dropouts, if (final_dropouts > 0) @as([]const u8, " *** WARN ***") else @as([]const u8, " OK") });
    std.debug.print("  Stutters (>1ms gap)  : {d}{s}\n", .{ final_stutters, if (final_stutters > 0) @as([]const u8, " *** FAIL ***") else @as([]const u8, " OK") });
    if (final_stutter_max > 0) {
        const stutter_ms: f32 = @as(f32, @floatFromInt(final_stutter_max)) / 48.0;
        std.debug.print("  Longest stutter      : {d} samples ({d:.1}ms)\n", .{ final_stutter_max, stutter_ms });
    }
    std.debug.print("  Silent+active samples: {d}{s}\n", .{ final_silent, if (final_silent > 0) @as([]const u8, " *** WARN ***") else @as([]const u8, " OK") });
    const disc_count = mon_discontinuities.load(.acquire);
    std.debug.print("  Discontinuities      : {d}\n", .{disc_count});
    std.debug.print("  ── Noise Floor ──\n", .{});
    const noise_db: f32 = if (final_noise > 0.0000001) 20.0 * @log10(final_noise) else -999.0;
    std.debug.print("  Noise when silent    : {d:.7}{s}\n", .{
        final_noise,
        if (final_noise > 0.0001) @as([]const u8, " *** FAIL: audible noise leak ***") else if (final_noise > 0.0) @as([]const u8, " (inaudible)") else @as([]const u8, " CLEAN"),
    });
    if (final_noise > 0.0) {
        std.debug.print("  Noise floor (dBFS)   : {d:.1}\n", .{noise_db});
    }
    std.debug.print("  Hanging voices       : {d}{s}\n", .{ voices, if (voices > 0) @as([]const u8, " *** FAIL ***") else @as([]const u8, " OK") });
    std.debug.print("  ───────────────────────────────────────────────────────────\n", .{});

    // Overall verdict
    const has_failures = (voices > 0 or final_xruns > 0 or final_stutters > 0 or final_noise > 0.0001);
    const has_warnings = (final_clips > 0 or final_silent > 0 or final_dropouts > 0 or (crest > 0.01 and crest < 1.5));
    if (!has_failures and !has_warnings) {
        std.debug.print("  VERDICT: PASS — Audio engine healthy, no issues detected.\n", .{});
    } else if (!has_failures and has_warnings) {
        std.debug.print("  VERDICT: PASS (with warnings) — No critical issues.\n", .{});
    } else {
        std.debug.print("  VERDICT: FAIL — Critical audio issues detected!\n", .{});
    }
    // RT Environment context (helps correlate XRuns with RT status)
    if (comptime build_options.enable_alsa) {
        if (global_backend) |b| {
            switch (b.*) {
                .alsa => |*a| {
                    const diag = &a.rt_diag;
                    std.debug.print("  ── RT Environment ──\n", .{});
                    std.debug.print("  Scheduler        : {s}\n", .{diag.scheduler.label()});
                    if (diag.cpu_pinned) |core| {
                        std.debug.print("  CPU Pinned       : Core {d}\n", .{core});
                    } else {
                        std.debug.print("  CPU Pinned       : not pinned\n", .{});
                    }
                    std.debug.print("  Memory Locked    : {s}\n", .{if (diag.memory_locked) "yes" else "no"});
                    std.debug.print("  Period           : {d} frames\n", .{a.period_size});
                    std.debug.print("  ───────────────────────────────────────────────────────────\n", .{});
                },
                else => {},
            }
        }
    }
    // ── Latency ──
    std.debug.print("  ── Latency ──\n", .{});
    {
        const nf_lat = mon_n_frames.load(.acquire);
        const sr_lat: u32 = if (global_engine) |e| @intFromFloat(e.sample_rate) else 48000;
        const lat_ms: f64 = @as(f64, @floatFromInt(nf_lat)) / @as(f64, @floatFromInt(sr_lat)) * 1000.0;
        std.debug.print("  Output latency       : {d:.1}ms ({d} frames @ {d}Hz)\n", .{ lat_ms, nf_lat, sr_lat });
        const ml_v = mon_midi_latency_ns.load(.acquire);
        const ml_max_v = mon_midi_latency_max_ns.load(.acquire);
        const ml_cnt = mon_midi_latency_count.load(.acquire);
        if (ml_cnt > 0) {
            std.debug.print("  MIDI→dispatch (last) : {d}us\n", .{ml_v / 1000});
            std.debug.print("  MIDI→dispatch (max)  : {d}us\n", .{ml_max_v / 1000});
            std.debug.print("  MIDI measurements    : {d}\n", .{ml_cnt});
            const total_ms: f64 = @as(f64, @floatFromInt(ml_v)) / 1_000_000.0 + lat_ms;
            std.debug.print("  Total MIDI→speaker   : {d:.1}ms{s}\n", .{
                total_ms,
                if (total_ms > 20.0) @as([]const u8, " *** HIGH ***") else @as([]const u8, " OK"),
            });
        } else {
            std.debug.print("  MIDI latency         : N/A (software MIDI used)\n", .{});
        }
    }
    std.debug.print("  ═══════════════════════════════════════════════════════════\n", .{});

    std.debug.print("  [TEST-MIDI] Shutting down in 2s...\n", .{});
    std.Thread.sleep(2 * std.time.ns_per_s);
    running.store(false, .release);
    if (global_backend) |b| b.quit();
}

// ── Single note test: one C4 for 5 seconds ────────────────────────────
// Plays a single note to isolate audio quality issues (noise, artifacts).
fn testSingleThread() void {
    std.debug.print("\n  ═══════════════════════════════════════════════════\n", .{});
    std.debug.print("  [TEST-SINGLE] Single note test — C4 (261Hz) for 5s\n", .{});
    std.debug.print("  ═══════════════════════════════════════════════════\n", .{});

    // Wait for audio to stabilize
    std.debug.print("  [TEST-SINGLE] Waiting 1s for audio to stabilize...\n", .{});
    std.Thread.sleep(1 * std.time.ns_per_s);

    // Arm WAV capture
    wave_cap_pos = 0;
    wave_cap_done.store(false, .release);
    wave_cap_armed.store(true, .release);

    // Note On: C4, velocity 100
    injectMidi(&.{ 0x90, 60, 100 });
    std.debug.print("  [TEST-SINGLE] ON  C4 (note=60, vel=100)\n", .{});

    // Hold for 5 seconds, report every second
    for (1..6) |sec| {
        std.Thread.sleep(1 * std.time.ns_per_s);
        const voices = mon_voices.load(.acquire);
        const cb_us = mon_cb_last_ns.load(.acquire) / 1000;
        const pk_raw = mon_true_peak.load(.acquire);
        const pk: f32 = @as(f32, @floatFromInt(pk_raw)) / 10000.0;
        const pk_db: f32 = if (pk > 0.00001) 20.0 * @log10(pk) else -120.0;
        const xruns = mon_xrun_count.load(.acquire);
        const stutters = mon_stutter_count.load(.acquire);
        std.debug.print("  [TEST-SINGLE] @{d}s: v={d} proc={d}us pk={d:.1}dB x={d} st={d}\n", .{
            sec, voices, cb_us, pk_db, xruns, stutters,
        });
    }

    // Note Off
    injectMidi(&.{ 0x80, 60, 0 });
    std.debug.print("  [TEST-SINGLE] OFF C4\n", .{});

    // Wait for release envelope
    std.debug.print("  [TEST-SINGLE] Waiting 3s for release envelope...\n", .{});
    std.Thread.sleep(3 * std.time.ns_per_s);

    // Check WAV capture
    if (wave_cap_done.load(.acquire)) {
        std.debug.print("  [WAV-CAP] Captured {d} samples\n", .{WAVE_CAP_SIZE});
        // Quick analysis
        var pk_wav: f32 = 0;
        var rms_sum_wav: f64 = 0;
        var zeros_wav: u32 = 0;
        var jumps_wav: u32 = 0;
        for (0..WAVE_CAP_SIZE) |si| {
            const al = @abs(wave_cap_l[si]);
            if (al > pk_wav) pk_wav = al;
            rms_sum_wav += @as(f64, wave_cap_l[si]) * @as(f64, wave_cap_l[si]);
            if (wave_cap_l[si] == 0.0 and wave_cap_r[si] == 0.0) zeros_wav += 1;
            if (si > 0 and @abs(wave_cap_l[si] - wave_cap_l[si - 1]) > 0.1) jumps_wav += 1;
        }
        const rms_wav: f32 = @floatCast(@sqrt(rms_sum_wav / @as(f64, WAVE_CAP_SIZE)));
        const crest_wav: f32 = if (rms_wav > 0.0001) pk_wav / rms_wav else 0.0;
        std.debug.print("  [WAV-CAP] pk={d:.4} rms={d:.4} crest={d:.1} jumps={d} zeros={d}\n", .{
            pk_wav, rms_wav, crest_wav, jumps_wav, zeros_wav,
        });
        // First 16 samples
        std.debug.print("  [WAV-CAP] First 16 samples:\n", .{});
        for (0..16) |si| {
            std.debug.print("    [{d:3}] L={d:10.6}  R={d:10.6}\n", .{ si, wave_cap_l[si], wave_cap_r[si] });
        }
        writeWav(single_wav_path.getZ(), &wave_cap_l, &wave_cap_r, WAVE_CAP_SIZE, waveCapRate());
    }

    // Mini health report
    const voices = mon_voices.load(.acquire);
    const final_clips = mon_clip_count.load(.acquire);
    const final_xruns = mon_xrun_count.load(.acquire);
    const final_stutters = mon_stutter_count.load(.acquire);
    const final_noise_raw = mon_noise_floor.load(.acquire);
    const final_noise: f32 = @as(f32, @floatFromInt(final_noise_raw)) / 1000000.0;
    const final_true_pk = @as(f32, @floatFromInt(mon_true_peak.load(.acquire))) / 10000.0;
    const final_true_pk_db: f32 = if (final_true_pk > 0.00001) 20.0 * @log10(final_true_pk) else -120.0;
    const max_cb_us = mon_cb_max_ns.load(.acquire) / 1000;

    std.debug.print("\n  ═══════════════════════════════════════════════════\n", .{});
    std.debug.print("  ██ SINGLE NOTE HEALTH REPORT ██\n", .{});
    std.debug.print("  ═══════════════════════════════════════════════════\n", .{});
    std.debug.print("  Max proc time   : {d} us\n", .{max_cb_us});
    std.debug.print("  XRuns            : {d}{s}\n", .{ final_xruns, if (final_xruns > 0) @as([]const u8, " *** WARN ***") else @as([]const u8, " OK") });
    std.debug.print("  True peak        : {d:.4} ({d:.1} dBFS)\n", .{ final_true_pk, final_true_pk_db });
    std.debug.print("  Clipped samples  : {d}{s}\n", .{ final_clips, if (final_clips > 0) @as([]const u8, " *** WARN ***") else @as([]const u8, " OK") });
    std.debug.print("  Stutters         : {d}{s}\n", .{ final_stutters, if (final_stutters > 0) @as([]const u8, " *** WARN ***") else @as([]const u8, " OK") });
    std.debug.print("  Noise floor      : {d:.7}{s}\n", .{
        final_noise,
        if (final_noise > 0.0001) @as([]const u8, " *** FAIL ***") else if (final_noise > 0.0) @as([]const u8, " (inaudible)") else @as([]const u8, " CLEAN"),
    });
    std.debug.print("  Hanging voices   : {d}{s}\n", .{ voices, if (voices > 0) @as([]const u8, " *** FAIL ***") else @as([]const u8, " OK") });
    std.debug.print("  ═══════════════════════════════════════════════════\n", .{});

    std.debug.print("  [TEST-SINGLE] Shutting down in 2s...\n", .{});
    std.Thread.sleep(2 * std.time.ns_per_s);
    running.store(false, .release);
    if (global_backend) |b| b.quit();
}

// ── Audio thread function (GUI mode: audio runs off main thread) ──────
// GTK requires the main thread for its event loop. Audio backend runs here.
fn audioThreadFn(backend_ptr: *io.audio_backend.AudioBackend, running_flag: *std.atomic.Value(bool)) void {
    backend_ptr.start() catch |err| {
        std.debug.print("Audio backend start failed: {}\n", .{err});
        running_flag.store(false, .release);
        return;
    };
    // JACK/ALSA: start() returns immediately → spin-wait for shutdown
    // PipeWire: start() blocks in pw_main_loop_run() → returns after quit()
    switch (backend_ptr.*) {
        .jack, .alsa => {
            // Brief pause for RT setup, then print diagnostics
            std.Thread.sleep(200 * std.time.ns_per_ms);
            if (build_options.enable_alsa) {
                switch (backend_ptr.*) {
                    .alsa => |*a| io.rt.printDiagnostics(&a.rt_diag),
                    else => {},
                }
            }
            while (running_flag.load(.acquire)) {
                std.Thread.sleep(100 * std.time.ns_per_ms);
            }
        },
        .pipewire => {},
    }
}

// flock() constants (not exposed in Zig 0.15 std)
const LOCK_SH: i32 = 1;
const LOCK_EX: i32 = 2;
const LOCK_NB: i32 = 4;
const LOCK_UN: i32 = 8;

/// Acquire an exclusive engine lock via POSIX flock(). Kills a stale holder if needed.
/// Returns the lock fd on success, null if another live instance holds the lock.
/// Origins besides the UI's own that --ws-allow-origin may name.
const MAX_WS_ALLOW_ORIGINS = 8;

const TokenUse = enum { read, create };

/// The WebSocket token (#536) from `path` or the default place. The engine
/// makes it on its first start; a UI or forwarder only reads it and says
/// where it has to come from when it is not there. Null when there is none:
/// the engine then starts no server, a client is refused.
/// The token a plugin gave its window (WORLDSYNTH_WS_TOKEN, #524).
fn tokenFromEnv() ?io.ws_auth.Token {
    const value = std.posix.getenv("WORLDSYNTH_WS_TOKEN") orelse return null;
    if (value.len != io.ws_auth.TOKEN_LEN) return null;
    for (value) |c| if (!std.ascii.isHex(c)) return null;
    return value[0..io.ws_auth.TOKEN_LEN].*;
}

fn wsTokenOf(path: ?[]const u8, use: TokenUse) ?io.ws_auth.Token {
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const file = path orelse io.ws_auth.default_path(&path_buf) orelse {
        std.debug.print("WebSocket token: no place for it (neither $XDG_CONFIG_HOME nor $HOME); give --ws-token-file\n", .{});
        return null;
    };
    const result = switch (use) {
        .read => io.ws_auth.load(file),
        .create => io.ws_auth.load_or_create(file),
    };
    if (result) |token| {
        std.debug.print("WebSocket token: {s}\n", .{file});
        return token;
    } else |err| switch (err) {
        error.NoToken => std.debug.print(
            "WebSocket token: none at {s}; the engine makes it on its first start. Copy it here from the engine's host, e.g. ssh ENGINE-HOST cat .config/worldsynth/ws-token > {s} (start-ui.sh does this)\n",
            .{ file, file },
        ),
        error.BadToken => std.debug.print("WebSocket token: {s} holds no token (32 hex digits); it is left as it is\n", .{file}),
        error.CannotWrite => std.debug.print("WebSocket token: cannot write {s}\n", .{file}),
    }
    return null;
}

fn acquireEngineLock() ?std.posix.fd_t {
    const fd = std.posix.open(
        lock_path.get(),
        .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = false },
        0o644,
    ) catch |err| {
        std.debug.print("Lock file open failed: {}\n", .{err});
        return null;
    };

    // Try non-blocking exclusive lock
    if (tryFlock(fd)) {
        writePid(fd);
        return fd;
    }

    // Lock held by another process — read its PID and kill it
    var old_pid_buf: [16]u8 = undefined;
    const old_fd = std.posix.open(lock_path.get(), .{ .ACCMODE = .RDONLY }, 0) catch return null;
    const n = std.posix.read(old_fd, &old_pid_buf) catch 0;
    std.posix.close(old_fd);

    if (n > 0) {
        const pid_slice = std.mem.trimRight(u8, old_pid_buf[0..n], "\n \t");
        const old_pid = std.fmt.parseInt(i32, pid_slice, 10) catch 0;
        if (old_pid > 0) {
            std.debug.print("Killing previous engine instance (PID {d})...\n", .{old_pid});
            _ = std.os.linux.kill(old_pid, 9);
            std.Thread.sleep(500 * std.time.ns_per_ms);
        }
    }

    // Retry lock after kill
    if (tryFlock(fd)) {
        writePid(fd);
        return fd;
    }

    std.debug.print("ERROR: Another worldsynth engine is running and could not be stopped.\n", .{});
    std.posix.close(fd);
    return null;
}

fn tryFlock(fd: std.posix.fd_t) bool {
    return std.os.linux.flock(fd, LOCK_EX | LOCK_NB) == 0;
}

fn writePid(fd: std.posix.fd_t) void {
    var pid_buf: [16]u8 = undefined;
    const pid_str = std.fmt.bufPrint(&pid_buf, "{d}\n", .{std.os.linux.getpid()}) catch return;
    _ = std.posix.ftruncate(fd, 0) catch {};
    _ = std.posix.write(fd, pid_str) catch {};
}

fn releaseEngineLock(fd: std.posix.fd_t) void {
    _ = std.os.linux.flock(fd, LOCK_UN);
    std.posix.close(fd);
    std.posix.unlink(lock_path.get()) catch {};
}

/// Parse a `--device` / `--midi` value: a numeric ALSA card index or a card id
/// such as "UR22". Ids are resolved against `/proc/asound/cards` because card
/// indices change across reboots. An id that matches no card is a hard error:
/// falling back to another card would silently route audio to the wrong device.
fn parseCardArg(flag: []const u8, value: []const u8) ?u8 {
    if (std.fmt.parseInt(u8, value, 10)) |index| return index else |_| {}
    if (comptime build_options.enable_alsa) {
        if (io.alsa.resolveCardId(value)) |index| {
            std.debug.print("ALSA: {s} {s} → card {d}\n", .{ flag, value, index });
            return index;
        }
        std.debug.print("ALSA: {s} {s}: no card with this id in /proc/asound/cards\n", .{ flag, value });
        std.process.exit(2);
    }
    return null;
}

/// What `--help` prints. Nothing starts: no lock, no audio, no socket.
fn printUsage() void {
    std.debug.print(
        \\Usage: worldsynth [options]
        \\
        \\Engine:
        \\  --headless               no window (the UI connects over WebSocket)
        \\  --instance NAME          an engine beside others: its own lock, control socket,
        \\                           capture files and recordings under /srv/ears/NAME
        \\  --device CARD            ALSA card by id (e.g. UR22) or index
        \\  --midi CARD              raw MIDI from that card
        \\  --sample-rate HZ         sample rate to ask the device for
        \\  --buffer-size FRAMES     period: 32, 64, 128, 256, 512 or 1024
        \\  --modulator-input        the vocoders hear the first input of the interface
        \\                           (ALSA; it holds the capture, arecord cannot record it)
        \\  --capture                record the output live to a WAV file
        \\  --capture-minutes N      ... only the first N minutes
        \\  --ws-port PORT           WebSocket server (default 9090, 0: none)
        \\  --ws-token-file PATH     the WebSocket token (default ~/.config/worldsynth/ws-token)
        \\  --ws-allow-origin ORIGIN a further page origin that may connect (repeatable)
        \\
        \\UI and forwarding:
        \\  --ui-path DIR            the built UI to show
        \\  --ui-only                the window only, connected to --ws-url
        \\  --ws-url ws://HOST:PORT  the engine a window or forwarder connects to
        \\  --midi-forward           send --midi to the engine at --ws-url
        \\
        \\Tests:
        \\  --test-midi, --test-single, --test-sine
        \\
        \\  -h, --help               this text
        \\
    , .{});
}

/// The user's presets (#540), in their folder under the data home; null
/// (and said) where there is no home or the library cannot be made.
fn openPresetLibrary(eng: *Engine) ?*io.preset_library.PresetLibrary {
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = io.preset_library.defaultDir(&dir_buf) orelse {
        std.debug.print("Presets: no folder (neither $XDG_DATA_HOME nor $HOME)\n", .{});
        return null;
    };
    const host = io.preset_library.Host{
        .states = eng.layer_states(),
        .managers = eng.layer_scene_managers(),
        .ctx = eng,
        .pause_scenes = pauseSceneWorkers,
        .resume_scenes = resumeSceneWorkers,
        // A preset keeps the MSEG shapes and sequencer patterns too, as the plugin's state does.
        .tail = .{ .ctx = eng, .write = writeEngineTail, .read = readEngineTail },
    };
    const library = io.preset_library.PresetLibrary.init(std.heap.page_allocator, host, dir) catch |err| {
        std.debug.print("Presets: {} ({s})\n", .{ err, dir });
        return null;
    };
    // The factory bank beside the program and in the data folders (#202).
    const factory = library.addDefaultFactoryDirs();
    std.debug.print("Presets: {s} ({d} factory folders)\n", .{ dir, factory });
    library.catchUp();
    return library;
}

/// The controller mappings kept from before (#540), read before the audio
/// thread runs; returns where they are kept, for the server to write them.
var midi_map_path_buf: [std.fs.max_path_bytes]u8 = undefined;
fn loadMidiMap(ml: *io.midi_learn.MidiLearn) ?[]const u8 {
    const path = io.midi_map_file.defaultPath(&midi_map_path_buf) orelse return null;
    const count = io.midi_map_file.load(path, ml);
    std.debug.print("MIDI map: {s} ({d} controllers)\n", .{ path, count });
    return path;
}

fn writeEngineTail(ctx: *anyopaque, out: []u8) usize {
    return engine.state_tail.write(@ptrCast(@alignCast(ctx)), out);
}

fn readEngineTail(ctx: *anyopaque, bytes: []const u8) void {
    engine.state_tail.read(@ptrCast(@alignCast(ctx)), bytes);
}

fn pauseSceneWorkers(ctx: ?*anyopaque) bool {
    const eng: *Engine = @ptrCast(@alignCast(ctx.?));
    return eng.pause_scene_workers();
}

fn resumeSceneWorkers(ctx: ?*anyopaque, ran: bool) void {
    const eng: *Engine = @ptrCast(@alignCast(ctx.?));
    eng.resume_scene_workers(ran);
}

/// When the running binary was written (Unix seconds), 0 where it cannot
/// be told: engine_info names the build a measurement measured (#538).
fn binaryWritten() i64 {
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = std.fs.selfExePath(&path_buf) catch return 0;
    const stat = std.fs.cwd().statFile(path) catch return 0;
    return @intCast(@divFloor(stat.mtime, std.time.ns_per_s));
}

/// The control server's port when none is given (one window at a time).
const UI_CTL_DEFAULT_PORT = io.ui_control_client.DEFAULT_PORT;

/// The audio thread's reports (a block with NaN in it), read by the
/// WebSocket's metering thread.
var audio_errors: platform.error_queue.ErrorQueue = .{};

pub fn main() void {
    // The device's loops book each period's work here.
    io.rt_stats.period_sink = &record_period;

    // Parse command-line arguments
    var test_midi_mode = false;
    var test_single_mode = false;
    var sine_mode = false;
    var headless_mode = false;
    var device_override: ?u8 = null;
    var midi_override: ?u8 = null;
    var sample_rate_override: ?u32 = null;
    var buffer_size_override: ?u32 = null;
    var ws_port: u16 = 9090; // --ws-port 0 disables WebSocket server
    var ui_path: ?[]const u8 = null; // --ui-path /path/to/dist
    var ui_only_mode = false; // --ui-only (GTK window only, no engine/audio)
    var midi_forward_mode = false; // --midi-forward (MIDI forwarder only, no engine/audio/GTK)
    var ws_url: ?[]const u8 = null; // --ws-url ws://host:port (remote engine)
    // The port of the window's control server (native screenshots): one a
    // window. It was 9099 for all, and a second window ran without one, so
    // a client got the first window's picture (#538).
    var ui_ctl_port: u16 = UI_CTL_DEFAULT_PORT;
    if (std.posix.getenv("WORLDSYNTH_UI_CTL_PORT")) |v| ui_ctl_port = std.fmt.parseInt(u16, v, 10) catch UI_CTL_DEFAULT_PORT;
    var x11_parent: ?u64 = null; // --x11-parent XID: the plugin's window in the host's (#524)
    var window_width: u32 = 1600; // --window-size WxH
    var window_height: u32 = 1000;
    var ws_token_file: ?[]const u8 = null; // --ws-token-file PATH (#536; default ~/.config/worldsynth/ws-token)
    var ws_allow_origins: [MAX_WS_ALLOW_ORIGINS][]const u8 = undefined; // --ws-allow-origin ORIGIN, repeatable
    var ws_allow_origin_count: usize = 0;
    {
        var args = std.process.args();
        _ = args.next(); // skip program name
        while (args.next()) |arg| {
            if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
                printUsage();
                return;
            } else if (std.mem.eql(u8, arg, "--test-midi")) {
                test_midi_mode = true;
            } else if (std.mem.eql(u8, arg, "--test-single")) {
                test_single_mode = true;
            } else if (std.mem.eql(u8, arg, "--test-sine")) {
                sine_mode = true;
            } else if (std.mem.eql(u8, arg, "--headless")) {
                headless_mode = true;
            } else if (std.mem.eql(u8, arg, "--device")) {
                if (args.next()) |dev_arg| {
                    device_override = parseCardArg("--device", dev_arg);
                }
            } else if (std.mem.eql(u8, arg, "--midi")) {
                if (args.next()) |midi_arg| {
                    midi_override = parseCardArg("--midi", midi_arg);
                }
            } else if (std.mem.eql(u8, arg, "--sample-rate")) {
                if (args.next()) |sr_arg| {
                    sample_rate_override = std.fmt.parseInt(u32, sr_arg, 10) catch null;
                }
            } else if (std.mem.eql(u8, arg, "--buffer-size")) {
                if (args.next()) |size_arg| {
                    buffer_size_override = std.fmt.parseInt(u32, size_arg, 10) catch 0;
                }
            } else if (std.mem.eql(u8, arg, "--modulator-input")) {
                if (comptime build_options.enable_alsa) {
                    io.alsa_capture.wanted = true;
                    io.alsa.modulator_sink = &modulatorSink;
                }
            } else if (std.mem.eql(u8, arg, "--capture")) {
                capture_enabled = true;
            } else if (std.mem.eql(u8, arg, "--capture-minutes")) {
                if (args.next()) |minutes_arg| {
                    capture_limit_minutes = std.fmt.parseInt(u32, minutes_arg, 10) catch CAPTURE_DEFAULT_MINUTES;
                }
            } else if (std.mem.eql(u8, arg, "--instance")) {
                // Engines side by side (#536): their own lock, socket,
                // capture files and directory below /srv/ears.
                const name = args.next() orelse "";
                io.instance.current = io.instance.Instance.of(name) catch {
                    std.debug.print("--instance takes a name of letters, digits, _ and -, at most {d}\n", .{io.instance.NAME_MAX});
                    std.process.exit(2);
                };
            } else if (std.mem.eql(u8, arg, "--ws-port")) {
                if (args.next()) |port_arg| {
                    ws_port = std.fmt.parseInt(u16, port_arg, 10) catch 9090;
                }
            } else if (std.mem.eql(u8, arg, "--ui-ctl-port")) {
                if (args.next()) |port_arg| {
                    ui_ctl_port = std.fmt.parseInt(u16, port_arg, 10) catch {
                        std.debug.print("--ui-ctl-port takes a port number\n", .{});
                        std.process.exit(2);
                    };
                }
            } else if (std.mem.eql(u8, arg, "--ui-path")) {
                if (args.next()) |p| ui_path = p;
            } else if (std.mem.eql(u8, arg, "--ui-only")) {
                ui_only_mode = true;
            } else if (std.mem.eql(u8, arg, "--midi-forward")) {
                midi_forward_mode = true;
            } else if (std.mem.eql(u8, arg, "--ws-url")) {
                if (args.next()) |u| ws_url = u;
            } else if (std.mem.eql(u8, arg, "--x11-parent")) {
                if (args.next()) |x| x11_parent = std.fmt.parseInt(u64, x, 10) catch null;
            } else if (std.mem.eql(u8, arg, "--window-size")) {
                if (args.next()) |sz| if (io.x11_embed.parseSize(sz)) |size| {
                    window_width = size.width;
                    window_height = size.height;
                };
            } else if (std.mem.eql(u8, arg, "--ws-token-file")) {
                if (args.next()) |p| ws_token_file = p;
            } else if (std.mem.eql(u8, arg, "--ws-allow-origin")) {
                if (args.next()) |o| {
                    if (ws_allow_origin_count < MAX_WS_ALLOW_ORIGINS) {
                        ws_allow_origins[ws_allow_origin_count] = o;
                        ws_allow_origin_count += 1;
                    } else {
                        std.debug.print("--ws-allow-origin: at most {d}, {s} is left out\n", .{ MAX_WS_ALLOW_ORIGINS, o });
                    }
                }
            } else {
                // An option it does not know starts no engine: a mistyped one
                // started it, and without --instance that stopped the engine
                // already running (#125).
                std.debug.print("worldsynth: unknown option {s}\n\n", .{arg});
                printUsage();
                std.process.exit(2);
            }
        }
    }

    setInstancePaths();
    std.debug.print("WorldSynth starting...\n", .{});
    // After every option is read: a mistyped one stops before this (#599).
    if (io.instance.current.name()) |name| std.debug.print("Instance: {s} (records into {s}/{s})\n", .{ name, io.instance.EARS_ROOT, name });

    // Apply device/midi overrides before backend init
    if (device_override) |dev| {
        if (comptime build_options.enable_alsa) {
            io.alsa.AlsaClient.setPreferredCard(dev);
            std.debug.print("ALSA: device override → hw:{d}\n", .{dev});
        }
    }
    if (midi_override) |mid| {
        if (comptime build_options.enable_alsa) {
            io.alsa.AlsaClient.setPreferredMidiCard(mid);
            std.debug.print("ALSA: MIDI override → hw:{d}\n", .{mid});
        }
    }
    if (sample_rate_override) |sr| {
        if (comptime build_options.enable_alsa) {
            io.alsa.AlsaClient.setPreferredSampleRate(sr);
            std.debug.print("ALSA: sample-rate override → {d}Hz\n", .{sr});
        }
    }
    if (buffer_size_override) |frames| {
        if (std.mem.indexOfScalar(u32, &io.audio_period.SIZES, frames) == null) {
            std.debug.print("--buffer-size takes one of {any} frames; {d} is left out\n", .{ io.audio_period.SIZES, frames });
            buffer_size_override = null;
        } else if (comptime build_options.enable_alsa) {
            _ = io.alsa.AlsaClient.setPreferredPeriod(frames);
        }
    }

    // Signal handlers for graceful shutdown (SIGINT, SIGTERM)
    const act = std.posix.Sigaction{
        .handler = .{ .handler = sighandler },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    std.posix.sigaction(std.posix.SIG.INT, &act, null);
    std.posix.sigaction(std.posix.SIG.TERM, &act, null);

    // ── MIDI-Forward Mode: headless MIDI forwarder, no engine/audio/GTK ──
    // Reads local ALSA rawmidi, forwards raw binary via WebSocket to remote engine.
    // Usage: worldsynth --midi-forward --midi 3 --ws-url ws://ENGINE-HOST:9090
    if (midi_forward_mode) {
        const midi_card = midi_override orelse {
            std.debug.print("--midi-forward requires --midi <card>\n", .{});
            return;
        };
        const url_raw = ws_url orelse {
            std.debug.print("--midi-forward requires --ws-url ws://host:port\n", .{});
            return;
        };
        const stripped = if (std.mem.startsWith(u8, url_raw, "ws://"))
            url_raw["ws://".len..]
        else
            url_raw;
        const colon_pos = std.mem.indexOf(u8, stripped, ":");
        const ws_host = if (colon_pos) |cp| stripped[0..cp] else stripped;
        const ws_fwd_port: u16 = if (colon_pos) |cp|
            std.fmt.parseInt(u16, stripped[cp + 1 ..], 10) catch 9090
        else
            9090;

        std.debug.print("Mode: --midi-forward (MIDI card {d} → {s}:{d})\n", .{ midi_card, ws_host, ws_fwd_port });

        const fwd_token = wsTokenOf(ws_token_file, .read);
        var midi_fwd = io.midi_forward.MidiForwarder.init(
            midi_card,
            ws_host,
            ws_fwd_port,
            if (fwd_token) |*t| t else null,
            &running,
        ) catch |err| {
            std.debug.print("MIDI forward init failed: {}\n", .{err});
            return;
        };
        defer midi_fwd.deinit();

        // Run in main thread — blocks until SIGINT/SIGTERM
        midi_fwd.run();
        std.debug.print("\nMIDI forwarder stopped.\n", .{});
        return;
    }

    // ── Single-Instance Lock (engine mode only) ─────────────────────────
    // Prevents multiple engine processes from fighting over the audio device.
    // --ui-only is exempt (no audio, can run alongside engine).
    const lock_fd: ?std.posix.fd_t = if (!ui_only_mode) acquireEngineLock() else null;
    if (!ui_only_mode and lock_fd == null) return; // another instance is running
    defer if (lock_fd) |fd| releaseEngineLock(fd);

    // ── UI-Only Mode: GTK window only, no engine/audio ──────────────────
    // Client-server architecture: engine runs headless on the appliance,
    // GTK window runs on the client machine displaying the WebView UI.
    if (ui_only_mode) {
        if (comptime build_options.enable_webkit) {
            std.debug.print("Mode: --ui-only (GTK window only, no engine)\n", .{});
            var uri_buf: [4096]u8 = undefined;
            const uri = io.gtk_window.resolveUiUri(ui_path, &uri_buf) orelse {
                std.debug.print("No UI found. Specify --ui-path /path/to/dist\n", .{});
                return;
            };
            // The one flag the signal handler sets. The window had one of its own, which nobody set on SIGTERM: it
            // went on as if nothing had come.
            const gtk_running = &running;
            // The engine's token, kept on this machine too (start-ui.sh
            // fetches it from the engine's host): the engine lets in only
            // who brings it (#536).
            // A plugin hands its window the token of its instance by the
            // environment (#524); else the file.
            const ui_token = tokenFromEnv() orelse wsTokenOf(ws_token_file, .read);
            const ui_token_slice: ?[]const u8 = if (ui_token) |*t| t else null;

            // ── MIDI Forwarding (--midi N + --ws-url ws://host:port) ────────
            // Opens local ALSA rawmidi, forwards MIDI events via WebSocket
            // to the remote engine. TCP_NODELAY for sub-ms latency.
            var midi_fwd: ?io.midi_forward.MidiForwarder = null;
            var midi_thread: ?std.Thread = null;
            if (midi_override != null and ws_url != null) {
                // Parse ws://host:port
                const url_raw = ws_url.?;
                const stripped = if (std.mem.startsWith(u8, url_raw, "ws://"))
                    url_raw["ws://".len..]
                else
                    url_raw;
                const colon_pos = std.mem.indexOf(u8, stripped, ":");
                const ws_host = if (colon_pos) |cp| stripped[0..cp] else stripped;
                const ws_fwd_port: u16 = if (colon_pos) |cp|
                    std.fmt.parseInt(u16, stripped[cp + 1 ..], 10) catch 9090
                else
                    9090;

                if (io.midi_forward.MidiForwarder.init(
                    midi_override.?,
                    ws_host,
                    ws_fwd_port,
                    ui_token_slice,
                    gtk_running,
                )) |fwd| {
                    midi_fwd = fwd;
                    if (std.Thread.spawn(.{}, struct {
                        fn run(f: *io.midi_forward.MidiForwarder) void {
                            f.run();
                        }
                    }.run, .{&midi_fwd.?})) |thread| {
                        midi_thread = thread;
                    } else |err| {
                        std.debug.print("MIDI forward thread spawn failed: {}\n", .{err});
                        midi_fwd.?.deinit();
                        midi_fwd = null;
                    }
                } else |err| {
                    std.debug.print("MIDI forward init failed (continuing without MIDI): {}\n", .{err});
                }
            }

            // The page asks its own control server for pictures: it has to know the port.
            if (x11_parent == null) io.gtk_window.ui_ctl_port = ui_ctl_port;
            var gtk_win = io.gtk_window.GtkStandaloneWindow.initShown(uri, gtk_running, ws_url, ui_token_slice, x11_parent == null) catch |err| {
                std.debug.print("GTK init failed: {}\n", .{err});
                gtk_running.store(false, .release);
                if (midi_thread) |t| t.join();
                if (midi_fwd) |*mf| mf.deinit();
                return;
            };

            // A plugin's window: into the host's window, controlled by the
            // plugin's lines on stdin. It has no control server of its own:
            // several instances (and a standalone) would want the one port.
            if (x11_parent) |parent| {
                gtk_win.embed(parent, window_width, window_height);
                gtk_win.run();
                gtk_running.store(false, .release);
                if (midi_thread) |t| t.join();
                if (midi_fwd) |*mf| mf.deinit();
                return;
            }

            // The window's control server (native screenshots), on its own port.
            var ui_ctl_app = io.ui_control_server.UiControlApp{ .running = gtk_running, .ws_url = ws_url orelse "", .token = if (ui_token) |*t| t else null };
            var ui_ctl_server = io.ui_control_server.UiControlServer.init(
                std.heap.page_allocator,
                &ui_ctl_app,
                ui_ctl_port,
            ) catch |err| {
                std.debug.print("UI control server: {}. This window takes no native screenshots.\n", .{err});
                gtk_win.run();
                gtk_running.store(false, .release);
                if (midi_thread) |t| t.join();
                if (midi_fwd) |*mf| mf.deinit();
                return;
            };
            ui_ctl_server.startInThread() catch |err| {
                // Taken by another window: its pictures would come back for
                // this one. Said plainly, the window goes on without it.
                std.debug.print(
                    "UI control port {d} is not free ({}): another UI window holds it, and this window takes no native screenshots. Start it with --ui-ctl-port <port> or WORLDSYNTH_UI_CTL_PORT.\n",
                    .{ ui_ctl_port, err },
                );
            };

            gtk_win.run();

            // Shutdown: stop MIDI thread, control server, cleanup
            gtk_running.store(false, .release);
            ui_ctl_server.deinit();
            if (midi_thread) |t| t.join();
            if (midi_fwd) |*mf| mf.deinit();

            std.debug.print("\nGTK window closed.\n", .{});
            return;
        } else {
            std.debug.print("--ui-only requires WebKitGTK support (enable_webkit build option)\n", .{});
            return;
        }
    }

    if (headless_mode) {
        std.debug.print("Mode: --headless (no display required, ALSA preferred)\n", .{});
    }

    // Audio backend detection (headless: ALSA first, normal: PipeWire first)
    var backend = io.audio_backend.AudioBackend.detect_and_init(audioCallback, readerMidiCallback, headless_mode) catch |err| {
        std.debug.print("Audio backend init failed: {}\n", .{err});
        // An engine without audio is a failed start, not a finished run:
        // it ended with 0, and a script took it for one (#538).
        std.process.exit(1);
    };

    const sample_rate = backend.get_sample_rate();

    switch (backend) {
        .pipewire => std.debug.print("Backend: PipeWire @ {d}Hz\n", .{sample_rate}),
        .jack => |*jack| {
            // Before it starts: its messages come on the audio thread.
            if (comptime build_options.enable_jack) jack.midi_fn = jackMidiCallback;
            std.debug.print("Backend: JACK @ {d}Hz\n", .{sample_rate});
        },
        .alsa => std.debug.print("Backend: ALSA hw: mmap @ {d}Hz\n", .{sample_rate}),
    }
    if (buffer_size_override) |frames| {
        std.debug.print("{s}: a buffer of {d} frames {s}\n", .{ @tagName(backend), frames, if (backend.begin_with(frames)) "is asked for" else "was refused" });
    }
    // The modulator input (#451) is read beside the ALSA playback only.
    if (comptime build_options.enable_alsa) {
        if (io.alsa_capture.wanted and backend != .alsa) {
            std.debug.print("modulator input: --modulator-input needs the ALSA backend (--device CARD); this engine runs on {s}, the vocoders hear no input (a file over audio_in_file still works)\n", .{@tagName(backend)});
        }
    }

    // Engine creation (heap alloc here only, never in audio thread)
    const eng = Engine.create(std.heap.page_allocator, @floatFromInt(sample_rate)) catch |err| {
        std.debug.print("Engine init failed: {}\n", .{err});
        backend.stop();
        return;
    };

    // Build everything and make every page resident now: the audio thread
    // must neither compute start states nor take page faults.
    eng.prepare_realtime();
    // The engine stays in memory whatever the backend (#537, H6). ALSA locks
    // all memory again in its audio thread; JACK and PipeWire did nothing.
    if (!io.rt.lockCurrentMemory()) std.debug.print("RT: mlockall(MCL_CURRENT) failed; the engine may be paged out (raise RLIMIT_MEMLOCK)\n", .{});

    // The standalone starts with the init patch, the defaults of param.zig,
    // as the INIT button and the plugin do: one init sound. It set a saw
    // through an open filter over them here, and INIT then gave another.

    // Publish engine + backend to RT callbacks / signal handler BEFORE start
    global_engine = eng;
    global_backend = &backend;

    if (sine_mode) {
        test_sine_mode.store(true, .release);
        std.debug.print("Mode: --test-sine (pure 440Hz sine, engine BYPASSED — tests ALSA output path)\n", .{});
    }
    if (test_midi_mode) {
        std.debug.print("Mode: --test-midi (software MIDI, no keyboard/USB)\n", .{});
    } else if (test_single_mode) {
        std.debug.print("Mode: --test-single (single C4 note for 5s)\n", .{});
    }
    if (capture_enabled) {
        if (capture_limit_minutes == 0) {
            std.debug.print("Mode: --capture (live WAV recording to /tmp/worldsynth-live.wav, no limit)\n", .{});
        } else {
            std.debug.print("Mode: --capture (live WAV recording to /tmp/worldsynth-live.wav, first {d} min)\n", .{capture_limit_minutes});
        }
    }
    std.debug.print("WorldSynth active. Press Ctrl+C to quit.\n", .{});

    // Start control socket server (WP-135)
    var ctl_server: ?io.ctl_socket.CtlServer = io.ctl_socket.CtlServer.init(
        &eng.param_state,
        .{
            .peak_l = &mon_peak_l,
            .peak_r = &mon_peak_r,
            .rms = &mon_rms_val,
            .dc_offset = &mon_dc_offset,
            .voices = &mon_voices,
            .cb_last_ns = &mon_cb_last_ns,
            .xrun_count = &mon_xrun_count,
            .true_peak = &mon_true_peak,
            .clip_count = &mon_clip_count,
            .stereo_correlation = &mon_stereo_corr,
            .stereo_width = &mon_stereo_width,
        },
        socket_path.get(),
    ) catch |err| blk: {
        std.debug.print("Control socket init failed: {} (synth-ctl unavailable)\n", .{err});
        break :blk null;
    };
    if (ctl_server) |*cs| {
        cs.start() catch |err| {
            std.debug.print("Control socket start failed: {}\n", .{err});
            cs.deinit();
            ctl_server = null;
        };
    }
    if (ctl_server != null) std.debug.print("Control socket: {s}\n", .{socket_path.get()});

    // Start WebSocket server (karlseguin/websocket.zig)
    // Output latency: frames queued in front of the converter / sample rate.
    const period_size = backend.get_period_size();
    const latency_frames = backend.get_output_latency_frames();
    const audio_period_us_init: u32 = @intCast(@as(u64, latency_frames) * 1_000_000 / @as(u64, sample_rate));
    var audio_period_us_val = std.atomic.Value(u32).init(audio_period_us_init);
    std.debug.print("Audio latency: period {d}, queued {d} frames / {d}Hz = {d}us ({d:.1}ms)\n", .{ period_size, latency_frames, sample_rate, audio_period_us_init, @as(f64, @floatFromInt(audio_period_us_init)) / 1000.0 });

    // The period in frames, for engine_info (#538).
    var audio_period_frames_val = std.atomic.Value(u32).init(period_size);

    // The backend keeps both as they change.
    backend.show_period(.{ .frames = &audio_period_frames_val, .latency_us = &audio_period_us_val });

    // The engine's WebSocket token (#536), made on the first start.
    const engine_ws_token: ?io.ws_auth.Token = if (ws_port != 0) wsTokenOf(ws_token_file, .create) else null;
    var ws_app: if (build_options.enable_websocket) io.ws_server.WsApp else void = if (comptime build_options.enable_websocket) io.ws_server.WsApp.init(
        &eng.param_state,
        &eng.midi_learn,
        .{
            .peak_l = &mon_peak_l,
            .peak_r = &mon_peak_r,
            .rms = &mon_rms_val,
            .level_l = &mon_level_l,
            .level_r = &mon_level_r,
            .dc_offset = &mon_dc_offset,
            .voices = &mon_voices,
            .cb_last_ns = &mon_cb_last_ns,
            .xrun_count = &mon_xrun_count,
            .true_peak = &mon_true_peak,
            .clip_count = &mon_clip_count,
            .stereo_correlation = &mon_stereo_corr,
            .stereo_width = &mon_stereo_width,
        },
        &injectMidi,
        &ws_waveform_buf,
        &ws_fft_buf,
        &ws_metering_seq,
        &ws_active_notes,
        &audio_period_us_val,
        &eng.voice_manager.last_cc_num,
        &eng.voice_manager.last_cc_val,
        &eng.voice_manager.last_cc_channel,
        &eng.voice_manager.last_cc_seq,
    ) else {};

    if (comptime build_options.enable_websocket) {
        ws_app.token = if (engine_ws_token) |*t| t else null;
        ws_app.allowed_origins = ws_allow_origins[0..ws_allow_origin_count];
        ws_app.sample_rate = sample_rate;
        ws_app.audio_period_frames = &audio_period_frames_val;
        ws_app.period_control = backend.period_control();
    }
    var ws_srv: ?if (build_options.enable_websocket) io.ws_server.WsServer else void = if (comptime build_options.enable_websocket) blk: {
        if (ws_port == 0) {
            std.debug.print("WebSocket server disabled (--ws-port 0)\n", .{});
            break :blk null;
        }
        if (engine_ws_token == null) {
            // Without a token the server would be open to the LAN: it does not start.
            std.debug.print("WebSocket server not started: no token (see above)\n", .{});
            break :blk null;
        }
        const srv = io.ws_server.WsServer.init(std.heap.page_allocator, &ws_app, ws_port) catch |err| {
            std.debug.print("WebSocket server init failed: {} (UI bridge unavailable)\n", .{err});
            break :blk null;
        };
        break :blk srv;
    } else null;
    // Started where it stays: the library's threads keep a pointer to the
    // server. Started in the block's local and copied out, stop() ran on the
    // copy while the threads watched the local (the hang WsServer.stop
    // works around).
    if (comptime build_options.enable_websocket) {
        if (ws_srv) |*srv| {
            if (srv.start()) |_| {
                std.debug.print("WebSocket server: ws://0.0.0.0:{d}\n", .{ws_port});
            } else |err| {
                std.debug.print("WebSocket server start failed: {}\n", .{err});
                srv.deinit();
                ws_srv = null;
            }
        }
    }

    // WP-193: Scene-Worker starten mit Notifier fuer WS-Push-Events (scene_state + param_values).
    // ws_app wird auch fuer scene_save/scene_recall Commands benoetigt (scene_manager-Pointer).
    if (comptime build_options.enable_websocket) {
        ws_app.set_scene_managers(eng.layer_scene_managers());
        ws_app.set_inject_midi_at_ns(injectMidiStamped);
        ws_app.set_inject_midi_plan(injectMidiPlanned);
        ws_app.set_mod_shapes(&eng.mod_shapes, &eng.mseg_shown);
        ws_app.set_tuning(&eng.tuning.store);
        ws_app.set_seq_patterns(&eng.seq_patterns, &eng.seq_shown);
        ws_app.set_layer_states(eng.layer_states());
        ws_app.set_recorder_phase(&eng.rec_phase_shown);
        ws_app.set_layer_recorder_phases(.{ eng.rec_phase_of(1), eng.rec_phase_of(2), eng.rec_phase_of(3) });
        ws_app.set_tempo_shown(&eng.tempo_shown);
        ws_app.set_osc_scope(eng.osc_scope);
        ws_app.set_presets(openPresetLibrary(eng));
        ws_app.midi_map_path = loadMidiMap(&eng.midi_learn);
        ws_app.block_frames = &mon_n_frames;
        ws_app.render_ns = &mon_render_ns;
        ws_app.block_max_ns = &mon_cb_max_ns;
        ws_app.grain_scope = &eng.grain_scope;
        ws_app.input_pitch = &eng.input_pitch;
        // The MIDI clock's two switches as they were left, and the thread
        // that sends one, at the engine's tempo, while its switch is on.
        {
            var clock_path_buf: [std.fs.max_path_bytes]u8 = undefined;
            if (io.ws_clock.default_path(&clock_path_buf)) |path| io.ws_clock.restore(.{}, path);
        }
        if (comptime build_options.enable_alsa) {
            clock_sender = .{ .port = io.alsa.clock_port, .tempo = &eng.tempo_shown };
            clock_sender.?.start();
        }
        ws_app.clock = .{ .port_open = if (clock_sender) |*s| &s.port_open else null };
        ws_app.audio_in = &eng.audio_in;
        ws_app.binary_written = binaryWritten();
        ws_app.sample_loader = io.ws_samples.Loader.of(eng);
        // What the audio thread reports goes to the clients and the log.
        eng.error_queue = &audio_errors;
        ws_app.audio_errors = &audio_errors;
        if (comptime build_options.enable_alsa) ws_app.device_xruns = &io.alsa.AlsaClient.device_xruns;
        const notifier = io.ws_server.make_notifier(&ws_app);
        eng.start_scene_workers(notifier) catch |err| {
            std.debug.print("Scene-Worker start failed: {} (Morph-Scenes deaktiviert)\n", .{err});
        };
    } else {
        eng.start_scene_workers(.{}) catch |err| {
            std.debug.print("Scene-Worker start failed: {} (Morph-Scenes deaktiviert)\n", .{err});
        };
    }

    // Spawn monitor thread (works for both JACK and PipeWire)
    const mon_thread = std.Thread.spawn(.{ .stack_size = io.rt.WORKER_STACK_SIZE }, monitorThread, .{sample_rate}) catch |err| {
        std.debug.print("Monitor thread failed: {}\n", .{err});
        return;
    };

    // Spawn test thread if requested (before start — PipeWire blocks in start())
    var test_thread: ?std.Thread = null;
    if (test_midi_mode) {
        test_thread = std.Thread.spawn(.{}, testMidiThread, .{}) catch null;
    } else if (test_single_mode) {
        test_thread = std.Thread.spawn(.{}, testSingleThread, .{}) catch null;
    }

    // ── GUI Mode: GTK window on main thread, audio on background thread ──
    const gui_active = gui_block: {
        if (comptime build_options.enable_webkit) {
            if (!headless_mode) {
                // Resolve UI path: CLI flag → exe-relative dist/
                var uri_buf: [4096]u8 = undefined;
                const uri = io.gtk_window.resolveUiUri(ui_path, &uri_buf);
                if (uri) |u| {
                    var gtk_win = io.gtk_window.GtkStandaloneWindow.init(u, &running, ws_url, if (engine_ws_token) |*t| t else null) catch |err| {
                        std.debug.print("GTK init failed: {} (falling back to headless)\n", .{err});
                        break :gui_block false;
                    };

                    // WP-193: Scene-Kontext fuer script-message-received::sceneCommand
                    io.gtk_window.setLayerSceneContext(eng.layer_scene_managers(), eng.layer_states());

                    // WP-193: Transport-Switch fuer WebKit-Push (opt-in via WORLDSYNTH_TRANSPORT=webkit).
                    // Standalone-Default bleibt WS-Notifier (bereits oben gestartet).
                    // Opt-In stoppt Worker + restart mit WebKit-Notifier (Host→UI via evaluate_javascript).
                    switchToWebkitTransportIfRequested(eng);

                    // Spawn audio in background thread (PipeWire blocks, ALSA blocks)
                    const audio_thread = std.Thread.spawn(.{}, audioThreadFn, .{ &backend, &running }) catch |err| {
                        std.debug.print("Audio thread spawn failed: {}\n", .{err});
                        break :gui_block false;
                    };

                    // GTK main loop — blocks until window close or SIGINT
                    gtk_win.run();

                    // Window closed → signal shutdown
                    running.store(false, .release);
                    if (global_backend) |b| b.quit();
                    audio_thread.join();
                    break :gui_block true;
                } else {
                    std.debug.print("No UI found. Use --ui-path or --headless.\n", .{});
                    break :gui_block false;
                }
            }
        }
        break :gui_block false;
    };

    // ── Headless Mode: audio on main thread (existing behavior) ──
    if (!gui_active) {
        // PipeWire: start() blocks in pw_main_loop_run until quit() is called.
        // JACK: start() returns immediately — spin-wait on running flag.
        backend.start() catch |err| {
            std.debug.print("Audio backend start failed: {}\n", .{err});
            running.store(false, .release);
            mon_thread.join();
            global_backend = null;
            global_engine = null;
            eng.destroy(std.heap.page_allocator);
            backend.stop();
            return;
        };

        // JACK/ALSA: wait for shutdown signal (PipeWire already exited via quit())
        switch (backend) {
            .jack, .alsa => {
                // Brief pause to let audio thread complete RT setup, then print diagnostics
                std.Thread.sleep(200 * std.time.ns_per_ms);
                if (build_options.enable_alsa) {
                    switch (backend) {
                        .alsa => |*a| io.rt.printDiagnostics(&a.rt_diag),
                        else => {},
                    }
                }
                while (running.load(.acquire)) {
                    std.Thread.sleep(100 * std.time.ns_per_ms);
                }
            },
            .pipewire => {},
        }
    }

    std.debug.print("\nShutting down...\n", .{});

    // Signal threads to stop and join
    running.store(false, .release);
    mon_thread.join();
    if (test_thread) |t| t.join();

    // Stop the WebSocket server before the backend: it asks it for buffer
    // sizes (period_control).
    if (comptime build_options.enable_websocket) {
        if (ws_srv) |*srv| {
            srv.deinit();
        }
        // Its measurements end, before what they tell of is gone.
        if (ws_app.presets) |library| library.deinit();
    }

    // Stop control socket
    if (ctl_server) |*cs| {
        cs.stop();
        cs.deinit();
    }

    // The clock that is sent ends with Stop; its thread reads the engine's tempo.
    if (clock_sender) |*s| s.stop();

    // Cleanup: stop backend first, then release engine
    global_backend = null;
    backend.stop();
    global_engine = null;
    eng.destroy(std.heap.page_allocator);
}

test {
    _ = engine.tables;
    _ = engine.tables_approx;
    _ = engine.param;
    _ = engine.param_smooth;
    _ = engine.undo;
    _ = engine.quality_governor;
    _ = engine.microtuning;
    _ = engine.master_eq;
    _ = engine.bench;
    _ = engine.engine_core;
    _ = engine.optimal_transport;
    _ = engine.voice_freeze;
    _ = engine.wavetable_builder;
    _ = engine.driven_offset;
    _ = engine.filter_two;
    _ = engine.genome;
    _ = engine.mod_recorder;
    _ = engine.preset_migration;
    _ = engine.scenes;
    _ = engine.grain_scope;
    _ = engine.morph_space;
    _ = engine.randomize;
    _ = engine.voice_mod;
    _ = engine.mono;
    _ = engine.mpe;
    _ = io.build_info;
    _ = io.jack;
    _ = io.pipewire;
    _ = io.alsa;
    _ = io.rt;
    _ = io.onnx_runtime;
    _ = io.cuda;
    _ = io.tensorrt;
    _ = io.audio_backend;
    _ = io.audio_period;
    _ = dsp.voice;
    _ = dsp.drift;
    _ = dsp.comb_filter;
    _ = dsp.oscillator;
    _ = dsp.mip_tables;
    _ = dsp.unison_edges;
    _ = dsp.osc_sine_noise;
    _ = dsp.noise_track;
    _ = dsp.filter;
    _ = dsp.formant_filter;
    _ = dsp.phaser_filter;
    _ = dsp.diode_filter;
    _ = dsp.ladder;
    _ = dsp.waveshaper;
    _ = dsp.envelope;
    _ = dsp.mod_envelope;
    _ = dsp.filter_track;
    _ = dsp.voice_manager;
    _ = dsp.mod_matrix;
    _ = dsp.lfo;
    _ = dsp.mseg;
    _ = dsp.chaos;
    _ = dsp.engines.formant_engine;
    _ = dsp.engines.fm_engine;
    _ = dsp.engines.neural;
    _ = dsp.engines.spectral;
    _ = dsp.engines.spectral_mask;
    _ = dsp.engines.physical;
    _ = dsp.engines.sampler;
    _ = dsp.engines.wavetable;
    _ = dsp.engines.granular;
    _ = dsp.engines.phase_distortion;
    _ = dsp.engines.engine_interface;
    _ = dsp.effects.eq;
    _ = dsp.effects.reverb_fdn;
    _ = dsp.effects.delay;
    _ = dsp.effects.reverb_conv;
    _ = dsp.effects.chorus;
    _ = dsp.effects.distortion;
    _ = dsp.effects.output_stage;
    _ = dsp.effects.formant;
    _ = dsp.effects.stereo;
    _ = dsp.effects.phaser;
    _ = dsp.effects.vocoder_classic;
    _ = dsp.effects.vocoder_clear;
    _ = dsp.effects.fx_chain;
    _ = dsp.utilities.dc_blocker;
    _ = dsp.utilities.dc_block;
    _ = dsp.utilities.k_weighting;
    _ = dsp.utilities.glide;
    _ = dsp.utilities.halfband;
    _ = dsp.utilities.spectrum;
    _ = dsp.utilities.oversampling;
    _ = dsp.sub_harmonics;
    _ = dsp.env_follower;
    _ = dsp.pitch_follower;
    _ = dsp.arpeggiator;
    _ = dsp.sequencer;
    _ = dsp.chord_memory;
    _ = dsp.blep;
    _ = dsp.warp;
    _ = dsp.unison;
    _ = io.osc;
    _ = io.midi_learn;
    _ = io.meter_feed;
    _ = io.stereo_meter;
    _ = io.window_io;
    _ = io.plugin_window;
    _ = io.ui_control_server;
    _ = io.ui_control_client;
    _ = io.x11_embed;
    _ = io.midi;
    _ = io.midi_clock;
    _ = io.ws_clock;
    _ = io.ableton_link;
    _ = io.triple_buffer;
    _ = io.ws_shapes;
    _ = io.page_uri;
    _ = io.ctl_socket;
    _ = io.ws_auth;
    _ = io.instance;
    _ = io.midi_timing;
    _ = io.io_uring;
    _ = io.flatbuf;
    _ = io.cas;
    _ = io.clap_plugin;
    _ = io.clap_ports;
    _ = io.clap_params;
    _ = io.clap_process;
    _ = io.clap_state;
    _ = io.host_load;
    _ = io.clap_latency;
    _ = io.clap_multi_out;
    _ = io.clap_note_mod;
    _ = io.clap_note_end;
    _ = io.clap_gui;
    _ = io.preset_io;
    _ = io.preset_library;
    _ = io.midi_map_file;
    // WP-193: Test-Discovery für ws_server (conditional-@import erfordert explizite Referenz)
    if (comptime build_options.enable_websocket) _ = io.ws_server;
    // WP-193: webkit_bridge hat eigene Tests + conditional auf enable_webkit
    if (comptime build_options.enable_webkit) _ = @import("io/webkit_bridge.zig");
    _ = platform.ring_buffer;
    _ = platform.midi_inbox;
    _ = platform.cpu_features;
    _ = platform.barrier;
    _ = platform.thread_pool;
    _ = platform.clap_thread_pool;
    _ = platform.hw_detect;
    _ = platform.logging;
    _ = platform.error_queue;
    _ = platform.zero_pages;
}

const displaySpectrum = io.meter_feed.displaySpectrum;

test "main: a captured wave is written at the engine's rate, 44.1 and 96 kHz as well [serial]" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = try tmp.dir.realpath(".", &dir_buf);
    var path_buf: [std.fs.max_path_bytes + 16]u8 = undefined;
    const path = try std.fmt.bufPrintZ(&path_buf, "{s}/cap.wav", .{dir});
    const eng = try std.testing.allocator.create(EngineModule.Engine);
    defer std.testing.allocator.destroy(eng);
    const kept = global_engine;
    defer global_engine = kept;
    for ([_]f32{ 44_100.0, 48_000.0, 96_000.0 }) |rate| {
        eng.sample_rate = rate;
        global_engine = eng;
        const silence = [_]f32{0.0} ** 8;
        writeWav(path.ptr, &silence, &silence, silence.len, waveCapRate());
        var file_buf: [44 + 8 * 2 * 4 + 1]u8 = undefined;
        const wav = try tmp.dir.readFile("cap.wav", &file_buf);
        try std.testing.expectEqual(@as(usize, 44 + 8 * 2 * 4), wav.len);
        // The rate, and the bytes a second: two channels of four bytes.
        const want: u32 = @intFromFloat(rate);
        try std.testing.expectEqual(want, std.mem.readInt(u32, wav[24..28], .little));
        try std.testing.expectEqual(want * 8, std.mem.readInt(u32, wav[28..32], .little));
    }
}

test "main: a period's time counts as late only past the period it has, and keeps the longest [serial]" {
    const kept = .{ mon_xrun_count.load(.monotonic), mon_cb_last_ns.load(.monotonic), mon_cb_sum_ns.load(.monotonic), mon_cb_max_ns.load(.monotonic) };
    defer {
        mon_xrun_count.store(kept[0], .monotonic);
        mon_cb_last_ns.store(kept[1], .monotonic);
        mon_cb_sum_ns.store(kept[2], .monotonic);
        mon_cb_max_ns.store(kept[3], .monotonic);
    }
    mon_cb_max_ns.store(0, .monotonic);
    // The period of 128 frames at 48 kHz lasts 2 666 666 ns: a period of
    // 2 666 666 ns is on time, one more is late; the longest stays.
    const late_before = mon_xrun_count.load(.monotonic);
    const sum_before = mon_cb_sum_ns.load(.monotonic);
    record_period(2_666_666, 128, 128, 48_000);
    try std.testing.expectEqual(late_before, mon_xrun_count.load(.monotonic));
    try std.testing.expectEqual(@as(u64, 2_666_666), mon_cb_last_ns.load(.acquire));
    record_period(2_666_667, 128, 128, 48_000);
    try std.testing.expectEqual(late_before + 1, mon_xrun_count.load(.monotonic));
    record_period(1_000, 128, 128, 48_000);
    try std.testing.expectEqual(@as(u64, 2_666_667), mon_cb_max_ns.load(.monotonic));
    try std.testing.expectEqual(sum_before + 2_666_666 + 2_666_667 + 1_000, mon_cb_sum_ns.load(.monotonic));
}

test "main: a wake that catches up two periods shows the load of one, and is late only past both [serial]" {
    const kept = .{ mon_xrun_count.load(.monotonic), mon_cb_last_ns.load(.monotonic), mon_cb_sum_ns.load(.monotonic), mon_cb_max_ns.load(.monotonic) };
    defer {
        mon_xrun_count.store(kept[0], .monotonic);
        mon_cb_last_ns.store(kept[1], .monotonic);
        mon_cb_sum_ns.store(kept[2], .monotonic);
        mon_cb_max_ns.store(kept[3], .monotonic);
    }
    mon_cb_max_ns.store(0, .monotonic);
    // Two periods of 128 frames at 48 kHz have 5 333 333 ns. In 3 ms each
    // took 1.5 ms: 56 % of its 2 666 666 ns, not 112 %.
    record_period(3_000_000, 256, 128, 48_000);
    try std.testing.expectEqual(@as(u64, 1_500_000), mon_cb_last_ns.load(.monotonic));
    try std.testing.expectEqual(@as(u64, 1_500_000), mon_cb_max_ns.load(.monotonic));
    try std.testing.expectEqual(kept[0], mon_xrun_count.load(.monotonic));
    try std.testing.expectEqual(kept[2] + 3_000_000, mon_cb_sum_ns.load(.monotonic));
    record_period(5_333_334, 256, 128, 48_000);
    try std.testing.expectEqual(kept[0] + 1, mon_xrun_count.load(.monotonic));
}

test "main: a period is late by the rate the device runs at, not by 48 kHz [serial]" {
    const kept = .{ mon_xrun_count.load(.monotonic), mon_cb_last_ns.load(.monotonic), mon_cb_sum_ns.load(.monotonic), mon_cb_max_ns.load(.monotonic) };
    defer {
        mon_xrun_count.store(kept[0], .monotonic);
        mon_cb_last_ns.store(kept[1], .monotonic);
        mon_cb_sum_ns.store(kept[2], .monotonic);
        mon_cb_max_ns.store(kept[3], .monotonic);
    }
    // 128 frames last 2902 us at 44.1 kHz, 2666 at 48 and 1333 at 96. A
    // microsecond under that is in time, one over it is late.
    const Case = struct { rate: u64, lasts_ns: u64 };
    for ([_]Case{ .{ .rate = 44_100, .lasts_ns = 2_902_494 }, .{ .rate = 48_000, .lasts_ns = 2_666_666 }, .{ .rate = 96_000, .lasts_ns = 1_333_333 } }) |case| {
        const before = mon_xrun_count.load(.monotonic);
        record_period(case.lasts_ns - 1000, 128, 128, case.rate);
        try std.testing.expectEqual(before, mon_xrun_count.load(.monotonic));
        record_period(case.lasts_ns + 1000, 128, 128, case.rate);
        try std.testing.expectEqual(before + 1, mon_xrun_count.load(.monotonic));
    }
}

test "the spectrum of the UI reads a sine at its amplitude (#539)" {
    // A sine on bin 64 (64 * fs / 1024), at full scale and at -6 dB.
    for ([_]f32{ 1.0, 0.5 }) |amplitude| {
        var samples: [1024]f32 = undefined;
        for (&samples, 0..) |*x, i| {
            const phase = 2.0 * std.math.pi * 64.0 * @as(f32, @floatFromInt(i)) / 1024.0;
            x.* = amplitude * @sin(phase);
        }
        var bins: [512]f32 = undefined;
        displaySpectrum(&samples, &bins);
        try std.testing.expectApproxEqAbs(amplitude, bins[64], amplitude * 0.01);
        // The window spreads it over the next bins at half, nothing further.
        try std.testing.expectApproxEqAbs(amplitude / 2.0, bins[63], amplitude * 0.01);
        try std.testing.expect(bins[60] < amplitude * 1e-3);
    }
}

test "live capture is limited by default and unlimited on request" {
    try std.testing.expectEqual(@as(u64, 10 * 60 * 48_000), liveCaptureFrameLimit(CAPTURE_DEFAULT_MINUTES, 48_000));
    try std.testing.expectEqual(@as(u64, 60 * 44_100), liveCaptureFrameLimit(1, 44_100));
    try std.testing.expectEqual(@as(u64, std.math.maxInt(u64)), liveCaptureFrameLimit(0, 48_000));
}
