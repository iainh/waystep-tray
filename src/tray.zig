//! The tray's window: its tiles in the Dock, with a well for each icon.
//!
//! With waystep-dock-v1 the window becomes a dock item: WayStep gives it
//! the tile size and which way further tiles run, and grants the tiles it
//! asks for in a configure. A compositor without the protocol shows it as
//! a small fixed window of tiles instead, which is how it runs until
//! WayStep implements the protocol.
//!
//! The icons are the StatusNotifierItems the host follows (host.zig),
//! in the order they registered, less the passive ones. A left click
//! activates an item, a middle click is its secondary action, and a
//! right click opens its menu (dbusmenu.zig), or asks the program to
//! show its own when it has none. The wheel scrolls it, and resting the
//! pointer on it shows its tooltip.

const std = @import("std");
const c = @import("c");
const toolkit = @import("toolkit");
const ui = toolkit.ui;
const client = toolkit.client;
const raster = toolkit.raster;
const menu = toolkit.menu;
const layout = @import("layout.zig");
const host_mod = @import("host.zig");
const Host = host_mod.Host;
const Item = host_mod.Item;
const Icons = @import("icons.zig").Icons;
const dbusmenu = @import("dbusmenu.zig");

const gpa = std.heap.c_allocator;
const log = std.log.scoped(.tray);

/// Linux's button codes (input-event-codes.h).
const btn_left = 0x110;
const btn_right = 0x111;
const btn_middle = 0x112;

/// How long the pointer rests on an icon before its tooltip shows.
const tooltip_delay_ms = 600;

pub const Tray = struct {
    disp: *client.Display,
    surface: *client.Surface,
    theme: toolkit.theme.Theme,
    /// The fonts and colours of the menus and tooltips.
    ui: *ui.Context,
    icons: *Icons,
    /// IconBack at the tile size and the output's scale, or null when it
    /// did not render.
    tile_image: ?*raster.Image = null,
    tile_scale: f32 = 1,
    item: ?*c.struct_waystep_dock_item_v1 = null,
    tile_size: i32 = 64,
    orientation: layout.Orientation = .vertical,
    /// The tiles the window has: what WayStep granted, or what the
    /// window chose without the protocol.
    tiles: u32 = 1,
    /// The icons shown, one per well: the host's items less the passive
    /// ones. Rebuilt whenever the host's items change.
    items: std.ArrayList(*Item) = .empty,
    host: ?*Host = null,
    menus: menu.Menus,
    menu_client: ?dbusmenu.Client = null,
    /// The item whose menu is being read, by id, and where it was asked
    /// for.
    menu_for: ?[]u8 = null,
    menu_at: [2]i32 = .{ 0, 0 },
    /// The well whose icon's menu is open.
    menu_well: ?usize = null,
    /// The well under the pointer, and the one a left or middle button
    /// went down on.
    hover: ?usize = null,
    pressed: ?struct { index: usize, button: u32 } = null,
    tooltip: ?*client.Surface = null,
    tooltip_timer: c.guint = 0,
    /// The tooltip's lines, kept while it shows.
    tip_arena: std.heap.ArenaAllocator = .init(gpa),
    tip_title: []const u8 = "",
    tip_lines: []const []const u8 = &.{},

    pub fn init(t: *Tray, disp: *client.Display, theme: toolkit.theme.Theme, u: *ui.Context, icons: *Icons) !void {
        t.* = .{ .disp = disp, .surface = undefined, .theme = theme, .ui = u, .icons = icons, .menus = .init(disp, &u.theme) };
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

    /// Shows the items `h` hosts, from now on.
    pub fn attach(t: *Tray, h: *Host, conn: *c.GDBusConnection) void {
        t.host = h;
        t.menu_client = .{ .conn = conn, .icons = t.icons, .ready = menuReady, .ctx = t };
        t.menus.nav = .{ .ctx = &t.menu_client.?, .f = dbusmenu.Client.submenu };
        h.setIconSize(t.iconPx());
    }

    /// The host's items changed: the wells show them afresh.
    pub fn itemsChanged(ctx: *anyopaque) void {
        const t: *Tray = @ptrCast(@alignCast(ctx));
        const h = t.host orelse return;
        t.items.clearRetainingCapacity();
        for (h.items.items) |it| if (it.loaded and it.status != .passive) t.items.append(gpa, it) catch {};
        // The wells may now hold other items.
        t.pressed = null;
        t.menu_well = null;
        if (t.hover) |i| if (i >= t.items.items.len) t.setHover(null);
        if (t.tooltip != null) t.showTooltip();
        t.setItems(t.items.items.len);
    }

    /// Shows `n` icons, asking for the tiles they need.
    pub fn setItems(t: *Tray, n: usize) void {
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
        t.tile_image = t.theme.renderIconTileAt(t.tile_scale) catch null;
    }

    /// Where icon `i` is drawn: its well, less the well's bevel.
    fn iconRect(t: *const Tray, i: usize) ui.Rect {
        const w = layout.wellRect(t.tile_size, t.orientation, i);
        // 22 pixels on WayStep's 64-pixel tile, the size tray icons are
        // drawn at, so most need no scaling.
        const inset = @max(2, @divTrunc(w.w, 13));
        return .{ .x = w.x + inset, .y = w.y + inset, .w = w.w - 2 * inset, .h = w.h - 2 * inset };
    }

    /// The pixel size icons are read at: twice the drawn size, so they
    /// stay sharp on a doubled output.
    fn iconPx(t: *const Tray) u32 {
        return @intCast(2 * t.iconRect(0).w);
    }

    /// The picture for `it`: its icon in the icon theme when the theme
    /// has it, else the pixels it sent, the attention picture while it
    /// needs attention.
    fn picture(t: *Tray, it: *Item, which: enum { normal, overlay }) ?*raster.Image {
        const px = t.iconPx();
        if (which == .overlay) return t.icons.get(it.overlay_icon_name, it.icon_theme_path, px / 2) orelse it.overlay_pixmap;
        if (it.status == .needs_attention) {
            if (t.icons.get(it.attention_icon_name, it.icon_theme_path, px) orelse it.attention_pixmap) |img| return img;
        }
        return t.icons.get(it.icon_name, it.icon_theme_path, px) orelse it.pixmap orelse t.icons.get("image-missing", "", px);
    }

    fn paint(ctx: *anyopaque, p: *ui.Paint) ?ui.Rect {
        const t: *Tray = @ptrCast(@alignCast(ctx));
        const cv = p.canvas();
        const pal = &ui.Theme.Palette.default;
        // The bevel is as fine as the Dock's own tiles draw it.
        if (p.scale != t.tile_scale) {
            t.tile_scale = p.scale;
            t.renderTile();
        }
        for (0..t.tiles) |i| {
            const r = layout.tileRect(t.tile_size, t.orientation, @intCast(i));
            if (t.tile_image) |img| p.drawImage(cv, img, r) else {
                cv.fill(r, pal.gray);
                ui.look.relief(cv, pal, r, .raised);
            }
        }
        for (0..t.tiles * layout.per_tile) |i| {
            const well = layout.wellRect(t.tile_size, t.orientation, i);
            // Its menu holds an icon's well down, as it does a button.
            const down = t.menu_well == i or if (t.pressed) |pr| pr.index == i else false;
            // Dark while pressed; lit under the pointer, as far as it holds
            // an icon.
            if (down) shadeRect(cv, well, .gray(0), 0x58) else if (t.hover == i) shadeRect(cv, well, .gray(0xff), 0x48);
            wellEdge(cv, well);
            if (i >= t.items.items.len) continue;
            const it = t.items.items[i];
            // Pushed in a pixel while pressed, as a button's icon is.
            var r = t.iconRect(i);
            if (down) {
                r.x += 1;
                r.y += 1;
            }
            if (t.picture(it, .normal)) |img| p.drawImage(cv, img, fitRect(img, r));
            if (t.picture(it, .overlay)) |img| {
                const half: ui.Rect = .{ .x = r.x + @divTrunc(r.w, 2), .y = r.y + @divTrunc(r.h, 2), .w = @divTrunc(r.w, 2), .h = @divTrunc(r.h, 2) };
                p.drawImage(cv, img, fitRect(img, half));
            }
            if (it.status == .needs_attention) {
                // A red dot in the well's top right corner, as on the
                // mockup's chat icon.
                const d: f32 = @floatFromInt(@max(6, @divTrunc(well.w, 4)));
                const x1: f32 = @floatFromInt(well.x + well.w - 1);
                const y0: f32 = @floatFromInt(well.y + 1);
                cv.box(x1 - d, y0, x1, y0 + d, .{ .radius = d / 2, .fill = .hex(0xe8191c), .edge = .hex(0x8c0d0f) });
            }
        }
        return null;
    }

    /// The well under (x, y) that holds an item.
    fn itemAt(t: *const Tray, x: i32, y: i32) ?usize {
        for (0..t.items.items.len) |i| {
            const r = layout.wellRect(t.tile_size, t.orientation, i);
            if (x >= r.x and x < r.x + r.w and y >= r.y and y < r.y + r.h) return i;
        }
        return null;
    }

    fn input(ctx: *anyopaque, ev: client.Input) void {
        const t: *Tray = @ptrCast(@alignCast(ctx));
        switch (ev) {
            .motion => |m| t.setHover(t.itemAt(m.x, m.y)),
            .leave => t.setHover(null),
            .press => |p| {
                t.hideTooltip();
                const i = t.itemAt(p.x, p.y) orelse return;
                const it = t.items.items[i];
                switch (p.button) {
                    btn_right => t.openMenu(it, p.x, p.y),
                    btn_left => if (it.item_is_menu) t.openMenu(it, p.x, p.y) else t.press(i, p.button),
                    btn_middle => t.press(i, p.button),
                    else => {},
                }
            },
            .release => |r| {
                const pr = t.pressed orelse return;
                t.pressed = null;
                t.surface.redraw();
                if (pr.button != r.button or t.itemAt(r.x, r.y) != pr.index) return;
                const it = t.items.items[pr.index];
                it.activate(if (pr.button == btn_left) .Activate else .SecondaryActivate);
            },
            .scroll => |s| if (t.itemAt(s.x, s.y)) |i| t.items.items[i].scroll(s.steps, s.horizontal),
            .key => |k| _ = t.menus.key(k.sym),
            .focus => {},
        }
    }

    fn press(t: *Tray, i: usize, button: u32) void {
        t.pressed = .{ .index = i, .button = button };
        t.surface.redraw();
    }

    // ---- menus ----

    /// Opens `it`'s menu at (x, y): its dbusmenu, read first, or the one
    /// the program draws itself.
    fn openMenu(t: *Tray, it: *Item, x: i32, y: i32) void {
        t.menus.close();
        const cl = if (t.menu_client) |*m| m else return;
        if (it.menu.len == 0) return it.activate(.ContextMenu);
        if (t.menu_for) |id| gpa.free(id);
        t.menu_for = gpa.dupe(u8, it.id) catch null;
        t.menu_at = .{ x, y };
        cl.request(it.service, it.menu, t.menus.alloc());
    }

    fn menuReady(ctx: *anyopaque, items: ?[]const menu.Item) void {
        const t: *Tray = @ptrCast(@alignCast(ctx));
        const id = t.menu_for orelse return;
        defer {
            gpa.free(id);
            t.menu_for = null;
        }
        const entries = items orelse {
            // No dbusmenu after all: the program's own menu.
            if (t.findItem(id)) |it| it.activate(.ContextMenu);
            return;
        };
        t.menus.open(t.surface, .{ .anchor = .{ t.menu_at[0], t.menu_at[1], 1, 1 } }, entries, 0, null, .{
            .ctx = t,
            .choose = menuChosen,
            .dismissed = menuDismissed,
        });
        if (!t.menus.isOpen()) return;
        t.menu_client.?.opened();
        for (t.items.items, 0..) |it, i| if (std.mem.eql(u8, it.id, id)) t.holdWell(i);
    }

    fn menuChosen(ctx: *anyopaque, id: usize, _: ?[]const u8) void {
        const t: *Tray = @ptrCast(@alignCast(ctx));
        t.menu_client.?.clicked(id);
        t.holdWell(null);
    }

    fn menuDismissed(ctx: *anyopaque) void {
        const t: *Tray = @ptrCast(@alignCast(ctx));
        t.menu_client.?.closed();
        t.holdWell(null);
    }

    fn holdWell(t: *Tray, i: ?usize) void {
        t.menu_well = i;
        t.surface.redraw();
    }

    fn findItem(t: *Tray, id: []const u8) ?*Item {
        const h = t.host orelse return null;
        for (h.items.items) |it| if (std.mem.eql(u8, it.id, id)) return it;
        return null;
    }

    // ---- tooltips ----

    fn setHover(t: *Tray, i: ?usize) void {
        if (i == t.hover) return;
        t.hover = i;
        t.surface.redraw();
        t.hideTooltip();
        if (i != null and !t.menus.isOpen()) t.tooltip_timer = c.g_timeout_add(tooltip_delay_ms, onTooltipTimer, t);
    }

    fn onTooltipTimer(data: ?*anyopaque) callconv(.c) c.gboolean {
        const t: *Tray = @ptrCast(@alignCast(data));
        t.tooltip_timer = 0;
        t.showTooltip();
        return 0;
    }

    fn hideTooltip(t: *Tray) void {
        if (t.tooltip_timer != 0) _ = c.g_source_remove(t.tooltip_timer);
        t.tooltip_timer = 0;
        if (t.tooltip) |s| if (t.disp.alive(s)) s.destroy();
        t.tooltip = null;
    }

    /// Shows the tooltip of the item under the pointer, or replaces the
    /// one showing with its current text.
    fn showTooltip(t: *Tray) void {
        if (t.tooltip) |s| if (t.disp.alive(s)) s.destroy();
        t.tooltip = null;
        const i = t.hover orelse return;
        if (i >= t.items.items.len or t.menus.isOpen()) return;
        const it = t.items.items[i];
        _ = t.tip_arena.reset(.retain_capacity);
        const a = t.tip_arena.allocator();
        t.tip_title = if (it.tooltip_title.len > 0) it.tooltip_title else if (it.title.len > 0) it.title else it.id;
        var lines: std.ArrayList([]const u8) = .empty;
        const body = plainText(a, it.tooltip_text) catch "";
        var split = std.mem.splitScalar(u8, body, '\n');
        while (split.next()) |line| {
            if (lines.items.len == 8) break;
            var s = std.mem.trim(u8, line, " \t");
            if (std.mem.eql(u8, s, t.tip_title)) continue;
            // A line too wide goes on under it.
            while (s.len > 0 and lines.items.len < 8) {
                const len = wrapAt(t.ui.theme.fonts.normal, s, max_tip_w);
                lines.append(a, std.mem.trimEnd(u8, s[0..len], " ")) catch break;
                s = std.mem.trimStart(u8, s[len..], " ");
            }
        }
        t.tip_lines = lines.items;
        const th = &t.ui.theme;
        var w: i32 = ui.textWidth(th.fonts.bold, t.tip_title);
        for (t.tip_lines) |l| w = @max(w, ui.textWidth(th.fonts.normal, l));
        w = @min(w, max_tip_w) + 2 * tip_pad;
        const lh: i32 = @intCast(th.fonts.normal.height);
        const h = lh * @as(i32, @intCast(1 + t.tip_lines.len)) + 2 * tip_pad;
        const well = layout.wellRect(t.tile_size, t.orientation, i);
        t.tooltip = t.disp.popup(t.surface, .{
            .ctx = t,
            .paint = paintTooltip,
            .input = tooltipInput,
            .close = tooltipClosed,
        }, w, h, if (t.orientation == .vertical)
            // Beside the tiles, level with the icon, over none of the others.
            .{ .anchor = .{ -4, well.y + @divTrunc(well.h - h, 2), t.tile_size + 8, 1 }, .beside = true, .end = true }
        else
            .{ .anchor = .{ well.x, well.y + well.h + 2, well.w, 1 } }, false) catch null;
    }

    const tip_pad = 5;
    const max_tip_w = 360;

    fn paintTooltip(ctx: *anyopaque, p: *ui.Paint) ?ui.Rect {
        const t: *Tray = @ptrCast(@alignCast(ctx));
        const th = &t.ui.theme;
        const cv = p.canvas();
        const all: ui.Rect = .{ .x = 0, .y = 0, .w = @intCast(p.width), .h = @intCast(p.height) };
        cv.fill(all, .hex(0xfffbd6));
        cv.outline(all, th.palette.black);
        const lh: i32 = @intCast(th.fonts.normal.height);
        var buf: [256]u8 = undefined;
        const room = all.w - 2 * tip_pad;
        cv.text(th.fonts.bold, .{ .x = tip_pad, .y = tip_pad }, th.palette.black, ui.fit(th.fonts.bold, t.tip_title, room, &buf));
        for (t.tip_lines, 1..) |l, n| {
            cv.text(th.fonts.normal, .{ .x = tip_pad, .y = tip_pad + lh * @as(i32, @intCast(n)) }, th.palette.black, ui.fit(th.fonts.normal, l, room, &buf));
        }
        return null;
    }

    fn tooltipInput(ctx: *anyopaque, ev: client.Input) void {
        const t: *Tray = @ptrCast(@alignCast(ctx));
        if (ev == .press or ev == .motion) t.hideTooltip();
    }

    fn tooltipClosed(ctx: *anyopaque) void {
        const t: *Tray = @ptrCast(@alignCast(ctx));
        if (t.tooltip) |s| if (t.disp.alive(s)) s.destroy();
        t.tooltip = null;
    }

    // ---- the window ----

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
        if (t.host) |h| h.setIconSize(t.iconPx());
    }

    fn onOrientation(data: ?*anyopaque, _: ?*c.struct_waystep_dock_item_v1, o: u32) callconv(.c) void {
        const t: *Tray = @ptrCast(@alignCast(data));
        t.orientation = std.enums.fromInt(layout.Orientation, o) orelse .vertical;
    }
};

/// A well's edge, a pixel wide: the tile darkened along the top and
/// left and lightened along the bottom and right, so it takes the
/// colour of whatever IconBack is.
fn wellEdge(cv: ui.Canvas, r: ui.Rect) void {
    shadeRect(cv, .{ .x = r.x, .y = r.y, .w = r.w, .h = 1 }, .gray(0), 0x70);
    shadeRect(cv, .{ .x = r.x, .y = r.y + 1, .w = 1, .h = r.h - 1 }, .gray(0), 0x70);
    shadeRect(cv, .{ .x = r.x + 1, .y = r.y + r.h - 1, .w = r.w - 1, .h = 1 }, .gray(0xff), 0x70);
    shadeRect(cv, .{ .x = r.x + r.w - 1, .y = r.y + 1, .w = 1, .h = r.h - 2 }, .gray(0xff), 0x70);
}

/// `col` over `r`, covering `alpha` of 255 of what is there.
fn shadeRect(cv: ui.Canvas, r: ui.Rect, col: ui.Color, alpha: u8) void {
    const x: f32 = @floatFromInt(r.x);
    const y: f32 = @floatFromInt(r.y);
    cv.box(x, y, x + @as(f32, @floatFromInt(r.w)), y + @as(f32, @floatFromInt(r.h)), .{ .fill = col, .fill_alpha = alpha, .edge = col, .edge_width = 0 });
}

/// How much of `s` goes on a line `w` wide: all of it, or up to the
/// last space that fits, or all of a word wider than the line, which is
/// cut where it is drawn.
fn wrapAt(f: *toolkit.font.WMFont, s: []const u8, w: i32) usize {
    var end: usize = 0;
    while (end < s.len) {
        const next = std.mem.indexOfScalarPos(u8, s, end + 1, ' ') orelse s.len;
        if (end > 0 and ui.textWidth(f, s[0..next]) > w) break;
        end = next;
    }
    return end;
}

/// `img` fitted into `r`, keeping its proportions, centred.
fn fitRect(img: *const raster.Image, r: ui.Rect) ui.Rect {
    const iw: i32 = @intCast(img.width);
    const ih: i32 = @intCast(img.height);
    if (iw <= 0 or ih <= 0) return r;
    var w = r.w;
    var h = r.h;
    if (iw * r.h > ih * r.w) h = @max(1, @divTrunc(r.w * ih, iw)) else w = @max(1, @divTrunc(r.h * iw, ih));
    return .{ .x = r.x + @divTrunc(r.w - w, 2), .y = r.y + @divTrunc(r.h - h, 2), .w = w, .h = h };
}

/// A tooltip's text as plain lines: programs may send the subset of
/// HTML KDE draws, so tags go, <br> and </p> become line breaks, and the
/// common entities are decoded.
pub fn plainText(a: std.mem.Allocator, s: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < s.len) {
        if (s[i] == '<') {
            const end = std.mem.indexOfScalarPos(u8, s, i, '>') orelse break;
            const tag = std.mem.trim(u8, s[i + 1 .. end], " /");
            const name = tag[0 .. std.mem.indexOfAny(u8, tag, " \t") orelse tag.len];
            if (std.ascii.eqlIgnoreCase(name, "br") or (s[i + 1] == '/' and (std.ascii.eqlIgnoreCase(name, "p") or std.ascii.eqlIgnoreCase(name, "div") or std.ascii.eqlIgnoreCase(name, "li"))))
                try out.append(a, '\n');
            i = end + 1;
        } else if (s[i] == '&') {
            const entities = [_][2][]const u8{ .{ "&amp;", "&" }, .{ "&lt;", "<" }, .{ "&gt;", ">" }, .{ "&quot;", "\"" }, .{ "&#39;", "'" }, .{ "&apos;", "'" }, .{ "&nbsp;", " " } };
            const known = for (entities) |e| {
                if (std.mem.startsWith(u8, s[i..], e[0])) break e;
            } else null;
            if (known) |e| {
                try out.appendSlice(a, e[1]);
                i += e[0].len;
            } else {
                try out.append(a, '&');
                i += 1;
            }
        } else {
            try out.append(a, s[i]);
            i += 1;
        }
    }
    return out.items;
}

test plainText {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("Connected to home\nSignal 80%", try plainText(a, "Connected to <b>home</b><br/>Signal 80%"));
    try std.testing.expectEqualStrings("Tom & Jerry <3>\n", try plainText(a, "<p>Tom &amp; Jerry &lt;3&gt;</p>"));
    try std.testing.expectEqualStrings("a & b", try plainText(a, "a & b"));
}

test fitRect {
    const img = try raster.Image.create(std.testing.allocator, 40, 20, true);
    defer img.release();
    try std.testing.expectEqual(ui.Rect{ .x = 0, .y = 5, .w = 20, .h = 10 }, fitRect(img, .{ .x = 0, .y = 0, .w = 20, .h = 20 }));
}
