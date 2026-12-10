//! Denormal numbers in audio threads.
//!
//! A decaying feedback path (a string, a filter state, a reverb tail) ends in
//! denormal numbers before it reaches zero. Older Intel cores handle those in
//! microcode: on the i7-3930K of the audio appliance a Karplus-Strong block
//! took 7.5 µs once the string had died away, against 0.35 µs on a CPU that
//! does not care. Nothing in the engine switched that off.
//!
//! `enable()` sets flush-to-zero and denormals-are-zero for the calling
//! thread and returns the previous state for `restore()`. The engine does
//! that around every block, so every backend and the plugin are covered and a
//! host gets its floating-point state back.

const std = @import("std");
const builtin = @import("builtin");

/// Floating-point control state of a thread, as returned by `enable()`.
pub const State = u64;

const X86_FLUSH_TO_ZERO: u32 = 1 << 15;
const X86_DENORMALS_ARE_ZERO: u32 = 1 << 6;
const ARM_FLUSH_TO_ZERO: u64 = 1 << 24;

inline fn readState() State {
    switch (builtin.cpu.arch) {
        .x86_64 => {
            var csr: u32 = 0;
            // Two forms: with the LLVM backend an "m" operand given the
            // variable crashed at run time, so the address goes through a
            // register there. Zig's own x86_64 backend (Debug builds) does
            // not assemble that form and takes the variable itself.
            if (builtin.zig_backend == .stage2_llvm) {
                asm volatile ("stmxcsr (%%rax)"
                    :
                    : [ptr] "{rax}" (&csr),
                    : .{ .memory = true });
            } else {
                asm volatile ("stmxcsr %[csr]"
                    : [csr] "=m" (csr),
                );
            }
            return csr;
        },
        .aarch64 => return asm volatile ("mrs %[ret], fpcr"
            : [ret] "=r" (-> u64),
        ),
        else => return 0,
    }
}

inline fn writeState(state: State) void {
    switch (builtin.cpu.arch) {
        .x86_64 => {
            var csr: u32 = @truncate(state);
            _ = &csr;
            if (builtin.zig_backend == .stage2_llvm) {
                asm volatile ("ldmxcsr (%%rax)"
                    :
                    : [ptr] "{rax}" (&csr),
                    : .{ .memory = true });
            } else {
                asm volatile ("ldmxcsr %[csr]"
                    :
                    : [csr] "m" (csr),
                );
            }
        },
        .aarch64 => asm volatile ("msr fpcr, %[val]"
            :
            : [val] "r" (state),
        ),
        else => {},
    }
}

/// Treat denormals as zero on this thread. Returns the previous state.
pub inline fn enable() State {
    const previous = readState();
    switch (builtin.cpu.arch) {
        .x86_64 => writeState(previous | X86_FLUSH_TO_ZERO | X86_DENORMALS_ARE_ZERO),
        .aarch64 => writeState(previous | ARM_FLUSH_TO_ZERO),
        else => {},
    }
    return previous;
}

/// Put back the state that `enable()` returned.
pub inline fn restore(previous: State) void {
    writeState(previous);
}

/// True if denormals are flushed on this thread.
pub fn enabled() bool {
    const state = readState();
    return switch (builtin.cpu.arch) {
        .x86_64 => state & (X86_FLUSH_TO_ZERO | X86_DENORMALS_ARE_ZERO) == (X86_FLUSH_TO_ZERO | X86_DENORMALS_ARE_ZERO),
        .aarch64 => state & ARM_FLUSH_TO_ZERO != 0,
        else => false,
    };
}

// ── Tests ────────────────────────────────────────────────────────────

fn halve(value: f32) f32 {
    var v: f32 = value;
    std.mem.doNotOptimizeAway(&v);
    const result = v * 0.5;
    return result;
}

test "denormals: enable flushes, restore brings the previous state back" {
    if (builtin.cpu.arch != .x86_64 and builtin.cpu.arch != .aarch64) return error.SkipZigTest;

    const outer = readState();
    defer writeState(outer);

    // Start from IEEE behaviour, whatever the test runner has set.
    switch (builtin.cpu.arch) {
        .x86_64 => writeState(outer & ~@as(State, X86_FLUSH_TO_ZERO | X86_DENORMALS_ARE_ZERO)),
        .aarch64 => writeState(outer & ~ARM_FLUSH_TO_ZERO),
        else => unreachable,
    }
    try std.testing.expect(!enabled());
    const smallest_normal: f32 = std.math.floatMin(f32);
    try std.testing.expect(halve(smallest_normal) > 0.0); // a denormal result

    const previous = enable();
    try std.testing.expect(enabled());
    try std.testing.expectEqual(@as(f32, 0.0), halve(smallest_normal));
    try std.testing.expectEqual(@as(f32, 0.0), halve(smallest_normal * 0.5) * 4.0); // denormal input

    restore(previous);
    try std.testing.expect(!enabled());
    try std.testing.expect(halve(smallest_normal) > 0.0);
}

test "benchmark: decayed feedback loop with and without denormal flushing" {
    if (builtin.cpu.arch != .x86_64 and builtin.cpu.arch != .aarch64) return error.SkipZigTest;
    const outer = readState();
    defer writeState(outer);

    const Loop = struct {
        fn run(blocks: usize) u64 {
            // One-pole feedback that has decayed into the denormal range.
            var state: f32 = 1.0e-38;
            var input: f32 = 0.0;
            std.mem.doNotOptimizeAway(&input);
            var timer = std.time.Timer.start() catch unreachable;
            for (0..blocks) |_| {
                for (0..128) |_| {
                    state = state * 0.999 + input;
                    std.mem.doNotOptimizeAway(&state);
                }
                // Keep it inside the denormal range instead of letting it reach zero.
                if (state < 1.0e-40) state = 1.0e-38;
            }
            return timer.read() / blocks;
        }
    };

    switch (builtin.cpu.arch) {
        .x86_64 => writeState(outer & ~@as(State, X86_FLUSH_TO_ZERO | X86_DENORMALS_ARE_ZERO)),
        .aarch64 => writeState(outer & ~ARM_FLUSH_TO_ZERO),
        else => unreachable,
    }
    const blocks: usize = if (builtin.mode == .Debug) 2_000 else 20_000;
    const ieee_ns = Loop.run(blocks);
    const previous = enable();
    const flushed_ns = Loop.run(blocks);
    restore(previous);

    std.debug.print("\n[denormals] decayed loop: {d} ns/block with denormals, {d} ns/block flushed\n", .{ ieee_ns, flushed_ns });
    const optimized = builtin.mode == .ReleaseFast or builtin.mode == .ReleaseSmall;
    // 128 multiply-adds: a few hundred nanoseconds at most once denormals are gone.
    if (optimized) try std.testing.expect(flushed_ns < 2_000);
}
