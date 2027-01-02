//! Conversion, analytic queries and georeferencing of pinned edited revisions
//! against the independent save/reopen oracle (minimal-diff save, reopen as a
//! new immutable owner, the immutable output path with the same options).
const std = @import("std");
const t = std.testing;
const pin = @import("pin.zig");
const pin_test = @import("pin_test.zig");
const live = @import("live_outputs.zig");
const header = @import("header.zig");
const parser = @import("../parser/parser.zig");
const IfcFile = parser.IfcFile;
const conversion = @import("../conversion.zig");
const geom_scope = @import("../geom/scope.zig");
const diagnostics = @import("../geom/diagnostics.zig");
const georeferencing = @import("../georeferencing.zig");
const analytic = @import("../analytic/queries.zig");
const document = @import("../testing/step_fixture.zig").document;
const a = t.allocator;

const source_name = "live.ifc";

/// The scoped-geometry fixture plus a georeferenced root context.
pub const fixture_rows = @import("scoped_geometry_fixture.zig").live_rows;

pub const Output = struct {
    main: []u8,
    sidecar: []u8,
    result: anyerror!conversion.Result,
    counts: diagnostics.Counts,

    pub fn deinit(self: Output) void {
        a.free(self.main);
        a.free(self.sidecar);
    }
};

const formats = [_]conversion.Format{ .ifc, .json, .obj, .dxf, .step, .glb };

fn optionsFor(format: conversion.Format, ids: ?[]const u64, report: ?*diagnostics.Report) geom_scope.ConvertGeomOptions {
    return if (format.isGeometry()) .{ .express_ids = ids, .diagnostics = report } else .{};
}

fn collect(main: *std.Io.Writer.Allocating, sidecar: *std.Io.Writer.Allocating, result: anyerror!conversion.Result, report: *const diagnostics.Report) !Output {
    return .{ .main = try main.toOwnedSlice(), .sidecar = try sidecar.toOwnedSlice(), .result = result, .counts = report.counts };
}

/// The reopened save, converted the way the immutable worker converts:
/// lossless full projection for IFC/JSON, compact projection for geometry.
pub fn oracleConvert(bytes: []const u8, format: conversion.Format, ids: ?[]const u64) !Output {
    return oracleConvertWith(bytes, format, optionsFor(format, ids, null));
}

/// `oracleConvert` with explicit geometry options. A null `diagnostics`
/// collects a report, as `optionsFor` does.
pub fn oracleConvertWith(bytes: []const u8, format: conversion.Format, base_options: geom_scope.ConvertGeomOptions) !Output {
    const model = try pin_test.Model.open(a, bytes, 99);
    defer model.deinit();
    var file = IfcFile.init(a, source_name);
    defer file.deinit();
    if (format.isGeometry()) try file.loadFromRecordStore(&model.store) else try file.loadFullFromRecordStore(&model.store);
    var main: std.Io.Writer.Allocating = .init(a);
    defer main.deinit();
    var sidecar: std.Io.Writer.Allocating = .init(a);
    defer sidecar.deinit();
    var report: diagnostics.Report = .{};
    var geom_options = base_options;
    if (format.isGeometry()) geom_options.diagnostics = &report;
    var result = conversion.write(&file, format, .{ .main = &main.writer, .sidecar = &sidecar.writer, .sidecar_name = "live.mtl" }, geom_options);
    if (result) |*value| live.detachSkipNames(value, model.schema) else |_| {}
    return collect(&main, &sidecar, result, &report);
}

fn liveConvert(borrow: *const pin.Borrow, format: conversion.Format, ids: ?[]const u64) !Output {
    return liveConvertWith(borrow, format, optionsFor(format, ids, null));
}

fn liveConvertWith(borrow: *const pin.Borrow, format: conversion.Format, base_options: geom_scope.ConvertGeomOptions) !Output {
    var main: std.Io.Writer.Allocating = .init(a);
    defer main.deinit();
    var sidecar: std.Io.Writer.Allocating = .init(a);
    defer sidecar.deinit();
    var report: diagnostics.Report = .{};
    var geom_options = base_options;
    if (format.isGeometry()) geom_options.diagnostics = &report;
    const result = live.convert(a, borrow, format, .{ .main = &main.writer, .sidecar = &sidecar.writer, .sidecar_name = "live.mtl" }, geom_options, .{ .source_name = source_name });
    return collect(&main, &sidecar, result, &report);
}

pub fn expectSameOutput(expected: Output, actual: Output, format: conversion.Format) !void {
    errdefer std.debug.print("{s} conversion differs from save/reopen\n", .{@tagName(format)});
    if (expected.result) |want| {
        const got = try actual.result;
        try t.expectEqualDeep(want, got);
    } else |err| try t.expectError(err, actual.result);
    try t.expectEqualStrings(expected.main, actual.main);
    try t.expectEqualStrings(expected.sidecar, actual.sidecar);
    try t.expectEqualDeep(expected.counts, actual.counts);
}

pub fn oracleAnalytic(bytes: []const u8, ids: []const u64, kinds: u32) ![:0]u8 {
    var file = try parser.parseBytes(a, bytes, source_name);
    defer file.deinit();
    var context = try analytic.Context.initFile(a, &file);
    defer context.deinit();
    var batch = try context.query(a, ids, .{ .kinds = kinds });
    defer batch.deinit();
    return batch.json(a);
}

/// Both immutable georeferencing routes: the full parse (native) and the
/// worker's type-seeded dependency projection. They must agree.
pub fn oracleGeoreferencing(bytes: []const u8) ![:0]u8 {
    var file = try parser.parseBytes(a, bytes, source_name);
    defer file.deinit();
    const full = try georeferencing.fileJson(a, &file);
    errdefer a.free(full);
    const model = try pin_test.Model.open(a, bytes, 98);
    defer model.deinit();
    var subset = IfcFile.init(a, source_name);
    defer subset.deinit();
    const Rows = struct {
        fn find(context: *const anyopaque, id: u64) ?u32 {
            const m: *pin_test.Model = @ptrCast(@alignCast(@constCast(context)));
            return m.base().baseRowForId(id);
        }
    };
    try subset.loadDependencyProjection(&model.store, model, Rows.find, live.georeferencingSeeds(model.store.schema()));
    const seeded = try georeferencing.fileJson(a, &subset);
    defer a.free(seeded);
    try t.expectEqualStrings(full, seeded);
    return full;
}

const Revision = struct {
    snapshot: *pin.Snapshot,
    borrow: pin.Borrow,
    bytes: []u8,

    fn acquire(model: *pin_test.Model) !Revision {
        const snapshot = try model.acquire();
        errdefer snapshot.releaseLocked();
        var borrow = try pin.Borrow.begin(snapshot);
        errdefer borrow.end();
        return .{ .snapshot = snapshot, .borrow = borrow, .bytes = try pin_test.saveSnapshot(a, snapshot) };
    }
    fn release(self: *Revision) void {
        a.free(self.bytes);
        self.borrow.end();
        self.snapshot.releaseLocked();
    }
};

fn productIds(borrow: *const pin.Borrow) ![]u64 {
    const product = borrow.schema().entityIndex("IFCPRODUCT").?;
    var ids: std.ArrayList(u64) = .empty;
    errdefer ids.deinit(a);
    var rows = borrow.rowsOfType(product, true);
    while (try rows.next()) |row| try ids.append(a, row.id);
    return ids.toOwnedSlice(a);
}

/// Every output of the pinned revision against its save/reopen.
fn expectRevisionMatches(revision: *Revision) !void {
    return expectBorrowMatches(&revision.borrow, revision.bytes);
}

/// Every output of `borrow` against `bytes`, the save of the same revision.
pub fn expectBorrowMatches(borrow: *const pin.Borrow, bytes: []const u8) !void {
    const ids = try productIds(borrow);
    defer a.free(ids);
    for (formats) |format| {
        if (format.isGeometry() and !live.geometry_supported) {
            const unsupported = try liveConvert(borrow, format, null);
            defer unsupported.deinit();
            try t.expectError(error.UnsupportedOperation, unsupported.result);
            try t.expectEqual(@as(usize, 0), unsupported.main.len);
            continue;
        }
        const selections: []const ?[]const u64 = if (format.isGeometry())
            &.{ null, ids, ids[0..@min(2, ids.len)], &.{ ids[ids.len - 1], 999_999, ids[ids.len - 1] }, &.{} }
        else
            &.{null};
        for (selections) |selection| {
            const expected = try oracleConvert(bytes, format, selection);
            defer expected.deinit();
            const actual = try liveConvert(borrow, format, selection);
            defer actual.deinit();
            expectSameOutput(expected, actual, format) catch |err| {
                std.debug.print("selection {any}\n", .{selection});
                return err;
            };
        }
    }
    // IFC and JSON reject geometry selections before any output, as before.
    for ([_]conversion.Format{ .ifc, .json }) |format| {
        var rejected: std.Io.Writer.Allocating = .init(a);
        defer rejected.deinit();
        try t.expectError(error.InvalidOptions, live.convert(a, borrow, format, .{ .main = &rejected.writer }, .{ .express_ids = &.{} }, .{}));
        try t.expectEqual(@as(usize, 0), rejected.written().len);
    }

    // Analytic queries: request order, duplicates, a missing ID, wide IDs,
    // each kind alone and all kinds.
    var requests: std.ArrayList(u64) = .empty;
    defer requests.deinit(a);
    try requests.appendSlice(a, ids);
    try requests.appendSlice(a, &.{ ids[0], 999_999, std.math.maxInt(u64), ids[ids.len - 1] });
    std.mem.reverse(u64, requests.items[0..ids.len]);
    for ([_]u32{ analytic.types.all_kinds, 1, 2, 4, 8, 16, 32 }) |kinds| {
        const expected = try oracleAnalytic(bytes, requests.items, kinds);
        defer a.free(expected);
        const actual = try live.analyticJson(a, borrow, requests.items, kinds, .{});
        defer a.free(actual);
        try t.expectEqualStrings(expected, actual);
    }
    try t.expectError(error.InvalidOptions, live.analyticJson(a, borrow, ids, 64, .{}));

    const geo_expected = try oracleGeoreferencing(bytes);
    defer a.free(geo_expected);
    const geo_actual = try live.georeferencingJson(a, borrow, .{});
    defer a.free(geo_actual);
    try t.expectEqualStrings(geo_expected, geo_actual);
}

fn expectCurrentMatches(model: *pin_test.Model) !void {
    var revision = try Revision.acquire(model);
    defer revision.release();
    try expectRevisionMatches(&revision);
}

fn print(buffer: []u8, comptime format: []const u8, args: anytype) ![]const u8 {
    return std.fmt.bufPrint(buffer, format, args);
}

test "text workers keep the edited mapping across a one-product final window" {
    if (comptime !live.geometry_supported) return error.SkipZigTest;
    const model = try pin_test.Model.open(a, document("IFC4", &fixture_rows), 7);
    defer model.deinit();
    const o = &model.overlay;
    try o.begin();
    try model.replace(72, "#72=IFCCARTESIANPOINT((700.,700.,0.));");
    var ids: [257]u64 = undefined;
    const first = try o.reserveIds(model.base(), ids.len);
    for (&ids, 0..) |*id, i| {
        id.* = first + i;
        var text: [160]u8 = undefined;
        _ = try o.create(model.base(), try print(&text, "#{d}=IFCCOLUMN('0O2Fr$t4X7Zf8NOew3F{d:0>3}',$,'Copy {d}',$,$,#96,#87,$,$);", .{ id.*, i, i }));
    }
    _ = try o.commit(model.base());
    var revision = try Revision.acquire(model);
    defer revision.release();
    for ([_]conversion.Format{ .obj, .dxf }) |format| {
        const expected = try oracleConvert(revision.bytes, format, &ids);
        defer expected.deinit();
        const actual = try liveConvert(&revision.borrow, format, &ids);
        defer actual.deinit();
        try t.expectEqual(ids.len, actual.counts.exported_products);
        try expectSameOutput(expected, actual, format);
    }
}

test "conversion, analytics and georeferencing of edited revisions equal save/reopen" {
    const model = try pin_test.Model.open(a, document("IFC4", &fixture_rows), 7);
    defer model.deinit();
    const o = &model.overlay;
    try expectCurrentMatches(model);

    // A Name edit and an authored header stamp.
    try o.begin();
    try model.replace(23, "#23=IFCWALL('2O2Fr$t4X7Zf8NOew3FLOH',$,'Renamed',$,$,#22,#13,$,$);");
    try header.stage(o, model.base(), .{ .timestamp = "2026-11-23T09:30:00", .authors = &.{"M4-C"}, .originating_system = "live outputs" });
    _ = try o.commit(model.base());
    try expectCurrentMatches(model);

    // Geometry and map changes: a placement point through an unchanged wall,
    // dense topology behind a shared map, and the map conversion offsets.
    try o.begin();
    try model.replace(30, "#30=IFCCARTESIANPOINT((5000.,0.,0.));");
    try model.replace(72, "#72=IFCCARTESIANPOINT((700.,700.,0.));");
    try model.replace(302, "#302=IFCMAPCONVERSION(#7,#301,335000.,6251000.,15.,0.6,0.8,0.001);");
    _ = try o.commit(model.base());
    try expectCurrentMatches(model);

    // Changed context units: millimetres become metres, so geometry,
    // analytic values and the map scale all change.
    try o.begin();
    try model.replace(5, "#5=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);");
    _ = try o.commit(model.base());
    try expectCurrentMatches(model);

    // Delete and recreate a product, append a mesh product and a second map
    // conversion on an appended context.
    try o.begin();
    try o.delete(model.base(), model.rowOf(97));
    try model.replace(100, "#100=IFCRELDEFINESBYTYPE('0O2Fr$t4X7Zf8NOew3FLOQ',$,$,$,(#98),#99);");
    const first = try o.reserveIds(model.base(), 8);
    var text: [256]u8 = undefined;
    _ = try o.create(model.base(), try print(&text, "#{d}=IFCCOLUMN('0O2Fr$t4X7Zf8NOew3FLOS',$,'Column B2',$,$,#96,#87,$,$);", .{first}));
    _ = try o.create(model.base(), try print(&text, "#{d}=IFCCARTESIANPOINTLIST3D(((0.,0.,0.),(3.,0.,0.),(0.,3.,0.)));", .{first + 1}));
    _ = try o.create(model.base(), try print(&text, "#{d}=IFCTRIANGULATEDFACESET(#{d},$,.F.,((1,2,3)),$);", .{ first + 2, first + 1 }));
    _ = try o.create(model.base(), try print(&text, "#{d}=IFCSHAPEREPRESENTATION(#8,'Body','Tessellation',(#{d}));", .{ first + 3, first + 2 }));
    _ = try o.create(model.base(), try print(&text, "#{d}=IFCPRODUCTDEFINITIONSHAPE($,$,(#{d}));", .{ first + 4, first + 3 }));
    _ = try o.create(model.base(), try print(&text, "#{d}=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Plan',2,1.E-05,#4,$);", .{first + 5}));
    _ = try o.create(model.base(), try print(&text, "#{d}=IFCMAPCONVERSION(#{d},#301,1.,2.,3.,$,$,$);", .{ first + 6, first + 5 }));
    _ = try o.create(model.base(), try print(&text, "#{d}=IFCBUILDINGELEMENTPROXY('0O2Fr$t4X7Zf8NOew3FLOT',$,'Mesh 2',$,$,#116,#{d},$,$);", .{ first + 7, first + 4 }));
    try model.replace(9, try print(&text, "#9=IFCPROJECT('0YvctVUKr0kugbFTf53O9L',$,'Scoped',$,$,$,$,(#7,#{d}),#6);", .{first + 5}));
    _ = try o.commit(model.base());
    try expectCurrentMatches(model);

    // Undo to revision zero and redo: parity both ways.
    while (o.undo()) |_| {} else |_| {}
    try expectCurrentMatches(model);
    while (o.redo()) |_| {} else |_| {}
    try expectCurrentMatches(model);
}
