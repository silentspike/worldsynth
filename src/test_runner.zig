const builtin = @import("builtin");
const std = @import("std");
const testing = std.testing;

// -- Parallel Test Runner ─────────────────────────────────────────────────────
// Multi-core test execution using std.Thread.Pool.
// Benchmark tests (name contains "bench") run sequentially to avoid
// timing interference, and so do tests marked "[serial]" that share a
// module's state. All other tests run in parallel across available cores.
//
// Usage:
//   ./zig-out/bin/test                        # run ALL tests (parallel)
//   ./zig-out/bin/test --test-filter=io.cas   # run only matching tests
//   ./zig-out/bin/test --jobs=4               # limit worker threads
//   ./zig-out/bin/test --skip-benchmarks      # every test that is not a benchmark (CI)
//   ./zig-out/bin/test --list-tests           # print the names, run nothing
//   ./zig-out/bin/test --skip-filter=effects  # leave out tests by name, for a
//       quick look at a change. The summary counts them as not run. CI never
//       uses it (ui/tests/ciFilter.test.ts).
//   ./zig-out/bin/test --test-filter=benchmark --benchmark-attempts=3
//       A benchmark that misses its budget is measured again, up to three
//       times, and passes if one measurement is within budget. Interference
//       only ever adds time, so the best of several measurements is the
//       estimate of what the code costs; on a host shared with other guests
//       a single measurement was up to 2.8 times too high. Every extra
//       attempt is printed and counted in the summary.

pub const std_options: std.Options = .{
    .logFn = log,
};

var log_err_count: usize = 0;
/// Measurements a benchmark may take to get within its budget (--benchmark-attempts).
var benchmark_attempts: u32 = 1;
/// Tests left out by their name (--skip-filter), and how many that were.
var skip_filter: ?[]const u8 = null;
var left_out: usize = 0;
/// Benchmarks that passed, but not at the first measurement.
var benchmarks_repeated: usize = 0;

// Atomic counters for thread-safe result tracking
var atomic_ok = std.atomic.Value(usize).init(0);
var atomic_skip = std.atomic.Value(usize).init(0);
var atomic_fail = std.atomic.Value(usize).init(0);
var atomic_done = std.atomic.Value(usize).init(0);

// Mutex for serializing output
var output_mutex: std.Thread.Mutex = .{};

const TestFn = std.builtin.TestFn;

/// DSP code always runs inside Engine.process, which flushes denormals (see
/// dsp/denormals.zig). Tests and benchmarks that call a module directly get
/// the same floating-point mode here, otherwise a benchmark of a decaying
/// loop measures denormal handling. The runner is a module of its own and
/// cannot import that file, hence the copy of the two instructions.
fn flushDenormals() void {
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
            csr |= (1 << 15) | (1 << 6); // flush-to-zero, denormals-are-zero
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
        .aarch64 => {
            const fpcr = asm volatile ("mrs %[ret], fpcr"
                : [ret] "=r" (-> u64),
            );
            asm volatile ("msr fpcr, %[val]"
                :
                : [val] "r" (fpcr | (1 << 24)),
            );
        },
        else => {},
    }
}

pub fn main() void {
    @disableInstrumentation();

    // Parse CLI args
    var filter: ?[]const u8 = null;
    var max_jobs: ?u32 = null;
    var list_only = false;
    var skip_benchmarks = false;
    var args_iter = std.process.args();
    _ = args_iter.skip(); // skip argv[0]
    while (args_iter.next()) |arg| {
        if (std.mem.startsWith(u8, arg, "--test-filter=")) {
            filter = arg["--test-filter=".len..];
        } else if (std.mem.startsWith(u8, arg, "--skip-filter=")) {
            skip_filter = arg["--skip-filter=".len..];
            if (skip_filter.?.len == 0) { // would leave out every test
                std.debug.print("--skip-filter needs a part of a name\n", .{});
                std.process.exit(2);
            }
        } else if (std.mem.startsWith(u8, arg, "--jobs=")) {
            max_jobs = std.fmt.parseInt(u32, arg["--jobs=".len..], 10) catch null;
        } else if (std.mem.eql(u8, arg, "--list-tests")) {
            list_only = true;
        } else if (std.mem.eql(u8, arg, "--skip-benchmarks")) {
            skip_benchmarks = true;
        } else if (std.mem.startsWith(u8, arg, "--benchmark-attempts=")) {
            benchmark_attempts = @max(1, std.fmt.parseInt(u32, arg["--benchmark-attempts=".len..], 10) catch 1);
        } else if (std.mem.startsWith(u8, arg, "--seed=") or
            std.mem.startsWith(u8, arg, "--cache-dir=") or
            std.mem.startsWith(u8, arg, "--listen="))
        {
            // What `zig test` and `zig build` hand to every test binary.
        } else {
            // A mistyped option must not turn into a run of something else.
            std.debug.print("unknown argument: {s}\n", .{arg});
            std.process.exit(2);
        }
    }

    const test_fn_list = builtin.test_functions;
    const n = test_fn_list.len;

    if (list_only) {
        // One name per line on stdout: scripts/test-parallel.sh checks that
        // every test belongs to a shard.
        var buf: [4096]u8 = undefined;
        // Streaming: a positional writer writes from offset 0 over what a
        // redirected file already holds.
        var out = std.fs.File.stdout().writerStreaming(&buf);
        for (test_fn_list) |t| out.interface.print("{s}\n", .{t.name}) catch return;
        out.interface.flush() catch return;
        return;
    }

    // Allocate index arrays (runtime-sized — can't use VLA)
    const alloc = std.heap.page_allocator;
    const parallel_tests = alloc.alloc(usize, n) catch {
        run_all_sequential(test_fn_list, filter);
        return;
    };
    defer alloc.free(parallel_tests);
    const serial_tests = alloc.alloc(usize, n) catch {
        run_all_sequential(test_fn_list, filter);
        return;
    };
    defer alloc.free(serial_tests);

    // Split tests into parallel (functional) and serial (benchmarks)
    var parallel_count: usize = 0;
    var serial_count: usize = 0;
    var filtered_count: usize = 0;

    for (test_fn_list, 0..) |test_fn, i| {
        if (filter) |f| {
            if (std.mem.indexOf(u8, test_fn.name, f) == null) {
                filtered_count += 1;
                continue;
            }
        }
        if (is_left_out(test_fn.name)) {
            left_out += 1;
            continue;
        }
        if (is_benchmark(test_fn.name)) {
            if (skip_benchmarks) {
                filtered_count += 1;
                continue;
            }
            serial_tests[serial_count] = i;
            serial_count += 1;
        } else if (shares_state(test_fn.name)) {
            serial_tests[serial_count] = i;
            serial_count += 1;
        } else {
            parallel_tests[parallel_count] = i;
            parallel_count += 1;
        }
    }

    const total_matching = parallel_count + serial_count;
    const have_tty = std.fs.File.stderr().isTty();

    std.debug.print("Parallel test runner: {d} functional (parallel), {d} benchmarks (serial), {d} filtered\n", .{
        parallel_count, serial_count, filtered_count,
    });

    const root_node = std.Progress.start(.{
        .root_name = "Test",
        .estimated_total_items = total_matching,
    });

    // ── Phase 1: Run functional tests in parallel ────────────────────
    if (parallel_count > 0) {
        const cpu_count = std.Thread.getCpuCount() catch 1;
        const n_workers: u32 = if (max_jobs) |j| j else @intCast(@min(cpu_count, 32));

        var pool: std.Thread.Pool = undefined;
        pool.init(.{
            .allocator = alloc,
            .n_jobs = n_workers,
        }) catch {
            // Fallback: run sequentially if pool init fails
            for (parallel_tests[0..parallel_count]) |idx| {
                run_test_sequential(test_fn_list[idx], total_matching, have_tty, root_node);
            }
            for (serial_tests[0..serial_count]) |idx| {
                run_test_sequential(test_fn_list[idx], total_matching, have_tty, root_node);
            }
            finish_results(test_fn_list, filter, filtered_count, root_node);
            return;
        };
        defer pool.deinit();

        for (parallel_tests[0..parallel_count]) |idx| {
            pool.spawn(run_test_parallel, .{
                &test_fn_list[idx], total_matching, have_tty, root_node,
            }) catch {
                // If spawn fails, run sequentially as fallback
                run_test_sequential(test_fn_list[idx], total_matching, have_tty, root_node);
            };
        }

        // WaitGroup is integrated — pool.deinit() waits for all jobs
    }

    // ── Phase 2: Run benchmarks sequentially ─────────────────────────
    for (serial_tests[0..serial_count]) |idx| {
        run_test_sequential(test_fn_list[idx], total_matching, have_tty, root_node);
    }

    finish_results(test_fn_list, filter, filtered_count, root_node);
}

fn run_all_sequential(test_fn_list: []const TestFn, filter: ?[]const u8) void {
    const have_tty = std.fs.File.stderr().isTty();
    const root_node = std.Progress.start(.{
        .root_name = "Test",
        .estimated_total_items = test_fn_list.len,
    });
    var filtered_count: usize = 0;
    for (test_fn_list) |test_fn| {
        if (filter) |f| {
            if (std.mem.indexOf(u8, test_fn.name, f) == null) {
                filtered_count += 1;
                continue;
            }
        }
        if (is_left_out(test_fn.name)) {
            left_out += 1;
            continue;
        }
        run_test_sequential(test_fn, test_fn_list.len, have_tty, root_node);
    }
    finish_results(test_fn_list, filter, filtered_count, root_node);
}

fn finish_results(test_fn_list: []const TestFn, filter: ?[]const u8, filtered_count: usize, root_node: std.Progress.Node) void {
    root_node.end();

    const ok_count = atomic_ok.load(.acquire);
    const skip_count = atomic_skip.load(.acquire);
    const fail_count = atomic_fail.load(.acquire);

    if (filter) |f| {
        std.debug.print("{d} passed; {d} skipped; {d} failed; {d} filtered out (filter: {s}).\n", .{
            ok_count, skip_count, fail_count, filtered_count, f,
        });
    } else if (ok_count == test_fn_list.len) {
        std.debug.print("All {d} tests passed.\n", .{ok_count});
    } else if (filtered_count != 0) {
        std.debug.print("{d} passed; {d} skipped; {d} failed; {d} benchmarks not run.\n", .{ ok_count, skip_count, fail_count, filtered_count });
    } else {
        std.debug.print("{d} passed; {d} skipped; {d} failed.\n", .{ ok_count, skip_count, fail_count });
    }
    if (skip_filter) |s| {
        std.debug.print("{d} tests NOT run, left out by --skip-filter={s}.\n", .{ left_out, s });
    }
    if (benchmarks_repeated != 0) {
        std.debug.print("{d} benchmarks passed after more than one measurement (of up to {d}).\n", .{ benchmarks_repeated, benchmark_attempts });
    }
    if (log_err_count != 0) {
        std.debug.print("{d} errors were logged.\n", .{log_err_count});
    }
    if (fail_count != 0 or log_err_count != 0) {
        std.process.exit(1);
    }
}

/// Tests with a timing budget: "benchmark: ..." and "bench: ..." in the
/// name, and everything in engine/bench.zig. The second spelling used to
/// count as functional, so 48 of them were measured while the other tests
/// ran on all cores next to them.
fn is_benchmark(name: []const u8) bool {
    return std.mem.indexOf(u8, name, "bench") != null;
}

fn is_left_out(name: []const u8) bool {
    return std.mem.indexOf(u8, name, skip_filter orelse return false) != null;
}

/// A test marked "[serial]" in its name works on state of its module that
/// other tests of it share (the counters of rt_stats): it runs with the
/// benchmarks, one after the other, but is no benchmark (CI runs it).
fn shares_state(name: []const u8) bool {
    return std.mem.indexOf(u8, name, "[serial]") != null;
}

fn run_test_parallel(test_fn: *const TestFn, total: usize, have_tty: bool, root_node: std.Progress.Node) void {
    const done_idx = atomic_done.fetchAdd(1, .monotonic) + 1;
    const test_node = root_node.start(test_fn.name, 0);

    flushDenormals();
    if (test_fn.func()) |_| {
        _ = atomic_ok.fetchAdd(1, .release);
        test_node.end();
        output_mutex.lock();
        defer output_mutex.unlock();
        if (!have_tty) std.debug.print("{d}/{d} {s}...OK\n", .{ done_idx, total, test_fn.name });
    } else |err| switch (err) {
        error.SkipZigTest => {
            _ = atomic_skip.fetchAdd(1, .release);
            test_node.end();
            output_mutex.lock();
            defer output_mutex.unlock();
            std.debug.print("{d}/{d} {s}...SKIP\n", .{ done_idx, total, test_fn.name });
        },
        else => {
            _ = atomic_fail.fetchAdd(1, .release);
            test_node.end();
            output_mutex.lock();
            defer output_mutex.unlock();
            std.debug.print("{d}/{d} {s}...FAIL ({s})\n", .{
                done_idx, total, test_fn.name, @errorName(err),
            });
            if (@errorReturnTrace()) |trace| {
                std.debug.dumpStackTrace(trace.*);
            }
        },
    }
}

fn run_test_sequential(test_fn: TestFn, total: usize, have_tty: bool, root_node: std.Progress.Node) void {
    const done_idx = atomic_done.fetchAdd(1, .monotonic) + 1;
    const test_node = root_node.start(test_fn.name, 0);

    if (!have_tty) {
        std.debug.print("{d}/{d} {s}...", .{ done_idx, total, test_fn.name });
    }
    flushDenormals();
    var result = test_fn.func();
    if (is_benchmark(test_fn.name)) {
        var attempt: u32 = 1;
        while (attempt < benchmark_attempts) : (attempt += 1) {
            if (result) |_| break else |err| if (err == error.SkipZigTest) break;
            std.debug.print("measurement {d} of {d} missed, measuring again...", .{ attempt, benchmark_attempts });
            flushDenormals();
            result = test_fn.func();
            if (result) |_| benchmarks_repeated += 1 else |_| {}
        }
    }
    if (result) |_| {
        _ = atomic_ok.fetchAdd(1, .release);
        test_node.end();
        if (!have_tty) std.debug.print("OK\n", .{});
    } else |err| switch (err) {
        error.SkipZigTest => {
            _ = atomic_skip.fetchAdd(1, .release);
            if (have_tty) {
                std.debug.print("{d}/{d} {s}...SKIP\n", .{ done_idx, total, test_fn.name });
            } else {
                std.debug.print("SKIP\n", .{});
            }
            test_node.end();
        },
        else => {
            _ = atomic_fail.fetchAdd(1, .release);
            if (have_tty) {
                std.debug.print("{d}/{d} {s}...FAIL ({s})\n", .{
                    done_idx, total, test_fn.name, @errorName(err),
                });
            } else {
                std.debug.print("FAIL ({s})\n", .{@errorName(err)});
            }
            if (@errorReturnTrace()) |trace| {
                std.debug.dumpStackTrace(trace.*);
            }
            test_node.end();
        },
    }
}

pub fn log(
    comptime message_level: std.log.Level,
    comptime scope: @Type(.enum_literal),
    comptime format: []const u8,
    args: anytype,
) void {
    @disableInstrumentation();
    if (@intFromEnum(message_level) <= @intFromEnum(std.log.Level.err)) {
        log_err_count +|= 1;
    }
    if (@intFromEnum(message_level) <= @intFromEnum(testing.log_level)) {
        output_mutex.lock();
        defer output_mutex.unlock();
        std.debug.print(
            "[" ++ @tagName(scope) ++ "] (" ++ @tagName(message_level) ++ "): " ++ format ++ "\n",
            args,
        );
    }
}
