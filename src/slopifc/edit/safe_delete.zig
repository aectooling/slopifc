//! Atomic, schema-aware delete helpers over the current edit overlay.
const std = @import("std");
const cold_host = @import("cold_host.zig").edit_cold_dependencies;
const wasm_sort = cold_host.wasm_sort;
const edit = cold_host.overlay;
const props = cold_host.properties;
const lazy = cold_host.parser_lazy_value;
const AttrIterator = cold_host.parser_record_store.AttrIterator;
const Node = cold_host.schema_validation_types.Node;
const Schema = cold_host.schema_metadata.Schema;
const ref_scan = cold_host.ref_scan;
const Scanner = ref_scan.Scanner;
const checks = cold_host.checks;
const delete_check = cold_host.delete_check;
const delete_index = cold_host.delete_index;
const Map = cold_host.map.Map;
const IdSet = Map(u64, void);
const Ids = std.ArrayList(u64);
const Value = edit.values.Value;

/// Runs after the change set is known and before publication, so a host can
/// allocate its result without a failure after the commit.
pub const BeforeCommit = struct {
    context: *anyopaque,
    run: *const fn (context: *anyopaque, removed: []const u64, updated: []const u64, created: []const Result.Created) anyerror!void,
};
pub const Options = struct { dry_run: bool = false, cascade_dependents: bool = false, before_commit: ?BeforeCommit = null };
pub const ProductOptions = struct {
    dry_run: bool = false,
    relationships: bool = true,
    placement: bool = true,
    representation: bool = true,
    property_sets: bool = true,
    cascade_dependents: bool = true,
    /// Remove products that fill openings removed with this product.
    cascade_fillings: bool = false,
    /// Include exclusively owned non-spatial product parts. Requires relationships.
    cascade_parts: bool = false,
    report_retained: bool = false,
    before_commit: ?BeforeCommit = null,
    /// Stage into the caller's open transaction: no commit, no deferred checks, no abort. The
    /// caller (edit-list lowering) checks and publishes once, or aborts on any error.
    staged: bool = false,
};
pub const DropOptions = struct {
    dry_run: bool = false,
    /// 16 random bytes per split of a multi-definition IFC4 relationship.
    entropy: []const u8 = &.{},
    /// Replaces `entropy` for a split relationship's GlobalId (edit-list lowering).
    guid_source: ?props.GuidSource = null,
    before_commit: ?BeforeCommit = null,
    /// As `ProductOptions.staged`.
    staged: bool = false,
};
pub const PropertyScope = union(enum) { products: []const u64, types: []const u64, shared_definition };
pub const PurgeOptions = struct {
    dry_run: bool = false,
    /// Schema entity names. Includes subtypes. Empty selects all eligible types.
    types: []const []const u8 = &.{},
    before_commit: ?BeforeCommit = null,
};
pub const Result = struct {
    revision: u64,
    /// Commit summary with the overlay's usual borrowed lifetime. Null for a dry run.
    summary: ?edit.Summary,
    /// Ascending unique IDs, owned by the result allocator.
    removed_ids: []u64,
    /// Surviving records rewritten by this transaction, sorted by ID.
    updated_ids: []u64,
    created: []Created,
    retained_ids: []u64 = &.{},
    /// Live products that lost a direct decomposition or port owner, sorted and unique.
    surviving_part_ids: []u64 = &.{},

    pub const Created = struct { id: u64, global_id: [22]u8 };

    pub fn deinit(self: Result, allocator: std.mem.Allocator) void {
        allocator.free(self.removed_ids);
        allocator.free(self.updated_ids);
        allocator.free(self.created);
        allocator.free(self.retained_ids);
        allocator.free(self.surviving_part_ids);
    }
};

pub const Replacement = struct { old: u64, new: u64 };

/// Reclaim the old child paths of in-place BIM replacements. Run once after
/// staging both sides of a joint so sharing is decided on the final graph.
/// Other resources (including unrelated orphans) are outside this cascade.
pub fn reclaimReplacedGeometry(o: *edit.EditOverlay, base: edit.Base, changes_start: usize, replacements: []const Replacement) !void {
    var work = try Work.begin(o, base, false, true);
    defer work.deinit();
    var owned: Owned = .{ .replacements = replacements };
    // Shared definitions can branch without modifying the original shape.
    // Its external holder keeps the source alive alongside its successor.
    for (replacements) |pair| try work.addOwned(&owned, pair.old, .representation);
    // A prior command may already have replaced the same shape in this
    // transaction. Reclaim its staged predecessor, not the committed row.
    for (o.pending.?.changes.items[changes_start..]) |change| {
        if (change.previous != .record or change.next != .record) continue;
        const entry = change.previous.record;
        if (work.isA(entry.type_id, "IFCSHAPEREPRESENTATION")) {
            try work.addAttribute(&owned, entry, "Items", .representation);
        } else if (work.isA(entry.type_id, "IFCLOCALPLACEMENT")) {
            try work.addAttribute(&owned, entry, "RelativePlacement", .placement);
        }
    }
    if (owned.candidates.items.len == 0) return;
    try o.ensureReferenceIndexForHelper(base);
    // These paths start below the product definition shape and never
    // traverse MappingSource. Shape aspects are therefore outside the
    // replacement. Only tessellated faces can own inverse MappedTo links.
    var cursor: usize = 0;
    try work.expandOwned(&owned, &cursor);
    const face_set = base.schema.entityIndex("IFCTESSELLATEDFACESET");
    if (face_set) |face_type| {
        const count = owned.candidates.items.len;
        for (0..count) |i| {
            const candidate = owned.candidates.items[i];
            if (!base.schema.isA(o.stagedState(base, candidate.row).record.type_id, face_type)) continue;
            if (!o.hasIndexedReferenceHolders(base, candidate.id)) return work.cascade(&owned);
            const holders = try o.referenceHolders(base, candidate.id, o.allocator);
            defer o.allocator.free(holders);
            for (holders) |id| {
                const entry = o.stagedState(base, try props.rowFor(o, base, id)).record;
                if (!work.isA(entry.type_id, "IFCINDEXEDCOLOURMAP") and !work.isA(entry.type_id, "IFCTEXTURECOORDINATE")) continue;
                if (!work.referencesAttribute(entry, "MappedTo", candidate.id)) continue;
                try work.addOwned(&owned, id, .representation);
                try work.addAttachment(&owned, candidate.id, id);
            }
        }
        try work.expandOwned(&owned, &cursor);
    }
    try work.deleteUnretained(&owned, null, null);
}

/// Reclaim old geometry discarded by `ReplaceProductGeometry` (replaced Body
/// items and dropped non-Body representations), along with their unshared
/// mapped sources, annotations, and unreferenced presentation styles.
pub fn reclaimDiscardedGeometry(o: *edit.EditOverlay, base: edit.Base, changes_start: usize, discarded: []const u64) !void {
    var work = try Work.begin(o, base, false, true);
    defer work.deinit();
    var owned: Owned = .{ .include_mapping_sources = true };
    for (discarded) |id| try work.addOwned(&owned, id, .representation);
    for (o.pending.?.changes.items[changes_start..]) |change| {
        if (change.previous != .record or change.next != .record) continue;
        const entry = change.previous.record;
        if (work.isA(entry.type_id, "IFCSHAPEREPRESENTATION")) {
            try work.addAttribute(&owned, entry, "Items", .representation);
        }
    }
    if (owned.candidates.items.len == 0) return;
    try o.ensureReferenceIndexForHelper(base);
    var cursor: usize = 0;
    try work.expandOwned(&owned, &cursor);
    const has_uncovered_base = for (owned.candidates.items) |candidate| {
        if (!o.hasIndexedReferenceHolders(base, candidate.id)) break true;
    } else false;
    if (has_uncovered_base) work.ensureDeleteIndex();
    const face_set = base.schema.entityIndex("IFCTESSELLATEDFACESET");
    var indexed_ok = true;
    if (face_set) |face_type| {
        const count = owned.candidates.items.len;
        var uncovered_faces: IdSet = .empty;
        for (0..count) |i| {
            const candidate = owned.candidates.items[i];
            if (!base.schema.isA(o.stagedState(base, candidate.row).record.type_id, face_type)) continue;
            if (!o.hasIndexedReferenceHolders(base, candidate.id))
                try uncovered_faces.put(work.a(), candidate.id, {});
        }
        var cache_batch: ?DeleteCacheBatch = if (uncovered_faces.count() != 0)
            try DeleteCacheBatch.init(o, base, &uncovered_faces, work.a())
        else
            null;
        defer if (cache_batch) |*b| b.deinit(o.allocator);
        for (0..count) |i| {
            const candidate = owned.candidates.items[i];
            if (!base.schema.isA(o.stagedState(base, candidate.row).record.type_id, face_type)) continue;
            if (o.hasIndexedReferenceHolders(base, candidate.id)) {
                const holders = try o.referenceHolders(base, candidate.id, o.allocator);
                defer o.allocator.free(holders);
                for (holders) |id| {
                    const entry = o.stagedState(base, try props.rowFor(o, base, id)).record;
                    if (!work.isA(entry.type_id, "IFCINDEXEDCOLOURMAP") and !work.isA(entry.type_id, "IFCTEXTURECOORDINATE")) continue;
                    if (!work.referencesAttribute(entry, "MappedTo", candidate.id)) continue;
                    try work.addOwned(&owned, id, .representation);
                    try work.addAttachment(&owned, candidate.id, id);
                }
            } else if (cache_batch != null and try cache_batch.?.holderRows(o, base, candidate.id, o.allocator)) {
                for (cache_batch.?.scratch_rows.items) |holder_row| {
                    const state = o.stagedState(base, holder_row);
                    if (state != .record) continue;
                    const entry = state.record;
                    if (!work.isA(entry.type_id, "IFCINDEXEDCOLOURMAP") and !work.isA(entry.type_id, "IFCTEXTURECOORDINATE")) continue;
                    if (!work.referencesAttribute(entry, "MappedTo", candidate.id)) continue;
                    const id = o.idAt(base, holder_row);
                    try work.addOwned(&owned, id, .representation);
                    try work.addAttachment(&owned, candidate.id, id);
                }
            } else {
                indexed_ok = false;
                break;
            }
        }
        if (indexed_ok) try work.expandOwned(&owned, &cursor);
    }
    var deleted_styles: Ids = .empty;
    if (indexed_ok) {
        try work.deleteUnretained(&owned, null, &deleted_styles);
    } else {
        try work.cascadeWithDeletedStyles(&owned, &deleted_styles);
    }
    if (deleted_styles.items.len != 0) {
        var style_owned: Owned = .{};
        for (deleted_styles.items) |style_id| try work.addOwned(&style_owned, style_id, .style);
        if (style_owned.candidates.items.len != 0) {
            var style_cursor: usize = 0;
            try work.expandOwned(&style_owned, &style_cursor);
            work.scanned_targets.clearRetainingCapacity();
            work.scanned_holders.clearRetainingCapacity();
            try work.deleteUnretained(&style_owned, null, null);
        }
    }
}

pub fn removeProduct(o: *edit.EditOverlay, base: edit.Base, id: u64, options: ProductOptions, allocator: std.mem.Allocator) !Result {
    return removeProducts(o, base, &.{id}, options, allocator);
}

pub fn removeProducts(o: *edit.EditOverlay, base: edit.Base, ids: []const u64, options: ProductOptions, allocator: std.mem.Allocator) !Result {
    if (ids.len == 0) return error.EmptyProducts;
    if (options.cascade_parts and !options.relationships) return error.InvalidArgument;
    var work = try Work.begin(o, base, options.dry_run, options.staged);
    work.before_commit = options.before_commit;
    defer work.deinit();
    work.report_retained = options.report_retained;
    work.part_candidates = .empty;
    var owned: Owned = .{};
    var holders: RelationshipHolders = .empty;
    for (ids) |id| {
        _ = try work.requireType(id, "IFCPRODUCT", error.NotProduct);
        const slot = try holders.getOrPut(work.a(), id);
        if (slot.found_existing) return error.DuplicateProduct;
        slot.value_ptr.* = .empty;
    }
    if (options.cascade_parts) work.parts = try PartGraph.init(&work);
    const selection = try work.includeParts(ids, &holders);
    if (options.relationships) try work.gatherRelationshipHolders(&holders);
    try work.removeEntities(selection, options, &owned, &holders);
    try work.resolveDependents(options, &owned);
    try work.cascade(&owned);
    try work.squareDisconnectedWallEnds();
    if (options.report_retained) for (owned.candidates.items) |row| {
        if (row.retained) try work.retained.put(work.a(), row.id, {});
    };
    return work.finish(allocator);
}

/// Validate lost mandatory inverses after all membership moves are staged.
/// A replacement holder in the same batch must be visible to the check.
pub fn checkMembershipDependents(o: *edit.EditOverlay, base: edit.Base, start: usize) !void {
    const previous = o.complete_delete_refusal;
    defer o.complete_delete_refusal = previous;
    var work = try Work.begin(o, base, false, true);
    defer work.deinit();
    for (o.pending.?.changes.items[start..]) |change| {
        if (change.previous != .record) continue;
        const entry = change.previous.record;
        if (change.operation == .delete or work.isA(entry.type_id, "IFCRELADHERESTOELEMENT"))
            try work.noteDependents(change.row, entry, null);
    }
    var owned: Owned = .{};
    try work.resolveDependents(.{ .cascade_dependents = false }, &owned);
}

pub fn removeRelationshipMember(o: *edit.EditOverlay, base: edit.Base, relationship: u64, member: u64, options: Options, allocator: std.mem.Allocator) !Result {
    var work = try Work.begin(o, base, options.dry_run, false);
    work.before_commit = options.before_commit;
    defer work.deinit();
    const rel = try work.requireRelationship(relationship);
    const row = try props.rowFor(o, base, member);
    if (try work.detach(rel, member, o.stagedState(base, row).record.type_id) == .none)
        return work.fail(relationship, error.NotRelationshipMember, .invalid_value, null);
    var owned: Owned = .{};
    try work.resolveDependents(.{ .cascade_dependents = options.cascade_dependents }, &owned);
    try work.cascade(&owned);
    return work.finish(allocator);
}

pub fn dropPropertySet(o: *edit.EditOverlay, base: edit.Base, id: u64, scope: PropertyScope, options: DropOptions, allocator: std.mem.Allocator) !Result {
    var work = try Work.begin(o, base, options.dry_run, options.staged);
    work.before_commit = options.before_commit;
    defer work.deinit();
    const set = try work.requireType(id, "IFCPROPERTYSETDEFINITION", error.NotPropertySet);
    var selected: Map(u64, bool) = .empty;
    const selection: []const u64 = switch (scope) {
        .products => |ids| ids,
        .types => |ids| ids,
        .shared_definition => &.{},
    };
    if (scope != .shared_definition) {
        if (selection.len == 0) return if (scope == .products) error.EmptyProducts else error.EmptyTypes;
        for (selection) |owner| {
            if (scope == .products) {
                _ = try work.requireType(owner, "IFCPRODUCT", error.NotProduct);
            } else {
                _ = try work.requireType(owner, "IFCTYPEOBJECT", error.NotTypeObject);
            }
            const slot = try selected.getOrPut(work.a(), owner);
            if (slot.found_existing) return if (scope == .products) error.DuplicateProduct else error.DuplicateType;
            slot.value_ptr.* = false;
        }
    }

    var split: ?props.Batch = null;
    defer if (split) |*batch| batch.deinit();
    for (try o.referenceHolders(base, id, work.a())) |owner| {
        if (owner == id) continue;
        const row = try props.rowFor(o, base, owner);
        const entry = o.stagedState(base, row).record;
        if (work.isA(entry.type_id, "IFCTYPEOBJECT")) {
            const selected_type = if (scope == .types) selected.getPtr(owner) else null;
            if (scope == .shared_definition or selected_type != null) {
                const removed = try work.excludeTypeSet(row, id);
                if (selected_type) |seen| seen.* = removed;
            }
            continue;
        }
        if (scope == .types) continue;
        if (!work.isA(entry.type_id, "IFCRELDEFINESBYPROPERTIES")) {
            if (scope == .shared_definition and work.isA(entry.type_id, "IFCRELATIONSHIP"))
                _ = try work.detach(row, id, o.stagedState(base, set).record.type_id);
            continue;
        }
        const text = o.bytes(base, entry);
        const definitions = attribute(text, 5) orelse continue;
        if (!hasReference(definitions, id)) continue;
        const kept_sets = try work.otherDefinitions(definitions, id);
        if (scope == .shared_definition) {
            try work.writeDefinitions(row, kept_sets);
            continue;
        }
        const members = try work.refList(attribute(text, 4) orelse return error.InvalidPropertyGraph);
        var keep: Ids = .empty;
        var removed: Ids = .empty;
        for (members) |member| {
            if (selected.getPtr(member)) |seen| {
                seen.* = true;
                try removed.append(work.a(), member);
            } else try keep.append(work.a(), member);
        }
        if (removed.items.len == 0) continue;
        if (keep.items.len == 0) {
            try work.writeDefinitions(row, kept_sets);
        } else {
            if (kept_sets.len != 0) {
                if (split == null) {
                    split = try props.Batch.initWithoutPreparingIndex(o, base, options.entropy);
                    split.?.guid_source = options.guid_source;
                }
                try split.?.splitPropertyRelationship(owner, removed.items, kept_sets);
            }
            try work.set(row, 4, try work.refValue(keep.items));
        }
    }
    if (split) |*batch| try batch.flush();
    for (selection) |owner| {
        if (selected.get(owner).?) continue;
        if (scope == .types) return work.fail(owner, error.TypeDoesNotOwnSet, .type_not_owner, null);
        if (try work.inheritingType(owner, id)) |type_id| {
            const failure = work.fail(owner, error.InheritedPropertySet, .inherited_property_set, null);
            o.last_write_failure.?.referenced_id = type_id;
            return failure;
        }
        return work.fail(owner, error.ProductDoesNotOwnSet, .product_not_owner, null);
    }
    var owned: Owned = .{};
    try work.resolveDependents(.{ .cascade_dependents = false }, &owned);
    if (scope == .shared_definition) {
        // Delete first: a set that references itself must not own itself.
        const entry = o.stagedState(base, set).record;
        try work.delete(set);
        try work.addChildren(&owned, entry, .property);
    } else {
        try work.addOwned(&owned, id, .property);
    }
    try work.cascade(&owned);
    return work.finish(allocator);
}

pub fn purgeUnreferenced(o: *edit.EditOverlay, base: edit.Base, options: PurgeOptions, allocator: std.mem.Allocator) !Result {
    var work = try Work.begin(o, base, options.dry_run, false);
    work.before_commit = options.before_commit;
    defer work.deinit();
    const eligible = try work.purgeTypes(options.types);
    var graph: PurgeGraph = .{};
    const bound = o.slotHighWater();
    for (0..bound) |i| {
        const row: u32 = @intCast(i);
        const state = o.stagedState(base, row);
        if (state != .record or state.record.type_id >= eligible.len or !eligible[state.record.type_id]) continue;
        try graph.targets.put(work.a(), o.idAt(base, row), .{ .row = row });
    }
    if (graph.targets.count() == 0) return work.finish(allocator);
    const mapped_slots = try work.purgeAttachmentSlots();
    for (0..bound) |i| {
        const row: u32 = @intCast(i);
        const state = o.stagedState(base, row);
        if (state != .record or state.record.type_id >= mapped_slots.len) continue;
        const col = mapped_slots[state.record.type_id] orelse continue;
        const body = o.bytes(base, state.record);
        const raw = edit.EditOverlay.attr(body, col) orelse continue;
        const value = lazy.scan(raw) orelse continue;
        if (value.kind != .ref) continue;
        if (!graph.targets.contains(value.ref)) continue;
        const id = o.idAt(base, row);
        const offset = @intFromPtr(raw.ptr) - @intFromPtr(body.ptr);
        try graph.attachments.put(work.a(), id, .{ .target = value.ref, .start = offset, .end = offset + raw.len });
        const group = try graph.attached_rows.getOrPut(work.a(), value.ref);
        if (!group.found_existing) group.value_ptr.* = .empty;
        try group.value_ptr.append(work.a(), row);
    }
    for (0..bound) |i| {
        const row: u32 = @intCast(i);
        const state = o.stagedState(base, row);
        if (state != .record) continue;
        const attachment = if (graph.attachments.count() != 0 and state.record.type_id < mapped_slots.len and mapped_slots[state.record.type_id] != null)
            graph.attachments.get(o.idAt(base, row))
        else
            null;
        try graph.countReferences(&work, state.record, attachment, .add);
    }
    var counts = graph.targets.valueIterator();
    while (counts.next()) |target| target.initial = target.count;
    try graph.collect(&work);
    if (options.types.len == 0) {
        // An unfiltered purge keeps a resource owner while one of its required
        // members survives, e.g. a layer used by protected material properties.
        // Pinning only adds roots, so the fixed point is reached in at most
        // one pass per pinned owner. A type filter selects its owners
        // explicitly and refuses instead.
        while (true) {
            work.lost_members.clearRetainingCapacity();
            for (graph.removed.items) |item| try work.noteMemberDependents(item.row, o.stagedState(base, item.row).record, .{ .purge = &graph.removed_ids });
            try work.pruneMemberOwners(.{ .purge = &graph.removed_ids });
            if (work.lost_members.count() == 0) break;
            var owners = work.lost_members.valueIterator();
            while (owners.next()) |owner| {
                const target_id = if (graph.targets.contains(owner.*)) owner.* else graph.attachments.get(owner.*).?.target;
                graph.targets.getPtr(target_id).?.pinned = true;
            }
            try graph.collect(&work);
        }
        for (graph.removed.items) |item| try work.delete(item.row);
    } else {
        for (graph.removed.items) |item| {
            try work.noteMemberDependents(item.row, o.stagedState(base, item.row).record, .staged);
            try work.delete(item.row);
        }
        try work.checkMemberDependents();
    }
    return work.finish(allocator);
}

const PurgeGraph = struct {
    const Target = struct { row: u32, count: u32 = 0, initial: u32 = 0, pinned: bool = false };
    const Attachment = struct { target: u64, start: usize, end: usize };
    const Removed = struct { row: u32 };
    targets: Map(u64, Target) = .empty,
    attachments: Map(u64, Attachment) = .empty,
    attached_rows: Map(u64, std.ArrayList(u32)) = .empty,
    queue: Ids = .empty,
    /// Rows the current collection would remove, in removal order. Nothing is
    /// staged until the collection is final.
    removed: std.ArrayList(Removed) = .empty,
    removed_ids: IdSet = .empty,

    fn collect(self: *PurgeGraph, work: *Work) !void {
        self.queue.clearRetainingCapacity();
        self.removed.clearRetainingCapacity();
        self.removed_ids.clearRetainingCapacity();
        var entries = self.targets.iterator();
        while (entries.next()) |entry| {
            const target = entry.value_ptr;
            target.count = target.initial + @intFromBool(target.pinned);
            if (target.count == 0) try self.queue.append(work.a(), entry.key_ptr.*);
        }
        var cursor: usize = 0;
        while (cursor < self.queue.items.len) : (cursor += 1) {
            const id = self.queue.items[cursor];
            try self.remove(work, self.targets.get(id).?.row, null);
            if (self.attached_rows.get(id)) |rows|
                for (rows.items) |row| try self.remove(work, row, self.attachments.get(work.o.idAt(work.base, row)).?);
        }
    }

    fn countReferences(self: *PurgeGraph, work: *Work, entry: edit.Entry, attachment: ?Attachment, comptime operation: enum { add, remove }) !void {
        // A mapped item and its annotations share an incoming count. A
        // reference to either keeps the group alive. MappedTo is internal;
        // the other forward references still count and are streamed on removal.
        var refs = Scanner.init(work.o.bytes(work.base, entry));
        while (refs.next()) |id| {
            if (attachment) |map| {
                if (refs.pos > map.start and refs.pos <= map.end) continue;
            }
            const mapped = if (self.attachments.count() == 0) null else self.attachments.get(id);
            const target_id = if (mapped) |map| map.target else id;
            const target = self.targets.getPtr(target_id) orelse continue;
            if (operation == .add) {
                target.count += 1;
            } else {
                target.count -= 1;
                if (target.count == 0) try self.queue.append(work.a(), target_id);
            }
        }
    }

    fn remove(self: *PurgeGraph, work: *Work, row: u32, attachment: ?Attachment) !void {
        const entry = work.o.stagedState(work.base, row).record;
        try self.countReferences(work, entry, attachment, .remove);
        try self.removed.append(work.a(), .{ .row = row });
        try self.removed_ids.put(work.a(), work.o.idAt(work.base, row), {});
    }
};

const Ownership = enum { placement, representation, property, style };
pub const RequiredRelation = struct {
    name: []const u8,
    attribute: []const u8,
    target: []const u8,
    inverse: []const u8,
    ifc2x3_only: bool = false,
};

// Mandatory inverses backed by IfcRelationship records in the supported
// EXPRESS schemas. Each names the forward slot that can satisfy the inverse.
pub const required_relations = [_]RequiredRelation{
    .{ .name = "IFCRELVOIDSELEMENT", .attribute = "RelatedOpeningElement", .target = "IFCFEATUREELEMENTSUBTRACTION", .inverse = "VoidsElements" },
    .{ .name = "IFCRELPROJECTSELEMENT", .attribute = "RelatedFeatureElement", .target = "IFCFEATUREELEMENTADDITION", .inverse = "ProjectsElements" },
    .{ .name = "IFCRELADHERESTOELEMENT", .attribute = "RelatedSurfaceFeatures", .target = "IFCSURFACEFEATURE", .inverse = "AdheresToElement" },
    .{ .name = "IFCRELCONNECTSPORTTOELEMENT", .attribute = "RelatingPort", .target = "IFCPORT", .inverse = "ContainedIn", .ifc2x3_only = true },
    .{ .name = "IFCRELASSIGNSTOGROUP", .attribute = "RelatingGroup", .target = "IFCGROUP", .inverse = "IsGroupedBy", .ifc2x3_only = true },
    .{ .name = "IFCRELASSIGNSTASKS", .attribute = "TimeForTask", .target = "IFCSCHEDULETIMECONTROL", .inverse = "ScheduleTimeControlAssigned", .ifc2x3_only = true },
    .{ .name = "IFCRELCONNECTSSTRUCTURALACTIVITY", .attribute = "RelatedStructuralActivity", .target = "IFCSTRUCTURALACTIVITY", .inverse = "AssignedToStructuralItem", .ifc2x3_only = true },
    .{ .name = "IFCRELCONNECTSSTRUCTURALMEMBER", .attribute = "RelatedStructuralConnection", .target = "IFCSTRUCTURALCONNECTION", .inverse = "ConnectsStructuralMembers" },
    .{ .name = "IFCRELASSOCIATESMATERIAL", .attribute = "RelatingMaterial", .target = "IFCMATERIALUSAGEDEFINITION", .inverse = "AssociatedTo" },
};

// The remaining positive inverse bounds in the supported schemas have
// resource owners that can themselves be collected. The target of Segments
// changes to the IfcSegment supertype in IFC4X3.
pub const required_members = [_]RequiredRelation{
    .{ .name = "IFCCOMPOSITECURVE", .attribute = "Segments", .target = "IFCCOMPOSITECURVESEGMENT", .inverse = "UsingCurves" },
    .{ .name = "IFCMATERIALLAYERSET", .attribute = "MaterialLayers", .target = "IFCMATERIALLAYER", .inverse = "ToMaterialLayerSet" },
    .{ .name = "IFCMATERIALPROFILESET", .attribute = "MaterialProfiles", .target = "IFCMATERIALPROFILE", .inverse = "ToMaterialProfileSet" },
    .{ .name = "IFCMATERIALCONSTITUENTSET", .attribute = "MaterialConstituents", .target = "IFCMATERIALCONSTITUENT", .inverse = "ToMaterialConstituentSet" },
    .{ .name = "IFCPOLYGONALFACESET", .attribute = "Faces", .target = "IFCINDEXEDPOLYGONALFACE", .inverse = "ToFaceSet" },
    .{ .name = "IFCINDEXEDPOLYGONALTEXTUREMAP", .attribute = "TexCoordIndices", .target = "IFCTEXTURECOORDINATEINDICES", .inverse = "ToTexMap" },
    .{ .name = "IFCTABLE", .attribute = "Rows", .target = "IFCTABLEROW", .inverse = "OfTable", .ifc2x3_only = true },
    .{ .name = "IFCANNOTATIONSURFACE", .attribute = "TextureCoordinates", .target = "IFCTEXTURECOORDINATE", .inverse = "AnnotatedSurface", .ifc2x3_only = true },
};
const MemberKey = struct { id: u64, rule: u8 };
/// Which records an operation removes, for member checks before staging.
const Removal = union(enum) {
    /// Already staged: the row is no longer live.
    staged,
    owned: *const Owned,
    purge: *const IdSet,

    fn removes(self: Removal, id: u64) bool {
        return switch (self) {
            .staged => false,
            .owned => |owned| Work.willDelete(owned, id),
            .purge => |ids| ids.contains(id),
        };
    }
};
const Dependent = struct { id: u64, relationship: u64, rule: *const RequiredRelation };
const RelationshipHolders = Map(u64, Ids);

// Count ownership edges once, before any relationship is rewritten. Each
// removed owner consumes its outgoing edges once, even across dependent and
// filling batches. An unselected cycle keeps its own incoming edges.
const PartGraph = struct {
    const Part = struct {
        children: Ids = .empty,
        remaining: usize = 0,
        decomposed: bool = false,
        selected: bool = false,
    };
    nodes: Map(u64, Part) = .empty,

    fn node(self: *PartGraph, allocator: std.mem.Allocator, id: u64) !*Part {
        const slot = try self.nodes.getOrPut(allocator, id);
        if (!slot.found_existing) slot.value_ptr.* = .{};
        return slot.value_ptr;
    }

    fn edge(self: *PartGraph, allocator: std.mem.Allocator, owner: u64, child: u64, decomposition: bool) !void {
        try (try self.node(allocator, owner)).children.append(allocator, child);
        const part = try self.node(allocator, child);
        part.remaining += 1;
        part.decomposed = part.decomposed or decomposition;
    }

    fn init(work: *Work) !PartGraph {
        var graph: PartGraph = .{};
        const schema = work.base.schema;
        const aggregates = schema.entityIndex("IFCRELAGGREGATES").?;
        const nests = schema.entityIndex("IFCRELNESTS").?;
        const port_owner = schema.entityIndex("IFCRELCONNECTSPORTTOELEMENT");
        for (0..edit.reference.bound(work.o)) |i| {
            const state = work.o.stagedState(work.base, @intCast(i));
            if (state != .record) continue;
            const entry = state.record;
            if (entry.type_id == aggregates or entry.type_id == nests) {
                const owner = work.attributeRef(entry, "RelatingObject") orelse return error.AmbiguousParent;
                const col = schema.attrIndex(entry.type_id, "RelatedObjects").?;
                const value = attribute(work.o.bytes(work.base, entry), col) orelse return error.AmbiguousParent;
                var members = try value.refs();
                while (try members.next()) |child| try graph.edge(work.a(), owner, child, true);
            } else if (entry.type_id == port_owner) {
                // A surviving legacy owner protects a nested port. This link
                // alone never opts a port into the parts cascade.
                const owner = work.attributeRef(entry, "RelatedElement") orelse return error.AmbiguousParent;
                const port = work.attributeRef(entry, "RelatingPort") orelse return error.AmbiguousParent;
                try graph.edge(work.a(), owner, port, false);
            }
        }
        return graph;
    }
};

const Owned = struct {
    const Candidate = struct { id: u64, row: u32, kinds: std.EnumSet(Ownership) = .empty, retained: bool = false };
    const Route = struct { row: u32, kind: Ownership };
    const Mapping = struct { target: u64, id: u64 };
    candidates: std.ArrayList(Candidate) = .empty,
    positions: Map(u64, usize) = .empty,
    routes: std.ArrayList(Route) = .empty,
    required_owners: Map(u64, OwnerRequirement) = .empty,
    required_blockers: Map(u64, Ids) = .empty,
    blocking_via: Map(BlockerKey, u64) = .empty,
    attachments: Map(u64, Ids) = .empty,
    annotations: Map(u32, Annotation) = .empty,
    replacements: ?[]const Replacement = null,
    include_mapping_sources: bool = false,

    const Annotation = enum { style, layer, property_relation };
    const BlockerKey = struct { target: u64, holder: u64 };
    const OwnerRequirement = struct {
        former_product: u64,
        attribute: []const u8,
        inverse: []const u8,
        has_product: bool = false,
    };

    fn retain(self: *Owned, id: u64, queue: *Ids, a: std.mem.Allocator) !void {
        const pos = self.positions.get(id) orelse return;
        if (self.candidates.items[pos].retained) return;
        self.candidates.items[pos].retained = true;
        try queue.append(a, id);
    }
};

/// One-pass reverse index over dynamic overlay layers (`delete_cache.delta`,
/// `o.pending.latest`, and hit live bulk batches' intra-batch edges) restricted
/// to a queried target set, so checking holders for N uncovered targets via
/// `delete_cache` stays O(N) total instead of O(N * (|delta| + |pending| + |bulk|)).
const DeleteCacheBatch = struct {
    cache: *delete_index.Cache,
    index: *const delete_index.Index,
    dynamic: Map(u64, std.ArrayList(u32)) = .empty,
    scratch_rows: std.ArrayList(u32) = .empty,

    fn bulkIndexForId(o: *const edit.EditOverlay, id: u64) ?usize {
        var lo: usize = 0;
        var hi = o.bulk_batches.items.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (o.bulk_batches.items[mid].ids.first <= id) lo = mid + 1 else hi = mid;
        }
        if (lo == 0) return null;
        const batch = o.bulk_batches.items[lo - 1];
        return if (id - batch.ids.first < batch.ids.count) lo - 1 else null;
    }

    fn init(o: *edit.EditOverlay, base: edit.Base, targets: *const IdSet, a: std.mem.Allocator) !?DeleteCacheBatch {
        const cache = if (o.delete_cache) |*c| c else return null;
        const index = if (cache.index) |*idx| idx else return null;
        var self: DeleteCacheBatch = .{ .cache = cache, .index = index };
        if (targets.count() == 0) return self;
        const latest = if (o.pending) |*p| &p.latest else null;
        var delta = cache.delta.rows.iterator();
        while (delta.next()) |entry| {
            const row = entry.key_ptr.*;
            if (latest != null and latest.?.contains(row)) continue;
            for (entry.value_ptr.*) |ref_id| {
                if (!targets.contains(ref_id)) continue;
                const list = try self.dynamic.getOrPut(a, ref_id);
                if (!list.found_existing) list.value_ptr.* = .empty;
                if (list.value_ptr.getLastOrNull() != row) try list.value_ptr.append(a, row);
            }
        }
        if (latest) |staged| {
            var it = staged.keyIterator();
            while (it.next()) |row_ptr| {
                const row = row_ptr.*;
                const state = o.stagedState(base, row);
                if (state != .record) continue;
                var refs = Scanner.init(o.bytes(base, state.record));
                while (refs.next()) |ref_id| {
                    if (!targets.contains(ref_id)) continue;
                    const list = try self.dynamic.getOrPut(a, ref_id);
                    if (!list.found_existing) list.value_ptr.* = .empty;
                    if (list.value_ptr.getLastOrNull() != row) try list.value_ptr.append(a, row);
                }
            }
        }
        if (o.bulk_batches.items.len != 0) {
            const hit = try a.alloc(bool, o.bulk_batches.items.len);
            @memset(hit, false);
            var target_it = targets.keyIterator();
            while (target_it.next()) |id_ptr| {
                if (bulkIndexForId(o, id_ptr.*)) |batch_index| hit[batch_index] = true;
            }
            for (o.bulk_batches.items, hit) |batch, is_hit| {
                if (!is_hit or !batch.live) continue;
                for (0..batch.ids.count) |offset| {
                    const row = batch.first_row + @as(u32, @intCast(offset));
                    const state = o.stagedState(base, row);
                    if (state != .record or !o.isBulkConstructed(row, state)) continue;
                    var refs = Scanner.init(o.bytes(base, state.record));
                    while (refs.next()) |ref_id| {
                        if (ref_id < batch.ids.first or ref_id - batch.ids.first >= batch.ids.count) continue;
                        if (!targets.contains(ref_id)) continue;
                        const list = try self.dynamic.getOrPut(a, ref_id);
                        if (!list.found_existing) list.value_ptr.* = .empty;
                        if (list.value_ptr.getLastOrNull() != row) try list.value_ptr.append(a, row);
                    }
                }
            }
        }
        return self;
    }

    fn deinit(self: *DeleteCacheBatch, scratch_alloc: std.mem.Allocator) void {
        self.scratch_rows.deinit(scratch_alloc);
    }

    /// Populates `self.scratch_rows` with unique live holder rows of `target`.
    /// Returns false if `target` cannot be answered by the delete cache.
    fn holderRows(self: *DeleteCacheBatch, o: *edit.EditOverlay, base: edit.Base, target: u64, scratch_alloc: std.mem.Allocator) !bool {
        self.scratch_rows.clearRetainingCapacity();
        const above_base = target > @max(base.store.max_express_id, self.index.highest);
        if (!above_base) {
            const target_row = self.index.rowForId(base, target) orelse return false;
            for (self.index.incoming(target_row)) |row| {
                const state = o.stagedState(base, row);
                if (state == .record and state.record.handle == .base) try self.scratch_rows.append(scratch_alloc, row);
            }
        }
        if (self.dynamic.get(target)) |dyn_rows| {
            try self.scratch_rows.appendSlice(scratch_alloc, dyn_rows.items);
        }
        for (o.bulk_batches.items, 0..) |batch, i| {
            if (!batch.live or !batch.cross_range_refs) continue;
            if (target >= batch.ids.first and target - batch.ids.first < batch.ids.count) continue;
            const edges = if (o.reference_index) |*reference|
                try reference.bulkEdges(o, batch, i)
            else
                try self.cache.bulkEdges(o, batch, i);
            if (edges.len == 0 or target < edges[0].target or target > edges[edges.len - 1].target) continue;
            const start = std.sort.lowerBound(edit.reference.BulkEdge, edges, target, struct {
                fn order(key: u64, edge: edit.reference.BulkEdge) std.math.Order {
                    return std.math.order(key, edge.target);
                }
            }.order);
            for (edges[start..]) |edge| {
                if (edge.target != target) break;
                const state = o.stagedState(base, edge.row);
                if (state == .record and o.isBulkConstructed(edge.row, state))
                    try self.scratch_rows.append(scratch_alloc, edge.row);
            }
        }
        wasm_sort.sortUnstable(u32, self.scratch_rows.items, {}, std.sort.asc(u32));
        var unique: usize = 0;
        for (self.scratch_rows.items) |row| {
            if (unique == 0 or self.scratch_rows.items[unique - 1] != row) {
                self.scratch_rows.items[unique] = row;
                unique += 1;
            }
        }
        self.scratch_rows.items.len = unique;
        return true;
    }
};

const DisconnectedWallEnd = struct { wall_id: u64, is_end: bool };

const Work = struct {
    o: *edit.EditOverlay,
    base: edit.Base,
    arena: std.heap.ArenaAllocator,
    dependents: std.ArrayList(Dependent) = .empty,
    removed_boundaries: std.ArrayList(RemovedMember) = .empty,
    disconnected_wall_ends: std.ArrayList(DisconnectedWallEnd) = .empty,
    fillings: Ids = .empty,
    seen_fillings: IdSet = .empty,
    member_rules_by_type: []u16 = &.{},
    lost_members: Map(MemberKey, u64) = .empty,
    scanned_targets: IdSet = .empty,
    scanned_holders: std.ArrayList(u32) = .empty,
    dry_run: bool,
    report_retained: bool = false,
    retained: IdSet = .empty,
    part_candidates: ?IdSet = null,
    parts: ?PartGraph = null,
    before_commit: ?BeforeCommit = null,
    next_id: u64,
    first_id: ?u64,
    ids_exhausted: bool,
    /// Staged into the caller's transaction from this change (null: own transaction).
    staged_from: ?usize = null,

    fn begin(o: *edit.EditOverlay, base: edit.Base, dry_run: bool, staged: bool) !Work {
        if (!base.schemaBound()) return error.SchemaRequired;
        if (o.base_rows != base.store.count()) return error.BaseMismatch;
        if (staged and dry_run) return error.InvalidArgument;
        const staged_from: ?usize = if (staged) (o.pending orelse return error.NoTransaction).changes.items.len else null;
        if (!staged) try o.begin();
        o.complete_delete_refusal = true;
        return .{ .o = o, .base = base, .arena = .init(o.allocator), .dry_run = dry_run, .next_id = o.next_id, .first_id = o.first_new_id, .ids_exhausted = o.ids_exhausted, .staged_from = staged_from };
    }

    fn deinit(self: *Work) void {
        if (self.staged_from == null) self.o.abort();
        self.o.complete_delete_refusal = false;
        if (self.dry_run) {
            // Reported creation IDs are provisional until a matching commit.
            self.o.next_id = self.next_id;
            self.o.first_new_id = self.first_id;
            self.o.ids_exhausted = self.ids_exhausted;
        }
        self.arena.deinit();
    }

    fn finish(self: *Work, allocator: std.mem.Allocator) !Result {
        const pending = &self.o.pending.?;
        var removed: Ids = .empty;
        var updated: Ids = .empty;
        var creations: std.ArrayList(Result.Created) = .empty;
        var seen: IdSet = .empty;
        for (pending.changes.items[self.staged_from orelse 0 ..]) |change| {
            const first = try seen.getOrPut(self.a(), change.entity);
            if (first.found_existing) continue;
            const state = self.o.stagedState(self.base, change.row);
            if (change.operation == .create) {
                if (state == .record) {
                    if (edit.reference.globalId(self.base, state.record, self.o.bytes(self.base, state.record))) |global_id| {
                        try creations.append(self.a(), .{ .id = change.entity, .global_id = global_id });
                    } else {
                        // Non-IfcRoot created records (e.g. copy-on-write geometry/styles) are
                        // still in summary.touched_ids; count them in `updated` so BeforeCommit
                        // hooks sizing touched buffers by removed + updated + created stay exact.
                        try updated.append(self.a(), change.entity);
                    }
                } else {
                    try removed.append(self.a(), change.entity);
                }
            } else if (state == .record) {
                try updated.append(self.a(), change.entity);
            } else try removed.append(self.a(), change.entity);
        }
        const ids = try allocator.dupe(u64, removed.items);
        errdefer allocator.free(ids);
        const updated_ids = try allocator.dupe(u64, updated.items);
        errdefer allocator.free(updated_ids);
        const created = try allocator.dupe(Result.Created, creations.items);
        errdefer allocator.free(created);
        var retained: Ids = .empty;
        var retained_keys = self.retained.keyIterator();
        while (retained_keys.next()) |id| {
            if (try checks.rowForId(self.o, self.base, id.*) != null) try retained.append(self.a(), id.*);
        }
        const retained_ids = try allocator.dupe(u64, retained.items);
        errdefer allocator.free(retained_ids);
        // A later batch (including a required inverse cascade) may have
        // removed a part after its owner's relationship was detached.
        var parts: Ids = .empty;
        if (self.part_candidates) |*candidates| {
            var keys = candidates.keyIterator();
            while (keys.next()) |id| {
                const row = (try checks.rowForId(self.o, self.base, id.*)) orelse continue;
                if (self.isA(self.o.stagedState(self.base, row).record.type_id, "IFCPRODUCT"))
                    try parts.append(self.a(), id.*);
            }
        }
        const surviving_part_ids = try allocator.dupe(u64, parts.items);
        errdefer allocator.free(surviving_part_ids);
        wasm_sort.sortUnstable(u64, surviving_part_ids, {}, std.sort.asc(u64));
        wasm_sort.sortUnstable(u64, retained_ids, {}, std.sort.asc(u64));
        wasm_sort.sortUnstable(u64, ids, {}, std.sort.asc(u64));
        wasm_sort.sortUnstable(u64, updated_ids, {}, std.sort.asc(u64));
        wasm_sort.sortUnstable(Result.Created, created, {}, struct {
            fn lessThan(_: void, left: Result.Created, right: Result.Created) bool {
                return left.id < right.id;
            }
        }.lessThan);
        const scanned: ?delete_check.HolderScan = if (self.scanned_targets.count() == 0) null else .{ .targets = &self.scanned_targets, .rows = self.scanned_holders.items };
        const summary: ?edit.Summary = if (self.staged_from != null) null else if (self.dry_run) blk: {
            try self.o.checkStagedWithHolderScan(self.base, scanned);
            break :blk null;
        } else blk: {
            if (self.before_commit) |hook| try hook.run(hook.context, ids, updated_ids, created);
            break :blk try self.o.commitWithHolderScan(self.base, scanned);
        };
        return .{
            .removed_ids = ids,
            .updated_ids = updated_ids,
            .created = created,
            .retained_ids = retained_ids,
            .surviving_part_ids = surviving_part_ids,
            .revision = if (summary) |committed| committed.revision else self.o.revision,
            .summary = summary,
        };
    }

    fn a(self: *Work) std.mem.Allocator {
        return self.arena.allocator();
    }

    fn isA(self: *const Work, actual: u16, name: []const u8) bool {
        return actual != edit.unknown_type and self.base.schema.isA(actual, self.base.schema.entityIndex(name) orelse return false);
    }

    fn fail(self: *Work, id: u64, err: anyerror, reason: checks.Reason, expected: ?[]const u8) anyerror {
        self.o.last_write_failure = .{ .entity = id, .cause = err, .reason = reason, .expected_type = expected };
        return err;
    }

    fn requireType(self: *Work, id: u64, expected: []const u8, err: anyerror) !u32 {
        const row = try props.rowFor(self.o, self.base, id);
        const actual = self.o.stagedState(self.base, row).record.type_id;
        checks.requireEditableType(self.base, actual) catch |failure| {
            self.o.last_write_failure = .{ .entity = id, .reason = .entity_not_editable, .entity_type = self.base.store.opaqueTypeName(actual) };
            return failure;
        };
        if (!self.isA(actual, expected)) {
            const failure = self.fail(id, err, .wrong_entity_type, expected);
            self.o.last_write_failure.?.entity_type = if (actual == edit.unknown_type) null else self.base.schema.entityName(actual);
            return failure;
        }
        return row;
    }

    fn requireRelationship(self: *Work, id: u64) !u32 {
        const row = try props.rowFor(self.o, self.base, id);
        const actual = self.o.stagedState(self.base, row).record.type_id;
        checks.requireEditableType(self.base, actual) catch |failure| {
            self.o.last_write_failure = .{ .entity = id, .reason = .entity_not_editable, .entity_type = self.base.store.opaqueTypeName(actual) };
            return failure;
        };
        if (!self.isA(actual, "IFCRELATIONSHIP") and
            !self.isA(actual, "IFCRESOURCELEVELRELATIONSHIP") and
            !self.isA(actual, "IFCDOCUMENTINFORMATIONRELATIONSHIP"))
        {
            const failure = self.fail(id, error.NotRelationship, .wrong_entity_type, "IFCRELATIONSHIP");
            self.o.last_write_failure.?.entity_type = if (actual == edit.unknown_type) null else self.base.schema.entityName(actual);
            return failure;
        }
        return row;
    }

    fn delete(self: *Work, row: u32) !void {
        try self.o.delete(self.base, row);
    }

    fn set(self: *Work, row: u32, col: u32, value: Value) !void {
        try self.o.setAttribute(self.base, self.o.idAt(self.base, row), col, value);
    }

    fn relationshipHolders(self: *Work, id: u64) ![]u64 {
        if (self.o.hasIndexedReferenceHolders(self.base, id)) return self.o.referenceHolders(self.base, id, self.a());
        var targets: RelationshipHolders = .empty;
        try targets.put(self.a(), id, .empty);
        try self.scanRelationshipHolders(&targets);
        return targets.get(id).?.items;
    }

    fn nonSpatialProduct(self: *Work, id: u64) !bool {
        const row = try props.rowFor(self.o, self.base, id);
        const actual = self.o.stagedState(self.base, row).record.type_id;
        return self.isA(actual, "IFCPRODUCT") and
            !self.isA(actual, if (self.base.schema == .ifc2x3) "IFCSPATIALSTRUCTUREELEMENT" else "IFCSPATIALELEMENT");
    }

    fn includeParts(self: *Work, ids: []const u64, targets: *RelationshipHolders) ![]const u64 {
        const graph = if (self.parts) |*graph| graph else return ids;
        var queue: Ids = .empty;
        try queue.appendSlice(self.a(), ids);
        for (ids) |id| {
            if (graph.nodes.getPtr(id)) |node| node.selected = true;
        }
        var cursor: usize = 0;
        while (cursor < queue.items.len) : (cursor += 1) {
            const id = queue.items[cursor];
            const owner = graph.nodes.getPtr(id) orelse continue;
            if (owner.children.items.len == 0 or !try self.nonSpatialProduct(id)) continue;
            for (owner.children.items) |child| {
                const part = graph.nodes.getPtr(child).?;
                part.remaining -= 1;
                if (part.remaining != 0 or part.selected or !part.decomposed or !try self.nonSpatialProduct(child)) continue;
                part.selected = true;
                try queue.append(self.a(), child);
                try targets.put(self.a(), child, .empty);
            }
        }
        return queue.items;
    }

    fn gatherRelationshipHolders(self: *Work, targets: *RelationshipHolders) !void {
        var uncovered: RelationshipHolders = .empty;
        var entries = targets.iterator();
        while (entries.next()) |entry| {
            const id = entry.key_ptr.*;
            if (self.o.hasIndexedReferenceHolders(self.base, id)) {
                entry.value_ptr.items = try self.o.referenceHolders(self.base, id, self.a());
            } else try uncovered.put(self.a(), id, .empty);
        }
        try self.scanRelationshipHolders(&uncovered);
        entries = uncovered.iterator();
        while (entries.next()) |entry|
            targets.getPtr(entry.key_ptr.*).?.* = entry.value_ptr.*;
    }

    fn scanRelationshipHolders(self: *Work, targets: *RelationshipHolders) !void {
        if (targets.count() == 0) return;
        // Only relationships can be edited here. The final delete guard still
        // checks every surviving holder, including unknown and non-relationship rows.
        const root = self.base.schema.entityIndex("IFCRELATIONSHIP").?;
        for (0..edit.reference.bound(self.o)) |i| {
            const row: u32 = @intCast(i);
            const state = self.o.stagedState(self.base, row);
            if (state != .record or state.record.type_id == edit.unknown_type or !self.base.schema.isA(state.record.type_id, root)) continue;
            const holder = self.o.idAt(self.base, row);
            var refs = Scanner.init(self.o.bytes(self.base, state.record));
            while (refs.next()) |target| if (targets.getPtr(target)) |rows| {
                if (rows.getLastOrNull() != holder) try rows.append(self.a(), holder);
            };
        }
        var lists = targets.valueIterator();
        while (lists.next()) |rows| wasm_sort.sortUnstable(u64, rows.items, {}, std.sort.asc(u64));
    }

    const RemovedMember = struct { id: u64, type_id: u16 };
    const RelationshipBatch = struct {
        row: u32,
        members: std.ArrayList(RemovedMember) = .empty,
    };

    fn removeEntities(self: *Work, ids: []const u64, options: ProductOptions, owned: *Owned, holders: *const RelationshipHolders) !void {
        if (ids.len == 0) return;
        var rel_batches: Map(u32, usize) = .empty;
        var rel_list: std.ArrayList(RelationshipBatch) = .empty;
        var rows_to_delete: std.ArrayList(u32) = .empty;
        try rows_to_delete.ensureTotalCapacity(self.a(), ids.len);
        for (ids) |id| {
            const row = try props.rowFor(self.o, self.base, id);
            const entry = self.o.stagedState(self.base, row).record;
            if (options.placement) try self.addAttribute(owned, entry, "ObjectPlacement", .placement);
            if (options.representation) try self.addAttribute(owned, entry, "Representation", .representation);
            if (self.isA(entry.type_id, "IFCPRODUCT")) {
                try self.requireProductOwner(owned, entry, id, "Representation", "IFCPRODUCTDEFINITIONSHAPE", "ShapeOfProduct");
                if (self.base.schema == .ifc2x3)
                    try self.requireProductOwner(owned, entry, id, "ObjectPlacement", "IFCOBJECTPLACEMENT", "PlacesObject");
            }
            if (options.relationships) for (holders.get(id).?.items) |holder| {
                if (holder == id) continue;
                const rel = (try checks.rowForId(self.o, self.base, holder)) orelse continue;
                const record = self.o.stagedState(self.base, rel).record;
                if (!self.isA(record.type_id, "IFCRELATIONSHIP")) continue;
                const slot = try rel_batches.getOrPut(self.a(), rel);
                if (!slot.found_existing) {
                    slot.value_ptr.* = rel_list.items.len;
                    try rel_list.append(self.a(), .{ .row = rel });
                }
                try rel_list.items[slot.value_ptr.*].members.append(self.a(), .{ .id = id, .type_id = entry.type_id });
            };
            rows_to_delete.appendAssumeCapacity(row);
        }
        // Rewrite each affected relationship at most once for the whole batch.
        for (rel_list.items) |*batch| {
            const rel = batch.row;
            const state = self.o.stagedState(self.base, rel);
            if (state != .record) continue;
            const record = state.record;
            const change = try self.detachMany(rel, batch.members.items);
            if (change == .removed and self.isA(record.type_id, "IFCRELCONNECTSPATHELEMENTS")) {
                const relating = self.attributeRef(record, "RelatingElement") orelse 0;
                const related = self.attributeRef(record, "RelatedElement") orelse 0;
                const rel_bytes = self.o.bytes(self.base, record);
                for ([_]struct { partner: u64, slot: u32 }{
                    .{ .partner = relating, .slot = 10 },
                    .{ .partner = related, .slot = 9 },
                }) |side| {
                    if (side.partner == 0) continue;
                    const removed_side = for (batch.members.items) |member| {
                        if (member.id == side.partner) break true;
                    } else false;
                    if (removed_side) continue;
                    if (attribute(rel_bytes, side.slot)) |conn_type| {
                        if (conn_type.kind == .enum_) {
                            if (std.ascii.eqlIgnoreCase(conn_type.payload, "ATSTART")) {
                                try self.disconnected_wall_ends.append(self.a(), .{ .wall_id = side.partner, .is_end = false });
                            } else if (std.ascii.eqlIgnoreCase(conn_type.payload, "ATEND")) {
                                try self.disconnected_wall_ends.append(self.a(), .{ .wall_id = side.partner, .is_end = true });
                            }
                        }
                    }
                }
            }
            if (change == .removed and self.isA(record.type_id, "IFCRELFILLSELEMENT")) {
                if (self.attributeRef(record, "RelatingOpeningElement")) |opening| {
                    const matched = for (batch.members.items) |member| {
                        if (member.id == opening) break true;
                    } else false;
                    if (matched) if (self.attributeRef(record, "RelatedBuildingElement")) |filling| {
                        if (!(try self.seen_fillings.getOrPut(self.a(), filling)).found_existing)
                            try self.fillings.append(self.a(), filling);
                    };
                }
            }
            if (change == .removed and options.property_sets and self.isA(record.type_id, "IFCRELDEFINESBYPROPERTIES"))
                try self.addAttribute(owned, record, "RelatingPropertyDefinition", .property);
            if (change != .none and self.report_retained) {
                for ([_][2][]const u8{
                    .{ "IFCRELDEFINESBYPROPERTIES", "RelatingPropertyDefinition" },
                    .{ "IFCRELDEFINESBYTYPE", "RelatingType" },
                    .{ "IFCRELASSOCIATESMATERIAL", "RelatingMaterial" },
                }) |path| {
                    if (!self.isA(record.type_id, path[0])) continue;
                    const col = self.base.schema.attrIndex(record.type_id, path[1]).?;
                    if (edit.EditOverlay.attr(self.o.bytes(self.base, record), col)) |raw| {
                        var refs = Scanner.initFragment(raw);
                        while (refs.next()) |definition| try self.retained.put(self.a(), definition, {});
                    }
                }
            }
        }
        for (rows_to_delete.items) |row| try self.delete(row);
    }

    fn squareDisconnectedWallEnds(self: *Work) !void {
        for (self.disconnected_wall_ends.items) |item| {
            try self.squareWallEndIfSkewed(item.wall_id, item.is_end);
        }
    }

    fn readPoint2d(self: *const Work, pt_id: u64) ?[2]f64 {
        const row = (checks.rowForId(self.o, self.base, pt_id) catch return null) orelse return null;
        const state = self.o.stagedState(self.base, row);
        if (state != .record or !self.isA(state.record.type_id, "IFCCARTESIANPOINT")) return null;
        const coords = attribute(self.o.bytes(self.base, state.record), 0) orelse return null;
        if (coords.kind != .list or coords.childCount() != 2) return null;
        const c0 = coords.child(0) orelse return null;
        const c1 = coords.child(1) orelse return null;
        const x: f64 = switch (c0.kind) {
            .real => c0.real,
            .integer => @floatFromInt(c0.integer),
            else => return null,
        };
        const y: f64 = switch (c1.kind) {
            .real => c1.real,
            .integer => @floatFromInt(c1.integer),
            else => return null,
        };
        if (!std.math.isFinite(x) or !std.math.isFinite(y)) return null;
        return .{ x, y };
    }

    fn isPrivateTo(self: *Work, target_id: u64, owner_id: u64) !bool {
        for (try self.o.referenceHolders(self.base, target_id, self.a())) |holder| {
            if (holder == owner_id) continue;
            const row = (try checks.rowForId(self.o, self.base, holder)) orelse continue;
            const state = self.o.stagedState(self.base, row);
            if (state != .record) continue;
            if (self.isA(state.record.type_id, "IFCSTYLEDITEM") or self.isA(state.record.type_id, "IFCPRESENTATIONLAYERASSIGNMENT")) continue;
            return false;
        }
        return true;
    }

    fn optionalString(self: *Work, attr: ?lazy.Value) !Value {
        const val = attr orelse return .omitted;
        if (val.kind != .string) return .omitted;
        return .{ .string = lazy.decodeString(val.payload, try self.a().alloc(u8, val.payload.len)) };
    }

    fn cloneStylesForItem(self: *Work, old_item: u64, new_item: u64) !void {
        if (new_item == old_item) return;
        const holders = try self.o.referenceHolders(self.base, old_item, self.a());
        for (holders) |holder| {
            const row = (try checks.rowForId(self.o, self.base, holder)) orelse continue;
            const state = self.o.stagedState(self.base, row);
            if (state != .record or !self.isA(state.record.type_id, "IFCSTYLEDITEM")) continue;
            const type_name = self.base.schema.entityName(state.record.type_id);
            const raw = self.o.bytes(self.base, state.record);
            const item_attr = attribute(raw, 0) orelse continue;
            if (item_attr.kind != .ref or item_attr.ref != old_item) continue;
            const styles_attr = attribute(raw, 1) orelse continue;
            const style_ids = try self.refList(styles_attr);
            if (style_ids.len == 0) continue;
            const style_vals = try self.a().alloc(Value, style_ids.len);
            for (style_ids, style_vals) |sid, *slot| slot.* = .{ .ref = sid };
            const name_val = try self.optionalString(attribute(raw, 2));
            _ = try self.o.createTyped(self.base, type_name, &.{
                .{ .ref = new_item },
                .{ .list = style_vals },
                name_val,
            });
        }
    }

    fn assignLayersForItem(self: *Work, old_id: u64, new_id: u64) !void {
        if (new_id == old_id) return;
        const holders = try self.o.referenceHolders(self.base, old_id, self.a());
        for (holders) |holder| {
            const row = (try checks.rowForId(self.o, self.base, holder)) orelse continue;
            const state = self.o.stagedState(self.base, row);
            if (state != .record or !self.isA(state.record.type_id, "IFCPRESENTATIONLAYERASSIGNMENT")) continue;
            const raw = self.o.bytes(self.base, state.record);
            const assigned_attr = attribute(raw, 2) orelse continue;
            const assigned_ids = try self.refList(assigned_attr);
            if (std.mem.indexOfScalar(u64, assigned_ids, old_id) == null) continue;
            if (std.mem.indexOfScalar(u64, assigned_ids, new_id) != null) continue;
            const next_vals = try self.a().alloc(Value, assigned_ids.len + 1);
            for (assigned_ids, 0..) |aid, idx| next_vals[idx] = .{ .ref = aid };
            next_vals[assigned_ids.len] = .{ .ref = new_id };
            try self.o.setAttribute(self.base, holder, 2, .{ .list = next_vals });
        }
    }

    fn cloneShapeModel(self: *Work, rep_id: u64) !u64 {
        const row = (try checks.rowForId(self.o, self.base, rep_id)) orelse return rep_id;
        const st = self.o.stagedState(self.base, row);
        // Clone all IfcShapeModel subtypes (IfcShapeRepresentation, IfcTopologyRepresentation, ...)
        // to satisfy IFC IfcShapeModel.WR11 (each belongs to at most one IfcProductDefinitionShape).
        if (st != .record or !self.isA(st.record.type_id, "IFCSHAPEMODEL")) return rep_id;
        const type_name = self.base.schema.entityName(st.record.type_id);
        const raw = self.o.bytes(self.base, st.record);
        const ctx_attr = attribute(raw, 0) orelse return rep_id;
        if (ctx_attr.kind != .ref) return rep_id;
        const id_val = try self.optionalString(attribute(raw, 1));
        const typ_val = try self.optionalString(attribute(raw, 2));
        const items_attr = attribute(raw, 3) orelse return rep_id;
        const item_ids = try self.refList(items_attr);
        const item_vals = try self.a().alloc(Value, item_ids.len);
        for (item_ids, item_vals) |iid, *slot| slot.* = .{ .ref = iid };
        const cloned = try self.o.createTyped(self.base, type_name, &.{
            .{ .ref = ctx_attr.ref },
            id_val,
            typ_val,
            .{ .list = item_vals },
        });
        try self.assignLayersForItem(rep_id, cloned);
        return cloned;
    }

    fn squareWallEndIfSkewed(self: *Work, wall_id: u64, is_end: bool) !void {
        const wall_row = (try checks.rowForId(self.o, self.base, wall_id)) orelse return;
        const wall_state = self.o.stagedState(self.base, wall_row);
        if (wall_state != .record or !self.isA(wall_state.record.type_id, "IFCWALL")) return;
        const pds_id = self.attributeRef(wall_state.record, "Representation") orelse return;
        const pds_row = (try checks.rowForId(self.o, self.base, pds_id)) orelse return;
        const pds_state = self.o.stagedState(self.base, pds_row);
        if (pds_state != .record) return;
        const pds_private = try self.isPrivateTo(pds_id, wall_id);
        const pds_bytes = self.o.bytes(self.base, pds_state.record);
        const pds_name_val = try self.optionalString(attribute(pds_bytes, 0));
        const pds_desc_val = try self.optionalString(attribute(pds_bytes, 1));
        const reps_raw = attribute(pds_bytes, 2) orelse return;
        const reps = try self.refList(reps_raw);
        var body_rep: u64 = 0;
        var body_rep_idx: usize = 0;
        for (reps, 0..) |rep_id, idx| {
            const rep_row = (try checks.rowForId(self.o, self.base, rep_id)) orelse continue;
            const rep_state = self.o.stagedState(self.base, rep_row);
            if (rep_state != .record or !self.isA(rep_state.record.type_id, "IFCSHAPEREPRESENTATION")) continue;
            const ident = attribute(self.o.bytes(self.base, rep_state.record), 1) orelse continue;
            if (ident.kind == .string and std.ascii.eqlIgnoreCase(ident.payload, "Body")) {
                body_rep = rep_id;
                body_rep_idx = idx;
                break;
            }
        }
        if (body_rep == 0) return;
        const body_private = pds_private and try self.isPrivateTo(body_rep, pds_id);
        const body_row = (try checks.rowForId(self.o, self.base, body_rep)) orelse return;
        const body_state = self.o.stagedState(self.base, body_row);
        if (body_state != .record) return;
        const body_bytes = self.o.bytes(self.base, body_state.record);
        const body_ctx_attr = attribute(body_bytes, 0) orelse return;
        if (body_ctx_attr.kind != .ref) return;
        const body_ctx_ref = body_ctx_attr.ref;
        const items_raw = attribute(body_bytes, 3) orelse return;
        const items = try self.refList(items_raw);
        if (items.len != 1) return;
        var parent_item: u64 = body_rep;
        var solid_id = items[0];
        var clip_ids: [3]u64 = undefined;
        var clip_halves: [3]u64 = undefined;
        var clip_priv: [3]bool = undefined;
        var clip_depth: usize = 0;
        var chain_private = body_private;
        while (clip_depth < 3) : (clip_depth += 1) {
            const srow = (try checks.rowForId(self.o, self.base, solid_id)) orelse return;
            const sstate = self.o.stagedState(self.base, srow);
            if (sstate != .record) return;
            if (!self.isA(sstate.record.type_id, "IFCBOOLEANCLIPPINGRESULT")) break;
            const c_priv = chain_private and try self.isPrivateTo(solid_id, parent_item);
            const first_attr = attribute(self.o.bytes(self.base, sstate.record), 1) orelse return;
            const second_attr = attribute(self.o.bytes(self.base, sstate.record), 2) orelse return;
            if (first_attr.kind != .ref or second_attr.kind != .ref) return;
            clip_ids[clip_depth] = solid_id;
            clip_halves[clip_depth] = second_attr.ref;
            clip_priv[clip_depth] = c_priv;
            chain_private = c_priv;
            parent_item = solid_id;
            solid_id = first_attr.ref;
        }
        const solid_row = (try checks.rowForId(self.o, self.base, solid_id)) orelse return;
        const solid_state = self.o.stagedState(self.base, solid_row);
        if (solid_state != .record or !self.isA(solid_state.record.type_id, "IFCEXTRUDEDAREASOLID")) return;
        const solid_private = chain_private and try self.isPrivateTo(solid_id, parent_item);
        const solid_bytes = self.o.bytes(self.base, solid_state.record);
        const prof_attr = attribute(solid_bytes, 0) orelse return;
        if (prof_attr.kind != .ref) return;
        // Extract all solid fields before any overlay mutation so no record slice
        // is retained across createTyped/setAttribute calls.
        const pos_attr = attribute(solid_bytes, 1) orelse return;
        const dir_attr = attribute(solid_bytes, 2) orelse return;
        const depth_attr = attribute(solid_bytes, 3) orelse return;
        const solid_depth: f64 = switch (depth_attr.kind) {
            .real => depth_attr.real,
            .integer => @floatFromInt(depth_attr.integer),
            else => return,
        };
        if (!std.math.isFinite(solid_depth)) return;
        const solid_pos_val: Value = if (pos_attr.kind == .ref) .{ .ref = pos_attr.ref } else .omitted;
        if (dir_attr.kind != .ref) return;
        const solid_dir_ref = dir_attr.ref;

        const prof_id = prof_attr.ref;
        const prof_row = (try checks.rowForId(self.o, self.base, prof_id)) orelse return;
        const prof_state = self.o.stagedState(self.base, prof_row);
        if (prof_state != .record or !self.isA(prof_state.record.type_id, "IFCARBITRARYCLOSEDPROFILEDEF")) return;
        const prof_private = solid_private and try self.isPrivateTo(prof_id, solid_id);
        const prof_bytes = self.o.bytes(self.base, prof_state.record);
        const prof_type: []const u8 = if (attribute(prof_bytes, 0)) |pt_attr|
            (if (pt_attr.kind == .enum_ and std.ascii.eqlIgnoreCase(pt_attr.payload, "CURVE")) "CURVE" else "AREA")
        else
            "AREA";
        const prof_name_val = try self.optionalString(attribute(prof_bytes, 1));
        const prof_with_voids = self.isA(prof_state.record.type_id, "IFCARBITRARYPROFILEDEFWITHVOIDS");
        var prof_inner_vals: []Value = &.{};
        if (prof_with_voids) {
            const inner_attr = attribute(prof_bytes, 3) orelse return;
            const inner_ids = try self.refList(inner_attr);
            if (inner_ids.len == 0) return;
            prof_inner_vals = try self.a().alloc(Value, inner_ids.len);
            for (inner_ids, prof_inner_vals) |iid, *slot| slot.* = .{ .ref = iid };
        }
        const curve_attr = attribute(prof_bytes, 2) orelse return;
        if (curve_attr.kind != .ref) return;
        const poly_id = curve_attr.ref;
        const poly_row = (try checks.rowForId(self.o, self.base, poly_id)) orelse return;
        const poly_state = self.o.stagedState(self.base, poly_row);
        if (poly_state != .record or !self.isA(poly_state.record.type_id, "IFCPOLYLINE")) return;
        const poly_private = prof_private and try self.isPrivateTo(poly_id, prof_id);
        const pt_list_raw = attribute(self.o.bytes(self.base, poly_state.record), 0) orelse return;
        const pt_ids = try self.refList(pt_list_raw);
        if (pt_ids.len != 5) return;
        if (pt_ids[0] != pt_ids[4]) return;
        var pts: [4][2]f64 = undefined;
        for (0..4) |k| {
            pts[k] = self.readPoint2d(pt_ids[k]) orelse return;
        }
        // Match bim_common.readRect's 2-row trapezoid layout.
        const k0: usize = if (@abs(pts[0][1] - pts[1][1]) <= 1e-9) 0 else 1;
        var idx_a = k0;
        var idx_b = k0 + 1;
        var idx_d = (k0 + 3) % 4;
        var idx_e = (k0 + 2) % 4;
        if (@abs(pts[idx_a][1] - pts[idx_b][1]) > 1e-9 or @abs(pts[idx_d][1] - pts[idx_e][1]) > 1e-9) return;
        if (pts[idx_a][1] > pts[idx_d][1]) {
            std.mem.swap(usize, &idx_a, &idx_d);
            std.mem.swap(usize, &idx_b, &idx_e);
        }
        if (pts[idx_a][0] > pts[idx_b][0]) {
            std.mem.swap(usize, &idx_a, &idx_b);
            std.mem.swap(usize, &idx_d, &idx_e);
        }
        if (pts[idx_a][0] >= pts[idx_b][0] or pts[idx_d][0] >= pts[idx_e][0] or @abs(pts[idx_a][1] - pts[idx_d][1]) <= 1e-9) return;
        const pair = if (is_end) [2]usize{ idx_b, idx_e } else [2]usize{ idx_a, idx_d };
        const x0 = pts[pair[0]][0];
        const x1 = pts[pair[1]][0];
        if (@abs(x1 - x0) <= 1e-9) return;
        const mid = (x0 + x1) / 2;

        // All validation passed; begin mutations / copy-on-write cloning.
        var poly_ids: [5]Value = undefined;
        for (0..5) |p| poly_ids[p] = .{ .ref = pt_ids[p] };
        var poly_changed = false;
        for (pair) |slot| {
            const pid = pt_ids[slot];
            const y = pts[slot][1];
            const coords = [_]Value{ .{ .real64 = mid }, .{ .real64 = y } };
            const private_pt = poly_private and try self.isPrivateTo(pid, poly_id);
            if (private_pt) {
                try self.o.setAttribute(self.base, pid, 0, .{ .list = &coords });
            } else {
                const new_pt = try self.o.createTyped(self.base, "IFCCARTESIANPOINT", &.{.{ .list = &coords }});
                try self.cloneStylesForItem(pid, new_pt);
                try self.assignLayersForItem(pid, new_pt);
                poly_ids[slot] = .{ .ref = new_pt };
                if (slot == 0) poly_ids[4] = .{ .ref = new_pt };
                poly_changed = true;
            }
        }
        const new_poly: u64 = if (poly_private) blk: {
            if (poly_changed) try self.o.setAttribute(self.base, poly_id, 0, .{ .list = &poly_ids });
            break :blk poly_id;
        } else blk: {
            const created = try self.o.createTyped(self.base, "IFCPOLYLINE", &.{.{ .list = &poly_ids }});
            try self.cloneStylesForItem(poly_id, created);
            try self.assignLayersForItem(poly_id, created);
            break :blk created;
        };

        const new_prof: u64 = if (prof_private) blk: {
            if (new_poly != poly_id) try self.o.setAttribute(self.base, prof_id, 2, .{ .ref = new_poly });
            break :blk prof_id;
        } else if (prof_with_voids)
            try self.o.createTyped(self.base, "IFCARBITRARYPROFILEDEFWITHVOIDS", &.{ .{ .enumeration = prof_type }, prof_name_val, .{ .ref = new_poly }, .{ .list = prof_inner_vals } })
        else
            try self.o.createTyped(self.base, "IFCARBITRARYCLOSEDPROFILEDEF", &.{ .{ .enumeration = prof_type }, prof_name_val, .{ .ref = new_poly } });

        var new_item: u64 = if (solid_private) blk: {
            if (new_prof != prof_id) try self.o.setAttribute(self.base, solid_id, 0, .{ .ref = new_prof });
            break :blk solid_id;
        } else blk: {
            const created = try self.o.createTyped(self.base, "IFCEXTRUDEDAREASOLID", &.{ .{ .ref = new_prof }, solid_pos_val, .{ .ref = solid_dir_ref }, .{ .real64 = solid_depth } });
            try self.cloneStylesForItem(solid_id, created);
            try self.assignLayersForItem(solid_id, created);
            break :blk created;
        };

        // Re-wrap or update clipping chain from innermost to outermost.
        var prev_child: u64 = solid_id;
        var k: usize = clip_depth;
        while (k > 0) {
            k -= 1;
            if (clip_priv[k]) {
                if (new_item != prev_child) try self.o.setAttribute(self.base, clip_ids[k], 1, .{ .ref = new_item });
                new_item = clip_ids[k];
            } else {
                const created = try self.o.createTyped(self.base, "IFCBOOLEANCLIPPINGRESULT", &.{ .{ .enumeration = "DIFFERENCE" }, .{ .ref = new_item }, .{ .ref = clip_halves[k] } });
                try self.cloneStylesForItem(clip_ids[k], created);
                try self.assignLayersForItem(clip_ids[k], created);
                new_item = created;
            }
            prev_child = clip_ids[k];
        }

        const new_body: u64 = if (body_private) blk: {
            if (new_item != items[0]) try self.o.setAttribute(self.base, body_rep, 3, .{ .list = &.{.{ .ref = new_item }} });
            break :blk body_rep;
        } else blk: {
            const rep_type: []const u8 = if (clip_depth > 0) "Clipping" else "SweptSolid";
            const created = try self.o.createTyped(self.base, "IFCSHAPEREPRESENTATION", &.{ .{ .ref = body_ctx_ref }, .{ .string = "Body" }, .{ .string = rep_type }, .{ .list = &.{.{ .ref = new_item }} } });
            try self.assignLayersForItem(body_rep, created);
            break :blk created;
        };

        if (pds_private) {
            if (new_body != body_rep) {
                const new_reps = try self.a().alloc(Value, reps.len);
                for (reps, new_reps, 0..) |rid, *slot, idx| slot.* = .{ .ref = if (idx == body_rep_idx) new_body else rid };
                try self.o.setAttribute(self.base, pds_id, 2, .{ .list = new_reps });
            }
        } else {
            const new_reps = try self.a().alloc(Value, reps.len);
            for (reps, new_reps, 0..) |rid, *slot, idx| {
                slot.* = .{ .ref = if (idx == body_rep_idx) new_body else try self.cloneShapeModel(rid) };
            }
            const new_pds = try self.o.createTyped(self.base, "IFCPRODUCTDEFINITIONSHAPE", &.{ pds_name_val, pds_desc_val, .{ .list = new_reps } });
            try self.o.setAttribute(self.base, wall_id, 6, .{ .ref = new_pds });
        }
    }

    fn requireProductOwner(self: *Work, owned: *Owned, entry: edit.Entry, product: u64, attribute_name: []const u8, target: []const u8, inverse: []const u8) !void {
        const col = self.base.schema.attrIndex(entry.type_id, attribute_name) orelse return;
        const value = attribute(self.o.bytes(self.base, entry), col) orelse return;
        if (value.kind != .ref) return;
        const row = (try checks.rowForId(self.o, self.base, value.ref)) orelse return;
        if (self.isA(self.o.stagedState(self.base, row).record.type_id, target))
            try owned.required_owners.put(self.a(), value.ref, .{ .former_product = product, .attribute = attribute_name, .inverse = inverse });
    }

    fn noteDependents(self: *Work, row: u32, entry: edit.Entry, only: ?u64) !void {
        for (&required_relations) |*rule| {
            if ((rule.ifc2x3_only and self.base.schema != .ifc2x3) or !self.isA(entry.type_id, rule.name)) continue;
            const col = self.base.schema.attrIndex(entry.type_id, rule.attribute) orelse continue;
            const raw = edit.EditOverlay.attr(self.o.bytes(self.base, entry), col) orelse continue;
            var refs = Scanner.initFragment(raw);
            while (refs.next()) |id| {
                if (only == null or only.? == id)
                    try self.dependents.append(self.a(), .{ .id = id, .relationship = self.o.idAt(self.base, row), .rule = rule });
            }
        }
    }

    fn noteDependentsSet(self: *Work, row: u32, entry: edit.Entry, only: *const IdSet) !void {
        if (only.count() == 0) return;
        for (&required_relations) |*rule| {
            if ((rule.ifc2x3_only and self.base.schema != .ifc2x3) or !self.isA(entry.type_id, rule.name)) continue;
            const col = self.base.schema.attrIndex(entry.type_id, rule.attribute) orelse continue;
            const raw = edit.EditOverlay.attr(self.o.bytes(self.base, entry), col) orelse continue;
            var refs = Scanner.initFragment(raw);
            while (refs.next()) |id| {
                if (only.contains(id))
                    try self.dependents.append(self.a(), .{ .id = id, .relationship = self.o.idAt(self.base, row), .rule = rule });
            }
        }
    }

    fn detachRemovedBoundaries(self: *Work, cursor: *usize) !void {
        if (cursor.* >= self.removed_boundaries.items.len) return;
        const boundary_1st = self.base.schema.entityIndex("IFCRELSPACEBOUNDARY1STLEVEL") orelse {
            cursor.* = self.removed_boundaries.items.len;
            return;
        };
        const end = self.removed_boundaries.items.len;
        const batch_items = self.removed_boundaries.items[cursor.*..end];
        cursor.* = end;
        var holders: RelationshipHolders = .empty;
        for (batch_items) |item| try holders.put(self.a(), item.id, .empty);
        try self.gatherRelationshipHolders(&holders);
        var rel_batches: Map(u32, usize) = .empty;
        var rel_list: std.ArrayList(RelationshipBatch) = .empty;
        for (batch_items) |item| {
            for (holders.get(item.id).?.items) |holder| {
                if (holder == item.id) continue;
                const rel = (try checks.rowForId(self.o, self.base, holder)) orelse continue;
                const record = self.o.stagedState(self.base, rel).record;
                if (record.type_id == edit.unknown_type or !self.base.schema.isA(record.type_id, boundary_1st)) continue;
                const slot = try rel_batches.getOrPut(self.a(), rel);
                if (!slot.found_existing) {
                    slot.value_ptr.* = rel_list.items.len;
                    try rel_list.append(self.a(), .{ .row = rel });
                }
                try rel_list.items[slot.value_ptr.*].members.append(self.a(), item);
            }
        }
        for (rel_list.items) |*batch| {
            if (self.o.stagedState(self.base, batch.row) != .record) continue;
            _ = try self.detachMany(batch.row, batch.members.items);
        }
    }

    fn removeDependentBatch(self: *Work, ids: []const u64, options: ProductOptions, owned: *Owned, holders: *RelationshipHolders) !void {
        var extra: RelationshipHolders = .empty;
        const selection = try self.includeParts(ids, &extra);
        if (extra.count() != 0) {
            try self.gatherRelationshipHolders(&extra);
            var entries = extra.iterator();
            while (entries.next()) |entry| try holders.put(self.a(), entry.key_ptr.*, entry.value_ptr.*);
        }
        try self.removeEntities(selection, options, owned, holders);
    }

    fn resolveDependents(self: *Work, options: ProductOptions, owned: *Owned) !void {
        var missing: std.ArrayList(checks.RequiredInverse) = .empty;
        var dependent_cursor: usize = 0;
        var filling_cursor: usize = 0;
        var boundary_cursor: usize = 0;
        while (dependent_cursor < self.dependents.items.len or
            (options.cascade_fillings and filling_cursor < self.fillings.items.len) or
            boundary_cursor < self.removed_boundaries.items.len)
        {
            if (boundary_cursor < self.removed_boundaries.items.len)
                try self.detachRemovedBoundaries(&boundary_cursor);
            if (dependent_cursor >= self.dependents.items.len and (!options.cascade_fillings or filling_cursor >= self.fillings.items.len))
                continue;
            const dependent_end = self.dependents.items.len;
            const filling_end = if (options.cascade_fillings) self.fillings.items.len else 0;
            var holders: RelationshipHolders = .empty;
            for (self.dependents.items[dependent_cursor..dependent_end]) |item|
                try holders.put(self.a(), item.id, .empty);
            for (self.fillings.items[filling_cursor..filling_end]) |filling|
                try holders.put(self.a(), filling, .empty);
            try self.gatherRelationshipHolders(&holders);
            var batch_fillings: Ids = .empty;
            var seen_batch: IdSet = .empty;
            while (filling_cursor < filling_end) : (filling_cursor += 1) {
                const id = self.fillings.items[filling_cursor];
                const row = (try checks.rowForId(self.o, self.base, id)) orelse continue;
                if (self.isA(self.o.stagedState(self.base, row).record.type_id, "IFCELEMENT") and !(try seen_batch.getOrPut(self.a(), id)).found_existing)
                    try batch_fillings.append(self.a(), id);
            }
            if (batch_fillings.items.len != 0)
                try self.removeDependentBatch(batch_fillings.items, options, owned, &holders);
            var batch_dependents: Ids = .empty;
            seen_batch.clearRetainingCapacity();
            while (dependent_cursor < dependent_end) : (dependent_cursor += 1) {
                const item = self.dependents.items[dependent_cursor];
                const row = (try checks.rowForId(self.o, self.base, item.id)) orelse continue;
                if (!self.isA(self.o.stagedState(self.base, row).record.type_id, item.rule.target)) continue;
                const relations = holders.get(item.id).?.items;
                for (relations) |holder| {
                    const rel_row = (try checks.rowForId(self.o, self.base, holder)) orelse continue;
                    const rel = self.o.stagedState(self.base, rel_row).record;
                    if (self.isA(rel.type_id, item.rule.name) and self.referencesAttribute(rel, item.rule.attribute, item.id)) break;
                } else {
                    if (options.cascade_dependents) {
                        if (!(try seen_batch.getOrPut(self.a(), item.id)).found_existing)
                            try batch_dependents.append(self.a(), item.id);
                    } else {
                        try missing.append(self.a(), .{ .entity = item.id, .former_holder = item.relationship, .attribute_name = item.rule.inverse });
                    }
                }
            }
            if (batch_dependents.items.len != 0)
                try self.removeDependentBatch(batch_dependents.items, options, owned, &holders);
        }
        // A later filling can own a part that lost its required inverse in
        // an earlier batch. Keep only live dependents, in discovery order.
        if (options.cascade_parts and options.cascade_fillings) {
            var live: usize = 0;
            for (missing.items) |item| {
                if (try checks.rowForId(self.o, self.base, item.entity) == null) continue;
                missing.items[live] = item;
                live += 1;
            }
            missing.items.len = live;
        }
        try self.checkMissingInverses(missing.items);
    }

    fn checkMissingInverses(self: *Work, missing: []const checks.RequiredInverse) !void {
        if (missing.len == 0) return;
        self.o.last_required_inverses = try self.o.allocator.dupe(checks.RequiredInverse, missing);
        const primary = for (missing) |item| {
            if (item.blocking_holder) |holder| {
                if (self.seen_fillings.contains(holder)) break item;
            }
        } else missing[0];
        const failure = self.fail(primary.entity, error.RequiredInverse, .required_inverse, null);
        self.o.last_write_failure.?.referenced_id = primary.former_holder;
        self.o.last_write_failure.?.attribute_name = primary.attribute_name;
        self.o.last_write_failure.?.blocking_id = primary.blocking_holder;
        return failure;
    }

    fn memberRules(self: *Work, type_id: u16) !u16 {
        if (type_id >= self.base.schema.entityCount()) return 0;
        if (self.member_rules_by_type.len == 0) {
            const schema = self.base.schema;
            self.member_rules_by_type = try self.a().alloc(u16, schema.entityCount());
            @memset(self.member_rules_by_type, 0);
            for (required_members, 0..) |rule, index| {
                if (rule.ifc2x3_only and schema != .ifc2x3) continue;
                const source = schema.entityIndex(rule.name) orelse continue;
                for (self.member_rules_by_type, 0..) |*mask, t| {
                    if (schema.isA(@intCast(t), source)) mask.* |= @as(u16, 1) << @intCast(index);
                }
            }
        }
        return self.member_rules_by_type[type_id];
    }

    /// Records each required member that `entry` holds and that survives
    /// `removal`, keyed to its lowest-ID removed owner.
    fn noteMemberDependents(self: *Work, row: u32, entry: edit.Entry, removal: Removal) !void {
        var rules = try self.memberRules(entry.type_id);
        if (rules == 0) return;
        const owner = self.o.idAt(self.base, row);
        while (rules != 0) {
            const index = @ctz(rules);
            rules &= rules - 1;
            const rule = required_members[index];
            const col = self.base.schema.attrIndex(entry.type_id, rule.attribute) orelse continue;
            const raw = edit.EditOverlay.attr(self.o.bytes(self.base, entry), col) orelse continue;
            const target = if (self.base.schema == .ifc4x3_add2 and std.mem.eql(u8, rule.target, "IFCCOMPOSITECURVESEGMENT")) "IFCSEGMENT" else rule.target;
            var refs = Scanner.initFragment(raw);
            while (refs.next()) |id| {
                if (removal.removes(id)) continue;
                const target_row = (try checks.rowForId(self.o, self.base, id)) orelse continue;
                if (!self.isA(self.o.stagedState(self.base, target_row).record.type_id, target)) continue;
                const slot = try self.lost_members.getOrPut(self.a(), .{ .id = id, .rule = index });
                if (!slot.found_existing or owner < slot.value_ptr.*) slot.value_ptr.* = owner;
            }
        }
    }

    /// Drops noted members that are removed too or still have a surviving
    /// owner. All affected inverses have a lower bound of one, so one pass
    /// matching the exact forward slot of any surviving owner suffices.
    fn pruneMemberOwners(self: *Work, removal: Removal) !void {
        if (self.lost_members.count() == 0) return;
        var removed: std.ArrayList(MemberKey) = .empty;
        var keys = self.lost_members.keyIterator();
        while (keys.next()) |key| {
            if (removal.removes(key.id) or (try checks.rowForId(self.o, self.base, key.id)) == null)
                try removed.append(self.a(), key.*);
        }
        for (removed.items) |key| _ = self.lost_members.remove(key);
        if (self.lost_members.count() == 0) return;
        for (0..edit.reference.bound(self.o)) |i| {
            const row: u32 = @intCast(i);
            const state = self.o.stagedState(self.base, row);
            if (state != .record) continue;
            var rules = try self.memberRules(state.record.type_id);
            if (rules == 0 or removal.removes(self.o.idAt(self.base, row))) continue;
            while (rules != 0) {
                const index = @ctz(rules);
                rules &= rules - 1;
                const col = self.base.schema.attrIndex(state.record.type_id, required_members[index].attribute) orelse continue;
                const raw = edit.EditOverlay.attr(self.o.bytes(self.base, state.record), col) orelse continue;
                var refs = Scanner.initFragment(raw);
                while (refs.next()) |id| _ = self.lost_members.remove(.{ .id = id, .rule = index });
            }
        }
    }

    fn checkMemberDependents(self: *Work) !void {
        try self.pruneMemberOwners(.staged);
        if (self.lost_members.count() == 0) return;
        var missing: std.ArrayList(checks.RequiredInverse) = .empty;
        var members = self.lost_members.iterator();
        while (members.next()) |member| {
            const key = member.key_ptr.*;
            try missing.append(self.a(), .{ .entity = key.id, .former_holder = member.value_ptr.*, .attribute_name = required_members[key.rule].inverse });
        }
        wasm_sort.sort(checks.RequiredInverse, missing.items, {}, requiredInverseLess);
        try self.checkMissingInverses(missing.items);
    }

    /// Retains a removed resource owner while one of its required members
    /// survives the product cascade, then propagates that retention.
    fn retainMemberOwners(self: *Work, owned: *Owned, retained: *Ids, cursor: *usize) !void {
        while (true) {
            self.lost_members.clearRetainingCapacity();
            for (owned.candidates.items) |candidate| if (!candidate.retained)
                try self.noteMemberDependents(candidate.row, self.o.stagedState(self.base, candidate.row).record, .{ .owned = owned });
            try self.pruneMemberOwners(.{ .owned = owned });
            if (self.lost_members.count() == 0) return;
            var owners = self.lost_members.valueIterator();
            while (owners.next()) |owner| try owned.retain(owner.*, retained, self.a());
            try self.propagateRetained(owned, retained, cursor);
        }
    }

    const DetachResult = enum { none, updated, removed };

    /// A required scalar endpoint makes the relation indivisible. A list can
    /// survive only if the remaining count satisfies the EXPRESS lower bound.
    fn detach(self: *Work, row: u32, id: u64, member_type: u16) !DetachResult {
        return self.detachMany(row, &.{.{ .id = id, .type_id = member_type }});
    }

    fn deleteRelationship(self: *Work, row: u32, entry: edit.Entry) !void {
        if (self.isA(entry.type_id, "IFCRELSPACEBOUNDARY")) {
            try self.removed_boundaries.append(self.a(), .{ .id = self.o.idAt(self.base, row), .type_id = entry.type_id });
        }
        try self.delete(row);
    }

    // Only the scalar owner endpoint triggers reporting. Read the original
    // members before detachment, without imposing new checks on imported data.
    fn noteParts(self: *Work, entry: edit.Entry, endpoint: []const u8) !void {
        const candidates = if (self.part_candidates) |*ids| ids else return;
        if (std.ascii.eqlIgnoreCase(endpoint, "RelatingObject") and
            (self.isA(entry.type_id, "IFCRELAGGREGATES") or self.isA(entry.type_id, "IFCRELNESTS")))
        {
            const col = self.base.schema.attrIndex(entry.type_id, "RelatedObjects") orelse return;
            const value = attribute(self.o.bytes(self.base, entry), col) orelse return;
            if (value.kind != .list) return;
            var members = lazy.ElementIterator.init(value.inner);
            while (members.next()) |raw| {
                const member = lazy.scan(raw) orelse continue;
                if (member.kind == .ref) try candidates.put(self.a(), member.ref, {});
            }
        } else if (std.ascii.eqlIgnoreCase(endpoint, "RelatedElement") and self.isA(entry.type_id, "IFCRELCONNECTSPORTTOELEMENT")) {
            if (self.attributeRef(entry, "RelatingPort")) |port| try candidates.put(self.a(), port, {});
        }
    }

    /// Batched version of `detach`: removes all `members` from relationship
    /// `row` in a single pass so each member list is parsed and rewritten once.
    fn detachMany(self: *Work, row: u32, members: []const RemovedMember) !DetachResult {
        if (members.len == 0) return .none;
        const entry = self.o.stagedState(self.base, row).record;
        const schema = self.base.schema;
        const table = schema.validationTable();
        const start_col: u16 = if (self.isA(entry.type_id, "IFCRELATIONSHIP"))
            4
        else if (self.isA(entry.type_id, "IFCRESOURCELEVELRELATIONSHIP"))
            2
        else
            0;
        const Lookup = struct {
            single: ?RemovedMember = null,
            map: Map(u64, u16) = .empty,
            fn get(lookup: *const @This(), target: u64) ?u16 {
                if (lookup.single) |one| return if (one.id == target) one.type_id else null;
                return lookup.map.get(target);
            }
        };
        var lookup: Lookup = .{};
        if (members.len == 1) {
            lookup.single = members[0];
        } else {
            try lookup.map.ensureTotalCapacity(self.a(), @intCast(members.len));
            for (members) |member| lookup.map.putAssumeCapacity(member.id, member.type_id);
        }
        var edits: std.ArrayList(struct { col: u16, value: Value }) = .empty;
        var detached_ids: IdSet = .empty;
        var attrs = AttrIterator.init(self.o.bytes(self.base, entry));
        var col: u16 = 0;
        while (attrs.next()) |raw| : (col += 1) {
            if (col >= schema.totalAttributeCount(entry.type_id)) break;
            if (col < start_col) continue;
            const value = lazy.scan(raw) orelse continue;
            const desc = table.node(schema.validationTypeAt(entry.type_id, col));
            if (value.kind == .ref) {
                const member_type = lookup.get(value.ref) orelse continue;
                if (!admits(schema, desc, member_type)) continue;
                const name = schema.attributeNameAt(entry.type_id, col) orelse continue;
                const endpoint = std.ascii.startsWithIgnoreCase(name, "Related") or std.ascii.startsWithIgnoreCase(name, "Relating");
                if (endpoint or !schema.attributeOptionalAt(entry.type_id, col)) {
                    try self.noteParts(entry, name);
                    try self.noteDependents(row, entry, null);
                    try self.deleteRelationship(row, entry);
                    return .removed;
                }
                try edits.append(self.a(), .{ .col = col, .value = .omitted });
                try detached_ids.put(self.a(), value.ref, {});
            } else if (value.kind == .typed and std.ascii.eqlIgnoreCase(value.payload, "IFCPROPERTYSETDEFINITIONSET") and
                self.isA(entry.type_id, "IFCRELDEFINESBYPROPERTIES") and col == 5)
            {
                const any_def = for (members) |member| {
                    if (self.isA(member.type_id, "IFCPROPERTYSETDEFINITION")) break true;
                } else false;
                if (!any_def) continue;
                // Only inspect/rewrite when at least one removed definition appears in this attribute.
                var mentioned = false;
                var refs = Scanner.initFragment(value.text);
                while (refs.next()) |id| {
                    if (lookup.get(id)) |member_type| {
                        if (self.isA(member_type, "IFCPROPERTYSETDEFINITION")) {
                            mentioned = true;
                            break;
                        }
                    }
                }
                if (!mentioned) continue;
                if (value.childCount() != 1) return error.InvalidPropertyGraph;
                const child = value.child(0) orelse return error.InvalidPropertyGraph;
                const ids = try self.refList(child);
                var len: usize = 0;
                var removed_any = false;
                for (ids) |id| {
                    if (lookup.get(id)) |member_type| {
                        if (self.isA(member_type, "IFCPROPERTYSETDEFINITION")) {
                            removed_any = true;
                            try detached_ids.put(self.a(), id, {});
                            continue;
                        }
                    }
                    ids[len] = id;
                    len += 1;
                }
                if (!removed_any) continue;
                const kept = ids[0..len];
                if (kept.len == 0) {
                    try self.deleteRelationship(row, entry);
                    return .removed;
                }
                try edits.append(self.a(), .{ .col = col, .value = try self.definitionValue(kept) });
            } else if (value.kind == .list and (desc.kind == .list or desc.kind == .set or desc.kind == .bag)) {
                const elem_desc = table.node(desc.target);
                var any_admitted = false;
                var last_type: ?u16 = null;
                for (members) |member| {
                    if (last_type == member.type_id) continue;
                    last_type = member.type_id;
                    if (admits(schema, elem_desc, member.type_id)) {
                        any_admitted = true;
                        break;
                    }
                }
                if (!any_admitted) continue;
                if (members.len == 1 and !hasReference(value, members[0].id)) continue;
                const ids = self.refList(value) catch |err| switch (err) {
                    error.MalformedToken => continue, // Raw delete will diagnose this holder if it survives.
                    else => return err,
                };
                var len: usize = 0;
                var removed_any = false;
                for (ids) |id| {
                    if (lookup.get(id)) |member_type| {
                        if (admits(schema, elem_desc, member_type)) {
                            removed_any = true;
                            try detached_ids.put(self.a(), id, {});
                            continue;
                        }
                    }
                    ids[len] = id;
                    len += 1;
                }
                if (!removed_any) continue;
                const kept = ids[0..len];
                if (kept.len == 0 or !meetsAggregateMinimum(desc, kept.len)) {
                    try self.noteDependents(row, entry, null);
                    try self.deleteRelationship(row, entry);
                    return .removed;
                }
                try edits.append(self.a(), .{ .col = col, .value = try self.refValue(kept) });
            }
        }
        if (edits.items.len != 0) try self.noteDependentsSet(row, entry, &detached_ids);
        for (edits.items) |change| try self.set(row, change.col, change.value);
        return if (edits.items.len == 0) .none else .updated;
    }

    fn refList(self: *Work, value: lazy.Value) ![]u64 {
        var refs = try value.refs();
        var ids: Ids = .empty;
        while (try refs.next()) |id| try ids.append(self.a(), id);
        return ids.items;
    }

    fn without(self: *Work, value: lazy.Value, skip: u64) ![]u64 {
        const ids = try self.refList(value);
        var len: usize = 0;
        for (ids) |id| {
            if (id == skip) continue;
            ids[len] = id;
            len += 1;
        }
        return ids[0..len];
    }

    fn refValue(self: *Work, ids: []const u64) !Value {
        const values = try self.a().alloc(Value, ids.len);
        for (values, ids) |*value, id| value.* = .{ .ref = id };
        return .{ .list = values };
    }

    fn otherDefinitions(self: *Work, value: lazy.Value, skip: u64) ![]u64 {
        if (value.kind == .ref and value.ref == skip) return &.{};
        if (value.kind != .typed or !std.ascii.eqlIgnoreCase(value.payload, "IFCPROPERTYSETDEFINITIONSET") or value.childCount() != 1)
            return error.InvalidPropertyGraph;
        return self.without(value.child(0) orelse return error.InvalidPropertyGraph, skip);
    }

    fn writeDefinitions(self: *Work, row: u32, ids: []const u64) !void {
        if (ids.len == 0) return self.delete(row);
        try self.set(row, 5, try self.definitionValue(ids));
    }

    fn definitionValue(self: *Work, ids: []const u64) !Value {
        if (ids.len == 1) return .{ .ref = ids[0] };
        const list = try self.a().create(Value);
        list.* = try self.refValue(ids);
        return .{ .typed = .{ .name = "IFCPROPERTYSETDEFINITIONSET", .value = list } };
    }

    fn excludeTypeSet(self: *Work, row: u32, set_id: u64) !bool {
        const entry = self.o.stagedState(self.base, row).record;
        const col = self.base.schema.attrIndex(entry.type_id, "HasPropertySets") orelse return false;
        const value = attribute(self.o.bytes(self.base, entry), col) orelse return false;
        if (!hasReference(value, set_id)) return false;
        const kept = try self.without(value, set_id);
        try self.set(row, col, if (kept.len == 0) .omitted else try self.refValue(kept));
        return true;
    }

    fn inheritingType(self: *Work, product: u64, set_id: u64) !?u64 {
        for (try self.relationshipHolders(product)) |holder| {
            const rel = self.o.stagedState(self.base, try props.rowFor(self.o, self.base, holder)).record;
            if (!self.isA(rel.type_id, "IFCRELDEFINESBYTYPE")) continue;
            const body = self.o.bytes(self.base, rel);
            const relating = attribute(body, 5) orelse continue;
            if (relating.kind != .ref) continue;
            const members = attribute(body, 4) orelse continue;
            if (!hasReference(members, product)) continue;
            const row = (try checks.rowForId(self.o, self.base, relating.ref)) orelse continue;
            const entry = self.o.stagedState(self.base, row).record;
            if (!self.isA(entry.type_id, "IFCTYPEOBJECT")) continue;
            const col = self.base.schema.attrIndex(entry.type_id, "HasPropertySets") orelse continue;
            const sets = attribute(self.o.bytes(self.base, entry), col) orelse continue;
            if (hasReference(sets, set_id)) return relating.ref;
        }
        return null;
    }

    fn ownsType(self: *Work, t: u16, kind: Ownership, include_mapping_sources: bool) bool {
        switch (kind) {
            .placement => for ([_][]const u8{ "IFCOBJECTPLACEMENT", "IFCPLACEMENT", "IFCPOINT", "IFCDIRECTION", "IFCVECTOR" }) |name| {
                if (self.isA(t, name)) return true;
            },
            .representation => {
                if (include_mapping_sources and self.isA(t, "IFCREPRESENTATIONMAP")) return true;
                for ([_][]const u8{
                    "IFCPRODUCTREPRESENTATION",    "IFCREPRESENTATION",    "IFCREPRESENTATIONITEM", "IFCPROFILEDEF",        "IFCSHAPEASPECT",
                    "IFCINDEXEDCOLOURMAP",         "IFCTEXTURECOORDINATE", "IFCCOLOURRGBLIST",      "IFCTEXTUREVERTEXLIST", "IFCTEXTUREVERTEX",
                    "IFCTEXTURECOORDINATEINDICES",
                }) |name| {
                    if (self.isA(t, name)) return true;
                }
            },
            .property => for ([_][]const u8{ "IFCPROPERTYSETDEFINITION", "IFCPROPERTY", "IFCPHYSICALQUANTITY", "IFCPROPERTYENUMERATION" }) |name| {
                if (self.isA(t, name)) return true;
            },
            .style => for ([_][]const u8{
                "IFCPRESENTATIONSTYLEASSIGNMENT", "IFCPRESENTATIONSTYLE",       "IFCSURFACESTYLESHADING",
                "IFCSURFACESTYLELIGHTING",        "IFCSURFACESTYLEREFRACTION",  "IFCSURFACESTYLEWITHTEXTURES",
                "IFCSURFACETEXTURE",              "IFCCOLOURSPECIFICATION",     "IFCPREDEFINEDCOLOUR",
            }) |name| {
                if (self.isA(t, name)) return true;
            },
        }
        return false;
    }

    fn addOwned(self: *Work, owned: *Owned, id: u64, kind: Ownership) !void {
        const existing = owned.positions.get(id);
        if (existing) |pos| if (owned.candidates.items[pos].kinds.contains(kind)) return;
        const row = if (existing) |pos| owned.candidates.items[pos].row else (try checks.rowForId(self.o, self.base, id)) orelse return;
        const state = self.o.stagedState(self.base, row);
        if (state != .record or !self.ownsType(state.record.type_id, kind, owned.include_mapping_sources)) return;
        const pos = existing orelse blk: {
            const new = owned.candidates.items.len;
            try owned.positions.put(self.a(), id, new);
            try owned.candidates.append(self.a(), .{ .id = id, .row = row });
            break :blk new;
        };
        owned.candidates.items[pos].kinds.insert(kind);
        try owned.routes.append(self.a(), .{ .row = row, .kind = kind });
    }

    fn addFromAttribute(self: *Work, owned: *Owned, raw: []const u8, kind: Ownership) !void {
        var refs = Scanner.initFragment(raw);
        while (refs.next()) |id| try self.addOwned(owned, id, kind);
    }

    fn addAttribute(self: *Work, owned: *Owned, entry: edit.Entry, name: []const u8, kind: Ownership) !void {
        const col = self.base.schema.attrIndex(entry.type_id, name) orelse return;
        const raw = edit.EditOverlay.attr(self.o.bytes(self.base, entry), col) orelse return;
        try self.addFromAttribute(owned, raw, kind);
    }

    fn addChildren(self: *Work, owned: *Owned, entry: edit.Entry, kind: Ownership) !void {
        const schema = self.base.schema;
        var attrs = AttrIterator.init(self.o.bytes(self.base, entry));
        var col: u16 = 0;
        while (attrs.next()) |raw| : (col += 1) {
            const name = schema.attributeNameAt(entry.type_id, col) orelse break;
            if (std.ascii.eqlIgnoreCase(name, "PlacementRelTo") or
                (!owned.include_mapping_sources and std.ascii.eqlIgnoreCase(name, "MappingSource"))) continue;
            try self.addFromAttribute(owned, raw, kind);
        }
    }

    fn gatherRepresentationAttachments(self: *Work, owned: *Owned) ![]const Owned.Mapping {
        for (owned.candidates.items) |candidate| {
            if (candidate.kinds.contains(.representation)) break;
        } else return &.{};
        const schema = self.base.schema;
        const aspect_type = schema.entityIndex("IFCSHAPEASPECT").?;
        const style_type = schema.entityIndex("IFCSTYLEDITEM").?;
        const layer_type = schema.entityIndex("IFCPRESENTATIONLAYERASSIGNMENT").?;
        const col = schema.attrIndex(aspect_type, "PartOfProductDefinitionShape").?;
        const mapped_slots = try self.mappedSlots();
        var mappings: std.ArrayList(Owned.Mapping) = .empty;
        for (0..edit.reference.bound(self.o)) |i| {
            const row: u32 = @intCast(i);
            const state = self.o.stagedState(self.base, row);
            if (state != .record or state.record.type_id >= mapped_slots.len) continue;
            const type_id = state.record.type_id;
            if (schema.isA(type_id, style_type) or schema.isA(type_id, layer_type)) {
                // These rows may be removed after the ownership scan.
                try self.scanned_targets.put(self.a(), self.o.idAt(self.base, row), {});
                continue;
            }
            if (mapped_slots[type_id]) |slot| {
                const value = attribute(self.o.bytes(self.base, state.record), slot) orelse continue;
                if (value.kind == .ref)
                    try mappings.append(self.a(), .{ .target = value.ref, .id = self.o.idAt(self.base, row) });
                continue;
            }
            if (type_id != aspect_type) continue;
            const value = attribute(self.o.bytes(self.base, state.record), col) orelse continue;
            if (value.kind != .ref or !owned.positions.contains(value.ref)) continue;
            const id = self.o.idAt(self.base, row);
            try self.addOwned(owned, id, .representation);
            try self.addAttachment(owned, value.ref, id);
        }
        return mappings.items;
    }

    fn addAttachment(self: *Work, owned: *Owned, target: u64, id: u64) !void {
        const attached = try owned.attachments.getOrPut(self.a(), target);
        if (!attached.found_existing) attached.value_ptr.* = .empty;
        try attached.value_ptr.append(self.a(), id);
    }

    fn mappedSlots(self: *Work) ![]?u16 {
        const schema = self.base.schema;
        const slots = try self.a().alloc(?u16, schema.entityCount());
        @memset(slots, null);
        for ([_][]const u8{ "IFCINDEXEDCOLOURMAP", "IFCTEXTURECOORDINATE" }) |name| {
            const parent = schema.entityIndex(name) orelse continue;
            for (slots, 0..) |*slot, t| {
                const type_id: u16 = @intCast(t);
                if (schema.isA(type_id, parent)) slot.* = schema.attrIndex(type_id, "MappedTo");
            }
        }
        return slots;
    }

    fn purgeAttachmentSlots(self: *Work) ![]?u16 {
        const slots = try self.mappedSlots();
        const schema = self.base.schema;
        if (schema.entityIndex("IFCSTYLEDITEM")) |styled| {
            for (slots, 0..) |*slot, t| {
                const type_id: u16 = @intCast(t);
                if (schema.isA(type_id, styled)) slot.* = schema.attrIndex(type_id, "Item");
            }
        }
        return slots;
    }

    fn referencesAttribute(self: *const Work, entry: edit.Entry, name: []const u8, id: u64) bool {
        const col = self.base.schema.attrIndex(entry.type_id, name) orelse return false;
        const value = attribute(self.o.bytes(self.base, entry), col) orelse return false;
        return hasReference(value, id);
    }

    fn attributeRef(self: *const Work, entry: edit.Entry, name: []const u8) ?u64 {
        const col = self.base.schema.attrIndex(entry.type_id, name) orelse return null;
        const value = attribute(self.o.bytes(self.base, entry), col) orelse return null;
        return if (value.kind == .ref) value.ref else null;
    }

    fn outsideHolder(self: *Work, owned: *Owned, retained: *Ids, row: u32, entry: edit.Entry, target: u64) !void {
        if (owned.required_owners.getPtr(target)) |required| {
            if (self.isA(entry.type_id, "IFCPRODUCT") and self.referencesAttribute(entry, required.attribute, target)) {
                required.has_product = true;
            } else try self.noteBlocker(owned, target, self.o.idAt(self.base, row));
        }
        const pos = owned.positions.get(target) orelse return;
        if (owned.candidates.items[pos].kinds.contains(.representation)) {
            // Only these particular forward slots are non-owning. Other
            // references, including malformed or unknown holders, still count.
            if (self.isA(entry.type_id, "IFCSTYLEDITEM") and self.referencesAttribute(entry, "Item", target)) {
                try owned.annotations.put(self.a(), row, .style);
                return;
            }
            if (self.isA(entry.type_id, "IFCPRESENTATIONLAYERASSIGNMENT") and self.referencesAttribute(entry, "AssignedItems", target)) {
                try owned.annotations.put(self.a(), row, .layer);
                return;
            }
        }
        if (owned.candidates.items[pos].kinds.contains(.property)) {
            const target_entry = self.o.stagedState(self.base, owned.candidates.items[pos].row).record;
            if (self.isA(target_entry.type_id, "IFCPROPERTYSETDEFINITION") and
                try props.isSetMetadataHolder(self.o, self.base, self.o.idAt(self.base, row), target))
            {
                try owned.annotations.put(self.a(), row, .property_relation);
                return;
            }
        }
        try owned.retain(target, retained, self.a());
    }

    fn ensureDeleteIndex(self: *Work) void {
        if (self.o.delete_cache == null) self.o.delete_cache = delete_index.Cache.init(self.o.allocator);
        if (self.o.delete_cache) |*cache| {
            if (cache.index != null or cache.released) return;
            const total: u32 = @intCast(self.base.store.count());
            while (cache.index == null) {
                cache.step(self.base, self.o, .{}, @max(total, 1), false, self.o.delete_fallback_scans) catch break;
            }
        }
    }

    fn gatherOutsideHolders(self: *Work, owned: *Owned, retained: *Ids) !void {
        var uncovered: IdSet = .empty;
        var cache_targets: IdSet = .empty;
        var queried: IdSet = .empty;
        for (owned.candidates.items) |candidate| try queried.put(self.a(), candidate.id, {});
        var required = owned.required_owners.keyIterator();
        while (required.next()) |target| try queried.put(self.a(), target.*, {});
        const has_delete_cache = if (self.o.delete_cache) |c| c.index != null else false;
        var ids = queried.keyIterator();
        while (ids.next()) |target| {
            if (self.o.hasIndexedReferenceHolders(self.base, target.*)) {
                const holders = try self.o.referenceHolders(self.base, target.*, self.o.allocator);
                defer self.o.allocator.free(holders);
                for (holders) |holder| {
                    if (owned.positions.contains(holder)) continue;
                    const row = try props.rowFor(self.o, self.base, holder);
                    try self.outsideHolder(owned, retained, row, self.o.stagedState(self.base, row).record, target.*);
                }
                continue;
            }
            if (has_delete_cache) {
                try cache_targets.put(self.a(), target.*, {});
            } else {
                try uncovered.put(self.a(), target.*, {});
            }
        }
        if (cache_targets.count() != 0) {
            var maybe_batch = try DeleteCacheBatch.init(self.o, self.base, &cache_targets, self.a());
            if (maybe_batch) |*batch| {
                defer batch.deinit(self.o.allocator);
                var cache_ids = cache_targets.keyIterator();
                while (cache_ids.next()) |target| {
                    if (try batch.holderRows(self.o, self.base, target.*, self.o.allocator)) {
                        for (batch.scratch_rows.items) |row| {
                            const state = self.o.stagedState(self.base, row);
                            if (state != .record) continue;
                            const holder = self.o.idAt(self.base, row);
                            if (owned.positions.contains(holder)) continue;
                            try self.outsideHolder(owned, retained, row, state.record, target.*);
                        }
                    } else {
                        try uncovered.put(self.a(), target.*, {});
                    }
                }
            } else {
                var cache_ids = cache_targets.keyIterator();
                while (cache_ids.next()) |target| try uncovered.put(self.a(), target.*, {});
            }
        }
        if (uncovered.count() == 0) {
            self.scanned_targets = .empty;
            return;
        }
        ids = queried.keyIterator();
        while (ids.next()) |target| try self.scanned_targets.put(self.a(), target.*, {});
        for (self.o.pending.?.changes.items) |change| {
            if (change.operation == .delete) try self.scanned_targets.put(self.a(), change.entity, {});
        }
        // One pass for all uncovered targets, including staged and appended rows.
        // Also record all possible referrers for the final delete guard.
        for (0..edit.reference.bound(self.o)) |i| {
            const row: u32 = @intCast(i);
            const state = self.o.stagedState(self.base, row);
            if (state != .record) continue;
            const inside = owned.positions.contains(self.o.idAt(self.base, row));
            var found = false;
            var refs = Scanner.init(self.o.bytes(self.base, state.record));
            while (refs.next()) |target| {
                if (!self.scanned_targets.contains(target)) continue;
                found = true;
                if (!inside and uncovered.contains(target))
                    try self.outsideHolder(owned, retained, row, state.record, target);
            }
            if (found) try self.scanned_holders.append(self.a(), row);
        }
    }

    fn willDelete(owned: *const Owned, id: u64) bool {
        const pos = owned.positions.get(id) orelse return false;
        return !owned.candidates.items[pos].retained;
    }

    fn noteBlocker(self: *Work, owned: *Owned, target: u64, holder: u64) !void {
        const entry = try owned.required_blockers.getOrPut(self.a(), target);
        if (!entry.found_existing) entry.value_ptr.* = .empty;
        if (std.mem.indexOfScalar(u64, entry.value_ptr.items, holder) == null)
            try entry.value_ptr.append(self.a(), holder);
    }

    fn collectFillingBlockers(self: *Work, owned: *Owned) !void {
        // A filling may hold the orphan placement indirectly through its own
        // placement or the opening's placement. Include the filling's STEP ID.
        for (self.fillings.items) |filling| {
            const row = (try checks.rowForId(self.o, self.base, filling)) orelse continue;
            var placement = self.attributeRef(self.o.stagedState(self.base, row).record, "ObjectPlacement");
            var visited: IdSet = .empty;
            var previous: ?u64 = null;
            while (placement) |id| {
                if ((try visited.getOrPut(self.a(), id)).found_existing) break;
                if (owned.required_owners.get(id)) |required| {
                    if (!required.has_product and !willDelete(owned, id)) {
                        try self.noteBlocker(owned, id, filling);
                        if (previous) |via| try owned.blocking_via.put(self.a(), .{ .target = id, .holder = filling }, via);
                    }
                }
                previous = id;
                const placement_row = (try checks.rowForId(self.o, self.base, id)) orelse break;
                placement = self.attributeRef(self.o.stagedState(self.base, placement_row).record, "PlacementRelTo");
            }
        }
    }

    // Body construction may already have applied the surface style. Preserve
    // the original name too, and copy styles on axes and opening items that
    // do not receive a generated style. Never overwrite a conflicting style.
    fn copyItemStyle(self: *Work, entry: edit.Entry, target: u64) !void {
        const raw = self.o.bytes(self.base, entry);
        const styles = try self.refList(attribute(raw, 1) orelse return error.UnsupportedBody);
        const name = attribute(raw, 2) orelse return error.UnsupportedBody;
        const label: Value = switch (name.kind) {
            .omitted => .omitted,
            .string => .{ .string = lazy.decodeString(name.payload, try self.a().alloc(u8, name.payload.len)) },
            else => return error.UnsupportedBody,
        };
        for (try self.o.referenceHolders(self.base, target, self.a())) |holder| {
            const row = try props.rowFor(self.o, self.base, holder);
            const other = self.o.stagedState(self.base, row).record;
            if (!self.isA(other.type_id, "IFCSTYLEDITEM") or !self.referencesAttribute(other, "Item", target)) continue;
            const text = self.o.bytes(self.base, other);
            const existing = try self.refList(attribute(text, 1) orelse return error.UnsupportedBody);
            if (!std.mem.eql(u64, styles, existing)) return error.UnsupportedBody;
            const current = attribute(text, 2) orelse return error.UnsupportedBody;
            if (name.kind == .omitted or std.mem.eql(u8, name.text, current.text)) return;
            if (current.kind != .omitted or self.o.state(self.base, row) == .record) return error.UnsupportedBody;
            return self.set(row, 2, label);
        }
        _ = try self.o.createTyped(self.base, "IFCSTYLEDITEM", &.{ .{ .ref = target }, try self.refValue(styles), label });
    }

    fn detachAnnotations(self: *Work, owned: *Owned, deleted_styles: ?*Ids) !void {
        if (owned.annotations.count() == 0) return;
        // Both walls of a join can branch from one item. Index successors
        // once so even a model-wide layer needs only one membership pass.
        var successors: Map(u64, Ids) = .empty;
        for (owned.replacements orelse &.{}) |pair| {
            const targets = try successors.getOrPut(self.a(), pair.old);
            if (!targets.found_existing) targets.value_ptr.* = .empty;
            try targets.value_ptr.append(self.a(), pair.new);
        }
        var items = owned.annotations.iterator();
        while (items.next()) |item| {
            const row = item.key_ptr.*;
            const state = self.o.stagedState(self.base, row);
            if (state != .record) continue;
            const entry = state.record;
            if (item.value_ptr.* == .property_relation) {
                var removed_sets: std.ArrayList(RemovedMember) = .empty;
                var refs = Scanner.init(self.o.bytes(self.base, entry));
                var seen_sets: IdSet = .empty;
                while (refs.next()) |id| {
                    if (!willDelete(owned, id)) continue;
                    const pos = owned.positions.get(id) orelse continue;
                    if (!owned.candidates.items[pos].kinds.contains(.property)) continue;
                    if ((try seen_sets.getOrPut(self.a(), id)).found_existing) continue;
                    const target_entry = self.o.stagedState(self.base, owned.candidates.items[pos].row).record;
                    if (!self.isA(target_entry.type_id, "IFCPROPERTYSETDEFINITION")) continue;
                    try removed_sets.append(self.a(), .{ .id = id, .type_id = target_entry.type_id });
                }
                if (removed_sets.items.len != 0) _ = try self.detachMany(row, removed_sets.items);
                continue;
            }
            const name = switch (item.value_ptr.*) {
                .style => "Item",
                .layer => "AssignedItems",
                .property_relation => unreachable,
            };
            const col = self.base.schema.attrIndex(entry.type_id, name).?;
            const value = attribute(self.o.bytes(self.base, entry), col).?;
            if (item.value_ptr.* == .style) {
                if (value.kind != .ref) return error.UnsupportedBody;
                if (successors.get(value.ref)) |targets| {
                    for (targets.items) |target| try self.copyItemStyle(entry, target);
                } else if (owned.replacements != null and willDelete(owned, value.ref)) {
                    const label = attribute(self.o.bytes(self.base, entry), 2) orelse return error.UnsupportedBody;
                    if (label.kind != .omitted) return error.UnsupportedBody;
                }
                if (willDelete(owned, value.ref)) {
                    if (deleted_styles) |styles_out| {
                        if (edit.EditOverlay.attr(self.o.bytes(self.base, entry), 1)) |raw_styles| {
                            var refs = Scanner.initFragment(raw_styles);
                            while (refs.next()) |style_id| try styles_out.append(self.a(), style_id);
                        }
                    }
                    try self.delete(row);
                }
                continue;
            }
            const ids = try self.refList(value);
            if (owned.replacements != null) {
                var assigned: Ids = .empty;
                var seen: IdSet = .empty;
                for (ids) |id| {
                    const survives = !willDelete(owned, id);
                    if (survives and !(try seen.getOrPut(self.a(), id)).found_existing) try assigned.append(self.a(), id);
                    if (successors.get(id)) |targets| {
                        for (targets.items) |target| {
                            if (!(try seen.getOrPut(self.a(), target)).found_existing) try assigned.append(self.a(), target);
                        }
                    } else if (!survives) return error.UnsupportedBody;
                }
                if (!std.mem.eql(u64, ids, assigned.items)) try self.set(row, col, try self.refValue(assigned.items));
                continue;
            }
            var kept: usize = 0;
            for (ids) |id| {
                if (willDelete(owned, id)) continue;
                ids[kept] = id;
                kept += 1;
            }
            if (kept == ids.len) continue;
            if (kept == 0) try self.delete(row) else try self.set(row, col, try self.refValue(ids[0..kept]));
        }
    }

    fn cascade(self: *Work, owned: *Owned) !void {
        return self.cascadeWithDeletedStyles(owned, null);
    }

    fn cascadeWithDeletedStyles(self: *Work, owned: *Owned, deleted_styles: ?*Ids) !void {
        if (owned.candidates.items.len == 0 and owned.required_owners.count() == 0) return;
        const mappings = try self.gatherRepresentationAttachments(owned);
        var cursor: usize = 0;
        try self.expandOwned(owned, &cursor);
        for (mappings) |mapping| {
            if (!owned.positions.contains(mapping.target)) continue;
            try self.addOwned(owned, mapping.id, .representation);
            try self.addAttachment(owned, mapping.target, mapping.id);
        }
        try self.expandOwned(owned, &cursor);
        var placement_parents: Ids = .empty;
        try self.deleteUnretained(owned, if (owned.replacements == null) &placement_parents else null, deleted_styles);
        if (placement_parents.items.len != 0) try self.reclaimOrphanedPlacementAncestors(placement_parents.items);
    }

    fn collectUnreferencedPlacements(self: *Work, candidates: []const u64, out: *Ids) !void {
        var live: Ids = .empty;
        var uncovered: IdSet = .empty;
        for (candidates) |id| {
            const row = (try checks.rowForId(self.o, self.base, id)) orelse continue;
            const state = self.o.stagedState(self.base, row);
            if (state != .record or !self.isA(state.record.type_id, "IFCOBJECTPLACEMENT")) continue;
            if (!self.o.hasIndexedReferenceHolders(self.base, id)) {
                try live.append(self.a(), id);
                try uncovered.put(self.a(), id, {});
                continue;
            }
            const holders = try self.o.referenceHolders(self.base, id, self.o.allocator);
            defer self.o.allocator.free(holders);
            const has_holder = for (holders) |holder| {
                if (holder != id) break true;
            } else false;
            if (!has_holder) try out.append(self.a(), id);
        }
        if (uncovered.count() == 0) return;
        for (0..edit.reference.bound(self.o)) |i| {
            const row: u32 = @intCast(i);
            const state = self.o.stagedState(self.base, row);
            if (state != .record) continue;
            const holder_id = self.o.idAt(self.base, row);
            var refs = Scanner.init(self.o.bytes(self.base, state.record));
            while (refs.next()) |target| {
                if (target != holder_id and uncovered.contains(target)) {
                    _ = uncovered.remove(target);
                    if (uncovered.count() == 0) return;
                }
            }
        }
        for (live.items) |id| {
            if (uncovered.contains(id)) try out.append(self.a(), id);
        }
    }

    fn reclaimOrphanedPlacementAncestors(self: *Work, initial_parents: []const u64) !void {
        var frontier: Ids = .empty;
        var seen_frontier: IdSet = .empty;
        for (initial_parents) |id| {
            if (!(try seen_frontier.getOrPut(self.a(), id)).found_existing)
                try frontier.append(self.a(), id);
        }
        while (frontier.items.len != 0) {
            var orphaned: Ids = .empty;
            try self.collectUnreferencedPlacements(frontier.items, &orphaned);
            frontier.clearRetainingCapacity();
            seen_frontier.clearRetainingCapacity();
            if (orphaned.items.len == 0) break;
            var ancestor_owned: Owned = .{};
            for (orphaned.items) |id| try self.addOwned(&ancestor_owned, id, .placement);
            if (ancestor_owned.candidates.items.len == 0) break;
            var cursor: usize = 0;
            try self.expandOwned(&ancestor_owned, &cursor);
            self.scanned_targets.clearRetainingCapacity();
            self.scanned_holders.clearRetainingCapacity();
            var next_parents: Ids = .empty;
            try self.deleteUnretained(&ancestor_owned, &next_parents, null);
            for (next_parents.items) |parent_id| {
                if (!(try seen_frontier.getOrPut(self.a(), parent_id)).found_existing)
                    try frontier.append(self.a(), parent_id);
            }
        }
    }

    /// Protects any `IfcStyledItem` slated for deletion that still has a
    /// surviving incoming holder (e.g. an `IfcStyledRepresentation`). When a
    /// styled item survives, its `Item` and descendants must survive too.
    fn retainReferencedStyles(self: *Work, owned: *Owned, retained: *Ids, cursor: *usize) !void {
        if (owned.annotations.count() == 0) return;
        var style_items: Map(u64, u64) = .empty;
        var ann_it = owned.annotations.iterator();
        while (ann_it.next()) |ann| {
            if (ann.value_ptr.* != .style) continue;
            const row = ann.key_ptr.*;
            const state = self.o.stagedState(self.base, row);
            if (state != .record) continue;
            const entry = state.record;
            const col = self.base.schema.attrIndex(entry.type_id, "Item") orelse continue;
            const val = attribute(self.o.bytes(self.base, entry), col) orelse continue;
            if (val.kind != .ref or !willDelete(owned, val.ref)) continue;
            try style_items.put(self.a(), self.o.idAt(self.base, row), val.ref);
        }
        if (style_items.count() == 0) return;

        var cache_targets: IdSet = .empty;
        var uncovered: IdSet = .empty;
        const has_delete_cache = if (self.o.delete_cache) |c| c.index != null else false;
        var sty_it = style_items.iterator();
        while (sty_it.next()) |kv| {
            const style_id = kv.key_ptr.*;
            const item_id = kv.value_ptr.*;
            if (self.o.hasIndexedReferenceHolders(self.base, style_id)) {
                const holders = try self.o.referenceHolders(self.base, style_id, self.o.allocator);
                defer self.o.allocator.free(holders);
                for (holders) |holder| {
                    if (holder == style_id or willDelete(owned, holder)) continue;
                    try owned.retain(item_id, retained, self.a());
                    break;
                }
                continue;
            }
            if (has_delete_cache) {
                try cache_targets.put(self.a(), style_id, {});
            } else {
                try uncovered.put(self.a(), style_id, {});
            }
        }
        if (cache_targets.count() != 0) {
            var maybe_batch = try DeleteCacheBatch.init(self.o, self.base, &cache_targets, self.a());
            if (maybe_batch) |*batch| {
                defer batch.deinit(self.o.allocator);
                var cache_ids = cache_targets.keyIterator();
                while (cache_ids.next()) |style_ptr| {
                    const style_id = style_ptr.*;
                    if (try batch.holderRows(self.o, self.base, style_id, self.o.allocator)) {
                        for (batch.scratch_rows.items) |row| {
                            const state = self.o.stagedState(self.base, row);
                            if (state != .record) continue;
                            const holder = self.o.idAt(self.base, row);
                            if (holder == style_id or willDelete(owned, holder)) continue;
                            try owned.retain(style_items.get(style_id).?, retained, self.a());
                            break;
                        }
                    } else {
                        try uncovered.put(self.a(), style_id, {});
                    }
                }
            } else {
                var cache_ids = cache_targets.keyIterator();
                while (cache_ids.next()) |style_ptr| try uncovered.put(self.a(), style_ptr.*, {});
            }
        }
        if (uncovered.count() != 0) {
            for (0..edit.reference.bound(self.o)) |i| {
                const row: u32 = @intCast(i);
                const state = self.o.stagedState(self.base, row);
                if (state != .record) continue;
                const holder = self.o.idAt(self.base, row);
                if (willDelete(owned, holder)) continue;
                var refs = Scanner.init(self.o.bytes(self.base, state.record));
                while (refs.next()) |target| {
                    if (target == holder or !uncovered.contains(target)) continue;
                    try owned.retain(style_items.get(target).?, retained, self.a());
                    _ = uncovered.remove(target);
                    if (uncovered.count() == 0) break;
                }
                if (uncovered.count() == 0) break;
            }
        }
        try self.propagateRetained(owned, retained, cursor);
    }

    fn deleteUnretained(self: *Work, owned: *Owned, deleted_placement_parents: ?*Ids, deleted_styles: ?*Ids) !void {
        var retained: Ids = .empty;
        try self.gatherOutsideHolders(owned, &retained);
        var cursor: usize = 0;
        try self.propagateRetained(owned, &retained, &cursor);
        while (true) {
            const before = retained.items.len;
            try self.retainMemberOwners(owned, &retained, &cursor);
            try self.retainReferencedStyles(owned, &retained, &cursor);
            if (retained.items.len == before) break;
        }
        var missing: std.ArrayList(checks.RequiredInverse) = .empty;
        var required = owned.required_owners.iterator();
        var added_fillings = false;
        while (required.next()) |item| {
            const detail = item.value_ptr.*;
            const id = item.key_ptr.*;
            if (detail.has_product or willDelete(owned, id)) continue;
            if (!added_fillings) {
                try self.collectFillingBlockers(owned);
                added_fillings = true;
            }
            const blockers = owned.required_blockers.get(id) orelse Ids.empty;
            wasm_sort.sortUnstable(u64, blockers.items, {}, std.sort.asc(u64));
            if (blockers.items.len == 0) try missing.append(self.a(), .{ .entity = id, .former_holder = detail.former_product, .attribute_name = detail.inverse });
            // A placement between a filling and `id` is context for that
            // filling, not a separate blocker.
            var vias: IdSet = .empty;
            for (blockers.items) |holder| {
                if (owned.blocking_via.get(.{ .target = id, .holder = holder })) |via| try vias.put(self.a(), via, {});
            }
            for (blockers.items) |holder| {
                if (vias.contains(holder)) continue;
                try missing.append(self.a(), .{
                    .entity = id,
                    .former_holder = detail.former_product,
                    .attribute_name = detail.inverse,
                    .blocking_holder = holder,
                    .blocking_via = owned.blocking_via.get(.{ .target = id, .holder = holder }),
                });
            }
        }
        wasm_sort.sort(checks.RequiredInverse, missing.items, {}, requiredInverseLess);
        try self.checkMissingInverses(missing.items);
        try self.detachAnnotations(owned, deleted_styles);
        // retainMemberOwners keeps an owner for every surviving required
        // member, so staging these deletes cannot orphan one.
        for (owned.candidates.items) |candidate| {
            if (candidate.retained) continue;
            if (deleted_placement_parents) |parents| {
                const entry = self.o.stagedState(self.base, candidate.row).record;
                if (self.isA(entry.type_id, "IFCLOCALPLACEMENT")) {
                    if (self.attributeRef(entry, "PlacementRelTo")) |parent_id| {
                        if (!owned.positions.contains(parent_id)) try parents.append(self.a(), parent_id);
                    }
                }
            }
            try self.delete(candidate.row);
        }
    }

    fn propagateRetained(self: *Work, owned: *Owned, retained: *Ids, cursor: *usize) !void {
        while (cursor.* < retained.items.len) : (cursor.* += 1) {
            const current = retained.items[cursor.*];
            const row = owned.candidates.items[owned.positions.get(current).?].row;
            var refs = Scanner.init(self.o.bytes(self.base, self.o.stagedState(self.base, row).record));
            while (refs.next()) |id| {
                try owned.retain(id, retained, self.a());
                if (owned.required_owners.contains(id) and id != current)
                    try self.noteBlocker(owned, id, current);
            }
            if (owned.attachments.get(current)) |attachments|
                for (attachments.items) |id| try owned.retain(id, retained, self.a());
        }
    }

    fn expandOwned(self: *Work, owned: *Owned, cursor: *usize) !void {
        while (cursor.* < owned.routes.items.len) : (cursor.* += 1) {
            const route = owned.routes.items[cursor.*];
            try self.addChildren(owned, self.o.stagedState(self.base, route.row).record, route.kind);
        }
    }

    fn purgeTypes(self: *Work, names: []const []const u8) ![]bool {
        const schema = self.base.schema;
        const types = try self.a().alloc(u16, names.len);
        for (types, names, 0..) |*t, name, i| t.* = schema.entityIndex(name) orelse {
            const failure = self.fail(0, error.UnknownType, .unknown_type, null);
            self.o.last_write_failure.?.filter_index = i;
            return failure;
        };
        const eligible = try self.a().alloc(bool, schema.entityCount());
        for (eligible, 0..) |*allow, index| {
            const t: u16 = @intCast(index);
            allow.* = false;
            // A STEP record can be live without a forward reference to it.
            // A relationship or annotation is a root: its own outgoing
            // attributes attach it to the objects of the association. Keep
            // those rows (and their forward graph) even under a type filter.
            // IFC2X3 resource relationships have no common EXPRESS supertype.
            if (std.ascii.endsWithIgnoreCase(schema.entityName(t), "Relationship")) continue;
            for ([_][]const u8{
                "IFCOBJECTDEFINITION",            "IFCRELATIONSHIP",                     "IFCRESOURCELEVELRELATIONSHIP",
                "IFCUNITASSIGNMENT",              "IFCNAMEDUNIT",                        "IFCMONETARYUNIT",
                "IFCDERIVEDUNIT",                 "IFCREPRESENTATIONCONTEXT",            "IFCSTYLEDITEM",
                "IFCPRESENTATIONLAYERASSIGNMENT", "IFCMATERIALDEFINITIONREPRESENTATION", "IFCSHAPEASPECT",
                "IFCCOORDINATEOPERATION",         "IFCEXTENDEDPROPERTIES",               "IFCMATERIALPROPERTIES",
                "IFCPROFILEPROPERTIES",           "IFCINDEXEDCOLOURMAP",                 "IFCTEXTURECOORDINATE",
                "IFCREFERENCESVALUEDOCUMENT",
            }) |root| {
                if (self.isA(t, root)) break;
            } else {
                allow.* = types.len == 0;
                for (types) |parent| if (schema.isA(t, parent)) {
                    allow.* = true;
                    break;
                };
            }
        }
        return eligible;
    }
};

fn requiredInverseLess(_: void, left: checks.RequiredInverse, right: checks.RequiredInverse) bool {
    if (left.entity != right.entity) return left.entity < right.entity;
    return (left.blocking_holder orelse 0) < (right.blocking_holder orelse 0);
}

fn attribute(text: []const u8, col: u32) ?lazy.Value {
    return lazy.scan(edit.EditOverlay.attr(text, col) orelse return null);
}

fn hasReference(value: lazy.Value, id: u64) bool {
    var refs = Scanner.initFragment(value.text);
    while (refs.next()) |target| if (target == id) return true;
    return false;
}

fn meetsAggregateMinimum(node: Node, count: usize) bool {
    return count >= @as(usize, @intCast(@max(0, node.lower)));
}

pub fn withinAggregateBounds(node: Node, count: usize) bool {
    return meetsAggregateMinimum(node, count) and
        (node.upper < 0 or count <= @as(usize, @intCast(node.upper)));
}

pub fn admits(schema: Schema, node: Node, actual: u16) bool {
    if (actual == edit.unknown_type) return false;
    return switch (node.kind) {
        .entity => schema.isA(actual, node.target),
        .select => blk: {
            const table = schema.validationTable();
            for (table.selectMembers(node)) |member| {
                if (admits(schema, table.node(table.select_alternatives[member].type_id), actual)) break :blk true;
            }
            break :blk false;
        },
        else => false,
    };
}
