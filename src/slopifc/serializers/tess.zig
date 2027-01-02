//! Shared serializer tessellation and `ChunkWriter` helpers.

const std = @import("std");
const builtin = @import("builtin");
const host = @import("host.zig").serializer_dependencies;
const common = host.common;
const real = host.edit_real;
const geom = host.geom;
const scope = host.scope;
const IfcFile = common.IfcFile;
const PreparationContext = geom.PreparationContext;
const Mesh = host.mesh.Mesh;
const text = host.text_geometry;
const absolute = host.faceted_error;
const SourceMarkers = host.preparation_context.SourceMarkers;
pub const ItemMesh = geom.ItemMesh;
pub const expandedMesh = text.expand;

/// One live placement at a time per writer or worker. Common meshes use
/// stack storage on native targets and a lazy buffer on WebAssembly.
/// Outliers have their own allocation, freed as soon as the mesh dies.
pub const PlacementScratch = struct {
    const len = 3 * 1024;
    xyz: if (builtin.single_threaded) []f64 else [len]f64 = if (builtin.single_threaded) &.{} else undefined,
    fixed: std.heap.FixedBufferAllocator = undefined,

    pub fn deinit(self: *PlacementScratch, heap: std.mem.Allocator) void {
        if (builtin.single_threaded) heap.free(self.xyz);
    }

    pub fn expand(self: *PlacementScratch, heap: std.mem.Allocator, group: ItemMesh) !text.Mesh {
        if (group.mesh.verts.len > len) return text.expand(heap, group);
        if (builtin.single_threaded and self.xyz.len == 0)
            self.xyz = heap.alloc(f64, len) catch return text.expand(heap, group);
        self.fixed = .init(std.mem.sliceAsBytes(self.xyz[0..]));
        return text.expand(self.fixed.allocator(), group);
    }
};

/// Result of preparing one exportable product. Writers use this state for
/// their own accounting and representation decisions.
pub const ProductOutcome = union(enum) {
    pub const ValidationFailure = struct {
        err: anyerror,
        groups: ?[]geom.ItemMesh = null,
    };

    no_geometry,
    empty_geometry,
    valid: []geom.ItemMesh,
    local: []geom.ItemMesh,
    validation_error: ValidationFailure,
};

pub const SourceProof = enum { none, missing_precision, source_witness, coordinate, source_topology, source_walk, alignment };

pub const BareFallbackMode = enum {
    collect,
    stream,
};

/// Source preparation shared by the text geometry serializers. Representation
/// writers borrow its slices and remain responsible only for output and stats.
pub const PreparedGeometry = struct {
    pub const BareMesh = struct {
        mesh: Mesh,
        solid_id: u64,
    };

    preparation: *PreparationContext,
    // Local meshes may borrow a canonical master until the last writer
    // finishes, including after the preparation threads have stopped.
    source: *PreparationContext,
    arena: std.heap.ArenaAllocator,
    /// Selected product rows in source order.
    exportable: []const usize,
    /// One outcome per `exportable` entry, indexed by product ordinal rather
    /// than file row, so bookkeeping scales with selected products.
    outcomes: []ProductOutcome,
    bare_meshes: []BareMesh,
    /// Eligible standalone solids; shared by collected and streaming writers.
    bare_solid_ids: []const u64,
    coordinate_failures: usize = 0,
    fallback_reasons: []SourceProof,
    window: Window,

    // The row index remains stable across windows. A window only owns the
    // meshes of its current span, including on writer failure. The same
    // preparation context survives so that shared mapped masters stay hot.
    const Window = struct {
        start: usize = 0,
        end: usize = 0,
        resolved: bool = false,

        pipeline: ?*Pipeline = null,

        fn close(self: *Window) void {
            if (self.pipeline) |p| p.deinit();
            self.pipeline = null;
        }

        fn prepare(self: *Window, reasons: []SourceProof) !usize {
            const p = self.pipeline.?;
            var local_report: geom.diagnostics.Report = .{ .capture_details = false };
            const target = p.options.diagnostics orelse &local_report;
            var coordinate_failures: usize = 0;
            var incomplete = false;
            self.start = self.end;
            while (self.end < p.rows.len) {
                const first = self.end;
                if (p.queue.len == 0) p.submit(first);
                p.wait();
                defer p.releaseReports();
                const count = @min(p.queue.next.load(.monotonic), p.queue.len);
                self.end += count;
                for (p.reports[0..count], first..) |*entry, ordinal| {
                    reasons[ordinal] = entry.proof_failure;
                    target.absorb(&entry.report, entry.records.items, p.file.ids.items[p.rows[ordinal]], entry.outcome, entry.exported);
                    coordinate_failures += entry.coordinate_failures;
                    if (entry.oom) {
                        target.fatal(.out_of_memory);
                        return error.OutOfMemory;
                    }
                    incomplete = incomplete or entry.outcome == .failed or entry.outcome == .partial or entry.outcome == .unsupported or entry.report.counts.fallback_count != 0;
                }
                if (p.streaming) break;
            }
            if (target.mode == .strict and incomplete) {
                target.fatal(.invalid_geometry);
                return error.IncompleteGeometry;
            }
            const resolved = try resolveOutcomes(p.outcomes[self.start..self.end]);
            self.resolved = self.resolved or resolved;
            if (self.end == p.rows.len) {
                // Earlier windows have retired. Keep the source cache through
                // formatting only if the last window still borrows masters.
                const context = p.context;
                const source = p.source;
                const current = p.outcomes[self.start..self.end];
                self.close();
                if (!borrowsMasters(current)) {
                    source.map_meshes.deinit();
                    source.map_meshes = host.mesh_cache.MapMeshCache.initWithBudget(source.allocator, 0);
                }
                context.map_meshes.deinit();
                context.map_meshes = host.mesh_cache.MapMeshCache.initWithBudget(context.allocator, 0);
                context.structural_meshes.deinit();
                context.structural_meshes = .empty;
            } else if (p.spawned != 0) {
                p.submit(self.end);
            }
            return coordinate_failures;
        }

        fn bare(self: Window, file: *IfcFile, a: std.mem.Allocator, heap: std.mem.Allocator, opts: common.ConvertGeomOptions, count: usize) ![]const u64 {
            if (self.end != count or self.resolved or opts.express_ids != null) return &.{};
            const ids = try bareSolidIds(file, a, heap);
            if (opts.diagnostics) |report| {
                for (ids) |id| report.bareFallback(id);
                if (ids.len != 0 and report.mode == .strict) return error.IncompleteGeometry;
            }
            return ids;
        }
    };

    const cache_budget = if (builtin.single_threaded) 8 * 1024 * 1024 else 32 * 1024 * 1024;

    /// OBJ and DXF call this in source order. Queued OBJ lines own their
    /// values, so no formatter holds a pointer into a retired product.
    pub fn advance(self: *PreparedGeometry, file: *IfcFile, opts: common.ConvertGeomOptions, ordinal: usize) !void {
        if (ordinal < self.window.end) return;
        std.debug.assert(ordinal == self.window.end and ordinal < self.exportable.len);
        const retired = self.outcomes[self.window.start..self.window.end];
        deinitOutcomes(retired, self.preparation.allocator);
        @memset(retired, .no_geometry);
        self.coordinate_failures += try self.window.prepare(self.fallback_reasons);
        self.bare_solid_ids = try self.window.bare(file, self.allocator(), self.preparation.allocator, opts, self.exportable.len);
    }

    pub fn init(
        file: *IfcFile,
        opts: common.ConvertGeomOptions,
        want_analytic: bool,
        bare_fallback_mode: BareFallbackMode,
        output_allocator: std.mem.Allocator,
    ) !PreparedGeometry {
        const preparation = try output_allocator.create(PreparationContext);
        errdefer output_allocator.destroy(preparation);
        preparation.* = try PreparationContext.initWithQuality(output_allocator, file, cache_budget, opts.curve_quality);
        errdefer preparation.deinit();
        const output_alloc = preparation.allocator;

        var arena = std.heap.ArenaAllocator.init(output_alloc);
        errdefer arena.deinit();
        const a = arena.allocator();

        var exportable: std.ArrayListUnmanaged(usize) = .empty;
        var selected: std.AutoHashMapUnmanaged(u64, void) = .empty;
        defer selected.deinit(output_alloc);
        if (opts.express_ids) |ids| for (ids) |id| {
            try selected.put(output_alloc, id, {});
        };
        var product_filter = scope.ProductFilter.init(file, opts);
        for (0..file.instanceCount()) |index| {
            if (opts.express_ids != null and !selected.contains(file.ids.items[index])) continue;
            if (product_filter.matchesAt(index)) {
                try exportable.append(a, index);
            }
        }

        // Only the source map cache is owned. The feature indexes are
        // borrowed from preparation. Keep the cache at a stable address.
        const source = try a.create(PreparationContext);
        source.* = .{
            .allocator = output_alloc,
            .openings = preparation.openings,
            .projections = preparation.projections,
            .curve_quality = preparation.curve_quality,
            .strict_unit_scale = preparation.strict_unit_scale,
            .map_meshes = host.mesh_cache.MapMeshCache.initForFileWithBudget(output_alloc, file, cache_budget),
        };
        source.map_meshes.borrow_identity_masters = true;
        errdefer source.map_meshes.deinit();

        const outcomes = try a.alloc(ProductOutcome, exportable.items.len);
        @memset(outcomes, .no_geometry);
        errdefer deinitOutcomes(outcomes, output_alloc);

        const strict = if (opts.diagnostics) |r| r.mode == .strict else false;
        // STEP may retry the complete export. Strict callers must finish the
        // geometry preflight before the first byte goes to their writer.
        const streaming = bare_fallback_mode == .stream and !strict and !want_analytic;
        const fallback_reasons = try a.alloc(SourceProof, outcomes.len);
        var window: Window = .{
            .pipeline = try Pipeline.init(preparation, source, file, opts, exportable.items, outcomes, want_analytic, streaming),
        };
        errdefer window.close();
        const coordinate_failures = try window.prepare(fallback_reasons);
        const bare_solid_ids = try window.bare(file, a, output_alloc, opts, exportable.items.len);

        var bare_meshes: std.ArrayListUnmanaged(BareMesh) = .empty;
        errdefer {
            for (bare_meshes.items) |*item| item.mesh.deinit();
        }
        // STEP collects every bare mesh before writing so fallback is
        // all-or-nothing. OBJ/DXF retain their streaming contract: one mesh is
        // produced at a time, and an error may follow earlier output bytes.
        if (bare_fallback_mode == .collect) {
            var bare_scratch = std.heap.ArenaAllocator.init(output_alloc);
            defer bare_scratch.deinit();
            for (bare_solid_ids) |id| {
                defer _ = bare_scratch.reset(.{ .retain_with_limit = 512 * 1024 });
                const solid = file.byId(id).?;
                const mesh = (try tessellateBareForExportWithQualityReported(
                    output_alloc,
                    file,
                    bare_scratch.allocator(),
                    solid,
                    preparation.curve_quality,
                    opts.diagnostics,
                )) orelse {
                    // A complete collected export cannot silently omit an
                    // eligible standalone solid beside successful ones.
                    if (opts.diagnostics) |report| {
                        report.bareInvalidGeometry(solid.id);
                        report.fatal(.invalid_geometry);
                    }
                    return error.IncompleteGeometry;
                };
                bare_meshes.append(a, .{ .mesh = mesh, .solid_id = solid.id }) catch |err| {
                    var owned_mesh = mesh;
                    owned_mesh.deinit();
                    return err;
                };
            }
        }

        return .{
            .preparation = preparation,
            .source = source,
            .arena = arena,
            .exportable = exportable.items,
            .outcomes = outcomes,
            .bare_meshes = bare_meshes.items,
            .bare_solid_ids = bare_solid_ids,
            .coordinate_failures = coordinate_failures,
            .fallback_reasons = fallback_reasons,
            .window = window,
        };
    }

    pub fn deinit(self: *PreparedGeometry) void {
        const output_alloc = self.preparation.allocator;
        self.window.close();
        deinitOutcomes(self.outcomes, output_alloc);
        for (self.bare_meshes) |*item| item.mesh.deinit();
        self.source.map_meshes.deinit();
        self.arena.deinit();
        self.preparation.deinit();
        output_alloc.destroy(self.preparation);
        self.* = undefined;
    }

    pub fn allocator(self: *PreparedGeometry) std.mem.Allocator {
        return self.arena.allocator();
    }

    /// Groups for the product at `ordinal` in `exportable`, if it has any.
    pub fn productGroups(self: *const PreparedGeometry, ordinal: usize) ?[]geom.ItemMesh {
        if (ordinal >= self.window.end) return null;
        return switch (self.outcomes[ordinal]) {
            .valid, .local => |groups| groups,
            else => null,
        };
    }

    pub fn isLocal(self: *const PreparedGeometry, ordinal: usize) bool {
        return ordinal < self.window.end and self.outcomes[ordinal] == .local;
    }

    pub fn hasProductGeometry(self: *const PreparedGeometry) bool {
        for (0..self.exportable.len) |ordinal| {
            if (self.productGroups(ordinal) != null) return true;
        }
        return false;
    }

    /// STEP keeps directly assigned SI prefixes, but converts other units in
    /// the writer. Validate those final f32 coordinates before any output.
    pub fn validateCoordinateScale(self: *const PreparedGeometry, scale: f32) !void {
        if (!std.math.isFinite(scale) or scale <= 0) return error.InvalidGeometryScale;
        for (0..self.exportable.len) |ordinal| {
            const groups = self.productGroups(ordinal) orelse continue;
            for (groups) |group| try validateScaledMesh(&group.mesh, scale);
        }
        for (self.bare_meshes) |item| try validateScaledMesh(&item.mesh, scale);
    }

    fn deinitOutcomes(outcomes: []ProductOutcome, output_alloc: std.mem.Allocator) void {
        for (outcomes) |outcome| switch (outcome) {
            .valid, .local => |groups| deinitGroups(groups, output_alloc),
            .validation_error => |failure| if (failure.groups) |groups| deinitGroups(groups, output_alloc),
            else => {},
        };
    }
};

fn validateScaledMesh(mesh: *const Mesh, scale: f32) !void {
    for (mesh.verts) |coordinate| {
        if (!std.math.isFinite(coordinate * scale)) return error.NonFiniteMeshCoordinate;
    }
}

fn bareSolidIds(file: *IfcFile, allocator: std.mem.Allocator, scratch_allocator: std.mem.Allocator) ![]const u64 {
    var solids = file.byType("IFCEXTRUDEDAREASOLID");
    if (solids.count() == 0) return &.{};

    // Ownership tracking is temporary; only the returned IDs need to survive.
    var scratch = std.heap.ArenaAllocator.init(scratch_allocator);
    defer scratch.deinit();
    const temporary = scratch.allocator();
    // Fallback is only for standalone solids. Boolean operands are not independent
    // geometry, including when their boolean has no product representation.
    var excluded: std.AutoHashMapUnmanaged(u64, void) = .empty;
    inline for (.{ "IFCBOOLEANRESULT", "IFCBOOLEANCLIPPINGRESULT" }) |type_name| {
        var booleans = file.byType(type_name);
        while (booleans.next()) |boolean| {
            for ([_]usize{ 1, 2 }) |index| {
                if (boolean.refIdAt(index)) |id| try excluded.put(temporary, id, {});
            }
        }
    }
    try excludeProductSolids(file, temporary, &excluded);
    var ids: std.ArrayListUnmanaged(u64) = .empty;
    errdefer ids.deinit(allocator);
    while (solids.next()) |solid| {
        if (!excluded.contains(solid.id)) try ids.append(allocator, solid.id);
    }
    return ids.toOwnedSlice(allocator);
}

/// Find solids in every product representation, regardless of the requested
/// scope. A representation map can be shared or cyclic, so visit each mapped
/// representation once; unrelated representation maps remain eligible for the
/// same bare fallback as before.
fn excludeProductSolids(file: *const IfcFile, allocator: std.mem.Allocator, excluded: *std.AutoHashMapUnmanaged(u64, void)) !void {
    var visited: std.AutoHashMapUnmanaged(u64, void) = .empty;
    defer visited.deinit(allocator);
    var pending: std.ArrayListUnmanaged(u64) = .empty;
    defer pending.deinit(allocator);

    const is_a = if (file.header.schemaName()) |name| common.schemaIsAFor(name) else null;
    for (0..file.instanceCount()) |index| {
        const product = file.instanceAt(index);
        const product_rep = file.refAt(product, 6) orelse continue;
        const reps = product_rep.listAt(2) orelse continue;
        if (is_a) |schema_is_a| {
            if (!schema_is_a(product.type_name, "IFCPRODUCT")) continue;
        } else if (!product_rep.isType("IFCPRODUCTDEFINITIONSHAPE") and
            !product_rep.isType("IFCPRODUCTREPRESENTATION"))
        {
            // Unknown schemas have no product ancestry metadata. The standard
            // product-representation reference identifies the same relationship.
            continue;
        }
        for (reps) |arg| {
            if (arg.value.asRef()) |id| try enqueueRepresentation(allocator, &visited, &pending, id);
        }
    }

    while (pending.pop()) |rep_id| {
        const rep = file.byId(rep_id) orelse continue;
        const items = rep.listAt(3) orelse continue;
        for (items) |arg| {
            const id = arg.value.asRef() orelse continue;
            const item = file.byId(id) orelse continue;
            if (item.isType("IFCEXTRUDEDAREASOLID")) {
                try excluded.put(allocator, item.id, {});
            } else if (item.isType("IFCMAPPEDITEM")) {
                const map = file.refAt(item, 0) orelse continue;
                const mapped_rep = map.refIdAt(1) orelse continue;
                try enqueueRepresentation(allocator, &visited, &pending, mapped_rep);
            }
        }
    }
}

fn enqueueRepresentation(
    allocator: std.mem.Allocator,
    visited: *std.AutoHashMapUnmanaged(u64, void),
    pending: *std.ArrayListUnmanaged(u64),
    id: u64,
) !void {
    const entry = try visited.getOrPut(allocator, id);
    if (!entry.found_existing) try pending.append(allocator, id);
}

pub fn tessellateBareForExport(
    output_alloc: std.mem.Allocator,
    file: *IfcFile,
    scratch: std.mem.Allocator,
    solid: common.EntityInstance,
) !?Mesh {
    return tessellateBareForExportWithQuality(output_alloc, file, scratch, solid, null);
}

pub fn tessellateBareForExportWithQuality(
    output_alloc: std.mem.Allocator,
    file: *IfcFile,
    scratch: std.mem.Allocator,
    solid: common.EntityInstance,
    quality: ?geom.curve_quality.Resolved,
) !?Mesh {
    // The bare tessellator validates every produced mesh and reports an
    // incomplete mesh as an error; null is reserved for an unsupported solid
    // that produced no mesh. Avoid scanning its vertices and indices twice.
    return geom.tessellateBareExtrudedSolidWithQuality(
        output_alloc,
        file,
        scratch,
        solid,
        quality,
    );
}

/// Preserve the same error and item-level diagnostics for both collected and
/// streaming standalone-solid exports. A bare item is not a product, so the
/// report records its reason without changing product/item counters.
pub fn tessellateBareForExportWithQualityReported(
    output_alloc: std.mem.Allocator,
    file: *IfcFile,
    scratch: std.mem.Allocator,
    solid: common.EntityInstance,
    quality: ?geom.curve_quality.Resolved,
    report: ?*geom.diagnostics.Report,
) !?Mesh {
    const mesh = tessellateBareForExportWithQuality(output_alloc, file, scratch, solid, quality) catch |err| {
        if (report) |diagnostic| switch (err) {
            error.OutOfMemory => diagnostic.fatal(.out_of_memory),
            error.GeometryTooLarge => diagnostic.fatal(.resource_limit),
            else => {
                diagnostic.bareInvalidGeometry(solid.id);
                diagnostic.fatal(.invalid_geometry);
            },
        };
        return err;
    };
    return mesh;
}

fn deinitGroups(groups: []geom.ItemMesh, output_alloc: std.mem.Allocator) void {
    for (groups) |*group| {
        group.mesh.deinit();
        if (group.analytic_extrude) |analytic| output_alloc.free(analytic.edges);
    }
    output_alloc.free(groups);
}

/// Check buffers on the worker that produced them, while they are still
/// hot. Publication of failures stays ordered and follows strict preflight.
fn validatedOutcome(groups: []geom.ItemMesh, local: bool, a: std.mem.Allocator) ProductOutcome {
    var nonempty = false;
    for (groups) |group| {
        if (group.mesh.nv == 0 or group.mesh.nt == 0) continue;
        group.mesh.validateForExport() catch |err| {
            return .{ .validation_error = .{ .err = err, .groups = groups } };
        };
        nonempty = true;
    }
    if (!nonempty) {
        deinitGroups(groups, a);
        return .empty_geometry;
    }
    return if (local) .{ .local = groups } else .{ .valid = groups };
}

fn borrowsMasters(outcomes: []const ProductOutcome) bool {
    for (outcomes) |outcome| switch (outcome) {
        .local => |groups| for (groups) |group| {
            if (group.mesh.borrowed) return true;
        },
        else => {},
    };
    return false;
}

fn resolveOutcomes(outcomes: []const ProductOutcome) !bool {
    var resolved = false;
    for (outcomes) |outcome| switch (outcome) {
        .no_geometry => {},
        .validation_error => |failure| return failure.err,
        .empty_geometry, .valid, .local => resolved = true,
    };
    return resolved;
}

test "PreparedGeometry exports and cleans analytic results" {
    const parser = host.parser;
    const source =
        \\ISO-10303-21;
        \\HEADER;
        \\FILE_DESCRIPTION((''),'2;1');
        \\FILE_NAME('t','2026',('a'),('a'),'a','a','');
        \\FILE_SCHEMA(('IFC4'));
        \\ENDSEC;
        \\DATA;
        \\#1=IFCDIRECTION((0.,0.,1.));
        \\#2=IFCDIRECTION((1.,0.,0.));
        \\#3=IFCCARTESIANPOINT((0.,0.,0.));
        \\#4=IFCAXIS2PLACEMENT3D(#3,#1,#2);
        \\#5=IFCLOCALPLACEMENT($,#4);
        \\#10=IFCCIRCLEPROFILEDEF(.AREA.,$,$,0.5);
        \\#11=IFCEXTRUDEDAREASOLID(#10,#4,#1,3.0);
        \\#12=IFCSHAPEREPRESENTATION($,'Body','SweptSolid',(#11));
        \\#13=IFCPRODUCTDEFINITIONSHAPE($,$,(#12));
        \\#20=IFCCOLUMN('GC',$,'Column',$,$,#5,#13,$);
        \\ENDSEC;
        \\END-ISO-10303-21;
    ;
    var file = try parser.parseBytes(std.testing.allocator, source, "column.ifc");
    defer file.deinit();
    const opts = common.ConvertGeomOptions.defaultOptions();

    var analytic = try PreparedGeometry.init(&file, opts, true, .collect, std.testing.allocator);
    defer analytic.deinit();
    try std.testing.expect(analytic.productGroups(0).?[0].analytic_extrude != null);
}

test "local STEP metadata must match the canonical vertices within the selected tolerance" {
    const source = comptime host.step_fixture.document("IFC4", &.{
        "#1=IFCCARTESIANPOINT((0.,0.,0.));",
        "#2=IFCAXIS2PLACEMENT3D(#1,$,$);",
        "#3=IFCCARTESIANPOINT((2500.1,1750.2,0.3));",
        "#4=IFCAXIS2PLACEMENT3D(#3,$,$);",
        "#5=IFCLOCALPLACEMENT($,#4);",
        "#6=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-9,#2,$);",
        "#7=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);",
        "#8=IFCUNITASSIGNMENT((#7));",
        "#9=IFCPROJECT('project',$,$,$,$,$,$,(#6),#8);",
        "#10=IFCCIRCLEPROFILEDEF(.AREA.,$,$,7.);",
        "#11=IFCDIRECTION((0.,0.,1.));",
        "#12=IFCEXTRUDEDAREASOLID(#10,#2,#11,3.1);",
        "#13=IFCSHAPEREPRESENTATION(#6,'Body','SweptSolid',(#12));",
        "#14=IFCPRODUCTDEFINITIONSHAPE($,$,(#13));",
        "#15=IFCCOLUMN('column',$,$,$,$,#5,#14,$,$);",
    });
    const a = std.testing.allocator;
    var file = try host.parser.parseBytes(a, source, "analytic-match.ifc");
    defer file.deinit();
    var prepared = try PreparedGeometry.init(&file, .{}, false, .collect, a);
    defer prepared.deinit();
    try std.testing.expect(prepared.isLocal(0));
    const groups = prepared.productGroups(0).?;
    const product = file.byId(15).?;
    const x = groups[0].mesh.verts[0];
    // A different local mesh cannot borrow rounding from the world offset.
    groups[0].mesh.verts[0] = x + 0.00005;
    try enrichAnalytic(prepared.preparation, &file, prepared.allocator(), product, .{}, groups, true, false);
    try std.testing.expect(groups[0].analytic_extrude == null);
    // A change within storage rounding exceeds the declared precision in strict mode.
    groups[0].mesh.verts[0] = x + 0.0000005;
    try enrichAnalytic(prepared.preparation, &file, prepared.allocator(), product, .{}, groups, true, true);
    try std.testing.expect(groups[0].analytic_extrude == null);
    try enrichAnalytic(prepared.preparation, &file, prepared.allocator(), product, .{}, groups, true, false);
    try std.testing.expect(groups[0].analytic_extrude != null);
}

const wall_scope_fixture = host.step_fixture.document("IFC4", &.{
    "#1=IFCDIRECTION((0.,0.,1.));",
    "#2=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,2.,3.);",
    "#3=IFCEXTRUDEDAREASOLID(#2,$,#1,4.);",
    "#4=IFCSHAPEREPRESENTATION($,'Body','SweptSolid',(#3));",
    "#5=IFCPRODUCTDEFINITIONSHAPE($,$,(#4));",
    "#6=IFCWALL('wall',$,$,$,$,$,#5,$,$);",
});

test "placement scratch reuses storage after an outlier and a failed transform" {
    var counting = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    const heap = counting.allocator();
    var placement: PlacementScratch = .{};
    defer placement.deinit(heap);
    const verts = try std.testing.allocator.alloc(f32, PlacementScratch.len + 3);
    defer std.testing.allocator.free(verts);
    @memset(verts, 1);
    var group: ItemMesh = .{ .item_id = 1, .mesh = Mesh.empty(heap) };
    group.mesh.verts = verts[0..3];
    group.mesh.nv = 1;
    var first = try placement.expand(heap, group);
    const address = first.verts.ptr;
    first.deinit();
    const warmed = counting.alloc_index;
    group.mesh.verts = verts;
    group.mesh.nv = @intCast(verts.len / 3);
    var large = try placement.expand(heap, group);
    try std.testing.expect(large.verts.ptr != address);
    large.deinit();
    try std.testing.expectEqual(warmed + 1, counting.alloc_index);

    group.mesh.verts = verts[0..3];
    group.mesh.nv = 1;
    group.placement_transform.m[3] = std.math.inf(f64);
    try std.testing.expectError(error.UnrepresentableExportCoordinates, placement.expand(heap, group));
    for (0..128) |i| {
        group.placement_transform.m[3] = @floatFromInt(i);
        var expanded = try placement.expand(heap, group);
        defer expanded.deinit();
        try std.testing.expectEqual(address, expanded.verts.ptr);
        try std.testing.expectEqual(@as(f64, @floatFromInt(i + 1)), expanded.verts[0]);
    }
    try std.testing.expectEqual(warmed + 1, counting.alloc_index);
}

test "filtering degenerate triangles leaves borrowed master storage untouched" {
    const a = std.testing.allocator;
    var file = try host.parser.parseBytes(a, wall_scope_fixture, "shared.ifc");
    defer file.deinit();
    const triangles = [_]u32{ 0, 0, 1, 0, 1, 2 };
    var master = try Mesh.initCopy(a, &.{ 0, 0, 0, 1, 0, 0, 0, 1, 0 }, &@as([9]f32, @splat(0)), &triangles);
    defer master.deinit();
    var shared = master;
    shared.borrowed = true;
    var faces = [_]u32{ 4, 7 };
    shared.tri_faces = &faces;
    shared.source_face_count = 8;
    const Check = struct {
        fn run(heap: std.mem.Allocator, mesh: Mesh, product: common.EntityInstance) !void {
            var groups: [3]ItemMesh = @splat(.{ .mesh = mesh, .item_id = 3, .immutable_master_id = 12 });
            groups[2].mesh.nt = 1;
            groups[2].mesh.tris = mesh.tris[0..3];
            groups[2].mesh.tri_faces = mesh.tri_faces[0..1];
            var diagnostic: ProductDiagnostics = .{ .allocator = heap, .limit = 0 };
            try std.testing.expect(borrowsMasters(&.{.{ .local = &groups }}));
            const kept = filterDegenerate(&groups, heap, product, &diagnostic) catch |err| {
                for (groups) |group| {
                    try std.testing.expect(group.mesh.borrowed);
                    try std.testing.expectEqual(12, group.immutable_master_id);
                    try std.testing.expectEqual(mesh.tris.ptr, group.mesh.tris.ptr);
                }
                return err;
            };
            defer releaseMeshes(kept, heap);
            try std.testing.expectEqual(2, kept.len);
            try std.testing.expect(!borrowsMasters(&.{.{ .local = kept }}));
            for (kept) |group| {
                try std.testing.expectEqual(0, group.immutable_master_id);
                try std.testing.expectEqualSlices(u32, &.{ 0, 1, 2 }, group.mesh.tris);
                try std.testing.expectEqualSlices(u32, &.{7}, group.mesh.tri_faces);
            }
        }
    };
    try std.testing.checkAllAllocationFailures(a, Check.run, .{ shared, file.byId(6).? });
    try std.testing.expectEqualSlices(u32, &triangles, master.tris);
    try std.testing.expectEqualSlices(u32, &.{ 4, 7 }, &faces);
}

test "PreparedGeometry scope is honored by geometry serializers" {
    const a = std.testing.allocator;
    var file = try host.parser.parseBytes(a, wall_scope_fixture, "scope.ifc");
    defer file.deinit();
    const opts: common.ConvertGeomOptions = .{ .scopes = .{ .void = true } };

    var obj: std.Io.Writer.Allocating = .init(a);
    defer obj.deinit();
    const obj_stats = try @import("obj_serializer.zig").write(&file, &obj.writer, null, null, opts);
    try std.testing.expectEqual(@as(usize, 0), obj_stats.exported);
    try std.testing.expect(std.mem.indexOf(u8, obj.written(), "\nv ") == null);

    var dxf: std.Io.Writer.Allocating = .init(a);
    defer dxf.deinit();
    const dxf_stats = try @import("dxf_serializer.zig").write(&file, &dxf.writer, opts);
    try std.testing.expectEqual(@as(usize, 0), dxf_stats.exported);
    try std.testing.expect(std.mem.indexOf(u8, dxf.written(), "0\nPOLYLINE\n") == null);

    var output: std.Io.Writer.Allocating = .init(a);
    defer output.deinit();
    try std.testing.expectError(error.NoGeometryToExport, @import("step_tessellated_export.zig").write(&file, &output.writer, opts));
    try std.testing.expectError(error.NoGeometryToExport, @import("step_faceted_brep_export.zig").write(&file, &output.writer, opts));
    try std.testing.expectError(error.NoGeometryToExport, @import("glb_serializer.zig").write(&file, &output.writer, opts));
    try std.testing.expectEqual(@as(usize, 0), output.written().len);
}

test "text export tolerates its own f32 storage rounding below the declared precision" {
    // 1e-9 m is finer than binary32 can store 2.3 m. The second wall is stored
    // 100 km from its own placement and keeps a local anchor. The third is
    // 100 km wide, where rounding really moves its vertices.
    const source = comptime host.step_fixture.document("IFC4", &.{
        "#1=IFCCARTESIANPOINT((0.,0.,0.));",
        "#2=IFCAXIS2PLACEMENT3D(#1,$,$);",
        "#3=IFCCARTESIANPOINT((10.1,20.2,0.3));",
        "#4=IFCAXIS2PLACEMENT3D(#3,$,$);",
        "#5=IFCLOCALPLACEMENT($,#4);",
        "#6=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-9,#2,$);",
        "#7=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);",
        "#8=IFCUNITASSIGNMENT((#7));",
        "#9=IFCPROJECT('project',$,$,$,$,$,$,(#6),#8);",
        "#20=IFCCARTESIANPOINTLIST3D(((0.1,0.1,0.1),(2.3,0.1,0.1),(0.1,1.7,0.1),(0.1,0.1,0.9)));",
        "#21=IFCTRIANGULATEDFACESET(#20,$,.T.,((1,3,2),(1,2,4),(2,3,4),(1,4,3)),$);",
        "#22=IFCSHAPEREPRESENTATION(#6,'Body','Tessellation',(#21));",
        "#23=IFCPRODUCTDEFINITIONSHAPE($,$,(#22));",
        "#24=IFCWALL('near',$,$,$,$,#5,#23,$,$);",
        "#30=IFCCARTESIANPOINTLIST3D(((100000.1,0.1,0.1),(100002.3,0.1,0.1),(100000.1,1.7,0.1),(100000.1,0.1,0.9)));",
        "#31=IFCTRIANGULATEDFACESET(#30,$,.T.,((1,3,2),(1,2,4),(2,3,4),(1,4,3)),$);",
        "#32=IFCSHAPEREPRESENTATION(#6,'Body','Tessellation',(#31));",
        "#33=IFCPRODUCTDEFINITIONSHAPE($,$,(#32));",
        "#34=IFCWALL('far',$,$,$,$,#5,#33,$,$);",
        "#40=IFCCARTESIANPOINTLIST3D(((0.1,0.1,0.1),(100002.3,0.1,0.1),(100000.1,1.7,0.1),(100000.1,0.1,0.9)));",
        "#41=IFCTRIANGULATEDFACESET(#40,$,.T.,((1,3,2),(1,2,4),(2,3,4),(1,4,3)),$);",
        "#42=IFCSHAPEREPRESENTATION(#6,'Body','Tessellation',(#41));",
        "#43=IFCPRODUCTDEFINITIONSHAPE($,$,(#42));",
        "#44=IFCWALL('wide',$,$,$,$,#5,#43,$,$);",
    });
    const a = std.testing.allocator;
    var file = try host.parser.parseBytes(a, source, "storage-rounding.ifc");
    defer file.deinit();
    var report: geom.diagnostics.Report = .{};
    var prepared = try PreparedGeometry.init(&file, .{ .diagnostics = &report }, false, .collect, a);
    defer prepared.deinit();
    try std.testing.expectEqual(@as(u64, 2), report.counts.exported_products);
    try std.testing.expect(prepared.productGroups(2) == null);
    for ([_]f64{ 0, 100000 }, 0..) |offset, product| {
        const groups = prepared.productGroups(product) orelse return error.TestUnexpectedResult;
        try std.testing.expectEqual(@as(usize, 1), groups.len);
        var mesh = try text.expand(a, groups[0]);
        defer mesh.deinit();
        const authored = [_][3]f64{ .{ 10.2, 20.3, 0.4 }, .{ 12.4, 20.3, 0.4 }, .{ 10.2, 21.9, 0.4 }, .{ 10.2, 20.3, 1.2 } };
        var volume6: f64 = 0;
        const apex = text.point(mesh, mesh.tris[0]);
        for (0..mesh.nt) |t| {
            var corner: [3][3]f64 = undefined;
            for (&corner, mesh.tris[t * 3 ..][0..3]) |*p, index| {
                const actual = text.point(mesh, index);
                var nearest = std.math.inf(f64);
                for (authored) |q| nearest = @min(nearest, host.vec.length(host.vec.sub(actual, .{ q[0] + offset, q[1], q[2] })));
                try std.testing.expect(nearest < 2e-7);
                p.* = host.vec.sub(actual, apex);
            }
            volume6 += host.vec.dot(corner[0], host.vec.cross(corner[1], corner[2]));
        }
        try std.testing.expectApproxEqAbs(@as(f64, 2.2 * 1.6 * 0.8), volume6, 1e-6);
    }

    var strict: geom.diagnostics.Report = .{ .mode = .strict };
    try std.testing.expectError(error.IncompleteGeometry, PreparedGeometry.init(&file, .{ .diagnostics = &strict, .express_ids = &.{24} }, false, .collect, a));
}

test "text exports keep slabs thinner than the binary32 grid at their distance" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const Writer = host.brep_writer.Writer;
    var w = Writer{ .a = arena.allocator() };
    _ = try w.farSlabs("1.E-5");
    var file = try w.parse();
    defer file.deinit();
    var report: geom.diagnostics.Report = .{ .mode = .strict };
    var obj: std.Io.Writer.Allocating = .init(a);
    defer obj.deinit();
    const stats = try @import("obj_serializer.zig").write(&file, &obj.writer, null, null, .{ .diagnostics = &report });
    try std.testing.expectEqual(@as(usize, 6), stats.exported);
    // Each corner is 2 mm from its neighbour in the written text.
    const o = Writer.far_corner;
    var corners = [2][8]bool{ @splat(false), @splat(false) };
    var lines = std.mem.tokenizeScalar(u8, obj.written(), '\n');
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, "v ")) continue;
        var written: [3]f64 = undefined;
        var fields = std.mem.tokenizeScalar(u8, line[2..], ' ');
        for (&written) |*x| x.* = try std.fmt.parseFloat(f64, fields.next().?);
        // OBJ points y up.
        const p = [3]f64{ written[0], -written[2], written[1] };
        const turned = p[0] < 0;
        const q = if (turned) [3]f64{ p[1], -p[0], p[2] } else p;
        var corner: usize = 0;
        for (q, o, [3]f64{ 0.002, 0.5, 1 }, 0..) |x, from, size, axis| {
            const at = (x - from) / size;
            try std.testing.expectApproxEqAbs(@round(at), at, 1e-3);
            if (at > 0.5) corner |= @as(usize, 1) << @intCast(axis);
        }
        corners[@intFromBool(turned)][corner] = true;
    }
    for (corners) |seen| for (seen) |found| try std.testing.expect(found);

    var step: std.Io.Writer.Allocating = .init(a);
    defer step.deinit();
    var again: geom.diagnostics.Report = .{ .mode = .strict };
    const step_stats = try @import("step_tessellated_export.zig").write(&file, &step.writer, .{ .diagnostics = &again });
    try std.testing.expectEqual(@as(usize, 6), step_stats.exported);
    var digits: [2]usize = .{ 0, 0 };
    for ([_][]const u8{ "42412.963", "42412.965" }, &digits) |text_, *count| count.* = std.mem.count(u8, step.written(), text_);
    for (digits) |count| try std.testing.expect(count >= 6);
}

const ProductDiagnostics = struct {
    allocator: std.mem.Allocator,
    limit: usize,
    records: std.ArrayListUnmanaged(geom.diagnostics.Record) = .empty,
    report: geom.diagnostics.Report = .{},
    outcome: geom.diagnostics.Outcome = .empty,
    exported: bool = false,
    oom: bool = false,
    coordinate_failures: usize = 0,
    proof_failure: SourceProof = .none,
    fn attach(self: *ProductDiagnostics) void {
        if (self.report.capture_details) self.report.record_observer = .{ .context = self, .notify = record };
        self.report.product_observer = .{ .context = self, .notify = product };
    }
    fn record(raw: *anyopaque, entry: geom.diagnostics.Record) void {
        const self: *ProductDiagnostics = @ptrCast(@alignCast(raw));
        // The walker already merged all uses of each warped solid. There
        // are no late corrections for this detail, and many solids may share it.
        if (entry.detail != .non_planar_face) for (self.records.items) |*stored| {
            if (stored.product_id == entry.product_id and stored.reason == entry.reason and stored.detail == entry.detail) {
                stored.occurrences += entry.occurrences;
                if (entry.chord_error_metres > stored.chord_error_metres) stored.chord_error_metres = entry.chord_error_metres;
                return;
            }
        };
        if (self.records.items.len < self.limit) self.records.append(self.allocator, entry) catch {
            self.oom = true;
        };
    }
    fn product(raw: *anyopaque, _: u64, outcome: geom.diagnostics.Outcome, exported: bool) void {
        const self: *ProductDiagnostics = @ptrCast(@alignCast(raw));
        self.outcome = outcome;
        self.exported = exported;
    }
};

fn curvedCurve(curve: common.EntityInstance) bool {
    if (curve.isType("IFCPOLYLINE")) return false;
    if (curve.isType("IFCINDEXEDPOLYCURVE")) {
        const segments = curve.valueAt(1) orelse return false;
        if (segments == .omitted) return false;
        const values = switch (segments) {
            .list => |list| list,
            else => return false,
        };
        for (values) |value| switch (value.value) {
            .typed_wrapper => |segment| {
                if (std.ascii.eqlIgnoreCase(segment.name, "IFCARCINDEX")) return true;
                if (!std.ascii.eqlIgnoreCase(segment.name, "IFCLINEINDEX")) return true;
            },
            else => return true,
        };
        return false;
    }
    return true;
}

fn curvedProfile(file: *IfcFile, profile: common.EntityInstance) bool {
    if (profile.isType("IFCRECTANGLEPROFILEDEF") or profile.isType("IFCLSHAPEPROFILEDEF") or profile.isType("IFCISHAPEPROFILEDEF") or profile.isType("IFCUSHAPEPROFILEDEF") or profile.isType("IFCTSHAPEPROFILEDEF")) return false;
    if (profile.isType("IFCARBITRARYCLOSEDPROFILEDEF") or profile.isType("IFCARBITRARYPROFILEDEFWITHVOIDS")) {
        const outer = file.refAt(profile, 2) orelse return false;
        if (curvedCurve(outer)) return true;
        if (profile.isType("IFCARBITRARYPROFILEDEFWITHVOIDS")) {
            const holes = profile.listAt(3) orelse return false;
            for (holes) |hole| {
                const curve = file.byId(hole.value.asRef() orelse continue) orelse continue;
                if (curvedCurve(curve)) return true;
            }
        }
        return false;
    }
    return true;
}

fn analyticCandidate(file: *IfcFile, scratch: std.mem.Allocator, product: common.EntityInstance) !bool {
    const items = (try host.mapping.resolveProductBodyItems(file, scratch, product)) orelse return false;
    defer scratch.free(items);
    for (items) |body| {
        var pending: [128]common.EntityInstance = undefined;
        var seen: [128]u64 = undefined;
        var seen_len: usize = 0;
        var length: usize = 1;
        pending[0] = body.item;
        while (length != 0) {
            length -= 1;
            const item = pending[length];
            if (item.isType("IFCBOOLEANRESULT") or item.isType("IFCBOOLEANCLIPPINGRESULT")) {
                if (std.mem.indexOfScalar(u64, seen[0..seen_len], item.id) != null) continue;
                // Conservatively enrich unusual large graphs. Never recurse
                // exponentially through shared operands or Boolean cycles.
                if (seen_len == seen.len or length + 2 > pending.len) return true;
                seen[seen_len] = item.id;
                seen_len += 1;
                for ([_]usize{ 1, 2 }) |operand| if (file.refAt(item, operand)) |child| {
                    pending[length] = child;
                    length += 1;
                };
            } else if (item.isType("IFCEXTRUDEDAREASOLID")) {
                const profile = file.refAt(item, 0) orelse continue;
                if (curvedProfile(file, profile)) return true;
            }
        }
    }
    return false;
}

fn retains(previous: []geom.ItemMesh, next: []geom.ItemMesh) bool {
    // Bind actual resolved occurrences, not just a repeated leaf ID. Both
    // shared source walks preserve the resolver's source ordinal ordering.
    var index: usize = 0;
    for (previous) |group| {
        while (index < next.len and next[index].source_ordinal < group.source_ordinal) : (index += 1) {}
        if (index == next.len or next[index].source_ordinal != group.source_ordinal or next[index].item_id != group.item_id) return false;
        index += 1;
    }
    return true;
}

fn filterDegenerate(groups: []geom.ItemMesh, allocator: std.mem.Allocator, product: common.EntityInstance, diagnostic: *ProductDiagnostics) ![]geom.ItemMesh {
    const Change = struct { index: usize, buffers: Mesh };
    var changes: std.ArrayListUnmanaged(Change) = .empty;
    defer changes.deinit(allocator);
    errdefer for (changes.items) |*change| change.buffers.deinit();
    // Allocate every replacement before changing ownership. A failed optional
    // repair must leave all original mesh buffers available for cleanup.
    for (groups, 0..) |group, index| {
        var count: usize = 0;
        for (0..group.mesh.nt) |triangle| {
            const ids = group.mesh.tris[triangle * 3 ..][0..3];
            if (text.hasArea(text.point(group.mesh, ids[0]), text.point(group.mesh, ids[1]), text.point(group.mesh, ids[2]))) count += 1;
        }
        if (count == group.mesh.nt) continue;
        const change = try changes.addOne(allocator);
        change.* = .{ .index = index, .buffers = Mesh.empty(allocator) };
        if (count == 0) continue;

        // Keep owned vertex buffers in place. Detach a shared occurrence
        // only when it survives, without duplicating the discarded indices.
        const buffers = &change.buffers;
        if (group.mesh.borrowed) {
            buffers.verts = try allocator.dupe(f32, group.mesh.verts);
            buffers.norms = try allocator.dupe(f32, group.mesh.norms);
        }
        buffers.tris = try allocator.alloc(u32, count * 3);
        if (group.mesh.tri_faces.len == group.mesh.nt)
            buffers.tri_faces = try allocator.alloc(u32, count);
        var kept: usize = 0;
        for (0..group.mesh.nt) |triangle| {
            const ids = group.mesh.tris[triangle * 3 ..][0..3];
            if (!text.hasArea(text.point(group.mesh, ids[0]), text.point(group.mesh, ids[1]), text.point(group.mesh, ids[2]))) continue;
            @memcpy(buffers.tris[kept * 3 ..][0..3], ids);
            if (buffers.tri_faces.len != 0) buffers.tri_faces[kept] = group.mesh.tri_faces[triangle];
            kept += 1;
        }
    }
    var changed: usize = 0;
    var retained: usize = 0;
    var positive_count: usize = 0;
    for (groups, 0..) |*group, index| {
        const originally_empty = group.mesh.nt == 0;
        if (changed < changes.items.len and changes.items[changed].index == index) {
            diagnostic.report.droppedTopologyAt(product.id, group.diagnosticLocation(), diagnostic.outcome, group.source_issues.incomplete());
            group.source_issues.add(.dropped_topology);
            const buffers = changes.items[changed].buffers;
            if (group.mesh.borrowed) {
                group.mesh.allocator = allocator;
                group.mesh.verts = buffers.verts;
                group.mesh.norms = buffers.norms;
                group.mesh.borrowed = false;
            } else {
                allocator.free(group.mesh.tris);
                allocator.free(group.mesh.tri_faces);
            }
            group.immutable_master_id = 0;
            group.mesh.tris = buffers.tris;
            group.mesh.tri_faces = buffers.tri_faces;
            group.mesh.nt = @intCast(buffers.tris.len / 3);
            changed += 1;
        }
        if (group.mesh.nt == 0 and !originally_empty) {
            group.mesh.deinit();
            if (group.analytic_extrude) |value| allocator.free(value.edges);
        } else {
            groups[retained] = group.*;
            positive_count += group.mesh.nt;
            retained += 1;
        }
    }
    if (positive_count == 0 and diagnostic.exported) diagnostic.report.excludeProductDetailAt(product.id, .{}, .invalid_geometry, .all_degenerate_triangles, diagnostic.outcome, diagnostic.exported, null);
    return groups[0..retained];
}

fn rejectLocal(diagnostic: *ProductDiagnostics, product_id: u64, location: geom.diagnostics.Location, proof: SourceProof) bool {
    diagnostic.proof_failure = proof;
    if (proof == .coordinate) diagnostic.coordinate_failures += 1;
    const detail: geom.diagnostics.Detail = switch (proof) {
        .alignment => .alignment,
        .source_witness => .source_witness,
        .missing_precision => .missing_precision,
        .source_topology => .all_degenerate_triangles,
        .coordinate => .precision_loss,
        .source_walk, .none => .source_walk,
    };
    diagnostic.report.excludeProductDetailAt(product_id, location, .invalid_geometry, detail, diagnostic.outcome, diagnostic.exported, null);
    return false;
}

fn validateLocal(placement: *PlacementScratch, heap: std.mem.Allocator, file: *IfcFile, product: common.EntityInstance, groups: []geom.ItemMesh, measurements: *absolute.Groups, markers: *SourceMarkers, scratch: std.mem.Allocator, quality: ?geom.curve_quality.Resolved, strict: bool, diagnostics: *ProductDiagnostics) !bool {
    if (groups.len != measurements.values.items.len) {
        return rejectLocal(diagnostics, product.id, .{}, .alignment);
    }
    const metres_per_unit = host.units.resolveLengthStrict(file);
    for (groups, measurements.values.items, 0..) |group, measurement, ordinal| {
        // A lone outlier can use the worker arena. For a multi-item
        // product, free each outlier before validating the next group.
        const expansion = if (groups.len == 1 and group.mesh.verts.len > PlacementScratch.len)
            text.expand(scratch, group)
        else
            placement.expand(heap, group);
        var mesh = expansion catch |err| {
            if (err != error.UnrepresentableExportCoordinates) return err;
            return rejectLocal(diagnostics, product.id, group.diagnosticLocation(), .coordinate);
        };
        defer mesh.deinit();
        const item = file.byId(group.item_id) orelse return rejectLocal(diagnostics, product.id, group.diagnosticLocation(), .alignment);
        const declared = try geom.productItemPrecision(scratch, file, product, item, scope.isSpace(file, product.type_name)) orelse {
            return rejectLocal(diagnostics, product.id, group.diagnosticLocation(), .missing_precision);
        };
        // Strict keeps the declared precision, as it does for render sources.
        const precision = if (strict or metres_per_unit == null) declared else @max(declared, text.storageRounding(group, metres_per_unit.?));
        var marker_found = false;
        for (markers.entries.items) |marker| if (marker.group_ordinal == ordinal) {
            marker_found = true;
            if (!try host.final_source_witness.verifyText(scratch, file, marker, group.mesh, mesh.verts, quality)) {
                return rejectLocal(diagnostics, product.id, group.diagnosticLocation(), .source_witness);
            }
            break;
        };
        if (!marker_found) switch (measurement) {
            .source => |bound| if (!text.measured(mesh, group, bound, precision)) {
                return rejectLocal(diagnostics, product.id, group.diagnosticLocation(), .coordinate);
            },
            .none, .placement, .placement_candidate => {
                // The legacy source walk has already admitted this completed
                // mesh. Its outstanding obligation is placement, not a claim
                // of zero error against authored geometry. Charge only that
                // stage here, as render does for its placement-only reference.
                if (!text.measured(mesh, group, .{ 0, 0, 0 }, precision)) {
                    return rejectLocal(diagnostics, product.id, group.diagnosticLocation(), .coordinate);
                }
            },
        };
        // `text.measured` ends with this same topology proof on the same mesh.
        if (marker_found and !text.topology(mesh, group)) {
            return rejectLocal(diagnostics, product.id, group.diagnosticLocation(), .coordinate);
        }
    }
    return true;
}

/// Analytic curves enrich a canonical mesh; requesting metadata must never
/// select a different mapping/cache route for that mesh or change its outcome.
fn enrichAnalytic(context: *PreparationContext, file: *IfcFile, scratch: std.mem.Allocator, product: common.EntityInstance, opts: common.ConvertGeomOptions, groups: []geom.ItemMesh, local: bool, strict: bool) !void {
    var ignored: geom.diagnostics.Report = .{ .capture_details = false };
    var options = opts;
    options.diagnostics = &ignored;
    const supplemental = (if (local)
        try geom.walkElementGroupedForLocalAnalytic(context, file, scratch, product, options)
    else
        try geom.walkElementGrouped(context, file, scratch, product, options, true)) orelse return;
    defer for (supplemental) |*group| {
        group.mesh.deinit();
        if (group.analytic_extrude) |ae| context.allocator.free(ae.edges);
    };
    const metres_per_unit = host.units.resolveLengthStrict(file);
    for (groups) |*group| {
        for (supplemental) |*candidate| {
            if (candidate.item_id != group.item_id or candidate.source_ordinal != group.source_ordinal) continue;
            if (candidate.analytic_extrude == null or candidate.mesh.nv != group.mesh.nv or !std.mem.eql(u32, candidate.mesh.tris, group.mesh.tris)) break;
            var extent: f64 = 1;
            for (0..3) |axis| {
                var lo = std.math.inf(f64);
                var hi = -std.math.inf(f64);
                for (0..group.mesh.nv) |vertex| {
                    const value: f64 = group.mesh.verts[vertex * 3 + axis];
                    lo = @min(lo, value);
                    hi = @max(hi, value);
                }
                extent = @max(extent, hi - lo);
            }
            // Legacy inputs without context precision retain their existing
            // analytic contract. Bound metadata matching by the shape's f32
            // rounding, never by its possibly enormous world translation.
            const declared = try geom.productItemPrecision(scratch, file, product, file.byId(group.item_id).?, scope.isSpace(file, product.type_name)) orelse extent * std.math.floatEps(f32) * 4;
            // Both local meshes round independently. Their common product
            // placement is applied in f64 and earns no additional allowance.
            const precision = if (!local or strict or metres_per_unit == null) declared else @max(declared, text.storageRounding(group.*, metres_per_unit.?) + text.storageRounding(candidate.*, metres_per_unit.?));
            const placement = text.world(candidate.*);
            const canonical = text.world(group.*);
            var compatible = true;
            for (0..group.mesh.nv) |vertex| {
                const point = text.point(group.mesh, @intCast(vertex));
                const other = text.point(candidate.mesh, @intCast(vertex));
                const expected = if (local) canonical.transformPoint(point) else point;
                const actual = if (local) placement.transformPoint(other) else other;
                if (@max(@abs(expected[0] - actual[0]), @abs(expected[1] - actual[1]), @abs(expected[2] - actual[2])) > precision) {
                    compatible = false;
                    break;
                }
            }
            if (compatible and (!local or candidate.analytic_extrude.?.place(placement))) {
                group.analytic_extrude = candidate.analytic_extrude;
                candidate.analytic_extrude = null;
            }
            break;
        }
    }
}

/// Shared source walker, parallel product ownership; output-format checks are
/// product-local and never depend on GLB's selected model origin or uploads.
fn releaseMeshes(groups: ?[]geom.ItemMesh, allocator: std.mem.Allocator) void {
    if (groups) |values| for (values) |*group| {
        group.mesh.deinit();
        if (group.analytic_extrude) |value| allocator.free(value.edges);
    };
}

/// Main's independently admitted world-f32 route, reported into `world`.
/// Returns null when that route has no nonzero-area geometry.
fn walkWorld(context: *PreparationContext, file: *IfcFile, scratch: std.mem.Allocator, output_alloc: std.mem.Allocator, product: common.EntityInstance, opts: common.ConvertGeomOptions, world: *ProductDiagnostics) error{OutOfMemory}!?[]geom.ItemMesh {
    world.attach();
    var options = opts;
    options.diagnostics = &world.report;
    const owned = (geom.walkElementGrouped(context, file, scratch, product, options, false) catch |err| {
        sourceWalkFailure(world, product, err);
        return null;
    }) orelse return null;
    // A failed repair leaves every original mesh buffer owned by `owned`.
    const filtered = filterDegenerate(owned, output_alloc, product, world) catch |err| {
        releaseMeshes(owned, output_alloc);
        return err;
    };
    return if (filtered.len == 0) null else filtered;
}

fn sourceWalkFailure(diagnostic: *ProductDiagnostics, product: common.EntityInstance, err: anyerror) void {
    if (err == error.OutOfMemory) {
        diagnostic.oom = true;
        return;
    }
    diagnostic.proof_failure = .source_walk;
    const reason: geom.diagnostics.Reason = if (err == error.GeometryTooLarge or err == error.MeshTooLarge) .resource_limit else .invalid_geometry;
    if (diagnostic.report.counts.attempted_products == 0) {
        var observed: geom.diagnostics.Product = .{ .report = &diagnostic.report, .id = product.id };
        var issues: geom.diagnostics.Issues = .{};
        issues.add(reason);
        observed.item(0, .failed, issues);
        _ = observed.finish();
    } else diagnostic.report.excludeProduct(product.id, 0, reason, diagnostic.outcome, diagnostic.exported);
    // This is one product's walk, not a whole-result resource/cancellation cap.
    diagnostic.report.failure = null;
    diagnostic.report.failure_product_id = 0;
    diagnostic.report.failure_item_id = 0;
}

/// Workers claim one product at a time. Product cost is highly skewed and
/// clustered in source order, so fixed contiguous shards left most workers idle
/// while one finished its block. Results remain in source-ordered slots and do
/// not depend on which worker prepared a product.
const ProductQueue = struct {
    next: std.atomic.Value(usize) = .init(0),
    len: usize,

    // Stop issuing new rows once completed meshes reach the target. The
    // already claimed rows finish, so one large product can exceed it.
    streaming: bool = false,
    mesh_bytes: std.atomic.Value(usize) = .init(0),
    const target = if (builtin.single_threaded) 2 * 1024 * 1024 else 6 * 1024 * 1024;

    fn account(self: *ProductQueue, groups: []const geom.ItemMesh) void {
        if (!self.streaming) return;
        var bytes: usize = 0;
        for (groups) |group| {
            const m = group.mesh;
            bytes +|= (m.verts.len +| m.norms.len +| m.tris.len +| m.tri_faces.len) *| 4;
        }
        _ = self.mesh_bytes.fetchAdd(@min(bytes, target), .monotonic);
    }

    fn claim(self: *ProductQueue) ?usize {
        if (self.streaming and self.mesh_bytes.load(.monotonic) >= target) return null;
        const ordinal = self.next.fetchAdd(1, .monotonic);
        return if (ordinal < self.len) ordinal else null;
    }
};

fn tessWorker(arena: *std.heap.ArenaAllocator, context: *PreparationContext, source_context: *PreparationContext, file: *IfcFile, opts: common.ConvertGeomOptions, exportable: []const usize, outcomes: []ProductOutcome, want_analytic: bool, reports: []ProductDiagnostics, queue: *ProductQueue) void {
    const output_alloc = context.allocator;
    const a = arena.allocator();
    var placement: PlacementScratch = .{};
    defer placement.deinit(output_alloc);
    while (queue.claim()) |ordinal| {
        // One large boolean must not pin peak scratch for later products.
        defer _ = arena.reset(.{ .retain_with_limit = 1024 * 1024 });
        const idx = exportable[ordinal];
        const outcome = &outcomes[ordinal];
        const diagnostic = &reports[ordinal];
        diagnostic.attach();
        const inst = file.instanceAt(idx);
        var precisions: geom.item_precision.Scope = .{ .allocator = a, .file = file };
        precisions.enter();
        defer precisions.leave();
        var options = opts;
        options.diagnostics = &diagnostic.report;
        var markers: SourceMarkers = .{ .allocator = output_alloc };
        defer markers.deinit();
        var measured: absolute.Groups = .{ .allocator = a };
        var local_groups = geom.walkElementGroupedForTextMeasured(source_context, file, a, output_alloc, inst, options, &markers, &measured) catch |err| failed: {
            sourceWalkFailure(diagnostic, inst, err);
            break :failed null;
        };
        defer releaseMeshes(local_groups, output_alloc);
        if (diagnostic.oom) continue;
        const source_topology_loss = diagnostic.report.counts.reasons[@backingInt(geom.diagnostics.Reason.dropped_topology)] != 0;
        const source_incomplete = diagnostic.outcome != .complete or diagnostic.report.counts.fallback_count != 0;
        var world_groups: ?[]geom.ItemMesh = null;
        defer releaseMeshes(world_groups, output_alloc);
        var world: ProductDiagnostics = .{ .allocator = output_alloc, .limit = diagnostic.limit, .report = .{ .capture_details = diagnostic.report.capture_details } };
        defer world.records.deinit(output_alloc);
        // An incomplete source always needs the independent world route. With
        // source topology loss, any admitted world route is chosen below
        // regardless of the local proof, so walk it first and prove the local
        // route only when it is the sole candidate. The two walks share no
        // diagnostics or meshes; only skipped, unused proof work differs.
        const world_first = source_incomplete and source_topology_loss;
        if (world_first) {
            world_groups = walkWorld(context, file, a, output_alloc, inst, opts, &world) catch {
                diagnostic.oom = true;
                continue;
            };
            diagnostic.oom = diagnostic.oom or world.oom;
            if (diagnostic.oom) continue;
        }
        var local_valid = false;
        const strict = if (opts.diagnostics) |report| report.mode == .strict else false;
        if (local_groups) |owned| if (!world_first or world_groups == null) {
            local_valid = validateLocal(&placement, output_alloc, file, inst, owned, &measured, &markers, a, context.curve_quality, strict, diagnostic) catch |err| failed: {
                sourceWalkFailure(diagnostic, inst, err);
                break :failed false;
            };
            if (local_valid) {
                const filtered = filterDegenerate(owned, output_alloc, inst, diagnostic) catch {
                    diagnostic.oom = true;
                    continue;
                };
                local_groups = if (filtered.len == 0) null else filtered;
            }
        };
        if (diagnostic.oom) continue;
        const need_world = !local_valid or local_groups == null or source_incomplete;
        if (need_world and !world_first) {
            world_groups = walkWorld(context, file, a, output_alloc, inst, opts, &world) catch {
                diagnostic.oom = true;
                continue;
            };
            diagnostic.oom = diagnostic.oom or world.oom;
        }
        // A proved complete source uses the render source route. An incomplete
        // source may not erase occurrences main admitted, or replace retained
        // surfaces with a route which still reports source topology loss.
        const use_local = local_valid and local_groups != null and (world_groups == null or
            (!source_topology_loss and retains(world_groups.?, local_groups.?)));
        var chosen: ?[]geom.ItemMesh = null;
        defer releaseMeshes(chosen, output_alloc);
        if (use_local) {
            chosen = local_groups;
            local_groups = null;
            diagnostic.proof_failure = .none;
        } else if (world_groups != null) {
            chosen = world_groups;
            world_groups = null;
            const proof = if (source_topology_loss) SourceProof.source_topology else diagnostic.proof_failure;
            const oom = diagnostic.oom;
            diagnostic.records.deinit(output_alloc);
            const records = world.records;
            world.records = .empty;
            diagnostic.* = world;
            diagnostic.records = records;
            diagnostic.oom = oom;
            diagnostic.proof_failure = proof;
            diagnostic.attach();
        }
        // A provisional successful walk cannot survive an empty final
        // admission. In particular a rejected witness with no compatible
        // world mesh must remain a failed product in strict and best effort.
        if (chosen == null and diagnostic.exported) _ = rejectLocal(diagnostic, inst.id, .{}, .alignment);
        if (diagnostic.oom) continue;
        if (chosen) |owned| {
            const analytic = want_analytic and (analyticCandidate(file, a, inst) catch {
                diagnostic.oom = true;
                continue;
            });
            if (analytic) enrichAnalytic(context, file, a, inst, opts, owned, use_local, strict) catch |err| {
                if (err == error.OutOfMemory) diagnostic.oom = true;
            };
            if (output_alloc.dupe(geom.ItemMesh, owned)) |stable| {
                queue.account(stable);
                outcome.* = validatedOutcome(stable, use_local, output_alloc);
                chosen = null;
            } else |_| diagnostic.oom = true;
        }
    }
}

pub const GroupCheckError = error{ OutOfMemory, UnrepresentableExportCoordinates, CollapsedTessellatedGeometry };
pub const GroupCheck = fn (placement: *PlacementScratch, heap: std.mem.Allocator, local: bool, group: geom.ItemMesh, scale: f64) GroupCheckError!void;

/// Runs an independent, read-only check of every nonempty product group on
/// worker threads and returns the error a serial loop in source order would
/// return first. Checks may allocate only from the thread-safe preparation
/// allocator.
pub fn checkGroups(prepared: *const PreparedGeometry, scratch: std.mem.Allocator, scale: f64, comptime check: GroupCheck) GroupCheckError!void {
    const Slot = struct { ordinal: usize, group: usize, result: ?GroupCheckError = null };
    var slots: std.ArrayListUnmanaged(Slot) = .empty;
    defer slots.deinit(scratch);
    for (0..prepared.exportable.len) |ordinal| {
        const groups = prepared.productGroups(ordinal) orelse continue;
        for (groups, 0..) |group, index| {
            if (group.mesh.nv != 0 and group.mesh.nt != 0) try slots.append(scratch, .{ .ordinal = ordinal, .group = index });
        }
    }
    const Worker = struct {
        fn run(target: *const PreparedGeometry, items: []Slot, value: f64, queue: *ProductQueue) void {
            var placement: PlacementScratch = .{};
            const heap = target.preparation.allocator;
            defer placement.deinit(heap);
            while (queue.claim()) |index| {
                const slot = &items[index];
                check(&placement, heap, target.isLocal(slot.ordinal), target.productGroups(slot.ordinal).?[slot.group], value) catch |err| {
                    slot.result = err;
                };
            }
        }
    };
    var queue: ProductQueue = .{ .len = slots.items.len };
    const args = .{ prepared, slots.items, scale, &queue };
    try runWorkers(&queue, scratch, Worker.run, args);
    for (slots.items) |slot| if (slot.result) |err| return err;
}

/// Spawn a worker that sees the caller's live-revision topology binding, if
/// any (native only; an edited revision's projection resolves replaced and
/// appended topology through it). Without a binding this is `Thread.spawn`.
fn spawnBound(comptime function: anytype, args: anytype) std.Thread.SpawnError!std.Thread {
    // Windows commits the whole stack up front. Match the 4 MiB budget
    // used by prepared_geometry for the same product walks.
    const config: std.Thread.SpawnConfig = if (builtin.os.tag == .windows)
        .{ .stack_size = 4 * 1024 * 1024 }
    else
        .{};
    const live = host.ifc_file;
    if (comptime !live.live_hook) return std.Thread.spawn(config, function, args);
    const binding = live.currentLive() orelse return std.Thread.spawn(config, function, args);
    const Bound = struct {
        fn run(bound: live.LiveBinding, inner: @TypeOf(args)) void {
            const previous = live.bindLive(bound.file, bound.topology);
            defer live.restoreLive(previous);
            @call(.auto, function, inner);
        }
    };
    return std.Thread.spawn(config, Bound.run, .{ binding, args });
}

pub fn threadCount(work_items: usize) usize {
    if (comptime builtin.single_threaded) return 1;
    if (work_items <= 1) return 1;
    if (std.c.getenv("SLOPIFC_OBJ_THREADS")) |s| {
        if (std.fmt.parseUnsigned(usize, std.mem.span(s), 10) catch null) |n| {
            if (n >= 1) return @min(n, work_items);
        }
    }
    const cpu = std.Thread.getCpuCount() catch 1;
    return @min(cpu, work_items);
}

/// Only one batch is being built at a time. Workers own disjoint outcome
/// slots. The writer can consume the preceding batch while this one runs.
/// All objects shared across that hand-off have stable addresses, including
/// when PreparedGeometry is returned by value.
const Pipeline = struct {
    const io = std.Io.Threaded.global_single_threaded.io();
    const Lane = struct {
        thread: std.Thread = undefined,
        start: std.Io.Event = .unset,
        done: std.Io.Event = .unset,
        stop: bool = false,

        fn run(lane: *Lane, pipeline: *Pipeline) void {
            var scratch = std.heap.ArenaAllocator.init(pipeline.context.allocator);
            defer scratch.deinit();
            while (true) {
                lane.start.waitUncancelable(io);
                lane.start.reset();
                if (lane.stop) return;
                pipeline.work(&scratch);
                lane.done.set(io);
            }
        }
    };

    context: *PreparationContext,
    source: *PreparationContext,
    serial_scratch: std.heap.ArenaAllocator,
    file: *IfcFile,
    options: common.ConvertGeomOptions,
    rows: []const usize,
    outcomes: []ProductOutcome,
    reports: []ProductDiagnostics,
    analytic: bool,
    streaming: bool,
    first: usize = 0,
    queue: ProductQueue = .{ .len = 0 },
    lanes: [if (builtin.single_threaded) 0 else 32]Lane = undefined,
    spawned: usize = 0,
    running: usize = 0,

    fn init(context: *PreparationContext, source: *PreparationContext, file: *IfcFile, opts: common.ConvertGeomOptions, rows: []const usize, outcomes: []ProductOutcome, analytic: bool, streaming: bool) !*Pipeline {
        const a = context.allocator;
        const self = try a.create(Pipeline);
        errdefer a.destroy(self);
        // Split the streaming allowance between the writer and the workers.
        // A preflight keeps every mesh anyway. Let its queue span several
        // thousand products, while keeping report slots within two MiB.
        const capacity: usize = if (builtin.single_threaded) 16 else if (streaming) 256 else 2 * 1024 * 1024 / @sizeOf(ProductDiagnostics);
        const reports = try a.alloc(ProductDiagnostics, @min(capacity, rows.len));
        self.* = .{
            .context = context,
            .source = source,
            .serial_scratch = .init(a),
            .file = file,
            .options = opts,
            .rows = rows,
            .outcomes = outcomes,
            .reports = reports,
            .analytic = analytic,
            .streaming = streaming,
        };
        return self;
    }

    fn work(self: *Pipeline, scratch: *std.heap.ArenaAllocator) void {
        const first = self.first;
        const end = first + self.queue.len;
        tessWorker(scratch, self.context, self.source, self.file, self.options, self.rows[first..end], self.outcomes[first..end], self.analytic, self.reports[0..self.queue.len], &self.queue);
    }

    fn submit(self: *Pipeline, first: usize) void {
        std.debug.assert(self.queue.len == 0 and first < self.rows.len);
        self.first = first;
        const len = @min(self.rows.len - first, self.reports.len);
        self.queue = .{ .len = len, .streaming = self.streaming };
        const record_limit = if (self.options.diagnostics) |r| r.records.len else 0;
        for (self.reports[0..len]) |*entry| entry.* = .{ .allocator = self.context.allocator, .limit = record_limit, .report = .{ .capture_details = self.options.diagnostics != null } };
        if (comptime builtin.single_threaded) return self.work(&self.serial_scratch);
        // Workers also own per-product scratch. Amortize that cost over
        // the full selection, rather than the size of its last batch.
        const limit: usize = if (self.streaming) 8 else self.lanes.len;
        // Streaming releases completed meshes and recycles scratch between
        // solids. Give medium selections more parallelism than a preflight
        // that must retain every mesh. Keep small selections at four.
        const products_per_worker: usize = if (self.streaming) 40 else 64;
        const automatic = @max(@as(usize, 4), std.math.divCeil(usize, self.rows.len, products_per_worker) catch unreachable);
        const count = @min(threadCount(len), if (std.c.getenv("SLOPIFC_OBJ_THREADS") == null) @min(limit, automatic) else limit);
        if (count <= 1 and self.spawned == 0) return self.work(&self.serial_scratch);
        while (self.running < count and self.queue.next.load(.monotonic) < len) {
            const lane = &self.lanes[self.running];
            if (self.running == self.spawned) {
                lane.* = .{};
                lane.thread = spawnBound(Lane.run, .{ lane, self }) catch break;
                self.spawned += 1;
            }
            self.running += 1;
            lane.start.set(io);
        }
        if (self.running == 0) self.work(&self.serial_scratch);
    }

    fn wait(self: *Pipeline) void {
        if (comptime builtin.single_threaded) return;
        for (self.lanes[0..self.running]) |*lane| {
            lane.done.waitUncancelable(io);
            lane.done.reset();
        }
        self.running = 0;
    }

    fn releaseReports(self: *Pipeline) void {
        for (self.reports[0..self.queue.len]) |*entry| entry.records.deinit(self.context.allocator);
        self.queue.len = 0;
    }

    fn deinit(self: *Pipeline) void {
        // On writer failure, finish claimed rows without taking new work.
        self.queue.next.store(self.queue.len, .monotonic);
        self.wait();
        if (comptime !builtin.single_threaded) {
            for (self.lanes[0..self.spawned]) |*lane| {
                lane.stop = true;
                lane.start.set(io);
            }
            for (self.lanes[0..self.spawned]) |*lane| lane.thread.join();
        }
        self.releaseReports();
        const a = self.context.allocator;
        a.free(self.reports);
        self.serial_scratch.deinit();
        a.destroy(self);
    }
};

/// Cheap products can drain the queue during thread startup. Stop launching
/// workers once all work has been claimed. Keep deep geometry walks on the
/// worker stacks when available, as the host may have only a 1 MiB stack.
fn runWorkers(queue: *ProductQueue, scratch: std.mem.Allocator, comptime worker: anytype, args: anytype) std.mem.Allocator.Error!void {
    if (comptime builtin.single_threaded) return @call(.auto, worker, args);
    const count = @min(threadCount(queue.len), 32);
    if (count <= 1) return @call(.auto, worker, args);
    const helpers = try scratch.alloc(std.Thread, count);
    defer scratch.free(helpers);
    var spawned: usize = 0;
    while (spawned < helpers.len and queue.next.load(.monotonic) < queue.len) : (spawned += 1) {
        helpers[spawned] = spawnBound(worker, args) catch break;
    }
    if (spawned == 0) @call(.auto, worker, args);
    for (helpers[0..spawned]) |thread| thread.join();
}

test "geometry workers finish every queued slot exactly once before returning" {
    const Worker = struct {
        fn visit(queue: *ProductQueue, counts: []std.atomic.Value(u32)) void {
            while (queue.claim()) |i| _ = counts[i].fetchAdd(1, .monotonic);
        }
    };
    var counts: [257]std.atomic.Value(u32) = @splat(.init(0));
    for ([_]usize{ 0, 1, 2, counts.len }) |length| {
        var queue = ProductQueue{ .len = length };
        try runWorkers(&queue, std.testing.allocator, Worker.visit, .{ &queue, counts[0..] });
        for (&counts, 0..) |*count, i| {
            try std.testing.expectEqual(@as(u32, @intFromBool(i < length)), count.swap(0, .monotonic));
        }
    }
}

/// Chunked formatter: byte-identical to `{d}`, fewer vtable crossings.
pub const ChunkWriter = struct {
    w: *std.Io.Writer,
    buf: [32 * 1024]u8 = undefined,
    len: usize = 0,

    pub const f32_max_len = std.fmt.float.bufferSize(.decimal, f32);
    pub const f64_max_len = std.fmt.float.bufferSize(.decimal, f64);
    pub const u32_max_len = 10;

    pub fn ensure(self: *ChunkWriter, n: usize) std.Io.Writer.Error!void {
        std.debug.assert(n <= self.buf.len);
        if (self.len + n > self.buf.len) try self.flush();
    }

    pub fn flush(self: *ChunkWriter) std.Io.Writer.Error!void {
        if (self.len != 0) {
            try self.w.writeAll(self.buf[0..self.len]);
            self.len = 0;
        }
    }

    pub fn appendBytes(self: *ChunkWriter, bytes: []const u8) void {
        @memcpy(self.buf[self.len..][0..bytes.len], bytes);
        self.len += bytes.len;
    }

    pub fn appendByte(self: *ChunkWriter, b: u8) void {
        self.buf[self.len] = b;
        self.len += 1;
    }

    pub fn appendFloat(self: *ChunkWriter, v: anytype) void {
        const T = @TypeOf(v);
        if (T == f32 or T == f64) {
            if (real.formatDecimalPlain(T, v, self.buf[self.len..])) |n| {
                self.len += n;
                return;
            }
        }
        const s = std.fmt.float.render(self.buf[self.len..], v, .{ .mode = .decimal }) catch unreachable;
        self.len += s.len;
    }

    /// Preserve the admitted coordinate when a reader parses OBJ/DXF as f64.
    /// A shortest f32 decimal only promises a round trip back to f32.
    pub fn appendCoordinate(self: *ChunkWriter, value: anytype) void {
        const x: f64 = value;
        const magnitude = @abs(x);
        if ((magnitude <= 16_777_216 and @trunc(x) == x) or
            (magnitude < 131_072 and @trunc(x * 8) == x * 8) or
            (magnitude < 8_192 and @trunc(x * 16) == x * 16))
            self.appendFloat(@as(f32, @floatCast(x)))
        else
            self.appendFloat(x);
    }

    pub inline fn formatU32(dst: []u8, v: u32) usize {
        return real.formatU32(dst, v);
    }

    pub inline fn appendU32(self: *ChunkWriter, v: u32) void {
        self.len += real.formatU32(self.buf[self.len..], v);
    }

    /// Part 21 REALs require a decimal point; whole values get a trailing '.'.
    pub fn appendStepReal(self: *ChunkWriter, v: anytype) void {
        const s = std.fmt.float.render(self.buf[self.len..], v, .{ .mode = .decimal }) catch unreachable;
        self.len += s.len;
        if (std.mem.indexOfScalar(u8, s, '.') == null) self.appendByte('.');
    }
};

test "text windows retire previous meshes and preserve totals across the last partial window" {
    const a = std.testing.allocator;
    const template = comptime host.step_fixture.document("IFC4", &.{
        "#1=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,2.,2.);",
        "#2=IFCEXTRUDEDAREASOLID(#1,$,$,2.);",
        "#3=IFCSHAPEREPRESENTATION($,'Body','SweptSolid',(#2));",
        "#4=IFCPRODUCTDEFINITIONSHAPE($,$,(#3));",
    });
    const end = std.mem.lastIndexOf(u8, template, "ENDSEC;").?;
    var source = std.Io.Writer.Allocating.init(a);
    defer source.deinit();
    try source.writer.writeAll(template[0..end]);
    const count = if (builtin.single_threaded) 19 else 515;
    for (0..count) |i| try source.writer.print("#{d}=IFCWALL('wall{d}',$,$,$,$,$,#4,$,$);\n", .{ 100 + i, i });
    try source.writer.writeAll(template[end..]);
    var file = try host.parser.parseBytes(a, source.written(), "windows.ifc");
    defer file.deinit();
    var report: geom.diagnostics.Report = .{};
    const opts: common.ConvertGeomOptions = .{ .diagnostics = &report };
    var prepared = try PreparedGeometry.init(&file, opts, false, .stream, a);
    defer prepared.deinit();
    try std.testing.expect(prepared.window.end < count);
    // Even if the next batch has finished in the background, no caller
    // sees its meshes or its diagnostics until the ordered hand-off.
    try std.testing.expect(prepared.productGroups(prepared.window.end) == null);
    try std.testing.expect(!prepared.isLocal(prepared.window.end));
    try std.testing.expectEqual(prepared.window.end, report.counts.exported_products);
    for (0..count) |i| {
        try prepared.advance(&file, opts, i);
        try std.testing.expect(prepared.productGroups(i) != null);
    }
    try std.testing.expect(prepared.productGroups(0) == null);
    try std.testing.expectEqual(count, report.counts.exported_products);
    try std.testing.expectEqual(0, prepared.bare_solid_ids.len);

    // Simulate a sink that fails before reading even the first product.
    var early_report: geom.diagnostics.Report = .{};
    var early = try PreparedGeometry.init(&file, .{ .diagnostics = &early_report }, false, .stream, a);
    const consumed = early.window.end;
    early.deinit();
    try std.testing.expectEqual(consumed, early_report.counts.exported_products);
}
