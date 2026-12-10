//! The pitch of the audio input (#535): two sources of the modulation
//! matrix and a layer that plays what comes in.
//!
//! What comes in is the engine's modulator input (audio_in.zig: a sound
//! file, the plugin's sidechain, the standalone's `--modulator-input`).
//! dsp/pitch_follower.zig finds its pitch; from it
//!   - source 23, IN PITCH: the pitch as the matrix's NOTE has it
//!     ((MIDI note - 60) / 60), held where nothing is voiced;
//!   - source 24, IN CONF: how sure the follower is (0 where nothing is
//!     voiced);
//!   - `input_play` of a layer: the layer plays one note that follows the
//!     input. A note starts where a pitch comes in above the layer's gate
//!     (`input_gate`, dBFS), on the key nearest to it, with a velocity from
//!     the level; within the note its voices follow the pitch without steps
//!     through their tuning expression (the expression a host's note
//!     expression or MPE moves), so a slide or a vibrato stays one note.
//!     Only a pitch that stays more than three quarters of a semitone away
//!     from the key for 40 ms is a new note: struck before the old one is
//!     let go, so that in mono and legato the layer's voice moves there and
//!     in poly a new voice begins. The note ends where the pitch goes.
//!
//! Where no slot of the matrix reads 23 or 24 and no layer plays the input,
//! nothing of this runs: a look at the layers' slots each block.
//!
//! The engine's part: a field, `run` once a block after the input is taken,
//! and the two values into its sources.

const std = @import("std");
const param = @import("param.zig");
const engine_zig = @import("engine.zig");
const voice = @import("../dsp/voice.zig");
const voice_mod = @import("voice_mod.zig");
const pf = @import("../dsp/pitch_follower.zig");

const Engine = engine_zig.Engine;
const LAYERS = param.LAYER_COUNT;

/// The note ids of the notes played from the input: two for each layer,
/// taken in turn, so that the old note is let go by its own id when a new
/// one is struck on its way.
pub const NOTE_ID_BASE: i32 = 0x4950_0000;

/// More than this away from the key (semitones), for REKEY_S, is a new note.
const REKEY_SEMITONES: f32 = 0.75;
const REKEY_S: f32 = 0.04;
/// The sources move halfway to where the follower is each block (it
/// finds a new value every two blocks at 48 kHz): no step of a whole hop.
const SOURCE_STEP: f32 = 0.5;

const Play = struct {
    /// The key that sounds, and the id of its note.
    key: ?u7 = null,
    id: i32 = 0,
    /// Seconds the pitch has been away from the key.
    away_s: f32 = 0.0,
};

pub const InputPitch = struct {
    follower: pf.PitchFollower = .{},
    /// The value of source 23 and of source 24.
    pitch: f32 = 0.0,
    confidence: f32 = 0.0,
    play: [LAYERS]Play = [_]Play{.{}} ** LAYERS,
    /// Blocks the follower has heard (it runs only where it is used).
    blocks_heard: u64 = 0,
    /// What the follower found last, and whether it ran last block.
    last: pf.PitchResult = .{},
    running: bool = false,
    /// For the UI (ws_input_pitch.zig), written each block while it runs:
    /// the pitch heard (Hz, 0 where none), how sure, the level (all f32
    /// bits), and whether it runs. Zero bytes: nothing.
    shown_hz: std.atomic.Value(u32) = .init(0),
    shown_confidence: std.atomic.Value(u32) = .init(0),
    shown_level: std.atomic.Value(u32) = .init(0),
    shown_running: std.atomic.Value(bool) = .init(false),

    /// The block's work, after the input of the block is taken.
    pub fn run(self: *InputPitch, eng: *Engine, frames: usize) void {
        const sources = uses_sources(eng);
        var plays = false;
        for (&eng.parts) |*part| {
            if (part.params_local.values[@intFromEnum(param.ParamID.input_play)] >= 0.5) plays = true;
        }
        if (!sources and !plays) {
            if (self.running) self.stop(eng);
            return;
        }
        self.running = true;
        // No input: as silence (the notes end, the pitch is held).
        const heard: pf.PitchResult = if (eng.modulator()) |m| blk: {
            self.blocks_heard += 1;
            break :blk self.follower.process_block(m[0..frames], eng.sample_rate);
        } else .{};
        self.last = heard;
        self.shown_hz.store(@bitCast(if (heard.voiced) heard.freq else 0.0), .release);
        self.shown_confidence.store(@bitCast(heard.confidence), .release);
        self.shown_level.store(@bitCast(heard.level), .release);
        self.shown_running.store(true, .release);

        if (heard.voiced and heard.freq > 0.0) {
            const target = std.math.clamp((midi_of(heard.freq) - 60.0) / 60.0, -1.0, 1.0);
            self.pitch += (target - self.pitch) * SOURCE_STEP;
        }
        const sure: f32 = if (heard.voiced) heard.confidence else 0.0;
        self.confidence += (sure - self.confidence) * SOURCE_STEP;

        const dt = @as(f32, @floatFromInt(frames)) / eng.sample_rate;
        for (&eng.parts, 0..) |*part, p| {
            const on = part.params_local.values[@intFromEnum(param.ParamID.input_play)] >= 0.5;
            const gate: f32 = @floatCast(part.params_local.values[@intFromEnum(param.ParamID.input_gate)]);
            self.play_layer(eng, p, on, gate, heard, dt);
        }
    }

    /// Nothing uses it any more: its notes end, it forgets what it heard.
    fn stop(self: *InputPitch, eng: *Engine) void {
        for (0..LAYERS) |p| self.release(eng, p);
        self.* = .{};
        self.shown_running.store(false, .release);
    }

    fn play_layer(self: *InputPitch, eng: *Engine, p: usize, on: bool, gate_db: f32, heard: pf.PitchResult, dt: f32) void {
        const pl = &self.play[p];
        // Its voice was taken (all notes off, a reset, stolen): as let go.
        if (pl.key != null and !self.sounds(eng, p)) pl.* = .{ .id = pl.id };
        const level_db = 20.0 * std.math.log10(@max(heard.level, 1e-9));
        const sounding = on and heard.voiced and heard.freq > 0.0 and level_db > gate_db;
        if (!sounding) {
            self.release(eng, p);
            return;
        }
        const m = midi_of(heard.freq);
        if (pl.key) |key| {
            const away = m - @as(f32, @floatFromInt(key));
            pl.away_s = if (@abs(away) > REKEY_SEMITONES) pl.away_s + dt else 0.0;
            if (pl.away_s >= REKEY_S) {
                const old_key = key;
                const old_id = pl.id;
                self.strike(eng, p, m, level_db, gate_db);
                eng.part_note(&eng.parts[p], false, old_key, 0, old_id);
            }
        } else {
            self.strike(eng, p, m, level_db, gate_db);
        }
        self.bend(eng, p, m);
    }

    /// A new note on the key nearest to `m`.
    fn strike(self: *InputPitch, eng: *Engine, p: usize, m: f32, level_db: f32, gate_db: f32) void {
        const pl = &self.play[p];
        const key: u7 = @intFromFloat(std.math.clamp(@round(m), 0.0, 127.0));
        const id = NOTE_ID_BASE + @as(i32, @intCast(2 * p)) + @intFromBool(pl.id == NOTE_ID_BASE + @as(i32, @intCast(2 * p)));
        eng.part_note(&eng.parts[p], true, key, velocity_of(level_db, gate_db), id);
        pl.* = .{ .key = key, .id = id };
    }

    fn release(self: *InputPitch, eng: *Engine, p: usize) void {
        const pl = &self.play[p];
        if (pl.key) |key| eng.part_note(&eng.parts[p], false, key, 0, pl.id);
        pl.key = null;
        pl.away_s = 0.0;
    }

    /// The voices of the layer's note: their tuning expression the way
    /// from their key to the pitch heard.
    fn bend(self: *InputPitch, eng: *Engine, p: usize, m: f32) void {
        const id = self.play[p].id;
        const pool = &eng.voice_pool;
        for (0..pool.hot.len) |c| for (0..voice.CHUNK_SIZE) |s| {
            if (!pool.hot[c].active[s] or pool.cold[c].note_id[s] != id or pool.cold[c].layer[s] != p) continue;
            const semis = m - @as(f32, @floatFromInt(pool.cold[c].note[s]));
            eng.voice_mod.set_expression_value(c * voice.CHUNK_SIZE + s, .tuning, std.math.clamp(semis, -120.0, 120.0));
        };
    }

    /// Whether a voice of the layer still plays its note.
    fn sounds(self: *const InputPitch, eng: *const Engine, p: usize) bool {
        const id = self.play[p].id;
        const pool = &eng.voice_pool;
        for (0..pool.hot.len) |c| for (0..voice.CHUNK_SIZE) |s| {
            if (pool.hot[c].active[s] and pool.cold[c].note_id[s] == id and pool.cold[c].layer[s] == p and
                pool.hot[c].env_stage[s] != .release and pool.hot[c].env_stage[s] != .choke) return true;
        };
        return false;
    }
};

/// What the UI is shown (ws_input_pitch.zig).
pub const Shown = struct { running: bool, hz: f32, confidence: f32, level: f32 };

pub fn shown(self: *const InputPitch) Shown {
    return .{
        .running = self.shown_running.load(.acquire),
        .hz = @bitCast(self.shown_hz.load(.acquire)),
        .confidence = @bitCast(self.shown_confidence.load(.acquire)),
        .level = @bitCast(self.shown_level.load(.acquire)),
    };
}

/// Whether a slot of a layer's matrix reads source 23 or 24 (as the engine reads its number).
fn uses_sources(eng: *const Engine) bool {
    const last: f32 = @floatFromInt(voice_mod.SOURCE_LAST);
    for (&eng.parts) |*part| {
        const v = &part.params_local.values;
        for (0..param.MOD_MATRIX_SLOT_COUNT) |slot| {
            const base = param.MOD_MATRIX_BASE + slot * param.MOD_MATRIX_SLOT_STRIDE;
            const amount: f32 = @floatCast(v[base + 2]);
            if (!(@abs(amount) > 0.001)) continue;
            const raw: f32 = @floatCast(v[base]);
            if (raw != raw) continue;
            const src: u16 = @intFromFloat(@max(0.0, @min(last, raw)));
            if (src == voice_mod.SRC_IN_PITCH or src == voice_mod.SRC_IN_CONF) return true;
        }
    }
    return false;
}

fn midi_of(hz: f32) f32 {
    return 69.0 + 12.0 * std.math.log2(hz / 440.0);
}

/// From the gate (velocity 40) to 40 dB above it (127).
fn velocity_of(level_db: f32, gate_db: f32) u7 {
    const v = 40.0 + (level_db - gate_db) * (87.0 / 40.0);
    return @intFromFloat(std.math.clamp(@round(v), 1.0, 127.0));
}

test "input pitch: velocity from the level above the gate" {
    try std.testing.expectEqual(@as(u7, 40), velocity_of(-45.0, -45.0));
    try std.testing.expectEqual(@as(u7, 127), velocity_of(-5.0, -45.0));
    try std.testing.expectEqual(@as(u7, 127), velocity_of(0.0, -45.0));
    try std.testing.expectApproxEqAbs(@as(f32, 69.0), midi_of(440.0), 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 57.0), midi_of(220.0), 1e-4);
}
