//! The parsed IFC file — central collection type.
//!
//! Owns source, header, instance columns, and indexes (`by_id`, `by_type`, `by_guid`).

const std = @import("std");
const builtin = @import("builtin");
const Error = @import("error.zig").Error;
pub const ParseError = Error;
const Tokenizer_ = @import("step_tokenizer.zig");
const Tokenizer = Tokenizer_.Tokenizer;
const entity = @import("entity_instance.zig");
const character_decoder = @import("character_decoder.zig");
const Header_ = @import("header.zig");
const Header = Header_.Header;
const record_store_mod = @import("record_store.zig");
const RecordStore = record_store_mod.RecordStore;
pub const Damage = @import("damage.zig").Damage;
const EntityCursor = @import("entity_cursor.zig").EntityCursor;
const Schema = @import("../schema/metadata.zig").Schema;
const exchange_structure = @import("exchange_structure.zig");
const SlabArena = @import("slab_arena.zig");

const EntityInstance = entity.EntityInstance;
const Argument = entity.Argument;
const ArgumentValue = entity.ArgumentValue;
const TypeInterner = @import("type_interner.zig").TypeInterner;

// Typed SoA columns for IFCCARTESIANPOINT, IFCFACE, IFCFACEOUTERBOUND, IFCPOLYLOOP.
// Mesh-heavy files are dominated by these four types; they decode into typed columns
// with empty `EntityInstance.args`. Validation and export build transient `Argument`
// views in memory they own, so reads never write to a parsed file.

/// Which typed kind an instance row is (`none` for everything else).
pub const TypedKind = enum(u8) {
    none = 0,
    point = 1,
    face = 2,
    face_outer_bound = 3,
    polyloop = 4,
};

/// IFCCARTESIANPOINT coordinates. `n` is 1..3; unused slots are zero.
pub const CartesianPoint = struct {
    c: [3]f64,
    n: u8,
};

/// IFCFACEOUTERBOUND: loop ref plus verbatim orientation enum (view into source).
pub const FaceOuterBound = struct {
    loop_ref: u64,
    orientation: []const u8,
};

/// Per-instance typed slot: kind and compact column index.
const TypedSlot = struct {
    kind: TypedKind,
    idx: u32,
    // Only integer coordinates need a source rescan for value access.
    point_has_integer: bool = false,
};

/// The live-revision hook exists only in native builds. WASM keeps the
/// unedited instruction stream identical (fuel read guard). The binding is
/// not an `IfcFile` field: any field, even a zero-sized one, changes the
/// struct layout and the generated read path.
pub const live_hook = !builtin.cpu.arch.isWasm();

/// The live projection whose topology misses resolve on this thread. Bound
/// for the duration of one preparation or export. Worker threads that the
/// operation spawns through `tess.spawnBound` inherit the binding for their
/// lifetime, so lookups on those threads resolve through it too.
pub const LiveBinding = struct { file: *const IfcFile, topology: *const LiveTopology };
threadlocal var active_live: ?LiveBinding = null;

/// Bind `file` to `topology` on this thread. Returns the previous binding,
/// which the caller restores with `restoreLive` (bindings nest).
pub fn bindLive(file: *const IfcFile, topology: *const LiveTopology) ?LiveBinding {
    if (comptime !live_hook) @compileError("live projections resolve topology through the native-only hook");
    const previous = active_live;
    active_live = .{ .file = file, .topology = topology };
    return previous;
}

pub fn restoreLive(previous: ?LiveBinding) void {
    active_live = previous;
}

/// This thread's binding, so a worker thread of the same operation can rebind it.
pub fn currentLive() ?LiveBinding {
    if (comptime !live_hook) @compileError("live projections resolve topology through the native-only hook");
    return active_live;
}

/// Resolves source-backed rows that a live projection cannot reach through its
/// base `RecordStore` rows: replaced, appended or bulk-constructed records.
pub const LiveTopology = struct {
    context: *anyopaque,
    cursor: *const fn (context: *anyopaque, id: u64) ?EntityCursor,
    /// Observes every whole-type read of the bound projection, so a scoped
    /// projection can refuse an enumeration its read profile does not declare.
    by_type: ?*const fn (context: *anyopaque, type_name: []const u8) void = null,
};

/// One effective row in saved order, for `loadFromLiveRows`.
pub const LiveRow = struct {
    id: u64,
    /// IDs outside `bounds.type_capacity` have no schema geometry and are skipped.
    type_id: u16,
    type_name: []const u8,
    source_backed: bool,
    /// Effective verbatim record span. Required only for semantic rows.
    record: []const u8,
    /// Base store row when the record is the unedited base record.
    base_row: ?u32,
};

pub fn isSourceBackedTopologyName(type_name: []const u8) bool {
    return isSourceBackedTopology(type_name);
}

/// How geometry projections (`loadFromRecordStore` and full live projections)
/// handle an IFC entity type.
pub const GeometryRowKind = enum(u8) {
    /// Decoded into `IfcFile`'s semantic SoA columns and argument arena.
    semantic = 0,
    /// Dense mesh/point topology: stays in `RecordStore`, read via `EntityCursor`.
    source_backed = 1,
    /// Non-geometric entity (properties, quantities, structural loads, tasks,
    /// documents, unrelated relationships, etc.): stays unread in `RecordStore`,
    /// validated for `Damage`, never decoded into `IfcFile` columns or arena.
    omitted = 2,
    /// `IfcStructuralActivity` (structural actions/reactions): omitted when
    /// `Representation` (attribute 6) is `$`, decoded when present.
    structural_activity = 3,
};

const geometry_projection_roots = [_][]const u8{
    // Products (elements, spatial structures, openings, grids, annotations, alignments)
    "IFCPRODUCT",
    // Project & context
    "IFCCONTEXT",
    "IFCPROJECT",
    // Type products (material inheritance via IfcRelDefinesByType, clash ProvisionForVoid)
    "IFCTYPEPRODUCT",
    // Geometry, placements, representations & profiles
    "IFCREPRESENTATIONITEM",
    "IFCREPRESENTATION",
    "IFCPRODUCTREPRESENTATION",
    "IFCREPRESENTATIONCONTEXT",
    "IFCOBJECTPLACEMENT",
    "IFCPROFILEDEF",
    "IFCREPRESENTATIONMAP",
    "IFCSHAPEASPECT",
    "IFCGRIDAXIS",
    "IFCVIRTUALGRIDINTERSECTION",
    "IFCALIGNMENTPARAMETERSEGMENT",
    // Units
    "IFCNAMEDUNIT",
    "IFCDERIVEDUNIT",
    "IFCDERIVEDUNITELEMENT",
    "IFCMEASUREWITHUNIT",
    "IFCUNITASSIGNMENT",
    "IFCDIMENSIONALEXPONENTS",
    "IFCMONETARYUNIT",
    // Georeferencing
    "IFCCOORDINATEOPERATION",
    "IFCCOORDINATEREFERENCESYSTEM",
    // Presentation, colours, styles & materials
    "IFCPRESENTATIONITEM",
    "IFCPRESENTATIONLAYERASSIGNMENT",
    "IFCINDEXEDCOLOURMAP",
    "IFCCOLOURRGBLIST",
    "IFCCOLOURSPECIFICATION",
    "IFCSURFACESTYLESHADING",
    "IFCPREDEFINEDCOLOUR",
    "IFCPRESENTATIONSTYLE",
    "IFCPRESENTATIONSTYLEASSIGNMENT",
    "IFCMATERIALDEFINITION",
    "IFCMATERIALUSAGEDEFINITION",
    "IFCMATERIAL",
    "IFCMATERIALLIST",
    "IFCMATERIALLAYER",
    "IFCMATERIALLAYERSET",
    "IFCMATERIALLAYERSETUSAGE",
    // Relationships followed by geometry, openings, colours, skip tally & clash metadata
    "IFCRELVOIDSELEMENT",
    "IFCRELPROJECTSELEMENT",
    "IFCRELFILLSELEMENT",
    "IFCRELASSOCIATESMATERIAL",
    "IFCRELAGGREGATES",
    "IFCRELNESTS",
    "IFCRELCONTAINEDINSPATIALSTRUCTURE",
    "IFCRELDEFINESBYTYPE",
    "IFCRELCONNECTSELEMENTS",
    "IFCRELCONNECTSPATHELEMENTS",
    "IFCRELPOSITIONS",
};

fn geometryKindTable(comptime schema: Schema) [schema.entityCount()]GeometryRowKind {
    @setEvalBranchQuota(500_000);
    var included: [schema.entityCount()]bool = @splat(false);
    for (geometry_projection_roots) |root_name| {
        if (schema.entityIndex(root_name)) |root| included[root] = true;
    }
    const structural_activity = schema.entityIndex("IFCSTRUCTURALACTIVITY");
    var table: [schema.entityCount()]GeometryRowKind = undefined;
    for (&table, 0..) |*slot, t| {
        const idx: u16 = @intCast(t);
        if (isSourceBackedTopology(schema.entityName(idx))) {
            slot.* = .source_backed;
            continue;
        }
        var is_structural_activity = false;
        var is_included = false;
        var current: ?u16 = idx;
        while (current) |c| : (current = schema.supertypeIndex(c)) {
            if (structural_activity) |sa| if (c == sa) {
                is_structural_activity = true;
            };
            if (included[c]) is_included = true;
        }
        slot.* = if (is_structural_activity)
            .structural_activity
        else if (is_included)
            .semantic
        else
            .omitted;
    }
    return table;
}

pub fn geometryRowKindById(schema: Schema, type_id: u16) GeometryRowKind {
    const table: []const GeometryRowKind = switch (schema) {
        inline else => |s| &comptime geometryKindTable(s),
    };
    return if (type_id < table.len) table[type_id] else .semantic;
}

pub fn geometryRowKind(schema: ?Schema, type_name: []const u8) GeometryRowKind {
    if (type_name.len == 0 or isSourceBackedTopology(type_name)) return .source_backed;
    const s = schema orelse return .semantic;
    const idx = s.entityIndex(type_name) orelse return .semantic;
    return geometryRowKindById(s, idx);
}

/// True when an `IfcProduct` record has an omitted `Representation` (attribute 6 is `$` or absent).
pub fn hasOmittedRepresentation(record: []const u8) bool {
    var it = record_store_mod.AttrIterator.init(record);
    var i: usize = 0;
    while (it.next()) |raw| : (i += 1) {
        if (i == 6) {
            const trimmed = std.mem.trim(u8, raw, " \t\r\n");
            if (std.mem.eql(u8, trimmed, "$")) return true;
            if (std.mem.indexOf(u8, trimmed, "/*") != null) {
                var tk = Tokenizer.init(trimmed);
                const tok = tk.next() catch return false;
                const after = tk.next() catch return false;
                return tok == .omitted and after == .eof;
            }
            return false;
        }
    }
    return true;
}

/// Attribute 5 (`ObjectPlacement`) of an `IfcProduct`, supporting both decoded
/// instances and source-backed omitted `IfcStructuralActivity` rows.
pub const ProductPlacementAttr = union(enum) {
    omitted,
    ref_: u64,
    invalid,
};

pub const IfcFile = struct {
    allocator: std.mem.Allocator,
    /// Original allocation when `source` is a suffix view (UTF-8 BOM strip).
    /// Empty means `source` itself is the allocation to free (when owned).
    source_owned: []u8 = &.{},
    source: []u8, // decoded bytes (view into source_owned, or owned)
    /// When false, `source` is borrowed (e.g. from a RecordStore) and must not be freed.
    owns_source: bool = true,
    source_name: []const u8,
    encoding: character_decoder.Encoding = .ascii,
    /// Arena for per-instance argument storage; freed wholesale in `deinit`.
    arena: SlabArena,
    header: Header,
    /// SoA instance columns. `args_data` is arena-backed; `args_offsets` has a sentinel.
    ids: std.ArrayListUnmanaged(u64) = .empty,
    type_ids: std.ArrayListUnmanaged(u16) = .empty,
    args_offsets: std.ArrayListUnmanaged(usize) = .empty,
    sources: std.ArrayListUnmanaged([]const u8) = .empty,
    /// The single contiguous args slab for every instance's top-level args.
    /// Arena-backed (see above). `args_offsets` slices it per instance.
    args_data: std.ArrayListUnmanaged(Argument) = .empty,
    /// Reused scratch for nested-list parsing; lives on `IfcFile`, not the stack.
    nested_args_data: std.ArrayListUnmanaged(Argument) = .empty,

    typed_slots: std.ArrayListUnmanaged(TypedSlot) = .empty,
    cartesian_points: std.ArrayListUnmanaged(CartesianPoint) = .empty,
    face_outer_bounds: std.ArrayListUnmanaged(FaceOuterBound) = .empty,
    poly_loop_refs: std.ArrayListUnmanaged(u64) = .empty,
    poly_loop_off: std.ArrayListUnmanaged(usize) = .empty,
    face_refs: std.ArrayListUnmanaged(u64) = .empty,
    face_off: std.ArrayListUnmanaged(usize) = .empty,
    /// Source-backed topology stays in RecordStore. A dense ID-to-row table is
    /// temporary geometry-preparation state, not a second entity index.
    record_store: ?*const RecordStore = null,
    /// Source rows before geometry projection. A live revision can add or
    /// delete records without changing the underlying store.
    projected_source_count: ?usize = null,
    record_rows: []u32 = &.{},
    record_rows_sparse: std.AutoHashMapUnmanaged(u64, u32) = .empty,
    /// Set by a compact projection when a record cannot be read. Such a record
    /// stays without arguments; `usable` says whether a call may go on.
    damage: ?*Damage = null,
    /// Dense express-id -> instance-row lookup for ordinary parsed files.
    /// Sparse files use `by_id` instead so one large express id cannot force a
    /// huge allocation. `maxInt(u32)` marks a missing id.
    id_rows: []u32 = &.{},
    by_id: std.AutoHashMapUnmanaged(u64, u32) = .{},
    /// Interned type id -> instance row list. Keys are `u16` ids from `types`.
    /// Rows let `byType` construct views directly without a second `by_id`
    /// hash lookup for every matching instance.
    by_type: std.AutoHashMapUnmanaged(u16, std.ArrayListUnmanaged(u32)) = .empty,
    by_guid: std.StringHashMapUnmanaged(u64) = .{},
    types: TypeInterner,
    /// Best available source position for the most recent parse failure.
    diagnostic_offset: ?u64 = null,
    diagnostic_id: ?u64 = null,

    /// `source_name` is borrowed and must outlive this file. The public parser
    /// convenience functions instead copy the name into the file's arena.
    pub fn init(allocator: std.mem.Allocator, source_name: []const u8) IfcFile {
        return .{
            .allocator = allocator,
            .arena = SlabArena.init(allocator),
            .source = &[_]u8{},
            .source_name = source_name,
            .header = Header.init(allocator),
            .types = TypeInterner.init(allocator),
        };
    }

    pub fn deinit(self: *IfcFile) void {
        var it = self.by_type.iterator();
        while (it.next()) |entry| {
            entry.value_ptr.*.deinit(self.allocator);
        }
        self.by_type.deinit(self.allocator);

        // by_guid keys are views into `source`; tear down the table before freeing source.
        self.by_guid.deinit(self.allocator);

        self.by_id.deinit(self.allocator);
        self.allocator.free(self.id_rows);
        self.record_rows_sparse.deinit(self.allocator);
        self.allocator.free(self.record_rows);
        if (self.damage) |damage| damage.destroy();

        self.ids.deinit(self.allocator);
        self.type_ids.deinit(self.allocator);
        self.args_offsets.deinit(self.allocator);
        self.sources.deinit(self.allocator);

        self.types.deinit(self.allocator);

        if (self.owns_source) {
            if (self.source_owned.len != 0) {
                self.allocator.free(self.source_owned);
            } else if (self.source.len != 0) {
                self.allocator.free(self.source);
            }
        }
        self.source_owned = &.{};
        self.source = &.{};
        self.header.deinit();

        self.arena.deinit();
    }

    /// Only best effort can leave out what needs an unreadable record.
    pub fn usable(self: *const IfcFile, best_effort: bool) Error!void {
        if (!best_effort) if (self.damage) |damage| return damage.reason;
    }

    /// Count the source records for export metadata. Only instanceCount()
    /// can be used for indexing the projected arrays.
    pub fn sourceInstanceCount(self: *const IfcFile) usize {
        return self.projected_source_count orelse self.instanceCount();
    }

    pub fn instanceCount(self: *const IfcFile) usize {
        return self.ids.items.len;
    }

    /// Interned type id for instance row `idx`. IDs are stable for this file.
    pub fn typeIdAt(self: *const IfcFile, idx: usize) u16 {
        return self.type_ids.items[idx];
    }

    /// Lightweight view over SoA columns for instance `idx`.
    pub fn instanceAt(self: *const IfcFile, idx: usize) EntityInstance {
        const start = self.args_offsets.items[idx];
        const end = self.args_offsets.items[idx + 1];
        return .{
            .id = self.ids.items[idx],
            .type_name = self.types.name(self.type_ids.items[idx]),
            .args = self.args_data.items[start..end],
            .source = self.sources.items[idx],
        };
    }

    pub fn byId(self: *const IfcFile, id: u64) ?EntityInstance {
        if (self.rowById(id)) |v| return self.instanceAt(v);
        const cursor = self.cursorById(id) orelse return null;
        if (!isSourceBackedTopology(cursor.typeName())) return self.omittedInstance(id, cursor);
        return .{
            .id = id,
            .type_name = cursor.typeName(),
            .args = &.{},
            .source = cursor.record(),
        };
    }

    noinline fn omittedInstance(self: *const IfcFile, id: u64, cursor: EntityCursor) ?EntityInstance {
        @branchHint(.cold);
        const type_name = cursor.typeName();
        if (type_name.len == 0) return null;
        const schema = Schema.forName(self.header.schemaName() orelse "") orelse return null;
        const kind = geometryRowKind(schema, type_name);
        if (kind == .omitted or (kind == .structural_activity and hasOmittedRepresentation(cursor.record()))) {
            return .{
                .id = id,
                .type_name = type_name,
                .args = &.{},
                .source = cursor.record(),
            };
        }
        return null;
    }

    /// Resolve a positional entity reference without materializing typed args.
    pub fn refAt(self: *const IfcFile, inst: EntityInstance, index: usize) ?EntityInstance {
        const id = inst.refIdAt(index) orelse return null;
        return self.byId(id);
    }

    /// Attribute 5 (`ObjectPlacement`) of an `IfcProduct`, falling back to
    /// `product.source` when an omitted `IfcStructuralActivity` has no decoded args.
    pub fn productPlacementAttr(self: *const IfcFile, product: EntityInstance) ProductPlacementAttr {
        if (product.args.len != 0) {
            const value = product.valueAt(5) orelse return .omitted;
            return switch (value) {
                .omitted => .omitted,
                .ref_ => |id| .{ .ref_ = id },
                else => .invalid,
            };
        }
        return self.sourceProductPlacementAttr(product);
    }

    noinline fn sourceProductPlacementAttr(self: *const IfcFile, product: EntityInstance) ProductPlacementAttr {
        @branchHint(.cold);
        if (product.source.len == 0 or self.record_store == null) return .omitted;
        var it = record_store_mod.AttrIterator.init(product.source);
        var i: usize = 0;
        while (it.next()) |raw| : (i += 1) {
            if (i != 5) continue;
            var tk = Tokenizer.init(raw);
            const tok = tk.next() catch return .invalid;
            const after = tk.next() catch return .invalid;
            if (after != .eof) return .invalid;
            return switch (tok) {
                .omitted => .omitted,
                .ref_ => |digits| if (Tokenizer_.parseU64Decimal(digits)) |id| .{ .ref_ = id } else .invalid,
                else => .invalid,
            };
        }
        return .omitted;
    }

    pub fn cursorById(self: *const IfcFile, id: u64) ?EntityCursor {
        const store = self.record_store orelse return null;
        const row = if (id < self.record_rows.len)
            self.record_rows[@intCast(id)]
        else
            self.record_rows_sparse.get(id) orelse return if (live_hook) self.liveCursor(id) else null;
        if (row == std.math.maxInt(u32)) return if (live_hook) self.liveCursor(id) else null;
        return EntityCursor.init(store, row);
    }

    /// Kept out of line: only a live projection bound by `bindLive` on this
    /// thread resolves here; every other projection returns null as before.
    noinline fn liveCursor(self: *const IfcFile, id: u64) ?EntityCursor {
        @branchHint(.cold);
        const live = active_live orelse return null;
        if (live.file != self) return null;
        return live.topology.cursor(live.topology.context, id);
    }

    /// Native-only tripwire for whole-type reads of a bound live projection.
    noinline fn liveByType(self: *const IfcFile, type_name: []const u8) void {
        @branchHint(.cold);
        const live = active_live orelse return;
        if (live.file != self) return;
        if (live.topology.by_type) |observe| observe(live.topology.context, type_name);
    }

    /// IFCCARTESIANPOINT coordinates, or null if `id` isn't a cartesian point.
    pub fn cartesianPointAt(self: *const IfcFile, id: u64) ?CartesianPoint {
        if (self.cursorById(id)) |cursor| {
            const point = cursor.cartesianPointValue() orelse return null;
            return .{ .c = point.coordinates, .n = point.dimension };
        }
        const slot = self.typedSlot(id, .point) orelse return self.longPointAt(id);
        return self.cartesian_points.items[slot.idx];
    }

    /// A point with more than three coordinates has no column of its own. Like
    /// the cursors, this reads its first three.
    fn longPointAt(self: *const IfcFile, id: u64) ?CartesianPoint {
        const instance = self.byId(id) orelse return null;
        if (!instance.isType("IFCCARTESIANPOINT")) return null;
        const values = instance.listAt(0) orelse return null;
        if (values.len <= 3) return null;
        var point: CartesianPoint = .{ .c = undefined, .n = 3 };
        for (&point.c, values[0..3]) |*coordinate, argument| coordinate.* = argument.value.asReal() orelse return null;
        return point;
    }

    /// IFCPOLYLOOP point refs, or null if `id` isn't a polyloop.
    pub fn polyLoopAt(self: *const IfcFile, id: u64) ?[]const u64 {
        const slot = self.typedSlot(id, .polyloop) orelse return null;
        const start = self.poly_loop_off.items[slot.idx];
        const end = self.poly_loop_off.items[slot.idx + 1];
        return self.poly_loop_refs.items[start..end];
    }

    /// IFCFACE bound refs (outer first, then inner), or null if `id` isn't a face.
    pub fn faceBoundRefsAt(self: *const IfcFile, id: u64) ?[]const u64 {
        const slot = self.typedSlot(id, .face) orelse return null;
        const start = self.face_off.items[slot.idx];
        const end = self.face_off.items[slot.idx + 1];
        return self.face_refs.items[start..end];
    }

    /// IFCFACEOUTERBOUND (loop ref + verbatim `.T.` orientation), or null if
    /// `id` isn't one. Both paths report the dotted token.
    pub fn faceOuterBoundAt(self: *const IfcFile, id: u64) ?FaceOuterBound {
        if (self.cursorById(id)) |cursor| {
            const bound = cursor.faceOuterBoundValue() orelse return null;
            return .{
                .loop_ref = bound.loop_ref,
                .orientation = bound.orientation,
            };
        }
        const slot = self.typedSlot(id, .face_outer_bound) orelse return null;
        return self.face_outer_bounds.items[slot.idx];
    }

    /// The loop reference of a face bound, for callers that do not need the
    /// orientation. Accepts IFCFACEBOUND as well as IFCFACEOUTERBOUND, so inner
    /// bounds resolve here instead of falling through to a projected instance.
    pub fn faceBoundLoopRefAt(self: *const IfcFile, id: u64) ?u64 {
        if (self.cursorById(id)) |cursor| return cursor.faceBoundLoopRef();
        const slot = self.typedSlot(id, .face_outer_bound) orelse return null;
        return self.face_outer_bounds.items[slot.idx].loop_ref;
    }

    /// Resolve `id` to its typed slot iff it is of `kind`.
    fn typedSlot(self: *const IfcFile, id: u64, kind: TypedKind) ?TypedSlot {
        const row = self.typedSlotRow(id) orelse return null;
        const slot = self.typed_slots.items[row];
        if (slot.kind != kind) return null;
        return slot;
    }

    fn typedSlotRow(self: *const IfcFile, id: u64) ?usize {
        // Projected record-store files do not populate typed_slots.
        if (self.record_store != null) return null;
        const row: usize = @intCast(self.rowById(id) orelse return null);
        if (row >= self.typed_slots.items.len) return null;
        return row;
    }

    /// The arguments of a typed row in the generic shape, or null for any other
    /// row. Takes a row, not an ID, so duplicate IDs preserved for validation
    /// keep their own arguments. The caller owns the memory and passes an arena
    /// (a failure leaves partial allocations in it): a read must not write to
    /// the file, because several threads may read one file at once.
    pub fn materializeTypedArgsAt(self: *const IfcFile, arena: std.mem.Allocator, row: usize) std.mem.Allocator.Error!?[]const Argument {
        if (self.record_store != null or row >= self.typed_slots.items.len) return null;
        const slot_kind = self.typed_slots.items[row].kind;
        const slot_idx = self.typed_slots.items[row].idx;
        return switch (slot_kind) {
            .none => null,
            .point => blk: {
                const cp = self.cartesian_points.items[slot_idx];
                const list = try arena.alloc(Argument, cp.n);
                if (self.typed_slots.items[row].point_has_integer) {
                    materializePointCoordinates(list, cp, self.sources.items[row]);
                } else {
                    for (0..cp.n) |i| list[i] = .{ .value = .{ .real = cp.c[i] } };
                }
                const args = try arena.alloc(Argument, 1);
                args[0] = .{ .value = .{ .list = list } };
                break :blk args;
            },
            .polyloop => blk: {
                const start = self.poly_loop_off.items[slot_idx];
                const end = self.poly_loop_off.items[slot_idx + 1];
                break :blk try materializeRefListArg(arena, self.poly_loop_refs.items[start..end]);
            },
            .face => blk: {
                const start = self.face_off.items[slot_idx];
                const end = self.face_off.items[slot_idx + 1];
                break :blk try materializeRefListArg(arena, self.face_refs.items[start..end]);
            },
            .face_outer_bound => blk: {
                const fob = self.face_outer_bounds.items[slot_idx];
                const args = try arena.alloc(Argument, 2);
                args[0] = .{ .value = .{ .ref_ = fob.loop_ref } };
                args[1] = .{ .value = .{ .enum_ = fob.orientation } };
                break :blk args;
            },
        };
    }

    /// Dense parsed row for an Express ID, including the dense-ID fast path.
    pub fn rowById(self: *const IfcFile, id: u64) ?u32 {
        if (id < self.id_rows.len) {
            const row = self.id_rows[@intCast(id)];
            if (row != std.math.maxInt(u32)) return row;
        }
        return self.by_id.get(id);
    }

    fn containsId(self: *const IfcFile, id: u64) bool {
        return self.rowById(id) != null;
    }

    fn putIdRow(self: *IfcFile, id: u64, row: u32) !void {
        if (id < self.id_rows.len) {
            self.id_rows[@intCast(id)] = row;
            return;
        }
        try self.by_id.put(self.allocator, id, row);
    }

    pub fn byGuid(self: *const IfcFile, guid: []const u8) ?EntityInstance {
        const id = self.by_guid.get(guid) orelse return null;
        return self.byId(id);
    }

    /// Iterator over instances of a type (case-insensitive). Const-correct: read-only.
    pub fn byType(self: *const IfcFile, type_name: []const u8) ByTypeIterator {
        if (live_hook) self.liveByType(type_name);
        const id = self.types.findId(type_name) orelse {
            return .{ .file = self, .rows = &.{}, .index = 0 };
        };
        const rows = blk: {
            if (self.by_type.getPtr(id)) |v| break :blk v.items;
            break :blk &.{};
        };
        return .{ .file = self, .rows = rows, .index = 0 };
    }

    pub const ByTypeIterator = struct {
        file: *const IfcFile,
        rows: []const u32,
        index: usize,

        pub fn count(self: ByTypeIterator) usize {
            return self.rows.len;
        }

        pub fn next(self: *ByTypeIterator) ?EntityInstance {
            if (self.index >= self.rows.len) return null;
            const row = self.rows[self.index];
            self.index += 1;
            return self.file.instanceAt(row);
        }
    };

    /// Parse a decoded buffer (copies during decode).
    pub fn loadFromBytes(self: *IfcFile, raw: []const u8) Error!void {
        return self.loadFromBytesOptions(raw, false, false);
    }

    pub fn loadFromBytesOptions(
        self: *IfcFile,
        raw: []const u8,
        strict_structure: bool,
        preserve_duplicate_ids: bool,
    ) Error!void {
        if (strict_structure) try character_decoder.validateStrict(raw);
        const decoded = try character_decoder.detect(self.allocator, raw);
        self.encoding = decoded.encoding;
        self.source_owned = &.{};
        self.source = decoded.bytes;
        errdefer {
            self.allocator.free(self.source);
            self.source = &[_]u8{};
        }

        if (strict_structure) {
            var offset: u64 = 0;
            exchange_structure.validate(self.allocator, self.source, &offset) catch |err| {
                self.diagnostic_offset = offset;
                return err;
            };
        }
        var tk = Tokenizer.init(self.source);
        parseInto(self, &tk, preserve_duplicate_ids) catch |err| {
            self.diagnostic_offset = std.math.cast(u64, tk.diagnostic_pos) orelse std.math.maxInt(u64);
            return err;
        };
    }

    /// Zero-copy path: adopt `owned` as source. UTF-8 BOM is stripped by
    /// borrowing `owned[3..]` without a second allocation; `deinit` frees `owned`.
    /// On failure `owned` is always freed.
    pub fn loadFromOwnedSource(self: *IfcFile, owned: []u8) Error!void {
        return self.loadFromOwnedSourceOptions(owned, false, false);
    }

    pub fn loadFromOwnedSourceOptions(
        self: *IfcFile,
        owned: []u8,
        strict_structure: bool,
        preserve_duplicate_ids: bool,
    ) Error!void {
        self.source_owned = owned;
        self.source = owned;
        errdefer {
            self.allocator.free(self.source_owned);
            self.source_owned = &.{};
            self.source = &[_]u8{};
        }

        if (strict_structure) try character_decoder.validateStrict(owned);
        const enc = character_decoder.classify(owned);
        self.encoding = enc;
        self.source = switch (enc) {
            .utf8 => owned[3..],
            .ascii, .iso_8859_1 => owned,
        };

        if (strict_structure) {
            var offset: u64 = 0;
            exchange_structure.validate(self.allocator, self.source, &offset) catch |err| {
                self.diagnostic_offset = offset;
                return err;
            };
        }
        var tk = Tokenizer.init(self.source);
        parseInto(self, &tk, preserve_duplicate_ids) catch |err| {
            self.diagnostic_offset = std.math.cast(u64, tk.diagnostic_pos) orelse std.math.maxInt(u64);
            return err;
        };
    }

    /// Fully parse a compact record store without copying its source bytes.
    ///
    /// Unlike `loadFromRecordStore`, this retains every topology row and the
    /// complete STEP header. It is intended for lossless serializers such as
    /// JSON and IFC round-trip output. The returned file must not outlive
    /// `store`.
    pub fn loadFullFromRecordStore(self: *IfcFile, store: *const RecordStore) Error!void {
        self.owns_source = false;
        self.source_owned = &.{};
        self.source = store.source;
        self.encoding = character_decoder.classify(store.owned);
        errdefer {
            self.source = &.{};
            self.owns_source = true;
        }

        var tk = Tokenizer.init(self.source);
        errdefer self.diagnostic_offset = tk.diagnostic_pos;
        try parseInto(self, &tk, false);
    }

    /// Lossless full projection of a live revision, equal to
    /// `loadFullFromRecordStore` (or a full parse) of that revision's saved
    /// bytes. Every row is parsed as the eager parser parses it, with the same
    /// record body code, so ids, interning order, typed slots, arguments and
    /// indexes agree. No `RecordStore`, cursor hook or source copy is used.
    ///
    /// `header` is the effective file prefix through the HEADER section's
    /// `ENDSEC;` (BOM stripped); it is copied into `header`. `rows.next()`
    /// returns each live record's verbatim `#id=...;` span in saved order, or
    /// null at the end. Record spans must outlive this file. The caller sets
    /// `encoding` to the saved file's classification.
    pub fn loadFullFromLiveRows(
        self: *IfcFile,
        header: []const u8,
        rows: anytype,
        bounds: struct { rows: usize, max_id: u64, points: usize = 0, face_outer_bounds: usize = 0, polyloops: usize = 0, faces: usize = 0 },
    ) !void {
        var header_tokens = Tokenizer.init(header);
        const first = try header_tokens.next();
        if (first != .keyword or !std.ascii.eqlIgnoreCase(first.keyword, "ISO-10303-21")) return Error.NotStep;
        if (try header_tokens.next() != .semicolon) return Error.NotStep;
        const section = try header_tokens.next();
        if (section != .keyword or !std.ascii.eqlIgnoreCase(section.keyword, "HEADER")) return Error.MissingSection;
        if (try header_tokens.next() != .semicolon) return Error.MalformedToken;
        // Every helper the eager parser also calls is inlined here at the AIR
        // level, so each keeps one call site and the eager code is unchanged.
        try @call(.always_inline, Header_.parse, .{ &header_tokens, &self.header });
        if (self.header.schemaName() == null) return self.header.schemaError();

        const count = bounds.rows;
        if (count > std.math.maxInt(u32)) return Error.ResourceLimit;
        if (count != 0) {
            const dense_limit = std.math.mul(usize, count, 3) catch std.math.maxInt(usize);
            if (bounds.max_id <= dense_limit) {
                const dense_max = @max(@as(usize, @intCast(bounds.max_id)), count);
                self.id_rows = try self.allocator.alloc(u32, dense_max + 1);
                @memset(self.id_rows, std.math.maxInt(u32));
            } else {
                try @call(.always_inline, @TypeOf(self.by_id).ensureTotalCapacity, .{ &self.by_id, self.allocator, try capacity32(count) });
            }
            try @call(.always_inline, @TypeOf(self.ids).ensureTotalCapacityPrecise, .{ &self.ids, self.allocator, count });
            try @call(.always_inline, @TypeOf(self.type_ids).ensureTotalCapacityPrecise, .{ &self.type_ids, self.allocator, count });
            try @call(.always_inline, @TypeOf(self.sources).ensureTotalCapacityPrecise, .{ &self.sources, self.allocator, count });
            try @call(.always_inline, @TypeOf(self.args_offsets).ensureTotalCapacityPrecise, .{ &self.args_offsets, self.allocator, count + 1 });
        }
        // Same initial capacity as the eager parser: `typeCounts` iterates this map.
        try @call(.always_inline, @TypeOf(self.by_type).ensureTotalCapacity, .{ &self.by_type, self.allocator, 256 });
        const arena = self.arena.allocator();
        const typed = bounds.points + bounds.face_outer_bounds + bounds.polyloops + bounds.faces;
        // Reserve the per-row slots first so small argument slabs can share their arena block.
        try @call(.always_inline, @TypeOf(self.typed_slots).ensureTotalCapacityPrecise, .{ &self.typed_slots, arena, count + 1 });
        try @call(.always_inline, @TypeOf(self.args_data).ensureTotalCapacityPrecise, .{ &self.args_data, arena, @max((count -| typed) * 8, 1024) });
        try @call(.always_inline, @TypeOf(self.nested_args_data).ensureTotalCapacity, .{ &self.nested_args_data, arena, 64 });
        try @call(.always_inline, @TypeOf(self.cartesian_points).ensureTotalCapacityPrecise, .{ &self.cartesian_points, arena, @max(bounds.points, 1024) });
        try @call(.always_inline, @TypeOf(self.face_outer_bounds).ensureTotalCapacityPrecise, .{ &self.face_outer_bounds, arena, @max(bounds.face_outer_bounds, 1024) });
        try @call(.always_inline, @TypeOf(self.poly_loop_off).ensureTotalCapacityPrecise, .{ &self.poly_loop_off, arena, @max(bounds.polyloops + 1, 1024) });
        try @call(.always_inline, @TypeOf(self.face_off).ensureTotalCapacityPrecise, .{ &self.face_off, arena, @max(bounds.faces + 1, 1024) });
        const ref_hint = @max(@max(bounds.polyloops, bounds.faces) * 8, 1024);
        try @call(.always_inline, @TypeOf(self.poly_loop_refs).ensureTotalCapacityPrecise, .{ &self.poly_loop_refs, arena, ref_hint });
        try @call(.always_inline, @TypeOf(self.face_refs).ensureTotalCapacityPrecise, .{ &self.face_refs, arena, ref_hint });

        var type_rows: TypeRowCache = .{};
        while (try rows.next()) |record| {
            var tk = Tokenizer.init(record);
            switch (try tk.next()) {
                .ref_ => |s| {
                    const id = Tokenizer_.parseU64Decimal(s) orelse return Error.ValueOutOfRange;
                    try self.parseRecord(&tk, id, false, &type_rows, .live);
                },
                else => return Error.MalformedToken,
            }
            if (try tk.next() != .eof) return Error.MalformedToken;
        }
        try self.finishRecords(.live);
    }

    /// Project only semantic geometry entities from a compact record store.
    ///
    /// The store must outlive this file. Dense topology types remain source-backed and are decoded by
    /// `EntityCursor` into caller-owned product scratch. This temporary file
    /// therefore does not duplicate per-topology IDs, types, source slices,
    /// typed slots, hash indexes, or topology columns.
    pub fn loadFromRecordStore(self: *IfcFile, store: *const RecordStore) Error!void {
        self.owns_source = false;
        self.source_owned = &.{};
        self.source = store.source;
        self.record_store = store;
        self.encoding = character_decoder.classify(store.owned);
        errdefer {
            self.record_store = null;
            self.source = &.{};
            self.owns_source = true;
        }

        const schema = store.schema();
        self.header.file_schema = try self.allocator.dupe(u8, schema);
        self.header.schema_name = self.header.file_schema;

        const count = store.count();
        if (count > std.math.maxInt(u32)) return Error.ResourceLimit;
        self.projected_source_count = count;
        errdefer self.projected_source_count = null;
        const max_id = store.maxExpressId();
        const schema_meta = Schema.forName(schema);
        const TypeProjection = struct {
            kind: GeometryRowKind = .semantic,
            geometry_id: ?u16 = null,
        };
        const projected_types = try self.allocator.alloc(TypeProjection, store.typeIdCapacity());
        defer self.allocator.free(projected_types);
        @memset(projected_types, .{});

        var semantic_count: usize = 0;
        var complex_type: ?u16 = null;
        for (0..store.uniqueTypeCount()) |type_index| {
            const type_id = store.presentTypeIdAt(type_index) orelse return Error.MalformedToken;
            if (type_id >= projected_types.len) return Error.MalformedToken;
            const type_name = store.typeNameAt(type_index) orelse return Error.MalformedToken;
            // A complex instance has no type name and no argument list to
            // project. Its row resolves, and no reader asks for its values.
            const kind = geometryRowKind(schema_meta, type_name);
            projected_types[type_id].kind = kind;
            if (type_name.len == 0) complex_type = type_id;
            if (kind == .semantic) {
                semantic_count = std.math.add(
                    usize,
                    semantic_count,
                    @as(usize, store.typeInstanceCountAt(type_index)),
                ) catch return Error.MalformedToken;
            }
        }

        // Dense IDs are the common IFC encoding and give topology traversal an
        // O(1), 4-byte lookup. Sparse files retain entries only for skipped
        // records; semantic records already live in `by_id`.
        const dense_limit = std.math.mul(usize, count, 2) catch std.math.maxInt(usize);
        const dense_ids = max_id < std.math.maxInt(usize) and @as(usize, @intCast(max_id)) <= dense_limit;
        if (dense_ids) {
            self.record_rows = try self.allocator.alloc(u32, @as(usize, @intCast(max_id)) + 1);
            @memset(self.record_rows, std.math.maxInt(u32));
        } else {
            const skipped_count = count - semantic_count;
            try self.record_rows_sparse.ensureTotalCapacity(self.allocator, try capacity32(skipped_count));
        }

        // Only allocate a dense semantic ID table when semantic rows cover a
        // reasonable fraction of the ID space; otherwise a model with one wall
        // and millions of omitted properties would waste 4 bytes per omitted ID.
        const dense_semantic_limit = std.math.mul(usize, semantic_count, 3) catch std.math.maxInt(usize);
        const dense_semantic_ids = dense_ids and semantic_count != 0 and @as(usize, @intCast(max_id)) <= dense_semantic_limit;
        if (semantic_count != 0) {
            if (dense_semantic_ids) {
                self.id_rows = try self.allocator.alloc(u32, @as(usize, @intCast(max_id)) + 1);
                @memset(self.id_rows, std.math.maxInt(u32));
            } else {
                try self.by_id.ensureTotalCapacity(self.allocator, try capacity32(semantic_count));
            }
            try self.ids.ensureTotalCapacityPrecise(self.allocator, semantic_count);
            try self.type_ids.ensureTotalCapacityPrecise(self.allocator, semantic_count);
            try self.sources.ensureTotalCapacityPrecise(self.allocator, semantic_count);
            try self.args_offsets.ensureTotalCapacityPrecise(self.allocator, semantic_count + 1);
        }
        try self.by_type.ensureTotalCapacity(self.allocator, 256);
        try self.args_data.ensureTotalCapacityPrecise(self.arena.allocator(), @max(semantic_count * 5, 1024));
        try self.nested_args_data.ensureTotalCapacity(self.arena.allocator(), 64);

        var type_rows = TypeRowCache.init(self);
        var unreadable: std.ArrayListUnmanaged(record_store_mod.Unreadable) = .empty;
        defer unreadable.deinit(self.allocator);
        var check_arena: std.heap.ArenaAllocator = .init(self.allocator);
        defer check_arena.deinit();
        const ProjectState = struct {
            file: *IfcFile,
            store: *const RecordStore,
            projected_types: []TypeProjection,
            complex_type: ?u16,
            dense_ids: bool,
            dense_semantic_ids: bool,
            type_rows: *TypeRowCache,
            unreadable: *std.ArrayListUnmanaged(record_store_mod.Unreadable),
            check_arena: *std.heap.ArenaAllocator,

            // Chunk into bounded noinline activations so V8 tiers this projection
            // loop up from Liftoff to TurboFan within a single prepare().
            noinline fn projectChunk(s: *@This(), start: usize, end: usize) Error!void {
                var row = start;
                while (row < end) : (row += 1) {
                    const id = s.store.express_ids.at(row);
                    const record_type_id = s.store.typeIdAt(row) orelse return Error.MalformedToken;
                    if (record_type_id >= s.projected_types.len) return Error.MalformedToken;
                    const projection = &s.projected_types[record_type_id];
                    const record = s.store.recordAt(row) orelse return Error.MalformedToken;
                    const skip_decode = switch (projection.kind) {
                        .semantic => false,
                        .source_backed, .omitted => true,
                        .structural_activity => hasOmittedRepresentation(record),
                    };

                    if (s.dense_ids) {
                        if (s.file.record_rows[@intCast(id)] != std.math.maxInt(u32)) return Error.DuplicateId;
                        s.file.record_rows[@intCast(id)] = @intCast(row);
                    } else {
                        if (s.file.by_id.contains(id) or s.file.record_rows_sparse.contains(id)) {
                            return Error.DuplicateId;
                        }
                        if (skip_decode) {
                            try s.file.record_rows_sparse.put(s.file.allocator, id, @intCast(row));
                        }
                    }
                    if (skip_decode) {
                        if (record_type_id != s.complex_type) s.checkSkipped(record) catch |err| try s.note(row, err);
                        continue;
                    }

                    // Translate each record-store type once, on its first semantic row,
                    // preserving first-seen IDs without hashing every record's name.
                    const type_id = projection.geometry_id orelse blk: {
                        const type_name = s.store.typeAt(row) orelse return Error.MalformedToken;
                        const interned = try s.file.types.intern(s.file.allocator, type_name);
                        projection.geometry_id = interned;
                        break :blk interned;
                    };
                    const args_open = findArgsOpen(record) orelse return Error.MalformedToken;

                    const args_start = s.file.args_data.items.len;
                    try s.file.args_offsets.append(s.file.allocator, args_start);

                    const arg_source = s.file.parseProjected(record[args_open..]) catch |err| unread: {
                        try s.note(row, err);
                        s.file.args_data.shrinkRetainingCapacity(args_start);
                        break :unread record[args_open..];
                    };

                    try s.file.ids.append(s.file.allocator, id);
                    try s.file.type_ids.append(s.file.allocator, type_id);
                    try s.file.sources.append(s.file.allocator, arg_source);
                    const idx = try rowIndex(s.file.ids.items.len - 1);
                    if (s.dense_semantic_ids) {
                        s.file.id_rows[@intCast(id)] = idx;
                    } else {
                        try s.file.by_id.put(s.file.allocator, id, idx);
                    }
                    try s.type_rows.append(s.file, type_id, idx);
                }
            }

            fn checkSkipped(s: *@This(), record: []const u8) Error!void {
                const args_open = findArgsOpen(record) orelse return Error.MalformedToken;
                if (isPlainArguments(record[args_open..])) return;
                return s.checkSlow(record[args_open..]);
            }

            noinline fn checkSlow(s: *@This(), text: []const u8) Error!void {
                @branchHint(.cold);
                defer _ = s.check_arena.reset(.{ .retain_with_limit = 64 * 1024 });
                var args: std.ArrayListUnmanaged(Argument) = .empty;
                var nested: std.ArrayListUnmanaged(Argument) = .empty;
                var tk = Tokenizer.init(text);
                _ = try entity.parseArgsInto(&tk, s.check_arena.allocator(), &args, &nested);
                if (try tk.next() != .semicolon) return Error.MalformedToken;
            }

            fn note(s: *@This(), row: usize, reason: Error) Error!void {
                @branchHint(.cold);
                if (reason == error.OutOfMemory) return reason;
                try s.unreadable.append(s.file.allocator, .{ .row = @intCast(row), .reason = reason });
            }
        };
        var project_state = ProjectState{
            .file = self,
            .store = store,
            .projected_types = projected_types,
            .complex_type = complex_type,
            .dense_ids = dense_ids,
            .dense_semantic_ids = dense_semantic_ids,
            .type_rows = &type_rows,
            .unreadable = &unreadable,
            .check_arena = &check_arena,
        };
        var row: usize = 0;
        while (row < count) {
            const end = @min(row + 4096, count);
            try project_state.projectChunk(row, end);
            row = end;
        }

        try self.args_offsets.append(self.allocator, self.args_data.items.len);
        for (try store.keepUnreadable(unreadable.items)) |found| {
            try Damage.note(&self.damage, self.allocator, self, recordOf, store.express_ids.at(found.row), found.reason);
        }
        if (self.damage) |damage| try damage.settle(self);
    }

    fn recordOf(context: *const anyopaque, id: u64) ?Damage.Record {
        const self: *const IfcFile = @ptrCast(@alignCast(context));
        const instance = self.byId(id) orelse return null;
        return .{ .type_name = instance.type_name, .text = instance.source };
    }

    /// The arguments and the `;` of one record that a projection parses.
    fn parseProjected(self: *IfcFile, text: []const u8) Error![]const u8 {
        var tk = Tokenizer.init(text);
        const source = try entity.parseArgsInto(&tk, self.arena.allocator(), &self.args_data, &self.nested_args_data);
        if (!tk.take(';') and try tk.next() != .semicolon) return Error.MalformedToken;
        return source;
    }

    /// Project semantic rows supplied in saved order by a live revision view.
    ///
    /// `rows.next()` yields `LiveRow`s. A source-backed row with `base_row`
    /// set resolves through `store` like `loadFromRecordStore`; any other
    /// source-backed row resolves through the `LiveTopology` bound with
    /// `bindLive` while the file is rendered (native only). When `dense_rows`
    /// is false no ID table is built and every topology lookup goes through
    /// that binding, which suits a small scoped closure. WASM has no binding:
    /// its callers pass a per-preparation window store in which every
    /// source-backed row has a `base_row` (`edit/scoped_geometry.zig`).
    /// Semantic records are parsed from borrowed spans that must outlive this
    /// file.
    pub fn loadFromLiveRows(
        self: *IfcFile,
        store: *const RecordStore,
        schema_name: []const u8,
        rows: anytype,
        bounds: struct { max_id: u64, rows: usize, semantic_hint: usize, topology_hint: usize = 0, dense_rows: bool, type_capacity: usize },
    ) !void {
        self.owns_source = false;
        self.source_owned = &.{};
        self.source = store.source;
        self.record_store = store;
        self.encoding = character_decoder.classify(store.owned);
        errdefer {
            self.record_store = null;
            self.source = &.{};
            self.owns_source = true;
        }
        self.header.file_schema = try self.allocator.dupe(u8, schema_name);
        self.header.schema_name = self.header.file_schema;

        if (bounds.rows > std.math.maxInt(u32)) return Error.ResourceLimit;
        self.projected_source_count = bounds.rows;
        errdefer self.projected_source_count = null;
        const dense_limit = std.math.mul(usize, bounds.rows, 2) catch std.math.maxInt(usize);
        const dense_ids = bounds.dense_rows and bounds.max_id < std.math.maxInt(usize) and @as(usize, @intCast(bounds.max_id)) <= dense_limit;
        if (dense_ids) {
            self.record_rows = try self.allocator.alloc(u32, @as(usize, @intCast(bounds.max_id)) + 1);
            @memset(self.record_rows, std.math.maxInt(u32));
        } else if (bounds.dense_rows and bounds.topology_hint != 0) {
            // Sized once for the source-backed rows, instead of by growth.
            try self.record_rows_sparse.ensureTotalCapacity(self.allocator, try capacity32(bounds.topology_hint));
        }
        const hint = bounds.semantic_hint;
        if (hint != 0) {
            try self.by_id.ensureTotalCapacity(self.allocator, try capacity32(hint));
            try self.ids.ensureTotalCapacityPrecise(self.allocator, hint);
            try self.type_ids.ensureTotalCapacityPrecise(self.allocator, hint);
            try self.sources.ensureTotalCapacityPrecise(self.allocator, hint);
            try self.args_offsets.ensureTotalCapacityPrecise(self.allocator, hint + 1);
        }
        try self.by_type.ensureTotalCapacity(self.allocator, 256);
        try self.args_data.ensureTotalCapacityPrecise(self.arena.allocator(), @max(hint * 8, 1024));
        try self.nested_args_data.ensureTotalCapacity(self.arena.allocator(), 64);

        // Intern each schema type once, on its first semantic row, as
        // `loadFromRecordStore` does.
        const interned = try self.allocator.alloc(u16, bounds.type_capacity);
        defer self.allocator.free(interned);
        @memset(interned, std.math.maxInt(u16));
        var type_rows: TypeRowCache = .{};
        while (try rows.next()) |row| {
            if (row.type_id >= interned.len) continue;
            if (row.source_backed) {
                if (row.base_row) |base_row| {
                    if (dense_ids) {
                        self.record_rows[@intCast(row.id)] = base_row;
                    } else if (bounds.dense_rows) {
                        try self.record_rows_sparse.put(self.allocator, row.id, base_row);
                    }
                }
                continue;
            }
            if (dense_ids) if (row.base_row) |base_row| {
                self.record_rows[@intCast(row.id)] = base_row;
            };
            const type_id = if (interned[row.type_id] != std.math.maxInt(u16)) interned[row.type_id] else blk: {
                const id = try self.types.intern(self.allocator, row.type_name);
                interned[row.type_id] = id;
                break :blk id;
            };
            const args_open = findArgsOpen(row.record) orelse return Error.MalformedToken;
            const args_start = self.args_data.items.len;
            try self.args_offsets.append(self.allocator, args_start);
            const arg_source = self.parseProjected(row.record[args_open..]) catch |err| unread: {
                const damage = self.damage orelse return err;
                if (!damage.known.contains(row.id)) return err;
                self.args_data.shrinkRetainingCapacity(args_start);
                break :unread row.record[args_open..];
            };
            try self.ids.append(self.allocator, row.id);
            try self.type_ids.append(self.allocator, type_id);
            try self.sources.append(self.allocator, arg_source);
            const idx = try rowIndex(self.ids.items.len - 1);
            if (self.by_id.contains(row.id)) return Error.DuplicateId;
            try self.by_id.put(self.allocator, row.id, idx);
            try type_rows.append(self, type_id, idx);
            const my_args = self.args_data.items[args_start..self.args_data.items.len];
            if (my_args.len > 0 and my_args[0].value == .string) {
                const guid = my_args[0].value.string;
                if (guid.len == 22 and self.hasGlobalId(self.types.name(type_id))) {
                    try self.by_guid.put(self.allocator, guid, row.id);
                }
            }
        }
        try self.args_offsets.append(self.allocator, self.args_data.items.len);
    }

    /// Parse seed types and their transitive references only. The resolver uses
    /// the caller's existing ID index; no whole-file lookup or source copy.
    /// Output order follows the record store, matching the eager projection.
    pub fn loadDependencyProjection(
        self: *IfcFile,
        store: *const RecordStore,
        context: *const anyopaque,
        rowForId: *const fn (*const anyopaque, u64) ?u32,
        seeds: []const []const u8,
    ) !void {
        const Rows = struct {
            store: *const RecordStore,
            context: *const anyopaque,
            rowForId: *const fn (*const anyopaque, u64) ?u32,
            pub inline fn count(r: @This()) usize {
                return r.store.count();
            }
            pub inline fn typeAt(r: @This(), row: usize) ?[]const u8 {
                return r.store.typeAt(row);
            }
            pub inline fn recordAt(r: @This(), row: u32) ?[]const u8 {
                return r.store.recordAt(row);
            }
            pub inline fn find(r: @This(), id: u64) ?u32 {
                return r.rowForId(r.context, id);
            }
        };
        // Inlined so this entry point compiles to its original body.
        return @call(.always_inline, loadDependencyProjectionFrom, .{ self, Rows{ .store = store, .context = context, .rowForId = rowForId }, store.schema(), seeds, false });
    }

    // Legacy georeferencing needs inverse links. Include only relationships
    // naming a project/site, and follow only RelatingPropertyDefinition.
    // Traversing RelatedObjects would pull unrelated products and geometry
    // into the projection. Site records themselves are leaves.
    fn legacyDefinition(rows: anytype, row: u32) !?u32 {
        const record = rows.recordAt(row) orelse return Error.MalformedToken;
        const start = findArgsOpen(record) orelse return Error.MalformedToken;
        var tokens = Tokenizer.init(record[start..]);
        var owner = false;
        var depth: usize = 0;
        var attribute: usize = 0;
        while (true) switch (try tokens.next()) {
            .eof => return null,
            .l_paren => depth += 1,
            .r_paren => if (depth == 0) return null else {
                depth -= 1;
            },
            .comma => if (depth == 1) {
                attribute += 1;
            },
            .ref_ => |raw| {
                if (attribute != 4 and attribute != 5) continue;
                const id = Tokenizer_.parseU64Decimal(raw) orelse continue;
                if (attribute == 5) return if (owner) rows.find(id) else null;
                const name = rows.typeAt(rows.find(id) orelse continue) orelse continue;
                if (std.mem.eql(u8, name, "IFCPROJECT") or std.mem.eql(u8, name, "IFCSITE")) owner = true;
            },
            else => {},
        };
    }

    /// `loadDependencyProjection` over any row source in saved order, such as
    /// a pinned live revision. `rows` provides `count()`, `typeAt(row)`,
    /// `recordAt(row)` and `find(id)`. With `skip_inactive`, a row whose type
    /// is null (a tombstone or inactive reservation) is skipped; otherwise it
    /// is malformed input.
    pub fn loadDependencyProjectionFrom(self: *IfcFile, rows: anytype, schema: []const u8, seeds: []const []const u8, comptime skip_inactive: bool) !void {
        var selected: std.AutoHashMapUnmanaged(u32, void) = .empty;
        defer selected.deinit(self.allocator);
        var pending: std.ArrayList(u32) = .empty;
        defer pending.deinit(self.allocator);
        const legacy_map = Schema.forName(schema) == .ifc2x3 and for (seeds) |seed| {
            if (std.mem.eql(u8, seed, "IFCMAPCONVERSION")) break true;
        } else false;
        for (0..rows.count()) |row| {
            const name = rows.typeAt(row) orelse if (skip_inactive) continue else return Error.MalformedToken;
            for (seeds) |seed| if (std.mem.eql(u8, name, seed)) {
                if (legacy_map and std.mem.eql(u8, seed, "IFCSITE")) {
                    try selected.put(self.allocator, @intCast(row), {});
                    break;
                }
                if (legacy_map and std.mem.eql(u8, seed, "IFCRELDEFINESBYPROPERTIES")) {
                    const definition = try legacyDefinition(rows, @intCast(row)) orelse break;
                    try selected.put(self.allocator, @intCast(row), {});
                    try pending.append(self.allocator, definition);
                    break;
                }
                try pending.append(self.allocator, @intCast(row));
                break;
            };
        }
        var next: usize = 0;
        while (next < pending.items.len) : (next += 1) {
            const row = pending.items[next];
            const entry = try selected.getOrPut(self.allocator, row);
            if (entry.found_existing) continue;
            const record = rows.recordAt(row) orelse return Error.MalformedToken;
            const start = findArgsOpen(record) orelse return Error.MalformedToken;
            var tokens = Tokenizer.init(record[start..]);
            while (true) switch (try tokens.next()) {
                .eof => break,
                .ref_ => |raw| {
                    const id = Tokenizer_.parseU64Decimal(raw) orelse continue;
                    if (rows.find(id)) |dependency| {
                        if (!selected.contains(dependency)) try pending.append(self.allocator, dependency);
                    }
                },
                else => {},
            };
        }
        // Use the normal typed parser for the selected records, preserving point
        // representation and all validation/math in georeferencing unchanged.
        const ordered = try self.allocator.alloc(u32, selected.count());
        defer self.allocator.free(ordered);
        var it = selected.keyIterator();
        var n: usize = 0;
        while (it.next()) |row| : (n += 1) ordered[n] = row.*;
        std.mem.sortUnstable(u32, ordered, {}, std.sort.asc(u32));
        var source: std.Io.Writer.Allocating = .init(self.allocator);
        defer source.deinit();
        try source.writer.print("ISO-10303-21;HEADER;FILE_SCHEMA(('{s}'));ENDSEC;DATA;", .{schema});
        for (ordered) |row| try source.writer.writeAll(rows.recordAt(row).?);
        try source.writer.writeAll("ENDSEC;END-ISO-10303-21;");
        try self.loadFromBytes(source.written());
    }

    fn hasGlobalId(self: *const IfcFile, type_name: []const u8) bool {
        const schema = Schema.forName(self.header.schemaName() orelse "") orelse return false;
        const index = schema.entityIndex(type_name) orelse return false;
        return schema.hasGlobalId(index);
    }

    fn findArgsOpen(record: []const u8) ?usize {
        const start = @import("record_store.zig").argumentListStart(record) orelse return null;
        return start - 1;
    }

    fn parseInto(self: *IfcFile, tk: *Tokenizer, preserve_duplicate_ids: bool) Error!void {
        const first = try tk.next();
        if (first != .keyword or !std.ascii.eqlIgnoreCase(first.keyword, "ISO-10303-21")) {
            return Error.NotStep;
        }
        if (try tk.next() != .semicolon) return Error.NotStep;

        var iter_count: usize = 0;
        var parsed_data = false;
        while (true) : (iter_count += 1) {
            if (iter_count > 100) return Error.MalformedToken;
            const tok = try tk.next();
            switch (tok) {
                .eof => return Error.UnexpectedEof,
                .keyword => |kw| {
                    if (std.ascii.eqlIgnoreCase(kw, "HEADER")) {
                        if (try tk.next() != .semicolon) return Error.MalformedToken;
                        try Header_.parse(tk, &self.header);
                        if (self.header.schemaName() == null) {
                            return self.header.schemaError();
                        }
                    } else if (std.ascii.eqlIgnoreCase(kw, "DATA")) {
                        // This parser supports the ordinary single unparameterized
                        // DATA section. Reject another one instead of rebuilding
                        // per-file indexes and corrupting row sentinels.
                        if (parsed_data) return Error.MalformedToken;
                        parsed_data = true;
                        if (try tk.next() != .semicolon) return Error.MalformedToken;
                        try parseData(self, tk, preserve_duplicate_ids);
                    } else if (std.ascii.eqlIgnoreCase(kw, "END-ISO-10303-21")) {
                        if (try tk.next() != .semicolon) return Error.MalformedToken;
                        return;
                    } else {
                        return Error.MalformedToken;
                    }
                },
                else => return Error.MalformedToken,
            }
        }
    }

    fn parseData(self: *IfcFile, tk: *Tokenizer, preserve_duplicate_ids: bool) Error!void {
        const data_start = tk.position();
        const data = self.source[data_start..];
        const counts = countRecordsAndTypes(data).boundedBy(data.len);
        const est_count = counts.total;
        if (est_count > std.math.maxInt(u32)) return Error.ResourceLimit;
        if (est_count != 0) {
            // A u32 table remains competitive with the hash index up to about
            // three slots per entity, while avoiding hashing on every lookup.
            const dense_limit = std.math.mul(usize, est_count, 3) catch std.math.maxInt(usize);
            const probe_id = counts.last_id orelse std.math.maxInt(u64);
            const dense_max = if (probe_id <= std.math.maxInt(usize))
                @max(@as(usize, @intCast(probe_id)), est_count)
            else
                std.math.maxInt(usize);
            if (probe_id <= dense_limit and dense_max < std.math.maxInt(usize)) {
                self.id_rows = try self.allocator.alloc(u32, dense_max + 1);
                @memset(self.id_rows, std.math.maxInt(u32));
            } else {
                try self.by_id.ensureTotalCapacity(self.allocator, try capacity32(est_count));
            }
            try self.ids.ensureTotalCapacityPrecise(self.allocator, est_count);
            try self.type_ids.ensureTotalCapacityPrecise(self.allocator, est_count);
            try self.sources.ensureTotalCapacityPrecise(self.allocator, est_count);
            try self.args_offsets.ensureTotalCapacityPrecise(self.allocator, est_count + 1);
        }
        try self.by_type.ensureTotalCapacity(self.allocator, 256);
        const non_typed_est = est_count -| counts.typedTotal();
        const args_hint = @min(non_typed_est * 8, data.len / min_argument_bytes);
        try self.args_data.ensureTotalCapacityPrecise(self.arena.allocator(), @max(args_hint, 1024));
        try self.nested_args_data.ensureTotalCapacity(self.arena.allocator(), 64);

        try self.typed_slots.ensureTotalCapacityPrecise(self.arena.allocator(), est_count + 1);
        try self.cartesian_points.ensureTotalCapacityPrecise(self.arena.allocator(), @max(counts.points, 1024));
        try self.face_outer_bounds.ensureTotalCapacityPrecise(self.arena.allocator(), @max(counts.face_outer_bounds, 1024));
        try self.poly_loop_off.ensureTotalCapacityPrecise(self.arena.allocator(), @max(counts.polyloops + 1, 1024));
        try self.face_off.ensureTotalCapacityPrecise(self.arena.allocator(), @max(counts.faces + 1, 1024));
        const ref_hint = @max(@min(@max(counts.polyloops, counts.faces) * 8, data.len / min_reference_bytes), 1024);
        try self.poly_loop_refs.ensureTotalCapacityPrecise(self.arena.allocator(), ref_hint);
        try self.face_refs.ensureTotalCapacityPrecise(self.arena.allocator(), ref_hint);

        var type_rows = TypeRowCache.init(self);
        // Growing this map reads every key again, all over the source.
        if (type_rows.schema != null) try self.by_guid.ensureTotalCapacity(self.allocator, try capacity32(counts.guids));
        while (true) {
            try tk.skipTrivia();
            if (tk.takeRef()) |id| {
                try self.parseRecord(tk, id, preserve_duplicate_ids, &type_rows, .eager);
                continue;
            }
            const tok = try tk.next();
            switch (tok) {
                .eof => return Error.UnexpectedEof,
                .ref_ => |s| {
                    const id = Tokenizer_.parseU64Decimal(s) orelse return Error.ValueOutOfRange;
                    try self.parseRecord(tk, id, preserve_duplicate_ids, &type_rows, .eager);
                },
                .keyword => |kw| {
                    if (std.ascii.eqlIgnoreCase(kw, "ENDSEC")) {
                        if (try tk.next() != .semicolon) return Error.MalformedToken;
                        try self.finishRecords(.eager);
                        return;
                    }
                    return Error.MalformedToken;
                },
                else => return Error.MalformedToken,
            }
        }
    }

    /// One `#id=...;` record after its `#id` token. Shared by the eager parser and
    /// `loadFullFromLiveRows`; inlined so the eager loop keeps its shape. The
    /// live site inlines each helper (`siteCall`), so the eager helpers keep
    /// their single call site and the eager parser's generated code.
    inline fn parseRecord(self: *IfcFile, tk: *Tokenizer, id: u64, preserve_duplicate_ids: bool, type_rows: *TypeRowCache, comptime site: Site) Error!void {
        errdefer self.diagnostic_id = id;
        const duplicate_id = self.containsId(id);
        if (duplicate_id and !preserve_duplicate_ids) return Error.DuplicateId;
        if (!tk.take('=') and try tk.next() != .equals) return Error.MalformedToken;
        const plain_type = tk.takeTypeName();
        const type_tok: Tokenizer_.Token = if (plain_type) |name| .{ .keyword = name } else try tk.next();
        const is_complex = type_tok == .l_paren;
        if (type_tok != .keyword and !is_complex) return Error.MalformedToken;
        if (plain_type == null and !is_complex and siteCall(site, Tokenizer_.isExchangeMarker, .{type_tok.keyword})) {
            return Error.MalformedToken;
        }
        // Complex instances retain their complete parenthesized
        // body as `source`; an empty type name makes the
        // source-verbatim serializer reconstruct `#N=(...);`.
        const type_slice: []const u8 = if (is_complex) "" else type_tok.keyword;

        const type_id = if (type_rows.last_type_slice.len != 0 and
            std.mem.eql(u8, type_slice, type_rows.last_type_slice))
            type_rows.last_type_id
        else blk: {
            const interned = try self.types.intern(self.allocator, type_slice);
            if (type_slice.len != 0) {
                type_rows.last_type_slice = type_slice;
                type_rows.last_type_id = interned;
            }
            break :blk interned;
        };

        const args_start = self.args_data.items.len;
        try sitePush(site, &self.args_offsets, self.allocator, args_start);

        var typed_dec: ?TypedDecoded = null;
        const source = if (is_complex)
            try entity.parseComplexSource(tk, site == .live)
        else blk: {
            const kind = typedKindOf(type_slice);
            if (kind != .none) {
                typed_dec = try siteCall(site, parseTyped, .{ self, tk, kind, site });
            }
            break :blk if (typed_dec) |td|
                td.source
            else
                try entity.parseArgsInto(tk, self.arena.allocator(), &self.args_data, &self.nested_args_data);
        };
        if (!tk.take(';') and try tk.next() != .semicolon) return Error.MalformedToken;

        try sitePush(site, &self.ids, self.allocator, id);
        try sitePush(site, &self.type_ids, self.allocator, type_id);
        try sitePush(site, &self.sources, self.allocator, source);
        const slot: TypedSlot = if (typed_dec) |td|
            .{ .kind = td.kind, .idx = td.idx, .point_has_integer = td.point_has_integer }
        else
            .{ .kind = .none, .idx = 0 };
        try sitePush(site, &self.typed_slots, self.arena.allocator(), slot);

        const idx = try rowIndex(self.ids.items.len - 1);
        if (!duplicate_id) try siteCall(site, putIdRow, .{ self, id, idx });

        try type_rows.append(self, type_id, idx);

        // If this NON-TYPED instance has a GUID as its first
        // argument (true for most subtypes of IfcRoot: IfcWall,
        // IfcProject, IfcSite, ...), index by GUID. The four typed
        // types carry no GUID (and have empty args), so they skip
        // this. The first arg is a sub-slice of the shared args
        // slab.
        if (typed_dec == null and !is_complex) {
            const my_args = self.args_data.items[args_start..self.args_data.items.len];
            if (my_args.len > 0) {
                if (my_args[0].value == .string) {
                    const guid = my_args[0].value.string;
                    // Length alone cannot distinguish GlobalId from material names.
                    if (guid.len == 22 and type_rows.hasGlobalId(self, type_id)) {
                        try self.by_guid.put(self.allocator, guid, id);
                    }
                }
            }
        }
    }

    /// Row sentinels written at the end of the DATA section.
    inline fn finishRecords(self: *IfcFile, comptime site: Site) Error!void {
        try sitePush(site, &self.args_offsets, self.allocator, self.args_data.items.len);
        try sitePush(site, &self.poly_loop_off, self.arena.allocator(), self.poly_loop_refs.items.len);
        try sitePush(site, &self.face_off, self.arena.allocator(), self.face_refs.items.len);
    }

    fn parseTyped(self: *IfcFile, tk: *Tokenizer, kind: TypedKind, comptime site: Site) Error!?TypedDecoded {
        const start = tk.position();
        return switch (kind) {
            .point => siteCall(site, decodeCartesianPoint, .{ self, tk, start, site }),
            .face => siteCall(site, decodeFace, .{ self, tk, start, site }),
            .face_outer_bound => siteCall(site, decodeFaceOuterBound, .{ self, tk, start, site }),
            .polyloop => siteCall(site, decodePolyLoop, .{ self, tk, start, site }),
            .none => null,
        };
    }

    /// IFCCARTESIANPOINT((x,y[,z])). Falls back to generic path on mismatch.
    fn decodeCartesianPoint(self: *IfcFile, tk: *Tokenizer, start: usize, comptime site: Site) Error!?TypedDecoded {
        const snap = self.cartesian_points.items.len;
        const has_integer = siteCall(site, decodeCartesianPointInner, .{ self, tk, site }) catch |err| {
            tk.pos = start;
            self.cartesian_points.items.len = snap;
            if (err == error.OutOfMemory) return err;
            return null;
        };
        return .{
            .kind = .point,
            .idx = try rowIndex(snap),
            .source = tk.bufferSlice(start, tk.position()),
            .point_has_integer = has_integer,
        };
    }

    fn decodeCartesianPointInner(self: *IfcFile, tk: *Tokenizer, comptime site: Site) Error!bool {
        if (!tk.take('(') and try tk.next() != .l_paren) return error.MalformedToken;
        if (!tk.take('(') and try tk.next() != .l_paren) return error.MalformedToken;
        var p: CartesianPoint = .{ .c = .{ 0, 0, 0 }, .n = 0 };
        var has_integer = false;
        if (tk.peek() == ')') return error.MalformedToken;
        while (true) {
            if (p.n >= 3) return error.MalformedToken;
            const v: f64 = if (tk.takeNumber()) |number| exact: {
                if (!number.is_real) has_integer = true;
                break :exact number.value;
            } else switch (try tk.next()) {
                .real => |s| Tokenizer_.parseFiniteF64(s) orelse return error.ValueOutOfRange,
                .integer => |s| blk: {
                    has_integer = true;
                    break :blk @floatFromInt(siteCall(site, Tokenizer_.parseI64Decimal, .{s}) orelse return error.ValueOutOfRange);
                },
                else => return error.MalformedToken,
            };
            p.c[p.n] = v;
            p.n += 1;
            if (tk.take(',')) continue;
            if (tk.take(')')) break;
            switch (try tk.next()) {
                .comma => continue,
                .r_paren => break,
                else => return error.MalformedToken,
            }
        }
        if (!tk.take(')') and try tk.next() != .r_paren) return error.MalformedToken;
        try sitePush(site, &self.cartesian_points, self.arena.allocator(), p);
        return has_integer;
    }

    /// IFCFACEOUTERBOUND(#loop,.T.) — ref plus orientation enum.
    fn decodeFaceOuterBound(self: *IfcFile, tk: *Tokenizer, start: usize, comptime site: Site) Error!?TypedDecoded {
        const snap = self.face_outer_bounds.items.len;
        siteCall(site, decodeFaceOuterBoundInner, .{ self, tk, site }) catch |err| {
            tk.pos = start;
            self.face_outer_bounds.items.len = snap;
            if (err == error.OutOfMemory) return err;
            return null;
        };
        return .{ .kind = .face_outer_bound, .idx = try rowIndex(snap), .source = tk.bufferSlice(start, tk.position()) };
    }

    fn decodeFaceOuterBoundInner(self: *IfcFile, tk: *Tokenizer, comptime site: Site) Error!void {
        if (!tk.take('(') and try tk.next() != .l_paren) return error.MalformedToken;
        const loop_ref: u64 = tk.takeRef() orelse switch (try tk.next()) {
            .ref_ => |s| Tokenizer_.parseU64Decimal(s) orelse return error.ValueOutOfRange,
            else => return error.MalformedToken,
        };
        if (!tk.take(',') and try tk.next() != .comma) return error.MalformedToken;
        const orientation: []const u8 = switch (try tk.next()) {
            .enum_ => |e| e,
            else => return error.MalformedToken,
        };
        if (!tk.take(')') and try tk.next() != .r_paren) return error.MalformedToken;
        const bound: FaceOuterBound = .{ .loop_ref = loop_ref, .orientation = orientation };
        try sitePush(site, &self.face_outer_bounds, self.arena.allocator(), bound);
    }

    /// IFCPOLYLOOP((#p1,#p2,...)) — flat list of point refs.
    fn decodePolyLoop(self: *IfcFile, tk: *Tokenizer, start: usize, comptime site: Site) Error!?TypedDecoded {
        const snap = self.poly_loop_refs.items.len;
        siteCall(site, decodeRefListInner, .{ self, tk, &self.poly_loop_refs, site }) catch |err| {
            tk.pos = start;
            self.poly_loop_refs.items.len = snap;
            if (err == error.OutOfMemory) return err;
            return null;
        };
        try sitePush(site, &self.poly_loop_off, self.arena.allocator(), snap);
        return .{ .kind = .polyloop, .idx = try rowIndex(self.poly_loop_off.items.len - 1), .source = tk.bufferSlice(start, tk.position()) };
    }

    /// IFCFACE((#bound1,...)) — flat list of bound refs.
    fn decodeFace(self: *IfcFile, tk: *Tokenizer, start: usize, comptime site: Site) Error!?TypedDecoded {
        const snap = self.face_refs.items.len;
        siteCall(site, decodeRefListInner, .{ self, tk, &self.face_refs, site }) catch |err| {
            tk.pos = start;
            self.face_refs.items.len = snap;
            if (err == error.OutOfMemory) return err;
            return null;
        };
        try sitePush(site, &self.face_off, self.arena.allocator(), snap);
        return .{ .kind = .face, .idx = try rowIndex(self.face_off.items.len - 1), .source = tk.bufferSlice(start, tk.position()) };
    }

    /// Parse `((#ref,...))` into `slab`. Shared by IFCPOLYLOOP and IFCFACE.
    fn decodeRefListInner(self: *IfcFile, tk: *Tokenizer, slab: *std.ArrayListUnmanaged(u64), comptime site: Site) Error!void {
        if (!tk.take('(') and try tk.next() != .l_paren) return error.MalformedToken;
        if (!tk.take('(') and try tk.next() != .l_paren) return error.MalformedToken;
        if (tk.peek() != ')') {
            while (true) {
                const ref: u64 = tk.takeRef() orelse switch (try tk.next()) {
                    .ref_ => |s| Tokenizer_.parseU64Decimal(s) orelse return error.ValueOutOfRange,
                    else => return error.MalformedToken,
                };
                try sitePush(site, slab, self.arena.allocator(), ref);
                if (tk.take(',')) continue;
                if (tk.take(')')) break;
                switch (try tk.next()) {
                    .comma => continue,
                    .r_paren => break,
                    else => return error.MalformedToken,
                }
            }
        } else {
            _ = try tk.next();
        }
        if (!tk.take(')') and try tk.next() != .r_paren) return error.MalformedToken;
    }
};

/// The record-parser call site. The live loader (`loadFullFromLiveRows`)
/// inlines each eager-parser helper at the AIR level instead of calling it,
/// so no helper gains a call site and the eager parser compiles unchanged.
const Site = enum { eager, live };

inline fn siteCall(comptime site: Site, comptime function: anytype, args: anytype) @TypeOf(@call(.auto, function, args)) {
    return if (site == .live) @call(.always_inline, function, args) else @call(.auto, function, args);
}

/// `list.append` on the eager site. The live site appends through other
/// `ArrayList` methods, so the eager `append` instantiations keep their callers.
inline fn sitePush(comptime site: Site, list: anytype, allocator: std.mem.Allocator, item: anytype) std.mem.Allocator.Error!void {
    if (site == .live) {
        try list.ensureUnusedCapacity(allocator, 1);
        list.appendAssumeCapacity(item);
    } else try list.append(allocator, item);
}

/// Borrowed `by_type` row lists for low type ids during one indexing pass.
/// Only `getOrPut` can move map entries, and it may grow the map even when the
/// key already exists. Existing keys are therefore found with `getPtr`, which
/// never mutates, and `getOrPut` is used only to insert a missing key; that
/// insertion forgets every borrowed pointer.
const TypeRowCache = struct {
    lists: [512]?*std.ArrayListUnmanaged(u32) = @splat(null),
    /// Per-type GlobalId memo: 0 = unknown, 1 = false, 2 = true.
    guid_flags: [512]u8 = @splat(0),
    schema: ?Schema = null,
    last_type_slice: []const u8 = &.{},
    last_type_id: u16 = 0,

    fn init(file: *const IfcFile) TypeRowCache {
        return .{
            .schema = Schema.forName(file.header.schemaName() orelse ""),
        };
    }

    fn hasGlobalId(self: *TypeRowCache, file: *const IfcFile, type_id: u16) bool {
        if (type_id < self.guid_flags.len) {
            const flag = self.guid_flags[type_id];
            if (flag != 0) return flag == 2;
        }
        const result = if (self.schema) |s| blk: {
            const idx = s.entityIndex(file.types.name(type_id)) orelse break :blk false;
            break :blk s.hasGlobalId(idx);
        } else false;
        if (type_id < self.guid_flags.len) {
            self.guid_flags[type_id] = if (result) 2 else 1;
        }
        return result;
    }

    fn append(self: *TypeRowCache, file: *IfcFile, type_id: u16, row: u32) Error!void {
        if (type_id < self.lists.len) {
            if (self.lists[type_id]) |rows| return rows.append(file.allocator, row);
        }
        const rows = file.by_type.getPtr(type_id) orelse blk: {
            const gop = try file.by_type.getOrPut(file.allocator, type_id);
            std.debug.assert(!gop.found_existing);
            self.lists = @splat(null);
            gop.value_ptr.* = .empty;
            break :blk gop.value_ptr;
        };
        try rows.append(file.allocator, row);
        if (type_id < self.lists.len) self.lists[type_id] = rows;
    }
};

/// Hash-table capacities and compact row indexes use u32 internally. Keep the
/// conversion at one checked boundary so oversized native inputs fail with a
/// documented parser error instead of trapping in an integer cast.
fn capacity32(value: usize) Error!u32 {
    if (value > std.math.maxInt(u32)) return Error.ResourceLimit;
    return @intCast(value);
}

fn rowIndex(value: usize) Error!u32 {
    // maxInt(u32) is the missing-row sentinel in dense lookup tables.
    if (value >= std.math.maxInt(u32)) return Error.ResourceLimit;
    return @intCast(value);
}

/// Capacity hints from a lexical pre-parse scan of the DATA section. The
/// tokenizer stays authoritative: hints only size initial reservations, and
/// the columns grow if a hint is low.
const RecordCounts = struct {
    total: usize = 0,
    points: usize = 0,
    faces: usize = 0,
    face_outer_bounds: usize = 0,
    polyloops: usize = 0,
    /// Records whose first argument looks like a GlobalId.
    guids: usize = 0,
    /// Id of the final counted record, which selects the id index layout.
    last_id: ?u64 = null,

    fn typedTotal(self: RecordCounts) usize {
        return self.points + self.faces + self.face_outer_bounds + self.polyloops;
    }

    fn finish(self: RecordCounts, last_digits: []const u8) RecordCounts {
        var result = self;
        if (last_digits.len != 0) result.last_id = Tokenizer_.parseU64Decimal(last_digits);
        return result;
    }

    /// Bound hints by what `byte_len` DATA bytes can hold, so malformed input
    /// that repeats `#N=` outside strings and comments cannot reserve far
    /// more memory than it occupies. Well-formed DATA never needs more: the
    /// shortest record is `#1=A();`.
    fn boundedBy(self: RecordCounts, byte_len: usize) RecordCounts {
        var bounded = self;
        bounded.total = @min(self.total, byte_len / min_record_bytes);
        bounded.points = @min(self.points, bounded.total);
        bounded.faces = @min(self.faces, bounded.total);
        bounded.face_outer_bounds = @min(self.face_outer_bounds, bounded.total);
        bounded.polyloops = @min(self.polyloops, bounded.total);
        bounded.guids = @min(self.guids, bounded.total);
        return bounded;
    }
};

const min_record_bytes = "#1=A();".len;
/// A top-level argument occupies at least one token byte and one separator,
/// so these bounds only trim speculative hints, never needed capacity.
const min_argument_bytes = 2;
/// A reference in a typed loop or face list is at least `#1` plus a separator.
const min_reference_bytes = 3;

const _CountVec32 = @Vector(32, u8);
const count_use_simd = builtin.mode != .debug and std.simd.suggestVectorLength(u8) != null;

/// Finds `=` and `/` bytes outside STEP strings. `=` occurs once per record,
/// unlike the `#` of its references. A doubled apostrophe inside a
/// string toggles the state twice with no byte between, so quote parity alone
/// tracks strings; an unterminated string runs to the end.
/// SIMD only in optimized builds with vector support; Debug and baseline wasm use scalar.
const CountScanner = struct {
    src: []const u8,
    /// Start of the last 32-byte block that produced an event. Later events
    /// in the same block reuse its mask.
    block: usize = 0,
    /// Events outside strings in `block`.
    events: u32 = 0,
    /// String state after the last byte of `block`.
    block_ends_in_string: bool = false,
    cached: bool = false,

    /// Index of the next event at or after `from`, or `src.len`. `from` must
    /// be outside a string and comment. Bytes skipped since the previous
    /// event must contain no apostrophe unless `forget` was called.
    fn next(self: *CountScanner, from: usize) usize {
        const src = self.src;
        var i = from;
        var in_string = false;
        if (count_use_simd) {
            if (self.cached and from >= self.block and from - self.block < 32) {
                const pending = self.events & (~@as(u32, 0) << @intCast(from - self.block));
                if (pending != 0) return self.block + @ctz(pending);
                i = self.block + 32;
                in_string = self.block_ends_in_string;
            }
            self.cached = false;
            while (src.len - i >= 32) {
                const chunk: _CountVec32 = @as(*const [32]u8, @ptrCast(src.ptr + i)).*;
                // Logical bitCast order gives source lane zero the low bit on
                // every target, matching the following ctz position scan.
                const quotes: u32 = @bitCast(chunk == @as(_CountVec32, @splat('\'')));
                const events = @as(u32, @bitCast(chunk == @as(_CountVec32, @splat('=')))) |
                    @as(u32, @bitCast(chunk == @as(_CountVec32, @splat('/'))));
                // Bit k is set when byte k lies inside a string.
                var inside = prefixXor(quotes);
                if (in_string) inside = ~inside;
                in_string = inside >> 31 != 0;
                const outside_events = events & ~inside;
                if (outside_events != 0) {
                    self.* = .{
                        .src = src,
                        .block = i,
                        .events = outside_events,
                        .block_ends_in_string = in_string,
                        .cached = true,
                    };
                    return i + @ctz(outside_events);
                }
                i += 32;
            }
        }
        while (i < src.len) : (i += 1) {
            switch (src[i]) {
                '\'' => in_string = !in_string,
                '=', '/' => if (!in_string) return i,
                else => {},
            }
        }
        return src.len;
    }

    /// Call after skipping bytes that may contain apostrophes.
    fn forget(self: *CountScanner) void {
        self.cached = false;
    }
};

/// Inclusive prefix parity: bit k is the XOR of bits 0 through k.
inline fn prefixXor(bits: u32) u32 {
    var x = bits;
    x ^= x << 1;
    x ^= x << 2;
    x ^= x << 4;
    x ^= x << 8;
    x ^= x << 16;
    return x;
}

/// Count `#<digits>=` records and typed mesh types in one scan. Pre-sizes
/// indexes. Strings (with doubled-apostrophe escapes) and `/* */` comments
/// are skipped exactly as the tokenizer skips them, so quoted text cannot
/// inflate reservations. Unterminated strings or comments end the scan; the
/// tokenizer reports the error.
fn countRecordsAndTypes(src: []const u8) RecordCounts {
    var r: RecordCounts = .{};
    var last_digits: []const u8 = "";

    var scanner: CountScanner = .{ .src = src };
    var i: usize = 0;
    const len = src.len;
    while (true) {
        i = scanner.next(i);
        if (i >= len) break;
        switch (src[i]) {
            '/' => {
                if (i + 1 < len and src[i + 1] == '*') {
                    const close = std.mem.indexOfPos(u8, src, i + 2, "*/") orelse return r.finish(last_digits);
                    i = close + 2;
                    scanner.forget();
                } else {
                    i += 1;
                }
                continue;
            },
            else => {},
        }

        // A string ends in an apostrophe and a comment in a slash, so digits
        // and a `#` directly before the `=` are outside both.
        var digits = i;
        while (digits > 0 and Tokenizer_.isDigit(src[digits - 1])) digits -= 1;
        if (digits == i or digits == 0 or src[digits - 1] != '#') {
            i += 1;
            continue;
        }
        r.total += 1;
        last_digits = src[digits..i];

        var k = i + 1;
        while (k < len and (src[k] == ' ' or src[k] == '\t')) k += 1;
        const kw_start = k;
        if (k < len and Tokenizer_.isIdentStart(src[k])) {
            k += Tokenizer_.identRunLen(src, k);
            while (k < len and (Tokenizer_.isIdentChar(src[k]) or src[k] == '-')) k += 1;
        }
        const kw = src[kw_start..k];
        if (kw.len == 7) {
            if (isTypeName(kw, "IFCFACE")) r.faces += 1;
        } else if (kw.len == 11) {
            if (isTypeName(kw, "IFCPOLYLOOP")) r.polyloops += 1;
        } else if (kw.len == 17) {
            if (isTypeName(kw, "IFCCARTESIANPOINT")) {
                r.points += 1;
            } else if (isTypeName(kw, "IFCFACEOUTERBOUND")) {
                r.face_outer_bounds += 1;
            }
        }
        // A GlobalId has 22 characters and its first is at most 3.
        if (len - k > 25 and src[k] == '(' and src[k + 1] == '\'' and src[k + 24] == '\'' and
            src[k + 2] -% '0' <= 3) r.guids += 1;
        i = k;
    }
    return r.finish(last_digits);
}

/// Nearly every file writes type names in upper case.
inline fn isTypeName(text: []const u8, comptime upper: []const u8) bool {
    return std.mem.eql(u8, text, upper) or std.ascii.eqlIgnoreCase(text, upper);
}

/// Map type name to typed kind via length switch (7/11/17/17).
fn typedKindOf(type_slice: []const u8) TypedKind {
    return switch (type_slice.len) {
        7 => if (isTypeName(type_slice, "IFCFACE")) .face else .none,
        11 => if (isTypeName(type_slice, "IFCPOLYLOOP")) .polyloop else .none,
        17 => if (isTypeName(type_slice, "IFCCARTESIANPOINT")) .point else if (isTypeName(type_slice, "IFCFACEOUTERBOUND")) .face_outer_bound else .none,
        else => .none,
    };
}

/// Rows decoded directly from RecordStore during geometry preparation. The
/// final three avoid materializing large nested numeric Argument trees.
fn isSourceBackedTopology(type_slice: []const u8) bool {
    if (typedKindOf(type_slice) != .none) return true;
    return switch (type_slice.len) {
        22 => std.ascii.eqlIgnoreCase(type_slice, "IFCTRIANGULATEDFACESET"),
        23 => std.ascii.eqlIgnoreCase(type_slice, "IFCCARTESIANPOINTLIST3D") or
            std.ascii.eqlIgnoreCase(type_slice, "IFCINDEXEDPOLYGONALFACE"),
        else => false,
    };
}

/// The records of `store` that cannot be read, from the projection that found
/// them or else from a scan. They do not change, so the store keeps them.
pub fn unreadableRecords(store: *const RecordStore) Error![]const record_store_mod.Unreadable {
    if (store.unreadable.load(.acquire)) |found| return found.items;
    var unreadable: std.ArrayListUnmanaged(record_store_mod.Unreadable) = .empty;
    defer unreadable.deinit(store.allocator);
    for (0..store.count()) |row| {
        if ((store.typeAt(row) orelse continue).len == 0) continue;
        checkRecord(store.allocator, store.recordAt(row).?) catch |err| {
            if (err == error.OutOfMemory) return err;
            try unreadable.append(store.allocator, .{ .row = @intCast(row), .reason = err });
        };
    }
    return store.keepUnreadable(unreadable.items);
}

/// Fails when `record` holds a value that cannot be read.
pub fn checkRecord(allocator: std.mem.Allocator, record: []const u8) Error!void {
    const args_open = IfcFile.findArgsOpen(record) orelse return Error.MalformedToken;
    if (isPlainArguments(record[args_open..])) return;
    var arena: std.heap.ArenaAllocator = .init(allocator);
    defer arena.deinit();
    var args: std.ArrayListUnmanaged(Argument) = .empty;
    var nested: std.ArrayListUnmanaged(Argument) = .empty;
    var tk = Tokenizer.init(record[args_open..]);
    _ = try entity.parseArgsInto(&tk, arena.allocator(), &args, &nested);
    if (try tk.next() != .semicolon) return Error.MalformedToken;
}

/// True for the numbers, references and enumerations that nearly all topology
/// consists of, in their usual spelling. False says nothing: the parser decides.
fn isPlainArguments(text: []const u8) bool {
    var i: usize = 1;
    var depth: usize = 1;
    while (i < text.len) {
        switch (text[i]) {
            ' ', '\n', '\r' => {
                i += 1;
                continue;
            },
            '(' => {
                depth += 1;
                if (depth > 8) return false;
                i += 1;
                continue;
            },
            '#' => {
                const start = i + 1;
                i = digitsEnd(text, start);
                if (i == start or i - start > 18) return false;
            },
            '-', '0'...'9' => {
                const start = i + @intFromBool(text[i] == '-');
                i = digitsEnd(text, start);
                if (i == start or i - start > 18) return false;
                if (i < text.len and text[i] == '.') {
                    const fraction = i + 1;
                    i = digitsEnd(text, fraction);
                    if (i - fraction > 30) return false;
                    if (i < text.len and text[i] == 'E') {
                        i += 1;
                        if (i < text.len and (text[i] == '-' or text[i] == '+')) i += 1;
                        const exponent = i;
                        i = digitsEnd(text, exponent);
                        if (i == exponent or i - exponent > 2) return false;
                    }
                }
            },
            '.' => {
                const start = i + 1;
                i = start;
                while (i < text.len and text[i] >= 'A' and text[i] <= 'Z') i += 1;
                if (i == start or i >= text.len or text[i] != '.') return false;
                i += 1;
            },
            '$', '*' => i += 1,
            '\'' => {
                // An escape or doubled apostrophe (including split across CR/LF) needs the parser.
                i = Tokenizer_.plainStringEnd(text, i + 1);
                if (i == text.len or text[i] != '\'' or Tokenizer_.doubledQuoteEnd(text, i) != null) return false;
                i += 1;
            },
            'A'...'Z' => {
                // Simple typed wrappers such as IFCLABEL('x') or IFCREAL(1.5).
                const start = i;
                while (i < text.len and ((text[i] >= 'A' and text[i] <= 'Z') or (text[i] >= '0' and text[i] <= '9') or text[i] == '_')) i += 1;
                if (i >= text.len or text[i] != '(') return false;
                if (Tokenizer_.isExchangeMarker(text[start..i])) return false;
                depth += 1;
                if (depth > 8) return false;
                i += 1;
                continue;
            },
            else => return false,
        }
        while (true) : (i += 1) {
            if (i >= text.len) return false;
            switch (text[i]) {
                ' ', '\n', '\r' => {},
                ')' => {
                    depth -= 1;
                    if (depth == 0) return i + 1 < text.len and text[i + 1] == ';';
                },
                ',' => {
                    i += 1;
                    break;
                },
                else => return false,
            }
        }
    }
    return false;
}

fn digitsEnd(text: []const u8, start: usize) usize {
    var i = start;
    while (i < text.len and text[i] -% '0' <= 9) i += 1;
    return i;
}

/// Successful typed decode: column kind, index, and verbatim source slice.
const TypedDecoded = struct {
    kind: TypedKind,
    idx: u32,
    source: []const u8,
    point_has_integer: bool = false,
};

/// Recover exact integer tokens on demand while retaining the compact f64 point
/// column used by geometry. `source` was already validated by the typed decoder.
fn materializePointCoordinates(list: []Argument, point: CartesianPoint, source: []const u8) void {
    var tk = Tokenizer.init(source);
    _ = tk.next() catch unreachable; // outer '('
    _ = tk.next() catch unreachable; // coordinate list '('
    for (list, 0..) |*arg, i| {
        if (i != 0) _ = tk.next() catch unreachable; // ','
        arg.* = .{ .value = switch (tk.next() catch unreachable) {
            .integer => |raw| .{ .integer = Tokenizer_.parseI64Decimal(raw) orelse unreachable },
            .real => .{ .real = point.c[i] },
            else => unreachable,
        } };
    }
}

/// Build one top-level list-of-refs arg (the IFCPOLYLOOP / IFCFACE shape) on
/// `arena`: a single-element slice whose sole arg is a `.list` of `.ref_`
/// values. Used by `IfcFile.materializeTypedArgsAt`.
fn materializeRefListArg(arena: std.mem.Allocator, refs: []const u64) std.mem.Allocator.Error![]const Argument {
    const list = try arena.alloc(Argument, refs.len);
    for (refs, 0..) |r, i| list[i] = .{ .value = .{ .ref_ = r } };
    const args = try arena.alloc(Argument, 1);
    args[0] = .{ .value = .{ .list = list } };
    return args;
}

test "IfcFile: minimal IFC4 file" {
    const allocator = std.testing.allocator;
    const src =
        \\ISO-10303-21;
        \\HEADER;
        \\FILE_DESCRIPTION((''),'2;1');
        \\FILE_NAME('test.ifc','2024-01-01',('a'),('a'),'a','a','');
        \\FILE_SCHEMA(('IFC4'));
        \\ENDSEC;
        \\DATA;
        \\#1=IFCPROJECT('guid-1aaaaaaaaaaaaaaaa',#2,'Project',$,$,$,$,$);
        \\#2=IFCOWNERHISTORY(#3,#4,$,.ADDED.,$,$,$,0);
        \\#3=IFCPERSONANDORGANIZATION(#5,#6,$);
        \\#4=IFCAPPLICATION(#5,'0.0','app','app');
        \\#5=IFCPERSON($,$,$,$,$,$,$,$);
        \\#6=IFCORGANIZATION($,$,$,$,$);
        \\ENDSEC;
        \\END-ISO-10303-21;
    ;
    var file = try @import("parser.zig").parseBytes(allocator, src, "test.ifc");
    defer file.deinit();
    try std.testing.expectEqualStrings("IFC4", file.header.schemaName().?);
    try std.testing.expectEqual(@as(usize, 6), file.instanceCount());
    try std.testing.expectEqual(@as(usize, 7), file.id_rows.len);
    try std.testing.expectEqual(@as(usize, 0), file.by_id.count());
    const proj = file.byGuid("guid-1aaaaaaaaaaaaaaaa").?;
    try std.testing.expectEqualStrings("IFCPROJECT", proj.type_name);
    try std.testing.expectEqual(@as(u32, 1), proj.id);
    try std.testing.expectEqual(@as(u32, 2), file.refAt(proj, 1).?.id);
    try std.testing.expect(file.refAt(proj, 0) == null);
    try std.testing.expect(file.refAt(proj, proj.args.len) == null);

    var it = file.byType("IFCPROJECT");
    try std.testing.expectEqual(@as(usize, 1), it.count());
    const w = it.next().?;
    try std.testing.expectEqual(@as(u32, 1), w.id);
    try std.testing.expectEqual(@as(?EntityInstance, null), it.next());

    var it2 = file.byType("ifcwall"); // case-insensitive
    try std.testing.expectEqual(@as(usize, 0), it2.count());
    try std.testing.expectEqual(@as(?EntityInstance, null), it2.next());
}

test "IfcFile: materializeTypedArgsAt reproduces the generic arg shape" {
    const allocator = std.testing.allocator;
    const src =
        \\ISO-10303-21;
        \\HEADER;
        \\FILE_DESCRIPTION((''),'2;1');
        \\FILE_NAME('t','2024',('a'),('a'),'a','a','');
        \\FILE_SCHEMA(('IFC4'));
        \\ENDSEC;
        \\DATA;
        \\#1=IFCCARTESIANPOINT((1.0,2.0,3.0));
        \\#3=IFCPOLYLOOP((#1,#1,#1));
        \\#4=IFCFACEOUTERBOUND(#3,.T.);
        \\#5=IFCCLOSEDSHELL(());
        \\ENDSEC;
        \\END-ISO-10303-21;
    ;
    var file = try @import("parser.zig").parseBytes(allocator, src, "t");
    defer file.deinit();

    // Cartesian point -> 1 list arg of 3 reals.
    var arena: std.heap.ArenaAllocator = .init(allocator);
    defer arena.deinit();
    const a1 = (try file.materializeTypedArgsAt(arena.allocator(), file.rowById(1).?)).?;
    try std.testing.expectEqual(@as(usize, 1), a1.len);
    const l1 = switch (a1[0].value) {
        .list => |l| l,
        else => unreachable,
    };
    try std.testing.expectEqual(@as(usize, 3), l1.len);
    try std.testing.expectEqual(@as(f64, 2.0), l1[1].value.real);

    // Polyloop -> 1 list arg of refs.
    const a3 = (try file.materializeTypedArgsAt(arena.allocator(), file.rowById(3).?)).?;
    try std.testing.expectEqual(@as(u32, 1), a3[0].value.list[0].value.ref_);

    // Face outer bound -> ref + enum (2 args).
    const a4 = (try file.materializeTypedArgsAt(arena.allocator(), file.rowById(4).?)).?;
    try std.testing.expectEqual(@as(usize, 2), a4.len);
    try std.testing.expectEqual(@as(u32, 3), a4[0].value.ref_);
    try std.testing.expectEqualStrings(".T.", a4[1].value.enum_);

    // Ordinary and out-of-range rows -> null (nothing to materialize).
    try std.testing.expect(try file.materializeTypedArgsAt(arena.allocator(), file.rowById(5).?) == null);
    try std.testing.expect(try file.materializeTypedArgsAt(arena.allocator(), 999) == null);
}

/// Byte-at-a-time model of the tokenizer's string and comment rules.
fn referenceRecordCount(src: []const u8, last_id: *?u64) usize {
    var count: usize = 0;
    var i: usize = 0;
    while (i < src.len) {
        switch (src[i]) {
            '\'' => {
                i += 1;
                while (i < src.len) : (i += 1) {
                    if (src[i] != '\'') continue;
                    if (i + 1 < src.len and src[i + 1] == '\'') {
                        i += 1;
                        continue;
                    }
                    break;
                } else return count;
                i += 1;
            },
            '/' => {
                if (i + 1 < src.len and src[i + 1] == '*') {
                    i = (std.mem.indexOfPos(u8, src, i + 2, "*/") orelse return count) + 2;
                } else i += 1;
            },
            '#' => {
                var j = i + 1;
                while (j < src.len and std.ascii.isDigit(src[j])) j += 1;
                if (j > i + 1 and j < src.len and src[j] == '=') {
                    count += 1;
                    last_id.* = Tokenizer_.parseU64Decimal(src[i + 1 .. j]);
                }
                i = @max(j, i + 1);
            },
            else => i += 1,
        }
    }
    return count;
}

test "record prescan matches a byte-at-a-time model on random input" {
    var prng: std.Random.DefaultPrng = .init(0x5eed_1fc);
    const random = prng.random();
    const alphabet = "#'/*=1Ax; '#";
    var buffer: [400]u8 = undefined;
    for (0..3000) |_| {
        const len = random.uintLessThan(usize, buffer.len);
        for (buffer[0..len]) |*byte| byte.* = alphabet[random.uintLessThan(usize, alphabet.len)];
        const data = buffer[0..len];
        var last_id: ?u64 = null;
        const counts = countRecordsAndTypes(data);
        try std.testing.expectEqual(referenceRecordCount(data, &last_id), counts.total);
        try std.testing.expectEqual(last_id, counts.last_id);
    }
}

test "record prescan hints count types and GlobalIds" {
    const counts = countRecordsAndTypes("#1=IFCWALL('0123456789abcdefghijkl',$);#2= ifcface((#9));#3=IFCPOLYLOOP((#9));" ++
        "#4=IFCCARTESIANPOINT((0.,0.));#5=IFCFACEOUTERBOUND(#3,.T.);#6=IFCLABEL('0123456789');#7=IFCMATERIAL('Concrete, cast in place');" ++
        "/*#8=IFCFACE((#9));*/#9=IFC-FACE('#10=IFCFACE');#11=IFCDOOR('0123456789abcdefghijkl'");
    try std.testing.expectEqual(RecordCounts{
        .total = 9,
        .points = 1,
        .faces = 1,
        .face_outer_bounds = 1,
        .polyloops = 1,
        .guids = 1,
        .last_id = 11,
    }, counts);
}

test "values between unusual separators read as they do in compact records" {
    const head = "ISO-10303-21;HEADER;FILE_SCHEMA(('IFC4'));ENDSEC;DATA;";
    const tail = "ENDSEC;END-ISO-10303-21;";
    const compact = head ++ "#1=IFCCARTESIANPOINT((1.,-2,3.5E1));#2=IFCPOLYLOOP((#1,#1));#3=IFCFACEOUTERBOUND(#2,.T.);#4=IFCFACE((#3));" ++
        "#5=IFCWALL('0123456789abcdefghijkl',$,'a',*,#1,(1,2.,(#1,'b')),IFCREAL(-0.),7);" ++ tail;
    const spaced = head ++ "\n#1 = IFCCARTESIANPOINT ( ( 1. , -2 , 3.5E1 ) ) ;\n#2 =ifcpolyloop( (#1 ,/* c */ #1) );#3= IFCFACEOUTERBOUND( #2 , .T. );\r\n#4=IFCFACE(( #3 ));" ++
        "#5=IFCWALL( '0123456789abcdefghijkl'\n,$ , 'a' , * , #1 , ( 1 , 2. , ( #1 , 'b' ) ) , IFCREAL( -0. ) , 7 ) ; " ++ tail;
    var files: [2]IfcFile = .{ .init(std.testing.allocator, ""), .init(std.testing.allocator, "") };
    defer for (&files) |*file| file.deinit();
    for (&files, [_][]const u8{ compact, spaced }) |*file, text| {
        try file.loadFromBytes(text);
        try std.testing.expectEqual(5, file.instanceCount());
        try std.testing.expectEqual(CartesianPoint{ .c = .{ 1, -2, 35 }, .n = 3 }, file.cartesianPointAt(1).?);
        try std.testing.expect(file.typed_slots.items[0].point_has_integer);
        try std.testing.expectEqualSlices(u64, &.{ 1, 1 }, file.polyLoopAt(2).?);
        try std.testing.expectEqual(2, file.faceOuterBoundAt(3).?.loop_ref);
        try std.testing.expectEqualSlices(u64, &.{3}, file.faceBoundRefsAt(4).?);
        try std.testing.expectEqual(5, file.byGuid("0123456789abcdefghijkl").?.id);
    }
    try std.testing.expectEqualDeep(files[0].byId(5).?.args, files[1].byId(5).?.args);
}

test "a point with more than three coordinates is its first three, parsed or in the source" {
    const bytes = "ISO-10303-21;HEADER;FILE_SCHEMA(('IFC4'));ENDSEC;DATA;#1=IFCCARTESIANPOINT((1.,2,3.,4.));#2=IFCCARTESIANPOINT(( 1. , 2. , 3. , 4 , 5. ));#3=IFCDIRECTION((1.,2.,3.,4.));ENDSEC;END-ISO-10303-21;";
    var eager: IfcFile = .init(std.testing.allocator, "");
    defer eager.deinit();
    try eager.loadFromBytes(bytes);
    var store = try RecordStore.initOwned(std.testing.allocator, try std.testing.allocator.dupe(u8, bytes));
    defer store.deinit();
    var compact: IfcFile = .init(std.testing.allocator, "");
    defer compact.deinit();
    try compact.loadFromRecordStore(&store);
    for ([_]*const IfcFile{ &eager, &compact }) |file| {
        for ([_]u64{ 1, 2 }) |id| try std.testing.expectEqual(CartesianPoint{ .c = .{ 1, 2, 3 }, .n = 3 }, file.cartesianPointAt(id).?);
        try std.testing.expectEqual(null, file.cartesianPointAt(3));
    }
}

test "the quick check accepts nothing that the parser refuses" {
    const pieces = [_][]const u8{ "(", ")", ",", "1", "-", "+", ".", "2.5", "E", "e", "#", "7", "$", "*", ".T.", ".x.", " ", "\n", ";", "'a'", "'b;,'", "''", "\\", "/**/", "1.E400", "123456789012345678", "0", "IFCLABEL(", "ENDSEC(" };
    var random: std.Random.DefaultPrng = .init(7);
    var accepted: usize = 0;
    for (0..200_000) |_| {
        var buffer: [256]u8 = undefined;
        var record: std.Io.Writer = .fixed(&buffer);
        // Mostly plausible lists, so that many are accepted.
        try record.writeAll("(");
        for (0..random.random().uintLessThan(usize, 5) + 1) |i| {
            if (i != 0 and random.random().uintLessThan(u8, 12) != 0) try record.writeAll(",");
            for (0..random.random().uintLessThan(usize, 3) + 1) |_| try record.writeAll(pieces[random.random().uintLessThan(usize, pieces.len)]);
        }
        try record.writeAll(");");
        const text = record.buffered();
        if (!isPlainArguments(text)) continue;
        accepted += 1;
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        var args: std.ArrayListUnmanaged(Argument) = .empty;
        var nested: std.ArrayListUnmanaged(Argument) = .empty;
        var tk = Tokenizer.init(text);
        errdefer std.debug.print("accepted: {s}\n", .{text});
        _ = try entity.parseArgsInto(&tk, arena.allocator(), &args, &nested);
        try std.testing.expectEqual(.semicolon, std.meta.activeTag(try tk.next()));
    }
    try std.testing.expect(accepted > 1000);
}

test "loadFromRecordStore omits non-geometric entities and keeps projection memory bounded (#299)" {
    const a = std.testing.allocator;
    const LimitedAllocator = @import("../limited_allocator.zig").LimitedAllocator;

    const buildDoc = struct {
        fn run(allocator: std.mem.Allocator, extra_per_kind: usize) ![]u8 {
            var out: std.Io.Writer.Allocating = .init(allocator);
            errdefer out.deinit();
            const w = &out.writer;
            try w.writeAll(
                \\ISO-10303-21;HEADER;FILE_SCHEMA(('IFC4'));ENDSEC;DATA;
                \\#1=IFCPROJECT('0000000000000000000001',#2,'P',$,$,$,$,(#8),#5);
                \\#2=IFCOWNERHISTORY(#3,#4,$,.ADDED.,$,$,$,0);
                \\#3=IFCPERSONANDORGANIZATION(#11,#12,$);
                \\#4=IFCAPPLICATION(#12,'1.0','app','app');
                \\#5=IFCUNITASSIGNMENT((#6));
                \\#6=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);
                \\#7=IFCCARTESIANPOINT((0.,0.,0.));
                \\#8=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-05,#9,$);
                \\#9=IFCAXIS2PLACEMENT3D(#7,$,$);
                \\#10=IFCLOCALPLACEMENT($,#9);
                \\#11=IFCPERSON($,'Doe','Jane',$,$,$,$,$);
                \\#12=IFCORGANIZATION($,'Org',$,$,$);
                \\#13=IFCBLOCK(#9,4.,0.2,3.);
                \\#14=IFCSHAPEREPRESENTATION(#8,'Body','CSG',(#13));
                \\#15=IFCPRODUCTDEFINITIONSHAPE($,$,(#14));
                \\#16=IFCWALL('0000000000000000000016',#2,'Wall',$,$,#10,#15,$,$);
                \\#17=IFCSTRUCTURALPOINTACTION('0000000000000000000017',#2,'WithRep',$,$,#10,#15,#18,.GLOBAL_COORDS.,.F.);
                \\#18=IFCSTRUCTURALLOADSINGLEFORCE('F0',1.,2.,3.,4.,5.,6.);
                \\
            );
            var next_id: usize = 100;
            for (0..extra_per_kind) |i| {
                const prop_id = next_id;
                next_id += 1;
                const pset_id = next_id;
                next_id += 1;
                const rel_id = next_id;
                next_id += 1;
                const load_id = next_id;
                next_id += 1;
                const act_id = next_id;
                next_id += 1;
                const conn_id = next_id;
                next_id += 1;
                try w.print(
                    "#{d}=IFCPROPERTYSINGLEVALUE('P{d}',$,IFCLABEL('V{d}'),$);\n" ++
                        "#{d}=IFCPROPERTYSET('0000000000000000000002',#2,'Pset',$,(#{d}));\n" ++
                        "#{d}=IFCRELDEFINESBYPROPERTIES('0000000000000000000003',#2,$,$,(#16),#{d});\n" ++
                        "#{d}=IFCSTRUCTURALLOADSINGLEFORCE($,{d}.,0.,-10.,$,$,$);\n" ++
                        "#{d}=IFCSTRUCTURALPOINTACTION('0000000000000000000004',#2,'Load',$,$,#10,$,#{d},.GLOBAL_COORDS.,.F.);\n" ++
                        "#{d}=IFCRELCONNECTSSTRUCTURALACTIVITY('0000000000000000000005',#2,$,$,#16,#{d});\n",
                    .{ prop_id, i, i, pset_id, prop_id, rel_id, pset_id, load_id, i, act_id, load_id, conn_id, act_id },
                );
            }
            try w.writeAll("ENDSEC;END-ISO-10303-21;\n");
            return out.toOwnedSlice();
        }
    }.run;

    const small_bytes = try buildDoc(a, 0);
    defer a.free(small_bytes);
    const large_bytes = try buildDoc(a, 5000); // 30,000 non-geometric records
    defer a.free(large_bytes);

    var small_store = try RecordStore.initOwned(a, try a.dupe(u8, small_bytes));
    defer small_store.deinit();
    var small_limited = LimitedAllocator.init(a, 4 * 1024 * 1024);
    var small_file = IfcFile.init(small_limited.allocator(), "small.ifc");
    defer small_file.deinit();
    try small_file.loadFromRecordStore(&small_store);

    var large_store = try RecordStore.initOwned(a, try a.dupe(u8, large_bytes));
    defer large_store.deinit();
    var large_limited = LimitedAllocator.init(a, 4 * 1024 * 1024);
    var large_file = IfcFile.init(large_limited.allocator(), "large.ifc");
    defer large_file.deinit();
    try large_file.loadFromRecordStore(&large_store);

    // Exact same semantic entity count and decoded argument count regardless of 30,000 omitted records.
    try std.testing.expectEqual(small_file.instanceCount(), large_file.instanceCount());
    try std.testing.expectEqual(small_file.args_data.items.len, large_file.args_data.items.len);
    // Wall and the structural activity WITH a Representation are decoded; omitted ones are not.
    try std.testing.expect(large_file.rowById(16) != null);
    try std.testing.expect(large_file.rowById(17) != null);
    try std.testing.expectEqual(@as(?u32, null), large_file.rowById(2)); // IfcOwnerHistory
    try std.testing.expectEqual(@as(?u32, null), large_file.rowById(18)); // IfcStructuralLoadSingleForce
    try std.testing.expectEqual(@as(?u32, null), large_file.rowById(100)); // IfcPropertySingleValue
    try std.testing.expectEqual(@as(?u32, null), large_file.rowById(104)); // IfcStructuralPointAction with $ rep
    // Sparse semantic rows must not allocate a dense id_rows table spanning omitted IDs.
    try std.testing.expectEqual(@as(usize, 0), large_file.id_rows.len);
    // Omitted records still report their type through byId (for analytic wrong_type & damage lookup).
    const omitted_prop = large_file.byId(100).?;
    try std.testing.expectEqualStrings("IFCPROPERTYSINGLEVALUE", omitted_prop.type_name);
    try std.testing.expectEqual(@as(usize, 0), omitted_prop.args.len);
    // Peak memory delta for 30,000 omitted records is bounded by record_rows (~120 KiB) rather than decoded args (~10+ MiB).
    try std.testing.expect(large_limited.high_water_bytes -| small_limited.high_water_bytes < 256 * 1024);
}

test "loadFromRecordStore still reports unreadable omitted records in damage" {
    const a = std.testing.allocator;
    const src =
        \\ISO-10303-21;HEADER;FILE_SCHEMA(('IFC4'));ENDSEC;DATA;
        \\#1=IFCWALL('0000000000000000000001',$,'Wall',$,$,$,$,$,$);
        \\#2=IFCPROPERTYSINGLEVALUE('Bad',$,nan,$);
        \\ENDSEC;END-ISO-10303-21;
    ;
    var store = try RecordStore.initOwned(a, try a.dupe(u8, src));
    defer store.deinit();
    var file = IfcFile.init(a, "damaged-prop.ifc");
    defer file.deinit();
    try file.loadFromRecordStore(&store);
    try std.testing.expectEqual(@as(usize, 1), file.instanceCount());
    try std.testing.expectError(Error.MalformedToken, file.usable(false));
    try file.usable(true);
    try std.testing.expectEqual(@as(u64, 2), file.damage.?.id);
    try std.testing.expectEqual(@as(u64, 0), try file.damage.?.neededBy(file.byId(1).?));
}
