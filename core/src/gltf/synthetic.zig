//! Synthetic glTF/GLB generator for texture preview sessions.
//!
//! When a user drops standalone texture files (or a folder of textures), assetty
//! packages them into a lightweight in-memory/on-disk GLB containing:
//!   - 3 preview geometry shapes: UV Sphere, Cube, and Plane (with normals and UVs)
//!   - PBR materials referencing each dropped texture
//!   - Embedded image data in the GLB binary buffer
//!
//! This enables the Babylon.js 3D Viewer, the Inspector, and the Textures tab to
//! immediately inspect, light, and compare the textures in both 2D and 3D with zero
//! friction.

const std = @import("std");

pub const ImageEntry = struct {
    name: []const u8,
    data: []const u8,
};

pub const MimeType = enum {
    png,
    jpeg,
    webp,
    ktx2,

    pub fn asStr(self: MimeType) []const u8 {
        return switch (self) {
            .png => "image/png",
            .jpeg => "image/jpeg",
            .webp => "image/webp",
            .ktx2 => "image/ktx2",
        };
    }
};

pub fn detectMime(name: []const u8, bytes: []const u8) MimeType {
    if (bytes.len >= 8 and std.mem.eql(u8, bytes[0..8], "\x89PNG\r\n\x1a\n")) return .png;
    if (bytes.len >= 3 and bytes[0] == 0xFF and bytes[1] == 0xD8 and bytes[2] == 0xFF) return .jpeg;
    if (bytes.len >= 12 and std.mem.eql(u8, bytes[0..4], "RIFF") and std.mem.eql(u8, bytes[8..12], "WEBP")) return .webp;
    if (bytes.len >= 12 and std.mem.eql(u8, bytes[0..12], "\xABKTX 20\xBB\r\n\x1A\n")) return .ktx2;

    if (std.ascii.endsWithIgnoreCase(name, ".png")) return .png;
    if (std.ascii.endsWithIgnoreCase(name, ".jpg") or std.ascii.endsWithIgnoreCase(name, ".jpeg")) return .jpeg;
    if (std.ascii.endsWithIgnoreCase(name, ".webp")) return .webp;
    if (std.ascii.endsWithIgnoreCase(name, ".ktx2")) return .ktx2;

    return .png;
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

fn align4(n: usize) usize {
    return (n + 3) & ~@as(usize, 3);
}

/// Builds a self-contained GLB binary from a list of texture images.
pub fn buildGlb(a: std.mem.Allocator, images: []const ImageEntry) ![]u8 {
    // --- Constants for preview meshes ---
    const sphere_rings: u32 = 16;
    const sphere_segs: u32 = 32;
    const sphere_vcount = (sphere_rings + 1) * (sphere_segs + 1); // 561
    const sphere_icount = sphere_rings * sphere_segs * 6; // 3072

    const sphere_pos_len = sphere_vcount * 3 * @sizeOf(f32);
    const sphere_norm_len = sphere_vcount * 3 * @sizeOf(f32);
    const sphere_uv_len = sphere_vcount * 2 * @sizeOf(f32);
    const sphere_idx_len = sphere_icount * @sizeOf(u16);

    const h: f32 = 0.75;
    const cube_vcount: u32 = 24;
    const cube_icount: u32 = 36;
    const cube_pos_len = cube_vcount * 3 * @sizeOf(f32);
    const cube_norm_len = cube_vcount * 3 * @sizeOf(f32);
    const cube_uv_len = cube_vcount * 2 * @sizeOf(f32);
    const cube_idx_len = cube_icount * @sizeOf(u16);

    const plane_vcount: u32 = 4;
    const plane_icount: u32 = 6;
    const plane_pos_len = plane_vcount * 3 * @sizeOf(f32);
    const plane_norm_len = plane_vcount * 3 * @sizeOf(f32);
    const plane_uv_len = plane_vcount * 2 * @sizeOf(f32);
    const plane_idx_len = plane_icount * @sizeOf(u16);

    const sphere_pos_offset: u32 = 0;
    const sphere_norm_offset: u32 = sphere_pos_offset + sphere_pos_len;
    const sphere_uv_offset: u32 = sphere_norm_offset + sphere_norm_len;
    const sphere_idx_offset: u32 = sphere_uv_offset + sphere_uv_len;

    const cube_pos_offset: u32 = sphere_idx_offset + sphere_idx_len;
    const cube_norm_offset: u32 = cube_pos_offset + cube_pos_len;
    const cube_uv_offset: u32 = cube_norm_offset + cube_norm_len;
    const cube_idx_offset: u32 = cube_uv_offset + cube_uv_len;

    const plane_pos_offset: u32 = cube_idx_offset + cube_idx_len;
    const plane_norm_offset: u32 = plane_pos_offset + plane_pos_len;
    const plane_uv_offset: u32 = plane_norm_offset + plane_norm_len;
    const plane_idx_offset: u32 = plane_uv_offset + plane_uv_len;

    const geom_end: u32 = @intCast(align4(plane_idx_offset + plane_idx_len));

    var total_bin_len: usize = geom_end;
    for (images) |img| {
        total_bin_len = align4(total_bin_len) + align4(img.data.len);
    }

    const bin = try a.alloc(u8, total_bin_len);
    defer a.free(bin);
    @memset(bin, 0);

    // 1. Populate Sphere
    {
        var pos = std.mem.bytesAsSlice(f32, bin[sphere_pos_offset .. sphere_pos_offset + sphere_pos_len]);
        var norm = std.mem.bytesAsSlice(f32, bin[sphere_norm_offset .. sphere_norm_offset + sphere_norm_len]);
        var uv = std.mem.bytesAsSlice(f32, bin[sphere_uv_offset .. sphere_uv_offset + sphere_uv_len]);
        var idxs = std.mem.bytesAsSlice(u16, bin[sphere_idx_offset .. sphere_idx_offset + sphere_idx_len]);

        var v_idx: usize = 0;
        var uv_idx: usize = 0;
        for (0..sphere_rings + 1) |r| {
            const theta = @as(f32, @floatFromInt(r)) * (std.math.pi / @as(f32, @floatFromInt(sphere_rings)));
            const sin_t = @sin(theta);
            const cos_t = @cos(theta);
            for (0..sphere_segs + 1) |s| {
                const phi = @as(f32, @floatFromInt(s)) * (2.0 * std.math.pi / @as(f32, @floatFromInt(sphere_segs)));
                const sin_p = @sin(phi);
                const cos_p = @cos(phi);

                const x = sin_t * cos_p;
                const y = cos_t;
                const z = sin_t * sin_p;

                pos[v_idx] = x;
                pos[v_idx + 1] = y;
                pos[v_idx + 2] = z;

                norm[v_idx] = x;
                norm[v_idx + 1] = y;
                norm[v_idx + 2] = z;
                v_idx += 3;

                uv[uv_idx] = @as(f32, @floatFromInt(s)) / @as(f32, @floatFromInt(sphere_segs));
                uv[uv_idx + 1] = @as(f32, @floatFromInt(r)) / @as(f32, @floatFromInt(sphere_rings));
                uv_idx += 2;
            }
        }

        var i_idx: usize = 0;
        for (0..sphere_rings) |r| {
            for (0..sphere_segs) |s| {
                const first: u16 = @intCast(r * (sphere_segs + 1) + s);
                const second: u16 = first + @as(u16, @intCast(sphere_segs + 1));

                idxs[i_idx] = first;
                idxs[i_idx + 1] = second;
                idxs[i_idx + 2] = first + 1;

                idxs[i_idx + 3] = second;
                idxs[i_idx + 4] = second + 1;
                idxs[i_idx + 5] = first + 1;
                i_idx += 6;
            }
        }
    }

    // 2. Populate Cube
    {
        var pos = std.mem.bytesAsSlice(f32, bin[cube_pos_offset .. cube_pos_offset + cube_pos_len]);
        var norm = std.mem.bytesAsSlice(f32, bin[cube_norm_offset .. cube_norm_offset + cube_norm_len]);
        var uv = std.mem.bytesAsSlice(f32, bin[cube_uv_offset .. cube_uv_offset + cube_uv_len]);
        var idxs = std.mem.bytesAsSlice(u16, bin[cube_idx_offset .. cube_idx_offset + cube_idx_len]);

        const cube_faces = [6]struct {
            pos: [4][3]f32,
            norm: [3]f32,
        }{
            .{ .pos = .{ .{ -h, -h, h }, .{ h, -h, h }, .{ h, h, h }, .{ -h, h, h } }, .norm = .{ 0, 0, 1 } },
            .{ .pos = .{ .{ h, -h, -h }, .{ -h, -h, -h }, .{ -h, h, -h }, .{ h, h, -h } }, .norm = .{ 0, 0, -1 } },
            .{ .pos = .{ .{ h, -h, h }, .{ h, -h, -h }, .{ h, h, -h }, .{ h, h, h } }, .norm = .{ 1, 0, 0 } },
            .{ .pos = .{ .{ -h, -h, -h }, .{ -h, -h, h }, .{ -h, h, h }, .{ -h, h, -h } }, .norm = .{ -1, 0, 0 } },
            .{ .pos = .{ .{ -h, h, h }, .{ h, h, h }, .{ h, h, -h }, .{ -h, h, -h } }, .norm = .{ 0, 1, 0 } },
            .{ .pos = .{ .{ -h, -h, -h }, .{ h, -h, -h }, .{ h, -h, h }, .{ -h, -h, h } }, .norm = .{ 0, -1, 0 } },
        };

        var c_v: usize = 0;
        var c_uv: usize = 0;
        for (cube_faces) |face| {
            const uvs = [4][2]f32{ .{ 0, 1 }, .{ 1, 1 }, .{ 1, 0 }, .{ 0, 0 } };
            for (0..4) |j| {
                pos[c_v] = face.pos[j][0];
                pos[c_v + 1] = face.pos[j][1];
                pos[c_v + 2] = face.pos[j][2];

                norm[c_v] = face.norm[0];
                norm[c_v + 1] = face.norm[1];
                norm[c_v + 2] = face.norm[2];
                c_v += 3;

                uv[c_uv] = uvs[j][0];
                uv[c_uv + 1] = uvs[j][1];
                c_uv += 2;
            }
        }

        var ci: usize = 0;
        for (0..6) |f| {
            const base: u16 = @intCast(f * 4);
            idxs[ci] = base;
            idxs[ci + 1] = base + 1;
            idxs[ci + 2] = base + 2;

            idxs[ci + 3] = base;
            idxs[ci + 4] = base + 2;
            idxs[ci + 5] = base + 3;
            ci += 6;
        }
    }

    // 3. Populate Plane
    {
        var pos = std.mem.bytesAsSlice(f32, bin[plane_pos_offset .. plane_pos_offset + plane_pos_len]);
        var norm = std.mem.bytesAsSlice(f32, bin[plane_norm_offset .. plane_norm_offset + plane_norm_len]);
        var uv = std.mem.bytesAsSlice(f32, bin[plane_uv_offset .. plane_uv_offset + plane_uv_len]);
        var idxs = std.mem.bytesAsSlice(u16, bin[plane_idx_offset .. plane_idx_offset + plane_idx_len]);

        const plane_pos = [4][3]f32{
            .{ -1.0, -1.0, 0.0 },
            .{ 1.0, -1.0, 0.0 },
            .{ 1.0, 1.0, 0.0 },
            .{ -1.0, 1.0, 0.0 },
        };
        const plane_uvs = [4][2]f32{
            .{ 0.0, 1.0 },
            .{ 1.0, 1.0 },
            .{ 1.0, 0.0 },
            .{ 0.0, 0.0 },
        };
        for (0..4) |j| {
            pos[j * 3] = plane_pos[j][0];
            pos[j * 3 + 1] = plane_pos[j][1];
            pos[j * 3 + 2] = plane_pos[j][2];

            norm[j * 3] = 0.0;
            norm[j * 3 + 1] = 0.0;
            norm[j * 3 + 2] = 1.0;

            uv[j * 2] = plane_uvs[j][0];
            uv[j * 2 + 1] = plane_uvs[j][1];
        }

        idxs[0] = 0;
        idxs[1] = 1;
        idxs[2] = 2;
        idxs[3] = 0;
        idxs[4] = 2;
        idxs[5] = 3;
    }

    // 4. Populate Images
    var image_views: std.ArrayList(struct { offset: u32, len: u32 }) = .empty;
    defer image_views.deinit(a);

    var cur_img_offset: usize = geom_end;
    var has_ktx2 = false;
    for (images) |img| {
        cur_img_offset = align4(cur_img_offset);
        const offset: u32 = @intCast(cur_img_offset);
        @memcpy(bin[offset .. offset + img.data.len], img.data);
        try image_views.append(a, .{ .offset = offset, .len = @intCast(img.data.len) });
        cur_img_offset += img.data.len;
        if (detectMime(img.name, img.data) == .ktx2) has_ktx2 = true;
    }

    // 5. Build JSON string
    var aw: std.Io.Writer.Allocating = .init(a);
    defer aw.deinit();
    const w = &aw.writer;

    try w.writeAll("{\"asset\":{\"version\":\"2.0\",\"generator\":\"assetty\"}");

    if (has_ktx2) {
        try w.writeAll(",\"extensionsUsed\":[\"KHR_texture_basisu\"],\"extensionsRequired\":[\"KHR_texture_basisu\"]");
    }

    try w.writeAll(",\"scene\":0,\"scenes\":[{\"nodes\":[0,1,2]}],\"nodes\":[");
    try w.writeAll("{\"name\":\"PreviewSphere\",\"mesh\":0},");
    try w.writeAll("{\"name\":\"PreviewCube\",\"mesh\":1},");
    try w.writeAll("{\"name\":\"PreviewPlane\",\"mesh\":2}]");

    // Meshes
    try w.writeAll(",\"meshes\":[");
    try w.writeAll("{\"name\":\"SphereMesh\",\"primitives\":[{\"attributes\":{\"POSITION\":0,\"NORMAL\":1,\"TEXCOORD_0\":2},\"indices\":3,\"material\":0}]},");
    try w.writeAll("{\"name\":\"CubeMesh\",\"primitives\":[{\"attributes\":{\"POSITION\":4,\"NORMAL\":5,\"TEXCOORD_0\":6},\"indices\":7,\"material\":0}]},");
    try w.writeAll("{\"name\":\"PlaneMesh\",\"primitives\":[{\"attributes\":{\"POSITION\":8,\"NORMAL\":9,\"TEXCOORD_0\":10},\"indices\":11,\"material\":0}]}");
    try w.writeAll("]");

    // Materials
    try w.writeAll(",\"materials\":[");
    if (images.len == 0) {
        try w.writeAll("{\"name\":\"DefaultMaterial\",\"pbrMetallicRoughness\":{\"baseColorFactor\":[0.8,0.8,0.8,1.0],\"metallicFactor\":0.1,\"roughnessFactor\":0.5}}");
    } else {
        for (images, 0..) |img, idx| {
            if (idx > 0) try w.writeByte(',');
            const is_normal = containsIgnoreCase(img.name, "normal");
            try w.print("{{\"name\":\"mat_{s}\",\"pbrMetallicRoughness\":{{", .{img.name});
            if (is_normal) {
                try w.print("\"baseColorFactor\":[0.8,0.8,0.8,1.0],\"metallicFactor\":0.05,\"roughnessFactor\":0.5}},\"normalTexture\":{{\"index\":{d}}}}}", .{idx});
            } else {
                try w.print("\"baseColorTexture\":{{\"index\":{d}}},\"metallicFactor\":0.05,\"roughnessFactor\":0.5}}}}", .{idx});
            }
        }
    }
    try w.writeAll("]");

    // Textures & Samplers
    if (images.len > 0) {
        try w.writeAll(",\"samplers\":[{\"magFilter\":9729,\"minFilter\":9987,\"wrapS\":10497,\"wrapT\":10497}]");
        try w.writeAll(",\"textures\":[");
        for (images, 0..) |img, idx| {
            if (idx > 0) try w.writeByte(',');
            const mime = detectMime(img.name, img.data);
            if (mime == .ktx2) {
                try w.print("{{\"sampler\":0,\"extensions\":{{\"KHR_texture_basisu\":{{\"source\":{d}}}}}}}", .{idx});
            } else {
                try w.print("{{\"sampler\":0,\"source\":{d}}}", .{idx});
            }
        }
        try w.writeAll("]");

        // Images
        try w.writeAll(",\"images\":[");
        for (images, 0..) |img, idx| {
            if (idx > 0) try w.writeByte(',');
            const view_idx = 12 + idx;
            const mime = detectMime(img.name, img.data);
            try w.print("{{\"name\":\"{s}\",\"mimeType\":\"{s}\",\"bufferView\":{d}}}", .{
                img.name,
                mime.asStr(),
                view_idx,
            });
        }
        try w.writeAll("]");
    }

    // Accessors
    try w.writeAll(",\"accessors\":[");
    try w.print("{{\"bufferView\":0,\"componentType\":5126,\"count\":{d},\"type\":\"VEC3\",\"min\":[-1.0,-1.0,-1.0],\"max\":[1.0,1.0,1.0]}},", .{sphere_vcount});
    try w.print("{{\"bufferView\":1,\"componentType\":5126,\"count\":{d},\"type\":\"VEC3\"}},", .{sphere_vcount});
    try w.print("{{\"bufferView\":2,\"componentType\":5126,\"count\":{d},\"type\":\"VEC2\"}},", .{sphere_vcount});
    try w.print("{{\"bufferView\":3,\"componentType\":5123,\"count\":{d},\"type\":\"SCALAR\"}},", .{sphere_icount});

    try w.print("{{\"bufferView\":4,\"componentType\":5126,\"count\":{d},\"type\":\"VEC3\",\"min\":[-{d:.2},-{d:.2},-{d:.2}],\"max\":[{d:.2},{d:.2},{d:.2}]}},", .{ cube_vcount, h, h, h, h, h, h });
    try w.print("{{\"bufferView\":5,\"componentType\":5126,\"count\":{d},\"type\":\"VEC3\"}},", .{cube_vcount});
    try w.print("{{\"bufferView\":6,\"componentType\":5126,\"count\":{d},\"type\":\"VEC2\"}},", .{cube_vcount});
    try w.print("{{\"bufferView\":7,\"componentType\":5123,\"count\":{d},\"type\":\"SCALAR\"}},", .{cube_icount});

    try w.print("{{\"bufferView\":8,\"componentType\":5126,\"count\":{d},\"type\":\"VEC3\",\"min\":[-1.0,-1.0,0.0],\"max\":[1.0,1.0,0.0]}},", .{plane_vcount});
    try w.print("{{\"bufferView\":9,\"componentType\":5126,\"count\":{d},\"type\":\"VEC3\"}},", .{plane_vcount});
    try w.print("{{\"bufferView\":10,\"componentType\":5126,\"count\":{d},\"type\":\"VEC2\"}},", .{plane_vcount});
    try w.print("{{\"bufferView\":11,\"componentType\":5123,\"count\":{d},\"type\":\"SCALAR\"}}", .{plane_icount});
    try w.writeAll("]");

    // BufferViews
    try w.writeAll(",\"bufferViews\":[");
    try w.print("{{\"buffer\":0,\"byteOffset\":{d},\"byteLength\":{d},\"target\":34962}},", .{ sphere_pos_offset, sphere_pos_len });
    try w.print("{{\"buffer\":0,\"byteOffset\":{d},\"byteLength\":{d},\"target\":34962}},", .{ sphere_norm_offset, sphere_norm_len });
    try w.print("{{\"buffer\":0,\"byteOffset\":{d},\"byteLength\":{d},\"target\":34962}},", .{ sphere_uv_offset, sphere_uv_len });
    try w.print("{{\"buffer\":0,\"byteOffset\":{d},\"byteLength\":{d},\"target\":34963}},", .{ sphere_idx_offset, sphere_idx_len });

    try w.print("{{\"buffer\":0,\"byteOffset\":{d},\"byteLength\":{d},\"target\":34962}},", .{ cube_pos_offset, cube_pos_len });
    try w.print("{{\"buffer\":0,\"byteOffset\":{d},\"byteLength\":{d},\"target\":34962}},", .{ cube_norm_offset, cube_norm_len });
    try w.print("{{\"buffer\":0,\"byteOffset\":{d},\"byteLength\":{d},\"target\":34962}},", .{ cube_uv_offset, cube_uv_len });
    try w.print("{{\"buffer\":0,\"byteOffset\":{d},\"byteLength\":{d},\"target\":34963}},", .{ cube_idx_offset, cube_idx_len });

    try w.print("{{\"buffer\":0,\"byteOffset\":{d},\"byteLength\":{d},\"target\":34962}},", .{ plane_pos_offset, plane_pos_len });
    try w.print("{{\"buffer\":0,\"byteOffset\":{d},\"byteLength\":{d},\"target\":34962}},", .{ plane_norm_offset, plane_norm_len });
    try w.print("{{\"buffer\":0,\"byteOffset\":{d},\"byteLength\":{d},\"target\":34962}},", .{ plane_uv_offset, plane_uv_len });
    try w.print("{{\"buffer\":0,\"byteOffset\":{d},\"byteLength\":{d},\"target\":34963}}", .{ plane_idx_offset, plane_idx_len });

    for (image_views.items) |iv| {
        try w.print(",{{\"buffer\":0,\"byteOffset\":{d},\"byteLength\":{d}}}", .{ iv.offset, iv.len });
    }
    try w.writeAll("]");

    // Buffers
    try w.print(",\"buffers\":[{{\"byteLength\":{d}}}]}}", .{bin.len});

    // 6. Assemble binary GLB
    const json_bytes = aw.written();
    const json_padded_len = align4(json_bytes.len);
    const bin_bytes = bin;
    const bin_padded_len = align4(bin_bytes.len);

    const total_glb_len = 12 + 8 + json_padded_len + 8 + bin_padded_len;
    var glb = try a.alloc(u8, total_glb_len);

    // Header
    std.mem.writeInt(u32, glb[0..4], 0x46546C67, .little); // "glTF"
    std.mem.writeInt(u32, glb[4..8], 2, .little); // version 2
    std.mem.writeInt(u32, glb[8..12], @intCast(total_glb_len), .little);

    // Chunk 0: JSON
    std.mem.writeInt(u32, glb[12..16], @intCast(json_padded_len), .little);
    std.mem.writeInt(u32, glb[16..20], 0x4E4F534A, .little); // "JSON"
    @memcpy(glb[20 .. 20 + json_bytes.len], json_bytes);
    for (json_bytes.len..json_padded_len) |idx| {
        glb[20 + idx] = 0x20;
    }

    // Chunk 1: BIN
    const bin_chunk_offset = 20 + json_padded_len;
    std.mem.writeInt(u32, glb[bin_chunk_offset..][0..4], @intCast(bin_padded_len), .little);
    std.mem.writeInt(u32, glb[bin_chunk_offset + 4 ..][0..4], 0x004E4942, .little); // "BIN\0"
    @memcpy(glb[bin_chunk_offset + 8 .. bin_chunk_offset + 8 + bin_bytes.len], bin_bytes);
    for (bin_bytes.len..bin_padded_len) |idx| {
        glb[bin_chunk_offset + 8 + idx] = 0;
    }

    return glb;
}

test "buildGlb creates valid parseable GLB with images" {
    const testing = std.testing;
    const a = testing.allocator;
    const parse = @import("parse.zig");

    // A tiny 1x1 PNG
    const tiny_png = "\x89PNG\r\n\x1a\n\x00\x00\x00\rIHDR\x00\x00\x00\x01\x00\x00\x00\x01\x08\x06\x00\x00\x00\x1f\x15c4\x00\x00\x00\nIDATx\x9cc\x00\x01\x00\x00\x05\x00\x01\r\n-\xb4\x00\x00\x00\x00IEND\xaeB`\x82";

    const images = [_]ImageEntry{
        .{ .name = "albedo.png", .data = tiny_png },
        .{ .name = "normal.png", .data = tiny_png },
    };

    const glb = try buildGlb(a, &images);
    defer a.free(glb);

    try testing.expect(glb.len > 12);
    try testing.expectEqualStrings("glTF", glb[0..4]);

    const tmp_path = ".zig-cache/test_synthetic.glb";
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = tmp_path, .data = glb });
    defer std.Io.Dir.cwd().deleteFile(testing.io, tmp_path) catch {};

    var loaded = try parse.loadFile(testing.io, a, tmp_path);
    defer loaded.deinit();

    try testing.expectEqual(@as(usize, 2), loaded.asset.images.len);
    try testing.expectEqualStrings("albedo.png", loaded.asset.images[0].name.?);
    try testing.expectEqualStrings("normal.png", loaded.asset.images[1].name.?);
    try testing.expect(loaded.asset.meshes.len >= 3);
}
