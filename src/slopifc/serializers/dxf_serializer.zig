//! DXF R12 ASCII serializer. Defaults to POLYLINE polyface meshes per body item.
//!
//! Layer: canonical IFC type names (subtype prefix match). Entity color: group 62
//! per item (IfcStyledItem wins), or ByLayer. Polyface indices are signed 16-bit —
//! meshes above `PF_CHUNK_LIMIT` split. R12 has no $INSUNITS; IFC coords preserved.

const std = @import("std");
const host = @import("host.zig").serializer_dependencies;
const wasm_sort = host.wasm_sort;
const common = host.common;
const tess = @import("tess.zig");
const geom = host.geom;
const Mesh = host.mesh.Mesh;
const color_mod = host.color;
const mat_table_mod = host.material_table;
const IfcFile = common.IfcFile;
const ChunkWriter = tess.ChunkWriter;

const Options = common.ConvertGeomOptions.Dxf;
/// Default ACI when no material resolves (7 = foreground white/black).
const DEFAULT_COLOR_INDEX: u32 = 7;

const MAX_COLOR_PROBES: u8 = 8;

/// Prefix-matched; no entry is a prefix of another.
const CANONICAL_PRODUCT_TYPES = [_][]const u8{
    "IFCWALL",
    "IFCSLAB",
    "IFCDOOR",
    "IFCWINDOW",
    "IFCCOLUMN",
    "IFCBEAM",
    "IFCROOF",
    "IFCSTAIR",
    "IFCRAILING",
    "IFCCOVERING",
    "IFCFURNISHINGELEMENT",
    "IFCMEMBER",
    "IFCPLATE",
    "IFCFOOTING",
    "IFCPILE",
};

const FALLBACK_LAYER = "IFCPRODUCT";

fn mapToLayerName(type_name: []const u8) []const u8 {
    for (CANONICAL_PRODUCT_TYPES) |canonical| {
        if (std.ascii.startsWithIgnoreCase(type_name, canonical)) {
            return canonical;
        }
    }
    return FALLBACK_LAYER;
}

/// Standard AutoCAD 255-color palette (dxflib layout).
const ACI_RGB: [256][3]u8 = buildAciTable();

fn buildAciTable() [256][3]u8 {
    @setEvalBranchQuota(100_000);
    var t: [256][3]u8 = undefined;
    t[0] = .{ 0, 0, 0 }; // ByBlock
    t[1] = .{ 255, 0, 0 };
    t[2] = .{ 255, 255, 0 };
    t[3] = .{ 0, 255, 0 };
    t[4] = .{ 0, 255, 255 };
    t[5] = .{ 0, 0, 255 };
    t[6] = .{ 255, 0, 255 };
    t[7] = .{ 255, 255, 255 };
    t[8] = .{ 128, 128, 128 };
    t[9] = .{ 192, 192, 192 };
    const v_levels = [5]f64{ 255, 165, 127, 76, 38 };
    var i: usize = 10;
    while (i < 250) : (i += 1) {
        const decade = (i - 10) / 10;
        const offset = (i - 10) % 10;
        const hue = @as(f64, @floatFromInt(decade)) * 15.0;
        const sat: f64 = if (offset % 2 == 0) 1.0 else 0.5;
        const val = v_levels[offset / 2] / 255.0;
        t[i] = hsvToRgb(hue, sat, val);
    }
    const grays = [6]u8{ 51, 80, 105, 130, 190, 255 };
    for (grays, 0..) |gv, k| t[250 + k] = .{ gv, gv, gv };
    return t;
}

fn hsvToRgb(h_deg: f64, s: f64, v: f64) [3]u8 {
    const c = v * s;
    const hp = h_deg / 60.0;
    const x = c * (1.0 - @abs(@mod(hp, 2.0) - 1.0));
    var r: f64 = 0;
    var g: f64 = 0;
    var b: f64 = 0;
    if (hp < 1) {
        r = c;
        g = x;
    } else if (hp < 2) {
        r = x;
        g = c;
    } else if (hp < 3) {
        g = c;
        b = x;
    } else if (hp < 4) {
        g = x;
        b = c;
    } else if (hp < 5) {
        r = x;
        b = c;
    } else {
        r = c;
        b = x;
    }
    const m = v - c;
    return .{
        @intFromFloat(@round((r + m) * 255.0)),
        @intFromFloat(@round((g + m) * 255.0)),
        @intFromFloat(@round((b + m) * 255.0)),
    };
}

/// Grays only for near-gray input — avoids mapping light gray to a hue entry.
const GRAY_ACI_INDICES = [_]u32{ 7, 8, 9, 250, 251, 252, 253, 254, 255 };

fn rgbToAutocadIndex(r: f32, g: f32, b: f32) u32 {
    const cr = std.math.clamp(r, 0.0, 1.0);
    const cg = std.math.clamp(g, 0.0, 1.0);
    const cb = std.math.clamp(b, 0.0, 1.0);
    const ir: i64 = @intFromFloat(@round(cr * 255.0));
    const ig: i64 = @intFromFloat(@round(cg * 255.0));
    const ib: i64 = @intFromFloat(@round(cb * 255.0));

    const max_c = @max(cr, @max(cg, cb));
    const min_c = @min(cr, @min(cg, cb));
    const is_gray = (max_c - min_c) < 0.05;

    var best: u32 = DEFAULT_COLOR_INDEX;
    var best_d: i64 = std.math.maxInt(i64);
    if (is_gray) {
        for (GRAY_ACI_INDICES) |idx| {
            const d = aciDistance(idx, ir, ig, ib);
            if (d < best_d) {
                best_d = d;
                best = idx;
            }
        }
    } else {
        var idx: u32 = 1;
        while (idx <= 255) : (idx += 1) {
            const d = aciDistance(idx, ir, ig, ib);
            if (d < best_d) {
                best_d = d;
                best = idx;
            }
        }
    }
    return best;
}

fn aciDistance(idx: u32, r: i64, g: i64, b: i64) i64 {
    const e = ACI_RGB[idx];
    const dr = r - @as(i64, e[0]);
    const dg = g - @as(i64, e[1]);
    const db = b - @as(i64, e[2]);
    return dr * dr + dg * dg + db * db;
}

/// null = ByLayer (no explicit group 62).
fn aciForEntry(entry: mat_table_mod.MaterialEntry) ?u32 {
    const d = mat_table_mod.DEFAULT_MATERIAL;
    if (std.mem.eql(u8, entry.name, d.name) and
        entry.r == d.r and entry.g == d.g and entry.b == d.b and entry.a == d.a)
    {
        return null;
    }
    return rgbToAutocadIndex(entry.r, entry.g, entry.b);
}

const LayerColor = struct {
    name: []const u8,
    color_index: u32,
};

fn buildLayerColors(
    file: *IfcFile,
    allocator: std.mem.Allocator,
    exportable: []const usize,
    colors: *const color_mod.ColorIndex,
) ![]LayerColor {
    const Slot = struct { color_index: u32, resolved: bool, probes: u8 };
    var layer_map: std.StringHashMapUnmanaged(Slot) = .empty;
    defer layer_map.deinit(allocator);

    for (exportable) |i| {
        const inst = file.instanceAt(i);
        const canonical_name = mapToLayerName(inst.type_name);
        const gop = try layer_map.getOrPut(allocator, canonical_name);
        if (!gop.found_existing) {
            gop.value_ptr.* = .{ .color_index = DEFAULT_COLOR_INDEX, .resolved = false, .probes = 0 };
        }
        if (gop.value_ptr.resolved or gop.value_ptr.probes >= MAX_COLOR_PROBES) continue;
        gop.value_ptr.probes += 1;
        if (colors.colorFor(file, inst.id)) |color| {
            gop.value_ptr.color_index = rgbToAutocadIndex(color.r, color.g, color.b);
            gop.value_ptr.resolved = true;
        }
    }

    const fallback = try layer_map.getOrPut(allocator, FALLBACK_LAYER);
    if (!fallback.found_existing) {
        fallback.value_ptr.* = .{ .color_index = DEFAULT_COLOR_INDEX, .resolved = false, .probes = 0 };
    }

    const layers = try allocator.alloc(LayerColor, layer_map.count());
    var i: usize = 0;
    var iter = layer_map.iterator();
    while (iter.next()) |entry| {
        layers[i] = .{ .name = entry.key_ptr.*, .color_index = entry.value_ptr.color_index };
        i += 1;
    }

    wasm_sort.sortUnstable(LayerColor, layers, {}, struct {
        fn lessThan(_: void, a: LayerColor, b: LayerColor) bool {
            return std.mem.lessThan(u8, a.name, b.name);
        }
    }.lessThan);

    return layers;
}

/// Serialize as DXF R12 ASCII.
pub fn write(
    file: *IfcFile,
    w: *std.Io.Writer,
    geom_opts: common.ConvertGeomOptions,
) !common.ExportStats {
    var prepared = try tess.PreparedGeometry.init(file, geom_opts, false, .stream, geom.targetAllocator());
    defer prepared.deinit();
    const a = prepared.allocator();
    const element_count = prepared.exportable.len;

    const options = geom_opts.dxf orelse Options{};
    const scale: f64 = switch (options.units) {
        .model => 1,
        .m, .mm => (prepared.preparation.strict_unit_scale orelse return error.InvalidGeometryScale) * @as(f64, if (options.units == .mm) 1000 else 1),
    };
    if (!std.math.isFinite(scale) or scale <= 0) return error.InvalidGeometryScale;
    const heap = prepared.preparation.allocator;
    var color_index = if (options.colors == .none) color_mod.ColorIndex{} else try color_mod.ColorIndex.build(file, heap);
    defer color_index.deinit(heap);

    const layers: []const LayerColor = if (options.layers == .class) try buildLayerColors(file, a, prepared.exportable, &color_index) else &.{};
    const layer_count = if (options.layers == .product) element_count + 1 else layers.len;
    // Group 70 is a signed short. One slot is reserved for layer 0.
    if (layer_count >= std.math.maxInt(i16)) return error.GeometryTooLarge;

    // --- DXF Header section -------------------------------------------------
    try w.writeAll("0\nSECTION\n");
    try w.writeAll("2\nHEADER\n");
    try w.writeAll("9\n$ACADVER\n1\nAC1009\n"); // R12
    try w.writeAll("9\n$HANDSEED\n5\nFFFFF\n");
    try w.writeAll("0\nENDSEC\n");

    // --- DXF Tables section (layers) ---------------------------------------
    try w.writeAll("0\nSECTION\n");
    try w.writeAll("2\nTABLES\n");

    // LTYPE table (line types) - minimal
    try w.writeAll("0\nTABLE\n");
    try w.writeAll("2\nLTYPE\n");
    try w.writeAll("70\n1\n");
    try w.writeAll("0\nLTYPE\n");
    try w.writeAll("2\nCONTINUOUS\n");
    try w.writeAll("70\n0\n");
    try w.writeAll("3\nSolid line\n");
    try w.writeAll("72\n65\n");
    try w.writeAll("73\n0\n");
    try w.writeAll("40\n0.0\n");
    try w.writeAll("0\nENDTAB\n");

    // LAYER table with one layer per IFC class
    try w.writeAll("0\nTABLE\n");
    try w.writeAll("2\nLAYER\n");
    try w.print("70\n{d}\n", .{layer_count + 1}); // Layer count (including default layer 0)

    // Default layer 0 (always required)
    try w.writeAll("0\nLAYER\n");
    try w.writeAll("2\n0\n");
    try w.writeAll("70\n0\n");
    try w.writeAll("62\n7\n"); // Color 7 (white/black)
    try w.writeAll("6\nCONTINUOUS\n");

    for (layers) |layer| try writeLayer(w, layer.name, layer.color_index);
    if (options.layers == .product) {
        // The fallback layer is also available if no products yield geometry.
        try writeLayer(w, FALLBACK_LAYER, DEFAULT_COLOR_INDEX);
        for (prepared.exportable) |row| {
            const id = file.ids.items[row];
            var buf: [24]u8 = undefined;
            const layer = try std.fmt.bufPrint(&buf, "P{d}", .{id});
            const color = if (color_index.colorFor(file, id)) |c| rgbToAutocadIndex(c.r, c.g, c.b) else DEFAULT_COLOR_INDEX;
            try writeLayer(w, layer, color);
        }
    }

    try w.writeAll("0\nENDTAB\n");
    try w.writeAll("0\nENDSEC\n");

    // --- DXF Entities section ---------------------------------------------
    try w.writeAll("0\nSECTION\n");
    try w.writeAll("2\nENTITIES\n");

    var exported_products: usize = 0;
    var skipped_products: usize = 0;
    var skips = common.SkipTally.init(a, file);
    defer skips.deinit();
    var pf: PolyfaceScratch = .{ .scale = scale, .faces_only = options.geometry == .faces };
    defer pf.deinit(heap);
    var batches: @import("ordered_writer.zig").GroupWriter(DxfEntry, 1024 * 1024) = .{
        .allocator = heap,
        .destination = w,
        .workers = tess.threadCount(4),
    };
    defer batches.deinit();

    for (prepared.exportable, 0..) |i, ordinal| {
        if (ordinal == prepared.window.end) try batches.flush();
        try prepared.advance(file, geom_opts, ordinal);
        const inst = file.instanceAt(i);
        const groups = prepared.productGroups(ordinal) orelse {
            skipped_products += 1;
            if (prepared.outcomes[ordinal] == .empty_geometry) skips.recordEmpty() else skips.recordSkipped(inst);
            continue;
        };

        exported_products += 1;
        skips.recordExported(inst);
        const layer_name = switch (options.layers) {
            .class => mapToLayerName(inst.type_name),
            .single => "0",
            .product => "",
        };

        // Per-item color: IfcStyledItem on item wins over product material.
        for (groups) |*g| {
            if (g.mesh.nv == 0 or g.mesh.nt == 0) continue;
            const color = if (options.colors == .item)
                aciForEntry(mat_table_mod.colorForItemEntry(&color_index, file, inst, g.item_id))
            else
                null;
            const entry: DxfEntry = .{
                .group = g,
                .local = prepared.isLocal(ordinal),
                .product = inst.id,
                .layer = layer_name,
                .color = color,
                .scale = scale,
            };
            const estimate = 256 +| @as(usize, g.mesh.nv) *| 96 +| @as(usize, g.mesh.nt) *| 72;
            if (pf.faces_only or !try batches.enqueue(entry, estimate)) try entry.write(w, heap, &pf);
        }
    }
    try batches.flush();

    var bare_scratch = std.heap.ArenaAllocator.init(heap);
    defer bare_scratch.deinit();
    for (prepared.bare_solid_ids) |id| {
        defer _ = bare_scratch.reset(.{ .retain_with_limit = 512 * 1024 });
        const solid = file.byId(id).?;
        var mesh = (try tess.tessellateBareForExportWithQualityReported(
            prepared.preparation.allocator,
            file,
            bare_scratch.allocator(),
            solid,
            prepared.preparation.curve_quality,
            geom_opts.diagnostics,
        )) orelse continue;
        defer mesh.deinit();
        try writeMesh(w, if (options.layers == .single) "0" else FALLBACK_LAYER, null, &mesh, heap, &pf);
    }

    try w.writeAll("0\nENDSEC\n");

    // --- DXF Footer ---------------------------------------------------------
    try w.writeAll("0\nEOF\n");

    try common.checkCoordinateRefusals(prepared.coordinate_failures, geom_opts);
    return common.ExportStats{
        .attempted = element_count,
        .exported = exported_products,
        .skipped = skipped_products,
        .skips = skips.summary(),
    };
}

/// DXF polyface indices are signed 16-bit; split above this limit.
const PF_CHUNK_LIMIT: usize = 32_000;

const DxfEntry = struct {
    group: *const geom.ItemMesh,
    local: bool,
    product: u64,
    layer: []const u8,
    color: ?u32,
    scale: f64,

    pub fn writeBatch(entries: []const DxfEntry, w: *std.Io.Writer, heap: std.mem.Allocator) !void {
        var pf: PolyfaceScratch = .{ .scale = entries[0].scale };
        defer pf.deinit(heap);
        for (entries) |entry| try entry.write(w, heap, &pf);
    }

    fn write(self: DxfEntry, w: *std.Io.Writer, heap: std.mem.Allocator, pf: *PolyfaceScratch) !void {
        try w.print("999\nIFC product:{d} item:{d}\n", .{ self.product, self.group.item_id });
        // An empty name means a per-product layer. Keep its text local to
        // this write, as the calling thread may already be on another item.
        var buf: [24]u8 = undefined;
        const layer = if (self.layer.len == 0) try std.fmt.bufPrint(&buf, "P{d}", .{self.product}) else self.layer;
        if (self.local) {
            var expanded = try pf.placement.expand(heap, self.group.*);
            defer expanded.deinit();
            try writeMesh(w, layer, self.color, &expanded, heap, pf);
        } else try writeMesh(w, layer, self.color, &self.group.mesh, heap, pf);
    }
};

const PolyfaceScratch = struct {
    placement: tess.PlacementScratch = .{},
    remap: std.ArrayListUnmanaged(i16) = .empty,
    used: std.ArrayListUnmanaged(u32) = .empty,
    faces: std.ArrayListUnmanaged([3]u16) = .empty,
    scale: f64 = 1,
    faces_only: bool = false,

    fn deinit(self: *PolyfaceScratch, a: std.mem.Allocator) void {
        self.placement.deinit(a);
        self.faces.deinit(a);
        self.used.deinit(a);
        self.remap.deinit(a);
    }
};

fn writeLayer(w: *std.Io.Writer, name: []const u8, color: u32) !void {
    try w.print("0\nLAYER\n2\n{s}\n70\n0\n62\n{d}\n6\nCONTINUOUS\n", .{ name, color });
}

fn coordinate(value: f64, scale: f64) !f64 {
    const result = value * scale;
    if (!std.math.isFinite(result) or (result == 0 and value != 0)) return error.InvalidGeometryScale;
    return result;
}

fn writeMesh(w: *std.Io.Writer, layer: []const u8, color: ?u32, mesh: anytype, a: std.mem.Allocator, pf: *PolyfaceScratch) !void {
    if (!pf.faces_only) return writePolyfaceMesh(w, layer, color, mesh, a, pf);
    var cw: ChunkWriter = .{ .w = w };
    for (0..mesh.nt) |i| {
        try cw.ensure(128 + layer.len + 12 * ChunkWriter.f64_max_len);
        cw.appendBytes("0\n3DFACE\n8\n");
        cw.appendBytes(layer);
        if (color) |aci| {
            cw.appendBytes("\n62\n");
            cw.appendU32(aci);
        }
        // DXF triangles repeat the third vertex as the fourth corner.
        inline for (0..4) |corner| {
            const vertex = mesh.tris[3 * i + @min(corner, 2)];
            inline for (0..3) |axis| {
                cw.appendBytes(std.fmt.comptimePrint("\n{d}\n", .{10 * (axis + 1) + corner}));
                cw.appendCoordinate(try coordinate(mesh.verts[3 * vertex + axis], pf.scale));
            }
        }
        cw.appendByte('\n');
    }
    try cw.flush();
}

fn writePolyfaceMesh(
    w: *std.Io.Writer,
    layer_name: []const u8,
    color_index: ?u32,
    mesh: anytype,
    a: std.mem.Allocator,
    pf: *PolyfaceScratch,
) !void {
    try pf.remap.resize(a, mesh.nv);
    @memset(pf.remap.items, -1);
    pf.used.clearRetainingCapacity();
    pf.faces.clearRetainingCapacity();

    var ti: usize = 0;
    while (ti < mesh.nt) : (ti += 1) {
        const idx = [3]usize{
            mesh.tris[3 * ti + 0],
            mesh.tris[3 * ti + 1],
            mesh.tris[3 * ti + 2],
        };
        var new_verts: usize = 0;
        for (idx) |v| {
            if (pf.remap.items[v] < 0) new_verts += 1;
        }
        if (pf.used.items.len + new_verts > PF_CHUNK_LIMIT or pf.faces.items.len >= PF_CHUNK_LIMIT) {
            try flushPolyfaceChunk(w, layer_name, color_index, mesh, pf);
        }
        var local: [3]u16 = undefined;
        for (idx, 0..) |v, k| {
            if (pf.remap.items[v] < 0) {
                try pf.used.append(a, @intCast(v));
                pf.remap.items[v] = @intCast(pf.used.items.len); // 1-based
            }
            local[k] = @intCast(pf.remap.items[v]);
        }
        try pf.faces.append(a, local);
    }
    try flushPolyfaceChunk(w, layer_name, color_index, mesh, pf);
}

fn flushPolyfaceChunk(
    w: *std.Io.Writer,
    layer_name: []const u8,
    color_index: ?u32,
    mesh: anytype,
    pf: *PolyfaceScratch,
) !void {
    if (pf.faces.items.len == 0) return;

    try w.writeAll("0\nPOLYLINE\n");
    try w.print("8\n{s}\n", .{layer_name});
    if (color_index) |ci| try w.print("62\n{d}\n", .{ci});
    try w.writeAll("66\n1\n"); // vertices follow
    try w.writeAll("10\n0\n20\n0\n30\n0\n"); // dummy point (required by R12)
    try w.writeAll("70\n64\n"); // polyface mesh flag
    try w.print("71\n{d}\n", .{pf.used.items.len});
    try w.print("72\n{d}\n", .{pf.faces.items.len});

    var cw: ChunkWriter = .{ .w = w };

    const vertex_rec_max = 32 + layer_name.len + 3 * ChunkWriter.f64_max_len;
    for (pf.used.items) |gv| {
        try cw.ensure(vertex_rec_max);
        cw.appendBytes("0\nVERTEX\n8\n");
        cw.appendBytes(layer_name);
        cw.appendBytes("\n10\n");
        cw.appendCoordinate(try coordinate(mesh.verts[3 * gv + 0], pf.scale));
        cw.appendBytes("\n20\n");
        cw.appendCoordinate(try coordinate(mesh.verts[3 * gv + 1], pf.scale));
        cw.appendBytes("\n30\n");
        cw.appendCoordinate(try coordinate(mesh.verts[3 * gv + 2], pf.scale));
        cw.appendBytes("\n70\n192\n"); // polyface mesh vertex (64|128)
    }

    const face_rec_max = 48 + layer_name.len + 3 * ChunkWriter.u32_max_len;
    for (pf.faces.items) |f| {
        try cw.ensure(face_rec_max);
        cw.appendBytes("0\nVERTEX\n8\n");
        cw.appendBytes(layer_name);
        cw.appendBytes("\n10\n0\n20\n0\n30\n0\n70\n128\n71\n"); // face record
        cw.appendU32(f[0]);
        cw.appendBytes("\n72\n");
        cw.appendU32(f[1]);
        cw.appendBytes("\n73\n");
        cw.appendU32(f[2]);
        cw.appendByte('\n');
    }
    try cw.flush();

    try w.writeAll("0\nSEQEND\n");
    try w.print("8\n{s}\n", .{layer_name});

    for (pf.used.items) |gv| pf.remap.items[gv] = -1;
    pf.used.clearRetainingCapacity();
    pf.faces.clearRetainingCapacity();
}

const parser = host.parser;

test "DXF: complete structure validation with real geometry" {
    const a = std.testing.allocator;
    const src =
        \\ISO-10303-21;
        \\HEADER;
        \\FILE_DESCRIPTION((''),'2;1');
        \\FILE_NAME('r','2024',('a'),('a'),'a','a','');
        \\FILE_SCHEMA(('IFC4'));
        \\ENDSEC;
        \\DATA;
        \\#11=IFCDIRECTION((0.,0.,1.));
        \\#20=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,3.0,3.0);
        \\#21=IFCEXTRUDEDAREASOLID(#20,$,#11,4.6);
        \\ENDSEC;
        \\END-ISO-10303-21;
    ;
    var file = try parser.parseBytes(a, src, "complete.ifc");
    defer file.deinit();

    var aw: std.Io.Writer.Allocating = .init(a);
    defer aw.deinit();
    const stats = try write(&file, &aw.writer, common.ConvertGeomOptions.defaultOptions());
    const out = try aw.toOwnedSlice();
    defer a.free(out);

    // --- Section validation ---
    const sections = [_][]const u8{
        "0\nSECTION\n2\nHEADER\n",
        "0\nSECTION\n2\nTABLES\n",
        "0\nSECTION\n2\nENTITIES\n",
    };
    for (sections) |section| {
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, out, section));
    }

    // --- EOF / ENDSEC validation ---
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, out, "0\nEOF\n"));
    try std.testing.expectEqual(@as(usize, 3), std.mem.count(u8, out, "0\nENDSEC\n"));

    // --- Layer validation ---
    try std.testing.expect(std.mem.indexOf(u8, out, "2\n0\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "2\nIFCPRODUCT\n") != null);

    // --- Polyface validation ---
    const polyline_count = std.mem.count(u8, out, "0\nPOLYLINE\n");
    try std.testing.expect(polyline_count >= 1);
    try std.testing.expectEqual(polyline_count, std.mem.count(u8, out, "0\nSEQEND\n"));
    try std.testing.expect(std.mem.count(u8, out, "70\n128\n") >= 12);

    // --- Statistics: the bare solid is not a product, so stats stay zero ---
    try std.testing.expectEqual(@as(usize, 0), stats.attempted);
    try std.testing.expectEqual(@as(usize, 0), stats.exported);
}

test "DXF: writePolyfaceMesh splits meshes above the 16-bit index limit" {
    // A triangle strip where face i uses vertices {i, i+1, i+2}: 40000 faces
    // over 40002 vertices, forcing a split into two POLYLINE chunks (DXF
    // polyface indices are signed 16-bit).
    const a = std.testing.allocator;
    const nt: u32 = 40_000;
    const nv: u32 = nt + 2;

    const verts = try a.alloc(f32, nv * 3);
    defer a.free(verts);
    for (0..nv) |i| {
        verts[3 * i + 0] = @floatFromInt(i);
        verts[3 * i + 1] = 0;
        verts[3 * i + 2] = 0;
    }
    const tris = try a.alloc(u32, nt * 3);
    defer a.free(tris);
    for (0..nt) |i| {
        tris[3 * i + 0] = @intCast(i);
        tris[3 * i + 1] = @intCast(i + 1);
        tris[3 * i + 2] = @intCast(i + 2);
    }
    const mesh = Mesh{
        .allocator = a,
        .nv = nv,
        .nt = nt,
        .verts = verts,
        .norms = &.{},
        .tris = tris,
    };

    var aw: std.Io.Writer.Allocating = .init(a);
    defer aw.deinit();
    var pf: PolyfaceScratch = .{};
    defer pf.deinit(a);
    try writePolyfaceMesh(&aw.writer, "IFCWALL", null, &mesh, a, &pf);
    const out = try aw.toOwnedSlice();
    defer a.free(out);

    // Two chunks, each within the limit; all faces accounted for.
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, out, "0\nPOLYLINE\n"));
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, out, "0\nSEQEND\n"));
    try std.testing.expectEqual(@as(usize, nt), std.mem.count(u8, out, "70\n128\n"));
    try std.testing.expectEqual(@as(usize, nv), std.mem.count(u8, out, "70\n192\n") - 2); // 2 boundary verts re-emitted

    // Declared per-chunk vertex counts stay under the DXF ceiling.
    var lines = std.mem.splitScalar(u8, out, '\n');
    var declared_max: usize = 0;
    var after_pf_flag = false;
    while (lines.next()) |code_line| {
        if (code_line.len == 0) continue;
        const value_line = lines.next() orelse break;
        if (std.mem.eql(u8, code_line, "70") and std.mem.eql(u8, value_line, "64")) {
            after_pf_flag = true;
        } else if (after_pf_flag and std.mem.eql(u8, code_line, "71")) {
            declared_max = @max(declared_max, try std.fmt.parseInt(usize, value_line, 10));
            after_pf_flag = false;
        }
    }
    try std.testing.expect(declared_max > 0);
    try std.testing.expect(declared_max <= 32_767);
}
