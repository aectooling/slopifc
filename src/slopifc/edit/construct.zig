//! Shared column validation, interning and direct STEP emission for M3
//! builders. Intern IDs form a prefix of the reserved batch range.
const std = @import("std");
pub const edit = @import("overlay.zig");
const memory = @import("memory.zig");
const storage = @import("arena.zig");
const checks = @import("checks.zig");
const strings = @import("../parser/step_string.zig");
const lazy = @import("../parser/lazy_value.zig");
const real = @import("real.zig");
const intern = @import("authoring_intern.zig");
pub const Key = intern.Key;
pub const Clock = @import("meshes.zig").Clock;
pub const Poller = @import("meshes.zig").Poller;
pub const now = @import("meshes.zig").now;

pub const Metrics = struct {
    upper_bound: u64 = 0,
    body_bytes: u64 = 0,
    checks_ms: f64 = 0,
    interning_ms: f64 = 0,
    formatting_ms: f64 = 0,
    assembly_ms: f64 = 0,
    bookkeeping_ms: f64 = 0,
};

pub const Vec3 = [3]f64;
pub const FrameColumns = struct {
    positions: []const Vec3,
    /// Both axis columns may be omitted for the identity orientation.
    axes: []const Vec3 = &.{},
    ref_directions: []const Vec3 = &.{},

    /// `column` names the frame group in refusals, such as `placements`.
    pub fn validate(self: FrameColumns, o: *edit.EditOverlay, count: usize, comptime column: []const u8) !void {
        if (self.positions.len != count) return fail(o, error.InvalidPlacementColumns, .{ .column = column ++ ".positions" });
        if (self.axes.len != self.ref_directions.len or (self.axes.len != 0 and self.axes.len != count))
            return fail(o, error.InvalidPlacementColumns, .{ .column = if (self.axes.len == 0 or self.axes.len == count) column ++ ".refDirections" else column ++ ".axes" });
        for (self.positions, 0..) |point, i| finite(&point) catch |err| return fail(o, err, .{ .row = @intCast(i), .column = column ++ ".positions" });
        for (self.axes, self.ref_directions, 0..) |axis, ref_dir, i| {
            const row: u32 = @intCast(i);
            const z = unit(axis) catch |err| return fail(o, err, .{ .row = row, .column = column ++ ".axes" });
            _ = placementY(z, ref_dir) catch |err| return fail(o, err, .{ .row = row, .column = column ++ ".refDirections" });
        }
    }
};

pub const Failure = edit.BuilderFailure;

/// Record refusal context and return `err`. Context recorded by a nested
/// check is more specific and wins; the caller fills only missing fields.
pub fn fail(o: *edit.EditOverlay, err: anytype, failure: Failure) @TypeOf(err) {
    var merged = failure;
    if (o.last_builder_failure) |inner| {
        if (inner.row) |row| merged.row = row;
        if (inner.column.len != 0) merged.column = inner.column;
        if (inner.entity != 0) merged.entity = inner.entity;
        if (inner.entity_type.len != 0) merged.entity_type = inner.entity_type;
        if (inner.detail_len != 0) {
            merged.detail_buf = inner.detail_buf;
            merged.detail_len = inner.detail_len;
            merged.detail_kind = inner.detail_kind;
        }
        if (inner.required_bytes != 0) merged.required_bytes = inner.required_bytes;
        if (inner.ring) |ring| merged.ring = ring;
        if (inner.table_row) |row| merged.table_row = row;
    }
    o.last_builder_failure = merged;
    return err;
}

pub fn finite(values: []const f64) !void {
    for (values) |value| if (!std.math.isFinite(value)) return error.NonFiniteReal;
}

pub fn unit(v: Vec3) !Vec3 {
    try finite(&v);
    const max = @max(@abs(v[0]), @abs(v[1]), @abs(v[2]));
    if (max == 0) return error.InvalidDirection;
    const x = v[0] / max;
    const y = v[1] / max;
    const z = v[2] / max;
    const len = @sqrt(x * x + y * y + z * z);
    return .{ x / len, y / len, z / len };
}

pub fn cross(a: Vec3, b: Vec3) Vec3 {
    return .{ a[1] * b[2] - a[2] * b[1], a[2] * b[0] - a[0] * b[2], a[0] * b[1] - a[1] * b[0] };
}

/// Given a unit Z, the cross product length is the sine of the angle.
/// Reject near-parallel axes before normalizing an unstable direction.
pub fn placementY(z: Vec3, ref_dir: Vec3) !Vec3 {
    const y = cross(z, try unit(ref_dir));
    if (y[0] * y[0] + y[1] * y[1] + y[2] * y[2] <= 1e-20) return error.InvalidPlacementAxes;
    return unit(y);
}

/// IfcFirstProjAxis: project RefDirection onto the plane normal to Axis.
/// The double cross avoids cancellation from subtracting nearly equal vectors.
pub fn placementX(axis: Vec3, ref_dir: Vec3) !Vec3 {
    const z = try unit(axis);
    var x = try unit(cross(try placementY(z, ref_dir), z));
    // The double cross can introduce -0 even for exact cardinal directions.
    // Intern and serialize the projected vector with a single spelling of zero.
    for (&x) |*component| {
        if (component.* == 0) component.* = 0;
    }
    return x;
}

test "placement projection does not introduce negative zero into STEP directions" {
    const x = try placementX(.{ 0, 0, 1 }, .{ 0, 1, 0 });
    var buf: [400]u8 = undefined;
    for (x, [_][]const u8{ "0.", "1.", "0." }) |component, expected| {
        try std.testing.expectEqualStrings(expected, try real.encode(f64, component, &buf));
    }
}

test "placement projects rounded and skew references and rejects degenerate frames" {
    const x = try placementX(.{ -0.039968, 0, 0.999201 }, .{ 0.9992, 0, 0.039968 });
    try std.testing.expectApproxEqAbs(@as(f64, 0), -0.039968 * x[0] + 0.999201 * x[2], 1e-15);
    try std.testing.expectEqual(Vec3{ 0, 1, 0 }, try placementX(.{ 0, 0, 2 }, .{ 0, 3, 4 }));
    try std.testing.expectError(error.InvalidPlacementAxes, placementX(.{ 0, 0, 2 }, .{ 1e-12, 0, -1 }));
    try std.testing.expectError(error.InvalidDirection, placementX(.{ 0, 0, 1 }, .{ 0, 0, 0 }));
}

test "frame validation accepts rounded directions and identifies the parallel row" {
    var o = edit.EditOverlay.init(std.testing.allocator, 0);
    defer o.deinit();
    const frames: FrameColumns = .{
        .positions = &.{ .{ 0, 0, 0 }, .{ 1, 0, 0 } },
        .axes = &.{ .{ -0.039968, 0, 0.999201 }, .{ 0, 0, 1 } },
        .ref_directions = &.{ .{ 0.9992, 0, 0.039968 }, .{ 0, 0, 4 } },
    };
    try std.testing.expectError(error.InvalidPlacementAxes, frames.validate(&o, 2, "placements"));
    try std.testing.expectEqual(@as(u32, 1), o.last_builder_failure.?.row.?);
    try std.testing.expectEqualStrings("placements.refDirections", o.last_builder_failure.?.column);
}

pub const Plan = struct {
    o: *edit.EditOverlay,
    base: edit.Base,
    first: u64,
    keys: std.ArrayHashMapUnmanaged(Key, void, intern.KeyArrayContext, true) = .empty,
    /// Per key, the range of `lists` holding a list key's references.
    spans: std.ArrayList(Span) = .empty,
    lists: std.ArrayList(u64) = .empty,
    /// Encoded bound of the list references beyond the fixed record bound.
    list_bound: u64 = 0,
    poller: Poller,

    const Span = struct { start: usize = 0, len: usize = 0 };

    pub fn init(o: *edit.EditOverlay, base: edit.Base) !Plan {
        if (!base.schemaBound()) return error.AuthoringRequiresSchema;
        var poller: Poller = .of(o);
        try poller.check();
        return .{ .o = o, .base = base, .first = try o.nextAvailableId(base), .poller = poller };
    }

    pub fn deinit(self: *Plan) void {
        self.keys.deinit(self.o.allocator);
        self.spans.deinit(self.o.allocator);
        self.lists.deinit(self.o.allocator);
    }

    fn lookupIntern(self: *const Plan, key: Key) ?intern.Entry {
        return self.o.lookupIntern(self.base, key);
    }

    pub fn add(self: *Plan, key: Key) !u64 {
        try self.poller.tick(1);
        if (self.lookupIntern(key)) |entry| return entry.id;
        if (self.keys.getIndex(key)) |index| return self.first + index;
        return self.push(key, .{});
    }

    fn push(self: *Plan, key: Key, span: Span) !u64 {
        const next = try std.math.add(u64, self.first, self.keys.count());
        try self.spans.ensureUnusedCapacity(self.o.allocator, 1);
        try self.keys.putNoClobber(self.o.allocator, key, {});
        self.spans.appendAssumeCapacity(span);
        return next;
    }

    /// Intern a record whose references are a head ID and a list: a polyline
    /// (head 0, its points) or a profile with voids (its outer curve, then
    /// its inner curves).
    pub fn addList(self: *Plan, kind: intern.Kind, head: u64, ids: []const u64) !u64 {
        std.debug.assert(ids.len != 0);
        try self.poller.tick(ids.len);
        var salt: u64 = 0;
        while (true) : (salt += 1) {
            const key: Key = .list(kind, head, ids, salt);
            if (self.lookupIntern(key)) |entry| {
                if (self.liveListMatches(entry.id, kind, head, ids)) return entry.id;
                continue;
            }
            if (self.keys.getIndex(key)) |index| {
                const span = self.spans.items[index];
                if (std.mem.eql(u64, self.lists.items[span.start..][0..span.len], ids)) return self.first + index;
                continue;
            }
            const start = self.lists.items.len;
            try self.lists.appendSlice(self.o.allocator, ids);
            errdefer self.lists.shrinkRetainingCapacity(start);
            self.list_bound += (@as(u64, ids.len) + 1) * ref_bound;
            return self.push(key, .{ .start = start, .len = ids.len });
        }
    }

    fn liveListMatches(self: *Plan, id: u64, kind: intern.Kind, head: u64, ids: []const u64) bool {
        const entry = lookup(self.o, self.base, id) orelse return false;
        var refs = @import("ref_scan.zig").Scanner.init(self.o.bytes(self.base, entry));
        if (kind == .arbitrary_voids and refs.next() != head) return false;
        for (ids) |expected| if (refs.next() != expected) return false;
        if (kind == .polyline and refs.next() != ids[0]) return false;
        return refs.next() == null;
    }

    pub fn point(self: *Plan, position: Vec3) !u64 {
        return self.add(.reals(.point3, &position));
    }

    pub fn direction(self: *Plan, v: Vec3) !u64 {
        return self.add(.reals(.direction, &v));
    }

    pub fn axis3(self: *Plan, location: u64, axis: u64, ref_dir: u64) !u64 {
        return self.add(.refs(.axis3, .{ location, axis, ref_dir }));
    }

    pub fn placement(self: *Plan, frames: FrameColumns, i: usize) !u64 {
        const location = try self.point(frames.positions[i]);
        if (frames.axes.len == 0) return self.axis3(location, 0, 0);
        const axis = try self.direction(try unit(frames.axes[i]));
        const ref_dir = try self.direction(try placementX(frames.axes[i], frames.ref_directions[i]));
        return self.axis3(location, axis, ref_dir);
    }

    pub fn encode(self: *Plan, rows: u64, extra: u64, metrics: *Metrics, clock: Clock) !Encoder {
        try self.poller.check();
        const start = now(clock);
        const count = std.math.cast(u32, rows + self.keys.count()) orelse return error.SlotOverflow;
        if (@as(u64, count) * @sizeOf(u32) > std.math.maxInt(usize)) return memory.unknownOutOfMemory();
        metrics.upper_bound = @as(u64, count) * fixed_bound + extra + self.list_bound;
        const used_interns = self.o.effectiveInternCount();
        const cached = @min(self.keys.count(), intern.max_entries -| used_interns);
        if (memory.is_wasm) memory.setBulkBound(metrics.upper_bound + @as(u64, count) * @sizeOf(u32) +
            @as(u64, cached) * @sizeOf(Key) + storage.page_bytes);
        errdefer if (memory.is_wasm) memory.setBulkBound(0);
        const batch = try self.o.beginBulk(self.base, count);
        batch.cross_range_refs = true;
        std.debug.assert(batch.ids.first == self.first);
        if (cached != 0) batch.intern_keys = try self.o.allocator.dupe(Key, self.keys.keys()[0..cached]);
        metrics.bookkeeping_ms += now(clock) - start;
        var out: Encoder = .{
            .o = self.o,
            .type_ids = typeIds(self.base),
            .schema = self.base.schema,
            .batch = batch,
            .chunk_bytes = @intCast(@min(1024 * 1024, std.mem.alignForward(u64, metrics.upper_bound, storage.page_bytes))),
            .metrics = metrics,
            .clock = clock,
            .poller = self.poller,
        };
        out.assembly_start = now(clock);
        out.setup_ms = metrics.bookkeeping_ms;
        for (self.keys.keys(), self.spans.items) |key, span| try out.writeIntern(key, self.lists.items[span.start..][0..span.len]);
        return out;
    }
};

pub const RecordKind = enum {
    IFCCARTESIANPOINT,
    IFCDIRECTION,
    IFCAXIS1PLACEMENT,
    IFCAXIS2PLACEMENT2D,
    IFCAXIS2PLACEMENT3D,
    IFCRECTANGLEPROFILEDEF,
    IFCCIRCLEPROFILEDEF,
    IFCISHAPEPROFILEDEF,
    IFCCIRCLEHOLLOWPROFILEDEF,
    IFCRECTANGLEHOLLOWPROFILEDEF,
    IFCPOLYLINE,
    IFCARBITRARYCLOSEDPROFILEDEF,
    IFCARBITRARYPROFILEDEFWITHVOIDS,
    IFCEXTRUDEDAREASOLID,
    IFCREVOLVEDAREASOLID,
    IFCLOCALPLACEMENT,
    IFCSHAPEREPRESENTATION,
    IFCPRODUCTDEFINITIONSHAPE,
    IFCWALL,
    IFCBEAM,
    IFCCOLUMN,
    IFCSLAB,
    IFCBUILDINGELEMENTPROXY,
    IFCFURNITURE,
    IFCFURNISHINGELEMENT,
    IFCDOOR,
    IFCWINDOW,
    IFCSPACE,
    IFCMEMBER,
    IFCPLATE,
    IFCFOOTING,
    IFCRAILING,
    IFCSTAIR,
    IFCSTAIRFLIGHT,
    IFCCOVERING,
    IFCWALLSTANDARDCASE,
    IFCPIPESEGMENT,
    IFCDUCTSEGMENT,
    IFCCABLECARRIERSEGMENT,
    IFCCABLESEGMENT,
    IFCELEMENTASSEMBLY,
    IFCROOF,
    IFCRAMP,
    IFCCURTAINWALL,
    IFCBUILDINGELEMENTPART,
    IFCBUILDINGSTOREY,
    IFCRELAGGREGATES,
    IFCRELADHERESTOELEMENT,
    IFCRELVOIDSELEMENT,
    IFCRELCONTAINEDINSPATIALSTRUCTURE,
    IFCREPRESENTATIONMAP,
    IFCCARTESIANTRANSFORMATIONOPERATOR3D,
    IFCCARTESIANTRANSFORMATIONOPERATOR3DNONUNIFORM,
    IFCMAPPEDITEM,
};

const TypeIDs = std.EnumArray(RecordKind, ?u16);
fn typeIds(base: edit.Base) TypeIDs {
    var ids: TypeIDs = .initUndefined();
    for (std.enums.values(RecordKind)) |kind| ids.set(kind, base.schema.entityIndex(@tagName(kind)));
    return ids;
}
const fixed_bound = 256;
pub const ref_bound = 22; // comma, # and up to twenty decimal digits

pub fn endGrowth() void {
    if (memory.is_wasm) memory.setBulkBound(0);
}

pub const Encoder = struct {
    o: *edit.EditOverlay,
    schema: @import("../schema/metadata.zig").Schema,
    type_ids: TypeIDs,
    batch: *edit.bulk.Batch,
    chunk_bytes: usize,
    metrics: *Metrics,
    clock: Clock,
    poller: Poller,
    row: u32 = 0,
    assembly_start: f64 = 0,
    setup_ms: f64 = 0,

    pub fn id(self: *const Encoder) u64 {
        return self.batch.ids.first + self.row;
    }

    pub fn begin(self: *Encoder, kind: RecordKind, extra: u64) !Record {
        const type_id = self.type_ids.get(kind) orelse return error.UnsupportedAuthoringType;
        return self.beginType(type_id, @tagName(kind), extra);
    }

    pub fn beginType(self: *Encoder, type_id: u16, type_name: []const u8, extra: u64) !Record {
        const bound = std.math.cast(usize, fixed_bound + extra) orelse return error.RecordTooLarge;
        try self.poller.tick(1 + extra / 64);
        const tail = if (self.row == 0) null else self.o.arena.chunks.items[self.batch.chunks.getLast().index];
        const acquire = if (tail) |chunk| chunk.dedicated or bound > self.chunk_bytes or chunk.bytes.len - chunk.used < bound else true;
        const start = if (acquire) now(self.clock) else 0;
        if (self.batch.types.items.len == 0 or self.batch.types.getLast().type_id != type_id) {
            try self.batch.types.append(self.o.allocator, .{ .first = self.row, .type_id = type_id });
        }
        const region = try self.batch.beginRecord(&self.o.arena, self.row, bound, self.chunk_bytes);
        if (acquire) self.metrics.bookkeeping_ms += now(self.clock) - start;
        var item: Record = .{
            .handle = region.handle,
            .buf = region.bytes,
            .metrics = self.metrics,
            .clock = self.clock,
            .bulk_text_bytes = &self.o.pending.?.bulk_text_bytes,
        };
        item.ref(self.id());
        item.put("=");
        item.put(type_name);
        item.put("(");
        return item;
    }

    pub fn finish(self: *Encoder, item: *Record) void {
        item.put(");\n");
        self.batch.finishRecord(&self.o.arena, self.row, item.handle, item.pos);
        self.row += 1;
    }

    pub fn done(self: *Encoder) void {
        self.metrics.body_bytes = self.batch.used_bytes;
        self.metrics.assembly_ms = @max(0, now(self.clock) - self.assembly_start - self.metrics.formatting_ms -
            (self.metrics.bookkeeping_ms - self.setup_ms));
        std.debug.assert(self.row == self.batch.ids.count and self.metrics.body_bytes <= self.metrics.upper_bound);
    }

    pub fn point(self: *Encoder, position: Vec3) !u64 {
        const result = self.id();
        var item = try self.begin(.IFCCARTESIANPOINT, 0);
        item.tuple(&position);
        self.finish(&item);
        return result;
    }

    pub fn direction(self: *Encoder, vector: Vec3) !u64 {
        const result = self.id();
        var item = try self.begin(.IFCDIRECTION, 0);
        item.tuple(&vector);
        self.finish(&item);
        return result;
    }

    pub fn placement(self: *Encoder, location: u64, axis: u64, ref_dir: u64) !void {
        var item = try self.begin(.IFCAXIS2PLACEMENT3D, 0);
        item.ref(location);
        item.put(",");
        item.optionalRef(axis);
        item.put(",");
        item.optionalRef(ref_dir);
        self.finish(&item);
    }

    pub fn shape(self: *Encoder, context: u64, kind: ShapeKind, items: []const u64) !u64 {
        const result = self.id();
        var item = try self.begin(.IFCSHAPEREPRESENTATION, @as(u64, items.len) * ref_bound);
        item.ref(context);
        item.put(",'Body','");
        item.put(@tagName(kind));
        item.put("',(");
        for (items, 0..) |id_, i| {
            if (i != 0) item.put(",");
            item.ref(id_);
        }
        item.put(")");
        self.finish(&item);
        return result;
    }

    fn writeIntern(self: *Encoder, key: Key, list: []const u64) !void {
        const kind: RecordKind = switch (key.kind) {
            .point2, .point3 => .IFCCARTESIANPOINT,
            .direction => .IFCDIRECTION,
            .axis1 => .IFCAXIS1PLACEMENT,
            .axis2 => .IFCAXIS2PLACEMENT2D,
            .axis3 => .IFCAXIS2PLACEMENT3D,
            .rectangle => .IFCRECTANGLEPROFILEDEF,
            .circle => .IFCCIRCLEPROFILEDEF,
            .i_shape => .IFCISHAPEPROFILEDEF,
            .circle_hollow => .IFCCIRCLEHOLLOWPROFILEDEF,
            .rectangle_hollow => .IFCRECTANGLEHOLLOWPROFILEDEF,
            .polyline => .IFCPOLYLINE,
            .arbitrary_closed => .IFCARBITRARYCLOSEDPROFILEDEF,
            .arbitrary_voids => .IFCARBITRARYPROFILEDEFWITHVOIDS,
        };
        var item = try self.begin(kind, (@as(u64, list.len) + 1) * ref_bound);
        switch (key.kind) {
            .point2, .point3, .direction => {
                const tuple: [3]f64 = @bitCast(key.values[0..3].*);
                item.tuple(tuple[0..if (key.kind == .point2) @as(usize, 2) else 3]);
            },
            .axis1, .axis2, .axis3 => {
                item.ref(key.values[0]);
                item.put(",");
                item.optionalRef(key.values[1]);
                if (key.kind == .axis3) {
                    item.put(",");
                    item.optionalRef(key.values[2]);
                }
            },
            .rectangle, .circle, .i_shape, .circle_hollow, .rectangle_hollow => {
                item.put(".AREA.,$,");
                item.optionalRef(key.values[4]);
                const count: usize = switch (key.kind) {
                    .rectangle, .circle_hollow => 2,
                    .circle => 1,
                    .rectangle_hollow => 3,
                    .i_shape => 4,
                    else => unreachable,
                };
                for (key.values[0..count]) |bits| {
                    item.put(",");
                    item.number(@bitCast(bits));
                }
                if (key.kind == .i_shape) item.put(if (self.schema == .ifc2x3) ",$" else ",$,$,$");
                if (key.kind == .rectangle_hollow) item.put(",$,$");
            },
            .polyline => {
                // Closed by repeating the first point.
                item.put("(");
                for (list) |vertex| {
                    item.ref(vertex);
                    item.put(",");
                }
                item.ref(list[0]);
                item.put(")");
            },
            .arbitrary_closed => {
                item.put(".AREA.,$,");
                item.ref(key.values[0]);
            },
            .arbitrary_voids => {
                item.put(".AREA.,$,");
                item.ref(key.values[0]);
                item.put(",(");
                for (list, 0..) |curve, i| {
                    if (i != 0) item.put(",");
                    item.ref(curve);
                }
                item.put(")");
            },
        }
        self.finish(&item);
    }
};

pub const Record = struct {
    handle: storage.Handle,
    buf: []u8,
    pos: usize = 0,
    metrics: *Metrics,
    clock: Clock,
    bulk_text_bytes: *usize,

    pub inline fn put(self: *Record, bytes: []const u8) void {
        const p = self.pos;
        if (bytes.len == 1) {
            self.buf[p] = bytes[0];
        } else {
            @memcpy(self.buf[p..][0..bytes.len], bytes);
        }
        self.pos = p + bytes.len;
    }

    pub inline fn ref(self: *Record, id: u64) void {
        const p = self.pos;
        self.buf[p] = '#';
        self.pos = p + 1 + real.formatU64(self.buf[p + 1 ..], id);
    }

    pub inline fn optionalRef(self: *Record, id: u64) void {
        if (id == 0) {
            self.buf[self.pos] = '$';
            self.pos += 1;
        } else self.ref(id);
    }

    pub fn text(self: *Record, bytes: []const u8) void {
        const start = now(self.clock);
        const offset = self.pos;
        var w = std.Io.Writer.fixed(self.buf[offset..]);
        edit.values.writeStep(.{ .string = bytes }, &w) catch unreachable;
        self.pos = offset + w.end;
        if (w.end > self.bulk_text_bytes.*) self.bulk_text_bytes.* = w.end;
        self.metrics.formatting_ms += now(self.clock) - start;
    }

    pub fn number(self: *Record, value: f64) void {
        const start = now(self.clock);
        self.pos += real.encodeInto(f64, value, self.buf[self.pos..]) catch unreachable;
        self.metrics.formatting_ms += now(self.clock) - start;
    }

    pub fn tuple(self: *Record, values: []const f64) void {
        self.put("(");
        for (values, 0..) |value, i| {
            if (i != 0) self.put(",");
            self.number(value);
        }
        self.put(")");
    }
};

pub fn lookup(o: *edit.EditOverlay, base: edit.Base, id: u64) ?edit.Entry {
    if (id == 0) return null;
    const row = (checks.rowForId(o, base, id) catch unreachable) orelse return null;
    return o.stagedState(base, row).record;
}

pub fn attribute(o: *edit.EditOverlay, base: edit.Base, entry: edit.Entry, index: usize) ?lazy.Value {
    return lazy.scan(edit.EditOverlay.attr(o.bytes(base, entry), index) orelse return null);
}

pub fn bodyContext(o: *edit.EditOverlay, base: edit.Base, id: u64) !void {
    checkBodyContext(o, base, id) catch |err| return fail(o, err, .{ .column = "bodyContext", .entity = id });
}

fn checkBodyContext(o: *edit.EditOverlay, base: edit.Base, id: u64) !void {
    const entry = lookup(o, base, id) orelse return error.InvalidBodyContext;
    if (entry.type_id != base.schema.entityIndex("IFCGEOMETRICREPRESENTATIONSUBCONTEXT").?) return error.InvalidBodyContext;
    const identifier = attribute(o, base, entry, 0) orelse return error.InvalidBodyContext;
    var scratch: [4]u8 = undefined;
    if (identifier.kind != .string or !std.mem.eql(u8, "Body", strings.decodeStringPayloadBounded(identifier.payload, &scratch) catch return error.InvalidBodyContext))
        return error.InvalidBodyContext;
    const parent_id = attribute(o, base, entry, 6) orelse return error.InvalidBodyContext;
    const parent = lookup(o, base, parent_id.ref) orelse return error.InvalidBodyContext;
    if (parent.type_id != base.schema.entityIndex("IFCGEOMETRICREPRESENTATIONCONTEXT").?) return error.InvalidBodyContext;
    const dim = attribute(o, base, parent, 2) orelse return error.InvalidBodyContext;
    if (dim.kind != .integer or dim.integer != 3) return error.InvalidBodyContext;
}

// For mixed rows, prefer the first common type in declaration order.
pub const ShapeKind = enum {
    SweptSolid,
    AdvancedSweptSolid,
    Tessellation,
    Brep,
    AdvancedBrep,
    Clipping,
    CSG,
    SurfaceModel,
    SolidModel,
    SurfaceOrSolidModel,
    MappedRepresentation,
    SectionedSpine,
};
const ShapeKinds = std.EnumSet(ShapeKind);

pub const ItemCheck = struct {
    seen: std.AutoHashMapUnmanaged(Item, void) = .empty,
    cached_schema: ?@import("../schema/metadata.zig").Schema = null,
    extruded_id: u16 = 0,
    revolved_id: u16 = 0,
    swept_area_id: u16 = 0,
    surface_curve_swept_id: ?u16 = null,
    swept_disk_id: u16 = 0,
    sectioned_solid_horizontal_id: ?u16 = null,
    sectioned_spine_id: ?u16 = null,
    boolean_id: u16 = 0,
    clipping_id: u16 = 0,
    csg_solid_id: ?u16 = null,
    csg_primitive_id: ?u16 = null,
    faceted_brep_id: u16 = 0,
    faceted_brep_voids_id: u16 = 0,
    face_surface_id: u16 = 0,
    shell_surface_id: u16 = 0,
    advanced_brep_id: ?u16 = null,
    advanced_brep_voids_id: ?u16 = null,
    mapped_item_id: u16 = 0,
    tessellated_id: ?u16 = null,
    triangulated_id: ?u16 = null,

    // A distinct key type keeps this set's hash-map code separate from the
    // u64 sets on the semantic read path. Sharing the instantiation changed
    // its inlining and cost query_semantics 57 fuel per call in the read guard.
    const Item = enum(u64) { _ };

    pub fn deinit(self: *ItemCheck, a: std.mem.Allocator) void {
        self.seen.deinit(a);
    }

    fn ensureSchema(self: *ItemCheck, schema: @import("../schema/metadata.zig").Schema) void {
        if (self.cached_schema == schema) return;
        self.cached_schema = schema;
        self.extruded_id = schema.entityIndex("IFCEXTRUDEDAREASOLID").?;
        self.revolved_id = schema.entityIndex("IFCREVOLVEDAREASOLID").?;
        self.swept_area_id = schema.entityIndex("IFCSWEPTAREASOLID").?;
        self.surface_curve_swept_id = schema.entityIndex("IFCSURFACECURVESWEPTAREASOLID");
        self.swept_disk_id = schema.entityIndex("IFCSWEPTDISKSOLID").?;
        self.sectioned_solid_horizontal_id = schema.entityIndex("IFCSECTIONEDSOLIDHORIZONTAL");
        self.sectioned_spine_id = schema.entityIndex("IFCSECTIONEDSPINE");
        self.boolean_id = schema.entityIndex("IFCBOOLEANRESULT").?;
        self.clipping_id = schema.entityIndex("IFCBOOLEANCLIPPINGRESULT").?;
        self.csg_solid_id = schema.entityIndex("IFCCSGSOLID");
        self.csg_primitive_id = schema.entityIndex("IFCCSGPRIMITIVE3D");
        self.faceted_brep_id = schema.entityIndex("IFCFACETEDBREP").?;
        self.faceted_brep_voids_id = schema.entityIndex("IFCFACETEDBREPWITHVOIDS").?;
        self.face_surface_id = schema.entityIndex("IFCFACEBASEDSURFACEMODEL").?;
        self.shell_surface_id = schema.entityIndex("IFCSHELLBASEDSURFACEMODEL").?;
        self.advanced_brep_id = schema.entityIndex("IFCADVANCEDBREP");
        self.advanced_brep_voids_id = schema.entityIndex("IFCADVANCEDBREPWITHVOIDS");
        self.mapped_item_id = schema.entityIndex("IFCMAPPEDITEM").?;
        self.tessellated_id = schema.entityIndex("IFCTESSELLATEDFACESET");
        self.triangulated_id = schema.entityIndex("IFCTRIANGULATEDFACESET");
    }

    // IfcShapeRepresentationTypes in codegen/schemas/*.exp. Some items with
    // the same preferred type have different alternatives (e.g. IfcCsgSolid
    // is a solid model, while IfcBooleanResult and CSG primitives are not).
    fn compatibleKinds(self: *const ItemCheck, t: u16, kind: ShapeKind) ShapeKinds {
        const legacy = self.cached_schema.? == .ifc2x3;
        var kinds = ShapeKinds.initOne(kind);
        switch (kind) {
            .SweptSolid => {
                if (!legacy) kinds.insert(.AdvancedSweptSolid);
                kinds.insert(.SolidModel);
            },
            .AdvancedSweptSolid => {
                if (legacy and self.surface_curve_swept_id == t) kinds.insert(.SweptSolid);
                kinds.insert(.SolidModel);
            },
            .Brep => {
                kinds.insert(if (legacy) .SurfaceModel else .AdvancedBrep);
                kinds.insert(.SolidModel);
            },
            .AdvancedBrep => kinds.insert(.SolidModel),
            .Tessellation => kinds.insert(.SurfaceModel),
            .Clipping => kinds.insert(.CSG),
            .CSG => if (self.csg_solid_id == t) {
                kinds.insert(.Clipping);
                kinds.insert(.SolidModel);
            },
            .SurfaceModel, .SolidModel, .SectionedSpine, .MappedRepresentation => {},
            .SurfaceOrSolidModel => unreachable, // Only selected for mixed rows.
        }
        if (!legacy and (kinds.contains(.SolidModel) or kinds.contains(.SurfaceModel)))
            kinds.insert(.SurfaceOrSolidModel);
        return kinds;
    }

    /// Refusals record the offending item ID.
    pub fn shapeKind(self: *ItemCheck, o: *edit.EditOverlay, base: edit.Base, items: []const u64) !ShapeKind {
        if (items.len == 0) return error.EmptyRepresentation;
        self.ensureSchema(base.schema);
        if (items.len > 8) {
            self.seen.clearRetainingCapacity();
            try self.seen.ensureTotalCapacity(o.allocator, std.math.cast(u32, items.len) orelse return error.InvalidRepresentationItems);
        }
        var homogeneous: ?ShapeKind = null;
        var common = ShapeKinds.full;
        for (items, 0..) |item, i| {
            if (items.len <= 8) {
                if (std.mem.indexOfScalar(u64, items[0..i], item) != null) return fail(o, error.DuplicateRepresentationItem, .{ .entity = item });
            } else if (self.seen.getOrPutAssumeCapacity(@fromBackingInt(@intCast(item))).found_existing) return fail(o, error.DuplicateRepresentationItem, .{ .entity = item });
            const entry = lookup(o, base, item) orelse return fail(o, error.InvalidRepresentationItem, .{ .entity = item });
            if (entry.type_id == edit.unknown_type) return fail(o, error.InvalidRepresentationItem, .{ .entity = item });
            const t = entry.type_id;
            const kind: ShapeKind = if (t == self.extruded_id or t == self.revolved_id)
                .SweptSolid
            else if (t == self.faceted_brep_id or t == self.faceted_brep_voids_id)
                .Brep
            else if (t == self.face_surface_id or t == self.shell_surface_id)
                .SurfaceModel
            else if (self.advanced_brep_id == t or self.advanced_brep_voids_id == t)
                .AdvancedBrep
            else if (t == self.mapped_item_id)
                .MappedRepresentation
            else if (self.triangulated_id == t or (self.tessellated_id != null and base.schema.isA(t, self.tessellated_id.?)))
                .Tessellation
            else if (t == self.clipping_id)
                .Clipping
            else if (t == self.boolean_id or (base.schema != .ifc2x3 and (self.csg_solid_id == t or (self.csg_primitive_id != null and base.schema.isA(t, self.csg_primitive_id.?)))))
                .CSG
            else if (base.schema == .ifc2x3 and self.csg_solid_id == t)
                .SolidModel
            else if ((base.schema == .ifc2x3 and (self.surface_curve_swept_id == t or base.schema.isA(t, self.swept_disk_id))) or
                (base.schema != .ifc2x3 and (base.schema.isA(t, self.swept_disk_id) or base.schema.isA(t, self.swept_area_id) or (self.sectioned_solid_horizontal_id != null and base.schema.isA(t, self.sectioned_solid_horizontal_id.?)))))
                .AdvancedSweptSolid
            else if (self.sectioned_spine_id == t)
                .SectionedSpine
            else
                return fail(o, error.InvalidRepresentationItem, .{ .entity = item, .entity_type = base.schema.entityName(t) });
            if (items.len == 1) return kind;
            if (i == 0) homogeneous = kind else if (homogeneous != kind) homogeneous = null;
            // Keep every candidate until the last item. A pair may share
            // several types, only one of which also admits the next item.
            common.setIntersection(self.compatibleKinds(t, kind));
            if (common.eql(.empty)) return fail(o, error.MixedRepresentationTypes, .{ .entity = item, .entity_type = base.schema.entityName(t) });
        }
        var candidates = common.iterator();
        return homogeneous orelse candidates.next().?;
    }
};

pub fn offsets(column: []const u64, count: usize, length: usize) bool {
    if (column.len == 0 or column.len - 1 != count or column[0] != 0 or column[count] != length) return false;
    for (column[0..count], column[1..]) |a, b| if (a > b) return false;
    return true;
}

pub fn slice(comptime T: type, values: []const T, column: []const u64, i: usize) []const T {
    return values[@intCast(column[i])..@intCast(column[i + 1])];
}
