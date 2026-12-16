const std = @import("std");
const rt = @import("../io/rt.zig");
const builtin = @import("builtin");
const param = @import("param.zig");

// ── WP-193: 4-Corner Morph Scenes ─────────────────────────────────────
// 4 Scene-Slots A/B/C/D speichern OSC-Whitelist-Snapshots (56 Params).
// Scene-Worker-Thread liest morph_x/y via read_snapshot (lock-free) und
// schreibt bilinear interpolierte Continuous-Werte + Hysterese-basierte
// Discrete-Werte via set_param_batch (1 Mutex, 1 Snapshot-Swap pro Tick).
// Audio-Thread unberührt — liest nur den aktuellen ParamSnapshot.

// ── Whitelist: Nur OSC-Parameter werden in Scenes gespeichert ─────────
// Explizit ausgeschlossen: Filter/Env/FX/Macros/Arp/Master/Live-Source,
// ModMatrix (≥220), LFO-Step (≥300), Draw (≥400), Morph-Controls selbst.

pub const CONTINUOUS_IDS = [_]param.ParamID{
    .osc1_detune,       .osc2_detune,       .osc3_detune,
    .osc1_level,        .osc2_level,        .osc3_level,
    .osc1_pan,          .osc2_pan,          .osc3_pan,
    .osc2_xmod_amount,  .osc3_xmod_amount,  .osc1_warp1_amount,
    .osc2_warp1_amount, .osc3_warp1_amount, .osc1_warp2_amount,
    .osc2_warp2_amount, .osc3_warp2_amount, .osc1_uni_detune,
    .osc2_uni_detune,   .osc3_uni_detune,   .osc1_uni_spread,
    .osc2_uni_spread,   .osc3_uni_spread,   .osc1_uni_phase,
    .osc2_uni_phase,    .osc3_uni_phase,    .osc1_uni_blend,
    .osc2_uni_blend,    .osc3_uni_blend,
};

pub const DISCRETE_IDS = [_]param.ParamID{
    .osc1_engine,     .osc2_engine,     .osc3_engine,
    .osc1_phase_mode, .osc2_phase_mode, .osc3_phase_mode,
    .osc1_octave,     .osc2_octave,     .osc3_octave,
    .osc2_sync,       .osc3_sync,       .osc2_ring,
    .osc3_ring,       .osc2_xmod_mode,  .osc3_xmod_mode,
    .osc1_uni_count,  .osc2_uni_count,  .osc3_uni_count,
    .osc1_uni_curve,  .osc2_uni_curve,  .osc3_uni_curve,
    .osc1_warp1_mode, .osc2_warp1_mode, .osc3_warp1_mode,
    .osc1_warp2_mode, .osc2_warp2_mode, .osc3_warp2_mode,
};

pub const CONTINUOUS_COUNT: usize = CONTINUOUS_IDS.len; // 29
pub const DISCRETE_COUNT: usize = DISCRETE_IDS.len; // 27
pub const BATCH_COUNT: usize = CONTINUOUS_COUNT + DISCRETE_COUNT; // 56

// Morph-Control-IDs werden NICHT ge-morpht, aber im param_values-Push
// an die UI mitgeliefert, damit Cursor/Enable bei Engine-Side-Effects
// (CLAP-Host-Automation, scene_recall) syncen.
pub const MORPH_CONTROL_IDS = [_]param.ParamID{
    .scene_morph_x, .scene_morph_y, .scene_morph_enable,
};
pub const PUSH_COUNT: usize = BATCH_COUNT + MORPH_CONTROL_IDS.len; // 59

// Corner-Koordinaten pro Scene-Index.
pub const CORNERS: [4][2]f32 = .{
    .{ 0.0, 0.0 }, // A
    .{ 1.0, 0.0 }, // B
    .{ 0.0, 1.0 }, // C
    .{ 1.0, 1.0 }, // D
};

// ── Helpers ───────────────────────────────────────────────────────────

/// Bilineare Ecken-Gewichte. Summe = 1.0. A=(0,0), B=(1,0), C=(0,1), D=(1,1).
pub fn bilinear_weights(x: f32, y: f32) [4]f64 {
    const fx: f64 = @floatCast(std.math.clamp(x, 0.0, 1.0));
    const fy: f64 = @floatCast(std.math.clamp(y, 0.0, 1.0));
    return .{
        (1.0 - fx) * (1.0 - fy),
        fx * (1.0 - fy),
        (1.0 - fx) * fy,
        fx * fy,
    };
}

/// Ecke mit maximalem Gewicht (argmax). Bei Gleichstand gewinnt der
/// kleinste Index — deterministisch reproduzierbar.
pub fn argmax4(w: [4]f64) u2 {
    var best: u2 = 0;
    inline for (1..4) |i| {
        if (w[i] > w[best]) best = @intCast(i);
    }
    return best;
}

// ── Scene ─────────────────────────────────────────────────────────────
// Speichert nur Whitelist-Werte. Index entspricht Position im
// BATCH-Layout: [0..CONTINUOUS_COUNT) = CONTINUOUS_IDS,
// [CONTINUOUS_COUNT..BATCH_COUNT) = DISCRETE_IDS.
// Memory pro SceneManager: 4 × 56 × 8 = 1.75 KB.

pub const Scene = struct {
    values: [BATCH_COUNT]f64 = .{0.0} ** BATCH_COUNT,
    active: bool = false,
};

// ── Notifier (optional) ───────────────────────────────────────────────
// Standalone füllt Callbacks via ws_server.make_notifier. CLAP-Plugin
// kann .{} lassen — Worker läuft dann ohne UI-Push-Events.
// Receiver MUSS Slice-Daten synchron kopieren (Producer überschreibt
// seine lokalen Arrays im nächsten Tick).

pub const SceneStateNotifier = struct {
    ctx: ?*anyopaque = null,
    /// `sm`: the manager whose state it is (one for each layer, WP-499).
    on_state: ?*const fn (ctx: ?*anyopaque, sm: *const SceneManager, event_json: []const u8) void = null,
    on_values: ?*const fn (ctx: ?*anyopaque, ids: []const u16, values: []const f64) void = null,
};

/// The morph of a layer as a step of the history keeps it (engine/undo.zig).
pub const Kept = struct {
    scenes: [4]Scene = .{Scene{}} ** 4,
    saved: [4]bool = .{false} ** 4,
    left: [BATCH_COUNT]f64 = .{0.0} ** BATCH_COUNT,
    theirs: [BATCH_COUNT]bool = .{false} ** BATCH_COUNT,
    have_written: bool = false,
    take_all: bool = false,
    x: f32 = 0.0,
    y: f32 = 0.0,
    discrete: [DISCRETE_COUNT]u2 = .{0} ** DISCRETE_COUNT,

    /// No need to keep the one for the other: the same scenes, and the morph
    /// off in both or at the same.
    pub fn same(a: *const Kept, b: *const Kept) bool {
        if (!std.meta.eql(a.scenes, b.scenes) or !std.meta.eql(a.saved, b.saved)) return false;
        return (!a.have_written and !b.have_written) or std.meta.eql(a.*, b.*);
    }
};

// ── SceneManager ──────────────────────────────────────────────────────

pub const SceneManager = struct {
    const Self = @This();

    scenes: [4]Scene = .{Scene{}} ** 4,
    saved: [4]bool = .{false} ** 4,
    /// The layer these are the scenes of (WP-499): its parameters, and the
    /// numbers its values are pushed to the UI with (layer * 1000 + id).
    layer: u8 = 0,

    // Morph-Position (User-Soll via ParamState → target; Worker-intern → current).
    morph_x_target: f32 = 0.0,
    morph_y_target: f32 = 0.0,
    morph_x_current: f32 = 0.0,
    morph_y_current: f32 = 0.0,

    // Pro-Param-Hysterese (27 Discrete-Params).
    discrete_current: [DISCRETE_COUNT]u2 = .{0} ** DISCRETE_COUNT,
    discrete_dwell_ms: [DISCRETE_COUNT]u32 = .{0} ** DISCRETE_COUNT,

    // Visual-Dominant-Hysterese (eine Ecke für UI-LED, entkoppelt von pro-Param).
    visual_dominant_current: u2 = 0,
    visual_dominant_dwell_ms: u32 = 0,

    // Push-Event Dedupe.
    last_sent_saved: [4]bool = .{false} ** 4,
    last_sent_dominant: u2 = 0,
    values_push_counter: u32 = 0,
    /// What the morph left in each parameter (#537), and which of them were
    /// set by the host, a controller or the user since. It keeps its hands
    /// off those until it takes all of them again: switched on, a scene
    /// saved or recalled, a preset, a state or INIT loaded. Undo gives back
    /// the one it puts back (`put_back`).
    left: [BATCH_COUNT]f64 = [_]f64{0.0} ** BATCH_COUNT,
    theirs: [BATCH_COUNT]bool = [_]bool{false} ** BATCH_COUNT,
    have_written: bool = false,
    /// Take all of them at the next tick. With `mutex` held, or while the
    /// worker stands still: what loads a preset or a state writes it and the
    /// scenes without the lock and stops the workers first
    /// (Engine.pause_scene_workers).
    take_all: bool = false,
    /// Held for a tick, and by every other thread that changes the scenes or
    /// what the morph holds while the worker runs.
    mutex: std.Thread.Mutex = .{},
    /// Written since the UI was last told.
    values_dirty: bool = false,
    /// The morph is on and every scene saved: the worker looks every 2 ms,
    /// otherwise every 20 (it woke every 2 ms for nothing, four workers to
    /// an engine).
    busy: bool = false,

    notifier: SceneStateNotifier = .{},

    worker_thread: ?std.Thread = null,
    /// Set: the worker ends, out of its sleep too.
    worker_stop: std.Thread.ResetEvent = .{},

    /// Speichert die aktuellen Whitelist-Werte aus state in scenes[idx].
    /// Lock-free via read_snapshot. Setzt saved[idx]=true, scenes[idx].active=true.
    pub fn save_scene(self: *Self, idx: u2, state: *param.ParamState) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        // Not the audio thread: a copy under the lock (#533).
        var copy: param.ParamSnapshot = undefined;
        state.copy_latest(&copy);
        const snap = &copy;
        const scene = &self.scenes[idx];
        inline for (CONTINUOUS_IDS, 0..) |id, i| {
            scene.values[i] = snap.values[@intFromEnum(id)];
        }
        inline for (DISCRETE_IDS, 0..) |id, i| {
            scene.values[CONTINUOUS_COUNT + i] = snap.values[@intFromEnum(id)];
        }
        scene.active = true;
        self.saved[idx] = true;
        self.take_all = true;
    }

    /// Schreibt Scene-Werte + Corner-morph_x/y atomar via set_param_batch.
    /// Funktioniert unabhängig von Enable-State. Inactive Slot → no-op.
    pub fn recall_scene(self: *Self, idx: u2, state: *param.ParamState) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (!self.saved[idx]) return;
        const scene = &self.scenes[idx];

        var ids: [BATCH_COUNT + 2]param.ParamID = undefined;
        var vals: [BATCH_COUNT + 2]f64 = undefined;
        inline for (CONTINUOUS_IDS, 0..) |id, i| {
            ids[i] = id;
            vals[i] = scene.values[i];
        }
        inline for (DISCRETE_IDS, 0..) |id, i| {
            ids[CONTINUOUS_COUNT + i] = id;
            vals[CONTINUOUS_COUNT + i] = scene.values[CONTINUOUS_COUNT + i];
        }
        // Corner-Position atomar mit-schreiben: sonst überholt der Worker
        // die Recall-Werte beim nächsten Tick wenn Enable=ON.
        ids[BATCH_COUNT] = .scene_morph_x;
        vals[BATCH_COUNT] = @floatCast(CORNERS[idx][0]);
        ids[BATCH_COUNT + 1] = .scene_morph_y;
        vals[BATCH_COUNT + 1] = @floatCast(CORNERS[idx][1]);

        state.set_param_batch(&ids, &vals);

        // Worker-intern auf die Corner-Position setzen, damit kein Ramp
        // von der vorigen Position stattfindet (direkter Sprung gewollt).
        self.morph_x_target = CORNERS[idx][0];
        self.morph_y_target = CORNERS[idx][1];
        self.morph_x_current = CORNERS[idx][0];
        self.morph_y_current = CORNERS[idx][1];
        self.visual_dominant_current = idx;
        self.visual_dominant_dwell_ms = 0;
        self.take_all = true;
    }

    /// What a step of the history keeps of the morph, so that undo brings
    /// back a sound with its scenes and what the morph moved in it. Call
    /// this and the three below with `mutex` held.
    pub fn kept(self: *const Self) Kept {
        return .{
            .scenes = self.scenes,
            .saved = self.saved,
            .left = self.left,
            .theirs = self.theirs,
            .have_written = self.have_written,
            .take_all = self.take_all,
            .x = self.morph_x_current,
            .y = self.morph_y_current,
            .discrete = self.discrete_current,
        };
    }

    /// The parameters of the morph go to where it had them: it may have moved
    /// on in some that the step itself does not name.
    pub fn keep(self: *Self, k: *const Kept, state: *param.ParamState) void {
        self.scenes = k.scenes;
        self.saved = k.saved;
        self.left = k.left;
        self.theirs = k.theirs;
        self.have_written = k.have_written;
        self.take_all = k.take_all;
        self.morph_x_current = k.x;
        self.morph_y_current = k.y;
        self.discrete_current = k.discrete;
        self.discrete_dwell_ms = .{0} ** DISCRETE_COUNT;
        if (!k.have_written or k.take_all) return;
        var ids: [BATCH_COUNT]param.ParamID = undefined;
        var vals: [BATCH_COUNT]f64 = undefined;
        var n: usize = 0;
        for (CONTINUOUS_IDS ++ DISCRETE_IDS, k.left, k.theirs) |id, left, theirs| {
            if (theirs) continue;
            ids[n] = id;
            vals[n] = left;
            n += 1;
        }
        state.set_param_batch(ids[0..n], vals[0..n]);
    }

    /// Whether the morph moves a parameter that holds `held`; null where the
    /// morph is off or has nothing to do with it.
    pub fn moves(self: *const Self, id: param.ParamID, held: f64) ?bool {
        if (!self.have_written) return null;
        for (CONTINUOUS_IDS ++ DISCRETE_IDS, self.left, self.theirs) |own, left, theirs| {
            if (own == id) return self.take_all or (!theirs and left == held);
        }
        return null;
    }

    /// Undo or redo set a parameter to `value`, and it is the morph's again
    /// (`its`) or no longer. By the value alone it could not be told: undone
    /// after it was done again, the morph stood elsewhere by then.
    pub fn put_back(self: *Self, id: param.ParamID, value: f64, its: bool) void {
        for (CONTINUOUS_IDS ++ DISCRETE_IDS, &self.left, &self.theirs) |own, *left, *theirs| {
            if (own != id) continue;
            theirs.* = !its;
            if (its) left.* = value;
        }
    }

    /// True wenn alle 4 Slots belegt sind.
    pub fn all_saved(self: *const Self) bool {
        return self.saved[0] and self.saved[1] and self.saved[2] and self.saved[3];
    }

    // ── Worker-Thread ─────────────────────────────────────────────────

    /// Startet den Scene-Worker-Thread. notifier kann .{} sein (CLAP).
    /// Return-Error wenn bereits laufend oder Thread-spawn fehlschlägt.
    pub fn start_worker(
        self: *Self,
        state: *param.ParamState,
        notifier: SceneStateNotifier,
    ) !void {
        if (self.worker_thread != null) return error.WorkerAlreadyRunning;
        self.notifier = notifier;
        self.worker_stop.reset();
        const ctx = WorkerCtx{ .sm = self, .state = state };
        self.worker_thread = try std.Thread.spawn(.{ .stack_size = rt.WORKER_STACK_SIZE }, worker_entry, .{ctx});
    }

    /// Ends the worker and joins it. It wakes for this at once: sleeping its
    /// tick out, up to 20 ms for each of four layers one after the other, it
    /// held the host in deactivate.
    pub fn stop_worker(self: *Self) void {
        if (self.worker_thread) |t| {
            self.worker_stop.set();
            t.join();
            self.worker_thread = null;
        }
    }

    /// Deterministisch testbarer Einzel-Tick. `dt_ms` ist die gemessene
    /// Zeit seit dem letzten Tick (Worker misst via nanoTimestamp).
    /// Gibt zurück, ob `visual_dominant_current` sich geändert hat
    /// (Trigger für scene_state-Push-Event).
    pub fn tick_once(self: *Self, state: *param.ParamState, dt_ms: f64) bool {
        self.mutex.lock();
        defer self.mutex.unlock();
        // Vorab-Checks: Enable + all_saved. The worker's own copy: with a
        // second announced reader the audio thread's slot could be written
        // under it (#533).
        // Three values, not a copy of all of them under the lock (#537).
        var read: [3]f64 = undefined;
        state.latest_values(&.{ .scene_morph_enable, .scene_morph_x, .scene_morph_y }, &read);
        const enable = read[0] >= 0.5;
        if (!enable or !self.all_saved()) {
            // Switched on again later, the morph writes its values anew.
            self.have_written = false;
            self.busy = false;
            return false;
        }
        self.busy = true;

        // morph_x/y-Target aus User-Soll lesen
        self.morph_x_target = @floatCast(read[1]);
        self.morph_y_target = @floatCast(read[2]);

        // 5 ms Linear-Ramp mit dynamischem dt — robust gegen Scheduler-Jitter.
        // At the target it stops there: an approach that never arrives
        // wrote 56 values every 2 ms for ever (#537).
        const alpha: f32 = @floatCast(@min(1.0, dt_ms / 5.0));
        self.morph_x_current += alpha * (self.morph_x_target - self.morph_x_current);
        self.morph_y_current += alpha * (self.morph_y_target - self.morph_y_current);
        if (@abs(self.morph_x_target - self.morph_x_current) < 1e-6) self.morph_x_current = self.morph_x_target;
        if (@abs(self.morph_y_target - self.morph_y_current) < 1e-6) self.morph_y_current = self.morph_y_target;

        const weights = bilinear_weights(self.morph_x_current, self.morph_y_current);
        const cand: u2 = argmax4(weights);
        const maxw = weights[cand];
        const dt_u32: u32 = @intFromFloat(@min(1000.0, dt_ms));

        // Batch-Array aufbauen
        var batch_ids: [BATCH_COUNT]param.ParamID = undefined;
        var batch_vals: [BATCH_COUNT]f64 = undefined;

        // Continuous: bilinear (Whitelist-Position 0..CONTINUOUS_COUNT)
        inline for (CONTINUOUS_IDS, 0..) |id, i| {
            batch_ids[i] = id;
            batch_vals[i] =
                weights[0] * self.scenes[0].values[i] +
                weights[1] * self.scenes[1].values[i] +
                weights[2] * self.scenes[2].values[i] +
                weights[3] * self.scenes[3].values[i];
        }

        // Discrete: Pro-Param-Hysterese mit 0.55/0.45-Deadband + 50 ms Dwell
        inline for (DISCRETE_IDS, 0..) |id, i| {
            const slot = CONTINUOUS_COUNT + i;
            batch_ids[slot] = id;
            if (cand == self.discrete_current[i] or maxw < 0.55) {
                self.discrete_dwell_ms[i] = 0;
            } else {
                self.discrete_dwell_ms[i] += dt_u32;
                if (self.discrete_dwell_ms[i] >= 50) {
                    self.discrete_current[i] = cand;
                    self.discrete_dwell_ms[i] = 0;
                }
            }
            batch_vals[slot] = self.scenes[self.discrete_current[i]].values[slot];
        }

        // Visual-Dominant-Hysterese (eine Ecke global für UI-LED)
        var visual_changed = false;
        if (cand == self.visual_dominant_current or maxw < 0.55) {
            self.visual_dominant_dwell_ms = 0;
        } else {
            self.visual_dominant_dwell_ms += dt_u32;
            if (self.visual_dominant_dwell_ms >= 50) {
                self.visual_dominant_current = cand;
                self.visual_dominant_dwell_ms = 0;
                visual_changed = true;
            }
        }

        // One version for all that changes, and none at rest (#537): written
        // every 2 ms, the parameters counted as changed on the audio thread
        // and the engine never came to rest.
        const all = self.take_all or !self.have_written;
        self.take_all = false;
        self.have_written = true;
        if (state.set_where_left(&batch_ids, &batch_vals, &self.left, &self.theirs, all) or all) self.values_dirty = true;
        var pending = self.morph_x_current != self.morph_x_target or self.morph_y_current != self.morph_y_target or
            self.visual_dominant_dwell_ms != 0;
        for (self.discrete_dwell_ms) |dwell| pending = pending or dwell != 0;

        // param_values-Push throttled auf 50 Hz (jeder 10. Tick), and once
        // when the morph has come to rest, with the values it rests at.
        self.values_push_counter +%= 1;
        if (self.notifier.on_values) |cb| {
            if (self.values_dirty and (self.values_push_counter % 10 == 0 or !pending)) {
                self.values_dirty = false;
                var push_ids: [PUSH_COUNT]u16 = undefined;
                var push_vals: [PUSH_COUNT]f64 = undefined;
                const offset: u16 = @intCast(@as(u32, self.layer) * param.LAYER_STRIDE);
                inline for (CONTINUOUS_IDS, 0..) |id, i| push_ids[i] = offset + @intFromEnum(id);
                inline for (DISCRETE_IDS, 0..) |id, i| push_ids[CONTINUOUS_COUNT + i] = offset + @intFromEnum(id);
                inline for (MORPH_CONTROL_IDS, 0..) |id, i| push_ids[BATCH_COUNT + i] = offset + @intFromEnum(id);
                // What they hold, which is not the morph's where somebody else set it.
                state.latest_values(&batch_ids, push_vals[0..BATCH_COUNT]);
                push_vals[BATCH_COUNT] = @floatCast(self.morph_x_target);
                push_vals[BATCH_COUNT + 1] = @floatCast(self.morph_y_target);
                push_vals[BATCH_COUNT + 2] = read[0];
                cb(self.notifier.ctx, &push_ids, &push_vals);
            }
        }

        return visual_changed;
    }

    /// Scene-State-Event bauen und via notifier pushen.
    /// Public: wird auch von gtk_window/ws_server nach save_scene/recall_scene
    /// explizit aufgerufen, weil der Worker-Tick nur bei Dominanz-Wechsel emittiert.
    pub fn emit_state_event(self: *Self) void {
        const cb = self.notifier.on_state orelse return;
        var buf: [256]u8 = undefined;
        const all = self.all_saved();
        const s = std.fmt.bufPrint(
            &buf,
            "{{\"type\":\"scene_state\",\"layer\":{d},\"saved\":[{s},{s},{s},{s}],\"dominant\":{d},\"all_saved\":{s}}}",
            .{
                self.layer,
                if (self.saved[0]) "true" else "false",
                if (self.saved[1]) "true" else "false",
                if (self.saved[2]) "true" else "false",
                if (self.saved[3]) "true" else "false",
                self.visual_dominant_current,
                if (all) "true" else "false",
            },
        ) catch return;
        cb(self.notifier.ctx, self, s);
        self.last_sent_saved = self.saved;
        self.last_sent_dominant = self.visual_dominant_current;
    }
};

// ── Worker-Thread-Entry + Loop ─────────────────────────────────────────

const WorkerCtx = struct {
    sm: *SceneManager,
    state: *param.ParamState,
};

fn worker_entry(ctx: WorkerCtx) void {
    worker_loop(ctx.sm, ctx.state);
}

fn worker_loop(sm: *SceneManager, state: *param.ParamState) void {
    var last_ns: i128 = std.time.nanoTimestamp();
    while (true) {
        const tick: u64 = if (sm.busy) 2 else 20;
        if (sm.worker_stop.timedWait(tick * std.time.ns_per_ms)) return else |_| {}

        const now_ns = std.time.nanoTimestamp();
        const dt_ms: f64 = @as(f64, @floatFromInt(now_ns - last_ns)) / 1_000_000.0;
        last_ns = now_ns;

        const visual_changed = sm.tick_once(state, dt_ms);
        if (visual_changed) sm.emit_state_event();
    }
}

// ── Tests ─────────────────────────────────────────────────────────────

test "bilinear_weights: corners sum to 1.0" {
    inline for (CORNERS, 0..) |c, i| {
        const w = bilinear_weights(c[0], c[1]);
        var sum: f64 = 0;
        for (w) |x| sum += x;
        try std.testing.expectApproxEqAbs(@as(f64, 1.0), sum, 1e-9);
        // Ecke i hat Gewicht 1, andere 0
        for (w, 0..) |x, j| {
            const expected: f64 = if (j == i) 1.0 else 0.0;
            try std.testing.expectApproxEqAbs(expected, x, 1e-9);
        }
    }
}

test "bilinear_weights: center is 0.25 each" {
    const w = bilinear_weights(0.5, 0.5);
    for (w) |x| try std.testing.expectApproxEqAbs(@as(f64, 0.25), x, 1e-9);
}

test "bilinear_weights: edges are 0.5/0.5 pair" {
    // (0.5, 0) → (A+B)/2
    var w = bilinear_weights(0.5, 0.0);
    try std.testing.expectApproxEqAbs(@as(f64, 0.5), w[0], 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 0.5), w[1], 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 0.0), w[2], 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 0.0), w[3], 1e-9);

    // (0, 0.5) → (A+C)/2
    w = bilinear_weights(0.0, 0.5);
    try std.testing.expectApproxEqAbs(@as(f64, 0.5), w[0], 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 0.0), w[1], 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 0.5), w[2], 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 0.0), w[3], 1e-9);

    // (1, 0.5) → (B+D)/2
    w = bilinear_weights(1.0, 0.5);
    try std.testing.expectApproxEqAbs(@as(f64, 0.0), w[0], 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 0.5), w[1], 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 0.0), w[2], 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 0.5), w[3], 1e-9);

    // (0.5, 1) → (C+D)/2
    w = bilinear_weights(0.5, 1.0);
    try std.testing.expectApproxEqAbs(@as(f64, 0.0), w[0], 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 0.0), w[1], 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 0.5), w[2], 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 0.5), w[3], 1e-9);
}

test "bilinear_weights: clamps x/y to [0, 1]" {
    const w1 = bilinear_weights(-0.5, 0.5);
    const w_ref_left = bilinear_weights(0.0, 0.5);
    for (w1, w_ref_left) |a, b| try std.testing.expectApproxEqAbs(b, a, 1e-9);

    const w2 = bilinear_weights(1.5, 0.5);
    const w_ref_right = bilinear_weights(1.0, 0.5);
    for (w2, w_ref_right) |a, b| try std.testing.expectApproxEqAbs(b, a, 1e-9);
}

test "argmax4: deterministic on ties, returns corner of max" {
    // Eindeutiger Gewinner
    try std.testing.expectEqual(@as(u2, 2), argmax4(.{ 0.1, 0.2, 0.5, 0.2 }));
    // Gleichstand: kleinster Index gewinnt
    try std.testing.expectEqual(@as(u2, 0), argmax4(.{ 0.25, 0.25, 0.25, 0.25 }));
    // Ecke D
    try std.testing.expectEqual(@as(u2, 3), argmax4(.{ 0.0, 0.0, 0.0, 1.0 }));
}

test "WP-193 whitelist: 29 continuous + 27 discrete = 56 batch" {
    try std.testing.expectEqual(@as(usize, 29), CONTINUOUS_COUNT);
    try std.testing.expectEqual(@as(usize, 27), DISCRETE_COUNT);
    try std.testing.expectEqual(@as(usize, 56), BATCH_COUNT);
    try std.testing.expectEqual(@as(usize, 59), PUSH_COUNT);
}

test "WP-193 whitelist: no duplicate ParamIDs across lists" {
    var seen = [_]bool{false} ** param.PARAM_COUNT;
    inline for (CONTINUOUS_IDS) |id| {
        const idx = @intFromEnum(id);
        try std.testing.expect(!seen[idx]);
        seen[idx] = true;
    }
    inline for (DISCRETE_IDS) |id| {
        const idx = @intFromEnum(id);
        try std.testing.expect(!seen[idx]);
        seen[idx] = true;
    }
    // Auch keine Überlappung mit Morph-Controls
    inline for (MORPH_CONTROL_IDS) |id| {
        const idx = @intFromEnum(id);
        try std.testing.expect(!seen[idx]);
        seen[idx] = true;
    }
}

test "SceneManager init: all slots empty, not saved, all_saved=false" {
    const sm: SceneManager = .{};
    for (sm.saved) |s| try std.testing.expect(!s);
    for (sm.scenes) |sc| try std.testing.expect(!sc.active);
    try std.testing.expect(!sm.all_saved());
}

test "save_scene: copies snapshot into scene slot, sets saved+active" {
    var state: param.ParamState = undefined;
    state.init();
    state.set_param(.osc1_detune, 0.123);
    state.set_param(.osc2_level, 0.789);
    state.set_param(.osc1_engine, 3.0);

    var sm: SceneManager = .{};
    sm.save_scene(1, &state);

    try std.testing.expect(sm.saved[1]);
    try std.testing.expect(sm.scenes[1].active);
    // osc1_detune ist erster CONTINUOUS-Eintrag → Position 0
    try std.testing.expectEqual(@as(f64, 0.123), sm.scenes[1].values[0]);
    // osc2_level ist an Position 4 (osc1/2/3_detune=0-2, osc1/2/3_level=3-5)
    // → osc2_level=Position 4
    try std.testing.expectEqual(@as(f64, 0.789), sm.scenes[1].values[4]);
    // osc1_engine ist erster DISCRETE-Eintrag → Position CONTINUOUS_COUNT (29)
    try std.testing.expectEqual(@as(f64, 3.0), sm.scenes[1].values[CONTINUOUS_COUNT]);

    // Andere Slots bleiben leer
    try std.testing.expect(!sm.saved[0]);
    try std.testing.expect(!sm.saved[2]);
    try std.testing.expect(!sm.saved[3]);
}

test "all_saved: requires all 4 slots" {
    var sm: SceneManager = .{};
    try std.testing.expect(!sm.all_saved());
    sm.saved[0] = true;
    try std.testing.expect(!sm.all_saved());
    sm.saved[1] = true;
    sm.saved[2] = true;
    try std.testing.expect(!sm.all_saved());
    sm.saved[3] = true;
    try std.testing.expect(sm.all_saved());
}

test "recall_scene: inactive slot is no-op" {
    var state: param.ParamState = undefined;
    state.init();
    const before = state.read_snapshot().version;

    var sm: SceneManager = .{};
    sm.recall_scene(2, &state); // slot 2 nicht gespeichert
    try std.testing.expectEqual(before, state.read_snapshot().version);
}

test "recall_scene: writes scene values + corner position atomic" {
    var state: param.ParamState = undefined;
    state.init();

    var sm: SceneManager = .{};
    // Scene D (idx=3) mit unterschiedlichen Werten befüllen
    sm.scenes[3].values[0] = 0.42; // osc1_detune
    sm.scenes[3].values[CONTINUOUS_COUNT] = 5.0; // osc1_engine (discrete)
    sm.saved[3] = true;
    sm.scenes[3].active = true;

    const before_version = state.read_snapshot().version;
    sm.recall_scene(3, &state);
    const after = state.read_snapshot();

    // Atomicity: genau ein version-bump für 58 writes (56 + 2 Corner-Params)
    try std.testing.expectEqual(before_version + 1, after.version);
    try std.testing.expectEqual(@as(f64, 0.42), after.values[@intFromEnum(param.ParamID.osc1_detune)]);
    try std.testing.expectEqual(@as(f64, 5.0), after.values[@intFromEnum(param.ParamID.osc1_engine)]);
    // Corner D = (1, 1)
    try std.testing.expectEqual(@as(f64, 1.0), after.values[@intFromEnum(param.ParamID.scene_morph_x)]);
    try std.testing.expectEqual(@as(f64, 1.0), after.values[@intFromEnum(param.ParamID.scene_morph_y)]);

    // SceneManager-interne morph-Position auf Corner D
    try std.testing.expectEqual(@as(f32, 1.0), sm.morph_x_current);
    try std.testing.expectEqual(@as(f32, 1.0), sm.morph_y_current);
    try std.testing.expectEqual(@as(u2, 3), sm.visual_dominant_current);
}

test "save + recall roundtrip: values restored bit-identical" {
    var state: param.ParamState = undefined;
    state.init();
    state.set_param(.osc1_detune, 0.333);
    state.set_param(.osc3_pan, -0.5);
    state.set_param(.osc2_engine, 7.0);
    state.set_param(.osc3_warp2_mode, 2.0);

    var sm: SceneManager = .{};
    sm.save_scene(0, &state);

    // Ändere ParamState anderswohin
    state.set_param(.osc1_detune, 0.999);
    state.set_param(.osc2_engine, 0.0);

    // Recall stellt Scene A wieder her
    sm.recall_scene(0, &state);
    const snap = state.read_snapshot();

    try std.testing.expectEqual(@as(f64, 0.333), snap.values[@intFromEnum(param.ParamID.osc1_detune)]);
    try std.testing.expectEqual(@as(f64, -0.5), snap.values[@intFromEnum(param.ParamID.osc3_pan)]);
    try std.testing.expectEqual(@as(f64, 7.0), snap.values[@intFromEnum(param.ParamID.osc2_engine)]);
    try std.testing.expectEqual(@as(f64, 2.0), snap.values[@intFromEnum(param.ParamID.osc3_warp2_mode)]);
    // Corner A = (0, 0)
    try std.testing.expectEqual(@as(f64, 0.0), snap.values[@intFromEnum(param.ParamID.scene_morph_x)]);
    try std.testing.expectEqual(@as(f64, 0.0), snap.values[@intFromEnum(param.ParamID.scene_morph_y)]);
}

// ── Worker / tick_once Tests (WP-193, AC-SCN-3) ───────────────────────

/// Test-Helper: baut State mit 4 gespeicherten Scenes, Enable=ON.
/// Scene values: scenes[i].values[k] = 0.1 * (i+1) + 0.001 * k, its own for
/// each slot and place, and within the range of every parameter.
fn setup_4_scenes(state: *param.ParamState, sm: *SceneManager) void {
    for (0..4) |i| {
        for (0..BATCH_COUNT) |k| {
            sm.scenes[i].values[k] = 0.1 * @as(f64, @floatFromInt(i + 1)) +
                0.001 * @as(f64, @floatFromInt(k));
        }
        sm.scenes[i].active = true;
        sm.saved[i] = true;
    }
    state.set_param(.scene_morph_enable, 1.0);
}

test "a morph at rest writes nothing: the engine may rest, and automation of its parameters stays (#537)" {
    var state: param.ParamState = undefined;
    state.init();
    var sm: SceneManager = .{};
    setup_4_scenes(&state, &sm);
    state.set_param(.scene_morph_x, 0.3);
    state.set_param(.scene_morph_y, 0.7);
    // The ramp arrives and stays there.
    for (0..100) |_| _ = sm.tick_once(&state, 2.0);
    try std.testing.expectEqual(sm.morph_x_target, sm.morph_x_current);
    const at_rest = state.read_snapshot().version;
    for (0..50) |_| _ = sm.tick_once(&state, 2.0);
    try std.testing.expectEqual(at_rest, state.read_snapshot().version);
    // A value set from elsewhere (the host's automation) stays.
    state.set_param(.osc1_detune, 3.25);
    for (0..50) |_| _ = sm.tick_once(&state, 2.0);
    try std.testing.expectEqual(@as(f64, 3.25), state.read_snapshot().values[@intFromEnum(param.ParamID.osc1_detune)]);
    // The morph moved: it writes the others.
    const level = state.latest_value(@intFromEnum(param.ParamID.osc1_level));
    state.set_param(.scene_morph_x, 0.0);
    for (0..100) |_| _ = sm.tick_once(&state, 2.0);
    try std.testing.expectEqual(@as(f64, 3.25), state.latest_value(@intFromEnum(param.ParamID.osc1_detune)));
    try std.testing.expect(state.latest_value(@intFromEnum(param.ParamID.osc1_level)) != level);
    // Switched off and on again, it writes its values anew.
    state.set_param(.scene_morph_enable, 0.0);
    _ = sm.tick_once(&state, 2.0);
    try std.testing.expect(!sm.busy);
    state.set_param(.osc1_detune, 3.25);
    state.set_param(.scene_morph_enable, 1.0);
    _ = sm.tick_once(&state, 2.0);
    try std.testing.expect(state.read_snapshot().values[@intFromEnum(param.ParamID.osc1_detune)] != 3.25);
}

/// What the parameters of the batch hold, in its order.
fn held_by(state: *param.ParamState) [BATCH_COUNT]f64 {
    var out: [BATCH_COUNT]f64 = undefined;
    state.latest_values(&(CONTINUOUS_IDS ++ DISCRETE_IDS), &out);
    return out;
}

/// What the morph stands at for value `k`, a continuous one.
fn blend_of(sm: *const SceneManager, k: usize) f64 {
    var sum: f64 = 0.0;
    for (bilinear_weights(sm.morph_x_current, sm.morph_y_current), sm.scenes) |w, scene| sum += w * scene.values[k];
    return sum;
}

test "a riding morph leaves what somebody else sets, and moves the rest (#537)" {
    var state: param.ParamState = undefined;
    state.init();
    var plain: param.ParamState = undefined;
    plain.init();
    var sm: SceneManager = .{};
    var other: SceneManager = .{};
    const level = 3; // osc1_level, up to 1
    setup_4_scenes(&state, &sm);
    setup_4_scenes(&plain, &other);
    // The host draws a curve for one parameter, a knob is turned once, a
    // third goes past the end of its range with the morph.
    for ([_]*SceneManager{ &sm, &other }) |m| for (0..4) |k| {
        m.scenes[k].values[level] = ([_]f64{ 0.4, 0.5, 1.6, 0.7 })[k];
    };
    var past_the_end = false;
    for (0..200) |n| {
        const x = @as(f64, @floatFromInt(n)) / 200.0;
        for ([_]*param.ParamState{ &state, &plain }) |s| {
            s.set_param(.scene_morph_x, x);
            s.set_param(.scene_morph_y, 1.0 - x);
        }
        if (n >= 20) state.set_param(.osc1_detune, 40.0 * x);
        if (n == 50) state.set_param(.osc2_pan, -0.75);
        _ = sm.tick_once(&state, 2.0);
        _ = other.tick_once(&plain, 2.0);
        if (blend_of(&sm, level) > 1.001) {
            past_the_end = true;
            try std.testing.expectEqual(@as(f64, 1.0), state.latest_value(@intFromEnum(param.ParamID.osc1_level)));
        }
        const got = held_by(&state);
        for (got, held_by(&plain), CONTINUOUS_IDS ++ DISCRETE_IDS) |a, b, id| {
            const want = switch (id) {
                .osc1_detune => if (n >= 20) 40.0 * x else b,
                .osc2_pan => if (n >= 50) -0.75 else b,
                else => b,
            };
            try std.testing.expectEqual(want, a);
        }
    }
    // The one held at the end of its range was not taken for somebody else's.
    try std.testing.expect(past_the_end and blend_of(&sm, level) < 0.999);
    try std.testing.expectEqual(plain.latest_value(@intFromEnum(param.ParamID.osc1_level)), state.latest_value(@intFromEnum(param.ParamID.osc1_level)));

    // Each of these gives them all back to the morph.
    const Back = enum { saved, recalled, on };
    for ([_]Back{ .saved, .recalled, .on }) |back| {
        state.set_param(.osc1_detune, 77.0);
        state.set_param(.scene_morph_x, 0.5);
        for (0..50) |_| _ = sm.tick_once(&state, 2.0);
        try std.testing.expectEqual(@as(f64, 77.0), state.latest_value(@intFromEnum(param.ParamID.osc1_detune)));
        switch (back) {
            .saved => sm.save_scene(2, &state),
            .recalled => sm.recall_scene(1, &state),
            .on => for ([_]f64{ 0.0, 1.0 }) |on| {
                state.set_param(.scene_morph_enable, on);
                _ = sm.tick_once(&state, 2.0);
            },
        }
        for (0..50) |_| _ = sm.tick_once(&state, 2.0);
        try std.testing.expectApproxEqAbs(blend_of(&sm, 0), state.latest_value(@intFromEnum(param.ParamID.osc1_detune)), 1e-9);
    }

    // A curve that comes past the value the morph left is the host's all the same.
    const left = state.latest_value(@intFromEnum(param.ParamID.osc1_detune));
    for ([_]f64{ 60.0, left }) |v| {
        state.set_param(.osc1_detune, v);
        _ = sm.tick_once(&state, 2.0);
    }
    state.set_param(.scene_morph_x, 0.9);
    for (0..50) |_| _ = sm.tick_once(&state, 2.0);
    try std.testing.expectEqual(left, state.latest_value(@intFromEnum(param.ParamID.osc1_detune)));
}

test "the window is told what a parameter holds, not what the morph would have it (#537)" {
    const Told = struct {
        var detune: f64 = 0.0;
        var level: f64 = 0.0;
        fn values(_: ?*anyopaque, ids: []const u16, vals: []const f64) void {
            for (ids, vals) |id, v| {
                if (id == @intFromEnum(param.ParamID.osc1_detune)) detune = v;
                if (id == @intFromEnum(param.ParamID.osc1_level)) level = v;
            }
        }
    };
    var state: param.ParamState = undefined;
    state.init();
    var sm: SceneManager = .{ .notifier = .{ .on_values = Told.values } };
    setup_4_scenes(&state, &sm);
    for (0..50) |_| _ = sm.tick_once(&state, 2.0);
    state.set_param(.osc1_detune, 33.0);
    state.set_param(.scene_morph_x, 1.0);
    for (0..50) |_| _ = sm.tick_once(&state, 2.0);
    try std.testing.expectEqual(@as(f64, 33.0), Told.detune);
    try std.testing.expectApproxEqAbs(blend_of(&sm, 3), Told.level, 1e-9);
}

test "AC-SCN-3g: tick_once idle when enable=0" {
    var state: param.ParamState = undefined;
    state.init();

    var sm: SceneManager = .{};
    setup_4_scenes(&state, &sm);
    state.set_param(.scene_morph_enable, 0.0); // disable
    state.set_param(.scene_morph_x, 0.5);
    state.set_param(.scene_morph_y, 0.5);

    const before = state.read_snapshot().version;
    _ = sm.tick_once(&state, 2.0);
    // Enable=OFF → kein set_param_batch → kein version-bump
    try std.testing.expectEqual(before, state.read_snapshot().version);
}

test "AC-SCN-3h: tick_once idle when all_saved=false" {
    var state: param.ParamState = undefined;
    state.init();

    var sm: SceneManager = .{};
    sm.saved[0] = true;
    sm.saved[1] = true;
    // slot 2+3 nicht gespeichert
    state.set_param(.scene_morph_enable, 1.0);

    const before = state.read_snapshot().version;
    _ = sm.tick_once(&state, 2.0);
    try std.testing.expectEqual(before, state.read_snapshot().version);
}

test "AC-SCN-3a: tick_once at corner (0,0) yields scene A continuous values" {
    var state: param.ParamState = undefined;
    state.init();

    var sm: SceneManager = .{};
    setup_4_scenes(&state, &sm);
    state.set_param(.scene_morph_x, 0.0);
    state.set_param(.scene_morph_y, 0.0);

    // Worker-intern sofort auf Corner damit Ramp nicht interferiert
    sm.morph_x_current = 0.0;
    sm.morph_y_current = 0.0;

    _ = sm.tick_once(&state, 2.0);
    const snap = state.read_snapshot();

    // Scene A (idx=0) values: 0.1 + 0.001*k
    // osc1_detune ist Whitelist-Pos 0 → erwarteter Wert 0.1
    try std.testing.expectApproxEqAbs(
        @as(f64, 0.1),
        snap.values[@intFromEnum(param.ParamID.osc1_detune)],
        1e-9,
    );
}

test "AC-SCN-3b: tick_once at center (0.5, 0.5) is arithmetic mean of continuous" {
    var state: param.ParamState = undefined;
    state.init();

    var sm: SceneManager = .{};
    setup_4_scenes(&state, &sm);
    state.set_param(.scene_morph_x, 0.5);
    state.set_param(.scene_morph_y, 0.5);
    sm.morph_x_current = 0.5;
    sm.morph_y_current = 0.5;

    _ = sm.tick_once(&state, 2.0);
    const snap = state.read_snapshot();

    // osc1_detune: values[0] bei A=0.1, B=0.2, C=0.3, D=0.4 → Mean=0.25
    try std.testing.expectApproxEqAbs(
        @as(f64, 0.25),
        snap.values[@intFromEnum(param.ParamID.osc1_detune)],
        1e-9,
    );
    // osc3_pan ist Whitelist-Pos 8 → A=0.108, B=0.208, C=0.308, D=0.408 → Mean=0.258
    try std.testing.expectApproxEqAbs(
        @as(f64, 0.258),
        snap.values[@intFromEnum(param.ParamID.osc3_pan)],
        1e-9,
    );
}

test "AC-SCN-3c: tick_once at edge (0.5, 0) is (A+B)/2 for continuous" {
    var state: param.ParamState = undefined;
    state.init();

    var sm: SceneManager = .{};
    setup_4_scenes(&state, &sm);
    state.set_param(.scene_morph_x, 0.5);
    state.set_param(.scene_morph_y, 0.0);
    sm.morph_x_current = 0.5;
    sm.morph_y_current = 0.0;

    _ = sm.tick_once(&state, 2.0);
    const snap = state.read_snapshot();

    // osc1_detune: (A+B)/2 = (0.1 + 0.2)/2 = 0.15
    try std.testing.expectApproxEqAbs(
        @as(f64, 0.15),
        snap.values[@intFromEnum(param.ParamID.osc1_detune)],
        1e-9,
    );
}

test "AC-SCN-3d: hysterese — discrete switches after 50ms dwell at corner" {
    var state: param.ParamState = undefined;
    state.init();

    var sm: SceneManager = .{};
    setup_4_scenes(&state, &sm);
    // Scene D (idx=3) hat osc1_engine (Discrete-Pos 0, = BATCH CONTINUOUS_COUNT)
    // = 0.4 + 0.029 = 0.429. Scene A = 0.129.
    sm.discrete_current[0] = 0; // Start bei A

    state.set_param(.scene_morph_x, 1.0);
    state.set_param(.scene_morph_y, 1.0);
    sm.morph_x_current = 1.0;
    sm.morph_y_current = 1.0;

    // Einzelner 2-ms-Tick: dwell=2ms, noch kein Wechsel
    _ = sm.tick_once(&state, 2.0);
    try std.testing.expectEqual(@as(u2, 0), sm.discrete_current[0]);

    // Kumulativ 50ms: Wechsel tritt ein
    for (0..24) |_| _ = sm.tick_once(&state, 2.0); // +48ms → 50ms total
    try std.testing.expectEqual(@as(u2, 3), sm.discrete_current[0]);

    // osc1_engine liegt jetzt im Snapshot bei Scene-D-Wert
    // setup formula: 0.1*(i+1) + 0.001*k, für Scene D (i=3), Pos CONTINUOUS_COUNT (k=29) = 0.429
    const snap = state.read_snapshot();
    try std.testing.expectApproxEqAbs(
        @as(f64, 0.429),
        snap.values[@intFromEnum(param.ParamID.osc1_engine)],
        1e-9,
    );
}

test "AC-SCN-3e: deadband — oscillation near (0.5,0.5) causes NO discrete switch" {
    var state: param.ParamState = undefined;
    state.init();

    var sm: SceneManager = .{};
    setup_4_scenes(&state, &sm);
    state.set_param(.scene_morph_enable, 1.0);

    // Oszilliere in ±0.02 um Mitte für 500 ms (250 Ticks à 2 ms)
    // maxw bleibt unter 0.55 → dwell_ms wird jedes Mal auf 0 resetted
    for (0..250) |i| {
        const phase: f32 = @floatFromInt(i);
        const x: f32 = 0.5 + 0.02 * std.math.sin(phase * 0.1);
        const y: f32 = 0.5 + 0.02 * std.math.cos(phase * 0.1);
        sm.morph_x_current = x;
        sm.morph_y_current = y;
        state.set_param(.scene_morph_x, x);
        state.set_param(.scene_morph_y, y);
        _ = sm.tick_once(&state, 2.0);
    }

    // Kein Pro-Param-Discrete-Switch
    for (sm.discrete_current) |dc| try std.testing.expectEqual(@as(u2, 0), dc);
    // Kein Visual-Dominant-Switch
    try std.testing.expectEqual(@as(u2, 0), sm.visual_dominant_current);
}

test "AC-SCN-3f: visual_dominant switches after 50ms dwell at corner" {
    var state: param.ParamState = undefined;
    state.init();

    var sm: SceneManager = .{};
    setup_4_scenes(&state, &sm);

    // Zu Corner B (1,0) springen
    state.set_param(.scene_morph_x, 1.0);
    state.set_param(.scene_morph_y, 0.0);
    sm.morph_x_current = 1.0;
    sm.morph_y_current = 0.0;

    // 25 Ticks à 2 ms = 50 ms → Wechsel
    var changed = false;
    for (0..25) |_| {
        if (sm.tick_once(&state, 2.0)) changed = true;
    }
    try std.testing.expect(changed);
    try std.testing.expectEqual(@as(u2, 1), sm.visual_dominant_current); // B
}

test "scenes: the morph follows the cursor over 5 ms, from where it stood (#538, B12)" {
    // Every tick test set morph_x/y_current to the target first: without
    // the ramp they all passed.
    var state: param.ParamState = undefined;
    state.init();
    var sm: SceneManager = .{};
    setup_4_scenes(&state, &sm);
    state.set_param(.scene_morph_x, 1.0);
    state.set_param(.scene_morph_y, 1.0);
    sm.morph_x_current = 0.0;
    sm.morph_y_current = 0.0;
    // One tick of 1 ms goes a fifth of the way: (0.2, 0.2).
    _ = sm.tick_once(&state, 1.0);
    try std.testing.expectApproxEqAbs(@as(f32, 0.2), sm.morph_x_current, 1e-6);
    const w = bilinear_weights(0.2, 0.2);
    const expected = w[0] * 0.1 + w[1] * 0.2 + w[2] * 0.3 + w[3] * 0.4;
    try std.testing.expectApproxEqAbs(expected, state.read_snapshot().values[@intFromEnum(param.ParamID.osc1_detune)], 1e-6);
    // It gets there and stops there.
    var ticks: usize = 1;
    while (sm.morph_x_current != 1.0 and ticks < 200) : (ticks += 1) _ = sm.tick_once(&state, 1.0);
    try std.testing.expect(ticks > 20 and ticks < 200);
    try std.testing.expectApproxEqAbs(@as(f64, 0.4), state.read_snapshot().values[@intFromEnum(param.ParamID.osc1_detune)], 1e-9);
}

test "scenes: a discrete value holds for 48 ms and changes at 50 (#538, B12)" {
    // 3d checked 2 ms and 50 ms: a dwell of 4 ms passed as well.
    var state: param.ParamState = undefined;
    state.init();
    var sm: SceneManager = .{};
    setup_4_scenes(&state, &sm);
    sm.discrete_current[0] = 0;
    state.set_param(.scene_morph_x, 1.0);
    state.set_param(.scene_morph_y, 1.0);
    sm.morph_x_current = 1.0;
    sm.morph_y_current = 1.0;
    for (0..24) |_| _ = sm.tick_once(&state, 2.0); // 48 ms
    try std.testing.expectEqual(@as(u2, 0), sm.discrete_current[0]);
    _ = sm.tick_once(&state, 2.0); // 50 ms
    try std.testing.expectEqual(@as(u2, 3), sm.discrete_current[0]);
}

test "scenes: between the corners the values are bilinear, also off the symmetric points (#538, B12)" {
    // At 0, 0.5 and 1 a bilinear morph cannot be told from other curves.
    var state: param.ParamState = undefined;
    state.init();
    var sm: SceneManager = .{};
    setup_4_scenes(&state, &sm);
    state.set_param(.scene_morph_x, 0.25);
    state.set_param(.scene_morph_y, 0.75);
    sm.morph_x_current = 0.25;
    sm.morph_y_current = 0.75;
    _ = sm.tick_once(&state, 2.0);
    // A 0.1, B 0.2, C 0.3, D 0.4, weighted (0.75 * 0.25), (0.25 * 0.25), (0.75 * 0.75), (0.25 * 0.75).
    try std.testing.expectApproxEqAbs(@as(f64, 0.275), state.read_snapshot().values[@intFromEnum(param.ParamID.osc1_detune)], 1e-9);
}

test "the scenes of a layer push its values under its numbers and say whose state it is (WP-499)" {
    var state: param.ParamState = undefined;
    state.init_of(2);
    var sm: SceneManager = .{ .layer = 2 };
    setup_4_scenes(&state, &sm);
    const Seen = struct {
        var ids: [PUSH_COUNT]u16 = undefined;
        var count: usize = 0;
        var layer: u8 = 99;
        var json_has_layer = false;
        fn values(_: ?*anyopaque, got: []const u16, _: []const f64) void {
            @memcpy(ids[0..got.len], got);
            count = got.len;
        }
        fn on_state(_: ?*anyopaque, manager: *const SceneManager, json: []const u8) void {
            layer = manager.layer;
            json_has_layer = std.mem.indexOf(u8, json, "\"layer\":2") != null;
        }
    };
    sm.notifier = .{ .on_values = Seen.values, .on_state = Seen.on_state };
    // Ten ticks: the values are pushed every tenth.
    for (0..10) |_| _ = sm.tick_once(&state, 2.0);
    try std.testing.expectEqual(PUSH_COUNT, Seen.count);
    for (Seen.ids[0..Seen.count]) |number| {
        const named = param.numbered(number) orelse return error.TestUnexpectedResult;
        try std.testing.expectEqual(@as(usize, 2), named.layer);
    }
    sm.emit_state_event();
    try std.testing.expectEqual(@as(u8, 2), Seen.layer);
    try std.testing.expect(Seen.json_has_layer);
}

test "start_worker + stop_worker: lifecycle clean" {
    var state: param.ParamState = undefined;
    state.init();

    var sm: SceneManager = .{};
    try std.testing.expect(sm.worker_thread == null);

    try sm.start_worker(&state, .{});
    try std.testing.expect(sm.worker_thread != null);

    // Kurz laufen lassen
    std.Thread.sleep(10 * std.time.ns_per_ms);

    sm.stop_worker();
    try std.testing.expect(sm.worker_thread == null);
}

test "stop_worker: a worker ends out of its sleep, four of them one after the other in a fraction of a tick" {
    // At rest a worker sleeps 20 ms a tick. Told 5 ms into it, the first
    // alone took the 15 ms that were left. The quickest of five tries: a
    // loaded machine may wake a thread late, never early.
    var states: [4]param.ParamState = undefined;
    var managers: [4]SceneManager = undefined;
    var quickest: u64 = std.math.maxInt(u64);
    for (0..5) |_| {
        for (&states, &managers) |*state, *sm| {
            state.init();
            sm.* = .{};
            try sm.start_worker(state, .{});
        }
        std.Thread.sleep(5 * std.time.ns_per_ms);
        var timer = try std.time.Timer.start();
        for (&managers) |*sm| sm.stop_worker();
        quickest = @min(quickest, timer.read());
    }
    std.debug.print("[scenes] four sleeping workers ended in {d:.3} ms\n", .{@as(f64, @floatFromInt(quickest)) / 1e6});
    try std.testing.expect(quickest < 10 * std.time.ns_per_ms);
}

test "start_worker: double-start is error" {
    var state: param.ParamState = undefined;
    state.init();

    var sm: SceneManager = .{};
    try sm.start_worker(&state, .{});
    defer sm.stop_worker();

    const result = sm.start_worker(&state, .{});
    try std.testing.expectError(error.WorkerAlreadyRunning, result);
}

test "IG-10: scene_manager survives deactivate/activate copy-pattern" {
    var state1: param.ParamState = undefined;
    state1.init();

    // Engine 1: 2 Scenes speichern
    var engine1_sm: SceneManager = .{};
    state1.set_param(.osc1_detune, 0.42);
    engine1_sm.save_scene(0, &state1);
    state1.set_param(.osc1_detune, 0.99);
    engine1_sm.save_scene(1, &state1);
    try std.testing.expect(engine1_sm.saved[0]);
    try std.testing.expect(engine1_sm.saved[1]);
    try std.testing.expectEqual(@as(f64, 0.42), engine1_sm.scenes[0].values[0]);

    // plugin_deactivate: backup by-value, engine1 destroyed (simulated).
    const backup: SceneManager = engine1_sm;

    // plugin_activate: neuer Engine2, backup → new scene_manager.
    var engine2_sm: SceneManager = backup;

    // Alle Scene-Daten erhalten:
    try std.testing.expect(engine2_sm.saved[0]);
    try std.testing.expect(engine2_sm.saved[1]);
    try std.testing.expect(!engine2_sm.saved[2]);
    try std.testing.expect(!engine2_sm.saved[3]);
    try std.testing.expectEqual(@as(f64, 0.42), engine2_sm.scenes[0].values[0]);
    try std.testing.expectEqual(@as(f64, 0.99), engine2_sm.scenes[1].values[0]);

    // Engine 2 kann die Scenes weiter benutzen
    var state2: param.ParamState = undefined;
    state2.init();
    engine2_sm.recall_scene(0, &state2);
    const snap = state2.read_snapshot();
    try std.testing.expectEqual(@as(f64, 0.42), snap.values[@intFromEnum(param.ParamID.osc1_detune)]);
}

test "worker_benchmark: tick_once <10µs in ReleaseFast" {
    const strict = builtin.mode == .ReleaseFast or builtin.mode == .ReleaseSmall;
    const iters: usize = if (strict) 10_000 else 1_000;

    var state: param.ParamState = undefined;
    state.init();

    var sm: SceneManager = .{};
    setup_4_scenes(&state, &sm);
    state.set_param(.scene_morph_x, 0.5);
    state.set_param(.scene_morph_y, 0.5);

    var timer = try std.time.Timer.start();
    for (0..iters) |_| {
        _ = sm.tick_once(&state, 2.0);
    }
    const ns_per_tick = timer.read() / iters;
    const budget_ns: u64 = if (strict) 10_000 else 200_000; // 10µs strict / 200µs Debug
    const pass = ns_per_tick < budget_ns;

    std.debug.print("\n[WP-193] worker_benchmark: {}ns/tick (budget {}ns) {s}\n", .{
        ns_per_tick,
        budget_ns,
        if (pass) "PASS" else "<<< FAIL >>>",
    });

    if (strict) try std.testing.expect(pass);
}

test "scenes: every default of a SceneManager is zero bytes, a new engine writes only the layer (WP-090)" {
    const zeroed = try std.testing.allocator.create(SceneManager);
    defer std.testing.allocator.destroy(zeroed);
    @memset(std.mem.asBytes(zeroed), 0);
    try std.testing.expect(std.meta.eql(zeroed.*, SceneManager{}));
}
