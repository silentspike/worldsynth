//! What a preset is called and filed under (#184, #201, #202): its
//! category, the words it is tagged with, the engines it plays, and the
//! scheme the factory presets are named by.
//!
//! One place for these lists: the preset format checks against them, the
//! library lists them, the UI is sent them (`writeJson`), the tools lint
//! the factory bank with them. Everything here is plain data and pure
//! functions; nothing reads files or touches the engine.

const std = @import("std");
const param = @import("../engine/param.zig");

// ── Categories ───────────────────────────────────────────────────────
// What a sound is for, one each. The twelve of the plan (#184) and what
// the browsers of today's instruments add (arpeggios and sequences,
// chords, organs, voices), plus Init for the starting points of an engine.

pub const Category = struct {
    /// Lowercase, as stored in a preset and in a factory file name.
    id: []const u8,
    /// As shown.
    label: []const u8,
};

pub const CATEGORIES = [_]Category{
    .{ .id = "bass", .label = "Bass" },
    .{ .id = "lead", .label = "Lead" },
    .{ .id = "pad", .label = "Pad" },
    .{ .id = "keys", .label = "Keys" },
    .{ .id = "pluck", .label = "Pluck" },
    .{ .id = "arp", .label = "Arp & Sequence" },
    .{ .id = "chord", .label = "Chord" },
    .{ .id = "strings", .label = "Strings" },
    .{ .id = "brass", .label = "Brass" },
    .{ .id = "bell", .label = "Bell & Mallet" },
    .{ .id = "organ", .label = "Organ" },
    .{ .id = "percussion", .label = "Drums & Percussion" },
    .{ .id = "fx", .label = "FX" },
    .{ .id = "texture", .label = "Texture" },
    .{ .id = "ambient", .label = "Ambient" },
    .{ .id = "vocal", .label = "Vocal" },
    .{ .id = "init", .label = "Init" },
};

pub fn categoryOf(id: []const u8) ?Category {
    for (CATEGORIES) |c| {
        if (std.mem.eql(u8, c.id, id)) return c;
    }
    return null;
}

// ── Tags ─────────────────────────────────────────────────────────────
// Words a sound is found by, in facets. The factory bank takes its tags
// from this vocabulary (lint); a user's own preset may carry any word that
// is a valid tag (`validTag`).

pub const Facet = struct {
    id: []const u8,
    label: []const u8,
    tags: []const []const u8,
};

pub const FACETS = [_]Facet{
    .{ .id = "timbre", .label = "Timbre", .tags = &.{
        "warm",  "bright", "dark",   "clean", "dirty", "distorted", "metallic", "glassy",
        "airy",  "hollow", "nasal",  "thick", "thin",  "noisy",     "gritty",   "soft",
        "harsh", "punchy", "smooth", "fat",   "sub",   "resonant",  "acid",     "detuned",
    } },
    .{ .id = "character", .label = "Character", .tags = &.{
        "analog", "digital", "vintage",   "modern", "lo-fi",   "organic",   "synthetic",   "aggressive",
        "mellow", "dreamy",  "cinematic", "eerie",  "ominous", "uplifting", "melancholic", "playful",
    } },
    .{ .id = "movement", .label = "Movement", .tags = &.{
        "static", "evolving", "rhythmic", "pulsing", "sweeping", "wobble", "morphing", "random",
    } },
    .{ .id = "articulation", .label = "Articulation", .tags = &.{
        "mono", "poly", "unison", "legato", "glide", "short", "long", "percussive", "sustained", "swell",
    } },
    .{ .id = "space", .label = "Space", .tags = &.{
        "wide", "narrow", "dry", "wet", "spacious", "intimate",
    } },
    .{ .id = "control", .label = "Control", .tags = &.{
        "velocity", "modwheel", "aftertouch", "mpe", "macros", "xy-morph", "sequenced", "arpeggiated",
    } },
    .{ .id = "engine", .label = "Engine", .tags = &.{
        "subtractive",      "fm",      "wavetable", "granular", "spectral", "physical",
        "phase-distortion", "formant", "sample",    "neural",   "genetic",  "layered",
    } },
};

/// The facet a tag of the vocabulary belongs to; null for a free word.
pub fn facetOf(tag: []const u8) ?*const Facet {
    for (&FACETS) |*f| {
        for (f.tags) |t| {
            if (std.mem.eql(u8, t, tag)) return f;
        }
    }
    return null;
}

pub const TAG_MAX: usize = 24;
pub const TAGS_PER_PRESET_MAX: usize = 16;

/// A tag: 2 to 24 bytes of lowercase ASCII letters and digits, words
/// joined by single hyphens.
pub fn validTag(tag: []const u8) bool {
    if (tag.len < 2 or tag.len > TAG_MAX) return false;
    if (tag[0] == '-' or tag[tag.len - 1] == '-') return false;
    var last_hyphen = false;
    for (tag) |c| {
        const hyphen = c == '-';
        if (hyphen and last_hyphen) return false;
        if (!hyphen and !std.ascii.isLower(c) and !std.ascii.isDigit(c)) return false;
        last_hyphen = hyphen;
    }
    return true;
}

// ── Engines ──────────────────────────────────────────────────────────
// The engine of an oscillator (osc*_engine) as the family a preset is
// filed under: the folder of the factory bank (#184) and the short code
// its file names start with.

pub const Family = struct {
    /// Folder under presets/factory and the engine tag.
    id: []const u8,
    /// First part of a factory file name.
    code: []const u8,
    label: []const u8,
};

pub const FAMILIES = [_]Family{
    .{ .id = "subtractive", .code = "sub", .label = "Subtractive" },
    .{ .id = "fm", .code = "fm", .label = "FM" },
    .{ .id = "wavetable", .code = "wt", .label = "Wavetable" },
    .{ .id = "granular", .code = "gran", .label = "Granular" },
    .{ .id = "spectral", .code = "spec", .label = "Spectral" },
    .{ .id = "physical", .code = "phys", .label = "Physical Modeling" },
    .{ .id = "phase-distortion", .code = "pd", .label = "Phase Distortion" },
    .{ .id = "formant", .code = "fmt", .label = "Formant" },
    .{ .id = "sample", .code = "smp", .label = "Sample" },
    .{ .id = "neural", .code = "neu", .label = "Neural" },
    .{ .id = "genetic", .code = "gen", .label = "Genetic" },
};

/// The family index of an osc*_engine value: 0 to 5 are the subtractive
/// shapes (param.zig), the specialised engines start at 6.
pub fn familyOfEngine(value: f64) ?usize {
    if (!std.math.isFinite(value) or value < 0) return null;
    const v: u32 = @intFromFloat(@round(value));
    if (v < param.OSC_ENGINE_FM) return 0;
    const index = v - param.OSC_ENGINE_FM + 1;
    return if (index < FAMILIES.len) index else null;
}

pub fn familyById(id: []const u8) ?usize {
    for (FAMILIES, 0..) |f, i| {
        if (std.mem.eql(u8, f.id, id)) return i;
    }
    return null;
}

pub fn familyByCode(code: []const u8) ?usize {
    for (FAMILIES, 0..) |f, i| {
        if (std.mem.eql(u8, f.code, code)) return i;
    }
    return null;
}

const OSCS = [_][2]param.ParamID{
    .{ .osc1_engine, .osc1_level },
    .{ .osc2_engine, .osc2_level },
    .{ .osc3_engine, .osc3_level },
};

/// The engines a sound plays: of every layer that is on, every oscillator
/// with a level above zero. Bit i is FAMILIES[i].
pub fn enginesPlayed(layers: []const *const [param.PARAM_COUNT]f64) u32 {
    var bits: u32 = 0;
    for (layers, 0..) |values, layer| {
        if (layer > 0 and values[@intFromEnum(param.ParamID.layer_on)] < 0.5) continue;
        for (OSCS) |osc| {
            if (!(values[@intFromEnum(osc[1])] > 0.0)) continue;
            if (familyOfEngine(values[@intFromEnum(osc[0])])) |f| bits |= @as(u32, 1) << @intCast(f);
        }
    }
    return bits;
}

/// The family a sound is filed under: that of the loudest oscillator of
/// layer A (the first of equals); subtractive when none sounds.
pub fn primaryFamily(layer_a: *const [param.PARAM_COUNT]f64) usize {
    var best: ?usize = null;
    var best_level: f64 = 0.0;
    for (OSCS) |osc| {
        const level = layer_a[@intFromEnum(osc[1])];
        if (!(level > best_level)) continue;
        if (familyOfEngine(layer_a[@intFromEnum(osc[0])])) |f| {
            best = f;
            best_level = level;
        }
    }
    return best orelse 0;
}

// ── Names ────────────────────────────────────────────────────────────
// A factory preset has a display name and a file name made from it:
//
//   {family code}-{category}-{slug of the name}-{nnn}.wsp
//   wt-pad-glass-choir-001.wsp     "Glass Choir", wavetable, pad
//
// The display name: 3 to 32 bytes of ASCII, starting with a capital or a
// digit, words of letters, digits and ' & . ( ) - + separated by single
// spaces; no brand or model name of another maker.

pub const DISPLAY_MIN: usize = 3;
pub const DISPLAY_MAX: usize = 32;

/// Words a factory name must not carry: makers and their instruments.
pub const BLOCKED_WORDS = [_][]const u8{
    "moog", "minimoog", "roland",   "juno",    "jupiter",    "yamaha",  "dx7",           "korg",
    "ms20", "nord",     "oberheim", "prophet", "sequential", "sylenth", "omnisphere",    "tb303",
    "cs80", "waldorf",  "ppg",      "arturia", "behringer",  "kontakt", "spectrasonics", "u-he",
};
// Common words that are also product names (massive, vital, virus, serum,
// diva) are not blocked: "Massive Pad" names a sound, not a product.

pub const NameProblem = enum {
    too_short,
    too_long,
    bad_start,
    bad_character,
    double_space,
    edge_space,
    blocked_word,
};

/// What is wrong with a factory display name; null when nothing is.
pub fn checkDisplayName(name: []const u8) ?NameProblem {
    if (name.len < DISPLAY_MIN) return .too_short;
    if (name.len > DISPLAY_MAX) return .too_long;
    if (name[0] == ' ' or name[name.len - 1] == ' ') return .edge_space;
    if (!std.ascii.isUpper(name[0]) and !std.ascii.isDigit(name[0])) return .bad_start;
    var last_space = false;
    for (name) |c| {
        const space = c == ' ';
        if (space and last_space) return .double_space;
        last_space = space;
        if (std.ascii.isAlphanumeric(c) or space) continue;
        switch (c) {
            '\'', '&', '.', '(', ')', '-', '+' => {},
            else => return .bad_character,
        }
    }
    if (hasBlockedWord(name)) return .blocked_word;
    return null;
}

/// Whether a text names a maker or an instrument of one (as a word; case,
/// hyphens and spaces inside the word do not hide it: "TB-303", "Jupiter 8").
pub fn hasBlockedWord(text: []const u8) bool {
    var squeezed: [256]u8 = undefined;
    var n: usize = 0;
    // Words of letters and digits, lowercased; a hyphen joins.
    var words = std.mem.tokenizeAny(u8, text, " \t\n,;:/()&.+'\"!?");
    while (words.next()) |word| {
        n = 0;
        for (word) |c| {
            if (c == '-') continue;
            if (n == squeezed.len) break;
            squeezed[n] = std.ascii.toLower(c);
            n += 1;
        }
        const w = squeezed[0..n];
        for (BLOCKED_WORDS) |blocked| {
            var b_buf: [32]u8 = undefined;
            var bn: usize = 0;
            for (blocked) |c| {
                if (c == '-') continue;
                b_buf[bn] = c;
                bn += 1;
            }
            if (std.mem.eql(u8, w, b_buf[0..bn])) return true;
            // "jupiter8", "dx7ii": the model name followed by its number.
            if (w.len > bn and std.mem.startsWith(u8, w, b_buf[0..bn]) and std.ascii.isDigit(w[bn]) and bn >= 4) return true;
        }
    }
    return false;
}

/// The slug of a display name: lowercase letters and digits, the rest a
/// single hyphen between them. Returns the written part of `out`.
pub fn slug(name: []const u8, out: []u8) []const u8 {
    var n: usize = 0;
    var pending_hyphen = false;
    for (name) |c| {
        if (std.ascii.isAlphanumeric(c)) {
            if (pending_hyphen and n > 0 and n < out.len) {
                out[n] = '-';
                n += 1;
            }
            pending_hyphen = false;
            if (n == out.len) break;
            out[n] = std.ascii.toLower(c);
            n += 1;
        } else if (c != '\'') {
            pending_hyphen = true;
        }
    }
    return out[0..n];
}

pub const FactoryFileName = struct {
    family: usize,
    category: Category,
    slug: []const u8,
    number: u16,
};

/// The parts of a factory file name (`wt-pad-glass-choir-001.wsp`); null
/// when it does not follow the scheme.
pub fn parseFactoryFileName(file_name: []const u8) ?FactoryFileName {
    const ext = ".wsp";
    if (!std.mem.endsWith(u8, file_name, ext)) return null;
    const stem = file_name[0 .. file_name.len - ext.len];
    const first = std.mem.indexOfScalar(u8, stem, '-') orelse return null;
    const family = familyByCode(stem[0..first]) orelse return null;
    const rest = stem[first + 1 ..];
    const second = std.mem.indexOfScalar(u8, rest, '-') orelse return null;
    const category = categoryOf(rest[0..second]) orelse return null;
    const tail = rest[second + 1 ..];
    const last = std.mem.lastIndexOfScalar(u8, tail, '-') orelse return null;
    const number_text = tail[last + 1 ..];
    if (number_text.len != 3) return null;
    const number = std.fmt.parseInt(u16, number_text, 10) catch return null;
    if (number == 0) return null;
    const the_slug = tail[0..last];
    if (the_slug.len == 0) return null;
    // The slug is what `slug` makes: no hyphen at an edge, none doubled, no capital.
    var buf: [DISPLAY_MAX * 2]u8 = undefined;
    if (the_slug.len > buf.len or !std.mem.eql(u8, slug(the_slug, &buf), the_slug)) return null;
    return .{ .family = family, .category = category, .slug = the_slug, .number = number };
}

/// The factory file name of a preset, in `out`.
pub fn factoryFileName(out: []u8, family: usize, category: []const u8, name: []const u8, number: u16) ![]const u8 {
    var buf: [DISPLAY_MAX * 2]u8 = undefined;
    return std.fmt.bufPrint(out, "{s}-{s}-{s}-{d:0>3}.wsp", .{ FAMILIES[family].code, category, slug(name, &buf), number });
}

// ── For the UI ───────────────────────────────────────────────────────

/// `"categories":[{"id":…,"label":…},…],"facets":[{"id":…,"label":…,"tags":[…]},…],"families":[…]`
/// (members of an object the caller opens and closes).
pub fn writeJson(w: anytype) !void {
    try w.writeAll("\"categories\":[");
    for (CATEGORIES, 0..) |c, i| {
        if (i > 0) try w.writeByte(',');
        try w.print("{{\"id\":\"{s}\",\"label\":{f}}}", .{ c.id, std.json.fmt(c.label, .{}) });
    }
    try w.writeAll("],\"facets\":[");
    for (FACETS, 0..) |f, i| {
        if (i > 0) try w.writeByte(',');
        try w.print("{{\"id\":\"{s}\",\"label\":\"{s}\",\"tags\":[", .{ f.id, f.label });
        for (f.tags, 0..) |t, k| {
            if (k > 0) try w.writeByte(',');
            try w.print("\"{s}\"", .{t});
        }
        try w.writeAll("]}");
    }
    try w.writeAll("],\"families\":[");
    for (FAMILIES, 0..) |f, i| {
        if (i > 0) try w.writeByte(',');
        try w.print("{{\"id\":\"{s}\",\"label\":\"{s}\"}}", .{ f.id, f.label });
    }
    try w.writeByte(']');
}

// ── Tests ────────────────────────────────────────────────────────────

const testing = std.testing;

test "taxonomy: every listed tag and category id is valid, none twice (#184)" {
    for (CATEGORIES, 0..) |c, i| {
        try testing.expect(validTag(c.id));
        for (CATEGORIES[i + 1 ..]) |other| try testing.expect(!std.mem.eql(u8, c.id, other.id));
    }
    var seen: usize = 0;
    for (FACETS) |f| {
        for (f.tags) |t| {
            try testing.expect(validTag(t));
            // A tag belongs to one facet: facetOf finds the one it is in.
            try testing.expectEqualStrings(f.id, facetOf(t).?.id);
            seen += 1;
        }
    }
    try testing.expect(seen > 60);
    // Every family is an engine tag.
    for (FAMILIES) |f| try testing.expectEqualStrings("engine", facetOf(f.id).?.id);
}

test "taxonomy: tags are lowercase words joined by single hyphens" {
    try testing.expect(validTag("lo-fi"));
    try testing.expect(validTag("xy-morph"));
    try testing.expect(validTag("808"));
    try testing.expect(!validTag("Warm"));
    try testing.expect(!validTag("a"));
    try testing.expect(!validTag("-warm"));
    try testing.expect(!validTag("warm-"));
    try testing.expect(!validTag("lo--fi"));
    try testing.expect(!validTag("lo fi"));
    try testing.expect(!validTag("wärme"));
}

test "taxonomy: the engine value of an oscillator is its family" {
    for (0..6) |v| try testing.expectEqual(@as(?usize, 0), familyOfEngine(@floatFromInt(v)));
    try testing.expectEqualStrings("fm", FAMILIES[familyOfEngine(param.OSC_ENGINE_FM).?].id);
    try testing.expectEqualStrings("wavetable", FAMILIES[familyOfEngine(param.OSC_ENGINE_WAVETABLE).?].id);
    try testing.expectEqualStrings("phase-distortion", FAMILIES[familyOfEngine(param.OSC_ENGINE_PHASE_DISTORTION).?].id);
    try testing.expectEqualStrings("genetic", FAMILIES[familyOfEngine(param.OSC_ENGINE_GENETIC).?].id);
    try testing.expectEqual(@as(?usize, null), familyOfEngine(16));
    try testing.expectEqual(@as(?usize, null), familyOfEngine(-1));
    try testing.expectEqual(@as(?usize, null), familyOfEngine(std.math.nan(f64)));
}

test "taxonomy: the engines played are those of oscillators that sound, on layers that are on" {
    var a = param.ParamSnapshot.init_defaults_of(0).values;
    var b = param.ParamSnapshot.init_defaults_of(1).values;
    a[@intFromEnum(param.ParamID.osc1_engine)] = 1; // saw
    a[@intFromEnum(param.ParamID.osc1_level)] = 0.5;
    a[@intFromEnum(param.ParamID.osc2_engine)] = param.OSC_ENGINE_FM;
    a[@intFromEnum(param.ParamID.osc2_level)] = 0.9;
    a[@intFromEnum(param.ParamID.osc3_engine)] = param.OSC_ENGINE_GRANULAR;
    a[@intFromEnum(param.ParamID.osc3_level)] = 0.0; // silent: not played
    b[@intFromEnum(param.ParamID.osc1_engine)] = param.OSC_ENGINE_SAMPLE;
    b[@intFromEnum(param.ParamID.osc1_level)] = 1.0;
    const off = enginesPlayed(&.{ &a, &b });
    try testing.expectEqual(@as(u32, 0b11), off); // layer B is off
    b[@intFromEnum(param.ParamID.layer_on)] = 1;
    const on = enginesPlayed(&.{ &a, &b });
    try testing.expect(on & (@as(u32, 1) << @intCast(familyById("sample").?)) != 0);
    try testing.expect(on & (@as(u32, 1) << @intCast(familyById("granular").?)) == 0);
    // The loudest oscillator of layer A files it: FM at 0.9 over the saw at 0.5.
    try testing.expectEqualStrings("fm", FAMILIES[primaryFamily(&a)].id);
}

test "taxonomy: factory display names follow the scheme; makers' names are refused" {
    try testing.expectEqual(@as(?NameProblem, null), checkDisplayName("Glass Choir"));
    try testing.expectEqual(@as(?NameProblem, null), checkDisplayName("808 Sub (Long)"));
    try testing.expectEqual(@as(?NameProblem, null), checkDisplayName("Rock & Roll Lead"));
    try testing.expectEqual(@as(?NameProblem, .too_short), checkDisplayName("Ab"));
    try testing.expectEqual(@as(?NameProblem, .too_long), checkDisplayName("A" ** 33));
    try testing.expectEqual(@as(?NameProblem, .bad_start), checkDisplayName("glass choir"));
    try testing.expectEqual(@as(?NameProblem, .double_space), checkDisplayName("Glass  Choir"));
    try testing.expectEqual(@as(?NameProblem, .edge_space), checkDisplayName("Glass "));
    try testing.expectEqual(@as(?NameProblem, .bad_character), checkDisplayName("Glass/Choir"));
    try testing.expectEqual(@as(?NameProblem, .bad_character), checkDisplayName("Glöckchen"));
    try testing.expectEqual(@as(?NameProblem, .blocked_word), checkDisplayName("Moog Bass"));
    try testing.expectEqual(@as(?NameProblem, .blocked_word), checkDisplayName("TB-303 Acid"));
    try testing.expectEqual(@as(?NameProblem, .blocked_word), checkDisplayName("Jupiter8 Pad"));
    try testing.expectEqual(@as(?NameProblem, .blocked_word), checkDisplayName("Juno Strings"));
    // A word that only begins like one is not one.
    try testing.expectEqual(@as(?NameProblem, null), checkDisplayName("Nordic Wind"));
    try testing.expectEqual(@as(?NameProblem, null), checkDisplayName("Massive Vital Pad"));
}

test "taxonomy: factory file names are made and read back" {
    var buf: [96]u8 = undefined;
    const name = try factoryFileName(&buf, familyById("wavetable").?, "pad", "Glass Choir (Wide)", 7);
    try testing.expectEqualStrings("wt-pad-glass-choir-wide-007.wsp", name);
    const parts = parseFactoryFileName(name).?;
    try testing.expectEqualStrings("wavetable", FAMILIES[parts.family].id);
    try testing.expectEqualStrings("pad", parts.category.id);
    try testing.expectEqualStrings("glass-choir-wide", parts.slug);
    try testing.expectEqual(@as(u16, 7), parts.number);
    try testing.expectEqualStrings("rock-roll-lead", slug("Rock & Roll Lead", &buf));
    try testing.expectEqualStrings("dont-stop", slug("Don't Stop", &buf));

    try testing.expect(parseFactoryFileName("wt-pad-glass-choir-001.fb") == null);
    try testing.expect(parseFactoryFileName("xx-pad-glass-001.wsp") == null); // no such family
    try testing.expect(parseFactoryFileName("wt-drone-glass-001.wsp") == null); // no such category
    try testing.expect(parseFactoryFileName("wt-pad-glass-1.wsp") == null); // three digits
    try testing.expect(parseFactoryFileName("wt-pad-glass-000.wsp") == null); // from 1
    try testing.expect(parseFactoryFileName("wt-pad-Glass-001.wsp") == null); // lowercase slug
    try testing.expect(parseFactoryFileName("wt-pad--glass-001.wsp") == null);
    try testing.expect(parseFactoryFileName("wt-pad-001.wsp") == null); // no slug
}

test "taxonomy: the lists for the UI are one JSON object's members" {
    var out: [8192]u8 = undefined;
    var w = std.Io.Writer.fixed(&out);
    try w.writeByte('{');
    try writeJson(&w);
    try w.writeByte('}');
    const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, w.buffered(), .{});
    defer parsed.deinit();
    try testing.expectEqual(CATEGORIES.len, parsed.value.object.get("categories").?.array.items.len);
    try testing.expectEqual(FACETS.len, parsed.value.object.get("facets").?.array.items.len);
    try testing.expectEqual(FAMILIES.len, parsed.value.object.get("families").?.array.items.len);
}
