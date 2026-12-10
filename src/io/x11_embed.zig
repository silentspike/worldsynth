//! The plugin's window in the host's window (#524): the GTK window of
//! `--ui-only` is hung into the X11 window the host gave the plugin
//! (gui.set_parent), and the lines on its stdin control it.
//!
//! Hand-written bindings (no @cImport): GDK's X11 backend and Xlib.
const std = @import("std");

const GtkWidget = opaque {};
const GdkWindow = opaque {};
const GdkDisplay = opaque {};
const XDisplay = opaque {};

extern "gtk-3" fn gtk_widget_get_window(widget: *GtkWidget) ?*GdkWindow;
extern "gtk-3" fn gtk_window_set_decorated(window: *GtkWidget, setting: c_int) void;
extern "gtk-3" fn gtk_window_resize(window: *GtkWidget, width: c_int, height: c_int) void;
extern "gtk-3" fn gtk_widget_show(widget: *GtkWidget) void;
extern "gtk-3" fn gtk_widget_hide(widget: *GtkWidget) void;
extern "gtk-3" fn gtk_widget_realize(widget: *GtkWidget) void;
extern "gdk-3" fn gdk_window_get_display(window: *GdkWindow) ?*GdkDisplay;
extern "gdk-3" fn gdk_x11_window_get_xid(window: *GdkWindow) c_ulong;
extern "gdk-3" fn gdk_x11_display_get_xdisplay(display: *GdkDisplay) ?*XDisplay;
extern "X11" fn XReparentWindow(display: *XDisplay, w: c_ulong, parent: c_ulong, x: c_int, y: c_int) c_int;
extern "X11" fn XMapWindow(display: *XDisplay, w: c_ulong) c_int;
extern "X11" fn XResizeWindow(display: *XDisplay, w: c_ulong, width: c_uint, height: c_uint) c_int;
extern "X11" fn XSetInputFocus(display: *XDisplay, focus: c_ulong, revert_to: c_int, time: c_ulong) c_int;
extern "X11" fn XFlush(display: *XDisplay) c_int;
extern "X11" fn XOpenDisplay(name: ?[*:0]const u8) ?*XDisplay;
extern "X11" fn XCloseDisplay(display: *XDisplay) c_int;
extern "X11" fn XCreateSimpleWindow(display: *XDisplay, parent: c_ulong, x: c_int, y: c_int, width: c_uint, height: c_uint, border_width: c_uint, border: c_ulong, background: c_ulong) c_ulong;
extern "X11" fn XUnmapWindow(display: *XDisplay, w: c_ulong) c_int;
extern "X11" fn XDestroyWindow(display: *XDisplay, w: c_ulong) c_int;
extern "X11" fn XSync(display: *XDisplay, discard: c_int) c_int;

const RevertToParent: c_int = 2;
const CurrentTime: c_ulong = 0;

/// The plugin's own window in the host's (#524): made, mapped and synced
/// before set_parent returns, so that a host that looks for the plugin's
/// window right after set_parent or show finds it (Bitwig threw away 3 of
/// 18 openings, the first cold start among them, when the window was the
/// GTK one, which came up only seconds later). The window's program hangs
/// itself into this one. Its own connection to the X server, used on the
/// host's main thread only (where CLAP calls the gui extension).
pub const Container = struct {
    display: *XDisplay,
    window: c_ulong,

    /// The background until the UI has drawn: the UI's own (--bg-base).
    const BACKGROUND: c_ulong = 0x0E0E11;

    pub fn create(parent: u64, width: u32, height: u32) ?Container {
        const display = XOpenDisplay(null) orelse return null;
        const window = XCreateSimpleWindow(display, @intCast(parent), 0, 0, @max(width, 1), @max(height, 1), 0, 0, BACKGROUND);
        if (window == 0) {
            _ = XCloseDisplay(display);
            return null;
        }
        _ = XMapWindow(display, window);
        // Made on the server before this returns: the host sees it at once.
        _ = XSync(display, 0);
        return .{ .display = display, .window = window };
    }

    /// Into another window of the host (set_parent again).
    pub fn reparent(self: *const Container, parent: u64) void {
        _ = XReparentWindow(self.display, self.window, @intCast(parent), 0, 0);
        _ = XMapWindow(self.display, self.window);
        _ = XSync(self.display, 0);
    }

    pub fn resize(self: *const Container, width: u32, height: u32) void {
        _ = XResizeWindow(self.display, self.window, @max(width, 1), @max(height, 1));
        _ = XFlush(self.display);
    }

    pub fn show(self: *const Container) void {
        _ = XMapWindow(self.display, self.window);
        _ = XSync(self.display, 0);
    }

    pub fn hide(self: *const Container) void {
        _ = XUnmapWindow(self.display, self.window);
        _ = XFlush(self.display);
    }

    pub fn destroy(self: *const Container) void {
        _ = XDestroyWindow(self.display, self.window);
        _ = XSync(self.display, 0);
        _ = XCloseDisplay(self.display);
    }
};

/// A control line of the plugin to its window.
pub const Control = union(enum) {
    size: struct { width: u32, height: u32 },
    show,
    hide,
    parent: u64,
    focus,
};

/// The control a line means; null for anything else (it is ignored).
pub fn parseControl(line: []const u8) ?Control {
    var words = std.mem.tokenizeAny(u8, line, " \t\r\n");
    const verb = words.next() orelse return null;
    if (std.mem.eql(u8, verb, "show")) return .show;
    if (std.mem.eql(u8, verb, "hide")) return .hide;
    if (std.mem.eql(u8, verb, "focus")) return .focus;
    if (std.mem.eql(u8, verb, "parent")) {
        const id = std.fmt.parseInt(u64, words.next() orelse return null, 10) catch return null;
        return .{ .parent = id };
    }
    if (std.mem.eql(u8, verb, "size")) {
        const w = std.fmt.parseInt(u32, words.next() orelse return null, 10) catch return null;
        const h = std.fmt.parseInt(u32, words.next() orelse return null, 10) catch return null;
        if (w == 0 or h == 0 or w > 16384 or h > 16384) return null;
        return .{ .size = .{ .width = w, .height = h } };
    }
    return null;
}

/// `--window-size WxH`.
pub fn parseSize(arg: []const u8) ?struct { width: u32, height: u32 } {
    const x = std.mem.indexOfScalar(u8, arg, 'x') orelse return null;
    const w = std.fmt.parseInt(u32, arg[0..x], 10) catch return null;
    const h = std.fmt.parseInt(u32, arg[x + 1 ..], 10) catch return null;
    if (w == 0 or h == 0) return null;
    return .{ .width = w, .height = h };
}

/// The GTK window `window` (realized) into the X11 window `parent`, at its
/// corner and at `width` x `height` (0: as it is). Mapped as a toplevel
/// before, the window manager may have given it another size (1213 x 768
/// for 1600 x 1000 under XWayland's scaling); hung in, no window manager
/// sizes it, so the size is set again, to GTK and to the X server.
pub fn hangInto(window: *anyopaque, parent: u64, width: u32, height: u32) bool {
    const widget: *GtkWidget = @ptrCast(window);
    gtk_window_set_decorated(widget, 0);
    gtk_widget_realize(widget);
    const gdk_window = gtk_widget_get_window(widget) orelse return false;
    const display = gdk_window_get_display(gdk_window) orelse return false;
    const xdisplay = gdk_x11_display_get_xdisplay(display) orelse return false;
    const own = gdk_x11_window_get_xid(gdk_window);
    _ = XReparentWindow(xdisplay, own, @intCast(parent), 0, 0);
    if (width > 0 and height > 0) {
        gtk_window_resize(widget, @intCast(width), @intCast(height));
        _ = XResizeWindow(xdisplay, own, width, height);
    }
    _ = XMapWindow(xdisplay, own);
    _ = XFlush(xdisplay);
    return true;
}

/// A size to GTK and to the X server: a window hung into another has no
/// window manager to answer GTK's request.
fn resize(widget: *GtkWidget, width: u32, height: u32) void {
    gtk_window_resize(widget, @intCast(width), @intCast(height));
    const gdk_window = gtk_widget_get_window(widget) orelse return;
    const display = gdk_window_get_display(gdk_window) orelse return;
    const xdisplay = gdk_x11_display_get_xdisplay(display) orelse return;
    _ = XResizeWindow(xdisplay, gdk_x11_window_get_xid(gdk_window), width, height);
    _ = XFlush(xdisplay);
}

/// Keyboard to the window: a window hung into another gets no focus of its
/// own from the window manager, so a click in it takes it.
pub fn takeFocus(window: *anyopaque) void {
    const widget: *GtkWidget = @ptrCast(window);
    const gdk_window = gtk_widget_get_window(widget) orelse return;
    const display = gdk_window_get_display(gdk_window) orelse return;
    const xdisplay = gdk_x11_display_get_xdisplay(display) orelse return;
    _ = XSetInputFocus(xdisplay, gdk_x11_window_get_xid(gdk_window), RevertToParent, CurrentTime);
    _ = XFlush(xdisplay);
}

/// A control applied to the window (on the GTK thread).
pub fn apply(window: *anyopaque, control: Control) void {
    const widget: *GtkWidget = @ptrCast(window);
    switch (control) {
        .size => |s| resize(widget, s.width, s.height),
        .show => gtk_widget_show(widget),
        .hide => gtk_widget_hide(widget),
        .parent => |p| _ = hangInto(window, p, 0, 0),
        .focus => takeFocus(window),
    }
}

test "the plugin's control lines and what is no control" {
    try std.testing.expectEqual(Control.show, parseControl("show\n").?);
    try std.testing.expectEqual(Control.hide, parseControl("hide").?);
    const size = parseControl("size 1280 800\n").?;
    try std.testing.expectEqual(@as(u32, 1280), size.size.width);
    try std.testing.expectEqual(@as(u32, 800), size.size.height);
    try std.testing.expectEqual(@as(u64, 4194311), parseControl("parent 4194311").?.parent);
    try std.testing.expect(parseControl("size 0 800") == null);
    try std.testing.expect(parseControl("size 1280") == null);
    try std.testing.expect(parseControl("parent x") == null);
    try std.testing.expect(parseControl("rm -rf /") == null);
    try std.testing.expect(parseControl("") == null);
    const s = parseSize("1600x1000").?;
    try std.testing.expectEqual(@as(u32, 1600), s.width);
    try std.testing.expect(parseSize("1600") == null);
    try std.testing.expect(parseSize("0x10") == null);
}
