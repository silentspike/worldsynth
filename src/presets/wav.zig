//! WAV files for the preset tool (#189): takes are written as 32-bit
//! float stereo; references are read as 16-, 24- or 32-bit PCM or 32-bit
//! float, mono or stereo (mono is given as both channels).

const std = @import("std");

pub const Error = error{ NotAWav, Unsupported, OutOfMemory, Io };

pub const Audio = struct {
    left: []f32,
    right: []f32,
    rate: u32,

    pub fn deinit(self: *Audio, allocator: std.mem.Allocator) void {
        allocator.free(self.left);
        if (self.right.ptr != self.left.ptr) allocator.free(self.right);
    }
};

/// A stereo take as a 32-bit float WAV file.
pub fn write(path: []const u8, left: []const f32, right: []const f32, rate: u32) Error!void {
    std.debug.assert(left.len == right.len);
    const file = std.fs.cwd().createFile(path, .{ .truncate = true }) catch return error.Io;
    defer file.close();
    var buf: [64 * 1024]u8 = undefined;
    var fw = file.writer(&buf);
    const w = &fw.interface;
    writeTo(w, left, right, rate) catch return error.Io;
    w.flush() catch return error.Io;
}

pub fn writeTo(w: *std.Io.Writer, left: []const f32, right: []const f32, rate: u32) !void {
    const frames: u32 = @intCast(left.len);
    const data_size: u32 = frames * 2 * 4;
    try w.writeAll("RIFF");
    try w.writeInt(u32, 4 + (8 + 16) + (8 + 4) + (8 + data_size), .little);
    try w.writeAll("WAVE");
    try w.writeAll("fmt ");
    try w.writeInt(u32, 16, .little);
    try w.writeInt(u16, 3, .little); // IEEE float
    try w.writeInt(u16, 2, .little);
    try w.writeInt(u32, rate, .little);
    try w.writeInt(u32, rate * 2 * 4, .little);
    try w.writeInt(u16, 2 * 4, .little);
    try w.writeInt(u16, 32, .little);
    try w.writeAll("fact");
    try w.writeInt(u32, 4, .little);
    try w.writeInt(u32, frames, .little);
    try w.writeAll("data");
    try w.writeInt(u32, data_size, .little);
    for (left, right) |l, r| {
        try w.writeInt(u32, @bitCast(l), .little);
        try w.writeInt(u32, @bitCast(r), .little);
    }
}

pub fn read(allocator: std.mem.Allocator, path: []const u8) Error!Audio {
    const bytes = std.fs.cwd().readFileAlloc(allocator, path, 1 << 30) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.Io,
    };
    defer allocator.free(bytes);
    return parse(allocator, bytes);
}

pub fn parse(allocator: std.mem.Allocator, bytes: []const u8) Error!Audio {
    if (bytes.len < 12 or !std.mem.eql(u8, bytes[0..4], "RIFF") or !std.mem.eql(u8, bytes[8..12], "WAVE")) return error.NotAWav;
    var at: usize = 12;
    var format_tag: u16 = 0;
    var channels: u16 = 0;
    var rate: u32 = 0;
    var bits: u16 = 0;
    var data: ?[]const u8 = null;
    while (at + 8 <= bytes.len) {
        const id = bytes[at..][0..4];
        const size = std.mem.readInt(u32, bytes[at + 4 ..][0..4], .little);
        const body_at = at + 8;
        if (body_at + size > bytes.len) return error.NotAWav;
        const body = bytes[body_at .. body_at + size];
        if (std.mem.eql(u8, id, "fmt ")) {
            if (size < 16) return error.NotAWav;
            format_tag = std.mem.readInt(u16, body[0..2], .little);
            channels = std.mem.readInt(u16, body[2..4], .little);
            rate = std.mem.readInt(u32, body[4..8], .little);
            bits = std.mem.readInt(u16, body[14..16], .little);
            // WAVE_FORMAT_EXTENSIBLE: the sub format's tag.
            if (format_tag == 0xFFFE and size >= 26) format_tag = std.mem.readInt(u16, body[24..26], .little);
        } else if (std.mem.eql(u8, id, "data")) {
            data = body;
        }
        at = body_at + size + (size & 1);
    }
    const samples = data orelse return error.NotAWav;
    if (channels != 1 and channels != 2) return error.Unsupported;
    const width: usize = switch (bits) {
        16, 24, 32 => bits / 8,
        else => return error.Unsupported,
    };
    if (format_tag == 3 and bits != 32) return error.Unsupported;
    if (format_tag != 1 and format_tag != 3) return error.Unsupported;
    const frames = samples.len / (width * channels);
    const left = try allocator.alloc(f32, frames);
    errdefer allocator.free(left);
    const right = if (channels == 2) try allocator.alloc(f32, frames) else left;
    for (0..frames) |i| {
        for (0..channels) |c| {
            const s = samples[(i * channels + c) * width ..][0..width];
            const v: f32 = if (format_tag == 3)
                @bitCast(std.mem.readInt(u32, s[0..4], .little))
            else switch (width) {
                2 => @as(f32, @floatFromInt(std.mem.readInt(i16, s[0..2], .little))) / 32768.0,
                3 => @as(f32, @floatFromInt(std.mem.readInt(i24, s[0..3], .little))) / 8388608.0,
                else => @as(f32, @floatFromInt(std.mem.readInt(i32, s[0..4], .little))) / 2147483648.0,
            };
            if (c == 0) left[i] = v else right[i] = v;
        }
    }
    return .{ .left = left, .right = right, .rate = rate };
}

test "wav: a float take written is read back to the same samples" {
    const left = [_]f32{ 0, 0.5, -0.25, 1, -1 };
    const right = [_]f32{ 0.125, -0.5, 0.75, 0, 0.3333 };
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try writeTo(&out.writer, &left, &right, 44100);
    var audio = try parse(std.testing.allocator, out.written());
    defer audio.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(u32, 44100), audio.rate);
    try std.testing.expectEqualSlices(f32, &left, audio.left);
    try std.testing.expectEqualSlices(f32, &right, audio.right);
}

test "wav: 16-bit mono PCM is read as both channels" {
    var bytes: [44 + 4]u8 = undefined;
    @memcpy(bytes[0..4], "RIFF");
    std.mem.writeInt(u32, bytes[4..8], 40, .little);
    @memcpy(bytes[8..16], "WAVEfmt ");
    std.mem.writeInt(u32, bytes[16..20], 16, .little);
    std.mem.writeInt(u16, bytes[20..22], 1, .little);
    std.mem.writeInt(u16, bytes[22..24], 1, .little);
    std.mem.writeInt(u32, bytes[24..28], 48000, .little);
    std.mem.writeInt(u32, bytes[28..32], 96000, .little);
    std.mem.writeInt(u16, bytes[32..34], 2, .little);
    std.mem.writeInt(u16, bytes[34..36], 16, .little);
    @memcpy(bytes[36..40], "data");
    std.mem.writeInt(u32, bytes[40..44], 4, .little);
    std.mem.writeInt(i16, bytes[44..46], 16384, .little);
    std.mem.writeInt(i16, bytes[46..48], -32768, .little);
    var audio = try parse(std.testing.allocator, &bytes);
    defer audio.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 2), audio.left.len);
    try std.testing.expectEqual(@as(f32, 0.5), audio.right[0]);
    try std.testing.expectEqual(@as(f32, -1), audio.left[1]);
    try std.testing.expectError(error.NotAWav, parse(std.testing.allocator, "RIFF....WAVX"));
}
