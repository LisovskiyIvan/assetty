const std = @import("std");
const builtin = @import("builtin");
const core = @import("core");
const config = @import("config");

const usage =
    \\assetty — glTF/GLB asset toolkit
    \\
    \\Usage:
    \\  assetty                    (no args) — open the desktop app
    \\  assetty app | --app        — open the desktop app
    \\  assetty info <file.glb|gltf> [--json]
    \\  assetty textures <file.glb|gltf> [--encode N] [--json]
    \\  assetty presets
    \\  assetty update [--check] [--json] [--feed <url|path>]
    \\      check GitHub releases for a newer version; without --check also download it, verify the signed manifest + archive sha256, and replace this binary
    \\  assetty optimize <file.glb|gltf|png|jpg|webp> --preset <name|path.zon|path.json> [-o <out>] [--report <r.json>] [--strip-animations]
    \\  assetty optimize <a.glb|gltf|png|jpg|webp> <b...> ... --preset <name|path.zon|path.json> [--out-dir <dir>] [--report <r.json>] [--strip-animations]
    \\  assetty optimize <file.glb|gltf|png|jpg|webp> [step flags...] [-o <out>] [--report <r.json>]
    \\      images (.png/.jpg/.jpeg/.webp) run the textures step only → <stem>.ktx2
    \\      e.g.: assetty optimize texture.png --textures uastc -o texture.ktx2
    \\      e.g.: --textures etc1s --quality 128 --max-size 1024 --quantize --meshopt
    \\      image-only: --linear (non-colour data), --normal-map (both support --no-/=false);
    \\      default: "normal" in the name ⇒ linear normal map, else sRGB; e.g. assetty optimize in.webp --linear
    \\      flags-only runs exactly the named steps; with --preset they patch/add/remove steps.
    \\      --prune/--no-prune --dedup --weld[TOL] --join --textures[FMT] --quantize
    \\      --simplify[RATIO] --compress --animops --target <mobile|desktop|web>
    \\      knobs imply their step: --quality --max-size --rdo --mips/--no-mips --zstd
    \\      --position-bits --uv-bits --meshopt-compression --simplify-error
    \\      --anim-epsilon --skip-texture <name|#idx> --strip-animations ... (see README)
    \\
    \\Batch: multiple inputs are processed one by one from their sources into
    \\--out-dir (default: each input's own directory) as <stem>.opt.glb, or
    \\<stem>.ktx2 for images; an output equal to its input is refused.
    \\-o/--out is single-input only.
    \\--report with one input writes that file's report object; with several it
    \\writes {"count","succeeded","failed","total_secs","files":[...]} where each
    \\entry is a report object or {"input","error"}. Failures never stop the
    \\batch; the exit code is 0 only when every file succeeds.
    \\
    \\Exit codes: 0 ok, 2 error
;

/// Shared JSON primitives (see core/src/json_util.zig): aliased so every
/// writer below emits byte-identical output to the app backend.
const jsonStr = core.json_util.jsonStr;
const jsonStrOpt = core.json_util.jsonStrOpt;
const idxList = core.json_util.idxList;
const deltaPct = core.json_util.deltaPct;
const deltaJson = core.json_util.deltaJson;

pub fn run(init: std.process.Init) !u8 {
    const gpa = init.gpa;

    var it = try std.process.Args.Iterator.initAllocator(init.minimal.args, gpa);
    defer it.deinit();
    _ = it.skip(); // argv[0] = program name
    var args_list: std.ArrayList([]const u8) = .empty;
    defer args_list.deinit(gpa);
    while (it.next()) |arg| try args_list.append(gpa, arg);
    const args = args_list.items;

    if (args.len < 1) {
        std.debug.print("{s}\n", .{usage});
        return 2;
    }
    const code: u8 = switch (cmdId(args[0])) {
        .info => try cmdInfo(init, args[1..]),
        .textures => try cmdTextures(init, args[1..]),
        .presets => try cmdPresets(init),
        .optimize => try cmdOptimize(init, args[1..]),
        .update => try cmdUpdate(init, args[1..]),
        .version => blk: {
            var stdout_buf: [256]u8 = undefined;
            var wtr = std.Io.File.stdout().writer(init.io, &stdout_buf);
            try wtr.interface.print("assetty {s}\n", .{config.version});
            try wtr.interface.flush();
            break :blk 0;
        },
        .help => blk: {
            var buffer: [4096]u8 = undefined;
            var output = std.Io.File.stdout().writer(init.io, &buffer);
            try output.interface.print("{s}\n", .{usage});
            try output.interface.flush();
            break :blk 0;
        },
        .unknown => blk: {
            std.debug.print("unknown command: {s}\n{s}\n", .{ args[0], usage });
            break :blk 2;
        },
    };
    // Returned, not exited: the caller (and its defers) owns process exit.
    return code;
}

/// Common file-load failures get an actionable message; everything else keeps
/// `@errorName`. `cmd` is the invoking subcommand (`info`, `textures`, ...).
fn reportLoadErr(cmd: []const u8, path: []const u8, err: anyerror) void {
    switch (err) {
        error.FileNotFound => std.debug.print("{s}: no such file: {s}\n", .{ cmd, path }),
        error.IsDir => std.debug.print("{s}: {s}: is a directory\n", .{ cmd, path }),
        error.AccessDenied, error.PermissionDenied => std.debug.print("{s}: permission denied: {s}\n", .{ cmd, path }),
        error.NotGltf, error.InvalidGlb => std.debug.print("{s}: not a glTF/GLB file: {s}\n", .{ cmd, path }),
        error.InvalidData => std.debug.print("{s}: external resource missing or unreadable (is the .bin/image next to the .gltf?): {s}\n", .{ cmd, path }),
        error.ResourceTooLarge => std.debug.print("{s}: resource too large: {s}\n", .{ cmd, path }),
        else => std.debug.print("{s}: {s}: {s}\n", .{ cmd, path, @errorName(err) }),
    }
}

/// Image-specific optimize failures get their own wording; glTF inputs keep
/// the shared loader diagnostics, including its "resource too large" style.
fn reportOptimizeErr(path: []const u8, err: anyerror, image: bool) void {
    if (!image) {
        reportLoadErr("optimize", path, err);
        return;
    }
    switch (err) {
        error.UndecodableImage => std.debug.print("optimize: {s}: cannot decode image\n", .{path}),
        error.ImageSkipped => std.debug.print("optimize: {s}: image skipped by override, nothing written\n", .{path}),
        error.ResourceTooLarge => std.debug.print("optimize: {s}: image too large (limit is {d} MiB)\n", .{ path, core.parse.max_external_image_bytes / (1024 * 1024) }),
        else => reportLoadErr("optimize", path, err),
    }
}

/// Standalone image inputs: PNG/JPEG/WebP (case-insensitive). A dotfile such
/// as ".webp" has no extension by `std.fs.path.extension`, so use its whole
/// basename as the extension candidate.
fn isImagePath(path: []const u8) bool {
    const base = std.fs.path.basename(path);
    const found = std.fs.path.extension(base);
    const ext = if (found.len == 0 and base.len > 1 and base[0] == '.') base else found;
    if (ext.len < 2) return false;
    const e = ext[1..];
    return std.ascii.eqlIgnoreCase(e, "png") or
        std.ascii.eqlIgnoreCase(e, "jpg") or
        std.ascii.eqlIgnoreCase(e, "jpeg") or
        std.ascii.eqlIgnoreCase(e, "webp");
}

/// Failures from writing the output are attributed to the output path, but
/// only when the input is still readable - an unreadable input failed earlier
/// and keeps its own "permission denied" wording.
fn reportRunErr(io: std.Io, in_path: []const u8, out_path: []const u8, err: anyerror, image: bool) void {
    const write_kind = switch (err) {
        error.AccessDenied, error.PermissionDenied, error.NoSpaceLeft, error.DiskQuota, error.ReadOnlyFileSystem, error.IsDir, error.NotDir => true,
        else => false,
    };
    if (write_kind) {
        const file = std.Io.Dir.cwd().openFile(io, in_path, .{}) catch {
            reportOptimizeErr(in_path, err, image);
            return;
        };
        file.close(io);
        std.debug.print("optimize: cannot write output {s}: {s}\n", .{ out_path, @errorName(err) });
        return;
    }
    reportOptimizeErr(in_path, err, image);
}

const ImageFlagName = enum { linear, normal_map };
const ImageFlag = struct {
    name: ImageFlagName,
    negate: bool,
    inline_val: ?[]const u8,
};

/// Exact-name gate for the image-only switches. Null for everything else (so
/// --normal-maps-renormalize* keeps going to the step-flag parser). Invalid
/// inline values are left to `boolFlagValue` to reject.
fn parseImageFlag(arg: []const u8) ?ImageFlag {
    const eq_at = std.mem.indexOfScalar(u8, arg, '=');
    const name = if (eq_at) |p| arg[0..p] else arg;
    const inline_val: ?[]const u8 = if (eq_at) |p| arg[p + 1 ..] else null;
    if (std.mem.eql(u8, name, "--linear"))
        return .{ .name = .linear, .negate = false, .inline_val = inline_val };
    if (std.mem.eql(u8, name, "--no-linear"))
        return .{ .name = .linear, .negate = true, .inline_val = inline_val };
    if (std.mem.eql(u8, name, "--normal-map"))
        return .{ .name = .normal_map, .negate = false, .inline_val = inline_val };
    if (std.mem.eql(u8, name, "--no-normal-map"))
        return .{ .name = .normal_map, .negate = true, .inline_val = inline_val };
    return null;
}

/// --linear/--normal-map only describe standalone images; a single glTF input
/// in the batch makes them meaningless, so reject the whole command.
fn imageFlagsAllowed(inputs: []const []const u8, linear: bool, normal_map: bool) bool {
    if (!linear and !normal_map) return true;
    for (inputs) |p| if (!isImagePath(p)) return false;
    return true;
}

const Cmd = enum { info, textures, presets, optimize, update, version, help, unknown };

fn cmdId(s: []const u8) Cmd {
    if (std.mem.eql(u8, s, "info")) return .info;
    if (std.mem.eql(u8, s, "textures")) return .textures;
    if (std.mem.eql(u8, s, "presets")) return .presets;
    if (std.mem.eql(u8, s, "optimize")) return .optimize;
    if (std.mem.eql(u8, s, "update")) return .update;
    if (std.mem.eql(u8, s, "version") or std.mem.eql(u8, s, "--version") or std.mem.eql(u8, s, "-V")) return .version;
    if (std.mem.eql(u8, s, "help") or std.mem.eql(u8, s, "--help") or std.mem.eql(u8, s, "-h")) return .help;
    return .unknown;
}

fn hasFlag(args: []const []const u8, name: []const u8) bool {
    for (args) |a| {
        if (std.mem.eql(u8, a, name)) return true;
    }
    return false;
}

fn cmdInfo(init: std.process.Init, args: []const []const u8) !u8 {
    const gpa = init.gpa;
    var path: ?[]const u8 = null;
    for (args) |a| {
        if (!std.mem.startsWith(u8, a, "--")) {
            if (path == null) path = a;
        }
    }
    const file_path = path orelse {
        std.debug.print("info: missing <file.glb|gltf>\n", .{});
        return 2;
    };
    const as_json = hasFlag(args, "--json");

    var loaded = core.parse.loadFile(init.io, gpa, file_path) catch |err| {
        reportLoadErr("info", file_path, err);
        return 2;
    };
    defer loaded.deinit();

    var arena2 = std.heap.ArenaAllocator.init(gpa);
    defer arena2.deinit();
    const st = try core.stats.compute(arena2.allocator(), loaded.asset);

    var stdout_buf: [64 * 1024]u8 = undefined;
    var wtr = std.Io.File.stdout().writer(init.io, &stdout_buf);
    const w = &wtr.interface;

    if (as_json) {
        try printJson(w, file_path, loaded.asset, st);
    } else {
        try printHuman(w, file_path, loaded.asset, st);
    }
    try w.flush();
    return 0;
}

fn printHuman(w: anytype, path: []const u8, asset: core.model.Asset, st: core.stats.Stats) !void {
    var buf: [64]u8 = undefined;
    try w.print("{s}\n", .{path});
    try w.print("  container:  {s}\n", .{if (asset.is_glb) "glb" else "gltf"});
    if (asset.version) |v| try w.print("  version:    {s}\n", .{v});
    if (asset.generator) |g| try w.print("  generator:  {s}\n", .{g});
    try w.print("  size:       {s}", .{core.stats.formatBytes(&buf, st.disk_total)});
    if (asset.is_glb) {
        const pct: f64 = if (st.disk_total > 0) @as(f64, @floatFromInt(st.disk_json)) / @as(f64, @floatFromInt(st.disk_total)) * 100 else 0;
        try w.print("  (json {s} {d:.0}% / bin {s})", .{ core.stats.formatBytes(&buf, st.disk_json), pct, core.stats.formatBytes(buf[16..], st.disk_bin) });
    }
    try w.print("\n\n", .{});

    try w.print("geometry\n", .{});
    try w.print("  scenes: {d}  nodes: {d}  meshes: {d}  primitives: {d}  instances: {d}\n", .{ st.scenes, st.nodes, st.meshes, st.primitives, st.mesh_instances });
    try w.print("  triangles: {d}  vertices: {d}  draw calls: {d}\n", .{ st.triangles, st.vertices, st.draw_calls });
    try w.print("  materials: {d}  textures: {d}  images: {d}\n", .{ st.materials, st.textures, st.images });
    try w.print("  animations: {d}  skins: {d}  joints: {d}\n\n", .{ st.animations, st.skins, st.joints_total });

    if (st.vram_total > 0) {
        try w.print("vram (est, rgba8)\n", .{});
        try w.print("  total: {s}\n", .{core.stats.formatBytes(&buf, st.vram_total)});
        for (st.image_stats) |im| {
            try w.print("  [{d}] {s} {d}x{d} {s}  vram {s}  disk {s}  mips:{s}\n", .{
                im.index,
                im.name orelse "-",
                im.width,
                im.height,
                im.format_label,
                core.stats.formatBytes(&buf, im.vram),
                core.stats.formatBytes(buf[16..], im.disk_bytes),
                if (im.has_mips) "y" else "n",
            });
        }
        try w.print("\n", .{});
    }

    if (asset.extensions_required.len > 0) {
        try w.print("extensions required:", .{});
        for (asset.extensions_required) |e| try w.print(" {s}", .{e});
        try w.print("\n", .{});
    }

    const g = st.garbage;
    const problems: usize = g.unused_nodes.len + g.unused_materials.len + g.unused_textures.len + g.unused_images.len + g.uncompressed_embedded.len;
    if (problems == 0) {
        try w.print("no issues\n", .{});
        return;
    }
    try w.print("issues ({d})\n", .{problems});
    for (g.unused_nodes) |i| try w.print("  unused node   [{d}] {s}\n", .{ i, asset.nodes[i].name orelse "-" });
    for (g.unused_materials) |i| try w.print("  unused mat    [{d}] {s}\n", .{ i, asset.materials[i].name orelse "-" });
    for (g.unused_textures) |i| try w.print("  unused tex    [{d}]\n", .{i});
    for (g.unused_images) |i| try w.print("  unused image  [{d}]\n", .{i});
    for (g.uncompressed_embedded) |i| try w.print("  uncompr. png  [{d}] in glb — encode to ktx2\n", .{i});
}

fn printJson(w: anytype, path: []const u8, asset: core.model.Asset, st: core.stats.Stats) !void {
    try w.writeAll("{\n  \"file\": ");
    try jsonStr(w, path);
    try w.print(",\n  \"container\": \"{s}\",\n", .{if (asset.is_glb) "glb" else "gltf"});
    try w.writeAll("  \"generator\": ");
    try jsonStrOpt(w, asset.generator);
    try w.writeAll(",\n  \"version\": ");
    try jsonStrOpt(w, asset.version);

    try w.writeAll(",\n  \"extensions_used\": [");
    for (asset.extensions_used, 0..) |e, i| {
        if (i > 0) try w.writeByte(',');
        try jsonStr(w, e);
    }
    try w.writeAll("],\n  \"extensions_required\": [");
    for (asset.extensions_required, 0..) |e, i| {
        if (i > 0) try w.writeByte(',');
        try jsonStr(w, e);
    }
    try w.writeAll("]");

    const json_pct: f64 = if (st.disk_total > 0)
        @as(f64, @floatFromInt(st.disk_json)) / @as(f64, @floatFromInt(st.disk_total)) * 100
    else
        0;
    try w.print(",\n  \"counts\": {{\"scenes\":{d},\"nodes\":{d},\"meshes\":{d},\"primitives\":{d},\"materials\":{d},\"textures\":{d},\"images\":{d},\"animations\":{d},\"skins\":{d},\"joints\":{d}}}", .{ st.scenes, st.nodes, st.meshes, st.primitives, st.materials, st.textures, st.images, st.animations, st.skins, st.joints_total });
    try w.print(",\n  \"geometry\": {{\"triangles\":{d},\"vertices\":{d},\"mesh_instances\":{d},\"draw_calls\":{d}}}", .{ st.triangles, st.vertices, st.mesh_instances, st.draw_calls });
    try w.print(",\n  \"disk\": {{\"total\":{d},\"json\":{d},\"bin\":{d},\"json_pct\":{d:.1}}}", .{ st.disk_total, st.disk_json, st.disk_bin, json_pct });

    try w.print(",\n  \"vram\": {{\"total_est\":{d},\"images\":[", .{st.vram_total});
    for (st.image_stats, 0..) |im, i| {
        if (i > 0) try w.writeByte(',');
        try w.print("\n    {{\"index\":{d},\"name\":", .{im.index});
        try jsonStrOpt(w, im.name);
        try w.print(",\"format\":\"{s}\",\"width\":{d},\"height\":{d},\"vram\":{d},\"disk\":{d},\"has_mips\":{s}}}", .{ im.format_label, im.width, im.height, im.vram, im.disk_bytes, if (im.has_mips) "true" else "false" });
    }
    try w.writeAll("\n  ]}");

    try w.writeAll(",\n  \"garbage\": {\"unused_nodes\":");
    try idxList(w, st.garbage.unused_nodes);
    try w.writeAll(",\"unused_materials\":");
    try idxList(w, st.garbage.unused_materials);
    try w.writeAll(",\"unused_textures\":");
    try idxList(w, st.garbage.unused_textures);
    try w.writeAll(",\"unused_images\":");
    try idxList(w, st.garbage.unused_images);
    try w.writeAll(",\"no_mips_images\":");
    try idxList(w, st.garbage.no_mips_images);
    try w.writeAll(",\"uncompressed_embedded\":");
    try idxList(w, st.garbage.uncompressed_embedded);
    try w.writeAll("}\n}\n");
}

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (needle.len > haystack.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return true;
    }
    return false;
}

fn cmdTextures(init: std.process.Init, args: []const []const u8) !u8 {
    const gpa = init.gpa;
    var path: ?[]const u8 = null;
    var encode_idx: ?u32 = null;
    var as_json = false;

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "--json")) {
            as_json = true;
        } else if (std.mem.eql(u8, a, "--encode")) {
            i += 1;
            if (i >= args.len) {
                std.debug.print("textures: --encode needs an image index\n", .{});
                return 2;
            }
            encode_idx = std.fmt.parseInt(u32, args[i], 10) catch {
                std.debug.print("textures: --encode expects a number, got '{s}'\n", .{args[i]});
                return 2;
            };
        } else if (std.mem.startsWith(u8, a, "--encode=")) {
            const v = a["--encode=".len..];
            encode_idx = std.fmt.parseInt(u32, v, 10) catch {
                std.debug.print("textures: --encode expects a number, got '{s}'\n", .{v});
                return 2;
            };
        } else if (!std.mem.startsWith(u8, a, "--")) {
            if (path == null) path = a;
        }
    }

    const file_path = path orelse {
        std.debug.print("textures: missing <file.glb|gltf>\n", .{});
        return 2;
    };

    var loaded = core.parse.loadFile(init.io, gpa, file_path) catch |err| {
        reportLoadErr("textures", file_path, err);
        return 2;
    };
    defer loaded.deinit();

    var arena2 = std.heap.ArenaAllocator.init(gpa);
    defer arena2.deinit();
    const a = arena2.allocator();
    const st = try core.stats.compute(a, loaded.asset);

    var encode_res: ?EncodeResult = null;
    if (encode_idx) |idx| {
        if (idx >= loaded.asset.images.len) {
            std.debug.print("textures: image {d} out of range (file has {d})\n", .{ idx, loaded.asset.images.len });
            return 2;
        }
        encode_res = runEncode(a, loaded.asset.images[idx], idx) catch |err| {
            std.debug.print("textures: encode [{d}]: {s}\n", .{ idx, @errorName(err) });
            return 2;
        };
    }

    var stdout_buf: [64 * 1024]u8 = undefined;
    var wtr = std.Io.File.stdout().writer(init.io, &stdout_buf);
    const w = &wtr.interface;

    if (as_json) {
        try printTexturesJson(w, file_path, loaded.asset, st, encode_idx, encode_res);
    } else {
        try printTexturesHuman(w, file_path, loaded.asset, st, encode_idx, encode_res);
    }
    try w.flush();
    return 0;
}

const EncodeResult = struct {
    index: u32,
    name: ?[]const u8,
    width: u32,
    height: u32,
    mode: core.encode_ktx.Mode,
    quality: u8,
    srgb: bool,
    normal_map: bool,
    src_disk_bytes: u64,
    ktx2_bytes: u64,
    format_label: []const u8,
    mip_levels: u32,
    vram_before: u64,
    vram_after: u64,
    psnr_db: f32,
};

/// Decode image `img` to RGBA, encode it to KTX2, decode back and measure PSNR.
/// Returns null when the image is not decodable (missing/external/unsupported);
/// hard encoder failures surface as errors (CLI exit code 2).
fn runEncode(a: std.mem.Allocator, img: core.model.Image, idx: u32) !?EncodeResult {
    const bytes = img.data orelse {
        std.debug.print("  encode: [{d}] skipped: image data not embedded (uri)\n", .{idx});
        return null;
    };
    const dec = core.decode.decodeRgba(a, bytes) orelse {
        std.debug.print("  encode: [{d}] skipped: cannot decode source image ({s})\n", .{ idx, img.mime.label() });
        return null;
    };

    const is_normal = if (img.name) |n| containsIgnoreCase(n, "normal") else false;
    const opts: core.encode_ktx.Options = .{ .normal_map = is_normal };

    const out = try core.encode_ktx.encode(a, dec.pixels, dec.width, dec.height, opts);
    const rt = try core.encode_ktx.decodeToRgba(a, out.ktx2);
    if (rt.width != dec.width or rt.height != dec.height) {
        std.debug.print("  encode: [{d}] skipped: round-trip dims {d}x{d} != {d}x{d}\n", .{ idx, rt.width, rt.height, dec.width, dec.height });
        return null;
    }

    const levels = core.formats.mipLevels(dec.width, dec.height);
    const vram_before = core.formats.mipChainBytes(dec.width, dec.height, 37, levels); // VK_FORMAT_R8G8B8A8_UNORM
    return .{
        .index = idx,
        .name = img.name,
        .width = dec.width,
        .height = dec.height,
        .mode = opts.mode,
        .quality = opts.quality,
        .srgb = opts.srgb,
        .normal_map = is_normal,
        .src_disk_bytes = img.disk_bytes,
        .ktx2_bytes = out.ktx2.len,
        .format_label = out.format_label,
        .mip_levels = out.mip_levels,
        .vram_before = vram_before,
        .vram_after = out.ktx2.len,
        .psnr_db = core.encode_ktx.psnr(dec.pixels, rt.pixels),
    };
}

fn printTexturesHuman(
    w: anytype,
    path: []const u8,
    asset: core.model.Asset,
    st: core.stats.Stats,
    encode_idx: ?u32,
    enc: ?EncodeResult,
) !void {
    var buf: [64]u8 = undefined;
    try w.print("{s}\n", .{path});
    try w.print("  images: {d}  textures: {d}  vram est: {s}\n\n", .{
        asset.images.len,
        asset.textures.len,
        core.stats.formatBytes(&buf, st.vram_total),
    });
    if (asset.images.len == 0) {
        try w.print("  (no images)\n", .{});
        return;
    }
    for (st.image_stats) |im| {
        if (im.has_dims) {
            try w.print("  [{d}] {s}  {d}x{d}  {s}", .{
                im.index, im.name orelse "-", im.width, im.height, im.format_label,
            });
        } else {
            try w.print("  [{d}] {s}  -  {s}", .{ im.index, im.name orelse "-", im.format_label });
        }
        try w.print("  disk {s}  vram {s}  mips {s}\n", .{
            core.stats.formatBytes(&buf, im.disk_bytes),
            core.stats.formatBytes(buf[16..], im.vram),
            if (im.has_mips) "y" else "n",
        });
    }
    if (encode_idx != null and enc == null) {
        // runEncode already printed the reason; nothing else to show.
        return;
    }
    const e = enc orelse return;
    const pct: f64 = if (e.src_disk_bytes > 0)
        @as(f64, @floatFromInt(e.ktx2_bytes)) / @as(f64, @floatFromInt(e.src_disk_bytes)) * 100.0
    else
        0;
    try w.print("\n  encode: [{d}] {s}  {d}x{d}  {s} q{d}{s}\n", .{
        e.index,
        e.name orelse "-",
        e.width,
        e.height,
        if (e.mode == .etc1s) "etc1s" else "uastc",
        e.quality,
        if (e.normal_map) "  normal-map" else "",
    });
    try w.print("    source:  {s} on disk\n", .{
        core.stats.formatBytes(&buf, e.src_disk_bytes),
    });
    try w.print("    ktx2:    {s}  ({d:.1}% of source)  {s}, {d} mip(s)\n", .{
        core.stats.formatBytes(buf[16..], e.ktx2_bytes),
        pct,
        e.format_label,
        e.mip_levels,
    });
    try w.print("    vram:    {s} rgba8+mips -> {s} ktx2 bytes\n", .{
        core.stats.formatBytes(buf[32..], e.vram_before),
        core.stats.formatBytes(&buf, e.vram_after),
    });
    try w.print("    psnr:    {d:.2} dB\n", .{e.psnr_db});
}

fn printTexturesJson(
    w: anytype,
    path: []const u8,
    asset: core.model.Asset,
    st: core.stats.Stats,
    encode_idx: ?u32,
    enc: ?EncodeResult,
) !void {
    try w.writeAll("{\n  \"file\": ");
    try jsonStr(w, path);
    try w.print(",\n  \"images_count\": {d},\n  \"vram_total_est\": {d},\n  \"images\": [", .{
        asset.images.len,
        st.vram_total,
    });
    for (st.image_stats, 0..) |im, i| {
        if (i > 0) try w.writeByte(',');
        try w.writeAll("\n    {\"index\":");
        try w.print("{d},\"name\":", .{im.index});
        try jsonStrOpt(w, im.name);
        try w.writeAll(",\"format\":");
        try jsonStr(w, im.format_label);
        try w.print(",\"width\":{d},\"height\":{d},\"disk\":{d},\"vram\":{d},\"has_mips\":{s}}}", .{
            im.width,
            im.height,
            im.disk_bytes,
            im.vram,
            if (im.has_mips) "true" else "false",
        });
    }
    try w.writeAll("\n  ]");

    if (encode_idx) |idx| {
        try w.print(",\n  \"encode_request\": {d}", .{idx});
        if (enc) |e| {
            try w.writeAll(",\n  \"encode\": {\"index\":");
            try w.print("{d},\"name\":", .{e.index});
            try jsonStrOpt(w, e.name);
            try w.writeAll(",\"mode\":\"");
            try w.writeAll(if (e.mode == .etc1s) "etc1s" else "uastc");
            try w.print("\",\"quality\":{d},\"srgb\":{s},\"normal_map\":{s}", .{
                e.quality,
                if (e.srgb) "true" else "false",
                if (e.normal_map) "true" else "false",
            });
            try w.print(",\"width\":{d},\"height\":{d},\"mip_levels\":{d},\"format\":", .{
                e.width, e.height, e.mip_levels,
            });
            try jsonStr(w, e.format_label);
            try w.print(",\"source_bytes\":{d},\"ktx2_bytes\":{d},\"vram_before\":{d},\"vram_after\":{d},\"psnr_db\":{d:.2}}}", .{
                e.src_disk_bytes,
                e.ktx2_bytes,
                e.vram_before,
                e.vram_after,
                e.psnr_db,
            });
        } else {
            try w.writeAll(",\n  \"encode\": null");
        }
    }
    try w.writeAll("\n}\n");
}

fn cmdPresets(init: std.process.Init) !u8 {
    var arena = std.heap.ArenaAllocator.init(init.gpa);
    defer arena.deinit();
    const a = arena.allocator();

    // Live presets: every readable candidate dir (cwd first, then installed
    // layouts next to the binary), names de-duplicated and sorted — the same
    // `presets/<name>.zon|json` layout `Backend.presetsIn` lists.
    var names: std.ArrayList([]const u8) = .empty;
    collectPresetNames(init.io, a, &names, "presets");
    if (std.process.executablePathAlloc(init.io, a) catch null) |exe| {
        if (std.fs.path.dirname(exe)) |dir| {
            collectPresetNames(init.io, a, &names, std.fmt.allocPrint(a, "{s}/presets", .{dir}) catch dir);
            collectPresetNames(init.io, a, &names, std.fmt.allocPrint(a, "{s}/../presets", .{dir}) catch dir);
            collectPresetNames(init.io, a, &names, std.fmt.allocPrint(a, "{s}/../share/assetty/presets", .{dir}) catch dir);
        }
    }
    std.mem.sort([]const u8, names.items, {}, struct {
        fn lt(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.lessThan(u8, x, y);
        }
    }.lt);

    var prev: ?[]const u8 = null;
    var shown: usize = 0;
    for (names.items) |n| {
        if (prev) |p| if (std.mem.eql(u8, p, n)) continue;
        prev = n;
        std.debug.print("{s}\n", .{n});
        shown += 1;
    }
    if (shown == 0) {
        // Last-resort fallback: the dir scan yielded nothing, so the command
        // never regresses to empty.
        for ([_][]const u8{ "mobile", "desktop", "web" }) |p| {
            std.debug.print("{s}\n", .{p});
        }
    }
    return 0;
}

/// Append the valid preset stems found in `dir` to `out`; a missing or
/// unreadable dir contributes nothing (callers fall back to built-ins).
fn collectPresetNames(io: std.Io, a: std.mem.Allocator, out: *std.ArrayList([]const u8), dir: []const u8) void {
    var d = std.Io.Dir.cwd().openDir(io, dir, .{ .iterate = true }) catch return;
    defer d.close(io);
    var it = d.iterate();
    while (it.next(io) catch null) |e| {
        if (e.kind != .file and e.kind != .sym_link) continue;
        const stem: ?[]const u8 = if (std.mem.endsWith(u8, e.name, ".zon"))
            e.name[0 .. e.name.len - ".zon".len]
        else if (std.mem.endsWith(u8, e.name, ".json"))
            e.name[0 .. e.name.len - ".json".len]
        else
            continue;
        if (!validPresetName(stem.?)) continue;
        out.append(a, a.dupe(u8, stem.?) catch continue) catch continue;
    }
}

fn validPresetName(name: []const u8) bool {
    if (name.len == 0 or name.len > 64) return false;
    for (name) |ch| {
        if (!std.ascii.isAlphanumeric(ch) and ch != '_' and ch != '-') return false;
    }
    return true;
}

// ---------------------------------------------------------------------------
// optimize
// ---------------------------------------------------------------------------

/// Resolve a `--preset` argument to a preset value.
///
/// * a path ending in `.json` is parsed as a JSON step spec (see
///   `core.spec_json`; `detail` names the offending step/field on failure);
/// * a path (contains `/`) or ending in `.zon` is loaded as-is;
/// * a bare name tries `presets/<name>.json`, then `presets/<name>.zon`, then
///   `test/<name>.zon` (the test presets live there), and finally falls back
///   to the built-in platform defaults when the name is
///   `mobile` / `desktop` / `web`.
///
/// Only a missing candidate file (`FileNotFound`) falls through to the next
/// one: any other error (unreadable/invalid file, bad spec) is returned with
/// the candidate path attached via `detail`, so the caller can report it.
fn resolvePreset(io: std.Io, a: std.mem.Allocator, spec: []const u8, detail: *[]const u8) !core.preset.Preset {
    if (std.mem.endsWith(u8, spec, ".json")) {
        return core.spec_json.parseSpecFile(io, a, spec, detail) catch |err| {
            if (detail.*.len == 0) detail.* = spec;
            return err;
        };
    }
    if (std.mem.indexOfScalar(u8, spec, '/') != null or std.mem.endsWith(u8, spec, ".zon")) {
        return core.preset.loadFile(io, a, spec) catch |err| {
            detail.* = spec;
            return err;
        };
    }

    var buf: [256]u8 = undefined;
    const jpath = std.fmt.bufPrint(&buf, "presets/{s}.json", .{spec}) catch "";
    if (jpath.len > 0) {
        if (std.Io.Dir.cwd().statFile(io, jpath, .{})) |_| {
            return core.spec_json.parseSpecFile(io, a, jpath, detail) catch |err| {
                if (detail.*.len == 0) {
                    detail.* = jpath;
                } else {
                    detail.* = std.fmt.allocPrint(a, "{s} ({s})", .{ jpath, detail.* }) catch jpath;
                }
                return err;
            };
        } else |err| {
            if (err != error.FileNotFound) {
                detail.* = jpath;
                return err;
            }
        }
    }

    const path = core.preset.defaultPath(spec, &buf);
    if (path.len > 0) {
        if (std.Io.Dir.cwd().statFile(io, path, .{})) |_| {
            return core.preset.loadFile(io, a, path) catch |err| {
                detail.* = path;
                return err;
            };
        } else |err| {
            if (err != error.FileNotFound) {
                detail.* = path;
                return err;
            }
        }
    }

    var test_buf: [256]u8 = undefined;
    const test_path = std.fmt.bufPrint(&test_buf, "test/{s}.zon", .{spec}) catch "";
    if (test_path.len > 0) {
        if (std.Io.Dir.cwd().statFile(io, test_path, .{})) |_| {
            return core.preset.loadFile(io, a, test_path) catch |err| {
                detail.* = test_path;
                return err;
            };
        } else |err| {
            if (err != error.FileNotFound) {
                detail.* = test_path;
                return err;
            }
        }
    }

    const target = std.meta.stringToEnum(core.preset.Target, spec) orelse return error.UnknownPreset;
    return core.preset.platformDefaults(target);
}

fn printPct(w: anytype, before: u64, after: u64) !void {
    if (deltaPct(before, after)) |p| {
        if (p > 0) {
            try w.print("+{d:.1}%", .{p});
        } else {
            try w.print("{d:.1}%", .{p});
        }
    } else {
        try w.writeAll("n/a");
    }
}

fn printNumRow(w: anytype, label: []const u8, before: u64, after: u64) !void {
    try w.print("  {s:<14}{d:>12}{d:>12}   ", .{ label, before, after });
    try printPct(w, before, after);
    try w.writeByte('\n');
}

fn printByteRow(w: anytype, label: []const u8, before: u64, after: u64) !void {
    var b1: [32]u8 = undefined;
    var b2: [32]u8 = undefined;
    try w.print("  {s:<14}{s:>12}{s:>12}   ", .{
        label,
        core.stats.formatBytes(&b1, before),
        core.stats.formatBytes(&b2, after),
    });
    try printPct(w, before, after);
    try w.writeByte('\n');
}

fn printOptimizeHuman(
    w: anytype,
    file_path: []const u8,
    out_path: []const u8,
    p: core.preset.Preset,
    rep: core.runner.Report,
) !void {
    // Report the steps that actually ran, not the preset's declared list:
    // standalone images execute only the textures step.
    try w.print("preset \"{s}\" target={s} steps={d}\n", .{
        p.name,
        @tagName(p.target),
        rep.steps.len,
    });
    for (rep.steps) |st| {
        if (st.applied) {
            try w.print("  [{s}] applied — {s}\n", .{ st.kind, st.note });
        } else if (st.failed) {
            // A failed step is not a skipped one: the output exists, but the
            // step did not do its job (textures stayed PNG, for example).
            try w.print("  [{s}] FAILED — {s}\n", .{ st.kind, st.note });
        } else {
            const note = if (std.mem.eql(u8, st.note, "not implemented, skipped"))
                "not implemented"
            else if (st.note.len == 0)
                "skipped"
            else
                st.note;
            try w.print("  [{s}] skipped — {s}\n", .{ st.kind, note });
        }
    }
    try w.print("\n{s} -> {s}\n\n", .{ file_path, out_path });
    try w.print("  {s:<14}{s:>12}{s:>12}\n", .{ "", "before", "after" });
    try printNumRow(w, "triangles", rep.before.triangles, rep.after.triangles);
    try printNumRow(w, "vertices", rep.before.vertices, rep.after.vertices);
    try printNumRow(w, "draw calls", rep.before.draw_calls, rep.after.draw_calls);
    try printByteRow(w, "vram est", rep.before.vram_total, rep.after.vram_total);
    try printByteRow(w, "disk size", rep.before.disk_total, rep.after.disk_total);
}

/// The optimize report JSON — one writer shared with the app backend (see
/// core/src/report_json.zig), so one consumer parses both.
const printOptimizeJson = core.report_json.writeOptimize;

/// Render one file's report object (see `printOptimizeJson`).
fn renderSingleReport(
    a: std.mem.Allocator,
    file_path: []const u8,
    out_path: []const u8,
    p: core.preset.Preset,
    rep: core.runner.Report,
) ![]u8 {
    var aw: std.Io.Writer.Allocating = .init(a);
    errdefer aw.deinit();
    try printOptimizeJson(&aw.writer, file_path, out_path, p, rep);
    return aw.toOwnedSlice();
}

/// Render `{"input","error"}` for a file the batch could not process.
fn renderErrorEntry(a: std.mem.Allocator, file_path: []const u8, err_name: []const u8) ![]u8 {
    var aw: std.Io.Writer.Allocating = .init(a);
    errdefer aw.deinit();
    const w = &aw.writer;
    try w.writeAll("{\"input\": ");
    try jsonStr(w, file_path);
    try w.writeAll(", \"error\": ");
    try jsonStr(w, err_name);
    try w.writeByte('}');
    return aw.toOwnedSlice();
}

/// Image-only output stem shared by single and batch naming. Dotfiles (".png")
/// have no real stem — fall back to "model" as the batch path always did. glTF
/// keeps its own pre-existing single/batch naming, untouched by this helper.
fn outStem(base: []const u8) []const u8 {
    const stem = std.fs.path.stem(base);
    if (stem.len == 0 or (base.len > 0 and base[0] == '.' and std.mem.eql(u8, stem, base))) return "model";
    return stem;
}

/// Default single-input output: `<stem>.ktx2` for images, `<stem>.opt.glb`
/// for glTF, both in the current directory.
fn defaultOutPath(a: std.mem.Allocator, file_path: []const u8) ![]u8 {
    const base = std.fs.path.basename(file_path);
    const image = isImagePath(file_path);
    const ext = std.fs.path.extension(base);
    const stem = if (image)
        outStem(base)
    else if (ext.len > 0)
        base[0 .. base.len - ext.len]
    else
        base;
    const suffix: []const u8 = if (image) ".ktx2" else ".opt.glb";
    return std.fmt.allocPrint(a, "{s}{s}", .{ stem, suffix });
}

/// `<stem>.opt.glb` (or `<stem>.ktx2` for images) inside `out_dir` (or the
/// input's own directory when null).
fn batchOutPath(a: std.mem.Allocator, input: []const u8, out_dir: ?[]const u8) ![]u8 {
    const base = std.fs.path.basename(input);
    const clean = outStem(base);
    const suffix: []const u8 = if (isImagePath(input)) ".ktx2" else ".opt.glb";
    if (out_dir) |d| return std.fmt.allocPrint(a, "{s}/{s}{s}", .{ d, clean, suffix });
    const dir = std.fs.path.dirname(input);
    if (dir == null or dir.?.len == 0) return std.fmt.allocPrint(a, "{s}{s}", .{ clean, suffix });
    return std.fmt.allocPrint(a, "{s}/{s}{s}", .{ dir.?, clean, suffix });
}

/// Two image inputs mapping to one output path: the later one would silently
/// overwrite the earlier one. glTF inputs are ignored (their batch behaviour
/// is unchanged). Comparison is on canonical paths so `a.png` and `./a.png`
/// collide; the reported path and input names stay as the user typed them.
/// macOS/Windows have case-insensitive filesystems, so compare ignoring case
/// there.
const ImageOutputCollision = struct {
    out_path: []const u8,
    first: []const u8,
    second: []const u8,
};

fn findImageOutputCollision(a: std.mem.Allocator, inputs: []const []const u8, out_dir: ?[]const u8) !?ImageOutputCollision {
    const ImageOut = struct {
        input: []const u8,
        out_path: []const u8,
        canonical: []const u8,
    };
    // One path computation per image input, not per pair: a long batch used to
    // allocate O(n^2) paths/canonical strings in the arena before reporting.
    var image_outs: std.ArrayList(ImageOut) = .empty;
    for (inputs) |inp| {
        if (!isImagePath(inp)) continue;
        const out = try batchOutPath(a, inp, out_dir);
        try image_outs.append(a, .{
            .input = inp,
            .out_path = out,
            .canonical = try std.fs.path.resolve(a, &.{out}),
        });
    }
    const eql = struct {
        fn call(x: []const u8, y: []const u8) bool {
            return switch (builtin.os.tag) {
                .macos, .windows => std.ascii.eqlIgnoreCase(x, y),
                else => std.mem.eql(u8, x, y),
            };
        }
    }.call;
    for (image_outs.items, 0..) |cur, i| {
        for (image_outs.items[0..i]) |prev| {
            if (eql(cur.canonical, prev.canonical)) {
                return .{ .out_path = cur.out_path, .first = prev.input, .second = cur.input };
            }
        }
    }
    return null;
}

/// Tri-state for one pipeline step as named by optimize flags:
/// unset = don't touch, on = ensure present (patch params), off = remove.
const Tri = enum { unset, on, off };

fn triFromBool(b: bool) Tri {
    return if (b) .on else .off;
}

/// Everything `--flag`-style optimization asks for, collected during argv
/// parsing and merged into a preset afterwards. Steps are named gltfpack-
/// style (enable switches + knobs that imply their step) so a plain
/// preset file is only needed for the exotic leftovers flags cannot say
/// (texture rules, multi-field per-image overrides). Every field is
/// optional: only what the user typed patches the base preset.
const FlagPatch = struct {
    target: ?core.preset.Target = null,

    prune: Tri = .unset,
    prune_unused_nodes: ?bool = null,
    prune_unused_materials: ?bool = null,
    prune_unused_textures: ?bool = null,
    prune_animations: ?bool = null,

    dedup: Tri = .unset,
    dedup_accessors: ?bool = null,
    dedup_meshes: ?bool = null,
    dedup_materials: ?bool = null,

    weld: Tri = .unset,
    weld_tolerance: ?f32 = null,

    join: Tri = .unset,

    textures: Tri = .unset,
    tex_format: ?core.preset.TextureFormat = null,
    tex_quality: ?u8 = null,
    tex_rdo: ?f32 = null,
    tex_renormalize: ?bool = null,
    tex_mips: ?bool = null,
    tex_max_size: ?u32 = null,
    tex_supercompression: ?core.preset.Supercompression = null,
    tex_apply_rules: ?bool = null,
    tex_reencode_ktx2: ?bool = null,
    skip_textures: std.ArrayList(core.preset.TextureOverride) = .empty,

    quantize: Tri = .unset,
    q_position_bits: ?u5 = null,
    q_uv_bits: ?u5 = null,
    q_normal_oct: ?bool = null,
    q_meshopt_compression: ?bool = null,

    simplify: Tri = .unset,
    s_ratio: ?f32 = null,
    s_error: ?f32 = null,
    s_aggressive: ?bool = null,
    s_lock_borders: ?bool = null,
    s_use_attributes: ?bool = null,
    s_weight_normal: ?f32 = null,
    s_weight_uv: ?f32 = null,

    compress: Tri = .unset,

    animops: Tri = .unset,
    a_remove_constant: ?bool = null,
    a_epsilon: ?f32 = null,

    fn anyStep(self: *const FlagPatch) bool {
        return self.prune != .unset or self.dedup != .unset or
            self.weld != .unset or self.join != .unset or
            self.textures != .unset or self.quantize != .unset or
            self.simplify != .unset or self.compress != .unset or
            self.animops != .unset or self.skip_textures.items.len > 0;
    }

    fn tri(self: *const FlagPatch, kind: core.preset.StepKind) Tri {
        return switch (kind) {
            .prune => self.prune,
            .dedup => self.dedup,
            .weld => self.weld,
            .join => self.join,
            .textures => self.textures,
            .quantize => self.quantize,
            .simplify => self.simplify,
            .compress => self.compress,
            .animops => self.animops,
        };
    }
};

const FlagError = error{ BadFlag, OutOfMemory };

fn badFlag(name: []const u8, msg: []const u8) FlagError {
    std.debug.print("optimize: {s}: {s}\n", .{ name, msg });
    return error.BadFlag;
}

/// Value for a flag: the `=value` part if present, else the next argv
/// (consumed by advancing `idx` onto it; the caller's loop post-increment
/// then steps past it).
fn flagValue(args: []const []const u8, idx: *usize, name: []const u8, inline_val: ?[]const u8) FlagError![]const u8 {
    if (inline_val) |v| {
        if (v.len == 0) return badFlag(name, "needs a value");
        return v;
    }
    idx.* += 1;
    if (idx.* >= args.len) return badFlag(name, "needs a value");
    return args[idx.*];
}

fn probeBoolStr(v: []const u8) ?bool {
    if (std.mem.eql(u8, v, "true") or std.mem.eql(u8, v, "1")) return true;
    if (std.mem.eql(u8, v, "false") or std.mem.eql(u8, v, "0")) return false;
    return null;
}

fn parseBoolStr(name: []const u8, v: []const u8) FlagError!bool {
    if (probeBoolStr(v)) |b| return b;
    std.debug.print("optimize: {s}: expected true/false, got '{s}'\n", .{ name, v });
    return error.BadFlag;
}

/// Boolean flag value: bare flag = true, `=false` flips, `--no-x` negates.
fn boolFlagValue(name: []const u8, inline_val: ?[]const u8, negated: bool) FlagError!bool {
    const base = if (inline_val) |v| try parseBoolStr(name, v) else true;
    return if (negated) !base else base;
}

fn intFlagValue(comptime T: type, name: []const u8, v: []const u8) FlagError!T {
    return std.fmt.parseInt(T, v, 10) catch {
        std.debug.print("optimize: {s}: invalid value '{s}'\n", .{ name, v });
        return error.BadFlag;
    };
}

fn floatFlagValue(name: []const u8, v: []const u8) FlagError!f32 {
    const f = std.fmt.parseFloat(f32, v) catch {
        std.debug.print("optimize: {s}: invalid value '{s}'\n", .{ name, v });
        return error.BadFlag;
    };
    if (!std.math.isFinite(f)) return badFlag(name, "value must be finite");
    return f;
}

fn lowerEnum(comptime E: type, s: []const u8) ?E {
    var buf: [32]u8 = undefined;
    if (s.len > buf.len) return null;
    for (s, 0..) |c, i| buf[i] = std.ascii.toLower(c);
    return std.meta.stringToEnum(E, buf[0..s.len]);
}

fn ratioFlagValue(name: []const u8, v: []const u8) FlagError!f32 {
    const f = try floatFlagValue(name, v);
    if (!(f > 0 and f <= 1)) return badFlag(name, "ratio must be in (0, 1]");
    return f;
}

/// Parse one `--step...` flag (name already split from any `=value`).
/// `idx` points at the flag argv; value consumption advances it.
fn parseStepFlag(gpa: std.mem.Allocator, args: []const []const u8, idx: *usize, name: []const u8, inline_val: ?[]const u8, patch: *FlagPatch) FlagError!void {
    const starts = std.mem.startsWith;

    // --target <mobile|desktop|web>
    if (std.mem.eql(u8, name, "--target")) {
        const v = try flagValue(args, idx, name, inline_val);
        patch.target = lowerEnum(core.preset.Target, v) orelse {
            std.debug.print("optimize: {s}: expected mobile, desktop or web, got '{s}'\n", .{ name, v });
            return error.BadFlag;
        };
        return;
    }

    // Step switches: --prune / --no-prune (and =true/=false spellings).
    if (std.mem.eql(u8, name, "--prune") or std.mem.eql(u8, name, "--dedup") or std.mem.eql(u8, name, "--join") or
        std.mem.eql(u8, name, "--quantize") or std.mem.eql(u8, name, "--animops") or
        std.mem.eql(u8, name, "--compress") or std.mem.eql(u8, name, "--meshopt"))
    {
        const tri = triFromBool(try boolFlagValue(name, inline_val, false));
        if (std.mem.eql(u8, name, "--prune")) patch.prune = tri else if (std.mem.eql(u8, name, "--dedup")) patch.dedup = tri else if (std.mem.eql(u8, name, "--join")) patch.join = tri else if (std.mem.eql(u8, name, "--quantize")) patch.quantize = tri else if (std.mem.eql(u8, name, "--animops")) patch.animops = tri else patch.compress = tri;
        return;
    }
    if (std.mem.eql(u8, name, "--no-prune") or std.mem.eql(u8, name, "--no-dedup") or std.mem.eql(u8, name, "--no-join") or
        std.mem.eql(u8, name, "--no-quantize") or std.mem.eql(u8, name, "--no-animops") or
        std.mem.eql(u8, name, "--no-compress") or std.mem.eql(u8, name, "--no-meshopt"))
    {
        const tri = triFromBool(try boolFlagValue(name, inline_val, true));
        if (std.mem.eql(u8, name, "--no-prune")) patch.prune = tri else if (std.mem.eql(u8, name, "--no-dedup")) patch.dedup = tri else if (std.mem.eql(u8, name, "--no-join")) patch.join = tri else if (std.mem.eql(u8, name, "--no-quantize")) patch.quantize = tri else if (std.mem.eql(u8, name, "--no-animops")) patch.animops = tri else patch.compress = tri;
        return;
    }

    // --weld / --weld=<tolerance> / --weld <tolerance> / --weld-tolerance <f>
    if (std.mem.eql(u8, name, "--weld")) {
        if (inline_val) |v| {
            if (probeBoolStr(v)) |b| {
                patch.weld = triFromBool(b);
                return;
            }
            patch.weld_tolerance = try floatFlagValue(name, v);
            patch.weld = .on;
            return;
        }
        patch.weld = .on;
        if (idx.* + 1 < args.len and !starts(u8, args[idx.* + 1], "-")) {
            if (std.fmt.parseFloat(f32, args[idx.* + 1])) |f| {
                if (std.math.isFinite(f)) {
                    patch.weld_tolerance = f;
                    idx.* += 1;
                }
            } else |_| {}
        }
        return;
    }
    if (std.mem.eql(u8, name, "--no-weld")) {
        patch.weld = triFromBool(try boolFlagValue(name, inline_val, true));
        return;
    }
    if (std.mem.eql(u8, name, "--weld-tolerance")) {
        patch.weld_tolerance = try floatFlagValue(name, try flagValue(args, idx, name, inline_val));
        patch.weld = .on;
        return;
    }

    // --simplify / --simplify=<ratio> / --simplify <ratio> + knobs
    if (std.mem.eql(u8, name, "--simplify")) {
        if (inline_val) |v| {
            if (probeBoolStr(v)) |b| {
                patch.simplify = triFromBool(b);
                return;
            }
            patch.s_ratio = try ratioFlagValue(name, v);
            patch.simplify = .on;
            return;
        }
        patch.simplify = .on;
        if (idx.* + 1 < args.len and !starts(u8, args[idx.* + 1], "-")) {
            if (std.fmt.parseFloat(f32, args[idx.* + 1])) |_| {
                patch.s_ratio = try ratioFlagValue(name, args[idx.* + 1]);
                idx.* += 1;
            } else |_| {}
        }
        return;
    }
    if (std.mem.eql(u8, name, "--no-simplify")) {
        patch.simplify = triFromBool(try boolFlagValue(name, inline_val, true));
        return;
    }
    if (std.mem.eql(u8, name, "--simplify-ratio")) {
        patch.s_ratio = try ratioFlagValue(name, try flagValue(args, idx, name, inline_val));
        patch.simplify = .on;
        return;
    }
    if (std.mem.eql(u8, name, "--simplify-error")) {
        patch.s_error = try floatFlagValue(name, try flagValue(args, idx, name, inline_val));
        patch.simplify = .on;
        return;
    }
    if (std.mem.eql(u8, name, "--simplify-aggressive") or std.mem.eql(u8, name, "--aggressive")) {
        patch.s_aggressive = try boolFlagValue(name, inline_val, false);
        patch.simplify = .on;
        return;
    }
    if (std.mem.eql(u8, name, "--no-simplify-aggressive") or std.mem.eql(u8, name, "--no-aggressive")) {
        patch.s_aggressive = try boolFlagValue(name, inline_val, true);
        patch.simplify = .on;
        return;
    }
    if (std.mem.eql(u8, name, "--lock-borders")) {
        patch.s_lock_borders = try boolFlagValue(name, inline_val, false);
        patch.simplify = .on;
        return;
    }
    if (std.mem.eql(u8, name, "--no-lock-borders")) {
        patch.s_lock_borders = try boolFlagValue(name, inline_val, true);
        patch.simplify = .on;
        return;
    }
    if (std.mem.eql(u8, name, "--simplify-attributes")) {
        patch.s_use_attributes = try boolFlagValue(name, inline_val, false);
        patch.simplify = .on;
        return;
    }
    if (std.mem.eql(u8, name, "--no-simplify-attributes")) {
        patch.s_use_attributes = try boolFlagValue(name, inline_val, true);
        patch.simplify = .on;
        return;
    }
    if (std.mem.eql(u8, name, "--weight-normal")) {
        patch.s_weight_normal = try floatFlagValue(name, try flagValue(args, idx, name, inline_val));
        patch.simplify = .on;
        return;
    }
    if (std.mem.eql(u8, name, "--weight-uv")) {
        patch.s_weight_uv = try floatFlagValue(name, try flagValue(args, idx, name, inline_val));
        patch.simplify = .on;
        return;
    }

    // --textures / --textures=<format> / --textures <format> + knobs
    if (std.mem.eql(u8, name, "--textures")) {
        if (inline_val) |v| {
            if (probeBoolStr(v)) |b| {
                patch.textures = triFromBool(b);
                return;
            }
            patch.tex_format = lowerEnum(core.preset.TextureFormat, v) orelse {
                std.debug.print("optimize: {s}: expected auto, astc, bc7, etc1s or uastc, got '{s}'\n", .{ name, v });
                return error.BadFlag;
            };
            patch.textures = .on;
            return;
        }
        patch.textures = .on;
        // A following bare word (no path/dot — inputs are .glb/.gltf) is the
        // format; validate strictly so typos error instead of becoming inputs.
        if (idx.* + 1 < args.len and !starts(u8, args[idx.* + 1], "-") and
            std.mem.indexOfScalar(u8, args[idx.* + 1], '.') == null and
            std.mem.indexOfScalar(u8, args[idx.* + 1], '/') == null)
        {
            const f = lowerEnum(core.preset.TextureFormat, args[idx.* + 1]) orelse {
                std.debug.print("optimize: {s}: expected auto, astc, bc7, etc1s or uastc, got '{s}'\n", .{ name, args[idx.* + 1] });
                return error.BadFlag;
            };
            patch.tex_format = f;
            idx.* += 1;
        }
        return;
    }
    if (std.mem.eql(u8, name, "--no-textures")) {
        patch.textures = triFromBool(try boolFlagValue(name, inline_val, true));
        return;
    }
    if (std.mem.eql(u8, name, "--texture-format")) {
        const v = try flagValue(args, idx, name, inline_val);
        patch.tex_format = lowerEnum(core.preset.TextureFormat, v) orelse {
            std.debug.print("optimize: {s}: expected auto, astc, bc7, etc1s or uastc, got '{s}'\n", .{ name, v });
            return error.BadFlag;
        };
        patch.textures = .on;
        return;
    }
    if (std.mem.eql(u8, name, "--quality")) {
        patch.tex_quality = try intFlagValue(u8, name, try flagValue(args, idx, name, inline_val));
        patch.textures = .on;
        return;
    }
    if (std.mem.eql(u8, name, "--max-size") or std.mem.eql(u8, name, "--texture-size")) {
        patch.tex_max_size = try intFlagValue(u32, name, try flagValue(args, idx, name, inline_val));
        patch.textures = .on;
        return;
    }
    if (std.mem.eql(u8, name, "--rdo") or std.mem.eql(u8, name, "--rdo-lambda")) {
        patch.tex_rdo = try floatFlagValue(name, try flagValue(args, idx, name, inline_val));
        patch.textures = .on;
        return;
    }
    if (std.mem.eql(u8, name, "--mips") or std.mem.eql(u8, name, "--no-mips")) {
        patch.tex_mips = try boolFlagValue(name, inline_val, starts(u8, name, "--no-"));
        patch.textures = .on;
        return;
    }
    if (std.mem.eql(u8, name, "--normal-renormalize") or std.mem.eql(u8, name, "--normal-maps-renormalize") or
        std.mem.eql(u8, name, "--no-normal-renormalize") or std.mem.eql(u8, name, "--no-normal-maps-renormalize"))
    {
        patch.tex_renormalize = try boolFlagValue(name, inline_val, starts(u8, name, "--no-"));
        patch.textures = .on;
        return;
    }
    if (std.mem.eql(u8, name, "--supercompression")) {
        const v = try flagValue(args, idx, name, inline_val);
        patch.tex_supercompression = lowerEnum(core.preset.Supercompression, v) orelse {
            std.debug.print("optimize: {s}: expected none or zstd, got '{s}'\n", .{ name, v });
            return error.BadFlag;
        };
        patch.textures = .on;
        return;
    }
    if (std.mem.eql(u8, name, "--zstd") or std.mem.eql(u8, name, "--no-zstd")) {
        const b = try boolFlagValue(name, inline_val, starts(u8, name, "--no-"));
        patch.tex_supercompression = if (b) .zstd else .none;
        patch.textures = .on;
        return;
    }
    if (std.mem.eql(u8, name, "--reencode-ktx2") or std.mem.eql(u8, name, "--no-reencode-ktx2")) {
        patch.tex_reencode_ktx2 = try boolFlagValue(name, inline_val, starts(u8, name, "--no-"));
        patch.textures = .on;
        return;
    }
    if (std.mem.eql(u8, name, "--apply-rules") or std.mem.eql(u8, name, "--no-apply-rules")) {
        patch.tex_apply_rules = try boolFlagValue(name, inline_val, starts(u8, name, "--no-"));
        patch.textures = .on;
        return;
    }
    if (std.mem.eql(u8, name, "--skip-texture")) {
        const v = try flagValue(args, idx, name, inline_val);
        var ov: core.preset.TextureOverride = .{ .skip = true };
        if (starts(u8, v, "#")) {
            ov.image = intFlagValue(u32, name, v[1..]) catch return error.BadFlag;
        } else {
            ov.name = v;
        }
        patch.skip_textures.append(gpa, ov) catch return error.OutOfMemory;
        patch.textures = .on;
        return;
    }

    // Quantize knobs (imply --quantize)
    if (std.mem.eql(u8, name, "--position-bits")) {
        patch.q_position_bits = try intFlagValue(u5, name, try flagValue(args, idx, name, inline_val));
        patch.quantize = .on;
        return;
    }
    if (std.mem.eql(u8, name, "--uv-bits")) {
        patch.q_uv_bits = try intFlagValue(u5, name, try flagValue(args, idx, name, inline_val));
        patch.quantize = .on;
        return;
    }
    if (std.mem.eql(u8, name, "--normal-oct") or std.mem.eql(u8, name, "--no-normal-oct")) {
        patch.q_normal_oct = try boolFlagValue(name, inline_val, starts(u8, name, "--no-"));
        patch.quantize = .on;
        return;
    }
    if (std.mem.eql(u8, name, "--meshopt-compression") or std.mem.eql(u8, name, "--no-meshopt-compression")) {
        patch.q_meshopt_compression = try boolFlagValue(name, inline_val, starts(u8, name, "--no-"));
        patch.quantize = .on;
        return;
    }

    // Prune knobs (imply --prune). --strip-animations ensures the step
    // exists (a bare strip flag with no prune step used to no-op silently).
    if (std.mem.eql(u8, name, "--prune-unused-nodes") or std.mem.eql(u8, name, "--no-prune-unused-nodes")) {
        patch.prune_unused_nodes = try boolFlagValue(name, inline_val, starts(u8, name, "--no-"));
        patch.prune = .on;
        return;
    }
    if (std.mem.eql(u8, name, "--prune-unused-materials") or std.mem.eql(u8, name, "--no-prune-unused-materials")) {
        patch.prune_unused_materials = try boolFlagValue(name, inline_val, starts(u8, name, "--no-"));
        patch.prune = .on;
        return;
    }
    if (std.mem.eql(u8, name, "--prune-unused-textures") or std.mem.eql(u8, name, "--no-prune-unused-textures")) {
        patch.prune_unused_textures = try boolFlagValue(name, inline_val, starts(u8, name, "--no-"));
        patch.prune = .on;
        return;
    }
    if (std.mem.eql(u8, name, "--strip-animations")) {
        patch.prune_animations = !(try boolFlagValue(name, inline_val, false));
        patch.prune = .on;
        return;
    }
    if (std.mem.eql(u8, name, "--keep-animations")) {
        patch.prune_animations = try boolFlagValue(name, inline_val, false);
        patch.prune = .on;
        return;
    }

    // Dedup knobs (imply --dedup)
    if (std.mem.eql(u8, name, "--dedup-accessors") or std.mem.eql(u8, name, "--no-dedup-accessors")) {
        patch.dedup_accessors = try boolFlagValue(name, inline_val, starts(u8, name, "--no-"));
        patch.dedup = .on;
        return;
    }
    if (std.mem.eql(u8, name, "--dedup-meshes") or std.mem.eql(u8, name, "--no-dedup-meshes")) {
        patch.dedup_meshes = try boolFlagValue(name, inline_val, starts(u8, name, "--no-"));
        patch.dedup = .on;
        return;
    }
    if (std.mem.eql(u8, name, "--dedup-materials") or std.mem.eql(u8, name, "--no-dedup-materials")) {
        patch.dedup_materials = try boolFlagValue(name, inline_val, starts(u8, name, "--no-"));
        patch.dedup = .on;
        return;
    }

    // Animops knobs (imply --animops)
    if (std.mem.eql(u8, name, "--anim-epsilon")) {
        patch.a_epsilon = try floatFlagValue(name, try flagValue(args, idx, name, inline_val));
        patch.animops = .on;
        return;
    }
    if (std.mem.eql(u8, name, "--remove-constant-tracks") or std.mem.eql(u8, name, "--no-remove-constant-tracks")) {
        patch.a_remove_constant = try boolFlagValue(name, inline_val, starts(u8, name, "--no-"));
        patch.animops = .on;
        return;
    }
    if (std.mem.eql(u8, name, "--keep-constant-tracks")) {
        patch.a_remove_constant = try boolFlagValue(name, inline_val, true);
        patch.animops = .on;
        return;
    }

    return badFlag(name, "unknown option (try assetty -h)");
}

fn applyPatchToStep(a: std.mem.Allocator, step: *core.preset.Step, patch: *const FlagPatch) !void {
    switch (step.*) {
        .prune => |*p| {
            if (patch.prune_unused_nodes) |v| p.unused_nodes = v;
            if (patch.prune_unused_materials) |v| p.unused_materials = v;
            if (patch.prune_unused_textures) |v| p.unused_textures = v;
            if (patch.prune_animations) |v| p.animations = v;
        },
        .dedup => |*p| {
            if (patch.dedup_accessors) |v| p.accessors = v;
            if (patch.dedup_meshes) |v| p.meshes = v;
            if (patch.dedup_materials) |v| p.materials = v;
        },
        .weld => |*p| {
            if (patch.weld_tolerance) |v| p.tolerance = v;
        },
        .join => {},
        .textures => |*p| {
            if (patch.tex_format) |v| p.format = v;
            if (patch.tex_quality) |v| p.quality = v;
            if (patch.tex_rdo) |v| p.rdo_lambda = v;
            if (patch.tex_renormalize) |v| p.normal_maps_renormalize = v;
            if (patch.tex_mips) |v| p.generate_mips = v;
            if (patch.tex_max_size) |v| p.max_size = v;
            if (patch.tex_supercompression) |v| p.supercompression = v;
            if (patch.tex_apply_rules) |v| p.apply_rules = v;
            if (patch.tex_reencode_ktx2) |v| p.reencode_ktx2 = v;
            if (patch.skip_textures.items.len > 0) {
                const merged = try a.alloc(core.preset.TextureOverride, p.overrides.len + patch.skip_textures.items.len);
                @memcpy(merged[0..p.overrides.len], p.overrides);
                @memcpy(merged[p.overrides.len..], patch.skip_textures.items);
                p.overrides = merged;
            }
        },
        .quantize => |*p| {
            if (patch.q_position_bits) |v| p.position_bits = v;
            if (patch.q_uv_bits) |v| p.uv_bits = v;
            if (patch.q_normal_oct) |v| p.normal_oct = v;
            if (patch.q_meshopt_compression) |v| p.meshopt_compression = v;
        },
        .simplify => |*p| {
            if (patch.s_ratio) |v| p.target_ratio = v;
            if (patch.s_error) |v| p.error_tolerance = v;
            if (patch.s_aggressive) |v| p.aggressive = v;
            if (patch.s_lock_borders) |v| p.lock_borders = v;
            if (patch.s_use_attributes) |v| p.use_attributes = v;
            if (patch.s_weight_normal) |v| p.weight_normal = v;
            if (patch.s_weight_uv) |v| p.weight_uv = v;
        },
        .compress => {},
        .animops => |*p| {
            if (patch.a_remove_constant) |v| p.remove_constant_tracks = v;
            if (patch.a_epsilon) |v| p.epsilon = v;
        },
    }
}

fn stepOrderIndex(kind: core.preset.StepKind) usize {
    for (core.spec_json.step_order, 0..) |k, i| {
        if (k == kind) return i;
    }
    unreachable;
}

fn defaultStepFor(kind: core.preset.StepKind) core.preset.Step {
    return switch (kind) {
        .prune => .{ .prune = .{} },
        .dedup => .{ .dedup = .{} },
        .weld => .{ .weld = .{} },
        .join => .{ .join = .{} },
        .textures => .{ .textures = .{} },
        .quantize => .{ .quantize = .{} },
        .simplify => .{ .simplify = .{} },
        .compress => .{ .compress = .{} },
        .animops => .{ .animops = .{} },
    };
}

/// Merge flag patches into a base preset: `off` steps are removed, `on`
/// steps are patched in place or inserted (struct defaults + patches) at
/// their canonical position. The base preset is never mutated.
fn mergeStepFlags(a: std.mem.Allocator, base: core.preset.Preset, patch: *const FlagPatch) !core.preset.Preset {
    var steps: std.ArrayList(core.preset.Step) = .empty;
    defer steps.deinit(a);
    try steps.appendSlice(a, base.steps);

    for (core.spec_json.step_order) |kind| {
        switch (patch.tri(kind)) {
            .unset => {},
            .off => {
                for (steps.items, 0..) |s, si| {
                    if (std.meta.activeTag(s) == kind) {
                        _ = steps.orderedRemove(si);
                        break;
                    }
                }
            },
            .on => {
                var found: ?usize = null;
                for (steps.items, 0..) |s, si| {
                    if (std.meta.activeTag(s) == kind) {
                        found = si;
                        break;
                    }
                }
                if (found) |si| {
                    try applyPatchToStep(a, &steps.items[si], patch);
                } else {
                    var pos: usize = steps.items.len;
                    for (steps.items, 0..) |s, si| {
                        if (stepOrderIndex(std.meta.activeTag(s)) > stepOrderIndex(kind)) {
                            pos = si;
                            break;
                        }
                    }
                    var st = defaultStepFor(kind);
                    try applyPatchToStep(a, &st, patch);
                    try steps.insert(a, pos, st);
                }
            },
        }
    }

    var out = base;
    out.steps = try steps.toOwnedSlice(a);
    if (patch.target) |t| out.target = t;
    return out;
}

// ---------------------------------------------------------------------------
// update: check GitHub releases (signed manifest), optionally self-install
// ---------------------------------------------------------------------------
//
// The CLI twin of the app updater (app/src/update.zig). It cannot import
// that module: the CLI-only build (-Dapp=false) has no nanoui import, and
// the app module needs it only for its Release/newer helpers. The trust
// contract is identical and shared: manifest.json + detached Ed25519
// signature verified against the public key baked into core/update_key.zig
// BEFORE anything in the manifest is believed; the archive's sha256 comes
// from that signed manifest; the staged program must report the announced
// version before it is swapped over the running exe (copy beside it, then
// rename — on Windows the old exe is renamed aside first).

const upd_windows = builtin.os.tag == .windows;
const upd_curl = if (upd_windows) "C:\\Windows\\System32\\curl.exe" else "/usr/bin/curl";
const upd_tar = if (upd_windows) "C:\\Windows\\System32\\tar.exe" else "/usr/bin/tar";

fn updateAssetFor(os: []const u8, arch: []const u8) []const u8 {
    if (std.mem.eql(u8, os, "windows")) {
        if (std.mem.eql(u8, arch, "x64")) return "assetty-windows-x64.zip";
    } else if (std.mem.eql(u8, os, "macos")) {
        if (std.mem.eql(u8, arch, "arm64")) return "assetty-macos-arm64.zip";
        if (std.mem.eql(u8, arch, "x64")) return "assetty-macos-x64.zip";
    } else if (std.mem.eql(u8, os, "linux")) {
        if (std.mem.eql(u8, arch, "x64")) return "assetty-linux-x64.tar.gz";
        if (std.mem.eql(u8, arch, "arm64")) return "assetty-linux-arm64.tar.gz";
    }
    return "assetty-unknown";
}

fn updArchName() []const u8 {
    return switch (builtin.cpu.arch) {
        .aarch64 => "arm64",
        .x86_64 => "x64",
        else => @tagName(builtin.cpu.arch),
    };
}

/// `v0.1.0-dev` / `0.1.0+local` compare as `0.1.0`, like the app updater.
fn comparableVersion(v: []const u8) []const u8 {
    var s = v;
    if (s.len > 0 and (s[0] == 'v' or s[0] == 'V')) s = s[1..];
    var i: usize = 0;
    while (i < s.len and s[i] != '-' and s[i] != '+') : (i += 1) {}
    return s[0..i];
}

fn parseVersionParts(v: []const u8, out: *[8]u64) ?usize {
    const s = comparableVersion(v);
    if (s.len == 0) return null;
    var n: usize = 0;
    var cur: u64 = 0;
    var has_digit = false;
    var idx: usize = 0;
    while (true) {
        if (idx == s.len or s[idx] == '.') {
            if (!has_digit) return null;
            if (n < out.len) {
                out[n] = cur;
                n += 1;
            }
            cur = 0;
            has_digit = false;
            if (idx == s.len) break;
        } else {
            const c = s[idx];
            if (c < '0' or c > '9') return null;
            cur = std.math.mul(u64, cur, 10) catch return null;
            cur = std.math.add(u64, cur, c - '0') catch return null;
            has_digit = true;
        }
        idx += 1;
    }
    return n;
}

/// Dotted-numeric `latest > current`; garbage on either side never wins.
fn newerVersion(latest: []const u8, current: []const u8) bool {
    var la: [8]u64 = @splat(0);
    var ca: [8]u64 = @splat(0);
    _ = parseVersionParts(latest, &la) orelse return false;
    _ = parseVersionParts(current, &ca) orelse return false;
    for (0..8) |i| {
        if (la[i] != ca[i]) return la[i] > ca[i];
    }
    return false;
}

const ReleaseInfo = struct {
    version: []const u8,
    sha256: []const u8,
};

const UpdateError = error{ BadUpdate, OutOfMemory };

fn updFail(msg: []const u8) UpdateError {
    std.debug.print("update: {s}\n", .{msg});
    return error.BadUpdate;
}

/// `{"version":"0.4.0","files":{"<asset>":{"sha256":"<64 hex>"}}}` — the
/// release workflow's shape. Strings are duped into `a`; the parsed value
/// is freed here (callers pass an arena, but nothing may dangle).
fn parseReleaseManifest(a: std.mem.Allocator, text: []const u8, asset: []const u8) UpdateError!ReleaseInfo {
    var parsed = std.json.parseFromSlice(std.json.Value, a, text, .{}) catch return updFail("the release manifest is not valid JSON");
    defer parsed.deinit();
    const obj = switch (parsed.value) {
        .object => |o| o,
        else => return updFail("the release manifest is malformed"),
    };
    const version = switch (obj.get("version") orelse return updFail("the release manifest has no version")) {
        .string => |s| s,
        else => return updFail("the release manifest version is not a string"),
    };
    if (version.len == 0) return updFail("the release manifest version is empty");
    const files = switch (obj.get("files") orelse return updFail("the release manifest lists no files")) {
        .object => |o| o,
        else => return updFail("the release manifest files entry is malformed"),
    };
    const entry = switch (files.get(asset) orelse return updFail("the release has no asset for this platform")) {
        .object => |o| o,
        else => return updFail("the release manifest asset entry is malformed"),
    };
    const sha = switch (entry.get("sha256") orelse return updFail("the release manifest asset has no sha256")) {
        .string => |s| s,
        else => return updFail("the release manifest sha256 is not a string"),
    };
    var digest: [32]u8 = undefined;
    _ = std.fmt.hexToBytes(&digest, sha) catch return updFail("the release manifest sha256 is not 64 hex chars");
    return .{
        .version = try a.dupe(u8, version),
        .sha256 = try a.dupe(u8, sha),
    };
}

fn updRun(a: std.mem.Allocator, io: std.Io, argv: []const []const u8) ![]const u8 {
    const r = try std.process.run(a, io, .{ .argv = argv, .stdout_limit = .limited(1 << 20), .stderr_limit = .limited(1 << 20) });
    if (!r.term.success()) return error.CommandFailed;
    return r.stdout;
}

/// `file://` feeds (and bare paths) read straight off disk; anything else
/// goes through curl. HTTP >= 400 (curl exit 22) maps to FileNotFound so
/// a missing signature reads as "not signed", not a transport failure.
fn updFetchText(a: std.mem.Allocator, io: std.Io, url: []const u8) ![]const u8 {
    if (std.mem.startsWith(u8, url, "file://")) {
        return std.Io.Dir.cwd().readFileAlloc(io, url["file://".len..], a, .limited(1 << 20));
    }
    if (url.len > 0 and (url[0] == '/' or std.mem.startsWith(u8, url, "./") or std.mem.startsWith(u8, url, "../"))) {
        return std.Io.Dir.cwd().readFileAlloc(io, url, a, .limited(1 << 20));
    }
    const r = try std.process.run(a, io, .{ .argv = &.{ upd_curl, "-fsSL", "--max-time", "30", url }, .stdout_limit = .limited(1 << 20), .stderr_limit = .limited(1 << 20) });
    if (!r.term.success()) {
        switch (r.term) {
            .exited => |code| if (code == 22) return error.FileNotFound,
            else => {},
        }
        return error.CommandFailed;
    }
    return r.stdout;
}

fn updVerifyManifest(manifest: []const u8, signature: []const u8) UpdateError!void {
    const key = core.update_key.public_key_hex;
    if (key.len == 0) return updFail("this build has no release key, so it cannot trust any feed");
    const sig_trimmed = std.mem.trim(u8, signature, " \t\r\n");
    core.update_key.verify(key, manifest, sig_trimmed) catch |err| switch (err) {
        error.BadSignature, error.InvalidSignature => return updFail("the release manifest signature does not match this build's key"),
        error.InvalidKey => return updFail("this build has no release key, so it cannot trust any feed"),
        error.OutOfMemory => return error.OutOfMemory,
    };
}

/// One fetch of manifest + signature, verified before parsing. The
/// signature covers the exact manifest bytes.
fn updFetchVerified(a: std.mem.Allocator, io: std.Io, feed: []const u8, asset: []const u8) UpdateError!ReleaseInfo {
    const murl = try std.fmt.allocPrint(a, "{s}/manifest.json", .{feed});
    const manifest = updFetchText(a, io, murl) catch |err| {
        std.debug.print("update: fetching the release manifest failed ({s})\n", .{@errorName(err)});
        return error.BadUpdate;
    };
    const surl = try std.fmt.allocPrint(a, "{s}/manifest.json.sig", .{feed});
    const sig = updFetchText(a, io, surl) catch |err| switch (err) {
        error.FileNotFound => return updFail("the release manifest is not signed (manifest.json.sig is missing)"),
        else => {
            std.debug.print("update: fetching the manifest signature failed ({s})\n", .{@errorName(err)});
            return error.BadUpdate;
        },
    };
    try updVerifyManifest(manifest, sig);
    return parseReleaseManifest(a, manifest, asset);
}

fn updDownloadUrl(a: std.mem.Allocator, feed: []const u8, repo: []const u8, version: []const u8, asset: []const u8) ![]const u8 {
    if (std.mem.startsWith(u8, feed, "https://github.com/")) {
        return std.fmt.allocPrint(a, "https://github.com/{s}/releases/download/v{s}/{s}", .{ repo, version, asset });
    }
    return std.fmt.allocPrint(a, "{s}/{s}", .{ feed, asset });
}

fn updDownload(a: std.mem.Allocator, io: std.Io, url: []const u8, dst: []const u8) !void {
    if (std.mem.startsWith(u8, url, "file://")) {
        _ = std.Io.Dir.cwd().updateFile(io, url["file://".len..], std.Io.Dir.cwd(), dst, .{ .replace = true }) catch return error.DownloadFailed;
        return;
    }
    _ = try updRun(a, io, &.{ upd_curl, "-fsSL", "--max-time", "900", "-o", dst, url });
}

/// Streams SHA-256 (release archives are tens of MB; a hostile feed must
/// not make us allocate the whole file). False = mismatch or unreadable.
fn updShaMatches(io: std.Io, path: []const u8, want_hex: []const u8) bool {
    const file = std.Io.Dir.cwd().openFile(io, path, .{}) catch return false;
    defer file.close(io);
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    // The reader's internal buffer and the read target must NOT alias:
    // readSliceShort memcpy's out of the reader buffer, so a shared array
    // overlaps itself after the first block and silently corrupts the hash
    // (in ReleaseFast the @memcpy alias panic is compiled out).
    var rbuf: [64 * 1024]u8 = undefined;
    var buf: [64 * 1024]u8 = undefined;
    var reader = file.reader(io, &rbuf);
    while (true) {
        const n = reader.interface.readSliceShort(&buf) catch return false;
        if (n == 0) break;
        hasher.update(buf[0..n]);
    }
    var digest: [32]u8 = undefined;
    hasher.final(&digest);
    return std.ascii.eqlIgnoreCase(&std.fmt.bytesToHex(digest, .lower), want_hex);
}

/// Extraction hardening mirrors the app updater: no `-P` (absolute/`..`
/// members refused by the tools), and the extracted tree may contain only
/// regular files and directories — no symlink smuggling a program in.
fn updUnpack(a: std.mem.Allocator, io: std.Io, archive: []const u8, dst: []const u8) !void {
    if (std.mem.endsWith(u8, archive, ".tar.gz") or std.mem.endsWith(u8, archive, ".tgz") or upd_windows) {
        _ = try updRun(a, io, &.{ upd_tar, "-xf", archive, "-C", dst, "--no-same-owner", "--no-same-permissions" });
    } else {
        _ = try updRun(a, io, &.{ "/usr/bin/unzip", "-q", "-o", archive, "-d", dst });
    }
    var dir = try std.Io.Dir.cwd().openDir(io, dst, .{ .iterate = true });
    defer dir.close(io);
    var walker = try dir.walk(a);
    defer walker.deinit();
    while (try walker.next(io)) |e| {
        switch (e.kind) {
            .file, .directory => {},
            else => return error.UnsafeArchiveEntry,
        }
    }
}

fn updFindProgram(a: std.mem.Allocator, io: std.Io, root: []const u8, name: []const u8) ![]const u8 {
    var dir = try std.Io.Dir.cwd().openDir(io, root, .{ .iterate = true });
    defer dir.close(io);
    var walker = try dir.walk(a);
    defer walker.deinit();
    while (try walker.next(io)) |e| {
        if (e.kind == .file and std.mem.eql(u8, e.basename, name)) return std.fs.path.join(a, &.{ root, e.path });
    }
    return error.NoProgram;
}

fn updCheckStaged(a: std.mem.Allocator, io: std.Io, staged: []const u8, version: []const u8) !void {
    const said = try updRun(a, io, &.{ staged, "--version" });
    if (std.mem.indexOf(u8, said, comparableVersion(version)) == null) return error.WrongVersion;
}

extern "kernel32" fn MoveFileExW(from: [*:0]const u16, to: [*:0]const u16, flags: u32) callconv(.winapi) i32;

fn updMoveFile(a: std.mem.Allocator, from: []const u8, to: []const u8) !void {
    const f = try std.unicode.utf8ToUtf16LeAllocZ(a, from);
    defer a.free(f);
    const t = try std.unicode.utf8ToUtf16LeAllocZ(a, to);
    defer a.free(t);
    if (MoveFileExW(f, t, 1) == 0) return error.FileBusy; // MOVEFILE_REPLACE_EXISTING
}

/// Copy the staged program beside `exe`, then rename over it. On Windows
/// a running .exe cannot be replaced but can be renamed aside first.
fn updSwapOver(a: std.mem.Allocator, io: std.Io, staged: []const u8, exe: []const u8) !void {
    const cwd = std.Io.Dir.cwd();
    const tid = std.Thread.getCurrentId();
    const fresh = try std.fmt.allocPrint(a, "{s}.new-{d}", .{ exe, tid });
    defer a.free(fresh);
    const data = try cwd.readFileAlloc(io, staged, a, .limited(1 << 30));
    defer a.free(data);
    const perms: std.Io.File.Permissions = if (upd_windows) .default_file else .fromMode(0o755);
    try cwd.writeFile(io, .{ .sub_path = fresh, .data = data, .flags = .{ .permissions = perms } });
    errdefer cwd.deleteFile(io, fresh) catch {};
    if (!upd_windows) return std.Io.Dir.renameAbsolute(fresh, exe, io);
    const old = try std.fmt.allocPrint(a, "{s}.old-{d}", .{ exe, tid });
    defer a.free(old);
    try updMoveFile(a, exe, old);
    updMoveFile(a, fresh, exe) catch |err| {
        updMoveFile(a, old, exe) catch {};
        return err;
    };
}

fn updEnv(a: std.mem.Allocator, name: [*:0]const u8) ?[]const u8 {
    const v = std.c.getenv(name) orelse return null;
    const s = std.mem.span(v);
    if (s.len == 0) return null;
    return a.dupe(u8, s) catch null;
}

/// Writable base for update staging: $ASSETTY_CACHE_DIR, then
/// $XDG_CACHE_HOME / ~/.cache (~/Library/Caches on macOS), else the dev
/// `.zig-cache/assetty-app` next to the cwd.
fn updCacheBase(a: std.mem.Allocator) ![]const u8 {
    if (updEnv(a, "ASSETTY_CACHE_DIR")) |v| return v;
    if (builtin.os.tag != .windows) {
        if (updEnv(a, "XDG_CACHE_HOME")) |v| return std.fmt.allocPrint(a, "{s}/assetty", .{v});
    }
    if (updEnv(a, "HOME")) |home| {
        if (builtin.os.tag == .macos) return std.fmt.allocPrint(a, "{s}/Library/Caches/assetty", .{home});
        if (upd_windows) {
            if (updEnv(a, "LOCALAPPDATA")) |la| return std.fmt.allocPrint(a, "{s}/assetty", .{la});
            return std.fmt.allocPrint(a, "{s}/AppData/Local/assetty", .{home});
        }
        return std.fmt.allocPrint(a, "{s}/.cache/assetty", .{home});
    }
    return a.dupe(u8, ".zig-cache/assetty-app");
}

/// Download → sha256 → unpack → staged `--version` → swap over `exe`.
/// The staging dir is removed on every outcome; failures leave `exe`
/// untouched (the swap is the last step).
fn updInstall(a: std.mem.Allocator, io: std.Io, feed: []const u8, repo: []const u8, asset: []const u8, exe: []const u8, release: ReleaseInfo) UpdateError!void {
    const cache = try updCacheBase(a);
    const dir = try std.fmt.allocPrint(a, "{s}{c}updates{c}{s}", .{ cache, std.fs.path.sep, std.fs.path.sep, release.version });
    std.Io.Dir.cwd().deleteTree(io, dir) catch {};
    std.Io.Dir.cwd().createDirPath(io, dir) catch return updFail("cannot create the update cache directory (set ASSETTY_CACHE_DIR to a writable path)");
    defer std.Io.Dir.cwd().deleteTree(io, dir) catch {};

    const url = try updDownloadUrl(a, feed, repo, release.version, asset);
    const archive = try std.fmt.allocPrint(a, "{s}{c}{s}", .{ dir, std.fs.path.sep, asset });
    updDownload(a, io, url, archive) catch {
        std.debug.print("update: downloading {s} failed (network or curl missing?)\n", .{url});
        return error.BadUpdate;
    };
    if (!updShaMatches(io, archive, release.sha256)) {
        return updFail("the downloaded archive does not match the signed manifest (checksum mismatch)");
    }

    const unpacked = try std.fmt.allocPrint(a, "{s}{c}unpacked", .{ dir, std.fs.path.sep });
    std.Io.Dir.cwd().createDirPath(io, unpacked) catch return updFail("cannot create the unpack directory");
    updUnpack(a, io, archive, unpacked) catch return updFail("unpacking the release archive failed");
    std.Io.Dir.cwd().deleteFile(io, archive) catch {};

    const staged = updFindProgram(a, io, unpacked, std.fs.path.basename(exe)) catch {
        return updFail("the release archive contains no assetty program");
    };
    updCheckStaged(a, io, staged, release.version) catch {
        std.debug.print("update: the staged program does not report version {s}; refusing to install\n", .{release.version});
        return error.BadUpdate;
    };
    updSwapOver(a, io, staged, exe) catch |err| {
        std.debug.print("update: installing over {s} failed ({s}); the verified download is at {s}\n", .{ exe, @errorName(err), url });
        return error.BadUpdate;
    };
}

const update_usage =
    \\assetty update — check for a newer release (and optionally install it)
    \\
    \\Usage:
    \\  assetty update [--check] [--json] [--feed <url|path>]
    \\  assetty update check [--json] [--feed <url|path>]
    \\
    \\--check (or positional `check`) only reports; bare `update` downloads the
    \\new archive, verifies the Ed25519-signed manifest and the archive sha256,
    \\checks the staged binary reports the new version, then replaces this
    \\binary. --feed overrides the release feed (file:// dir for staging).
    \\Exit codes: 0 ok (also when up to date / update available in --check), 2 error.
;

fn cmdUpdate(init: std.process.Init, args: []const []const u8) !u8 {
    const gpa = init.gpa;
    const io = init.io;

    var check_only = false;
    var as_json = false;
    var feed_arg: ?[]const u8 = null;

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "--check") or std.mem.eql(u8, a, "check")) {
            check_only = true;
        } else if (std.mem.eql(u8, a, "--json")) {
            as_json = true;
        } else if (std.mem.eql(u8, a, "--feed")) {
            i += 1;
            if (i >= args.len) {
                std.debug.print("update: --feed needs a url or path\n", .{});
                return 2;
            }
            feed_arg = args[i];
        } else if (std.mem.startsWith(u8, a, "--feed=")) {
            feed_arg = a["--feed=".len..];
            if (feed_arg.?.len == 0) {
                std.debug.print("update: --feed needs a url or path\n", .{});
                return 2;
            }
        } else if (std.mem.eql(u8, a, "--help") or std.mem.eql(u8, a, "-h") or std.mem.eql(u8, a, "help")) {
            var stdout_buf: [4096]u8 = undefined;
            var wtr = std.Io.File.stdout().writer(io, &stdout_buf);
            try wtr.interface.print("{s}\n", .{update_usage});
            try wtr.interface.flush();
            return 0;
        } else if (std.mem.startsWith(u8, a, "-")) {
            std.debug.print("update: unknown option '{s}' (try assetty update --help)\n", .{a});
            return 2;
        } else {
            std.debug.print("update: unexpected argument '{s}'\n", .{a});
            return 2;
        }
    }

    const asset = updateAssetFor(@tagName(builtin.os.tag), updArchName());
    if (std.mem.eql(u8, asset, "assetty-unknown")) {
        std.debug.print("update: no release asset for this platform ({s}/{s})\n", .{ @tagName(builtin.os.tag), updArchName() });
        return 2;
    }

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    const feed: []const u8 = if (feed_arg) |f| blk: {
        if (std.mem.startsWith(u8, f, "file://") or std.mem.startsWith(u8, f, "http://") or std.mem.startsWith(u8, f, "https://")) break :blk f;
        break :blk try std.fmt.allocPrint(a, "file://{s}", .{f});
    } else try std.fmt.allocPrint(a, "https://github.com/{s}/releases/latest/download", .{config.repo});

    const release = updFetchVerified(a, io, feed, asset) catch |err| switch (err) {
        error.BadUpdate => return 2,
        else => |e| return e,
    };
    const available = newerVersion(release.version, config.version);
    const download_url = try updDownloadUrl(a, feed, config.repo, release.version, asset);
    const notes_url = try std.fmt.allocPrint(a, "https://github.com/{s}/releases/tag/v{s}", .{ config.repo, release.version });

    var installed = false;
    if (available and !check_only) {
        const exe = try std.process.executablePathAlloc(io, a);
        updInstall(a, io, feed, config.repo, asset, exe, release) catch |err| switch (err) {
            error.BadUpdate => return 2,
            else => |e| return e,
        };
        installed = true;
    }

    var stdout_buf: [64 * 1024]u8 = undefined;
    var wtr = std.Io.File.stdout().writer(io, &stdout_buf);
    const w = &wtr.interface;
    if (as_json) {
        try w.writeAll("{\n  \"current\": ");
        try jsonStr(w, config.version);
        try w.writeAll(",\n  \"latest\": ");
        try jsonStr(w, release.version);
        try w.print(",\n  \"available\": {s},\n  \"asset\": ", .{if (available) "true" else "false"});
        try jsonStr(w, asset);
        try w.writeAll(",\n  \"download_url\": ");
        try jsonStr(w, download_url);
        try w.writeAll(",\n  \"notes_url\": ");
        try jsonStr(w, notes_url);
        try w.print(",\n  \"mode\": \"{s}\",\n  \"installed\": {s}\n}}\n", .{ if (check_only) "check" else "update", if (installed) "true" else "false" });
    } else if (installed) {
        try w.print("updated assetty {s} -> {s}\n", .{ config.version, release.version });
    } else if (available) {
        try w.print("update available: assetty {s} -> {s}\n", .{ config.version, release.version });
        try w.print("  asset: {s}\n  notes: {s}\n", .{ asset, notes_url });
        if (check_only) try w.writeAll("run 'assetty update' to install it\n");
    } else {
        try w.print("assetty {s} is up to date (latest {s})\n", .{ config.version, release.version });
    }
    try w.flush();
    return 0;
}

fn cmdOptimize(init: std.process.Init, args: []const []const u8) !u8 {
    const gpa = init.gpa;
    const io = init.io;

    var inputs: std.ArrayList([]const u8) = .empty;
    var preset_spec: ?[]const u8 = null;
    var out_arg: ?[]const u8 = null;
    var out_dir_arg: ?[]const u8 = null;
    var report_arg: ?[]const u8 = null;
    var linear = false;
    var normal_map = false;
    var patch: FlagPatch = .{};
    defer patch.skip_textures.deinit(gpa);

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "--preset") or std.mem.eql(u8, a, "-p")) {
            i += 1;
            if (i >= args.len) {
                std.debug.print("optimize: {s} needs a value\n", .{a});
                return 2;
            }
            preset_spec = args[i];
        } else if (std.mem.startsWith(u8, a, "--preset=")) {
            preset_spec = a["--preset=".len..];
        } else if (std.mem.eql(u8, a, "-o") or std.mem.eql(u8, a, "--out")) {
            i += 1;
            if (i >= args.len) {
                std.debug.print("optimize: {s} needs a file\n", .{a});
                return 2;
            }
            out_arg = args[i];
        } else if (std.mem.startsWith(u8, a, "--out=")) {
            out_arg = a["--out=".len..];
        } else if (std.mem.eql(u8, a, "--out-dir")) {
            i += 1;
            if (i >= args.len) {
                std.debug.print("optimize: --out-dir needs a directory\n", .{});
                return 2;
            }
            out_dir_arg = args[i];
        } else if (std.mem.startsWith(u8, a, "--out-dir=")) {
            out_dir_arg = a["--out-dir=".len..];
        } else if (std.mem.eql(u8, a, "--report")) {
            i += 1;
            if (i >= args.len) {
                std.debug.print("optimize: --report needs a file\n", .{});
                return 2;
            }
            report_arg = args[i];
        } else if (std.mem.startsWith(u8, a, "--report=")) {
            report_arg = a["--report=".len..];
        } else if (parseImageFlag(a)) |f| {
            // Image-only colour-space switches: bool conventions match the
            // step flags (bare, --no-x, --x=true/false) but imply no step.
            const eq_at = std.mem.indexOfScalar(u8, a, '=');
            const name = if (eq_at) |p| a[0..p] else a;
            const value = boolFlagValue(name, f.inline_val, f.negate) catch return 2;
            switch (f.name) {
                .linear => linear = value,
                .normal_map => normal_map = value,
            }
        } else if (std.mem.startsWith(u8, a, "--")) {
            const eq_at = std.mem.indexOfScalar(u8, a, '=');
            const name = if (eq_at) |p| a[0..p] else a;
            const inline_val: ?[]const u8 = if (eq_at) |p| a[p + 1 ..] else null;
            parseStepFlag(gpa, args, &i, name, inline_val, &patch) catch |err| switch (err) {
                error.BadFlag => return 2,
                else => |e| return e,
            };
        } else if (!std.mem.startsWith(u8, a, "-")) {
            try inputs.append(gpa, a);
        } else {
            std.debug.print("optimize: unknown option '{s}' (try assetty -h)\n", .{a});
            return 2;
        }
    }

    if (inputs.items.len == 0) {
        std.debug.print("optimize: missing <file.glb|gltf|png|jpg|jpeg|webp>\n", .{});
        return 2;
    }
    if (inputs.items.len > 1 and out_arg != null) {
        std.debug.print("optimize: -o/--out takes a single input; use --out-dir for batch\n", .{});
        return 2;
    }
    // Images alone have an implicit textures step (with defaults), so the
    // missing-steps error below must not fire. A mixed batch still needs steps.
    var all_images = true;
    for (inputs.items) |ip| {
        if (!isImagePath(ip)) {
            all_images = false;
            break;
        }
    }
    if (!imageFlagsAllowed(inputs.items, linear, normal_map)) {
        std.debug.print("optimize: --linear/--normal-map apply to image inputs only\n", .{});
        return 2;
    }
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    // Batch validation before any file work: two images with one output path
    // would silently overwrite each other. No out dir, report or output file.
    if (inputs.items.len > 1) {
        if (try findImageOutputCollision(a, inputs.items, out_dir_arg)) |col| {
            std.debug.print("optimize: image inputs collide on output {s}: {s}, {s}\n", .{ col.out_path, col.first, col.second });
            return 2;
        }
    }
    // Single input: check the output's parent before loading the input, so a
    // missing directory is not reported as a problem with the source file.
    if (inputs.items.len == 1) {
        const out_path = out_arg orelse try defaultOutPath(a, inputs.items[0]);
        const out_dir = std.fs.path.dirname(out_path) orelse ".";
        if (std.Io.Dir.cwd().statFile(io, out_dir, .{})) |st| {
            if (st.kind != .directory) {
                std.debug.print("optimize: output directory is not a directory: {s}\n", .{out_dir});
                return 2;
            }
        } else |err| switch (err) {
            error.FileNotFound => {
                std.debug.print("optimize: output directory does not exist: {s}\n", .{out_dir});
                return 2;
            },
            error.NotDir => {
                std.debug.print("optimize: output directory is not a directory: {s}\n", .{out_dir});
                return 2;
            },
            else => {}, // other stat failures: let the write surface the real error
        }
        if (std.Io.Dir.cwd().statFile(io, out_path, .{})) |st| {
            if (st.kind == .directory) {
                std.debug.print("optimize: output path is a directory: {s}\n", .{out_path});
                return 2;
            }
        } else |_| {} // not found (normal) or unstatable: the write decides
    }

    // Base preset: --preset if given; else a flags-only pipeline built from
    // exactly the steps the flags named (struct defaults + patches); else a
    // bare --target means that platform's built-in preset.
    const base: core.preset.Preset = if (preset_spec) |spec| blk: {
        var detail: []const u8 = "";
        break :blk resolvePreset(io, a, spec, &detail) catch |err| switch (err) {
            error.UnknownPreset => {
                std.debug.print("optimize: unknown preset '{s}' (expected mobile/desktop/web, a .zon file or a .json spec)\n", .{spec});
                return 2;
            },
            error.OutOfMemory => return err,
            else => |e| {
                if (detail.len > 0) {
                    std.debug.print("optimize: preset '{s}': {s} ('{s}')\n", .{ spec, @errorName(e), detail });
                } else {
                    std.debug.print("optimize: preset '{s}': {s}\n", .{ spec, @errorName(e) });
                }
                return 2;
            },
        };
    } else if (patch.anyStep()) blk: {
        break :blk core.preset.Preset{
            .name = "flags",
            .target = patch.target orelse .desktop,
            .steps = &.{},
        };
    } else if (patch.target) |t| blk: {
        break :blk core.preset.platformDefaults(t);
    } else if (all_images) blk: {
        // A lone image still has one step: textures with struct defaults.
        break :blk core.preset.Preset{ .name = "images", .target = .desktop, .steps = &.{.{ .textures = .{} }} };
    } else {
        std.debug.print("optimize: missing --preset <name|path.zon|path.json> or step flags (e.g. --textures etc1s --quantize)\n", .{});
        return 2;
    };

    const p = try mergeStepFlags(a, base, &patch);
    if (p.steps.len == 0 and !all_images) {
        std.debug.print("optimize: no steps selected (pass --preset or step flags like --prune --textures --quantize)\n", .{});
        return 2;
    }

    // Explicit flags replace the filename guess; --normal-map wins if both.
    const image_overrides: core.runner.ImageOverrides = if (normal_map)
        .{ .normal_map = true }
    else if (linear)
        .{ .srgb = false, .normal_map = false }
    else
        .{};
    if (inputs.items.len == 1) {
        return runSingle(init, a, inputs.items[0], out_arg, report_arg, p, image_overrides);
    }
    return runBatch(init, a, inputs.items, out_dir_arg, report_arg, p, image_overrides);
}

/// One file: the historical behaviour for glTF (`<stem>.opt.glb`), and the
/// image path (`<stem>.ktx2`). `out_override` is `-o/--out`, used verbatim.
fn runSingle(
    init: std.process.Init,
    a: std.mem.Allocator,
    file_path: []const u8,
    out_override: ?[]const u8,
    report_arg: ?[]const u8,
    p: core.preset.Preset,
    image_overrides: core.runner.ImageOverrides,
) !u8 {
    const io = init.io;
    const image = isImagePath(file_path);
    const out_path = out_override orelse try defaultOutPath(a, file_path);
    if (std.mem.eql(u8, out_path, file_path)) {
        std.debug.print("optimize: refusing to overwrite input {s}\n", .{file_path});
        return 2;
    }

    const opts: core.runner.Options = .{ .preset = p, .out_path = out_path, .image_overrides = image_overrides };
    const rep = (if (image)
        core.runner.runImage(io, a, file_path, opts)
    else
        core.runner.run(io, a, file_path, opts)) catch |err| {
        reportRunErr(io, file_path, out_path, err, image);
        return 2;
    };

    var stdout_buf: [64 * 1024]u8 = undefined;
    var wtr = std.Io.File.stdout().writer(io, &stdout_buf);
    const w = &wtr.interface;
    try printOptimizeHuman(w, file_path, out_path, p, rep);
    try w.flush();
    warnFailedSteps(file_path, rep);

    if (report_arg) |rp| {
        const doc = try renderSingleReport(a, file_path, out_path, p, rep);
        std.Io.Dir.cwd().writeFile(io, .{ .sub_path = rp, .data = doc }) catch |err| {
            std.debug.print("optimize: report {s}: {s}\n", .{ rp, @errorName(err) });
            return 2;
        };
    }

    return 0;
}

/// A step that ran but failed (the textures could not be encoded, for
/// example) leaves a valid file on disk, but not the one the preset asked
/// for. Say so on stderr: stdout carries the report, stderr carries the
/// warning a script or a human notices.
fn warnFailedSteps(file_path: []const u8, rep: core.runner.Report) void {
    for (rep.steps) |st| {
        if (!st.failed) continue;
        std.debug.print("optimize: {s}: step '{s}' failed ({s}) — the output was written, but not as the preset asked\n", .{ file_path, st.kind, st.note });
    }
}

/// Many files: each runs from its own source into `--out-dir` (or the input's
/// directory) as `<stem>.opt.glb` (`<stem>.ktx2` for images). Failures are
/// collected and reported, the rest of the batch still runs; the exit code is
/// 0 only when all succeed.
fn runBatch(
    init: std.process.Init,
    a: std.mem.Allocator,
    inputs: []const []const u8,
    out_dir_arg: ?[]const u8,
    report_arg: ?[]const u8,
    p: core.preset.Preset,
    image_overrides: core.runner.ImageOverrides,
) !u8 {
    const io = init.io;
    if (out_dir_arg) |d| {
        std.Io.Dir.cwd().createDirPath(io, d) catch |err| {
            std.debug.print("optimize: out dir {s}: {s}\n", .{ d, @errorName(err) });
            return 2;
        };
    }

    var entries: std.ArrayList([]const u8) = .empty;
    var succeeded: usize = 0;
    var failed: usize = 0;
    var total_secs: f64 = 0;

    var stdout_buf: [64 * 1024]u8 = undefined;
    var wtr = std.Io.File.stdout().writer(io, &stdout_buf);
    const w = &wtr.interface;

    for (inputs) |file_path| {
        const out_path = batchOutPath(a, file_path, out_dir_arg) catch |err| {
            std.debug.print("optimize: {s}: {s}\n", .{ file_path, @errorName(err) });
            try entries.append(a, try renderErrorEntry(a, file_path, @errorName(err)));
            failed += 1;
            continue;
        };
        if (std.mem.eql(u8, out_path, file_path)) {
            std.debug.print("optimize: {s}: refusing to overwrite input\n", .{file_path});
            try entries.append(a, try renderErrorEntry(a, file_path, "OutputIsInput"));
            failed += 1;
            continue;
        }
        const image = isImagePath(file_path);
        const opts: core.runner.Options = .{ .preset = p, .out_path = out_path, .image_overrides = image_overrides };
        const rep = (if (image)
            core.runner.runImage(io, a, file_path, opts)
        else
            core.runner.run(io, a, file_path, opts)) catch |err| {
            reportRunErr(io, file_path, out_path, err, image);
            try entries.append(a, try renderErrorEntry(a, file_path, @errorName(err)));
            failed += 1;
            continue;
        };
        try printOptimizeHuman(w, file_path, out_path, p, rep);
        warnFailedSteps(file_path, rep);
        try entries.append(a, try renderSingleReport(a, file_path, out_path, p, rep));
        succeeded += 1;
        total_secs += rep.total_secs;
    }
    try w.print("{d} ok, {d} failed\n", .{ succeeded, failed });
    try w.flush();

    if (report_arg) |rp| {
        var aw: std.Io.Writer.Allocating = .init(a);
        errdefer aw.deinit();
        const jw = &aw.writer;
        try jw.print("{{\n  \"count\": {d},\n  \"succeeded\": {d},\n  \"failed\": {d},\n  \"total_secs\": {d:.3},\n  \"files\": [", .{
            inputs.len, succeeded, failed, total_secs,
        });
        for (entries.items, 0..) |doc, idx| {
            if (idx > 0) try jw.writeByte(',');
            try jw.writeByte('\n');
            try jw.writeAll("    ");
            for (doc) |ch| {
                try jw.writeByte(ch);
                if (ch == '\n') try jw.writeAll("    ");
            }
        }
        try jw.writeAll("\n  ]\n}\n");
        std.Io.Dir.cwd().writeFile(io, .{ .sub_path = rp, .data = aw.written() }) catch |err| {
            std.debug.print("optimize: report {s}: {s}\n", .{ rp, @errorName(err) });
            return 2;
        };
    }

    return if (failed == 0) 0 else 2;
}

// ---------------------------------------------------------------------------
// Tests (pure helpers + report shapes; end-to-end runs go through the binary)
// ---------------------------------------------------------------------------

const testing = std.testing;

test "batch out path uses the input dir and the .opt stem" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try testing.expectEqualStrings("models/box.opt.glb", try batchOutPath(a, "models/box.glb", null));
    try testing.expectEqualStrings("box.opt.glb", try batchOutPath(a, "box.glb", null));
    try testing.expectEqualStrings("/tmp/batch/box.opt.glb", try batchOutPath(a, "models/box.glb", "/tmp/batch"));
    try testing.expectEqualStrings("model.opt.glb", try batchOutPath(a, ".glb", null));
}

test "image batch out path uses the .ktx2 stem" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try testing.expectEqualStrings("icons/atlas.ktx2", try batchOutPath(a, "icons/atlas.png", null));
    try testing.expectEqualStrings("/tmp/batch/atlas.ktx2", try batchOutPath(a, "icons/atlas.PNG", "/tmp/batch"));
    try testing.expectEqualStrings("/tmp/batch/a.ktx2", try batchOutPath(a, "a.jpeg", "/tmp/batch"));
    try testing.expectEqualStrings("model.ktx2", try batchOutPath(a, ".webp", null));
    // Single mode uses the same stem for images (glTF naming stays untouched).
    try testing.expectEqualStrings("model", outStem(".webp"));
    try testing.expectEqualStrings("atlas", outStem("atlas.png"));
    // glTF inputs keep the old naming.
    try testing.expectEqualStrings("icons/atlas.opt.glb", try batchOutPath(a, "icons/atlas.gltf", null));
}

test "parseImageFlag matches exact image switch names only" {
    const cases = [_]struct { arg: []const u8, name: ImageFlagName, negate: bool, inline_val: ?[]const u8 }{
        .{ .arg = "--linear", .name = .linear, .negate = false, .inline_val = null },
        .{ .arg = "--linear=true", .name = .linear, .negate = false, .inline_val = "true" },
        .{ .arg = "--linear=false", .name = .linear, .negate = false, .inline_val = "false" },
        .{ .arg = "--no-linear", .name = .linear, .negate = true, .inline_val = null },
        .{ .arg = "--normal-map", .name = .normal_map, .negate = false, .inline_val = null },
        .{ .arg = "--normal-map=true", .name = .normal_map, .negate = false, .inline_val = "true" },
        .{ .arg = "--no-normal-map=false", .name = .normal_map, .negate = true, .inline_val = "false" },
    };
    for (cases) |c| {
        const f = parseImageFlag(c.arg) orelse return error.TestUnexpectedResult;
        try testing.expectEqual(c.name, f.name);
        try testing.expectEqual(c.negate, f.negate);
        try testing.expectEqual(c.inline_val, f.inline_val);
    }
    try testing.expect(parseImageFlag("--linearx") == null);
    try testing.expect(parseImageFlag("--normal-maps-renormalize") == null);
    try testing.expect(parseImageFlag("--no-normal-maps-renormalize") == null);
    // Bad inline values reach the shared bool parser, which rejects them.
    const bad = parseImageFlag("--linear=yes").?;
    try testing.expectEqualStrings("yes", bad.inline_val.?);
    try testing.expectError(error.BadFlag, boolFlagValue("--linear", bad.inline_val, bad.negate));
}

test "image-only colour flags reject mixed inputs" {
    const imgs = [_][]const u8{ "texture.png", "src/in.webp" };
    try testing.expect(imageFlagsAllowed(&imgs, true, false));
    try testing.expect(imageFlagsAllowed(&imgs, false, true));
    try testing.expect(imageFlagsAllowed(&imgs, true, true));
    try testing.expect(imageFlagsAllowed(&imgs, false, false));

    const mixed = [_][]const u8{ "texture.png", "model.glb" };
    try testing.expect(!imageFlagsAllowed(&mixed, true, false));
    try testing.expect(!imageFlagsAllowed(&mixed, false, true));
    try testing.expect(imageFlagsAllowed(&mixed, false, false));
}

test "default single output uses the shared image/glTF stems" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try testing.expectEqualStrings("atlas.ktx2", try defaultOutPath(a, "icons/atlas.png"));
    try testing.expectEqualStrings("model.ktx2", try defaultOutPath(a, ".webp"));
    try testing.expectEqualStrings("box.opt.glb", try defaultOutPath(a, "models/box.glb"));
}

test "isImagePath recognizes png/jpeg/webp, not glTF or KTX2" {
    try testing.expect(isImagePath("atlas.png"));
    try testing.expect(isImagePath("icons/atlas.webp"));
    try testing.expect(isImagePath("a.jpg"));
    try testing.expect(isImagePath("a.JPEG"));
    try testing.expect(isImagePath("/tmp/dir/ATLAS.PNG"));
    try testing.expect(isImagePath(".webp")); // dotfile: no stem, but still an image
    try testing.expect(!isImagePath("box.glb"));
    try testing.expect(!isImagePath("box.gltf"));
    try testing.expect(!isImagePath("out.ktx2"));
    try testing.expect(!isImagePath("no-extension"));
}

test "image batch output collisions are detected, glTF inputs ignored" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // Different extensions, same stem in the same dir: one output path.
    const by_ext = [_][]const u8{ "atlas.png", "atlas.webp" };
    const c1 = (try findImageOutputCollision(a, &by_ext, "out")).?;
    try testing.expectEqualStrings("out/atlas.ktx2", c1.out_path);
    try testing.expectEqualStrings("atlas.png", c1.first);
    try testing.expectEqualStrings("atlas.webp", c1.second);

    // Different source dirs collapse under --out-dir.
    const by_dir = [_][]const u8{ "a/atlas.png", "b/atlas.png" };
    try testing.expectEqualStrings("out/atlas.ktx2", (try findImageOutputCollision(a, &by_dir, "out")).?.out_path);

    // Canonical comparison: "./x" is the same path as "x" (with or without
    // --out-dir), so the second input would otherwise overwrite the first.
    const dot = [_][]const u8{ "atlas.png", "./atlas.png" };
    try testing.expectEqualStrings("atlas.ktx2", (try findImageOutputCollision(a, &dot, null)).?.out_path);
    const dot_dir = [_][]const u8{ "src/a.png", "./src/a.png" };
    try testing.expect(try findImageOutputCollision(a, &dot_dir, null) != null);
    try testing.expect(try findImageOutputCollision(a, &dot, "out") != null);

    // Without --out-dir genuinely different source dirs stay distinct.
    try testing.expect(try findImageOutputCollision(a, &by_dir, null) == null);

    const distinct = [_][]const u8{ "atlas.png", "atlas16.png" };
    try testing.expect(try findImageOutputCollision(a, &distinct, "out") == null);

    // glTF batch naming is untouched, alone or mixed with images.
    const gltf = [_][]const u8{ "box.glb", "box.gltf" };
    try testing.expect(try findImageOutputCollision(a, &gltf, "out") == null);
    const mixed = [_][]const u8{ "box.glb", "atlas.png", "box.gltf" };
    try testing.expect(try findImageOutputCollision(a, &mixed, "out") == null);

    // Case-variant stems collide only on case-insensitive filesystems.
    const case_variant = [_][]const u8{ "dir1/photo.jpg", "dir2/PHOTO.JPG" };
    if (builtin.os.tag == .macos or builtin.os.tag == .windows) {
        try testing.expect(try findImageOutputCollision(a, &case_variant, "out") != null);
    } else {
        try testing.expect(try findImageOutputCollision(a, &case_variant, "out") == null);
    }
}

test "single report carries secs, total_secs and always texture_images" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const steps = [_]core.runner.StepStatus{
        .{ .kind = "prune", .applied = true, .note = "removed 1 node(s)", .secs = 0.5 },
        .{ .kind = "textures", .applied = true, .note = "encoded 1 image(s)", .secs = 1.25 },
    };
    const images = [_]core.runner.TextureImageOutcome{
        .{ .index = 0, .name = "base", .skipped = false, .format = "uastc" },
    };
    const rep: core.runner.Report = .{
        .steps = &steps,
        .before = .{ .triangles = 100, .vertices = 50, .animations = 2 },
        .after = .{ .triangles = 50, .vertices = 25, .animations = 0 },
        .texture_images = &images,
        .total_secs = 1.75,
    };
    const p = core.preset.platformDefaults(.mobile);
    const doc = try renderSingleReport(a, "in.glb", "out.glb", p, rep);

    var parsed = try std.json.parseFromSlice(std.json.Value, a, doc, .{});
    defer parsed.deinit();
    const o = parsed.value.object;
    try testing.expectApproxEqAbs(@as(f64, 1.75), o.get("total_secs").?.float, 1e-3);
    try testing.expectEqual(@as(usize, 1), o.get("texture_images").?.array.items.len);
    const st = o.get("steps").?.array.items;
    try testing.expect(st[0].object.get("secs") != null);
    try testing.expect(st[1].object.get("images") != null);
    try testing.expect(o.get("deltas").?.object.get("animations") != null);
    try testing.expect(o.get("before") != null);
    try testing.expect(o.get("after") != null);
}

test "single report without overrides still lists empty texture_images" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const steps = [_]core.runner.StepStatus{
        .{ .kind = "prune", .applied = true, .note = "ok", .secs = 0.1 },
    };
    const rep: core.runner.Report = .{
        .steps = &steps,
        .before = .{},
        .after = .{},
        .total_secs = 0.1,
    };
    const p = core.preset.platformDefaults(.desktop);
    const doc = try renderSingleReport(a, "in.glb", "out.glb", p, rep);

    var parsed = try std.json.parseFromSlice(std.json.Value, a, doc, .{});
    defer parsed.deinit();
    const imgs = parsed.value.object.get("texture_images").?.array.items;
    try testing.expectEqual(@as(usize, 0), imgs.len);
}

test "step flags parse values, toggles and imply their step" {
    var patch: FlagPatch = .{};
    defer patch.skip_textures.deinit(testing.allocator);

    const args = [_][]const u8{ "--quality", "200", "--no-mips", "--simplify", "0.5", "--strip-animations" };
    var idx: usize = 0;
    try parseStepFlag(testing.allocator, &args, &idx, "--quality", null, &patch);
    try testing.expectEqual(@as(usize, 1), idx);
    try testing.expectEqual(@as(?u8, 200), patch.tex_quality);
    try testing.expectEqual(Tri.on, patch.textures);

    idx = 2;
    try parseStepFlag(testing.allocator, &args, &idx, "--no-mips", null, &patch);
    try testing.expectEqual(@as(usize, 2), idx);
    try testing.expectEqual(@as(?bool, false), patch.tex_mips);

    idx = 3;
    try parseStepFlag(testing.allocator, &args, &idx, "--simplify", null, &patch);
    try testing.expectEqual(@as(usize, 4), idx);
    try testing.expectApproxEqAbs(@as(f32, 0.5), patch.s_ratio.?, 1e-6);
    try testing.expectEqual(Tri.on, patch.simplify);

    idx = 5;
    try parseStepFlag(testing.allocator, &args, &idx, "--strip-animations", null, &patch);
    try testing.expectEqual(Tri.on, patch.prune);
    try testing.expectEqual(@as(?bool, false), patch.prune_animations);
}

test "step flags reject unknown names and bad values" {
    var patch: FlagPatch = .{};
    defer patch.skip_textures.deinit(testing.allocator);
    const args = [_][]const u8{"--bogus"};
    var idx: usize = 0;
    try testing.expectError(error.BadFlag, parseStepFlag(testing.allocator, &args, &idx, "--bogus", null, &patch));
    try testing.expectError(error.BadFlag, parseStepFlag(testing.allocator, &args, &idx, "--quality", "999", &patch));
    try testing.expectError(error.BadFlag, parseStepFlag(testing.allocator, &args, &idx, "--simplify", "2", &patch));
}

test "flags merge patches a preset and adds steps in canonical order" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var patch: FlagPatch = .{
        .textures = .on,
        .tex_quality = 200,
        .quantize = .on,
        .q_meshopt_compression = true,
        .simplify = .on,
        .s_ratio = 0.25,
    };
    const merged = try mergeStepFlags(a, core.preset.platformDefaults(.mobile), &patch);
    try testing.expectEqual(@as(usize, 7), merged.steps.len);
    try testing.expectEqual(core.preset.StepKind.prune, std.meta.activeTag(merged.steps[0]));
    try testing.expectEqual(core.preset.StepKind.textures, std.meta.activeTag(merged.steps[4]));
    // mobile base format survives; only the flagged knob changed.
    try testing.expectEqual(@as(u8, 200), merged.steps[4].textures.quality);
    try testing.expectEqual(core.preset.TextureFormat.astc, merged.steps[4].textures.format);
    try testing.expect(merged.steps[5].quantize.meshopt_compression);
    try testing.expectEqual(core.preset.StepKind.simplify, std.meta.activeTag(merged.steps[6]));
    try testing.expectApproxEqAbs(@as(f32, 0.25), merged.steps[6].simplify.target_ratio, 1e-6);
}

test "flags merge removes steps and appends skip-texture overrides" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const base_steps = [_]core.preset.Step{
        .{ .prune = .{} },
        .{ .textures = .{ .format = .etc1s } },
    };
    const base: core.preset.Preset = .{ .name = "base", .target = .web, .steps = &base_steps };
    var patch: FlagPatch = .{ .prune = .off, .textures = .on, .quantize = .on, .compress = .on };
    try patch.skip_textures.append(a, .{ .image = 0, .skip = true });

    const merged = try mergeStepFlags(a, base, &patch);
    try testing.expectEqual(@as(usize, 3), merged.steps.len);
    try testing.expectEqual(core.preset.StepKind.textures, std.meta.activeTag(merged.steps[0]));
    try testing.expectEqual(core.preset.StepKind.quantize, std.meta.activeTag(merged.steps[1]));
    try testing.expectEqual(core.preset.StepKind.compress, std.meta.activeTag(merged.steps[2]));
    try testing.expectEqual(@as(usize, 1), merged.steps[0].textures.overrides.len);
    try testing.expectEqual(@as(?u32, 0), merged.steps[0].textures.overrides[0].image);
    try testing.expect(merged.steps[0].textures.overrides[0].skip);
    // Base preset untouched (merge copies).
    try testing.expectEqual(@as(usize, 2), base.steps.len);
}

test "newerVersion compares dotted numerics, garbage never wins" {
    try testing.expect(newerVersion("0.4.0", "0.3.2"));
    try testing.expect(newerVersion("v0.3.10", "0.3.2"));
    try testing.expect(newerVersion("1.0.0", "0.99.99"));
    try testing.expect(!newerVersion("0.3.2", "0.3.2"));
    try testing.expect(!newerVersion("0.3.2", "0.4.0"));
    try testing.expect(!newerVersion("0.3.2-dev", "0.3.2"));
    try testing.expect(!newerVersion("0.3", "0.3.0"));
    try testing.expect(!newerVersion("garbage", "0.1.0"));
    try testing.expect(!newerVersion("0.4.0", "garbage"));
    try testing.expect(!newerVersion("", "0.1.0"));
}

test "release manifest parses version and per-asset sha256" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const sha = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";
    const text = try std.fmt.allocPrint(a, "{{\"version\":\"0.4.0\",\"files\":{{\"assetty-linux-x64.tar.gz\":{{\"sha256\":\"{s}\"}}}}}}", .{sha});
    const rel = try parseReleaseManifest(a, text, "assetty-linux-x64.tar.gz");
    try testing.expectEqualStrings("0.4.0", rel.version);
    try testing.expectEqualStrings(sha, rel.sha256);
    // Asset absent from this release: refused, not a silent mismatch.
    try testing.expectError(error.BadUpdate, parseReleaseManifest(a, text, "assetty-windows-x64.zip"));
    // Broken sha: refused at parse time.
    try testing.expectError(error.BadUpdate, parseReleaseManifest(a, "{\"version\":\"0.4.0\",\"files\":{\"a\":{\"sha256\":\"zz\"}}}", "a"));
}

test "update asset names match the release workflow" {
    try testing.expectEqualStrings("assetty-macos-arm64.zip", updateAssetFor("macos", "arm64"));
    try testing.expectEqualStrings("assetty-windows-x64.zip", updateAssetFor("windows", "x64"));
    try testing.expectEqualStrings("assetty-linux-x64.tar.gz", updateAssetFor("linux", "x64"));
    try testing.expectEqualStrings("assetty-linux-arm64.tar.gz", updateAssetFor("linux", "arm64"));
    try testing.expectEqualStrings("assetty-unknown", updateAssetFor("linux", "riscv64"));
}

test "batch error entry is a parseable input/error object" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const doc = try renderErrorEntry(a, "missing.glb", "FileNotFound");
    var parsed = try std.json.parseFromSlice(std.json.Value, a, doc, .{});
    defer parsed.deinit();
    try testing.expectEqualStrings("missing.glb", parsed.value.object.get("input").?.string);
    try testing.expectEqualStrings("FileNotFound", parsed.value.object.get("error").?.string);
}
