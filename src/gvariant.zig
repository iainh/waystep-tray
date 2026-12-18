//! Reading GVariants, the values GDBus passes, from Zig.

const std = @import("std");
const c = @import("c");

/// The GVariant type `s`, such as "(s)" or "a{sv}".
pub fn vt(s: [*:0]const u8) *const c.GVariantType {
    return @ptrCast(s);
}

/// The text of a string or object path `v`, or "" for another type.
/// With `unref`, drops the caller's reference to `v`: the text then lives
/// as long as the container `v` came from.
pub fn str(v: ?*c.GVariant, unref: bool) []const u8 {
    const x = v orelse return "";
    defer if (unref) c.g_variant_unref(x);
    if (c.g_variant_is_of_type(x, vt("s")) == 0 and c.g_variant_is_of_type(x, vt("o")) == 0) return "";
    return std.mem.span(c.g_variant_get_string(x, null));
}

/// Entry `key` of the a{sv} `dict` when it has type `ty`; the caller
/// unrefs it.
pub fn lookup(dict: ?*c.GVariant, key: [*:0]const u8, ty: [*:0]const u8) ?*c.GVariant {
    return c.g_variant_lookup_value(dict, key, vt(ty));
}

/// The text of string entry `key` (type "s", or "o" for an object path),
/// copied with `a`; "" when it is not there.
pub fn lookupStr(a: std.mem.Allocator, dict: ?*c.GVariant, key: [*:0]const u8, ty: [*:0]const u8) []const u8 {
    const v = lookup(dict, key, ty) orelse return "";
    defer c.g_variant_unref(v);
    return a.dupe(u8, str(v, false)) catch "";
}

pub fn lookupBool(dict: ?*c.GVariant, key: [*:0]const u8, default: bool) bool {
    const v = lookup(dict, key, "b") orelse return default;
    defer c.g_variant_unref(v);
    return c.g_variant_get_boolean(v) != 0;
}

pub fn lookupInt(dict: ?*c.GVariant, key: [*:0]const u8, default: i32) i32 {
    const v = lookup(dict, key, "i") orelse return default;
    defer c.g_variant_unref(v);
    return c.g_variant_get_int32(v);
}

/// `text` parsed as a GVariant of type `ty`, for tests.
pub fn parse(ty: [*:0]const u8, text: [*:0]const u8) !*c.GVariant {
    const v = c.g_variant_parse(vt(ty), text, null, null, null) orelse return error.Parse;
    return c.g_variant_ref_sink(v).?;
}
