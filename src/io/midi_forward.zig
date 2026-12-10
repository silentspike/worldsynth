const std = @import("std");
const alsa = @import("alsa.zig");

// ── MIDI Forwarder ──────────────────────────────────────────────────
// Reads MIDI from local ALSA rawmidi, forwards raw binary to remote
// engine via WebSocket binary frames.
//
// Low-latency design:
//   - TCP_NODELAY (Nagle disabled)
//   - Raw binary MIDI: 3 bytes per WS frame (no JSON overhead)
//   - Total WS frame: 3 payload + 2 header + 4 mask = 9 bytes on wire
//   - 0.5ms polling on rawmidi
//
// Thread model: Single thread (spawned by main.zig)

const NODELAY = 6;
const IPPROTO_TCP = 6;

pub const MidiForwarder = struct {
    midi_handle: *alsa.snd_rawmidi_t,
    stream: std.net.Stream,
    running: *std.atomic.Value(bool),

    pub const InitError = error{
        MidiOpenFailed,
        WsConnectFailed,
        WsHandshakeFailed,
    } || std.net.TcpConnectToAddressError || std.posix.WriteError || std.posix.ReadError;

    pub fn init(
        midi_card: u8,
        ws_host: []const u8,
        ws_port: u16,
        /// The engine's WebSocket token (#536); without it the engine refuses.
        token: ?[]const u8,
        running: *std.atomic.Value(bool),
    ) InitError!MidiForwarder {
        // Open ALSA rawmidi (input only)
        var midi_handle: ?*alsa.snd_rawmidi_t = null;
        var name_buf: [32]u8 = undefined;
        const name = std.fmt.bufPrint(&name_buf, "hw:{d},0,0", .{midi_card}) catch "hw:0,0,0";
        var name_z: [33]u8 = undefined;
        @memcpy(name_z[0..name.len], name);
        name_z[name.len] = 0;
        const name_ptr: [*:0]const u8 = @ptrCast(name_z[0..name.len :0]);

        const rc = alsa.snd_rawmidi_open(&midi_handle, null, name_ptr, 0);
        if (rc < 0 or midi_handle == null) {
            std.debug.print("MIDI forward: failed to open {s} (rc={})\n", .{ name, rc });
            return error.MidiOpenFailed;
        }
        _ = alsa.snd_rawmidi_nonblock(midi_handle.?, 1);
        std.debug.print("MIDI forward: opened {s}\n", .{name});

        // Connect TCP to engine
        const addr = std.net.Address.parseIp4(ws_host, ws_port) catch {
            std.debug.print("MIDI forward: cannot parse host '{s}'\n", .{ws_host});
            _ = alsa.snd_rawmidi_close(midi_handle.?);
            return error.WsConnectFailed;
        };
        const stream = std.net.tcpConnectToAddress(addr) catch |err| {
            std.debug.print("MIDI forward: TCP connect to {s}:{d} failed: {}\n", .{ ws_host, ws_port, err });
            _ = alsa.snd_rawmidi_close(midi_handle.?);
            return err;
        };

        // Disable Nagle
        const nodelay: u32 = 1;
        std.posix.setsockopt(stream.handle, IPPROTO_TCP, NODELAY, std.mem.asBytes(&nodelay)) catch {};

        // WebSocket handshake
        wsHandshake(stream, ws_host, ws_port, token) catch |err| {
            std.debug.print("MIDI forward: WebSocket handshake failed: {}\n", .{err});
            stream.close();
            _ = alsa.snd_rawmidi_close(midi_handle.?);
            return error.WsHandshakeFailed;
        };

        std.debug.print("MIDI forward: connected to {s}:{d} (binary mode)\n", .{ ws_host, ws_port });

        return .{
            .midi_handle = midi_handle.?,
            .stream = stream,
            .running = running,
        };
    }

    /// Main loop: read MIDI bytes → parse → send binary WS frames.
    pub fn run(self: *MidiForwarder) void {
        var buf: [256]u8 = undefined;
        // The same reading as the engine's own MIDI input (#536): it kept the
        // running status through system exclusive messages, and the data of
        // the Launchkey's SysEx after a note became notes no key had struck.
        var parser: alsa.RawMidiParser = .{};

        while (self.running.load(.acquire)) {
            // Drain incoming WS frames (metering broadcasts) to prevent TCP buffer bloat
            self.drainSocket();

            const n = alsa.snd_rawmidi_read(self.midi_handle, &buf, buf.len);
            if (n < 0) {
                if (n == -11) { // EAGAIN
                    std.Thread.sleep(500 * std.time.ns_per_us);
                    continue;
                }
                std.debug.print("MIDI forward: read error {}\n", .{n});
                break;
            }
            if (n == 0) {
                std.Thread.sleep(500 * std.time.ns_per_us);
                continue;
            }

            const count: usize = @intCast(n);
            for (buf[0..count]) |byte| {
                if (parser.feed(byte)) |message| self.sendMidiBinary(&message.bytes) catch {};
            }
        }

        std.debug.print("MIDI forward: thread exiting\n", .{});
    }

    pub fn deinit(self: *MidiForwarder) void {
        _ = alsa.snd_rawmidi_close(self.midi_handle);
        self.stream.close();
    }

    // ── Drain incoming data (metering broadcasts) ──────────────────────
    // Engine sends 4136-byte binary frames at 20Hz to all WS clients.
    // We discard them to prevent TCP receive buffer bloat.
    // Uses MSG_DONTWAIT to avoid blocking (socket stays blocking for writes).
    fn drainSocket(self: *MidiForwarder) void {
        var drain_buf: [8192]u8 = undefined;
        while (true) {
            const rc = std.posix.system.recvfrom(self.stream.handle, &drain_buf, drain_buf.len, 0x40, null, null); // MSG_DONTWAIT
            if (rc <= 0) break;
        }
    }

    // ── Send raw 3-byte MIDI as binary WebSocket frame ───────────────
    // Frame: [0x82, 0x83, mask[4], payload^mask[3]] = 9 bytes total
    // Note: socket is non-blocking for reads, but write() handles short writes.
    fn sendMidiBinary(self: *MidiForwarder, midi: *const [3]u8) !void {
        const mask = [4]u8{ 0x12, 0x34, 0x56, 0x78 };
        const frame = [9]u8{
            0x82, // FIN + opcode binary
            0x83, // MASK bit + length 3
            mask[0],
            mask[1],
            mask[2],
            mask[3],
            midi[0] ^ mask[0],
            midi[1] ^ mask[1],
            midi[2] ^ mask[2],
        };
        _ = try self.stream.write(&frame);
    }
};

// ── WebSocket Handshake ──────────────────────────────────────────────

fn wsHandshake(stream: std.net.Stream, host: []const u8, port: u16, token: ?[]const u8) !void {
    var req_buf: [512]u8 = undefined;
    const req = std.fmt.bufPrint(
        &req_buf,
        "GET /?token={s} HTTP/1.1\r\n" ++
            "Host: {s}:{d}\r\n" ++
            "Upgrade: websocket\r\n" ++
            "Connection: Upgrade\r\n" ++
            "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n" ++ // gitleaks:allow (the sample nonce of RFC 6455, no secret)
            "Sec-WebSocket-Version: 13\r\n" ++
            "\r\n",
        .{ token orelse "", host, port },
    ) catch return error.WsHandshakeFailed;

    _ = try stream.write(req);

    var resp: [1024]u8 = undefined;
    const n = try stream.read(&resp);
    if (n == 0) return error.WsHandshakeFailed;

    if (std.mem.indexOf(u8, resp[0..n], "101") == null) {
        std.debug.print("MIDI forward: WS handshake rejected: {s}\n", .{resp[0..@min(n, 80)]});
        return error.WsHandshakeFailed;
    }
}
