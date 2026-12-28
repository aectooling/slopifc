//! Geometry stream parity: every product of a stream equals its slice of the
//! save/reopen oracle forced into the stream's frame.
const std = @import("std");
const t = std.testing;
const a = t.allocator;
const sg = @import("scoped_geometry_test.zig");
const live = @import("../live_geometry.zig");
const scoped = @import("scoped_geometry.zig");
const pin = @import("pin.zig");
const batches = @import("../geometry_batches.zig");
const prepared = @import("../geom/prepared_geometry.zig");
const parser = @import("../parser/parser.zig");
const Schema = @import("../schema/metadata.zig").Schema;
const document = @import("../testing/step_fixture.zig").document;
const live_hook = @import("../parser/ifc_file.zig").live_hook;
const Impl = sg.Impl;
const flags = sg.flags;

const Run = struct {
    batches: std.ArrayList(*batches.Batch) = .empty,
    stats: live.StreamStats = .{},
    frame: prepared.RenderFrame = .{},
    pending: usize = 0,

    fn deinit(self: *Run) void {
        for (self.batches.items) |batch| batch.destroy();
        self.batches.deinit(a);
    }
};

fn stream(revision: *sg.Revision, owner: *sg.Owner, options: live.Windows.Create) !Run {
    return streamSnapshot(revision.snapshot, owner, options);
}

fn streamSnapshot(snapshot: *pin.Snapshot, owner: *sg.Owner, options: live.Windows.Create) !Run {
    var run: Run = .{};
    errdefer run.deinit();
    var create = options;
    create.index = &owner.base;
    var stats: live.StreamStats = .{};
    const windows = try live.Windows.create(a, snapshot, create, &stats);
    defer windows.destroy();
    while (true) switch (try windows.next()) {
        .batch => |batch| {
            errdefer batch.destroy();
            try run.batches.append(a, batch);
        },
        .pending => run.pending += 1,
        .done => break,
    };
    try t.expect(windows.finished());
    run.stats = windows.stats;
    run.frame = windows.frame;
    return run;
}

/// The scene frame of a full live preparation of `revision`, fixed.
fn sceneFrame(revision: *sg.Revision) !prepared.RenderFrame {
    var frame: prepared.RenderFrame = .{};
    var whole = try scoped.prepare(Impl, a, &revision.borrow, .{ .flags = flags, .scope = .full, .frame = &frame });
    whole.result.render_storage.deinit(a);
    try t.expect(frame.captured);
    frame.fixed = true;
    return frame;
}

const OracleLookup = struct {
    file: *parser.IfcFile,
    schema: Schema,
    pub fn indexOfExpressId(self: OracleLookup, id: u64) u32 {
        return self.file.rowById(id) orelse std.math.maxInt(u32);
    }
    pub fn expressIdAt(self: OracleLookup, row: u32) u64 {
        return self.file.instanceAt(row).id;
    }
    pub fn typeIdAt(self: OracleLookup, row: u32) u16 {
        return self.schema.entityIndex(self.file.instanceAt(row).type_name) orelse std.math.maxInt(u16);
    }
};

/// The save/reopen oracle forced into `frame`.
fn oracleInFrame(revision: *sg.Revision, frame: prepared.RenderFrame, outcome: ?*Impl.CacheOutcome) !Impl.Result {
    const file = &revision.oracle.file;
    var forced = frame;
    const counts: Impl.MappedCounts = .{ .mapped_items = file.byType("IFCMAPPEDITEM").count(), .representation_maps = file.byType("IFCREPRESENTATIONMAP").count() };
    return Impl.buildScoped(a, file, OracleLookup{ .file = file, .schema = revision.oracle.model.schema }, flags, null, null, null, null, counts, outcome, &forced, .{});
}

/// Every product in exactly one batch, equal to its oracle slice, and no
/// product missing (alternate batch order: compared product by product).
fn expectParity(revision: *sg.Revision, run: *const Run) !void {
    var expected = try oracleInFrame(revision, run.frame, null);
    defer expected.render_storage.deinit(a);
    var seen: std.AutoHashMapUnmanaged(u64, usize) = .empty;
    defer seen.deinit(a);
    var instances: u64 = 0;
    for (run.batches.items, 0..) |batch, index| {
        const storage = batch.result.render_storage;
        instances += batch.result.render.instance_count;
        for (storage.instance_entity_indices) |entity| {
            const id = storage.entity_express_ids[entity];
            const entry = try seen.getOrPut(a, id);
            if (entry.found_existing) {
                // A product is never split across batches.
                try t.expectEqual(index, entry.value_ptr.*);
                continue;
            }
            entry.value_ptr.* = index;
            sg.expectProductSlice(&expected, &batch.result, id) catch |err| {
                std.debug.print("stream product #{d} (batch {d}, mode {s}) differs from save/reopen\n", .{ id, index, @tagName(run.stats.mode) });
                return err;
            };
        }
    }
    try t.expectEqual(@as(u64, expected.render.instance_count), instances);
    for (expected.render_storage.instance_entity_indices) |entity| {
        try t.expect(seen.contains(expected.render_storage.entity_express_ids[entity]));
    }
    try t.expectEqual(seen.count(), run.stats.rendered_products);
}

fn expectSameRuns(left: *const Run, right: *const Run) !void {
    try t.expectEqual(left.batches.items.len, right.batches.items.len);
    for (left.batches.items, right.batches.items) |l, r| try sg.expectSameRender(&l.result, &r.result);
}

/// Parity in every topology, forced walk included, at one product per window
/// and at one window; two runs are byte-identical, and hook equals window.
fn expectStreams(owner: *sg.Owner, expected_mode: live.StreamMode) !void {
    var revision = try sg.Revision.acquire(owner);
    defer revision.release();
    const frame = try sceneFrame(&revision);
    for ([_]usize{ 1, 1 << 20 }) |window_bytes| {
        var reference: ?Run = null;
        defer if (reference) |*r| r.deinit();
        for (sg.modes) |topology| {
            for ([_]?live.StreamMode{ null, .walk }) |forced| {
                if (forced != null and topology == .hook) continue;
                const options: live.Windows.Create = .{ .flags = flags, .index = undefined, .topology = topology, .mode = forced, .window_bytes = window_bytes, .frame = frame };
                var run = stream(&revision, owner, options) catch |err| {
                    if (err == error.AddressWindow and topology == .window and live_hook) continue;
                    return err;
                };
                defer run.deinit();
                expectParity(&revision, &run) catch |err| {
                    std.debug.print("topology {s}, window bytes {d}\n", .{ @tagName(topology), window_bytes });
                    return err;
                };
                try t.expectEqual(forced orelse (if (topology == .hook) .base else expected_mode), run.stats.mode);
                try t.expectEqual(@as(u64, 0), run.stats.out_of_profile);
                try t.expectEqual(@as(u64, 0), run.stats.undeclared_by_type);
                if (window_bytes == 1) try t.expect(run.stats.windows == run.stats.products);
                if (window_bytes == 1 << 20) try t.expectEqual(@as(u64, 1), run.stats.windows);
                var again = try stream(&revision, owner, options);
                defer again.deinit();
                try expectSameRuns(&run, &again);
                // Hook and window topologies stream the same windows.
                if (forced != .walk) {
                    if (reference) |*r| try expectSameRuns(r, &run) else {
                        reference = run;
                        run = .{};
                    }
                }
            }
        }
    }
}

fn print(buffer: []u8, comptime format: []const u8, args: anytype) ![]const u8 {
    return std.fmt.bufPrint(buffer, format, args);
}

/// Unreferenced rows in the fixture's ID gaps: with them the IDs are dense
/// (max ID at most twice the rows), so the shared table is `record_rows`.
const padding = blk: {
    var rows: [80][]const u8 = undefined;
    for (&rows, 120..) |*row, id| row.* = std.fmt.comptimePrint("#{d}=IFCCARTESIANPOINT((0.,0.,0.));", .{id});
    break :blk rows;
};

test "building scope selects non-element bodies in edited stream windows" {
    var owner = try sg.Owner.open(document("IFC4", &.{
        "#1=IFCDIRECTION((0.,0.,1.));",
        "#2=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,2.,3.);",
        "#3=IFCEXTRUDEDAREASOLID(#2,$,#1,4.);",
        "#4=IFCSHAPEREPRESENTATION($,'B\\X\\6Fdy','SweptSolid',(#3));",
        "#5=IFCPRODUCTDEFINITIONSHAPE($,$,(#4));",
        "#6=IFCBUILDINGSTOREY('0O2Fr$t4X7Zf8NOew3FLOQ',$,$,$,$,$,#5,$,$,$);",
        "#7=IFCBUILDINGSTOREY('0O2Fr$t4X7Zf8NOew3FLOR',$,$,$,$,$,$,$,$,$);",
        "#8=IFCPROXY('0O2Fr$t4X7Zf8NOew3FLOS',$,$,$,$,$,#5,.PRODUCT.,$);",
        "#9=IFCCARTESIANPOINT((0.,0.,0.));",
        "#10=IFCSHAPEREPRESENTATION($,'Body','Point',(#9));",
        "#11=IFCPRODUCTDEFINITIONSHAPE($,$,(#10));",
        "#12=IFCANNOTATION('0O2Fr$t4X7Zf8NOew3FLOT',$,$,$,$,$,#11);",
        "#13=IFCANNOTATION('0O2Fr$t4X7Zf8NOew3FLOU',$,$,$,$,$,#5);",
        "#14=IFCSPATIALZONE('0O2Fr$t4X7Zf8NOew3FLOV',$,$,$,$,$,#5,$,$);",
        "#15=IFCEXTERNALSPATIALELEMENT('0O2Fr$t4X7Zf8NOew3FLOW',$,$,$,$,$,#5,$,$);",
    }));
    defer owner.deinit();
    var revision = try sg.Revision.acquire(&owner);
    defer revision.release();
    var run = try stream(&revision, &owner, .{ .flags = flags, .index = undefined });
    defer run.deinit();
    try t.expectEqual(@as(u64, 3), run.stats.rendered_products);
    try expectParity(&revision, &run);
    var analytical = try stream(&revision, &owner, .{ .flags = prepared.prepare_flag_scope_analytical, .index = undefined });
    defer analytical.deinit();
    try t.expectEqual(@as(u64, 2), analytical.stats.rendered_products);
}

test "every window of a stream leaves out only what needs an unreadable record" {
    const body = @embedFile("../testing/unreadable-values.ifc.txt");
    const at = std.mem.indexOf(u8, body, "(30.,").?;
    const bytes = try std.mem.concat(a, u8, &.{ body[0..at], "(nan,", body[at + "(30.,".len ..] });
    defer a.free(bytes);
    var whole = try sg.Owner.open(body);
    defer whole.deinit();
    var owner = try sg.Owner.open(bytes);
    defer owner.deinit();
    const snapshot = try owner.model.acquire();
    defer snapshot.releaseLocked();
    const kept = [_]u64{ 90, 91, 92, 95 };
    for ([_]usize{ 1, 1 << 20 }) |window_bytes| for (sg.modes) |topology| for ([_]?live.StreamMode{ null, .walk }) |forced| {
        if (forced != null and topology == .hook) continue;
        var options: live.Windows.Create = .{ .flags = flags, .index = undefined, .topology = topology, .mode = forced, .window_bytes = window_bytes };
        var run = try streamSnapshot(snapshot, &owner, options);
        defer run.deinit();
        var ids: std.ArrayList(u64) = .empty;
        defer ids.deinit(a);
        for (run.batches.items) |batch| for (batch.result.render_storage.instance_entity_indices) |entity| {
            try ids.append(a, batch.result.render_storage.entity_express_ids[entity]);
        };
        std.mem.sort(u64, ids.items, {}, std.sort.asc(u64));
        try t.expectEqualSlices(u64, &kept, ids.items);
        // The shapes are those of the undamaged file.
        const intact = try whole.model.acquire();
        defer intact.releaseLocked();
        var borrow = try pin.Borrow.begin(intact);
        defer borrow.end();
        var frame = run.frame;
        var expected = try scoped.prepare(Impl, a, &borrow, .{ .flags = flags, .scope = .full, .frame = &frame });
        defer expected.result.render_storage.deinit(a);
        for (run.batches.items) |batch| for (batch.result.render_storage.entity_express_ids) |id| {
            try sg.expectProductSlice(&expected.result, &batch.result, id);
        };
        options.batch.mode = .strict;
        try t.expectError(error.MalformedToken, streamSnapshot(snapshot, &owner, options));
    };
}

test "a stream equals save/reopen product by product across edits and modes" {
    // The fixture's IDs are sparse; padded, they are dense.
    try editSequence(&sg.base_rows, false);
    try editSequence(&(sg.base_rows ++ padding), true);
}

fn editSequence(comptime rows: []const []const u8, dense: bool) !void {
    var owner = try sg.Owner.open(document("IFC4", rows));
    defer owner.deinit();
    {
        var revision = try sg.Revision.acquire(&owner);
        defer revision.release();
        var run = try stream(&revision, &owner, .{ .flags = flags, .index = undefined });
        defer run.deinit();
        try t.expectEqual(dense, run.stats.table_bytes == (owner.model.store.max_express_id + 1) * @sizeOf(u32));
    }
    const model = owner.model;
    const o = &model.overlay;
    try expectStreams(&owner, .base);
    // A Name edit: no source-backed row is patched.
    try o.begin();
    try model.replace(23, "#23=IFCWALL('2O2Fr$t4X7Zf8NOew3FLOH',$,'Renamed',$,$,#22,#13,$,$);");
    _ = try o.commit(model.base());
    try expectStreams(&owner, .base);
    // A replaced point under a poly loop behind a shared map.
    try o.begin();
    try model.replace(72, "#72=IFCCARTESIANPOINT((700.,700.,0.));");
    _ = try o.commit(model.base());
    try expectStreams(&owner, .window);
    // An appended mesh with a styled face set, and a deleted product.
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
    try expectStreams(&owner, .window);
    // A full window over its limit streams in walk mode.
    var revision = try sg.Revision.acquire(&owner);
    defer revision.release();
    const frame = try sceneFrame(&revision);
    var walk = stream(&revision, &owner, .{ .flags = flags, .index = undefined, .topology = .window, .full_window_limit_bytes = 0, .window_bytes = 1, .frame = frame }) catch |err| {
        if (err == error.AddressWindow and live_hook) return;
        return err;
    };
    defer walk.deinit();
    try t.expectEqual(live.StreamMode.walk, walk.stats.mode);
    try expectParity(&revision, &walk);
}
