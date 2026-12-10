//! How this binary was built, as one line of JSON: the build mode,
//! the CPU model it was built for and the commit. The preset tool prints
//! it (`worldsynth-presets info`) and the plugin exports it
//! (`worldsynth_build_info`): the ears suite compares a preset through the
//! plugin with the tool's render sample for sample, which holds only for
//! two binaries of one mode, CPU and commit (a ReleaseSafe tool against the
//! ReleaseFast plugin differed by -116.8 dBFS on init-spectral).

const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");

pub const json: [:0]const u8 = std.fmt.comptimePrint(
    "{{\"build\":\"{s}\",\"cpu\":\"{s}\",\"commit\":\"{s}\"}}",
    .{ @tagName(builtin.mode), builtin.cpu.model.name, build_options.commit },
);

test "build info: the mode, CPU and commit of this build as JSON" {
    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, json, .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings(@tagName(builtin.mode), parsed.value.object.get("build").?.string);
    try std.testing.expectEqualStrings(builtin.cpu.model.name, parsed.value.object.get("cpu").?.string);
    try std.testing.expectEqualStrings(build_options.commit, parsed.value.object.get("commit").?.string);
}
