const std = @import("std");

// ── What x86-64-v3 asks of a CPU (#546) ───────────────────────────────
// The engine is built for x86-64-v3 (AVX2, FMA, BMI2 ...). These are the
// CPUID bits of that level, apart from the instructions that read them
// (cpu_probe.zig), so that the guards of the standalone (cpu_guard.zig) and
// of the plugin (cpu_check.zig), both built for the baseline, and the tests
// share them.

pub const Cpuid = struct {
    /// Leaf 1: ECX.
    leaf1_ecx: u32,
    /// Leaf 7, subleaf 0: EBX.
    leaf7_ebx: u32,
    /// Leaf 0x80000001: ECX.
    ext1_ecx: u32,
    /// XCR0 as XGETBV reads it (0 when the OS has no XSAVE).
    xcr0: u64,
};

const Need = struct { name: []const u8, has: *const fn (Cpuid) bool };

fn bit(v: u32, n: u5) bool {
    return (v >> n) & 1 == 1;
}

const needs = [_]Need{
    .{ .name = "AVX (with the OS saving its registers)", .has = struct {
        fn f(c: Cpuid) bool {
            return bit(c.leaf1_ecx, 28) and bit(c.leaf1_ecx, 27) and (c.xcr0 & 0b110) == 0b110;
        }
    }.f },
    .{ .name = "AVX2", .has = struct {
        fn f(c: Cpuid) bool {
            return bit(c.leaf7_ebx, 5);
        }
    }.f },
    .{ .name = "FMA", .has = struct {
        fn f(c: Cpuid) bool {
            return bit(c.leaf1_ecx, 12);
        }
    }.f },
    .{ .name = "BMI1", .has = struct {
        fn f(c: Cpuid) bool {
            return bit(c.leaf7_ebx, 3);
        }
    }.f },
    .{ .name = "BMI2", .has = struct {
        fn f(c: Cpuid) bool {
            return bit(c.leaf7_ebx, 8);
        }
    }.f },
    .{ .name = "F16C", .has = struct {
        fn f(c: Cpuid) bool {
            return bit(c.leaf1_ecx, 29);
        }
    }.f },
    .{ .name = "MOVBE", .has = struct {
        fn f(c: Cpuid) bool {
            return bit(c.leaf1_ecx, 22);
        }
    }.f },
    .{ .name = "LZCNT", .has = struct {
        fn f(c: Cpuid) bool {
            return bit(c.ext1_ecx, 5);
        }
    }.f },
};

/// The first feature of x86-64-v3 the CPU lacks, or null.
pub fn missing(c: Cpuid) ?[]const u8 {
    for (needs) |need| {
        if (!need.has(c)) return need.name;
    }
    return null;
}

test "cpu features: a CPU with all of x86-64-v3 passes, one without AVX2 or FMA is named (#546)" {
    // An Alder Lake / Zen 3 as CPUID reports them (the bits that matter).
    const full = Cpuid{
        .leaf1_ecx = (1 << 12) | (1 << 22) | (1 << 27) | (1 << 28) | (1 << 29),
        .leaf7_ebx = (1 << 3) | (1 << 5) | (1 << 8),
        .ext1_ecx = 1 << 5,
        .xcr0 = 0b111,
    };
    try std.testing.expectEqual(@as(?[]const u8, null), missing(full));
    // Sandy Bridge: AVX, no AVX2, no FMA, no BMI.
    var sandy = full;
    sandy.leaf7_ebx = 0;
    sandy.leaf1_ecx &= ~@as(u32, (1 << 12) | (1 << 22) | (1 << 29));
    try std.testing.expectEqualStrings("AVX2", missing(sandy).?);
    // AVX2 but the OS does not save the YMM registers.
    var no_os = full;
    no_os.xcr0 = 0b011;
    try std.testing.expectEqualStrings("AVX (with the OS saving its registers)", missing(no_os).?);
    var no_fma = full;
    no_fma.leaf1_ecx &= ~@as(u32, 1 << 12);
    try std.testing.expectEqualStrings("FMA", missing(no_fma).?);
}
