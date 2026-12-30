// SPDX-License-Identifier: GPL-3.0-or-later
const std = @import("std");
const zon: struct {
    name: @Type(.enum_literal),
    version: []const u8,
    fingerprint: u64,
    minimum_zig_version: []const u8,
    license: []const u8,
    dependencies: struct {},
    paths: []const []const u8,
} = @import("build.zig.zon");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const lib_mod = b.addModule("ugreen", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    lib_mod.addOptions("lint_files", lintFiles(b));
    const build_info = b.addOptions();
    build_info.addOption([]const u8, "version", zon.version);
    lib_mod.addOptions("build_info", build_info);
    lib_mod.addAnonymousImport("flags_md", .{ .root_source_file = b.path("docs/flags.md") });
    lib_mod.addAnonymousImport("cli_spec_md", .{ .root_source_file = b.path("docs/cli-spec.md") });

    const exe = b.addExecutable(.{
        .name = "ugreen-link",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "ugreen", .module = lib_mod }},
        }),
    });
    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    if (b.args) |args| run_cmd.addArgs(args);
    b.step("run", "Run ugreen-link").dependOn(&run_cmd.step);

    const fmt_paths: []const []const u8 = &.{ "build.zig", "build.zig.zon", "src", "tests" };
    const fmt_check = b.addFmt(.{ .paths = fmt_paths, .check = true });
    b.step("fmt", "Format the sources (hand-aligned tables sit between `// zig fmt: off` and `on`)").dependOn(&b.addFmt(.{ .paths = fmt_paths }).step);

    const test_step = b.step("test", "Run all tests");
    test_step.dependOn(&fmt_check.step);
    const filter = b.option([]const u8, "test-filter", "Run only the unit tests whose name contains this");
    const unit_tests = b.addTest(.{ .root_module = lib_mod, .filters = if (filter) |f| b.dupeStrings(&.{f}) else &.{} });
    test_step.dependOn(&b.addRunArtifact(unit_tests).step);

    const exe_tests = b.addTest(.{ .root_module = exe.root_module });
    test_step.dependOn(&b.addRunArtifact(exe_tests).step);

    const golden_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/golden_test.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "ugreen", .module = lib_mod }},
        }),
    });
    test_step.dependOn(&b.addRunArtifact(golden_tests).step);
}

fn lintFiles(b: *std.Build) *std.Build.Step.Options {
    var names: std.ArrayList([]const u8) = .empty;
    var dir = std.fs.cwd().openDir(b.pathFromRoot("src"), .{ .iterate = true }) catch @panic("cannot list src/");
    defer dir.close();
    var it = dir.iterate();
    while (it.next() catch @panic("cannot list src/")) |e| {
        if (e.kind == .file and std.mem.endsWith(u8, e.name, ".zig")) names.append(b.allocator, b.dupe(e.name)) catch @panic("OOM");
    }
    std.mem.sort([]const u8, names.items, {}, struct {
        fn lt(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.lessThan(u8, x, y);
        }
    }.lt);
    const opts = b.addOptions();
    opts.addOption([]const []const u8, "src_files", names.items);
    inline for (.{ .{ "udev_rule", "packaging/udev/70-ugreen-link.rules" }, .{ "udev_group_rule", "packaging/udev/71-ugreen-link-group.rules" } }) |r| {
        const text = std.fs.cwd().readFileAlloc(b.allocator, b.pathFromRoot(r[1]), 64 * 1024) catch @panic("cannot read " ++ r[1]);
        opts.addOption([]const u8, r[0], text);
    }
    return opts;
}
