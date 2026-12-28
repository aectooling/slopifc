//! Occurrence-side geometry for SetType. The caller owns the batch transaction.
const std = @import("std");
const ctx = @import("authoring_context.zig");
const c = @import("bim_common.zig");
const Graph = ctx.Graph;
const ref = ctx.ref;
const Values = std.ArrayList(ctx.Value);

const Map = struct {
    id: u64,
    context: u64,
    label: []const u8,
    is3: bool,
    used: bool = false,
};

fn maps(g: *const Graph, id: u64) ![]Map {
    if (!g.isA(id, "IFCTYPEPRODUCT") or (try g.attr(id, 6)).kind == .omitted) return &.{};
    const ids = try g.refs(id, 6);
    const out = try g.a.alloc(Map, ids.len);
    for (ids, out, 0..) |map, *m, i| {
        if (!g.is(map, "IFCREPRESENTATIONMAP")) return error.UnsupportedBody;
        const origin = try g.link(map, 0);
        const source = try g.link(map, 1);
        if (origin == 0 or !g.is(source, "IFCSHAPEREPRESENTATION") or (try g.refs(source, 3)).len == 0) return error.UnsupportedBody;
        _ = try g.axis(origin);
        m.* = .{
            .id = map,
            .context = try g.link(source, 0),
            .label = try c.readLabel(g, source, 1) orelse return error.UnsupportedBody,
            .is3 = g.is(origin, "IFCAXIS2PLACEMENT3D"),
        };
        if (!g.isA(m.context, "IFCREPRESENTATIONCONTEXT")) return error.UnsupportedBody;
        for (out[0..i]) |prev| {
            if (prev.context == m.context and std.ascii.eqlIgnoreCase(prev.label, m.label)) return error.UnsupportedBody;
        }
    }
    return out;
}

fn find(entries: []Map, id: u64) ?*Map {
    for (entries) |*m| if (m.id == id) return m;
    return null;
}

// Never silently drop an instance transform and recreate the same view at
// identity just because the two types use different representation contexts.
fn corresponding(previous: Map, entries: []Map) !?Map {
    var other_context = false;
    for (entries) |m| {
        if (!std.ascii.eqlIgnoreCase(previous.label, m.label)) continue;
        if (previous.context == m.context) return m;
        other_context = true;
    }
    if (other_context) return error.UnsupportedBody;
    return null;
}

fn identity(g: *const Graph, is3: bool) !u64 {
    if (is3) return g.create("IFCCARTESIANTRANSFORMATIONOPERATOR3D", &.{ .omitted, .omitted, ref(try c.point(g, &.{ 0, 0, 0 })), .omitted, .omitted });
    return g.create("IFCCARTESIANTRANSFORMATIONOPERATOR2D", &.{ .omitted, .omitted, ref(try c.point(g, &.{ 0, 0 })), .omitted });
}

fn optionalText(g: *const Graph, id: u64, index: usize) !ctx.Value {
    return if (try c.readLabel(g, id, index)) |text| ctx.str(text) else .omitted;
}

fn discard(g: *const Graph, id: u64) !void {
    const o = g.o.?;
    const row = try c.deps.properties.rowFor(o, g.base, id);
    try o.delete(g.base, row);
}

pub fn remap(g: *const Graph, occurrence: u64, old_type: ?u64, new_type: u64) !void {
    if (g.o == null or g.o.?.pending == null) return error.NoTransaction;
    errdefer g.o.?.abort();
    if (!g.isA(occurrence, "IFCPRODUCT")) return;
    const old = try maps(g, old_type orelse 0);
    const new = try maps(g, new_type);
    if (old.len == 0 and new.len == 0) return;
    // IfcProduct.PlacementForShapeRepresentation requires an existing placement.
    if (new.len != 0 and !g.isA(try g.link(occurrence, 5), "IFCOBJECTPLACEMENT")) return error.UnsupportedPlacement;

    const def = try g.link(occurrence, 6);
    if (def != 0 and !g.is(def, "IFCPRODUCTDEFINITIONSHAPE")) return error.UnsupportedBody;
    const shared = def != 0 and (try g.related(def, "IFCPRODUCT")).len > 1;
    const shapes: []const u64 = if (def == 0) &.{} else try g.refs(def, 2);
    var reps: Values = .empty;
    var changed = false;
    for (shapes) |shape| {
        const context = try g.link(shape, 0);
        // A local representation already occupying this slot takes precedence
        // over adding a second Body (or plan) from the new type.
        for (new) |*m| {
            if (g.eq(shape, 1, .string, m.label) and context == m.context) m.used = true;
        }
        var items: Values = .empty;
        var edited = false;
        for (try g.refs(shape, 3)) |item| {
            const source = if (g.is(item, "IFCMAPPEDITEM")) try g.link(item, 0) else 0;
            const previous = find(old, source) orelse {
                try items.append(g.a, ref(item));
                continue;
            };
            if (!g.is(shape, "IFCSHAPEREPRESENTATION") or !g.eq(shape, 1, .string, previous.label) or context != previous.context) return error.UnsupportedBody;
            if (find(new, source) != null) {
                try items.append(g.a, ref(item));
                continue;
            }
            edited = true;
            if (try corresponding(previous.*, new)) |m| {
                const target = try g.link(item, 1);
                if (m.is3 != previous.is3 or !g.isA(target, if (m.is3) "IFCCARTESIANTRANSFORMATIONOPERATOR3D" else "IFCCARTESIANTRANSFORMATIONOPERATOR2D")) return error.UnsupportedBody;
                const replacement = try g.create("IFCMAPPEDITEM", &.{ ref(m.id), ref(target) });
                try c.applyStyle(g, replacement, try c.stylesOf(g, item));
                try items.append(g.a, ref(replacement));
            }
        }
        if (!edited) {
            try reps.append(g.a, ref(shape));
            continue;
        }
        changed = true;
        const private = !shared and (try g.holders(shape, &.{ "IFCPRODUCTREPRESENTATION", "IFCSHAPEASPECT", "IFCREPRESENTATIONMAP" })).len == 1;
        if (items.items.len == 0) {
            if (private) try discard(g, shape);
        } else if (private) {
            try g.set(shape, 3, ctx.list(items.items));
            try reps.append(g.a, ref(shape));
        } else {
            const copy = try g.create("IFCSHAPEREPRESENTATION", &.{ ref(context), try optionalText(g, shape, 1), try optionalText(g, shape, 2), ctx.list(items.items) });
            try reps.append(g.a, ref(copy));
        }
    }
    for (new) |m| {
        if (m.used) continue;
        const item = try g.create("IFCMAPPEDITEM", &.{ ref(m.id), ref(try identity(g, m.is3)) });
        try reps.append(g.a, try c.shape(g, 0, m.context, m.label, "MappedRepresentation", &.{ref(item)}));
        changed = true;
    }
    if (!changed) return;
    if (def != 0 and (try g.related(def, "IFCSHAPEASPECT")).len != 0) return error.UnsupportedBody;
    if (reps.items.len == 0) {
        try c.assignShape(g, occurrence, 0);
        if (!shared) try discard(g, def);
    } else if (def == 0) {
        try c.assignShape(g, occurrence, try c.definition(g, 0, reps.items));
    } else if (shared) {
        const copy = try g.create("IFCPRODUCTDEFINITIONSHAPE", &.{ try optionalText(g, def, 0), try optionalText(g, def, 1), ctx.list(reps.items) });
        try c.assignShape(g, occurrence, copy);
    } else {
        if (shapes.len == reps.items.len) {
            for (shapes, reps.items) |id, rep| {
                if (id != rep.ref) break;
            } else return;
        }
        try g.set(def, 2, ctx.list(reps.items));
    }
}
