const std = @import("std");
const ctx = @import("authoring_context.zig");
const common = @import("bim_common.zig");
const byog = @import("byog.zig");
const Graph = ctx.Graph;
const ref = ctx.ref;
const list = ctx.list;
const Map = std.AutoHashMapUnmanaged(u64, u64);

const Target = struct {
    product: u64,
    definition: u64,
    reps: []const u64,
    body: usize,
    item: u64,
    kind: []const u8,
    style: u64,
};

fn targetFor(g: *const Graph, product: u64, item: u64, style: u64) !Target {
    if (!g.isA(product, "IFCPRODUCT")) return error.NotProduct;
    const definition = try g.link(product, 6);
    if (!g.is(definition, "IFCPRODUCTDEFINITIONSHAPE")) return error.UnsupportedBody;
    const reps = try g.refs(definition, 2);
    var body: ?usize = null;
    for (reps, 0..) |rep, i| {
        if (!g.isA(rep, "IFCREPRESENTATION")) return error.UnsupportedBody;
        if (!g.eq(rep, 1, .string, "Body")) continue;
        if (body != null) return error.AmbiguousBody;
        if (!g.is(rep, "IFCSHAPEREPRESENTATION")) return error.UnsupportedBody;
        body = i;
    }
    const kind: []const u8 = if (g.is(item, "IFCTRIANGULATEDFACESET"))
        "Tessellation"
    else if (g.is(item, "IFCFACETEDBREP"))
        "Brep"
    else if (g.is(item, "IFCFACEBASEDSURFACEMODEL"))
        "SurfaceModel"
    else
        return error.InvalidColumns;
    if (style != 0 and !g.isA(style, "IFCPRESENTATIONSTYLE") and !g.is(style, "IFCPRESENTATIONSTYLEASSIGNMENT")) return error.InvalidColumns;
    if (style != 0 and g.base.schema == .ifc2x3 and !g.is(style, "IFCPRESENTATIONSTYLEASSIGNMENT")) return error.InvalidColumns;
    return .{ .product = product, .definition = definition, .reps = reps, .body = body orelse return error.UnsupportedBody, .item = item, .kind = kind, .style = style };
}

fn hasSurfaceColour(g: *const Graph, style: u64) !bool {
    if (!g.is(style, "IFCSURFACESTYLE")) return false;
    for (try g.refs(style, 2)) |component| {
        if (g.isA(component, "IFCSURFACESTYLESHADING") and
            g.is(try g.link(component, 0), "IFCCOLOURRGB")) return true;
    }
    return false;
}

// Search in item order, preferring an occurrence's own colour over its source.
// A visited set keeps malformed cycles and shared operand DAGs bounded.
fn firstStyle(g: *const Graph, body: u64, styles: *const Map) !u64 {
    var stack: std.ArrayList(u64) = .empty;
    var seen: std.AutoHashMapUnmanaged(u64, void) = .empty;
    try stack.append(g.a, body);
    while (stack.pop()) |id| {
        if ((try seen.getOrPut(g.a, id)).found_existing) continue;
        if (styles.get(id)) |styled| {
            for (try g.refs(styled, 1)) |style| {
                if (g.is(style, "IFCPRESENTATIONSTYLEASSIGNMENT")) {
                    // Preserve the wrapper, which IFC2X3 requires.
                    for (try g.refs(style, 0)) |member| {
                        if (try hasSurfaceColour(g, member)) return style;
                    }
                } else if (try hasSurfaceColour(g, style)) return style;
            }
        }
        if (g.isA(id, "IFCREPRESENTATION")) {
            const children = try g.refs(id, 3);
            std.mem.reverse(u64, children);
            try stack.appendSlice(g.a, children);
        } else if (g.is(id, "IFCMAPPEDITEM")) {
            try stack.append(g.a, try g.link(try g.link(id, 0), 1));
        } else if (g.is(id, "IFCCSGSOLID")) {
            try stack.append(g.a, try g.link(id, 0));
        } else if (g.isA(id, "IFCBOOLEANRESULT")) {
            try stack.append(g.a, try g.link(id, 2));
            try stack.append(g.a, try g.link(id, 1));
        }
    }
    return 0;
}

fn apply(g: *const Graph, t: Target, owners: *Map, styles: *const Map) !void {
    const body = t.reps[t.body];
    const style = if (t.style != 0) t.style else try firstStyle(g, body, styles);
    if (style != 0) _ = try g.create("IFCSTYLEDITEM", &.{ ref(t.item), list(&.{ref(style)}), .omitted });
    const items = &[_]ctx.Value{ref(t.item)};
    const products = owners.getPtr(t.definition).?;
    const definitions = owners.getPtr(body).?;
    if (products.* <= 1 and definitions.* <= 1) {
        try g.set(body, 2, ctx.str(t.kind));
        try g.set(body, 3, list(items));
        return;
    }
    const reps = try byog.refs(g, t.reps);
    reps[t.body] = try common.shape(g, 0, try g.link(body, 0), "Body", t.kind, items);
    // Let the last selected owner reuse the original path if nobody else
    // owns it. This also leaves the old items visible to the cleanup pass.
    if (products.* > 1) {
        products.* -= 1;
        for (t.reps, 0..) |rep, i| {
            if (i == t.body) continue;
            const entry = g.lookup(rep) orelse return error.MissingEntity;
            const name = g.base.schema.entityName(entry.type_id);
            reps[i] = ref(try g.create(name, &.{ ref(try g.link(rep, 0)), try byog.label(g, rep, 1), try byog.label(g, rep, 2), list(try byog.refs(g, try g.refs(rep, 3))) }));
        }
        const definition = try g.create("IFCPRODUCTDEFINITIONSHAPE", &.{ try byog.label(g, t.definition, 0), try byog.label(g, t.definition, 1), list(reps) });
        try g.set(t.product, 6, ref(definition));
    } else {
        definitions.* -= 1;
        try g.set(t.definition, 2, list(reps));
    }
}

pub fn stage(g: *const Graph, products: []const u64, items: []const u64, overrides: ?[]const u64, row: *?usize) !void {
    try g.requireSchema();
    var owners: Map = .empty;
    var selected: std.AutoHashMapUnmanaged(u64, void) = .empty;
    const targets = try g.a.alloc(Target, products.len);
    for (targets, products, items, 0..) |*t, product, item, i| {
        row.* = i;
        if ((try selected.getOrPut(g.a, product)).found_existing) return error.DuplicateProduct;
        t.* = try targetFor(g, product, item, if (overrides) |s| s[i] else 0);
        try owners.put(g.a, t.definition, 0);
        try owners.put(g.a, t.reps[t.body], 0);
    }
    row.* = null;
    // One pass for the whole batch, including overlays without an inverse index.
    var styles: Map = .empty;
    var aspects: std.AutoHashMapUnmanaged(u64, void) = .empty;
    for (try g.scanRows(0, 0, &.{ "IFCPRODUCT", "IFCPRODUCTREPRESENTATION", "IFCSHAPEASPECT", "IFCREPRESENTATIONMAP", "IFCSTYLEDITEM" })) |id| {
        if (g.is(id, "IFCSTYLEDITEM")) {
            const item = g.link(id, 0) catch continue;
            if (item != 0 and !styles.contains(item)) try styles.put(g.a, item, id);
        } else if (g.isA(id, "IFCPRODUCT")) {
            const definition = g.link(id, 6) catch continue;
            if (owners.getPtr(definition)) |count| count.* += 1;
        } else if (g.is(id, "IFCSHAPEASPECT")) {
            // PartOfProductDefinitionShape is not a product owner. Only the
            // aspect's ShapeRepresentations participate in Body ownership.
            const definition = g.link(id, 4) catch continue;
            if (owners.contains(definition)) try aspects.put(g.a, definition, {});
            for (try g.refs(id, 0)) |rep| {
                if (owners.getPtr(rep)) |count| count.* += 1;
            }
        } else {
            var scan = common.deps.ref_scan.Scanner.init(g.bytes(g.lookup(id).?));
            while (scan.next()) |target| {
                if (owners.getPtr(target)) |count| count.* += 1;
            }
        }
    }
    const o = g.o.?;
    const start = o.pending.?.changes.items.len;
    for (targets, 0..) |t, i| {
        row.* = i;
        // Splitting a definition cannot decide which product owns its aspects.
        if (owners.get(t.definition).? > 1 and aspects.contains(t.definition)) return error.UnsupportedBody;
        try apply(g, t, &owners, &styles);
    }
    row.* = null;
    try common.deps.safe_delete.reclaimDiscardedGeometry(o, g.base, start, &.{});
}
