//! A merge plans against two immutable inputs. The target remains in saved
//! order and donor statements are inserted just before its DATA terminator.
const std = @import("std");
const cold_host = @import("cold_host.zig").edit_cold_dependencies;
const wasm_sort = cold_host.wasm_sort;
const pin = cold_host.pin;
const transform = cold_host.transform;
const writer = cold_host.writer;
const edit = cold_host.overlay.EditOverlay;
const Tokens = cold_host.parser_step_tokenizer.LazyTokenizer;
const unescapeString = cold_host.parser_step_tokenizer.unescapeString;
const step_string = cold_host.parser_step_string;
const lazy = cold_host.parser_lazy_value;
const Scanner = cold_host.ref_scan.Scanner;
const Schema = cold_host.schema_metadata.Schema;
const AggregateKind = cold_host.schema_metadata.AggregateKind;
const validGuid = cold_host.compare_types.validGuid;
const placement_math = cold_host.compare_placement;
const validator = cold_host.validator;
const siPrefixScale = cold_host.units.siPrefixScale;
const Allocator = std.mem.Allocator;
const Row = pin.Row;
const Mask = std.DynamicBitSetUnmanaged;
const Hash = std.crypto.hash.blake2.Blake2s256;
const Digest = [Hash.digest_length]u8;

// Keep merge's sparse index independent of the eager reader's u64 ID map.
// Sharing its generic instantiation changes the prepare path's inlining.
const IdMap = std.HashMapUnmanaged(u64, u32, struct {
    pub fn hash(_: @This(), id: u64) u64 {
        return std.hash.Wyhash.hash(0, std.mem.asBytes(&id));
    }
    pub fn eql(_: @This(), left: u64, right: u64) bool {
        return left == right;
    }
}, 80);

// All STEP numbers are finite decimal tokens. Hash the signed coefficient and
// its decimal exponent so integral REALs and INTEGERs share a value domain.
fn hashNumber(hash: *Hash, text: []const u8, allocator: Allocator) !void {
    const unsigned = if (text[0] == '+' or text[0] == '-') text[1..] else text;
    const exp_at = std.mem.indexOfAny(u8, unsigned, "eE") orelse unsigned.len;
    const coefficient = unsigned[0..exp_at];
    const digits = std.mem.trim(u8, coefficient, "0.");
    hash.update(&.{0xfe});
    if (digits.len == 0) {
        hash.update(&.{0});
        return;
    }
    hash.update(&.{if (text[0] == '-') 1 else 2});
    const tail = coefficient[@intFromPtr(digits.ptr) - @intFromPtr(coefficient.ptr) + digits.len ..];
    const trailing_zeroes = tail.len - std.mem.count(u8, tail, ".");
    const decimal = std.mem.indexOfScalar(u8, coefficient, '.');
    const fractional = if (decimal) |at| coefficient.len - at - 1 else 0;
    const exponent = if (exp_at == unsigned.len) "" else unsigned[exp_at + 1 ..];
    try hashScale(hash, exponent, @as(i128, trailing_zeroes) - @as(i128, fractional), allocator);
    const dot = std.mem.indexOfScalar(u8, digits, '.');
    const count = digits.len - @intFromBool(dot != null);
    hash.update(std.mem.asBytes(&count));
    if (dot) |at| {
        hash.update(digits[0..at]);
        hash.update(digits[at + 1 ..]);
    } else hash.update(digits);
}

// Adjust a decimal exponent by the number of digits shifted out of the
// coefficient. The token grammar accepts arbitrary-length exponents.
fn hashScale(hash: *Hash, exponent: []const u8, shift: i128, allocator: Allocator) !void {
    var negative = exponent.len != 0 and exponent[0] == '-';
    const sign = if (exponent.len != 0 and (negative or exponent[0] == '+')) @as(usize, 1) else 0;
    var left = std.mem.trimStart(u8, exponent[sign..], "0");
    var shift_text: [40]u8 = undefined;
    var right: []const u8 = if (shift == 0) "" else std.fmt.bufPrint(&shift_text, "{d}", .{@abs(shift)}) catch unreachable;
    const subtract = negative != (shift < 0);
    const order = if (left.len == right.len) std.mem.order(u8, left, right) else std.math.order(left.len, right.len);
    if (order == .lt) {
        std.mem.swap([]const u8, &left, &right);
        negative = shift < 0;
    }
    var stack: [64]u8 = undefined;
    const size = left.len + 1;
    const buffer = if (size <= stack.len) stack[0..size] else try allocator.alloc(u8, size);
    defer if (size > stack.len) allocator.free(buffer);
    var carry: i8 = 0;
    var i = left.len;
    while (i != 0) {
        i -= 1;
        const j = left.len - 1 - i;
        const a: i8 = @intCast(left[i] - '0');
        const b: i8 = if (j < right.len) @intCast(right[right.len - 1 - j] - '0') else 0;
        const digit = if (subtract) a - b + carry else a + b + carry;
        buffer[i + 1] = '0' + @as(u8, @intCast(@mod(digit, 10)));
        carry = @divFloor(digit, 10);
    }
    std.debug.assert(carry >= 0);
    buffer[0] = '0' + @as(u8, @intCast(carry));
    const normalized = std.mem.trimStart(u8, buffer, "0");
    hash.update(&.{@intFromBool(negative and normalized.len != 0)});
    hash.update(std.mem.asBytes(&normalized.len));
    hash.update(normalized);
}

pub const Request = struct {
    regenerate_donor_conflicts: bool = false,
    join_spaces_and_zones: bool = false,
    entropy: ?[16]u8 = null,
};

/// Relay rows are plain STEP statements, indexed by side-local ID for checks
/// and canonical anchor comparison. No parsed model or edit owner is opened.
pub const Relay = struct {
    stamp: pin.Stamp,
    schema: Schema,
    bom: bool,
    records: std.ArrayList(Record) = .empty,
    ids: IdMap = .empty,
    roots: u32 = 0,

    const Record = struct { id: u64, type_id: u16, bytes: []u8 };

    pub fn add(self: *Relay, a: Allocator, bytes: []u8) !void {
        var tokens = Tokens.init(bytes);
        const definition = try tokens.next();
        if (definition != .ref_ or try tokens.next() != .equals) return error.InvalidArgument;
        const id = try parseID(definition.ref_);
        const entity = try tokens.next();
        if (entity != .keyword) return error.InvalidArgument;
        const type_id = self.schema.entityIndex(entity.keyword) orelse blk: {
            var strict = cold_host.parser_step_tokenizer.Tokenizer.initStrict(bytes[tokens.position()..]);
            if (try strict.next() != .l_paren) return error.MalformedToken;
            try cold_host.parser_entity_instance.validateParameterList(&strict, 0);
            if (try strict.next() != .semicolon) return error.MalformedToken;
            break :blk cold_host.overlay.unknown_type;
        };
        if (try writer.statementEnd(bytes) != bytes.len) return error.InvalidArgument;
        const slot = std.math.cast(u32, self.records.items.len) orelse return error.ResourceLimit;
        try self.records.ensureUnusedCapacity(a, 1);
        const entry = try self.ids.getOrPut(a, id);
        if (entry.found_existing) return error.DuplicateId;
        entry.value_ptr.* = slot;
        self.records.appendAssumeCapacity(.{ .id = id, .type_id = type_id, .bytes = bytes });
        if (self.schema.isA(type_id, self.schema.entityIndex("IFCROOT").?)) self.roots += 1;
    }

    pub fn deinit(self: *Relay, a: Allocator) void {
        for (self.records.items) |record| a.free(record.bytes);
        self.records.deinit(a);
        self.ids.deinit(a);
    }
};

pub const Source = union(enum) {
    pinned: *const pin.Borrow,
    relay: *const Relay,

    pub fn stamp(self: Source) pin.Stamp {
        return switch (self) {
            .pinned => |v| v.stamp(),
            .relay => |r| r.stamp,
        };
    }
    fn schema(self: Source) Schema {
        return switch (self) {
            .pinned => |v| v.schema(),
            .relay => |r| r.schema,
        };
    }
    fn bound(self: Source) bool {
        return switch (self) {
            .pinned => |v| v.reader().editBase().schemaBound(),
            .relay => true,
        };
    }
    fn bom(self: Source) bool {
        return switch (self) {
            .pinned => |v| v.encoding().utf8_bom,
            .relay => |r| r.bom,
        };
    }
    fn count(self: Source) u32 {
        return switch (self) {
            .pinned => |v| v.count(),
            .relay => |r| @intCast(r.records.items.len),
        };
    }
    fn slotBound(self: Source) u32 {
        return switch (self) {
            .pinned => |v| v.slotBound(),
            .relay => self.count(),
        };
    }
    fn rootCount(self: Source, root: u16) u32 {
        return switch (self) {
            .pinned => |v| v.reader().typeSelectionCount(root, true),
            .relay => |r| r.roots,
        };
    }
    fn check(self: Source) !void {
        if (self == .pinned) try self.pinned.check();
    }
    fn byID(self: Source, id: u64) ?Row {
        return switch (self) {
            .pinned => |v| v.byId(id),
            .relay => |r| if (r.ids.get(id)) |slot| rowAt(r, slot) else null,
        };
    }
    fn rowAt(r: *const Relay, slot: u32) Row {
        const item = r.records.items[slot];
        return .{ .id = item.id, .type_id = item.type_id, .slot = slot };
    }
    fn record(self: Source, row: Row) []const u8 {
        return switch (self) {
            .pinned => |v| v.record(row),
            .relay => |r| r.records.items[row.slot].bytes,
        };
    }
    fn rows(self: Source) Rows {
        return switch (self) {
            .pinned => |v| .{ .pinned = v.rows() },
            .relay => |r| .{ .relay = .{ .source = r } },
        };
    }

    const Rows = union(enum) {
        pinned: pin.Rows,
        relay: struct { source: *const Relay, next_slot: u32 = 0 },

        fn next(self: *Rows) !?Row {
            return self.nextWithin(null);
        }

        fn scanned(self: Rows) u64 {
            return switch (self) {
                .pinned => |rows_| rows_.scanned,
                .relay => |r| r.next_slot,
            };
        }

        fn nextWithin(self: *Rows, limit: ?u64) !?Row {
            switch (self.*) {
                .pinned => |*rows_| return rows_.nextWithin(limit),
                .relay => |*r| {
                    if (r.next_slot == r.source.records.items.len) return null;
                    if (limit) |end| if (r.next_slot >= end) return error.ScanBudget;
                    const row = rowAt(r.source, r.next_slot);
                    r.next_slot += 1;
                    return row;
                },
            }
        }
    };
};

pub const Mapping = struct {
    donor: u64,
    target: u64,
    kind: enum { remapped, project, units, context, subcontext, coordinate_operation, spatial, placement, relationship, unique, pruned } = .remapped,
    metadata_differs: bool = false,
    metadata_fields: []const []const u8 = &.{},
    metadata_fields_truncated: bool = false,

    fn reboundTarget(self: Mapping) ?u64 {
        return switch (self.kind) {
            .remapped, .pruned => null,
            else => self.target,
        };
    }
};
const InputSide = enum { target, donor };
const Holder = union(enum) { same: u64, target: u64, donor: u64 };
pub const GuidChange = struct { donor: u64, old: [22]u8, new: [22]u8 };

pub const Plan = struct {
    allocator: Allocator,
    stamp: pin.Stamp,
    donor_stamp: pin.Stamp,
    summary: transform.Summary,
    conflict: ?transform.Conflict = null,
    conflict_side: InputSide = .donor,
    conflict_holder_side: ?InputSide = null,
    policy: transform.Policy,
    metadata: std.heap.ArenaAllocator,
    keep: Mask = .{},
    unchanged: Mask = .{},
    mappings: std.ArrayList(Mapping) = .empty,
    guid_changes: std.ArrayList(GuidChange) = .empty,
    donor_index: IdMap = .empty,
    patches: std.AutoHashMapUnmanaged(u32, []const u8) = .empty,
    new_guids: std.AutoHashMapUnmanaged(u64, [22]u8) = .empty,

    pub fn deinit(self: *Plan) void {
        const a = self.allocator;
        var patches = self.patches.valueIterator();
        while (patches.next()) |patch| a.free(patch.*);
        self.patches.deinit(a);
        self.keep.deinit(a);
        self.unchanged.deinit(a);
        self.mappings.deinit(a);
        self.guid_changes.deinit(a);
        self.donor_index.deinit(a);
        self.new_guids.deinit(a);
        self.metadata.deinit();
    }
    fn mapping(self: *Plan, id: u64) *Mapping {
        return &self.mappings.items[self.donor_index.get(id).?];
    }
    fn choice(context: *const anyopaque, slot: u32) writer.RecordChoice {
        const self: *const Plan = @ptrCast(@alignCast(context));
        if (!self.keep.isSet(slot)) return .drop;
        return if (self.patches.get(slot)) |bytes| .{ .replace = bytes } else .keep;
    }
    pub fn mappingPage(self: *const Plan, offset: u32, limit: u32) []const Mapping {
        const items = self.mappings.items[@min(offset, self.mappings.items.len)..];
        return items[0..@min(limit, items.len)];
    }
    fn check(self: *const Plan, target: *const pin.Borrow, donor: Source) !void {
        try target.check();
        try donor.check();
        try pin.checkExpected(target.stamp(), self.stamp);
        try pin.checkExpected(donor.stamp(), self.donor_stamp);
        if (self.conflict != null) return error.TransformConflict;
    }
};

pub fn planMerge(a: Allocator, target: *const pin.Borrow, donor: Source, request: Request, options: transform.Options) !Plan {
    var planner: Planner = undefined;
    try planner.init(a, target, donor, request, options);
    defer planner.deinit();
    while (!try planner.step(std.math.maxInt(usize))) {}
    return planner.take();
}

pub const Planner = struct {
    work: Work,
    plan: Plan,
    arena: std.heap.ArenaAllocator,
    request: Request,
    rows: Source.Rows,
    target_types: Types,
    donor_types: Types,
    parents: std.AutoHashMapUnmanaged(u64, Parent).Iterator = undefined,
    cursor: ?Cursor = null,
    contexts: ContextCursor = undefined,
    owns_plan: bool = true,
    phase: enum {
        begin,
        target,
        target_parents,
        target_spatial,
        donor,
        donor_parents,
        donor_spatial,
        project,
        target_units,
        donor_units,
        donor_unit_measures,
        target_unit_measures,
        target_contexts,
        donor_contexts,
        target_coordinates,
        donor_coordinates,
        target_subcontexts,
        donor_subcontexts,
        spatial,
        unique,
        dedup_colours_target,
        dedup_colours_donor,
        dedup_style_atoms_target,
        dedup_style_atoms_donor,
        bind_textures,
        dedup_style_textures_target,
        dedup_style_textures_donor,
        dedup_styles_target,
        dedup_styles_donor,
        dedup_style_assign_target,
        dedup_style_assign_donor,
        dedup_materials_target,
        dedup_materials_donor,
        dedup_material_sets_target,
        dedup_material_sets_donor,
        dedup_material_usages_target,
        dedup_material_usages_donor,
        match,
        prune_seed,
        prune_candidates,
        prune_members,
        prune_retain_seed,
        prune_retain,
        remap,
        metadata_index,
        metadata_unresolved,
        metadata_report,
        combine,
        patch_relations,
        finish,
        output,
        done,
    } = .begin,
    index: usize = 0,
    next_id: u64 = 0,

    pub fn init(self: *Planner, a: Allocator, target: *const pin.Borrow, donor: Source, request: Request, options: transform.Options) !void {
        try target.check();
        try donor.check();
        if (target.stamp().owner == donor.stamp().owner) return error.WrongOwner;
        const left: Source = .{ .pinned = target };
        self.* = .{
            .arena = .init(a),
            .work = undefined,
            .request = request,
            .rows = left.rows(),
            .target_types = Types.init(left.schema()),
            .donor_types = Types.init(donor.schema()),
            .plan = .{
                .allocator = a,
                .stamp = target.stamp(),
                .donor_stamp = donor.stamp(),
                .policy = .{ .merge = .{
                    .regenerate_donor_conflicts = request.regenerate_donor_conflicts,
                    .join_spaces_and_zones = request.join_spaces_and_zones,
                } },
                .metadata = .init(a),
                .summary = .{ .input_rows = std.math.add(u32, target.count(), donor.count()) catch return error.ResourceLimit },
            },
        };
        self.work = .{
            .a = self.arena.allocator(),
            .plan = &self.plan,
            .target = .{ .source = left },
            .donor = .{ .source = donor },
            .options = options,
        };
    }

    pub fn deinit(self: *Planner) void {
        if (self.cursor) |*cursor| cursor.deinit();
        // The GUID tables dominate merge planning for property-heavy inputs.
        // Allocate them outside the arena so growth frees each old table.
        self.work.target.guids.deinit(self.plan.allocator);
        self.work.donor.guids.deinit(self.plan.allocator);
        self.work.target.dedup_heights.deinit(self.plan.allocator);
        self.work.donor.dedup_heights.deinit(self.plan.allocator);
        self.work.anchor_keys.deinit(self.plan.allocator);
        self.work.dedup_keys.deinit(self.plan.allocator);
        self.work.material_keys.deinit(self.plan.allocator);
        self.work.material_set_keys.deinit(self.plan.allocator);
        self.work.prune_candidates.deinit(self.plan.allocator);
        self.work.prune_queue.deinit(self.plan.allocator);
        for (&self.work.metadata_peers) |*peers| peers.deinit(self.plan.allocator);
        self.work.metadata_seen.deinit(self.plan.allocator);
        self.work.metadata_unresolved.deinit(self.plan.allocator);
        self.arena.deinit();
        if (self.owns_plan) self.plan.deinit();
    }
    pub fn take(self: *Planner) Plan {
        std.debug.assert(self.phase == .done and self.owns_plan);
        self.owns_plan = false;
        return self.plan;
    }
    pub fn step(self: *Planner, quota: usize) !bool {
        self.work.spent = 0;
        try self.work.poll();
        return self.advance(quota) catch |err| switch (err) {
            error.ScanBudget => false,
            error.TransformConflict => conflict: {
                self.plan.summary.conflicts = 1;
                self.phase = .done;
                break :conflict true;
            },
            else => return err,
        };
    }
    fn next(self: *Planner, quota: usize) !?Row {
        const before = self.rows.scanned();
        const limit = if (quota == std.math.maxInt(usize)) null else before +| @max(1, (quota - self.work.spent) / 32);
        const row = try self.rows.nextWithin(limit);
        try self.work.charge(@as(usize, @intCast(self.rows.scanned() - before)) *| 32);
        return row;
    }
    fn advance(self: *Planner, quota: usize) !bool {
        const w = &self.work;
        while (w.spent < quota) switch (self.phase) {
            .begin => {
                try w.begin();
                self.phase = .target;
            },
            .target, .donor => {
                const target = self.phase == .target;
                const side = if (target) &w.target else &w.donor;
                if (try self.next(quota)) |row| {
                    try w.scanRow(side, row, if (target) self.target_types else self.donor_types);
                } else {
                    if (side.project == null) return w.fail(side, .spatial_anchor_conflict, 0, null, "IfcProject");
                    self.parents = side.parents.iterator();
                    self.phase = if (target) .target_parents else .donor_parents;
                }
            },
            .target_parents, .donor_parents => {
                const target = self.phase == .target_parents;
                const side = if (target) &w.target else &w.donor;
                if (self.parents.next()) |entry| {
                    var id = entry.key_ptr.*;
                    var depth: usize = 0;
                    while (side.parents.get(id)) |parent| : (depth += 1) {
                        if (depth >= 256) return w.fail(side, .spatial_cycle, id, .{ .same = parent.relation }, "Decomposes");
                        id = parent.owner;
                    }
                    try w.charge(depth * 16 + 16);
                } else {
                    self.index = 0;
                    self.phase = if (target) .target_spatial else .donor_spatial;
                }
            },
            .target_spatial, .donor_spatial => {
                const target = self.phase == .target_spatial;
                const side = if (target) &w.target else &w.donor;
                if (self.index < side.spatial.items.len) {
                    try w.checkSpatial(side, side.spatial.items[self.index]);
                    self.index += 1;
                } else {
                    self.index = 0;
                    self.rows = w.donor.source.rows();
                    self.phase = if (target) .donor else .project;
                }
            },
            .project => {
                try w.anchorProject();
                self.index = 0;
                self.phase = .target_units;
            },
            .target_units, .donor_units => {
                const is_target = self.phase == .target_units;
                const side = if (is_target) &w.target else &w.donor;
                if (self.index < side.unit_rows.items.len) {
                    try w.matchUnit(side, side.unit_rows.items[self.index]);
                    self.index += 1;
                    continue;
                }
                self.index = 0;
                if (is_target) {
                    self.phase = .donor_units;
                    continue;
                }
                w.dedup_keys.clearRetainingCapacity();
                if (w.target_only_units.count() != 0) {
                    self.rows = w.donor.source.rows();
                    self.phase = .donor_unit_measures;
                } else if (w.donor_only_units.count() != 0) {
                    self.rows = w.target.source.rows();
                    self.phase = .target_unit_measures;
                } else {
                    self.contexts = try ContextCursor.init(w, &w.target);
                    self.phase = .target_contexts;
                }
            },
            .donor_unit_measures => {
                if (try self.next(quota)) |row| {
                    try w.checkMissingUnitMeasures(&w.donor, row, self.donor_types, &w.target_only_units);
                } else if (w.donor_only_units.count() != 0) {
                    self.rows = w.target.source.rows();
                    self.phase = .target_unit_measures;
                } else {
                    self.contexts = try ContextCursor.init(w, &w.target);
                    self.phase = .target_contexts;
                }
            },
            .target_unit_measures => {
                if (try self.next(quota)) |row| {
                    try w.checkMissingUnitMeasures(&w.target, row, self.target_types, &w.donor_only_units);
                } else {
                    self.contexts = try ContextCursor.init(w, &w.target);
                    self.phase = .target_contexts;
                }
            },
            .target_contexts, .donor_contexts => {
                const is_target = self.phase == .target_contexts;
                const side = if (is_target) &w.target else &w.donor;
                if (try self.contexts.next(w, side)) |id| {
                    try w.matchAnchor(side, id, .context);
                } else if (is_target) {
                    self.contexts = try ContextCursor.init(w, &w.donor);
                    self.phase = .donor_contexts;
                } else {
                    try w.finishAnchors(.context);
                    self.phase = .target_coordinates;
                }
            },
            .target_coordinates, .donor_coordinates => {
                const is_target = self.phase == .target_coordinates;
                const side = if (is_target) &w.target else &w.donor;
                if (self.index < side.coordinates.items.len) {
                    try w.matchAnchor(side, side.coordinates.items[self.index].id, .coordinate_operation);
                    self.index += 1;
                } else if (is_target) {
                    self.index = 0;
                    self.phase = .donor_coordinates;
                } else {
                    try w.finishAnchors(.coordinate_operation);
                    self.index = 0;
                    self.phase = .target_subcontexts;
                }
            },
            .target_subcontexts, .donor_subcontexts => {
                const is_target = self.phase == .target_subcontexts;
                const side = if (is_target) &w.target else &w.donor;
                if (self.index < side.subcontexts.items.len) {
                    try w.matchSubcontext(side, side.subcontexts.items[self.index]);
                    self.index += 1;
                } else {
                    self.index = 0;
                    if (is_target) {
                        self.phase = .donor_subcontexts;
                    } else {
                        self.rows = w.donor.source.rows();
                        self.phase = .spatial;
                    }
                }
            },
            .spatial => {
                const row = (try self.next(quota)) orelse {
                    self.phase = .unique;
                    continue;
                };
                if (w.spatialAnchor(row)) try w.spatial(row, 0);
            },
            .unique => {
                if (self.index == w.donor.unique_rows.items.len) {
                    self.index = 0;
                    self.phase = .dedup_colours_target;
                    continue;
                }
                try w.joinUnique(w.donor.unique_rows.items[self.index]);
                self.index += 1;
            },
            .dedup_colours_target, .dedup_colours_donor, .dedup_style_atoms_target, .dedup_style_atoms_donor => {
                // Resolve shared colours before their shading/lighting
                // elements, independently of the input statement order.
                const colours = self.phase == .dedup_colours_target or self.phase == .dedup_colours_donor;
                const is_target = self.phase == .dedup_colours_target or self.phase == .dedup_style_atoms_target;
                const side = if (is_target) &w.target else &w.donor;
                const kinds = if (is_target) self.target_types else self.donor_types;
                const rows = if (colours) side.colour_rows.items else side.style_atom_rows.items;
                if (self.index < rows.len) {
                    try w.dedupStyleAtom(side, rows[self.index], kinds);
                    self.index += 1;
                } else {
                    self.index = 0;
                    if (is_target) {
                        self.phase = if (colours) .dedup_colours_donor else .dedup_style_atoms_donor;
                    } else {
                        w.dedup_keys.clearRetainingCapacity();
                        self.phase = if (colours) .dedup_style_atoms_target else .bind_textures;
                    }
                }
            },
            .bind_textures => {
                if (self.index == w.texture_claims.count()) {
                    self.index = 0;
                    self.phase = .dedup_style_textures_target;
                    continue;
                }
                try w.charge(32);
                const donor_id = w.texture_claims.values()[self.index];
                if (!w.texture_peers.contains(donor_id))
                    try w.anchor(w.donor.source.byID(donor_id).?, w.texture_claims.keys()[self.index], .unique);
                self.index += 1;
            },
            .dedup_style_textures_target, .dedup_style_textures_donor => {
                const is_target = self.phase == .dedup_style_textures_target;
                const side = if (is_target) &w.target else &w.donor;
                if (self.index < side.style_texture_rows.items.len) {
                    try w.dedupStyleWithTextures(side, side.style_texture_rows.items[self.index]);
                    self.index += 1;
                } else {
                    self.index = 0;
                    if (is_target) {
                        self.phase = .dedup_style_textures_donor;
                    } else {
                        w.dedup_keys.clearRetainingCapacity();
                        self.phase = .dedup_styles_target;
                    }
                }
            },
            .dedup_styles_target, .dedup_styles_donor => {
                const is_target = self.phase == .dedup_styles_target;
                const side = if (is_target) &w.target else &w.donor;
                if (self.index < side.style_rows.items.len) {
                    try w.dedupSurfaceStyle(side, side.style_rows.items[self.index]);
                    self.index += 1;
                } else {
                    self.index = 0;
                    if (is_target) {
                        self.phase = .dedup_styles_donor;
                    } else {
                        w.dedup_keys.clearRetainingCapacity();
                        self.phase = .dedup_style_assign_target;
                    }
                }
            },
            .dedup_style_assign_target, .dedup_style_assign_donor => {
                const is_target = self.phase == .dedup_style_assign_target;
                const side = if (is_target) &w.target else &w.donor;
                const kinds = if (is_target) self.target_types else self.donor_types;
                if (self.index < side.style_assign_rows.items.len) {
                    try w.dedupStyleAssignment(side, side.style_assign_rows.items[self.index], kinds);
                    self.index += 1;
                } else {
                    self.index = 0;
                    if (is_target) {
                        self.phase = .dedup_style_assign_donor;
                    } else {
                        w.dedup_keys.clearRetainingCapacity();
                        self.phase = .dedup_materials_target;
                    }
                }
            },
            .dedup_materials_target, .dedup_materials_donor => {
                const is_target = self.phase == .dedup_materials_target;
                const side = if (is_target) &w.target else &w.donor;
                if (self.index < side.material_rows.items.len) {
                    try w.dedupMaterial(side, side.material_rows.items[self.index]);
                    self.index += 1;
                } else {
                    self.index = 0;
                    if (is_target) {
                        self.phase = .dedup_materials_donor;
                    } else {
                        w.material_keys.clearRetainingCapacity();
                        self.phase = .dedup_material_sets_target;
                    }
                }
            },
            .dedup_material_sets_target, .dedup_material_sets_donor => {
                const is_target = self.phase == .dedup_material_sets_target;
                const side = if (is_target) &w.target else &w.donor;
                const kinds = if (is_target) self.target_types else self.donor_types;
                if (self.index < side.material_set_rows.items.len) {
                    try w.dedupMaterialSet(side, side.material_set_rows.items[self.index], kinds);
                    self.index += 1;
                } else {
                    self.index = 0;
                    if (is_target) {
                        self.phase = .dedup_material_sets_donor;
                    } else {
                        w.material_set_keys.clearRetainingCapacity();
                        self.phase = .dedup_material_usages_target;
                    }
                }
            },
            .dedup_material_usages_target, .dedup_material_usages_donor => {
                const is_target = self.phase == .dedup_material_usages_target;
                const side = if (is_target) &w.target else &w.donor;
                if (self.index < side.material_usage_rows.items.len) {
                    try w.dedupMaterialUsage(side, side.material_usage_rows.items[self.index]);
                    self.index += 1;
                } else {
                    self.index = 0;
                    if (is_target) {
                        self.phase = .dedup_material_usages_donor;
                    } else {
                        w.dedup_keys.clearRetainingCapacity();
                        self.phase = .match;
                    }
                }
            },
            .match, .combine => {
                const match = self.phase == .match;
                if (self.index == w.donor.relations.items.len) {
                    self.index = 0;
                    self.next_id = w.target.highest;
                    self.rows = w.donor.source.rows();
                    self.plan.summary.output_rows = w.target.source.count();
                    if (match) {
                        w.prune_candidates = try Mask.initEmpty(self.plan.allocator, self.plan.mappings.items.len);
                        self.phase = .prune_seed;
                    } else {
                        self.phase = .patch_relations;
                    }
                    continue;
                }
                const relation = w.donor.relations.items[self.index];
                self.index += 1;
                if (match) try w.matchRelation(relation) else try w.combineRelation(relation);
            },
            .prune_seed => {
                if (self.index == self.plan.mappings.items.len) {
                    self.index = 0;
                    self.phase = if (w.prune_queue.items.len == 0) .remap else .prune_candidates;
                    continue;
                }
                const map = self.plan.mappings.items[self.index];
                self.index += 1;
                try w.charge(16);
                if (map.kind != .remapped) try w.pruneRefs(map.donor, .candidate);
            },
            .prune_candidates, .prune_retain => {
                const candidate = self.phase == .prune_candidates;
                if (self.index == w.prune_queue.items.len) {
                    w.prune_queue.clearRetainingCapacity();
                    self.index = 0;
                    self.phase = if (candidate) .prune_members else .remap;
                    continue;
                }
                const slot = w.prune_queue.items[self.index];
                self.index += 1;
                try w.pruneRefs(self.plan.mappings.items[slot].donor, if (candidate) .candidate else .retain);
            },
            .prune_members => {
                if (self.index == w.donor.relations.items.len) {
                    for (w.unit_additions.items) |unit_id| try w.pruneMark(unit_id, .retain);
                    self.index = 0;
                    self.phase = .prune_retain_seed;
                    continue;
                }
                const relation = w.donor.relations.items[self.index];
                self.index += 1;
                try w.charge(relation.members.len *| 16 +| 16);
                if (self.plan.mapping(relation.row.id).kind == .relationship)
                    for (relation.members) |id| try w.pruneMark(id, .retain);
            },
            .prune_retain_seed => {
                if (self.index == self.plan.mappings.items.len) {
                    self.index = 0;
                    self.phase = .prune_retain;
                    continue;
                }
                const index = self.index;
                self.index += 1;
                try w.charge(16);
                const map = self.plan.mappings.items[index];
                if (map.kind == .remapped and !w.prune_candidates.isSet(index))
                    try w.pruneRefs(map.donor, .retain);
            },
            .remap => {
                if (self.index == self.plan.mappings.items.len) {
                    self.index = 0;
                    self.phase = .metadata_index;
                    continue;
                }
                const index = self.index;
                const map = &self.plan.mappings.items[index];
                self.index += 1;
                try w.charge(16);
                if (map.kind != .remapped) continue;
                if (w.prune_candidates.isSet(index)) {
                    // Malformed metadata on an absorbed row can point at a
                    // product. Never discard a root as an unused dependency.
                    if (self.request.join_spaces_and_zones and w.donor.source.schema().isA(w.donor.source.byID(map.donor).?.type_id, self.donor_types.root))
                        return w.fail(&w.donor, .unsupported_edge, map.donor, null, "Pruned IfcRoot");
                    map.kind = .pruned;
                    continue;
                }
                self.next_id = std.math.add(u64, self.next_id, 1) catch return w.fail(&w.donor, .id_overflow, map.donor, null, "Express ID");
                map.target = self.next_id;
            },
            .metadata_index, .metadata_report => {
                const mode: MetadataWalk.Mode = if (self.phase == .metadata_index) .index else .report;
                if (self.index == self.plan.mappings.items.len) {
                    self.index = 0;
                    if (mode == .index) {
                        self.phase = .metadata_unresolved;
                    } else {
                        try w.prepareRuns();
                        self.cursor = try Cursor.init(&self.plan, w.target.source.pinned, w.donor.source, w.options);
                        self.phase = .output;
                    }
                    continue;
                }
                const map = &self.plan.mappings.items[self.index];
                self.index += 1;
                try w.charge(16);
                if (map.reboundTarget() != null) try w.describeMapping(map, mode);
            },
            .metadata_unresolved => {
                if (self.index == w.metadata_unresolved.items.len) {
                    self.index = 0;
                    self.phase = .combine;
                    continue;
                }
                const ref = w.metadata_unresolved.items[self.index];
                self.index += 1;
                const source = if (ref.side == .target) w.target.source else w.donor.source;
                if (source.byID(ref.id)) |row| {
                    const bytes = source.record(row);
                    try w.charge(bytes.len +| 32);
                    try w.markUnresolvedRefs(ref.side, Scanner.init(bytes));
                }
            },
            .patch_relations => {
                if (self.index == w.target.relations.items.len) {
                    if (w.unit_additions.items.len != 0) {
                        const mapped = try w.a.alloc(u64, w.unit_additions.items.len);
                        for (w.unit_additions.items, mapped) |unit_id, *out_id| out_id.* = self.plan.mapping(unit_id).target;
                        try w.charge(mapped.len *| 32);
                        try w.appendListRefs(w.target_unit_assignment.?, 0, mapped);
                    }
                    self.phase = .finish;
                    continue;
                }
                const relation = w.target.relations.items[self.index];
                self.index += 1;
                try w.charge(16);
                if (w.relation_additions.get(relation.row.slot)) |extra| {
                    try w.charge(extra.items.len *| 32);
                    try w.appendMembers(relation, extra.items);
                }
            },
            .finish => {
                if (try self.next(quota)) |row| {
                    try w.finishDonorRow(self.request, row, self.donor_types.root);
                } else {
                    self.index = 0;
                    self.phase = .metadata_report;
                }
            },
            .output => {
                const span = (try self.cursor.?.nextWithin(if (quota == std.math.maxInt(usize)) null else @max(1, (quota - w.spent) / 32))) orelse {
                    self.phase = .done;
                    return true;
                };
                try w.charge(span.len +| 32);
                self.plan.summary.output_bytes = try writer.addOutputLength(self.plan.summary.output_bytes, span.len);
            },
            .done => return true,
        };
        return false;
    }
};

const Types = struct {
    root: u16,
    project: u16,
    aggregate: u16,
    containment: u16,
    coordinate: ?u16,
    spatial: u16,
    subcontext: u16,
    person_and_organization: u16,
    organization_relationship: u16,
    unit_assignment: u16,
    named_unit: u16,
    si_unit: u16,
    conversion_unit: u16,
    conversion_offset_unit: ?u16,
    context_unit: u16,
    derived_unit: u16,
    derived_unit_element: u16,
    monetary_unit: u16,
    measure_with_unit: u16,
    dimensional_exponents: u16,
    quantity_length: ?u16,
    quantity_area: ?u16,
    quantity_volume: ?u16,
    quantity_weight: ?u16,
    quantity_time: ?u16,
    prop_reference: ?u16,
    prop_single: ?u16,
    prop_list: ?u16,
    prop_bounded: ?u16,
    prop_table: ?u16,
    prop_enum: ?u16,
    prop_enumerated: ?u16,
    table: ?u16,
    table_row: ?u16,
    table_column: ?u16,
    regular_time_series: ?u16,
    irregular_time_series: ?u16,
    time_series_value: ?u16,
    irregular_time_series_value: ?u16,
    colour_rgb: ?u16,
    surface_texture: ?u16,
    texture_coordinate: ?u16,
    surface_style: ?u16,
    surface_style_shading: ?u16,
    surface_style_lighting: ?u16,
    surface_style_refraction: ?u16,
    surface_style_textures: ?u16,
    ext_surface_style: ?u16,
    presentation_style_assignment: ?u16,
    material: ?u16,
    material_properties: ?u16,
    material_rep: ?u16,
    material_layer: ?u16,
    material_layer_set: ?u16,
    material_layer_set_usage: ?u16,
    material_constituent: ?u16,
    material_constituent_set: ?u16,
    material_profile: ?u16,
    material_profile_set: ?u16,
    material_profile_set_usage: ?u16,
    material_list: ?u16,
    profile_properties: ?u16,
    property_dependency: ?u16,
    presentation_layer: ?u16,
    material_classification_rel: ?u16,
    material_rel: ?u16,
    external_ref_rel: ?u16,
    resource_approval_rel: ?u16,
    resource_constraint_rel: ?u16,

    fn init(schema: Schema) Types {
        return .{
            .root = schema.entityIndex("IFCROOT").?,
            .project = schema.entityIndex("IFCPROJECT").?,
            .aggregate = schema.entityIndex("IFCRELAGGREGATES").?,
            .containment = schema.entityIndex("IFCRELCONTAINEDINSPATIALSTRUCTURE").?,
            .coordinate = schema.entityIndex("IFCCOORDINATEOPERATION"),
            .spatial = schema.entityIndex("IFCSPATIALSTRUCTUREELEMENT").?,
            .subcontext = schema.entityIndex("IFCGEOMETRICREPRESENTATIONSUBCONTEXT").?,
            .person_and_organization = schema.entityIndex("IFCPERSONANDORGANIZATION").?,
            .organization_relationship = schema.entityIndex("IFCORGANIZATIONRELATIONSHIP").?,
            .unit_assignment = schema.entityIndex("IFCUNITASSIGNMENT").?,
            .named_unit = schema.entityIndex("IFCNAMEDUNIT").?,
            .si_unit = schema.entityIndex("IFCSIUNIT").?,
            .conversion_unit = schema.entityIndex("IFCCONVERSIONBASEDUNIT").?,
            .conversion_offset_unit = schema.entityIndex("IFCCONVERSIONBASEDUNITWITHOFFSET"),
            .context_unit = schema.entityIndex("IFCCONTEXTDEPENDENTUNIT").?,
            .derived_unit = schema.entityIndex("IFCDERIVEDUNIT").?,
            .derived_unit_element = schema.entityIndex("IFCDERIVEDUNITELEMENT").?,
            .monetary_unit = schema.entityIndex("IFCMONETARYUNIT").?,
            .measure_with_unit = schema.entityIndex("IFCMEASUREWITHUNIT").?,
            .dimensional_exponents = schema.entityIndex("IFCDIMENSIONALEXPONENTS").?,
            .quantity_length = schema.entityIndex("IFCQUANTITYLENGTH"),
            .quantity_area = schema.entityIndex("IFCQUANTITYAREA"),
            .quantity_volume = schema.entityIndex("IFCQUANTITYVOLUME"),
            .quantity_weight = schema.entityIndex("IFCQUANTITYWEIGHT"),
            .quantity_time = schema.entityIndex("IFCQUANTITYTIME"),
            .prop_reference = schema.entityIndex("IFCPROPERTYREFERENCEVALUE"),
            .prop_single = schema.entityIndex("IFCPROPERTYSINGLEVALUE"),
            .prop_list = schema.entityIndex("IFCPROPERTYLISTVALUE"),
            .prop_bounded = schema.entityIndex("IFCPROPERTYBOUNDEDVALUE"),
            .prop_table = schema.entityIndex("IFCPROPERTYTABLEVALUE"),
            .prop_enum = schema.entityIndex("IFCPROPERTYENUMERATION"),
            .prop_enumerated = schema.entityIndex("IFCPROPERTYENUMERATEDVALUE"),
            .table = schema.entityIndex("IFCTABLE"),
            .table_row = schema.entityIndex("IFCTABLEROW"),
            .table_column = schema.entityIndex("IFCTABLECOLUMN"),
            .regular_time_series = schema.entityIndex("IFCREGULARTIMESERIES"),
            .irregular_time_series = schema.entityIndex("IFCIRREGULARTIMESERIES"),
            .time_series_value = schema.entityIndex("IFCTIMESERIESVALUE"),
            .irregular_time_series_value = schema.entityIndex("IFCIRREGULARTIMESERIESVALUE"),
            .colour_rgb = schema.entityIndex("IFCCOLOURRGB"),
            .surface_texture = schema.entityIndex("IFCSURFACETEXTURE"),
            .texture_coordinate = schema.entityIndex("IFCTEXTURECOORDINATE"),
            .surface_style = schema.entityIndex("IFCSURFACESTYLE"),
            .surface_style_shading = schema.entityIndex("IFCSURFACESTYLESHADING"),
            .surface_style_lighting = schema.entityIndex("IFCSURFACESTYLELIGHTING"),
            .surface_style_refraction = schema.entityIndex("IFCSURFACESTYLEREFRACTION"),
            .surface_style_textures = schema.entityIndex("IFCSURFACESTYLEWITHTEXTURES"),
            .ext_surface_style = schema.entityIndex("IFCEXTERNALLYDEFINEDSURFACESTYLE"),
            .presentation_style_assignment = schema.entityIndex("IFCPRESENTATIONSTYLEASSIGNMENT"),
            .material = schema.entityIndex("IFCMATERIAL"),
            .material_properties = schema.entityIndex("IFCMATERIALPROPERTIES"),
            .material_rep = schema.entityIndex("IFCMATERIALDEFINITIONREPRESENTATION"),
            .material_layer = schema.entityIndex("IFCMATERIALLAYER"),
            .material_layer_set = schema.entityIndex("IFCMATERIALLAYERSET"),
            .material_layer_set_usage = schema.entityIndex("IFCMATERIALLAYERSETUSAGE"),
            .material_constituent = schema.entityIndex("IFCMATERIALCONSTITUENT"),
            .material_constituent_set = schema.entityIndex("IFCMATERIALCONSTITUENTSET"),
            .material_profile = schema.entityIndex("IFCMATERIALPROFILE"),
            .material_profile_set = schema.entityIndex("IFCMATERIALPROFILESET"),
            .material_profile_set_usage = schema.entityIndex("IFCMATERIALPROFILESETUSAGE"),
            .material_list = schema.entityIndex("IFCMATERIALLIST"),
            .profile_properties = schema.entityIndex("IFCPROFILEPROPERTIES"),
            .property_dependency = schema.entityIndex("IFCPROPERTYDEPENDENCYRELATIONSHIP"),
            .presentation_layer = schema.entityIndex("IFCPRESENTATIONLAYERASSIGNMENT"),
            .material_classification_rel = schema.entityIndex("IFCMATERIALCLASSIFICATIONRELATIONSHIP"),
            .material_rel = schema.entityIndex("IFCMATERIALRELATIONSHIP"),
            .external_ref_rel = schema.entityIndex("IFCEXTERNALREFERENCERELATIONSHIP"),
            .resource_approval_rel = schema.entityIndex("IFCRESOURCEAPPROVALRELATIONSHIP"),
            .resource_constraint_rel = schema.entityIndex("IFCRESOURCECONSTRAINTRELATIONSHIP"),
        };
    }

    fn isStyleAtomDedup(self: Types, schema: Schema, type_id: u16) bool {
        if (self.surface_texture != null and schema.isA(type_id, self.surface_texture.?)) return true;
        if (self.surface_style_shading != null and schema.isA(type_id, self.surface_style_shading.?)) return true;
        if (self.surface_style_lighting != null and type_id == self.surface_style_lighting.?) return true;
        if (self.surface_style_refraction != null and type_id == self.surface_style_refraction.?) return true;
        if (self.ext_surface_style != null and type_id == self.ext_surface_style.?) return true;
        return false;
    }

    fn isUnit(self: Types, schema: Schema, type_id: u16) bool {
        return schema.isA(type_id, self.named_unit) or
            type_id == self.derived_unit or
            type_id == self.monetary_unit;
    }

    fn isUnitDecl(self: Types, schema: Schema, type_id: u16) bool {
        return self.isUnit(schema, type_id) or
            type_id == self.unit_assignment or
            type_id == self.derived_unit_element or
            type_id == self.measure_with_unit or
            type_id == self.dimensional_exponents;
    }
};

const Parent = struct { owner: u64, relation: u64 };
const Role = enum { aggregate, containment };
const Relation = struct {
    row: Row,
    role: Role,
    owner: u64,
    members: []const u64,
    members_column: u16,
};
const RelationKey = struct { owner: u64, role: Role };
const AnchorKind = enum { context, coordinate_operation };
const AnchorKeyIndex = std.HashMapUnmanaged(Digest, struct { id: u64, matched: bool = false }, struct {
    pub fn hash(_: @This(), digest: Digest) u64 {
        return std.mem.readInt(u64, digest[0..8], .little);
    }
    pub fn eql(_: @This(), left: Digest, right: Digest) bool {
        return std.mem.eql(u8, &left, &right);
    }
}, 80);
const DigestRow = struct {
    digest: Digest,
    row: Row,

    fn less(_: void, left: DigestRow, right: DigestRow) bool {
        return switch (std.mem.order(u8, &left.digest, &right.digest)) {
            .lt => true,
            .gt => false,
            .eq => left.row.id < right.row.id,
        };
    }
};

const MaterialSignature = struct {
    digest: Digest,
    row: Row,
    props: []const DigestRow,
    rep: ?Row,
};

const MaterialMemberSig = struct {
    digest: Digest,
    row: Row,
    props: []const DigestRow,

    fn less(_: void, left: MaterialMemberSig, right: MaterialMemberSig) bool {
        return switch (std.mem.order(u8, &left.digest, &right.digest)) {
            .lt => true,
            .gt => false,
            .eq => left.row.id < right.row.id,
        };
    }
};

const MaterialSetSignature = struct {
    digest: Digest,
    row: Row,
    props: []const DigestRow,
    members: []const MaterialMemberSig,
};

const DigestHashContext = struct {
    pub fn hash(_: @This(), digest: Digest) u64 {
        return std.mem.readInt(u64, digest[0..8], .little);
    }
    pub fn eql(_: @This(), left: Digest, right: Digest) bool {
        return std.mem.eql(u8, &left, &right);
    }
};

const DedupIndex = std.HashMapUnmanaged(Digest, u64, DigestHashContext, 80);
const MaterialDedupIndex = std.HashMapUnmanaged(Digest, MaterialSignature, DigestHashContext, 80);
const MaterialSetDedupIndex = std.HashMapUnmanaged(Digest, MaterialSetSignature, DigestHashContext, 80);

// Share the column flags across a table's rows. Only rows belonging to
// multiple tables need a chain of additional owners.
const TableUnits = struct {
    columns: []const bool,
    next: ?*const TableUnits = null,

    fn explicitAt(self: *const TableUnits, index: usize) bool {
        var owner: ?*const TableUnits = self;
        while (owner) |table| : (owner = table.next) {
            if (index >= table.columns.len or !table.columns[index]) return false;
        }
        return true;
    }
};

// One byte per slot, including sparse Express IDs and relay inputs. Saturation
// means we cannot prove private ownership, never that the count is exact.
const Inbound = packed struct(u8) {
    count: u7 = 0,
    anchored: bool = false,
};

const DedupInfo = struct {
    height: u8,
    limited: bool = false,
    needs_ownership: bool = false,
};

const Side = struct {
    source: Source,
    project: ?Row = null,
    highest: u64 = 0,
    guids: std.StringHashMapUnmanaged(u64) = .empty,
    parents: std.AutoHashMapUnmanaged(u64, Parent) = .empty,
    containers: std.AutoHashMapUnmanaged(u64, Parent) = .empty,
    relations: std.ArrayList(Relation) = .empty,
    relation_by_owner: std.AutoHashMapUnmanaged(RelationKey, usize) = .empty,
    coordinates: std.ArrayList(Row) = .empty,
    subcontexts: std.ArrayList(Row) = .empty,
    unique: validator.UniqueIndex = .empty,
    unique_rows: std.ArrayList(Row) = .empty,
    spatial: std.ArrayList(Row) = .empty,
    canonical: std.AutoHashMapUnmanaged(u64, Digest) = .empty,
    paths: std.AutoHashMapUnmanaged(u64, void) = .empty,
    organization_links: IdMap = .empty,
    unit_rows: std.ArrayList(Row) = .empty,
    colour_rows: std.ArrayList(Row) = .empty,
    style_atom_rows: std.ArrayList(Row) = .empty,
    style_texture_rows: std.ArrayList(Row) = .empty,
    style_rows: std.ArrayList(Row) = .empty,
    style_assign_rows: std.ArrayList(Row) = .empty,
    material_rows: std.ArrayList(Row) = .empty,
    material_set_rows: std.ArrayList(Row) = .empty,
    material_usage_rows: std.ArrayList(Row) = .empty,
    material_props: std.AutoHashMapUnmanaged(u64, std.ArrayList(Row)) = .empty,
    material_reps: std.AutoHashMapUnmanaged(u64, std.ArrayList(Row)) = .empty,
    blocked_dedup: std.AutoHashMapUnmanaged(u64, void) = .empty,
    dedup_heights: std.AutoHashMapUnmanaged(u64, DedupInfo) = .empty,
    member_owners: IdMap = .empty,
    inbound: []Inbound = &.{},
    timeseries_explicit_unit: std.AutoHashMapUnmanaged(u64, bool) = .empty,
    table_units: std.AutoHashMapUnmanaged(u64, TableUnits) = .empty,
    mapped_textures: std.AutoHashMapUnmanaged(u64, void) = .empty,
};
const OrganizationLink = enum(u5) {
    engages,
    relates,
    is_related_by,

    fn field(self: OrganizationLink) []const u8 {
        return switch (self) {
            .engages => "ApplicationDeveloper.Engages",
            .relates => "ApplicationDeveloper.Relates",
            .is_related_by => "ApplicationDeveloper.IsRelatedBy",
        };
    }
};

// Index paired instances across every reuse before reporting. A row paired
// with multiple peers represents a split or collapse in reference sharing.
const MetadataPeer = struct {
    first: ?struct { id: u64, mapping: u64 } = null,
    shared: bool = false,
    differs: bool = false,
    incomplete_walk: bool = false,
    unresolved: bool = false,
    retained_holder: ?u64 = null,

    fn uncertain(self: MetadataPeer) bool {
        return self.unresolved or (self.incomplete_walk and (self.shared or self.retained_holder != null));
    }
};

const MetadataWalk = struct {
    const max_depth = 12;
    const max_items = 128;
    const max_rows = 512;
    const max_fields = 64;
    const Token = cold_host.parser_step_tokenizer.Token;
    const Pair = struct { target: u64, donor: u64 };
    const Mode = enum { index, report };
    const Frontier = union(enum) { row: Pair, attribute: [2]?[]const u8 };

    path: std.Io.Writer,
    mode: Mode,
    mapping: u64,
    frontier: ?Frontier = null,
    fields: std.ArrayList([]const u8) = .empty,
    truncated: bool = false,
    remaining_values: usize = 16_384,

    fn add(self: *MetadataWalk, work: *Work, name: []const u8) !void {
        if (self.mode == .index) return;
        for (self.fields.items) |field| if (std.mem.eql(u8, field, name)) return;
        if (self.fields.items.len == max_fields) {
            self.truncated = true;
            return;
        }
        const a = work.plan.metadata.allocator();
        try self.fields.append(a, try a.dupe(u8, name));
    }

    fn note(self: *MetadataWalk, work: *Work) !void {
        const name = self.path.buffered();
        try self.add(work, if (name.len == 0) "Record" else name);
    }

    fn cut(self: *MetadataWalk, work: *Work) !void {
        self.truncated = true;
        if (self.mode == .index) if (self.frontier) |frontier| {
            self.frontier = null;
            switch (frontier) {
                .row => |pair| {
                    try work.markUnresolved(.target, pair.target);
                    try work.markUnresolved(.donor, pair.donor);
                },
                .attribute => |values| {
                    if (values[0]) |raw| try work.markUnresolvedRefs(.target, Scanner.initFragment(raw));
                    if (values[1]) |raw| try work.markUnresolvedRefs(.donor, Scanner.initFragment(raw));
                },
            }
        };
        try self.note(work);
    }

    fn stop(self: *MetadataWalk, work: *Work) error{ OutOfMemory, StopAttribute } {
        self.cut(work) catch |err| return err;
        return error.StopAttribute;
    }

    fn next(self: *MetadataWalk, work: *Work, tokens: *Tokens) !Token {
        return tokens.next() catch return self.stop(work);
    }

    fn row(self: *MetadataWalk, work: *Work, left: Row, right: Row, depth: u32) anyerror!void {
        const pair: Pair = .{ .target = left.id, .donor = right.id };
        // A repeated pair was already compared. A new pair can still expose
        // nested differences even when either member was seen with a peer.
        if (work.metadata_seen.contains(pair)) return;
        const frontier = self.frontier;
        defer self.frontier = frontier;
        self.frontier = .{ .row = pair };
        if (self.mode == .index) {
            try work.indexMetadataPair(pair, self.mapping);
        } else {
            try self.sharing(work, pair);
        }
        if (depth >= max_depth or work.metadata_seen.count() >= max_rows) return self.cut(work);
        try work.metadata_seen.put(work.plan.allocator, pair, {});

        if (left.type_id != right.type_id) {
            try self.cut(work);
            if (self.path.end == 0) return self.add(work, "EntityType");
            return;
        }
        const t = work.target.source;
        const d = work.donor.source;
        const lb = t.record(left);
        const rb = d.record(right);
        try work.charge(lb.len +| rb.len +| 32);
        const AttrIterator = cold_host.parser_record_store.AttrIterator;
        var ta = AttrIterator.init(lb);
        var da = AttrIterator.init(rb);
        var column: u16 = 0;
        while (true) : (column += 1) {
            const lhs = ta.next();
            const rhs = da.next();
            if (lhs == null and rhs == null) break;
            const before = self.path.end;
            defer self.path.end = before;
            const name = t.schema().attributeNameAt(left.type_id, column) orelse "Record";
            if (before != 0) self.path.writeByte('.') catch return self.cut(work);
            self.path.writeAll(name) catch return self.cut(work);
            const row_frontier = self.frontier;
            defer self.frontier = row_frontier;
            self.frontier = .{ .attribute = .{ lhs, rhs } };
            if (lhs == null or rhs == null) {
                try self.cut(work);
                continue;
            }
            const aggregate = t.schema().attributeAggregateAt(left.type_id, column);
            self.attribute(work, lhs.?, rhs.?, depth, aggregate) catch |err| switch (err) {
                error.StopAttribute => {},
                else => return err,
            };
        }
    }

    fn sharing(self: *MetadataWalk, work: *Work, pair: Pair) !void {
        const target = work.metadata_peers[0].get(pair.target) orelse return self.cut(work);
        const donor = work.metadata_peers[1].get(pair.donor) orelse return self.cut(work);
        if (target.uncertain() or donor.uncertain()) self.truncated = true;
        if (target.differs or donor.differs) try self.note(work);
        if (donor.retained_holder) |holder| {
            if (work.plan.mapping(pair.donor).target == pair.target) return;
            var storage: [560]u8 = undefined;
            const path = self.path.buffered();
            const name = std.fmt.bufPrint(&storage, "{s} (shared with retained #{d})", .{
                if (path.len == 0) "Record" else path, holder,
            }) catch return self.cut(work);
            try self.add(work, name);
        }
    }

    fn attribute(self: *MetadataWalk, work: *Work, left: []const u8, right: []const u8, depth: u32, aggregate: AggregateKind) !void {
        var t = Tokens.init(left);
        var d = Tokens.init(right);
        const lhs = try self.next(work, &t);
        const rhs = try self.next(work, &d);
        if ((aggregate == .set or aggregate == .bag) and lhs == .l_paren and rhs == .l_paren)
            return self.unordered(work, left, right, depth + 1);
        try self.value(work, &t, &d, lhs, rhs, depth);
        const x = try self.next(work, &t);
        const y = try self.next(work, &d);
        if (x != .eof or y != .eof) return self.stop(work);
    }

    const Member = struct {
        raw: []const u8,
        digest: Digest = undefined,
        index: usize,

        fn collect(raw: []const u8, members: *[max_items]Member) ?[]Member {
            const list = lazy.scan(raw) orelse return null;
            if (list.kind != .list) return null;
            var it = lazy.ElementIterator.init(list.inner);
            var len: usize = 0;
            while (it.nextChecked() catch return null) |item| {
                if (len == max_items) return null;
                members[len] = .{ .raw = item, .index = len };
                len += 1;
            }
            return members[0..len];
        }

        fn less(_: void, left: Member, right: Member) bool {
            return switch (std.mem.order(u8, &left.digest, &right.digest)) {
                .lt => true,
                .gt => false,
                .eq => left.index < right.index,
            };
        }

        fn sameDigest(left: Member, right: Member) bool {
            return std.mem.eql(u8, &left.digest, &right.digest);
        }
    };

    fn hashMembers(work: *Work, side: *Side, members: []Member) !void {
        for (members) |*item| {
            var hash: Hash = .init(.{});
            try work.hashTokens(side, &hash, item.raw, 0);
            item.digest = hash.finalResult();
        }
        wasm_sort.sortUnstable(Member, members, {}, Member.less);
    }

    fn unordered(self: *MetadataWalk, work: *Work, left: []const u8, right: []const u8, depth: u32) anyerror!void {
        const digest_budget = 128 * 1024;
        if (depth >= max_depth or left.len +| right.len > digest_budget) return self.cut(work);
        var lhs: [max_items]Member = undefined;
        var rhs: [max_items]Member = undefined;
        const t = Member.collect(left, &lhs) orelse return self.cut(work);
        const d = Member.collect(right, &rhs) orelse return self.cut(work);
        {
            // Bound new canonical work for metadata. Reuse the anchor and
            // UNIQUE digest cache whenever a member was already compared.
            const end = work.metadata_digest_end;
            defer work.metadata_digest_end = end;
            work.metadata_digest_end = work.spent +| digest_budget;
            hashMembers(work, &work.target, t) catch |err| switch (err) {
                error.InvalidAnchor, error.MetadataLimit => return self.cut(work),
                else => return err,
            };
            hashMembers(work, &work.donor, d) catch |err| switch (err) {
                error.InvalidAnchor, error.MetadataLimit => return self.cut(work),
                else => return err,
            };
        }
        var i: usize = 0;
        var j: usize = 0;
        var unmatched_t: ?Member = null;
        var unmatched_d: ?Member = null;
        var ambiguous = false;
        while (i < t.len and j < d.len) {
            switch (std.mem.order(u8, &t[i].digest, &d[j].digest)) {
                .eq => {
                    const first_t = i;
                    const first_d = j;
                    i += 1;
                    j += 1;
                    while (i < t.len and t[first_t].sameDigest(t[i])) i += 1;
                    while (j < d.len and d[first_d].sameDigest(d[j])) j += 1;
                    if (i - first_t == 1 and j - first_d == 1) {
                        try self.member(work, t[first_t], d[first_d], depth);
                    } else {
                        try self.cut(work);
                    }
                },
                .lt => {
                    ambiguous = ambiguous or unmatched_t != null;
                    unmatched_t = t[i];
                    i += 1;
                },
                .gt => {
                    ambiguous = ambiguous or unmatched_d != null;
                    unmatched_d = d[j];
                    j += 1;
                },
            }
        }
        if (t.len - i > 1 or d.len - j > 1) return self.cut(work);
        if (i < t.len) {
            ambiguous = ambiguous or unmatched_t != null;
            unmatched_t = t[i];
        }
        if (j < d.len) {
            ambiguous = ambiguous or unmatched_d != null;
            unmatched_d = d[j];
        }
        if (ambiguous or (unmatched_t == null) != (unmatched_d == null)) return self.cut(work);
        // After digest matching, a sole unmatched member on each side can
        // still explain the difference without depending on SET order.
        if (unmatched_t) |a| try self.member(work, a, unmatched_d.?, depth);
    }

    fn member(self: *MetadataWalk, work: *Work, left: Member, right: Member, depth: u32) !void {
        const before = self.path.end;
        defer self.path.end = before;
        self.path.print("[{d}]", .{left.index}) catch return self.cut(work);
        self.attribute(work, left.raw, right.raw, depth, .none) catch |err| switch (err) {
            error.StopAttribute => {},
            else => return err,
        };
    }

    fn value(self: *MetadataWalk, work: *Work, t: *Tokens, d: *Tokens, left: Token, right: Token, depth: u32) anyerror!void {
        if (self.remaining_values == 0) return self.stop(work);
        self.remaining_values -= 1;
        if (@backingInt(left) != @backingInt(right)) {
            try self.note(work);
            try self.skipValue(work, t, left);
            try self.skipValue(work, d, right);
            return;
        }
        switch (left) {
            .ref_ => |digits| {
                const lhs = work.target.source.byID(parseID(digits) catch return self.cut(work)) orelse return self.cut(work);
                const rhs = work.donor.source.byID(parseID(right.ref_) catch return self.cut(work)) orelse return self.cut(work);
                try self.row(work, lhs, rhs, depth + 1);
            },
            .l_paren => try self.items(work, t, d, depth + 1, true),
            .keyword => |name| {
                if (!std.mem.eql(u8, name, right.keyword)) try self.note(work);
                const a = try self.next(work, t);
                const b = try self.next(work, d);
                if (a != .l_paren or b != .l_paren) return self.stop(work);
                try self.items(work, t, d, depth + 1, false);
            },
            .omitted, .asterisk => {},
            inline .integer, .real, .string, .binary, .enum_ => |literal, tag| {
                if (!std.mem.eql(u8, literal, @field(right, @tagName(tag)))) try self.note(work);
            },
            else => return self.stop(work),
        }
    }

    fn skipValue(self: *MetadataWalk, work: *Work, tokens: *Tokens, first: Token) !void {
        const token = if (first == .keyword) try self.next(work, tokens) else first;
        switch (token) {
            .l_paren => {},
            .comma, .r_paren, .eof => return self.stop(work),
            else => {
                if (first == .keyword) return self.stop(work);
                if (first == .ref_) try self.cut(work);
                return;
            },
        }
        // The other value has a different shape. Consume the group so the
        // next element still compares, and mark its unpaired children.
        try self.cut(work);
        try self.skipGroup(work, tokens, 1);
    }

    fn skipGroup(self: *MetadataWalk, work: *Work, tokens: *Tokens, depth: usize) !void {
        var open = depth;
        while (open != 0) {
            if (self.remaining_values == 0) return self.stop(work);
            self.remaining_values -= 1;
            switch (try self.next(work, tokens)) {
                .l_paren => open += 1,
                .r_paren => open -= 1,
                .eof => return self.stop(work),
                else => {},
            }
        }
    }

    fn items(self: *MetadataWalk, work: *Work, t: *Tokens, d: *Tokens, depth: u32, indexed: bool) !void {
        if (depth >= max_depth) {
            try self.cut(work);
            return error.StopAttribute;
        }
        var i: usize = 0;
        while (true) : (i += 1) {
            const left = try self.next(work, t);
            const right = try self.next(work, d);
            if (left == .r_paren or right == .r_paren) {
                if (left == .r_paren and right == .r_paren) return;
                try self.cut(work);
                const other = if (left == .r_paren) right else left;
                if (other == .eof) return self.stop(work);
                return self.skipGroup(work, if (left == .r_paren) d else t, if (other == .l_paren) 2 else 1);
            }
            if (i == max_items) {
                try self.cut(work);
                return error.StopAttribute;
            }
            {
                const before = self.path.end;
                defer self.path.end = before;
                if (indexed) self.path.print("[{d}]", .{i}) catch {
                    try self.cut(work);
                    return error.StopAttribute;
                };
                try self.value(work, t, d, left, right, depth);
            }
            const a = try self.next(work, t);
            const b = try self.next(work, d);
            if (a == .r_paren and b == .r_paren) return;
            if ((a == .r_paren and b == .comma) or (a == .comma and b == .r_paren)) {
                try self.cut(work);
                return self.skipGroup(work, if (a == .r_paren) d else t, 1);
            }
            if (a != .comma or b != .comma) return self.stop(work);
        }
    }
};

const ContextCursor = struct {
    tokens: Tokens,
    finished: bool = false,

    fn init(work: *Work, side: *Side) !ContextCursor {
        const project = side.project.?;
        var tokens = Tokens.init(attr(side.source, project, "RepresentationContexts") orelse "");
        const token = tokens.next() catch return invalid(work, side);
        if (token != .l_paren) return invalid(work, side);
        return .{ .tokens = tokens };
    }

    fn next(self: *ContextCursor, work: *Work, side: *Side) !?u64 {
        if (self.finished) return null;
        const token = self.tokens.next() catch return invalid(work, side);
        if (token != .ref_) return invalid(work, side);
        const id = parseID(token.ref_) catch return invalid(work, side);
        switch (self.tokens.next() catch return invalid(work, side)) {
            .comma => {},
            .r_paren => {
                const end = self.tokens.next() catch return invalid(work, side);
                if (end != .eof) return invalid(work, side);
                self.finished = true;
            },
            else => return invalid(work, side),
        }
        const row = side.source.byID(id).?;
        const schema = side.source.schema();
        if (!isA(schema, row, "IFCGEOMETRICREPRESENTATIONCONTEXT") or isA(schema, row, "IFCGEOMETRICREPRESENTATIONSUBCONTEXT"))
            return work.fail(side, .incompatible_context, id, .{ .same = side.project.?.id }, "RepresentationContexts");
        return id;
    }

    fn invalid(work: *Work, side: *Side) error{TransformConflict} {
        return work.fail(side, .incompatible_context, side.project.?.id, null, "RepresentationContexts");
    }
};

fn parseID(digits: []const u8) !u64 {
    // The tokenizer supplies ASCII digits. Use edit-local arithmetic so the
    // record indexer's checked integer parser keeps its read-path codegen.
    var id: u64 = 0;
    for (digits) |byte| {
        const digit: u64 = byte - '0';
        if (id > (std.math.maxInt(u64) - digit) / 10) return error.IdOverflow;
        id = id * 10 + digit;
    }
    if (id == 0) return error.InvalidArgument;
    return id;
}

fn isA(schema: Schema, row: Row, name: []const u8) bool {
    return if (schema.entityIndex(name)) |base| schema.isA(row.type_id, base) else false;
}

fn attr(source: Source, row: Row, name: []const u8) ?[]const u8 {
    const column = source.schema().attrIndex(row.type_id, name) orelse return null;
    return edit.attr(source.record(row), column);
}

fn readRef(raw: []const u8) !u64 {
    var tokens = Tokens.init(raw);
    const token = try tokens.next();
    if (token != .ref_ or try tokens.next() != .eof) return error.InvalidAnchor;
    return parseID(token.ref_);
}

fn refList(a: Allocator, raw: []const u8) ![]const u64 {
    var tokens = Tokens.init(raw);
    if (try tokens.next() != .l_paren) return error.InvalidAnchor;
    var list: std.ArrayList(u64) = .empty;
    errdefer list.deinit(a);
    while (true) {
        const token = try tokens.next();
        if (token != .ref_) return error.InvalidAnchor;
        try list.append(a, try parseID(token.ref_));
        switch (try tokens.next()) {
            .r_paren => break,
            .comma => {},
            else => return error.InvalidAnchor,
        }
    }
    if (try tokens.next() != .eof) return error.InvalidAnchor;
    return list.toOwnedSlice(a);
}

const Work = struct {
    a: Allocator,
    plan: *Plan,
    target: Side,
    donor: Side,
    options: transform.Options,
    joined: std.AutoHashMapUnmanaged(u64, void) = .empty,
    visiting: std.AutoHashMapUnmanaged(u64, void) = .empty,
    minted: std.StringHashMapUnmanaged(void) = .empty,
    rebound_unique: validator.UniqueIndex = .empty,
    relation_additions: std.AutoHashMapUnmanaged(u32, std.ArrayList(u64)) = .empty,
    prune_candidates: Mask = .{},
    prune_queue: std.ArrayList(u32) = .empty,
    metadata_peers: [2]std.AutoHashMapUnmanaged(u64, MetadataPeer) = @splat(.empty),
    metadata_seen: std.AutoHashMapUnmanaged(MetadataWalk.Pair, void) = .empty,
    metadata_unresolved: std.ArrayList(struct { side: InputSide, id: u64 }) = .empty,
    metadata_digest_end: ?usize = null,
    anchor_keys: AnchorKeyIndex = .empty,
    dedup_keys: DedupIndex = .empty,
    equivalent_ids: std.AutoHashMapUnmanaged(u64, *u64) = .empty,
    material_keys: MaterialDedupIndex = .empty,
    material_set_keys: MaterialSetDedupIndex = .empty,
    texture_claims: std.AutoArrayHashMapUnmanaged(u64, u64) = .empty,
    // Comparable in parent signatures only. Retained rows keep their own IDs.
    texture_peers: std.AutoHashMapUnmanaged(u64, u64) = .empty,
    target_only_units: std.StringHashMapUnmanaged(u64) = .empty,
    donor_only_units: std.StringHashMapUnmanaged(u64) = .empty,
    unit_additions: std.ArrayList(u64) = .empty,
    target_unit_ids: std.AutoHashMapUnmanaged(u64, void) = .empty,
    target_unit_assignment: ?Row = null,
    unmatched_anchors: usize = 0,
    spent: usize = 0,

    fn poll(self: *Work) !void {
        try self.target.source.check();
        try self.donor.source.check();
        if (self.options.cancellation) |signal| try signal.check();
    }

    fn charge(self: *Work, units: usize) !void {
        self.spent +|= units;
        try self.poll();
    }

    fn fail(self: *Work, side: *const Side, kind: @FieldType(transform.Conflict, "kind"), id: u64, holder: ?Holder, role: []const u8) error{TransformConflict} {
        self.plan.conflict_side = if (side == &self.target) .target else .donor;
        self.plan.conflict_holder_side = if (holder) |source| switch (source) {
            .same => self.plan.conflict_side,
            .target => .target,
            .donor => .donor,
        } else null;
        self.plan.conflict = .{ .kind = kind, .entity = id, .holder = if (holder) |source| switch (source) {
            inline else => |value| value,
        } else null, .role = role };
        return error.TransformConflict;
    }

    fn begin(self: *Work) !void {
        try self.poll();
        const target = self.target.source.pinned;
        const schema = target.schema();
        if (!self.target.source.bound() or !self.donor.source.bound() or schema != self.donor.source.schema())
            return self.fail(&self.donor, .incompatible_schema, 0, null, "FILE_SCHEMA");
        if (self.target.source.bom() != self.donor.source.bom())
            return self.fail(&self.donor, .incompatible_encoding, 0, null, "STEP encoding");
        self.plan.keep = try Mask.initEmpty(self.plan.allocator, target.slotBound());
        for ([_]*Side{ &self.target, &self.donor }) |side| {
            side.inbound = try self.a.alloc(Inbound, side.source.slotBound());
            @memset(side.inbound, .{});
        }
        // Base type counts and overlay deltas are available from the pin.
        // Reserving once avoids rehashing hundreds of thousands of keys
        // inside one worker slice.
        const root = schema.entityIndex("IFCROOT").?;
        try self.target.guids.ensureTotalCapacity(self.plan.allocator, self.target.source.rootCount(root));
        try self.donor.guids.ensureTotalCapacity(self.plan.allocator, self.donor.source.rootCount(root));
    }

    fn prepareRuns(self: *Work) !void {
        const target = self.target.source.pinned;
        self.plan.unchanged = try self.plan.keep.clone(self.plan.allocator);
        var patches = self.plan.patches.keyIterator();
        while (patches.next()) |slot| self.plan.unchanged.unset(slot.*);
        if (target.snapshot.overlay()) |overlay| {
            var touched = overlay.touched.iterator(.{});
            while (touched.next()) |slot| self.plan.unchanged.unset(slot);
        }
        self.plan.summary.rewritten_rows += self.plan.patches.count();
    }

    fn scanRow(self: *Work, side: *Side, row: Row, kinds: Types) !void {
        const target = side == &self.target;
        const schema = side.source.schema();
        if (target) {
            self.plan.keep.set(row.slot);
            side.highest = @max(side.highest, row.id);
        } else {
            const a = self.plan.allocator;
            try self.plan.donor_index.put(a, row.id, @intCast(self.plan.mappings.items.len));
            try self.plan.mappings.append(a, .{ .donor = row.id, .target = 0 });
        }
        const bytes = side.source.record(row);
        try self.charge(bytes.len +| 32);
        var refs = Scanner.init(bytes);
        while (refs.nextChecked() catch return self.fail(side, .id_overflow, row.id, null, "Express reference")) |id| {
            self.spent +|= 32;
            if (target) side.highest = @max(side.highest, id);
            const referenced = side.source.byID(id) orelse
                return self.fail(side, .missing_reference, id, .{ .same = row.id }, "");
            side.inbound[referenced.slot].count +|= 1;
        }
        if (schema.isA(row.type_id, kinds.root)) {
            var guid_buf: [22]u8 = undefined;
            const raw_guid = guidOf(bytes, &guid_buf) orelse return self.fail(side, .invalid_global_id, row.id, null, "GlobalId");
            const guid = if (raw_guid.ptr == &guid_buf) try self.a.dupe(u8, raw_guid) else raw_guid;
            const entry = try side.guids.getOrPut(self.plan.allocator, guid);
            if (entry.found_existing) return self.fail(side, .duplicate_global_id, row.id, .{ .same = entry.value_ptr.* }, "GlobalId");
            entry.value_ptr.* = row.id;
        }
        try self.indexUnique(side, row);
        if (schema.isA(row.type_id, kinds.spatial)) try side.spatial.append(self.a, row);
        if (row.type_id == kinds.project) {
            if (side.project != null) return self.fail(side, .spatial_anchor_conflict, row.id, .{ .same = side.project.?.id }, "IfcProject");
            side.project = row;
        } else if (row.type_id == kinds.aggregate or row.type_id == kinds.containment) {
            try self.addRelation(side, row, if (row.type_id == kinds.aggregate) .aggregate else .containment);
        } else if (kinds.coordinate != null and schema.isA(row.type_id, kinds.coordinate.?)) {
            try side.coordinates.append(self.a, row);
        } else if (row.type_id == kinds.subcontext) {
            try side.subcontexts.append(self.a, row);
        } else if (row.type_id == kinds.person_and_organization) {
            if (readRef(attr(side.source, row, "TheOrganization") orelse "")) |id| {
                try self.noteOrganizationLink(side, id, .engages);
            } else |_| {}
        } else if (row.type_id == kinds.organization_relationship) {
            if (readRef(attr(side.source, row, "RelatingOrganization") orelse "")) |id| {
                try self.noteOrganizationLink(side, id, .relates);
            } else |_| {}
            const ids = refList(self.a, attr(side.source, row, "RelatedOrganizations") orelse "") catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => return,
            };
            defer self.a.free(ids);
            for (ids) |id| try self.noteOrganizationLink(side, id, .is_related_by);
        }
        try self.indexDedupRow(side, row, kinds);
    }

    fn noteBlocked(self: *Work, side: *Side, id: u64) !void {
        try side.blocked_dedup.put(self.a, id, {});
    }

    fn noteBlockedList(self: *Work, side: *Side, raw: ?[]const u8) !void {
        const text = raw orelse return;
        const ids = refList(self.a, text) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => return,
        };
        defer self.a.free(ids);
        for (ids) |id| try self.noteBlocked(side, id);
    }

    fn noteMemberOwners(self: *Work, side: *Side, raw: ?[]const u8) !void {
        const text = raw orelse return;
        const ids = refList(self.a, text) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => return,
        };
        defer self.a.free(ids);
        for (ids) |id| {
            const entry = try side.member_owners.getOrPut(self.a, id);
            if (!entry.found_existing) entry.value_ptr.* = 0;
            entry.value_ptr.* +|= 1;
        }
    }

    fn appendRowList(self: *Work, map: *std.AutoHashMapUnmanaged(u64, std.ArrayList(Row)), key: u64, row: Row) !void {
        const entry = try map.getOrPut(self.a, key);
        if (!entry.found_existing) entry.value_ptr.* = .empty;
        try entry.value_ptr.append(self.a, row);
    }

    fn noteTimeSeriesUnit(self: *Work, side: *Side, row: Row) !void {
        const has_unit = !isOmittedAttr(attr(side.source, row, "Unit") orelse "$");
        const raw_vals = attr(side.source, row, "Values") orelse return;
        const ids = refList(self.a, raw_vals) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => return,
        };
        defer self.a.free(ids);
        for (ids) |vid| {
            const gop = try side.timeseries_explicit_unit.getOrPut(self.a, vid);
            if (!gop.found_existing) {
                gop.value_ptr.* = has_unit;
            } else {
                gop.value_ptr.* = gop.value_ptr.* and has_unit;
            }
        }
    }

    fn noteTableUnits(self: *Work, side: *Side, row: Row, kinds: Types) !void {
        const source = side.source;
        const rows = refList(self.plan.allocator, attr(source, row, "Rows") orelse return) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => return,
        };
        defer self.plan.allocator.free(rows);
        // Missing or short Columns lists leave the corresponding cells implicit,
        // including when another owner does provide a unit.
        const columns = refList(self.plan.allocator, attr(source, row, "Columns") orelse "$") catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => &.{},
        };
        defer self.plan.allocator.free(columns);
        const explicit = try self.a.alloc(bool, columns.len);
        for (columns, explicit) |id, *flag| {
            flag.* = false;
            const column = source.byID(id) orelse continue;
            if (column.type_id != kinds.table_column) continue;
            _ = readRef(attr(source, column, "Unit") orelse "$") catch continue;
            flag.* = true;
        }
        for (rows) |id| {
            const entry = try side.table_units.getOrPut(self.a, id);
            var owner: TableUnits = .{ .columns = explicit };
            if (entry.found_existing) {
                const previous = try self.a.create(TableUnits);
                previous.* = entry.value_ptr.*;
                owner.next = previous;
            }
            entry.value_ptr.* = owner;
        }
    }

    fn indexDedupRow(self: *Work, side: *Side, row: Row, kinds: Types) !void {
        const schema = side.source.schema();
        if (kinds.isUnit(schema, row.type_id)) {
            try side.unit_rows.append(self.a, row);
            return;
        }
        if (kinds.texture_coordinate != null and schema.isA(row.type_id, kinds.texture_coordinate.?)) {
            if (attr(side.source, row, "Maps")) |raw_maps| {
                const ids = refList(self.a, raw_maps) catch |err| switch (err) {
                    error.OutOfMemory => return err,
                    else => return,
                };
                defer self.a.free(ids);
                // Face-bound maps retain their MappedTo when the texture is
                // rebound. Generators apply directly to the texture, so even
                // merging two equal textures would combine their generators.
                if (schema.attrIndex(row.type_id, "MappedTo") == null) {
                    for (ids) |tid| try self.noteBlocked(side, tid);
                } else {
                    for (ids) |tid| try side.mapped_textures.put(self.a, tid, {});
                }
            }
            return;
        }
        if (kinds.table_column != null and row.type_id == kinds.table) {
            try self.noteTableUnits(side, row, kinds);
            return;
        }
        if (row.type_id == kinds.prop_reference) {
            // IfcObjectReferenceSelect identifies a resource. Its forward
            // attributes cannot establish ownership or inverse associations.
            // Keep both the resource and any material reaching it distinct.
            const id = readRef(attr(side.source, row, "PropertyReference") orelse "") catch return;
            try self.noteBlocked(side, id);
            return;
        }
        if (row.type_id == kinds.property_dependency) {
            for ([_][]const u8{ "DependingProperty", "DependantProperty" }) |name| {
                const id = readRef(attr(side.source, row, name) orelse "") catch continue;
                try self.noteBlocked(side, id);
            }
            return;
        }
        if (kinds.presentation_layer != null and schema.isA(row.type_id, kinds.presentation_layer.?)) {
            try self.noteBlockedList(side, attr(side.source, row, "AssignedItems"));
            return;
        }
        if ((kinds.regular_time_series != null and row.type_id == kinds.regular_time_series.?) or
            (kinds.irregular_time_series != null and row.type_id == kinds.irregular_time_series.?))
        {
            try self.noteTimeSeriesUnit(side, row);
            return;
        }
        if (row.type_id == kinds.colour_rgb) {
            try side.colour_rows.append(self.a, row);
            return;
        }
        if (kinds.isStyleAtomDedup(schema, row.type_id)) {
            try side.style_atom_rows.append(self.a, row);
            return;
        }
        if (kinds.surface_style_textures != null and row.type_id == kinds.surface_style_textures.?) {
            try side.style_texture_rows.append(self.a, row);
            return;
        }
        if (kinds.surface_style != null and row.type_id == kinds.surface_style.?) {
            try side.style_rows.append(self.a, row);
            return;
        }
        if (kinds.presentation_style_assignment != null and row.type_id == kinds.presentation_style_assignment.?) {
            try side.style_assign_rows.append(self.a, row);
            return;
        }
        if (kinds.material != null and row.type_id == kinds.material.?) {
            try side.material_rows.append(self.a, row);
            return;
        }
        if (kinds.material_properties != null and schema.isA(row.type_id, kinds.material_properties.?)) {
            if (readRef(attr(side.source, row, "Material") orelse "")) |mat_id| {
                try self.appendRowList(&side.material_props, mat_id, row);
            } else |_| {}
            return;
        }
        if (kinds.material_rep != null and row.type_id == kinds.material_rep.?) {
            if (readRef(attr(side.source, row, "RepresentedMaterial") orelse "")) |mat_id| {
                try self.appendRowList(&side.material_reps, mat_id, row);
            } else |_| {}
            return;
        }
        if (kinds.material_layer_set != null and row.type_id == kinds.material_layer_set.?) {
            try side.material_set_rows.append(self.a, row);
            try self.noteMemberOwners(side, attr(side.source, row, "MaterialLayers"));
            return;
        }
        if (kinds.material_constituent_set != null and row.type_id == kinds.material_constituent_set.?) {
            try side.material_set_rows.append(self.a, row);
            try self.noteMemberOwners(side, attr(side.source, row, "MaterialConstituents"));
            return;
        }
        if (kinds.material_profile_set != null and row.type_id == kinds.material_profile_set.?) {
            try side.material_set_rows.append(self.a, row);
            try self.noteMemberOwners(side, attr(side.source, row, "MaterialProfiles"));
            return;
        }
        if (kinds.material_list != null and row.type_id == kinds.material_list.?) {
            try side.material_set_rows.append(self.a, row);
            return;
        }
        if ((kinds.material_layer_set_usage != null and schema.isA(row.type_id, kinds.material_layer_set_usage.?)) or
            (kinds.material_profile_set_usage != null and schema.isA(row.type_id, kinds.material_profile_set_usage.?)))
        {
            try side.material_usage_rows.append(self.a, row);
            return;
        }
        if (kinds.profile_properties != null and schema.isA(row.type_id, kinds.profile_properties.?)) {
            if (readRef(attr(side.source, row, "ProfileDefinition") orelse "")) |pid| {
                try self.noteBlocked(side, pid);
            } else |_| {}
            return;
        }
        if (kinds.material_classification_rel != null and row.type_id == kinds.material_classification_rel.?) {
            if (readRef(attr(side.source, row, "ClassifiedMaterial") orelse "")) |mid| {
                try self.noteBlocked(side, mid);
            } else |_| {}
            return;
        }
        if (kinds.material_rel != null and row.type_id == kinds.material_rel.?) {
            if (readRef(attr(side.source, row, "RelatingMaterial") orelse "")) |mid| {
                try self.noteBlocked(side, mid);
            } else |_| {}
            try self.noteBlockedList(side, attr(side.source, row, "RelatedMaterials"));
            return;
        }
        if ((kinds.external_ref_rel != null and schema.isA(row.type_id, kinds.external_ref_rel.?)) or
            (kinds.resource_approval_rel != null and schema.isA(row.type_id, kinds.resource_approval_rel.?)) or
            (kinds.resource_constraint_rel != null and schema.isA(row.type_id, kinds.resource_constraint_rel.?)))
        {
            try self.noteBlockedList(side, attr(side.source, row, "RelatedResourceObjects"));
            return;
        }
    }

    fn noteOrganizationLink(self: *Work, side: *Side, id: u64, link: OrganizationLink) !void {
        const found = try side.organization_links.getOrPut(self.a, id);
        if (!found.found_existing) found.value_ptr.* = 0;
        found.value_ptr.* |= @as(u32, 1) << @backingInt(link);
    }

    fn checkSpatial(self: *Work, side: *Side, row: Row) !void {
        try self.charge(16);
        const source = side.source;
        const schema = source.schema();
        var id = row.id;
        while (id != side.project.?.id) {
            const parent = side.parents.get(id) orelse
                return self.fail(side, .missing_required_inverse, id, null, "Decomposes");
            id = parent.owner;
            if (id != side.project.?.id and !isA(schema, source.byID(id).?, "IFCSPATIALSTRUCTUREELEMENT"))
                return self.fail(side, .spatial_unreachable, row.id, .{ .same = id }, "Decomposes");
        }
    }

    fn addRelation(self: *Work, side: *Side, row: Row, role: Role) !void {
        const source = side.source;
        const schema = source.schema();
        const owner_name = if (role == .aggregate) "RelatingObject" else "RelatingStructure";
        const members_name = if (role == .aggregate) "RelatedObjects" else "RelatedElements";
        const owner = readRef(attr(source, row, owner_name) orelse "") catch
            return self.fail(side, .invalid_endpoint, row.id, null, owner_name);
        const owner_row = source.byID(owner) orelse return self.fail(side, .missing_reference, owner, .{ .same = row.id }, owner_name);
        const owner_type = if (role == .aggregate) "IFCOBJECTDEFINITION" else if (schema == .ifc2x3) "IFCSPATIALSTRUCTUREELEMENT" else "IFCSPATIALELEMENT";
        if (!isA(schema, owner_row, owner_type)) return self.fail(side, .invalid_endpoint, owner, .{ .same = row.id }, owner_name);
        const members = refList(self.a, attr(source, row, members_name) orelse "") catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => return self.fail(side, .list_cardinality, row.id, null, members_name),
        };
        const relations = try side.relation_by_owner.getOrPut(self.a, .{ .owner = owner, .role = role });
        if (!relations.found_existing) relations.value_ptr.* = side.relations.items.len;
        const parents = if (role == .aggregate) &side.parents else &side.containers;
        const member_type = if (role == .aggregate) "IFCOBJECTDEFINITION" else "IFCPRODUCT";
        for (members) |member| {
            const member_row = source.byID(member) orelse return self.fail(side, .missing_reference, member, .{ .same = row.id }, members_name);
            if (!isA(schema, member_row, member_type) or isA(schema, member_row, "IFCPROJECT") or
                (role == .containment and isA(schema, member_row, "IFCSPATIALSTRUCTUREELEMENT")))
                return self.fail(side, .invalid_endpoint, member, .{ .same = row.id }, members_name);
            const parent = try parents.getOrPut(self.a, member);
            if (parent.found_existing) return self.fail(side, .inverse_cardinality, member, .{ .same = row.id }, members_name);
            parent.value_ptr.* = .{ .owner = owner, .relation = row.id };
        }
        try side.relations.append(self.a, .{
            .row = row,
            .role = role,
            .owner = owner,
            .members = members,
            .members_column = schema.attrIndex(row.type_id, members_name).?,
        });
    }

    fn anchor(self: *Work, row: Row, target: u64, kind: @FieldType(Mapping, "kind")) !void {
        const item = self.plan.mapping(row.id);
        if (item.kind != .remapped and item.target != target)
            return self.fail(&self.donor, .spatial_anchor_conflict, row.id, .{ .target = target }, "Ambiguous anchor");
        item.* = .{ .donor = row.id, .target = target, .kind = kind };
        self.target.inbound[self.target.source.byID(target).?.slot].anchored = true;
        self.donor.inbound[row.slot].anchored = true;
    }

    const UnitEntry = struct {
        id: u64,
        row: Row,
        key: []const u8,
        label: []const u8,
        is_standard: bool,
    };

    const ResolvedScale = struct {
        state: enum { resolved, contextual },
        scale: f64 = 1,
        // A scale-only unit (including a derived unit) can have a known
        // zero origin even when its scale has no bounded decimal form.
        decimal: ?DecimalTransform = null,
        /// 7 SI dimensional exponents (L, M, T, I, Θ, N, J) plus (rad, sr).
        dims: [9]i32 = @splat(0),

        fn zeroOrigin(self: ResolvedScale) bool {
            const value = self.decimal orelse return true;
            return value.exact.offset.coefficient == 0;
        }

        fn sameOrigin(left: ResolvedScale, right: ResolvedScale) bool {
            const lhs = left.decimal orelse return right.zeroOrigin();
            const rhs = right.decimal orelse return left.zeroOrigin();
            return lhs.sameOrigin(rhs);
        }
    };

    fn dupeRole(self: *Work, role: []const u8) ![]const u8 {
        return self.plan.metadata.allocator().dupe(u8, role);
    }

    fn upperAlloc(self: *Work, text: []const u8) ![]const u8 {
        const buf = try self.a.alloc(u8, text.len);
        for (text, buf) |c, *out| out.* = std.ascii.toUpper(c);
        return buf;
    }

    fn unitEntryOf(self: *Work, side: *Side, assignment_id: u64, uid: u64) !UnitEntry {
        const schema = side.source.schema();
        const row = side.source.byID(uid) orelse
            return self.fail(side, .incompatible_units, uid, .{ .same = assignment_id }, "UnitsInContext");
        if (isA(schema, row, "IFCMONETARYUNIT")) {
            return .{ .id = uid, .row = row, .key = "MONETARYUNIT", .label = "MONETARYUNIT", .is_standard = true };
        }
        const is_derived = isA(schema, row, "IFCDERIVEDUNIT");
        const is_named = isA(schema, row, "IFCNAMEDUNIT");
        if (!is_derived and !is_named) {
            return self.fail(side, .incompatible_units, uid, .{ .same = assignment_id }, "UnitsInContext");
        }
        const raw_ut = attr(side.source, row, "UnitType") orelse
            return self.fail(side, .incompatible_units, uid, .{ .same = assignment_id }, "UnitsInContext");
        const parsed_ut = lazy.scan(raw_ut) orelse
            return self.fail(side, .incompatible_units, uid, .{ .same = assignment_id }, "UnitsInContext");
        if (parsed_ut.kind != .enum_)
            return self.fail(side, .incompatible_units, uid, .{ .same = assignment_id }, "UnitsInContext");
        const label = try self.upperAlloc(parsed_ut.payload);
        if (std.mem.eql(u8, label, "USERDEFINED")) {
            const name_attr = if (is_derived) "UserDefinedType" else "Name";
            const prefix = if (is_derived) "DERIVED_USERDEFINED:" else "NAMED_USERDEFINED:";
            const key = blk: {
                if (attr(side.source, row, name_attr)) |raw_name| {
                    if (lazy.scan(raw_name)) |val| if (val.kind == .string) {
                        const decoded = try self.stepString(val);
                        break :blk try std.fmt.allocPrint(self.a, "{s}{s}", .{ prefix, decoded });
                    };
                }
                const digest = try self.anchorDigest(side, uid, .incompatible_units);
                break :blk try std.fmt.allocPrint(self.a, "{s}#{x}", .{ prefix, digest });
            };
            return .{ .id = uid, .row = row, .key = key, .label = label, .is_standard = false };
        }
        return .{ .id = uid, .row = row, .key = label, .label = label, .is_standard = true };
    }

    fn parseUnitList(self: *Work, side: *Side, assignment_row: Row, map: *std.StringHashMapUnmanaged(UnitEntry)) ![]const UnitEntry {
        if (!isA(side.source.schema(), assignment_row, "IFCUNITASSIGNMENT"))
            return self.fail(side, .incompatible_units, assignment_row.id, null, "UnitsInContext");
        const raw = attr(side.source, assignment_row, "Units") orelse
            return self.fail(side, .incompatible_units, assignment_row.id, null, "UnitsInContext");
        const ids = refList(self.a, raw) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => return self.fail(side, .incompatible_units, assignment_row.id, null, "UnitsInContext"),
        };
        if (ids.len == 0)
            return self.fail(side, .incompatible_units, assignment_row.id, null, "UnitsInContext");
        const entries = try self.a.alloc(UnitEntry, ids.len);
        for (ids, entries) |uid, *slot| {
            const entry = try self.unitEntryOf(side, assignment_row.id, uid);
            const gop = try map.getOrPut(self.a, entry.key);
            if (gop.found_existing)
                return self.fail(side, .incompatible_units, uid, .{ .same = gop.value_ptr.id }, try self.dupeRole(entry.label));
            gop.value_ptr.* = entry;
            slot.* = entry;
        }
        return entries;
    }

    fn resolveUnitScale(self: *Work, side: *Side, row: Row, depth: u32) anyerror!ResolvedScale {
        if (depth > 8) return .{ .state = .contextual };
        const source = side.source;
        const schema = source.schema();
        if (isA(schema, row, "IFCSIUNIT")) {
            const raw_name = attr(source, row, "Name") orelse return .{ .state = .contextual };
            const parsed_name = lazy.scan(raw_name) orelse return .{ .state = .contextual };
            if (parsed_name.kind != .enum_) return .{ .state = .contextual };
            const info = siUnitInfo(parsed_name.payload) orelse return .{ .state = .contextual };
            var prefix_scale: f64 = 1.0;
            if (attr(source, row, "Prefix")) |raw_prefix| if (lazy.scan(raw_prefix)) |p| switch (p.kind) {
                .enum_ => prefix_scale = siPrefixScale(p.text) orelse return .{ .state = .contextual },
                .omitted => {},
                else => return .{ .state = .contextual },
            };
            const scale = info.base_scale * std.math.pow(f64, prefix_scale, info.power);
            if (!std.math.isFinite(scale) or !(scale > 0)) return .{ .state = .contextual };
            return .{
                .state = .resolved,
                .scale = scale,
                .decimal = DecimalTransform.si(scale, info.offset),
                .dims = info.dims,
            };
        }
        if (isA(schema, row, "IFCCONVERSIONBASEDUNIT")) {
            const factor_id = readRef(attr(source, row, "ConversionFactor") orelse "") catch return .{ .state = .contextual };
            const measure = source.byID(factor_id) orelse return .{ .state = .contextual };
            if (!isA(schema, measure, "IFCMEASUREWITHUNIT")) return .{ .state = .contextual };
            const factor_val = numericValueOf(source, measure, 0) orelse return .{ .state = .contextual };
            const base_id = readRef(edit.attr(source.record(measure), 1) orelse "") catch return .{ .state = .contextual };
            const base_row = source.byID(base_id) orelse return .{ .state = .contextual };
            const inner = try self.resolveUnitScale(side, base_row, depth + 1);
            if (inner.state != .resolved) return .{ .state = .contextual };
            if (readRef(attr(source, row, "Dimensions") orelse "")) |dim_id| {
                const dim_row = source.byID(dim_id) orelse return .{ .state = .contextual };
                if (!isA(schema, dim_row, "IFCDIMENSIONALEXPONENTS")) return .{ .state = .contextual };
                const dim_bytes = source.record(dim_row);
                for (0..7) |i| {
                    const ev = lazy.scan(edit.attr(dim_bytes, @intCast(i)) orelse "") orelse return .{ .state = .contextual };
                    if (ev.kind != .integer or ev.integer != inner.dims[i]) return .{ .state = .contextual };
                }
            } else |_| {}
            const scale = factor_val.number * inner.scale;
            if (!std.math.isFinite(scale) or !(scale > 0)) return .{ .state = .contextual };
            var shift_text: ?[]const u8 = null;
            if (isA(schema, row, "IFCCONVERSIONBASEDUNITWITHOFFSET")) {
                const conversion = numericValueOf(source, row, 4) orelse return .{ .state = .contextual };
                shift_text = conversion.text;
            }
            const decimal = if (inner.decimal) |base| base.converted(factor_val.text, shift_text) else null;
            // A rounded intermediate can lose a shift even when the final
            // origin is small and nonzero. Never infer it from binary64.
            if (decimal == null and (shift_text != null or !inner.zeroOrigin())) return .{ .state = .contextual };
            return .{ .state = .resolved, .scale = scale, .decimal = decimal, .dims = inner.dims };
        }
        if (isA(schema, row, "IFCDERIVEDUNIT")) {
            const ids = refList(self.a, attr(source, row, "Elements") orelse "") catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => return .{ .state = .contextual },
            };
            defer self.a.free(ids);
            if (ids.len == 0) return .{ .state = .contextual };
            var scale: f64 = 1.0;
            var dims: [9]i32 = @splat(0);
            for (ids) |elem_id| {
                const elem = source.byID(elem_id) orelse return .{ .state = .contextual };
                const unit_id = readRef(edit.attr(source.record(elem), 0) orelse "") catch return .{ .state = .contextual };
                const exp_val = lazy.scan(edit.attr(source.record(elem), 1) orelse "") orelse return .{ .state = .contextual };
                if (exp_val.kind != .integer) return .{ .state = .contextual };
                const exp_i32 = std.math.cast(i32, exp_val.integer) orelse return .{ .state = .contextual };
                const unit_row = source.byID(unit_id) orelse return .{ .state = .contextual };
                const inner = try self.resolveUnitScale(side, unit_row, depth + 1);
                if (inner.state != .resolved or !inner.zeroOrigin()) return .{ .state = .contextual };
                for (0..dims.len) |i| {
                    const term = std.math.mul(i32, inner.dims[i], exp_i32) catch return .{ .state = .contextual };
                    dims[i] = std.math.add(i32, dims[i], term) catch return .{ .state = .contextual };
                }
                scale *= std.math.pow(f64, inner.scale, @floatFromInt(exp_val.integer));
            }
            if (!std.math.isFinite(scale) or !(scale > 0)) return .{ .state = .contextual };
            return .{ .state = .resolved, .scale = scale, .dims = dims };
        }
        return .{ .state = .contextual };
    }

    fn unitScalesCompatible(self: *Work, t_unit: UnitEntry, d_unit: UnitEntry) !bool {
        const left = try self.resolveUnitScale(&self.target, t_unit.row, 0);
        const right = try self.resolveUnitScale(&self.donor, d_unit.row, 0);
        if (left.state == .resolved and right.state == .resolved) {
            if (!std.mem.eql(i32, &left.dims, &right.dims)) return false;
            const tol = 1e-12 * @max(@abs(left.scale), @abs(right.scale));
            return @abs(left.scale - right.scale) <= tol and left.sameOrigin(right);
        }
        return false;
    }

    fn anchorProject(self: *Work) !void {
        const t = &self.target;
        const d = &self.donor;
        const target = t.project.?;
        const donor = d.project.?;
        try self.anchor(donor, target.id, .project);
        const tu = readRef(attr(t.source, target, "UnitsInContext") orelse "") catch
            return self.fail(t, .incompatible_units, target.id, null, "UnitsInContext");
        const du = readRef(attr(d.source, donor, "UnitsInContext") orelse "") catch
            return self.fail(d, .incompatible_units, donor.id, null, "UnitsInContext");
        const target_assignment = t.source.byID(tu) orelse
            return self.fail(t, .incompatible_units, tu, .{ .same = target.id }, "UnitsInContext");
        const donor_assignment = d.source.byID(du) orelse
            return self.fail(d, .incompatible_units, du, .{ .same = donor.id }, "UnitsInContext");
        var target_map: std.StringHashMapUnmanaged(UnitEntry) = .empty;
        var donor_map: std.StringHashMapUnmanaged(UnitEntry) = .empty;
        const target_units = try self.parseUnitList(t, target_assignment, &target_map);
        const donor_units = try self.parseUnitList(d, donor_assignment, &donor_map);
        // Only the two project assignments determine the union and which
        // implicit measures need checking. Explicit units are matched below.
        for (donor_units) |du_entry| {
            if (target_map.get(du_entry.key)) |tu_entry| {
                if (!try self.sameCanonical(t, tu_entry.id, d, du_entry.id) and
                    !try self.unitScalesCompatible(tu_entry, du_entry))
                {
                    return self.fail(d, .incompatible_units, du_entry.id, .{ .target = tu_entry.id }, try self.dupeRole(du_entry.label));
                }
            } else {
                try self.unit_additions.append(self.a, du_entry.id);
                if (du_entry.is_standard) try self.donor_only_units.put(self.a, du_entry.label, du_entry.id);
            }
        }
        for (target_units) |tu_entry| {
            try self.target_unit_ids.put(self.a, tu_entry.id, {});
            if (!donor_map.contains(tu_entry.key) and tu_entry.is_standard) {
                try self.target_only_units.put(self.a, tu_entry.label, tu_entry.id);
            }
        }
        self.target_unit_assignment = target_assignment;
        try self.anchor(donor_assignment, tu, .units);
    }

    fn matchUnit(self: *Work, side: *Side, row: Row) !void {
        try self.charge(64);
        // IfcUnit declarations are reusable values. Sharing a component
        // with an assignment, another derived unit or an explicit property
        // does not change its value. Check the entire graph for inverse
        // bindings before comparing exact subtypes, operands and SET members.
        // Both walks memoize dependencies independently of statement order.
        const info = try self.dedupHeight(side, row, null, max_dedup_height) orelse return;
        if (info.height == 0) return;
        const digest = self.canonical(side, row.id, 0) catch |err| switch (err) {
            error.InvalidAnchor => return,
            else => return err,
        };
        if (side == &self.target) {
            try self.indexEquivalent(row.id, digest);
        } else if (self.dedup_keys.get(digest)) |id| {
            try self.anchor(row, id, .units);
        }
    }

    fn checkMissingUnitMeasures(self: *Work, side: *Side, row: Row, kinds: Types, missing: *const std.StringHashMapUnmanaged(u64)) !void {
        const source = side.source;
        const schema = source.schema();
        if (row.type_id >= schema.entityCount()) return;
        if (kinds.isUnitDecl(schema, row.type_id)) return;
        const bytes = source.record(row);
        try self.charge(bytes.len +| 16);
        const is_donor = side == &self.donor;

        // IfcPhysicalSimpleQuantity subtypes carry raw numeric values whose
        // unit comes from IfcUnitAssignment when attribute 2 (Unit) is omitted.
        const qty_unit: ?[]const u8 = if (kinds.quantity_length != null and row.type_id == kinds.quantity_length.?)
            "LENGTHUNIT"
        else if (kinds.quantity_area != null and row.type_id == kinds.quantity_area.?)
            "AREAUNIT"
        else if (kinds.quantity_volume != null and row.type_id == kinds.quantity_volume.?)
            "VOLUMEUNIT"
        else if (kinds.quantity_weight != null and row.type_id == kinds.quantity_weight.?)
            "MASSUNIT"
        else if (kinds.quantity_time != null and row.type_id == kinds.quantity_time.?)
            "TIMEUNIT"
        else
            null;
        if (qty_unit) |unit_type| {
            if (missing.get(unit_type)) |other_id| {
                const unit_raw = edit.attr(bytes, 2) orelse "$";
                const val_raw = edit.attr(bytes, 3) orelse "$";
                if (isOmittedAttr(unit_raw) and !isOmittedAttr(val_raw)) {
                    return self.fail(side, .incompatible_units, row.id, if (is_donor) .{ .target = other_id } else .{ .donor = other_id }, try self.dupeRole(unit_type));
                }
            }
            return;
        }

        // Time-series value rows inherit an explicit Unit from every owning IfcTimeSeries.
        if ((kinds.time_series_value != null and row.type_id == kinds.time_series_value.?) or
            (kinds.irregular_time_series_value != null and row.type_id == kinds.irregular_time_series_value.?))
        {
            if (side.timeseries_explicit_unit.get(row.id) == true) return;
        }

        if (row.type_id == kinds.table_row) {
            if (side.table_units.getPtr(row.id)) |owners| {
                var cells = cold_host.parser_record_store.AttrIterator.init(attr(source, row, "RowCells") orelse "");
                var index: usize = 0;
                while (cells.next()) |cell| : (index += 1) {
                    if (!owners.explicitAt(index)) try self.checkTypedMeasures(side, row, cell, missing);
                }
                return;
            }
        }

        // Entities whose optional Unit attribute overrides project units.
        if ((kinds.prop_single != null and row.type_id == kinds.prop_single.?) or
            (kinds.prop_list != null and row.type_id == kinds.prop_list.?))
        {
            if (!isOmittedAttr(edit.attr(bytes, 3) orelse "$")) return;
        } else if (kinds.prop_bounded != null and row.type_id == kinds.prop_bounded.?) {
            if (!isOmittedAttr(edit.attr(bytes, 4) orelse "$")) return;
        } else if (kinds.prop_enum != null and row.type_id == kinds.prop_enum.?) {
            if (!isOmittedAttr(edit.attr(bytes, 2) orelse "$")) return;
        } else if (kinds.prop_enumerated != null and row.type_id == kinds.prop_enumerated.?) {
            if (readRef(edit.attr(bytes, 3) orelse "")) |enum_id| {
                if (source.byID(enum_id)) |enum_row| {
                    if (!isOmittedAttr(edit.attr(source.record(enum_row), 2) orelse "$")) return;
                }
            } else |_| {}
        }

        const table_defining_col = if (kinds.prop_table != null and row.type_id == kinds.prop_table.?)
            schema.attrIndex(row.type_id, "DefiningValues")
        else
            null;
        const table_defined_col = if (kinds.prop_table != null and row.type_id == kinds.prop_table.?)
            schema.attrIndex(row.type_id, "DefinedValues")
        else
            null;
        const table_skip_defining = table_defining_col != null and
            !isOmittedAttr(attr(source, row, "DefiningUnit") orelse "$");
        const table_skip_defined = table_defined_col != null and
            !isOmittedAttr(attr(source, row, "DefinedUnit") orelse "$");

        // Coordinate operations use TargetCRS.MapUnit when specified.
        var skip_map_coords = false;
        if (kinds.coordinate != null and schema.isA(row.type_id, kinds.coordinate.?)) {
            if (readRef(attr(source, row, "TargetCRS") orelse "")) |crs_id| {
                if (source.byID(crs_id)) |crs_row| {
                    if (attr(source, crs_row, "MapUnit")) |mu| {
                        if (!isOmittedAttr(mu)) skip_map_coords = true;
                    }
                }
            } else |_| {}
        }

        var attrs = cold_host.parser_record_store.AttrIterator.init(bytes);
        var col: u16 = 0;
        var buf: [64]u8 = undefined;
        while (attrs.next()) |raw| : (col += 1) {
            if (table_skip_defining and col == table_defining_col.?) continue;
            if (table_skip_defined and col == table_defined_col.?) continue;
            if (skip_map_coords and (col == 2 or col == 3 or col == 4)) continue;
            if (isOmittedOrEmptyAttr(raw)) continue;
            if (schema.attributeTypeNameAt(row.type_id, col)) |type_name| {
                const base = if (std.mem.lastIndexOfScalar(u8, type_name, ' ')) |sp| type_name[sp + 1 ..] else type_name;
                if (measureTypeToUnitType(&buf, base)) |unit_type| {
                    if (missing.get(unit_type)) |other_id| {
                        return self.fail(side, .incompatible_units, row.id, if (is_donor) .{ .target = other_id } else .{ .donor = other_id }, try self.dupeRole(unit_type));
                    }
                }
            }
            try self.checkTypedMeasures(side, row, raw, missing);
        }
    }

    fn checkTypedMeasures(self: *Work, side: *Side, row: Row, raw: []const u8, missing: *const std.StringHashMapUnmanaged(u64)) !void {
        var buf: [64]u8 = undefined;
        var tokens = Tokens.init(raw);
        while (tokens.next() catch null) |token| {
            if (token == .eof) break;
            if (token != .keyword) continue;
            const unit_type = measureTypeToUnitType(&buf, token.keyword) orelse continue;
            const other_id = missing.get(unit_type) orelse continue;
            return self.fail(side, .incompatible_units, row.id, if (side == &self.donor) .{ .target = other_id } else .{ .donor = other_id }, try self.dupeRole(unit_type));
        }
    }

    fn matchAnchor(self: *Work, side: *Side, id: u64, kind: AnchorKind) !void {
        try self.charge(128);
        const digest = try self.anchorDigest(side, id, .incompatible_context);
        if (side == &self.target) {
            const entry = try self.anchor_keys.getOrPut(self.plan.allocator, digest);
            if (entry.found_existing)
                return self.fail(side, .incompatible_context, id, .{ .same = entry.value_ptr.id }, "Ambiguous context");
            entry.value_ptr.* = .{ .id = id };
            self.unmatched_anchors += 1;
        } else {
            const found = self.anchor_keys.getPtr(digest) orelse
                return self.fail(side, .incompatible_context, id, null, @tagName(kind));
            if (found.matched) return self.fail(side, .incompatible_context, id, .{ .target = found.id }, "Ambiguous context");
            try self.anchor(side.source.byID(id).?, found.id, switch (kind) {
                .context => .context,
                .coordinate_operation => .coordinate_operation,
            });
            found.matched = true;
            self.unmatched_anchors -= 1;
        }
    }

    fn finishAnchors(self: *Work, kind: AnchorKind) !void {
        if (self.unmatched_anchors != 0) return self.fail(&self.donor, .incompatible_context, 0, null, @tagName(kind));
        self.anchor_keys.clearRetainingCapacity();
    }

    fn matchSubcontext(self: *Work, side: *Side, row: Row) !void {
        try self.charge(128);
        const parent = readRef(attr(side.source, row, "ParentContext") orelse "") catch
            return self.fail(side, .incompatible_context, row.id, null, "ParentContext");
        const target = side == &self.target;
        const parent_id = if (target) parent else blk: {
            const mapped = self.plan.mapping(parent);
            if (mapped.kind != .context) return;
            break :blk mapped.target;
        };
        var hash: Hash = .init(.{});
        hash.update(std.mem.asBytes(&parent_id));
        hash.update(&(try self.anchorDigest(side, row.id, .incompatible_context)));
        const key = hash.finalResult();
        if (target) {
            const entry = try self.anchor_keys.getOrPut(self.plan.allocator, key);
            if (!entry.found_existing) entry.value_ptr.* = .{ .id = row.id };
        } else if (self.anchor_keys.get(key)) |peer| {
            try self.anchor(row, peer.id, .subcontext);
        }
    }

    fn anchorDigest(self: *Work, side: *Side, id: u64, kind: @FieldType(transform.Conflict, "kind")) !Digest {
        return self.canonical(side, id, 0) catch |err| switch (err) {
            error.InvalidAnchor => return self.fail(side, kind, id, null, "Anchor evidence"),
            else => return err,
        };
    }

    fn canonical(self: *Work, side: *Side, id: u64, depth: u32) anyerror!Digest {
        try self.poll();
        if (side.canonical.get(id)) |seen| return seen;
        if (depth >= 128 or side.paths.contains(id)) return error.InvalidAnchor;
        const row = side.source.byID(id) orelse return error.InvalidAnchor;
        const bytes = side.source.record(row);
        if (self.metadata_digest_end) |end| {
            if (self.spent +| bytes.len +| 128 > end) return error.MetadataLimit;
        }
        try self.charge(bytes.len +| 128);
        try side.paths.put(self.a, id, {});
        defer _ = side.paths.remove(id);
        const schema = side.source.schema();
        var hash: Hash = .init(.{});
        hash.update(std.mem.asBytes(&row.type_id));
        var attrs = cold_host.parser_record_store.AttrIterator.init(bytes);
        var column: u16 = 0;
        while (attrs.next()) |raw| : (column += 1) {
            if (schema.attributeAggregateAt(row.type_id, column) == .set) {
                const ids = refList(self.a, raw) catch |err| switch (err) {
                    error.OutOfMemory => return err,
                    else => {
                        try self.hashTokens(side, &hash, raw, depth);
                        hash.update(&.{0xff});
                        continue;
                    },
                };
                const hashes = try self.a.alloc(Digest, ids.len);
                for (ids, hashes) |child, *digest| digest.* = try self.canonical(side, child, depth + 1);
                wasm_sort.sortUnstable(Digest, hashes, {}, struct {
                    fn less(_: void, a: Digest, b: Digest) bool {
                        return std.mem.order(u8, &a, &b) == .lt;
                    }
                }.less);
                hash.update(std.mem.sliceAsBytes(hashes));
            } else try self.hashTokens(side, &hash, raw, depth);
            hash.update(&.{0xff});
        }
        const digest = hash.finalResult();
        try side.canonical.put(self.a, id, digest);
        return digest;
    }

    fn hashTokens(self: *Work, side: *Side, hash: *Hash, raw: []const u8, depth: u32) !void {
        var tokens = Tokens.init(raw);
        while (true) {
            const token = tokens.next() catch return error.InvalidAnchor;
            if (token == .eof) break;
            switch (token) {
                .integer, .real => |text| try hashNumber(hash, text, self.a),
                .ref_ => |digits| {
                    hash.update(&.{0xfd});
                    const id = parseID(digits) catch return error.InvalidAnchor;
                    hash.update(&(try self.canonical(side, id, depth + 1)));
                },
                .keyword, .enum_ => |text| {
                    hash.update(&.{@backingInt(token)});
                    for (text) |byte| hash.update(&.{std.ascii.toUpper(byte)});
                    hash.update(&.{0});
                },
                .string => |text| {
                    const payload = text[1 .. text.len - 1];
                    if (step_string.needsDecoding(payload)) {
                        const decoded = try unescapeString(self.a, text);
                        defer self.a.free(decoded);
                        hashLiteral(hash, @backingInt(token), decoded);
                    } else hashLiteral(hash, @backingInt(token), payload);
                },
                .binary => |text| {
                    // Input ingestion validates the unused-bit count and
                    // padding. This non-strict scan only folds hex case.
                    hash.update(&.{@backingInt(token)});
                    hash.update(std.mem.asBytes(&text.len));
                    for (text) |byte| hash.update(&.{std.ascii.toUpper(byte)});
                },
                // An omitted value ($) and a derived value (*) are distinct.
                else => hash.update(&.{@backingInt(token)}),
            }
        }
    }

    fn hashLiteral(hash: *Hash, tag: u8, text: []const u8) void {
        hash.update(&.{tag});
        hash.update(std.mem.asBytes(&text.len));
        hash.update(text);
    }

    fn indexMetadataPair(self: *Work, pair: MetadataWalk.Pair, mapping: u64) !void {
        for (&self.metadata_peers, [_]u64{ pair.target, pair.donor }, [_]u64{ pair.donor, pair.target }) |*peers, key, peer| {
            const entry = try peers.getOrPut(self.plan.allocator, key);
            if (!entry.found_existing) entry.value_ptr.* = .{};
            if (entry.value_ptr.first) |first| {
                if (first.id != peer) entry.value_ptr.differs = true;
                if (first.mapping != mapping) entry.value_ptr.shared = true;
            } else {
                entry.value_ptr.first = .{ .id = peer, .mapping = mapping };
            }
        }
    }

    fn markUnresolved(self: *Work, side: InputSide, id: u64) !void {
        const peers = &self.metadata_peers[@backingInt(side)];
        const entry = try peers.getOrPut(self.plan.allocator, id);
        if (!entry.found_existing) entry.value_ptr.* = .{};
        if (entry.value_ptr.unresolved) return;
        entry.value_ptr.unresolved = true;
        try self.metadata_unresolved.append(self.plan.allocator, .{ .side = side, .id = id });
    }

    fn markUnresolvedRefs(self: *Work, side: InputSide, scanner: Scanner) !void {
        var refs = scanner;
        while (refs.next()) |id| try self.markUnresolved(side, id);
    }

    fn recordRetainedReference(self: *Work, id: u64, holder: u64) void {
        if (self.metadata_peers[1].getPtr(id)) |peer| {
            if (peer.retained_holder == null) peer.retained_holder = holder;
        }
    }

    fn describeMapping(self: *Work, map: *Mapping, mode: MetadataWalk.Mode) !void {
        const t = &self.target;
        const d = &self.donor;
        var storage: [512]u8 = undefined;
        var walk: MetadataWalk = .{ .path = .fixed(&storage), .mode = mode, .mapping = map.donor };
        self.metadata_seen.clearRetainingCapacity();
        const left = t.source.byID(map.target);
        const right = d.source.byID(map.donor);
        if (left != null and right != null) {
            try walk.row(self, left.?, right.?, 0);
        } else {
            try walk.cut(self);
        }
        if (mode == .index) {
            if (walk.truncated) {
                map.metadata_fields_truncated = true;
                // Even a fully visited pair may have an unknown peer in a
                // skipped part of this walk. Propagate that uncertainty to
                // other walks which touched either instance.
                var visited = self.metadata_seen.keyIterator();
                while (visited.next()) |pair| {
                    self.metadata_peers[0].getPtr(pair.target).?.incomplete_walk = true;
                    self.metadata_peers[1].getPtr(pair.donor).?.incomplete_walk = true;
                }
            }
            return;
        }
        if (map.kind == .unique and right != null and left != null and right.?.type_id == d.source.schema().entityIndex("IFCAPPLICATION")) {
            if (developer(t.source, left.?)) |target_dev| if (developer(d.source, right.?)) |donor_dev| {
                const target_links = t.organization_links.get(target_dev.id) orelse 0;
                const donor_links = d.organization_links.get(donor_dev.id) orelse 0;
                // Retained donor references still point to the donor's own
                // developer, even when its application is rebound.
                if (self.plan.mapping(donor_dev.id).kind == .remapped)
                    try walk.add(self, "ApplicationDeveloper");
                for (std.meta.tags(OrganizationLink)) |link| {
                    if (((target_links | donor_links) & (@as(u32, 1) << @backingInt(link))) != 0)
                        try walk.add(self, link.field());
                }
            };
        }
        map.metadata_fields = walk.fields.items;
        map.metadata_fields_truncated = map.metadata_fields_truncated or walk.truncated;
        map.metadata_differs = walk.fields.items.len != 0 or map.metadata_fields_truncated;
    }

    fn spaceOrZone(schema: Schema, row: Row) bool {
        return row.type_id == schema.entityIndex("IFCSPACE") or row.type_id == schema.entityIndex("IFCSPATIALZONE");
    }

    fn spatialAnchor(self: *Work, row: Row) bool {
        const schema = self.donor.source.schema();
        return row.type_id == schema.entityIndex("IFCSITE") or row.type_id == schema.entityIndex("IFCBUILDING") or
            row.type_id == schema.entityIndex("IFCBUILDINGSTOREY") or
            (self.plan.policy.merge.join_spaces_and_zones and spaceOrZone(schema, row));
    }

    fn representation(self: *Work, side: *Side, row: Row) !?Row {
        return placementRef(side.source, row, "Representation", "IFCPRODUCTREPRESENTATION") catch
            return self.fail(side, .spatial_anchor_conflict, row.id, null, "Representation");
    }

    // A donor stub may omit its shape. Absorbing a distinct donor shape
    // would orphan it, even when the two placements agree.
    fn checkSpaceShape(self: *Work, row: Row, peer: Row) !void {
        const target = try self.representation(&self.target, peer);
        const donor = try self.representation(&self.donor, row) orelse return;
        if (target) |shape| {
            const a = try self.anchorDigest(&self.target, shape.id, .spatial_anchor_conflict);
            const b = try self.anchorDigest(&self.donor, donor.id, .spatial_anchor_conflict);
            if (std.mem.eql(u8, &a, &b)) return;
        }
        return self.fail(&self.donor, .spatial_anchor_conflict, row.id, .{ .target = peer.id }, "Representation");
    }

    fn spatial(self: *Work, row: Row, depth: u32) anyerror!void {
        const t = &self.target;
        const d = &self.donor;
        if (self.joined.contains(row.id)) return;
        const schema = d.source.schema();
        var guid_buf: [22]u8 = undefined;
        const guid = guidOf(d.source.record(row), &guid_buf).?;
        const peer = t.source.byID(t.guids.get(guid) orelse return).?;
        if (row.type_id != peer.type_id or depth >= 128 or self.visiting.contains(row.id))
            return self.fail(d, .spatial_anchor_conflict, row.id, .{ .target = peer.id }, "Spatial anchor identity");
        try self.visiting.put(self.a, row.id, {});
        defer _ = self.visiting.remove(row.id);
        const dp = d.parents.get(row.id) orelse return self.fail(d, .spatial_anchor_conflict, row.id, .{ .target = peer.id }, "Decomposes");
        const tp = t.parents.get(peer.id) orelse return self.fail(t, .spatial_anchor_conflict, peer.id, .{ .donor = row.id }, "Decomposes");
        const donor_parent = d.source.byID(dp.owner).?;
        if (self.spatialAnchor(donor_parent)) try self.spatial(donor_parent, depth + 1);
        if (self.plan.mapping(dp.owner).target != tp.owner)
            return self.fail(d, .spatial_anchor_conflict, row.id, .{ .target = peer.id }, "Decomposes");
        if (spaceOrZone(schema, row)) {
            // Zones need not decompose a spatial structure. Only join those
            // with one unambiguous aggregation path to a matched parent.
            if (d.containers.get(row.id)) |p| return self.fail(d, .spatial_anchor_conflict, row.id, .{ .same = p.relation }, "ContainedInStructure");
            if (t.containers.get(peer.id)) |p| return self.fail(t, .spatial_anchor_conflict, peer.id, .{ .same = p.relation }, "ContainedInStructure");
            try self.checkSpaceShape(row, peer);
        }
        const dr = attr(d.source, row, "ObjectPlacement") orelse "";
        const tr = attr(t.source, peer, "ObjectPlacement") orelse "";
        const dl = lazy.scan(dr) orelse return self.fail(d, .spatial_anchor_conflict, row.id, .{ .target = peer.id }, "ObjectPlacement");
        const tl = lazy.scan(tr) orelse return self.fail(t, .spatial_anchor_conflict, peer.id, .{ .donor = row.id }, "ObjectPlacement");
        if (dl.kind == .ref and tl.kind == .ref) {
            const did = try readRef(dr);
            const tid = try readRef(tr);
            const placement = d.source.byID(did).?;
            const a = self.composed(t, tid, 0) catch |err| switch (err) {
                error.InvalidAnchor => return self.fail(t, .spatial_anchor_conflict, peer.id, .{ .same = tid }, "ObjectPlacement"),
                else => return err,
            };
            const b = self.composed(d, did, 0) catch |err| switch (err) {
                error.InvalidAnchor => return self.fail(d, .spatial_anchor_conflict, row.id, .{ .same = did }, "ObjectPlacement"),
                else => return err,
            };
            const delta = placement_math.delta(a, 1, b, 1);
            if (!(delta.translation <= 1e-9 and delta.basis <= 1e-12))
                return self.fail(d, .spatial_anchor_conflict, row.id, .{ .target = peer.id }, "ObjectPlacement");
            try self.anchor(placement, tid, .placement);
        } else if (!std.mem.eql(u8, std.mem.trim(u8, dr, " \r\n\t"), "$") or !std.mem.eql(u8, std.mem.trim(u8, tr, " \r\n\t"), "$")) {
            return self.fail(d, .spatial_anchor_conflict, row.id, .{ .target = peer.id }, "ObjectPlacement");
        }
        try self.anchor(row, peer.id, .spatial);
        try self.joined.put(self.a, row.id, {});
    }

    fn composed(self: *Work, side: *const Side, id: u64, depth: u32) anyerror!placement_math.Transform {
        try self.charge(16);
        const source = side.source;
        const schema = source.schema();
        const local = source.byID(id) orelse return error.InvalidAnchor;
        if (depth >= 128 or !isA(schema, local, "IFCLOCALPLACEMENT")) return error.InvalidAnchor;
        const relative = try placementRef(source, local, "RelativePlacement", null) orelse return error.InvalidAnchor;
        const three = isA(schema, relative, "IFCAXIS2PLACEMENT3D");
        if (!three and !isA(schema, relative, "IFCAXIS2PLACEMENT2D")) return error.InvalidAnchor;
        const point = try placementRef(source, relative, "Location", "IFCCARTESIANPOINT") orelse return error.InvalidAnchor;
        const origin = placementVector(source, point) orelse return error.InvalidAnchor;
        const axis = if (three) try placementRef(source, relative, "Axis", "IFCDIRECTION") else null;
        const direction = try placementRef(source, relative, "RefDirection", "IFCDIRECTION");
        const z = if (axis) |r| placementVector(source, r) orelse return error.InvalidAnchor else .{ 0, 0, 1 };
        const x = if (direction) |r| placementVector(source, r) orelse return error.InvalidAnchor else .{ 1, 0, 0 };
        const matrix = placement_math.axisTransform(origin, z, x) orelse return error.InvalidAnchor;
        const parent = try placementRef(source, local, "PlacementRelTo", "IFCLOCALPLACEMENT") orelse return matrix;
        return (try self.composed(side, parent.id, depth + 1)).compose(matrix);
    }

    fn combineRelation(self: *Work, relation: Relation) !void {
        const d = &self.donor;
        const t = &self.target;
        try self.charge(relation.members.len *| 32 +| 16);
        const owner = self.plan.mapping(relation.owner).target;
        const mapped = self.plan.mapping(relation.row.id);
        const kept = mapped.kind == .relationship;
        const target_slot = if (kept) t.source.byID(mapped.target).?.slot else null;
        const peers = if (relation.role == .aggregate) &t.parents else &t.containers;
        for (relation.members) |member| {
            const id = self.plan.mapping(member).target;
            if (peers.get(id)) |previous| {
                if (previous.owner != owner or !kept)
                    return self.fail(d, .spatial_anchor_conflict, member, .{ .same = relation.row.id }, @tagName(relation.role));
            } else if (target_slot) |slot| {
                const entry = try self.relation_additions.getOrPut(self.a, slot);
                if (!entry.found_existing) entry.value_ptr.* = .empty;
                try entry.value_ptr.append(self.a, id);
                self.recordRetainedReference(member, relation.row.id);
            }
        }
    }

    fn matchRelation(self: *Work, relation: Relation) !void {
        try self.charge(relation.members.len *| 16 +| 16);
        const owner = self.plan.mapping(relation.owner);
        if (owner.kind == .remapped) return;
        const t = &self.target;
        const key: RelationKey = .{ .owner = owner.target, .role = relation.role };
        const first = t.relation_by_owner.get(key) orelse return;
        const peers = if (relation.role == .aggregate) &t.parents else &t.containers;
        var selected: ?u64 = null;
        for (relation.members) |member| {
            const id = self.plan.mapping(member).reboundTarget() orelse continue;
            const prior = peers.get(id) orelse continue;
            if (prior.owner != owner.target or (selected != null and selected.? != prior.relation))
                return self.fail(&self.donor, .spatial_anchor_conflict, member, .{ .same = relation.row.id }, @tagName(relation.role));
            selected = prior.relation;
        }
        try self.anchor(relation.row, selected orelse t.relations.items[first].row.id, .relationship);
    }

    const Prune = enum { candidate, retain };

    fn pruneMark(self: *Work, id: u64, mode: Prune) !void {
        const index = self.plan.donor_index.get(id).?;
        if (self.plan.mappings.items[index].kind != .remapped) return;
        const candidate = self.prune_candidates.isSet(index);
        switch (mode) {
            .candidate => if (candidate) return else self.prune_candidates.set(index),
            .retain => if (!candidate) return else self.prune_candidates.unset(index),
        }
        try self.prune_queue.append(self.plan.allocator, index);
    }

    // Only consider descendants of absorbed rows. A surviving donor row or
    // a membership carried in a target patch can protect those descendants.
    fn pruneRefs(self: *Work, id: u64, mode: Prune) !void {
        const d = self.donor.source;
        const bytes = d.record(d.byID(id).?);
        try self.charge(bytes.len);
        var refs = Scanner.init(bytes);
        while (refs.next()) |ref| try self.pruneMark(ref, mode);
    }

    fn appendMembers(self: *Work, relation: Relation, extra: []const u64) !void {
        return self.appendListRefs(relation.row, relation.members_column, extra);
    }

    fn appendListRefs(self: *Work, row: Row, column: u16, extra: []const u64) !void {
        const raw = self.target.source.record(row);
        const members = edit.attr(raw, column).?;
        var tokens = Tokens.init(members);
        const close = while (true) {
            switch (try tokens.next()) {
                .r_paren => break tokens.position() - 1,
                .eof => return error.InvalidAnchor,
                else => {},
            }
        };
        const split = @intFromPtr(members.ptr) - @intFromPtr(raw.ptr) + close;
        var output: std.Io.Writer.Allocating = .init(self.plan.allocator);
        defer output.deinit();
        const out = &output.writer;
        out.writeAll(raw[0..split]) catch return error.OutOfMemory;
        for (extra) |id| out.print(",#{d}", .{id}) catch return error.OutOfMemory;
        out.writeAll(raw[split..]) catch return error.OutOfMemory;
        const bytes = try output.toOwnedSlice();
        errdefer self.plan.allocator.free(bytes);
        try self.plan.patches.put(self.plan.allocator, row.slot, bytes);
    }

    fn finishDonorRow(self: *Work, request: Request, row: Row, root: u16) !void {
        const d = &self.donor;
        const t = &self.target;
        try self.charge(16);
        const map = self.plan.mapping(row.id);
        const is_opaque = row.type_id >= d.source.schema().entityCount();
        if (is_opaque and (map.kind != .remapped or map.target != row.id)) return error.OpaqueEntityNotEditable;
        if (map.kind != .remapped) return;
        try self.checkReboundUnique(row);
        self.plan.summary.output_rows += 1;
        if (!is_opaque) self.plan.summary.rewritten_rows += 1;
        const bytes = d.source.record(row);
        try self.charge(bytes.len);
        var refs = Scanner.init(bytes);
        while (refs.next()) |id| {
            self.recordRetainedReference(id, row.id);
            const reference = self.plan.mapping(id);
            if (is_opaque and reference.target != id) return error.OpaqueEntityNotEditable;
            const kind = reference.kind;
            if (kind == .pruned) return error.TransformIncomplete;
            if (kind == .relationship)
                return self.fail(d, .unsupported_edge, id, .{ .same = row.id }, "Absorbed relationship");
            if (kind == .project and (d.parents.get(row.id) != null or row.type_id != d.source.schema().entityIndex("IFCRELAGGREGATES")))
                return self.fail(d, .unsupported_edge, id, .{ .same = row.id }, "IfcProject");
        }
        if (!d.source.schema().isA(row.type_id, root)) return;
        var guid_buf: [22]u8 = undefined;
        const old = guidOf(bytes, &guid_buf).?;
        if (t.guids.contains(old)) {
            if (!request.regenerate_donor_conflicts or self.spatialAnchor(row))
                return self.fail(d, .duplicate_global_id, row.id, .{ .target = t.guids.get(old).? }, "GlobalId");
            const seed = request.entropy orelse return self.fail(d, .missing_entropy, row.id, null, "GlobalId");
            var attempt: u32 = 0;
            while (attempt < 1024) : (attempt += 1) {
                const new = mint(seed, row.id, attempt);
                if (t.guids.contains(&new) or d.guids.contains(&new) or self.minted.contains(&new)) continue;
                try self.minted.put(self.a, try self.a.dupe(u8, &new), {});
                try self.plan.new_guids.put(self.plan.allocator, row.id, new);
                try self.plan.guid_changes.append(self.plan.allocator, .{ .donor = row.id, .old = old[0..22].*, .new = new });
                break;
            } else return self.fail(d, .duplicate_global_id, row.id, null, "GlobalId");
        }
    }

    fn uniqueKey(self: *Work, source: Source, row: Row, ordinal: u5) !?validator.UniqueKey {
        const schema = source.schema();
        const table = schema.validationTable();
        const rule = table.unique_rules[ordinal];
        if (!rule.supported or rule.owner == schema.entityIndex("IFCROOT")) return null;
        var key: validator.UniqueKey = .{ .rule = ordinal, .count = rule.count, .parts = undefined };
        for (rule.attributes[0..rule.count], 0..) |column, i| {
            const value = lazy.scan(edit.attr(source.record(row), column) orelse "") orelse return null;
            const node = table.node(schema.validationTypeAt(rule.owner, column));
            key.parts[i] = if (node.kind == .string and value.kind == .string)
                .{ .string = try self.stepString(value) }
            else if (node.kind == .entity and value.kind == .ref)
                .{ .ref_ = value.ref }
            else
                return null;
        }
        return key;
    }

    fn stepString(self: *Work, value: lazy.Value) ![]const u8 {
        if (!step_string.needsDecoding(value.payload)) return value.payload;
        return unescapeString(self.a, value.text);
    }

    fn uniqueConflict(self: *Work, side: *Side, row: Row, holder: u64, holder_side: InputSide, rule: u8) error{TransformConflict} {
        const table = side.source.schema().validationTable();
        return self.fail(side, .duplicate_unique, row.id, switch (holder_side) {
            .target => .{ .target = holder },
            .donor => .{ .donor = holder },
        }, table.uniqueName(table.unique_rules[rule]));
    }

    fn indexUnique(self: *Work, side: *Side, row: Row) !void {
        var mask = side.source.schema().validationTable().uniqueMask(row.type_id);
        var indexed = false;
        while (mask != 0) : (mask &= mask - 1) {
            const key = (try self.uniqueKey(side.source, row, @intCast(@ctz(mask)))) orelse continue;
            const entry = try side.unique.getOrPut(self.a, key);
            if (entry.found_existing)
                return self.uniqueConflict(side, row, entry.value_ptr.*, if (side == &self.target) .target else .donor, key.rule);
            entry.value_ptr.* = row.id;
            indexed = true;
        }
        if (indexed and side == &self.donor) try side.unique_rows.append(self.a, row);
    }

    fn joinUnique(self: *Work, row: Row) !void {
        try self.charge(128);
        const d = &self.donor;
        var mask = d.source.schema().validationTable().uniqueMask(row.type_id);
        var peer: ?u64 = null;
        var matched_rule: u8 = 0;
        keys: while (mask != 0) : (mask &= mask - 1) {
            var key = (try self.uniqueKey(d.source, row, @intCast(@ctz(mask)))) orelse continue;
            for (key.parts[0..key.count]) |*part| if (part.* == .ref_) {
                part.ref_ = self.plan.mapping(part.ref_).reboundTarget() orelse continue :keys;
            };
            const id = self.target.unique.get(key) orelse continue;
            if (peer != null and peer.? != id) return self.uniqueConflict(d, row, id, .target, key.rule);
            if (peer == null) matched_rule = key.rule;
            peer = id;
        }
        if (peer) |id| {
            const target = self.target.source.byID(id).?;
            if (!try self.compatibleUnique(target, row))
                return self.uniqueConflict(d, row, id, .target, matched_rule);
            try self.anchor(row, id, .unique);
        }
    }

    fn compatibleUnique(self: *Work, left: Row, right: Row) !bool {
        if (left.type_id != right.type_id) return false;
        const t = &self.target;
        const d = &self.donor;
        const schema = t.source.schema();
        const application = left.type_id == schema.entityIndex("IFCAPPLICATION");
        // A UNIQUE name cannot justify rebinding an explicitly classified
        // unit. Keep the ordinary duplicate_unique diagnostic in that case.
        if (!application) return left.type_id == schema.entityIndex("IFCPROPERTYENUMERATION") and
            try self.sameDedup(left, right);
        if (try self.sameCanonical(t, left.id, d, right.id)) return true;
        for ([_][]const u8{ "ApplicationIdentifier", "Version", "ApplicationFullName" }) |name| {
            const a = lazy.scan(attr(t.source, left, name) orelse "") orelse return false;
            const b = lazy.scan(attr(d.source, right, name) orelse "") orelse return false;
            if (a.kind != .string or b.kind != .string) return false;
            const lhs = try self.stepString(a);
            const rhs = try self.stepString(b);
            if (std.mem.eql(u8, lhs, rhs)) continue;
            if (!std.mem.eql(u8, name, "ApplicationFullName") or
                !std.mem.eql(u8, englishProductName(lhs), englishProductName(rhs))) return false;
        }
        const a = developer(t.source, left) orelse return false;
        const b = developer(d.source, right) orelse return false;
        return try self.sameCanonical(t, a.id, d, b.id) or
            (nameOnlyOrganization(t.source, a) and nameOnlyOrganization(d.source, b));
    }

    fn sameCanonical(self: *Work, t: *Side, left: u64, d: *Side, right: u64) !bool {
        const a = self.canonical(t, left, 0) catch |err| switch (err) {
            error.InvalidAnchor => return false,
            else => return err,
        };
        const b = self.canonical(d, right, 0) catch |err| switch (err) {
            error.InvalidAnchor => return false,
            else => return err,
        };
        return std.mem.eql(u8, &a, &b);
    }

    fn checkReboundUnique(self: *Work, row: Row) !void {
        const d = &self.donor;
        var mask = d.source.schema().validationTable().uniqueMask(row.type_id);
        while (mask != 0) : (mask &= mask - 1) {
            var key = (try self.uniqueKey(d.source, row, @intCast(@ctz(mask)))) orelse continue;
            var references = false;
            for (key.parts[0..key.count]) |*part| if (part.* == .ref_) {
                references = true;
                part.ref_ = self.plan.mapping(part.ref_).target;
            };
            if (!references) continue;
            if (self.target.unique.get(key)) |holder| return self.uniqueConflict(d, row, holder, .target, key.rule);
            const entry = try self.rebound_unique.getOrPut(self.a, key);
            if (entry.found_existing) return self.uniqueConflict(d, row, entry.value_ptr.*, .donor, key.rule);
            entry.value_ptr.* = row.id;
        }
    }

    fn canonicalIgnoringAttr(self: *Work, side: *Side, row: Row, ignore_col: ?u16) !?Digest {
        const bytes = side.source.record(row);
        try self.charge(bytes.len +| 64);
        const schema = side.source.schema();
        var hash: Hash = .init(.{});
        hash.update(std.mem.asBytes(&row.type_id));
        var attrs = cold_host.parser_record_store.AttrIterator.init(bytes);
        var column: u16 = 0;
        while (attrs.next()) |raw| : (column += 1) {
            if (ignore_col != null and column == ignore_col.?) {
                hash.update(&.{ 0xfb, 0xff });
                continue;
            }
            if (schema.attributeAggregateAt(row.type_id, column) == .set) {
                const ids = refList(self.a, raw) catch |err| switch (err) {
                    error.OutOfMemory => return err,
                    else => {
                        self.hashTokens(side, &hash, raw, 0) catch |herr| switch (herr) {
                            error.InvalidAnchor => return null,
                            else => return herr,
                        };
                        hash.update(&.{0xff});
                        continue;
                    },
                };
                defer self.a.free(ids);
                const hashes = try self.a.alloc(Digest, ids.len);
                defer self.a.free(hashes);
                for (ids, hashes) |child, *digest| {
                    digest.* = self.canonical(side, child, 1) catch |cerr| switch (cerr) {
                        error.InvalidAnchor => return null,
                        else => return cerr,
                    };
                }
                wasm_sort.sortUnstable(Digest, hashes, {}, struct {
                    fn less(_: void, a: Digest, b: Digest) bool {
                        return std.mem.order(u8, &a, &b) == .lt;
                    }
                }.less);
                hash.update(std.mem.sliceAsBytes(hashes));
            } else {
                self.hashTokens(side, &hash, raw, 0) catch |herr| switch (herr) {
                    error.InvalidAnchor => return null,
                    else => return herr,
                };
            }
            hash.update(&.{0xff});
        }
        return hash.finalResult();
    }

    const max_dedup_height = 32;
    const blocked: DedupInfo = .{ .height = 0 };

    fn dedupHeight(self: *Work, side: *Side, row: Row, ignore_col: ?u16, remaining: u8) anyerror!?DedupInfo {
        if (side.blocked_dedup.contains(row.id)) return blocked;
        if (remaining == 0 or side.paths.contains(row.id)) return null;
        // A walk omitting an owner edge must neither consume nor populate
        // the full-row cache. Its children still get normal memoization.
        if (ignore_col == null) {
            if (side.dedup_heights.get(row.id)) |info| {
                if (info.height > remaining) return null;
                if (!info.limited) return info;
            }
        }
        const info = try self.scanDedupRefs(side, row, ignore_col, remaining);
        // A cut path (including a back edge) proves only a lower bound.
        // Retry from a shallower caller, never rescan for the same budget.
        if (ignore_col == null) try side.dedup_heights.put(self.plan.allocator, row.id, info orelse .{ .height = remaining + 1, .limited = true });
        return info;
    }

    fn scanDedupRefs(self: *Work, side: *Side, row: Row, ignore_col: ?u16, remaining: u8) !?DedupInfo {
        try side.paths.put(self.a, row.id, {});
        defer _ = side.paths.remove(row.id);
        const bytes = side.source.record(row);
        try self.charge(bytes.len +| 16);
        var info: DedupInfo = .{ .height = 1 };
        var attrs = cold_host.parser_record_store.AttrIterator.init(bytes);
        var col: u16 = 0;
        while (attrs.next()) |raw| : (col += 1) {
            if (ignore_col != null and col == ignore_col.?) continue;
            var refs = Scanner.initFragment(raw);
            while (refs.next()) |child_id| {
                // Forward hashes omit these inverse edges. The specialized
                // material and texture passes can match the resource itself,
                // but an ancestor must not bypass those binding decisions.
                if (side.material_props.contains(child_id) or side.material_reps.contains(child_id) or
                    side.mapped_textures.contains(child_id)) return blocked;
                const child = side.source.byID(child_id) orelse return null;
                const sub = try self.dedupHeight(side, child, null, remaining - 1) orelse return null;
                if (sub.height == 0) return blocked;
                info.height = @max(info.height, 1 + sub.height);
                const inbound = side.inbound[child.slot];
                info.needs_ownership = info.needs_ownership or sub.needs_ownership or inbound.count > 1 or
                    self.anchoredTarget(side, child) != null;
            }
        }
        return info;
    }

    // A forward value digest cannot distinguish a private child from one
    // also used by a wall, a second material, an inverse style, etc. Expand
    // a shared child only once ALL of its inbound references are accounted
    // for. This also keeps rejected wide graphs linear across many owners.
    const Ownership = struct {
        seen: std.AutoArrayHashMapUnmanaged(u64, u8) = .empty,
        pending: usize = 0,
        hash: Hash = .init(.{}),

        fn visit(self: *Ownership, work: *Work, side: *Side, row: Row, ignore_col: ?u16) anyerror!bool {
            const bytes = side.source.record(row);
            try work.charge(bytes.len +| 16);
            var attrs = cold_host.parser_record_store.AttrIterator.init(bytes);
            var col: u16 = 0;
            while (attrs.next()) |raw| : (col += 1) {
                if (col == ignore_col) continue;
                var refs = Scanner.initFragment(raw);
                var peek = refs;
                if (peek.next() == null) continue;
                // Traverse unordered references in the same value order as
                // canonical(). Keep single edges and ordered lists streaming.
                if (peek.next() != null and side.source.schema().attributeAggregateAt(row.type_id, col) == .set) {
                    var members: std.ArrayList(DigestRow) = .empty;
                    defer members.deinit(work.plan.allocator);
                    while (refs.next()) |id| try members.append(work.plan.allocator, .{
                        .row = side.source.byID(id) orelse return false,
                        .digest = side.canonical.get(id) orelse return false,
                    });
                    wasm_sort.sortUnstable(DigestRow, members.items, {}, DigestRow.less);
                    for (members.items) |member| {
                        if (!try self.edge(work, side, col, member.row)) return false;
                    }
                } else while (refs.next()) |id| {
                    if (!try self.edge(work, side, col, side.source.byID(id) orelse return false)) return false;
                }
            }
            self.hash.update(&.{0});
            return true;
        }

        fn edge(self: *Ownership, work: *Work, side: *Side, col: u16, child: Row) !bool {
            const id = child.id;
            const inbound = side.inbound[child.slot];
            self.hash.update(&.{1});
            self.hash.update(std.mem.asBytes(&col));
            // Compare endpoints established by an earlier pass. Equivalent
            // target records can have different IDs in different parents.
            if (work.anchoredTarget(side, child)) |target_id| {
                self.hash.update(&.{1});
                self.hash.update(std.mem.asBytes(&target_id));
                return true;
            }
            if (inbound.count == std.math.maxInt(u7)) return false;
            if (inbound.count > 1) {
                const entry = try self.seen.getOrPut(work.plan.allocator, id);
                if (!entry.found_existing) {
                    self.pending += 1;
                    entry.value_ptr.* = 0;
                }
                // Local ordinals distinguish equal-valued DAGs with
                // different sharing, independently of Express IDs.
                self.hash.update(&.{2});
                self.hash.update(std.mem.asBytes(&entry.index));
                entry.value_ptr.* += 1;
                if (entry.value_ptr.* < inbound.count) return true;
                self.pending -= 1;
            }
            self.hash.update(&.{3});
            const value = side.canonical.get(id) orelse return false;
            self.hash.update(&value);
            return self.visit(work, side, child, null);
        }
    };

    fn dedupDigest(self: *Work, side: *Side, row: Row, ignore_col: ?u16) !?Digest {
        const info = try self.dedupHeight(side, row, ignore_col, max_dedup_height) orelse return null;
        if (info.height == 0) return null;
        const digest = if (ignore_col != null)
            (try self.canonicalIgnoringAttr(side, row, ignore_col)) orelse return null
        else
            self.canonical(side, row.id, 0) catch |err| switch (err) {
                error.InvalidAnchor => return null,
                else => return err,
            };
        if (!info.needs_ownership) return digest;
        var ownership: Ownership = .{};
        defer ownership.seen.deinit(self.plan.allocator);
        ownership.hash.update(&digest);
        if (!try ownership.visit(self, side, row, ignore_col) or ownership.pending != 0) return null;
        return ownership.hash.finalResult();
    }

    fn sameDedup(self: *Work, left: Row, right: Row) !bool {
        const a = (try self.dedupDigest(&self.target, left, null)) orelse return false;
        const b = (try self.dedupDigest(&self.donor, right, null)) orelse return false;
        return std.mem.eql(u8, &a, &b);
    }

    // A child absorbed only via its parent has no mapping of its own.
    fn privateDigest(self: *Work, side: *Side, row: Row) !?Digest {
        if (side.inbound[row.slot].count != 1) return null;
        return self.dedupDigest(side, row, null);
    }

    fn sortedMaterialProps(self: *Work, side: *Side, owner_id: u64) !?[]const DigestRow {
        const list = side.material_props.get(owner_id) orelse return &.{};
        if (list.items.len == 0) return &.{};
        const schema = side.source.schema();
        const items = try self.a.alloc(DigestRow, list.items.len);
        for (list.items, items) |prop_row, *slot| {
            const mat_col = schema.attrIndex(prop_row.type_id, "Material") orelse return null;
            const digest = (try self.dedupDigest(side, prop_row, mat_col)) orelse return null;
            slot.* = .{ .digest = digest, .row = prop_row };
        }
        wasm_sort.sortUnstable(DigestRow, items, {}, DigestRow.less);
        return items;
    }

    // Only rows accepted by the type-specific checks enter a class. Keep
    // every target record intact. A shared cell avoids chains when IDs arrive
    // backwards, even after the signature index for a pass has been cleared.
    fn preferEquivalent(self: *Work, previous: u64, id: u64) !bool {
        // Prefer the project's actual unit over an equal explicit copy.
        // Otherwise the lowest Express ID wins, independent of input order.
        const assigned = self.target_unit_ids.contains(id);
        const prefer_new = if (assigned != self.target_unit_ids.contains(previous)) assigned else id < previous;
        const class = try self.equivalent_ids.getOrPut(self.a, previous);
        if (!class.found_existing) class.value_ptr.* = try self.a.create(u64);
        const representative = class.value_ptr.*;
        representative.* = if (prefer_new) id else previous;
        try self.equivalent_ids.put(self.a, id, representative);
        return prefer_new;
    }

    fn indexEquivalent(self: *Work, id: u64, digest: Digest) !void {
        const entry = try self.dedup_keys.getOrPut(self.plan.allocator, digest);
        if (entry.found_existing and !try self.preferEquivalent(entry.value_ptr.*, id)) return;
        entry.value_ptr.* = id;
    }

    fn indexMaterialSignature(self: *Work, index: anytype, sig: anytype) !void {
        const entry = try index.getOrPut(self.plan.allocator, sig.digest);
        if (entry.found_existing and !try self.preferEquivalent(entry.value_ptr.row.id, sig.row.id)) return;
        // Keep the representative's own properties and members together.
        entry.value_ptr.* = sig;
    }

    fn anchoredTarget(self: *Work, side: *Side, row: Row) ?u64 {
        if (side.inbound[row.slot].anchored)
            return if (side == &self.target) row.id else self.plan.mapping(row.id).target;
        if (side != &self.target) return null;
        const representative = self.equivalent_ids.get(row.id) orelse return null;
        const peer = side.source.byID(representative.*).?;
        return if (side.inbound[peer.slot].anchored) peer.id else null;
    }

    fn uniqueEndpoint(self: *Work, side: *Side, id: u64) ?u64 {
        if (side == &self.target)
            return if (self.equivalent_ids.get(id)) |representative| representative.* else id;
        const m = self.plan.mapping(id);
        return if (m.kind == .unique) m.target else null;
    }

    fn dedupStyleAtom(self: *Work, side: *Side, row: Row, kinds: Types) !void {
        try self.charge(64);
        const is_target = side == &self.target;
        if (!is_target and self.plan.mapping(row.id).kind != .remapped) return;
        const is_texture = kinds.surface_texture != null and side.source.schema().isA(row.type_id, kinds.surface_texture.?);
        const mapped = is_texture and side.mapped_textures.contains(row.id);
        const raw_digest = (try self.dedupDigest(side, row, null)) orelse return;
        const digest = if (is_texture) blk: {
            var h: Hash = .init(.{});
            h.update(&.{ 0xf5, @intFromBool(mapped) });
            h.update(&raw_digest);
            break :blk h.finalResult();
        } else raw_digest;
        if (is_target) {
            if (!mapped) return self.indexEquivalent(row.id, digest);
            // UV maps reference a particular texture ID, not its value class.
            const gop = try self.dedup_keys.getOrPut(self.plan.allocator, digest);
            if (!gop.found_existing or row.id < gop.value_ptr.*) gop.value_ptr.* = row.id;
        } else if (self.dedup_keys.get(digest)) |target_id| {
            if (!is_texture) return self.anchor(row, target_id, .unique);
            const claim = try self.texture_claims.getOrPut(self.a, target_id);
            if (!claim.found_existing) {
                claim.value_ptr.* = row.id;
            } else if (mapped) {
                claim.value_ptr.* = @min(claim.value_ptr.*, row.id);
            } else {
                // Several unbound copies can match the same value. Let
                // their parents match, without arbitrarily rebinding one
                // copy or collapsing distinct slots in a retained list.
                try self.texture_peers.put(self.a, claim.value_ptr.*, target_id);
                try self.texture_peers.put(self.a, row.id, target_id);
            }
        }
    }

    fn dedupStyleWithTextures(self: *Work, side: *Side, row: Row) !void {
        try self.charge(64);
        if (side.blocked_dedup.contains(row.id)) return;
        const is_target = side == &self.target;
        if (!is_target and self.plan.mapping(row.id).kind != .remapped) return;
        const raw = attr(side.source, row, "Textures") orelse return;
        const ids = refList(self.a, raw) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => return,
        };
        defer self.a.free(ids);
        var hash: Hash = .init(.{});
        hash.update(std.mem.asBytes(&row.type_id));
        const count: u64 = ids.len;
        hash.update(std.mem.asBytes(&count));
        var ordinals: std.AutoArrayHashMapUnmanaged(u64, void) = .empty;
        defer ordinals.deinit(self.plan.allocator);
        var signature_only = false;
        for (ids) |tid| {
            if (side.blocked_dedup.contains(tid)) return;
            const target_tid = self.uniqueEndpoint(side, tid) orelse blk: {
                signature_only = true;
                break :blk self.texture_peers.get(tid) orelse return self.noteBlocked(side, row.id);
            };
            hash.update(&.{0xf7});
            hash.update(std.mem.asBytes(&target_tid));
            // (#a,#b) and (#a,#a) differ even when a and b have equal values.
            if (ids.len > 1) {
                const ordinal = (try ordinals.getOrPut(self.plan.allocator, tid)).index;
                hash.update(std.mem.asBytes(&ordinal));
            }
        }
        const digest = hash.finalResult();
        if (is_target) {
            try self.indexEquivalent(row.id, digest);
        } else if (self.dedup_keys.get(digest)) |target_id| {
            if (signature_only) return self.texture_peers.put(self.a, row.id, target_id);
            try self.anchor(row, target_id, .unique);
        } else {
            // A material's forward digest alone cannot distinguish repeated
            // references from equal copies. Respect this failed list match.
            try self.noteBlocked(side, row.id);
        }
    }

    fn dedupSurfaceStyle(self: *Work, side: *Side, row: Row) !void {
        try self.charge(64);
        if (side.blocked_dedup.contains(row.id)) return;
        const is_target = side == &self.target;
        if (!is_target and self.plan.mapping(row.id).kind != .remapped) return;
        const bytes = side.source.record(row);
        const styles_col = side.source.schema().attrIndex(row.type_id, "Styles") orelse return;
        var hash: Hash = .init(.{});
        hash.update(std.mem.asBytes(&row.type_id));
        var attrs = cold_host.parser_record_store.AttrIterator.init(bytes);
        var col: u16 = 0;
        while (attrs.next()) |raw| : (col += 1) {
            if (col == styles_col) {
                const ids = refList(self.a, raw) catch |err| switch (err) {
                    error.OutOfMemory => return err,
                    else => return,
                };
                defer self.a.free(ids);
                const hashes = try self.a.alloc(Digest, ids.len);
                defer self.a.free(hashes);
                for (ids, hashes) |elem_id, *slot| {
                    // Every supported element has its own earlier pass.
                    // Never bypass a failed match with a forward-only hash.
                    const target_eid = self.uniqueEndpoint(side, elem_id) orelse self.texture_peers.get(elem_id) orelse return;
                    var eh: Hash = .init(.{});
                    eh.update(std.mem.asBytes(&target_eid));
                    slot.* = eh.finalResult();
                }
                wasm_sort.sortUnstable(Digest, hashes, {}, struct {
                    fn less(_: void, a: Digest, b: Digest) bool {
                        return std.mem.order(u8, &a, &b) == .lt;
                    }
                }.less);
                hash.update(std.mem.sliceAsBytes(hashes));
            } else {
                self.hashTokens(side, &hash, raw, 0) catch |err| switch (err) {
                    error.InvalidAnchor => return,
                    else => return err,
                };
            }
            hash.update(&.{0xff});
        }
        const digest = hash.finalResult();
        if (is_target) {
            try self.indexEquivalent(row.id, digest);
        } else if (self.dedup_keys.get(digest)) |target_id| {
            try self.anchor(row, target_id, .unique);
        }
    }

    fn dedupStyleAssignment(self: *Work, side: *Side, row: Row, kinds: Types) !void {
        try self.charge(64);
        if (side.blocked_dedup.contains(row.id)) return;
        const is_target = side == &self.target;
        if (!is_target and self.plan.mapping(row.id).kind != .remapped) return;
        const raw = attr(side.source, row, "Styles") orelse return;
        const ids = refList(self.a, raw) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => return,
        };
        defer self.a.free(ids);
        const hashes = try self.a.alloc(Digest, ids.len);
        defer self.a.free(hashes);
        for (ids, hashes) |elem_id, *slot| {
            const elem_row = side.source.byID(elem_id) orelse return;
            if (kinds.surface_style != null and elem_row.type_id == kinds.surface_style.?) {
                const target_sid = self.uniqueEndpoint(side, elem_id) orelse return;
                var eh: Hash = .init(.{});
                eh.update(&.{0xf6});
                eh.update(std.mem.asBytes(&target_sid));
                slot.* = eh.finalResult();
            } else {
                slot.* = (try self.privateDigest(side, elem_row)) orelse return;
            }
        }
        wasm_sort.sortUnstable(Digest, hashes, {}, struct {
            fn less(_: void, a: Digest, b: Digest) bool {
                return std.mem.order(u8, &a, &b) == .lt;
            }
        }.less);
        var hash: Hash = .init(.{});
        hash.update(std.mem.asBytes(&row.type_id));
        hash.update(std.mem.sliceAsBytes(hashes));
        const digest = hash.finalResult();
        if (is_target) {
            try self.indexEquivalent(row.id, digest);
        } else if (self.dedup_keys.get(digest)) |target_id| {
            try self.anchor(row, target_id, .unique);
        }
    }

    fn materialSignature(self: *Work, side: *Side, row: Row) !?MaterialSignature {
        if (side.blocked_dedup.contains(row.id)) return null;
        const base = self.canonical(side, row.id, 0) catch |err| switch (err) {
            error.InvalidAnchor => return null,
            else => return err,
        };
        const props = (try self.sortedMaterialProps(side, row.id)) orelse return null;
        var rep: ?Row = null;
        var rep_digest: Digest = undefined;
        if (side.material_reps.get(row.id)) |reps| {
            if (reps.items.len > 1) return null;
            if (reps.items.len == 1) {
                const rep_row = reps.items[0];
                const mat_col = side.source.schema().attrIndex(rep_row.type_id, "RepresentedMaterial") orelse return null;
                rep_digest = (try self.dedupDigest(side, rep_row, mat_col)) orelse return null;
                rep = rep_row;
            }
        }
        var hash: Hash = .init(.{});
        hash.update(&base);
        const prop_count: u64 = props.len;
        hash.update(std.mem.asBytes(&prop_count));
        for (props) |p| hash.update(&p.digest);
        if (rep != null) {
            hash.update(&.{1});
            hash.update(&rep_digest);
        } else {
            hash.update(&.{0});
        }
        return .{ .digest = hash.finalResult(), .row = row, .props = props, .rep = rep };
    }

    fn dedupMaterial(self: *Work, side: *Side, row: Row) !void {
        try self.charge(64);
        const is_target = side == &self.target;
        if (!is_target and self.plan.mapping(row.id).kind != .remapped) return;
        const sig = (try self.materialSignature(side, row)) orelse return;
        if (is_target) {
            try self.indexMaterialSignature(&self.material_keys, sig);
        } else if (self.material_keys.get(sig.digest)) |t_sig| {
            if (sig.props.len != t_sig.props.len or (sig.rep == null) != (t_sig.rep == null)) return;
            try self.anchor(row, t_sig.row.id, .unique);
            for (sig.props, t_sig.props) |dp, tp| try self.anchor(dp.row, tp.row.id, .unique);
            if (sig.rep) |d_rep| try self.anchor(d_rep, t_sig.rep.?.id, .unique);
        }
    }

    fn resolvedMaterialRef(self: *Work, side: *Side, raw: []const u8, allow_omitted: bool) !?u64 {
        if (isOmittedAttr(raw)) return if (allow_omitted) @as(u64, 0) else null;
        const id = readRef(raw) catch return null;
        return self.uniqueEndpoint(side, id);
    }

    fn materialMemberSig(self: *Work, side: *Side, row: Row, kinds: Types) !?MaterialMemberSig {
        if (side.blocked_dedup.contains(row.id)) return null;
        if ((side.member_owners.get(row.id) orelse 0) != 1) return null;
        const is_target = side == &self.target;
        if (!is_target and self.plan.mapping(row.id).kind != .remapped) return null;
        const schema = side.source.schema();
        const bytes = side.source.record(row);
        try self.charge(bytes.len +| 32);
        const mat_col = schema.attrIndex(row.type_id, "Material");
        const profile_col = if (kinds.material_profile != null and schema.isA(row.type_id, kinds.material_profile.?))
            schema.attrIndex(row.type_id, "Profile")
        else
            null;
        var hash: Hash = .init(.{});
        hash.update(std.mem.asBytes(&row.type_id));
        var attrs = cold_host.parser_record_store.AttrIterator.init(bytes);
        var col: u16 = 0;
        while (attrs.next()) |raw| : (col += 1) {
            if (mat_col != null and col == mat_col.?) {
                const allow_omitted = !isA(schema, row, "IFCMATERIALCONSTITUENT");
                const mat_target = (try self.resolvedMaterialRef(side, raw, allow_omitted)) orelse return null;
                hash.update(&.{0xf9});
                hash.update(std.mem.asBytes(&mat_target));
            } else if (profile_col != null and col == profile_col.?) {
                const pid = readRef(raw) catch return null;
                const prow = side.source.byID(pid) orelse return null;
                const pdig = (try self.privateDigest(side, prow)) orelse return null;
                hash.update(&pdig);
            } else {
                self.hashTokens(side, &hash, raw, 0) catch |err| switch (err) {
                    error.InvalidAnchor => return null,
                    else => return err,
                };
            }
            hash.update(&.{0xff});
        }
        const props = (try self.sortedMaterialProps(side, row.id)) orelse return null;
        const prop_count: u64 = props.len;
        hash.update(std.mem.asBytes(&prop_count));
        for (props) |p| hash.update(&p.digest);
        return .{ .digest = hash.finalResult(), .row = row, .props = props };
    }

    fn materialSetSignature(self: *Work, side: *Side, row: Row, kinds: Types) !?MaterialSetSignature {
        if (side.blocked_dedup.contains(row.id)) return null;
        const schema = side.source.schema();
        const bytes = side.source.record(row);
        try self.charge(bytes.len +| 32);
        var hash: Hash = .init(.{});
        hash.update(std.mem.asBytes(&row.type_id));

        if (kinds.material_list != null and row.type_id == kinds.material_list.?) {
            const raw = attr(side.source, row, "Materials") orelse return null;
            const ids = refList(self.a, raw) catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => return null,
            };
            defer self.a.free(ids);
            const count: u64 = ids.len;
            hash.update(std.mem.asBytes(&count));
            for (ids) |mid| {
                const target_mid = self.uniqueEndpoint(side, mid) orelse return null;
                hash.update(std.mem.asBytes(&target_mid));
            }
            return .{ .digest = hash.finalResult(), .row = row, .props = &.{}, .members = &.{} };
        }

        const is_constituent = kinds.material_constituent_set != null and row.type_id == kinds.material_constituent_set.?;
        const members_attr = if (kinds.material_layer_set != null and row.type_id == kinds.material_layer_set.?)
            "MaterialLayers"
        else if (is_constituent)
            "MaterialConstituents"
        else if (kinds.material_profile_set != null and row.type_id == kinds.material_profile_set.?)
            "MaterialProfiles"
        else
            return null;
        const members_col = schema.attrIndex(row.type_id, members_attr) orelse return null;
        const composite_col = if (kinds.material_profile_set != null and row.type_id == kinds.material_profile_set.?)
            schema.attrIndex(row.type_id, "CompositeProfile")
        else
            null;

        var members: []MaterialMemberSig = &.{};
        var attrs = cold_host.parser_record_store.AttrIterator.init(bytes);
        var col: u16 = 0;
        while (attrs.next()) |raw| : (col += 1) {
            if (col == members_col) {
                if (isOmittedAttr(raw)) {
                    if (!is_constituent) return null;
                    const zero: u64 = 0;
                    hash.update(std.mem.asBytes(&zero));
                } else {
                    const ids = refList(self.a, raw) catch |err| switch (err) {
                        error.OutOfMemory => return err,
                        else => return null,
                    };
                    defer self.a.free(ids);
                    members = try self.a.alloc(MaterialMemberSig, ids.len);
                    for (ids, members) |mid, *slot| {
                        const mrow = side.source.byID(mid) orelse return null;
                        slot.* = (try self.materialMemberSig(side, mrow, kinds)) orelse return null;
                    }
                    if (is_constituent) wasm_sort.sortUnstable(MaterialMemberSig, members, {}, MaterialMemberSig.less);
                    const count: u64 = members.len;
                    hash.update(std.mem.asBytes(&count));
                    for (members) |m| hash.update(&m.digest);
                }
            } else if (composite_col != null and col == composite_col.? and !isOmittedAttr(raw)) {
                const cpid = readRef(raw) catch return null;
                const cprow = side.source.byID(cpid) orelse return null;
                const cdig = (try self.privateDigest(side, cprow)) orelse return null;
                hash.update(&cdig);
            } else {
                self.hashTokens(side, &hash, raw, 0) catch |err| switch (err) {
                    error.InvalidAnchor => return null,
                    else => return err,
                };
            }
            hash.update(&.{0xff});
        }
        const props = (try self.sortedMaterialProps(side, row.id)) orelse return null;
        const prop_count: u64 = props.len;
        hash.update(std.mem.asBytes(&prop_count));
        for (props) |p| hash.update(&p.digest);
        return .{ .digest = hash.finalResult(), .row = row, .props = props, .members = members };
    }

    fn dedupMaterialSet(self: *Work, side: *Side, row: Row, kinds: Types) !void {
        try self.charge(64);
        const is_target = side == &self.target;
        if (!is_target and self.plan.mapping(row.id).kind != .remapped) return;
        const sig = (try self.materialSetSignature(side, row, kinds)) orelse return;
        if (is_target) {
            try self.indexMaterialSignature(&self.material_set_keys, sig);
        } else if (self.material_set_keys.get(sig.digest)) |t_sig| {
            if (sig.props.len != t_sig.props.len or sig.members.len != t_sig.members.len) return;
            for (sig.members, t_sig.members) |dm, tm| {
                if (dm.props.len != tm.props.len) return;
            }
            try self.anchor(row, t_sig.row.id, .unique);
            for (sig.props, t_sig.props) |dp, tp| try self.anchor(dp.row, tp.row.id, .unique);
            for (sig.members, t_sig.members) |dm, tm| {
                try self.anchor(dm.row, tm.row.id, .unique);
                for (dm.props, tm.props) |dp, tp| try self.anchor(dp.row, tp.row.id, .unique);
            }
        }
    }

    fn dedupMaterialUsage(self: *Work, side: *Side, row: Row) !void {
        try self.charge(64);
        if (side.blocked_dedup.contains(row.id)) return;
        const is_target = side == &self.target;
        if (!is_target and self.plan.mapping(row.id).kind != .remapped) return;
        const schema = side.source.schema();
        const end_set_col = schema.attrIndex(row.type_id, "ForProfileEndSet");
        const bytes = side.source.record(row);
        var hash: Hash = .init(.{});
        hash.update(std.mem.asBytes(&row.type_id));
        var attrs = cold_host.parser_record_store.AttrIterator.init(bytes);
        var col: u16 = 0;
        while (attrs.next()) |raw| : (col += 1) {
            if (col == 0 or (end_set_col != null and col == end_set_col.? and !isOmittedAttr(raw))) {
                const set_id = readRef(raw) catch return;
                const target_set_id = self.uniqueEndpoint(side, set_id) orelse return;
                hash.update(&.{0xf8});
                hash.update(std.mem.asBytes(&target_set_id));
            } else {
                self.hashTokens(side, &hash, raw, 0) catch |err| switch (err) {
                    error.InvalidAnchor => return,
                    else => return err,
                };
            }
            hash.update(&.{0xff});
        }
        const digest = hash.finalResult();
        if (is_target) {
            const gop = try self.dedup_keys.getOrPut(self.plan.allocator, digest);
            if (!gop.found_existing) gop.value_ptr.* = row.id;
        } else if (self.dedup_keys.get(digest)) |target_id| {
            try self.anchor(row, target_id, .unique);
        }
    }
};

const SiUnitInfo = struct {
    dims: [9]i32,
    base_scale: f64 = 1.0,
    offset: f64 = 0.0,
    power: f64 = 1.0,
};

fn siUnitInfo(name: []const u8) ?SiUnitInfo {
    const entries = [_]struct { []const u8, SiUnitInfo }{
        .{ "METRE", .{ .dims = .{ 1, 0, 0, 0, 0, 0, 0, 0, 0 } } },
        .{ "SQUARE_METRE", .{ .dims = .{ 2, 0, 0, 0, 0, 0, 0, 0, 0 }, .power = 2 } },
        .{ "CUBIC_METRE", .{ .dims = .{ 3, 0, 0, 0, 0, 0, 0, 0, 0 }, .power = 3 } },
        .{ "GRAM", .{ .dims = .{ 0, 1, 0, 0, 0, 0, 0, 0, 0 }, .base_scale = 0.001 } },
        .{ "SECOND", .{ .dims = .{ 0, 0, 1, 0, 0, 0, 0, 0, 0 } } },
        .{ "AMPERE", .{ .dims = .{ 0, 0, 0, 1, 0, 0, 0, 0, 0 } } },
        .{ "KELVIN", .{ .dims = .{ 0, 0, 0, 0, 1, 0, 0, 0, 0 } } },
        .{ "DEGREE_CELSIUS", .{ .dims = .{ 0, 0, 0, 0, 1, 0, 0, 0, 0 }, .offset = 273.15 } },
        .{ "MOLE", .{ .dims = .{ 0, 0, 0, 0, 0, 1, 0, 0, 0 } } },
        .{ "CANDELA", .{ .dims = .{ 0, 0, 0, 0, 0, 0, 1, 0, 0 } } },
        .{ "RADIAN", .{ .dims = .{ 0, 0, 0, 0, 0, 0, 0, 1, 0 } } },
        .{ "STERADIAN", .{ .dims = .{ 0, 0, 0, 0, 0, 0, 0, 0, 1 } } },
        .{ "HERTZ", .{ .dims = .{ 0, 0, -1, 0, 0, 0, 0, 0, 0 } } },
        .{ "NEWTON", .{ .dims = .{ 1, 1, -2, 0, 0, 0, 0, 0, 0 } } },
        .{ "PASCAL", .{ .dims = .{ -1, 1, -2, 0, 0, 0, 0, 0, 0 } } },
        .{ "JOULE", .{ .dims = .{ 2, 1, -2, 0, 0, 0, 0, 0, 0 } } },
        .{ "WATT", .{ .dims = .{ 2, 1, -3, 0, 0, 0, 0, 0, 0 } } },
        .{ "COULOMB", .{ .dims = .{ 0, 0, 1, 1, 0, 0, 0, 0, 0 } } },
        .{ "VOLT", .{ .dims = .{ 2, 1, -3, -1, 0, 0, 0, 0, 0 } } },
        .{ "FARAD", .{ .dims = .{ -2, -1, 4, 2, 0, 0, 0, 0, 0 } } },
        .{ "OHM", .{ .dims = .{ 2, 1, -3, -2, 0, 0, 0, 0, 0 } } },
        .{ "SIEMENS", .{ .dims = .{ -2, -1, 3, 2, 0, 0, 0, 0, 0 } } },
        .{ "WEBER", .{ .dims = .{ 2, 1, -2, -1, 0, 0, 0, 0, 0 } } },
        .{ "TESLA", .{ .dims = .{ 0, 1, -2, -1, 0, 0, 0, 0, 0 } } },
        .{ "HENRY", .{ .dims = .{ 2, 1, -2, -2, 0, 0, 0, 0, 0 } } },
        .{ "LUMEN", .{ .dims = .{ 0, 0, 0, 0, 0, 0, 1, 0, 1 } } },
        .{ "LUX", .{ .dims = .{ -2, 0, 0, 0, 0, 0, 1, 0, 1 } } },
        .{ "BECQUEREL", .{ .dims = .{ 0, 0, -1, 0, 0, 0, 0, 0, 0 } } },
        .{ "GRAY", .{ .dims = .{ 2, 0, -2, 0, 0, 0, 0, 0, 0 } } },
        .{ "SIEVERT", .{ .dims = .{ 2, 0, -2, 0, 0, 0, 0, 0, 0 } } },
    };
    for (entries) |entry| {
        if (std.ascii.eqlIgnoreCase(name, entry[0])) return entry[1];
    }
    return null;
}

fn isOmittedAttr(raw: []const u8) bool {
    var tokens = Tokens.init(raw);
    const first = tokens.next() catch return false;
    return switch (first) {
        .omitted, .asterisk, .eof => (tokens.next() catch return false) == .eof,
        else => false,
    };
}

fn isOmittedOrEmptyAttr(raw: []const u8) bool {
    var tokens = Tokens.init(raw);
    const first = tokens.next() catch return false;
    return switch (first) {
        .omitted, .asterisk, .eof => (tokens.next() catch return false) == .eof,
        .l_paren => blk: {
            const second = tokens.next() catch return false;
            if (second != .r_paren) break :blk false;
            break :blk (tokens.next() catch return false) == .eof;
        },
        else => false,
    };
}

// Compose the STEP decimals before comparing origins. Exhausting the
// coefficient width leaves the comparison unproven, never truncated.
const DecimalTransform = struct {
    exact: Affine,
    // A rounded 1/1.8 factor also admits a representation in ninths
    // of an SI unit. Keep it separate from the literal STEP transform.
    ninths: ?Affine = null,

    const nine = Decimal.normalized(9, 0);

    const Affine = struct {
        scale: Decimal,
        offset: Decimal,

        fn inNinths(self: Affine) ?Affine {
            return .{
                .scale = self.scale.times(nine) orelse return null,
                .offset = self.offset.times(nine) orelse return null,
            };
        }

        fn shifted(scale: Decimal, offset: Decimal, shift: Decimal) ?Affine {
            // IFC defines local = base / factor + ConversionOffset.
            const delta = scale.times(shift) orelse return null;
            return .{ .scale = scale, .offset = offset.minus(delta) orelse return null };
        }
    };

    const Decimal = struct {
        coefficient: i128,
        exponent: i32,

        fn normalized(n: i128, power: i32) Decimal {
            if (n == 0) return .{ .coefficient = 0, .exponent = 0 };
            var value = n;
            var exponent = power;
            while (@rem(value, 10) == 0) : (exponent += 1) value = @divExact(value, 10);
            return .{ .coefficient = value, .exponent = exponent };
        }

        // lazy.scan already validated the token as a finite number.
        fn parse(text: []const u8) ?Decimal {
            const end = std.mem.indexOfAny(u8, text, "Ee") orelse text.len;
            var n: i128 = 0;
            var fractional: i32 = 0;
            var after_point = false;
            for (text[0..end]) |byte| switch (byte) {
                '+', '-' => {},
                '.' => after_point = true,
                '0'...'9' => {
                    n = std.math.mul(i128, n, 10) catch return null;
                    n = std.math.add(i128, n, byte - '0') catch return null;
                    if (after_point) fractional = std.math.add(i32, fractional, 1) catch return null;
                },
                else => return null,
            };
            if (n == 0) return normalized(0, 0);
            const power = if (end < text.len) std.fmt.parseInt(i32, text[end + 1 ..], 10) catch return null else 0;
            const exp = std.math.sub(i32, power, fractional) catch return null;
            return normalized(if (text[0] == '-') -n else n, exp);
        }

        fn times(a: Decimal, b: Decimal) ?Decimal {
            const product = std.math.mul(i128, a.coefficient, b.coefficient) catch return null;
            return normalized(product, a.exponent + b.exponent);
        }

        fn aligned(self: Decimal, exponent: i32) ?i128 {
            var n = self.coefficient;
            if (n == 0) return 0;
            var power = self.exponent;
            while (power > exponent) : (power -= 1) n = std.math.mul(i128, n, 10) catch return null;
            return n;
        }

        fn minus(a: Decimal, b: Decimal) ?Decimal {
            if (b.coefficient == 0) return a;
            if (a.coefficient == 0) return normalized(std.math.negate(b.coefficient) catch return null, b.exponent);
            const power = @min(a.exponent, b.exponent);
            const left = a.aligned(power) orelse return null;
            const right = b.aligned(power) orelse return null;
            return normalized(std.math.sub(i128, left, right) catch return null, power);
        }

        // Require at least 15 significant digits and correct rounding at
        // the supplied last place. Multiplying by nine leaves at most four
        // units of error there. The Fahrenheit ratio and inverse shifts
        // (5, 5 * 32 and 5 * 459.67) need at most two decimal places.
        fn roundedNinths(self: Decimal) ?Decimal {
            if (@abs(self.coefficient) < 100_000_000_000_000) return null;
            const product = std.math.mul(i128, self.coefficient, 9) catch return null;
            const last = @mod(product, 10);
            if (last == 5) return null;
            const error_units = if (last < 5) last else last - 10;
            const numerator = normalized(std.math.sub(i128, product, error_units) catch return null, self.exponent);
            if (numerator.exponent < -2) return null;
            return numerator;
        }

        fn withinOriginLimit(self: Decimal) bool {
            if (self.coefficient == 0) return true;
            if (self.exponent > -12) return false;
            // If the aligned bound exceeds i128 it exceeds every possible
            // coefficient at this exponent.
            const limit = normalized(1, -12).aligned(self.exponent) orelse return true;
            return @abs(self.coefficient) <= limit;
        }
    };

    fn si(scale: f64, offset: f64) DecimalTransform {
        // All SI scales here are powers of ten. The only nonzero origin
        // is Celsius, defined to hundredths of a kelvin.
        return .{ .exact = .{
            .scale = Decimal.normalized(1, @intFromFloat(@round(@log10(scale)))),
            .offset = Decimal.normalized(@intFromFloat(@round(offset * 100)), -2),
        } };
    }

    fn converted(self: DecimalTransform, factor_text: []const u8, shift_text: ?[]const u8) ?DecimalTransform {
        const factor = Decimal.parse(factor_text) orelse return null;
        const shift = Decimal.parse(shift_text orelse "0") orelse return null;
        const scale = self.exact.scale.times(factor) orelse return null;
        return .{
            .exact = Affine.shifted(scale, self.exact.offset, shift) orelse return null,
            .ninths = self.convertNinths(factor, shift),
        };
    }

    fn convertNinths(self: DecimalTransform, factor: Decimal, shift: Decimal) ?Affine {
        if (self.ninths) |base| {
            const scale = base.scale.times(factor) orelse return null;
            // Converting back through 1.8 can also require a rounded
            // shift, e.g. 459.67 / 1.8. Cancel its denominator exactly.
            if (@rem(scale.coefficient, 9) == 0 and @rem(base.offset.coefficient, 9) != 0) {
                if (shift.roundedNinths()) |numerator| {
                    const units = Decimal.normalized(@divExact(scale.coefficient, 9), scale.exponent);
                    const delta = units.times(numerator) orelse return null;
                    const offset = base.offset.minus(delta) orelse return null;
                    if (@rem(offset.coefficient, 9) == 0) return .{ .scale = scale, .offset = offset };
                }
            }
            return Affine.shifted(scale, base.offset, shift);
        }
        const numerator = factor.roundedNinths() orelse return null;
        if (!std.meta.eql(numerator, Decimal.normalized(5, 0))) return null;
        const scale = self.exact.scale.times(numerator) orelse return null;
        return Affine.shifted(scale, self.exact.offset.times(nine) orelse return null, shift);
    }

    fn sameOrigin(left: DecimalTransform, right: DecimalTransform) bool {
        if (std.meta.eql(left.exact.offset, right.exact.offset)) return true;
        if (left.ninths == null and right.ninths == null) return false;
        // Only allow a bounded discrepancy explained by the reciprocal.
        // Compare the complete maps, including any later shifts, exactly.
        const difference = left.exact.offset.minus(right.exact.offset) orelse return false;
        if (!difference.withinOriginLimit()) return false;
        const lhs = left.ninths orelse left.exact.inNinths() orelse return false;
        const rhs = right.ninths orelse right.exact.inNinths() orelse return false;
        return std.meta.eql(lhs, rhs);
    }
};

fn numericValueOf(source: Source, row: Row, column: u16) ?struct { number: f64, text: []const u8 } {
    const raw = edit.attr(source.record(row), column) orelse return null;
    var value = lazy.scan(raw) orelse return null;
    if (value.kind == .typed) value = value.child(0) orelse return null;
    const number: f64 = switch (value.kind) {
        .real => value.real,
        .integer => @floatFromInt(value.integer),
        else => return null,
    };
    return .{ .number = number, .text = value.text };
}

/// Maps an IFC measure type name (e.g. `IfcMassMeasure`, `IFCPOSITIVELENGTHMEASURE`)
/// to the uppercase `IfcUnitEnum` / `IfcDerivedUnitEnum` / `MONETARYUNIT` key it
/// depends on in `IfcUnitAssignment`. Returns null for dimensionless or fixed-unit types.
fn measureTypeToUnitType(buffer: *[64]u8, raw_name: []const u8) ?[]const u8 {
    var upper: [64]u8 = undefined;
    if (raw_name.len > upper.len) return null;
    for (raw_name, 0..) |c, i| upper[i] = std.ascii.toUpper(c);
    const name = upper[0..raw_name.len];
    if (!std.mem.startsWith(u8, name, "IFC") or !std.mem.endsWith(u8, name, "MEASURE")) return null;
    var core = name[3 .. name.len - "MEASURE".len];
    const unitless = [_][]const u8{
        "COUNT",
        "RATIO",
        "NORMALISEDRATIO",
        "POSITIVERATIO",
        "NUMERIC",
        "CONTEXTDEPENDENT",
        "DESCRIPTIVE",
        "COMPOUNDPLANEANGLE",
        "COMPLEXNUMBER",
        "PARAMETERVALUE",
    };
    for (unitless) |u| if (std.mem.eql(u8, core, u)) return null;
    if (std.mem.eql(u8, core, "SECTIONALAREAINTEGRAL")) return "SECTIONAREAINTEGRALUNIT";
    if (std.mem.eql(u8, core, "THERMALCONDUCTIVITY")) return "THERMALCONDUCTANCEUNIT";
    for ([_][]const u8{ "POSITIVE", "NONNEGATIVE" }) |prefix| {
        if (std.mem.startsWith(u8, core, prefix)) core = core[prefix.len..];
    }
    if (core.len == 0 or core.len + 4 > buffer.len) return null;
    @memcpy(buffer[0..core.len], core);
    @memcpy(buffer[core.len..][0..4], "UNIT");
    return buffer[0 .. core.len + 4];
}

fn englishProductName(name: []const u8) []const u8 {
    for ([_][]const u8{ " (ENG)", " (ENU)" }) |suffix|
        if (std.mem.endsWith(u8, name, suffix)) return name[0 .. name.len - suffix.len];
    return name;
}

fn developer(source: Source, application: Row) ?Row {
    const id = readRef(attr(source, application, "ApplicationDeveloper") orelse "") catch return null;
    const row = source.byID(id) orelse return null;
    return if (isA(source.schema(), row, "IFCORGANIZATION")) row else null;
}

fn nameOnlyOrganization(source: Source, row: Row) bool {
    for ([_]u16{ 0, 2, 3, 4 }) |column| {
        const value = lazy.scan(edit.attr(source.record(row), column) orelse "") orelse return false;
        if (value.kind != .omitted) return false;
    }
    const name = lazy.scan(attr(source, row, "Name") orelse "") orelse return false;
    return name.kind == .string and name.payload.len != 0;
}

fn placementRef(source: Source, row: Row, name: []const u8, expected: ?[]const u8) !?Row {
    const raw = attr(source, row, name) orelse return error.InvalidAnchor;
    const value = lazy.scan(raw) orelse return error.InvalidAnchor;
    if (value.kind == .omitted) return null;
    if (value.kind != .ref) return error.InvalidAnchor;
    const referred = source.byID(value.ref) orelse return error.InvalidAnchor;
    if (expected) |kind| if (!isA(source.schema(), referred, kind)) return error.InvalidAnchor;
    return referred;
}

fn placementVector(source: Source, row: Row) ?[3]f64 {
    const raw = edit.attr(source.record(row), 0) orelse return null;
    const vector = placement_math.coordinatesFromRaw(raw) orelse return null;
    for (vector) |n| if (!std.math.isFinite(n)) return null;
    return vector;
}

fn guidOf(bytes: []const u8, scratch: *[22]u8) ?[]const u8 {
    const value = lazy.scan(edit.attr(bytes, 0) orelse return null) orelse return null;
    if (value.kind != .string) return null;
    const decoded = if (step_string.needsDecoding(value.payload))
        step_string.decodeStringPayloadBounded(value.payload, scratch) catch return null
    else
        value.payload;
    if (!validGuid(decoded)) return null;
    return decoded;
}

fn mint(seed: [16]u8, id: u64, attempt: u32) [22]u8 {
    var hash: Hash = .init(.{});
    hash.update("slopifc merge GlobalId v1");
    hash.update(&seed);
    var key: [12]u8 = undefined;
    std.mem.writeInt(u64, key[0..8], id, .little);
    std.mem.writeInt(u32, key[8..12], attempt, .little);
    hash.update(&key);
    const digest = hash.finalResult();
    var value = std.mem.readInt(u128, digest[0..16], .big);
    const alphabet = "0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz_$";
    var guid: [22]u8 = undefined;
    var i: usize = guid.len;
    while (i != 0) {
        i -= 1;
        guid[i] = alphabet[@as(u6, @truncate(value))];
        value >>= 6;
    }
    return guid;
}

fn rewriteDedupRefSet(plan: *const Plan, tokens: *Tokens, out: *std.Io.Writer) !bool {
    var peek = tokens.*;
    var stack_ids: [16]u64 = undefined;
    // Keep small SETs allocation-free. The array hash map also preserves
    // first occurrence order when a large SET needs to be rewritten.
    var heap_ids: std.AutoArrayHashMapUnmanaged(u64, void) = .empty;
    defer heap_ids.deinit(plan.allocator);
    var count: usize = 0;
    var has_dup = false;

    while (true) {
        const item = try peek.next();
        if (item == .r_paren and count == 0) return false;
        if (item != .ref_) return false;
        const id = try parseID(item.ref_);
        const index = plan.donor_index.get(id) orelse return error.TransformIncomplete;
        const mapped = plan.mappings.items[index].target;
        if (count < stack_ids.len) {
            if (std.mem.indexOfScalar(u64, stack_ids[0..count], mapped) != null) {
                has_dup = true;
            } else {
                stack_ids[count] = mapped;
                count += 1;
            }
        } else {
            if (heap_ids.count() == 0) {
                try heap_ids.ensureTotalCapacity(plan.allocator, stack_ids.len + 1);
                for (stack_ids) |id_on_stack| heap_ids.putAssumeCapacityNoClobber(id_on_stack, {});
            }
            const entry = try heap_ids.getOrPut(plan.allocator, mapped);
            if (entry.found_existing) has_dup = true;
        }
        switch (try peek.next()) {
            .comma => {},
            .r_paren => break,
            else => return false,
        }
    }
    if (!has_dup) return false;
    const unique_ids = if (heap_ids.count() != 0) heap_ids.keys() else stack_ids[0..count];
    try out.writeByte('(');
    for (unique_ids, 0..) |uid, i| {
        if (i != 0) try out.writeByte(',');
        try out.print("#{d}", .{uid});
    }
    try out.writeByte(')');
    tokens.* = peek;
    return true;
}

fn rewrite(plan: *const Plan, schema: Schema, row: Row, bytes: []const u8, out: *std.Io.Writer) !void {
    var tokens = Tokens.init(bytes);
    var at: usize = 0;
    const guid = plan.new_guids.get(row.id);
    var pending_guid = guid != null;
    var depth: usize = 0;
    var attr_col: u16 = 0;
    var saw_entity_keyword = false;
    var track_sets = false;
    while (true) switch (try tokens.next()) {
        .keyword => {
            if (depth == 0) saw_entity_keyword = true;
        },
        .l_paren => {
            if (depth == 0) {
                track_sets = saw_entity_keyword and row.type_id < schema.entityCount();
                attr_col = 0;
                depth = 1;
            } else {
                if (depth == 1 and track_sets and schema.attributeAggregateAt(row.type_id, attr_col) == .set) {
                    const list_start = tokens.position() - 1;
                    var peek = tokens;
                    var scratch_set: std.Io.Writer.Allocating = .init(plan.allocator);
                    defer scratch_set.deinit();
                    if (try rewriteDedupRefSet(plan, &peek, &scratch_set.writer)) {
                        try out.writeAll(bytes[at..list_start]);
                        try out.writeAll(scratch_set.written());
                        tokens = peek;
                        at = tokens.position();
                        continue;
                    }
                }
                depth += 1;
            }
        },
        .r_paren => {
            if (depth > 0) depth -= 1;
        },
        .comma => {
            if (depth == 1 and track_sets) attr_col +|= 1;
        },
        .ref_ => |digits| {
            const start = @intFromPtr(digits.ptr) - @intFromPtr(bytes.ptr);
            const id = try parseID(digits);
            const index = plan.donor_index.get(id) orelse return error.TransformIncomplete;
            try out.writeAll(bytes[at..start]);
            try out.print("{d}", .{plan.mappings.items[index].target});
            at = tokens.position();
        },
        .string => |value| if (pending_guid) {
            const start = @intFromPtr(value.ptr) - @intFromPtr(bytes.ptr);
            try out.writeAll(bytes[at .. start + 1]);
            try out.writeAll(&guid.?);
            at = tokens.position() - 1;
            pending_guid = false;
        },
        .semicolon => {
            try out.writeAll(bytes[at..tokens.position()]);
            return;
        },
        .eof => return error.UnexpectedEof,
        else => {},
    };
}

const Cursor = struct {
    plan: *const Plan,
    target: writer.Filtered,
    donor: Source,
    rows: Source.Rows,
    scratch: std.Io.Writer.Allocating,
    stage: enum { target, donor, tail } = .target,
    options: transform.Options,

    fn init(plan: *const Plan, target: *const pin.Borrow, donor: Source, options: transform.Options) !Cursor {
        try plan.check(target, donor);
        var filtered = try writer.Filtered.init(target, plan.keep, plan.unchanged, plan, Plan.choice, options.cancellation);
        filtered.pause_before_tail = true;
        return .{
            .plan = plan,
            .target = filtered,
            .donor = donor,
            .rows = donor.rows(),
            .scratch = .init(plan.allocator),
            .options = options,
        };
    }

    fn deinit(self: *Cursor) void {
        self.scratch.deinit();
    }

    fn check(self: *const Cursor) !void {
        try self.target.rows.borrow.check();
        try self.donor.check();
        if (self.options.cancellation) |signal| try signal.check();
    }

    pub fn next(self: *Cursor) !?[]const u8 {
        return self.nextWithin(null);
    }

    fn nextWithin(self: *Cursor, slots: ?usize) !?[]const u8 {
        try self.check();
        if (self.stage == .target) {
            const span = (try self.target.nextWithin(if (slots) |limit| self.target.rows.scanned +| limit else null)) orelse return error.TransformIncomplete;
            if (span.len != 0 or self.target.phase != .trailing) return span;
            self.stage = .donor;
        }
        if (self.stage == .donor) {
            const limit = if (slots) |count| self.rows.scanned() +| count else null;
            while (try self.rows.nextWithin(limit)) |row| {
                const map = self.plan.mappings.items[self.plan.donor_index.get(row.id).?];
                if (map.kind != .remapped) continue;
                self.scratch.clearRetainingCapacity();
                self.scratch.writer.writeAll(self.target.newline()) catch return error.OutOfMemory;
                if (row.type_id >= self.donor.schema().entityCount()) {
                    // Planning already verified that the ID and every
                    // reference keep their identity. Copy the original bytes.
                    const original = self.donor.record(row);
                    self.scratch.writer.writeAll(original[0..try writer.statementEnd(original)]) catch return error.OutOfMemory;
                } else {
                    rewrite(self.plan, self.donor.schema(), row, self.donor.record(row), &self.scratch.writer) catch |err|
                        return if (err == error.WriteFailed) error.OutOfMemory else err;
                }
                return self.scratch.written();
            }
            self.stage = .tail;
        }
        return self.target.next();
    }
};

pub const Pull = struct {
    cursor: Cursor,
    remaining: []const u8 = "",
    count: u64 = 0,
    accepted: u64 = 0,
    hash: Hash = .init(.{}),
    failed: bool = false,

    pub fn init(plan: *const Plan, target: *const pin.Borrow, donor: Source, options: transform.Options) !Pull {
        return .{ .cursor = try Cursor.init(plan, target, donor, options) };
    }
    pub fn deinit(self: *Pull) void {
        self.cursor.deinit();
    }
    pub fn next(self: *Pull, buffer: []u8) !?[]const u8 {
        if (self.failed) return error.TransformIncomplete;
        if (self.count != self.accepted) return error.ChunkPending;
        if (buffer.len == 0) return error.InvalidChunkSize;
        errdefer self.failed = true;
        try self.cursor.check();
        const expected = self.cursor.plan.summary.output_bytes;
        if (self.count == expected) return null;
        const chunk = try writer.copySpans(&self.cursor, &self.remaining, buffer);
        if (chunk.len == 0 or self.count + chunk.len > expected) return error.TransformIncomplete;
        self.hash.update(chunk);
        self.count += chunk.len;
        return chunk;
    }
    pub fn accept(self: *Pull) !void {
        if (self.failed or self.accepted == self.count) return error.NoPendingChunk;
        errdefer self.failed = true;
        try self.cursor.check();
        self.accepted = self.count;
    }
    pub fn result(self: *const Pull) !transform.Result {
        try self.cursor.check();
        const plan = self.cursor.plan;
        if (self.failed or self.accepted != plan.summary.output_bytes) return error.TransformIncomplete;
        var hash = self.hash;
        return .{
            .input = plan.stamp,
            .donor = plan.donor_stamp,
            .policy = plan.policy,
            .emitted_bytes = self.accepted,
            .digest = hash.finalResult(),
        };
    }
};
