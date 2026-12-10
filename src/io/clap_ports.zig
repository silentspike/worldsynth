const std = @import("std");
const clap_plugin = @import("clap_plugin.zig");
const clap_multi_out = @import("clap_multi_out.zig");

// ── CLAP Audio/Note Ports (WP-080 + WP-087) ────────────────────
// 9 Stereo Audio Outputs (1 Main + 8 Aux), 1 MIDI/CLAP Note Input.
// Extensions: clap.audio-ports, clap.note-ports.

// ── Extension IDs ────────────────────────────────────────────────

pub const CLAP_EXT_AUDIO_PORTS: [*:0]const u8 = "clap.audio-ports";
pub const CLAP_EXT_NOTE_PORTS: [*:0]const u8 = "clap.note-ports";

// ── Constants ────────────────────────────────────────────────────

pub const CLAP_AUDIO_PORT_IS_MAIN: u32 = 1 << 0;
pub const CLAP_NOTE_DIALECT_CLAP: u32 = 1 << 0;
pub const CLAP_NOTE_DIALECT_MIDI: u32 = 1 << 1;
/// MIDI with MPE (#541): member channels carry the bend, pressure and
/// controller 74 of their note (engine/mpe.zig, with MPE switched on).
pub const CLAP_NOTE_DIALECT_MIDI_MPE: u32 = 1 << 2;
pub const CLAP_INVALID_ID: u32 = 0xFFFFFFFF;

// ── Audio Port Types ─────────────────────────────────────────────

const CLAP_PORT_STEREO: [*:0]const u8 = "stereo";

// ── C-Types ──────────────────────────────────────────────────────

pub const clap_audio_port_info_t = extern struct {
    id: u32,
    name: [clap_plugin.CLAP_NAME_SIZE]u8,
    flags: u32,
    channel_count: u32,
    port_type: ?[*:0]const u8,
    in_place_pair: u32,
};

pub const clap_note_port_info_t = extern struct {
    id: u32,
    supported_dialects: u32,
    preferred_dialect: u32,
    name: [clap_plugin.CLAP_NAME_SIZE]u8,
};

pub const clap_plugin_audio_ports_t = extern struct {
    count: ?*const fn (*const clap_plugin.clap_plugin_t, bool) callconv(.c) u32,
    get: ?*const fn (*const clap_plugin.clap_plugin_t, u32, bool, *clap_audio_port_info_t) callconv(.c) bool,
};

pub const clap_plugin_note_ports_t = extern struct {
    count: ?*const fn (*const clap_plugin.clap_plugin_t, bool) callconv(.c) u32,
    get: ?*const fn (*const clap_plugin.clap_plugin_t, u32, bool, *clap_note_port_info_t) callconv(.c) bool,
};

// ── Extension Instances ──────────────────────────────────────────

pub const ext_audio_ports = clap_plugin_audio_ports_t{
    .count = audio_ports_count,
    .get = audio_ports_get,
};

pub const ext_note_ports = clap_plugin_note_ports_t{
    .count = note_ports_count,
    .get = note_ports_get,
};

// ── Audio Ports: 1 stereo sidechain input, 9 stereo outputs (1 Main + 8 Aux) ──

/// The sidechain: what the vocoders hear (#451). Not a main port: a host
/// routes something into it only when asked to; nothing routed, nothing
/// heard.
pub const SIDECHAIN_PORT_ID: u32 = 100;

fn audio_ports_count(_: *const clap_plugin.clap_plugin_t, is_input: bool) callconv(.c) u32 {
    return if (is_input) 1 else clap_multi_out.AUDIO_OUTPUT_COUNT;
}

fn audio_ports_get(_: *const clap_plugin.clap_plugin_t, index: u32, is_input: bool, info: *clap_audio_port_info_t) callconv(.c) bool {
    if (is_input) {
        if (index != 0) return false;
        info.* = .{
            .id = SIDECHAIN_PORT_ID,
            .name = [_]u8{0} ** clap_plugin.CLAP_NAME_SIZE,
            .flags = 0,
            .channel_count = 2,
            .port_type = CLAP_PORT_STEREO,
            .in_place_pair = CLAP_INVALID_ID,
        };
        const name = "Sidechain (vocoder modulator)";
        @memcpy(info.name[0..name.len], name);
        return true;
    }
    return clap_multi_out.get_audio_port_info(index, info);
}

// ── Note Ports: 1 MIDI+CLAP input, 0 outputs ────────────────────

fn note_ports_count(_: *const clap_plugin.clap_plugin_t, is_input: bool) callconv(.c) u32 {
    return if (is_input) 1 else 0;
}

fn note_ports_get(_: *const clap_plugin.clap_plugin_t, index: u32, is_input: bool, info: *clap_note_port_info_t) callconv(.c) bool {
    if (!is_input or index != 0) return false;
    info.* = std.mem.zeroes(clap_note_port_info_t);
    info.id = 0;
    info.supported_dialects = CLAP_NOTE_DIALECT_CLAP | CLAP_NOTE_DIALECT_MIDI | CLAP_NOTE_DIALECT_MIDI_MPE;
    info.preferred_dialect = CLAP_NOTE_DIALECT_CLAP;
    clap_plugin.copy_name(&info.name, "MIDI In");
    return true;
}

// ── Tests ────────────────────────────────────────────────────────

fn make_dummy_plugin() clap_plugin.clap_plugin_t {
    return .{
        .desc = &clap_plugin.plugin_descriptor,
        .plugin_data = null,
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
    };
}

test "AC-1: audio ports count: 1 in (the sidechain, #451), 9 out" {
    const p = make_dummy_plugin();
    try std.testing.expectEqual(@as(u32, 1), ext_audio_ports.count.?(&p, true));
    try std.testing.expectEqual(@as(u32, 9), ext_audio_ports.count.?(&p, false));
}

test "AC-2: audio port info: stereo, main, channel_count=2" {
    const p = make_dummy_plugin();
    var info: clap_audio_port_info_t = undefined;
    try std.testing.expect(ext_audio_ports.get.?(&p, 0, false, &info));
    try std.testing.expectEqual(@as(u32, 0), info.id);
    try std.testing.expectEqual(@as(u32, 2), info.channel_count);
    try std.testing.expectEqual(CLAP_AUDIO_PORT_IS_MAIN, info.flags);
    try std.testing.expectEqual(CLAP_INVALID_ID, info.in_place_pair);
    try std.testing.expectEqualStrings("stereo", std.mem.span(info.port_type.?));
    // Name starts with "Main"
    try std.testing.expectEqual(@as(u8, 'M'), info.name[0]);
    try std.testing.expectEqual(@as(u8, 'a'), info.name[1]);
}

test "AC-3: note ports count: 1 in, 0 out" {
    const p = make_dummy_plugin();
    try std.testing.expectEqual(@as(u32, 1), ext_note_ports.count.?(&p, true));
    try std.testing.expectEqual(@as(u32, 0), ext_note_ports.count.?(&p, false));
}

test "AC-4: note port info: CLAP+MIDI dialect, preferred=CLAP" {
    const p = make_dummy_plugin();
    var info: clap_note_port_info_t = undefined;
    try std.testing.expect(ext_note_ports.get.?(&p, 0, true, &info));
    try std.testing.expectEqual(@as(u32, 0), info.id);
    try std.testing.expectEqual(CLAP_NOTE_DIALECT_CLAP | CLAP_NOTE_DIALECT_MIDI | CLAP_NOTE_DIALECT_MIDI_MPE, info.supported_dialects);
    try std.testing.expectEqual(CLAP_NOTE_DIALECT_CLAP, info.preferred_dialect);
    try std.testing.expectEqual(@as(u8, 'M'), info.name[0]); // "MIDI In"
}

test "the sidechain: one stereo input that is not a main port, for the vocoders (#451)" {
    const p = make_dummy_plugin();
    try std.testing.expectEqual(@as(u32, 1), ext_audio_ports.count.?(&p, true));
    var info: clap_audio_port_info_t = undefined;
    try std.testing.expect(ext_audio_ports.get.?(&p, 0, true, &info));
    try std.testing.expectEqual(SIDECHAIN_PORT_ID, info.id);
    try std.testing.expectEqual(@as(u32, 2), info.channel_count);
    try std.testing.expectEqual(@as(u32, 0), info.flags); // not CLAP_AUDIO_PORT_IS_MAIN
    try std.testing.expectEqual(CLAP_INVALID_ID, info.in_place_pair);
    try std.testing.expect(std.mem.startsWith(u8, &info.name, "Sidechain"));
}

test "AC-N1: get with invalid index returns false" {
    const p = make_dummy_plugin();
    var audio_info: clap_audio_port_info_t = undefined;
    try std.testing.expect(!ext_audio_ports.get.?(&p, 9, false, &audio_info)); // >= 9 invalid
    try std.testing.expect(!ext_audio_ports.get.?(&p, 1, true, &audio_info)); // one input: the sidechain

    var note_info: clap_note_port_info_t = undefined;
    try std.testing.expect(!ext_note_ports.get.?(&p, 1, true, &note_info));
    try std.testing.expect(!ext_note_ports.get.?(&p, 0, false, &note_info));
}
