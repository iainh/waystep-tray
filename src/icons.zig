//! The pictures tray icons are drawn from: an icon named in the user's
//! icon theme (or in a folder the program gives, its IconThemePath), or
//! pixels the program sends over the bus.

const std = @import("std");
const c = @import("c");
const toolkit = @import("toolkit");
const raster = toolkit.raster;
const icon_theme = toolkit.icon_theme;

const gpa = std.heap.c_allocator;

/// Icons by name, loaded once and kept: programs change between a few.
pub const Icons = struct {
    io: std.Io,
    env: *const std.process.Environ.Map,
    home: []const u8,
    theme: []const u8,
    lookup: icon_theme.Lookup,
    arena: std.heap.ArenaAllocator,
    /// Loaded icons by "folder\x00name@size"; null for one not found.
    cache: std.StringHashMapUnmanaged(?*raster.Image) = .empty,
    /// A lookup in each program's own icon folder.
    folders: std.StringHashMapUnmanaged(*Folder) = .empty,

    const Folder = struct { env: std.process.Environ.Map, lookup: icon_theme.Lookup };

    /// Fallbacks with most programs' status icons, when the user's theme
    /// lacks them.
    const fallbacks = [_][]const u8{ "breeze", "Adwaita", "AdwaitaLegacy" };

    pub fn init(io: std.Io, env: *const std.process.Environ.Map, home: []const u8) Icons {
        const theme = icon_theme.userTheme(gpa, io, env, home) catch gpa.dupe(u8, "Adwaita") catch "Adwaita";
        return .{
            .io = io,
            .env = env,
            .home = home,
            .theme = theme,
            .lookup = .init(gpa, io, env, home, theme, &fallbacks),
            .arena = .init(gpa),
        };
    }

    /// Icon `name` about `px` pixels square: a file when `name` is an
    /// absolute path, else from `folder` (the item's IconThemePath, which
    /// may be empty), else from the user's theme. The image belongs to the
    /// cache.
    pub fn get(ic: *Icons, name: []const u8, folder: []const u8, px: u32) ?*raster.Image {
        if (name.len == 0) return null;
        var kbuf: [2 * std.fs.max_path_bytes]u8 = undefined;
        const key = std.fmt.bufPrint(&kbuf, "{s}\x00{s}@{d}", .{ folder, name, px }) catch return null;
        if (ic.cache.get(key)) |v| return v;
        const img = ic.find(name, folder, px);
        const k = ic.arena.allocator().dupe(u8, key) catch return img;
        ic.cache.put(ic.arena.allocator(), k, img) catch {};
        return img;
    }

    fn find(ic: *Icons, name: []const u8, folder: []const u8, px: u32) ?*raster.Image {
        if (std.fs.path.isAbsolute(name)) return load(name, px);
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        if (folder.len > 0) {
            // A folder of icons, as Electron and libappindicator write
            // them, then a theme inside it.
            for ([_][]const u8{ "svg", "png", "xpm" }) |ext| {
                const p = std.fmt.bufPrint(&buf, "{s}/{s}.{s}", .{ folder, name, ext }) catch continue;
                if (load(p, px)) |img| return img;
            }
            if (ic.folderLookup(folder)) |l| if (l.find(name, px, &buf)) |p| if (load(p, px)) |img| return img;
        }
        if (ic.lookup.find(name, px, &buf)) |p| return load(p, px);
        // Themes often have only one of an icon and its symbolic form.
        const suffix = "-symbolic";
        var nbuf: [256]u8 = undefined;
        const other = if (std.mem.endsWith(u8, name, suffix)) name[0 .. name.len - suffix.len] else std.fmt.bufPrint(&nbuf, "{s}" ++ suffix, .{name}) catch return null;
        return load(ic.lookup.find(other, px, &buf) orelse return null, px);
    }

    /// The themes in `folder`, which is an "icons" folder like
    /// /usr/share/icons: the user's theme, its fallbacks and hicolor
    /// looked up there alone.
    fn folderLookup(ic: *Icons, folder: []const u8) ?*icon_theme.Lookup {
        if (ic.folders.get(folder)) |f| return &f.lookup;
        const a = ic.arena.allocator();
        const f = a.create(Folder) catch return null;
        f.env = .init(gpa);
        const parent = std.fs.path.dirname(folder) orelse "/";
        const data_dir = if (std.mem.eql(u8, std.fs.path.basename(folder), "icons")) parent else folder;
        f.env.put("XDG_DATA_DIRS", data_dir) catch return null;
        f.env.put("XDG_DATA_HOME", "/nonexistent") catch return null;
        f.lookup = .init(gpa, ic.io, &f.env, "/nonexistent", ic.theme, &fallbacks);
        ic.folders.put(a, a.dupe(u8, folder) catch return null, f) catch return null;
        return &f.lookup;
    }
};

/// The picture at `path`, an SVG drawn `px` pixels on its longer side;
/// null when it cannot be read.
fn load(path: []const u8, px: u32) ?*raster.Image {
    const z = gpa.dupeSentinel(u8, path, 0) catch return null;
    defer gpa.free(z);
    return raster.loadImage(gpa, z, .{ .svg_size = px }) catch null;
}

/// The picture in `pixmaps` (D-Bus type a(iiay): width, height and
/// ARGB32 pixels in network byte order) best drawn `px` pixels square:
/// the smallest at least that big, else the largest. Null when there is
/// none.
pub fn fromPixmaps(pixmaps: ?*c.GVariant, px: u32) ?*raster.Image {
    var best: ?struct { w: u32, h: u32, data: []const u8 } = null;
    const n = c.g_variant_n_children(pixmaps);
    for (0..n) |i| {
        const p = c.g_variant_get_child_value(pixmaps, i);
        defer c.g_variant_unref(p);
        const wv = c.g_variant_get_child_value(p, 0);
        const hv = c.g_variant_get_child_value(p, 1);
        const dv = c.g_variant_get_child_value(p, 2);
        defer for ([_]?*c.GVariant{ wv, hv, dv }) |v| c.g_variant_unref(v);
        const w = c.g_variant_get_int32(wv);
        const h = c.g_variant_get_int32(hv);
        var len: usize = 0;
        const ptr: ?[*]const u8 = @ptrCast(c.g_variant_get_fixed_array(dv, &len, 1));
        if (w <= 0 or h <= 0 or ptr == null) continue;
        const uw: u32 = @intCast(w);
        const uh: u32 = @intCast(h);
        if (len != @as(usize, uw) * uh * 4) continue;
        const size = @max(uw, uh);
        if (best) |b| {
            const bs = @max(b.w, b.h);
            const better = if (bs >= px) size >= px and size < bs else size > bs;
            if (!better) continue;
        }
        // The data lives in `pixmaps`, which outlives this loop.
        best = .{ .w = uw, .h = uh, .data = ptr.?[0..len] };
    }
    const b = best orelse return null;
    const img = raster.Image.create(gpa, b.w, b.h, true) catch return null;
    const out = img.pixels();
    var i: usize = 0;
    while (i < b.data.len) : (i += 4) {
        // A, R, G, B to R, G, B, A.
        out[i..][0..4].* = .{ b.data[i + 1], b.data[i + 2], b.data[i + 3], b.data[i] };
    }
    return img;
}

const gv = @import("gvariant.zig");

test fromPixmaps {
    // A 1x1 and a 2x2 picture: the 2x2 for 2 pixels and more, the 1x1
    // for 1, and the larger when none is big enough.
    const v = try gv.parse("a(iiay)",
        \\[(1, 1, [byte 0xff, 0x10, 0x20, 0x30]),
        \\ (2, 2, [byte 0x80, 1, 2, 3, 0x80, 4, 5, 6, 0x80, 7, 8, 9, 0, 10, 11, 12]),
        \\ (3, 3, [byte 1, 2, 3])]
    );
    defer c.g_variant_unref(v);
    const one = fromPixmaps(v, 1).?;
    defer one.release();
    try std.testing.expectEqual(@as(u32, 1), one.width);
    try std.testing.expectEqualSlices(u8, &.{ 0x10, 0x20, 0x30, 0xff }, one.pixels()[0..4]);
    const two = fromPixmaps(v, 22).?;
    defer two.release();
    try std.testing.expectEqual(@as(u32, 2), two.width);
    try std.testing.expectEqualSlices(u8, &.{ 10, 11, 12, 0 }, two.pixels()[12..16]);
    // The 3x3 has too few bytes and is skipped.
    const empty = try gv.parse("a(iiay)", "[(3, 3, [byte 1, 2, 3])]");
    defer c.g_variant_unref(empty);
    try std.testing.expectEqual(@as(?*raster.Image, null), fromPixmaps(empty, 2));
}
