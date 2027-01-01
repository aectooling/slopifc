//! Which precision, and which representation, stands behind an item of a
//! product. An item is held by representations that the product names or that
//! mapped items lead to. It owes the finest precision of all contexts on the
//! way to it.
//!
//! The whole graph of a product is read once and then answers for each item, so
//! a product with many items costs time in proportion to their number.
const std = @import("std");
const parser = @import("../parser/parser.zig");
const mapping_mod = @import("mapping.zig");

const IfcFile = parser.IfcFile;
const EntityInstance = @import("../parser/entity_instance.zig").EntityInstance;

/// Representations on one path. Malformed graphs must not exhaust the stack.
const max_depth = 17;

/// A product with fewer items is read again when it is asked for again.
const min_kept_items = 64;

pub const Item = struct {
    /// A representation that lists the item, and the product's own
    /// representation that leads to it. Unique if `paths` is 1.
    representation_id: u64 = 0,
    root_representation_id: u64 = 0,
    /// Ways to reach the item. 2 stands for any larger number.
    paths: u8 = 0,
    precision: ?f64 = null,
    /// A context on the way has no precision.
    absent: bool = false,
    /// A context on the way is broken, or only some of them have a precision.
    invalid: bool = false,

    fn merge(self: *Item, from: Item) void {
        self.root_representation_id = from.root_representation_id;
        self.paths = @min(2, self.paths + from.paths);
        if (from.precision) |value| self.precision = @min(self.precision orelse value, value);
        self.absent = self.absent or from.absent;
        self.invalid = self.invalid or from.invalid or (self.absent and self.precision != null);
    }
};

const Representation = struct {
    /// Representations on the longest path from here on, 0 while it is read.
    height: u8 = 0,
    first_link: usize = 0,
    end_link: usize = 0,
    reached: Item = .{},
};

const Link = struct {
    kind: enum { item, representation, none },
    /// Entity ID, or the index of a representation once it was read.
    to: u64,
};

const Graph = struct {
    built: bool = false,
    /// Something in it cannot be read, or a representation contains itself.
    malformed: bool = false,
    too_deep: bool = false,
    items: std.AutoArrayHashMapUnmanaged(u64, Item) = .empty,

    fn clear(self: *Graph) void {
        self.items.clearRetainingCapacity();
        self.* = .{ .items = self.items };
    }
};

const Selector = @import("representation.zig").Selector;

const Key = struct { product_id: u64, analytical: bool };

const Product = struct {
    key: ?Key = null,
    /// The representations a product is drawn from, and all of them.
    preferred: Graph = .{},
    all: Graph = .{},
    has_mapped_items: ?bool = null,

    fn deinit(self: *Product, allocator: std.mem.Allocator) void {
        self.preferred.items.deinit(allocator);
        self.all.items.deinit(allocator);
    }
};

threadlocal var active: ?*Scope = null;

const CachedContext = union(enum) {
    absent,
    invalid,
    valid: f64,
};

/// Keeps what was read about products for later questions of this thread. The
/// file must not change meanwhile. Without a scope every question reads the
/// product again.
pub const Scope = struct {
    allocator: std.mem.Allocator,
    file: *const IfcFile,
    selector: Selector = .{},
    previous: ?*Scope = null,
    last: Product = .{},
    /// Products that share mapped items take turns.
    kept: std.AutoHashMapUnmanaged(Key, Product) = .empty,
    /// Per-context cached precision so repeated representations sharing a
    /// geometric context avoid re-validating its WCS placement every call.
    context_precisions: std.AutoHashMapUnmanaged(u64, CachedContext) = .empty,
    mapped_type_ready: bool = false,
    mapped_type: ?u16 = null,
    representations: std.AutoArrayHashMapUnmanaged(u64, Representation) = .empty,
    links: std.ArrayList(Link) = .empty,
    /// Each representation after those it leads to.
    order: std.ArrayList(u32) = .empty,

    pub fn enter(self: *Scope) void {
        self.previous = active;
        active = self;
    }

    pub fn leave(self: *Scope) void {
        active = self.previous;
        self.deinit();
    }

    fn deinit(self: *Scope) void {
        self.last.deinit(self.allocator);
        var kept = self.kept.valueIterator();
        while (kept.next()) |product| product.deinit(self.allocator);
        self.kept.deinit(self.allocator);
        self.context_precisions.deinit(self.allocator);
        self.representations.deinit(self.allocator);
        self.links.deinit(self.allocator);
        self.order.deinit(self.allocator);
    }

    fn mappedTypeId(self: *Scope) ?u16 {
        if (!self.mapped_type_ready) {
            self.mapped_type = self.file.types.findId("IFCMAPPEDITEM");
            self.mapped_type_ready = true;
        }
        return self.mapped_type;
    }

    fn contextPrecisionCached(self: *Scope, representation: EntityInstance) error{OutOfMemory}!CachedContext {
        const context = representation.valueAt(0) orelse return .invalid;
        if (context == .omitted) return .absent;
        const context_id = representation.refIdAt(0) orelse return .invalid;
        if (self.context_precisions.get(context_id)) |cached| return cached;
        const computed: CachedContext = if (contextPrecision(self.file, representation)) |precision|
            if (precision) |value| .{ .valid = value } else .absent
        else |_|
            .invalid;
        try self.context_precisions.put(self.allocator, context_id, computed);
        return computed;
    }

    fn contextItem(result: CachedContext) Item {
        return switch (result) {
            .valid => |value| .{ .precision = value },
            .absent => .{ .absent = true },
            .invalid => .{ .invalid = true },
        };
    }

    /// Fast path for the common case of a product with a single matching
    /// preferred `IfcShapeRepresentation` holding one leaf item either directly
    /// or via one `IfcMappedItem` -> `IfcRepresentationMap` hop.
    /// The first lookup of an unseen context may allocate when caching its
    /// precision in `context_precisions`; subsequent lookups reuse the cache
    /// without allocating. Any malformed, cyclic, multi-root, or multi-item
    /// graph returns null and falls through to the general `graphOf` traversal.
    fn findSimple(self: *Scope, product: EntityInstance, item_id: u64, analytical: bool) error{OutOfMemory}!?Item {
        const file = self.file;
        const shape = file.refAt(product, 6) orelse return null;
        const roots = shape.listAt(2) orelse return null;
        if (roots.len == 0 or roots.len > 4) return null;
        const name = if (analytical and hasFootPrint(file, roots)) "FootPrint" else "Body";
        var matched: ?EntityInstance = null;
        for (roots) |arg| {
            const root_id = arg.value.asRef() orelse return null;
            const root = file.byId(root_id) orelse return null;
            if (!self.selector.matches(file, root, name)) continue;
            if (matched != null) return null;
            matched = root;
        }
        const root = matched orelse return null;
        if (!root.isType("IFCSHAPEREPRESENTATION")) return null;
        const items = root.listAt(3) orelse return null;
        if (items.len != 1) return null;
        const first_id = items[0].value.asRef() orelse return null;
        const mapped_type = self.mappedTypeId();
        const first_row = file.rowById(first_id);
        const is_mapped = first_row != null and mapped_type != null and file.type_ids.items[first_row.?] == mapped_type.?;
        if (!is_mapped) {
            if (first_id != item_id) return null;
            if (first_row == null and file.byId(first_id) == null) return null;
            var root_reached = contextItem(try self.contextPrecisionCached(root));
            root_reached.merge(.{ .root_representation_id = root.id, .paths = 1 });
            var out: Item = .{};
            out.merge(root_reached);
            out.representation_id = root.id;
            return out;
        }
        const map = file.refAt(file.instanceAt(first_row.?), 0) orelse return null;
        if (!map.isType("IFCREPRESENTATIONMAP")) return null;
        const target = file.refAt(map, 1) orelse return null;
        if (!target.isType("IFCSHAPEREPRESENTATION") or target.id == root.id) return null;
        const target_items = target.listAt(3) orelse return null;
        if (target_items.len != 1) return null;
        const leaf_id = target_items[0].value.asRef() orelse return null;
        if (leaf_id != item_id) return null;
        const leaf_row = file.rowById(leaf_id);
        if (leaf_row) |row| {
            if (mapped_type != null and file.type_ids.items[row] == mapped_type.?) return null;
        } else if (file.byId(leaf_id) == null) return null;
        var root_reached = contextItem(try self.contextPrecisionCached(root));
        root_reached.merge(.{ .root_representation_id = root.id, .paths = 1 });
        var target_reached = contextItem(try self.contextPrecisionCached(target));
        target_reached.merge(root_reached);
        var out: Item = .{};
        out.merge(target_reached);
        out.representation_id = target.id;
        return out;
    }

    fn productOf(self: *Scope, key: Key) error{OutOfMemory}!*Product {
        if (self.last.key) |last| {
            if (std.meta.eql(last, key)) return &self.last;
            if (self.kept.getPtr(key)) |product| return product;
            if (self.last.preferred.items.count() + self.last.all.items.count() >= min_kept_items) {
                try self.kept.put(self.allocator, last, self.last);
                self.last = .{};
            }
        }
        self.last.preferred.clear();
        self.last.all.clear();
        self.last.has_mapped_items = null;
        self.last.key = key;
        return &self.last;
    }

    fn graphOf(self: *Scope, product: EntityInstance, analytical: bool, preferred: bool) error{OutOfMemory}!*const Graph {
        const known = try self.productOf(.{ .product_id = product.id, .analytical = analytical });
        const graph = if (preferred) &known.preferred else &known.all;
        if (graph.built) return graph;
        graph.clear();
        self.build(graph, product, analytical, preferred) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.TooDeep => graph.too_deep = true,
        };
        graph.built = true;
        return graph;
    }

    fn build(self: *Scope, graph: *Graph, product: EntityInstance, analytical: bool, preferred: bool) error{ OutOfMemory, TooDeep }!void {
        self.representations.clearRetainingCapacity();
        self.links.clearRetainingCapacity();
        self.order.clearRetainingCapacity();
        const file = self.file;
        const shape = file.refAt(product, 6) orelse {
            graph.malformed = true;
            return;
        };
        const roots = shape.listAt(2) orelse {
            graph.malformed = true;
            return;
        };
        const name = if (analytical and hasFootPrint(file, roots)) "FootPrint" else "Body";
        for (roots) |arg| {
            const root = file.byId(arg.value.asRef() orelse {
                graph.malformed = true;
                continue;
            }) orelse {
                graph.malformed = true;
                continue;
            };
            if (preferred and !self.selector.matches(file, root, name)) continue;
            if (!preferred and !self.selector.isDefault()) continue;
            const index = try self.read(graph, root, 0) orelse continue;
            self.representations.values()[index].reached.merge(.{ .root_representation_id = root.id, .paths = 1 });
        }
        // Backwards, each representation comes before those it leads to, so all
        // that reaches it is known.
        var left = self.order.items.len;
        while (left != 0) {
            left -= 1;
            const index = self.order.items[left];
            const representation = self.representations.values()[index];
            for (self.links.items[representation.first_link..representation.end_link]) |link| switch (link.kind) {
                .item => {
                    const entry = try graph.items.getOrPutValue(self.allocator, link.to, .{});
                    entry.value_ptr.merge(representation.reached);
                    entry.value_ptr.representation_id = self.representations.keys()[index];
                },
                .representation => self.representations.values()[@intCast(link.to)].reached.merge(representation.reached),
                .none => {},
            };
        }
    }

    /// Index of the representation, or null for one that cannot be used.
    fn read(self: *Scope, graph: *Graph, representation: EntityInstance, depth: u8) error{ OutOfMemory, TooDeep }!?u32 {
        if (depth >= max_depth) return error.TooDeep;
        const file = self.file;
        if (!representation.isType("IFCSHAPEREPRESENTATION")) {
            graph.malformed = true;
            return null;
        }
        const entry = try self.representations.getOrPut(self.allocator, representation.id);
        const index: u32 = @intCast(entry.index);
        if (entry.found_existing) {
            if (entry.value_ptr.height == 0) {
                graph.malformed = true;
                return null;
            }
            return if (depth + entry.value_ptr.height > max_depth) error.TooDeep else index;
        }
        entry.value_ptr.* = .{ .first_link = self.links.items.len };
        entry.value_ptr.reached = contextItem(try self.contextPrecisionCached(representation));

        const items = representation.listAt(3) orelse missing: {
            graph.malformed = true;
            break :missing &.{};
        };
        const mapped_type = self.mappedTypeId();
        try self.links.ensureUnusedCapacity(self.allocator, items.len);
        for (items) |arg| {
            const link: ?Link = link: {
                const id = arg.value.asRef() orelse break :link null;
                const row = file.rowById(id) orelse {
                    // Topology such as IFCTRIANGULATEDFACESET has no row.
                    break :link if (file.byId(id) != null) .{ .kind = .item, .to = id } else null;
                };
                if (mapped_type == null or file.type_ids.items[row] != mapped_type.?) break :link .{ .kind = .item, .to = id };
                const map = file.refAt(file.instanceAt(row), 0) orelse break :link null;
                if (!map.isType("IFCREPRESENTATIONMAP")) break :link null;
                const mapped = file.refAt(map, 1) orelse break :link null;
                break :link .{ .kind = .representation, .to = mapped.id };
            };
            if (link) |found| self.links.appendAssumeCapacity(found) else graph.malformed = true;
        }
        const first = self.representations.values()[index].first_link;
        const end = self.links.items.len;
        var height: u8 = 0;
        for (first..end) |i| {
            const link = self.links.items[i];
            if (link.kind != .representation) continue;
            const child = try self.read(graph, file.byId(link.to).?, depth + 1);
            self.links.items[i] = if (child) |to| .{ .kind = .representation, .to = to } else .{ .kind = .none, .to = 0 };
            if (child) |to| height = @max(height, self.representations.values()[to].height);
        }
        const read_representation = &self.representations.values()[index];
        read_representation.end_link = end;
        read_representation.height = height + 1;
        try self.order.append(self.allocator, index);
        return index;
    }
};

fn hasFootPrint(file: *const IfcFile, representations: anytype) bool {
    for (representations) |arg| {
        const representation = file.byId(arg.value.asRef() orelse continue) orelse continue;
        if (std.ascii.eqlIgnoreCase(representation.stringAt(1) orelse continue, "FootPrint")) return true;
    }
    return false;
}

fn contextPrecision(file: *const IfcFile, representation: EntityInstance) error{InvalidContext}!?f64 {
    const context = representation.valueAt(0) orelse return error.InvalidContext;
    if (context == .omitted) return null;
    var current = file.refAt(representation, 0) orelse return error.InvalidContext;
    var seen: [max_depth]u64 = undefined;
    for (0..seen.len) |depth| {
        for (seen[0..depth]) |id| if (id == current.id) return error.InvalidContext;
        seen[depth] = current.id;
        if (current.isType("IFCGEOMETRICREPRESENTATIONCONTEXT")) {
            // This exception needs a real coordinate context, not just an
            // arbitrary record carrying a positive precision. Reuse the strict
            // placement reader; leave general schema validation to its owner.
            const dimension = current.valueAt(2) orelse return error.InvalidContext;
            if (dimension != .integer or (dimension.integer != 2 and dimension.integer != 3)) return error.InvalidContext;
            const wcs = file.refAt(current, 4) orelse return error.InvalidContext;
            if (if (dimension.integer == 2) !wcs.isType("IFCAXIS2PLACEMENT2D") else !wcs.isType("IFCAXIS2PLACEMENT3D")) return error.InvalidContext;
            _ = mapping_mod.strictAxisPlacementTransform(file, wcs.id) orelse return error.InvalidContext;
            const value = current.valueAt(3) orelse return error.InvalidContext;
            if (value == .omitted) return null;
            const precision = value.asReal() orelse return error.InvalidContext;
            return if (std.math.isFinite(precision) and precision > 0) precision else error.InvalidContext;
        }
        if (!current.isType("IFCGEOMETRICREPRESENTATIONSUBCONTEXT")) return error.InvalidContext;
        // Precision is derived from ParentContext in a subcontext.
        for ([_]usize{ 2, 3, 4, 5 }) |index| if ((current.valueAt(index) orelse return error.InvalidContext) != .derived) return error.InvalidContext;
        _ = (current.valueAt(8) orelse return error.InvalidContext).asEnum() orelse return error.InvalidContext;
        current = file.refAt(current, 6) orelse return error.InvalidContext;
        // IFC ParentNoSub: a subcontext's parent must not itself be one.
        if (!current.isType("IFCGEOMETRICREPRESENTATIONCONTEXT")) return error.InvalidContext;
    }
    return error.InvalidContext;
}

/// Which faults of the graph count: all of them, or only a depth that keeps it
/// from being read.
pub const Reading = enum { strict, lenient };

/// The item in the representations that the product walker prefers, or else in
/// any. Null for an item that is not there.
pub fn find(allocator: std.mem.Allocator, file: *const IfcFile, product: EntityInstance, item_id: u64, analytical: bool, reading: Reading) error{ OutOfMemory, Unreadable }!?Item {
    var own: Scope = .{ .allocator = allocator, .file = file };
    defer own.deinit();
    const scope = scopeFor(file) orelse &own;
    if (try scope.findSimple(product, item_id, analytical)) |item| return item;
    for ([_]bool{ true, false }) |preferred| {
        const graph = try scope.graphOf(product, analytical, preferred);
        if (graph.too_deep or (reading == .strict and graph.malformed)) return error.Unreadable;
        if (graph.items.get(item_id)) |item| return item;
        if (!scope.selector.isDefault()) break;
    }
    return null;
}

/// Whether the preferred representations of the product have no fault.
pub fn readable(allocator: std.mem.Allocator, file: *const IfcFile, product: EntityInstance, analytical: bool) error{OutOfMemory}!bool {
    var own: Scope = .{ .allocator = allocator, .file = file };
    defer own.deinit();
    const graph = try (scopeFor(file) orelse &own).graphOf(product, analytical, true);
    return !graph.too_deep and !graph.malformed;
}

/// Whether a representation of the product lists a mapped item itself.
pub fn hasMappedItems(file: *const IfcFile, product: EntityInstance, analytical: bool) error{OutOfMemory}!bool {
    const scope = scopeFor(file) orelse return listsMappedItem(file, product, .{});
    const known = try scope.productOf(.{ .product_id = product.id, .analytical = analytical });
    if (known.has_mapped_items == null) known.has_mapped_items = listsMappedItem(file, product, scope.selector);
    return known.has_mapped_items.?;
}

fn scopeFor(file: *const IfcFile) ?*Scope {
    const scope = active orelse return null;
    return if (scope.file == file) scope else null;
}

fn listsMappedItem(file: *const IfcFile, product: EntityInstance, selector: Selector) bool {
    const shape = file.refAt(product, 6) orelse return false;
    const representations = shape.listAt(2) orelse return false;
    for (representations) |rep_arg| {
        const rep = file.byId(rep_arg.value.asRef() orelse continue) orelse continue;
        if (!selector.isDefault() and !selector.matches(file, rep, "Body")) continue;
        const items = rep.listAt(3) orelse continue;
        for (items) |item_arg| {
            const item = file.byId(item_arg.value.asRef() orelse continue) orelse continue;
            if (item.isType("IFCMAPPEDITEM")) return true;
        }
    }
    return false;
}

const testing = std.testing;

/// `lines` are records from #8 on but #9, the product.
fn testFile(lines: []const u8) !IfcFile {
    const text = try std.mem.concat(testing.allocator, u8, &.{
        \\ISO-10303-21;HEADER;FILE_SCHEMA(('IFC4'));ENDSEC;DATA;
        \\#1=IFCCARTESIANPOINT((0.,0.,0.));#2=IFCAXIS2PLACEMENT3D(#1,$,$);
        \\#3=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-3,#2,$);#4=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-5,#2,$);
        \\#5=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,$,#2,$);#6=IFCSPHERE(#2,1.);#7=IFCSPHERE(#2,2.);
        \\#9=IFCWALL('w',$,$,$,$,$,#8,$,$);
        ,
        lines,
        "ENDSEC;END-ISO-10303-21;",
    });
    defer testing.allocator.free(text);
    return parser.parseBytes(testing.allocator, text, "items.ifc");
}

test "an item owes the finest precision on every way to it" {
    var file = try testFile("#8=IFCPRODUCTDEFINITIONSHAPE($,$,(#20,#30));" ++
        "#20=IFCSHAPEREPRESENTATION(#3,'Body','x',(#6,#21,#22));#21=IFCMAPPEDITEM(#23,$);#22=IFCMAPPEDITEM(#23,$);" ++
        "#23=IFCREPRESENTATIONMAP(#2,#24);#24=IFCSHAPEREPRESENTATION(#4,'Body','x',(#7));" ++
        "#30=IFCSHAPEREPRESENTATION(#5,'Axis','x',(#6,#1));");
    defer file.deinit();
    const wall = file.byId(9).?;
    for ([_]Reading{ .strict, .lenient }) |reading| {
        const direct = (try find(testing.allocator, &file, wall, 6, false, reading)).?;
        try testing.expectEqual(Item{ .representation_id = 20, .root_representation_id = 20, .paths = 1, .precision = 1e-3 }, direct);
        const mapped = (try find(testing.allocator, &file, wall, 7, false, reading)).?;
        try testing.expectEqual(Item{ .representation_id = 24, .root_representation_id = 20, .paths = 2, .precision = 1e-5 }, mapped);
        // Only the axis lists it.
        const other = (try find(testing.allocator, &file, wall, 1, false, reading)).?;
        try testing.expectEqual(Item{ .representation_id = 30, .root_representation_id = 30, .paths = 1, .absent = true }, other);
        try testing.expectEqual(null, try find(testing.allocator, &file, wall, 2, false, reading));
    }
}

test "a representation that contains itself is refused or left out" {
    var file = try testFile("#8=IFCPRODUCTDEFINITIONSHAPE($,$,(#20));" ++
        "#20=IFCSHAPEREPRESENTATION(#3,'Body','x',(#6,#21));#21=IFCMAPPEDITEM(#22,$);#22=IFCREPRESENTATIONMAP(#2,#23);" ++
        "#23=IFCSHAPEREPRESENTATION(#4,'Body','x',(#24,#7));#24=IFCMAPPEDITEM(#25,$);#25=IFCREPRESENTATIONMAP(#2,#20);");
    defer file.deinit();
    const wall = file.byId(9).?;
    try testing.expectError(error.Unreadable, find(testing.allocator, &file, wall, 6, false, .strict));
    try testing.expect(!try readable(testing.allocator, &file, wall, false));
    try testing.expectEqual(1e-3, (try find(testing.allocator, &file, wall, 6, false, .lenient)).?.precision);
    try testing.expectEqual(1e-5, (try find(testing.allocator, &file, wall, 7, false, .lenient)).?.precision);
}

test "branching maps are read once, down to the depth limit" {
    // Each representation maps the next one four times: 4^15 ways to the item.
    for ([_]usize{ 16, 17, 18 }) |levels| {
        var lines: std.Io.Writer.Allocating = .init(testing.allocator);
        defer lines.deinit();
        try lines.writer.writeAll("#8=IFCPRODUCTDEFINITIONSHAPE($,$,(#100));");
        for (0..levels) |i| {
            const n = 100 + 10 * i;
            if (i + 1 == levels) {
                try lines.writer.print("#{d}=IFCSHAPEREPRESENTATION(#3,'Body','x',(#6));", .{n});
            } else try lines.writer.print("#{d}=IFCSHAPEREPRESENTATION(#3,'Body','x',(#{d},#{d},#{d},#{d}));", .{ n, n + 1, n + 2, n + 3, n + 4 });
            for (1..5) |k| try lines.writer.print("#{d}=IFCMAPPEDITEM(#{d},$);", .{ n + k, n + 15 });
            try lines.writer.print("#{d}=IFCREPRESENTATIONMAP(#2,#{d});", .{ n + 5, n });
        }
        var file = try testFile(lines.written());
        defer file.deinit();
        const found = find(testing.allocator, &file, file.byId(9).?, 6, false, .lenient);
        if (levels > max_depth) try testing.expectError(error.Unreadable, found) else try testing.expectEqual(2, (try found).?.paths);
    }
}

test "a scope reads a product once" {
    var lines: std.Io.Writer.Allocating = .init(testing.allocator);
    defer lines.deinit();
    try lines.writer.writeAll("#8=IFCPRODUCTDEFINITIONSHAPE($,$,(#20));#10=IFCPRODUCTDEFINITIONSHAPE($,$,(#20));#11=IFCWALL('v',$,$,$,$,$,#10,$,$);#20=IFCSHAPEREPRESENTATION(#3,'Body','x',(#6");
    for (0..min_kept_items) |i| try lines.writer.print(",#{d}", .{100 + i});
    try lines.writer.writeAll("));");
    for (0..min_kept_items) |i| try lines.writer.print("#{d}=IFCSPHERE(#2,1.);", .{100 + i});
    var file = try testFile(lines.written());
    defer file.deinit();
    var counting = std.testing.FailingAllocator.init(testing.allocator, .{});
    var scope: Scope = .{ .allocator = counting.allocator(), .file = &file };
    scope.enter();
    defer scope.leave();
    // Two products with the same items take turns, as in the final checks.
    for ([_]u64{ 9, 11, 9 }) |id| _ = try find(testing.allocator, &file, file.byId(id).?, 6, false, .strict);
    const allocations = counting.alloc_index;
    for (0..min_kept_items) |i| for ([_]u64{ 9, 11 }) |id| {
        try testing.expectEqual(1, (try find(testing.failing_allocator, &file, file.byId(id).?, 100 + i, false, .strict)).?.paths);
    };
    try testing.expectEqual(allocations, counting.alloc_index);
}

test "fast single-item lookup matches general graph and caches context precision" {
    var file = try testFile(
        "#8=IFCPRODUCTDEFINITIONSHAPE($,$,(#20,#30));" ++
            "#20=IFCSHAPEREPRESENTATION(#3,'Body','SweptSolid',(#21));" ++
            "#21=IFCMAPPEDITEM(#22,$);#22=IFCREPRESENTATIONMAP(#2,#23);" ++
            "#23=IFCSHAPEREPRESENTATION(#4,'Body','SweptSolid',(#6));" ++
            "#30=IFCSHAPEREPRESENTATION(#5,'Axis','Curve2D',(#1));" ++
            "#40=IFCPRODUCTDEFINITIONSHAPE($,$,(#41));" ++
            "#41=IFCSHAPEREPRESENTATION(#3,'Body','SweptSolid',(#42));" ++
            "#42=IFCMAPPEDITEM(#22,$);" ++
            "#43=IFCWALL('w2',$,$,$,$,$,#40,$,$);" ++
            "#50=IFCPRODUCTDEFINITIONSHAPE($,$,(#51));" ++
            "#51=IFCSHAPEREPRESENTATION(#5,'Body','SweptSolid',(#7));" ++
            "#52=IFCWALL('w3',$,$,$,$,$,#50,$,$);" ++
            "#60=IFCPRODUCTDEFINITIONSHAPE($,$,(#61));" ++
            "#61=IFCSHAPEREPRESENTATION(#999,'Body','SweptSolid',(#7));" ++
            "#62=IFCWALL('w4',$,$,$,$,$,#60,$,$);",
    );
    defer file.deinit();

    var counting = std.testing.FailingAllocator.init(testing.allocator, .{});
    var scope: Scope = .{ .allocator = counting.allocator(), .file = &file };
    scope.enter();
    defer scope.leave();

    // First mapped product populates the context precision cache (#3 and #4).
    const first = (try find(testing.failing_allocator, &file, file.byId(9).?, 6, false, .strict)).?;
    try testing.expectEqual(Item{ .representation_id = 23, .root_representation_id = 20, .paths = 1, .precision = 1e-5 }, first);

    // A second mapped product sharing contexts #3 and #4 performs no allocations.
    const allocs_after_first = counting.alloc_index;
    const second = (try find(testing.failing_allocator, &file, file.byId(43).?, 6, false, .strict)).?;
    try testing.expectEqual(Item{ .representation_id = 23, .root_representation_id = 41, .paths = 1, .precision = 1e-5 }, second);
    try testing.expectEqual(allocs_after_first, counting.alloc_index);

    // Direct single-item representation with absent precision (#5) and invalid context (#999).
    const absent = (try find(testing.failing_allocator, &file, file.byId(52).?, 7, false, .strict)).?;
    try testing.expectEqual(Item{ .representation_id = 51, .root_representation_id = 51, .paths = 1, .absent = true }, absent);
    const invalid = (try find(testing.failing_allocator, &file, file.byId(62).?, 7, false, .strict)).?;
    try testing.expectEqual(Item{ .representation_id = 61, .root_representation_id = 61, .paths = 1, .invalid = true }, invalid);

    // Non-matching item falls back cleanly to general traversal and finds Axis item #1.
    const axis_item = (try find(testing.allocator, &file, file.byId(9).?, 1, false, .strict)).?;
    try testing.expectEqual(Item{ .representation_id = 30, .root_representation_id = 30, .paths = 1, .absent = true }, axis_item);
}
