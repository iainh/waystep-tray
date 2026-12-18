//! The tray's window: its tiles in the Dock, with a well for each icon.
//!
//! With waystep-dock-v1 the window becomes a dock item: WayStep gives it
//! the tile size and which way further tiles run, and grants the tiles it
//! asks for in a configure. A compositor without the protocol shows it as
//! a small fixed window of tiles instead, which is how it runs until
//! WayStep implements the protocol.

const std = @import("std");
const c = @import("c");
const toolkit = @import("toolkit");
const ui = toolkit.ui;
const client = toolkit.client;
const raster = toolkit.raster;
const layout = @import("layout.zig");

const log = std.log.scoped(.tray);

pub const Tray = struct {
    disp: *client.Display,
    surface: *client.Surface,
    theme: toolkit.theme.Theme,
    /// IconBack at the tile size, or null when it did not render.
    tile_image: ?*raster.Image = null,
    item: ?*c.struct_waystep_dock_item_v1 = null,
    tile_size: i32 = 64,
    orientation: layout.Orientation = .vertical,
    /// The tiles the window has: what WayStep granted, or what the
    /// window chose without the protocol.
    tiles: u32 = 1,
    /// The icons shown. Until the tray hosts StatusNotifierItems, none.
    items: usize = 0,

    pub fn init(t: *Tray, disp: *client.Display, theme: toolkit.theme.Theme) !void {
        t.* = .{ .disp = disp, .surface = undefined, .theme = theme };
        t.tile_size = @intCast(theme.icon_size);
        t.renderTile();
        const size = layout.surfaceSize(t.tile_size, t.orientation, t.tiles);
        t.surface = try disp.window(.{
            .ctx = t,
            .paint = paint,
            .input = input,
            .close = close,
            .resized = resized,
        }, "Tray", "waystep-tray", size[0], size[1]);
        if (disp.global("waystep_dock_manager_v1")) |g| {
            const mgr: *c.struct_waystep_dock_manager_v1 = @ptrCast(c.wl_registry_bind(disp.registry, g.name, &c.waystep_dock_manager_v1_interface, 1) orelse return error.NoDockManager);
            // The window has no buffer yet: the first paint waits for
            // its configure.
            t.item = c.waystep_dock_manager_v1_get_dock_item(mgr, t.surface.toplevel.?);
            _ = c.waystep_dock_item_v1_add_listener(t.item.?, &item_listener, t);
            c.waystep_dock_manager_v1_destroy(mgr);
        } else {
            log.info("the compositor has no waystep_dock_manager_v1: showing the tray as a window", .{});
            t.surface.setFixed();
        }
    }

    /// Shows `n` icons, asking for the tiles they need.
    pub fn setItems(t: *Tray, n: usize) void {
        t.items = n;
        const want = layout.tilesFor(n);
        if (t.item) |item| {
            // Applied with the next paint's commit; the configure that
            // grants the tiles resizes the window.
            c.waystep_dock_item_v1_set_tile_count(item, want);
        } else if (want != t.tiles) {
            t.tiles = want;
            const size = layout.surfaceSize(t.tile_size, t.orientation, want);
            t.surface.resize(size[0], size[1]);
        }
        t.surface.redraw();
    }

    fn renderTile(t: *Tray) void {
        if (t.tile_image) |img| img.release();
        t.theme.icon_size = @intCast(t.tile_size);
        t.tile_image = t.theme.renderIconTile() catch null;
    }

    fn paint(ctx: *anyopaque, p: *ui.Paint) ?ui.Rect {
        const t: *Tray = @ptrCast(@alignCast(ctx));
        const cv = p.canvas();
        const pal = &ui.Theme.Palette.default;
        for (0..t.tiles) |i| {
            const r = layout.tileRect(t.tile_size, t.orientation, @intCast(i));
            if (t.tile_image) |img| p.drawImage(cv, img, r) else {
                cv.fill(r, pal.gray);
                ui.look.relief(cv, pal, r, .raised);
            }
        }
        for (0..t.tiles * layout.per_tile) |i| {
            ui.look.relief(cv, pal, layout.wellRect(t.tile_size, t.orientation, i), .sunken);
        }
        return null;
    }

    fn input(_: *anyopaque, _: client.Input) void {}

    fn close(ctx: *anyopaque) void {
        const t: *Tray = @ptrCast(@alignCast(ctx));
        t.disp.quit();
    }

    fn resized(ctx: *anyopaque, w: i32, h: i32) void {
        const t: *Tray = @ptrCast(@alignCast(ctx));
        t.tiles = layout.tilesIn(t.tile_size, t.orientation, w, h);
    }

    const item_listener: c.struct_waystep_dock_item_v1_listener = .{
        .tile_size = onTileSize,
        .orientation = onOrientation,
    };

    fn onTileSize(data: ?*anyopaque, _: ?*c.struct_waystep_dock_item_v1, size: u32) callconv(.c) void {
        const t: *Tray = @ptrCast(@alignCast(data));
        if (size == 0 or size == t.tile_size) return;
        t.tile_size = @intCast(size);
        t.renderTile();
    }

    fn onOrientation(data: ?*anyopaque, _: ?*c.struct_waystep_dock_item_v1, o: u32) callconv(.c) void {
        const t: *Tray = @ptrCast(@alignCast(data));
        t.orientation = std.enums.fromInt(layout.Orientation, o) orelse .vertical;
    }
};
