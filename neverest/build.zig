const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const iconv = b.option(bool, "iconv", "Use system iconv for MIME decoding") orelse target.query.isNative();
    const himalaya = b.dependency("himalaya", .{ .target = target, .optimize = optimize, .iconv = iconv });
    const carillon = b.dependency("carillon", .{ .target = target, .optimize = optimize, .iconv = iconv });
    const mod = b.addModule("neverest", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "himalaya", .module = himalaya.module("himalaya") },
            .{ .name = "carillon", .module = carillon.module("carillon") },
        },
    });
    const exe = b.addExecutable(.{
        .name = "neverest",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "neverest", .module = mod }},
        }),
    });
    b.installArtifact(exe);
    const tests = b.step("test", "Run native Neverest tests");
    tests.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = mod })).step);
    const run = b.step("run", "Run the native Neverest CLI");
    const command = b.addRunArtifact(exe);
    command.addPassthruArgs();
    run.dependOn(&command.step);
}
