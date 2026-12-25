//! worldsynth-presets: the preset tool (#184, #189, #190, #201, #202).
//!
//! Checks, plays without a sound card, compares, upgrades, makes and
//! indexes presets; and writes a page to listen through a bank. Every
//! take comes from a fresh engine of this build, so a check measures what
//! the standalone and the plugin would play. `worldsynth-presets help`
//! lists the commands.

const std = @import("std");
const param = @import("engine/param.zig");
const scenes_mod = @import("engine/scenes.zig");
const format = @import("presets/format.zig");
const sample_names = @import("presets/sample_names.zig");
const convert = @import("presets/convert.zig");
const taxonomy = @import("presets/taxonomy.zig");
const render_mod = @import("presets/render.zig");
const check = @import("presets/check.zig");
const loudness = @import("presets/loudness.zig");
const wav = @import("presets/wav.zig");
const build_info = @import("io/build_info.zig");
const preset_library = @import("io/preset_library.zig");
const character = @import("presets/character.zig");
const genome = @import("engine/genome.zig");
const genome_check = @import("presets/genome_check.zig");

const USAGE =
    \\worldsynth-presets <command> [options]
    \\
    \\  spec                          every parameter (name, number, range, default, whole, unit),
    \\                                the raw blocks, the scene parameters and the taxonomy, as JSON
    \\  check [--factory] [--json F] [--phrase P] [--jobs N] PATH...
    \\                                read every preset (files, or folders searched for .wsp/.fb),
    \\                                check each parameter and its meta, play it, measure loudness,
    \\                                true peak, DC, silence, ringing out; exit 1 if one fails
    \\  lint [--factory] PATH...      the file checks alone, without playing
    \\  render PRESET --out WAV [--phrase P] [--output-stage on|off] [--tail S] [--seed N] [--key N]
    \\                                play a preset into a 32-bit float stereo WAV (44.1 kHz); off: the
    \\                                plugin's way with its default, without the output stage;
    \\                                --tail: the take ends S seconds after its last key;
    \\                                --seed: an engine that has played before, its oscillators
    \\                                anywhere, another take for each N above 0;
    \\                                --key: the phrase moved so that its first note is this MIDI key
    \\  compare PRESET (--ref WAV | --with PRESET) [--phrase P] [--take WAV] [--output-stage on|off]
    \\                                play it against a reference take or another preset: loudness,
    \\                                true peak, null residual, third-octave bands; exit 1 if different
    \\  upgrade [--in-place | --out DIR] [--category C] FILE...
    \\                                older presets (.wsp of a CLAP state, .fb) as version 2
    \\  new --name N --out FILE [--from PRESET] [--category C] [--tags a,b] [--author A]
    \\      [--description D] [--set NAME=VALUE]... [--set LAYER:NAME=VALUE]...
    \\                                a preset from the defaults (or another preset) and values by name
    \\  analyse [--write [--add-tags]] [--phrase P] [--key N] [--json F] PATH...   (on one held note C3 unless --phrase; a .wav as recorded)
    \\                                --key: played on this MIDI key (a .wav is of this key); adds how much of it is its fundamental
    \\                                what each preset sounds like (#201): brightness, warmth, movement,
    \\                                richness, attack (0 to 1) and the tags they speak for;
    \\                                --write stores them in the file (meta.character), --add-tags
    \\                                adds the tags they speak for; files with issues are not written
    \\  measure WAV...                loudness (BS.1770-4 integrated, momentary and short-term maximum),
    \\                                true peak and sample peak of WAV files, one JSON object a line
    \\  genome PRESET...              a genetic preset's genome against what its oscillator plays:
    \\                                the 32 partials of a held C3 against the genome's first key frame,
    \\                                one JSON object a line; exit 1 if one differs by 0.5 dB or more
    \\  index ROOT --out FILE         the master index of a bank (preset_index.json, #202)
    \\  index ROOT --verify FILE      every path of an index exists, every preset is in it
    \\  info                          how this binary was built: mode, CPU, commit (one line of JSON)
    \\  audition PATH... --out DIR [--phrase P] [--jobs N]
    \\                                play every preset into DIR/wav and write DIR/index.html to listen
    \\                                through them, with their measurements and findings
    \\
    \\  Phrases: note chord bass lead arp hit long held sustain again full (default: by the preset's category; analyse: held).
    \\
;

const Error = error{ Usage, Failed };

var stdout_buf: [64 * 1024]u8 = undefined;
var stdout_writer: std.fs.File.Writer = undefined;
var out: *std.Io.Writer = undefined;

pub fn main() !void {
    // Streaming, not positional: a positional writer writes from offset 0
    // with pwrite, and over what a redirected file already holds
    // (`{ echo head; worldsynth-presets measure x.wav; } > log` lost its head).
    stdout_writer = std.fs.File.stdout().writerStreaming(&stdout_buf);
    out = &stdout_writer.interface;
    defer out.flush() catch {};
    const allocator = std.heap.page_allocator;
    const args = try std.process.argsAlloc(allocator);
    defer std.process.argsFree(allocator, args);
    if (args.len < 2) {
        try out.writeAll(USAGE);
        std.process.exit(2);
    }
    const command = args[1];
    const rest = args[2..];
    const result = if (std.mem.eql(u8, command, "spec"))
        cmdSpec()
    else if (std.mem.eql(u8, command, "check"))
        cmdCheck(allocator, rest, true)
    else if (std.mem.eql(u8, command, "lint"))
        cmdCheck(allocator, rest, false)
    else if (std.mem.eql(u8, command, "render"))
        cmdRender(allocator, rest)
    else if (std.mem.eql(u8, command, "compare"))
        cmdCompare(allocator, rest)
    else if (std.mem.eql(u8, command, "upgrade"))
        cmdUpgrade(allocator, rest)
    else if (std.mem.eql(u8, command, "new"))
        cmdNew(allocator, rest)
    else if (std.mem.eql(u8, command, "index"))
        cmdIndex(allocator, rest)
    else if (std.mem.eql(u8, command, "measure"))
        cmdMeasure(allocator, rest)
    else if (std.mem.eql(u8, command, "genome"))
        cmdGenome(allocator, rest)
    else if (std.mem.eql(u8, command, "analyse") or std.mem.eql(u8, command, "analyze"))
        cmdAnalyse(allocator, rest)
    else if (std.mem.eql(u8, command, "info"))
        out.print("{s}\n", .{build_info.json})
    else if (std.mem.eql(u8, command, "audition"))
        cmdAudition(allocator, rest)
    else if (std.mem.eql(u8, command, "help") or std.mem.eql(u8, command, "--help")) {
        try out.writeAll(USAGE);
        return;
    } else {
        std.debug.print("worldsynth-presets: no command \"{s}\"\n\n{s}", .{ command, USAGE });
        out.flush() catch {};
        std.process.exit(2);
    };
    result catch |err| {
        out.flush() catch {};
        switch (err) {
            error.Usage => {
                std.debug.print("\n{s}", .{USAGE});
                std.process.exit(2);
            },
            error.Failed => std.process.exit(1),
            else => {
                std.debug.print("worldsynth-presets: {s}\n", .{@errorName(err)});
                std.process.exit(1);
            },
        }
    };
}

fn usage(comptime fmt: []const u8, args: anytype) Error {
    std.debug.print("worldsynth-presets: " ++ fmt ++ "\n", args);
    return error.Usage;
}

// ── Options ──────────────────────────────────────────────────────────

const Options = struct {
    paths: std.ArrayList([]const u8) = .empty,
    sets: std.ArrayList([]const u8) = .empty,
    factory: bool = false,
    in_place: bool = false,
    write: bool = false,
    add_tags: bool = false,
    json: ?[]const u8 = null,
    out_path: ?[]const u8 = null,
    ref: ?[]const u8 = null,
    with: ?[]const u8 = null,
    take: ?[]const u8 = null,
    phrase: ?render_mod.Phrase = null,
    jobs: usize = 0,
    name: ?[]const u8 = null,
    from: ?[]const u8 = null,
    category: ?[]const u8 = null,
    tags: ?[]const u8 = null,
    author: ?[]const u8 = null,
    description: ?[]const u8 = null,
    verify: ?[]const u8 = null,
    /// render, compare: through the output stage (on, as the standalone)
    /// or the plugin's way with its default (off).
    output_stage: bool = true,
    /// render: the take ends so many seconds after its last key.
    tail_s: ?f64 = null,
    /// render: where the oscillators stand before the first note (0: a new engine).
    seed: u32 = 0,
    key: ?u7 = null,
};

fn parseOptions(allocator: std.mem.Allocator, args: []const []const u8) !Options {
    var o = Options{};
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (!std.mem.startsWith(u8, a, "--")) {
            try o.paths.append(allocator, a);
            continue;
        }
        if (std.mem.eql(u8, a, "--factory")) {
            o.factory = true;
            continue;
        }
        if (std.mem.eql(u8, a, "--in-place")) {
            o.in_place = true;
            continue;
        }
        if (std.mem.eql(u8, a, "--write")) {
            o.write = true;
            continue;
        }
        if (std.mem.eql(u8, a, "--add-tags")) {
            o.add_tags = true;
            continue;
        }
        if (i + 1 >= args.len) return usage("{s} wants a value", .{a});
        i += 1;
        const v = args[i];
        if (std.mem.eql(u8, a, "--json")) o.json = v else if (std.mem.eql(u8, a, "--out")) o.out_path = v else if (std.mem.eql(u8, a, "--ref")) o.ref = v else if (std.mem.eql(u8, a, "--with")) o.with = v else if (std.mem.eql(u8, a, "--take")) o.take = v else if (std.mem.eql(u8, a, "--name")) o.name = v else if (std.mem.eql(u8, a, "--from")) o.from = v else if (std.mem.eql(u8, a, "--category")) o.category = v else if (std.mem.eql(u8, a, "--tags")) o.tags = v else if (std.mem.eql(u8, a, "--author")) o.author = v else if (std.mem.eql(u8, a, "--description")) o.description = v else if (std.mem.eql(u8, a, "--verify")) o.verify = v else if (std.mem.eql(u8, a, "--set")) {
            try o.sets.append(allocator, v);
        } else if (std.mem.eql(u8, a, "--output-stage")) {
            o.output_stage = if (std.mem.eql(u8, v, "on")) true else if (std.mem.eql(u8, v, "off")) false else return usage("--output-stage on or off", .{});
        } else if (std.mem.eql(u8, a, "--phrase")) {
            o.phrase = std.meta.stringToEnum(render_mod.Phrase, v) orelse return usage("no phrase \"{s}\"", .{v});
        } else if (std.mem.eql(u8, a, "--tail")) {
            const s = std.fmt.parseFloat(f64, v) catch return usage("--tail wants seconds", .{});
            if (!(s >= 0.0 and s <= 120.0)) return usage("--tail: 0 to 120 seconds", .{});
            o.tail_s = s;
        } else if (std.mem.eql(u8, a, "--key")) {
            o.key = std.fmt.parseInt(u7, v, 10) catch return usage("--key wants a MIDI key, 0 to 127", .{});
        } else if (std.mem.eql(u8, a, "--seed")) {
            o.seed = std.fmt.parseInt(u32, v, 10) catch return usage("--seed wants a whole number", .{});
        } else if (std.mem.eql(u8, a, "--jobs")) {
            o.jobs = std.fmt.parseInt(usize, v, 10) catch return usage("--jobs wants a number", .{});
        } else return usage("no option {s}", .{a});
    }
    return o;
}

// ── Reading presets ──────────────────────────────────────────────────

/// A preset file of any version as a document; an older one is converted
/// and named by its file. `legacy` says it was one.
fn loadDocument(allocator: std.mem.Allocator, path: []const u8, report: *format.Report, legacy: *bool) !*format.Document {
    const bytes = try std.fs.cwd().readFileAlloc(allocator, path, 1 << 20);
    defer allocator.free(bytes);
    if (format.looksLikeJson(bytes)) {
        legacy.* = false;
        const doc = try format.parse(allocator, bytes, report);
        errdefer doc.deinit();
        // Its sound files lie in the bank the file is in.
        const bank = sample_names.bankOf(path);
        try doc.placeSamples(if (bank) |b| &.{b} else &.{}, report);
        return doc;
    }
    legacy.* = true;
    const stem = std.fs.path.stem(path);
    const text = (try convert.upgradeBytes(allocator, bytes, .{ .name = stem })) orelse return error.NotAPreset;
    defer allocator.free(text);
    return format.parse(allocator, text, report);
}

fn isPresetFile(name: []const u8) bool {
    return std.mem.endsWith(u8, name, ".wsp") or std.mem.endsWith(u8, name, ".fb");
}

/// The preset files of the paths: files as given, folders searched, in order.
fn collect(allocator: std.mem.Allocator, paths: []const []const u8) !std.ArrayList([]const u8) {
    var files: std.ArrayList([]const u8) = .empty;
    for (paths) |p| {
        const stat = std.fs.cwd().statFile(p) catch |err| {
            std.debug.print("{s}: {s}\n", .{ p, @errorName(err) });
            return error.Failed;
        };
        if (stat.kind != .directory) {
            try files.append(allocator, p);
            continue;
        }
        var dir = try std.fs.cwd().openDir(p, .{ .iterate = true });
        defer dir.close();
        var walker = try dir.walk(allocator);
        defer walker.deinit();
        var found: std.ArrayList([]const u8) = .empty;
        defer found.deinit(allocator);
        while (try walker.next()) |e| {
            if (e.kind != .file or !isPresetFile(e.basename)) continue;
            if (std.mem.indexOf(u8, e.path, "/.") != null or e.path[0] == '.') continue;
            try found.append(allocator, try std.fs.path.join(allocator, &.{ p, e.path }));
        }
        std.mem.sort([]const u8, found.items, {}, lessThan);
        try files.appendSlice(allocator, found.items);
    }
    return files;
}

fn lessThan(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

// ── spec ─────────────────────────────────────────────────────────────

fn cmdSpec() !void {
    const w = out;
    try w.print("{{\"format_version\":{d},\"layers\":{d},\"layer_stride\":{d},\"params\":[\n", .{ format.VERSION, param.LAYER_COUNT, param.LAYER_STRIDE });
    inline for (std.meta.fields(param.ParamID), 0..) |f, i| {
        const s = param.spec(@enumFromInt(f.value));
        if (i > 0) try w.writeAll(",\n");
        try w.print("{{\"name\":\"{s}\",\"id\":{d},\"min\":{d},\"max\":{d},\"default\":{d},\"whole\":{},\"step\":{d},\"unit\":\"{s}\",\"unread\":{},\"shared\":{}}}", .{
            f.name, f.value, s.min, s.max, s.default, s.whole, s.step, s.unit, s.unread, param.is_shared(f.value),
        });
    }
    try w.writeAll("\n],\"raw_blocks\":[");
    for (format.RAW_BLOCKS, 0..) |b, i| {
        if (i > 0) try w.writeByte(',');
        try w.print("{{\"name\":\"{s}\",\"base\":{d},\"count\":{d}}}", .{ b.name, b.base, b.count });
    }
    // The genes of the genetic oscillator and their ranges (engine/genome.zig,
    // where the engine holds them): the partials, then the control genes in
    // the order of the block "genome".
    try w.print("],\"genome_genes\":{{\"partials\":{d},\"partial\":{{\"min\":{d},\"max\":{d}}},\"controls\":[", .{ genome.PARTIALS, genome.PARTIAL_RANGE.min, genome.PARTIAL_RANGE.max });
    for (genome.CONTROL_RANGES, 0..) |r, i| {
        if (i > 0) try w.writeByte(',');
        try w.print("{{\"name\":\"{s}\",\"min\":{d},\"max\":{d}}}", .{ r.name, r.min, r.max });
    }
    try w.writeAll("]},\"scene_params\":[");
    inline for (format.SCENE_IDS, 0..) |id, i| {
        if (i > 0) try w.writeByte(',');
        try w.print("\"{s}\"", .{@tagName(id)});
    }
    try w.writeAll("],\"phrases\":[");
    inline for (std.meta.fields(render_mod.Phrase), 0..) |f, i| {
        if (i > 0) try w.writeByte(',');
        try w.print("\"{s}\"", .{f.name});
    }
    try w.writeAll("],");
    try taxonomy.writeJson(w);
    try w.writeAll("}\n");
}

// ── check, lint ──────────────────────────────────────────────────────

const Outcome = struct {
    path: []const u8,
    read_error: ?anyerror = null,
    legacy: bool = false,
    name: []const u8 = "",
    category: []const u8 = "",
    tags: []const []const u8 = &.{},
    phrase: render_mod.Phrase = .note,
    verdict: check.Verdict = .{},
    analysis: ?check.Analysis = null,
    /// The take's file in the audition's wav folder, once written.
    wav_name: ?[]const u8 = null,
};

const Job = struct {
    allocator: std.mem.Allocator,
    outcomes: []Outcome,
    next: std.atomic.Value(usize) = .init(0),
    play: bool,
    /// Where each take is written (audition); null: not kept.
    wav_dir: ?[]const u8 = null,
    factory: bool,
    phrase: ?render_mod.Phrase,
};

fn checkOne(job: *Job, index: usize) void {
    const a = job.allocator;
    const o = &job.outcomes[index];
    var report = format.Report{};
    const doc = loadDocument(a, o.path, &report, &o.legacy) catch |err| {
        o.read_error = err;
        o.verdict.add(.fail, "read", "{s}", .{@errorName(err)});
        return;
    };
    defer doc.deinit();
    // What the outcome names of the preset, in memory of its own: the
    // document goes when the preset is done (a bank is many of them).
    o.name = a.dupe(u8, doc.meta.name) catch "";
    o.category = a.dupe(u8, doc.meta.category) catch "";
    o.tags = dupeTags(a, doc.meta.tags) catch &.{};
    if (o.legacy) o.verdict.add(.warn, "format", "an older file (format 1): upgrade it", .{});
    check.judgeReport(&report, &o.verdict);
    check.judgePaths(doc, &o.verdict);
    const folder = if (std.fs.path.dirname(o.path)) |d| std.fs.path.basename(d) else null;
    check.lintMeta(&doc.meta, .{
        .factory = job.factory,
        .file_name = std.fs.path.basename(o.path),
        .folder = folder,
        .primary_family = taxonomy.primaryFamily(&doc.layers[0].values),
    }, &o.verdict);
    if (!job.play) return;
    o.phrase = job.phrase orelse render_mod.Phrase.forCategory(doc.meta.category);
    var take = render_mod.render(a, doc, render_mod.scoreOf(o.phrase)) catch |err| {
        o.verdict.add(.fail, "render", "{s}", .{@errorName(err)});
        return;
    };
    defer take.deinit(a);
    o.analysis = check.analyse(a, take.left, take.right, take.rate, take.sanitized) catch |err| {
        o.verdict.add(.fail, "analyse", "{s}", .{@errorName(err)});
        return;
    };
    check.judgeTake(&o.analysis.?, check.Limits.of(o.phrase), &o.verdict);
    // The take to its file now, not kept: a bank of pads is gigabytes.
    if (job.wav_dir) |dir| {
        const name = std.fmt.allocPrint(a, "{d:0>4}.wav", .{index + 1}) catch return;
        const path = std.fs.path.join(a, &.{ dir, name }) catch return;
        defer a.free(path);
        wav.write(path, take.left, take.right, take.rate) catch |err| {
            o.verdict.add(.fail, "wav", "{s}", .{@errorName(err)});
            return;
        };
        o.wav_name = name;
    }
}

fn dupeTags(a: std.mem.Allocator, tags: []const []const u8) ![]const []const u8 {
    const copies = try a.alloc([]const u8, tags.len);
    for (copies, tags) |*to, t| to.* = try a.dupe(u8, t);
    return copies;
}

fn worker(job: *Job) void {
    while (true) {
        const i = job.next.fetchAdd(1, .monotonic);
        if (i >= job.outcomes.len) return;
        checkOne(job, i);
    }
}

fn runJobs(job: *Job, jobs: usize) !void {
    const n = if (jobs == 0) @max(1, (std.Thread.getCpuCount() catch 2) / 2) else jobs;
    if (n <= 1 or job.outcomes.len <= 1) return worker(job);
    var threads: std.ArrayList(std.Thread) = .empty;
    defer threads.deinit(job.allocator);
    // Whatever started is joined, also when a later one cannot start: they
    // hold `job`, which lives on the caller's stack.
    defer for (threads.items) |t| t.join();
    for (0..@min(n, job.outcomes.len)) |_| {
        const t = try std.Thread.spawn(.{ .stack_size = 16 * 1024 * 1024 }, worker, .{job});
        threads.append(job.allocator, t) catch {
            t.join();
            return error.OutOfMemory;
        };
    }
}

fn fmtDb(v: f64, buf: []u8) []const u8 {
    if (std.math.isNegativeInf(v)) return "-inf";
    return std.fmt.bufPrint(buf, "{d:.1}", .{v}) catch "?";
}

fn cmdCheck(allocator: std.mem.Allocator, args: []const []const u8, play: bool) !void {
    const o = try parseOptions(allocator, args);
    if (o.paths.items.len == 0) return usage("check what? (files or folders)", .{});
    const files = try collect(allocator, o.paths.items);
    const outcomes = try allocator.alloc(Outcome, files.items.len);
    for (outcomes, files.items) |*oc, p| oc.* = .{ .path = p };
    var job = Job{ .allocator = allocator, .outcomes = outcomes, .play = play, .factory = o.factory, .phrase = o.phrase };
    var timer = try std.time.Timer.start();
    try runJobs(&job, o.jobs);
    const seconds = @as(f64, @floatFromInt(timer.read())) / 1e9;

    var failed: usize = 0;
    var warned: usize = 0;
    for (outcomes) |*oc| {
        const bad = oc.verdict.failed();
        if (bad) failed += 1 else if (oc.verdict.count > 0) warned += 1;
        var b1: [16]u8 = undefined;
        var b2: [16]u8 = undefined;
        if (oc.analysis) |*an| {
            try out.print("{s}  {s}  {s} LUFS  {s} dBTP  {s}\n", .{ if (bad) "FAIL" else "PASS", oc.path, fmtDb(an.loudness.integrated, &b1), fmtDb(an.loudness.true_peak, &b2), @tagName(oc.phrase) });
        } else {
            try out.print("{s}  {s}\n", .{ if (bad) "FAIL" else "PASS", oc.path });
        }
        for (oc.verdict.list()) |f| try out.print("      {s} {s}: {s}\n", .{ @tagName(f.severity), f.code, f.text() });
    }
    try out.print("{d} presets, {d} passed, {d} failed, {d} with warnings only, {d:.1} s\n", .{ outcomes.len, outcomes.len - failed, failed, warned, seconds });
    if (o.json) |path| try writeCheckJson(allocator, path, outcomes);
    if (failed > 0) return error.Failed;
}

fn writeNumberOrNull(w: *std.Io.Writer, v: f64) !void {
    if (std.math.isFinite(v)) try w.print("{d:.3}", .{v}) else try w.writeAll("null");
}

fn writeCheckJson(allocator: std.mem.Allocator, path: []const u8, outcomes: []const Outcome) !void {
    var buf: std.Io.Writer.Allocating = .init(allocator);
    defer buf.deinit();
    const w = &buf.writer;
    try w.writeAll("{\"presets\":[\n");
    for (outcomes, 0..) |*oc, i| {
        if (i > 0) try w.writeAll(",\n");
        try w.print("{{\"path\":{f},\"name\":{f},\"category\":{f},\"passed\":{},\"legacy\":{},\"phrase\":\"{s}\"", .{
            std.json.fmt(oc.path, .{}), std.json.fmt(oc.name, .{}), std.json.fmt(oc.category, .{}), !oc.verdict.failed(), oc.legacy, @tagName(oc.phrase),
        });
        if (oc.analysis) |*an| {
            const m = &an.loudness;
            try w.writeAll(",\"integrated_lufs\":");
            try writeNumberOrNull(w, m.integrated);
            try w.writeAll(",\"momentary_max_lufs\":");
            try writeNumberOrNull(w, m.momentary_max);
            try w.writeAll(",\"short_term_max_lufs\":");
            try writeNumberOrNull(w, m.short_term_max);
            try w.writeAll(",\"true_peak_dbtp\":");
            try writeNumberOrNull(w, m.true_peak);
            try w.writeAll(",\"sample_peak_dbfs\":");
            try writeNumberOrNull(w, m.sample_peak);
            try w.writeAll(",\"tail_dbfs\":");
            try writeNumberOrNull(w, an.tail_db);
            try w.print(",\"dc\":[{d:.6},{d:.6}],\"nan_samples\":{d},\"seconds\":{d:.3}", .{ an.dc[0], an.dc[1], an.sanitized, an.seconds });
        }
        try w.writeAll(",\"findings\":[");
        for (oc.verdict.list(), 0..) |f, k| {
            if (k > 0) try w.writeByte(',');
            try w.print("{{\"severity\":\"{s}\",\"code\":\"{s}\",\"text\":{f}}}", .{ @tagName(f.severity), f.code, std.json.fmt(f.text(), .{}) });
        }
        try w.writeAll("]}");
    }
    try w.writeAll("\n]}\n");
    try std.fs.cwd().writeFile(.{ .sub_path = path, .data = buf.written() });
}

// ── render, compare ──────────────────────────────────────────────────

fn takeOf(allocator: std.mem.Allocator, path: []const u8, phrase: ?render_mod.Phrase, output_stage: bool, tail_s: ?f64, seed: u32, key: ?u7, report: *format.Report) !struct { take: render_mod.Take, phrase: render_mod.Phrase } {
    var legacy = false;
    const doc = try loadDocument(allocator, path, report, &legacy);
    defer doc.deinit();
    const p = phrase orelse render_mod.Phrase.forCategory(doc.meta.category);
    var score = render_mod.scoreOf(p);
    score.output_stage = output_stage;
    score.seed = seed;
    if (key) |k| score = try score.from(k);
    if (tail_s) |s| score.length_s = score.lastOff() + s;
    return .{ .take = try render_mod.render(allocator, doc, score), .phrase = p };
}

fn cmdRender(allocator: std.mem.Allocator, args: []const []const u8) !void {
    const o = try parseOptions(allocator, args);
    if (o.paths.items.len != 1) return usage("render one preset", .{});
    const target = o.out_path orelse return usage("render wants --out WAV", .{});
    var report = format.Report{};
    var r = try takeOf(allocator, o.paths.items[0], o.phrase, o.output_stage, o.tail_s, o.seed, o.key, &report);
    defer r.take.deinit(allocator);
    try wav.write(target, r.take.left, r.take.right, r.take.rate);
    const m = try loudness.measure(allocator, r.take.left, r.take.right, @floatFromInt(r.take.rate));
    var b1: [16]u8 = undefined;
    var b2: [16]u8 = undefined;
    try out.print("{s}: {s}, {d:.2} s, {s} LUFS, {s} dBTP, {d} issues in the file\n", .{ target, @tagName(r.phrase), @as(f64, @floatFromInt(r.take.left.len)) / @as(f64, @floatFromInt(r.take.rate)), fmtDb(m.integrated, &b1), fmtDb(m.true_peak, &b2), report.count });
}

fn cmdCompare(allocator: std.mem.Allocator, args: []const []const u8) !void {
    const o = try parseOptions(allocator, args);
    if (o.paths.items.len != 1) return usage("compare one preset", .{});
    var report = format.Report{};
    var r = try takeOf(allocator, o.paths.items[0], o.phrase, o.output_stage, null, 0, null, &report);
    defer r.take.deinit(allocator);
    if (o.take) |path| try wav.write(path, r.take.left, r.take.right, r.take.rate);

    var ref_left: []f32 = undefined;
    var ref_right: []f32 = undefined;
    var ref_audio: ?wav.Audio = null;
    var ref_take: ?render_mod.Take = null;
    defer if (ref_audio) |*a| a.deinit(allocator);
    defer if (ref_take) |*t| t.deinit(allocator);
    if (o.ref) |path| {
        ref_audio = try wav.read(allocator, path);
        if (ref_audio.?.rate != r.take.rate) {
            std.debug.print("{s}: {d} Hz, the take is {d} Hz\n", .{ path, ref_audio.?.rate, r.take.rate });
            return error.Failed;
        }
        ref_left = ref_audio.?.left;
        ref_right = ref_audio.?.right;
    } else if (o.with) |path| {
        var other_report = format.Report{};
        // The same phrase for both.
        ref_take = (try takeOf(allocator, path, r.phrase, o.output_stage, null, 0, null, &other_report)).take;
        ref_left = ref_take.?.left;
        ref_right = ref_take.?.right;
    } else return usage("compare wants --ref WAV or --with PRESET", .{});

    const limits = check.CompareLimits{};
    const c = try check.compare(allocator, r.take.left, r.take.right, ref_left, ref_right, r.take.rate, limits);
    const match = check.matchOf(&c, limits);
    var b: [3][16]u8 = undefined;
    try out.print("{s}  loudness {s} LU, true peak {s} dB, residual {s} dB, largest band difference {d:.2} dB at {d} Hz, {d} / {d} frames\n", .{
        @tagName(match), fmtDb(c.loudness_diff, &b[0]), fmtDb(c.true_peak_diff, &b[1]), fmtDb(c.residual_db, &b[2]), c.band_max_diff, c.band_max_at, c.frames_take, c.frames_ref,
    });
    try out.writeAll("  band Hz  take dB  ref dB\n");
    for (check.BANDS, c.bands_take, c.bands_ref) |hz, t, rf| try out.print("  {d:>7}  {d:>7.1}  {d:>6.1}\n", .{ hz, t, rf });
    if (match == .different) return error.Failed;
}

// ── upgrade ──────────────────────────────────────────────────────────

fn cmdUpgrade(allocator: std.mem.Allocator, args: []const []const u8) !void {
    const o = try parseOptions(allocator, args);
    if (o.paths.items.len == 0) return usage("upgrade which files?", .{});
    if (o.in_place == (o.out_path != null)) return usage("upgrade wants --in-place or --out DIR", .{});
    if (o.category) |c| {
        if (taxonomy.categoryOf(c) == null) return usage("no category \"{s}\"", .{c});
    }
    // Presets only: a .v1 or .vN is a kept original, not to be rewritten in itself.
    for (o.paths.items) |path| {
        if (!isPresetFile(path)) return usage("{s}: upgrade takes .wsp and .fb files", .{path});
    }
    if (o.out_path) |d| try std.fs.cwd().makePath(d);
    var converted: usize = 0;
    var current: usize = 0;
    for (o.paths.items) |path| {
        const bytes = try std.fs.cwd().readFileAlloc(allocator, path, 1 << 20);
        defer allocator.free(bytes);
        if (format.looksLikeJson(bytes)) {
            // A JSON preset of an older version: written anew as today's,
            // the original beside it as .vN (N its version).
            var report = format.Report{};
            const up = convert.upgradeText(allocator, bytes, &report) catch |err| switch (err) {
                error.NotAPreset => {
                    std.debug.print("{s}: no preset\n", .{path});
                    return error.Failed;
                },
                else => |e| return e,
            } orelse {
                current += 1;
                try out.print("{s}: already version {d}\n", .{ path, format.VERSION });
                continue;
            };
            defer allocator.free(up.text);
            if (report.count > 0) {
                for (report.list()) |issue| std.debug.print("{s}: layer {d} {s}: {s}\n", .{ path, issue.layer, issue.name(), @tagName(issue.kind) });
                std.debug.print("{s}: not rewritten, it holds what this build does not read as it stands\n", .{path});
                return error.Failed;
            }
            const version = up.version;
            const target = if (o.out_path) |d| blk: {
                const joined = try std.fs.path.join(allocator, &.{ d, std.fs.path.basename(path) });
                if (std.fs.cwd().access(joined, .{})) |_| {
                    std.debug.print("{s}: {s} is there already, not overwritten\n", .{ path, joined });
                    return error.Failed;
                } else |_| {}
                break :blk joined;
            } else blk: {
                var backup_buf: [std.fs.max_path_bytes]u8 = undefined;
                const backup = try std.fmt.bufPrint(&backup_buf, "{s}.v{d}", .{ path, version });
                if (std.fs.cwd().access(backup, .{})) |_| {
                    std.debug.print("{s}: {s} is there already, not overwritten\n", .{ path, backup });
                    return error.Failed;
                } else |_| {}
                try std.fs.cwd().writeFile(.{ .sub_path = backup, .data = bytes });
                break :blk path;
            };
            try std.fs.cwd().writeFile(.{ .sub_path = target, .data = up.text });
            converted += 1;
            try out.print("{s} (version {d}) -> {s}\n", .{ path, version, target });
            continue;
        }
        const stem = std.fs.path.stem(path);
        const stat = try std.fs.cwd().statFile(path);
        const seconds: i64 = @intCast(@divFloor(stat.mtime, std.time.ns_per_s));
        const text = (try convert.upgradeBytes(allocator, bytes, .{ .name = stem, .category = o.category orelse "", .created = seconds, .modified = seconds })) orelse {
            std.debug.print("{s}: holds no state\n", .{path});
            return error.Failed;
        };
        defer allocator.free(text);
        const target = if (o.out_path) |d| blk: {
            var name_buf: [std.fs.max_path_bytes]u8 = undefined;
            const file = try std.fmt.bufPrint(&name_buf, "{s}.wsp", .{stem});
            const joined = try std.fs.path.join(allocator, &.{ d, file });
            // Two inputs of one name (a.fb and a.wsp) would write one file twice.
            if (std.fs.cwd().access(joined, .{})) |_| {
                std.debug.print("{s}: {s} is there already, not overwritten\n", .{ path, joined });
                return error.Failed;
            } else |_| {}
            break :blk joined;
        } else blk: {
            // In place: the original beside it as .v1, which no search finds.
            var backup_buf: [std.fs.max_path_bytes]u8 = undefined;
            const backup = try std.fmt.bufPrint(&backup_buf, "{s}.v1", .{path});
            if (std.mem.endsWith(u8, path, ".fb")) {
                const dir = std.fs.path.dirname(path) orelse ".";
                var name_buf: [std.fs.max_path_bytes]u8 = undefined;
                const file = try std.fmt.bufPrint(&name_buf, "{s}.wsp", .{stem});
                const joined = try std.fs.path.join(allocator, &.{ dir, file });
                if (std.fs.cwd().access(joined, .{})) |_| {
                    std.debug.print("{s}: {s} is there already, not overwritten\n", .{ path, joined });
                    return error.Failed;
                } else |_| {}
                // The .fb moves aside: a search finds the version-2 file alone.
                try std.fs.cwd().rename(path, backup);
                break :blk joined;
            }
            try std.fs.cwd().writeFile(.{ .sub_path = backup, .data = bytes });
            break :blk path;
        };
        try std.fs.cwd().writeFile(.{ .sub_path = target, .data = text });
        converted += 1;
        try out.print("{s} -> {s}\n", .{ path, target });
    }
    try out.print("{d} upgraded, {d} already version {d}\n", .{ converted, current, format.VERSION });
}

// ── new ──────────────────────────────────────────────────────────────

fn splitTags(allocator: std.mem.Allocator, text: []const u8) ![]const []const u8 {
    var tags: std.ArrayList([]const u8) = .empty;
    var it = std.mem.tokenizeAny(u8, text, ", ");
    while (it.next()) |t| {
        if (!taxonomy.validTag(t)) return usage("\"{s}\" is no tag (lowercase words joined by hyphens)", .{t});
        try tags.append(allocator, t);
    }
    return tags.items;
}

fn cmdNew(allocator: std.mem.Allocator, args: []const []const u8) !void {
    const o = try parseOptions(allocator, args);
    const name = o.name orelse return usage("new wants --name", .{});
    const target = o.out_path orelse return usage("new wants --out FILE", .{});
    // What a library would refuse to save is not written here either.
    if (!preset_library.validName(name)) return usage("\"{s}\" is no preset name (1 to {d} bytes, no slash, quote or control character, no dot or space at the start)", .{ name, preset_library.NAME_MAX });
    if (o.category) |c| {
        if (taxonomy.categoryOf(c) == null) return usage("no category \"{s}\"", .{c});
    }
    // The starting values: the defaults, or another preset.
    const snaps = try allocator.create([param.LAYER_COUNT]param.ParamSnapshot);
    defer allocator.destroy(snaps);
    var managers = [_]scenes_mod.SceneManager{.{}} ** param.LAYER_COUNT;
    var tail: []const u8 = &.{};
    var base_meta = format.Meta{};
    var doc: ?*format.Document = null;
    defer if (doc) |d| d.deinit();
    for (snaps, 0..) |*s, layer| s.* = param.ParamSnapshot.init_defaults_of(layer);
    if (o.from) |path| {
        var report = format.Report{};
        var legacy = false;
        doc = try loadDocument(allocator, path, &report, &legacy);
        if (report.count > 0) std.debug.print("{s}: {d} values were not taken as they stand\n", .{ path, report.count });
        for (snaps, &doc.?.layers, &managers) |*s, *l, *m| {
            s.values = l.values;
            for (l.scenes, 0..) |maybe, idx| {
                if (maybe) |scene| {
                    m.scenes[idx].values = scene;
                    m.saved[idx] = true;
                }
            }
        }
        tail = doc.?.tail;
        base_meta = doc.?.meta;
    }
    for (o.sets.items) |assignment| {
        const eq = std.mem.indexOfScalar(u8, assignment, '=') orelse return usage("--set NAME=VALUE, not {s}", .{assignment});
        var key = assignment[0..eq];
        var layer: usize = 0;
        if (key.len > 2 and key[1] == ':') {
            layer = switch (std.ascii.toUpper(key[0])) {
                'A'...'D' => std.ascii.toUpper(key[0]) - 'A',
                else => return usage("layer {c} (A to D)", .{key[0]}),
            };
            key = key[2..];
        }
        const id = format.idOfName(key) orelse return usage("no parameter \"{s}\" (see `worldsynth-presets spec`)", .{key});
        if (layer > 0 and param.is_shared(@intFromEnum(id))) return usage("{s} is the engine's, layer A only", .{key});
        const value = std.fmt.parseFloat(f64, assignment[eq + 1 ..]) catch return usage("{s}: no number", .{assignment});
        const s = param.spec(id);
        if (!(value >= s.min and value <= s.max)) return usage("{s} = {d}: outside {d} to {d}", .{ key, value, s.min, s.max });
        if (s.whole and value != @round(value)) return usage("{s} takes whole values", .{key});
        snaps[layer].values[@intFromEnum(id)] = value;
    }
    var layers: [param.LAYER_COUNT]*const [param.PARAM_COUNT]f64 = undefined;
    for (&layers, snaps) |*l, *s| l.* = &s.values;
    var engines_buf: [taxonomy.FAMILIES.len][]const u8 = undefined;
    const now = std.time.timestamp();
    const meta = format.Meta{
        .name = name,
        .category = o.category orelse base_meta.category,
        .tags = if (o.tags) |t| try splitTags(allocator, t) else base_meta.tags,
        .author = o.author orelse base_meta.author,
        .description = o.description orelse base_meta.description,
        .created = now,
        .modified = now,
        .engines = format.enginesOf(layers, &engines_buf),
    };
    if (!preset_library.validMeta(.{ .category = meta.category, .tags = meta.tags, .author = meta.author, .description = meta.description }))
        return usage("the meta is not valid: a category of the taxonomy, at most {d} tags without one twice, author at most {d} and description at most {d} bytes, no control characters", .{ taxonomy.TAGS_PER_PRESET_MAX, format.AUTHOR_MAX, format.DESCRIPTION_MAX });
    var manager_ptrs: [param.LAYER_COUNT]*const scenes_mod.SceneManager = undefined;
    for (&manager_ptrs, &managers) |*p, *m| p.* = m;
    var src = convert.sourceOf(snaps, manager_ptrs, tail, meta);
    if (doc) |d| src.samples = d.samples;
    const text = try format.writeAlloc(allocator, &src);
    defer allocator.free(text);
    try std.fs.cwd().writeFile(.{ .sub_path = target, .data = text });
    try out.print("{s}: \"{s}\", {d} values set\n", .{ target, name, o.sets.items.len });
}

// ── measure ──────────────────────────────────────────────────────────

fn cmdMeasure(allocator: std.mem.Allocator, args: []const []const u8) !void {
    const o = try parseOptions(allocator, args);
    if (o.paths.items.len == 0) return usage("measure which WAV files?", .{});
    var failed = false;
    for (o.paths.items) |path| {
        var audio = wav.read(allocator, path) catch |err| {
            std.debug.print("{s}: {s}\n", .{ path, @errorName(err) });
            failed = true;
            continue;
        };
        defer audio.deinit(allocator);
        // A mono file is one channel (BS.1770: weight 1), not the same channel twice (+3 dB).
        const mono = audio.right.ptr == audio.left.ptr;
        const m = if (mono)
            try loudness.measureChannels(allocator, &.{audio.left}, @floatFromInt(audio.rate))
        else
            try loudness.measure(allocator, audio.left, audio.right, @floatFromInt(audio.rate));
        try out.print("{{\"path\":{f},\"channels\":{d},\"rate\":{d},\"seconds\":{d:.3},\"integrated_lufs\":", .{ std.json.fmt(path, .{}), @as(u8, if (mono) 1 else 2), audio.rate, @as(f64, @floatFromInt(audio.left.len)) / @as(f64, @floatFromInt(audio.rate)) });
        try writeNumberOrNull(out, m.integrated);
        try out.writeAll(",\"momentary_max_lufs\":");
        try writeNumberOrNull(out, m.momentary_max);
        try out.writeAll(",\"short_term_max_lufs\":");
        try writeNumberOrNull(out, m.short_term_max);
        try out.writeAll(",\"true_peak_dbtp\":");
        try writeNumberOrNull(out, m.true_peak);
        try out.writeAll(",\"sample_peak_dbfs\":");
        try writeNumberOrNull(out, m.sample_peak);
        try out.writeAll("}\n");
    }
    if (failed) return error.Failed;
}

/// A partial a genetic preset plays off its genome by this much or more fails `genome`.
const GENOME_TOLERANCE_DB: f64 = 0.5;

fn cmdGenome(allocator: std.mem.Allocator, args: []const []const u8) !void {
    const o = try parseOptions(allocator, args);
    if (o.paths.items.len == 0) return usage("genome of which presets?", .{});
    var failed = false;
    for (o.paths.items) |path| {
        var report = format.Report{};
        var legacy = false;
        const doc = loadDocument(allocator, path, &report, &legacy) catch |err| {
            std.debug.print("{s}: {s}\n", .{ path, @errorName(err) });
            failed = true;
            continue;
        };
        defer doc.deinit();
        const r = genome_check.measure(allocator, doc, 0) catch |err| {
            std.debug.print("{s}: {s}\n", .{ path, if (err == error.NotGenetic) "oscillator 1 of layer 1 is not genetic" else @errorName(err) });
            failed = true;
            continue;
        };
        const ok = r.loudest > 1e-4 and r.worst_db < GENOME_TOLERANCE_DB and r.leak_db < genome_check.ABSENT_DB;
        if (!ok) failed = true;
        try out.print("{{\"path\":{f},\"ok\":{},\"worst_db\":{d:.3},\"worst_partial\":{d},\"leak_db\":{d:.1},\"loudest\":{d:.5},\"rms\":{d:.5},\"target_db\":[", .{ std.json.fmt(path, .{}), ok, r.worst_db, r.worst_at, r.leak_db, r.loudest, r.rms });
        for (r.target_db, 0..) |t, i| try out.print("{s}{d:.1}", .{ if (i == 0) "" else ",", t });
        try out.writeAll("],\"measured_db\":[");
        for (r.measured_db, 0..) |m, i| try out.print("{s}{d:.1}", .{ if (i == 0) "" else ",", m });
        try out.writeAll("]}\n");
    }
    if (failed) return error.Failed;
}

/// A file written beside its place and renamed into it: never half written.
fn writeAtomic(allocator: std.mem.Allocator, path: []const u8, text: []const u8) !void {
    const tmp = try std.fmt.allocPrint(allocator, "{s}.{d}.tmp", .{ path, std.os.linux.getpid() });
    defer allocator.free(tmp);
    try std.fs.cwd().writeFile(.{ .sub_path = tmp, .data = text });
    std.fs.cwd().rename(tmp, path) catch |err| {
        std.fs.cwd().deleteFile(tmp) catch {};
        return err;
    };
}

// ── analyse ──────────────────────────────────────────────────────────

fn cmdAnalyse(allocator: std.mem.Allocator, args: []const []const u8) !void {
    const o = try parseOptions(allocator, args);
    if (o.paths.items.len == 0) return usage("analyse which presets?", .{});
    // What is stored compares with every other preset only measured alike.
    if (o.write and o.phrase != null) return usage("--write stores the character of the held note; --phrase is for looking only", .{});
    if (o.write and o.key != null) return usage("--write stores the character of the held C3; --key is for looking only", .{});
    const files = try collect(allocator, o.paths.items);
    const hz: ?f64 = if (o.key) |k| 440.0 * std.math.exp2((@as(f64, @floatFromInt(k)) - 69.0) / 12.0) else null;
    var failed: usize = 0;
    // --json F: every result as one item, for the bank gate (bank_gate.py).
    var json_buf: std.Io.Writer.Allocating = .init(allocator);
    defer json_buf.deinit();
    const jw = &json_buf.writer;
    try jw.writeAll("{\"items\":[\n");
    var json_items: usize = 0;
    for (files.items) |path| {
        // A recording (the reference audio of a category) is
        // measured as recorded: the whole file is the held note.
        if (isWavFile(path)) {
            if (o.write) {
                std.debug.print("{s}: a recording has no meta to write; --write is for presets\n", .{path});
                failed += 1;
                continue;
            }
            var audio = wav.read(allocator, path) catch |err| {
                std.debug.print("{s}: {s}\n", .{ path, @errorName(err) });
                try writeCharacterItem(jw, &json_items, path, null, @errorName(err));
                failed += 1;
                continue;
            };
            defer audio.deinit(allocator);
            var cw = character.measure(allocator, audio.left, audio.right, audio.rate, audio.left.len) catch |err| {
                try out.print("{s}: {s} (no character)\n", .{ path, @errorName(err) });
                try writeCharacterItem(jw, &json_items, path, null, @errorName(err));
                failed += 1;
                continue;
            };
            if (hz) |h| cw.fundamental_db = try character.fundamentalDb(allocator, audio.left, audio.right, audio.rate, audio.left.len, h);
            try printCharacter(path, &cw);
            try writeCharacterItem(jw, &json_items, path, &cw, null);
            continue;
        }
        var report = format.Report{};
        var legacy = false;
        const doc = loadDocument(allocator, path, &report, &legacy) catch |err| {
            std.debug.print("{s}: {s}\n", .{ path, @errorName(err) });
            failed += 1;
            continue;
        };
        defer doc.deinit();
        // One held note for every preset: characters compare across categories.
        const phrase = o.phrase orelse render_mod.Phrase.held;
        var score = render_mod.scoreOf(phrase);
        if (o.key) |k| score = try score.from(k);
        var take = try render_mod.render(allocator, doc, score);
        defer take.deinit(allocator);
        var c = take.character(allocator) catch |err| {
            try out.print("{s}: {s} (no character)\n", .{ path, @errorName(err) });
            try writeCharacterItem(jw, &json_items, path, null, @errorName(err));
            failed += 1;
            continue;
        };
        if (hz) |h| c.fundamental_db = try character.fundamentalDb(allocator, take.left, take.right, take.rate, take.release_frame, h);
        var tags_buf: [12][]const u8 = undefined;
        const tags = character.suggestTags(&c, &tags_buf);
        try printCharacter(path, &c);
        try writeCharacterItem(jw, &json_items, path, &c, null);
        if (!o.write) continue;
        if (legacy) {
            std.debug.print("{s}: an older file, upgrade it before writing\n", .{path});
            failed += 1;
            continue;
        }
        // Written back, the file would lose what this build did not take
        // as it stands (a newer format's members, values out of range).
        if (report.count > 0) {
            std.debug.print("{s}: {d} values or members not taken as they stand (see `check`); not written\n", .{ path, report.count });
            failed += 1;
            continue;
        }
        var meta = doc.meta;
        meta.setAnalysis(c.analysis());
        // --add-tags: the tags the character speaks for, beside the preset's own.
        var all_tags: std.ArrayList([]const u8) = .empty;
        defer all_tags.deinit(allocator);
        try all_tags.appendSlice(allocator, meta.tags);
        if (o.add_tags) {
            for (tags) |t| {
                var have = false;
                for (all_tags.items) |x| have = have or std.mem.eql(u8, x, t);
                if (!have and all_tags.items.len < taxonomy.TAGS_PER_PRESET_MAX) try all_tags.append(allocator, t);
            }
            meta.tags = all_tags.items;
        }
        const src = format.sourceOfDocument(doc, meta);
        const text = try format.writeAlloc(allocator, &src);
        defer allocator.free(text);
        try writeAtomic(allocator, path, text);
    }
    if (o.json) |json_path| {
        try jw.writeAll("\n]}\n");
        try writeAtomic(allocator, json_path, json_buf.written());
    }
    if (failed > 0) return error.Failed;
}

fn isWavFile(path: []const u8) bool {
    return path.len >= 4 and std.ascii.eqlIgnoreCase(path[path.len - 4 ..], ".wav");
}

fn printCharacter(path: []const u8, c: *const character.Character) !void {
    var tags_buf: [12][]const u8 = undefined;
    const tags = character.suggestTags(c, &tags_buf);
    try out.print("{s}  brightness {d:.2}  warmth {d:.2}  movement {d:.2}  richness {d:.2}  attack {d:.2}  ({d:.0} Hz, {d:.0} ms, flatness {d:.3}, rolloff {d:.0} Hz)  width {d:.2} (r {d:.2})  mod rate {d:.2}", .{ path, c.brightness, c.warmth, c.movement, c.richness, c.attack, c.centroid_hz, c.attack_ms, c.flatness, c.rolloff_hz, c.width, c.correlation, c.mod_rate });
    if (c.mod_source != .none) try out.print(" ({d:.2} Hz, {s})", .{ c.mod_rate_hz, @tagName(c.mod_source) });
    try out.writeAll("  tags:");
    for (tags) |t| try out.print(" {s}", .{t});
    try out.writeByte('\n');
}

/// One item of `analyse --json`: the axes, centroid, attack time, flatness
/// and proposed tags, or the error that left the path without a character.
fn writeCharacterItem(w: *std.Io.Writer, count: *usize, path: []const u8, c: ?*const character.Character, err: ?[]const u8) !void {
    if (count.* > 0) try w.writeAll(",\n");
    count.* += 1;
    try w.print("{{\"path\":{f}", .{std.json.fmt(path, .{})});
    if (c) |ch| {
        const fields = [_]struct { []const u8, f64 }{
            .{ "brightness", ch.brightness },   .{ "warmth", ch.warmth },     .{ "movement", ch.movement },
            .{ "richness", ch.richness },       .{ "attack", ch.attack },     .{ "centroid_hz", ch.centroid_hz },
            .{ "attack_ms", ch.attack_ms },     .{ "flatness", ch.flatness }, .{ "width", ch.width },
            .{ "correlation", ch.correlation }, .{ "mod_rate", ch.mod_rate }, .{ "mod_rate_hz", ch.mod_rate_hz },
            .{ "rolloff_hz", ch.rolloff_hz },
        };
        // Five digits: the bank gate tells identical takes apart at four.
        for (fields) |fv| {
            if (std.math.isFinite(fv[1])) try w.print(",\"{s}\":{d:.5}", .{ fv[0], fv[1] }) else try w.print(",\"{s}\":null", .{fv[0]});
        }
        // Null where the sound is held for under half a second: not a zero.
        if (ch.movement_hold) |m| try w.print(",\"movement_hold\":{d:.5}", .{m}) else try w.writeAll(",\"movement_hold\":null");
        // Null where the sound has no bass.
        if (ch.correlation_low) |c_low| try w.print(",\"correlation_low\":{d:.5}", .{c_low}) else try w.writeAll(",\"correlation_low\":null");
        try w.print(",\"hold_s\":{d:.3}", .{ch.hold_s});
        try w.print(",\"decay\":{d:.5},\"decay_db_s\":{d:.3}", .{ ch.decay, ch.decay_db_s });
        // Null unless the key was named.
        if (ch.fundamental()) |f| try w.print(",\"fundamental\":{d:.5},\"fundamental_db\":{d:.3}", .{ f, ch.fundamental_db.? }) else try w.writeAll(",\"fundamental\":null,\"fundamental_db\":null");
        try w.print(",\"mod_source\":\"{s}\"", .{@tagName(ch.mod_source)});
        var tags_buf: [12][]const u8 = undefined;
        try w.writeAll(",\"tags\":[");
        for (character.suggestTags(ch, &tags_buf), 0..) |t, i| {
            if (i > 0) try w.writeByte(',');
            try w.print("{f}", .{std.json.fmt(t, .{})});
        }
        try w.writeByte(']');
    }
    if (err) |e| try w.print(",\"error\":{f}", .{std.json.fmt(e, .{})});
    try w.writeByte('}');
}

// ── index ────────────────────────────────────────────────────────────

fn cmdIndex(allocator: std.mem.Allocator, args: []const []const u8) !void {
    const o = try parseOptions(allocator, args);
    if (o.paths.items.len != 1) return usage("index one bank folder", .{});
    // "presets/factory/" as "presets/factory": the paths below it are cut off after it.
    const root = std.mem.trimRight(u8, o.paths.items[0], "/");
    if (root.len == 0) return usage("index a bank folder, not /", .{});
    const files = try collect(allocator, &.{root});
    if (o.verify) |index_path| return verifyIndex(allocator, root, index_path, files.items);
    const target = o.out_path orelse return usage("index wants --out FILE or --verify FILE", .{});

    var buf: std.Io.Writer.Allocating = .init(allocator);
    defer buf.deinit();
    const w = &buf.writer;
    var categories = [_]bool{false} ** taxonomy.CATEGORIES.len;
    var families = [_]bool{false} ** taxonomy.FAMILIES.len;
    var count: usize = 0;
    var failed: usize = 0;
    var entries: std.Io.Writer.Allocating = .init(allocator);
    defer entries.deinit();
    for (files.items) |path| {
        var report = format.Report{};
        var legacy = false;
        const doc = loadDocument(allocator, path, &report, &legacy) catch |err| {
            std.debug.print("{s}: {s}\n", .{ path, @errorName(err) });
            failed += 1;
            continue;
        };
        defer doc.deinit();
        if (legacy) {
            std.debug.print("{s}: an older file, upgrade it first\n", .{path});
            failed += 1;
            continue;
        }
        const family = taxonomy.primaryFamily(&doc.layers[0].values);
        families[family] = true;
        for (taxonomy.CATEGORIES, 0..) |c, i| {
            if (std.mem.eql(u8, c.id, doc.meta.category)) categories[i] = true;
        }
        const rel = try std.fs.path.relative(allocator, root, path);
        const ew = &entries.writer;
        if (count > 0) try ew.writeAll(",\n");
        try ew.print("    {{\"id\":{f},\"name\":{f},\"engine\":\"{s}\",\"category\":{f},\"bank\":\"{s}\",\"path\":{f},\"tags\":[", .{
            std.json.fmt(std.fs.path.stem(path), .{}),                             std.json.fmt(doc.meta.name, .{}), taxonomy.FAMILIES[family].id, std.json.fmt(doc.meta.category, .{}),
            if (std.mem.eql(u8, doc.meta.category, "init")) "Init" else "Factory", std.json.fmt(rel, .{}),
        });
        for (doc.meta.tags, 0..) |t, k| {
            if (k > 0) try ew.writeByte(',');
            try ew.print("{f}", .{std.json.fmt(t, .{})});
        }
        try ew.print("],\"author\":{f},\"modified\":{d},\"character\":", .{ std.json.fmt(doc.meta.author, .{}), doc.meta.modified });
        // What it sounds like (#201), by the names of its axes; null: not analysed.
        if (doc.meta.character) |c| {
            try ew.writeByte('{');
            for (format.CHARACTER_AXES, c, 0..) |axis, v, k| {
                if (k > 0) try ew.writeByte(',');
                try ew.print("\"{s}\":{d:.4}", .{ axis, v });
            }
            try ew.writeByte('}');
        } else try ew.writeAll("null");
        if (doc.meta.width) |v| try ew.print(",\"width\":{d:.4}", .{v}) else try ew.writeAll(",\"width\":null");
        if (doc.meta.mod_rate_hz) |v| try ew.print(",\"mod_rate_hz\":{d:.4}", .{v}) else try ew.writeAll(",\"mod_rate_hz\":null");
        if (doc.meta.centroid_hz) |v| try ew.print(",\"centroid_hz\":{d:.1}", .{v}) else try ew.writeAll(",\"centroid_hz\":null");
        if (doc.meta.flatness) |v| try ew.print(",\"flatness\":{d:.5}", .{v}) else try ew.writeAll(",\"flatness\":null");
        if (doc.meta.rolloff_hz) |v| try ew.print(",\"rolloff_hz\":{d:.1}", .{v}) else try ew.writeAll(",\"rolloff_hz\":null");
        try ew.writeByte('}');
        count += 1;
    }
    try w.print("{{\n  \"version\": 1,\n  \"format_version\": {d},\n  \"preset_count\": {d},\n  \"banks\": [\"Factory\", \"Init\"],\n  \"categories\": [", .{ format.VERSION, count });
    var first = true;
    for (taxonomy.CATEGORIES, categories) |c, used| {
        if (!used) continue;
        try w.print("{s}\"{s}\"", .{ if (first) "" else ", ", c.id });
        first = false;
    }
    try w.writeAll("],\n  \"engines\": [");
    first = true;
    for (taxonomy.FAMILIES, families) |f, used| {
        if (!used) continue;
        try w.print("{s}\"{s}\"", .{ if (first) "" else ", ", f.id });
        first = false;
    }
    try w.print("],\n  \"presets\": [\n{s}\n  ]\n}}\n", .{entries.written()});
    try std.fs.cwd().writeFile(.{ .sub_path = target, .data = buf.written() });
    try out.print("{s}: {d} presets, {d} not indexed\n", .{ target, count, failed });
    if (failed > 0) return error.Failed;
}

fn verifyIndex(allocator: std.mem.Allocator, root: []const u8, index_path: []const u8, files: []const []const u8) !void {
    const text = try std.fs.cwd().readFileAlloc(allocator, index_path, 16 << 20);
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, text, .{}) catch {
        std.debug.print("{s}: no JSON\n", .{index_path});
        return error.Failed;
    };
    const top = if (parsed.value == .object) parsed.value.object else {
        std.debug.print("{s}: no index (not an object)\n", .{index_path});
        return error.Failed;
    };
    const presets_value = top.get("presets") orelse .null;
    const count_value = top.get("preset_count") orelse .null;
    if (presets_value != .array or count_value != .integer) {
        std.debug.print("{s}: no index (no presets list or preset_count)\n", .{index_path});
        return error.Failed;
    }
    const presets = presets_value.array.items;
    var broken: usize = 0;
    var named = std.StringHashMap(void).init(allocator);
    for (presets, 0..) |p, i| {
        const rel_value = if (p == .object) p.object.get("path") orelse .null else .null;
        if (rel_value != .string) {
            try out.print("broken: entry {d} has no path\n", .{i});
            broken += 1;
            continue;
        }
        const rel = rel_value.string;
        const full = try std.fs.path.join(allocator, &.{ root, rel });
        try named.put(full, {});
        std.fs.cwd().access(full, .{}) catch {
            try out.print("broken: {s}\n", .{rel});
            broken += 1;
        };
    }
    const count_said = count_value.integer;
    var orphans: usize = 0;
    for (files) |f| {
        if (!named.contains(f)) {
            try out.print("orphan: {s}\n", .{f});
            orphans += 1;
        }
    }
    try out.print("{s}: {d} presets named ({d} said), {d} broken, {d} orphans\n", .{ index_path, presets.len, count_said, broken, orphans });
    if (broken > 0 or orphans > 0 or count_said != @as(i64, @intCast(presets.len))) return error.Failed;
}

// ── audition ─────────────────────────────────────────────────────────

fn cmdAudition(allocator: std.mem.Allocator, args: []const []const u8) !void {
    const o = try parseOptions(allocator, args);
    if (o.paths.items.len == 0) return usage("audition which presets?", .{});
    const dir = o.out_path orelse return usage("audition wants --out DIR", .{});
    const files = try collect(allocator, o.paths.items);
    const outcomes = try allocator.alloc(Outcome, files.items.len);
    for (outcomes, files.items) |*oc, p| oc.* = .{ .path = p };
    var wav_dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const wav_dir = try std.fmt.bufPrint(&wav_dir_buf, "{s}/wav", .{dir});
    try std.fs.cwd().makePath(wav_dir);
    var job = Job{ .allocator = allocator, .outcomes = outcomes, .play = true, .wav_dir = wav_dir, .factory = o.factory, .phrase = o.phrase };
    try runJobs(&job, o.jobs);
    var html: std.Io.Writer.Allocating = .init(allocator);
    defer html.deinit();
    const w = &html.writer;
    try w.writeAll(
        \\<!doctype html>
        \\<html lang="en"><head><meta charset="utf-8"><title>WorldSynth presets: audition</title>
        \\<style>
        \\body{font-family:system-ui,sans-serif;background:#16181c;color:#d8dbe0;margin:24px}
        \\h1{font-size:18px;font-weight:600}input{font-size:14px;padding:6px 8px;width:320px;background:#22252b;color:#d8dbe0;border:1px solid #3a3f47;border-radius:4px}
        \\table{border-collapse:collapse;margin-top:16px;width:100%}th,td{padding:6px 10px;border-bottom:1px solid #2a2e35;font-size:13px;text-align:left;vertical-align:middle}
        \\th{color:#8b919a;font-weight:500}td.num{font-variant-numeric:tabular-nums;text-align:right}.fail{color:#ff7a6b}.warn{color:#e6c35c}.pass{color:#7fd18b}
        \\.tags span{display:inline-block;background:#2a2e35;border-radius:3px;padding:1px 6px;margin:1px;font-size:12px}audio{height:28px;width:260px}
        \\.findings{font-size:12px;color:#a9aeb6}
        \\</style></head><body>
        \\<h1>WorldSynth presets: audition</h1>
        \\<input id="q" placeholder="Filter: name, category, tag, finding" oninput="filter()">
        \\<table><thead><tr><th>Verdict</th><th>Name</th><th>Category</th><th>Tags</th><th>Phrase</th><th>LUFS</th><th>dBTP</th><th>Take</th><th>Findings</th></tr></thead><tbody>
        \\
    );
    var failed: usize = 0;
    for (outcomes) |*oc| {
        const bad = oc.verdict.failed();
        if (bad) failed += 1;
        const verdict_text = if (bad) "fail" else if (oc.verdict.count > 0) "warn" else "pass";
        try w.print("<tr><td class=\"{s}\">{s}</td><td title=\"{f}\">{f}</td><td>{f}</td><td class=\"tags\">", .{ verdict_text, verdict_text, HtmlText{ .text = oc.path }, HtmlText{ .text = oc.name }, HtmlText{ .text = oc.category } });
        for (oc.tags) |t| try w.print("<span>{f}</span>", .{HtmlText{ .text = t }});
        var b1: [16]u8 = undefined;
        var b2: [16]u8 = undefined;
        if (oc.analysis) |*an| {
            try w.print("</td><td>{s}</td><td class=\"num\">{s}</td><td class=\"num\">{s}</td>", .{ @tagName(oc.phrase), fmtDb(an.loudness.integrated, &b1), fmtDb(an.loudness.true_peak, &b2) });
        } else try w.writeAll("</td><td></td><td></td><td></td>");
        if (oc.wav_name) |wav_name| try w.print("<td><audio controls preload=\"none\" src=\"wav/{s}\"></audio></td>", .{wav_name}) else try w.writeAll("<td></td>");
        try w.writeAll("<td class=\"findings\">");
        for (oc.verdict.list()) |f| try w.print("<div class=\"{s}\">{s}: {f}</div>", .{ @tagName(f.severity), f.code, HtmlText{ .text = f.text() } });
        try w.writeAll("</td></tr>\n");
    }
    try w.print(
        \\</tbody></table>
        \\<p>{d} presets, {d} failed. Takes: 44.1 kHz, 32-bit float, played by this build without a sound card.</p>
        \\<script>
        \\function filter(){{const q=document.getElementById('q').value.toLowerCase();for(const r of document.querySelectorAll('tbody tr'))r.style.display=r.textContent.toLowerCase().includes(q)?'':'none'}}
        \\</script></body></html>
        \\
    , .{ outcomes.len, failed });
    var index_buf: [std.fs.max_path_bytes]u8 = undefined;
    const index_path = try std.fmt.bufPrint(&index_buf, "{s}/index.html", .{dir});
    try std.fs.cwd().writeFile(.{ .sub_path = index_path, .data = html.written() });
    try out.print("{s}: {d} presets, {d} failed\n", .{ index_path, outcomes.len, failed });
}

/// Text for HTML: <, >, &, " escaped.
const HtmlText = struct {
    text: []const u8,

    pub fn format(self: HtmlText, w: *std.Io.Writer) std.Io.Writer.Error!void {
        for (self.text) |c| {
            switch (c) {
                '<' => try w.writeAll("&lt;"),
                '>' => try w.writeAll("&gt;"),
                '&' => try w.writeAll("&amp;"),
                '"' => try w.writeAll("&quot;"),
                else => try w.writeByte(c),
            }
        }
    }
};
