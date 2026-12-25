//! Filter 2 of a voice, how it stands to filter 1, and the way from one
//! arrangement to another.
//!
//! Filter 2 was switched in, out, to another type and to another place at
//! the edge of a block: a held note clicked. Now the arrangement that was
//! runs on in a copy of filter 2's state and fades out, while the new one
//! starts at rest and is given its input faded in: what it answers to a
//! sound that begins at once would be a click of its own.

const std = @import("std");
const engine_zig = @import("engine.zig");
const filter = @import("../dsp/filter.zig");
const filter_track = @import("../dsp/filter_track.zig");

const BLOCK_SIZE = engine_zig.BLOCK_SIZE;
const Buffer = [BLOCK_SIZE]f32;

/// How filter 2 stands to filter 1 (parameter filter_routing): behind it,
/// beside it on the voice, or filter 1 on the left and filter 2 on the right.
pub const Routing = enum(u2) { serial = 0, parallel = 1, split = 2 };

pub const Arrangement = struct {
    on: bool = false,
    mode: filter.Mode = .lp,
    routing: Routing = .serial,

    /// From the parameters: type 0 is off.
    pub fn from(kind: f32, routing: f64) Arrangement {
        if (!(kind > 0.5)) return .{};
        return .{
            .on = true,
            .mode = @enumFromInt(@as(u3, @intFromFloat(std.math.clamp(kind - 1.0, 0.0, 6.0)))),
            .routing = @enumFromInt(@as(u2, @intFromFloat(std.math.clamp(@round(routing), 0.0, 2.0)))),
        };
    }

    inline fn split(self: Arrangement) bool {
        return self.on and self.routing == .split;
    }
};

/// What a block does: the arrangement in effect, and while one fades into
/// the other the one that was.
pub const Block = struct {
    now: Arrangement = .{},
    before: Arrangement = .{},
    /// The fade begins with this block.
    starts: bool = false,
    /// Filter 2 runs and did not in the block before, be it that nothing
    /// sounded: what follows its controls has stood still and comes in where
    /// they stand now.
    wakes: bool = false,
    /// Samples of the fade behind this block, and of the whole; 0: none.
    pos: u32 = 0,
    len: u32 = 0,

    pub inline fn fading(self: *const Block) bool {
        return self.len > 0;
    }

    pub inline fn runs(self: *const Block) bool {
        return self.now.on or (self.fading() and self.before.on);
    }

    /// Whether a mono voice has its left from filter 1 and its right from
    /// filter 2, be it in part.
    pub inline fn splits(self: *const Block) bool {
        return self.now.split() or (self.fading() and self.before.split());
    }
};

/// The arrangement of a part from block to block.
pub const Change = struct {
    now: Arrangement = .{},
    before: Arrangement = .{},
    left: u32 = 0,
    len: u32 = 0,

    /// The block ahead. `at_rest`: nothing of the part sounds, so there is
    /// nothing to fade. What is called for during a fade is followed once
    /// the fade has run out: turned round on its way it would be a step.
    pub fn next(self: *Change, wanted: Arrangement, at_rest: bool, len: u32, frames: usize) Block {
        const ran = self.now.on or (self.left > 0 and self.before.on);
        if (at_rest) self.* = .{ .now = wanted };
        const starts = self.left == 0 and !std.meta.eql(wanted, self.now);
        if (starts) {
            self.before = self.now;
            self.now = wanted;
            self.len = len;
            self.left = len;
        }
        var block = Block{
            .now = self.now,
            .before = self.before,
            .starts = starts,
            .pos = self.len - self.left,
            .len = if (self.left > 0) self.len else 0,
        };
        block.wakes = block.runs() and !ran;
        self.left -|= @intCast(frames);
        return block;
    }
};

/// What filter 2 works on for one voice, left and right. A mono voice has a
/// right one only behind a split.
pub const Voice = struct {
    frames: usize,
    stereo: bool,
    /// In: what filter 1 gives. Out: the two filters.
    out: [2]*Buffer,
    /// What filter 1 was given; written over.
    in: [2]*Buffer,
    state: [2]*[4]f64,
    coeffs: []const filter.SvfCoeffs,
    drive: []const f32,

    fn run(v: *const Voice, a: Arrangement) void {
        if (!a.on) return;
        const channels: usize = if (v.stereo) 2 else 1;
        switch (a.routing) {
            .serial => for (v.out[0..channels], v.state[0..channels]) |out, state| v.filtered(a, out, out, state),
            // Half of each: two equal filters sound as one.
            .parallel => for (v.out[0..channels], v.in[0..channels], v.state[0..channels]) |out, in, state| {
                v.filtered(a, in, in, state);
                for (out[0..v.frames], in[0..v.frames]) |*y, two| y.* = 0.5 * (y.* + two);
            },
            // A mono voice gives the right its own copy.
            .split => v.filtered(a, if (v.stereo) v.in[1] else v.in[0], v.out[1], v.state[1]),
        }
    }

    inline fn filtered(v: *const Voice, a: Arrangement, from: *const Buffer, to: *Buffer, state: *[4]f64) void {
        engine_zig.run_filter2(from[0..v.frames], to[0..v.frames], state, v.coeffs, v.drive, a.mode);
    }
};

/// What the engine keeps for the fades of its voices.
pub fn Fades(comptime voices: usize) type {
    return struct {
        const Self = @This();

        /// Filter 2 of the arrangement that fades out, left and right.
        state: [voices][2][4]f64 = [_][2][4]f64{[_][4]f64{[_]f64{0.0} ** 4} ** 2} ** voices,
        out: [2]Buffer = undefined,
        in: [2]Buffer = undefined,

        /// A note begins: in the arrangement that fades out, too.
        pub inline fn note_begins(self: *Self, voice: usize) void {
            self.state[voice] = [_][4]f64{[_]f64{0.0} ** 4} ** 2;
        }

        /// A mono voice gets two sides in this block, before `run`: what
        /// filter 2 holds is taken to each as the sound itself is.
        pub fn part(self: *Self, voice: usize, block: *const Block, state: [2]*[4]f64, place: [2]f32) void {
            // Where the fade begins with this block, `state` is still that of
            // the arrangement that was; its copy is made in `fade`.
            to_sides(if (block.starts) block.before else block.now, state, place);
            if (block.fading() and !block.starts) to_sides(block.before, .{ &self.state[voice][0], &self.state[voice][1] }, place);
        }

        fn to_sides(a: Arrangement, state: [2]*[4]f64, place: [2]f32) void {
            // In split the right has been filter 2's all along.
            if (!a.split()) state[1].* = state[0].*;
            for (state, place) |side, p| {
                for (side) |*x| x.* *= p;
            }
        }

        /// Filter 2 over a block of a voice. `mono` is set to what a mono
        /// voice has on both sides while `v.out` holds the part that is
        /// split; true if there is such a part beside it.
        pub inline fn run(self: *Self, voice: usize, block: *const Block, v: *const Voice, mono: *Buffer) bool {
            if (!block.fading()) {
                v.run(block.now);
                return false;
            }
            return self.fade(voice, block, v, mono);
        }

        noinline fn fade(self: *Self, voice: usize, block: *const Block, v: *const Voice, mono: *Buffer) bool {
            const n = v.frames;
            const channels: usize = if (v.stereo) 2 else 1;
            if (block.starts) for (&self.state[voice], v.state) |*was, state| {
                was.* = state.*;
                state.* = [_]f64{0.0} ** 4;
            };
            for (0..channels) |c| {
                @memcpy(self.out[c][0..n], v.out[c][0..n]);
                @memcpy(self.in[c][0..n], v.in[c][0..n]);
                _ = filter_track.fade_in(v.out[c][0..n], v.out[c][0..n], block.pos, block.len);
                _ = filter_track.fade_in(v.in[c][0..n], v.in[c][0..n], block.pos, block.len);
            }
            var old = v.*;
            old.out = .{ &self.out[0], &self.out[1] };
            old.in = .{ &self.in[0], &self.in[1] };
            old.state = .{ &self.state[voice][0], &self.state[voice][1] };
            old.run(block.before);
            v.run(block.now);
            const was_split = block.before.split();
            const is_split = block.now.split();
            for (0..if (v.stereo or was_split) 2 else 1) |c| filter_track.fade_out(self.out[c][0..n], block.pos, block.len);
            if (v.stereo or was_split == is_split) {
                for (0..if (v.stereo or is_split) 2 else 1) |c| {
                    for (v.out[c][0..n], self.out[c][0..n]) |*y, o| y.* += o;
                }
                return false;
            }
            // One of the two is split and the other is one sound for both sides.
            if (is_split) {
                @memcpy(mono[0..n], self.out[0][0..n]);
            } else {
                @memcpy(mono[0..n], v.out[0][0..n]);
                for (v.out, &self.out) |out, *o| @memcpy(out[0..n], o[0..n]);
            }
            return true;
        }
    };
}

test "filter 2: what is called for during a fade is followed once the fade has run out" {
    const low = Arrangement.from(1.0, 0.0);
    const high = Arrangement.from(2.0, 1.0);
    var change = Change{};
    // Nothing sounds: no fade.
    try std.testing.expect(!change.next(low, true, 300, BLOCK_SIZE).fading());
    var got = change.next(high, false, 300, BLOCK_SIZE);
    try std.testing.expect(got.starts and got.pos == 0 and got.len == 300);
    try std.testing.expectEqual(low, got.before);
    try std.testing.expectEqual(high, got.now);
    for ([_]u32{ 128, 256 }) |pos| {
        got = change.next(.{}, false, 300, BLOCK_SIZE);
        try std.testing.expect(!got.starts and got.pos == pos);
        try std.testing.expectEqual(high, got.now);
    }
    got = change.next(.{}, false, 300, BLOCK_SIZE);
    try std.testing.expect(got.starts and got.pos == 0 and got.runs());
    try std.testing.expectEqual(high, got.before);
    for (0..2) |_| _ = change.next(.{}, false, 300, BLOCK_SIZE);
    got = change.next(.{}, false, 300, BLOCK_SIZE);
    try std.testing.expect(!got.fading() and !got.runs());
}
