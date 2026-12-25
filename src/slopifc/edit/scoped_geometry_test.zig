//! Selected and full preparation of pinned edited revisions against the
//! independent save/reopen oracle (minimal-diff save, reopen as a new
//! immutable owner, compact projection, immutable renderer).
const std = @import("std");
const t = std.testing;
const edit = @import("overlay.zig");
const pin = @import("pin.zig");
const pin_test = @import("pin_test.zig");
const roles = @import("role_index.zig");
const scoped = @import("scoped_geometry.zig");
const parser = @import("../parser/parser.zig");
const native = @import("../native_geometry.zig");
const prepared = @import("../geom/prepared_geometry.zig");
const diagnostics = @import("../geom/diagnostics.zig");
const document = @import("../testing/step_fixture.zig").document;
const a = t.allocator;

pub const Impl = native.implementation;
const Result = Impl.Result;

pub const flags = prepared.prepare_flag_scope_building | prepared.prepare_flag_subtract_openings |
    prepared.prepare_flag_coordinate_to_origin | prepared.prepare_flag_include_bounds | prepared.prepare_flag_include_normals;

/// Exact equality of every used render-storage column.
pub fn expectSameRender(expected: *const Result, actual: *const Result) !void {
    const e = expected.render_storage;
    const g = actual.render_storage;
    inline for (@typeInfo(Impl.RenderStorage).@"struct".field_names) |name| {
        const left = @field(e, name);
        const right = @field(g, name);
        if (comptime std.mem.eql(u8, name, "vertex_chunks") or std.mem.eql(u8, name, "index_chunks")) {
            try t.expectEqual(left.spans.len, right.spans.len);
            for (left.chunks, left.spans, right.chunks, right.spans) |lc, ls, rc, rs| {
                try t.expectEqual(ls.len, rs.len);
                try t.expectEqualSlices(u8, std.mem.sliceAsBytes(lc[0..@intCast(ls.len)]), std.mem.sliceAsBytes(rc[0..@intCast(rs.len)]));
            }
        } else {
            t.expectEqualSlices(u8, std.mem.sliceAsBytes(left), std.mem.sliceAsBytes(right)) catch |err| {
                std.debug.print("render column {s} differs\n", .{name});
                return err;
            };
        }
    }
    try t.expectEqual(expected.render.geometry_count, actual.render.geometry_count);
    try t.expectEqual(expected.render.instance_count, actual.render.instance_count);
    try t.expectEqual(expected.render.material_count, actual.render.material_count);
}

fn expectSameDetails(expected: *const diagnostics.Report, actual: *const diagnostics.Report) !void {
    try t.expectEqual(expected.truncated(), actual.truncated());
    const left = expected.details();
    const right = actual.details();
    try t.expectEqual(left.len, right.len);
    for (left, right) |l, r| try t.expectEqualDeep(l, r);
    try t.expectEqualDeep(expected.counts, actual.counts);
}

/// The independent oracle: a separate owner reopened from saved bytes.
pub const Oracle = struct {
    model: *pin_test.Model,
    file: parser.IfcFile,

    pub fn open(bytes: []const u8) !*Oracle {
        const self = try a.create(Oracle);
        errdefer a.destroy(self);
        self.model = try pin_test.Model.open(a, bytes, 99);
        errdefer self.model.deinit();
        self.file = parser.IfcFile.init(a, "oracle.ifc");
        errdefer self.file.deinit();
        try self.file.loadFromRecordStore(&self.model.store);
        return self;
    }
    pub fn render(self: *Oracle, ids: ?[]const u64, report: ?*diagnostics.Report) !Result {
        return native.buildSelectedReported(a, &self.file, flags, null, ids, report);
    }
    pub fn close(self: *Oracle) void {
        self.file.deinit();
        self.model.deinit();
        a.destroy(self);
    }
};

/// Owner base role index, built once and reused by every pin.
pub const Owner = struct {
    model: *pin_test.Model,
    base: roles.Base,

    pub fn open(bytes: []const u8) !Owner {
        const model = try pin_test.Model.open(a, bytes, 7);
        errdefer model.deinit();
        return .{ .model = model, .base = try roles.Base.build(a, &model.store, model.schema) };
    }
    pub fn deinit(self: *Owner) void {
        self.base.deinit(a);
        self.model.deinit();
    }
};

pub const Revision = struct {
    snapshot: *pin.Snapshot,
    borrow: pin.Borrow,
    delta: roles.Delta,
    bytes: []u8,
    oracle: *Oracle,

    pub fn acquire(owner: *Owner) !Revision {
        const snapshot = try owner.model.acquire();
        errdefer snapshot.releaseLocked();
        var borrow = try pin.Borrow.begin(snapshot);
        errdefer borrow.end();
        var delta = try roles.Delta.build(a, &borrow, &owner.base);
        errdefer delta.deinit(a);
        const bytes = try pin_test.saveSnapshot(a, snapshot);
        errdefer a.free(bytes);
        return .{ .snapshot = snapshot, .borrow = borrow, .delta = delta, .bytes = bytes, .oracle = try Oracle.open(bytes) };
    }
    pub fn view(self: *const Revision, owner: *const Owner) roles.View {
        return .{ .base = &owner.base, .delta = &self.delta, .borrow = &self.borrow };
    }
    pub fn prepare(self: *Revision, owner: *const Owner, scope: scoped.Scope, report: ?*diagnostics.Report, omit: roles.RoleMask) !scoped.Prepared(Impl) {
        return self.prepareWith(owner, scope, report, omit, scoped.default_topology, flags);
    }
    pub fn prepareWith(self: *Revision, owner: *const Owner, scope: scoped.Scope, report: ?*diagnostics.Report, omit: roles.RoleMask, topology: scoped.TopologyMode, prepare_flags: u32) !scoped.Prepared(Impl) {
        return scoped.prepare(Impl, a, &self.borrow, .{ .flags = prepare_flags, .scope = scope, .index = self.view(owner), .report = report, .omit_roles = omit, .topology = topology });
    }
    pub fn release(self: *Revision) void {
        self.oracle.close();
        a.free(self.bytes);
        self.delta.deinit(a);
        self.borrow.end();
        self.snapshot.releaseLocked();
    }
};

/// Every product root of the revision, in saved order.
fn productIds(borrow: *const pin.Borrow) ![]u64 {
    const product = borrow.schema().entityIndex("IFCPRODUCT").?;
    var ids: std.ArrayList(u64) = .empty;
    errdefer ids.deinit(a);
    var rows = borrow.rowsOfType(product, true);
    while (try rows.next()) |row| try ids.append(a, row.id);
    return ids.toOwnedSlice(a);
}

/// Topology modes runnable here. The native window needs every pinned body
/// within 4 GiB of the base source; when the allocator placed them further
/// apart the mode refuses with AddressWindow and the wasm32 suite covers it.
pub const modes: []const scoped.TopologyMode = if (@import("../parser/ifc_file.zig").live_hook) &.{ .hook, .window } else &.{.window};
pub var window_runs: usize = 0;
pub var window_refusals: usize = 0;

/// Full, closure-selected and full-projection-selected output, each against
/// the oracle: whole scene, each product alone and all products selected,
/// in every topology mode. Selected output also equals the matching product
/// slice of a full preparation of the same revision.
pub fn expectRevisionMatches(owner: *Owner) !void {
    var revision = try Revision.acquire(owner);
    defer revision.release();
    for (modes) |mode| {
        expectRevisionMatchesIn(owner, &revision, mode) catch |err| {
            if (err == error.AddressWindow and mode == .window and @import("../parser/ifc_file.zig").live_hook) {
                window_refusals += 1;
                continue;
            }
            std.debug.print("topology mode {s}\n", .{@tagName(mode)});
            return err;
        };
        if (mode == .window) window_runs += 1;
    }
}

fn expectRevisionMatchesIn(owner: *Owner, revision: *Revision, mode: scoped.TopologyMode) !void {
    {
        var records_live: [64]diagnostics.Record = undefined;
        var records_oracle: [64]diagnostics.Record = undefined;
        var live_report: diagnostics.Report = .{ .records = &records_live };
        var oracle_report: diagnostics.Report = .{ .records = &records_oracle };
        var expected = try revision.oracle.render(null, &oracle_report);
        defer expected.render_storage.deinit(a);
        var live = try revision.prepareWith(owner, .full, &live_report, 0, mode, flags);
        defer live.result.render_storage.deinit(a);
        try expectSameRender(&expected, &live.result);
        try expectSameDetails(&oracle_report, &live_report);
    }
    const ids = try productIds(&revision.borrow);
    defer a.free(ids);
    // Selected output equals the product's slice of a full preparation, in a
    // fixed frame (no rebase to the selection's bounds).
    var whole = try revision.prepareWith(owner, .full, null, 0, mode, slice_flags);
    defer whole.result.render_storage.deinit(a);
    for (0..ids.len + 1) |i| {
        const selection = if (i == ids.len) ids else ids[i..][0..1];
        var records_live: [64]diagnostics.Record = undefined;
        var records_oracle: [64]diagnostics.Record = undefined;
        var live_report: diagnostics.Report = .{ .records = &records_live };
        var oracle_report: diagnostics.Report = .{ .records = &records_oracle };
        var expected = try revision.oracle.render(selection, &oracle_report);
        defer expected.render_storage.deinit(a);
        var live = try revision.prepareWith(owner, .{ .selected = selection }, &live_report, 0, mode, flags);
        defer live.result.render_storage.deinit(a);
        expectSameRender(&expected, &live.result) catch |err| {
            std.debug.print("selected {any} differs from save/reopen\n", .{selection});
            return err;
        };
        try expectSameDetails(&oracle_report, &live_report);
        try t.expectEqual(@as(u64, 0), live.stats.out_of_profile);
        try t.expectEqual(@as(u64, 0), live.stats.undeclared_by_type);
        var reference = try revision.prepareWith(owner, .{ .selected_full = selection }, null, 0, mode, flags);
        defer reference.result.render_storage.deinit(a);
        try expectSameRender(&expected, &reference.result);
        // Matched admission: the slice must be byte-identical. A scene
        // patcher routes an admission mismatch to a full refresh instead.
        try t.expect(live.stats.admission.compatible(whole.stats.admission));
        if (i < ids.len) {
            var part = try revision.prepareWith(owner, .{ .selected = selection }, null, 0, mode, slice_flags);
            defer part.result.render_storage.deinit(a);
            expectProductSlice(&whole.result, &part.result, selection[0]) catch |err| {
                std.debug.print("selected #{d} differs from its full-prepare slice\n", .{selection[0]});
                return err;
            };
        }
    }
}

/// Render flags in a fixed frame: no rebase to the prepared scope's bounds.
pub const slice_flags = flags & ~prepared.prepare_flag_coordinate_to_origin;

const InstanceView = struct { geometry: u32, material: u32, matrix: []const f32, flags: u8 };

fn instancesOf(result: *const Result, product: u64, out: *std.ArrayList(InstanceView)) !void {
    const s = result.render_storage;
    for (s.instance_entity_indices, 0..) |entity, i| {
        if (s.entity_express_ids[entity] != product) continue;
        try out.append(a, .{ .geometry = s.instance_geometry_indices[i], .material = s.instance_material_indices[i], .matrix = s.instance_matrices[i * 16 ..][0..16], .flags = s.instance_flags[i] });
    }
}

fn expectSameGeometry(left: *const Result, lg: u32, right: *const Result, rg: u32) !void {
    const l = left.render_storage;
    const r = right.render_storage;
    const stride: usize = left.render.vertex_stride;
    try t.expectEqual(l.geometry_vertex_counts[lg], r.geometry_vertex_counts[rg]);
    try t.expectEqual(l.geometry_index_counts[lg], r.geometry_index_counts[rg]);
    try t.expectEqual(l.geometry_representation_item_ids[lg], r.geometry_representation_item_ids[rg]);
    if (l.geometry_bounds.len != 0) try t.expectEqualSlices(u8, std.mem.sliceAsBytes(l.geometry_bounds[lg * 6 ..][0..6]), std.mem.sliceAsBytes(r.geometry_bounds[rg * 6 ..][0..6]));
    const lv = l.vertex_chunks.chunks[l.geometry_vertex_chunk_indices[lg]][@as(usize, l.geometry_vertex_offsets[lg]) * stride ..][0 .. @as(usize, l.geometry_vertex_counts[lg]) * stride];
    const rv = r.vertex_chunks.chunks[r.geometry_vertex_chunk_indices[rg]][@as(usize, r.geometry_vertex_offsets[rg]) * stride ..][0 .. @as(usize, r.geometry_vertex_counts[rg]) * stride];
    try t.expectEqualSlices(u8, std.mem.sliceAsBytes(lv), std.mem.sliceAsBytes(rv));
    const li = l.index_chunks.chunks[l.geometry_index_chunk_indices[lg]][l.geometry_index_offsets[lg]..][0..l.geometry_index_counts[lg]];
    const ri = r.index_chunks.chunks[r.geometry_index_chunk_indices[rg]][r.geometry_index_offsets[rg]..][0..r.geometry_index_counts[rg]];
    // Indices address the vertex chunk; compare them relative to the geometry.
    for (li, ri) |x, y| try t.expectEqual(x - l.geometry_vertex_offsets[lg], y - r.geometry_vertex_offsets[rg]);
}

fn materialName(result: *const Result, m: u32) []const u8 {
    const s = result.render_storage;
    if (s.material_name_offsets.len == 0) return "";
    return s.material_name_data[s.material_name_offsets[m]..s.material_name_offsets[m + 1]];
}

/// Every instance of `product` in `part`, in order, equals the matching
/// instance of the full `whole`: matrix, flags, material and geometry bytes.
pub fn expectProductSlice(whole: *const Result, part: *const Result, product: u64) !void {
    var expected: std.ArrayList(InstanceView) = .empty;
    defer expected.deinit(a);
    var actual: std.ArrayList(InstanceView) = .empty;
    defer actual.deinit(a);
    try instancesOf(whole, product, &expected);
    try instancesOf(part, product, &actual);
    try t.expectEqual(expected.items.len, actual.items.len);
    try t.expectEqual(whole.render.vertex_stride, part.render.vertex_stride);
    for (expected.items, actual.items) |e, g| {
        try t.expectEqualSlices(u8, std.mem.sliceAsBytes(e.matrix), std.mem.sliceAsBytes(g.matrix));
        try t.expectEqual(e.flags, g.flags);
        try t.expectEqualSlices(u8, std.mem.sliceAsBytes(whole.render_storage.material_rgba[e.material * 4 ..][0..4]), std.mem.sliceAsBytes(part.render_storage.material_rgba[g.material * 4 ..][0..4]));
        try t.expectEqualStrings(materialName(whole, e.material), materialName(part, g.material));
        try expectSameGeometry(whole, e.geometry, part, g.geometry);
    }
}

pub const base_rows = @import("scoped_geometry_fixture.zig").base_rows;

fn print(buffer: []u8, comptime format: []const u8, args: anytype) ![]const u8 {
    return std.fmt.bufPrint(buffer, format, args);
}

test "shared map keeps occurrence styles and type materials in selected renders" {
    var owner = try Owner.open(document("IFC4", &base_rows));
    defer owner.deinit();
    const model = owner.model;
    try model.overlay.begin();
    try model.replace(44, "#44=IFCSTYLEDITEM(#82,(#42),$);");
    try model.replace(57, "#57=IFCRELASSOCIATESMATERIAL('1O2Fr$t4X7Zf8NOew3FLOJ',$,$,$,(#93,#99),#50);");
    _ = try model.overlay.commit(model.base());

    var revision = try Revision.acquire(&owner);
    defer revision.release();
    const selected = &[_]u64{ 93, 97 };
    var expected = try revision.oracle.render(selected, null);
    defer expected.render_storage.deinit(a);
    var live = try revision.prepare(&owner, .{ .selected = selected }, null, 0);
    defer live.result.render_storage.deinit(a);
    try expectSameRender(&expected, &live.result);
    for (selected, [_][]const u8{ "Green", "Concrete" }) |product, name| {
        var instances: std.ArrayList(InstanceView) = .empty;
        defer instances.deinit(a);
        try instancesOf(&live.result, product, &instances);
        try t.expectEqual(@as(usize, 1), instances.items.len);
        try t.expectEqualStrings(name, materialName(&live.result, instances.items[0].material));
    }
}

test "selected part includes its aggregate parent's opening" {
    const rows = @import("scoped_geometry_fixture.zig").aggregate_rows;
    var owner = try Owner.open(document("IFC4", &rows));
    defer owner.deinit();
    var revision = try Revision.acquire(&owner);
    defer revision.release();
    const selected = &[_]u64{301};
    var expected = try revision.oracle.render(selected, null);
    defer expected.render_storage.deinit(a);
    try t.expect(expected.render.geometry_count == 1);
    try t.expect(expected.render_storage.geometry_index_counts[0] > 36);
    var live = try revision.prepare(&owner, .{ .selected = selected }, null, 0);
    defer live.result.render_storage.deinit(a);
    try expectSameRender(&expected, &live.result);
}

test "an edited revision leaves out what needs a record that is still unreadable" {
    const body = @embedFile("../testing/unreadable-values.ifc.txt");
    const everything: []const u64 = &.{ 90, 91, 92, 93, 94, 95 };
    var whole = try Owner.open(body);
    defer whole.deinit();
    for ([_]struct { []const u8, []const u8, []const u64, u64, []const u8 }{
        .{ "(30.,0.,0.)", "(nan,0.,0.)", &.{ 90, 91, 92, 95 }, 20, "#20=IFCCARTESIANPOINT((30.,0.,0.));" },
        .{ "(2.,2.,0.)", "(2.,2.x,0.)", &.{ 91, 92, 93, 94, 95 }, 102, "#102=IFCCARTESIANPOINT((2.,2.,0.));" },
        .{ "3.25", "3.3.3", &.{ 90, 91, 92, 93, 94 }, 32, "#32=IFCEXTRUDEDAREASOLID(#36,$,#38,3.25);" },
    }) |case| {
        const from, const to, const readable, const damaged, const repair = case;
        const at = std.mem.indexOf(u8, body, from).?;
        const bytes = try std.mem.concat(a, u8, &.{ body[0..at], to, body[at + from.len ..] });
        defer a.free(bytes);
        var owner = try Owner.open(bytes);
        defer owner.deinit();
        const o = &owner.model.overlay;
        // An edit elsewhere, then one that repairs the record.
        for ([_][]const u64{ readable, everything }, 0..) |kept, step| {
            try o.begin();
            if (step == 0) {
                try owner.model.replace(41, "#41=IFCCOLOURRGB($,0.5,0.5,0.5);");
            } else try owner.model.replace(damaged, repair);
            _ = try o.commit(owner.model.base());
            for (modes) |mode| for ([_]bool{ false, true }) |selected| {
                var expected = try prepareOwner(&whole, .{ .selected = kept }, mode, null);
                defer expected.result.render_storage.deinit(a);
                const scope: scoped.Scope = if (selected) .{ .selected = everything } else .full;
                var records: [16]diagnostics.Record = undefined;
                var report: diagnostics.Report = .{ .records = &records };
                var actual = try prepareOwner(&owner, scope, mode, &report);
                defer actual.result.render_storage.deinit(a);
                try expectSameRender(&expected.result, &actual.result);
                try t.expectEqual(@as(u64, everything.len - kept.len), actual.result.products.left_out);
                for (report.details()) |record| try t.expectEqual(damaged, record.sub_id);
                var strict: diagnostics.Report = .{ .mode = .strict };
                if (step == 0) {
                    try t.expectError(error.MalformedToken, prepareOwner(&owner, scope, mode, &strict));
                } else {
                    var result = try prepareOwner(&owner, scope, mode, &strict);
                    result.result.render_storage.deinit(a);
                }
            };
        }
    }
}

test "deleting an unreadable record brings back what it kept out" {
    const body = @embedFile("../testing/unreadable-values.ifc.txt");
    const Edit = struct { id: u64, text: []const u8 };
    for ([_]struct { from: []const u8, to: []const u8, damaged: u64, left_out: u64, unlink: ?Edit = null }{
        .{ .from = "(30.,0.,0.)", .to = "(nan,0.,0.)", .damaged = 20, .left_out = 2, .unlink = .{ .id = 21, .text = "#21=IFCAXIS2PLACEMENT3D(#1,$,$);" } },
        .{ .from = "'cuts'", .to = "'cuts' 7", .damaged = 97, .left_out = 1 },
        // Any of the six walls may be the one that is cut.
        .{ .from = "$,#95,#96)", .to = "$,#95 1,#96)", .damaged = 97, .left_out = 6 },
    }) |case| {
        const at = std.mem.indexOf(u8, body, case.from).?;
        const bytes = try std.mem.concat(a, u8, &.{ body[0..at], case.to, body[at + case.from.len ..] });
        defer a.free(bytes);
        var whole = try Owner.open(body);
        defer whole.deinit();
        var owner = try Owner.open(bytes);
        defer owner.deinit();
        for (modes) |mode| {
            var before = try prepareOwner(&owner, .full, mode, null);
            defer before.result.render_storage.deinit(a);
            try t.expectEqual(case.left_out, before.result.products.left_out);
        }
        for ([_]*Owner{ &whole, &owner }) |edited| {
            const o = &edited.model.overlay;
            try o.begin();
            if (case.unlink) |change| try edited.model.replace(change.id, change.text);
            try o.delete(edited.model.base(), edited.model.rowOf(case.damaged));
            _ = try o.commit(edited.model.base());
        }
        for (modes) |mode| {
            var expected = try prepareOwner(&whole, .full, mode, null);
            defer expected.result.render_storage.deinit(a);
            var strict: diagnostics.Report = .{ .mode = .strict };
            var actual = try prepareOwner(&owner, .full, mode, &strict);
            defer actual.result.render_storage.deinit(a);
            try expectSameRender(&expected.result, &actual.result);
            try t.expectEqual(@as(u64, 0), actual.result.products.left_out);
        }
    }
}

fn prepareOwner(owner: *Owner, scope: scoped.Scope, mode: scoped.TopologyMode, report: ?*diagnostics.Report) !scoped.Prepared(Impl) {
    const snapshot = try owner.model.acquire();
    defer snapshot.releaseLocked();
    var borrow = try pin.Borrow.begin(snapshot);
    defer borrow.end();
    var delta = try roles.Delta.build(a, &borrow, &owner.base);
    defer delta.deinit(a);
    return scoped.prepare(Impl, a, &borrow, .{ .flags = flags, .scope = scope, .index = .{ .base = &owner.base, .delta = &delta, .borrow = &borrow }, .topology = mode, .report = report });
}

test "selected and full preparation of edited revisions equal save/reopen" {
    var owner = try Owner.open(document("IFC4", &base_rows));
    defer owner.deinit();
    const model = owner.model;
    const o = &model.overlay;
    // Revision zero: no overlay changes.
    try expectRevisionMatches(&owner);

    // A Name edit elsewhere leaves geometry unchanged.
    try o.begin();
    try model.replace(23, "#23=IFCWALL('2O2Fr$t4X7Zf8NOew3FLOH',$,'Renamed',$,$,#22,#13,$,$);");
    _ = try o.commit(model.base());
    try expectRevisionMatches(&owner);

    // Replace a placement point reached through an unchanged wall.
    try o.begin();
    try model.replace(30, "#30=IFCCARTESIANPOINT((5000.,0.,0.));");
    _ = try o.commit(model.base());
    try expectRevisionMatches(&owner);

    // Replace dense topology behind a shared map, a style colour, and
    // reroute the opening to the other wall.
    try o.begin();
    try model.replace(72, "#72=IFCCARTESIANPOINT((700.,700.,0.));");
    try model.replace(40, "#40=IFCCOLOURRGB('Red',0.9,0.1,0.1);");
    try model.replace(66, "#66=IFCRELVOIDSELEMENT('3O2Fr$t4X7Zf8NOew3FLOL',$,$,$,#33,#65);");
    _ = try o.commit(model.base());
    try expectRevisionMatches(&owner);

    // Delete a product and recreate it under a new ID, append a styled mesh.
    try o.begin();
    try o.delete(model.base(), model.rowOf(97));
    try model.replace(100, "#100=IFCRELDEFINESBYTYPE('0O2Fr$t4X7Zf8NOew3FLOQ',$,$,$,(#98),#99);");
    const first = try o.reserveIds(model.base(), 6);
    var text: [256]u8 = undefined;
    _ = try o.create(model.base(), try print(&text, "#{d}=IFCCOLUMN('0O2Fr$t4X7Zf8NOew3FLOS',$,'Column B2',$,$,#96,#87,$,$);", .{first}));
    _ = try o.create(model.base(), try print(&text, "#{d}=IFCCARTESIANPOINTLIST3D(((0.,0.,0.),(300.,0.,0.),(0.,300.,0.)));", .{first + 1}));
    _ = try o.create(model.base(), try print(&text, "#{d}=IFCTRIANGULATEDFACESET(#{d},$,.F.,((1,2,3)),$);", .{ first + 2, first + 1 }));
    _ = try o.create(model.base(), try print(&text, "#{d}=IFCSHAPEREPRESENTATION(#8,'Body','Tessellation',(#{d}));", .{ first + 3, first + 2 }));
    _ = try o.create(model.base(), try print(&text, "#{d}=IFCPRODUCTDEFINITIONSHAPE($,$,(#{d}));", .{ first + 4, first + 3 }));
    _ = try o.create(model.base(), try print(&text, "#{d}=IFCSTYLEDITEM(#{d},(#42),$);", .{ first + 5, first + 2 }));
    try model.replace(117, try print(&text, "#117=IFCBUILDINGELEMENTPROXY('0O2Fr$t4X7Zf8NOew3FLOR',$,'Mesh',$,$,#116,#{d},$,$);", .{first + 4}));
    _ = try o.commit(model.base());
    try expectRevisionMatches(&owner);

    // Undo back to revision zero and redo: whole-scene parity both ways.
    while (o.undo()) |_| {} else |_| {}
    try expectRevisionMatches(&owner);
    while (o.redo()) |_| {} else |_| {}
    try expectRevisionMatches(&owner);
}

test "full live projection omits non-geometric records and matches oracle (#299)" {
    var base_owner = try Owner.open(document("IFC4", &base_rows));
    defer base_owner.deinit();
    var base_rev = try Revision.acquire(&base_owner);
    defer base_rev.release();
    var base_full = try base_rev.prepare(&base_owner, .full, null, 0);
    defer base_full.result.render_storage.deinit(a);

    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    const w = &out.writer;
    try w.writeAll("ISO-10303-21;HEADER;FILE_DESCRIPTION((''),'2;1');FILE_NAME('t.ifc','2026',(''),(''),'','','');FILE_SCHEMA(('IFC4'));ENDSEC;DATA;\n");
    for (base_rows) |row| {
        try w.writeAll(row);
        try w.writeByte('\n');
    }
    for (0..500) |i| {
        const prop_id = 1000 + i * 3;
        const load_id = prop_id + 1;
        const act_id = prop_id + 2;
        try w.print(
            "#{d}=IFCPROPERTYSINGLEVALUE('P{d}',$,IFCLABEL('V{d}'),$);\n" ++
                "#{d}=IFCSTRUCTURALLOADSINGLEFORCE($,{d}.,0.,-10.,$,$,$);\n" ++
                "#{d}=IFCSTRUCTURALPOINTACTION('0000000000000000000001',$,'Act',$,$,#22,$,#{d},.GLOBAL_COORDS.,.F.);\n",
            .{ prop_id, i, i, load_id, i, act_id, load_id },
        );
    }
    try w.writeAll("ENDSEC;END-ISO-10303-21;\n");

    var bloated_owner = try Owner.open(out.written());
    defer bloated_owner.deinit();
    var bloated_rev = try Revision.acquire(&bloated_owner);
    defer bloated_rev.release();
    var bloated_full = try bloated_rev.prepare(&bloated_owner, .full, null, 0);
    defer bloated_full.result.render_storage.deinit(a);

    // Same projected row count and byte-identical render output as the clean baseline.
    try t.expectEqual(base_full.stats.projected_rows, bloated_full.stats.projected_rows);
    try expectRevisionMatches(&bloated_owner);
}

test "edited, appended, deleted and restored omitted rows stay visible in window mode (#299)" {
    const rows = base_rows ++ [_][]const u8{
        "#500=IFCPROPERTYSINGLEVALUE('Initial',$,IFCLABEL('A'),$);",
        "#501=IFCSTRUCTURALLOADSINGLEFORCE('F',0.,0.,-10.,$,$,$);",
        "#502=IFCSTRUCTURALPOINTACTION('0000000000000000000502',$,'Act',$,$,#22,#13,#501,.GLOBAL_COORDS.,.F.);",
    };
    var owner = try Owner.open(document("IFC4", &rows));
    defer owner.deinit();
    const model = owner.model;
    const o = &model.overlay;

    const expectByIdParity = struct {
        fn run(own: *Owner, check_ids: []const u64) !void {
            var rev = try Revision.acquire(own);
            defer rev.release();
            for (modes) |mode| {
                var stats: scoped.Stats = .{};
                var proj: scoped.Projection = undefined;
                proj.init(a, &rev.borrow, .{ .scope = .full, .topology = mode }, &stats) catch |err| {
                    if (mode == .window and err == error.AddressWindow) continue;
                    return err;
                };
                defer proj.deinit();
                const prev = proj.bind();
                defer proj.unbind(prev);
                for (check_ids) |id| {
                    const expected = rev.oracle.file.byId(id);
                    const actual = proj.file.byId(id);
                    if (expected) |exp| {
                        const got = actual orelse return error.TestUnexpectedResult;
                        try t.expectEqualStrings(exp.type_name, got.type_name);
                        try t.expectEqual(rev.oracle.file.productPlacementAttr(exp), proj.file.productPlacementAttr(got));
                    } else {
                        try t.expect(actual == null);
                    }
                }
            }
        }
    }.run;

    // 1. Edit structural activity representation #13 -> $ (transitions semantic -> omitted).
    try o.begin();
    try model.replace(502, "#502=IFCSTRUCTURALPOINTACTION('0000000000000000000502',$,'Act',$,$,#22,$,#501,.GLOBAL_COORDS.,.F.);");
    _ = try o.commit(model.base());
    try expectByIdParity(&owner, &.{ 500, 501, 502 });
    try expectRevisionMatches(&owner);

    // 2. Delete omitted structural activity and property, then undo-of-delete and redo.
    try o.begin();
    try o.delete(model.base(), model.rowOf(500));
    try o.delete(model.base(), model.rowOf(502));
    _ = try o.commit(model.base());
    try expectByIdParity(&owner, &.{ 500, 501, 502 });

    _ = try o.undo();
    try expectByIdParity(&owner, &.{ 500, 501, 502 });

    _ = try o.redo();
    try expectByIdParity(&owner, &.{ 500, 501, 502 });

    _ = try o.undo();
    try expectByIdParity(&owner, &.{ 500, 501, 502 });

    // 3. Edit base omitted property and append a new omitted property, then point wall bodies at each.
    try o.begin();
    try model.replace(500, "#500=IFCPROPERTYSINGLEVALUE('Edited',$,IFCLABEL('B'),$);");
    const created = try o.reserveIds(model.base(), 3);
    const appended_prop = created;
    const rep2 = created + 1;
    const shape2 = created + 2;
    var buf: [160]u8 = undefined;
    _ = try o.create(model.base(), try print(&buf, "#{d}=IFCPROPERTYSINGLEVALUE('Appended',$,IFCLABEL('C'),$);", .{appended_prop}));
    _ = try o.create(model.base(), try print(&buf, "#{d}=IFCSHAPEREPRESENTATION(#8,'Body','SweptSolid',(#{d}));", .{ rep2, appended_prop }));
    _ = try o.create(model.base(), try print(&buf, "#{d}=IFCPRODUCTDEFINITIONSHAPE($,$,(#{d}));", .{ shape2, rep2 }));
    try model.replace(12, "#12=IFCSHAPEREPRESENTATION(#8,'Body','SweptSolid',(#500));");
    try model.replace(33, try print(&buf, "#33=IFCWALL('2O2Fr$t4X7Zf8NOew3FLOI',$,'Wall B',$,$,#32,#{d},$,$);", .{shape2}));
    _ = try o.commit(model.base());
    try expectByIdParity(&owner, &.{ 500, 501, 502, appended_prop });

    // Malformed bodies referencing edited & appended omitted properties report unsupported_item (not missing_reference)
    // identically across save/reopen oracle, native hook, and window mode.
    var rev = try Revision.acquire(&owner);
    defer rev.release();
    var oracle_records: [8]diagnostics.Record = undefined;
    var oracle_report: diagnostics.Report = .{ .records = &oracle_records };
    var oracle_res = try rev.oracle.render(&.{ 23, 33 }, &oracle_report);
    defer oracle_res.render_storage.deinit(a);
    try t.expectEqual(@as(usize, 2), oracle_report.stored_count);
    for (oracle_report.details()) |rec| {
        try t.expectEqual(diagnostics.Reason.unsupported_item, rec.reason);
    }

    for (modes) |mode| {
        var records: [8]diagnostics.Record = undefined;
        var report: diagnostics.Report = .{ .records = &records };
        var res = rev.prepareWith(&owner, .{ .selected_full = &.{ 23, 33 } }, &report, 0, mode, flags) catch |err| {
            if (mode == .window and err == error.AddressWindow) continue;
            return err;
        };
        defer res.result.render_storage.deinit(a);
        try expectSameDetails(&oracle_report, &report);
    }
}

test "window mode adds leading_row to untouched base row after deleted slot (#299)" {
    // Downward bump allocator places patched overlay bodies at strictly lower
    // addresses than the base store, deterministically forcing leading_row > 0.
    const ReverseBump = struct {
        buf: []u8,
        cursor: usize,

        fn allocator(self: *@This()) std.mem.Allocator {
            return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
        }
        fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, _: usize) ?[*]u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            const base_addr = @intFromPtr(self.buf.ptr);
            const cur_addr = base_addr + self.cursor;
            if (cur_addr < len) return null;
            const raw_addr = cur_addr - len;
            const aligned_addr = raw_addr & ~(alignment.toByteUnits() - 1);
            if (aligned_addr < base_addr) return null;
            self.cursor = aligned_addr - base_addr;
            return @ptrFromInt(aligned_addr);
        }
        fn resize(_: *anyopaque, _: []u8, _: std.mem.Alignment, _: usize, _: usize) bool {
            return false;
        }
        fn remap(_: *anyopaque, _: []u8, _: std.mem.Alignment, _: usize, _: usize) ?[*]u8 {
            return null;
        }
        fn free(_: *anyopaque, _: []u8, _: std.mem.Alignment, _: usize) void {}
    };

    const backing = try a.alloc(u8, 512 * 1024);
    defer a.free(backing);
    var bump: ReverseBump = .{ .buf = backing, .cursor = backing.len };
    const rev_alloc = bump.allocator();

    const rows = [_][]const u8{
        "#10=IFCCARTESIANPOINT((0.,0.,0.));",
        "#11=IFCDIRECTION((0.,0.,1.));",
        "#12=IFCDIRECTION((1.,0.,0.));",
        "#13=IFCAXIS2PLACEMENT3D(#10,#11,#12);",
        "#14=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);",
        "#15=IFCUNITASSIGNMENT((#14));",
        "#16=IFCPROJECT('0YvctVUKr0kugbFTf53O9L',$,'P',$,$,$,$,$,#15);",
        "#20=IFCCARTESIANPOINT((10.,20.,30.));",
        "#21=IFCAXIS2PLACEMENT3D(#20,#11,#12);",
        "#22=IFCLOCALPLACEMENT($,#21);",
        "#501=IFCSTRUCTURALLOADSINGLEFORCE('F',0.,0.,-10.,$,$,$);",
        "#1=IFCPROPERTYSINGLEVALUE('Prop1',$,IFCLABEL('One'),$);",
        "#2=IFCPROPERTYSINGLEVALUE('Prop2',$,IFCLABEL('Two'),$);",
        "#3=IFCSTRUCTURALPOINTACTION('0000000000000000000003',$,'Act',$,$,#22,$,#501,.GLOBAL_COORDS.,.F.);",
    };

    const model = try pin_test.Model.open(rev_alloc, document("IFC4", &rows), 77);
    const o = &model.overlay;
    try o.begin();
    try model.replace(1, "#1=IFCPROPERTYSINGLEVALUE('Prop1Edited',$,IFCLABEL('Updated'),$);");
    try o.delete(model.base(), model.rowOf(2));
    _ = try o.commit(model.base());

    const snapshot = try model.acquire();
    defer snapshot.releaseLocked();
    var borrow = try pin.Borrow.begin(snapshot);
    defer borrow.end();
    const saved = try pin_test.saveSnapshot(a, snapshot);
    defer a.free(saved);
    const oracle = try Oracle.open(saved);
    defer oracle.close();

    const analytic = @import("../analytic/queries.zig");
    var oracle_ctx = try analytic.Context.initFile(a, &oracle.file);
    defer oracle_ctx.deinit();
    var oracle_batch = try oracle_ctx.query(a, &.{ 1, 2, 3 }, .{});
    defer oracle_batch.deinit();
    const oracle_json = try oracle_batch.json(a);
    defer a.free(oracle_json);

    var saw_window_leading = false;
    for (modes) |mode| {
        var stats: scoped.Stats = .{};
        var proj: scoped.Projection = undefined;
        try proj.init(a, &borrow, .{ .scope = .full, .topology = mode }, &stats);
        defer proj.deinit();
        if (mode == .window) {
            try t.expect(proj.window != null);
            try t.expect(proj.window.?.leading_row > 0);
            saw_window_leading = true;
        }
        const prev = proj.bind();
        defer proj.unbind(prev);

        for ([_]u64{ 1, 2, 3 }) |id| {
            const exp = oracle.file.byId(id);
            const got = proj.file.byId(id);
            if (exp) |e| {
                const g = got orelse return error.TestUnexpectedResult;
                try t.expectEqualStrings(e.type_name, g.type_name);
                try t.expectEqualStrings(std.mem.trimEnd(u8, e.source, " \t\r\n"), std.mem.trimEnd(u8, g.source, " \t\r\n"));
                try t.expectEqual(oracle.file.productPlacementAttr(e), proj.file.productPlacementAttr(g));
            } else {
                try t.expect(got == null);
            }
        }
        try t.expectEqual(@import("../parser/ifc_file.zig").ProductPlacementAttr{ .ref_ = 22 }, proj.file.productPlacementAttr(proj.file.byId(3).?));

        var ctx = try analytic.Context.initFile(a, &proj.file);
        defer ctx.deinit();
        var batch = try ctx.query(a, &.{ 1, 2, 3 }, .{});
        defer batch.deinit();
        const got_json = try batch.json(a);
        defer a.free(got_json);
        try t.expectEqualStrings(oracle_json, got_json);
        try t.expectEqualSlices(f64, &.{ 10, 20, 30 }, &batch.products[2].records[0].frame.?.origin);
    }
    try t.expect(saw_window_leading);
}
