const std = @import("std");
const wstk_build = @import("wstk");

/// Libraries the tray links (pkg-config) beyond wstk's: GIO, for the
/// session bus (StatusNotifierItem and com.canonical.dbusmenu).
const system_libs = [_][]const u8{
    "gio-2.0",
};

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    // WayStep's tree, for the dock protocol it defines.
    const waystep = b.dependency("waystep", .{ .target = target, .optimize = optimize });
    // wstk, the WayStep Toolkit: widgets, text, raster images, defaults
    // domains and themes, built from its source tree.
    const wstk = b.dependency("wstk", .{ .target = target, .optimize = optimize });
    const datadir = b.option([]const u8, "datadir", "Data directory, relative to the prefix (default: share)") orelse "share";
    const sysconfdir = b.option([]const u8, "sysconfdir", "Configuration directory, relative to the prefix (default: etc)") orelse "etc";

    // The protocol the tray uses beyond wstk's.
    const protocols = wstk_build.clientProtocols(b, &.{
        .{ waystep.path("protocol/waystep-dock-v1.xml"), "waystep-dock-v1" },
    });

    // One "c" module for the tray and the toolkit, so both see the same
    // C types.
    const tc = b.addTranslateC(.{
        .root_source_file = b.path("src/c.h"),
        .target = target,
        .optimize = optimize,
    });
    wstk_build.addIncludes(wstk, tc);
    tc.addIncludePath(protocols.include);
    for (system_libs) |lib| tc.linkSystemLibrary(lib, .{});
    const c_mod = tc.createModule();

    // WayStep's data and global defaults, where the tray reads the
    // user's theme for the tiles.
    const build_options = subst(b, b.path("src/build_options.zig.in"), "build_options.zig", &.{
        .{ "@version@", .{ .text = zon.version } },
        .{ "@pkgdatadir@", deployed(b, b.pathJoin(&.{ datadir, "waystep" })) },
        .{ "@pkgconfdir@", deployed(b, b.pathJoin(&.{ sysconfdir, "waystep" })) },
    });
    const build_options_mod = b.createModule(.{ .root_source_file = build_options });

    const toolkit = wstk.module("wstk");
    toolkit.addImport("c", c_mod);

    const mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{
            .{ .name = "c", .module = c_mod },
            .{ .name = "build_options", .module = build_options_mod },
            .{ .name = "toolkit", .module = toolkit },
        },
    });
    for (system_libs) |lib| mod.linkSystemLibrary(lib, .{});
    for (protocols.glue) |g| mod.addCSourceFile(.{ .file = g });
    const exe = b.addExecutable(.{ .name = "waystep-tray", .root_module = mod });
    b.installArtifact(exe);

    // The systemd user unit, which WayStep's session target starts.
    const unit = subst(b, b.path("data/waystep-tray.service.in"), "waystep-tray.service", &.{
        .{ "@bindir@", deployed(b, "bin") },
    });
    b.getInstallStep().dependOn(&b.addInstallFileWithDir(unit, .{ .custom = datadir }, "systemd/user/waystep-tray.service").step);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.addPassthruArgs();
    b.step("run", "Run the tray").dependOn(&run_cmd.step);

    const tests = b.addTest(.{ .root_module = mod });
    b.step("test", "Run unit tests").dependOn(&b.addRunArtifact(tests).step);
}

const zon = @import("build.zig.zon");

/// A replacement for `subst`: fixed text, or a path under the deployed
/// prefix.
const Value = union(enum) { text: []const u8, path: std.Build.LazyPath };
const Replacement = struct { []const u8, Value };

fn deployed(b: *std.Build, sub_path: []const u8) Value {
    return .{ .path = b.graph.path(.deployed_prefix, sub_path) };
}

/// `sed -e s:PLACEHOLDER:VALUE:` over `source`, as WayStep's build fills
/// in its build options: a path has its "DIR/../" parts removed, so
/// -Dsysconfdir=../etc gives /etc rather than /usr/../etc.
fn subst(b: *std.Build, source: std.Build.LazyPath, basename: []const u8, replacements: []const Replacement) std.Build.LazyPath {
    const sed = b.addSystemCommand(&.{"sed"});
    for (replacements, 0..) |r, i| switch (r[1]) {
        .text => |text| sed.addArgs(&.{ "-e", b.fmt("s|{s}|{s}|", .{ r[0], text }) }),
        .path => |path| {
            sed.addArg("-e");
            sed.addDirectoryArg2(path, .{
                .prefix = b.fmt("/{s}/{{s|{s}|", .{ r[0], r[0] }),
                .suffix = b.fmt("|;:p{d};s|/[^/][^/]*/\\.\\./|/|;tp{d};}}", .{ i, i }),
                .make_absolute = true,
            });
        },
    };
    sed.addFileArg(source);
    return sed.captureStdOut(.{ .basename = basename });
}
