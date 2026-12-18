//! waystep-tray: WayStep's system tray. It lives on one or more tiles in
//! the Dock and shows the icons programs publish there, growing by a
//! tile for each four icons (see tray.zig).

const std = @import("std");
const toolkit = @import("toolkit");
const build_options = @import("build_options");
const client = toolkit.client;
const raster = toolkit.raster;
const Store = toolkit.store.Store;
const c = @import("c");
const ui = toolkit.ui;
const Tray = @import("tray.zig").Tray;
const Icons = @import("icons.zig").Icons;
const GLibLoop = @import("glib_loop.zig").GLibLoop;
const Watcher = @import("watcher.zig").Watcher;
const Host = @import("host.zig").Host;

const gpa = std.heap.c_allocator;

fn usage(code: u8) u8 {
    std.debug.print(
        \\Usage: waystep-tray
        \\
        \\Shows the icons programs put in the system tray, on tiles in
        \\WayStep's Dock.
        \\
        \\  -v, --version     Print the version.
        \\  -h, --help        Print this help.
        \\
    , .{});
    return code;
}

pub fn main(init: std.process.Init) u8 {
    const args = init.minimal.args.toSlice(init.arena.allocator()) catch return 1;
    for (args[1..]) |a| {
        if (std.mem.eql(u8, a, "-v") or std.mem.eql(u8, a, "--version")) {
            std.debug.print("waystep-tray {s}\n", .{build_options.version});
            return 0;
        } else if (std.mem.eql(u8, a, "-h") or std.mem.eql(u8, a, "--help")) {
            return usage(0);
        } else return usage(1);
    }
    run(init) catch |e| {
        std.debug.print("waystep-tray: {t}\n", .{e});
        return 1;
    };
    return 0;
}

fn run(init: std.process.Init) !void {
    var store = Store.init(gpa, init.io, init.environ_map, .{
        .prog = "waystep-tray",
        .version = build_options.version,
        .pkgdatadir = build_options.pkgdatadir,
        .pkgconfdir = build_options.pkgconfdir,
    });
    const env = init.environ_map;
    const home = store.home();
    // The fonts and colours of the menus and tooltips.
    const cfg = toolkit.gtk_settings.fontConfig(gpa, init.io, env, home) orelse ui.FontConfig{};
    const lib = try gpa.create(toolkit.font.Library);
    lib.* = try toolkit.font.Library.init(gpa, .{});
    const u = try gpa.create(ui.Context);
    u.* = try ui.Context.init(gpa, lib, cfg);
    u.theme.palette = .withAccent(ui.readAccent(gpa, init.io, env));
    const icons = try gpa.create(Icons);
    icons.* = .init(init.io, env, home);

    const disp = try client.Display.connect();
    const tray = try gpa.create(Tray);
    try tray.init(disp, readTheme(&store) orelse try toolkit.theme.Theme.initDefaults(gpa), u, icons);

    // The session bus, where programs publish their tray icons: the
    // watcher, when the session has none, and the host.
    const loop = try gpa.create(GLibLoop);
    try loop.attach(disp);
    if (c.g_bus_get_sync(c.G_BUS_TYPE_SESSION, null, null)) |conn| {
        const watcher = try gpa.create(Watcher);
        try watcher.start(conn);
        const host = try gpa.create(Host);
        try host.start(conn, .{ .ctx = tray, .changed = Tray.itemsChanged });
        tray.attach(host, conn);
    } else std.log.warn("no session bus: the tray will stay empty", .{});
    disp.run();
}

fn ignoreWarning(_: []const u8) void {}

/// The user's look from their WindowMaker domain, for IconBack and
/// IconSize, as WayStep reads it.
fn readTheme(store: *Store) ?toolkit.theme.Theme {
    const env = store.env;
    const user = toolkit.xdg_paths.userDefaultsPath(gpa, env, store.home(), "WindowMaker") catch return null;
    const global = toolkit.xdg_paths.globalDefaultsPath(gpa, env, store.pkgconfdir, "WindowMaker") catch return null;
    var d = toolkit.defaults.Defaults.load(gpa, store.io, .{
        .screen_width = 1920,
        .screen_height = 1080,
        .pkgdatadir = store.pkgdatadir,
        .warn = ignoreWarning,
    }, global, user) catch return null;
    defer d.deinit();
    // The loader lives only while the textures load: they keep the images.
    var loader: Loader = .{ .store = store, .paths = store.pixmapPath() catch "" };
    return toolkit.theme.Theme.fromDefaults(gpa, &d, .{ .ctx = &loader, .load = Loader.load }) catch null;
}

const Loader = struct {
    store: *Store,
    paths: []const u8,

    fn load(ctx: ?*anyopaque, alloc: std.mem.Allocator, file: []const u8) ?*raster.Image {
        const l: *const Loader = @ptrCast(@alignCast(ctx));
        const found = (toolkit.tools.common.findFile(gpa, l.store.env, l.store.home(), l.paths, file) catch return null) orelse return null;
        defer gpa.free(found);
        const z = gpa.dupeSentinel(u8, found, 0) catch return null;
        defer gpa.free(z);
        return raster.loadImage(alloc, z, .{}) catch null;
    }
};

test {
    _ = @import("layout.zig");
    _ = @import("watcher.zig");
    _ = @import("icons.zig");
    _ = @import("host.zig");
    _ = @import("dbusmenu.zig");
    _ = @import("tray.zig");
}
