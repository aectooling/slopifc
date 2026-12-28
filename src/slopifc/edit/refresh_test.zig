//! Geometry refresh: every patched scene equals a full preparation of the
//! target revision in the displayed frame, and the immutable render of its
//! native save/reopen in that frame.
const std = @import("std");
const t = std.testing;
const a = t.allocator;
const edit = @import("overlay.zig");
const pin = @import("pin.zig");
const pin_test = @import("pin_test.zig");
const scoped = @import("scoped_geometry.zig");
const sg = @import("scoped_geometry_test.zig");
const refresh = @import("refresh.zig");
const live = @import("../live_geometry.zig");
const delete_index = @import("delete_index.zig");
const parser = @import("../parser/parser.zig");
const prepared = @import("../geom/prepared_geometry.zig");
const document = @import("../testing/step_fixture.zig").document;
const Schema = @import("../schema/metadata.zig").Schema;
const Impl = sg.Impl;
const Result = Impl.Result;
const flags = sg.flags;

/// Immutable render of a reopened owner in a forced frame and cache state.
const ReopenedLookup = struct {
    file: *parser.IfcFile,
    schema: Schema,
    pub fn indexOfExpressId(self: ReopenedLookup, id: u64) u32 {
        return self.file.rowById(id) orelse std.math.maxInt(u32);
    }
    pub fn expressIdAt(self: ReopenedLookup, row: u32) u64 {
        return self.file.instanceAt(row).id;
    }
    pub fn typeIdAt(self: ReopenedLookup, row: u32) u16 {
        return self.schema.entityIndex(self.file.instanceAt(row).type_name) orelse std.math.maxInt(u16);
    }
};

fn reopenedRender(bytes: []const u8, frame: ?prepared.RenderFrame, force_cache: bool) !Result {
    const model = try pin_test.Model.open(a, bytes, 99);
    defer model.deinit();
    var file = parser.IfcFile.init(a, "reopened.ifc");
    defer file.deinit();
    try file.loadFromRecordStore(&model.store);
    const schema = model.schema;
    var counts: Impl.MappedCounts = .{ .mapped_items = 0, .representation_maps = 0, .force_cache = force_cache };
    for (model.store.type_ids) |type_id| {
        if (schema.entityIndex("IFCMAPPEDITEM")) |m| if (schema.isA(type_id, m)) {
            counts.mapped_items += 1;
        };
        if (schema.entityIndex("IFCREPRESENTATIONMAP")) |m| if (schema.isA(type_id, m)) {
            counts.representation_maps += 1;
        };
    }
    var forced = frame;
    return Impl.buildScoped(a, &file, ReopenedLookup{ .file = &file, .schema = schema }, flags, null, null, null, null, counts, null, if (forced) |*f| f else null, .{});
}

fn hasInstances(result: *const Result, product: u64) bool {
    const s = result.render_storage;
    for (s.instance_entity_indices) |entity| if (s.entity_express_ids[entity] == product) return true;
    return false;
}

fn productsOf(result: *const Result, out: *std.AutoArrayHashMapUnmanaged(u64, void)) !void {
    const s = result.render_storage;
    for (s.instance_entity_indices) |entity| try out.put(a, s.entity_express_ids[entity], {});
}

fn contains(ids: []const u64, id: u64) bool {
    return std.mem.indexOfScalar(u64, ids, id) != null;
}

/// The displayed scene with the patch applied equals `oracle`, product by
/// product: instances, matrices, flags, materials and geometry bytes.
fn expectPatched(displayed: *const Result, patch: *const refresh.Patch, oracle: *const Result) !void {
    var expected: std.AutoArrayHashMapUnmanaged(u64, void) = .empty;
    defer expected.deinit(a);
    try productsOf(oracle, &expected);
    const part: ?*const Result = if (patch.batch) |batch| &batch.result else null;
    for (expected.keys()) |product| {
        const source = if (contains(patch.plan.prepare, product)) part orelse return error.TestUnexpectedResult else displayed;
        sg.expectProductSlice(oracle, source, product) catch |err| {
            std.debug.print("product #{d} differs from the full oracle (patched: {})\n", .{ product, source != displayed });
            return err;
        };
    }
    var shown: std.AutoArrayHashMapUnmanaged(u64, void) = .empty;
    defer shown.deinit(a);
    try productsOf(displayed, &shown);
    if (part) |r| try productsOf(r, &shown);
    for (shown.keys()) |product| {
        if (expected.contains(product)) continue;
        // Gone from the target: the patch must remove it.
        if (!contains(patch.removed, product)) {
            std.debug.print("product #{d} keeps a live pick target\n", .{product});
            return error.TestUnexpectedResult;
        }
    }
    for (patch.removed) |product| try t.expect(!hasInstances(oracle, product));
    // Untouched products keep their displayed buffers: the patch carries
    // only the products it prepared.
    if (part) |r| {
        var carried: std.AutoArrayHashMapUnmanaged(u64, void) = .empty;
        defer carried.deinit(a);
        try productsOf(r, &carried);
        for (carried.keys()) |product| try t.expect(contains(patch.plan.prepare, product));
    }
    if (part) |r| if (r.render_storage.model_origin.len == 3 and oracle.render_storage.model_origin.len == 3) {
        try t.expectEqualSlices(f64, oracle.render_storage.model_origin, r.render_storage.model_origin);
    };
}

/// One owner with its M2-B reverse index, role index and a displayed scene.
const Session = struct {
    owner: sg.Owner,
    cache: delete_index.Cache,
    scene: *refresh.Scene,
    /// The displayed scene's render: a full preparation, then each oracle.
    displayed: Result,
    frame: prepared.RenderFrame,
    /// Cache record of the displayed full preparation.
    admission: scoped.Admission = .{},
    options: refresh.RefreshOptions = .{},

    /// A scene registered with the bail state its displayed preparation reports.
    fn open(bytes: []const u8) !*Session {
        return openWith(bytes, .{ .flags = flags }, true);
    }

    /// `scene` gets the displayed origin and, when `report`, the displayed
    /// preparation's bail state; its other cache fields are taken as given.
    fn openWith(bytes: []const u8, scene: refresh.SceneOptions, report: bool) !*Session {
        const self = try a.create(Session);
        errdefer a.destroy(self);
        self.options = .{};
        self.owner = try sg.Owner.open(bytes);
        errdefer self.owner.deinit();
        self.cache = delete_index.Cache.init(a);
        errdefer self.cache.deinit();
        while (self.cache.index == null) try self.cache.step(self.owner.model.base(), &self.owner.model.overlay, .{}, 1 << 20, false, 0);
        const snapshot = try self.owner.model.acquire();
        defer snapshot.releaseLocked();
        var borrow = try pin.Borrow.begin(snapshot);
        defer borrow.end();
        // The displayed full scene, in its own (natural) frame.
        self.frame = .{};
        var stats: scoped.Stats = .{};
        self.displayed = (try scoped.prepare(Impl, a, &borrow, .{ .flags = flags, .scope = .full, .frame = &self.frame, .stats = &stats })).result;
        errdefer self.displayed.render_storage.deinit(a);
        self.admission = stats.admission;
        try t.expect(self.frame.captured);
        var origin: [3]f64 = undefined;
        @memcpy(&origin, self.displayed.render_storage.model_origin);
        var options = scene;
        options.origin = origin;
        if (report) options.bail = if (stats.admission.bailed_out) .bailed else .clean;
        self.scene = try refresh.Scene.open(a, snapshot, self.context(), options);
        // The captured frame is the full scene's.
        try t.expectEqual(self.frame.reference, self.scene.frame.?.reference);
        try t.expectEqual(origin, self.scene.frame.?.origin);
        return self;
    }

    fn context(self: *Session) refresh.Context {
        return .{ .role_base = &self.owner.base, .delta_allocator = a };
    }

    fn deinit(self: *Session) void {
        self.scene.close();
        self.displayed.render_storage.deinit(a);
        self.cache.deinit();
        self.owner.deinit();
        a.destroy(self);
    }

    fn model(self: *Session) *pin_test.Model {
        return self.owner.model;
    }

    fn index(self: *Session) *const delete_index.Index {
        return &self.cache.index.?;
    }

    fn registerInstances(self: *Session) !void {
        const storage = self.displayed.render_storage;
        const products = try a.alloc(u64, storage.instance_entity_indices.len);
        defer a.free(products);
        const precision = try a.alloc(refresh.MeshPrecision.Summary, products.len);
        defer a.free(precision);
        for (storage.instance_entity_indices, products, precision) |entity, *id, *summary| {
            id.* = storage.entity_express_ids[entity];
            // The two mapped occurrences share the fixture's 0.5 m cube.
            // Only certify that upload, with a conservative 1 mm radius.
            summary.* = if (id.* == 93 or id.* == 97) .{ -0.5, -0.5, -0.5, 0.001, 0.5, 0.5, 0.5 } else @splat(0);
        }
        const scene = try refresh.Scene.open(a, self.scene.snapshot, self.context(), .{
            .flags = flags,
            .origin = self.frame.origin,
            .bail = self.scene.bail,
            .cache = self.scene.cache,
            .products = storage.entity_express_ids.len,
            .instances = .{
                .products = products,
                .matrices = std.mem.bytesAsSlice([16]f32, std.mem.sliceAsBytes(storage.instance_matrices)),
                .precision = precision,
            },
        });
        self.scene.close();
        self.scene = scene;
    }

    /// Refresh to the current revision.
    fn refreshNow(self: *Session) !*refresh.Patch {
        const snapshot = try self.model().acquire();
        defer snapshot.releaseLocked();
        return refresh.refresh(a, self.scene, snapshot, self.index(), self.context(), self.options);
    }

    /// The target revision rendered in full in the scene's frame, live and
    /// by save/reopen; both must agree.
    fn oracle(self: *Session, snapshot: *pin.Snapshot) !Result {
        var borrow = try pin.Borrow.begin(snapshot);
        defer borrow.end();
        var frame = self.scene.frame.?;
        const force = self.scene.cache == .enabled and !scoped.admissionOf(&borrow).preflight_enabled;
        const result = (try scoped.prepare(Impl, a, &borrow, .{ .flags = flags, .scope = .full, .frame = &frame, .force_cache = force })).result;
        errdefer {
            var r = result;
            r.render_storage.deinit(a);
        }
        const bytes = try pin_test.saveSnapshot(a, snapshot);
        defer a.free(bytes);
        var reopened = try reopenedRender(bytes, self.scene.frame.?, force);
        defer reopened.render_storage.deinit(a);
        sg.expectSameRender(&reopened, &result) catch |err| {
            std.debug.print("live full prepare differs from save/reopen in the scene frame\n", .{});
            return err;
        };
        return result;
    }

    /// Refresh, expect a patch, check it against both oracles, publish it.
    fn expectPatch(self: *Session) !refresh.Counts {
        const patch = try self.refreshNow();
        defer patch.destroy();
        if (patch.reason() != .none) {
            std.debug.print("unexpected full refresh: {s} (#{d})\n", .{ @tagName(patch.reason()), patch.plan.reason_id });
            return error.TestUnexpectedResult;
        }
        var expected = try self.oracle(patch.target.?);
        errdefer expected.render_storage.deinit(a);
        try expectPatched(&self.displayed, patch, &expected);
        try self.scene.publish(patch);
        self.displayed.render_storage.deinit(a);
        self.displayed = expected;
        return patch.plan.counts;
    }

    fn expectRoute(self: *Session, reason: refresh.Reason) !void {
        const patch = try self.refreshNow();
        defer patch.destroy();
        try t.expectEqual(reason, patch.reason());
        try t.expect(patch.batch == null);
        try t.expectError(error.FullRefreshRequired, self.scene.publish(patch));
    }
};

fn print(buffer: []u8, comptime format: []const u8, args: anytype) ![]const u8 {
    return std.fmt.bufPrint(buffer, format, args);
}

fn commit(s: *Session) !void {
    _ = try s.model().overlay.commit(s.model().base());
}

test "refresh: bound clearance at a face interior and between crossed edges" {
    // The nearest vertices and triangle altitudes stay far apart in both
    // cases. A chunk-local index offset keeps the test off the first mesh.
    const indices = [_]u32{ 7, 8, 9, 10, 11, 12 };
    for ([_]f32{ 0, 0.000025, 0.5 }) |gap| {
        const face = [_]f32{ 0, 0, 0, 4, 0, 0, 0, 4, 0, 1, 1, gap, 2, 1, 1, 1, 2, 1 };
        const edges = [_]f32{ -1, 0, 0, 1, 0, 0, 0, 0, -1, 0, -1, gap, 0, 1, gap, 0, 0, 1 };
        for ([_][]const f32{ &face, &edges }) |vertices| {
            const mesh: refresh.MeshPrecision = .{ .vertices = vertices, .stride = 3 };
            const radius = mesh.summarize(&indices, 7)[3];
            try t.expect(radius <= gap / 4);
            if (gap > 0) try t.expect(radius > 0);
            if (gap == 0.5) try t.expect(radius > 0.0001);
            try t.expectEqual(0, mesh.summarize(&indices, 8)[3]);
        }
    }
}

test "refresh: inconclusive clearance sweep leaves the mesh on ordinary routing" {
    // Two columns of separated triangles. Every point in one column is
    // a candidate for every face in that column, even far away along Y.
    var vertices: [384 * 9]f32 = undefined;
    var indices: [384 * 3]u32 = undefined;
    for (0..384) |i| {
        const x: f32 = @floatFromInt(i % 2);
        const y: f32 = @floatFromInt(i / 2 * 2);
        vertices[i * 9 ..][0..9].* = .{ x, y, 0, x, y + 1, 0, x, y, 1 };
    }
    for (&indices, 0..) |*index, i| index.* = @intCast(i);
    const small: refresh.MeshPrecision = .{ .vertices = vertices[0 .. vertices.len / 4], .stride = 3 };
    try t.expect(small.summarize(indices[0 .. indices.len / 4], 0)[3] > 0);
    const large: refresh.MeshPrecision = .{ .vertices = &vertices, .stride = 3 };
    try t.expectEqual(0, large.summarize(&indices, 0)[3]);
}

test "refresh: mapped placements move only their rows in the displayed millimetre frame" {
    const s = try Session.open(document("IFC4", &sg.base_rows));
    defer s.deinit();
    try s.registerInstances();
    const model = s.model();
    try model.overlay.begin();
    try model.replace(94, "#94=IFCCARTESIANPOINT((5000.,3500.,250.));");
    try commit(s);
    s.options.limits.max_visits = 1;
    try s.expectRoute(.routing_budget);
    s.options.limits = .{ .max_products = 1, .scene_percent = 1 };
    const patch = try s.refreshNow();
    defer patch.destroy();
    const moves = patch.plan.moves orelse return error.TestUnexpectedResult;
    try t.expect(patch.batch == null);
    try t.expectEqual(0, patch.plan.prepare.len);
    try t.expectEqual(0, patch.plan.companions.len);
    try t.expectEqual(1, moves.rows.len);
    var expected = try s.oracle(patch.target.?);
    defer expected.render_storage.deinit(a);
    const row = moves.rows[0];
    const data = expected.render_storage;
    try t.expectEqual(97, data.entity_express_ids[data.instance_entity_indices[row]]);
    for (data.instance_matrices[16 * row ..][0..16], moves.matrices[0]) |want, got|
        try t.expectApproxEqAbs(want, got, 1e-6);
    // Both translations and rotations walk the mapped representation.
    // A budget one visit short must refuse the entire result.
    s.options.limits.max_visits = patch.plan.counts.visits - 1;
    try s.expectRoute(.routing_budget);
    try s.scene.publish(patch);
    try t.expect(s.scene.layout != null);

    try model.overlay.begin();
    try model.replace(95, "#95=IFCAXIS2PLACEMENT3D(#94,#3,#2);");
    try commit(s);
    s.options.limits = .{};
    const rotation = try s.refreshNow();
    defer rotation.destroy();
    const rotated = rotation.plan.moves orelse return error.TestUnexpectedResult;
    s.options.limits.max_visits = rotation.plan.counts.visits - 1;
    try s.expectRoute(.routing_budget);
    try t.expect(rotation.batch == null);
    try t.expectEqualSlices(u32, moves.rows, rotated.rows);
    var fresh = try s.oracle(rotation.target.?);
    defer fresh.render_storage.deinit(a);
    for (fresh.render_storage.instance_matrices[16 * row ..][0..16], rotated.matrices[0]) |want, got|
        try t.expectApproxEqAbs(want, got, 1e-6);
}

test "refresh: cancellation stops short moves and preserves the scene and earlier patch" {
    const s = try Session.open(document("IFC4", &sg.base_rows));
    defer s.deinit();
    const model = s.model();
    try model.overlay.begin();
    try model.replace(94, "#94=IFCCARTESIANPOINT((5000.,3500.,250.));");
    try commit(s);
    var cancel = std.atomic.Value(u32).init(1);
    s.options.limits.scene_percent = 100;
    s.options.cancellation = &cancel;
    try t.expectError(error.Cancelled, s.refreshNow());

    try s.registerInstances();
    const generation = s.scene.generation;
    const stamp = s.scene.stamp();
    try t.expectError(error.Cancelled, s.refreshNow());
    cancel.store(0, .release);
    const pending = try s.refreshNow();
    defer pending.destroy();
    try t.expect(pending.plan.moves != null);
    try t.expect(pending.plan.counts.visits < 1024);
    cancel.store(1, .release);
    try t.expectError(error.Cancelled, s.refreshNow());
    try t.expectEqual(generation, s.scene.generation);
    try t.expect(s.scene.stamp().eql(stamp));
    try t.expect(s.scene.layout != null);
    cancel.store(0, .release);
    try s.scene.publish(pending);
    try t.expect(s.scene.stamp().eql(pending.to));
}

test "refresh: a same-revision full stream invalidates pending moves" {
    const s = try Session.open(document("IFC4", &sg.base_rows));
    defer s.deinit();
    try s.registerInstances();
    const metadata = try s.refreshNow();
    defer metadata.destroy();
    const full = try refresh.beginFull(a, s.scene, s.scene.snapshot, s.context(), .{ .window_bytes = 1 });
    defer full.destroy();
    while (true) switch (try full.stream.?.next()) {
        .batch => |batch| batch.destroy(),
        .pending => continue,
        .done => break,
    };

    const model = s.model();
    try model.overlay.begin();
    try model.replace(94, "#94=IFCCARTESIANPOINT((5000.,3500.,250.));");
    try commit(s);
    const pending = try s.refreshNow();
    defer pending.destroy();
    try t.expect(pending.plan.moves != null);

    try s.scene.publish(full);
    try t.expect(s.scene.stamp().eql(pending.from));
    try t.expect(s.scene.layout == null);
    const generation = s.scene.generation;
    try t.expectError(error.StaleResult, s.scene.publish(pending));
    try t.expectEqual(generation, s.scene.generation);
    try t.expect(s.scene.stamp().eql(pending.from));
    try t.expect(pending.target != null);
    // A pending no-op patch uses no rows and remains publishable.
    const frame = s.scene.frame.?;
    try s.scene.publish(metadata);
    try t.expectEqual(frame, s.scene.frame.?);
    try t.expectEqual(0, s.scene.reference_product);

    // Register the original full table again at the still-displayed revision.
    try s.registerInstances();
    const fresh = try s.refreshNow();
    defer fresh.destroy();
    try t.expect(fresh.plan.moves != null);
    try s.scene.publish(fresh);
    try t.expect(s.scene.stamp().eql(pending.to));
}

test "refresh: a same-revision stream rejects stale replacements but keeps label edits" {
    const s = try Session.open(document("IFC4", &sg.base_rows));
    defer s.deinit();
    try t.expect(s.scene.layout == null);
    try t.expect(s.scene.reference_product != 0);
    const full = try refresh.beginFull(a, s.scene, s.scene.snapshot, s.context(), .{ .window_bytes = 1 });
    defer full.destroy();
    while (true) switch (try full.stream.?.next()) {
        .batch => |batch| batch.destroy(),
        .pending => continue,
        .done => break,
    };
    const model = s.model();
    try model.overlay.begin();
    try model.replace(23, "#23=IFCWALL('2O2Fr$t4X7Zf8NOew3FLOH',$,'Renamed',$,$,#22,#13,$,$);");
    try commit(s);
    const label = try s.refreshNow();
    defer label.destroy();
    try t.expect(label.plan.metadata_only);
    try model.overlay.begin();
    try model.replace(30, "#30=IFCCARTESIANPOINT((5000.,0.,0.));");
    try commit(s);
    const pending = try s.refreshNow();
    defer pending.destroy();
    try t.expect(pending.batch != null);
    try s.scene.publish(full);
    const frame = s.scene.frame.?;
    const generation = s.scene.generation;
    try t.expectError(error.StaleResult, s.scene.publish(pending));
    try t.expectEqual(generation, s.scene.generation);
    try t.expect(s.scene.stamp().eql(pending.from));
    try t.expectEqual(frame, s.scene.frame.?);
    try t.expectEqual(0, s.scene.reference_product);
    try s.scene.publish(label);
    try t.expectEqual(frame, s.scene.frame.?);
    try t.expectEqual(0, s.scene.reference_product);
    try t.expect(s.scene.stamp().eql(label.to));
}

test "refresh: moving a cut host or a shared shape point retains ordinary routing" {
    const s = try Session.open(document("IFC4", &sg.base_rows));
    defer s.deinit();
    try s.registerInstances();
    const model = s.model();
    try model.overlay.begin();
    try model.replace(20, "#20=IFCCARTESIANPOINT((1200.,0.,0.));");
    try commit(s);
    s.options.limits.scene_percent = 100;
    const patch = try s.refreshNow();
    defer patch.destroy();
    try t.expect(patch.plan.moves == null and patch.batch != null);
    try t.expect(s.scene.layout != null);
    try s.scene.publish(patch);
    try t.expect(s.scene.layout == null);
    try model.overlay.begin();
    try model.replace(72, "#72=IFCCARTESIANPOINT((700.,700.,0.));");
    try commit(s);
    const shape = try s.refreshNow();
    defer shape.destroy();
    try t.expect(shape.plan.moves == null);
}

test "refresh: patched scenes equal the full oracle and save/reopen" {
    const s = try Session.open(document("IFC4", &sg.base_rows));
    defer s.deinit();
    const m = s.model();
    const o = &m.overlay;
    const base = m.base();
    var text: [256]u8 = undefined;
    const frame = s.scene.frame.?;

    // Placement point of one wall.
    try o.begin();
    try m.replace(30, "#30=IFCCARTESIANPOINT((5000.,0.,0.));");
    try commit(s);
    var counts = try s.expectPatch();
    try t.expectEqual(@as(u64, 1), counts.affected);

    // A shared mesh: both walls use profile #10.
    try o.begin();
    try m.replace(10, "#10=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,450.,600.);");
    try commit(s);
    counts = try s.expectPatch();
    try t.expectEqual(@as(u64, 2), counts.affected);

    // An ancestor placement: wall A's placement also places its opening.
    try o.begin();
    try m.replace(20, "#20=IFCCARTESIANPOINT((1500.,250.,0.));");
    try commit(s);
    counts = try s.expectPatch();
    try t.expectEqual(@as(u64, 2), counts.affected);

    // A style colour reached through a styled item.
    try o.begin();
    try m.replace(40, "#40=IFCCOLOURRGB('Red',0.9,0.1,0.1);");
    try commit(s);
    counts = try s.expectPatch();
    try t.expectEqual(@as(u64, 2), counts.affected);

    // Dense topology behind the shared map: both columns, first occurrence
    // #93 among them.
    try o.begin();
    try m.replace(72, "#72=IFCCARTESIANPOINT((700.,700.,0.));");
    try commit(s);
    counts = try s.expectPatch();
    try t.expectEqual(@as(u64, 2), counts.affected);
    try t.expectEqual(@as(u64, 1), counts.maps);
    try t.expectEqual(@as(u64, 0), counts.companions);

    // Reroute the opening to the other wall: old and new hosts.
    try o.begin();
    try m.replace(66, "#66=IFCRELVOIDSELEMENT('3O2Fr$t4X7Zf8NOew3FLOL',$,$,$,#33,#65);");
    try commit(s);
    counts = try s.expectPatch();
    try t.expectEqual(@as(u64, 2), counts.affected);

    // Remove the void, then add a new one on wall A.
    try o.begin();
    try o.delete(base, m.rowOf(66));
    try commit(s);
    counts = try s.expectPatch();
    try t.expectEqual(@as(u64, 1), counts.affected);
    try o.begin();
    const voids = try o.reserveIds(base, 1);
    _ = try o.create(base, try print(&text, "#{d}=IFCRELVOIDSELEMENT('3O2Fr$t4X7Zf8NOew3FLOX',$,$,$,#23,#65);", .{voids}));
    try commit(s);
    counts = try s.expectPatch();
    try t.expectEqual(@as(u64, 1), counts.affected);

    // Delete a map user that is not the first occurrence.
    try o.begin();
    try m.replace(100, "#100=IFCRELDEFINESBYTYPE('0O2Fr$t4X7Zf8NOew3FLOQ',$,$,$,(#98),#99);");
    try o.delete(base, m.rowOf(97));
    try commit(s);
    {
        const patch = try s.refreshNow();
        defer patch.destroy();
        try t.expectEqualSlices(u64, &.{97}, patch.plan.deleted);
        try t.expect(contains(patch.removed, 97));
    }
    counts = try s.expectPatch();
    try t.expectEqual(@as(u64, 1), counts.deleted);

    // Create a product on the shared map: the first occurrence #93 is
    // prepared with it as a companion.
    try o.begin();
    const column = try o.reserveIds(base, 3);
    _ = try o.create(base, try print(&text, "#{d}=IFCCARTESIANPOINT((4000.,6000.,0.));", .{column}));
    _ = try o.create(base, try print(&text, "#{d}=IFCLOCALPLACEMENT($,#{d});", .{ column + 1, column + 2 }));
    _ = try o.create(base, try print(&text, "#{d}=IFCAXIS2PLACEMENT3D(#{d},#2,#3);", .{ column + 2, column }));
    try commit(s);
    _ = try s.expectPatch();
    try o.begin();
    const product = try o.reserveIds(base, 1);
    _ = try o.create(base, try print(&text, "#{d}=IFCCOLUMN('0O2Fr$t4X7Zf8NOew3FLOZ',$,'Column C',$,$,#{d},#87,$,$);", .{ product, column + 1 }));
    try commit(s);
    {
        const patch = try s.refreshNow();
        defer patch.destroy();
        try t.expectEqualSlices(u64, &.{93}, patch.plan.companions);
    }
    counts = try s.expectPatch();
    try t.expectEqual(@as(u64, 1), counts.companions);

    // A detached representation: the mesh product loses its pick target.
    try o.begin();
    try m.replace(117, "#117=IFCBUILDINGELEMENTPROXY('0O2Fr$t4X7Zf8NOew3FLOR',$,'Mesh',$,$,#116,$,$,$);");
    try commit(s);
    {
        const patch = try s.refreshNow();
        defer patch.destroy();
        try t.expectEqualSlices(u64, &.{117}, patch.removed);
    }
    counts = try s.expectPatch();

    // Delete the bounds-extremum wall: the frame stays fixed.
    try o.begin();
    try m.replace(57, "#57=IFCRELASSOCIATESMATERIAL('1O2Fr$t4X7Zf8NOew3FLOJ',$,$,$,(#93),#50);");
    try o.delete(base, m.rowOf(33));
    try commit(s);
    counts = try s.expectPatch();
    try t.expectEqual(@as(u64, 1), counts.deleted);

    // Delete the map's first occurrence: the master moves to the new column,
    // so every remaining user of the map is refreshed.
    try o.begin();
    try m.replace(57, "#57=IFCRELASSOCIATESMATERIAL('1O2Fr$t4X7Zf8NOew3FLOJ',$,$,$,(#23),#50);");
    try o.delete(base, m.rowOf(93));
    try commit(s);
    {
        const patch = try s.refreshNow();
        defer patch.destroy();
        try t.expect(contains(patch.plan.prepare, product));
        try t.expect(contains(patch.plan.deleted, 93));
    }
    counts = try s.expectPatch();

    // Undo every publication in one refresh, then redo them all.
    while (o.undo()) |_| {} else |_| {}
    _ = try s.expectPatch();
    while (o.redo()) |_| {} else |_| {}
    _ = try s.expectPatch();

    // The origin stays fixed after changing the first wall. No product
    // fixes the reference once the two frames have proved equivalent.
    try t.expectEqual(@as(u64, 0), s.scene.reference_product);
    try t.expectEqual([3]f64{ 0, 0, 0 }, s.scene.frame.?.reference);
    try t.expectEqual(frame.origin, s.scene.frame.?.origin);
}

test "refresh: cancellation in explicit product directions preserves a rotation" {
    // #302 and #303 round to identical f64 ratios. Their STEP cross products
    // differ enough to move a child 100 m along local X by about 2.91 mm.
    const rows = comptime blk: {
        @setEvalBranchQuota(5000);
        var rows = sg.base_rows ++ [_][]const u8{
            "#304=IFCCARTESIANPOINT((100000.,0.,0.));",
            "#305=IFCAXIS2PLACEMENT3D(#304,$,$);",
            "#306=IFCLOCALPLACEMENT($,#95);",
            "#301=IFCDIRECTION((6000.,8000.,0.));",
            "#302=IFCDIRECTION((6000.,8000.,1.1E-8));",
            "#303=IFCDIRECTION((6000.0000000000004,8000.,1.1E-8));",
        };
        for (&rows) |*row| {
            if (std.mem.startsWith(u8, row.*, "#94=")) row.* = "#94=IFCCARTESIANPOINT((2000.,3000.,-100000.));";
            if (std.mem.startsWith(u8, row.*, "#96=")) row.* = "#96=IFCLOCALPLACEMENT(#306,#305);";
            if (std.mem.startsWith(u8, row.*, "#95=")) row.* = "#95=IFCAXIS2PLACEMENT3D(#94,#301,#302);";
        }
        break :blk rows;
    };
    const s = try Session.open(document("IFC4", &rows));
    defer s.deinit();
    try s.registerInstances();
    const model = s.model();
    try model.overlay.begin();
    try model.replace(95, "#95=IFCAXIS2PLACEMENT3D(#94,#301,#303);");
    try commit(s);
    const patch = try s.refreshNow();
    defer patch.destroy();
    const moves = patch.plan.moves orelse return error.TestUnexpectedResult;
    try t.expectEqual(1, moves.rows.len);
    var fresh = try s.oracle(patch.target.?);
    defer fresh.render_storage.deinit(a);
    const offset = 16 * moves.rows[0];
    try t.expectEqualSlices(f32, fresh.render_storage.instance_matrices[offset..][0..16], &moves.matrices[0]);
}
