const std = @import("std");
const builtin = @import("builtin");
const clap_process = @import("clap_process.zig");
const voice = @import("../dsp/voice.zig");
const voice_mod = @import("../engine/voice_mod.zig");

// ── CLAP Per-Note Modulation (WP-085, #541) ─────────────────────────
// Polyphonic note expressions: CLAP event type 4 (NOTE_EXPRESSION) goes to
// every voice the event names (note_id, channel and key, -1 for any). It was type
// 6, which is PARAM_MOD: a host's note expressions went nowhere and a
// parameter modulation would have been read as one (#537).
//
// Since #541 each voice hears them (engine/voice_mod.zig), glided: tuning
// bends the note, vibrato is the depth of a sine on its pitch (voice_mod.zig,
// VIBRATO_HZ), volume and expression (squared, as CC 11) set its level, pan
// its place, pressure and brightness are sources of the matrix (pressure as
// AT, brightness as Slide).

// ── CLAP Note Expression Constants ─────────────────────────────────

pub const CLAP_EVENT_NOTE_EXPRESSION: u16 = 4;

pub const CLAP_NOTE_EXPRESSION_VOLUME: i32 = 0;
pub const CLAP_NOTE_EXPRESSION_PAN: i32 = 1;
pub const CLAP_NOTE_EXPRESSION_TUNING: i32 = 2;
pub const CLAP_NOTE_EXPRESSION_VIBRATO: i32 = 3;
pub const CLAP_NOTE_EXPRESSION_EXPRESSION: i32 = 4;
pub const CLAP_NOTE_EXPRESSION_BRIGHTNESS: i32 = 5;
pub const CLAP_NOTE_EXPRESSION_PRESSURE: i32 = 6;

// ── CLAP Note Expression Event ─────────────────────────────────────

pub const clap_event_note_expression_t = extern struct {
    header: clap_process.clap_event_header_t,
    expression_id: i32,
    note_id: i32,
    port_index: i16,
    channel: i16,
    key: i16,
    _reserved: i16 = 0,
    value: f64,
};

// ── Voice Lookup ───────────────────────────────────────────────────

/// Find a voice by note_id (preferred) or key fallback.
/// Linear scan over 128 voices — fast enough for RT (< 100ns).
pub fn find_voice_by_note(pool: *const voice.VoicePool, note_id: i32, key: i16) ?voice.VoiceIndex {
    // Prefer note_id match (CLAP best practice)
    if (note_id >= 0) {
        for (&pool.hot, &pool.cold, 0..) |*hot_chunk, *cold_chunk, ci| {
            for (0..voice.CHUNK_SIZE) |si| {
                if (hot_chunk.active[si] and cold_chunk.note_id[si] == note_id) {
                    return @intCast(ci * voice.CHUNK_SIZE + si);
                }
            }
        }
    }

    // Fallback: match by key (MIDI note number)
    if (key >= 0 and key <= 127) {
        const note_u8: u8 = @intCast(key);
        for (&pool.hot, &pool.cold, 0..) |*hot_chunk, *cold_chunk, ci| {
            for (0..voice.CHUNK_SIZE) |si| {
                if (hot_chunk.active[si] and cold_chunk.note[si] == note_u8) {
                    return @intCast(ci * voice.CHUNK_SIZE + si);
                }
            }
        }
    }

    return null;
}

// ── Expression Handler ─────────────────────────────────────────────

/// Whether an event names the voice in chunk `c`, slot `s`: by the id of
/// its note, its channel and its key, each that is given (-1 is any). The
/// channel was not looked at: what a host sent to the notes of one channel
/// moved those of every channel. An id names the voices that carry it, not
/// one without any on the same key.
fn names_voice(pool: *const voice.VoicePool, c: usize, s: usize, event: *const clap_event_note_expression_t) bool {
    if (!pool.hot[c].active[s] or event.key > 127) return false;
    const cold = &pool.cold[c];
    if (event.note_id >= 0 and cold.note_id[s] != event.note_id) return false;
    const key: ?u7 = if (event.key < 0) null else @intCast(event.key);
    return cold.is_named(s, key, event.note_id, event.channel);
}

/// Apply a CLAP note expression event to every voice it names: one note
/// id, or every voice of a key, or of every key. It went to the first
/// voice found, so a chord of the same key or a wildcard moved one voice.
/// Silently ignores unknown expression IDs or missing voices.
pub fn handle_note_expression(pool: *const voice.VoicePool, mods: *voice_mod.VoiceMods, event: *const clap_event_note_expression_t) void {
    const which: voice_mod.VoiceMods.Expression = switch (event.expression_id) {
        CLAP_NOTE_EXPRESSION_VOLUME => .volume,
        CLAP_NOTE_EXPRESSION_PAN => .pan,
        CLAP_NOTE_EXPRESSION_TUNING => .tuning,
        CLAP_NOTE_EXPRESSION_VIBRATO => .vibrato,
        CLAP_NOTE_EXPRESSION_EXPRESSION => .expression,
        CLAP_NOTE_EXPRESSION_BRIGHTNESS => .brightness,
        CLAP_NOTE_EXPRESSION_PRESSURE => .pressure,
        else => return,
    };
    // Held to its range once for the event, not for each voice it names.
    const value = voice_mod.VoiceMods.expression_value(which, event.value) orelse return;
    for (0..pool.hot.len) |c| {
        for (0..voice.CHUNK_SIZE) |s| {
            if (!names_voice(pool, c, s, event)) continue;
            // Also the next one: a note has a voice in every layer it plays
            // in, all with its id. (The search ended with the first.)
            mods.set_expression_value(c * voice.CHUNK_SIZE + s, which, value);
        }
    }
}

// ── Tests ───────────────────────────────────────────────────────────

fn make_test_pool() voice.VoicePool {
    var pool: voice.VoicePool = undefined;
    pool.init();
    return pool;
}

fn activate_voice(pool: *voice.VoicePool, idx: u7, note: u8, note_id: i32) void {
    const loc = voice.VoicePool.voice_loc(idx);
    pool.hot[loc.chunk].active[loc.slot] = true;
    pool.cold[loc.chunk].note[loc.slot] = note;
    pool.cold[loc.chunk].note_id[loc.slot] = note_id;
    pool.cold[loc.chunk].host_channel[loc.slot] = 0;
}

fn make_expression_event(expression_id: i32, note_id: i32, key: i16, value: f64) clap_event_note_expression_t {
    return .{
        .header = .{
            .size = @sizeOf(clap_event_note_expression_t),
            .time = 0,
            .space_id = clap_process.CLAP_CORE_EVENT_SPACE_ID,
            .type = CLAP_EVENT_NOTE_EXPRESSION,
            .flags = 0,
        },
        .expression_id = expression_id,
        .note_id = note_id,
        .port_index = 0,
        .channel = 0,
        .key = key,
        .value = value,
    };
}

fn test_mods() !*voice_mod.VoiceMods {
    const m = try std.testing.allocator.create(voice_mod.VoiceMods);
    m.* = .{};
    m.init(48_000.0);
    return m;
}

test "AC-1: pressure expression is the voice's pressure" {
    var pool = make_test_pool();
    const mods = try test_mods();
    defer std.testing.allocator.destroy(mods);
    activate_voice(&pool, 0, 60, 42);

    var event = make_expression_event(CLAP_NOTE_EXPRESSION_PRESSURE, 42, 60, 0.75);
    handle_note_expression(&pool, mods, &event);

    try std.testing.expectApproxEqAbs(@as(f32, 0.75), mods.voices[0].pressure.target, 1e-6);
}

test "AC-2: brightness expression is the voice's slide" {
    var pool = make_test_pool();
    const mods = try test_mods();
    defer std.testing.allocator.destroy(mods);
    activate_voice(&pool, 0, 60, 42);

    var event = make_expression_event(CLAP_NOTE_EXPRESSION_BRIGHTNESS, 42, 60, 0.5);
    handle_note_expression(&pool, mods, &event);

    try std.testing.expectApproxEqAbs(@as(f32, 0.5), mods.voices[0].slide.target, 1e-6);
}

test "AC-3: tuning, volume, expression, pan and vibrato reach the voice in their units" {
    var pool = make_test_pool();
    const mods = try test_mods();
    defer std.testing.allocator.destroy(mods);
    activate_voice(&pool, 0, 60, 42);

    var event = make_expression_event(CLAP_NOTE_EXPRESSION_TUNING, 42, 60, -7.5);
    handle_note_expression(&pool, mods, &event);
    try std.testing.expectApproxEqAbs(@as(f32, -7.5), mods.voices[0].bend.target, 1e-6);
    event = make_expression_event(CLAP_NOTE_EXPRESSION_VOLUME, 42, 60, 2.0);
    handle_note_expression(&pool, mods, &event);
    event = make_expression_event(CLAP_NOTE_EXPRESSION_EXPRESSION, 42, 60, 0.5);
    handle_note_expression(&pool, mods, &event);
    // Volume times expression squared, as CC 11 does.
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), mods.voices[0].volume.target, 1e-6);
    event = make_expression_event(CLAP_NOTE_EXPRESSION_PAN, 42, 60, 0.0);
    handle_note_expression(&pool, mods, &event);
    try std.testing.expectEqual(@as(f32, 0.0), mods.voices[0].pan.target);
    event = make_expression_event(CLAP_NOTE_EXPRESSION_VIBRATO, 42, 60, 1.5);
    handle_note_expression(&pool, mods, &event);
    try std.testing.expectEqual(@as(f32, 1.0), mods.voices[0].vibrato.target);
}

test "AC-N1: expression on non-existent voice is ignored" {
    var pool = make_test_pool();
    const mods = try test_mods();
    defer std.testing.allocator.destroy(mods);
    // No voices active

    var event = make_expression_event(CLAP_NOTE_EXPRESSION_PRESSURE, 99, 60, 1.0);
    handle_note_expression(&pool, mods, &event);

    // No crash, no change
    try std.testing.expectEqual(@as(f32, 0.0), mods.voices[0].pressure.target);
}

test "find_voice by note_id" {
    var pool = make_test_pool();
    activate_voice(&pool, 5, 60, 42);
    activate_voice(&pool, 10, 72, 99);

    try std.testing.expectEqual(@as(?voice.VoiceIndex, 5), find_voice_by_note(&pool, 42, -1));
    try std.testing.expectEqual(@as(?voice.VoiceIndex, 10), find_voice_by_note(&pool, 99, -1));
}

test "find_voice by key fallback" {
    var pool = make_test_pool();
    activate_voice(&pool, 3, 48, -1); // MIDI voice, no note_id

    // note_id=-1 won't match, falls back to key
    try std.testing.expectEqual(@as(?voice.VoiceIndex, 3), find_voice_by_note(&pool, -1, 48));
}

test "find_voice prefers note_id over key" {
    var pool = make_test_pool();
    activate_voice(&pool, 0, 60, 42); // note_id 42, key 60
    activate_voice(&pool, 1, 60, 43); // note_id 43, key 60

    // Should match note_id 43, not first key=60
    try std.testing.expectEqual(@as(?voice.VoiceIndex, 1), find_voice_by_note(&pool, 43, 60));
}

test "expression clamps value to 0..1 for pressure/brightness" {
    var pool = make_test_pool();
    const mods = try test_mods();
    defer std.testing.allocator.destroy(mods);
    activate_voice(&pool, 0, 60, 42);

    // Over 1.0 → clamped to 1.0
    var event = make_expression_event(CLAP_NOTE_EXPRESSION_PRESSURE, 42, 60, 2.5);
    handle_note_expression(&pool, mods, &event);
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), mods.voices[0].pressure.target, 1e-6);

    // Negative → clamped to 0.0
    event = make_expression_event(CLAP_NOTE_EXPRESSION_BRIGHTNESS, 42, 60, -0.5);
    handle_note_expression(&pool, mods, &event);
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), mods.voices[0].slide.target, 1e-6);
}

// ── Benchmarks ──────────────────────────────────────────────────────

test "benchmark: event dispatch latency" {
    const strict = builtin.mode == .ReleaseFast or builtin.mode == .ReleaseSmall;
    var pool = make_test_pool();
    const mods = try test_mods();
    defer std.testing.allocator.destroy(mods);
    activate_voice(&pool, 0, 60, 42);

    var event = make_expression_event(CLAP_NOTE_EXPRESSION_PRESSURE, 42, 60, 0.5);

    const warmup: usize = if (strict) 5000 else 500;
    for (0..warmup) |_| handle_note_expression(&pool, mods, &event);

    const iterations: u64 = if (strict) 1_000_000 else 10_000;
    var timer = std.time.Timer.start() catch unreachable;
    for (0..iterations) |_| {
        handle_note_expression(&pool, mods, &event);
    }
    const ns = timer.read() / iterations;

    const budget: u64 = if (builtin.mode == .Debug) 100_000 else 150;
    const pass = ns < budget;
    std.debug.print("\n[WP-085] expression dispatch: {}ns (budget: {}ns, mode={s}) {s}\n", .{
        ns, budget, @tagName(builtin.mode), if (pass) "PASS" else "<<< FAIL >>>",
    });
    if (strict) try std.testing.expect(pass);
}

test "benchmark: voice lookup 64 voices" {
    const strict = builtin.mode == .ReleaseFast or builtin.mode == .ReleaseSmall;
    var pool = make_test_pool();
    // Fill all 64 voices
    for (0..64) |i| {
        activate_voice(&pool, @intCast(i), @intCast(36 + i % 88), @intCast(i));
    }

    const warmup: usize = if (strict) 5000 else 500;
    for (0..warmup) |_| _ = find_voice_by_note(&pool, 63, -1);

    const iterations: u64 = if (strict) 1_000_000 else 10_000;
    var timer = std.time.Timer.start() catch unreachable;
    for (0..iterations) |_| {
        std.mem.doNotOptimizeAway(find_voice_by_note(&pool, 63, -1));
    }
    const ns = timer.read() / iterations;

    const budget: u64 = if (builtin.mode == .Debug) 100_000 else 100;
    const pass = ns < budget;
    std.debug.print("\n[WP-085] voice lookup 64V: {}ns (budget: {}ns, mode={s}) {s}\n", .{
        ns, budget, @tagName(builtin.mode), if (pass) "PASS" else "<<< FAIL >>>",
    });
    if (strict) try std.testing.expect(pass);
}

test "benchmark: burst 64 expressions" {
    const strict = builtin.mode == .ReleaseFast or builtin.mode == .ReleaseSmall;
    var pool = make_test_pool();
    const mods = try test_mods();
    defer std.testing.allocator.destroy(mods);
    for (0..64) |i| {
        activate_voice(&pool, @intCast(i), @intCast(36 + i % 88), @intCast(i));
    }

    var events: [64]clap_event_note_expression_t = undefined;
    for (&events, 0..) |*ev, i| {
        ev.* = make_expression_event(CLAP_NOTE_EXPRESSION_PRESSURE, @intCast(i), -1, 0.5);
    }

    const warmup: usize = if (strict) 2000 else 100;
    for (0..warmup) |_| {
        for (&events) |*ev| handle_note_expression(&pool, mods, ev);
    }

    const iterations: u64 = if (strict) 200_000 else 2_000;
    var timer = std.time.Timer.start() catch unreachable;
    for (0..iterations) |_| {
        for (&events) |*ev| handle_note_expression(&pool, mods, ev);
    }
    const total_ns = timer.read() / iterations;

    const budget: u64 = if (builtin.mode == .Debug) 500_000 else 5000;
    const pass = total_ns < budget;
    std.debug.print("\n[WP-085] burst 64 expressions: {}ns (budget: {}ns, mode={s}) {s}\n", .{
        total_ns, budget, @tagName(builtin.mode), if (pass) "PASS" else "<<< FAIL >>>",
    });
    if (strict) try std.testing.expect(pass);
}

test "note expressions: the event type is CLAP's 4, not PARAM_MOD's 6 (#537)" {
    try std.testing.expectEqual(@as(u16, 4), CLAP_EVENT_NOTE_EXPRESSION);
    try std.testing.expect(CLAP_EVENT_NOTE_EXPRESSION != clap_process.CLAP_EVENT_PARAM_MOD);
}

test "note expressions: a key reaches every voice of it, -1 every voice, a note id only its own (#537)" {
    var pool = make_test_pool();
    const mods = try test_mods();
    defer std.testing.allocator.destroy(mods);
    activate_voice(&pool, 0, 60, -1);
    activate_voice(&pool, 9, 60, -1);
    activate_voice(&pool, 17, 64, -1);
    activate_voice(&pool, 30, 67, 42);
    var ev = clap_event_note_expression_t{
        .header = .{ .size = @sizeOf(clap_event_note_expression_t), .time = 0, .space_id = 0, .type = CLAP_EVENT_NOTE_EXPRESSION, .flags = 0 },
        .expression_id = CLAP_NOTE_EXPRESSION_PRESSURE,
        .note_id = -1,
        .port_index = -1,
        .channel = -1,
        .key = 60,
        .value = 0.5,
    };
    handle_note_expression(&pool, mods, &ev);
    try std.testing.expectEqual(@as(f32, 0.5), mods.voices[0].pressure.target);
    try std.testing.expectEqual(@as(f32, 0.5), mods.voices[9].pressure.target);
    try std.testing.expectEqual(@as(f32, 0.0), mods.voices[17].pressure.target);
    ev.note_id = 42;
    ev.key = -1;
    ev.value = 0.25;
    handle_note_expression(&pool, mods, &ev);
    try std.testing.expectEqual(@as(f32, 0.25), mods.voices[30].pressure.target);
    try std.testing.expectEqual(@as(f32, 0.5), mods.voices[0].pressure.target);
    ev.note_id = -1;
    ev.value = 0.75;
    handle_note_expression(&pool, mods, &ev);
    for ([_]usize{ 0, 9, 17, 30 }) |idx| try std.testing.expectEqual(@as(f32, 0.75), mods.voices[idx].pressure.target);
}
