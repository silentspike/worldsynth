const std = @import("std");
const builtin = @import("builtin");

pub fn build(b: *std.Build) void {
    // A fixed instruction set (#546): x86-64-v3 (AVX2, FMA, BMI2), what the
    // laptop, the appliance and any x86 machine since 2015 have. Built for
    // `native` on the build server the binaries held GFNI, which the
    // laptop's Ryzen lacks; built on the CI runner they had no FMA, and
    // every @mulAdd became a call. -Dcpu=native builds for the machine at hand.
    const default_target: std.Target.Query = if (builtin.cpu.arch == .x86_64)
        .{ .cpu_model = .{ .explicit = &std.Target.x86.cpu.x86_64_v3 } }
    else
        .{};
    const target = b.standardTargetOptions(.{ .default_target = default_target });
    const optimize = b.standardOptimizeOption(.{});

    // ── Feature Flags ──────────────────────────────────────────────
    const enable_cuda = b.option(bool, "enable_cuda", "Enable CUDA GPU acceleration") orelse false;
    const enable_tensorrt = b.option(bool, "enable_tensorrt", "Enable TensorRT acceleration for neural inference") orelse false;
    const enable_pipewire = b.option(bool, "pipewire", "Enable PipeWire audio backend") orelse true;
    const enable_jack = b.option(bool, "jack", "Enable JACK audio backend") orelse true;
    const enable_alsa = b.option(bool, "alsa", "Enable ALSA raw hw: mmap audio backend") orelse true;
    const enable_neural = b.option(bool, "enable_neural", "Enable ONNX Runtime neural engine bindings") orelse false;
    const enable_webkit = b.option(bool, "enable_webkit", "Enable WebKitGTK UserMessage IPC bindings") orelse true;
    const enable_cufft = b.option(bool, "enable_cufft", "Enable cuFFT for GPU convolution") orelse enable_cuda;
    const enable_websocket = b.option(bool, "enable_websocket", "Enable WebSocket dev server (karlseguin/websocket.zig)") orelse true;
    const test_filter = b.option([]const u8, "test-filter", "Filter test names (substring match)");
    const voices = b.option(u32, "voices", "Voices of the pool the layers share (a multiple of 8, 128 to 512)") orelse 512;
    // The commit the engine is built from, for engine_info: every
    // measurement names the build it measured (#538). From git where there
    // is one; a build of a copy without .git passes it.
    const commit = b.option([]const u8, "commit", "The commit built (default: git describe --always --dirty, else unknown)") orelse gitCommit(b);

    const product: ProductOptions = .{
        .enable_cuda = enable_cuda,
        .enable_cufft = enable_cufft,
        .enable_tensorrt = enable_tensorrt,
        .enable_pipewire = enable_pipewire,
        .enable_jack = enable_jack,
        .enable_alsa = enable_alsa,
        .enable_neural = enable_neural,
        .enable_webkit = enable_webkit,
        .enable_websocket = enable_websocket,
        .voices = voices,
        .commit = commit,
    };
    // Built for x86-64-v3, the standalone and the plugin each carry a guard
    // built for the baseline (#546). Only the plugin's module asks its guard
    // (plugin_cpu_check): every other module, the tests among them, has no
    // such object linked and must not refer to it.
    const for_v3 = std.mem.eql(u8, target.result.cpu.model.name, "x86_64_v3");
    const options = productOptions(b, product, false);

    // ── Root Module ──────────────────────────────────────────────
    const flags: RootFlags = .{
        .jack = enable_jack,
        .pipewire = enable_pipewire,
        .alsa = enable_alsa,
        .neural = enable_neural,
        .cuda = enable_cuda,
        .cufft = enable_cufft,
        .tensorrt = enable_tensorrt,
        .webkit = enable_webkit,
        .websocket = enable_websocket,
    };
    const root_mod = rootModule(b, target, optimize, options, flags);

    // ── Target 1: Standalone executable ────────────────────────────
    const exe = b.addExecutable(.{
        .name = "worldsynth",
        .root_module = root_mod,
    });
    // Built for x86-64-v3, the standalone first checks the CPU has it
    // (#546): an object for the baseline, run from .init_array before main.
    if (for_v3) root_mod.addObject(baselineObject(b, target, "cpu_guard", "src/platform/cpu_guard.zig"));
    b.installArtifact(exe);

    // ── Target 2: CLAP plugin (shared library) ─────────────────────
    // A module of its own: the start guard of the standalone must not end a
    // host that loads the plugin (#546).
    // Its guard (cpu_check.zig) is asked by clap_entry.init and makes the
    // plugin refuse to load on a CPU without x86-64-v3, the reason on stderr.
    const plugin_mod = rootModule(b, target, optimize, productOptions(b, product, for_v3), flags);
    if (for_v3) plugin_mod.addObject(baselineObject(b, target, "cpu_check", "src/platform/cpu_check.zig"));
    const plugin_lib = b.addLibrary(.{
        .linkage = .dynamic,
        .name = "worldsynth",
        .root_module = plugin_mod,
    });
    const install_plugin = b.addInstallArtifact(plugin_lib, .{
        .dest_sub_path = "worldsynth.clap",
    });
    const plugin_step = b.step("plugin", "Build CLAP plugin (.clap)");
    plugin_step.dependOn(&install_plugin.step);

    // What ships, without the test binary the default step installs: CI
    // builds it for release and checks its instruction set (#546).
    const shipped_step = b.step("shipped", "Build the standalone and the CLAP plugin");
    shipped_step.dependOn(&b.addInstallArtifact(exe, .{}).step);
    shipped_step.dependOn(&install_plugin.step);

    // The factory presets (#184, #202) beside the program: the standalone
    // finds them in ../share/worldsynth/presets/factory of its bin.
    const install_factory = b.addInstallDirectory(.{
        .source_dir = b.path("presets/factory"),
        .install_dir = .prefix,
        .install_subdir = "share/worldsynth/presets/factory",
        // samples/: the recordings (scripts/factory_samples.py fetch) and the text that says where they come from.
        .include_extensions = &.{ ".wsp", ".wav", ".txt" },
    });
    b.getInstallStep().dependOn(&install_factory.step);
    shipped_step.dependOn(&install_factory.step);

    // Their master index, made from the presets with every build, so
    // that it cannot fall behind them. Its program runs on the machine that
    // builds and has no engine in it.
    const index_tool = b.addExecutable(.{
        .name = "worldsynth-preset-index",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/preset_index_main.zig"),
            .target = b.graph.host,
            .optimize = .ReleaseSafe,
        }),
    });
    const write_index = b.addRunArtifact(index_tool);
    write_index.addArg("write");
    write_index.addDirectoryArg(b.path("presets/factory"));
    const index_file = write_index.addOutputFileArg("preset_index.json");
    // The build keeps what a folder is called, not what is in it: a preset
    // changed, added or gone makes the index anew only when each is named.
    addPresetInputs(b, write_index, "presets/factory");
    const install_index = b.addInstallFile(index_file, "share/worldsynth/presets/preset_index.json");
    b.getInstallStep().dependOn(&install_index.step);
    shipped_step.dependOn(&install_index.step);

    // The installed index against the installed presets.
    const verify_index = b.addRunArtifact(index_tool);
    verify_index.addArgs(&.{
        "verify",
        b.getInstallPath(.prefix, "share/worldsynth/presets/factory"),
        b.getInstallPath(.prefix, "share/worldsynth/presets/preset_index.json"),
    });
    verify_index.has_side_effects = true;
    verify_index.step.dependOn(&install_factory.step);
    verify_index.step.dependOn(&install_index.step);
    b.step("check-preset-index", "Hold the installed preset index against the installed presets").dependOn(&verify_index.step);

    // The preset tool (#189, #201, #202): checks, renders without a sound
    // card, compares, upgrades and indexes presets. Not in the default
    // step: it is a second engine to build.
    const presets_tool = b.addExecutable(.{
        .name = "worldsynth-presets",
        .root_module = rootModuleAt(b, "src/presets_main.zig", target, optimize, options, flags),
    });
    const presets_tool_step = b.step("presets-tool", "Build the preset tool (worldsynth-presets)");
    presets_tool_step.dependOn(&b.addInstallArtifact(presets_tool, .{}).step);

    // ── Target 3: Benchmarks ───────────────────────────────────────
    // Benchmark harness added in later WPs
    const bench_step = b.step("bench", "Build and run benchmarks");
    _ = bench_step;

    // ── Target 4: synth-ctl CLI (WP-135) ────────────────────────────
    // Connects to the engine's Unix socket, and for a picture to the window.
    const ctl_mod = b.createModule(.{
        .root_source_file = b.path("src/ctl_main.zig"),
        .target = target,
        .optimize = optimize,
    });
    ctl_mod.addImport("websocket", b.dependency("websocket", .{ .target = target, .optimize = optimize }).module("websocket"));
    const ctl_exe = b.addExecutable(.{
        .name = "synth-ctl",
        .root_module = ctl_mod,
    });
    b.installArtifact(ctl_exe);
    const ctl_step = b.step("ctl", "Build synth-ctl CLI tool");
    ctl_step.dependOn(&b.addInstallArtifact(ctl_exe, .{}).step);

    // ── Tests ──────────────────────────────────────────────────────
    // Full test module (all modules, needs system libs — slow build ~4min)
    // The product's own module once more: a list of libraries of its own fell
    // behind the product's, and the tests linked only where webkit2gtk's
    // pkg-config file brought the missing ones along.
    const test_mod = rootModule(b, target, optimize, options, flags);

    // Fast DSP-only test module: NO system libs, NO libc, NO LLVM.
    // Uses self-hosted x86_64 backend → compiles in ~15s instead of ~4min.
    // Usage: zig build test-dsp -Dtest-filter="LFO-A"
    const test_dsp_mod = b.createModule(.{
        .root_source_file = b.path("src/test_dsp.zig"),
        .target = target,
        .optimize = optimize,
    });
    // The DSP reads the product's options too (the voices of the pool).
    test_dsp_mod.addOptions("build_options", options);
    const dsp_tests = b.addTest(.{
        .root_module = test_dsp_mod,
        .filters = if (test_filter) |f| &.{f} else &.{},
    });
    const run_dsp_tests = b.addRunArtifact(dsp_tests);
    const test_dsp_step = b.step("test-dsp", "Run DSP-only tests (fast, no system libs)");
    test_dsp_step.dependOn(&run_dsp_tests.step);

    const unit_tests = b.addTest(.{
        .root_module = test_mod,
        .filters = if (test_filter) |f| &.{f} else &.{},
        .test_runner = .{ .path = b.path("src/test_runner.zig"), .mode = .simple },
    });
    unit_tests.stack_size = 16 * 1024 * 1024; // 16 MB — CaptureBuffer alone is 5.3 MB

    const run_tests = b.addRunArtifact(unit_tests);
    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(&run_tests.step);

    // Check only: the whole test module is analysed (types, every test
    // body) and nothing is emitted, linked or run. For a quick look for
    // compile errors on a machine that does not build (`zig build check`).
    const check_tests = b.addTest(.{
        .root_module = test_mod,
        .test_runner = .{ .path = b.path("src/test_runner.zig"), .mode = .simple },
    });
    const check_step = b.step("check", "Analyse the code and the tests; emit, link and run nothing");
    check_step.dependOn(&check_tests.step);
    // The product as well: what only the standalone or the plugin reaches (the
    // monitor of main, the entry of the plugin) is no test's code. Neither is
    // installed, so both are analysed and nothing is emitted.
    const check_exe = b.addExecutable(.{
        .name = "worldsynth-check",
        .root_module = rootModule(b, target, optimize, options, flags),
    });
    check_step.dependOn(&check_exe.step);
    const check_plugin = b.addLibrary(.{
        .linkage = .dynamic,
        .name = "worldsynth-check-plugin",
        .root_module = rootModule(b, target, optimize, options, flags),
    });
    check_step.dependOn(&check_plugin.step);

    // Build-only step: compile test binary to zig-out/bin/test without running.
    // Used by CI: `zig build compile-tests` then run binary with --test-filter=.
    const compile_tests_step = b.step("compile-tests", "Compile test binary (no run)");
    compile_tests_step.dependOn(&b.addInstallArtifact(unit_tests, .{}).step);

    const user_message_test_mod = b.createModule(.{
        .root_source_file = b.path("src/user_message_test_root.zig"),
        .target = target,
        .optimize = optimize,
    });
    user_message_test_mod.addOptions("build_options", options);
    if (enable_webkit) {
        user_message_test_mod.link_libc = true;
        linkWebkit(user_message_test_mod);
    }

    const user_message_tests = b.addTest(.{
        .root_module = user_message_test_mod,
        // Its own tests only: the module brings in the engine, and with it
        // its 950 tests, which the 90 s of the CI's step never got through.
        .filters = &.{"user_message.test"},
    });
    const run_user_message_tests = b.addRunArtifact(user_message_tests);
    const test_user_message_step = b.step("test-user-message", "Run WebKit UserMessage IPC tests");
    test_user_message_step.dependOn(&run_user_message_tests.step);
    // Only compiled: the CI compiles them without a time limit (they bring
    // in the whole engine) and runs them after, with one.
    const compile_user_message_step = b.step("compile-user-message", "Compile the WebKit UserMessage IPC tests");
    const install_user_message_tests = b.addInstallArtifact(user_message_tests, .{ .dest_sub_path = "user-message-test" });
    compile_user_message_step.dependOn(&install_user_message_tests.step);

    const user_message_bench = b.addTest(.{
        .root_module = user_message_test_mod,
        .filters = &.{"benchmark: WP-029"},
    });
    const run_user_message_bench = b.addRunArtifact(user_message_bench);
    const bench_user_message_step = b.step("bench-user-message", "Run WP-029 UserMessage benchmarks");
    bench_user_message_step.dependOn(&run_user_message_bench.step);

    // The test binary is installed by `compile-tests` only: the default
    // build compiled it with every `zig build`, and CI compiled it twice
    // (#535).
}

/// SHA-256 with the SHA extension for a target without it (x86-64-v3 has
/// none), built for release whatever the mode: cas.zig takes it when the
/// CPU has the extension (#556). Every module that compiles cas.zig gets it.
fn addSha256Object(b: *std.Build, target: std.Build.ResolvedTarget, m: *std.Build.Module) void {
    if (target.result.cpu.arch != .x86_64 or target.result.cpu.has(.x86, .sha)) return;
    m.addObject(b.addObject(.{
        .name = "sha256_ni",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/io/sha256_ni.zig"),
            .target = b.resolveTargetQuery(.{
                .cpu_arch = .x86_64,
                .os_tag = target.result.os.tag,
                .cpu_model = .{ .explicit = &std.Target.x86.cpu.x86_64_v3 },
                .cpu_features_add = std.Target.x86.featureSet(&.{.sha}),
            }),
            .optimize = .ReleaseFast,
            .pic = true,
        }),
    }));
}

/// An object built for the baseline x86-64, whatever the target: a guard
/// that runs on CPUs which may lack every instruction of x86-64-v3 (#546).
fn baselineObject(b: *std.Build, target: std.Build.ResolvedTarget, name: []const u8, path: []const u8) *std.Build.Step.Compile {
    return b.addObject(.{
        .name = name,
        .root_module = b.createModule(.{
            .root_source_file = b.path(path),
            .target = b.resolveTargetQuery(.{ .cpu_arch = .x86_64, .os_tag = target.result.os.tag, .cpu_model = .baseline }),
            .optimize = .ReleaseSmall,
            // The plugin is a shared library: its objects must not need a
            // fixed load address.
            .pic = true,
        }),
    });
}

/// What the code reads from `build_options`, the same for every module.
const ProductOptions = struct {
    enable_cuda: bool,
    enable_cufft: bool,
    enable_tensorrt: bool,
    enable_pipewire: bool,
    enable_jack: bool,
    enable_alsa: bool,
    enable_neural: bool,
    enable_webkit: bool,
    enable_websocket: bool,
    voices: usize,
    commit: []const u8,
};

/// Every preset below `folder` as an input of `run`.
fn addPresetInputs(b: *std.Build, run: *std.Build.Step.Run, folder: []const u8) void {
    var dir = b.build_root.handle.openDir(folder, .{ .iterate = true }) catch |err| switch (err) {
        // A tree without the presets still builds what does not need them; the step that does says what is missing.
        error.FileNotFound => return,
        else => std.debug.panic("{s}: {s}", .{ folder, @errorName(err) }),
    };
    defer dir.close();
    var walker = dir.walk(b.allocator) catch @panic("OOM");
    defer walker.deinit();
    while (walker.next() catch |err| std.debug.panic("{s}: {s}", .{ folder, @errorName(err) })) |e| {
        const preset = std.mem.endsWith(u8, e.basename, ".wsp") or std.mem.endsWith(u8, e.basename, ".fb");
        if (e.kind != .file or !preset) continue;
        run.addFileInput(b.path(b.pathJoin(&.{ folder, e.path })));
    }
}

/// `git describe --always --dirty --abbrev=12 --exclude=*` of the tree
/// built (the commit, with -dirty for changes not committed), or
/// "unknown" without git or outside a repository.
fn gitCommit(b: *std.Build) []const u8 {
    var code: u8 = 0;
    const out = b.runAllowFail(&.{ "git", "-C", b.build_root.path orelse ".", "describe", "--always", "--dirty", "--abbrev=12", "--exclude=*" }, &code, .Ignore) catch return "unknown";
    const trimmed = std.mem.trim(u8, out, " \n\r\t");
    return if (trimmed.len == 0) "unknown" else trimmed;
}

/// The `build_options` of a module: the product's options, and whether
/// clap_entry.init asks the CPU guard linked into the plugin (#546).
fn productOptions(b: *std.Build, values: ProductOptions, plugin_cpu_check: bool) *std.Build.Step.Options {
    const options = b.addOptions();
    inline for (@typeInfo(ProductOptions).@"struct".fields) |field| {
        options.addOption(field.type, field.name, @field(values, field.name));
    }
    options.addOption(bool, "plugin_cpu_check", plugin_cpu_check);
    return options;
}

const RootFlags = struct {
    jack: bool,
    pipewire: bool,
    alsa: bool,
    neural: bool,
    cuda: bool,
    cufft: bool,
    tensorrt: bool,
    webkit: bool,
    websocket: bool,
};

/// The module of src/main.zig with its options and system libraries: one
/// for the standalone, one for the plugin.
fn rootModule(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, options: *std.Build.Step.Options, f: RootFlags) *std.Build.Module {
    return rootModuleAt(b, "src/main.zig", target, optimize, options, f);
}

/// A module of the engine's sources with the root `root` (the preset tool
/// has its own `main`), its libraries as the product's.
fn rootModuleAt(b: *std.Build, root: []const u8, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, options: *std.Build.Step.Options, f: RootFlags) *std.Build.Module {
    const m = b.createModule(.{
        .root_source_file = b.path(root),
        .target = target,
        .optimize = optimize,
    });
    m.addOptions("build_options", options);
    addSha256Object(b, target, m);

    // ── Optional System Libraries ──────────────────────────────────
    // JACK/PipeWire shared libraries need libc (pthreads, TLS init).
    // Without libc, Zig skips glibc startup → segfault in JACK init.
    if (f.jack or f.pipewire or f.alsa or f.neural or f.cuda or f.tensorrt or f.webkit) {
        m.link_libc = true;
    }
    if (f.cuda) {
        m.linkSystemLibrary("cuda", .{});
    }
    if (f.cufft) {
        m.addLibraryPath(.{ .cwd_relative = "/opt/cuda-libs" });
        m.linkSystemLibrary("cufft", .{});
        m.linkSystemLibrary("cudart", .{});
    }
    if (f.tensorrt) {
        m.linkSystemLibrary("nvinfer", .{});
    }
    if (f.jack) {
        m.linkSystemLibrary("jack", .{});
    }
    if (f.pipewire) {
        m.linkSystemLibrary("pipewire-0.3", .{});
    }
    if (f.alsa) {
        m.linkSystemLibrary("asound", .{});
    }
    if (f.neural) {
        m.linkSystemLibrary("onnxruntime", .{});
    }
    if (f.webkit) linkWebkit(m);
    if (f.websocket) {
        const ws_dep = b.dependency("websocket", .{ .target = target, .optimize = optimize });
        m.addImport("websocket", ws_dep.module("websocket"));
    }
    return m;
}

/// What the window of the standalone and that of the plugin need.
fn linkWebkit(m: *std.Build.Module) void {
    m.linkSystemLibrary("webkit2gtk-4.1", .{});
    m.linkSystemLibrary("glib-2.0", .{});
    m.linkSystemLibrary("gobject-2.0", .{});
    m.linkSystemLibrary("gio-2.0", .{});
    // src/io/gtk_window.zig calls these itself (extern "gtk-3",
    // "cairo", "javascriptcoregtk-4.1"). Named here, the link does not
    // depend on webkit2gtk's pkg-config file bringing them along: a
    // machine with the runtime libraries only (no -dev packages, no .pc
    // files) links as well.
    m.linkSystemLibrary("gtk-3", .{});
    m.linkSystemLibrary("cairo", .{});
    m.linkSystemLibrary("javascriptcoregtk-4.1", .{});
    // The plugin's window hangs into the host's X11 window (x11_embed.zig, #524).
    m.linkSystemLibrary("gdk-3", .{});
    m.linkSystemLibrary("X11", .{});
}
