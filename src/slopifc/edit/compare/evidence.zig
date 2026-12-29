//! Compare v1 equality evidence: canonical encoding and SHA-256 tree digests
//! of one pinned view (C1a). Each side hashes independently; the digests of
//! equal subgraphs agree across views regardless of Express IDs, spelling,
//! trivia or the order of unordered members.
//!
//! Encoding v1 (bytes fed to SHA-256, integers little-endian):
//!
//! - node: `E` u16 type-name length, upper-case type name, u32 attribute count,
//!   then each attribute value in schema order.
//! - root evidence part: `P` u8 part, then `A` u16 index + value per included
//!   attribute (the attributes part), or the single role attribute value.
//! - values: `$` omitted, `*` derived, `i` i64, `r` f64 bits (negative zero
//!   canonicalised), `s` u32 length + decoded UTF-8, `e` u32 length +
//!   upper-case enumerator, `b` u64 bit length + u32 length + upper-case hex,
//!   `T` u16 length + upper-case wrapper name + children + `]`, `L` +
//!   members + `]` for LIST/ARRAY (ordinal positions; every value starts
//!   with its tag byte, so the end marker is unambiguous), `U` u32 count +
//!   the sorted SHA-256 of each member's encoding for SET/BAG (multiplicity
//!   preserved).
//! - unit factors and offsets: `d` u8 sign, i32 decimal exponent, u32
//!   length + significant digits, or `v` u32 length + out-of-bounds text.
//! - references: `G` + 22-byte GlobalId for a valid unique root, `Q` +
//!   GlobalId for a duplicated key, `I` u32 length + raw text for an invalid
//!   key, `D` + child digest for an anonymous row, `C` u32 stack distance for
//!   a back edge into the current DFS path, `X` for a dangling reference,
//!   and `N` + the node encoding in place for an anonymous leaf row (a row
//!   without references outside its quoted strings).
//! - topology scope: an identity-sensitive item (`IfcTopologicalRepresentationItem`)
//!   reached from a non-topological parent starts `S` and a labelled DFS.
//!   Topological rows get canonical labels in first-visit order; a repeated
//!   visit encodes `R` u32 label, so the instance sharing pattern is part of
//!   the digest. Unordered members are ordered by their sharing-free digest. A scope
//!   whose sharing-free pass visits no topological row twice is the plain
//!   tree and encodes as `S0` + its sharing-free digest instead. A scope
//!   reached through a non-topological row inside another scope is its own
//!   scope: it neither sees nor marks the outer scope's rows. Only
//!   topological rows take part: an `IfcCartesianPoint` shared by two
//!   `IfcPolyLoop`s encodes like two equal points.
//!
//! Depth. A row met deeper than `limits.depth` is not encoded in place: the
//! entry point stops, computes that row from depth 0, keeps it, and starts
//! again. Digests therefore never depend on the depth or order of the
//! visits that reach a row. Only a subgraph deeper than the bound by itself
//! (a topology scope or a cycle longer than the bound) encodes as `O`,
//! over budget.
//!
//! Same-base shortcut (`fastRootDigest` only). When both views read one
//! immutable base store, the engine marks every row either view touched or
//! appended, every row with an incomplete reference (dangling, or to an
//! invalid or duplicated key), and every row that reaches one
//! (`engine.zig`). An unmarked, unedited base row is then byte-identical on
//! both sides at the same slot together with its whole subgraph, so outside
//! topology scopes it encodes as `B` u32 slot without being visited. Equal
//! shortcut digests are equal complete content; differing ones prove
//! nothing, and the engine recomputes both in full before any comparison,
//! descent or report. The shortcut keeps its own memo.
//!
//! Soundness. Equal digests prove equal canonical graphs (and so equal
//! sharing patterns) under any tie-break, so ties only qualify a mismatch:
//! a differing digest whose scope had indistinguishable unordered members is
//! `topology_unresolved`, never a proven change. Equal digests prove
//! equality only when neither is incomplete (`Flags.incomplete`). Cycles
//! are encoded relative to the DFS entry; their digests are never memoised,
//! so they do not depend on traversal history.
const std = @import("std");
const polling = @import("control.zig");
const builtin = @import("builtin");
const pin = @import("../pin.zig");
const lazy = @import("../../parser/lazy_value.zig");
const step_string = @import("../../parser/step_string.zig");
const Schema = @import("../../schema/metadata.zig").Schema;
const records = @import("../../parser/record_store.zig");
const step = @import("../../parser/step_tokenizer.zig");
const binary = @import("../../parser/step_binary.zig");
const types = @import("types.zig");
const ref_scan = @import("../ref_scan.zig");
const Resolver = @import("resolve.zig").Resolver;
const Decimal = @import("../../parser/step_decimal.zig");

const Sha256 = std.crypto.hash.sha2.Sha256;

pub const Flags = packed struct(u8) {
    dangling: bool = false,
    duplicate_ref: bool = false,
    invalid_ref: bool = false,
    cycle: bool = false,
    tie: bool = false,
    over_budget: bool = false,
    /// A topology scope repeated a labelled instance (shared topology).
    sharing: bool = false,
    _: u1 = 0,

    pub fn merge(self: *Flags, other: Flags) void {
        self.* = @bitCast(@as(u8, @bitCast(self.*)) | @as(u8, @bitCast(other)));
    }
    /// Evidence that cannot prove equality by itself.
    pub fn incomplete(self: Flags) bool {
        return self.dangling or self.duplicate_ref or self.invalid_ref or self.over_budget;
    }
    pub fn any(self: Flags) bool {
        return @as(u8, @bitCast(self)) != 0;
    }
};

pub const Digest = struct {
    bytes: [32]u8,
    flags: Flags = .{},

    pub fn eql(self: Digest, other: Digest) bool {
        return std.mem.eql(u8, &self.bytes, &other.bytes);
    }
};

// ---------------------------------------------------------------------------
// Schema roles

pub const TypeFlags = packed struct(u32) {
    root: bool = false,
    product: bool = false,
    type_object: bool = false,
    type_product: bool = false,
    relationship: bool = false,
    property_set: bool = false,
    element_quantity: bool = false,
    pset_definition: bool = false,
    topological: bool = false,
    owner_history: bool = false,
    global_context: bool = false,
    object_placement: bool = false,
    local_placement: bool = false,
    property: bool = false,
    quantity: bool = false,
    complex_property: bool = false,
    complex_quantity: bool = false,
    single_value: bool = false,
    project: bool = false,
    unit_assignment: bool = false,
    representation_context: bool = false,
    inverse_properties: bool = false,
    inverse_presentation: bool = false,
    coordinate_operation: bool = false,
    _: u8 = 0,

    pub fn inverseAttachment(self: TypeFlags) bool {
        return self.inverse_properties or self.inverse_presentation or self.coordinate_operation;
    }
};

pub const TypeInfo = struct {
    flags: TypeFlags = .{},
    /// Attributes outside the attributes part (provenance, placement, representation).
    excluded: u64 = 0,
    /// SET/BAG attributes.
    unordered: u64 = 0,
    /// Attributes whose declared type is a length measure (or a list of them).
    length: u64 = 0,
    attribute_count: u16 = 0,
    owner_history: u16 = none16,
    placement: u16 = none16,
    representation: u16 = none16,
    attachment_target: u16 = none16,
    /// IfcMeasureWithUnit.ValueComponent or ConversionOffset.
    unit_decimal: u16 = none16,
};

pub const none16: u16 = std.math.maxInt(u16);
/// IfcProject.RepresentationContexts, including its inverse coordinate operations.
pub const project_contexts = 7;

pub const TypeTable = struct {
    schema: Schema,
    infos: []TypeInfo,
    /// Named type IDs; null when the release lacks the type.
    ids: Ids,

    pub const Ids = struct {
        root: ?u16,
        product: ?u16,
        project: ?u16,
        local_placement: ?u16,
        axis3d: ?u16,
        axis2d: ?u16,
        cartesian_point: ?u16,
        direction: ?u16,
        unit_assignment: ?u16,
        si_unit: ?u16,
        conversion_unit: ?u16,
        conversion_offset_unit: ?u16,
        context_unit: ?u16,
        derived_unit: ?u16,
        derived_element: ?u16,
        measure_with_unit: ?u16,
        geometric_context: ?u16,
        geometric_subcontext: ?u16,
        rel_properties: ?u16,
        rel_type: ?u16,
        rel_contained: ?u16,
        rel_aggregates: ?u16,
        rel_nests: ?u16,
        rel_material: ?u16,
        rel_classification: ?u16,
        rel_group: ?u16,
        rel_voids: ?u16,
        rel_fills: ?u16,
        rel_boundary: ?u16,
        space: ?u16,
        external_spatial_element: ?u16,
        rel_ports: ?u16,
        rel_port_element: ?u16,
        port: ?u16,
        element: ?u16,
        virtual_element: ?u16,
        opening_element: ?u16,
        property_set: ?u16,
        element_quantity: ?u16,
        single_value: ?u16,
        complex_property: ?u16,
        complex_quantity: ?u16,
        grid_placement: ?u16,
    };

    pub fn init(a: std.mem.Allocator, schema: Schema) !TypeTable {
        const count = schema.entityCount();
        const infos = try a.alloc(TypeInfo, count);
        @memset(infos, .{});
        const s = schema;
        const ids: Ids = .{
            .root = s.entityIndex("IFCROOT"),
            .product = s.entityIndex("IFCPRODUCT"),
            .project = s.entityIndex("IFCPROJECT"),
            .local_placement = s.entityIndex("IFCLOCALPLACEMENT"),
            .axis3d = s.entityIndex("IFCAXIS2PLACEMENT3D"),
            .axis2d = s.entityIndex("IFCAXIS2PLACEMENT2D"),
            .cartesian_point = s.entityIndex("IFCCARTESIANPOINT"),
            .direction = s.entityIndex("IFCDIRECTION"),
            .unit_assignment = s.entityIndex("IFCUNITASSIGNMENT"),
            .si_unit = s.entityIndex("IFCSIUNIT"),
            .conversion_unit = s.entityIndex("IFCCONVERSIONBASEDUNIT"),
            .conversion_offset_unit = s.entityIndex("IFCCONVERSIONBASEDUNITWITHOFFSET"),
            .context_unit = s.entityIndex("IFCCONTEXTDEPENDENTUNIT"),
            .derived_unit = s.entityIndex("IFCDERIVEDUNIT"),
            .derived_element = s.entityIndex("IFCDERIVEDUNITELEMENT"),
            .measure_with_unit = s.entityIndex("IFCMEASUREWITHUNIT"),
            .geometric_context = s.entityIndex("IFCGEOMETRICREPRESENTATIONCONTEXT"),
            .geometric_subcontext = s.entityIndex("IFCGEOMETRICREPRESENTATIONSUBCONTEXT"),
            .rel_properties = s.entityIndex("IFCRELDEFINESBYPROPERTIES"),
            .rel_type = s.entityIndex("IFCRELDEFINESBYTYPE"),
            .rel_contained = s.entityIndex("IFCRELCONTAINEDINSPATIALSTRUCTURE"),
            .rel_aggregates = s.entityIndex("IFCRELAGGREGATES"),
            .rel_nests = s.entityIndex("IFCRELNESTS"),
            .rel_material = s.entityIndex("IFCRELASSOCIATESMATERIAL"),
            .rel_classification = s.entityIndex("IFCRELASSOCIATESCLASSIFICATION"),
            .rel_group = s.entityIndex("IFCRELASSIGNSTOGROUP"),
            .rel_voids = s.entityIndex("IFCRELVOIDSELEMENT"),
            .rel_fills = s.entityIndex("IFCRELFILLSELEMENT"),
            .rel_boundary = s.entityIndex("IFCRELSPACEBOUNDARY"),
            .space = s.entityIndex("IFCSPACE"),
            .external_spatial_element = s.entityIndex("IFCEXTERNALSPATIALELEMENT"),
            .rel_ports = s.entityIndex("IFCRELCONNECTSPORTS"),
            .rel_port_element = s.entityIndex("IFCRELCONNECTSPORTTOELEMENT"),
            .port = s.entityIndex("IFCPORT"),
            .element = s.entityIndex("IFCELEMENT"),
            .virtual_element = s.entityIndex("IFCVIRTUALELEMENT"),
            .opening_element = s.entityIndex("IFCOPENINGELEMENT"),
            .property_set = s.entityIndex("IFCPROPERTYSET"),
            .element_quantity = s.entityIndex("IFCELEMENTQUANTITY"),
            .single_value = s.entityIndex("IFCPROPERTYSINGLEVALUE"),
            .complex_property = s.entityIndex("IFCCOMPLEXPROPERTY"),
            .complex_quantity = s.entityIndex("IFCPHYSICALCOMPLEXQUANTITY"),
            .grid_placement = s.entityIndex("IFCGRIDPLACEMENT"),
        };
        const Family = struct { name: []const u8, field: []const u8 };
        const families = [_]Family{
            .{ .name = "IFCMATERIALPROPERTIES", .field = "inverse_properties" },
            .{ .name = "IFCPROFILEPROPERTIES", .field = "inverse_properties" },
            .{ .name = "IFCSTYLEDITEM", .field = "inverse_presentation" },
            .{ .name = "IFCPRESENTATIONLAYERASSIGNMENT", .field = "inverse_presentation" },
            .{ .name = "IFCCOORDINATEOPERATION", .field = "coordinate_operation" },
            .{ .name = "IFCROOT", .field = "root" },
            .{ .name = "IFCPRODUCT", .field = "product" },
            .{ .name = "IFCTYPEOBJECT", .field = "type_object" },
            .{ .name = "IFCTYPEPRODUCT", .field = "type_product" },
            .{ .name = "IFCRELATIONSHIP", .field = "relationship" },
            .{ .name = "IFCPROPERTYSET", .field = "property_set" },
            .{ .name = "IFCELEMENTQUANTITY", .field = "element_quantity" },
            .{ .name = "IFCPROPERTYSETDEFINITION", .field = "pset_definition" },
            .{ .name = "IFCTOPOLOGICALREPRESENTATIONITEM", .field = "topological" },
            .{ .name = "IFCOWNERHISTORY", .field = "owner_history" },
            .{ .name = "IFCOBJECTPLACEMENT", .field = "object_placement" },
            .{ .name = "IFCLOCALPLACEMENT", .field = "local_placement" },
            .{ .name = "IFCPROPERTY", .field = "property" },
            .{ .name = "IFCPHYSICALQUANTITY", .field = "quantity" },
            .{ .name = "IFCCOMPLEXPROPERTY", .field = "complex_property" },
            .{ .name = "IFCPHYSICALCOMPLEXQUANTITY", .field = "complex_quantity" },
            .{ .name = "IFCPROPERTYSINGLEVALUE", .field = "single_value" },
            .{ .name = "IFCPROJECT", .field = "project" },
            .{ .name = "IFCUNITASSIGNMENT", .field = "unit_assignment" },
            .{ .name = "IFCREPRESENTATIONCONTEXT", .field = "representation_context" },
        };
        const context_families = [_][]const u8{
            "IFCPROJECT",             "IFCCONTEXT",                   "IFCUNITASSIGNMENT",       "IFCNAMEDUNIT",    "IFCDERIVEDUNIT",
            "IFCDERIVEDUNITELEMENT",  "IFCMEASUREWITHUNIT",           "IFCDIMENSIONALEXPONENTS", "IFCMONETARYUNIT", "IFCREPRESENTATIONCONTEXT",
            "IFCCOORDINATEOPERATION", "IFCCOORDINATEREFERENCESYSTEM",
        };
        var family_ids: [families.len]?u16 = undefined;
        inline for (families, 0..) |family, i| family_ids[i] = s.entityIndex(family.name);
        var context_ids: [context_families.len]?u16 = undefined;
        for (context_families, 0..) |family_name, i| context_ids[i] = s.entityIndex(family_name);
        for (infos, 0..) |*info, raw| {
            const t: u16 = @intCast(raw);
            inline for (families, 0..) |family, i| {
                if (family_ids[i]) |f| if (s.isA(t, f)) {
                    @field(info.flags, family.field) = true;
                };
            }
            for (context_ids) |maybe| if (maybe) |f| if (s.isA(t, f)) {
                info.flags.global_context = true;
            };
            const n = s.totalAttributeCount(t);
            info.attribute_count = n;
            if (ids.measure_with_unit) |id| if (s.isA(t, id)) {
                info.unit_decimal = 0;
            };
            if (ids.conversion_offset_unit) |id| if (s.isA(t, id)) {
                info.unit_decimal = 4;
            };
            for (0..@min(n, 64)) |index| {
                const i: u16 = @intCast(index);
                const bit = @as(u64, 1) << @intCast(index);
                switch (s.attributeAggregateAt(t, i)) {
                    .set, .bag => info.unordered |= bit,
                    else => {},
                }
                if (s.attributeTypeNameAt(t, i)) |declared| {
                    if (std.mem.indexOf(u8, declared, "LengthMeasure") != null) info.length |= bit;
                }
            }
            if (info.flags.inverse_properties) {
                info.attachment_target = s.attrIndex(t, "Material") orelse s.attrIndex(t, "ProfileDefinition") orelse none16;
            } else if (info.flags.inverse_presentation) {
                info.attachment_target = s.attrIndex(t, "Item") orelse s.attrIndex(t, "AssignedItems") orelse none16;
            }
            if (info.flags.root) {
                if (s.attrIndex(t, "OwnerHistory")) |i| info.owner_history = i;
            }
            if (info.flags.product) {
                if (s.attrIndex(t, "ObjectPlacement")) |i| info.placement = i;
                if (s.attrIndex(t, "Representation")) |i| info.representation = i;
            }
            if (info.flags.type_product) {
                if (s.attrIndex(t, "RepresentationMaps")) |i| info.representation = i;
            }
            for ([_]u16{ info.owner_history, info.placement, info.representation }) |i| {
                if (i != none16 and i < 64) info.excluded |= @as(u64, 1) << @intCast(i);
            }
        }
        return .{ .schema = schema, .infos = infos, .ids = ids };
    }

    pub fn deinit(self: *TypeTable, a: std.mem.Allocator) void {
        a.free(self.infos);
        self.* = undefined;
    }

    pub fn of(self: *const TypeTable, t: u16) TypeInfo {
        return if (t < self.infos.len) self.infos[t] else .{};
    }
    pub fn flagsOf(self: *const TypeTable, t: u16) TypeFlags {
        return self.of(t).flags;
    }
    pub fn typeName(self: *const TypeTable, t: u16) []const u8 {
        return self.schema.entityName(t);
    }
    pub fn is(self: *const TypeTable, t: u16, maybe: ?u16) bool {
        const want = maybe orelse return false;
        return self.schema.isA(t, want);
    }
};

// ---------------------------------------------------------------------------
// Shared work accounting

/// Work charged by both sides; each side's evidence may run on its own
/// thread (native), so the counter is atomic there. Single-threaded
/// targets (wasm32, which lacks 64-bit atomics) use a plain counter.
pub const Work = struct {
    used: if (builtin.single_threaded) u64 else std.atomic.Value(u64) = if (builtin.single_threaded) 0 else .init(0),
    limit: u64 = 0,
    cancellation: ?*const std.atomic.Value(u32) = null,
    control: ?polling.Control = null,
    /// Fault injection: cancel once this much work is charged (0 = never).
    cancel_at: u64 = 0,

    pub fn charge(self: *Work, n: u64, borrow: *const pin.Borrow) !void {
        const before = if (comptime builtin.single_threaded) blk: {
            const value = self.used;
            self.used += n;
            break :blk value;
        } else self.used.fetchAdd(n, .monotonic);
        const after = before + n;
        if (self.limit != 0 and after > self.limit) return error.WorkLimit;
        if (self.cancel_at != 0 and after >= self.cancel_at) return error.Cancelled;
        try self.checkNow(borrow);
    }

    pub fn total(self: *const Work) u64 {
        return if (comptime builtin.single_threaded) self.used else self.used.load(.monotonic);
    }

    pub fn checkNow(self: *const Work, borrow: *const pin.Borrow) !void {
        if (self.control) |control| return control.check(.hashing, @intCast(@min(self.total(), std.math.maxInt(usize))));
        try borrow.check();
        if (self.cancellation) |token| if (token.load(.acquire) != 0) return error.Cancelled;
    }
};

/// GUID keys duplicated on either side (from the root join).
pub const GuidSet = std.HashMapUnmanaged([22]u8, void, struct {
    pub fn hash(_: @This(), key: [22]u8) u64 {
        return std.hash.Wyhash.hash(0, &key);
    }
    pub fn eql(_: @This(), x: [22]u8, y: [22]u8) bool {
        return std.mem.eql(u8, &x, &y);
    }
}, std.hash_map.default_max_load_percentage);

pub const GuidRead = struct {
    text: []const u8,
    valid: bool,
};

// Rotating stack-independent slots so two simultaneous `readGuid` calls
// (e.g. left and right root comparisons) keep independent decoded slices
// without heap allocation or changing `GuidRead`'s borrowed layout.
threadlocal var decoded_guid_slots: [4][22]u8 = undefined;
threadlocal var decoded_guid_slot_next: usize = 0;

pub fn readGuid(borrow: *const pin.Borrow, row: pin.Row) GuidRead {
    const record = borrow.record(row);
    const start = records.argumentListStart(record) orelse return .{ .text = "", .valid = false };
    const tail = record[start..];
    if (tail.len >= 25 and tail[0] == '\'' and tail[23] == '\'' and (tail[24] == ',' or tail[24] == ')') and types.validGuid(tail[1..23])) {
        return .{ .text = tail[1..23], .valid = true };
    }
    var fields = records.AttrIterator{ .record = record, .pos = start };
    const raw = fields.next() orelse return .{ .text = "", .valid = false };
    const value = lazy.scan(raw) orelse return .{ .text = "", .valid = false };
    if (value.kind != .string) return .{ .text = value.text, .valid = false };
    if (!step_string.needsDecoding(value.payload)) {
        return .{ .text = value.payload, .valid = types.validGuid(value.payload) };
    }
    const slot_idx = decoded_guid_slot_next & 3;
    decoded_guid_slot_next +%= 1;
    const decoded = step_string.decodeStringPayloadBounded(value.payload, &decoded_guid_slots[slot_idx]) catch {
        return .{ .text = value.payload, .valid = false };
    };
    return .{ .text = decoded, .valid = types.validGuid(decoded) };
}

// ---------------------------------------------------------------------------
// Per-side evidence

pub const Stats = struct {
    nodes_hashed: u64 = 0,
    memo_hits: u64 = 0,
    memo_entries: u64 = 0,
    /// Memo insertions refused at the entry cap (recomputed on reuse).
    memo_refused: u64 = 0,
    scope_hits: u64 = 0,
    /// Distinct base-store rows canonicalised into any digest, inline leaves
    /// included.
    base_rows_hashed: u64 = 0,
    /// Appended or replaced rows canonicalised, inline leaves included.
    edited_rows_hashed: u64 = 0,
    cycles: u64 = 0,
    ties: u64 = 0,
    dangling: u64 = 0,
    over_budget: u64 = 0,
};

pub const Part = enum(u8) { attributes = 1, representation = 2, provenance = 3 };

const not_found: u32 = std.math.maxInt(u32);

const NodeResult = struct {
    digest: Digest,
    /// Height of a certified single-holder topology tree, if all its
    /// non-topological targets are leaves.
    clean_height: ?u32 = null,
    /// Shallowest stack depth any back edge below this node reached.
    low: u32 = not_found,
    /// Back edge into the active path at this stack depth.
    back: ?u32 = null,
};

const Acc = struct {
    flags: Flags = .{},
    low: u32 = not_found,
    /// References encoded directly by this node (0 for a leaf).
    refs: u32 = 0,
    /// The node being encoded is topological: topological children are
    /// part of its sharing-free structure, not new scopes.
    in_topology: bool = false,
    clean_height: ?u32 = null,
};

pub const ScopeReuse = struct {
    multiple: std.DynamicBitSetUnmanaged = .{},
    entries: std.AutoHashMapUnmanaged(u32, Entry) = .empty,

    const Entry = struct { digest: Digest, height: u32 };
    const max_entries = 65_536;

    pub fn deinit(self: *ScopeReuse, a: std.mem.Allocator) void {
        self.multiple.deinit(a);
        self.entries.deinit(a);
    }

    pub fn bytes(self: *const ScopeReuse) u64 {
        const bits: u64 = self.multiple.bit_length;
        // The holder census allocates a second, equally sized "seen" bitset.
        // Each DynamicBitSet allocation includes one word for its length.
        const census_bytes = if (bits == 0) 0 else 2 * ((bits + @bitSizeOf(usize) - 1) / @bitSizeOf(usize) + 1) * @sizeOf(usize);
        return census_bytes + self.entries.capacity() * (@sizeOf(u32) + @sizeOf(Entry) + 1);
    }
};

/// A row met beyond `limits.depth`: computed again from depth 0 and kept,
/// so digests never depend on the depth at which a row is reached.
const Deferral = struct {
    slot: u32,
    /// The innermost topology scope root (its labelled DFS or a tracked row
    /// ran too deep), rather than a plain row.
    scope: bool,
    /// The deferral happened under the same-base shortcut.
    fast: bool,

    fn key(self: Deferral) u64 {
        return @as(u64, self.slot) | (@as(u64, @intFromBool(self.scope)) << 32);
    }
};

// A shared table for node and scope digests avoids two separate capacity
// round-ups. Higher occupancy also keeps the full comparison scratch small.
const DigestMemo = std.HashMapUnmanaged(u64, Digest, std.hash_map.AutoContext(u64), 90);

const Memos = struct {
    nodes: DigestMemo = .empty,
    /// Rows (and scope roots, bit 32) computed from depth 0 after a deferral.
    deep: std.AutoHashMapUnmanaged(u64, Digest) = .empty,

    fn deinit(self: *Memos, a: std.mem.Allocator) void {
        self.nodes.deinit(a);
        self.deep.deinit(a);
    }
};

const max_encoding_bytes = 256 << 10;
const max_tape_bytes = 2 << 20;
const max_tokens = max_tape_bytes / @sizeOf(Token);

/// Grow without the normal ArrayList capacity rounding past the limit.
fn growBounded(comptime T: type, list: *std.ArrayList(T), a: std.mem.Allocator, needed: usize, limit: usize) !void {
    std.debug.assert(needed <= limit);
    if (needed <= list.capacity) return;
    const grown = @max(64, list.capacity + list.capacity / 2);
    try list.ensureTotalCapacityPrecise(a, @min(limit, @max(needed, grown)));
}

/// Each digest owns one suffix of a shared encoding buffer. Oversized
/// encodings flush their suffix into SHA-256, leaving the parent intact.
const Encoder = struct {
    bytes: *std.ArrayList(u8),
    allocator: std.mem.Allocator,
    control: polling.Control,
    start: usize,
    streaming: bool = false,
    sha: Sha256 = undefined,

    fn init(self: *Evidence) Encoder {
        return .{
            .bytes = &self.encoding,
            .allocator = self.allocator,
            .start = self.encoding.items.len,
            .control = self.work.control orelse .{ .cancellation = self.work.cancellation },
        };
    }

    fn deinit(self: *Encoder) void {
        self.bytes.items.len = self.start;
    }

    fn stream(self: *Encoder) !void {
        if (self.streaming) return;
        self.sha = Sha256.init(.{});
        try self.update(self.bytes.items[self.start..]);
        self.bytes.items.len = self.start;
        self.streaming = true;
    }

    inline fn reserve(self: *Encoder, n: usize) !?[]u8 {
        if (self.streaming) return null;
        if (n <= self.bytes.capacity - self.bytes.items.len) {
            return self.bytes.addManyAsSliceAssumeCapacity(n);
        }
        return self.reserveMore(n);
    }

    noinline fn reserveMore(self: *Encoder, n: usize) !?[]u8 {
        if (n <= max_encoding_bytes - self.bytes.items.len) {
            if (growBounded(u8, self.bytes, self.allocator, self.bytes.items.len + n, max_encoding_bytes)) |_| {
                return self.bytes.addManyAsSliceAssumeCapacity(n);
            } else |_| {}
        }
        try self.stream();
        return null;
    }

    noinline fn update(self: *Encoder, bytes: []const u8) !void {
        if (bytes.len <= polling.bytes_per_check) self.sha.update(bytes) else try self.control.update(&self.sha, .hashing, bytes);
    }

    inline fn append(self: *Encoder, bytes: []const u8) !void {
        if (try self.reserve(bytes.len)) |out| {
            @memcpy(out, bytes);
        } else try self.update(bytes);
    }

    fn int(self: *Encoder, comptime T: type, value: T) !void {
        var bytes: [@sizeOf(T)]u8 = undefined;
        std.mem.writeInt(T, &bytes, value, .little);
        try self.append(&bytes);
    }

    fn unitNumber(self: *Encoder, text: []const u8) !void {
        const p = Decimal.parts(text) orelse {
            try self.taggedInt('v', u32, @intCast(text.len));
            return self.append(text);
        };
        try self.taggedInt('d', u8, @intFromBool(p.negative));
        try self.int(i32, p.exponent);
        try self.int(u32, @intCast(p.high.len + p.low.len));
        try self.append(p.high);
        try self.append(p.low);
    }

    inline fn taggedInt(self: *Encoder, tag: u8, comptime T: type, value: T) !void {
        var spill: [1 + @sizeOf(T)]u8 = undefined;
        const out = (try self.reserve(spill.len)) orelse &spill;
        out[0] = tag;
        std.mem.writeInt(T, out[1..][0..@sizeOf(T)], value, .little);
        if (self.streaming) try self.update(&spill);
    }

    inline fn taggedBytes(self: *Encoder, tag: u8, value: []const u8) !void {
        if (try self.reserve(1 + value.len)) |out| {
            out[0] = tag;
            @memcpy(out[1..], value);
        } else {
            try self.update(&.{tag});
            try self.update(value);
        }
    }

    fn nodeHeader(self: *Encoder, name: []const u8, count: u32) !void {
        if (try self.reserve(7 + name.len)) |header| {
            header[0] = 'E';
            std.mem.writeInt(u16, header[1..3], @intCast(name.len), .little);
            @memcpy(header[3..][0..name.len], name);
            std.mem.writeInt(u32, header[3 + name.len ..][0..4], count, .little);
        } else {
            try self.taggedInt('E', u16, @intCast(name.len));
            try self.append(name);
            try self.int(u32, count);
        }
    }

    fn upper(self: *Encoder, value: []const u8) !void {
        if (try self.reserve(value.len)) |out| {
            for (out, value, 0..) |*dest, byte, offset| {
                if (offset != 0 and offset % polling.bytes_per_check == 0) try self.control.check(.hashing, offset);
                dest.* = std.ascii.toUpper(byte);
            }
        } else {
            var buffer: [128]u8 = undefined;
            var rest = value;
            while (rest.len != 0) {
                const offset = value.len - rest.len;
                if (offset % polling.bytes_per_check == 0) try self.control.check(.hashing, offset);
                const n = @min(rest.len, buffer.len);
                for (buffer[0..n], rest[0..n]) |*dest, byte| dest.* = std.ascii.toUpper(byte);
                self.sha.update(buffer[0..n]);
                rest = rest[n..];
            }
        }
    }

    fn digest(self: *Encoder) ![32]u8 {
        if (self.streaming) return self.sha.finalResult();
        const bytes = self.bytes.items[self.start..];
        if (bytes.len > polling.bytes_per_check) return self.control.digest(.hashing, bytes);
        var out: [32]u8 = undefined;
        Sha256.hash(bytes, &out, .{});
        return out;
    }
};

const Tape = struct {
    start: usize,
    attributes: u32,
    references: bool,
};

/// At most 2 MiB per side. Oversize leaves go straight to the encoder.
const Leaf = struct {
    slot: u32 = not_found,
    len: u8 = 0,
    bytes: [59]u8 = undefined,
};

const Token = union(enum) {
    omitted,
    asterisk,
    integer: i64,
    real: f64,
    string: []const u8,
    binary: []const u8,
    enum_: []const u8,
    keyword: []const u8,
    ref_: u64,
    invalid_value,
    l_paren,
    r_paren,
    comma,

    /// Consume the common delimiters and references directly. The STEP
    /// tokenizer handles trivia and the remaining lexical forms.
    fn next(scanner: *step.LazyTokenizer) ?Token {
        scanner.skipTrivia() catch return null;
        const c = scanner.peek();
        switch (c) {
            '(', ')', ',', '$', '*' => {
                scanner.pos += 1;
                return switch (c) {
                    '(' => .l_paren,
                    ')' => .r_paren,
                    ',' => .comma,
                    '$' => .omitted,
                    '*' => .asterisk,
                    else => unreachable,
                };
            },
            '#' => {
                const text = scanner.buf;
                const start = scanner.pos + 1;
                var pos = start;
                var id: u32 = 0;
                const short_end = @min(text.len, start + 9);
                while (pos < short_end and step.isDigit(text[pos])) : (pos += 1) id = id * 10 + (text[pos] - '0');
                if (pos == start) return null;
                if (pos < text.len and step.isDigit(text[pos])) {
                    const tail = pos + step.digitRunLen(text, pos);
                    scanner.pos = tail;
                    return if (step.parseU64Decimal(text[start..tail])) |wide| .{ .ref_ = wide } else .invalid_value;
                }
                scanner.pos = pos;
                return .{ .ref_ = id };
            },
            '+', '-', '0'...'9' => if (simpleNumber(scanner)) |number| return number,
            else => {},
        }
        return switch (scanner.next() catch return null) {
            .integer => |text| if (step.parseI64Decimal(text)) |n| .{ .integer = n } else .invalid_value,
            .real => |text| if (step.parseFiniteF64(text)) |n| .{ .real = n } else .invalid_value,
            .string => |text| .{ .string = text },
            .binary => |text| .{ .binary = text },
            .enum_ => |text| .{ .enum_ = text },
            .keyword => |text| .{ .keyword = text },
            else => null,
        };
    }

    /// For a short decimal without an exponent, both operands are exact in
    /// f64, so the one division gives the same rounding as STEP's parser.
    fn simpleNumber(scanner: *step.LazyTokenizer) ?Token {
        const text = scanner.buf;
        var pos = scanner.pos;
        const negative = text[pos] == '-';
        if (negative or text[pos] == '+') pos += 1;
        const digits = pos;
        var mantissa: u64 = 0;
        while (pos < text.len and step.isDigit(text[pos])) : (pos += 1) {
            if (pos - digits == 15) return null;
            mantissa = mantissa * 10 + (text[pos] - '0');
        }
        if (pos == digits) return null;
        if (pos < text.len and text[pos] == '.') {
            const budget = 15 - (pos - digits);
            pos += 1;
            const fraction = pos;
            while (pos < text.len and step.isDigit(text[pos])) : (pos += 1) {
                if (pos - fraction == budget) return null;
                mantissa = mantissa * 10 + (text[pos] - '0');
            }
            if (pos < text.len and (text[pos] == 'e' or text[pos] == 'E')) return null;
            scanner.pos = pos;
            const powers: [16]f64 = .{ 1, 1e1, 1e2, 1e3, 1e4, 1e5, 1e6, 1e7, 1e8, 1e9, 1e10, 1e11, 1e12, 1e13, 1e14, 1e15 };
            const number = @as(f64, @floatFromInt(mantissa)) / powers[pos - fraction];
            return .{ .real = if (negative) -number else number };
        }
        if (pos < text.len and (text[pos] == 'e' or text[pos] == 'E')) return null;
        scanner.pos = pos;
        const number: i64 = @intCast(mantissa);
        return .{ .integer = if (negative) -number else number };
    }
};

/// One active outer scope, cleared by word so a small scope touches only
/// the part of the column it visited. Nested scopes use their own maps.
const ScopeVisited = struct {
    words: []usize = &.{},
    touched: std.ArrayList(u32) = .empty,

    fn seen(self: *ScopeVisited, a: std.mem.Allocator, bound: u32, slot: u32) !bool {
        const bits = @bitSizeOf(usize);
        if (self.words.len == 0) {
            self.words = try a.alloc(usize, std.math.divCeil(usize, bound, bits) catch unreachable);
            @memset(self.words, 0);
        }
        const index = slot / bits;
        const word = &self.words[index];
        const bit = @as(usize, 1) << @as(std.math.Log2Int(usize), @truncate(slot));
        if (word.* & bit != 0) return true;
        if (word.* == 0) try self.touched.append(a, index);
        word.* |= bit;
        return false;
    }

    fn clear(self: *ScopeVisited, work: *const Work, borrow: *const pin.Borrow) !void {
        for (self.touched.items, 0..) |index, i| {
            if (i % polling.rows_per_check == 0) try work.checkNow(borrow);
            self.words[index] = 0;
        }
        self.touched.clearRetainingCapacity();
    }
};

pub const Attachments = @import("attachments.zig").Attachments;

pub const Evidence = struct {
    attachments: *const Attachments = &.{},
    borrow: *const pin.Borrow,
    table: *const TypeTable,
    allocator: std.mem.Allocator,
    work: *Work,
    duplicates: *const GuidSet,
    limits: struct { memo_entries: u32, depth: u32 },
    /// [0]: the full encoding. [1]: the same-base shortcut encoding, where
    /// unmarked base rows are `B` stand-ins. The two never share entries.
    memos: [2]Memos = .{ .{}, .{} },
    /// The active DFS path (slot, depth) and its membership bits.
    path: std.ArrayList([2]u32) = .empty,
    on_path: std.DynamicBitSetUnmanaged = .{},
    /// Same-base fast path: IDs the upward walk marked (see the module comment).
    marked: ?*const std.AutoHashMapUnmanaged(u64, void) = null,
    /// Set only inside `fastRootDigest`: the `B` shortcut applies.
    shortcut: bool = false,
    /// Topology scopes entered, innermost last. Each scope's sharing-free
    /// pass records its own topological rows, so a nested scope never sees
    /// the rows of the scope that contains it.
    scope_level: u32 = 0,
    scope_visited: ScopeVisited = .{},
    scope_sets: std.ArrayList(std.AutoHashMapUnmanaged(u32, void)) = .empty,
    scope_roots: std.ArrayList(u32) = .empty,
    /// The innermost scope's sharing-free pass is running.
    scope_active: bool = false,
    scope_repeat: bool = false,
    scope_depth: u32 = 0,
    /// Set only while the engine hashes the two sides of one pair in order.
    scope_reuse: ?*ScopeReuse = null,
    reuse_from: bool = false,
    deferred: Deferral = undefined,
    hashed: std.DynamicBitSetUnmanaged = .{},
    /// Rows hashed once already: a second visit proves sharing and memoises.
    seen: std.DynamicBitSetUnmanaged = .{},
    /// Root attributes recur along property routes in a head sweep.
    head_attributes: ?std.AutoHashMapUnmanaged(u32, Digest) = null,
    base_rows: u32,
    scratch: std.ArrayList(u8) = .empty,
    encoding: std.ArrayList(u8) = .empty,
    set_members: std.ArrayList([32]u8) = .empty,
    tokens: std.ArrayList(Token) = .empty,
    /// Null before the first leaf lookup. Empty after a refused allocation.
    leaves: ?[]Leaf = null,
    resolver: Resolver = .{},
    stats: Stats = .{},

    pub fn init(a: std.mem.Allocator, borrow: *const pin.Borrow, table: *const TypeTable, work: *Work, duplicates: *const GuidSet, memo_entries: u32, depth: u32) !Evidence {
        const base_rows: u32 = if (borrow.snapshot.overlay()) |o| o.base_rows else @intCast(borrow.snapshot.reader.file.count());
        var hashed = try std.DynamicBitSetUnmanaged.initEmpty(a, borrow.slotBound());
        errdefer hashed.deinit(a);
        var seen = try std.DynamicBitSetUnmanaged.initEmpty(a, borrow.slotBound());
        errdefer seen.deinit(a);
        return .{
            .borrow = borrow,
            .table = table,
            .allocator = a,
            .work = work,
            .duplicates = duplicates,
            .limits = .{ .memo_entries = memo_entries, .depth = depth },
            .hashed = hashed,
            .seen = seen,
            .on_path = try std.DynamicBitSetUnmanaged.initEmpty(a, borrow.slotBound()),
            .base_rows = base_rows,
        };
    }

    pub fn deinit(self: *Evidence) void {
        const a = self.allocator;
        for (&self.memos) |*m| m.deinit(a);
        self.path.deinit(a);
        self.on_path.deinit(a);
        a.free(self.scope_visited.words);
        self.scope_visited.touched.deinit(a);
        for (self.scope_sets.items) |*set| set.deinit(a);
        self.scope_sets.deinit(a);
        self.scope_roots.deinit(a);
        self.hashed.deinit(a);
        self.seen.deinit(a);
        if (self.head_attributes) |*memo| memo.deinit(a);
        self.scratch.deinit(a);
        self.encoding.deinit(a);
        self.set_members.deinit(a);
        self.tokens.deinit(a);
        if (self.leaves) |leaves| a.free(leaves);
        self.* = undefined;
    }

    pub fn memoBytes(self: *const Evidence) u64 {
        var entries: u64 = 0;
        for (self.memos) |m| entries += m.nodes.capacity() + m.deep.capacity();
        const leaf_bytes = if (self.leaves) |leaves| leaves.len * @sizeOf(Leaf) else 0;
        const root_bytes = if (self.head_attributes) |memo| @as(u64, memo.capacity()) * (@sizeOf(u32) + @sizeOf(Digest) + 1) else 0;
        return entries * (@sizeOf(u64) + @sizeOf(Digest) + 1) + root_bytes + self.hashed.bit_length / 4 + leaf_bytes +
            self.encoding.capacity + self.tokens.capacity * @sizeOf(Token) + self.set_members.capacity * @sizeOf([32]u8) +
            self.scope_visited.words.len * @sizeOf(usize) + self.scope_visited.touched.capacity * @sizeOf(u32);
    }

    fn memoCount(self: *const Evidence) u64 {
        return self.memos[0].nodes.count() + self.memos[1].nodes.count();
    }

    fn noteHashed(self: *Evidence, slot: u32) void {
        if (slot >= self.hashed.bit_length or self.hashed.isSet(slot)) return;
        self.hashed.set(slot);
        if (slot < self.base_rows and !edited(self.borrow, slot)) self.stats.base_rows_hashed += 1 else self.stats.edited_rows_hashed += 1;
    }

    // -----------------------------------------------------------------------
    // Entry points. Each one runs to completion: a row met beyond the depth
    // bound is computed from depth 0, kept, and the entry point starts again.

    /// Digest of one root's evidence part. `limit` bounds the attributes
    /// part to the attributes shared with a retyped counterpart.
    pub fn rootDigest(self: *Evidence, row: pin.Row, part: Part, limit: ?u16) !Digest {
        if (part == .attributes and limit == null) if (self.head_attributes) |*memo| {
            if (memo.get(row.slot)) |digest| {
                try self.work.checkNow(self.borrow);
                self.stats.memo_hits += 1;
                return digest;
            }
            const digest = try self.settle(rootDigestAt, .{ self, row, part, limit });
            if (memo.count() < @min(self.limits.memo_entries, 8192)) {
                try memo.put(self.allocator, row.slot, digest);
                self.stats.memo_entries += 1;
            }
            return digest;
        };
        return self.settle(rootDigestAt, .{ self, row, part, limit });
    }

    /// `rootDigest` under the same-base shortcut, when the walk marks are
    /// set. Equal results are equal content; differing results prove
    /// nothing and are recomputed with `rootDigest`.
    pub fn fastRootDigest(self: *Evidence, row: pin.Row, part: Part, limit: ?u16) !Digest {
        if (self.marked == null) return self.rootDigest(row, part, limit);
        const saved = self.shortcut;
        self.shortcut = self.marked != null;
        defer self.shortcut = saved;
        return self.settle(rootDigestAt, .{ self, row, part, limit });
    }

    /// Standalone node digest under the same-base shortcut, when the walk
    /// marks are set: equal results are equal full digests.
    pub fn fastNodeDigest(self: *Evidence, slot: u32) !Digest {
        const saved = self.shortcut;
        self.shortcut = self.marked != null;
        defer self.shortcut = saved;
        return self.settle(nodeDigestAt, .{ self, slot });
    }

    /// The row is the same base row on both sides with its whole subgraph
    /// (unmarked and unedited under the walk marks).
    pub fn standIn(self: *const Evidence, row: pin.Row) bool {
        const marked = self.marked orelse return false;
        return self.baseRow(row) and !marked.contains(row.id);
    }

    /// An unedited base row: the same text in every view of the store.
    pub fn baseRow(self: *const Evidence, row: pin.Row) bool {
        return row.slot < self.base_rows and !edited(self.borrow, row.slot);
    }

    /// Digest of one attribute's value (detail rows and retyped pairs).
    pub fn attributeDigest(self: *Evidence, row: pin.Row, index: u16) !Digest {
        return self.settle(attributeDigestAt, .{ self, row, index });
    }

    /// Digest of an arbitrary value (property values, unit declarations).
    pub fn valueDigest(self: *Evidence, value: lazy.Value) !Digest {
        return self.settle(valueDigestAt, .{ self, value });
    }

    /// Standalone digest of an anonymous row (sharing-free).
    pub fn nodeDigest(self: *Evidence, slot: u32) !Digest {
        return self.settle(nodeDigestAt, .{ self, slot });
    }

    /// Evidence of a reference target as a parent would encode it: a
    /// topology scope for identity-sensitive items, else the standalone digest.
    pub fn referenceDigest(self: *Evidence, slot: u32) !Digest {
        return self.settle(referenceDigestAt, .{ self, slot });
    }

    /// Labelled DFS over one topology scope (see the module comment).
    pub fn scopeDigest(self: *Evidence, row: pin.Row, depth: u32) !Digest {
        return self.settle(scopeDigestAt, .{ self, row, depth });
    }

    fn settle(self: *Evidence, comptime f: anytype, args: anytype) anyerror!Digest {
        defer self.trimEncodingScratch();
        while (true) {
            try self.work.checkNow(self.borrow);
            if (@call(.auto, f, args)) |digest| return digest else |err| {
                if (err != error.Deferred) return err;
                try self.deepen();
            }
        }
    }

    fn trimEncodingScratch(self: *Evidence) void {
        // An exceptionally wide tuple should not pin its tape and encoding
        // for the rest of the compare.
        const retain_bytes = 256 << 10;
        if (self.tokens.capacity > retain_bytes / @sizeOf(Token)) {
            self.tokens.deinit(self.allocator);
            self.tokens = .empty;
        }
        if (self.set_members.capacity > retain_bytes / @sizeOf([32]u8)) {
            self.set_members.deinit(self.allocator);
            self.set_members = .empty;
        }
    }

    /// Compute the deferred row (and any row it defers in turn) from depth 0
    /// and keep it. A deferral back into the pending stack cannot progress:
    /// that subgraph is deeper than the bound by itself, and it is kept as
    /// over budget.
    fn deepen(self: *Evidence) anyerror!void {
        var stack: std.ArrayList(Deferral) = .empty;
        defer stack.deinit(self.allocator);
        try stack.append(self.allocator, self.deferred);
        while (stack.items.len != 0) {
            try self.work.checkNow(self.borrow);
            const top = stack.items[stack.items.len - 1];
            const digest = self.computeDeep(top) catch |err| {
                if (err != error.Deferred) return err;
                const next = self.deferred;
                var looping = false;
                for (stack.items, 0..) |pending, i| {
                    if (i % polling.rows_per_check == 0) try self.work.checkNow(self.borrow);
                    if (pending.key() == next.key() and pending.fast == next.fast) looping = true;
                }
                if (looping) try self.keepDeep(next, overBudget()) else try stack.append(self.allocator, next);
                continue;
            };
            try self.keepDeep(top, digest);
            _ = stack.pop();
        }
    }

    fn computeDeep(self: *Evidence, d: Deferral) anyerror!Digest {
        const saved = self.shortcut;
        self.shortcut = d.fast;
        defer self.shortcut = saved;
        const row = self.borrow.rowAt(d.slot) orelse return dangling();
        // A digest with a back edge is relative to its DFS entry: only an
        // acyclic subgraph has one digest wherever it is reached.
        if (d.scope) {
            const digest = try self.scopeDigestAt(row, 0);
            return if (digest.flags.cycle) overBudget() else digest;
        }
        const result = try self.hashNode(row, 0, null);
        if (result.back != null or result.digest.flags.cycle) return overBudget();
        return result.digest;
    }

    fn keepDeep(self: *Evidence, d: Deferral, digest: Digest) !void {
        if (digest.flags.over_budget) self.stats.over_budget += 1;
        const memos = &self.memos[if (d.scope) 0 else @intFromBool(d.fast)];
        try memos.deep.put(self.allocator, d.key(), digest);
        self.stats.memo_entries += 1;
    }

    fn rootDigestAt(self: *Evidence, row: pin.Row, part: Part, limit: ?u16) anyerror!Digest {
        var encoder = Encoder.init(self);
        defer encoder.deinit();
        const h = &encoder;
        var acc: Acc = .{};
        try h.append(&.{ 'P', @backingInt(part) });
        self.noteHashed(row.slot);
        const info = self.table.of(row.type_id);
        switch (part) {
            .attributes => {
                const bound = limit orelse std.math.maxInt(u16);
                const record = self.borrow.record(row);
                const mark = self.tokens.items.len;
                defer self.tokens.items.len = mark;
                if (try self.tokenize(row, record)) |tape| {
                    var cursor = tape.start;
                    var index: u16 = 0;
                    while (index < bound and self.tokens.items[cursor] != .r_paren) : (index += 1) {
                        if (hasAttribute(info.excluded, index)) {
                            self.skipTokenValue(&cursor);
                        } else {
                            try h.taggedInt('A', u16, index);
                            try self.encodeTokenValue(h, &cursor, hasAttribute(info.unordered, index), 0, &acc);
                        }
                    }
                } else {
                    try h.stream();
                    var attributes = records.AttrIterator.init(record);
                    var index: u16 = 0;
                    while (attributes.next()) |raw| : (index += 1) {
                        if (index >= bound) break;
                        if (hasAttribute(info.excluded, index)) continue;
                        try h.taggedInt('A', u16, index);
                        try self.encodeAttribute(h, raw, info, index, 0, &acc);
                    }
                }
                if (info.flags.project and bound > project_contexts) try self.encodeAttachments(h, row.slot, &acc);
            },
            .representation, .provenance => {
                const index = if (part == .representation) info.representation else info.owner_history;
                if (index == none16) {
                    try h.append("$");
                } else if (self.borrow.attribute(row, index)) |raw| {
                    try self.encodeAttribute(h, raw, info, index, 0, &acc);
                } else try h.append("$");
            },
        }
        return .{ .bytes = try h.digest(), .flags = acc.flags };
    }

    /// Encode an inverse attachment with its anchor removed. The caller
    /// indexes the resulting payload under each actual target separately.
    pub fn attachmentDigest(self: *Evidence, row: pin.Row, anchor: u16) !Digest {
        return self.settle(attachmentDigestAt, .{ self, row, anchor });
    }

    fn attachmentDigestAt(self: *Evidence, row: pin.Row, anchor: u16) anyerror!Digest {
        var h = Encoder.init(self);
        defer h.deinit();
        var acc: Acc = .{};
        const info = self.table.of(row.type_id);
        try h.nodeHeader(self.table.typeName(row.type_id), self.borrow.attributeCount(row));
        var attributes = self.borrow.attributes(row);
        var index: u32 = 0;
        while (attributes.next()) |raw| : (index += 1) {
            if (index != anchor) try self.encodeAttribute(&h, raw, info, index, 0, &acc);
        }
        return .{ .bytes = try h.digest(), .flags = acc.flags };
    }

    fn attributeDigestAt(self: *Evidence, row: pin.Row, index: u16) anyerror!Digest {
        var encoder = Encoder.init(self);
        defer encoder.deinit();
        const h = &encoder;
        var acc: Acc = .{};
        const raw = self.borrow.attribute(row, index) orelse {
            try h.append("-");
            return .{ .bytes = try h.digest() };
        };
        const info = self.table.of(row.type_id);
        try self.encodeAttribute(h, raw, info, index, 0, &acc);
        if (info.flags.project and index == project_contexts) try self.encodeAttachments(h, row.slot, &acc);
        return .{ .bytes = try h.digest(), .flags = acc.flags };
    }

    fn valueDigestAt(self: *Evidence, value: lazy.Value) anyerror!Digest {
        var encoder = Encoder.init(self);
        defer encoder.deinit();
        const h = &encoder;
        var acc: Acc = .{};
        try self.encodeValue(h, value, false, false, 0, &acc);
        return .{ .bytes = try h.digest(), .flags = acc.flags };
    }

    fn nodeDigestAt(self: *Evidence, slot: u32) anyerror!Digest {
        const row = self.borrow.rowAt(slot) orelse return dangling();
        const result = try self.hashNode(row, 0, null);
        return result.digest;
    }

    fn referenceDigestAt(self: *Evidence, slot: u32) anyerror!Digest {
        const row = self.borrow.rowAt(slot) orelse return .{ .bytes = @splat(0), .flags = .{ .dangling = true } };
        if (self.table.flagsOf(row.type_id).topological) return self.scopeDigestAt(row, 0);
        return self.nodeDigestAt(slot);
    }

    fn encodeAttribute(self: *Evidence, h: *Encoder, raw: []const u8, info: TypeInfo, index: u32, depth: u32, acc: *Acc) !void {
        const value = lazy.scan(raw) orelse {
            try h.append("?");
            return;
        };
        try self.encodeValue(h, value, hasAttribute(info.unordered, index), index == info.unit_decimal, depth, acc);
    }

    /// Stage one record's tokens. Indexed STEP can contain malformed values
    /// with valid record boundaries. A failed grammar check happens before
    /// any references resolve, so the v1 best-effort value path can take over.
    fn tokenize(self: *Evidence, row: pin.Row, record: []const u8) !?Tape {
        // The tape keeps only f64 reals. Unit resolution needs the original
        // digits, both for property signatures and unresolved unit digests.
        if (self.table.of(row.type_id).unit_decimal != none16) return null;
        if (record.len > max_tape_bytes) return null;
        const start = records.argumentListStart(record) orelse return null;
        var scanner = step.LazyTokenizer.init(record[start..]);
        const mark = self.tokens.items.len;
        var complete = false;
        defer if (!complete) {
            self.tokens.items.len = mark;
        };
        var want: enum { first, value, delimiter, open } = .first;
        var nesting: usize = 0;
        var attributes: u32 = 0;
        var references = false;
        var scanned: usize = 0;
        while (true) : (scanned += 1) {
            if (self.work.control) |control| try control.rows(.hashing, scanned);
            if (self.tokens.items.len == max_tokens) return null;
            const token = Token.next(&scanner) orelse return null;
            switch (token) {
                .r_paren => {
                    if (want != .first and want != .delimiter) return null;
                    if (nesting == 0) {
                        scanner.skipTrivia() catch return null;
                        if (scanner.peek() != ';') return null;
                        if (want == .delimiter) attributes += 1;
                        if (!self.appendToken(token)) return null;
                        complete = true;
                        return .{ .start = mark, .attributes = attributes, .references = references };
                    }
                    nesting -= 1;
                    want = .delimiter;
                },
                .l_paren => {
                    if (want == .delimiter) return null;
                    const wrapper = want == .open;
                    nesting += 1;
                    want = .first;
                    if (wrapper) continue;
                },
                .comma => {
                    if (want != .delimiter) return null;
                    if (nesting == 0) attributes += 1;
                    want = .value;
                    continue;
                },
                .keyword => {
                    if (want != .first and want != .value) return null;
                    want = .open;
                },
                .omitted, .asterisk, .integer, .real, .string, .binary, .enum_, .ref_, .invalid_value => {
                    if (want != .first and want != .value) return null;
                    references = references or token == .ref_;
                    want = .delimiter;
                },
            }
            if (!self.appendToken(token)) return null;
        }
    }

    inline fn appendToken(self: *Evidence, token: Token) bool {
        if (self.tokens.items.len == self.tokens.capacity and !self.growTape()) return false;
        self.tokens.appendAssumeCapacity(token);
        return true;
    }

    noinline fn growTape(self: *Evidence) bool {
        growBounded(Token, &self.tokens, self.allocator, self.tokens.items.len + 1, max_tokens) catch return false;
        return true;
    }

    fn skipTokenValue(self: *const Evidence, cursor: *usize) void {
        const token = self.tokens.items[cursor.*];
        cursor.* += 1;
        if (token != .l_paren and token != .keyword) return;
        var nesting: usize = 1;
        while (nesting != 0) : (cursor.* += 1) {
            switch (self.tokens.items[cursor.*]) {
                .l_paren, .keyword => nesting += 1,
                .r_paren => nesting -= 1,
                else => {},
            }
        }
    }

    fn encodeTokenValue(self: *Evidence, h: *Encoder, cursor: *usize, unordered: bool, depth: u32, acc: *Acc) anyerror!void {
        try self.work.checkNow(self.borrow);
        const token = self.tokens.items[cursor.*];
        cursor.* += 1;
        switch (token) {
            .omitted => try h.append("$"),
            .asterisk => try h.append("*"),
            .integer => |n| try h.taggedInt('i', i64, n),
            .real => |n| try h.taggedInt('r', u64, canonicalBits(n)),
            .string => |text| {
                try h.append("s");
                const decoded = try self.decode(text[1 .. text.len - 1]);
                try h.int(u32, @intCast(decoded.len));
                try h.append(decoded);
            },
            .enum_ => |text| {
                try h.append("e");
                try h.int(u32, @intCast(text.len - 2));
                try h.upper(text[1 .. text.len - 1]);
            },
            .binary => |text| if (binary.inspect(text)) |bits| {
                try h.append("b");
                try h.int(u64, bits);
                try h.int(u32, @intCast(text.len - 2));
                try h.upper(text[1 .. text.len - 1]);
            } else |_| try h.append("?"),
            .ref_ => |id| try self.encodeRef(h, id, depth, acc),
            .invalid_value => try h.append("?"),
            .keyword => |name| {
                try h.append("T");
                try h.int(u16, @intCast(name.len));
                try h.upper(name);
                try self.encodeTokenGroup(h, cursor, false, depth, acc);
            },
            .l_paren => {
                if (!unordered) try h.append("L");
                try self.encodeTokenGroup(h, cursor, unordered, depth, acc);
            },
            else => unreachable,
        }
    }

    fn encodeTokenGroup(self: *Evidence, h: *Encoder, cursor: *usize, unordered: bool, depth: u32, acc: *Acc) anyerror!void {
        if (!unordered) {
            while (self.tokens.items[cursor.*] != .r_paren) {
                try self.encodeTokenValue(h, cursor, false, depth, acc);
            }
            cursor.* += 1;
            return h.append("]");
        }

        const first = self.set_members.items.len;
        defer self.set_members.items.len = first;
        while (self.tokens.items[cursor.*] != .r_paren) {
            var member = Encoder.init(self);
            defer member.deinit();
            try self.encodeTokenValue(&member, cursor, false, depth, acc);
            try self.set_members.append(self.allocator, try member.digest());
        }
        cursor.* += 1;
        try self.emitSet(h, first);
    }

    fn emitSet(self: *Evidence, h: *Encoder, first: usize) !void {
        const members = self.set_members.items[first..];
        try h.control.sort(self.allocator, .hashing, [32]u8, members, {}, lessDigest);
        try h.taggedInt('U', u32, @intCast(members.len));
        try h.append(std.mem.sliceAsBytes(members));
    }

    fn encodeValue(self: *Evidence, h: *Encoder, value: lazy.Value, unordered: bool, unit_decimal: bool, depth: u32, acc: *Acc) anyerror!void {
        try self.work.checkNow(self.borrow);
        if (unit_decimal and (value.kind == .real or value.kind == .integer)) return h.unitNumber(value.text);
        switch (value.kind) {
            .omitted => try h.append("$"),
            .derived => try h.append("*"),
            .integer => try h.taggedInt('i', i64, value.integer),
            .real => try h.taggedInt('r', u64, canonicalBits(value.real)),
            .string => {
                try h.append("s");
                const text = try self.decode(value.payload);
                try h.int(u32, @intCast(text.len));
                try h.append(text);
            },
            .enum_ => {
                try h.append("e");
                try h.int(u32, @intCast(value.payload.len));
                try h.upper(value.payload);
            },
            .binary => {
                try h.append("b");
                try h.int(u64, value.bit_length);
                try h.int(u32, @intCast(value.payload.len));
                try h.upper(value.payload);
            },
            .typed => {
                try h.append("T");
                try h.int(u16, @intCast(value.payload.len));
                try h.upper(value.payload);
                var elements = lazy.ElementIterator.init(value.inner);
                while (elements.next()) |element| {
                    const child = lazy.scan(element) orelse {
                        try h.append("?");
                        continue;
                    };
                    try self.encodeValue(h, child, false, unit_decimal, depth, acc);
                }
                try h.append("]");
            },
            .ref => try self.encodeRef(h, value.ref, depth, acc),
            .list => {
                var elements = lazy.ElementIterator.init(value.inner);
                if (!unordered) {
                    try h.append("L");
                    while (elements.next()) |element| {
                        const child = lazy.scan(element) orelse {
                            try h.append("?");
                            continue;
                        };
                        try self.encodeValue(h, child, false, false, depth, acc);
                    }
                    try h.append("]");
                    return;
                }
                const first = self.set_members.items.len;
                defer self.set_members.items.len = first;
                while (elements.next()) |element| {
                    var member = Encoder.init(self);
                    defer member.deinit();
                    if (h.streaming) try member.stream();
                    if (lazy.scan(element)) |child| try self.encodeValue(&member, child, false, false, depth, acc) else try member.append("?");
                    try self.set_members.append(self.allocator, try member.digest());
                }
                try self.emitSet(h, first);
            },
        }
    }

    fn encodeRef(self: *Evidence, h: *Encoder, id: u64, depth: u32, acc: *Acc) !void {
        acc.refs += 1;
        const row = self.resolver.row(self.borrow, id) orelse {
            try h.append("X");
            acc.flags.dangling = true;
            self.stats.dangling += 1;
            return;
        };
        const f = self.table.flagsOf(row.type_id);
        if (f.root) return self.encodeRootRef(h, row, acc);
        if (self.unchangedBase(row)) {
            try h.taggedInt('B', u32, row.slot);
            return;
        }
        if (f.topological and !acc.in_topology) {
            const scope = try self.scopeDigestAt(row, depth + 1);
            try h.taggedBytes('D', &scope.bytes);
            acc.flags.merge(scope.flags);
            return;
        }
        const mark = self.tokens.items.len;
        defer self.tokens.items.len = mark;
        var prepared: ?Tape = null;
        if (!f.topological and !self.attachments.contains(row.slot) and try self.encodeLeaf(h, row, depth + 1, &prepared)) return;
        const child = try self.hashNode(row, depth + 1, prepared);
        if (acc.clean_height) |height| {
            acc.clean_height = if (child.clean_height) |child_height| @max(height, child_height + 1) else null;
        }
        if (child.back) |at| {
            try h.taggedInt('C', u32, depth + 1 - at);
            acc.flags.cycle = true;
            acc.low = @min(acc.low, at);
            return;
        }
        try h.taggedBytes('D', &child.digest.bytes);
        acc.flags.merge(child.digest.flags);
        acc.low = @min(acc.low, child.low);
    }

    fn leafCacheEntry(self: *Evidence, slot: u32) ?*Leaf {
        const leaves = self.leaves orelse blk: {
            const capacity = std.math.ceilPowerOfTwoAssert(usize, @min(@max(self.borrow.slotBound(), 16), 1 << 15));
            const cache: []Leaf = self.allocator.alloc(Leaf, capacity) catch &.{};
            for (cache) |*entry| entry.* = .{};
            self.leaves = cache;
            break :blk cache;
        };
        return if (leaves.len == 0) null else &leaves[slot & (leaves.len - 1)];
    }

    fn encodeLeaf(self: *Evidence, h: *Encoder, row: pin.Row, depth: u32, prepared: *?Tape) !bool {
        const cache_entry = self.leafCacheEntry(row.slot);
        if (cache_entry) |entry| if (entry.slot == row.slot) {
            if (entry.len == 0) return false;
            try self.work.charge(1, self.borrow);
            self.stats.nodes_hashed += 1;
            self.noteHashed(row.slot);
            try h.append(entry.bytes[0..entry.len]);
            return true;
        };

        const start = h.bytes.items.len;
        const record = self.borrow.record(row);
        if (!try self.encodeCoordinateLeaf(h, row, record)) {
            prepared.* = try self.tokenize(row, record);
            const leaf = if (prepared.*) |tape| !tape.references else blk: {
                // For best-effort v1 parsing even references in malformed
                // attributes count against leaf status.
                var bytes = h.control.bytePoll(.leaf_fallback);
                var refs = try ref_scan.Scanner.initPolling(record, &bytes);
                break :blk try refs.nextPolling(&bytes) == null;
            };
            if (!leaf) {
                if (cache_entry) |entry| {
                    entry.slot = row.slot;
                    entry.len = 0;
                }
                return false;
            }
            if (prepared.* == null) try h.stream();
            try h.append("N");
            var inner: Acc = .{};
            try self.encodeRecord(h, row, depth, &inner, prepared.*, record);
        }
        try self.work.charge(1, self.borrow);
        self.stats.nodes_hashed += 1;
        // Inline leaves count as hashed rows, as they did before the leaf
        // cache existed (the inline path went through `encodeRecord`).
        self.noteHashed(row.slot);
        if (cache_entry) |entry| {
            if (h.streaming) return true;
            const bytes = h.bytes.items[start..];
            if (bytes.len <= entry.bytes.len) {
                entry.slot = row.slot;
                entry.len = @intCast(bytes.len);
                @memcpy(entry.bytes[0..bytes.len], bytes);
            }
        }
        return true;
    }

    /// Points and directions dominate mesh leaf visits. Stream their
    /// ordinary coordinate tuple directly, leaving other spellings to the
    /// general encoder.
    fn encodeCoordinateLeaf(self: *Evidence, h: *Encoder, row: pin.Row, record: []const u8) !bool {
        const ids = self.table.ids;
        if (row.type_id != ids.cartesian_point and row.type_id != ids.direction) return false;
        const start = records.argumentListStart(record) orelse return false;
        var scanner = step.LazyTokenizer.init(record[start..]);
        if (scanner.peek() != '(') return false;
        scanner.pos += 1;
        var bytes: [3 * 9]u8 = undefined;
        var len: usize = 0;
        while (len < bytes.len) {
            const c = scanner.peek();
            if (c != '+' and c != '-' and !step.isDigit(c)) return false;
            const token = Token.simpleNumber(&scanner) orelse return false;
            const out = bytes[len..][0..9];
            switch (token) {
                .integer => |n| {
                    out[0] = 'i';
                    std.mem.writeInt(i64, out[1..9], n, .little);
                },
                .real => |n| {
                    out[0] = 'r';
                    std.mem.writeInt(u64, out[1..9], canonicalBits(n), .little);
                },
                else => unreachable,
            }
            len += 9;
            if (scanner.peek() != ',') break;
            if (len == bytes.len) return false;
            scanner.pos += 1;
        }
        if (scanner.peek() != ')' or scanner.peekAt(1) != ')' or scanner.peekAt(2) != ';') return false;
        try h.append("N");
        try h.nodeHeader(self.table.typeName(row.type_id), 1);
        try h.taggedBytes('L', bytes[0..len]);
        try h.append("]");
        return true;
    }

    fn encodeRootRef(self: *Evidence, h: *Encoder, row: pin.Row, acc: *Acc) !void {
        const guid = readGuid(self.borrow, row);
        if (!guid.valid) {
            try h.taggedInt('I', u32, @intCast(guid.text.len));
            try h.append(guid.text);
            acc.flags.invalid_ref = true;
            return;
        }
        const key: [22]u8 = guid.text[0..22].*;
        if (self.duplicates.contains(key)) {
            try h.taggedBytes('Q', &key);
            acc.flags.duplicate_ref = true;
        } else try h.taggedBytes('G', &key);
    }

    fn hashNode(self: *Evidence, row: pin.Row, depth: u32, prepared: ?Tape) anyerror!NodeResult {
        const slot = row.slot;
        if (self.unchangedBase(row)) return .{ .digest = baseDigest(row.slot) };
        const topological = self.table.flagsOf(row.type_id).topological;
        // A scope's sharing-free pass observes every topological row, so it
        // never answers them from the memo.
        const tracked = topological and self.scope_active;
        const fast = self.fastMode();
        const memos = &self.memos[@intFromBool(fast)];
        const reuse = if (tracked) self.scope_reuse else null;
        const top_child = tracked and depth > self.scope_depth and depth - self.scope_depth == 1;
        if (tracked) {
            const repeat = if (self.scope_level == 1)
                try self.scope_visited.seen(self.allocator, @intCast(self.on_path.bit_length), slot)
            else
                (try self.scope_sets.items[self.scope_level - 1].getOrPut(self.allocator, slot)).found_existing;
            self.scope_repeat = self.scope_repeat or repeat;
        } else {
            if (memos.nodes.get(slot)) |digest| {
                self.stats.memo_hits += 1;
                return .{ .digest = digest };
            }
            if (memos.deep.get(slot)) |digest| return .{ .digest = digest };
        }
        if (slot < self.on_path.bit_length and self.on_path.isSet(slot)) {
            var i = self.path.items.len;
            while (i != 0) {
                i -= 1;
                if (self.path.items[i][0] == slot) return .{ .digest = undefined, .back = self.path.items[i][1] };
            }
        }
        if (depth > self.limits.depth) {
            // A tracked row belongs to its scope's pass: restart the scope.
            self.deferred = if (tracked)
                .{ .slot = self.scope_roots.items[self.scope_roots.items.len - 1], .scope = true, .fast = false }
            else
                .{ .slot = slot, .scope = false, .fast = fast };
            return error.Deferred;
        }
        try self.work.charge(1, self.borrow);
        // A skipped descendant cannot be met again in this labelled scope:
        // every row in the cached tree has at most one incoming occurrence
        // in either view. The root itself was recorded above.
        if (reuse != null and !self.reuse_from and top_child) {
            if (reuse.?.entries.get(slot)) |hit| {
                if (hit.height <= self.limits.depth - depth) {
                    return .{ .digest = hit.digest, .clean_height = hit.height };
                }
            }
        }
        var encoder = Encoder.init(self);
        defer encoder.deinit();
        const h = &encoder;
        var acc: Acc = .{ .in_topology = topological };
        if (reuse) |cache| {
            if (self.reuse_from and self.standIn(row) and !cache.multiple.isSet(slot)) acc.clean_height = 0;
        }
        {
            try self.path.append(self.allocator, .{ slot, depth });
            self.on_path.set(slot);
            defer {
                _ = self.path.pop();
                self.on_path.unset(slot);
            }
            if (prepared) |start_tokens| {
                try self.encodeRecord(h, row, depth, &acc, start_tokens, "");
            } else {
                const record = self.borrow.record(row);
                const mark = self.tokens.items.len;
                defer self.tokens.items.len = mark;
                const tape = try self.tokenize(row, record);
                if (tape == null) try h.stream();
                try self.encodeRecord(h, row, depth, &acc, tape, record);
            }
        }
        try self.encodeAttachments(h, row.slot, &acc);
        self.noteHashed(row.slot);
        self.stats.nodes_hashed += 1;
        const digest: Digest = .{ .bytes = try h.digest(), .flags = acc.flags };
        if (acc.low <= depth) {
            // Inside (or the entry of) a cycle: entry-relative, never memoised.
            if (acc.low == depth) self.stats.cycles += 1;
            return .{ .digest = digest, .low = if (acc.low < depth) acc.low else not_found };
        }
        // Leaves are cheap to recompute; a first visit may be the only one.
        if (acc.refs != 0 and !tracked) {
            if (slot < self.seen.bit_length and !self.seen.isSet(slot)) {
                self.seen.set(slot);
            } else self.remember(&memos.nodes, slot, digest);
        }
        const height = if (digest.flags.any()) null else acc.clean_height;
        if (reuse != null and top_child and height != null and reuse.?.entries.count() < ScopeReuse.max_entries) {
            try reuse.?.entries.put(self.allocator, slot, .{ .digest = digest, .height = height.? });
        }
        return .{ .digest = digest, .clean_height = height };
    }

    fn fastMode(self: *const Evidence) bool {
        return self.shortcut and self.scope_level == 0;
    }

    /// An untouched, unmarked base row under the same-base shortcut. Inside
    /// a topology scope every row is encoded in full, so instance sharing
    /// and member order never depend on stand-ins.
    pub fn unchangedBase(self: *const Evidence, row: pin.Row) bool {
        if (!self.fastMode()) return false;
        const marked = self.marked orelse return false;
        if (row.slot >= self.base_rows or edited(self.borrow, row.slot)) return false;
        return !marked.contains(row.id);
    }

    fn remember(self: *Evidence, map: *DigestMemo, key: u64, digest: Digest) void {
        if (self.memoCount() >= self.limits.memo_entries) {
            self.stats.memo_refused += 1;
            return;
        }
        map.put(self.allocator, key, digest) catch {
            self.stats.memo_refused += 1;
            return;
        };
        self.stats.memo_entries += 1;
    }

    fn encodeRecord(self: *Evidence, h: *Encoder, row: pin.Row, depth: u32, acc: *Acc, prepared: ?Tape, record: []const u8) !void {
        const info = self.table.of(row.type_id);
        var index: u32 = 0;
        if (prepared) |tape| {
            try h.nodeHeader(self.table.typeName(row.type_id), tape.attributes);
            var cursor = tape.start;
            while (self.tokens.items[cursor] != .r_paren) : (index += 1) {
                try self.encodeTokenValue(h, &cursor, hasAttribute(info.unordered, index), depth, acc);
            }
        } else {
            try h.nodeHeader(self.table.typeName(row.type_id), countAttributes(record));
            var attributes = records.AttrIterator.init(record);
            while (attributes.next()) |raw| : (index += 1) try self.encodeAttribute(h, raw, info, index, depth, acc);
        }
    }

    fn scopeDigestAt(self: *Evidence, row: pin.Row, depth: u32) anyerror!Digest {
        if (self.unchangedBase(row)) return baseDigest(row.slot);
        const key = (Deferral{ .slot = row.slot, .scope = true, .fast = false }).key();
        if (self.memos[0].nodes.get(key)) |digest| {
            self.stats.scope_hits += 1;
            return digest;
        }
        if (self.memos[0].deep.get(key)) |digest| return digest;
        // Sharing-free pass first. Without a repeated topological instance
        // the labelled graph is the plain tree, so `S0` + its digest is the
        // canonical scope evidence; otherwise run the labelled DFS.
        // Topological rows below a topological parent stay in the parent's
        // pass; one below a non-topological row starts a nested scope with
        // its own visited set.
        const saved_active = self.scope_active;
        const saved_repeat = self.scope_repeat;
        const saved_depth = self.scope_depth;
        // Clear on reuse, so close can skip the previous scope's sweep.
        if (self.scope_level == 0) try self.scope_visited.clear(self.work, self.borrow);
        if (self.scope_sets.items.len == self.scope_level) {
            try self.scope_sets.append(self.allocator, .empty);
        } else if (self.scope_level != 0) {
            self.scope_sets.items[self.scope_level].clearRetainingCapacity();
        }
        try self.scope_roots.append(self.allocator, row.slot);
        self.scope_level += 1;
        self.scope_active = true;
        self.scope_repeat = false;
        self.scope_depth = depth;
        defer {
            self.scope_level -= 1;
            _ = self.scope_roots.pop();
            self.scope_active = saved_active;
            self.scope_repeat = saved_repeat;
            self.scope_depth = saved_depth;
        }
        const standalone = try self.hashNode(row, depth, null);
        const repeated = self.scope_repeat or standalone.back != null or standalone.digest.flags.cycle;
        // The labelled DFS and its member ordering keys are no pass.
        self.scope_active = false;
        var encoder = Encoder.init(self);
        defer encoder.deinit();
        const h = &encoder;
        var acc: Acc = .{};
        if (!repeated) {
            try h.append("S0");
            try h.append(&standalone.digest.bytes);
            acc.flags = standalone.digest.flags;
            acc.flags.tie = false;
            acc.low = standalone.low;
        } else {
            var labels: std.AutoHashMapUnmanaged(u32, u32) = .empty;
            defer labels.deinit(self.allocator);
            try h.append("S");
            try self.labelled(h, row, depth, &labels, &acc);
        }
        const digest: Digest = .{ .bytes = try h.digest(), .flags = acc.flags };
        if (acc.flags.tie) self.stats.ties += 1;
        if (acc.low > depth) self.remember(&self.memos[0].nodes, key, digest);
        return digest;
    }

    fn labelled(self: *Evidence, h: *Encoder, row: pin.Row, depth: u32, labels: *std.AutoHashMapUnmanaged(u32, u32), acc: *Acc) anyerror!void {
        try self.work.checkNow(self.borrow);
        if (labels.get(row.slot)) |label| {
            try h.taggedInt('R', u32, label);
            acc.flags.sharing = true;
            return;
        }
        if (depth > self.limits.depth) {
            self.deferred = .{ .slot = self.scope_roots.items[self.scope_roots.items.len - 1], .scope = true, .fast = false };
            return error.Deferred;
        }
        try self.work.charge(1, self.borrow);
        try labels.put(self.allocator, row.slot, labels.count());
        acc.in_topology = true;
        self.noteHashed(row.slot);
        self.stats.nodes_hashed += 1;
        const info = self.table.of(row.type_id);
        const record = self.borrow.record(row);
        const mark = self.tokens.items.len;
        defer self.tokens.items.len = mark;
        var index: u32 = 0;
        if (try self.tokenize(row, record)) |tape| {
            try h.nodeHeader(self.table.typeName(row.type_id), tape.attributes);
            var cursor = tape.start;
            while (self.tokens.items[cursor] != .r_paren) : (index += 1) {
                try self.labelledTokenValue(h, &cursor, hasAttribute(info.unordered, index), depth, labels, acc);
            }
        } else {
            try h.stream();
            try h.nodeHeader(self.table.typeName(row.type_id), countAttributes(record));
            var attributes = records.AttrIterator.init(record);
            while (attributes.next()) |raw| : (index += 1) {
                const value = lazy.scan(raw) orelse {
                    try h.append("?");
                    continue;
                };
                try self.labelledValue(h, value, hasAttribute(info.unordered, index), depth, labels, acc);
            }
        }
        try self.encodeAttachments(h, row.slot, acc);
    }

    fn encodeAttachments(self: *Evidence, h: *Encoder, slot: u32, acc: *Acc) !void {
        for (self.attachments.of(slot)) |edge| {
            try self.work.charge(1, self.borrow);
            try h.taggedBytes('J', &edge.payload.bytes);
            acc.flags.merge(edge.payload.flags);
        }
    }

    fn topologicalTarget(self: *Evidence, id: u64) ?pin.Row {
        const row = self.resolver.row(self.borrow, id) orelse return null;
        const flags = self.table.flagsOf(row.type_id);
        return if (flags.topological and !flags.root) row else null;
    }

    fn labelledTokenValue(self: *Evidence, h: *Encoder, cursor: *usize, unordered: bool, depth: u32, labels: *std.AutoHashMapUnmanaged(u32, u32), acc: *Acc) anyerror!void {
        try self.work.checkNow(self.borrow);
        const token = self.tokens.items[cursor.*];
        if (token == .ref_) {
            if (self.topologicalTarget(token.ref_)) |target| {
                cursor.* += 1;
                return self.labelled(h, target, depth + 1, labels, acc);
            }
        }
        if (token != .l_paren) return self.encodeTokenValue(h, cursor, false, depth, acc);
        cursor.* += 1;
        if (!unordered) {
            var end = cursor.*;
            var count: u32 = 0;
            while (self.tokens.items[end] != .r_paren) : (count += 1) self.skipTokenValue(&end);
            try h.taggedInt('L', u32, count);
            while (cursor.* != end) try self.labelledTokenValue(h, cursor, false, depth, labels, acc);
            cursor.* += 1;
            return;
        }

        var members: std.ArrayList(LabelMember(usize)) = .empty;
        defer members.deinit(self.allocator);
        while (self.tokens.items[cursor.*] != .r_paren) {
            const member = cursor.*;
            const child = self.tokens.items[member];
            const target = if (child == .ref_) self.topologicalTarget(child.ref_) else null;
            var key = Encoder.init(self);
            defer key.deinit();
            if (target) |row| {
                const standalone = try self.hashNode(row, depth + 1, null);
                try key.append(if (standalone.back != null) "C" else &standalone.digest.bytes);
                cursor.* += 1;
            } else try self.encodeTokenValue(&key, cursor, false, depth, acc);
            try members.append(self.allocator, .{ .key = try key.digest(), .position = @intCast(members.items.len), .value = member });
        }
        cursor.* += 1;
        try h.taggedInt('V', u32, @intCast(members.items.len));
        try sortLabelMembers(usize, members.items, acc, self.allocator, h.control);
        for (members.items) |member| {
            var at = member.value;
            try self.labelledTokenValue(h, &at, false, depth, labels, acc);
        }
    }

    fn labelledValue(self: *Evidence, h: *Encoder, value: lazy.Value, unordered: bool, depth: u32, labels: *std.AutoHashMapUnmanaged(u32, u32), acc: *Acc) anyerror!void {
        try self.work.checkNow(self.borrow);
        if (value.kind == .ref) {
            if (self.topologicalTarget(value.ref)) |target| return self.labelled(h, target, depth + 1, labels, acc);
        }
        if (value.kind != .list) return self.encodeValue(h, value, false, false, depth, acc);
        var elements = lazy.ElementIterator.init(value.inner);
        if (!unordered) {
            try h.taggedInt('L', u32, value.childCount());
            while (elements.next()) |element| {
                if (lazy.scan(element)) |child| {
                    try self.labelledValue(h, child, false, depth, labels, acc);
                } else try h.append("?");
            }
            return;
        }

        var members: std.ArrayList(LabelMember([]const u8)) = .empty;
        defer members.deinit(self.allocator);
        while (elements.next()) |element| {
            var key = Encoder.init(self);
            defer key.deinit();
            if (h.streaming) try key.stream();
            if (lazy.scan(element)) |child| {
                const target = if (child.kind == .ref) self.topologicalTarget(child.ref) else null;
                if (target) |row| {
                    const standalone = try self.hashNode(row, depth + 1, null);
                    try key.append(if (standalone.back != null) "C" else &standalone.digest.bytes);
                } else try self.encodeValue(&key, child, false, false, depth, acc);
            } else try key.append("?");
            try members.append(self.allocator, .{ .key = try key.digest(), .position = @intCast(members.items.len), .value = element });
        }
        try sortLabelMembers([]const u8, members.items, acc, self.allocator, h.control);
        try h.taggedInt('V', u32, @intCast(members.items.len));
        for (members.items) |member| {
            if (lazy.scan(member.value)) |child| {
                try self.labelledValue(h, child, false, depth, labels, acc);
            } else try h.append("?");
        }
    }

    fn decode(self: *Evidence, payload: []const u8) ![]const u8 {
        if (payload.len <= polling.bytes_per_check) {
            if (!step_string.needsDecoding(payload)) return payload;
            try self.scratch.resize(self.allocator, payload.len);
            return lazy.decodeString(payload, self.scratch.items);
        }
        const control: polling.Control = self.work.control orelse .{ .cancellation = self.work.cancellation };
        var offset: usize = 0;
        while (offset < payload.len) {
            try control.check(.string_decode, offset);
            const end = offset + @min(polling.bytes_per_check, payload.len - offset);
            if (step_string.needsDecoding(payload[offset..end])) {
                try self.scratch.resize(self.allocator, payload.len);
                var bytes = control.bytePoll(.string_decode);
                try bytes.restart();
                return step_string.decodeStringPayloadPolling(payload, self.scratch.items, &bytes);
            }
            offset = end;
        }
        return payload;
    }
};

fn countAttributes(record: []const u8) u32 {
    var attributes = records.AttrIterator.init(record);
    var count: u32 = 0;
    while (attributes.next() != null) count += 1;
    return count;
}

fn LabelMember(comptime T: type) type {
    return struct {
        key: [32]u8,
        position: u32,
        value: T,

        fn less(_: void, x: @This(), y: @This()) bool {
            const order = std.mem.order(u8, &x.key, &y.key);
            return if (order == .eq) x.position < y.position else order == .lt;
        }
    };
}

fn sortLabelMembers(comptime T: type, members: []LabelMember(T), acc: *Acc, a: std.mem.Allocator, control: polling.Control) !void {
    try control.sort(a, .hashing, LabelMember(T), members, {}, LabelMember(T).less);
    if (members.len < 2) return;
    for (members[1..], members[0 .. members.len - 1]) |member, prior| {
        if (std.mem.eql(u8, &member.key, &prior.key)) acc.flags.tie = true;
    }
}

fn dangling() Digest {
    var h = Sha256.init(.{});
    h.update("X");
    return .{ .bytes = h.finalResult(), .flags = .{ .dangling = true } };
}

fn overBudget() Digest {
    var h = Sha256.init(.{});
    h.update("O");
    return .{ .bytes = h.finalResult(), .flags = .{ .over_budget = true } };
}

pub fn edited(borrow: *const pin.Borrow, slot: u32) bool {
    const o = borrow.snapshot.reader.overlay orelse return false;
    if (slot >= o.base_rows) return true;
    return o.touched.bit_length != 0 and o.touched.isSet(slot);
}

fn baseDigest(slot: u32) Digest {
    var bytes: [5]u8 = undefined;
    bytes[0] = 'B';
    std.mem.writeInt(u32, bytes[1..5], slot, .little);
    var out: [32]u8 = undefined;
    Sha256.hash(&bytes, &out, .{});
    return .{ .bytes = out };
}

pub fn canonicalBits(value: f64) u64 {
    return @bitCast(if (value == 0) @as(f64, 0) else value);
}

fn lessDigest(_: void, x: [32]u8, y: [32]u8) bool {
    return std.mem.order(u8, &x, &y) == .lt;
}

fn hasAttribute(mask: u64, index: u32) bool {
    return index < 64 and mask & (@as(u64, 1) << @intCast(index)) != 0;
}
