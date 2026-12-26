//! Committed STEP reads over an immutable record store and an optional owner overlay.
//! Borrowed rows, scratch and semantic sources are valid while the owner holds its revision.
const std = @import("std");
const edit = @import("overlay.zig");
const EditOverlay = edit.EditOverlay;
const RecordStore = @import("../parser/record_store.zig").RecordStore;
const Schema = @import("../schema/metadata.zig").Schema;
const lazy = @import("../parser/lazy_value.zig");
const step_string = @import("../parser/step_string.zig");
const semantic = @import("../semantic/reader.zig");
const relation_index = @import("../semantic/relation_index.zig");

pub const unresolved_entity_index: u32 = std.math.maxInt(u32);

/// A session-owned reader. Its address must stay stable while a semantic view
/// borrows it. Hold the owner lock for the entire read.
pub const Reader = struct {
    file: *const RecordStore,
    schema: Schema,
    id_order: ?[]const u32,
    entity_type_ids: []const u16,
    type_instance_counts: []const u32,
    overlay: ?*const EditOverlay = null,

    pub fn init(base: edit.Base, order: ?[]const u32) Reader {
        return .{
            .file = base.store,
            .schema = base.schema,
            .id_order = order,
            .entity_type_ids = base.store.type_ids,
            .type_instance_counts = base.store.type_counts,
        };
    }

    pub inline fn readStore(self: *const Reader) *const RecordStore {
        return self.file;
    }

    pub inline fn editBase(self: *const Reader) edit.Base {
        return .{ .store = self.file, .schema = self.schema };
    }

    const Read = Implementation(Reader);
    pub const attrCountAt = Read.attrCountAt;
    pub const baseIndexOfExpressId = Read.baseIndexOfExpressId;
    pub const count = Read.count;
    pub const fillTypeCounts = Read.fillTypeCounts;
    pub const findRootGuid = Read.findRootGuid;
    pub const idAt = Read.idAt;
    pub const liveType = Read.liveType;
    pub const matchesType = Read.matchesType;
    pub const overlaySource = Read.overlaySource;
    pub const recordAt = Read.recordAt;
    pub const recordSource = Read.recordSource;
    pub const rootGuid = Read.rootGuid;
    pub const rowForId = Read.semanticRowForExpressId;
    pub const slotHighWater = Read.slotHighWater;
    pub const typeSelectionCount = Read.typeSelectionCount;
    pub const typeSelectionIds = Read.typeSelectionIds;
    pub const valueAt = Read.valueAt;

    pub fn find(self: *const Reader, id: u64) ?u32 {
        return rowForId(self, id);
    }
};

// This reader uses EditOverlay internals directly. M4-A revision pins
// (`pin.zig`) bind it to a frozen EditOverlay copy with the same fields.
pub fn Implementation(comptime Model: type) type {
    return struct {
        pub inline fn slotHighWater(self: *const Model) u32 {
            if (self.overlay) |overlay| return overlay.slotHighWater();
            return @intCast(self.file.count());
        }
        pub inline fn isLive(self: *const Model, row: u32) bool {
            if (self.overlay != null) return overlayIsLive(self, row);
            return row < self.file.count();
        }
        noinline fn overlayIsLive(self: *const Model, row: u32) bool {
            return liveType(self, row) != null;
        }
        noinline fn overlayTypeIdAt(self: *const Model, row: usize) u16 {
            return overlayEntry(self, row).type_id;
        }
        noinline fn overlayEntry(self: *const Model, row: usize) edit.Entry {
            return self.overlay.?.state(self.editBase(), @intCast(row)).record;
        }
        noinline fn overlayRecord(self: *const Model, row: usize) []const u8 {
            return self.overlay.?.bytes(self.editBase(), overlayEntry(self, row));
        }
        pub inline fn idAt(self: *const Model, row: usize) u64 {
            if (self.overlay) |overlay| return overlay.idAt(self.editBase(), @intCast(row));
            return self.file.express_ids.at(row);
        }

        /// Compatibility with the generic prepared-geometry Model interface.
        pub inline fn expressIdAt(self: *const Model, row: u32) u64 {
            return idAt(self, row);
        }

        pub inline fn entityCount(self: *const Model) u32 {
            return count(self);
        }

        pub inline fn typeIdAt(self: *const Model, row: usize) u16 {
            if (self.overlay != null) return overlayTypeIdAt(self, row);
            return self.entity_type_ids[row];
        }

        pub inline fn count(self: *const Model) u32 {
            if (self.overlay) |overlay| return overlay.live_count;
            return @intCast(self.file.count());
        }

        /// Verbatim record span for a validated row, including its trailing trivia.
        pub inline fn recordAt(self: *const Model, row: u32) []const u8 {
            if (self.overlay != null) return overlayRecord(self, row);
            const start = self.file.recordStart(row);
            const len = self.file.recordLen(row);
            return self.file.source[start .. start + len];
        }

        pub inline fn attrAt(self: *const Model, row: usize, attribute: usize) ?[]const u8 {
            if (self.overlay != null) return overlayAttrAt(self, row, attribute);
            return self.file.attrAt(row, attribute);
        }

        noinline fn overlayAttrAt(self: *const Model, row: usize, attribute: usize) ?[]const u8 {
            const overlay = self.overlay.?;
            if (row >= overlay.slotHighWater()) return null;
            if (row < overlay.base_rows and (overlay.touched.bit_length == 0 or !overlay.touched.isSet(row))) {
                return self.file.attrAt(row, attribute);
            }
            const current = overlay.state(self.editBase(), @intCast(row));
            if (current != .record) return null;
            return EditOverlay.attr(overlay.bytes(self.editBase(), current.record), attribute);
        }

        pub inline fn attrCountAt(self: *const Model, row: u32) u32 {
            if (self.overlay != null) return overlayAttrCountAt(self, row);
            return @intCast(self.file.attrCountAt(row));
        }

        noinline fn overlayAttrCountAt(self: *const Model, row: u32) u32 {
            return EditOverlay.attrCount(overlayRecord(self, row));
        }

        /// Source-relative value cursors remain base-only until the ABI package.
        pub inline fn source(self: *const Model) []const u8 {
            return self.file.source;
        }

        pub inline fn typeInstanceCount(self: *const Model, type_id: u32) u32 {
            if (self.overlay != null) return overlayTypeCount(self, @intCast(type_id), false);
            return self.type_instance_counts[type_id];
        }

        /// The ABI initializes out to unresolved before type validation. Preserve
        /// its original stores and early returns when moving the loop here.
        pub inline fn nextOfType(self: *const Model, type_id: u32, from_index: u32, out: *align(1) u32) void {
            if (type_id > std.math.maxInt(u16)) return;
            if (self.overlay != null) return overlayNextType(self, @intCast(type_id), false, from_index, out);
            const wanted: u16 = @intCast(type_id);
            if (findTypeIdPos(self.entity_type_ids, from_index, wanted)) |idx| {
                out.* = @intCast(idx);
            }
        }

        pub inline fn nextMatchingType(self: *const Model, wanted: u16, include_subtypes: u32, from_index: u32, out: *align(1) u32) void {
            const subtypes = include_subtypes == 1;
            if (self.overlay != null) return overlayNextType(self, wanted, subtypes, from_index, out);
            if (!subtypes) {
                if (findTypeIdPos(self.entity_type_ids, from_index, wanted)) |idx| {
                    out.* = @intCast(idx);
                }
                return;
            }
            var entity_index: usize = from_index;
            while (entity_index < self.entity_type_ids.len) : (entity_index += 1) {
                if (matchesType(
                    self,
                    self.entity_type_ids[entity_index],
                    wanted,
                    true,
                )) {
                    out.* = @intCast(entity_index);
                    return;
                }
            }
        }

        /// Output capacity and alignment are validated by the ABI wrapper. Keep
        /// the ABI subtype flag until inside the loop, as in the original reader.
        pub inline fn typeSelectionIds(self: *const Model, wanted: u16, include_subtypes: u32, out: []align(1) u64) bool {
            if (self.overlay != null) return overlayTypeIds(self, wanted, include_subtypes == 1, out);
            // Base counts/memberships are immutable and agree by construction.
            // Keep the merge-base pointer loop; only overlay writes need bounds.
            const ptr = out.ptr;
            var next: usize = 0;
            for (self.entity_type_ids, 0..) |candidate, row| {
                if (!matchesType(self, candidate, wanted, include_subtypes == 1)) continue;
                ptr[next] = self.file.express_ids.at(row);
                next += 1;
            }
            if (@import("builtin").mode == .debug or @import("builtin").mode == .safe)
                std.debug.assert(next == out.len);
            return true;
        }

        pub fn matchesType(
            self: *const Model,
            entity_type: u16,
            query_type: u16,
            include_subtypes: bool,
        ) bool {
            return entity_type == query_type or
                (include_subtypes and self.schema.isA(entity_type, query_type));
        }

        pub fn typeSelectionCount(self: *const Model, wanted: u16, include_subtypes: bool) u32 {
            if (self.overlay != null) return overlayTypeCount(self, wanted, include_subtypes);
            if (!include_subtypes) return self.type_instance_counts[wanted];
            var selected_count: u32 = 0;
            for (self.type_instance_counts, 0..) |instances, candidate| {
                if (instances != 0 and self.schema.isA(@intCast(candidate), wanted)) selected_count += instances;
            }
            return selected_count;
        }

        /// Dense index of `express_id`, or `unresolved_entity_index`.
        /// Physical slot of express_id, or the unresolved sentinel.
        pub fn indexOfExpressId(self: *const Model, express_id: u64) u32 {
            if (self.overlay != null) return overlayIndexOfExpressId(self, express_id);
            return baseIndexOfExpressId(self, express_id);
        }

        pub fn baseIndexOfExpressId(self: *const Model, express_id: u64) u32 {
            if (self.id_order) |order| {
                return findExpressIdOrdered(self.file.express_ids, order, express_id);
            }
            return findExpressIdSorted(self.file.express_ids, express_id);
        }
        noinline fn overlayIndexOfExpressId(self: *const Model, id: u64) u32 {
            const overlay = self.overlay.?;
            if (overlay.first_new_id) |first| {
                if (id >= first) return overlay.appendedRow(id) orelse unresolved_entity_index;
            }
            const row = baseIndexOfExpressId(self, id);
            if (row == unresolved_entity_index or liveType(self, row) == null) return unresolved_entity_index;
            return row;
        }
        noinline fn overlayNextType(self: *const Model, wanted: u16, subtypes: bool, from: u32, out: *align(1) u32) void {
            var row = from;
            const overlay = self.overlay.?;
            while (row < overlay.slotHighWater()) : (row += 1) {
                const current = liveType(self, row) orelse continue;
                if (matchesType(self, current, wanted, subtypes)) {
                    out.* = row;
                    return;
                }
            }
        }
        noinline fn overlayTypeCount(self: *const Model, wanted: u16, subtypes: bool) u32 {
            const overlay = self.overlay.?;
            var total: u32 = 0;
            for (self.type_instance_counts, 0..) |instances, candidate| {
                if (matchesType(self, @intCast(candidate), wanted, subtypes)) total += instances;
            }
            var touched = overlay.touched_map.iterator();
            while (touched.next()) |item| {
                const row = item.key_ptr.*;
                if (overlay.touched.bit_length == 0 or !overlay.touched.isSet(row)) continue;
                if (matchesType(self, self.entity_type_ids[row], wanted, subtypes)) total -= 1;
                if (item.value_ptr.* == .record and matchesType(self, item.value_ptr.record.type_id, wanted, subtypes)) total += 1;
            }
            var lists = overlay.per_type_appended.iterator();
            while (lists.next()) |item| {
                if (!matchesType(self, item.key_ptr.*, wanted, subtypes)) continue;
                for (item.value_ptr.items) |row| {
                    const current = overlay.state(self.editBase(), row);
                    if (current == .record and current.record.type_id == item.key_ptr.*) total += 1;
                }
            }
            // Bulk rows read exactly as `EditOverlay.state`: a dead batch is
            // inactive regardless of overrides; a live row's override replaces
            // the constructed record.
            for (overlay.bulk_batches.items) |batch| {
                if (!batch.live) continue;
                const runs = batch.types.items;
                for (runs, 0..) |run, i| {
                    if (!matchesType(self, run.type_id, wanted, subtypes)) continue;
                    const end = if (i + 1 < runs.len) runs[i + 1].first else batch.ids.count;
                    total += end - run.first;
                }
            }
            var overrides = overlay.bulk_overrides.iterator();
            while (overrides.next()) |item| {
                const row = item.key_ptr.*;
                if (!overlay.bulkAt(row).?.live) continue;
                if (matchesType(self, overlay.bulkOriginalType(row), wanted, subtypes)) total -= 1;
                const current = item.value_ptr.*;
                if (current == .record and matchesType(self, current.record.type_id, wanted, subtypes)) total += 1;
            }
            return total;
        }

        /// Exact counts in generated schema order, in one pass over edit deltas.
        pub fn fillTypeCounts(self: *const Model, out: []u64) void {
            for (out, self.type_instance_counts[0..out.len]) |*total, initial| total.* = initial;
            const overlay = self.overlay orelse return;
            var touched = overlay.touched_map.iterator();
            while (touched.next()) |item| {
                const row = item.key_ptr.*;
                if (overlay.touched.bit_length == 0 or !overlay.touched.isSet(row)) continue;
                out[self.entity_type_ids[row]] -= 1;
                if (item.value_ptr.* == .record) out[item.value_ptr.record.type_id] += 1;
            }
            for (overlay.appended.items) |current| {
                if (current == .record) out[current.record.type_id] += 1;
            }
            for (overlay.bulk_batches.items) |batch| {
                if (!batch.live) continue;
                const runs = batch.types.items;
                for (runs, 0..) |run, i| {
                    const end = if (i + 1 < runs.len) runs[i + 1].first else batch.ids.count;
                    out[run.type_id] += end - run.first;
                }
            }
            var overrides = overlay.bulk_overrides.iterator();
            while (overrides.next()) |item| {
                const row = item.key_ptr.*;
                if (!overlay.bulkAt(row).?.live) continue;
                out[overlay.bulkOriginalType(row)] -= 1;
                if (item.value_ptr.* == .record) out[item.value_ptr.record.type_id] += 1;
            }
        }
        noinline fn overlayTypeIds(self: *const Model, wanted: u16, subtypes: bool, out: []align(1) u64) bool {
            var next: usize = 0;
            const overlay = self.overlay.?;
            for (0..overlay.slotHighWater()) |row| {
                const current = liveType(self, @intCast(row)) orelse continue;
                if (!matchesType(self, current, wanted, subtypes)) continue;
                if (next == out.len) {
                    @branchHint(.cold);
                    return false;
                }
                out[next] = overlay.idAt(self.editBase(), @intCast(row));
                next += 1;
            }
            return next == out.len;
        }
        pub fn overlaySource(self: *const Model) semantic.OverlaySource {
            std.debug.assert(self.overlay != null);
            return .{
                .context = self,
                .slots = slotHighWater(self),
                .lookup = .{ .context = self, .rowForExpressIdFn = semanticRowForExpressId },
                .idFn = semanticId,
                .typeFn = semanticType,
                .attrFn = semanticAttr,
                .store = self.editBase().store,
            };
        }
        pub fn recordSource(self: *const Model) semantic.Source {
            const lookup: relation_index.IdLookup = .{ .context = self, .rowForExpressIdFn = semanticRowForExpressId };
            return .{ .records = .{ .store = self.readStore(), .lookup = lookup } };
        }
        fn semanticId(context: *const anyopaque, row: u32) u64 {
            const self: *const Model = @ptrCast(@alignCast(context));
            return self.overlay.?.idAt(self.editBase(), row);
        }
        fn semanticType(context: *const anyopaque, row: u32) ?u16 {
            const self: *const Model = @ptrCast(@alignCast(context));
            return liveType(self, row);
        }
        fn semanticAttr(context: *const anyopaque, row: u32, index: u16) ?[]const u8 {
            const self: *const Model = @ptrCast(@alignCast(context));
            return overlayAttrAt(self, row, index);
        }
        pub noinline fn overlayIndexOfGuid(self: *const Model, guid: []const u8) u32 {
            const overlay = self.overlay.?;
            for (0..overlay.slotHighWater()) |row| {
                const current = overlay.state(self.editBase(), @intCast(row));
                if (current != .record) continue;
                const raw = EditOverlay.attr(overlay.bytes(self.editBase(), current.record), 0) orelse continue;
                if (guidMatches(self, raw, guid)) return @intCast(row);
            }
            return unresolved_entity_index;
        }

        inline fn guidMatches(self: *const Model, raw: []const u8, guid: []const u8) bool {
            const value = @import("../parser/lazy_value.zig").scan(raw) orelse return false;
            if (value.kind != .string) return false;
            return std.mem.eql(u8, decodeText(self.text_buf, value.payload), guid);
        }

        pub fn semanticRowForExpressId(context: *const anyopaque, express_id: u64) ?u32 {
            const model: *const Model = @ptrCast(@alignCast(context));
            const row = indexOfExpressId(model, express_id);
            return if (row == unresolved_entity_index) null else row;
        }

        /// Use the compact type column for unchanged rows.
        pub inline fn liveType(self: *const Model, row: u32) ?u16 {
            const overlay = self.overlay orelse return self.file.typeIdAt(row);
            if (row < overlay.base_rows and (overlay.touched.bit_length == 0 or !overlay.touched.isSet(row))) {
                return self.entity_type_ids[row];
            }
            const current = overlay.state(self.editBase(), row);
            return if (current == .record) current.record.type_id else null;
        }

        /// All path indices are zero based, including children under typed values.
        /// bad_step identifies the failing path position for adapter diagnostics.
        pub fn valueAt(self: *const Model, row: u32, path: []align(1) const u32, bad_step: *usize) error{ EmptyPath, MissingAttribute, MissingValue, MissingChild }!lazy.Value {
            bad_step.* = 0;
            if (path.len == 0) return error.EmptyPath;
            const raw = attrAt(self, row, path[0]) orelse return error.MissingAttribute;
            var value = lazy.scan(raw) orelse return error.MissingValue;
            for (path[1..], 1..) |step, i| {
                value = value.child(step) orelse {
                    bad_step.* = i;
                    return error.MissingChild;
                };
            }
            return value;
        }

        pub fn rootGuid(self: *const Model, row: u32, type_id: u16) ?[]const u8 {
            const root = self.schema.entityIndex("IFCROOT").?;
            if (!self.schema.isA(type_id, root)) return null;
            return guidPayload(attrAt(self, row, 0) orelse return null);
        }

        pub fn findRootGuid(self: *const Model, guid: []const u8) ?u32 {
            if (guid.len != 22) return null;
            // The eager map keeps the last matching statement in STEP output
            // order. The writer emits base statements in source order, then
            // appends by walking `id_ranges` in Express ID order. Appended
            // slots keep creation order, which differs when a reservation is
            // filled out of order, so scan the ranges rather than the slots.
            var base_rows: u32 = @intCast(self.file.count());
            if (self.overlay) |overlay| {
                base_rows = overlay.base_rows;
                var range_index = overlay.id_ranges.items.len;
                while (range_index != 0) {
                    range_index -= 1;
                    const range = overlay.id_ranges.items[range_index];
                    var offset: u64 = range.last - range.first + 1;
                    while (offset != 0) {
                        offset -= 1;
                        const row = range.slot_base + @as(u32, @intCast(offset));
                        if (guidAtRow(self, row, guid)) return row;
                    }
                }
            }
            var row = base_rows;
            while (row != 0) {
                row -= 1;
                if (guidAtRow(self, row, guid)) return row;
            }
            return null;
        }
        fn guidAtRow(self: *const Model, row: u32, guid: []const u8) bool {
            const type_id = liveType(self, row) orelse return false;
            if (!self.schema.hasGlobalId(type_id)) return false;
            const key = guidKey(attrAt(self, row, 0) orelse return false) orelse return false;
            return std.mem.eql(u8, &key, guid);
        }
    };
}

/// Unedited call-entry specialization for allocation-free base loops.
pub fn Base(comptime Model: type) type {
    return struct {
        const BaseReader = @This();
        model: *const Model,
        pub inline fn idAt(self: *const BaseReader, row: usize) u64 {
            return self.model.file.express_ids.at(row);
        }

        /// Compatibility with the generic prepared-geometry Model interface.
        pub inline fn expressIdAt(self: *const BaseReader, row: u32) u64 {
            return self.idAt(row);
        }

        pub inline fn entityCount(self: *const BaseReader) u32 {
            return self.count();
        }

        pub inline fn typeIdAt(self: *const BaseReader, row: usize) u16 {
            return self.model.entity_type_ids[row];
        }

        pub inline fn count(self: *const BaseReader) u32 {
            return @intCast(self.model.file.count());
        }

        /// Verbatim record span for a validated row, including its trailing trivia.
        pub inline fn recordAt(self: *const BaseReader, row: u32) []const u8 {
            const start = self.model.file.recordStart(row);
            const len = self.model.file.recordLen(row);
            return self.model.file.source[start .. start + len];
        }

        pub inline fn attrAt(self: *const BaseReader, row: usize, attribute: usize) ?[]const u8 {
            return self.model.file.attrAt(row, attribute);
        }

        pub inline fn attrCountAt(self: *const BaseReader, row: u32) u32 {
            return @intCast(self.model.file.attrCountAt(row));
        }

        /// Source-relative value cursors keep the existing ABI until M1-2.
        pub inline fn source(self: *const BaseReader) []const u8 {
            return self.model.file.source;
        }

        pub inline fn typeInstanceCount(self: *const BaseReader, type_id: u32) u32 {
            return self.model.type_instance_counts[type_id];
        }

        /// The ABI initializes out to unresolved before type validation. Preserve
        /// its original stores and early returns when moving the loop here.
        pub inline fn nextOfType(self: *const BaseReader, type_id: u32, from_index: u32, out: *align(1) u32) void {
            if (type_id > std.math.maxInt(u16)) return;
            const wanted: u16 = @intCast(type_id);
            if (findTypeIdPos(self.model.entity_type_ids, from_index, wanted)) |idx| {
                out.* = @intCast(idx);
            }
        }

        pub inline fn nextMatchingType(self: *const BaseReader, wanted: u16, include_subtypes: u32, from_index: u32, out: *align(1) u32) void {
            if (include_subtypes != 1) {
                if (findTypeIdPos(self.model.entity_type_ids, from_index, wanted)) |idx| {
                    out.* = @intCast(idx);
                }
                return;
            }
            var entity_index: usize = from_index;
            while (entity_index < self.model.entity_type_ids.len) : (entity_index += 1) {
                if (self.matchesType(
                    self.model.entity_type_ids[entity_index],
                    wanted,
                    true,
                )) {
                    out.* = @intCast(entity_index);
                    return;
                }
            }
        }

        /// Immutable counts and memberships share the same base store. Preserve
        /// the original unchecked fill loop after the ABI validates its capacity.
        pub inline fn typeSelectionIds(self: *const BaseReader, wanted: u16, include_subtypes: u32, out: [*]align(1) u64) void {
            var next: usize = 0;
            for (self.model.entity_type_ids, 0..) |candidate, row| {
                if (!self.matchesType(candidate, wanted, include_subtypes == 1)) continue;
                out[next] = self.model.file.express_ids.at(row);
                next += 1;
            }
            // Gate the assertion itself: assert's unreachable can otherwise become
            // an LLVM assumption in release and change the original loop codegen.
            if (@import("builtin").mode == .debug or @import("builtin").mode == .safe) {
                const subtypes = include_subtypes == 1 and wanted < self.model.schema.entityCount();
                std.debug.assert(next == self.typeSelectionCount(wanted, subtypes));
            }
        }

        pub fn matchesType(
            self: *const BaseReader,
            entity_type: u16,
            query_type: u16,
            include_subtypes: bool,
        ) bool {
            return entity_type == query_type or
                (include_subtypes and self.model.schema.isA(entity_type, query_type));
        }

        pub fn typeSelectionCount(self: *const BaseReader, wanted: u16, include_subtypes: bool) u32 {
            if (!include_subtypes) return self.model.type_instance_counts[wanted];
            var selected_count: u32 = 0;
            for (self.model.type_instance_counts, 0..) |instances, candidate| {
                if (instances != 0 and self.model.schema.isA(@intCast(candidate), wanted)) selected_count += instances;
            }
            return selected_count;
        }

        /// Dense index of `express_id`, or `unresolved_entity_index`.
        pub fn indexOfExpressId(self: *const BaseReader, express_id: u64) u32 {
            if (self.model.id_order) |order| {
                return findExpressIdOrdered(self.model.file.express_ids, order, express_id);
            }
            return findExpressIdSorted(self.model.file.express_ids, express_id);
        }
    };
}

fn findTypeIdPos(type_ids: []const u16, from_index: usize, wanted: u16) ?usize {
    if (from_index >= type_ids.len) return null;
    var i: usize = from_index;
    const builtin = @import("builtin");
    if (builtin.mode != .debug) {
        if (comptime std.simd.suggestVectorLength(u16)) |width| {
            const Vec = @Vector(width, u16);
            const splat: Vec = @splat(wanted);
            while (type_ids.len - i >= width) : (i += width) {
                const chunk: Vec = type_ids[i..][0..width].*;
                if (std.simd.firstTrue(chunk == splat)) |offset| return i + offset;
            }
        } else if (comptime builtin.cpu.arch.endian() == .little) {
            const target_word: u64 = @as(u64, wanted) * 0x0001000100010001;
            const ones: u64 = 0x0001000100010001;
            const highs: u64 = 0x8000800080008000;
            while (type_ids.len - i >= 4) : (i += 4) {
                const word = std.mem.readInt(u64, @as(*const [8]u8, @ptrCast(type_ids.ptr + i)), .little);
                const diff = word ^ target_word;
                const zero_lanes = (diff -% ones) & ~diff & highs;
                if (zero_lanes != 0) return i + @as(usize, @intCast(@ctz(zero_lanes) >> 4));
            }
        }
    }
    while (i < type_ids.len) : (i += 1) {
        if (type_ids[i] == wanted) return i;
    }
    return null;
}

fn findExpressIdSorted(express_ids: @import("../parser/record_store.zig").ExpressIdColumn, express_id: u64) u32 {
    return findExpressId(express_ids, null, express_id);
}

fn findExpressIdOrdered(express_ids: @import("../parser/record_store.zig").ExpressIdColumn, order: []const u32, express_id: u64) u32 {
    return findExpressId(express_ids, order, express_id);
}

/// Row of `express_id` in strictly ascending IDs (`ids[order[k]]` when the
/// file is not in ID order). IFC IDs are near-dense, so up to three guarded
/// interpolation probes usually land on the row; binary search finishes any
/// skewed remainder, keeping the worst case O(log n).
inline fn findExpressId(express_ids: @import("../parser/record_store.zig").ExpressIdColumn, order: ?[]const u32, express_id: u64) u32 {
    switch (express_ids) {
        inline else => |ids| {
            const Elem = @typeInfo(@TypeOf(ids)).pointer.child;
            // Wide enough for (target - first) * (hi - 1 - lo) without overflow.
            const Wide = if (Elem == u32) u64 else u128;
            if (express_id > std.math.maxInt(Elem)) return unresolved_entity_index;
            const target: Elem = @intCast(express_id);
            // Contiguous IDs from 1 answer in one probe.
            if (order == null and target > 0 and target <= ids.len and ids[@intCast(target - 1)] == target) return @intCast(target - 1);
            const n = if (order) |o| o.len else ids.len;
            var lo: usize = 0;
            var hi: usize = n;
            var probes: u8 = 0;
            while (lo < hi) {
                const mid = if (probes < 3) blk: {
                    probes += 1;
                    const first = ids[if (order) |o| o[lo] else lo];
                    const last = ids[if (order) |o| o[hi - 1] else hi - 1];
                    if (target < first or target > last) return unresolved_entity_index;
                    // Unique IDs: first == last only when one row remains.
                    if (first == last) break :blk lo;
                    const step = @as(Wide, target - first) * (hi - 1 - lo) / (last - first);
                    break :blk lo + @as(usize, @intCast(step));
                } else lo + (hi - lo) / 2;
                const row = if (order) |o| o[mid] else mid;
                const value = ids[row];
                if (value == target) return @intCast(row);
                if (value < target) lo = mid + 1 else hi = mid;
            }
            return unresolved_entity_index;
        },
    }
}

pub fn decodeText(scratch: []u8, payload: []const u8) []const u8 {
    if (!step_string.needsDecoding(payload)) return payload;
    return lazy.decodeString(payload, scratch);
}

fn guidPayload(raw: []const u8) ?[]const u8 {
    const value = lazy.scan(raw) orelse return null;
    return if (value.kind == .string) value.payload else null;
}

/// Use the same 22 decoded bytes for indexed edits and allocation-free reads.
pub fn guidKey(raw: []const u8) ?[22]u8 {
    const payload = guidPayload(raw) orelse return null;
    var scratch: [22]u8 = undefined;
    const decoded = if (!step_string.needsDecoding(payload)) payload else step_string.decodeStringPayloadBounded(payload, &scratch) catch |err| switch (err) {
        error.NoSpaceLeft => return null,
        // The eager and WASM decoders retain legacy spellings on malformed input.
        else => payload,
    };
    return if (decoded.len == 22) decoded[0..22].* else null;
}

pub fn openingDigest(source: []const u8, out: *align(1) [32]u8) void {
    @import("../sha256.zig").hash(source, out, .{});
}

test "findTypeIdPos returns null when from_index is at or past end" {
    const ids = [_]u16{ 1, 2, 3, 2, 4, 2, 5, 6, 7 };
    try std.testing.expectEqual(@as(?usize, 1), findTypeIdPos(&ids, 0, 2));
    try std.testing.expectEqual(@as(?usize, 5), findTypeIdPos(&ids, 4, 2));
    try std.testing.expectEqual(@as(?usize, null), findTypeIdPos(&ids, ids.len, 2));
    try std.testing.expectEqual(@as(?usize, null), findTypeIdPos(&ids, ids.len + 7, 2));
    try std.testing.expectEqual(@as(?usize, null), findTypeIdPos(&.{}, 1, 2));
}

test "findExpressId interpolates near-dense IDs and falls back on skewed ones" {
    const Column = @import("../parser/record_store.zig").ExpressIdColumn;
    const none = unresolved_entity_index;
    var dense = [_]u32{ 1, 2, 3, 5, 6, 7, 8, 10 };
    const d: Column = .{ .u32 = &dense };
    for (dense, 0..) |id, row| try std.testing.expectEqual(@as(u32, @intCast(row)), findExpressIdSorted(d, id));
    for ([_]u64{ 0, 4, 9, 11, std.math.maxInt(u32), std.math.maxInt(u32) + 1, std.math.maxInt(u64) }) |id|
        try std.testing.expectEqual(none, findExpressIdSorted(d, id));

    var single = [_]u32{42};
    try std.testing.expectEqual(@as(u32, 0), findExpressIdSorted(.{ .u32 = &single }, 42));
    try std.testing.expectEqual(none, findExpressIdSorted(.{ .u32 = &single }, 41));
    try std.testing.expectEqual(none, findExpressIdSorted(.{ .u32 = &.{} }, 1));

    // Skewed: interpolation probes barely shrink the range before binary search.
    var skewed: [64]u64 = undefined;
    for (&skewed, 0..) |*id, i| id.* = i + 1;
    skewed[62] = std.math.maxInt(u64) - 1;
    skewed[63] = std.math.maxInt(u64);
    const k: Column = .{ .u64 = &skewed };
    for (skewed, 0..) |id, row| try std.testing.expectEqual(@as(u32, @intCast(row)), findExpressIdSorted(k, id));
    for ([_]u64{ 0, 63, std.math.maxInt(u64) - 2 }) |id| try std.testing.expectEqual(none, findExpressIdSorted(k, id));

    // File order differs from ID order: search the permutation, return file rows.
    var unordered = [_]u64{ 900, 3, std.math.maxInt(u64), 17, 4 };
    const order = [_]u32{ 1, 4, 3, 0, 2 };
    const u: Column = .{ .u64 = &unordered };
    for (unordered, 0..) |id, row| try std.testing.expectEqual(@as(u32, @intCast(row)), findExpressIdOrdered(u, &order, id));
    for ([_]u64{ 0, 5, 899, 901, std.math.maxInt(u64) - 1 }) |id| try std.testing.expectEqual(none, findExpressIdOrdered(u, &order, id));
}
