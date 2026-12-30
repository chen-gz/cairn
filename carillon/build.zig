const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const iconv = b.option(bool, "iconv", "Shared mail configuration dependency options") orelse target.query.isNative();
    const shared = b.dependency("himalaya", .{ .target = target, .optimize = optimize, .iconv = iconv });
    const test_tls = b.addModule("test_tls", .{ .root_source_file = b.path("test/tls.zig"), .target = target, .optimize = optimize, .link_libc = true });
    const mod = b.addModule("carillon", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{ .{ .name = "mail_config", .module = shared.module("mail_config") }, .{ .name = "test_tls", .module = test_tls } },
    });
    const cli = b.addExecutable(.{
        .name = "carillon",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "carillon", .module = mod }},
        }),
    });
    b.installArtifact(cli);
    const test_step = b.step("test", "Run Carillon watcher tests");
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = mod })).step);
    const run = b.step("run", "Run the Carillon CLI");
    const run_cli = b.addRunArtifact(cli);
    run_cli.addPassthruArgs();
    run.dependOn(&run_cli.step);
}
