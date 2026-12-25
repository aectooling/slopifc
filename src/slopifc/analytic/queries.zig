//! Opt-in extraction. A batch owns every byte and never creates a mesh.
const std = @import("std");
pub const types = @import("types.zig");
pub const Options = types.Options;
pub const Batch = types.Batch;
pub const Kind = types.Kind;
pub const Status = types.Status;
const t = types;
const c = @import("curves.zig");
const profiles = @import("profiles.zig");
const mapping = @import("../geom/mapping.zig");
const vec = @import("../geom/vec.zig");
const units = @import("../units.zig");
const void_graph = @import("../geom/void_graph.zig");
const File = @import("../parser/ifc_file.zig").IfcFile;
const E = @import("../parser/entity_instance.zig").EntityInstance;
const Cancellation = @import("../parser/record_store.zig").RecordStore.Cancellation;
const Schema = @import("../schema/metadata.zig").Schema;
const Mat = c.Mat;
test {
    _ = @import("tests.zig");
}
pub const Error = error{ OutOfMemory, UnsupportedSchema, InvalidOptions };

/// What every query on one file reads. It does not change after initFile, so
/// queries may overlap.
pub const Context = struct {
    file: *const File,
    schema: Schema,
    allocator: std.mem.Allocator,
    length_scale: ?f64,
    angle_scale: ?f64,
    openings: void_graph.OpeningsIndex,
    pub fn initFile(allocator: std.mem.Allocator, file: *const File) Error!Context {
        return .{
            .file = file,
            .schema = Schema.forName(file.header.schemaName() orelse "") orelse return error.UnsupportedSchema,
            .allocator = allocator,
            .length_scale = units.resolveLengthStrict(file),
            .angle_scale = units.resolvePlaneAngle(file).factor(),
            .openings = try void_graph.buildOpeningsIndex(file, allocator),
        };
    }
    pub fn deinit(self: *Context) void {
        void_graph.deinitOpeningsIndex(&self.openings, self.allocator);
        self.* = undefined;
    }
    pub fn query(self: *const Context, allocator: std.mem.Allocator, ids: []const u64, options: Options) Error!Batch {
        return self.queryCancellable(allocator, ids, options, null) catch |err| switch (err) {
            error.Cancelled => unreachable,
            else => |e| return e,
        };
    }
    /// Polls a token before each product.
    pub fn queryCancellable(self: *const Context, allocator: std.mem.Allocator, ids: []const u64, options: Options, token: ?Cancellation) (Error || error{Cancelled})!Batch {
        if (options.kinds & ~t.all_kinds != 0) return error.InvalidOptions;
        var arena = std.heap.ArenaAllocator.init(allocator);
        errdefer arena.deinit();
        const a = arena.allocator();
        var products: std.ArrayListUnmanaged(t.Product) = .empty;
        var seen: std.AutoHashMapUnmanaged(u64, void) = .empty;
        defer seen.deinit(allocator);
        if (ids.len == 0) return .{ .arena = arena, .products = &.{} };
        var extract: Extraction = .{
            .context = self,
            .a = a,
            .options = options,
            .reader = .{ .file = self.file, .a = a, .angle_scale = self.angle_scale },
        };
        for (ids) |id| {
            if ((try seen.getOrPut(allocator, id)).found_existing) continue;
            if (token) |cancellation| try cancellation.check();
            try products.append(a, try extract.extractProduct(id));
        }
        return .{ .arena = arena, .products = products.items };
    }
};
fn status(err: c.Error) Status {
    return switch (err) {
        error.OutOfMemory => unreachable,
        error.Malformed => .malformed,
        error.Unsupported => .unsupported,
        error.Missing => .missing,
        error.Cycle => .cycle,
        error.DepthLimit => .depth_limit,
        error.Ambiguous => .ambiguous,
        error.TooLarge => .depth_limit,
    };
}
const Provenance = struct { identifier: ?[]const u8 = null, type_name: ?[]const u8 = null };
/// Items visited and records written for one product. The depth limit alone does not bound it: sets and
/// composite curves that share their members expand once per path, 2^32 times
/// for a chain of 32 pairs.
const max_items = 1 << 17;
const max_curve_pieces = 1 << 20;
const Extraction = struct {
    context: *const Context,
    a: std.mem.Allocator,
    options: Options,
    reader: c.Reader,
    records: std.ArrayListUnmanaged(t.Record) = .empty,
    path: [32]u64 = undefined,
    items: usize = 0,
    has_openings: bool = false,

    fn isA(self: *const Extraction, e: E, name: []const u8) bool {
        const schema = self.context.schema;
        return schema.isA(schema.entityIndex(e.type_name) orelse return false, schema.entityIndex(name) orelse return false);
    }
    fn linear(self: *const Extraction, product: E) bool {
        return self.isA(product, "IFCCOLUMN") or self.isA(product, "IFCBEAM") or self.isA(product, "IFCMEMBER") or self.isA(product, "IFCPILE");
    }
    fn outlineClass(self: *const Extraction, product: E) bool {
        return self.isA(product, "IFCSLAB") or self.isA(product, "IFCPLATE") or self.isA(product, "IFCSPACE") or self.isA(product, "IFCCOVERING") or self.isA(product, "IFCFOOTING");
    }
    fn makeRecord(self: *Extraction, kind: Kind, authored: bool, id: ?u64, provenance: Provenance) t.Record {
        _ = self;
        return .{ .kind = kind, .source = if (authored) .authored else .derived, .source_item_id = if (id) |v| .{ .value = v } else null, .representation_identifier = provenance.identifier, .representation_type = provenance.type_name };
    }
    fn append(self: *Extraction, record: t.Record) error{OutOfMemory}!void {
        if (!self.options.includes(record.kind)) return;
        var out = record;
        inline for (.{ "representation_identifier", "representation_type", "tag" }) |name| {
            if (@field(out, name)) |text| if (!std.unicode.utf8ValidateSlice(text)) {
                @field(out, name) = null;
                out.status = .malformed;
                out.reason = "invalid_utf8";
            };
        }
        if (!finite(record)) {
            // Finite source coordinates can still overflow after composition.
            // Never serialize a nonfinite measurement as apparently exact.
            out.status = .malformed;
            out.reason = "nonfinite_geometry";
            out.curve = null;
            out.outline = null;
            out.frame = null;
            out.dimensions = null;
            out.base_elevation = null;
            out.height = null;
            out.area = null;
            out.volume = null;
            out.outline_plane = null;
            out.faces = null;
            out.solid = null;
        }
        self.items += 1;
        try self.records.append(self.a, out);
    }
    fn failed(self: *Extraction, record: t.Record, err: c.Error) error{OutOfMemory}!void {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        var out = record;
        out.status = status(err);
        out.reason = @errorName(err);
        try self.append(out);
    }
    fn failedFor(self: *Extraction, product: E, id: ?u64, p: Provenance, err: c.Error) error{OutOfMemory}!void {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        if (eq(p.identifier, "Axis")) return self.failed(self.makeRecord(.axis, true, id, p), err);
        if (eq(p.identifier, "FootPrint")) {
            try self.failed(self.makeRecord(.outline, true, id, p), err);
            if (id) |source_id| if (self.context.file.byId(source_id)) |item| {
                if (item.isType("IFCEXTRUDEDAREASOLID")) try self.failed(self.makeRecord(.prism, true, id, p), err);
            };
            return;
        }
        if (eq(p.identifier, "Box")) return self.failed(self.makeRecord(.box, true, id, p), err);
        if (id) |source_id| if (self.context.file.byId(source_id)) |item| {
            if (self.isA(item, "IFCSWEPTDISKSOLID")) {
                var r = self.makeRecord(.axis, false, source_id, p);
                r.reference = "directrix";
                return self.failed(r, err);
            }
            if (item.isType("IFCBOUNDINGBOX")) return self.failed(self.makeRecord(.box, true, source_id, p), err);
        };
        if (self.linear(product) or self.isA(product, "IFCWALL")) try self.failed(self.makeRecord(.axis, false, id, p), err);
        if (self.outlineClass(product)) try self.failed(self.makeRecord(.outline, false, id, p), err);
        try self.failed(self.makeRecord(.prism, false, id, p), err);
    }
    fn single(self: *Extraction, s: t.Segment) error{OutOfMemory}!t.Curve {
        const segments = try self.a.alloc(t.Segment, 1);
        segments[0] = s;
        return .{ .segments = segments, .closed = c.closed(segments) };
    }
    fn extractProduct(self: *Extraction, id: u64) error{OutOfMemory}!t.Product {
        var result: t.Product = .{ .express_id = .{ .value = id } };
        const file = self.context.file;
        const e = file.byId(id) orelse {
            result.status = .missing;
            return result;
        };
        if (!self.isA(e, "IFCPRODUCT")) {
            result.status = .wrong_type;
            return result;
        }
        self.records = .empty;
        self.items = 0;
        self.reader.pieces = max_curve_pieces;
        self.has_openings = self.context.openings.contains(id);
        if (self.options.kinds == 0) return result;
        if (self.context.length_scale == null) {
            inline for (std.enums.values(Kind)) |kind| if (self.options.includes(kind)) {
                var r = self.makeRecord(kind, kind == .placement, null, .{});
                r.status = .unsupported;
                r.reason = "unresolved_length_units";
                try self.append(r);
            };
        } else {
            var issues: @import("../geom/diagnostics.zig").Issues = .{};
            const placement_ref: ?u64 = switch (file.productPlacementAttr(e)) {
                .ref_ => |ref_id| ref_id,
                else => null,
            };
            const placement = mapping.productPlacementReported(file, e, &issues);
            var scale = Mat.identity();
            scale.m[0] = self.context.length_scale.?;
            scale.m[5] = self.context.length_scale.?;
            scale.m[10] = self.context.length_scale.?;
            const world = Mat.mul(scale, placement);
            if (issues.incomplete()) {
                inline for (std.enums.values(Kind)) |kind| if (self.options.includes(kind)) {
                    var r = self.makeRecord(kind, kind == .placement, placement_ref, .{});
                    r.status = if (issues.has(.placement_cycle)) .cycle else if (issues.has(.unsupported_placement)) .unsupported else .malformed;
                    r.reason = "invalid_product_placement";
                    try self.append(r);
                };
            } else {
                if (placement_ref) |placement_id| {
                    var r = self.makeRecord(.placement, true, placement_id, .{});
                    r.frame = frame(world);
                    try self.append(r);
                }
                if (self.isA(e, "IFCGRID") and self.options.includes(.grid_axis)) try self.grid(e, world);
                if (e.valueAt(6)) |v| if (v != .omitted) {
                    self.representations(e, world) catch |err| try self.failedFor(e, e.refIdAt(6), .{}, err);
                };
            }
        }
        result.records = self.records.items;
        for (result.records) |r| if (r.status != .complete) {
            result.status = .partial;
            break;
        };
        return result;
    }
    fn representations(self: *Extraction, product: E, world: Mat) c.Error!void {
        const shape = try c.ref(self.context.file, product, 6);
        if (!shape.isType("IFCPRODUCTDEFINITIONSHAPE") and !shape.isType("IFCPRODUCTREPRESENTATION")) return error.Malformed;
        const reps = shape.listAt(2) orelse return error.Malformed;
        for (reps) |arg| {
            const id = arg.value.asRef() orelse {
                try self.failedFor(product, null, .{}, error.Malformed);
                continue;
            };
            const rep = self.context.file.byId(id) orelse {
                try self.failedFor(product, id, .{}, error.Missing);
                continue;
            };
            const provenance: Provenance = .{ .identifier = try self.copy(rep.stringAt(1)), .type_name = try self.copy(rep.stringAt(2)) };
            self.representation(product, rep, world, provenance, 0, false) catch |err| try self.failedFor(product, rep.id, provenance, err);
        }
    }
    fn copy(self: *Extraction, s: ?[]const u8) error{OutOfMemory}!?[]const u8 {
        return if (s) |v| try self.a.dupe(u8, v) else null;
    }
    fn representation(self: *Extraction, product: E, rep: E, world: Mat, p: Provenance, depth: usize, uncut: bool) c.Error!void {
        if (!self.isA(rep, "IFCREPRESENTATION")) return error.Malformed;
        // Only explicitly authored roles participate. An absent identifier is
        // not evidence of Body geometry; mapped children retain the outer role.
        if (!eq(p.identifier, "Body") and !eq(p.identifier, "Axis") and !eq(p.identifier, "FootPrint") and !eq(p.identifier, "Box")) return;
        const items = rep.listAt(3) orelse return error.Malformed;
        for (items) |arg| {
            const id = arg.value.asRef() orelse {
                try self.failedFor(product, null, p, error.Malformed);
                continue;
            };
            const item = self.context.file.byId(id) orelse {
                try self.failedFor(product, id, p, error.Missing);
                continue;
            };
            self.visitItem(product, item, world, p, depth, uncut) catch |err| {
                try self.failedFor(product, item.id, p, err);
            };
        }
    }
    fn visitItem(self: *Extraction, product: E, item: E, world: Mat, p: Provenance, depth: usize, uncut: bool) c.Error!void {
        self.items += 1;
        if (depth == self.path.len or self.items > max_items) return error.DepthLimit;
        for (self.path[0..depth]) |id| if (id == item.id) return error.Cycle;
        self.path[depth] = item.id;
        const file = self.context.file;
        if (item.isType("IFCMAPPEDITEM")) {
            const transform = mapping.strictMappedItemTransform(file, item) orelse return error.Malformed;
            const map = try c.ref(file, item, 0);
            try self.representation(product, try c.ref(file, map, 1), Mat.mul(world, transform), p, depth + 1, uncut);
        } else if (item.isType("IFCGEOMETRICSET") or item.isType("IFCGEOMETRICCURVESET")) {
            for (item.listAt(0) orelse return error.Malformed) |arg| {
                const id = arg.value.asRef() orelse {
                    try self.failedFor(product, null, p, error.Malformed);
                    continue;
                };
                const child = file.byId(id) orelse {
                    try self.failedFor(product, id, p, error.Missing);
                    continue;
                };
                self.visitItem(product, child, world, p, depth + 1, uncut) catch |err| try self.failed(self.makeRecord(if (eq(p.identifier, "FootPrint")) .outline else .axis, true, child.id, p), err);
            }
        } else if (item.isType("IFCBOUNDINGBOX")) {
            if (!self.options.includes(.box)) return;
            const corner = try c.point(file, (try c.ref(file, item, 0)).id);
            var r = self.makeRecord(.box, true, item.id, p);
            var mat = world;
            const origin = world.transformPoint(corner);
            mat.m[3] = origin[0];
            mat.m[7] = origin[1];
            mat.m[11] = origin[2];
            r.frame = frame(mat);
            var dims: t.V3 = undefined;
            for (0..3) |i| {
                const d = try c.number(item, i + 1);
                if (d <= 0) return error.Malformed;
                var axis: t.V3 = .{ 0, 0, 0 };
                axis[i] = d;
                dims[i] = vec.length(world.transformVec(axis));
            }
            r.dimensions = dims;
            try self.append(r);
        } else if (eq(p.identifier, "FootPrint") and item.isType("IFCEXTRUDEDAREASOLID")) {
            try self.extrusion(product, item, world, p, uncut or self.has_openings);
        } else if (eq(p.identifier, "Axis") or eq(p.identifier, "FootPrint")) {
            const kind: Kind = if (eq(p.identifier, "Axis")) .axis else .outline;
            if (!self.options.includes(kind)) return;
            const curve = try c.transform(self.a, try self.reader.read(item), world);
            var r = self.makeRecord(kind, true, item.id, p);
            if (kind == .axis) r.curve = curve else r.outline = .{ .outer = curve };
            try self.append(r);
        } else if (!eq(p.identifier, "Body")) {
            return;
        } else if (item.isType("IFCBOOLEANCLIPPINGRESULT") or item.isType("IFCBOOLEANRESULT")) {
            // First operand is an explicitly uncut candidate for every operator.
            try self.visitItem(product, try c.ref(file, item, 1), world, p, depth + 1, true);
        } else if (item.isType("IFCEXTRUDEDAREASOLID")) {
            try self.extrusion(product, item, world, p, uncut or self.has_openings);
        } else if (item.isType("IFCREVOLVEDAREASOLID") and self.linear(product)) {
            if (self.options.includes(.axis)) try self.revolution(item, world, p, uncut or self.has_openings);
        } else if (self.isA(item, "IFCSWEPTDISKSOLID")) {
            if (self.options.includes(.axis)) {
                var r = self.makeRecord(.axis, false, item.id, p);
                r.reference = "directrix";
                r.uncut = uncut or self.has_openings;
                r.curve = try c.transform(self.a, try self.directrix(item), world);
                try self.append(r);
            }
        } else if (item.isType("IFCFACETEDBREP") and self.isA(product, "IFCSPACE")) {
            if (self.options.includes(.prism)) {
                var r = self.makeRecord(.prism, false, item.id, p);
                r.reference = "polyhedron";
                const m = @import("polyhedron.zig").measure(file, self.a, item, world) catch |err| return self.failed(r, err);
                r.area = m.area;
                r.volume = m.volume;
                r.faces = m.faces;
                r.solid = m.solid;
                r.reason = m.reason;
                if (!m.solid) r.status = .partial;
                r.uncut = uncut or self.has_openings;
                try self.append(r);
            }
        } else if (eq(p.identifier, "Body")) {
            if (self.linear(product)) try self.failed(self.makeRecord(.axis, false, item.id, p), error.Unsupported);
            if (self.outlineClass(product)) {
                try self.failed(self.makeRecord(.outline, false, item.id, p), error.Unsupported);
                try self.failed(self.makeRecord(.prism, false, item.id, p), error.Unsupported);
            }
        }
    }
    fn extrusion(self: *Extraction, product: E, solid: E, world: Mat, p: Provenance, uncut: bool) c.Error!void {
        const authored = eq(p.identifier, "FootPrint");
        const wants_axis = !authored and self.options.includes(.axis) and (self.linear(product) or self.isA(product, "IFCWALL"));
        const wants_outline = self.options.includes(.outline) and (authored or self.outlineClass(product));
        const wants_prism = self.options.includes(.prism);
        if (!wants_axis and !wants_outline and !wants_prism) return;
        const file = self.context.file;
        const profile = try c.ref(file, solid, 0);
        const mat = Mat.mul(world, try c.position(file, solid, 1));
        const direction = try c.direction(file, try c.ref(file, solid, 2));
        const depth = try c.number(solid, 3);
        if (depth <= 0) return error.Malformed;
        const delta = mat.transformVec(vec.scale(direction, depth));
        const vertical = @abs(delta[0]) + @abs(delta[1]) <= 1e-9 * vec.length(delta);
        if (wants_axis and self.linear(product)) {
            var r = self.makeRecord(.axis, false, solid.id, p);
            r.uncut = uncut;
            r.reference = if (profiles.parameterized(profile)) "profile_origin" else "area_centroid";
            if (profiles.axisReference(&self.reader, profile)) |origin| {
                const start = mat.transformPoint(origin);
                r.curve = try self.single(c.line(start, vec.add(start, delta)));
                try self.append(r);
            } else |err| {
                if (err == error.OutOfMemory) return err;
                r.status = status(err);
                r.reason = if (profile.isType("IFCCOMPOSITEPROFILEDEF") and err == error.Unsupported) "composite_profile_overlap_or_unverified" else @errorName(err);
                try self.append(r);
            }
        }
        // FootPrint's profile is authored even for nonvertical solids; its
        // outline stays at the authored base, unlike a derived lower base.
        if (authored and wants_outline) {
            var r = self.makeRecord(.outline, true, solid.id, p);
            r.reference = "extrusion_profile";
            r.uncut = uncut;
            const shape = profiles.read(&self.reader, profile) catch |err| {
                try self.failed(r, err);
                if (wants_prism and vertical) try self.failed(self.makeRecord(.prism, true, solid.id, p), err);
                return;
            };
            r.outline = try profiles.transform(self.a, shape.outline, mat);
            try self.append(r);
        }
        // The profile plane must also be horizontal. A vertical sweep of a
        // tilted profile is not represented by a base elevation and height.
        const normal = vec.cross(mat.transformVec(.{ 1, 0, 0 }), mat.transformVec(.{ 0, 1, 0 }));
        const horizontal = @abs(normal[0]) + @abs(normal[1]) <= 1e-9 * vec.length(normal);
        if (!vertical or !horizontal) {
            if (wants_outline and !authored) {
                var r = self.makeRecord(.outline, false, solid.id, p);
                r.reference = "extrusion_profile";
                r.uncut = uncut;
                const shape = profiles.read(&self.reader, profile) catch |err| return self.failed(r, err);
                r.outline = try profiles.transform(self.a, shape.outline, mat);
                const z = vec.normalize(normal) orelse return error.Malformed;
                const x = vec.normalize(mat.transformVec(.{ 1, 0, 0 })) orelse return error.Malformed;
                r.outline_plane = .{ .origin = canonicalZero(mat.transformPoint(.{ 0, 0, 0 })), .x_axis = canonicalZero(x), .y_axis = canonicalZero(vec.cross(z, x)), .z_axis = canonicalZero(z) };
                try self.append(r);
            }
            return;
        }
        if (!wants_outline and !wants_prism and !(wants_axis and self.isA(product, "IFCWALL"))) return;
        const shape = profiles.read(&self.reader, profile) catch |err| {
            if (wants_axis and self.isA(product, "IFCWALL")) try self.failed(self.makeRecord(.axis, false, solid.id, p), err);
            if (wants_outline and !authored) try self.failed(self.makeRecord(.outline, false, solid.id, p), err);
            if (wants_prism) try self.failed(self.makeRecord(.prism, authored, solid.id, p), err);
            return;
        };
        if (wants_axis and self.isA(product, "IFCWALL")) {
            var r = self.makeRecord(.axis, false, solid.id, p);
            r.uncut = uncut;
            r.reference = "profile_midline";
            if (profiles.midline(shape.outline)) |endpoints| {
                r.curve = try self.single(c.line(mat.transformPoint(endpoints[0]), mat.transformPoint(endpoints[1])));
                try self.append(r);
            } else |err| try self.failed(r, err);
        }
        var base = mat;
        if (delta[2] < 0) {
            base.m[3] += delta[0];
            base.m[7] += delta[1];
            base.m[11] += delta[2];
        }
        const outline = try profiles.transform(self.a, shape.outline, base);
        if (wants_outline and !authored) {
            var r = self.makeRecord(.outline, false, solid.id, p);
            r.outline = outline;
            r.reference = "extrusion_profile";
            r.uncut = uncut;
            try self.append(r);
        }
        if (wants_prism) {
            var r = self.makeRecord(.prism, authored, solid.id, p);
            r.reference = "extrusion_profile";
            r.uncut = uncut;
            r.outline = outline;
            const measure = try profiles.measure(shape.outline);
            r.area = measure.area * vec.length(normal);
            r.height = @abs(delta[2]);
            r.volume = r.area.? * r.height.?;
            r.base_elevation = base.transformPoint(.{ 0, 0, 0 })[2];
            try self.append(r);
        }
    }
    fn revolution(self: *Extraction, solid: E, world: Mat, p: Provenance, uncut: bool) c.Error!void {
        const file = self.context.file;
        const profile = try c.ref(file, solid, 0);
        const origin = if (profiles.parameterized(profile)) try profiles.origin(&self.reader, profile) else (try profiles.read(&self.reader, profile)).reference;
        const axis = try c.ref(file, solid, 2);
        if (!axis.isType("IFCAXIS1PLACEMENT")) return error.Malformed;
        const centre0 = try c.point(file, (try c.ref(file, axis, 0)).id);
        const n = if ((axis.valueAt(1) orelse return error.Malformed) == .omitted) t.V3{ 0, 0, 1 } else try c.direction(file, try c.ref(file, axis, 1));
        const centre = vec.add(centre0, vec.scale(n, vec.dot(vec.sub(origin, centre0), n)));
        const radius = vec.distance(origin, centre);
        if (radius < 1e-12) return error.Ambiguous;
        const angle = try c.number(solid, 3) * (self.reader.angle_scale orelse return error.Unsupported);
        if (angle <= 0 or angle > std.math.tau + 1e-9) return error.Malformed;
        var r = self.makeRecord(.axis, false, solid.id, p);
        r.reference = "revolution_path";
        r.uncut = uncut;
        const curve = try self.single(.{ .type = .arc, .centre = centre, .normal = n, .x_axis = vec.scale(vec.sub(origin, centre), 1 / radius), .radius = radius, .sweep = angle });
        r.curve = try c.transform(self.a, curve, Mat.mul(world, try c.position(file, solid, 1)));
        try self.append(r);
    }
    fn directrix(self: *Extraction, solid: E) c.Error!t.Curve {
        if (solid.isType("IFCSWEPTDISKSOLIDPOLYGONAL")) {
            const fillet = solid.valueAt(5) orelse return error.Malformed;
            if (fillet != .omitted and (fillet.asReal() orelse return error.Malformed) != 0) return error.Unsupported;
        }
        const source = try c.ref(self.context.file, solid, 0);
        const start = solid.valueAt(3) orelse return error.Malformed;
        const end = solid.valueAt(4) orelse return error.Malformed;
        if (source.isType("IFCLINE")) {
            if (start == .omitted or end == .omitted) return error.Unsupported;
            const lo = start.asReal() orelse return error.Malformed;
            const hi = end.asReal() orelse return error.Malformed;
            if (!std.math.isFinite(lo) or !std.math.isFinite(hi) or hi <= lo) return error.Malformed;
            const origin = try c.point(self.context.file, (try c.ref(self.context.file, source, 0)).id);
            const vector = try c.ref(self.context.file, source, 1);
            if (!vector.isType("IFCVECTOR")) return error.Malformed;
            const magnitude = try c.number(vector, 1);
            if (magnitude <= 0) return error.Malformed;
            const direction = vec.scale(try c.direction(self.context.file, try c.ref(self.context.file, vector, 0)), magnitude);
            return self.single(c.line(vec.add(origin, vec.scale(direction, lo)), vec.add(origin, vec.scale(direction, hi))));
        }
        if (start == .omitted and end == .omitted) return self.reader.read(source);
        if (source.isType("IFCINDEXEDPOLYCURVE")) return error.Unsupported;
        const curve = try self.reader.read(source);
        if (source.isType("IFCCOMPOSITECURVE")) {
            if (curve.parameter_spans.len != curve.segments.len) return error.Unsupported;
            var total: f64 = 0;
            for (curve.parameter_spans) |span| total += span;
            const lo = if (start == .omitted) 0 else start.asReal() orelse return error.Malformed;
            const hi = if (end == .omitted) total else end.asReal() orelse return error.Malformed;
            if (!std.math.isFinite(lo) or !std.math.isFinite(hi) or lo < 0 or hi > total + 1e-9 * total or hi <= lo) return error.Malformed;
            var segments: std.ArrayListUnmanaged(t.Segment) = .empty;
            var offset: f64 = 0;
            for (curve.segments, curve.parameter_spans) |segment, span| {
                if (span <= 0) return error.Malformed;
                const a = @max(lo, offset);
                const b = @min(hi, offset + span);
                if (b > a + 1e-12) {
                    var trimmed = segment;
                    const f0 = (a - offset) / span;
                    const f1 = (b - offset) / span;
                    switch (segment.type) {
                        .line => {
                            trimmed.a = vec.add(segment.a.?, vec.scale(vec.sub(segment.b.?, segment.a.?), f0));
                            trimmed.b = vec.add(segment.a.?, vec.scale(vec.sub(segment.b.?, segment.a.?), f1));
                        },
                        .polyline => {
                            const last: f64 = @floatFromInt(segment.points.len - 1);
                            var pts: std.ArrayListUnmanaged(t.V3) = .empty;
                            try pts.append(self.a, polyAt(segment.points, f0 * last));
                            var index: usize = @intFromFloat(@floor(f0 * last) + 1);
                            while (@as(f64, @floatFromInt(index)) < f1 * last) : (index += 1) try pts.append(self.a, segment.points[index]);
                            try pts.append(self.a, polyAt(segment.points, f1 * last));
                            trimmed.points = pts.items;
                        },
                        else => {
                            trimmed.start = segment.start + segment.sweep * f0;
                            trimmed.sweep = segment.sweep * (f1 - f0);
                            if (trimmed.type == .circle) trimmed.type = .arc;
                        },
                    }
                    try segments.append(self.a, trimmed);
                }
                offset += span;
            }
            if (segments.items.len == 0) return error.Malformed;
            return .{ .segments = segments.items, .closed = c.closed(segments.items) };
        }
        if (curve.segments.len != 1) return error.Unsupported;
        var s = curve.segments[0];
        if (s.type == .polyline) {
            const max: f64 = @floatFromInt(s.points.len - 1);
            const lo = if (start == .omitted) 0 else start.asReal() orelse return error.Malformed;
            const hi = if (end == .omitted) max else end.asReal() orelse return error.Malformed;
            if (!std.math.isFinite(lo) or !std.math.isFinite(hi) or lo < 0 or hi > max or lo >= hi) return error.Malformed;
            var pts: std.ArrayListUnmanaged(t.V3) = .empty;
            try pts.append(self.a, polyAt(s.points, lo));
            var i: usize = @intFromFloat(@floor(lo) + 1);
            while (@as(f64, @floatFromInt(i)) < hi) : (i += 1) try pts.append(self.a, s.points[i]);
            try pts.append(self.a, polyAt(s.points, hi));
            s.points = pts.items;
        } else if (s.type == .circle or s.type == .arc or s.type == .ellipse) {
            const factor = self.reader.angle_scale orelse return error.Unsupported;
            const lo = if (start == .omitted) s.start else (start.asReal() orelse return error.Malformed) * factor;
            const hi = if (end == .omitted) s.start + s.sweep else (end.asReal() orelse return error.Malformed) * factor;
            if (!std.math.isFinite(lo) or !std.math.isFinite(hi) or lo < s.start or hi > s.start + s.sweep or hi <= lo) return error.Unsupported;
            s.start = lo;
            s.sweep = hi - lo;
            if (s.type == .circle) s.type = .arc;
        } else return error.Unsupported;
        return self.single(s);
    }
    fn grid(self: *Extraction, product: E, world: Mat) error{OutOfMemory}!void {
        inline for (.{ @as(usize, 7), 8, 9 }, .{ .U, .V, .W }) |i, role| {
            if (product.valueAt(i)) |v| if (v != .omitted) {
                if (v.asList()) |axes| {
                    for (axes) |arg| {
                        const id = arg.value.asRef();
                        var r = self.makeRecord(.grid_axis, true, id, .{});
                        r.role = role;
                        if (id == null) {
                            try self.failed(r, error.Malformed);
                            continue;
                        }
                        const axis = self.context.file.byId(id.?) orelse {
                            try self.failed(r, error.Missing);
                            continue;
                        };
                        if (!axis.isType("IFCGRIDAXIS")) {
                            try self.failed(r, error.Malformed);
                            continue;
                        }
                        r.tag = try self.copy(axis.stringAt(0));
                        r.same_sense = c.boolean(axis, 2) catch |err| {
                            try self.failed(r, err);
                            continue;
                        };
                        const curve_source = c.ref(self.context.file, axis, 1) catch |err| {
                            try self.failed(r, err);
                            continue;
                        };
                        var curve = self.reader.read(curve_source) catch |err| {
                            try self.failed(r, err);
                            continue;
                        };
                        if (!r.same_sense.?) curve = c.reverse(self.a, curve) catch |err| {
                            try self.failed(r, err);
                            continue;
                        };
                        r.curve = c.transform(self.a, curve, world) catch |err| {
                            try self.failed(r, err);
                            continue;
                        };
                        try self.append(r);
                    }
                } else try self.failed(self.makeRecord(.grid_axis, true, null, .{}), error.Malformed);
            };
        }
    }
};
fn polyAt(points: []const t.V3, param: f64) t.V3 {
    const i: usize = @min(@as(usize, @intFromFloat(@floor(param))), points.len - 2);
    return vec.add(points[i], vec.scale(vec.sub(points[i + 1], points[i]), param - @as(f64, @floatFromInt(i))));
}
fn eq(s: ?[]const u8, value: []const u8) bool {
    return if (s) |v| std.ascii.eqlIgnoreCase(v, value) else false;
}
fn frame(mat: Mat) t.Frame {
    return .{ .origin = mat.transformPoint(.{ 0, 0, 0 }), .x_axis = vec.normalize(mat.transformVec(.{ 1, 0, 0 })) orelse .{ 0, 0, 0 }, .y_axis = vec.normalize(mat.transformVec(.{ 0, 1, 0 })) orelse .{ 0, 0, 0 }, .z_axis = vec.normalize(mat.transformVec(.{ 0, 0, 1 })) orelse .{ 0, 0, 0 } };
}
fn canonicalZero(v: t.V3) t.V3 {
    var result = v;
    for (&result) |*n| if (n.* == 0) {
        n.* = 0;
    };
    return result;
}

fn finite(value: anytype) bool {
    return switch (@typeInfo(@TypeOf(value))) {
        .float => std.math.isFinite(value),
        .optional => if (value) |v| finite(v) else true,
        .array => blk: {
            for (value) |v| if (!finite(v)) break :blk false;
            break :blk true;
        },
        .pointer => |info| if (info.size == .slice and info.child != u8) blk: {
            for (value) |v| if (!finite(v)) break :blk false;
            break :blk true;
        } else true,
        .@"struct" => |info| blk: {
            inline for (info.field_names) |name| if (!finite(@field(value, name))) break :blk false;
            break :blk true;
        },
        else => true,
    };
}
