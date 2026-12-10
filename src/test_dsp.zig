// Test-only root file: imports ONLY DSP modules (no IO/audio/WebKit).
// Compiles 10x faster because no system library linking needed.
// Usage: zig build test-dsp -- -Dtest-filter="LFO-A"

comptime {
    // DSP modules with tests
    _ = @import("dsp/oscillator.zig");
    _ = @import("dsp/voice.zig");
    _ = @import("dsp/warp.zig");
    _ = @import("dsp/lfo.zig");
    _ = @import("dsp/filter.zig");
    _ = @import("dsp/envelope.zig");
    _ = @import("dsp/mod_matrix.zig");
    _ = @import("dsp/chaos.zig");
    _ = @import("dsp/env_follower.zig");
    _ = @import("dsp/effects/delay.zig");
    _ = @import("engine/param.zig");
    _ = @import("engine/param_smooth.zig");
    _ = @import("engine/tables.zig");
    _ = @import("engine/tables_adaa.zig");
    _ = @import("engine/engine.zig");
    _ = @import("dsp/quality.zig");
    _ = @import("dsp/utilities/oversampling.zig");
    _ = @import("dsp/utilities/fast_math.zig");
    _ = @import("dsp/utilities/fractional_delay.zig");
}
