//! A program started with nothing of this process but what it is given:
//! fork, then in the child stdin from a pipe, stdout to /dev/null (or a
//! given descriptor), stderr kept, and every descriptor from 3 up closed
//! before exec (close_range with CLOSE_RANGE_CLOEXEC, or closed one by one
//! on kernels before 5.11). std.process.Child keeps whatever a descriptor
//! without FD_CLOEXEC is: the WebSocket library's stop pipes were such, a
//! plugin's window program held their writing ends, and the host hung in
//! deactivate (#650). A host's own fork in another thread is not ours to
//! close; see WsServer.start.

const std = @import("std");
const posix = std.posix;
const linux = std.os.linux;

pub const Spawned = struct {
    pid: posix.pid_t,
    /// The program's stdin; it ends when this is closed.
    stdin: std.fs.File,
};

/// CLOSE_RANGE_CLOEXEC (linux/close_range.h).
const CLOSE_RANGE_CLOEXEC: usize = 1 << 2;

/// Starts `argv` with `env`; its stdout goes to `stdout`, or /dev/null when
/// that is null. Everything the child uses is made before the fork: after it
/// only dup2, close_range, close, execve and _exit run (a fork of a process
/// with threads may call nothing that takes a lock).
pub fn spawn(allocator: std.mem.Allocator, argv: []const []const u8, env: *const std.process.EnvMap, stdout: ?posix.fd_t) !Spawned {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    if (argv.len == 0) return error.NoProgram;
    const argv_z = try arena.allocSentinel(?[*:0]const u8, argv.len, null);
    for (argv, 0..) |arg, i| argv_z[i] = (try arena.dupeZ(u8, arg)).ptr;
    const envp = try std.process.createNullDelimitedEnvMap(arena, env);
    const out = stdout orelse try posix.openZ("/dev/null", .{ .ACCMODE = .WRONLY, .CLOEXEC = true }, 0);
    defer if (stdout == null) posix.close(out);
    const pipe = try posix.pipe2(.{ .CLOEXEC = true });
    errdefer posix.close(pipe[1]);
    defer posix.close(pipe[0]);

    const pid = try posix.fork();
    if (pid == 0) {
        child(pipe[0], out, argv_z.ptr, @ptrCast(envp.ptr));
    }
    return .{ .pid = pid, .stdin = .{ .handle = pipe[1] } };
}

fn child(stdin: posix.fd_t, stdout: posix.fd_t, argv: [*:null]const ?[*:0]const u8, envp: [*:null]const ?[*:0]const u8) noreturn {
    // dup2 clears FD_CLOEXEC on the copy: 0 and 1 stay across exec.
    if (linux.E.init(linux.dup2(stdin, 0)) != .SUCCESS) linux.exit(127);
    if (linux.E.init(linux.dup2(stdout, 1)) != .SUCCESS) linux.exit(127);
    closeFrom3();
    _ = linux.execve(argv[0].?, argv, envp);
    linux.exit(127);
}

/// Every descriptor from 3 up closed at exec, or closed now.
fn closeFrom3() void {
    const all = std.math.maxInt(c_uint);
    if (linux.E.init(linux.syscall3(.close_range, 3, all, CLOSE_RANGE_CLOEXEC)) == .SUCCESS) return;
    if (linux.E.init(linux.syscall3(.close_range, 3, all, 0)) == .SUCCESS) return;
    var fd: i32 = 3;
    while (fd < 65536) : (fd += 1) _ = linux.close(fd);
}

/// Waits for the program without blocking; true once it has ended.
pub fn ended(pid: posix.pid_t) bool {
    const res = posix.waitpid(pid, posix.W.NOHANG);
    return res.pid == pid;
}

test "spawn_clean: a program started holds none of this process's descriptors from 3 up, not even one without FD_CLOEXEC; its stdin and stdout are what it was given (#650 review)" {
    const allocator = std.testing.allocator;
    // A pipe without FD_CLOEXEC, as the WebSocket library made its stop pipes.
    const held = try posix.pipe();
    defer posix.close(held[0]);
    defer posix.close(held[1]);
    var names: [2][32]u8 = undefined;
    var named: [2][]const u8 = undefined;
    for (held, 0..) |fd, i| {
        const flags = try posix.fcntl(fd, posix.F.GETFD, 0);
        try std.testing.expect(flags & posix.FD_CLOEXEC == 0);
        named[i] = try std.fmt.bufPrint(&names[i], "pipe:[{d}]", .{(try posix.fstat(fd)).ino});
    }
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const listing = try tmp.dir.createFile("fds", .{ .read = true });
    defer listing.close();
    var env = try std.process.getEnvMap(allocator);
    defer env.deinit();
    const program = try spawn(allocator, &.{ "/bin/ls", "-l", "/proc/self/fd" }, &env, listing.handle);
    program.stdin.close();
    const res = posix.waitpid(program.pid, 0);
    try std.testing.expect(posix.W.IFEXITED(res.status) and posix.W.EXITSTATUS(res.status) == 0);
    var buf: [8192]u8 = undefined;
    const n = try listing.preadAll(&buf, 0);
    const text = buf[0..n];
    // Its own streams are there: stdin a pipe, stdout the listing.
    try std.testing.expect(std.mem.indexOf(u8, text, " 0 -> pipe:[") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "/fds") != null);
    for (named) |name| {
        if (std.mem.indexOf(u8, text, name) != null) {
            std.debug.print("the started program holds {s}:\n{s}\n", .{ name, text });
            return error.DescriptorInherited;
        }
    }
}

test "spawn_clean: a program's stdin ends it; a program that is not there ends with 127 (#650 review)" {
    const allocator = std.testing.allocator;
    var env = try std.process.getEnvMap(allocator);
    defer env.deinit();
    const cat = try spawn(allocator, &.{"/bin/cat"}, &env, null);
    try std.testing.expect(!ended(cat.pid));
    cat.stdin.close();
    const res = posix.waitpid(cat.pid, 0);
    try std.testing.expect(posix.W.IFEXITED(res.status) and posix.W.EXITSTATUS(res.status) == 0);
    const none = try spawn(allocator, &.{"/nonexistent/worldsynth-program"}, &env, null);
    none.stdin.close();
    const gone = posix.waitpid(none.pid, 0);
    try std.testing.expect(posix.W.IFEXITED(gone.status) and posix.W.EXITSTATUS(gone.status) == 127);
}
