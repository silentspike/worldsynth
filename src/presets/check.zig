//! The checks of a preset (#189, #202): what its file says (every
//! parameter valid, its meta and, for the factory bank, its name), and
//! what its take measures (loudness, true peak, DC, silence, whether it
//! rings out, samples that were no number); and a take against a
//! reference (loudness, peak, null residual, third-octave spectrum).
//!
//! Limits are upper and lower bounds, named in `Limits` with the reason
//! for each; a finding says the measured value and the bound. Pure
//! analysis on buffers: the tool renders and reads files.

const std = @import("std");
const sample_names = @import("sample_names.zig");
const format = @import("format.zig");
const taxonomy = @import("taxonomy.zig");
const loudness = @import("loudness.zig");
const Phrase = @import("render.zig").Phrase;

pub const Limits = struct {
    /// dBTP. Leaves a decibel for the lossy codecs and the converters of
    /// the user's chain (EBU R128 asks -1 dBTP of a programme).
    true_peak_max: f64 = -1.0,
    /// LUFS of the phrase, integrated. Presets of one bank are browsed one
    /// after another: none should jump out or vanish. The window is wide
    /// on purpose: a bass and a bell are not equally loud by design.
    loudness_min: f64 = -26.0,
    loudness_max: f64 = -10.0,
    /// Mean of a channel (#189).
    dc_max: f64 = 0.01,
    /// dBFS RMS of the last quarter second: the take should have rung out.
    tail_max: f64 = -60.0,

    pub fn of(phrase: Phrase) Limits {
        // The window is that of the phrase a category is played with. Eight
        // keys at full velocity are louder than it by as many keys as are
        // down: how loud they may be, the peak says.
        return if (phrase == .full) .{ .loudness_max = std.math.inf(f64) } else .{};
    }
};

pub const Severity = enum { fail, warn };

pub const Finding = struct {
    severity: Severity,
    code: []const u8,
    text_buf: [200]u8 = undefined,
    text_len: usize = 0,

    pub fn text(self: *const Finding) []const u8 {
        return self.text_buf[0..self.text_len];
    }
};

pub const Verdict = struct {
    pub const MAX = 48;
    findings: [MAX]Finding = undefined,
    count: usize = 0,
    dropped: usize = 0,

    pub fn add(self: *Verdict, severity: Severity, code: []const u8, comptime fmt: []const u8, args: anytype) void {
        if (self.count == MAX) {
            self.dropped += 1;
            return;
        }
        var f = Finding{ .severity = severity, .code = code };
        const written = std.fmt.bufPrint(&f.text_buf, fmt, args) catch f.text_buf[0..];
        f.text_len = written.len;
        self.findings[self.count] = f;
        self.count += 1;
    }

    pub fn list(self: *const Verdict) []const Finding {
        return self.findings[0..self.count];
    }

    pub fn failed(self: *const Verdict) bool {
        if (self.dropped > 0) return true;
        for (self.list()) |f| {
            if (f.severity == .fail) return true;
        }
        return false;
    }

    pub fn countOf(self: *const Verdict, severity: Severity) usize {
        var n: usize = 0;
        for (self.list()) |f| {
            if (f.severity == severity) n += 1;
        }
        return n;
    }
};

// ── What the file says ───────────────────────────────────────────────

/// Every issue of the reading is a failure: a preset holds what this
/// build reads as it stands, or it is not a valid preset.
pub fn judgeReport(report: *const format.Report, verdict: *Verdict) void {
    for (report.list()) |issue| {
        switch (issue.kind) {
            .out_of_range, .not_whole => verdict.add(.fail, @tagName(issue.kind), "layer {c} {s} = {d}: outside what the parameter takes", .{ layerLetter(issue.layer), issue.name(), issue.value }),
            .newer_format => verdict.add(.warn, @tagName(issue.kind), "written by format version {d}, this build reads {d}", .{ @as(u32, @intFromFloat(issue.value)), format.VERSION }),
            .bad_sample => verdict.add(.fail, @tagName(issue.kind), "layer {c} oscillator {d}: \"{s}\" is no sound file below the bank's folder \"samples\"", .{ layerLetter(issue.layer), @as(u32, @intFromFloat(issue.value)) + 1, issue.name() }),
            .missing_sample => verdict.add(.fail, @tagName(issue.kind), "layer {c} oscillator {d}: the bank has no \"samples/{s}\"", .{ layerLetter(issue.layer), @as(u32, @intFromFloat(issue.value)) + 1, issue.name() }),
            else => verdict.add(.fail, @tagName(issue.kind), "layer {c} {s}", .{ layerLetter(issue.layer), issue.name() }),
        }
    }
    // Loaded right (the steps turn its values), but the file should say what it plays.
    if (report.migrated_from > 0) verdict.add(.warn, "values_migrated", "format version {d}: its values are turned into those of version {d} on loading; `upgrade --in-place` writes them", .{ report.migrated_from, format.VERSION });
    if (report.count > report.kept) verdict.add(.fail, "issues", "{d} more issues", .{report.count - report.kept});
}

/// A sound file named by its path: the preset plays on the machine it was
/// saved on alone, and tells whoever gets it what is there.
pub fn judgePaths(doc: *const format.Document, verdict: *Verdict) void {
    const count = sample_names.pathCount(doc.tail);
    if (count > 0) verdict.add(.fail, "sample_path", "{d} sound file(s) named by a path of the machine it was saved on: put them in the bank's folder \"samples\" and save it again", .{count});
}

fn layerLetter(layer: u8) u8 {
    return @as(u8, 'A') + @as(u8, @min(layer, 25));
}

pub const LintOptions = struct {
    /// The rules of the factory bank: tags from the vocabulary, the
    /// display name and file name scheme, a category and an author.
    factory: bool = false,
    /// The file's name (without folders), for the factory scheme.
    file_name: ?[]const u8 = null,
    /// The folder the file lies in (its family for the factory bank).
    folder: ?[]const u8 = null,
    /// The family of the loudest oscillator of layer A (taxonomy.primaryFamily).
    primary_family: ?usize = null,
};

pub fn lintMeta(meta: *const format.Meta, options: LintOptions, verdict: *Verdict) void {
    if (meta.name.len == 0) verdict.add(.fail, "name", "the preset has no name", .{});
    if (meta.category.len > 0 and taxonomy.categoryOf(meta.category) == null) verdict.add(.fail, "category", "no category \"{s}\"", .{meta.category});
    for (meta.tags, 0..) |tag, i| {
        if (!taxonomy.validTag(tag)) verdict.add(.fail, "tag", "\"{s}\" is no tag", .{tag});
        for (meta.tags[0..i]) |earlier| {
            if (std.mem.eql(u8, earlier, tag)) verdict.add(.fail, "tag", "\"{s}\" twice", .{tag});
        }
    }
    if (!options.factory) return;

    if (meta.category.len == 0) verdict.add(.fail, "category", "a factory preset needs a category", .{});
    if (meta.author.len == 0) verdict.add(.fail, "author", "a factory preset needs an author", .{});
    if (meta.tags.len < 2) verdict.add(.fail, "tags", "a factory preset needs two tags at least (has {d})", .{meta.tags.len});
    for (meta.tags) |tag| {
        if (taxonomy.facetOf(tag) == null) verdict.add(.fail, "tag", "\"{s}\" is not in the vocabulary", .{tag});
    }
    if (taxonomy.checkDisplayName(meta.name)) |problem| verdict.add(.fail, "name", "\"{s}\": {s}", .{ meta.name, @tagName(problem) });
    if (taxonomy.hasBlockedWord(meta.description)) verdict.add(.fail, "description", "the description names a maker or an instrument of one", .{});

    const file_name = options.file_name orelse return;
    if (std.mem.eql(u8, meta.category, "init")) {
        // Init presets: init-<family>.wsp, one each.
        const stem = if (std.mem.endsWith(u8, file_name, format.EXTENSION)) file_name[0 .. file_name.len - format.EXTENSION.len] else file_name;
        if (!std.mem.startsWith(u8, stem, "init-") or taxonomy.familyById(stem[5..]) == null)
            verdict.add(.fail, "file_name", "an init preset is named init-<engine>.wsp, not {s}", .{file_name});
        return;
    }
    const parts = taxonomy.parseFactoryFileName(file_name) orelse {
        verdict.add(.fail, "file_name", "{s} does not follow <engine>-<category>-<name>-<nnn>.wsp", .{file_name});
        return;
    };
    if (!std.mem.eql(u8, parts.category.id, meta.category)) verdict.add(.fail, "file_name", "the file says category {s}, the preset {s}", .{ parts.category.id, meta.category });
    var slug_buf: [taxonomy.DISPLAY_MAX * 2]u8 = undefined;
    if (!std.mem.eql(u8, parts.slug, taxonomy.slug(meta.name, &slug_buf))) verdict.add(.fail, "file_name", "the file says {s}, the name makes {s}", .{ parts.slug, taxonomy.slug(meta.name, &slug_buf) });
    if (options.folder) |folder| {
        if (!std.mem.eql(u8, folder, taxonomy.FAMILIES[parts.family].id)) verdict.add(.fail, "folder", "a {s} preset in the folder {s}", .{ taxonomy.FAMILIES[parts.family].id, folder });
    }
    if (options.primary_family) |family| {
        if (family != parts.family) verdict.add(.fail, "engine", "filed as {s}, its loudest oscillator plays {s}", .{ taxonomy.FAMILIES[parts.family].id, taxonomy.FAMILIES[family].id });
    }
}

// ── What the take measures ───────────────────────────────────────────

pub const Analysis = struct {
    loudness: loudness.Measurement,
    dc: [2]f64,
    /// dBFS RMS of the last quarter second.
    tail_db: f64,
    /// Samples the engine set to zero because they were no number.
    sanitized: u64,
    seconds: f64,
};

fn rmsDb(samples: []const f32) f64 {
    if (samples.len == 0) return -std.math.inf(f64);
    var energy: f64 = 0;
    for (samples) |x| energy += @as(f64, x) * x;
    return loudness.dbOf(@sqrt(energy / @as(f64, @floatFromInt(samples.len))));
}

fn mean(samples: []const f32) f64 {
    var sum: f64 = 0;
    for (samples) |x| sum += x;
    return if (samples.len > 0) sum / @as(f64, @floatFromInt(samples.len)) else 0;
}

pub fn analyse(allocator: std.mem.Allocator, left: []const f32, right: []const f32, rate: u32, sanitized: u64) !Analysis {
    const quarter = @min(left.len, rate / 4);
    const tail_l = rmsDb(left[left.len - quarter ..]);
    const tail_r = rmsDb(right[right.len - quarter ..]);
    return .{
        .loudness = try loudness.measure(allocator, left, right, @floatFromInt(rate)),
        .dc = .{ mean(left), mean(right) },
        .tail_db = @max(tail_l, tail_r),
        .sanitized = sanitized,
        .seconds = @as(f64, @floatFromInt(left.len)) / @as(f64, @floatFromInt(rate)),
    };
}

pub fn judgeTake(a: *const Analysis, limits: Limits, verdict: *Verdict) void {
    const m = &a.loudness;
    if (a.sanitized > 0) verdict.add(.fail, "nan", "{d} samples were no number", .{a.sanitized});
    if (std.math.isNegativeInf(m.integrated)) {
        verdict.add(.fail, "silent", "the take is silent (no 400 ms block above {d} LUFS)", .{loudness.ABSOLUTE_GATE});
        return;
    }
    if (m.true_peak > limits.true_peak_max) verdict.add(.fail, "true_peak", "true peak {d:.2} dBTP above {d:.1}", .{ m.true_peak, limits.true_peak_max });
    if (m.integrated > limits.loudness_max) verdict.add(.fail, "loud", "{d:.1} LUFS above {d:.1}", .{ m.integrated, limits.loudness_max });
    if (m.integrated < limits.loudness_min) verdict.add(.fail, "quiet", "{d:.1} LUFS below {d:.1}", .{ m.integrated, limits.loudness_min });
    for (a.dc, 0..) |dc, c| {
        if (@abs(dc) > limits.dc_max) verdict.add(.fail, "dc", "channel {c}: DC offset {d:.4} above {d}", .{ "LR"[c], dc, limits.dc_max });
    }
    if (a.tail_db > limits.tail_max) verdict.add(.warn, "rings_on", "still {d:.1} dBFS at the end of the take (limit {d:.0}): a long tail, a drone or a stuck note", .{ a.tail_db, limits.tail_max });
}

// ── A take against a reference ───────────────────────────────────────

/// Third-octave centres (IEC 61260) from 31.5 Hz to 16 kHz.
pub const BANDS = [_]f64{
    31.5, 40,   50,   63,   80,   100,  125,  160,  200,  250,  315,  400,   500,   630,
    800,  1000, 1250, 1600, 2000, 2500, 3150, 4000, 5000, 6300, 8000, 10000, 12500, 16000,
};

pub const Comparison = struct {
    loudness_diff: f64,
    true_peak_diff: f64,
    /// dB of the difference's RMS against the reference's (-inf: the same samples).
    residual_db: f64,
    /// Largest difference of a band the reference has energy in, dB.
    band_max_diff: f64,
    band_max_at: f64,
    bands_take: [BANDS.len]f64,
    bands_ref: [BANDS.len]f64,
    frames_take: usize,
    frames_ref: usize,
};

pub const CompareLimits = struct {
    /// The same samples: the difference below this against the reference.
    residual_same: f64 = -90.0,
    /// The same sound: within these when not the same samples.
    loudness_lu: f64 = 0.5,
    true_peak_db: f64 = 0.5,
    band_db: f64 = 1.0,
    /// Bands this far below the reference's loudest, in both takes, are not compared.
    band_floor_db: f64 = 60.0,
};

const FFT_SIZE = 8192;

pub fn fft(re: []f64, im: []f64) void {
    const n = re.len;
    var j: usize = 0;
    for (1..n) |i| {
        var bit = n >> 1;
        while (j & bit != 0) : (bit >>= 1) j ^= bit;
        j ^= bit;
        if (i < j) {
            std.mem.swap(f64, &re[i], &re[j]);
            std.mem.swap(f64, &im[i], &im[j]);
        }
    }
    var len: usize = 2;
    while (len <= n) : (len <<= 1) {
        const angle = -2.0 * std.math.pi / @as(f64, @floatFromInt(len));
        var i: usize = 0;
        while (i < n) : (i += len) {
            for (0..len / 2) |k| {
                const w_re = @cos(angle * @as(f64, @floatFromInt(k)));
                const w_im = @sin(angle * @as(f64, @floatFromInt(k)));
                const a = i + k;
                const b = a + len / 2;
                const t_re = re[b] * w_re - im[b] * w_im;
                const t_im = re[b] * w_im + im[b] * w_re;
                re[b] = re[a] - t_re;
                im[b] = im[a] - t_im;
                re[a] += t_re;
                im[a] += t_im;
            }
        }
    }
}

/// Energy of each third-octave band, dB, of the mid signal (Welch, Hann,
/// half overlap).
pub fn bandsOf(allocator: std.mem.Allocator, left: []const f32, right: []const f32, rate: u32) ![BANDS.len]f64 {
    const re = try allocator.alloc(f64, FFT_SIZE);
    defer allocator.free(re);
    const im = try allocator.alloc(f64, FFT_SIZE);
    defer allocator.free(im);
    const power = try allocator.alloc(f64, FFT_SIZE / 2 + 1);
    defer allocator.free(power);
    @memset(power, 0);
    var at: usize = 0;
    var frames: usize = 0;
    while (at + FFT_SIZE <= left.len or (frames == 0 and at == 0)) : (at += FFT_SIZE / 2) {
        for (0..FFT_SIZE) |i| {
            const k = at + i;
            const x: f64 = if (k < left.len) 0.5 * (@as(f64, left[k]) + right[k]) else 0;
            const w = 0.5 - 0.5 * @cos(2.0 * std.math.pi * @as(f64, @floatFromInt(i)) / FFT_SIZE);
            re[i] = x * w;
            im[i] = 0;
        }
        fft(re, im);
        for (power, 0..) |*p, i| p.* += re[i] * re[i] + im[i] * im[i];
        frames += 1;
        if (at + FFT_SIZE > left.len) break;
    }
    var out: [BANDS.len]f64 = undefined;
    const bin_hz = @as(f64, @floatFromInt(rate)) / FFT_SIZE;
    const edge = std.math.pow(f64, 2.0, 1.0 / 6.0);
    for (BANDS, &out) |centre, *db| {
        var e: f64 = 0;
        for (power, 0..) |p, i| {
            const f = @as(f64, @floatFromInt(i)) * bin_hz;
            if (f >= centre / edge and f < centre * edge) e += p;
        }
        db.* = 10.0 * std.math.log10(@max(e / @as(f64, @floatFromInt(frames)), 1e-30));
    }
    return out;
}

pub fn compare(allocator: std.mem.Allocator, take_l: []const f32, take_r: []const f32, ref_l: []const f32, ref_r: []const f32, rate: u32, limits: CompareLimits) !Comparison {
    const a = try loudness.measure(allocator, take_l, take_r, @floatFromInt(rate));
    const b = try loudness.measure(allocator, ref_l, ref_r, @floatFromInt(rate));
    const n = @min(take_l.len, ref_l.len);
    var diff: f64 = 0;
    var ref_energy: f64 = 0;
    for (0..n) |i| {
        const dl = @as(f64, take_l[i]) - ref_l[i];
        const dr = @as(f64, take_r[i]) - ref_r[i];
        diff += dl * dl + dr * dr;
        ref_energy += @as(f64, ref_l[i]) * ref_l[i] + @as(f64, ref_r[i]) * ref_r[i];
    }
    // What one has beyond the other's end counts as difference.
    for (take_l[n..], take_r[n..]) |l, r| diff += @as(f64, l) * l + @as(f64, r) * r;
    for (ref_l[n..], ref_r[n..]) |l, r| {
        diff += @as(f64, l) * l + @as(f64, r) * r;
        ref_energy += @as(f64, l) * l + @as(f64, r) * r;
    }
    var c = Comparison{
        // Two silent takes differ by nothing; one silent and one not, endlessly.
        .loudness_diff = diffOf(a.integrated, b.integrated),
        .true_peak_diff = diffOf(a.true_peak, b.true_peak),
        .residual_db = if (diff == 0) -std.math.inf(f64) else 10.0 * std.math.log10(diff / @max(ref_energy, 1e-30)),
        .band_max_diff = 0,
        .band_max_at = 0,
        .bands_take = try bandsOf(allocator, take_l, take_r, rate),
        .bands_ref = try bandsOf(allocator, ref_l, ref_r, rate),
        .frames_take = take_l.len,
        .frames_ref = ref_l.len,
    };
    var loudest: f64 = -std.math.inf(f64);
    for (c.bands_ref) |v| loudest = @max(loudest, v);
    for (c.bands_take, c.bands_ref, BANDS) |t, r, centre| {
        // A band neither has energy in is no difference.
        if (r < loudest - limits.band_floor_db and t < loudest - limits.band_floor_db) continue;
        if (@abs(t - r) > @abs(c.band_max_diff)) {
            c.band_max_diff = t - r;
            c.band_max_at = centre;
        }
    }
    return c;
}

fn diffOf(a: f64, b: f64) f64 {
    if (std.math.isNegativeInf(a) and std.math.isNegativeInf(b)) return 0;
    return a - b;
}

/// The same samples, the same sound within the limits, or different.
pub const Match = enum { same_samples, same_sound, different };

pub fn matchOf(c: *const Comparison, limits: CompareLimits) Match {
    if (c.frames_take == c.frames_ref and c.residual_db <= limits.residual_same) return .same_samples;
    // A difference that is no finite number (one take silent) is no match.
    if (@abs(c.loudness_diff) <= limits.loudness_lu and @abs(c.true_peak_diff) <= limits.true_peak_db and @abs(c.band_max_diff) <= limits.band_db) return .same_sound;
    return .different;
}

// ── Tests ────────────────────────────────────────────────────────────

const testing = std.testing;

fn tone(out: []f32, freq: f64, amp: f64, rate: f64) void {
    for (out, 0..) |*v, i| {
        const t = @as(f64, @floatFromInt(i)) / rate;
        // A decaying tone: it has rung out by the end.
        const env = @exp(-t * 3.0);
        v.* = @floatCast(amp * env * @sin(2.0 * std.math.pi * freq * t));
    }
}

test "check: a clean take passes; a clipping, a silent, an offset and a ringing one fail or warn for their reason" {
    const rate: u32 = 44100;
    const x = try testing.allocator.alloc(f32, rate * 4);
    defer testing.allocator.free(x);
    tone(x, 220, 0.25, rate);
    var a = try analyse(testing.allocator, x, x, rate, 0);
    var v = Verdict{};
    judgeTake(&a, .{}, &v);
    if (v.failed()) {
        for (v.list()) |f| std.debug.print("{s}: {s}\n", .{ f.code, f.text() });
        return error.TestUnexpectedResult;
    }

    // Loud and within the peak: a fault in the phrase of its category, none
    // in eight keys at full velocity. The peak holds for both.
    for (x, 0..) |*s, i| s.* = if (@mod(@as(f32, @floatFromInt(i)) * 220.0 / 44100.0, 1.0) < 0.5) 0.8 else -0.8;
    a = try analyse(testing.allocator, x, x, rate, 0);
    try testing.expect(a.loudness.integrated > -10.0);
    for ([_]Phrase{ Phrase.forCategory("organ"), .full }) |phrase| {
        var limits = Limits.of(phrase);
        limits.true_peak_max = a.loudness.true_peak + 0.1;
        v = .{};
        judgeTake(&a, limits, &v);
        try testing.expectEqual(phrase != .full, v.failed());
        if (v.failed()) try testing.expectEqualStrings("loud", v.list()[0].code);
        v = .{};
        judgeTake(&a, Limits.of(phrase), &v);
        try testing.expectEqualStrings("true_peak", v.list()[0].code);
    }
    // Too quiet is too quiet with eight keys down as well.
    tone(x, 220, 0.02, rate);
    a = try analyse(testing.allocator, x, x, rate, 0);
    try testing.expect(a.loudness.integrated < -26.0 and a.loudness.integrated > -60.0);
    v = .{};
    judgeTake(&a, Limits.of(.full), &v);
    try testing.expect(v.failed());
    try testing.expectEqualStrings("quiet", v.list()[0].code);

    // Too hot: the true peak.
    tone(x, 220, 1.2, rate);
    a = try analyse(testing.allocator, x, x, rate, 0);
    v = .{};
    judgeTake(&a, .{}, &v);
    try testing.expect(v.failed());
    try testing.expectEqualStrings("true_peak", v.list()[0].code);

    @memset(x, 0);
    a = try analyse(testing.allocator, x, x, rate, 0);
    v = .{};
    judgeTake(&a, .{}, &v);
    try testing.expectEqualStrings("silent", v.list()[0].code);

    tone(x, 220, 0.25, rate);
    for (x) |*s| s.* += 0.05;
    a = try analyse(testing.allocator, x, x, rate, 3);
    v = .{};
    judgeTake(&a, .{}, &v);
    var codes: [8][]const u8 = undefined;
    for (v.list(), 0..) |f, i| codes[i] = f.code;
    try testing.expectEqualStrings("nan", codes[0]);
    var has_dc = false;
    var rings = false;
    for (v.list()) |f| {
        has_dc = has_dc or std.mem.eql(u8, f.code, "dc");
        rings = rings or std.mem.eql(u8, f.code, "rings_on");
    }
    try testing.expect(has_dc);
    // The offset is still there at the end: it rings on (a warning).
    try testing.expect(rings);
}

test "check: the factory rules: vocabulary, name scheme, folder and engine" {
    var v = Verdict{};
    const good = format.Meta{ .name = "Glass Choir", .category = "pad", .tags = &.{ "airy", "evolving" }, .author = "WorldSynth" };
    lintMeta(&good, .{ .factory = true, .file_name = "wt-pad-glass-choir-001.wsp", .folder = "wavetable", .primary_family = taxonomy.familyById("wavetable") }, &v);
    if (v.count != 0) {
        for (v.list()) |f| std.debug.print("{s}: {s}\n", .{ f.code, f.text() });
        return error.TestUnexpectedResult;
    }
    v = .{};
    const bad = format.Meta{ .name = "moog thing", .category = "pad", .tags = &.{"sparkly"}, .author = "" };
    lintMeta(&bad, .{ .factory = true, .file_name = "wt-bass-glass-choir-001.wsp", .folder = "fm", .primary_family = taxonomy.familyById("fm") }, &v);
    var want = [_][]const u8{ "author", "tags", "tag", "name", "file_name", "file_name", "folder", "engine" };
    try testing.expectEqual(want.len, v.count);
    for (v.list(), &want) |f, w| try testing.expectEqualStrings(w, f.code);
    // A user's preset: free tags, no scheme.
    v = .{};
    lintMeta(&bad, .{}, &v);
    try testing.expectEqual(@as(usize, 0), v.count);
    // Init presets: init-<engine>.wsp.
    v = .{};
    const init = format.Meta{ .name = "Init FM", .category = "init", .tags = &.{ "fm", "clean" }, .author = "WorldSynth" };
    lintMeta(&init, .{ .factory = true, .file_name = "init-fm.wsp" }, &v);
    try testing.expectEqual(@as(usize, 0), v.count);
    lintMeta(&init, .{ .factory = true, .file_name = "init-foo.wsp" }, &v);
    try testing.expectEqual(@as(usize, 1), v.count);
}

test "check: a take against itself is the same samples; a quieter or a brighter one is told apart" {
    const rate: u32 = 44100;
    const x = try testing.allocator.alloc(f32, rate * 2);
    defer testing.allocator.free(x);
    const y = try testing.allocator.alloc(f32, rate * 2);
    defer testing.allocator.free(y);
    tone(x, 440, 0.3, rate);
    @memcpy(y, x);
    const limits = CompareLimits{};
    var c = try compare(testing.allocator, x, x, y, y, rate, limits);
    try testing.expectEqual(Match.same_samples, matchOf(&c, limits));
    // A thousandth louder: not the same samples, the same sound.
    for (y) |*s| s.* *= 1.001;
    c = try compare(testing.allocator, x, x, y, y, rate, limits);
    try testing.expectEqual(Match.same_sound, matchOf(&c, limits));
    // 3 dB quieter: different.
    for (y, x) |*s, o| s.* = o * 0.7079;
    c = try compare(testing.allocator, x, x, y, y, rate, limits);
    try testing.expectEqual(Match.different, matchOf(&c, limits));
    try testing.expectApproxEqAbs(@as(f64, 3.0), c.loudness_diff, 0.05);
    // An overtone added at 3.52 kHz: the level hardly moves, the band does.
    for (y, x, 0..) |*s, o, i| s.* = o + @as(f32, @floatCast(0.02 * @sin(2.0 * std.math.pi * 3520.0 * @as(f64, @floatFromInt(i)) / 44100.0)));
    c = try compare(testing.allocator, x, x, y, y, rate, limits);
    try testing.expectEqual(Match.different, matchOf(&c, limits));
    try testing.expectEqual(@as(f64, 3150), c.band_max_at);
    // Two silent takes of different lengths: the same sound; one silent: different.
    @memset(y, 0);
    const z = try testing.allocator.alloc(f32, rate);
    defer testing.allocator.free(z);
    @memset(z, 0);
    c = try compare(testing.allocator, z, z, y, y, rate, limits);
    try testing.expectEqual(Match.same_sound, matchOf(&c, limits));
    c = try compare(testing.allocator, x, x, y, y, rate, limits);
    try testing.expectEqual(Match.different, matchOf(&c, limits));
}
