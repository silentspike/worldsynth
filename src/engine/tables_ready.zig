//! The tables of a sound, ready before it is heard.
//!
//! The user's wavetable and the genome are built from the parameters beside
//! the audio thread (wavetable_builder.zig), 45 ms of work each. The audio
//! thread asks for them in its first block and reads the table that stands
//! until they are there. Played live that is a moment. A host that exports
//! runs faster than time: three seconds of sound were done in 50 ms, all of
//! them with the default genome, or with the factory's wavetable.
//!
//!   prepare  on the thread that loads (activate, a state, a preset): the
//!            tables are asked for there and waited for, before the first
//!            block that plays the sound
//!   hold     in the block, only while the host says it renders offline
//!            (clap.render): a table that changes on the way is waited for
//!
//! No wait is without an end. After it the sound goes on with the table it
//! has, and it is said: in the log, or to the queue of the audio thread.

const std = @import("std");
const builtin = @import("builtin");
const param = @import("param.zig");
const genome = @import("genome.zig");
const wavetable_builder = @import("wavetable_builder.zig");

/// A Debug build works a second and more on a table, on a machine that has
/// other work several: there the limits below are ten times as long.
const SLOWER: u64 = if (builtin.mode == .Debug) 10 else 1;
/// How long a load waits for its tables: eight of them side by side take
/// some 60 ms, a machine under load several times that.
pub const LOAD_LIMIT_NS: u64 = 3 * SLOWER * std.time.ns_per_s;
/// How long a block of an offline render waits for one, once: after that
/// no block waits any more until the host sets its mode anew.
pub const RENDER_LIMIT_NS: u64 = 5 * SLOWER * std.time.ns_per_s;
const LOOK_NS: u64 = std.time.ns_per_ms / 4;

/// Off the audio thread, on the one that loads, once the layers hold the new
/// values: every table they ask for, built and published. A table the audio
/// thread reads is not touched (UserWavetable.spare_is_free). False when one
/// was not there in time: it comes later, as without this. One load after
/// the other: the host's thread and the window's may both load.
pub fn prepare(eng: anytype) bool {
    eng.tables_loading.lock();
    defer eng.tables_loading.unlock();
    const Asked = struct { user: ?u32 = null, genome: ?u32 = null };
    var asked = [_]Asked{.{}} ** param.LAYER_COUNT;
    var snap: param.ParamSnapshot = undefined;
    for (&asked, 0..) |*a, layer| {
        eng.layer_state(layer).copy_latest(&snap);
        const part = eng.part_at(layer);
        if (wantsUser(&snap)) a.user = part.user_wavetable.prepare(&.{ .keys = .from(&snap) });
        const genes = genome.fromSnapshot(&snap);
        if (!std.meta.eql(genes, part.genome.default_genes)) a.genome = part.genome.wavetable.prepare(&.{ .genes = genes });
    }
    var timer = std.time.Timer.start() catch return false;
    for (&asked, 0..) |*a, layer| {
        const part = eng.part_at(layer);
        while ((a.user != null and !part.user_wavetable.prepared(a.user.?)) or
            (a.genome != null and !part.genome.wavetable.prepared(a.genome.?)))
        {
            if (timer.read() > LOAD_LIMIT_NS) {
                std.log.warn("the wavetable of layer {d} is not ready after {d} ms: the first notes play the one before", .{ layer, LOAD_LIMIT_NS / std.time.ns_per_ms });
                return false;
            }
            std.Thread.sleep(LOOK_NS);
        }
    }
    return true;
}

pub inline fn wantsUser(snap: *const param.ParamSnapshot) bool {
    return snap.values[@intFromEnum(param.ParamID.wt_table)] >= 0.5;
}

/// What the host said of its rendering (clap.render).
pub const Offline = struct {
    /// Set by the host's main thread, read by the audio thread.
    on: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    /// The audio thread: a table did not come, no block waits for one now.
    gave_up: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    /// For tests: another limit than RENDER_LIMIT_NS (null: that one; the
    /// engine lies on zeroed pages, where no default of a field holds).
    test_limit_ns: ?u64 = null,

    pub fn set(self: *Offline, on: bool) void {
        self.gave_up.store(false, .release);
        self.on.store(on, .release);
    }

    pub inline fn limit(self: *const Offline) u64 {
        return self.test_limit_ns orelse RENDER_LIMIT_NS;
    }

    pub inline fn waits(self: *const Offline) bool {
        return self.on.load(.acquire) and !self.gave_up.load(.monotonic);
    }
};

/// The block of an offline render, after it has asked: wait until the tables
/// of its parameters are there. Never called while the host plays live. False
/// when one did not come in `limit_ns`: the caller reports it, and the sound
/// goes on with the table it has.
pub fn hold(part: anytype, wants_user: bool, limit_ns: u64) bool {
    // A table is taken when no blend runs. The one the last blend came from
    // is read no more: the builder may write it.
    if (part.wt_swap < 1.0 and part.had_voice) return true;
    part.user_wavetable.reads(part.wt_engine, null);
    part.genome.wavetable.reads(part.genome.now, null);
    const user = &part.user_wavetable;
    var timer = std.time.Timer.start() catch return false;
    while ((wants_user and !user.answered()) or part.genome.waits()) {
        if (timer.read() > limit_ns) return false;
        std.Thread.sleep(LOOK_NS);
        user.keepAsking();
        if (part.genome.waits()) part.genome.wavetable.keepAsking();
    }
    return true;
}
