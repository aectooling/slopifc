//! Opt-in correction of an indexed face whose "hole" is a second island.
//!
//! Some exporters write two separate regions of one flat ceiling as an outer
//! loop and an inner loop that lies wholly outside it. Geometry alone cannot
//! say whether that loop is material. A record is only changed when the
//! covering's own base quantities state the sum of both regions. The loops
//! then become two plain faces; no point is added, moved or removed.
const std = @import("std");
const parser = @import("../parser/parser.zig");
const patching = @import("repair_patch.zig");
const slivers = @import("repair_brep_slivers.zig");
const vec = @import("vec.zig");
const Allocator = std.mem.Allocator;
const File = parser.IfcFile;
const Entity = parser.EntityInstance.EntityInstance;
const Argument = parser.EntityInstance.Argument;
const V = [3]f64;
const P = [2]f64;

const max_ring = 512;
/// Relative. Authored areas carry about 15 digits.
const area_match = 1e-9;

const Candidate = struct {
    product: u64,
    set: Entity,
    face: Islands,
    /// Uses of the representation and of the set that are accounted for.
    rep_uses: u32 = 1,
    set_uses: u32 = 1,
    map: ?Entity = null,
    sets: u32 = 0,
    net: u32 = 0,
    gross: u32 = 0,
    refused: bool = false,
};

/// Returns the number of faces separated. `last` is the highest ID in use.
/// Each relation type is read once, however many faces qualify.
pub fn collect(file: *const File, arena: Allocator, patches: *std.ArrayList(patching.Patch), last: *u64, incoming: []const u32) !usize {
    var voids = file.byType("IFCINDEXEDPOLYGONALFACEWITHVOIDS");
    if (voids.next() == null) return 0;
    const eps = slivers.tolerance(file) orelse return 0;
    const unit = @import("../units.zig").resolveLengthStrict(file) orelse return 0;
    if (!squareMetres(file)) return 0;

    var found: std.ArrayList(Candidate) = .empty;
    var by_product: Index = .empty;
    var by_rep: Index = .empty;
    var by_set: Index = .empty;
    var products = file.byType("IFCCOVERING");
    while (products.next()) |product| {
        if (!std.ascii.eqlIgnoreCase(product.enumAt(8) orelse continue, ".CEILING.")) continue;
        const rep = body(file, product, incoming) orelse continue;
        const set = file.byId(rep.listAt(3).?[0].value.asRef() orelse continue) orelse continue;
        if (!set.isType("IFCPOLYGONALFACESET")) continue;
        const face = try islands(file, arena, set, incoming, eps) orelse continue;
        // A set or representation with two owners fails its use count below.
        if (by_set.contains(set.id) or by_rep.contains(rep.id)) continue;
        try by_product.put(arena, product.id, found.items.len);
        try by_rep.put(arena, rep.id, found.items.len);
        try by_set.put(arena, set.id, found.items.len);
        try found.append(arena, .{ .product = product.id, .set = set, .face = face });
    }
    if (found.items.len == 0) return 0;
    const all = found.items;
    countLayers(file, by_rep, all);
    countSetUses(file, by_set, all);
    readAreas(file, by_product, all, incoming, unit * unit);

    var count: usize = 0;
    var reps = by_rep.iterator();
    while (reps.next()) |entry| {
        const c = &all[entry.value_ptr.*];
        if (incoming[file.rowById(entry.key_ptr.*).?] != c.rep_uses) c.refused = true;
    }
    for (all) |c| {
        if (c.refused or c.sets != 1 or c.net != 1 or c.gross > 1 or incoming[file.rowById(c.set.id).?] != c.set_uses) continue;
        const fresh = std.math.add(u64, last.*, 1) catch return error.ValueOutOfRange;
        last.* = fresh;
        var record = std.Io.Writer.Allocating.init(arena);
        try writeFace(&record.writer, c.face.id, c.face.outer);
        try record.writer.writeByte('\n');
        try writeFace(&record.writer, fresh, c.face.inner);
        try patches.append(arena, .{ .id = c.face.id, .replacement = record.written() });
        try patches.append(arena, .{ .id = c.set.id, .replacement = try std.fmt.allocPrint(
            arena,
            "#{d}=IFCPOLYGONALFACESET(#{d},.F.,(#{d},#{d}),$);",
            .{ c.set.id, c.set.refIdAt(0).?, c.face.id, fresh },
        ) });
        // ColourIndex has one entry per face. Both islands keep the colour.
        if (c.map) |m| {
            const index = m.listAt(3).?[0].value.integer;
            const head = m.source[0..std.mem.lastIndexOfScalar(u8, m.source, '(').?];
            try patches.append(arena, .{ .id = m.id, .replacement = try std.fmt.allocPrint(
                arena,
                "#{d}=IFCINDEXEDCOLOURMAP{s}({d},{d}));",
                .{ m.id, head, index, index },
            ) });
        }
        count += 1;
    }
    return count;
}

const Index = std.AutoHashMapUnmanaged(u64, usize);

fn writeFace(w: *std.Io.Writer, id: u64, ring: []const Argument) !void {
    try w.print("#{d}=IFCINDEXEDPOLYGONALFACE((", .{id});
    for (ring, 0..) |arg, i| {
        if (i != 0) try w.writeByte(',');
        try w.print("{d}", .{arg.value.integer});
    }
    try w.writeAll("));");
}

/// The quantities carry no unit of their own. The project's only assignment
/// must state both the length unit and square metres, each exactly once.
fn squareMetres(file: *const File) bool {
    var projects = file.byType("IFCPROJECT");
    const project = projects.next() orelse return false;
    var all = file.byType("IFCUNITASSIGNMENT");
    const assignment = all.next() orelse return false;
    if (projects.next() != null or all.next() != null or project.refIdAt(8) != assignment.id) return false;
    var lengths: usize = 0;
    var areas: usize = 0;
    for (assignment.listAt(0) orelse return false) |arg| {
        const unit = file.byId(arg.value.asRef() orelse return false) orelse return false;
        const kind = unit.enumAt(1) orelse continue;
        if (std.ascii.eqlIgnoreCase(kind, ".LENGTHUNIT.")) lengths += 1;
        if (!std.ascii.eqlIgnoreCase(kind, ".AREAUNIT.")) continue;
        if (!unit.isType("IFCSIUNIT") or unit.args.len != 4 or unit.args[2].value != .omitted) return false;
        if (!std.ascii.eqlIgnoreCase(unit.enumAt(3) orelse return false, ".SQUARE_METRE.")) return false;
        areas += 1;
    }
    return lengths == 1 and areas == 1;
}

/// The covering's only representation: a Body with one item. The shape must
/// be private, or another product without evidence would change with it.
fn body(file: *const File, product: Entity, incoming: []const u32) ?Entity {
    const shape = file.byId(product.refIdAt(6) orelse return null) orelse return null;
    if (!shape.isType("IFCPRODUCTDEFINITIONSHAPE") or incoming[file.rowById(shape.id).?] != 1) return null;
    const reps = shape.listAt(2) orelse return null;
    if (reps.len != 1) return null;
    const rep = file.byId(reps[0].value.asRef() orelse return null) orelse return null;
    if (!rep.isType("IFCSHAPEREPRESENTATION")) return null;
    if (!std.ascii.eqlIgnoreCase(rep.stringAt(1) orelse return null, "Body")) return null;
    return if ((rep.listAt(3) orelse return null).len == 1) rep else null;
}

const Islands = struct {
    id: u64,
    outer: []const Argument,
    inner: []const Argument,
    /// Sum of both regions, in squared project length units.
    area: f64,
};

fn islands(file: *const File, arena: Allocator, set: Entity, incoming: []const u32, eps: f64) !?Islands {
    if (set.args.len != 4 or set.args[3].value != .omitted) return null;
    // An explicitly open set of one face. A closed set is never reopened.
    if (!std.ascii.eqlIgnoreCase(set.enumAt(1) orelse return null, ".F.")) return null;
    const members = set.listAt(2) orelse return null;
    if (members.len != 1) return null;
    const face = file.byId(members[0].value.asRef() orelse return null) orelse return null;
    if (!face.isType("IFCINDEXEDPOLYGONALFACEWITHVOIDS") or face.args.len != 2) return null;
    if (incoming[file.rowById(face.id).?] != 1) return null;
    const outer = face.listAt(0) orelse return null;
    const inners = face.listAt(1) orelse return null;
    if (inners.len != 1) return null;
    const inner = inners[0].value.asList() orelse return null;
    const list = file.byId(set.refIdAt(0) orelse return null) orelse return null;
    if (!list.isType("IFCCARTESIANPOINTLIST3D")) return null;
    const coords = list.listAt(0) orelse return null;
    const a = try ringPoints(arena, coords, outer) orelse return null;
    const b = try ringPoints(arena, coords, inner) orelse return null;
    const na = areaVector(a);
    const nb = areaVector(b);
    const size_a = vec.length(na);
    const size_b = vec.length(nb);
    if (!(size_a > eps * eps and size_b > eps * eps and std.math.isFinite(size_a + size_b))) return null;
    // A real hole runs against its outer loop. Both islands face one way.
    if (!(vec.dot(na, nb) > 0)) return null;
    const normal = vec.scale(na, 1 / size_a);
    for ([_][]const V{ a, b }) |ring| for (ring) |p| {
        if (!(@abs(vec.dot(normal, vec.sub(p, a[0]))) <= eps)) return null;
    };
    const fa = try flatten(arena, a, normal);
    const fb = try flatten(arena, b, normal);
    if (!simple(fa, eps) or !simple(fb, eps)) return null;
    for (0..fa.len) |i| for (0..fb.len) |j| {
        if (meet(side(fa, i), side(fb, j), eps)) return null;
    };
    if (inside(fa[0], fb) or inside(fb[0], fa)) return null;
    return .{ .id = face.id, .outer = outer, .inner = inner, .area = size_a + size_b };
}

fn ringPoints(arena: Allocator, coords: []const Argument, ring: []const Argument) !?[]const V {
    if (ring.len < 3 or ring.len > max_ring) return null;
    const points = try arena.alloc(V, ring.len);
    for (ring, points) |arg, *p| {
        if (arg.value != .integer or arg.value.integer <= 0 or arg.value.integer > coords.len) return null;
        const row = coords[@intCast(arg.value.integer - 1)].value.asList() orelse return null;
        if (row.len != 3) return null;
        for (row, p) |x, *out| {
            out.* = x.value.asReal() orelse return null;
            if (!std.math.isFinite(out.*)) return null;
        }
    }
    return points;
}

fn areaVector(ring: []const V) V {
    var sum: V = .{ 0, 0, 0 };
    for (1..ring.len - 1) |i| {
        sum = vec.add(sum, vec.cross(vec.sub(ring[i], ring[0]), vec.sub(ring[i + 1], ring[0])));
    }
    return vec.scale(sum, 0.5);
}

/// Distances are kept: the axes are an orthonormal basis of the face plane.
fn flatten(arena: Allocator, ring: []const V, normal: V) ![]const P {
    var axis: V = .{ 0, 0, 0 };
    axis[if (@abs(normal[0]) < 0.6) 0 else 1] = 1;
    const raw = vec.cross(normal, axis);
    const u = vec.scale(raw, 1 / vec.length(raw));
    const v = vec.cross(normal, u);
    const flat = try arena.alloc(P, ring.len);
    for (ring, flat) |p, *q| q.* = .{ vec.dot(p, u), vec.dot(p, v) };
    return flat;
}

fn side(ring: []const P, i: usize) [2]P {
    return .{ ring[i], ring[(i + 1) % ring.len] };
}

fn turn(a: P, b: P, c: P) f64 {
    return (b[0] - a[0]) * (c[1] - a[1]) - (b[1] - a[1]) * (c[0] - a[0]);
}

fn gap(p: P, s: [2]P) f64 {
    const d = P{ s[1][0] - s[0][0], s[1][1] - s[0][1] };
    const len2 = d[0] * d[0] + d[1] * d[1];
    const t = if (len2 == 0) 0 else std.math.clamp(((p[0] - s[0][0]) * d[0] + (p[1] - s[0][1]) * d[1]) / len2, 0, 1);
    return std.math.hypot(p[0] - s[0][0] - t * d[0], p[1] - s[0][1] - t * d[1]);
}

fn meet(s: [2]P, t: [2]P, eps: f64) bool {
    if (@min(@min(gap(s[0], t), gap(s[1], t)), @min(gap(t[0], s), gap(t[1], s))) <= eps) return true;
    return (turn(s[0], s[1], t[0]) > 0) != (turn(s[0], s[1], t[1]) > 0) and
        (turn(t[0], t[1], s[0]) > 0) != (turn(t[0], t[1], s[1]) > 0);
}

fn simple(ring: []const P, eps: f64) bool {
    for (0..ring.len) |i| {
        const s = side(ring, i);
        if (std.math.hypot(s[1][0] - s[0][0], s[1][1] - s[0][1]) <= eps) return false;
        // The next side may share one corner, but not fold back.
        if (gap(side(ring, (i + 1) % ring.len)[1], s) <= eps) return false;
        var j = i + 2;
        while (j < ring.len) : (j += 1) {
            if (i == 0 and j == ring.len - 1) continue;
            if (meet(s, side(ring, j), eps)) return false;
        }
    }
    return true;
}

fn inside(p: P, ring: []const P) bool {
    var in = false;
    for (0..ring.len) |i| {
        const a, const b = side(ring, i);
        if ((a[1] > p[1]) != (b[1] > p[1]) and p[0] < (b[0] - a[0]) * (p[1] - a[1]) / (b[1] - a[1]) + a[0]) in = !in;
    }
    return in;
}

/// Layers only name a representation. A second shape or a mapping does not
/// count here, so the representation is then refused as shared.
fn countLayers(file: *const File, reps: Index, all: []Candidate) void {
    for ([_][]const u8{ "IFCPRESENTATIONLAYERASSIGNMENT", "IFCPRESENTATIONLAYERWITHSTYLE" }) |kind| {
        var layers = file.byType(kind);
        while (layers.next()) |layer| for (layer.listAt(2) orelse continue) |arg| {
            const i = reps.get(arg.value.asRef() orelse continue) orelse continue;
            all[i].rep_uses +|= 1;
        };
    }
}

/// Beside the body, a set may have whole-item styles and one colour map that
/// this pass can extend. Anything else may count faces.
fn countSetUses(file: *const File, sets: Index, all: []Candidate) void {
    var styles = file.byType("IFCSTYLEDITEM");
    while (styles.next()) |style| {
        const i = sets.get(style.refIdAt(0) orelse continue) orelse continue;
        all[i].set_uses +|= 1;
    }
    var maps = file.byType("IFCINDEXEDCOLOURMAP");
    while (maps.next()) |map| {
        const c = &all[sets.get(map.refIdAt(0) orelse continue) orelse continue];
        c.set_uses +|= 1;
        const index = map.listAt(3) orelse &.{};
        // The index list is replaced in the source text.
        if (c.map != null or map.args.len != 4 or index.len != 1 or index[0].value != .integer or
            std.mem.indexOf(u8, map.source, "/*") != null) c.refused = true;
        c.map = map;
    }
}

/// Openings, projections and parts can all make a base area mean something
/// other than this one face, so any of them rules the covering out.
fn readAreas(file: *const File, products: Index, all: []Candidate, incoming: []const u32, scale: f64) void {
    for ([_][]const u8{ "IFCRELVOIDSELEMENT", "IFCRELPROJECTSELEMENT", "IFCRELAGGREGATES", "IFCRELNESTS" }) |kind| {
        var rels = file.byType(kind);
        while (rels.next()) |rel| {
            if (rel.refIdAt(4)) |id| if (products.get(id)) |i| {
                all[i].refused = true;
            };
            for (rel.listAt(5) orelse &.{}) |arg| {
                if (products.get(arg.value.asRef() orelse continue)) |i| all[i].refused = true;
            }
        }
    }
    var rels = file.byType("IFCRELDEFINESBYPROPERTIES");
    while (rels.next()) |rel| {
        const related = rel.listAt(4) orelse continue;
        for (related) |arg| {
            const c = &all[products.get(arg.value.asRef() orelse continue) orelse continue];
            const data = file.byId(rel.refIdAt(5) orelse continue) orelse continue;
            if (!data.isType("IFCELEMENTQUANTITY")) continue;
            // Quantities shared with other objects do not measure this one.
            if (related.len != 1 or incoming[file.rowById(data.id).?] != 1) c.refused = true;
            readQuantities(file, data, c, c.face.area * scale);
        }
    }
}

/// One base quantity set with one NetArea. A GrossArea must agree with it.
fn readQuantities(file: *const File, data: Entity, c: *Candidate, area: f64) void {
    if (!std.mem.eql(u8, data.stringAt(2) orelse return, "Qto_CoveringBaseQuantities")) return;
    c.sets +|= 1;
    for (data.listAt(5) orelse return) |arg| {
        const quantity = file.byId(arg.value.asRef() orelse continue) orelse continue;
        if (!quantity.isType("IFCQUANTITYAREA")) continue;
        const name = quantity.stringAt(0) orelse continue;
        if (std.mem.eql(u8, name, "NetArea")) {
            c.net +|= 1;
        } else if (std.mem.eql(u8, name, "GrossArea")) {
            c.gross +|= 1;
        } else continue;
        const value = if (quantity.valueAt(3)) |v| v.asReal() else null;
        const own_unit = (quantity.valueAt(2) orelse .derived) != .omitted;
        if (own_unit or value == null or !(@abs(value.? - area) <= area_match * area)) c.refused = true;
    }
}

const Case = struct {
    closed: []const u8 = ".F.",
    // Islands of 6 m2 and 2 m2, 1 m apart, in millimetres.
    inner: []const u8 = "(0.,3000.,0.),(2000.,3000.,0.),(2000.,4000.,0.),(0.,4000.,0.)",
    net: []const u8 = "8.",
    gross: []const u8 = "8.",
    unit: []const u8 = "$",
    units: []const u8 = "#4,#5",
    kind: []const u8 = ".CEILING.",
    reps: []const u8 = "#11",
    related: []const u8 = "#13",
    extra: []const u8 = "#20=IFCSTYLEDITEM(#10,(),$);",
};

fn fixture(comptime case: Case) []const u8 {
    return @import("../testing/step_fixture.zig").document("IFC4", &.{
        "#1=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,0.01,#2,$);",
        "#2=IFCAXIS2PLACEMENT3D(#3,$,$);#3=IFCCARTESIANPOINT((0.,0.,0.));",
        "#4=IFCSIUNIT(*,.LENGTHUNIT.,.MILLI.,.METRE.);",
        "#5=IFCSIUNIT(*,.AREAUNIT.," ++ case.unit ++ ",.SQUARE_METRE.);",
        "#6=IFCUNITASSIGNMENT((" ++ case.units ++ "));",
        "#7=IFCPROJECT('p',$,$,$,$,$,$,(#1),#6);",
        "#8=IFCCARTESIANPOINTLIST3D(((0.,0.,0.),(3000.,0.,0.),(3000.,2000.,0.),(0.,2000.,0.)," ++ case.inner ++ "));",
        "#9=IFCINDEXEDPOLYGONALFACEWITHVOIDS((1,2,3,4),((5,6,7,8)));",
        "#10=IFCPOLYGONALFACESET(#8," ++ case.closed ++ ",(#9),$);",
        "#11=IFCSHAPEREPRESENTATION(#1,'Body','Tessellation',(#10));",
        "#12=IFCPRODUCTDEFINITIONSHAPE($,$,(" ++ case.reps ++ "));",
        "#13=IFCCOVERING('c',$,$,$,$,$,#12,$," ++ case.kind ++ ");",
        "#14=IFCQUANTITYAREA('NetArea','',$," ++ case.net ++ ",$);",
        "#15=IFCQUANTITYAREA('GrossArea','',$," ++ case.gross ++ ",$);",
        "#16=IFCELEMENTQUANTITY('q',$,'Qto_CoveringBaseQuantities',$,$,(#14,#15));",
        "#17=IFCRELDEFINESBYPROPERTIES('r',$,$,$,(" ++ case.related ++ "),#16);",
        "#18=IFCCOLOURRGBLIST(((1.,1.,1.)));",
        "#19=IFCINDEXEDCOLOURMAP(#10,0.5,#18,(1));",
        case.extra,
    });
}

fn check(source: []const u8, expected: []const []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var file = try parser.parseBytes(std.testing.allocator, source, "disjoint");
    defer file.deinit();
    var last: u64 = 0;
    const incoming = try patching.references(&file, a, &last);
    const before = last;
    var patches: std.ArrayList(patching.Patch) = .empty;
    const count = try collect(&file, a, &patches, &last, incoming);
    try std.testing.expectEqual(@as(usize, if (expected.len == 0) 0 else 1), count);
    try std.testing.expectEqual(before + count, last);
    try std.testing.expectEqual(expected.len, patches.items.len);
    for (expected, patches.items) |text, patch| try std.testing.expectEqualStrings(text, patch.replacement);
}

test "a disjoint inner loop becomes a second face when the net area includes it" {
    try check(comptime fixture(.{}), &.{
        "#9=IFCINDEXEDPOLYGONALFACE((1,2,3,4));\n#21=IFCINDEXEDPOLYGONALFACE((5,6,7,8));",
        "#10=IFCPOLYGONALFACESET(#8,.F.,(#9,#21),$);",
        "#19=IFCINDEXEDCOLOURMAP(#10,0.5,#18,(1,1));",
    });
}

test "a disjoint inner loop is left without matching area evidence" {
    // Only the outer loop, the difference, and a small disagreement.
    try check(comptime fixture(.{ .net = "6.", .gross = "6." }), &.{});
    try check(comptime fixture(.{ .net = "4." }), &.{});
    try check(comptime fixture(.{ .net = "8.0001" }), &.{});
    try check(comptime fixture(.{ .gross = "6." }), &.{});
    try check(comptime fixture(.{ .unit = ".MILLI." }), &.{});
    try check(comptime fixture(.{ .extra = "#21=IFCRELVOIDSELEMENT('v',$,$,$,#13,#22);#22=IFCOPENINGELEMENT('o',$,$,$,$,$,$,$,$);" }), &.{});
}

test "closed sets, real holes, touching loops and other face maps are left" {
    try check(comptime fixture(.{ .closed = ".T." }), &.{});
    try check(comptime fixture(.{ .closed = "$" }), &.{});
    const reversed = "(0.,4000.,0.),(2000.,4000.,0.),(2000.,3000.,0.),(0.,3000.,0.)";
    try check(comptime fixture(.{ .inner = reversed }), &.{});
    const contained = "(500.,500.,0.),(2500.,500.,0.),(2500.,1500.,0.),(500.,1500.,0.)";
    try check(comptime fixture(.{ .inner = contained }), &.{});
    const touching = "(0.,2000.,0.),(2000.,2000.,0.),(2000.,3000.,0.),(0.,3000.,0.)";
    try check(comptime fixture(.{ .inner = touching }), &.{});
    const raised = "(0.,3000.,5.),(2000.,3000.,5.),(2000.,4000.,5.),(0.,4000.,5.)";
    try check(comptime fixture(.{ .inner = raised }), &.{});
    try check(comptime fixture(.{ .extra = "#21=IFCINDEXEDPOLYGONALTEXTUREMAP((),#10,$,());" }), &.{});
}

test "a body shared with another product is left, and a layer is not a share" {
    const other = "#21=IFCCOVERING('d',$,$,$,$,$,";
    try check(comptime fixture(.{ .extra = other ++ "#12,$,.CEILING.);" }), &.{});
    try check(comptime fixture(.{ .extra = other ++ "#22,$,.CEILING.);#22=IFCPRODUCTDEFINITIONSHAPE($,$,(#11));" }), &.{});
    try check(comptime fixture(.{ .extra = "#21=IFCREPRESENTATIONMAP(#2,#11);" }), &.{});
    try check(comptime fixture(.{ .extra = other ++ "#22,$,.CEILING.);#22=IFCPRODUCTDEFINITIONSHAPE($,$,(#23));" ++
        "#23=IFCSHAPEREPRESENTATION(#1,'Body','Tessellation',(#10));" }), &.{});
    try check(comptime fixture(.{ .extra = "#20=IFCPRESENTATIONLAYERASSIGNMENT('L',$,(#11),$);#21=IFCSTYLEDITEM(#10,(),$);" }), &.{
        "#9=IFCINDEXEDPOLYGONALFACE((1,2,3,4));\n#22=IFCINDEXEDPOLYGONALFACE((5,6,7,8));",
        "#10=IFCPOLYGONALFACESET(#8,.F.,(#9,#22),$);",
        "#19=IFCINDEXEDCOLOURMAP(#10,0.5,#18,(1,1));",
    });
}

test "coverings with parts, other bodies or ambiguous quantities are left" {
    try check(comptime fixture(.{ .kind = ".NOTDEFINED." }), &.{});
    try check(comptime fixture(.{ .kind = "$" }), &.{});
    try check(comptime fixture(.{ .units = "#5" }), &.{});
    try check(comptime fixture(.{ .units = "#4,#5,#5" }), &.{});
    try check(comptime fixture(.{ .reps = "#11,#21", .extra = "#21=IFCSHAPEREPRESENTATION(#1,'Axis','Curve3D',());" }), &.{});
    try check(comptime fixture(.{ .reps = "#21", .extra = "#21=IFCTOPOLOGYREPRESENTATION(#1,'Body','Face',(#10));" }), &.{});
    try check(comptime fixture(.{ .related = "#13,#21", .extra = "#21=IFCCOVERING('d',$,$,$,$,$,$,$,.CEILING.);" }), &.{});
    inline for (.{
        "#21=IFCRELAGGREGATES('a',$,$,$,#13,(#22));",
        "#21=IFCRELNESTS('a',$,$,$,#22,(#13));",
        "#21=IFCRELPROJECTSELEMENT('a',$,$,$,#13,#22);",
        "#21=IFCRELDEFINESBYPROPERTIES('s',$,$,$,(#22),#16);",
        "#21=IFCRELDEFINESBYPROPERTIES('s',$,$,$,(#13),#22);#22=IFCELEMENTQUANTITY('q',$,'Qto_CoveringBaseQuantities',$,$,(#14));",
    }) |extra| try check(comptime fixture(.{ .extra = extra }), &.{});
}
