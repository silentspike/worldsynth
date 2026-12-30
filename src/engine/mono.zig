const std = @import("std");
const host_keys = @import("host_keys.zig");

// ── Mono and legato: the keys a layer holds, and which one sounds (#541) ──
// A layer in mono or legato plays one voice. The keys held are kept in the
// order they were struck; the one that sounds is the last, the lowest or the
// highest of them (the priority). Letting go of the key that sounds returns
// to the one the priority names among those still held, as a monophonic
// keyboard does when a trill is played.
//
// Mono starts the envelopes again from where they are with every change of
// the note that sounds ("multi trigger"); legato only when no key was held
// before ("single trigger"). Either way the voice stays: its oscillators
// keep their phase and its filters their state, and the pitch glides if a
// glide is set. In poly the keys are kept as well: a glide that is only for
// legato playing asks whether another key was held.
//
// This file decides what happens; the engine does it (voice_manager,
// voice_mod), so it can be tested on its own.

pub const Mode = enum(u2) { poly = 0, mono = 1, legato = 2 };
pub const Priority = enum(u2) { last = 0, low = 1, high = 2 };

pub fn mode_of(value: f64) Mode {
    if (!(value >= 0.5)) return .poly;
    return if (value < 1.5) .mono else .legato;
}

pub fn priority_of(value: f64) Priority {
    if (!(value >= 0.5)) return .last;
    return if (value < 1.5) .low else .high;
}

/// A key held: what it was struck with.
pub const Held = struct {
    key: u7,
    velocity: u7,
    /// The velocity to its full resolution, 0 to 1 (a host's, or MIDI's
    /// with its high-resolution prefix); below zero: velocity / 127.
    velocity_fine: f32 = -1.0,
    note_id: i32 = -1,
    /// The MPE member channel the key is held on (0xFF: none).
    channel: u8 = 0xFF,
    /// What a host calls the note.
    name: host_keys.Name = .{},
};

pub const KeyStack = struct {
    keys: [128]Held = undefined,
    count: u8 = 0,

    /// Struck: on top. A key struck again while held moves up (a keyboard
    /// that repeats its note-ons while a key is down).
    pub fn press(self: *KeyStack, held: Held) void {
        _ = self.let_go(held.key);
        self.keys[self.count] = held;
        self.count += 1;
    }

    /// Let go; false if it was not held.
    pub fn let_go(self: *KeyStack, key: u7) bool {
        for (self.keys[0..self.count], 0..) |h, i| {
            if (h.key != key) continue;
            std.mem.copyForwards(Held, self.keys[i .. self.count - 1], self.keys[i + 1 .. self.count]);
            self.count -= 1;
            return true;
        }
        return false;
    }

    pub fn holds(self: *const KeyStack, key: u7) bool {
        for (self.keys[0..self.count]) |h| if (h.key == key) return true;
        return false;
    }

    /// The key the priority names, null when none is held.
    pub fn pick(self: *const KeyStack, priority: Priority) ?Held {
        if (self.count == 0) return null;
        const held = self.keys[0..self.count];
        var best = held[held.len - 1];
        switch (priority) {
            .last => {},
            .low => for (held) |h| {
                if (h.key < best.key) best = h;
            },
            .high => for (held) |h| {
                if (h.key > best.key) best = h;
            },
        }
        return best;
    }

    pub fn clear(self: *KeyStack) void {
        self.count = 0;
    }
};

pub const Action = union(enum) {
    /// Nothing for the voices (a key that does not sound was struck or let go).
    none,
    /// A voice of its own for this key. `legato`: another key was held.
    start: struct { held: Held, legato: bool },
    /// The voice that sounds goes to this key; `retrigger`: its envelopes
    /// start again from where they are.
    move: struct { to: Held, retrigger: bool, legato: bool },
    /// The voice that sounds is let go: no key is held any more.
    release,
};

pub const Layer = struct {
    stack: KeyStack = .{},
    /// The way the layer played its last key (a change lets go what it played).
    mode: Mode = .poly,
    /// The key the layer's mono voice plays.
    sounding: ?u7 = null,
    /// The voice and the age of its note (the engine's; voice_manager).
    voice: ?u16 = null,
    age: u32 = 0,

    /// How many keys are held.
    pub fn held(self: *const Layer) u8 {
        return self.stack.count;
    }

    /// A key down or up. `alive`: the layer's voice still sounds this
    /// layer's note (it may have been taken for another, or have ended).
    /// In poly only the keys are kept.
    pub fn key(self: *Layer, on: bool, h: Held, mode: Mode, priority: Priority, alive: bool) Action {
        const was_held = self.stack.count > 0;
        if (on) {
            self.stack.press(h);
        } else if (!self.stack.let_go(h.key)) {
            // Not held here: a key let go that was struck before the
            // layer went mono, or a second note-off.
            if (mode == .poly) return .none;
            return .none;
        }
        if (mode == .poly) {
            self.sounding = null;
            return .none;
        }
        const target = self.stack.pick(priority) orelse {
            self.sounding = null;
            return if (alive) .release else .none;
        };
        if (!alive) {
            self.sounding = target.key;
            // The voice is gone while keys are held (taken for another
            // note): only a key struck brings it back.
            if (!on) return .none;
            return .{ .start = .{ .held = target, .legato = was_held } };
        }
        const same = self.sounding != null and self.sounding.? == target.key;
        if (same) {
            // The key that sounds struck again: mono starts it again, legato does nothing.
            if (on and h.key == target.key and mode == .mono)
                return .{ .move = .{ .to = target, .retrigger = true, .legato = was_held } };
            return .none;
        }
        self.sounding = target.key;
        const retrigger = mode == .mono or !was_held;
        return .{ .move = .{ .to = target, .retrigger = retrigger, .legato = was_held } };
    }

    /// Every key let go at once (all notes off, a reset).
    pub fn forget(self: *Layer) void {
        self.stack.clear();
        self.sounding = null;
    }
};

// ── Tests ─────────────────────────────────────────────────────────────

const testing = std.testing;

fn k(key: u7) Held {
    return .{ .key = key, .velocity = 100 };
}

test "mono: last priority, a trill returns to the held key, the last key up releases" {
    var l = Layer{};
    try testing.expectEqual(Action{ .start = .{ .held = k(60), .legato = false } }, l.key(true, k(60), .mono, .last, false));
    l.voice = 3;
    const up = l.key(true, k(64), .mono, .last, true);
    try testing.expect(up == .move and up.move.to.key == 64 and up.move.retrigger and up.move.legato);
    const back = l.key(false, k(64), .mono, .last, true);
    try testing.expect(back == .move and back.move.to.key == 60 and back.move.retrigger);
    try testing.expectEqual(Action.release, l.key(false, k(60), .mono, .last, true));
    try testing.expectEqual(@as(?u7, null), l.sounding);
}

test "legato: envelopes start again only from no key held" {
    var l = Layer{};
    _ = l.key(true, k(48), .legato, .last, false);
    const slide = l.key(true, k(55), .legato, .last, true);
    try testing.expect(slide == .move and !slide.move.retrigger and slide.move.legato);
    const back = l.key(false, k(55), .legato, .last, true);
    try testing.expect(back == .move and !back.move.retrigger);
    try testing.expectEqual(Action.release, l.key(false, k(48), .legato, .last, true));
    // Struck again while the voice rings out: a new phrase, from the top.
    const again = l.key(true, k(50), .legato, .last, true);
    try testing.expect(again == .move and again.move.retrigger and !again.move.legato);
}

test "mono: low and high priority hold their key while others come and go" {
    for ([_]Priority{ .low, .high }) |prio| {
        var l = Layer{};
        _ = l.key(true, k(60), .mono, prio, false);
        const other: u7 = if (prio == .low) 67 else 53;
        // A key the priority does not name: nothing changes.
        try testing.expectEqual(Action.none, l.key(true, k(other), .mono, prio, true));
        try testing.expectEqual(@as(?u7, 60), l.sounding);
        const named: u7 = if (prio == .low) 55 else 72;
        const to = l.key(true, k(named), .mono, prio, true);
        try testing.expect(to == .move and to.move.to.key == named);
        try testing.expectEqual(Action.none, l.key(false, k(other), .mono, prio, true));
        const back = l.key(false, k(named), .mono, prio, true);
        try testing.expect(back == .move and back.move.to.key == 60);
    }
}

test "mono: the sounding key struck again starts it again in mono, not in legato" {
    var l = Layer{};
    _ = l.key(true, k(60), .mono, .last, false);
    const again = l.key(true, k(60), .mono, .last, true);
    try testing.expect(again == .move and again.move.retrigger and again.move.to.key == 60);
    var g = Layer{};
    _ = g.key(true, k(60), .legato, .last, false);
    try testing.expectEqual(Action.none, g.key(true, k(60), .legato, .last, true));
}

test "poly: keys are counted, nothing else happens" {
    var l = Layer{};
    try testing.expectEqual(Action.none, l.key(true, k(60), .poly, .last, false));
    try testing.expectEqual(Action.none, l.key(true, k(64), .poly, .last, false));
    try testing.expectEqual(@as(u8, 2), l.held());
    _ = l.key(false, k(60), .poly, .last, false);
    try testing.expectEqual(@as(u8, 1), l.held());
}

test "key stack: a key struck twice is held once, at the top" {
    var s = KeyStack{};
    s.press(k(60));
    s.press(k(62));
    s.press(k(60));
    try testing.expectEqual(@as(u8, 2), s.count);
    try testing.expectEqual(@as(u7, 60), s.pick(.last).?.key);
    try testing.expect(s.let_go(60));
    try testing.expect(!s.let_go(60));
    try testing.expectEqual(@as(u7, 62), s.pick(.last).?.key);
}
