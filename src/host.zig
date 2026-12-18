//! The StatusNotifierHost: it follows the watcher's list of items and
//! reads each item's properties (its icon, status, tooltip and menu)
//! over the session bus, reading them again whenever the item signals a
//! change. It tells the tray when the list or an item changes, and sends
//! the item the clicks and scrolls the tray passes on.
//!
//! Every call is asynchronous, so a program that does not answer cannot
//! stop the tray.

const std = @import("std");
const c = @import("c");
const toolkit = @import("toolkit");
const raster = toolkit.raster;
const gv = @import("gvariant.zig");
const icons = @import("icons.zig");
const watcher = @import("watcher.zig");

const gpa = std.heap.c_allocator;
const log = std.log.scoped(.host);

const kde_item = "org.kde.StatusNotifierItem";
const fdo_item = "org.freedesktop.StatusNotifierItem";

pub const Status = enum { passive, active, needs_attention };

pub const Item = struct {
    host: *Host,
    /// "bus-name/object/path", as the watcher lists it.
    id: [:0]u8,
    service: [:0]u8,
    path: [:0]u8,
    /// The interface the item answers on: KDE's, or the specification's.
    iface: [*:0]const u8 = kde_item,
    signal_sub: c.guint = 0,
    /// The properties read last, and what they own.
    props: std.heap.ArenaAllocator,
    /// Whether the properties have been read once: until then the item is
    /// not shown.
    loaded: bool = false,
    /// A read is under way; another was asked for meanwhile.
    fetching: bool = false,
    again: bool = false,
    /// Removed while a read was under way: the reply frees it.
    gone: bool = false,

    title: []const u8 = "",
    status: Status = .active,
    icon_name: []const u8 = "",
    attention_icon_name: []const u8 = "",
    overlay_icon_name: []const u8 = "",
    /// A folder of the program's own icons.
    icon_theme_path: []const u8 = "",
    pixmap: ?*raster.Image = null,
    attention_pixmap: ?*raster.Image = null,
    overlay_pixmap: ?*raster.Image = null,
    tooltip_title: []const u8 = "",
    tooltip_text: []const u8 = "",
    /// The com.canonical.dbusmenu object, or "" for none.
    menu: [:0]const u8 = "",
    /// A click shows the menu rather than activating the item.
    item_is_menu: bool = false,

    fn freeProps(it: *Item) void {
        for ([_]?*raster.Image{ it.pixmap, it.attention_pixmap, it.overlay_pixmap }) |p| if (p) |img| img.release();
        it.pixmap = null;
        it.attention_pixmap = null;
        it.overlay_pixmap = null;
        _ = it.props.reset(.retain_capacity);
    }

    fn destroy(it: *Item) void {
        it.freeProps();
        it.props.deinit();
        gpa.free(it.id);
        gpa.free(it.service);
        gpa.free(it.path);
        gpa.destroy(it);
    }

    /// Calls `method` on the item, not waiting for the reply.
    pub fn call(it: *Item, method: [*:0]const u8, params: ?*c.GVariant) void {
        c.g_dbus_connection_call(it.host.conn, it.service, it.path, it.iface, method, params, null, c.G_DBUS_CALL_FLAGS_NONE, -1, null, null, null);
    }

    /// A left (primary) or middle (secondary) click, or the program's own
    /// context menu. A Wayland client does not know where it is on the
    /// screen, so the position is 0, 0.
    pub fn activate(it: *Item, method: enum { Activate, SecondaryActivate, ContextMenu }) void {
        it.call(@tagName(method), c.g_variant_new("(ii)", @as(c_int, 0), @as(c_int, 0)));
    }

    pub fn scroll(it: *Item, steps: i32, horizontal: bool) void {
        it.call("Scroll", c.g_variant_new("(is)", @as(c_int, steps), @as([*:0]const u8, if (horizontal) "horizontal" else "vertical")));
    }

    /// Takes the properties in the a{sv} `dict`, choosing pixmaps for
    /// `px` pixels.
    pub fn apply(it: *Item, dict: ?*c.GVariant, px: u32) void {
        it.freeProps();
        const a = it.props.allocator();
        it.title = gv.lookupStr(a, dict, "Title", "s");
        it.status = parseStatus(gv.lookupStr(a, dict, "Status", "s"));
        it.icon_name = gv.lookupStr(a, dict, "IconName", "s");
        it.attention_icon_name = gv.lookupStr(a, dict, "AttentionIconName", "s");
        it.overlay_icon_name = gv.lookupStr(a, dict, "OverlayIconName", "s");
        it.icon_theme_path = gv.lookupStr(a, dict, "IconThemePath", "s");
        it.menu = a.dupeSentinel(u8, gv.lookupStr(a, dict, "Menu", "o"), 0) catch "";
        // "/" and "/NO_DBUSMENU" are what programs without a menu give.
        if (std.mem.eql(u8, it.menu, "/") or std.mem.eql(u8, it.menu, "/NO_DBUSMENU")) it.menu = "";
        it.item_is_menu = gv.lookupBool(dict, "ItemIsMenu", false);
        inline for (.{ .{ "IconPixmap", "pixmap" }, .{ "AttentionIconPixmap", "attention_pixmap" }, .{ "OverlayIconPixmap", "overlay_pixmap" } }) |p| {
            if (gv.lookup(dict, p[0], "a(iiay)")) |v| {
                defer c.g_variant_unref(v);
                @field(it, p[1]) = icons.fromPixmaps(v, px);
            }
        }
        if (gv.lookup(dict, "ToolTip", "(sa(iiay)ss)")) |v| {
            defer c.g_variant_unref(v);
            it.tooltip_title = a.dupe(u8, gv.str(c.g_variant_get_child_value(v, 2), true)) catch "";
            it.tooltip_text = a.dupe(u8, gv.str(c.g_variant_get_child_value(v, 3), true)) catch "";
        }
        it.loaded = true;
    }
};

fn parseStatus(s: []const u8) Status {
    if (std.mem.eql(u8, s, "Passive")) return .passive;
    if (std.mem.eql(u8, s, "NeedsAttention")) return .needs_attention;
    return .active;
}

/// Told when the items, or what one shows, change.
pub const Listener = struct {
    ctx: *anyopaque,
    changed: *const fn (ctx: *anyopaque) void,
};

pub const Host = struct {
    conn: *c.GDBusConnection,
    listener: Listener,
    items: std.ArrayList(*Item) = .empty,
    /// The watcher's unique bus name while it runs.
    watcher_owner: ?[:0]u8 = null,
    watcher_subs: [2]c.guint = .{ 0, 0 },
    name: [:0]u8,
    /// The pixmap size to choose, in device pixels.
    icon_px: u32 = 44,

    /// Starts hosting on `conn`; `h` must stay where it is.
    pub fn start(h: *Host, conn: *c.GDBusConnection, listener: Listener) !void {
        h.* = .{
            .conn = conn,
            .listener = listener,
            .name = try std.fmt.allocPrintSentinel(gpa, "org.kde.StatusNotifierHost-{d}", .{std.c.getpid()}, 0),
        };
        _ = c.g_bus_own_name_on_connection(conn, h.name, c.G_BUS_NAME_OWNER_FLAGS_NONE, null, null, null, null);
        _ = c.g_bus_watch_name_on_connection(conn, watcher.kde_name, c.G_BUS_NAME_WATCHER_FLAGS_NONE, onWatcherAppeared, onWatcherVanished, h, null);
    }

    /// Chooses pixmaps for `px` device pixels from now on, reading the
    /// items again when that changes.
    pub fn setIconSize(h: *Host, px: u32) void {
        if (px == h.icon_px) return;
        h.icon_px = px;
        for (h.items.items) |it| h.fetch(it);
    }

    fn changed(h: *Host) void {
        h.listener.changed(h.listener.ctx);
    }

    fn onWatcherAppeared(conn: ?*c.GDBusConnection, _: [*c]const u8, owner: [*c]const u8, data: ?*anyopaque) callconv(.c) void {
        const h: *Host = @ptrCast(@alignCast(data));
        h.dropWatcher();
        h.watcher_owner = gpa.dupeSentinel(u8, std.mem.span(owner), 0) catch return;
        const o = h.watcher_owner.?;
        h.watcher_subs = .{
            c.g_dbus_connection_signal_subscribe(conn, o, watcher.kde_name, "StatusNotifierItemRegistered", watcher.path, null, c.G_DBUS_SIGNAL_FLAGS_NONE, onItemRegistered, h, null),
            c.g_dbus_connection_signal_subscribe(conn, o, watcher.kde_name, "StatusNotifierItemUnregistered", watcher.path, null, c.G_DBUS_SIGNAL_FLAGS_NONE, onItemUnregistered, h, null),
        };
        c.g_dbus_connection_call(conn, o, watcher.path, watcher.kde_name, "RegisterStatusNotifierHost", c.g_variant_new("(s)", h.name.ptr), null, c.G_DBUS_CALL_FLAGS_NONE, -1, null, null, null);
        c.g_dbus_connection_call(conn, o, watcher.path, "org.freedesktop.DBus.Properties", "Get", c.g_variant_new("(ss)", watcher.kde_name, "RegisteredStatusNotifierItems"), gv.vt("(v)"), c.G_DBUS_CALL_FLAGS_NONE, -1, null, onRegisteredItems, h);
    }

    fn onWatcherVanished(_: ?*c.GDBusConnection, _: [*c]const u8, data: ?*anyopaque) callconv(.c) void {
        const h: *Host = @ptrCast(@alignCast(data));
        h.dropWatcher();
    }

    /// Forgets the watcher and its items.
    fn dropWatcher(h: *Host) void {
        for (&h.watcher_subs) |*s| if (s.* != 0) {
            c.g_dbus_connection_signal_unsubscribe(h.conn, s.*);
            s.* = 0;
        };
        if (h.watcher_owner) |o| gpa.free(o);
        h.watcher_owner = null;
        if (h.items.items.len == 0) return;
        while (h.items.pop()) |it| h.release(it);
        h.changed();
    }

    fn onRegisteredItems(source: ?*c.GObject, res: ?*c.GAsyncResult, data: ?*anyopaque) callconv(.c) void {
        const h: *Host = @ptrCast(@alignCast(data));
        const reply = c.g_dbus_connection_call_finish(@ptrCast(source), res, null) orelse return;
        defer c.g_variant_unref(reply);
        const list = c.g_variant_get_child_value(reply, 0);
        defer c.g_variant_unref(list);
        const ids = c.g_variant_get_variant(list);
        defer c.g_variant_unref(ids);
        if (c.g_variant_is_of_type(ids, gv.vt("as")) == 0) return;
        for (0..c.g_variant_n_children(ids)) |i| h.add(gv.str(c.g_variant_get_child_value(ids, i), true));
    }

    fn onItemRegistered(_: ?*c.GDBusConnection, _: [*c]const u8, _: [*c]const u8, _: [*c]const u8, _: [*c]const u8, params: ?*c.GVariant, data: ?*anyopaque) callconv(.c) void {
        const h: *Host = @ptrCast(@alignCast(data));
        h.add(gv.str(c.g_variant_get_child_value(params, 0), true));
    }

    fn onItemUnregistered(_: ?*c.GDBusConnection, _: [*c]const u8, _: [*c]const u8, _: [*c]const u8, _: [*c]const u8, params: ?*c.GVariant, data: ?*anyopaque) callconv(.c) void {
        const h: *Host = @ptrCast(@alignCast(data));
        const id = gv.str(c.g_variant_get_child_value(params, 0), true);
        for (h.items.items, 0..) |it, i| if (std.mem.eql(u8, it.id, id)) {
            _ = h.items.orderedRemove(i);
            const shown = it.loaded;
            h.release(it);
            if (shown) h.changed();
            return;
        };
    }

    fn add(h: *Host, id: []const u8) void {
        if (id.len == 0) return;
        for (h.items.items) |it| if (std.mem.eql(u8, it.id, id)) return;
        const it = gpa.create(Item) catch return;
        it.* = .{
            .host = h,
            .id = gpa.dupeSentinel(u8, id, 0) catch return gpa.destroy(it),
            .service = gpa.dupeSentinel(u8, watcher.serviceOf(id), 0) catch return gpa.destroy(it),
            .path = gpa.dupeSentinel(u8, watcher.pathOf(id), 0) catch return gpa.destroy(it),
            .props = .init(gpa),
        };
        h.items.append(gpa, it) catch return it.destroy();
        log.debug("item {s}", .{id});
        it.signal_sub = c.g_dbus_connection_signal_subscribe(h.conn, it.service, null, null, it.path, null, c.G_DBUS_SIGNAL_FLAGS_NONE, onItemSignal, it, null);
        h.fetch(it);
    }

    fn release(h: *Host, it: *Item) void {
        if (it.signal_sub != 0) c.g_dbus_connection_signal_unsubscribe(h.conn, it.signal_sub);
        it.signal_sub = 0;
        if (it.fetching) it.gone = true else it.destroy();
    }

    /// NewIcon, NewStatus, NewToolTip and the rest, and PropertiesChanged
    /// from programs that send it: the properties are read again.
    fn onItemSignal(_: ?*c.GDBusConnection, _: [*c]const u8, _: [*c]const u8, _: [*c]const u8, member: [*c]const u8, _: ?*c.GVariant, data: ?*anyopaque) callconv(.c) void {
        const it: *Item = @ptrCast(@alignCast(data));
        const m = std.mem.span(member);
        if (std.mem.startsWith(u8, m, "New") or std.mem.eql(u8, m, "PropertiesChanged")) it.host.fetch(it);
    }

    fn fetch(h: *Host, it: *Item) void {
        if (it.fetching) {
            it.again = true;
            return;
        }
        it.fetching = true;
        c.g_dbus_connection_call(h.conn, it.service, it.path, "org.freedesktop.DBus.Properties", "GetAll", c.g_variant_new("(s)", it.iface), gv.vt("(a{sv})"), c.G_DBUS_CALL_FLAGS_NONE, 5000, null, onProperties, it);
    }

    fn onProperties(source: ?*c.GObject, res: ?*c.GAsyncResult, data: ?*anyopaque) callconv(.c) void {
        const it: *Item = @ptrCast(@alignCast(data));
        const h = it.host;
        it.fetching = false;
        const reply = c.g_dbus_connection_call_finish(@ptrCast(source), res, null);
        defer if (reply) |r| c.g_variant_unref(r);
        if (it.gone) return it.destroy();
        const dict: ?*c.GVariant = if (reply) |r| c.g_variant_get_child_value(r, 0) else null;
        defer if (dict) |d| c.g_variant_unref(d);
        if (dict == null or c.g_variant_n_children(dict) == 0) {
            // An item on the specification's interface rather than KDE's.
            if (it.iface == kde_item) {
                it.iface = fdo_item;
                return h.fetch(it);
            }
            log.warn("item {s} has no properties", .{it.id});
            return;
        }
        it.apply(dict.?, h.icon_px);
        if (it.again) {
            it.again = false;
            h.fetch(it);
        }
        h.changed();
    }
};

test "an item's properties" {
    const dict = try gv.parse("a{sv}",
        \\{"Id": <"nm-applet">, "Title": <"Network">, "Status": <"NeedsAttention">,
        \\ "IconName": <"network-wireless">, "Menu": <objectpath "/NO_DBUSMENU">,
        \\ "ItemIsMenu": <true>,
        \\ "ToolTip": <("", @a(iiay) [], "Wi-Fi", "Connected to <b>home</b>")>,
        \\ "IconPixmap": <[(1, 1, [byte 0xff, 1, 2, 3])]>}
    );
    defer c.g_variant_unref(dict);
    var it: Item = .{ .host = undefined, .id = undefined, .service = undefined, .path = undefined, .props = .init(std.testing.allocator) };
    defer {
        it.freeProps();
        it.props.deinit();
    }
    it.apply(dict, 22);
    try std.testing.expectEqualStrings("Network", it.title);
    try std.testing.expectEqual(Status.needs_attention, it.status);
    try std.testing.expectEqualStrings("network-wireless", it.icon_name);
    try std.testing.expectEqualStrings("", it.menu);
    try std.testing.expect(it.item_is_menu);
    try std.testing.expectEqualStrings("Wi-Fi", it.tooltip_title);
    try std.testing.expectEqualStrings("Connected to <b>home</b>", it.tooltip_text);
    try std.testing.expectEqual(@as(u32, 1), it.pixmap.?.width);
    // A missing status is Active.
    const bare = try gv.parse("a{sv}", "{\"Id\": <\"x\">}");
    defer c.g_variant_unref(bare);
    it.apply(bare, 22);
    try std.testing.expectEqual(Status.active, it.status);
    try std.testing.expectEqual(@as(?*raster.Image, null), it.pixmap);
}
