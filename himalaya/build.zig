const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const use_iconv = b.option(bool, "iconv", "Use system iconv for MIME decoding") orelse target.query.isNative();
    const build_options = b.addOptions();
    build_options.addOption(bool, "use_iconv", use_iconv);
    const config_module = b.addModule("mail_config", .{
        .root_source_file = b.path("src/shared_config.zig"),
        .target = target,
        .optimize = optimize,
    });
    const mod = b.addModule("himalaya", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{
            .{ .name = "build_options", .module = build_options.createModule() },
            .{ .name = "mail_config", .module = config_module },
        },
    });
    const prepare = b.addSystemCommand(&.{"bash"});
    prepare.addFileArg(b.path("tools/prepare_sqlite.sh"));
    mod.addCSourceFile(.{
        .file = prepare.addOutputFileArg("sqlite3.c"),
        .flags = &.{ "-O2", "-DSQLITE_THREADSAFE=1", "-DSQLITE_OMIT_LOAD_EXTENSION", "-DSQLITE_ENABLE_FTS5" },
    });
    if (target.result.os.tag == .linux) mod.linkSystemLibrary("m", .{});
    if (use_iconv and target.result.os.tag.isDarwin()) mod.linkSystemLibrary("iconv", .{});
    const cli = b.addExecutable(.{
        .name = "himalaya",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "himalaya", .module = mod }},
        }),
    });
    b.installArtifact(cli);
    const test_step = b.step("test", "Run Himalaya library tests");
    const tests = b.addTest(.{ .root_module = mod });
    test_step.dependOn(&b.addRunArtifact(tests).step);
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = config_module })).step);
    const run = b.step("run", "Run the Himalaya CLI");
    const run_cli = b.addRunArtifact(cli);
    run_cli.addPassthruArgs();
    run.dependOn(&run_cli.step);
}
