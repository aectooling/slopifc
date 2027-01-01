//! Versioned native geometry descriptors. No Python or managed-runtime types.
const std = @import("std");
const IfcFile = @import("parser/ifc_file.zig").IfcFile;
const Schema = @import("schema/metadata.zig").Schema;
const prepared = @import("geom/prepared_geometry.zig");

pub const Span = extern struct {
    ptr: ?*const anyopaque = null,
    len: u64 = 0,

    pub fn of(data: []const u8) Span {
        return ofSlice(u8, data);
    }

    pub fn ofSlice(comptime T: type, items: []const T) Span {
        if (items.len == 0) return .{};
        return .{ .ptr = items.ptr, .len = @intCast(items.len) };
    }
};

pub const RenderDescriptor = extern struct {
    abi_version: u32 = 2,
    descriptor_size: u32 = @sizeOf(RenderDescriptor),
    feature_flags: u32 = 0,
    vertex_stride: u32 = 6,
    geometry_count: u32 = 0,
    instance_count: u32 = 0,
    batch_count: u32 = 0,
    material_count: u32 = 0,
    entity_count: u32 = 0,
    reserved0: u32 = 0,
    geometry_vertex_offsets: Span = .{},
    geometry_vertex_counts: Span = .{},
    geometry_index_offsets: Span = .{},
    geometry_index_counts: Span = .{},
    geometry_bounds: Span = .{},
    geometry_representation_item_ids: Span = .{},
    instance_geometry_indices: Span = .{},
    instance_material_indices: Span = .{},
    instance_entity_indices: Span = .{},
    instance_matrices: Span = .{},
    instance_flags: Span = .{},
    batch_geometry_indices: Span = .{},
    batch_material_indices: Span = .{},
    batch_instance_offsets: Span = .{},
    batch_instance_counts: Span = .{},
    batch_flags: Span = .{},
    material_rgba: Span = .{},
    material_name_data: Span = .{},
    material_name_offsets: Span = .{},
    entity_express_ids: Span = .{},
    entity_type_ids: Span = .{},
    model_origin: Span = .{},
    world_from_model: Span = .{},
    model_bounds: Span = .{},
    vertex_chunks: Span = .{},
    index_chunks: Span = .{},
    geometry_vertex_chunk_indices: Span = .{},
    geometry_index_chunk_indices: Span = .{},
    /// Selected products with a body to build, those in this result, and those
    /// that are missing from it. Counted whether or not a report was asked for.
    products_with_body: u64 = 0,
    products_emitted: u64 = 0,
    products_left_out: u64 = 0,
};

pub const implementation = prepared.Implementation(Span, RenderDescriptor);
pub const Result = implementation.Result;

fn values(comptime T: type, span: Span, expected: ?usize) ![]const T {
    if (expected) |n| if (span.len != n) return error.InvalidGeometry;
    if (span.len == 0) return &.{};
    const ptr = span.ptr orelse return error.InvalidGeometry;
    if (@intFromPtr(ptr) % @alignOf(T) != 0 or span.len > std.math.maxInt(usize) / @sizeOf(T)) return error.InvalidGeometry;
    return @as([*]const T, @ptrCast(@alignCast(ptr)))[0..@intCast(span.len)];
}

/// Measure existing render buffers without retaining the file, re-running
/// tessellation, or requiring a live native handle for copied snapshots.
pub fn bodies(allocator: std.mem.Allocator, d: *const RenderDescriptor, closed: []u8, area: []f64, volume: []f64) !void {
    const metrics = @import("geom/body_metrics.zig");
    const stride: usize = d.vertex_stride;
    const n: usize = d.instance_count;
    const count: usize = d.geometry_count;
    if (d.abi_version != 2 or d.descriptor_size != @sizeOf(RenderDescriptor) or d.reserved0 != 0 or
        (stride != 3 and stride != 6) or closed.len != n or area.len != n or volume.len != n) return error.InvalidGeometry;
    const vertex_chunks = try values(Span, d.vertex_chunks, null);
    const index_chunks = try values(Span, d.index_chunks, null);
    const vc = try values(u32, d.geometry_vertex_chunk_indices, count);
    const ic = try values(u32, d.geometry_index_chunk_indices, count);
    const vo = try values(u32, d.geometry_vertex_offsets, count);
    const io = try values(u32, d.geometry_index_offsets, count);
    const vn = try values(u32, d.geometry_vertex_counts, count);
    const num_indices = try values(u32, d.geometry_index_counts, count);
    const geometry = try values(u32, d.instance_geometry_indices, n);
    const matrices = try values(f32, d.instance_matrices, n * 16);

    // Group by geometry even when instance rows are interleaved. Write to
    // original row numbers and release each mesh's scratch before the next.
    const none = std.math.maxInt(u32);
    const first = try allocator.alloc(u32, count);
    defer allocator.free(first);
    @memset(first, none);
    const next = try allocator.alloc(u32, n);
    defer allocator.free(next);
    for (geometry, 0..) |g, i| {
        if (g >= count) return error.InvalidGeometry;
        next[i] = first[g];
        first[g] = @intCast(i);
    }
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    for (first, 0..) |head, g| {
        if (head == none) continue;
        if (vc[g] >= vertex_chunks.len or ic[g] >= index_chunks.len) return error.InvalidGeometry;
        const vertices = try values(f32, vertex_chunks[vc[g]], null);
        const indices = try values(u32, index_chunks[ic[g]], null);
        const v_end = (@as(usize, vo[g]) + vn[g]) * stride;
        const i_end = @as(usize, io[g]) + num_indices[g];
        if (v_end > vertices.len or i_end > indices.len) return error.InvalidGeometry;
        _ = arena.reset(.retain_capacity);
        var shape = try metrics.measure(arena.allocator(), vertices[vo[g] * stride .. v_end], stride, vo[g], indices[io[g]..i_end]);
        var row: usize = head;
        while (row != none) : (row = next[row]) {
            const result = try shape.placed(arena.allocator(), matrices[16 * row ..][0..16]);
            closed[row] = @intFromBool(result.closed);
            area[row] = result.area;
            volume[row] = result.volume;
        }
    }
}

const EntityLookup = struct {
    file: *IfcFile,
    schema: ?Schema,

    pub fn indexOfExpressId(self: EntityLookup, id: u64) u32 {
        return self.file.rowById(id) orelse std.math.maxInt(u32);
    }

    pub fn expressIdAt(self: EntityLookup, row: u32) u64 {
        return self.file.instanceAt(row).id;
    }

    pub fn typeIdAt(self: EntityLookup, row: u32) u16 {
        const schema = self.schema orelse return std.math.maxInt(u16);
        return schema.entityIndex(self.file.instanceAt(row).type_name) orelse std.math.maxInt(u16);
    }
};

pub const allowed_flags = prepared.prepare_flag_scope_building |
    prepared.prepare_flag_scope_analytical | prepared.prepare_flag_scope_void |
    prepared.prepare_flag_subtract_openings | prepared.prepare_flag_coordinate_to_origin |
    prepared.prepare_flag_include_bounds | prepared.prepare_flag_include_normals | prepared.prepare_flag_crease_normals;

/// Optional inputs of `prepare`. The defaults prepare every product, as fast
/// as the machine allows, without a report.
pub const Options = struct {
    representation: @import("geom/representation.zig").Selector = .{},
    express_ids: ?[]const u64 = null,
    /// Belongs to the caller, and stays readable if preparation fails.
    report: ?*@import("geom/diagnostics.zig").Report = null,
    quality: ?@import("geom/curve_quality.zig").Options = null,
    cancellation: ?*const std.atomic.Value(u32) = null,
    execution: prepared.Execution = .{ .workers = 0 },
    /// Conversion only: choose the frame that keeps most products.
    auto_glb_frame: bool = false,
};

pub fn build(allocator: std.mem.Allocator, file: *IfcFile, flags: u32) !Result {
    return buildCancellable(allocator, file, flags, null);
}

pub fn buildCancellable(allocator: std.mem.Allocator, file: *IfcFile, flags: u32, cancellation: ?*const std.atomic.Value(u32)) !Result {
    return buildSelected(allocator, file, flags, cancellation, null);
}

pub fn buildSelected(allocator: std.mem.Allocator, file: *IfcFile, flags: u32, cancellation: ?*const std.atomic.Value(u32), express_ids: ?[]const u64) !Result {
    return buildSelectedReported(allocator, file, flags, cancellation, express_ids, null);
}

/// Opt-in Zig coverage API. The report and its bounded detail storage belong to
/// the caller and remain readable if strict preparation rejects the geometry.
pub fn buildReported(allocator: std.mem.Allocator, file: *IfcFile, flags: u32, cancellation: ?*const std.atomic.Value(u32), report: ?*@import("geom/diagnostics.zig").Report) !Result {
    return buildSelectedReported(allocator, file, flags, cancellation, null, report);
}

/// Report only selected products while retaining the complete dependency model.
pub fn buildSelectedReported(allocator: std.mem.Allocator, file: *IfcFile, flags: u32, cancellation: ?*const std.atomic.Value(u32), express_ids: ?[]const u64, report: ?*@import("geom/diagnostics.zig").Report) !Result {
    return buildSelectedReportedQuality(allocator, file, flags, cancellation, express_ids, report, null);
}

/// Curve quality is immutable for this preparation and its mapped-mesh cache.
pub fn buildSelectedReportedQuality(allocator: std.mem.Allocator, file: *IfcFile, flags: u32, cancellation: ?*const std.atomic.Value(u32), express_ids: ?[]const u64, report: ?*@import("geom/diagnostics.zig").Report, quality: ?@import("geom/curve_quality.zig").Options) !Result {
    return prepare(allocator, file, flags, .{ .express_ids = express_ids, .report = report, .quality = quality, .cancellation = cancellation });
}

/// Internal conversion entry: direct prepare calls retain their requested frame.
pub fn buildSelectedForGlb(allocator: std.mem.Allocator, file: *IfcFile, flags: u32, cancellation: ?*const std.atomic.Value(u32), express_ids: ?[]const u64, report: ?*@import("geom/diagnostics.zig").Report, quality: ?@import("geom/curve_quality.zig").Options) !Result {
    return prepareInternal(allocator, file, flags, .{ .express_ids = express_ids, .report = report, .quality = quality, .cancellation = cancellation, .auto_glb_frame = true }, true);
}

pub fn prepare(allocator: std.mem.Allocator, file: *IfcFile, flags: u32, options: Options) !Result {
    return prepareInternal(allocator, file, flags, options, false);
}

fn prepareInternal(allocator: std.mem.Allocator, file: *IfcFile, flags: u32, options: Options, glb: bool) !Result {
    const allowed = if (glb) allowed_flags | prepared.glb_mesh_preview else allowed_flags;
    if (flags & ~allowed != 0 or flags & (prepared.prepare_flag_scope_building |
        prepared.prepare_flag_scope_analytical | prepared.prepare_flag_scope_void) == 0)
        return error.InvalidOptions;
    // GLB serializes Express IDs and original names, never the ABI schema
    // indices. Only this writer can use the geometry-only IFC4X2 hierarchy.
    const name = file.header.schemaName() orelse "";
    const schema = Schema.forName(name);
    if (schema == null and !(glb and std.ascii.eqlIgnoreCase(name, "IFC4X2"))) return error.UnsupportedSchema;
    const lookup = EntityLookup{ .file = file, .schema = schema };
    return implementation.buildSelectedWithFrame(allocator, file, lookup, flags, options.cancellation, options.express_ids, options.report, options.quality, options.execution, options.auto_glb_frame, options.representation) catch |err| {
        if (options.report) |r| switch (err) {
            error.OutOfMemory => r.fatal(.out_of_memory),
            error.GeometryTooLarge => r.fatal(.resource_limit),
            error.Cancelled => r.fatal(.cancelled),
            else => {},
        };
        return err;
    };
}

comptime {
    if (@sizeOf(usize) == 8) {
        std.debug.assert(@sizeOf(Span) == 16);
        std.debug.assert(@offsetOf(Span, "len") == 8);
        std.debug.assert(@offsetOf(RenderDescriptor, "geometry_vertex_offsets") == 40);
        std.debug.assert(@sizeOf(RenderDescriptor) == 512);
    }
}

test "IFC4X2 GLB conversion selects occurrences without assigning another schema's ABI indices" {
    const a = std.testing.allocator;
    const source = comptime @import("testing/step_fixture.zig").document("Ifc4x2", &.{
        "#1=IFCDIRECTION((0.,0.,1.));",
        "#2=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,2.,3.);",
        "#3=IFCEXTRUDEDAREASOLID(#2,$,#1,4.);",
        "#4=IFCSHAPEREPRESENTATION($,'Body','SweptSolid',(#3));",
        "#5=IFCPRODUCTDEFINITIONSHAPE($,$,(#4));",
        "#6=IFCBUILDINGELEMENTPROXYTYPE('type',$,$,$,$,$,(#7),$,$,.NOTDEFINED.);",
        "#7=IFCREPRESENTATIONMAP($,#4);",
        "#8=IFCPROPERTYSET('pset',$,$,$,());",
        "#9=IFCBEARING('bearing',$,$,$,$,$,#5,$,.NOTDEFINED.);",
        "#10=IFCBRIDGEPART('part',$,$,$,$,$,#5,$,$,$);",
        "#11=IFCSPACE('space',$,$,$,$,$,#5,$,$,$,$);",
        "#12=IFCUNITARYEQUIPMENT('equipment',$,$,$,$,$,#5,$,$);",
    });
    var file = IfcFile.init(a, "bridge.ifc");
    defer file.deinit();
    try file.loadFromBytes(source);
    const flags = prepared.prepare_flag_scope_building;
    try std.testing.expectError(error.UnsupportedSchema, build(a, &file, flags));
    var report: @import("geom/diagnostics.zig").Report = .{};
    var result = try buildSelectedForGlb(a, &file, flags, null, null, &report, null);
    defer result.render_storage.deinit(a);
    try std.testing.expectEqualSlices(u64, &.{ 9, 10, 12 }, result.render_storage.entity_express_ids);
    try std.testing.expectEqual(3, report.counts.attempted_products);
    for (result.render_storage.entity_type_ids) |id| try std.testing.expectEqual(std.math.maxInt(u16), id);
}

test "building scope selects non-element bodies per instance and reports unsupported placements" {
    const diagnostics = @import("geom/diagnostics.zig");
    const source = comptime @import("testing/step_fixture.zig").document("IFC4X3_ADD2", &.{
        "#1=IFCDIRECTION((0.,0.,1.));",
        "#2=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,2.,3.);",
        "#3=IFCEXTRUDEDAREASOLID(#2,$,#1,4.);",
        "#4=IFCSHAPEREPRESENTATION($,'bOdY','SweptSolid',(#3));",
        "#5=IFCSHAPEREPRESENTATION($,'Axis','Curve3D',(#3));",
        "#6=IFCPRODUCTDEFINITIONSHAPE($,$,(#5,#4));",
        "#7=IFCPRODUCTDEFINITIONSHAPE($,$,(#5));",
        "#8=IFCLINEARPLACEMENT($,$,$);",
        "#10=IFCROADPART('empty',$,$,$,$,$,$,$,$,$,$);",
        "#11=IFCROADPART('road',$,$,$,$,$,#6,$,$,$,$);",
        "#12=IFCALIGNMENT('alignment',$,$,$,$,$,#6,$);",
        "#13=IFCALIGNMENT('axis',$,$,$,$,$,#7,$);",
        "#14=IFCREFERENT('ref',$,$,$,$,$,#6,$);",
        "#15=IFCBUILDINGSTOREY('storey',$,$,$,$,$,#6,$,$,$);",
        "#16=IFCSPACE('space',$,$,$,$,$,#6,$,$,$,$);",
        "#17=IFCOPENINGELEMENT('opening',$,$,$,$,$,#6,$,$);",
        "#18=IFCREFERENT('linear',$,$,$,$,#8,#6,$);",
        "#19=IFCCARTESIANPOINT((0.,0.,0.));",
        "#20=IFCSHAPEREPRESENTATION($,'Body','Point',(#19));",
        "#21=IFCPRODUCTDEFINITIONSHAPE($,$,(#20));",
        "#22=IFCANNOTATION('survey',$,$,$,$,$,#21,.SURVEY.);",
        "#23=IFCANNOTATION('solid',$,$,$,$,$,#6,$);",
        "#24=IFCSPATIALZONE('zone',$,$,$,$,$,#6,$,$);",
        "#25=IFCEXTERNALSPATIALELEMENT('external',$,$,$,$,$,#6,$,$);",
    });
    const a = std.testing.allocator;
    var file = IfcFile.init(a, "products.ifc");
    defer file.deinit();
    try file.loadFromBytes(source);
    var records: [4]diagnostics.Record = undefined;
    var report: diagnostics.Report = .{ .records = &records };
    var result = try buildReported(a, &file, prepared.prepare_flag_scope_building, null, &report);
    defer result.render_storage.deinit(a);
    try std.testing.expectEqual(@as(u64, 6), report.counts.attempted_products);
    try std.testing.expectEqual(@as(u64, 5), report.counts.exported_products);
    try std.testing.expectEqualSlices(u64, &.{ 11, 12, 14, 15, 23 }, result.render_storage.entity_express_ids);
    try std.testing.expectEqual(@as(usize, 1), report.stored_count);
    try std.testing.expectEqual(@as(u64, 18), records[0].product_id);
    try std.testing.expectEqual(diagnostics.Reason.unsupported_placement, records[0].reason);
    var analytical = try build(a, &file, prepared.prepare_flag_scope_analytical);
    defer analytical.render_storage.deinit(a);
    try std.testing.expectEqualSlices(u64, &.{ 16, 24, 25 }, analytical.render_storage.entity_express_ids);
    var strict: diagnostics.Report = .{ .mode = .strict };
    try std.testing.expectError(error.IncompleteGeometry, buildSelectedReported(a, &file, prepared.prepare_flag_scope_building, null, &.{18}, &strict));
}

test "native geometry releases allocations on preparation failure" {
    var file = IfcFile.init(std.testing.allocator, "geometry.ifc");
    defer file.deinit();
    try file.loadFromBytes(@embedFile("testing/geometry.ifc.txt"));
    const flags = prepared.prepare_flag_scope_building | prepared.prepare_flag_include_normals |
        prepared.prepare_flag_include_bounds;
    const selected = &.{ @as(u64, 4294967396), 100, 100 };
    var counter = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var baseline = try buildSelected(counter.allocator(), &file, flags, null, selected);
    defer baseline.render_storage.deinit(counter.allocator());
    const allocation_count = counter.alloc_index;
    for (0..allocation_count + 1) |fail_index| {
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = fail_index });
        const allocator = failing.allocator();
        if (buildSelected(allocator, &file, flags, null, selected)) |value| {
            var result = value;
            defer result.render_storage.deinit(allocator);
            inline for (@typeInfo(implementation.RenderStorage).@"struct".field_names) |field_name| {
                const expected = @field(baseline.render_storage, field_name);
                const actual = @field(result.render_storage, field_name);
                if (comptime std.mem.eql(u8, field_name, "vertex_chunks") or std.mem.eql(u8, field_name, "index_chunks")) {
                    try std.testing.expectEqual(expected.spans.len, actual.spans.len);
                    for (expected.chunks, expected.spans, actual.chunks, actual.spans) |want, want_span, got, got_span| {
                        try std.testing.expectEqual(want_span.len, got_span.len);
                        try std.testing.expectEqualDeep(want[0..@intCast(want_span.len)], got[0..@intCast(got_span.len)]);
                    }
                } else {
                    try std.testing.expectEqualDeep(expected, actual);
                }
            }
        } else |err| {
            try std.testing.expect(err == error.OutOfMemory);
        }
        try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
    }
}
