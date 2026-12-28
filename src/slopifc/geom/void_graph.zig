//! Product relationships for additive and subtractive geometry features.

const std = @import("std");

const entity_mod = @import("../parser/entity_instance.zig");
const ifc_file_mod = @import("../parser/ifc_file.zig");

const EntityInstance = entity_mod.EntityInstance;
const IfcFile = ifc_file_mod.IfcFile;

/// Projections belong to their host, but unlike openings they are never
/// inherited by its decomposed parts or disabled by the opening options.
pub const Projections = struct {
    hosts: std.AutoHashMapUnmanaged(u64, std.ArrayList(EntityInstance)) = .empty,
    /// The owning host determines whether a projection's Body was selected.
    features: std.AutoHashMapUnmanaged(u64, u64) = .empty,

    pub fn init(file: *const IfcFile, a: std.mem.Allocator) !Projections {
        var result: Projections = .{};
        errdefer result.deinit(a);
        var relations = file.byType("IFCRELPROJECTSELEMENT");
        while (relations.next()) |rel| {
            const host = file.refAt(rel, 4) orelse continue;
            const feature = file.refAt(rel, 5) orelse continue;
            if (!feature.isType("IFCPROJECTIONELEMENT") or host.isType("IFCPROJECTIONELEMENT")) continue;
            const owner = try result.features.getOrPut(a, feature.id);
            if (owner.found_existing) continue;
            owner.value_ptr.* = host.id;
            const slot = try result.hosts.getOrPut(a, host.id);
            if (!slot.found_existing) slot.value_ptr.* = .empty;
            try slot.value_ptr.append(a, feature);
        }
        return result;
    }

    pub fn deinit(self: *Projections, a: std.mem.Allocator) void {
        var it = self.hosts.valueIterator();
        while (it.next()) |list| list.deinit(a);
        self.hosts.deinit(a);
        self.features.deinit(a);
    }
};

/// Only hosts with openings are indexed. Share ancestor lists, so a large
/// assembly does not duplicate every opening for every part.
const Host = struct {
    direct: std.ArrayListUnmanaged(EntityInstance) = .empty,
    ancestor: ?u64 = null,
    /// Only in the private index of a product while it is prepared.
    progress: ?*Progress = null,
};

/// What the openings of a product did to it so far.
pub const Progress = struct {
    /// The same root constraints apply in preflight, sweep and CSG paths.
    selector: @import("representation.zig").Selector = .{},
    /// For each direct opening, whether it reaches an item of the product or
    /// was reported for one. One that never does misses the whole product.
    met: []bool = &.{},
    /// Whether an opening changed the current item.
    cut: bool = false,
    /// How far storage moved the corners of the current item, if it was cut by
    /// something that is bound to follow its source faces.
    faceted: ?@import("faceted_error.zig").Bound = null,
};
pub const OpeningsIndex = std.AutoHashMapUnmanaged(u64, Host);

/// Keep the direct scan inlined in immutable preparation even when shared
/// with live windows and analytic queries (WASM fuel read guard).
pub inline fn buildOpeningsIndex(
    file: *const IfcFile,
    alloc: std.mem.Allocator,
) !OpeningsIndex {
    var idx: OpeningsIndex = .empty;
    errdefer deinitOpeningsIndex(&idx, alloc);

    var relationships = file.byType("IFCRELVOIDSELEMENT");
    while (relationships.next()) |inst| {
        const host_id = inst.refIdAt(4) orelse continue; // RelatingBuildingElement
        // Keep an unresolved dependency visible to the host's reported walk.
        // Legacy mappers still skip this non-geometric placeholder.
        const opening = file.refAt(inst, 5) orelse EntityInstance{
            .id = inst.refIdAt(5) orelse 0,
            .type_name = "",
            .args = &.{},
            .source = "",
        };
        const entry = try idx.getOrPut(alloc, host_id);
        if (!entry.found_existing) entry.value_ptr.* = .{};
        try entry.value_ptr.direct.append(alloc, opening);
    }
    try inheritOpenings(file, alloc, &idx);
    return idx;
}

/// IfcRelAggregates is a decomposition tree. Walk upwards iteratively,
/// resolving each edge once, even when inner relations precede outer ones.
/// A conflicting parent or a cycle cannot establish inheritance.
fn inheritOpenings(file: *const IfcFile, alloc: std.mem.Allocator, idx: *OpeningsIndex) !void {
    if (idx.count() == 0) return;
    const Edge = struct {
        parent: ?u64,
        state: enum { unseen, active, done } = .unseen,
    };
    var parents: std.AutoHashMapUnmanaged(u64, Edge) = .empty;
    defer parents.deinit(alloc);
    var aggregates = file.byType("IFCRELAGGREGATES");
    while (aggregates.next()) |rel| {
        const parent = file.refAt(rel, 4) orelse continue;
        for (rel.listAt(5) orelse continue) |member| {
            const child = member.value.asRef() orelse continue;
            const edge = try parents.getOrPut(alloc, child);
            if (!edge.found_existing) {
                edge.value_ptr.* = .{ .parent = parent.id };
            } else if (edge.value_ptr.parent != parent.id) edge.value_ptr.parent = null;
        }
    }

    var path: std.ArrayListUnmanaged(u64) = .empty;
    defer path.deinit(alloc);
    var ids = parents.keyIterator();
    while (ids.next()) |id| {
        var current = id.*;
        while (parents.getPtr(current)) |edge| {
            if (edge.state == .done) break;
            if (edge.state == .active) {
                // Ignore only the cycle itself. A valid branch leading to
                // it can still inherit a directly declared opening.
                while (path.pop()) |part| {
                    parents.getPtr(part).?.state = .done;
                    if (part == current) break;
                }
                break;
            }
            const parent = edge.parent orelse break;
            edge.state = .active;
            try path.append(alloc, current);
            current = parent;
        }
        var ancestor: ?u64 = if (idx.get(current)) |host|
            if (host.direct.items.len != 0) current else host.ancestor
        else
            null;
        while (path.pop()) |part| {
            parents.getPtr(part).?.state = .done;
            if (ancestor != null) {
                const entry = try idx.getOrPut(alloc, part);
                if (!entry.found_existing) entry.value_ptr.* = .{};
                entry.value_ptr.ancestor = ancestor;
            }
            if (idx.get(part)) |host| {
                if (host.direct.items.len != 0) ancestor = part;
            }
        }
    }
}

pub fn firstOpeningId(idx: *const OpeningsIndex, host_id: u64) u64 {
    const host = idx.get(host_id) orelse return 0;
    if (host.direct.items.len != 0) return host.direct.items[0].id;
    return idx.get(host.ancestor.?).?.direct.items[0].id;
}

pub fn deinitOpeningsIndex(idx: *OpeningsIndex, alloc: std.mem.Allocator) void {
    var it = idx.valueIterator();
    while (it.next()) |host| host.direct.deinit(alloc);
    idx.deinit(alloc);
}

pub fn progressOf(idx: *const OpeningsIndex, host_id: u64) ?*Progress {
    return (idx.get(host_id) orelse return null).progress;
}

pub fn hostHasOpeningsIndexed(idx: *const OpeningsIndex, host_id: u64) bool {
    return idx.contains(host_id);
}

/// Append direct openings before inherited ones and return the length of
/// the direct prefix. A disjoint opening is legal on an aggregate sibling.
pub fn openingsForHostIndexed(
    alloc: std.mem.Allocator,
    idx: *const OpeningsIndex,
    host_id: u64,
    out: *std.ArrayListUnmanaged(EntityInstance),
) !usize {
    var host = idx.get(host_id) orelse return 0;
    var direct = host.direct.items.len != 0;
    if (!direct) host = idx.get(host.ancestor.?).?;
    if (host.ancestor == null) {
        try out.appendSlice(alloc, host.direct.items);
        return if (direct) host.direct.items.len else 0;
    }
    // Keep the part's own cuts first. Do not cut the same opening twice
    // when an exporter attaches it both to a part and to the assembly.
    var seen: std.AutoHashMapUnmanaged(u64, void) = .empty;
    defer seen.deinit(alloc);
    var direct_count: usize = 0;
    while (true) {
        for (host.direct.items) |opening| {
            if (!(try seen.getOrPut(alloc, opening.id)).found_existing) try out.append(alloc, opening);
        }
        if (direct) direct_count = seen.count();
        direct = false;
        host = idx.get(host.ancestor orelse break).?;
    }
    return direct_count;
}

const parser = @import("../parser/parser.zig");

test "aggregate parts combine direct and inherited openings once and tolerate cycles" {
    const a = std.testing.allocator;
    const source = @import("../testing/step_fixture.zig").document("IFC4", &.{
        "#1=IFCWALL('w',$,$,$,$,$,$,$,$);",
        "#2=IFCBUILDINGELEMENTPART('p',$,$,$,$,$,$,$,$);",
        "#3=IFCBUILDINGELEMENTPART('q',$,$,$,$,$,$,$,$);",
        "#4=IFCBUILDINGELEMENTPART('r',$,$,$,$,$,$,$,$);",
        "#5=IFCOPENINGELEMENT('o',$,$,$,$,$,$,$,$);",
        "#6=IFCOPENINGELEMENT('d',$,$,$,$,$,$,$,$);",
        "#7=IFCRELAGGREGATES('a',$,$,$,#2,(#3));",
        "#8=IFCRELAGGREGATES('b',$,$,$,#1,(#2));",
        "#9=IFCRELAGGREGATES('cycle',$,$,$,#4,(#4));",
        "#10=IFCRELVOIDSELEMENT('v1',$,$,$,#1,#5);",
        "#11=IFCRELVOIDSELEMENT('v2',$,$,$,#3,#6);",
        "#12=IFCRELVOIDSELEMENT('v3',$,$,$,#3,#5);",
        "#13=IFCRELVOIDSELEMENT('v4',$,$,$,#4,#6);",
        "#14=IFCBUILDINGELEMENTPART('s',$,$,$,$,$,$,$,$);",
        "#15=IFCRELAGGREGATES('branch',$,$,$,#4,(#14));",
        "#16=IFCBUILDINGELEMENTPART('t',$,$,$,$,$,$,$,$);",
        "#17=IFCRELAGGREGATES('conflict1',$,$,$,#1,(#16));",
        "#18=IFCRELAGGREGATES('conflict2',$,$,$,#4,(#16));",
    });
    var file = try parser.parseBytes(a, source, "aggregate.ifc");
    defer file.deinit();
    var idx = try buildOpeningsIndex(&file, a);
    defer deinitOpeningsIndex(&idx, a);
    try std.testing.expectEqual(5, firstOpeningId(&idx, 2));
    var result: std.ArrayListUnmanaged(EntityInstance) = .empty;
    defer result.deinit(a);
    try std.testing.expectEqual(2, try openingsForHostIndexed(a, &idx, 3, &result));
    try std.testing.expectEqual(2, result.items.len);
    try std.testing.expectEqual(6, result.items[0].id);
    try std.testing.expectEqual(5, result.items[1].id);
    try std.testing.expect(idx.get(4).?.ancestor == null);
    try std.testing.expectEqual(6, firstOpeningId(&idx, 14));
    try std.testing.expect(!idx.contains(16));
}
