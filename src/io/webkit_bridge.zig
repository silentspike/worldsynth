const std = @import("std");
const scenes_mod = @import("../engine/scenes.zig");
const queue_mod = @import("../platform/midi_inbox.zig");

// ── WP-193: WebKit Bridge (Host → UI Push via evaluate_javascript) ────
// Scene-Worker-Thread liefert Events asynchron an diese Queue. Der GTK-
// Main-Thread drained die Queue per g_idle_add und ruft
// webkit_web_view_evaluate_javascript — das ist der einzige thread-safe
// Weg, Page-JS vom Zig-Code aus aufzurufen. WebKit ist strikt Main-
// Thread-only; ein direkter Aufruf aus dem Worker würde undefined.
//
// drain_scheduled-Pattern verhindert Wakeup-Storm: nur der erste Producer
// setzt g_idle_add an. Drainer leert komplette Queue pro Call.

// ── Forward-Declared GTK-Bindings (Host-seitig erbracht von gtk_window.zig) ──

extern "glib-2.0" fn g_idle_add(
    func: *const fn (?*anyopaque) callconv(.c) c_int,
    data: ?*anyopaque,
) c_uint;

extern "webkit2gtk-4.1" fn webkit_web_view_evaluate_javascript(
    v: *anyopaque,
    script: [*]const u8,
    length: isize,
    world_name: ?[*:0]const u8,
    source_uri: ?[*:0]const u8,
    cancellable: ?*anyopaque,
    callback: ?*anyopaque,
    user_data: ?*anyopaque,
) void;

const G_SOURCE_REMOVE: c_int = 0;
const G_SOURCE_CONTINUE: c_int = 1;

// ── JsEvent: by-value Payload für Queue ───────────────────────────────

pub const JsEvent = union(enum) {
    scene_state: struct {
        /// Whose scenes (WP-499: each layer has its own).
        layer: u8 = 0,
        saved: [4]bool,
        dominant: u2,
        all_saved: bool,
    },
    param_values: struct {
        count: u8,
        ids: [scenes_mod.PUSH_COUNT]u16,
        values: [scenes_mod.PUSH_COUNT]f64,
    },
};

// ── Queue for the GTK thread ──────────────────────────────────────────
// Five threads push (four scene workers, the GTK thread): it was a ring for
// one writer (#537).

const JS_QUEUE_CAPACITY: u32 = 64;

pub const JsEventQueue = queue_mod.BoundedQueue(JsEvent, JS_QUEUE_CAPACITY);

// ── WebkitBridge: Queue + Scheduling-State ────────────────────────────

pub const WebkitBridge = struct {
    view: *anyopaque, // *GtkWidget (WebKitWebView)
    queue: JsEventQueue = .{},
    drain_scheduled: std.atomic.Value(bool) align(64) = std.atomic.Value(bool).init(false),
    // WP-193 Finding-3 (Task 19): Notifier liest typed state direkt aus
    // scene_manager (analog zu ws_server), statt Worker-JSON zu parsen.
    scene_manager: ?*scenes_mod.SceneManager = null,

    /// Wird vom Scene-Worker-Thread aufgerufen. Pusht Event + ruft
    /// g_idle_add nur wenn noch kein Drain ansteht (cmpxchg false→true).
    /// Kein Wakeup-Storm bei burst-Events.
    pub fn push(self: *WebkitBridge, ev: JsEvent) void {
        if (!self.queue.push(ev)) return; // drop-on-full
        // Nur der erste Producer (false→true) scheduled den Drainer.
        const prev = self.drain_scheduled.cmpxchgStrong(false, true, .seq_cst, .seq_cst);
        if (prev == null) {
            _ = g_idle_add(&drain_callback, self);
        }
    }
};

// ── Drain-Callback (läuft auf GTK-Main-Thread) ────────────────────────

fn drain_callback(data: ?*anyopaque) callconv(.c) c_int {
    const self: *WebkitBridge = @ptrCast(@alignCast(data orelse return G_SOURCE_REMOVE));
    // Komplette Queue pro Call drainen.
    while (self.queue.pop()) |ev| {
        var buf: [8192]u8 = undefined;
        const js = build_js(&buf, ev) catch continue;
        webkit_web_view_evaluate_javascript(
            self.view,
            js.ptr,
            @intCast(js.len),
            null,
            null,
            null,
            null,
            null,
        );
    }
    return if (run_again(self)) G_SOURCE_CONTINUE else G_SOURCE_REMOVE;
}

/// After the queue was found empty: whether the drain runs once more.
fn run_again(self: *WebkitBridge) bool {
    // The flag goes back only after the queue is empty. A push between the
    // last pop and this store found the flag still set and scheduled no
    // drain: its event waited for the next push (#537). Look once more; if
    // something came, run again unless another push scheduled a drain.
    self.drain_scheduled.store(false, .seq_cst);
    if (!self.queue.ready()) return false;
    return self.drain_scheduled.cmpxchgStrong(false, true, .seq_cst, .seq_cst) == null;
}

// ── JS-Payload-Builder ────────────────────────────────────────────────
// Baut JS-Invocation-Strings fuer die globalen Bridge-Hooks.
// Schema identisch mit WebSocket-Handlern in bridge.ts:
//   window.__bridge._receiveSceneState({saved:[...], dominant, all_saved})
//   window.__bridge._receiveParamValues({ids:[...], values:[...]})

fn build_js(buf: []u8, ev: JsEvent) ![]const u8 {
    switch (ev) {
        .scene_state => |s| {
            return try std.fmt.bufPrint(
                buf,
                "window.__bridge && window.__bridge._receiveSceneState && window.__bridge._receiveSceneState({{\"layer\":{d},\"saved\":[{s},{s},{s},{s}],\"dominant\":{d},\"all_saved\":{s}}})",
                .{
                    s.layer,
                    if (s.saved[0]) "true" else "false",
                    if (s.saved[1]) "true" else "false",
                    if (s.saved[2]) "true" else "false",
                    if (s.saved[3]) "true" else "false",
                    s.dominant,
                    if (s.all_saved) "true" else "false",
                },
            );
        },
        .param_values => |pv| {
            var fbs = std.io.fixedBufferStream(buf);
            const w = fbs.writer();
            try w.writeAll("window.__bridge && window.__bridge._receiveParamValues && window.__bridge._receiveParamValues({\"ids\":[");
            var i: usize = 0;
            while (i < pv.count) : (i += 1) {
                if (i > 0) try w.writeByte(',');
                try std.fmt.format(w, "{d}", .{pv.ids[i]});
            }
            try w.writeAll("],\"values\":[");
            i = 0;
            while (i < pv.count) : (i += 1) {
                if (i > 0) try w.writeByte(',');
                try std.fmt.format(w, "{d:.6}", .{pv.values[i]});
            }
            try w.writeAll("]})");
            return fbs.getWritten();
        },
    }
}

// ── SceneStateNotifier-Factory ────────────────────────────────────────
// Worker-Callbacks pushen in die Bridge-Queue, der GTK-Drainer sendet.

fn notifier_on_state(ctx: ?*anyopaque, sm: *const scenes_mod.SceneManager, event_json: []const u8) void {
    _ = event_json; // Worker gibt JSON; wir lesen typed state direkt aus sm.
    const bridge = opaque_to_bridge(ctx) orelse return;
    bridge.push(JsEvent{ .scene_state = .{
        .layer = sm.layer,
        .saved = sm.saved,
        .dominant = sm.visual_dominant_current,
        .all_saved = sm.all_saved(),
    } });
}

fn notifier_on_values(ctx: ?*anyopaque, ids: []const u16, values: []const f64) void {
    const bridge = opaque_to_bridge(ctx) orelse return;
    std.debug.assert(ids.len == values.len);
    std.debug.assert(ids.len <= scenes_mod.PUSH_COUNT);
    var ev = JsEvent{ .param_values = .{
        .count = @intCast(ids.len),
        .ids = undefined,
        .values = undefined,
    } };
    for (ids, 0..) |id, i| ev.param_values.ids[i] = id;
    for (values, 0..) |v, i| ev.param_values.values[i] = v;
    bridge.push(ev);
}

fn opaque_to_bridge(ptr: ?*anyopaque) ?*WebkitBridge {
    const p = ptr orelse return null;
    return @ptrCast(@alignCast(p));
}

/// Baut einen SceneStateNotifier, dessen Callbacks in die WebkitBridge-Queue
/// schreiben. Der GTK-Main-Thread drained via g_idle_add und ruft
/// evaluate_javascript auf die globalen Hooks in window.__bridge.
pub fn make_webkit_notifier(bridge: *WebkitBridge) scenes_mod.SceneStateNotifier {
    return .{
        .ctx = bridge,
        .on_state = notifier_on_state,
        .on_values = notifier_on_values,
    };
}

// ── Explicit scene_state push (for command handlers in user_message.zig /
//    ws_server command dispatchers, falls später geteilt) ──────────────

pub fn push_scene_state(
    bridge: *WebkitBridge,
    saved: [4]bool,
    dominant: u2,
    all_saved: bool,
) void {
    bridge.push(JsEvent{ .scene_state = .{
        .saved = saved,
        .dominant = dominant,
        .all_saved = all_saved,
    } });
}

// ── Tests ─────────────────────────────────────────────────────────────

test "JsEventQueue: push + pop FIFO" {
    var q: JsEventQueue = .{};
    const ev1 = JsEvent{ .scene_state = .{
        .saved = .{ true, false, false, false },
        .dominant = 0,
        .all_saved = false,
    } };
    const ev2 = JsEvent{ .scene_state = .{
        .saved = .{ true, true, false, false },
        .dominant = 1,
        .all_saved = false,
    } };
    try std.testing.expect(q.push(ev1));
    try std.testing.expect(q.push(ev2));

    const out1 = q.pop() orelse return error.ExpectedEvent;
    try std.testing.expectEqual(@as(u2, 0), out1.scene_state.dominant);
    const out2 = q.pop() orelse return error.ExpectedEvent;
    try std.testing.expectEqual(@as(u2, 1), out2.scene_state.dominant);
    try std.testing.expect(q.pop() == null);
}

test "JsEventQueue: drop-on-full" {
    var q: JsEventQueue = .{};
    const ev = JsEvent{ .scene_state = .{
        .saved = .{ false, false, false, false },
        .dominant = 0,
        .all_saved = false,
    } };
    var ok_count: u32 = 0;
    for (0..JS_QUEUE_CAPACITY) |_| {
        if (q.push(ev)) ok_count += 1;
    }
    // Every slot holds an event (the ring for one writer kept one free).
    try std.testing.expectEqual(JS_QUEUE_CAPACITY, ok_count);
    try std.testing.expect(!q.push(ev));
}

test "JsEventQueue: five threads push at once, nothing is torn or lost (#537)" {
    const q = try std.testing.allocator.create(JsEventQueue);
    defer std.testing.allocator.destroy(q);
    q.* = .{};
    const per_writer: u8 = 200;
    var threads: [5]std.Thread = undefined;
    for (&threads, 0..) |*t, w| {
        t.* = try std.Thread.spawn(.{}, struct {
            fn run(queue: *JsEventQueue, writer: u8) void {
                var n: u8 = 0;
                while (n < per_writer) {
                    // An event whose fields say who wrote it and which it is.
                    const ev = JsEvent{ .scene_state = .{ .layer = writer, .saved = .{ true, writer % 2 == 0, false, true }, .dominant = 0, .all_saved = n % 2 == 0 } };
                    if (queue.push(ev)) n += 1 else std.atomic.spinLoopHint();
                }
            }
        }.run, .{ q, @as(u8, @intCast(w)) });
    }
    var seen = [_]u32{0} ** 5;
    var total: u32 = 0;
    while (total < 5 * @as(u32, per_writer)) {
        const ev = q.pop() orelse {
            std.atomic.spinLoopHint();
            continue;
        };
        const st = ev.scene_state;
        try std.testing.expect(st.layer < 5);
        try std.testing.expectEqual(st.layer % 2 == 0, st.saved[1]);
        try std.testing.expectEqual(seen[st.layer] % 2 == 0, st.all_saved);
        seen[st.layer] += 1;
        total += 1;
    }
    for (&threads) |*t| t.join();
    for (seen) |count| try std.testing.expectEqual(@as(u32, per_writer), count);
    try std.testing.expect(!q.ready());
}

test "the drain runs again for an event pushed after its last look at the queue, and not without one" {
    const bridge = try std.testing.allocator.create(WebkitBridge);
    defer std.testing.allocator.destroy(bridge);
    bridge.* = .{ .view = undefined };
    const ev = JsEvent{ .scene_state = .{ .layer = 1, .saved = .{ true, true, false, true }, .dominant = 0, .all_saved = false } };
    // A drain runs and has found the queue empty. A push now finds the flag
    // set and schedules nothing: the event is the running drain's to take.
    bridge.drain_scheduled.store(true, .seq_cst);
    bridge.push(ev);
    try std.testing.expect(run_again(bridge));
    try std.testing.expect(bridge.drain_scheduled.load(.seq_cst));
    try std.testing.expect(bridge.queue.pop() != null);
    // Nothing more came: it ends, and the next push schedules anew.
    try std.testing.expect(!run_again(bridge));
    try std.testing.expect(!bridge.drain_scheduled.load(.seq_cst));
}

test "build_js: scene_state JSON format" {
    var buf: [512]u8 = undefined;
    const ev = JsEvent{ .scene_state = .{
        .saved = .{ true, false, true, false },
        .dominant = 2,
        .all_saved = false,
    } };
    const js = try build_js(&buf, ev);
    try std.testing.expect(std.mem.indexOf(u8, js, "\"saved\":[true,false,true,false]") != null);
    try std.testing.expect(std.mem.indexOf(u8, js, "\"dominant\":2") != null);
    try std.testing.expect(std.mem.indexOf(u8, js, "\"all_saved\":false") != null);
    try std.testing.expect(std.mem.indexOf(u8, js, "_receiveSceneState") != null);
}

test "build_js: param_values JSON format" {
    var buf: [8192]u8 = undefined;
    var ev = JsEvent{ .param_values = .{ .count = 3, .ids = undefined, .values = undefined } };
    ev.param_values.ids[0] = 10;
    ev.param_values.ids[1] = 210;
    ev.param_values.ids[2] = 212;
    ev.param_values.values[0] = 1.5;
    ev.param_values.values[1] = 0.5;
    ev.param_values.values[2] = 1.0;

    const js = try build_js(&buf, ev);
    try std.testing.expect(std.mem.indexOf(u8, js, "\"ids\":[10,210,212]") != null);
    try std.testing.expect(std.mem.indexOf(u8, js, "_receiveParamValues") != null);
    try std.testing.expect(std.mem.indexOf(u8, js, "1.500000") != null);
}

test "WebkitBridge.push: drain_scheduled prevents wakeup storm" {
    var bridge = WebkitBridge{ .view = @ptrFromInt(0xdeadbeef) };

    // Vorbedingung: drain_scheduled ist false
    try std.testing.expect(!bridge.drain_scheduled.load(.monotonic));

    // Erste push: setzt drain_scheduled auf true (würde g_idle_add scheduulen,
    // aber der Dummy-view-Pointer macht den echten Callback undefined —
    // deshalb testen wir NUR dass drain_scheduled korrekt gesetzt wird).
    // Wir können den realen push nicht aufrufen ohne GTK, aber wir können die
    // Queue-Logik + Atomic-Transition getrennt prüfen:
    //
    // Simulate push-ohne-g_idle_add: direkte Atomic-Operation nachstellen.
    const ev = JsEvent{ .scene_state = .{
        .saved = .{ false, false, false, false },
        .dominant = 0,
        .all_saved = false,
    } };
    _ = bridge.queue.push(ev);
    const first = bridge.drain_scheduled.cmpxchgStrong(false, true, .acq_rel, .acquire);
    try std.testing.expect(first == null); // erfolgreicher Transition false→true

    // Zweite "push": cmpxchg muss fehlschlagen (already scheduled)
    _ = bridge.queue.push(ev);
    const second = bridge.drain_scheduled.cmpxchgStrong(false, true, .acq_rel, .acquire);
    try std.testing.expect(second != null); // Bereits true, keine Transition

    // Simulierter Drain-Ende: drain_scheduled = false
    bridge.drain_scheduled.store(false, .release);

    // Neuer push schedult wieder
    _ = bridge.queue.push(ev);
    const third = bridge.drain_scheduled.cmpxchgStrong(false, true, .acq_rel, .acquire);
    try std.testing.expect(third == null);
}
