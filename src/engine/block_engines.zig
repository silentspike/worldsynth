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
    // The string's length before it is struck: the strike fills it. (Under a
    // pitch that moves the glide below sets it.)
    if (note_started or pitch == null) engine.set_frequency(if (pitch) |p| frequency_hz * p[0] else frequency_hz);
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
    // The pitch moves (bend, glide): the length of the string is set exactly
    // every PITCH_STEP samples, more often where it moves far, and glides
    // between them sample by sample (the allpass coefficient in a straight
    // line, an addition a sample). Set alone, without the glide, it was a
    // staircase in the loop's delay.
    var at: usize = 0;
    while (at < out.len) {
        const most = @min(PITCH_STEP, out.len - at);
        const from = frequency_hz * ramp_at(ramp, at);
        const n = engine.glide_steps(from, frequency_hz * ramp_at(ramp, at + most), most);
        engine.glide(from, frequency_hz * ramp_at(ramp, at + n), n);
        for (out[at..][0..n]) |*v| v.* = engine.process_sample();
        at += n;
    }
}

/// The ramp at sample `i`; past its last sample it goes on as it went.
fn ramp_at(ramp: []const f32, i: usize) f32 {
    const last = ramp.len - 1;
    if (i <= last or last == 0) return ramp[@min(i, last)];
    return ramp[last] + (ramp[last] - ramp[last - 1]) * @as(f32, @floatFromInt(i - last));
}

pub fn render_formant_engine_block(
    engine: *formant_engine_mod.FormantEngine,
    frequency_hz: f32,
    pitch: ?[]const f32,
    /// The same without an LFO at audio rate: its loudness follows this.
    slow: ?[]const f32,
    note_started: bool,
    out: []f32,
) void {
    if (note_started) engine.start();
    engine.set_note(frequency_hz);
    engine.set_morph(.a, .e, 0.35);
    // Its exciter follows the part's pitch sample by sample (#530).
    engine.process(out, pitch, slow);
}

/// The spectral oscillator of a voice: the phase vocoder over the layer's
/// live source (spectral.zig, #530).
pub const SpectralRuntimeState = struct {
    vocoder: spectral_mod.PhaseVocoder,

    pub fn init() SpectralRuntimeState {
        return .{ .vocoder = spectral_mod.PhaseVocoder.init() };
    }

    pub fn reset(self: *SpectralRuntimeState) void {
        self.vocoder.reset();
    }
};

/// The live source of a layer as the spectral oscillator reads it: the
/// ring and where it is written next.
pub const LiveSource = struct {
    samples: *const [granular_mod.SOURCE_SIZE]f32,
    write_pos: u32,
};

/// The last FFT_SIZE samples of the source.
fn fill_live_source_frame(source: *const LiveSource, out: *[spectral_mod.FFT_SIZE]f32) void {
    const source_len: usize = granular_mod.SOURCE_SIZE;
    const start = (source_len + @as(usize, @intCast(source.write_pos)) - spectral_mod.FFT_SIZE) % source_len;
    for (0..spectral_mod.FFT_SIZE) |i| {
        out[i] = source.samples[(start + i) % source_len];
    }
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
