const std = @import("std");
const builtin = @import("builtin");
const clap_note_end = @import("clap_note_end.zig");
const clap_plugin = @import("clap_plugin.zig");
const clap_latency = @import("clap_latency.zig");
const clap_multi_out = @import("clap_multi_out.zig");
const clap_note_mod = @import("clap_note_mod.zig");
const clap_params = @import("clap_params.zig");
const param = @import("../engine/param.zig");
const Engine = @import("../engine/engine.zig").Engine;
const BLOCK_SIZE = @import("../engine/engine.zig").BLOCK_SIZE;

// ── CLAP Process + Event Handling (WP-082) ───────────────────────
// Sample-accurate sub-block splitting. Audio block is split at the offsets
// of the events that need their sample (notes, note expressions, MIDI) and
// each is applied there. Parameter values, modulation, gestures and the
// transport do not split it (#537): the engine smooths a value over
// milliseconds, and every split cost a whole pass of the engine (about
// 430 ns); they are applied where the part of the block they fall in begins.
// ZERO heap in the process callback.

// ── Process Status ──────────────────────────────────────────────

pub const CLAP_PROCESS_ERROR: i32 = 0;
pub const CLAP_PROCESS_CONTINUE: i32 = 1;
pub const CLAP_PROCESS_CONTINUE_IF_NOT_QUIET: i32 = 2;
pub const CLAP_PROCESS_SLEEP: i32 = 4;

// ── Event Constants ─────────────────────────────────────────────

pub const CLAP_CORE_EVENT_SPACE_ID: u16 = 0;
pub const CLAP_EVENT_NOTE_ON: u16 = 0;
pub const CLAP_EVENT_NOTE_OFF: u16 = 1;
pub const CLAP_EVENT_NOTE_CHOKE: u16 = 2;
pub const CLAP_EVENT_NOTE_END: u16 = 3;
pub const CLAP_EVENT_PARAM_VALUE: u16 = 5;
pub const CLAP_EVENT_PARAM_MOD: u16 = 6;
pub const CLAP_EVENT_PARAM_GESTURE_BEGIN: u16 = 7;
pub const CLAP_EVENT_PARAM_GESTURE_END: u16 = 8;
pub const CLAP_EVENT_TRANSPORT: u16 = 9;
pub const CLAP_EVENT_MIDI: u16 = 10;

/// Flags of clap_event_transport_t.
pub const CLAP_TRANSPORT_HAS_TEMPO: u32 = 1 << 0;
pub const CLAP_TRANSPORT_HAS_BEATS_TIMELINE: u32 = 1 << 1;
pub const CLAP_TRANSPORT_IS_PLAYING: u32 = 1 << 4;

// ── Event C-Types (extern, CLAP 1.2.7 ABI) ─────────────────────

pub const clap_event_header_t = extern struct {
    size: u32,
    time: u32,
    space_id: u16,
    type: u16,
    flags: u32,
};

/// What the host's transport says: with every block (`clap_process_t.transport`,
/// for its first sample) and as an event where it changes within one.
/// Positions are fixed point (1 << 31 a beat or a second).
pub const clap_event_transport_t = extern struct {
    header: clap_event_header_t,
    flags: u32,
    song_pos_beats: i64,
    song_pos_seconds: i64,
    tempo: f64, // beats a minute
    tempo_inc: f64,
    loop_start_beats: i64,
    loop_end_beats: i64,
    loop_start_seconds: i64,
    loop_end_seconds: i64,
    bar_start: i64,
    bar_number: i32,
    tsig_num: u16,
    tsig_denom: u16,
};

pub const clap_event_note_t = extern struct {
    header: clap_event_header_t,
    note_id: i32,
    port_index: i16,
    channel: i16,
    key: i16,
    velocity: f64,
};

pub const clap_event_param_value_t = extern struct {
    header: clap_event_header_t,
    param_id: u32,
    cookie: ?*anyopaque,
    note_id: i32,
    port_index: i16,
    channel: i16,
    key: i16,
    value: f64,
};

pub const clap_event_midi_t = extern struct {
    header: clap_event_header_t,
    port_index: u16,
    data: [3]u8,
};

// ── Input/Output Event Lists ────────────────────────────────────

pub const clap_input_events_t = extern struct {
    ctx: ?*anyopaque,
    size: *const fn (*const clap_input_events_t) callconv(.c) u32,
    get: *const fn (*const clap_input_events_t, u32) callconv(.c) ?*const clap_event_header_t,
};

/// CLAP_EVENT_PARAM_GESTURE_BEGIN/END: the user takes or lets go of a
/// control of the plugin's window (events.h, clap_event_param_gesture).
pub const clap_event_param_gesture_t = extern struct {
    header: clap_event_header_t,
    param_id: u32,
};

pub const clap_output_events_t = extern struct {
    ctx: ?*anyopaque,
    try_push: *const fn (*const clap_output_events_t, *const clap_event_header_t) callconv(.c) bool,
};

// ── Audio Buffer ────────────────────────────────────────────────

pub const clap_audio_buffer_t = extern struct {
    data32: ?[*][*]f32,
    data64: ?[*][*]f64,
    channel_count: u32,
    latency: u32,
    constant_mask: u64,
};

// ── Process Struct ──────────────────────────────────────────────

pub const clap_process_t = extern struct {
    steady_time: i64,
    frames_count: u32,
    transport: ?*const clap_event_transport_t,
    audio_inputs: ?[*]const clap_audio_buffer_t,
    audio_outputs: ?[*]clap_audio_buffer_t,
    audio_inputs_count: u32,
    audio_outputs_count: u32,
    in_events: ?*const clap_input_events_t,
    out_events: ?*const clap_output_events_t,
};

// ── Process Callback ────────────────────────────────────────────

pub fn plugin_process(plugin: *const clap_plugin.clap_plugin_t, process_ptr: *const anyopaque) callconv(.c) i32 {
    const process: *const clap_process_t = @ptrCast(@alignCast(process_ptr));
    const synth = clap_plugin.get_synth(plugin) orelse return CLAP_PROCESS_ERROR;
    const engine = synth.engine orelse return CLAP_PROCESS_ERROR;

    const n_frames = process.frames_count;
    if (n_frames == 0) return CLAP_PROCESS_CONTINUE;
    // How long this block takes, for the window's CPU figure (#524): it was
    // given 0, and the window showed 0 % whatever the plugin cost. Only
    // while the window is open; a host without it pays nothing.
    const started: u64 = if (synth.window_io.open.load(.monotonic)) now_ns() else 0;

    const outputs = process.audio_outputs orelse return CLAP_PROCESS_ERROR;
    if (outputs[0].channel_count < 2) return CLAP_PROCESS_ERROR;
    const data32 = outputs[0].data32 orelse return CLAP_PROCESS_ERROR;
    const out_l: [*]f32 = data32[0];
    const out_r: [*]f32 = data32[1];

    // The sidechain, what the vocoders hear (#451), if the host routes one.
    engine.set_live_source(null, null);
    if (process.audio_inputs) |inputs| {
        if (process.audio_inputs_count >= 1 and inputs[0].channel_count >= 1) {
            if (inputs[0].data32) |data| {
                engine.set_live_source(data[0], if (inputs[0].channel_count >= 2) data[1] else null);
            }
        }
    }
    defer engine.set_live_source(null, null);

    // What the window played since the last block (#524).
    synth.window_io.take_midi(engine);

    // The host's tempo. Without a transport (free running) or without a
    // tempo in it the engine keeps its own. The engine used to run at 120
    // whatever the host played.
    take_tempo(engine, process.transport);

    const events = process.in_events;
    const n_events: u32 = if (events) |e| e.size(e) else 0;

    var frame: u32 = 0;
    var event_idx: u32 = 0;

    while (true) {
        // Dispatch what is due at this frame, and every event before the next
        // one that needs its own sample; that one ends the part rendered next.
        var next_frame = n_frames;
        while (event_idx < n_events) {
            const hdr = events.?.get(events.?, event_idx) orelse {
                event_idx = n_events; // a list that gives nothing more: no more events
                break;
            };
            const at = @min(hdr.time, n_frames);
            if (at > frame and splits_block(hdr)) {
                next_frame = at;
                break;
            }
            // A value the host sets is one it knows (#524).
            if (hdr.space_id == CLAP_CORE_EVENT_SPACE_ID and hdr.type == CLAP_EVENT_PARAM_VALUE) {
                const pv: *const clap_event_param_value_t = @ptrCast(@alignCast(hdr));
                synth.host_view.host_set(pv.param_id, pv.value);
            }
            synth.note_ends.take(hdr, process.out_events);
            handle_event(engine, hdr);
            event_idx += 1;
        }

        if (next_frame > frame) {
            if (process.audio_outputs_count > 1) {
                clap_multi_out.render_sub_block_multi(engine, outputs, process.audio_outputs_count, frame, next_frame);
            } else {
                render_sub_block(engine, out_l, out_r, frame, next_frame);
            }
        }
        frame = next_frame;
        if (frame >= n_frames and event_idx >= n_events) break;
    }

    // What the host automated in this callback, for the UI and for the
    // host's own readback.
    engine.publish_params();
    // ... and the window shows what the host set (#442 AC-3).
    if (events) |e| synth.window_io.host_set_in(e);
    // What changed beside the host: to the host (#524), inside the gestures
    // of the window's controls (begin before the values, end after, AC-2).
    synth.window_io.push_gesture_begins(process.out_events);
    _ = synth.host_view.report(clap_params.EngineValues{ .engine = engine }, process.out_events);
    synth.window_io.push_gesture_ends(process.out_events);
    // The notes that are over, last: at the callback's last sample.
    synth.note_ends.report(engine, process.out_events, n_frames);
    // What the window's meters and scopes show.
    const block_ns: u64 = if (started != 0) now_ns() -| started else 0;
    synth.window_io.push_output(out_l[0..n_frames], out_r[0..n_frames], block_ns, @intCast(engine.voice_manager.active_count()));
    // The output stage, where the host's user wants it, is behind its input
    // by its line: the host is told, and compensates. (A host learns of a
    // new latency when it starts the plugin again; it is asked to.)
    const latency = engine.output_latency();
    if (latency != synth.latency_samples) clap_latency.set_latency(synth, latency);
    // At rest with nothing going on by itself, the host need not call again
    // before its next event (#537): it was CONTINUE always.
    return if (engine.may_sleep() and !synth.note_ends.waiting) CLAP_PROCESS_SLEEP else CLAP_PROCESS_CONTINUE;
}

/// Now on the monotonic clock, in ns (std.posix: through the vDSO, about
/// 12 ns and no system call; std.os.linux's is one with libc).
fn now_ns() u64 {
    const ts = std.posix.clock_gettime(.MONOTONIC) catch return 0;
    return @as(u64, @intCast(ts.sec)) * std.time.ns_per_s + @as(u64, @intCast(ts.nsec));
}

/// Whether an event needs its own sample: notes, note expressions, MIDI and
/// whatever this plugin does not know split the block; parameter values,
/// modulation, gestures and the transport do not (#537).
fn splits_block(hdr: *const clap_event_header_t) bool {
    if (hdr.space_id != CLAP_CORE_EVENT_SPACE_ID) return true;
    return switch (hdr.type) {
        CLAP_EVENT_PARAM_VALUE,
        CLAP_EVENT_PARAM_MOD,
        CLAP_EVENT_PARAM_GESTURE_BEGIN,
        CLAP_EVENT_PARAM_GESTURE_END,
        CLAP_EVENT_TRANSPORT,
        => false,
        else => true,
    };
}

/// The tempo of a transport for the engine; none if the host gives none.
fn take_tempo(engine: *Engine, transport: ?*const clap_event_transport_t) void {
    const says = transport orelse {
        engine.set_host_tempo(0.0);
        engine.set_host_position(null);
        return;
    };
    engine.set_host_tempo(if (says.flags & CLAP_TRANSPORT_HAS_TEMPO != 0) says.tempo else 0.0);
    // Where the timeline stands at the start of the call, while the
    // transport plays: the arpeggiator's steps lie on its grid (#537). (A
    // transport event inside the block does not split it, so its position
    // would be taken early; it is left to the next call.)
    const plays = says.flags & CLAP_TRANSPORT_IS_PLAYING != 0 and says.flags & CLAP_TRANSPORT_HAS_BEATS_TIMELINE != 0;
    engine.set_host_position(if (plays) @as(f64, @floatFromInt(says.song_pos_beats)) / CLAP_BEATTIME_FACTOR else null);
}

/// clap/fixedpoint.h: a beat time is beats times 2^31.
const CLAP_BEATTIME_FACTOR: f64 = 2147483648.0;

/// Render audio from start to end, chunked by engine BLOCK_SIZE. The
/// stereo master goes to the host as the engine makes it: the plugin is
/// transparent (#468). It went through the output
/// stage of the standalone here, which bounds what is above 0.9.
fn render_sub_block(engine: *Engine, out_l: [*]f32, out_r: [*]f32, start: u32, end: u32) void {
    // The main output only: every layer goes there (#537).
    engine.set_outputs_in_use(1);
    var pos = start;
    while (pos < end) {
        const remaining = end - pos;
        const chunk: u32 = @intCast(@min(remaining, BLOCK_SIZE));
        engine.process_multi(&engine.output_buses, chunk);
        for (0..chunk) |i| {
            out_l[pos + i] = clap_multi_out.pass_on(engine.output_buses.buses[0][0][i]);
            out_r[pos + i] = clap_multi_out.pass_on(engine.output_buses.buses[0][1][i]);
        }
        pos += chunk;
    }
}

/// Dispatch a CLAP event to the engine.
pub fn handle_event(engine: *Engine, hdr: *const clap_event_header_t) void {
    if (hdr.space_id != CLAP_CORE_EVENT_SPACE_ID) return;
    switch (hdr.type) {
        CLAP_EVENT_NOTE_ON => {
            const note: *const clap_event_note_t = @ptrCast(@alignCast(hdr));
            if (note.key < 0 or note.key > 127) return;
            const key: u7 = @intCast(note.key);
            const vel_f = std.math.clamp(note.velocity * 127.0, 0.0, 127.0);
            const vel: u7 = @intFromFloat(vel_f);
            // The velocity to its full resolution for the voice (#541); the
            // seven bits for the ranges of the layers and the arpeggiator.
            // A velocity of 0 is a note too (CLAP): the softest MIDI has.
            engine.velocity_fine = @floatCast(std.math.clamp(note.velocity, 1.0 / 127.0, 1.0));
            defer engine.velocity_fine = -1.0;
            // The way of every key: chord memory, arpeggiator, and what a
            // struck key sets off. (It went straight to the voices.)
            engine.key_from_host(true, key, vel, note.note_id, note.channel);
        },
        CLAP_EVENT_NOTE_OFF => {
            const note: *const clap_event_note_t = @ptrCast(@alignCast(hdr));
            if (note.key > 127) return;
            if (note.key < 0) return engine.keys_off_from_host(note.note_id, note.channel);
            engine.key_from_host(false, @intCast(note.key), 0, note.note_id, note.channel);
        },
        CLAP_EVENT_NOTE_CHOKE => {
            // End the note now, without its release. A key of -1 means every
            // key, an id of -1 every note of the key, a channel of -1 each
            // channel. (The event was not handled: a choke did nothing.)
            const note: *const clap_event_note_t = @ptrCast(@alignCast(hdr));
            if (note.key > 127) return;
            engine.choke_from_host(if (note.key < 0) null else @intCast(note.key), note.note_id, note.channel);
        },
        CLAP_EVENT_PARAM_VALUE => {
            const pv: *const clap_event_param_value_t = @ptrCast(@alignCast(hdr));
            // Layer * 1000 + the number in the layer (WP-499).
            if (param.numbered(pv.param_id)) |named| {
                engine.set_param_rt_of(engine.part_at(named.layer), @intFromEnum(named.id), pv.value);
            }
        },
        CLAP_EVENT_MIDI => {
            const midi: *const clap_event_midi_t = @ptrCast(@alignCast(hdr));
            engine.handle_midi_event(&midi.data);
        },
        CLAP_EVENT_TRANSPORT => {
            // The tempo changes within the block. An event that carries no
            // tempo (a change of position) leaves the tempo as it is.
            const transport: *const clap_event_transport_t = @ptrCast(@alignCast(hdr));
            if (transport.flags & CLAP_TRANSPORT_HAS_TEMPO != 0) engine.set_host_tempo(transport.tempo);
        },
        clap_note_mod.CLAP_EVENT_NOTE_EXPRESSION => {
            const expr: *const clap_note_mod.clap_event_note_expression_t = @ptrCast(@alignCast(hdr));
            clap_note_mod.handle_note_expression(&engine.voice_pool, &engine.voice_mod, expr);
        },
        else => {},
    }
}

// ── Test Infrastructure ─────────────────────────────────────────

const MockEventList = struct {
    headers: []const *const clap_event_header_t,

    fn size_fn(evts: *const clap_input_events_t) callconv(.c) u32 {
        const self: *const MockEventList = @ptrCast(@alignCast(evts.ctx.?));
        return @intCast(self.headers.len);
    }

    fn get_fn(evts: *const clap_input_events_t, idx: u32) callconv(.c) ?*const clap_event_header_t {
        const self: *const MockEventList = @ptrCast(@alignCast(evts.ctx.?));
        if (idx >= self.headers.len) return null;
        return self.headers[idx];
    }
};

fn mock_try_push(_: *const clap_output_events_t, _: *const clap_event_header_t) callconv(.c) bool {
    return true;
}

fn empty_size(_: *const clap_input_events_t) callconv(.c) u32 {
    return 0;
}

fn empty_get(_: *const clap_input_events_t, _: u32) callconv(.c) ?*const clap_event_header_t {
    return null;
}

const test_host = clap_plugin.clap_host_t{
    .clap_version = clap_plugin.CLAP_VERSION,
    .host_data = null,
    .name = "TestHost",
    .vendor = "Test",
    .url = "",
    .version = "1.0",
    .get_extension = null,
    .request_restart = null,
    .request_process = null,
    .request_callback = null,
};

fn create_test_synth() !*clap_plugin.SynthPlugin {
    const synth = try std.testing.allocator.create(clap_plugin.SynthPlugin);
    const engine = try Engine.create(std.testing.allocator, 44100.0);
    // Set saw waveform for audible output
    engine.param_state.set_param(.osc1_engine, 1.0);
    synth.* = .{
        .plugin = .{
            .desc = &clap_plugin.plugin_descriptor,
            .plugin_data = synth,
            .init = null,
            .destroy = null,
            .activate = null,
            .deactivate = null,
            .start_processing = null,
            .stop_processing = null,
            .reset = null,
            .process = null,
            .get_extension = null,
            .on_main_thread = null,
        },
        .host = &test_host,
        .engine = engine,
        .sample_rate = 44100.0,
        .is_processing = true,
    };
    synth.param_state = engine.param_state;
    synth.layer_params = engine.layer_params;
    return synth;
}

fn destroy_test_synth(synth: *clap_plugin.SynthPlugin) void {
    if (synth.engine) |eng| eng.destroy(std.testing.allocator);
    std.testing.allocator.destroy(synth);
}

fn make_note_event(time: u32, event_type: u16, key: i16, velocity: f64) clap_event_note_t {
    return .{
        .header = .{
            .size = @sizeOf(clap_event_note_t),
            .time = time,
            .space_id = CLAP_CORE_EVENT_SPACE_ID,
            .type = event_type,
            .flags = 0,
        },
        .note_id = -1,
        .port_index = 0,
        .channel = 0,
        .key = key,
        .velocity = velocity,
    };
}

fn make_param_event(time: u32, param_id: u32, value: f64) clap_event_param_value_t {
    return .{
        .header = .{
            .size = @sizeOf(clap_event_param_value_t),
            .time = time,
            .space_id = CLAP_CORE_EVENT_SPACE_ID,
            .type = CLAP_EVENT_PARAM_VALUE,
            .flags = 0,
        },
        .param_id = param_id,
        .cookie = null,
        .note_id = -1,
        .port_index = -1,
        .channel = -1,
        .key = -1,
        .value = value,
    };
}

const ProcessTestCtx = struct {
    out_l: [BLOCK_SIZE]f32 = [_]f32{0.0} ** BLOCK_SIZE,
    out_r: [BLOCK_SIZE]f32 = [_]f32{0.0} ** BLOCK_SIZE,
    channel_ptrs: [2][*]f32 = undefined,
    audio_buf: clap_audio_buffer_t = undefined,
    input_events: clap_input_events_t = undefined,
    output_events: clap_output_events_t = undefined,
    process: clap_process_t = undefined,

    fn init(self: *ProcessTestCtx, mock: ?*MockEventList) void {
        self.channel_ptrs = .{ @ptrCast(&self.out_l), @ptrCast(&self.out_r) };
        self.audio_buf = .{
            .data32 = @ptrCast(&self.channel_ptrs),
            .data64 = null,
            .channel_count = 2,
            .latency = 0,
            .constant_mask = 0,
        };
        if (mock) |m| {
            self.input_events = .{
                .ctx = @ptrCast(m),
                .size = MockEventList.size_fn,
                .get = MockEventList.get_fn,
            };
        } else {
            self.input_events = .{
                .ctx = null,
                .size = empty_size,
                .get = empty_get,
            };
        }
        self.output_events = .{
            .ctx = null,
            .try_push = mock_try_push,
        };
        self.process = .{
            .steady_time = 0,
            .frames_count = BLOCK_SIZE,
            .transport = null,
            .audio_inputs = null,
            .audio_outputs = @ptrCast(&self.audio_buf),
            .audio_inputs_count = 0,
            .audio_outputs_count = 1,
            .in_events = &self.input_events,
            .out_events = &self.output_events,
        };
    }

    fn run(self: *ProcessTestCtx, synth: *clap_plugin.SynthPlugin) i32 {
        return plugin_process(&synth.plugin, @ptrCast(&self.process));
    }
};

// ── Tests ────────────────────────────────────────────────────────

/// Output events that keep the parameter values pushed (#524). `room`
/// limits how many the host's queue takes.
const CapturedEvents = struct {
    values: [64]clap_event_param_value_t = undefined,
    len: usize = 0,
    room: usize = 64,

    fn push(events: *const clap_output_events_t, hdr: *const clap_event_header_t) callconv(.c) bool {
        const self: *CapturedEvents = @ptrCast(@alignCast(events.ctx.?));
        if (self.len >= self.room) return false;
        if (hdr.type == CLAP_EVENT_PARAM_VALUE) {
            const pv: *const clap_event_param_value_t = @ptrCast(@alignCast(hdr));
            self.values[self.len] = pv.*;
            self.len += 1;
        }
        return true;
    }

    fn attach(self: *CapturedEvents, ctx: *ProcessTestCtx) void {
        ctx.output_events = .{ .ctx = @ptrCast(self), .try_push = push };
    }
};

test "process: a change made beside the host reaches it in the next callback, with its layer's number, once (#524)" {
    const synth = try create_test_synth();
    defer destroy_test_synth(synth);
    var captured: CapturedEvents = .{};
    var ctx: ProcessTestCtx = .{};
    ctx.init(null);
    captured.attach(&ctx);
    // The first callback takes the state as the host's.
    _ = ctx.run(synth);
    try std.testing.expectEqual(@as(usize, 0), captured.len);
    // Layer B's cutoff set as the plugin's window sets it (another thread).
    const engine = synth.engine.?;
    engine.layer_state(1).set_param(.filter_cutoff, 3210.0);
    _ = ctx.run(synth);
    try std.testing.expectEqual(@as(usize, 1), captured.len);
    try std.testing.expectEqual(param.number_of(1, .filter_cutoff), captured.values[0].param_id);
    try std.testing.expectEqual(@as(f64, 3210.0), captured.values[0].value);
    try std.testing.expectEqual(@as(i32, -1), captured.values[0].note_id);
    // Reported once.
    _ = ctx.run(synth);
    try std.testing.expectEqual(@as(usize, 1), captured.len);
}

/// Output events in their order: kind and parameter.
const EventOrder = struct {
    kinds: [32]u16 = undefined,
    ids: [32]u32 = undefined,
    len: usize = 0,

    fn push(events: *const clap_output_events_t, hdr: *const clap_event_header_t) callconv(.c) bool {
        const self: *EventOrder = @ptrCast(@alignCast(events.ctx.?));
        if (self.len >= self.kinds.len) return false;
        self.kinds[self.len] = hdr.type;
        self.ids[self.len] = switch (hdr.type) {
            CLAP_EVENT_PARAM_VALUE => @as(*const clap_event_param_value_t, @ptrCast(@alignCast(hdr))).param_id,
            CLAP_EVENT_PARAM_GESTURE_BEGIN, CLAP_EVENT_PARAM_GESTURE_END => @as(*const clap_event_param_gesture_t, @ptrCast(@alignCast(hdr))).param_id,
            else => 0,
        };
        self.len += 1;
        return true;
    }
};

test "process: a knob of the window turned reaches the host as gesture begin, its values, gesture end (#524 AC-2)" {
    const synth = try create_test_synth();
    defer destroy_test_synth(synth);
    var order: EventOrder = .{};
    var ctx: ProcessTestCtx = .{};
    ctx.init(null);
    ctx.output_events = .{ .ctx = @ptrCast(&order), .try_push = EventOrder.push };
    _ = ctx.run(synth); // the host's view taken
    const cutoff = @intFromEnum(param.ParamID.filter_cutoff);
    // What the window's server does with "gesture" and "set_param" (another thread).
    try std.testing.expect(synth.window_io.gesture(0, cutoff, true));
    synth.engine.?.param_state.set_param(.filter_cutoff, 2500.0);
    _ = ctx.run(synth);
    synth.engine.?.param_state.set_param(.filter_cutoff, 2600.0);
    try std.testing.expect(synth.window_io.gesture(0, cutoff, false));
    _ = ctx.run(synth);
    const number = param.number_of(0, .filter_cutoff);
    try std.testing.expectEqual(@as(usize, 4), order.len);
    try std.testing.expectEqualSlices(u16, &.{ CLAP_EVENT_PARAM_GESTURE_BEGIN, CLAP_EVENT_PARAM_VALUE, CLAP_EVENT_PARAM_VALUE, CLAP_EVENT_PARAM_GESTURE_END }, order.kinds[0..4]);
    for (order.ids[0..4]) |id| try std.testing.expectEqual(number, id);
}

test "process: the host's Quality is the tier the engine renders with, both ways, on every layer" {
    const synth = try create_test_synth();
    defer destroy_test_synth(synth);
    const engine = synth.engine.?;
    const tier = @intFromEnum(param.ParamID.quality_tier);
    var order: EventOrder = .{};
    var ctx: ProcessTestCtx = .{};
    ctx.init(null);
    ctx.output_events = .{ .ctx = @ptrCast(&order), .try_push = EventOrder.push };
    _ = ctx.run(synth); // the host's view taken
    for ([_]u32{ 0, 2 }) |layer| {
        const number: u32 = @intCast(layer * param.LAYER_STRIDE + 100);
        // An automation of a project from before, under the number the host has always had; its range went to 3 then.
        for ([_]f64{ 1.0, 3.0 }) |asked| {
            const event = make_param_event(0, number, asked);
            var host = MockEventList{ .headers = &.{&event.header} };
            ctx.input_events = .{ .ctx = @ptrCast(&host), .size = MockEventList.size_fn, .get = MockEventList.get_fn };
            _ = ctx.run(synth);
            ctx.input_events = .{ .ctx = null, .size = empty_size, .get = empty_get };
            _ = ctx.run(synth);
            try std.testing.expectEqual(@min(asked, 2.0), engine.layer_state(layer).latest_value(tier));
            // The host's own value does not go back to it; where it was held, the host hears what it is.
            try std.testing.expectEqualSlices(u16, if (asked > 2.0) &.{CLAP_EVENT_PARAM_VALUE} else &.{}, order.kinds[0..order.len]);
            if (order.len > 0) try std.testing.expectEqual(number, order.ids[0]);
            order.len = 0;
        }

        // The window turns it: the host hears of it under the number it knows.
        try std.testing.expect(synth.window_io.gesture(@intCast(layer), tier, true));
        engine.layer_state(layer).set_param(.quality_tier, 1.0);
        try std.testing.expect(synth.window_io.gesture(@intCast(layer), tier, false));
        _ = ctx.run(synth);
        try std.testing.expectEqualSlices(u16, &.{ CLAP_EVENT_PARAM_GESTURE_BEGIN, CLAP_EVENT_PARAM_VALUE, CLAP_EVENT_PARAM_GESTURE_END }, order.kinds[0..order.len]);
        for (order.ids[0..order.len]) |id| try std.testing.expectEqual(number, id);
        order.len = 0;
    }
}

test "process: a key of the window's keyboard sounds in the next block" {
    const synth = try create_test_synth();
    defer destroy_test_synth(synth);
    var ctx: ProcessTestCtx = .{};
    ctx.init(null);
    try std.testing.expect(synth.window_io.midi.put(.{ 0x90, 60, 100 }));
    _ = ctx.run(synth);
    try std.testing.expect(synth.engine.?.voice_manager.active_count() > 0);
}

test "process: with the window open a block's time reaches its meters, without it none is taken (#524)" {
    const synth = try create_test_synth();
    defer destroy_test_synth(synth);
    var ctx: ProcessTestCtx = .{};
    ctx.init(null);
    // No window: the clock is not read.
    _ = ctx.run(synth);
    try std.testing.expectEqual(@as(u64, 0), synth.window_io.feed.cb_last_ns.load(.acquire));
    // The window open: each block's own time, and the longest of them.
    synth.window_io.open.store(true, .release);
    try std.testing.expect(synth.window_io.midi.put(.{ 0x90, 60, 100 }));
    _ = ctx.run(synth);
    _ = ctx.run(synth);
    const last = synth.window_io.feed.cb_last_ns.load(.acquire);
    try std.testing.expect(last > 0);
    try std.testing.expect(synth.window_io.feed.max_ns.load(.monotonic) >= last);
    try std.testing.expect(synth.window_io.feed.frames.load(.acquire) > 0);
}

test "process: a value the host sets is not reported back to it (#524)" {
    const synth = try create_test_synth();
    defer destroy_test_synth(synth);
    var captured: CapturedEvents = .{};
    var ctx: ProcessTestCtx = .{};
    ctx.init(null);
    captured.attach(&ctx);
    _ = ctx.run(synth);
    var event = make_param_event(0, param.number_of(2, .filter_cutoff), 1234.0);
    var headers = [_]*const clap_event_header_t{&event.header};
    var mock = MockEventList{ .headers = &headers };
    ctx.init(&mock);
    captured.attach(&ctx);
    _ = ctx.run(synth);
    _ = ctx.run(synth);
    try std.testing.expectEqual(@as(usize, 0), captured.len);
}

test "process: what the host's queue does not take is reported in the next callback (#524)" {
    const synth = try create_test_synth();
    defer destroy_test_synth(synth);
    var captured: CapturedEvents = .{ .room = 1 };
    var ctx: ProcessTestCtx = .{};
    ctx.init(null);
    captured.attach(&ctx);
    _ = ctx.run(synth);
    const engine = synth.engine.?;
    engine.layer_state(0).set_param(.filter_cutoff, 500.0);
    engine.layer_state(0).set_param(.filter_resonance, 0.4);
    _ = ctx.run(synth);
    try std.testing.expectEqual(@as(usize, 1), captured.len);
    captured.room = 2;
    _ = ctx.run(synth);
    try std.testing.expectEqual(@as(usize, 2), captured.len);
    try std.testing.expect(captured.values[0].param_id != captured.values[1].param_id);
}

test "benchmark: comparing every exported parameter with the host's view, a callback without and with a change (#524)" {
    const synth = try create_test_synth();
    defer destroy_test_synth(synth);
    var captured: CapturedEvents = .{};
    var ctx: ProcessTestCtx = .{};
    ctx.init(null);
    captured.attach(&ctx);
    _ = ctx.run(synth);
    const engine = synth.engine.?;
    const source = clap_params.EngineValues{ .engine = engine };
    const rounds: usize = 2000;
    var timer = try std.time.Timer.start();
    for (0..rounds) |_| {
        std.mem.doNotOptimizeAway(synth.host_view.report(source, &ctx.output_events));
    }
    const quiet_ns = timer.read() / rounds;
    // One change a callback: the reported event and its comparison.
    timer.reset();
    for (0..rounds) |k| {
        engine.part_at(0).params_local.values[@intFromEnum(param.ParamID.filter_cutoff)] = 1000.0 + @as(f64, @floatFromInt(k));
        captured.len = 0;
        std.mem.doNotOptimizeAway(synth.host_view.report(source, &ctx.output_events));
    }
    const changed_ns = timer.read() / rounds;
    std.debug.print("\n[#524] host view, {d} parameters: {d} ns a callback without a change, {d} ns with one\n", .{ clap_params.EXPORTED_PARAM_COUNT, quiet_ns, changed_ns });
    const mode = @import("builtin").mode;
    if (mode == .ReleaseFast or mode == .ReleaseSmall) {
        // A callback of 128 samples lasts 2.67 ms; the comparison may take
        // under a tenth of a percent of it.
        try std.testing.expect(quiet_ns < 2_500);
        try std.testing.expect(changed_ns < 2_500);
    }
}

test "process: the host may let the plugin sleep at rest, not while a note sounds or an arpeggiator holds keys (#537)" {
    const synth = try create_test_synth();
    defer destroy_test_synth(synth);
    const engine = synth.engine.?;
    var ctx: ProcessTestCtx = .{};
    ctx.init(null);
    // At rest: after the first blocks the engine comes to rest and says so.
    var answer: i32 = CLAP_PROCESS_CONTINUE;
    for (0..8) |_| answer = ctx.run(synth);
    try std.testing.expectEqual(CLAP_PROCESS_SLEEP, answer);
    // A note: on.
    engine.handle_midi_event(&[_]u8{ 0x90, 60, 100 });
    try std.testing.expectEqual(CLAP_PROCESS_CONTINUE, ctx.run(synth));
    engine.handle_midi_event(&[_]u8{ 0xB0, 120, 0 });
    for (0..200) |_| answer = ctx.run(synth);
    try std.testing.expectEqual(CLAP_PROCESS_SLEEP, answer);
    // An arpeggiator with a key held goes on between its notes.
    engine.param_state.set_param(.arp_on, 1.0);
    engine.param_state.set_param(.env_release, 0.001);
    engine.handle_midi_event(&[_]u8{ 0x90, 60, 100 });
    var slept = false;
    for (0..400) |_| {
        if (ctx.run(synth) == CLAP_PROCESS_SLEEP) slept = true;
    }
    try std.testing.expect(!slept);
}

test "reset: nothing sounds and nothing rings on afterwards, where all sound off leaves the echo; the parameters stay (#537)" {
    var peaks: [2]f32 = undefined;
    for ([_]bool{ false, true }, 0..) |with_reset, which| {
        const synth = try create_test_synth();
        defer destroy_test_synth(synth);
        const engine = synth.engine.?;
        engine.param_state.set_param(.fx_delay_mix, 0.8);
        engine.param_state.set_param(.fx_delay_feedback, 0.9);
        // Echoes within the window listened to: the delay of the preset is
        // longer than the whole test, and nothing could ring on in it.
        engine.param_state.set_param(.fx_delay_sync, 0.0);
        engine.param_state.set_param(.fx_delay_time_l, 30.0);
        engine.param_state.set_param(.fx_delay_time_r, 30.0);
        engine.param_state.set_param(.filter_cutoff, 4321.0);
        var ctx: ProcessTestCtx = .{};
        ctx.init(null);
        engine.handle_midi_event(&[_]u8{ 0x90, 60, 127 });
        for (0..60) |_| _ = ctx.run(synth);
        if (with_reset) {
            clap_plugin.plugin_reset_for_test(&synth.plugin);
        } else {
            engine.handle_midi_event(&[_]u8{ 0xB0, 120, 0 });
        }
        // The voices fade within a few milliseconds; then listen for the echo.
        for (0..8) |_| _ = ctx.run(synth);
        var peak: f32 = 0.0;
        for (0..60) |_| {
            _ = ctx.run(synth);
            for (ctx.out_l, ctx.out_r) |l, r| peak = @max(peak, @max(@abs(l), @abs(r)));
        }
        peaks[which] = peak;
        try std.testing.expectEqual(@as(f64, 4321.0), engine.param_state.latest_value(@intFromEnum(param.ParamID.filter_cutoff)));
        try std.testing.expectEqual(@as(u32, 0), engine.voice_manager.active_count());
    }
    std.debug.print("\n[#537] after all sound off the echo peaks at {d:.4}, after reset at {e}\n", .{ peaks[0], peaks[1] });
    try std.testing.expect(peaks[0] > 1e-3);
    try std.testing.expect(peaks[1] < 1e-6);
}

test "handle_event NOTE_ON activates voice" {
    const engine = try Engine.create(std.testing.allocator, 44100.0);
    defer engine.destroy(std.testing.allocator);

    try std.testing.expectEqual(@as(u32, 0), engine.voice_manager.active_count());

    var note = make_note_event(0, CLAP_EVENT_NOTE_ON, 60, 1.0);
    handle_event(engine, &note.header);

    try std.testing.expectEqual(@as(u32, 1), engine.voice_manager.active_count());
}

test "handle_event PARAM_VALUE: whatever a host sends, every parameter stays within its range" {
    const engine = try Engine.create(std.testing.allocator, 44100.0);
    defer engine.destroy(std.testing.allocator);
    const inf = std.math.inf(f64);
    for (std.enums.values(param.ParamID)) |id| {
        const s = param.spec(id);
        const number: u32 = @intFromEnum(id);
        const held = &engine.part_at(0).params_local.values[number];
        // What is no number changes nothing, nor does a choice there is not.
        const before = held.*;
        for ([_][2]f64{ .{ inf, s.max }, .{ std.math.nan(f64), s.max }, .{ -inf, s.min }, .{ std.math.nan(f64), s.min }, .{ 1e30, s.max }, .{ -1e30, s.min } }) |sent| {
            var event = make_param_event(0, number, sent[0]);
            handle_event(engine, &event.header);
            try std.testing.expectEqual(if (param.is_choice(id)) before else sent[1], held.*);
        }
    }
    // A choice, an amount and a switch, each from a value of its own.
    for ([_]struct { id: param.ParamID, from: f64, ask: f64, want: f64 }{
        .{ .id = .layer_output, .from = 3.0, .ask = 99.0, .want = 3.0 },
        .{ .id = .osc1_uni_count, .from = 5.0, .ask = 99.0, .want = 16.0 },
        .{ .id = .layer_on, .from = 0.0, .ask = 127.0, .want = 1.0 },
    }) |case| {
        for ([_]f64{ case.from, case.ask }) |value| {
            var event = make_param_event(0, @intFromEnum(case.id), value);
            handle_event(engine, &event.header);
        }
        try std.testing.expectEqual(case.want, engine.part_at(0).params_local.values[@intFromEnum(case.id)]);
    }
}

test "handle_event NOTE_OFF releases voice" {
    const engine = try Engine.create(std.testing.allocator, 44100.0);
    defer engine.destroy(std.testing.allocator);

    var note_on = make_note_event(0, CLAP_EVENT_NOTE_ON, 60, 1.0);
    handle_event(engine, &note_on.header);
    try std.testing.expectEqual(@as(u32, 1), engine.voice_manager.active_count());

    var note_off = make_note_event(0, CLAP_EVENT_NOTE_OFF, 60, 0.0);
    handle_event(engine, &note_off.header);

    // Voice still active but in release phase
    try std.testing.expectEqual(@as(u32, 1), engine.voice_manager.active_count());
}

test "handle_event PARAM_VALUE updates param" {
    const engine = try Engine.create(std.testing.allocator, 44100.0);
    defer engine.destroy(std.testing.allocator);

    const cutoff_id = @intFromEnum(param.ParamID.filter_cutoff);
    var pv = make_param_event(0, cutoff_id, 5000.0);
    handle_event(engine, &pv.header);

    // The audio thread renders with it at once ...
    try std.testing.expectEqual(@as(f64, 5000.0), engine.part_at(0).params_local.values[cutoff_id]);
    // ... and the UI and the host see it once the callback has published it.
    engine.publish_params();
    const snap = engine.param_state.read_snapshot();
    try std.testing.expectEqual(@as(f64, 5000.0), snap.values[cutoff_id]);
}

fn make_transport(time: u32, flags: u32, tempo: f64) clap_event_transport_t {
    return .{
        .header = .{
            .size = @sizeOf(clap_event_transport_t),
            .time = time,
            .space_id = CLAP_CORE_EVENT_SPACE_ID,
            .type = CLAP_EVENT_TRANSPORT,
            .flags = 0,
        },
        .flags = flags,
        .song_pos_beats = 0,
        .song_pos_seconds = 0,
        .tempo = tempo,
        .tempo_inc = 0.0,
        .loop_start_beats = 0,
        .loop_end_beats = 0,
        .loop_start_seconds = 0,
        .loop_end_seconds = 0,
        .bar_start = 0,
        .bar_number = 0,
        .tsig_num = 4,
        .tsig_denom = 4,
    };
}

test "the transport of the host has the layout of the CLAP header" {
    // clap/events.h, CLAP 1.2.7: the header is 16 bytes, the flags follow,
    // then nine 64-bit fields from offset 24 (the tempo is the third),
    // bar_number at 96 and the time signature behind it: 104 bytes.
    try std.testing.expectEqual(@as(usize, 104), @sizeOf(clap_event_transport_t));
    try std.testing.expectEqual(@as(usize, 16), @offsetOf(clap_event_transport_t, "flags"));
    try std.testing.expectEqual(@as(usize, 24), @offsetOf(clap_event_transport_t, "song_pos_beats"));
    try std.testing.expectEqual(@as(usize, 40), @offsetOf(clap_event_transport_t, "tempo"));
    try std.testing.expectEqual(@as(usize, 88), @offsetOf(clap_event_transport_t, "bar_start"));
    try std.testing.expectEqual(@as(usize, 96), @offsetOf(clap_event_transport_t, "bar_number"));
    try std.testing.expectEqual(@as(usize, 100), @offsetOf(clap_event_transport_t, "tsig_num"));
    try std.testing.expectEqual(@as(usize, 102), @offsetOf(clap_event_transport_t, "tsig_denom"));
}

test "the plugin runs at the tempo of the host" {
    const synth = try create_test_synth();
    defer destroy_test_synth(synth);
    const engine = synth.engine.?;
    var ctx: ProcessTestCtx = .{};
    ctx.init(null);

    // No transport: the engine's own tempo.
    try std.testing.expectEqual(CLAP_PROCESS_CONTINUE, ctx.run(synth));
    try std.testing.expectEqual(@as(f32, 120.0), engine.bpm);

    // The host plays at 97.
    var transport = make_transport(0, CLAP_TRANSPORT_HAS_TEMPO | CLAP_TRANSPORT_IS_PLAYING, 97.0);
    ctx.process.transport = &transport;
    _ = ctx.run(synth);
    try std.testing.expectEqual(@as(f32, 97.0), engine.bpm);

    // A transport without a tempo: the engine's own again.
    transport = make_transport(0, CLAP_TRANSPORT_IS_PLAYING, 97.0);
    _ = ctx.run(synth);
    try std.testing.expectEqual(@as(f32, 120.0), engine.bpm);

    // The tempo changes in the middle of a block: what follows runs at it.
    // (Seen here at the end of the block only.) An event that names no
    // tempo, a change of position, leaves the tempo as it is.
    var change = make_transport(64, CLAP_TRANSPORT_HAS_TEMPO, 133.0);
    var position = make_transport(96, CLAP_TRANSPORT_IS_PLAYING, 55.0);
    var headers = [_]*const clap_event_header_t{ &change.header, &position.header };
    var mock = MockEventList{ .headers = &headers };
    var changing: ProcessTestCtx = .{};
    changing.init(&mock);
    _ = changing.run(synth);
    try std.testing.expectEqual(@as(f32, 133.0), engine.bpm);
    // The UI is told the tempo in effect, and that it is the host's.
    try std.testing.expectEqual(@as(f32, -133.0), @as(f32, @bitCast(engine.tempo_shown.load(.acquire))));
}

test "a key from the host is a key: chord memory, arpeggiator, the LFOs that start with a note, the mod recorder" {
    // CLAP note events went straight to the voices. In a host the chord
    // memory and the arpeggiator did nothing, the velocity never reached the
    // matrix, no LFO started with a note, and "key start" of the mod
    // recorder never fired.
    const engine = try Engine.create(std.testing.allocator, 44100.0);
    defer engine.destroy(std.testing.allocator);
    var out_l: [BLOCK_SIZE]f32 = undefined;
    var out_r: [BLOCK_SIZE]f32 = undefined;
    engine.process(&out_l, &out_r, BLOCK_SIZE);

    // A plain key: one voice, the velocity is known, the mod recorder has heard it.
    var on = make_note_event(0, CLAP_EVENT_NOTE_ON, 60, 0.5);
    handle_event(engine, &on.header);
    try std.testing.expectEqual(@as(u32, 1), engine.voice_manager.active_count());
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), engine.part_at(0).last_velocity, 0.01);
    try std.testing.expect(engine.part_at(0).recorder.key_struck);
    var off = make_note_event(0, CLAP_EVENT_NOTE_OFF, 60, 0.0);
    handle_event(engine, &off.header);
    for (0..400) |_| engine.process(&out_l, &out_r, BLOCK_SIZE);
    try std.testing.expectEqual(@as(u32, 0), engine.voice_manager.active_count());

    // The chord memory on (a major triad): one key is three voices, and its release ends all three.
    engine.param_state.set_param(.chord_on, 1.0);
    engine.param_state.set_param(.chord_interval_1, 4.0);
    engine.param_state.set_param(.chord_interval_2, 7.0);
    engine.process(&out_l, &out_r, BLOCK_SIZE);
    handle_event(engine, &on.header);
    engine.process(&out_l, &out_r, BLOCK_SIZE);
    try std.testing.expectEqual(@as(u32, 3), engine.voice_manager.active_count());
    handle_event(engine, &off.header);
    for (0..400) |_| engine.process(&out_l, &out_r, BLOCK_SIZE);
    try std.testing.expectEqual(@as(u32, 0), engine.voice_manager.active_count());
    engine.param_state.set_param(.chord_on, 0.0);

    // The arpeggiator on: the key is held there, and it plays its notes one after the other.
    engine.param_state.set_param(.arp_on, 1.0);
    engine.process(&out_l, &out_r, BLOCK_SIZE);
    engine.part_at(0).recorder.key_struck = false;
    handle_event(engine, &on.header);
    try std.testing.expect(engine.part_at(0).arp.holds(60));
    try std.testing.expect(engine.part_at(0).recorder.key_struck);
    var sounded = false;
    var struck_by_steps: usize = 0;
    for (0..2000) |_| {
        engine.part_at(0).recorder.key_struck = false;
        engine.process(&out_l, &out_r, BLOCK_SIZE);
        if (engine.voice_manager.active_count() > 0) sounded = true;
        // The notes the arpeggiator makes are not struck keys.
        if (engine.part_at(0).recorder.key_struck) struck_by_steps += 1;
    }
    try std.testing.expect(sounded);
    try std.testing.expectEqual(@as(usize, 0), struck_by_steps);
    handle_event(engine, &off.header);
    try std.testing.expect(!engine.part_at(0).arp.holds(60));
}

test "the plugin is transparent: what the engine makes goes to the host, over full scale too" {
    // The output stage (#468) belongs to the
    // standalone, the host has the level. The plugin bounded its output all
    // the same.
    const synth = try create_test_synth();
    defer destroy_test_synth(synth);
    const engine = synth.engine.?;
    engine.param_state.set_param(.osc1_engine, 0.0);
    engine.param_state.set_param(.filter_bypass, 1.0);
    engine.param_state.set_param(.master_volume, 4.0);
    var ctx: ProcessTestCtx = .{};
    ctx.init(null);
    // Eight sines at full velocity and the volume all the way up: far over full scale.
    for ([_]i16{ 48, 52, 55, 60, 64, 67, 72, 76 }) |key| {
        var on = make_note_event(0, CLAP_EVENT_NOTE_ON, key, 1.0);
        handle_event(engine, &on.header);
    }
    var peak: f32 = 0.0;
    for (0..80) |_| {
        _ = ctx.run(synth);
        for (ctx.out_l, ctx.out_r) |l, r| peak = @max(peak, @max(@abs(l), @abs(r)));
    }
    try std.testing.expect(peak > 2.0);

    // And it is the stereo master of the engine, sample for sample.
    _ = ctx.run(synth);
    try std.testing.expectEqualSlices(f32, engine.output_buses.buses[0][0][0..BLOCK_SIZE], &ctx.out_l);
    try std.testing.expectEqualSlices(f32, engine.output_buses.buses[0][1][0..BLOCK_SIZE], &ctx.out_r);
}

test "the master EQ's latency: Analog is told to the host and is the delay the output has, also across a switch; Classic none (#483)" {
    // Two plugins play the same note. A keeps Classic (eq_design 0, flat:
    // the signal itself); B goes Analog, Classic and Analog again. Flat,
    // B is A exactly as late as B tells its host, sample for sample; with a
    // band in use in both, B's output lines up with A's that much later.
    // Each change of the latency asks the host for a restart (the latency
    // extension: while active, the plugin asks for a restart and the host
    // reads the new latency as it activates it again).
    var restarts: u32 = 0;
    const counting_host = clap_plugin.clap_host_t{
        .clap_version = clap_plugin.CLAP_VERSION,
        .host_data = @ptrCast(&restarts),
        .name = "TestHost",
        .vendor = "Test",
        .url = "",
        .version = "1.0",
        .get_extension = null,
        .request_restart = struct {
            fn restart(h: *const clap_plugin.clap_host_t) callconv(.c) void {
                const count: *u32 = @ptrCast(@alignCast(h.host_data.?));
                count.* += 1;
            }
        }.restart,
        .request_process = null,
        .request_callback = null,
    };
    const a = try create_test_synth();
    defer destroy_test_synth(a);
    const b = try create_test_synth();
    defer destroy_test_synth(b);
    b.host = &counting_host;
    const eq_late = @import("../dsp/effects/eq.zig").LATENCY;
    for ([_]*clap_plugin.SynthPlugin{ a, b }) |synth| {
        // The output stage out: its line would add the same to both.
        synth.engine.?.param_state.set_param(.output_stage, 0.0);
        var on = make_note_event(0, CLAP_EVENT_NOTE_ON, 57, 0.8);
        handle_event(synth.engine.?, &on.header);
    }
    var ctx_a: ProcessTestCtx = .{};
    ctx_a.init(null);
    var ctx_b: ProcessTestCtx = .{};
    ctx_b.init(null);
    const blocks = 160;
    const out_a = try std.testing.allocator.alloc(f32, blocks * BLOCK_SIZE);
    defer std.testing.allocator.free(out_a);
    const out_b = try std.testing.allocator.alloc(f32, blocks * BLOCK_SIZE);
    defer std.testing.allocator.free(out_b);
    const told = [4]u32{ eq_late, 0, eq_late, eq_late };
    const asked = [4]u32{ 1, 2, 3, 3 };
    for (0..blocks) |block| {
        const phase = block / 40;
        if (block % 40 == 0) {
            b.engine.?.param_state.set_param(.eq_design, if (phase == 1) 0.0 else 1.0);
            if (phase == 3) {
                for ([_]*clap_plugin.SynthPlugin{ a, b }) |synth| synth.engine.?.param_state.set_param(.eq_band_3_gain, 4.0);
            }
        }
        _ = ctx_a.run(a);
        _ = ctx_b.run(b);
        try std.testing.expectEqualSlices(f32, &ctx_a.out_l, &ctx_a.out_r);
        @memcpy(out_a[block * BLOCK_SIZE ..][0..BLOCK_SIZE], &ctx_a.out_l);
        @memcpy(out_b[block * BLOCK_SIZE ..][0..BLOCK_SIZE], &ctx_b.out_l);
        try std.testing.expectEqual(@as(u32, 0), a.latency_samples);
        try std.testing.expectEqual(told[phase], b.latency_samples);
        try std.testing.expectEqual(asked[phase], restarts);
    }
    var loudest: f32 = 0.0;
    for (out_a) |v| loudest = @max(loudest, @abs(v));
    try std.testing.expect(loudest > 0.05);
    // Flat: exactly as late as told. A switch starts the one coming in from
    // rest, so Analog's line is empty for its first eq_late samples.
    for (0..3) |phase| {
        const late: usize = told[phase];
        const first = phase * 40 * BLOCK_SIZE;
        for (first..first + 40 * BLOCK_SIZE) |n| {
            const want: f32 = if (n < first + late) 0.0 else out_a[n - late];
            if (out_b[n] != want) {
                std.debug.print("\n[#483] phase {d}, sample {d}: B {d} where A {d} samples before had {d}\n", .{ phase, n, out_b[n], late, want });
                return error.TestUnexpectedResult;
            }
        }
    }
    // A band in use in both (Classic's and Analog's bell at +4 dB): B lines
    // up best with A eq_late samples before.
    const first = 3 * 40 * BLOCK_SIZE + 1024;
    var best_lag: usize = 0;
    var best: f64 = -std.math.inf(f64);
    for (0..64) |lag| {
        var sum: f64 = 0.0;
        for (first..blocks * BLOCK_SIZE) |n| sum += @as(f64, out_b[n]) * out_a[n - lag];
        if (sum > best) {
            best = sum;
            best_lag = lag;
        }
    }
    std.debug.print("\n[#483] plugin: told {any}, restarts asked {d}, B lines up with A {d} samples late under a band at +4 dB\n", .{ told, restarts, best_lag });
    try std.testing.expectEqual(@as(usize, eq_late), best_lag);
}

test "a note choke from the host ends the note within a few milliseconds" {
    const synth = try create_test_synth();
    defer destroy_test_synth(synth);
    const engine = synth.engine.?;
    engine.param_state.set_param(.env_release, 2.0);
    var ctx: ProcessTestCtx = .{};
    ctx.init(null);
    for ([_]i16{ 60, 64 }) |key| {
        var on = make_note_event(0, CLAP_EVENT_NOTE_ON, key, 1.0);
        on.note_id = key; // the host names each note
        handle_event(engine, &on.header);
    }
    for (0..40) |_| _ = ctx.run(synth);
    try std.testing.expectEqual(@as(u32, 2), engine.voice_manager.active_count());
    // A choke that names the key with the id of another note ends nothing.
    var other_note = make_note_event(0, CLAP_EVENT_NOTE_CHOKE, 60, 0.0);
    other_note.note_id = 99;
    handle_event(engine, &other_note.header);
    for (0..3) |_| _ = ctx.run(synth);
    try std.testing.expectEqual(@as(u32, 2), engine.voice_manager.active_count());
    // And lets nothing go: no envelope is in its release.
    for (&engine.voice_pool.hot, 0..) |*hot, ci| {
        for (hot.active, 0..) |active, si| {
            if (active) try std.testing.expect(engine.envelopes[ci * hot.active.len + si].stage != .release);
        }
    }
    // The choke of one key: that voice is gone within three blocks (8.7 ms)
    // although its release is two seconds; the other sounds on.
    var choke = make_note_event(0, CLAP_EVENT_NOTE_CHOKE, 60, 0.0);
    handle_event(engine, &choke.header);
    for (0..3) |_| _ = ctx.run(synth);
    try std.testing.expectEqual(@as(u32, 1), engine.voice_manager.active_count());
    // The choke of every key.
    var all = make_note_event(0, CLAP_EVENT_NOTE_CHOKE, -1, 0.0);
    handle_event(engine, &all.header);
    for (0..3) |_| _ = ctx.run(synth);
    try std.testing.expectEqual(@as(u32, 0), engine.voice_manager.active_count());
}

/// A host's note, and what it names: every field of its address.
const Address = struct { key: i16 = -1, channel: i16 = -1, note_id: i32 = -1 };

fn send_note(engine: *Engine, event_type: u16, to: Address) void {
    var ev = make_note_event(0, event_type, to.key, 1.0);
    ev.channel = to.channel;
    ev.note_id = to.note_id;
    handle_event(engine, &ev.header);
}

fn send_tuning(engine: *Engine, to: Address, semis: f64) void {
    const ev = clap_note_mod.clap_event_note_expression_t{
        .header = .{ .size = @sizeOf(clap_note_mod.clap_event_note_expression_t), .time = 0, .space_id = CLAP_CORE_EVENT_SPACE_ID, .type = clap_note_mod.CLAP_EVENT_NOTE_EXPRESSION, .flags = 0 },
        .expression_id = clap_note_mod.CLAP_NOTE_EXPRESSION_TUNING,
        .note_id = to.note_id,
        .port_index = 0,
        .channel = to.channel,
        .key = to.key,
        .value = semis,
    };
    handle_event(engine, &ev.header);
}

/// What the voices of a key hear: how many sound, how many of them are held,
/// and the tuning the host gave them (all the same).
const KeyState = struct { voices: u32 = 0, held: u32 = 0, tuning: f32 = 0.0 };

fn state_of(engine: *const Engine, key: u8) !KeyState {
    return state_with(engine, key, true);
}

/// `state_of` where the voices of the key are tuned each by itself.
fn state_any(engine: *const Engine, key: u8) !KeyState {
    return state_with(engine, key, false);
}

fn state_with(engine: *const Engine, key: u8, one_tuning: bool) !KeyState {
    var got = KeyState{};
    for (&engine.voice_pool.hot, &engine.voice_pool.cold, 0..) |*hot, *cold, c| {
        for (hot.active, 0..) |active, s| {
            if (!active or cold.note[s] != key) continue;
            const tuning = engine.voice_mod.voices[c * hot.active.len + s].bend.target;
            if (got.voices > 0 and one_tuning) try std.testing.expectEqual(got.tuning, tuning);
            got.tuning = tuning;
            got.voices += 1;
            if (hot.env_stage[s] != .release and hot.env_stage[s] != .choke) got.held += 1;
        }
    }
    return got;
}

test "a host's event reaches the notes every field of its address fits, and no other" {
    const synth = try create_test_synth();
    defer destroy_test_synth(synth);
    const engine = synth.engine.?;
    engine.param_state.set_param(.env_release, 2.0);
    var ctx: ProcessTestCtx = .{};
    ctx.init(null);
    send_note(engine, CLAP_EVENT_NOTE_ON, .{ .key = 60, .channel = 0, .note_id = 1 });
    send_note(engine, CLAP_EVENT_NOTE_ON, .{ .key = 67, .channel = 5, .note_id = 2 });
    for (0..3) |_| _ = ctx.run(synth);

    // Tunings: the address, and what C4 and G4 have then.
    const cases = [_]struct { Address, f32, f32 }{
        .{ .{ .channel = 5 }, 0, 2 },
        .{ .{ .channel = 0 }, 2, 0 },
        .{ .{ .channel = 3 }, 0, 0 },
        .{ .{}, 2, 2 },
        .{ .{ .key = 60 }, 2, 0 },
        .{ .{ .key = 60, .channel = 5 }, 0, 0 },
        .{ .{ .key = 67, .channel = 5 }, 0, 2 },
        .{ .{ .note_id = 2 }, 0, 2 },
        .{ .{ .note_id = 2, .channel = 0 }, 0, 0 },
        .{ .{ .note_id = 2, .key = 60 }, 0, 0 },
        .{ .{ .note_id = 2, .key = 67, .channel = 5 }, 0, 2 },
    };
    for (cases) |case| {
        send_tuning(engine, .{}, 0.0);
        send_tuning(engine, case[0], 2.0);
        try std.testing.expectEqual(case[1], (try state_of(engine, 60)).tuning);
        try std.testing.expectEqual(case[2], (try state_of(engine, 67)).tuning);
    }

    // A note-off on another channel lets nothing go, one that names no key
    // lets go what fits the rest.
    send_note(engine, CLAP_EVENT_NOTE_OFF, .{ .key = 60, .channel = 5 });
    send_note(engine, CLAP_EVENT_NOTE_OFF, .{ .channel = 3 });
    send_note(engine, CLAP_EVENT_NOTE_OFF, .{ .note_id = 2, .channel = 0 });
    for (0..3) |_| _ = ctx.run(synth);
    try std.testing.expectEqual(@as(u32, 1), (try state_of(engine, 60)).held);
    try std.testing.expectEqual(@as(u32, 1), (try state_of(engine, 67)).held);
    send_note(engine, CLAP_EVENT_NOTE_OFF, .{ .note_id = 1 });
    for (0..3) |_| _ = ctx.run(synth);
    try std.testing.expectEqual(@as(u32, 0), (try state_of(engine, 60)).held);
    try std.testing.expectEqual(@as(u32, 1), (try state_of(engine, 67)).held);
    send_note(engine, CLAP_EVENT_NOTE_OFF, .{ .channel = 5 });
    for (0..3) |_| _ = ctx.run(synth);
    try std.testing.expectEqual(@as(u32, 0), (try state_of(engine, 67)).held);

    // A choke: the tails of both sound on for two seconds, and the one of
    // channel 5 ends at once.
    try std.testing.expectEqual(@as(u32, 2), engine.voice_manager.active_count());
    send_note(engine, CLAP_EVENT_NOTE_CHOKE, .{ .channel = 3 });
    send_note(engine, CLAP_EVENT_NOTE_CHOKE, .{ .key = 60, .channel = 5 });
    for (0..3) |_| _ = ctx.run(synth);
    try std.testing.expectEqual(@as(u32, 2), engine.voice_manager.active_count());
    send_note(engine, CLAP_EVENT_NOTE_CHOKE, .{ .channel = 5 });
    for (0..3) |_| _ = ctx.run(synth);
    try std.testing.expectEqual(@as(u32, 0), (try state_of(engine, 67)).voices);
    try std.testing.expectEqual(@as(u32, 1), (try state_of(engine, 60)).voices);
}

test "a key struck on another channel is the new note: the note-off of the old one leaves it" {
    const synth = try create_test_synth();
    defer destroy_test_synth(synth);
    const engine = synth.engine.?;
    var ctx: ProcessTestCtx = .{};
    ctx.init(null);
    send_note(engine, CLAP_EVENT_NOTE_ON, .{ .key = 60, .channel = 0 });
    _ = ctx.run(synth);
    send_note(engine, CLAP_EVENT_NOTE_ON, .{ .key = 60, .channel = 5 });
    send_note(engine, CLAP_EVENT_NOTE_OFF, .{ .key = 60, .channel = 0 });
    for (0..8) |_| _ = ctx.run(synth);
    try std.testing.expectEqual(@as(u32, 1), (try state_of(engine, 60)).held);
    send_note(engine, CLAP_EVENT_NOTE_OFF, .{ .key = 60, .channel = 5 });
    for (0..3) |_| _ = ctx.run(synth);
    try std.testing.expectEqual(@as(u32, 0), (try state_of(engine, 60)).held);
}

/// The NOTE_END events of the plugin, and whether it takes any more.
const Ends = struct {
    notes: [16]clap_event_note_t = undefined,
    len: usize = 0,
    full: bool = false,

    fn push(events: *const clap_output_events_t, hdr: *const clap_event_header_t) callconv(.c) bool {
        const self: *Ends = @ptrCast(@alignCast(events.ctx.?));
        if (hdr.type != CLAP_EVENT_NOTE_END) return true;
        if (self.full or self.len == self.notes.len) return false;
        self.notes[self.len] = @as(*const clap_event_note_t, @ptrCast(@alignCast(hdr))).*;
        self.len += 1;
        return true;
    }
};

/// One callback with these events, and what it says is over.
fn run_notes(synth: *clap_plugin.SynthPlugin, ctx: *ProcessTestCtx, notes: []const clap_event_note_t) void {
    var headers: [4]*const clap_event_header_t = undefined;
    for (notes, headers[0..notes.len]) |*n, *h| h.* = &n.header;
    var list = MockEventList{ .headers = headers[0..notes.len] };
    ctx.input_events = .{ .ctx = @ptrCast(&list), .size = MockEventList.size_fn, .get = MockEventList.get_fn };
    defer ctx.input_events = .{ .ctx = null, .size = empty_size, .get = empty_get };
    _ = ctx.run(synth);
}

fn host_note(time: u32, event_type: u16, to: Address) clap_event_note_t {
    var ev = make_note_event(time, event_type, to.key, 1.0);
    ev.channel = to.channel;
    ev.note_id = to.note_id;
    return ev;
}

test "the host is told once of each of its notes that it is over, when the last voice of it is silent" {
    const synth = try create_test_synth();
    defer destroy_test_synth(synth);
    const engine = synth.engine.?;
    // Two layers, the second with the longer release: the note is over with it.
    engine.layer_state(1).set_param(.layer_on, 1.0);
    engine.layer_state(1).set_param(.osc1_engine, 1.0);
    engine.param_state.set_param(.env_release, 0.01);
    engine.layer_state(1).set_param(.env_release, 0.1);
    var ends: Ends = .{};
    var ctx: ProcessTestCtx = .{};
    ctx.init(null);
    ctx.output_events = .{ .ctx = @ptrCast(&ends), .try_push = Ends.push };
    run_notes(synth, &ctx, &.{}); // the second layer is on from here
    const a = Address{ .key = 60, .channel = 2, .note_id = 11 };
    const b = Address{ .key = 64, .channel = 2, .note_id = 12 };
    run_notes(synth, &ctx, &.{ host_note(0, CLAP_EVENT_NOTE_ON, a), host_note(5, CLAP_EVENT_NOTE_ON, b) });
    for (0..20) |_| run_notes(synth, &ctx, &.{});
    try std.testing.expectEqual(@as(usize, 0), ends.len);
    try std.testing.expectEqual(@as(u32, 2), (try state_of(engine, 60)).voices);
    // Let go: nothing while the release sounds, then one event with the
    // address the host gave, within the callback.
    run_notes(synth, &ctx, &.{host_note(0, CLAP_EVENT_NOTE_OFF, a)});
    var sounded: usize = 0;
    for (0..2000) |_| {
        if ((try state_of(engine, 60)).voices == 0) break;
        try std.testing.expectEqual(@as(usize, 0), ends.len);
        sounded += 1;
        run_notes(synth, &ctx, &.{});
    }
    try std.testing.expect(sounded > 10 and sounded < 2000);
    try std.testing.expectEqual(@as(usize, 1), ends.len);
    const end = ends.notes[0];
    try std.testing.expectEqual(@as(i32, 11), end.note_id);
    try std.testing.expectEqual(@as(i16, 2), end.channel);
    try std.testing.expectEqual(@as(i16, 60), end.key);
    try std.testing.expectEqual(@as(i16, 0), end.port_index);
    try std.testing.expectEqual(ctx.process.frames_count - 1, end.header.time);
    // Once only; and a host whose list is full is told later.
    ends.full = true;
    run_notes(synth, &ctx, &.{host_note(0, CLAP_EVENT_NOTE_CHOKE, b)});
    for (0..200) |_| run_notes(synth, &ctx, &.{});
    try std.testing.expectEqual(@as(usize, 1), ends.len);
    ends.full = false;
    for (0..3) |_| run_notes(synth, &ctx, &.{});
    try std.testing.expectEqual(@as(usize, 2), ends.len);
    try std.testing.expectEqual(@as(i32, 12), ends.notes[1].note_id);
}

/// How often each note of a test with many is over, by its id.
const Counted = struct {
    times: [4096]u8 = [_]u8{0} ** 4096,
    len: usize = 0,

    fn push(events: *const clap_output_events_t, hdr: *const clap_event_header_t) callconv(.c) bool {
        const self: *Counted = @ptrCast(@alignCast(events.ctx.?));
        if (hdr.type != CLAP_EVENT_NOTE_END) return true;
        self.times[@intCast(@as(*const clap_event_note_t, @ptrCast(@alignCast(hdr))).note_id)] += 1;
        self.len += 1;
        return true;
    }
};

test "every key held on every channel is over for the host once, and so is each of more notes than are kept" {
    const synth = try create_test_synth();
    defer destroy_test_synth(synth);
    synth.engine.?.param_state.set_param(.env_release, 0.01);
    var ctx: ProcessTestCtx = .{};
    ctx.init(null);
    const MOST = clap_note_end.NoteEnds.CAPACITY + 64;
    const notes = try std.testing.allocator.alloc(clap_event_note_t, MOST);
    defer std.testing.allocator.free(notes);
    const headers = try std.testing.allocator.alloc(*const clap_event_header_t, MOST);
    defer std.testing.allocator.free(headers);
    for (notes, headers) |*n, *h| h.* = &n.header;
    const Callback = struct {
        fn run(s: *clap_plugin.SynthPlugin, c: *ProcessTestCtx, list: []const *const clap_event_header_t) void {
            var events = MockEventList{ .headers = list };
            c.input_events = .{ .ctx = @ptrCast(&events), .size = MockEventList.size_fn, .get = MockEventList.get_fn };
            defer c.input_events = .{ .ctx = null, .size = empty_size, .get = empty_get };
            _ = c.run(s);
        }
    };

    // All 2048 at once, held: those whose voice was taken are over, one each,
    // and those that sound are not.
    var all: Counted = .{};
    ctx.output_events = .{ .ctx = @ptrCast(&all), .try_push = Counted.push };
    const ALL = 128 * 16;
    for (notes[0..ALL], 0..) |*n, i| n.* = host_note(0, CLAP_EVENT_NOTE_ON, .{ .key = @intCast(i % 128), .channel = @intCast(i / 128), .note_id = @intCast(i) });
    Callback.run(synth, &ctx, headers[0..ALL]);
    for (0..10) |_| Callback.run(synth, &ctx, &.{});
    const pool = &synth.engine.?.voice_pool;
    var sounding: usize = 0;
    for (&pool.hot, &pool.cold) |*hot, *cold| for (0..hot.active.len) |s| {
        if (!hot.active[s]) continue;
        sounding += 1;
        try std.testing.expectEqual(@as(u8, 0), all.times[@intCast(cold.host_id[s])]);
    };
    try std.testing.expect(sounding > 100);
    try std.testing.expectEqual(@as(usize, ALL) - sounding, all.len);
    for (notes[0..ALL]) |*n| n.header.type = CLAP_EVENT_NOTE_OFF;
    Callback.run(synth, &ctx, headers[0..ALL]);
    for (0..60) |_| Callback.run(synth, &ctx, &.{});
    try std.testing.expect(std.mem.allEqual(u8, all.times[0..ALL], 1));
    try std.testing.expectEqual(@as(usize, ALL), all.len);

    // One key struck in one callback with more ids than are kept.
    var many: Counted = .{};
    ctx.output_events = .{ .ctx = @ptrCast(&many), .try_push = Counted.push };
    for (notes, 0..) |*n, i| n.* = host_note(0, CLAP_EVENT_NOTE_ON, .{ .key = 60, .channel = 0, .note_id = @intCast(i) });
    Callback.run(synth, &ctx, headers);
    for (notes) |*n| n.header.type = CLAP_EVENT_NOTE_OFF;
    Callback.run(synth, &ctx, headers);
    for (0..60) |_| Callback.run(synth, &ctx, &.{});
    try std.testing.expect(std.mem.allEqual(u8, many.times[0..MOST], 1));
    try std.testing.expectEqual(@as(usize, MOST), many.len);
}

test "a held key that a mono layer comes back to is not over for the host while another key plays" {
    const synth = try create_test_synth();
    defer destroy_test_synth(synth);
    const engine = synth.engine.?;
    engine.param_state.set_param(.env_release, 0.1);
    engine.param_state.set_param(.voice_mode, 1.0);
    var ends: Ends = .{};
    var ctx: ProcessTestCtx = .{};
    ctx.init(null);
    ctx.output_events = .{ .ctx = @ptrCast(&ends), .try_push = Ends.push };
    run_notes(synth, &ctx, &.{}); // mono from here
    const low = Address{ .key = 48, .channel = 0, .note_id = 1 };
    const high = Address{ .key = 60, .channel = 0, .note_id = 2 };
    run_notes(synth, &ctx, &.{host_note(0, CLAP_EVENT_NOTE_ON, low)});
    run_notes(synth, &ctx, &.{host_note(0, CLAP_EVENT_NOTE_ON, high)});
    for (0..40) |_| run_notes(synth, &ctx, &.{});
    try std.testing.expectEqual(@as(u32, 1), engine.voice_manager.active_count());
    try std.testing.expectEqual(@as(usize, 0), ends.len);
    // The upper one let go: it is over, and the lower one sounds again.
    run_notes(synth, &ctx, &.{host_note(0, CLAP_EVENT_NOTE_OFF, high)});
    for (0..40) |_| run_notes(synth, &ctx, &.{});
    try std.testing.expectEqual(@as(usize, 1), ends.len);
    try std.testing.expectEqual(@as(i32, 2), ends.notes[0].note_id);
    try std.testing.expectEqual(@as(u32, 1), (try state_of(engine, 48)).voices);
    run_notes(synth, &ctx, &.{host_note(0, CLAP_EVENT_NOTE_OFF, low)});
    // Not before it has rung out.
    var sounded: usize = 0;
    while (sounded < 2000 and engine.voice_manager.active_count() > 0) : (sounded += 1) {
        try std.testing.expectEqual(@as(usize, 1), ends.len);
        run_notes(synth, &ctx, &.{});
    }
    try std.testing.expect(sounded > 10 and sounded < 2000);
    try std.testing.expectEqual(@as(usize, 2), ends.len);
    try std.testing.expectEqual(@as(i32, 1), ends.notes[1].note_id);
}

test "a key the arpeggiator holds is not over for the host between its steps, and is once it comes up" {
    const synth = try create_test_synth();
    defer destroy_test_synth(synth);
    const engine = synth.engine.?;
    engine.param_state.set_param(.env_release, 0.01);
    engine.param_state.set_param(.arp_on, 1.0);
    engine.param_state.set_param(.arp_gate, 0.2);
    var ends: Ends = .{};
    var ctx: ProcessTestCtx = .{};
    ctx.init(null);
    ctx.output_events = .{ .ctx = @ptrCast(&ends), .try_push = Ends.push };
    for (0..3) |_| run_notes(synth, &ctx, &.{}); // the arpeggiator is on from here
    const a = Address{ .key = 60, .channel = 4, .note_id = 7 };
    run_notes(synth, &ctx, &.{host_note(0, CLAP_EVENT_NOTE_ON, a)});
    // Two seconds, with steps and with nothing sounding between them.
    var silent: usize = 0;
    var starts: usize = 0;
    var before: u32 = 0;
    for (0..690) |_| {
        run_notes(synth, &ctx, &.{});
        const now = engine.voice_manager.active_count();
        if (now == 0) silent += 1;
        if (now > 0 and before == 0) starts += 1;
        before = now;
        try std.testing.expectEqual(@as(usize, 0), ends.len);
    }
    try std.testing.expect(silent > 50 and starts > 2);
    run_notes(synth, &ctx, &.{host_note(0, CLAP_EVENT_NOTE_OFF, a)});
    for (0..100) |_| run_notes(synth, &ctx, &.{});
    try std.testing.expectEqual(@as(usize, 1), ends.len);
    try std.testing.expectEqual(@as(i32, 7), ends.notes[0].note_id);
    try std.testing.expectEqual(@as(i16, 4), ends.notes[0].channel);
}

test "a note the pedal holds is over for the host when the pedal is up and it has rung out, a choked one at once, with a name or none" {
    const synth = try create_test_synth();
    defer destroy_test_synth(synth);
    const engine = synth.engine.?;
    engine.param_state.set_param(.env_release, 0.05);
    var ends: Ends = .{};
    var ctx: ProcessTestCtx = .{};
    ctx.init(null);
    ctx.output_events = .{ .ctx = @ptrCast(&ends), .try_push = Ends.push };
    const a = Address{ .key = 60, .channel = 3, .note_id = 21 };
    engine.handle_midi_event(&[_]u8{ 0xB0, 64, 127 });
    run_notes(synth, &ctx, &.{host_note(0, CLAP_EVENT_NOTE_ON, a)});
    run_notes(synth, &ctx, &.{host_note(0, CLAP_EVENT_NOTE_OFF, a)});
    for (0..100) |_| run_notes(synth, &ctx, &.{});
    try std.testing.expectEqual(@as(usize, 0), ends.len);
    engine.handle_midi_event(&[_]u8{ 0xB0, 64, 0 });
    for (0..400) |_| {
        run_notes(synth, &ctx, &.{});
        if ((try state_of(engine, 60)).voices == 0) break;
        try std.testing.expectEqual(@as(usize, 0), ends.len);
    }
    try std.testing.expectEqual(@as(usize, 1), ends.len);
    try std.testing.expectEqual(@as(i32, 21), ends.notes[0].note_id);
    try std.testing.expectEqual(@as(i16, 3), ends.notes[0].channel);
    // Choked, the pedal up and down: no note-off follows. One the host gave
    // neither an id nor a channel held its key for good.
    var told: usize = 1;
    for ([_]u8{ 0, 127 }) |pedal| for ([_]Address{ a, .{ .key = 62, .channel = -1, .note_id = -1 } }) |to| {
        engine.handle_midi_event(&[_]u8{ 0xB0, 64, pedal });
        run_notes(synth, &ctx, &.{host_note(0, CLAP_EVENT_NOTE_ON, to)});
        for (0..20) |_| run_notes(synth, &ctx, &.{});
        try std.testing.expectEqual(told, ends.len);
        run_notes(synth, &ctx, &.{host_note(0, CLAP_EVENT_NOTE_CHOKE, to)});
        for (0..20) |_| run_notes(synth, &ctx, &.{});
        told += 1;
        try std.testing.expectEqual(told, ends.len);
        try std.testing.expectEqual(to.note_id, ends.notes[told - 1].note_id);
        try std.testing.expectEqual(@as(u32, 0), (try state_of(engine, @intCast(to.key))).held);
    };
}

/// How often each of many notes was reported as over, by its id.
const KeysEnded = struct {
    times: [120]u8 = .{0} ** 120,
    strange: usize = 0,

    fn push(events: *const clap_output_events_t, hdr: *const clap_event_header_t) callconv(.c) bool {
        const self: *KeysEnded = @ptrCast(@alignCast(events.ctx.?));
        if (hdr.type != CLAP_EVENT_NOTE_END) return true;
        const note = @as(*const clap_event_note_t, @ptrCast(@alignCast(hdr))).*;
        const id: usize = @intCast(note.note_id);
        if (id >= self.times.len or note.key != @as(i16, @intCast(id)) or note.channel != 5) self.strange += 1 else self.times[id] += 1;
        return true;
    }
};

test "120 notes of a host on four layers, 480 voices: each is over once, and looking for them takes next to nothing" {
    const synth = try create_test_synth();
    defer destroy_test_synth(synth);
    const engine = synth.engine.?;
    for (0..4) |l| {
        if (l > 0) engine.layer_state(l).set_param(.layer_on, 1.0);
        engine.layer_state(l).set_param(.osc1_engine, 1.0);
        // The layers are over one after the other: the note is with the last.
        engine.layer_state(l).set_param(.env_release, 0.05 * @as(f64, @floatFromInt(l + 1)));
    }
    var ends: KeysEnded = .{};
    var ctx: ProcessTestCtx = .{};
    ctx.init(null);
    ctx.output_events = .{ .ctx = @ptrCast(&ends), .try_push = KeysEnded.push };
    var key: i16 = 0;
    while (key < 120) : (key += 4) {
        var notes: [4]clap_event_note_t = undefined;
        for (&notes, 0..) |*n, i| n.* = host_note(0, CLAP_EVENT_NOTE_ON, .{ .key = key + @as(i16, @intCast(i)), .channel = 5, .note_id = key + @as(i16, @intCast(i)) });
        run_notes(synth, &ctx, &notes);
    }
    try std.testing.expectEqual(@as(u32, 480), engine.voice_manager.active_count());
    try std.testing.expectEqual(@as(usize, 120), synth.note_ends.count);
    var timer = try std.time.Timer.start();
    for (0..200) |_| synth.note_ends.report(engine, ctx.process.out_events, 128);
    std.debug.print("\n[note ends] 120 notes, 480 voices: {d:.2} us a callback\n", .{@as(f64, @floatFromInt(timer.read())) / 200.0e3});
    try std.testing.expectEqual(@as(usize, 120), synth.note_ends.count);
    key = 0;
    while (key < 120) : (key += 4) {
        var notes: [4]clap_event_note_t = undefined;
        for (&notes, 0..) |*n, i| n.* = host_note(0, CLAP_EVENT_NOTE_OFF, .{ .key = key + @as(i16, @intCast(i)), .channel = 5, .note_id = key + @as(i16, @intCast(i)) });
        run_notes(synth, &ctx, &notes);
    }
    for (0..4000) |_| {
        if (synth.note_ends.count == 0) break;
        run_notes(synth, &ctx, &.{});
    }
    try std.testing.expectEqual(@as(u32, 0), engine.voice_manager.active_count());
    try std.testing.expectEqual(@as(usize, 0), ends.strange);
    for (ends.times) |times| try std.testing.expectEqual(@as(u8, 1), times);
}

test "a note struck again on its key, and one that plays nothing, are over for the host as well" {
    const synth = try create_test_synth();
    defer destroy_test_synth(synth);
    const engine = synth.engine.?;
    engine.param_state.set_param(.env_release, 0.01);
    engine.param_state.set_param(.layer_key_high, 100.0);
    var ends: Ends = .{};
    var ctx: ProcessTestCtx = .{};
    ctx.init(null);
    ctx.output_events = .{ .ctx = @ptrCast(&ends), .try_push = Ends.push };
    // The same key with a new id, before the first was let go.
    run_notes(synth, &ctx, &.{host_note(0, CLAP_EVENT_NOTE_ON, .{ .key = 60, .channel = 0, .note_id = 1 })});
    run_notes(synth, &ctx, &.{host_note(0, CLAP_EVENT_NOTE_ON, .{ .key = 60, .channel = 0, .note_id = 2 })});
    for (0..40) |_| run_notes(synth, &ctx, &.{});
    try std.testing.expectEqual(@as(usize, 1), ends.len);
    try std.testing.expectEqual(@as(i32, 1), ends.notes[0].note_id);
    try std.testing.expectEqual(@as(u32, 1), (try state_of(engine, 60)).held);
    // A key above the range of the only layer: no voice ever played it.
    run_notes(synth, &ctx, &.{host_note(0, CLAP_EVENT_NOTE_ON, .{ .key = 110, .channel = 0, .note_id = 3 })});
    try std.testing.expectEqual(@as(usize, 2), ends.len);
    try std.testing.expectEqual(@as(i32, 3), ends.notes[1].note_id);
    run_notes(synth, &ctx, &.{host_note(0, CLAP_EVENT_NOTE_OFF, .{ .key = 110, .channel = 0, .note_id = 3 })});
    // Struck and let go within one callback.
    run_notes(synth, &ctx, &.{
        host_note(0, CLAP_EVENT_NOTE_ON, .{ .key = 72, .channel = 0, .note_id = 4 }),
        host_note(9, CLAP_EVENT_NOTE_OFF, .{ .key = 72, .channel = 0, .note_id = 4 }),
    });
    for (0..40) |_| run_notes(synth, &ctx, &.{});
    try std.testing.expectEqual(@as(usize, 3), ends.len);
    try std.testing.expectEqual(@as(i32, 4), ends.notes[2].note_id);
}

const Midi = struct {
    fn send(eng: *Engine, status: u8, key: u8) void {
        const ev = clap_event_midi_t{
            .header = .{ .size = @sizeOf(clap_event_midi_t), .time = 0, .space_id = CLAP_CORE_EVENT_SPACE_ID, .type = CLAP_EVENT_MIDI, .flags = 0 },
            .port_index = 0,
            .data = .{ status, key, 100 },
        };
        handle_event(eng, &ev.header);
    }
};

test "a host that mixes MIDI and note events: a key is the note that holds it now" {
    const synth = try create_test_synth();
    defer destroy_test_synth(synth);
    const engine = synth.engine.?;
    var ctx: ProcessTestCtx = .{};
    ctx.init(null);
    // Struck by MIDI on channel 1, let go by its channel alone.
    Midi.send(engine, 0x90, 60);
    Midi.send(engine, 0x91, 67);
    _ = ctx.run(synth);
    send_tuning(engine, .{ .channel = 1 }, 2.0);
    try std.testing.expectEqual(@as(f32, 0.0), (try state_of(engine, 60)).tuning);
    try std.testing.expectEqual(@as(f32, 2.0), (try state_of(engine, 67)).tuning);
    send_note(engine, CLAP_EVENT_NOTE_OFF, .{ .channel = 1 });
    for (0..3) |_| _ = ctx.run(synth);
    try std.testing.expectEqual(@as(u32, 1), (try state_of(engine, 60)).held);
    try std.testing.expectEqual(@as(u32, 0), (try state_of(engine, 67)).held);
    Midi.send(engine, 0x80, 60);
    // A note of channel 3 with an id, let go by MIDI; the key struck again
    // by MIDI is on channel 0 and has none.
    send_note(engine, CLAP_EVENT_NOTE_ON, .{ .key = 62, .channel = 3, .note_id = 9 });
    Midi.send(engine, 0x83, 62);
    Midi.send(engine, 0x90, 62);
    for (0..8) |_| _ = ctx.run(synth);
    try std.testing.expectEqual(@as(u32, 1), (try state_of(engine, 62)).held);
    send_note(engine, CLAP_EVENT_NOTE_OFF, .{ .key = 62, .channel = 0 });
    for (0..3) |_| _ = ctx.run(synth);
    try std.testing.expectEqual(@as(u32, 0), (try state_of(engine, 62)).held);
}

test "a note-off by MIDI on a channel that holds no note of the key leaves the host's note on another" {
    const host = Address{ .key = 60, .channel = 0, .note_id = 1 };
    // In poly and in mono; the key struck by MIDI on channel 3 never, before
    // the host's note, and after it.
    for ([_]f64{ 0.0, 1.0 }) |mode| for ([_]enum { never, before, after }{ .never, .before, .after }) |struck| {
        const synth = try create_test_synth();
        defer destroy_test_synth(synth);
        const engine = synth.engine.?;
        engine.param_state.set_param(.env_release, 0.01);
        engine.param_state.set_param(.voice_mode, mode);
        var ends: Ends = .{};
        var ctx: ProcessTestCtx = .{};
        ctx.init(null);
        ctx.output_events = .{ .ctx = @ptrCast(&ends), .try_push = Ends.push };
        for (0..3) |_| run_notes(synth, &ctx, &.{});
        if (struck == .before) Midi.send(engine, 0x93, 60);
        for (0..10) |_| run_notes(synth, &ctx, &.{});
        run_notes(synth, &ctx, &.{host_note(0, CLAP_EVENT_NOTE_ON, host)});
        for (0..10) |_| run_notes(synth, &ctx, &.{});
        if (struck == .after) {
            // A key is the note struck last: the host's is over, and is told so.
            Midi.send(engine, 0x93, 60);
            for (0..40) |_| run_notes(synth, &ctx, &.{});
            try std.testing.expectEqual(@as(usize, 1), ends.len);
            try std.testing.expectEqual(@as(u32, 1), (try state_of(engine, 60)).held);
            run_notes(synth, &ctx, &.{host_note(0, CLAP_EVENT_NOTE_OFF, host)});
            for (0..40) |_| run_notes(synth, &ctx, &.{});
            try std.testing.expectEqual(@as(u32, 1), (try state_of(engine, 60)).held);
        }
        Midi.send(engine, 0x83, 60);
        for (0..40) |_| run_notes(synth, &ctx, &.{});
        if (struck != .after) {
            try std.testing.expectEqual(@as(u32, 1), (try state_of(engine, 60)).held);
            try std.testing.expectEqual(@as(usize, 0), ends.len);
            run_notes(synth, &ctx, &.{host_note(0, CLAP_EVENT_NOTE_OFF, host)});
            for (0..40) |_| run_notes(synth, &ctx, &.{});
        }
        try std.testing.expectEqual(@as(usize, 1), ends.len);
        try std.testing.expectEqual(@as(i32, 1), ends.notes[0].note_id);
        try std.testing.expectEqual(@as(u32, 0), engine.voice_manager.active_count());
        try std.testing.expectEqual(@as(u8, 0), engine.key_layers[60]);
        try std.testing.expectEqual(@as(u16, 0), engine.mpe_keys[60]);
    };
}

test "one key held on two channels is two notes: each has its own expression, choke, note-off and end" {
    const synth = try create_test_synth();
    defer destroy_test_synth(synth);
    const engine = synth.engine.?;
    engine.param_state.set_param(.env_release, 0.01);
    var ends: Ends = .{};
    var ctx: ProcessTestCtx = .{};
    ctx.init(null);
    ctx.output_events = .{ .ctx = @ptrCast(&ends), .try_push = Ends.push };
    const one = Address{ .key = 60, .channel = 0, .note_id = 1 };
    const two = Address{ .key = 60, .channel = 5, .note_id = 2 };
    const Voices = struct {
        /// The tuning of the held voice of a note, null when it has none.
        fn tuning(eng: *const Engine, of: Address) ?f32 {
            for (&eng.voice_pool.hot, &eng.voice_pool.cold, 0..) |*hot, *cold, c| {
                for (hot.active, 0..) |active, s| {
                    if (!active or hot.env_stage[s] == .release or hot.env_stage[s] == .choke) continue;
                    if (cold.host_id[s] == of.note_id and cold.host_channel[s] == of.channel)
                        return eng.voice_mod.voices[c * hot.active.len + s].bend.target;
                }
            }
            return null;
        }
    };
    run_notes(synth, &ctx, &.{ host_note(0, CLAP_EVENT_NOTE_ON, one), host_note(3, CLAP_EVENT_NOTE_ON, two) });
    for (0..10) |_| run_notes(synth, &ctx, &.{});
    try std.testing.expectEqual(@as(u32, 2), (try state_any(engine, 60)).held);
    send_tuning(engine, two, 3.0);
    try std.testing.expectEqual(@as(?f32, 0.0), Voices.tuning(engine, one));
    try std.testing.expectEqual(@as(?f32, 3.0), Voices.tuning(engine, two));
    // The first lets go: the second sounds on, and the host hears of one end.
    run_notes(synth, &ctx, &.{host_note(0, CLAP_EVENT_NOTE_OFF, one)});
    for (0..40) |_| run_notes(synth, &ctx, &.{});
    try std.testing.expectEqual(@as(?f32, null), Voices.tuning(engine, one));
    try std.testing.expectEqual(@as(?f32, 3.0), Voices.tuning(engine, two));
    try std.testing.expectEqual(@as(usize, 1), ends.len);
    try std.testing.expectEqual(@as(i32, 1), ends.notes[0].note_id);
    // Struck again beside the second, which is choked by its channel.
    run_notes(synth, &ctx, &.{host_note(0, CLAP_EVENT_NOTE_ON, one)});
    run_notes(synth, &ctx, &.{host_note(0, CLAP_EVENT_NOTE_CHOKE, .{ .key = 60, .channel = 5 })});
    for (0..40) |_| run_notes(synth, &ctx, &.{});
    try std.testing.expectEqual(@as(?f32, 0.0), Voices.tuning(engine, one));
    try std.testing.expectEqual(@as(u32, 1), (try state_any(engine, 60)).voices);
    try std.testing.expectEqual(@as(usize, 2), ends.len);
    try std.testing.expectEqual(@as(i32, 2), ends.notes[1].note_id);
    // The same channel again is the same note again, as it was.
    run_notes(synth, &ctx, &.{host_note(0, CLAP_EVENT_NOTE_ON, .{ .key = 60, .channel = 0, .note_id = 3 })});
    for (0..40) |_| run_notes(synth, &ctx, &.{});
    try std.testing.expectEqual(@as(u32, 1), (try state_any(engine, 60)).voices);
    run_notes(synth, &ctx, &.{host_note(0, CLAP_EVENT_NOTE_OFF, .{ .key = 60 })});
    for (0..40) |_| run_notes(synth, &ctx, &.{});
    try std.testing.expectEqual(@as(u32, 0), (try state_any(engine, 60)).voices);
    try std.testing.expectEqual(@as(usize, 4), ends.len);
    try std.testing.expectEqual(@as(u8, 0), engine.key_layers[60]);
}

test "one key held on two channels stays held for mono, the chord and the arpeggiator until the last lets go" {
    const one = Address{ .key = 60, .channel = 0, .note_id = 1 };
    const two = Address{ .key = 60, .channel = 5, .note_id = 2 };
    const ParamID = param.ParamID;
    for ([_]struct { id: ParamID, value: f64 }{
        .{ .id = .voice_mode, .value = 1.0 },
        .{ .id = .chord_on, .value = 1.0 },
        .{ .id = .arp_on, .value = 1.0 },
    }) |way| for ([_][2]Address{ .{ two, one }, .{ one, two } }) |let_go| {
        const synth = try create_test_synth();
        defer destroy_test_synth(synth);
        const engine = synth.engine.?;
        engine.param_state.set_param(.env_release, 0.01);
        engine.param_state.set_param(way.id, way.value);
        engine.param_state.set_param(.chord_interval_1, 4.0);
        var ctx: ProcessTestCtx = .{};
        ctx.init(null);
        for (0..3) |_| run_notes(synth, &ctx, &.{});
        run_notes(synth, &ctx, &.{ host_note(0, CLAP_EVENT_NOTE_ON, one), host_note(3, CLAP_EVENT_NOTE_ON, two) });
        for (0..10) |_| run_notes(synth, &ctx, &.{});
        run_notes(synth, &ctx, &.{host_note(0, CLAP_EVENT_NOTE_OFF, let_go[0])});
        // Two seconds: the arpeggiator plays more than one step of it.
        var sounded: usize = 0;
        for (0..690) |b| {
            run_notes(synth, &ctx, &.{});
            if (b >= 345 and engine.voice_manager.active_count() > 0) sounded += 1;
        }
        try std.testing.expect(sounded > 50);
        run_notes(synth, &ctx, &.{host_note(0, CLAP_EVENT_NOTE_OFF, let_go[1])});
        for (0..690) |_| run_notes(synth, &ctx, &.{});
        try std.testing.expectEqual(@as(u32, 0), engine.voice_manager.active_count());
    };
}

test "a host that plays everything on one channel piles no voices up: a key struck again without a note-off is the same note" {
    // With an id of its own for each, with one id for all, and with none.
    for ([_][3]i32{ .{ 1, 2, 3 }, .{ 7, 7, 7 }, .{ -1, -1, -1 } }) |ids| {
        const synth = try create_test_synth();
        defer destroy_test_synth(synth);
        const engine = synth.engine.?;
        engine.param_state.set_param(.env_release, 0.01);
        var ctx: ProcessTestCtx = .{};
        ctx.init(null);
        for (0..3) |_| run_notes(synth, &ctx, &.{});
        for (ids) |id| {
            run_notes(synth, &ctx, &.{host_note(0, CLAP_EVENT_NOTE_ON, .{ .key = 60, .channel = 0, .note_id = id })});
            for (0..40) |_| run_notes(synth, &ctx, &.{});
            const got = try state_of(engine, 60);
            try std.testing.expectEqual(@as(u32, 1), got.held);
            try std.testing.expectEqual(@as(u32, 1), got.voices);
        }
        // The last one's note-off ends it.
        run_notes(synth, &ctx, &.{host_note(0, CLAP_EVENT_NOTE_OFF, .{ .key = 60, .channel = 0, .note_id = ids[2] })});
        for (0..40) |_| run_notes(synth, &ctx, &.{});
        try std.testing.expectEqual(@as(u32, 0), engine.voice_manager.active_count());
    }
}

test "a host's expression by note id moves the note in every layer it plays in" {
    const synth = try create_test_synth();
    defer destroy_test_synth(synth);
    const engine = synth.engine.?;
    engine.layer_state(1).set_param(.layer_on, 1.0);
    var ctx: ProcessTestCtx = .{};
    ctx.init(null);
    for (0..3) |_| _ = ctx.run(synth);
    send_note(engine, CLAP_EVENT_NOTE_ON, .{ .key = 60, .channel = 0, .note_id = 4 });
    for (0..3) |_| _ = ctx.run(synth);
    send_tuning(engine, .{ .key = 60, .channel = 0, .note_id = 4 }, 2.0);
    // Every voice of the key has the same tuning, or state_of fails.
    const got = try state_of(engine, 60);
    try std.testing.expectEqual(@as(u32, 2), got.voices);
    try std.testing.expectEqual(@as(f32, 2.0), got.tuning);
}

test "parameter events on the audio thread never wait for the UI thread" {
    const engine = try Engine.create(std.testing.allocator, 44100.0);
    defer engine.destroy(std.testing.allocator);
    var out_l: [BLOCK_SIZE]f32 = undefined;
    var out_r: [BLOCK_SIZE]f32 = undefined;
    engine.process(&out_l, &out_r, BLOCK_SIZE);

    const cutoff_id = @intFromEnum(param.ParamID.filter_cutoff);
    const reso_id = @intFromEnum(param.ParamID.filter_resonance);

    // The UI thread is in the middle of a write: it holds the lock.
    engine.param_state.mutex.lock();
    var pv = make_param_event(0, cutoff_id, 3000.0);
    handle_event(engine, &pv.header);
    engine.publish_params(); // returns at once instead of waiting
    try std.testing.expectEqual(@as(usize, 1), engine.part_at(0).rt_dirty_count);
    try std.testing.expectEqual(@as(f64, 3000.0), engine.part_at(0).params_local.values[cutoff_id]);
    engine.param_state.mutex.unlock();

    // A write of the UI in between is not lost, and neither is the event.
    engine.param_state.set_param(.filter_resonance, 0.6);
    engine.process(&out_l, &out_r, BLOCK_SIZE);
    try std.testing.expectEqual(@as(f64, 0.6), engine.part_at(0).params_local.values[reso_id]);
    try std.testing.expectEqual(@as(f64, 3000.0), engine.part_at(0).params_local.values[cutoff_id]);
    engine.publish_params();
    try std.testing.expectEqual(@as(usize, 0), engine.part_at(0).rt_dirty_count);
    const snap = engine.param_state.read_snapshot();
    try std.testing.expectEqual(@as(f64, 3000.0), snap.values[cutoff_id]);
    try std.testing.expectEqual(@as(f64, 0.6), snap.values[reso_id]);
}

/// A plugin as a host makes and starts it, through the factory and activate.
fn activated_plugin() !*const clap_plugin.clap_plugin_t {
    const plugin = clap_plugin.plugin_factory.create_plugin.?(&clap_plugin.plugin_factory, &test_host, "io.worldsynth.worldsynth") orelse return error.PluginCreateFailed;
    errdefer plugin.destroy.?(plugin);
    try std.testing.expect(plugin.init.?(plugin));
    try std.testing.expect(plugin.activate.?(plugin, 44100.0, 1, BLOCK_SIZE));
    return plugin;
}

fn end_plugin(plugin: *const clap_plugin.clap_plugin_t) void {
    plugin.deactivate.?(plugin);
    plugin.destroy.?(plugin);
}

/// One value of the host, whose list notes what the parameter held each
/// time the plugin came for it.
const WatchedValue = struct {
    event: clap_event_param_value_t,
    state: *param.ParamState,
    held: [4]f64 = @splat(0.0),
    times: usize = 0,

    fn size(_: *const clap_input_events_t) callconv(.c) u32 {
        return 1;
    }

    fn get(events: *const clap_input_events_t, _: u32) callconv(.c) ?*const clap_event_header_t {
        const self: *WatchedValue = @ptrCast(@alignCast(events.ctx.?));
        if (self.times < self.held.len) self.held[self.times] = self.state.latest_value(@intFromEnum(param.ParamID.filter_cutoff));
        self.times += 1;
        return &self.event.header;
    }
};

test "a value the host set goes to the window only once the parameter holds it, in process and in flush" {
    const plugin = try activated_plugin();
    defer end_plugin(plugin);
    const synth = clap_plugin.get_synth(plugin).?;
    synth.window_io.open.store(true, .release);
    defer synth.window_io.open.store(false, .release);
    const flush = @import("clap_params.zig").ext_params.flush.?;
    for ([_]f64{ 500.0, 900.0 }, [_]bool{ false, true }) |value, by_flush| {
        var watched = WatchedValue{ .event = make_param_event(0, param.host_number_of(0, .filter_cutoff), value), .state = &synth.engine.?.param_state };
        const list = clap_input_events_t{ .ctx = &watched, .size = WatchedValue.size, .get = WatchedValue.get };
        var ctx = ProcessTestCtx{};
        ctx.init(null);
        if (by_flush) {
            flush(plugin, @ptrCast(&list), @ptrCast(ctx.process.out_events.?));
        } else {
            ctx.process.in_events = &list;
            _ = plugin.process.?(plugin, @ptrCast(&ctx.process));
        }
        // Read once for the engine, and once more for the window.
        try std.testing.expectEqual(@as(usize, 2), watched.times);
        try std.testing.expect(watched.held[0] != value);
        try std.testing.expectEqual(value, watched.held[1]);
        try std.testing.expectEqual(value, synth.window_io.host_values.take().?.value);
        try std.testing.expect(synth.window_io.host_values.take() == null);
    }
}

test "flush on the audio thread returns while the window's thread is in the middle of a write" {
    const plugin = try activated_plugin();
    defer end_plugin(plugin);
    const engine = clap_plugin.get_synth(plugin).?.engine.?;
    const cutoff_id = @intFromEnum(param.ParamID.filter_cutoff);

    // The window's thread holds the lock until flush is back. The limit is
    // against hanging only: a flush that waits for the lock gets it then.
    const Window = struct {
        mutex: *std.Thread.Mutex,
        holds: std.Thread.ResetEvent = .{},
        flush_is_back: std.Thread.ResetEvent = .{},
        returned_meanwhile: bool = false,

        fn write(self: *@This()) void {
            self.mutex.lock();
            defer self.mutex.unlock();
            self.holds.set();
            self.flush_is_back.timedWait(30 * std.time.ns_per_s) catch return;
            self.returned_meanwhile = true;
        }
    };
    var window = Window{ .mutex = &engine.param_state.mutex };
    const thread = try std.Thread.spawn(.{}, Window.write, .{&window});
    window.holds.wait();

    const event = make_param_event(0, cutoff_id, 3000.0);
    const headers = [_]*const clap_event_header_t{&event.header};
    var list = MockEventList{ .headers = &headers };
    var ctx: ProcessTestCtx = .{};
    ctx.init(&list);
    clap_params.ext_params.flush.?(plugin, @ptrCast(&ctx.input_events), @ptrCast(&ctx.output_events));
    window.flush_is_back.set();
    thread.join();
    try std.testing.expect(window.returned_meanwhile);
    // The event is there for the next block, and goes out with it.
    try std.testing.expectEqual(@as(f64, 3000.0), engine.part_at(0).params_local.values[cutoff_id]);
    ctx.init(null);
    _ = plugin.process.?(plugin, @ptrCast(&ctx.process));
    try std.testing.expectEqual(@as(f64, 3000.0), engine.param_state.read_snapshot().values[cutoff_id]);
}

test "a call of the host with events inside it publishes the parameters once, not after each part of the block" {
    const plugin = try activated_plugin();
    defer end_plugin(plugin);
    const engine = clap_plugin.get_synth(plugin).?.engine.?;
    const cutoff_id = @intFromEnum(param.ParamID.filter_cutoff);
    var ctx: ProcessTestCtx = .{};
    ctx.init(null);
    _ = plugin.process.?(plugin, @ptrCast(&ctx.process));

    // Seven notes cut the block into eight parts, a new cutoff before each.
    var notes: [7]clap_event_note_t = undefined;
    var values: [8]clap_event_param_value_t = undefined;
    var headers: [15]*const clap_event_header_t = undefined;
    for (&values, 0..) |*value, i| {
        const at: u32 = @intCast(i * BLOCK_SIZE / 8);
        if (i > 0) {
            notes[i - 1] = make_note_event(at, CLAP_EVENT_NOTE_ON, @intCast(60 + i), 0.8);
            headers[2 * i - 1] = &notes[i - 1].header;
        }
        value.* = make_param_event(at, cutoff_id, 1000.0 + 100.0 * @as(f64, @floatFromInt(i)));
        headers[2 * i] = &value.header;
    }
    var list = MockEventList{ .headers = &headers };
    ctx.init(&list);
    const before = engine.param_state.read_snapshot().version;
    _ = plugin.process.?(plugin, @ptrCast(&ctx.process));
    const after = engine.param_state.read_snapshot();
    std.debug.print("\n    [audio thread] a block in eight parts: {d} publication(s)\n", .{after.version - before});
    try std.testing.expectEqual(@as(u32, 7), engine.voice_manager.active_count());
    try std.testing.expectEqual(@as(f64, 1700.0), after.values[cutoff_id]);
    try std.testing.expectEqual(before + 1, after.version);
}

test "the UI and the host write the same parameter: the value written last counts (#442 AC-2)" {
    const engine = try Engine.create(std.testing.allocator, 44100.0);
    defer engine.destroy(std.testing.allocator);
    var out_l: [BLOCK_SIZE]f32 = undefined;
    var out_r: [BLOCK_SIZE]f32 = undefined;
    engine.process(&out_l, &out_r, BLOCK_SIZE);
    const cutoff_id = @intFromEnum(param.ParamID.filter_cutoff);

    // The host's event waits: the UI held the lock at the end of the block.
    engine.param_state.mutex.lock();
    var host = make_param_event(0, cutoff_id, 3000.0);
    handle_event(engine, &host.header);
    engine.publish_params();
    engine.param_state.mutex.unlock();
    // Then the UI writes the same parameter: its value is the newer one.
    engine.param_state.set_param(.filter_cutoff, 500.0);
    engine.process(&out_l, &out_r, BLOCK_SIZE);
    try std.testing.expectEqual(@as(f64, 500.0), engine.part_at(0).params_local.values[cutoff_id]);
    engine.publish_params();
    try std.testing.expectEqual(@as(f64, 500.0), engine.param_state.read_snapshot().values[cutoff_id]);
    try std.testing.expectEqual(@as(usize, 0), engine.part_at(0).rt_dirty_count);

    // The other way round: the UI first, then the host; the host's counts.
    engine.param_state.set_param(.filter_cutoff, 700.0);
    engine.process(&out_l, &out_r, BLOCK_SIZE);
    host = make_param_event(0, cutoff_id, 1200.0);
    handle_event(engine, &host.header);
    engine.publish_params();
    engine.process(&out_l, &out_r, BLOCK_SIZE);
    try std.testing.expectEqual(@as(f64, 1200.0), engine.part_at(0).params_local.values[cutoff_id]);
    try std.testing.expectEqual(@as(f64, 1200.0), engine.param_state.read_snapshot().values[cutoff_id]);
}

test "the UI writes back the value the host's waiting event replaced: the UI's write is the newer one and counts (#442 AC-2)" {
    // A reset to the default, or a knob dragged back to where it was, while
    // the host's event waits for the lock: the published value is the one
    // the event replaced, as if nobody had written. Compared by value, the
    // older event was laid over it.
    const engine = try Engine.create(std.testing.allocator, 44100.0);
    defer engine.destroy(std.testing.allocator);
    var out_l: [BLOCK_SIZE]f32 = undefined;
    var out_r: [BLOCK_SIZE]f32 = undefined;
    const cutoff_id = @intFromEnum(param.ParamID.filter_cutoff);
    engine.param_state.set_param(.filter_cutoff, 500.0);
    engine.process(&out_l, &out_r, BLOCK_SIZE);
    try std.testing.expectEqual(@as(f64, 500.0), engine.part_at(0).params_local.values[cutoff_id]);

    // The host's event waits: the UI held the lock at the end of the block.
    engine.param_state.mutex.lock();
    var host = make_param_event(0, cutoff_id, 3000.0);
    handle_event(engine, &host.header);
    engine.publish_params();
    engine.param_state.mutex.unlock();
    try std.testing.expectEqual(@as(usize, 1), engine.part_at(0).rt_dirty_count);
    // Then the UI writes 500 again, the value the event replaced.
    engine.param_state.set_param(.filter_cutoff, 500.0);
    engine.process(&out_l, &out_r, BLOCK_SIZE);
    try std.testing.expectEqual(@as(f64, 500.0), engine.part_at(0).params_local.values[cutoff_id]);
    try std.testing.expectEqual(@as(usize, 0), engine.part_at(0).rt_dirty_count);
    engine.publish_params();
    try std.testing.expectEqual(@as(f64, 500.0), engine.param_state.read_snapshot().values[cutoff_id]);

    // A reset of the whole patch while an event waits: the reset is newer.
    engine.param_state.mutex.lock();
    host = make_param_event(0, cutoff_id, 2500.0);
    handle_event(engine, &host.header);
    engine.publish_params();
    engine.param_state.mutex.unlock();
    engine.param_state.reset_to_defaults();
    engine.process(&out_l, &out_r, BLOCK_SIZE);
    const default = param.ParamSnapshot.init_defaults().values[cutoff_id];
    try std.testing.expectEqual(default, engine.part_at(0).params_local.values[cutoff_id]);
    try std.testing.expectEqual(@as(usize, 0), engine.part_at(0).rt_dirty_count);

    // A whole state put in (the host's state, a preset) while an event waits,
    // holding the very value the event replaced: the state is newer.
    const whole = try std.testing.allocator.create(param.ParamState);
    defer std.testing.allocator.destroy(whole);
    whole.* = .{ .snapshots = undefined, .latest = undefined, .reading = undefined, .mutex = .{} };
    whole.init();
    engine.param_state.mutex.lock();
    host = make_param_event(0, cutoff_id, 2700.0);
    handle_event(engine, &host.header);
    engine.publish_params();
    engine.param_state.mutex.unlock();
    try std.testing.expectEqual(@as(usize, 1), engine.part_at(0).rt_dirty_count);
    engine.param_state.replace_with(whole);
    engine.process(&out_l, &out_r, BLOCK_SIZE);
    try std.testing.expectEqual(default, engine.part_at(0).params_local.values[cutoff_id]);
    try std.testing.expectEqual(@as(usize, 0), engine.part_at(0).rt_dirty_count);

    // A write of another parameter does not drop the event.
    engine.param_state.mutex.lock();
    host = make_param_event(0, cutoff_id, 1800.0);
    handle_event(engine, &host.header);
    engine.publish_params();
    engine.param_state.mutex.unlock();
    engine.param_state.set_param(.filter_resonance, 0.4);
    engine.process(&out_l, &out_r, BLOCK_SIZE);
    try std.testing.expectEqual(@as(f64, 1800.0), engine.part_at(0).params_local.values[cutoff_id]);
    engine.publish_params();
    try std.testing.expectEqual(@as(f64, 1800.0), engine.param_state.read_snapshot().values[cutoff_id]);
}

/// A value of its own for event `i`, within the range of parameter `id`.
fn own_value(id: usize, i: usize) f64 {
    return param.within_range(id, @as(f64, @floatFromInt(i + 1)) / 1024.0).?;
}

test "parameter events of the audio thread are not lost while the lock stays busy and another thread writes (#537)" {
    const engine = try Engine.create(std.testing.allocator, 44100.0);
    defer engine.destroy(std.testing.allocator);
    var out_l: [BLOCK_SIZE]f32 = undefined;
    var out_r: [BLOCK_SIZE]f32 = undefined;
    engine.process(&out_l, &out_r, BLOCK_SIZE);
    const base: u16 = 300;
    // The UI thread holds the lock through more events than the old queue held.
    engine.param_state.mutex.lock();
    for (0..300) |i| engine.set_param_rt(base + @as(u16, @intCast(i)), own_value(base + i, i));
    engine.publish_params();
    engine.param_state.mutex.unlock();
    // The UI writes something else; the audio thread takes the new state.
    engine.param_state.set_param(.filter_resonance, 0.6);
    engine.process(&out_l, &out_r, BLOCK_SIZE);
    for (0..300) |i| try std.testing.expectEqual(own_value(base + i, i), engine.part_at(0).params_local.values[base + i]);
    engine.publish_params();
    const snap = engine.param_state.read_snapshot();
    for (0..300) |i| try std.testing.expectEqual(own_value(base + i, i), snap.values[base + i]);
    try std.testing.expectEqual(@as(f64, 0.6), snap.values[@intFromEnum(param.ParamID.filter_resonance)]);
}

test "more parameter events than the queue holds keep their newest values" {
    const engine = try Engine.create(std.testing.allocator, 44100.0);
    defer engine.destroy(std.testing.allocator);
    const base: u16 = 300;
    for (0..168) |i| {
        engine.set_param_rt(base + @as(u16, @intCast(i % 200)), own_value(base + i, i));
    }
    engine.publish_params();
    const snap = engine.param_state.read_snapshot();
    for (0..168) |i| {
        try std.testing.expectEqual(own_value(base + i, i), snap.values[base + i]);
    }
}

test "handle_event MIDI NOTE_ON activates voice" {
    const engine = try Engine.create(std.testing.allocator, 44100.0);
    defer engine.destroy(std.testing.allocator);

    var midi = clap_event_midi_t{
        .header = .{
            .size = @sizeOf(clap_event_midi_t),
            .time = 0,
            .space_id = CLAP_CORE_EVENT_SPACE_ID,
            .type = CLAP_EVENT_MIDI,
            .flags = 0,
        },
        .port_index = 0,
        .data = .{ 0x90, 60, 127 }, // Note On, C4, vel=127
    };
    handle_event(engine, &midi.header);

    try std.testing.expectEqual(@as(u32, 1), engine.voice_manager.active_count());
}

test "handle_event ignores non-core space events" {
    const engine = try Engine.create(std.testing.allocator, 44100.0);
    defer engine.destroy(std.testing.allocator);

    var note = make_note_event(0, CLAP_EVENT_NOTE_ON, 60, 1.0);
    note.header.space_id = 999; // Non-core space
    handle_event(engine, &note.header);

    try std.testing.expectEqual(@as(u32, 0), engine.voice_manager.active_count());
}

test "handle_event rejects out-of-range key" {
    const engine = try Engine.create(std.testing.allocator, 44100.0);
    defer engine.destroy(std.testing.allocator);

    var note = make_note_event(0, CLAP_EVENT_NOTE_ON, -1, 1.0);
    handle_event(engine, &note.header);
    try std.testing.expectEqual(@as(u32, 0), engine.voice_manager.active_count());

    var note2 = make_note_event(0, CLAP_EVENT_NOTE_ON, 128, 1.0);
    handle_event(engine, &note2.header);
    try std.testing.expectEqual(@as(u32, 0), engine.voice_manager.active_count());
}

test "process: notes and MIDI split the block at their sample, parameter values and the transport do not (#537)" {
    const split = [_]u16{ CLAP_EVENT_NOTE_ON, CLAP_EVENT_NOTE_OFF, CLAP_EVENT_NOTE_CHOKE, 4, CLAP_EVENT_MIDI, 11, 12 };
    const whole = [_]u16{ CLAP_EVENT_PARAM_VALUE, CLAP_EVENT_PARAM_MOD, CLAP_EVENT_PARAM_GESTURE_BEGIN, CLAP_EVENT_PARAM_GESTURE_END, CLAP_EVENT_TRANSPORT };
    var hdr = clap_event_header_t{ .size = @sizeOf(clap_event_header_t), .time = 64, .space_id = CLAP_CORE_EVENT_SPACE_ID, .type = 0, .flags = 0 };
    for (split) |t| {
        hdr.type = t;
        try std.testing.expect(splits_block(&hdr));
    }
    for (whole) |t| {
        hdr.type = t;
        try std.testing.expect(!splits_block(&hdr));
    }
    // An event of another space is not known here: it keeps its sample.
    hdr.space_id = 7;
    hdr.type = CLAP_EVENT_PARAM_VALUE;
    try std.testing.expect(splits_block(&hdr));
}

test "AC-3: sample-accurate NOTE_ON at offset 64" {
    const synth = try create_test_synth();
    defer destroy_test_synth(synth);

    var note = make_note_event(64, CLAP_EVENT_NOTE_ON, 69, 1.0);
    var headers = [_]*const clap_event_header_t{&note.header};
    var mock = MockEventList{ .headers = &headers };
    var ctx: ProcessTestCtx = .{};
    ctx.init(&mock);

    const result = ctx.run(synth);
    try std.testing.expectEqual(CLAP_PROCESS_CONTINUE, result);

    // First 64 samples: silent (no voice active yet)
    for (ctx.out_l[0..64]) |s| {
        try std.testing.expectEqual(@as(f32, 0.0), s);
    }

    // After offset 64: voice active, should have audio
    var has_audio = false;
    for (ctx.out_l[64..BLOCK_SIZE]) |s| {
        if (s != 0.0) {
            has_audio = true;
            break;
        }
    }
    try std.testing.expect(has_audio);
}

test "AC-N1: 0 events silence when no voices" {
    const synth = try create_test_synth();
    defer destroy_test_synth(synth);

    var ctx: ProcessTestCtx = .{};
    ctx.init(null);

    const result = ctx.run(synth);
    try std.testing.expectEqual(CLAP_PROCESS_CONTINUE, result);

    for (ctx.out_l) |s| {
        try std.testing.expectEqual(@as(f32, 0.0), s);
    }
}

test "AC-N1: 0 events produces audio when voices active" {
    const synth = try create_test_synth();
    defer destroy_test_synth(synth);

    // Activate a voice via engine directly
    synth.engine.?.handle_midi_event(&[_]u8{ 0x90, 69, 127 });

    var ctx: ProcessTestCtx = .{};
    ctx.init(null);

    const result = ctx.run(synth);
    try std.testing.expectEqual(CLAP_PROCESS_CONTINUE, result);

    var has_audio = false;
    for (ctx.out_l) |s| {
        if (s != 0.0) {
            has_audio = true;
            break;
        }
    }
    try std.testing.expect(has_audio);
}

test "AC-N2: 1000 events no overflow" {
    const synth = try create_test_synth();
    defer destroy_test_synth(synth);

    // Create 1000 param events all at time 0
    var events: [1000]clap_event_param_value_t = undefined;
    var headers: [1000]*const clap_event_header_t = undefined;
    const cutoff_id = @intFromEnum(param.ParamID.filter_cutoff);
    for (&events, &headers, 0..) |*ev, *hdr, i| {
        ev.* = make_param_event(0, cutoff_id, @as(f64, @floatFromInt(i)));
        hdr.* = &ev.header;
    }

    var mock = MockEventList{ .headers = &headers };
    var ctx: ProcessTestCtx = .{};
    ctx.init(&mock);

    const result = ctx.run(synth);
    try std.testing.expectEqual(CLAP_PROCESS_CONTINUE, result);

    // Last event should have stuck
    const snap = synth.engine.?.param_state.read_snapshot();
    try std.testing.expectEqual(@as(f64, 999.0), snap.values[cutoff_id]);
}

test "process returns ERROR without engine" {
    const synth = try std.testing.allocator.create(clap_plugin.SynthPlugin);
    defer std.testing.allocator.destroy(synth);
    synth.* = .{
        .plugin = .{
            .desc = &clap_plugin.plugin_descriptor,
            .plugin_data = synth,
            .init = null,
            .destroy = null,
            .activate = null,
            .deactivate = null,
            .start_processing = null,
            .stop_processing = null,
            .reset = null,
            .process = null,
            .get_extension = null,
            .on_main_thread = null,
        },
        .host = &test_host,
        .engine = null,
        .sample_rate = 44100.0,
        .is_processing = false,
    };
    synth.init_params();

    var ctx: ProcessTestCtx = .{};
    ctx.init(null);
    const result = ctx.run(synth);
    try std.testing.expectEqual(CLAP_PROCESS_ERROR, result);
}

// ── Benchmarks ──────────────────────────────────────────────────

test "benchmark: process 0 events overhead" {
    const strict = builtin.mode == .ReleaseFast or builtin.mode == .ReleaseSmall;
    const synth = try create_test_synth();
    defer destroy_test_synth(synth);

    var ctx: ProcessTestCtx = .{};
    ctx.init(null);

    // Warmup
    const warmup: usize = if (strict) 2000 else 100;
    for (0..warmup) |_| _ = ctx.run(synth);

    const iterations: u64 = if (strict) 500_000 else 5_000;
    var timer = std.time.Timer.start() catch unreachable;
    for (0..iterations) |_| {
        _ = ctx.run(synth);
        std.mem.doNotOptimizeAway(&ctx.out_l);
    }
    const ns = timer.read() / iterations;

    const budget: u64 = if (builtin.mode == .Debug) 500_000 else 500;
    const pass = ns < budget;
    std.debug.print("\n[WP-082] process 0 events: {}ns (budget: {}ns, mode={s}) {s}\n", .{
        ns, budget, @tagName(builtin.mode), if (pass) "PASS" else "<<< FAIL >>>",
    });
    if (strict) try std.testing.expect(pass);
}

test "benchmark: process 1 event overhead" {
    const strict = builtin.mode == .ReleaseFast or builtin.mode == .ReleaseSmall;
    const synth = try create_test_synth();
    defer destroy_test_synth(synth);

    var pv = make_param_event(64, @intFromEnum(param.ParamID.filter_cutoff), 2000.0);
    var headers = [_]*const clap_event_header_t{&pv.header};
    var mock = MockEventList{ .headers = &headers };
    var ctx: ProcessTestCtx = .{};
    ctx.init(&mock);

    const warmup: usize = if (strict) 2000 else 100;
    for (0..warmup) |_| _ = ctx.run(synth);

    const iterations: u64 = if (strict) 500_000 else 5_000;
    var timer = std.time.Timer.start() catch unreachable;
    for (0..iterations) |_| {
        _ = ctx.run(synth);
        std.mem.doNotOptimizeAway(&ctx.out_l);
    }
    const ns = timer.read() / iterations;

    const budget: u64 = if (builtin.mode == .Debug) 600_000 else 600;
    const pass = ns < budget;
    std.debug.print("\n[WP-082] process 1 event: {}ns (budget: {}ns, mode={s}) {s}\n", .{
        ns, budget, @tagName(builtin.mode), if (pass) "PASS" else "<<< FAIL >>>",
    });
    if (strict) try std.testing.expect(pass);
}

test "benchmark: process 16 events overhead" {
    const strict = builtin.mode == .ReleaseFast or builtin.mode == .ReleaseSmall;
    const synth = try create_test_synth();
    defer destroy_test_synth(synth);

    var events: [16]clap_event_param_value_t = undefined;
    var headers: [16]*const clap_event_header_t = undefined;
    for (&events, &headers, 0..) |*ev, *hdr, i| {
        ev.* = make_param_event(@intCast(i * 8), @intFromEnum(param.ParamID.filter_cutoff), @as(f64, @floatFromInt(i)) * 100.0);
        hdr.* = &ev.header;
    }
    var mock = MockEventList{ .headers = &headers };
    var ctx: ProcessTestCtx = .{};
    ctx.init(&mock);

    const warmup: usize = if (strict) 2000 else 100;
    for (0..warmup) |_| _ = ctx.run(synth);

    const iterations: u64 = if (strict) 200_000 else 2_000;
    var timer = std.time.Timer.start() catch unreachable;
    for (0..iterations) |_| {
        _ = ctx.run(synth);
        std.mem.doNotOptimizeAway(&ctx.out_l);
    }
    const ns = timer.read() / iterations;

    const budget: u64 = if (builtin.mode == .Debug) 1_500_000 else 1_500;
    const pass = ns < budget;
    std.debug.print("\n[WP-082] process 16 events: {}ns (budget: {}ns, mode={s}) {s}\n", .{
        ns, budget, @tagName(builtin.mode), if (pass) "PASS" else "<<< FAIL >>>",
    });
    if (strict) try std.testing.expect(pass);
}

test "benchmark: handle_event dispatch latency" {
    const strict = builtin.mode == .ReleaseFast or builtin.mode == .ReleaseSmall;
    const engine = try Engine.create(std.testing.allocator, 44100.0);
    defer engine.destroy(std.testing.allocator);

    var pv = make_param_event(0, @intFromEnum(param.ParamID.filter_cutoff), 1000.0);

    const warmup: usize = if (strict) 5000 else 500;
    for (0..warmup) |_| handle_event(engine, &pv.header);

    const iterations: u64 = if (strict) 1_000_000 else 10_000;
    var timer = std.time.Timer.start() catch unreachable;
    for (0..iterations) |_| {
        handle_event(engine, &pv.header);
    }
    const ns = timer.read() / iterations;

    const budget: u64 = if (builtin.mode == .Debug) 100_000 else 100;
    const pass = ns < budget;
    std.debug.print("\n[WP-082] handle_event dispatch: {}ns (budget: {}ns, mode={s}) {s}\n", .{
        ns, budget, @tagName(builtin.mode), if (pass) "PASS" else "<<< FAIL >>>",
    });
    if (strict) try std.testing.expect(pass);
}

test "the plugin takes the song position of the host while its transport plays (#537)" {
    const synth = try create_test_synth();
    defer destroy_test_synth(synth);
    const engine = synth.engine.?;
    var ctx: ProcessTestCtx = .{};
    ctx.init(null);
    var transport = make_transport(0, CLAP_TRANSPORT_HAS_TEMPO | CLAP_TRANSPORT_HAS_BEATS_TIMELINE | CLAP_TRANSPORT_IS_PLAYING, 120.0);
    transport.song_pos_beats = @intFromFloat(10.75 * CLAP_BEATTIME_FACTOR);
    ctx.process.transport = &transport;
    _ = ctx.run(synth);
    try std.testing.expect(engine.host_playing);
    try std.testing.expectEqual(@as(f64, 10.75), engine.host_beat);
    // Stopped: the arpeggiator runs by its own count.
    transport.flags = CLAP_TRANSPORT_HAS_TEMPO | CLAP_TRANSPORT_HAS_BEATS_TIMELINE;
    _ = ctx.run(synth);
    try std.testing.expect(!engine.host_playing);
    // Playing without a timeline, and no transport at all: the same.
    transport.flags = CLAP_TRANSPORT_HAS_TEMPO | CLAP_TRANSPORT_IS_PLAYING;
    _ = ctx.run(synth);
    try std.testing.expect(!engine.host_playing);
    ctx.process.transport = null;
    _ = ctx.run(synth);
    try std.testing.expect(!engine.host_playing);
}

test "process: the host's sidechain reaches the vocoders' modulator, and nothing does once it routes none (#451)" {
    const synth = try create_test_synth();
    defer destroy_test_synth(synth);
    var ctx: ProcessTestCtx = .{};
    ctx.init(null);
    var side_l = [_]f32{0.25} ** BLOCK_SIZE;
    var side_r = [_]f32{0.75} ** BLOCK_SIZE;
    var side_ptrs = [2][*]f32{ &side_l, &side_r };
    var side = clap_audio_buffer_t{ .data32 = @ptrCast(&side_ptrs), .data64 = null, .channel_count = 2, .latency = 0, .constant_mask = 0 };
    ctx.process.audio_inputs = @ptrCast(&side);
    ctx.process.audio_inputs_count = 1;
    _ = ctx.run(synth);
    const engine = synth.engine.?;
    const heard = engine.modulator().?;
    try std.testing.expectEqual(@as(f32, 0.5), heard[0]);
    try std.testing.expectEqual(@as(f32, 0.5), heard[BLOCK_SIZE - 1]);
    // The host takes the sidechain away.
    ctx.process.audio_inputs = null;
    ctx.process.audio_inputs_count = 0;
    _ = ctx.run(synth);
    try std.testing.expect(engine.modulator() == null);
}
