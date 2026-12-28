//! Thin, transaction-scoped property helpers. All STEP encoding stays in Zig.
const std = @import("std");
const cold_host = @import("cold_host.zig").edit_cold_dependencies;
const wasm_sort = cold_host.wasm_sort;
const edit = cold_host.overlay;
const checks = cold_host.checks;
const Value = edit.values.Value;
const lazy = cold_host.parser_lazy_value;
const Tokenizer = cold_host.parser_step_tokenizer.LazyTokenizer;
const strings = cold_host.parser_step_string;
const alphabet = "0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz_$";

/// Big-endian 128 host-supplied bits, with four leading zero bits.
pub fn globalId(bits: [16]u8) [22]u8 {
    var n = std.mem.readInt(u128, &bits, .big);
    var out: [22]u8 = undefined;
    var i: usize = out.len;
    while (i != 0) {
        i -= 1;
        out[i] = alphabet[@intCast(n & 63)];
        n >>= 6;
    }
    return out;
}
pub fn validGlobalId(id: []const u8) bool {
    if (id.len != 22 or id[0] < '0' or id[0] > '3') return false;
    for (id) |c| if (std.mem.indexOfScalar(u8, alphabet, c) == null) return false;
    return true;
}
const IDs = std.ArrayList(u64);
/// A holder of a property set: a type object (null) or an occurrence relationship.
const Owner = struct { id: u64, relationship: ?*Relationship };
const Owners = std.ArrayList(Owner);
fn appendCompact(comptime T: type, items: *std.ArrayList(T), a: std.mem.Allocator, item: T) !void {
    if (items.items.len == items.capacity) try items.ensureTotalCapacityPrecise(a, @max(@as(usize, 1), items.capacity * 2));
    items.appendAssumeCapacity(item);
}

const reference = cold_host.reference_index;
fn stagedBound(o: *edit.EditOverlay) u32 {
    return reference.bound(o);
}
fn removeId(ids: *IDs, id: u64) void {
    var i: usize = 0;
    while (i < ids.items.len) {
        if (ids.items[i] == id) _ = ids.orderedRemove(i) else i += 1;
    }
}
fn contains(ids: []const u64, id: u64) bool {
    return std.mem.indexOfScalar(u64, ids, id) != null;
}
// Keep this edit-only decimal reader separate from std.fmt.parseInt: an extra
// shared parseInt(u64) caller changes LLVM inlining in the immutable record scan.
fn referenceId(digits: []const u8) !u64 {
    if (digits.len == 0) return error.InvalidReference;
    var id: u64 = 0;
    for (digits) |c| {
        if (c < '0' or c > '9') return error.InvalidReference;
        const digit: u64 = c - '0';
        if (id > (std.math.maxInt(u64) - digit) / 10) return error.InvalidReference;
        id = id * 10 + digit;
    }
    return id;
}
pub fn references(a: std.mem.Allocator, text: []const u8) ![]const u64 {
    var result: IDs = .empty;
    errdefer result.deinit(a);
    var tokens = Tokenizer.init(text);
    while (true) switch (try tokens.next()) {
        .ref_ => |digits| try appendCompact(u64, &result, a, try referenceId(digits)),
        .eof => return result.toOwnedSlice(a),
        else => {},
    };
}
/// Whether `text` (an attribute) references `id`, without allocating. Same
/// tokenization as `references`.
pub fn referencesContain(text: []const u8, id: u64) !bool {
    var tokens = Tokenizer.init(text);
    while (true) switch (try tokens.next()) {
        .ref_ => |digits| if (try referenceId(digits) == id) return true,
        .eof => return false,
        else => {},
    };
}
pub fn rowFor(o: *edit.EditOverlay, base: edit.Base, id: u64) !u32 {
    const row = if (o.pending != null and o.pending.?.created_by_id.get(id) != null) o.pending.?.created_by_id.get(id).? else o.appendedRow(id) orelse base.baseRowForId(id) orelse {
        o.last_write_failure = .{ .entity = id, .reason = .missing_entity, .cause = error.UnknownEntity };
        return error.UnknownEntity;
    };
    if (!o.stagedState(base, row).live()) {
        o.last_write_failure = .{ .entity = id, .reason = .missing_entity, .cause = error.UnknownEntity };
        return error.UnknownEntity;
    }
    return row;
}
pub fn record(o: *edit.EditOverlay, base: edit.Base, id: u64) ![]const u8 {
    return o.bytes(base, o.stagedState(base, try rowFor(o, base, id)).record);
}
fn name(a: std.mem.Allocator, text: []const u8, index: usize) !?[]const u8 {
    var tokens = Tokenizer.init(edit.EditOverlay.attr(text, index) orelse return error.InvalidPropertyGraph);
    return switch (try tokens.next()) {
        .string => |payload| try strings.decodeStringPayloadStrict(payload[1 .. payload.len - 1], try a.alloc(u8, payload.len)),
        .omitted => null,
        else => error.InvalidPropertyGraph,
    };
}
/// `name`, borrowing a printable-ASCII string without quotes or backslashes
/// (which decodes to itself) instead of tokenizing and copying it.
fn plainName(a: std.mem.Allocator, text: []const u8, index: usize) !?[]const u8 {
    const raw = edit.EditOverlay.attr(text, index) orelse return error.InvalidPropertyGraph;
    if (raw.len >= 2 and raw[0] == '\'' and raw[raw.len - 1] == '\'') {
        const payload = raw[1 .. raw.len - 1];
        for (payload) |c| {
            if (c < 0x20 or c > 0x7e or c == '\'' or c == '\\') break;
        } else return payload;
    }
    return name(a, text, index);
}
fn sameName(a: ?[]const u8, b: ?[]const u8) bool {
    return a != null and b != null and std.mem.eql(u8, a.?, b.?);
}
/// Whether `holder` is a non-owning metadata relationship about `set`
/// (template definition, context declaration, or non-material association),
/// rather than another product or type sharing `set`.
pub fn isSetMetadataHolder(o: *edit.EditOverlay, base: edit.Base, holder: u64, set: u64) !bool {
    const row = try rowFor(o, base, holder);
    const entry = o.stagedState(base, row).record;
    const col: usize = if (reference.isA(base, entry.type_id, "IFCRELDEFINESBYTEMPLATE"))
        4
    else if (reference.isA(base, entry.type_id, "IFCRELDECLARES"))
        5
    else if (reference.isA(base, entry.type_id, "IFCRELASSOCIATES") and !reference.isA(base, entry.type_id, "IFCRELASSOCIATESMATERIAL"))
        4
    else
        return false;
    const text = o.bytes(base, entry);
    const raw = edit.EditOverlay.attr(text, col) orelse return false;
    if (!containsReference(raw, set)) return false;
    var attrs = cold_host.parser_record_store.AttrIterator.init(text);
    var i: usize = 0;
    while (attrs.next()) |attr_raw| : (i += 1) {
        if (i != col and containsReference(attr_raw, set)) return false;
    }
    return true;
}

/// Typed ownership queries use the session reference index from #352. No second
/// graph is retained; references always reflect commit, undo and redo.
fn containsReference(raw: []const u8, id: u64) bool {
    var scan = cold_host.ref_scan.Scanner.initFragment(raw);
    while (scan.next()) |reference_id| if (reference_id == id) return true;
    return false;
}
/// Edit-local SplitMix64 ID maps. A distinct context type keeps these from
/// sharing hash-map instantiations with read-path sets.
const EditIdContext = struct {
    pub fn hash(_: EditIdContext, id: u64) u64 {
        return cold_host.fast_hash.mix64(id);
    }
    pub fn eql(_: EditIdContext, left: u64, right: u64) bool {
        return left == right;
    }
};
fn IdMap(comptime V: type) type {
    return std.HashMapUnmanaged(u64, V, EditIdContext, std.hash_map.default_max_load_percentage);
}
// Match the nearest concrete product type, so WallStandardCase inherits
// WallType but Pump cannot fall back to DistributionElementType.
pub fn acceptsType(schema: cold_host.schema_metadata.Schema, occurrence: u16, target: u16) bool {
    var current: ?u16 = occurrence;
    while (current) |index| : (current = schema.supertypeIndex(index)) {
        const class_name = schema.entityName(index);
        const style = schema == .ifc2x3 and (std.ascii.eqlIgnoreCase(class_name, "IFCDOOR") or std.ascii.eqlIgnoreCase(class_name, "IFCWINDOW"));
        var buf: [128]u8 = undefined;
        const candidate = std.fmt.bufPrint(&buf, "{s}{s}", .{ class_name, if (style) "STYLE" else "TYPE" }) catch return false;
        const family = schema.entityIndex(candidate) orelse continue;
        if (!schema.isAbstract(family)) return family == target;
        // IFC2X3 uses generic MEP occurrences with specialized concrete types.
        // Stop at their nearest abstract family, even when the target differs.
        if (schema == .ifc2x3 and schema.isA(family, schema.entityIndex("IFCDISTRIBUTIONELEMENTTYPE").?))
            return target < schema.entityCount() and !schema.isAbstract(target) and schema.isA(target, family);
    }
    return false;
}

/// Track only new memberships that survive the batch. The generated inverse
/// masks distinguish slots and owner subtypes (including IFC2X3's common
/// Decomposes inverse for aggregates and nests).
const MembershipGuard = struct {
    const Key = struct { member: u64, rule: usize };
    const typing_2x3 = 64; // IfcObject.WR1, expressed as WHERE rather than INVERSE.
    expected: std.AutoHashMapUnmanaged(Key, u64) = .empty,
    targets: IdMap(void) = .empty,

    fn expect(self: *MembershipGuard, a: std.mem.Allocator, key: Key, relation: u64) !void {
        const slot = try self.expected.getOrPut(a, key);
        if (slot.found_existing and slot.value_ptr.* != relation) return error.InvalidPropertyRequest;
        slot.value_ptr.* = relation;
        try self.targets.put(a, key.member, {});
    }

    /// IfcCorrectObjectAssignment uses the optional enumeration in IFC2X3
    /// and IFC4. IFC4X3 retains the slot as IfcStrippedOptional only.
    fn assignmentConstraint(base: edit.Base, body: []const u8) !?u16 {
        if (base.schema == .ifc4x3_add2) return null;
        const value = lazy.scan(edit.EditOverlay.attr(body, 5) orelse return error.InvalidPropertyGraph) orelse return error.InvalidPropertyGraph;
        if (value.kind == .omitted) return null;
        if (value.kind != .enum_) return error.InvalidPropertyGraph;
        if (std.ascii.eqlIgnoreCase(value.payload, "NOTDEFINED")) return null;
        for ([_][]const u8{ "IFCPRODUCT", "IFCPROCESS", "IFCCONTROL", "IFCRESOURCE", "IFCACTOR", "IFCGROUP", "IFCPROJECT" }) |root| {
            if (std.ascii.eqlIgnoreCase(value.payload, root[3..])) return base.schema.entityIndex(root);
        }
        return error.InvalidPropertyGraph;
    }

    fn collect(self: *MembershipGuard, o: *edit.EditOverlay, base: edit.Base, item: *Relationship, a: std.mem.Allocator) !void {
        const entry = o.stagedState(base, try rowFor(o, base, item.id)).record;
        const t = entry.type_id;
        const table = base.schema.validationTable();
        const body = o.bytes(base, entry);
        const legacy = base.schema == .ifc2x3;
        const assigns = reference.isA(base, t, "IFCRELASSIGNS");
        const tasks = legacy and reference.isA(base, t, "IFCRELASSIGNSTASKS");
        const costs = legacy and reference.isA(base, t, "IFCRELSCHEDULESCOSTITEMS");
        const association = legacy and reference.isA(base, t, "IFCRELASSOCIATES");
        const nests = reference.isA(base, t, "IFCRELNESTS");
        const typing = reference.isA(base, t, "IFCRELDEFINESBYTYPE");
        const material = reference.isA(base, t, "IFCRELASSOCIATESMATERIAL");
        const containment = reference.isA(base, t, "IFCRELCONTAINEDINSPATIALSTRUCTURE");
        const spatial = reference.isA(base, t, "IFCRELREFERENCEDINSPATIALSTRUCTURE");
        const parent_col: ?u16 = if (assigns) 6 else if (typing or containment) 5 else if (nests or
            reference.isA(base, t, "IFCRELAGGREGATES") or reference.isA(base, t, "IFCRELDECLARES") or
            reference.isA(base, t, "IFCRELPOSITIONS")) 4 else null;
        const parent = if (parent_col) |col| blk: {
            const raw = edit.EditOverlay.attr(body, col) orelse return error.InvalidPropertyGraph;
            const value = lazy.scan(raw) orelse return error.InvalidPropertyGraph;
            if (value.kind != .ref) return error.InvalidPropertyGraph;
            break :blk value.ref;
        } else 0;
        // Validate the final live collection once, allowing either swap order.
        // Empty relationships have already taken the deletion path.
        const required = if (assigns) try assignmentConstraint(base, body) else null;
        const parent_type = if (tasks or costs or (legacy and nests))
            o.stagedState(base, try rowFor(o, base, parent)).record.type_id
        else
            edit.unknown_type;
        if (tasks and item.members.len != 1) return error.InvalidPropertyRequest;
        if (tasks and !reference.isA(base, parent_type, "IFCWORKCONTROL")) return error.WrongEntityType;
        if (costs and !reference.isA(base, parent_type, "IFCCOSTSCHEDULE")) return error.WrongEntityType;
        for (item.members) |member| {
            if (member == parent) return error.InvalidPropertyRequest;
            if (required == null and !tasks and !costs and !association and !(legacy and nests) and !spatial) continue;
            const actual = o.stagedState(base, try rowFor(o, base, member)).record.type_id;
            if (required) |root| if (actual >= base.schema.entityCount() or !base.schema.isA(actual, root)) return error.WrongEntityType;
            if (tasks and !reference.isA(base, actual, "IFCTASK")) return error.WrongEntityType;
            if (costs and !reference.isA(base, actual, "IFCCOSTITEM")) return error.WrongEntityType;
            if (legacy and nests and actual != parent_type) return error.WrongEntityType;
            if (association and !reference.isA(base, actual, "IFCOBJECTDEFINITION") and !reference.isA(base, actual, "IFCPROPERTYDEFINITION"))
                return error.WrongEntityType;
            if (spatial and reference.isA(base, actual, "IFCSPATIALSTRUCTUREELEMENT") and (legacy or !reference.isA(base, actual, "IFCSPACE")))
                return error.WrongEntityType;
        }
        const type_id = if (typing) o.stagedState(base, try rowFor(o, base, parent)).record.type_id else 0;
        var ids = item.added.keyIterator();
        while (ids.next()) |id| {
            if (!item.has(id.*)) continue;
            const actual = o.stagedState(base, try rowFor(o, base, id.*)).record.type_id;
            if (containment and reference.isA(base, actual, "IFCSPATIALSTRUCTUREELEMENT")) return error.WrongEntityType;
            if (material and !acceptsMaterialMember(base, actual)) return error.WrongEntityType;
            if (typing) {
                if (!acceptsType(base.schema, actual, type_id)) return error.WrongEntityType;
                if (base.schema == .ifc2x3) try self.expect(a, .{ .member = id.*, .rule = typing_2x3 }, item.id);
            }
            var mask = table.inverse_sources[t];
            while (mask != 0) : (mask &= mask - 1) {
                const ordinal = @ctz(mask);
                const rule = table.inverse_rules[ordinal];
                if (rule.slot == item.column and rule.upper == 1 and base.schema.isA(actual, rule.owner))
                    try self.expect(a, .{ .member = id.*, .rule = ordinal }, item.id);
            }
        }
    }

    fn inspect(self: *MembershipGuard, o: *edit.EditOverlay, base: edit.Base, row: u32) !void {
        const state = o.stagedState(base, row);
        if (state != .record) return;
        const t = state.record.type_id;
        const table = base.schema.validationTable();
        if (t >= table.inverse_sources.len) return;
        var mask = table.inverse_sources[t];
        var special = base.schema == .ifc2x3 and reference.isA(base, t, "IFCRELDEFINESBYTYPE");
        while (special or mask != 0) {
            const ordinal: usize = if (special) typing_2x3 else @ctz(mask);
            if (special) special = false else mask &= mask - 1;
            const col = if (ordinal == typing_2x3) 4 else table.inverse_rules[ordinal].slot;
            const raw = edit.EditOverlay.attr(o.bytes(base, state.record), col) orelse continue;
            var refs = cold_host.ref_scan.Scanner.initFragment(raw);
            while (refs.next()) |member| {
                const expected = self.expected.get(.{ .member = member, .rule = ordinal }) orelse continue;
                // Repeated entries in one non-unique LIST have one inverse holder.
                if (expected != o.idAt(base, row)) return error.InvalidPropertyRequest;
            }
        }
    }

    fn check(self: *MembershipGuard, o: *edit.EditOverlay, base: edit.Base, a: std.mem.Allocator) !void {
        if (self.targets.count() == 0) return;
        var visited: IdMap(void) = .empty;
        var ids = self.targets.keyIterator();
        while (ids.next()) |id| {
            if (!o.hasIndexedReferenceHolders(base, id.*)) {
                // One exact pass for the entire batch if the index lacks coverage.
                for (0..reference.bound(o)) |row| try self.inspect(o, base, @intCast(row));
                return;
            }
            for (try o.referenceHolders(base, id.*, a)) |holder| {
                if (!(try visited.getOrPut(a, holder)).found_existing)
                    try self.inspect(o, base, try rowFor(o, base, holder));
            }
        }
    }
};

fn acceptsMaterialMember(base: edit.Base, t: u16) bool {
    if (reference.isA(base, t, "IFCVIRTUALELEMENT") or reference.isA(base, t, "IFCFEATUREELEMENTSUBTRACTION")) return false;
    if (base.schema == .ifc2x3) return reference.isA(base, t, "IFCPRODUCT") or reference.isA(base, t, "IFCTYPEPRODUCT");
    return reference.isA(base, t, "IFCELEMENT") or reference.isA(base, t, "IFCELEMENTTYPE") or
        reference.isA(base, t, "IFCSTRUCTURALMEMBER") or reference.isA(base, t, "IFCPORT") or
        reference.isA(base, t, "IFCWINDOWSTYLE") or reference.isA(base, t, "IFCDOORSTYLE");
}

/// One relationship parsed once per transaction.
pub const Relationship = struct {
    id: u64,
    definitions: []const u64,
    column: u16 = 4,
    buffer: IDs = .empty,
    added: IdMap(void) = .empty,
    // Property relationships may have a second independent aggregate.
    secondary: ?struct { column: u16, ids: []const u64 } = null,
    /// Written order. A product that moved to a split stays listed here and
    /// leaves `live`, so a move costs the same however many members there are.
    members: []const u64,
    live: IdMap(void) = .empty,
    changed: bool = false,

    pub fn has(self: *const Relationship, product: u64) bool {
        return self.live.contains(product);
    }
};
/// The relationships a transaction has read, with their pending member moves.
/// Thousands of elements can share one relationship: it is parsed on first use
/// and written once by `write`, however many edits take members out of it.
/// Until then its staged record is stale, so consecutive batches of one
/// transaction share this, and anything else must run after `write`.
pub const Memberships = struct {
    arena: std.heap.ArenaAllocator,
    relationships: IdMap(*Relationship) = .empty,
    changed: std.ArrayList(*Relationship) = .empty,
    /// Relationships that gained members the reference index cannot see yet.
    extended: std.ArrayList(u64) = .empty,

    pub fn init(allocator: std.mem.Allocator) Memberships {
        return .{ .arena = .init(allocator) };
    }
    pub fn deinit(self: *Memberships) void {
        self.arena.deinit();
    }
    pub fn get(self: *Memberships, o: *edit.EditOverlay, base: edit.Base, id: u64) !*Relationship {
        if (self.relationships.get(id)) |known| return known;
        const a = self.arena.allocator();
        const text = try record(o, base, id);
        const definitions = try references(a, edit.EditOverlay.attr(text, 5) orelse return error.InvalidPropertyGraph);
        const members = try references(a, edit.EditOverlay.attr(text, 4) orelse return error.InvalidPropertyGraph);
        const item = try a.create(Relationship);
        item.* = .{ .id = id, .definitions = definitions, .members = members };
        try item.live.ensureTotalCapacity(a, @intCast(members.len));
        for (members) |member| item.live.putAssumeCapacity(member, {});
        try self.relationships.put(a, id, item);
        return item;
    }
    fn change(self: *Memberships, item: *Relationship) !void {
        if (item.changed) return;
        try self.changed.append(self.arena.allocator(), item);
        item.changed = true;
    }
    /// Stage every changed relationship and forget them all.
    pub fn write(self: *Memberships, o: *edit.EditOverlay, base: edit.Base) !void {
        errdefer o.abort();
        const a = self.arena.allocator();
        const start = o.pending.?.changes.items.len;
        var check_dependents = false;
        var guard: MembershipGuard = .{};
        for (self.changed.items) |item| {
            // Property-set membership alone cannot remove a mandatory inverse.
            const general = item.definitions.len == 0 and item.secondary == null;
            if (general) check_dependents = true;
            if (item.live.count() == 0 or (item.secondary != null and item.secondary.?.ids.len == 0)) {
                try o.delete(base, try rowFor(o, base, item.id));
                continue;
            }
            if (general) try guard.collect(o, base, item, a);
            var values: std.ArrayList(Value) = .empty;
            for (item.members) |member| if (item.has(member)) try values.append(a, .{ .ref = member });
            try o.setAttribute(base, item.id, item.column, .{ .list = values.items });
            if (item.secondary) |extra| {
                values.clearRetainingCapacity();
                for (extra.ids) |id| try values.append(a, .{ .ref = id });
                const list: Value = .{ .list = values.items };
                const value: Value = if (extra.column != 5) list else if (extra.ids.len == 1)
                    values.items[0]
                else
                    .{ .typed = .{ .name = "IFCPROPERTYSETDEFINITIONSET", .value = &list } };
                try o.setAttribute(base, item.id, extra.column, value);
            }
        }
        try guard.check(o, base, a);
        if (check_dependents) try cold_host.safe_delete.checkMembershipDependents(o, base, start);
        self.relationships = .empty;
        self.changed = .empty;
        self.extended = .empty;
        _ = self.arena.reset(.free_all);
    }
};
/// Exact membership of a target set, behind a range check and either one
/// equality (a single target) or a two-probe 32 KiB Bloom filter, so most
/// scanned references cost no hash-map probe. No false negatives.
const Targets = struct {
    const words = 4096;
    map: IdMap(u32) = .empty,
    min: u64 = std.math.maxInt(u64),
    max: u64 = 0,
    bloom: []u64 = &.{},
    fn init(a: std.mem.Allocator, bloom_alloc: std.mem.Allocator, ids: []const u64, with_bloom: bool) !Targets {
        var self: Targets = .{};
        try self.map.ensureTotalCapacity(a, @intCast(ids.len));
        for (ids, 0..) |id, i| {
            const slot = self.map.getOrPutAssumeCapacity(id);
            if (!slot.found_existing) slot.value_ptr.* = @intCast(i);
            self.min = @min(self.min, id);
            self.max = @max(self.max, id);
        }
        if (!with_bloom or self.min == self.max) return self;
        self.bloom = try bloom_alloc.alloc(u64, words);
        @memset(self.bloom, 0);
        for (ids) |id| {
            const h = cold_host.fast_hash.mix64(id);
            for ([_]u64{ h, h >> 32 }) |probe| self.bloom[word(probe)] |= bit(probe);
        }
        return self;
    }
    fn deinit(self: *Targets, bloom_alloc: std.mem.Allocator) void {
        if (self.bloom.len != 0) bloom_alloc.free(self.bloom);
    }
    inline fn mayContain(self: *const Targets, id: u64) bool {
        if (id < self.min or id > self.max) return false;
        if (self.bloom.len == 0) return true;
        const h = cold_host.fast_hash.mix64(id);
        return self.bloom[word(h)] & bit(h) != 0 and self.bloom[word(h >> 32)] & bit(h >> 32) != 0;
    }
    inline fn word(probe: u64) usize {
        return @intCast((probe >> 6) % words);
    }
    inline fn bit(probe: u64) u64 {
        return @as(u64, 1) << @intCast(probe & 63);
    }
    inline fn get(self: *const Targets, id: u64) ?u32 {
        if (!self.mayContain(id)) return null;
        if (self.min == self.max) return 0;
        return self.map.get(id);
    }
    /// Whether any reference in `raw` (scanned as a fragment) is a target.
    fn mentionedIn(self: *const Targets, raw: []const u8) bool {
        var scan = cold_host.ref_scan.Scanner.initFragment(raw);
        while (scan.next()) |reference_id| if (self.mayContain(reference_id) and self.map.contains(reference_id)) return true;
        return false;
    }
};
/// A plain `#digits` reference with at most 18 digits (never overflowing),
/// exactly what `references` returns as its only element; else null.
fn plainReference(raw: []const u8) ?u64 {
    if (raw.len < 2 or raw.len > 19 or raw[0] != '#') return null;
    var id: u64 = 0;
    for (raw[1..]) |c| {
        if (c < '0' or c > '9') return null;
        id = id * 10 + (c - '0');
    }
    return id;
}
/// Iterates a plain `(#d,#d,...)` list without allocating: `ok` is false
/// unless the whole list is plain, with 1..18 digits per reference, so the
/// tokenizer would return the same references without error.
const PlainList = struct {
    raw: []const u8,
    pos: usize = 1,
    fn init(raw: []const u8) ?PlainList {
        if (raw.len < 4 or raw[0] != '(' or raw[raw.len - 1] != ')') return null;
        var digits: usize = 0;
        for (raw[1 .. raw.len - 1], 1..) |c, i| switch (c) {
            '#' => {
                if (raw[i - 1] != '(' and raw[i - 1] != ',') return null;
                digits = 0;
            },
            '0'...'9' => {
                digits += 1;
                if (digits > 18 or (raw[i - 1] != '#' and (raw[i - 1] < '0' or raw[i - 1] > '9'))) return null;
            },
            ',' => if (digits == 0 or raw[i - 1] < '0' or raw[i - 1] > '9') return null,
            else => return null,
        };
        if (raw[raw.len - 2] < '0' or raw[raw.len - 2] > '9') return null;
        return .{ .raw = raw };
    }
    fn next(self: *PlainList) ?u64 {
        if (self.pos >= self.raw.len - 1) return null;
        var i = self.pos + 1;
        var id: u64 = 0;
        while (self.raw[i] >= '0' and self.raw[i] <= '9') : (i += 1) id = id * 10 + (self.raw[i] - '0');
        self.pos = i + 1;
        return id;
    }
};
/// A relationship's definitions (attribute 5), read once on first use. A
/// plain single reference needs no tokenizer or allocation.
const Definitions = struct {
    text: []const u8,
    ids: ?[]const u64 = null,
    single: [1]u64 = undefined,
    fn get(self: *Definitions, a: std.mem.Allocator) ![]const u64 {
        if (self.ids) |ids| return ids;
        const raw = edit.EditOverlay.attr(self.text, 5) orelse return error.InvalidPropertyGraph;
        if (plainReference(raw)) |set| {
            self.single[0] = set;
            self.ids = &self.single;
        } else self.ids = try references(a, raw);
        return self.ids.?;
    }
};
/// Fast single-pass parse of attributes 4 (`RelatedObjects`) and optional plain
/// `#id` attribute 5 (`RelatingPropertyDefinition`) for canonical
/// `IfcRelDefinesByProperties` records. Returns null on any escape, comment,
/// whitespace, or non-plain list so the caller falls back to the exact path.
const CanonicalRel = struct {
    members: PlainList,
    single_set: ?u64,
};
fn canonicalRel(text: []const u8) ?CanonicalRel {
    var i: usize = 0;
    while (i < text.len) : (i += 1) switch (text[i]) {
        '(' => {
            i += 1;
            break;
        },
        '\'', '"', '/' => return null,
        else => {},
    } else return null;
    // Skip attributes 0..3 (GlobalId, OwnerHistory, Name, Description).
    for (0..4) |_| {
        if (i >= text.len) return null;
        if (text[i] == '\'') {
            i += 1;
            while (i < text.len and text[i] != '\'') : (i += 1) {}
            if (i >= text.len) return null;
            i += 1;
            if (i < text.len and text[i] == '\'') return null;
        } else {
            while (i < text.len) : (i += 1) switch (text[i]) {
                ',' => break,
                '\'', '"', '(', ')', '/', ';' => return null,
                else => {},
            };
        }
        if (i >= text.len or text[i] != ',') return null;
        i += 1;
    }
    // Attribute 4: plain `(#d,#d,...)` list.
    if (i >= text.len or text[i] != '(') return null;
    const list_start = i;
    i += 1;
    var digits: usize = 0;
    while (i < text.len) : (i += 1) switch (text[i]) {
        ')' => {
            if (digits == 0) return null;
            i += 1;
            break;
        },
        '#' => {
            if (text[i - 1] != '(' and text[i - 1] != ',') return null;
            digits = 0;
        },
        '0'...'9' => {
            digits += 1;
            if (digits > 18 or (text[i - 1] != '#' and (text[i - 1] < '0' or text[i - 1] > '9'))) return null;
        },
        ',' => if (digits == 0 or text[i - 1] < '0' or text[i - 1] > '9') return null,
        else => return null,
    } else return null;
    const members: PlainList = .{ .raw = text[list_start..i] };
    // Require the attribute separator after attribute 4 so malformed suffixes
    // like `(#10)#11` take the fallback scanner instead of truncating early.
    if (i >= text.len or text[i] != ',') return null;
    // Attribute 5: optional fast `#digits` (1..18 digits) followed by `)` or `,`.
    var single_set: ?u64 = null;
    if (i + 2 < text.len and text[i + 1] == '#') {
        const start5 = i + 2;
        const limit5 = @min(text.len, start5 + 18);
        var j = start5;
        var set_id: u64 = 0;
        while (j < limit5 and text[j] >= '0' and text[j] <= '9') : (j += 1) {
            set_id = set_id * 10 + (text[j] - '0');
        }
        if (j > start5 and j < text.len and (text[j] == ')' or text[j] == ',')) {
            single_set = set_id;
        }
    }
    return .{ .members = members, .single_set = single_set };
}
/// The GlobalId bytes of a record whose argument list starts `('22 bytes',`
/// (or `)`), borrowed; null for any other shape. As in `argumentListStart`,
/// the list opens at the first '(' unless a quote or comment comes first.
fn canonicalGuid(text: []const u8) ?*const [22]u8 {
    for (text, 0..) |c, open| switch (c) {
        '(' => {
            if (text.len - open <= 25 or text[open + 1] != '\'' or text[open + 24] != '\'' or (text[open + 25] != ',' and text[open + 25] != ')')) return null;
            return text[open + 2 ..][0..22];
        },
        '\'', '"', '/' => return null,
        else => {},
    };
    return null;
}
/// The few GlobalIds a flush still checks, compared by their first four
/// bytes before all 22. Keys hold no quote or backslash, so a canonical
/// record's raw bytes match one exactly when its decoded GlobalId does.
const ActiveGuids = struct {
    len: usize = 0,
    keys: [8][22]u8 = undefined,
    prefixes: [8]u32 = undefined,
    fn add(self: *ActiveGuids, key: *const [22]u8) bool {
        if (self.len == self.keys.len) return false;
        for (key) |c| if (c == '\'' or c == '\\') return false;
        self.keys[self.len] = key.*;
        self.prefixes[self.len] = std.mem.readInt(u32, key[0..4], .little);
        self.len += 1;
        return true;
    }
    fn find(self: *const ActiveGuids, raw: *const [22]u8) ?[22]u8 {
        const prefix = std.mem.readInt(u32, raw[0..4], .little);
        for (self.prefixes[0..self.len], self.keys[0..self.len]) |candidate, key| {
            if (candidate == prefix and std.mem.eql(u8, &key, raw)) return key;
        }
        return null;
    }
};
const Rel6Parts = struct {
    attrs: [6][]const u8,
    exact_6: bool,

    fn fromSpans(text: []const u8, spans: [6][2]u32, exact_6: bool) Rel6Parts {
        var attrs: [6][]const u8 = undefined;
        for (spans, 0..) |span, i| attrs[i] = text[span[0]..][0..span[1]];
        return .{ .attrs = attrs, .exact_6 = exact_6 };
    }
};

/// Comment-aware, arity-safe extraction of attributes 0..5 for large
/// relationship records, cached per `(revision, storage_generation, row)` in
/// the overlay's 4-way set-associative cache so shared relationships (including
/// those with STEP comments, IFCPROPERTYSETDEFINITIONSET, or power-of-2 row
/// strides) are scanned at most once per revision.
fn rel6Parts(o: *edit.EditOverlay, row: u32, text: []const u8) ?Rel6Parts {
    if (text.len < 64) return null;
    const is_staged_override = if (o.pending) |p| p.latest.contains(row) else false;
    var slot: ?*edit.EditOverlay.Rel6CacheEntry = null;
    if (!is_staged_override) {
        const set_idx: usize = @intCast((row *% 0x9e3779b1) >> 28);
        const ways = &o.rel6_cache[set_idx];
        var free_way: ?usize = null;
        for (ways, 0..) |*entry, w| {
            if (entry.row == row and entry.revision == o.revision and entry.storage_generation == o.storage_generation) {
                if (!entry.valid) return null;
                return Rel6Parts.fromSpans(text, entry.spans, entry.exact_6);
            }
            if (free_way == null and (entry.revision != o.revision or entry.storage_generation != o.storage_generation)) {
                free_way = w;
            }
        }
        const chosen = free_way orelse blk: {
            const rr = o.rel6_cache_rr[set_idx] & 3;
            o.rel6_cache_rr[set_idx] = (rr + 1) & 3;
            break :blk @as(usize, rr);
        };
        slot = &ways[chosen];
    }
    var iter = cold_host.parser_record_store.AttrIterator.init(text);
    const prefix_end = @min(iter.pos, text.len);
    var spans: [6][2]u32 = undefined;
    const base_ptr = @intFromPtr(text.ptr);
    for (0..6) |idx| {
        const attr = iter.next() orelse {
            if (slot) |s| s.* = .{
                .revision = o.revision,
                .storage_generation = o.storage_generation,
                .row = row,
                .valid = false,
            };
            return null;
        };
        spans[idx] = .{ @intCast(@intFromPtr(attr.ptr) - base_ptr), @intCast(attr.len) };
    }
    var prefix_scan = cold_host.ref_scan.Scanner.init(text[0..prefix_end]);
    var tail_scan = cold_host.ref_scan.Scanner.initFragment(text[iter.pos..]);
    const exact_6 = iter.done and prefix_scan.next() == null and tail_scan.next() == null;
    if (slot) |s| s.* = .{
        .revision = o.revision,
        .storage_generation = o.storage_generation,
        .row = row,
        .valid = true,
        .exact_6 = exact_6,
        .spans = spans,
    };
    return Rel6Parts.fromSpans(text, spans, exact_6);
}

fn inAttrsOutside4(parts: Rel6Parts, id: u64) bool {
    return containsReference(parts.attrs[0], id) or
        containsReference(parts.attrs[1], id) or
        containsReference(parts.attrs[2], id) or
        containsReference(parts.attrs[3], id) or
        containsReference(parts.attrs[5], id);
}

pub fn referenceOwners(o: *edit.EditOverlay, base: edit.Base, id: u64, kind: u32, a: std.mem.Allocator) ![]const u64 {
    try o.ensureReferenceIndexForHelper(base);
    var result: IDs = .empty;
    if (id == 0) return result.items;
    if (kind == 5) return o.referenceHolders(base, id, a);
    const permitted = switch (kind) {
        0 => reference.holderTypes(base, &.{"IFCPROPERTYSET"}),
        1 => reference.holderTypes(base, &.{ "IFCTYPEOBJECT", "IFCRELDEFINESBYPROPERTIES" }),
        2, 4 => reference.holderTypes(base, &.{"IFCRELDEFINESBYTYPE"}),
        3 => reference.holderTypes(base, &.{"IFCRELDEFINESBYPROPERTIES"}),
        else => return error.InvalidPropertyRequest,
    };
    const rel_props_type = base.schema.entityIndex("IFCRELDEFINESBYPROPERTIES");
    const rel_type_type = base.schema.entityIndex("IFCRELDEFINESBYTYPE");
    for (try o.referenceHoldersOfTypes(base, id, permitted, a)) |holder| {
        const row = try rowFor(o, base, holder);
        const entry = o.stagedState(base, row).record;
        const text = o.bytes(base, entry);
        switch (kind) {
            0 => {
                if (containsReference(edit.EditOverlay.attr(text, 4) orelse continue, id)) try result.append(a, holder);
            },
            3 => {
                if (rel_props_type != null and entry.type_id == rel_props_type.?) {
                    if (rel6Parts(o, row, text)) |parts| {
                        if (parts.exact_6 and !inAttrsOutside4(parts, id)) {
                            try result.append(a, holder);
                            continue;
                        }
                        if (containsReference(parts.attrs[4], id)) try result.append(a, holder);
                        continue;
                    }
                }
                if (containsReference(edit.EditOverlay.attr(text, 4) orelse continue, id)) try result.append(a, holder);
            },
            1 => {
                if (rel_props_type != null and entry.type_id == rel_props_type.?) {
                    if (rel6Parts(o, row, text)) |parts| {
                        if (containsReference(parts.attrs[5], id)) try result.append(a, holder);
                        continue;
                    }
                }
                if (containsReference(edit.EditOverlay.attr(text, 5) orelse continue, id)) try result.append(a, holder);
            },
            2 => {
                if (containsReference(edit.EditOverlay.attr(text, 5) orelse continue, id)) try result.appendSlice(a, try references(a, edit.EditOverlay.attr(text, 4).?));
            },
            4 => {
                if (rel_type_type != null and entry.type_id == rel_type_type.?) {
                    if (rel6Parts(o, row, text)) |parts| {
                        if ((parts.exact_6 and !inAttrsOutside4(parts, id)) or containsReference(parts.attrs[4], id)) {
                            try result.appendSlice(a, try references(a, parts.attrs[5]));
                        }
                        continue;
                    }
                }
                if (containsReference(edit.EditOverlay.attr(text, 4) orelse continue, id)) try result.appendSlice(a, try references(a, edit.EditOverlay.attr(text, 5) orelse continue));
            },
            else => unreachable,
        }
    }
    wasm_sort.sortUnstable(u64, result.items, {}, std.sort.asc(u64));
    var n: usize = 0;
    for (result.items) |value| {
        if (n == 0 or result.items[n - 1] != value) {
            result.items[n] = value;
            n += 1;
        }
    }
    return result.items[0..n];
}
/// Immutable name candidates only: no product/set links are cached. Live
/// ownership always comes from #352's current session reference index. Edited
/// and appended names are overlaid at query time, so renames cannot go stale.
pub const PropertyNames = struct {
    const Entry = struct { hash: u64, id: u64 };
    allocator: std.mem.Allocator,
    entries: []Entry,
    pub fn init(a: std.mem.Allocator, base: edit.Base) !PropertyNames {
        return initCancellable(a, base, null);
    }
    /// Native lazy build under the owner lock: polls the caller's token
    /// between record blocks, as reference index preparation does. A
    /// cancelled build returns nothing.
    pub fn initCancellable(a: std.mem.Allocator, base: edit.Base, cancellation: ?reference.Index.Cancellation) !PropertyNames {
        var entries: std.ArrayList(Entry) = .empty;
        errdefer entries.deinit(a);
        var temporary = std.heap.ArenaAllocator.init(a);
        defer temporary.deinit();
        for (base.store.type_ids, 0..) |kind, row| {
            if (cancellation) |token| if (row & 4095 == 0) try token.check();
            if (!reference.isA(base, kind, "IFCPROPERTYSINGLEVALUE")) continue;
            const decoded = (name(temporary.allocator(), base.store.recordAt(row).?, 0) catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => continue,
            }) orelse continue;
            try entries.append(a, .{ .hash = std.hash.Wyhash.hash(0, decoded), .id = base.store.express_ids.at(row) });
            _ = temporary.reset(.retain_capacity);
        }
        wasm_sort.sortUnstable(Entry, entries.items, {}, lessThan);
        return .{ .allocator = a, .entries = try entries.toOwnedSlice(a) };
    }
    fn lessThan(_: void, left: Entry, right: Entry) bool {
        return left.hash < right.hash or (left.hash == right.hash and left.id < right.id);
    }
    pub fn deinit(self: *PropertyNames) void {
        self.allocator.free(self.entries);
    }
    fn matching(self: *const PropertyNames, value: []const u8) []const Entry {
        const hash = std.hash.Wyhash.hash(0, value);
        var low: usize = 0;
        var high: usize = self.entries.len;
        while (low < high) {
            const middle = low + (high - low) / 2;
            if (self.entries[middle].hash < hash) low = middle + 1 else high = middle;
        }
        var end = low;
        while (end < self.entries.len and self.entries[end].hash == hash) end += 1;
        return self.entries[low..end];
    }
};
/// Occurrence masks/cohorts use exact native naming/ownership publications
/// and field name. They retain IDs, never body handles or client-owned links.
/// Commit/undo/redo update visibility_revision for naming/ownership changes;
/// value-only changes, save points and clearHistory preserve current cohorts.
pub const VisibilityCache = struct {
    const Mask = cold_host.map.Map(u64, void);
    const Item = struct { set_name: []const u8, property_name: []const u8, mask: Mask };
    const Users = struct { set: u64, property: u64, ids: []const u64 };
    arena: std.heap.ArenaAllocator,
    revision: ?u64 = null,
    items: std.ArrayList(Item) = .empty,
    users: std.ArrayList(Users) = .empty,
    fn sync(self: *VisibilityCache, o: *edit.EditOverlay) void {
        if (self.revision != o.visibility_revision) {
            _ = self.arena.reset(.retain_capacity);
            self.items = .empty;
            self.users = .empty;
            self.revision = o.visibility_revision;
        }
    }
    pub fn init(a: std.mem.Allocator) VisibilityCache {
        return .{ .arena = .init(a) };
    }
    pub fn deinit(self: *VisibilityCache) void {
        self.arena.deinit();
    }
    pub fn prepare(self: *VisibilityCache, o: *edit.EditOverlay, base: edit.Base, names: *const PropertyNames, scratch: std.mem.Allocator) !void {
        // Prepare the common query workspace and scanner before the first edit.
        _ = try self.get(o, base, names, "", "", scratch);
    }
    noinline fn get(self: *VisibilityCache, o: *edit.EditOverlay, base: edit.Base, names: *const PropertyNames, set_name: []const u8, property_name: []const u8, a: std.mem.Allocator) !Mask {
        self.sync(o);
        for (self.items.items) |item| if (std.mem.eql(u8, item.set_name, set_name) and std.mem.eql(u8, item.property_name, property_name)) return item.mask;
        // The immutable candidate range is already unique. A small touched/appended
        // tail can repeat an ID safely: sets_seen deduplicates live set ownership.
        // Avoid building a second hash table for every same-name definition query.
        var candidates: IDs = .empty;
        const matching = names.matching(property_name);
        try candidates.ensureTotalCapacityPrecise(a, matching.len + o.touched_map.count() + o.appended.items.len + o.bulk_overrides.count());
        for (matching) |entry| candidates.appendAssumeCapacity(entry.id);
        var touched = o.touched_map.keyIterator();
        while (touched.next()) |row| {
            const state = o.state(base, row.*);
            if (state == .record and reference.isA(base, state.record.type_id, "IFCPROPERTYSINGLEVALUE")) candidates.appendAssumeCapacity(o.idAt(base, row.*));
        }
        for (o.appended.items, 0..) |state, i| if (state == .record and reference.isA(base, state.record.type_id, "IFCPROPERTYSINGLEVALUE")) candidates.appendAssumeCapacity(o.idAt(base, o.ordinaryRow(@intCast(i))));
        var overrides = o.bulk_overrides.iterator();
        while (overrides.next()) |item| {
            const state = item.value_ptr.*;
            if (state == .record and reference.isA(base, state.record.type_id, "IFCPROPERTYSINGLEVALUE")) candidates.appendAssumeCapacity(o.idAt(base, item.key_ptr.*));
        }
        var masked: cold_host.map.Map(u64, void) = .empty;
        var sets_seen: cold_host.map.Map(u64, void) = .empty;
        for (candidates.items) |id| {
            const row = rowFor(o, base, id) catch continue;
            if (!reference.isA(base, o.state(base, row).record.type_id, "IFCPROPERTYSINGLEVALUE")) continue;
            if (!std.mem.eql(u8, property_name, (try name(a, try record(o, base, id), 0)) orelse "")) continue;
            for (try referenceOwners(o, base, id, 0, a)) |occurrence| {
                if (sets_seen.contains(occurrence)) continue;
                try sets_seen.put(a, occurrence, {});
                if (!std.mem.eql(u8, set_name, (try name(a, try record(o, base, occurrence), 2)) orelse "")) continue;
                for (try referenceOwners(o, base, occurrence, 1, a)) |owner| {
                    const owner_row = try rowFor(o, base, owner);
                    if (!reference.isA(base, o.state(base, owner_row).record.type_id, "IFCRELDEFINESBYPROPERTIES")) continue;
                    for (try references(a, edit.EditOverlay.attr(try record(o, base, owner), 4).?)) |product| try masked.put(self.arena.allocator(), product, {});
                }
            }
        }
        const retained = self.arena.allocator();
        try self.items.append(retained, .{ .set_name = try retained.dupe(u8, set_name), .property_name = try retained.dupe(u8, property_name), .mask = masked });
        return masked;
    }
};
pub fn visibleProducts(o: *edit.EditOverlay, base: edit.Base, names: *const PropertyNames, visibility: *VisibilityCache, set: u64, property: u64, a: std.mem.Allocator) ![]const u64 {
    if (o.pending != null) return error.TransactionActive;
    visibility.sync(o);
    for (visibility.users.items) |cached| if (cached.set == set and cached.property == property) return cached.ids;
    const set_body = try record(o, base, set);
    if (!containsReference(edit.EditOverlay.attr(set_body, 4) orelse return error.InvalidPropertyGraph, property)) return &.{};
    const ids = try visibleProductsUncached(o, base, names, visibility, set, property, a);
    const retained = visibility.arena.allocator();
    const copied = try retained.dupe(u64, ids);
    try visibility.users.append(retained, .{ .set = set, .property = property, .ids = copied });
    return copied;
}
fn visibleProductsUncached(o: *edit.EditOverlay, base: edit.Base, names: *const PropertyNames, visibility: *VisibilityCache, set: u64, property: u64, a: std.mem.Allocator) ![]const u64 {
    const set_name = try name(a, try record(o, base, set), 2) orelse "";
    const property_name = try name(a, try record(o, base, property), 0) orelse "";
    const owners = try referenceOwners(o, base, set, 1, a);
    if (owners.len == 1) {
        const row = try rowFor(o, base, owners[0]);
        if (reference.isA(base, o.state(base, row).record.type_id, "IFCTYPEOBJECT")) {
            const masked = try visibility.get(o, base, names, set_name, property_name, a);
            const members = try referenceOwners(o, base, owners[0], 2, a);
            if (masked.count() == 0) return members;
            var count: usize = 0;
            for (members) |id| if (!masked.contains(id)) {
                @constCast(members)[count] = id;
                count += 1;
            };
            return members[0..count];
        }
    }
    var seen: cold_host.map.Map(u64, void) = .empty;
    var result: IDs = .empty;
    for (owners) |owner| {
        const owner_row = try rowFor(o, base, owner);
        const inherited = reference.isA(base, o.state(base, owner_row).record.type_id, "IFCTYPEOBJECT");
        const masked = if (inherited) try visibility.get(o, base, names, set_name, property_name, a) else VisibilityCache.Mask.empty;
        const members = if (inherited) try referenceOwners(o, base, owner, 2, a) else try references(a, edit.EditOverlay.attr(try record(o, base, owner), 4).?);
        for (members) |product| if ((!inherited or !masked.contains(product)) and !seen.contains(product)) {
            try seen.put(a, product, {});
            try result.append(a, product);
        };
    }
    return result.items;
}

/// The six scalar IfcPhysicalSimpleQuantity subclasses shared by IFC2X3 and IFC4.
const quantity_types = [_]struct { entity: []const u8, measure: []const u8 }{
    .{ .entity = "IFCQUANTITYLENGTH", .measure = "IFCLENGTHMEASURE" },
    .{ .entity = "IFCQUANTITYAREA", .measure = "IFCAREAMEASURE" },
    .{ .entity = "IFCQUANTITYVOLUME", .measure = "IFCVOLUMEMEASURE" },
    .{ .entity = "IFCQUANTITYCOUNT", .measure = "IFCCOUNTMEASURE" },
    .{ .entity = "IFCQUANTITYWEIGHT", .measure = "IFCMASSMEASURE" },
    .{ .entity = "IFCQUANTITYTIME", .measure = "IFCTIMEMEASURE" },
};

pub const SetKind = enum {
    property,
    quantity,

    fn memberIndex(self: SetKind) u32 {
        return if (self == .quantity) 5 else 4;
    }
};

pub const Property = struct { name: []const u8, value: Value };
pub const OwnerHistory = union(enum) {
    /// IFC4+ may omit it. IFC2X3 must supply a reference or request create/reuse.
    omitted,
    existing: u64,
    create_or_reuse: struct { user: u64, application: u64, timestamp: i64 },
};

/// Resolve a live OwnerHistory or stage a new one for the given user/application.
pub fn ensureOwnerHistory(o: *edit.EditOverlay, base: edit.Base, request: OwnerHistory) !u64 {
    if (o.pending == null) return error.NoTransaction;
    errdefer o.abort();
    if (request == .omitted) return error.OwnerHistoryRequired;
    var batch = try Batch.init(o, base, &.{});
    defer batch.deinit();
    return (try batch.history(request)).ref;
}
pub const ValueRoute = extern struct { product: u64, set: u64, property: u64 };
pub const Scope = enum { products, shared_definition };
pub const Edit = struct { products: []const u64, set: u64, property: u64, value: Value, scope: Scope = .products, owner_history: OwnerHistory = .omitted, value_type: ?[]const u8 = null, create_name: ?[]const u8 = null, new_property: bool = false };
/// The root each GlobalId mint creates (grasshopper-edit.md section 3.4).
pub const GuidRole = enum { pset, rel_defines, split_pset, split_rel, carry_rel, replacement_pset, type_pset, type_split_pset };
/// A role-aware GlobalId source. Edit-list lowering passes one instead of the
/// flat entropy pool; `related` is the relationship a `carry_rel` copies.
pub const GuidSource = struct {
    context: *anyopaque,
    mint: *const fn (context: *anyopaque, role: GuidRole, related: u64) anyerror![22]u8,
};
/// One property of a type object's set for `Batch.editHolderValue`.
pub const HolderProperty = struct { name: []const u8, value: Value, value_type: ?[]const u8 = null };

/// One helper batch is one transaction. A batch can contain several value edits;
/// memberships are accumulated and each relationship is serialized once at flush,
/// or by the owner of `shared` when several batches share one transaction.
pub const Batch = struct {
    o: *edit.EditOverlay,
    base: edit.Base,
    arena: std.heap.ArenaAllocator,
    entropy: []const u8,
    entropy_used: usize = 0,
    /// Replaces `entropy` when set. The flush collision check still runs.
    guid_source: ?GuidSource = null,
    /// Property records that are never written in place, even by their sole
    /// holder: edit-list lowering keeps a record that several base sets shared.
    keep_records: ?*const std.AutoHashMapUnmanaged(u64, void) = null,
    collect_results: bool = false,
    // Exact add-set property being validated; null for set-wide work.
    property_request_index: ?usize = null,
    value_results: std.ArrayList(ValueRoute) = .empty,
    minted: std.AutoHashMapUnmanaged([22]u8, u32) = .empty,
    definition_routes: std.AutoHashMapUnmanaged(u64, u64) = .empty,
    source_properties: std.AutoHashMapUnmanaged(u64, []const u64) = .empty,
    /// Per product: the sets later edits of this batch must write instead.
    routes: std.AutoHashMapUnmanaged(u64, std.ArrayList(Route)) = .empty,
    product_types: std.AutoHashMapUnmanaged(u64, []const u64) = .empty,
    own: Memberships,
    shared: ?*Memberships = null,
    const Route = struct { from: u64, to: u64 };
    fn routeOf(self: *const Batch, product: u64, set: u64) ?u64 {
        const list = self.routes.get(product) orelse return null;
        for (list.items) |route| if (route.from == set) return route.to;
        return null;
    }
    fn putRoute(self: *Batch, list: *std.ArrayList(Route), from: u64, to: u64) !void {
        for (list.items) |*route| if (route.from == from) {
            route.to = to;
            return;
        };
        try list.append(self.a(), .{ .from = from, .to = to });
    }
    pub fn init(o: *edit.EditOverlay, base: edit.Base, entropy: []const u8) !Batch {
        if (o.pending == null) return error.NoTransaction;
        try o.ensureReferenceIndexForHelper(base);
        return initWithoutPreparingIndex(o, base, entropy);
    }
    pub fn initWithoutPreparingIndex(o: *edit.EditOverlay, base: edit.Base, entropy: []const u8) !Batch {
        if (o.pending == null) return error.NoTransaction;
        return .{ .o = o, .base = base, .arena = .init(o.allocator), .own = .init(o.allocator), .entropy = entropy };
    }
    pub fn deinit(self: *Batch) void {
        self.own.deinit();
        self.arena.deinit();
    }
    fn a(self: *Batch) std.mem.Allocator {
        return self.arena.allocator();
    }
    fn memberships(self: *Batch) *Memberships {
        return self.shared orelse &self.own;
    }
    fn relationshipOf(self: *Batch, id: u64) !*Relationship {
        return self.memberships().get(self.o, self.base, id);
    }
    fn recordValueRoutes(self: *Batch, selected_ids: []const u64, target_set: u64, target_property: u64) !void {
        if (!self.collect_results) return;
        try self.value_results.ensureUnusedCapacity(self.a(), selected_ids.len);
        for (selected_ids) |product| self.value_results.appendAssumeCapacity(.{ .product = product, .set = target_set, .property = target_property });
    }
    fn sync(self: *Batch) !void {
        if (self.o.reference_index) |*index| try index.sync(self.o, self.base);
    }
    fn guid(self: *Batch, role: GuidRole, related: u64) ![22]u8 {
        try self.sync();
        const id = if (self.guid_source) |source| try source.mint(source.context, role, related) else id: {
            if (self.entropy.len < 16) return error.InsufficientEntropy;
            const bits = self.entropy[0..16].*;
            self.entropy = self.entropy[16..];
            self.entropy_used += 16;
            break :id globalId(bits);
        };
        const entry = try self.minted.getOrPut(self.a(), id);
        if (entry.found_existing) return error.DuplicateGlobalId;
        entry.value_ptr.* = if (self.o.reference_index) |*index| blk: {
            const borrow_guard = cold_host.memory.borrowReferenceIndex();
            defer borrow_guard.release();
            break :blk if (index.mayHaveBaseGuid(id) or index.stagedGuidCount(id) != 0 or try index.hasBulkGuid(self.o, self.base, id)) 0 else std.math.maxInt(u32);
        } else 0;
        return id;
    }
    /// Only minted IDs are retained. One raw live-root pass at flush checks
    /// collisions with base, replacements and creations, including escaped IDs.
    fn verifyMinted(self: *Batch) !void {
        if (self.minted.count() == 0) return;
        try self.sync();
        if (self.o.reference_index) |*index| {
            const borrow_guard = cold_host.memory.borrowReferenceIndex();
            defer borrow_guard.release();
            var minted = self.minted.iterator();
            while (minted.next()) |entry| {
                if (entry.value_ptr.* != std.math.maxInt(u32)) continue;
                if (index.stagedGuidCount(entry.key_ptr.*) > 1) return error.DuplicateGlobalId;
            }
        }
        var hits = self.minted.valueIterator();
        var needs_exact = false;
        while (hits.next()) |count| if (count.* != std.math.maxInt(u32)) {
            needs_exact = true;
        };
        if (!needs_exact) return;
        var candidates: std.AutoHashMapUnmanaged([22]u8, void) = .empty;
        var minted_entries = self.minted.iterator();
        while (minted_entries.next()) |entry| {
            if (entry.value_ptr.* != std.math.maxInt(u32)) try candidates.put(self.a(), entry.key_ptr.*, {});
            entry.value_ptr.* = std.math.maxInt(u32);
        }
        var counts = self.minted.valueIterator();
        const is_root = reference.holderTypes(self.base, &.{"IFCROOT"});
        // A batch can mint then delete an intermediate relationship. Only IDs
        // assigned to final live new roots are collision candidates at flush.
        if (self.o.pending) |pending| for (pending.created.items) |created| {
            const state = self.o.stagedState(self.base, created.row);
            if (state != .record) continue;
            const t = state.record.type_id;
            if (t >= is_root.len or !is_root[t]) continue;
            const raw = edit.EditOverlay.attr(self.o.bytes(self.base, state.record), 0) orelse continue;
            if (raw.len == 24 and raw[0] == '\'' and raw[23] == '\'') {
                if (self.minted.getPtr(raw[1..23].*)) |count| {
                    if (candidates.contains(raw[1..23].*)) count.* = 0;
                }
            }
        };
        // A flush checks a few IDs (two for an added set): compare canonical
        // records' bytes on the stack, decoding only the other records.
        var active: ActiveGuids = .{};
        var fast = true;
        var remaining = self.minted.iterator();
        while (remaining.next()) |entry| if (entry.value_ptr.* != std.math.maxInt(u32)) {
            fast = fast and active.add(entry.key_ptr);
        };
        var count_roots: struct {
            batch: *Batch,
            active: ?*const ActiveGuids,
            fn visit(c: *@This(), _: u32, entry: edit.Entry) !void {
                const text = c.batch.o.bytes(c.batch.base, entry);
                if (c.active) |keys| if (canonicalGuid(text)) |raw| return c.tally(keys.find(raw) orelse return);
                try c.tally(reference.guidFromText(text) orelse return);
            }
            fn tally(c: *@This(), key: [22]u8) !void {
                if (c.batch.minted.getPtr(key)) |seen| {
                    if (seen.* == std.math.maxInt(u32)) return;
                    seen.* += 1;
                    if (seen.* > 1) return error.DuplicateGlobalId;
                }
            }
        } = .{ .batch = self, .active = if (fast) &active else null };
        try self.eachRowOfTypes(is_root, &count_roots);
        counts = self.minted.valueIterator();
        while (counts.next()) |count| if (count.* != 1 and count.* != std.math.maxInt(u32)) return error.DuplicateGlobalId;
    }
    fn holders(self: *Batch, target: u64) ![]const u64 {
        return self.o.referenceHolders(self.base, target, self.a());
    }
    fn soleHolder(self: *Batch, target: u64, holder: u64) !bool {
        if (self.o.reference_index) |*index| {
            const borrow_guard = cold_host.memory.borrowReferenceIndex();
            defer borrow_guard.release();
            return index.soleHolder(self.o, self.base, target, try rowFor(self.o, self.base, holder), self.a());
        }
        const all = try self.holders(target);
        return all.len == 1 and all[0] == holder;
    }
    fn holdersOf(self: *Batch, target: u64, comptime roots: []const []const u8) ![]const u64 {
        return self.o.referenceHoldersOfTypes(self.base, target, reference.holderTypes(self.base, roots), self.a());
    }
    fn ownersFor(self: *Batch, set: u64) ![]const Owner {
        var result: Owners = .empty;
        for (try self.holdersOf(set, &.{ "IFCTYPEOBJECT", "IFCRELDEFINESBYPROPERTIES" })) |id| {
            const row = try rowFor(self.o, self.base, id);
            const state = self.o.stagedState(self.base, row);
            const t = state.record.type_id;
            const typed = reference.isA(self.base, t, "IFCTYPEOBJECT");
            const item = if (typed) null else try self.relationshipOf(id);
            const definitions = if (item) |found| found.definitions else try references(self.a(), edit.EditOverlay.attr(self.o.bytes(self.base, state.record), 5) orelse return error.InvalidPropertyGraph);
            if (contains(definitions, set)) try result.append(self.a(), .{ .id = id, .relationship = item });
        }
        return result.items;
    }
    const Taken = struct { relationship: *Relationship, products: IDs = .empty };
    const Selection = struct {
        /// The selected products that own the set directly.
        direct: IdMap(void) = .empty,
        /// The selection holds every member and no type object shares the set.
        exclusive: bool = true,
        taken: std.ArrayList(Taken) = .empty,
    };
    /// Where the selected products own a set. Walks the shorter side of each
    /// relationship, so neither one large relationship nor many small ones
    /// cost products times members.
    fn select(self: *Batch, owners: []const Owner, ids: []const u64) !Selection {
        var result: Selection = .{};
        var wanted: IdMap(void) = .empty;
        try wanted.ensureTotalCapacity(self.a(), @intCast(ids.len));
        for (ids) |id| wanted.putAssumeCapacity(id, {});
        for (owners) |owner| {
            const item = owner.relationship orelse {
                if (wanted.contains(owner.id)) try result.direct.put(self.a(), owner.id, {}) else result.exclusive = false;
                continue;
            };
            var taken: Taken = .{ .relationship = item };
            if (item.live.count() < ids.len) {
                var live = item.live.keyIterator();
                while (live.next()) |id| if (wanted.contains(id.*)) try taken.products.append(self.a(), id.*);
            } else for (ids) |id| if (item.has(id)) try taken.products.append(self.a(), id);
            if (taken.products.items.len != item.live.count()) result.exclusive = false;
            if (taken.products.items.len == 0) continue;
            for (taken.products.items) |id| try result.direct.put(self.a(), id, {});
            try result.taken.append(self.a(), taken);
        }
        return result;
    }
    fn hasType(self: *Batch, product: u64, type_id: u64) !bool {
        if (self.product_types.get(product)) |types| return contains(types, type_id);
        var types: IDs = .empty;
        for (try self.holdersOf(product, &.{"IFCRELDEFINESBYTYPE"})) |id| {
            const item = try self.relationshipOf(id);
            if (item.has(product)) try types.appendSlice(self.a(), item.definitions);
        }
        try self.product_types.put(self.a(), product, types.items);
        return contains(types.items, type_id);
    }
    fn occurrenceSets(self: *Batch, product: u64) ![]const u64 {
        var sets: IDs = .empty;
        for (try self.holdersOf(product, &.{"IFCRELDEFINESBYPROPERTIES"})) |id| {
            const item = try self.relationshipOf(id);
            if (!item.has(product)) continue;
            for (item.definitions) |set| if (!contains(sets.items, set)) try sets.append(self.a(), set);
        }
        return sets.items;
    }
    fn problem(self: *Batch, id: u64, err: anyerror, expected_type: ?[]const u8) anyerror {
        const row = rowFor(self.o, self.base, id) catch null;
        const type_id = if (row) |r| self.o.stagedState(self.base, r).record.type_id else edit.unknown_type;
        self.o.last_write_failure = .{
            .entity = id,
            .cause = err,
            .expected_type = expected_type,
            .entity_type = if (type_id != edit.unknown_type) self.base.store.opaqueTypeName(type_id) orelse self.base.schema.entityName(type_id) else null,
            .reason = switch (err) {
                error.OpaqueEntityNotEditable => .entity_not_editable,
                error.NotRelationship, error.WrongEntityType, error.NotProduct, error.NotPropertySet, error.NotSingleValue, error.NotPropertyRelationship => .wrong_entity_type,
                error.ProductDoesNotOwnSet => .product_not_owner,
                error.OwnerHistoryRequired => .owner_history_required,
                error.DuplicateProperty => .duplicate_property,
                error.AmbiguousOccurrenceSet => .ambiguous_occurrence_set,
                else => .invalid_value,
            },
        };
        return err;
    }
    fn requireType(self: *Batch, id: u64, expected: []const u8, err: anyerror) !void {
        const row = try rowFor(self.o, self.base, id);
        const actual = self.o.stagedState(self.base, row).record.type_id;
        checks.requireEditableType(self.base, actual) catch |failure| return self.problem(id, failure, null);
        if (actual == edit.unknown_type or !self.base.schema.isA(actual, self.base.schema.entityIndex(expected).?))
            return self.problem(id, err, expected);
    }
    fn products(self: *Batch, ids: []const u64) !void {
        if (ids.len == 0) return error.EmptyProducts;
        const product_type = self.base.schema.entityIndex("IFCOBJECTDEFINITION").?;
        var seen: IdMap(void) = .empty;
        if (ids.len > 16) try seen.ensureTotalCapacity(self.a(), @intCast(ids.len));
        // Type checks depend only on the type: selections are mostly one class.
        var last_type: ?u16 = null;
        for (ids, 0..) |id, i| {
            const dup = if (ids.len <= 16)
                contains(ids[0..i], id)
            else
                seen.getOrPutAssumeCapacity(id).found_existing;
            if (dup) return self.problem(id, error.DuplicateProduct, null);
            const row = try rowFor(self.o, self.base, id);
            const actual = self.o.stagedState(self.base, row).record.type_id;
            if (actual == last_type) continue;
            checks.requireEditableType(self.base, actual) catch |failure| return self.problem(id, failure, null);
            if (actual == edit.unknown_type or !self.base.schema.isA(actual, product_type))
                return self.problem(id, error.NotProduct, "IFCOBJECTDEFINITION");
            last_type = actual;
        }
    }
    fn refsValue(self: *Batch, ids: []const u64) !Value {
        const values = try self.a().alloc(Value, ids.len);
        for (values, ids) |*value, id| value.* = .{ .ref = id };
        return .{ .list = values };
    }
    fn ownerHistoryRows(self: *Batch) ![]const u32 {
        var rows: std.ArrayList(u32) = .empty;
        if (self.o.reference_index) |*index| {
            {
                const borrow_guard = cold_host.memory.borrowReferenceIndex();
                defer borrow_guard.release();
                try rows.appendSlice(self.a(), index.owner_rows);
            }
            // Raw replacement can turn any original base type into OwnerHistory.
            var touched = self.o.touched_map.keyIterator();
            while (touched.next()) |row| try rows.append(self.a(), row.*);
            const type_id = self.base.schema.entityIndex("IFCOWNERHISTORY").?;
            if (self.o.per_type_appended.get(type_id)) |appended| try rows.appendSlice(self.a(), appended.items);
            var overrides = self.o.bulk_overrides.iterator();
            while (overrides.next()) |item| {
                const state = item.value_ptr.*;
                if (state == .record and state.record.type_id == type_id) try rows.append(self.a(), item.key_ptr.*);
            }
            if (self.o.pending) |pending| {
                var staged = pending.latest.keyIterator();
                while (staged.next()) |row| try rows.append(self.a(), row.*);
            }
            wasm_sort.sortUnstable(u32, rows.items, {}, std.sort.asc(u32));
        } else {
            var collect: struct {
                batch: *Batch,
                rows: *std.ArrayList(u32),
                fn visit(c: *@This(), row: u32, _: edit.Entry) !void {
                    try c.rows.append(c.batch.a(), row);
                }
            } = .{ .batch = self, .rows = &rows };
            try self.eachRowOfTypes(reference.holderTypes(self.base, &.{"IFCOWNERHISTORY"}), &collect);
            wasm_sort.sortUnstable(u32, rows.items, {}, std.sort.asc(u32));
        }
        return rows.items;
    }
    fn history(self: *Batch, requested: OwnerHistory) !Value {
        return switch (requested) {
            .omitted => if (self.base.schema == .ifc2x3) error.OwnerHistoryRequired else .omitted,
            .existing => |id| blk: {
                const row = try rowFor(self.o, self.base, id);
                if (self.o.stagedState(self.base, row).record.type_id != self.base.schema.entityIndex("IFCOWNERHISTORY").?) return self.problem(id, error.InvalidOwnerHistory, "IFCOWNERHISTORY");
                break :blk .{ .ref = id };
            },
            .create_or_reuse => |request| blk: {
                for ([_]struct { id: u64, type_name: []const u8 }{ .{ .id = request.user, .type_name = "IFCPERSONANDORGANIZATION" }, .{ .id = request.application, .type_name = "IFCAPPLICATION" } }) |item| {
                    const row = try rowFor(self.o, self.base, item.id);
                    if (self.o.stagedState(self.base, row).record.type_id != self.base.schema.entityIndex(item.type_name).?) return self.problem(item.id, error.InvalidOwnerHistory, item.type_name);
                }
                if (request.timestamp < 0) return error.InvalidOwnerHistory;
                for (try self.ownerHistoryRows()) |index| {
                    const state = self.o.stagedState(self.base, @intCast(index));
                    if (state != .record or state.record.type_id != self.base.schema.entityIndex("IFCOWNERHISTORY").?) continue;
                    const text = self.o.bytes(self.base, state.record);
                    const users = try references(self.a(), edit.EditOverlay.attr(text, 0) orelse continue);
                    const apps = try references(self.a(), edit.EditOverlay.attr(text, 1) orelse continue);
                    if (users.len == 1 and apps.len == 1 and users[0] == request.user and apps[0] == request.application)
                        break :blk .{ .ref = self.o.idAt(self.base, @intCast(index)) };
                }
                break :blk .{ .ref = try self.o.createTyped(self.base, "IFCOWNERHISTORY", &.{ .{ .ref = request.user }, .{ .ref = request.application }, .omitted, .{ .enumeration = "ADDED" }, .{ .integer = request.timestamp }, .omitted, .omitted, .{ .integer = request.timestamp } }) };
            },
        };
    }
    fn relationship(self: *Batch, ids: []const u64, set: u64, owner: Value, role: GuidRole) !u64 {
        const id = try self.guid(role, 0);
        return checks.create(.property_batch, self.o, self.base, "IFCRELDEFINESBYPROPERTIES", &.{ .{ .string = &id }, owner, .omitted, .omitted, try self.refsValue(ids), .{ .ref = set } });
    }
    fn isType(self: *Batch, id: u64) !bool {
        const row = try rowFor(self.o, self.base, id);
        return reference.isA(self.base, self.o.stagedState(self.base, row).record.type_id, "IFCTYPEOBJECT");
    }

    /// Type owners hold the definition directly. Only occurrences and
    /// contexts participate in IfcRelDefinesByProperties.
    fn assign(self: *Batch, ids: []const u64, previous: ?u64, set: u64, owner: Value, role: GuidRole) !void {
        var occurrences: ?IDs = null;
        for (ids, 0..) |id, i| {
            if (!try self.isType(id)) {
                if (occurrences) |*related| try related.append(self.a(), id);
                continue;
            }
            if (occurrences == null) {
                occurrences = try IDs.initCapacity(self.a(), ids.len);
                try occurrences.?.appendSlice(self.a(), ids[0..i]);
            } else if (self.base.schema == .ifc2x3) {
                // IfcPropertySetDefinition.DefinesType is SET [0:1] in
                // IFC2X3. This operation produces exactly one definition.
                return self.problem(id, error.InvalidPropertyRequest, null);
            }
            const text = try record(self.o, self.base, id);
            const listed = try references(self.a(), edit.EditOverlay.attr(text, 5) orelse return error.InvalidPropertyGraph);
            var next: IDs = .empty;
            for (listed) |old| try next.append(self.a(), if (previous == old) set else old);
            if (previous == null) try next.append(self.a(), set);
            try self.o.setAttribute(self.base, id, 5, try self.refsValue(next.items));
        }
        const related = if (occurrences) |list| list.items else ids;
        if (related.len != 0) _ = try self.relationship(related, set, owner, role);
    }

    fn createQuantity(self: *Batch, property: Property) !u64 {
        if (property.value != .typed) return error.InvalidPropertyRequest;
        const typed = property.value.typed;
        for (quantity_types) |kind| {
            if (!std.ascii.eqlIgnoreCase(kind.measure, typed.name)) continue;
            const type_id = self.base.schema.entityIndex(kind.entity) orelse return error.InvalidPropertyRequest;
            const attrs = [_]Value{ .{ .string = property.name }, .omitted, .omitted, typed.value.*, .omitted };
            const count: usize = if (self.base.schema.attrIndex(type_id, "Formula") != null) 5 else 4;
            return self.o.createTyped(self.base, kind.entity, attrs[0..count]);
        }
        return error.InvalidPropertyRequest;
    }

    pub fn addSet(self: *Batch, ids: []const u64, set_name: []const u8, properties: []const Property, requested_history: OwnerHistory) !u64 {
        errdefer self.o.abort();
        return self.addDefinition(.property, ids, set_name, properties, requested_history);
    }
    pub fn addDefinition(self: *Batch, kind: SetKind, ids: []const u64, set_name: []const u8, properties: []const Property, requested_history: OwnerHistory) !u64 {
        errdefer self.o.abort();
        try self.products(ids);
        try self.sync();
        try self.checkOccurrenceNames(ids, &.{}, &.{}, set_name);
        if (properties.len == 0) return error.EmptyProperties;
        const owner = self.history(requested_history) catch |err| return if (err == error.OwnerHistoryRequired) self.problem(ids[0], err, "IFCOWNERHISTORY") else err;
        const properties_ids = try self.a().alloc(u64, properties.len);
        for (properties, 0..) |property, i| {
            self.property_request_index = i;
            for (properties[0..i]) |previous| if (std.mem.eql(u8, previous.name, property.name)) return self.problem(ids[0], error.DuplicateProperty, null);
            if (kind == .quantity) {
                properties_ids[i] = try self.createQuantity(property);
                continue;
            }
            try singleValue(self.o, self.base, 0, property.value);
            properties_ids[i] = try self.o.createTyped(self.base, "IFCPROPERTYSINGLEVALUE", &.{ .{ .string = property.name }, .omitted, property.value, .omitted });
        }
        self.property_request_index = null;
        const guid_value = try self.guid(.pset, 0);
        const members = try self.refsValue(properties_ids);
        const set = switch (kind) {
            .property => try checks.create(.property_batch, self.o, self.base, "IFCPROPERTYSET", &.{ .{ .string = &guid_value }, owner, .{ .string = set_name }, .omitted, members }),
            .quantity => try checks.create(.property_batch, self.o, self.base, "IFCELEMENTQUANTITY", &.{ .{ .string = &guid_value }, owner, .{ .string = set_name }, .omitted, .omitted, members }),
        };
        try self.assign(ids, null, set, owner, .rel_defines);
        try self.sync();
        return set;
    }
    fn clone(self: *Batch, id: u64) !u64 {
        const body = try record(self.o, self.base, id);
        // Inter-record trivia and tolerated stray bytes belong to the source,
        // never to the new statement (as with typed attribute replacement).
        const text = body[0..try cold_host.writer.statementEnd(body)];
        var tokens = Tokenizer.init(text);
        if (try tokens.next() != .ref_ or try tokens.next() != .equals) return error.InvalidPropertyGraph;
        const equals = tokens.position() - 1;
        const new_id = try self.o.reserveIds(self.base, 1);
        const statement = try std.fmt.allocPrint(self.a(), "#{d}{s}", .{ new_id, text[equals..] });
        _ = try self.o.create(self.base, statement);
        return new_id;
    }
    fn ownerValue(self: *Batch, text: []const u8, fallback: OwnerHistory) !Value {
        const ids = try references(self.a(), edit.EditOverlay.attr(text, 1) orelse return error.InvalidPropertyGraph);
        if (ids.len == 1) return self.history(.{ .existing = ids[0] });
        return self.history(fallback) catch |err| {
            if (err == error.OwnerHistoryRequired) {
                var tokens = Tokenizer.init(text);
                const first = try tokens.next();
                if (first == .ref_) return self.problem(try referenceId(first.ref_), err, "IFCOWNERHISTORY");
            }
            return err;
        };
    }
    fn setKind(self: *Batch, id: u64) !SetKind {
        const row = try rowFor(self.o, self.base, id);
        const t = self.o.stagedState(self.base, row).record.type_id;
        if (t == self.base.schema.entityIndex("IFCELEMENTQUANTITY")) return .quantity;
        if (t == self.base.schema.entityIndex("IFCPROPERTYSET")) return .property;
        return self.problem(id, error.NotPropertySet, "IFCPROPERTYSET");
    }

    fn checkPropertyType(self: *Batch, kind: SetKind, id: u64) !bool {
        if (kind == .property and self.o.stagedState(self.base, try rowFor(self.o, self.base, id)).record.type_id == self.base.schema.entityIndex("IFCPROPERTYENUMERATEDVALUE")) return true;
        try self.requireType(id, if (kind == .quantity) "IFCPHYSICALSIMPLEQUANTITY" else "IFCPROPERTYSINGLEVALUE", error.NotSingleValue);
        return false;
    }

    fn writeValue(self: *Batch, checked: Checked, id: u64, request: Edit) !void {
        if (checked.enumerated and request.value != .omitted)
            return self.o.setAttribute(self.base, id, 2, .{ .list = &.{request.value} });
        if (checked.kind == .quantity) return self.o.setAttribute(self.base, id, 3, request.value);
        return self.o.setPropertyValue(self.base, id, request.value, request.value_type);
    }

    pub fn editValue(self: *Batch, input: Edit) !u64 {
        var request = input;
        errdefer self.o.abort();
        try self.products(request.products);
        try self.sync();
        const kind = try self.setKind(request.set);
        const member_index = kind.memberIndex();
        if (kind == .quantity and (request.create_name != null or request.value_type != null)) return error.InvalidPropertyRequest;
        const original = try record(self.o, self.base, request.set);
        const creating = request.create_name != null;
        if (request.create_name) |property_name| {
            for (try references(self.a(), edit.EditOverlay.attr(original, member_index) orelse return error.NotPropertySet)) |candidate| {
                if (sameName(try name(self.a(), try record(self.o, self.base, candidate), 0), property_name)) return error.DuplicateProperty;
            }
            request.value = try self.wrapSingleValue(request, 0);
            try singleValue(self.o, self.base, 0, request.value);
            request.property = try self.o.createTyped(self.base, "IFCPROPERTYSINGLEVALUE", &.{ .{ .string = property_name }, .omitted, request.value, .omitted });
            request.new_property = true;
        }
        // Resolve existence before testing membership: an absent property is
        // different from an existing property belonging to another definition.
        const property_text = try record(self.o, self.base, request.property);
        _ = try self.checkPropertyType(kind, request.property);
        const members = try references(self.a(), edit.EditOverlay.attr(original, member_index) orelse return error.NotPropertySet);
        const source = try self.source_properties.getOrPut(self.a(), request.set);
        if (!source.found_existing) source.value_ptr.* = members;
        if (!creating and !contains(members, request.property) and !contains(source.value_ptr.*, request.property)) return error.PropertyNotInSet;
        const set_name = try name(self.a(), original, 2);
        const property_name = try name(self.a(), property_text, 0);
        if (request.scope == .shared_definition) {
            var effective = request;
            effective.set = self.definition_routes.get(request.set) orelse request.set;
            const effective_members = if (effective.set == request.set) members else try references(self.a(), edit.EditOverlay.attr(try record(self.o, self.base, effective.set), member_index).?);
            if (!creating and !contains(effective_members, request.property)) {
                for (effective_members) |candidate| {
                    if (sameName(try name(self.a(), try record(self.o, self.base, candidate), 0), property_name)) {
                        effective.property = candidate;
                        break;
                    }
                } else return error.PropertyNotInSet;
            }
            return self.editValueImpl(effective, creating);
        }
        const Key = struct { set: u64, property: u64, missing: bool };
        const Group = struct { key: Key, products: IDs = .empty };
        var groups: std.ArrayList(Group) = .empty;
        var group_index: std.AutoHashMapUnmanaged(Key, usize) = .empty;
        const owners = try self.ownersFor(request.set);
        const owned = try self.select(owners, request.products);
        // Resolve the effective occurrence set before changing any records. A
        // later edit of another inherited property extends that same override.
        for (request.products) |product| {
            const direct = owned.direct.contains(product);
            var inherited = false;
            for (owners) |owner| if (owner.relationship == null and try self.hasType(product, owner.id)) {
                inherited = true;
            };
            const routed = self.routeOf(product, request.set);
            if (!direct and !inherited and routed == null) return self.problem(product, error.ProductDoesNotOwnSet, null);
            if (!direct and routed == null and set_name == null) return self.problem(product, error.UnnamedInheritedPropertySet, null);
            var target = routed orelse request.set;
            var property = request.property;
            var missing = creating;
            if (routed != null or (!creating and !contains(members, request.property))) {
                const target_text = try record(self.o, self.base, target);
                missing = true;
                for (try references(self.a(), edit.EditOverlay.attr(target_text, member_index).?)) |candidate| {
                    if (sameName(try name(self.a(), try record(self.o, self.base, candidate), 0), property_name)) {
                        if (creating) return error.DuplicateProperty;
                        property = candidate;
                        missing = false;
                        break;
                    }
                }
            } else if (!direct) {
                for (try self.occurrenceSets(product)) |set_id| {
                    if (set_id == request.set) continue;
                    const text = try record(self.o, self.base, set_id);
                    const row = try rowFor(self.o, self.base, set_id);
                    if (self.o.stagedState(self.base, row).record.type_id != self.base.schema.entityIndex(if (kind == .quantity) "IFCELEMENTQUANTITY" else "IFCPROPERTYSET").?) continue;
                    if (!sameName(try name(self.a(), text, 2), set_name)) continue;
                    if (target != request.set) return self.problem(product, error.AmbiguousOccurrenceSet, null);
                    target = set_id;
                    missing = true;
                    for (try references(self.a(), edit.EditOverlay.attr(text, member_index) orelse return error.InvalidPropertyGraph)) |candidate| {
                        if (sameName(try name(self.a(), try record(self.o, self.base, candidate), 0), property_name)) {
                            if (creating) return error.DuplicateProperty;
                            property = candidate;
                            missing = false;
                            break;
                        }
                    }
                }
            }
            const slot = try group_index.getOrPut(self.a(), .{ .set = target, .property = property, .missing = missing });
            if (!slot.found_existing) {
                slot.value_ptr.* = groups.items.len;
                try groups.append(self.a(), .{ .key = slot.key_ptr.* });
            }
            try groups.items[slot.value_ptr.*].products.append(self.a(), product);
        }
        var result: u64 = 0;
        for (groups.items) |group| {
            result = try self.editValueImpl(.{ .products = group.products.items, .set = group.key.set, .property = group.key.property, .value = request.value, .owner_history = request.owner_history, .value_type = request.value_type, .new_property = request.new_property }, group.key.missing);
            for (group.products.items) |product| {
                const list = try self.routes.getOrPut(self.a(), product);
                if (!list.found_existing) list.value_ptr.* = .empty;
                for (list.value_ptr.items) |*route| if (route.to == group.key.set) {
                    route.to = result;
                };
                try self.putRoute(list.value_ptr, request.set, result);
                try self.putRoute(list.value_ptr, group.key.set, result);
            }
        }
        return result;
    }
    fn wrapSingleValue(self: *Batch, request: Edit, existing_property: u64) !Value {
        if (request.value == .typed or request.value == .omitted) return request.value;
        switch (request.value) {
            .list, .ref, .derived => return error.ExpectedTypedPropertyValue,
            else => {},
        }
        const wrapper: []const u8 = request.value_type orelse blk: {
            if (existing_property == 0) return error.ExpectedTypedPropertyValue;
            const previous = cold_host.parser_lazy_value.scan(edit.EditOverlay.attr(try record(self.o, self.base, existing_property), 2) orelse return error.InvalidPropertyGraph) orelse return error.InvalidPropertyGraph;
            if (previous.kind == .typed) break :blk try self.a().dupe(u8, previous.payload);
            const row = try rowFor(self.o, self.base, existing_property);
            const committed = self.o.state(self.base, row);
            if (previous.kind == .omitted and committed == .record) {
                if (edit.EditOverlay.attr(self.o.bytes(self.base, committed.record), 2)) |orig| {
                    if (cold_host.parser_lazy_value.scan(orig)) |orig_val| {
                        if (orig_val.kind == .typed) break :blk try self.a().dupe(u8, orig_val.payload);
                    }
                }
            }
            return error.ExpectedTypedPropertyValue;
        };
        const boxed = try self.a().create(Value);
        boxed.* = request.value;
        return .{ .typed = .{ .name = wrapper, .value = boxed } };
    }

    const Checked = struct { kind: SetKind, enumerated: bool, set_text: []const u8, property_ids: []const u64 };
    /// Value, set and property checks shared by the product and type paths.
    fn checkValueRequest(self: *Batch, request: *Edit, missing: bool) !Checked {
        try self.sync();
        const kind = try self.setKind(request.set);
        const enumerated = try self.checkPropertyType(kind, request.property);
        if (enumerated) {
            const choices = try Enumeration.read(self.o, self.base, request.property);
            var input = request.*;
            if (input.value_type == null) input.value_type = choices.wrapper;
            request.value = try self.wrapSingleValue(input, 0);
            try choices.validate(self.o, request.*);
        } else if (kind == .property) {
            request.value = try self.wrapSingleValue(request.*, request.property);
            try singleValue(self.o, self.base, request.property, request.value);
        } else switch (request.value) {
            .real32, .real64, .integer => {},
            else => return error.InvalidPropertyRequest,
        }
        if (!enumerated and request.value == .typed) {
            const previous = cold_host.parser_lazy_value.scan(edit.EditOverlay.attr(try record(self.o, self.base, request.property), 2) orelse return error.InvalidPropertyGraph) orelse return error.InvalidPropertyGraph;
            if (request.value_type) |explicit| {
                if (!std.ascii.eqlIgnoreCase(explicit, request.value.typed.name)) {
                    self.o.last_write_failure = .{ .entity = request.property, .attribute = 2, .reason = .value_kind, .entity_type = "IFCPROPERTYSINGLEVALUE", .attribute_name = "NominalValue", .expected_kind = explicit, .received_kind = @tagName(request.value.typed.value.*) };
                    return error.WriteCheckFailed;
                }
            } else if (previous.kind == .typed and !std.ascii.eqlIgnoreCase(previous.payload, request.value.typed.name)) {
                self.o.last_write_failure = .{ .entity = request.property, .attribute = 2, .reason = .property_type_change, .entity_type = "IFCPROPERTYSINGLEVALUE", .attribute_name = "NominalValue", .expected_kind = previous.payload, .received_kind = @tagName(request.value.typed.value.*) };
                return error.WriteCheckFailed;
            }
        }
        const set_text = try record(self.o, self.base, request.set);
        const property_ids = try references(self.a(), edit.EditOverlay.attr(set_text, kind.memberIndex()) orelse return error.InvalidPropertyGraph);
        if (!missing and !contains(property_ids, request.property)) return error.PropertyNotInSet;
        return .{ .kind = kind, .enumerated = enumerated, .set_text = set_text, .property_ids = property_ids };
    }
    fn otherHolders(self: *Batch, set: u64, owners: []const Owner) !bool {
        for (try self.holders(set)) |holder| {
            for (owners) |owner| {
                if (owner.id == holder) break;
            } else if (!try isSetMetadataHolder(self.o, self.base, holder, set)) return true;
        }
        return false;
    }
    fn editValueImpl(self: *Batch, input: Edit, missing: bool) anyerror!u64 {
        var request = input;
        errdefer self.o.abort();
        try self.products(request.products);
        const checked = try self.checkValueRequest(&request, missing);
        const set_text = checked.set_text;
        const property_ids = checked.property_ids;
        const owners = try self.ownersFor(request.set);
        const owned = try self.select(owners, request.products);
        var inherited = false;
        for (request.products) |product| {
            if (owned.direct.contains(product)) continue;
            const typed = for (owners) |owner| {
                if (owner.relationship == null and try self.hasType(product, owner.id)) break true;
            } else false;
            if (!typed and !(request.scope == .shared_definition and self.routeOf(product, request.set) != null)) return self.problem(product, error.ProductDoesNotOwnSet, null);
            inherited = true;
        }
        // Mixed occurrence/type ownership can share one full split set. A
        // wholly inherited selection needs only the changed property override.
        inherited = inherited and owned.direct.count() == 0;
        // A set with holders outside its known owners is never written in
        // place for a product selection: that selection gets a split.
        const shared = request.scope == .shared_definition;
        if (shared or (owned.exclusive and !inherited)) {
            const other = try self.otherHolders(request.set, owners);
            if (shared or !other) return self.writeShared(request, missing, owners, checked, other);
        }
        const replacement = if (missing and request.new_property) request.property else try self.clone(request.property);
        try self.writeValue(checked, replacement, request);
        const owner = try self.ownerValue(set_text, request.owner_history);
        const new_set = try self.clone(request.set);
        const new_guid = try self.guid(.split_pset, 0);
        try self.o.setAttribute(self.base, new_set, 0, .{ .string = &new_guid });
        try self.o.setAttribute(self.base, new_set, 1, owner);
        const ids = if (inherited) try self.a().dupe(u64, &.{replacement}) else try self.a().alloc(u64, property_ids.len + @intFromBool(missing));
        if (!inherited) {
            @memcpy(ids[0..property_ids.len], property_ids);
            if (missing) ids[property_ids.len] = replacement;
        }
        if (!inherited) for (ids) |*id| if (id.* == request.property) {
            id.* = replacement;
        };
        try self.o.setAttribute(self.base, new_set, checked.kind.memberIndex(), try self.refsValue(ids));
        if (!inherited) for (owned.taken.items) |taken| {
            const item = taken.relationship;
            if (item.definitions.len != 1) {
                // Preserve the selected products' memberships of the other
                // definitions in an IFC4 IfcPropertySetDefinitionSet SELECT.
                var preserved: IDs = .empty;
                for (item.definitions) |definition| if (definition != request.set) {
                    try preserved.append(self.a(), definition);
                };
                if (preserved.items.len != 0) {
                    // In member order, which the selection need not follow.
                    var moved: IdMap(void) = .empty;
                    for (taken.products.items) |id| try moved.put(self.a(), id, {});
                    var selected: IDs = .empty;
                    for (item.members) |id| if (moved.contains(id)) try selected.append(self.a(), id);
                    try self.splitPropertyRelationship(item.id, selected.items, preserved.items);
                }
            }
            for (taken.products.items) |id| _ = item.live.remove(id);
            try self.memberships().change(item);
        };
        try self.assign(request.products, request.set, new_set, owner, .split_rel);
        try self.sync();
        try self.recordValueRoutes(request.products, new_set, replacement);
        return new_set;
    }
    /// Write `request.set` for its known owners. With shared scope and holders
    /// outside them, the owners get a replacement set; otherwise the set is
    /// written in place. Products are not re-checked here.
    fn writeShared(self: *Batch, request: Edit, missing: bool, owners: []const Owner, checked: Checked, other_holders: bool) anyerror!u64 {
        const set_text = checked.set_text;
        const property_ids = checked.property_ids;
        if (other_holders and request.scope == .shared_definition) {
            // Explicit scope covers the discovered definition owners. Preserve
            // arbitrary extra holders by replacing that definition for all known
            // relationships/type objects instead of mutating their shared body.
            const replacement_set = try self.clone(request.set);
            const id = try self.guid(.replacement_pset, 0);
            try self.o.setAttribute(self.base, replacement_set, 0, .{ .string = &id });
            try self.o.setAttribute(self.base, replacement_set, 1, try self.ownerValue(set_text, request.owner_history));
            for (owners) |owner| {
                const definitions = if (owner.relationship) |item| item.definitions else try references(self.a(), edit.EditOverlay.attr(try record(self.o, self.base, owner.id), 5).?);
                const replaced = try self.memberships().arena.allocator().dupe(u64, definitions);
                for (replaced) |*definition| if (definition.* == request.set) {
                    definition.* = replacement_set;
                };
                const value = try self.refsValue(replaced);
                if (owner.relationship) |item| {
                    item.definitions = replaced;
                } else {
                    try self.o.setAttribute(self.base, owner.id, 5, value);
                    continue;
                }
                if (replaced.len == 1) {
                    try self.o.setAttribute(self.base, owner.id, 5, .{ .ref = replaced[0] });
                } else {
                    try self.o.setAttribute(self.base, owner.id, 5, .{ .typed = .{ .name = "IFCPROPERTYSETDEFINITIONSET", .value = &value } });
                }
            }
            try self.definition_routes.put(self.a(), request.set, replacement_set);
            var next = request;
            next.set = replacement_set;
            return if (request.products.len == 0) self.editSharedImpl(next, missing) else self.editValueImpl(next, missing);
        }
        const kept = if (self.keep_records) |records| records.contains(request.property) else false;
        // A kept record is shared by many sets: skip its holder query, which
        // would list every one of them on each write.
        const sole_owner = !missing and !kept and sole: {
            break :sole try self.soleHolder(request.property, request.set);
        };
        var final_property = request.property;
        if (sole_owner) {
            try self.writeValue(checked, request.property, request);
        } else {
            const replacement = if (missing and request.new_property) request.property else try self.clone(request.property);
            try self.writeValue(checked, replacement, request);
            final_property = replacement;
            const ids = try self.a().alloc(u64, property_ids.len + @intFromBool(missing));
            @memcpy(ids[0..property_ids.len], property_ids);
            if (missing) ids[property_ids.len] = replacement;
            for (ids) |*id| if (id.* == request.property) {
                id.* = replacement;
            };
            try self.o.setAttribute(self.base, request.set, checked.kind.memberIndex(), try self.refsValue(ids));
        }
        try self.sync();
        try self.recordValueRoutes(request.products, request.set, final_property);
        return request.set;
    }
    fn editSharedImpl(self: *Batch, input: Edit, missing: bool) anyerror!u64 {
        var request = input;
        errdefer self.o.abort();
        const checked = try self.checkValueRequest(&request, missing);
        const owners = try self.ownersFor(request.set);
        return self.writeShared(request, missing, owners, checked, try self.otherHolders(request.set, owners));
    }
    fn propertyNamed(self: *Batch, set: u64, property_name: []const u8) !?u64 {
        for (try references(self.a(), edit.EditOverlay.attr(try record(self.o, self.base, set), 4) orelse return error.InvalidPropertyGraph)) |candidate| {
            if (sameName(try name(self.a(), try record(self.o, self.base, candidate), 0), property_name)) return candidate;
        }
        return null;
    }
    /// Shared-definition write of one named property of `set` for every known
    /// owner (relationships and type objects), without a product selection:
    /// the edit-list lowering of a set whose users all end with one map. A
    /// missing property is created. Holders outside the owners get the
    /// helper's replacement set, routed for later calls of this batch.
    pub fn editSharedSet(self: *Batch, set: u64, property_name: []const u8, value: Value, value_type: ?[]const u8, owner_history: OwnerHistory) !u64 {
        errdefer self.o.abort();
        try self.sync();
        try self.requireType(set, "IFCPROPERTYSET", error.NotPropertySet);
        const effective = self.definition_routes.get(set) orelse set;
        var request: Edit = .{ .products = &.{}, .set = effective, .property = 0, .value = value, .scope = .shared_definition, .owner_history = owner_history, .value_type = value_type };
        const existing = try self.propertyNamed(effective, property_name);
        if (existing) |id| {
            request.property = id;
        } else {
            request.value = try self.wrapSingleValue(request, 0);
            try singleValue(self.o, self.base, 0, request.value);
            request.property = try self.o.createTyped(self.base, "IFCPROPERTYSINGLEVALUE", &.{ .{ .string = property_name }, .omitted, request.value, .omitted });
            request.new_property = true;
        }
        return self.editSharedImpl(request, existing == null);
    }
    /// Edit-list lowering for an IfcTypeObject holder (no C ABI row). The
    /// type's set `set` is written in place when the type is its only
    /// holder; otherwise the type gets a split copy (`type_split_pset`) and
    /// its HasPropertySets is rewritten. A null `set` creates `set_name`
    /// (`type_pset`) and appends it to HasPropertySets, with no relationship.
    /// Returns the set that holds the written properties.
    pub fn editHolderValue(self: *Batch, holder: u64, set: ?u64, set_name: []const u8, props: []const HolderProperty, owner_history: OwnerHistory) !u64 {
        errdefer self.o.abort();
        try self.requireType(holder, "IFCTYPEOBJECT", error.NotTypeObject);
        try self.sync();
        if (props.len == 0) return error.EmptyProperties;
        const holder_text = try record(self.o, self.base, holder);
        const listed_raw = edit.EditOverlay.attr(holder_text, 5) orelse return error.InvalidPropertyGraph;
        var listed: IDs = .empty;
        try listed.appendSlice(self.a(), try references(self.a(), listed_raw));
        if (set) |source| {
            if (!contains(listed.items, source)) return self.problem(holder, error.TypeDoesNotOwnSet, null);
            try self.requireType(source, "IFCPROPERTYSET", error.NotPropertySet);
            var target = source;
            var shared_set = false;
            for (try self.holders(source)) |set_holder| {
                if (set_holder == holder) continue;
                if (!try isSetMetadataHolder(self.o, self.base, set_holder, source)) {
                    shared_set = true;
                    break;
                }
            }
            if (shared_set) {
                const source_text = try record(self.o, self.base, source);
                target = try self.clone(source);
                const id = try self.guid(.type_split_pset, 0);
                try self.o.setAttribute(self.base, target, 0, .{ .string = &id });
                try self.o.setAttribute(self.base, target, 1, try self.ownerValue(source_text, owner_history));
                for (listed.items) |*definition| if (definition.* == source) {
                    definition.* = target;
                };
                try self.o.setAttribute(self.base, holder, 5, try self.refsValue(listed.items));
                try self.sync();
            }
            for (props) |property| try self.writeHolderProperty(target, property);
            try self.sync();
            return target;
        }
        const owner = self.history(owner_history) catch |err| return if (err == error.OwnerHistoryRequired) self.problem(holder, err, "IFCOWNERHISTORY") else err;
        const ids = try self.a().alloc(u64, props.len);
        for (props, ids, 0..) |property, *id, i| {
            for (props[0..i]) |previous| if (std.mem.eql(u8, previous.name, property.name)) return self.problem(holder, error.DuplicateProperty, null);
            try singleValue(self.o, self.base, 0, property.value);
            id.* = try self.o.createTyped(self.base, "IFCPROPERTYSINGLEVALUE", &.{ .{ .string = property.name }, .omitted, property.value, .omitted });
        }
        const guid_value = try self.guid(.type_pset, 0);
        const created = try checks.create(.property_batch, self.o, self.base, "IFCPROPERTYSET", &.{ .{ .string = &guid_value }, owner, .{ .string = set_name }, .omitted, try self.refsValue(ids) });
        try listed.append(self.a(), created);
        try self.o.setAttribute(self.base, holder, 5, try self.refsValue(listed.items));
        try self.sync();
        return created;
    }
    fn writeHolderProperty(self: *Batch, set: u64, property: HolderProperty) !void {
        try self.sync();
        const existing = try self.propertyNamed(set, property.name) orelse {
            try singleValue(self.o, self.base, 0, property.value);
            const created = try self.o.createTyped(self.base, "IFCPROPERTYSINGLEVALUE", &.{ .{ .string = property.name }, .omitted, property.value, .omitted });
            const ids = try references(self.a(), edit.EditOverlay.attr(try record(self.o, self.base, set), 4) orelse return error.InvalidPropertyGraph);
            const extended = try self.a().alloc(u64, ids.len + 1);
            @memcpy(extended[0..ids.len], ids);
            extended[ids.len] = created;
            try self.o.setAttribute(self.base, set, 4, try self.refsValue(extended));
            return;
        };
        var req: Edit = .{ .products = &.{}, .set = set, .property = existing, .value = property.value, .value_type = property.value_type };
        const checked = try self.checkValueRequest(&req, false);
        const property_holders = try self.holders(existing);
        const kept = if (self.keep_records) |records| records.contains(existing) else false;
        if (!kept and property_holders.len == 1 and property_holders[0] == set) {
            try self.writeValue(checked, existing, req);
            return;
        }
        const replacement = try self.clone(existing);
        try self.writeValue(checked, replacement, req);
        const ids = try self.a().dupe(u64, try references(self.a(), edit.EditOverlay.attr(try record(self.o, self.base, set), 4) orelse return error.InvalidPropertyGraph));
        for (ids) |*id| if (id.* == existing) {
            id.* = replacement;
        };
        try self.o.setAttribute(self.base, set, 4, try self.refsValue(ids));
    }
    fn checkOccurrenceNames(self: *Batch, products_ids: []const u64, definitions: []const u64, ignored_relationships: []const u64, new_name: ?[]const u8) !void {
        try self.sync();
        const pset_type = self.base.schema.entityIndex("IFCPROPERTYSET").?;
        // Collect every target's occurrence sets, reading each candidate
        // relationship's member list once: all live property relationships
        // without the reference index, the targets' holders with it. Staged
        // memberships win over the parsed lists.
        var targets = try Targets.init(self.a(), self.o.allocator, products_ids, self.o.reference_index == null);
        defer targets.deinit(self.o.allocator);
        const existing = try self.a().alloc(IDs, products_ids.len);
        @memset(existing, .empty);
        var collect: struct {
            batch: *Batch,
            targets: *const Targets,
            existing: []IDs,
            ignored: []const u64,
            fn visit(c: *@This(), row: u32, entry: edit.Entry) !void {
                const batch = c.batch;
                const id = batch.o.idAt(batch.base, row);
                if (contains(c.ignored, id)) return;
                const text = batch.o.bytes(batch.base, entry);
                var sets: Definitions = .{ .text = text };
                if (batch.memberships().relationships.get(id)) |item| {
                    if (item.secondary) |extra| {
                        if (extra.ids.len == 0) return;
                        if (extra.column == 5) sets.ids = extra.ids;
                    }
                    var members = item.live.keyIterator();
                    while (members.next()) |product| try c.add(&sets, product.*);
                    return;
                }
                if (canonicalRel(text)) |rel| {
                    if (rel.single_set) |set_id| {
                        sets.single[0] = set_id;
                        sets.ids = &sets.single;
                    }
                    var members = rel.members;
                    while (members.next()) |product| try c.add(&sets, product);
                    return;
                }
                // Most relationships name no target at all.
                if (!c.targets.mentionedIn(text)) return;
                const raw = edit.EditOverlay.attr(text, 4) orelse return error.InvalidPropertyGraph;
                if (PlainList.init(raw)) |plain| {
                    var members = plain;
                    while (members.next()) |product| try c.add(&sets, product);
                } else for (try references(batch.a(), raw)) |product| try c.add(&sets, product);
            }
            /// Records the relationship's definitions for a target member.
            fn add(c: *@This(), sets: *Definitions, product: u64) !void {
                const index = c.targets.get(product) orelse return;
                for (try sets.get(c.batch.a())) |set| if (!contains(c.existing[index].items, set)) try c.existing[index].append(c.batch.a(), set);
            }
        } = .{ .batch = self, .targets = &targets, .existing = existing, .ignored = ignored_relationships };
        const relationship_types = reference.holderTypes(self.base, &.{"IFCRELDEFINESBYPROPERTIES"});
        var indexed_done = false;
        if (self.o.reference_index) |*index| {
            const indexed_ok = blk: {
                const borrow_guard = cold_host.memory.borrowReferenceIndex();
                defer borrow_guard.release();
                // The index names each product's holders: visit those once.
                var visited: std.AutoHashMapUnmanaged(u64, void) = .empty;
                for (products_ids) |product| {
                    const candidates = index.holdersOfTypes(self.o, self.base, product, relationship_types, self.a()) catch |err| {
                        if (err == error.OutOfMemory and cold_host.memory.is_wasm) break :blk false;
                        return err;
                    };
                    for (candidates) |id| self.visitRelationship(&visited, id, relationship_types, &collect) catch |err| {
                        if (err == error.OutOfMemory and cold_host.memory.is_wasm) break :blk false;
                        return err;
                    };
                }
                for (self.memberships().extended.items) |id| self.visitRelationship(&visited, id, relationship_types, &collect) catch |err| {
                    if (err == error.OutOfMemory and cold_host.memory.is_wasm) break :blk false;
                    return err;
                };
                break :blk true;
            };
            if (indexed_ok) {
                indexed_done = true;
            } else {
                if (cold_host.memory.referenceIndexBorrowed()) return error.OutOfMemory;
                // Borrow released: evict the optional index in-place and fall
                // through to the single-pass exact scan without losing state.
                self.o.reclaimReferenceIndexInPlace();
                _ = cold_host.memory.reclaimUnusedPages();
                for (existing) |*list| list.clearRetainingCapacity();
            }
        }
        if (!indexed_done) {
            try self.eachRowOfTypes(relationship_types, &collect);
        }
        for (products_ids) |id| {
            if (!try self.isType(id)) continue;
            const raw = edit.EditOverlay.attr(try record(self.o, self.base, id), 5) orelse return error.InvalidPropertyGraph;
            try existing[targets.map.get(id).?].appendSlice(self.a(), try references(self.a(), raw));
        }
        var set_names: IdMap(?[]const u8) = .empty;
        // Multiple relationships pointing to one set are fine; two different
        // same-named sets are not. Products with few sets compare names on
        // the stack; others reuse one name map.
        var names: std.StringHashMapUnmanaged(u64) = .empty;
        for (products_ids) |product| {
            const existing_sets = existing[targets.map.get(product).?].items;
            if (existing_sets.len == 0 and definitions.len == 0) continue;
            if (existing_sets.len <= 16 and definitions.len == 0) {
                var seen_names: [16][]const u8 = undefined;
                var seen_sets: [16]u64 = undefined;
                var count: usize = 0;
                for (existing_sets) |set_id| {
                    const set_name = (try self.propertySetName(&set_names, set_id, pset_type)) orelse continue;
                    for (seen_names[0..count], seen_sets[0..count]) |seen_name, seen_set| {
                        if (!std.mem.eql(u8, seen_name, set_name)) continue;
                        if (seen_set != set_id) return self.problem(product, error.DuplicateOccurrenceSetName, null);
                        break;
                    } else {
                        seen_names[count] = set_name;
                        seen_sets[count] = set_id;
                        count += 1;
                    }
                }
                if (new_name) |value| for (seen_names[0..count]) |seen_name| if (std.mem.eql(u8, seen_name, value)) {
                    return self.problem(product, error.DuplicateOccurrenceSetName, null);
                };
                continue;
            }
            names.clearRetainingCapacity();
            for (existing_sets) |set_id| {
                const set_name = (try self.propertySetName(&set_names, set_id, pset_type)) orelse continue;
                const slot = try names.getOrPut(self.a(), set_name);
                if (slot.found_existing and slot.value_ptr.* != set_id) return self.problem(product, error.DuplicateOccurrenceSetName, null);
                slot.value_ptr.* = set_id;
            }
            if (new_name) |value| if (names.contains(value)) {
                return self.problem(product, error.DuplicateOccurrenceSetName, null);
            };
            for (definitions) |set_id| {
                _ = try rowFor(self.o, self.base, set_id);
                const value = (try self.propertySetName(&set_names, set_id, pset_type)) orelse continue;
                const slot = try names.getOrPut(self.a(), value);
                if (slot.found_existing and slot.value_ptr.* != set_id) return self.problem(product, error.DuplicateOccurrenceSetName, null);
                slot.value_ptr.* = set_id;
            }
        }
    }
    /// The name of a live IfcPropertySet; null for an unnamed, dead or other record.
    fn propertySetName(self: *Batch, cache: *IdMap(?[]const u8), set_id: u64, pset_type: u16) !?[]const u8 {
        if (cache.get(set_id)) |cached| return cached;
        const value: ?[]const u8 = if (rowFor(self.o, self.base, set_id)) |row| blk: {
            const state = self.o.stagedState(self.base, row);
            break :blk if (state == .record and (state.record.type_id == pset_type or state.record.type_id == self.base.schema.entityIndex("IFCELEMENTQUANTITY")))
                try plainName(self.a(), self.o.bytes(self.base, state.record), 2)
            else
                null;
        } else |_| null;
        try cache.put(self.a(), set_id, value);
        return value;
    }
    /// Per-type flags for `root` and its subtypes in the opened schema.
    /// Calls `visitor.visit(row, entry)` once for each staged live record whose
    /// type is flagged, without the reference index. Unchanged base rows are
    /// filtered by their parsed type; changed, appended and bulk rows are read
    /// through the staged overlay.
    fn eachRowOfTypes(self: *Batch, wanted: []const bool, visitor: anytype) !void {
        const o = self.o;
        const latest = if (o.pending) |*pending| &pending.latest else null;
        var staged_base = false;
        if (latest) |staged| {
            var rows = staged.keyIterator();
            while (rows.next()) |row| staged_base = staged_base or row.* < o.base_rows;
        }
        const changed = struct {
            fn touched(overlay: *const edit.EditOverlay, row: usize) bool {
                return overlay.touched.bit_length != 0 and overlay.touched.isSet(row);
            }
        }.touched;
        for (self.base.store.type_ids, 0..) |t, row| {
            if (t >= wanted.len or !wanted[t] or changed(o, row)) continue;
            if (staged_base and latest.?.contains(@intCast(row))) continue;
            try visitor.visit(@intCast(row), edit.EditOverlay.original(self.base, @intCast(row)).record);
        }
        // A restored base row stays in touched_map with its bit cleared; the
        // first loop already visited it.
        var touched = o.touched_map.keyIterator();
        while (touched.next()) |row| {
            if (!changed(o, row.*) or (staged_base and latest.?.contains(row.*))) continue;
            try self.visitStaged(row.*, wanted, visitor);
        }
        if (staged_base) {
            var rows = latest.?.keyIterator();
            while (rows.next()) |row| if (row.* < o.base_rows) try self.visitStaged(row.*, wanted, visitor);
        }
        // Visit appended rows by type so non-matching types (e.g. hundreds of
        // thousands of IfcCartesianPoint rows) are skipped in O(1).
        var lists = o.per_type_appended.iterator();
        while (lists.next()) |item| {
            const type_id = item.key_ptr.*;
            if (type_id >= wanted.len or !wanted[type_id]) continue;
            for (item.value_ptr.items) |row| {
                if (latest != null and latest.?.contains(row)) continue;
                const state = o.state(self.base, row);
                if (state == .record and state.record.type_id == type_id) try visitor.visit(row, state.record);
            }
        }
        for (o.bulk_batches.items) |batch| {
            if (!batch.live) continue;
            const runs = batch.types.items;
            for (runs, 0..) |run, i| {
                if (run.type_id >= wanted.len or !wanted[run.type_id]) continue;
                const end = if (i + 1 < runs.len) runs[i + 1].first else batch.ids.count;
                for (run.first..end) |offset| {
                    const row = batch.first_row + @as(u32, @intCast(offset));
                    if (o.bulk_overrides.contains(row) or (latest != null and latest.?.contains(row))) continue;
                    try self.visitStaged(row, wanted, visitor);
                }
            }
        }
        var overrides = o.bulk_overrides.keyIterator();
        while (overrides.next()) |row| {
            if (latest != null and latest.?.contains(row.*)) continue;
            try self.visitStaged(row.*, wanted, visitor);
        }
        if (latest) |staged| {
            var rows = staged.keyIterator();
            while (rows.next()) |row| if (row.* >= o.base_rows) try self.visitStaged(row.*, wanted, visitor);
        }
    }
    fn visitRelationship(self: *Batch, visited: *std.AutoHashMapUnmanaged(u64, void), id: u64, wanted: []const bool, visitor: anytype) !void {
        if ((try visited.getOrPut(self.a(), id)).found_existing) return;
        try self.visitStaged(try rowFor(self.o, self.base, id), wanted, visitor);
    }
    fn visitStaged(self: *Batch, row: u32, wanted: []const bool, visitor: anytype) !void {
        const state = self.o.stagedState(self.base, row);
        if (state == .record and state.record.type_id < wanted.len and wanted[state.record.type_id]) try visitor.visit(row, state.record);
    }
    /// Preserve part of an occurrence relationship when its products and
    /// definitions must be partitioned. Flush verifies the new GlobalId.
    pub fn splitPropertyRelationship(self: *Batch, relationship_id: u64, products_ids: []const u64, definitions: []const u64) !void {
        const other = try self.clone(relationship_id);
        const new_guid = try self.guid(.carry_rel, relationship_id);
        try self.o.setAttribute(self.base, other, 0, .{ .string = &new_guid });
        try self.o.setAttribute(self.base, other, 4, try self.refsValue(products_ids));
        const values = try self.refsValue(definitions);
        try self.o.setAttribute(self.base, other, 5, .{ .typed = .{ .name = "IFCPROPERTYSETDEFINITIONSET", .value = &values } });
    }
    /// Infer the member column from the relationship schema and all requested
    /// endpoint types. Never flatten SELECT wrappers or guess between columns.
    fn updateAggregate(self: *Batch, id: u64, t: u16, additions: []const u64, removals: []const u64) !void {
        const schema = self.base.schema;
        const table = schema.validationTable();
        const state = self.memberships();
        const arena = state.arena.allocator();
        try checks.requireEditableType(self.base, t);
        if (!reference.isA(self.base, t, "IFCRELATIONSHIP") and
            !reference.isA(self.base, t, "IFCRESOURCELEVELRELATIONSHIP") and
            !reference.isA(self.base, t, "IFCDOCUMENTINFORMATIONRELATIONSHIP"))
            return self.problem(id, error.NotRelationship, "IFCRELATIONSHIP");
        var column: ?u16 = null;
        columns: for (0..schema.totalAttributeCount(t)) |index| {
            const col: u16 = @intCast(index);
            const node = table.node(schema.validationTypeAt(t, col));
            if (node.kind != .set and node.kind != .list and node.kind != .bag) continue;
            const element = table.node(node.target);
            if (element.kind != .entity and element.kind != .select) continue;
            for ([_][]const u64{ additions, removals }) |group| {
                for (group) |member| {
                    const row = try rowFor(self.o, self.base, member);
                    const actual = self.o.stagedState(self.base, row).record.type_id;
                    if (!cold_host.safe_delete.admits(schema, element, actual)) continue :columns;
                }
            }
            if (column != null) return self.problem(id, error.InvalidPropertyRequest, null);
            column = col;
        }
        const col = column orelse return self.problem(id, error.WrongEntityType, null);
        const desc = table.node(schema.validationTypeAt(t, col));
        const unique = desc.kind == .set or desc.flags & cold_host.schema_validation_types.unique != 0;
        const item = state.relationships.get(id) orelse blk: {
            const text = try record(self.o, self.base, id);
            if (edit.EditOverlay.attrCount(text) != schema.totalAttributeCount(t)) return error.InvalidPropertyGraph;
            const raw = edit.EditOverlay.attr(text, col) orelse return error.InvalidPropertyGraph;
            const value = lazy.scan(raw) orelse return error.InvalidPropertyGraph;
            const rel = try arena.create(Relationship);
            rel.* = .{ .id = id, .definitions = &.{}, .members = &.{}, .column = col };
            if (value.kind == .list) {
                var refs = try value.refs();
                while (try refs.next()) |member| {
                    if ((try rel.live.getOrPut(arena, member)).found_existing and unique) return error.InvalidPropertyGraph;
                    try rel.buffer.append(arena, member);
                }
            } else if (value.kind != .omitted or !schema.attributeOptionalAt(t, col)) return error.InvalidPropertyGraph;
            rel.members = rel.buffer.items;
            try state.relationships.put(arena, id, rel);
            break :blk rel;
        };
        if (item.column != col) return self.problem(id, error.InvalidPropertyRequest, null);
        // Reuse storage across requests. In particular, appending a sequence
        // of tasks must not copy every preceding prefix into the batch arena.
        const before = item.live.count();
        for (removals) |member| _ = item.live.remove(member);
        if (item.live.count() != before) {
            var kept: usize = 0;
            for (item.buffer.items) |member| {
                if (!item.has(member)) continue;
                item.buffer.items[kept] = member;
                kept += 1;
            }
            item.buffer.shrinkRetainingCapacity(kept);
        } else if (additions.len == 0) return;
        for (additions) |member| {
            try item.added.put(arena, member, {});
            if (!(try item.live.getOrPut(arena, member)).found_existing or !unique) try item.buffer.append(arena, member);
        }
        item.members = item.buffer.items;
        if (item.members.len != 0 and !cold_host.safe_delete.withinAggregateBounds(desc, item.members.len))
            return self.problem(id, error.InvalidPropertyRequest, null);
        try state.change(item);
    }

    /// IFC4 property definition SELECTs and IFC2X3 overriding properties
    /// are independent of RelatedObjects. A single request targets one slot.
    fn updateSecondary(self: *Batch, item: *Relationship, col: u16, additions: []const u64, removals: []const u64) !void {
        const arena = self.memberships().arena.allocator();
        const expected = if (col == 5) "IFCPROPERTYSETDEFINITION" else "IFCPROPERTY";
        const old = if (item.secondary) |extra| extra.ids else blk: {
            const text = try record(self.o, self.base, item.id);
            const raw = edit.EditOverlay.attr(text, col) orelse return error.InvalidPropertyGraph;
            var value = lazy.scan(raw) orelse return error.InvalidPropertyGraph;
            if (col == 5) {
                if (value.kind == .ref) break :blk item.definitions;
                if (value.kind != .typed or !std.ascii.eqlIgnoreCase(value.payload, "IFCPROPERTYSETDEFINITIONSET") or value.childCount() != 1)
                    return error.InvalidPropertyGraph;
                value = value.child(0) orelse return error.InvalidPropertyGraph;
            }
            var refs = try value.refs();
            var ids: IDs = .empty;
            while (try refs.next()) |id| try ids.append(arena, id);
            if (ids.items.len == 0) return error.InvalidPropertyGraph;
            break :blk ids.items;
        };
        var removed: IdMap(void) = .empty;
        for (removals) |id| try removed.put(arena, id, {});
        var live: IdMap(void) = .empty;
        var ids: IDs = .empty;
        for (old) |id| {
            try self.requireType(id, expected, error.WrongEntityType);
            if ((try live.getOrPut(arena, id)).found_existing) return error.InvalidPropertyGraph;
            if (!removed.contains(id)) try ids.append(arena, id);
        }
        for (removals) |id| _ = live.remove(id);
        for (additions) |id| if (!(try live.getOrPut(arena, id)).found_existing) try ids.append(arena, id);
        if (col == 5) {
            if (ids.items.len != 0 and item.members.len != 0) {
                try self.products(item.members);
                for (item.members) |id| if (try self.isType(id)) return self.problem(id, error.NotProduct, "IFCOBJECT");
                try self.checkOccurrenceNames(item.members, ids.items, &.{item.id}, null);
            }
            item.definitions = ids.items;
        }
        item.secondary = .{ .column = col, .ids = ids.items };
        try self.memberships().change(item);
    }

    pub fn updateMembership(self: *Batch, relationship_id: u64, additions: []const u64, removals: []const u64) !void {
        errdefer self.o.abort();
        const row = try rowFor(self.o, self.base, relationship_id);
        const t = self.o.stagedState(self.base, row).record.type_id;
        if (!reference.isA(self.base, t, "IFCRELDEFINESBYPROPERTIES"))
            return self.updateAggregate(relationship_id, t, additions, removals);
        const override = reference.isA(self.base, t, "IFCRELOVERRIDESPROPERTIES");
        const schema = self.base.schema;
        const table = schema.validationTable();
        const element = table.node(table.node(schema.validationTypeAt(t, 4)).target);
        var endpoint: ?u16 = null;
        for ([_][]const u64{ additions, removals }) |group| {
            for (group) |id| {
                const member = try rowFor(self.o, self.base, id);
                const actual = self.o.stagedState(self.base, member).record.type_id;
                const object = cold_host.safe_delete.admits(schema, element, actual);
                const secondary = if (override) reference.isA(self.base, actual, "IFCPROPERTY") else self.base.schema != .ifc2x3 and reference.isA(self.base, actual, "IFCPROPERTYSETDEFINITION");
                if (object == secondary) return self.problem(id, error.WrongEntityType, null);
                const col: u16 = if (object) 4 else if (override) 6 else 5;
                if (endpoint != null and endpoint.? != col) return self.problem(relationship_id, error.InvalidPropertyRequest, null);
                endpoint = col;
            }
        }
        const item = try self.relationshipOf(relationship_id);
        if (endpoint) |col| if (col != 4) return self.updateSecondary(item, col, additions, removals);
        if (additions.len != 0) try self.products(additions);
        for (additions) |id| if (try self.isType(id)) return self.problem(id, error.NotProduct, "IFCOBJECT");
        try self.requireType(relationship_id, "IFCRELDEFINESBYPROPERTIES", error.NotPropertyRelationship);
        if (additions.len != 0) try self.checkOccurrenceNames(additions, item.definitions, &.{relationship_id}, null);
        const arena = self.memberships().arena.allocator();
        for (removals) |id| _ = item.live.remove(id);
        var members: IDs = .empty;
        var live: IdMap(void) = .empty;
        for (item.members) |id| if (item.has(id) and !(try live.getOrPut(arena, id)).found_existing) try members.append(arena, id);
        for (additions) |id| if (!(try live.getOrPut(arena, id)).found_existing) try members.append(arena, id);
        if (override and members.items.len > 1) return self.problem(relationship_id, error.InvalidPropertyRequest, null);
        item.members = members.items;
        item.live = live;
        try self.memberships().change(item);
        if (additions.len != 0) try self.memberships().extended.append(arena, relationship_id);
    }
    pub fn flush(self: *Batch) !void {
        errdefer self.o.abort();
        if (self.shared == null) try self.own.write(self.o, self.base);
        try self.verifyMinted();
        try self.sync();
    }
};
/// A named edit selects one IfcValue. Borrow the definition from the staged
/// graph so a preceding command in this transaction is visible too.
pub const Enumeration = struct {
    wrapper: ?[]const u8,
    allowed: ?lazy.Value,

    pub fn read(o: *edit.EditOverlay, base: edit.Base, id: u64) !Enumeration {
        const body = try record(o, base, id);
        const ref = lazy.scan(edit.EditOverlay.attr(body, 3) orelse "$") orelse return error.InvalidPropertyGraph;
        const allowed = switch (ref.kind) {
            .omitted => null,
            .ref => blk: {
                const row = try rowFor(o, base, ref.ref);
                const definition = o.stagedState(base, row).record;
                if (definition.type_id != base.schema.entityIndex("IFCPROPERTYENUMERATION")) return error.InvalidPropertyGraph;
                const raw = edit.EditOverlay.attr(o.bytes(base, definition), 1) orelse return error.InvalidPropertyGraph;
                const list = lazy.scan(raw) orelse return error.InvalidPropertyGraph;
                if (list.kind != .list) return error.InvalidPropertyGraph;
                break :blk list;
            },
            else => return error.InvalidPropertyGraph,
        };
        const values = allowed orelse lazy.scan(edit.EditOverlay.attr(body, 2) orelse "$") orelse return error.InvalidPropertyGraph;
        const first = values.child(0);
        return .{ .wrapper = if (first != null and first.?.kind == .typed) first.?.payload else null, .allowed = allowed };
    }

    fn refuse(o: *edit.EditOverlay, id: u64, reason: checks.Reason, expected: []const u8, received: []const u8) anyerror {
        o.last_write_failure = .{ .entity = id, .attribute = 2, .reason = reason, .entity_type = "IFCPROPERTYENUMERATEDVALUE", .attribute_name = "EnumerationValues", .expected_kind = expected, .received_kind = received };
        return error.WriteCheckFailed;
    }

    fn validate(self: Enumeration, o: *edit.EditOverlay, request: Edit) !void {
        const value = request.value;
        if (value == .omitted) return; // The schema checks optionality on write.
        const id = request.property;
        const typed = value.typed;
        switch (typed.value.*) {
            .list, .typed, .ref, .derived, .omitted => return refuse(o, id, .value_kind, "typed scalar", @tagName(typed.value.*)),
            else => {},
        }
        if (request.value_type) |explicit| {
            if (!std.ascii.eqlIgnoreCase(explicit, typed.name)) return refuse(o, id, .value_kind, explicit, typed.name);
        }
        // Even an explicit conversion cannot change the referenced domain.
        if (self.allowed != null or request.value_type == null) {
            if (self.wrapper) |expected| {
                if (!std.ascii.eqlIgnoreCase(expected, typed.name)) return refuse(o, id, .property_type_change, expected, typed.name);
            }
        }
        const allowed = self.allowed orelse return;
        const encoded = try edit.values.stepAlloc(o.allocator, typed.value.*);
        defer o.allocator.free(encoded);
        const proposed = lazy.scan(encoded) orelse return error.InvalidPropertyRequest;
        var it = lazy.ElementIterator.init(allowed.inner);
        while (try it.nextChecked()) |raw| {
            const candidate = lazy.scan(raw) orelse return error.InvalidPropertyGraph;
            if (candidate.kind != .typed or !std.ascii.eqlIgnoreCase(candidate.payload, typed.name)) continue;
            const child = lazy.scan(candidate.inner) orelse return error.InvalidPropertyGraph;
            if (try sameScalar(o.allocator, proposed, child)) return;
        }
        return refuse(o, id, .invalid_value, "a member of EnumerationReference.EnumerationValues", typed.name);
    }

    fn sameScalar(a: std.mem.Allocator, x: lazy.Value, y: lazy.Value) !bool {
        if (x.kind == .integer and y.kind == .real) return @as(f128, @floatFromInt(x.integer)) == y.real;
        if (y.kind == .integer and x.kind == .real) return @as(f128, @floatFromInt(y.integer)) == x.real;
        if (x.kind != y.kind) return false;
        return switch (x.kind) {
            .integer => x.integer == y.integer,
            .real => x.real == y.real,
            .enum_, .binary => std.ascii.eqlIgnoreCase(x.payload, y.payload),
            .string => blk: {
                const buf = try a.alloc(u8, x.payload.len + y.payload.len);
                defer a.free(buf);
                break :blk std.mem.eql(u8, try strings.decodeStringPayloadStrict(x.payload, buf[0..x.payload.len]), try strings.decodeStringPayloadStrict(y.payload, buf[x.payload.len..]));
            },
            else => false,
        };
    }
};

fn singleValue(o: *edit.EditOverlay, base: edit.Base, id: u64, value: Value) !void {
    if (value != .typed and value != .omitted) return error.ExpectedTypedPropertyValue;
    if (value == .typed) {
        switch (value.typed.value.*) {
            .list, .typed, .ref, .derived, .omitted => return error.ExpectedTypedPropertyValue,
            else => {},
        }
        const table = base.schema.validationTable();
        const property_type = checks.entityTypeOf(base.schema, "IFCPROPERTYSINGLEVALUE").?;
        const select = table.node(base.schema.validationTypeAt(property_type, 2));
        const member = table.selectMember(select, value.typed.name) orelse return error.ExpectedTypedPropertyValue;
        const encoded = try edit.values.stepAlloc(o.allocator, value.typed.value.*);
        defer o.allocator.free(encoded);
        const child = cold_host.parser_lazy_value.scan(encoded) orelse return error.ExpectedTypedPropertyValue;
        if (!checks.kindMatches(base.schema, table.node(member), child, 0)) {
            o.last_write_failure = .{ .entity = id, .attribute = 2, .reason = .value_kind, .entity_type = "IFCPROPERTYSINGLEVALUE", .attribute_name = "NominalValue", .expected_kind = @tagName(table.node(member).kind), .received_kind = @tagName(child.kind) };
            return error.WriteCheckFailed;
        }
    }
}
