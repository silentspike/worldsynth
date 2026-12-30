const std = @import("std");
const builtin = @import("builtin");

// ── RT-Hardening Module (WP-028) ────────────────────────────────────
// Platform-abstracted real-time audio thread hardening.
// 5 measures: Thread Priority, CPU Affinity, Memory Locking,
// Stack Pre-Faulting, Startup Diagnostics.
// Used by alsa.zig (and later jack.zig, Windows WASAPI).
// All functions are best-effort with graceful fallback — no panic.
// When libc is not linked (no audio backend), all functions return
// safe fallback values (no RT capability).

// ── POSIX Types (needed for struct layout regardless of libc) ───────

const has_libc = builtin.link_libc;

const sched_param_t = extern struct {
    sched_priority: c_int,
};

const SCHED_FIFO: c_int = 1;
const SCHED_RR: c_int = 2;
const MCL_CURRENT: c_int = 1;
const MCL_FUTURE: c_int = 2;
const MCL_ONFAULT: c_int = 4; // Linux 4.4
const PRIO_PROCESS: c_int = 0;

/// Linux cpu_set_t — 1024 bits = 128 bytes = 16 × u64.
const cpu_set_t = extern struct {
    bits: [16]u64,
};

// ── POSIX Extern Declarations (only resolved when libc is linked) ───

const posix = if (has_libc) struct {
    extern "c" fn sched_setscheduler(pid: c_int, policy: c_int, param: *const sched_param_t) c_int;
    extern "c" fn sched_setaffinity(pid: c_int, cpusetsize: usize, mask: *const cpu_set_t) c_int;
    extern "c" fn mlockall(flags: c_int) c_int;
    extern "c" fn munlockall() c_int;
    extern "c" fn setpriority(which: c_int, who: c_uint, prio: c_int) c_int;
} else struct {};

// ── Public Types ────────────────────────────────────────────────────

/// Achieved scheduler level after fallback chain.
pub const SchedulerLevel = enum {
    fifo_high, // SCHED_FIFO priority 80 (optimal)
    fifo_low, // SCHED_FIFO priority 50
    rr, // SCHED_RR priority 50
    nice, // setpriority nice -20
    none, // no RT capability

    pub fn label(self: SchedulerLevel) []const u8 {
        return switch (self) {
            .fifo_high => "SCHED_FIFO (priority 80)",
            .fifo_low => "SCHED_FIFO (priority 50)",
            .rr => "SCHED_RR (priority 50)",
            .nice => "nice -20",
            .none => "none (default scheduler)",
        };
    }

    pub fn isRt(self: SchedulerLevel) bool {
        return self == .fifo_high or self == .fifo_low or self == .rr;
    }
};

/// Whether the kernel may move locked pages while compacting memory
/// (sysctl vm.compact_unevictable_allowed).
pub const LockedPageMoves = enum {
    unknown,
    /// Compaction leaves locked pages where they are.
    off,
    /// Compaction may move them. A thread that touches a page while it is
    /// being moved waits for the move; measured on the audio thread: blocks
    /// of 0.5 to 1.8 ms in a callback that computes for 0.2 ms.
    allowed,
};

/// Reads the content of /proc/sys/vm/compact_unevictable_allowed.
pub fn parseLockedPageMoves(content: []const u8) LockedPageMoves {
    const value = std.mem.trim(u8, content, " \t\n\r");
    if (std.mem.eql(u8, value, "0")) return .off;
    if (std.mem.eql(u8, value, "1")) return .allowed;
    return .unknown;
}

/// Full RT diagnostics — collected during setupAudioThread().
pub const RtDiagnostics = struct {
    pub const MAX_WARNINGS: usize = 8;
    pub const MAX_WARNING_LEN: usize = 128;

    scheduler: SchedulerLevel = .none,
    cpu_pinned: ?u32 = null, // Core ID or null
    memory_locked: bool = false,
    stack_prefaulted: bool = false,

    // Environment info (read from sysfs/procfs)
    kernel_preempt: [32]u8 = .{0} ** 32,
    kernel_preempt_len: u8 = 0,
    cpu_governor: [32]u8 = .{0} ** 32,
    cpu_governor_len: u8 = 0,
    rtprio_limit: u32 = 0,
    locked_page_moves: LockedPageMoves = .unknown,

    // Warnings
    warnings: [MAX_WARNINGS][MAX_WARNING_LEN]u8 = .{.{0} ** MAX_WARNING_LEN} ** MAX_WARNINGS,
    warning_count: u8 = 0,

    fn addWarning(self: *RtDiagnostics, msg: []const u8) void {
        if (self.warning_count >= MAX_WARNINGS) return;
        const len = @min(msg.len, MAX_WARNING_LEN);
        @memcpy(self.warnings[self.warning_count][0..len], msg[0..len]);
        self.warning_count += 1;
    }

    pub fn getKernelPreempt(self: *const RtDiagnostics) []const u8 {
        return self.kernel_preempt[0..self.kernel_preempt_len];
    }

    pub fn getCpuGovernor(self: *const RtDiagnostics) []const u8 {
        return self.cpu_governor[0..self.cpu_governor_len];
    }

    pub fn getWarning(self: *const RtDiagnostics, idx: usize) []const u8 {
        if (idx >= self.warning_count) return "";
        // Find actual length (until first zero)
        const w = &self.warnings[idx];
        var len: usize = 0;
        while (len < MAX_WARNING_LEN and w[len] != 0) : (len += 1) {}
        return w[0..len];
    }
};

/// Options for setupAudioThread().
pub const SetupOptions = struct {
    preferred_core: ?u32 = null, // null = auto-detect
};

// ── Core Functions ──────────────────────────────────────────────────

/// Set RT scheduling priority with 4-level fallback chain.
/// Tries SCHED_FIFO(80) → SCHED_FIFO(50) → SCHED_RR(50) → nice(-20).
/// Returns the achieved level.
pub fn setThreadPriority() SchedulerLevel {
    if (comptime !has_libc) return .none;
    // 1. SCHED_FIFO priority 80 (optimal)
    {
        const param = sched_param_t{ .sched_priority = 80 };
        if (posix.sched_setscheduler(0, SCHED_FIFO, &param) == 0) return .fifo_high;
    }
    // 2. SCHED_FIFO priority 50 (lower, often permitted)
    {
        const param = sched_param_t{ .sched_priority = 50 };
        if (posix.sched_setscheduler(0, SCHED_FIFO, &param) == 0) return .fifo_low;
    }
    // 3. SCHED_RR priority 50 (round-robin, broader compatibility)
    {
        const param = sched_param_t{ .sched_priority = 50 };
        if (posix.sched_setscheduler(0, SCHED_RR, &param) == 0) return .rr;
    }
    // 4. nice -20 (minimal, no CAP_SYS_NICE needed on some distros)
    if (posix.setpriority(PRIO_PROCESS, 0, -20) == 0) return .nice;
    // 5. Nothing worked
    return .none;
}

/// The current thread at SCHED_FIFO `priority`, below the audio thread (80):
/// a thread that stamps what comes (the MIDI reader, #537) wakes when it
/// comes, not when the scheduler gets round to it. False without the right.
pub fn setThreadFifo(priority: c_int) bool {
    if (comptime !has_libc) return false;
    const param = sched_param_t{ .sched_priority = priority };
    return posix.sched_setscheduler(0, SCHED_FIFO, &param) == 0;
}

/// Pin current thread to a specific CPU core.
/// If core_id is null, auto-detects best core (avoids core 0, prefers high IDs).
/// Returns the pinned core ID, or null on failure.
pub fn pinToCore(core_id: ?u32) ?u32 {
    if (comptime !has_libc) return null;
    const target_core = core_id orelse autoDetectCore();
    if (target_core) |core| {
        var mask = std.mem.zeroes(cpu_set_t);
        const word_idx = core / 64;
        const bit_idx: u6 = @intCast(core % 64);
        mask.bits[word_idx] |= @as(u64, 1) << bit_idx;
        if (posix.sched_setaffinity(0, @sizeOf(cpu_set_t), &mask) == 0) {
            return core;
        }
    }
    return null;
}

/// Lock all memory of the process, now and later: a page once touched never
/// leaves. Untouched pages are not brought in for it (MCL_ONFAULT): what
/// the audio thread reads is resident already (prepare_realtime and
/// lockCurrentMemory before it starts, its stack below), and the threads of
/// the WebSocket library have 16 MiB of stack each that nobody can size,
/// of which they use a few pages. Returns true on success.
pub fn lockMemory() bool {
    if (comptime !has_libc) return false;
    if (posix.mlockall(MCL_CURRENT | MCL_FUTURE | MCL_ONFAULT) == 0) return true;
    return posix.mlockall(MCL_CURRENT | MCL_FUTURE) == 0;
}

/// Lock the pages the process has now (#537, H6): the engine after
/// prepare_realtime. Only the ALSA backend locked memory, in its audio
/// thread; under JACK or PipeWire the engine could be paged out and the
/// audio thread fault on it. Not MCL_FUTURE: the UI's WebKit in the same
/// process allocates a lot later on.
pub fn lockCurrentMemory() bool {
    if (comptime !has_libc) return false;
    return posix.mlockall(MCL_CURRENT) == 0;
}

/// Pre-fault the stack the audio thread may come to use, by writing zeros
/// every 4 KB. Must be called BEFORE the audio loop: lockMemory keeps a
/// page once touched, it does not bring the rest of the stack in. 2 MiB: the
/// largest frame of an audio thread in a release build is 85 KB (a block of
/// the spectral engine), of any function 625 KB. Only for a thread with the
/// default stack of 16 MiB.
pub noinline fn prefaultStack() void {
    const size = AUDIO_STACK_RESIDENT;
    var buf: [size]u8 = undefined;
    var i: usize = 0;
    while (i < size) : (i += 4096) {
        const ptr: *volatile u8 = @ptrCast(&buf[i]);
        ptr.* = 0;
    }
    // Touch last byte too
    const ptr: *volatile u8 = @ptrCast(&buf[size - 1]);
    ptr.* = 0;
}

const AUDIO_STACK_RESIDENT = WORKER_STACK_SIZE;

/// Pre-fault a contiguous f32 buffer by writing each page its own value. A
/// page only read is the kernel's shared page of zeros, and the first write
/// after it would fault all the same. Called before the first block.
pub fn prefaultBuffer(buf: []f32) void {
    if (buf.len == 0) return;
    const byte_ptr: [*]volatile u8 = @ptrCast(buf.ptr);
    const byte_len = buf.len * @sizeOf(f32);
    var i: usize = 0;
    while (i < byte_len) : (i += 4096) {
        byte_ptr[i] = byte_ptr[i];
    }
    // Touch last byte
    byte_ptr[byte_len - 1] = byte_ptr[byte_len - 1];
}

// ── Convenience: Setup Everything ───────────────────────────────────

/// Setup audio thread with all RT hardening measures.
/// Call this at the START of the audio thread, BEFORE any audio processing.
/// Returns diagnostics with achieved levels and warnings.
pub fn setupAudioThread(opts: SetupOptions) RtDiagnostics {
    var diag = RtDiagnostics{};

    // 1. Lock memory (before anything else — prevents future page faults)
    diag.memory_locked = lockMemory();
    if (!diag.memory_locked) {
        diag.addWarning("mlockall failed — page faults possible in RT thread");
    }

    // 2. Set thread priority (fallback chain)
    diag.scheduler = setThreadPriority();
    if (!diag.scheduler.isRt()) {
        diag.addWarning("RT priority not available — set rtprio in /etc/security/limits.conf");
    }

    // 3. Pin to CPU core
    diag.cpu_pinned = pinToCore(opts.preferred_core);
    if (diag.cpu_pinned == null) {
        diag.addWarning("CPU affinity failed — thread may migrate between cores");
    }

    // 4. Pre-fault stack
    prefaultStack();
    diag.stack_prefaulted = true;

    // 5. Read environment diagnostics (best-effort, non-critical)
    readKernelPreempt(&diag);
    readCpuGovernor(&diag);
    readRtprioLimit(&diag);
    readLockedPageMoves(&diag);

    return diag;
}

// ── Environment Diagnostics (sysfs/procfs reads) ────────────────────

/// Read kernel preemption mode from sysfs.
fn readKernelPreempt(diag: *RtDiagnostics) void {
    // Try /sys/kernel/debug/sched/preempt first (modern kernels)
    if (readSysFile("/sys/kernel/debug/sched/preempt")) |content| {
        copyToBuf(&diag.kernel_preempt, &diag.kernel_preempt_len, content);
        if (!std.mem.startsWith(u8, content, "full")) {
            diag.addWarning("Kernel preemption not 'full' — XRuns more likely under load");
        }
        return;
    }
    // Fallback: parse /proc/cmdline for preempt= parameter
    if (readSysFile("/proc/cmdline")) |cmdline| {
        if (std.mem.indexOf(u8, cmdline, "preempt=")) |idx| {
            const after = cmdline[idx + 8 ..];
            const end = std.mem.indexOfAny(u8, after, " \t\n") orelse after.len;
            copyToBuf(&diag.kernel_preempt, &diag.kernel_preempt_len, after[0..end]);
            return;
        }
    }
    copyToBuf(&diag.kernel_preempt, &diag.kernel_preempt_len, "unknown");
}

/// Read CPU frequency governor.
fn readCpuGovernor(diag: *RtDiagnostics) void {
    if (readSysFile("/sys/devices/system/cpu/cpu0/cpufreq/scaling_governor")) |gov| {
        copyToBuf(&diag.cpu_governor, &diag.cpu_governor_len, gov);
        if (std.mem.startsWith(u8, gov, "powersave")) {
            diag.addWarning("CPU governor is 'powersave' — consider 'performance' or 'schedutil'");
        }
    } else {
        copyToBuf(&diag.cpu_governor, &diag.cpu_governor_len, "unknown");
    }
}

/// Read whether compaction may move the pages locked above.
fn readLockedPageMoves(diag: *RtDiagnostics) void {
    if (readSysFile("/proc/sys/vm/compact_unevictable_allowed")) |content| {
        diag.locked_page_moves = parseLockedPageMoves(content);
    }
    if (diag.locked_page_moves == .allowed) {
        diag.addWarning("kernel may move locked pages (dropouts) — sysctl vm.compact_unevictable_allowed=0");
    }
}

/// Read max realtime priority from /proc/self/limits.
fn readRtprioLimit(diag: *RtDiagnostics) void {
    if (readSysFile("/proc/self/limits")) |content| {
        // Find "Max realtime priority" line
        var iter = std.mem.splitScalar(u8, content, '\n');
        while (iter.next()) |line| {
            if (std.mem.indexOf(u8, line, "Max realtime priority")) |_| {
                // Parse the soft limit (first number after fixed columns)
                // Format: "Max realtime priority     80                   80"
                // Skip the label, find first digit sequence
                var i: usize = 0;
                // Skip past "Max realtime priority"
                while (i < line.len and !(line[i] >= '0' and line[i] <= '9') and line[i] != 'u') : (i += 1) {}
                if (i < line.len and line[i] >= '0' and line[i] <= '9') {
                    var val: u32 = 0;
                    while (i < line.len and line[i] >= '0' and line[i] <= '9') : (i += 1) {
                        val = val * 10 + @as(u32, line[i] - '0');
                    }
                    diag.rtprio_limit = val;
                }
                break;
            }
        }
    }
}

// ── Stacks of the threads beside the audio thread ──────────────────
/// The stack of a thread that is not the audio thread (#537, O-C). Zig
/// gives a thread 16 MiB, and with mlockall every page of it is locked:
/// twenty threads held 320 MB of the 887 MB the engine locked. The audio
/// threads keep the default (their frames are large in a debug build).
pub const WORKER_STACK_SIZE: usize = 2 * 1024 * 1024;

// ── Auto-Detect Best Core ───────────────────────────────────────────

/// Pick the core for the audio thread (#537, O12): of the cores this
/// process may run on (`sched_getaffinity`: a cpuset or `taskset` narrows
/// them), the strongest. It took the highest number of all online cores:
/// on a hybrid Intel CPU that is an efficiency core, and a core outside
/// the allowed set could not be taken at all.
fn autoDetectCore() ?u32 {
    var set: std.os.linux.cpu_set_t = std.mem.zeroes(std.os.linux.cpu_set_t);
    if (std.os.linux.sched_getaffinity(0, @sizeOf(std.os.linux.cpu_set_t), &set) != 0) return null;
    var allowed: [256]u32 = undefined;
    var strength: [256]u64 = undefined;
    var n: usize = 0;
    for (set, 0..) |word, w| {
        var bits = word;
        while (bits != 0 and n < allowed.len) : (bits &= bits - 1) {
            const cpu: u32 = @intCast(w * @bitSizeOf(usize) + @ctz(bits));
            allowed[n] = cpu;
            strength[n] = coreStrength(cpu);
            n += 1;
        }
    }
    return pickAudioCore(allowed[0..n], strength[0..n]);
}

/// How strong a core is: its capacity as the scheduler knows it (hybrid
/// CPUs: performance cores 1024, efficiency cores less), else its highest
/// clock, else nothing known (0).
fn coreStrength(cpu: u32) u64 {
    var path_buf: [96]u8 = undefined;
    if (std.fmt.bufPrint(&path_buf, "/sys/devices/system/cpu/cpu{d}/cpu_capacity", .{cpu})) |path| {
        if (readSysFile(path)) |content| {
            if (parseU32(std.mem.trim(u8, content, " \t\n\r"))) |capacity| return capacity;
        }
    } else |_| {}
    if (std.fmt.bufPrint(&path_buf, "/sys/devices/system/cpu/cpu{d}/cpufreq/cpuinfo_max_freq", .{cpu})) |path| {
        if (readSysFile(path)) |content| {
            if (parseU32(std.mem.trim(u8, content, " \t\n\r"))) |khz| return khz;
        }
    } else |_| {}
    return 0;
}

/// Of `allowed` cores with their `strength`, the strongest; on a tie the
/// highest number. Core 0 (where the interrupts go) only when it is the
/// only one.
pub fn pickAudioCore(allowed: []const u32, strength: []const u64) ?u32 {
    var best: ?usize = null;
    for (allowed, strength, 0..) |cpu, s, i| {
        if (cpu == 0 and allowed.len > 1) continue;
        if (best) |b| {
            if (s < strength[b] or (s == strength[b] and cpu < allowed[b])) continue;
        }
        best = i;
    }
    if (best) |b| return allowed[b];
    return if (allowed.len > 0) allowed[0] else null;
}

test "rt: the audio core is the strongest allowed, not the highest number (#537)" {
    // A hybrid CPU: 0-3 performance threads (1024), 4-11 efficiency (580).
    const cpus = [_]u32{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11 };
    const caps = [_]u64{ 1024, 1024, 1024, 1024, 580, 580, 580, 580, 580, 580, 580, 580 };
    try std.testing.expectEqual(@as(?u32, 3), pickAudioCore(&cpus, &caps));
    // Nothing known of the cores: the highest number, as before.
    const unknown = [_]u64{0} ** 12;
    try std.testing.expectEqual(@as(?u32, 11), pickAudioCore(&cpus, &unknown));
    // A cpuset of efficiency cores only.
    try std.testing.expectEqual(@as(?u32, 7), pickAudioCore(&[_]u32{ 5, 6, 7 }, &[_]u64{ 580, 580, 580 }));
    // Core 0 only when alone.
    try std.testing.expectEqual(@as(?u32, 1), pickAudioCore(&[_]u32{ 0, 1 }, &[_]u64{ 1024, 580 }));
    try std.testing.expectEqual(@as(?u32, 0), pickAudioCore(&[_]u32{0}, &[_]u64{0}));
    try std.testing.expectEqual(@as(?u32, null), pickAudioCore(&[_]u32{}, &[_]u64{}));
}

// ── Helpers ─────────────────────────────────────────────────────────

/// Read a sysfs/procfs file into a stack buffer. Returns trimmed content or null.
var sys_read_buf: [4096]u8 = undefined;

fn readSysFile(path: []const u8) ?[]const u8 {
    const file = std.fs.openFileAbsolute(path, .{}) catch return null;
    defer file.close();
    const n = file.read(&sys_read_buf) catch return null;
    if (n == 0) return null;
    return std.mem.trim(u8, sys_read_buf[0..n], " \t\n\r");
}

fn copyToBuf(dest: *[32]u8, len: *u8, src: []const u8) void {
    const n: u8 = @intCast(@min(src.len, 32));
    @memcpy(dest[0..n], src[0..n]);
    len.* = n;
}

fn parseU32(s: []const u8) ?u32 {
    const trimmed = std.mem.trim(u8, s, " \t\n\r");
    if (trimmed.len == 0) return null;
    var val: u32 = 0;
    for (trimmed) |c| {
        if (c < '0' or c > '9') return null;
        val = val * 10 + @as(u32, c - '0');
    }
    return val;
}

// ── Print Diagnostics ───────────────────────────────────────────────

/// Print RT diagnostics to stderr (for startup reporting).
/// Call from main thread AFTER setupAudioThread() returns.
pub fn printDiagnostics(diag: *const RtDiagnostics) void {
    std.debug.print("\nWorldSynth RT Environment:\n", .{});
    std.debug.print("  Scheduler:   {s:<36} [{s}]\n", .{
        diag.scheduler.label(),
        if (diag.scheduler.isRt()) "OK" else "WARN",
    });
    if (diag.cpu_pinned) |core| {
        std.debug.print("  CPU Pinned:  Core {d:<32} [OK]\n", .{core});
    } else {
        std.debug.print("  CPU Pinned:  not pinned                          [WARN]\n", .{});
    }
    std.debug.print("  Memory Lock: {s:<36} [{s}]\n", .{
        if (diag.memory_locked) "active" else "failed",
        if (diag.memory_locked) "OK" else "WARN",
    });
    std.debug.print("  Stack:       {d}KB pre-faulted{s:>21} [{s}]\n", .{
        @as(u32, 64),
        "",
        if (diag.stack_prefaulted) "OK" else "WARN",
    });
    const preempt = diag.getKernelPreempt();
    std.debug.print("  Preemption:  {s:<36} [{s}]\n", .{
        if (preempt.len > 0) preempt else "unknown",
        if (std.mem.startsWith(u8, preempt, "full")) "OK" else "WARN",
    });
    const gov = diag.getCpuGovernor();
    std.debug.print("  CPU Governor: {s:<35} [{s}]\n", .{
        if (gov.len > 0) gov else "unknown",
        if (std.mem.startsWith(u8, gov, "powersave")) "WARN" else "OK",
    });
    if (diag.rtprio_limit > 0) {
        std.debug.print("  RTPRIO Limit: {d}\n", .{diag.rtprio_limit});
    }
    std.debug.print("  Locked Pages: {s:<35} [{s}]\n", .{
        switch (diag.locked_page_moves) {
            .off => "stay in place",
            .allowed => "may be moved by compaction",
            .unknown => "unknown",
        },
        if (diag.locked_page_moves == .allowed) "WARN" else "OK",
    });

    // Print warnings
    if (diag.warning_count > 0) {
        std.debug.print("  Warnings:\n", .{});
        for (0..diag.warning_count) |i| {
            const w = diag.getWarning(i);
            if (w.len > 0) std.debug.print("    - {s}\n", .{w});
        }
    }
    std.debug.print("\n", .{});
}

// ── Tests ───────────────────────────────────────────────────────────

test "parseLockedPageMoves reads the sysctl value" {
    try std.testing.expectEqual(LockedPageMoves.off, parseLockedPageMoves("0\n"));
    try std.testing.expectEqual(LockedPageMoves.allowed, parseLockedPageMoves("1\n"));
    try std.testing.expectEqual(LockedPageMoves.unknown, parseLockedPageMoves(""));
    try std.testing.expectEqual(LockedPageMoves.unknown, parseLockedPageMoves("2"));
}

test "locked pages that may be moved raise a warning" {
    var diag = RtDiagnostics{};
    readLockedPageMoves(&diag);
    // The value depends on the machine; the warning has to follow it.
    const warned = diag.warning_count == 1 and std.mem.indexOf(u8, diag.getWarning(0), "compact_unevictable_allowed") != null;
    try std.testing.expectEqual(diag.locked_page_moves == .allowed, warned);
}

test "SchedulerLevel labels" {
    try std.testing.expectEqualStrings("SCHED_FIFO (priority 80)", SchedulerLevel.fifo_high.label());
    try std.testing.expectEqualStrings("SCHED_FIFO (priority 50)", SchedulerLevel.fifo_low.label());
    try std.testing.expectEqualStrings("SCHED_RR (priority 50)", SchedulerLevel.rr.label());
    try std.testing.expectEqualStrings("nice -20", SchedulerLevel.nice.label());
    try std.testing.expectEqualStrings("none (default scheduler)", SchedulerLevel.none.label());
}

test "SchedulerLevel isRt" {
    try std.testing.expect(SchedulerLevel.fifo_high.isRt());
    try std.testing.expect(SchedulerLevel.fifo_low.isRt());
    try std.testing.expect(SchedulerLevel.rr.isRt());
    try std.testing.expect(!SchedulerLevel.nice.isRt());
    try std.testing.expect(!SchedulerLevel.none.isRt());
}

test "RtDiagnostics addWarning" {
    var diag = RtDiagnostics{};
    diag.addWarning("test warning 1");
    diag.addWarning("test warning 2");
    try std.testing.expectEqual(@as(u8, 2), diag.warning_count);
    try std.testing.expectEqualStrings("test warning 1", diag.getWarning(0));
    try std.testing.expectEqualStrings("test warning 2", diag.getWarning(1));
    try std.testing.expectEqualStrings("", diag.getWarning(2)); // out of bounds
}

test "RtDiagnostics max warnings" {
    var diag = RtDiagnostics{};
    for (0..RtDiagnostics.MAX_WARNINGS + 2) |i| {
        _ = i;
        diag.addWarning("overflow test");
    }
    try std.testing.expectEqual(@as(u8, RtDiagnostics.MAX_WARNINGS), diag.warning_count);
}

test "cpu_set_t size" {
    // Linux cpu_set_t is 128 bytes = 1024 bits
    try std.testing.expectEqual(@as(usize, 128), @sizeOf(cpu_set_t));
}

test "sched_param_t layout" {
    try std.testing.expectEqual(@as(usize, 4), @sizeOf(sched_param_t));
}

test "parseU32 basic" {
    try std.testing.expectEqual(@as(?u32, 15), parseU32("15"));
    try std.testing.expectEqual(@as(?u32, 0), parseU32("0"));
    try std.testing.expectEqual(@as(?u32, 1023), parseU32("1023"));
    try std.testing.expectEqual(@as(?u32, null), parseU32(""));
    try std.testing.expectEqual(@as(?u32, null), parseU32("abc"));
    try std.testing.expectEqual(@as(?u32, 7), parseU32(" 7 "));
}

test "copyToBuf basic" {
    var buf: [32]u8 = .{0} ** 32;
    var len: u8 = 0;
    copyToBuf(&buf, &len, "hello");
    try std.testing.expectEqual(@as(u8, 5), len);
    try std.testing.expectEqualStrings("hello", buf[0..len]);
}

test "copyToBuf truncation" {
    var buf: [32]u8 = .{0} ** 32;
    var len: u8 = 0;
    const long = "this string is definitely longer than 32 characters and should be truncated";
    copyToBuf(&buf, &len, long);
    try std.testing.expectEqual(@as(u8, 32), len);
}

/// How many of the pages of `bytes` are in memory.
fn resident_pages(bytes: []align(std.heap.page_size_min) u8) !usize {
    var in_memory: [4096]u8 = undefined;
    const pages = bytes.len / std.heap.pageSize();
    if (std.os.linux.E.init(std.os.linux.syscall3(.mincore, @intFromPtr(bytes.ptr), bytes.len, @intFromPtr(&in_memory))) != .SUCCESS) return error.Mincore;
    var n: usize = 0;
    for (in_memory[0..pages]) |flag| n += flag & 1;
    return n;
}

test "locked memory: what was resident stays, what nobody touched is not brought in, what is touched later is there" {
    const SIZE = 1024 * 1024; // 256 pages
    const pages = SIZE / std.heap.pageSize();
    const map = struct {
        fn fresh() ![]align(std.heap.page_size_min) u8 {
            return std.posix.mmap(null, SIZE, std.posix.PROT.READ | std.posix.PROT.WRITE, .{ .TYPE = .PRIVATE, .ANONYMOUS = true }, -1, 0);
        }
    }.fresh;
    const used = try map();
    defer std.posix.munmap(used);
    const unused = try map(); // the rest of a stack
    defer std.posix.munmap(unused);
    @memset(used, 1);
    // The kernel counts the whole address space of the process against
    // RLIMIT_MEMLOCK, not what is in memory: a limit of 8 MiB is too little.
    if (!lockMemory()) return error.SkipZigTest;
    defer _ = posix.munlockall();
    const later = try map();
    defer std.posix.munmap(later);
    const counted = [_]usize{ try resident_pages(used), try resident_pages(unused), try resident_pages(later) };
    std.debug.print("\n  locked memory, pages of {d}: used {d}, unused {d}, mapped later {d}\n", .{ pages, counted[0], counted[1], counted[2] });
    try std.testing.expectEqual(pages, counted[0]);
    try std.testing.expectEqual(@as(usize, 0), counted[1]);
    try std.testing.expectEqual(@as(usize, 0), counted[2]);
    @memset(later, 1);
    try std.testing.expectEqual(pages, try resident_pages(later));
}

test "prefaultStack does not crash" {
    // Smoke test — just ensure it runs without segfault.
    prefaultStack();
}

test "prefaultBuffer leaves every sample as it was" {
    var buf: [3000]f32 = undefined;
    for (&buf, 0..) |*v, i| v.* = @floatFromInt(i);
    prefaultBuffer(&buf);
    for (buf, 0..) |v, i| try std.testing.expectEqual(@as(f32, @floatFromInt(i)), v);
}

test "autoDetectCore returns value on Linux" {
    // On any Linux system, /sys/devices/system/cpu/online should exist
    const core = autoDetectCore();
    // Should return something (or null on non-Linux/restricted environments)
    if (core) |c| {
        try std.testing.expect(c < 1024); // Reasonable core count
    }
}

test "RtDiagnostics getKernelPreempt and getCpuGovernor" {
    var diag = RtDiagnostics{};
    copyToBuf(&diag.kernel_preempt, &diag.kernel_preempt_len, "voluntary");
    copyToBuf(&diag.cpu_governor, &diag.cpu_governor_len, "schedutil");
    try std.testing.expectEqualStrings("voluntary", diag.getKernelPreempt());
    try std.testing.expectEqualStrings("schedutil", diag.getCpuGovernor());
}

test "setThreadPriority returns a valid level" {
    // On CI/unprivileged systems this may return .none or .nice — that's fine.
    // Without libc, always returns .none.
    const level = setThreadPriority();
    _ = level.label();
    _ = level.isRt();
    if (comptime !has_libc) {
        try std.testing.expectEqual(SchedulerLevel.none, level);
    }
}
