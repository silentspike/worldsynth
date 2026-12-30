//! What a reset empties, a piece a block.
//!
//! A System Reset (INIT, a new patch) and the host's reset give back empty
//! delays and reverbs and the material the granular and spectral engines
//! begin with. For four layers these are up to 13 MB, and all of it was
//! written in the block the reset came in, on the audio thread: 0.75 to 1.1 ms,
//! longer than a period of 32 samples lasts.
//!
//! Now the reset only marks what is old, and every block clears a piece.
//! Nothing old is ever heard, however soon the next note comes: a delay reads
//! what is marked as nothing (StereoDelay.clear_later), a reverb clears its
//! rest before it runs (FdnReverb.clear_later), and the live source is made
//! whole before it is read (`finish_source`).
//!
//! `part` is the engine's Part, `eng` the engine: engine.zig only calls these.

const std = @import("std");
const builtin = @import("builtin");

/// How much a block clears for each of its frames. 13 MB are gone after
/// 0.3 s at 48 kHz, and a block of 32 frames writes 32 KiB, 3 to 4 us.
const BYTES_PER_FRAME: usize = 1024;

/// The delay and the reverb of a layer hold nothing from here on.
pub fn effects(part: anytype) void {
    part.delay_stereo.clear_later();
    part.reverb.clear_later();
    part.clearing = true;
}

/// The live source of a layer is its seed again from here on: only what the
/// layer wrote since the last time differs from it, up to where it writes,
/// or all of it once it went round.
pub fn source(part: anytype) void {
    const written: u32 = if (part.live_wrapped) part.live_source.len else part.live_write_pos;
    part.source_stale = @max(part.source_stale, written);
    part.live_write_pos = 0;
    part.live_recorder.count = 0;
    part.live_wrapped = false;
    part.clearing = true;
}

/// Before the live source of a layer is read: the rest of it.
pub noinline fn finish_source(part: anytype, seed: []const f32) void {
    _ = step_source(part, seed, part.live_source.len);
}

/// Up to `samples` of the source, from its end down to where the layer has
/// written again since. Returns how many it copied.
fn step_source(part: anytype, seed: []const f32, samples: usize) usize {
    const from: usize = if (part.live_wrapped) part.source_stale else part.live_write_pos;
    if (part.source_stale <= from) {
        part.source_stale = 0;
        return 0;
    }
    const to = @max(part.source_stale -| samples, from);
    const count = part.source_stale - to;
    @memcpy(part.live_source[to..part.source_stale], seed[to..part.source_stale]);
    part.source_stale = if (to == from) 0 else @intCast(to);
    return count;
}

/// At the start of a block of `frames`: the next piece.
pub inline fn step(eng: anytype, frames: usize) void {
    for (&eng.parts) |*part| {
        if (part.clearing) return clear(eng, frames * BYTES_PER_FRAME);
    }
}

/// All of it at once: off the audio thread, and for tests.
pub fn finish(eng: anytype) void {
    clear(eng, std.math.maxInt(usize));
}

noinline fn clear(eng: anytype, bytes: usize) void {
    var left = bytes;
    for (&eng.parts) |*part| {
        if (!part.clearing) continue;
        left -|= @sizeOf(f32) * step_source(part, &eng.granular_seed, left / @sizeOf(f32));
        left -|= part.delay_stereo.clear_step(left);
        left -|= part.reverb.clear_step(left);
        if (left == 0) break;
        part.clearing = false;
    }
    if (builtin.is_test) eng.test_cleared = bytes - left;
}
