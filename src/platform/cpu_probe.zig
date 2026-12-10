const std = @import("std");
const features = @import("cpu_features.zig");

// ── Reading the CPU, for the guards built for the baseline (#546) ─────
// Imported only by cpu_guard.zig (the standalone) and cpu_check.zig (the
// plugin), each built as an object for the baseline x86-64: this code runs
// on a CPU that may lack every instruction of x86-64-v3, so it must not be
// compiled with them.

fn cpuid(leaf: u32, subleaf: u32) [4]u32 {
    var a: u32 = undefined;
    var b: u32 = undefined;
    var c: u32 = undefined;
    var d: u32 = undefined;
    asm volatile ("cpuid"
        : [a] "={eax}" (a),
          [b] "={ebx}" (b),
          [c] "={ecx}" (c),
          [d] "={edx}" (d),
        : [leaf] "{eax}" (leaf),
          [subleaf] "{ecx}" (subleaf),
    );
    return .{ a, b, c, d };
}

fn xgetbv() u64 {
    var lo: u32 = undefined;
    var hi: u32 = undefined;
    asm volatile ("xgetbv"
        : [lo] "={eax}" (lo),
          [hi] "={edx}" (hi),
        : [xcr] "{ecx}" (@as(u32, 0)),
    );
    return (@as(u64, hi) << 32) | lo;
}

fn read() features.Cpuid {
    const max_leaf = cpuid(0, 0)[0];
    const leaf1 = cpuid(1, 0);
    const osxsave = (leaf1[2] >> 27) & 1 == 1;
    const max_ext = cpuid(0x80000000, 0)[0];
    return .{
        .leaf1_ecx = leaf1[2],
        .leaf7_ebx = if (max_leaf >= 7) cpuid(7, 0)[1] else 0,
        .ext1_ecx = if (max_ext >= 0x80000001) cpuid(0x80000001, 0)[2] else 0,
        .xcr0 = if (osxsave) xgetbv() else 0,
    };
}

/// The first feature of x86-64-v3 this CPU lacks, or null.
pub fn lacking() ?[]const u8 {
    return features.missing(read());
}

/// Writes "<who>: this build needs an x86-64-v3 CPU ...; this CPU lacks
/// <what>. <then>" to stderr, with nothing but the write system call.
pub fn tell(who: []const u8, what: []const u8, then: []const u8) void {
    const linux = std.os.linux;
    const head = ": this build needs an x86-64-v3 CPU (AVX2, FMA, BMI2; Intel since 2013, AMD since 2015); this CPU lacks ";
    _ = linux.write(2, who.ptr, who.len);
    _ = linux.write(2, head.ptr, head.len);
    _ = linux.write(2, what.ptr, what.len);
    _ = linux.write(2, then.ptr, then.len);
}
