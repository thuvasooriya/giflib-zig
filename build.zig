const std = @import("std");
const zbh = @import("zig_build_helper");
const build_zon = @import("build.zig.zon");

comptime {
    zbh.checkZigVersion("0.15.2");
}

const lib_sources = &[_][]const u8{
    "dgif_lib.c",
    "egif_lib.c",
    "gifalloc.c",
    "gif_err.c",
    "gif_font.c",
    "gif_hash.c",
    "openbsd-reallocarray.c",
    "quantize.c",
};

const util_sources = &[_][]const u8{
    "qprintf.c",
    "quantize.c",
    "getarg.c",
};

const tool_defs = [_]struct { name: []const u8, src: []const u8 }{
    .{ .name = "gif2rgb", .src = "gif2rgb.c" },
    .{ .name = "gifbuild", .src = "gifbuild.c" },
    .{ .name = "giffix", .src = "giffix.c" },
    .{ .name = "giftext", .src = "giftext.c" },
    .{ .name = "giftool", .src = "giftool.c" },
    .{ .name = "gifclrmp", .src = "gifclrmp.c" },
};

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const upstream = b.dependency("upstream", .{});
    const shared = b.option(bool, "shared", "Build shared libgif instead of static") orelse false;
    const tools = b.option(bool, "tools", "Build and install upstream installable tools") orelse true;

    const lib = buildLibrary(b, target, optimize, upstream, if (shared) .dynamic else .static);
    b.installArtifact(lib);

    if (tools) {
        addTools(b, target, optimize, upstream, lib);
    }

    const ci_step = b.step("ci", "Build release archives for all targets");
    addCiTargets(b, ci_step);
}

fn addTools(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    upstream: *std.Build.Dependency,
    gif_lib: *std.Build.Step.Compile,
) void {
    const util = b.addLibrary(.{
        .name = "util",
        .root_module = b.createModule(.{ .target = target, .optimize = optimize, .link_libc = true }),
        .linkage = .static,
    });
    util.addIncludePath(upstream.path(""));
    util.addCSourceFiles(.{ .root = upstream.path(""), .files = util_sources, .flags = &.{"-w"} });

    for (tool_defs) |tool| {
        const exe = b.addExecutable(.{
            .name = tool.name,
            .root_module = b.createModule(.{ .target = target, .optimize = optimize, .link_libc = true }),
        });
        exe.addIncludePath(upstream.path(""));
        exe.addCSourceFile(.{ .file = upstream.path(tool.src), .flags = &.{"-w"} });
        exe.linkLibrary(gif_lib);
        exe.linkLibrary(util);
        exe.linkSystemLibrary("m");
        b.installArtifact(exe);
    }
}

pub fn buildLibrary(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    upstream: *std.Build.Dependency,
    linkage: std.builtin.LinkMode,
) *std.Build.Step.Compile {
    const lib = b.addLibrary(.{
        .name = "gif",
        .root_module = b.createModule(.{
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
        .linkage = linkage,
    });

    lib.addCSourceFiles(.{
        .root = upstream.path(""),
        .files = lib_sources,
        .flags = &.{"-w"},
    });

    lib.installHeader(upstream.path("gif_lib.h"), "gif_lib.h");

    return lib;
}

fn addCiTargets(b: *std.Build, ci_step: *std.Build.Step) void {
    const version = zbh.Dependencies.extractVersionFromUrl(build_zon.dependencies.upstream.url) orelse build_zon.version;

    const write_version = b.addWriteFiles();
    _ = write_version.add("version", version);
    ci_step.dependOn(&b.addInstallFile(write_version.getDirectory().path(b, "version"), "version").step);

    const install_path = b.getInstallPath(.prefix, ".");

    for (zbh.Ci.standard) |target_str| {
        const target = zbh.Ci.resolve(b, target_str);
        const platform = zbh.Platform.detect(target.result);
        const upstream = b.dependency("upstream", .{});

        const lib = buildLibrary(b, target, .ReleaseFast, upstream, .static);

        const archive_root = b.fmt("giflib-{s}-{s}", .{ version, target_str });
        const target_lib_dir: std.Build.InstallDir = .{ .custom = b.fmt("{s}/lib", .{archive_root}) };
        const target_include_dir: std.Build.InstallDir = .{ .custom = b.fmt("{s}/include", .{archive_root}) };
        const target_bin_dir: std.Build.InstallDir = .{ .custom = b.fmt("{s}/bin", .{archive_root}) };

        const install_lib = b.addInstallArtifact(lib, .{ .dest_dir = .{ .override = target_lib_dir } });
        const install_header = b.addInstallFileWithDir(upstream.path("gif_lib.h"), target_include_dir, "gif_lib.h");

        const util = b.addLibrary(.{
            .name = "util",
            .root_module = b.createModule(.{ .target = target, .optimize = .ReleaseFast, .link_libc = true }),
            .linkage = .static,
        });
        util.addIncludePath(upstream.path(""));
        util.addCSourceFiles(.{ .root = upstream.path(""), .files = util_sources, .flags = &.{"-w"} });

        var tool_install_steps: [tool_defs.len]*std.Build.Step.InstallArtifact = undefined;
        for (tool_defs, 0..) |tool, i| {
            const exe = b.addExecutable(.{
                .name = tool.name,
                .root_module = b.createModule(.{ .target = target, .optimize = .ReleaseFast, .link_libc = true }),
            });
            exe.addIncludePath(upstream.path(""));
            exe.addCSourceFile(.{ .file = upstream.path(tool.src), .flags = &.{"-w"} });
            exe.linkLibrary(lib);
            exe.linkLibrary(util);
            exe.linkSystemLibrary("m");
            tool_install_steps[i] = b.addInstallArtifact(exe, .{ .dest_dir = .{ .override = target_bin_dir } });
        }

        const archive = zbh.Archive.create(b, archive_root, platform.is_windows, install_path);
        archive.step.dependOn(&install_lib.step);
        archive.step.dependOn(&install_header.step);
        for (&tool_install_steps) |step| {
            archive.step.dependOn(&step.step);
        }
        ci_step.dependOn(&archive.step);
    }
}
