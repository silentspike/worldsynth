//! The life of a listener of the websocket library: started, known to be up and alone on its port, and ended before its server is freed. For the engine's server and for the window's control server.

const std = @import("std");
const ServerMemory = @import("ws_memory.zig").ServerMemory;

const log = std.log.scoped(.ws_listener);

/// No descriptor: the slot of a listener that is not up.
pub const NOT_LISTENING: std.posix.fd_t = -1;

/// How long `stop` waits for the connections to end. A client's message
/// still being worked on may take longer: the library waits for it.
const END_WAIT_NS: u64 = std.time.ns_per_s;

/// How many connections of a server stand past their handshake: its program's
/// handler counts itself in at the end of `init` and out as the last thing of
/// `close`. The library closes a connection's socket before it calls `close`,
/// so a connection whose socket is gone may still be at work there.
pub const Handlers = struct {
    open: std.atomic.Value(u32) = .init(0),

    pub fn came(self: *Handlers) void {
        _ = self.open.fetchAdd(1, .acq_rel);
    }

    pub fn went(self: *Handlers) void {
        _ = self.open.fetchSub(1, .acq_rel);
    }
};

pub const Listener = struct {
    /// What the server was made with.
    memory: *ServerMemory,
    thread: ?std.Thread = null,
    /// Set by the listener thread when it fails, under the library's lock.
    failed: bool = false,
    /// The reading ends of the library's stop pipes (findStopReaders).
    stop_readers: [MAX_STOP_PIPES]std.posix.fd_t = [_]std.posix.fd_t{NOT_LISTENING} ** MAX_STOP_PIPES,

    /// The library's listening socket (findListening).
    listening: std.posix.fd_t = NOT_LISTENING,
    /// Those of the program `start` was given.
    handlers: *const Handlers = &NONE,

    const NONE: Handlers = .{};
    const MAX_STOP_PIPES: usize = 16;

    /// `server` listens for `app` in a thread of its own (`app.handlers`
    /// counts its handlers). Returns once it is up; an error when it is not
    /// (its port is taken), and nothing runs then.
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
        app.handlers.open.store(0, .release);
        self.handlers = &app.handlers;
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
            // Not `stop`: the port's connections are the other one's.
            self.end(server);
            return error.ListenFailed;
        };
        self.listening = findListening(address, port);
        keepFromPrograms(self.listening);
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
    ///
    /// The connections end before, while all they need still stands: the
    /// library closes their sockets and frees them under the threads that
    /// work on them. Such a thread read from a descriptor that was closed
    /// (and may be another one of the host's by then), and from memory that
    /// was gone; for the last of it the memory stays until they are joined.
    /// And it calls the `close` of a handler whose own thread stands in it,
    /// and takes the handler away under that thread.
    pub fn stop(self: *Listener, server: anytype) void {
        if (self.thread == null) return;
        if (!endConnections(self.listening, server, self.handlers))
            log.warn("WebSocket port {d}: a connection is still at work, or could not be found; the stop waits for it", .{server.config.port});
        self.end(server);
    }

    /// Stop `server` if it runs, and free it and its memory.
    ///
    /// Of a connection the library ends in the middle of its handshake (one
    /// `stop` could not end: the process has as many files open as it may,
    /// or every thread of the library is held longer than it waits) it does
    /// not take the handshake's buffers back. Its list of them then holds
    /// those of another connection twice, and its deinit frees them twice: a
    /// crash. With one missing they are left where they are.
    pub fn deinit(self: *Listener, server: anytype) void {
        self.stop(server);
        const buffers = server._state.handshake_pool;
        if (buffers.available == buffers.states.len) {
            server.deinit();
        } else log.warn("WebSocket port {d}: {d} connections were in their handshake at the end, some memory is lost", .{ server.config.port, buffers.states.len - buffers.available });
        self.memory.destroy();
    }

    fn end(self: *Listener, server: anytype) void {
        const listening = self.thread orelse return;
        self.thread = null;
        self.listening = NOT_LISTENING;
        self.memory.keep();
        defer self.memory.give_back();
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

/// Take no new connections on the socket `listening`, and end those of
/// `server` (on an IPv4 address) as if each client had left; false if one is
/// still there after END_WAIT_NS, or they cannot be found. Ended is one when
/// its socket is closed, its handler (`handlers`) has returned and the
/// buffers of its handshake are back: the library does these after another.
///
/// Looked for until none is there twice in a row, a millisecond apart: one
/// the library was taking in as the port closed is there only after that.
/// The port is free from here on, and the next server on it (a window opened
/// again) has connections of its own: once there is one, no more are looked
/// for.
fn endConnections(listening: std.posix.fd_t, server: anytype, handlers: *const Handlers) bool {
    const address = server.config.address;
    const port = server.config.port;
    const ip = std.net.Ip4Address.parse(address, port) catch return true;
    // A worker that could not watch its socket has ended, and the library
    // has closed it: the number may be a file of the host by now.
    if (listening == NOT_LISTENING or !Sockets.on(listening, ip, true)) return true;
    var timer = std.time.Timer.start() catch return true;
    deafen(listening);
    var room: [MAX_ENDED]std.posix.ino_t = undefined;
    var ours = connectionsOn(ip, &room) orelse return false;
    var was_still = false;
    while (true) {
        const still = (shutAll(ours) orelse return false) == 0 and handlers.open.load(.acquire) == 0 and handshakesBack(server);
        if (still and was_still) return true;
        was_still = still;
        if (timer.read() >= END_WAIT_NS) return false;
        std.Thread.sleep(std.time.ns_per_ms);
        if (findListening(address, port) == NOT_LISTENING) ours = connectionsOn(ip, &room) orelse return false;
    }
}

/// Whether no connection of `server` holds the buffers of a handshake.
fn handshakesBack(server: anytype) bool {
    const buffers = server._state.handshake_pool;
    buffers.mutex.lock();
    defer buffers.mutex.unlock();
    return buffers.available == buffers.states.len;
}

/// More than a server of ours lets in.
const MAX_ENDED: usize = 256;

/// Nobody listens on the socket `fd` any more, and its port is free: a
/// socket no one knows takes its number, which the library still closes.
/// Closing it here would leave the library to close a number that may be
/// another's by then; shut down, it would wake the library's worker again
/// and again, with an error in the log each time. From this one there is
/// nothing to accept, and that is no error.
fn deafen(fd: std.posix.fd_t) void {
    const posix = std.posix;
    const silent = posix.socket(posix.AF.UNIX, posix.SOCK.STREAM | posix.SOCK.NONBLOCK | posix.SOCK.CLOEXEC, 0) catch return;
    defer posix.close(silent);
    // A name of the kernel's choice: only a named one can listen.
    const family: posix.sa_family_t = posix.AF.UNIX;
    posix.bind(silent, @ptrCast(@alignCast(&posix.sockaddr.un{ .family = family, .path = undefined })), @sizeOf(posix.sa_family_t)) catch return;
    posix.listen(silent, 0) catch return;
    _ = std.os.linux.dup3(silent, fd, @as(u32, @bitCast(std.os.linux.O{ .CLOEXEC = true })));
}

/// The descriptors of this process that are sockets, as they stand in
/// /proc/self/fd. What is asked of one may be told of another that took its
/// number meanwhile. (The system calls themselves: those of std take a
/// descriptor that is gone for a bug.)
const Sockets = struct {
    dir: std.fs.Dir,
    it: std.fs.Dir.Iterator,

    const Entry = struct { fd: std.posix.fd_t, inode: std.posix.ino_t };

    fn open() ?Sockets {
        const dir = std.fs.openDirAbsolute("/proc/self/fd", .{ .iterate = true }) catch return null;
        return .{ .dir = dir, .it = dir.iterate() };
    }

    fn next(self: *Sockets) ?Entry {
        while (self.it.next() catch null) |entry| {
            const fd = std.fmt.parseInt(std.posix.fd_t, entry.name, 10) catch continue;
            var buf: [64]u8 = undefined;
            const name = self.dir.readLink(entry.name, &buf) catch continue;
            if (!std.mem.startsWith(u8, name, "socket:[") or !std.mem.endsWith(u8, name, "]")) continue;
            const inode = std.fmt.parseInt(std.posix.ino_t, name["socket:[".len .. name.len - 1], 10) catch continue;
            return .{ .fd = fd, .inode = inode };
        }
        return null;
    }

    /// Whether `fd` stands on the IPv4 address and port `ip` (0.0.0.0: on
    /// any address), listening or not.
    fn on(fd: std.posix.fd_t, ip: std.net.Ip4Address, listening: bool) bool {
        const linux = std.os.linux;
        var at: std.posix.sockaddr.in = undefined;
        var len: std.posix.socklen_t = @sizeOf(@TypeOf(at));
        if (linux.E.init(linux.getsockname(fd, @ptrCast(&at), &len)) != .SUCCESS) return false;
        if (at.family != linux.AF.INET or at.port != ip.sa.port) return false;
        if (ip.sa.addr != 0 and at.addr != ip.sa.addr) return false;
        var listens: c_int = 0;
        len = @sizeOf(c_int);
        if (linux.E.init(linux.getsockopt(fd, linux.SOL.SOCKET, linux.SO.ACCEPTCONN, @ptrCast(&listens), &len)) != .SUCCESS) return false;
        return (listens != 0) == listening;
    }
};

/// The socket of this process that listens on IPv4 `address` and `port`.
fn findListening(address: []const u8, port: u16) std.posix.fd_t {
    const ip = std.net.Ip4Address.parse(address, port) catch return NOT_LISTENING;
    if (port == 0) return NOT_LISTENING;
    var sockets = Sockets.open() orelse return NOT_LISTENING;
    defer sockets.dir.close();
    while (sockets.next()) |socket| if (Sockets.on(socket.fd, ip, true)) return socket.fd;
    return NOT_LISTENING;
}

/// The connections this process holds on its end `ip`; null where its
/// descriptors cannot be read (it has as many open as it may).
fn connectionsOn(ip: std.net.Ip4Address, room: []std.posix.ino_t) ?[]const std.posix.ino_t {
    var sockets = Sockets.open() orelse return null;
    defer sockets.dir.close();
    var count: usize = 0;
    while (sockets.next()) |socket| {
        if (count == room.len) break;
        if (!Sockets.on(socket.fd, ip, false)) continue;
        room[count] = socket.inode;
        count += 1;
    }
    return room[0..count];
}

/// F_DUPFD_CLOEXEC of Linux, which std does not name.
const DUPFD_CLOEXEC: i32 = 1030;

/// Shut those of the sockets `ours` that are still open; how many are, null
/// where the descriptors cannot be read.
fn shutAll(ours: []const std.posix.ino_t) ?usize {
    const linux = std.os.linux;
    if (ours.len == 0) return 0;
    var sockets = Sockets.open() orelse return null;
    defer sockets.dir.close();
    var count: usize = 0;
    while (sockets.next()) |socket| {
        if (std.mem.indexOfScalar(std.posix.ino_t, ours, socket.inode) == null) continue;
        // A copy stays what it is, whatever becomes of the number.
        const copied = linux.fcntl(socket.fd, DUPFD_CLOEXEC, 0);
        switch (linux.E.init(copied)) {
            .SUCCESS => {},
            .BADF => continue,
            else => return null,
        }
        const copy: std.posix.fd_t = @intCast(copied);
        var stat: linux.Stat = undefined;
        const known = linux.E.init(linux.fstat(copy, &stat)) == .SUCCESS;
        // A file by now: left open, for to close it gives up the locks the
        // process has on it.
        if (!known or !linux.S.ISSOCK(stat.mode)) continue;
        defer std.posix.close(copy);
        if (stat.ino != socket.inode) continue;
        _ = linux.shutdown(copy, linux.SHUT.RDWR);
        count += 1;
    }
    return count;
}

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
    var found: Found = .{};
    var read_any = false;
    for ([_]bool{ false, true }) |six| {
        const file = std.fs.openFileAbsolute(if (six) "/proc/net/tcp6" else "/proc/net/tcp", .{}) catch continue;
        defer file.close();
        if (found.read(file, six, own, port)) read_any = true;
    }
    return if (read_any) found.count else null;
}

/// The listeners of a port, each counted once, by the inode of its socket:
/// the kernel makes the table while it is read, and where another socket
/// begins or ends to listen meanwhile, a line can come a second time. A
/// server alone on its port then took itself for two, and did not start.
const Found = struct {
    /// More than this many are not told apart from it: nobody asks for more
    /// than whether there is a second one.
    inodes: [8]u64 = undefined,
    count: usize = 0,

    fn add(self: *Found, inode: u64) void {
        if (self.count == self.inodes.len) return;
        if (std.mem.indexOfScalar(u64, self.inodes[0..self.count], inode) != null) return;
        self.inodes[self.count] = inode;
        self.count += 1;
    }

    /// The lines of a /proc/net/tcp(6) table whose local port is `port`,
    /// whose state is LISTEN (0A) and whose address meets `own` (above).
    /// False where it cannot be read to its end.
    fn read(self: *Found, file: std.fs.File, six: bool, own: u32, port: u16) bool {
        var chunk: [8192]u8 = undefined;
        var line: [512]u8 = undefined;
        var len: usize = 0;
        while (true) {
            const got = file.read(&chunk) catch return false;
            if (got == 0) break;
            for (chunk[0..got]) |c| {
                if (c != '\n') {
                    if (len < line.len) line[len] = c;
                    len += 1;
                    continue;
                }
                if (len <= line.len) if (listenerOf(line[0..len], six, own, port)) |inode| self.add(inode);
                len = 0;
            }
        }
        if (len > 0 and len <= line.len) if (listenerOf(line[0..len], six, own, port)) |inode| self.add(inode);
        return true;
    }
};

/// The inode of the socket of one line of /proc/net/tcp(6), where that
/// socket listens on `port` for `own`: "sl local rem st queues timer
/// retransmits uid timeout inode ...", local as HEXADDR:HEXPORT; the address
/// in 32-bit words as the kernel holds them (127.0.0.1 is 0100007F on this
/// machine, `own` read the same way).
fn listenerOf(line: []const u8, six: bool, own: u32, port: u16) ?u64 {
    var it = std.mem.tokenizeScalar(u8, line, ' ');
    _ = it.next() orelse return null; // sl
    const local = it.next() orelse return null;
    _ = it.next() orelse return null; // rem
    const st = it.next() orelse return null;
    if (!std.mem.eql(u8, st, "0A")) return null;
    const colon = std.mem.lastIndexOfScalar(u8, local, ':') orelse return null;
    const p = std.fmt.parseInt(u16, local[colon + 1 ..], 16) catch return null;
    if (p != port or !meets(local[0..colon], six, own)) return null;
    for (0..5) |_| _ = it.next() orelse return null; // queues, timer, retransmits, uid, timeout
    return std.fmt.parseInt(u64, it.next() orelse return null, 10) catch null;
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

// ── Tests ───────────────────────────────────────────────────────────

/// A server whose program says when a connection may end.
const Held = struct {
    const ws = @import("websocket");

    /// Connections ending, and the word that the first may.
    handlers: Handlers = .{},
    ending: std.Thread.ResetEvent = .{},
    go: std.Thread.ResetEvent = .{},
    ends: std.atomic.Value(u32) = .init(0),

    const Handler = struct {
        app: *Held,

        pub fn init(_: *const ws.Handshake, _: *ws.Conn, app: *Held) !Handler {
            app.handlers.came();
            return .{ .app = app };
        }

        pub fn clientMessage(_: *Handler, _: []const u8) !void {
            return error.Enough;
        }

        pub fn close(self: *Handler) void {
            // Read once: held for longer than the stop waits, the library
            // takes the handler away meanwhile.
            const app = self.app;
            defer app.handlers.went();
            if (app.ends.fetchAdd(1, .acq_rel) > 0) return;
            app.ending.set();
            app.go.wait();
        }
    };
    const Server = ws.Server(Handler);
};

const HELLO = "GET / HTTP/1.1\r\nHost: localhost\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n" ++
    "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n" ++ // gitleaks:allow (the sample nonce of RFC 6455, no secret)
    "Sec-WebSocket-Version: 13\r\n\r\n";

/// Pages that are gone once they are freed, as a plugin's server has them;
/// how many are out, and how often one was given back.
const Pages = struct {
    out: std.atomic.Value(usize) = .init(0),
    frees: std.atomic.Value(usize) = .init(0),

    fn allocator(self: *Pages) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = std.mem.Allocator.noResize, .remap = std.mem.Allocator.noRemap, .free = free } };
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *Pages = @ptrCast(@alignCast(ctx));
        const memory = std.heap.page_allocator.rawAlloc(len, alignment, ret_addr) orelse return null;
        _ = self.out.fetchAdd(1, .acq_rel);
        return memory;
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *Pages = @ptrCast(@alignCast(ctx));
        std.heap.page_allocator.rawFree(memory, alignment, ret_addr);
        _ = self.frees.fetchAdd(1, .acq_rel);
        _ = self.out.fetchSub(1, .acq_rel);
    }
};

/// The ports of these tests, one after the other from a place by chance.
/// Below those the kernel gives out (from 32768): the tests beside these ask
/// it for a port, close it and listen there a moment later, and of a thousand
/// rounds that did the same one met such a port, which both then lost.
const PORTS = struct {
    const first: u16 = 20_000;
    const count: u16 = 12_000;
    var next = std.atomic.Value(u32).init(0);
    var start = std.once(begin);

    fn begin() void {
        next.store(std.crypto.random.uintLessThan(u32, count), .monotonic);
    }
};

/// A port nobody listens on.
fn freePort() !u16 {
    PORTS.start.call();
    for (0..PORTS.count) |_| {
        const port: u16 = PORTS.first + @as(u16, @intCast(PORTS.next.fetchAdd(1, .monotonic) % PORTS.count));
        const probe = try std.posix.socket(std.posix.AF.INET, std.posix.SOCK.STREAM, 0);
        defer std.posix.close(probe);
        const addr = std.net.Address.initIp4(.{ 127, 0, 0, 1 }, port);
        std.posix.bind(probe, &addr.any, addr.getOsSockLen()) catch |err| switch (err) {
            error.AddressInUse => continue,
            else => return err,
        };
        return port;
    }
    return error.NoFreePort;
}

fn ms(ns: u64) f64 {
    return @as(f64, @floatFromInt(ns)) / std.time.ns_per_ms;
}

fn descriptors() !usize {
    var dir = try std.fs.openDirAbsolute("/proc/self/fd", .{ .iterate = true });
    defer dir.close();
    var it = dir.iterate();
    var count: usize = 0;
    while (try it.next()) |_| count += 1;
    return count;
}

test "ws listener: a listener is counted once, however often the kernel's table names it" {
    // A table as it was read while other sockets came and went: the line of
    // 617727198 twice. Then one with another socket on the same port.
    const line = " 0100007F:72B8 00000000:0000 0A 00000000:00000000 00:00000000 00000000  1000        0 ";
    const rest = " 1 00000000d7f6ddce 100 0 0 10 0\n";
    const head = "  sl  local_address rem_address   st tx_queue rx_queue tr tm->when retrnsmt   uid  timeout inode\n";
    const other = "   4: 0100007F:72B9 00000000:0000 0A 00000000:00000000 00:00000000 00000000  1000        0 5" ++ rest;
    const twice = head ++ "   2:" ++ line ++ "617727198" ++ rest ++ other ++ "   3:" ++ line ++ "617727198" ++ rest;
    const two = head ++ "   2:" ++ line ++ "617727198" ++ rest ++ "   3:" ++ line ++ "617727199" ++ rest;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const own = std.mem.readInt(u32, &.{ 127, 0, 0, 1 }, .little);
    for ([_][]const u8{ twice, two }, [_]usize{ 1, 2 }) |table, count| {
        try tmp.dir.writeFile(.{ .sub_path = "tcp", .data = table });
        const file = try tmp.dir.openFile("tcp", .{});
        defer file.close();
        var found: Found = .{};
        try std.testing.expect(found.read(file, false, own, 0x72B8));
        try std.testing.expectEqual(count, found.count);
    }
}

test "ws listener: a thread still ending a connection when the server has stopped finds its memory" {
    var pages: Pages = .{};
    var app: Held = .{};
    const port = try freePort();
    {
        const memory = try ServerMemory.create(pages.allocator());
        var server = try Held.Server.init(memory.allocator(), .{ .port = port, .address = "127.0.0.1", .max_conn = 4 });
        var listener = Listener{ .memory = memory };
        defer listener.deinit(&server);
        try listener.start(&server, &app);
        const client = try std.net.tcpConnectToAddress(std.net.Address.initIp4(.{ 127, 0, 0, 1 }, port));
        defer client.close();
        try client.writeAll(HELLO);
        var answer: [256]u8 = undefined;
        const n = try client.read(&answer);
        try std.testing.expect(std.mem.startsWith(u8, answer[0..n], "HTTP/1.1 101"));
        // A message its program refuses: one of the library's threads ends
        // the connection, and stands in the program's close.
        try client.writeAll(&.{ 0x81, 0x81, 1, 2, 3, 4, 'x' ^ 1 });
        try app.ending.timedWait(5 * std.time.ns_per_s);
        const frees = pages.frees.load(.acquire);
        const stopper = try std.Thread.spawn(.{}, struct {
            fn run(l: *Listener, s: *Held.Server) void {
                l.stop(s);
            }
        }.run, .{ &listener, &server });
        // The library has freed the connections: kept, or (without) gone.
        var timer = try std.time.Timer.start();
        while (timer.read() < 5 * std.time.ns_per_s) {
            if (pages.frees.load(.acquire) > frees) break;
            memory.mutex.lock();
            defer memory.mutex.unlock();
            if (memory.kept.items.len > 0) break;
        } else return error.NothingFreed;
        std.Thread.sleep(20 * std.time.ns_per_ms);
        app.go.set();
        stopper.join();
        // Longer than the stop waits: ended by its thread and by the library.
        try std.testing.expectEqual(@as(u32, 2), app.ends.load(.acquire));
        try std.testing.expectEqual(@as(usize, 0), memory.kept.items.len);
    }
    try std.testing.expectEqual(@as(usize, 0), pages.out.load(.acquire));
}

test "ws listener: the stop waits for a handler that is still closing, its socket gone, and the library does not close it again" {
    var pages: Pages = .{};
    var app: Held = .{};
    const port = try freePort();
    const memory = try ServerMemory.create(pages.allocator());
    var server = try Held.Server.init(memory.allocator(), .{ .port = port, .address = "127.0.0.1", .max_conn = 4 });
    var listener = Listener{ .memory = memory };
    defer listener.deinit(&server);
    try listener.start(&server, &app);
    const client = try std.net.tcpConnectToAddress(std.net.Address.initIp4(.{ 127, 0, 0, 1 }, port));
    try client.writeAll(HELLO);
    var answer: [256]u8 = undefined;
    try std.testing.expect(try client.read(&answer) > 0);
    client.close();
    try app.ending.timedWait(5 * std.time.ns_per_s);
    // Its thread is in `close`, after the library closed the socket.
    var room: [4]std.posix.ino_t = undefined;
    try std.testing.expectEqual(@as(usize, 0), connectionsOn(try std.net.Ip4Address.parse("127.0.0.1", port), &room).?.len);
    const stopper = try std.Thread.spawn(.{}, struct {
        fn run(l: *Listener, s: *Held.Server) void {
            l.stop(s);
        }
    }.run, .{ &listener, &server });
    std.Thread.sleep(100 * std.time.ns_per_ms);
    const ends = app.ends.load(.acquire);
    app.go.set();
    stopper.join();
    try std.testing.expectEqual(@as(u32, 1), ends);
    try std.testing.expectEqual(@as(u32, 1), app.ends.load(.acquire));
    try std.testing.expectEqual(@as(u32, 0), app.handlers.open.load(.acquire));
}

test "ws listener: the stop waits for the buffers of a handshake, its socket gone" {
    var pages: Pages = .{};
    var app: Held = .{};
    const port = try freePort();
    const memory = try ServerMemory.create(pages.allocator());
    var server = try Held.Server.init(memory.allocator(), .{ .port = port, .address = "127.0.0.1", .max_conn = 4 });
    var listener = Listener{ .memory = memory };
    try listener.start(&server, &app);
    // As a thread of the library between closing the socket and this.
    const buffers = server._state.handshake_pool;
    const state = try buffers.acquire();
    const stopper = try std.Thread.spawn(.{}, struct {
        fn run(l: *Listener, s: *Held.Server) void {
            l.deinit(s);
        }
    }.run, .{ &listener, &server });
    std.Thread.sleep(100 * std.time.ns_per_ms);
    state.release();
    stopper.join();
    // All given back: nothing was lost.
    try std.testing.expectEqual(@as(usize, 0), pages.out.load(.acquire));
}

test "ws listener: a thousand starts and stops, with clients in the middle of their handshake and without any, leave no memory and no descriptor" {
    var pages: Pages = .{};
    const before = try descriptors();
    var took: [1000]u64 = undefined;
    for (&took, 0..) |*ns, round| {
        var app: Held = .{};
        app.go.set();
        const port = try freePort();
        const memory = try ServerMemory.create(pages.allocator());
        var server = try Held.Server.init(memory.allocator(), .{ .port = port, .address = "127.0.0.1", .max_conn = 8 });
        var listener = Listener{ .memory = memory };
        defer listener.deinit(&server);
        try listener.start(&server, &app);
        var clients: [6]std.net.Stream = undefined;
        const count = if (round % 4 == 0) 0 else clients.len;
        for (clients[0..count], 0..) |*client, i| {
            client.* = try std.net.tcpConnectToAddress(std.net.Address.initIp4(.{ 127, 0, 0, 1 }, port));
            // Nothing of the handshake, half of it, or all.
            try client.writeAll(HELLO[0 .. HELLO.len * (i % 3) / 2]);
        }
        var timer = try std.time.Timer.start();
        listener.stop(&server);
        ns.* = timer.read();
        for (clients[0..count]) |client| client.close();
    }
    std.mem.sort(u64, &took, {}, std.sort.asc(u64));
    std.debug.print("[ws stop] 1000 stops: median {d:.2} ms, longest {d:.2} ms\n", .{ ms(took[500]), ms(took[999]) });
    try std.testing.expectEqual(@as(usize, 0), pages.out.load(.acquire));
    // Other tests run beside this one and hold some of their own; one lost
    // a round would be a thousand.
    try std.testing.expect(try descriptors() < before + 500);
}

test "ws listener: before it stops, its connections end as if their clients had left, those of others stay" {
    var pages: Pages = .{};
    var apps = [2]Held{ .{}, .{} };
    var ports: [2]u16 = undefined;
    var memories: [2]*ServerMemory = undefined;
    var servers: [2]Held.Server = undefined;
    var listeners: [2]Listener = undefined;
    for (&apps, &ports, &memories, &servers, &listeners) |*app, *port, *memory, *server, *listener| {
        app.go.set();
        port.* = try freePort();
        memory.* = try ServerMemory.create(pages.allocator());
        server.* = try Held.Server.init(memory.*.allocator(), .{ .port = port.*, .address = "127.0.0.1", .max_conn = 8 });
        listener.* = .{ .memory = memory.* };
        try listener.start(server, app);
    }
    // Three with the first, one with the second; two have said hello.
    var clients: [4]std.net.Stream = undefined;
    for (&clients, [_]usize{ 0, 0, 0, 1 }, [_]usize{ 0, HELLO.len / 2, HELLO.len, HELLO.len }) |*client, which, said| {
        client.* = try std.net.tcpConnectToAddress(std.net.Address.initIp4(.{ 127, 0, 0, 1 }, ports[which]));
        try client.writeAll(HELLO[0..said]);
        if (said < HELLO.len) continue;
        var answer: [256]u8 = undefined;
        try std.testing.expect(try client.read(&answer) > 0);
    }
    defer for (clients) |client| client.close();
    // A number that is not the listening socket any more is left as it is.
    const file = try std.fs.openFileAbsolute("/dev/null", .{});
    defer file.close();
    const was = try std.posix.fstat(file.handle);
    try std.testing.expect(endConnections(file.handle, &servers[0], &apps[0].handlers));
    const is = try std.posix.fstat(file.handle);
    try std.testing.expect(was.ino == is.ino and was.mode == is.mode);
    try std.testing.expectEqual(@as(u32, 0), apps[0].ends.load(.acquire));
    try std.testing.expect(endConnections(listeners[0].listening, &servers[0], &apps[0].handlers));
    var byte: [1]u8 = undefined;
    for (clients[0..3]) |client| try std.testing.expectEqual(@as(usize, 0), client.read(&byte) catch 0);
    try apps[0].ending.timedWait(5 * std.time.ns_per_s);
    try std.testing.expectEqual(@as(u32, 0), apps[1].ends.load(.acquire));
    // The first takes nobody in any more and its port is free; the second
    // still listens, and its connection stands.
    try std.testing.expectEqual(@as(?usize, 0), listenersOn("127.0.0.1", ports[0]));
    try std.testing.expectEqual(@as(?usize, 1), listenersOn("127.0.0.1", ports[1]));
    try std.testing.expectError(error.ConnectionRefused, std.net.tcpConnectToAddress(std.net.Address.initIp4(.{ 127, 0, 0, 1 }, ports[0])));
    var room: [4]std.posix.ino_t = undefined;
    try std.testing.expectEqual(@as(usize, 0), connectionsOn(try std.net.Ip4Address.parse("127.0.0.1", ports[0]), &room).?.len);
    try std.testing.expectEqual(@as(usize, 1), connectionsOn(try std.net.Ip4Address.parse("127.0.0.1", ports[1]), &room).?.len);
    for (&servers, &listeners) |*server, *listener| listener.deinit(server);
    try std.testing.expectEqual(@as(usize, 0), pages.out.load(.acquire));
}

test "ws listener: connections it could not end, one of them in its handshake, end with the server and nothing is freed twice" {
    var pages: Pages = .{};
    var app: Held = .{};
    app.go.set();
    const port = try freePort();
    const memory = try ServerMemory.create(pages.allocator());
    var server = try Held.Server.init(memory.allocator(), .{ .port = port, .address = "127.0.0.1", .max_conn = 4 });
    var listener = Listener{ .memory = memory };
    try listener.start(&server, &app);
    // Both in the handshake, then the first through it: the second keeps its
    // buffers, and those of the first stand in the library's list twice.
    var clients: [2]std.net.Stream = undefined;
    for (&clients, 1..) |*client, said| {
        client.* = try std.net.tcpConnectToAddress(std.net.Address.initIp4(.{ 127, 0, 0, 1 }, port));
        try client.writeAll(HELLO[0 .. HELLO.len / 2]);
        var timer = try std.time.Timer.start();
        while (server._state.handshake_pool.available > 32 - said) {
            if (timer.read() > 5 * std.time.ns_per_s) return error.NoHandshake;
            std.Thread.sleep(std.time.ns_per_ms);
        }
    }
    defer for (clients) |client| client.close();
    try clients[0].writeAll(HELLO[HELLO.len / 2 ..]);
    var answer: [256]u8 = undefined;
    try std.testing.expect(try clients[0].read(&answer) > 0);
    // As where the process's descriptors cannot be read.
    listener.listening = NOT_LISTENING;
    listener.deinit(&server);
    var byte: [1]u8 = undefined;
    for (clients) |client| try std.testing.expectEqual(@as(usize, 0), client.read(&byte) catch 0);
    // Lost, as it says; not given back twice.
    try std.testing.expect(pages.out.load(.acquire) > 0);
}
