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
        self.representations.deinit(self.allocator);
        self.links.deinit(self.allocator);
        self.order.deinit(self.allocator);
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
        if (contextPrecision(file, representation)) |precision| {
            entry.value_ptr.reached.precision = precision;
            entry.value_ptr.reached.absent = precision == null;
        } else |_| entry.value_ptr.reached.invalid = true;

        const items = representation.listAt(3) orelse missing: {
            graph.malformed = true;
            break :missing &.{};
        };
        const mapped_type = file.types.findId("IFCMAPPEDITEM");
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
