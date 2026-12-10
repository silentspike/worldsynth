const std = @import("std");
const param = @import("param.zig");
const eq_mod = @import("../dsp/effects/eq.zig");
const eq_classic_mod = @import("../dsp/effects/eq_classic.zig");

// ── The master EQ's parameters (#483) ───────────────────────────────
// Gain 88 + band (dB), frequency 662 + band (Hz), Q 670 + band, the first
// band as a low shelf (678) and the last as a high shelf (679), read once a
// block from the engine's own snapshot. The EQ glides to what it is given.

const GAIN: usize = @intFromEnum(param.ParamID.eq_band_0_gain);
const FREQ: usize = @intFromEnum(param.ParamID.eq_band_0_freq);
const Q: usize = @intFromEnum(param.ParamID.eq_band_0_q);
const LOW_SHELF: usize = @intFromEnum(param.ParamID.eq_low_shelf);
const HIGH_SHELF: usize = @intFromEnum(param.ParamID.eq_high_shelf);
const DESIGN: usize = @intFromEnum(param.ParamID.eq_design);

comptime {
    // The bands' parameters lie in a row each.
    for (0..eq_mod.NUM_BANDS) |b| {
        const gain: param.ParamID = @enumFromInt(GAIN + b);
        const freq: param.ParamID = @enumFromInt(FREQ + b);
        const q: param.ParamID = @enumFromInt(Q + b);
        const index = std.fmt.comptimePrint("{d}", .{b});
        if (!std.mem.eql(u8, @tagName(gain), "eq_band_" ++ index ++ "_gain")) @compileError("eq gains not in a row");
        if (!std.mem.eql(u8, @tagName(freq), "eq_band_" ++ index ++ "_freq")) @compileError("eq frequencies not in a row");
        if (!std.mem.eql(u8, @tagName(q), "eq_band_" ++ index ++ "_q")) @compileError("eq Qs not in a row");
    }
}

/// The EQ set to what the parameters say.
pub fn configure(eq: *eq_mod.EQ, values: *const [param.PARAM_COUNT]f64) void {
    for (0..eq_mod.NUM_BANDS) |b| {
        eq.set_band(b, @floatCast(values[GAIN + b]));
        eq.set_freq(b, @floatCast(values[FREQ + b]));
        eq.set_q(b, @floatCast(values[Q + b]));
    }
    eq.set_low_shelf(values[LOW_SHELF] >= 0.5);
    eq.set_high_shelf(values[HIGH_SHELF] >= 0.5);
}

/// The master EQ on the main bus, Classic or Analog as eq_design says (#483).
/// `engine`: the Engine (its fields eq, eq_l/r, eq_analog,
/// quiet_before); `master`: the master's parameters.
pub fn run(engine: anytype, master: anytype, left: []f32, right: []f32) void {
    const analog = master.values[DESIGN] >= 0.5;
    if (analog != engine.eq_analog) {
        // The one coming in starts from rest: what it held is long past. The
        // latency changes with it (Classic none, Analog eq_mod.LATENCY), and
        // the plugin tells the host (clap_process, through output_latency).
        if (analog) {
            engine.eq_far.eq.reset();
        } else {
            engine.eq_l.reset();
            engine.eq_r.reset();
        }
        engine.eq_analog = analog;
    }
    if (analog) {
        configure(&engine.eq_far.eq, &master.values);
        // A setting made while nothing sounds is there when the sound begins.
        if (engine.quiet_before) engine.eq_far.eq.arrive();
        // Below 80 kHz it is always in the signal: flat, a line of
        // eq_mod.LATENCY samples.
        engine.eq_far.eq.process(left, right);
        return;
    }
    // Classic: main's graphic EQ, its code as main ran it (03d34c0).
    inline for (0..eq_classic_mod.NUM_BANDS) |b| {
        const gain_db: f32 = @floatCast(master.values[GAIN + b]);
        if (gain_db != engine.eq_l.gains_db[b]) {
            engine.eq_l.set_band(b, gain_db);
            engine.eq_r.set_band(b, gain_db);
        }
    }
    // A gain set under a sound glides there; set while nothing sounds,
    // it is there when the sound begins.
    if (engine.quiet_before) {
        engine.eq_l.arrive();
        engine.eq_r.arrive();
    }
    // The EQ runs whenever a band is in use, also on delay and reverb
    // tails. With every band at 0 dB it is the identity and is skipped.
    if (!engine.eq_l.is_flat() or !engine.eq_r.is_flat()) {
        for (left, right) |*l, *r| {
            l.* = engine.eq_l.process_sample(l.*);
            r.* = engine.eq_r.process_sample(r.*);
        }
    }
}

/// True if the EQ in the signal passes it as it is and holds nothing.
pub fn is_flat(engine: anytype) bool {
    if (engine.eq_analog) return engine.eq_far.eq.is_flat();
    return engine.eq_l.is_flat() and engine.eq_r.is_flat();
}

/// Samples the EQ in the signal is late: Analog's below 80 kHz, else none.
pub fn latency(engine: anytype) u32 {
    return if (engine.eq_analog) engine.eq_far.eq.latency() else 0;
}

/// The buses beside the main one through lines of the EQ's latency, so that
/// they stay in step with it. `idle`: the buses are silent, and an empty
/// line is left alone.
pub fn pass_bus_lines(engine: anytype, output_buses: anytype, frames: usize, idle: bool) void {
    if (latency(engine) == 0) {
        if (engine.eq_far.bus_lines_hold) {
            for (&engine.eq_far.bus_lines) |*line| line.* = .{};
            engine.eq_far.bus_lines_hold = false;
        }
        return;
    }
    for (engine.eq_far.bus_lines[0 .. engine.outputs_in_use - 1], output_buses.buses[1..engine.outputs_in_use]) |*line, *bus| {
        if (idle and line.silent()) continue;
        line.pass(bus[0][0..frames], bus[1][0..frames]);
    }
    engine.eq_far.bus_lines_hold = true;
}

test "master eq: the parameters at their defaults are the EQ at its start" {
    var values: [param.PARAM_COUNT]f64 = .{0.0} ** param.PARAM_COUNT;
    for (0..param.PARAM_COUNT) |id| {
        if (std.meta.intToEnum(param.ParamID, id)) |known| {
            values[id] = param.spec(known).default;
        } else |_| {}
    }
    var eq = eq_mod.EQ.init(48000.0);
    const fresh = eq;
    configure(&eq, &values);
    try std.testing.expectEqual(fresh.gains_db, eq.gains_db);
    try std.testing.expectEqual(fresh.freqs_hz, eq.freqs_hz);
    try std.testing.expectEqual(fresh.qs, eq.qs);
    try std.testing.expectEqual(fresh.shapes, eq.shapes);
    try std.testing.expect(eq.is_flat());
    // And each number reaches its band.
    values[GAIN + 3] = -4.5;
    values[FREQ + 3] = 820.0;
    values[Q + 3] = 2.5;
    values[LOW_SHELF] = 1.0;
    values[HIGH_SHELF] = 1.0;
    configure(&eq, &values);
    try std.testing.expectEqual(@as(f32, -4.5), eq.gains_db[3]);
    try std.testing.expectEqual(@as(f32, 820.0), eq.freqs_hz[3]);
    try std.testing.expectEqual(@as(f32, 2.5), eq.qs[3]);
    try std.testing.expectEqual(eq_mod.Shape.low_shelf, eq.shapes[0]);
    try std.testing.expectEqual(eq_mod.Shape.high_shelf, eq.shapes[7]);
}
