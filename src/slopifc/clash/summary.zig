//! Build report groups by sorting compact endpoint indices. This avoids a
//! hash table of metadata structures per grouping and keeps ties deterministic.
const std = @import("std");
const r = @import("report.zig");
const Counts = struct {
    hard: u32 = 0,
    clearance: u32 = 0,
    total: u32 = 0,
    fn add(c: *Counts, kind: r.Kind) void {
        if (kind == .hard) c.hard += 1 else c.clearance += 1;
        c.total += 1;
    }
};
const Storey = struct { storey_name: []const u8, storey_guid: []const u8, elevation_m: ?f64, hard: u32, clearance: u32, total: u32 };
const Discipline = struct { pair: []const u8, hard: u32, clearance: u32, total: u32 };
const Element = struct { model_id: u32, express_id: u64, guid: []const u8, ifc_class: []const u8, name: []const u8, storey: []const u8, clash_count: u32, max_penetration_m: f64 };
pub const ModelDigest = struct {
    model_id: u32,
    digest: []const u8,
    pub fn less(_: void, a: ModelDigest, b: ModelDigest) bool {
        return a.model_id < b.model_id;
    }
};
pub const Summary = struct { version: u32 = 1, hard: u32, clearance: u32, excluded_pairs: u64 = 0, partial: bool, peak_bytes: u64, ingest_ns: u64 = 0, detect_ns: u64 = 0, model_digests: []const ModelDigest = &.{}, by_storey: []Storey, by_discipline: []Discipline, by_element: []Element };
const Mode = enum { storey, element };
const Order = struct {
    rows: []const r.Finding,
    mode: Mode,
    fn element(o: Order, i: u32) *const r.Element {
        const row = &o.rows[i / 2];
        return if (i % 2 == 0) &row.a else &row.b;
    }
    noinline fn compare(o: Order, i: u32, j: u32) std.math.Order {
        const a = o.element(i);
        const b = o.element(j);
        if (o.mode == .storey) {
            const x = if (a.storey_guid.len != 0) a.storey_guid else a.storey;
            const y = if (b.storey_guid.len != 0) b.storey_guid else b.storey;
            return std.mem.order(u8, x, y);
        }
        if (a.model_id != b.model_id) return std.math.order(a.model_id, b.model_id);
        return std.math.order(a.express_id, b.express_id);
    }
    noinline fn less(o: Order, i: u32, j: u32) bool {
        return switch (o.compare(i, j)) {
            .lt => true,
            .gt => false,
            .eq => i < j,
        };
    }
};
const names = [_][]const u8{ "ARC", "GEN", "MEP", "STR" };
fn disciplineId(cls: []const u8) usize {
    const label = r.discipline(cls);
    for (names, 0..) |name, i| if (std.mem.eql(u8, label, name)) return i;
    unreachable;
}
noinline fn hot(_: void, a: Element, b: Element) bool {
    if (a.clash_count != b.clash_count) return a.clash_count > b.clash_count;
    if (a.model_id != b.model_id) return a.model_id < b.model_id;
    return a.express_id < b.express_id;
}
pub fn build(a: std.mem.Allocator, rows: []const r.Finding, partial: bool, peak: u64) !Summary {
    @branchHint(.cold);
    const ids = try a.alloc(u32, rows.len * 2);
    var matrix: [16]Counts = @splat(.{});
    var total = Counts{};
    for (rows, 0..) |*row, i| {
        total.add(row.kind);
        const x = disciplineId(row.a.ifc_class);
        const y = disciplineId(row.b.ifc_class);
        matrix[@min(x, y) * 4 + @max(x, y)].add(row.kind);
        ids[i * 2] = @intCast(i * 2);
        ids[i * 2 + 1] = @intCast(i * 2 + 1);
    }
    var disciplines: std.ArrayList(Discipline) = .empty;
    for (matrix, 0..) |c, i| {
        if (c.total == 0) continue;
        const pair = try std.fmt.allocPrint(a, "{s} × {s}", .{ names[i / 4], names[i % 4] });
        try disciplines.append(a, .{ .pair = pair, .hard = c.hard, .clearance = c.clearance, .total = c.total });
    }
    var storeys: std.ArrayList(Storey) = .empty;
    var elements: std.ArrayList(Element) = .empty;
    for ([_]Mode{ .storey, .element }) |mode| {
        const order = Order{ .rows = rows, .mode = mode };
        @import("../edit/compare/stable_sort.zig").sort(u32, ids, order, Order.less);
        var start: usize = 0;
        while (start < ids.len) {
            var end = start;
            var counts = Counts{};
            var depth: f64 = 0;
            while (end < ids.len and order.compare(ids[start], ids[end]) == .eq) : (end += 1) {
                const row_id = ids[end] / 2;
                if (end > start and row_id == ids[end - 1] / 2) continue;
                counts.add(rows[row_id].kind);
                depth = @max(depth, rows[row_id].penetration_depth_m);
            }
            const e = order.element(ids[start]);
            switch (mode) {
                .storey => try storeys.append(a, .{ .storey_name = e.storey, .storey_guid = e.storey_guid, .elevation_m = e.elevation_m, .hard = counts.hard, .clearance = counts.clearance, .total = counts.total }),
                .element => try elements.append(a, .{ .model_id = e.model_id, .express_id = e.express_id, .name = e.name, .guid = e.guid, .ifc_class = e.ifc_class, .storey = e.storey, .clash_count = counts.total, .max_penetration_m = depth }),
            }
            start = end;
        }
    }
    std.sort.heap(Element, elements.items, {}, hot);
    return .{ .hard = total.hard, .clearance = total.clearance, .partial = partial, .peak_bytes = peak, .by_discipline = disciplines.items, .by_storey = storeys.items, .by_element = elements.items };
}
