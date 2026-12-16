//! What a note reads the moment it starts: every parameter, changed while
//! the engine is at rest, or in the very block of the note.

const param = @import("../param.zig");
const std = @import("std");

const engine_zig = @import("../engine.zig");
const BLOCK_SIZE = engine_zig.BLOCK_SIZE;
const Engine = engine_zig.Engine;
const test_support = @import("support.zig");
const sequencer = @import("../../dsp/sequencer.zig");
const shared_wavetables = engine_zig.shared_wavetables;

const P = param.ParamID;
const Set = struct { u16, f64 };
/// The blocks of a phrase, where its scene names no other number, and at most.
const PHRASE = 6;
const LONGEST = 40;
const LENGTH = LONGEST * BLOCK_SIZE;

fn n(id: P) u16 {
    return @intFromEnum(id);
}

/// What has to stand for a parameter to be heard, by how its name begins.
/// The first that fits; a parameter without one is heard in the plain sound.
const Scene = struct {
    names: []const []const u8 = &.{},
    sets: []const Set = &.{},
    blocks: usize = PHRASE,
    /// What the scene sets comes with the change, all at once, from the plain
    /// sound: an effect that is already in the signal keeps the engine from
    /// coming to rest.
    together: bool = false,
    /// Both keys from the start, or one after the other.
    chord: bool = false,
    /// Values tried before those every parameter is given.
    first: []const f64 = &.{},
    /// What begins to run by itself the moment it is switched on (a walk, a
    /// pattern). On in the note's own block it begins with the note, on the
    /// other ways a block before it: that way is left out, for this reason.
    runs_on: ?[]const u8 = null,
};

const SLOT = param.MOD_MATRIX_BASE;
/// Source `source` moves the cutoff.
fn from_source(comptime source: f64, comptime more: []const Set) []const Set {
    return &([_]Set{ .{ SLOT, source }, .{ SLOT + 1, 0.0 }, .{ SLOT + 2, 0.5 }, .{ n(.filter_cutoff), 800.0 } } ++ more[0..more.len].*);
}

const PLAIN = [_]Set{
    .{ n(.osc1_engine), 1.0 },
    .{ n(.osc2_engine), 1.0 },
    .{ n(.osc3_engine), 1.0 },
    .{ n(.osc1_level), 0.5 },
    .{ n(.osc2_level), 0.4 },
    .{ n(.osc3_level), 0.3 },
    .{ n(.osc2_detune), 7.0 },
    .{ n(.osc3_detune), -9.0 },
    .{ n(.sub_level), 0.3 },
    .{ n(.filter_cutoff), 3000.0 },
    .{ n(.filter_resonance), 0.3 },
    .{ n(.env_attack), 0.001 },
    .{ n(.env_decay), 0.01 },
    .{ n(.env_sustain), 0.6 },
    .{ n(.env_release), 0.02 },
};

const SCENES = [_]Scene{
    .{ .names = &.{"fm_"}, .sets = &.{ .{ n(.osc1_engine), param.OSC_ENGINE_FM }, .{ n(.fm_matrix_01), 0.5 }, .{ n(.fm_matrix_12), 0.5 }, .{ n(.fm_level_1), 0.6 }, .{ n(.fm_level_2), 0.5 }, .{ n(.fm_level_3), 0.5 }, .{ n(.fm_feedback), 0.3 } } },
    .{ .names = &.{"gran_"}, .sets = &.{.{ n(.osc1_engine), param.OSC_ENGINE_GRANULAR }} },
    .{ .names = &.{"spec_"}, .sets = &.{.{ n(.osc1_engine), param.OSC_ENGINE_SPECTRAL }}, .blocks = 40 },
    .{ .names = &.{"phys_"}, .sets = &.{.{ n(.osc1_engine), param.OSC_ENGINE_PHYSICAL }} },
    .{ .names = &.{"noise_"}, .sets = &.{.{ n(.osc1_engine), 4.0 }} },
    .{ .names = &.{ "lfo_ratio", "tempo" }, .sets = from_source(0.0, &.{ .{ n(.lfo_depth), 1.0 }, .{ n(.lfo_sync), 1.0 } }) },
    .{ .names = &.{"lfo2_ratio"}, .sets = from_source(1.0, &.{ .{ n(.lfo2_depth), 1.0 }, .{ n(.lfo2_sync), 1.0 } }) },
    .{ .names = &.{"lfo_bus"}, .sets = from_source(1.0, &.{ .{ n(.lfo_depth), 1.0 }, .{ n(.lfo_rate), 15.0 }, .{ n(.lfo2_depth), 1.0 }, .{ n(.lfo2_rate), 15.0 } }) },
    .{ .names = &.{"lfo_step_count"}, .sets = from_source(0.0, &.{
        .{ n(.lfo_depth), 1.0 },           .{ n(.lfo_rate), 20.0 },           .{ n(.lfo_waveform), 5.0 },
        .{ param.LFO_STEP_BASE, 1.0 },     .{ param.LFO_STEP_BASE + 1, 0.2 }, .{ param.LFO_STEP_BASE + 2, 0.8 },
        .{ param.LFO_STEP_BASE + 3, 0.1 },
    }), .blocks = 24 },
    .{ .names = &.{"lfo_"}, .sets = from_source(0.0, &.{ .{ n(.lfo_depth), 1.0 }, .{ n(.lfo_rate), 15.0 } }) },
    .{ .names = &.{"lfo2_"}, .sets = from_source(1.0, &.{ .{ n(.lfo2_depth), 1.0 }, .{ n(.lfo2_rate), 15.0 } }) },
    .{ .names = &.{"chaos_"}, .sets = from_source(2.0, &.{}) },
    .{ .names = &.{"macro_1"}, .sets = from_source(6.0, &.{}) },
    .{ .names = &.{"macro_2"}, .sets = from_source(7.0, &.{}) },
    .{ .names = &.{"macro_3"}, .sets = from_source(8.0, &.{}) },
    .{ .names = &.{"macro_4"}, .sets = from_source(9.0, &.{}) },
    .{ .names = &.{"macro_5"}, .sets = from_source(10.0, &.{}) },
    .{ .names = &.{"macro_6"}, .sets = from_source(11.0, &.{}) },
    .{ .names = &.{"macro_7"}, .sets = from_source(12.0, &.{}) },
    .{ .names = &.{"macro_8"}, .sets = from_source(13.0, &.{}) },
    .{ .names = &.{"menv_"}, .sets = from_source(15.0, &.{ .{ n(.menv_attack), 0.002 }, .{ n(.menv_decay), 0.005 }, .{ n(.menv_release), 0.005 } }) },
    .{ .names = &.{ "mseg1_beats", "mseg2_beats", "mseg3_beats", "mseg4_beats" }, .sets = &.{
        .{ SLOT, 19.0 },          .{ SLOT + 1, 0.0 },       .{ SLOT + 2, 0.4 },       .{ SLOT + 3, 20.0 },      .{ SLOT + 4, 0.0 },            .{ SLOT + 5, 0.3 },
        .{ SLOT + 6, 21.0 },      .{ SLOT + 7, 0.0 },       .{ SLOT + 8, 0.2 },       .{ SLOT + 9, 22.0 },      .{ SLOT + 10, 0.0 },           .{ SLOT + 11, 0.1 },
        .{ n(.mseg1_sync), 1.0 }, .{ n(.mseg2_sync), 1.0 }, .{ n(.mseg3_sync), 1.0 }, .{ n(.mseg4_sync), 1.0 }, .{ n(.filter_cutoff), 800.0 },
    } },
    .{ .names = &.{"mseg1_"}, .sets = from_source(19.0, &.{.{ n(.mseg1_time), 0.02 }}) },
    .{ .names = &.{"mseg2_"}, .sets = from_source(20.0, &.{.{ n(.mseg2_time), 0.02 }}) },
    .{ .names = &.{"mseg3_"}, .sets = from_source(21.0, &.{.{ n(.mseg3_time), 0.02 }}) },
    .{ .names = &.{"mseg4_"}, .sets = from_source(22.0, &.{.{ n(.mseg4_time), 0.02 }}) },
    .{ .names = &.{"fenv_"}, .sets = &.{ .{ n(.filter_cutoff), 400.0 }, .{ n(.fenv_amount), 0.8 }, .{ n(.fenv_attack), 0.002 }, .{ n(.fenv_decay), 0.005 }, .{ n(.fenv_sustain), 0.3 }, .{ n(.fenv_release), 0.005 } } },
    .{ .names = &.{ "filter2_", "filter_routing" }, .sets = &.{ .{ n(.filter2_type), 1.0 }, .{ n(.filter2_cutoff), 900.0 } } },
    .{ .names = &.{ "glide_", "mono_" }, .sets = &.{ .{ n(.voice_mode), 1.0 }, .{ n(.glide_time), 0.02 } } },
    .{ .names = &.{"arp_"}, .sets = &.{ .{ n(.arp_on), 1.0 }, .{ n(.arp_rate), 1.0 }, .{ n(.tempo), 300.0 } }, .blocks = 40, .chord = true },
    .{ .names = &.{"seq_"}, .sets = &.{ .{ n(.seq_on), 1.0 }, .{ n(.seq_rate), 0.0 }, .{ n(.tempo), 300.0 } }, .blocks = 40 },
    .{ .names = &.{"seq_play"}, .sets = &.{ .{ n(.seq_on), 1.0 }, .{ n(.seq_rate), 0.0 }, .{ n(.tempo), 300.0 } }, .blocks = 40, .runs_on = "in its mode ALWAYS the pattern runs from the moment it is switched on, not from the key" },
    .{ .names = &.{"drift_amount"}, .runs_on = "the walk of the pitch runs from the moment it is switched on" },
    .{ .names = &.{"chord_"}, .sets = &.{ .{ n(.chord_on), 1.0 }, .{ n(.chord_interval_1), 4.0 } } },
    .{ .names = &.{"osc1_uni_"}, .sets = &.{ .{ n(.osc1_uni_count), 4.0 }, .{ n(.osc1_uni_detune), 0.4 }, .{ n(.osc1_uni_spread), 0.5 } } },
    .{ .names = &.{"osc2_uni_"}, .sets = &.{ .{ n(.osc2_uni_count), 4.0 }, .{ n(.osc2_uni_detune), 0.4 }, .{ n(.osc2_uni_spread), 0.5 } } },
    .{ .names = &.{"osc3_uni_"}, .sets = &.{ .{ n(.osc3_uni_count), 4.0 }, .{ n(.osc3_uni_detune), 0.4 }, .{ n(.osc3_uni_spread), 0.5 } } },
    .{ .names = &.{ "osc1_warp1_", "osc2_warp1_", "osc3_warp1_" }, .sets = &.{ .{ n(.osc1_warp1_mode), 1.0 }, .{ n(.osc2_warp1_mode), 1.0 }, .{ n(.osc3_warp1_mode), 1.0 }, .{ n(.osc1_warp1_amount), 0.4 }, .{ n(.osc2_warp1_amount), 0.4 }, .{ n(.osc3_warp1_amount), 0.4 } } },
    .{ .names = &.{ "osc1_warp2_", "osc2_warp2_", "osc3_warp2_" }, .sets = &.{ .{ n(.osc1_warp2_mode), 1.0 }, .{ n(.osc2_warp2_mode), 1.0 }, .{ n(.osc3_warp2_mode), 1.0 }, .{ n(.osc1_warp2_amount), 0.4 }, .{ n(.osc2_warp2_amount), 0.4 }, .{ n(.osc3_warp2_amount), 0.4 } } },
    .{ .names = &.{ "osc2_xmod_", "osc3_xmod_" }, .sets = &.{ .{ n(.osc2_xmod_mode), 1.0 }, .{ n(.osc2_xmod_amount), 0.5 }, .{ n(.osc3_xmod_mode), 1.0 }, .{ n(.osc3_xmod_amount), 0.5 } } },
    .{ .names = &.{"wt_"}, .sets = &.{.{ n(.osc1_engine), param.OSC_ENGINE_WAVETABLE }} },
    .{ .names = &.{"wt_table_spread"}, .sets = &.{ .{ n(.osc1_engine), param.OSC_ENGINE_WAVETABLE }, .{ n(.osc1_uni_count), 4.0 } } },
    .{ .names = &.{ "layer_key_", "layer_vel_" }, .sets = &.{.{ n(.osc1_level), 0.6 }}, .first = &.{ 54.0, 100.0 } },
    .{ .names = &.{"output_stage"}, .sets = &.{ .{ n(.master_volume), 4.0 }, .{ n(.osc1_level), 1.0 }, .{ n(.osc2_level), 1.0 }, .{ n(.osc3_level), 1.0 } } },
    .{ .names = &.{"fx_stereo_width"}, .sets = &.{ .{ n(.osc1_uni_count), 4.0 }, .{ n(.osc1_uni_detune), 0.4 }, .{ n(.osc1_uni_spread), 0.8 } } },
    .{ .names = &.{"fx_reverb_"}, .sets = &.{.{ n(.fx_reverb_mix), 0.5 }}, .blocks = 40, .together = true },
    .{ .names = &.{"fx_distortion_"}, .sets = &.{.{ n(.fx_distortion_mix), 0.8 }}, .together = true },
    .{ .names = &.{ "fx_delay_sync", "fx_delay_note_div" }, .sets = &.{ .{ n(.fx_delay_mix), 0.5 }, .{ n(.fx_delay_sync), 1.0 }, .{ n(.fx_delay_note_div), 4.0 }, .{ n(.tempo), 300.0 } }, .blocks = 24, .together = true, .first = &.{6.0} },
    .{ .names = &.{"fx_delay_"}, .sets = &.{ .{ n(.fx_delay_mix), 0.5 }, .{ n(.fx_delay_time_l), 3.0 }, .{ n(.fx_delay_time_r), 5.0 }, .{ n(.fx_delay_link), 0.0 }, .{ n(.fx_delay_feedback), 0.6 }, .{ n(.fx_delay_mod_rate), 5.0 }, .{ n(.fx_delay_mod_depth), 0.3 } }, .blocks = 24, .together = true },
    .{ .names = &.{"fx_delay_saturation"}, .sets = &.{ .{ n(.fx_delay_mix), 0.5 }, .{ n(.fx_delay_time_l), 3.0 }, .{ n(.fx_delay_feedback), 0.6 }, .{ n(.fx_delay_character), 1.0 } }, .blocks = 24, .together = true },
    .{ .names = &.{"fx_chorus_"}, .sets = &.{.{ n(.fx_chorus_mix), 0.5 }}, .blocks = 16, .together = true },
    .{ .names = &.{"fx_phaser_"}, .sets = &.{.{ n(.fx_phaser_mix), 0.5 }}, .together = true },
    .{ .names = &.{"fx_vocoder_"}, .sets = &.{.{ n(.fx_vocoder_mix), 0.5 }}, .together = true },
    .{ .names = &.{"fx_formant_"}, .sets = &.{.{ n(.fx_formant_mix), 0.7 }}, .together = true },
    .{ .names = &.{"fx_order"}, .sets = &.{ .{ n(.fx_distortion_mix), 0.8 }, .{ n(.fx_phaser_mix), 0.7 } }, .together = true },
    .{ .names = &.{"eq_"}, .sets = &.{
        .{ n(.eq_band_0_gain), 6.0 }, .{ n(.eq_band_1_gain), -6.0 }, .{ n(.eq_band_2_gain), 6.0 }, .{ n(.eq_band_3_gain), -6.0 },
        .{ n(.eq_band_4_gain), 6.0 }, .{ n(.eq_band_5_gain), -6.0 }, .{ n(.eq_band_6_gain), 6.0 }, .{ n(.eq_band_7_gain), -6.0 },
    }, .together = true },
    // The other controls are the Analog EQ's; Classic has its gains alone.
    .{ .names = &.{ "eq_band_0_f", "eq_band_1_f", "eq_band_2_f", "eq_band_3_f", "eq_band_4_f", "eq_band_5_f", "eq_band_6_f", "eq_band_7_f", "eq_band_0_q", "eq_band_1_q", "eq_band_2_q", "eq_band_3_q", "eq_band_4_q", "eq_band_5_q", "eq_band_6_q", "eq_band_7_q", "eq_low_", "eq_high_" }, .sets = &.{
        .{ n(.eq_band_0_gain), 6.0 }, .{ n(.eq_band_1_gain), -6.0 }, .{ n(.eq_band_2_gain), 6.0 }, .{ n(.eq_band_3_gain), -6.0 },
        .{ n(.eq_band_4_gain), 6.0 }, .{ n(.eq_band_5_gain), -6.0 }, .{ n(.eq_band_6_gain), 6.0 }, .{ n(.eq_band_7_gain), -6.0 },
        .{ n(.eq_design), 1.0 },
    }, .together = true },
};

/// Not heard here, and why. One that is heard has no place in the list, and
/// one that is neither heard nor in it fails the test. A name that ends in
/// an underscore stands for all that begin so.
const SILENT = [_]struct { []const u8, []const u8 }{
    .{ "quality_mode", "no code reads it (unread)" },
    .{ "fx_vocoder_bands", "needs a modulator at the audio input" },
    .{ "fx_vocoder_mode", "needs a modulator at the audio input" },
    .{ "fx_vocoder_formant", "needs a modulator at the audio input" },
    .{ "fx_vocoder_response", "needs a modulator at the audio input" },
    .{ "fx_vocoder_sibilance", "needs a modulator at the audio input" },
    .{ "fx_vocoder_flatten", "needs a modulator at the audio input" },
    .{ "input_play", "needs an audio input" },
    .{ "input_gate", "needs an audio input" },
    .{ "live_source_capture_enable", "what the grains read is recorded before the note" },
    .{ "scene_morph_x", "needs stored scenes" },
    .{ "scene_morph_y", "needs stored scenes" },
    .{ "scene_morph_enable", "needs stored scenes" },
    .{ "wt_table", "the user's table is built on another thread" },
    .{ "wt_user_keys", "the user's table is built on another thread" },
    .{ "rec_", "needs a recorded motion" },
    .{ "pitch_bend_range", "needs the pitch wheel" },
    .{ "mpe_", "needs notes on the channels of an MPE zone" },
    .{ "layer_on", "the other layers are off: it is silence" },
    .{ "layer_output", "needs a second output" },
    .{ "tuning_root", "needs a tuning with unequal steps" },
    .{ "osc1_smp_", "needs a sample" },
    .{ "osc2_smp_", "needs a sample" },
    .{ "osc3_smp_", "needs a sample" },
};

/// The scene of a parameter: the one that names most of it.
fn scene_of(name: []const u8) usize {
    var best: usize = SCENES.len;
    var most: usize = 0;
    for (SCENES, 0..) |scene, i| for (scene.names) |start| {
        if (start.len > most and std.mem.startsWith(u8, name, start)) {
            best = i;
            most = start.len;
        }
    };
    return best;
}

fn silent_because(name: []const u8) ?[]const u8 {
    for (SILENT) |entry| {
        const all = entry[0][entry[0].len - 1] == '_';
        if (if (all) std.mem.startsWith(u8, name, entry[0]) else std.mem.eql(u8, name, entry[0])) return entry[1];
    }
    return null;
}

/// How the change comes to the first note.
const Way = enum { full_block, at_rest, same_block };
const WAYS = [_]Way{ .full_block, .at_rest, .same_block };

const Take = [2][LENGTH]f32;

const Player = struct {
    eng: *Engine,
    way: Way,
    blocks: usize = PHRASE,
    chord: bool = false,

    fn block(self: Player, out: ?*Take, at: usize) void {
        var l: [BLOCK_SIZE]f32 = undefined;
        var r: [BLOCK_SIZE]f32 = undefined;
        self.eng.process(&l, &r, BLOCK_SIZE);
        if (out) |o| {
            @memcpy(o[0][at * BLOCK_SIZE ..][0..BLOCK_SIZE], &l);
            @memcpy(o[1][at * BLOCK_SIZE ..][0..BLOCK_SIZE], &r);
        }
    }

    fn set(self: Player, sets: []const Set) void {
        for (sets) |s| self.eng.set_param_rt(s[0], s[1]);
    }

    /// All sound off, and at rest; then everything from its start (a reset
    /// while the last voice still fades leaves the motion running).
    fn settle(self: Player) !void {
        self.eng.handle_midi_event(&.{ 0xB0, 120, 0 });
        try self.to_rest();
        self.eng.handle_midi_event(&.{ 0xFF, 0, 0 });
        try self.to_rest();
    }

    fn to_rest(self: Player) !void {
        for (0..2000) |_| {
            self.block(null, 0);
            if (self.eng.last_block_idle) return;
        }
        return error.NeverAtRest;
    }

    /// The changes, as this player's way says, and two notes after them.
    fn play(self: Player, with: []const Set, change: []const Set, out: *Take) void {
        switch (self.way) {
            .full_block => {
                self.set(with);
                self.set(change);
                self.eng.allow_idle = false;
                self.block(null, 0);
                self.eng.allow_idle = true;
            },
            .at_rest => {
                self.set(with);
                self.set(change);
                self.block(null, 0);
            },
            .same_block => {
                self.block(null, 0);
                self.set(with);
                self.set(change);
            },
        }
        for (out) |*side| @memset(side, 0.0);
        self.eng.handle_midi_event(&.{ 0x90, 48, 90 });
        const second: usize = if (self.chord) 0 else 2;
        for (0..self.blocks) |i| {
            if (i == second) self.eng.handle_midi_event(&.{ 0x90, 60, 110 });
            if (i == self.blocks - 2) for ([_]u8{ 48, 60 }) |key| self.eng.handle_midi_event(&.{ 0x80, key, 0 });
            self.block(out, i);
        }
    }
};

fn energy(take: *const Take) f64 {
    var sum: f64 = 0;
    for (take) |side| for (side) |v| {
        sum += @as(f64, v) * v;
    };
    return sum;
}

/// What a 24-bit output no longer shows: half its last bit. A note in the
/// block of a change cuts that block elsewhere, and ramps computed in
/// other pieces may round another way.
const ROUNDING: f32 = 1.0 / @as(f32, 1 << 24);

/// Where two takes part, and by how much.
fn apart(a: *const Take, b: *const Take) struct { first: usize, most: f32, peak: f32 } {
    var first: usize = LENGTH;
    var most: f32 = 0;
    var peak: f32 = 0;
    for (a, b) |as, bs| for (as, bs, 0..) |x, y, i| {
        if (@abs(x - y) > ROUNDING) first = @min(first, i);
        most = @max(most, @abs(x - y));
        peak = @max(peak, @abs(x));
    };
    return .{ .first = first, .most = most, .peak = peak };
}

/// Sample for sample, but for the rounding.
fn same(a: *const Take, b: *const Take) bool {
    return apart(a, b).first == LENGTH;
}

/// One change on all the ways; how many of them sound unlike the first.
fn compare(players: *const [WAYS.len]Player, takes: *[WAYS.len]Take, with: []const Set, change: Set, name: []const u8, also_same_block: bool) usize {
    var wrong: usize = 0;
    for (players, takes) |p, *take| p.play(with, &.{change}, take);
    for (takes[1..], WAYS[1..]) |*take, way| if ((way != .same_block or also_same_block) and !same(&takes[0], take)) {
        const d = apart(&takes[0], take);
        std.debug.print("\n  {s} ({d}) = {d}: {s} differs from sample {d} on, by {d:.9} of {d:.4} at most\n", .{ name, change[0], change[1], @tagName(way), d.first, d.most, d.peak });
        wrong += 1;
    };
    return wrong;
}

test "note start: every parameter changed at rest, or in the block of the note, sounds as after a full block" {
    var players: [WAYS.len]Player = undefined;
    var made: usize = 0;
    defer for (players[0..made]) |p| test_support.destroy_test_engine(p.eng);
    for (WAYS) |way| {
        const eng = try test_support.create_test_engine();
        players[made] = .{ .eng = eng, .way = way };
        made += 1;
        eng.wt_factory = try shared_wavetables.factory();
        for (&eng.parts) |*part| part.wt_engine = eng.wt_factory.?;
    }
    const takes = try std.testing.allocator.create([WAYS.len]Take);
    defer std.testing.allocator.destroy(takes);
    const plain = try std.testing.allocator.create(Take);
    defer std.testing.allocator.destroy(plain);

    for (players) |p| for (0..2) |k| {
        var pattern = sequencer.Pattern{};
        pattern.length = 4;
        for (pattern.steps[0..4], 0..) |*step, i| step.* = .{ .trig = 1, .note = @intCast(i * (3 + k)), .velocity = 100, .length = 0.5, .slide = @intCast(i & 1) };
        pattern.steps[3].cond = @intFromEnum(sequencer.Cond.fill);
        _ = p.eng.set_seq_pattern(0, k, pattern);
    };

    var heard: usize = 0;
    var wrong: usize = 0;
    var unlisted: usize = 0;
    const fields = @typeInfo(P).@"enum".fields;
    const standard = param.ParamSnapshot.init_defaults();
    // Scene by scene; the last is the plain sound alone.
    for (0..SCENES.len + 1) |k| {
        const scene: Scene = if (k < SCENES.len) SCENES[k] else .{};
        // What stands before the change, and what comes with it.
        const stands: []const Set = if (scene.together) &.{} else scene.sets;
        const with: []const Set = if (scene.together) scene.sets else &.{};
        for (&players) |*p| {
            p.blocks = scene.blocks;
            p.chord = scene.chord;
            p.set(&PLAIN);
            p.set(stands);
            try p.settle();
        }
        for (&players, takes) |p, *take| p.play(with, &.{}, take);
        plain.* = takes[0];
        try std.testing.expect(energy(plain) > 0.1);
        for (takes[1..], WAYS[1..]) |*take, way| if (!same(plain, take)) {
            const d = apart(plain, take);
            std.debug.print("\n  scene {d}, nothing changed: {s} differs from sample {d} on, by {d:.9} of {d:.4} at most\n", .{ k, @tagName(way), d.first, d.most, d.peak });
            wrong += 1;
        };
        for (players) |p| try back(p, with, &standard);
        inline for (fields) |f| {
            if (scene_of(f.name) == k) {
                const spec = param.spec(@enumFromInt(f.value));
                var base: f64 = standard.values[f.value];
                for (PLAIN) |s| if (s[0] == f.value) {
                    base = s[1];
                };
                const before = base;
                for (scene.sets) |s| if (s[0] == f.value) {
                    base = s[1];
                };
                // The first of these that is heard: it plays, and not as before.
                const mid = if (spec.whole) @round((spec.min + spec.max) / 2.0) else (spec.min + spec.max) / 2.0;
                const near = if (spec.whole) @min(base + 1.0, spec.max) else base + 0.1 * (spec.max - base);
                // A time: a little longer, so that the note still comes.
                const little = if (spec.whole) near else base + 0.002 * (spec.max - base);
                var is_heard = false;
                const common = [_]f64{ mid, spec.max, spec.min, near, little };
                for (0..scene.first.len + common.len) |i| {
                    const value = if (i < scene.first.len) scene.first[i] else common[i - scene.first.len];
                    if (value == base or value < spec.min or value > spec.max) continue;
                    wrong += compare(&players, takes, with, .{ f.value, value }, f.name, scene.runs_on == null);
                    const audible = energy(&takes[0]) > 0.1 and !same(&takes[0], plain);
                    for (players) |p| {
                        p.set(&.{.{ f.value, if (scene.together) before else base }});
                        try back(p, with, &standard);
                    }
                    if (audible) {
                        is_heard = true;
                        break;
                    }
                }
                if (is_heard) heard += 1;
                const reason = silent_because(f.name);
                if (is_heard == (reason != null)) {
                    std.debug.print("\n  {s}: {s}\n", .{ f.name, if (is_heard) "heard, but in the list of the silent ones" else "not heard" });
                    unlisted += 1;
                }
            }
        }
        if (scene.together) continue;
        // And what makes the scene, switched on before the note.
        for (scene.sets) |s| {
            const before = standard.values[s[0]];
            if (before == s[1]) continue;
            for (players) |p| {
                p.set(&.{.{ s[0], before }});
                try p.settle();
            }
            wrong += compare(&players, takes, &.{}, s, "its own", scene.runs_on == null);
            for (players) |p| try p.settle();
        }
        // Back to the standard sound.
        for (players) |p| for (scene.sets) |s| p.set(&.{.{ s[0], standard.values[s[0]] }});
    }
    std.debug.print("\n  note start: {d} of {d} parameters heard, {d} differences\n", .{ heard, fields.len, wrong });
    try std.testing.expectEqual(@as(usize, 0), wrong);
    try std.testing.expectEqual(@as(usize, 0), unlisted);
}

/// What came with the change taken back, and at rest again.
fn back(p: Player, with: []const Set, standard: *const param.ParamSnapshot) !void {
    for (with) |s| p.set(&.{.{ s[0], standard.values[s[0]] }});
    try p.settle();
}

/// `id` changed under a note, alone and with a key no voice answers.
fn second_key_changes_nothing(players: *const [2]Player, takes: *[2]Take, scene: Scene, id: P) !bool {
    const standard = param.ParamSnapshot.init_defaults();
    const spec = param.spec(id);
    for (players, takes, 0..) |p, *take, which| {
        p.set(&PLAIN);
        p.set(&.{.{ n(.layer_key_high), 126.0 }});
        p.set(scene.sets);
        const base = p.eng.part_at(0).params_local.values[n(id)];
        const mid = if (spec.whole) @round((spec.min + spec.max) / 2.0) else (spec.min + spec.max) / 2.0;
        p.eng.handle_midi_event(&.{ 0x90, 48, 90 });
        for (0..6) |_| p.block(null, 0);
        p.set(&.{.{ n(id), if (mid != base) mid else spec.max }});
        for (take) |*side| @memset(side, 0.0);
        if (which == 1) p.eng.handle_midi_event(&.{ 0x90, 127, 110 });
        for (0..6) |i| p.block(take, i);
        // Back, and at rest.
        for (scene.sets) |s| p.set(&.{.{ s[0], standard.values[s[0]] }});
        p.set(&.{.{ n(id), standard.values[n(id)] }});
        try p.settle();
    }
    if (same(&takes[0], &takes[1])) return true;
    const d = apart(&takes[0], &takes[1]);
    std.debug.print("\n  {s}: with the second key it differs from sample {d} on, by {d:.9} of {d:.4} at most\n", .{ @tagName(id), d.first, d.most, d.peak });
    return false;
}

test "note start: a change under a sounding note moves as it does without the second key in its block" {
    // The second key is out of the layer's range: it goes the way of every
    // key and starts no voice, so the first note has to sound the same.
    var players: [2]Player = undefined;
    var made: usize = 0;
    defer for (players[0..made]) |p| test_support.destroy_test_engine(p.eng);
    for (&players) |*p| {
        const eng = try test_support.create_test_engine();
        p.* = .{ .eng = eng, .way = .same_block };
        made += 1;
        eng.wt_factory = try shared_wavetables.factory();
        for (&eng.parts) |*part| part.wt_engine = eng.wt_factory.?;
    }
    const takes = try std.testing.allocator.create([2]Take);
    defer std.testing.allocator.destroy(takes);
    var wrong: usize = 0;
    for (0..SCENES.len + 1) |k| {
        const scene: Scene = if (k < SCENES.len) SCENES[k] else .{};
        for (std.enums.values(P)) |id| {
            if (scene_of(@tagName(id)) == k) wrong += @intFromBool(!try second_key_changes_nothing(&players, takes, scene, id));
        }
    }
    try std.testing.expectEqual(@as(usize, 0), wrong);
}

test "note start: what glides under a sounding note glides on when a second note starts in the block of the change" {
    const Case = struct { id: P, from: f64, to: f64, with: []const Set = &.{} };
    const cases = [_]Case{
        .{ .id = .filter_cutoff, .from = 3000.0, .to = 600.0 },
        .{ .id = .filter_resonance, .from = 0.3, .to = 0.8 },
        .{ .id = .osc1_level, .from = 0.5, .to = 1.0 },
        .{ .id = .osc1_pan, .from = 0.0, .to = 1.0 },
        .{ .id = .sub_level, .from = 0.3, .to = 1.0 },
        .{ .id = .master_volume, .from = 1.0, .to = 0.3 },
        .{ .id = .master_pan, .from = 0.0, .to = 1.0 },
        .{ .id = .eq_band_3_gain, .from = 0.0, .to = 12.0 },
        .{ .id = .fx_distortion_mix, .from = 0.0, .to = 1.0 },
        .{ .id = .fx_phaser_mix, .from = 0.0, .to = 1.0 },
        .{ .id = .fx_formant_mix, .from = 0.0, .to = 1.0 },
        // From above 0: switched on it runs in first, unheard.
        .{ .id = .fx_vocoder_mix, .from = 0.25, .to = 1.0 },
        .{ .id = .fx_chorus_mix, .from = 0.0, .to = 1.0 },
        .{ .id = .fx_delay_mix, .from = 0.0, .to = 1.0, .with = &.{.{ n(.fx_delay_time_l), 3.0 }} },
        .{ .id = .fx_reverb_mix, .from = 0.0, .to = 1.0 },
    };
    const blocks = 8;
    const takes = try std.testing.allocator.create([3]Take);
    defer std.testing.allocator.destroy(takes);
    var wrong: usize = 0;
    for (cases) |case| {
        // The note alone, with the change, with the change and a second note.
        for (takes, 0..) |*take, which| {
            const eng = try test_support.create_test_engine();
            defer test_support.destroy_test_engine(eng);
            const p = Player{ .eng = eng, .way = .same_block };
            p.set(&PLAIN);
            p.set(case.with);
            p.set(&.{.{ n(case.id), case.from }});
            eng.handle_midi_event(&.{ 0x90, 48, 90 });
            for (0..20) |_| p.block(null, 0);
            // The second note swells so slowly, and so softly, that it adds
            // next to nothing here: what is heard of it is the first note's.
            p.set(&.{.{ n(.env_attack), param.spec(.env_attack).max }});
            p.block(null, 0);
            if (which > 0) p.set(&.{.{ n(case.id), case.to }});
            if (which > 1) eng.handle_midi_event(&.{ 0x90, 60, 1 });
            @memset(&take[0], 0.0);
            @memset(&take[1], 0.0);
            for (0..blocks) |i| p.block(take, i);
        }
        const change = apart(&takes[0], &takes[1]).most;
        const second = apart(&takes[1], &takes[2]).most;
        var at_once: f32 = 0.0;
        for (takes[0], takes[2]) |a, b| for (a[0..8], b[0..8]) |x, y| {
            at_once = @max(at_once, @abs(x - y));
        };
        // A glide of 5 ms has gone 4 % of its way after 8 samples, a ramp
        // over a block 6 %; a jump all of it.
        const ok = change > 0.001 and second < 0.1 * change and at_once < 0.1 * change;
        if (!ok) wrong += 1;
        std.debug.print("\n  {s}: the change {d:.5}, in its first 8 samples {d:.5}, with the second note off by {d:.7}{s}\n", .{ @tagName(case.id), change, at_once, second, if (ok) "" else "  WRONG" });
    }
    try std.testing.expectEqual(@as(usize, 0), wrong);
}

test "note start: a layer switched off together with its arpeggiator sounds none of the keys it held" {
    const eng = try test_support.create_test_engine();
    defer test_support.destroy_test_engine(eng);
    test_support.set_layer(eng, 1, .layer_on, 1.0);
    test_support.set_layer(eng, 1, .arp_on, 1.0);
    var out: [2][BLOCK_SIZE]f32 = undefined;
    const keys = [_]u8{ 60, 64, 67 };
    for (0..4) |_| eng.process(&out[0], &out[1], BLOCK_SIZE);
    for (keys) |key| eng.handle_midi_event(&[_]u8{ 0x90, key, 100 });
    for (0..4) |_| eng.process(&out[0], &out[1], BLOCK_SIZE);
    // The arpeggiator plays one of the three.
    try std.testing.expectEqual(@as(usize, 1), keys_down(eng, 1));
    test_support.set_layer(eng, 1, .layer_on, 0.0);
    test_support.set_layer(eng, 1, .arp_on, 0.0);
    eng.handle_midi_event(&[_]u8{ 0x90, 72, 100 });
    try std.testing.expectEqual(@as(usize, 0), keys_down(eng, 1));
    eng.process(&out[0], &out[1], BLOCK_SIZE);
    try std.testing.expectEqual(@as(usize, 0), keys_down(eng, 1));
    // The layer that stayed on holds its four.
    try std.testing.expectEqual(@as(usize, 4), keys_down(eng, 0));
    // Switched on again with the next key: the arpeggiator is off there.
    test_support.set_layer(eng, 1, .layer_on, 1.0);
    eng.process(&out[0], &out[1], BLOCK_SIZE);
    eng.handle_midi_event(&[_]u8{ 0x90, 76, 100 });
    try std.testing.expectEqual(@as(usize, 1), keys_down(eng, 1));
}

test "note start: the keys an arpeggiator held are not struck with the channel and the fine velocity of the new one" {
    const eng = try test_support.create_test_engine();
    defer test_support.destroy_test_engine(eng);
    eng.param_state.set_param(.mpe_on, 1.0);
    eng.param_state.set_param(.arp_on, 1.0);
    var out: [2][BLOCK_SIZE]f32 = undefined;
    for (0..4) |_| eng.process(&out[0], &out[1], BLOCK_SIZE);
    eng.handle_midi_event(&[_]u8{ 0x90, 60, 100 });
    for (0..4) |_| eng.process(&out[0], &out[1], BLOCK_SIZE);
    eng.param_state.set_param(.arp_on, 0.0);
    eng.handle_midi_event(&[_]u8{ 0x92, 64, 30 });
    eng.process(&out[0], &out[1], BLOCK_SIZE);
    const none = @import("../voice_mod.zig").NO_CHANNEL;
    for ([_]u7{ 60, 64 }, [_]u8{ none, 2 }, [_]f32{ 100.0, 30.0 }) |key, channel, velocity| {
        var found: usize = 0;
        for (&eng.voice_pool.hot, &eng.voice_pool.cold, 0..) |*hot, *cold, c| {
            for (0..hot.active.len) |s| {
                const stage = hot.env_stage[s];
                // Struck again, the arpeggiator's own voice of the key fades.
                if (!hot.active[s] or cold.note[s] != key or stage == .release or stage == .choke) continue;
                const of = &eng.voice_mod.voices[c * hot.active.len + s];
                try std.testing.expectEqual(channel, of.channel);
                try std.testing.expectApproxEqAbs(velocity / 127.0, of.vel_raw, 1e-6);
                found += 1;
            }
        }
        try std.testing.expectEqual(@as(usize, 1), found);
    }
}

/// The voices of a layer whose key is down.
fn keys_down(eng: *const Engine, layer: u2) usize {
    var down: usize = 0;
    for (&eng.voice_pool.hot, &eng.voice_pool.cold) |*hot, *cold| {
        for (hot.active, hot.env_stage, cold.layer) |active, stage, of| {
            if (active and of == layer and stage != .release and stage != .choke) down += 1;
        }
    }
    return down;
}
