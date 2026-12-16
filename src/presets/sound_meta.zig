//! What a preset sounds like, measured where it is saved or imported: the user's presets take part in the semantic search and the
//! similarity of the browser as the factory's do, which `worldsynth-presets
//! analyse --write` measures offline.
//!
//! The measurement plays one held note on a fresh engine of its own
//! (render.zig) and reads its character (character.zig), exactly as
//! `analyse` does, so a saved preset compares with every analysed one. It
//! shares no state with the engine that plays: the preset is taken from its
//! written text. Not for the audio thread: it allocates an engine.
//!
//! Nothing is lost: a preset that had a character
//! and still sounds the same keeps it without a measurement; when the
//! measurement fails, the character it had is kept and the failure reported.

const std = @import("std");
const format = @import("format.zig");
const render = @import("render.zig");
const character = @import("character.zig");

pub const Analysis = format.Analysis;

pub const Error = error{
    /// The text is no preset this build reads.
    NotAPreset,
    /// The held note is silent: no character to read (e.g. the genetic
    /// oscillator without a genome).
    Silent,
    /// A sample file the preset names is not there: what it plays without it
    /// is another sound. Measured when the file is back.
    SampleMissing,
    OutOfMemory,
    /// The character could not be written into the file.
    Io,
    /// Given up: the engine ends.
    Cancelled,
};

/// How the character of a measured preset is found (tests replace it).
/// `banks`: the folders its sound files are looked for in.
pub const Measure = *const fn (allocator: std.mem.Allocator, text: []const u8, banks: []const []const u8, cancel: *const render.Cancel) Error!Analysis;

/// The character of the preset `text` (a version-2 file): one held note.
/// Once `cancel` is set it ends after at most one block, or the analysis of
/// the one take, whose length is the score's.
pub fn measureText(allocator: std.mem.Allocator, text: []const u8, banks: []const []const u8, cancel: *const render.Cancel) Error!Analysis {
    var report = format.Report{};
    const doc = format.parse(allocator, text, &report) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.NotAPreset,
    };
    defer doc.deinit();
    // A name no bank has: without it the preset plays another sound.
    var placed = format.Report{};
    doc.placeSamples(banks, &placed) catch return error.OutOfMemory;
    if (placed.countOf(.missing_sample) > 0) return error.SampleMissing;
    var score = render.scoreOf(.held);
    score.whole = true;
    var take = try render.renderUntil(allocator, doc, score, cancel);
    defer take.deinit(allocator);
    const c = character.measure(allocator, take.left, take.right, take.rate, take.release_frame) catch |err| return switch (err) {
        error.Silent => error.Silent,
        error.OutOfMemory => error.OutOfMemory,
    };
    return .{ .axes = c.axes(), .width = c.width, .mod_rate_hz = c.mod_rate_hz };
}

/// Whether two preset texts play the same: every value and scene of every
/// layer, its sound files and the tail (shapes, patterns) alike, bit for bit; the meta does
/// not sound. False when either is no preset.
pub fn sameSound(allocator: std.mem.Allocator, a_text: []const u8, b_text: []const u8) bool {
    var ra = format.Report{};
    var rb = format.Report{};
    const a = format.parse(allocator, a_text, &ra) catch return false;
    defer a.deinit();
    const b = format.parse(allocator, b_text, &rb) catch return false;
    defer b.deinit();
    for (&a.layers, &b.layers) |*la, *lb| {
        if (!std.mem.eql(u8, std.mem.asBytes(&la.values), std.mem.asBytes(&lb.values))) return false;
        for (&la.scenes, &lb.scenes) |*sa, *sb| {
            if ((sa.* == null) != (sb.* == null)) return false;
            if (sa.*) |*va| if (!std.mem.eql(u8, std.mem.asBytes(va), std.mem.asBytes(&sb.*.?))) return false;
        }
    }
    for (a.samples, b.samples) |row_a, row_b| for (row_a, row_b) |name_a, name_b| {
        if (!std.mem.eql(u8, name_a orelse "", name_b orelse "")) return false;
    };
    return std.mem.eql(u8, a.tail, b.tail);
}

pub const Outcome = enum {
    /// Being measured beside the save (io/preset_measure.zig): the file has
    /// none yet.
    measuring,
    /// Measured now.
    measured,
    /// The sound did not change: the character it had.
    kept,
    /// The measurement failed: the character it had, and `err`.
    kept_after_error,
    /// The measurement failed and there was none before: none, and `err`.
    none_after_error,

    pub fn name(self: Outcome) []const u8 {
        return @tagName(self);
    }
};

pub const Decision = struct {
    character: ?Analysis = null,
    outcome: Outcome = .none_after_error,
    err: ?Error = null,
};

/// The character the replaced file `old_text` held, when `new_text` sounds
/// the same.
pub fn unchanged(allocator: std.mem.Allocator, new_text: []const u8, old_text: ?[]const u8, old_character: ?Analysis) ?Analysis {
    const c = old_character orelse return null;
    const old = old_text orelse return null;
    return if (sameSound(allocator, old, new_text)) c else null;
}

/// What the measurement of a changed sound decides: its character, else the
/// one the preset had. Without its sample file neither: with the old one in
/// it the file would pass for measured when the sample is back.
pub fn measured(result: Error!Analysis, old_character: ?Analysis) Decision {
    if (result) |found| {
        return .{ .character = found, .outcome = .measured };
    } else |err| {
        if (err != error.SampleMissing) if (old_character) |c| return .{ .character = c, .outcome = .kept_after_error, .err = err };
        return .{ .outcome = .none_after_error, .err = err };
    }
}

// ── Tests ────────────────────────────────────────────────────────────

const testing = std.testing;
const param = @import("../engine/param.zig");
const sample_paths = @import("../engine/sample_paths.zig");

fn defaultsText(allocator: std.mem.Allocator, set: ?struct { param.ParamID, f64 }) ![]u8 {
    var layers: [format.LAYERS][param.PARAM_COUNT]f64 = undefined;
    for (&layers, 0..) |*l, i| l.* = param.ParamSnapshot.init_defaults_of(i).values;
    if (set) |s| layers[0][@intFromEnum(s[0])] = s[1];
    var src = format.Source{ .layers = undefined, .scenes = .{.{null} ** format.SCENES} ** format.LAYERS, .tail = &.{}, .meta = .{ .name = "t", .category = "pad" } };
    for (&src.layers, &layers) |*to, *values| to.* = values;
    return format.writeAlloc(allocator, &src);
}

test "sound_meta: the same sound keeps its character, a changed or a new one has none to keep" {
    const a = try defaultsText(testing.allocator, null);
    defer testing.allocator.free(a);
    const b = try defaultsText(testing.allocator, null);
    defer testing.allocator.free(b);
    const other = try defaultsText(testing.allocator, .{ .filter_cutoff, 900.0 });
    defer testing.allocator.free(other);
    const old = Analysis{ .axes = .{ 0.1, 0.2, 0.3, 0.4, 0.5 }, .width = 0.25 };
    try testing.expectEqual(old, unchanged(testing.allocator, b, a, old).?);
    try testing.expect(!sameSound(testing.allocator, a, other));
    try testing.expect(unchanged(testing.allocator, other, a, old) == null);
    try testing.expect(unchanged(testing.allocator, b, a, null) == null);
    try testing.expect(unchanged(testing.allocator, b, null, old) == null);
}

test "sound_meta: a failed measurement keeps the old character, or none, and says why" {
    const old = Analysis{ .axes = .{ 0.1, 0.2, 0.3, 0.4, 0.5 }, .width = 0.25 };
    const kept = measured(error.Silent, old);
    try testing.expectEqual(Outcome.kept_after_error, kept.outcome);
    try testing.expectEqual(old, kept.character.?);
    try testing.expectEqual(@as(?Error, error.Silent), kept.err);
    const none = measured(error.Silent, null);
    try testing.expectEqual(Outcome.none_after_error, none.outcome);
    try testing.expect(none.character == null);
    const new = measured(.{ .axes = .{ 0.5, 0.5, 0.5, 0.5, 0.5 } }, old);
    try testing.expectEqual(Outcome.measured, new.outcome);
    try testing.expectEqual(@as(f64, 0.5), new.character.?.axes[0]);
}

test "sound_meta: a preset whose sample file is missing is measured when the file is there" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = try tmp.dir.realpath(".", &dir_buf);
    const file = try std.fmt.allocPrint(testing.allocator, "{s}/tone.wav", .{dir});
    defer testing.allocator.free(file);
    var paths: sample_paths.Paths = .{.{sample_paths.Path{}} ** sample_paths.OSCS} ** sample_paths.LAYERS;
    @memcpy(paths[0][1].bytes[0..file.len], file);
    paths[0][1].len = file.len;
    const tail = try testing.allocator.alloc(u8, sample_paths.SECTION_MAX);
    defer testing.allocator.free(tail);
    var layers: [format.LAYERS][param.PARAM_COUNT]f64 = undefined;
    for (&layers, 0..) |*l, i| l.* = param.ParamSnapshot.init_defaults_of(i).values;
    var src = format.Source{ .layers = undefined, .scenes = .{.{null} ** format.SCENES} ** format.LAYERS, .tail = tail[0..sample_paths.write_paths(&paths, tail)], .meta = .{ .name = "t", .category = "pad" } };
    for (&src.layers, &layers) |*to, *values| to.* = values;
    const text = try format.writeAlloc(testing.allocator, &src);
    defer testing.allocator.free(text);

    // Oscillator 1 sounds without the file of oscillator 2, and is not
    // taken for the preset; nor does it keep what it sounded like before.
    var cancel = render.Cancel.init(false);
    try testing.expectError(error.SampleMissing, measureText(testing.allocator, text, &.{}, &cancel));
    const old = Analysis{ .axes = .{ 0.1, 0.2, 0.3, 0.4, 0.5 }, .width = 0.25 };
    try testing.expectEqual(Decision{ .outcome = .none_after_error, .err = error.SampleMissing }, measured(error.SampleMissing, old));

    var tone: [4410]f32 = undefined;
    for (&tone, 0..) |*s, i| s.* = 0.5 * @sin(2.0 * std.math.pi * 261.6 * @as(f32, @floatFromInt(i)) / 44100.0);
    try @import("wav.zig").write(file, &tone, &tone, 44100);
    _ = try measureText(testing.allocator, text, &.{}, &cancel);

    // The same sound by its name in a bank: without a bank, in one that does
    // not have the file, and in its own.
    src.tail = &.{};
    src.samples[0][1] = "tone.wav";
    const named = try format.writeAlloc(testing.allocator, &src);
    defer testing.allocator.free(named);
    try tmp.dir.makeDir("empty");
    try tmp.dir.makeDir("samples");
    try tmp.dir.copyFile("tone.wav", tmp.dir, "samples/tone.wav", .{});
    const empty = try std.fmt.allocPrint(testing.allocator, "{s}/empty", .{dir});
    defer testing.allocator.free(empty);
    for ([_][]const []const u8{ &.{}, &.{empty} }) |banks| try testing.expectError(error.SampleMissing, measureText(testing.allocator, named, banks, &cancel));
    _ = try measureText(testing.allocator, named, &.{ empty, dir }, &cancel);
}

test "sound_meta: a real preset is measured as analyse measures it" {
    const text = try defaultsText(testing.allocator, null);
    defer testing.allocator.free(text);
    var cancel = render.Cancel.init(false);
    const found = try measureText(testing.allocator, text, &.{}, &cancel);
    for (found.axes) |v| try testing.expect(std.math.isFinite(v) and v >= 0 and v <= 1);
    try testing.expect(found.width.? >= 0 and found.width.? <= 1);
    try testing.expect(found.mod_rate_hz.? >= 0 and found.mod_rate_hz.? <= format.MOD_RATE_MAX_HZ);
    try testing.expectError(error.NotAPreset, measureText(testing.allocator, "no preset", &.{}, &cancel));
    // The engine ends: given up before the first block.
    cancel.store(true, .release);
    try testing.expectError(error.Cancelled, measureText(testing.allocator, text, &.{}, &cancel));
}

test "character: a take that is given up while it plays ends there" {
    const text = try defaultsText(testing.allocator, null);
    defer testing.allocator.free(text);
    var report = format.Report{};
    const doc = try format.parse(testing.allocator, text, &report);
    defer doc.deinit();
    var cancel = render.Cancel.init(false);
    const later = struct {
        fn set(flag: *render.Cancel) void {
            std.Thread.sleep(20 * std.time.ns_per_ms);
            flag.store(true, .release);
        }
    };
    const thread = try std.Thread.spawn(.{}, later.set, .{&cancel});
    defer thread.join();
    // A minute of sound: far more than is played in 20 ms.
    const minute = render.Score{ .notes = &.{.{ .key = 48, .on_s = 0.1, .off_s = 59.0 }}, .length_s = 60.0 };
    try testing.expectError(error.Cancelled, render.renderUntil(testing.allocator, doc, minute, &cancel));
}
