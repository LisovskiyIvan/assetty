const std = @import("std");

/// Files under app/web/dist served to the app's webview, relative to `dist`.
/// Built automatically by `ensureFrontend` when missing or stale.
pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    // The desktop app shell: nanoui is cross-platform (AppKit/WebKit on
    // macOS, GTK + WebKitGTK via runtime dlopen on Linux, Win32 + WebView2
    // pages on Windows), so `-Dapp` defaults to true everywhere. `-Dapp=false`
    // builds the CLI alone. Nothing extra to link on Linux: both GTK and
    // WebKitGTK are dlopened at runtime, never linked at build time.
    const is_mac = target.result.os.tag == .macos;
    const want_app = b.option(bool, "app", "Build the desktop app shell alongside the CLI") orelse true;
    const skip_frontend_build = b.option(bool, "skip-frontend-build", "Use the existing app/web/dist as-is: do not install frontend deps or rebuild the frontend") orelse false;
    // Plain `zig build` ships a fast binary; `-Doptimize=Debug` stays available.
    // Default .fast: measured ~25% faster optimize pipeline vs .safe on
    // DamagedHelmet/BoomBox (mobile preset), bit-identical outputs, 79/79 core
    // tests pass. Trade-off: ReleaseFast disables runtime safety (OOB/overflow
    // checks) — malformed inputs may crash instead of erroring cleanly.
    const optimize = b.option(std.builtin.Optimize, "optimize", "Prioritize performance, safety, or binary size") orelse .fast;
    // Release binaries ship stripped: no DWARF, smaller download, panic traces
    // in optimized code are near-useless anyway. `-Dstrip=false` keeps debug
    // info for profiling release builds.
    const strip = b.option(bool, "strip", "Strip debug info from the binary") orelse (optimize != .debug);

    // One-command build: always rebuild app/web/dist before distAssets() embeds it.
    // A frontend failure does not panic out of configuration: it wires a
    // failing step so Zig reports the message through the normal build flow.
    if (want_app and !skip_frontend_build) {
        // ensureFrontend is a configure-time subprocess: when nothing the
        // configuration depends on changed, the build runner replays the
        // cached configuration and build() never runs, so editing frontend
        // sources would silently embed a stale dist. Registering the
        // sources as configure dependencies forces a reconfigure (and thus
        // a frontend rebuild) exactly when they change.
        dependOnFrontendSources(b);
    }
    if (want_app) {
        ensureFrontend(b, skip_frontend_build) catch |err| {
            const fail_step = std.Build.Step.Fail.create(
                b,
                b.fmt("assetty: frontend build failed ({s}); run `bun install && bun run build` in app/web", .{@errorName(err)}),
            );
            b.getInstallStep().dependOn(&fail_step.step);
        };
    }

    const dist_mod = distAssets(b) catch |err| {
        const fail_step = std.Build.Step.Fail.create(
            b,
            b.fmt("assetty: cannot embed app/web/dist ({s})", .{@errorName(err)}),
        );
        b.getInstallStep().dependOn(&fail_step.step);
        return;
    };

    const cgltf_mod = b.addTranslateC(.{
        .root_source_file = b.path("vendor/cgltf/cgltf.h"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    }).createModule();

    const meshopt_mod = b.addTranslateC(.{
        .root_source_file = b.path("vendor/meshoptimizer/meshoptimizer.h"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    }).createModule();

    const basisu_mod = b.addTranslateC(.{
        .root_source_file = b.path("vendor/basisu/basisu_wrapper.h"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    }).createModule();

    const core_mod = b.createModule(.{
        .root_source_file = b.path("core/src/root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .link_libcpp = true,
        .imports = &.{
            .{ .name = "cgltf", .module = cgltf_mod },
            .{ .name = "meshopt", .module = meshopt_mod },
            .{ .name = "basisu_c", .module = basisu_mod },
        },
    });
    core_mod.addCSourceFiles(.{
        .root = b.path("vendor"),
        .files = &.{
            "cgltf/cgltf_impl.c",
            "stb/stb_impl.c",
            "basisu/zstd/zstd.c",
        },
        .flags = &.{ "-O3", "-DNDEBUG" },
    });
    // libwebp v1.6.0 decoder-only (see vendor/webp/README.md): WebP becomes a
    // decodable input image. Runtime-dispatched SIMD files are per-arch.
    const webp_arch = target.result.cpu.arch;
    // lossless.c dispatches SIMD init in the common translation unit: AVX2 is
    // nested under WEBP_HAVE_SSE41 under WEBP_HAVE_SSE2. Without these macros
    // the per-arch units compile but are never reached. On x86_64 __SSE2__ is
    // implicit; SSE4.1/AVX2 must be declared explicitly. Never define them on
    // other arches (their init functions are not compiled there).
    const webp_common_flags: []const []const u8 = if (webp_arch == .x86_64)
        &.{ "-O3", "-DNDEBUG", "-w", "-DWEBP_HAVE_SSE2=1", "-DWEBP_HAVE_SSE41=1", "-DWEBP_HAVE_AVX2=1" }
    else
        &.{ "-O3", "-DNDEBUG", "-w" };
    core_mod.addIncludePath(b.path("vendor/webp"));
    core_mod.addCSourceFiles(.{
        .root = b.path("vendor/webp"),
        .files = &.{
            "webp_impl.c",
            "src/dec/alpha_dec.c",
            "src/dec/buffer_dec.c",
            "src/dec/frame_dec.c",
            "src/dec/idec_dec.c",
            "src/dec/io_dec.c",
            "src/dec/quant_dec.c",
            "src/dec/tree_dec.c",
            "src/dec/vp8_dec.c",
            "src/dec/vp8l_dec.c",
            "src/dec/webp_dec.c",
            "src/dsp/alpha_processing.c",
            "src/dsp/cpu.c",
            "src/dsp/dec.c",
            "src/dsp/dec_clip_tables.c",
            "src/dsp/filters.c",
            "src/dsp/lossless.c",
            "src/dsp/rescaler.c",
            "src/dsp/upsampling.c",
            "src/dsp/yuv.c",
            "src/utils/bit_reader_utils.c",
            "src/utils/color_cache_utils.c",
            "src/utils/filters_utils.c",
            "src/utils/huffman_utils.c",
            "src/utils/palette.c",
            "src/utils/quant_levels_dec_utils.c",
            "src/utils/rescaler_utils.c",
            "src/utils/random_utils.c",
            "src/utils/thread_utils.c",
            "src/utils/utils.c",
        },
        .flags = webp_common_flags,
    });
    if (webp_arch == .x86_64) {
        core_mod.addCSourceFiles(.{
            .root = b.path("vendor/webp"),
            .files = &.{
                "src/dsp/alpha_processing_sse2.c",
                "src/dsp/dec_sse2.c",
                "src/dsp/filters_sse2.c",
                "src/dsp/lossless_sse2.c",
                "src/dsp/rescaler_sse2.c",
                "src/dsp/upsampling_sse2.c",
                "src/dsp/yuv_sse2.c",
            },
            .flags = &.{ "-O3", "-DNDEBUG", "-w", "-msse2" },
        });
        core_mod.addCSourceFiles(.{
            .root = b.path("vendor/webp"),
            .files = &.{
                "src/dsp/alpha_processing_sse41.c",
                "src/dsp/dec_sse41.c",
                "src/dsp/lossless_sse41.c",
                "src/dsp/upsampling_sse41.c",
                "src/dsp/yuv_sse41.c",
            },
            .flags = &.{ "-O3", "-DNDEBUG", "-w", "-msse4.1" },
        });
        core_mod.addCSourceFiles(.{
            .root = b.path("vendor/webp"),
            .files = &.{
                "src/dsp/lossless_avx2.c",
            },
            .flags = &.{ "-O3", "-DNDEBUG", "-w", "-mavx2" },
        });
    } else if (webp_arch == .aarch64) {
        core_mod.addCSourceFiles(.{
            .root = b.path("vendor/webp"),
            .files = &.{
                "src/dsp/alpha_processing_neon.c",
                "src/dsp/dec_neon.c",
                "src/dsp/filters_neon.c",
                "src/dsp/lossless_neon.c",
                "src/dsp/rescaler_neon.c",
                "src/dsp/upsampling_neon.c",
                "src/dsp/yuv_neon.c",
            },
            .flags = &.{ "-O3", "-DNDEBUG", "-w" },
        });
    }
    // OpenCL is a macOS-only acceleration path (and never enabled at runtime:
    // the wrapper passes use_opencl=false). Everywhere else basisu falls
    // back to CPU (basisu_opencl.cpp compiles to stubs when the define is 0).
    const basisu_opencl_define: []const u8 = if (is_mac) "-DBASISU_SUPPORT_OPENCL=1" else "-DBASISU_SUPPORT_OPENCL=0";
    core_mod.addCSourceFiles(.{
        .root = b.path("vendor"),
        .files = &.{
            "meshoptimizer/quantization.cpp",
            "meshoptimizer/simplifier.cpp",
            "meshoptimizer/allocator.cpp",
            "meshoptimizer/indexcodec.cpp",
            "meshoptimizer/vertexcodec.cpp",
            "meshoptimizer/vertexfilter.cpp",
            // basis_universal v2_50: encoder (ETC1S + UASTC + KTX2) and transcoder
            "basisu/transcoder/basisu_transcoder.cpp",
            "basisu/encoder/3rdparty/android_astc_decomp.cpp",
            "basisu/encoder/basisu_astc_hdr_6x6_enc.cpp",
            "basisu/encoder/basisu_astc_hdr_common.cpp",
            "basisu/encoder/basisu_astc_ldr_common.cpp",
            "basisu/encoder/basisu_astc_ldr_encode.cpp",
            "basisu/encoder/basisu_astc_ldr_fencode.cpp",
            "basisu/encoder/basisu_backend.cpp",
            "basisu/encoder/basisu_basis_file.cpp",
            "basisu/encoder/basisu_bc15_spmd.cpp",
            "basisu/encoder/basisu_bc15_spmd_sse.cpp",
            "basisu/encoder/basisu_bc7enc.cpp",
            "basisu/encoder/basisu_bc7e_scalar.cpp",
            "basisu/encoder/basisu_comp.cpp",
            "basisu/encoder/basisu_dds_export.cpp",
            "basisu/encoder/basisu_enc.cpp",
            "basisu/encoder/basisu_etc.cpp",
            "basisu/encoder/basisu_frontend.cpp",
            "basisu/encoder/basisu_gpu_texture.cpp",
            "basisu/encoder/basisu_kernels_sse.cpp",
            "basisu/encoder/basisu_opencl.cpp",
            "basisu/encoder/basisu_pvrtc1_4.cpp",
            "basisu/encoder/basisu_resample_filters.cpp",
            "basisu/encoder/basisu_resampler.cpp",
            "basisu/encoder/basisu_ssim.cpp",
            "basisu/encoder/basisu_tinyexr.cpp",
            "basisu/encoder/basisu_uastc_enc.cpp",
            "basisu/encoder/basisu_uastc_hdr_4x4_enc.cpp",
            "basisu/encoder/basisu_xbc7_encode.cpp",
            "basisu/encoder/jpgd.cpp",
            "basisu/encoder/pvpngreader.cpp",
            "basisu/basisu_wrapper.cpp",
        },
        .flags = &.{ "-O3", "-DNDEBUG", "-w", "-std=c++17", "-fno-strict-aliasing", "-DBASISD_SUPPORT_KTX2=1", "-DBASISD_SUPPORT_KTX2_ZSTD=1", "-DBASISU_SUPPORT_ASTCENC=0", "-DBASISU_DISABLE_ANDROID_ASTC_DECOMP=0", basisu_opencl_define },
    });
    if (is_mac) {
        core_mod.linkFramework("OpenCL", .{});
    }

    // Release identity baked into the binary: `zig build -Dversion=0.2.0
    // -Drepo=owner/name`. The release workflow passes both; local builds get
    // dev defaults. Consumed by `assetty --version` and the app's
    // updater bindings (appInfo/updateCheck/updateApply), which expect release
    // assets named per `app/src/update.zig`.
    const version = b.option([]const u8, "version", "Semver of this build (no leading v)") orelse "0.5.0";
    const repo = b.option([]const u8, "repo", "GitHub repo as owner/name (release feed)") orelse "LisovskiyIvan/assetty";

    // `config.has_app` is comptime-known, so a `-Dapp=false` CLI-only build
    // prunes the app branch in main.zig entirely (nanoui is never referenced).
    const config_src = b.addWriteFiles().add("config.zig", b.fmt(
        \\pub const has_app: bool = {s};
        \\pub const version: []const u8 = "{s}";
        \\pub const repo: []const u8 = "{s}";
        \\
    , .{ if (want_app) "true" else "false", version, repo }));
    const config_mod = b.createModule(.{ .root_source_file = config_src });

    const exe_imports: []const std.Build.Module.Import = if (want_app) &.{
        .{ .name = "core", .module = core_mod },
        .{ .name = "config", .module = config_mod },
        .{ .name = "nanoui", .module = b.dependency("nanoui", .{
            .target = target,
            .optimize = optimize,
        }).module("nanoui") },
        .{ .name = "dist_assets", .module = dist_mod },
    } else &.{
        .{ .name = "core", .module = core_mod },
        .{ .name = "config", .module = config_mod },
    };

    const exe = b.addExecutable(.{
        .name = "assetty",
        .root_module = b.createModule(.{
            .root_source_file = b.path("main.zig"),
            .target = target,
            .optimize = optimize,
            .strip = strip,
            .imports = exe_imports,
        }),
    });
    b.installArtifact(exe);
    // The Windows backend calls kernel32/user32/gdi32/comdlg32/shell32/ole32
    // directly (nanoui links nothing itself); Zig links the first three by
    // default, the rest are added here.
    if (target.result.os.tag == .windows) {
        for ([_][]const u8{ "comdlg32", "shell32", "ole32" }) |lib| {
            exe.root_module.linkSystemLibrary(lib, .{});
        }
        // The app never creates a console; CLI calls retain inherited streams
        // and attach the parent's console only when one is available.
        if (want_app) {
            exe.subsystem = .windows;
            exe.root_module.addWin32ResourceFile(.{
                .file = b.path("app/resources/assetty.rc"),
                .include_paths = &.{b.path("app/resources")},
            });
        }
    }

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    const run_step = b.step("run", "Run assetty (no args = desktop app)");
    run_step.dependOn(&run_cmd.step);

    const unit_tests = b.addTest(.{ .root_module = core_mod });
    const run_tests = b.addRunArtifact(unit_tests);
    const test_step = b.step("test", "Run tests");
    test_step.dependOn(&run_tests.step);

    // ---- release-key helper ------------------------------------------------
    // `zig build update-keygen` prints a new Ed25519 key pair for the update
    // feed; `zig build sign-manifest -- <file>` signs a manifest with the
    // seed from ASSETTY_UPDATE_SEED. The tool is separate from the shipped
    // binary: the private seed never reaches a release.
    {
        // The key helper is its own tiny module: the tool must not drag in
        // the whole core (and its C dependencies) just to sign a manifest.
        const key_mod = b.createModule(.{
            .root_source_file = b.path("core/src/update_key.zig"),
            .target = target,
            .optimize = optimize,
        });
        const key_tool = b.addExecutable(.{
            .name = "assetty-release-key",
            .root_module = b.createModule(.{
                .root_source_file = b.path("tools/release_key.zig"),
                .target = target,
                .optimize = optimize,
                .imports = &.{.{ .name = "update_key", .module = key_mod }},
            }),
        });

        const keygen_run = b.addRunArtifact(key_tool);
        keygen_run.addArg("keygen");
        const keygen_step = b.step("update-keygen", "Print a new update-feed key pair");
        keygen_step.dependOn(&keygen_run.step);

        const sign_run = b.addRunArtifact(key_tool);
        sign_run.addArg("sign");
        sign_run.addPassthruArgs();
        const sign_step = b.step("sign-manifest", "Sign a release manifest (ASSETTY_UPDATE_SEED)");
        sign_step.dependOn(&sign_run.step);
    }

    // ---- desktop app tests -------------------------------------------------
    // Backend impls are platform-independent (the page/IPC glue works wherever
    // nanoui has a webview — macOS, Windows, Linux); they run wherever the
    // host can execute them.
    {
        const app_tests = b.addTest(.{ .root_module = b.createModule(.{
            .root_source_file = b.path("app/src/tests.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "core", .module = core_mod },
                .{ .name = "config", .module = config_mod },
                .{ .name = "nanoui", .module = b.dependency("nanoui", .{
                    .target = target,
                    .optimize = optimize,
                }).module("nanoui") },
                .{ .name = "dist_assets", .module = dist_mod },
            },
        }) });
        test_step.dependOn(&b.addRunArtifact(app_tests).step);
    }
}

/// Registers every frontend source Vite reads (app/web/src/**, public/**,
/// index.html, vite.config.ts, package.json, bun.lock) as a configure
/// dependency, so any content change — or a file created, deleted, or
/// renamed in any watched directory — invalidates the cached configuration
/// and the next `zig build` re-runs build(), including ensureFrontend.
/// Unchanged sources cost one content hash per file in the build runner.
fn dependOnFrontendSources(b: *std.Build) void {
    const web_rel = "app/web";
    for ([_][]const u8{ "index.html", "vite.config.ts", "package.json", "bun.lock" }) |name| {
        b.dependOnFileContents(b.path(b.fmt("{s}/{s}", .{ web_rel, name })));
    }
    dependOnFrontendTree(b, web_rel ++ "/src");
    dependOnFrontendTree(b, web_rel ++ "/public");
}

fn dependOnFrontendTree(b: *std.Build, root_rel: []const u8) void {
    // Not recursive in the build runner, so every directory gets its own
    // registration: creating a directory is caught by its parent, creating
    // a file inside it by this directory's own registration.
    b.dependOnDirectoryContents(b.path(root_rel));
    const io = b.graph.io;
    const gpa = b.allocator;
    const dir = std.Io.Dir.cwd().openDir(io, root_rel, .{ .iterate = true }) catch return;
    defer dir.close(io);
    var walker = dir.walk(gpa) catch return;
    defer walker.deinit();
    while (walker.next(io) catch null) |entry| {
        // Forward slashes everywhere, as in distAssets: on a Windows host
        // the walker yields backslash-separated paths.
        const rel = gpa.dupe(u8, entry.path) catch continue;
        for (rel) |*ch| {
            if (ch.* == '\\') ch.* = '/';
        }
        const full = b.fmt("{s}/{s}", .{ root_rel, rel });
        switch (entry.kind) {
            .directory => b.dependOnDirectoryContents(b.path(full)),
            .file => b.dependOnFileContents(b.path(full)),
            else => {},
        }
    }
}

/// Runs `bun run build` in app/web whenever the configuration is (re)built
/// — i.e. on a cache miss, which dependOnFrontendSources forces when any
/// frontend source changed — so `zig build` can never embed a stale
/// webview UI. When
/// `node_modules/vite` is missing (fresh checkout/CI), the toolchain's
/// install command runs first. npm is tried as a fallback. With a dist
/// already present but no JS runtime, the existing dist is embedded with a
/// warning; a missing dist or a failed build returns
/// `error.FrontendBuildFailed` (the caller surfaces it as a failing build step)
/// after printing the collected child output. `skip_frontend_build` (CI,
/// where the frontend job already built the dist) skips install and build
/// entirely and fails when no dist was provided.
fn ensureFrontend(b: *std.Build, skip_frontend_build: bool) !void {
    const io = b.graph.io;
    const gpa = b.allocator;
    const web_rel = "app/web";

    // Only used to decide whether the no-runtime warning is safe: an existing
    // dist can still be embedded, a missing one cannot.
    const dist_mtime: ?i128 = blk: {
        const st = std.Io.Dir.cwd().statFile(io, web_rel ++ "/dist/index.html", .{}) catch break :blk null;
        break :blk st.mtime.nanoseconds;
    };

    if (skip_frontend_build) {
        if (dist_mtime == null) {
            std.debug.print("assetty: -Dskip-frontend-build=true but app/web/dist/index.html is missing — provide a prebuilt dist (e.g. the CI frontend artifact) or omit the flag to build the frontend\n", .{});
            return error.FrontendBuildFailed;
        }
        std.debug.print("assetty: -Dskip-frontend-build=true — using existing app/web/dist\n", .{});
        return;
    }

    std.debug.print("assetty: building app/web frontend ...\n", .{});
    const Toolchain = struct { build: []const []const u8, install: []const []const u8 };
    const toolchains = [_]Toolchain{
        .{ .build = &.{ "bun", "run", "build" }, .install = &.{ "bun", "install" } },
        // `--no-package-lock`: never create/update package-lock.json noise.
        .{ .build = &.{ "npm", "run", "build" }, .install = &.{ "npm", "install", "--no-package-lock" } },
    };
    var result: ?std.process.RunResult = null;
    for (toolchains) |toolchain| {
        // Fresh checkout/CI has no node_modules: install with this
        // toolchain before building. A failed install skips to the next
        // toolchain instead of building with deps missing.
        const vite_installed: bool = blk: {
            _ = std.Io.Dir.cwd().statFile(io, web_rel ++ "/node_modules/vite", .{}) catch break :blk false;
            break :blk true;
        };
        if (!vite_installed) {
            std.debug.print("assetty: app/web/node_modules/vite missing — installing frontend dependencies ...\n", .{});
            const install_res = std.process.run(gpa, io, .{ .argv = toolchain.install, .cwd = .{ .path = web_rel } }) catch continue;
            if (install_res.term != .exited or install_res.term.exited != 0) {
                std.debug.print("{s}{s}", .{ install_res.stdout, install_res.stderr });
                continue;
            }
        }
        result = std.process.run(gpa, io, .{ .argv = toolchain.build, .cwd = .{ .path = web_rel } }) catch continue;
        break;
    }

    if (result) |res| {
        if (res.term != .exited or res.term.exited != 0) {
            std.debug.print("{s}{s}", .{ res.stdout, res.stderr });
            return error.FrontendBuildFailed;
        }
    } else if (dist_mtime != null) {
        std.debug.print("assetty: bun/npm not found — embedding possibly stale app/web/dist\n", .{});
    } else {
        std.debug.print("assetty: app/web/dist missing and neither bun nor npm found — install bun (https://bun.sh) and run `bun install && bun run build` in app/web\n", .{});
        return error.FrontendBuildFailed;
    }
}

/// Builds the `dist_assets` module from app/web/dist.
///
/// The module is generated: every file is copied into the module's directory
/// and `@embedFile`d there (Zig only embeds files inside a module's own path),
/// so the binary is self-contained and Vite's hashed names are picked up
/// automatically. app/src/assets.zig turns `entries` into nanoui assets.
fn distAssets(b: *std.Build) !*std.Build.Module {
    const dist_rel = "app/web/dist";
    const io = b.graph.io;
    // Build allocator: everything duped below lives for the whole build, so
    // no per-entry free is needed (and none is possible after return).
    const gpa = b.allocator;

    const Entry = struct { url: []const u8, rel: []const u8 };
    var entries: std.ArrayList(Entry) = .empty;
    // Reconfigure when Vite adds/removes/renames files, so no stale names.
    b.dependOnDirectoryContents(b.path(dist_rel));

    if (std.Io.Dir.cwd().openDir(io, dist_rel, .{ .iterate = true })) |dir_| {
        var dir = dir_;
        defer dir.close(io);
        var walker = try dir.walk(gpa);
        defer walker.deinit();
        while (walker.next(io) catch null) |entry| {
            if (entry.kind == .directory) {
                b.dependOnDirectoryContents(b.path(b.fmt("{s}/{s}", .{ dist_rel, entry.path })));
                continue;
            }
            if (entry.kind != .file) continue;
            // Forward slashes everywhere: on a Windows host the walker yields
            // `assets\name.js`, and `\a` is an invalid escape in the generated
            // Zig string literals.
            const rel = try gpa.dupe(u8, entry.path);
            for (rel) |*ch| {
                if (ch.* == '\\') ch.* = '/';
            }
            try entries.append(gpa, .{
                .url = b.fmt("/{s}", .{rel}),
                .rel = rel,
            });
        }
    } else |_| {}

    std.mem.sort(Entry, entries.items, {}, struct {
        fn lt(_: void, x: Entry, y: Entry) bool {
            return std.mem.lessThan(u8, x.url, y.url);
        }
    }.lt);

    const wf = b.addWriteFiles();
    var aw: std.Io.Writer.Allocating = .init(gpa);
    const w = &aw.writer;
    try w.writeAll("pub const Entry = struct { url: []const u8, data: []const u8 };\n");
    try w.writeAll("pub const entries = [_]Entry{\n");
    for (entries.items) |e| {
        if (std.mem.eql(u8, e.url, "/index.html")) {
            const raw = try std.Io.Dir.cwd().readFileAlloc(io, b.fmt("{s}/{s}", .{ dist_rel, e.rel }), gpa, .limited(64 * 1024 * 1024));
            _ = wf.add(e.rel, try patchIndex(gpa, raw));
        } else {
            // Copy next to the generated source so @embedFile stays in-package.
            _ = wf.addCopyFile(b.path(b.fmt("{s}/{s}", .{ dist_rel, e.rel })), e.rel);
        }
        try w.print("    .{{ .url = \"{s}\", .data = @embedFile(\"{s}\") }},\n", .{ e.url, e.rel });
    }
    try w.writeAll("};\n");

    return b.createModule(.{ .root_source_file = wf.add("assets.zig", aw.written()) });
}

/// The webview only exposes nanoui's `window.nanoui.call/on`. The frontend
/// probes for a host object with callable methods (or `invoke`), so inject the
/// thinnest adapter before any page script runs. Drop this once the frontend
/// speaks `window.nanoui.call` directly.
const host_shim =
    \\<script>
    \\(function () {
    \\  var n = window.nanoui;
    \\  if (!n || typeof n.call !== "function" || window.assetty) return;
    \\  var on = function (name, fn) { return n.on(name, fn); };
    \\  window.assetty = new Proxy({ on: on, subscribe: on, addEventListener: on }, {
    \\    get: function (t, k) {
    \\      if (k in t) return t[k];
    \\      if (typeof k !== "string" || k === "then" || k === "toJSON") return undefined;
    \\      return function () { return n.call("Backend." + k, ...arguments); };
    \\    },
    \\    has: function () { return true; }
    \\  });
    \\})();
    \\</script>
    \\
;

fn patchIndex(gpa: std.mem.Allocator, html: []const u8) ![]const u8 {
    // Right after <head> so the shim exists before the app's module script.
    const at = if (std.mem.indexOf(u8, html, "<head>")) |i|
        i + "<head>".len
    else if (std.mem.indexOf(u8, html, "<head ")) |i|
        (std.mem.indexOfScalarPos(u8, html, i, '>') orelse i) + 1
    else if (std.mem.indexOf(u8, html, "<script")) |i|
        i
    else
        return html;

    var aw: std.Io.Writer.Allocating = .init(gpa);
    try aw.writer.writeAll(html[0..at]);
    try aw.writer.writeAll(host_shim);
    try aw.writer.writeAll(html[at..]);
    return aw.written();
}
