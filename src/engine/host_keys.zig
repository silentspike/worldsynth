//! The keys a host holds by name (CLAP note events). A host names a note by
//! its key, its channel and an id, and may hold one key on two channels at
//! once: two notes, each with an end, a choke and expressions of its own.
//! Inside, such a note goes the way of one on an MPE member channel: its
//! voices carry the number of its channel and key (vm.mpe_note_id), so
//! neither takes the other's. What the host calls it is kept beside.
//!
//! A key struck by MIDI outside MPE is one note, whatever its channel: a
//! keyboard that repeats its note-ons piles no voices up.

const std = @import("std");
const chord_mod = @import("../dsp/chord_memory.zig");
const engine_mod = @import("engine.zig");
const note_route = @import("note_route.zig");
const vm = @import("../dsp/voice_manager.zig");
const voice = @import("../dsp/voice.zig");

const Engine = engine_mod.Engine;
const PART_COUNT = engine_mod.PART_COUNT;

pub const CHANNELS = 16;

/// What a host calls a note (-1: not given).
pub const Name = struct {
    id: i32 = -1,
    channel: i16 = -1,
};

pub const Book = struct {
    /// The id of the note on each key and channel. Whether one is held
    /// there, Engine.mpe_keys says.
    ids: [128][CHANNELS]i32,
    /// The name of the note of a key that no channel holds by itself: one
    /// struck by MIDI, or by a host that gives no channel.
    plain: [128]Name,

    pub fn clear(self: *Book) void {
        for (&self.ids) |*of_key| of_key.* = [_]i32{-1} ** CHANNELS;
        self.plain = [_]Name{.{}} ** 128;
    }
};

fn bit_of(channel: usize) u16 {
    return @as(u16, 1) << @intCast(channel);
}

/// The channels among `held` whose note on `key` the name fits. A choke
/// wants the very id (`exact`); a note-off also lets a note go that has none.
fn named(eng: *const Engine, key: u7, name: Name, exact: bool, held: u16) u16 {
    var fits: u16 = 0;
    for (0..CHANNELS) |c| {
        if (held & bit_of(c) == 0) continue;
        if (name.channel >= 0 and name.channel != c) continue;
        if (!id_fits(name.id, eng.host_book.ids[key][c], exact)) continue;
        fits |= bit_of(c);
    }
    return fits;
}

/// The same for the note of a key no channel holds by itself. A channel it
/// does not know fits where the host names the key.
fn plain_named(eng: *const Engine, key: u7, name: Name, exact: bool, by_key: bool) bool {
    if (eng.mpe_keys[key] != 0) return false;
    const own = eng.host_book.plain[key];
    return id_fits(name.id, own.id, exact) and
        (name.channel < 0 or name.channel == own.channel or (by_key and own.channel < 0));
}

fn id_fits(given: i32, own: i32, exact: bool) bool {
    return given < 0 or given == own or (own < 0 and !exact);
}

/// Whether the host's note of this very name is held, by a key some layer plays.
pub fn holds(eng: *const Engine, key: u7, name: Name) bool {
    if (eng.key_layers[key] == 0) return false;
    if (name.channel >= 0 and name.channel < CHANNELS) {
        const c: usize = @intCast(name.channel);
        return eng.mpe_keys[key] & bit_of(c) != 0 and eng.host_book.ids[key][c] == name.id;
    }
    return eng.mpe_keys[key] == 0 and std.meta.eql(eng.host_book.plain[key], name);
}

/// Whether a key that is down can sound again by itself when its voices are
/// gone: a mono layer comes back to it, the arpeggiator, the step sequencer
/// or a chord plays from it. A poly layer does not: a note whose voice was
/// taken stays silent until its key is struck anew.
pub fn may_return(eng: *const Engine, key: u7) bool {
    for (&eng.parts, &eng.mono) |*part, *mono| {
        if (eng.key_layers[key] & (@as(u8, 1) << @intCast(part.index)) == 0) continue;
        if (part.chord_started_count[key] > 0 or part.arp.holds(key) or part.seq.keys.holds(key)) return true;
        if (mono.mode != .poly and mono.stack.holds(key)) return true;
    }
    return false;
}

/// A key struck or let go as one note, whatever its channel: by MIDI, or by
/// a host that gives no channel. It takes the key from the notes that held it.
pub fn plain_key(eng: *Engine, on: bool, key: u7, velocity: u7, name: Name) void {
    // What the pedal holds keeps its name: a choke may still end it.
    if (on or !eng.sustain_down) eng.host_book.plain[key] = if (on) name else .{};
    if (on) {
        eng.mpe_keys[key] = 0;
        eng.mpe_sustained[key] = 0;
    }
    eng.pending_name = if (on) name else .{};
    defer eng.pending_name = .{};
    eng.key_event(on, key, velocity, -1);
}

/// A key from a host that names its notes. It takes the way of every key:
/// through the chord memory and the arpeggiator when they are on, and with
/// what a struck key sets off (the velocity for the matrix, the LFOs that
/// start with a note, the mod recorder).
pub fn key_from_host(eng: *Engine, on: bool, key: u7, velocity: u7, note_id: i32, channel: i16) void {
    const name = Name{ .id = note_id, .channel = channel };
    if (!on) return let_go(eng, key, name, true);
    // MIDI has no note-on with a velocity of nothing.
    const struck = @max(@as(u7, 1), velocity);
    if (channel < 0 or channel >= CHANNELS) return plain_key(eng, true, key, struck, name);
    const c: u4 = @intCast(channel);
    eng.host_book.ids[key][c] = note_id;
    eng.mpe_sustained[key] &= ~bit_of(c);
    eng.mpe_keys[key] |= bit_of(c);
    eng.pending_name = name;
    defer eng.pending_name = .{};
    eng.key_event(true, key, struck, vm.mpe_note_id(c, key));
}

/// A note-off that names another note of the key lets nothing go: a host
/// that plays a key twice in a row may send the note-off of the first note
/// after the note-on of the second.
fn let_go(eng: *Engine, key: u7, name: Name, by_key: bool) void {
    const plain = plain_named(eng, key, name, !by_key, by_key);
    let_go_of(eng, key, named(eng, key, name, !by_key, eng.mpe_keys[key]));
    if (plain) plain_key(eng, false, key, 0, .{});
}

fn let_go_of(eng: *Engine, key: u7, channels: u16) void {
    var left = channels;
    while (left != 0) : (left &= left - 1) {
        const c: u4 = @intCast(@ctz(left));
        if (!eng.sustain_down) eng.host_book.ids[key][c] = -1;
        note_route.channel_off(eng, c, key);
    }
}

/// A note-off that names no key (CLAP: -1 is any): every key held with that
/// id, on that channel.
pub fn keys_off_from_host(eng: *Engine, note_id: i32, channel: i16) void {
    for (0..128) |k| {
        if (eng.key_layers[k] != 0) let_go(eng, @intCast(k), .{ .id = note_id, .channel = channel }, false);
    }
}

/// A note of the host is to end now, without its release (CLAP note choke).
/// A key, the id of a note and a channel name it, each that is given; none:
/// every note.
pub fn choke_from_host(eng: *Engine, key: ?u7, note_id: i32, channel: i16) void {
    const name = Name{ .id = note_id, .channel = channel };
    if (key) |k| return choke_key(eng, k, name, true);
    if (note_id < 0 and channel < 0) {
        // Every note. Not as a MIDI "all sound off": no controller was
        // moved, and MIDI learn and the controller display would take it
        // for one.
        eng.let_go_of_every_key();
        eng.voice_manager.choke(null, -1, -1);
        return;
    }
    // By its id or its channel: the keys that were pressed with them, for
    // what they started in the chord memory (a note of two chords goes on
    // for the other one) or in the arpeggiator (its voices have no name),
    // and then the voices that carry them. (A mono voice that went back to
    // the key under it carries the name of that one by then.)
    for (0..128) |k| choke_key(eng, @intCast(k), name, false);
    choke_named(eng, name);
}

/// The voices of that name end now, but those a held chord asks for.
fn choke_named(eng: *Engine, name: Name) void {
    for (&eng.voice_pool.hot, &eng.voice_pool.cold) |*hot, *cold| {
        for (0..voice.CHUNK_SIZE) |s| {
            if (!hot.active[s] or !cold.is_named(s, null, name.id, name.channel)) continue;
            const part = &eng.parts[cold.layer[s]];
            if (part.chord_asked[cold.note[s] & 0x7F] == 0) hot.env_stage[s] = .choke;
        }
    }
}

/// The notes of a key let go that are to end now. No note-off follows a
/// choke, and the pedal holds none of them; in a mono layer the key under it
/// takes the voice back.
fn let_go_now(eng: *Engine, key: u7, channels: u16, plain: bool) void {
    const pedal = eng.sustain_down;
    eng.sustain_down = false;
    defer eng.sustain_down = pedal;
    eng.mpe_sustained[key] &= ~channels;
    if (plain) eng.sustained[key] = false;
    let_go_of(eng, key, channels);
    if (plain) plain_key(eng, false, key, 0, .{});
}

fn choke_key(eng: *Engine, key: u7, name: Name, by_key: bool) void {
    // The layers the key went through a chord memory or an arpeggiator in.
    var through: u8 = 0;
    for (&eng.parts) |*part| {
        if (Engine.keys_go_through(part, key)) through |= @as(u8, 1) << @intCast(part.index);
    }
    const channels = named(eng, key, name, true, eng.mpe_keys[key] | eng.mpe_sustained[key]);
    const plain = plain_named(eng, key, name, true, by_key) and eng.key_layers[key] != 0;
    // The voices of the key that carry the name (a voice of another note of
    // the key is not let go either).
    if (through == 0) {
        let_go_now(eng, key, channels, plain);
        if (by_key) eng.voice_manager.choke(key, name.id, name.channel);
        return;
    }
    // A name the key is not held by is that of another note (or of none: a
    // key the host does not hold has no note to choke).
    if (channels == 0 and !plain) return;
    // What the key started is let go first (its chord in the chord memory,
    // the key in the arpeggiator), so that nothing goes on asking for it;
    // then its voices end now.
    var chord_notes: [PART_COUNT][chord_mod.MAX_CHORD_NOTES]u8 = undefined;
    var chord_counts: [PART_COUNT]u8 = undefined;
    for (&eng.parts, 0..) |*part, p| {
        chord_notes[p] = part.chord_started[key];
        chord_counts[p] = part.chord_started_count[key];
    }
    let_go_now(eng, key, channels, plain);
    for (&eng.parts, 0..) |*part, p| {
        const layer: u2 = @intCast(part.index);
        // A key that went straight to the voices in this layer: they end.
        if (through & (@as(u8, 1) << layer) == 0) {
            eng.voice_manager.choke_in(key, name.id, name.channel, layer);
            continue;
        }
        // Another channel holds the key, or the pedal does for it: its
        // chord, or the key in the arpeggiator, goes on.
        if (eng.mpe_keys[key] | eng.mpe_sustained[key] != 0) continue;
        // The key's own note may be part of another chord that is still held.
        if (part.chord_asked[key] == 0) eng.voice_manager.choke_in(key, -1, -1, layer);
        for (chord_notes[p][0..chord_counts[p]]) |note| {
            if (part.chord_asked[note] == 0) eng.voice_manager.choke_in(@intCast(note & 0x7F), -1, -1, layer);
        }
        if (part.arp.note_count == 0) {
            if (part.arp.sounding) |note| eng.voice_manager.choke_in(@intCast(note & 0x7F), -1, -1, layer);
        }
    }
}

/// The voice is the note of that name: what the host sends to it finds it.
pub fn name_voice(eng: *Engine, idx: voice.VoiceIndex, name: Name) void {
    if (name.channel < 0 and name.id < 0) return;
    const loc = voice.VoicePool.voice_loc(idx);
    eng.voice_pool.cold[loc.chunk].host_id[loc.slot] = name.id;
    eng.voice_pool.cold[loc.chunk].host_channel[loc.slot] = name.channel;
}
