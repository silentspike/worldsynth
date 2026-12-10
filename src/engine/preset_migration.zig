const std = @import("std");
const flatbuf = @import("../io/flatbuf.zig");
const param = @import("param.zig");
const formant_mod = @import("../dsp/formant_filter.zig");

// -- Preset Schema Migration (WP-070) -----------------------------------------
// Versioned schema migrations for long-term preset compatibility.
// Each version bump adds a migration function that sets new fields to sensible
// defaults. migrate() chains all necessary migrations: v1→v2→v3→...
// Always forward-compatible: old presets load via migration, new presets are
// created at CURRENT_VERSION.

pub const CURRENT_VERSION: u16 = flatbuf.SCHEMA_VERSION; // 4

pub const MigrationError = error{UnknownVersion};

/// Migrate a preset from its current version to CURRENT_VERSION.
/// Applies all intermediate migrations in sequence.
/// Returns error.UnknownVersion if the preset version is not recognized.
pub fn migrate(preset: *flatbuf.PresetSchema) MigrationError!void {
    if (preset.version > CURRENT_VERSION) return error.UnknownVersion;
    while (preset.version < CURRENT_VERSION) {
        switch (preset.version) {
            1 => migrate_v1_to_v2(preset),
            2 => migrate_v2_to_v3(preset),
            3 => migrate_v3_to_v4(preset),
            else => return error.UnknownVersion,
        }
    }
}

/// v1→v2: Added pitch_bend_range (default 2.0 semitones) and glide_time
/// (default 0.0 — no portamento).
fn migrate_v1_to_v2(preset: *flatbuf.PresetSchema) void {
    preset.pitch_bend_range = 2.0;
    preset.glide_time = 0.0;
    preset.version = 2;
}

/// v2→v3 (WP-193): Added Morph-Scenes (4 Corner-Scenes + morph_x/y/enable).
/// Alte Presets haben alle Scenes inactive, Morph-Enable off, morph_x/y = 0.
fn migrate_v2_to_v3(preset: *flatbuf.PresetSchema) void {
    for (&preset.scenes) |*scene| {
        scene.* = std.mem.zeroes(flatbuf.SceneEntry);
    }
    preset.morph_x = 0.0;
    preset.morph_y = 0.0;
    preset.morph_enable = 0.0;
    preset.version = 3;
}

/// v3→v4 (WP-513): the layout is the same; what changes is what the voice's
/// formant filter makes of its values, and those are the parameters the
/// state holds by name (clap_state), brought over there with
/// `migrate_formant_values` for a state from before FORMANT_SCHEMA.
fn migrate_v3_to_v4(preset: *flatbuf.PresetSchema) void {
    preset.version = 4;
}

/// The first version of the state whose voice formant filter takes its vowel
/// from the morph, its place from the cutoff and its sharpness from the
/// resonance. The preset file counts its versions by itself
/// (presets/format.zig, FORMANT_FORMAT): states of schema 3 were written
/// with the filter of before.
pub const FORMANT_SCHEMA: u16 = 4;

/// The places of the values formant_filter.migrate_legacy brings over.
pub const FORMANT_LEGACY_IDS = formant_mod.LegacyIds{
    .filter_type = @intFromEnum(param.ParamID.filter_type),
    .cutoff = @intFromEnum(param.ParamID.filter_cutoff),
    .resonance = @intFromEnum(param.ParamID.filter_resonance),
    .morph = @intFromEnum(param.ParamID.filter_morph),
    .keytrack = @intFromEnum(param.ParamID.filter_keytrack),
    .fenv_amount = @intFromEnum(param.ParamID.fenv_amount),
    .matrix_base = param.MOD_MATRIX_BASE,
    .matrix_stride = param.MOD_MATRIX_SLOT_STRIDE,
    .matrix_slots = param.MOD_MATRIX_SLOT_COUNT,
};

/// The values of a layer from before that filter (all PARAM_COUNT,
/// indexed by parameter id; f32 in the preset files, f64 in the plugin's
/// state), brought to the formant filter of now. One formula for both.
pub fn migrate_formant_values(comptime T: type, values: *[param.PARAM_COUNT]T) void {
    formant_mod.migrate_legacy(T, values, FORMANT_LEGACY_IDS);
}

/// A layer's state from before FORMANT_SCHEMA, brought over in place.
pub fn migrate_formant_state(state: *param.ParamState) void {
    // A copy: `read_snapshot` is the audio thread's alone (WP-533).
    var before: param.ParamSnapshot = undefined;
    state.copy_latest(&before);
    var values = before.values;
    migrate_formant_values(f64, &values);
    // In one version: a reader has the sound of before or of now.
    var ids: [param.PARAM_COUNT]param.ParamID = undefined;
    var changed: [param.PARAM_COUNT]f64 = undefined;
    var count: usize = 0;
    for (values, before.values, 0..) |now, then, id| {
        if (now == then) continue;
        ids[count] = @enumFromInt(id);
        changed[count] = now;
        count += 1;
    }
    state.set_param_batch(ids[0..count], changed[0..count]);
}

// -- Tests (WP-070 Migration) -------------------------------------------------
// IMPORTANT: Every test/benchmark MUST start with `var t = try std.time.Timer.start();`
// and print elapsed time at the end: `[{d:.2}ms]`. This is mandatory for all new tests.

test "WP-070 AC-2: v1 to v2 migration sets defaults" {
    var t = try std.time.Timer.start();
    // Simulate a v1 preset (version=1, v2+v3 fields zeroed).
    var preset = flatbuf.PresetSchema.init();
    preset.version = 1;
    preset.pitch_bend_range = 0.0;
    preset.glide_time = 0.0;

    try migrate(&preset);

    // Migration-Kette chained v1→v2→v3, Endversion ist CURRENT_VERSION.
    try std.testing.expectEqual(flatbuf.SCHEMA_VERSION, preset.version);
    try std.testing.expectEqual(@as(f32, 2.0), preset.pitch_bend_range);
    try std.testing.expectEqual(@as(f32, 0.0), preset.glide_time);
    // Other fields unchanged.
    try std.testing.expectEqual(@as(f32, 1.0), preset.master_volume);

    const elapsed = @as(f64, @floatFromInt(t.read())) / 1_000_000.0;
    std.debug.print("\n[WP-070] AC-2: v1->v2 migration PASS [{d:.2}ms]\n", .{elapsed});
}

test "WP-193 AC-N3: v2 to v3 migration initializes scenes + morph" {
    var t = try std.time.Timer.start();
    var preset = flatbuf.PresetSchema.init();
    preset.version = 2;
    // Simulate stale memory: mark scenes as "active" to verify migration zeroes them.
    preset.scenes[0].active = 0xFF;
    preset.morph_x = 9999.0;

    try migrate(&preset);

    // The chain goes on to CURRENT_VERSION (4: the formant filter's vowel
    // from its morph, WP-444); what v2 to v3 does is checked below.
    try std.testing.expectEqual(CURRENT_VERSION, preset.version);
    for (preset.scenes) |scene| {
        try std.testing.expectEqual(@as(u8, 0), scene.active);
    }
    try std.testing.expectEqual(@as(f32, 0.0), preset.morph_x);
    try std.testing.expectEqual(@as(f32, 0.0), preset.morph_y);
    try std.testing.expectEqual(@as(f32, 0.0), preset.morph_enable);

    const elapsed = @as(f64, @floatFromInt(t.read())) / 1_000_000.0;
    std.debug.print("\n[WP-193] v2->v3 migration PASS [{d:.2}ms]\n", .{elapsed});
}

test "WP-070 AC-N1: unknown version returns error" {
    var t = try std.time.Timer.start();
    var preset = flatbuf.PresetSchema.init();
    preset.version = 99;

    const result = migrate(&preset);
    try std.testing.expectError(error.UnknownVersion, result);
    const elapsed = @as(f64, @floatFromInt(t.read())) / 1_000_000.0;
    std.debug.print("\n[WP-070] AC-N1: UnknownVersion PASS [{d:.2}ms]\n", .{elapsed});
}

test "WP-070 migration: already current version is no-op" {
    var t = try std.time.Timer.start();
    var preset = flatbuf.PresetSchema.init();
    const original_volume = preset.master_volume;

    try migrate(&preset);

    // Nothing changed.
    try std.testing.expectEqual(CURRENT_VERSION, preset.version);
    try std.testing.expectEqual(original_volume, preset.master_volume);
    const elapsed = @as(f64, @floatFromInt(t.read())) / 1_000_000.0;
    std.debug.print("\n[WP-070] migration no-op PASS [{d:.2}ms]\n", .{elapsed});
}
