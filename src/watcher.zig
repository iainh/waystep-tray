//! The StatusNotifierWatcher, for a session that has none: the registry
//! programs tell about their tray icons, and hosts such as the tray ask
//! for them. Every program and host in use speaks to
//! org.kde.StatusNotifierWatcher; the same object also answers as
//! org.freedesktop.StatusNotifierWatcher, the specification's name.
//!
//! The tray asks for the name without replacing its owner, so a watcher
//! already running (Plasma's, or another tray's) keeps it, and this one
//! takes over only when that one goes. The freedesktop name is held
//! only while the KDE one is, so the two never belong to different
//! watchers.

const std = @import("std");
const c = @import("c");
const gv = @import("gvariant.zig");

const gpa = std.heap.c_allocator;
const log = std.log.scoped(.watcher);

pub const path = "/StatusNotifierWatcher";
pub const kde_name = "org.kde.StatusNotifierWatcher";
const fdo_name = "org.freedesktop.StatusNotifierWatcher";
const interfaces = [_][*:0]const u8{ kde_name, fdo_name };

const xml =
    \\<node>
++ iface(kde_name) ++ iface(fdo_name) ++
    \\</node>
;

fn iface(comptime name: []const u8) []const u8 {
    return "<interface name='" ++ name ++ "'>" ++
        \\<method name='RegisterStatusNotifierItem'><arg type='s' direction='in'/></method>
        \\<method name='RegisterStatusNotifierHost'><arg type='s' direction='in'/></method>
        \\<property name='RegisteredStatusNotifierItems' type='as' access='read'/>
        \\<property name='IsStatusNotifierHostRegistered' type='b' access='read'/>
        \\<property name='ProtocolVersion' type='i' access='read'/>
        \\<signal name='StatusNotifierItemRegistered'><arg type='s'/></signal>
        \\<signal name='StatusNotifierItemUnregistered'><arg type='s'/></signal>
        \\<signal name='StatusNotifierHostRegistered'/>
        \\<signal name='StatusNotifierHostUnregistered'/>
        \\</interface>
    ;
}

pub const Watcher = struct {
    conn: *c.GDBusConnection,
    /// Registered items as "bus-name/object/path", and hosts' bus names,
    /// each with the bus name that registered it, whose going removes it.
    items: std.ArrayList(Entry) = .empty,
    hosts: std.ArrayList(Entry) = .empty,
    /// Whether this process owns the watcher's names.
    owner: bool = false,
    fdo_owner_id: c.guint = 0,

    const Entry = struct { id: [:0]u8, owner: [:0]u8 };

    /// Serves the watcher on `conn`, once the name is free; `w` must stay
    /// where it is.
    pub fn start(w: *Watcher, conn: *c.GDBusConnection) !void {
        w.* = .{ .conn = conn };
        const info = c.g_dbus_node_info_new_for_xml(xml, null) orelse return error.BadIntrospection;
        defer c.g_dbus_node_info_unref(info);
        for (0..interfaces.len) |i| {
            if (c.g_dbus_connection_register_object(conn, path, info.*.interfaces[i], &vtable, w, null, null) == 0)
                return error.RegisterObject;
        }
        _ = c.g_dbus_connection_signal_subscribe(conn, "org.freedesktop.DBus", "org.freedesktop.DBus", "NameOwnerChanged", "/org/freedesktop/DBus", null, c.G_DBUS_SIGNAL_FLAGS_NONE, onNameOwnerChanged, w, null);
        _ = c.g_bus_own_name_on_connection(conn, kde_name, c.G_BUS_NAME_OWNER_FLAGS_NONE, onAcquired, onLost, w, null);
    }

    fn onAcquired(_: ?*c.GDBusConnection, _: [*c]const u8, data: ?*anyopaque) callconv(.c) void {
        const w: *Watcher = @ptrCast(@alignCast(data));
        log.info("running the StatusNotifierWatcher", .{});
        w.owner = true;
        w.fdo_owner_id = c.g_bus_own_name_on_connection(w.conn, fdo_name, c.G_BUS_NAME_OWNER_FLAGS_DO_NOT_QUEUE, null, null, null, null);
    }

    /// Also called at the start when another watcher has the name: this
    /// one waits in line for it.
    fn onLost(_: ?*c.GDBusConnection, _: [*c]const u8, data: ?*anyopaque) callconv(.c) void {
        const w: *Watcher = @ptrCast(@alignCast(data));
        if (!w.owner) {
            log.info("using the StatusNotifierWatcher already running", .{});
            return;
        }
        w.owner = false;
        if (w.fdo_owner_id != 0) c.g_bus_unown_name(w.fdo_owner_id);
        w.fdo_owner_id = 0;
        // The items register again with whoever has the name now.
        for (w.items.items) |e| free(e);
        for (w.hosts.items) |e| free(e);
        w.items.clearRetainingCapacity();
        w.hosts.clearRetainingCapacity();
    }

    fn free(e: Entry) void {
        gpa.free(e.id);
        gpa.free(e.owner);
    }

    fn emit(w: *Watcher, signal: [*:0]const u8, arg: ?[*:0]const u8) void {
        for (interfaces) |i| {
            const params = if (arg) |a| c.g_variant_new("(s)", a) else null;
            _ = c.g_dbus_connection_emit_signal(w.conn, null, path, i, signal, params, null);
        }
    }

    fn add(list: *std.ArrayList(Entry), id: []const u8, owner: []const u8) !bool {
        for (list.items) |e| if (std.mem.eql(u8, e.id, id)) return false;
        const e: Entry = .{ .id = try gpa.dupeSentinel(u8, id, 0), .owner = try gpa.dupeSentinel(u8, owner, 0) };
        list.append(gpa, e) catch |err| {
            free(e);
            return err;
        };
        return true;
    }

    fn methodCall(_: ?*c.GDBusConnection, sender: [*c]const u8, _: [*c]const u8, _: [*c]const u8, method: [*c]const u8, params: ?*c.GVariant, inv: ?*c.GDBusMethodInvocation, data: ?*anyopaque) callconv(.c) void {
        const w: *Watcher = @ptrCast(@alignCast(data));
        const m = std.mem.span(method);
        const s = std.mem.span(sender);
        const arg = gv.str(c.g_variant_get_child_value(params, 0), true);
        if (std.mem.eql(u8, m, "RegisterStatusNotifierItem")) {
            var buf: [512]u8 = undefined;
            const id = itemId(s, arg, &buf) orelse
                return c.g_dbus_method_invocation_return_dbus_error(inv, "org.freedesktop.DBus.Error.InvalidArgs", "not a bus name or object path");
            const new = add(&w.items, id, s) catch false;
            c.g_dbus_method_invocation_return_value(inv, null);
            if (new) {
                log.debug("item {s} registered", .{id});
                w.emit("StatusNotifierItemRegistered", w.items.getLast().id);
            }
        } else if (std.mem.eql(u8, m, "RegisterStatusNotifierHost")) {
            // A host names itself by its bus name, or gives none.
            const new = add(&w.hosts, if (arg.len > 0 and arg[0] != '/') arg else s, s) catch false;
            c.g_dbus_method_invocation_return_value(inv, null);
            if (new) w.emit("StatusNotifierHostRegistered", null);
        } else {
            c.g_dbus_method_invocation_return_dbus_error(inv, "org.freedesktop.DBus.Error.UnknownMethod", "no such method");
        }
    }

    fn getProperty(_: ?*c.GDBusConnection, _: [*c]const u8, _: [*c]const u8, _: [*c]const u8, name: [*c]const u8, _: [*c][*c]c.GError, data: ?*anyopaque) callconv(.c) ?*c.GVariant {
        const w: *Watcher = @ptrCast(@alignCast(data));
        const p = std.mem.span(name);
        if (std.mem.eql(u8, p, "RegisteredStatusNotifierItems")) {
            const b = c.g_variant_builder_new(gv.vt("as"));
            defer c.g_variant_builder_unref(b);
            for (w.items.items) |e| c.g_variant_builder_add(b, "s", e.id.ptr);
            return c.g_variant_builder_end(b);
        }
        if (std.mem.eql(u8, p, "IsStatusNotifierHostRegistered")) return c.g_variant_new_boolean(@intFromBool(w.hosts.items.len > 0));
        if (std.mem.eql(u8, p, "ProtocolVersion")) return c.g_variant_new_int32(0);
        return null;
    }

    const vtable: c.GDBusInterfaceVTable = .{
        .method_call = methodCall,
        .get_property = getProperty,
        .set_property = null,
        .padding = @splat(null),
    };

    /// Drops the items and hosts of a program that left the bus.
    fn onNameOwnerChanged(_: ?*c.GDBusConnection, _: [*c]const u8, _: [*c]const u8, _: [*c]const u8, _: [*c]const u8, params: ?*c.GVariant, data: ?*anyopaque) callconv(.c) void {
        const w: *Watcher = @ptrCast(@alignCast(data));
        const name = gv.str(c.g_variant_get_child_value(params, 0), true);
        const new_owner = gv.str(c.g_variant_get_child_value(params, 2), true);
        if (new_owner.len > 0) return;
        var i: usize = 0;
        while (i < w.items.items.len) {
            const e = w.items.items[i];
            // An item goes with the connection that registered it, or
            // with the well-known name it lives at.
            if (std.mem.eql(u8, e.owner, name) or std.mem.eql(u8, serviceOf(e.id), name)) {
                _ = w.items.orderedRemove(i);
                log.debug("item {s} unregistered", .{e.id});
                w.emit("StatusNotifierItemUnregistered", e.id);
                free(e);
            } else i += 1;
        }
        i = 0;
        while (i < w.hosts.items.len) {
            const e = w.hosts.items[i];
            if (std.mem.eql(u8, e.owner, name) or std.mem.eql(u8, e.id, name)) {
                _ = w.hosts.orderedRemove(i);
                free(e);
                if (w.hosts.items.len == 0) w.emit("StatusNotifierHostUnregistered", null);
            } else i += 1;
        }
    }
};

/// The id of the item `sender` registered as `service`, as KDE's watcher
/// makes it: "bus-name/object/path". A program passes its bus name (the
/// item is then at /StatusNotifierItem), or the item's object path on its
/// own connection, as libappindicator does. Null when `service` is empty
/// or the id does not fit `buf`.
pub fn itemId(sender: []const u8, service: []const u8, buf: []u8) ?[]const u8 {
    if (service.len == 0) return null;
    if (service[0] == '/') return std.fmt.bufPrint(buf, "{s}{s}", .{ sender, service }) catch null;
    if (std.mem.indexOfScalar(u8, service, '/') != null) return std.fmt.bufPrint(buf, "{s}", .{service}) catch null;
    return std.fmt.bufPrint(buf, "{s}/StatusNotifierItem", .{service}) catch null;
}

/// The bus name in an item id.
pub fn serviceOf(id: []const u8) []const u8 {
    return id[0 .. std.mem.indexOfScalar(u8, id, '/') orelse id.len];
}

/// The object path in an item id.
pub fn pathOf(id: []const u8) []const u8 {
    return if (std.mem.indexOfScalar(u8, id, '/')) |i| id[i..] else "/StatusNotifierItem";
}

test itemId {
    var buf: [128]u8 = undefined;
    try std.testing.expectEqualStrings(":1.42/StatusNotifierItem", itemId(":1.42", ":1.42", &buf).?);
    try std.testing.expectEqualStrings("org.kde.StatusNotifierItem-7-1/StatusNotifierItem", itemId(":1.42", "org.kde.StatusNotifierItem-7-1", &buf).?);
    // libappindicator registers a path on its own connection.
    try std.testing.expectEqualStrings(":1.9/org/ayatana/NotificationItem/nm_applet", itemId(":1.9", "/org/ayatana/NotificationItem/nm_applet", &buf).?);
    try std.testing.expectEqual(@as(?[]const u8, null), itemId(":1.9", "", &buf));
    const id = itemId(":1.9", "/org/ayatana/NotificationItem/nm_applet", &buf).?;
    try std.testing.expectEqualStrings(":1.9", serviceOf(id));
    try std.testing.expectEqualStrings("/org/ayatana/NotificationItem/nm_applet", pathOf(id));
}
