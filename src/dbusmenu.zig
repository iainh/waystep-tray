//! An item's menu, read over com.canonical.dbusmenu and drawn as a
//! WayStep pop-up menu (wstk's menu.zig). The menu is read when it is
//! asked for, with its submenus; a submenu the program fills only as it
//! opens is read then. Choosing an entry sends the program a "clicked"
//! event with the entry's id.

const std = @import("std");
const c = @import("c");
const toolkit = @import("toolkit");
const menu = toolkit.menu;
const raster = toolkit.raster;
const gv = @import("gvariant.zig");
const Icons = @import("icons.zig").Icons;

const gpa = std.heap.c_allocator;
const log = std.log.scoped(.dbusmenu);

const iface = "com.canonical.dbusmenu";
/// The layout's type: an entry's id, properties and children.
const layout_type = "(ia{sv}av)";

/// Device pixels the menus' 16-pixel icons are read at, for a scaled
/// output.
const icon_px = 32;

/// One menu at a time: the one open or being read.
pub const Client = struct {
    conn: *c.GDBusConnection,
    icons: *Icons,
    /// Told the entries read for `request`, allocated with the
    /// allocator it gave, or null when the program has no menu there.
    ready: *const fn (ctx: *anyopaque, items: ?[]const menu.Item) void,
    ctx: *anyopaque,
    service: ?[:0]u8 = null,
    path: ?[:0]u8 = null,
    alloc: std.mem.Allocator = gpa,
    /// Counts requests, so a late reply to an earlier one is dropped.
    gen: u32 = 0,
    /// Pictures the program sent for entries, freed with the menu.
    images: std.ArrayList(*raster.Image) = .empty,

    const Pending = struct { client: *Client, gen: u32 };

    /// Reads the menu at `path` on `service`, the entries allocated with
    /// `alloc`; `ready` is told when they come.
    pub fn request(cl: *Client, service: []const u8, path: []const u8, alloc: std.mem.Allocator) void {
        cl.reset();
        cl.gen +%= 1;
        cl.alloc = alloc;
        cl.service = gpa.dupeSentinel(u8, service, 0) catch return cl.ready(cl.ctx, null);
        cl.path = gpa.dupeSentinel(u8, path, 0) catch return cl.ready(cl.ctx, null);
        // Programs fill their menus as they are about to show.
        cl.call("AboutToShow", c.g_variant_new("(i)", @as(c_int, 0)));
        const p = gpa.create(Pending) catch return cl.ready(cl.ctx, null);
        p.* = .{ .client = cl, .gen = cl.gen };
        c.g_dbus_connection_call(cl.conn, cl.service.?, cl.path.?, iface, "GetLayout", layoutArgs(0), gv.vt("(u" ++ layout_type ++ ")"), c.G_DBUS_CALL_FLAGS_NONE, 5000, null, onLayout, p);
    }

    fn layoutArgs(id: i32) ?*c.GVariant {
        // The whole tree under `id`, with every property.
        return c.g_variant_new("(ii@as)", @as(c_int, id), @as(c_int, -1), c.g_variant_new_strv(null, 0));
    }

    fn onLayout(source: ?*c.GObject, res: ?*c.GAsyncResult, data: ?*anyopaque) callconv(.c) void {
        const p: *Pending = @ptrCast(@alignCast(data));
        defer gpa.destroy(p);
        const cl = p.client;
        var err: ?*c.GError = null;
        const reply = c.g_dbus_connection_call_finish(@ptrCast(source), res, &err);
        defer if (reply) |r| c.g_variant_unref(r);
        if (err) |e| {
            log.info("no menu: {s}", .{e.*.message});
            c.g_error_free(e);
        }
        if (p.gen != cl.gen) return;
        const r = reply orelse return cl.ready(cl.ctx, null);
        const layout = c.g_variant_get_child_value(r, 1);
        defer c.g_variant_unref(layout);
        const items = cl.children(cl.alloc, layout) catch return cl.ready(cl.ctx, null);
        cl.ready(cl.ctx, if (items.len > 0) items else null);
    }

    /// The menu opened: the program may start updating it.
    pub fn opened(cl: *Client) void {
        cl.event(0, "opened");
    }

    /// The menu closed with nothing chosen.
    pub fn closed(cl: *Client) void {
        cl.event(0, "closed");
        cl.reset();
    }

    /// Entry `id` was chosen; the menu has closed.
    pub fn clicked(cl: *Client, id: usize) void {
        cl.event(@intCast(id), "clicked");
        cl.event(0, "closed");
        cl.reset();
    }

    fn event(cl: *Client, id: i32, what: [*:0]const u8) void {
        if (cl.service == null) return;
        cl.call("Event", c.g_variant_new("(isvu)", @as(c_int, id), what, c.g_variant_new_int32(0), @as(c_uint, 0)));
    }

    fn call(cl: *Client, method: [*:0]const u8, params: ?*c.GVariant) void {
        c.g_dbus_connection_call(cl.conn, cl.service.?, cl.path.?, iface, method, params, null, c.G_DBUS_CALL_FLAGS_NONE, -1, null, null, null);
    }

    fn reset(cl: *Client) void {
        if (cl.service) |s| gpa.free(s);
        if (cl.path) |s| gpa.free(s);
        cl.service = null;
        cl.path = null;
        for (cl.images.items) |img| img.release();
        cl.images.clearRetainingCapacity();
    }

    /// For `Menus.nav`: the entries of submenu `id_text`, which the
    /// program fills only as it opens, read while the menu waits (at
    /// most a second).
    pub fn submenu(ctx: *anyopaque, a: std.mem.Allocator, id_text: []const u8) []const menu.Item {
        const cl: *Client = @ptrCast(@alignCast(ctx));
        const id = std.fmt.parseInt(i32, id_text, 10) catch return &.{};
        if (cl.service == null) return &.{};
        const about = c.g_dbus_connection_call_sync(cl.conn, cl.service.?, cl.path.?, iface, "AboutToShow", c.g_variant_new("(i)", @as(c_int, id)), null, c.G_DBUS_CALL_FLAGS_NONE, 1000, null, null);
        if (about) |v| c.g_variant_unref(v);
        const reply = c.g_dbus_connection_call_sync(cl.conn, cl.service.?, cl.path.?, iface, "GetLayout", layoutArgs(id), gv.vt("(u" ++ layout_type ++ ")"), c.G_DBUS_CALL_FLAGS_NONE, 1000, null, null) orelse return &.{};
        defer c.g_variant_unref(reply);
        const layout = c.g_variant_get_child_value(reply, 1);
        defer c.g_variant_unref(layout);
        return cl.children(a, layout) catch &.{};
    }

    /// The entries for the children of `layout`, a (ia{sv}av).
    fn children(cl: *Client, a: std.mem.Allocator, layout: ?*c.GVariant) ![]const menu.Item {
        return toItems(a, layout, .{ .ctx = cl, .icon = iconFor });
    }

    fn iconFor(ctx: *anyopaque, name: []const u8, png: []const u8) ?*raster.Image {
        const cl: *Client = @ptrCast(@alignCast(ctx));
        if (name.len > 0) if (cl.icons.get(name, "", icon_px)) |img| return img;
        if (png.len == 0) return null;
        const img = decodePng(png) orelse return null;
        cl.images.append(gpa, img) catch {
            img.release();
            return null;
        };
        return img;
    }
};

/// A PNG in memory, read through a memfd: the toolkit's decoders read
/// files.
fn decodePng(data: []const u8) ?*raster.Image {
    const fd = c.memfd_create("dbusmenu-icon", c.MFD_CLOEXEC);
    if (fd < 0) return null;
    defer _ = c.close(fd);
    if (c.write(fd, data.ptr, data.len) != @as(isize, @intCast(data.len))) return null;
    var buf: [32]u8 = undefined;
    const p = std.fmt.bufPrintSentinel(&buf, "/proc/self/fd/{d}", .{fd}, 0) catch return null;
    return raster.loadImage(gpa, p, .{}) catch null;
}

/// Finds the picture for an entry with icon-name `name` or icon-data
/// `png`.
pub const IconSource = struct {
    ctx: *anyopaque,
    icon: *const fn (ctx: *anyopaque, name: []const u8, png: []const u8) ?*raster.Image,
};

/// The menu entries for the children of `layout`, a dbusmenu layout
/// (ia{sv}av), allocated with `a`. Hidden entries are left out; a
/// submenu the program fills only as it opens becomes a `nav` entry
/// whose path is its id.
pub fn toItems(a: std.mem.Allocator, layout: ?*c.GVariant, icons: ?IconSource) ![]const menu.Item {
    const kids = c.g_variant_get_child_value(layout, 2);
    defer c.g_variant_unref(kids);
    var out: std.ArrayList(menu.Item) = .empty;
    for (0..c.g_variant_n_children(kids)) |i| {
        const boxed = c.g_variant_get_child_value(kids, i);
        defer c.g_variant_unref(boxed);
        const child = c.g_variant_get_variant(boxed);
        defer c.g_variant_unref(child);
        if (c.g_variant_is_of_type(child, gv.vt(layout_type)) == 0) continue;
        const idv = c.g_variant_get_child_value(child, 0);
        const id = c.g_variant_get_int32(idv);
        c.g_variant_unref(idv);
        const props = c.g_variant_get_child_value(child, 1);
        defer c.g_variant_unref(props);
        if (!gv.lookupBool(props, "visible", true)) continue;
        if (std.mem.eql(u8, gv.lookupStr(a, props, "type", "s"), "separator")) {
            try out.append(a, .{ .separator = true });
            continue;
        }
        var it: menu.Item = .{
            .label = try menu.withoutMnemonic(a, gv.lookupStr(a, props, "label", "s")),
            .id = @intCast(@max(id, 0)),
            .enabled = gv.lookupBool(props, "enabled", true),
        };
        const toggle = gv.lookupStr(a, props, "toggle-type", "s");
        if (std.mem.eql(u8, toggle, "checkmark") or std.mem.eql(u8, toggle, "radio"))
            it.check = gv.lookupInt(props, "toggle-state", 0) == 1;
        it.key = try shortcut(a, props);
        if (icons) |src| {
            var png: []const u8 = "";
            const pv = gv.lookup(props, "icon-data", "ay");
            defer if (pv) |v| c.g_variant_unref(v);
            if (pv) |v| {
                var len: usize = 0;
                const ptr: ?[*]const u8 = @ptrCast(c.g_variant_get_fixed_array(v, &len, 1));
                if (ptr) |q| png = q[0..len];
            }
            it.icon = src.icon(src.ctx, gv.lookupStr(a, props, "icon-name", "s"), png);
        }
        const sub = try toItems(a, child, icons);
        if (sub.len > 0) {
            it.sub = sub;
        } else if (std.mem.eql(u8, gv.lookupStr(a, props, "children-display", "s"), "submenu")) {
            it.nav = try std.fmt.allocPrint(a, "{d}", .{id});
            // Choosing it only opens it.
            it.id = 0;
        }
        try out.append(a, it);
    }
    // Separators at the ends, or two together, as hidden entries leave.
    var i: usize = 0;
    while (i < out.items.len) {
        const sep = out.items[i].separator;
        if (sep and (i == 0 or i + 1 == out.items.len or out.items[i + 1].separator)) {
            _ = out.orderedRemove(i);
            if (i > 0 and i == out.items.len) i -= 1;
        } else i += 1;
    }
    return out.items;
}

/// What is printed on the key X calls `name`, such as "," for "comma";
/// `name` for the others.
fn keySign(name: []const u8) []const u8 {
    const signs = [_][2][]const u8{
        .{ "comma", "," },         .{ "period", "." },            .{ "slash", "/" },     .{ "backslash", "\\" },
        .{ "minus", "−" },
        .{ "plus", "+" },          .{ "equal", "=" },             .{ "semicolon", ";" }, .{ "question", "?" },
        .{ "bracketleft", "[" },   .{ "bracketright", "]" },      .{ "space", "Space" }, .{ "Return", "Enter" },
        .{ "Page_Up", "Page Up" }, .{ "Page_Down", "Page Down" }, .{ "Escape", "Esc" },
    };
    for (signs) |s| if (std.mem.eql(u8, name, s[0])) return s[1];
    return name;
}

/// An entry's shortcut (dbusmenu's aas, such as [["Control", "q"]]) as
/// it is shown: "Ctrl+Q".
fn shortcut(a: std.mem.Allocator, props: ?*c.GVariant) !?[]const u8 {
    const v = gv.lookup(props, "shortcut", "aas") orelse return null;
    defer c.g_variant_unref(v);
    if (c.g_variant_n_children(v) == 0) return null;
    const keys = c.g_variant_get_child_value(v, 0);
    defer c.g_variant_unref(keys);
    var out: std.ArrayList(u8) = .empty;
    for (0..c.g_variant_n_children(keys)) |i| {
        const k = gv.str(c.g_variant_get_child_value(keys, i), true);
        if (i > 0) try out.append(a, '+');
        if (std.mem.eql(u8, k, "Control")) {
            try out.appendSlice(a, "Ctrl");
        } else if (k.len == 1) {
            try out.append(a, std.ascii.toUpper(k[0]));
        } else try out.appendSlice(a, keySign(k));
    }
    return out.items;
}

test keySign {
    try std.testing.expectEqualStrings(",", keySign("comma"));
    try std.testing.expectEqualStrings("F5", keySign("F5"));
}

test toItems {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const layout = try gv.parse(layout_type,
        \\(0, {"children-display": <"submenu">}, [
        \\  <(1, {"type": <"separator">}, @av [])>,
        \\  <(2, {"label": <"_Connect">, "shortcut": <[["Control", "Shift", "c"]]>}, @av [])>,
        \\  <(3, {"label": <"Hidden">, "visible": <false>}, @av [])>,
        \\  <(4, {"type": <"separator">}, @av [])>,
        \\  <(5, {"label": <"Wi-Fi">, "toggle-type": <"checkmark">, "toggle-state": <1>, "enabled": <false>}, @av [])>,
        \\  <(6, {"label": <"VPN">, "children-display": <"submenu">}, [
        \\     <(7, {"label": <"Work">, "toggle-type": <"radio">, "toggle-state": <0>}, @av [])>])>,
        \\  <(8, {"label": <"Later">, "children-display": <"submenu">}, @av [])>,
        \\  <(9, {"type": <"separator">}, @av [])>
        \\])
    );
    defer c.g_variant_unref(layout);
    const items = try toItems(a, layout, null);
    // The leading and trailing separators go; the hidden entry goes.
    try std.testing.expectEqual(@as(usize, 5), items.len);
    try std.testing.expectEqualStrings("Connect", items[0].label);
    try std.testing.expectEqual(@as(usize, 2), items[0].id);
    try std.testing.expectEqualStrings("Ctrl+Shift+C", items[0].key.?);
    try std.testing.expect(items[1].separator);
    try std.testing.expectEqual(@as(?bool, true), items[2].check);
    try std.testing.expect(!items[2].enabled);
    try std.testing.expectEqualStrings("Work", items[3].sub.?[0].label);
    try std.testing.expectEqual(@as(usize, 7), items[3].sub.?[0].id);
    try std.testing.expectEqual(@as(?bool, false), items[3].sub.?[0].check);
    try std.testing.expectEqualStrings("8", items[4].nav.?);
    try std.testing.expectEqual(@as(usize, 0), items[4].id);
}
