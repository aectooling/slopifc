const std = @import("std");
const t = std.testing;
const ctx = @import("authoring_context.zig");
const remap = @import("bim_type_shape.zig").remap;
const Model = @import("pin_test.zig").Model;
const Oracle = @import("scoped_geometry_test.zig").Oracle;
const document = @import("../testing/step_fixture.zig").document;
const rows = @import("scoped_geometry_fixture.zig").base_rows[0..13].* ++ [_][]const u8{
    "#20=IFCCARTESIANPOINT((1000.,0.,0.));",
    "#21=IFCAXIS2PLACEMENT3D(#20,#2,#3);",
    "#22=IFCLOCALPLACEMENT($,#21);",
    "#23=IFCLOCALPLACEMENT(#22,#21);",
    "#24=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,800.,600.);",
    "#25=IFCEXTRUDEDAREASOLID(#24,#4,#2,3000.);",
    "#26=IFCSHAPEREPRESENTATION(#8,'Body','SweptSolid',(#25));",
    "#30=IFCREPRESENTATIONMAP(#4,#12);",
    "#31=IFCREPRESENTATIONMAP(#4,#26);",
    "#32=IFCCARTESIANTRANSFORMATIONOPERATOR3D($,$,#20,1.5,$);",
    "#33=IFCMAPPEDITEM(#30,#32);",
    "#34=IFCSHAPEREPRESENTATION(#8,'Body','MappedRepresentation',(#33));",
    "#35=IFCPRODUCTDEFINITIONSHAPE('Door shape',$,(#34));",
    "#40=IFCDOOR('2O2Fr$t4X7Zf8NOew3FLOH',$,'A',$,$,#22,#35,$,$,$,$,$,$);",
    "#41=IFCDOOR('2O2Fr$t4X7Zf8NOew3FLOI',$,'B',$,$,#23,#35,$,$,$,$,$,$);",
    "#42=IFCDOOR('2O2Fr$t4X7Zf8NOew3FLOJ',$,'C',$,$,#23,$,$,$,$,$,$,$);",
    "#43=IFCDOOR('2O2Fr$t4X7Zf8NOew3FLOK',$,'D',$,$,$,$,$,$,$,$,$,$);",
    "#50=IFCDOORTYPE('0O2Fr$t4X7Zf8NOew3FLOP',$,'Narrow',$,$,$,(#30),$,$,.DOOR.,.NOTDEFINED.,.F.,$);",
    "#51=IFCDOORTYPE('0O2Fr$t4X7Zf8NOew3FLOQ',$,'Wide',$,$,$,(#31),$,$,.DOOR.,.NOTDEFINED.,.F.,$);",
    "#52=IFCDOORTYPE('0O2Fr$t4X7Zf8NOew3FLOR',$,'Plain',$,$,$,$,$,$,.DOOR.,.NOTDEFINED.,.F.,$);",
    "#53=IFCDOORTYPE('0O2Fr$t4X7Zf8NOew3FLOS',$,'Ambiguous',$,$,$,(#30,#31),$,$,.DOOR.,.NOTDEFINED.,.F.,$);",
    "#54=IFCRELDEFINESBYTYPE('0O2Fr$t4X7Zf8NOew3FLOT',$,$,$,(#40,#41),#50);",
};
const bytes = document("IFC4", &rows);

fn expectDoors(model: *Model, ratio: f32) !void {
    const saved = try model.save();
    defer t.allocator.free(saved);
    const oracle = try Oracle.open(saved);
    defer oracle.close();
    var result = try oracle.render(&.{ 40, 41 }, null);
    defer result.render_storage.deinit(t.allocator);
    const s = result.render_storage;
    var widths = [_]f32{ 0, 0 };
    try t.expectEqual(2, s.instance_entity_indices.len);
    for (s.instance_entity_indices, s.instance_geometry_indices) |entity, geometry| {
        const id = s.entity_express_ids[entity];
        try t.expect(id == 40 or id == 41);
        const bounds = s.geometry_bounds[geometry * 6 ..][0..6];
        widths[@intCast(id - 40)] = bounds[3] - bounds[0];
    }
    try t.expect(widths[1] > 0);
    try t.expectApproxEqAbs(ratio, widths[0] / widths[1], 0.0001);
}

fn mapped(g: *const ctx.Graph, id: u64) !u64 {
    const rep = (try g.refs(try g.link(id, 6), 2))[0];
    return (try g.refs(rep, 3))[0];
}

test "SetType renders a wider mapped door, preserves shared sibling and placements, and undoes" {
    const model = try Model.open(t.allocator, bytes, 1);
    defer model.deinit();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const g: ctx.Graph = .{ .o = &model.overlay, .base = model.base(), .a = arena.allocator() };
    try expectDoors(model, 1);
    try model.overlay.begin();
    const result = try @import("bim_assign.zig").setType(&g, .{ .ids = &.{40}, .type_id = 51, .random_bytes = "0123456789abcdef" });
    try t.expectEqualSlices(u64, &.{40}, result.ids);
    _ = try model.overlay.commit(g.base);
    try expectDoors(model, 2);
    try t.expectEqual(51, try g.parent(40, "IFCRELDEFINESBYTYPE", 4, 5));
    try t.expectEqual(50, try g.parent(41, "IFCRELDEFINESBYTYPE", 4, 5));
    try t.expectEqual(31, try g.link(try mapped(&g, 40), 0));
    try t.expectEqual(22, try g.link(40, 5));
    try t.expectEqual(23, try g.link(41, 5));
    try t.expectEqual(22, try g.link(23, 0));
    try t.expectEqual(35, try g.link(41, 6));
    try t.expectEqual(30, try g.link(try mapped(&g, 41), 0));
    try t.expectEqual(32, try g.link(try mapped(&g, 40), 1));
    _ = try model.overlay.undo();
    try expectDoors(model, 1);
    try t.expectEqual(50, try g.parent(40, "IFCRELDEFINESBYTYPE", 4, 5));
    try t.expectEqual(35, try g.link(40, 6));
}

test "SetType creates missing geometry, clears obsolete maps and respects local bodies" {
    const model = try Model.open(t.allocator, bytes, 1);
    defer model.deinit();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const g: ctx.Graph = .{ .o = &model.overlay, .base = model.base(), .a = arena.allocator() };
    try model.overlay.begin();
    try remap(&g, 42, null, 51);
    _ = try model.overlay.commit(g.base);
    const item = try mapped(&g, 42);
    try t.expectEqual(31, try g.link(item, 0));
    try t.expect(g.is(try g.link(item, 1), "IFCCARTESIANTRANSFORMATIONOPERATOR3D"));
    try model.overlay.begin();
    try remap(&g, 42, 51, 52);
    _ = try model.overlay.commit(g.base);
    try t.expectEqual(0, try g.link(42, 6));
    try model.overlay.begin();
    try g.set(42, 6, ctx.ref(13));
    try remap(&g, 42, 50, 51);
    _ = try model.overlay.commit(g.base);
    try t.expectEqual(13, try g.link(42, 6));
    try t.expectEqual(11, try mapped(&g, 42));
}

test "SetType aborts the whole batch on ambiguous map slots" {
    const model = try Model.open(t.allocator, bytes, 1);
    defer model.deinit();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const g: ctx.Graph = .{ .o = &model.overlay, .base = model.base(), .a = arena.allocator() };
    try model.overlay.begin();
    try remap(&g, 40, 50, 51);
    try t.expectError(error.UnsupportedBody, remap(&g, 41, 50, 53));
    try t.expect(model.overlay.pending == null);
    try t.expectEqual(35, try g.link(40, 6));
    try expectDoors(model, 1);
}

test "SetType rolls back staged membership and new geometry on conflicting contexts or shape aspects" {
    const model = try Model.open(t.allocator, bytes, 1);
    defer model.deinit();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const g: ctx.Graph = .{ .o = &model.overlay, .base = model.base(), .a = arena.allocator() };
    for ([_]bool{ false, true }) |aspect| {
        try model.overlay.begin();
        if (aspect) {
            _ = try g.create("IFCSHAPEASPECT", &.{ ctx.list(&.{ctx.ref(34)}), .omitted, .omitted, .{ .logical = .true_ }, ctx.ref(35) });
        } else {
            try g.set(26, 0, ctx.ref(7));
        }
        // The first door gets a new shape before the second door refuses.
        try t.expectError(error.UnsupportedBody, @import("bim_assign.zig").setType(&g, .{
            .ids = &.{ 42, 40 },
            .type_id = 51,
            .random_bytes = "0123456789abcdef",
        }));
        try t.expect(model.overlay.pending == null);
        try t.expectEqual(0, try g.link(42, 6));
        try t.expectEqual(35, try g.link(40, 6));
        try t.expectEqualSlices(u64, &.{ 40, 41 }, try g.refs(54, 4));
    }
}

test "SetType keeps unrelated views, foreign maps and each repeated target in a private shape" {
    const model = try Model.open(t.allocator, bytes, 1);
    defer model.deinit();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const g: ctx.Graph = .{ .o = &model.overlay, .base = model.base(), .a = arena.allocator() };
    try model.overlay.begin();
    const other = try g.create("IFCREPRESENTATIONMAP", &.{ ctx.ref(4), ctx.ref(26) });
    const foreign = try g.create("IFCMAPPEDITEM", &.{ ctx.ref(other), ctx.ref(32) });
    const target = try g.create("IFCCARTESIANTRANSFORMATIONOPERATOR3D", &.{ .omitted, .omitted, ctx.ref(1), .omitted, .omitted });
    const repeat = try g.create("IFCMAPPEDITEM", &.{ ctx.ref(30), ctx.ref(target) });
    const shape = try g.create("IFCSHAPEREPRESENTATION", &.{ ctx.ref(8), ctx.str("Body"), ctx.str("MappedRepresentation"), ctx.list(&.{ ctx.ref(33), ctx.ref(foreign), ctx.ref(repeat) }) });
    const axis = try g.create("IFCSHAPEREPRESENTATION", &.{ ctx.ref(7), ctx.str("Axis"), ctx.str("Curve3D"), ctx.list(&.{ctx.ref(try g.create("IFCPOLYLINE", &.{ctx.list(&.{ ctx.ref(1), ctx.ref(20) })}))}) });
    const def = try g.create("IFCPRODUCTDEFINITIONSHAPE", &.{ .omitted, .omitted, ctx.list(&.{ ctx.ref(shape), ctx.ref(axis) }) });
    try g.set(42, 6, ctx.ref(def));
    _ = try model.overlay.commit(g.base);
    try model.overlay.begin();
    try remap(&g, 42, 50, 51);
    _ = try model.overlay.commit(g.base);
    try t.expectEqualSlices(u64, &.{ shape, axis }, try g.refs(def, 2));
    const items = try g.refs(shape, 3);
    try t.expectEqual(3, items.len);
    try t.expectEqual(foreign, items[1]);
    try t.expectEqual(31, try g.link(items[0], 0));
    try t.expectEqual(31, try g.link(items[2], 0));
    try t.expectEqual(32, try g.link(items[0], 1));
    try t.expectEqual(target, try g.link(items[2], 1));
    try t.expectEqual(30, try g.link(33, 0));
    try model.overlay.begin();
    try remap(&g, 42, 51, 52);
    _ = try model.overlay.commit(g.base);
    try t.expectEqualSlices(u64, &.{foreign}, try g.refs(shape, 3));
    try t.expectEqualSlices(u64, &.{ shape, axis }, try g.refs(def, 2));
}

test "SetType rejects unplaced mapped occurrences atomically and accepts shapeless types" {
    const setType = @import("bim_assign.zig").setType;
    const model = try Model.open(t.allocator, bytes, 1);
    defer model.deinit();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const g: ctx.Graph = .{ .o = &model.overlay, .base = model.base(), .a = arena.allocator() };
    for ([_][]const u64{ &.{43}, &.{ 40, 43 } }) |ids| {
        try model.overlay.begin();
        try t.expectError(error.UnsupportedPlacement, setType(&g, .{
            .ids = ids,
            .type_id = 51,
            .random_bytes = "0123456789abcdef",
        }));
        try t.expect(model.overlay.pending == null);
        try t.expectEqualSlices(u64, &.{ 40, 41 }, try g.refs(54, 4));
        try t.expectEqual(35, try g.link(40, 6));
        try t.expectEqual(30, try g.link(try mapped(&g, 40), 0));
        try t.expectEqual(0, try g.link(43, 5));
        try t.expectEqual(0, try g.link(43, 6));
    }
    try model.overlay.begin();
    _ = try setType(&g, .{ .ids = &.{43}, .type_id = 52, .random_bytes = "0123456789abcdef" });
    _ = try model.overlay.commit(g.base);
    try t.expectEqual(52, try g.parent(43, "IFCRELDEFINESBYTYPE", 4, 5));
    try t.expectEqual(0, try g.link(43, 5));
    try t.expectEqual(0, try g.link(43, 6));
}
