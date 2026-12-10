//! The memory of a server of the websocket library: what the library frees while it stops stays where it is until its threads have ended.

const std = @import("std");
const Alignment = std.mem.Alignment;

/// The library ends in the wrong order: its worker frees the connections
/// and then waits for the threads that work on them. One that was still
/// ending a connection (a client that left as the server stopped) took the
/// connection's lock in memory that was given back: a crash, in a plugin
/// that of the host. So the server's memory goes through here: from `keep`
/// on nothing is given back, until `give_back` once the threads are joined.
pub const ServerMemory = struct {
    child: std.mem.Allocator,
    keeping: std.atomic.Value(bool) = .init(false),
    mutex: std.Thread.Mutex = .{},
    kept: std.ArrayList(Block) = .empty,

    const Block = struct { memory: []u8, alignment: Alignment };

    /// On the heap: the server that holds its allocator is moved about.
    pub fn create(child: std.mem.Allocator) !*ServerMemory {
        const self = try child.create(ServerMemory);
        self.* = .{ .child = child };
        return self;
    }

    /// After the server's deinit.
    pub fn destroy(self: *ServerMemory) void {
        self.give_back();
        self.child.destroy(self);
    }

    pub fn allocator(self: *ServerMemory) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }

    pub fn keep(self: *ServerMemory) void {
        self.keeping.store(true, .release);
    }

    /// No thread of the server runs any more.
    pub fn give_back(self: *ServerMemory) void {
        self.keeping.store(false, .release);
        for (self.kept.items) |block| self.child.rawFree(block.memory, block.alignment, @returnAddress());
        self.kept.clearAndFree(self.child);
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: Alignment, ret_addr: usize) ?[*]u8 {
        const self: *ServerMemory = @ptrCast(@alignCast(ctx));
        return self.child.rawAlloc(len, alignment, ret_addr);
    }

    fn resize(ctx: *anyopaque, memory: []u8, alignment: Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *ServerMemory = @ptrCast(@alignCast(ctx));
        // Cut shorter it would give back its end.
        if (self.keeping.load(.acquire)) return false;
        return self.child.rawResize(memory, alignment, new_len, ret_addr);
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self: *ServerMemory = @ptrCast(@alignCast(ctx));
        if (self.keeping.load(.acquire)) return null;
        return self.child.rawRemap(memory, alignment, new_len, ret_addr);
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: Alignment, ret_addr: usize) void {
        const self: *ServerMemory = @ptrCast(@alignCast(ctx));
        if (!self.keeping.load(.acquire)) return self.child.rawFree(memory, alignment, ret_addr);
        self.mutex.lock();
        defer self.mutex.unlock();
        // No room to note it: lost, which is better than gone under a thread.
        self.kept.append(self.child, .{ .memory = memory, .alignment = alignment }) catch {};
    }
};

// ── Tests ───────────────────────────────────────────────────────────

test "server memory: what is freed while it keeps can still be read, and is given back after" {
    const memory = try ServerMemory.create(std.testing.allocator);
    defer memory.destroy();
    const a = memory.allocator();
    const before = try a.alloc(u8, 100);
    const under = try a.alignedAlloc(u32, .@"64", 100);
    @memset(under, 7);
    a.free(before);
    try std.testing.expectEqual(@as(usize, 0), memory.kept.items.len);
    memory.keep();
    try std.testing.expect(!a.resize(under, 10));
    a.free(try a.alloc(u8, 10));
    a.rawFree(std.mem.sliceAsBytes(under), .@"64", @returnAddress());
    try std.testing.expectEqual(@as(usize, 2), memory.kept.items.len);
    for (under) |x| try std.testing.expectEqual(@as(u32, 7), x);
    // The testing allocator finds what is not given back.
    memory.give_back();
    try std.testing.expectEqual(@as(usize, 0), memory.kept.items.len);
}
