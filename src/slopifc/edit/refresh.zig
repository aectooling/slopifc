//! M6 B1 product refresh: which products an edit affects, and an owned patch
//! of those products in a displayed scene's frame
//! (docs/plans/ifc-write-edit-m6/later.md, "Geometry refresh").
//!
//! A `Scene` records one displayed full scene: its revision pin, prepare
//! flags, rebase frame and mapped-mesh cache state. `refresh` compares the
//! displayed pin with a target pin and either returns moves (scene rows
//! and matrices for proven rigid edits), a `Patch` (owned
//! geometry of the changed products in the scene's frame, plus removals) or
//! a full-refresh reason. `Scene.publish` swaps the displayed pin to the
//! patch's target only while the scene still shows the patch's source
//! revision, so a late or superseded patch can never install.
//!
//! Impact analysis.
//!
//! 1. Changes. Every slot whose effective record differs between the two
//!    pins (touched, appended, deleted, undone or redone in any publication
//!    since the displayed revision) is classified with the M1 render
//!    classes (`render_dependencies`): rows no geometry reader consumes and
//!    product attributes other than placement/representation are metadata;
//!    project, context, unit-assignment and coordinate-operation changes are
//!    scene-wide; everything else seeds the walk.
//! 2. Upward walk. From each seed, over the union of both pins' reference
//!    graphs, visit every row whose render closure (`role_index.closure`)
//!    can contain it: forward holders from the M2-B base reverse index
//!    (`delete_index.Index`) plus the touched and appended rows of either
//!    pin, and the targets of the consumed render inverse roles (styled
//!    item, voids, material association and representation). Holders whose
//!    edge is a membership role (containment, material members, type
//!    members) or that are relationships without a consumed render role are
//!    not followed, as the closure never expands them. Every product visited
//!    is affected; a global-family row is scene-wide. An edge present in one
//!    pin only has a changed holder, which is itself a seed, so the union
//!    walk reaches exactly the products of the two separate walks.
//! 3. Shared maps. A mapped item's output depends on the other occurrences
//!    of its map in the same preparation: the full scene builds the cached
//!    master, and the shared uploads, at the map's first occurrence, and a
//!    later occurrence that reuses them emits its items in another order
//!    than one prepared alone (model_1's lamp #2915705).
//!    For every map an affected product uses, the patch also prepares that
//!    first occurrence (a companion product), so the cache builds the same
//!    master. Companions are replaced too, so their own other maps are
//!    closed the same way, to a fixed point: every prepared product then
//!    equals its full-scene slice. When the first occurrence differs between
//!    the pins, every user of the map is affected. A displayed scene whose
//!    cache bailed out, or whose cache run is unknown, routes `admission`
//!    for any mapped change.
//!
//! Routing. A scene-wide change, a walk over its visit budget, more affected
//! products than the ceiling, a cache admission change, a missing index or
//! an unsupported path return a reason instead of a patch.
const std = @import("std");
const cold_host = @import("cold_host.zig").edit_cold_dependencies;
const wasm_sort = cold_host.wasm_sort;
const edit = cold_host.overlay;
const pin = cold_host.pin;
const deps = cold_host.render_dependencies;
const ref_scan = cold_host.ref_scan;
const delete_index = cold_host.delete_index;
const scoped = cold_host.scoped_geometry;
const roles = cold_host.role_index;
const live = cold_host.live_geometry;
const batches = cold_host.geometry_batches;
const prepared = cold_host.geom_prepared_geometry;
const geom = cold_host.geom;
const Schema = cold_host.schema_metadata.Schema;
const AttrIterator = cold_host.parser_record_store.AttrIterator;
const motion = @import("refresh_moves.zig");
pub const Instances = motion.Instances;
pub const MeshPrecision = motion.MeshPrecision;

pub const RenderFrame = prepared.RenderFrame;
const Set = roles.LiveMap(u64, void);
const Delta = delete_index.Delta;

/// Why a refresh needs a full re-prepare. Stable ABI values.
pub const Reason = enum(u8) {
    none = 0,
    /// Units, contexts, project, world origin, CRS or other global rows.
    scene_wide = 1,
    /// The upward walk exceeded its visit budget.
    routing_budget = 2,
    /// More affected products than the fallback ceiling.
    product_ceiling = 3,
    /// Mapped-mesh cache admission or state differs from the displayed scene.
    admission = 4,
    /// No M2-B reverse index to walk.
    index_unavailable = 5,
    /// A path the analysis cannot prove: schema-unbound or unknown types,
    /// nested maps, or an appended ID the base may reference.
    unsupported = 6,
    // 7 is retired (was `options`): a patch is bound to the scene that
    // refreshed it, and `Scene.publish` refuses any other scene's patch
    // with `error.SceneMismatch`.
    /// No usable frame, or the target's reference changes rebase rounding.
    frame = 8,
};

pub const Limits = struct {
    /// Rows visited by the upward and map walks together.
    max_visits: u64 = 65_536,
    /// Affected products, companions included.
    max_products: u64 = 256,
    /// Percentage of the scene's products, at least one product. Zero
    /// `scene_products` disables the percentage.
    scene_percent: u64 = 5,
};

/// Per-type facts of one schema for the walk.
pub const Kinds = struct {
    pub const Kind = packed struct(u16) {
        product: bool = false,
        global: bool = false,
        /// Read by a geometry, void, unit or colour reader (M1 classes).
        relevant: bool = false,
        /// IfcContext/IfcProject: only the context attributes are geometry.
        context: bool = false,
        /// No forward references are traversed by the render closure.
        inert: bool = false,
        mapped_item: bool = false,
        subtraction: bool = false,
        /// Other products in building scope need a representation check.
        element: bool = false,
        space: bool = false,
        site: bool = false,
        annotation: bool = false,
        placement: motion.Kind = .other,
        placement_dependent: bool = false,
        _: u1 = 0,
    };

    kinds: []Kind,
    /// Membership role attributes the closure never expands (bit per index < 64).
    skip: []u64,
    /// Attributes of consumed render inverse roles the type holds.
    roles: []u64,
    /// Product geometry attributes, or context attributes of contexts.
    geometry: []u64,
    /// The schema declares IfcElement and IfcSpace, so `rendered` can answer.
    scoped: bool = false,

    pub fn init(a: std.mem.Allocator, schema: Schema) !Kinds {
        const n = schema.entityCount();
        const kinds = try a.alloc(Kind, n);
        errdefer a.free(kinds);
        const words = try a.alloc(u64, 3 * @as(usize, n));
        @memset(kinds, .{});
        @memset(words, 0);
        var self: Kinds = .{ .kinds = kinds, .skip = words[0..n], .roles = words[n .. 2 * n], .geometry = words[2 * n ..] };
        self.scoped = schema.entityIndex("IFCELEMENT") != null and schema.entityIndex("IFCSPACE") != null;
        var bound: [deps.roles.len]deps.Bound = undefined;
        const count = deps.bind(schema, &bound);
        const relationship = schema.entityIndex("IFCRELATIONSHIP");
        for (0..n) |raw| {
            const t: u16 = @intCast(raw);
            for (bound[0..count]) |entry| {
                if (!schema.isA(t, entry.family) or entry.attribute >= 64) continue;
                const role = deps.roles[entry.role];
                if (role.direction != .inverse) continue;
                const bit = @as(u64, 1) << @intCast(entry.attribute);
                if (role.pruning == .membership) self.skip[t] |= bit;
                if (role.consumption == .consumed and role.profiles.render) self.roles[t] |= bit;
            }
            const product = deps.isA(schema, t, &.{"IFCPRODUCT"});
            const context = deps.isA(schema, t, &.{ "IFCCONTEXT", "IFCPROJECT" });
            const global = deps.isA(schema, t, &deps.global_families);
            kinds[t] = .{
                .product = product,
                .global = global,
                .context = context,
                .relevant = product or context or global or deps.isA(schema, t, &deps.resource_roots),
                .inert = deps.typeFlags(schema, t).type_object or (if (relationship) |r| schema.isA(t, r) and self.roles[t] == 0 else false),
                .mapped_item = deps.isA(schema, t, &.{"IFCMAPPEDITEM"}),
                .subtraction = deps.isA(schema, t, &.{"IFCFEATUREELEMENTSUBTRACTION"}),
                .element = deps.isA(schema, t, &.{"IFCELEMENT"}),
                .space = deps.isA(schema, t, &cold_host.geom_scope.analytical_types),
                .site = deps.isA(schema, t, &.{"IFCSITE"}),
                .annotation = deps.isA(schema, t, &.{"IFCANNOTATION"}),
                .placement = motion.Kind.of(schema.entityName(t)),
                .placement_dependent = deps.isA(schema, t, &.{ "IFCFEATUREELEMENT", "IFCGRID", "IFCRELPOSITIONS" }) or
                    std.mem.startsWith(u8, schema.entityName(t), "IFCALIGNMENT"),
            };
            if (product) {
                for (deps.product_attributes) |name| self.geometry[t] |= attrBit(schema, t, name);
                for (deps.extra_product_attributes) |rule| {
                    if (deps.isA(schema, t, &.{rule.root})) for (rule.attributes) |name| {
                        self.geometry[t] |= attrBit(schema, t, name);
                    };
                }
            } else if (context) {
                for (deps.context_attributes) |name| self.geometry[t] |= attrBit(schema, t, name);
            }
        }
        return self;
    }

    fn attrBit(schema: Schema, t: u16, name: []const u8) u64 {
        const index = schema.attrIndex(t, name) orelse return 0;
        return if (index < 64) @as(u64, 1) << @intCast(index) else 0;
    }

    pub fn deinit(self: *Kinds, a: std.mem.Allocator) void {
        a.free(self.kinds);
        a.free(self.skip.ptr[0 .. 3 * self.kinds.len]);
        self.* = undefined;
    }

    pub fn of(self: *const Kinds, t: u16) ?Kind {
        return if (t < self.kinds.len) self.kinds[t] else null;
    }

    /// Whether the scope `flags` select render products of type `t`, as the
    /// renderer's product filter does (`geom/scope.zig`); null when unknown.
    pub fn rendered(self: *const Kinds, t: u16, flags: u32) ?bool {
        const kind = self.of(t) orelse return null;
        if (!self.scoped or !kind.product) return null;
        if (kind.subtraction) return flags & prepared.prepare_flag_scope_void != 0;
        if (kind.space) return flags & prepared.prepare_flag_scope_analytical != 0;
        if (flags & prepared.prepare_flag_scope_building == 0) return false;
        return if (kind.element) true else null;
    }

    /// Mirror geom/scope.zig on the effective records of an edited scene.
    /// Keep Axis-only alignments and unrepresented containers out of the
    /// window roots as well as the patch and frame product counts.
    pub fn matches(self: *const Kinds, borrow: *const pin.Borrow, row: pin.Row, flags: u32) bool {
        if (self.rendered(row.type_id, flags)) |selected| return selected;
        if (!self.scoped) return true;
        const shape_ref = borrow.value(row, &.{6}) catch return false;
        if (shape_ref.kind != .ref) return false;
        const kind = self.of(row.type_id) orelse return false;
        if (kind.site) return true;
        const shape = borrow.byId(shape_ref.ref) orelse return false;
        const reps = borrow.value(shape, &.{2}) catch return false;
        if (reps.kind != .list) return false;
        const lazy = cold_host.parser_lazy_value;
        var members = lazy.ElementIterator.init(reps.inner);
        while (members.next()) |raw| {
            const value = lazy.scan(raw) orelse continue;
            if (value.kind != .ref) continue;
            const rep = borrow.byId(value.ref) orelse continue;
            const name = borrow.value(rep, &.{1}) catch continue;
            if (name.kind != .string) continue;
            var decoded: [24]u8 = undefined;
            const identifier = cold_host.parser_step_string.decodeStringPayloadBounded(name.payload, &decoded) catch continue;
            if (!std.ascii.eqlIgnoreCase(identifier, "Body")) continue;
            if (kind.annotation) {
                const rep_type = borrow.value(rep, &.{2}) catch return true;
                if (rep_type.kind != .string) return true;
                const label = cold_host.parser_step_string.decodeStringPayloadBounded(rep_type.payload, &decoded) catch return true;
                if (cold_host.geom_scope.annotationLinework(label)) continue;
            }
            return true;
        }
        return false;
    }
};

pub const Counts = struct {
    /// Slots whose effective record differs between the pins.
    changed_rows: u64 = 0,
    geometry_rows: u64 = 0,
    metadata_rows: u64 = 0,
    /// Touched and appended slots scanned for overlay reference edges.
    overlay_rows: u64 = 0,
    overlay_edges: u64 = 0,
    /// Rows visited by the upward and map walks.
    visits: u64 = 0,
    affected: u64 = 0,
    companions: u64 = 0,
    maps: u64 = 0,
    deleted: u64 = 0,
};

/// The analysis of one displayed/target pair.
pub const Plan = struct {
    reason: Reason = .none,
    moves: ?motion.Moves = null,
    /// Products to prepare from the target, ascending: affected products
    /// live in the target, users of a map whose master moved, companions.
    prepare: []u64 = &.{},
    /// Map first occurrences prepared only so the cache builds the same
    /// master; their output equals the displayed scene's.
    companions: []u64 = &.{},
    /// Products live in the displayed revision and absent from the target.
    deleted: []u64 = &.{},
    /// Products whose own record changed outside the geometry attributes (a
    /// Name edit), ascending: the labels a host refreshes. Also set on a
    /// metadata-only plan, which prepares nothing.
    relabeled: []u64 = &.{},
    /// Changes exist and none reaches geometry (a Name edit).
    metadata_only: bool = false,
    /// Change in renderable products (in scope, with a representation) from
    /// the displayed to the target revision, over the products this plan
    /// prepares or deletes. Publication applies it to the scene's count.
    rendered_delta: i64 = 0,
    /// The scene-wide or unsupported row that decided the reason, if any.
    reason_id: u64 = 0,
    /// First occurrences of the maps this plan considered, at the target
    /// (0: no product uses the map). Publication writes them to the scene.
    masters: []MasterUpdate = &.{},
    counts: Counts = .{},

    pub fn deinit(self: *Plan, a: std.mem.Allocator) void {
        if (self.moves) |moves| moves.deinit(a);
        a.free(self.prepare);
        a.free(self.companions);
        a.free(self.deleted);
        a.free(self.relabeled);
        a.free(self.masters);
        self.* = undefined;
    }
};

pub const MasterUpdate = struct { map: u64, first: u64 };

/// Map ID to the product whose render builds its cached master: the first
/// product in saved order whose representation items map it (subtractions
/// excluded, as the building scope never renders them).
pub const Masters = roles.LiveMap(u64, u64);

/// Representation items read by the map scans, charged as they are read:
/// the scan stops with `OverBudget` the moment `visits` passes `max`.
const Charge = struct {
    visits: *u64,
    max: u64 = std.math.maxInt(u64),

    fn item(self: Charge) error{OverBudget}!void {
        self.visits.* += 1;
        if (self.visits.* > self.max) return error.OverBudget;
    }
};

/// Maps the representation items of one product use. `nested` is set when
/// a map's own representation holds mapped items. Every item read, the
/// nested check's included, is charged to `charge`.
fn productMaps(a: std.mem.Allocator, p: *const pin.Borrow, kinds: *const Kinds, row: pin.Row, out: *Set, nested: *bool, charge: Charge) !void {
    const attribute = p.schema().attrIndex(row.type_id, "Representation") orelse return;
    const raw = edit.EditOverlay.attr(p.record(row), attribute) orelse return;
    var shapes = ref_scan.Scanner.initFragment(raw);
    while (shapes.next()) |shape_id| {
        const shape = p.byId(shape_id) orelse continue;
        var representations = ref_scan.Scanner.init(p.record(shape));
        while (representations.next()) |representation_id| {
            const representation = p.byId(representation_id) orelse continue;
            var items = ref_scan.Scanner.init(p.record(representation));
            while (items.next()) |item_id| {
                try charge.item();
                const item = p.byId(item_id) orelse continue;
                const kind = kinds.of(item.type_id) orelse continue;
                if (!kind.mapped_item) continue;
                const source = edit.EditOverlay.attr(p.record(item), 0) orelse continue;
                var maps = ref_scan.Scanner.initFragment(source);
                while (maps.next()) |map_id| {
                    const entry = try out.getOrPut(a, map_id);
                    if (!entry.found_existing and try mapIsNested(p, kinds, map_id, charge)) nested.* = true;
                }
            }
        }
    }
}

fn mapIsNested(p: *const pin.Borrow, kinds: *const Kinds, map_id: u64, charge: Charge) error{OverBudget}!bool {
    const map = p.byId(map_id) orelse return false;
    const mapped = edit.EditOverlay.attr(p.record(map), 1) orelse return false;
    var representations = ref_scan.Scanner.initFragment(mapped);
    while (representations.next()) |representation_id| {
        const representation = p.byId(representation_id) orelse continue;
        var items = ref_scan.Scanner.init(p.record(representation));
        while (items.next()) |item_id| {
            try charge.item();
            const item = p.byId(item_id) orelse continue;
            const kind = kinds.of(item.type_id) orelse continue;
            if (kind.mapped_item) return true;
        }
    }
    return false;
}

/// The first occurrence of every map at one revision, in one saved-order
/// pass over its products.
pub fn buildMasters(a: std.mem.Allocator, borrow: *const pin.Borrow, kinds: *const Kinds) !Masters {
    var masters: Masters = .empty;
    errdefer masters.deinit(a);
    const product = borrow.schema().entityIndex("IFCPRODUCT") orelse return masters;
    var maps: Set = .empty;
    defer maps.deinit(a);
    var nested = false;
    var rows = borrow.rowsOfType(product, true);
    while (try rows.next()) |row| {
        const kind = kinds.of(row.type_id) orelse continue;
        if (kind.subtraction) continue;
        maps.clearRetainingCapacity();
        var scanned: u64 = 0;
        try productMaps(a, borrow, kinds, row, &maps, &nested, .{ .visits = &scanned });
        var it = maps.keyIterator();
        while (it.next()) |map| {
            const entry = try masters.getOrPut(a, map.*);
            if (!entry.found_existing) entry.value_ptr.* = row.id;
        }
    }
    return masters;
}

/// Cache state of the displayed full scene, beyond its preflight.
pub const CacheState = enum(u8) {
    /// Unknown: a preflight-disabled scene could have re-enabled the cache
    /// for products sharing a representation.
    unknown = 0,
    enabled = 1,
    disabled = 2,
};

/// Whether the displayed full scene's cache bailed out. The bailout is a
/// hit-rate decision taken while the scene prepares (`geom/mesh_cache.zig`),
/// independent of the preflight, so only the preparation that ran can
/// report it. After a bail, occurrences of maps first met later were
/// tessellated alone, which no patch reproduces.
pub const Bail = enum(u8) {
    unknown = 0,
    bailed = 1,
    /// The preparation ran without a bailout.
    clean = 2,
};

pub const AnalysisOptions = struct {
    limits: Limits = .{},
    layout: ?*const motion.Layout = null,
    reference_product: u64 = 0,
    limit_bytes: usize = std.math.maxInt(usize),
    /// Rendered products of the displayed scene (for the percentage ceiling).
    scene_products: u64 = 0,
    /// Cache preflight of the displayed scene; null skips the map analysis.
    preflight_enabled: ?bool = null,
    cache: CacheState = .unknown,
    bail: Bail = .unknown,
    /// Scene prepare flags, for `Plan.rendered_delta`; null leaves it zero.
    flags: ?u32 = null,
    /// The displayed revision's first occurrences (`buildMasters`).
    masters: ?*const Masters = null,
    cancellation: ?*const std.atomic.Value(u32) = null,
};

const Side = enum(u1) { displayed, target };

const OverlayEdge = struct {
    target: u64,
    slot: u32,
    sides: u8,

    fn lessThan(_: void, l: OverlayEdge, r: OverlayEdge) bool {
        if (l.target != r.target) return l.target < r.target;
        if (l.slot != r.slot) return l.slot < r.slot;
        return l.sides < r.sides;
    }
};

fn overlayOf(borrow: *const pin.Borrow) ?*const edit.EditOverlay {
    return borrow.snapshot.reader.overlay;
}

fn touched(borrow: *const pin.Borrow, slot: u32) bool {
    const o = overlayOf(borrow) orelse return false;
    return slot < o.base_rows and o.touched.bit_length != 0 and o.touched.isSet(slot);
}

fn baseRows(borrow: *const pin.Borrow) u32 {
    if (overlayOf(borrow)) |o| return o.base_rows;
    return @intCast(borrow.snapshot.reader.file.count());
}

fn stateAt(borrow: *const pin.Borrow, slot: u32) edit.State {
    const reader = &borrow.snapshot.reader;
    const base = reader.editBase();
    if (reader.overlay) |o| return o.state(base, slot);
    if (slot >= reader.file.count()) return .inactive;
    return edit.EditOverlay.original(base, slot);
}

fn differs(a: []const u8, b: []const u8, mask: u64) bool {
    var bits = mask;
    while (bits != 0) {
        const i = @ctz(bits);
        bits &= bits - 1;
        const l = edit.EditOverlay.attr(a, i) orelse "$";
        const r = edit.EditOverlay.attr(b, i) orelse "$";
        if (!std.mem.eql(u8, l, r)) return true;
    }
    return false;
}

/// References outside the membership attributes `skip`, ascending. A
/// membership holder (material association, containment) can list
/// thousands of members; its few other references are parsed once.
fn referencesOutside(a: std.mem.Allocator, record: []const u8, skip: u64) ![]u64 {
    var out: std.ArrayList(u64) = .empty;
    errdefer out.deinit(a);
    var attributes = AttrIterator.init(record);
    var index: u32 = 0;
    while (attributes.next()) |raw| : (index += 1) {
        if (index < 64 and skip & (@as(u64, 1) << @intCast(index)) != 0) continue;
        var scanner = ref_scan.Scanner.initFragment(raw);
        while (scanner.next()) |id| try out.append(a, id);
    }
    wasm_sort.sortUnstable(u64, out.items, {}, std.sort.asc(u64));
    return out.toOwnedSlice(a);
}

const Analysis = struct {
    a: std.mem.Allocator,
    pins: [2]*const pin.Borrow,
    kinds: *const Kinds,
    index: *const delete_index.Index,
    base: edit.Base,
    options: AnalysisOptions,
    moving: bool,
    plan: Plan = .{},
    edges: std.ArrayList(OverlayEdge) = .empty,
    visited: Set = .empty,
    products: Set = .empty,
    /// Products whose record changed outside their geometry attributes.
    relabeled: Set = .empty,
    stack: std.ArrayList(u64) = .empty,
    /// Saved-order rank of appended slots, per side, built on first use.
    ranks: [2]?roles.LiveMap(u64, u64) = .{ null, null },
    /// Non-membership references of membership holders, by side and slot.
    outside: roles.LiveMap(u64, []u64) = .empty,

    fn deinit(self: *Analysis) void {
        self.edges.deinit(self.a);
        self.visited.deinit(self.a);
        self.products.deinit(self.a);
        self.relabeled.deinit(self.a);
        self.stack.deinit(self.a);
        for (&self.ranks) |*slot_ranks| if (slot_ranks.*) |*map| map.deinit(self.a);
        var lists = self.outside.valueIterator();
        while (lists.next()) |list| self.a.free(list.*);
        self.outside.deinit(self.a);
    }

    fn route(self: *Analysis, reason: Reason, id: u64) error{Routed} {
        if (self.plan.reason == .none) {
            self.plan.reason = reason;
            self.plan.reason_id = id;
        }
        return error.Routed;
    }

    fn kindOf(self: *Analysis, row: pin.Row) error{Routed}!Kinds.Kind {
        return self.kinds.of(row.type_id) orelse self.route(.unsupported, row.id);
    }

    pub fn visit(self: *Analysis) !void {
        self.plan.counts.visits += 1;
        if (self.plan.counts.visits > self.options.limits.max_visits) return self.route(.routing_budget, 0);
        if (self.plan.counts.visits & 1023 == 0) try self.check();
    }

    pub fn check(self: *const Analysis) !void {
        for (self.pins) |p| try p.check();
        if (self.options.cancellation) |token| if (token.load(.acquire) != 0) return error.Cancelled;
    }

    pub fn checkRemaining(self: *Analysis, rows: usize) !void {
        if (rows > self.options.limits.max_visits - self.plan.counts.visits) return self.route(.routing_budget, 0);
    }

    // -- 1. Changes -------------------------------------------------------

    fn compare(self: *Analysis, slot: u32) !void {
        const d = self.pins[0];
        const t = self.pins[1];
        const sd = stateAt(d, slot);
        const st = stateAt(t, slot);
        if (std.meta.eql(sd, st)) {
            try self.scanEdges(slot, 0b11, t);
            return;
        }
        const rd = d.rowAt(slot);
        const rt = t.rowAt(slot);
        if (rd == null and rt == null) return;
        if (rd != null and rt != null and rd.?.id == rt.?.id and rd.?.type_id == rt.?.type_id and
            std.mem.eql(u8, d.record(rd.?), t.record(rt.?)))
        {
            try self.scanEdges(slot, 0b11, t);
            return;
        }
        try self.scanEdges(slot, 0b01, d);
        try self.scanEdges(slot, 0b10, t);
        self.plan.counts.changed_rows += 1;
        if (rd != null and rt != null and rd.?.id == rt.?.id and rd.?.type_id == rt.?.type_id) {
            const kind = try self.kindOf(rt.?);
            if (!kind.placement.seed()) self.moving = false;
            if (!kind.relevant) {
                self.plan.counts.metadata_rows += 1;
                return;
            }
            if (kind.context or kind.product) {
                if (!differs(d.record(rd.?), t.record(rt.?), self.kinds.geometry[rt.?.type_id])) {
                    self.plan.counts.metadata_rows += 1;
                    if (kind.product) try self.relabeled.put(self.a, rt.?.id, {});
                    return;
                }
                if (kind.context) return self.route(.scene_wide, rt.?.id);
            }
            if (kind.global) return self.route(.scene_wide, rt.?.id);
            self.plan.counts.geometry_rows += 1;
            try self.seed(rt.?.id);
            return;
        }
        self.moving = false;
        var geometric = false;
        for ([_]?pin.Row{ rd, rt }) |maybe| {
            const row = maybe orelse continue;
            const kind = try self.kindOf(row);
            if (!kind.relevant) continue;
            if (kind.global or kind.context) return self.route(.scene_wide, row.id);
            geometric = true;
            try self.seed(row.id);
        }
        if (geometric) self.plan.counts.geometry_rows += 1 else self.plan.counts.metadata_rows += 1;
    }

    fn seed(self: *Analysis, id: u64) !void {
        const entry = try self.visited.getOrPut(self.a, id);
        if (entry.found_existing) return;
        if (self.moving and self.visited.count() > self.options.limits.max_visits) return self.route(.routing_budget, 0);
        try self.stack.append(self.a, id);
    }

    /// Reference edges of a touched or appended slot, by side (bit 0
    /// displayed, bit 1 target). Base rows untouched on a side answer from
    /// the base index instead.
    fn scanEdges(self: *Analysis, slot: u32, sides: u8, borrow: *const pin.Borrow) !void {
        const row = borrow.rowAt(slot) orelse return;
        self.plan.counts.overlay_rows += 1;
        var scanner = ref_scan.Scanner.init(borrow.record(row));
        while (scanner.next()) |target| {
            try self.edges.append(self.a, .{ .target = target, .slot = slot, .sides = sides });
            self.plan.counts.overlay_edges += 1;
        }
    }

    fn changes(self: *Analysis) !void {
        const d = self.pins[0];
        const t = self.pins[1];
        const base_rows = baseRows(t);
        for (self.pins, 0..) |p, side| {
            const o = overlayOf(p) orelse continue;
            if (o.touched.bit_length == 0) continue;
            var bits = o.touched.iterator(.{});
            while (bits.next()) |raw| {
                const slot: u32 = @intCast(raw);
                // Visit a slot touched on both sides once.
                if (side == 1 and touched(d, slot)) continue;
                self.compare(slot) catch |err| if (err != error.Routed) return err;
                if (self.plan.reason != .none) return;
            }
        }
        const high = @max(d.slotBound(), t.slotBound());
        var slot = base_rows;
        while (slot < high) : (slot += 1) {
            self.compare(slot) catch |err| if (err != error.Routed) return err;
            if (self.plan.reason != .none) return;
        }
        wasm_sort.sortUnstable(OverlayEdge, self.edges.items, {}, OverlayEdge.lessThan);
    }

    // -- 2. Upward walk ---------------------------------------------------

    fn push(self: *Analysis, id: u64) !void {
        const entry = try self.visited.getOrPut(self.a, id);
        if (!entry.found_existing) try self.stack.append(self.a, id);
    }

    /// Follow `holder` (a live row on `side`) of `target` when the render
    /// closure would expand the edge.
    fn holder(self: *Analysis, borrow: *const pin.Borrow, row: pin.Row, target: u64, visited: *Set, stack: *std.ArrayList(u64)) !void {
        const kind = self.kinds.of(row.type_id) orelse return self.route(.unsupported, row.id);
        if (kind.placement_dependent) self.moving = false;
        if (kind.inert) return;
        if (self.moving and kind.product) {
            const at = borrow.value(row, &.{5}) catch null;
            if (at == null or at.?.kind != .ref or at.?.ref != target) self.moving = false;
        }
        if (visited.contains(row.id)) return;
        const skip = self.kinds.skip[row.type_id];
        if (skip != 0) {
            const side: u64 = @intFromBool(borrow == self.pins[1] and borrow != self.pins[0]);
            const key = (@as(u64, row.slot) << 1) | side;
            const entry = try self.outside.getOrPut(self.a, key);
            if (!entry.found_existing) {
                entry.value_ptr.* = &.{};
                entry.value_ptr.* = try referencesOutside(self.a, borrow.record(row), skip);
            }
            if (!Delta.contains(entry.value_ptr.*, target)) return;
        }
        if (self.moving and visited.count() >= self.options.limits.max_visits) return self.route(.routing_budget, 0);
        try visited.put(self.a, row.id, {});
        try stack.append(self.a, row.id);
    }

    /// Every closure predecessor of `id` on the given sides.
    fn expand(self: *Analysis, id: u64, sides: u8, visited: *Set, stack: *std.ArrayList(u64)) !void {
        // Forward holders: base rows from the M2-B index, untouched on a side.
        if (self.index.rowForId(self.base, id)) |row| {
            for (self.index.incoming(row)) |slot| {
                for (self.pins, 0..) |p, side| {
                    if (sides & (@as(u8, 1) << @intCast(side)) == 0 or touched(p, slot)) continue;
                    const holder_row = p.rowAt(slot) orelse continue;
                    try self.holder(p, holder_row, id, visited, stack);
                }
            }
        } else if (id <= self.index.highest and self.base.baseRowForId(id) == null) {
            // The base may hold a dangling reference to an appended ID.
            if (self.pins[1].byId(id)) |row| if (row.slot >= baseRows(self.pins[1])) return self.route(.unsupported, id);
        }
        // Touched and appended holders.
        const edges = self.edges.items;
        var lo: usize = 0;
        var hi = edges.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (edges[mid].target < id) lo = mid + 1 else hi = mid;
        }
        while (lo < edges.len and edges[lo].target == id) : (lo += 1) {
            const edge = edges[lo];
            for (self.pins, 0..) |p, side| {
                const bit = @as(u8, 1) << @intCast(side);
                if (sides & bit == 0 or edge.sides & bit == 0) continue;
                const holder_row = p.rowAt(edge.slot) orelse continue;
                try self.holder(p, holder_row, id, visited, stack);
            }
        }
        // Consumed render inverse roles: the closure reaches this holder
        // from the role targets.
        for (self.pins, 0..) |p, side| {
            if (sides & (@as(u8, 1) << @intCast(side)) == 0) continue;
            const row = p.byId(id) orelse continue;
            const mask = if (self.kinds.of(row.type_id)) |_| self.kinds.roles[row.type_id] else 0;
            if (mask == 0) continue;
            var attributes = AttrIterator.init(p.record(row));
            var index: u32 = 0;
            while (attributes.next()) |raw| : (index += 1) {
                if (index >= 64 or mask & (@as(u64, 1) << @intCast(index)) == 0) continue;
                var scanner = ref_scan.Scanner.initFragment(raw);
                while (scanner.next()) |target| {
                    if (visited.contains(target)) continue;
                    if (self.moving and visited.count() >= self.options.limits.max_visits) return self.route(.routing_budget, 0);
                    try visited.put(self.a, target, {});
                    try stack.append(self.a, target);
                }
            }
        }
    }

    fn walk(self: *Analysis) !void {
        while (self.stack.pop()) |id| {
            try self.visit();
            for (self.pins) |p| {
                const row = p.byId(id) orelse continue;
                const kind = try self.kindOf(row);
                if (kind.global) return self.route(.scene_wide, id);
                // Any path through a representation, opening, projection,
                // grid or linear placement forfeits the ceiling exemption.
                if (kind.placement_dependent or (!kind.product and kind.placement == .other)) self.moving = false;
                if (kind.product) try self.products.put(self.a, id, {});
            }
            try self.expand(id, 0b11, &self.visited, &self.stack);
            if (!self.moving and self.products.count() > self.ceiling()) return self.route(.product_ceiling, 0);
        }
    }

    fn ceiling(self: *const Analysis) u64 {
        const limits = self.options.limits;
        var result = limits.max_products;
        if (self.options.scene_products != 0) result = @min(result, @max(1, self.options.scene_products * limits.scene_percent / 100));
        return result;
    }

    // -- 3. Shared maps -----------------------------------------------------

    fn rank(self: *Analysis, side: usize, row: pin.Row) !u64 {
        const p = self.pins[side];
        const base_rows = baseRows(p);
        if (row.slot < base_rows) return row.slot;
        if (self.ranks[side] == null) {
            var map: roles.LiveMap(u64, u64) = .empty;
            errdefer map.deinit(self.a);
            var rows = p.rows();
            rows.slot = base_rows;
            var position: u64 = base_rows;
            while (try rows.next()) |r| : (position += 1) try map.put(self.a, r.slot, position);
            self.ranks[side] = map;
        }
        return self.ranks[side].?.get(row.slot) orelse std.math.maxInt(u64);
    }

    /// Every product using `map` on the target, by an upward walk, and the
    /// lowest saved-order one. Openings and other subtractions excluded.
    fn users(self: *Analysis, map: u64, out: *Set) !?u64 {
        const p = self.pins[1];
        if (p.byId(map) == null) return null;
        var visited: Set = .empty;
        defer visited.deinit(self.a);
        var stack: std.ArrayList(u64) = .empty;
        defer stack.deinit(self.a);
        try visited.put(self.a, map, {});
        try stack.append(self.a, map);
        var best: ?u64 = null;
        var best_rank: u64 = std.math.maxInt(u64);
        while (stack.pop()) |id| {
            try self.visit();
            const row = p.byId(id) orelse continue;
            const kind = try self.kindOf(row);
            if (kind.global) return self.route(.scene_wide, id);
            if (kind.product and !kind.subtraction) {
                try out.put(self.a, id, {});
                if (out.count() + self.products.count() > self.ceiling()) return self.route(.product_ceiling, 0);
                const r = try self.rank(1, row);
                if (r < best_rank) {
                    best_rank = r;
                    best = id;
                }
            }
            try self.expand(id, 0b10, &visited, &stack);
        }
        return best;
    }

    /// Maps met by the shared-map rule, and the products whose maps it read.
    const MapState = struct {
        all: Set = .empty,
        /// Maps met but not yet decided.
        pending: std.ArrayList(u64) = .empty,
        /// Lowest-ranked prepared target user of each map: rank and ID.
        lowest: roles.LiveMap(u64, [2]u64) = .empty,
        /// (product, map) pairs of the target.
        uses: std.AutoHashMapUnmanaged([2]u64, void) = .empty,
        scanned: Set = .empty,
        scratch: Set = .empty,

        fn deinit(self: *MapState, a: std.mem.Allocator) void {
            self.all.deinit(a);
            self.pending.deinit(a);
            self.lowest.deinit(a);
            self.uses.deinit(a);
            self.scanned.deinit(a);
            self.scratch.deinit(a);
        }
    };

    /// Read the maps product `id` uses on `sides`, once. A `lead` product is
    /// prepared from the target and can take a map's first occurrence; a
    /// companion is unchanged and cannot. The representation items read
    /// count toward the visit budget.
    ///
    /// A companion later made affected (every user of a moved map) is not
    /// read again. Its maps are already pending or decided, from the target
    /// side, which is all of it: an unchanged product has the same maps in
    /// both pins. It is missing only from `lowest`, and it cannot take a
    /// map's lead anyway: unchanged, it ranks after the map's displayed
    /// first occurrence, and a map whose displayed first occurrence left it
    /// is decided by walking all of its target users (`users`).
    fn collectMaps(self: *Analysis, state: *MapState, id: u64, sides: u8, lead: bool) !void {
        const entry = try state.scanned.getOrPut(self.a, id);
        if (entry.found_existing) return;
        for (self.pins, 0..) |p, side| {
            if (sides & (@as(u8, 1) << @intCast(side)) == 0) continue;
            const row = p.byId(id) orelse continue;
            const kind = try self.kindOf(row);
            if (kind.subtraction) continue;
            state.scratch.clearRetainingCapacity();
            var nested = false;
            productMaps(self.a, p, self.kinds, row, &state.scratch, &nested, .{ .visits = &self.plan.counts.visits, .max = self.options.limits.max_visits }) catch |err| switch (err) {
                error.OverBudget => return self.route(.routing_budget, 0),
                else => |e| return e,
            };
            if (nested) return self.route(.unsupported, id);
            var it = state.scratch.keyIterator();
            while (it.next()) |map| {
                const seen = try state.all.getOrPut(self.a, map.*);
                if (!seen.found_existing) try state.pending.append(self.a, map.*);
                if (side == 0) continue;
                try state.uses.put(self.a, .{ id, map.* }, {});
                if (!lead) continue;
                const r = try self.rank(1, row);
                const lowest = try state.lowest.getOrPut(self.a, map.*);
                if (!lowest.found_existing or r < lowest.value_ptr[0]) lowest.value_ptr.* = .{ r, id };
            }
        }
    }

    /// The shared-map rule. Each map a prepared product uses (on either
    /// side) keeps its master at the first occurrence the displayed table
    /// records unless an affected product takes the lead or that occurrence
    /// stops using the map. An unchanged first occurrence outside the
    /// prepared set is prepared as a companion; a moved one makes every user
    /// of the map affected. Companions and those users are prepared too, so
    /// their own maps are decided the same way, until no product is added.
    /// A later decision never changes an earlier one: the products a
    /// decision adds are unchanged, and an unchanged user ranks after its
    /// map's displayed first occurrence.
    fn sharedMaps(self: *Analysis) !void {
        _ = self.options.preflight_enabled orelse return;
        var state: MapState = .{};
        defer state.deinit(self.a);
        {
            const initial = try sortedKeys(self.a, &self.products);
            defer self.a.free(initial);
            for (initial) |id| try self.collectMaps(&state, id, 0b11, true);
        }
        self.plan.counts.maps = state.all.count();
        if (state.all.count() == 0) return;
        // Only a preparation that ran to the end without a bailout, with a
        // known cache state, leaves masters a patch can rebuild.
        if (self.options.bail != .clean or self.options.cache == .unknown) return self.route(.admission, 0);
        // A disabled cache keeps no master, but the rule still applies: an
        // occurrence prepared without its map's first occurrence emits its
        // items in another order, because the first one's uploads are shared
        // within a preparation whatever the cache does.
        const masters = self.options.masters orelse return self.route(.unsupported, 0);
        var companions: Set = .empty;
        defer companions.deinit(self.a);
        var updates: std.ArrayList(MasterUpdate) = .empty;
        defer updates.deinit(self.a);
        while (state.pending.pop()) |map| {
            const before = masters.get(map);
            var after: ?u64 = null;
            var after_rank: u64 = std.math.maxInt(u64);
            var walked: Set = .empty;
            defer walked.deinit(self.a);
            if (before) |first| {
                if (!self.products.contains(first)) {
                    // Unaffected: it still maps `map`, ahead of every other
                    // unaffected user.
                    const row = self.pins[1].byId(first) orelse return self.route(.unsupported, first);
                    after = first;
                    after_rank = try self.rank(1, row);
                } else if (!state.uses.contains(.{ first, map })) {
                    // The first occurrence left the map: find the next user.
                    after = try self.users(map, &walked);
                    if (after) |id| after_rank = try self.rank(1, self.pins[1].byId(id).?);
                }
            }
            // An affected user ranked lower takes the lead. Without a
            // displayed first occurrence every target user is affected.
            if (state.lowest.get(map)) |candidate| if (candidate[0] < after_rank) {
                after = candidate[1];
                after_rank = candidate[0];
            };
            if (before != null and after != before) {
                // Every user now clones a master built elsewhere.
                if (walked.count() == 0) _ = try self.users(map, &walked);
                var each = walked.keyIterator();
                while (each.next()) |user| {
                    _ = companions.remove(user.*);
                    try self.products.put(self.a, user.*, {});
                }
                // Over the ceiling already: route before reading their maps.
                if (self.products.count() + companions.count() > self.ceiling()) return self.route(.product_ceiling, 0);
                each = walked.keyIterator();
                while (each.next()) |user| try self.collectMaps(&state, user.*, 0b10, true);
            } else if (after) |first| {
                if (!self.products.contains(first) and !companions.contains(first)) {
                    try companions.put(self.a, first, {});
                    try self.collectMaps(&state, first, 0b10, false);
                }
            }
            if (self.products.count() + companions.count() > self.ceiling()) return self.route(.product_ceiling, 0);
            try updates.append(self.a, .{ .map = map, .first = after orelse 0 });
        }
        self.plan.counts.maps = state.all.count();
        var each = companions.keyIterator();
        while (each.next()) |id| try self.products.put(self.a, id.*, {});
        self.plan.companions = try sortedKeys(self.a, &companions);
        errdefer {
            self.a.free(self.plan.companions);
            self.plan.companions = &.{};
        }
        self.plan.masters = try updates.toOwnedSlice(self.a);
    }

    /// In scope and with a representation, by the scene's flags.
    pub fn renderable(self: *const Analysis, borrow: *const pin.Borrow, id: u64, flags: u32) bool {
        const row = borrow.byId(id) orelse return false;
        if (!self.kinds.matches(borrow, row, flags)) return false;
        const attribute = borrow.schema().attrIndex(row.type_id, "Representation") orelse return false;
        const value = edit.EditOverlay.attr(borrow.record(row), attribute) orelse return false;
        return !std.mem.eql(u8, std.mem.trim(u8, value, " \t\r\n"), "$");
    }

    fn finish(self: *Analysis) !void {
        var live_ids: std.ArrayList(u64) = .empty;
        defer live_ids.deinit(self.a);
        var deleted: std.ArrayList(u64) = .empty;
        defer deleted.deinit(self.a);
        var it = self.products.keyIterator();
        while (it.next()) |id| {
            if (self.pins[1].byId(id.*) != null) try live_ids.append(self.a, id.*) else try deleted.append(self.a, id.*);
        }
        wasm_sort.sortUnstable(u64, live_ids.items, {}, std.sort.asc(u64));
        wasm_sort.sortUnstable(u64, deleted.items, {}, std.sort.asc(u64));
        if (self.options.flags) |scene_flags| {
            var delta: i64 = 0;
            for ([_][]const u64{ live_ids.items, deleted.items }) |ids| for (ids) |id| {
                delta += @as(i64, @intFromBool(self.renderable(self.pins[1], id, scene_flags))) - @intFromBool(self.renderable(self.pins[0], id, scene_flags));
            };
            self.plan.rendered_delta = delta;
        }
        self.plan.relabeled = try sortedKeys(self.a, &self.relabeled);
        self.plan.prepare = try live_ids.toOwnedSlice(self.a);
        self.plan.deleted = try deleted.toOwnedSlice(self.a);
        self.plan.counts.affected = self.products.count() - self.plan.companions.len;
        self.plan.counts.companions = self.plan.companions.len;
        self.plan.counts.deleted = self.plan.deleted.len;
    }
};

fn sortedKeys(a: std.mem.Allocator, set: *const Set) ![]u64 {
    const out = try a.alloc(u64, set.count());
    var it = set.keyIterator();
    var i: usize = 0;
    while (it.next()) |id| : (i += 1) out[i] = id.*;
    wasm_sort.sortUnstable(u64, out, {}, std.sort.asc(u64));
    return out;
}

/// Products whose geometry differs between the displayed and target pins.
/// Both pins belong to one owner; `index` is that owner's M2-B base reverse
/// index. Scratch is freed before returning; the plan owns its slices.
pub fn analyse(a: std.mem.Allocator, displayed: *const pin.Borrow, target: *const pin.Borrow, kinds: *const Kinds, index: *const delete_index.Index, options: AnalysisOptions) !Plan {
    var self: Analysis = .{
        .a = a,
        .pins = .{ displayed, target },
        .kinds = kinds,
        .index = index,
        .base = target.snapshot.reader.editBase(),
        .options = options,
        .moving = options.layout != null and options.flags != null,
    };
    defer self.deinit();
    errdefer self.plan.deinit(a);
    if (displayed.stamp().eql(target.stamp())) return self.plan;
    if (!self.base.schemaBound()) {
        self.plan.reason = .unsupported;
        return self.plan;
    }
    run(&self) catch |err| if (err != error.Routed) return err;
    if (self.plan.reason != .none) {
        // A routed plan prepares nothing.
        a.free(self.plan.companions);
        self.plan.companions = &.{};
        a.free(self.plan.masters);
        self.plan.masters = &.{};
        return self.plan;
    }
    if (self.plan.moves == null) try self.finish();
    self.plan.metadata_only = self.plan.counts.changed_rows != 0 and self.plan.counts.geometry_rows == 0;
    return self.plan;
}

/// The companions a patch of `products` at one revision would prepare: the
/// recorded first occurrence of every map they use, when not among them.
/// For probes and tests of the shared-map rule.
pub fn firstOccurrences(a: std.mem.Allocator, borrow: *const pin.Borrow, kinds: *const Kinds, masters: *const Masters, products: []const u64) ![]u64 {
    var companions: Set = .empty;
    defer companions.deinit(a);
    var maps: Set = .empty;
    defer maps.deinit(a);
    var nested = false;
    for (products) |id| {
        const row = borrow.byId(id) orelse continue;
        maps.clearRetainingCapacity();
        var scanned: u64 = 0;
        try productMaps(a, borrow, kinds, row, &maps, &nested, .{ .visits = &scanned });
        var it = maps.keyIterator();
        while (it.next()) |map| {
            const first = masters.get(map.*) orelse continue;
            if (std.mem.indexOfScalar(u64, products, first) == null) try companions.put(a, first, {});
        }
    }
    if (nested) return error.Unsupported;
    return sortedKeys(a, &companions);
}

fn run(self: *Analysis) !void {
    try self.changes();
    if (self.plan.reason != .none) return;
    try self.walk();
    if (self.moving and self.products.count() != 0) {
        if (try self.options.layout.?.build(self)) |moves| {
            self.plan.moves = moves;
            // Moves bypass live.prepare, including its final cancellation
            // check. Even a walk shorter than one polling interval must stop.
            try self.check();
            self.plan.counts.affected = self.products.count();
            return;
        }
        self.moving = false;
        if (self.products.count() > self.ceiling()) return self.route(.product_ceiling, 0);
    }
    try self.sharedMaps();
}

// ---------------------------------------------------------------------------
// Scenes and patches

pub const SceneOptions = struct {
    flags: u32,
    /// Table of the displayed full preparation, in host instance order.
    instances: ?Instances = null,
    /// The displayed scene's rebase origin in metres (its `model_origin`).
    /// Required when `flags` rebase to the origin.
    origin: ?[3]f64 = null,
    /// Rendered products of the displayed scene; zero disables the
    /// percentage ceiling.
    products: u64 = 0,
    /// The displayed full preparation's cache run: `enabled` when it ran
    /// enabled to the end (which excludes a bailout), `disabled` when it ran
    /// without the cache.
    cache: CacheState = .unknown,
    /// Whether that preparation's cache bailed out. With the preflight on,
    /// `unknown` leaves the cache state unknown: mapped changes then route
    /// `admission`.
    bail: Bail = .unknown,
    quality: ?geom.curve_quality.Options = null,
    /// Byte cap of each frame-capture preparation.
    limit_bytes: usize = std.math.maxInt(usize),
    /// Products the scope renders, tried in saved order to capture the frame
    /// reference. When none fixes it, the scene opens without a frame and
    /// every refresh routes `frame`.
    max_frame_attempts: u32 = 64,
    /// Explicit modelOrigin uses zero. A stream can supply its own reference.
    reference: ?[3]f64 = null,
    /// A copied origin without its file-space reference.
    unknown_origin: bool = false,
};

/// Scene identities, unique per process, so a patch names its scene even
/// after another scene reuses the freed one's address.
var next_scene_serial: std.atomic.Value(usize) = .init(1);

/// Owner-lifetime state a scene borrows to prepare: the M4-B role index.
pub const Context = struct {
    role_base: *const roles.Base,
    /// Charged allocator for per-preparation role deltas.
    delta_allocator: std.mem.Allocator,
};

/// One displayed full scene. Holds its revision pin until closed.
pub const Scene = struct {
    allocator: std.mem.Allocator,
    /// This scene's identity; every patch it refreshes records it.
    serial: u64,
    snapshot: *pin.Snapshot,
    flags: u32,
    frame: ?RenderFrame,
    /// The product whose first group fixed the frame reference.
    reference_product: u64 = 0,
    preflight_enabled: bool,
    cache: CacheState,
    bail: Bail,
    /// Rendered products for the percentage ceiling; publication applies
    /// each patch's `rendered_delta`.
    products: u64,
    quality: ?geom.curve_quality.Options,
    kinds: Kinds,
    /// First occurrence of every map at the displayed revision.
    masters: Masters = .empty,
    layout: ?motion.Layout = null,
    /// Geometry publications since open, including same-revision streams.
    generation: u64 = 0,
    unknown_origin: bool = false,

    /// Takes its own reference on `snapshot`. The caller holds the owner lock.
    pub fn open(a: std.mem.Allocator, snapshot: *pin.Snapshot, context: Context, options: SceneOptions) !*Scene {
        try live.validateFlags(options.flags);
        const rebased = options.flags & prepared.prepare_flag_coordinate_to_origin != 0;
        if (rebased != (options.origin != null)) return error.InvalidOptions;
        if (options.unknown_origin and (!rebased or options.reference != null or options.instances != null)) return error.InvalidOptions;
        if (options.reference) |reference| {
            if (!rebased or (options.instances != null and !std.meta.eql(reference, [3]f64{ 0, 0, 0 }))) return error.InvalidOptions;
        }
        var borrow = try pin.Borrow.begin(snapshot);
        defer borrow.end();
        const preflight = scoped.admissionOf(&borrow).preflight_enabled;
        var cache = options.cache;
        var bail = options.bail;
        switch (cache) {
            // A cache that ran enabled to the end did not bail out.
            .enabled => {
                if (bail == .bailed) return error.InvalidOptions;
                bail = .clean;
            },
            // An admitted cache ends disabled only through a bailout. A
            // declined one may have re-enabled for shared representations
            // and then bailed, so without a bail state its run stays
            // unknown and mapped changes route `admission`.
            .disabled => if (preflight) {
                if (bail == .clean) return error.InvalidOptions;
                bail = .bailed;
            },
            // An admitted cache that did not bail ran enabled.
            .unknown => if (preflight and bail == .clean) {
                cache = .enabled;
            },
        }
        const self = try a.create(Scene);
        errdefer a.destroy(self);
        self.* = .{
            .allocator = a,
            .serial = next_scene_serial.fetchAdd(1, .monotonic),
            .snapshot = snapshot,
            .flags = options.flags,
            .frame = null,
            .unknown_origin = options.unknown_origin,
            .preflight_enabled = preflight,
            .cache = cache,
            .bail = bail,
            .products = options.products,
            .quality = options.quality,
            .kinds = try Kinds.init(a, borrow.schema()),
        };
        errdefer self.kinds.deinit(a);
        self.masters = try buildMasters(a, &borrow, &self.kinds);
        errdefer self.masters.deinit(a);
        if (options.unknown_origin) {
            // Keep the requested rebase for a full redraw. The displayed
            // reference could be arbitrary, even when auto and zero agree.
            self.frame = .{ .fixed = true, .origin = options.origin.? };
        } else if (options.origin != null or options.instances != null) {
            var delta = try roles.Delta.build(context.delta_allocator, &borrow, context.role_base);
            defer delta.deinit(context.delta_allocator);
            const view: roles.View = .{ .base = context.role_base, .delta = &delta, .borrow = &borrow };
            if (options.origin) |origin| {
                if (options.reference) |reference| {
                    self.frame = .{ .fixed = true, .reference = reference, .origin = origin };
                } else if (try self.captureFrame(view, origin, .{ .limit_bytes = options.limit_bytes, .max_attempts = options.max_frame_attempts })) |captured| {
                    self.frame = captured.frame;
                    self.reference_product = captured.product;
                }
            }
            if (options.instances) |instances| {
                if (!rebased or self.frame != null) self.layout = try motion.Layout.init(a, view, instances, self.frame orelse .{});
            }
        }
        snapshot.retain();
        return self;
    }

    // A formerly omitted group can become the first upload. Appended rows
    // have no stable slot order, so recheck whenever the lead is appended.
    fn referenceAffected(self: *const Scene, target: *const pin.Borrow, ids: []const u64) bool {
        const first = target.byId(self.reference_product) orelse return true;
        if (first.slot >= baseRows(target)) return true;
        for (ids) |id| {
            const candidate = target.byId(id) orelse continue;
            if (candidate.slot <= first.slot) return true;
        }
        return false;
    }

    // A changed reference can reround a stationary product or any child
    // even when both endpoints agree. For a small ordinary patch compare
    // every target row under the displayed and fixed-origin frames. Keep
    // only a bounded matrix table between probes, never two mesh batches.
    fn sameRows(self: *const Scene, target: *const pin.Borrow, ids: []const u64, options: RefreshOptions, peak: *u64) !bool {
        const current = self.frame.?;
        if (!self.unknown_origin and std.meta.eql(current.reference, [3]f64{ 0, 0, 0 })) return true;
        if (target.slotBound() > 512) return false;
        // No retained products means the patch can switch frames directly.
        const product = target.schema().entityIndex("IFCPRODUCT") orelse return false;
        var rows = target.rowsOfType(product, true);
        while (try rows.next()) |row| {
            if (self.kinds.matches(target, row, self.flags) and std.mem.indexOfScalar(u64, ids, row.id) == null) break;
        } else return true;

        if (self.unknown_origin) return false;

        const Row = struct { id: u64, geometry: u32, matrix: [16]f32 };
        var table: [128]Row = undefined;
        var count: usize = 0;
        var frames = [_]RenderFrame{ current, .{ .fixed = true, .origin = current.origin } };
        for (&frames, 0..) |*frame, pass| {
            var stats: scoped.Stats = .{};
            defer peak.* = @max(peak.*, stats.peak_bytes);
            const batch = live.prepare(self.allocator, target, .{
                .flags = self.flags,
                .scope = .full,
                .quality = self.quality,
                .limit_bytes = @min(options.limit_bytes, 24 * 1024 * 1024),
                .cancellation = options.cancellation,
                .frame = frame,
                .force_cache = self.cache == .enabled and !self.preflight_enabled,
            }, &stats) catch |err| switch (err) {
                error.OutOfMemory, error.ClosedModel, error.Cancelled => return err,
                else => return false,
            };
            defer batch.destroy();
            const data = batch.result.render_storage;
            const n = data.instance_entity_indices.len;
            if (n > table.len or (pass != 0 and n != count)) return false;
            count = n;
            for (data.instance_entity_indices, 0..) |entity, i| {
                const row: Row = .{
                    .id = data.entity_express_ids[entity],
                    .geometry = data.instance_geometry_indices[i],
                    .matrix = data.instance_matrices[16 * i ..][0..16].*,
                };
                if (pass == 0) table[i] = row else if (!std.meta.eql(table[i], row)) return false;
            }
        }
        return true;
    }

    const Captured = struct { frame: RenderFrame, product: u64 };
    const CaptureOptions = struct {
        limit_bytes: usize,
        max_attempts: u32 = 64,
        cancellation: ?*const std.atomic.Value(u32) = null,
        peak: ?*u64 = null,
    };

    /// The full scene takes its reference from the first product, in saved
    /// order, whose first group uploads. Prepare the products the scope
    /// renders alone in that order until one does. If none does within
    /// `max_frame_attempts`, the scene keeps no frame.
    fn captureFrame(self: *const Scene, view: roles.View, origin: [3]f64, options: CaptureOptions) !?Captured {
        const borrow = view.borrow;
        const product = borrow.schema().entityIndex("IFCPRODUCT") orelse return null;
        var rows = borrow.rowsOfType(product, true);
        var attempts: u32 = 0;
        while (try rows.next()) |row| {
            // Outside the scope, or no representation: nothing to upload.
            if (!self.kinds.matches(borrow, row, self.flags)) continue;
            const representation = borrow.schema().attrIndex(row.type_id, "Representation") orelse continue;
            const value = edit.EditOverlay.attr(borrow.record(row), representation) orelse continue;
            if (std.mem.eql(u8, std.mem.trim(u8, value, " \t\r\n"), "$")) continue;
            if (attempts == options.max_attempts) return null;
            attempts += 1;
            var frame: RenderFrame = .{};
            var stats: scoped.Stats = .{};
            defer if (options.peak) |peak| {
                peak.* = @max(peak.*, stats.peak_bytes);
            };
            const ids = [_]u64{row.id};
            const batch = live.prepare(self.allocator, borrow, .{
                .flags = self.flags,
                .scope = .{ .selected = &ids },
                .index = view,
                .quality = self.quality,
                .limit_bytes = options.limit_bytes,
                .cancellation = options.cancellation,
                .frame = &frame,
            }, &stats) catch |err| switch (err) {
                error.OutOfMemory, error.ResourceLimit, error.ClosedModel, error.Cancelled => return err,
                else => continue,
            };
            batch.destroy();
            if (!frame.captured) continue;
            return .{ .frame = .{ .fixed = true, .reference = frame.reference, .origin = origin }, .product = row.id };
        }
        return null;
    }

    /// Caller holds the owner lock.
    pub fn close(self: *Scene) void {
        const a = self.allocator;
        self.snapshot.releaseLocked();
        self.kinds.deinit(a);
        self.masters.deinit(a);
        self.dropLayout();
        a.destroy(self);
    }

    fn dropLayout(self: *Scene) void {
        if (self.layout) |*layout| layout.deinit(self.allocator);
        self.layout = null;
    }

    pub fn stamp(self: *const Scene) pin.Stamp {
        return self.snapshot.stamp;
    }

    /// Install a patch: the scene now shows its target revision. Refused,
    /// with the scene unchanged, unless this scene refreshed the patch
    /// (`SceneMismatch`), it still shows the patch's source revision and
    /// retains any row layout the patch depends on (`StaleResult`).
    pub fn publish(self: *Scene, patch: *Patch) !void {
        if (patch.scene != self.serial) return error.SceneMismatch;
        if (!self.snapshot.stamp.eql(patch.from)) return error.StaleResult;
        // A full stream can repack the table and replace its reference
        // without changing the revision. A pending replacement, removal
        // or move still belongs to the old geometry generation.
        const geometry = patch.plan.moves != null or patch.plan.prepare.len != 0 or patch.removed.len != 0;
        if (geometry and patch.generation != self.generation) return error.StaleResult;
        if (patch.stream) |windows| return self.publishFull(patch, windows);
        if (patch.plan.reason != .none) return error.FullRefreshRequired;
        const next = patch.target orelse return error.StaleResult;
        // Reserve before the swap so publication cannot fail half way.
        try self.masters.ensureUnusedCapacity(self.allocator, @intCast(patch.plan.masters.len));
        for (patch.plan.masters) |update| {
            if (update.first == 0) _ = self.masters.remove(update.map) else self.masters.putAssumeCapacity(update.map, update.first);
        }
        patch.target = null;
        self.snapshot.releaseLocked();
        self.snapshot = next;
        self.preflight_enabled = patch.preflight_enabled;
        // No-op and label-only patches have no authority over the frame.
        if (!geometry) return;
        if (self.reference_product != 0 and patch.reference_product == 0) {
            if (self.frame) |*frame| frame.reference = .{ 0, 0, 0 };
        }
        self.reference_product = patch.reference_product;
        self.unknown_origin = false;
        // Replacement geometry may be packed in any order by the host.
        // Keep the original row map only across moves and metadata edits.
        if (patch.plan.prepare.len != 0 or patch.removed.len != 0) self.dropLayout();
        if (self.products != 0) {
            const count = @as(i128, self.products) + patch.plan.rendered_delta;
            self.products = @intCast(@max(1, count));
        }
        self.generation += 1;
    }

    /// Install a drained full stream (design 2.6): the scene now shows the
    /// stream's target with its cache run, product count and frame, and the
    /// first-occurrence table of the target. Refused, with the scene
    /// unchanged, until every window is prepared (`StreamIncomplete`) or when
    /// a product was excluded for a resource limit (`ResourceLimit`: the
    /// scene stays stale).
    fn publishFull(self: *Scene, patch: *Patch, windows: *live.Windows) !void {
        if (!windows.finished()) return error.StreamIncomplete;
        if (windows.resourceExclusions() != 0) return error.ResourceLimit;
        const next = patch.target orelse return error.StaleResult;
        // Everything that can fail precedes the swap.
        var masters = blk: {
            var borrow = try pin.Borrow.begin(next);
            defer borrow.end();
            break :blk try buildMasters(self.allocator, &borrow, &self.kinds);
        };
        errdefer masters.deinit(self.allocator);
        const admission = windows.stats.admission;
        const rebased = self.flags & prepared.prepare_flag_coordinate_to_origin != 0;
        if (rebased and !windows.frame.fixed and windows.stats.rendered_products != 0) return error.FrameUnavailable;
        self.masters.deinit(self.allocator);
        self.masters = masters;
        self.dropLayout();
        patch.target = null;
        self.snapshot.releaseLocked();
        self.snapshot = next;
        self.preflight_enabled = admission.preflight_enabled;
        self.cache = if (admission.enabled) .enabled else .disabled;
        self.bail = if (admission.bailed_out) .bailed else .clean;
        self.products = windows.stats.rendered_products;
        if (rebased and windows.frame.fixed) {
            self.frame = windows.frame;
            self.unknown_origin = false;
            self.reference_product = patch.reference_product;
        }
        self.generation += 1;
    }
};

pub const RefreshOptions = struct {
    limits: Limits = .{},
    /// Cap on every byte the patch preparation requests, result included.
    limit_bytes: usize = std.math.maxInt(usize),
    cancellation: ?*const std.atomic.Value(u32) = null,
    report: ?*geom.diagnostics.Report = null,
};

/// The result of one refresh. Owns its target pin until published or
/// destroyed, and its batch until taken.
pub const Patch = struct {
    allocator: std.mem.Allocator,
    /// `Scene.serial` of the scene that refreshed it: only that scene can
    /// publish it.
    scene: u64,
    from: pin.Stamp,
    to: pin.Stamp,
    target: ?*pin.Snapshot,
    plan: Plan,
    batch: ?*batches.Batch = null,
    /// Deleted products and prepared products with no instances, ascending.
    removed: []u64 = &.{},
    preflight_enabled: bool = false,
    stats: scoped.Stats = .{},
    /// A full patch (`beginFull`): the stream of the whole target scene.
    /// The host pulls it to the end, then publishes the patch.
    stream: ?*live.Windows = null,
    generation: u64 = 0,
    reference_product: u64 = 0,

    pub fn reason(self: *const Patch) Reason {
        return self.plan.reason;
    }

    /// Transfer the owned batch to the caller.
    pub fn takeBatch(self: *Patch) ?*batches.Batch {
        const batch = self.batch;
        self.batch = null;
        return batch;
    }

    /// Caller holds the owner lock.
    pub fn destroy(self: *Patch) void {
        const a = self.allocator;
        if (self.batch) |batch| batch.destroy();
        if (self.stream) |windows| windows.destroy();
        if (self.target) |snapshot| snapshot.releaseLocked();
        self.plan.deinit(a);
        a.free(self.removed);
        a.destroy(self);
    }
};

/// Refresh `scene` to `target`. The caller holds the owner lock; `index` is
/// the owner's M2-B base reverse index, or null when none is ready. Takes
/// its own reference on `target`. A preparation failure (cap, memory,
/// cancellation, closed owner) returns the error and leaves the scene and
/// every earlier patch unchanged.
pub fn refresh(a: std.mem.Allocator, scene: *const Scene, target: *pin.Snapshot, index: ?*const delete_index.Index, context: Context, options: RefreshOptions) !*Patch {
    const self = try a.create(Patch);
    errdefer a.destroy(self);
    self.* = .{ .allocator = a, .scene = scene.serial, .from = scene.snapshot.stamp, .to = target.stamp, .target = null, .plan = .{} };
    self.generation = scene.generation;
    self.reference_product = scene.reference_product;
    var displayed = try pin.Borrow.begin(scene.snapshot);
    defer displayed.end();
    var borrow = try pin.Borrow.begin(target);
    defer borrow.end();
    self.preflight_enabled = scoped.admissionOf(&borrow).preflight_enabled;
    if (self.preflight_enabled != scene.preflight_enabled) {
        self.plan.reason = .admission;
    } else if (index) |reverse| {
        self.plan = try analyse(a, &displayed, &borrow, &scene.kinds, reverse, .{
            .limits = options.limits,
            .layout = if (scene.layout) |*layout| layout else null,
            .reference_product = scene.reference_product,
            .limit_bytes = options.limit_bytes,
            .scene_products = scene.products,
            .preflight_enabled = scene.preflight_enabled,
            .cache = scene.cache,
            .bail = scene.bail,
            .flags = scene.flags,
            .masters = &scene.masters,
            .cancellation = options.cancellation,
        });
    } else if (!displayed.stamp().eql(borrow.stamp())) {
        self.plan.reason = .index_unavailable;
    }
    errdefer self.plan.deinit(a);
    if (self.plan.reason == .none and scene.flags & prepared.prepare_flag_coordinate_to_origin != 0 and scene.frame == null) self.plan.reason = .frame;
    if (self.plan.moves) |moves| {
        self.stats.peak_bytes = moves.bytes();
        if (moves.fixed_origin) self.reference_product = 0;
    } else if (self.plan.reason == .none and (self.plan.prepare.len != 0 or self.plan.deleted.len != 0)) ordinary: {
        var delta = try roles.Delta.build(context.delta_allocator, &borrow, context.role_base);
        defer delta.deinit(context.delta_allocator);
        var frame: ?RenderFrame = scene.frame;
        const view: roles.View = .{ .base = context.role_base, .delta = &delta, .borrow = &borrow };
        var capture_peak: u64 = 0;
        // An unknown frame cannot be mixed with retained rows.
        var switch_frame = scene.unknown_origin;
        if (!switch_frame and scene.reference_product != 0 and scene.referenceAffected(&borrow, self.plan.prepare)) {
            const displayed_frame = scene.frame.?;
            const captured = try scene.captureFrame(view, displayed_frame.origin, .{
                .limit_bytes = options.limit_bytes,
                .cancellation = options.cancellation,
                .peak = &capture_peak,
            });
            switch_frame = captured == null or captured.?.product != scene.reference_product or
                !std.meta.eql(captured.?.frame.reference, displayed_frame.reference);
        }
        if (switch_frame) {
            if (!try scene.sameRows(&borrow, self.plan.prepare, options, &capture_peak)) {
                self.plan.reason = .frame;
                self.stats.peak_bytes = capture_peak;
                break :ordinary;
            }
            frame = .{ .fixed = true, .origin = scene.frame.?.origin };
            self.reference_product = 0;
        }
        if (self.plan.prepare.len == 0) {
            self.removed = try a.dupe(u64, self.plan.deleted);
            self.stats.peak_bytes = capture_peak;
            break :ordinary;
        }
        const batch = try live.prepare(a, &borrow, .{
            .flags = scene.flags,
            .scope = .{ .selected = self.plan.prepare },
            .index = view,
            .quality = scene.quality,
            .report = options.report,
            .cancellation = options.cancellation,
            .limit_bytes = options.limit_bytes,
            .frame = if (frame) |*f| f else null,
            .force_cache = scene.cache == .enabled and !self.preflight_enabled,
        }, &self.stats);
        errdefer batch.destroy();
        self.stats.peak_bytes = @max(self.stats.peak_bytes, capture_peak);
        const admission = self.stats.admission;
        if (self.plan.counts.maps != 0 and (admission.bailed_out or (scene.cache == .disabled and admission.enabled))) {
            // The patch's cache ran unlike the displayed scene's.
            batch.destroy();
            a.free(self.plan.prepare);
            self.plan.prepare = &.{};
            self.plan.reason = .admission;
        } else {
            self.removed = try removals(a, &self.plan, &batch.result);
            self.batch = batch;
        }
    }
    target.retain();
    self.target = target;
    return self;
}

pub const FullOptions = struct {
    /// Why the scene needs a full refresh (a routed `refresh`); reported.
    reason: Reason = .none,
    topology: scoped.TopologyMode = scoped.default_topology,
    batch: batches.Options = .{},
    window_bytes: usize = 2 * 1024 * 1024,
    /// Cap on every byte the stream requests, unreleased batches included.
    limit_bytes: usize = std.math.maxInt(usize),
    cancellation: ?*const std.atomic.Value(u32) = null,
    details: []geom.diagnostics.Record = &.{},
    /// Receives the stream's statistics, also when it fails to begin.
    stats: ?*live.StreamStats = null,
};

/// Begin a full refresh of `scene` to `target` as a stream of product
/// windows in the scene's frame and flags (design 2.6). The patch holds the
/// target pin; the scene keeps its displayed pin and stays readable until
/// `Scene.publish` installs the drained stream. Destroying the patch at any
/// point cancels it. The caller holds the owner lock.
pub fn beginFull(a: std.mem.Allocator, scene: *const Scene, target: *pin.Snapshot, context: Context, options: FullOptions) !*Patch {
    const self = try a.create(Patch);
    errdefer a.destroy(self);
    self.* = .{ .allocator = a, .scene = scene.serial, .from = scene.snapshot.stamp, .to = target.stamp, .target = null, .plan = .{ .reason = options.reason } };
    var local: live.StreamStats = .{};
    const stats = options.stats orelse &local;
    // Match a full prepare with an explicit modelOrigin across windows.
    const frame: ?RenderFrame = if (scene.frame) |current| .{ .fixed = true, .origin = current.origin } else null;
    self.stream = try live.Windows.create(a, target, .{
        .flags = scene.flags,
        .index = context.role_base,
        .topology = options.topology,
        .batch = options.batch,
        .window_bytes = options.window_bytes,
        .quality = scene.quality,
        .cancellation = options.cancellation,
        .details = options.details,
        .frame = frame,
        .limit_bytes = options.limit_bytes,
    }, stats);
    self.preflight_enabled = stats.admission.preflight_enabled;
    target.retain();
    self.target = target;
    return self;
}

/// Deleted products plus prepared products without an instance.
fn removals(a: std.mem.Allocator, plan: *const Plan, result: anytype) ![]u64 {
    var present: Set = .empty;
    defer present.deinit(a);
    const storage = result.render_storage;
    for (storage.instance_entity_indices) |entity| try present.put(a, storage.entity_express_ids[entity], {});
    var out: std.ArrayList(u64) = .empty;
    errdefer out.deinit(a);
    try out.appendSlice(a, plan.deleted);
    for (plan.prepare) |id| if (!present.contains(id)) try out.append(a, id);
    wasm_sort.sortUnstable(u64, out.items, {}, std.sort.asc(u64));
    return out.toOwnedSlice(a);
}
