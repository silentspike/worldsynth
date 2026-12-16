//! The engines of an oscillator that render a block at a time beside the
//! voice loop (#530): the physical string, the formant voice and the
//! spectral oscillator, each following the part's pitch; the key of the
//! granular and spectral oscillators; the FM engine of each oscillator.
//! engine.zig calls them; the DSP itself is under dsp/engines/.

const std = @import("std");
const physical_engine_mod = @import("../dsp/engines/physical.zig");
const formant_engine_mod = @import("../dsp/engines/formant_engine.zig");
const spectral_mod = @import("../dsp/engines/spectral.zig");
const granular_mod = @import("../dsp/engines/granular.zig");
const fm_mod = @import("../dsp/engines/fm_engine.zig");

pub const BLOCK_SIZE: usize = 128;

fn excite_physical_engine(engine: *physical_engine_mod.PhysicalEngine, amplitude: f32, color: f32) void {
    switch (engine.*) {
        .karplus => |*model| model.excite_color(amplitude, color),
        .strike => |*model| model.strike(amplitude, 0.55),
        .bow => |*model| model.set_bow(0.5, amplitude),
        .blow => |*model| model.set_blow(amplitude, 0.5),
    }
}

/// How often a block engine that cannot take its pitch sample by sample
/// (the string's delay line) takes it from the part's pitch ramp (#530).
pub const PITCH_STEP: usize = 16;

/// `out` holds the frames that are heard, up to a block of them: what is
/// rendered beyond them would be missing from the next block.
pub fn render_physical_block(
    engine: *physical_engine_mod.PhysicalEngine,
    frequency_hz: f32,
    pitch: ?[]const f32,
    note_started: bool,
    /// The color of the pluck's burst, phys_excite_color: 0 white, 1 1/k.
    color: f32,
    out: []f32,
) void {
    // The string's length before it is struck: the strike fills it.
    engine.set_frequency(if (pitch) |p| frequency_hz * p[@min(PITCH_STEP / 2, p.len - 1)] else frequency_hz);
    engine.set_damping(0.9975);
    if (note_started) excite_physical_engine(engine, physical_engine_mod.PLUCK_AMPLITUDE, color);
    // At the saw's loudness: the make-up of the burst it was plucked
    // with (PLUCK_LEVEL for a white one).
    const level = engine.level();
    defer for (out) |*v| {
        v.* *= level;
    };
    const ramp = pitch orelse {
        engine.process_block(out);
        return;
    };
    // The pitch moves (bend, glide): the length of the string follows it
    // every PITCH_STEP samples, at the middle of each step, instead of
    // jumping once a block (#530).
    var at: usize = 0;
    while (at < out.len) : (at += PITCH_STEP) {
        engine.set_frequency(frequency_hz * ramp[@min(at + PITCH_STEP / 2, ramp.len - 1)]);
        for (out[at..@min(at + PITCH_STEP, out.len)]) |*v| v.* = engine.process_sample();
    }
}

pub fn render_formant_engine_block(
    engine: *formant_engine_mod.FormantEngine,
    frequency_hz: f32,
    pitch: ?[]const f32,
    note_started: bool,
    out: []f32,
) void {
    if (note_started) engine.start();
    engine.set_note(frequency_hz);
    engine.set_morph(.a, .e, 0.35);
    // Its exciter follows the part's pitch sample by sample (#530).
    engine.process(out, pitch);
}

/// The spectral oscillator of a voice: the phase vocoder over the layer's
/// live source (spectral.zig, #530).
pub const SpectralRuntimeState = struct {
    vocoder: spectral_mod.PhaseVocoder,

    pub fn init(sample_rate: f32) SpectralRuntimeState {
        return .{ .vocoder = spectral_mod.PhaseVocoder.init(sample_rate) };
    }

    pub fn reset(self: *SpectralRuntimeState) void {
        self.vocoder.reset();
    }
};

/// The source of a layer as the spectral oscillator reads it: a ring, and the
/// place in it that belongs to the first sample of the block.
pub const LiveSource = struct {
    samples: *const [granular_mod.SOURCE_SIZE]f32,
    write_pos: u32,
    /// The place goes on with the samples of the block; it stands where
    /// nothing is being recorded because the layer is silent.
    moves: bool = true,
    /// What a block sounds like is recorded when it is done: a frame that
    /// begins inside one has to wait for it, so all of them do, by a block.
    late: u32 = 0,
};

/// The last FFT_SIZE samples of the source at sample `done` of the block.
fn fill_live_source_frame(source: *const LiveSource, done: usize, out: *[spectral_mod.FFT_SIZE]f32) void {
    const source_len: usize = granular_mod.SOURCE_SIZE;
    const on = if (source.moves) done else 0;
    const start = (source_len + @as(usize, source.write_pos) + on - source.late - spectral_mod.FFT_SIZE) % source_len;
    // In one piece, or in two where the ring goes round inside the frame.
    const first = @min(source_len - start, @as(usize, spectral_mod.FFT_SIZE));
    @memcpy(out[0..first], source.samples[start..][0..first]);
    @memcpy(out[first..], source.samples[0 .. spectral_mod.FFT_SIZE - first]);
}

/// The pitch at which the granular and spectral engines play their source
/// as it is: C4. Other keys transpose it (#530).
pub const KEY_ROOT_HZ: f32 = 261.6256;

/// The semitones from C4 of an oscillator at `inc` cycles a sample.
pub fn key_semitones(inc: f32, sample_rate: f32) f32 {
    const hz = inc * sample_rate;
    if (!(hz > 0.0)) return 0.0;
    return 12.0 * std.math.log2(hz / KEY_ROOT_HZ);
}

pub fn render_spectral_block(
    source: LiveSource,
    state: *SpectralRuntimeState,
    freeze_enabled: bool,
    blur_amount: f32,
    shift_semitones: f32,
    out: []f32,
) void {
    state.vocoder.render(&source, fill_live_source_frame, freeze_enabled, blur_amount, shift_semitones, out);
}

/// The FM engines of a voice for this block: each oscillator on FM its own
/// engine at its own pitch (`base_hz` times its multiple and the drift), the FM patch the
/// layer's, the same for all three. Their pitches, which the loop moves
/// sample by sample along the part's pitch (0 for an oscillator not on FM).
pub fn configure_fm(
    fms: *[3]fm_mod.FmEngine,
    is_fm: [3]bool,
    base_hz: f32,
    mults: [3]f32,
    drift: f32,
    ratio: [3]f32,
    level: [3]f32,
    matrix: [3][3]f32,
) [3]f32 {
    var hz: [3]f32 = .{ 0.0, 0.0, 0.0 };
    inline for (0..3) |o| {
        if (is_fm[o]) {
            const fm = &fms[o];
            hz[o] = base_hz * mults[o] * drift;
            fm.set_note(hz[o]);
            inline for (0..3) |op| {
                fm.set_ratio(@as(u2, @intCast(op)), ratio[op]);
                fm.set_level(@as(u2, @intCast(op)), level[op]);
                inline for (0..3) |dst| {
                    fm.set_matrix(@as(u2, @intCast(op)), @as(u2, @intCast(dst)), matrix[op][dst]);
                }
            }
        }
    }
    return hz;
}
