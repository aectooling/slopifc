//! Geometry export scope — which IFC products to include when converting to OBJ.

const std = @import("std");

const entity_mod = @import("../parser/entity_instance.zig");
const ifc_file_mod = @import("../parser/ifc_file.zig");
const common = @import("../serializers/common.zig");

const EntityInstance = entity_mod.EntityInstance;
const IfcFile = ifc_file_mod.IfcFile;

/// Which geometry layers to emit. Default is building-only.
pub const ScopeSet = struct {
    building: bool = false,
    analytical: bool = false,
    void: bool = false,

    pub fn isEmpty(self: ScopeSet) bool {
        return !self.building and !self.analytical and !self.void;
    }

    pub fn buildingOnly() ScopeSet {
        return .{ .building = true };
    }
};

pub const ConvertGeomOptions = struct {
    pub const Dxf = struct {
        pub const Layers = enum { class, single, product };
        pub const Colors = enum { item, layer, none };
        pub const Units = enum { model, m, mm };
        pub const Geometry = enum { polyface, faces };
        layers: Layers = .class,
        colors: Colors = .item,
        units: Units = .model,
        geometry: Geometry = .polyface,
    };
    pub const Step = enum { auto, brep, tessellated };
    internal_representation: @import("representation.zig").Selector = .{},
    scopes: ScopeSet = .buildingOnly(),
    subtract_openings: bool = true,
    /// Optional caller-owned coverage report. Text serializers use best effort when null.
    diagnostics: ?*@import("diagnostics.zig").Report = null,
    /// Emitted products only; dependencies still use the complete file.
    /// Null selects all scoped products, an empty slice selects none.
    express_ids: ?[]const u64 = null,
    dxf: ?Dxf = null,
    step_mode: ?Step = null,
    /// GLB display only. Allow short edge collapses in dense primitives.
    mesh_preview: bool = false,
    /// Optional physical-unit sampling control for geometry exporters.
    curve_quality: ?@import("curve_quality.zig").Options = null,
    /// Internal to render preparation: when no origin will be applied, check
    /// f32 instance precision before finalizing coverage. Null preserves the
    /// ordinary grouped-walk behavior. Do not set this in downstream callers.
    internal_unrebased_render_unit_scale: ?f64 = null,
    /// Internal source-witness consumer: f64 text placement is verified by
    /// final_source_witness.verifyText, without an f32 upload preview.
    internal_text_output: bool = false,
    /// Actual prepared stream capability; absent for other grouped callers.
    internal_render_include_normals: ?bool = null,
    /// Nonuniform scales can change which edges cross the crease angle.
    internal_render_crease_normals: bool = false,
    /// Replay the selected frame with all non-rigid maps baked from source.
    internal_bake_scaled: bool = false,
    /// Internal to render preparation: per-product allocator limit flags. An
    /// allocation failure with either flag set is that product's resource
    /// limit, not exhaustion of the caller's allocator.
    internal_product_limit_flags: [4]?*const bool = @splat(null),
    /// Borrowed while walking mapped items, so occurrence styles stay out of mesh caches.
    internal_colors: ?*const @import("../materials/color.zig").ColorIndex = null,
    /// Internal to threaded render preparation: memory for mapped masters.
    internal_masters: ?*@import("mesh_cache.zig").Masters = null,

    /// True when the last failed allocation hit a per-product limit.
    pub fn productLimitHit(self: ConvertGeomOptions) bool {
        for (self.internal_product_limit_flags) |flag| if (flag) |hit| if (hit.*) return true;
        return false;
    }

    pub fn defaultOptions() ConvertGeomOptions {
        return .{};
    }

    /// True when host elements should have IfcRelVoidsElement openings subtracted.
    pub fn subtractHostVoids(self: ConvertGeomOptions) bool {
        return self.scopes.building and self.subtract_openings;
    }

    /// Parse a comma-separated scope list (`building`, `analytical`, `void`).
    pub fn parseScopesList(s: []const u8) !ScopeSet {
        var set: ScopeSet = .{};
        var any = false;
        var it = std.mem.splitScalar(u8, s, ',');
        while (it.next()) |part| {
            const trimmed = std.mem.trim(u8, part, " \t\r\n");
            if (trimmed.len == 0) continue;
            if (std.ascii.eqlIgnoreCase(trimmed, "building")) {
                set.building = true;
                any = true;
            } else if (std.ascii.eqlIgnoreCase(trimmed, "analytical")) {
                set.analytical = true;
                any = true;
            } else if (std.ascii.eqlIgnoreCase(trimmed, "void")) {
                set.void = true;
                any = true;
            } else {
                return error.UnknownGeometryScope;
            }
        }
        if (!any) return error.UnknownGeometryScope;
        return set;
    }
};

const TypeDecision = enum(u2) {
    unknown,
    reject,
    accept,
    inspect_representation,

    fn matches(self: TypeDecision, file: *const IfcFile, inst: EntityInstance) bool {
        return self == .accept or (self == .inspect_representation and represented(file, inst));
    }
};

/// Cache the export decision once per interned type for generated schemas.
/// For non-elements, cache the need to inspect each representation, never
/// the result for the first product of that type.
/// For other products in bundled IFC schemas, repeating schema
/// name lookup and ancestry traversal for every instance wastes work on large
/// topology-heavy files. Unknown schemas retain the instance-aware fallback.
/// Types beyond the fixed cache are classified without caching.
pub const ProductFilter = struct {
    file: *const IfcFile,
    opts: ConvertGeomOptions,
    decisions: [256]TypeDecision = @splat(.unknown),
    cache_by_type: bool,

    pub fn init(file: *const IfcFile, opts: ConvertGeomOptions) ProductFilter {
        const schema_name = file.header.schemaName() orelse return .{
            .file = file,
            .opts = opts,
            .cache_by_type = false,
        };
        return .{
            .file = file,
            .opts = opts,
            .cache_by_type = productHierarchy(schema_name) != null,
        };
    }

    pub fn matchesAt(self: *ProductFilter, index: usize) bool {
        const decision = self.decisionAt(index);
        if (decision == .reject) return false;
        if (!self.opts.internal_representation.isDefault())
            return self.opts.internal_representation.includesProduct(self.file, self.file.instanceAt(index));
        return decision == .accept or represented(self.file, self.file.instanceAt(index));
    }

    fn decisionAt(self: *ProductFilter, index: usize) TypeDecision {
        const type_id = self.file.typeIdAt(index);
        const cache_type = self.cache_by_type and type_id < self.decisions.len;
        if (cache_type and self.decisions[type_id] != .unknown) return self.decisions[type_id];

        const inst = self.file.instanceAt(index);
        const decision = classify(self.file, inst.type_name, inst, self.opts);
        if (cache_type) self.decisions[type_id] = decision;
        return decision;
    }
};

// Geometry selection only. These are the complete differences in the
// IfcProduct and IfcElement descendant sets between buildingSMART IFC4
// ADD2 TC1 and IFC4X2 EXPRESS (buildingSMART International Limited, 1996-2020).
// The subtraction and analytical sets are unchanged. Never use this to
// resolve attributes, entity indices or queries for an unregistered schema.
fn productHierarchy(schema: []const u8) ?*const fn ([]const u8, []const u8) bool {
    if (std.ascii.eqlIgnoreCase(schema, "IFC4X2")) return &productHierarchy42;
    return common.schemaIsAFor(schema);
}

fn productHierarchy42(name: []const u8, ancestor: []const u8) bool {
    const product = std.mem.eql(u8, ancestor, "IFCPRODUCT");
    if (product or std.mem.eql(u8, ancestor, "IFCELEMENT")) {
        for ([_][]const u8{ "IFCBEARING", "IFCCAISSONFOUNDATION", "IFCDEEPFOUNDATION", "IFCTENDONCONDUIT", "IFCVIBRATIONDAMPER" }) |kind| {
            if (std.ascii.eqlIgnoreCase(name, kind)) return true;
        }
    }
    if (product) {
        for ([_][]const u8{ "IFCALIGNMENT", "IFCBRIDGE", "IFCBRIDGEPART", "IFCFACILITY", "IFCFACILITYPART", "IFCLINEARPOSITIONINGELEMENT", "IFCPOSITIONINGELEMENT", "IFCREFERENT" }) |kind| {
            if (std.ascii.eqlIgnoreCase(name, kind)) return true;
        }
    }
    return @import("../schema/ifc4.zig").isA(name, ancestor);
}

fn schemaIsA(file: *const IfcFile, type_name: []const u8, ancestor: []const u8) bool {
    const schema = file.header.schemaName() orelse return false;
    const isA = productHierarchy(schema) orelse return false;
    return isA(type_name, ancestor);
}

/// True when `type_name` is an IfcFeatureElementSubtraction (opening, voiding feature).
pub fn isFeatureSubtraction(file: *const IfcFile, type_name: []const u8) bool {
    return std.ascii.eqlIgnoreCase(type_name, "IFCOPENINGELEMENT") or
        std.ascii.eqlIgnoreCase(type_name, "IFCVOIDINGFEATURE") or
        schemaIsA(file, type_name, "IFCFEATUREELEMENTSUBTRACTION");
}

/// Spatial volumes use the analytical scope and its FootPrint preference.
pub const analytical_types = [_][]const u8{ "IFCSPACE", "IFCSPATIALZONE", "IFCEXTERNALSPATIALELEMENT" };

pub fn isSpace(file: *const IfcFile, type_name: []const u8) bool {
    const isA = productHierarchy(file.header.schemaName() orelse return false) orelse return false;
    for (analytical_types) |root| if (isA(type_name, root)) return true;
    return false;
}

/// Whether a product instance should be walked for mesh export under `opts`.
pub fn shouldExportProduct(file: *const IfcFile, type_name: []const u8, inst: EntityInstance, opts: ConvertGeomOptions) bool {
    return classify(file, type_name, inst, opts).matches(file, inst);
}

fn classify(file: *const IfcFile, type_name: []const u8, inst: EntityInstance, opts: ConvertGeomOptions) TypeDecision {
    if (isFeatureSubtraction(file, type_name)) return if (opts.scopes.void) .accept else .reject;
    if (isSpace(file, type_name)) return if (opts.scopes.analytical) .accept else .reject;
    if (!opts.scopes.building) return .reject;
    if (std.ascii.eqlIgnoreCase(type_name, "IFCSITE")) return .inspect_representation;
    if (productHierarchy(file.header.schemaName() orelse "")) |isA| {
        if (isA(type_name, "IFCELEMENT")) return .accept;
        return if (isA(type_name, "IFCPRODUCT")) .inspect_representation else .reject;
    }
    return if (common.isElement(type_name, inst)) .accept else .reject;
}

/// Products admitted only on the strength of an explicit Body representation.
pub fn requiresBody(file: *const IfcFile, inst: EntityInstance) bool {
    return !inst.isType("IFCSITE") and classify(file, inst.type_name, inst, .{}) == .inspect_representation;
}

/// Survey markers and linework often use Body in a 3D context. They are
/// outside mesh export, while surface annotations can be road markings.
pub fn annotationLinework(rep_type: []const u8) bool {
    for ([_][]const u8{ "Point", "PointCloud", "Curve", "Curve2D", "Curve3D", "GeometricCurveSet", "Annotation2D" }) |name| {
        if (std.ascii.eqlIgnoreCase(rep_type, name)) return true;
    }
    return false;
}

fn represented(file: *const IfcFile, inst: EntityInstance) bool {
    // Preserve the site fallback. Other products (e.g. alignments) often
    // have just an Axis or FootPrint, which is not a physical body.
    if (inst.isType("IFCSITE")) return inst.refIdAt(6) != null;
    const shape = file.refAt(inst, 6) orelse return false;
    for (shape.listAt(2) orelse return false) |arg| {
        const rep = file.byId(arg.value.asRef() orelse continue) orelse continue;
        if (!std.ascii.eqlIgnoreCase(rep.stringAt(1) orelse continue, "Body")) continue;
        if (inst.isType("IFCANNOTATION") and annotationLinework(rep.stringAt(2) orelse "")) continue;
        return true;
    }
    return false;
}

/// Write the scope filename suffix (including leading dot) into `buf`. Returns
/// the used slice, or null for the default building-only export.
fn scopeFilenameSuffixInto(scopes: ScopeSet, buf: []u8) ?[]const u8 {
    if (scopes.building and !scopes.analytical and !scopes.void) return null;
    if (scopes.isEmpty()) return null;

    var pos: usize = 0;
    buf[pos] = '.';
    pos += 1;

    var first = true;
    if (scopes.building) {
        if (!first) {
            buf[pos] = '-';
            pos += 1;
        }
        @memcpy(buf[pos..][0..8], "building");
        pos += 8;
        first = false;
    }
    if (scopes.analytical) {
        if (!first) {
            buf[pos] = '-';
            pos += 1;
        }
        @memcpy(buf[pos..][0..10], "analytical");
        pos += 10;
        first = false;
    }
    if (scopes.void) {
        if (!first) {
            buf[pos] = '-';
            pos += 1;
        }
        @memcpy(buf[pos..][0..4], "void");
        pos += 4;
    }
    return buf[0..pos];
}

/// Filename suffix (including leading dot) for non-default scope combinations.
pub fn scopeFilenameSuffix(scopes: ScopeSet) ?[]const u8 {
    if (scopes.isEmpty() or
        (scopes.building and !scopes.analytical and !scopes.void)) return null;

    if (scopes.building and scopes.analytical and scopes.void)
        return ".building-analytical-void";
    if (scopes.building and scopes.analytical) return ".building-analytical";
    if (scopes.building and scopes.void) return ".building-void";
    if (scopes.analytical and scopes.void) return ".analytical-void";
    if (scopes.analytical) return ".analytical";
    return ".void";
}

/// Insert `scopeFilenameSuffix` before the file extension. Returns an
/// allocator-owned path when a suffix is added; otherwise duplicates `path`.
pub fn outputPathWithScopeSuffix(allocator: std.mem.Allocator, path: []const u8, scopes: ScopeSet) ![]u8 {
    var suffix_buf: [32]u8 = undefined;
    const suffix = scopeFilenameSuffixInto(scopes, &suffix_buf) orelse return try allocator.dupe(u8, path);
    const dot = std.mem.lastIndexOfScalar(u8, path, '.') orelse {
        return try allocator.print("{s}{s}", .{ path, suffix });
    };
    return try allocator.print("{s}{s}{s}", .{ path[0..dot], suffix, path[dot..] });
}
