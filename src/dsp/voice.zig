const std = @import("std");
const build_options = @import("build_options");
const blep = @import("blep.zig");
const noise = @import("osc_sine_noise.zig");
const noise_track = @import("noise_track.zig");

// ── VoicePool AoSoA Layout (WP-006) ─────────────────────────────────
// Array-of-Struct-of-Arrays: 8 Voices pro Chunk (= 1 AVX2 Register).
// Hot/Cold Split: Audio-kritische Daten (Phase, Amplitude, Pan) im L1,
// selten benoetigte Daten (Filter-State f64, Mod-Values) separat.

// ── Constants ─────────────────────────────────────────────────────────

/// The voices of the pool all layers share (`zig build -Dvoices=N`).
pub const MAX_VOICES: usize = build_options.voices;
pub const MAX_UNISON: usize = 16;
pub const MAX_LAYERS: usize = 4;
pub const CHUNK_SIZE: usize = 8;

comptime {
    // Whole chunks; at least a voice for each key, at most one for each key
    // in each layer (more could not be struck at once).
    if (MAX_VOICES % CHUNK_SIZE != 0 or MAX_VOICES < 128 or MAX_VOICES > 128 * MAX_LAYERS)
        @compileError("-Dvoices: a multiple of 8 from 128 to 512");
}
/// Noise streams of a voice with their own colour-filter state.
pub const NOISE_STREAMS: usize = 4;
pub const NOISE_STREAM_OSC1_L: usize = 0;
pub const NOISE_STREAM_OSC1_R: usize = 1;
pub const NOISE_STREAM_OSC2: usize = 2;
pub const NOISE_STREAM_OSC3: usize = 3;
pub const NUM_CHUNKS: usize = MAX_VOICES / CHUNK_SIZE;
/// The index of a voice in the pool, and of a chunk: as wide as the pool asks.
pub const VoiceIndex = std.math.IntFittingRange(0, MAX_VOICES - 1);
pub const ChunkIndex = std.math.IntFittingRange(0, NUM_CHUNKS - 1);
pub const OSC_COUNT: usize = 3;
pub const WARP_SLOT_COUNT: usize = 2;

pub const WarpSlotState = struct {
    phase_mode: u4 = 0,
    wave_mode: u4 = 0,
    amount: f32 = 0.0,
    /// The wave warp of the slot worked out for its amount, once per block
    /// (warp.wave_coeffs).
    wave_gain: f32 = 0.0,
    wave_norm: f32 = 1.0,
};

// ── Enums ─────────────────────────────────────────────────────────────

pub const EnvStage = enum(u8) {
    idle,
    attack,
    decay,
    sustain,
    release,
    /// On its way out within a few milliseconds, whatever its release is:
    /// a voice whose key was struck again, that gives way to a new note, or
    /// that was ended by "all sound off" or a note choke of the host. The
    /// voice manager sets it; the engine runs the fade.
    choke,
};

pub const EngineType = enum(u8) {
    virtual_analog,
    wavetable,
    fm,
    granular,
    spectral,
    physical_modeling,
    phase_distortion,
    formant,
    sample_playback,
    neural,
    genetic,
};

/// SVF sub-mode: which output tap to use when FilterAlgorithm is .svf.
/// Other algorithms (ladder, diode, etc.) ignore this — they have fixed topology.
pub const SvfSubMode = enum(u8) {
    low_pass,
    high_pass,
    band_pass,
    notch,
    peak,
    all_pass,
};

/// Kept as alias for backward compatibility (layer.zig, flatbuf.zig presets).
pub const FilterType = SvfSubMode;

/// Which DSP algorithm to use for voice filtering.
/// Each algorithm has different topology, character, and state requirements.
pub const FilterAlgorithm = enum(u8) {
    svf = 0, // Cytomic ZDF SVF, 7 sub-modes via SvfSubMode (12dB/oct)
    ladder = 1, // Huovilainen Moog, 24dB/oct LP, tanh feedback
    comb = 2, // Delay-line feedback, pitch-proportional delay
    formant = 3, // 5-band parallel SVF BP (vowel A/E/I/O/U)
    phaser = 4, // N-stage allpass (Phaser8), notch-comb sweep
    diode = 5, // TB-303 per-stage tanh, 24dB/oct LP
    k35 = 6, // Korg MS-20, cross-coupled LP/HP, screaming reso
    sallen_key = 7, // Oberheim SEM, warm 12dB/oct, diode-pair NL
};

// ── VoiceHot (L1 Cache-optimiert, Audio-Thread-Daten) ────────────────
// Alle f32 arrays mit CHUNK_SIZE=8 (32 Bytes = 1 AVX2 Register).

pub const VoiceHot = struct {
    phase: [CHUNK_SIZE]f32,
    phase_inc: [CHUNK_SIZE]f32,
    // OSC 2 + OSC 3 phase accumulators (multi-oscillator per voice)
    osc2_phase: [CHUNK_SIZE]f32 = .{0} ** CHUNK_SIZE,
    osc3_phase: [CHUNK_SIZE]f32 = .{0} ** CHUNK_SIZE,
    amplitude: [CHUNK_SIZE]f32,
    pan_l: [CHUNK_SIZE]f32,
    pan_r: [CHUNK_SIZE]f32,
    prev_output: [CHUNK_SIZE]f32,
    env_value: [CHUNK_SIZE]f32,
    env_increment: [CHUNK_SIZE]f32,
    env_sample_count: [CHUNK_SIZE]u32,
    env_stage: [CHUNK_SIZE]EnvStage,
    active: [CHUNK_SIZE]bool,
    // The expressions of a note (CLAP note expressions, MPE) are kept with
    // its other values of its own in engine/voice_mod.zig (#541).
};

// ── VoiceCold (selten gelesen, f64 Filter-State + Metadata) ──────────

pub const VoiceCold = struct {
    // Filter 1: flat state array — 16 f64 slots per voice.
    // SVF uses [0..1], Ladder/Diode [0..3], Formant [0..9], Phaser8 [0..15].
    // Comb/Formant use preallocated pools in Engine (too large for inline).
    flt_state: [CHUNK_SIZE][16]f64,
    // Filter 2 (always SVF, serial): 4 f64 slots per voice (z1, z2, spare, spare).
    flt2_state: [CHUNK_SIZE][4]f64,
    // Metadata
    layer: [CHUNK_SIZE]u8,
    engine_type: [CHUNK_SIZE]EngineType,
    filter_algo: [CHUNK_SIZE]FilterAlgorithm,
    note: [CHUNK_SIZE]u8,
    velocity: [CHUNK_SIZE]u8,
    note_id: [CHUNK_SIZE]i32,
    age: [CHUNK_SIZE]u32,
    unison_count: [CHUNK_SIZE]u8,
    // OSC2/3 BLEP states (WP-176: 3-oscillator voice loop)
    blep_state2: [CHUNK_SIZE]blep.BlepState = [_]blep.BlepState{blep.BlepState{}} ** CHUNK_SIZE,
    blep_state3: [CHUNK_SIZE]blep.BlepState = [_]blep.BlepState{blep.BlepState{}} ** CHUNK_SIZE,
    // Sync enable per slave oscillator (WP-176: Hard Sync integration)
    sync2_enabled: [CHUNK_SIZE]bool = [_]bool{false} ** CHUNK_SIZE,
    sync3_enabled: [CHUNK_SIZE]bool = [_]bool{false} ** CHUNK_SIZE,
    // Per-voice warp state: 3 oscillators × 2 slots (WP-189)
    warp_slots: [CHUNK_SIZE][OSC_COUNT][WARP_SLOT_COUNT]WarpSlotState = std.mem.zeroes([CHUNK_SIZE][OSC_COUNT][WARP_SLOT_COUNT]WarpSlotState),
    // Previous OSC1 output for cross-mod PM delay (WP-176/179)
    prev_osc1_out: [CHUNK_SIZE]f32 = [_]f32{0.0} ** CHUNK_SIZE,
    // DC blocker state for RM/AM/ring-mod sidebands. These paths can create a
    // real low-frequency bias even when the source oscillators are nominally
    // centered, so keep a dedicated AC-coupling stage per voice and mod branch.
    xmod_dc_x2: [CHUNK_SIZE]f32 = [_]f32{0.0} ** CHUNK_SIZE,
    xmod_dc_y2: [CHUNK_SIZE]f32 = [_]f32{0.0} ** CHUNK_SIZE,
    xmod_dc_x3: [CHUNK_SIZE]f32 = [_]f32{0.0} ** CHUNK_SIZE,
    xmod_dc_y3: [CHUNK_SIZE]f32 = [_]f32{0.0} ** CHUNK_SIZE,
    /// The same for the right channel of a unison; the left one takes the
    /// above, both with the level and the place in it.
    xmod_dc_x2_r: [CHUNK_SIZE]f32 = [_]f32{0.0} ** CHUNK_SIZE,
    xmod_dc_y2_r: [CHUNK_SIZE]f32 = [_]f32{0.0} ** CHUNK_SIZE,
    xmod_dc_x3_r: [CHUNK_SIZE]f32 = [_]f32{0.0} ** CHUNK_SIZE,
    xmod_dc_y3_r: [CHUNK_SIZE]f32 = [_]f32{0.0} ** CHUNK_SIZE,
    /// Whether those of oscillator 2 and of 3 are two sides now.
    xmod_dc_sides: [CHUNK_SIZE][2]bool = [_][2]bool{.{ false, false }} ** CHUNK_SIZE,
    // Final per-voice AC-coupling guard for asymmetric oscillator mixes.
    // Kept inside the voice path so O25 stress patches can be cleaned up
    // without changing the global master/filter behavior.
    mix_dc_x_l: [CHUNK_SIZE]f32 = [_]f32{0.0} ** CHUNK_SIZE,
    mix_dc_y_l: [CHUNK_SIZE]f32 = [_]f32{0.0} ** CHUNK_SIZE,
    mix_dc_x_r: [CHUNK_SIZE]f32 = [_]f32{0.0} ** CHUNK_SIZE,
    mix_dc_y_r: [CHUNK_SIZE]f32 = [_]f32{0.0} ** CHUNK_SIZE,
    // Cross-mod state (WP-179)
    xmod2_mode: [CHUNK_SIZE]u8 = [_]u8{0} ** CHUNK_SIZE,
    xmod2_amount: [CHUNK_SIZE]f32 = [_]f32{0.0} ** CHUNK_SIZE,
    xmod3_mode: [CHUNK_SIZE]u8 = [_]u8{0} ** CHUNK_SIZE,
    xmod3_amount: [CHUNK_SIZE]f32 = [_]f32{0.0} ** CHUNK_SIZE,
    // Stereo filter state for unison R channel (WP-182)
    flt_state_r: [CHUNK_SIZE][16]f64 = [_][16]f64{[_]f64{0.0} ** 16} ** CHUNK_SIZE,
    flt2_state_r: [CHUNK_SIZE][4]f64 = [_][4]f64{[_]f64{0.0} ** 4} ** CHUNK_SIZE,
    // Unison subvoice phase accumulators (WP-182)
    uni_phases1: [CHUNK_SIZE][MAX_UNISON]f32 = [_][MAX_UNISON]f32{[_]f32{0.0} ** MAX_UNISON} ** CHUNK_SIZE,
    uni_phases2: [CHUNK_SIZE][MAX_UNISON]f32 = [_][MAX_UNISON]f32{[_]f32{0.0} ** MAX_UNISON} ** CHUNK_SIZE,
    uni_phases3: [CHUNK_SIZE][MAX_UNISON]f32 = [_][MAX_UNISON]f32{[_]f32{0.0} ** MAX_UNISON} ** CHUNK_SIZE,
    /// What each phase has no room for, the lower bits of a whole number
    /// (dsp/turns.zig): by oscillator, the voice in the middle first. A
    /// unison read block by block keeps it; whoever else writes a phase leaves
    /// 0 here, and so does the start of a note.
    phase_rest: [CHUNK_SIZE][OSC_COUNT][MAX_UNISON]u8 = std.mem.zeroes([CHUNK_SIZE][OSC_COUNT][MAX_UNISON]u8),
    // Sub-oscillator phase (WP-186)
    sub_phase: [CHUNK_SIZE]f32 = [_]f32{0.0} ** CHUNK_SIZE,
    // Colored noise filter state (WP-186)
    /// One filter state per noise stream (see NOISE_STREAM_*). Left and right
    /// of the stereo noise and the noise on OSC2/OSC3 used to share one
    /// state: the channels were not independent in the low range and the
    /// state jumped at every block boundary.
    pink_state: [CHUNK_SIZE][NOISE_STREAMS]noise.PinkState = [_][NOISE_STREAMS]noise.PinkState{[_]noise.PinkState{.{}} ** NOISE_STREAMS} ** CHUNK_SIZE,
    brown_state: [CHUNK_SIZE][NOISE_STREAMS]noise.BrownState = [_][NOISE_STREAMS]noise.BrownState{[_]noise.BrownState{.{}} ** NOISE_STREAMS} ** CHUNK_SIZE,
    // Stereo noise: second PRNG seed for decorrelated R channel (WP-186)
    noise_phase_r: [CHUNK_SIZE]f32 = [_]f32{0.0} ** CHUNK_SIZE,
    /// The low-pass of each noise stream that follows the key (noise_keytrack, #540).
    noise_track: [CHUNK_SIZE]noise_track.Voice(NOISE_STREAMS) = [_]noise_track.Voice(NOISE_STREAMS){.{}} ** CHUNK_SIZE,
    // The minimum-phase steps of a naive saw or square slave under hard
    // sync, OSC2 and OSC3 (#530). Last: the voice loop is sensitive to
    // where the fields it reads every sample lie.
    sync_blep2: [CHUNK_SIZE]blep.SyncBlep = [_]blep.SyncBlep{.{}} ** CHUNK_SIZE,
    sync_blep3: [CHUNK_SIZE]blep.SyncBlep = [_]blep.SyncBlep{.{}} ** CHUNK_SIZE,
    /// The channel a host's note came on (-1: not known).
    host_channel: [CHUNK_SIZE]i16,

    /// Whether a host that gives `key` (null: any), `note_id` and `channel`
    /// (each below 0: any) names the voice in slot `s`. CLAP: every field
    /// given has to fit. Where the voice knows no id or no channel of its
    /// own, its key decides; without a key given, such a voice is not named.
    pub fn is_named(self: *const VoiceCold, s: usize, key: ?u7, note_id: i32, channel: i16) bool {
        if (key) |k| {
            if (self.note[s] != k) return false;
        }
        return field_fits(note_id, self.note_id[s], key != null) and field_fits(channel, self.host_channel[s], key != null);
    }

    fn field_fits(given: i32, own: i32, by_key: bool) bool {
        return given < 0 or given == own or (own < 0 and by_key);
    }
};

// ── VoiceLoc ──────────────────────────────────────────────────────────

pub const VoiceLoc = struct {
    chunk: ChunkIndex,
    slot: u3,
};

/// Numbers without a pattern out of a counter (splitmix32).
const SplitMix32 = struct {
    state: u32,

    /// In [0, 1).
    fn phase(self: *SplitMix32) f32 {
        self.state +%= 0x9E3779B9;
        var x = self.state;
        x = (x ^ (x >> 16)) *% 0x21F0AAAD;
        x = (x ^ (x >> 15)) *% 0x735A2D97;
        x ^= x >> 15;
        // 24 bits: a whole number of them fits, 1.0 cannot come out.
        return @as(f32, @floatFromInt(x >> 8)) / @as(f32, 1 << 24);
    }
};

// ── VoicePool ─────────────────────────────────────────────────────────

pub const VoicePool = struct {
    hot: [NUM_CHUNKS]VoiceHot,
    cold: [NUM_CHUNKS]VoiceCold,

    /// In-place initialization — sets all voices to inactive/idle.
    /// Must be called via pointer (VoicePool is too large for by-value return).
    pub fn init(self: *VoicePool) void {
        for (&self.hot) |*chunk| {
            chunk.* = std.mem.zeroes(VoiceHot);
        }
        for (&self.cold) |*chunk| {
            chunk.* = std.mem.zeroes(VoiceCold);
        }
    }

    /// Voice `i`'s oscillators, their side voices and the sub, each at a
    /// place of its own in the cycle and the same at every start. An
    /// oscillator in FREE mode begins its first note there: oscillators
    /// that run free stand anywhere. They all stood at 0, and the first
    /// chord after a start had every voice and side voice in phase: eight
    /// notes of a supersaw peaked 5.4 dB over the same chord in RND mode.
    pub fn spread_phases(self: *VoicePool, i: usize) void {
        const hot = &self.hot[i / CHUNK_SIZE];
        const cold = &self.cold[i / CHUNK_SIZE];
        const s = i % CHUNK_SIZE;
        var draw = SplitMix32{ .state = @truncate(i *% 0x9E3779B1) };
        hot.phase[s] = draw.phase();
        hot.osc2_phase[s] = draw.phase();
        hot.osc3_phase[s] = draw.phase();
        cold.sub_phase[s] = draw.phase();
        for ([_]*[MAX_UNISON]f32{ &cold.uni_phases1[s], &cold.uni_phases2[s], &cold.uni_phases3[s] }, [_]f32{ hot.phase[s], hot.osc2_phase[s], hot.osc3_phase[s] }) |sides, center| {
            for (sides) |*x| x.* = draw.phase();
            sides[0] = center;
        }
    }

    /// Maps a linear voice index to its chunk and slot.
    pub inline fn voice_loc(voice_idx: VoiceIndex) VoiceLoc {
        return .{
            .chunk = @intCast(voice_idx >> 3),
            .slot = @intCast(voice_idx & 7),
        };
    }

    /// Returns the first inactive voice, or null if all voices are active.
    pub fn find_free_voice(self: *const VoicePool) ?VoiceIndex {
        // By pointer: capturing by value copies every chunk.
        for (&self.hot, 0..) |*chunk, ci| {
            for (chunk.active, 0..) |active, si| {
                if (!active) {
                    return @intCast(ci * CHUNK_SIZE + si);
                }
            }
        }
        return null;
    }

    /// The voice to take when none is free: the quietest of those that are
    /// on their way out (fading out, or in their release), else the oldest.
    /// Taking a voice ends it from one sample to the next: the less of it
    /// there is at that moment (its envelope times its velocity), the less
    /// of that is heard. Of two that are equally quiet, the one that is
    /// fading goes: it would be gone in a few milliseconds anyway.
    /// Precondition: at least one voice must be active.
    pub fn steal_quietest(self: *const VoicePool) VoiceIndex {
        var best: ?VoiceIndex = null;
        var best_stage: EnvStage = .idle;
        var best_level: f32 = 0.0;
        for (&self.hot, 0..) |*chunk, ci| {
            for (0..CHUNK_SIZE) |si| {
                if (!chunk.active[si]) continue;
                const stage = chunk.env_stage[si];
                if (stage != .choke and stage != .release) continue;
                const level = chunk.env_value[si] * chunk.amplitude[si];
                const better = best == null or level < best_level or
                    (level == best_level and stage == .choke and best_stage != .choke);
                if (better) {
                    best = @intCast(ci * CHUNK_SIZE + si);
                    best_stage = stage;
                    best_level = level;
                }
            }
        }
        return best orelse self.steal_oldest();
    }

    /// Returns the index of the oldest active voice (highest age).
    /// For voice stealing when all voices are in use.
    /// Precondition: at least one voice must be active.
    pub fn steal_oldest(self: *const VoicePool) VoiceIndex {
        var oldest_age: u32 = 0;
        var oldest_idx: VoiceIndex = 0;
        var found: bool = false;
        // By pointer: capturing by value copies every chunk (measured 7.5 us per lookup of this kind).
        for (&self.hot, &self.cold, 0..) |*hot_chunk, *cold_chunk, ci| {
            for (0..CHUNK_SIZE) |si| {
                if (hot_chunk.active[si]) {
                    if (!found or cold_chunk.age[si] > oldest_age) {
                        oldest_age = cold_chunk.age[si];
                        oldest_idx = @intCast(ci * CHUNK_SIZE + si);
                        found = true;
                    }
                }
            }
        }
        return oldest_idx;
    }
};

// ── Tests ─────────────────────────────────────────────────────────────

test "init sets all voices inactive and idle" {
    var pool: VoicePool = undefined;
    pool.init();
    try std.testing.expectEqual(false, pool.hot[0].active[0]);
    for (pool.hot) |chunk| {
        for (chunk.active) |a| {
            try std.testing.expectEqual(false, a);
        }
        for (chunk.env_stage) |s| {
            try std.testing.expectEqual(EnvStage.idle, s);
        }
    }
}

test "find_free_voice returns 0 on empty pool" {
    var pool: VoicePool = undefined;
    pool.init();
    try std.testing.expectEqual(@as(?VoiceIndex, 0), pool.find_free_voice());
}

test "find_free_voice returns null when all active" {
    var pool: VoicePool = undefined;
    pool.init();
    for (&pool.hot) |*chunk| {
        for (&chunk.active) |*a| {
            a.* = true;
        }
    }
    try std.testing.expectEqual(@as(?VoiceIndex, null), pool.find_free_voice());
}

test "find_free_voice skips active voices" {
    var pool: VoicePool = undefined;
    pool.init();
    pool.hot[0].active[0] = true;
    pool.hot[0].active[1] = true;
    pool.hot[0].active[2] = true;
    try std.testing.expectEqual(@as(?VoiceIndex, 3), pool.find_free_voice());
}

test "steal_oldest returns oldest active voice" {
    var pool: VoicePool = undefined;
    pool.init();
    pool.hot[0].active[0] = true;
    pool.cold[0].age[0] = 10;
    pool.hot[0].active[3] = true;
    pool.cold[0].age[3] = 50;
    pool.hot[1].active[2] = true;
    pool.cold[1].age[2] = 30;
    try std.testing.expectEqual(@as(VoiceIndex, 3), pool.steal_oldest());
}

test "steal_oldest across chunks" {
    var pool: VoicePool = undefined;
    pool.init();
    pool.hot[0].active[0] = true;
    pool.cold[0].age[0] = 100;
    pool.hot[7].active[7] = true;
    pool.cold[7].age[7] = 200;
    try std.testing.expectEqual(@as(VoiceIndex, 63), pool.steal_oldest());
}

test "voice_loc(9) is chunk 1, slot 1" {
    const loc = VoicePool.voice_loc(9);
    try std.testing.expectEqual(@as(u4, 1), loc.chunk);
    try std.testing.expectEqual(@as(u4, 1), loc.slot);
}

test "voice_loc(0) is chunk 0, slot 0" {
    const loc = VoicePool.voice_loc(0);
    try std.testing.expectEqual(@as(u4, 0), loc.chunk);
    try std.testing.expectEqual(@as(u4, 0), loc.slot);
}

test "voice_loc(63) is chunk 7, slot 7" {
    const loc = VoicePool.voice_loc(63);
    try std.testing.expectEqual(@as(u4, 7), loc.chunk);
    try std.testing.expectEqual(@as(u4, 7), loc.slot);
}

test "EngineType has 11 variants" {
    const fields = @typeInfo(EngineType).@"enum".fields;
    try std.testing.expectEqual(@as(usize, 11), fields.len);
}

test "SvfSubMode has 6 variants" {
    const fields = @typeInfo(SvfSubMode).@"enum".fields;
    try std.testing.expectEqual(@as(usize, 6), fields.len);
}

test "FilterAlgorithm has 8 variants" {
    const fields = @typeInfo(FilterAlgorithm).@"enum".fields;
    try std.testing.expectEqual(@as(usize, 8), fields.len);
}

test "VoiceCold flt_state is 16 f64 per voice" {
    try std.testing.expectEqual(@as(usize, 16), @typeInfo(@TypeOf(@as(VoiceCold, undefined).flt_state[0])).array.len);
}
