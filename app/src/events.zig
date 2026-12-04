//! Typed events pushed from Zig to the page (`window.nanoui.on("<name>")`).
//!
//! Pages (and their typed IPC) exist where nanoui has a webview (macOS,
//! Windows, Linux since 0.12's WebKitGTK backend): elsewhere `Call` and
//! `Event` are `void`. The payload structs below stay shared — tests and the
//! background-job code construct them on every platform — while the `Event`
//! bindings degrade to a no-op `emit` where pages don't exist.
//!
//! Each event has exactly one wire helper (`*Wire` below): `toJson` is the
//! canonical serializer (also used by nanoui's `emit` via `jsonStringify`),
//! `fromJson` parses that same canonical shape back. The helpers replace the
//! old hand-built payload strings; the emitted keys and value formats are
//! unchanged.
const std = @import("std");
const nanoui = @import("nanoui");
const json = @import("json.zig");

const has_page = nanoui.Call != void;

fn Ev(comptime name: []const u8, comptime P: type) type {
    if (has_page) return nanoui.Event(name, P);
    return struct {
        pub fn emit(_: *nanoui.Window, _: P) void {}
        pub fn broadcast(_: *nanoui.App, _: P) void {}
    };
}

/// A serializer/deserializer pair for one typed event payload. `toJson`
/// produces the bytes nanoui sends; `fromJson` accepts exactly that shape
/// (unknown keys are ignored, legacy alias keys are not).
fn Wire(comptime P: type) type {
    return struct {
        pub fn toJson(a: std.mem.Allocator, payload: P) ![]u8 {
            var aw: std.Io.Writer.Allocating = .init(a);
            errdefer aw.deinit();
            try std.json.Stringify.value(payload, .{}, &aw.writer);
            return try aw.toOwnedSlice();
        }

        pub fn fromJson(a: std.mem.Allocator, text: []const u8) !P {
            return try std.json.parseFromSliceLeaky(P, a, text, .{ .ignore_unknown_fields = true });
        }
    };
}

fn toJsonString(a: std.mem.Allocator, value: anytype) ![]u8 {
    var aw: std.Io.Writer.Allocating = .init(a);
    errdefer aw.deinit();
    try std.json.Stringify.value(value, .{}, &aw.writer);
    return try aw.toOwnedSlice();
}

fn valueOf(a: std.mem.Allocator, text: []const u8) !std.json.Parsed(std.json.Value) {
    return try std.json.parseFromSlice(std.json.Value, a, text, .{});
}

fn field(obj: std.json.ObjectMap, name: []const u8) ?std.json.Value {
    return obj.get(name);
}

fn strField(obj: std.json.ObjectMap, name: []const u8) ?[]const u8 {
    const v = field(obj, name) orelse return null;
    return switch (v) {
        .string => |s| s,
        else => null,
    };
}

fn boolField(obj: std.json.ObjectMap, name: []const u8, fallback: bool) bool {
    const v = field(obj, name) orelse return fallback;
    return switch (v) {
        .bool => |b| b,
        else => fallback,
    };
}

fn uintField(obj: std.json.ObjectMap, name: []const u8) u32 {
    const v = field(obj, name) orelse return 0;
    return switch (v) {
        .integer => |i| std.math.cast(u32, i) orelse 0,
        else => 0,
    };
}

fn u64Field(obj: std.json.ObjectMap, name: []const u8) u64 {
    const v = field(obj, name) orelse return 0;
    return switch (v) {
        .integer => |i| std.math.cast(u64, i) orelse 0,
        else => 0,
    };
}

fn f32Field(obj: std.json.ObjectMap, name: []const u8) f32 {
    const v = field(obj, name) orelse return 0;
    return switch (v) {
        .float => |f| std.math.lossyCast(f32, f),
        .integer => |i| @floatFromInt(i),
        else => 0,
    };
}

fn f64Field(obj: std.json.ObjectMap, name: []const u8) f64 {
    const v = field(obj, name) orelse return 0;
    return switch (v) {
        .float => |f| f,
        .integer => |i| @floatFromInt(i),
        else => 0,
    };
}

fn asObject(v: std.json.Value) !std.json.ObjectMap {
    return switch (v) {
        .object => |o| o,
        else => error.InvalidEventPayload,
    };
}

fn asArray(v: std.json.Value) !std.json.Array {
    return switch (v) {
        .array => |arr| arr,
        else => error.InvalidEventPayload,
    };
}

/// One pipeline step finished (or started): `pct` is 0..1. `sub` is present
/// only for steps that report finer-grained progress (the textures step's
/// per-image counter); it is omitted from the JSON entirely when null, so
/// payloads without it stay byte-identical to before.
pub const ProgressPayload = struct {
    step: []const u8,
    pct: f32,
    sub: ?ProgressSub = null,

    pub fn jsonStringify(self: ProgressPayload, jws: anytype) !void {
        try writeProgress(jws.writer, self);
    }
};

/// Finer-grained progress inside one step: `label` is a stable ASCII token
/// ("texture") the page maps to a localized frame.
pub const ProgressSub = struct {
    label: []const u8,
    done: u32,
    total: u32,
};
pub const Progress = Ev("progress", ProgressPayload);

fn writeProgress(writer: anytype, p: ProgressPayload) !void {
    const w: *std.Io.Writer = @constCast(writer);
    try w.writeAll("{\"step\":");
    try std.json.Stringify.encodeJsonString(p.step, .{}, w);
    try w.writeAll(",\"pct\":");
    try std.json.Stringify.value(p.pct, .{}, w);
    if (p.sub) |s| {
        try w.writeAll(",\"sub\":{\"label\":");
        try std.json.Stringify.encodeJsonString(s.label, .{}, w);
        // Two closers: one for `sub`, one for the payload. HEAD's single
        // closer left the sub-object open and produced a JSON string the
        // page could not parse; the web bridge expects a valid object.
        try w.print(",\"done\":{d},\"total\":{d}}}}}", .{ s.done, s.total });
    } else {
        try w.writeByte('}');
    }
}

pub const ProgressWire = struct {
    pub fn toJson(a: std.mem.Allocator, p: ProgressPayload) ![]u8 {
        var aw: std.Io.Writer.Allocating = .init(a);
        errdefer aw.deinit();
        try writeProgress(&aw.writer, p);
        return try aw.toOwnedSlice();
    }

    pub fn fromJson(a: std.mem.Allocator, text: []const u8) !ProgressPayload {
        var parsed = try valueOf(a, text);
        defer parsed.deinit();
        const o = try asObject(parsed.value);
        const step = strField(o, "step") orelse return error.InvalidEventPayload;
        var p: ProgressPayload = .{ .step = step, .pct = f32Field(o, "pct") };
        if (field(o, "sub")) |s| {
            const so = try asObject(s);
            p.sub = .{
                .label = strField(so, "label") orelse "",
                .done = uintField(so, "done"),
                .total = uintField(so, "total"),
            };
        }
        return p;
    }
};

/// A line for the app's log pane.
pub const LogPayload = struct {
    line: []const u8,

    pub fn jsonStringify(self: LogPayload, jws: anytype) !void {
        try std.json.Stringify.value(.{ .line = self.line }, .{}, @constCast(jws.writer));
    }
};
pub const Log = Ev("log", LogPayload);
pub const LogWire = Wire(LogPayload);

/// A background `optimize`/`optimizeCustom` finished: `{"ok":true,
/// "out_path":"..","report":<report>}` or `{"ok":false,"error":".."}`.
/// `report` is the same object `assetty optimize --json` prints, emitted
/// verbatim (hence `json.Raw`, not a string).
pub const OptimizeDonePayload = struct {
    ok: bool,
    out_path: ?[]const u8 = null,
    report: ?json.Raw = null,
    @"error": ?[]const u8 = null,

    pub fn jsonStringify(self: OptimizeDonePayload, jws: anytype) !void {
        try writeOptimizeDone(jws.writer, self);
    }
};
pub const OptimizeDone = Ev("optimizeDone", OptimizeDonePayload);

fn writeOptimizeDone(writer: anytype, p: OptimizeDonePayload) !void {
    const w: *std.Io.Writer = @constCast(writer);
    if (p.ok) {
        try w.writeAll("{\"ok\":true,\"out_path\":");
        try json.jsonStr(w, p.out_path orelse "");
        try w.writeAll(",\"report\":");
        try w.writeAll(if (p.report) |r| r.text else "null");
        try w.writeByte('}');
    } else {
        try w.writeAll("{\"ok\":false,\"error\":");
        try json.jsonStr(w, p.@"error" orelse "optimize failed");
        try w.writeByte('}');
    }
}

pub const OptimizeDoneWire = struct {
    pub fn toJson(a: std.mem.Allocator, p: OptimizeDonePayload) ![]u8 {
        var aw: std.Io.Writer.Allocating = .init(a);
        errdefer aw.deinit();
        try writeOptimizeDone(&aw.writer, p);
        return try aw.toOwnedSlice();
    }

    pub fn fromJson(a: std.mem.Allocator, text: []const u8) !OptimizeDonePayload {
        var parsed = try valueOf(a, text);
        defer parsed.deinit();
        const o = try asObject(parsed.value);
        if (!boolField(o, "ok", false)) return .{
            .ok = false,
            .@"error" = strField(o, "error") orelse "optimize failed",
        };
        const report = field(o, "report") orelse std.json.Value.null;
        return .{
            .ok = true,
            .out_path = strField(o, "out_path") orelse "",
            .report = json.raw(try toJsonString(a, report)),
        };
    }
};

/// A background `optimizeLODs` finished: `{"ok":true,"results":[{ "ratio",
/// "out_path", "disk_bytes", "triangles", "secs" }, ...]}` or
/// `{"ok":false,"error":".."}`. Each result was built from the SOURCE file
/// (never compounded): `ratio` is the `simplify.target_ratio` that run used,
/// `out_path` the `<stem>_lod<NN>.glb` file, `triangles` its `after`
/// triangle count, `secs` that run's `total_secs`.
pub const LodsItemPayload = struct {
    ratio: f32,
    out_path: []const u8,
    disk_bytes: u64,
    triangles: u64,
    secs: f64,
};

pub const LodsDonePayload = struct {
    ok: bool,
    results: []const LodsItemPayload = &.{},
    @"error": ?[]const u8 = null,

    pub fn jsonStringify(self: LodsDonePayload, jws: anytype) !void {
        try writeLodsDone(jws.writer, self);
    }
};
pub const LodsDone = Ev("lodsDone", LodsDonePayload);

fn writeLodsDone(writer: anytype, p: LodsDonePayload) !void {
    const w: *std.Io.Writer = @constCast(writer);
    if (p.ok) {
        try w.writeAll("{\"ok\":true,\"results\":[");
        for (p.results, 0..) |r, i| {
            if (i > 0) try w.writeByte(',');
            try w.print("{{\"ratio\":{d},\"out_path\":", .{r.ratio});
            try json.jsonStr(w, r.out_path);
            try w.print(",\"disk_bytes\":{d},\"triangles\":{d},\"secs\":{d:.3}}}", .{
                r.disk_bytes, r.triangles, r.secs,
            });
        }
        try w.writeAll("]}");
    } else {
        try w.writeAll("{\"ok\":false,\"error\":");
        try json.jsonStr(w, p.@"error" orelse "lods failed");
        try w.writeByte('}');
    }
}

pub const LodsDoneWire = struct {
    pub fn toJson(a: std.mem.Allocator, p: LodsDonePayload) ![]u8 {
        var aw: std.Io.Writer.Allocating = .init(a);
        errdefer aw.deinit();
        try writeLodsDone(&aw.writer, p);
        return try aw.toOwnedSlice();
    }

    pub fn fromJson(a: std.mem.Allocator, text: []const u8) !LodsDonePayload {
        var parsed = try valueOf(a, text);
        defer parsed.deinit();
        const o = try asObject(parsed.value);
        if (!boolField(o, "ok", false)) return .{
            .ok = false,
            .@"error" = strField(o, "error") orelse "lods failed",
        };
        const arr = try asArray(field(o, "results") orelse return error.InvalidEventPayload);
        const items = try a.alloc(LodsItemPayload, arr.items.len);
        for (arr.items, 0..) |item, i| {
            const io = try asObject(item);
            items[i] = .{
                .ratio = f32Field(io, "ratio"),
                .out_path = strField(io, "out_path") orelse "",
                .disk_bytes = u64Field(io, "disk_bytes"),
                .triangles = u64Field(io, "triangles"),
                .secs = f64Field(io, "secs"),
            };
        }
        return .{ .ok = true, .results = items };
    }
};

/// "ktx2_size":..,"psnr":..,"vram_after":..,"before_png":"<abs>.png",
/// "after_png":"<abs>.png","width":W,"height":H,"mip_levels":N,
/// "format":"ETC1S","settings":{"format":"etc1s","quality":128,
/// "max_size":0,"generate_mips":true}}` or `{"ok":false,"index":N,
/// "error":".."}`.
///
/// `before_png`/`after_png` are the source pixels and the pixels decoded back
/// from the KTX2, both full resolution, written next to `opt_*.glb` in
/// `.zig-cache/assetty-app/`; `width`/`height` are the source dimensions.
pub const TextureEncodeDonePayload = struct {
    ok: bool,
    index: u32,
    ktx2_size: u64 = 0,
    psnr: f32 = 0,
    vram_after: u64 = 0,
    before_png: ?[]const u8 = null,
    after_png: ?[]const u8 = null,
    width: u32 = 0,
    height: u32 = 0,
    mip_levels: u32 = 0,
    /// `out.format_label` from basisu: "ETC1S", "UASTC", "BC7", ...
    format: ?[]const u8 = null,
    /// The settings the encoder actually ran with.
    settings: Settings = .{},
    @"error": ?[]const u8 = null,

    pub const Settings = struct {
        /// "etc1s" or "uastc".
        format: []const u8 = "etc1s",
        quality: u8 = 0,
        /// 0 = keep the source size.
        max_size: u32 = 0,
        generate_mips: bool = false,
    };

    pub fn jsonStringify(self: TextureEncodeDonePayload, jws: anytype) !void {
        try writeTextureEncodeDone(jws.writer, self);
    }
};
pub const TextureEncodeDone = Ev("textureEncodeDone", TextureEncodeDonePayload);

fn writeTextureEncodeDone(writer: anytype, p: TextureEncodeDonePayload) !void {
    const w: *std.Io.Writer = @constCast(writer);
    if (p.ok) {
        try w.print(
            "{{\"ok\":true,\"index\":{d},\"ktx2_size\":{d},\"psnr\":{d:.2},\"vram_after\":{d},\"before_png\":",
            .{ p.index, p.ktx2_size, p.psnr, p.vram_after },
        );
        try json.jsonStrOpt(w, p.before_png);
        try w.writeAll(",\"after_png\":");
        try json.jsonStrOpt(w, p.after_png);
        try w.print(",\"width\":{d},\"height\":{d},\"mip_levels\":{d},\"format\":", .{
            p.width, p.height, p.mip_levels,
        });
        try json.jsonStr(w, p.format orelse "");
        try w.writeAll(",\"settings\":{\"format\":");
        try json.jsonStr(w, p.settings.format);
        try w.print(",\"quality\":{d},\"max_size\":{d},\"generate_mips\":{s}", .{
            p.settings.quality,
            p.settings.max_size,
            if (p.settings.generate_mips) "true" else "false",
        });
        try w.writeAll("}}"); // close settings, close payload
    } else {
        try w.print("{{\"ok\":false,\"index\":{d},\"error\":", .{p.index});
        try json.jsonStr(w, p.@"error" orelse "encode failed");
        try w.writeByte('}');
    }
}

pub const TextureEncodeDoneWire = struct {
    pub fn toJson(a: std.mem.Allocator, p: TextureEncodeDonePayload) ![]u8 {
        var aw: std.Io.Writer.Allocating = .init(a);
        errdefer aw.deinit();
        try writeTextureEncodeDone(&aw.writer, p);
        return try aw.toOwnedSlice();
    }

    pub fn fromJson(a: std.mem.Allocator, text: []const u8) !TextureEncodeDonePayload {
        var parsed = try valueOf(a, text);
        defer parsed.deinit();
        const o = try asObject(parsed.value);
        const index = uintField(o, "index");
        if (!boolField(o, "ok", false)) return .{
            .ok = false,
            .index = index,
            .@"error" = strField(o, "error") orelse "encode failed",
        };
        var p: TextureEncodeDonePayload = .{
            .ok = true,
            .index = index,
            .ktx2_size = u64Field(o, "ktx2_size"),
            .psnr = f32Field(o, "psnr"),
            .vram_after = u64Field(o, "vram_after"),
            .before_png = strField(o, "before_png"),
            .after_png = strField(o, "after_png"),
            .width = uintField(o, "width"),
            .height = uintField(o, "height"),
            .mip_levels = uintField(o, "mip_levels"),
            .format = strField(o, "format"),
        };
        if (field(o, "settings")) |s| {
            const so = try asObject(s);
            const q = uintField(so, "quality");
            p.settings = .{
                .format = strField(so, "format") orelse "etc1s",
                .quality = @intCast(@min(q, 255)),
                .max_size = uintField(so, "max_size"),
                .generate_mips = boolField(so, "generate_mips", false),
            };
        }
        return p;
    }
};

/// A background `texturePreview` finished: `{"ok":true,"index":N,
/// "b64":"<base64 PNG>","width":W,"height":H}` or `{"ok":false,"index":N,
/// "error":".."}`. The preview is downscaled so the long side is at most
/// `backend.preview_max_dim` (1024) to keep the IPC message small.
pub const TexturePreviewDonePayload = struct {
    ok: bool,
    index: u32,
    b64: ?[]const u8 = null,
    width: u32 = 0,
    height: u32 = 0,
    @"error": ?[]const u8 = null,

    pub fn jsonStringify(self: TexturePreviewDonePayload, jws: anytype) !void {
        try writeTexturePreviewDone(jws.writer, self);
    }
};
pub const TexturePreviewDone = Ev("texturePreviewDone", TexturePreviewDonePayload);

fn writeTexturePreviewDone(writer: anytype, p: TexturePreviewDonePayload) !void {
    const w: *std.Io.Writer = @constCast(writer);
    if (p.ok) {
        try w.print("{{\"ok\":true,\"index\":{d},\"b64\":", .{p.index});
        try json.jsonStr(w, p.b64 orelse "");
        try w.print(",\"width\":{d},\"height\":{d}}}", .{ p.width, p.height });
    } else {
        try w.print("{{\"ok\":false,\"index\":{d},\"error\":", .{p.index});
        try json.jsonStr(w, p.@"error" orelse "preview failed");
        try w.writeByte('}');
    }
}

pub const TexturePreviewDoneWire = Wire(TexturePreviewDonePayload);

/// A background `exportTo` finished: `{"ok":true,"src":"..","dst":".."}` or
/// `{"ok":false,"error":".."}`. The copy is byte-identical; the source the
/// pipeline ran on is never modified.
pub const ExportDonePayload = struct {
    ok: bool,
    src: ?[]const u8 = null,
    dst: ?[]const u8 = null,
    @"error": ?[]const u8 = null,

    pub fn jsonStringify(self: ExportDonePayload, jws: anytype) !void {
        try writeExportDone(jws.writer, self);
    }
};
pub const ExportDone = Ev("exportDone", ExportDonePayload);

fn writeExportDone(writer: anytype, p: ExportDonePayload) !void {
    const w: *std.Io.Writer = @constCast(writer);
    if (p.ok) {
        try w.writeAll("{\"ok\":true,\"src\":");
        try json.jsonStr(w, p.src orelse "");
        try w.writeAll(",\"dst\":");
        try json.jsonStr(w, p.dst orelse "");
        try w.writeByte('}');
    } else {
        try w.writeAll("{\"ok\":false,\"error\":");
        try json.jsonStr(w, p.@"error" orelse "export failed");
        try w.writeByte('}');
    }
}

pub const ExportDoneWire = struct {
    pub fn toJson(a: std.mem.Allocator, p: ExportDonePayload) ![]u8 {
        var aw: std.Io.Writer.Allocating = .init(a);
        errdefer aw.deinit();
        try writeExportDone(&aw.writer, p);
        return try aw.toOwnedSlice();
    }

    pub fn fromJson(a: std.mem.Allocator, text: []const u8) !ExportDonePayload {
        var parsed = try valueOf(a, text);
        defer parsed.deinit();
        const o = try asObject(parsed.value);
        if (!boolField(o, "ok", false)) return .{
            .ok = false,
            .@"error" = strField(o, "error") orelse "export failed",
        };
        return .{
            .ok = true,
            .src = strField(o, "src") orelse "",
            .dst = strField(o, "dst") orelse "",
        };
    }
};

/// A background `updateCheck` finished. The success payload is the canonical
/// reply plus `ok:true`; the failure payload is `{"ok":false,"error":".."}`.
/// Wire keys (other than `ok`) are byte-identical to the reply the synchronous
/// binding used to return.
pub const UpdateCheckDonePayload = struct {
    ok: bool = true,
    available: bool = false,
    current: []const u8 = "",
    version: []const u8 = "",
    asset: []const u8 = "",
    download_url: []const u8 = "",
    notes_url: []const u8 = "",
    @"error": ?[]const u8 = null,

    pub fn jsonStringify(self: UpdateCheckDonePayload, jws: anytype) !void {
        try writeUpdateCheckDone(jws.writer, self);
    }
};
pub const UpdateCheckDone = Ev("updateCheckDone", UpdateCheckDonePayload);

fn writeUpdateCheckDone(writer: anytype, p: UpdateCheckDonePayload) !void {
    const w: *std.Io.Writer = @constCast(writer);
    if (!p.ok) {
        try w.writeAll("{\"ok\":false,\"error\":");
        try json.jsonStr(w, p.@"error" orelse "update check failed");
        try w.writeByte('}');
        return;
    }
    try w.print("{{\"ok\":true,\"available\":{s},\"current\":", .{if (p.available) "true" else "false"});
    try json.jsonStr(w, p.current);
    try w.writeAll(",\"version\":");
    try json.jsonStr(w, p.version);
    try w.writeAll(",\"asset\":");
    try json.jsonStr(w, p.asset);
    try w.writeAll(",\"download_url\":");
    try json.jsonStr(w, p.download_url);
    try w.writeAll(",\"notes_url\":");
    try json.jsonStr(w, p.notes_url);
    try w.writeByte('}');
}

pub const UpdateCheckDoneWire = struct {
    pub fn toJson(a: std.mem.Allocator, p: UpdateCheckDonePayload) ![]u8 {
        var aw: std.Io.Writer.Allocating = .init(a);
        errdefer aw.deinit();
        try writeUpdateCheckDone(&aw.writer, p);
        return try aw.toOwnedSlice();
    }

    /// Accepts both the emitted event and the canonical reply text (which has
    /// no `ok` key): the `error` key decides failure.
    pub fn fromJson(a: std.mem.Allocator, text: []const u8) !UpdateCheckDonePayload {
        var p = try std.json.parseFromSliceLeaky(UpdateCheckDonePayload, a, text, .{ .ignore_unknown_fields = true });
        if (p.@"error" != null) p.ok = false;
        return p;
    }
};

/// A background `updateApply` finished. Success is the canonical reply plus
/// `ok:true`; failure is `{"ok":false,"error":".."}`.
pub const UpdateApplyDonePayload = struct {
    ok: bool = true,
    installed: bool = false,
    version: []const u8 = "",
    restarted: bool = false,
    @"error": ?[]const u8 = null,

    pub fn jsonStringify(self: UpdateApplyDonePayload, jws: anytype) !void {
        try writeUpdateApplyDone(jws.writer, self);
    }
};
pub const UpdateApplyDone = Ev("updateApplyDone", UpdateApplyDonePayload);

fn writeUpdateApplyDone(writer: anytype, p: UpdateApplyDonePayload) !void {
    const w: *std.Io.Writer = @constCast(writer);
    if (!p.ok) {
        try w.writeAll("{\"ok\":false,\"error\":");
        try json.jsonStr(w, p.@"error" orelse "update failed");
        try w.writeByte('}');
        return;
    }
    try w.print("{{\"ok\":true,\"installed\":{s},\"version\":", .{if (p.installed) "true" else "false"});
    try json.jsonStr(w, p.version);
    try w.print(",\"restarted\":{s}}}", .{if (p.restarted) "true" else "false"});
}

pub const UpdateApplyDoneWire = struct {
    pub fn toJson(a: std.mem.Allocator, p: UpdateApplyDonePayload) ![]u8 {
        var aw: std.Io.Writer.Allocating = .init(a);
        errdefer aw.deinit();
        try writeUpdateApplyDone(&aw.writer, p);
        return try aw.toOwnedSlice();
    }

    pub fn fromJson(a: std.mem.Allocator, text: []const u8) !UpdateApplyDonePayload {
        var p = try std.json.parseFromSliceLeaky(UpdateApplyDonePayload, a, text, .{ .ignore_unknown_fields = true });
        if (p.@"error" != null) p.ok = false;
        return p;
    }
};

test "wire helpers round-trip the canonical event payloads" {
    const t = std.testing;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const progress = ProgressPayload{ .step = "textures", .pct = 0.5, .sub = .{ .label = "texture", .done = 1, .total = 4 } };
    const progress_json = try ProgressWire.toJson(a, progress);
    try t.expectEqualStrings("{\"step\":\"textures\",\"pct\":0.5,\"sub\":{\"label\":\"texture\",\"done\":1,\"total\":4}}", progress_json);
    const progress_back = try ProgressWire.fromJson(a, progress_json);
    try t.expectEqualStrings(progress.step, progress_back.step);
    try t.expectEqual(progress.pct, progress_back.pct);
    try t.expectEqual(progress.sub.?.done, progress_back.sub.?.done);

    const log_json = try LogWire.toJson(a, .{ .line = "hi \"there\"" });
    try t.expectEqualStrings("{\"line\":\"hi \\\"there\\\"\"}", log_json);
    const log_back = try LogWire.fromJson(a, log_json);
    try t.expectEqualStrings("hi \"there\"", log_back.line);

    const optimize = OptimizeDonePayload{ .ok = true, .out_path = "a.glb", .report = json.raw("{\"preset\":\"x\"}") };
    const optimize_json = try OptimizeDoneWire.toJson(a, optimize);
    try t.expectEqualStrings("{\"ok\":true,\"out_path\":\"a.glb\",\"report\":{\"preset\":\"x\"}}", optimize_json);
    const optimize_back = try OptimizeDoneWire.fromJson(a, optimize_json);
    try t.expect(optimize_back.ok);
    try t.expectEqualStrings("a.glb", optimize_back.out_path.?);
    try t.expectEqualStrings("{\"preset\":\"x\"}", optimize_back.report.?.text);

    const lods = LodsDonePayload{ .ok = true, .results = &.{.{ .ratio = 0.5, .out_path = "a_lod50.glb", .disk_bytes = 10, .triangles = 4, .secs = 0.25 }} };
    const lods_json = try LodsDoneWire.toJson(a, lods);
    try t.expectEqualStrings("{\"ok\":true,\"results\":[{\"ratio\":0.5,\"out_path\":\"a_lod50.glb\",\"disk_bytes\":10,\"triangles\":4,\"secs\":0.250}]}", lods_json);
    const lods_back = try LodsDoneWire.fromJson(a, lods_json);
    try t.expectEqual(@as(usize, 1), lods_back.results.len);
    try t.expectEqualStrings("a_lod50.glb", lods_back.results[0].out_path);

    const encode = TextureEncodeDonePayload{
        .ok = true,
        .index = 2,
        .ktx2_size = 1024,
        .psnr = 41.5,
        .vram_after = 2048,
        .before_png = "/a.png",
        .after_png = "/b.png",
        .width = 512,
        .height = 256,
        .mip_levels = 10,
        .format = "ETC1S",
        .settings = .{ .format = "etc1s", .quality = 128, .max_size = 0, .generate_mips = true },
    };
    const encode_json = try TextureEncodeDoneWire.toJson(a, encode);
    try t.expectEqualStrings("{\"ok\":true,\"index\":2,\"ktx2_size\":1024,\"psnr\":41.50,\"vram_after\":2048,\"before_png\":\"/a.png\",\"after_png\":\"/b.png\",\"width\":512,\"height\":256,\"mip_levels\":10,\"format\":\"ETC1S\",\"settings\":{\"format\":\"etc1s\",\"quality\":128,\"max_size\":0,\"generate_mips\":true}}", encode_json);
    const encode_back = try TextureEncodeDoneWire.fromJson(a, encode_json);
    try t.expectEqual(@as(u32, 2), encode_back.index);
    try t.expectEqual(@as(u64, 1024), encode_back.ktx2_size);
    try t.expect(encode_back.settings.generate_mips);

    const preview = TexturePreviewDonePayload{ .ok = true, .index = 1, .b64 = "AA==", .width = 4, .height = 8 };
    const preview_json = try TexturePreviewDoneWire.toJson(a, preview);
    try t.expectEqualStrings("{\"ok\":true,\"index\":1,\"b64\":\"AA==\",\"width\":4,\"height\":8}", preview_json);
    try t.expectEqualStrings("AA==", (try TexturePreviewDoneWire.fromJson(a, preview_json)).b64.?);

    const exported = ExportDonePayload{ .ok = true, .src = "a.glb", .dst = "b.glb" };
    const export_json = try ExportDoneWire.toJson(a, exported);
    try t.expectEqualStrings("{\"ok\":true,\"src\":\"a.glb\",\"dst\":\"b.glb\"}", export_json);
    const export_back = try ExportDoneWire.fromJson(a, export_json);
    try t.expectEqualStrings("b.glb", export_back.dst.?);

    // Failure shapes stay canonical too.
    try t.expectEqualStrings("{\"ok\":false,\"error\":\"boom\"}", try OptimizeDoneWire.toJson(a, .{ .ok = false, .@"error" = "boom" }));
    try t.expectEqualStrings("{\"ok\":false,\"error\":\"boom\"}", try LodsDoneWire.toJson(a, .{ .ok = false, .@"error" = "boom" }));
    try t.expectEqualStrings("{\"ok\":false,\"index\":3,\"error\":\"boom\"}", try TextureEncodeDoneWire.toJson(a, .{ .ok = false, .index = 3, .@"error" = "boom" }));
    try t.expectEqualStrings("{\"ok\":false,\"index\":3,\"error\":\"boom\"}", try TexturePreviewDoneWire.toJson(a, .{ .ok = false, .index = 3, .@"error" = "boom" }));
    try t.expectEqualStrings("{\"ok\":false,\"error\":\"boom\"}", try ExportDoneWire.toJson(a, .{ .ok = false, .@"error" = "boom" }));

    const check = UpdateCheckDonePayload{
        .ok = true,
        .available = true,
        .current = "0.1.0",
        .version = "9.9.9",
        .asset = "assetty-linux-x64.tar.gz",
        .download_url = "https://example/a.tar.gz",
        .notes_url = "https://example/releases/tag/v9.9.9",
    };
    const check_json = try UpdateCheckDoneWire.toJson(a, check);
    try t.expectEqualStrings("{\"ok\":true,\"available\":true,\"current\":\"0.1.0\",\"version\":\"9.9.9\",\"asset\":\"assetty-linux-x64.tar.gz\",\"download_url\":\"https://example/a.tar.gz\",\"notes_url\":\"https://example/releases/tag/v9.9.9\"}", check_json);
    const check_back = try UpdateCheckDoneWire.fromJson(a, check_json);
    try t.expect(check_back.ok);
    try t.expect(check_back.available);
    try t.expectEqualStrings("9.9.9", check_back.version);
    // The canonical reply (no `ok`) round-trips into the same payload.
    const check_canonical = try UpdateCheckDoneWire.fromJson(a, "{\"available\":false,\"current\":\"0.1.0\",\"version\":\"0.1.0\",\"asset\":\"a\",\"download_url\":\"b\",\"notes_url\":\"c\"}");
    try t.expect(check_canonical.ok);
    try t.expect(!check_canonical.available);
    try t.expectEqualStrings("{\"ok\":false,\"error\":\"boom\"}", try UpdateCheckDoneWire.toJson(a, .{ .ok = false, .@"error" = "boom" }));
    const check_failed = try UpdateCheckDoneWire.fromJson(a, "{\"error\":\"boom\"}");
    try t.expect(!check_failed.ok);
    try t.expectEqualStrings("boom", check_failed.@"error".?);

    const apply = UpdateApplyDonePayload{ .ok = true, .installed = true, .version = "9.9.9", .restarted = true };
    const apply_json = try UpdateApplyDoneWire.toJson(a, apply);
    try t.expectEqualStrings("{\"ok\":true,\"installed\":true,\"version\":\"9.9.9\",\"restarted\":true}", apply_json);
    const apply_back = try UpdateApplyDoneWire.fromJson(a, apply_json);
    try t.expect(apply_back.ok);
    try t.expect(apply_back.installed);
    try t.expect(apply_back.restarted);
    const apply_canonical = try UpdateApplyDoneWire.fromJson(a, "{\"installed\":false,\"version\":\"0.1.0\",\"restarted\":false}");
    try t.expect(apply_canonical.ok);
    try t.expect(!apply_canonical.installed);
    try t.expectEqualStrings("{\"ok\":false,\"error\":\"boom\"}", try UpdateApplyDoneWire.toJson(a, .{ .ok = false, .@"error" = "boom" }));
    const apply_failed = try UpdateApplyDoneWire.fromJson(a, "{\"error\":\"boom\"}");
    try t.expect(!apply_failed.ok);
    try t.expectEqualStrings("boom", apply_failed.@"error".?);
}
