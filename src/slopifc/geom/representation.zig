//! Selection applies to a product's root representations. A mapped root
//! selects the whole map, even when the source has another name or scale.
const std = @import("std");
const IfcFile = @import("../parser/ifc_file.zig").IfcFile;
const Entity = @import("../parser/entity_instance.zig").EntityInstance;

/// Borrowed for one preparation. All supplied constraints must match the
/// same root. With only context constraints, the identifier is unrestricted.
/// The empty selector preserves the existing physical/analytical policy.
pub const Selector = struct {
    identifier: ?[]const u8 = null,
    context_id: ?u64 = null,
    target_scale: ?f64 = null,
    /// Internal to the standalone walk of a linked projection. Its Body
    /// can belong to the selected host while other roots remain independent.
    omit_body: bool = false,

    pub fn validate(self: Selector) error{InvalidOptions}!void {
        if (self.identifier) |name| {
            if (std.mem.trim(u8, name, " \t\r\n").len == 0 or std.mem.indexOfScalar(u8, name, 0) != null or
                !std.unicode.utf8ValidateSlice(name)) return error.InvalidOptions;
        }
        if (self.context_id == 0) return error.InvalidOptions;
        if (self.target_scale) |scale| {
            if (!std.math.isFinite(scale) or scale <= 0) return error.InvalidOptions;
        }
    }

    pub fn isDefault(self: Selector) bool {
        return self.identifier == null and self.context_id == null and self.target_scale == null and !self.omit_body;
    }

    pub fn eql(self: Selector, other: Selector) bool {
        if (self.context_id != other.context_id or self.target_scale != other.target_scale or self.omit_body != other.omit_body) return false;
        const name = self.identifier orelse return other.identifier == null;
        return std.ascii.eqlIgnoreCase(name, other.identifier orelse return false);
    }

    /// A host selected by context alone can still be a physical Body.
    /// Incorporate only Body roots of its features in that same context.
    pub fn bodyFeatures(self: Selector) Selector {
        if (self.isDefault()) return .{};
        return .{ .identifier = "Body", .context_id = self.context_id, .target_scale = self.target_scale };
    }

    /// For explicit selection, skip absent products before coverage accounting.
    /// Default selection leaves missing/invalid representation reporting intact.
    pub fn includesProduct(self: Selector, file: *const IfcFile, product: Entity) bool {
        if (self.isDefault()) return true;
        const shape = file.refAt(product, 6) orelse return false;
        for (shape.listAt(2) orelse return false) |arg| {
            const root = file.byId(arg.value.asRef() orelse continue) orelse continue;
            if (self.matchesRoot(file, root)) return true;
        }
        return false;
    }

    /// Openings and projections modify physical bodies. A context-only
    /// selection can contain a service volume, so inspect its selected roots.
    pub fn usesBodyFeatures(self: Selector, file: *const IfcFile, product: Entity) bool {
        if (self.isDefault()) return true;
        if (self.identifier) |name| return std.ascii.eqlIgnoreCase(name, "Body");
        const shape = file.refAt(product, 6) orelse return false;
        var found = false;
        for (shape.listAt(2) orelse return false) |arg| {
            const root = file.byId(arg.value.asRef() orelse continue) orelse continue;
            if (!self.matchesRoot(file, root)) continue;
            if (!matchesDefault(root, "Body")) return false;
            found = true;
        }
        return found;
    }

    /// The first pass uses the normal preferred name only for default calls.
    /// A null preference denotes the physical fallback pass (#134).
    pub fn matches(self: Selector, file: *const IfcFile, root: Entity, preference: ?[]const u8) bool {
        if (self.isDefault()) return matchesDefault(root, preference);
        return preference != null and self.matchesRoot(file, root);
    }

    fn matchesRoot(self: Selector, file: *const IfcFile, root: Entity) bool {
        if (!root.isType("IFCSHAPEREPRESENTATION")) return false;
        if (self.omit_body and matchesDefault(root, "Body")) return false;
        if (self.identifier) |wanted| {
            if (!std.ascii.eqlIgnoreCase(root.stringAt(1) orelse return false, wanted)) return false;
        }
        if (self.context_id == null and self.target_scale == null) return true;
        const context = file.refAt(root, 0) orelse return false;
        if (self.context_id) |id| if (context.id != id) return false;
        if (!context.isType("IFCGEOMETRICREPRESENTATIONSUBCONTEXT"))
            return self.target_scale == null and context.isType("IFCGEOMETRICREPRESENTATIONCONTEXT");
        if (self.target_scale) |scale| {
            // TargetScale belongs to the subcontext itself, never its parent.
            const actual = (context.valueAt(7) orelse return false).asReal() orelse return false;
            if (actual != scale) return false;
        }
        return true;
    }
};

/// Keep Body-FallBack and unnamed or misnamed bodies on the fallback pass.
pub fn matchesDefault(root: Entity, preference: ?[]const u8) bool {
    const name = root.stringAt(1) orelse return preference == null;
    if (preference) |wanted| return std.ascii.eqlIgnoreCase(name, wanted);
    for ([_][]const u8{ "CoG", "Box", "Annotation", "Axis", "FootPrint", "Profile", "Surface", "Reference", "Clearance", "Lighting" }) |non_body| {
        if (std.ascii.eqlIgnoreCase(name, non_body)) return false;
    }
    return true;
}

const testing = std.testing;
const parser = @import("../parser/parser.zig");

test "representation selection intersects name, context and TargetScale at the root (#267)" {
    var file = try parser.parseBytes(testing.allocator, @embedFile("../testing/representation-contexts.ifc.txt"), "contexts.ifc");
    defer file.deinit();
    const first = file.byId(51).?;
    const later = file.byId(55).?;
    try testing.expect((Selector{ .target_scale = 0.05 }).usesBodyFeatures(&file, first));
    try testing.expect(!(Selector{ .context_id = 23 }).usesBodyFeatures(&file, first));
    const Case = struct { selector: Selector, roots: []const u64, both: bool = false };
    for ([_]Case{
        .{ .selector = .{}, .roots = &.{ 40, 32, 36 }, .both = true },
        .{ .selector = .{ .identifier = "bOdY" }, .roots = &.{ 40, 32, 36 }, .both = true },
        .{ .selector = .{ .identifier = "Stage 14" }, .roots = &.{44} },
        .{ .selector = .{ .identifier = "Closed" }, .roots = &.{45} },
        .{ .selector = .{ .identifier = "Stage 1" }, .roots = &.{} },
        .{ .selector = .{ .context_id = 23 }, .roots = &.{44} },
        .{ .selector = .{ .context_id = 2 }, .roots = &.{} },
        .{ .selector = .{ .context_id = 20, .target_scale = 1 }, .roots = &.{32}, .both = true },
        .{ .selector = .{ .identifier = "Body", .target_scale = 0.05 }, .roots = &.{36} },
        .{ .selector = .{ .target_scale = 0.01 }, .roots = &.{40} },
        .{ .selector = .{ .identifier = "Body", .context_id = 21, .target_scale = 0.01 }, .roots = &.{} },
        .{ .selector = .{ .identifier = "Stage 14", .target_scale = 1 }, .roots = &.{} },
        .{ .selector = .{ .target_scale = 0.050001 }, .roots = &.{} },
    }) |case| {
        try case.selector.validate();
        try testing.expectEqual(case.roots.len != 0, case.selector.includesProduct(&file, first));
        try testing.expectEqual(case.both, case.selector.includesProduct(&file, later));
        var count: usize = 0;
        for (file.byId(50).?.listAt(2).?) |arg| {
            const root = file.byId(arg.value.asRef().?).?;
            if (!case.selector.isDefault()) try testing.expect(!case.selector.matches(&file, root, null));
            if (!case.selector.matches(&file, root, "Body")) continue;
            try testing.expect(count < case.roots.len);
            try testing.expectEqual(case.roots[count], root.id);
            count += 1;
        }
        try testing.expectEqual(case.roots.len, count);
    }
}

test "explicit Clearance skips the bin and cannot fall back to its Body (#267)" {
    var file = try parser.parseBytes(testing.allocator, @embedFile("../testing/clearance.ifc.txt"), "clearance.ifc");
    defer file.deinit();
    const clearance: Selector = .{ .identifier = "CLEARANCE" };
    try testing.expect(!clearance.usesBodyFeatures(&file, file.byId(18).?));
    try testing.expect(!(Selector{ .context_id = 2 }).usesBodyFeatures(&file, file.byId(18).?));
    try testing.expect(clearance.includesProduct(&file, file.byId(18).?));
    try testing.expect(!clearance.includesProduct(&file, file.byId(27).?));
    try testing.expect(!clearance.matches(&file, file.byId(25).?, "Body"));
    try testing.expect(!clearance.matches(&file, file.byId(25).?, null));
    try testing.expect(clearance.matches(&file, file.byId(16).?, "FootPrint"));
    try testing.expect(!matchesDefault(file.byId(16).?, null));
    try testing.expect(!matchesDefault(file.byId(16).?, "Body"));
    try testing.expect(matchesDefault(file.byId(11).?, "Body"));
}

test "explicit Body excludes physical alternates and invalid context references (#267)" {
    const src = @import("../testing/step_fixture.zig").document("IFC4", &.{
        "#1=IFCSHAPEREPRESENTATION($,'Body-FallBack','SweptSolid',(#9));",
        "#2=IFCSHAPEREPRESENTATION($,$,'SweptSolid',(#9));",
        "#3=IFCSHAPEREPRESENTATION(#99,'Body','SweptSolid',(#9));",
        "#4=IFCSHAPEREPRESENTATION(#1,'Body','SweptSolid',(#9));",
        "#5=IFCPRODUCTDEFINITIONSHAPE($,$,(#1,#2));",
        "#6=IFCWALL('w',$,$,$,$,$,#5,$,$);",
    });
    var file = try parser.parseBytes(testing.allocator, src, "alternates.ifc");
    defer file.deinit();
    const body: Selector = .{ .identifier = "Body" };
    try testing.expect(!body.includesProduct(&file, file.byId(6).?));
    for ([_]u64{ 1, 2 }) |id| {
        const rep = file.byId(id).?;
        try testing.expect(matchesDefault(rep, null));
        try testing.expect(!body.matches(&file, rep, null));
    }
    try testing.expect(!(Selector{ .context_id = 99 }).matches(&file, file.byId(3).?, "Body"));
    try testing.expect(!(Selector{ .context_id = 1 }).matches(&file, file.byId(4).?, "Body"));
}

test "invalid representation filters are distinct from omitted filters (#267)" {
    for ([_]Selector{
        .{ .identifier = "" },                  .{ .identifier = " \t" },               .{ .identifier = "\xff" },
        .{ .context_id = 0 },                   .{ .target_scale = 0 },                 .{ .target_scale = -1 },
        .{ .target_scale = std.math.inf(f64) }, .{ .target_scale = std.math.nan(f64) },
    }) |invalid| try testing.expectError(error.InvalidOptions, invalid.validate());
}
