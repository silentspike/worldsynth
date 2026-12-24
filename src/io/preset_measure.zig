//! The presets measured for their character beside the saving of them.
//! A save wrote the file only after the measurement and held the thread
//! of the WebSocket server for it (a median of 155 ms on a
//! loaded desktop): the knobs of every window stood still. Now a save
//! writes the file without a character and answers "measuring"; the one
//! thread here measures, writes the character into the file and tells the
//! windows.
//!
//! What it may write into is decided by the file's digest: a job holds the
//! SHA-256 of the text its save wrote, and the character goes into the file
//! only while the file still has it (checked under the library's lock and
//! the folder's, which the plugin and the standalone share). A preset
//! saved again, changed by hand or deleted meanwhile is left alone; the
//! later save has a job of its own, so only the last measurement counts.
//!
//! The queue has a fixed length. What does not fit, and the presets an
//! upgrade converts, are found by going through the folder once for the
//! presets without a character: none is left unmeasured (the character such
//! a one had before its sound changed is not known any more).
//!
//! The end of the engine does not wait for a measurement: it gives up the
//! one that runs, at the latest after the block being rendered (128
//! frames), the reading of the preset's own samples or the analysis of the
//! one take, and those that wait. Their files have
//! no character, so the next start finds them (`catchUp`). A silent preset
//! has none to find: its file says in which build (`silent_in`), and only
//! another build measures it again. Not for the
//! audio thread.

const std = @import("std");
const sound_meta = @import("../presets/sound_meta.zig");
const Cancel = @import("../presets/render.zig").Cancel;
const preset_library = @import("preset_library.zig");
const PresetLibrary = preset_library.PresetLibrary;

const log = std.log.scoped(.preset_measure);

/// More saves than a hand makes while one is measured.
pub const QUEUE_MAX = 16;

pub const Digest = [std.crypto.hash.sha2.Sha256.digest_length]u8;

pub fn digestOf(text: []const u8) Digest {
    var out: Digest = undefined;
    std.crypto.hash.sha2.Sha256.hash(text, &out, .{});
    return out;
}

pub const Job = struct {
    name_buf: [preset_library.NAME_MAX]u8 = undefined,
    name_len: usize = 0,
    /// Of the file as the save wrote it.
    digest: Digest,
    /// The character the preset had before its sound changed: kept when
    /// the measurement fails.
    old: ?sound_meta.Analysis = null,
    /// Whether the file still has `old` (one of a pass through the folder).
    in_file: bool = false,

    pub fn of(preset: []const u8, digest: Digest, old: ?sound_meta.Analysis) Job {
        var job = Job{ .name_len = preset.len, .digest = digest, .old = old };
        @memcpy(job.name_buf[0..preset.len], preset);
        return job;
    }

    pub fn name(self: *const Job) []const u8 {
        return self.name_buf[0..self.name_len];
    }
};

/// What a listener hears, on the thread of the measurements.
pub const Event = union(enum) {
    /// One saved preset is measured, or could not be.
    preset: struct { name: []const u8, found: sound_meta.Decision },
    /// The folder was gone through (after an upgrade, or a full queue).
    folder: FolderResult,
};

pub const FolderResult = struct { measured: usize = 0, failed: usize = 0 };

pub const Listener = struct {
    ctx: *anyopaque,
    hear: *const fn (ctx: *anyopaque, event: Event) void,
};

pub const Worker = struct {
    /// Taken after the library's lock, never before it.
    mutex: std.Thread.Mutex = .{},
    work: std.Thread.Condition = .{},
    rest: std.Thread.Condition = .{},
    queue: [QUEUE_MAX]Job = undefined,
    count: usize = 0,
    running: ?Job = null,
    folder_asked: bool = false,
    in_folder: bool = false,
    /// Whether someone waits for what the pass through the folder finds
    /// (an upgrade); one at the start speaks only when it measured some.
    folder_told: bool = false,
    stopping: Cancel = .init(false),
    thread: ?std.Thread = null,

    /// Held while the listener is told: once `setListener(null)` is back,
    /// it is not called any more.
    listener_mutex: std.Thread.Mutex = .{},
    listener: ?Listener = null,

    /// Whether the thread runs (started at the first need of it).
    pub fn start(self: *Worker, library: *PresetLibrary) bool {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.thread != null) return true;
        self.stopping.store(false, .release);
        self.thread = std.Thread.spawn(.{}, run, .{ self, library }) catch |err| {
            log.err("no thread to measure presets: {}", .{err});
            return false;
        };
        return true;
    }

    /// Ends the thread without waiting for a measurement; what is left is
    /// found at the next start.
    pub fn stop(self: *Worker) void {
        self.mutex.lock();
        self.stopping.store(true, .release);
        self.count = 0;
        self.work.signal();
        self.mutex.unlock();
        if (self.thread) |t| t.join();
        self.thread = null;
    }

    pub fn setListener(self: *Worker, listener: ?Listener) void {
        self.listener_mutex.lock();
        defer self.listener_mutex.unlock();
        self.listener = listener;
    }

    /// The preset of `job` to be measured; a job of the same name still
    /// waiting is replaced. Saved again before the character it had was
    /// replaced or kept, it inherits that one.
    pub fn add(self: *Worker, given: Job) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        var job = given;
        if (self.running) |*r| {
            if (job.old == null and std.mem.eql(u8, r.name(), job.name())) job.old = r.old;
        }
        if (self.drop(job.name())) |waiting| {
            if (job.old == null) job.old = waiting.old;
        }
        if (self.count == QUEUE_MAX) {
            // Its save said "measuring": the folder's result answers it.
            self.folder_asked = true;
            self.folder_told = true;
        } else {
            self.queue[self.count] = job;
            self.count += 1;
        }
        self.work.signal();
    }

    /// The preset is deleted: its job goes, and what it sounded like is not
    /// passed on to a new preset of the name.
    pub fn forget(self: *Worker, name: []const u8) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        _ = self.drop(name);
        if (self.running) |*r| {
            if (std.mem.eql(u8, r.name(), name)) r.old = null;
        }
    }

    /// Every preset of the folder without a character to be measured;
    /// `told`: the listener hears the result even when there was none.
    pub fn addFolder(self: *Worker, told: bool) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        self.folder_asked = true;
        if (told) self.folder_told = true;
        self.work.signal();
    }

    /// Until nothing waits and nothing is measured (tests, tools).
    pub fn waitIdle(self: *Worker) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        while (self.thread != null and (self.count > 0 or self.running != null or self.folder_asked or self.in_folder)) self.rest.wait(&self.mutex);
    }

    /// The waiting job of `name`, taken out. With the lock held.
    fn drop(self: *Worker, name: []const u8) ?Job {
        for (self.queue[0..self.count], 0..) |*q, i| {
            if (!std.mem.eql(u8, q.name(), name)) continue;
            const job = q.*;
            std.mem.copyForwards(Job, self.queue[i .. self.count - 1], self.queue[i + 1 .. self.count]);
            self.count -= 1;
            return job;
        }
        return null;
    }

    fn tell(self: *Worker, event: Event) void {
        self.listener_mutex.lock();
        defer self.listener_mutex.unlock();
        if (self.listener) |l| l.hear(l.ctx, event);
    }

    /// The next waiting job, now `running`.
    fn take(self: *Worker) ?Job {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.count == 0) return null;
        const job = self.queue[0];
        _ = self.drop(job.name());
        self.running = job;
        return job;
    }

    fn doWaiting(self: *Worker, library: *PresetLibrary) void {
        while (self.take()) |job| {
            const found = library.measureJob(&job);
            // Null: deleted or saved again meanwhile, the later one reports.
            if (found) |f| self.tell(.{ .preset = .{ .name = job.name(), .found = f } });
            self.mutex.lock();
            self.running = null;
            self.mutex.unlock();
        }
    }

    fn run(self: *Worker, library: *PresetLibrary) void {
        lowerPriority();
        while (true) {
            self.doWaiting(library);
            var told = false;
            {
                self.mutex.lock();
                defer self.mutex.unlock();
                if (self.stopping.load(.acquire)) {
                    self.folder_asked = false;
                    self.rest.broadcast();
                    return;
                }
                if (self.count > 0) continue;
                if (!self.folder_asked) {
                    self.rest.broadcast();
                    self.work.wait(&self.mutex);
                    continue;
                }
                self.folder_asked = false;
                told = self.folder_told;
                self.folder_told = false;
                self.in_folder = true;
            }
            const result = self.doFolder(library);
            if (told or result.measured > 0) self.tell(.{ .folder = result });
            self.mutex.lock();
            self.in_folder = false;
            self.mutex.unlock();
        }
    }

    /// Each preset of the folder without a character; what is saved
    /// meanwhile comes first.
    fn doFolder(self: *Worker, library: *PresetLibrary) FolderResult {
        var result = FolderResult{};
        var arena_state = std.heap.ArenaAllocator.init(library.allocator);
        defer arena_state.deinit();
        const jobs = library.unmeasuredJobs(arena_state.allocator()) catch |err| {
            log.err("presets to measure: {}", .{err});
            return result;
        };
        for (jobs) |*job| {
            self.doWaiting(library);
            if (self.stopping.load(.acquire)) break;
            const found = library.measureJob(job) orelse continue;
            if (found.outcome == .measured) result.measured += 1 else result.failed += 1;
        }
        return result;
    }
};

/// The measurements take what the rest of the machine leaves (Linux: the
/// nice value of this thread alone). Refused, it runs as any other.
fn lowerPriority() void {
    const PRIO_PROCESS = 0;
    _ = std.os.linux.syscall3(.setpriority, PRIO_PROCESS, 0, 10);
}
