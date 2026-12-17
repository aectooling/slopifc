//! Columnar analytic B-rep authoring. All references are local to an item.
const std = @import("std");
const cold_host = @import("cold_host.zig").edit_cold_dependencies;
const c = cold_host.construct;
const edit = c.edit;
const meshes = cold_host.meshes;
const memory = cold_host.memory;
const storage = cold_host.arena;
const real = cold_host.real;

pub const Encoding = enum(u8) { auto, advanced, faceted };
pub const ItemKind = enum(u8) { solid, surface };
pub const SurfaceKind = enum(u8) { plane, cylinder, sphere, torus, bspline };
pub const CurveKind = enum(u8) { line, circle, ellipse, polyline, bspline };
pub const no_vertex = std.math.maxInt(u32);

pub const Columns = struct {
    encoding: u32 = 0,
    item_kinds: []const u8 = &.{},
    item_encodings: []const u8 = &.{},
    surface_offsets: []const u64 = &.{},
    curve_offsets: []const u64 = &.{},
    vertex_offsets: []const u64 = &.{},
    edge_offsets: []const u64 = &.{},
    shell_offsets: []const u64 = &.{},
    surface_kinds: []const u8 = &.{},
    surface_real_offsets: []const u64 = &.{},
    surface_reals: []const f64 = &.{},
    surface_int_offsets: []const u64 = &.{},
    surface_ints: []const u32 = &.{},
    curve_kinds: []const u8 = &.{},
    curve_real_offsets: []const u64 = &.{},
    curve_reals: []const f64 = &.{},
    curve_int_offsets: []const u64 = &.{},
    curve_ints: []const u32 = &.{},
    vertex_positions: []const [3]f64 = &.{},
    edge_vertices: []const [2]u32 = &.{},
    edge_curves: []const u32 = &.{},
    edge_same_sense: []const u8 = &.{},
    shell_closed: []const u8 = &.{},
    shell_face_offsets: []const u64 = &.{},
    face_surfaces: []const u32 = &.{},
    face_same_sense: []const u8 = &.{},
    face_loop_offsets: []const u64 = &.{},
    loop_orientations: []const u8 = &.{},
    loop_outer: []const u8 = &.{},
    loop_edge_offsets: []const u64 = &.{},
    loop_vertices: []const u32 = &.{},
    use_edges: []const u32 = &.{},
    use_orientations: []const u8 = &.{},
};

/// Column names shared by the native and WASM decoders.
pub const names = .{
    .item_kinds = "itemKinds",
    .item_encodings = "itemEncodings",
    .surface_offsets = "surfaceOffsets",
    .curve_offsets = "curveOffsets",
    .vertex_offsets = "vertexOffsets",
    .edge_offsets = "edgeOffsets",
    .shell_offsets = "shellOffsets",
    .surface_kinds = "surfaceKinds",
    .surface_real_offsets = "surfaceRealOffsets",
    .surface_reals = "surfaceReals",
    .surface_int_offsets = "surfaceIntOffsets",
    .surface_ints = "surfaceInts",
    .curve_kinds = "curveKinds",
    .curve_real_offsets = "curveRealOffsets",
    .curve_reals = "curveReals",
    .curve_int_offsets = "curveIntOffsets",
    .curve_ints = "curveInts",
    .vertex_positions = "vertexPositions",
    .edge_vertices = "edgeVertices",
    .edge_curves = "edgeCurves",
    .edge_same_sense = "edgeSameSense",
    .shell_closed = "shellClosed",
    .shell_face_offsets = "shellFaceOffsets",
    .face_surfaces = "faceSurfaces",
    .face_same_sense = "faceSameSense",
    .face_loop_offsets = "faceLoopOffsets",
    .loop_orientations = "loopOrientations",
    .loop_outer = "loopOuter",
    .loop_edge_offsets = "loopEdgeOffsets",
    .loop_vertices = "loopVertices",
    .use_edges = "useEdges",
    .use_orientations = "useOrientations",
};

const Range = struct {
    first: usize,
    end: usize,

    fn len(self: Range) usize {
        return self.end - self.first;
    }
};

fn range(offsets: []const u64, row: usize) Range {
    return .{ .first = @intCast(offsets[row]), .end = @intCast(offsets[row + 1]) };
}

fn values(slice: anytype, offsets: []const u64, row: usize) @TypeOf(slice) {
    if (offsets.len == 0) return &.{};
    const r = range(offsets, row);
    return slice[r.first..r.end];
}

const Item = struct {
    surfaces: Range,
    curves: Range,
    vertices: Range,
    edges: Range,
    shells: Range,
    faces: Range,
    loops: Range,
    uses: Range,

    fn get(input: Columns, row: usize) Item {
        const shells = range(input.shell_offsets, row);
        const faces: Range = .{
            .first = @intCast(input.shell_face_offsets[shells.first]),
            .end = @intCast(input.shell_face_offsets[shells.end]),
        };
        const loops: Range = .{
            .first = @intCast(input.face_loop_offsets[faces.first]),
            .end = @intCast(input.face_loop_offsets[faces.end]),
        };
        return .{
            .surfaces = range(input.surface_offsets, row),
            .curves = range(input.curve_offsets, row),
            .vertices = range(input.vertex_offsets, row),
            .edges = range(input.edge_offsets, row),
            .shells = shells,
            .faces = faces,
            .loops = loops,
            .uses = .{
                .first = @intCast(input.loop_edge_offsets[loops.first]),
                .end = @intCast(input.loop_edge_offsets[loops.end]),
            },
        };
    }
};

const Check = struct {
    overlay: *edit.EditOverlay,
    poll: *c.Poller,
    item: ?u32 = null,

    fn fail(self: Check, err: anytype, column: []const u8, row: ?usize) @TypeOf(err) {
        return c.fail(self.overlay, err, .{
            .row = self.item,
            .column = column,
            .table_row = if (row) |i| @intCast(i) else null,
        });
    }

    fn offsets(self: Check, column: []const u64, count: usize, len: usize, name: []const u8, parents: []const []const u64) !void {
        if (column.len == 0 or column.len - 1 != count) return self.fail(error.InvalidColumns, name, null);
        var previous: u64 = 0;
        for (column, 0..) |value, i| {
            try self.poll.tick(1);
            if ((i == 0 and value != 0) or (i == count and value != len) or value < previous or value > len) {
                var context = self;
                if (count != 0) context.item = @intCast(itemOf(@min(i, count - 1), parents));
                return context.fail(error.InvalidColumns, name, i);
            }
            previous = value;
        }
    }

    /// Walk already checked ownership columns from the inner table to the
    /// item, skipping empty ranges. Only refusals need the reverse lookup.
    fn itemOf(row: usize, parents: []const []const u64) usize {
        var owner = row;
        for (parents) |offsets_| {
            var first: usize = 0;
            var end = offsets_.len - 1;
            while (end - first > 1) {
                const middle = first + (end - first) / 2;
                if (offsets_[middle] <= owner) first = middle else end = middle;
            }
            owner = first;
        }
        return owner;
    }

    fn shape(self: Check, input: Columns, ids: usize) !void {
        const count = input.item_kinds.len;
        if (count == 0) return self.fail(error.InvalidColumns, names.item_kinds, null);
        inline for (.{ "item_kinds", "surface_kinds", "curve_kinds", "vertex_positions", "edge_vertices", "shell_closed", "face_surfaces", "loop_orientations", "use_edges" }) |field| {
            if (@field(input, field).len > std.math.maxInt(u32)) return self.fail(error.SlotOverflow, @field(names, field), null);
        }
        if (ids != count) return self.fail(error.InvalidColumns, "ids", null);
        if (input.encoding > @backingInt(Encoding.faceted)) return self.fail(error.InvalidColumns, "encoding", null);
        inline for (.{
            .{ "item_encodings", count, true },
            .{ "edge_curves", input.edge_vertices.len, false },
            .{ "edge_same_sense", input.edge_vertices.len, false },
            .{ "face_same_sense", input.face_surfaces.len, false },
            .{ "loop_outer", input.loop_orientations.len, false },
            .{ "loop_vertices", input.loop_orientations.len, true },
            .{ "use_orientations", input.use_edges.len, false },
        }) |rule| {
            const length = @field(input, rule[0]).len;
            if (length != rule[1] and !(rule[2] and length == 0))
                return self.fail(error.InvalidColumns, @field(names, rule[0]), null);
        }
        inline for (.{
            .{ "surface_offsets", count, input.surface_kinds.len, .{}, false },
            .{ "curve_offsets", count, input.curve_kinds.len, .{}, false },
            .{ "vertex_offsets", count, input.vertex_positions.len, .{}, false },
            .{ "edge_offsets", count, input.edge_vertices.len, .{}, false },
            .{ "shell_offsets", count, input.shell_closed.len, .{}, false },
            .{ "surface_real_offsets", input.surface_kinds.len, input.surface_reals.len, .{"surface_offsets"}, false },
            .{ "surface_int_offsets", input.surface_kinds.len, input.surface_ints.len, .{"surface_offsets"}, true },
            .{ "curve_real_offsets", input.curve_kinds.len, input.curve_reals.len, .{"curve_offsets"}, false },
            .{ "curve_int_offsets", input.curve_kinds.len, input.curve_ints.len, .{"curve_offsets"}, true },
            .{ "shell_face_offsets", input.shell_closed.len, input.face_surfaces.len, .{"shell_offsets"}, false },
            .{ "face_loop_offsets", input.face_surfaces.len, input.loop_orientations.len, .{ "shell_face_offsets", "shell_offsets" }, false },
            .{ "loop_edge_offsets", input.loop_orientations.len, input.use_edges.len, .{ "face_loop_offsets", "shell_face_offsets", "shell_offsets" }, false },
        }) |rule| {
            const column = @field(input, rule[0]);
            if (!(rule[4] and column.len == 0 and rule[2] == 0)) {
                var parents: [rule[3].len][]const u64 = undefined;
                inline for (rule[3], 0..) |parent, i| parents[i] = @field(input, parent);
                try self.offsets(column, rule[1], rule[2], @field(names, rule[0]), &parents);
            }
        }
    }

    fn byte(self: Check, value: u8, limit: u8, column: []const u8, row: usize) !void {
        if (value >= limit) return self.fail(error.InvalidColumns, column, row);
    }

    fn finite(self: Check, data: []const f64, column: []const u8, row: usize) !void {
        for (data) |value| {
            try self.poll.tick(1);
            if (!std.math.isFinite(value)) return self.fail(error.NonFiniteReal, column, row);
        }
    }
};

const Spline = struct {
    degree: u32,
    points: u32,
    knots: u32,

    fn validate(self: Spline, check: Check, knots: []const f64, mults: []const u32, reals: []const u8, ints: []const u8, row: usize) !void {
        if (self.degree < 1 or self.degree > 25 or self.points <= self.degree or self.knots < 2)
            return check.fail(error.InvalidBrepGeometry, ints, row);
        var sum: u64 = 0;
        for (knots, mults, 0..) |knot, mult, i| {
            try check.poll.tick(1);
            if (i > 0 and knot <= knots[i - 1]) return check.fail(error.InvalidBrepGeometry, reals, row);
            if (mult == 0 or mult > self.degree + 1 or (i > 0 and i + 1 < knots.len and mult > self.degree))
                return check.fail(error.InvalidBrepGeometry, ints, row);
            sum += mult;
        }
        if (sum != @as(u64, self.points) + self.degree + 1) return check.fail(error.InvalidBrepGeometry, ints, row);
    }
};

const Geometry = struct {
    data: []const f64,
    integers: []const u32,

    fn surface(input: Columns, row: usize) Geometry {
        return .{
            .data = values(input.surface_reals, input.surface_real_offsets, row),
            .integers = values(input.surface_ints, input.surface_int_offsets, row),
        };
    }

    fn curve(input: Columns, row: usize) Geometry {
        return .{
            .data = values(input.curve_reals, input.curve_real_offsets, row),
            .integers = values(input.curve_ints, input.curve_int_offsets, row),
        };
    }

    fn validate(self: Geometry, check: Check, kind: u8, row: usize, comptime is_surface: bool) !void {
        const reals = if (is_surface) names.surface_reals else names.curve_reals;
        const ints = if (is_surface) names.surface_ints else names.curve_ints;
        try check.byte(kind, 5, if (is_surface) names.surface_kinds else names.curve_kinds, row);
        try check.finite(self.data, reals, row);
        if (kind == 4) {
            const header: usize = if (is_surface) 7 else 4;
            if (self.integers.len < header) return check.fail(error.InvalidColumns, ints, row);
            const i = self.integers;
            const u: Spline = if (is_surface)
                .{ .degree = i[0], .points = i[2], .knots = i[4] }
            else
                .{ .degree = i[0], .points = i[1], .knots = i[2] };
            const v: Spline = if (is_surface) .{ .degree = i[1], .points = i[3], .knots = i[5] } else .{ .degree = 0, .points = 1, .knots = 0 };
            const flags = i[header - 1];
            if (flags > (if (is_surface) @as(u32, 7) else 3) or @as(u64, header) + u.knots + v.knots != i.len)
                return check.fail(error.InvalidColumns, ints, row);
            const points = @as(u64, u.points) * v.points;
            const width: u64 = if (flags & 1 != 0) 4 else 3;
            if (points > self.data.len / width or points * width + u.knots + v.knots != self.data.len)
                return check.fail(error.InvalidColumns, reals, row);
            const knot_start: usize = @intCast(points * 3);
            const v_start = knot_start + u.knots;
            const weight_start = v_start + v.knots;
            try u.validate(check, self.data[knot_start..v_start], i[header..][0..u.knots], reals, ints, row);
            if (is_surface) try v.validate(check, self.data[v_start..weight_start], i[header + u.knots ..], reals, ints, row);
            for (self.data[weight_start..]) |weight| {
                try check.poll.tick(1);
                if (weight <= 0) return check.fail(error.InvalidBrepGeometry, reals, row);
            }
            return;
        }
        if (self.integers.len != 0) return check.fail(error.InvalidColumns, ints, row);
        if (!is_surface and kind == 3) {
            if (self.data.len < 6 or self.data.len % 3 != 0) return check.fail(error.InvalidColumns, reals, row);
            return;
        }
        const widths = if (is_surface) [4]usize{ 9, 10, 10, 11 } else [4]usize{ 6, 10, 11, 0 };
        if (self.data.len != widths[kind]) return check.fail(error.InvalidColumns, reals, row);
        const z = c.unit(self.data[3..6].*) catch |err| return check.fail(err, reals, row);
        if (!is_surface and kind == 0) return;
        const x = c.unit(self.data[6..9].*) catch |err| return check.fail(err, reals, row);
        if (@abs(z[0] * x[0] + z[1] * x[1] + z[2] * x[2]) > 1e-10)
            return check.fail(error.InvalidPlacementAxes, reals, row);
        for (self.data[9..]) |radius| if (radius <= 0) return check.fail(error.InvalidBrepGeometry, reals, row);
        if (is_surface and kind == 3 and self.data[10] >= self.data[9]) return check.fail(error.InvalidBrepGeometry, reals, row);
    }
};
const FaceOwner = struct { shell: u32 = 0, face: u32 = 0 };

fn resizeScratch(list: anytype, allocator: std.mem.Allocator, count: usize) !void {
    try list.ensureTotalCapacityPrecise(allocator, count);
    list.items.len = count;
}

fn root(nodes: []u32, node: u32) u32 {
    var i = node;
    while (nodes[i] != i) {
        nodes[i] = nodes[nodes[i]];
        i = nodes[i];
    }
    return i;
}

const Topology = struct {
    edges: std.ArrayList(FaceOwner) = .empty,
    point_owners: std.ArrayList(FaceOwner) = .empty,
    directions: std.ArrayList(u8) = .empty,
    nodes: std.ArrayList(u32) = .empty,
    ranks: std.ArrayList(u8) = .empty,
    refs: std.ArrayList(u8) = .empty,

    fn deinit(self: *Topology, allocator: std.mem.Allocator) void {
        self.edges.deinit(allocator);
        self.point_owners.deinit(allocator);
        self.directions.deinit(allocator);
        self.nodes.deinit(allocator);
        self.ranks.deinit(allocator);
        self.refs.deinit(allocator);
    }

    fn join(self: *Topology, a: u32, b: u32) bool {
        const parents = self.nodes.items;
        const ranks = self.ranks.items;
        var x = root(parents, a);
        var y = root(parents, b);
        if (x == y) return false;
        if (ranks[x] < ranks[y]) std.mem.swap(u32, &x, &y);
        parents[y] = x;
        if (ranks[x] == ranks[y]) ranks[x] += 1;
        return true;
    }

    fn lookup(check: Check, index: u32, rows: Range, column: []const u8, row: usize) !usize {
        if (index >= rows.len()) return check.fail(error.BrepIndexOutOfRange, column, row);
        return rows.first + index;
    }

    fn bitBytes(rows: Range) usize {
        return rows.len() / 8 + @intFromBool(rows.len() % 8 != 0);
    }

    fn mark(bits: []u8, index: u32) void {
        _ = markNew(bits, index);
    }

    fn markNew(bits: []u8, index: u32) bool {
        const mask = @as(u8, 1) << @as(u3, @truncate(index));
        const slot = &bits[index / 8];
        const is_new = slot.* & mask == 0;
        slot.* |= mask;
        return is_new;
    }

    fn unmark(bits: []u8, index: u32) void {
        bits[index / 8] &= ~(@as(u8, 1) << @as(u3, @truncate(index)));
    }

    fn allUsed(check: Check, bits: []const u8, rows: Range, column: []const u8) !void {
        for (0..rows.len()) |i| {
            try check.poll.tick(1);
            if (bits[i / 8] & (@as(u8, 1) << @as(u3, @truncate(i))) == 0)
                return check.fail(error.BrepUnusedRow, column, rows.first + i);
        }
    }

    fn validate(self: *Topology, allocator: std.mem.Allocator, check: Check, input: Columns, item: Item, encoding: Encoding, solid: bool) !void {
        if (item.shells.len() == 0) return check.fail(error.BrepEmptyChildren, names.shell_offsets, check.item.?);
        const v_end = bitBytes(item.vertices);
        const c_end = v_end + bitBytes(item.curves);
        const s_end = c_end + bitBytes(item.surfaces);
        const loop_refs_len = if (encoding == .faceted) c_end else 0;
        try resizeScratch(&self.refs, allocator, s_end + loop_refs_len);
        var cleared: usize = 0;
        while (cleared < self.refs.items.len) {
            const size = @min(meshes.poll_interval, self.refs.items.len - cleared);
            try check.poll.tick(size);
            @memset(self.refs.items[cleared..][0..size], 0);
            cleared += size;
        }
        const vertices = self.refs.items[0..v_end];
        const curves = self.refs.items[v_end..c_end];
        const surfaces = self.refs.items[c_end..s_end];
        const loop_refs = self.refs.items[s_end..];
        try resizeScratch(&self.edges, allocator, item.edges.len());
        try resizeScratch(&self.directions, allocator, item.edges.len());
        for (item.edges.first..item.edges.end, self.edges.items, self.directions.items) |i, *edge, *directions| {
            try check.poll.tick(1);
            edge.* = .{};
            directions.* = 0;
            try check.byte(input.edge_same_sense[i], 2, names.edge_same_sense, i);
            for (input.edge_vertices[i]) |vertex| {
                _ = try lookup(check, vertex, item.vertices, names.edge_vertices, i);
                mark(vertices, vertex);
            }
            const curve = input.edge_curves[i];
            _ = try lookup(check, curve, item.curves, names.edge_curves, i);
            mark(curves, curve);
        }
        var loop_check: LoopCheck = .{
            .check = check,
            .input = input,
            .item = item,
            .vertices = vertices,
            .poly_vertices = loop_refs[0..@min(v_end, loop_refs.len)],
            .poly_curves = loop_refs[@min(v_end, loop_refs.len)..],
        };
        var point_owners_initialized = false;
        for (item.shells.first..item.shells.end) |shell| {
            try check.poll.tick(1);
            try check.byte(input.shell_closed[shell], 2, names.shell_closed, shell);
            const closed = input.shell_closed[shell] == 1;
            if (solid and !closed) return check.fail(error.BrepOpenSolid, names.shell_closed, shell);
            const faces = range(input.shell_face_offsets, shell);
            if (faces.len() == 0) return check.fail(error.BrepEmptyChildren, names.shell_face_offsets, shell);
            try resizeScratch(&self.nodes, allocator, faces.len());
            try resizeScratch(&self.ranks, allocator, faces.len());
            if (!closed and faces.len() > 1 and !point_owners_initialized) {
                const interior_groups = if (encoding == .faceted) item.curves.len() else 0;
                try resizeScratch(&self.point_owners, allocator, item.vertices.len() + interior_groups);
                for (self.point_owners.items) |*owner| {
                    try check.poll.tick(1);
                    owner.* = .{ .shell = std.math.maxInt(u32) };
                }
                point_owners_initialized = true;
            }
            loop_check.connect_points = !closed and faces.len() > 1;
            loop_check.shell = @intCast(shell);
            loop_check.closed = closed;
            loop_check.components = 0;
            for (faces.first..faces.end) |face| {
                try check.poll.tick(1);
                const local_face: u32 = @intCast(face - faces.first);
                loop_check.face = local_face;
                self.nodes.items[local_face] = local_face;
                self.ranks.items[local_face] = 0;
                loop_check.components += 1;
                const surface = input.face_surfaces[face];
                const surface_row = try lookup(check, surface, item.surfaces, names.face_surfaces, face);
                mark(surfaces, surface);
                try check.byte(input.face_same_sense[face], 2, names.face_same_sense, face);
                const loops = range(input.face_loop_offsets, face);
                if (loops.len() == 0) return check.fail(error.BrepEmptyChildren, names.face_loop_offsets, face);
                var outer = false;
                for (loops.first..loops.end) |loop| {
                    try check.poll.tick(1);
                    const outer_flag = input.loop_outer[loop];
                    try check.byte(outer_flag, 2, names.loop_outer, loop);
                    if (outer_flag == 1) {
                        if (outer) return check.fail(error.BrepMultipleOuterBounds, names.loop_outer, loop);
                        outer = true;
                    }
                    try loop_check.validate(self, loop);
                }
                if (!outer and encoding == .advanced and input.surface_kinds[surface_row] == @backingInt(SurfaceKind.plane))
                    return check.fail(error.BrepMissingOuterBound, names.face_loop_offsets, face);
            }
            if (loop_check.components != 1) return check.fail(error.BrepDisconnectedShell, names.shell_face_offsets, shell);
        }
        for (self.edges.items, self.directions.items, item.edges.first..item.edges.end) |edge, directions, row| {
            try check.poll.tick(1);
            if (directions == 0) return check.fail(error.BrepUnusedRow, names.edge_vertices, row);
            if (input.shell_closed[edge.shell] == 1 and directions != 3)
                return check.fail(error.BrepUnpairedEdge, names.edge_vertices, row);
        }
        try allUsed(check, vertices, item.vertices, names.vertex_positions);
        try allUsed(check, curves, item.curves, names.curve_kinds);
        try allUsed(check, surfaces, item.surfaces, names.surface_kinds);
    }
};

const LoopCheck = struct {
    check: Check,
    input: Columns,
    item: Item,
    vertices: []u8,
    poly_vertices: []u8,
    poly_curves: []u8,
    connect_points: bool = false,
    shell: u32 = 0,
    face: u32 = 0,
    closed: bool = false,
    components: usize = 0,

    fn connectPoint(self: *LoopCheck, topology: *Topology, point: usize) void {
        if (!self.connect_points) return;
        const owner = &topology.point_owners.items[point];
        if (owner.shell != self.shell) {
            owner.* = .{ .shell = self.shell, .face = self.face };
        } else if (topology.join(owner.face, self.face)) {
            self.components -= 1;
        }
    }

    fn lastPolyLoopPoint(self: LoopCheck, use: usize) c.Vec3 {
        const input = self.input;
        const edge = self.item.edges.first + input.use_edges[use];
        const forward = input.use_orientations[use];
        const curve = self.item.curves.first + input.edge_curves[edge];
        if (polylineInterior(input, curve) == 0)
            return input.vertex_positions[self.item.vertices.first + input.edge_vertices[edge][1 - forward]];

        const data = Geometry.curve(input, curve).data;
        const offset = if (polylineForward(input, edge, forward)) data.len - 6 else 3;
        return data[offset..][0..3].*;
    }

    fn validate(self: *LoopCheck, topology: *Topology, loop: usize) !void {
        const check = self.check;
        const input = self.input;
        const orientation = input.loop_orientations[loop];
        try check.byte(orientation, 2, names.loop_orientations, loop);
        const uses = range(input.loop_edge_offsets, loop);
        const vertex = if (input.loop_vertices.len != 0) input.loop_vertices[loop] else no_vertex;
        if (uses.len() == 0) {
            _ = try Topology.lookup(check, vertex, self.item.vertices, names.loop_vertices, loop);
            Topology.mark(self.vertices, vertex);
            self.connectPoint(topology, vertex);
            return;
        }
        if (vertex != no_vertex) return check.fail(error.InvalidColumns, names.loop_vertices, loop);
        var start: u32 = undefined;
        var end: u32 = undefined;
        var points: u64 = 0;
        for (uses.first..uses.end) |use| {
            try check.poll.tick(1);
            const index = input.use_edges[use];
            const row = try Topology.lookup(check, index, self.item.edges, names.use_edges, use);
            const forward = input.use_orientations[use];
            try check.byte(forward, 2, names.use_orientations, use);
            const endpoints = input.edge_vertices[row];
            const next = endpoints[1 - forward];
            if (use == uses.first) {
                start = next;
            } else if (next != end) return check.fail(error.BrepLoopDiscontinuous, names.use_edges, use);
            end = endpoints[forward];
            self.connectPoint(topology, next);
            const edge = &topology.edges.items[index];
            const directions = &topology.directions.items[index];
            const direction: u8 = if (forward == orientation) 1 else 2;
            if (directions.* == 0) {
                edge.shell = self.shell;
                edge.face = self.face;
            } else {
                if (edge.shell != self.shell) return check.fail(error.BrepSharedShellEdge, names.use_edges, use);
                if (directions.* & direction != 0)
                    return check.fail(error.BrepEdgeOrientation, names.use_orientations, use);
                if (self.closed and topology.join(edge.face, self.face)) self.components -= 1;
            }
            directions.* |= direction;
            if (self.poly_vertices.len != 0) {
                if (!Topology.markNew(self.poly_vertices, next))
                    return check.fail(error.BrepRepeatedPolyLoopVertex, names.use_edges, use);
                const curve = input.edge_curves[row];
                const interior = polylineInterior(input, self.item.curves.first + curve);
                if (interior != 0) {
                    if (!Topology.markNew(self.poly_curves, curve))
                        return check.fail(error.BrepRepeatedPolyLoopPoint, names.use_edges, use);
                    // Each use emits the same group of interior point IDs for this curve row.
                    self.connectPoint(topology, self.item.vertices.len() + curve);
                }
                points += 1 + interior;
            }
        }
        if (start != end) return check.fail(error.BrepLoopDiscontinuous, names.loop_edge_offsets, loop);
        if (self.poly_vertices.len == 0) return;
        if (points < 3) return check.fail(error.BrepTooFewPolyLoopPoints, names.loop_edge_offsets, loop);
        const first_point = input.vertex_positions[self.item.vertices.first + start];
        const last_point = self.lastPolyLoopPoint(uses.end - 1);
        if (std.mem.eql(f64, &first_point, &last_point))
            return check.fail(error.BrepCoincidentPolyLoopEndpoints, names.loop_edge_offsets, loop);
        // Clear the visited bits in time proportional to this loop's uses.
        for (uses.first..uses.end) |use| {
            try check.poll.tick(1);
            const edge = self.item.edges.first + input.use_edges[use];
            Topology.unmark(self.poly_vertices, input.edge_vertices[edge][1 - input.use_orientations[use]]);
            Topology.unmark(self.poly_curves, input.edge_curves[edge]);
        }
    }
};

fn polylineInterior(input: Columns, curve: usize) usize {
    return if (input.curve_kinds[curve] == @backingInt(CurveKind.polyline)) Geometry.curve(input, curve).data.len / 3 - 2 else 0;
}

fn polylineForward(input: Columns, edge: usize, forward: u8) bool {
    return forward == input.edge_same_sense[edge];
}

fn itemEncoding(check: Check, base: edit.Base, input: Columns, item: Item, row: usize) !Encoding {
    const raw = if (input.item_encodings.len != 0) input.item_encodings[row] else @as(u8, @intCast(input.encoding));
    const column = if (input.item_encodings.len != 0) names.item_encodings else "encoding";
    try check.byte(raw, 3, column, row);
    var polyhedral = true;
    for (item.surfaces.first..item.surfaces.end) |i| {
        try check.poll.tick(1);
        const kind = input.surface_kinds[i];
        try Geometry.surface(input, i).validate(check, kind, i, true);
        polyhedral = polyhedral and kind == @backingInt(SurfaceKind.plane);
    }
    for (item.curves.first..item.curves.end) |i| {
        try check.poll.tick(1);
        const kind = input.curve_kinds[i];
        try Geometry.curve(input, i).validate(check, kind, i, false);
        polyhedral = polyhedral and (kind == @backingInt(CurveKind.line) or kind == @backingInt(CurveKind.polyline));
    }
    for (item.vertices.first..item.vertices.end) |i| try check.finite(&input.vertex_positions[i], names.vertex_positions, i);
    for (item.loops.first..item.loops.end) |i| {
        try check.poll.tick(1);
        polyhedral = polyhedral and input.loop_edge_offsets[i] != input.loop_edge_offsets[i + 1];
    }
    const requested: Encoding = @fromBackingInt(@intCast(raw));
    const encoding: Encoding = if (requested != .auto) requested else if (polyhedral) .faceted else .advanced;
    if ((encoding == .faceted and !polyhedral) or (encoding == .advanced and base.schema == .ifc2x3))
        return check.fail(error.BrepEncodingUnavailable, column, row);
    return encoding;
}
const Formatter = meshes.Formatter;
const reference_bytes = 21;

fn listBound(count: u64, width: u64) u64 {
    return 2 +| count *| (width + 1);
}

fn flag(out: *Formatter, value: bool) void {
    out.put(if (value) ".T." else ".F.");
}

const Emitter = struct {
    overlay: *edit.EditOverlay,
    base: edit.Base,
    poll: *c.Poller,
    batch: ?*edit.bulk.Batch = null,
    row: u64 = 0,
    bound: u64 = 0,
    chunk_bytes: usize = storage.bulk_chunk_bytes,
    handle: storage.Handle = undefined,

    fn id(self: Emitter) u64 {
        return if (self.batch) |batch| batch.ids.first + self.row else self.row;
    }

    fn begin(self: *Emitter, name: []const u8, payload: u64) !?Formatter {
        try self.poll.tick(1);
        const bound = meshes.bodyBound(name, 20, payload);
        if (bound > std.math.maxInt(u32) - storage.page_bytes) return error.OutputTooLarge;
        const batch = self.batch orelse {
            self.row += 1;
            self.bound += bound;
            if (self.row > std.math.maxInt(u32)) return error.SlotOverflow;
            return null;
        };
        const index: u32 = @intCast(self.row);
        const type_id = self.base.schema.entityIndex(name).?;
        if (batch.types.items.len == 0 or batch.types.getLast().type_id != type_id)
            try batch.types.append(self.overlay.allocator, .{ .first = index, .type_id = type_id });
        const region = try batch.beginPrivateRecord(&self.overlay.arena, index, @intCast(bound), self.chunk_bytes);
        self.handle = region.handle;
        var out: Formatter = .{ .bytes = region.bytes };
        out.ref(self.id());
        out.byte('=');
        out.put(name);
        out.byte('(');
        return out;
    }

    fn end(self: *Emitter, out: *Formatter) !void {
        out.put(");\n");
        const batch = self.batch.?;
        if (batch.used_bytes + out.len > std.math.maxInt(u32)) return error.OutputTooLarge;
        batch.finishRecord(&self.overlay.arena, @intCast(self.row), self.handle, out.len);
        self.row += 1;
    }

    fn scalar(out: *Formatter, value: f64) !void {
        var bytes: [400]u8 = undefined;
        out.put(try real.encodeMesh(f64, value, &bytes));
    }

    fn xyz(self: *Emitter, name: []const u8, v: c.Vec3) !void {
        if (try self.begin(name, meshes.coordinatesBound(f64))) |record| {
            var out = record;
            out.byte('(');
            for (v, 0..) |value, i| {
                if (i != 0) out.byte(',');
                try scalar(&out, value);
            }
            out.byte(')');
            try self.end(&out);
        }
    }

    fn points(self: *Emitter, data: []const f64) !void {
        var i: usize = 0;
        while (i < data.len) : (i += 3) try self.xyz("IFCCARTESIANPOINT", data[i..][0..3].*);
    }

    fn refs(self: *Emitter, out: *Formatter, first: u64, count: usize) !void {
        out.byte('(');
        for (0..count) |i| {
            try self.poll.tick(1);
            if (i != 0) out.byte(',');
            out.ref(first + i);
        }
        out.byte(')');
    }

    fn numbers(self: *Emitter, out: *Formatter, data: anytype) !void {
        out.byte('(');
        for (data, 0..) |value, i| {
            try self.poll.tick(1);
            if (i != 0) out.byte(',');
            if (@TypeOf(value) == f64) try scalar(out, value) else out.number(value);
        }
        out.byte(')');
    }

    fn refRecord(self: *Emitter, name: []const u8, ref: u64) !void {
        if (try self.begin(name, reference_bytes)) |record| {
            var out = record;
            out.ref(ref);
            try self.end(&out);
        }
    }

    fn refListRecord(self: *Emitter, name: []const u8, first: u64, count: usize) !void {
        if (try self.begin(name, listBound(count, reference_bytes))) |record| {
            var out = record;
            try self.refs(&out, first, count);
            try self.end(&out);
        }
    }

    fn auxiliary(self: *Emitter, g: Geometry, kind: u8, comptime surface: bool) !void {
        if (kind == 4) {
            const count = @as(usize, g.integers[if (surface) 2 else 1]) *
                (if (surface) @as(usize, g.integers[3]) else 1);
            return self.points(g.data[0 .. count * 3]);
        }
        if (!surface and kind == 3) return self.points(g.data);
        const first = self.id();
        const data = g.data;
        try self.xyz("IFCCARTESIANPOINT", data[0..3].*);
        try self.xyz("IFCDIRECTION", if (self.batch != null) try c.unit(data[3..6].*) else undefined);
        if (!surface and kind == 0) {
            if (try self.begin("IFCVECTOR", reference_bytes + 3)) |record| {
                var out = record;
                out.ref(first + 1);
                out.put(",1.");
                try self.end(&out);
            }
            return;
        }
        try self.xyz("IFCDIRECTION", if (self.batch != null) try c.unit(data[6..9].*) else undefined);
        if (try self.begin("IFCAXIS2PLACEMENT3D", 3 * reference_bytes + 2)) |record| {
            var out = record;
            out.ref(first);
            out.byte(',');
            out.ref(first + 1);
            out.byte(',');
            out.ref(first + 2);
            try self.end(&out);
        }
    }

    fn geometry(self: *Emitter, g: Geometry, kind: u8, aux: u64, comptime surface: bool) !u64 {
        if (kind == 4) return self.spline(g, aux, surface);
        if (!surface and kind == 3) {
            const count = g.data.len / 3;
            try self.refListRecord("IFCPOLYLINE", aux, count);
            return count;
        }
        const types = if (surface)
            [4][]const u8{ "IFCPLANE", "IFCCYLINDRICALSURFACE", "IFCSPHERICALSURFACE", "IFCTOROIDALSURFACE" }
        else
            [4][]const u8{ "IFCLINE", "IFCCIRCLE", "IFCELLIPSE", "" };
        if (try self.begin(types[kind], 2 * reference_bytes + 52)) |record| {
            var out = record;
            if (!surface and kind == 0) {
                out.ref(aux);
                out.byte(',');
                out.ref(aux + 2);
            } else {
                out.ref(aux + 3);
                for (g.data[9..]) |radius| {
                    out.byte(',');
                    try scalar(&out, radius);
                }
            }
            try self.end(&out);
        }
        return if (!surface and kind == 0) 3 else 4;
    }

    fn spline(self: *Emitter, g: Geometry, aux: u64, comptime surface: bool) !u64 {
        const i = g.integers;
        const header: usize = if (surface) 7 else 4;
        const nu: usize = i[if (surface) 2 else 1];
        const nv: usize = if (surface) i[3] else 1;
        const ku: usize = i[if (surface) 4 else 2];
        const kv: usize = if (surface) i[5] else 0;
        const flags = i[header - 1];
        const rational = flags & 1 != 0;
        const kind = if (surface)
            (if (rational) "IFCRATIONALBSPLINESURFACEWITHKNOTS" else "IFCBSPLINESURFACEWITHKNOTS")
        else
            (if (rational) "IFCRATIONALBSPLINECURVEWITHKNOTS" else "IFCBSPLINECURVEWITHKNOTS");
        const count = nu * nv;
        const weights = count * 3 + ku + kv;
        const bound = 96 + listBound(count, reference_bytes) + @as(u64, nu) * 3 +
            listBound(ku + kv, 36) + (if (rational) listBound(count, 24) + @as(u64, nu) * 3 else 0);
        if (try self.begin(kind, bound)) |record| {
            var out = record;
            out.number(i[0]);
            out.byte(',');
            if (surface) {
                out.number(i[1]);
                out.put(",(");
                for (0..nu) |u| {
                    if (u != 0) out.byte(',');
                    try self.refs(&out, aux + u * nv, nv);
                }
                out.byte(')');
            } else try self.refs(&out, aux, nu);
            out.put(",.UNSPECIFIED.,");
            flag(&out, flags & 2 != 0);
            if (surface) {
                out.byte(',');
                flag(&out, flags & 4 != 0);
            }
            out.put(",.U.,");
            try self.numbers(&out, i[header..][0..ku]);
            out.byte(',');
            if (surface) {
                try self.numbers(&out, i[header + ku ..]);
                out.byte(',');
            }
            try self.numbers(&out, g.data[count * 3 ..][0..ku]);
            if (surface) {
                out.byte(',');
                try self.numbers(&out, g.data[count * 3 + ku ..][0..kv]);
            }
            out.put(",.UNSPECIFIED.");
            if (rational) {
                out.byte(',');
                if (surface) {
                    out.byte('(');
                    for (0..nu) |u| {
                        if (u != 0) out.byte(',');
                        try self.numbers(&out, g.data[weights + u * nv ..][0..nv]);
                    }
                    out.byte(')');
                } else try self.numbers(&out, g.data[weights..]);
            }
            try self.end(&out);
        }
        return count;
    }
};

const ItemWriter = struct {
    e: *Emitter,
    input: Columns,
    item: Item,
    advanced: bool,
    interior_starts: []u32,
    points: u64 = 0,
    surfaces: u64 = 0,
    vertices: u64 = 0,
    uses: u64 = 0,

    fn geometry(self: *ItemWriter) !void {
        const e = self.e;
        const item = self.item;
        const input = self.input;
        if (self.advanced) {
            var auxiliary = e.id();
            for (item.surfaces.first..item.surfaces.end) |i|
                try e.auxiliary(Geometry.surface(input, i), input.surface_kinds[i], true);
            for (item.curves.first..item.curves.end) |i|
                try e.auxiliary(Geometry.curve(input, i), input.curve_kinds[i], false);
            self.surfaces = e.id();
            for (item.surfaces.first..item.surfaces.end) |i|
                auxiliary += try e.geometry(Geometry.surface(input, i), input.surface_kinds[i], auxiliary, true);
            const curves = e.id();
            for (item.curves.first..item.curves.end) |i|
                auxiliary += try e.geometry(Geometry.curve(input, i), input.curve_kinds[i], auxiliary, false);
            self.points = e.id();
            for (input.vertex_positions[item.vertices.first..item.vertices.end]) |point|
                try e.xyz("IFCCARTESIANPOINT", point);
            self.vertices = e.id();
            for (0..item.vertices.len()) |i| try e.refRecord("IFCVERTEXPOINT", self.points + i);
            const edges = e.id();
            for (item.edges.first..item.edges.end) |i| {
                if (try e.begin("IFCEDGECURVE", 3 * reference_bytes + 6)) |record| {
                    var out = record;
                    out.ref(self.vertices + input.edge_vertices[i][0]);
                    out.byte(',');
                    out.ref(self.vertices + input.edge_vertices[i][1]);
                    out.byte(',');
                    out.ref(curves + input.edge_curves[i]);
                    out.byte(',');
                    flag(&out, input.edge_same_sense[i] == 1);
                    try e.end(&out);
                }
            }
            self.uses = e.id();
            for (item.uses.first..item.uses.end) |i| {
                if (try e.begin("IFCORIENTEDEDGE", reference_bytes + 8)) |record| {
                    var out = record;
                    out.put("*,*,");
                    out.ref(edges + input.use_edges[i]);
                    out.byte(',');
                    flag(&out, input.use_orientations[i] == 1);
                    try e.end(&out);
                }
            }
        } else {
            self.points = e.id();
            for (input.vertex_positions[item.vertices.first..item.vertices.end]) |point|
                try e.xyz("IFCCARTESIANPOINT", point);
            for (item.curves.first..item.curves.end) |i| {
                try e.poll.tick(1);
                if (polylineInterior(input, i) != 0) {
                    if (e.batch != null) self.interior_starts[i - item.curves.first] = @intCast(e.id() - self.points);
                    const data = Geometry.curve(input, i).data;
                    try e.points(data[3 .. data.len - 3]);
                }
            }
        }
    }

    fn loop(self: ItemWriter, row: usize) !void {
        const e = self.e;
        const input = self.input;
        const uses = range(input.loop_edge_offsets, row);
        if (self.advanced) {
            if (uses.len() == 0)
                return e.refRecord("IFCVERTEXLOOP", self.vertices + input.loop_vertices[row]);
            return e.refListRecord("IFCEDGELOOP", self.uses + (uses.first - self.item.uses.first), uses.len());
        }
        var count: u64 = 0;
        for (uses.first..uses.end) |i| {
            try e.poll.tick(1);
            const edge = self.item.edges.first + input.use_edges[i];
            count +|= 1 + polylineInterior(input, self.item.curves.first + input.edge_curves[edge]);
        }
        if (try e.begin("IFCPOLYLOOP", listBound(count, reference_bytes))) |record| {
            var out = record;
            out.byte('(');
            for (uses.first..uses.end) |i| {
                try e.poll.tick(1);
                if (i != uses.first) out.byte(',');
                const edge = self.item.edges.first + input.use_edges[i];
                const forward = input.use_orientations[i];
                out.ref(self.points + input.edge_vertices[edge][1 - forward]);
                const curve = input.edge_curves[edge];
                const n = polylineInterior(input, self.item.curves.first + curve);
                if (n != 0) {
                    const first = self.points + self.interior_starts[curve];
                    const same_sense = polylineForward(input, edge, forward);
                    for (0..n) |j| {
                        try e.poll.tick(1);
                        out.byte(',');
                        out.ref(first + if (same_sense) j else n - 1 - j);
                    }
                }
            }
            out.byte(')');
            try e.end(&out);
        }
    }

    fn topology(self: ItemWriter, solid: bool) !u64 {
        const e = self.e;
        const item = self.item;
        const input = self.input;
        const loops = e.id();
        for (item.loops.first..item.loops.end) |i| try self.loop(i);
        const bounds = e.id();
        for (item.loops.first..item.loops.end) |i| {
            const name = if (input.loop_outer[i] == 1) "IFCFACEOUTERBOUND" else "IFCFACEBOUND";
            if (try e.begin(name, reference_bytes + 4)) |record| {
                var out = record;
                out.ref(loops + (i - item.loops.first));
                out.byte(',');
                flag(&out, input.loop_orientations[i] == 1);
                try e.end(&out);
            }
        }
        const faces = e.id();
        for (item.faces.first..item.faces.end) |i| {
            const face_loops = range(input.face_loop_offsets, i);
            if (try e.begin(if (self.advanced) "IFCADVANCEDFACE" else "IFCFACE", listBound(face_loops.len(), reference_bytes) + (if (self.advanced) @as(u64, reference_bytes + 5) else 0))) |record| {
                var out = record;
                try e.refs(&out, bounds + (face_loops.first - item.loops.first), face_loops.len());
                if (self.advanced) {
                    out.byte(',');
                    out.ref(self.surfaces + input.face_surfaces[i]);
                    out.byte(',');
                    flag(&out, input.face_same_sense[i] == 1);
                }
                try e.end(&out);
            }
        }
        const shells = e.id();
        for (item.shells.first..item.shells.end) |i| {
            const shell_faces = range(input.shell_face_offsets, i);
            try e.refListRecord(if (input.shell_closed[i] == 1) "IFCCLOSEDSHELL" else "IFCOPENSHELL", faces + (shell_faces.first - item.faces.first), shell_faces.len());
        }
        const id = e.id();
        if (!solid) {
            try e.refListRecord("IFCSHELLBASEDSURFACEMODEL", shells, item.shells.len());
        } else if (item.shells.len() == 1) {
            try e.refRecord(if (self.advanced) "IFCADVANCEDBREP" else "IFCFACETEDBREP", shells);
        } else if (try e.begin(if (self.advanced) "IFCADVANCEDBREPWITHVOIDS" else "IFCFACETEDBREPWITHVOIDS", reference_bytes + 1 + listBound(item.shells.len() - 1, reference_bytes))) |record| {
            var out = record;
            out.ref(shells);
            out.byte(',');
            try e.refs(&out, shells + 1, item.shells.len() - 1);
            try e.end(&out);
        }
        return id;
    }
};

fn measure(e: *Emitter, input: Columns, encodings: []Encoding, scratch: std.mem.Allocator) !usize {
    var topology: Topology = .{};
    defer topology.deinit(scratch);
    var max_curves: usize = 0;
    for (encodings, 0..) |*encoding, row| {
        try e.poll.tick(1);
        const check: Check = .{ .overlay = e.overlay, .poll = e.poll, .item = @intCast(row) };
        const item = Item.get(input, row);
        try check.byte(input.item_kinds[row], 2, names.item_kinds, row);
        const solid = input.item_kinds[row] == @backingInt(ItemKind.solid);
        encoding.* = try itemEncoding(check, e.base, input, item, row);
        try topology.validate(scratch, check, input, item, encoding.*, solid);
        if (encoding.* == .faceted) max_curves = @max(max_curves, item.curves.len());
        var writer: ItemWriter = .{ .e = e, .input = input, .item = item, .advanced = encoding.* == .advanced, .interior_starts = &.{} };
        try writer.geometry();
        _ = try writer.topology(solid);
    }
    return max_curves;
}

/// Stage one self-contained batch in the caller's transaction.
pub fn addBreps(o: *edit.EditOverlay, base: edit.Base, input: Columns, ids: []u64, metrics: *c.Metrics, clock: c.Clock) !void {
    if (o.pending == null) return error.NoTransaction;
    errdefer o.abort();
    if (!base.schemaBound()) return error.AuthoringRequiresSchema;
    metrics.* = .{};
    const checks = c.now(clock);
    var poll: c.Poller = .of(o);
    try poll.check();
    const check: Check = .{ .overlay = o, .poll = &poll };
    try check.shape(input, ids.len);
    const scratch = memory.exactAllocator(o.allocator);
    const encodings = try scratch.alloc(Encoding, ids.len);
    defer scratch.free(encodings);
    var sizing: Emitter = .{ .overlay = o, .base = base, .poll = &poll };
    const max_curves = try measure(&sizing, input, encodings, scratch);
    try poll.check();
    metrics.checks_ms = c.now(clock) - checks;
    metrics.upper_bound = sizing.bound;
    if (sizing.row * @sizeOf(u32) > std.math.maxInt(usize)) return error.SlotOverflow;
    if (memory.is_wasm) memory.setBulkBound(@min(sizing.bound, storage.bulk_chunk_bytes) + sizing.row * @sizeOf(u32));
    defer if (memory.is_wasm) {
        memory.setBulkBound(0);
    };
    const setup = c.now(clock);
    const interior = try scratch.alloc(u32, max_curves);
    defer scratch.free(interior);
    const batch = try o.beginPrivateBulk(base, @intCast(sizing.row));
    var encoder: Emitter = .{
        .overlay = o,
        .base = base,
        .poll = &poll,
        .batch = batch,
        .chunk_bytes = @intCast(@min(storage.bulk_chunk_bytes, sizing.bound)),
    };
    const start = c.now(clock);
    metrics.bookkeeping_ms = start - setup;
    for (encodings, ids, 0..) |encoding, *id, row| {
        try poll.tick(1);
        var writer: ItemWriter = .{
            .e = &encoder,
            .input = input,
            .item = Item.get(input, row),
            .advanced = encoding == .advanced,
            .interior_starts = interior,
        };
        try writer.geometry();
        id.* = try writer.topology(input.item_kinds[row] == @backingInt(ItemKind.solid));
    }
    try poll.check();
    metrics.assembly_ms = c.now(clock) - start;
    metrics.body_bytes = batch.used_bytes;
    std.debug.assert(encoder.row == sizing.row and metrics.body_bytes <= metrics.upper_bound);
}
