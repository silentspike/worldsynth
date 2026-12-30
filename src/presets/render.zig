//! A preset played without a sound card (#189): a fresh engine takes the
//! preset whole and plays a phrase fit for its category, block by block,
//! as fast as the machine runs. Each take starts from a new engine, so the
//! same preset and phrase give the same samples on every run (the check
//! and the comparison with a reference rely on it).
//!
//! The scenes morph as the standalone's workers would make them: once a
//! block, on this thread. Not for the audio thread: it allocates an engine.

const std = @import("std");
const builtin = @import("builtin");
const param = @import("../engine/param.zig");
const engine_zig = @import("../engine/engine.zig");
const state_tail = @import("../engine/state_tail.zig");
const format = @import("format.zig");
const character_mod = @import("character.zig");
const error_queue_mod = @import("../platform/error_queue.zig");
const taxonomy = @import("taxonomy.zig");

const Engine = engine_zig.Engine;
pub const BLOCK = engine_zig.BLOCK_SIZE;
pub const RATE: u32 = 44100;

pub const Phrase = enum {
    /// One note, C3.
    note,
    /// A held four-note chord, then its release.
    chord,
    /// Four notes from C2 down to G1, short and long.
    bass,
    /// A line from C4, notes joined.
    lead,
    /// Eight short notes up and down, a broken chord.
    arp,
    /// One key struck three times.
    hit,
    /// A chord held five seconds, four to ring out.
    long,
    /// One note C3 held 2.5 s: what the character of every preset is
    /// measured on, the same for every category so they compare.
    held,
    /// One note C3 held five seconds: the movement of pads, strings, ambient
    /// and texture, whose slow motion 2.5 s cut short. One note, not the
    /// chord of `long`: the partials of a tempered chord beat against each
    /// other, and a sound that stands still would measure as moving.
    sustain,
    /// C3 struck, let go, and struck again on the same engine: the ears
    /// suite `presets` (3-Again) judges the second note (from AGAIN_AT_S). An engine that plays
    /// only its first note after a reset is silent there; a fresh engine for
    /// each take never shows it.
    again,
    /// A full chord: eight notes from C3 to C5 at velocity 127, held 2.5 s.
    /// The loudest a player's two hands strike at once; the ears suite
    /// `presets` (4-FullChord) holds it below the true-peak bound.
    full,
    /// One key struck nine times, eight a second, and let go in between: a
    /// drum's roll. Where one voice plays it, each strike takes the place of
    /// the one before while that still sounds.
    roll,

    pub fn forCategory(category: []const u8) Phrase {
        const map = [_]struct { []const u8, Phrase }{
            .{ "bass", .bass }, .{ "lead", .lead },    .{ "brass", .lead },   .{ "vocal", .lead },
            .{ "pad", .long },  .{ "strings", .long }, .{ "texture", .long }, .{ "ambient", .long },
            .{ "fx", .long },   .{ "chord", .chord },  .{ "organ", .chord },  .{ "keys", .arp },
            .{ "pluck", .arp }, .{ "bell", .arp },     .{ "arp", .arp },      .{ "percussion", .hit },
        };
        for (map) |m| {
            if (std.mem.eql(u8, m[0], category)) return m[1];
        }
        return .note;
    }
};

pub const Note = struct { key: u7, on_s: f64, off_s: f64 };

pub const Score = struct {
    notes: []const Note,
    /// Seconds of the whole take: the notes and their ringing out.
    length_s: f64,
    /// The velocity of every note.
    velocity: u7 = VELOCITY,
    /// Through the output stage, as the standalone plays (Engine.process:
    /// the limiter with its 32-sample line, always), or the plugin's way
    /// (src/io/clap_process.zig: process_multi on the main bus), where the
    /// stage is the parameter output_stage, off by default: what a host plays by
    /// default.
    output_stage: bool = true,
    /// 0: a new engine, the same take every time. Another number: an engine
    /// that has played before, its oscillators standing anywhere (see
    /// playedBefore), another take for each number. An oscillator whose
    /// phase is random or free-running has a different peak at every
    /// strike; one take shows one of them.
    seed: u32 = 0,
    /// Semitones every key is moved by.
    shift: i8 = 0,
    /// Only with every sample file the preset names: without one, what is
    /// left is another sound (error.SampleMissing before a block is played).
    whole: bool = false,

    /// Moved so that its first note is `key`; an error when a note would leave the keyboard.
    pub fn from(self: Score, key: u7) error{OffTheKeyboard}!Score {
        var moved = self;
        const by = @as(i16, key) - self.notes[0].key;
        for (self.notes) |n| {
            if (n.key + by < 0 or n.key + by > 127) return error.OffTheKeyboard;
        }
        moved.shift = @intCast(by);
        return moved;
    }

    pub fn keyOf(self: Score, n: anytype) u8 {
        return @intCast(@as(i16, n.key) + self.shift);
    }

    /// When the last key is let go (s).
    pub fn lastOff(self: Score) f64 {
        var last: f64 = 0.0;
        for (self.notes) |n| last = @max(last, n.off_s);
        return last;
    }
};

pub fn scoreOf(phrase: Phrase) Score {
    return switch (phrase) {
        .note => .{ .notes = &.{.{ .key = 48, .on_s = 0.1, .off_s = 1.6 }}, .length_s = 3.5 },
        .chord => .{ .notes = &.{
            .{ .key = 48, .on_s = 0.1, .off_s = 2.6 }, .{ .key = 52, .on_s = 0.1, .off_s = 2.6 },
            .{ .key = 55, .on_s = 0.1, .off_s = 2.6 }, .{ .key = 59, .on_s = 0.1, .off_s = 2.6 },
        }, .length_s = 5.0 },
        .bass => .{ .notes = &.{
            .{ .key = 36, .on_s = 0.1, .off_s = 0.55 }, .{ .key = 36, .on_s = 0.6, .off_s = 0.85 },
            .{ .key = 43, .on_s = 0.9, .off_s = 1.35 }, .{ .key = 31, .on_s = 1.4, .off_s = 2.4 },
        }, .length_s = 4.0 },
        .lead => .{ .notes = &.{
            .{ .key = 60, .on_s = 0.1, .off_s = 0.62 }, .{ .key = 62, .on_s = 0.6, .off_s = 1.12 },
            .{ .key = 64, .on_s = 1.1, .off_s = 1.62 }, .{ .key = 67, .on_s = 1.6, .off_s = 2.6 },
        }, .length_s = 4.5 },
        .arp => .{ .notes = &.{
            .{ .key = 48, .on_s = 0.100, .off_s = 0.200 }, .{ .key = 52, .on_s = 0.225, .off_s = 0.325 },
            .{ .key = 55, .on_s = 0.350, .off_s = 0.450 }, .{ .key = 60, .on_s = 0.475, .off_s = 0.575 },
            .{ .key = 64, .on_s = 0.600, .off_s = 0.700 }, .{ .key = 67, .on_s = 0.725, .off_s = 0.825 },
            .{ .key = 72, .on_s = 0.850, .off_s = 0.950 }, .{ .key = 67, .on_s = 0.975, .off_s = 1.075 },
        }, .length_s = 3.5 },
        .hit => .{ .notes = &.{
            .{ .key = 48, .on_s = 0.1, .off_s = 0.2 }, .{ .key = 48, .on_s = 0.6, .off_s = 0.7 },
            .{ .key = 48, .on_s = 1.1, .off_s = 1.2 },
        }, .length_s = 2.5 },
        .held => .{ .notes = &.{.{ .key = 48, .on_s = 0.1, .off_s = 2.6 }}, .length_s = 4.0 },
        .sustain => .{ .notes = &.{.{ .key = 48, .on_s = 0.1, .off_s = 5.1 }}, .length_s = 6.5 },
        .again => .{ .notes = &.{
            .{ .key = 48, .on_s = 0.1, .off_s = 1.1 }, .{ .key = 48, .on_s = AGAIN_AT_S + 0.1, .off_s = AGAIN_AT_S + 1.1 },
        }, .length_s = AGAIN_AT_S + 2.5 },
        .full => .{ .notes = &.{
            .{ .key = 48, .on_s = 0.1, .off_s = 2.6 }, .{ .key = 52, .on_s = 0.1, .off_s = 2.6 },
            .{ .key = 55, .on_s = 0.1, .off_s = 2.6 }, .{ .key = 59, .on_s = 0.1, .off_s = 2.6 },
            .{ .key = 60, .on_s = 0.1, .off_s = 2.6 }, .{ .key = 64, .on_s = 0.1, .off_s = 2.6 },
            .{ .key = 67, .on_s = 0.1, .off_s = 2.6 }, .{ .key = 72, .on_s = 0.1, .off_s = 2.6 },
        }, .length_s = 5.0, .velocity = 127 },
        .roll => .{ .notes = &ROLL, .length_s = 3.0 },
        .long => .{ .notes = &.{
            .{ .key = 48, .on_s = 0.1, .off_s = 5.0 }, .{ .key = 55, .on_s = 0.1, .off_s = 5.0 },
            .{ .key = 60, .on_s = 0.1, .off_s = 5.0 }, .{ .key = 64, .on_s = 0.1, .off_s = 5.0 },
        }, .length_s = 9.0 },
    };
}

/// The strikes of `roll`.
const ROLL: [9]Note = strikes: {
    var notes: [9]Note = undefined;
    for (&notes, 0..) |*n, i| {
        const on = 0.1 + @as(f64, @floatFromInt(i)) / 8.0;
        n.* = .{ .key = 48, .on_s = on, .off_s = on + 0.06 };
    }
    break :strikes notes;
};

pub const VELOCITY: u7 = 100;

/// Where the second note of `again` begins, less 0.1 s: two seconds after
/// the first, so its release has rung out (the default 0.3 s, and more).
pub const AGAIN_AT_S: f64 = 3.0;

pub const Take = struct {
    left: []f32,
    right: []f32,
    rate: u32 = RATE,
    /// The frame the last note was let go at.
    release_frame: usize,
    /// Samples the engine found to be no number and set to zero.
    sanitized: u64 = 0,

    pub fn deinit(self: *Take, allocator: std.mem.Allocator) void {
        allocator.free(self.left);
        allocator.free(self.right);
    }

    /// What the take sounds like. One with samples that were no number has
    /// no character: the zeros in their place would be measured as a quiet
    /// stretch of the sound.
    pub fn character(self: *const Take, allocator: std.mem.Allocator) (character_mod.Error || error{NotANumber})!character_mod.Character {
        if (self.sanitized > 0) return error.NotANumber;
        return character_mod.measure(allocator, self.left, self.right, self.rate, self.release_frame);
    }
};

fn frameOf(seconds: f64) usize {
    return @intFromFloat(@round(seconds * @as(f64, RATE)));
}

/// The oscillators of every voice, their unison and sub put where `seed`
/// says, as playing leaves them: what a random phase draws next and where a
/// free-running one goes on. A new engine has them in the same places every time.
fn playedBefore(eng: *Engine, seed: u32) void {
    const vm = &eng.voice_manager;
    // Multiplied apart (Knuth's 2654435761), so that neighbouring seeds do
    // not draw neighbouring phases; the generator must not start at zero.
    vm.prng_state = (seed *% 2654435761) | 1;
    for (0..8) |_| _ = vm.random_phase();
    vm.placed = .initFull();
    for (&vm.pool.hot, &vm.pool.cold) |*hot, *cold| {
        for (&hot.phase, &hot.osc2_phase, &hot.osc3_phase, &cold.sub_phase) |*a, *b, *c, *d| {
            for ([_]*f32{ a, b, c, d }) |p| p.* = @min(vm.random_phase(), 0.9999);
        }
        for ([_]@TypeOf(&cold.uni_phases1){ &cold.uni_phases1, &cold.uni_phases2, &cold.uni_phases3 }) |phases| {
            for (phases) |*of_voice| for (of_voice) |*p| {
                p.* = @min(vm.random_phase(), 0.9999);
            };
        }
    }
}

/// The tables of each layer built from its parameters before the first
/// block: the user's wavetable and the genome. The engine's workers
/// build them beside the audio thread, and a take runs faster than time:
/// its first notes played the table that stood before, as far as the
/// worker had come. A take is the same every time.
fn buildTables(eng: *Engine) void {
    var snap: param.ParamSnapshot = undefined;
    for (0..param.LAYER_COUNT) |layer| {
        eng.layer_state(layer).copy_latest(&snap);
        const part = eng.part_at(layer);
        _ = part.user_wavetable.build_if_changed(&snap);
        _ = part.genome.buildNow(&snap);
    }
}

/// Set by another thread to give up what is being played.
pub const Cancel = std.atomic.Value(bool);

/// The preset played: a new engine (from `allocator` in tests, pages
/// otherwise), the score, the take.
pub fn render(allocator: std.mem.Allocator, doc: *const format.Document, score: Score) !Take {
    const never = Cancel.init(false);
    return renderUntil(allocator, doc, score, &never);
}

/// `render`, given up with error.Cancelled at the next block once `cancel`
/// is set.
pub fn renderUntil(allocator: std.mem.Allocator, doc: *const format.Document, score: Score, cancel: *const Cancel) !Take {
    if (cancel.load(.acquire)) return error.Cancelled;
    const eng = try Engine.create(allocator, @floatFromInt(RATE));
    defer eng.destroy(allocator);
    // What the engine sets to zero because it is no number, it says here.
    var errors = error_queue_mod.ErrorQueue{};
    eng.error_queue = &errors;
    format.apply(doc, eng.layer_states(), eng.layer_scene_managers());
    // The whole tail, as the standalone and the plugin read it: the MSEG
    // shapes, the patterns, the sample engines' files and the tuning. Without the
    // tuning a tuned preset is checked, compared and measured untuned.
    state_tail.read(eng, doc.engine_tail);
    if (score.whole and state_tail.lacksFile(eng, doc.engine_tail)) return error.SampleMissing;
    buildTables(eng);
    if (score.seed != 0) playedBefore(eng, score.seed);

    const frames = std.mem.alignForward(usize, frameOf(score.length_s), BLOCK);
    var take = Take{
        .left = try allocator.alloc(f32, frames),
        .right = undefined,
        .release_frame = 0,
    };
    errdefer allocator.free(take.left);
    take.right = try allocator.alloc(f32, frames);
    errdefer allocator.free(take.right);
    for (score.notes) |n| take.release_frame = @max(take.release_frame, frameOf(n.off_s));
    // The plugin's way plays every layer into the main output.
    if (!score.output_stage) eng.set_outputs_in_use(1);

    const block_ms = 1000.0 * @as(f64, BLOCK) / @as(f64, RATE);
    var at: usize = 0;
    while (at < frames) : (at += BLOCK) {
        if (cancel.load(.acquire)) return error.Cancelled;
        // Note events fall on the block they start in.
        for (score.notes) |n| {
            const off = frameOf(n.off_s);
            if (off >= at and off < at + BLOCK) eng.handle_midi_event(&[_]u8{ 0x80, score.keyOf(n), 0 });
        }
        for (score.notes) |n| {
            const on = frameOf(n.on_s);
            if (on >= at and on < at + BLOCK) eng.handle_midi_event(&[_]u8{ 0x90, score.keyOf(n), score.velocity });
        }
        for (0..param.LAYER_COUNT) |layer| _ = eng.scenes_of(layer).tick_once(eng.layer_state(layer), block_ms);
        const left = take.left[at..][0..BLOCK];
        const right = take.right[at..][0..BLOCK];
        if (score.output_stage) {
            eng.process(left, right, BLOCK);
        } else {
            // As render_sub_block in src/io/clap_process.zig takes it.
            eng.process_multi(&eng.output_buses, BLOCK);
            const bus = &eng.output_buses.buses[0];
            for (left, right, &bus[0], &bus[1]) |*l, *r, x, y| {
                l.* = if (std.math.isFinite(x)) x else 0.0;
                r.* = if (std.math.isFinite(y)) y else 0.0;
            }
        }
        while (errors.pop()) |entry| {
            if (entry.code == .nan_detected) take.sanitized += entry.detail;
        }
    }
    return take;
}
