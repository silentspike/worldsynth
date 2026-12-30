//! A new engine is memory the kernel filled with zeros (Engine.create), and
//! a field's default is not there unless something writes it. What begins at
//! anything but zero and is forgotten in init_state stays at zero, silently:
//! the arpeggiator's random order had no seed and played its lowest key
//! alone until the first reset.
//!
//! The walk below goes through every field of the engine, down to the last
//! number, and names each whose default is not zero and which is zero.

const std = @import("std");
const engine_zig = @import("../engine.zig");
const Engine = engine_zig.Engine;
const BLOCK_SIZE = engine_zig.BLOCK_SIZE;
const param = @import("../param.zig");
const test_support = @import("support.zig");
const write_float_wav = @import("oscillators.zig").write_float_wav;

/// The way to a field, for its name (`each`: the elements of an array).
const Step = struct { up: ?*const Step, name: []const u8 };

const Lost = struct {
    arena: std.heap.ArenaAllocator,
    /// The name of a field, and how many of it (one for each element of the
    /// arrays on the way) are zero.
    fields: std.StringArrayHashMapUnmanaged(usize) = .{},
    /// Write the default into what is lost: into every field, or the one of this name.
    heal: enum { no, all, one } = .no,
    one: []const u8 = "",

    /// Whether the field is to be healed.
    fn add(self: *Lost, at: *const Step) bool {
        const gpa = self.arena.allocator();
        var names: [32][]const u8 = undefined;
        var n: usize = 0;
        var step: ?*const Step = at;
        while (step) |s| : (step = s.up) {
            names[names.len - 1 - n] = s.name;
            n += 1;
        }
        const name = std.mem.concat(gpa, u8, names[names.len - n ..]) catch @panic("memory");
        const entry = self.fields.getOrPut(gpa, name) catch @panic("memory");
        entry.value_ptr.* = if (entry.found_existing) entry.value_ptr.* + 1 else 1;
        return self.heal == .all or (self.heal == .one and std.mem.eql(u8, name, self.one));
    }
};

/// Whether a type says a default somewhere, so that the walk has to go in.
fn says_defaults(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .@"struct" => |s| s.layout != .@"packed" and for (s.fields) |f| {
            if (f.is_comptime) continue;
            if (f.default_value_ptr != null or says_defaults(f.type)) break true;
        } else false,
        .array => |a| a.len > 0 and says_defaults(a.child),
        .optional => |o| says_defaults(o.child),
        else => false,
    };
}

fn all(bytes: []const u8, value: u8) bool {
    return std.mem.allEqual(u8, bytes, value);
}

/// A default as it stands in memory. Read as the constant it is, the compiler
/// may take what is `undefined` in it for any value it likes, another one at
/// every look: an optimized build took such fields for lost.
fn in_memory(comptime T: type, default: *const anyopaque) *align(1) const T {
    var at: *align(1) const T = @ptrCast(default);
    return @as(*volatile *align(1) const T, &at).*;
}

/// `begins`: what the field begins at, null where only the fields of its own
/// type say so.
fn walk(comptime T: type, is: *align(1) T, begins: ?*align(1) const T, at: *const Step, lost: *Lost) void {
    @setEvalBranchQuota(100_000);
    if (@sizeOf(T) == 0) return;
    if (begins) |b| {
        const bytes = std.mem.asBytes(b);
        // `undefined`: whoever makes the engine writes it, or nothing reads
        // it. In memory it is 0xAA or, compiled by LLVM, zero.
        if (all(bytes, 0) or all(bytes, 0xAA)) return;
    } else if (comptime !says_defaults(T)) return;
    switch (@typeInfo(T)) {
        .@"struct" => |s| if (s.layout != .@"packed") {
            inline for (s.fields) |f| if (!f.is_comptime) {
                const step = Step{ .up = at, .name = "." ++ f.name };
                const from: ?*align(1) const f.type = if (begins) |b|
                    &@field(b, f.name)
                else if (f.default_value_ptr) |d| in_memory(f.type, d) else null;
                walk(f.type, &@field(is, f.name), from, &step, lost);
            };
            return;
        },
        .array => |a| {
            const step = Step{ .up = at, .name = ".each" };
            for (0..a.len) |i| walk(a.child, &is[i], if (begins) |b| &b[i] else null, &step, lost);
            return;
        },
        .optional => |o| {
            if (@typeInfo(o.child) != .pointer) {
                const from = &((begins orelse return).* orelse return);
                if (is.*) |*value| return walk(o.child, value, from, at, lost);
                if (lost.add(at)) is.* = begins.?.*;
                return;
            }
        },
        .pointer => |p| if (p.size == .slice) {
            if ((begins orelse return).len == 0) return;
        },
        .@"union" => |u| {
            // The bytes beside the tag may be anything.
            const Tag = u.tag_type orelse return;
            if (@intFromEnum(@as(Tag, (begins orelse return).*)) == 0) return;
            if (@intFromEnum(@as(Tag, is.*)) == 0 and lost.add(at)) is.* = begins.?.*;
            return;
        },
        else => {},
    }
    if (begins) |b| {
        if (all(std.mem.asBytes(is), 0) and lost.add(at)) is.* = b.*;
    }
}

fn lost_in(eng: *Engine, lost: *Lost) void {
    walk(Engine, eng, null, &.{ .up = null, .name = "engine" }, lost);
    inline for (.{ "osc_scope", "unison_edge_pool", "unison_scratch", "eq_far" }) |region| {
        const T = @typeInfo(@TypeOf(@field(eng, region))).pointer.child;
        walk(T, @field(eng, region), null, &.{ .up = null, .name = region }, lost);
    }
}

/// Fields that are zero in a new engine though their default is another,
/// and why nothing reads them so. A name with a star at its end stands for
/// everything below it, and only where that whole is written before it is
/// read; anywhere else each field is named, so that one more beside it is
/// not hidden.
const Left = struct {
    names: []const []const u8,
    /// Gone once the engine is made ready for a real-time thread.
    until_ready: bool = false,
};

const LEFT = [_]Left{
    // Built whole at the first use, or by prepare_realtime (make_fx).
    .{ .until_ready = true, .names = &.{ "engine.parts.each.reverb.*", "engine.parts.each.delay_stereo.*", "engine.parts.each.vocoder.*" } },
    // Written whole when a voice is given a note (VoiceMods.assign, note_start).
    // Voices are most of the engine: written in advance, their pages were resident.
    .{ .names = &.{ "engine.voice_mod.voices.each.*", "engine.voice_mod.pending.each.*" } },
    // Written at a note's start or with the filter's first coefficients (NoiseTrack.block).
    .{ .names = &.{ "engine.voice_pool.cold.each.noise_track.each.now.gain", "engine.voice_pool.cold.each.noise_track.each.fresh" } },
    // Read for as long as reset_reads counts down, which a reset sets together with it.
    .{ .names = &.{ "engine.voice_pool.cold.each.sync_blep2.each.since_reset", "engine.voice_pool.cold.each.sync_blep3.each.since_reset", "unison_edge_pool.each.each.residual.each.each.since_reset" } },
    // Read from the layer's controls by its first block, before a voice asks (setup_part).
    .{ .names = &.{
        "engine.voice_mod.parts.each.setup.fenv.*",
        "engine.voice_mod.parts.each.setup.menv.*",
        "engine.voice_mod.parts.each.setup.vel_amp",
        "engine.voice_mod.parts.each.setup.glide_curve",
        "engine.voice_mod.parts.each.setup.msegs.each.seconds",
        "engine.voice_mod.parts.each.setup.msegs.each.beats",
    } },
    // Read once `seeded` is set, after they were written.
    .{ .names = &.{ "engine.voice_mod.parts.each.slot_prev.each.source", "engine.voice_mod.parts.each.slot_prev.each.target" } },
    // Set by the start of the shape; until then it is not active.
    .{ .names = &.{"engine.voice_mod.parts.each.gmseg.each.seg_len"} },
    // Worked out by the layer's block before its voices run (make_part_block).
    .{ .names = &.{
        "engine.parts.each.part_block.samples.settings.each.root",
        "engine.parts.each.part_block.samples.settings.each.loop_end",
        "engine.parts.each.part_block.uni1.*",
        "engine.parts.each.part_block.uni2.*",
        "engine.parts.each.part_block.uni3.*",
        "engine.parts.each.part_block.block_warp_slots.each.each.wave_norm",
        "engine.parts.each.part_block.warp_ramp.each.each.each.wave_norm",
        "engine.parts.each.part_block.warp_ahead.each.each.each.wave_norm",
    } },
    // Set from the controls whenever the arpeggiator runs; the first, third
    // and fourth are of the older process_tick alone.
    .{ .names = &.{
        "engine.parts.each.arp.rate",
        "engine.parts.each.arp.ratchet_count",
        "engine.parts.each.arp.direction",
        "engine.parts.each.arp.last_beat_pos",
        "engine.parts.each.arp.probability",
        "engine.parts.each.arp.octaves",
        "engine.parts.each.arp.gate",
        "engine.parts.each.arp.step_beats",
    } },
    // The same for the step sequencer (step_seq.run, Sequencer.start); its
    // draws take the seed where they find zero.
    .{ .names = &.{
        "engine.parts.each.seq.seq.step_beats",
        "engine.parts.each.seq.seq.gate",
        "engine.parts.each.seq.seq.root",
        "engine.parts.each.seq.seq.pre",
        "engine.parts.each.seq.seq.rng",
    } },
    // Set where it comes in, and before it is heard (DrivenOffset.run).
    .{ .names = &.{"engine.parts.each.driven_offset.up"} },
    // The layer hands its own over before each run (fx_vocoder.run).
    .{ .names = &.{"engine.parts.each.vocoder.quiet_before"} },
    // Asked together with the layer's quiet_before, which is set; a block
    // in which nothing reaches the distortion sets it.
    .{ .names = &.{"engine.parts.each.distortion_unfed"} },
    // Compared once `wave` is set, which is null.
    .{ .names = &.{"engine.parts.each.warp_mean.each.slots.each.wave_norm"} },
    // Which of two tables was built last: neither is there.
    .{ .names = &.{ "engine.parts.each.user_wavetable.latest", "engine.parts.each.genome.wavetable.latest" } },
    // Set by every block before it is read (choose, take_engines, begin_block, Track.set).
    .{ .names = &.{ "engine.parts.each.wt_swap", "engine.parts.each.voices_out", "engine.scope_voice", "engine.formant_track.still" } },
    // Set where a note starts in the file, or the oscillator turns to it (sample_slots.render).
    .{ .names = &.{ "engine.sample_voices.each.each.forward", "engine.sample_voices.each.each.done" } },
};

fn is_left(name: []const u8, ready: bool, met: *[LEFT.len][16]bool) bool {
    var found = false;
    for (LEFT, met) |left, *row| {
        if (ready and left.until_ready) continue;
        for (left.names, row[0..left.names.len]) |n, *hit| {
            const whole = n[n.len - 1] == '*';
            if (if (whole) std.mem.startsWith(u8, name, n[0 .. n.len - 1]) else std.mem.eql(u8, name, n)) {
                hit.* = true;
                found = true;
            }
        }
    }
    return found;
}

test "zero defaults: every field of a new engine that begins at anything but zero does" {
    const eng = try Engine.create(std.testing.allocator, 48000.0);
    defer eng.destroy(std.testing.allocator);
    var met = std.mem.zeroes([LEFT.len][16]bool);
    var wrong: usize = 0;
    for ([_][]const u8{ "new", "ready for a real-time thread", "reset" }, 0..) |when, stage| {
        if (stage == 1) eng.prepare_realtime();
        if (stage == 2) eng.reset_processing();
        var lost = Lost{ .arena = .init(std.testing.allocator) };
        defer lost.arena.deinit();
        lost_in(eng, &lost);
        for (lost.fields.keys(), lost.fields.values()) |name, n| {
            if (is_left(name, stage > 0, &met)) continue;
            wrong += 1;
            std.debug.print("  {s}: {s} is zero ({d} of them), its default is not\n", .{ when, name, n });
        }
        std.debug.print("  {s}: {d} fields stand at zero against their default\n", .{ when, lost.fields.count() });
    }
    // Nothing on the list that is not there any more.
    for (LEFT, &met) |left, *row| for (left.names, row[0..left.names.len]) |name, hit| if (!hit) {
        wrong += 1;
        std.debug.print("  {s}: written now, or gone; take it off the list\n", .{name});
    };
    try std.testing.expectEqual(@as(usize, 0), wrong);
}

const SOUNDS = 48;
const BLOCKS = 28;
const Take = [BLOCKS][2][BLOCK_SIZE]f32;

/// A sound drawn from the whole range of the parameters of every layer.
fn draw(eng: *Engine, random: std.Random, engine: u64) void {
    for (0..param.LAYER_COUNT) |layer| {
        const state = eng.layer_state(layer);
        for (std.enums.values(param.ParamID)) |id| {
            const s = param.spec(id);
            const at = random.float(f64);
            // One control in two as it stands, one in eight at an end.
            const value = switch (random.uintLessThan(u8, 16)) {
                0 => s.min,
                1 => s.max,
                2...7 => s.min + (s.max - s.min) * at,
                else => s.default,
            };
            state.set_param(id, if (s.whole) @round(value) else value);
        }
        for ([_]param.ParamID{ .layer_level, .layer_key_low, .layer_key_high, .layer_vel_low, .layer_vel_high, .env_attack, .env_sustain }) |id| {
            state.set_param(id, param.spec(id).default);
        }
        state.set_param(.layer_on, if (layer == 0 or random.uintLessThan(u8, 4) == 0) 1.0 else 0.0);
        state.set_param(.osc1_level, 1.0);
        state.set_param(.osc1_engine, @floatFromInt((engine + layer) % 16));
    }
    eng.param_state.set_param(.master_volume, 1.0);
}

/// The first notes of a new engine, in a sound drawn from the whole range of
/// the parameters of every layer.
fn first_notes(file: []const u8, seed: u64, heal: @FieldType(Lost, "heal"), one: []const u8, take: *Take, names: ?*Lost) !void {
    const eng = try test_support.create_test_engine();
    defer test_support.destroy_test_engine(eng);
    var own = Lost{ .arena = .init(std.testing.allocator) };
    defer own.arena.deinit();
    const lost = names orelse &own;
    lost.heal = heal;
    lost.one = one;
    if (heal != .no) lost_in(eng, lost);
    for (0..3) |osc| _ = try eng.set_sample_file(0, osc, file);
    var prng = std.Random.DefaultPrng.init(seed);
    const random = prng.random();
    draw(eng, random, seed);
    for ([_]u8{ 36, 60, 67 }) |key| eng.handle_midi_event(&[_]u8{ 0x90, key, 100 });
    for (take, 0..) |*block, b| {
        switch (b) {
            6 => eng.handle_midi_event(&[_]u8{ 0xE0, 0, 0x50 }),
            8 => eng.handle_midi_event(&[_]u8{ 0xB0, 1, 90 }),
            10 => eng.handle_midi_event(&[_]u8{ 0xD0, 80 }),
            12 => eng.handle_midi_event(&[_]u8{ 0x80, 60, 0 }),
            13 => eng.handle_midi_event(&[_]u8{ 0x90, 72, 70 }),
            // Another sound under the keys that are held.
            15 => draw(eng, random, seed + 5),
            else => {},
        }
        test_support.render_bus(eng, &block[0], &block[1]);
    }
}

fn same(a: *const Take, b: *const Take) bool {
    return std.mem.eql(u8, std.mem.asBytes(a), std.mem.asBytes(b));
}

test "zero defaults: a new engine plays sample for sample as one into which every default was written" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var wave: [4800]f32 = undefined;
    for (&wave, 0..) |*v, i| v.* = 0.5 * @sin(0.034 * @as(f32, @floatFromInt(i)));
    const file = try write_float_wav(tmp.dir, "sine.wav", &wave, 48_000);
    defer std.testing.allocator.free(file);
    var as_made: Take = undefined;
    var healed: Take = undefined;
    var sounded: usize = 0;
    var wrong: usize = 0;
    for (0..SOUNDS) |seed| {
        var lost = Lost{ .arena = .init(std.testing.allocator) };
        defer lost.arena.deinit();
        try first_notes(file, seed, .no, "", &as_made, null);
        try first_notes(file, seed, .all, "", &healed, &lost);
        try std.testing.expect(lost.fields.count() > 0);
        var peak: f32 = 0.0;
        for (&as_made) |*block| for (block) |*side| for (side) |x| {
            peak = @max(peak, @abs(x));
        };
        sounded += @intFromBool(peak > 1e-5);
        if (same(&as_made, &healed)) continue;
        wrong += 1;
        // Two takes for each field: the first three sounds say enough.
        if (wrong > 3) continue;
        std.debug.print("  sound {d}: differs. The fields that do it:\n", .{seed});
        for (lost.fields.keys()) |name| {
            try first_notes(file, seed, .one, name, &healed, null);
            if (!same(&as_made, &healed)) std.debug.print("    {s}\n", .{name});
        }
    }
    std.debug.print("  {d} sounds, {d} of them heard, {d} differ\n", .{ SOUNDS, sounded, wrong });
    try std.testing.expect(sounded * 3 > SOUNDS * 2);
    try std.testing.expectEqual(@as(usize, 0), wrong);
}
