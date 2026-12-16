//! What a saved state carries after the scenes (clap_state.Tail): the MSEG
//! shapes ("WSMS"), the sequencer patterns ("WSSQ") and the files of the
//! sample engines ("WSSM", #530) and the tuning ("WSTU", #535), one after
//! the other. The standalone's
//! presets, the plugin's state and the offline renderer of the presets all
//! write and read it here, the same way.

const std = @import("std");
const engine_mod = @import("engine.zig");
const sample_paths = @import("sample_paths.zig");

const Engine = engine_mod.Engine;

/// The tail of `eng` into `out`; the bytes written.
pub fn write(eng: *Engine, out: []u8) usize {
    const shapes = eng.mod_shapes.write_section(out);
    const patterns = eng.seq_patterns.write_section(out[shapes..]);
    const paths = eng.sample_paths.write_section(out[shapes + patterns ..]);
    return shapes + patterns + paths + eng.tuning.store.write_section(out[shapes + patterns + paths ..]);
}

/// Whether an oscillator that the tail in `bytes`, read into `eng`, names a
/// sample file for plays none: the file could not be read. The sections
/// begin alike: a name, a version (u16), the length of what follows (u32).
pub fn lacksFile(eng: *Engine, bytes: []const u8) bool {
    var at: usize = 0;
    while (at + 10 <= bytes.len and !std.mem.eql(u8, bytes[at..][0..4], &sample_paths.MAGIC))
        at +|= 10 + @as(usize, std.mem.readInt(u32, bytes[at + 6 ..][0..4], .little));
    var paths: sample_paths.Paths = undefined;
    _ = sample_paths.read_paths(bytes[@min(at, bytes.len)..], &paths);
    for (paths, 0..) |row, layer| for (row, 0..) |p, osc| {
        if (p.len > 0 and eng.part_at(layer).samples[osc].current.load(.seq_cst) == null) return true;
    };
    return false;
}

/// The tail in `bytes` into `eng`. A section missing (an older state) gives
/// its defaults: the default shapes, empty patterns, no sample files,
/// standard tuning. The
/// sample files are read from disk here, off the audio thread.
pub fn read(eng: *Engine, bytes: []const u8) void {
    const shapes = eng.mod_shapes.read_section(bytes);
    const patterns = eng.seq_patterns.read_section(bytes[@min(shapes, bytes.len)..]);
    var paths: sample_paths.Paths = undefined;
    const after = bytes[@min(shapes + patterns, bytes.len)..];
    const taken = sample_paths.read_paths(after, &paths);
    eng.load_sample_paths(&paths);
    _ = eng.tuning.store.read_section(after[@min(taken, after.len)..]);
}
