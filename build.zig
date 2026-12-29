const std = @import("std");

// Although this function looks imperative, it does not perform the build
// directly and instead it mutates the build graph (`b`) that will be then
// executed by an external runner. The functions in `std.Build` implement a DSL
// for defining build steps and express dependencies between them, allowing the
// build runner to parallelize the build automatically (and the cache system to
// know when a step doesn't need to be re-run).
pub fn build(b: *std.Build) void {
    // Standard target options allow the person running `zig build` to choose
    // what target to build for. Here we do not override the defaults, which
    // means any target is allowed, and the default is native. Other options
    // for restricting supported target set are available.
    const target = b.standardTargetOptions(.{});
    // Standard optimization options allow the person running `zig build` to select
    // between debug, safe, fast, and small. Here we do not
    // set a preferred release mode, allowing the user to decide how to optimize.
    const optimize = b.standardOptimizeOption(.{});
    const use_iconv = b.option(
        bool,
        "iconv",
        "Link system iconv for legacy charset transcoding such as GB2312/GBK/GB18030/Big5/Shift_JIS (default: true for native targets)",
    ) orelse target.query.isNative();
    const bundle_macos_app = b.option(
        bool,
        "macos-app",
        "Bundle zig-out/Cairn.app after building (default: true for native macOS builds)",
    ) orelse (target.query.isNative() and target.result.os.tag == .macos);

    const build_options = b.addOptions();
    build_options.addOption(bool, "use_iconv", use_iconv);
    // It's also possible to define more custom flags to toggle optional features
    // of this build script using `b.option()`. All defined flags (including
    // target and optimize options) will be listed when running `zig build --help`
    // in this directory.

    // This creates a module, which represents a collection of source files alongside
    // some compilation options, such as optimization mode and linked system libraries.
    // Zig modules are the preferred way of making Zig code available to consumers.
    // addModule defines a module that we intend to make available for importing
    // to our consumers. We must give it a name because a Zig package can expose
    // multiple modules and consumers will need to be able to specify which
    // module they want to access.
    const mod = b.addModule("cairn", .{
        // The root source file is the "entry point" of this module. Users of
        // this module will only be able to access public declarations contained
        // in this file, which means that if you have declarations that you
        // intend to expose to consumers that were defined in other files part
        // of this module, you will have to make sure to re-export them from
        // the root file.
        .root_source_file = b.path("src/root.zig"),
        // Later on we'll use this module as the root module of a test executable
        // which requires us to specify a target.
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "build_options", .module = build_options.createModule() },
        },
    });
    const prepare_sqlite = b.addSystemCommand(&.{"bash"});
    prepare_sqlite.addFileArg(b.path("tools/prepare_sqlite.sh"));
    mod.addCSourceFile(.{
        .file = prepare_sqlite.addOutputFileArg("sqlite3.c"),
        .flags = &.{
            "-O2",
            "-DSQLITE_THREADSAFE=1",
            "-DSQLITE_OMIT_LOAD_EXTENSION",
            "-DSQLITE_ENABLE_FTS5",
        },
    });
    mod.link_libc = true;
    if (target.result.os.tag == .linux) mod.linkSystemLibrary("m", .{});
    if (target.result.os.tag == .macos) {
        if (b.option([]const u8, "macos-sdk", "macOS SDK path for explicit macOS targets")) |sdk| {
            mod.addSystemFrameworkPath(.{ .cwd_relative = b.pathJoin(&.{ sdk, "System", "Library", "Frameworks" }) });
        }
        mod.linkFramework("Security", .{});
        mod.linkFramework("CoreFoundation", .{});
    }
    if (use_iconv) {
        mod.link_libc = true;
        if (target.result.os.tag.isDarwin()) {
            mod.linkSystemLibrary("iconv", .{});
        }
    }

    // Here we define an executable. An executable needs to have a root module
    // which needs to expose a `main` function. While we could add a main function
    // to the module defined above, it's sometimes preferable to split business
    // logic and the CLI into two separate modules.
    //
    // If your goal is to create a Zig library for others to use, consider if
    // it might benefit from also exposing a CLI tool. A parser library for a
    // data serialization format could also bundle a CLI syntax checker, for example.
    //
    // If instead your goal is to create an executable, consider if users might
    // be interested in also being able to embed the core functionality of your
    // program in their own executable in order to avoid the overhead involved in
    // subprocessing your CLI tool.
    //
    // If neither case applies to you, feel free to delete the declaration you
    // don't need and to put everything under a single module.
    const exe = b.addExecutable(.{
        .name = "cairn",
        .root_module = b.createModule(.{
            // b.createModule defines a new module just like b.addModule but,
            // unlike b.addModule, it does not expose the module to consumers of
            // this package, which is why in this case we don't have to give it a name.
            .root_source_file = b.path("src/main.zig"),
            // Target and optimization levels must be explicitly wired in when
            // defining an executable or library (in the root module), and you
            // can also hardcode a specific target for an executable or library
            // definition if desireable (e.g. firmware for embedded devices).
            .target = target,
            .optimize = optimize,
            // List of modules available for import in source files part of the
            // root module.
            .imports = &.{
                // Here "cairn" is the name you will use in your source code to
                // import this module (e.g. `@import("cairn")`). The name is
                // repeated because you are allowed to rename your imports, which
                // can be extremely useful in case of collisions (which can happen
                // importing modules from different packages).
                .{ .name = "cairn", .module = mod },
            },
        }),
    });

    const embedded_neverest = b.option([]const u8, "embedded-neverest", "Override the embedded Neverest executable (must support sync --pull-only)");
    const embedded_himalaya = b.option([]const u8, "embedded-himalaya", "Override the pinned Himalaya executable");
    const embedded_carillon = b.option([]const u8, "embedded-carillon", "Override the pinned Carillon executable");

    const platform = b.fmt("{s}-{s}", .{
        @tagName(target.result.cpu.arch),
        if (target.result.os.tag.isDarwin()) "darwin" else @tagName(target.result.os.tag),
    });
    exe.root_module.addAnonymousImport("embedded_neverest", .{
        .root_source_file = prepareEmbeddedCli(b, "neverest", platform, embedded_neverest),
    });
    exe.root_module.addAnonymousImport("embedded_himalaya", .{
        .root_source_file = prepareEmbeddedCli(b, "himalaya", platform, embedded_himalaya),
    });
    exe.root_module.addAnonymousImport("embedded_carillon", .{
        .root_source_file = prepareEmbeddedCli(b, "carillon", platform, embedded_carillon),
    });

    // This declares intent for the executable to be installed into the
    // install prefix when running `zig build` (i.e. when executing the default
    // step). By default the install prefix is `zig-out/` but can be overridden
    // by passing `--prefix` or `-p`.
    const install_exe = b.addInstallArtifact(exe, .{});
    b.getInstallStep().dependOn(&install_exe.step);

    if (target.result.os.tag == .macos) {
        const app_step = addMacosApp(b, exe, target, bundle_macos_app);
        if (bundle_macos_app) {
            b.getInstallStep().dependOn(app_step);
        }
    }

    // This creates a top level step. Top level steps have a name and can be
    // invoked by name when running `zig build` (e.g. `zig build run`).
    // This will evaluate the `run` step rather than the default step.
    // For a top level step to actually do something, it must depend on other
    // steps (e.g. a Run step, as we will see in a moment).
    const run_step = b.step("run", "Run the app");

    // This creates a RunArtifact step in the build graph. A RunArtifact step
    // invokes an executable compiled by Zig. Steps will only be executed by the
    // runner if invoked directly by the user (in the case of top level steps)
    // or if another step depends on it, so it's up to you to define when and
    // how this Run step will be executed. In our case we want to run it when
    // the user runs `zig build run`, so we create a dependency link.
    const run_cmd = b.addRunArtifact(exe);
    run_step.dependOn(&run_cmd.step);

    // By making the run step depend on the default step, it will be run from the
    // installation directory rather than directly from within the cache directory.
    run_cmd.step.dependOn(b.getInstallStep());

    // This allows the user to pass arguments to the application in the build
    // command itself, like this: `zig build run -- arg1 arg2 etc`
    run_cmd.addPassthruArgs();

    // Creates an executable that will run `test` blocks from the provided module.
    // Here `mod` needs to define a target, which is why earlier we made sure to
    // set the releative field.
    const mod_tests = b.addTest(.{
        .root_module = mod,
    });

    // A run step that will run the test executable.
    const run_mod_tests = b.addRunArtifact(mod_tests);

    // Creates an executable that will run `test` blocks from the executable's
    // root module. Note that test executables only test one module at a time,
    // hence why we have to create two separate ones.
    const exe_tests = b.addTest(.{
        .root_module = exe.root_module,
    });

    // A run step that will run the second test executable.
    const run_exe_tests = b.addRunArtifact(exe_tests);

    // A top level step for running all tests. dependOn can be called multiple
    // times and since the two run steps do not depend on one another, this will
    // make the two of them run in parallel.
    const test_step = b.step("test", "Run tests");
    test_step.dependOn(&run_mod_tests.step);
    test_step.dependOn(&run_exe_tests.step);

    // Just like flags, top level steps are also listed in the `--help` menu.
    //
    // The Zig build system is entirely implemented in userland, which means
    // that it cannot hook into private compiler APIs. All compilation work
    // orchestrated by the build system will result in other Zig compiler
    // subcommands being invoked with the right flags defined. You can observe
    // these invocations when one fails (or you pass a flag to increase
    // verbosity) to validate assumptions and diagnose problems.
    //
    // Lastly, the Zig build system is relatively simple and self-contained,
    // and reading its source code will allow you to master it.
}

fn addMacosApp(
    b: *std.Build,
    exe: *std.Build.Step.Compile,
    target: std.Build.ResolvedTarget,
    _: bool,
) *std.Build.Step {
    const min_macos_version = "14.0";
    const swift_arch = switch (target.result.cpu.arch) {
        .aarch64 => "arm64",
        .x86_64 => "x86_64",
        else => @panic("unsupported macOS architecture for Cairn.app"),
    };
    const app_version = @import("build.zig.zon").version;

    const swift_build = b.addSystemCommand(&.{ "swiftc", "-O", "-target" });
    swift_build.addArg(b.fmt("{s}-apple-macosx{s}", .{ swift_arch, min_macos_version }));
    swift_build.addArgs(&.{
        "-framework", "AppKit",
        "-framework", "WebKit",
        "-framework", "UserNotifications",
    });
    swift_build.addFileArg(b.path("macos/CairnApp.swift"));
    swift_build.addFileArg(b.path("macos/CairnBackendState.swift"));
    swift_build.addArg("-o");
    const swift_exe = swift_build.addOutputFileArg("Cairn");

    const gen_icon = b.addSystemCommand(&.{"swift"});
    gen_icon.addFileArg(b.path("macos/generate_icon.swift"));
    const iconset_dir = gen_icon.addOutputDirectoryArg("AppIcon.iconset");

    const iconutil = b.addSystemCommand(&.{ "iconutil", "-c", "icns" });
    iconutil.addDirectoryArg(iconset_dir);
    iconutil.addArg("-o");
    const app_icon = iconutil.addOutputFileArg("AppIcon.icns");

    const plist_files = b.addWriteFiles();
    const info_plist = plist_files.add("Info.plist", b.fmt(
        \\<?xml version="1.0" encoding="UTF-8"?>
        \\<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        \\<plist version="1.0">
        \\<dict>
        \\  <key>CFBundleDevelopmentRegion</key>
        \\  <string>en</string>
        \\  <key>CFBundleExecutable</key>
        \\  <string>Cairn</string>
        \\  <key>CFBundleIconFile</key>
        \\  <string>AppIcon</string>
        \\  <key>CFBundleIdentifier</key>
        \\  <string>com.cairn.desktop</string>
        \\  <key>CFBundleInfoDictionaryVersion</key>
        \\  <string>6.0</string>
        \\  <key>CFBundleName</key>
        \\  <string>Cairn</string>
        \\  <key>CFBundlePackageType</key>
        \\  <string>APPL</string>
        \\  <key>CFBundleShortVersionString</key>
        \\  <string>{s}</string>
        \\  <key>CFBundleVersion</key>
        \\  <string>{s}</string>
        \\  <key>LSMinimumSystemVersion</key>
        \\  <string>{s}</string>
        \\  <key>NSHighResolutionCapable</key>
        \\  <true/>
        \\  <key>NSAppTransportSecurity</key>
        \\  <dict>
        \\    <key>NSAllowsLocalNetworking</key>
        \\    <true/>
        \\  </dict>
        \\</dict>
        \\</plist>
        \\
    , .{ app_version, app_version, min_macos_version }));

    const bundle = b.addSystemCommand(&.{
        "sh",
        "-c",
        \\set -eu
        \\out="$1"; server="$2"; swift_exe="$3"; icon="$4"; plist="$5"
        \\rm -rf "$out"
        \\mkdir -p "$out/Contents/MacOS" "$out/Contents/Resources"
        \\cp "$server" "$out/Contents/MacOS/cairn-server"
        \\chmod +x "$out/Contents/MacOS/cairn-server"
        \\cp "$swift_exe" "$out/Contents/MacOS/Cairn"
        \\chmod +x "$out/Contents/MacOS/Cairn"
        \\cp "$icon" "$out/Contents/Resources/AppIcon.icns"
        \\cp "$plist" "$out/Contents/Info.plist"
        \\codesign --force --deep --sign - "$out" >/dev/null
        ,
        "--",
    });
    const app_dir = bundle.addOutputDirectoryArg("Cairn.app");
    bundle.addArtifactArg(exe);
    bundle.addFileArg(swift_exe);
    bundle.addFileArg(app_icon);
    bundle.addFileArg(info_plist);

    const install_app = b.addInstallDirectory(.{
        .source_dir = app_dir,
        .install_dir = .prefix,
        .install_subdir = "Cairn.app",
    });

    const app_step = b.step("app", "Bundle macOS Cairn.app");
    app_step.dependOn(&install_app.step);
    return &install_app.step;
}

fn prepareEmbeddedCli(b: *std.Build, name: []const u8, platform: []const u8, source: ?[]const u8) std.Build.LazyPath {
    const prepare = b.addSystemCommand(&.{"bash"});
    prepare.addFileArg(b.path("tools/prepare_embedded_cli.sh"));
    prepare.addArgs(&.{ name, platform });
    const output = prepare.addOutputFileArg(name);
    if (source) |path| prepare.addFileArg(.{ .cwd_relative = path }) else prepare.addArg("");
    if (std.mem.eql(u8, name, "neverest")) {
        prepare.addFileArg(b.path("tools/patches/neverest-pull-only.patch"));
        prepare.addFileArg(b.path("tools/build_neverest.sh"));
    }
    return output;
}
