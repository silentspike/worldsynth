//! The motion of a layer from power-up or a System Reset to its first note
//! (#513): the sweeps of chorus and phaser, the delay's modulation and wow,
//! the reverb's line modulation, the layer's LFOs and its chaos wait at
//! their start until a voice sounds on the layer's bus, and the chorus
//! sleeps until then.
//!
//! Over the WebSocket a patch, and with it the chorus mix, is set some
//! 100 ms before the note. The chorus woke then and swept on, and how far
//! it had come at the note depended on how long the note took: two golden
//! takes of silky_pad came out -42 dB apart from 16 ms on, the same patch
//! without its chorus 0 apart. An LFO in FREE mode ran on from the reset
//! the same way (phaser_motion_pad -55 to -69 dB apart throughout).
//!
//! `part` is the engine's Part: these read and set its fields; engine.zig
//! only calls them.

const clear_ahead = @import("clear_ahead.zig");

/// A layer as at power-up: its motion at its start and waiting; chorus,
/// delay and reverb empty and at rest. The lines of delay and reverb held
/// the tail of the take before and made the next one differ from its first
/// sample (7.5e-5 with the reverb at 0.4, by how long the tail had had to
/// fade); a reset comes after All Sound Off.
pub fn reset(part: anytype, sample_rate: f32) void {
    part.chorus.reset_motion();
    // At rest, as at power-up: its next use wakes it the way the first
    // one did (its wet part from nothing, its hold).
    part.chorus_resting = true;
    part.phaser.reset_motion(sample_rate);
    part.delay_stereo.reset_motion();
    part.delay_resting = true;
    part.dly_glide = .{};
    part.dly_onset = .{};
    part.reverb.reset_motion();
    clear_ahead.effects(part);
    part.reverb_resting = true;
    part.rev_glide = .{};
    part.rev_onset = .{};
    // It held the offset of the sound before; the next one would begin with it.
    part.driven_offset = .{};
    // The LFOs and the chaos as well: `hold` puts them there only in a full
    // block, and an engine at rest runs none before the next note. They began
    // that note wherever they had stood when it came to rest.
    part.lfo_pool.restart_all();
    part.chaos_osc.restart();
    part.motion_waits = true;
}

/// Everything that moves by itself back at its start (after a block in
/// which no voice sounded since power-up or a reset). Everything else runs
/// as before.
fn hold(part: anytype, sample_rate: f32) void {
    part.lfo_pool.restart_all();
    part.chaos_osc.restart();
    part.chorus.restart_sweep();
    part.phaser.reset_motion(sample_rate);
    part.delay_stereo.reset_motion();
    part.reverb.reset_motion();
}

/// After the layer's chain: the first voice on the bus ends the wait;
/// without one the motion goes back to its start.
pub fn after_chain(part: anytype, voice_on_the_bus: bool, sample_rate: f32) void {
    if (!part.motion_waits) return;
    if (voice_on_the_bus) part.motion_waits = false else hold(part, sample_rate);
}

/// Whether the chorus stays asleep this block: it would wake when the patch
/// sets its mix and fade in from then, and the note would find it further
/// on the later it came.
pub fn chorus_sleeps(part: anytype) bool {
    return part.chorus_resting and part.motion_waits and !part.voice_on_bus;
}

/// Whether a block at rest leaves the layer's LFOs where they are (they
/// wait for the first note, as a full block holds them).
pub fn lfos_wait(part: anytype) bool {
    return part.motion_waits;
}
