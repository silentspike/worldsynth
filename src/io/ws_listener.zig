//! The life of a listener of the websocket library: started, known to be up and alone on its port, and ended before its server is freed. For the engine's server and for the window's control server.

const std = @import("std");

const log = std.log.scoped(.ws_listener);

/// No descriptor: the slot of a listener that is not up.
pub const NOT_LISTENING: std.posix.fd_t = -1;

pub const Listener = struct {
    thread: ?std.Thread = null,
    /// Set by the listener thread when it fails, under the library's lock.
    failed: bool = false,
    /// The reading ends of the library's stop pipes (findStopReaders).
    stop_readers: [MAX_STOP_PIPES]std.posix.fd_t = [_]std.posix.fd_t{NOT_LISTENING} ** MAX_STOP_PIPES,

    const MAX_STOP_PIPES: usize = 16;

    /// `server` listens for `app` in a thread of its own. Returns once it is
    /// up; an error when it is not (its port is taken), and nothing runs then.
    ///
    /// The library's listener binds in its thread: a port taken there
    /// (AddressInUse) ends the thread. Its slots for what stop() closes are
    /// filled only by a listener that is up; marked here, a failed one is
    /// known, and stop() is not left to close descriptors that were never its
    /// own (a panic in std.posix.close). The library's listenInNewThread is
    /// not used: it waits once on its condition, without asking what it waits
    /// for, so a wake-up without a signal returned before the listener was
    /// up. The listener was then taken for failed and joined while it went on
    /// listening, and the host hung. Here the wait asks: up, or its thread
    /// has failed.
    ///
    /// The library sets SO_REUSEPORT on its socket: a second listener of the
    /// same user (another WorldSynth, plugin or standalone, or another
    /// window) binds the same port without an error, and the kernel then
    /// hands each connection to either; a client would talk to the wrong
    /// instance. Whether a port is taken is therefore asked of the kernel's
    /// table of listeners: none on it before, only this one after (two
    /// started at once both see two and both fail). A bind of our own cannot
    /// ask it: without SO_REUSEADDR it fails on the TIME_WAIT of a restarted
    /// server's own connections, with it on those as well.
    pub fn start(self: *Listener, server: anytype, app: anytype) !void {
        const port = server.config.port;
        const address = server.config.address;
        if (port != 0) if (listenersOn(address, port)) |n| if (n > 0) {
            log.warn("WebSocket port {d} is taken ({d} listening on it)", .{ port, n });
            return error.ListenFailed;
        };
        for (server._signals) |*fd| fd.* = NOT_LISTENING;
        self.failed = false;
        const thread = std.Thread.spawn(.{}, listenAndTell, .{ self, server, app }) catch |err| {
            log.err("WebSocket server failed to start: {}", .{err});
            return err;
        };
        if (!awaitListening(&server._mut, &server._cond, server._signals, &self.failed)) {
            // Its thread has ended (it says so last): the join returns.
            thread.join();
            // A warning: the caller decides (the plugin's window takes
            // another port, the standalone says the server failed).
            log.warn("WebSocket server could not listen on port {d} (taken)", .{port});
            return error.ListenFailed;
        }
        self.thread = thread;
        // The library's stop pipes are made without O_CLOEXEC: a program
        // started after this (the plugin's window, the standalone's UI)
        // inherited their writing ends, stop() closed only its own, the
        // listener never heard it and the host hung in deactivate while the
        // window was open. Kept from every program started from here on.
        // Between their making (in the listener's thread) and this a program
        // another thread of the host starts can still get them: a leak, not a
        // hang (stop closes them and the listener hears it), the known limit
        // while the library is not ours. The plugin's own programs close
        // everything from fd 3 (spawn_clean).
        for (server._signals) |fd| keepFromPrograms(fd);
        self.findStopReaders(server._signals);
        for (self.stop_readers) |fd| keepFromPrograms(fd);
        if (port != 0) if (listenersOn(address, port)) |n| if (n > 1) {
            log.warn("WebSocket port {d} is shared with another listener ({d}): another is taken", .{ port, n });
            self.stop(server);
            return error.ListenFailed;
        };
    }

    /// End `server`'s listener and join it. After this nothing of it runs,
    /// and `server.deinit()` may free what it used. Nothing to do for one
    /// never started or stopped already: the library's stop would close its
    /// listening socket a second time.
    ///
    /// The library's stop() closes the listening socket and then waits on a
    /// condition that its listener signals when it has finished. Nothing
    /// guards that hand-over: the listener usually finishes first, the signal
    /// is gone before stop() waits, and stop() never returned. The engine
    /// then hung in its shutdown with the audio device still open. So stop()
    /// runs in a thread of its own, the listener is joined here, and the
    /// condition is signalled until stop() has come back.
    pub fn stop(self: *Listener, server: anytype) void {
        const listening = self.thread orelse return;
        self.thread = null;
        var stopped = std.atomic.Value(bool).init(false);
        const stopper = std.Thread.spawn(.{}, stopLibrary, .{ server, &stopped }) catch null;
        if (stopper == null) server.stop();
        listening.join();
        if (stopper) |t| {
            while (!stopped.load(.acquire)) {
                server._cond.signal();
                std.Thread.sleep(std.time.ns_per_ms);
            }
            t.join();
        }
        // Its worker has ended with the listener: nothing watches these now.
        for (&self.stop_readers) |*fd| {
            if (fd.* != NOT_LISTENING) std.posix.close(fd.*);
            fd.* = NOT_LISTENING;
        }
    }

    fn stopLibrary(server: anytype, stopped: *std.atomic.Value(bool)) void {
        server.stop();
        stopped.store(true, .release);
    }

    /// The listener thread: the library's listen, and if it fails, the one
    /// waiting in start is told so (under the library's lock, which its
    /// wait releases).
    fn listenAndTell(self: *Listener, server: anytype, app: anytype) void {
        server.listen(app) catch |err| {
            log.warn("WebSocket listener ended: {}", .{err});
            server._mut.lock();
            defer server._mut.unlock();
            self.failed = true;
            server._cond.broadcast();
        };
    }

    /// The library keeps only the writing end of each stop pipe. The reading
    /// end it hands to its worker, which watches it and never closes it: one
    /// descriptor lost in the host with every deactivate, and inherited by
    /// every program started. Found by the pipe's name in this process's
    /// table of descriptors; `stop` closes it.
    fn findStopReaders(self: *Listener, writers: []const std.posix.fd_t) void {
        var dir = std.fs.openDirAbsolute("/proc/self/fd", .{ .iterate = true }) catch return;
        defer dir.close();
        for (writers, 0..) |writer, i| {
            if (i >= self.stop_readers.len or writer < 0) break;
            var own_buf: [64]u8 = undefined;
            const own = pipeName(dir, writer, &own_buf) orelse continue;
            var it = dir.iterate();
            while (it.next() catch null) |entry| {
                const fd = std.fmt.parseInt(std.posix.fd_t, entry.name, 10) catch continue;
                if (fd == writer) continue;
                var buf: [64]u8 = undefined;
                const name = pipeName(dir, fd, &buf) orelse continue;
                if (std.mem.eql(u8, name, own)) self.stop_readers[i] = fd;
            }
        }
    }
};

/// Wait under `mutex` until the listener is up (its first slot holds a
/// descriptor: true) or its thread has failed (false). A wake-up that
/// is neither waits again: a condition may wake without a signal, and
/// a signal may be meant for another waiter.
pub fn awaitListening(mutex: *std.Thread.Mutex, cond: *std.Thread.Condition, signals: []const std.posix.fd_t, failed: *const bool) bool {
    mutex.lock();
    defer mutex.unlock();
    while (true) {
        if (signals[0] != NOT_LISTENING) return true;
        if (failed.*) return false;
        cond.wait(mutex);
    }
}

/// FD_CLOEXEC on `fd`: a program this process starts does not inherit it.
fn keepFromPrograms(fd: std.posix.fd_t) void {
    if (fd < 0) return;
    const flags = std.posix.fcntl(fd, std.posix.F.GETFD, 0) catch return;
    _ = std.posix.fcntl(fd, std.posix.F.SETFD, flags | std.posix.FD_CLOEXEC) catch {};
}

/// "pipe:[inode]" of a descriptor in `table` (/proc/self/fd); null for
/// anything else, and for one another thread has closed meanwhile.
pub fn pipeName(table: std.fs.Dir, fd: std.posix.fd_t, buf: *[64]u8) ?[]const u8 {
    var number: [16]u8 = undefined;
    const entry = std.fmt.bufPrint(&number, "{d}", .{fd}) catch return null;
    // Another descriptor's path can be longer than `buf`: the link is cut there, and is no pipe.
    const name = table.readLink(entry, buf) catch return null;
    return if (std.mem.startsWith(u8, name, "pipe:[")) name else null;
}

/// The sockets listening on TCP `port` that would take connections
/// meant for a server on IPv4 `address` (the standalone's 0.0.0.0, a
/// plugin's 127.0.0.1), from the kernel's tables; null where they cannot
/// be read (Linux only: /proc) or `address` is not IPv4. Counted: an
/// IPv4 listener on the same address, or where either is 0.0.0.0; an
/// IPv6 one on :: (dual stack by default) or on the address mapped
/// (::ffff:a.b.c.d). Not counted: other IPv6 addresses ([::1] is
/// another socket for a client of 127.0.0.1); they were before, and a
/// program on [::1] took the port from the window.
pub fn listenersOn(address: []const u8, port: u16) ?usize {
    const ip = std.net.Ip4Address.parse(address, port) catch return null;
    const own: u32 = std.mem.readInt(u32, std.mem.asBytes(&ip.sa.addr)[0..4], .little);
    var total: usize = 0;
    var read_any = false;
    for ([_]bool{ false, true }) |six| {
        const n = listenersIn(if (six) "/proc/net/tcp6" else "/proc/net/tcp", six, own, port) orelse continue;
        read_any = true;
        total += n;
    }
    return if (read_any) total else null;
}

/// The lines of a /proc/net/tcp(6) table whose local port is `port`,
/// whose state is LISTEN (0A) and whose address meets `own` (above).
fn listenersIn(path: []const u8, six: bool, own: u32, port: u16) ?usize {
    const file = std.fs.openFileAbsolute(path, .{}) catch return null;
    defer file.close();
    var chunk: [8192]u8 = undefined;
    var line: [512]u8 = undefined;
    var len: usize = 0;
    var count: usize = 0;
    while (true) {
        const got = file.read(&chunk) catch return null;
        if (got == 0) break;
        for (chunk[0..got]) |c| {
            if (c != '\n') {
                if (len < line.len) line[len] = c;
                len += 1;
                continue;
            }
            if (len <= line.len and listensOn(line[0..len], six, own, port)) count += 1;
            len = 0;
        }
    }
    if (len > 0 and len <= line.len and listensOn(line[0..len], six, own, port)) count += 1;
    return count;
}

/// One line of /proc/net/tcp(6): "sl local rem st ...", local as
/// HEXADDR:HEXPORT; the address in 32-bit words as the kernel holds
/// them (127.0.0.1 is 0100007F on this machine, `own` read the same way).
fn listensOn(line: []const u8, six: bool, own: u32, port: u16) bool {
    var it = std.mem.tokenizeScalar(u8, line, ' ');
    _ = it.next() orelse return false; // sl
    const local = it.next() orelse return false;
    _ = it.next() orelse return false; // rem
    const st = it.next() orelse return false;
    if (!std.mem.eql(u8, st, "0A")) return false;
    const colon = std.mem.lastIndexOfScalar(u8, local, ':') orelse return false;
    const p = std.fmt.parseInt(u16, local[colon + 1 ..], 16) catch return false;
    if (p != port) return false;
    return meets(local[0..colon], six, own);
}

/// Whether a listener's hex address (/proc/net/tcp or tcp6) takes
/// connections meant for IPv4 `own` (0 is 0.0.0.0).
pub fn meets(hex: []const u8, six: bool, own: u32) bool {
    if (!six) {
        if (hex.len != 8) return false;
        const theirs = std.fmt.parseInt(u32, hex, 16) catch return false;
        return theirs == own or theirs == 0 or own == 0;
    }
    if (hex.len != 32) return false;
    // ::, or ::ffff:a.b.c.d (words 0, 0, 0000FFFF, the address).
    const w0 = std.fmt.parseInt(u32, hex[0..8], 16) catch return false;
    const w1 = std.fmt.parseInt(u32, hex[8..16], 16) catch return false;
    const w2 = std.fmt.parseInt(u32, hex[16..24], 16) catch return false;
    const w3 = std.fmt.parseInt(u32, hex[24..32], 16) catch return false;
    if (w0 != 0 or w1 != 0) return false;
    if (w2 == 0 and w3 == 0) return true;
    if (w2 != std.mem.readInt(u32, &[4]u8{ 0, 0, 0xff, 0xff }, .little)) return false;
    return w3 == own or own == 0;
}
