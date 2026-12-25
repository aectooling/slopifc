//! Authoring reads the owning project's live STEP graph, including staged rows.
const std = @import("std");
const deps = @import("bim_host.zig").bim_dependencies;
const build = deps.construct;
const edit = build.edit;
const lazy = deps.lazy_value;
const step_string = deps.step_string;
const placement = deps.placement;
pub const Transform = placement.Transform;
pub const Value = deps.value.Value;
pub const Vec3 = [3]f64;
pub fn ref(id: u64) Value {
    return if (id == 0) .omitted else .{ .ref = id };
}
pub fn real(n: f64) Value {
    return .{ .real64 = n };
}
pub fn str(s: []const u8) Value {
    return .{ .string = s };
}
pub fn list(v: []const Value) Value {
    return .{ .list = v };
}
pub noinline fn number(v: lazy.Value) !f64 {
    const n: f64 = switch (v.kind) {
        .real => v.real,
        .integer => @floatFromInt(v.integer),
        else => return error.InvalidNumber,
    };
    if (!std.math.isFinite(n)) return error.InvalidNumber;
    return n;
}

/// Scratch allocations (relation lists and traversal sets) live for one call.
pub const Graph = struct {
    o: ?*edit.EditOverlay,
    prepared: ?*const edit.reference.Index = null,
    base: edit.Base,
    a: std.mem.Allocator,

    pub fn requireSchema(g: *const Graph) !void {
        if (!g.base.schemaBound()) return error.AuthoringRequiresSchema;
    }
    pub noinline fn lookup(g: *const Graph, id: u64) ?edit.Entry {
        if (g.o) |o| return build.lookup(o, g.base, id);
        if (id == 0) return null;
        return edit.EditOverlay.original(g.base, g.base.baseRowForId(id) orelse return null).record;
    }
    pub fn bytes(g: *const Graph, entry: edit.Entry) []const u8 {
        if (g.o) |o| return o.bytes(g.base, entry);
        return g.base.store.source[entry.handle.base..][0..entry.len];
    }
    pub noinline fn isA(g: *const Graph, id: u64, name: []const u8) bool {
        const entry = g.lookup(id) orelse return false;
        return g.base.schema.isA(entry.type_id, g.base.schema.entityIndex(name) orelse return false);
    }
    pub noinline fn create(g: *const Graph, name: []const u8, attrs: []const Value) !u64 {
        return g.o.?.createTyped(g.base, name, attrs);
    }
    pub noinline fn set(g: *const Graph, id: u64, index: u32, val: Value) !void {
        return g.o.?.setAttribute(g.base, id, index, val);
    }
    pub noinline fn is(g: *const Graph, id: u64, name: []const u8) bool {
        const entry = g.lookup(id) orelse return false;
        return entry.type_id == (g.base.schema.entityIndex(name) orelse return false);
    }
    pub noinline fn attr(g: *const Graph, id: u64, index: usize) !lazy.Value {
        const entry = g.lookup(id) orelse return error.MissingEntity;
        return lazy.scan(edit.EditOverlay.attr(g.bytes(entry), index) orelse return error.MissingAttribute) orelse error.MissingAttribute;
    }
    pub noinline fn link(g: *const Graph, id: u64, index: usize) !u64 {
        const v = try g.attr(id, index);
        return switch (v.kind) {
            .ref => v.ref,
            .omitted => 0,
            else => error.InvalidReference,
        };
    }
    pub noinline fn eq(g: *const Graph, id: u64, index: usize, kind: lazy.Kind, s: []const u8) bool {
        const v = g.attr(id, index) catch return false;
        if (v.kind != kind) return false;
        if (kind == .string and step_string.needsDecoding(v.payload)) {
            var stack_buf: [128]u8 = undefined;
            if (s.len <= stack_buf.len) {
                const decoded = step_string.decodeStringPayloadBounded(v.payload, stack_buf[0..s.len]) catch return false;
                return std.ascii.eqlIgnoreCase(decoded, s);
            }
            const buf = g.a.alloc(u8, v.payload.len) catch return false;
            const decoded = step_string.decodeStringPayloadStrict(v.payload, buf) catch return false;
            return std.ascii.eqlIgnoreCase(decoded, s);
        }
        return std.ascii.eqlIgnoreCase(v.payload, s);
    }
    pub noinline fn refs(g: *const Graph, id: u64, index: usize) ![]u64 {
        var iter = try (try g.attr(id, index)).refs();
        var out: std.ArrayList(u64) = .empty;
        while (try iter.next()) |entry| try out.append(g.a, entry);
        return out.items;
    }
    /// Streaming membership check for a reference-list attribute without
    /// allocating the full list into scratch memory.
    pub noinline fn hasRef(g: *const Graph, id: u64, index: usize, target: u64) !bool {
        const value = try g.attr(id, index);
        if (value.kind == .list and value.text.len >= 4 and value.text[0] == '(' and value.text[value.text.len - 1] == ')') {
            const inner = value.text[1 .. value.text.len - 1];
            var i: usize = 0;
            var found = false;
            var plain = true;
            while (i < inner.len) {
                if (inner[i] != '#') {
                    plain = false;
                    break;
                }
                i += 1;
                const start = i;
                var current: u64 = 0;
                while (i < inner.len and inner[i] >= '0' and inner[i] <= '9') : (i += 1) {
                    if (i - start >= 18) {
                        plain = false;
                        break;
                    }
                    current = current * 10 + (inner[i] - '0');
                }
                if (!plain or i == start) {
                    plain = false;
                    break;
                }
                if (current == target) found = true;
                if (i < inner.len) {
                    if (inner[i] != ',' or i + 1 >= inner.len) {
                        plain = false;
                        break;
                    }
                    i += 1;
                }
            }
            if (plain) return found;
        }
        var iter = try value.refs();
        var found = false;
        while (try iter.next()) |entry| {
            if (entry == target) found = true;
        }
        return found;
    }
    /// Scan reference tokens only in live rows of a permitted holder type.
    pub noinline fn holders(g: *const Graph, target: u64, names: []const []const u8) ![]u64 {
        return g.scanRows(target, target, names);
    }
    /// A zero target enumerates all live rows in the holder families. Base rows
    /// cannot reference an ID above highest_base_reference unless replaced.
    pub noinline fn scanRows(g: *const Graph, target: u64, lowest: u64, names: []const []const u8) ![]u64 {
        const schema = g.base.schema;
        const permitted = try g.a.alloc(bool, schema.entityCount());
        @memset(permitted, false);
        for (names) |name| {
            const root = schema.entityIndex(name) orelse continue;
            for (permitted, 0..) |*yes, t| yes.* = yes.* or schema.isA(@intCast(t), root);
        }
        var out: std.ArrayList(u64) = .empty;
        const base_count = g.base.store.count();
        if (target != 0 and g.o == null) if (g.prepared) |idx| {
            const borrow_guard = deps.memory.borrowReferenceIndex();
            defer borrow_guard.release();
            if (idx.baseHolderRows(g.base, target)) |rows| {
                var previous: ?u32 = null;
                for (rows) |row| {
                    const t = g.base.store.type_ids[row];
                    if (row != previous and t < permitted.len and permitted[t])
                        try out.append(g.a, g.base.store.express_ids.at(row));
                    previous = row;
                }
                return out.items;
            }
        };
        if (g.o) |o| {
            if (target != 0) if (o.reference_index) |*index| {
                const borrow_guard = deps.memory.borrowReferenceIndex();
                defer borrow_guard.release();
                if (index.coversTarget(g.base, target))
                    return index.holdersOfTypes(o, g.base, target, permitted, g.a);
            };
        }
        // Walk the compact base type column first. Only bodies in holder
        // families can contain an edge, even in a very large geometry model.
        const base_possible = if (g.o) |o| lowest <= (o.highest_base_reference orelse std.math.maxInt(u64)) else true;
        if (base_possible) for (g.base.store.type_ids[0..base_count], 0..) |t, r| {
            if (t < permitted.len and permitted[t]) try g.appendHolder(&out, @intCast(r), target, permitted);
        };
        if (g.o) |o| {
            // Replacements can change the original row's type. Visit rows
            // skipped above, once each, using the latest staged state.
            var touched = o.touched_map.keyIterator();
            while (touched.next()) |row| {
                if (g.skippedBase(row.*, permitted, base_possible)) try g.appendHolder(&out, row.*, target, permitted);
            }
            if (o.pending) |pending| {
                var staged = pending.latest.keyIterator();
                while (staged.next()) |row| {
                    if (!o.touched_map.contains(row.*) and g.skippedBase(row.*, permitted, base_possible)) try g.appendHolder(&out, row.*, target, permitted);
                }
            }
            const total = o.slotHighWater() + if (o.pending) |pending| pending.created.items.len else 0;
            for (base_count..total) |r| try g.appendHolder(&out, @intCast(r), target, permitted);
        }
        return out.items;
    }
    fn skippedBase(g: *const Graph, row: u32, permitted: []const bool, base_possible: bool) bool {
        if (row >= g.base.store.count()) return false;
        const t = g.base.store.type_ids[row];
        return !base_possible or t >= permitted.len or !permitted[t];
    }
    noinline fn appendHolder(g: *const Graph, out: *std.ArrayList(u64), row: u32, target: u64, permitted: []const bool) !void {
        const state = if (g.o) |o| o.stagedState(g.base, row) else edit.EditOverlay.original(g.base, row);
        if (state != .record or state.record.type_id >= permitted.len or !permitted[state.record.type_id]) return;
        if (target == 0 or deps.ref_scan.contains(g.bytes(state.record), target)) try out.append(g.a, if (g.o) |o| o.idAt(g.base, row) else g.base.store.express_ids.at(row));
    }
    pub fn related(g: *const Graph, target: u64, name: []const u8) ![]u64 {
        return g.holders(target, &.{name});
    }
    pub fn parent(g: *const Graph, child: u64, rel: []const u8, children: usize, parent_index: usize) !u64 {
        var parent_id: u64 = 0;
        for (try g.related(child, rel)) |r| {
            if (!try g.hasRef(r, children, child)) continue;
            if (parent_id != 0) return error.AmbiguousParent;
            parent_id = try g.link(r, parent_index);
        }
        if (parent_id == 0) return error.MissingParent;
        return parent_id;
    }
    pub noinline fn vector(g: *const Graph, id: u64, name: []const u8) !Vec3 {
        if (!g.is(id, name)) return error.UnsupportedPlacement;
        const v = placement.coordinatesFromRaw((try g.attr(id, 0)).text) orelse return error.UnsupportedPlacement;
        try build.finite(&v);
        return v;
    }
    pub fn axis(g: *const Graph, id: u64) !Transform {
        if (id == 0) return .{};
        const is3 = g.is(id, "IFCAXIS2PLACEMENT3D");
        if (!is3 and !g.is(id, "IFCAXIS2PLACEMENT2D")) return error.UnsupportedPlacement;
        const origin = try g.vector(try g.link(id, 0), "IFCCARTESIANPOINT");
        const z = if (is3) try g.link(id, 1) else 0;
        const x = try g.link(id, if (is3) 2 else 1);
        const up: Vec3 = if (z == 0) .{ 0, 0, 1 } else try g.vector(z, "IFCDIRECTION");
        const default_x: Vec3 = if (@abs(up[1]) + @abs(up[2]) == 0) .{ 0, 1, 0 } else .{ 1, 0, 0 };
        return placement.axisTransform(origin, up, if (x == 0) default_x else try g.vector(x, "IFCDIRECTION")) orelse error.UnsupportedPlacement;
    }
    pub fn transform(g: *const Graph, id: u64, relative_to: u64) !Transform {
        var path: [64]u64 = undefined;
        var seen = std.ArrayList(u64).initBuffer(&path);
        var next = id;
        var result: Transform = .{};
        while (next != relative_to) {
            if (!g.is(next, "IFCLOCALPLACEMENT") or std.mem.indexOfScalar(u64, seen.items, next) != null) return error.UnsupportedPlacement;
            seen.appendBounded(next) catch return error.UnsupportedPlacement;
            const axis_id = try g.link(next, 1);
            if (axis_id == 0) return error.UnsupportedPlacement;
            result = (try g.axis(axis_id)).compose(result);
            next = try g.link(next, 0);
        }
        return result;
    }
    /// Spatial containment need not be the placement parent in foreign IFC.
    pub fn relativePlacement(g: *const Graph, id: u64, parent_id: u64) !Transform {
        if (id == 0 or !g.is(id, "IFCLOCALPLACEMENT")) return error.UnsupportedPlacement;
        if (try g.link(id, 0) == parent_id) return g.transform(id, parent_id);
        const absolute = try g.transform(id, 0);
        const parent_world = try g.transform(parent_id, 0);
        var inverse: Transform = .{};
        for (0..3) |column| for (0..3) |row| {
            inverse.axes[column][row] = parent_world.axes[row][column];
            inverse.origin[row] -= parent_world.axes[row][column] * parent_world.origin[column];
        };
        return inverse.compose(absolute);
    }
    fn unitScale(g: *const Graph, id: u64, depth: usize) anyerror!f64 {
        if (depth > 16 or !g.eq(id, 1, .enum_, "LENGTHUNIT")) return error.UnresolvedLengthUnit;
        if (g.is(id, "IFCSIUNIT") and g.eq(id, 3, .enum_, "METRE")) {
            if ((try g.attr(id, 0)).kind != .derived) return error.UnresolvedLengthUnit;
            const prefix = try g.attr(id, 2);
            if (prefix.kind == .omitted) return 1;
            return deps.units.siPrefixScale(prefix.text) orelse error.UnresolvedLengthUnit;
        }
        if (g.is(id, "IFCCONVERSIONBASEDUNITWITHOFFSET")) {
            if (try number(try g.attr(id, 4)) != 0) return error.UnresolvedLengthUnit;
        } else if (!g.is(id, "IFCCONVERSIONBASEDUNIT")) return error.UnresolvedLengthUnit;
        const dimensions = try g.link(id, 0);
        if (!g.is(dimensions, "IFCDIMENSIONALEXPONENTS")) return error.UnresolvedLengthUnit;
        for (0..7) |i| {
            const dimension = try g.attr(dimensions, i);
            if (dimension.kind != .integer or dimension.integer != @intFromBool(i == 0)) return error.UnresolvedLengthUnit;
        }
        const factor = try g.link(id, 3);
        if (!g.is(factor, "IFCMEASUREWITHUNIT")) return error.UnresolvedLengthUnit;
        const val = try g.attr(factor, 0);
        if (val.kind != .typed) return error.UnresolvedLengthUnit;
        for ([_][]const u8{ "IFCLENGTHMEASURE", "IFCPOSITIVELENGTHMEASURE", "IFCRATIOMEASURE", "IFCREAL" }) |name| {
            if (std.ascii.eqlIgnoreCase(val.payload, name)) break;
        } else return error.UnresolvedLengthUnit;
        const scale = try number(val.child(0) orelse return error.UnresolvedLengthUnit) * try g.unitScale(try g.link(factor, 1), depth + 1);
        if (!(scale > 0) or !std.math.isFinite(scale)) return error.UnresolvedLengthUnit;
        return scale;
    }
};

pub const Context = struct { container_id: u64, project: u64, model_context: u64, body_context: u64, axis_context: u64, placement: u64, world: Transform, metres_per_unit: f64, owner_history: u64 };

pub fn resolve(g: *const Graph, container: u64) !Context {
    return resolveWithOwner(g, container, null);
}
pub fn resolveWithOwner(g: *const Graph, container: u64, explicit_owner: ?u64) !Context {
    try g.requireSchema();
    if (!g.isA(container, if (g.base.schema == .ifc2x3) "IFCSPATIALSTRUCTUREELEMENT" else "IFCSPATIALELEMENT")) return error.InvalidContainer;
    var project = container;
    var path: [64]u64 = undefined;
    var seen = std.ArrayList(u64).initBuffer(&path);
    while (!g.is(project, "IFCPROJECT")) {
        if (std.mem.indexOfScalar(u64, seen.items, project) != null) return error.CyclicAggregation;
        seen.appendBounded(project) catch return error.CyclicAggregation;
        project = try g.parent(project, "IFCRELAGGREGATES", 5, 4);
    }
    var model: u64 = 0;
    for (g.refs(project, 7) catch |err| return if (err == error.OutOfMemory) err else error.MissingModelContext) |c| {
        if (!g.is(c, "IFCGEOMETRICREPRESENTATIONCONTEXT") or !g.eq(c, 1, .string, "Model") or (number(g.attr(c, 2) catch continue) catch continue) != 3) continue;
        if (model != 0) return error.AmbiguousModelContext;
        model = c;
    }
    if (model == 0) return error.MissingModelContext;
    var body: u64 = 0;
    var axis_id: u64 = 0;
    for (try g.related(model, "IFCGEOMETRICREPRESENTATIONSUBCONTEXT")) |c| {
        if (try g.link(c, 6) != model) continue;
        if (g.eq(c, 0, .string, "Body") and g.eq(c, 8, .enum_, "MODEL_VIEW")) {
            if (body != 0) return error.AmbiguousBodyContext;
            body = c;
        }
        if (g.eq(c, 0, .string, "Axis") and g.eq(c, 8, .enum_, "GRAPH_VIEW")) {
            if (axis_id != 0) return error.AmbiguousAxisContext;
            axis_id = c;
        }
    }
    if (body == 0) return error.MissingBodyContext;
    const assignment = g.link(project, 8) catch return error.UnresolvedLengthUnit;
    if (!g.is(assignment, "IFCUNITASSIGNMENT")) return error.UnresolvedLengthUnit;
    var scale: ?f64 = null;
    for (g.refs(assignment, 0) catch |err| return if (err == error.OutOfMemory) err else error.UnresolvedLengthUnit) |u| {
        if (g.eq(u, 1, .enum_, "LENGTHUNIT")) {
            if (scale != null) return error.AmbiguousLengthUnit;
            scale = g.unitScale(u, 0) catch return error.UnresolvedLengthUnit;
        }
    }
    const at = try g.link(container, 5);
    var owner = try g.link(container, 1);
    if (owner == 0) owner = try g.link(project, 1);
    owner = explicit_owner orelse owner;
    if (owner == 0 and g.base.schema == .ifc2x3) return error.OwnerHistoryRequired;
    if (owner != 0 and !g.is(owner, "IFCOWNERHISTORY")) return error.InvalidOwnerHistory;
    return .{ .container_id = container, .project = project, .model_context = model, .body_context = body, .axis_context = axis_id, .placement = at, .world = try g.transform(at, 0), .owner_history = owner, .metres_per_unit = scale orelse return error.UnresolvedLengthUnit };
}
