const std = @import("std");
const posix = std.posix;
const instance = @import("io/instance.zig");
const ws_auth = @import("io/ws_auth.zig");
const ui_control_client = @import("io/ui_control_client.zig");

// -- synth-ctl CLI (WP-135) ---------------------------------------------------
// Standalone binary that connects to WorldSynth's Unix Domain Socket
// and sends JSON Lines commands. A picture comes from the window, a process
// of its own, through its control server.
//
// Usage:
//   synth-ctl param <name> [value]   Set or get a parameter
//   synth-ctl metering               Read current metering levels
//   synth-ctl state                  Dump all parameters as JSON
//   synth-ctl screenshot [name]      Take a picture of the window
//   synth-ctl capture [id] [ms]      Record what the engine plays
//   synth-ctl --instance NAME ...     The engine started with --instance NAME

const SOCKET_BASE = "/tmp/synth";
const BUF_SIZE: usize = 8192;

pub fn main() !void {
    var args = std.process.args();
    _ = args.next(); // skip argv[0]

    var first = args.next() orelse {
        printUsage();
        std.process.exit(1);
    };
    // The engine of an instance (#536) has a socket of its own.
    var inst: instance.Instance = .default;
    if (std.mem.eql(u8, first, "--instance")) {
        const name = args.next() orelse "";
        inst = instance.Instance.of(name) catch {
            std.debug.print("--instance takes a name of letters, digits, _ and -, at most {d}\n", .{instance.NAME_MAX});
            std.process.exit(2);
        };
        first = args.next() orelse {
            printUsage();
            std.process.exit(1);
        };
    }
    const cmd = first;
    if (std.mem.eql(u8, cmd, "screenshot")) std.process.exit(if (screenshot(args.next() orelse "screenshot")) 0 else 1);

    // Build JSON request from CLI arguments
    var req_buf: [BUF_SIZE]u8 = undefined;
    const req_len = buildRequest(cmd, &args, &req_buf) catch {
        printUsage();
        std.process.exit(1);
    };

    // Connect to Unix socket
    const sock = try posix.socket(posix.AF.UNIX, posix.SOCK.STREAM, 0);
    defer posix.close(sock);

    var addr: posix.sockaddr.un = std.mem.zeroes(posix.sockaddr.un);
    addr.family = posix.AF.UNIX;
    var path_buf: [addr.path.len]u8 = undefined;
    const path = inst.path(&path_buf, SOCKET_BASE, ".sock") catch unreachable;
    @memcpy(addr.path[0..path.len], path);

    posix.connect(sock, @ptrCast(&addr), @sizeOf(posix.sockaddr.un)) catch {
        std.debug.print("Cannot connect to {s} — is WorldSynth running?\n", .{path});
        std.process.exit(1);
    };

    // Send request + newline
    _ = try posix.write(sock, req_buf[0..req_len]);
    _ = try posix.write(sock, "\n");

    // Read response
    var resp_buf: [BUF_SIZE]u8 = undefined;
    var total: usize = 0;
    while (total < resp_buf.len) {
        const n = posix.read(sock, resp_buf[total..]) catch break;
        if (n == 0) break;
        total += n;
        if (std.mem.indexOfScalar(u8, resp_buf[0..total], '\n') != null) break;
    }

    if (total == 0) {
        std.debug.print("No response from server\n", .{});
        std.process.exit(1);
    }

    // Output response to stdout
    const line_end = std.mem.indexOfScalar(u8, resp_buf[0..total], '\n') orelse total;
    _ = posix.write(posix.STDOUT_FILENO, resp_buf[0..line_end]) catch {};
    _ = posix.write(posix.STDOUT_FILENO, "\n") catch {};

    // Check ok field for exit code
    var fba_buf: [2048]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&fba_buf);
    if (std.json.parseFromSlice(struct { ok: bool }, fba.allocator(), resp_buf[0..line_end], .{ .ignore_unknown_fields = true })) |parsed| {
        if (!parsed.value.ok) std.process.exit(1);
    } else |_| {
        std.process.exit(1);
    }
}

fn buildRequest(cmd: []const u8, args: *std.process.ArgIterator, buf: []u8) !usize {
    var stream = std.io.fixedBufferStream(buf);
    const w = stream.writer();

    if (std.mem.eql(u8, cmd, "param")) {
        const name = args.next() orelse return error.MissingArgument;
        const value_str = args.next();
        if (value_str) |vs| {
            const value = std.fmt.parseFloat(f64, vs) catch return error.InvalidValue;
            try w.print("{{\"cmd\":\"param\",\"id\":\"{s}\",\"value\":{d}}}", .{ name, value });
        } else {
            try w.print("{{\"cmd\":\"param\",\"id\":\"{s}\"}}", .{name});
        }
    } else if (std.mem.eql(u8, cmd, "metering")) {
        try w.writeAll("{\"cmd\":\"metering\"}");
    } else if (std.mem.eql(u8, cmd, "state")) {
        try w.writeAll("{\"cmd\":\"state\"}");
    } else if (std.mem.eql(u8, cmd, "capture")) {
        // A number alone is the length.
        const given = args.next() orelse "1000";
        const id: ?[]const u8 = if (std.fmt.parseInt(u32, given, 10)) |_| null else |_| given;
        const dur = std.fmt.parseInt(u32, if (id == null) given else args.next() orelse "1000", 10) catch return error.InvalidValue;
        try w.print("{{\"cmd\":\"capture\",\"id\":{f},\"duration_ms\":{d}}}", .{ std.json.fmt(id, .{}), dur });
    } else {
        return error.UnknownCommand;
    }

    return stream.pos;
}

/// The port of the window's control server: WORLDSYNTH_UI_CTL_PORT, as the
/// window takes it, else its default.
fn windowPort() u16 {
    return std.fmt.parseInt(u16, posix.getenv("WORLDSYNTH_UI_CTL_PORT") orelse "", 10) catch 9099;
}

fn screenshot(name: []const u8) bool {
    var file_buf: [std.fs.max_path_bytes]u8 = undefined;
    const file = ws_auth.default_path(&file_buf) orelse {
        std.debug.print("No place for the engine's token (neither $XDG_CONFIG_HOME nor $HOME)\n", .{});
        return false;
    };
    const token = ws_auth.load(file) catch |err| {
        std.debug.print("The engine's token at {s}: {s}\n", .{ file, @errorName(err) });
        return false;
    };
    var answer_buf: [BUF_SIZE]u8 = undefined;
    const answer = ui_control_client.screenshot(std.heap.page_allocator, windowPort(), &token, name, &answer_buf) catch |err| {
        std.debug.print("No picture from the window at port {d} ({s}): is it open, and is it the one asked for (WORLDSYNTH_UI_CTL_PORT)?\n", .{ windowPort(), @errorName(err) });
        return false;
    };
    _ = posix.write(posix.STDOUT_FILENO, answer) catch {};
    _ = posix.write(posix.STDOUT_FILENO, "\n") catch {};
    return std.mem.indexOf(u8, answer, "\"ok\":true") != null;
}

fn printUsage() void {
    std.debug.print(
        \\Usage: synth-ctl [--instance NAME] <command> [args...]
        \\
        \\Commands:
        \\  param <name> [value]     Get or set a parameter
        \\  metering                 Read current metering levels
        \\  state                    Dump all parameters as JSON
        \\  screenshot [name]        Take a picture of the window (docs/screenshots below its directory)
        \\  capture [id] [ms]        Record what the engine plays (100 to 30000 ms); the answer names the file
        \\
        \\Examples:
        \\  synth-ctl param filter_cutoff 1000
        \\  synth-ctl param filter_cutoff
        \\  synth-ctl metering
        \\  synth-ctl state
        \\
    , .{});
}
