//! Assets are canonical Z-up metres. All output belongs to the caller's transaction.
const std = @import("std");
const ctx = @import("authoring_context.zig");
const common = @import("bim_common.zig");
const deps = common.deps;
const c = deps.construct;
const Graph = ctx.Graph;
const V = ctx.Value;
const Vec3 = ctx.Vec3;
const ref = ctx.ref;
const str = ctx.str;
const list = ctx.list;

pub const Asset = struct {
    mesh: deps.meshes.Columns,
    materials: []const i32,
    rgba: []const [4]f64,
    flags: []const u8,
    names: []const u8,
    name_offsets: []const u64,
    parts: []const u32,
    groups: []const u64,
    nodes: []const u32,
    frames: c.FrameColumns,
    scales: []const Vec3,
    mirrored: []const bool,
};

pub fn refs(g: *const Graph, ids: []const u64) ![]V {
    const vals = try g.a.alloc(V, ids.len);
    for (vals, ids) |*v, id| v.* = ref(id);
    return vals;
}
fn tuple(v: V, n: usize) ![]const V {
    if (v != .list or v.list.len != n) return error.MalformedValue;
    return v.list;
}
fn vec(v: V) !Vec3 {
    var xyz: Vec3 = undefined;
    for (&xyz, try tuple(v, 3)) |*dst, n| dst.* = if (n == .real64) n.real64 else return error.MalformedValue;
    try c.finite(&xyz);
    return xyz;
}
fn frame(v: V) !ctx.Transform {
    if (v == .omitted) return .{};
    const f = try tuple(v, 3);
    var t: ctx.Transform = .{ .origin = try vec(f[0]) };
    if (f[1] == .omitted and f[2] == .omitted) return t;
    t.axes[2] = try vec(f[1]);
    t.axes[0] = try vec(f[2]);
    t.axes[1] = c.cross(t.axes[2], t.axes[0]);
    for (t.axes) |col| if (@abs(col[0] * col[0] + col[1] * col[1] + col[2] * col[2] - 1) > 1e-10) return error.InvalidPlacementAxes;
    return t;
}
const Body = struct { kind: []const u8, items: []const V };

fn wrong(o: *c.edit.EditOverlay, comptime column: []const u8, row: ?usize) error{InvalidColumns} {
    return c.fail(o, error.InvalidColumns, .{ .column = column, .row = if (row) |i| @intCast(i) else null });
}

fn stageAsset(g: *const Graph, a: Asset, context: ctx.Context, local: ctx.Transform, repeated: bool, maps: []u64) !Body {
    const o = g.o.?;
    const n = a.mesh.closed.len;
    if (maps.len == 0 or !c.offsets(a.groups, maps.len, a.parts.len)) return wrong(o, "groups", null);
    if (n == 0) return wrong(o, "closed", null);
    if (a.mesh.offsets.len / 2 != n or a.mesh.offsets.len % 2 != 0) return wrong(o, "offsets", null);
    if (a.materials.len != n) return wrong(o, "materials", null);
    if (a.rgba.len != a.flags.len) return wrong(o, "flags", null);
    if (!c.offsets(a.name_offsets, a.rgba.len, a.names.len)) return wrong(o, "name_offsets", null);
    const count = if (a.nodes.len == 0) maps.len else a.nodes.len;
    if (a.nodes.len == 0 and a.frames.positions.len != 0) return wrong(o, "nodes", null);
    try a.frames.validate(o, a.nodes.len, "nodes");
    if (a.scales.len != 0 and a.scales.len != count) return wrong(o, "scales", null);
    if (a.mirrored.len != 0 and a.mirrored.len != count) return wrong(o, "mirrored", null);
    for (a.nodes, 0..) |i, row| if (i >= maps.len) return wrong(o, "nodes", row);
    for (a.parts, 0..) |i, row| if (i >= n) return wrong(o, "parts", row);
    for (a.materials, 0..) |i, row| if (i < -1 or (i >= 0 and @as(usize, @intCast(i)) >= a.rgba.len)) return wrong(o, "materials", row);
    for (a.mesh.closed, 0..) |v, row| if (v > 1) return wrong(o, "closed", row);
    const styles = try g.a.alloc(V, a.rgba.len);
    for (styles, a.rgba, a.flags, 0..) |*dst, rgba, side, i| {
        if (side > 1) return wrong(o, "flags", i);
        const name = c.slice(u8, a.names, a.name_offsets, i);
        dst.* = try common.namedStyle(g, rgba, if (name.len == 0) .omitted else str(name), side == 1);
    }
    const unit = 1 / context.metres_per_unit;
    const leaf = try g.a.alloc(u64, n);
    // Stage original parts once. A closed part reused in a mixed legacy group
    // needs a second surface-model leaf only if another group uses it as a Brep.
    const closed = try g.a.dupe(u8, a.mesh.closed);
    const brep = try g.a.alloc(bool, n);
    @memset(brep, false);
    if (g.base.schema == .ifc2x3) {
        for (0..maps.len) |group| {
            const members = c.slice(u32, a.parts, a.groups, group);
            for (members) |i| {
                if (closed[i] == 0) break;
            } else for (members) |i| {
                brep[i] = true;
            }
        }
        for (closed, brep) |*v, b| v.* = @intFromBool(b);
    }
    var mesh = a.mesh;
    mesh.closed = closed;
    mesh.scale = unit;
    var metrics: deps.meshes.Metrics = .{};
    try deps.meshes.stage(o, g.base, mesh, leaf, &metrics, null);
    try o.stageConstructedBatch(g.base);
    for (leaf, a.materials) |id, m| if (m >= 0) try common.applyStyle(g, id, &.{styles[@intCast(m)]});
    const surface = try g.a.alloc(u64, n);
    @memset(surface, 0);
    var output: std.ArrayList(u64) = .empty;
    for (maps, 0..) |*map, group| {
        const members = c.slice(u32, a.parts, a.groups, group);
        if (members.len == 0) return error.EmptyRepresentation;
        var seen: std.AutoHashMapUnmanaged(u32, void) = .empty;
        for (members) |i| if ((try seen.getOrPut(g.a, i)).found_existing) return error.DuplicateRepresentationItem;
        const items = try g.a.alloc(u64, members.len);
        var mixed = false;
        for (members) |i| mixed = mixed or a.mesh.closed[i] == 0;
        for (items, members) |*item, i| {
            item.* = leaf[i];
            if (g.base.schema != .ifc2x3 or !mixed or !brep[i]) continue;
            if (surface[i] == 0) {
                const offset = @as(usize, i) * 2;
                const first = mesh.offsets[offset..][0..2];
                const last = mesh.offsets[offset + 2 ..];
                var one = mesh;
                one.closed = &.{0};
                one.offsets = &.{ 0, 0 };
                one.indices = mesh.indices[3 * @as(usize, first[1]) .. if (last.len == 0) mesh.indices.len else 3 * @as(usize, last[1])];
                one.positions = switch (mesh.positions) {
                    inline else => |p, tag| @unionInit(deps.meshes.Positions, @tagName(tag), p[3 * @as(usize, first[0]) .. if (last.len == 0) p.len else 3 * @as(usize, last[0])]),
                };
                try deps.meshes.stage(o, g.base, one, surface[i..][0..1], &metrics, null);
                try o.stageConstructedBatch(g.base);
                if (a.materials[i] >= 0) try common.applyStyle(g, surface[i], &.{styles[@intCast(a.materials[i])]});
            }
            item.* = surface[i];
        }
        var frames: std.ArrayList(ctx.Transform) = .empty;
        var scales: std.ArrayList(Vec3) = .empty;
        var mirrors: std.ArrayList(bool) = .empty;
        for (0..count) |i| {
            if (group != (if (a.nodes.len == 0) i else a.nodes[i])) continue;
            var f: ctx.Transform = .{};
            if (a.frames.positions.len != 0) for (&f.origin, a.frames.positions[i]) |*v, p| {
                v.* = p * unit;
            };
            if (a.frames.axes.len != 0) {
                f.axes[2] = a.frames.axes[i];
                f.axes[0] = a.frames.ref_directions[i];
            }
            try frames.append(g.a, local.compose(f));
            try scales.append(g.a, if (a.scales.len == 0) .{ 1, 1, 1 } else a.scales[i]);
            try mirrors.append(g.a, a.mirrored.len != 0 and a.mirrored[i]);
        }
        if (frames.items.len == 0) return wrong(o, "nodes", null);
        if (!repeated and maps.len == 1 and count == 1 and std.meta.eql(frames.items[0], ctx.Transform{}) and std.meta.eql(scales.items[0], Vec3{ 1, 1, 1 }) and !mirrors.items[0]) {
            map.* = 0;
            return .{ .items = try refs(g, items), .kind = if (g.base.schema != .ifc2x3) "Tessellation" else if (mixed) "SurfaceModel" else "Brep" };
        }
        const pos = try g.a.alloc(Vec3, frames.items.len);
        const z = try g.a.alloc(Vec3, pos.len);
        const x = try g.a.alloc(Vec3, pos.len);
        for (frames.items, pos, z, x) |f, *p, *axis, *dir| {
            p.* = f.origin;
            axis.* = f.axes[2];
            dir.* = f.axes[0];
        }
        var m: c.Metrics = .{};
        map.* = try deps.mapped.addMappedItems(o, g.base, .{ .items = items, .body_context = context.body_context, .transforms = .{ .positions = pos, .axes = z, .ref_directions = x }, .scales_xyz = scales.items, .mirrored = mirrors.items }, try output.addManyAsSlice(g.a, pos.len), &m, null);
        try o.stageConstructedBatch(g.base);
    }
    return .{ .kind = "MappedRepresentation", .items = try refs(g, output.items) };
}

fn owner(v: V) !?u64 {
    return switch (v) {
        .ref => v.ref,
        .omitted => null,
        else => error.MalformedValue,
    };
}

pub fn placeOccurrences(g: *const Graph, a: Asset, rows: []const V, ids: []u64, maps: []u64) !void {
    if (ids.len == 0 or rows.len != ids.len) return error.InvalidColumns;
    var body: Body = undefined;
    var project: u64 = 0;
    for (rows, ids, 0..) |row, *id, k| {
        const r = try tuple(row, 10);
        if (r[0] != .ref or r[2] != .string or r[3] != .string or r[8] != .binary or r[9] != .list) return error.MalformedValue;
        const storey = r[0].ref;
        if (!g.is(storey, "IFCBUILDINGSTOREY")) return error.InvalidContainer;
        const context = try ctx.resolveWithOwner(g, storey, try owner(r[7]));
        if (k == 0) {
            project = context.project;
            body = try stageAsset(g, a, context, .{}, rows.len > 1, maps);
        } else if (project != context.project) return error.InvalidContainer;
        const schema = g.base.schema;
        var name = r[2].string;
        var object_type = r[5];
        if (schema == .ifc2x3 and schema.entityIndex(name) == null) {
            const modern = @TypeOf(schema).ifc4;
            const t = modern.entityIndex(name) orelse return error.UnsupportedByogClass;
            if (std.ascii.eqlIgnoreCase(name, "IfcFurniture")) name = "IFCFURNISHINGELEMENT" else if (modern.isA(t, modern.entityIndex("IFCFLOWTERMINAL").?)) name = "IFCFLOWTERMINAL" else return error.UnsupportedByogClass;
            if (object_type == .omitted) object_type = r[2];
        }
        const t = schema.entityIndex(name) orelse return error.UnsupportedByogClass;
        if (schema.isAbstract(t) or !schema.isA(t, schema.entityIndex("IFCELEMENT").?) or schema.isA(t, schema.entityIndex("IFCFEATUREELEMENTSUBTRACTION").?)) return error.UnsupportedByogClass;
        const sets = r[9].list;
        const entropy = r[8].binary.data;
        try deps.products.checkGuids(g.o.?, g.base, entropy, 1, 2 + 2 * sets.len);
        const guid = common.gid(entropy, 0);
        const f = try frame(r[1]);
        const at = try g.create("IFCLOCALPLACEMENT", &.{ ref(context.placement), ref(try common.axisFull(g, f)) });
        const shape = try common.shape(g, 0, context.body_context, "Body", body.kind, body.items);
        const attrs = try g.a.alloc(V, schema.totalAttributeCount(t));
        @memset(attrs, .omitted);
        attrs[0..8].* = .{ str(&guid), ref(context.owner_history), r[3], r[4], object_type, ref(at), ref(try common.definition(g, 0, &.{shape})), r[6] };
        for (attrs[8..], 8..) |*v, j| if (!schema.attributeOptionalAt(t, @intCast(j))) {
            const table = schema.validationTable();
            const descriptor = table.node(schema.validationTypeAt(t, @intCast(j)));
            if (descriptor.kind != .enumeration or !table.enumContains(descriptor, "NOTDEFINED")) return error.UnsupportedAuthoringType;
            v.* = .{ .enumeration = "NOTDEFINED" };
        };
        id.* = try g.create(schema.entityName(t), attrs);
        try common.group(g, false, entropy, 1, context.owner_history, storey, id.*);
        for (sets, 0..) |set, j| {
            const s = try tuple(set, 2);
            if (s[0] != .string or s[1] != .list or s[1].list.len == 0) return error.MalformedValue;
            const properties = try g.a.alloc(V, s[1].list.len);
            for (properties, s[1].list) |*p, prop| {
                const pair = try tuple(prop, 2);
                if (pair[0] != .string) return error.MalformedValue;
                p.* = ref(try g.create("IFCPROPERTYSINGLEVALUE", &.{ pair[0], .omitted, pair[1], .omitted }));
            }
            const set_guid = common.gid(entropy, 2 + 2 * j);
            const pset = try g.create("IFCPROPERTYSET", &.{ str(&set_guid), ref(context.owner_history), s[0], .omitted, list(properties) });
            try common.relation(g, "IFCRELDEFINESBYPROPERTIES", common.gid(entropy, 3 + 2 * j), context.owner_history, list(&.{ref(id.*)}), ref(pset));
        }
    }
}

pub fn label(g: *const Graph, id: u64, i: usize) !V {
    return if (try common.readLabel(g, id, i)) |s| str(s) else .omitted;
}

fn spatialContainer(g: *const Graph, id: u64) !u64 {
    var path: [64]u64 = undefined;
    var seen = std.ArrayList(u64).initBuffer(&path);
    var child = id;
    while (g.isA(child, "IFCELEMENT")) {
        if (std.mem.indexOfScalar(u64, seen.items, child) != null) return error.CyclicAggregation;
        seen.appendBounded(child) catch return error.CyclicAggregation;
        if (common.parentOf(g, child, false)) |container| return container else |err| if (err != error.MissingParent) return err;
        const parents = try g.holders(child, &.{ "IFCRELAGGREGATES", "IFCRELNESTS" });
        var parent: u64 = 0;
        for (parents) |rel| {
            if (!try g.hasRef(rel, 5, child)) continue;
            if (parent != 0) return error.AmbiguousParent;
            parent = try g.link(rel, 4);
        }
        if (parent == 0) return error.MissingParent;
        child = parent;
    }
    return child;
}

// Mark foreign holders before staging geometry. Use indexed holder lookups when
// available; fall back to a single compact-type-column scan in scan mode.
const HolderMap = std.AutoHashMapUnmanaged(u64, u64);
fn foreignHolders(g: *const Graph, product: u64, pds: u64, reps: []const u64) !HolderMap {
    var foreign: HolderMap = .empty;
    if (pds == 0) return foreign;
    try foreign.put(g.a, pds, 0);
    var lowest = pds;
    for (reps) |rep| {
        try foreign.put(g.a, rep, 0);
        lowest = @min(lowest, rep);
    }
    if (g.o) |o| {
        const indexed_ok: ?bool = blk: {
            const borrow_guard = deps.memory.borrowReferenceIndex();
            defer borrow_guard.release();
            if (!o.hasIndexedReferenceHolders(g.base, pds)) break :blk false;
            for (reps) |rep| if (rep != pds and !o.hasIndexedReferenceHolders(g.base, rep)) break :blk false;
            const pds_holders = g.holders(pds, &.{"IFCPRODUCT"}) catch |err| {
                if (err == error.OutOfMemory and deps.memory.is_wasm) break :blk null;
                return err;
            };
            for (pds_holders) |holder| {
                if (holder == product or holder == pds) continue;
                const linked = g.link(holder, 6) catch |err| {
                    if (err == error.OutOfMemory and deps.memory.is_wasm) break :blk null;
                    return err;
                };
                if (linked == pds) {
                    foreign.getPtr(pds).?.* = holder;
                    break;
                }
            }
            for (reps) |rep| {
                if (rep == pds) continue;
                const rep_holders = g.holders(rep, &.{ "IFCPRODUCTREPRESENTATION", "IFCSHAPEASPECT", "IFCREPRESENTATIONMAP" }) catch |err| {
                    if (err == error.OutOfMemory and deps.memory.is_wasm) break :blk null;
                    return err;
                };
                for (rep_holders) |holder| {
                    if (holder == product or holder == pds) continue;
                    foreign.getPtr(rep).?.* = holder;
                    break;
                }
            }
            break :blk true;
        };
        if (indexed_ok == true) return foreign;
        if (indexed_ok == null) {
            if (deps.memory.referenceIndexBorrowed()) return error.OutOfMemory;
            // Borrow released: evict optional index in-place and fall back to
            // the single-pass scan without degrading to per-rep scans.
            o.reclaimReferenceIndexInPlace();
            _ = deps.memory.reclaimUnusedPages();
            var vals = foreign.valueIterator();
            while (vals.next()) |v| v.* = 0;
        }
    }
    for (try g.scanRows(0, lowest, &.{ "IFCPRODUCT", "IFCPRODUCTREPRESENTATION", "IFCSHAPEASPECT", "IFCREPRESENTATIONMAP" })) |holder| {
        if (holder == product or holder == pds) continue;
        if (g.isA(holder, "IFCPRODUCT")) {
            if (deps.ref_scan.contains(g.bytes(g.lookup(holder).?), pds) and try g.link(holder, 6) == pds)
                foreign.getPtr(pds).?.* = holder;
        } else {
            var scan = deps.ref_scan.Scanner.init(g.bytes(g.lookup(holder).?));
            while (scan.next()) |target| if (target != pds) {
                if (foreign.getPtr(target)) |found| found.* = holder;
            };
        }
    }
    return foreign;
}

pub fn replaceProductGeometry(g: *const Graph, a: Asset, payload: V, flags: u32, ids: []u64, maps: []u64) !void {
    const r = try tuple(payload, 3);
    if (ids.len != 1 or r[0] != .ref) return error.InvalidColumns;
    const id = r[0].ref;
    if (!g.isA(id, "IFCELEMENT") or g.isA(id, "IFCFEATUREELEMENTSUBTRACTION")) return error.UnsupportedByogClass;
    if (g.o) |o| try o.ensureReferenceIndexForHelper(g.base);
    if (flags & 16 == 0) for (try g.related(id, "IFCRELVOIDSELEMENT")) |rel| {
        if (try g.link(rel, 4) == id) return error.ProductHasOpenings;
    };
    const context = try ctx.resolveWithOwner(g, try spatialContainer(g, id), try owner(r[2]));
    const pds = try g.link(id, 6);
    if (pds != 0 and !g.is(pds, "IFCPRODUCTDEFINITIONSHAPE")) return error.UnsupportedBody;
    const reps: []const u64 = if (pds == 0) &.{} else try g.refs(pds, 2);
    const foreign = try foreignHolders(g, id, pds, reps);
    const shared = pds != 0 and foreign.get(pds).? != 0;
    const body = try stageAsset(g, a, context, try frame(r[1]), false, maps);
    const changes_start = if (g.o) |o| o.pending.?.changes.items.len else 0;
    var discarded: std.ArrayList(u64) = .empty;
    var children: std.ArrayList(V) = .empty;
    var found = false;
    for (reps) |rep| {
        if (!g.is(rep, "IFCSHAPEREPRESENTATION")) return error.UnsupportedBody;
        if (g.eq(rep, 1, .string, "Body")) {
            if (found) return error.AmbiguousBody;
            found = true;
            if (shared or foreign.get(rep).? != 0) {
                try children.append(g.a, try common.shape(g, 0, context.body_context, "Body", body.kind, body.items));
            } else {
                try g.set(rep, 0, ref(context.body_context));
                try g.set(rep, 2, str(body.kind));
                try g.set(rep, 3, list(body.items));
                try children.append(g.a, ref(rep));
            }
        } else if (flags & 8 != 0) {
            const child = if (shared) try g.create("IFCSHAPEREPRESENTATION", &.{ ref(try g.link(rep, 0)), try label(g, rep, 1), try label(g, rep, 2), list(try refs(g, try g.refs(rep, 3))) }) else rep;
            try children.append(g.a, ref(child));
        } else if (!shared and foreign.get(rep).? == 0) {
            try discarded.append(g.a, rep);
        }
    }
    if (!found) try children.append(g.a, try common.shape(g, 0, context.body_context, "Body", body.kind, body.items));
    if (shared or pds == 0) {
        try g.set(id, 6, ref(try common.definition(g, 0, children.items)));
    } else {
        const unchanged = for (reps, 0..) |rep, i| {
            if (i >= children.items.len or children.items[i].ref != rep) break false;
        } else reps.len == children.items.len;
        if (!unchanged) try g.set(pds, 2, list(children.items));
    }
    if (g.o) |o| try deps.safe_delete.reclaimDiscardedGeometry(o, g.base, changes_start, discarded.items);
    ids[0] = id;
}

pub fn stage(g: *const Graph, a: Asset, wire: []const u8, mode: u32, flags: u32, ids: []u64, maps: []u64) !void {
    @branchHint(.cold);
    errdefer g.o.?.abort();
    try g.requireSchema();
    g.o.?.composeBuilders();
    var decoded = try deps.value.decodeBorrowed(g.a, wire);
    defer decoded.deinit();
    if (mode == 1) return replaceProductGeometry(g, a, decoded.value, flags, ids, maps);
    if (mode != 0 or decoded.value != .list) return error.MalformedValue;
    try placeOccurrences(g, a, decoded.value.list, ids, maps);
}
