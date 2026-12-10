const std = @import("std");
const builtin = @import("builtin");

// -- Content-Addressable Storage (WP-070) -------------------------------------
// SHA-256 based CAS for preset/wavetable deduplication. Git-like directory
// structure: base_path/XX/YY/XXYYZZ... (first 4 hex chars split into 2 levels).
// IO-thread only — no audio-thread usage. Zero heap allocation in store/load.

pub const HASH_SIZE: usize = 32;
pub const HEX_SIZE: usize = 64;

const Sha256 = std.crypto.hash.sha2.Sha256;
const cpu_features = @import("../platform/cpu_features.zig");

/// Built for a target without the SHA extension (x86-64-v3 has none), the
/// standard library hashes in software: 50 ms for 2 MB on the appliance,
/// whose CPU has the extension, for a budget of 5 (#556). build.zig links
/// an object built for x86-64-v3 with SHA (sha256_ni.zig), taken when the
/// CPU has both; the values are the same.
const sha_ni_object = builtin.cpu.arch == .x86_64 and !builtin.cpu.has(.x86, .sha);
extern fn worldsynth_sha256_ni(data: [*]const u8, len: usize, out: *[32]u8) callconv(.c) void;

/// 0 not asked yet, 1 software, 2 the SHA extension.
var sha_choice = std.atomic.Value(u8).init(0);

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

/// Whether this CPU runs the object: x86-64-v3 (what it is built for
/// beside SHA) and the SHA extension (leaf 7, EBX bit 29).
fn cpu_runs_sha_object() bool {
    const max_leaf = cpuid(0, 0)[0];
    const leaf1 = cpuid(1, 0);
    const leaf7_ebx = if (max_leaf >= 7) cpuid(7, 0)[1] else 0;
    const max_ext = cpuid(0x80000000, 0)[0];
    var xcr0: u64 = 0;
    if ((leaf1[2] >> 27) & 1 == 1) {
        var lo: u32 = undefined;
        var hi: u32 = undefined;
        asm volatile ("xgetbv"
            : [lo] "={eax}" (lo),
              [hi] "={edx}" (hi),
            : [xcr] "{ecx}" (@as(u32, 0)),
        );
        xcr0 = (@as(u64, hi) << 32) | lo;
    }
    const seen: cpu_features.Cpuid = .{
        .leaf1_ecx = leaf1[2],
        .leaf7_ebx = leaf7_ebx,
        .ext1_ecx = if (max_ext >= 0x80000001) cpuid(0x80000001, 0)[2] else 0,
        .xcr0 = xcr0,
    };
    return cpu_features.missing(seen) == null and (leaf7_ebx >> 29) & 1 == 1;
}

fn sha_extension() bool {
    if (!sha_ni_object) return false;
    const known = sha_choice.load(.monotonic);
    if (known != 0) return known == 2;
    const runs = cpu_runs_sha_object();
    sha_choice.store(if (runs) 2 else 1, .monotonic);
    return runs;
}

// -- Hex Encoding -------------------------------------------------------------

pub fn hex_encode(hash_val: [HASH_SIZE]u8) [HEX_SIZE]u8 {
    const hex_chars = "0123456789abcdef";
    var result: [HEX_SIZE]u8 = undefined;
    for (hash_val, 0..) |byte, i| {
        result[i * 2] = hex_chars[byte >> 4];
        result[i * 2 + 1] = hex_chars[byte & 0x0f];
    }
    return result;
}

// -- ContentStore -------------------------------------------------------------

pub const ContentStore = struct {
    base_path: [256]u8,
    base_len: u8,

    pub fn init(path: []const u8) ContentStore {
        var self = ContentStore{
            .base_path = undefined,
            .base_len = @intCast(@min(path.len, 256)),
        };
        @memcpy(self.base_path[0..self.base_len], path[0..self.base_len]);
        return self;
    }

    /// Compute SHA-256 hash of data.
    pub fn hash(data: []const u8) [HASH_SIZE]u8 {
        var out: [Sha256.digest_length]u8 = undefined;
        // The constant first: an unoptimized build keeps a branch only a call
        // rules out, and with it a reference to an object that is not linked.
        if (sha_ni_object and sha_extension()) {
            worldsynth_sha256_ni(data.ptr, data.len, &out);
        } else {
            Sha256.hash(data, &out, .{});
        }
        return out;
    }

    /// Store data, return its SHA-256 hash. Deduplicates: skips write if
    /// content with the same hash already exists.
    pub fn store(self: *const ContentStore, data: []const u8) ![HASH_SIZE]u8 {
        const hash_val = ContentStore.hash(data);

        // Dedup: skip write if already stored.
        if (self.exists(hash_val)) return hash_val;

        // Build file path.
        var path_buf: [512]u8 = undefined;
        const file_path = try self.build_path(hash_val, &path_buf);

        // Create parent directories.
        const dir_end = std.mem.lastIndexOfScalar(u8, file_path, '/') orelse return error.InvalidPath;
        try std.fs.cwd().makePath(file_path[0..dir_end]);

        // Write content.
        const file = try std.fs.cwd().createFile(file_path, .{});
        defer file.close();
        try file.writeAll(data);

        return hash_val;
    }

    /// Load content by hash into caller-provided buffer. Returns slice of bytes read.
    pub fn load(self: *const ContentStore, hash_val: [HASH_SIZE]u8, buf: []u8) ![]u8 {
        var path_buf: [512]u8 = undefined;
        const file_path = try self.build_path(hash_val, &path_buf);

        const file = try std.fs.cwd().openFile(file_path, .{});
        defer file.close();

        const stat = try file.stat();
        const size: usize = @intCast(stat.size);
        if (size > buf.len) return error.BufferTooSmall;
        const bytes_read = try file.readAll(buf[0..size]);
        return buf[0..bytes_read];
    }

    /// Check if content with given hash exists in store.
    pub fn exists(self: *const ContentStore, hash_val: [HASH_SIZE]u8) bool {
        var path_buf: [512]u8 = undefined;
        const file_path = self.build_path(hash_val, &path_buf) catch return false;
        std.fs.cwd().access(file_path, .{}) catch return false;
        return true;
    }

    fn build_path(self: *const ContentStore, hash_val: [HASH_SIZE]u8, buf: *[512]u8) ![]u8 {
        const hex = hex_encode(hash_val);
        return std.fmt.bufPrint(buf, "{s}/{s}/{s}/{s}", .{
            self.base_path[0..self.base_len],
            hex[0..2],
            hex[2..4],
            &hex,
        });
    }
};

// -- Tests (WP-070 CAS) ------------------------------------------------------
// IMPORTANT: Every test/benchmark MUST start with `var t = try std.time.Timer.start();`
// and print elapsed time at the end: `[{d:.2}ms]`. This is mandatory for all new tests.

/// A directory of its own for every test and every process. The tests used
/// to share one and each deleted it at its start and its end: run at the
/// same time, one removed the files another had just stored (FileNotFound
/// in CI, as soon as the tests ran fast enough to overlap).
const TestDir = struct {
    buf: [96]u8 = undefined,
    len: usize = 0,

    fn init(comptime name: []const u8) TestDir {
        var dir: TestDir = .{};
        const made = std.fmt.bufPrint(&dir.buf, "/tmp/worldsynth-cas-test-{d}-" ++ name, .{std.os.linux.getpid()}) catch unreachable;
        dir.len = made.len;
        std.fs.cwd().deleteTree(made) catch {};
        return dir;
    }

    fn path(self: *const TestDir) []const u8 {
        return self.buf[0..self.len];
    }

    fn deinit(self: *const TestDir) void {
        std.fs.cwd().deleteTree(self.path()) catch {};
    }
};

test "WP-070 AC-1: same data produces same hash" {
    var t = try std.time.Timer.start();
    const data_a = "hello worldsynth preset data";
    const data_b = "hello worldsynth preset data";
    const data_c = "different preset data";

    const hash_a = ContentStore.hash(data_a);
    const hash_b = ContentStore.hash(data_b);
    const hash_c = ContentStore.hash(data_c);

    // Identical data → identical hash.
    try std.testing.expectEqualSlices(u8, &hash_a, &hash_b);

    // Different data → different hash.
    try std.testing.expect(!std.mem.eql(u8, &hash_a, &hash_c));

    const elapsed = @as(f64, @floatFromInt(t.read())) / 1_000_000.0;
    std.debug.print("\n[WP-070] AC-1: deterministic hash PASS [{d:.2}ms]\n", .{elapsed});
}

test "WP-070 AC-3: store/load roundtrip" {
    var t = try std.time.Timer.start();
    const dir = TestDir.init("roundtrip");
    defer dir.deinit();

    var cas = ContentStore.init(dir.path());
    const data = "preset binary payload for roundtrip test — 1234567890";

    // Store.
    const hash_val = try cas.store(data);
    try std.testing.expect(cas.exists(hash_val));

    // Load.
    var load_buf: [1024]u8 = undefined;
    const loaded = try cas.load(hash_val, &load_buf);

    try std.testing.expectEqualSlices(u8, data, loaded);

    // Store again — dedup (should not crash or duplicate).
    const hash_val2 = try cas.store(data);
    try std.testing.expectEqualSlices(u8, &hash_val, &hash_val2);

    const elapsed = @as(f64, @floatFromInt(t.read())) / 1_000_000.0;
    std.debug.print("\n[WP-070] AC-3: store/load roundtrip PASS [{d:.2}ms]\n", .{elapsed});
}

test "WP-070 dedup: 100 identical stores produce 1 entry" {
    var t = try std.time.Timer.start();
    const dir = TestDir.init("dedup");
    defer dir.deinit();

    var cas = ContentStore.init(dir.path());
    const data = "identical wavetable data for dedup verification";

    var first_hash: [HASH_SIZE]u8 = undefined;
    for (0..100) |i| {
        const h = try cas.store(data);
        if (i == 0) first_hash = h;
        try std.testing.expectEqualSlices(u8, &first_hash, &h);
    }
    try std.testing.expect(cas.exists(first_hash));

    const elapsed = @as(f64, @floatFromInt(t.read())) / 1_000_000.0;
    std.debug.print("\n[WP-070] dedup: 100 stores -> same hash PASS [{d:.2}ms]\n", .{elapsed});
}

test "WP-070 AC-B1: CAS benchmarks" {
    var t = try std.time.Timer.start();
    const dir = TestDir.init("bench");
    defer dir.deinit();

    // Simulate wavetable data: 256 frames * 2048 samples * 4 bytes = 2MB.
    const wt_size = 256 * 2048 * @sizeOf(f32);
    const data = try std.heap.page_allocator.alloc(u8, wt_size);
    defer std.heap.page_allocator.free(data);
    for (data, 0..) |*b, i| b.* = @truncate(i);

    const iterations: u64 = switch (builtin.mode) {
        .Debug => 5,
        .ReleaseSafe => 20,
        .ReleaseFast, .ReleaseSmall => 100,
    };

    // Warmup hash.
    _ = ContentStore.hash(data);

    // Benchmark: hash computation.
    var timer = try std.time.Timer.start();
    for (0..iterations) |_| {
        _ = ContentStore.hash(data);
    }
    const hash_ns = timer.read() / iterations;

    // Benchmark: store (first write).
    var cas = ContentStore.init(dir.path());
    timer.reset();
    const hash_val = try cas.store(data);
    const store_ns = timer.read();

    // Benchmark: exists lookup.
    timer.reset();
    for (0..iterations) |_| {
        _ = cas.exists(hash_val);
    }
    const lookup_ns = timer.read() / iterations;

    const hash_budget: u64 = switch (builtin.mode) {
        .Debug => 500_000_000, // 500ms (SHA-256 unoptimized ~100x slower)
        .ReleaseSafe => 20_000_000, // 20ms
        .ReleaseFast, .ReleaseSmall => 5_000_000, // 5ms (SHA-256 on 2MB data)
    };
    const lookup_budget: u64 = switch (builtin.mode) {
        .Debug => 1_000_000,
        .ReleaseSafe => 100_000,
        .ReleaseFast, .ReleaseSmall => 50_000, // 50µs (file existence check)
    };
    const store_budget: u64 = switch (builtin.mode) {
        .Debug => 1_000_000_000, // 1s (hash + file write, unoptimized)
        .ReleaseSafe => 100_000_000, // 100ms
        .ReleaseFast, .ReleaseSmall => 50_000_000, // 50ms (2MB file write)
    };

    const elapsed = @as(f64, @floatFromInt(t.read())) / 1_000_000.0;
    std.debug.print("\n[WP-070] AC-B1: hash={d}ns (budget {d}ns), lookup={d}ns (budget {d}ns), store={d}ns (budget {d}ns), mode={s} [{d:.2}ms total]\n", .{
        hash_ns, hash_budget, lookup_ns, lookup_budget, store_ns, store_budget, @tagName(builtin.mode), elapsed,
    });

    try std.testing.expect(hash_ns < hash_budget);
    try std.testing.expect(lookup_ns < lookup_budget);
    try std.testing.expect(store_ns < store_budget);
}

test "the hash with the SHA extension is the software's, for every length up to 300 bytes and for 2 MB (#556)" {
    if (!sha_ni_object or !cpu_runs_sha_object()) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const data = try alloc.alloc(u8, 2 * 1024 * 1024 + 7);
    defer alloc.free(data);
    var prng = std.Random.DefaultPrng.init(0x556);
    prng.random().bytes(data);
    var soft: [32]u8 = undefined;
    var ni: [32]u8 = undefined;
    for (0..301) |len| {
        Sha256.hash(data[0..len], &soft, .{});
        worldsynth_sha256_ni(data.ptr, len, &ni);
        try std.testing.expectEqualSlices(u8, &soft, &ni);
    }
    for ([_]usize{ 4095, 4096, 65_537, data.len }) |len| {
        Sha256.hash(data[0..len], &soft, .{});
        try std.testing.expectEqualSlices(u8, &soft, &ContentStore.hash(data[0..len]));
    }
    // And the store takes the extension where the CPU has it.
    try std.testing.expect(sha_extension());
}
