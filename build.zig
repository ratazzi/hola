const std = @import("std");
const builtin = @import("builtin");
const Translator = @import("translate_c").Translator;

// Although this function looks imperative, it does not perform the build
// directly and instead it mutates the build graph (`b`) that will be then
// executed by an external runner. The functions in `std.Build` implement a DSL
// for defining build steps and express dependencies between them, allowing the
// build runner to parallelize the build automatically (and the cache system to
// know when a step doesn't need to be re-run).
pub fn build(b: *std.Build) !void {
    // Standard target options allow the person running `zig build` to choose
    // what target to build for. Here we do not override the defaults, which
    // means any target is allowed, and the default is native. Other options
    // for restricting supported target set are available.
    const target = b.standardTargetOptions(.{});
    // Standard optimization options allow the person running `zig build` to select
    // between Debug, ReleaseSafe, ReleaseFast, and ReleaseSmall. Here we do not
    // set a preferred release mode, allowing the user to decide how to optimize.
    const optimize = b.standardOptimizeOption(.{});
    // It's also possible to define more custom flags to toggle optional features
    // of this build script using `b.option()`. All defined flags (including
    // target and optimize options) will be listed when running `zig build --help`
    // in this directory.

    const strip = b.option(bool, "strip", "Strip debug info");

    // Determine which hola_deps package to use based on target platform
    const hola_deps_name = if (target.result.os.tag == .linux and target.result.cpu.arch == .aarch64)
        "hola_deps_linux_aarch64"
    else if (target.result.os.tag == .linux)
        "hola_deps_linux_x86_64"
    else
        "hola_deps_macos_arm64";

    // Allow overriding mruby path for CI/testing with system mruby
    const mruby_path_option = b.option([]const u8, "mruby_path", "Path to mruby installation (default: use bundled deps)");

    const hola_deps_dep = b.dependency(hola_deps_name, .{
        .target = target,
        .optimize = optimize,
    });
    const deps_path = hola_deps_dep.path(".");
    const final_mruby_path: std.Build.LazyPath = if (mruby_path_option) |p| .{ .cwd_relative = p } else deps_path.path(b, "mruby");
    const final_libgit2_path = deps_path;

    const clap_dep = b.dependency("clap", .{
        .target = target,
        .optimize = optimize,
    });
    const vaxis_dep = b.dependency("vaxis", .{
        .target = target,
        .optimize = optimize,
    });
    const toml_dep = b.dependency("toml", .{
        .target = target,
        .optimize = optimize,
    });
    const zeit_dep = b.dependency("zeit", .{
        .target = target,
        .optimize = optimize,
    });

    // Generate executable name with architecture
    // Format: hola-{os}-{arch} (e.g., hola-macos-aarch64, hola-linux-x86_64)
    const exe_name = b.fmt("hola-{s}-{s}", .{
        @tagName(target.result.os.tag),
        @tagName(target.result.cpu.arch),
    });

    // Create build options for version info
    const options = b.addOptions();

    // Add nightly build option
    const is_nightly = b.option(bool, "nightly", "Build as nightly version") orelse false;
    options.addOption(bool, "is_nightly", is_nightly);

    const version: []const u8 = @import("build.zig.zon").version;
    options.addOption([]const u8, "version", version);

    // Get git commit hash
    const git_commit = blk: {
        const result = b.run(&.{ "git", "rev-parse", "--short=7", "HEAD" });
        const commit = std.mem.trim(u8, result, &std.ascii.whitespace);
        if (commit.len == 0) break :blk "unknown";
        break :blk b.dupe(commit);
    };
    options.addOption([]const u8, "git_commit", git_commit);

    // Define the main executable
    const exe = b.addExecutable(.{
        .name = exe_name,
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            // List of external dependencies available for import
            .imports = &.{
                .{ .name = "clap", .module = clap_dep.module("clap") },
                .{ .name = "vaxis", .module = vaxis_dep.module("vaxis") },
                .{ .name = "toml", .module = toml_dep.module("toml") },
                .{ .name = "zeit", .module = zeit_dep.module("zeit") },
                .{ .name = "build_options", .module = options.createModule() },
            },
        }),
    });

    if (strip) |s| {
        exe.root_module.strip = s;
    }

    // Add mruby header file path
    exe.root_module.addIncludePath(final_mruby_path.path(b, "include"));

    // Link mruby static library directly (no need to add library path since we specify full path)
    exe.root_module.addObjectFile(final_mruby_path.path(b, "lib/libmruby.a"));
    exe.root_module.link_libc = true;

    // For Linux cross-compilation, provide linker symbols that mruby expects
    if (target.result.os.tag == .linux) {
        exe.root_module.addAssemblyFile(b.path("src/linux_linker_shims.s"));
        // aarch64-gnu only: provide sigsetjmp symbol for OpenSSL armcap.c
        // musl provides sigsetjmp natively, so only needed for gnu
        if (target.result.cpu.arch == .aarch64 and target.result.abi == .gnu) {
            exe.root_module.addAssemblyFile(b.path("src/linux_aarch64_shims.S"));
        }
    }

    // Zig's bundled musl routes malloc through SmpAllocator, whose per-CPU free
    // lists are not rebalanced: blocks allocated on a worker thread and freed on
    // the main thread can pile up unused, inflating a long-running agent's RSS.
    if (target.result.isMuslLibC()) {
        if (b.lazyDependency("mimalloc", .{})) |mimalloc| addMimalloc(exe.root_module, mimalloc);
    }

    // Platform-specific configuration
    if (target.result.os.tag == .macos) {
        // macOS: Link Foundation framework for AppleScript support
        exe.root_module.linkFramework("Foundation", .{});
        // Add Objective-C bridge file for runtime calls
        // Note: .m files are compiled as Objective-C
        exe.root_module.addCSourceFile(.{ .file = b.path("src/applescript_bridge.m"), .flags = &.{"-fobjc-arc"} });
        // Add CFPreferences C wrapper
        exe.root_module.addCSourceFile(.{ .file = b.path("src/cfprefs_wrapper.c"), .flags = &.{} });
    }

    // Add mruby helpers for array handling
    exe.root_module.addCSourceFile(.{ .file = b.path("src/mruby_helpers.c"), .flags = &.{} });
    const macos_sdk_path: ?[]const u8 = if (target.result.os.tag == .macos)
        std.mem.trim(u8, b.run(&.{ "xcrun", "--show-sdk-path" }), &std.ascii.whitespace)
    else
        null;
    configureLibGit2(exe, b, final_libgit2_path, macos_sdk_path);
    addTranslatedCModules(b, exe.root_module, target, optimize, final_libgit2_path, macos_sdk_path);

    // This declares intent for the executable to be installed into the
    // install prefix when running `zig build` (i.e. when executing the default
    // step). By default the install prefix is `zig-out/` but can be overridden
    // by passing `--prefix` or `-p`.
    b.installArtifact(exe);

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

    const bench_module = b.createModule(.{});
    bench_module.init(b, .{ .existing = exe.root_module });
    bench_module.root_source_file = b.path("src/bench.zig");
    const probe = b.addExecutable(.{ .name = "hola-bench", .root_module = bench_module });
    const bench = b.addSystemCommand(&.{"python3"});
    bench.addFileArg(b.path("bench/run.py"));
    bench.addArtifactArg(exe);
    bench.addArtifactArg(probe);
    bench.addArgs(&.{ git_commit, @import("builtin").zig_version_string, @tagName(optimize) });
    bench.addPassthruArgs();
    bench.has_side_effects = true;
    b.step("bench", "Measure local CLI and provision performance").dependOn(&bench.step);

    // Create test executable for the main executable's root module
    // Note: exe_tests shares exe.root_module, which already has libgit2
    // configured at the module level - no second configureLibGit2 call needed.
    const exe_tests = b.addTest(.{
        .root_module = exe.root_module,
    });

    // Run step for the test executable
    const run_exe_tests = b.addRunArtifact(exe_tests);

    // Top level step for running all tests
    const test_step = b.step("test", "Run tests");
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

/// Override the libc allocation functions with mimalloc. Zig exports its own
/// as weak symbols, so these strong definitions win for both C and Zig code.
fn addMimalloc(mod: *std.Build.Module, mimalloc: *std.Build.Dependency) void {
    mod.addIncludePath(mimalloc.path("include"));
    mod.addCSourceFile(.{
        .file = mimalloc.path("src/static.c"),
        .flags = &.{
            "-DMI_MALLOC_OVERRIDE=1",
            "-DMI_LIBC_MUSL=1",
            "-DNDEBUG",
            "-Wno-date-time",
            "-fno-sanitize=undefined",
        },
    });
}

fn configureLibGit2(step: *std.Build.Step.Compile, b: *std.Build, libgit2_path: std.Build.LazyPath, macos_sdk_path: ?[]const u8) void {
    const mod = step.root_module;
    // All platforms use hola_deps package with unified structure
    mod.addIncludePath(libgit2_path.path(b, "include"));

    // Add libgit2 and libcurl
    mod.addObjectFile(libgit2_path.path(b, "lib/libgit2.a"));
    mod.addObjectFile(libgit2_path.path(b, "lib/libcurl.a"));

    // Shared dependencies (needed by both libgit2 and libcurl)
    mod.addObjectFile(libgit2_path.path(b, "lib/libssl.a"));
    mod.addObjectFile(libgit2_path.path(b, "lib/libcrypto.a"));
    mod.addObjectFile(libgit2_path.path(b, "lib/libssh2.a"));
    mod.addObjectFile(libgit2_path.path(b, "lib/libz.a"));
    mod.addObjectFile(libgit2_path.path(b, "lib/libpcre2-8.a"));
    mod.addObjectFile(libgit2_path.path(b, "lib/libpcre2-posix.a"));
    mod.addObjectFile(libgit2_path.path(b, "lib/libhttp_parser.a"));

    // curl-specific dependencies
    mod.addObjectFile(libgit2_path.path(b, "lib/libnghttp2.a"));
    mod.addObjectFile(libgit2_path.path(b, "lib/libnghttp3.a"));
    mod.addObjectFile(libgit2_path.path(b, "lib/libbrotlicommon.a"));
    mod.addObjectFile(libgit2_path.path(b, "lib/libbrotlidec.a"));
    mod.addObjectFile(libgit2_path.path(b, "lib/libbrotlienc.a"));
    mod.addObjectFile(libgit2_path.path(b, "lib/libzstd.a"));
    mod.addObjectFile(libgit2_path.path(b, "lib/libcares.a"));
    mod.addObjectFile(libgit2_path.path(b, "lib/libidn2.a"));
    mod.addObjectFile(libgit2_path.path(b, "lib/libpsl.a"));
    mod.addObjectFile(libgit2_path.path(b, "lib/libunistring.a"));

    // Platform-specific system libraries
    if (macos_sdk_path) |sdk_path| {
        // On macOS, link system frameworks

        mod.addSystemIncludePath(.{ .cwd_relative = b.fmt("{s}/usr/include", .{sdk_path}) });
        mod.addLibraryPath(.{ .cwd_relative = b.fmt("{s}/usr/lib", .{sdk_path}) });
        mod.addFrameworkPath(.{ .cwd_relative = b.fmt("{s}/System/Library/Frameworks", .{sdk_path}) });

        mod.linkSystemLibrary("iconv", .{});
        mod.linkFramework("CoreFoundation", .{});
        mod.linkFramework("Security", .{});
    }
}

/// Translate the headers under src/c/ into Zig modules (the replacement for
/// @cImport), importable by name, e.g. `@import("c_posix")`.
fn addTranslatedCModules(
    b: *std.Build,
    mod: *std.Build.Module,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    deps_path: std.Build.LazyPath,
    macos_sdk_path: ?[]const u8,
) void {
    const CHeader = struct { name: []const u8, path: []const u8, macos_only: bool = false };
    const headers = [_]CHeader{
        .{ .name = "c_posix", .path = "src/c/posix.h" },
        .{ .name = "c_libgit2", .path = "src/c/libgit2.h" },
        .{ .name = "c_libssh2", .path = "src/c/libssh2.h" },
        .{ .name = "c_pcre2", .path = "src/c/pcre2.h" },
        .{ .name = "c_objc", .path = "src/c/objc.h", .macos_only = true },
        .{ .name = "c_corefoundation", .path = "src/c/corefoundation.h", .macos_only = true },
    };

    const is_macos = target.result.os.tag == .macos;

    const translate_c_dep = b.dependency("translate_c", .{});
    for (headers) |header| {
        if (header.macos_only and !is_macos) continue;
        const translator: Translator = .init(translate_c_dep, .{
            .c_source_file = b.path(header.path),
            .target = target,
            .optimize = optimize,
        });
        translator.addIncludePath(deps_path.path(b, "include"));
        if (macos_sdk_path) |sdk| {
            translator.addSystemIncludePath(.{ .cwd_relative = b.fmt("{s}/usr/include", .{sdk}) });
            translator.addSystemFrameworkPath(.{ .cwd_relative = b.fmt("{s}/System/Library/Frameworks", .{sdk}) });
        }
        mod.addImport(header.name, translator.mod);
    }
}
