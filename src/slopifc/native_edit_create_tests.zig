//! Native create ABI smoke: bootstrap a model, save and reopen it.
const std = @import("std");
const native = @import("native_edit_abi.zig");
const create = @import("native_edit_create.zig");
const session = @import("native_edit_session.zig");
const authoring = @import("edit/authoring.zig");
const t = std.testing;
const eq = t.expectEqual;
const expect = t.expect;
const Status = native.Status;
const Owner = session.Owner;
const Result = session.Result;
const Bytes = session.Bytes;

pub const timestamp = "2026-11-23T00:00:00Z";

pub fn newModel(schema: u32) !*Owner {
    var owner: ?*Owner = null;
    try eq(Status.ok, create.slopifc_native_edit_create(schema, timestamp, timestamp.len, null, &owner, null));
    return owner.?;
}
pub fn close(owner: *Owner) void {
    native.slopifc_native_edit_close(owner);
    native.slopifc_native_edit_release(owner);
}
pub fn state(owner: *Owner) !session.State {
    var result: ?*Result = null;
    try eq(Status.ok, native.slopifc_native_edit_get_state(owner, &result, null));
    defer result.?.release();
    return result.?.view.state;
}
/// A created view with its row IDs copied out of the result.
pub const Made = struct {
    view: session.CreatedView,
    ids: [8]u64 = @splat(0),

    pub fn id(self: Made, i: usize) u64 {
        return self.ids[i];
    }
};
pub fn created(result: *Result) !Made {
    var made: Made = .{ .view = undefined };
    try eq(Status.ok, create.slopifc_native_edit_result_created_view(result, &made.view, @sizeOf(session.CreatedView)));
    const count: usize = @intCast(@min(made.view.row_count, made.ids.len));
    if (count != 0) @memcpy(made.ids[0..count], made.view.row_ids.?[0..count]);
    return made;
}
/// Saved bytes, caller frees. Acknowledges the save when `mark`.
pub fn save(owner: *Owner, mark: bool) ![]u8 {
    var bytes: ?*Result = null;
    var receipt: ?*session.Save = null;
    try eq(Status.ok, native.slopifc_native_edit_save_buffered(owner, null, &bytes, &receipt, null));
    defer native.slopifc_native_edit_release_save(receipt);
    defer bytes.?.release();
    if (mark) try eq(Status.ok, native.slopifc_native_edit_mark_saved(owner, receipt, null, null));
    return t.allocator.dupe(u8, bytes.?.bytes);
}
pub fn reopen(bytes: []const u8) !*Owner {
    var owner: ?*Owner = null;
    try eq(Status.ok, native.slopifc_native_edit_open_bytes(bytes.ptr, bytes.len, null, &owner, null));
    return owner.?;
}
fn utf8(text: []const u8) Bytes {
    return .from(text);
}

pub const BootstrapIds = authoring.Result;
/// Fixed entropy: block i is filled with byte i + seed.
pub fn fixedEntropy(comptime n: usize, seed: u8) [n]u8 {
    var out: [n]u8 = undefined;
    for (&out, 0..) |*b, i| b.* = @intCast((i / 16 + seed) % 256 ^ (i % 16));
    return out;
}

pub fn bootstrapRequest(random: []const u8, owner_history: bool, spatial: bool) create.Bootstrap {
    var request: create.Bootstrap = .{
        .flags = create.bootstrap_header_stamp | create.bootstrap_random_bytes | create.bootstrap_length_prefix,
        .project_name = utf8("Native project"),
        .length_prefix = utf8("MILLI"),
        .header_stamp = .{ .timestamp = utf8(timestamp), .authors = &author_list, .author_count = author_list.len, .originating_system = utf8("slopifc native tests") },
        .random_bytes = utf8(random),
    };
    if (spatial) {
        request.flags |= create.bootstrap_spatial;
        request.site = utf8("Site");
        request.building = utf8("Building");
        request.storey = utf8("Level 1");
    }
    if (owner_history) {
        request.flags |= create.bootstrap_owner;
        request.person = utf8("Person");
        request.organization = utf8("Org");
        request.application = utf8("slopifc");
        request.application_identifier = utf8("slopifc-native");
        request.application_version = utf8("0.0.0");
        request.owner_timestamp = 1_700_000_000;
    }
    return request;
}
const author_list = [_]Bytes{ .{ .ptr = "Author A", .len = 8 }, .{ .ptr = "Author B", .len = 8 } };

pub fn bootstrap(owner: *Owner, request: *const create.Bootstrap) !BootstrapIds {
    var result: ?*Result = null;
    try eq(Status.ok, create.slopifc_native_edit_bootstrap(owner, request, null, &result, null));
    defer result.?.release();
    return (try created(result.?)).view.bootstrap;
}

fn findGuid(owner: *Owner, guid: []const u8) !u64 {
    var result: ?*Result = null;
    try eq(Status.ok, native.slopifc_native_edit_find_element_by_guid(owner, guid.ptr, guid.len, &result, null));
    defer result.?.release();
    return result.?.read.?.view.rows.?[0].id;
}
fn typeName(owner: *Owner, id: u64) ![]u8 {
    var result: ?*Result = null;
    try eq(Status.ok, native.slopifc_native_edit_find_entity(owner, id, &result, null));
    defer result.?.release();
    return t.allocator.dupe(u8, try result.?.read.?.view.rows.?[0].type_name.slice());
}
fn expectType(owner: *Owner, id: u64, expected: []const u8) !void {
    const name = try typeName(owner, id);
    defer t.allocator.free(name);
    try t.expectEqualStrings(expected, name);
}
fn valueJson(owner: *Owner, id: u64, path: []const u32) ![]u8 {
    var result: ?*Result = null;
    try eq(Status.ok, native.slopifc_native_edit_read_value(owner, id, path.ptr, path.len, &result, null));
    defer result.?.release();
    return t.allocator.dupe(u8, try result.?.read.?.view.bytes.slice());
}
fn expectValue(owner: *Owner, id: u64, path: []const u32, expected: []const u8) !void {
    const json = try valueJson(owner, id, path);
    defer t.allocator.free(json);
    try t.expectEqualStrings(expected, json);
}

test "an empty value path reads the whole record as one list" {
    const src = "ISO-10303-21;HEADER;FILE_SCHEMA(('IFC4'));ENDSEC;DATA;#1=IFCORGANIZATION($,'a',$,(#2),*);#2=IFCACTORROLE(.USERDEFINED.,'b',$);ENDSEC;END-ISO-10303-21;";
    var handle: ?*Owner = null;
    try eq(Status.ok, native.slopifc_native_edit_open_bytes(src.ptr, src.len, null, &handle, null));
    const owner = handle.?;
    defer close(owner);
    for ([_]u64{ 1, 2 }, [_]u32{ 5, 3 }) |id, count| {
        const record = try valueJson(owner, id, &.{});
        defer t.allocator.free(record);
        for (0..count) |index| {
            const one = try valueJson(owner, id, &.{@intCast(index)});
            defer t.allocator.free(one);
            try expect(std.mem.indexOf(u8, record, one) != null);
        }
    }
}

test "old v2 header descriptors preserve the name and reject a missing name tail" {
    const Legacy = extern struct {
        prefix: create.HeaderStamp,
        flags: u64 = 4,
        description: ?[*]const Bytes = null,
        description_count: u64 = 0,
        organizations: ?[*]const Bytes = null,
        organization_count: u64 = 0,
        preprocessor_version: Bytes,
    };
    const owner = try newModel(0);
    defer close(owner);
    var request = Legacy{
        .prefix = bootstrapRequest("", false, false).header_stamp,
        .preprocessor_version = utf8("v2"),
    };
    request.prefix.abi_version = 2;
    request.prefix.descriptor_size = @sizeOf(Legacy);
    var result: ?*Result = null;
    try eq(Status.ok, create.slopifc_native_edit_stamp_header(owner, &request.prefix, null, &result, null));
    result.?.release();
    const saved = try save(owner, false);
    defer t.allocator.free(saved);
    try expect(std.mem.indexOf(u8, saved, "FILE_NAME('model.ifc',") != null);
    try expect(std.mem.indexOf(u8, saved, "'v2','slopifc native tests'") != null);
    request.flags |= 8;
    try eq(Status.invalid_argument, create.slopifc_native_edit_stamp_header(owner, &request.prefix, null, &result, null));
    try eq(@as(u64, 1), (try state(owner)).revision);
}

test "bootstrap stamps the header, creates project, units and contexts and round-trips GlobalIds" {
    const random = fixedEntropy(7 * 16, 3);
    for ([_]u32{ 0, 1, 2 }) |schema| {
        const owner = try newModel(schema);
        defer close(owner);
        const request = bootstrapRequest(&random, true, true);
        const ids = try bootstrap(owner, &request);
        const after = try state(owner);
        try eq(@as(u64, 1), after.revision);
        try eq(@as(u32, 1), after.dirty);
        try expect(ids.project != 0 and ids.units != 0 and ids.model_context != 0 and ids.body_context != 0 and ids.axis_context != 0);
        try expect(ids.site != 0 and ids.building != 0 and ids.storey != 0 and ids.owner_history != 0);
        const project_guid = authoring.globalId(random[0..16].*);
        try eq(ids.project, try findGuid(owner, &project_guid));
        const saved = try save(owner, true);
        defer t.allocator.free(saved);
        try eq(@as(u32, 0), (try state(owner)).dirty);
        try expect(std.mem.indexOf(u8, saved, "'Author A','Author B'") != null);
        try expect(std.mem.indexOf(u8, saved, "'slopifc native tests'") != null);
        try expect(std.mem.indexOf(u8, saved, ".MILLI.") != null);
        const again = try reopen(saved);
        defer close(again);
        try eq(ids.project, try findGuid(again, &project_guid));
        try eq(ids.storey, try findGuid(again, &authoring.globalId(random[48..64].*)));
        try expectType(again, ids.project, "IFCPROJECT");
        try expectType(again, ids.units, "IFCUNITASSIGNMENT");
        try expectType(again, ids.model_context, "IFCGEOMETRICREPRESENTATIONCONTEXT");
        try expectType(again, ids.body_context, "IFCGEOMETRICREPRESENTATIONSUBCONTEXT");
        try expectType(again, ids.axis_context, "IFCGEOMETRICREPRESENTATIONSUBCONTEXT");
        try expectType(again, ids.storey, "IFCBUILDINGSTOREY");
        try expectType(again, ids.owner_history, "IFCOWNERHISTORY");
        // Exact refs: the project's contexts and units, and the body context's parent.
        var expected_contexts: [64]u8 = undefined;
        try expectValue(again, ids.project, &.{ 7, 0 }, try std.fmt.bufPrint(&expected_contexts, "{{\"kind\":\"reference\",\"value\":\"{d}\"}}", .{ids.model_context}));
        try expectValue(again, ids.project, &.{8}, try std.fmt.bufPrint(&expected_contexts, "{{\"kind\":\"reference\",\"value\":\"{d}\"}}", .{ids.units}));
        try expectValue(again, ids.body_context, &.{6}, try std.fmt.bufPrint(&expected_contexts, "{{\"kind\":\"reference\",\"value\":\"{d}\"}}", .{ids.model_context}));
        // Undo makes the acknowledged baseline dirty again; redo restores it.
        var result: ?*Result = null;
        try eq(Status.ok, native.slopifc_native_edit_undo(owner, null, &result, null));
        result.?.release();
        try eq(@as(u32, 1), (try state(owner)).dirty);
        try eq(Status.ok, native.slopifc_native_edit_redo(owner, null, &result, null));
        result.?.release();
        try eq(@as(u32, 0), (try state(owner)).dirty);
    }
}

pub const Building = struct {
    ids: BootstrapIds,
    slab: u64,
    wall: u64,
    products: [2]u64,
    map: u64,
    mapped: [2]u64,
};
test "BIM query and command v1 publish under the owner's revision lock" {
    const values = @import("edit/value.zig");
    const v = @import("edit/authoring_context.zig");
    const model = try newModel(0);
    defer close(model);
    const boot = try bootstrap(model, &bootstrapRequest(&fixedEntropy(112, 7), false, true));
    try expect(create.features & create.feature_bim != 0);
    const query = try values.encode(t.allocator, v.list(&.{ .{ .integer = 1 }, v.ref(boot.storey) }));
    defer t.allocator.free(query);
    var result: ?*Result = null;
    try eq(Status.ok, create.slopifc_native_edit_bim_query(model, 1, query.ptr, query.len, null, &result, null));
    try eq(@as(u64, 1), result.?.view.state.revision);
    var parsed = try values.decode(t.allocator, try result.?.view.bytes.slice());
    defer parsed.deinit();
    try eq(boot.project, parsed.value.list[1].ref);
    try eq(@as(u32, 6), result.?.view.kind);
    result.?.release();
    const random = fixedEntropy(32, 31);
    const short = try nativeWallRequest(boot.storey, random[0..16]);
    defer t.allocator.free(short);
    var refusal: ?*native.Error = null;
    try eq(Status.insufficient_entropy, create.slopifc_native_edit_bim_command(model, 1, short.ptr, short.len, null, &result, &refusal));
    defer native.slopifc_native_edit_error_release(refusal);
    try eq(@as(u64, 32), refusal.?.view.required_random_bytes);
    try t.expectEqualStrings("randomBytes", try refusal.?.view.column.slice());
    const command = try nativeWallRequest(boot.storey, &random);
    defer t.allocator.free(command);
    const options: native.Options = .{ .flags = native.expected_flag, .expected_revision = 1 };
    try eq(Status.ok, create.slopifc_native_edit_bim_command(model, 1, command.ptr, command.len, &options, &result, null));
    try eq(@as(u64, 2), result.?.view.change.revision);
    var ids = try values.decode(t.allocator, try result.?.view.bytes.slice());
    defer ids.deinit();
    const wall = ids.value.list[0];
    result.?.release();
    try eq(Status.stale_revision, create.slopifc_native_edit_bim_command(model, 1, command.ptr, command.len, &options, &result, null));
    try expect(result == null);
    try eq(Status.unsupported_version, create.slopifc_native_edit_bim_query(model, 2, query.ptr, query.len, null, &result, null));
    const pool = fixedEntropy(80, 75);
    const placed = try nativeBim(model, 2, v.list(&.{ wall, v.real(500), v.real(800), v.real(1000), v.real(1200), v.real(50), v.real(90), v.str("Window"), .omitted, .omitted, .{ .binary = .{ .data = &pool, .bit_length = 640 } } }));
    defer placed.release();
    var window_ids = try values.decode(t.allocator, try placed.view.bytes.slice());
    defer window_ids.deinit();
    const moved = try nativeBim(model, 3, v.list(&.{ wall, .omitted, .omitted, v.real(300), v.real(250), .omitted }));
    moved.release();
    const resized = try nativeBim(model, 4, v.list(&.{ window_ids.value.list[2], v.real(1200), .omitted, v.real(1300), .omitted }));
    defer resized.release();
    try eq(@as(u64, 5), resized.view.change.revision);
}

test "native BIM v1 grid round trip owns nested axis tuples and UTF-8 tags" {
    const values = @import("edit/value.zig");
    const v = @import("edit/authoring_context.zig");
    const model = try newModel(0);
    defer close(model);
    const boot = try bootstrap(model, &bootstrapRequest(&fixedEntropy(112, 7), false, true));
    const pool = fixedEntropy(32, 71);
    const axis = v.list(&.{ v.str("A'1"), v.list(&.{ v.real(0), v.real(1) }), v.list(&.{ v.real(0), v.real(101) }) });
    const grid_result = try nativeBim(model, 7, v.list(&.{ v.ref(boot.storey), v.str("Grid"), v.real(25), v.list(&.{axis}), v.list(&.{axis}), .omitted, .{ .binary = .{ .data = &pool, .bit_length = 256 } } }));
    defer grid_result.release();
    var ids = try values.decode(t.allocator, try grid_result.view.bytes.slice());
    defer ids.deinit();
    const bytes = try values.encode(t.allocator, v.list(&.{ .{ .integer = 5 }, ids.value.list[0] }));
    defer t.allocator.free(bytes);
    var result: ?*Result = null;
    try eq(Status.ok, create.slopifc_native_edit_bim_query(model, 1, bytes.ptr, bytes.len, null, &result, null));
    defer result.?.release();
    var parsed = try values.decode(t.allocator, try result.?.view.bytes.slice());
    defer parsed.deinit();
    const fields = parsed.value.list;
    try t.expectEqualStrings("Grid", fields[2].string);
    try eq(@as(f64, 25), fields[3].real64);
    try eq(ids.value.list[1].list[0].ref, fields[4].list[0].list[0].ref);
    try t.expectEqualStrings("A'1", fields[4].list[0].list[1].string);
}

fn nativeBim(model: *Owner, op: i64, payload: @import("edit/value.zig").Value) !*Result {
    const values = @import("edit/value.zig");
    const bytes = try values.encode(t.allocator, .{ .list = &.{ .{ .integer = op }, payload } });
    defer t.allocator.free(bytes);
    var out: ?*Result = null;
    try eq(Status.ok, create.slopifc_native_edit_bim_command(model, 1, bytes.ptr, bytes.len, null, &out, null));
    return out.?;
}

fn nativeWallRequest(storey: u64, pool: []const u8) ![]u8 {
    const values = @import("edit/value.zig");
    const v = @import("edit/authoring_context.zig");
    return values.encode(t.allocator, v.list(&.{ .{ .integer = 1 }, v.list(&.{
        v.ref(storey), v.list(&.{ v.real(0), v.real(0) }), v.list(&.{ v.real(5000), v.real(0) }), v.real(0), v.real(200), v.real(3000), .omitted, v.str("ABI wall"), .omitted, .omitted, .{ .binary = .{ .data = pool, .bit_length = pool.len * 8 } },
    }) }));
}

test "BYOG rejects invalid columns without publishing or leaking a pending transaction" {
    const model = try newModel(0);
    defer close(model);
    const before = try state(model);
    var result: ?*Result = null;
    var request: create.ByogRequest = .{ .mode = 2 };
    try eq(Status.invalid_argument, create.slopifc_native_edit_byog(model, &request, null, &result, null));
    try expect(result == null);
    try eq(before.revision, (try state(model)).revision);
    try expect(model.overlay.pending == null);
    try expect(native.slopifc_native_edit_features() & native.feature_byog != 0);
}

test "read_state matches get_state across edits, saves and close without walking history_bytes (#254)" {
    const model = try newModel(0);
    var closed = false;
    defer if (!closed) close(model);
    _ = try bootstrap(model, &bootstrapRequest(&fixedEntropy(112, 11), false, true));

    var bad: session.State = undefined;
    try eq(Status.invalid_argument, native.slopifc_native_edit_read_state(null, &bad, @sizeOf(session.State), null));
    try eq(Status.invalid_argument, native.slopifc_native_edit_read_state(model, null, @sizeOf(session.State), null));
    try eq(Status.invalid_argument, native.slopifc_native_edit_read_state(model, &bad, @sizeOf(session.State) - 1, null));

    const checkMatch = struct {
        fn run(owner: *Owner) !void {
            const full = try state(owner);
            var fast: session.State = undefined;
            try eq(Status.ok, native.slopifc_native_edit_read_state(owner, &fast, @sizeOf(session.State), null));
            try eq(full, fast);
        }
    }.run;

    try checkMatch(model);
    const saved = try save(model, true);
    defer t.allocator.free(saved);
    try checkMatch(model);
    try expect((try state(model)).dirty == 0);

    native.slopifc_native_edit_close(model);
    try checkMatch(model);
    try eq(@as(u32, 2), (try state(model)).lifecycle);
    native.slopifc_native_edit_release(model);
    closed = true;
}

test "add_property_set succeeds under tight 100 KB and 170 KB memory caps by reclaiming lazy index" {
    const helpers = @import("native_edit_helpers.zig");
    const values = @import("edit/value.zig");
    const fixture = @import("testing/step_fixture.zig").document("IFC4", &.{
        "#1=IFCPROJECT('0000000000000000000001',$,'P',$,$,$,$,$,$);",
        "#10=IFCWALL('0000000000000000000010',$,'W',$,$,$,$,$,$);",
        "#20=IFCPROPERTYSINGLEVALUE('Old',$,IFCLABEL('x'),$);",
        "#30=IFCPROPERTYSET('0000000000000000000030',$,'Existing',$,(#20));",
    });
    const encoded = try values.encode(t.allocator, .{ .typed = .{ .name = "IFCLABEL", .value = &.{ .string = "v" } } });
    defer t.allocator.free(encoded);
    const props = [_]helpers.SingleValue{.{
        .name = .from("P"),
        .value = .from(encoded),
    }};
    const products = [_]u64{10};
    const rand = fixedEntropy(32, 19);
    const req: helpers.AddPropertySet = .{
        .flags = helpers.flag_random_bytes,
        .products = &products,
        .product_count = products.len,
        .name = .from("Added"),
        .properties = &props,
        .property_count = props.len,
        .random_bytes = .from(&rand),
    };

    for ([_]u64{ 100_000, 170_000 }) |cap| {
        var opts: native.Options = .{ .memory_cap_bytes = cap };
        var owner: ?*Owner = null;
        try eq(Status.ok, native.slopifc_native_edit_open_bytes(fixture.ptr, fixture.len, &opts, &owner, null));
        defer close(owner.?);
        var result: ?*Result = null;
        try eq(Status.ok, helpers.slopifc_native_edit_add_property_set(owner, &req, null, &result, null));
        defer result.?.release();
        const st = try state(owner.?);
        try eq(@as(u64, 1), st.revision);
        try expect(st.requested_bytes <= cap);
        try expect(st.peak_requested_bytes <= cap);
        try expect(owner.?.overlay.reference_index == null);
    }
}

test "add_property_set reclaims previously prepared reference index on OOM at 170 KB cap" {
    const helpers = @import("native_edit_helpers.zig");
    const values = @import("edit/value.zig");
    const fixture = @import("testing/step_fixture.zig").document("IFC4", &.{
        "#1=IFCPROJECT('0000000000000000000001',$,'P',$,$,$,$,$,$);",
        "#10=IFCWALL('0000000000000000000010',$,'W',$,$,$,$,$,$);",
        "#20=IFCPROPERTYSINGLEVALUE('Old',$,IFCLABEL('x'),$);",
        "#30=IFCPROPERTYSET('0000000000000000000030',$,'Existing',$,(#20));",
    });
    const encoded = try values.encode(t.allocator, .{ .typed = .{ .name = "IFCLABEL", .value = &.{ .string = "v" } } });
    defer t.allocator.free(encoded);
    const props = [_]helpers.SingleValue{.{
        .name = .from("P"),
        .value = .from(encoded),
    }};
    const products = [_]u64{10};
    const rand = fixedEntropy(32, 23);

    var opts: native.Options = .{ .memory_cap_bytes = 170_000 };
    var owner: ?*Owner = null;
    try eq(Status.ok, native.slopifc_native_edit_open_bytes(fixture.ptr, fixture.len, &opts, &owner, null));
    defer close(owner.?);

    // First call fails validation (unknown owner_history #999) after retaining the 131 KB reference index.
    const bad_req: helpers.AddPropertySet = .{
        .flags = helpers.flag_random_bytes,
        .products = &products,
        .product_count = products.len,
        .name = .from("Bad"),
        .properties = &props,
        .property_count = props.len,
        .owner_history = .{ .kind = 1, .id = 999 },
        .random_bytes = .from(&rand),
    };
    var bad_result: ?*Result = null;
    try eq(Status.unknown_entity, helpers.slopifc_native_edit_add_property_set(owner, &bad_req, null, &bad_result, null));
    try expect(bad_result == null);
    try expect(owner.?.overlay.reference_index != null);

    // Second call must evict the previously prepared reference index on OOM and succeed.
    const good_req: helpers.AddPropertySet = .{
        .flags = helpers.flag_random_bytes,
        .products = &products,
        .product_count = products.len,
        .name = .from("Added"),
        .properties = &props,
        .property_count = props.len,
        .random_bytes = .from(&rand),
    };
    var result: ?*Result = null;
    try eq(Status.ok, helpers.slopifc_native_edit_add_property_set(owner, &good_req, null, &result, null));
    defer result.?.release();
    const st = try state(owner.?);
    try eq(@as(u64, 1), st.revision);
    try expect(st.requested_bytes <= 170_000);
    try expect(st.peak_requested_bytes <= 170_000);
    try expect(owner.?.overlay.reference_index == null);
}

test "property table read cache does not starve subsequent edits at 100 KB cap" {
    const helpers = @import("native_edit_helpers.zig");
    const named = @import("native_edit_named.zig");
    const tables = @import("native_edit_tables.zig");
    const table_abi = @import("semantic/table_abi.zig");
    const values = @import("edit/value.zig");
    const fixture = @import("testing/step_fixture.zig").document("IFC4", &.{
        "#1=IFCPROJECT('0000000000000000000001',$,'P',$,$,$,$,$,$);",
        "#10=IFCWALL('0000000000000000000010',$,'W',$,$,$,$,$,$);",
        "#20=IFCPROPERTYSINGLEVALUE('Old',$,IFCLABEL('x'),$);",
        "#30=IFCPROPERTYSET('0000000000000000000030',$,'Existing',$,(#20));",
    });
    const encoded = try values.encode(t.allocator, .{ .typed = .{ .name = "IFCLABEL", .value = &.{ .string = "v" } } });
    defer t.allocator.free(encoded);
    const props = [_]helpers.SingleValue{.{
        .name = .from("P"),
        .value = .from(encoded),
    }};
    const products = [_]u64{10};
    const rand = fixedEntropy(32, 29);
    const req: helpers.AddPropertySet = .{
        .flags = helpers.flag_random_bytes,
        .products = &products,
        .product_count = products.len,
        .name = .from("Added"),
        .properties = &props,
        .property_count = props.len,
        .random_bytes = .from(&rand),
    };

    // Case 1: query property table for #10, close table (retaining property index), then addPropertySet.
    {
        var opts: native.Options = .{ .memory_cap_bytes = 100_000 };
        var owner: ?*Owner = null;
        try eq(Status.ok, native.slopifc_native_edit_open_bytes(fixture.ptr, fixture.len, &opts, &owner, null));
        defer close(owner.?);

        var prop_table: ?*table_abi.PropertyTable = null;
        try eq(Status.ok, tables.slopifc_native_edit_property_table(owner, &products, products.len, 0, 1, null, &prop_table, null));
        table_abi.slopifc_property_table_close(prop_table);
        try expect(owner.?.property_index != null);

        var result: ?*Result = null;
        try eq(Status.ok, helpers.slopifc_native_edit_add_property_set(owner, &req, null, &result, null));
        defer result.?.release();
        const st = try state(owner.?);
        try eq(@as(u64, 1), st.revision);
        try expect(st.requested_bytes <= 100_000);
        try expect(st.peak_requested_bytes <= 100_000);
        try expect(owner.?.property_index == null);
    }

    // Case 2: query property table, then named set_attribute under the same 100 KB cap.
    {
        var opts: native.Options = .{ .memory_cap_bytes = 100_000 };
        var owner: ?*Owner = null;
        try eq(Status.ok, native.slopifc_native_edit_open_bytes(fixture.ptr, fixture.len, &opts, &owner, null));
        defer close(owner.?);

        var prop_table: ?*table_abi.PropertyTable = null;
        try eq(Status.ok, tables.slopifc_native_edit_property_table(owner, &products, products.len, 0, 1, null, &prop_table, null));
        table_abi.slopifc_property_table_close(prop_table);
        try expect(owner.?.property_index != null);

        const attr_name = "Name";
        const attr_val = try values.encode(t.allocator, .{ .string = "Updated" });
        defer t.allocator.free(attr_val);
        var result: ?*Result = null;
        try eq(Status.ok, named.slopifc_native_edit_set_attribute(owner, 10, attr_name.ptr, attr_name.len, 1, attr_val.ptr, attr_val.len, null, &result, null));
        defer result.?.release();
        const st = try state(owner.?);
        try eq(@as(u64, 1), st.revision);
        try expect(st.requested_bytes <= 100_000);
        try expect(owner.?.property_index == null);
    }
}

test "repeated lazy-index failures and clear_history do not accumulate arena metadata" {
    const helpers = @import("native_edit_helpers.zig");
    const values = @import("edit/value.zig");
    const fixture = @import("testing/step_fixture.zig").document("IFC4", &.{
        "#1=IFCPROJECT('0000000000000000000001',$,'P',$,$,$,$,$,$);",
        "#10=IFCWALL('0000000000000000000010',$,'W',$,$,$,$,$,$);",
        "#20=IFCPROPERTYSINGLEVALUE('Old',$,IFCLABEL('x'),$);",
        "#30=IFCPROPERTYSET('0000000000000000000030',$,'Existing',$,(#20));",
    });
    const encoded = try values.encode(t.allocator, .{ .typed = .{ .name = "IFCLABEL", .value = &.{ .string = "v" } } });
    defer t.allocator.free(encoded);
    const props = [_]helpers.SingleValue{.{
        .name = .from("P"),
        .value = .from(encoded),
    }};
    const products = [_]u64{10};
    const rand = fixedEntropy(32, 31);
    const bad_req: helpers.AddPropertySet = .{
        .flags = helpers.flag_random_bytes,
        .products = &products,
        .product_count = products.len,
        .name = .from("Bad"),
        .properties = &props,
        .property_count = props.len,
        .owner_history = .{ .kind = 1, .id = 999 },
        .random_bytes = .from(&rand),
    };

    var opts: native.Options = .{ .memory_cap_bytes = 100_000 };
    var owner: ?*Owner = null;
    try eq(Status.ok, native.slopifc_native_edit_open_bytes(fixture.ptr, fixture.len, &opts, &owner, null));
    defer close(owner.?);

    const baseline_bytes = (try state(owner.?)).requested_bytes;
    for (0..1500) |_| {
        var bad_res: ?*Result = null;
        try eq(Status.unknown_entity, helpers.slopifc_native_edit_add_property_set(owner, &bad_req, null, &bad_res, null));
        try expect(bad_res == null);
        var clear_res: ?*Result = null;
        try eq(Status.ok, native.slopifc_native_edit_clear_history(owner, null, &clear_res, null));
        clear_res.?.release();
    }
    const after_cycles = try state(owner.?);
    try eq(baseline_bytes, after_cycles.requested_bytes);
    try eq(@as(usize, 0), owner.?.overlay.arena.chunks.items.len);
    try eq(@as(usize, 0), owner.?.overlay.arena.chunks.capacity);

    // Subsequent valid edit must still succeed under the same 100 KB cap.
    const good_req: helpers.AddPropertySet = .{
        .flags = helpers.flag_random_bytes,
        .products = &products,
        .product_count = products.len,
        .name = .from("Added"),
        .properties = &props,
        .property_count = props.len,
        .random_bytes = .from(&rand),
    };
    var result: ?*Result = null;
    try eq(Status.ok, helpers.slopifc_native_edit_add_property_set(owner, &good_req, null, &result, null));
    defer result.?.release();
    try eq(@as(u64, 1), (try state(owner.?)).revision);
}

test "cancelled lazy reference-index preparation does not leak unpublished index pages" {
    const fixture = @import("testing/step_fixture.zig").document("IFC4", &.{
        "#1=IFCPROJECT('0000000000000000000001',$,'P',$,$,$,$,$,$);",
        "#10=IFCWALL('0000000000000000000010',$,'W',$,$,$,$,$,$);",
        "#20=IFCPROPERTYSINGLEVALUE('Old',$,IFCLABEL('x'),$);",
        "#30=IFCPROPERTYSET('0000000000000000000030',$,'Existing',$,(#20));",
    });
    var owner: ?*Owner = null;
    try eq(Status.ok, native.slopifc_native_edit_open_bytes(fixture.ptr, fixture.len, null, &owner, null));
    defer close(owner.?);

    const baseline_live = owner.?.budget.live;
    var token: ?*session.Cancellation = null;
    try eq(Status.ok, native.slopifc_native_edit_cancel_create(&token));
    defer native.slopifc_native_edit_cancel_release(token);
    native.slopifc_native_edit_cancel_request(token);

    // Lazy helper preparation allocates the 64 KiB header run before polling row 0.
    // Cancellation must propagate AND reclaim the unpublished index page cleanly.
    try t.expectError(error.Cancelled, owner.?.overlay.ensureReferenceIndexForHelperCancellable(owner.?.base(), token.?.asPoller()));
    try expect(owner.?.overlay.reference_index == null);
    try eq(baseline_live, owner.?.budget.live);
    try eq(@as(usize, 0), owner.?.overlay.arena.chunks.items.len);

    // Explicit cancellable preparation must also reclaim its unpublished page on cancellation.
    try t.expectError(error.Cancelled, owner.?.overlay.prepareReferenceIndexCancellable(owner.?.base(), std.math.maxInt(u64), token.?.asPoller()));
    try expect(owner.?.overlay.reference_index == null);
    try eq(baseline_live, owner.?.budget.live);
    try eq(@as(usize, 0), owner.?.overlay.arena.chunks.items.len);
}

test "internal OOM retry does not burn Express IDs near u64 max" {
    const helpers = @import("native_edit_helpers.zig");
    const values = @import("edit/value.zig");
    const fixture = @import("testing/step_fixture.zig").document("IFC4", &.{
        "#1=IFCPROJECT('0000000000000000000001',$,'P',$,$,$,$,$,$);",
        "#10=IFCWALL('0000000000000000000010',$,'W',$,$,$,$,$,$);",
        "#20=IFCPROPERTYSINGLEVALUE('Old',$,IFCLABEL('x'),$);",
        "#18446744073709551612=IFCPROPERTYSET('0000000000000000000030',$,'Existing',$,(#20));",
    });
    const encoded = try values.encode(t.allocator, .{ .typed = .{ .name = "IFCLABEL", .value = &.{ .string = "v" } } });
    defer t.allocator.free(encoded);
    const props = [_]helpers.SingleValue{.{
        .name = .from("P"),
        .value = .from(encoded),
    }};
    const products = [_]u64{10};
    const rand = fixedEntropy(32, 37);
    const req: helpers.AddPropertySet = .{
        .flags = helpers.flag_random_bytes,
        .products = &products,
        .product_count = products.len,
        .name = .from("Added"),
        .properties = &props,
        .property_count = props.len,
        .random_bytes = .from(&rand),
    };

    for ([_]u64{ 100_000, 170_000, 202_000, 210_000 }) |cap| {
        var opts: native.Options = .{ .memory_cap_bytes = cap };
        var owner: ?*Owner = null;
        try eq(Status.ok, native.slopifc_native_edit_open_bytes(fixture.ptr, fixture.len, &opts, &owner, null));
        defer close(owner.?);
        var result: ?*Result = null;
        try eq(Status.ok, helpers.slopifc_native_edit_add_property_set(owner, &req, null, &result, null));
        defer result.?.release();
        const st = try state(owner.?);
        try eq(@as(u64, 1), st.revision);
        try expect(st.requested_bytes <= cap);
        try expect(st.peak_requested_bytes <= cap);
        try expect(owner.?.overlay.ids_exhausted);
    }
}

test "retained reference index does not starve explicit transactions at 170 KB cap" {
    const helpers = @import("native_edit_helpers.zig");
    const values = @import("edit/value.zig");
    const fixture = @import("testing/step_fixture.zig").document("IFC4", &.{
        "#1=IFCPROJECT('0000000000000000000001',$,'P',$,$,$,$,$,$);",
        "#10=IFCWALL('0000000000000000000010',$,'W',$,$,$,$,$,$);",
        "#20=IFCPROPERTYSINGLEVALUE('Old',$,IFCLABEL('x'),$);",
        "#30=IFCPROPERTYSET('0000000000000000000030',$,'Existing',$,(#20));",
    });
    const encoded = try values.encode(t.allocator, .{ .typed = .{ .name = "IFCLABEL", .value = &.{ .string = "v" } } });
    defer t.allocator.free(encoded);
    const props = [_]helpers.SingleValue{.{ .name = .from("P"), .value = .from(encoded) }};
    const products = [_]u64{10};
    const rand = fixedEntropy(32, 41);
    const bad_req: helpers.AddPropertySet = .{
        .flags = helpers.flag_random_bytes,
        .products = &products,
        .product_count = products.len,
        .name = .from("Bad"),
        .properties = &props,
        .property_count = props.len,
        .owner_history = .{ .kind = 1, .id = 999 },
        .random_bytes = .from(&rand),
    };

    var opts: native.Options = .{ .memory_cap_bytes = 170_000 };
    var owner: ?*Owner = null;
    try eq(Status.ok, native.slopifc_native_edit_open_bytes(fixture.ptr, fixture.len, &opts, &owner, null));
    defer close(owner.?);

    var bad_res: ?*Result = null;
    try eq(Status.unknown_entity, helpers.slopifc_native_edit_add_property_set(owner, &bad_req, null, &bad_res, null));
    try expect(bad_res == null);
    try expect(owner.?.overlay.reference_index != null);

    var token: u64 = 0;
    try eq(Status.ok, create.slopifc_native_edit_begin_transaction(owner, null, &token, null));
    try expect(owner.?.overlay.reference_index == null);

    const updated = try values.encode(t.allocator, .{ .string = "Updated" });
    defer t.allocator.free(updated);
    const attrs = [_]native.testing.AttributeEdit{.{
        .entity_id = 10,
        .attribute_index = 2,
        .value = .from(updated),
    }};
    try eq(Status.ok, create.slopifc_native_edit_stage_attributes(owner, token, &attrs, attrs.len, null));
    var pub_res: ?*Result = null;
    try eq(Status.ok, create.slopifc_native_edit_publish_transaction(owner, token, null, &pub_res, null));
    defer pub_res.?.release();

    const st = try state(owner.?);
    try eq(@as(u64, 1), st.revision);
    try expect(st.requested_bytes <= 170_000);
    try expect(st.peak_requested_bytes <= 170_000);
}

test "property table read during a capped transaction does not starve staged writes at 100 KB cap" {
    const tables = @import("native_edit_tables.zig");
    const table_abi = @import("semantic/table_abi.zig");
    const values = @import("edit/value.zig");
    const fixture = @import("testing/step_fixture.zig").document("IFC4", &.{
        "#1=IFCPROJECT('0000000000000000000001',$,'P',$,$,$,$,$,$);",
        "#10=IFCWALL('0000000000000000000010',$,'W',$,$,$,$,$,$);",
        "#20=IFCPROPERTYSINGLEVALUE('Old',$,IFCLABEL('x'),$);",
        "#30=IFCPROPERTYSET('0000000000000000000030',$,'Existing',$,(#20));",
    });

    var opts: native.Options = .{ .memory_cap_bytes = 100_000 };
    var owner: ?*Owner = null;
    try eq(Status.ok, native.slopifc_native_edit_open_bytes(fixture.ptr, fixture.len, &opts, &owner, null));
    defer close(owner.?);

    var token: u64 = 0;
    try eq(Status.ok, create.slopifc_native_edit_begin_transaction(owner, null, &token, null));

    const products = [_]u64{10};
    var prop_table: ?*table_abi.PropertyTable = null;
    try eq(Status.ok, tables.slopifc_native_edit_property_table(owner, &products, products.len, 0, 1, null, &prop_table, null));
    table_abi.slopifc_property_table_close(prop_table);
    // Must not allocate/retain property_index while an explicit transaction is open under a cap.
    try expect(owner.?.property_index == null);

    const updated = try values.encode(t.allocator, .{ .string = "Updated" });
    defer t.allocator.free(updated);
    const attrs = [_]native.testing.AttributeEdit{.{
        .entity_id = 10,
        .attribute_index = 2,
        .value = .from(updated),
    }};
    try eq(Status.ok, create.slopifc_native_edit_stage_attributes(owner, token, &attrs, attrs.len, null));
    var pub_res: ?*Result = null;
    try eq(Status.ok, create.slopifc_native_edit_publish_transaction(owner, token, null, &pub_res, null));
    defer pub_res.?.release();

    const st = try state(owner.?);
    try eq(@as(u64, 1), st.revision);
    try expect(st.requested_bytes <= 100_000);
    try expect(st.peak_requested_bytes <= 100_000);
}

test "clear_history and can_clear_history reclaim retained reference index at 235 KB cap" {
    const helpers = @import("native_edit_helpers.zig");
    const values = @import("edit/value.zig");
    const fixture = @import("testing/step_fixture.zig").document("IFC4", &.{
        "#1=IFCPROJECT('0000000000000000000001',$,'P',$,$,$,$,$,$);",
        "#10=IFCWALL('0000000000000000000010',$,'W',$,$,$,$,$,$);",
        "#20=IFCPROPERTYSINGLEVALUE('Old',$,IFCLABEL('x'),$);",
        "#30=IFCPROPERTYSET('0000000000000000000030',$,'Existing',$,(#20));",
    });
    const encoded = try values.encode(t.allocator, .{ .typed = .{ .name = "IFCLABEL", .value = &.{ .string = "v" } } });
    defer t.allocator.free(encoded);
    const props = [_]helpers.SingleValue{.{ .name = .from("P"), .value = .from(encoded) }};
    const products = [_]u64{10};
    const rand = fixedEntropy(32, 43);
    const bad_req: helpers.AddPropertySet = .{
        .flags = helpers.flag_random_bytes,
        .products = &products,
        .product_count = products.len,
        .name = .from("Bad"),
        .properties = &props,
        .property_count = props.len,
        .owner_history = .{ .kind = 1, .id = 999 },
        .random_bytes = .from(&rand),
    };
    const updated = try values.encode(t.allocator, .{ .string = "Updated" });
    defer t.allocator.free(updated);
    const attrs = [_]native.testing.AttributeEdit{.{
        .entity_id = 10,
        .attribute_index = 2,
        .value = .from(updated),
    }};

    for ([_]bool{ false, true }) |check_preflight| {
        var opts: native.Options = .{ .memory_cap_bytes = 235_000 };
        var owner: ?*Owner = null;
        try eq(Status.ok, native.slopifc_native_edit_open_bytes(fixture.ptr, fixture.len, &opts, &owner, null));
        defer close(owner.?);

        var bad_res: ?*Result = null;
        try eq(Status.unknown_entity, helpers.slopifc_native_edit_add_property_set(owner, &bad_req, null, &bad_res, null));
        try expect(bad_res == null);
        try expect(owner.?.overlay.reference_index != null);

        var commit_res: ?*Result = null;
        try eq(Status.ok, native.slopifc_native_edit_commit(owner, &attrs, attrs.len, null, &commit_res, null));
        commit_res.?.release();

        var undo_res: ?*Result = null;
        try eq(Status.ok, native.slopifc_native_edit_undo(owner, null, &undo_res, null));
        undo_res.?.release();

        var redo_res: ?*Result = null;
        try eq(Status.ok, native.slopifc_native_edit_redo(owner, null, &redo_res, null));
        redo_res.?.release();

        if (check_preflight) {
            var pre_res: ?*Result = null;
            try eq(Status.ok, native.slopifc_native_edit_can_clear_history(owner, &pre_res, null));
            defer pre_res.?.release();
            var view: session.ResultView = undefined;
            try eq(Status.ok, native.slopifc_native_edit_result_view(pre_res, &view, @sizeOf(session.ResultView)));
            try eq(@as(u32, 1), view.preflight.fits);
        }

        var clear_res: ?*Result = null;
        try eq(Status.ok, native.slopifc_native_edit_clear_history(owner, null, &clear_res, null));
        defer clear_res.?.release();

        const st = try state(owner.?);
        try eq(@as(u64, 0), st.undo_count);
        try eq(@as(u64, 0), st.redo_count);
        try expect(st.requested_bytes <= 235_000);
        try expect(st.peak_requested_bytes <= 235_000);
    }
}

test "cancelled shared frozen-base reference index build reclaims unpublished header run" {
    const ref_index = @import("edit/reference_index.zig");
    const fixture = @import("testing/step_fixture.zig").document("IFC4", &.{
        "#1=IFCPROJECT('0000000000000000000001',$,'P',$,$,$,$,$,$);",
        "#10=IFCWALL('0000000000000000000010',$,'W',$,$,$,$,$,$);",
        "#20=IFCPROPERTYSINGLEVALUE('Old',$,IFCLABEL('x'),$);",
        "#30=IFCPROPERTYSET('0000000000000000000030',$,'Existing',$,(#20));",
    });
    var owner: ?*Owner = null;
    try eq(Status.ok, native.slopifc_native_edit_open_bytes(fixture.ptr, fixture.len, null, &owner, null));
    defer close(owner.?);

    var token: ?*session.Cancellation = null;
    try eq(Status.ok, native.slopifc_native_edit_cancel_create(&token));
    defer native.slopifc_native_edit_cancel_release(token);
    native.slopifc_native_edit_cancel_request(token);

    var shared = ref_index.Shared.init(t.allocator);
    defer shared.deinit();
    try t.expectError(error.Cancelled, shared.segment(owner.?.base(), std.math.maxInt(u64), token.?.asPoller()));
    try expect(shared.template == null);
    try eq(@as(usize, 0), shared.arena.chunks.items.len);
    try eq(@as(usize, 0), shared.arena.retainedBytes());
}

test "bootstrap CreatedView reports accurate first_id and record_count (#317)" {
    // Minimal bootstrap (11 records starting at #1).
    {
        const owner = try newModel(2);
        defer close(owner);
        const random = fixedEntropy(16, 11);
        const request: create.Bootstrap = .{
            .flags = create.bootstrap_random_bytes,
            .project_name = Bytes.from("Case"),
            .random_bytes = Bytes.from(&random),
        };
        var result: ?*Result = null;
        try eq(Status.ok, create.slopifc_native_edit_bootstrap(owner, &request, null, &result, null));
        defer result.?.release();
        const view = (try created(result.?)).view;
        try eq(@as(u64, 1), view.first_id);
        try eq(@as(u64, 11), view.record_count);
        try eq(@as(u64, 11), view.bootstrap.project);
        // Next ID allocated by a subsequent transaction starts at first_id + record_count = 12.
        var tok: u64 = 0;
        try eq(Status.ok, create.slopifc_native_edit_begin_transaction(owner, null, &tok, null));
        defer _ = create.slopifc_native_edit_abort_transaction(owner, tok, null);
        var next_id: u64 = 0;
        try eq(Status.ok, create.slopifc_native_edit_reserve_ids(owner, tok, 1, &next_id, null));
        try eq(view.first_id + view.record_count, next_id);
    }

    // Bootstrap with spatial + owner history (25 records starting at #1).
    {
        const owner = try newModel(0);
        defer close(owner);
        const random = fixedEntropy(7 * 16, 13);
        const request = bootstrapRequest(&random, true, true);
        var result: ?*Result = null;
        try eq(Status.ok, create.slopifc_native_edit_bootstrap(owner, &request, null, &result, null));
        defer result.?.release();
        const view = (try created(result.?)).view;
        try eq(@as(u64, 1), view.first_id);
        try eq(@as(u64, 25), view.record_count);
        const st = try state(owner);
        try eq(st.entity_count, view.record_count);
    }

    // Empty model whose IDs 1..5 were previously burned: bootstrap starts at #6.
    {
        const owner = try newModel(2);
        defer close(owner);
        var tok: u64 = 0;
        try eq(Status.ok, create.slopifc_native_edit_begin_transaction(owner, null, &tok, null));
        var burned: u64 = 0;
        try eq(Status.ok, create.slopifc_native_edit_reserve_ids(owner, tok, 5, &burned, null));
        try eq(@as(u64, 1), burned);
        try eq(Status.ok, create.slopifc_native_edit_abort_transaction(owner, tok, null));

        const random = fixedEntropy(16, 17);
        const request: create.Bootstrap = .{
            .flags = create.bootstrap_random_bytes,
            .project_name = Bytes.from("Offset"),
            .random_bytes = Bytes.from(&random),
        };
        var result: ?*Result = null;
        try eq(Status.ok, create.slopifc_native_edit_bootstrap(owner, &request, null, &result, null));
        defer result.?.release();
        const view = (try created(result.?)).view;
        try eq(@as(u64, 6), view.first_id);
        try eq(@as(u64, 11), view.record_count);
        try eq(@as(u64, 16), view.bootstrap.project);
    }
}

test "native product shapes reuse live definitions without weakening descriptor or entropy checks" {
    try expect(native.slopifc_native_edit_features() & create.feature_product_shapes != 0);
    const source = @import("testing/step_fixture.zig").document("IFC4", &.{
        "#1=IFCCARTESIANPOINT((0.,0.,0.));",
        "#2=IFCAXIS2PLACEMENT3D(#1,$,$);",
        "#3=IFCLOCALPLACEMENT($,#2);",
        "#4=IFCBUILDINGSTOREY('000000000000000000000A',$,$,$,$,#3,$,$,.ELEMENT.,0.);",
        "#5=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-5,#2,$);",
        "#6=IFCSHAPEREPRESENTATION(#5,'Body','Point',(#1));",
        "#7=IFCPRODUCTDEFINITIONSHAPE($,$,(#6));",
    });
    const model = try reopen(source);
    defer close(model);
    const entropy = fixedEntropy(48, 30);
    const positions = [_][3]f64{ .{ 0, 0, 0 }, .{ 2, 0, 0 } };
    const req: create.ProductColumns = .{
        .flags = create.product_shapes | create.product_random_bytes,
        .kinds = .of(&.{ 0, 0 }),
        .placements = .{ .positions = .of(&positions) },
        .containers = .of(&.{ 4, 4 }),
        .items = .of(&.{ 7, 7 }),
        .random_bytes = .of(&entropy),
    };
    var result: ?*Result = null;
    const add = create.slopifc_native_edit_products;
    for ([_]u32{ 1 << 5, 1 << 8 }) |flag| {
        var bad = req;
        bad.flags |= flag;
        try eq(Status.invalid_argument, add(model, &bad, null, &result, null));
    }
    var bad = req;
    bad.items.count = 1;
    try eq(Status.invalid_columns, add(model, &bad, null, &result, null));
    bad = req;
    bad.item_offsets = .of(&.{ 0, 1, 2 });
    try eq(Status.invalid_columns, add(model, &bad, null, &result, null));
    bad = req;
    bad.body_context = 4;
    try eq(Status.invalid_body_context, add(model, &bad, null, &result, null));

    const Value = @import("edit/value.zig").Value;
    var attrs: [8]Value = @splat(.omitted);
    const empty: [8]Value = @splat(.omitted);
    attrs[7] = .{ .list = &.{.{ .ref = 6 }} };
    const wire = try @import("edit/value.zig").encode(t.allocator, .{ .list = &.{ .{ .list = &empty }, .{ .list = &attrs } } });
    defer t.allocator.free(wire);
    var extended: create.ProductColumnsV2 = .{ .base = req, .attributes = .of(wire) };
    extended.base.descriptor_size = @sizeOf(create.ProductColumnsV2);
    var err: ?*native.Error = null;
    try eq(Status.invalid_columns, create.slopifc_native_edit_products_v2(model, &extended, null, &result, &err));
    defer native.slopifc_native_edit_error_release(err);
    var view: native.ErrorView = undefined;
    try eq(Status.ok, native.slopifc_native_edit_error_view(err, &view, @sizeOf(native.ErrorView)));
    try eq(1, view.request_index);
    try t.expectEqualStrings("extraRepresentations", try view.column.slice());
    try eq(0, (try state(model)).revision);

    // A staged deletion must hide a definition even though the base still has it.
    const o = &model.overlay;
    const base = model.base();
    try o.begin();
    try o.delete(base, base.baseRowForId(7).?);
    var ids: [2]u64 = undefined;
    var metrics: authoring.BulkMetrics = .{};
    try t.expectError(error.InvalidProductColumns, authoring.addProducts(o, base, .{
        .kinds = &.{ .wall, .wall },
        .placements = .{ .positions = &positions },
        .containers = &.{ 4, 4 },
        .shapes = &.{ 7, 7 },
        .random_bytes = &entropy,
    }, &ids, &metrics, null));
    try expect(o.pending == null);
    try t.expectEqualStrings("shapes", o.last_builder_failure.?.column);
    try eq(Status.ok, add(model, &req, null, &result, null));
    const made = try created(result.?);
    result.?.release();
    try eq(9, made.view.record_count);
    for (made.ids[0..2]) |id| try expectValue(model, id, &.{6}, "{\"kind\":\"reference\",\"value\":\"7\"}");
    try eq(Status.duplicate_global_id, add(model, &req, null, &result, null));
    try eq(1, (try state(model)).revision);

    const legacy = try newModel(1);
    defer close(legacy);
    try eq(Status.invalid_columns, add(legacy, &req, null, &result, null));
}

fn appendRawValue(out: *std.ArrayList(u8), a: std.mem.Allocator, v: @import("edit/value.zig").Value) !void {
    try out.append(a, @backingInt(v));
    switch (v) {
        .omitted, .derived => {},
        .real64 => |x| {
            var buf: [8]u8 = undefined;
            std.mem.writeInt(u64, &buf, @bitCast(x), .little);
            try out.appendSlice(a, &buf);
        },
        .string, .enumeration => |s| {
            var buf: [4]u8 = undefined;
            std.mem.writeInt(u32, &buf, @intCast(s.len), .little);
            try out.appendSlice(a, &buf);
            try out.appendSlice(a, s);
        },
        .list => |items| {
            var buf: [4]u8 = undefined;
            std.mem.writeInt(u32, &buf, @intCast(items.len), .little);
            try out.appendSlice(a, &buf);
            for (items) |item| try appendRawValue(out, a, item);
        },
        else => unreachable,
    }
}

test "native add_products reports exact column and row for raw NaN/Inf dimensions, malformed enums, and long enum truncation (#257)" {
    const Value = @import("edit/value.zig").Value;
    const owner = try newModel(0);
    defer close(owner);
    const boot_rand = fixedEntropy(7 * 16, 41);
    const boot_req = bootstrapRequest(&boot_rand, false, true);
    var boot_res: ?*Result = null;
    try eq(Status.ok, create.slopifc_native_edit_bootstrap(owner, &boot_req, null, &boot_res, null));
    defer boot_res.?.release();
    const ids = (try created(boot_res.?)).view.bootstrap;

    const kinds = [_]u8{ 6, 6 }; // door, door
    const positions = [_][3]f64{ .{ 0, 0, 0 }, .{ 2, 0, 0 } };
    const containers = [_]u64{ ids.storey, ids.storey };
    const item_offsets = [_]u64{ 0, 0, 0 };
    const rand = fixedEntropy(3 * 16, 42);

    const checkRowErr = struct {
        fn run(
            m: *Owner,
            k: []const u8,
            pos: []const [3]f64,
            cont: []const u64,
            ioff: []const u64,
            rnd: []const u8,
            rows: []const [8]Value,
            expected_col: []const u8,
            expected_row: u64,
            expected_sub: []const u8,
        ) !void {
            var raw: std.ArrayList(u8) = .empty;
            defer raw.deinit(t.allocator);
            var row_vals: [2]Value = undefined;
            for (rows, 0..) |*r, idx| row_vals[idx] = .{ .list = r };
            try appendRawValue(&raw, t.allocator, .{ .list = row_vals[0..rows.len] });

            var req: create.ProductColumnsV2 = .{
                .base = .{
                    .descriptor_size = @sizeOf(create.ProductColumnsV2),
                    .flags = 1 << 4,
                    .kinds = .{ .ptr = k.ptr, .count = k.len },
                    .placements = .{ .positions = .{ .ptr = pos.ptr, .count = pos.len } },
                    .containers = .{ .ptr = cont.ptr, .count = cont.len },
                    .body_context = 0,
                    .item_offsets = .{ .ptr = ioff.ptr, .count = ioff.len },
                    .random_bytes = .{ .ptr = rnd.ptr, .count = rnd.len },
                },
                .attributes = .{ .ptr = raw.items.ptr, .count = raw.items.len },
            };
            var res: ?*Result = null;
            var err_handle: ?*native.Error = null;
            try eq(Status.invalid_columns, create.slopifc_native_edit_products_v2(m, &req, null, &res, &err_handle));
            try expect(res == null);
            try expect(err_handle != null);
            defer native.slopifc_native_edit_error_release(err_handle);
            var view: native.ErrorView = undefined;
            try eq(Status.ok, native.slopifc_native_edit_error_view(err_handle, &view, @sizeOf(native.ErrorView)));
            try t.expectEqualStrings(expected_col, try view.column.slice());
            try eq(expected_row, view.request_index);
            const reason = try view.reason.slice();
            try expect(std.mem.indexOf(u8, reason, expected_sub) != null);
        }
    }.run;

    const ok_row: [8]Value = .{ .{ .string = "IfcDoor" }, .omitted, .omitted, .{ .enumeration = "DOOR" }, .omitted, .{ .real64 = 2.0 }, .{ .real64 = 0.9 }, .omitted };

    // Raw IEEE NaN, +Inf, -Inf in overallWidths and overallHeights at row 1.
    for ([_]f64{ std.math.nan(f64), std.math.inf(f64), -std.math.inf(f64) }) |bad_real| {
        const bad_w: [8]Value = .{ .{ .string = "IfcDoor" }, .omitted, .omitted, .omitted, .omitted, .{ .real64 = 2.0 }, .{ .real64 = bad_real }, .omitted };
        try checkRowErr(owner, &kinds, &positions, &containers, &item_offsets, &rand, &.{ ok_row, bad_w }, "overallWidths", 1, "non-finite dimension");
        const bad_h: [8]Value = .{ .{ .string = "IfcDoor" }, .omitted, .omitted, .omitted, .omitted, .{ .real64 = bad_real }, .{ .real64 = 0.9 }, .omitted };
        try checkRowErr(owner, &kinds, &positions, &containers, &item_offsets, &rand, &.{ ok_row, bad_h }, "overallHeights", 1, "non-finite dimension");
    }

    // Malformed enum literals at row 1 (trailing space, quotes, newline, embedded NUL, non-ASCII, empty).
    for ([_][]const u8{ "DOOR ", "DOOR\"", "DOOR\n", "DOOR\x00", "D\xC3\x96\xC3\x96R", "" }) |bad_enum| {
        const bad_row: [8]Value = .{ .{ .string = "IfcDoor" }, .omitted, .omitted, .{ .enumeration = bad_enum }, .omitted, .omitted, .omitted, .omitted };
        try checkRowErr(owner, &kinds, &positions, &containers, &item_offsets, &rand, &.{ ok_row, bad_row }, "predefinedTypes", 1, "invalid enumeration identifier");
    }

    // Over-256-byte unknown ASCII enum identifier truncates with "..." instead of silent clipping.
    const long_enum: [300]u8 = @splat('A');
    const long_row: [8]Value = .{ .{ .string = "IfcDoor" }, .omitted, .omitted, .{ .enumeration = &long_enum }, .omitted, .omitted, .omitted, .omitted };
    try checkRowErr(owner, &kinds, &positions, &containers, &item_offsets, &rand, &.{ ok_row, long_row }, "predefinedTypes", 1, "...");
}

test "GUID index preserves source and reserved ID order, raw duplicates and staged visibility" {
    const key = "000000000000000000000A";
    const source = @import("testing/step_fixture.zig").document("IFC4", &.{
        "#20=IFCGROUP('000000000000000000000A',$,$,$,$);",
        "#8=IFCGROUP('000000000000000000000\\X2\\0041\\X0\\',$,$,$,$);",
        "#9=IFCMATERIAL('000000000000000000000A',$,$);",
    });
    const owner = try reopen(source);
    defer close(owner);
    const o = &owner.overlay;
    const base = owner.base();
    const group = &[_]@import("edit/value.zig").Value{ .{ .string = key }, .omitted, .omitted, .omitted, .omitted };

    // A failed optional build must fall back to the same scan, leave no
    // partial table or sticky budget refusal and allow a fresh build.
    const before = owner.budget.live;
    owner.budget.cap = before;
    try eq(8, try findGuid(owner, key));
    try eq(before, owner.budget.live);
    try expect(!owner.budget.refused_capacity);
    try expect(o.guid_index.revision == null);
    owner.budget.cap = 0;
    try eq(8, try findGuid(owner, key));
    try eq(o.revision, o.guid_index.revision.?);
    try eq(1, o.guid_index.rows.count());

    try o.begin();
    try o.delete(base, 1);
    try t.expectError(error.DuplicateGlobalId, o.createTyped(base, "IFCGROUP", group));
    try eq(8, try findGuid(owner, key));
    try o.begin();
    // Aborting the typed create burned #21.
    try eq(22, try o.reserveIds(base, 2));
    const high = try o.create(base, "#23=IFCGROUP('000000000000000000000A',$,$,$,$);");
    _ = try o.create(base, "#22=IFCGROUP('000000000000000000000A',$,$,$,$);");
    _ = try o.commit(base);
    try eq(23, try findGuid(owner, key));
    try o.begin();
    try o.delete(base, high);
    _ = try o.commit(base);
    try eq(22, try findGuid(owner, key));
    _ = try o.undo();
    try eq(23, try findGuid(owner, key));
    _ = try o.undo();
    try eq(8, try findGuid(owner, key));
    _ = try o.redo();
    try eq(23, try findGuid(owner, key));
}

test "optional GUID reads skip refused growth until headroom or revision changes" {
    const source = @import("testing/step_fixture.zig").document("IFC4", &.{
        "#1=IFCGROUP('0000000000000000000001',$,$,$,$);",
        "#2=IFCGROUP('0000000000000000000002',$,$,$,$);",
        "#3=IFCGROUP('0000000000000000000003',$,$,$,$);",
        "#4=IFCGROUP('0000000000000000000004',$,$,$,$);",
        "#5=IFCGROUP('0000000000000000000005',$,$,$,$);",
        "#6=IFCGROUP('0000000000000000000006',$,$,$,$);",
        "#7=IFCGROUP('0000000000000000000007',$,$,$,$);",
    });
    const first = "0000000000000000000001";
    const last = "0000000000000000000007";
    const owner = try reopen(source);
    defer close(owner);
    owner.lock();
    defer owner.unlock();
    const o = &owner.overlay;
    const budget = &owner.budget;
    const before = budget.live;
    // Enough for the first eight buckets, but not growth at the seventh key.
    budget.cap = before + 4096;
    {
        try budget.charge(4096 - 512);
        defer budget.discharge(4096 - 512);
        budget.fail_after = 10;
        defer budget.fail_after = null;
        try eq(6, owner.findRootGuid(last).?);
        try eq(8, budget.fail_after.?);
        try eq(512, budget.headroom());
        try expect(!budget.refused_capacity);
        try expect(!owner.hasReclaimableCaches());
        for (0..3) |_| {
            try eq(0, owner.findRootGuid(first).?);
            try expect(owner.findRootGuid("0000000000000000000000") == null);
        }
        try budget.charge(1);
        defer budget.discharge(1);
        try eq(6, owner.findRootGuid(last).?);
        try eq(8, budget.fail_after.?);
    }
    try eq(6, owner.findRootGuid(last).?);
    try eq(o.revision, o.guid_index.revision.?);
    try expect(owner.reclaimCachesForRetry());
    try eq(before, budget.live);

    // A fresh refusal must not prevent a smaller revision fitting the same space.
    budget.cap = before + 512;
    try eq(6, owner.findRootGuid(last).?);
    try expect(o.guid_index.revision == null);
    budget.cap = 0;
    try o.begin();
    try o.delete(owner.base(), 6);
    _ = try o.commit(owner.base());
    budget.cap = budget.live + 512;
    try expect(owner.findRootGuid(last) == null);
    try eq(o.revision, o.guid_index.revision.?);
    try eq(0, owner.findRootGuid(first).?);
}

test "a prior capacity refusal does not make transient GUID allocation failures sticky" {
    const source = @import("testing/step_fixture.zig").document("IFC4", &.{
        "#1=IFCGROUP('0000000000000000000001',$,$,$,$);",
    });
    const owner = try reopen(source);
    defer close(owner);
    owner.lock();
    defer owner.unlock();
    const budget = &owner.budget;
    budget.cap = budget.live + 4096;
    budget.refused_capacity = true;
    budget.fail_after = 0;
    try eq(0, owner.findRootGuid("0000000000000000000001").?);
    try expect(budget.refused_capacity);
    try expect(owner.overlay.guid_index.revision == null);
    budget.fail_after = null;
    try eq(0, owner.findRootGuid("0000000000000000000001").?);
    try eq(owner.overlay.revision, owner.overlay.guid_index.revision.?);
    try expect(budget.refused_capacity);
}

test "a pending raw create blocks typed creation, an abort frees its GlobalId" {
    const owner = try newModel(2);
    defer close(owner);
    const o = &owner.overlay;
    const base = owner.base();
    const key = "0000000000000000000001";
    const group = &[_]@import("edit/value.zig").Value{ .{ .string = key }, .omitted, .omitted, .omitted, .omitted };
    try o.begin();
    try eq(1, try o.reserveIds(base, 1));
    _ = try o.create(base, "#1=IFCGROUP('0000000000000000000001',$,$,$,$);");
    try t.expectError(error.DuplicateGlobalId, o.createTyped(base, "IFCGROUP", group));
    try expect(o.pending == null);
    try o.begin();
    const id = try o.createTyped(base, "IFCGROUP", group);
    _ = try o.commit(base);
    try eq(id, try findGuid(owner, key));
}

test "an edit keeps the GUID index only for an owner without a memory cap" {
    const source = @import("testing/step_fixture.zig").document("IFC4", &.{
        "#1=IFCGROUP('0000000000000000000001',$,'a',$,$);",
        "#2=IFCGROUP('0000000000000000000002',$,'b',$,$);",
    });
    for ([_]u64{ 0, 64 * 1024 * 1024 }) |cap| {
        var handle: ?*Owner = null;
        try eq(Status.ok, native.slopifc_native_edit_open_bytes(source.ptr, source.len, &.{ .memory_cap_bytes = cap }, &handle, null));
        const owner = handle.?;
        defer close(owner);
        const o = &owner.overlay;
        try eq(1, try findGuid(owner, "0000000000000000000001"));
        const bytes = o.guid_index.rows.capacity();
        try expect(bytes != 0);
        try o.begin();
        try o.setAttribute(owner.base(), 1, 2, .{ .string = "edited" });
        _ = try o.commit(owner.base());
        try eq(if (cap == 0) bytes else 0, o.guid_index.rows.capacity());
        // A capped pin sees the headroom it had before the lookup existed.
        if (cap != 0) {
            const host = owner.pinHost();
            owner.budget.cap = owner.budget.live + @import("edit/pin.zig").estimateBytes(host);
        }
        const pinned = try owner.acquirePin(null);
        pinned.release();
        try eq(1, try findGuid(owner, "0000000000000000000001"));
    }
}
