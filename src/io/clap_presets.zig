//! The presets in a CLAP host (#184, #202): the host's own browser lists
//! WorldSynth's presets and loads them into the plugin.
//!
//! Preset discovery (`clap.preset-discovery-factory/2`): one provider
//! declares the file type (`.wsp`) and the folders (the factory bank as
//! factory content, the user's presets as user content); the host crawls
//! them and asks for each file's meta, which comes from the start of the
//! file (`format.readMeta`): name, author, description, times, and as
//! features the category, the tags and the engines. Files of format 1 (a
//! CLAP state) are named by their file.
//!
//! Preset load (`clap.preset-load/2`): the host names a file; the plugin
//! reads it into its own states, which nothing renders from, and a running
//! engine takes each layer whole, as a state the host loads (clap_state).
//!
//! The host calls both on its main thread. Not for the audio thread.

const std = @import("std");
const clap_plugin = @import("clap_plugin.zig");
const clap_state = @import("clap_state.zig");
const host_load = @import("host_load.zig");
const preset_library = @import("preset_library.zig");
const format = @import("../presets/format.zig");
const sample_names = @import("../presets/sample_names.zig");
const param = @import("../engine/param.zig");

pub const CLAP_PRESET_DISCOVERY_FACTORY_ID: [*:0]const u8 = "clap.preset-discovery-factory/2";
pub const CLAP_PRESET_DISCOVERY_FACTORY_ID_COMPAT: [*:0]const u8 = "clap.preset-discovery-factory/draft-2";
pub const CLAP_EXT_PRESET_LOAD: [*:0]const u8 = "clap.preset-load/2";
pub const CLAP_EXT_PRESET_LOAD_COMPAT: [*:0]const u8 = "clap.preset-load.draft/2";

pub fn isDiscoveryFactory(id: []const u8) bool {
    return std.mem.eql(u8, id, std.mem.span(CLAP_PRESET_DISCOVERY_FACTORY_ID)) or std.mem.eql(u8, id, std.mem.span(CLAP_PRESET_DISCOVERY_FACTORY_ID_COMPAT));
}

pub fn isPresetLoad(id: []const u8) bool {
    return std.mem.eql(u8, id, std.mem.span(CLAP_EXT_PRESET_LOAD)) or std.mem.eql(u8, id, std.mem.span(CLAP_EXT_PRESET_LOAD_COMPAT));
}

pub const LOCATION_FILE: u32 = 0;
pub const LOCATION_PLUGIN: u32 = 1;
pub const IS_FACTORY_CONTENT: u32 = 1 << 0;
pub const IS_USER_CONTENT: u32 = 1 << 1;

// ── The C types of the two extensions (clap/factory/preset-discovery.h,
// clap/ext/preset-load.h, CLAP 1.2) ──────────────────────────────────

pub const clap_universal_plugin_id_t = extern struct {
    abi: [*:0]const u8,
    id: [*:0]const u8,
};

pub const clap_preset_discovery_metadata_receiver_t = extern struct {
    receiver_data: ?*anyopaque,
    on_error: ?*const fn (*const clap_preset_discovery_metadata_receiver_t, i32, [*:0]const u8) callconv(.c) void,
    begin_preset: ?*const fn (*const clap_preset_discovery_metadata_receiver_t, ?[*:0]const u8, ?[*:0]const u8) callconv(.c) bool,
    add_plugin_id: ?*const fn (*const clap_preset_discovery_metadata_receiver_t, *const clap_universal_plugin_id_t) callconv(.c) void,
    set_soundpack_id: ?*const fn (*const clap_preset_discovery_metadata_receiver_t, [*:0]const u8) callconv(.c) void,
    set_flags: ?*const fn (*const clap_preset_discovery_metadata_receiver_t, u32) callconv(.c) void,
    add_creator: ?*const fn (*const clap_preset_discovery_metadata_receiver_t, [*:0]const u8) callconv(.c) void,
    set_description: ?*const fn (*const clap_preset_discovery_metadata_receiver_t, [*:0]const u8) callconv(.c) void,
    set_timestamps: ?*const fn (*const clap_preset_discovery_metadata_receiver_t, u64, u64) callconv(.c) void,
    add_feature: ?*const fn (*const clap_preset_discovery_metadata_receiver_t, [*:0]const u8) callconv(.c) void,
    add_extra_info: ?*const fn (*const clap_preset_discovery_metadata_receiver_t, [*:0]const u8, [*:0]const u8) callconv(.c) void,
};

pub const clap_preset_discovery_filetype_t = extern struct {
    name: [*:0]const u8,
    description: ?[*:0]const u8,
    file_extension: [*:0]const u8,
};

pub const clap_preset_discovery_location_t = extern struct {
    flags: u32,
    name: [*:0]const u8,
    kind: u32,
    location: ?[*:0]const u8,
};

pub const clap_preset_discovery_soundpack_t = extern struct {
    flags: u32,
    id: [*:0]const u8,
    name: [*:0]const u8,
    description: ?[*:0]const u8,
    homepage_url: ?[*:0]const u8,
    vendor: ?[*:0]const u8,
    image_path: ?[*:0]const u8,
    release_timestamp: u64,
};

pub const clap_preset_discovery_provider_descriptor_t = extern struct {
    clap_version: clap_plugin.clap_version_t,
    id: [*:0]const u8,
    name: [*:0]const u8,
    vendor: ?[*:0]const u8,
};

pub const clap_preset_discovery_provider_t = extern struct {
    desc: *const clap_preset_discovery_provider_descriptor_t,
    provider_data: ?*anyopaque,
    init: ?*const fn (*const clap_preset_discovery_provider_t) callconv(.c) bool,
    destroy: ?*const fn (*const clap_preset_discovery_provider_t) callconv(.c) void,
    get_metadata: ?*const fn (*const clap_preset_discovery_provider_t, u32, ?[*:0]const u8, *const clap_preset_discovery_metadata_receiver_t) callconv(.c) bool,
    get_extension: ?*const fn (*const clap_preset_discovery_provider_t, [*:0]const u8) callconv(.c) ?*const anyopaque,
};

pub const clap_preset_discovery_indexer_t = extern struct {
    clap_version: clap_plugin.clap_version_t,
    name: [*:0]const u8,
    vendor: ?[*:0]const u8,
    url: ?[*:0]const u8,
    version: ?[*:0]const u8,
    indexer_data: ?*anyopaque,
    declare_filetype: ?*const fn (*const clap_preset_discovery_indexer_t, *const clap_preset_discovery_filetype_t) callconv(.c) bool,
    declare_location: ?*const fn (*const clap_preset_discovery_indexer_t, *const clap_preset_discovery_location_t) callconv(.c) bool,
    declare_soundpack: ?*const fn (*const clap_preset_discovery_indexer_t, *const clap_preset_discovery_soundpack_t) callconv(.c) bool,
    get_extension: ?*const fn (*const clap_preset_discovery_indexer_t, [*:0]const u8) callconv(.c) ?*const anyopaque,
};

pub const clap_preset_discovery_factory_t = extern struct {
    count: ?*const fn (*const clap_preset_discovery_factory_t) callconv(.c) u32,
    get_descriptor: ?*const fn (*const clap_preset_discovery_factory_t, u32) callconv(.c) ?*const clap_preset_discovery_provider_descriptor_t,
    create: ?*const fn (*const clap_preset_discovery_factory_t, *const clap_preset_discovery_indexer_t, [*:0]const u8) callconv(.c) ?*const clap_preset_discovery_provider_t,
};

pub const clap_plugin_preset_load_t = extern struct {
    from_location: ?*const fn (*const clap_plugin.clap_plugin_t, u32, ?[*:0]const u8, ?[*:0]const u8) callconv(.c) bool,
};

pub const clap_host_preset_load_t = extern struct {
    on_error: ?*const fn (*const clap_plugin.clap_host_t, u32, ?[*:0]const u8, ?[*:0]const u8, i32, [*:0]const u8) callconv(.c) void,
    loaded: ?*const fn (*const clap_plugin.clap_host_t, u32, ?[*:0]const u8, ?[*:0]const u8) callconv(.c) void,
};

// ── Where the presets are ────────────────────────────────────────────

pub const Locations = struct {
    user_buf: [std.fs.max_path_bytes:0]u8 = undefined,
    user: ?[:0]const u8 = null,
    dirs: preset_library.FactoryDirs = .{},
    factory_bufs: [preset_library.FACTORY_DIRS_MAX][std.fs.max_path_bytes:0]u8 = undefined,

    /// The user's folder and the factory folders that exist, as the
    /// standalone finds them, and beside the `.clap` file.
    pub fn find(self: *Locations) void {
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        if (preset_library.defaultDir(&buf)) |dir| {
            @memcpy(self.user_buf[0..dir.len], dir);
            self.user_buf[dir.len] = 0;
            self.user = self.user_buf[0..dir.len :0];
        }
        if (pluginDir(&buf)) |dir| {
            // <prefix>/lib/clap/worldsynth.clap and <prefix>/lib/worldsynth.clap.
            var up: [std.fs.max_path_bytes]u8 = undefined;
            if (std.fmt.bufPrint(&up, "{s}/..", .{dir})) |d| self.dirs.addPrefix(d) else |_| {}
            self.dirs.addBeside(dir);
        }
        _ = self.dirs.findDefaults();
    }

    pub fn factoryCount(self: *const Locations) usize {
        return self.dirs.count;
    }

    /// A factory folder as C text.
    pub fn factory(self: *Locations, i: usize) [*:0]const u8 {
        const dir = self.dirs.path(i);
        @memcpy(self.factory_bufs[i][0..dir.len], dir);
        self.factory_bufs[i][dir.len] = 0;
        return &self.factory_bufs[i];
    }

    /// The folders a preset file a host names has its sound files in: the
    /// bank it lies in, the user's, the factory's.
    fn banksOf(self: *const Locations, path: []const u8, buf: *[2 + preset_library.FACTORY_DIRS_MAX][]const u8) []const []const u8 {
        var n: usize = 0;
        if (sample_names.bankOf(path)) |bank| {
            buf[0] = bank;
            n = 1;
        }
        if (!self.isFactory(path)) if (self.user) |user| {
            buf[n] = user;
            n += 1;
        };
        for (0..self.dirs.count) |i| {
            buf[n] = self.dirs.path(i);
            n += 1;
        }
        return buf[0..n];
    }

    /// What the window's browser calls the preset file at `path`: in a factory
    /// folder its path there, in the user's its name; elsewhere its name too.
    fn nameOf(self: *const Locations, path: []const u8) struct { bank: preset_library.Bank, name: []const u8 } {
        for (0..self.dirs.count) |i| if (below(self.dirs.path(i), path)) |name| return .{ .bank = .factory, .name = name };
        const own = (if (self.user) |user| below(user, path) else null) orelse std.fs.path.basename(path);
        return .{ .bank = .user, .name = if (std.mem.endsWith(u8, own, preset_library.EXTENSION)) own[0 .. own.len - preset_library.EXTENSION.len] else own };
    }

    /// The path of a file below `dir`, seen from there.
    fn below(dir: []const u8, path: []const u8) ?[]const u8 {
        return if (path.len > dir.len and std.mem.startsWith(u8, path, dir) and path[dir.len] == '/') path[dir.len + 1 ..] else null;
    }

    /// Whether a path is below the factory folders (factory content).
    pub fn isFactory(self: *const Locations, path: []const u8) bool {
        for (0..self.dirs.count) |i| if (below(self.dirs.path(i), path) != null) return true;
        return false;
    }
};

const DlInfo = extern struct {
    dli_fname: ?[*:0]const u8,
    dli_fbase: ?*anyopaque,
    dli_sname: ?[*:0]const u8,
    dli_saddr: ?*anyopaque,
};
extern "c" fn dladdr(addr: ?*const anyopaque, info: *DlInfo) c_int;

/// The folder of the shared object this code is in (the `.clap`), in `buf`.
fn pluginDir(buf: []u8) ?[]const u8 {
    var info: DlInfo = undefined;
    if (dladdr(@ptrCast(&pluginDir), &info) == 0) return null;
    const file = std.mem.span(info.dli_fname orelse return null);
    const dir = std.fs.path.dirname(file) orelse return null;
    if (dir.len > buf.len) return null;
    @memcpy(buf[0..dir.len], dir);
    return buf[0..dir.len];
}

// ── Discovery ────────────────────────────────────────────────────────

const provider_descriptor = clap_preset_discovery_provider_descriptor_t{
    .clap_version = clap_plugin.CLAP_VERSION,
    .id = "io.worldsynth.worldsynth.presets",
    .name = "WorldSynth presets",
    .vendor = "WorldSynth",
};

const filetype = clap_preset_discovery_filetype_t{
    .name = "WorldSynth preset",
    .description = "A WorldSynth sound: every parameter of its four layers, its scenes, MSEGs and patterns",
    .file_extension = "wsp",
};

const Provider = struct {
    provider: clap_preset_discovery_provider_t,
    indexer: *const clap_preset_discovery_indexer_t,
    locations: Locations = .{},
};

fn providerOf(p: *const clap_preset_discovery_provider_t) *Provider {
    return @ptrCast(@alignCast(p.provider_data.?));
}

fn providerInit(p: *const clap_preset_discovery_provider_t) callconv(.c) bool {
    const self = providerOf(p);
    const indexer = self.indexer;
    self.locations.find();
    const declare_filetype = indexer.declare_filetype orelse return false;
    const declare_location = indexer.declare_location orelse return false;
    if (!declare_filetype(indexer, &filetype)) return false;
    for (0..self.locations.factoryCount()) |i| {
        _ = declare_location(indexer, &.{ .flags = IS_FACTORY_CONTENT, .name = "WorldSynth factory", .kind = LOCATION_FILE, .location = self.locations.factory(i) });
    }
    if (self.locations.user) |dir| {
        // The folder exists before the host watches it.
        std.fs.cwd().makePath(dir) catch {};
        _ = declare_location(indexer, &.{ .flags = IS_USER_CONTENT, .name = "WorldSynth user presets", .kind = LOCATION_FILE, .location = dir.ptr });
    }
    return true;
}

fn providerDestroy(p: *const clap_preset_discovery_provider_t) callconv(.c) void {
    std.heap.page_allocator.destroy(providerOf(p));
}

fn providerGetExtension(_: *const clap_preset_discovery_provider_t, _: [*:0]const u8) callconv(.c) ?*const anyopaque {
    return null;
}

const plugin_id = clap_universal_plugin_id_t{ .abi = "clap", .id = clap_plugin.plugin_descriptor.id };

/// What a receiver is told of one preset file.
pub fn describe(
    receiver: *const clap_preset_discovery_metadata_receiver_t,
    path: []const u8,
    bytes: []const u8,
    factory: bool,
    /// Seconds since 1970 the file was written; for a file whose meta has no times.
    file_modified: i64,
) bool {
    const begin = receiver.begin_preset orelse return false;
    var name_buf: [format.NAME_MAX * 4 + 1]u8 = undefined;
    var meta_text: ?format.MetaOnly = null;
    defer if (meta_text) |*m| m.deinit();
    if (format.looksLikeJson(bytes)) {
        meta_text = format.readMeta(std.heap.page_allocator, bytes) catch return false;
    } else if (!clap_state.holds_state(bytes)) return false;
    const meta: format.Meta = if (meta_text) |m| m.meta else .{};
    const name = if (meta.name.len > 0) meta.name else std.fs.path.stem(path);
    const z = std.fmt.bufPrintZ(&name_buf, "{s}", .{name[0..@min(name.len, format.NAME_MAX * 4)]}) catch return false;
    if (!begin(receiver, z.ptr, null)) return false;
    if (receiver.add_plugin_id) |add| add(receiver, &plugin_id);
    if (receiver.set_flags) |set| set(receiver, if (factory) IS_FACTORY_CONTENT else IS_USER_CONTENT);
    var buf: [format.DESCRIPTION_MAX + 1]u8 = undefined;
    if (meta.author.len > 0) {
        if (receiver.add_creator) |add| add(receiver, (std.fmt.bufPrintZ(&buf, "{s}", .{meta.author}) catch return true).ptr);
    }
    if (meta.description.len > 0) {
        if (receiver.set_description) |set| set(receiver, (std.fmt.bufPrintZ(&buf, "{s}", .{meta.description}) catch return true).ptr);
    }
    if (receiver.set_timestamps) |set| {
        const modified = if (meta.modified > 0) meta.modified else file_modified;
        const created = if (meta.created > 0) meta.created else modified;
        set(receiver, @intCast(@max(created, 0)), @intCast(@max(modified, 0)));
    }
    if (receiver.add_feature) |add| {
        // The category, the tags and the engines, each once (an engine is
        // also a tag): the host maps them to its own.
        var told: [1 + 2 * 16][]const u8 = undefined;
        var count: usize = 0;
        const lists = [_][]const []const u8{ if (meta.category.len > 0) &.{meta.category} else &.{}, meta.tags, meta.engines };
        for (lists) |list| {
            for (list) |feature| {
                var seen = false;
                for (told[0..count]) |t| seen = seen or std.mem.eql(u8, t, feature);
                if (seen or count == told.len) continue;
                told[count] = feature;
                count += 1;
                add(receiver, (std.fmt.bufPrintZ(&buf, "{s}", .{feature}) catch return true).ptr);
            }
        }
    }
    return true;
}

fn providerGetMetadata(p: *const clap_preset_discovery_provider_t, kind: u32, location: ?[*:0]const u8, receiver: *const clap_preset_discovery_metadata_receiver_t) callconv(.c) bool {
    const self = providerOf(p);
    if (kind != LOCATION_FILE) return false;
    const path = std.mem.span(location orelse return false);
    const bytes = std.fs.cwd().readFileAlloc(std.heap.page_allocator, path, preset_library.FILE_MAX) catch {
        if (receiver.on_error) |on_error| on_error(receiver, 0, "WorldSynth: the preset file cannot be read");
        return false;
    };
    defer std.heap.page_allocator.free(bytes);
    const modified: i64 = if (std.fs.cwd().statFile(path)) |stat| @intCast(@divFloor(stat.mtime, std.time.ns_per_s)) else |_| 0;
    return describe(receiver, path, bytes, self.locations.isFactory(path), modified);
}

fn factoryCount(_: *const clap_preset_discovery_factory_t) callconv(.c) u32 {
    return 1;
}

fn factoryGetDescriptor(_: *const clap_preset_discovery_factory_t, index: u32) callconv(.c) ?*const clap_preset_discovery_provider_descriptor_t {
    return if (index == 0) &provider_descriptor else null;
}

fn factoryCreate(_: *const clap_preset_discovery_factory_t, indexer: *const clap_preset_discovery_indexer_t, id: [*:0]const u8) callconv(.c) ?*const clap_preset_discovery_provider_t {
    if (!std.mem.eql(u8, std.mem.span(id), std.mem.span(provider_descriptor.id))) return null;
    const self = std.heap.page_allocator.create(Provider) catch return null;
    self.* = .{ .provider = .{
        .desc = &provider_descriptor,
        .provider_data = self,
        .init = providerInit,
        .destroy = providerDestroy,
        .get_metadata = providerGetMetadata,
        .get_extension = providerGetExtension,
    }, .indexer = indexer };
    return &self.provider;
}

pub const discovery_factory = clap_preset_discovery_factory_t{
    .count = factoryCount,
    .get_descriptor = factoryGetDescriptor,
    .create = factoryCreate,
};

// ── Load ─────────────────────────────────────────────────────────────

fn fromLocation(plugin: *const clap_plugin.clap_plugin_t, kind: u32, location: ?[*:0]const u8, load_key: ?[*:0]const u8) callconv(.c) bool {
    const synth = clap_plugin.get_synth(plugin) orelse return false;
    if (kind != LOCATION_FILE) return reportError(synth, kind, location, load_key, "WorldSynth keeps its presets in files");
    const path = std.mem.span(location orelse return reportError(synth, kind, location, load_key, "no file named"));
    const bytes = std.fs.cwd().readFileAlloc(std.heap.page_allocator, path, preset_library.FILE_MAX) catch
        return reportError(synth, kind, location, load_key, "the preset file cannot be read");
    defer std.heap.page_allocator.free(bytes);
    var locations = Locations{};
    locations.find();
    var report = format.Report{};
    var banks: [2 + preset_library.FACTORY_DIRS_MAX][]const u8 = undefined;
    if (!clap_state.load_into_plugin(synth, bytes, locations.banksOf(path, &banks), &report)) return reportError(synth, kind, location, load_key, "the file holds no WorldSynth preset");
    clap_state.tell_host_values_changed(synth);
    const named = locations.nameOf(path);
    host_load.preset(synth, named.bank, named.name, &report);
    if (hostPresetLoad(synth)) |ext| {
        if (ext.loaded) |loaded| loaded(synth.host, kind, location, load_key);
    }
    return true;
}

fn hostPresetLoad(synth: *clap_plugin.SynthPlugin) ?*const clap_host_preset_load_t {
    const get = synth.host.get_extension orelse return null;
    const ext = get(synth.host, CLAP_EXT_PRESET_LOAD) orelse get(synth.host, CLAP_EXT_PRESET_LOAD_COMPAT) orelse return null;
    return @ptrCast(@alignCast(ext));
}

fn reportError(synth: *clap_plugin.SynthPlugin, kind: u32, location: ?[*:0]const u8, load_key: ?[*:0]const u8, msg: [*:0]const u8) bool {
    if (hostPresetLoad(synth)) |ext| {
        if (ext.on_error) |on_error| on_error(synth.host, kind, location, load_key, 0, msg);
    }
    return false;
}

pub const ext_preset_load = clap_plugin_preset_load_t{ .from_location = fromLocation };

// ── The plugin window's library ──────────────────────────────────────

fn pluginHost(ctx: ?*anyopaque) preset_library.Host {
    const synth: *clap_plugin.SynthPlugin = @ptrCast(@alignCast(ctx.?));
    return .{
        .states = clap_state.layers_of_plugin(synth),
        .managers = clap_state.scene_managers_of_plugin(synth),
        .ctx = synth,
        .tail = clap_state.tail_of_plugin(synth),
        .resolve = pluginHost,
        .load_bytes = pluginLoad,
    };
}

fn pluginLoad(ctx: ?*anyopaque, bytes: []const u8, banks: []const []const u8, report: *format.Report) bool {
    const synth: *clap_plugin.SynthPlugin = @ptrCast(@alignCast(ctx.?));
    return clap_state.load_into_plugin(synth, bytes, banks, report);
}

/// The presets for the plugin's window: the user's folder and the factory
/// bank as the standalone has them (and beside the `.clap`); saves come
/// from the layers that sound, loads go in as a state the host loads.
/// Null where there is no home folder. The caller deinits it.
pub fn openLibrary(synth: *clap_plugin.SynthPlugin) ?*preset_library.PresetLibrary {
    var locations = Locations{};
    locations.find();
    const user = locations.user orelse return null;
    const library = preset_library.PresetLibrary.init(std.heap.page_allocator, pluginHost(synth), user) catch return null;
    for (0..locations.dirs.count) |i| _ = library.addFactoryDir(locations.dirs.path(i));
    // Not for the windows the tests open: they have the folder of whoever
    // runs them, and a test writes into no one's presets.
    if (!@import("builtin").is_test) library.catchUp();
    return library;
}

// ── Tests ────────────────────────────────────────────────────────────

const testing = std.testing;

const Received = struct {
    began: usize = 0,
    name: [128]u8 = undefined,
    name_len: usize = 0,
    flags: u32 = 0,
    creator: [64]u8 = undefined,
    creator_len: usize = 0,
    features: [16][32]u8 = undefined,
    feature_lens: [16]usize = undefined,
    feature_count: usize = 0,
    plugin_ids: usize = 0,

    fn of(r: *const clap_preset_discovery_metadata_receiver_t) *Received {
        return @ptrCast(@alignCast(r.receiver_data.?));
    }
    fn onError(_: *const clap_preset_discovery_metadata_receiver_t, _: i32, _: [*:0]const u8) callconv(.c) void {}
    fn begin(r: *const clap_preset_discovery_metadata_receiver_t, name: ?[*:0]const u8, _: ?[*:0]const u8) callconv(.c) bool {
        const self = of(r);
        self.began += 1;
        const n = std.mem.span(name.?);
        @memcpy(self.name[0..n.len], n);
        self.name_len = n.len;
        return true;
    }
    fn addPluginId(r: *const clap_preset_discovery_metadata_receiver_t, id: *const clap_universal_plugin_id_t) callconv(.c) void {
        if (std.mem.eql(u8, std.mem.span(id.id), std.mem.span(clap_plugin.plugin_descriptor.id))) of(r).plugin_ids += 1;
    }
    fn setSoundpack(_: *const clap_preset_discovery_metadata_receiver_t, _: [*:0]const u8) callconv(.c) void {}
    fn setFlags(r: *const clap_preset_discovery_metadata_receiver_t, flags: u32) callconv(.c) void {
        of(r).flags = flags;
    }
    fn addCreator(r: *const clap_preset_discovery_metadata_receiver_t, c: [*:0]const u8) callconv(.c) void {
        const self = of(r);
        const n = std.mem.span(c);
        @memcpy(self.creator[0..n.len], n);
        self.creator_len = n.len;
    }
    fn setDescription(_: *const clap_preset_discovery_metadata_receiver_t, _: [*:0]const u8) callconv(.c) void {}
    fn setTimestamps(_: *const clap_preset_discovery_metadata_receiver_t, _: u64, _: u64) callconv(.c) void {}
    fn addFeature(r: *const clap_preset_discovery_metadata_receiver_t, f: [*:0]const u8) callconv(.c) void {
        const self = of(r);
        const n = std.mem.span(f);
        @memcpy(self.features[self.feature_count][0..n.len], n);
        self.feature_lens[self.feature_count] = n.len;
        self.feature_count += 1;
    }
    fn addExtra(_: *const clap_preset_discovery_metadata_receiver_t, _: [*:0]const u8, _: [*:0]const u8) callconv(.c) void {}

    fn receiver(self: *Received) clap_preset_discovery_metadata_receiver_t {
        return .{
            .receiver_data = self,
            .on_error = onError,
            .begin_preset = begin,
            .add_plugin_id = addPluginId,
            .set_soundpack_id = setSoundpack,
            .set_flags = setFlags,
            .add_creator = addCreator,
            .set_description = setDescription,
            .set_timestamps = setTimestamps,
            .add_feature = addFeature,
            .add_extra_info = addExtra,
        };
    }

    fn hasFeature(self: *const Received, f: []const u8) bool {
        for (0..self.feature_count) |i| {
            if (std.mem.eql(u8, self.features[i][0..self.feature_lens[i]], f)) return true;
        }
        return false;
    }
};

test "clap presets: the host is told a preset's name, maker, flags and its category, tags and engines as features (#202)" {
    const text =
        \\{"worldsynth_preset": 2, "meta": {"name": "Glass Choir", "category": "pad", "tags": ["airy", "wide"],
        \\ "author": "WorldSynth", "description": "x", "created": 5, "modified": 6, "engines": ["wavetable"]}, "layers": []}
    ;
    var got = Received{};
    const r = got.receiver();
    try testing.expect(describe(&r, "/x/wt-pad-glass-choir-001.wsp", text, true, 0));
    try testing.expectEqual(@as(usize, 1), got.began);
    try testing.expectEqualStrings("Glass Choir", got.name[0..got.name_len]);
    try testing.expectEqualStrings("WorldSynth", got.creator[0..got.creator_len]);
    try testing.expectEqual(IS_FACTORY_CONTENT, got.flags);
    try testing.expectEqual(@as(usize, 1), got.plugin_ids);
    try testing.expect(got.hasFeature("pad") and got.hasFeature("airy") and got.hasFeature("wide") and got.hasFeature("wavetable"));
    try testing.expectEqual(@as(usize, 4), got.feature_count);

    // An older file is named by its file; what is no preset is not one.
    var old = Received{};
    const r2 = old.receiver();
    var preset = @import("flatbuf.zig").PresetSchema.init();
    var buf: [@import("flatbuf.zig").SERIALIZED_SIZE]u8 = undefined;
    const fb = try @import("flatbuf.zig").serialize(&preset, &buf);
    try testing.expect(describe(&r2, "/u/My Bass.wsp", fb, false, 1700000000));
    try testing.expectEqualStrings("My Bass", old.name[0..old.name_len]);
    try testing.expectEqual(IS_USER_CONTENT, old.flags);
    var none = Received{};
    const r3 = none.receiver();
    try testing.expect(!describe(&r3, "/u/x.wsp", "not a preset", false, 0));
    // An engine that is also a tag is told once.
    const twice =
        \\{"worldsynth_preset": 2, "meta": {"name": "FM", "category": "init", "tags": ["fm", "clean"], "engines": ["fm"]}}
    ;
    var once = Received{};
    const r4 = once.receiver();
    try testing.expect(describe(&r4, "/f/init-fm.wsp", twice, true, 0));
    try testing.expectEqual(@as(usize, 3), once.feature_count);
    try testing.expectEqual(@as(usize, 0), none.began);
}

test "clap presets: the provider is found by its id and declares the file type and the folders (#202)" {
    const Indexer = struct {
        filetypes: usize = 0,
        locations: usize = 0,
        user_locations: usize = 0,
        fn of(i: *const clap_preset_discovery_indexer_t) *@This() {
            return @ptrCast(@alignCast(i.indexer_data.?));
        }
        fn filetype(i: *const clap_preset_discovery_indexer_t, f: *const clap_preset_discovery_filetype_t) callconv(.c) bool {
            if (std.mem.eql(u8, std.mem.span(f.file_extension), "wsp")) of(i).filetypes += 1;
            return true;
        }
        fn location(i: *const clap_preset_discovery_indexer_t, l: *const clap_preset_discovery_location_t) callconv(.c) bool {
            of(i).locations += 1;
            if (l.flags == IS_USER_CONTENT and l.kind == LOCATION_FILE) of(i).user_locations += 1;
            return true;
        }
        fn soundpack(_: *const clap_preset_discovery_indexer_t, _: *const clap_preset_discovery_soundpack_t) callconv(.c) bool {
            return true;
        }
        fn ext(_: *const clap_preset_discovery_indexer_t, _: [*:0]const u8) callconv(.c) ?*const anyopaque {
            return null;
        }
    };
    var seen = Indexer{};
    const indexer = clap_preset_discovery_indexer_t{
        .clap_version = clap_plugin.CLAP_VERSION,
        .name = "test",
        .vendor = null,
        .url = null,
        .version = null,
        .indexer_data = &seen,
        .declare_filetype = Indexer.filetype,
        .declare_location = Indexer.location,
        .declare_soundpack = Indexer.soundpack,
        .get_extension = Indexer.ext,
    };
    const f = &discovery_factory;
    try testing.expectEqual(@as(u32, 1), f.count.?(f));
    const desc = f.get_descriptor.?(f, 0).?;
    try testing.expect(f.create.?(f, &indexer, "no.such.provider") == null);
    const provider = f.create.?(f, &indexer, desc.id).?;
    defer provider.destroy.?(provider);
    try testing.expect(provider.init.?(provider));
    try testing.expectEqual(@as(usize, 1), seen.filetypes);
    // The user's folder at least (the test has a home); factory folders where installed.
    try testing.expect(seen.user_locations == 1);
    try testing.expect(seen.locations >= 1);
}
