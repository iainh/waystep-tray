//! Where the tray's tiles and icons go. Each tile holds four icons in a
//! 2×2 grid of sunken wells, and the tray takes one more tile for each
//! further four icons. Sizes scale with the tile, from 26-pixel wells 2
//! pixels apart on WayStep's 64-pixel tile.

const std = @import("std");
const Rect = @import("toolkit").ui.Rect;

/// Icons on one tile.
pub const per_tile = 4;

/// Which way tiles after the first run (waystep_dock_item_v1's
/// orientation): downwards in the Dock, sideways in a drawer.
pub const Orientation = enum(u32) { vertical = 0, horizontal = 1 };

/// The tiles `items` icons need: one even when there are none, so the
/// tray keeps its place in the Dock.
pub fn tilesFor(items: usize) u32 {
    return @intCast(@max(1, std.math.divCeil(usize, items, per_tile) catch unreachable));
}

/// The tiles a surface `w` × `h` holds: what the compositor granted.
pub fn tilesIn(tile: i32, o: Orientation, w: i32, h: i32) u32 {
    const along = if (o == .vertical) h else w;
    return @intCast(@max(1, @divTrunc(along, @max(tile, 1))));
}

/// The size of a surface showing `tiles` tiles.
pub fn surfaceSize(tile: i32, o: Orientation, tiles: u32) [2]i32 {
    const n: i32 = @intCast(tiles);
    return if (o == .vertical) .{ tile, tile * n } else .{ tile * n, tile };
}

/// Tile `i`, counting from the first.
pub fn tileRect(tile: i32, o: Orientation, i: u32) Rect {
    const off = tile * @as(i32, @intCast(i));
    return if (o == .vertical)
        .{ .x = 0, .y = off, .w = tile, .h = tile }
    else
        .{ .x = off, .y = 0, .w = tile, .h = tile };
}

/// The well icon `index` sits in: left to right, then top to bottom
/// within a tile, then on to the next tile.
pub fn wellRect(tile: i32, o: Orientation, index: usize) Rect {
    const well = @divTrunc(tile * 26, 64);
    const gap = @divTrunc(tile * 2, 64);
    const pad = @divTrunc(tile - 2 * well - gap, 2);
    const t = tileRect(tile, o, @intCast(index / per_tile));
    const slot: i32 = @intCast(index % per_tile);
    return .{
        .x = t.x + pad + @mod(slot, 2) * (well + gap),
        .y = t.y + pad + @divTrunc(slot, 2) * (well + gap),
        .w = well,
        .h = well,
    };
}

test "a fifth icon takes a second tile, and an empty tray keeps one" {
    try std.testing.expectEqual(@as(u32, 1), tilesFor(0));
    try std.testing.expectEqual(@as(u32, 1), tilesFor(4));
    try std.testing.expectEqual(@as(u32, 2), tilesFor(5));
    try std.testing.expectEqual(@as(u32, 2), tilesFor(8));
    try std.testing.expectEqual(@as(u32, 3), tilesFor(9));
}

test "the tiles granted follow the orientation" {
    try std.testing.expectEqual(@as(u32, 2), tilesIn(64, .vertical, 64, 128));
    try std.testing.expectEqual(@as(u32, 1), tilesIn(64, .horizontal, 64, 128));
    try std.testing.expectEqual(@as(u32, 3), tilesIn(48, .horizontal, 144, 48));
    try std.testing.expectEqual([2]i32{ 64, 192 }, surfaceSize(64, .vertical, 3));
    try std.testing.expectEqual([2]i32{ 192, 64 }, surfaceSize(64, .horizontal, 3));
}

test "the sixth icon is top right on the second tile" {
    // 26-pixel wells 2 apart leave 5 pixels each side on a 64-pixel tile.
    try std.testing.expectEqual(Rect{ .x = 33, .y = 69, .w = 26, .h = 26 }, wellRect(64, .vertical, 5));
    try std.testing.expectEqual(Rect{ .x = 97, .y = 5, .w = 26, .h = 26 }, wellRect(64, .horizontal, 5));
    try std.testing.expectEqual(Rect{ .x = 5, .y = 33, .w = 26, .h = 26 }, wellRect(64, .vertical, 2));
}
