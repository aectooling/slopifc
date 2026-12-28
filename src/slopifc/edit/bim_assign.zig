const std = @import("std");
const c = @import("bim_common.zig");
const ctx = @import("authoring_context.zig");
const Graph = ctx.Graph;
const Result = @import("bim_move_to_storey.zig").Result;

pub const Type = struct { ids: []const u64, type_id: u64, random_bytes: []const u8 };
pub const Material = struct { ids: []const u64, material_id: u64, random_bytes: []const u8 };

pub fn setType(g: *const Graph, input: Type) !Result {
    return assign(g, input.ids, input.type_id, input.random_bytes, .typing);
}

pub fn setMaterial(g: *const Graph, input: Material) !Result {
    return assign(g, input.ids, input.material_id, input.random_bytes, .material);
}

// Restrict typing to known product pairs. Subclasses such as WallStandardCase
// inherit the occurrence family. IFC2X3 doors and windows use Style.
fn occurrenceFamily(g: *const Graph, target: u64) ![]const u8 {
    const t = g.lookup(target) orelse return error.MissingEntity;
    if (!g.isA(target, "IFCTYPEPRODUCT")) return error.UnsupportedAuthoringType;
    const name = g.base.schema.entityName(t.type_id);
    if (g.is(target, "IFCDOORSTYLE")) return "IFCDOOR";
    if (g.is(target, "IFCWINDOWSTYLE")) return "IFCWINDOW";
    if (!std.ascii.endsWithIgnoreCase(name, "TYPE")) return error.UnsupportedAuthoringType;
    return name[0 .. name.len - 4];
}

fn material(g: *const Graph, id: u64) bool {
    return g.is(id, "IFCMATERIAL") or g.is(id, "IFCMATERIALLIST") or g.is(id, "IFCMATERIALLAYERSET") or
        g.is(id, "IFCMATERIALPROFILESET") or g.is(id, "IFCMATERIALCONSTITUENTSET");
}

const Kind = enum { typing, material };

fn assign(g: *const Graph, ids: []const u64, target: u64, entropy: []const u8, kind: Kind) !Result {
    const o = g.o.?;
    errdefer o.abort();
    try g.requireSchema();
    if (ids.len == 0) return error.InvalidColumns;
    if (g.lookup(target) == null) return error.MissingEntity;
    const typing = kind == .typing;
    const name = if (typing) "IFCRELDEFINESBYTYPE" else "IFCRELASSOCIATESMATERIAL";
    const family = if (typing) try occurrenceFamily(g, target) else "IFCELEMENT";
    if (!typing and !material(g, target)) return error.UnsupportedAuthoringType;
    try o.ensureReferenceIndexForHelper(g.base);

    var previous: std.AutoHashMapUnmanaged(u64, ?u64) = .empty;
    var relations: std.AutoArrayHashMapUnmanaged(u64, void) = .empty;
    for (ids) |id| {
        if (g.lookup(id) == null) return error.MissingEntity;
        if (!g.isA(id, family) and (typing or !g.isA(id, "IFCELEMENTTYPE"))) return error.UnsupportedAuthoringType;
        const slot = try previous.getOrPut(g.a, id);
        if (slot.found_existing) return error.InvalidColumns;
        slot.value_ptr.* = null;
        for (try o.referenceHolders(g.base, id, g.a)) |r| {
            if (g.is(r, name)) try relations.put(g.a, r, {});
        }
    }
    for (try g.related(target, name)) |r| try relations.put(g.a, r, {});
    // Gather via indexed inverse edges, then decode each shared list once.
    var destination: ?u64 = null;
    var combined: std.ArrayList(ctx.Value) = .empty;
    var empty: std.ArrayList(u64) = .empty;
    for (relations.keys()) |r| {
        const parent = try g.link(r, 5);
        const dest = parent == target;
        if (dest) {
            if (destination != null) return error.AmbiguousParent;
            destination = r;
        }
        const members = try g.refs(r, 4);
        var retained: std.ArrayList(ctx.Value) = .empty;
        for (members) |id| {
            if (previous.getPtr(id)) |old| {
                if (old.* != null) return error.AmbiguousParent;
                old.* = parent;
                if (!dest) continue;
            }
            try retained.append(g.a, ctx.ref(id));
        }
        if (dest) {
            combined = retained;
        } else if (retained.items.len != members.len) {
            // Usage objects can require an inverse association. Never orphan them.
            if (typing) {
                if (!g.isA(parent, "IFCTYPEPRODUCT")) return error.UnsupportedAuthoringType;
            } else if (!material(g, parent)) return error.UnsupportedAuthoringType;
            if (retained.items.len == 0) try empty.append(g.a, r) else try g.set(r, 4, ctx.list(retained.items));
        }
    }
    const before = combined.items.len;
    for (ids) |id| {
        const old = previous.get(id).?;
        if (typing) try @import("bim_type_shape.zig").remap(g, id, old, target);
        if (old != target) try combined.append(g.a, ctx.ref(id));
    }
    if (destination) |r| {
        if (combined.items.len != before) try g.set(r, 4, ctx.list(combined.items));
    } else {
        try c.deps.products.checkGuids(o, g.base, entropy, 1, 1);
        const owner = try g.link(if (typing) target else ids[0], 1);
        if (owner == 0 and g.base.schema == .ifc2x3) return error.OwnerHistoryRequired;
        if (owner != 0 and !g.is(owner, "IFCOWNERHISTORY")) return error.InvalidOwnerHistory;
        try c.relation(g, name, c.gid(entropy, 0), owner, ctx.list(combined.items), ctx.ref(target));
    }
    for (empty.items) |r| {
        if ((try o.referenceHolders(g.base, r, g.a)).len != 0) return error.UnsupportedBimOperation;
        try o.delete(g.base, try c.deps.properties.rowFor(o, g.base, r));
    }
    return .{ .ids = ids };
}
