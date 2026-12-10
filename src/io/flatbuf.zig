const std = @import("std");
const builtin = @import("builtin");
const param = @import("../engine/param.zig");

// -- Preset FlatBuffers Schema (WP-069) ----------------------------------------
// Zero-copy binary serialization for presets. extern struct layout guarantees
// deterministic field placement. Serialize = header + memcpy. Deserialize =
// validate header + memcpy back. <10KB per preset.

// 4 (WP-513): the voice's formant filter takes its vowel from the morph;
// the layout is that of 3 (preset_migration.FORMANT_SCHEMA).
pub const SCHEMA_VERSION: u16 = 4;
pub const HEADER_MAGIC = [4]u8{ 'W', 'S', 'P', 'R' };
pub const HEADER_SIZE: usize = 16; // magic(4) + version(2) + reserved(2) + payload_size(4) + crc32(4)

// -- Sub-Schemas (extern struct for deterministic layout) ----------------------

pub const EnvelopeSchema = extern struct {
    attack_s: f32,
    decay_s: f32,
    sustain: f32,
    release_s: f32,
};

pub const LayerSchema = extern struct {
    engine_type: u8,
    filter_type: u8,
    enabled: u8,
    engine_param_count: u8,
    volume: f32,
    pan: f32,
    engine_params: [128]f32,
    filter_params: [8]f32,
    amp_envelope: EnvelopeSchema,
    filter_envelope: EnvelopeSchema,
};

pub const ModSlotSchema = extern struct {
    source_id: u16,
    target_id: u16,
    amount: f32,
    bipolar: u8,
    active: u8,
    _pad: [2]u8,
};

pub const FxSlotSchema = extern struct {
    fx_type: u8,
    bypass: u8,
    _pad: [2]u8,
    mix: f32,
};

pub const SendSlotSchema = extern struct {
    fx_type: u8,
    active: u8,
    _pad: [2]u8,
    send_amount: f32,
};

// WP-193: Scene-Slot fuer Morph-Scenes (v3).
// values speichert 56 Whitelist-Params f32 (29 continuous + 27 discrete),
// Layout identisch mit scenes.Scene — Index-Mapping via CONTINUOUS_IDS/DISCRETE_IDS.
pub const SCENE_VALUES_COUNT: usize = 56;
pub const SceneEntry = extern struct {
    active: u8,
    _pad: [3]u8,
    values: [SCENE_VALUES_COUNT]f32,
};

pub const FxChainSchema = extern struct {
    inserts: [8]FxSlotSchema,
    sends: [4]SendSlotSchema,
    slot_order: [8]u8,
};

pub const PresetSchema = extern struct {
    version: u16,
    name_len: u8,
    oversampling: u8,
    quality_mode: u8,
    _pad: [3]u8,
    master_volume: f32,
    pitch_bend_range: f32,
    glide_time: f32,
    macros: [8]f32,
    name: [64]u8,
    active_mod_slots: u16,
    _pad2: [2]u8,
    layers: [4]LayerSchema,
    mod_slots: [256]ModSlotSchema,
    fx_chain: FxChainSchema,

    // WP-193: Morph-Scenes (v3). 4 Corner-Scenes + aktueller Morph-Position.
    scenes: [4]SceneEntry,
    morph_x: f32,
    morph_y: f32,
    morph_enable: f32, // 0.0=off, 1.0=on

    pub fn init() PresetSchema {
        var preset = std.mem.zeroes(PresetSchema);
        preset.version = SCHEMA_VERSION;
        preset.master_volume = 1.0;
        preset.pitch_bend_range = 2.0;
        preset.layers[0].enabled = 1;
        preset.layers[0].volume = 1.0;
        preset.layers[0].amp_envelope = .{
            .attack_s = 0.01,
            .decay_s = 0.1,
            .sustain = 0.7,
            .release_s = 0.3,
        };
        preset.layers[0].filter_envelope = .{
            .attack_s = 0.0,
            .decay_s = 0.2,
            .sustain = 1.0,
            .release_s = 0.1,
        };
        for (&preset.fx_chain.slot_order, 0..) |*s, i| s.* = @intCast(i);
        return preset;
    }
};

// Compile-time budget check.
pub const PAYLOAD_SIZE: usize = @sizeOf(PresetSchema);
pub const SERIALIZED_SIZE: usize = HEADER_SIZE + PAYLOAD_SIZE;
comptime {
    if (SERIALIZED_SIZE > 10240) @compileError("PresetSchema exceeds 10KB budget");
}

// -- Errors -------------------------------------------------------------------

pub const SerializeError = error{BufferTooSmall};
pub const DeserializeError = error{ InvalidMagic, InvalidSize, ChecksumMismatch, BufferTooSmall };

// -- Serialization ------------------------------------------------------------

pub fn serialize(preset: *const PresetSchema, buffer: []u8) SerializeError![]u8 {
    if (buffer.len < SERIALIZED_SIZE) return error.BufferTooSmall;

    const payload = buffer[HEADER_SIZE..][0..PAYLOAD_SIZE];

    // Copy preset struct bytes into payload region.
    const preset_bytes: *const [PAYLOAD_SIZE]u8 = @ptrCast(preset);
    @memcpy(payload, preset_bytes);

    // CRC32 over payload.
    const checksum = std.hash.Crc32.hash(payload);

    // Write header (manual byte layout — no alignment dependency).
    @memcpy(buffer[0..4], &HEADER_MAGIC);
    std.mem.writeInt(u16, buffer[4..6], SCHEMA_VERSION, .little);
    @memset(buffer[6..8], 0);
    std.mem.writeInt(u32, buffer[8..12], PAYLOAD_SIZE, .little);
    std.mem.writeInt(u32, buffer[12..16], checksum, .little);

    return buffer[0..SERIALIZED_SIZE];
}

/// How long the preset part at the start of `buffer` is, by its header.
/// Another build may write a longer or shorter one; what follows it in a
/// state starts there (#537). Null without the magic of a preset.
pub fn part_length(buffer: []const u8) ?usize {
    if (buffer.len < HEADER_SIZE) return null;
    if (!std.mem.eql(u8, buffer[0..4], &HEADER_MAGIC)) return null;
    return HEADER_SIZE + std.mem.readInt(u32, buffer[8..12], .little);
}

pub fn deserialize(buffer: []const u8) DeserializeError!PresetSchema {
    if (buffer.len < HEADER_SIZE) return error.BufferTooSmall;

    // Validate magic.
    if (!std.mem.eql(u8, buffer[0..4], &HEADER_MAGIC)) return error.InvalidMagic;

    // Read header fields.
    const payload_size = std.mem.readInt(u32, buffer[8..12], .little);
    const expected_crc = std.mem.readInt(u32, buffer[12..16], .little);

    if (payload_size != PAYLOAD_SIZE) return error.InvalidSize;
    if (buffer.len < HEADER_SIZE + payload_size) return error.BufferTooSmall;

    const payload = buffer[HEADER_SIZE..][0..PAYLOAD_SIZE];

    // Validate CRC32.
    const actual_crc = std.hash.Crc32.hash(payload);
    if (actual_crc != expected_crc) return error.ChecksumMismatch;

    // Copy payload into a properly aligned PresetSchema.
    var result: PresetSchema = undefined;
    const result_bytes: *[PAYLOAD_SIZE]u8 = @ptrCast(&result);
    @memcpy(result_bytes, payload);

    return result;
}

// -- Tests (WP-069) -----------------------------------------------------------
// IMPORTANT: Every test/benchmark MUST start with `var t = try std.time.Timer.start();`
// and print elapsed time at the end: `[{d:.2}ms]`. This is mandatory for all new tests.

test "WP-069 AC-1: serialize/deserialize roundtrip" {
    var t = try std.time.Timer.start();
    var preset = PresetSchema.init();

    // Populate with representative data.
    const name = "Lead Brass Pad";
    @memcpy(preset.name[0..name.len], name);
    preset.name_len = name.len;
    preset.layers[0].engine_type = 5; // physical_modeling
    preset.layers[0].engine_params[0] = 440.0;
    preset.layers[0].engine_params[1] = 0.995;
    preset.layers[0].engine_param_count = 2;
    preset.layers[1].engine_type = 7; // phase_distortion
    preset.layers[1].enabled = 1;
    preset.layers[1].volume = 0.8;
    preset.layers[1].pan = -0.3;
    preset.mod_slots[0] = .{ .source_id = 1, .target_id = 42, .amount = 0.75, .bipolar = 1, .active = 1, ._pad = .{ 0, 0 } };
    preset.active_mod_slots = 1;
    preset.fx_chain.inserts[0] = .{ .fx_type = 1, .bypass = 0, ._pad = .{ 0, 0 }, .mix = 0.5 };
    preset.macros[0] = 0.5;
    preset.macros[7] = 1.0;

    // Serialize.
    var buf: [SERIALIZED_SIZE]u8 = undefined;
    const serialized = try serialize(&preset, &buf);
    try std.testing.expectEqual(SERIALIZED_SIZE, serialized.len);

    // Deserialize.
    const restored = try deserialize(serialized);

    // Byte-wise comparison.
    const orig_bytes: *const [PAYLOAD_SIZE]u8 = @ptrCast(&preset);
    const rest_bytes: *const [PAYLOAD_SIZE]u8 = @ptrCast(&restored);
    try std.testing.expectEqualSlices(u8, orig_bytes, rest_bytes);

    const elapsed = @as(f64, @floatFromInt(t.read())) / 1_000_000.0;
    std.debug.print("\n[WP-069] AC-1: roundtrip PASS ({}B) [{d:.2}ms]\n", .{ serialized.len, elapsed });
}

test "WP-069 AC-2: serialized size under 10KB" {
    var t = try std.time.Timer.start();
    try std.testing.expect(SERIALIZED_SIZE < 10240);
    const elapsed = @as(f64, @floatFromInt(t.read())) / 1_000_000.0;
    std.debug.print("\n[WP-069] AC-2: size={}B < 10240B PASS [{d:.2}ms]\n", .{ SERIALIZED_SIZE, elapsed });
}

test "WP-069 AC-3: version field correctly set" {
    var t = try std.time.Timer.start();
    const preset = PresetSchema.init();
    try std.testing.expectEqual(SCHEMA_VERSION, preset.version);
    const elapsed = @as(f64, @floatFromInt(t.read())) / 1_000_000.0;
    std.debug.print("\n[WP-069] AC-3: version={} PASS [{d:.2}ms]\n", .{ preset.version, elapsed });
}

test "WP-069 AC-N1: corrupt magic returns InvalidMagic" {
    var t = try std.time.Timer.start();
    var preset = PresetSchema.init();
    var buf: [SERIALIZED_SIZE]u8 = undefined;
    _ = try serialize(&preset, &buf);

    // Corrupt magic bytes.
    buf[0] = 'X';
    const result = deserialize(&buf);
    try std.testing.expectError(error.InvalidMagic, result);
    const elapsed = @as(f64, @floatFromInt(t.read())) / 1_000_000.0;
    std.debug.print("\n[WP-069] AC-N1: InvalidMagic PASS [{d:.2}ms]\n", .{elapsed});
}

test "WP-069 AC-N2: small buffer returns BufferTooSmall" {
    var t = try std.time.Timer.start();
    var preset = PresetSchema.init();
    var small_buf: [8]u8 = undefined;
    const ser_result = serialize(&preset, &small_buf);
    try std.testing.expectError(error.BufferTooSmall, ser_result);

    // Deserialize with small buffer.
    const deser_result = deserialize(&small_buf);
    try std.testing.expectError(error.BufferTooSmall, deser_result);
    const elapsed = @as(f64, @floatFromInt(t.read())) / 1_000_000.0;
    std.debug.print("\n[WP-069] AC-N2: BufferTooSmall PASS [{d:.2}ms]\n", .{elapsed});
}

test "WP-069 AC-N3: corrupted payload returns ChecksumMismatch" {
    var t = try std.time.Timer.start();
    var preset = PresetSchema.init();
    var buf: [SERIALIZED_SIZE]u8 = undefined;
    _ = try serialize(&preset, &buf);

    // Flip a bit in the payload.
    buf[HEADER_SIZE + 10] ^= 0xFF;
    const result = deserialize(&buf);
    try std.testing.expectError(error.ChecksumMismatch, result);
    const elapsed = @as(f64, @floatFromInt(t.read())) / 1_000_000.0;
    std.debug.print("\n[WP-069] AC-N3: ChecksumMismatch PASS [{d:.2}ms]\n", .{elapsed});
}

// -- Factory Preset Setup Functions (WP-142) ------------------------------------

fn setup_subtractive(p: *PresetSchema) void {
    // Classic Saw + SVF Low-Pass, warm analog character
    p.layers[0].engine_params[0] = 1.0; // waveform: saw
    p.layers[0].engine_params[1] = 0.0; // detune: none
    p.layers[0].engine_params[2] = 1.0; // level
    p.layers[0].engine_param_count = 3;
    p.layers[0].filter_type = 0; // low_pass
    p.layers[0].filter_params[0] = 2000.0; // cutoff Hz
    p.layers[0].filter_params[1] = 0.3; // resonance
    p.layers[0].amp_envelope = .{ .attack_s = 0.01, .decay_s = 0.2, .sustain = 0.7, .release_s = 0.3 };
    p.layers[0].filter_envelope = .{ .attack_s = 0.01, .decay_s = 0.3, .sustain = 0.4, .release_s = 0.2 };
}

fn setup_fm(p: *PresetSchema) void {
    // 2-Op FM Bass, clean and punchy
    p.layers[0].engine_params[0] = 2.0; // op2:op1 ratio
    p.layers[0].engine_params[1] = 0.4; // modulation depth
    p.layers[0].engine_params[2] = 1.0; // op1 level
    p.layers[0].engine_params[3] = 0.8; // op2 level
    p.layers[0].engine_param_count = 4;
    p.layers[0].filter_type = 0; // low_pass
    p.layers[0].filter_params[0] = 8000.0; // cutoff (open)
    p.layers[0].filter_params[1] = 0.1; // resonance
    p.layers[0].amp_envelope = .{ .attack_s = 0.005, .decay_s = 0.2, .sustain = 0.6, .release_s = 0.15 };
}

fn setup_wavetable(p: *PresetSchema) void {
    // Wavetable sweep, evolving texture
    p.layers[0].engine_params[0] = 0.3; // frame position
    p.layers[0].engine_params[1] = 0.5; // morph amount
    p.layers[0].engine_params[2] = 1.0; // level
    p.layers[0].engine_param_count = 3;
    p.layers[0].filter_type = 0; // low_pass
    p.layers[0].filter_params[0] = 6000.0;
    p.layers[0].filter_params[1] = 0.2;
    p.layers[0].amp_envelope = .{ .attack_s = 0.3, .decay_s = 0.4, .sustain = 0.7, .release_s = 0.8 };
}

fn setup_granular(p: *PresetSchema) void {
    // Grain Cloud Pad, ambient atmosphere
    p.layers[0].engine_params[0] = 8.0; // grain density
    p.layers[0].engine_params[1] = 0.05; // grain size (s)
    p.layers[0].engine_params[2] = 0.3; // position scatter
    p.layers[0].engine_params[3] = 0.5; // pitch scatter
    p.layers[0].engine_param_count = 4;
    p.layers[0].filter_type = 0;
    p.layers[0].filter_params[0] = 4000.0;
    p.layers[0].filter_params[1] = 0.15;
    p.layers[0].amp_envelope = .{ .attack_s = 0.5, .decay_s = 0.3, .sustain = 0.8, .release_s = 1.0 };
}

fn setup_spectral(p: *PresetSchema) void {
    // Spectral Freeze, ethereal texture
    p.layers[0].engine_params[0] = 16.0; // partial count
    p.layers[0].engine_params[1] = 1.0; // stretch factor
    p.layers[0].engine_params[2] = 0.8; // freeze amount
    p.layers[0].engine_param_count = 3;
    p.layers[0].filter_type = 0;
    p.layers[0].filter_params[0] = 10000.0;
    p.layers[0].filter_params[1] = 0.1;
    p.layers[0].amp_envelope = .{ .attack_s = 0.8, .decay_s = 0.5, .sustain = 0.9, .release_s = 1.5 };
}

fn setup_physical(p: *PresetSchema) void {
    // Karplus-Strong Pluck, percussive
    p.layers[0].engine_params[0] = 440.0; // frequency
    p.layers[0].engine_params[1] = 0.995; // damping
    p.layers[0].engine_params[2] = 0.5; // brightness
    p.layers[0].engine_param_count = 3;
    p.layers[0].filter_type = 0;
    p.layers[0].filter_params[0] = 5000.0;
    p.layers[0].filter_params[1] = 0.2;
    p.layers[0].amp_envelope = .{ .attack_s = 0.001, .decay_s = 0.4, .sustain = 0.0, .release_s = 0.2 };
}

fn setup_sample(p: *PresetSchema) void {
    // Single-Cycle Saw playback
    p.layers[0].engine_params[0] = 0.0; // loop start
    p.layers[0].engine_params[1] = 1.0; // loop end
    p.layers[0].engine_params[2] = 1.0; // playback speed
    p.layers[0].engine_param_count = 3;
    p.layers[0].filter_type = 0;
    p.layers[0].filter_params[0] = 12000.0;
    p.layers[0].filter_params[1] = 0.05;
    p.layers[0].amp_envelope = .{ .attack_s = 0.01, .decay_s = 0.15, .sustain = 0.8, .release_s = 0.25 };
}

fn setup_phase_dist(p: *PresetSchema) void {
    // CZ-Style Brass, biting attack
    p.layers[0].engine_params[0] = 0.6; // PD amount
    p.layers[0].engine_params[1] = 0.3; // PD shape
    p.layers[0].engine_params[2] = 0.7; // intensity
    p.layers[0].engine_param_count = 3;
    p.layers[0].filter_type = 0;
    p.layers[0].filter_params[0] = 3500.0;
    p.layers[0].filter_params[1] = 0.35;
    p.layers[0].amp_envelope = .{ .attack_s = 0.05, .decay_s = 0.15, .sustain = 0.7, .release_s = 0.2 };
    p.layers[0].filter_envelope = .{ .attack_s = 0.02, .decay_s = 0.2, .sustain = 0.3, .release_s = 0.15 };
}

fn setup_neural(p: *PresetSchema) void {
    // RAVE Latent-Space Demo
    p.layers[0].engine_params[0] = 0.5; // latent dim 1
    p.layers[0].engine_params[1] = 0.3; // latent dim 2
    p.layers[0].engine_params[2] = 0.7; // latent dim 3
    p.layers[0].engine_params[3] = 0.4; // temperature
    p.layers[0].engine_param_count = 4;
    p.layers[0].amp_envelope = .{ .attack_s = 0.2, .decay_s = 0.3, .sustain = 0.8, .release_s = 0.6 };
}

fn setup_formant(p: *PresetSchema) void {
    // Vokal Pad, A->E Morph (uses additive engine)
    p.layers[0].engine_params[0] = 0.3; // formant morph
    p.layers[0].engine_params[1] = 0.0; // vowel (0=A)
    p.layers[0].engine_params[2] = 12.0; // partial count
    p.layers[0].engine_params[3] = 0.8; // formant depth
    p.layers[0].engine_param_count = 4;
    p.layers[0].filter_type = 0;
    p.layers[0].filter_params[0] = 5000.0;
    p.layers[0].filter_params[1] = 0.25;
    p.layers[0].amp_envelope = .{ .attack_s = 0.4, .decay_s = 0.3, .sustain = 0.8, .release_s = 0.9 };
}

fn setup_genetic(p: *PresetSchema) void {
    // Breed-Basis for Genetic engine
    p.layers[0].engine_params[0] = 0.1; // mutation rate
    p.layers[0].engine_params[1] = 0.5; // crossover point
    p.layers[0].engine_params[2] = 0.7; // fitness threshold
    p.layers[0].engine_param_count = 3;
    p.layers[0].filter_type = 0;
    p.layers[0].filter_params[0] = 6000.0;
    p.layers[0].filter_params[1] = 0.2;
    p.layers[0].amp_envelope = .{ .attack_s = 0.1, .decay_s = 0.2, .sustain = 0.7, .release_s = 0.4 };
}

const FactoryPreset = struct {
    name: []const u8,
    filename: []const u8,
    engine: u8,
    setup_fn: *const fn (*PresetSchema) void,
};

const factory_presets = [_]FactoryPreset{
    .{ .name = "Init Subtractive", .filename = "presets/legacy/init-subtractive.fb", .engine = 0, .setup_fn = setup_subtractive },
    .{ .name = "Init Wavetable", .filename = "presets/legacy/init-wavetable.fb", .engine = param.OSC_ENGINE_WAVETABLE, .setup_fn = setup_wavetable },
    .{ .name = "Init FM", .filename = "presets/legacy/init-fm.fb", .engine = param.OSC_ENGINE_FM, .setup_fn = setup_fm },
    .{ .name = "Init Spectral", .filename = "presets/legacy/init-spectral.fb", .engine = param.OSC_ENGINE_SPECTRAL, .setup_fn = setup_spectral },
    .{ .name = "Init Granular", .filename = "presets/legacy/init-granular.fb", .engine = param.OSC_ENGINE_GRANULAR, .setup_fn = setup_granular },
    .{ .name = "Init Physical", .filename = "presets/legacy/init-physical.fb", .engine = param.OSC_ENGINE_PHYSICAL, .setup_fn = setup_physical },
    .{ .name = "Init Sample", .filename = "presets/legacy/init-sample.fb", .engine = param.OSC_ENGINE_SAMPLE, .setup_fn = setup_sample },
    .{ .name = "Init Phase Dist", .filename = "presets/legacy/init-phase-dist.fb", .engine = param.OSC_ENGINE_PHASE_DISTORTION, .setup_fn = setup_phase_dist },
    .{ .name = "Init Neural", .filename = "presets/legacy/init-neural.fb", .engine = param.OSC_ENGINE_NEURAL, .setup_fn = setup_neural },
    .{ .name = "Init Formant", .filename = "presets/legacy/init-formant.fb", .engine = param.OSC_ENGINE_FORMANT, .setup_fn = setup_formant },
    .{ .name = "Init Genetic", .filename = "presets/legacy/init-genetic.fb", .engine = param.OSC_ENGINE_GENETIC, .setup_fn = setup_genetic },
};

test "WP-142 AC-1: generate and validate factory presets" {
    var t = try std.time.Timer.start();

    // Into a directory of the test's own: written into the working
    // directory, a test run overwrote the presets checked in there.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = tmp.dir;
    try dir.makePath("presets/legacy");

    var generated: usize = 0;
    for (factory_presets) |fp| {
        var preset = PresetSchema.init();

        // Set name.
        @memcpy(preset.name[0..fp.name.len], fp.name);
        preset.name_len = @intCast(fp.name.len);

        // Set engine type.
        preset.layers[0].engine_type = fp.engine;

        // Apply engine-specific parameters.
        fp.setup_fn(&preset);

        // Serialize.
        var buf: [SERIALIZED_SIZE]u8 = undefined;
        const data = try serialize(&preset, &buf);

        // AC-3 + AC-4: Verify roundtrip (CRC32 validated by deserialize).
        const restored = try deserialize(data);
        try std.testing.expectEqual(SCHEMA_VERSION, restored.version);
        try std.testing.expectEqual(fp.engine, restored.layers[0].engine_type);
        try std.testing.expectEqual(@as(u8, 1), restored.layers[0].enabled);
        try std.testing.expect(restored.layers[0].engine_param_count > 0);

        // Write to file.
        const file = dir.createFile(fp.filename, .{}) catch |err| {
            std.debug.print("\n[WP-142] Cannot write {s}: {}\n", .{ fp.filename, err });
            continue;
        };
        defer file.close();
        file.writeAll(data) catch |err| {
            std.debug.print("\n[WP-142] Write failed for {s}: {}\n", .{ fp.filename, err });
            continue;
        };

        // AC-1: Read back from disk and verify.
        file.seekTo(0) catch {};
        var read_buf: [SERIALIZED_SIZE]u8 = undefined;
        const rfile = dir.openFile(fp.filename, .{}) catch continue;
        defer rfile.close();
        const n = rfile.readAll(&read_buf) catch continue;
        const disk_preset = try deserialize(read_buf[0..n]);
        try std.testing.expectEqual(SCHEMA_VERSION, disk_preset.version);
        try std.testing.expectEqual(fp.engine, disk_preset.layers[0].engine_type);

        generated += 1;
    }

    // AC-2: All 11 presets with distinct engine configs.
    try std.testing.expectEqual(@as(usize, 11), generated);

    const elapsed = @as(f64, @floatFromInt(t.read())) / 1_000_000.0;
    std.debug.print("\n[WP-142] AC-1..4: {}/11 factory presets generated+validated ({}B each) [{d:.2}ms]\n", .{ generated, SERIALIZED_SIZE, elapsed });
}

/// A factory preset as this build makes it.
fn factory_preset_bytes(fp: anytype, buf: *[SERIALIZED_SIZE]u8) ![]const u8 {
    var preset = PresetSchema.init();
    @memcpy(preset.name[0..fp.name.len], fp.name);
    preset.name_len = @intCast(fp.name.len);
    preset.layers[0].engine_type = fp.engine;
    fp.setup_fn(&preset);
    return serialize(&preset, buf);
}

test "WP-142: the factory presets checked in are the ones this build makes" {
    // The files under presets/legacy/ were written by a test into the
    // working tree, in the format of then (version 2, 5,664 bytes); this
    // build makes version 3, 6,588 bytes, and reads no file of the old size.
    // To write them anew, deliberately: WS_WRITE_FACTORY_PRESETS=1 and this
    // test, from the root of the repository.
    const write = std.posix.getenv("WS_WRITE_FACTORY_PRESETS") != null;
    for (factory_presets) |fp| {
        var buf: [SERIALIZED_SIZE]u8 = undefined;
        const made = try factory_preset_bytes(fp, &buf);
        if (write) {
            try std.fs.cwd().writeFile(.{ .sub_path = fp.filename, .data = made });
            continue;
        }
        const file = std.fs.cwd().openFile(fp.filename, .{}) catch |err| {
            // Run from elsewhere than the root of the repository.
            std.debug.print("\n[WP-142] {s}: {}, not checked\n", .{ fp.filename, err });
            return error.SkipZigTest;
        };
        defer file.close();
        var disk: [SERIALIZED_SIZE + 1]u8 = undefined;
        const n = try file.readAll(&disk);
        if (!std.mem.eql(u8, disk[0..n], made)) {
            std.debug.print("\n[WP-142] {s} is not what this build makes ({d} bytes against {d}): write it anew with WS_WRITE_FACTORY_PRESETS=1\n", .{ fp.filename, n, made.len });
            return error.TestUnexpectedResult;
        }
        const restored = try deserialize(disk[0..n]);
        try std.testing.expectEqual(SCHEMA_VERSION, restored.version);
        try std.testing.expectEqual(fp.engine, restored.layers[0].engine_type);
    }
}

test "WP-142 AC-N1: corrupted factory preset returns error" {
    var t = try std.time.Timer.start();

    // Create a valid preset, serialize it, then corrupt it.
    var preset = PresetSchema.init();
    const name = "Corrupt Test";
    @memcpy(preset.name[0..name.len], name);
    preset.name_len = name.len;

    var buf: [SERIALIZED_SIZE]u8 = undefined;
    _ = try serialize(&preset, &buf);

    // Corrupt a payload byte — must produce ChecksumMismatch.
    buf[HEADER_SIZE + 50] ^= 0xFF;
    const result = deserialize(&buf);
    try std.testing.expectError(error.ChecksumMismatch, result);

    // Corrupt magic — must produce InvalidMagic.
    var buf2: [SERIALIZED_SIZE]u8 = undefined;
    _ = try serialize(&preset, &buf2);
    buf2[0] = 0x00;
    const result2 = deserialize(&buf2);
    try std.testing.expectError(error.InvalidMagic, result2);

    const elapsed = @as(f64, @floatFromInt(t.read())) / 1_000_000.0;
    std.debug.print("\n[WP-142] AC-N1: corrupt preset error handling PASS [{d:.2}ms]\n", .{elapsed});
}

test "WP-069 AC-B1: serialize/deserialize benchmark" {
    var t = try std.time.Timer.start();
    var preset = PresetSchema.init();
    preset.layers[0].engine_params[0] = 440.0;
    for (0..128) |i| preset.layers[0].engine_params[i] = @floatFromInt(i);
    preset.mod_slots[0] = .{ .source_id = 1, .target_id = 2, .amount = 0.5, .bipolar = 1, .active = 1, ._pad = .{ 0, 0 } };

    const iterations: u64 = switch (builtin.mode) {
        .Debug => 100,
        .ReleaseSafe => 1000,
        .ReleaseFast, .ReleaseSmall => 10000,
    };

    var buf: [SERIALIZED_SIZE]u8 = undefined;

    // Warmup.
    _ = try serialize(&preset, &buf);
    _ = try deserialize(&buf);

    // Benchmark serialize.
    var timer = try std.time.Timer.start();
    for (0..iterations) |_| {
        _ = try serialize(&preset, &buf);
    }
    const ser_ns = timer.read() / iterations;

    // Benchmark deserialize.
    _ = try serialize(&preset, &buf);
    timer.reset();
    for (0..iterations) |_| {
        _ = try deserialize(&buf);
    }
    const deser_ns = timer.read() / iterations;

    const ser_budget: u64 = switch (builtin.mode) {
        .Debug => 10_000_000,
        .ReleaseSafe => 2_000_000,
        .ReleaseFast, .ReleaseSmall => 1_000_000,
    };

    const elapsed = @as(f64, @floatFromInt(t.read())) / 1_000_000.0;
    std.debug.print("\n[WP-069] AC-B1: serialize={d}ns, deserialize={d}ns, size={}B (budget: {d}ns, mode={s}) [{d:.2}ms total]\n", .{
        ser_ns, deser_ns, SERIALIZED_SIZE, ser_budget, @tagName(builtin.mode), elapsed,
    });

    try std.testing.expect(ser_ns < ser_budget);
    try std.testing.expect(deser_ns < ser_budget);
}
