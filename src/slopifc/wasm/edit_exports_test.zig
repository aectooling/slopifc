const std = @import("std");
const t = std.testing;
const e = @import("edit_exports.zig");
const s = @import("session_exports.zig");
const r = @import("entity_exports.zig");
const types = @import("types.zig");
const helpers = @import("testing.zig");
const fixture = @import("../testing/step_fixture.zig");
const source = fixture.document("IFC4", &.{ "#1=IFCWALL('old',$,$);", "#2=IFCCARTESIANPOINT((1.,2.,3.));" });

fn replace(h: u32, id: u64, text: []const u8) i32 {
    return e.slopifc_wasm_edit_replace_raw(h, id, text.ptr, @intCast(text.len));
}
fn create(h: u32, text: []const u8, row: *u32) i32 {
    return e.slopifc_wasm_edit_create_raw(h, text.ptr, @intCast(text.len), row);
}

test "edit ABI raw publication, sparse slots, summaries, undo/redo and abort" {
    const h = try helpers.openTestModel(source);
    defer _ = s.slopifc_wasm_close(h);
    var rev: u64 = 999;
    var dirty: u32 = 999;
    try t.expectEqual(0, e.slopifc_wasm_edit_revision(h, &rev));
    try t.expectEqual(@as(u64, 0), rev);
    try t.expectEqual(0, e.slopifc_wasm_edit_dirty(h, &dirty));
    try t.expectEqual(@as(u32, 0), dirty);
    try t.expectEqual(0, e.slopifc_wasm_edit_begin(h));
    try t.expectEqual(0, replace(h, 1, "#1=IFCWALL('new',$,$);"));
    var first: u64 = 0;
    try t.expectEqual(0, e.slopifc_wasm_edit_reserve_ids(h, 1, &first));
    try t.expectEqual(@as(u64, 3), first);
    var row: u32 = 0;
    try t.expectEqual(0, create(h, "#3=IFCWALL('created',$,$);", &row));
    try t.expectEqual(@as(u32, 2), row);
    try t.expectEqual(0, e.slopifc_wasm_edit_delete(h, 2));
    // Publication is atomic; staged changes do not leak into reads.
    try t.expectEqualStrings("old", (try helpers.valueAt(h, 0, &.{0})).text.bytes());
    try t.expectEqual(0, e.slopifc_wasm_edit_commit(h, &rev));
    try t.expectEqual(@as(u64, 1), rev);
    var info: types.ModelInfo = .{};
    try t.expectEqual(0, s.slopifc_wasm_model_info(h, &info));
    try t.expectEqual(@as(u32, 2), info.entity_count);
    try t.expectEqual(@as(u32, 3), info.slot_high_water);
    try t.expectEqualStrings("new", (try helpers.valueAt(h, 0, &.{0})).text.bytes());
    try t.expectEqualStrings("created", (try helpers.valueAt(h, 2, &.{0})).text.bytes());
    var id: u64 = 0;
    try t.expectEqual(@backingInt(types.Status.range), r.slopifc_wasm_entity_express_id(h, 1, &id));
    var live: u32 = 99;
    try t.expectEqual(0, r.slopifc_wasm_entity_is_live(h, 0, &live));
    try t.expectEqual(@as(u32, 1), live);
    try t.expectEqual(0, r.slopifc_wasm_entity_is_live(h, 1, &live));
    try t.expectEqual(@as(u32, 0), live);
    try t.expectEqual(0, r.slopifc_wasm_entity_is_live(h, 2, &live));
    try t.expectEqual(@as(u32, 1), live);
    try t.expectEqual(0, r.slopifc_wasm_entity_is_live(h, 3, &live));
    try t.expectEqual(@as(u32, 0), live);
    var summary: types.EditSummary = .{};
    try t.expectEqual(0, e.slopifc_wasm_edit_summary(h, null, 0, &summary));
    try t.expectEqual(@as(u32, 3), summary.touched_count);
    var ids: [4]u64 = @splat(0xfeedface);
    try t.expectEqual(@backingInt(types.Status.range), e.slopifc_wasm_edit_summary(h, &ids, 2, &summary));
    try t.expectEqual(@as(u64, 0xfeedface), ids[0]);
    try t.expectEqual(0, e.slopifc_wasm_edit_summary(h, &ids, 3, &summary));
    try t.expectEqualSlices(u64, &.{ 1, 3, 2 }, ids[0..3]);
    try t.expectEqual(@as(u64, 0xfeedface), ids[3]);
    try t.expectEqual(@as(u32, 3), summary.flags);
    try t.expectEqual(0, e.slopifc_wasm_edit_undo(h, &rev));
    try t.expectEqual(@as(u64, 2), rev);
    try t.expectEqual(@backingInt(types.Status.range), r.slopifc_wasm_entity_express_id(h, 2, &id));
    try t.expectEqual(0, e.slopifc_wasm_edit_redo(h, &rev));
    try t.expectEqual(@as(u64, 3), rev);
    try t.expectEqual(0, e.slopifc_wasm_edit_begin(h));
    try t.expectEqual(0, replace(h, 1, "#1=IFCWALL('abort',$,$);"));
    try t.expectEqual(0, e.slopifc_wasm_edit_abort(h));
    try t.expectEqualStrings("new", (try helpers.valueAt(h, 0, &.{0})).text.bytes());
}

test "edit ABI buffered and pull save acknowledge only successful storage" {
    const h = try helpers.openTestModel(source);
    defer _ = s.slopifc_wasm_close(h);
    var rev: u64 = 0;
    var token: u32 = 0;
    var span: types.Span = .{};
    var dirty: u32 = 0;
    try t.expectEqual(0, e.slopifc_wasm_edit_save_buffered(h, &span, &token));
    try t.expectEqualStrings(source, span.bytes());
    try t.expectEqual(0, e.slopifc_wasm_edit_begin(h));
    try t.expectEqual(0, replace(h, 1, "#1=IFCWALL('saved',$,$);"));
    try t.expectEqual(0, e.slopifc_wasm_edit_commit(h, &rev));
    try t.expect(e.slopifc_wasm_edit_mark_saved(h, token) != 0);
    try t.expectEqual(0, e.slopifc_wasm_edit_save_release(h, token));
    try t.expectEqual(0, e.slopifc_wasm_edit_save_buffered(h, &span, &token));
    try t.expect(std.mem.indexOf(u8, span.bytes(), "'saved'") != null);
    try t.expectEqual(0, e.slopifc_wasm_edit_dirty(h, &dirty));
    try t.expectEqual(@as(u32, 1), dirty);
    try t.expectEqual(0, e.slopifc_wasm_edit_mark_saved(h, token));
    try t.expectEqual(0, e.slopifc_wasm_edit_save_release(h, token));
    try t.expectEqual(0, e.slopifc_wasm_edit_undo(h, &rev));
    try t.expectEqual(0, e.slopifc_wasm_edit_save_begin(h, 7, &token));
    var length: u64 = 0;
    try t.expectEqual(0, e.slopifc_wasm_edit_save_length(h, token, 0, &length));
    try t.expectEqual(@as(u64, source.len), length);
    var output: std.ArrayList(u8) = .empty;
    defer output.deinit(t.allocator);
    while (true) {
        try t.expectEqual(0, e.slopifc_wasm_edit_save_chunk(h, token, &span));
        if (span.len == 0) break;
        try output.appendSlice(t.allocator, span.bytes());
        try t.expect(e.slopifc_wasm_edit_save_chunk(h, token, &span) != 0);
        try t.expectEqual(0, e.slopifc_wasm_edit_save_accept(h, token));
    }
    try t.expectEqualStrings(source, output.items);
    try t.expectEqual(@as(u64, output.items.len), length);
    try t.expectEqual(0, e.slopifc_wasm_edit_dirty(h, &dirty));
    try t.expectEqual(@as(u32, 0), dirty);
    try t.expectEqual(0, e.slopifc_wasm_edit_save_release(h, token));
    try t.expectEqual(0, e.slopifc_wasm_edit_save_begin(h, 7, &token));
    try t.expectEqual(0, e.slopifc_wasm_edit_save_cancel(h, token));
    try t.expect(e.slopifc_wasm_edit_save_chunk(h, token, &span) != 0);
    try t.expectEqual(0, e.slopifc_wasm_edit_save_release(h, token));
}

test "base rows borrow unedited row columns and withdraw them under an overlay" {
    const h = try helpers.openTestModel(source);
    defer _ = s.slopifc_wasm_close(h);
    var rows: r.BaseRows = .{};
    try t.expectEqual(0, r.slopifc_wasm_base_rows(h, &rows));
    try t.expectEqual(@as(u32, 1), rows.available);
    try t.expectEqual(@as(u32, 2), rows.type_ids.len);
    try t.expectEqual(@as(u32, 2), rows.express_ids.len);
    const type_ids: [*]const u16 = @ptrFromInt(@import("memory.zig").addressOf(rows.type_ids.ptr));
    const ids: [*]const u32 = @ptrFromInt(@import("memory.zig").addressOf(rows.express_ids.ptr));
    try t.expectEqualSlices(u32, &.{ 1, 2 }, ids[0..2]);
    for ([_][]const u8{ "IFCWALL", "IFCCARTESIANPOINT" }, 0..) |name, row| {
        var type_id: u32 = 0;
        try t.expectEqual(0, r.slopifc_wasm_type_id_for_name(h, name.ptr, @intCast(name.len), &type_id));
        try t.expectEqual(type_id, type_ids[row]);
    }
    var rev: u64 = 0;
    try t.expectEqual(0, e.slopifc_wasm_edit_begin(h));
    try t.expectEqual(0, replace(h, 1, "#1=IFCWALL('new',$,$);"));
    try t.expectEqual(0, e.slopifc_wasm_edit_commit(h, &rev));
    try t.expectEqual(0, r.slopifc_wasm_base_rows(h, &rows));
    try t.expectEqual(r.BaseRows{}, rows);
}

/// entity_string must agree with entity_value on status, kind and text.
fn expectStringMatchesValue(h: u32, row: u32, attribute: u32) !void {
    const path = [_]u32{attribute};
    var value: types.ValueDescriptor = .{};
    const value_status = r.slopifc_wasm_entity_value(h, row, &path, 1, &value);
    // Decoded text is borrowed until the next call; copy it first.
    var text_buf: [64]u8 = undefined;
    const text = text_buf[0..value.text.len];
    if (value_status == 0) @memcpy(text, value.text.bytes());
    var string: r.EntityString = .{};
    try t.expectEqual(value_status, r.slopifc_wasm_entity_string(h, row, attribute, &string));
    if (value_status != 0) return;
    try t.expectEqual(value.kind, string.kind);
    const lazy = @import("../parser/lazy_value.zig");
    if (value.kind == @backingInt(lazy.Kind.string) or value.kind == @backingInt(lazy.Kind.enum_)) {
        try t.expectEqualStrings(text, string.text.bytes());
    } else try t.expectEqual(types.Span{}, string.text);
}

test "entity string matches entity value on base and overlay rows" {
    const doc = fixture.document("IFC4", &.{
        "#1=IFCWALL('plain',$,'It''s',' padded ','Caf\\X\\E9',#2,'\\X2\\00E9\\X0\\',(#2),.SOLIDWALL.);",
        "#2=IFCCARTESIANPOINT((1.,2.,3.));",
        "#3=IFCWALL('a\\\\b',$,'\\S\\i',$,$,$,$,IFCLABEL('t'),$);",
    });
    const h = try helpers.openTestModel(doc);
    defer _ = s.slopifc_wasm_close(h);
    for (0..10) |attribute| try expectStringMatchesValue(h, 0, @intCast(attribute));
    for (0..2) |attribute| try expectStringMatchesValue(h, 1, @intCast(attribute));
    for (0..10) |attribute| try expectStringMatchesValue(h, 2, @intCast(attribute));
    var string: r.EntityString = .{};
    try t.expectEqual(0, r.slopifc_wasm_entity_string(h, 0, 4, &string));
    try t.expectEqualStrings("Caf\u{e9}", string.text.bytes());
    try t.expectEqual(0, r.slopifc_wasm_entity_string(h, 2, 2, &string));
    try t.expectEqualStrings("\u{e9}", string.text.bytes());
    try t.expectEqual(@backingInt(types.Status.range), r.slopifc_wasm_entity_string(h, 0, 9, &string));
    try t.expect(r.slopifc_wasm_entity_string(h, 9, 0, &string) != 0);

    var rev: u64 = 0;
    try t.expectEqual(0, e.slopifc_wasm_edit_begin(h));
    try t.expectEqual(0, replace(h, 1, "#1=IFCWALL('new''s',$,'plain',$,$,$,$,$,.NOTDEFINED.);"));
    try t.expectEqual(0, e.slopifc_wasm_edit_commit(h, &rev));
    for (0..10) |attribute| try expectStringMatchesValue(h, 0, @intCast(attribute));
    for (0..10) |attribute| try expectStringMatchesValue(h, 2, @intCast(attribute));
    try t.expectEqual(0, r.slopifc_wasm_entity_string(h, 0, 0, &string));
    try t.expectEqualStrings("new's", string.text.bytes());
}

test "base rows omit Express IDs that need u64" {
    const wide = fixture.document("IFC4", &.{ "#1=IFCWALL('a',$,$);", "#5000000000=IFCWALL('b',$,$);" });
    const h = try helpers.openTestModel(wide);
    defer _ = s.slopifc_wasm_close(h);
    var rows: r.BaseRows = .{};
    try t.expectEqual(0, r.slopifc_wasm_base_rows(h, &rows));
    try t.expectEqual(@as(u32, 1), rows.available);
    try t.expectEqual(@as(u32, 2), rows.type_ids.len);
    try t.expectEqual(types.Span{}, rows.express_ids);
}

test "live_prepare_view validates options, origin v2, sealed models and historical views" {
    const live = @import("live_exports.zig");
    const views = @import("view_exports.zig");
    const prepare = @import("prepare_exports.zig");
    const geom_source = @embedFile("../testing/geometry.ifc.txt");
    const flags = prepare.prepare_flag_scope_building | prepare.prepare_flag_subtract_openings | prepare.prepare_flag_coordinate_to_origin;
    const ids = [_]u64{100};
    var batch: u32 = 0;
    const v1: live.LiveOptionsV1 = .{ .version = 1, .scope = 1, .limit_bytes = 0 };

    {
        const h = try helpers.openTestModel(geom_source);
        defer _ = s.slopifc_wasm_close(h);

        // Unknown view handle fails before allocating live state.
        try t.expectEqual(@backingInt(types.Status.invalid_handle), live.slopifc_wasm_edit_live_prepare_view(h, 999, flags, &ids, ids.len, &v1, &batch));

        // Acquire opened view (revision 0), then delete #100 in revision 1.
        var view_id: u32 = 0;
        try t.expectEqual(0, views.slopifc_wasm_edit_view_acquire(h, 2, 0, 0, 0, 12345, &view_id));
        defer _ = views.slopifc_wasm_edit_view_release(h, view_id);

        var rev: u64 = 0;
        try t.expectEqual(0, e.slopifc_wasm_edit_begin(h));
        try t.expectEqual(0, e.slopifc_wasm_edit_delete(h, 100));
        try t.expectEqual(0, e.slopifc_wasm_edit_commit(h, &rev));

        // v2 origin options require prepare_flag_coordinate_to_origin and finite coordinates.
        const OriginOpts = extern struct { options: live.LiveOptionsV1, origin: [3]f64 };
        var v2: OriginOpts = .{ .options = .{ .version = 2, .scope = 1, .limit_bytes = 0 }, .origin = .{ 10.0, -5.0, 2.0 } };
        try t.expectEqual(@backingInt(types.Status.invalid_argument), live.slopifc_wasm_edit_live_prepare_view(h, view_id, prepare.prepare_flag_scope_building, &ids, ids.len, &v2.options, &batch));
        v2.origin[1] = std.math.nan(f64);
        try t.expectEqual(@backingInt(types.Status.invalid_argument), live.slopifc_wasm_edit_live_prepare_view(h, view_id, flags, &ids, ids.len, &v2.options, &batch));
        v2.origin = .{ 10.0, -5.0, 2.0 };

        // Historical view still renders deleted #100 with fixed model origin.
        try t.expectEqual(0, live.slopifc_wasm_edit_live_prepare_view(h, view_id, flags, &ids, ids.len, &v2.options, &batch));
        defer _ = live.slopifc_wasm_edit_live_close_batch(batch);
        var desc: types.RenderDescriptor = .{};
        try t.expectEqual(0, live.slopifc_wasm_edit_live_batch_descriptor(batch, &desc));
        try t.expectEqual(@as(u32, 1), desc.instance_count);
        const origin_ptr: [*]const f64 = @ptrFromInt(@import("memory.zig").addressOf(desc.model_origin.ptr));
        try t.expectEqualSlices(f64, &.{ 10.0, -5.0, 2.0 }, origin_ptr[0..desc.model_origin.len]);

        // Empty expressIDs (non-null pointer with count 0) succeeds with 0 instances.
        var empty_batch: u32 = 0;
        try t.expectEqual(0, live.slopifc_wasm_edit_live_prepare_view(h, view_id, flags, &ids, 0, &v1, &empty_batch));
        defer _ = live.slopifc_wasm_edit_live_close_batch(empty_batch);
        var empty_desc: types.RenderDescriptor = .{};
        try t.expectEqual(0, live.slopifc_wasm_edit_live_batch_descriptor(empty_batch, &empty_desc));
        try t.expectEqual(@as(u32, 0), empty_desc.instance_count);
    }

    // Sealed model rejects prepare_view with invalid_state.
    const sealed = try helpers.openTestModel(geom_source);
    defer _ = s.slopifc_wasm_close(sealed);
    try t.expectEqual(0, prepare.slopifc_wasm_prepare(sealed, prepare.prepare_flag_metadata));
    try t.expectEqual(@backingInt(types.Status.invalid_state), live.slopifc_wasm_edit_live_prepare_view(sealed, 1, flags, &ids, ids.len, &v1, &batch));
}

test "failed eager slopifc_wasm_edit_prepare reclaims unpublished index runs" {
    const models = @import("model.zig");
    const h = try helpers.openTestModel(source);
    defer _ = s.slopifc_wasm_close(h);
    // Ensure edit_abi exists (so prepare takes the prepared_index branch), then fail prepare under tight cap.
    try t.expectEqual(0, e.slopifc_wasm_edit_index_release(h));
    try t.expectEqual(@backingInt(types.Status.out_of_memory), e.slopifc_wasm_edit_prepare(h, 65536));
    const model = models.active.?;
    const prepared = &model.edit_abi.?.prepared_index.?;
    try t.expect(prepared.index == null);
    try t.expectEqual(@as(usize, 0), prepared.arena.chunks.items.len);
    try t.expectEqual(@as(usize, 0), prepared.arena.retainedBytes());
}

test "live curve quality override works across states without mutating prepare quality" {
    const live = @import("live_exports.zig");
    const models = @import("model.zig");
    const prepare = @import("prepare_exports.zig");
    const geom_source = @embedFile("../testing/geometry.ifc.txt");

    // Open model: live curve quality does not block metadata-only prepare().
    {
        const h = try helpers.openTestModel(geom_source);
        defer _ = s.slopifc_wasm_close(h);

        try t.expectEqual(@backingInt(types.Status.invalid_argument), live.slopifc_wasm_edit_live_curve_quality(h, 3, 0, 0, 0));
        try t.expectEqual(@backingInt(types.Status.invalid_argument), live.slopifc_wasm_edit_live_curve_quality(h, 1, 0, 0.35, 64));
        try t.expectEqual(0, live.slopifc_wasm_edit_live_curve_quality(h, 1, 0.0005, 0.35, 4096));
        const model = models.active.?;
        try t.expect(model.curve_quality_options == null);
        const state = live.liveOf(model.edit_abi.?).?;
        try t.expectEqual(@as(f64, 0.0005), live.curveQuality(model, state).?.chord_error_metres);

        // Metadata-only prepare still succeeds because model.curve_quality_options is untouched.
        try t.expectEqual(0, prepare.slopifc_wasm_prepare(h, prepare.prepare_flag_metadata));

        // While sealed, live curve quality can switch to legacy (0), adaptive (1), or inherit (2).
        try t.expectEqual(0, live.slopifc_wasm_edit_live_curve_quality(h, 0, 0, 0, 0));
        try t.expect(live.curveQuality(model, state) == null);
        try t.expectEqual(0, live.slopifc_wasm_edit_live_curve_quality(h, 1, 0.002, 0.2, 128));
        try t.expectEqual(@as(f64, 0.002), live.curveQuality(model, state).?.chord_error_metres);
        try t.expectEqual(0, live.slopifc_wasm_edit_live_curve_quality(h, 2, 0, 0, 0));
        try t.expect(live.curveQuality(model, state) == null);
    }

    // prepare() curve quality is preserved across slopifc_wasm_edit_enter().
    {
        const h = try helpers.openTestModel(geom_source);
        defer _ = s.slopifc_wasm_close(h);
        const flags = prepare.prepare_flag_render | prepare.prepare_flag_scope_building | prepare.prepare_flag_coordinate_to_origin;
        try t.expectEqual(0, prepare.slopifc_wasm_curve_quality(h, 0.0005, 0.35, 4096));
        try t.expectEqual(0, prepare.slopifc_wasm_prepare(h, flags));
        try t.expectEqual(0, prepare.slopifc_wasm_edit_enter(h, 0));
        const model = models.active.?;
        try t.expectEqual(@as(f64, 0.0005), model.curve_quality_options.?.chord_error_metres);
        try t.expectEqual(0, live.slopifc_wasm_edit_live_curve_quality(h, 0, 0, 0, 0));
        const state = live.liveOf(model.edit_abi.?).?;
        try t.expect(live.curveQuality(model, state) == null);
        try t.expectEqual(0, live.slopifc_wasm_edit_live_curve_quality(h, 2, 0, 0, 0));
        try t.expectEqual(@as(f64, 0.0005), live.curveQuality(model, state).?.chord_error_metres);
    }
}

test "product removal v2 reports nested ports and cascades only on request" {
    const author = @import("authoring_exports.zig");
    const mem = @import("memory.zig");
    const values = @import("../edit/value.zig");
    const h = try helpers.openTestModel(fixture.document("IFC4", &.{
        "#1=IFCPIPESEGMENT('0Yj$4Ad$L9QuMOSyGoOAgE',$,'Pipe',$,$,$,$,$,.RIGIDSEGMENT.);",
        "#2=IFCDISTRIBUTIONPORT('2Ab$4Ad$L9QuMOSyGoOAgE',$,'Inlet',$,$,$,$,.SINK.,.PIPE.,.CHEMICAL.);",
        "#3=IFCRELNESTS('1Ab$4Ad$L9QuMOSyGoOAgE',$,$,$,#1,(#2));",
    }));
    defer _ = s.slopifc_wasm_close(h);
    const input = try values.encode(t.allocator, .{ .list = &.{.{ .ref = 1 }} });
    defer t.allocator.free(input);
    const len: u32 = @intCast(input.len);
    var out: [518]u32 align(8) = @splat(123);
    try t.expectEqual(0, author.slopifc_wasm_edit_remove_products(h, input.ptr, len, 1, @ptrCast(&out)));
    try t.expectEqual(2, out[0]);
    try t.expectEqual(123, out[516]); // Original preview ends at byte 2064.
    const remove = author.slopifc_wasm_edit_remove_products_v2;
    try t.expect(remove(h, input.ptr, len, 0, 1, null) != 0);
    try t.expect(remove(h, input.ptr, len, 0, 2, @ptrCast(&out)) != 0);
    var revision: u64 = undefined;
    for (0..2) |cascade| {
        for ([_]u32{ 1, 0 }) |preview| {
            try t.expectEqual(0, remove(h, input.ptr, len, preview, @intCast(cascade), @ptrCast(&out)));
            if (preview == 1) try t.expectEqual(2 + cascade, out[0]);
            if (cascade == 0) {
                try t.expectEqual(1, out[517]);
                const ids: [*]u64 = @ptrFromInt(mem.addressOf(out[516]));
                defer mem.abi_allocator.free(ids[0..out[517]]);
                try t.expectEqual(2, ids[0]);
            } else try t.expectEqualSlices(u32, &.{ 0, 0 }, out[516..]);
            try t.expectEqual(0, e.slopifc_wasm_edit_revision(h, &revision));
            try t.expectEqual(2 * cascade + 1 - preview, revision);
        }
        try t.expectEqual(0, e.slopifc_wasm_edit_undo(h, &revision));
    }
}
