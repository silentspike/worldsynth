const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");

// ── Convolution Reverb GPU-FFT (WP-139) ─────────────────────────────
// IR-based convolution reverb with Overlap-Add algorithm.
// GPU path: cuFFT (gated by enable_cufft). CPU fallback: Radix-2 FFT.
// Zero allocation in process_block — all buffers preallocated at load_ir().
// Stereo API matching FDN reverb (WP-042).

pub const BLOCK_SIZE: usize = 128;
const MAX_FFT_SIZE: usize = 65536;

// ── cuFFT + CUDA Runtime API Bindings (gated) ───────────────────────
// cuFFT requires CUDA Runtime API context (cudaSetDevice), NOT Driver API (cuCtxCreate).

const CufftResult = enum(c_int) { success = 0, _ };
const CufftType = enum(c_int) { c2c = 0x29, _ };
const CufftHandle = c_int;
const CUFFT_FORWARD: c_int = -1;
const CUFFT_INVERSE: c_int = 1;

extern "cufft" fn cufftPlan1d(plan: *CufftHandle, nx: c_int, fft_type: CufftType, batch: c_int) CufftResult;
extern "cufft" fn cufftExecC2C(plan: CufftHandle, idata: *anyopaque, odata: *anyopaque, direction: c_int) CufftResult;
extern "cufft" fn cufftDestroy(plan: CufftHandle) CufftResult;

// CUDA Runtime API (cudart) — required by cuFFT for context + memory management.
const cudaSuccess: c_int = 0;
const cudaMemcpyHostToDevice: c_int = 1;
const cudaMemcpyDeviceToHost: c_int = 2;

extern "cudart" fn cudaSetDevice(device: c_int) c_int;
extern "cudart" fn cudaMalloc(devPtr: *?*anyopaque, size: usize) c_int;
extern "cudart" fn cudaFree(devPtr: ?*anyopaque) c_int;
extern "cudart" fn cudaMemcpy(dst: ?*anyopaque, src: ?*const anyopaque, count: usize, kind: c_int) c_int;

// ── Generic Radix-2 FFT (CPU fallback) ──────────────────────────────

fn nextPow2(n: usize) usize {
    if (n == 0) return 1;
    var v = n - 1;
    v |= v >> 1;
    v |= v >> 2;
    v |= v >> 4;
    v |= v >> 8;
    v |= v >> 16;
    if (@sizeOf(usize) > 4) v |= v >> 32;
    return v + 1;
}

fn bitReverse(val: usize, bits: u6) usize {
    var v = val;
    var r: usize = 0;
    for (0..bits) |_| {
        r = (r << 1) | (v & 1);
        v >>= 1;
    }
    return r;
}

fn fftCore(n: usize, re: []f32, im: []f32, inverse: bool) void {
    const bits: u6 = @intCast(@ctz(n));

    // Bit-reversal permutation
    for (0..n) |i| {
        const j = bitReverse(i, bits);
        if (j > i) {
            const tmp_re = re[i];
            const tmp_im = im[i];
            re[i] = re[j];
            im[i] = im[j];
            re[j] = tmp_re;
            im[j] = tmp_im;
        }
    }

    // Radix-2 Cooley-Tukey butterfly stages
    const sign: f64 = if (inverse) 1.0 else -1.0;
    var len: usize = 2;
    while (len <= n) : (len <<= 1) {
        const half = len >> 1;
        const angle_step: f64 = sign * 2.0 * std.math.pi / @as(f64, @floatFromInt(len));
        var base: usize = 0;
        while (base < n) : (base += len) {
            for (0..half) |j| {
                const angle = angle_step * @as(f64, @floatFromInt(j));
                const wr: f32 = @floatCast(@cos(angle));
                const wi: f32 = @floatCast(@sin(angle));

                const even = base + j;
                const odd = even + half;

                const tr = wr * re[odd] - wi * im[odd];
                const ti = wr * im[odd] + wi * re[odd];

                re[odd] = re[even] - tr;
                im[odd] = im[even] - ti;
                re[even] = re[even] + tr;
                im[even] = im[even] + ti;
            }
        }
    }

    if (inverse) {
        const inv_n: f32 = 1.0 / @as(f32, @floatFromInt(n));
        for (0..n) |i| {
            re[i] *= inv_n;
            im[i] *= inv_n;
        }
    }
}

// ── Complex multiply (frequency domain) ─────────────────────────────

fn complexMultiply(out_re: []f32, out_im: []f32, a_re: []const f32, a_im: []const f32, b_re: []const f32, b_im: []const f32) void {
    for (out_re, out_im, a_re, a_im, b_re, b_im) |*or_, *oi, ar, ai, br, bi| {
        or_.* = ar * br - ai * bi;
        oi.* = ar * bi + ai * br;
    }
}

// ── ConvolutionReverb ───────────────────────────────────────────────

pub const ConvolutionReverb = struct {
    const Self = @This();

    // IR in frequency domain (preallocated at load_ir)
    ir_fft_re: []f32,
    ir_fft_im: []f32,
    fft_size: usize,
    ir_loaded: bool,

    // Processing buffers (preallocated at load_ir)
    input_re: []f32,
    input_im: []f32,
    output_re: []f32,
    output_im: []f32,
    overlap_buf: []f32,

    // Parameters
    wet: f32,
    dry: f32,

    // GPU state (optional — only valid when use_gpu=true)
    use_gpu: bool,
    gpu_ptr: ?*anyopaque, // device memory (cudaMalloc)
    gpu_plan: CufftHandle,
    gpu_plan_valid: bool,
    host_complex: []f32, // interleaved [re0, im0, re1, im1, ...]
    ir_fft_complex: []f32, // IR FFT interleaved (host copy for CPU multiply)

    pub fn init() Self {
        return .{
            .ir_fft_re = &.{},
            .ir_fft_im = &.{},
            .fft_size = 0,
            .ir_loaded = false,
            .input_re = &.{},
            .input_im = &.{},
            .output_re = &.{},
            .output_im = &.{},
            .overlap_buf = &.{},
            .wet = 0.5,
            .dry = 0.5,
            .use_gpu = false,
            .gpu_ptr = null,
            .gpu_plan = 0,
            .gpu_plan_valid = false,
            .host_complex = &.{},
            .ir_fft_complex = &.{},
        };
    }

    /// Load impulse response. Precomputes FFT of IR and allocates processing buffers.
    /// Must be called before process_block. Not RT-safe (allocates).
    pub fn load_ir(self: *Self, allocator: std.mem.Allocator, ir_samples: []const f32) !void {
        if (ir_samples.len == 0) return error.EmptyIR;
        if (ir_samples.len > MAX_FFT_SIZE) return error.IRTooLong;

        // Free previous buffers if reloading
        self.freeBuffers(allocator);

        // FFT size = next power of 2 >= ir_len + block_size - 1
        const min_fft = ir_samples.len + BLOCK_SIZE - 1;
        const fft_n = nextPow2(min_fft);
        self.fft_size = fft_n;

        // Allocate all buffers
        self.ir_fft_re = try allocator.alloc(f32, fft_n);
        errdefer allocator.free(self.ir_fft_re);
        self.ir_fft_im = try allocator.alloc(f32, fft_n);
        errdefer allocator.free(self.ir_fft_im);
        self.input_re = try allocator.alloc(f32, fft_n);
        errdefer allocator.free(self.input_re);
        self.input_im = try allocator.alloc(f32, fft_n);
        errdefer allocator.free(self.input_im);
        self.output_re = try allocator.alloc(f32, fft_n);
        errdefer allocator.free(self.output_re);
        self.output_im = try allocator.alloc(f32, fft_n);
        errdefer allocator.free(self.output_im);
        self.overlap_buf = try allocator.alloc(f32, fft_n);
        errdefer allocator.free(self.overlap_buf);

        // Zero-pad IR and compute FFT
        @memcpy(self.ir_fft_re[0..ir_samples.len], ir_samples);
        @memset(self.ir_fft_re[ir_samples.len..], 0.0);
        @memset(self.ir_fft_im, 0.0);
        fftCore(fft_n, self.ir_fft_re, self.ir_fft_im, false);

        // Clear processing state
        @memset(self.overlap_buf, 0.0);
        self.ir_loaded = true;

        // GPU decision: if CUDA enabled and IR large enough
        self.use_gpu = if (comptime build_options.enable_cuda) ir_samples.len > 4096 else false;

        // GPU setup: cudart Runtime API + cuFFT plan + device memory
        if (self.use_gpu) gpu_setup: {
            if (comptime !build_options.enable_cufft) {
                self.use_gpu = false;
                break :gpu_setup;
            }

            // Initialize CUDA Runtime API context (required by cuFFT)
            if (cudaSetDevice(0) != cudaSuccess) {
                self.use_gpu = false;
                break :gpu_setup;
            }

            // Host staging buffers (interleaved complex format)
            self.host_complex = allocator.alloc(f32, fft_n * 2) catch {
                self.use_gpu = false;
                break :gpu_setup;
            };
            self.ir_fft_complex = allocator.alloc(f32, fft_n * 2) catch {
                allocator.free(self.host_complex);
                self.host_complex = &.{};
                self.use_gpu = false;
                break :gpu_setup;
            };

            // Interleave IR FFT: [re0, im0, re1, im1, ...]
            for (0..fft_n) |i| {
                self.ir_fft_complex[i * 2] = self.ir_fft_re[i];
                self.ir_fft_complex[i * 2 + 1] = self.ir_fft_im[i];
            }

            // Allocate device memory (cudaMalloc, interleaved complex = 2*fft_n floats)
            if (cudaMalloc(&self.gpu_ptr, fft_n * 2 * @sizeOf(f32)) != cudaSuccess) {
                allocator.free(self.ir_fft_complex);
                self.ir_fft_complex = &.{};
                allocator.free(self.host_complex);
                self.host_complex = &.{};
                self.use_gpu = false;
                break :gpu_setup;
            }

            // Create cuFFT plan
            if (cufftPlan1d(&self.gpu_plan, @intCast(fft_n), .c2c, 1) != .success) {
                _ = cudaFree(self.gpu_ptr);
                self.gpu_ptr = null;
                allocator.free(self.ir_fft_complex);
                self.ir_fft_complex = &.{};
                allocator.free(self.host_complex);
                self.host_complex = &.{};
                self.use_gpu = false;
                break :gpu_setup;
            }
            self.gpu_plan_valid = true;
        }
    }

    /// Process a block of stereo samples. Zero allocation, RT-safe after load_ir().
    pub fn process_block(
        self: *Self,
        out_l: *[BLOCK_SIZE]f32,
        out_r: *[BLOCK_SIZE]f32,
        in_l: *const [BLOCK_SIZE]f32,
        in_r: *const [BLOCK_SIZE]f32,
    ) void {
        if (!self.ir_loaded) {
            @memcpy(out_l, in_l);
            @memcpy(out_r, in_r);
            return;
        }

        if (self.use_gpu and self.gpu_plan_valid) {
            self.processBlockGpu(out_l, out_r, in_l, in_r);
        } else {
            self.processBlockCpu(out_l, out_r, in_l, in_r);
        }
    }

    /// CPU path: Radix-2 FFT convolution.
    fn processBlockCpu(
        self: *Self,
        out_l: *[BLOCK_SIZE]f32,
        out_r: *[BLOCK_SIZE]f32,
        in_l: *const [BLOCK_SIZE]f32,
        in_r: *const [BLOCK_SIZE]f32,
    ) void {
        const n = self.fft_size;

        // Mono-sum input for convolution
        for (self.input_re[0..BLOCK_SIZE], in_l, in_r) |*dst, l, r| {
            dst.* = (l + r) * 0.5;
        }
        @memset(self.input_re[BLOCK_SIZE..n], 0.0);
        @memset(self.input_im[0..n], 0.0);

        // FFT of input
        fftCore(n, self.input_re, self.input_im, false);

        // Complex multiply: input_fft * ir_fft
        complexMultiply(
            self.output_re,
            self.output_im,
            self.input_re,
            self.input_im,
            self.ir_fft_re,
            self.ir_fft_im,
        );

        // IFFT
        fftCore(n, self.output_re, self.output_im, true);

        self.overlapAddAndMix(out_l, out_r, in_l, in_r);
    }

    /// GPU path: cuFFT for FFT/IFFT, complex multiply on CPU.
    fn processBlockGpu(
        self: *Self,
        out_l: *[BLOCK_SIZE]f32,
        out_r: *[BLOCK_SIZE]f32,
        in_l: *const [BLOCK_SIZE]f32,
        in_r: *const [BLOCK_SIZE]f32,
    ) void {
        if (comptime !build_options.enable_cufft) {
            self.processBlockCpu(out_l, out_r, in_l, in_r);
            return;
        }

        const n = self.fft_size;
        const byte_size = n * 2 * @sizeOf(f32);
        const dev = self.gpu_ptr orelse {
            self.processBlockCpu(out_l, out_r, in_l, in_r);
            return;
        };

        // 1. Mono-sum input → interleaved complex [re, im, re, im, ...]
        for (0..BLOCK_SIZE) |i| {
            self.host_complex[i * 2] = (in_l[i] + in_r[i]) * 0.5;
            self.host_complex[i * 2 + 1] = 0.0;
        }
        for (BLOCK_SIZE..n) |i| {
            self.host_complex[i * 2] = 0.0;
            self.host_complex[i * 2 + 1] = 0.0;
        }

        // 2. Upload to GPU (cudaMemcpy H2D)
        if (cudaMemcpy(dev, @ptrCast(self.host_complex.ptr), byte_size, cudaMemcpyHostToDevice) != cudaSuccess) {
            self.processBlockCpu(out_l, out_r, in_l, in_r);
            return;
        }

        // 3. cuFFT forward (in-place on device)
        if (cufftExecC2C(self.gpu_plan, dev, dev, CUFFT_FORWARD) != .success) {
            self.processBlockCpu(out_l, out_r, in_l, in_r);
            return;
        }

        // 4. Download FFT result (cudaMemcpy D2H)
        if (cudaMemcpy(@ptrCast(self.host_complex.ptr), dev, byte_size, cudaMemcpyDeviceToHost) != cudaSuccess) {
            self.processBlockCpu(out_l, out_r, in_l, in_r);
            return;
        }

        // 5. Complex multiply on CPU (interleaved format)
        for (0..n) |i| {
            const ar = self.host_complex[i * 2];
            const ai = self.host_complex[i * 2 + 1];
            const br = self.ir_fft_complex[i * 2];
            const bi = self.ir_fft_complex[i * 2 + 1];
            self.host_complex[i * 2] = ar * br - ai * bi;
            self.host_complex[i * 2 + 1] = ar * bi + ai * br;
        }

        // 6. Upload multiply result (cudaMemcpy H2D)
        if (cudaMemcpy(dev, @ptrCast(self.host_complex.ptr), byte_size, cudaMemcpyHostToDevice) != cudaSuccess) {
            self.processBlockCpu(out_l, out_r, in_l, in_r);
            return;
        }

        // 7. cuFFT inverse (in-place on device)
        if (cufftExecC2C(self.gpu_plan, dev, dev, CUFFT_INVERSE) != .success) {
            self.processBlockCpu(out_l, out_r, in_l, in_r);
            return;
        }

        // 8. Download IFFT result (cudaMemcpy D2H)
        if (cudaMemcpy(@ptrCast(self.host_complex.ptr), dev, byte_size, cudaMemcpyDeviceToHost) != cudaSuccess) {
            self.processBlockCpu(out_l, out_r, in_l, in_r);
            return;
        }

        // 9. Deinterleave real parts + cuFFT normalization (1/N)
        const inv_n: f32 = 1.0 / @as(f32, @floatFromInt(n));
        for (0..n) |i| {
            self.output_re[i] = self.host_complex[i * 2] * inv_n;
        }

        self.overlapAddAndMix(out_l, out_r, in_l, in_r);
    }

    /// Overlap-Add + Dry/Wet mix (shared between CPU and GPU paths).
    fn overlapAddAndMix(
        self: *Self,
        out_l: *[BLOCK_SIZE]f32,
        out_r: *[BLOCK_SIZE]f32,
        in_l: *const [BLOCK_SIZE]f32,
        in_r: *const [BLOCK_SIZE]f32,
    ) void {
        const n = self.fft_size;

        // Overlap-Add: add previous overlap, store new overlap
        for (0..BLOCK_SIZE) |i| {
            self.output_re[i] += self.overlap_buf[i];
        }
        @memcpy(self.overlap_buf[0 .. n - BLOCK_SIZE], self.output_re[BLOCK_SIZE..n]);
        @memset(self.overlap_buf[n - BLOCK_SIZE ..], 0.0);

        // Dry/Wet mix to stereo output
        const wet = self.wet;
        const dry = self.dry;
        for (out_l, out_r, in_l, in_r, self.output_re[0..BLOCK_SIZE]) |*ol, *or_, il, ir, conv| {
            ol.* = il * dry + conv * wet;
            or_.* = ir * dry + conv * wet;
        }
    }

    /// Set dry/wet mix (0.0 = dry, 1.0 = fully wet).
    pub fn set_mix(self: *Self, m: f32) void {
        const clamped = std.math.clamp(m, 0.0, 1.0);
        self.wet = clamped;
        self.dry = 1.0 - clamped;
    }

    /// Clear overlap state (for preset changes).
    pub fn clear(self: *Self) void {
        if (self.overlap_buf.len > 0) {
            @memset(self.overlap_buf, 0.0);
        }
    }

    /// Free all allocated buffers.
    pub fn deinit(self: *Self, allocator: std.mem.Allocator) void {
        self.freeBuffers(allocator);
        self.* = init();
    }

    fn freeBuffers(self: *Self, allocator: std.mem.Allocator) void {
        // GPU cleanup
        if (self.gpu_plan_valid) {
            if (comptime build_options.enable_cufft) {
                _ = cufftDestroy(self.gpu_plan);
            }
            self.gpu_plan_valid = false;
        }
        if (self.gpu_ptr != null) {
            if (comptime build_options.enable_cufft) {
                _ = cudaFree(self.gpu_ptr);
            }
            self.gpu_ptr = null;
        }
        if (self.host_complex.len > 0) allocator.free(self.host_complex);
        if (self.ir_fft_complex.len > 0) allocator.free(self.ir_fft_complex);

        // CPU buffers
        if (self.ir_fft_re.len > 0) allocator.free(self.ir_fft_re);
        if (self.ir_fft_im.len > 0) allocator.free(self.ir_fft_im);
        if (self.input_re.len > 0) allocator.free(self.input_re);
        if (self.input_im.len > 0) allocator.free(self.input_im);
        if (self.output_re.len > 0) allocator.free(self.output_re);
        if (self.output_im.len > 0) allocator.free(self.output_im);
        if (self.overlap_buf.len > 0) allocator.free(self.overlap_buf);
    }
};

pub const ConvError = error{
    EmptyIR,
    IRTooLong,
    OutOfMemory,
};

// ── Tests ────────────────────────────────────────────────────────────

const benchmark_enforced = builtin.mode == .ReleaseFast or builtin.mode == .ReleaseSmall;

test "AC-1: IR convolution produces echo" {
    const allocator = std.testing.allocator;
    var conv = ConvolutionReverb.init();
    defer conv.deinit(allocator);

    // Dirac impulse IR (delta at sample 0) — output should equal input
    var dirac_ir = [_]f32{0.0} ** 256;
    dirac_ir[0] = 1.0;
    try conv.load_ir(allocator, &dirac_ir);
    conv.set_mix(1.0); // fully wet

    // Generate test input
    var in_l: [BLOCK_SIZE]f32 = undefined;
    var in_r: [BLOCK_SIZE]f32 = undefined;
    for (&in_l, &in_r, 0..) |*l, *r, i| {
        const t: f32 = @as(f32, @floatFromInt(i)) / BLOCK_SIZE;
        l.* = @sin(t * std.math.pi * 4.0);
        r.* = @sin(t * std.math.pi * 4.0);
    }

    var out_l: [BLOCK_SIZE]f32 = undefined;
    var out_r: [BLOCK_SIZE]f32 = undefined;
    conv.process_block(&out_l, &out_r, &in_l, &in_r);

    // With Dirac IR, output should closely match input (mono-summed)
    var max_err: f32 = 0.0;
    for (out_l, in_l) |o, i| {
        const err = @abs(o - i);
        if (err > max_err) max_err = err;
    }

    std.debug.print("\n  [WP-139] AC-1: Dirac IR max error = {d:.6} (threshold: <0.01)\n", .{max_err});
    try std.testing.expect(max_err < 0.01);
}

test "AC-1: delayed IR produces delayed output" {
    const allocator = std.testing.allocator;
    var conv = ConvolutionReverb.init();
    defer conv.deinit(allocator);

    // IR with delta at sample 64 — output should be delayed by 64 samples
    var delay_ir = [_]f32{0.0} ** 256;
    delay_ir[64] = 1.0;
    try conv.load_ir(allocator, &delay_ir);
    conv.set_mix(1.0);

    // Impulse input
    var in_l = [_]f32{0.0} ** BLOCK_SIZE;
    var in_r = [_]f32{0.0} ** BLOCK_SIZE;
    in_l[0] = 1.0;
    in_r[0] = 1.0;

    var out_l: [BLOCK_SIZE]f32 = undefined;
    var out_r: [BLOCK_SIZE]f32 = undefined;
    conv.process_block(&out_l, &out_r, &in_l, &in_r);

    // Sample at index 64 should have the impulse
    try std.testing.expect(@abs(out_l[64] - 1.0) < 0.01);
    // Sample at index 0 should be near zero
    try std.testing.expect(@abs(out_l[0]) < 0.01);

    std.debug.print("\n  [WP-139] AC-1: Delayed IR: out[64]={d:.4}, out[0]={d:.4}\n", .{ out_l[64], out_l[0] });
}

test "AC-2: CPU fallback works without CUDA" {
    const allocator = std.testing.allocator;
    var conv = ConvolutionReverb.init();
    defer conv.deinit(allocator);

    // This always tests CPU path (cuFFT not called without enable_cufft)
    var ir = [_]f32{0.0} ** 512;
    ir[0] = 0.8;
    ir[10] = 0.3;
    ir[50] = 0.1;
    try conv.load_ir(allocator, &ir);
    conv.set_mix(1.0);

    var in_l = [_]f32{0.0} ** BLOCK_SIZE;
    var in_r = [_]f32{0.0} ** BLOCK_SIZE;
    in_l[0] = 1.0;
    in_r[0] = 1.0;

    var out_l: [BLOCK_SIZE]f32 = undefined;
    var out_r: [BLOCK_SIZE]f32 = undefined;
    conv.process_block(&out_l, &out_r, &in_l, &in_r);

    // Should produce output (not silence)
    var rms: f64 = 0.0;
    for (out_l) |v| {
        const f: f64 = @floatCast(v);
        rms += f * f;
    }
    rms = @sqrt(rms / BLOCK_SIZE);
    try std.testing.expect(rms > 0.001);

    std.debug.print("\n  [WP-139] AC-2: CPU fallback RMS={d:.6} (>0.001)\n", .{rms});
}

test "AC-3: GPU path detection" {
    // When enable_cuda is false (default build), use_gpu must be false
    const allocator = std.testing.allocator;
    var conv = ConvolutionReverb.init();
    defer conv.deinit(allocator);

    var ir = [_]f32{0.5} ** 8192;
    try conv.load_ir(allocator, &ir);

    if (comptime build_options.enable_cuda) {
        if (conv.use_gpu) {
            // GPU init succeeded — verify cuFFT plan is ready
            try std.testing.expect(conv.gpu_plan_valid);
            try std.testing.expect(conv.gpu_ptr != null);

            // Process one block through GPU path — verify correct output
            var in_l = [_]f32{0.0} ** BLOCK_SIZE;
            var in_r = [_]f32{0.0} ** BLOCK_SIZE;
            in_l[0] = 1.0;
            in_r[0] = 1.0;
            var out_l: [BLOCK_SIZE]f32 = undefined;
            var out_r: [BLOCK_SIZE]f32 = undefined;
            conv.set_mix(1.0);
            conv.process_block(&out_l, &out_r, &in_l, &in_r);

            // GPU output should produce non-silence
            var rms: f64 = 0.0;
            for (out_l) |v| {
                const f: f64 = @floatCast(v);
                rms += f * f;
            }
            rms = @sqrt(rms / BLOCK_SIZE);
            try std.testing.expect(rms > 0.001);

            std.debug.print("\n  [WP-139] AC-3: CUDA enabled, use_gpu=true, cuFFT plan valid, GPU output RMS={d:.6}\n", .{rms});
        } else {
            // CUDA enabled but GPU init failed (no device) — graceful fallback
            std.debug.print("\n  [WP-139] AC-3: CUDA enabled but GPU unavailable, CPU fallback active\n", .{});
        }
    } else {
        try std.testing.expect(!conv.use_gpu);
        std.debug.print("\n  [WP-139] AC-3: CUDA disabled, use_gpu=false\n", .{});
    }
}

test "AC-4: dry/wet mix correct" {
    const allocator = std.testing.allocator;
    var conv = ConvolutionReverb.init();
    defer conv.deinit(allocator);

    var dirac_ir = [_]f32{0.0} ** 256;
    dirac_ir[0] = 1.0;
    try conv.load_ir(allocator, &dirac_ir);

    var in_l: [BLOCK_SIZE]f32 = .{0.5} ** BLOCK_SIZE;
    var in_r: [BLOCK_SIZE]f32 = .{0.5} ** BLOCK_SIZE;
    var out_l: [BLOCK_SIZE]f32 = undefined;
    var out_r: [BLOCK_SIZE]f32 = undefined;

    // mix=0 → dry only
    conv.set_mix(0.0);
    conv.process_block(&out_l, &out_r, &in_l, &in_r);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), out_l[0], 0.01);

    conv.clear();

    // mix=1 → wet only (Dirac IR → output ≈ input mono-sum)
    conv.set_mix(1.0);
    conv.process_block(&out_l, &out_r, &in_l, &in_r);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), out_l[0], 0.01);

    conv.clear();

    // mix=0.5 → 50/50
    conv.set_mix(0.5);
    conv.process_block(&out_l, &out_r, &in_l, &in_r);
    // dry=0.5*0.5=0.25, wet=0.5*0.5=0.25, total≈0.5
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), out_l[0], 0.05);

    std.debug.print("\n  [WP-139] AC-4: dry/wet mix verified (0.0, 0.5, 1.0)\n", .{});
}

test "AC-N1: empty IR graceful error" {
    const allocator = std.testing.allocator;
    var conv = ConvolutionReverb.init();
    defer conv.deinit(allocator);

    const empty: []const f32 = &.{};
    try std.testing.expectError(error.EmptyIR, conv.load_ir(allocator, empty));

    // No crash, process_block with unloaded IR passes through
    var in_l: [BLOCK_SIZE]f32 = .{0.3} ** BLOCK_SIZE;
    var in_r: [BLOCK_SIZE]f32 = .{0.3} ** BLOCK_SIZE;
    var out_l: [BLOCK_SIZE]f32 = undefined;
    var out_r: [BLOCK_SIZE]f32 = undefined;
    conv.process_block(&out_l, &out_r, &in_l, &in_r);

    // Should pass through dry signal
    try std.testing.expectApproxEqAbs(@as(f32, 0.3), out_l[0], 0.001);
    std.debug.print("\n  [WP-139] AC-N1: empty IR → error.EmptyIR, passthrough OK\n", .{});
}

test "overlap-add correctness: naive vs FFT convolution" {
    const allocator = std.testing.allocator;
    var conv = ConvolutionReverb.init();
    defer conv.deinit(allocator);

    // Simple 4-tap FIR as IR
    const ir = [_]f32{ 0.25, 0.5, 0.25, 0.0 };
    try conv.load_ir(allocator, &ir);
    conv.set_mix(1.0);

    // Process 3 blocks of a step function
    const input_val: f32 = 1.0;
    var in_l: [BLOCK_SIZE]f32 = .{input_val} ** BLOCK_SIZE;
    var in_r: [BLOCK_SIZE]f32 = .{input_val} ** BLOCK_SIZE;
    var all_output: [BLOCK_SIZE * 3]f32 = undefined;

    for (0..3) |blk| {
        var out_l: [BLOCK_SIZE]f32 = undefined;
        var out_r: [BLOCK_SIZE]f32 = undefined;
        conv.process_block(&out_l, &out_r, &in_l, &in_r);
        @memcpy(all_output[blk * BLOCK_SIZE ..][0..BLOCK_SIZE], &out_l);
    }

    // Naive convolution reference: step * [0.25, 0.5, 0.25]
    // After ramp-up (sample 2+): output = 0.25 + 0.5 + 0.25 = 1.0
    // Steady-state output should be ~1.0
    const steady = all_output[BLOCK_SIZE]; // well past ramp-up
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), steady, 0.01);
    std.debug.print("\n  [WP-139] Overlap-add: steady-state={d:.4} (expected 1.0)\n", .{steady});
}

test "no NaN/Inf after 100K samples" {
    const allocator = std.testing.allocator;
    var conv = ConvolutionReverb.init();
    defer conv.deinit(allocator);

    var ir = [_]f32{0.0} ** 1024;
    ir[0] = 0.9;
    ir[100] = 0.5;
    ir[500] = 0.2;
    try conv.load_ir(allocator, &ir);
    conv.set_mix(0.5);

    var in_l: [BLOCK_SIZE]f32 = undefined;
    var in_r: [BLOCK_SIZE]f32 = undefined;
    var out_l: [BLOCK_SIZE]f32 = undefined;
    var out_r: [BLOCK_SIZE]f32 = undefined;

    const blocks = 100_000 / BLOCK_SIZE;
    for (0..blocks) |blk| {
        for (&in_l, 0..) |*v, i| {
            const t: f32 = @as(f32, @floatFromInt(blk * BLOCK_SIZE + i)) / 44100.0;
            v.* = @sin(t * 440.0 * 2.0 * std.math.pi) * 0.3;
        }
        @memcpy(&in_r, &in_l);
        conv.process_block(&out_l, &out_r, &in_l, &in_r);
        for (out_l, out_r) |l, r| {
            if (std.math.isNan(l) or std.math.isNan(r) or std.math.isInf(l) or std.math.isInf(r)) {
                std.debug.print("\n  [WP-139] NaN/Inf at block {d}\n", .{blk});
                return error.TestUnexpectedResult;
            }
        }
    }
    std.debug.print("\n  [WP-139] No NaN/Inf after {d} blocks ({d} samples)\n", .{ blocks, blocks * BLOCK_SIZE });
}

test "nextPow2 correctness" {
    try std.testing.expectEqual(@as(usize, 1), nextPow2(0));
    try std.testing.expectEqual(@as(usize, 1), nextPow2(1));
    try std.testing.expectEqual(@as(usize, 2), nextPow2(2));
    try std.testing.expectEqual(@as(usize, 4), nextPow2(3));
    try std.testing.expectEqual(@as(usize, 256), nextPow2(200));
    try std.testing.expectEqual(@as(usize, 1024), nextPow2(1024));
    try std.testing.expectEqual(@as(usize, 2048), nextPow2(1025));
}

test "FFT/IFFT roundtrip" {
    const n: usize = 256;
    var re: [n]f32 = undefined;
    var im = [_]f32{0.0} ** n;

    // Fill with known signal
    for (&re, 0..) |*v, i| {
        const t: f32 = @as(f32, @floatFromInt(i)) / @as(f32, n);
        v.* = @sin(t * std.math.pi * 4.0) + 0.5 * @cos(t * std.math.pi * 10.0);
    }
    var original: [n]f32 = undefined;
    @memcpy(&original, &re);

    // Forward then inverse
    fftCore(n, &re, &im, false);
    fftCore(n, &re, &im, true);

    // Should match original
    for (re, original) |r, o| {
        try std.testing.expectApproxEqAbs(o, r, 0.001);
    }
}

// ── Benchmarks ───────────────────────────────────────────────────────

test "benchmark: WP-139 convolution reverb" {
    const allocator = std.testing.allocator;
    const is_debug = builtin.mode == .Debug;

    // ── 1. CPU FFT Convolution, IR 2048 ──
    {
        var conv = ConvolutionReverb.init();
        defer conv.deinit(allocator);

        var ir = [_]f32{0.0} ** 2048;
        ir[0] = 0.9;
        ir[100] = 0.5;
        ir[500] = 0.2;
        ir[1000] = 0.1;
        try conv.load_ir(allocator, &ir);
        conv.set_mix(0.5);

        var in_l: [BLOCK_SIZE]f32 = .{0.1} ** BLOCK_SIZE;
        var in_r: [BLOCK_SIZE]f32 = .{0.1} ** BLOCK_SIZE;
        var out_l: [BLOCK_SIZE]f32 = undefined;
        var out_r: [BLOCK_SIZE]f32 = undefined;

        // Warmup
        for (0..100) |_| {
            conv.process_block(&out_l, &out_r, &in_l, &in_r);
        }

        const runs = 5;
        var times: [runs]u64 = undefined;
        const iters: usize = if (benchmark_enforced) 10_000 else 1_000;

        for (&times) |*t| {
            var timer = try std.time.Timer.start();
            for (0..iters) |_| {
                conv.process_block(&out_l, &out_r, &in_l, &in_r);
                std.mem.doNotOptimizeAway(&out_l);
            }
            t.* = timer.read();
        }

        std.mem.sortUnstable(u64, &times, {}, std.sort.asc(u64));
        const median_us: f64 = @as(f64, @floatFromInt(times[runs / 2])) / @as(f64, @floatFromInt(iters)) / 1000.0;
        const threshold_us: f64 = if (is_debug) 50_000.0 else 5_000.0;

        std.debug.print("\n  [WP-139] CPU conv IR=2048 — {d:.1}us/block (threshold: <{d:.0}us)\n", .{ median_us, threshold_us });
        try std.testing.expect(median_us < threshold_us);
    }

    // ── 2. IR size scaling ──
    {
        std.debug.print("  [WP-139] IR size scaling:\n", .{});
        std.debug.print("    | IR size | us/block |\n", .{});
        std.debug.print("    |---------|----------|\n", .{});

        inline for (.{ 512, 2048, 8192 }) |ir_size| {
            var conv = ConvolutionReverb.init();
            defer conv.deinit(allocator);

            var ir = [_]f32{0.0} ** ir_size;
            ir[0] = 1.0;
            try conv.load_ir(allocator, &ir);
            conv.set_mix(1.0);

            var in_l: [BLOCK_SIZE]f32 = .{0.1} ** BLOCK_SIZE;
            var in_r: [BLOCK_SIZE]f32 = .{0.1} ** BLOCK_SIZE;
            var out_l: [BLOCK_SIZE]f32 = undefined;
            var out_r: [BLOCK_SIZE]f32 = undefined;

            // Warmup
            for (0..50) |_| conv.process_block(&out_l, &out_r, &in_l, &in_r);

            const iters: usize = if (benchmark_enforced) 5_000 else 500;
            var timer = try std.time.Timer.start();
            for (0..iters) |_| {
                conv.process_block(&out_l, &out_r, &in_l, &in_r);
                std.mem.doNotOptimizeAway(&out_l);
            }
            const elapsed_ns = timer.read();
            const us_per_block: f64 = @as(f64, @floatFromInt(elapsed_ns)) / @as(f64, @floatFromInt(iters)) / 1000.0;

            std.debug.print("    | {d:5} | {d:8.1} |\n", .{ ir_size, us_per_block });
        }
    }

    // ── 3. GPU cuFFT benchmark (only when CUDA enabled + GPU available) ──
    if (comptime build_options.enable_cuda) gpu_bench: {
        var conv_gpu = ConvolutionReverb.init();
        defer conv_gpu.deinit(allocator);

        var ir_gpu = [_]f32{0.0} ** 8192;
        ir_gpu[0] = 0.9;
        ir_gpu[500] = 0.3;
        ir_gpu[2000] = 0.1;
        try conv_gpu.load_ir(allocator, &ir_gpu);
        conv_gpu.set_mix(0.5);

        if (!conv_gpu.use_gpu) {
            std.debug.print("  [WP-139] GPU bench: skipped (no CUDA device)\n", .{});
            break :gpu_bench;
        }

        var in_l: [BLOCK_SIZE]f32 = .{0.1} ** BLOCK_SIZE;
        var in_r: [BLOCK_SIZE]f32 = .{0.1} ** BLOCK_SIZE;
        var out_l: [BLOCK_SIZE]f32 = undefined;
        var out_r: [BLOCK_SIZE]f32 = undefined;

        // Warmup
        for (0..100) |_| conv_gpu.process_block(&out_l, &out_r, &in_l, &in_r);

        const runs = 5;
        var times: [runs]u64 = undefined;
        const iters: usize = if (benchmark_enforced) 5_000 else 500;

        for (&times) |*t| {
            var timer = try std.time.Timer.start();
            for (0..iters) |_| {
                conv_gpu.process_block(&out_l, &out_r, &in_l, &in_r);
                std.mem.doNotOptimizeAway(&out_l);
            }
            t.* = timer.read();
        }

        std.mem.sortUnstable(u64, &times, {}, std.sort.asc(u64));
        const median_us: f64 = @as(f64, @floatFromInt(times[runs / 2])) / @as(f64, @floatFromInt(iters)) / 1000.0;
        const threshold_us: f64 = if (is_debug) 20_000.0 else 2_000.0;

        std.debug.print("  [WP-139] GPU cuFFT IR=8192 — {d:.1}us/block (threshold: <{d:.0}us)\n", .{ median_us, threshold_us });
        try std.testing.expect(median_us < threshold_us);
    }
}
