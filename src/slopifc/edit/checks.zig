//! Cheap schema checks on encoded records; full validation remains explicit.
const std = @import("std");
const cold_host = @import("cold_host.zig").edit_cold_dependencies;
const edit = cold_host.overlay;
const values = cold_host.value;
const lazy = cold_host.parser_lazy_value;
const step = cold_host.parser_step_tokenizer;
const Tokenizer = step.Tokenizer;
const metadata = cold_host.schema_metadata;
const AttrIterator = cold_host.parser_record_store.AttrIterator;
/// `schema.entityIndex(name)`, resolved at compile time for each schema.
pub fn entityTypeOf(schema: metadata.Schema, comptime name: []const u8) ?u16 {
    return switch (schema) {
        inline else => |s| comptime blk: {
            @setEvalBranchQuota(10_000);
            break :blk s.entityIndex(name);
        },
    };
}
pub const Reason = enum { abstract_type, argument_count, derived_required, derived_forbidden, required_attribute, value_kind, property_type_change, missing_reference, missing_entity, attribute_index, invalid_value, invalid_statement, unknown_type, wrong_entity_type, product_not_owner, owner_history_required, duplicate_property, ambiguous_occurrence_set, entity_not_editable, inherited_property_set, type_not_owner, required_inverse, duplicate_global_id };
pub const RequiredInverse = struct {
    entity: u64,
    former_holder: u64,
    attribute_name: []const u8,
    /// A surviving record that keeps `entity` alive. Fillings are reported as
    /// the product, not the placements between it and `entity`.
    blocking_holder: ?u64 = null,
    /// Context for a filling blocker: the retained placement through which
    /// `blocking_holder` reaches `entity`, when it is not `entity` itself.
    blocking_via: ?u64 = null,
};
pub const Failure = struct {
    entity: u64,
    attribute: ?u32 = null,
    reason: Reason,
    referenced_id: ?u64 = null,
    cause: ?anyerror = null,
    record_arity: ?u32 = null,
    schema_arity: ?u32 = null,
    use_raw_replace: bool = false,
    entity_type: ?[]const u8 = null,
    attribute_name: ?[]const u8 = null,
    expected_kind: ?[]const u8 = null,
    received_kind: ?[]const u8 = null,
    received_buf: [64]u8 = undefined,
    received_len: u8 = 0,
    expected_type: ?[]const u8 = null,
    requested_attribute: ?u32 = null,
    requested_attribute_name: ?[]const u8 = null,
    filter_index: ?usize = null,
    blocking_id: ?u64 = null,
    pub fn setReceivedText(self: *Failure, text: []const u8) void {
        const n = @min(text.len, self.received_buf.len);
        @memcpy(self.received_buf[0..n], text[0..n]);
        self.received_len = @intCast(n);
        self.received_kind = null;
    }
    pub fn receivedKindText(self: *const Failure) ?[]const u8 {
        if (self.received_len != 0) return self.received_buf[0..self.received_len];
        return self.received_kind;
    }
    pub fn format(self: Failure, w: *std.Io.Writer) std.Io.Writer.Error!void {
        if (self.filter_index) |index| try w.print("type filter index {d}", .{index}) else try w.print("entity #{d}", .{self.entity});
        if (self.attribute) |i| try w.print(" attribute {d}", .{i});
        if (self.record_arity) |n| {
            try w.print(": record arity {d} does not match schema {d}", .{ n, self.schema_arity.? });
            if (self.use_raw_replace) try w.writeAll("; use raw replace");
        } else {
            try w.print(": {s}", .{@tagName(self.reason)});
            if (self.referenced_id) |id| try w.print(" #{d}", .{id});
            if (self.blocking_id) |id| try w.print(", blocked by #{d}", .{id});
            if (self.cause) |cause| try w.print(" ({s})", .{@errorName(cause)});
        }
    }
};
pub fn fail(o: *edit.EditOverlay, entity: u64, attr: ?u32, reason: Reason) error{WriteCheckFailed} {
    o.last_write_failure = .{ .entity = entity, .attribute = attr, .reason = reason };
    return error.WriteCheckFailed;
}

/// Opaque types are readable, but every mutation target must be schema-editable.
pub fn requireEditableType(base: edit.Base, type_id: u16) error{OpaqueEntityNotEditable}!void {
    if (base.store.opaqueTypeName(type_id) != null) return error.OpaqueEntityNotEditable;
}
pub fn rowForId(o: *edit.EditOverlay, base: edit.Base, id: u64) !?u32 {
    if (o.pending) |p| if (p.created_by_id.get(id)) |row| return if (o.stagedState(base, row).live()) row else null;
    if (o.appendedRow(id)) |row| return if (o.stagedState(base, row).live()) row else null;
    if (id > base.store.max_express_id) return null;
    const row = base.baseRowForId(id) orelse return null;
    return if (o.stagedState(base, row).live()) row else null;
}
/// Widths are in characters, not STEP bytes. Typed writes use canonical
/// escapes. All current bounded IFC strings fit in 255 Unicode scalars.
fn stringFits(node: metadata.validation_types.Node, payload: []const u8) bool {
    const vt = metadata.validation_types;
    if (node.flags & vt.width == 0) return true;
    const limit: usize = @intCast(node.upper);
    const fixed = node.flags & vt.fixed != 0;
    if (!fixed and payload.len <= limit) return true;
    var buffer: [255 * 4]u8 = undefined;
    const utf8 = cold_host.parser_step_string.decodeStringPayloadBounded(payload, &buffer) catch return false;
    const count = std.unicode.utf8CountCodepoints(utf8) catch return false;
    return if (fixed) count == limit else count <= limit;
}

pub fn kindMatches(schema: metadata.Schema, node: metadata.validation_types.Node, value: lazy.Value, depth: usize) bool {
    if (depth > values.max_depth) return false;
    if (value.kind == .derived or value.kind == .omitted) return false;
    return switch (node.kind) {
        .unsupported => true,
        .integer => value.kind == .integer,
        .number => value.kind == .integer or value.kind == .real,
        .string => value.kind == .string and stringFits(node, value.payload),
        .binary => value.kind == .binary,
        .boolean => value.kind == .enum_ and (std.ascii.eqlIgnoreCase(value.payload, "T") or std.ascii.eqlIgnoreCase(value.payload, "F")),
        .logical => value.kind == .enum_ and (std.ascii.eqlIgnoreCase(value.payload, "T") or std.ascii.eqlIgnoreCase(value.payload, "F") or std.ascii.eqlIgnoreCase(value.payload, "U")),
        .enumeration => value.kind == .enum_ and schema.validationTable().enumContains(node, value.payload),
        .entity => value.kind == .ref,
        .select => blk: {
            if (value.kind == .ref) break :blk true; // Resolved on publish.
            if (value.kind != .typed) break :blk false;
            const table = schema.validationTable();
            const member = table.node(table.selectMember(node, value.payload) orelse break :blk false);
            if (member.kind == .entity) break :blk false;
            var children = lazy.ElementIterator.init(value.inner);
            const child = lazy.scan(children.next() orelse break :blk false) orelse break :blk false;
            break :blk children.next() == null and kindMatches(schema, member, child, depth + 1);
        },
        .list, .set, .bag, .array => blk: {
            if (value.kind != .list) break :blk false;
            var it = lazy.ElementIterator.init(value.inner);
            while (it.next()) |raw| {
                const child = lazy.scan(raw) orelse break :blk false;
                if (child.kind == .omitted and node.flags & metadata.validation_types.optional_element != 0) continue;
                if (!kindMatches(schema, schema.validationTable().node(node.target), child, depth + 1)) break :blk false;
            }
            break :blk true;
        },
    };
}
fn unknown(o: *edit.EditOverlay, id: u64) error{UnknownType} {
    o.last_write_failure = .{ .entity = id, .reason = .unknown_type, .cause = error.UnknownType };
    return error.UnknownType;
}
fn arity(o: *edit.EditOverlay, id: u64, index: ?u32, actual: u32, expected: u32, repair: bool) error{WriteCheckFailed} {
    o.last_write_failure = .{ .entity = id, .attribute = index, .reason = .argument_count, .record_arity = actual, .schema_arity = expected, .use_raw_replace = repair };
    return error.WriteCheckFailed;
}
fn attribute(o: *edit.EditOverlay, base: edit.Base, id: u64, t: u16, i: u16, v: lazy.Value) !void {
    errdefer if (o.last_write_failure) |*detail| {
        detail.entity_type = base.schema.entityName(t);
        detail.attribute_name = base.schema.attributeNameAt(t, i);
        detail.expected_type = base.schema.attributeTypeNameAt(t, i);
        const expected_node = base.schema.validationTable().node(base.schema.validationTypeAt(t, i));
        if (detail.expected_kind == null) detail.expected_kind = @tagName(expected_node.kind);
        if (detail.received_kind == null and detail.received_len == 0) {
            if (expected_node.kind == .enumeration and v.kind == .enum_) {
                detail.setReceivedText(v.text);
            } else {
                detail.received_kind = if (v.kind == .enum_) "enumeration" else @tagName(v.kind);
            }
        }
    };
    const derived = i < 64 and (base.schema.derivedSlotMask(t) & (@as(u64, 1) << @intCast(i))) != 0;
    if (derived) {
        if (v.kind != .derived) return fail(o, id, i, .derived_required);
        return;
    }
    if (v.kind == .derived) return fail(o, id, i, .derived_forbidden);
    if (v.kind == .omitted) {
        if (!base.schema.attributeOptionalAt(t, i)) return fail(o, id, i, .required_attribute);
        return;
    }
    const node = base.schema.validationTable().node(base.schema.validationTypeAt(t, i));
    if (!kindMatches(base.schema, node, v, 0)) return fail(o, id, i, .value_kind);
}
pub fn record(o: *edit.EditOverlay, base: edit.Base, id: u64, type_id: ?u16, text: []const u8) !void {
    const t = type_id orelse {
        if (base.schemaBound()) return unknown(o, id);
        return;
    };
    if (base.schema.isAbstract(t)) {
        const err = fail(o, id, null, .abstract_type);
        o.last_write_failure.?.entity_type = base.schema.entityName(t);
        return err;
    }
    const actual = edit.EditOverlay.attrCount(text);
    const expected = base.schema.totalAttributeCount(t);
    if (actual != expected) {
        const err = arity(o, id, null, actual, expected, false);
        o.last_write_failure.?.entity_type = base.schema.entityName(t);
        return err;
    }
    var it = AttrIterator.init(text);
    var i: u16 = 0;
    while (it.next()) |raw| : (i += 1) try attribute(o, base, id, t, i, lazy.scan(raw) orelse return fail(o, id, i, .invalid_value));
}
fn missing(o: *edit.EditOverlay, base: edit.Base, id: u64, attr: ?u32, target: u64) error{WriteCheckFailed} {
    o.last_write_failure = .{ .entity = id, .attribute = attr, .reason = .missing_reference };
    o.last_write_failure.?.referenced_id = target;
    if (base.schemaBound()) {
        if (rowForId(o, base, id) catch null) |row| {
            const t = o.stagedState(base, row).record.type_id;
            if (t != edit.unknown_type) {
                o.last_write_failure.?.entity_type = base.schema.entityName(t);
                if (attr) |i| if (i < base.schema.totalAttributeCount(t)) {
                    o.last_write_failure.?.attribute_name = base.schema.attributeNameAt(t, @intCast(i));
                    o.last_write_failure.?.expected_kind = "existing entity reference";
                    o.last_write_failure.?.received_kind = "missing entity reference";
                };
            }
        }
    }
    return error.WriteCheckFailed;
}
/// A repair may retain a dangling ID from this same committed record. Consult
/// committed state, never the pending log: another staged write is not evidence
/// that the ID was already present. A create has no committed source to inherit.
fn inheritedDangling(o: *const edit.EditOverlay, base: edit.Base, row: u32, target: u64) bool {
    const previous = o.state(base, row);
    if (previous != .record) return false;
    // A target deleted by this transaction is a new problem, not an inherited
    // dangling reference. Keep the existing deleted-target refusal.
    if (o.appendedRow(target) != null) return false;
    if (base.baseRowForId(target)) |target_row| if (o.state(base, target_row).live()) return false;
    return references(o.bytes(base, previous.record), target);
}

fn references(bytes: []const u8, target: u64) bool {
    var tokens = Tokenizer.init(bytes);
    while (true) switch (tokens.next() catch return false) {
        .ref_ => |digits| {
            const id = step.parseU64Decimal(digits) orelse continue;
            if (id == target) return true;
        },
        .eof => return false,
        else => {},
    };
}
/// Compare STEP tokens so trivia cannot turn an inherited reference into a new
/// one. Compare the whole value in order, including aggregate delimiters.
noinline fn sameParameter(a: []const u8, b: []const u8) bool {
    if (std.mem.eql(u8, a, b)) return true;
    var left = Tokenizer.init(a);
    var right = Tokenizer.init(b);
    while (true) {
        const x = left.next() catch return false;
        const y = right.next() catch return false;
        if (std.meta.activeTag(x) != std.meta.activeTag(y)) return false;
        switch (x) {
            .eof => return true,
            .ref_ => |digits| {
                const id = step.parseU64Decimal(digits) orelse return false;
                if (step.parseU64Decimal(y.ref_) != id) return false;
            },
            inline .keyword, .enum_ => |name, tag| if (!std.ascii.eqlIgnoreCase(name, @field(y, @tagName(tag)))) return false,
            inline .integer, .real, .string, .binary => |text, tag| if (!std.mem.eql(u8, text, @field(y, @tagName(tag)))) return false,
            else => {},
        }
    }
}

/// A forward reference can only be checked against the final staged graph.
/// Aggregates constrain every referenced element to the same declared type.
fn acceptsReference(schema: metadata.Schema, id: ?u16, actual: u16) bool {
    const table = schema.validationTable();
    const node = table.node(id);
    switch (node.kind) {
        .entity => return schema.isA(actual, node.target),
        .select => {
            for (table.selectMembers(node)) |member| {
                const alternative = table.node(table.select_alternatives[member].type_id);
                if (alternative.kind == .entity and schema.isA(actual, alternative.target)) return true;
            }
            return false;
        },
        .list, .set, .array, .bag => return acceptsReference(schema, node.target, actual),
        else => return true,
    }
}

pub fn deferred(o: *edit.EditOverlay, base: edit.Base) !void {
    const p = &o.pending.?;
    var checked = p.checked.iterator();
    while (checked.next()) |item| {
        if (item.value_ptr.mode == .constructed_valid) continue;
        const row = item.key_ptr.*;
        const current = o.stagedState(base, row);
        if (!current.live()) continue;
        const text = o.bytes(base, current.record);
        var attrs = AttrIterator.init(text);
        var i: u32 = 0;
        while (attrs.next()) |raw| : (i += 1) {
            if (item.value_ptr.mode == .attributes) {
                const changed = p.attribute_changes.get(edit.EditOverlay.attributeKey(row, i)) orelse continue;
                if (changed < item.value_ptr.first_attribute_change) continue;
            }
            var inherits_opaque = false;
            var tokens = Tokenizer.initStrict(raw);
            while (true) switch (try tokens.next()) {
                .ref_ => |digits| {
                    // References have already passed strict STEP validation.
                    // Reuse that decimal parser without adding edit callers to
                    // the immutable store's std.fmt.parseInt(u64) instance.
                    const target = step.parseU64Decimal(digits) orelse return error.ValueOutOfRange;
                    if (try rowForId(o, base, target)) |target_row| {
                        const actual = o.stagedState(base, target_row).record.type_id;
                        const opaque_name = base.store.opaqueTypeName(actual);
                        // In attributes mode the changed-column filter above
                        // leaves unrelated legacy reference defects untouched.
                        const typed = item.value_ptr.typed_create or item.value_ptr.mode == .attributes;
                        if (typed and base.schemaBound() and opaque_name == null and actual != edit.unknown_type and
                            !acceptsReference(base.schema, base.schema.validationTypeAt(current.record.type_id, @intCast(i)), actual))
                        {
                            const t = current.record.type_id;
                            o.last_write_failure = .{
                                .entity = o.idAt(base, row),
                                .attribute = i,
                                .referenced_id = target,
                                .reason = .wrong_entity_type,
                                .entity_type = base.schema.entityName(t),
                                .attribute_name = base.schema.attributeNameAt(t, @intCast(i)),
                                .expected_type = base.schema.attributeTypeNameAt(t, @intCast(i)),
                                .received_kind = base.schema.entityName(actual),
                            };
                            return error.WriteCheckFailed;
                        }
                        if (!inherits_opaque and opaque_name != null and
                            i < base.schema.totalAttributeCount(current.record.type_id) and
                            constrainsReference(base.schema.validationTable(), base.schema.validationTypeAt(current.record.type_id, @intCast(i))))
                        {
                            const original = o.state(base, row);
                            inherits_opaque = original.live() and original.record.type_id == current.record.type_id and
                                sameParameter(edit.EditOverlay.attr(o.bytes(base, original.record), i) orelse "", raw);
                            if (!inherits_opaque) {
                                o.last_write_failure = .{ .entity = o.idAt(base, row), .attribute = i, .referenced_id = target, .reason = .wrong_entity_type };
                                return error.WriteCheckFailed;
                            }
                        }
                    } else if (!inheritedDangling(o, base, row, target))
                        return missing(o, base, o.idAt(base, row), i, target);
                },
                .eof => break,
                else => {},
            };
        }
    }
    var ids = p.host_ids.keyIterator();
    while (ids.next()) |id| {
        if (try rowForId(o, base, id.*) == null) return missing(o, base, 0, null, id.*);
    }
}

fn constrainsReference(table: metadata.validation_types.Table, id: ?u16) bool {
    const node = table.node(id);
    return switch (node.kind) {
        .entity, .select => true,
        .list, .set, .array, .bag => constrainsReference(table, node.target),
        else => false,
    };
}

fn statement(a: std.mem.Allocator, base: edit.Base, id: u64, name: []const u8, vs: []const values.Value) ![]u8 {
    if (!values.identifier(name)) return error.InvalidIdentifier;
    for (vs) |v| try values.validate(v, 0);
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    writeStatement(&out.writer, base, id, name, vs) catch |err| return if (err == error.WriteFailed) error.OutOfMemory else err;
    return out.toOwnedSlice();
}
fn writeStatement(w: *std.Io.Writer, base: edit.Base, id: u64, name: []const u8, vs: []const values.Value) !void {
    try w.print("#{d}=", .{id});
    for (name) |c| try w.writeByte(std.ascii.toUpper(c));
    // Attribute parentheses do not consume the value nesting budget.
    try w.writeByte('(');
    const entity_type = if (base.schemaBound()) base.entityType(name) else null;
    const table = base.schema.validationTable();
    for (vs, 0..) |v, i| {
        if (i != 0) try w.writeByte(',');
        if (entity_type != null and i < base.schema.totalAttributeCount(entity_type.?)) {
            try values.writeStepWithType(v, w, table, table.node(base.schema.validationTypeAt(entity_type.?, @intCast(i))));
        } else try values.writeStep(v, w);
    }
    try w.writeAll(");");
}
/// Property batches track their own minted set and check it against the
/// reference index at flush. Public typed creates always check immediately.
const GuidCheck = enum { immediate, property_batch };
pub fn create(comptime guid_check: GuidCheck, o: *edit.EditOverlay, base: edit.Base, name: []const u8, vs: []const values.Value) !u64 {
    if (o.pending == null) return error.NoTransaction;
    errdefer o.abort();
    const id = try o.reserveIds(base, 1);
    _ = try createAt(guid_check, o, base, id, name, vs);
    return id;
}
/// Fill an existing reservation, allowing mutually/forward-referencing creates.
pub fn createAt(comptime guid_check: GuidCheck, o: *edit.EditOverlay, base: edit.Base, id: u64, name: []const u8, vs: []const values.Value) !u32 {
    if (o.pending == null) return error.NoTransaction;
    errdefer o.abort();
    for (vs, 0..) |v, i| values.validate(v, 0) catch |err| {
        o.last_write_failure = .{ .entity = id, .attribute = @intCast(i), .reason = .invalid_value, .cause = err };
        return err;
    };
    const text = statement(o.allocator, base, id, name, vs) catch |err| {
        o.last_write_failure = .{ .entity = id, .reason = .invalid_value, .cause = err };
        return err;
    };
    defer o.allocator.free(text);
    const type_id = base.entityType(name);
    try record(o, base, id, type_id, text);
    const row = try o.create(base, text);
    // Once warm, consume trailing non-root creates too so a mixed append
    // batch can keep the map across publication.
    if (type_id) |t| if (guid_check == .immediate and (o.guid_index.revision == o.revision or base.schema.hasGlobalId(t))) {
        if (try o.guid_index.checkCreate(o, base)) |guid| {
            o.last_write_failure = .{
                .entity = id,
                .entity_type = base.schema.entityName(t),
                .attribute = 0,
                .attribute_name = "GlobalId",
                .reason = .duplicate_global_id,
                .expected_kind = "unique GlobalId",
            };
            o.last_write_failure.?.setReceivedText(&guid);
            return error.DuplicateGlobalId;
        }
    };
    o.pending.?.checked.getPtr(row).?.typed_create = true;
    return row;
}
pub fn set(o: *edit.EditOverlay, base: edit.Base, id: u64, index: u32, value: values.Value) !void {
    return setWithValueType(o, base, id, index, value, null);
}
pub fn setWithValueType(o: *edit.EditOverlay, base: edit.Base, id: u64, index: u32, value: values.Value, value_type: ?[]const u8) !void {
    return setImpl(o, base, id, index, value, value_type) catch |err| return if (err == error.WriteFailed) error.OutOfMemory else err;
}
fn setImpl(o: *edit.EditOverlay, base: edit.Base, id: u64, index: u32, value: values.Value, value_type: ?[]const u8) !void {
    if (o.pending == null) return error.NoTransaction;
    errdefer o.abort();
    const row = try rowForId(o, base, id) orelse return fail(o, id, index, .missing_entity);
    edit.EditOverlay.requireSimpleBase(base, row) catch |err| {
        if (err == error.ComplexEntityNotEditable) return fail(o, id, null, .entity_not_editable);
        if (err == error.OpaqueEntityNotEditable) {
            o.last_write_failure = .{ .entity = id, .reason = .entity_not_editable, .entity_type = base.store.typeAt(row) };
        }
        return err;
    };
    const current = o.stagedState(base, row).record;
    const body = o.bytes(base, current);
    // Base record slices include inter-record trivia. The writer already
    // preserves that suffix; copying it into the overlay would duplicate it.
    const old = if (current.handle == .base) body[0..try cold_host.writer.statementEnd(body)] else body;
    const known = base.schemaBound() and current.type_id != edit.unknown_type;
    errdefer if (known) {
        if (o.last_write_failure) |*detail| {
            detail.entity_type = base.schema.entityName(current.type_id);
            if (detail.attribute) |i| if (i < base.schema.totalAttributeCount(current.type_id)) {
                detail.attribute_name = base.schema.attributeNameAt(current.type_id, @intCast(i));
            };
        }
    };
    // Single forward scan finds total attribute count and the target slot.
    var actual: u32 = 0;
    var target_attr: ?[]const u8 = null;
    {
        var it = AttrIterator.init(old);
        while (it.next()) |raw_attr| : (actual += 1) {
            if (actual == index) target_attr = std.mem.trim(u8, raw_attr, " \t\r\n");
        }
    }
    const expected = if (known) base.schema.totalAttributeCount(current.type_id) else actual;
    if (index >= expected) return fail(o, id, index, .attribute_index);
    // An absent optional slot already denotes $. Do not author a new tuple,
    // burn history, or inspect unrelated gaps for a semantic no-op.
    if (index >= actual and value == .omitted and known and base.schema.attributeOptionalAt(current.type_id, @intCast(index)) and
        !(index < 64 and base.schema.derivedSlotMask(current.type_id) & (@as(u64, 1) << @intCast(index)) != 0)) return;
    if (known and index == 2 and current.type_id == entityTypeOf(base.schema, "IFCPROPERTYSINGLEVALUE") and value == .typed) {
        if (value_type) |explicit| {
            if (!std.ascii.eqlIgnoreCase(explicit, value.typed.name)) return fail(o, id, index, .value_kind);
        } else if (target_attr) |raw| {
            if (lazy.scan(raw)) |staged| {
                var previous = staged;
                // Clearing and then setting within one atomic batch must not
                // erase the committed wrapper's conversion guard.
                const committed = o.state(base, row);
                if (previous.kind == .omitted and committed == .record) {
                    if (edit.EditOverlay.attr(o.bytes(base, committed.record), index)) |original| {
                        previous = lazy.scan(original) orelse staged;
                    }
                }
                if (previous.kind == .typed and !std.ascii.eqlIgnoreCase(previous.payload, value.typed.name)) {
                    const err = fail(o, id, index, .property_type_change);
                    o.last_write_failure.?.expected_kind = previous.payload;
                    o.last_write_failure.?.received_kind = @tagName(value.typed.value.*);
                    return err;
                }
            }
        }
    }
    const table = base.schema.validationTable();
    const scratch = if (value == .string and value.string.len >= 32 * 1024) cold_host.memory.exactAllocator(o.allocator) else o.allocator;
    var encoded: ?[]u8 = (if (known) values.stepAllocWithType(scratch, value, table, table.node(base.schema.validationTypeAt(current.type_id, @intCast(index)))) else values.stepAlloc(scratch, value)) catch |err| {
        o.last_write_failure = .{ .entity = id, .attribute = index, .reason = .invalid_value, .cause = err };
        return err;
    };
    defer if (encoded) |buf| scratch.free(buf);
    if (known) try attribute(o, base, id, current.type_id, @intCast(index), lazy.scan(encoded.?).?);
    if (target_attr) |attr| {
        // Preserve existing prefixes and vendor extension arguments verbatim.
        // On a mismatched layout, do not guess at an implausible slot.
        if (known and actual != expected) {
            const previous = lazy.scan(attr) orelse return arity(o, id, index, actual, expected, true);
            if (previous.kind != .omitted and previous.kind != .derived and
                !kindMatches(base.schema, base.schema.validationTable().node(base.schema.validationTypeAt(current.type_id, @intCast(index))), previous, 0))
                return arity(o, id, index, actual, expected, true);
        }
        if (std.mem.eql(u8, attr, encoded.?)) return;
        const start = @intFromPtr(attr.ptr) - @intFromPtr(old.ptr);
        const text = try std.mem.concat(scratch, u8, &.{ old[0..start], encoded.?, old[start + attr.len ..] });
        defer scratch.free(text);
        // Release `encoded` before `replaceAttribute` allocates the arena body
        // chunk so large edits never hold encoded + text + arena simultaneously.
        scratch.free(encoded.?);
        encoded = null;
        try o.replaceAttribute(base, row, text, index);
        return;
    }
    // Changing arity authors a new shape. Complete the schema tuple so the
    // validator sees no new argument-count defect; never invent required data.
    var out: std.Io.Writer.Allocating = .init(o.allocator);
    defer out.deinit();
    var it = AttrIterator.init(old);
    while (it.next()) |_| {}
    const close = if (actual == 0) it.pos else it.pos - 1;
    try out.writer.writeAll(old[0..close]);
    for (actual..expected) |i| {
        if (i != 0) try out.writer.writeByte(',');
        if (i == index) {
            try out.writer.writeAll(encoded.?);
            scratch.free(encoded.?);
            encoded = null;
        } else {
            const derived = i < 64 and (base.schema.derivedSlotMask(current.type_id) & (@as(u64, 1) << @intCast(i))) != 0;
            if (!derived and !base.schema.attributeOptionalAt(current.type_id, @intCast(i))) {
                const err = fail(o, id, @intCast(i), .required_attribute);
                o.last_write_failure.?.expected_kind = @tagName(base.schema.validationTable().node(base.schema.validationTypeAt(current.type_id, @intCast(i))).kind);
                o.last_write_failure.?.received_kind = "absent";
                o.last_write_failure.?.requested_attribute = index;
                o.last_write_failure.?.requested_attribute_name = base.schema.attributeNameAt(current.type_id, @intCast(index));
                return err;
            }
            try out.writer.writeByte(if (derived) '*' else '$');
        }
    }
    try out.writer.writeAll(old[close..]);
    const text = out.written();
    try o.replaceAttribute(base, row, text, index);
}
