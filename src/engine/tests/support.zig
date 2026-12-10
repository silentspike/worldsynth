//! The engine's tests: helpers that tests of several parts share.
//! Moved out of engine.zig unchanged (2026-11-26): a file for each part of
//! the engine, so that work on different parts does not meet at the end of
//! one file. A new test goes into the file of its part.

const osc_scope_mod = @import("../osc_scope.zig");
const param = @import("../param.zig");
const std = @import("std");
const zero_pages = @import("../../platform/zero_pages.zig");

const engine_zig = @import("../engine.zig");
const BLOCK_SIZE = engine_zig.BLOCK_SIZE;
const Engine = engine_zig.Engine;
const OutputBuses = engine_zig.OutputBuses;
const shared_wavetables = engine_zig.shared_wavetables;

pub fn create_test_engine() !*Engine {
    return create_test_engine_at(44100.0);
}

/// The same at another sample rate (the suites run at 48 kHz).
pub fn create_test_engine_at(rate: f32) !*Engine {
    const eng = try zero_pages.create(Engine);
    errdefer zero_pages.destroy(Engine, eng);
    try eng.create_regions();
    try eng.init_state(rate);
    // The unit tests run without the factory wavetable.
    const empty_table = try shared_wavetables.empty();
    for (&eng.parts) |*part| part.wt_engine = empty_table;
    // The genetic oscillator plays the default genome, as in Engine.create.
    const genome_default = try @import("../genome.zig").shared.defaultTable();
    for (&eng.parts) |*part| part.genome.init(genome_default);
    eng.leak_canary = try std.testing.allocator.create(u8);
    // Default to a plain VA waveform. Specialized engines live on raw values >= 6.
    eng.param_state.set_param(.osc1_engine, 1.0); // saw — safe audible VA waveform
    return eng;
}

pub fn destroy_test_engine(eng: *Engine) void {
    eng.destroy(std.testing.allocator);
}

pub fn render_test_note(eng: *Engine, frames_to_capture: usize, out: []f32) void {
    var out_l: [BLOCK_SIZE]f32 = [_]f32{0.0} ** BLOCK_SIZE;
    var out_r: [BLOCK_SIZE]f32 = [_]f32{0.0} ** BLOCK_SIZE;

    eng.handle_midi_event(&[_]u8{ 0x90, 60, 127 });

    // Skip transient to compare steady warp behavior.
    for (0..8) |_| eng.process(&out_l, &out_r, BLOCK_SIZE);

    var written: usize = 0;
    while (written < frames_to_capture) {
        eng.process(&out_l, &out_r, BLOCK_SIZE);
        const remaining = frames_to_capture - written;
        const n = @min(remaining, BLOCK_SIZE);
        for (0..n) |i| {
            out[written + i] = 0.5 * (out_l[i] + out_r[i]);
        }
        written += n;
    }
}

pub fn signal_diff_rms(a: []const f32, b: []const f32) f32 {
    var sum_sq: f64 = 0.0;
    const n = @min(a.len, b.len);
    for (0..n) |i| {
        const d = @as(f64, a[i] - b[i]);
        sum_sq += d * d;
    }
    return @floatCast(@sqrt(sum_sq / @as(f64, @floatFromInt(@max(n, 1)))));
}

/// Correlation of the two output channels over `blocks` blocks of a held note.
pub fn render_test_note_channel_correlation(eng: *Engine, blocks: usize) f64 {
    var out_l: [BLOCK_SIZE]f32 = [_]f32{0.0} ** BLOCK_SIZE;
    var out_r: [BLOCK_SIZE]f32 = [_]f32{0.0} ** BLOCK_SIZE;
    eng.handle_midi_event(&[_]u8{ 0x90, 60, 127 });
    for (0..8) |_| eng.process(&out_l, &out_r, BLOCK_SIZE);
    var ll: f64 = 0.0;
    var rr: f64 = 0.0;
    var lr: f64 = 0.0;
    for (0..blocks) |_| {
        eng.process(&out_l, &out_r, BLOCK_SIZE);
        for (out_l, out_r) |l, r| {
            ll += @as(f64, l) * l;
            rr += @as(f64, r) * r;
            lr += @as(f64, l) * r;
        }
    }
    return lr / @sqrt(@max(ll * rr, 1e-30));
}

/// A sine with nothing else in the signal.
pub fn fx_test_engine() !*Engine {
    const eng = try create_test_engine();
    eng.param_state.set_param(.osc1_engine, 0.0);
    eng.param_state.set_param(.osc1_level, 1.0);
    eng.param_state.set_param(.osc2_level, 0.0);
    eng.param_state.set_param(.osc3_level, 0.0);
    eng.param_state.set_param(.sub_level, 0.0);
    eng.param_state.set_param(.filter_bypass, 1.0);
    return eng;
}

/// Energy of a recording between two frequencies (Hann window, a bin every 2 Hz); for ratios of bands.
pub fn band_energy(windowed: []const f64, sample_rate: f64, from_hz: f64, to_hz: f64) f64 {
    var total: f64 = 0.0;
    var hz = from_hz;
    while (hz <= to_hz) : (hz += 2.0) {
        const w = 2.0 * std.math.pi * hz / sample_rate;
        const step_re = @cos(w);
        const step_im = @sin(w);
        var turn_re: f64 = 1.0;
        var turn_im: f64 = 0.0;
        var re: f64 = 0.0;
        var im: f64 = 0.0;
        for (windowed) |x| {
            re += x * turn_re;
            im -= x * turn_im;
            const next_re = turn_re * step_re - turn_im * step_im;
            turn_im = turn_re * step_im + turn_im * step_re;
            turn_re = next_re;
        }
        total += re * re + im * im;
    }
    return total;
}

/// What a moving pitch leaves beside a sine at the block rate, in dB against the sine and its own motion.
pub fn block_rate_sidebands_db(recording: []const f32, sample_rate: f64, tone_hz: f64, block_hz: f64) !f64 {
    const windowed = try std.testing.allocator.alloc(f64, recording.len);
    defer std.testing.allocator.free(windowed);
    const n: f64 = @floatFromInt(recording.len);
    for (recording, windowed, 0..) |x, *w, i| w.* = @as(f64, x) * (0.5 - 0.5 * @cos(2.0 * std.math.pi * @as(f64, @floatFromInt(i)) / n));
    const tone = band_energy(windowed, sample_rate, tone_hz - 150.0, tone_hz + 150.0);
    const beside = band_energy(windowed, sample_rate, tone_hz - block_hz - 100.0, tone_hz - block_hz + 100.0) +
        band_energy(windowed, sample_rate, tone_hz + block_hz - 100.0, tone_hz + block_hz + 100.0);
    return 10.0 * @log10(beside / tone);
}

/// A test engine with one sine sounding: oscillator 1, 2 or 3 (0 to 2), or the sub alone (3). No filter in the way.
pub fn sine_test_engine(which: usize) !*Engine {
    const eng = try create_test_engine();
    eng.param_state.set_param(.osc1_engine, 0.0);
    eng.param_state.set_param(.osc2_engine, 0.0);
    eng.param_state.set_param(.osc3_engine, 0.0);
    eng.param_state.set_param(.osc1_level, if (which == 0) 1.0 else 0.0);
    eng.param_state.set_param(.osc2_level, if (which == 1) 1.0 else 0.0);
    eng.param_state.set_param(.osc3_level, if (which == 2) 1.0 else 0.0);
    eng.param_state.set_param(.sub_level, if (which == 3) 1.0 else 0.0);
    eng.param_state.set_param(.filter_bypass, 1.0);
    eng.param_state.set_param(.env_attack, 0.001);
    eng.param_state.set_param(.env_sustain, 1.0);
    return eng;
}

/// Put a gesture into the parameters: its corners (when, Macro 1, Macro 2); the corners left over stand at the end.
pub fn set_gesture(eng: *Engine, corners: []const [3]f64) void {
    for (0..param.MOD_REC_KNOTS) |knot| {
        const corner = if (knot < corners.len) corners[knot] else [3]f64{ 1.0, corners[corners.len - 1][1], corners[corners.len - 1][2] };
        inline for (0..3) |field| eng.param_state.set_param(@enumFromInt(param.MOD_REC_BASE + 3 * knot + field), corner[field]);
    }
}

/// The size of a sine of `hz` in a recording (Hann window).
pub fn sine_level(recording: []const f32, hz: f64) f64 {
    var re: f64 = 0.0;
    var im: f64 = 0.0;
    var weight: f64 = 0.0;
    const n: f64 = @floatFromInt(recording.len);
    for (recording, 0..) |x, i| {
        const at: f64 = @floatFromInt(i);
        const window = 0.5 - 0.5 * @cos(2.0 * std.math.pi * at / n);
        const angle = 2.0 * std.math.pi * hz * at / 44100.0;
        re += window * x * @cos(angle);
        im += window * x * @sin(angle);
        weight += window;
    }
    return 2.0 * @sqrt(re * re + im * im) / weight;
}

/// Render `left.len` samples of the first bus as the voices leave it: behind the master volume, before the effects' output stage.
pub fn render_bus(eng: *Engine, left: []f32, right: []f32) void {
    var output_buses: OutputBuses = .{};
    var at: usize = 0;
    while (at < left.len) : (at += BLOCK_SIZE) {
        eng.process_multi(&output_buses, BLOCK_SIZE);
        @memcpy(left[at..][0..BLOCK_SIZE], output_buses.buses[0][0][0..BLOCK_SIZE]);
        @memcpy(right[at..][0..BLOCK_SIZE], output_buses.buses[0][1][0..BLOCK_SIZE]);
    }
}

pub fn rms_of(samples: []const f32) f64 {
    var energy: f64 = 0.0;
    for (samples) |x| energy += @as(f64, x) * x;
    return @sqrt(energy / @as(f64, @floatFromInt(samples.len)));
}

pub fn steepest_step(samples: []const f32) f32 {
    var largest: f32 = 0.0;
    for (samples[0 .. samples.len - 1], samples[1..]) |a, b| largest = @max(largest, @abs(b - a));
    return largest;
}

// ── Layers (WP-499) ──────────────────────────────────────────────────

/// Set a parameter of a layer and let a block take it.
pub fn set_layer(eng: *Engine, layer: usize, id: param.ParamID, value: f64) void {
    eng.layer_state(layer).set_param(id, value);
}

// ── Benchmarks ────────────────────────────────────────────────────────

pub fn setup_bench_engine(n_voices: u7) !*Engine {
    const eng = try create_test_engine();
    errdefer destroy_test_engine(eng);
    // Set saw waveform for realistic benchmark (saw has many harmonics)
    eng.param_state.set_param(.osc1_engine, 1.0);
    // A key of its own for each voice: with `36 + (i % 48)` the keys from
    // 36 to 51 were struck twice, the second note faded out the first, and
    // "64 voices" measured 48 (#538, B3).
    for (0..@as(usize, n_voices)) |i| {
        eng.handle_midi_event(&[_]u8{ 0x90, @intCast(36 + i), 100 });
    }
    var out_l: [BLOCK_SIZE]f32 = undefined;
    var out_r: [BLOCK_SIZE]f32 = undefined;
    eng.process(&out_l, &out_r, BLOCK_SIZE);
    if (eng.voice_manager.active_count() != n_voices) return error.BenchVoiceCount;
    return eng;
}

// ── SOTA 2026 Tests (Ebene A) ────────────────────────────────────────

pub fn rms(buf: []const f32) f32 {
    var sum: f64 = 0;
    for (buf) |s| sum += @as(f64, s) * @as(f64, s);
    return @floatCast(@sqrt(sum / @as(f64, @floatFromInt(buf.len))));
}

pub fn rms_db(buf: []const f32) f32 {
    const r = rms(buf);
    if (r < 1e-20) return -200.0;
    return 20.0 * @log10(r);
}

/// Generate N blocks of audio, accumulate into large buffer
pub fn generate_blocks(eng: *Engine, out_l: []f32, out_r: []f32, n_blocks: usize) void {
    for (0..n_blocks) |b| {
        var tmp_l: [BLOCK_SIZE]f32 = [_]f32{0.0} ** BLOCK_SIZE;
        var tmp_r: [BLOCK_SIZE]f32 = [_]f32{0.0} ** BLOCK_SIZE;
        eng.process(&tmp_l, &tmp_r, BLOCK_SIZE);
        const offset = b * BLOCK_SIZE;
        if (offset + BLOCK_SIZE <= out_l.len) {
            @memcpy(out_l[offset..][0..BLOCK_SIZE], &tmp_l);
            @memcpy(out_r[offset..][0..BLOCK_SIZE], &tmp_r);
        }
    }
}

pub fn bc6_setup(eng: *Engine) void {
    // The CPU's worst case: unison 8 with a warp on every voice.
    eng.param_state.set_param(.osc1_engine, 1.0);
    eng.param_state.set_param(.osc1_level, 1.0);
    eng.param_state.set_param(.osc1_uni_count, 8.0);
    eng.param_state.set_param(.osc1_warp1_mode, 7.0); // fold
    eng.param_state.set_param(.osc1_warp1_amount, 0.5);
}

pub const BC6_NOTES = blk: {
    var notes: [32]u8 = undefined;
    for (&notes, 0..) |*n, i| n.* = 36 + i;
    break :blk notes;
};

/// The times of single blocks of a benchmark, as every benchmark prints
/// them (budget 2.9 ms a block, P99 under 2.0 ms): the median,
/// the 99th percentile and the longest block, from the same blocks.
pub const BlockTimes = struct {
    median_ns: u64,
    p99_ns: u64,
    max_ns: u64,
    /// The window: how many blocks the three values are of (after the
    /// dropped warmup). Two runs compare only over equal windows.
    blocks: usize,

    /// The labelled values in one piece of a line, the format a
    /// script can read: `median: 812ns, p99: 1290ns, max: 4410ns, blocks: 1000`.
    pub fn format(self: BlockTimes, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        try writer.print("median: {d}ns, p99: {d}ns, max: {d}ns, blocks: {d}", .{ self.median_ns, self.p99_ns, self.max_ns, self.blocks });
    }
};

/// Drops the first `dropped` of `times` (ns, one per block, in the order
/// they were timed) as warmup: the benchmarks drop 10 in an optimized build
/// (the first blocks timed still pay for caches and branch predictors the
/// untimed warmup left), none of the 5 of a debug build. Sorts the rest in
/// place and reads them; `blocks` is how many that is. The median is
/// `sorted[n / 2]`, as the benchmarks took it before. The P99 is the nearest
/// rank: the smallest block time that at least 99 % of the blocks do not
/// exceed, the `ceil(0.99 * n)`-th of the sorted times (1-based). So it is a
/// block that was measured, never an interpolation, and "P99 under 2.0 ms"
/// says that at least 99 % of the blocks took less than 2.0 ms. With fewer
/// than 100 blocks the nearest rank is the longest block. None left: all 0.
pub fn block_times(timed: []u64, dropped: usize) BlockTimes {
    const times = timed[@min(dropped, timed.len)..];
    if (times.len == 0) return .{ .median_ns = 0, .p99_ns = 0, .max_ns = 0, .blocks = 0 };
    std.mem.sortUnstable(u64, times, {}, std.sort.asc(u64));
    const n = times.len;
    const rank = (99 * n + 99) / 100; // ceil(0.99 * n), 1-based
    return .{
        .median_ns = times[n / 2],
        .p99_ns = times[rank - 1],
        .max_ns = times[n - 1],
        .blocks = n,
    };
}

test "block_times: the P99 is the nearest rank of the block times, the max the longest block, the window named" {
    // 10 warmup blocks timed at 50 us, then 1000 blocks of 1000 ns, the
    // outliers among them at ten times that, the longest 10 % more.
    var timed: [1010]u64 = undefined;
    const times = timed[10..];
    // Exactly 1 % outliers (10 of 1000): 99 % of the blocks stay at 1000 ns,
    // so the nearest rank (the 990th block) is one of them; the max is the
    // longest outlier. The warmup is dropped: it is neither max nor P99.
    @memset(timed[0..10], 50_000);
    for (times, 0..) |*t, i| t.* = if (i % 100 == 37) 10_000 else 1000;
    times[537] = 11_000;
    var got = block_times(&timed, 10);
    std.debug.print("\n  1 % outliers: {f}\n", .{got});
    try std.testing.expectEqual(@as(u64, 1000), got.median_ns);
    try std.testing.expectEqual(@as(u64, 1000), got.p99_ns);
    try std.testing.expectEqual(@as(u64, 11_000), got.max_ns);
    try std.testing.expectEqual(@as(usize, 1000), got.blocks);
    // One more outlier (11 of 1000, 1.1 %): fewer than 99 % stay at 1000 ns,
    // the 990th block is an outlier.
    @memset(timed[0..10], 50_000);
    for (times, 0..) |*t, i| t.* = if (i % 100 == 37 or i == 500) 10_000 else 1000;
    times[537] = 11_000;
    got = block_times(&timed, 10);
    std.debug.print("  1.1 % outliers: {f}\n", .{got});
    try std.testing.expectEqual(@as(u64, 1000), got.median_ns);
    try std.testing.expectEqual(@as(u64, 10_000), got.p99_ns);
    try std.testing.expectEqual(@as(u64, 11_000), got.max_ns);
    try std.testing.expectEqual(@as(usize, 1000), got.blocks);
    // The line as the benchmarks print it, its window named.
    var line: [96]u8 = undefined;
    try std.testing.expectEqualStrings("median: 1000ns, p99: 10000ns, max: 11000ns, blocks: 1000", try std.fmt.bufPrint(&line, "{f}", .{got}));
    // The warmup kept, it would be the max (and the window 1010): what
    // dropping it prevents. Ten of 1010 are under 1 %, so the P99 is the
    // longest measured block, 11000 ns.
    @memset(timed[0..10], 50_000);
    got = block_times(&timed, 0);
    try std.testing.expectEqual(@as(u64, 50_000), got.max_ns);
    try std.testing.expectEqual(@as(u64, 11_000), got.p99_ns);
    try std.testing.expectEqual(@as(usize, 1010), got.blocks);
    // A debug build's five blocks, none dropped: the nearest rank is the longest.
    var five = [_]u64{ 500, 300, 900, 100, 700 };
    got = block_times(&five, 0);
    try std.testing.expectEqual(@as(u64, 500), got.median_ns);
    try std.testing.expectEqual(@as(u64, 900), got.p99_ns);
    try std.testing.expectEqual(@as(u64, 900), got.max_ns);
    try std.testing.expectEqual(@as(usize, 5), got.blocks);
    // Nothing left after the drop: all 0.
    try std.testing.expectEqual(@as(usize, 0), block_times(&five, 5).blocks);
    try std.testing.expectEqual(@as(u64, 0), block_times(&five, 9).p99_ns);
}
