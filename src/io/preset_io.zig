const std = @import("std");
const builtin = @import("builtin");
const param = @import("../engine/param.zig");

// ── Preset I/O with Error Unions (WP-092) ────────────────────────────
// Binary preset format for WorldSynth: header + parameter values.
// All functions use Zig error unions — no panic, no unreachable.
// Non-RT only: File I/O is blocking, never called from audio thread.

// ── Error Types ──────────────────────────────────────────────────────

pub const PresetError = error{
    FileNotFound,
    CorruptData,
    VersionMismatch,
    OutOfMemory,
    WriteFailed,
    ReadFailed,
    HeaderTooSmall,
    ParamCountMismatch,
};

// ── Preset Format ────────────────────────────────────────────────────

pub const PRESET_MAGIC = [4]u8{ 'W', 'S', '2', 'P' };
pub const PRESET_VERSION: u32 = 1;

pub const PresetHeader = extern struct {
    magic: [4]u8 = PRESET_MAGIC,
    version: u32 = PRESET_VERSION,
    param_count: u32 = param.PARAM_COUNT,
    data_size: u32 = param.PARAM_COUNT * @sizeOf(f64),
};

// ── Load ─────────────────────────────────────────────────────────────

/// Load a preset from a file path and apply parameter values to a ParamState.
/// Returns error on missing file, corrupt data, or version mismatch.
pub fn load_preset(path: []const u8, state: *param.ParamState) PresetError!void {
    const file = std.fs.cwd().openFile(path, .{}) catch |err| switch (err) {
        error.FileNotFound => return error.FileNotFound,
        else => return error.ReadFailed,
    };
    defer file.close();

    // Read header
    var header: PresetHeader = undefined;
    const header_bytes = std.mem.asBytes(&header);
    const header_read = file.readAll(header_bytes) catch return error.ReadFailed;
    if (header_read < @sizeOf(PresetHeader)) return error.HeaderTooSmall;

    // Validate magic
    if (!std.mem.eql(u8, &header.magic, &PRESET_MAGIC)) return error.CorruptData;

    // Validate version
    if (header.version != PRESET_VERSION) return error.VersionMismatch;

    // Validate param count
    if (header.param_count != param.PARAM_COUNT) return error.ParamCountMismatch;

    // Read parameter values
    var values: [param.PARAM_COUNT]f64 = undefined;
    const values_bytes = std.mem.sliceAsBytes(&values);
    const values_read = file.readAll(values_bytes) catch return error.ReadFailed;
    if (values_read < values_bytes.len) return error.CorruptData;

    // Apply to ParamState
    for (0..param.PARAM_COUNT) |i| {
        const pid: param.ParamID = @enumFromInt(i);
        state.set_param(pid, values[i]);
    }
}

// ── Save ─────────────────────────────────────────────────────────────

/// Save the current parameter state to a preset file.
pub fn save_preset(path: []const u8, state: *param.ParamState) PresetError!void {
    const file = std.fs.cwd().createFile(path, .{}) catch return error.WriteFailed;
    defer file.close();

    // Write header
    const header = PresetHeader{};
    const header_bytes = std.mem.asBytes(&header);
    file.writeAll(header_bytes) catch return error.WriteFailed;

    // Read current snapshot and write values (not the audio thread: a copy
    // under the lock, #533)
    var copy: param.ParamSnapshot = undefined;
    state.copy_latest(&copy);
    const snap = &copy;
    const values_bytes = std.mem.sliceAsBytes(&snap.values);
    file.writeAll(values_bytes) catch return error.WriteFailed;
}

// ── Tests ────────────────────────────────────────────────────────────

test "AC-1: load nonexistent file returns FileNotFound" {
    var state: param.ParamState = undefined;
    state.init();
    try std.testing.expectError(error.FileNotFound, load_preset("/tmp/ws-nonexistent-preset-12345.ws2p", &state));
}

test "AC-1: load corrupt data returns CorruptData" {
    // Write garbage to a temp file
    const path = "/tmp/ws-test-corrupt-preset.ws2p";
    {
        const f = try std.fs.cwd().createFile(path, .{});
        defer f.close();
        try f.writeAll("this is not a preset file at all!");
    }
    defer std.fs.cwd().deleteFile(path) catch {};

    var state: param.ParamState = undefined;
    state.init();
    try std.testing.expectError(error.CorruptData, load_preset(path, &state));
}

test "AC-1: load wrong version returns VersionMismatch" {
    const path = "/tmp/ws-test-version-preset.ws2p";
    {
        const f = try std.fs.cwd().createFile(path, .{});
        defer f.close();
        var header = PresetHeader{};
        header.version = 999;
        try f.writeAll(std.mem.asBytes(&header));
    }
    defer std.fs.cwd().deleteFile(path) catch {};

    var state: param.ParamState = undefined;
    state.init();
    try std.testing.expectError(error.VersionMismatch, load_preset(path, &state));
}

test "AC-1: load truncated file returns CorruptData" {
    const path = "/tmp/ws-test-truncated-preset.ws2p";
    {
        const f = try std.fs.cwd().createFile(path, .{});
        defer f.close();
        // Valid header but no parameter data
        const header = PresetHeader{};
        try f.writeAll(std.mem.asBytes(&header));
    }
    defer std.fs.cwd().deleteFile(path) catch {};

    var state: param.ParamState = undefined;
    state.init();
    try std.testing.expectError(error.CorruptData, load_preset(path, &state));
}

test "save and load roundtrip preserves parameters" {
    const path = "/tmp/ws-test-roundtrip-preset.ws2p";
    defer std.fs.cwd().deleteFile(path) catch {};

    // Save with custom values
    var save_state: param.ParamState = undefined;
    save_state.init();
    save_state.set_param(.master_volume, 0.75);
    save_state.set_param(.filter_cutoff, 2000.0);
    save_state.set_param(.osc1_engine, 3.0);

    try save_preset(path, &save_state);

    // Load into fresh state
    var load_state: param.ParamState = undefined;
    load_state.init();

    try load_preset(path, &load_state);

    // Verify values match
    const snap = load_state.read_snapshot();
    try std.testing.expectApproxEqAbs(@as(f64, 0.75), snap.values[@intFromEnum(param.ParamID.master_volume)], 1e-10);
    try std.testing.expectApproxEqAbs(@as(f64, 2000.0), snap.values[@intFromEnum(param.ParamID.filter_cutoff)], 1e-10);
    try std.testing.expectApproxEqAbs(@as(f64, 3.0), snap.values[@intFromEnum(param.ParamID.osc1_engine)], 1e-10);
}

test "save to invalid path returns WriteFailed" {
    var state: param.ParamState = undefined;
    state.init();
    try std.testing.expectError(error.WriteFailed, save_preset("/nonexistent-dir/preset.ws2p", &state));
}

test "header size and magic are correct" {
    try std.testing.expectEqual(@as(usize, 16), @sizeOf(PresetHeader));
    try std.testing.expectEqualSlices(u8, "WS2P", &PRESET_MAGIC);
}
