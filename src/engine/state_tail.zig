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
