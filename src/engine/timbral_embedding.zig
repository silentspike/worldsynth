const std = @import("std");
const builtin = @import("builtin");
const math = std.math;
const build_options = @import("build_options");
const onnx = @import("../io/onnx_runtime.zig");

// ── Timbral Embedding (WP-072) ─────────────────────────────────────
// Audio → 256-dim embedding vector via ONNX model (optional).
// Cosine similarity search for preset browser. SIMD-optimised.
// Graceful degradation without ONNX model.

pub const EMBEDDING_DIM: usize = 256;
pub const MAX_RESULTS: usize = 64;

pub const Embedding = [EMBEDDING_DIM]f32;

pub const SearchResult = struct {
    index: usize,
    similarity: f32,
};

pub const EmbeddingError = error{
    NeuralDisabled,
    NoModel,
    RuntimeFailure,
};

pub const EmbeddingModel = struct {
    session: ?onnx.OnnxSession,

    /// Init with optional ONNX model path. Pass null for no-model mode.
    pub fn init(model_path: ?[*:0]const u8) EmbeddingModel {
        if (model_path) |path| {
            const session = onnx.OnnxSession.init(path) catch |err| {
                switch (err) {
                    error.NeuralDisabled, error.ApiBaseUnavailable, error.ApiUnavailable => {},
                    else => {},
                }
                return .{ .session = null };
            };
            return .{ .session = session };
        }
        return .{ .session = null };
    }

    /// Compute embedding for audio buffer. Returns error if no model loaded.
    pub fn embed(self: *EmbeddingModel, audio: []const f32) EmbeddingError!Embedding {
        var sess = self.session orelse return EmbeddingError.NoModel;
        var output: Embedding = .{0.0} ** EMBEDDING_DIM;
        sess.run(audio, &output) catch return EmbeddingError.RuntimeFailure;
        return output;
    }

    pub fn deinit(self: *EmbeddingModel) void {
        if (self.session) |*sess| {
            sess.deinit();
            self.session = null;
        }
    }
};

/// Cosine similarity between two embedding vectors. SIMD-optimised.
/// Returns value in [-1, 1]. Returns 0 for zero-norm vectors.
pub fn cosine_similarity(a: *const Embedding, b: *const Embedding) f32 {
    const VEC_LEN = 8;
    const NUM_CHUNKS = EMBEDDING_DIM / VEC_LEN; // 32 chunks

    var dot: f32 = 0.0;
    var norm_a: f32 = 0.0;
    var norm_b: f32 = 0.0;

    for (0..NUM_CHUNKS) |c| {
        const offset = c * VEC_LEN;
        const va: @Vector(VEC_LEN, f32) = a[offset..][0..VEC_LEN].*;
        const vb: @Vector(VEC_LEN, f32) = b[offset..][0..VEC_LEN].*;

        dot += @reduce(.Add, va * vb);
        norm_a += @reduce(.Add, va * va);
        norm_b += @reduce(.Add, vb * vb);
    }

    const denom = @sqrt(norm_a) * @sqrt(norm_b);
    if (denom < 1e-20) return 0.0;
    return math.clamp(dot / denom, -1.0, 1.0);
}

/// Brute-force nearest-neighbor search. Returns number of results written.
/// Results sorted by descending similarity.
pub fn search(
    query: *const Embedding,
    db: []const Embedding,
    results: []SearchResult,
) usize {
    if (results.len == 0 or db.len == 0) return 0;
    const max_k = @min(results.len, db.len);
    var count: usize = 0;

    for (db, 0..) |*entry, idx| {
        const sim = cosine_similarity(query, entry);

        // Insertion sort into results (descending by similarity).
        if (count < max_k) {
            // Still filling up results — insert and sort.
            results[count] = .{ .index = idx, .similarity = sim };
            count += 1;
            // Bubble up.
            var i = count - 1;
            while (i > 0 and results[i].similarity > results[i - 1].similarity) {
                const tmp = results[i];
                results[i] = results[i - 1];
                results[i - 1] = tmp;
                i -= 1;
            }
        } else if (sim > results[count - 1].similarity) {
            // Replace worst result.
            results[count - 1] = .{ .index = idx, .similarity = sim };
            // Bubble up.
            var i = count - 1;
            while (i > 0 and results[i].similarity > results[i - 1].similarity) {
                const tmp = results[i];
                results[i] = results[i - 1];
                results[i - 1] = tmp;
                i -= 1;
            }
        }
    }

    return count;
}

// ── Tests ──────────────────────────────────────────────────────────

fn makeEmbedding(val: f32) Embedding {
    return .{val} ** EMBEDDING_DIM;
}

test "AC-1: Verschiedene Vektoren verschiedene Similarity" {
    var t = try std.time.Timer.start();

    var a: Embedding = undefined;
    var b: Embedding = undefined;
    for (0..EMBEDDING_DIM) |i| {
        a[i] = @sin(@as(f32, @floatFromInt(i)) * 0.1);
        b[i] = @cos(@as(f32, @floatFromInt(i)) * 0.3);
    }

    const sim = cosine_similarity(&a, &b);
    try std.testing.expect(sim < 1.0);
    try std.testing.expect(sim > -1.0);

    const elapsed = @as(f64, @floatFromInt(t.read())) / 1_000_000.0;
    std.debug.print("\n[WP-072] AC-1: sim={d:.4} (different) [{d:.2}ms]\n", .{ sim, elapsed });
}

test "AC-2: Aehnliche Vektoren hohe Cosine Similarity" {
    var t = try std.time.Timer.start();

    var a: Embedding = undefined;
    var b: Embedding = undefined;
    for (0..EMBEDDING_DIM) |i| {
        const base = @sin(@as(f32, @floatFromInt(i)) * 0.1);
        a[i] = base;
        b[i] = base + 0.01;
    }

    const sim = cosine_similarity(&a, &b);
    try std.testing.expect(sim > 0.99);

    const self_sim = cosine_similarity(&a, &a);
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), self_sim, 1e-6);

    const elapsed = @as(f64, @floatFromInt(t.read())) / 1_000_000.0;
    std.debug.print("\n[WP-072] AC-2: sim={d:.6}, self={d:.6} [{d:.2}ms]\n", .{ sim, self_sim, elapsed });
}

test "AC-3: Graceful degradation ohne Modell" {
    var t = try std.time.Timer.start();

    var model = EmbeddingModel.init(null);
    defer model.deinit();

    const dummy_audio = [_]f32{ 0.0, 0.1, 0.2 };
    const result = model.embed(&dummy_audio);
    try std.testing.expectError(EmbeddingError.NoModel, result);

    const elapsed = @as(f64, @floatFromInt(t.read())) / 1_000_000.0;
    std.debug.print("\n[WP-072] AC-3: graceful degradation PASS [{d:.2}ms]\n", .{elapsed});
}

test "AC-N1: Kein Crash ohne ONNX" {
    var t = try std.time.Timer.start();

    var model = EmbeddingModel.init(null);
    defer model.deinit();
    try std.testing.expect(model.session == null);

    const elapsed = @as(f64, @floatFromInt(t.read())) / 1_000_000.0;
    std.debug.print("\n[WP-072] AC-N1: no crash without ONNX [{d:.2}ms]\n", .{elapsed});
}

test "cosine_similarity: zero vectors" {
    var t = try std.time.Timer.start();

    const zero = makeEmbedding(0.0);
    const nonzero = makeEmbedding(1.0);
    try std.testing.expectEqual(@as(f32, 0.0), cosine_similarity(&zero, &zero));
    try std.testing.expectEqual(@as(f32, 0.0), cosine_similarity(&zero, &nonzero));

    const elapsed = @as(f64, @floatFromInt(t.read())) / 1_000_000.0;
    std.debug.print("\n[WP-072] zero vectors: 0.0 [{d:.2}ms]\n", .{elapsed});
}

test "cosine_similarity: anti-parallel vectors" {
    var t = try std.time.Timer.start();

    const pos = makeEmbedding(1.0);
    const neg = makeEmbedding(-1.0);
    const sim = cosine_similarity(&pos, &neg);
    try std.testing.expectApproxEqAbs(@as(f32, -1.0), sim, 1e-6);

    const elapsed = @as(f64, @floatFromInt(t.read())) / 1_000_000.0;
    std.debug.print("\n[WP-072] anti-parallel: {d:.6} [{d:.2}ms]\n", .{ sim, elapsed });
}

test "search: returns sorted results" {
    var t = try std.time.Timer.start();

    var query: Embedding = undefined;
    for (0..EMBEDDING_DIM) |i| {
        query[i] = @as(f32, @floatFromInt(i));
    }

    var db: [5]Embedding = undefined;
    for (&db, 0..) |*entry, d| {
        for (0..EMBEDDING_DIM) |i| {
            const noise = @as(f32, @floatFromInt(d)) * @as(f32, @floatFromInt(i % 7));
            entry[i] = @as(f32, @floatFromInt(i)) + noise;
        }
    }

    var results: [3]SearchResult = undefined;
    const count = search(&query, &db, &results);
    try std.testing.expectEqual(@as(usize, 3), count);
    try std.testing.expect(results[0].similarity >= results[1].similarity);
    try std.testing.expect(results[1].similarity >= results[2].similarity);

    const elapsed = @as(f64, @floatFromInt(t.read())) / 1_000_000.0;
    std.debug.print("\n[WP-072] search sorted PASS [{d:.2}ms]\n", .{elapsed});
}

test "search: empty db returns 0" {
    var t = try std.time.Timer.start();

    const query = makeEmbedding(1.0);
    const db: [0]Embedding = .{};
    var results: [5]SearchResult = undefined;
    const count = search(&query, &db, &results);
    try std.testing.expectEqual(@as(usize, 0), count);

    const elapsed = @as(f64, @floatFromInt(t.read())) / 1_000_000.0;
    std.debug.print("\n[WP-072] empty db: 0 [{d:.2}ms]\n", .{elapsed});
}

test "benchmark: cosine_similarity latency" {
    const strict = builtin.mode == .ReleaseFast or builtin.mode == .ReleaseSmall;

    var a: Embedding = undefined;
    var b: Embedding = undefined;
    for (0..EMBEDDING_DIM) |i| {
        a[i] = @sin(@as(f32, @floatFromInt(i)) * 0.1);
        b[i] = @cos(@as(f32, @floatFromInt(i)) * 0.3);
    }

    const iters: usize = if (strict) 100_000 else 10_000;
    var timer = try std.time.Timer.start();

    for (0..iters) |_| {
        const sim = cosine_similarity(&a, &b);
        std.mem.doNotOptimizeAway(&sim);
    }

    const elapsed_ns = timer.read();
    const ns_per_op = elapsed_ns / iters;

    const budget_ns: u64 = if (strict) 1_000 else 100_000;
    const pass = ns_per_op < budget_ns;

    std.debug.print("\n[WP-072] cosine_similarity: {}ns/op (budget: {}ns) {s}\n", .{
        ns_per_op,
        budget_ns,
        if (pass) "PASS" else "<<< FAIL >>>",
    });

    if (strict) try std.testing.expect(pass);
}

test "benchmark: search 1000 embeddings" {
    const strict = builtin.mode == .ReleaseFast or builtin.mode == .ReleaseSmall;

    var rng = std.Random.DefaultPrng.init(42);
    const DB_SIZE = 1000;
    var db: [DB_SIZE]Embedding = undefined;
    for (&db) |*entry| {
        for (entry) |*v| {
            v.* = rng.random().float(f32) * 2.0 - 1.0;
        }
    }

    var query: Embedding = undefined;
    for (&query) |*v| {
        v.* = rng.random().float(f32) * 2.0 - 1.0;
    }

    var results: [10]SearchResult = undefined;
    const iters: usize = 10;
    var timer = try std.time.Timer.start();

    for (0..iters) |_| {
        const count = search(&query, &db, &results);
        std.mem.doNotOptimizeAway(&count);
    }

    const elapsed_ns = timer.read();
    const ms_per_op = @as(f64, @floatFromInt(elapsed_ns / iters)) / 1_000_000.0;

    const budget_ms: f64 = if (strict) 50.0 else 5000.0;
    const pass = ms_per_op < budget_ms;

    std.debug.print("\n[WP-072] search 1000: {d:.3}ms/op (budget: {d:.0}ms) {s}\n", .{
        ms_per_op,
        budget_ms,
        if (pass) "PASS" else "<<< FAIL >>>",
    });

    if (strict) try std.testing.expect(pass);
}
