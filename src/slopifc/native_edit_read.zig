//! Native translation of the shared committed reader into independently owned results.
const std = @import("std");
const session = @import("native_edit_session.zig");
const common = @import("edit/reader.zig");
const diff = @import("edit/diff.zig");
const semantic = @import("semantic/reader.zig");
const queries = @import("semantic/queries.zig");
const json_wire = @import("semantic/json.zig");
const binary_wire = @import("semantic/binary.zig");
const step_string = @import("parser/step_string.zig");
const lazy = @import("parser/lazy_value.zig");
const Argument = @import("parser/entity_instance.zig").Argument;
const AttrIterator = @import("parser/record_store.zig").AttrIterator;
const c = @import("c_abi.zig");
const ArgumentValue = @import("parser/entity_instance.zig").ArgumentValue;

pub const Query = union(enum) {
    entities: struct { cursor: session.Cursor, limit: u32 },
    find: u64,
    find_guid: []const u8,
    metadata: struct { ids: []const u64, cancellation: ?*session.Cancellation },
    type_counts,
    by_type: struct { name: []const u8, include_subtypes: bool },
    schema,
    open_diagnostics,
    attribute_name: struct { id: u64, index: u32 },
    value: struct { id: u64, path: []align(1) const u32 },
    /// `binary` selects semantic binary format 1 over the JSON v1 batch.
    semantics: struct { ids: []const u64, include_type: bool, cancellation: ?*session.Cancellation, binary: bool = false },
    source_digest,
    diff: diff.Baseline,
};

fn metadata(reader: *const common.Reader, allocator: std.mem.Allocator, slot: u32) !session.ReadRow {
    const type_id = reader.liveType(slot) orelse return error.UnknownEntity;
    const guid: ?[]const u8 = if (reader.rootGuid(slot, type_id)) |payload| guid: {
        if (!step_string.needsDecoding(payload)) break :guid try allocator.dupe(u8, payload);
        break :guid common.decodeText(try allocator.alloc(u8, payload.len), payload);
    } else null;
    return .{
        .id = reader.idAt(slot),
        .slot = slot,
        .type_id = type_id,
        .attribute_count = reader.attrCountAt(slot),
        .type_name = session.Bytes.from(if (reader.file.opaqueTypeName(type_id)) |name|
            try allocator.dupe(u8, name)
        else
            reader.schema.entityName(type_id)),
        // Like the eager ABI, only an absent GlobalId has a null pointer.
        .guid = if (guid) |text| .{ .ptr = if (text.len == 0) "".ptr else text.ptr, .len = text.len } else .{},
    };
}

fn setRows(view: *session.ReadView, rows: []const session.ReadRow) void {
    view.count = rows.len;
    view.rows = if (rows.len == 0) null else rows.ptr;
}

fn setIntegers(view: *session.ReadView, integers: []const u64) void {
    view.count = integers.len;
    view.integers = if (integers.len == 0) null else integers.ptr;
}

/// Compares the entity's type with `name` and its subtypes, like the eager ABI.
pub fn isA(owner: *session.Owner, id: u64, name: []const u8) !bool {
    const reader = owner.committedReader();
    const type_id = reader.liveType(reader.find(id) orelse return error.UnknownEntity) orelse return error.UnknownEntity;
    if (reader.file.opaqueTypeName(type_id)) |opaque_name| return std.ascii.eqlIgnoreCase(opaque_name, name);
    return reader.schema.isA(type_id, reader.schema.entityIndex(name) orelse return false);
}

/// Describes one value like the eager ABI, without its children. The result
/// owns the bytes the descriptor points to; it is null when there are none.
pub fn describeValue(owner: *session.Owner, id: u64, path: []align(1) const u32, out: *c.ValueDescriptor) !?*session.Result {
    const reader = owner.committedReader();
    const slot = reader.find(id) orelse return error.UnknownEntity;
    var bad_step: usize = undefined;
    const value: semantic.Value = .{ .raw = try reader.valueAt(slot, path, &bad_step) };
    var scratch: std.heap.ArenaAllocator = .init(owner.budget.allocator());
    defer scratch.deinit();
    if (value.kind() == .list or value.kind() == .typed) {
        var children = try value.children();
        c.describeValue(@as(ArgumentValue, if (value.typeName()) |name| .{ .typed_wrapper = .{ .name = name, .inner = &.{} } } else .{ .list = &.{} }), out);
        while (try children.next()) |_| out.child_count += 1;
    } else c.describeValue(try value.copy(scratch.allocator(), 0), out);
    if (out.text_len == 0 and out.binary_len == 0) {
        out.text_ptr = null;
        out.binary_ptr = null;
        return null;
    }
    const result = try session.Result.create(7, 0);
    errdefer result.release();
    // A value has text or bytes, never both.
    result.bytes = try session.a.dupe(u8, if (out.text_len != 0) out.text_ptr.?[0..@intCast(out.text_len)] else out.binary_ptr.?[0..@intCast(out.binary_len)]);
    if (out.text_len != 0) out.text_ptr = result.bytes.ptr else out.binary_ptr = result.bytes.ptr;
    return result;
}

pub const MetadataRequest = struct { id: u64, index: usize };

pub fn execute(owner: *session.Owner, query: Query, failed_metadata: *?MetadataRequest) !*session.Result {
    const reader = owner.committedReader();
    const result = try session.Result.create(7, 0);
    errdefer result.release();
    result.read = .{ .arena = .init(session.a), .view = .{ .cursor = owner.cursor() } };
    const owned = &result.read.?;
    const allocator = owned.arena.allocator();
    const view = &owned.view;

    switch (query) {
        .entities => |page| {
            var slot = try page.cursor.check(owner);
            if (page.limit == 0) return error.InvalidArgument;
            // The physical cursor skips inactive append slots, including after undo.
            const bound = owner.overlay.slotHighWater();
            const rows = try allocator.alloc(session.ReadRow, @min(page.limit, bound - slot, reader.count()));
            var count: usize = 0;
            while (slot < bound and count < rows.len) : (slot += 1) {
                const type_id = reader.liveType(slot) orelse continue;
                rows[count] = .{ .id = reader.idAt(slot), .slot = slot, .type_id = type_id };
                count += 1;
            }
            view.cursor.next_slot = if (count == 0) bound else slot;
            setRows(view, rows[0..count]);
        },
        .find => |id| {
            const slot = reader.find(id) orelse return error.UnknownEntity;
            const rows = try allocator.alloc(session.ReadRow, 1);
            rows[0] = try metadata(reader, allocator, slot);
            setRows(view, rows);
        },
        .find_guid => |guid| {
            const slot = owner.findRootGuid(guid) orelse return error.UnknownEntity;
            const rows = try allocator.alloc(session.ReadRow, 1);
            rows[0] = try metadata(reader, allocator, slot);
            setRows(view, rows);
        },
        .metadata => |selection| {
            const rows = try allocator.alloc(session.ReadRow, selection.ids.len);
            for (selection.ids, rows, 0..) |id, *row, index| {
                if (index & 1023 == 0) try session.Cancellation.check(selection.cancellation);
                const slot = reader.find(id) orelse {
                    failed_metadata.* = .{ .id = id, .index = index };
                    return error.UnknownEntity;
                };
                row.* = metadata(reader, allocator, slot) catch |err| {
                    failed_metadata.* = .{ .id = id, .index = index };
                    return err;
                };
            }
            setRows(view, rows);
        },
        .type_counts => {
            const counts = try allocator.alloc(u64, reader.schema.entityCount());
            reader.fillTypeCounts(counts);
            setIntegers(view, counts);
        },
        .by_type => |filter| {
            const known = reader.schema.entityIndex(filter.name);
            const selected = known orelse reader.file.opaqueTypeIndex(filter.name);
            const include_subtypes = known != null and filter.include_subtypes;
            if (selected) |type_id| {
                const ids = try allocator.alloc(u64, reader.typeSelectionCount(type_id, include_subtypes));
                if (!reader.typeSelectionIds(type_id, @intFromBool(include_subtypes), ids)) return error.InconsistentTypeSelection;
                setIntegers(view, ids);
            }
        },
        .schema => owned.setBytes(try allocator.dupe(u8, reader.file.schema())),
        .open_diagnostics => {
            const diagnostics = reader.file.openDiagnostics();
            owned.setBytes(try std.json.Stringify.valueAlloc(allocator, .{
                .opaqueCount = diagnostics.opaque_count,
                .opaqueTypes = diagnostics.opaque_types,
            }, .{}));
        },
        .attribute_name => |attribute| {
            const slot = reader.find(attribute.id) orelse return error.UnknownEntity;
            const type_id = reader.liveType(slot) orelse return error.UnknownEntity;
            if (attribute.index >= reader.attrCountAt(slot)) return error.MissingAttribute;
            if (reader.file.opaqueTypeName(type_id) != null) {
                owned.setBytes("");
            } else {
                const index = std.math.cast(u16, attribute.index) orelse return error.MissingAttribute;
                owned.setBytes(reader.schema.attributeNameAt(type_id, index) orelse return error.MissingAttribute);
            }
        },
        .value => |attribute| {
            const slot = reader.find(attribute.id) orelse return error.UnknownEntity;
            var scratch: std.heap.ArenaAllocator = .init(owner.budget.allocator());
            defer scratch.deinit();
            const value: queries.Value = if (attribute.path.len == 0) record: {
                // One walk: reading each attribute by index starts over at the first.
                var values: std.ArrayList(Argument) = .empty;
                var it = AttrIterator.init(reader.recordAt(slot));
                while (it.next()) |text| {
                    const raw = lazy.scan(text) orelse return error.MissingValue;
                    try values.append(scratch.allocator(), .{ .value = try (semantic.Value{ .raw = raw }).copy(scratch.allocator(), 0) });
                }
                break :record .{ .list = values.items };
            } else single: {
                var bad_step: usize = undefined;
                const raw = try reader.valueAt(slot, attribute.path, &bad_step);
                break :single try (semantic.Value{ .raw = raw }).copy(scratch.allocator(), 0);
            };
            var output: std.Io.Writer.Allocating = .init(allocator);
            defer output.deinit();
            var json: std.json.Stringify = .{ .writer = &output.writer };
            try json_wire.writeValue(&json, value);
            owned.setBytes(try output.toOwnedSlice());
        },
        .semantics => |selection| {
            const context = owner.semanticContext();
            const budget = owner.budget.allocator();
            const options: queries.Options = .{ .include_type = selection.include_type };
            const poller = if (selection.cancellation) |token| token.asPoller() else null;
            var batch = try context.queryCancellable(budget, selection.ids, options, poller);
            defer batch.deinit();
            owned.setBytes(if (selection.binary) try binary_wire.owned(allocator, &batch, poller) else try json_wire.owned(allocator, &batch));
        },
        .source_digest => owned.setBytes(try allocator.dupe(u8, owner.sourceDigest())),
        .diff => |baseline| owned.setBytes(try diff.encode(allocator, owner.base(), &owner.overlay, baseline)),
    }
    result.view.bytes = view.bytes;
    return result;
}
