const std = @import("std");
const builtin = @import("builtin");
const param = @import("param.zig");
const Mailbox = @import("mailbox.zig").Mailbox;

// ── Microtuning (WP-124, connected in #535) ─────────────────────────
// A tuning is a scale (Scala .scl: the pitches of one period above 1/1)
// and a keyboard mapping (Scala .kbm: which key plays which degree of the
// scale, and which key sounds at which frequency). What the engine plays
// from it is a table of the 128 keys: the pitch of each in semitones (MIDI
// numbers, A4 = 69 at 440 Hz, fractional), its frequency, and whether the
// key plays at all (a mapping may leave keys out).
//
// Everything that moves a pitch works in semitones on top of the table:
// the pitch wheel, MPE bend, the glide of a mono voice from one tuned key
// to the next, vibrato. A glide between two keys of a 19-tone scale runs
// between their tuned pitches, not between 12-TET keys.
//
// Three shared parameters say where the tuning stands: the key of degree 0
// (`tuning_root`), and a reference key with its frequency (`tuning_ref_note`,
// `tuning_ref_hz`). Their defaults (60, 69, 440 Hz) with no scale loaded
// are standard tuning, and then the table is the very one the engine
// always had (midi_to_freq), bit for bit: a sound without a tuning renders
// as it did. A .kbm sets the three when it is loaded.
//
// Threads: a writer (a client of the WebSocket, the host loading a state)
// sets a tuning in the store; the store publishes it through a triple
// buffer (mailbox.zig). The audio thread takes it at the start of a block,
// reads the three parameters and builds the table again when anything of
// it changed: 128 keys, a few microseconds, no allocation.
//
// Scala's formats: https://www.huygens-fokker.org/scala/scl_format.html and
// the keyboard mapping in Scala's help ("Keyboard mappings").

/// The most degrees a scale may have (Scala has no limit; the largest
/// scales in the Scala archive in use, such as 311-EDO or the 205 of some
/// just arrays, fit).
pub const MAX_DEGREES: usize = 512;
pub const NAME_MAX: usize = 64;
pub const DESC_MAX: usize = 160;
/// The keys a frequency outside of which is not played: below 1 Hz a key
/// is no note; above 20 kHz it would alias at 44.1 kHz.
pub const MIN_HZ: f64 = 1.0;
pub const MAX_HZ: f64 = 20000.0;

/// The defaults of the three parameters: standard tuning.
pub const DEFAULT_ROOT: u7 = 60;
pub const DEFAULT_REF_NOTE: u7 = 69;
pub const DEFAULT_REF_HZ: f64 = 440.0;

// ── Scale ───────────────────────────────────────────────────────────

/// The pitches of a scale above 1/1, in cents: `cents[0]` is degree 1,
/// `cents[count - 1]` the period (the octave of most scales).
pub const Scale = struct {
    count: u16 = 0,
    cents: [MAX_DEGREES]f64 = [_]f64{0.0} ** MAX_DEGREES,

    pub fn period(self: *const Scale) f64 {
        return self.cents[self.count - 1];
    }

    /// The pitch of any degree in cents above degree 0: degree `count`
    /// is the period, -1 the last degree below 1/1 a period down.
    pub fn degree(self: *const Scale, d: i64) f64 {
        const n: i64 = self.count;
        const periods = @divFloor(d, n);
        const k: usize = @intCast(@mod(d, n));
        const within: f64 = if (k == 0) 0.0 else self.cents[k - 1];
        return @as(f64, @floatFromInt(periods)) * self.period() + within;
    }
};

/// 12-TET as a scale: what a reference other than 440 Hz at A4 tunes
/// while no scale is loaded.
pub const TWELVE: Scale = blk: {
    var s = Scale{ .count = 12 };
    for (0..12) |i| s.cents[i] = @floatFromInt((i + 1) * 100);
    break :blk s;
};

// ── Keyboard mapping ────────────────────────────────────────────────

pub const UNMAPPED: i16 = -1;

/// A Scala keyboard mapping (.kbm). `size` 0 is the linear mapping: key
/// root + n plays degree n. Otherwise the `size` entries repeat, each
/// repetition one formal octave (`octave_degree`, a degree of the scale)
/// higher; an entry is a degree or UNMAPPED. `middle`, `ref_note` and
/// `ref_hz` are what the file said; the engine plays from the parameters,
/// which loading the file sets to them.
pub const KeyMap = struct {
    size: u8 = 0,
    first: u7 = 0,
    last: u7 = 127,
    middle: u7 = DEFAULT_ROOT,
    ref_note: u7 = DEFAULT_REF_NOTE,
    ref_hz: f64 = DEFAULT_REF_HZ,
    /// 0: the scale's own period (its last degree).
    octave_degree: u16 = 0,
    map: [128]i16 = [_]i16{UNMAPPED} ** 128,
};

pub const Source = enum(u8) { none = 0, factory = 1, file = 2, text = 3, state = 4 };

/// A tuning as it is loaded: what a state keeps, what the UI is shown.
/// Zeroed it is standard tuning (no scale); the mailbox may come zeroed.
pub const Definition = struct {
    active: bool = false,
    source: Source = .none,
    scale: Scale = .{},
    has_map: bool = false,
    map: KeyMap = .{},
    name: [NAME_MAX]u8 = [_]u8{0} ** NAME_MAX,
    name_len: u8 = 0,
    description: [DESC_MAX]u8 = [_]u8{0} ** DESC_MAX,
    description_len: u8 = 0,
    map_name: [NAME_MAX]u8 = [_]u8{0} ** NAME_MAX,
    map_name_len: u8 = 0,

    pub fn name_str(self: *const Definition) []const u8 {
        return self.name[0..@min(self.name_len, NAME_MAX)];
    }
    pub fn description_str(self: *const Definition) []const u8 {
        return self.description[0..@min(self.description_len, DESC_MAX)];
    }
    pub fn map_name_str(self: *const Definition) []const u8 {
        return self.map_name[0..@min(self.map_name_len, NAME_MAX)];
    }
    pub fn set_name(self: *Definition, s: []const u8) void {
        self.name_len = copy_text(&self.name, s);
    }
    pub fn set_description(self: *Definition, s: []const u8) void {
        self.description_len = copy_text(&self.description, s);
    }
    pub fn set_map_name(self: *Definition, s: []const u8) void {
        self.map_name_len = copy_text(&self.map_name, s);
    }

    /// The formal octave of the mapping in degrees.
    fn octave_degree(self: *const Definition) i64 {
        if (self.map.octave_degree == 0) return self.scale.count;
        return self.map.octave_degree;
    }
};

/// Copy text that is shown and kept: printable ASCII and UTF-8 bytes stay,
/// control characters become spaces, a cut never splits a UTF-8 sequence.
fn copy_text(dst: []u8, src: []const u8) u8 {
    var n = @min(src.len, dst.len, 255);
    // Do not end inside a multi-byte sequence.
    if (n < src.len) {
        while (n > 0 and (src[n] & 0xC0) == 0x80) n -= 1;
    }
    for (src[0..n], 0..) |c, i| dst[i] = if (c < 0x20 or c == 0x7F) ' ' else c;
    return @intCast(n);
}

// ── Reference and the table of the keys ─────────────────────────────

pub const Reference = struct {
    root: u7 = DEFAULT_ROOT,
    ref_note: u7 = DEFAULT_REF_NOTE,
    ref_hz: f64 = DEFAULT_REF_HZ,

    /// From the three parameters as they stand (anything not a usable
    /// number is the default).
    pub fn of_values(root: f64, ref_note: f64, ref_hz: f64) Reference {
        return .{
            .root = key_of(root, DEFAULT_ROOT),
            .ref_note = key_of(ref_note, DEFAULT_REF_NOTE),
            .ref_hz = if (ref_hz == ref_hz and ref_hz >= MIN_HZ and ref_hz <= MAX_HZ) ref_hz else if (ref_hz > MAX_HZ) MAX_HZ else if (ref_hz >= 0.0 and ref_hz < MIN_HZ) MIN_HZ else DEFAULT_REF_HZ,
        };
    }

    pub fn of_snapshot(values: *const [param.PARAM_COUNT]f64) Reference {
        return of_values(
            values[@intFromEnum(param.ParamID.tuning_root)],
            values[@intFromEnum(param.ParamID.tuning_ref_note)],
            values[@intFromEnum(param.ParamID.tuning_ref_hz)],
        );
    }

    pub fn eql(a: Reference, b: Reference) bool {
        return a.root == b.root and a.ref_note == b.ref_note and a.ref_hz == b.ref_hz;
    }
};

fn key_of(v: f64, default: u7) u7 {
    if (!(v == v)) return default;
    return @intFromFloat(std.math.clamp(@round(v), 0.0, 127.0));
}

/// The 128 keys as the engine plays them.
pub const KeyTable = struct {
    /// The pitch of each key in semitones, as a MIDI number (69 = 440 Hz).
    semis: [128]f32,
    /// Its frequency in Hz.
    hz: [128]f32,
    /// Whether the key plays: a mapping may leave keys out, and a key the
    /// tuning puts outside MIN_HZ..MAX_HZ is silent.
    mapped: [128]bool,
    /// Standard tuning at the defaults: the frequencies are midi_to_freq's.
    standard: bool,

    /// Standard tuning, as the engine always had it: the frequency of each
    /// key computed as dsp/voice_manager.zig midi_to_freq computes it (in
    /// f32, at run time), the pitch the key's number. A sound without a
    /// tuning renders bit for bit as before.
    pub fn standard_table() KeyTable {
        var t: KeyTable = undefined;
        for (0..128) |k| {
            t.hz[k] = 440.0 * std.math.exp2((@as(f32, @floatFromInt(k)) - 69.0) / 12.0);
            t.semis[k] = @floatFromInt(k);
            t.mapped[k] = true;
        }
        t.standard = true;
        return t;
    }

    /// The table of a tuning at a reference.
    pub fn build(def: *const Definition, ref: Reference) KeyTable {
        if (!def.active and ref.ref_note == DEFAULT_REF_NOTE and ref.ref_hz == DEFAULT_REF_HZ) return standard_table();
        var t = standard_table();
        t.standard = false;
        const scale: *const Scale = if (def.active) &def.scale else &TWELVE;
        // The keys a .kbm retunes (first to last), and its mapping (size 0: linear).
        const range: ?*const KeyMap = if (def.active and def.has_map) &def.map else null;
        const map: ?*const KeyMap = if (range != null and def.map.size > 0) &def.map else null;
        const od: i64 = if (def.active) def.octave_degree() else 12;
        const ref_cents = key_cents(scale, map, od, ref.root, ref.ref_note) orelse
            scale.degree(@as(i64, ref.ref_note) - @as(i64, ref.root));
        for (0..128) |k| {
            const key: u7 = @intCast(k);
            const outside = if (range) |m| key < m.first or key > m.last else false;
            const cents = if (outside) null else key_cents(scale, map, od, ref.root, key);
            const c = cents orelse {
                t.mapped[k] = false;
                continue;
            };
            const hz = ref.ref_hz * std.math.exp2((c - ref_cents) / 1200.0);
            if (!(hz >= MIN_HZ and hz <= MAX_HZ)) {
                t.mapped[k] = false;
                continue;
            }
            t.hz[k] = @floatCast(hz);
            t.semis[k] = @floatCast(69.0 + 12.0 * std.math.log2(hz / 440.0));
            t.mapped[k] = true;
        }
        return t;
    }

    pub inline fn key_hz(self: *const KeyTable, key: u7) f32 {
        return self.hz[key];
    }
    pub inline fn key_semis(self: *const KeyTable, key: u7) f32 {
        return self.semis[key];
    }
    /// The frequency in f64 from the pitch (standard tuning: the key's 12-TET
    /// frequency, as the engine computed it in f64 before #535).
    pub inline fn key_hz64(self: *const KeyTable, key: u7) f64 {
        return 440.0 * std.math.exp2((@as(f64, self.semis[key]) - 69.0) / 12.0);
    }
    pub inline fn plays(self: *const KeyTable, key: u7) bool {
        return self.mapped[key];
    }

    /// How far a key stands from its 12-TET pitch, in cents (UI).
    pub fn deviation_cents(self: *const KeyTable, key: u7) f64 {
        return (@as(f64, self.semis[key]) - @as(f64, @floatFromInt(key))) * 100.0;
    }
};

/// The pitch of a key in cents above degree 0 (the root key), or null
/// where the mapping leaves the key out.
fn key_cents(scale: *const Scale, map: ?*const KeyMap, octave_degree: i64, root: u7, key: u7) ?f64 {
    const rel: i64 = @as(i64, key) - @as(i64, root);
    const m = map orelse return scale.degree(rel);
    const size: i64 = m.size;
    const idx: usize = @intCast(@mod(rel, size));
    const reps = @divFloor(rel, size);
    const entry = m.map[idx];
    if (entry < 0) return null;
    return scale.degree(entry) + @as(f64, @floatFromInt(reps)) * scale.degree(octave_degree);
}

// ── Scala .scl ──────────────────────────────────────────────────────

pub const LoadError = error{
    /// The file has no line with the number of pitches.
    MissingCount,
    /// The number of pitches is not a number.
    InvalidCount,
    /// A scale of no pitches (Scala allows it; it plays nothing).
    EmptyScale,
    TooManyDegrees,
    /// Fewer pitch lines than the count says.
    MissingPitches,
    /// A pitch line that is neither cents nor a ratio.
    InvalidPitch,
    /// A ratio that is zero or below, or divides by zero.
    InvalidRatio,
    /// The period (the last pitch) is not above 1/1.
    InvalidPeriod,
    // .kbm
    MissingMapField,
    InvalidMapField,
    MapTooLarge,
    InvalidMapEntry,
    InvalidReferenceFrequency,
};

/// What a user is told of an error (the WebSocket's answer).
pub fn error_text(err: LoadError) []const u8 {
    return switch (err) {
        error.MissingCount => "the .scl has no line with the number of pitches",
        error.InvalidCount => "the number of pitches in the .scl is not a whole number",
        error.EmptyScale => "the scale has no pitches",
        error.TooManyDegrees => "the scale has more than 512 pitches",
        error.MissingPitches => "the .scl has fewer pitches than its count says",
        error.InvalidPitch => "a pitch of the .scl is neither cents (with a '.') nor a ratio",
        error.InvalidRatio => "a ratio of the .scl is zero, negative or divides by zero",
        error.InvalidPeriod => "the last pitch of the scale (its period) is not above 1/1",
        error.MissingMapField => "the .kbm ends before its seven numbers",
        error.InvalidMapField => "a number of the .kbm is not valid (keys 0-127)",
        error.MapTooLarge => "the mapping of the .kbm has more than 128 keys",
        error.InvalidMapEntry => "an entry of the .kbm mapping is neither a degree nor 'x'",
        error.InvalidReferenceFrequency => "the reference frequency of the .kbm is not between 1 Hz and 20 kHz",
    };
}

/// Lines of a Scala file without the comments ('!' first).
const Lines = struct {
    it: std.mem.SplitIterator(u8, .scalar),

    fn init(data: []const u8) Lines {
        return .{ .it = std.mem.splitScalar(u8, data, '\n') };
    }

    /// The next line that is not a comment, trimmed; blank lines too.
    fn next_any(self: *Lines) ?[]const u8 {
        while (self.it.next()) |raw| {
            const line = std.mem.trim(u8, raw, " \t\r");
            if (line.len > 0 and line[0] == '!') continue;
            return line;
        }
        return null;
    }

    /// The next line with something on it.
    fn next(self: *Lines) ?[]const u8 {
        while (self.next_any()) |line| {
            if (line.len > 0) return line;
        }
        return null;
    }
};

/// The first word of a line (what follows a value is a comment of its own).
fn first_word(line: []const u8) []const u8 {
    const end = std.mem.indexOfAny(u8, line, " \t") orelse line.len;
    return line[0..end];
}

/// Read a .scl into `scale` and its description.
pub fn parse_scl(data: []const u8, scale: *Scale, description: *Definition) LoadError!void {
    var lines = Lines.init(data);
    // The first line that is not a comment is the description; it may be empty.
    const desc = lines.next_any() orelse return error.MissingCount;
    description.set_description(desc);
    const count_line = lines.next() orelse return error.MissingCount;
    const count = std.fmt.parseInt(usize, first_word(count_line), 10) catch return error.InvalidCount;
    if (count == 0) return error.EmptyScale;
    if (count > MAX_DEGREES) return error.TooManyDegrees;
    scale.* = .{ .count = @intCast(count) };
    var n: usize = 0;
    while (n < count) : (n += 1) {
        const line = lines.next() orelse return error.MissingPitches;
        scale.cents[n] = try parse_pitch(first_word(line));
    }
    if (!(scale.cents[count - 1] > 0.0)) return error.InvalidPeriod;
}

/// A pitch of a .scl in cents: with a '.' it is cents (a sign allowed),
/// without it a ratio, "3/2" or a whole number "2" (= 2/1).
pub fn parse_pitch(word: []const u8) LoadError!f64 {
    if (word.len == 0) return error.InvalidPitch;
    if (std.mem.indexOfScalar(u8, word, '.') != null) {
        const cents = std.fmt.parseFloat(f64, word) catch return error.InvalidPitch;
        if (!std.math.isFinite(cents)) return error.InvalidPitch;
        return cents;
    }
    const slash = std.mem.indexOfScalar(u8, word, '/');
    const num_text = if (slash) |s| word[0..s] else word;
    const den_text = if (slash) |s| word[s + 1 ..] else "1";
    const num = parse_whole(num_text) orelse return error.InvalidPitch;
    const den = parse_whole(den_text) orelse return error.InvalidPitch;
    if (num <= 0.0 or den <= 0.0) return error.InvalidRatio;
    return ratio_to_cents(num / den);
}

/// A whole number of a ratio (as f64: Scala's ratios can exceed 2^64,
/// as 3^41 / 2^64 does).
fn parse_whole(text: []const u8) ?f64 {
    if (text.len == 0) return null;
    var start: usize = 0;
    if (text[0] == '-' or text[0] == '+') start = 1;
    if (start == text.len) return null;
    for (text[start..]) |c| if (c < '0' or c > '9') return null;
    return std.fmt.parseFloat(f64, text) catch null;
}

pub fn ratio_to_cents(ratio: f64) f64 {
    return 1200.0 * std.math.log2(ratio);
}

pub fn cents_to_ratio(cents: f64) f64 {
    return std.math.exp2(cents / 1200.0);
}

// ── Scala .kbm ──────────────────────────────────────────────────────

/// Read a .kbm: map size, first and last key, middle key, reference key,
/// its frequency, the formal octave in degrees, then the entries (a degree
/// or 'x'); fewer entries than the size leave the rest unmapped.
pub fn parse_kbm(data: []const u8, map: *KeyMap) LoadError!void {
    var lines = Lines.init(data);
    var fields: [7][]const u8 = undefined;
    for (&fields) |*f| f.* = first_word(lines.next() orelse return error.MissingMapField);
    const size = std.fmt.parseInt(i64, fields[0], 10) catch return error.InvalidMapField;
    if (size < 0) return error.InvalidMapField;
    if (size > 128) return error.MapTooLarge;
    var m = KeyMap{ .size = @intCast(size) };
    m.first = try kbm_key(fields[1]);
    m.last = try kbm_key(fields[2]);
    m.middle = try kbm_key(fields[3]);
    m.ref_note = try kbm_key(fields[4]);
    const hz = std.fmt.parseFloat(f64, fields[5]) catch return error.InvalidReferenceFrequency;
    if (!(hz >= MIN_HZ and hz <= MAX_HZ)) return error.InvalidReferenceFrequency;
    m.ref_hz = hz;
    const od = std.fmt.parseInt(i64, fields[6], 10) catch return error.InvalidMapField;
    if (od < 0 or od > MAX_DEGREES * 4) return error.InvalidMapField;
    m.octave_degree = @intCast(od);
    var n: usize = 0;
    while (n < m.size) : (n += 1) {
        const line = lines.next() orelse break;
        const word = first_word(line);
        if (word.len == 1 and (word[0] == 'x' or word[0] == 'X')) {
            m.map[n] = UNMAPPED;
            continue;
        }
        const d = std.fmt.parseInt(i64, word, 10) catch return error.InvalidMapEntry;
        if (d < 0 or d > MAX_DEGREES * 4) return error.InvalidMapEntry;
        m.map[n] = @intCast(d);
    }
    map.* = m;
}

fn kbm_key(word: []const u8) LoadError!u7 {
    const v = std.fmt.parseInt(i64, word, 10) catch return error.InvalidMapField;
    if (v < 0 or v > 127) return error.InvalidMapField;
    return @intCast(v);
}

/// A tuning from the text of a .scl and, optionally, a .kbm.
pub fn definition_of(scl: []const u8, kbm: ?[]const u8, name: []const u8, map_name: []const u8, source: Source) LoadError!Definition {
    var def = Definition{ .active = true, .source = source };
    try parse_scl(scl, &def.scale, &def);
    def.set_name(name);
    if (kbm) |text| {
        try parse_kbm(text, &def.map);
        def.has_map = true;
        def.set_map_name(map_name);
    }
    return def;
}

// ── The tunings that come with the engine ───────────────────────────

pub const Factory = struct {
    name: []const u8,
    /// The .scl text; null for an equal division (`edo` steps of `period`).
    scl: ?[]const u8 = null,
    edo: u16 = 0,
    period_cents: f64 = 1200.0,
    description: []const u8 = "",
};

const SCL_JUST =
    \\Ptolemy's intense diatonic with its chromatic notes (5-limit just intonation)
    \\12
    \\16/15
    \\9/8
    \\6/5
    \\5/4
    \\4/3
    \\45/32
    \\3/2
    \\8/5
    \\5/3
    \\9/5
    \\15/8
    \\2/1
;

const SCL_PYTHAGOREAN =
    \\Pythagorean tuning from Eb to G#: pure fifths 3/2
    \\12
    \\256/243
    \\9/8
    \\32/27
    \\81/64
    \\4/3
    \\729/512
    \\3/2
    \\128/81
    \\27/16
    \\16/9
    \\243/128
    \\2/1
;

const SCL_MEANTONE =
    \\Quarter-comma meantone from Eb to G#: pure major thirds
    \\12
    \\76.049
    \\193.157
    \\310.265
    \\386.314
    \\503.422
    \\579.471
    \\696.578
    \\772.627
    \\889.735
    \\1006.843
    \\1082.892
    \\2/1
;

const SCL_WERCKMEISTER3 =
    \\Andreas Werckmeister's temperament III (1691): four fifths tempered by 1/4 comma
    \\12
    \\90.225
    \\192.180
    \\294.135
    \\390.225
    \\498.045
    \\588.270
    \\696.090
    \\792.180
    \\888.270
    \\996.090
    \\1092.180
    \\2/1
;

const SCL_KIRNBERGER3 =
    \\Johann Philipp Kirnberger's temperament III (1779)
    \\12
    \\90.225
    \\193.157
    \\294.135
    \\386.314
    \\498.045
    \\590.224
    \\696.578
    \\792.180
    \\889.735
    \\996.090
    \\1088.269
    \\2/1
;

const SCL_VALLOTTI =
    \\Francesco Antonio Vallotti's temperament: six fifths tempered by 1/6 comma
    \\12
    \\94.135
    \\196.090
    \\298.045
    \\392.180
    \\501.955
    \\592.180
    \\698.045
    \\796.090
    \\894.135
    \\1000.000
    \\1090.225
    \\2/1
;

const SCL_HARMONIC =
    \\Harmonics 8 to 16 of the overtone series
    \\8
    \\9/8
    \\10/8
    \\11/8
    \\12/8
    \\13/8
    \\14/8
    \\15/8
    \\2/1
;

/// Historical temperaments are given as Scala has them (cents to three
/// places, ratios exact); the equal divisions are built.
pub const FACTORY = [_]Factory{
    .{ .name = "Just 5-limit", .scl = SCL_JUST },
    .{ .name = "Pythagorean", .scl = SCL_PYTHAGOREAN },
    .{ .name = "Meantone 1/4-comma", .scl = SCL_MEANTONE },
    .{ .name = "Werckmeister III", .scl = SCL_WERCKMEISTER3 },
    .{ .name = "Kirnberger III", .scl = SCL_KIRNBERGER3 },
    .{ .name = "Vallotti", .scl = SCL_VALLOTTI },
    .{ .name = "Harmonic 8-16", .scl = SCL_HARMONIC },
    .{ .name = "5-EDO", .edo = 5 },
    .{ .name = "7-EDO", .edo = 7 },
    .{ .name = "10-EDO", .edo = 10 },
    .{ .name = "15-EDO", .edo = 15 },
    .{ .name = "17-EDO", .edo = 17 },
    .{ .name = "19-EDO", .edo = 19 },
    .{ .name = "22-EDO", .edo = 22 },
    .{ .name = "24-EDO", .edo = 24, .description = "Quarter tones" },
    .{ .name = "31-EDO", .edo = 31 },
    .{ .name = "41-EDO", .edo = 41 },
    .{ .name = "53-EDO", .edo = 53 },
    .{ .name = "72-EDO", .edo = 72 },
    // 13 equal steps of the tritave 3/1 (1200 log2 3 cents).
    .{ .name = "Bohlen-Pierce", .edo = 13, .period_cents = 1901.9550008653874, .description = "Bohlen-Pierce: 13 equal steps of the tritave 3/1" },
    // Wendy Carlos's scales without an octave: one step repeated.
    .{ .name = "Carlos Alpha", .edo = 1, .period_cents = 77.965, .description = "Wendy Carlos's alpha scale: steps of 77.965 cents, no octave" },
    .{ .name = "Carlos Beta", .edo = 1, .period_cents = 63.833, .description = "Wendy Carlos's beta scale: steps of 63.833 cents, no octave" },
    .{ .name = "Carlos Gamma", .edo = 1, .period_cents = 35.099, .description = "Wendy Carlos's gamma scale: steps of 35.099 cents, no octave" },
};

/// The factory tuning of a name, or null.
pub fn factory(name: []const u8) ?Definition {
    for (FACTORY) |f| {
        if (!std.mem.eql(u8, f.name, name)) continue;
        if (f.scl) |text| {
            return definition_of(text, null, f.name, "", .factory) catch unreachable;
        }
        var def = Definition{ .active = true, .source = .factory };
        def.scale.count = f.edo;
        const step = f.period_cents / @as(f64, @floatFromInt(f.edo));
        for (0..f.edo) |i| def.scale.cents[i] = step * @as(f64, @floatFromInt(i + 1));
        def.set_name(f.name);
        if (f.description.len > 0) {
            def.set_description(f.description);
        } else {
            var buf: [DESC_MAX]u8 = undefined;
            const text = std.fmt.bufPrint(&buf, "{d} equal steps of the octave", .{f.edo}) catch "";
            def.set_description(text);
        }
        return def;
    }
    return null;
}

// ── In a saved state ────────────────────────────────────────────────

pub const MAGIC = [4]u8{ 'W', 'S', 'T', 'U' };
pub const SECTION_VERSION: u16 = 1;
/// The most a section takes: magic, version, length, flags and texts,
/// every degree, the whole mapping.
pub const SECTION_MAX: usize = 10 + 4 + 3 + NAME_MAX * 2 + DESC_MAX + 2 + MAX_DEGREES * 8 + 5 + 8 + 2 + 128 * 2;

/// The section of a state: "WSTU", version, the length of what follows,
/// then active, source, has_map; the name, description and the mapping's
/// name (each a length and its bytes); the degrees (count, each f64
/// cents); the mapping (size, first, last, middle, reference key, its Hz
/// as f64, formal octave, the 128 entries as i16). Little endian. 0 where
/// `out` is too short.
pub fn write_definition(def: *const Definition, out: []u8) usize {
    if (out.len < SECTION_MAX) return 0;
    @memcpy(out[0..4], &MAGIC);
    std.mem.writeInt(u16, out[4..6], SECTION_VERSION, .little);
    var at: usize = 10;
    out[at] = @intFromBool(def.active);
    out[at + 1] = @intFromEnum(def.source);
    out[at + 2] = @intFromBool(def.has_map);
    at += 3;
    for ([_][]const u8{ def.name_str(), def.description_str(), def.map_name_str() }) |text| {
        out[at] = @intCast(text.len);
        @memcpy(out[at + 1 ..][0..text.len], text);
        at += 1 + text.len;
    }
    const count: usize = if (def.active) @min(def.scale.count, MAX_DEGREES) else 0;
    std.mem.writeInt(u16, out[at..][0..2], @intCast(count), .little);
    at += 2;
    for (def.scale.cents[0..count]) |c| {
        std.mem.writeInt(u64, out[at..][0..8], @bitCast(c), .little);
        at += 8;
    }
    const m = &def.map;
    out[at] = m.size;
    out[at + 1] = m.first;
    out[at + 2] = m.last;
    out[at + 3] = m.middle;
    out[at + 4] = m.ref_note;
    at += 5;
    std.mem.writeInt(u64, out[at..][0..8], @bitCast(m.ref_hz), .little);
    at += 8;
    std.mem.writeInt(u16, out[at..][0..2], m.octave_degree, .little);
    at += 2;
    for (m.map) |e| {
        std.mem.writeInt(i16, out[at..][0..2], e, .little);
        at += 2;
    }
    std.mem.writeInt(u32, out[6..10], @intCast(at - 10), .little);
    return at;
}

/// The length of a section at the start of `bytes`, or null where none is.
pub fn section_length(bytes: []const u8) ?usize {
    if (bytes.len < 10 or !std.mem.eql(u8, bytes[0..4], &MAGIC)) return null;
    const len = std.mem.readInt(u32, bytes[6..10], .little);
    if (bytes.len < 10 + @as(usize, len)) return null;
    return 10 + @as(usize, len);
}

/// The tuning of a section; without one (an older state) or with a broken
/// one standard tuning. Returns the bytes taken.
pub fn read_definition(bytes: []const u8, out: *Definition) usize {
    out.* = .{};
    const total = section_length(bytes) orelse return 0;
    const s = bytes[0..total];
    var at: usize = 10;
    if (at + 3 > total) return total;
    var def = Definition{};
    def.active = s[at] != 0;
    def.source = std.meta.intToEnum(Source, s[at + 1]) catch .state;
    def.has_map = s[at + 2] != 0;
    at += 3;
    var texts: [3][]const u8 = undefined;
    for (&texts) |*t| {
        if (at >= total) return total;
        const n: usize = s[at];
        if (at + 1 + n > total) return total;
        t.* = s[at + 1 ..][0..n];
        at += 1 + n;
    }
    def.set_name(texts[0]);
    def.set_description(texts[1]);
    def.set_map_name(texts[2]);
    if (at + 2 > total) return total;
    const count: usize = std.mem.readInt(u16, s[at..][0..2], .little);
    at += 2;
    if (count > MAX_DEGREES or at + count * 8 > total) return total;
    def.scale.count = @intCast(count);
    for (0..count) |i| {
        def.scale.cents[i] = @bitCast(std.mem.readInt(u64, s[at..][0..8], .little));
        at += 8;
    }
    if (at + 5 + 8 + 2 + 256 > total) return total;
    var m = KeyMap{};
    m.size = @min(s[at], 128);
    m.first = @intCast(s[at + 1] & 0x7F);
    m.last = @intCast(s[at + 2] & 0x7F);
    m.middle = @intCast(s[at + 3] & 0x7F);
    m.ref_note = @intCast(s[at + 4] & 0x7F);
    at += 5;
    m.ref_hz = @bitCast(std.mem.readInt(u64, s[at..][0..8], .little));
    at += 8;
    m.octave_degree = std.mem.readInt(u16, s[at..][0..2], .little);
    at += 2;
    for (&m.map) |*e| {
        e.* = std.mem.readInt(i16, s[at..][0..2], .little);
        at += 2;
    }
    def.map = m;
    // A tuning that would not load as a file is not taken from a state either.
    if (def.active and !valid(&def)) return total;
    out.* = def;
    return total;
}

/// What a loaded tuning always is: some degrees, a period above 1/1, finite
/// cents, a reference in range.
fn valid(def: *const Definition) bool {
    if (def.scale.count == 0 or def.scale.count > MAX_DEGREES) return false;
    for (def.scale.cents[0..def.scale.count]) |c| if (!std.math.isFinite(c)) return false;
    if (!(def.scale.period() > 0.0)) return false;
    if (def.has_map and !(def.map.ref_hz >= MIN_HZ and def.map.ref_hz <= MAX_HZ)) return false;
    return true;
}

// ── The store and the audio thread's side ───────────────────────────

pub const TuningStore = struct {
    mutex: std.Thread.Mutex = .{},
    /// The tuning as it is set: what a state saves, what the UI is shown.
    def: Definition = .{},
    box: Mailbox(Definition) = std.mem.zeroes(Mailbox(Definition)),
    /// Counts every set: a reader of the UI side sees whether anything changed.
    version: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),

    pub fn init(self: *TuningStore) void {
        self.mutex = .{};
        self.version = std.atomic.Value(u32).init(0);
    }

    /// Set a tuning (null: standard tuning). Not for the audio thread.
    pub fn set(self: *TuningStore, def: ?*const Definition) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (def) |d| self.def = d.* else self.def = .{};
        self.box.write(self.def);
        _ = self.version.fetchAdd(1, .release);
    }

    /// The tuning as it is set. Not for the audio thread.
    pub fn get(self: *TuningStore, out: *Definition) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        out.* = self.def;
    }

    /// The audio thread: a tuning set since it last looked, or null. It
    /// stays valid until the next take.
    pub fn take(self: *TuningStore) ?*const Definition {
        return self.box.take();
    }

    pub fn write_section(self: *TuningStore, out: []u8) usize {
        self.mutex.lock();
        defer self.mutex.unlock();
        return write_definition(&self.def, out);
    }

    /// Load the tuning of a section (standard tuning where there is none).
    /// Returns the bytes taken.
    pub fn read_section(self: *TuningStore, bytes: []const u8) usize {
        var def: Definition = undefined;
        const taken = read_definition(bytes, &def);
        self.set(&def);
        return taken;
    }
};

const NO_TUNING = Definition{};

/// Whether two tunings are the same (field by field: a struct's padding is not compared).
pub fn same(a: *const Definition, b: *const Definition) bool {
    if (a.active != b.active or a.source != b.source or a.has_map != b.has_map) return false;
    if (!std.mem.eql(u8, a.name_str(), b.name_str()) or !std.mem.eql(u8, a.description_str(), b.description_str()) or !std.mem.eql(u8, a.map_name_str(), b.map_name_str())) return false;
    if (a.scale.count != b.scale.count) return false;
    if (!std.mem.eql(f64, a.scale.cents[0..a.scale.count], b.scale.cents[0..b.scale.count])) return false;
    const m = &a.map;
    const n = &b.map;
    return m.size == n.size and m.first == n.first and m.last == n.last and m.middle == n.middle and
        m.ref_note == n.ref_note and m.ref_hz == n.ref_hz and m.octave_degree == n.octave_degree and std.mem.eql(i16, &m.map, &n.map);
}

/// The engine's tuning: the store the other threads write, and the table
/// the audio thread plays.
pub const Tuning = struct {
    store: TuningStore = .{},
    /// The tuning the audio thread plays (the mailbox's buffer it took last).
    playing: ?*const Definition = null,
    ref: Reference = .{},
    keys: KeyTable = undefined,

    pub fn init(self: *Tuning) void {
        self.store.init();
        self.store.def = .{};
        self.playing = null;
        self.ref = .{};
        self.keys = KeyTable.standard_table();
    }

    /// The audio thread, at the start of a block: a new tuning or a moved
    /// reference builds the table again. Returns whether it changed (notes
    /// that begin from now on play the new table; sounding ones keep theirs).
    pub fn update(self: *Tuning, values: *const [param.PARAM_COUNT]f64) bool {
        var changed = false;
        if (self.store.take()) |def| {
            self.playing = def;
            changed = true;
        }
        const ref = Reference.of_snapshot(values);
        if (!ref.eql(self.ref)) {
            self.ref = ref;
            changed = true;
        }
        if (changed) self.keys = KeyTable.build(self.playing orelse &NO_TUNING, self.ref);
        return changed;
    }
};

// ── Tests ─────────────────────────────────────────────────────────────

const testing = std.testing;

const scl_12tet =
    \\! 12-TET standard tuning
    \\12-tone equal temperament
    \\12
    \\100.000
    \\200.000
    \\300.000
    \\400.000
    \\500.000
    \\600.000
    \\700.000
    \\800.000
    \\900.000
    \\1000.000
    \\1100.000
    \\1200.000
;

fn midi_to_freq_as_engine(note: u7) f32 {
    // dsp/voice_manager.zig midi_to_freq, as the engine computes it.
    return 440.0 * std.math.exp2((@as(f32, @floatFromInt(note)) - 69.0) / 12.0);
}

fn table_of(scl: []const u8, kbm: ?[]const u8, ref: Reference) !KeyTable {
    const def = try definition_of(scl, kbm, "test", "", .text);
    return KeyTable.build(&def, ref);
}

fn cents_between(a: f64, b: f64) f64 {
    return 1200.0 * std.math.log2(a / b);
}

test "tuning: standard tuning at the defaults is midi_to_freq bit for bit, pitches the key numbers" {
    const t = KeyTable.build(&Definition{}, .{});
    try testing.expect(t.standard);
    for (0..128) |k| {
        const key: u7 = @intCast(k);
        try testing.expectEqual(midi_to_freq_as_engine(key), t.hz[k]);
        try testing.expectEqual(@as(f32, @floatFromInt(k)), t.semis[k]);
        try testing.expect(t.mapped[k]);
    }
}

test "tuning: a 12-TET .scl at A4 = 440 Hz is 12-TET within 0.001 cent on every key" {
    const t = try table_of(scl_12tet, null, .{});
    for (0..128) |k| {
        const want = 440.0 * std.math.exp2((@as(f64, @floatFromInt(k)) - 69.0) / 12.0);
        if (want < MIN_HZ or want > MAX_HZ) continue;
        try testing.expect(@abs(cents_between(t.hz[k], want)) < 0.001);
        try testing.expect(@abs(@as(f64, t.semis[k]) - @as(f64, @floatFromInt(k))) < 0.00001);
    }
}

test "tuning: A4 = 432 Hz without a scale moves every key by the same 31.77 cents" {
    const t = KeyTable.build(&Definition{}, .{ .ref_hz = 432.0 });
    try testing.expect(!t.standard);
    try testing.expectApproxEqAbs(@as(f32, 432.0), t.hz[69], 0.001);
    const shift = cents_between(432.0, 440.0);
    for (21..109) |k| {
        try testing.expectApproxEqAbs(shift, t.deviation_cents(@intCast(k)), 0.001);
    }
}

test "tuning: just intonation on C: the fifth 3/2, the third 5/4 above the root key, A4 stays 440 Hz" {
    const def = factory("Just 5-limit").?;
    const t = KeyTable.build(&def, .{});
    try testing.expectApproxEqAbs(@as(f32, 440.0), t.hz[69], 0.0005);
    // A is 5/3 above C: C4 = 264 Hz.
    try testing.expectApproxEqRel(@as(f64, 264.0), @as(f64, t.hz[60]), 1e-6);
    try testing.expectApproxEqRel(@as(f64, 264.0 * 1.5), @as(f64, t.hz[67]), 1e-6);
    try testing.expectApproxEqRel(@as(f64, 264.0 * 1.25), @as(f64, t.hz[64]), 1e-6);
    try testing.expectApproxEqRel(@as(f64, 528.0), @as(f64, t.hz[72]), 1e-6);
    try testing.expectApproxEqRel(@as(f64, 132.0), @as(f64, t.hz[48]), 1e-6);
    // The pitch of the third: 13.686 cents below 12-TET.
    try testing.expectApproxEqAbs(@as(f64, -13.686), t.deviation_cents(64) - t.deviation_cents(60), 0.001);
}

test "tuning: the root moves degree 0: just intonation on D puts 3/2 on A" {
    const def = factory("Just 5-limit").?;
    const t = KeyTable.build(&def, .{ .root = 62 });
    try testing.expectApproxEqRel(@as(f64, 1.5), @as(f64, t.hz[69]) / @as(f64, t.hz[62]), 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 440.0), t.hz[69], 0.0005);
}

test "tuning: 19-EDO plays 19 keys to the octave, each step 63.158 cents" {
    const def = factory("19-EDO").?;
    try testing.expectEqual(@as(u16, 19), def.scale.count);
    const t = KeyTable.build(&def, .{});
    try testing.expectApproxEqRel(@as(f64, 2.0), @as(f64, t.hz[60 + 19]) / @as(f64, t.hz[60]), 1e-6);
    try testing.expectApproxEqAbs(@as(f64, 1200.0 / 19.0), cents_between(t.hz[61], t.hz[60]), 0.0005);
    try testing.expectApproxEqAbs(@as(f32, 440.0), t.hz[69], 0.0005);
    // The pitch in semitones goes with the frequency.
    try testing.expectApproxEqAbs(@as(f64, 12.0 / 19.0), @as(f64, t.semis[61] - t.semis[60]), 1e-5);
}

test "tuning: Bohlen-Pierce repeats at the tritave 3/1" {
    const def = factory("Bohlen-Pierce").?;
    const t = KeyTable.build(&def, .{});
    try testing.expectApproxEqRel(@as(f64, 3.0), @as(f64, t.hz[73]) / @as(f64, t.hz[60]), 1e-6);
}

test "tuning: a scale without an octave (Carlos Alpha) steps 77.965 cents per key" {
    const def = factory("Carlos Alpha").?;
    const t = KeyTable.build(&def, .{});
    try testing.expectApproxEqAbs(@as(f64, 77.965), cents_between(t.hz[70], t.hz[69]), 0.0005);
    try testing.expectApproxEqAbs(@as(f64, 77.965 * 10.0), cents_between(t.hz[69], t.hz[59]), 0.001);
}

test "tuning: every factory tuning loads, rises key by key and puts A4 on 440 Hz" {
    for (FACTORY) |f| {
        const def = factory(f.name) orelse return error.TestUnexpectedResult;
        try testing.expect(def.active);
        try testing.expect(def.scale.count > 0);
        try testing.expect(def.name_len > 0 and def.description_len > 0);
        const t = KeyTable.build(&def, .{});
        try testing.expectApproxEqAbs(@as(f32, 440.0), t.hz[69], 0.001);
        var last: f32 = 0.0;
        for (0..128) |k| {
            if (!t.mapped[k]) continue;
            try testing.expect(t.hz[k] > last);
            last = t.hz[k];
        }
    }
    try testing.expectEqual(@as(?Definition, null), factory("no such tuning"));
}

test "scala: a whole number is a ratio (2 = 2/1), not cents; cents may be negative" {
    try testing.expectApproxEqAbs(@as(f64, 1200.0), try parse_pitch("2"), 1e-9);
    try testing.expectApproxEqAbs(@as(f64, 1901.955), try parse_pitch("3"), 0.001);
    try testing.expectApproxEqAbs(@as(f64, 701.955), try parse_pitch("3/2"), 0.001);
    try testing.expectApproxEqAbs(@as(f64, -5.5), try parse_pitch("-5.5"), 1e-12);
    try testing.expectApproxEqAbs(@as(f64, 100.0), try parse_pitch("100."), 1e-12);
    try testing.expectError(error.InvalidRatio, parse_pitch("3/0"));
    try testing.expectError(error.InvalidRatio, parse_pitch("-3/2"));
    try testing.expectError(error.InvalidPitch, parse_pitch("abc"));
    try testing.expectError(error.InvalidPitch, parse_pitch("3/2/1"));
}

test "scala: an empty description, comments between, words after the values" {
    const scl =
        \\! a comment
        \\
        \\ 3   notes follow
        \\! another comment
        \\ 5/4  major third
        \\  701.955 fifth
        \\2
        \\
    ;
    var def = Definition{};
    try parse_scl(scl, &def.scale, &def);
    try testing.expectEqual(@as(u8, 0), def.description_len);
    try testing.expectEqual(@as(u16, 3), def.scale.count);
    try testing.expectApproxEqAbs(@as(f64, 386.3137), def.scale.cents[0], 0.0001);
    try testing.expectApproxEqAbs(@as(f64, 701.955), def.scale.cents[1], 1e-9);
    try testing.expectApproxEqAbs(@as(f64, 1200.0), def.scale.cents[2], 1e-9);
}

test "scala: a broken file is an error, never a tuning" {
    var def = Definition{};
    try testing.expectError(error.MissingCount, parse_scl("", &def.scale, &def));
    try testing.expectError(error.MissingCount, parse_scl("only a description\n", &def.scale, &def));
    try testing.expectError(error.InvalidCount, parse_scl("d\nmany\n", &def.scale, &def));
    try testing.expectError(error.EmptyScale, parse_scl("d\n0\n", &def.scale, &def));
    try testing.expectError(error.TooManyDegrees, parse_scl("d\n513\n", &def.scale, &def));
    try testing.expectError(error.MissingPitches, parse_scl("d\n3\n100.0\n", &def.scale, &def));
    try testing.expectError(error.InvalidPitch, parse_scl("d\n1\nnot_a_number\n", &def.scale, &def));
    try testing.expectError(error.InvalidRatio, parse_scl("d\n1\n3/0\n", &def.scale, &def));
    try testing.expectError(error.InvalidPeriod, parse_scl("d\n2\n100.0\n-100.0\n", &def.scale, &def));
}

test "scala: 512 degrees load" {
    var text: [16 * 1024]u8 = undefined;
    var w = std.Io.Writer.fixed(&text);
    try w.writeAll("512-EDO\n512\n");
    for (1..513) |i| try w.print("{d:.6}\n", .{@as(f64, @floatFromInt(i)) * 1200.0 / 512.0});
    var def = Definition{};
    try parse_scl(w.buffered(), &def.scale, &def);
    try testing.expectEqual(@as(u16, 512), def.scale.count);
    try testing.expectApproxEqAbs(@as(f64, 1200.0), def.scale.period(), 1e-6);
}

test "kbm: a white-key mapping plays a 7-note scale on the white keys, black keys silent" {
    const scl =
        \\C major, just
        \\7
        \\9/8
        \\5/4
        \\4/3
        \\3/2
        \\5/3
        \\15/8
        \\2/1
    ;
    const kbm =
        \\! white keys
        \\12
        \\0
        \\127
        \\60
        \\69
        \\440.0
        \\7
        \\0
        \\x
        \\1
        \\x
        \\2
        \\3
        \\x
        \\4
        \\x
        \\5
        \\x
        \\6
    ;
    const t = try table_of(scl, kbm, .{});
    try testing.expectApproxEqAbs(@as(f32, 440.0), t.hz[69], 0.0005);
    try testing.expectApproxEqRel(@as(f64, 264.0), @as(f64, t.hz[60]), 1e-6);
    try testing.expectApproxEqRel(@as(f64, 264.0 * 9.0 / 8.0), @as(f64, t.hz[62]), 1e-6);
    try testing.expectApproxEqRel(@as(f64, 264.0 * 1.5), @as(f64, t.hz[67]), 1e-6);
    try testing.expectApproxEqRel(@as(f64, 528.0), @as(f64, t.hz[72]), 1e-6);
    try testing.expectApproxEqRel(@as(f64, 132.0 * 15.0 / 8.0), @as(f64, t.hz[59]), 1e-6);
    for ([_]u7{ 61, 63, 66, 68, 70, 73, 58 }) |black| try testing.expect(!t.mapped[black]);
    for ([_]u7{ 60, 62, 64, 65, 67, 69, 71, 72 }) |white| try testing.expect(t.mapped[white]);
}

test "kbm: keys outside first and last are silent; the linear mapping (size 0) plays every key" {
    const kbm =
        \\0
        \\36
        \\96
        \\60
        \\69
        \\440.0
        \\0
    ;
    const t = try table_of(scl_12tet, kbm, .{});
    try testing.expect(!t.mapped[35]);
    try testing.expect(t.mapped[36]);
    try testing.expect(t.mapped[96]);
    try testing.expect(!t.mapped[97]);
}

test "kbm: a broken mapping is an error" {
    var m = KeyMap{};
    try testing.expectError(error.MissingMapField, parse_kbm("12\n0\n127\n", &m));
    try testing.expectError(error.InvalidMapField, parse_kbm("12\n0\n128\n60\n69\n440\n12\n", &m));
    try testing.expectError(error.MapTooLarge, parse_kbm("129\n0\n127\n60\n69\n440\n12\n", &m));
    try testing.expectError(error.InvalidReferenceFrequency, parse_kbm("12\n0\n127\n60\n69\n0\n12\n", &m));
    try testing.expectError(error.InvalidMapEntry, parse_kbm("2\n0\n127\n60\n69\n440\n12\n0\ny\n", &m));
}

test "tuning: keys the tuning puts beyond 20 kHz or below 1 Hz are silent" {
    const def = try definition_of("one octave a key\n1\n2/1\n", null, "x", "", .text);
    const t = KeyTable.build(&def, .{});
    try testing.expect(t.mapped[69]);
    try testing.expect(t.mapped[74]); // 440 * 32 = 14080 Hz
    try testing.expect(!t.mapped[75]); // 28160 Hz
    try testing.expect(t.mapped[61]); // 1.72 Hz
    try testing.expect(!t.mapped[60]); // 0.86 Hz
}

test "tuning: a state section keeps the tuning exactly; an older state is standard tuning" {
    var def = try definition_of(
        \\Seven
        \\7
        \\9/8
        \\5/4
        \\4/3
        \\3/2
        \\5/3
        \\15/8
        \\2/1
    , "7\n0\n127\n62\n69\n432.5\n7\n0\n1\n2\nx\n4\n5\n6\n", "seven.scl", "seven.kbm", .file);
    def.set_description("Seven ä notes");
    var buf: [SECTION_MAX]u8 = undefined;
    const n = write_definition(&def, &buf);
    try testing.expect(n > 0 and n <= SECTION_MAX);
    var back: Definition = undefined;
    try testing.expectEqual(n, read_definition(buf[0..n], &back));
    try testing.expect(same(&def, &back));
    try testing.expectEqualStrings("Seven ä notes", back.description_str());
    try testing.expectEqual(@as(f64, 432.5), back.map.ref_hz);
    try testing.expectEqual(@as(i16, UNMAPPED), back.map.map[3]);
    // None: standard tuning.
    try testing.expectEqual(@as(usize, 0), read_definition("", &back));
    try testing.expect(!back.active);
    // A section with a period of 0 is not taken.
    def.scale.cents[6] = 0.0;
    const m = write_definition(&def, &buf);
    _ = read_definition(buf[0..m], &back);
    try testing.expect(!back.active);
}

test "tuning: the audio thread takes a new tuning once and builds the table on a moved reference only" {
    const t = try testing.allocator.create(Tuning);
    defer testing.allocator.destroy(t);
    t.* = .{};
    t.init();
    var values = [_]f64{0.0} ** param.PARAM_COUNT;
    values[@intFromEnum(param.ParamID.tuning_root)] = 60.0;
    values[@intFromEnum(param.ParamID.tuning_ref_note)] = 69.0;
    values[@intFromEnum(param.ParamID.tuning_ref_hz)] = 440.0;
    try testing.expect(!t.update(&values));
    try testing.expect(t.keys.standard);
    const def = factory("19-EDO").?;
    t.store.set(&def);
    try testing.expect(t.update(&values));
    try testing.expect(!t.keys.standard);
    try testing.expectApproxEqAbs(@as(f64, 1200.0 / 19.0), cents_between(t.keys.hz[70], t.keys.hz[69]), 0.0005);
    try testing.expect(!t.update(&values));
    values[@intFromEnum(param.ParamID.tuning_ref_hz)] = 415.0;
    try testing.expect(t.update(&values));
    try testing.expectApproxEqAbs(@as(f32, 415.0), t.keys.hz[69], 0.0005);
    t.store.set(null);
    values[@intFromEnum(param.ParamID.tuning_ref_hz)] = 440.0;
    try testing.expect(t.update(&values));
    try testing.expect(t.keys.standard);
}

test "tuning: parameters out of range or NaN are the defaults" {
    const r = Reference.of_values(std.math.nan(f64), 200.0, std.math.nan(f64));
    try testing.expectEqual(DEFAULT_ROOT, r.root);
    try testing.expectEqual(@as(u7, 127), r.ref_note);
    try testing.expectEqual(DEFAULT_REF_HZ, r.ref_hz);
    try testing.expectEqual(MAX_HZ, Reference.of_values(60, 69, 1e9).ref_hz);
}

test "benchmark: microtuning table and lookup" {
    const def = factory("31-EDO").?;
    var timer = try std.time.Timer.start();
    var sink: f32 = 0.0;
    const builds = 1000;
    for (0..builds) |i| {
        const t = KeyTable.build(&def, .{ .ref_hz = 440.0 + @as(f64, @floatFromInt(i % 7)) });
        sink += t.hz[i % 128];
    }
    const build_us = @as(f64, @floatFromInt(timer.read())) / builds / 1000.0;
    const t = KeyTable.build(&def, .{});
    timer.reset();
    for (0..100_000) |i| sink += t.key_hz(@intCast(i % 128));
    const lookup_ns = @as(f64, @floatFromInt(timer.read())) / 100_000.0;
    std.mem.doNotOptimizeAway(sink);
    timer.reset();
    var parsed: f64 = 0.0;
    for (0..1000) |_| {
        const d = factory("Werckmeister III").?;
        parsed += d.scale.period();
    }
    std.mem.doNotOptimizeAway(parsed);
    const parse_us = @as(f64, @floatFromInt(timer.read())) / 1000.0 / 1000.0;
    std.debug.print("\n  [#535] Microtuning: table {d:.2} us (one change of tuning or reference), lookup {d:.2} ns, .scl parse {d:.2} us (mode={s})\n", .{ build_us, lookup_ns, parse_us, @tagName(builtin.mode) });
    // A change rebuilds within a block's 2.9 ms at a small share of it.
    const build_budget_us: f64 = switch (builtin.mode) {
        .Debug => 200.0,
        else => 30.0,
    };
    try testing.expect(build_us < build_budget_us);
}
