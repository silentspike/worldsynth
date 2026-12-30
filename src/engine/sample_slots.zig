//! The sample engine of each oscillator, as the engine holds it (#530):
//! the file handed from the loader to the audio thread, its controls read
//! from a block's parameters, the notes playing it, and the files of a
//! saved state. The DSP of the engine itself is dsp/engines/sampler.zig.

const std = @import("std");
const param = @import("param.zig");
const handoff = @import("handoff.zig");
const audio_in_mod = @import("audio_in.zig");
const sample_paths_mod = @import("sample_paths.zig");
const sampler_mod = @import("../dsp/engines/sampler.zig");

pub const OSCS = 3;

/// The file of one oscillator, loaded off the audio thread and handed over
/// to it (handoff.zig, the order fixed in #613).
pub const Slot = handoff.Handoff(sampler_mod.Sample, sampler_mod.Sample.destroy);
pub const Slots = [OSCS]Slot;

/// Where each note of a voice is in the file of each oscillator.
pub const Voices = [OSCS]sampler_mod.Voice;

/// What a block of a layer plays: the files of its oscillators on the
/// sample engine (null: none loaded or not on it) and their controls.
pub const Block = struct {
    samples: [OSCS]?*const sampler_mod.Sample,
    settings: [OSCS]sampler_mod.Settings,
    /// Another file than in the block before: a note that still plays goes
    /// on in it from its start.
    changed: [OSCS]bool = .{ false, false, false },
    /// The oscillators on the sample engine.
    plays: [OSCS]bool,
    /// Those that were not on it in the block before, or had no file: a note
    /// that sounds plays the file from its start. Where its voice stood in a
    /// file is from a note before, or nowhere (the voices of a new engine are
    /// zero bytes, and that ran backwards out of the file: silence).
    begins: [OSCS]bool = .{ false, false, false },

    /// The audio thread, once a block, over the block before: the file of
    /// each oscillator whose engine is the sample engine, named as read
    /// until the next block (handoff.zig); the others are left alone. A file
    /// that has come since is taken where `silent` says that no voice is
    /// heard; until then the one before plays on.
    pub fn take(self: *Block, slots: *Slots, wanted: [OSCS]bool, silent: bool, snap: *const param.ParamSnapshot) void {
        self.settings = settings(snap);
        for (0..OSCS) |i| {
            const played = self.plays[i];
            self.begins[i] = false;
            self.plays[i] = wanted[i];
            self.samples[i] = null;
            self.changed[i] = false;
            if (!wanted[i]) continue;
            const h = &slots[i];
            const before = h.held();
            self.samples[i] = if (silent) h.take() else before;
            self.changed[i] = self.samples[i] != @as(?*const sampler_mod.Sample, before);
            self.begins[i] = !played or (before == null and self.changed[i]);
        }
    }
};

/// The audio thread: whether a file waits for an oscillator that plays the
/// sample engine.
pub fn waiting(slots: *const Slots, plays: [OSCS]bool) bool {
    for (plays, slots) |play, *h| {
        if (play and h.waiting()) return true;
    }
    return false;
}

/// The controls of the sample engine of the three oscillators.
pub fn settings(snap: *const param.ParamSnapshot) [OSCS]sampler_mod.Settings {
    const P = param.ParamID;
    const first = [OSCS]P{ .osc1_smp_root, .osc2_smp_root, .osc3_smp_root };
    var out: [OSCS]sampler_mod.Settings = undefined;
    for (first, &out) |id, *o| {
        const v = snap.values[@intFromEnum(id)..][0..6];
        o.* = .{
            .root = @floatCast(std.math.clamp(v[0], 0.0, 127.0)),
            .start = std.math.clamp(v[1], 0.0, 1.0),
            .loop = @enumFromInt(@as(u2, @intFromFloat(std.math.clamp(@round(v[2]), 0.0, 2.0)))),
            .loop_start = std.math.clamp(v[3], 0.0, 1.0),
            .loop_end = std.math.clamp(v[4], 0.0, 1.0),
            .xfade = std.math.clamp(v[5], 0.0, 0.5),
        };
    }
    return out;
}

/// One voice's block of the sample engine on the oscillators that are on
/// it: each file at its oscillator's pitch (`incs`, cycles a sample),
/// sample by sample along `pitch` where the pitch moves; silence where no
/// file is loaded.
pub fn render(
    voices: *Voices,
    block: *const Block,
    is_sample: [OSCS]bool,
    incs: [OSCS]f32,
    engine_rate: f32,
    note_started: bool,
    pitch: ?[]const f32,
    out: anytype,
    frames: usize,
) void {
    inline for (0..OSCS) |o| {
        if (is_sample[o]) {
            const play = &voices[o];
            if (block.samples[o]) |sample| {
                if (note_started or block.begins[o] or (block.changed[o] and !play.done)) play.start(sample, block.settings[o]);
                const step = sampler_mod.step_for(sample, block.settings[o], incs[o], engine_rate);
                sampler_mod.render(play, sample, block.settings[o], step, pitch, out[o][0..frames]);
            } else {
                play.done = true;
                @memset(out[o][0..frames], 0.0);
            }
        }
    }
}

pub const Loaded = struct { frames: usize, rate: u32 };

/// Off the audio thread: the WAV file at `path` into `slot`, at any rate,
/// and its path into `paths`; null: none. Its length and its rate, or why
/// not.
pub fn load(slot: *Slot, paths: *sample_paths_mod.PathStore, layer: usize, osc: usize, path: ?[]const u8) audio_in_mod.LoadError!Loaded {
    const allocator = std.heap.page_allocator;
    const p = path orelse {
        paths.loading.lock();
        defer paths.loading.unlock();
        slot.set(allocator, null);
        paths.set(layer, osc, null, .{});
        return .{ .frames = 0, .rate = 0 };
    };
    const clip = try audio_in_mod.load_wav(allocator, p, null);
    defer audio_in_mod.free_clip(allocator, clip);
    const sample = sampler_mod.Sample.build(allocator, clip.samples, clip.rate) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Empty => return error.Empty,
    };
    // Read before it is handed over: the next load may free it from there on.
    const loaded: Loaded = .{ .frames = sample.frames, .rate = clip.rate };
    paths.loading.lock();
    defer paths.loading.unlock();
    slot.set(allocator, sample);
    paths.set(layer, osc, p, .{ .frames = loaded.frames, .rate = loaded.rate });
    return loaded;
}

/// Off the audio thread: the files of a saved state into the sample engines
/// of `eng` (its `set_sample_file`), every oscillator the state names none
/// for emptied.
pub fn load_paths(eng: anytype, paths: *const sample_paths_mod.Paths) void {
    for (paths, 0..) |row, layer| for (row, 0..) |p, osc| restore(eng, layer, osc, p.text());
}

/// Off the audio thread: the file a state or a step of the history names
/// for one oscillator (empty: none). One that cannot be read leaves its
/// oscillator silent, is said so and keeps its path as missing: a project
/// opened without its drive and saved again lost the path before.
pub fn restore(eng: anytype, layer: usize, osc: usize, path: []const u8) void {
    const wanted: ?[]const u8 = if (path.len == 0) null else path;
    _ = eng.set_sample_file(layer, osc, wanted) catch |err| {
        std.debug.print("sample engine: {s} (layer {d}, oscillator {d}) not loaded: {s}\n", .{ path, layer, osc, @errorName(err) });
        if (err == error.OutOfRange) return;
        // Silent and named in one step: a file loaded meanwhile comes before it or after it, whole.
        eng.sample_paths.loading.lock();
        defer eng.sample_paths.loading.unlock();
        eng.part_at(layer).samples[osc].set(std.heap.page_allocator, null);
        eng.sample_paths.set(layer, osc, path, .{ .missing = true });
    };
}

pub fn deinit(slots: *Slots) void {
    for (slots) |*h| h.deinit(std.heap.page_allocator);
}
