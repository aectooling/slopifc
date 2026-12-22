//! Platform-neutral revision pin tests. Also compiled for wasm32-wasi, where
//! the same owner-scoped registry runs without a lock on the worker thread.
//! `expectSameRevision` is the save/reopen oracle shared with native tests.
const std = @import("std");
const t = std.testing;
const edit = @import("overlay.zig");
const pin = @import("pin.zig");
const ref_scan = @import("ref_scan.zig");
const writer = @import("writer.zig");
const header = @import("header.zig");
const records = @import("../parser/record_store.zig");
const Schema = @import("../schema/metadata.zig").Schema;
const document = @import("../testing/step_fixture.zig").document;
const RecordStore = records.RecordStore;
const a = t.allocator;

const schemas = std.enums.values(Schema);
fn typeIndex(context: *const anyopaque, name: []const u8) ?u16 {
    const schema: *const Schema = @ptrCast(@alignCast(context));
    return schema.entityIndex(name);
}
fn typeName(context: *const anyopaque, id: u16) []const u8 {
    const schema: *const Schema = @ptrCast(@alignCast(context));
    return schema.entityName(id);
}

/// A minimal WASM-style owner: schema-bound store, sorted ID permutation,
/// an overlay and its pin registry. Single-threaded, so no lock.
pub const Model = struct {
    store: RecordStore,
    schema: Schema,
    order: []u32 = &.{},
    overlay: edit.EditOverlay,
    registry: pin.Registry = .{},
    identity: u64,
    headroom: u64 = std.math.maxInt(u64),
    allocator: std.mem.Allocator,

    pub fn open(allocator: std.mem.Allocator, bytes: []const u8, identity: u64) !*Model {
        return openImpl(allocator, bytes, identity, false);
    }

    pub fn openWithExtensions(allocator: std.mem.Allocator, bytes: []const u8, identity: u64) !*Model {
        return openImpl(allocator, bytes, identity, true);
    }

    fn openImpl(allocator: std.mem.Allocator, bytes: []const u8, identity: u64, comptime extensions: bool) !*Model {
        const name = records.schemaNameFromSource(bytes) orelse return error.UnknownSchema;
        const schema = Schema.forName(name) orelse return error.UnknownSchema;
        const self = try allocator.create(Model);
        errdefer allocator.destroy(self);
        self.* = .{ .store = undefined, .schema = schema, .overlay = undefined, .identity = identity, .allocator = allocator };
        const index = if (extensions) RecordStore.initOwnedWithExtensions else RecordStore.initOwnedWithLookup;
        self.store = try index(allocator, try allocator.dupe(u8, bytes), .{
            .context = &schemas[@backingInt(schema)],
            .entityIndex = typeIndex,
            .entityName = typeName,
            .entityCount = schema.entityCount(),
        });
        errdefer self.store.deinit();
        const count = self.store.count();
        for (1..@max(1, count)) |row| {
            if (self.store.express_ids.at(row - 1) < self.store.express_ids.at(row)) continue;
            self.order = try allocator.alloc(u32, count);
            for (self.order, 0..) |*entry, i| entry.* = @intCast(i);
            std.sort.pdq(u32, self.order, &self.store, less);
            break;
        }
        self.overlay = edit.EditOverlay.init(allocator, @intCast(count));
        return self;
    }
    fn less(store: *const RecordStore, left: u32, right: u32) bool {
        return store.express_ids.at(left) < store.express_ids.at(right);
    }
    fn find(context: *const anyopaque, id: u64) ?u32 {
        const self: *const Model = @ptrCast(@alignCast(context));
        var reader = @import("reader.zig").Reader.init(.{ .store = &self.store, .schema = self.schema }, if (self.order.len == 0) null else self.order);
        const row = reader.baseIndexOfExpressId(id);
        return if (row == @import("reader.zig").unresolved_entity_index) null else row;
    }
    pub fn base(self: *Model) edit.Base {
        return .{ .store = &self.store, .schema = self.schema, .lookup = .{ .context = self, .rowForId = find } };
    }
    pub fn host(self: *Model) pin.Host {
        return .{
            .registry = &self.registry,
            .overlay = &self.overlay,
            .base = self.base(),
            .id_order = if (self.order.len == 0) null else self.order,
            .allocator = self.allocator,
            .headroom = self.headroom,
            .identity = self.identity,
        };
    }
    pub fn stamp(self: *Model) pin.Stamp {
        return self.host().stamp();
    }
    pub fn acquire(self: *Model) !*pin.Snapshot {
        return pin.acquire(self.host(), null);
    }
    pub fn save(self: *Model) ![]u8 {
        return (try writer.buffered(self.allocator, self.base(), &self.overlay)).bytes;
    }
    pub fn deinit(self: *Model) void {
        self.registry.invalidate();
        std.debug.assert(self.registry.stats.live_snapshots == 0);
        self.overlay.deinit();
        self.allocator.free(self.order);
        self.store.deinit();
        self.allocator.destroy(self);
    }
    pub fn rowOf(self: *Model, id: u64) u32 {
        if (self.overlay.appendedRow(id)) |row| return row;
        return self.base().baseRowForId(id).?;
    }
    pub fn replace(self: *Model, id: u64, text: []const u8) !void {
        try self.overlay.replace(self.base(), self.rowOf(id), text);
    }
};

/// Save the pinned revision itself through the minimal-diff writer.
pub fn saveSnapshot(allocator: std.mem.Allocator, snapshot: *const pin.Snapshot) ![]u8 {
    const base: edit.Base = .{ .store = snapshot.reader.file, .schema = snapshot.reader.schema };
    const frozen = snapshot.overlay() orelse return allocator.dupe(u8, base.store.owned);
    return (try writer.buffered(allocator, base, @constCast(frozen))).bytes;
}

fn joined(allocator: std.mem.Allocator, value: pin.Header) ![]u8 {
    return std.mem.concat(allocator, u8, &value.spans);
}

/// Edges agree with the reopened pin's edges and, independently of the pin's
/// attribute iteration, with a plain statement scan of the reopened record.
fn expectEdges(edited: *const pin.Borrow, left: pin.Row, reopened: *const pin.Borrow, right: pin.Row) !void {
    var l = edited.outgoing(left);
    var r = reopened.outgoing(right);
    var plain = ref_scan.Scanner.init(reopened.record(right));
    while (l.next()) |edge| {
        try t.expectEqual(edge, r.next().?);
        try t.expectEqual(edge.target, plain.next().?);
    }
    try t.expectEqual(null, r.next());
    try t.expectEqual(null, plain.next());
}

/// The M2 exact reference contract on the reopened owner: holder IDs whose
/// record mentions `target`, from a full-slot scan that shares no code with
/// the pin's `Rows`, `Incoming` or `Outgoing`.
fn exactHolders(reopened: *const pin.Borrow, target: u64) ![]u64 {
    const owner = reopened.snapshot.owner_overlay.?;
    return edit.reference.exactHolders(owner, reopened.reader().editBase(), target, null, a);
}

fn roleAdmits(reopened: *const pin.Borrow, row: pin.Row, target: u64, role: pin.Role) !bool {
    if (role.type_id) |wanted| {
        const admitted = if (role.include_subtypes) reopened.schema().isA(row.type_id, wanted) else row.type_id == wanted;
        if (!admitted) return false;
    }
    const index = role.attribute orelse return true;
    const raw = reopened.attribute(row, index) orelse return false;
    var refs = ref_scan.Scanner.initFragment(raw);
    while (refs.next()) |found| if (found == target) return true;
    return false;
}

fn expectHolders(edited: *const pin.Borrow, reopened: *const pin.Borrow, target: u64, role: pin.Role) !void {
    var l = edited.incoming(target, role, null);
    var r = reopened.incoming(target, role, null);
    var seen: std.ArrayList(pin.Holder) = .empty;
    defer seen.deinit(a);
    while (try l.next()) |holder| {
        try seen.append(a, holder);
        const other = (try r.next()).?;
        try t.expectEqual(holder.row.id, other.row.id);
        try t.expectEqual(holder.row.type_id, other.row.type_id);
        try t.expectEqual(holder.attribute, other.attribute);
        try t.expectEqual(holder.member, other.member);
    }
    try t.expectEqual(null, try r.next());

    // Independent oracle: the distinct holder IDs equal the exact reference
    // contract's holders on the reopened owner, filtered by the role.
    var expected: std.ArrayList(u64) = .empty;
    defer expected.deinit(a);
    const exact = try exactHolders(reopened, target);
    defer a.free(exact);
    for (exact) |id| {
        if (try roleAdmits(reopened, reopened.byId(id).?, target, role)) try expected.append(a, id);
    }
    var found: std.ArrayList(u64) = .empty;
    defer found.deinit(a);
    for (seen.items) |holder| {
        if (found.items.len == 0 or found.items[found.items.len - 1] != holder.row.id) try found.append(a, holder.row.id);
    }
    std.mem.sort(u64, found.items, {}, std.sort.asc(u64));
    try t.expectEqualSlices(u64, expected.items, found.items);

    // A one-slot budget widened after every ScanBudget yields the same
    // holders in the same order, and the scan ends exactly once.
    var bounded = edited.incoming(target, role, 1);
    var index: usize = 0;
    while (true) {
        const holder = bounded.next() catch |err| switch (err) {
            error.ScanBudget => {
                try t.expectError(error.ScanBudget, bounded.next());
                bounded.extend(1);
                continue;
            },
            else => return err,
        } orelse break;
        try t.expectEqual(seen.items[index], holder);
        index += 1;
    }
    try t.expectEqual(seen.items.len, index);
    try t.expectEqual(l.scanned(), bounded.scanned());
}

fn expectSelection(edited: *const pin.Borrow, reopened: *const pin.Borrow, type_id: u16, subtypes: bool) !void {
    var l = edited.rowsOfType(type_id, subtypes);
    var r = reopened.rowsOfType(type_id, subtypes);
    var count: u32 = 0;
    while (try l.next()) |row| : (count += 1) try t.expectEqual(row.id, (try r.next()).?.id);
    try t.expectEqual(null, try r.next());
    const er = edited.reader();
    const rr = reopened.reader();
    try t.expectEqual(count, er.typeSelectionCount(type_id, subtypes));
    try t.expectEqual(count, rr.typeSelectionCount(type_id, subtypes));
    // The #381 type query keeps slot order; compare it as a set.
    const left = try a.alloc(u64, count);
    defer a.free(left);
    const right = try a.alloc(u64, count);
    defer a.free(right);
    try t.expect(er.typeSelectionIds(type_id, @intFromBool(subtypes), left));
    try t.expect(rr.typeSelectionIds(type_id, @intFromBool(subtypes), right));
    std.mem.sort(u64, left, {}, std.sort.asc(u64));
    std.mem.sort(u64, right, {}, std.sort.asc(u64));
    try t.expectEqualSlices(u64, right, left);
}

/// Every M4-A read contract on a pinned edited revision equals the same
/// read on an independently reopened save of that revision: header,
/// encoding, schema, saved-order rows, descriptors, values, references,
/// inverse scans, ID lookups (including `probes`, live or not) and type selections.
pub fn expectSameRevision(edited: *const pin.Borrow, reopened: *const pin.Borrow, probes: []const u64) !void {
    const left_header = try joined(a, try edited.header());
    defer a.free(left_header);
    const right_header = try joined(a, try reopened.header());
    defer a.free(right_header);
    try t.expectEqualStrings(right_header, left_header);
    try t.expectEqual(reopened.encoding(), edited.encoding());
    try t.expectEqualStrings(reopened.schemaName(), edited.schemaName());
    try t.expectEqual(reopened.schema(), edited.schema());
    try t.expectEqual(reopened.count(), edited.count());

    var seen: std.AutoArrayHashMapUnmanaged(u16, void) = .empty;
    defer seen.deinit(a);
    var ids: std.ArrayList(u64) = .empty;
    defer ids.deinit(a);
    var left = edited.rows();
    var right = reopened.rows();
    while (try left.next()) |l| {
        const r = (try right.next()).?;
        try t.expectEqual(r.id, l.id);
        try t.expectEqual(r.type_id, l.type_id);
        try ids.append(a, l.id);
        try seen.put(a, l.type_id, {});
        try t.expectEqualStrings(try reopened.statement(r), try edited.statement(l));
        // Descriptor through both the pin API and the shared #381 accessors.
        try t.expectEqual(reopened.attributeCount(r), edited.attributeCount(l));
        try t.expectEqual(reopened.reader().attrCountAt(r.slot), edited.reader().attrCountAt(l.slot));
        try t.expectEqual(reopened.reader().idAt(r.slot), edited.reader().idAt(l.slot));
        try t.expectEqual(reopened.reader().liveType(r.slot), edited.reader().liveType(l.slot));
        const guid = edited.rootGuid(l);
        try t.expectEqual(reopened.rootGuid(r) == null, guid == null);
        if (guid) |payload| try t.expectEqualStrings(reopened.rootGuid(r).?, payload);
        for (0..edited.attributeCount(l)) |i| {
            const index: u32 = @intCast(i);
            try t.expectEqualStrings(reopened.attribute(r, index).?, edited.attribute(l, index).?);
            const lv = try edited.value(l, &.{index});
            const rv = try reopened.value(r, &.{index});
            try t.expectEqual(rv.kind, lv.kind);
            try t.expectEqualStrings(rv.text, lv.text);
            try t.expectEqualStrings(rv.payload, lv.payload);
            var bad: usize = 0;
            const shared = try edited.reader().valueAt(l.slot, &.{index}, &bad);
            try t.expectEqualStrings(rv.text, shared.text);
        }
        try expectEdges(edited, l, reopened, r);
        try t.expectEqual(l, edited.byId(l.id).?);
        try t.expectEqual(r, reopened.byId(r.id).?);
        try t.expectEqual(l.slot, edited.reader().find(l.id).?);
    }
    try t.expectEqual(null, try right.next());
    try t.expectEqual(@as(usize, edited.count()), ids.items.len);
    for (probes) |id| {
        const l = edited.byId(id);
        const r = reopened.byId(id);
        try t.expectEqual(r == null, l == null);
        if (l) |row| {
            try t.expectEqual(r.?.id, row.id);
            try t.expectEqual(r.?.type_id, row.type_id);
        }
    }

    const schema = edited.schema();
    const counts = try a.alloc(u64, schema.entityCount());
    defer a.free(counts);
    const expected = try a.alloc(u64, schema.entityCount());
    defer a.free(expected);
    edited.reader().fillTypeCounts(counts);
    reopened.reader().fillTypeCounts(expected);
    try t.expectEqualSlices(u64, expected, counts);
    for (seen.keys()) |type_id| {
        try expectSelection(edited, reopened, type_id, false);
        try expectSelection(edited, reopened, type_id, true);
    }
    for ([_][]const u8{ "IFCROOT", "IFCREPRESENTATIONITEM", "IFCPRODUCT" }) |name| {
        if (schema.entityIndex(name)) |type_id| try expectSelection(edited, reopened, type_id, true);
    }
    // Inverse scans for every live target, unscoped and role-scoped.
    for (ids.items) |id| {
        try expectHolders(edited, reopened, id, .{});
        for (seen.keys()) |type_id| try expectHolders(edited, reopened, id, .{ .type_id = type_id, .attribute = 0 });
    }
}

/// Reopen `bytes` as an unedited owner and compare it with `snapshot`.
pub fn expectMatchesBytes(snapshot: *const pin.Snapshot, bytes: []const u8, probes: []const u64) !void {
    const saved = try saveSnapshot(a, snapshot);
    defer a.free(saved);
    try t.expectEqualStrings(bytes, saved);
    const reopened = try Model.open(a, bytes, 0xdead);
    defer reopened.deinit();
    const oracle = try reopened.acquire();
    defer oracle.releaseLocked();
    var left = try pin.Borrow.begin(snapshot);
    defer left.end();
    var right = try pin.Borrow.begin(oracle);
    defer right.end();
    try expectSameRevision(&left, &right, probes);
}

const Checkpoint = struct { snapshot: *pin.Snapshot, bytes: []u8 };

fn checkpoint(model: *Model, list: *std.ArrayList(Checkpoint)) !void {
    const snapshot = try model.acquire();
    errdefer snapshot.releaseLocked();
    const bytes = try model.save();
    errdefer a.free(bytes);
    try list.append(a, .{ .snapshot = snapshot, .bytes = bytes });
}

fn wallFor(schema: Schema) []const u8 {
    return switch (schema) {
        .ifc2x3 => "#9007199254740993=IFCWALL('0123456789ABCDEFGHIJKL',$,'Wall',$,$,#70,$,$);",
        else => "#9007199254740993=IFCWALL('0123456789ABCDEFGHIJKL',$,'Wall',$,$,#70,$,$,.NOTDEFINED.);",
    };
}

pub fn scenarioSource(comptime schema: Schema) []const u8 {
    const name = switch (schema) {
        .ifc2x3 => "IFC2X3",
        .ifc4 => "IFC4",
        .ifc4x3_add2 => "IFC4X3_ADD2",
    };
    // Descending sparse IDs force the owner's sorted permutation.
    return comptime document(name, &.{
        wallFor(schema),
        "#900=IFCPROPERTYSINGLEVALUE('Label',$,IFCLABEL('Old'),$);",
        "#70=IFCLOCALPLACEMENT($,#60);",
        "#60=IFCAXIS2PLACEMENT3D(#50,$,$);",
        "#50=IFCCARTESIANPOINT((0.,0.,0.));",
        "#40=IFCCARTESIANPOINT((1.,2.,3.));",
    });
}

fn print(buffer: []u8, comptime format: []const u8, args: anytype) ![]const u8 {
    return std.fmt.bufPrint(buffer, format, args);
}

fn runScenario(comptime schema: Schema) !void {
    const model = try Model.open(a, scenarioSource(schema), 7);
    defer model.deinit();
    const base = model.base();
    const o = &model.overlay;
    var points: std.ArrayList(Checkpoint) = .empty;
    defer {
        for (points.items) |item| {
            item.snapshot.releaseLocked();
            a.free(item.bytes);
        }
        points.deinit(a);
    }
    var buffer: [256]u8 = undefined;
    try checkpoint(model, &points); // rev 0

    // Replacement, a replaced point reached through unchanged rows, two
    // appends created out of ID order and a tombstone.
    try o.begin();
    try model.replace(900, "#900=IFCPROPERTYSINGLEVALUE('Label',$,IFCLABEL('New'),$);");
    try model.replace(50, "#50=IFCCARTESIANPOINT((5.,0.,0.));");
    const first = try o.reserveIds(base, 2);
    _ = try o.create(base, try print(&buffer, "#{d}=IFCCARTESIANPOINT((7.,8.,9.));", .{first + 1}));
    _ = try o.create(base, try print(&buffer, "#{d}=IFCCARTESIANPOINT((4.,5.,6.));", .{first}));
    try o.delete(base, model.rowOf(40));
    _ = try o.commit(base);
    try checkpoint(model, &points); // rev 1

    // Abort leaves the stamp, so reacquisition shares the head snapshot.
    const shared_before = model.registry.stats.shared;
    try o.begin();
    try model.replace(900, "#900=IFCPROPERTYSINGLEVALUE('Label',$,IFCLABEL('Aborted'),$);");
    const during = try model.acquire(); // committed data while staged
    o.abort();
    try t.expect(during == points.items[1].snapshot);
    during.releaseLocked();
    try t.expectEqual(shared_before + 1, model.registry.stats.shared);

    // An append that references an append, and a rewired reference.
    try o.begin();
    const third = try o.reserveIds(base, 1);
    _ = try o.create(base, try print(&buffer, "#{d}=IFCAXIS2PLACEMENT3D(#{d},$,$);", .{ third, first }));
    try model.replace(60, try print(&buffer, "#60=IFCAXIS2PLACEMENT3D(#{d},$,$);", .{first + 1}));
    _ = try o.commit(base);
    try checkpoint(model, &points); // rev 2

    try o.begin();
    try header.stage(o, base, .{ .timestamp = "2026-11-22T10:00:00", .authors = &.{"M4-A"}, .originating_system = "pin test" });
    _ = try o.commit(base);
    try checkpoint(model, &points); // rev 3 (header)

    _ = try o.undo();
    try checkpoint(model, &points); // rev 4 = rev 2 content
    _ = try o.redo();
    try checkpoint(model, &points); // rev 5 = rev 3 content
    _ = try o.undo();
    _ = try o.undo();
    try checkpoint(model, &points); // rev 7 = rev 1 content
    try o.begin(); // Discard the redo branch with an appended tombstone.
    try o.delete(base, model.rowOf(first));
    _ = try o.commit(base);
    try checkpoint(model, &points); // rev 8

    const probes = [_]u64{ 40, first, first + 1, third, third + 1, 1, std.math.maxInt(u64) };
    for (points.items) |item| try expectMatchesBytes(item.snapshot, item.bytes, &probes);

    // Clear relocates live bodies and frees history chunks. A new large body
    // would then reuse a freed chunk, except chunks a pin still reads.
    model.registry.invalidate();
    const reused = try clearAndOverflow(model);
    for (points.items) |item| {
        for (item.snapshot.chunks) |chunk| {
            try t.expect(o.arena.chunks.items[chunk].pins != 0);
            try t.expect(chunk != reused);
        }
        try expectMatchesBytes(item.snapshot, item.bytes, &probes);
    }
    try t.expectEqual(@as(u32, @intCast(points.items.len)), model.registry.stats.live_snapshots);
    try t.expect(model.registry.head == null);
}

/// Clear history, then commit one body just larger than the fresh tail so
/// the arena must take a free chunk. Returns the chunk that body landed in.
fn clearAndOverflow(model: *Model) !u32 {
    const o = &model.overlay;
    _ = try o.clearHistory(std.math.maxInt(u64));
    const tail = o.arena.chunks.items[o.arena.active.items[o.arena.active.items.len - 1]];
    const prefix = "#900=IFCPROPERTYSINGLEVALUE('Label',$,IFCLABEL('";
    const suffix = "'),$);";
    const length = tail.bytes.len - tail.used + 1;
    try t.expect(length <= o.arena.chunk_bytes);
    const text = try a.alloc(u8, length);
    defer a.free(text);
    @memcpy(text[0..prefix.len], prefix);
    @memset(text[prefix.len .. length - suffix.len], 'z');
    @memcpy(text[length - suffix.len ..], suffix);
    try o.begin();
    try model.replace(900, text);
    _ = try o.commit(model.base());
    const state = o.state(model.base(), model.rowOf(900));
    return state.record.handle.arena.chunk;
}

test "pinned reads equal save/reopen on IFC2X3, IFC4 and IFC4X3 across edits, abort, undo/redo and clear" {
    try runScenario(.ifc2x3);
    try runScenario(.ifc4);
    try runScenario(.ifc4x3_add2);
}
