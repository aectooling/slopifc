//! Any calls may run at once on one open file, also while the first of them
//! builds what the others need.
const std = @import("std");
const native = @import("native_abi.zig");
const values = @import("c_abi.zig");
const geometry = @import("geometry_abi.zig");
const prepared = @import("native_geometry.zig");
const Span = prepared.Span;
const tables = @import("semantic/table_abi.zig");
const semantic = @import("semantic/native.zig");
const analytic = @import("analytic/native.zig");
const NativeFile = @import("native_file.zig").NativeFile;
const expectEqual = std.testing.expectEqual;

const wall_count = 150;

fn writeModel(out: *std.Io.Writer) !void {
    try out.writeAll(
        \\ISO-10303-21;HEADER;FILE_SCHEMA(('IFC4'));ENDSEC;DATA;
        \\#1=IFCCARTESIANPOINT((0.,0.,0.));#2=IFCDIRECTION((0.,0.,1.));#3=IFCDIRECTION((1.,0.,0.));
        \\#4=IFCAXIS2PLACEMENT3D(#1,#2,#3);#5=IFCSIUNIT(*,.LENGTHUNIT.,.MILLI.,.METRE.);#6=IFCUNITASSIGNMENT((#5));
        \\#7=IFCPROJECT('project',$,'It''s',$,$,$,$,$,#6);#8=IFCLOCALPLACEMENT($,#4);
        \\#9=IFCPROPERTYSINGLEVALUE('\X2\03BB\X0\',$,IFCREAL(1.5),$);
        \\#10=IFCPROPERTYSET('0000000000000000000010',$,'Pset',$,(#9));
        \\#11=IFCPOLYLINE((#12,#13));#12=IFCCARTESIANPOINT((0.,0.));#13=IFCCARTESIANPOINT((4.,0.));
        \\#14=IFCSHAPEREPRESENTATION($,'Axis','Curve2D',(#11));
        \\
    );
    for (0..wall_count) |i| {
        const id = 100 + i * 10;
        try out.print(
            \\#{[a]d}=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,{[w]d}.,200.);#{[b]d}=IFCEXTRUDEDAREASOLID(#{[a]d},#4,#2,3000.);
            \\#{[c]d}=IFCSHAPEREPRESENTATION($,'Body','SweptSolid',(#{[b]d}));#{[d]d}=IFCPRODUCTDEFINITIONSHAPE($,$,(#14,#{[c]d}));
            \\#{[e]d}=IFCWALL('{[guid]d:0>22}',$,'Wall \X2\03BB\X0\ {[w]d}',$,$,#8,#{[d]d},$,$);
            \\#{[f]d}=IFCRELDEFINESBYPROPERTIES('{[rel]d:0>22}',$,$,$,(#{[e]d}),#10);
            \\
        , .{ .a = id, .b = id + 1, .c = id + 2, .d = id + 3, .e = id + 4, .f = id + 5, .w = 1000 + i, .guid = id + 4, .rel = id + 5 });
    }
    try out.writeAll("ENDSEC;END-ISO-10303-21;");
}

fn wallId(i: usize) u64 {
    return 104 + i * 10;
}

const Hash = std.hash.Wyhash;
const Job = *const fn (*NativeFile, *Hash) anyerror!void;
const jobs = [_]Job{ prepare, validate, guids, readValues, tableOf, propertySets, axes, metadata, georeference };

fn prepare(file: *NativeFile, hash: *Hash) !void {
    var result: ?*prepared.Result = null;
    try expectEqual(0, geometry.slopifc_native_geometry_prepare(file, &.{ .flags = 0x188, .workers = 2 }, null, &result, null));
    defer geometry.slopifc_geometry_close(result);
    const view = geometry.slopifc_geometry_descriptor(result).?;
    try expectEqual(wall_count, view.products_emitted);
    const ids: [*]const u64 = @ptrCast(@alignCast(view.entity_express_ids.ptr.?));
    hash.update(std.mem.sliceAsBytes(ids[0..view.entity_count]));
    const chunks: [*]const Span = @ptrCast(@alignCast(view.vertex_chunks.ptr.?));
    for (chunks[0..@intCast(view.vertex_chunks.len)]) |chunk| {
        const vertices: [*]const f32 = @ptrCast(@alignCast(chunk.ptr.?));
        hash.update(std.mem.sliceAsBytes(vertices[0..@intCast(chunk.len)]));
    }
}
fn validate(file: *NativeFile, hash: *Hash) !void {
    var result: ?*native.Validation = null;
    try expectEqual(0, native.slopifc_native_validate(file, 50, 0, 0, null, &result));
    defer native.slopifc_native_validation_close(result);
    var text: native.Text = undefined;
    try expectEqual(0, native.slopifc_native_validation_json(result, &text));
    hash.update(text.ptr.?[0..@intCast(text.len)]);
}
fn georeference(file: *NativeFile, hash: *Hash) !void {
    var result: ?*native.Georeferencing = null;
    try expectEqual(0, native.slopifc_native_georeferencing(file, &result));
    defer native.slopifc_native_georeferencing_close(result);
    var text: native.Text = undefined;
    try expectEqual(0, native.slopifc_native_georeferencing_json(result, &text));
    hash.update(text.ptr.?[0..@intCast(text.len)]);
}
fn guids(file: *NativeFile, _: *Hash) !void {
    for (0..wall_count) |i| {
        var buffer: [22]u8 = undefined;
        const guid = try std.fmt.bufPrint(&buffer, "{d:0>22}", .{wallId(i)});
        var id: u64 = 0;
        try expectEqual(0, native.slopifc_native_by_guid(file, guid.ptr, guid.len, &id));
        try expectEqual(wallId(i), id);
    }
}
fn readValues(file: *NativeFile, hash: *Hash) !void {
    for (0..file.store.count()) |row| {
        var children: [16]values.ValueDescriptor = undefined;
        var written: usize = 0;
        const id = file.store.express_ids.at(row);
        try expectEqual(0, values.slopifc_entity_query_children(file, id, null, 0, 0, &children, children.len, &written));
        for (children[0..written]) |child| {
            hash.update(std.mem.asBytes(&[_]u64{ child.kind, child.child_count, @bitCast(child.integer), @bitCast(child.real), child.ref_id }));
            if (child.text_ptr) |text| hash.update(text[0..child.text_len]);
        }
    }
}
fn metadata(file: *NativeFile, hash: *Hash) !void {
    for (0..file.store.count()) |row| {
        var entity: native.Entity = .{};
        try expectEqual(0, native.slopifc_native_entity_at(file, row, &entity));
        hash.update(std.mem.asBytes(&[_]u64{ entity.id, entity.type_id, entity.attribute_count }));
        if (entity.guid_ptr) |guid| hash.update(guid[0..@intCast(entity.guid_len)]);
    }
}
fn tableOf(file: *NativeFile, hash: *Hash) !void {
    var table: ?*tables.PropertyTable = null;
    try expectEqual(0, tables.slopifc_property_table_create(file, null, 0, 1, 1, null, &table));
    defer tables.slopifc_property_table_close(table);
    try expectEqual(wall_count, table.?.product_count);
    hash.update(table.?.data.text[0..@intCast(table.?.data.text_length)]);
}
fn propertySets(file: *NativeFile, hash: *Hash) !void {
    var context: ?*semantic.Context = null;
    try expectEqual(0, semantic.slopifc_semantic_context_create(file, null, &context));
    defer semantic.slopifc_semantic_context_close(context);
    var ids: [wall_count]u64 = undefined;
    for (&ids, 0..) |*id, i| id.* = wallId(i);
    var result: ?*semantic.Result = null;
    try expectEqual(0, semantic.slopifc_semantic_query(context, &ids, ids.len, 1, &result));
    defer semantic.slopifc_semantic_result_close(result);
    var text: ?[*]const u8 = null;
    var length: u64 = 0;
    try expectEqual(0, semantic.slopifc_semantic_json(result, &text, &length));
    hash.update(text.?[0..@intCast(length)]);
}
fn axes(file: *NativeFile, hash: *Hash) !void {
    var context: ?*analytic.Context = null;
    try expectEqual(0, analytic.slopifc_analytic_context_create(file, &context));
    defer analytic.slopifc_analytic_context_close(context);
    var ids: [wall_count]u64 = undefined;
    for (&ids, 0..) |*id, i| id.* = wallId(i);
    var result: ?*analytic.Result = null;
    try expectEqual(0, analytic.slopifc_analytic_query(context, &ids, ids.len, 63, null, &result));
    defer analytic.slopifc_analytic_result_close(result);
    var text: ?[*]const u8 = null;
    var length: u64 = 0;
    try expectEqual(0, analytic.slopifc_analytic_json(result, &text, &length));
    hash.update(text.?[0..@intCast(length)]);
}

fn hashOf(job: Job, file: *NativeFile) !u64 {
    var hash: Hash = .init(0);
    try job(file, &hash);
    return hash.final();
}

test "every call gives its serial result from many threads on a fresh file" {
    var source: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer source.deinit();
    try writeModel(&source.writer);

    // Each job alone on its own file: none may depend on what another built.
    var expected: [jobs.len]u64 = undefined;
    for (jobs, &expected) |job, *hash| {
        const file = try NativeFile.openBytes(std.testing.allocator, source.written());
        defer file.close();
        hash.* = try hashOf(job, file);
        try expectEqual(hash.*, try hashOf(job, file));
    }

    const Worker = struct {
        file: *NativeFile,
        expected: *const [jobs.len]u64,
        waiting: *std.atomic.Value(u32),
        first: usize,
        failure: ?anyerror = null,

        fn run(self: *@This()) void {
            self.work() catch |err| {
                self.failure = err;
            };
        }
        fn work(self: *@This()) !void {
            _ = self.waiting.fetchSub(1, .acq_rel);
            while (self.waiting.load(.acquire) != 0) std.atomic.spinLoopHint();
            for (0..jobs.len) |i| {
                const at = (self.first + i) % jobs.len;
                try expectEqual(self.expected[at], try hashOf(jobs[at], self.file));
            }
        }
    };
    for (0..6) |round| {
        const file = try NativeFile.openBytes(std.testing.allocator, source.written());
        defer file.close();
        var workers: [jobs.len]Worker = undefined;
        var threads: [jobs.len]std.Thread = undefined;
        var waiting: std.atomic.Value(u32) = .init(workers.len);
        // In odd rounds all threads start with the same job.
        for (&workers, 0..) |*worker, i| worker.* = .{ .file = file, .expected = &expected, .waiting = &waiting, .first = if (round % 2 == 0) i else round };
        for (&threads, &workers) |*thread, *worker| thread.* = try std.Thread.spawn(.{}, Worker.run, .{worker});
        for (threads) |thread| thread.join();
        for (workers) |worker| if (worker.failure) |failure| return failure;
    }
}
