//! What the mix of each effect stood at when its card was switched off.
//!
//! An effect has no switch of its own: it is off while its mix is 0, and ON
//! has to bring back the mix it had. Each window kept that for itself, so
//! after a reload, a new connection or a click in another window ON came with
//! the default. It is kept here now, beside the sound and not in it: no
//! parameter, not in a preset or a project, gone with the engine.
//!
//! - `{"cmd":"last_mix","id":61,"val":0.35}`: the mix `id` (a layer's number)
//!   goes off, by its card or a step of undo, and stood at `val`.
//! - `{"type":"last_mix","ids":[…],"values":[…]}`: all that is known, to
//!   every client when it changes and after every whole state, which makes a
//!   window forget. What it does not name is not known. The Pusher alone
//!   sends it: of two ways one could overtake the other.
//!
//! INIT, a preset, a project and undo over one of them forget it: what the
//! effects of another sound stood at is nothing to come back to.
const std = @import("std");
const param = @import("../engine/param.zig");

/// The parameter that switches each effect (fxSwitch.ts FX_MIX_PARAM).
pub const MIXES = [_]param.ParamID{
    .fx_reverb_mix,   .fx_delay_mix,  .fx_chorus_mix,  .fx_distortion_mix,
    .fx_stereo_width, .fx_phaser_mix, .fx_formant_mix, .fx_vocoder_mix,
};
/// Closer to 0 than this an effect is off (lastOn.ts ON_ABOVE).
pub const ON_ABOVE: f64 = 0.001;
/// Every mix of every layer, at their longest.
pub const ROOM: usize = 64 + param.LAYER_COUNT * MIXES.len * 32;

pub const LastMix = struct {
    /// The bits of an f64 each; 0, a mix at which an effect is off: not known.
    /// Atomics, no lock: the host's main thread forgets, and waits for nobody.
    held: [param.LAYER_COUNT][MIXES.len]std.atomic.Value(u64) = @splat(@splat(.init(0))),
    version: std.atomic.Value(u32) = .init(0),

    /// Whether `number` is a mix and `value` one an effect is on at; kept if so.
    pub fn note(self: *LastMix, number: u32, value: f64) bool {
        const named = param.numbered(number) orelse return false;
        const k = std.mem.indexOfScalar(param.ParamID, &MIXES, named.id) orelse return false;
        const mix = param.within_range(@intFromEnum(named.id), value) orelse return false;
        if (@abs(mix) <= ON_ABOVE) return false;
        self.held[named.layer][k].store(@bitCast(mix), .release);
        _ = self.version.fetchAdd(1, .release);
        return true;
    }

    /// Another sound.
    pub fn forget(self: *LastMix) void {
        for (&self.held) |*layer| for (layer) |*mix| mix.store(0, .release);
        _ = self.version.fetchAdd(1, .release);
    }

    /// A whole state went out: whoever got it forgot what it knew.
    pub fn tell_again(self: *LastMix) void {
        _ = self.version.fetchAdd(1, .release);
    }

    pub fn format(self: *const LastMix, buf: []u8) []const u8 {
        var w = std.Io.Writer.fixed(buf);
        self.write(&w) catch return "";
        return w.buffered();
    }

    fn write(self: *const LastMix, w: *std.Io.Writer) !void {
        var ids: [param.LAYER_COUNT * MIXES.len]u32 = undefined;
        var values: [ids.len]f64 = undefined;
        var n: usize = 0;
        for (&self.held, 0..) |*mixes, layer| for (mixes, MIXES) |*mix, id| {
            const value: f64 = @bitCast(mix.load(.acquire));
            if (value == 0.0) continue;
            ids[n] = param.number_of(layer, id);
            values[n] = value;
            n += 1;
        };
        try w.writeAll("{\"type\":\"last_mix\",\"ids\":[");
        for (ids[0..n], 0..) |id, i| try w.print("{s}{d}", .{ if (i == 0) "" else ",", id });
        try w.writeAll("],\"values\":[");
        for (values[0..n], 0..) |value, i| try w.print("{s}{d}", .{ if (i == 0) "" else ",", value });
        try w.writeAll("]}");
    }
};

/// Tells the clients when it changed or has to be told again. The metering thread's.
pub const Pusher = struct {
    sent: u32 = 0,

    pub fn tick(self: *Pusher, mixes: *const LastMix, ctx: anytype, comptime send_all: anytype) void {
        // Read before the values: a change while they are written goes out with the next look.
        const version = mixes.version.load(.acquire);
        if (version == self.sent) return;
        self.sent = version;
        var buf: [ROOM]u8 = undefined;
        send_all(ctx, mixes.format(&buf));
    }
};

const testing = std.testing;

test "last mix: a mix is kept by layer, what is none is not, and another sound forgets all" {
    var mixes = LastMix{};
    var buf: [ROOM]u8 = undefined;
    const none = "{\"type\":\"last_mix\",\"ids\":[],\"values\":[]}";
    try testing.expectEqualStrings(none, mixes.format(&buf));
    try testing.expect(mixes.note(param.number_of(0, .fx_reverb_mix), 0.35));
    try testing.expect(mixes.note(param.number_of(2, .fx_reverb_mix), 0.6));
    // The width goes both ways.
    try testing.expect(mixes.note(param.number_of(0, .fx_stereo_width), -0.5));
    const kept = "{\"type\":\"last_mix\",\"ids\":[61,74,2061],\"values\":[0.35,-0.5,0.6]}";
    try testing.expectEqualStrings(kept, mixes.format(&buf));
    // Not the mix of an effect, no number of a layer, off, and no number at all.
    try testing.expect(!mixes.note(param.number_of(0, .fx_reverb_decay), 0.5));
    try testing.expect(!mixes.note(99_061, 0.5));
    try testing.expect(!mixes.note(param.number_of(0, .fx_reverb_mix), 0.0));
    try testing.expect(!mixes.note(param.number_of(0, .fx_reverb_mix), std.math.nan(f64)));
    try testing.expectEqualStrings(kept, mixes.format(&buf));
    mixes.forget();
    try testing.expectEqualStrings(none, mixes.format(&buf));
}

test "last mix: every mix of every layer has room in the message" {
    var mixes = LastMix{};
    for (0..param.LAYER_COUNT) |layer| for (MIXES) |id| {
        try testing.expect(mixes.note(param.number_of(layer, id), if (id == .fx_stereo_width) -0.12345678901234568 else 0.12345678901234568));
    };
    var buf: [ROOM]u8 = undefined;
    const text = mixes.format(&buf);
    try testing.expect(std.mem.endsWith(u8, text, "]}"));
    try testing.expectEqual(param.LAYER_COUNT * MIXES.len, std.mem.count(u8, text, "0.12345678901234568"));
}
