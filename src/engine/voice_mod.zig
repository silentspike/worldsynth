const std = @import("std");
const voice = @import("../dsp/voice.zig");
const mod_envelope = @import("../dsp/mod_envelope.zig");
const env_key_follow = @import("env_key_follow.zig");
const filter_track = @import("../dsp/filter_track.zig");
const filter = @import("../dsp/filter.zig");
const ladder = @import("../dsp/ladder.zig");
const envelope = @import("../dsp/envelope.zig");
const fast_math = @import("../dsp/utilities/fast_math.zig");
const glide = @import("../dsp/utilities/glide.zig");
const param = @import("param.zig");
const microtuning = @import("microtuning.zig");
const vm = @import("../dsp/voice_manager.zig");
const mseg = @import("../dsp/mseg.zig");

// ── What a voice has of its own (#541) ───────────────────────────────
// The part (a layer) works out its modulation once a block for all its
// voices: the LFOs, the macros, the wheels. What belongs to one note is
// here, worked out for each voice and each sample:
//
//  - its velocity, bent by the velocity curve, as the level of the voice
//    and as a source of the matrix (it used to be the last note's velocity
//    for every voice of the layer);
//  - a filter envelope and a modulation envelope (dsp/mod_envelope.zig);
//  - its pressure (poly aftertouch, an MPE channel's pressure, a host's
//    note expression; the channel's pressure is the floor, MPE v1.1
//    appendix D), its slide (MPE controller 74, a host's brightness), its
//    key and a random number of its own, as sources of the matrix;
//  - its glide from the note before, and its own bend (an MPE channel's
//    pitch bend, a host's tuning), its own vibrato, volume and place (the
//    host's);
//  - the routes of the matrix from these sources to cutoff, resonance,
//    pitch, level and place.
//
// From that a voice gets, for the block: the step of its phase at the end
// and how its pitch moves within (its own pitch ramp), the cutoff, the
// coefficients and the gain of its filter sample by sample
// (dsp/filter_track.zig), its level and its place. A voice with nothing of
// its own costs a comparison: the engine then does what it always did.

pub const BLOCK: usize = filter_track.BLOCK;
const MAX = voice.MAX_VOICES;

// The sources of the matrix that are the voice's own (engine.zig lists all).
pub const SRC_VELOCITY: u16 = 4;
pub const SRC_PRESSURE: u16 = 5;
pub const SRC_MOD_ENV: u16 = 15;
pub const SRC_SLIDE: u16 = 16;
pub const SRC_NOTE: u16 = 17;
pub const SRC_RANDOM: u16 = 18;
/// MSEG 1 to 4 (#540): a voice's own when started by its note, the part's otherwise.
pub const SRC_MSEG_FIRST: u16 = 19;
/// The last of the voices' own sources.
pub const VOICE_SOURCE_LAST: u16 = SRC_MSEG_FIRST + mseg.COUNT - 1;
/// The pitch and the confidence found in the audio input (#535,
/// engine/input_pitch.zig): the part's, not a voice's.
pub const SRC_IN_PITCH: u16 = VOICE_SOURCE_LAST + 1;
pub const SRC_IN_CONF: u16 = VOICE_SOURCE_LAST + 2;
/// The last source of the matrix: what a slot's number is held to.
pub const SOURCE_LAST: u16 = SRC_IN_CONF;

pub const TGT_CUTOFF: u16 = 0;
pub const TGT_RESO: u16 = 1;
pub const TGT_PITCH: u16 = 2;
pub const TGT_LEVEL: u16 = 3;
pub const TGT_PAN: u16 = 4;
pub const TGT_MORPH: u16 = 6;

/// A source that has a value for each voice.
pub fn is_voice_source(src: u16) bool {
    return src == SRC_VELOCITY or src == SRC_PRESSURE or (src >= SRC_MOD_ENV and src <= VOICE_SOURCE_LAST);
}

/// A route worked out for each voice here (the frame of the wavetable is
/// the part's: it takes the values of the note struck last, part_value).
pub fn per_voice(src: u16, tgt: u16) bool {
    return is_voice_source(src) and (tgt <= TGT_PAN or tgt == TGT_MORPH);
}

pub const NO_CHANNEL: u8 = 0xFF;

/// The expressions glide in steps of this many samples, in straight lines between.
const CTRL: usize = 16;
/// Pressure and slide: a 7-bit controller in steps of 38 cents of a 4-octave
/// route become 0.3 cents a sample (model m4), 90 % after about 10 ms.
pub const PRESSURE_TAU_S: f32 = 0.0025;
/// The parameters of each MSEG, from mseg1_trigger on (param.zig).
const MSEG_PARAMS: usize = @intFromEnum(param.ParamID.mseg2_trigger) - @intFromEnum(param.ParamID.mseg1_trigger);
comptime {
    if (@intFromEnum(param.ParamID.mseg1_phase) - @intFromEnum(param.ParamID.mseg1_trigger) != 6 or
        @intFromEnum(param.ParamID.mseg4_trigger) - @intFromEnum(param.ParamID.mseg1_trigger) != 3 * MSEG_PARAMS)
        @compileError("the MSEG parameters are seven in a row each, from mseg1_trigger");
}
/// Bend, volume and place: 14 bits or a host's double, quick.
pub const BEND_TAU_S: f32 = 0.001;
/// A host's vibrato: CLAP gives a depth of 0 to 1 and leaves the rest to the
/// synth. The rate is in the middle of what singers and strings play (5 to
/// 6 Hz), the full depth a semitone to either side.
pub const VIBRATO_HZ: f32 = 5.5;
pub const VIBRATO_OCT: f32 = 1.0 / 12.0;
/// A mono voice that takes a new velocity gets there in this time.
const AMP_GLIDE_S: f32 = 0.005;
/// What a route of the pitch is in octaves for an amount of 1 (200 cents, as the part's).
const PITCH_PER_AMOUNT: f32 = 200.0 / 1200.0;

/// A value of a note that moves (a controller, an expression), glided.
const Expr = struct {
    target: f32 = 0.0,
    g: glide.TwoPole(f32) = .{},

    fn put(self: *Expr, v: f32) void {
        self.target = v;
        self.g.put(v);
    }

    fn at_rest(self: *const Expr) bool {
        return self.g.is_at(self.target);
    }

    fn now(self: *const Expr) f32 {
        return self.g.now;
    }

    /// The next out.len values: a step of the glide every CTRL samples,
    /// straight lines between. `alpha` is for a step of CTRL samples.
    fn run(self: *Expr, alpha: f32, tau_samples: f32, out: []f32) void {
        var prev = self.g.now;
        var i: usize = 0;
        while (i < out.len) {
            const m = @min(CTRL, out.len - i);
            const a = if (m == CTRL) alpha else 1.0 - @exp(-@as(f32, @floatFromInt(m)) / tau_samples);
            const next = self.g.step(self.target, a);
            const step = (next - prev) / @as(f32, @floatFromInt(m));
            for (out[i .. i + m], 1..) |*o, j| o.* = prev + step * @as(f32, @floatFromInt(j));
            prev = next;
            i += m;
        }
    }

    /// As run, without the values.
    fn skip(self: *Expr, alpha: f32, tau_samples: f32, n: usize) void {
        var i: usize = 0;
        while (i < n and !self.at_rest()) {
            const m = @min(CTRL, n - i);
            const a = if (m == CTRL) alpha else 1.0 - @exp(-@as(f32, @floatFromInt(m)) / tau_samples);
            _ = self.g.step(self.target, a);
            i += m;
        }
    }
};

/// What a note brings when it is given a voice (from the event that started it).
pub const NoteInfo = struct {
    /// Set by `assign`. The engine's memory comes zeroed: a voice started
    /// without (straight through the voice manager) takes the defaults.
    assigned: bool = true,
    /// The velocity to its full resolution, 0 to 1; zero or below: velocity / 127.
    velocity: f32 = -1.0,
    /// The pitch to glide from, in semitones (a MIDI key and its bend); null: none.
    glide_from: ?f32 = null,
    /// The glide's time of the note's own (a slide of the sequencer); 0: the layer's.
    glide_s: f32 = 0.0,
    /// The MPE member channel the note is on.
    channel: u8 = NO_CHANNEL,
    /// What the channel holds when the note starts (MPE sends it before the note).
    bend_st: f32 = 0.0,
    pressure: f32 = 0.0,
    slide: f32 = 0.5,
};

/// A mono voice that goes to another key (mono.zig).
pub const Move = struct {
    note: u7,
    velocity: f32,
    retrigger: bool,
    /// The pitch to glide from, in semitones; null: no glide.
    glide_from: ?f32,
    /// The glide's time of its own (a slide of the sequencer); 0: the layer's.
    glide_s: f32 = 0.0,
    /// The MPE channel of the new key and what it holds (NO_CHANNEL: none):
    /// in legato a second finger takes the voice with its own expression.
    channel: u8 = NO_CHANNEL,
    bend_st: f32 = 0.0,
    pressure: f32 = 0.0,
    slide: f32 = 0.5,
};

pub const Voice = struct {
    fenv: mod_envelope.ModEnvelope = .{},
    menv: mod_envelope.ModEnvelope = .{},
    /// How far each envelope has run (VoiceMods.now): one nobody listens to
    /// is not run, and catches up when it is asked for.
    fenv_frame: u64 = 0,
    menv_frame: u64 = 0,
    /// Velocity 0 to 1 as it came, and bent by the velocity curve.
    vel_raw: f32 = 0.0,
    velocity: f32 = 0.0,
    /// The key, in semitones.
    note: f32 = 60.0,
    random: f32 = 0.0,
    /// What the decay and release of its envelopes are multiplied by, from its strike on (env_key_follow.zig).
    env_factor: f32 = 1.0,
    /// The step of phase of the note (voice_manager), before what moves it.
    base_inc: f32 = 0.0,
    /// No block of its own ran since its note began or since its part had
    /// nothing for its voices: resonance and place start where they are.
    fresh: bool = true,
    /// The part's epoch of its last block of its own (PartState.epoch).
    epoch: u32 = 0,
    // The glide, in octaves above the note, down to 0 along a segment.
    gliding: bool = false,
    glide_from: f32 = 0.0,
    glide_len: f32 = 1.0,
    glide_pos: f32 = 0.0,
    glide_c: f32 = 0.0,
    // The note's expressions.
    bend: Expr = .{},
    pressure: Expr = .{},
    slide: Expr = .{ .target = 0.5, .g = .{ .first = 0.5, .now = 0.5 } },
    volume: Expr = .{ .target = 1.0, .g = .{ .first = 1.0, .now = 1.0 } },
    pan: Expr = .{ .target = 0.5, .g = .{ .first = 0.5, .now = 0.5 } },
    /// The depth of the vibrato, 0 to 1, and where it stands, in turns. It
    /// begins at the pitch of the note, upwards.
    vibrato: Expr = .{},
    vibrato_turn: f32 = 0.0,
    /// A host's volume and expression, whose product is `volume`'s target.
    volume_raw: f32 = 1.0,
    expression_raw: f32 = 1.0,
    channel: u8 = NO_CHANNEL,
    /// A mono voice that took a new velocity: its level goes from
    /// `amp_from` (the old over the new) to 1 in AMP_GLIDE_S.
    amp_from: f32 = 1.0,
    amp_pos: f32 = 1.0,
    /// What the block before ended on (resonance and place move in straight lines from there).
    prev_reso: f32 = 0.0,
    prev_morph: f32 = 0.0,
    prev_pan: f32 = 0.0,
    /// The last values of the sources that move, for the part (part_value).
    last_menv: f32 = 0.0,
    /// The MSEGs started by the note (Trigger.voice), how far each has run
    /// (as the envelopes, VoiceMods.now), the version of the shape each plays
    /// and its last value.
    mseg: [mseg.COUNT]mseg.Player = [_]mseg.Player{.{}} ** mseg.COUNT,
    mseg_frame: [mseg.COUNT]u64 = [_]u64{0} ** mseg.COUNT,
    mseg_ver: [mseg.COUNT]u32 = [_]u32{0} ** mseg.COUNT,
    last_mseg: [mseg.COUNT]f32 = [_]f32{0.0} ** mseg.COUNT,

    /// Something of its own moves or stands off its rest.
    fn live(self: *const Voice) bool {
        return self.gliding or self.amp_pos < 1.0 or self.bend.target != 0.0 or !self.bend.at_rest() or
            self.volume.target != 1.0 or !self.volume.at_rest() or self.pan.target != 0.5 or !self.pan.at_rest() or
            self.vibrato_on();
    }

    fn vibrato_on(self: *const Voice) bool {
        return self.vibrato.target != 0.0 or !self.vibrato.at_rest();
    }
};

/// A route of the matrix from a source of the voice.
pub const Route = struct {
    source: u16,
    target: u16,
    /// The amount at the end of the last block and now: it moves in a
    /// straight line over the block.
    from: f32,
    to: f32,
};

pub const PartSetup = struct {
    fenv: mod_envelope.Params = .{},
    menv: mod_envelope.Params = .{},
    fenv_from: f32 = 0.0,
    fenv_to: f32 = 0.0,
    fenv_velocity: f32 = 0.0,
    vel_curve: f32 = 0.0,
    vel_amp: f32 = 1.0,
    env_key_follow: f32 = 0.0,
    /// The routes, and those taken away in this block on their way out.
    routes: [2 * param.MOD_MATRIX_SLOT_COUNT]Route = undefined,
    route_count: u8 = 0,
    uses_menv: bool = false,
    uses_pressure: bool = false,
    uses_slide: bool = false,
    has_cut: bool = false,
    has_reso: bool = false,
    has_pitch: bool = false,
    has_level: bool = false,
    has_pan: bool = false,
    has_morph: bool = false,
    /// A source of the voices moves the wavetable's frame (the part's, from
    /// the note struck last): the voices run to give it its values.
    frame_sources: bool = false,
    /// Anything for every voice to work out.
    active: bool = false,
    glide_time: f32 = 0.0,
    glide_rate: bool = false,
    glide_curve: f32 = 1.0,
    glide_legato: bool = false,
    msegs: [mseg.COUNT]MsegSetup = [_]MsegSetup{.{}} ** mseg.COUNT,
    /// An MSEG is routed (to a target of the voices or the frame).
    uses_mseg: [mseg.COUNT]bool = [_]bool{false} ** mseg.COUNT,
};

/// How an MSEG is started (the parameter mseg<k>_trigger).
pub const Trigger = enum(u2) {
    /// By each note, in each voice: an envelope.
    voice = 0,
    /// One for the part, from the first key held, let go with the last.
    layer = 1,
    /// One for the part that runs on: an LFO, at the song's position while
    /// the host plays and its length is in the tempo.
    free = 2,
};

pub const MsegSetup = struct {
    trigger: Trigger = .voice,
    sync: bool = false,
    seconds: f32 = 1.0,
    beats: f32 = @floatFromInt(mseg.BEATS_DEFAULT),
    smooth_s: f32 = 0.0,
    bipolar: bool = false,
    phase: f32 = 0.0,
};

pub const PartState = struct {
    setup: PartSetup = .{},
    /// The slots as the last block had them (for the straight lines of their amounts).
    slot_prev: [param.MOD_MATRIX_SLOT_COUNT]Route = [_]Route{.{ .source = 0xFFFF, .target = 0xFFFF, .from = 0.0, .to = 0.0 }} ** param.MOD_MATRIX_SLOT_COUNT,
    fenv_prev: f32 = 0.0,
    seeded: bool = false,
    /// The setup stands for the controls as they are: no control of the
    /// part changed since (`changed`), no amount is on its way. Zero: not
    /// yet worked out.
    clean: bool = false,
    /// Counts the times the part came to have something for its voices: a
    /// voice that last had a block of its own in another epoch starts fresh.
    epoch: u32 = 0,
    /// The pitch the last note of the part started on, in semitones (a glide in poly starts there).
    last_pitch: ?f32 = null,
    /// The voice of the note struck last (part_value).
    last_voice: ?usize = null,
    /// The part's own MSEGs (Trigger.layer and .free), their values for the
    /// stretch (in the output's range) and the version of the shape each plays.
    gmseg: [mseg.COUNT]mseg.Player = [_]mseg.Player{.{}} ** mseg.COUNT,
    gbuf: [mseg.COUNT][BLOCK]f32 = undefined,
    gver: [mseg.COUNT]u32 = [_]u32{0} ** mseg.COUNT,
    glast: [mseg.COUNT]f32 = [_]f32{0.0} ** mseg.COUNT,
    /// Keys held in the part (a layer MSEG starts with the first).
    keys_held: bool = false,
};

/// What a block of a voice is, beyond what the part gives it.
pub const Out = struct {
    /// The step of phase at the end of the block.
    inc: f32,
    /// The voice's own pitch ramp (as the part's: the step of each sample
    /// over the step at the end), or null for the part's.
    pitch_ramp: ?*const [BLOCK]f32 = null,
    /// Its own filter: cutoff, resonance and coefficients for each sample
    /// (VoiceMods.hz, .reso, .svf, .ladder; kept there, not here: this
    /// struct goes through the loop of every voice, small).
    filter: bool = false,
    /// The same coefficients for the whole block (VoiceMods.svf_once, .ladder_once).
    once: bool = false,
    /// The gain of the filter type for each sample (filter_track.output_gains).
    gains: ?*const [BLOCK]f32 = null,
    cutoff_end: f32 = 0.0,
    reso_end: f32 = 0.0,
    /// Its own morph for each sample (a vowel for each note of a chord).
    morph: ?*const [BLOCK]f32 = null,
    /// Its own level ramp: the part's level ramp times its own.
    level: ?*const [BLOCK]f32 = null,
    /// Its own place: added to the part's, at the end of the last block and now.
    pan: bool = false,
    pan_from: f32 = 0.0,
    pan_to: f32 = 0.0,
};

/// What the part gives a voice for its block.
pub const BlockCtx = struct {
    frames: usize,
    /// The part's cutoff (Hz) and resonance for each sample.
    cutoff: *const [BLOCK]f32,
    reso: *const [BLOCK]f32,
    morph: *const [BLOCK]f32,
    /// The part's cutoff and resonance are the same over the block.
    part_static: bool,
    pitch_ramp: *const [BLOCK]f32,
    pitch_moving: bool,
    level_ramp: *const [BLOCK]f32,
    keytrack: f32,
    algo: voice.FilterAlgorithm,
    need_svf: bool,
    need_ladder: bool,
    sample_rate: f32,
};

pub const VoiceMods = struct {
    pub const RNG_START: u32 = 0x2545F491;

    /// The voices' own chance from its start (#513, Engine.reset_chance).
    pub fn reset_chance(self: *VoiceMods) void {
        self.rng = RNG_START;
    }

    voices: [MAX]Voice = [_]Voice{.{}} ** MAX,
    pending: [MAX]NoteInfo = [_]NoteInfo{.{}} ** MAX,
    moves: [MAX]?Move = [_]?Move{null} ** MAX,
    /// Whether a voice has something of its own that moves or stands off its
    /// rest (Voice.live), kept apart and dense: a voice with nothing of its
    /// own costs one byte a block, not the lines of its state.
    live: [MAX]bool = [_]bool{false} ** MAX,
    /// The MPE channel of each voice plus one (0: none), dense: a channel's
    /// message looks at one byte a voice.
    channel_of: [MAX]u8 = [_]u8{0} ** MAX,
    parts: [param.LAYER_COUNT]PartState = [_]PartState{.{}} ** param.LAYER_COUNT,
    /// Frames since the engine started (the envelopes catch up from it).
    now: u64 = 0,
    sample_rate: f32 = 48_000.0,
    /// The keys as the engine's tuning has them (#535); null: standard
    /// tuning (the pitch of a key is its number).
    keys: ?*const microtuning.KeyTable = null,
    alpha_pressure: f32 = 0.0,
    alpha_bend: f32 = 0.0,
    tau_pressure: f32 = 1.0,
    tau_bend: f32 = 1.0,
    /// The channel's pressure (the floor of every note's), glided.
    channel_pressure: Expr = .{},
    channel_pressure_buf: [BLOCK]f32 = [_]f32{0.0} ** BLOCK,
    channel_pressure_moving: bool = false,
    channel_pressure_ready: bool = false,
    channel_pressure_frames: usize = 0,
    rng: u32 = RNG_START,
    /// The shapes the MSEGs play (mod_shapes.zig sends them; zeroed: the
    /// default) and a version of each, counted at each new one.
    shapes: [param.LAYER_COUNT][mseg.COUNT]mseg.Shape = std.mem.zeroes([param.LAYER_COUNT][mseg.COUNT]mseg.Shape),
    shape_ver: [param.LAYER_COUNT][mseg.COUNT]u32 = std.mem.zeroes([param.LAYER_COUNT][mseg.COUNT]u32),
    /// The tempo, and the host's position in beats while its transport plays.
    bpm: f32 = 0.0,
    host_playing: bool = false,
    beat: f64 = 0.0,
    /// The share of the tempo that position runs on with (engine.set_host_run).
    song_run: f64 = 1.0,
    // What one voice works out in a block (the voices take turns).
    mseg_buf: [mseg.COUNT][BLOCK]f32 = undefined,
    fenv_buf: [BLOCK]f32 = undefined,
    menv_buf: [BLOCK]f32 = undefined,
    press_buf: [BLOCK]f32 = undefined,
    slide_buf: [BLOCK]f32 = undefined,
    bend_buf: [BLOCK]f32 = undefined,
    vibrato_buf: [BLOCK]f32 = undefined,
    vol_buf: [BLOCK]f32 = undefined,
    glide_buf: [BLOCK]f32 = undefined,
    cut_oct: [BLOCK]f32 = undefined,
    pitch_oct: [BLOCK]f32 = undefined,
    level_acc: [BLOCK]f32 = undefined,
    ratio: [BLOCK]f32 = undefined,
    ramp: [BLOCK]f32 = undefined,
    hz: [BLOCK]f32 = undefined,
    g: [BLOCK]f32 = undefined,
    reso: [BLOCK]f32 = undefined,
    morph: [BLOCK]f32 = undefined,
    gains: [BLOCK]f32 = undefined,
    level: [BLOCK]f32 = undefined,
    svf: [BLOCK]filter.SvfCoeffs = undefined,
    svf_once: filter.SvfCoeffs = undefined,
    ladder_once: ladder.LadderCoeffs = undefined,
    /// The four gains of a stereo voice's own place (pan_law), for the engine.
    place: [4][BLOCK]f32 = undefined,
    ladder: [BLOCK]ladder.LadderCoeffs = undefined,

    /// What is not zero. The engine's memory comes zeroed and is not written
    /// whole (a new engine touches little memory, voices.zig): a voice is
    /// set at the start of its note, a part on its first block, a note's
    /// pending values when it is assigned (zero means none).
    pub fn init(self: *VoiceMods, sample_rate: f32) void {
        self.now = 0;
        self.rng = 0x2545F491;
        self.set_sample_rate(sample_rate);
    }

    pub fn set_sample_rate(self: *VoiceMods, sample_rate: f32) void {
        self.sample_rate = sample_rate;
        self.tau_pressure = PRESSURE_TAU_S * sample_rate;
        self.tau_bend = BEND_TAU_S * sample_rate;
        self.alpha_pressure = glide.alpha(f32, @floatFromInt(CTRL), PRESSURE_TAU_S, sample_rate);
        self.alpha_bend = glide.alpha(f32, @floatFromInt(CTRL), BEND_TAU_S, sample_rate);
    }

    fn random(self: *VoiceMods) f32 {
        var x = self.rng;
        x ^= x << 13;
        x ^= x >> 17;
        x ^= x << 5;
        self.rng = x;
        return @as(f32, @floatFromInt(x >> 8)) / 8388607.5 - 1.0;
    }

    // ── Once a block ────────────────────────────────────────────────

    /// The start of a stretch of `frames`. The channel's pressure glides,
    /// worked out when a voice first asks for it (channel_pressure_for).
    pub fn begin(self: *VoiceMods, frames: usize, channel_pressure: f32) void {
        self.channel_pressure.target = channel_pressure;
        self.channel_pressure_frames = frames;
        self.channel_pressure_ready = false;
    }

    /// The channel's pressure over this stretch, glided (once a stretch).
    fn channel_pressure_for(self: *VoiceMods) void {
        if (self.channel_pressure_ready) return;
        self.channel_pressure_ready = true;
        const frames = self.channel_pressure_frames;
        self.channel_pressure_moving = !self.channel_pressure.at_rest();
        if (self.channel_pressure_moving) {
            self.channel_pressure.run(self.alpha_pressure, self.tau_pressure, self.channel_pressure_buf[0..frames]);
        } else {
            @memset(self.channel_pressure_buf[0..frames], self.channel_pressure.now());
        }
    }

    /// The end of a stretch.
    pub fn advance(self: *VoiceMods, frames: usize) void {
        self.now += frames;
        if (self.host_playing) self.beat += @as(f64, @floatFromInt(frames)) * @as(f64, self.tempo()) * self.song_run / (60.0 * @as(f64, self.sample_rate));
    }

    /// The tempo, and where the host's timeline stands at the start of this
    /// stretch (null: as it went on from the last, or not playing).
    pub fn set_time(self: *VoiceMods, bpm: f32, host_playing: bool, host_beat: ?f64) void {
        self.bpm = bpm;
        self.host_playing = host_playing;
        if (host_beat) |b| self.beat = b;
    }

    fn tempo(self: *const VoiceMods) f32 {
        return if (self.bpm > 1.0) self.bpm else 120.0;
    }

    // ── The MSEGs ───────────────────────────────────────────────────

    /// What the controls say of the MSEGs of `part`. A layer's MSEG starts
    /// with the key, before the block: the engine asks for it then too.
    pub fn take_msegs(self: *VoiceMods, part: usize, snap: *const param.ParamSnapshot) void {
        const v = &snap.values;
        const at = struct {
            fn f(values: *const [param.PARAM_COUNT]f64, i: usize, lo: f32, hi: f32, rest: f32) f32 {
                const x: f32 = @floatCast(values[i]);
                return if (x == x) std.math.clamp(x, lo, hi) else rest;
            }
        }.f;
        for (&(&self.parts[part]).setup.msegs, 0..) |*m, k| {
            const base = @intFromEnum(param.ParamID.mseg1_trigger) + k * MSEG_PARAMS;
            const trig = at(v, base, 0.0, 2.0, 0.0);
            m.* = .{
                .trigger = if (trig >= 1.5) .free else if (trig >= 0.5) .layer else .voice,
                .sync = v[base + 1] >= 0.5,
                .seconds = at(v, base + 2, 0.001, 60.0, 1.0),
                .beats = at(v, base + 3, 0.0, @floatFromInt(mseg.BEATS.len - 1), @floatFromInt(mseg.BEATS_DEFAULT)),
                .smooth_s = at(v, base + 4, 0.0, 1.0, 0.0),
                .bipolar = v[base + 5] >= 0.5,
                .phase = at(v, base + 6, 0.0, 1.0, 0.0),
            };
        }
    }

    /// A new shape for MSEG `k` of `part`: every player of it goes on with
    /// it where it is (at its next block).
    pub fn set_shape(self: *VoiceMods, part: usize, k: usize, shape: *const mseg.Shape) void {
        self.shapes[part][k] = shape.*;
        self.shape_ver[part][k] +%= 1;
    }

    fn mseg_total(self: *const VoiceMods, m: *const MsegSetup) f32 {
        return mseg.length_samples(m.sync, m.seconds, m.beats, self.tempo(), self.sample_rate);
    }

    /// The first key of a part is struck, or its last let go: its layer MSEGs
    /// start (from where they are, if they sound) or go into their release.
    pub fn part_keys(self: *VoiceMods, part: usize, held: bool) void {
        const ps = &self.parts[part];
        if (held == ps.keys_held) return;
        ps.keys_held = held;
        for (0..mseg.COUNT) |k| {
            const m = &ps.setup.msegs[k];
            if (m.trigger != .layer) continue;
            const p = &ps.gmseg[k];
            const shape = &self.shapes[part][k];
            if (held) {
                p.start(shape, m.phase, self.mseg_total(m), self.random_seed(), if (p.active()) p.value else null);
                ps.gver[k] = self.shape_ver[part][k];
            } else {
                p.release(shape);
            }
        }
    }

    fn random_seed(self: *VoiceMods) u32 {
        _ = self.random();
        return self.rng | 1;
    }

    /// The part's own MSEGs over this stretch (once a part, before its voices).
    pub fn part_begin(self: *VoiceMods, part: usize, frames: usize) void {
        const ps = &self.parts[part];
        for (0..mseg.COUNT) |k| {
            const m = &ps.setup.msegs[k];
            if (m.trigger == .voice or !ps.setup.uses_mseg[k]) continue;
            const p = &ps.gmseg[k];
            const shape = &self.shapes[part][k];
            const total = self.mseg_total(m);
            if (ps.gver[k] != self.shape_ver[part][k]) {
                p.reshape(shape, self.sample_rate);
                ps.gver[k] = self.shape_ver[part][k];
            }
            if (m.trigger == .free) {
                if (m.sync and self.host_playing) {
                    // At the song's position: where the shape would be had it
                    // run from the start of the song. Put there when it is
                    // further off than a sample (a start, a jump of the
                    // host): at its value there, as the timeline jumped too.
                    const beats: f64 = mseg.BEATS[@intFromFloat(std.math.clamp(@round(m.beats), 0.0, @as(f32, mseg.BEATS.len - 1)))];
                    const cycles = self.beat / beats + m.phase;
                    const want: f32 = @floatCast(cycles - @floor(cycles));
                    const off = @abs(want - p.phase(shape));
                    const off_wrapped = @min(off, 1.0 - off);
                    if (!p.active()) {
                        p.start(shape, want, total, self.random_seed(), null);
                    } else if (off_wrapped * total > 1.0) {
                        // Put back on the timeline: what it drew for the
                        // points it runs between stays, its smoothing takes
                        // the step (a jump of the host is one).
                        p.put(shape, want, total);
                    }
                } else if (!p.active()) {
                    p.start(shape, m.phase, total, self.random_seed(), null);
                }
            }
            p.render(shape, total, m.trigger == .free, mseg.smooth_step(m.smooth_s, self.sample_rate), ps.gbuf[k][0..frames]);
            if (m.bipolar) for (ps.gbuf[k][0..frames]) |*x| {
                x.* = x.* * 2.0 - 1.0;
            };
            ps.glast[k] = ps.gbuf[k][frames - 1];
        }
    }

    /// Where MSEG `k` of a part stands for the UI, 0 to 1: the note struck
    /// last, or the part's own; -1 where none plays.
    pub fn shown_phase(self: *const VoiceMods, part: usize, k: usize) f32 {
        const ps = &self.parts[part];
        if (!ps.setup.uses_mseg[k]) return -1.0;
        const shape = &self.shapes[part][k];
        if (ps.setup.msegs[k].trigger != .voice) return if (ps.gmseg[k].active()) ps.gmseg[k].phase(shape) else -1.0;
        const last = ps.last_voice orelse return -1.0;
        const p = &self.voices[last].mseg[k];
        return if (p.active() and !p.done) p.phase(shape) else -1.0;
    }

    /// Start the note's MSEGs (`from`: a voice that sounds, struck again).
    fn start_msegs(self: *VoiceMods, st: *Voice, part: usize, again: bool) void {
        const s = &self.parts[part].setup;
        for (0..mseg.COUNT) |k| {
            const m = &s.msegs[k];
            if (m.trigger != .voice) continue;
            const p = &st.mseg[k];
            const shape = &self.shapes[part][k];
            if (again and p.active()) {
                self.catch_up_mseg(st, part, k);
                p.start(shape, m.phase, self.mseg_total(m), 0, p.value);
            } else {
                p.start(shape, m.phase, self.mseg_total(m), self.random_seed(), null);
            }
            st.mseg_frame[k] = self.now;
            st.mseg_ver[k] = self.shape_ver[part][k];
        }
    }

    /// A voice's MSEG `k` up to now (nobody listened to it since mseg_frame).
    fn catch_up_mseg(self: *VoiceMods, st: *Voice, part: usize, k: usize) void {
        const m = &self.parts[part].setup.msegs[k];
        const p = &st.mseg[k];
        const shape = &self.shapes[part][k];
        if (st.mseg_ver[k] != self.shape_ver[part][k]) {
            p.reshape(shape, self.sample_rate);
            st.mseg_ver[k] = self.shape_ver[part][k];
        }
        if (st.mseg_frame[k] < self.now) p.skip(shape, self.mseg_total(m), false, self.now - st.mseg_frame[k]);
        st.mseg_frame[k] = self.now;
    }

    /// A control of the part changed (the engine says so where its
    /// parameters come in): the setup is worked out again.
    pub fn changed(self: *VoiceMods, part: usize) void {
        (&self.parts[part]).clean = false;
    }

    /// What the controls of a part ask of its voices, for this block. Read
    /// again only when a control changed or an amount moves: most blocks of
    /// most parts take the setup as it stands.
    pub fn setup_part(self: *VoiceMods, part: usize, snap: *const param.ParamSnapshot) *const PartSetup {
        const ps = &self.parts[part];
        const s = &ps.setup;
        if (ps.clean and ps.seeded) return s;
        const v = &snap.values;
        const P = param.ParamID;
        const read = struct {
            fn at(values: *const [param.PARAM_COUNT]f64, id: P, lo: f32, hi: f32, rest: f32) f32 {
                const x: f32 = @floatCast(values[@intFromEnum(id)]);
                return if (x == x) std.math.clamp(x, lo, hi) else rest;
            }
        }.at;
        s.fenv = .{
            .attack_s = read(v, .fenv_attack, 0.0005, 10.0, 0.003),
            .decay_s = read(v, .fenv_decay, 0.001, 10.0, 0.3),
            .sustain = read(v, .fenv_sustain, 0.0, 1.0, 0.0),
            .release_s = read(v, .fenv_release, 0.001, 10.0, 0.3),
            .curve = read(v, .fenv_curve, -1.0, 1.0, 1.0),
            .attack_curve = read(v, .fenv_attack_curve, -1.0, 1.0, mod_envelope.ATTACK_ANALOG),
        };
        s.menv = .{
            .attack_s = read(v, .menv_attack, 0.0005, 10.0, 0.003),
            .decay_s = read(v, .menv_decay, 0.001, 10.0, 0.3),
            .sustain = read(v, .menv_sustain, 0.0, 1.0, 0.0),
            .release_s = read(v, .menv_release, 0.001, 10.0, 0.3),
            .curve = read(v, .menv_curve, -1.0, 1.0, 1.0),
            .attack_curve = read(v, .menv_attack_curve, -1.0, 1.0, mod_envelope.ATTACK_ANALOG),
        };
        const fenv_amount = read(v, .fenv_amount, -8.0, 8.0, 0.0);
        if (!ps.seeded) ps.fenv_prev = fenv_amount;
        s.fenv_from = ps.fenv_prev;
        s.fenv_to = fenv_amount;
        ps.fenv_prev = fenv_amount;
        s.fenv_velocity = read(v, .fenv_velocity, 0.0, 1.0, 0.0);
        s.vel_curve = read(v, .vel_curve, -1.0, 1.0, 0.0);
        s.env_key_follow = read(v, .env_key_follow, 0.0, 1.0, 0.0);
        s.vel_amp = read(v, .vel_amp, 0.0, 1.0, 1.0);
        s.glide_time = read(v, .glide_time, 0.0, 10.0, 0.0);
        s.glide_rate = v[@intFromEnum(P.glide_rate)] >= 0.5;
        s.glide_curve = read(v, .glide_curve, 0.0, 1.0, 1.0);
        s.glide_legato = v[@intFromEnum(P.glide_legato)] >= 0.5;
        self.take_msegs(part, snap);

        s.route_count = 0;
        s.frame_sources = false;
        s.uses_menv = false;
        s.uses_pressure = false;
        s.uses_slide = false;
        s.has_cut = false;
        s.has_reso = false;
        s.has_pitch = false;
        s.has_level = false;
        s.has_pan = false;
        s.has_morph = false;
        s.uses_mseg = [_]bool{false} ** mseg.COUNT;
        for (0..param.MOD_MATRIX_SLOT_COUNT) |slot| {
            const base = param.MOD_MATRIX_BASE + slot * param.MOD_MATRIX_SLOT_STRIDE;
            const src_raw: f32 = @floatCast(v[base]);
            const tgt_raw: f32 = @floatCast(v[base + 1]);
            const amount_raw: f32 = @floatCast(v[base + 2]);
            const amount: f32 = if (amount_raw == amount_raw) amount_raw else 0.0;
            const src: u16 = if (src_raw == src_raw) @intFromFloat(std.math.clamp(src_raw, 0.0, @as(f32, @floatFromInt(SOURCE_LAST)))) else 0;
            const tgt: u16 = if (tgt_raw == tgt_raw) @intFromFloat(std.math.clamp(tgt_raw, 0.0, 7.0)) else 0;
            const prev = &ps.slot_prev[slot];
            const on = per_voice(src, tgt) and @abs(amount) > 0.001;
            const same = ps.seeded and prev.source == src and prev.target == tgt;
            const from = if (same) prev.to else amount;
            // Taken away or turned to another source or target: the route
            // that was goes once more, from where it was to nothing (a pitch
            // left standing, a cutoff that jumped).
            const was_on = ps.seeded and per_voice(prev.source, prev.target) and @abs(prev.to) > 0.001;
            if (was_on and !same) {
                s.routes[s.route_count] = .{ .source = prev.source, .target = prev.target, .from = prev.to, .to = 0.0 };
                s.route_count += 1;
                self.note_route(s, prev.source, prev.target);
            }
            // A source of the voices on the frame (the part's): it has to run.
            if (is_voice_source(src) and !per_voice(src, tgt) and @abs(amount) > 0.001) {
                s.frame_sources = true;
                self.note_route(s, src, 0xFFFF);
            }
            prev.* = .{ .source = src, .target = tgt, .from = from, .to = if (on) amount else 0.0 };
            if (!on and !(was_on and same)) continue;
            s.routes[s.route_count] = .{ .source = src, .target = tgt, .from = from, .to = if (on) amount else 0.0 };
            s.route_count += 1;
            self.note_route(s, src, tgt);
        }
        ps.seeded = true;
        const was_active = s.active;
        s.active = s.fenv_from != 0.0 or s.fenv_to != 0.0 or s.route_count > 0 or s.frame_sources;
        if (s.active and !was_active) ps.epoch +%= 1;
        // Clean once nothing moves: the next block takes it as it is.
        var moving = s.fenv_from != s.fenv_to;
        for (s.routes[0..s.route_count]) |r| moving = moving or r.from != r.to;
        ps.clean = !moving;
        return s;
    }

    /// What a route of `src` to `tgt` asks of the voices (0xFFFF: the part's frame).
    fn note_route(self: *VoiceMods, s: *PartSetup, src: u16, tgt: u16) void {
        _ = self;
        switch (src) {
            SRC_MOD_ENV => s.uses_menv = true,
            SRC_PRESSURE => s.uses_pressure = true,
            SRC_SLIDE => s.uses_slide = true,
            SRC_MSEG_FIRST...VOICE_SOURCE_LAST => s.uses_mseg[src - SRC_MSEG_FIRST] = true,
            else => {},
        }
        switch (tgt) {
            TGT_CUTOFF => s.has_cut = true,
            TGT_RESO => s.has_reso = true,
            TGT_PITCH => s.has_pitch = true,
            TGT_LEVEL => s.has_level = true,
            TGT_PAN => s.has_pan = true,
            TGT_MORPH => s.has_morph = true,
            else => {},
        }
    }

    /// The part sounded nothing: the straight lines start where the controls are.
    pub fn rest_part(self: *VoiceMods, part: usize) void {
        (&self.parts[part]).seeded = false;
        (&self.parts[part]).clean = false;
    }

    // ── A note ──────────────────────────────────────────────────────

    /// What the note that was just given voice `v` brings (the event's).
    /// The note's own values are set here, when it is struck, not at its
    /// first block: a host's expression or an MPE channel's message that
    /// comes with the note (before the block) is the note's already.
    pub fn assign(self: *VoiceMods, v: usize, part: usize, note: u7, velocity: u7, info: NoteInfo) void {
        self.pending[v] = info;
        self.moves[v] = null;
        const st = &self.voices[v];
        st.* = .{};
        st.note = self.key_pitch(note);
        st.random = self.random();
        st.vel_raw = if (info.velocity > 0.0) info.velocity else @as(f32, @floatFromInt(velocity)) / 127.0;
        st.velocity = velocity_curve(st.vel_raw, (&self.parts[part]).setup.vel_curve);
        st.channel = info.channel;
        self.channel_of[v] = if (info.channel == NO_CHANNEL) 0 else info.channel +% 1;
        st.bend.put(info.bend_st);
        st.pressure.put(info.pressure);
        st.slide.put(info.slide);
        self.live[v] = false;
        const ps = &self.parts[part];
        // As the tuning has the key: the next note glides from here to its own tuned pitch.
        ps.last_pitch = st.note + info.bend_st;
        ps.last_voice = v;
    }

    /// The velocity bent by the curve k: (v)^(4^-k); k = 0 leaves it as it is.
    pub fn velocity_curve(raw: f32, k: f32) f32 {
        if (k == 0.0) return raw;
        return std.math.pow(f32, std.math.clamp(raw, 0.0, 1.0), std.math.exp2(-2.0 * k));
    }

    /// The level of a voice for its velocity (velocity / 127 at the defaults).
    pub fn amplitude_of(velocity: f32, vel_amp: f32) f32 {
        return (1.0 - vel_amp) + vel_amp * velocity;
    }

    /// The pitch of a key in semitones (a MIDI number, fractional in a tuning).
    pub inline fn key_pitch(self: *const VoiceMods, key: u7) f32 {
        return if (self.keys) |k| k.semis[key] else @floatFromInt(key);
    }

    /// The frequency of a key.
    pub inline fn key_freq(self: *const VoiceMods, key: u7) f32 {
        return if (self.keys) |k| k.hz[key] else vm.midi_to_freq(key);
    }

    /// A note begins in voice `v` (its first block). Returns the voice's level.
    pub fn note_start(self: *VoiceMods, v: usize, part: usize, note: u7, velocity: u7, base_inc: f32) f32 {
        const s = &self.parts[part].setup;
        const assigned = self.pending[v].assigned;
        const info = if (assigned) self.pending[v] else NoteInfo{};
        self.pending[v].assigned = false;
        self.moves[v] = null;
        const st = &self.voices[v];
        if (!assigned) {
            // Started past `assign` (straight through the voice manager).
            st.* = .{};
            st.random = self.random();
            self.channel_of[v] = 0;
        }
        // The note and velocity it has now (a mono layer may have moved it
        // to another key before its first block).
        st.vel_raw = if (info.velocity > 0.0) info.velocity else @as(f32, @floatFromInt(velocity)) / 127.0;
        st.velocity = velocity_curve(st.vel_raw, s.vel_curve);
        st.note = self.key_pitch(note);
        st.base_inc = base_inc;
        st.env_factor = env_key_follow.factor(s.env_key_follow, note);
        st.fenv.start(env_key_follow.params(s.fenv, st.env_factor), self.sample_rate);
        st.menv.start(env_key_follow.params(s.menv, st.env_factor), self.sample_rate);
        st.fenv_frame = self.now;
        st.menv_frame = self.now;
        self.start_msegs(st, part, false);
        st.gliding = false;
        if (info.glide_from) |from| self.start_glide(st, from, st.note, s, info.glide_s);
        // What came with the note stands from its first sample, not glided to.
        st.bend.put(st.bend.target);
        st.pressure.put(st.pressure.target);
        st.slide.put(st.slide.target);
        st.volume.put(st.volume.target);
        st.pan.put(st.pan.target);
        st.vibrato.put(st.vibrato.target);
        self.live[v] = st.live();
        return amplitude_of(st.velocity, s.vel_amp);
    }

    /// `own_s`: a time of the note's own (a slide of the sequencer), 0 for the layer's glide.
    fn start_glide(self: *VoiceMods, st: *Voice, from_semis: f32, to_semis: f32, s: *const PartSetup, own_s: f32) void {
        const from_oct = (from_semis - to_semis) / 12.0;
        st.gliding = false;
        const time = if (own_s > 0.0) own_s else s.glide_time;
        if (time <= 0.0 or from_oct == 0.0) return;
        const seconds = if (s.glide_rate and own_s <= 0.0) time * @abs(from_oct) else time;
        const len = seconds * self.sample_rate;
        if (len < 1.0) return;
        st.gliding = true;
        st.glide_from = from_oct;
        st.glide_len = len;
        st.glide_pos = 0.0;
        st.glide_c = mod_envelope.CURVE_C * s.glide_curve;
    }

    /// Where the glide of a voice stands, in octaves above its note.
    fn glide_now(st: *const Voice) f32 {
        if (!st.gliding) return 0.0;
        const x = std.math.clamp(st.glide_pos / st.glide_len, 0.0, 1.0);
        return st.glide_from * (1.0 - mod_envelope.shape(x, st.glide_c));
    }

    /// The pitch a voice sounds now, in semitones, without its bend (a glide from there).
    pub fn pitch_of(self: *const VoiceMods, v: usize) f32 {
        const st = &self.voices[v];
        return st.note + 12.0 * glide_now(st);
    }

    /// A mono voice goes to another key (mono.zig); it is done at the voice's next block.
    pub fn move_to(self: *VoiceMods, v: usize, part: usize, m: Move) void {
        var merged = m;
        if (self.moves[v]) |before| {
            // Two moves before the voice's next block (a chord struck into a
            // legato voice that rings out): the glide from where it sounds,
            // and a start again if either asked for one, with its velocity.
            merged.glide_from = before.glide_from orelse m.glide_from;
            if (merged.glide_s == 0.0) merged.glide_s = before.glide_s;
            if (before.retrigger and !m.retrigger) {
                merged.retrigger = true;
                merged.velocity = before.velocity;
            }
        }
        self.moves[v] = merged;
        self.live[v] = true;
        (&self.parts[part]).last_pitch = self.key_pitch(m.note);
        (&self.parts[part]).last_voice = v;
    }

    /// A move of a voice whose note has not begun yet: the note it begins
    /// with is the new key's (the voice manager has it), with that key's
    /// velocity and MPE channel; no glide, nothing sounded yet.
    pub fn move_before_start(self: *VoiceMods, v: usize, m: Move) void {
        self.pending[v].velocity = m.velocity;
        if (m.channel == NO_CHANNEL) return;
        const st = &self.voices[v];
        st.channel = m.channel;
        self.channel_of[v] = m.channel +% 1;
        st.bend.target = m.bend_st;
        st.pressure.target = m.pressure;
        st.slide.target = m.slide;
    }

    /// At the start of a voice's block: the move asked for, if any. The amp
    /// envelope (the engine's) starts again with the others; `amplitude` is
    /// the voice's level, set to the new velocity's. True: struck again on a
    /// key with other times, the amp envelope needs its own anew (env_factor).
    pub fn take_move(self: *VoiceMods, v: usize, part: usize, amp_env: *envelope.Envelope, amplitude: *f32) bool {
        const m = self.moves[v] orelse return false;
        self.moves[v] = null;
        const s = &self.parts[part].setup;
        const st = &self.voices[v];
        st.note = self.key_pitch(m.note);
        st.base_inc = self.key_freq(m.note) / self.sample_rate;
        if (m.channel != NO_CHANNEL) {
            // The new key's MPE channel: its bend, pressure and slide are the voice's now.
            st.channel = m.channel;
            self.channel_of[v] = m.channel +% 1;
            st.bend.target = m.bend_st;
            st.pressure.target = m.pressure;
            st.slide.target = m.slide;
        }
        if (m.glide_from) |g| {
            self.start_glide(st, g, st.note, s, m.glide_s);
        } else {
            st.gliding = false;
        }
        var other_times = false;
        if (m.retrigger) {
            self.catch_up(st);
            const by = env_key_follow.factor(s.env_key_follow, m.note);
            if (by != st.env_factor) {
                other_times = true;
                st.env_factor = by;
                st.fenv.set_params(env_key_follow.params(s.fenv, by));
                st.menv.set_params(env_key_follow.params(s.menv, by));
            }
            st.fenv.retrigger();
            st.menv.retrigger();
            self.start_msegs(st, part, true);
            amp_env.retrigger();
            st.vel_raw = m.velocity;
            st.velocity = velocity_curve(m.velocity, s.vel_curve);
            const new_amp = amplitude_of(st.velocity, s.vel_amp);
            // The level goes to the new velocity's in AMP_GLIDE_S, not at once.
            if (new_amp > 0.0 and amplitude.* != new_amp) {
                st.amp_from = (amplitude.* * self.current_amp_glide(st)) / new_amp;
                st.amp_pos = 0.0;
            }
            amplitude.* = new_amp;
        }
        return other_times;
    }

    fn current_amp_glide(self: *const VoiceMods, st: *const Voice) f32 {
        _ = self;
        if (st.amp_pos >= 1.0) return 1.0;
        return st.amp_from + (1.0 - st.amp_from) * st.amp_pos;
    }

    /// The key is let go: both envelopes go into their release, and the
    /// MSEGs the note started leave their loops.
    pub fn release(self: *VoiceMods, v: usize, part: usize) void {
        const st = &self.voices[v];
        self.catch_up(st);
        st.fenv.release();
        st.menv.release();
        const s = &self.parts[part].setup;
        for (0..mseg.COUNT) |k| {
            if (s.msegs[k].trigger != .voice or !st.mseg[k].active()) continue;
            // One nobody listens to is not caught up for it: it is let go
            // where it stands (and catches up when it is asked for).
            if (s.uses_mseg[k]) self.catch_up_mseg(st, part, k);
            st.mseg[k].release(&self.shapes[part][k]);
        }
    }

    fn catch_up(self: *VoiceMods, st: *Voice) void {
        if (st.fenv_frame < self.now) st.fenv.skip(@intCast(self.now - st.fenv_frame));
        if (st.menv_frame < self.now) st.menv.skip(@intCast(self.now - st.menv_frame));
        st.fenv_frame = self.now;
        st.menv_frame = self.now;
    }

    // ── Expressions ─────────────────────────────────────────────────

    pub const Expression = enum { volume, pan, tuning, vibrato, pressure, brightness, expression };

    /// A host's note expression held to its range (CLAP: volume 0..4, pan
    /// 0..1, tuning -120..120 semitones, the rest 0..1); null for something
    /// that is no number (it says nothing). Once for an event, not for each
    /// voice it names.
    pub fn expression_value(which: Expression, value: f64) ?f32 {
        if (value != value) return null;
        const v: f32 = @floatCast(std.math.clamp(value, -1000.0, 1000.0));
        return switch (which) {
            .volume => std.math.clamp(v, 0.0, 4.0),
            .tuning => std.math.clamp(v, -120.0, 120.0),
            .pan, .vibrato, .pressure, .brightness, .expression => std.math.clamp(v, 0.0, 1.0),
        };
    }

    /// A host's note expression for voice `v` (expression_value's value).
    pub fn set_expression_value(self: *VoiceMods, v: usize, which: Expression, value: f32) void {
        const st = &self.voices[v];
        self.live[v] = true;
        switch (which) {
            .volume => {
                st.volume_raw = value;
                st.volume.target = value * st.expression_raw * st.expression_raw;
            },
            .expression => {
                st.expression_raw = value;
                st.volume.target = st.volume_raw * value * value;
            },
            .pan => st.pan.target = value,
            .tuning => st.bend.target = value,
            .vibrato => st.vibrato.target = value,
            .pressure => st.pressure.target = value,
            .brightness => st.slide.target = value,
        }
    }

    /// A host's note expression for voice `v` (CLAP's ranges, see expression_value).
    pub fn set_expression(self: *VoiceMods, v: usize, which: Expression, value: f64) void {
        const held = expression_value(which, value) orelse return;
        self.set_expression_value(v, which, held);
    }

    /// An MPE member channel's bend, pressure or slide, for the voices on it.
    pub fn channel_bend(self: *VoiceMods, pool: *const voice.VoicePool, channel: u4, semitones: f32) void {
        for (0..MAX) |v| {
            if (!self.on_channel(pool, v, channel)) continue;
            self.voices[v].bend.target = semitones;
            self.live[v] = true;
        }
    }

    pub fn channel_pressure_of(self: *VoiceMods, pool: *const voice.VoicePool, channel: u4, value: f32) void {
        for (0..MAX) |v| {
            if (!self.on_channel(pool, v, channel)) continue;
            self.voices[v].pressure.target = value;
            self.live[v] = true;
        }
    }

    pub fn channel_slide(self: *VoiceMods, pool: *const voice.VoicePool, channel: u4, value: f32) void {
        for (0..MAX) |v| {
            if (!self.on_channel(pool, v, channel)) continue;
            self.voices[v].slide.target = value;
            self.live[v] = true;
        }
    }

    fn on_channel(self: *const VoiceMods, pool: *const voice.VoicePool, v: usize, channel: u4) bool {
        if (self.channel_of[v] != @as(u8, channel) + 1) return false;
        const loc = voice.VoicePool.voice_loc(@intCast(v));
        return pool.hot[loc.chunk].active[loc.slot];
    }

    /// Poly aftertouch: the pressure of every voice of the key.
    pub fn key_pressure(self: *VoiceMods, pool: *const voice.VoicePool, key: u7, value: f32) void {
        for (0..MAX) |v| {
            const loc = voice.VoicePool.voice_loc(@intCast(v));
            if (!pool.hot[loc.chunk].active[loc.slot] or pool.cold[loc.chunk].note[loc.slot] != key) continue;
            self.voices[v].pressure.target = value;
            self.live[v] = true;
        }
    }

    /// The value a source of the voices has for the part: the note struck
    /// last (the wavetable's frame is moved once for the part).
    pub fn part_value(self: *const VoiceMods, part: usize, src: u16, channel_pressure: f32) f32 {
        if (src >= SRC_MSEG_FIRST and src <= VOICE_SOURCE_LAST) {
            const k = src - SRC_MSEG_FIRST;
            if ((&self.parts[part]).setup.msegs[k].trigger != .voice) return (&self.parts[part]).glast[k];
        }
        const last = (&self.parts[part]).last_voice orelse return if (src == SRC_PRESSURE) channel_pressure else 0.0;
        const st = &self.voices[last];
        return switch (src) {
            SRC_VELOCITY => st.velocity * 2.0 - 1.0,
            SRC_PRESSURE => @max(st.pressure.now(), channel_pressure),
            SRC_MOD_ENV => st.last_menv,
            SRC_SLIDE => st.slide.now() * 2.0 - 1.0,
            SRC_NOTE => std.math.clamp((st.note - 60.0) / 60.0, -1.0, 1.0),
            SRC_RANDOM => st.random,
            SRC_MSEG_FIRST...VOICE_SOURCE_LAST => blk: {
                const k = src - SRC_MSEG_FIRST;
                break :blk if ((&self.parts[part]).setup.msegs[k].trigger == .voice) st.last_mseg[k] else (&self.parts[part]).glast[k];
            },
            else => 0.0,
        };
    }

    /// The vibrato of a voice over the next out.len samples, in octaves.
    fn render_vibrato(self: *const VoiceMods, st: *Voice, out: []f32) void {
        st.vibrato.run(self.alpha_pressure, self.tau_pressure, out);
        const step = VIBRATO_HZ / self.sample_rate;
        for (out, 1..) |*o, i| {
            const turn = st.vibrato_turn + step * @as(f32, @floatFromInt(i));
            o.* *= VIBRATO_OCT * fast_math.sin_pi(2.0 * turn);
        }
        const end = st.vibrato_turn + step * @as(f32, @floatFromInt(out.len));
        // Let go and at rest: the next one begins at the pitch again. Here,
        // as a voice with nothing else of its own has no later block to do it.
        st.vibrato_turn = if (st.vibrato_on()) end - @floor(end) else 0.0;
    }

    // ── The block of a voice ────────────────────────────────────────

    /// What voice `v` of `part` has of its own in this block. `drift_oct`:
    /// how far its drift moves its cutoff, in octaves.
    pub fn block(self: *VoiceMods, v: usize, part: usize, ctx: *const BlockCtx, drift_oct: f32) Out {
        const st = &self.voices[v];
        const s = &self.parts[part].setup;
        var out = Out{ .inc = st.base_inc };
        if (!s.active and !self.live[v]) {
            st.fresh = true;
            return out;
        }
        const ps_epoch = (&self.parts[part]).epoch;
        if (st.epoch != ps_epoch) {
            st.fresh = true;
            st.epoch = ps_epoch;
        }
        const n = ctx.frames;
        const per_frame = 1.0 / @as(f32, @floatFromInt(n));

        // The envelopes that are listened to: up to now, then this block.
        const fenv_on = s.fenv_from != 0.0 or s.fenv_to != 0.0;
        if (fenv_on) {
            if (st.fenv_frame < self.now) st.fenv.skip(@intCast(self.now - st.fenv_frame));
            st.fenv.set_params(env_key_follow.params(s.fenv, st.env_factor));
            st.fenv.render(self.fenv_buf[0..n]);
            st.fenv_frame = self.now + n;
        }
        if (s.uses_menv) {
            if (st.menv_frame < self.now) st.menv.skip(@intCast(self.now - st.menv_frame));
            st.menv.set_params(env_key_follow.params(s.menv, st.env_factor));
            st.menv.render(self.menv_buf[0..n]);
            st.menv_frame = self.now + n;
            st.last_menv = self.menv_buf[n - 1];
        }

        // The expressions that move.
        const press_moving = s.uses_pressure and !st.pressure.at_rest();
        if (press_moving) st.pressure.run(self.alpha_pressure, self.tau_pressure, self.press_buf[0..n]) else st.pressure.skip(self.alpha_pressure, self.tau_pressure, n);
        const slide_moving = s.uses_slide and !st.slide.at_rest();
        if (slide_moving) st.slide.run(self.alpha_pressure, self.tau_pressure, self.slide_buf[0..n]) else st.slide.skip(self.alpha_pressure, self.tau_pressure, n);
        const bend_moving = !st.bend.at_rest();
        if (bend_moving) st.bend.run(self.alpha_bend, self.tau_bend, self.bend_buf[0..n]);
        const vol_moving = !st.volume.at_rest();
        if (vol_moving) st.volume.run(self.alpha_bend, self.tau_bend, self.vol_buf[0..n]);
        const pan_before = st.pan.now();
        st.pan.skip(self.alpha_bend, self.tau_bend, n);

        // The pressure of the note: its own, the channel's at least.
        if (s.uses_pressure) self.channel_pressure_for();
        if (s.uses_pressure) {
            const own = st.pressure.now();
            if (press_moving or self.channel_pressure_moving) {
                for (0..n) |i| self.press_buf[i] = @max(if (press_moving) self.press_buf[i] else own, self.channel_pressure_buf[i]);
            }
        }
        const press_const = if (s.uses_pressure) @max(st.pressure.now(), self.channel_pressure_buf[n - 1]) else 0.0;
        const press_buffer = s.uses_pressure and (press_moving or self.channel_pressure_moving);

        // The MSEGs listened to: the note's own up to now and this block, or the part's.
        var mseg_view: [mseg.COUNT][]const f32 = undefined;
        var mseg_now: [mseg.COUNT]f32 = [_]f32{0.0} ** mseg.COUNT;
        for (0..mseg.COUNT) |k| {
            if (!s.uses_mseg[k]) continue;
            const m = &s.msegs[k];
            if (m.trigger != .voice) {
                mseg_view[k] = (&self.parts[part]).gbuf[k][0..n];
                mseg_now[k] = (&self.parts[part]).glast[k];
                continue;
            }
            const p = &st.mseg[k];
            const shape = &self.shapes[part][k];
            self.catch_up_mseg(st, part, k);
            const buf = self.mseg_buf[k][0..n];
            p.render(shape, self.mseg_total(m), false, mseg.smooth_step(m.smooth_s, self.sample_rate), buf);
            if (m.bipolar) for (buf) |*x| {
                x.* = x.* * 2.0 - 1.0;
            };
            st.mseg_frame[k] = self.now + n;
            st.last_mseg[k] = buf[n - 1];
            mseg_view[k] = buf;
            mseg_now[k] = buf[n - 1];
        }

        // ── The routes ──
        var cut_moves = false;
        var pitch_moves = false;
        var level_moves = false;
        var cut_const: f32 = drift_oct;
        var pitch_const: f32 = 0.0;
        var level_const: f32 = 0.0;
        var reso_end: f32 = 0.0;
        var pan_end: f32 = 0.0;
        var morph_end: f32 = 0.0;
        // Sample-by-sample parts start at zero.
        if (s.has_cut or fenv_on) @memset(self.cut_oct[0..n], 0.0);
        if (s.has_pitch) @memset(self.pitch_oct[0..n], 0.0);
        if (s.has_level) @memset(self.level_acc[0..n], 0.0);
        for (s.routes[0..s.route_count]) |r| {
            const buf: ?[]const f32 = switch (r.source) {
                SRC_MOD_ENV => self.menv_buf[0..n],
                SRC_PRESSURE => if (press_buffer) self.press_buf[0..n] else null,
                SRC_SLIDE => if (slide_moving) self.slide_buf[0..n] else null,
                SRC_MSEG_FIRST...VOICE_SOURCE_LAST => mseg_view[r.source - SRC_MSEG_FIRST],
                else => null,
            };
            const value: f32 = switch (r.source) {
                SRC_VELOCITY => st.velocity * 2.0 - 1.0,
                SRC_PRESSURE => press_const,
                SRC_SLIDE => st.slide.now() * 2.0 - 1.0,
                SRC_NOTE => std.math.clamp((st.note - 60.0) / 60.0, -1.0, 1.0),
                SRC_RANDOM => st.random,
                SRC_MOD_ENV => st.last_menv,
                SRC_MSEG_FIRST...VOICE_SOURCE_LAST => mseg_now[r.source - SRC_MSEG_FIRST],
                else => 0.0,
            };
            // Slide is bipolar around its middle.
            const bipolar_slide = r.source == SRC_SLIDE;
            const end_value = if (buf) |b| (if (bipolar_slide) b[n - 1] * 2.0 - 1.0 else b[n - 1]) else value;
            switch (r.target) {
                TGT_RESO => reso_end += r.to * end_value * 0.5,
                TGT_PAN => pan_end += r.to * end_value,
                TGT_MORPH => morph_end += r.to * end_value,
                else => {
                    const acc: *[BLOCK]f32 = switch (r.target) {
                        TGT_CUTOFF => &self.cut_oct,
                        TGT_PITCH => &self.pitch_oct,
                        else => &self.level_acc,
                    };
                    const moving = buf != null or r.from != r.to;
                    if (!moving) {
                        switch (r.target) {
                            TGT_CUTOFF => cut_const += r.to * value,
                            TGT_PITCH => pitch_const += r.to * value,
                            else => level_const += r.to * value,
                        }
                        continue;
                    }
                    switch (r.target) {
                        TGT_CUTOFF => cut_moves = true,
                        TGT_PITCH => pitch_moves = true,
                        else => level_moves = true,
                    }
                    const step = (r.to - r.from) * per_frame;
                    for (acc[0..n], 0..) |*a, i| {
                        const amount = r.from + step * @as(f32, @floatFromInt(i + 1));
                        const x = if (buf) |b| (if (bipolar_slide) b[i] * 2.0 - 1.0 else b[i]) else value;
                        a.* += amount * x;
                    }
                },
            }
        }

        // ── Pitch: glide, bend, routes ──
        const glide_on = st.gliding;
        if (glide_on) {
            const inside = mod_envelope.fill_segment(st.glide_from, 0.0, st.glide_len, st.glide_c, st.glide_pos, self.glide_buf[0..n]);
            st.glide_pos += @floatFromInt(n);
            if (inside < n) st.gliding = false;
        }
        const bend_now = st.bend.now();
        const vibrato_on = st.vibrato_on();
        if (vibrato_on) self.render_vibrato(st, self.vibrato_buf[0..n]);
        const own_pitch = glide_on or bend_moving or bend_now != 0.0 or vibrato_on or s.has_pitch;
        var pitch_end: f32 = 0.0;
        if (own_pitch) {
            const pitch_varies = glide_on or bend_moving or vibrato_on or pitch_moves;
            const const_oct = pitch_const * PITCH_PER_AMOUNT + (if (bend_moving) 0.0 else bend_now / 12.0);
            if (pitch_varies) {
                if (!pitch_moves) @memset(self.pitch_oct[0..n], 0.0);
                for (self.pitch_oct[0..n], 0..) |*p, i| {
                    var o = p.* * PITCH_PER_AMOUNT + const_oct;
                    if (glide_on) o += self.glide_buf[i];
                    if (bend_moving) o += self.bend_buf[i] / 12.0;
                    if (vibrato_on) o += self.vibrato_buf[i];
                    p.* = o;
                }
                pitch_end = self.pitch_oct[n - 1];
                // The step of each sample over the step at the end.
                var i: usize = 0;
                const V = @Vector(8, f32);
                while (i + 8 <= n) : (i += 8) {
                    const d = @as(V, self.pitch_oct[i..][0..8].*) - @as(V, @splat(pitch_end));
                    var r = fast_math.exp2_v(8, d);
                    if (ctx.pitch_moving) r *= @as(V, ctx.pitch_ramp[i..][0..8].*);
                    self.ramp[i..][0..8].* = r;
                }
                while (i < n) : (i += 1) {
                    const d: @Vector(1, f32) = @splat(self.pitch_oct[i] - pitch_end);
                    const r = fast_math.exp2_v(1, d)[0];
                    self.ramp[i] = if (ctx.pitch_moving) r * ctx.pitch_ramp[i] else r;
                }
                out.pitch_ramp = &self.ramp;
            } else {
                pitch_end = const_oct;
            }
            out.inc = st.base_inc * std.math.exp2(pitch_end);
        }

        // ── Filter ──
        const kt = ctx.keytrack > 0.0;
        const pitch_varies_now = out.pitch_ramp != null;
        const own_filter = fenv_on or s.has_cut or s.has_reso or (kt and own_pitch and (pitch_varies_now or pitch_end != 0.0));
        if (own_filter) {
            out.filter = true;
            const vel_scale = 1.0 - s.fenv_velocity + s.fenv_velocity * st.velocity;
            const cut_varies = fenv_on or cut_moves;
            // Resonance: a straight line from where the last block left it.
            const reso_from = if (st.fresh) reso_end else st.prev_reso;
            st.prev_reso = reso_end;
            const reso_moves = !ctx.part_static or reso_from != reso_end;
            for (0..n) |i| {
                const along = @as(f32, @floatFromInt(i + 1)) * per_frame;
                self.reso[i] = std.math.clamp(ctx.reso[i] + reso_from + (reso_end - reso_from) * along, 0.0, 1.0);
            }
            // Key tracking along the voice's pitch (the engine's law: k octaves an octave).
            const note_oct = (st.note - 60.0) / 12.0;
            var ratio_moves = false;
            var ratio_const: f32 = 1.0;
            if (kt) {
                if (pitch_varies_now) {
                    ratio_moves = true;
                    var i: usize = 0;
                    const V = @Vector(8, f32);
                    while (i + 8 <= n) : (i += 8) {
                        self.ratio[i..][0..8].* = fast_math.exp2_v(8, @as(V, @splat(ctx.keytrack)) * (@as(V, self.pitch_oct[i..][0..8].*) + @as(V, @splat(note_oct))));
                    }
                    while (i < n) : (i += 1) {
                        self.ratio[i] = std.math.exp2(ctx.keytrack * (self.pitch_oct[i] + note_oct));
                    }
                } else {
                    ratio_const = std.math.exp2(ctx.keytrack * (note_oct + pitch_end));
                }
            }
            if (cut_varies) {
                const fstep = (s.fenv_to - s.fenv_from) * per_frame;
                for (self.cut_oct[0..n], 0..) |*c, i| {
                    var o = c.* + cut_const;
                    if (fenv_on) o += (s.fenv_from + fstep * @as(f32, @floatFromInt(i + 1))) * vel_scale * self.fenv_buf[i];
                    c.* = o;
                }
            }
            const once = ctx.part_static and !cut_varies and !ratio_moves and !reso_moves;
            if (once) {
                const hz = std.math.clamp(ctx.cutoff[0] * ratio_const * std.math.exp2(cut_const), filter_track.CUTOFF_MIN, filter_track.CUTOFF_MAX);
                const r = self.reso[0];
                @memset(self.hz[0..n], hz);
                out.once = true;
                if (ctx.need_svf) self.svf_once = filter.make_voice_coeffs(hz, r, ctx.sample_rate);
                if (ctx.need_ladder) self.ladder_once = ladder.make_coeffs(hz, r, ctx.sample_rate);
            } else {
                if (!cut_varies) @memset(self.cut_oct[0..n], cut_const);
                if (kt and !ratio_moves) @memset(self.ratio[0..n], ratio_const);
                filter_track.cutoff_hz(ctx.cutoff[0..n], self.cut_oct[0..n], if (kt) self.ratio[0..n] else null, self.hz[0..n]);
                if (ctx.need_svf or ctx.need_ladder) filter_track.prewarp(self.hz[0..n], ctx.sample_rate, self.g[0..n]);
                if (ctx.need_svf) filter_track.svf(self.g[0..n], self.reso[0..n], self.svf[0..n]);
                if (ctx.need_ladder) filter_track.ladder_coeffs(self.g[0..n], self.reso[0..n], self.ladder[0..n]);
                filter_track.output_gains(ctx.algo, self.hz[0..n], self.reso[0..n], self.gains[0..n]);
                out.gains = &self.gains;
            }
            out.cutoff_end = self.hz[n - 1];
            out.reso_end = self.reso[n - 1];
        }

        // The morph: as the resonance, a straight line from the last block's.
        if (s.has_morph) {
            const from = if (st.fresh) morph_end else st.prev_morph;
            st.prev_morph = morph_end;
            for (self.morph[0..n], ctx.morph[0..n], 0..) |*m, base, i| {
                const along = @as(f32, @floatFromInt(i + 1)) * per_frame;
                m.* = std.math.clamp(base + from + (morph_end - from) * along, 0.0, 1.0);
            }
            out.morph = &self.morph;
        }

        // ── Level ──
        const amp_glide = st.amp_pos < 1.0;
        const vol_now = st.volume.now();
        if (s.has_level or vol_moving or vol_now != 1.0 or amp_glide) {
            const amp_step = 1.0 / (AMP_GLIDE_S * self.sample_rate);
            for (0..n) |i| {
                var gain = ctx.level_ramp[i];
                if (s.has_level) gain *= std.math.clamp(1.0 + level_const + (if (level_moves) self.level_acc[i] else 0.0), 0.0, 2.0);
                gain *= if (vol_moving) self.vol_buf[i] else vol_now;
                if (st.amp_pos < 1.0) {
                    st.amp_pos = @min(1.0, st.amp_pos + amp_step);
                    gain *= st.amp_from + (1.0 - st.amp_from) * st.amp_pos;
                }
                self.level[i] = gain;
            }
            out.level = &self.level;
        }

        // ── Place ──
        const pan_expr_end = st.pan.now() * 2.0 - 1.0;
        const pan_expr_start = pan_before * 2.0 - 1.0;
        if (s.has_pan or pan_expr_end != 0.0 or pan_expr_start != 0.0) {
            out.pan = true;
            const to = std.math.clamp(pan_end + pan_expr_end, -1.0, 1.0);
            out.pan_from = if (st.fresh) to else st.prev_pan;
            out.pan_to = to;
            st.prev_pan = to;
        }
        st.fresh = false;
        self.live[v] = st.live();
        return out;
    }

    /// The four gains of the place of a stereo voice, as the part's
    /// (engine.zig, make_part_block): from `from` to `to` over the block.
    pub fn pan_law(from: f32, to: f32, frames: usize, ll: []f32, lr: []f32, rl: []f32, rr: []f32) void {
        const step = (to - from) / @as(f32, @floatFromInt(frames));
        var value = from;
        for (0..frames) |i| {
            value += step;
            const left_angle = @max(0.0, value) * (std.math.pi / 2.0);
            const right_angle = (1.0 + @min(0.0, value)) * (std.math.pi / 2.0);
            ll[i] = @cos(left_angle);
            lr[i] = @sin(left_angle);
            rl[i] = @cos(right_angle);
            rr[i] = @sin(right_angle);
        }
    }
};

// ── Tests ─────────────────────────────────────────────────────────────

const testing = std.testing;

fn test_mods() !*VoiceMods {
    const m = try testing.allocator.create(VoiceMods);
    m.* = .{};
    m.init(48_000.0);
    return m;
}

fn snapshot() param.ParamSnapshot {
    return param.ParamSnapshot.init_defaults();
}

fn set_route(snap: *param.ParamSnapshot, slot: usize, src: f64, tgt: f64, amount: f64) void {
    const base = param.MOD_MATRIX_BASE + slot * param.MOD_MATRIX_SLOT_STRIDE;
    snap.values[base] = src;
    snap.values[base + 1] = tgt;
    snap.values[base + 2] = amount;
}

const Ctx = struct {
    cutoff: [BLOCK]f32 = [_]f32{1000.0} ** BLOCK,
    reso: [BLOCK]f32 = [_]f32{0.2} ** BLOCK,
    morph: [BLOCK]f32 = [_]f32{0.3} ** BLOCK,
    pitch: [BLOCK]f32 = [_]f32{1.0} ** BLOCK,
    level: [BLOCK]f32 = [_]f32{1.0} ** BLOCK,

    fn of(self: *const Ctx, keytrack: f32) BlockCtx {
        return .{
            .frames = BLOCK,
            .cutoff = &self.cutoff,
            .reso = &self.reso,
            .morph = &self.morph,
            .part_static = true,
            .pitch_ramp = &self.pitch,
            .pitch_moving = false,
            .level_ramp = &self.level,
            .keytrack = keytrack,
            .algo = .svf,
            .need_svf = true,
            .need_ladder = false,
            .sample_rate = 48_000.0,
        };
    }
};

test "voice mod: nothing of its own at the defaults, and the level is velocity / 127" {
    const m = try test_mods();
    defer testing.allocator.destroy(m);
    var snap = snapshot();
    _ = m.setup_part(0, &snap);
    const amp = m.note_start(3, 0, 60, 100, 0.01);
    try testing.expectEqual(@as(f32, 100.0) / 127.0, amp);
    const ctx = Ctx{};
    const out = m.block(3, 0, &ctx.of(0.0), 0.0);
    try testing.expectEqual(@as(f32, 0.01), out.inc);
    try testing.expect(out.pitch_ramp == null and !out.filter and out.level == null and !out.pan);
}

test "voice mod: two voices of one part each have their velocity in the matrix (#541)" {
    const m = try test_mods();
    defer testing.allocator.destroy(m);
    var snap = snapshot();
    set_route(&snap, 0, SRC_VELOCITY, TGT_CUTOFF, 2.0);
    _ = m.setup_part(0, &snap);
    _ = m.setup_part(0, &snap);
    _ = m.note_start(0, 0, 48, 127, 0.01);
    _ = m.note_start(1, 0, 55, 1, 0.01);
    const ctx = Ctx{};
    const loud = m.block(0, 0, &ctx.of(0.0), 0.0);
    try testing.expect(loud.filter and loud.once);
    const hz_loud = loud.cutoff_end;
    const soft = m.block(1, 0, &ctx.of(0.0), 0.0);
    const hz_soft = soft.cutoff_end;
    // Velocity 127 → +2 octaves, velocity 1 → nearly -2 octaves.
    try testing.expectApproxEqRel(@as(f32, 4000.0), hz_loud, 1e-5);
    try testing.expectApproxEqRel(1000.0 * std.math.exp2(2.0 * (2.0 / 127.0 - 1.0)), hz_soft, 1e-5);
}

test "voice mod: the filter envelope moves the cutoff of its voice sample by sample" {
    const m = try test_mods();
    defer testing.allocator.destroy(m);
    var snap = snapshot();
    snap.values[@intFromEnum(param.ParamID.fenv_amount)] = 3.0;
    snap.values[@intFromEnum(param.ParamID.fenv_attack)] = 0.001;
    snap.values[@intFromEnum(param.ParamID.fenv_decay)] = 0.01;
    snap.values[@intFromEnum(param.ParamID.fenv_sustain)] = 0.5;
    _ = m.setup_part(0, &snap);
    _ = m.note_start(0, 0, 60, 127, 0.01);
    const ctx = Ctx{};
    // Attack 48 samples to +3 octaves, then down to +1.5 in 480.
    var peak: f32 = 0.0;
    for (0..8) |_| {
        const out = m.block(0, 0, &ctx.of(0.0), 0.0);
        try testing.expect(out.filter and !out.once);
        for (m.hz[0..BLOCK]) |h| peak = @max(peak, h);
        m.advance(BLOCK);
        _ = m.setup_part(0, &snap);
    }
    try testing.expectApproxEqRel(@as(f32, 8000.0), peak, 1e-4);
    const settled = m.block(0, 0, &ctx.of(0.0), 0.0);
    try testing.expectApproxEqRel(1000.0 * std.math.exp2(@as(f32, 1.5)), settled.cutoff_end, 1e-4);
}

test "voice mod: each voice has a morph of its own, going in a line from block to block" {
    const m = try test_mods();
    defer testing.allocator.destroy(m);
    var snap = snapshot();
    set_route(&snap, 0, SRC_VELOCITY, TGT_MORPH, 0.5);
    _ = m.setup_part(0, &snap);
    _ = m.note_start(0, 0, 60, 127, 0.01);
    _ = m.note_start(1, 0, 64, 0, 0.0125);
    const ctx = Ctx{}; // the part's morph at 0.3
    for ([_]usize{ 0, 1 }, [_]f32{ 0.8, 0.0 }) |v, want| {
        const out = m.block(v, 0, &ctx.of(0.0), 0.0);
        try testing.expect(!out.filter);
        for (out.morph.?) |x| try testing.expectApproxEqAbs(want, x, 1e-6);
    }
    m.advance(BLOCK);
    // The amount turned down to 0.25: half the way by the middle of the block.
    set_route(&snap, 0, SRC_VELOCITY, TGT_MORPH, 0.25);
    m.changed(0);
    _ = m.setup_part(0, &snap);
    const out = m.block(0, 0, &ctx.of(0.0), 0.0);
    try testing.expectApproxEqAbs(@as(f32, 0.8 - 0.125), out.morph.?[BLOCK / 2 - 1], 1e-5);
    try testing.expectApproxEqAbs(@as(f32, 0.55), out.morph.?[BLOCK - 1], 1e-5);
}

test "voice mod: a glide goes from the note before to the note in its time, and arrives" {
    const m = try test_mods();
    defer testing.allocator.destroy(m);
    var snap = snapshot();
    snap.values[@intFromEnum(param.ParamID.glide_time)] = 0.01; // 480 samples
    snap.values[@intFromEnum(param.ParamID.glide_curve)] = 0.0;
    _ = m.setup_part(0, &snap);
    m.assign(0, 0, 72, 100, .{ .glide_from = 60.0 });
    _ = m.note_start(0, 0, 72, 100, 0.02);
    const ctx = Ctx{};
    const first = m.block(0, 0, &ctx.of(0.0), 0.0);
    // A straight line in octaves: after 128 of 480 samples, 1 - 128/480 of an octave below.
    try testing.expectApproxEqRel(0.02 * std.math.exp2(-(1.0 - 128.0 / 480.0)), first.inc, 1e-5);
    try testing.expect(first.pitch_ramp != null);
    m.advance(BLOCK);
    var last: Out = undefined;
    for (0..3) |_| {
        last = m.block(0, 0, &ctx.of(0.0), 0.0);
        m.advance(BLOCK);
    }
    try testing.expectEqual(@as(f32, 0.02), last.inc);
    try testing.expect(!m.voices[0].gliding);
}

test "voice mod: a host's tuning bends its note only, and the bend glides there" {
    const m = try test_mods();
    defer testing.allocator.destroy(m);
    var snap = snapshot();
    _ = m.setup_part(0, &snap);
    _ = m.note_start(0, 0, 60, 100, 0.01);
    _ = m.note_start(1, 0, 64, 100, 0.0125);
    m.set_expression(0, .tuning, 2.0);
    const ctx = Ctx{};
    var out: Out = undefined;
    for (0..20) |_| {
        out = m.block(0, 0, &ctx.of(0.0), 0.0);
        m.advance(BLOCK);
    }
    try testing.expectApproxEqRel(0.01 * std.math.exp2(@as(f32, 2.0 / 12.0)), out.inc, 1e-5);
    const other = m.block(1, 0, &ctx.of(0.0), 0.0);
    try testing.expectEqual(@as(f32, 0.0125), other.inc);
}

test "voice mod: velocity curve and level" {
    try testing.expectEqual(@as(f32, 0.5), VoiceMods.velocity_curve(0.5, 0.0));
    try testing.expectApproxEqRel(std.math.pow(f32, 0.5, 0.25), VoiceMods.velocity_curve(0.5, 1.0), 1e-6);
    try testing.expectApproxEqRel(std.math.pow(f32, 0.5, 4.0), VoiceMods.velocity_curve(0.5, -1.0), 1e-6);
    try testing.expectEqual(@as(f32, 1.0), VoiceMods.amplitude_of(0.2, 0.0));
    try testing.expectApproxEqRel(@as(f32, 0.6), VoiceMods.amplitude_of(0.2, 0.5), 1e-6);
}

test "voice mod: the pan law is the part's" {
    var a: [4][BLOCK]f32 = undefined;
    VoiceMods.pan_law(-0.3, 0.8, BLOCK, &a[0], &a[1], &a[2], &a[3]);
    for (0..BLOCK) |i| {
        // Equal power on each channel's own way.
        try testing.expectApproxEqAbs(@as(f32, 1.0), a[0][i] * a[0][i] + a[1][i] * a[1][i], 1e-6);
        try testing.expectApproxEqAbs(@as(f32, 1.0), a[2][i] * a[2][i] + a[3][i] * a[3][i], 1e-6);
    }
}

test "voice mod (review F8): a source of the voices on the frame runs the voices" {
    const m = try test_mods();
    defer testing.allocator.destroy(m);
    var snap = snapshot();
    set_route(&snap, 0, SRC_MOD_ENV, 5.0, 1.0);
    const s = m.setup_part(0, &snap);
    try testing.expect(s.active and s.uses_menv and s.route_count == 0);
}
