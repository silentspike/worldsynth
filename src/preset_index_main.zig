//! worldsynth-preset-index: the master index of a bank, for the build
//! (build.zig runs it over presets/factory and installs what it writes).
//! The preset tool has the same as `index`; this one has no engine in it and
//! is built in seconds.
//!
//!   worldsynth-preset-index write BANK INDEX
//!   worldsynth-preset-index verify BANK INDEX

const std = @import("std");
const index = @import("presets/index.zig");

pub fn main() !u8 {
    var arena_state = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const args = try std.process.argsAlloc(arena);
    // On stderr: the build shows it when the step fails.
    var buf: [4096]u8 = undefined;
    var err_writer = std.fs.File.stderr().writerStreaming(&buf);
    const said = &err_writer.interface;
    defer said.flush() catch {};
    const write = args.len == 4 and std.mem.eql(u8, args[1], "write");
    if (!write and !(args.len == 4 and std.mem.eql(u8, args[1], "verify"))) {
        try said.writeAll("usage: worldsynth-preset-index write|verify BANK INDEX\n");
        return 2;
    }
    const done = if (write) index.writeFile(arena, args[2], args[3], said) else index.verifyFile(arena, args[2], args[3], said);
    done catch |err| {
        if (err != error.Failed) try said.print("{s}: {s}\n", .{ args[2], @errorName(err) });
        return 1;
    };
    return 0;
}
