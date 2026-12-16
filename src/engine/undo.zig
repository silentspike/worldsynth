const std = @import("std");
const builtin = @import("builtin");
const param = @import("param.zig");

// ── Undo and redo of the engine (WP-123, connected in #535) ─────────
// The engine keeps one history for every client: what a UI, the command
// line or a controller of the WebSocket changed, step by step, each step
// the values before and after of what it changed. A step is
//
//   - a gesture of a client (a knob dragged, the XY pad, a point of an
//     MSEG: `gesture` with held true to false),
//   - else the changes of one client that follow each other closer than
//     IDLE_MS (arrow keys on one control are one step),
//   - or a change of the sound as a whole (INIT, a preset, a scene, a
//     tuning), taken as the difference of the state before and after.
//
// What is kept is the difference only: a step of a knob is one value, a
// preset some hundred. Objects (the shapes of the MSEGs, the patterns of
// the sequencers, the tuning) are kept as the bytes of their value before
// and after. All steps together stay within MAX_STEPS, MAX_VALUES and
// MAX_BYTES, the oldest go first; the last step always stays. Undo puts
// back the values before through the same ways a client sets them, redo the
// values after; the clients hear of them as of any change. Neither touches
// the audio thread: the history belongs to the threads of the WebSocket (a
// lock), and allocates there.
//
// Before #535 this file was a ring of 100 whole snapshots of layer A,
// used by no one; the UI kept a history of its own, which a second window
// or a reload of the page did not share and the command line did not reach.

pub const MAX_STEPS: usize = 200;
/// The most values all steps together keep (a preset is some 1200).
pub const MAX_VALUES: usize = 100_000;
/// The most bytes all steps together keep of shapes, patterns, tunings and scenes.
pub const MAX_BYTES: usize = 64 << 20;
/// The most clients with a step open at once (the server's MAX_CLIENTS).
pub const MAX_OPEN: usize = 16;
/// Changes of one client closer than this are one step.
pub const IDLE_MS: i64 = 400;
pub const LABEL_MAX: usize = 64;

/// `sample`: the path of the file of one oscillator's sample engine (`idx`:
/// the oscillator; empty: none), loaded again when it is put back.
/// `scenes`: the four scenes of a layer and what its morph moved (scenes.Kept).
pub const ObjectKind = enum(u8) { mseg = 0, pattern = 1, tuning = 2, sample = 3, scenes = 4 };

pub const Kind = enum(u8) { edit = 0, init = 1, preset = 2, scene = 3, tuning = 4 };

pub const ParamChange = struct {
    layer: u8,
    id: u16,
    before: f64,
    after: f64,
    /// Whether the morph moved it before the change (scenes.SceneManager):
    /// undone, it does again; done again, it does not. Null: not a matter of
    /// this step.
    morphs: ?bool = null,
};

pub const ObjectChange = struct {
    kind: ObjectKind,
    layer: u8,
    idx: u8,
    /// Owned by the step.
    before: []u8,
    after: []u8,

    fn same_key(self: *const ObjectChange, kind: ObjectKind, layer: u8, idx: u8) bool {
        return self.kind == kind and self.layer == layer and self.idx == idx;
    }
};

pub const Step = struct {
    kind: Kind = .edit,
    label: [LABEL_MAX]u8 = [_]u8{0} ** LABEL_MAX,
    label_len: u8 = 0,
    params: std.ArrayListUnmanaged(ParamChange) = .{},
    objects: std.ArrayListUnmanaged(ObjectChange) = .{},

    pub fn set_label(self: *Step, text: []const u8) void {
        const n = @min(text.len, LABEL_MAX);
        @memcpy(self.label[0..n], text[0..n]);
        self.label_len = @intCast(n);
    }

    pub fn label_str(self: *const Step) []const u8 {
        return self.label[0..self.label_len];
    }

    pub fn deinit(self: *Step, alloc: std.mem.Allocator) void {
        for (self.objects.items) |o| {
            alloc.free(o.before);
            alloc.free(o.after);
        }
        self.objects.deinit(alloc);
        self.params.deinit(alloc);
        self.* = .{};
    }

    /// A value changed: the first value before stays, the last after counts.
    pub fn add_param(self: *Step, alloc: std.mem.Allocator, layer: u8, id: u16, before: f64, after: f64, morphs: ?bool) !void {
        for (self.params.items) |*p| {
            if (p.layer == layer and p.id == id) {
                p.after = after;
                return;
            }
        }
        try self.params.append(alloc, .{ .layer = layer, .id = id, .before = before, .after = after, .morphs = morphs });
    }

    /// An object changed (its bytes are copied).
    pub fn add_object(self: *Step, alloc: std.mem.Allocator, kind: ObjectKind, layer: u8, idx: u8, before: []const u8, after: []const u8) !void {
        for (self.objects.items) |*o| {
            if (!o.same_key(kind, layer, idx)) continue;
            const copy = try alloc.dupe(u8, after);
            alloc.free(o.after);
            o.after = copy;
            return;
        }
        const b = try alloc.dupe(u8, before);
        errdefer alloc.free(b);
        const a = try alloc.dupe(u8, after);
        errdefer alloc.free(a);
        try self.objects.append(alloc, .{ .kind = kind, .layer = layer, .idx = idx, .before = b, .after = a });
    }

    /// The bytes of its objects, before and after.
    fn object_bytes(self: *const Step) usize {
        var n: usize = 0;
        for (self.objects.items) |o| n += o.before.len + o.after.len;
        return n;
    }

    /// What came back to where it was is no change; true when nothing is left.
    fn drop_unchanged(self: *Step, alloc: std.mem.Allocator) bool {
        var i: usize = 0;
        while (i < self.params.items.len) {
            const p = self.params.items[i];
            if (same_value(p.before, p.after)) _ = self.params.orderedRemove(i) else i += 1;
        }
        i = 0;
        while (i < self.objects.items.len) {
            const o = self.objects.items[i];
            if (std.mem.eql(u8, o.before, o.after)) {
                alloc.free(o.before);
                alloc.free(o.after);
                _ = self.objects.orderedRemove(i);
            } else i += 1;
        }
        return self.params.items.len == 0 and self.objects.items.len == 0;
    }
};

/// Two values the same (NaN is no value any client sets; bits compared).
fn same_value(a: f64, b: f64) bool {
    return @as(u64, @bitCast(a)) == @as(u64, @bitCast(b));
}

/// Where undo and redo put values back: the ways a client sets them.
pub const Target = struct {
    ctx: *anyopaque,
    /// `morphs`: whether the morph moves it from now on, null as it is.
    set_param: *const fn (ctx: *anyopaque, layer: u8, id: u16, value: f64, morphs: ?bool) void,
    set_object: *const fn (ctx: *anyopaque, kind: ObjectKind, layer: u8, idx: u8, bytes: []const u8) void,
    /// Around all of it but the files, which take their time to load and
    /// come first: the morphs stand still, so that none meets half a sound.
    hold: ?*const fn (ctx: *anyopaque, held: bool) void = null,

    const Way = enum { before, after };

    fn put(self: *const Target, step: *const Step, comptime way: Way) void {
        for (step.objects.items) |*o| {
            if (o.kind == .sample) self.set_object(self.ctx, o.kind, o.layer, o.idx, @field(o, @tagName(way)));
        }
        if (self.hold) |hold| hold(self.ctx, true);
        defer if (self.hold) |hold| hold(self.ctx, false);
        for (step.objects.items) |*o| {
            if (o.kind != .sample) self.set_object(self.ctx, o.kind, o.layer, o.idx, @field(o, @tagName(way)));
        }
        for (step.params.items) |p| switch (way) {
            .before => self.set_param(self.ctx, p.layer, p.id, p.before, p.morphs),
            .after => self.set_param(self.ctx, p.layer, p.id, p.after, if (p.morphs != null) false else null),
        };
    }
};

/// What the clients are shown of the next step to undo or redo.
pub const Summary = struct {
    kind: Kind,
    label: [LABEL_MAX]u8,
    label_len: u8,
    /// The first value of the step (an edit names its control by it).
    layer: u8,
    id: u16,
    params: usize,
    objects: usize,
    object_kind: ?ObjectKind,

    pub fn label_str(self: *const Summary) []const u8 {
        return self.label[0..self.label_len];
    }
};

pub const Status = struct {
    undo: usize,
    redo: usize,
    next_undo: ?Summary,
    next_redo: ?Summary,
};

const Open = struct {
    client: ?*const anyopaque,
    step: Step,
    /// Gestures of the client that are held (several at once are one step).
    held: u8,
    last_ms: i64,
};

pub const History = struct {
    allocator: std.mem.Allocator,
    /// Never held while a step is put back: that may read files, and every
    /// move of a control and the server's tick take it.
    mutex: std.Thread.Mutex = .{},
    /// One undo or redo at a time.
    turning: std.Thread.Mutex = .{},
    /// Steps done so far: one done while another is put back leaves nothing to redo.
    commits: u64 = 0,
    undos: std.ArrayListUnmanaged(Step) = .{},
    redos: std.ArrayListUnmanaged(Step) = .{},
    open: [MAX_OPEN]?Open = [_]?Open{null} ** MAX_OPEN,
    /// Counts every change of what `status` says (the pusher's).
    version: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),

    pub fn init(allocator: std.mem.Allocator) History {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *History) void {
        self.clear();
        self.undos.deinit(self.allocator);
        self.redos.deinit(self.allocator);
    }

    /// Nothing is left to undo or to redo: the sound is another one, and no
    /// step leads there (the plugin's host loaded it and has an undo of its
    /// own for that). A step holds what differed, not the whole sound: put
    /// back into another sound it makes one that never was.
    pub fn clear(self: *History) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        for (&self.open) |*o| if (o.*) |*open| {
            open.step.deinit(self.allocator);
            o.* = null;
        };
        clear_list(self.allocator, &self.undos);
        clear_list(self.allocator, &self.redos);
        // Nor does a step come back that is being put back right now.
        self.commits +%= 1;
        self.bump();
    }

    fn clear_list(alloc: std.mem.Allocator, list: *std.ArrayListUnmanaged(Step)) void {
        for (list.items) |*s| s.deinit(alloc);
        list.clearRetainingCapacity();
    }

    fn bump(self: *History) void {
        _ = self.version.fetchAdd(1, .release);
    }

    /// The open step of `client`, closing it first when it went idle.
    fn open_of(self: *History, client: ?*const anyopaque, now_ms: i64) ?*Open {
        var free: ?usize = null;
        for (&self.open, 0..) |*o, i| {
            if (o.*) |*open| {
                if (open.client != client) continue;
                if (open.held == 0 and now_ms - open.last_ms > IDLE_MS) {
                    self.close_locked(i);
                    free = i;
                    break;
                }
                return open;
            } else if (free == null) free = i;
        }
        const at = free orelse {
            // Every slot taken: the oldest step closes for this one.
            var oldest: usize = 0;
            for (self.open, 0..) |o, i| {
                if (o.?.last_ms < self.open[oldest].?.last_ms) oldest = i;
            }
            self.close_locked(oldest);
            self.open[oldest] = .{ .client = client, .step = .{}, .held = 0, .last_ms = now_ms };
            return &self.open[oldest].?;
        };
        self.open[at] = .{ .client = client, .step = .{}, .held = 0, .last_ms = now_ms };
        return &self.open[at].?;
    }

    /// A client set a parameter (the value it had, the value it has).
    pub fn param(self: *History, client: ?*const anyopaque, layer: u8, id: u16, before: f64, after: f64, morphs: ?bool, now_ms: i64) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        const open = self.open_of(client, now_ms) orelse return;
        open.step.add_param(self.allocator, layer, id, before, after, morphs) catch return;
        open.last_ms = now_ms;
    }

    /// A client set an object (its bytes before and after).
    pub fn object(self: *History, client: ?*const anyopaque, kind: ObjectKind, layer: u8, idx: u8, before: []const u8, after: []const u8, now_ms: i64) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        const open = self.open_of(client, now_ms) orelse return;
        open.step.add_object(self.allocator, kind, layer, idx, before, after) catch return;
        open.last_ms = now_ms;
    }

    /// A client takes a control (held) or lets it go: its changes in between are one step.
    pub fn gesture(self: *History, client: ?*const anyopaque, held: bool, now_ms: i64) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (held) {
            // A step before the first gesture is a step of its own.
            if (self.find_locked(client)) |open| {
                if (open.held == 0) self.close_client_locked(client);
            }
            const open = self.open_of(client, now_ms) orelse return;
            open.held +|= 1;
            open.last_ms = now_ms;
        } else {
            const open = self.find_locked(client) orelse return;
            open.held -|= 1;
            if (open.held == 0) self.close_client_locked(client);
        }
    }

    /// A client left: what it had open is a step.
    pub fn forget(self: *History, client: ?*const anyopaque) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        self.close_client_locked(client);
    }

    /// The steps that went idle close (the server's tick).
    pub fn tick(self: *History, now_ms: i64) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        for (self.open, 0..) |o, i| {
            const open = o orelse continue;
            if (open.held == 0 and now_ms - open.last_ms > IDLE_MS) self.close_locked(i);
        }
    }

    fn find_locked(self: *History, client: ?*const anyopaque) ?*Open {
        for (&self.open) |*o| {
            if (o.*) |*open| if (open.client == client) return open;
        }
        return null;
    }

    fn close_client_locked(self: *History, client: ?*const anyopaque) void {
        for (self.open, 0..) |o, i| {
            if (o) |open| if (open.client == client) self.close_locked(i);
        }
    }

    fn close_all_locked(self: *History) void {
        for (self.open, 0..) |o, i| if (o != null) self.close_locked(i);
    }

    fn close_locked(self: *History, i: usize) void {
        var step = (self.open[i] orelse return).step;
        self.open[i] = null;
        self.commit_locked(&step);
    }

    /// A step done (owned by the history from here on; nothing in it: dropped).
    pub fn commit(self: *History, step: *Step) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        // What clients had open came before.
        self.close_all_locked();
        self.commit_locked(step);
    }

    fn commit_locked(self: *History, step: *Step) void {
        if (step.drop_unchanged(self.allocator)) {
            step.deinit(self.allocator);
            return;
        }
        self.undos.append(self.allocator, step.*) catch {
            step.deinit(self.allocator);
            return;
        };
        step.* = .{};
        self.commits +%= 1;
        clear_list(self.allocator, &self.redos);
        self.trim_locked();
        self.bump();
    }

    /// The oldest steps go beyond MAX_STEPS, MAX_VALUES or MAX_BYTES.
    fn trim_locked(self: *History) void {
        var values: usize = 0;
        var bytes: usize = 0;
        for (self.undos.items) |s| {
            values += s.params.items.len;
            bytes += s.object_bytes();
        }
        while (self.undos.items.len > 1 and (self.undos.items.len > MAX_STEPS or values > MAX_VALUES or bytes > MAX_BYTES)) {
            var oldest = self.undos.orderedRemove(0);
            values -= oldest.params.items.len;
            bytes -= oldest.object_bytes();
            oldest.deinit(self.allocator);
        }
    }

    /// Undo the last step: its values before go back. False when there is none.
    pub fn undo(self: *History, target: Target) bool {
        self.turning.lock();
        defer self.turning.unlock();
        var step, const commits = self.take(&self.undos) orelse return false;
        target.put(&step, .before);
        self.give(&self.redos, &step, commits);
        return true;
    }

    /// Redo the last step undone: its values after go back. False when there is none.
    pub fn redo(self: *History, target: Target) bool {
        self.turning.lock();
        defer self.turning.unlock();
        var step, const commits = self.take(&self.redos) orelse return false;
        target.put(&step, .after);
        self.give(&self.undos, &step, commits);
        return true;
    }

    /// The last step of a list to be put back, and the steps done until then.
    fn take(self: *History, from: *std.ArrayListUnmanaged(Step)) ?struct { Step, u64 } {
        self.mutex.lock();
        defer self.mutex.unlock();
        self.close_all_locked();
        const step = from.pop() orelse return null;
        self.bump();
        return .{ step, self.commits };
    }

    /// A step put back, to the other list. Where a client changed something
    /// meanwhile it is gone, as any step to redo is after a new one.
    fn give(self: *History, to: *std.ArrayListUnmanaged(Step), step: *Step, commits: u64) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.commits != commits) return step.deinit(self.allocator);
        to.append(self.allocator, step.*) catch step.deinit(self.allocator);
        self.bump();
    }

    pub fn status(self: *History) Status {
        self.mutex.lock();
        defer self.mutex.unlock();
        return .{
            .undo = self.undos.items.len,
            .redo = self.redos.items.len,
            .next_undo = if (self.undos.items.len > 0) summary_of(&self.undos.items[self.undos.items.len - 1]) else null,
            .next_redo = if (self.redos.items.len > 0) summary_of(&self.redos.items[self.redos.items.len - 1]) else null,
        };
    }
};

fn summary_of(step: *const Step) Summary {
    const first: ?ParamChange = if (step.params.items.len > 0) step.params.items[0] else null;
    // A step of objects alone names its first object: layer and index.
    const object: ?ObjectChange = if (step.objects.items.len > 0) step.objects.items[0] else null;
    return .{
        .kind = step.kind,
        .label = step.label,
        .label_len = step.label_len,
        .layer = if (first) |f| f.layer else if (object) |o| o.layer else 0,
        .id = if (first) |f| f.id else if (object) |o| o.idx else 0,
        .params = step.params.items.len,
        .objects = step.objects.items.len,
        .object_kind = if (object) |o| o.kind else null,
    };
}

/// The step of a change of the sound as a whole: every parameter of every
/// layer that differs between two states (objects are added by the caller).
pub fn diff_params(step: *Step, alloc: std.mem.Allocator, before: []const *const param.ParamSnapshot, after: []const *const param.ParamSnapshot) !void {
    for (before, after, 0..) |b, a, layer| {
        for (b.values, a.values, 0..) |vb, va, id| {
            if (!same_value(vb, va)) try step.params.append(alloc, .{ .layer = @intCast(layer), .id = @intCast(id), .before = vb, .after = va });
        }
    }
}

/// `{"type":"undo_state","undo":N,"redo":M,"next_undo":{…}|null,"next_redo":{…}|null}`;
/// a step: its kind, its label (a preset's name, INIT …), the first value
/// it changed (layer, number within the layer), how many values and objects.
pub fn format_status(status: Status, buf: []u8) usize {
    var w = std.Io.Writer.fixed(buf);
    write_status(&w, status) catch return 0;
    return w.buffered().len;
}

fn write_status(w: *std.Io.Writer, status: Status) !void {
    try w.print("{{\"type\":\"undo_state\",\"undo\":{d},\"redo\":{d},\"next_undo\":", .{ status.undo, status.redo });
    try write_summary(w, status.next_undo);
    try w.writeAll(",\"next_redo\":");
    try write_summary(w, status.next_redo);
    try w.writeByte('}');
}

fn write_summary(w: *std.Io.Writer, summary: ?Summary) !void {
    const s = summary orelse return w.writeAll("null");
    try w.print("{{\"kind\":\"{s}\",\"label\":{f},\"layer\":{d},\"id\":{d},\"params\":{d},\"objects\":{d},\"object\":", .{
        @tagName(s.kind), std.json.fmt(s.label_str(), .{}), s.layer, s.id, s.params, s.objects,
    });
    if (s.object_kind) |k| try w.print("\"{s}\"", .{@tagName(k)}) else try w.writeAll("null");
    try w.writeByte('}');
}

// ── Tests ─────────────────────────────────────────────────────────────

const testing = std.testing;

/// A target that is a plain table: values by (layer, id), objects by key.
const Board = struct {
    values: [4][1024]f64 = [_][1024]f64{[_]f64{0.0} ** 1024} ** 4,
    object: [4]u8 = .{ 0, 0, 0, 0 },
    sets: usize = 0,

    fn target(self: *Board) Target {
        return .{ .ctx = self, .set_param = set_param, .set_object = set_object };
    }
    fn set_param(ctx: *anyopaque, layer: u8, id: u16, value: f64, _: ?bool) void {
        const self: *Board = @ptrCast(@alignCast(ctx));
        self.values[layer][id] = value;
        self.sets += 1;
    }
    fn set_object(ctx: *anyopaque, kind: ObjectKind, layer: u8, idx: u8, bytes: []const u8) void {
        _ = kind;
        _ = idx;
        const self: *Board = @ptrCast(@alignCast(ctx));
        self.object[layer] = bytes[0];
    }
    /// A client sets a value: the board and the history.
    fn set(self: *Board, h: *History, client: ?*const anyopaque, layer: u8, id: u16, value: f64, now: i64) void {
        h.param(client, layer, id, self.values[layer][id], value, null, now);
        self.values[layer][id] = value;
    }
};

const ui_a: u8 = 1;
const ui_b: u8 = 2;

test "undo: a gesture is one step; undo puts back the values before, redo the values after" {
    var h = History.init(testing.allocator);
    defer h.deinit();
    var board = Board{};
    h.gesture(&ui_a, true, 0);
    board.set(&h, &ui_a, 0, 31, 500.0, 10);
    board.set(&h, &ui_a, 0, 31, 800.0, 20);
    board.set(&h, &ui_a, 0, 32, 0.5, 30);
    h.gesture(&ui_a, false, 40);
    try testing.expectEqual(@as(usize, 1), h.status().undo);
    try testing.expect(h.undo(board.target()));
    try testing.expectEqual(@as(f64, 0.0), board.values[0][31]);
    try testing.expectEqual(@as(f64, 0.0), board.values[0][32]);
    try testing.expectEqual(@as(usize, 1), h.status().redo);
    try testing.expect(h.redo(board.target()));
    try testing.expectEqual(@as(f64, 800.0), board.values[0][31]);
    try testing.expectEqual(@as(f64, 0.5), board.values[0][32]);
    try testing.expect(!h.redo(board.target()));
}

test "undo: two gestures held at once (the XY pad) are one step; changes apart in time are two" {
    var h = History.init(testing.allocator);
    defer h.deinit();
    var board = Board{};
    h.gesture(&ui_a, true, 0);
    h.gesture(&ui_a, true, 0);
    board.set(&h, &ui_a, 0, 250, 0.3, 5);
    h.gesture(&ui_a, false, 10);
    board.set(&h, &ui_a, 0, 251, 0.7, 15);
    h.gesture(&ui_a, false, 20);
    try testing.expectEqual(@as(usize, 1), h.status().undo);
    // Arrow keys: close together one step, after a pause another.
    board.set(&h, &ui_a, 0, 40, 0.1, 1000);
    board.set(&h, &ui_a, 0, 40, 0.2, 1100);
    board.set(&h, &ui_a, 0, 40, 0.3, 1200 + IDLE_MS + 1);
    h.tick(3000);
    try testing.expectEqual(@as(usize, 3), h.status().undo);
    try testing.expect(h.undo(board.target()));
    try testing.expectEqual(@as(f64, 0.2), board.values[0][40]);
    try testing.expect(h.undo(board.target()));
    try testing.expectEqual(@as(f64, 0.0), board.values[0][40]);
}

test "undo: what two clients change is a step of each; a new step clears redo; a step that comes back is none" {
    var h = History.init(testing.allocator);
    defer h.deinit();
    var board = Board{};
    board.set(&h, &ui_a, 0, 31, 1.0, 0);
    board.set(&h, &ui_b, 1, 31, 2.0, 0);
    h.tick(1000);
    try testing.expectEqual(@as(usize, 2), h.status().undo);
    try testing.expect(h.undo(board.target()));
    try testing.expectEqual(@as(usize, 1), h.status().redo);
    board.set(&h, &ui_a, 2, 5, 3.0, 2000);
    h.tick(4000);
    try testing.expectEqual(@as(usize, 0), h.status().redo);
    // There and back within one step: nothing to undo.
    const before = h.status().undo;
    h.gesture(&ui_a, true, 5000);
    board.set(&h, &ui_a, 0, 7, 9.0, 5001);
    board.set(&h, &ui_a, 0, 7, 0.0, 5002);
    h.gesture(&ui_a, false, 5003);
    try testing.expectEqual(before, h.status().undo);
}

test "undo: objects go back as their bytes; a whole step diffs every layer; the status names what comes" {
    var h = History.init(testing.allocator);
    defer h.deinit();
    var board = Board{};
    h.object(&ui_a, .mseg, 1, 2, &[_]u8{7}, &[_]u8{9}, 0);
    h.forget(&ui_a);
    try testing.expect(h.undo(board.target()));
    try testing.expectEqual(@as(u8, 7), board.object[1]);
    try testing.expect(h.redo(board.target()));
    try testing.expectEqual(@as(u8, 9), board.object[1]);

    const a = try testing.allocator.create([2]param.ParamSnapshot);
    defer testing.allocator.destroy(a);
    a[0] = param.ParamSnapshot.init_defaults();
    a[1] = param.ParamSnapshot.init_defaults_of(1);
    const b = try testing.allocator.create([2]param.ParamSnapshot);
    defer testing.allocator.destroy(b);
    b.* = a.*;
    b[0].values[31] = 123.0;
    b[1].values[64] = 0.25;
    var step = Step{ .kind = .preset };
    step.set_label("Warm \"Pad\"");
    try diff_params(&step, testing.allocator, &.{ &a[0], &a[1] }, &.{ &b[0], &b[1] });
    try testing.expectEqual(@as(usize, 2), step.params.items.len);
    h.commit(&step);
    var buf: [512]u8 = undefined;
    const len = format_status(h.status(), &buf);
    try testing.expectEqualStrings(
        "{\"type\":\"undo_state\",\"undo\":2,\"redo\":0,\"next_undo\":{\"kind\":\"preset\",\"label\":\"Warm \\\"Pad\\\"\",\"layer\":0,\"id\":31,\"params\":2,\"objects\":0,\"object\":null},\"next_redo\":null}",
        buf[0..len],
    );
    try testing.expect(h.undo(board.target()));
    try testing.expectEqual(@as(f64, a[0].values[31]), board.values[0][31]);
    try testing.expectEqual(@as(f64, a[1].values[64]), board.values[1][64]);
}

test "undo: the files of a step go back first, all the rest while the target holds still" {
    const Log = struct {
        held: bool = false,
        said: [16]u8 = undefined,
        n: usize = 0,
        fn say(ctx: *anyopaque, what: u8) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.said[self.n] = if (self.held) std.ascii.toUpper(what) else what;
            self.n += 1;
        }
        fn set_param(ctx: *anyopaque, _: u8, _: u16, _: f64, _: ?bool) void {
            say(ctx, 'p');
        }
        fn set_object(ctx: *anyopaque, kind: ObjectKind, _: u8, _: u8, _: []const u8) void {
            say(ctx, if (kind == .sample) 'f' else 'o');
        }
        fn hold(ctx: *anyopaque, held: bool) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            std.debug.assert(self.held != held);
            self.held = held;
        }
    };
    var h = History.init(testing.allocator);
    defer h.deinit();
    h.param(&ui_a, 0, 5, 0.0, 1.0, null, 0);
    h.object(&ui_a, .sample, 0, 0, "a.wav", "b.wav", 1);
    h.object(&ui_a, .scenes, 0, 0, "a", "b", 2);
    h.object(&ui_a, .sample, 0, 1, "a.wav", "b.wav", 3);
    h.tick(1_000_000);
    var log = Log{};
    const target = Target{ .ctx = &log, .set_param = Log.set_param, .set_object = Log.set_object, .hold = Log.hold };
    try testing.expect(h.undo(target) and h.redo(target));
    try testing.expectEqualStrings("ffOPffOP", log.said[0..log.n]);
    try testing.expect(!log.held);
}

test "undo: while a step is put back the history is free, and a change made meanwhile leaves nothing to redo" {
    const Slow = struct {
        history: *History,
        changes: bool,
        /// As a client does that moves a control while a file is read.
        fn set_param(ctx: *anyopaque, _: u8, _: u16, _: f64, _: ?bool) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.history.tick(0);
            if (!self.changes) return;
            self.history.param(&ui_b, 0, 9, 1.0, 2.0, null, 0);
            self.history.tick(1_000_000);
        }
        fn set_object(_: *anyopaque, _: ObjectKind, _: u8, _: u8, _: []const u8) void {}
    };
    for ([_]bool{ false, true }) |changes| {
        var h = History.init(testing.allocator);
        defer h.deinit();
        var slow = Slow{ .history = &h, .changes = changes };
        const target = Target{ .ctx = &slow, .set_param = Slow.set_param, .set_object = Slow.set_object };
        h.param(&ui_a, 0, 5, 0.0, 1.0, null, 0);
        h.tick(1_000_000);
        try testing.expect(h.undo(target));
        try testing.expectEqual(@as(usize, if (changes) 0 else 1), h.status().redo);
        try testing.expectEqual(@as(usize, if (changes) 1 else 0), h.status().undo);
    }
}

test "undo: a cleared history has nothing to undo or redo, not from a gesture still held nor from a step being put back" {
    var h = History.init(testing.allocator);
    defer h.deinit();
    var board = Board{};
    board.set(&h, &ui_a, 0, 31, 1.0, 0);
    h.tick(1000);
    board.set(&h, &ui_a, 0, 32, 1.0, 2000);
    h.tick(4000);
    try testing.expect(h.undo(board.target()));
    h.gesture(&ui_a, true, 5000);
    board.set(&h, &ui_a, 1, 33, 1.0, 5001);
    const version = h.version.load(.acquire);
    h.clear();
    try testing.expect(h.version.load(.acquire) != version);
    h.gesture(&ui_a, false, 5002);
    try testing.expectEqual(@as(usize, 0), h.status().undo + h.status().redo);
    try testing.expect(!h.undo(board.target()) and !h.redo(board.target()));

    // Cleared while a step is put back: it is not there to be done again.
    board.set(&h, &ui_a, 0, 31, 5.0, 6000);
    h.tick(8000);
    const Loading = struct {
        h: *History,
        fn set_param(ctx: *anyopaque, _: u8, _: u16, _: f64, _: ?bool) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.h.clear();
        }
        fn set_object(_: *anyopaque, _: ObjectKind, _: u8, _: u8, _: []const u8) void {}
    };
    var loading = Loading{ .h = &h };
    try testing.expect(h.undo(.{ .ctx = &loading, .set_param = Loading.set_param, .set_object = Loading.set_object }));
    try testing.expectEqual(@as(usize, 0), h.status().redo);

    // And it goes on from there.
    board.set(&h, &ui_a, 0, 31, 7.0, 9000);
    h.tick(11000);
    try testing.expectEqual(@as(usize, 1), h.status().undo);
}

test "undo: the history keeps MAX_STEPS steps, the oldest go" {
    var h = History.init(testing.allocator);
    defer h.deinit();
    var board = Board{};
    for (0..MAX_STEPS + 20) |i| {
        board.set(&h, &ui_a, 0, 31, @floatFromInt(i + 1), @intCast(i * 1000));
        h.tick(@intCast(i * 1000 + 999));
    }
    try testing.expectEqual(MAX_STEPS, h.status().undo);
    while (h.undo(board.target())) {}
    // The oldest 20 are gone: the first step that remains set 21 from 20.
    try testing.expectEqual(@as(f64, 20.0), board.values[0][31]);
}

test "undo: the objects are kept to MAX_BYTES, the oldest steps go, the last one stays whatever it weighs" {
    var h = History.init(testing.allocator);
    defer h.deinit();
    const half = 4 << 20;
    const bytes = try testing.allocator.alloc(u8, MAX_BYTES + 1);
    defer testing.allocator.free(bytes);
    @memset(bytes, 1);
    for (0..20) |i| h.object(&ui_a, .pattern, @intCast(i % 4), 0, bytes[0..half], bytes[1..half], @intCast(i * 1000));
    h.tick(1_000_000);
    // 8 MB a step but for a byte: eight of them.
    try testing.expectEqual(@as(usize, 8), h.status().undo);
    h.object(&ui_a, .pattern, 0, 0, bytes[0..1], bytes, 2_000_000);
    h.tick(3_000_000);
    try testing.expectEqual(@as(usize, 1), h.status().undo);
}

test "undo: a step of an object alone names the object's layer and index" {
    var h = History.init(testing.allocator);
    defer h.deinit();
    h.object(&ui_a, .mseg, 1, 2, "before", "after", 0);
    h.tick(1_000_000);
    const next = h.status().next_undo orelse return error.TestUnexpectedResult;
    try testing.expectEqual(ObjectKind.mseg, next.object_kind.?);
    try testing.expectEqual(@as(u8, 1), next.layer);
    try testing.expectEqual(@as(u16, 2), next.id);
}

test "benchmark: undo of a step of a preset (1200 values)" {
    var h = History.init(testing.allocator);
    defer h.deinit();
    const board = try testing.allocator.create(Board);
    defer testing.allocator.destroy(board);
    board.* = .{};
    var step = Step{ .kind = .preset };
    for (0..1200) |i| try step.params.append(testing.allocator, .{ .layer = @intCast(i % 4), .id = @intCast(i % 1000), .before = 0.0, .after = 1.0 });
    var timer = try std.time.Timer.start();
    h.commit(&step);
    const commit_us = @as(f64, @floatFromInt(timer.read())) / 1000.0;
    timer.reset();
    _ = h.undo(board.target());
    const undo_us = @as(f64, @floatFromInt(timer.read())) / 1000.0;
    std.debug.print("\n  [#535] undo history: commit of 1200 values {d:.1} us, undo {d:.1} us (mode={s})\n", .{ commit_us, undo_us, @tagName(builtin.mode) });
    try testing.expect(undo_us < 50_000.0);
}
