const std = @import("std");
const cold_host = @import("cold_host.zig").edit_cold_dependencies;
const pin = cold_host.pin;
const edit = cold_host.overlay;
const lazy = cold_host.parser_lazy_value;
const AttrIterator = cold_host.parser_record_store.AttrIterator;
const Scanner = cold_host.ref_scan.Scanner;
const safe = cold_host.safe_delete;
const writer = cold_host.writer;
const Schema = cold_host.schema_metadata.Schema;
const Node = cold_host.schema_validation_types.Node;

pub const Request = union(enum) {
    extract: Extract,
    strip: Strip,

    pub const Extract = struct {
        products: []const u64 = &.{},
        spatial_branches: []const u64 = &.{},
    };
    pub const Strip = packed struct(u32) {
        geometry: bool = false,
        properties: bool = false,
        reserved: u30 = 0,
    };
};

pub const Policy = union(enum) {
    extract,
    strip: Request.Strip,
    merge: struct { regenerate_donor_conflicts: bool, join_spaces_and_zones: bool = false },
};
pub const Options = struct {
    cancellation: ?cold_host.parser_record_store.RecordStore.Cancellation = null,
};
pub const Conflict = struct {
    kind: enum {
        invalid_selection,
        missing_reference,
        required_reference,
        missing_required_inverse,
        inverse_cardinality,
        invalid_endpoint,
        list_cardinality,
        spatial_unreachable,
        spatial_cycle,
        unsupported_edge,
        incompatible_schema,
        incompatible_encoding,
        incompatible_units,
        incompatible_context,
        spatial_anchor_conflict,
        invalid_global_id,
        duplicate_global_id,
        duplicate_unique,
        id_overflow,
        missing_entropy,
    },
    entity: u64,
    holder: ?u64 = null,
    blocking_holder: ?u64 = null,
    role: []const u8 = "",
    min: ?u32 = null,
    max: ?u32 = null,
};
pub const Expansion = struct {
    entity: u64,
    holder: u64,
    reason: enum { descendants, spatial_ancestry, aggregate_parent, opening_host, host_opening, fill_opening, required_owner },
};
pub const Omission = struct {
    entity: u64,
    kept_entity: u64,
    type_name: []const u8,
    reason: enum { excluded_endpoint, unsupported_relationship },
};
pub const Summary = struct {
    input_rows: u32,
    output_rows: u32 = 0,
    rewritten_rows: u32 = 0,
    output_bytes: u64 = 0,
    expanded_products: u32 = 0,
    omitted_relationships: u32 = 0,
    ignored_ids: u32 = 0,
    conflicts: u32 = 0,
};

const Mask = std.DynamicBitSetUnmanaged;
const Allocator = std.mem.Allocator;
const Row = pin.Row;
const none = std.math.maxInt(u32);

pub const Plan = struct {
    stamp: pin.Stamp,
    policy: Policy,
    summary: Summary,
    conflict: ?Conflict = null,
    expansions: std.ArrayList(Expansion) = .empty,
    omissions: std.ArrayList(Omission) = .empty,
    allocator: Allocator,
    keep: Mask = .{},
    unchanged_base: Mask = .{},
    patches: std.AutoHashMapUnmanaged(u32, []const u8) = .empty,

    pub fn deinit(self: *Plan) void {
        self.keep.deinit(self.allocator);
        self.unchanged_base.deinit(self.allocator);
        var patches = self.patches.valueIterator();
        while (patches.next()) |bytes| self.allocator.free(bytes.*);
        self.patches.deinit(self.allocator);
        self.expansions.deinit(self.allocator);
        self.omissions.deinit(self.allocator);
        self.* = undefined;
    }

    pub fn checkInput(self: *const Plan, view: *const pin.Borrow) !void {
        try view.check();
        try pin.checkExpected(view.stamp(), self.stamp);
        if (self.conflict != null) return error.TransformConflict;
    }

    pub fn expansionPage(self: *const Plan, offset: u32, limit: u32) []const Expansion {
        const items = self.expansions.items;
        const start = @min(items.len, offset);
        return items[start..][0..@min(items.len - start, limit)];
    }

    pub fn omissionPage(self: *const Plan, offset: u32, limit: u32) []const Omission {
        const items = self.omissions.items;
        const start = @min(items.len, offset);
        return items[start..][0..@min(items.len - start, limit)];
    }

    fn choice(context: *const anyopaque, slot: u32) writer.RecordChoice {
        const self: *const Plan = @ptrCast(@alignCast(context));
        if (!self.keep.isSet(slot)) return .drop;
        if (self.patches.get(slot)) |patch| return .{ .replace = patch };
        return .keep;
    }

    fn prepareRuns(self: *Plan, view: *const pin.Borrow) !void {
        self.unchanged_base = try self.keep.clone(self.allocator);
        var patches = self.patches.keyIterator();
        while (patches.next()) |slot| self.unchanged_base.unset(slot.*);
        if (view.snapshot.overlay()) |overlay| {
            var touched = overlay.touched.iterator(.{});
            while (touched.next()) |slot| self.unchanged_base.unset(slot);
        }
    }
};

pub fn planTransform(allocator: Allocator, view: *const pin.Borrow, request: Request, options: Options) !Plan {
    var planner: Planner = undefined;
    try planner.init(allocator, view, request, options);
    defer planner.deinit();
    while (!try planner.step(std.math.maxInt(usize))) {}
    return planner.take();
}

/// Keep this at a stable address, along with the input borrow and selection,
/// until done. A slice stops between rows, traversal items and output runs.
pub const Planner = struct {
    result: Plan,
    owns_result: bool = true,
    work: Work,
    mode: union(enum) {
        extract: ExtractWork,
        strip: StripWork,
        graph: GraphWork,
        output: writer.Filtered,
        done,
    } = .done,

    pub fn init(self: *Planner, a: Allocator, view: *const pin.Borrow, request: Request, options: Options) !void {
        try view.check();
        if (options.cancellation) |signal| try signal.check();
        if (!view.reader().editBase().schemaBound()) return error.UnsupportedSchema;
        self.* = .{
            .result = .{
                .stamp = view.stamp(),
                .policy = switch (request) {
                    .extract => .extract,
                    .strip => |profile| .{ .strip = profile },
                },
                .summary = .{ .input_rows = view.count() },
                .allocator = a,
            },
            .work = .{ .a = a, .view = view, .plan = &self.result, .rules = Rules.init(view.schema()), .options = options },
        };
        errdefer self.deinit();
        self.result.keep = try Mask.initEmpty(a, view.slotBound());
        switch (request) {
            .extract => |selection| {
                const state = try ExtractWork.init(&self.work, selection);
                self.mode = .{ .extract = state };
            },
            .strip => |profiles| {
                const state = try StripWork.init(&self.work, profiles);
                self.mode = .{ .strip = state };
            },
        }
    }

    fn clearMode(self: *Planner) void {
        switch (self.mode) {
            .extract => |*state| state.deinit(self.work.a),
            .strip => |*state| state.deinit(self.work.a),
            .graph => |*state| state.deinit(self.work.a),
            else => {},
        }
        self.mode = .done;
    }

    pub fn deinit(self: *Planner) void {
        self.clearMode();
        self.work.deinit();
        if (self.owns_result) self.result.deinit();
    }

    pub fn take(self: *Planner) Plan {
        std.debug.assert(self.mode == .done and self.owns_result);
        self.owns_result = false;
        return self.result;
    }

    pub fn step(self: *Planner, quota: usize) !bool {
        self.work.spent = 0;
        try self.work.pollNow();
        return self.advance(quota) catch |err| switch (err) {
            error.WriteFailed => error.OutOfMemory,
            error.ScanBudget => false,
            error.TransformConflict => conflict: {
                self.result.summary.conflicts = 1;
                self.clearMode();
                break :conflict true;
            },
            else => return err,
        };
    }

    fn advance(self: *Planner, quota: usize) !bool {
        const work = &self.work;
        while (work.spent < quota) {
            switch (self.mode) {
                .extract => |*state| if (try state.advance(work, quota)) {
                    self.clearMode();
                    self.mode = .{ .graph = GraphWork.init(work) };
                },
                .strip => |*state| if (try state.advance(work, quota)) {
                    self.clearMode();
                    self.mode = .{ .graph = GraphWork.init(work) };
                },
                .graph => |*state| if (try state.advance(work, quota)) {
                    self.clearMode();
                    self.result.summary.output_rows = @intCast(self.result.keep.count());
                    self.result.summary.rewritten_rows = self.result.patches.count();
                    try self.result.prepareRuns(work.view);
                    self.mode = .{ .output = try writer.Filtered.init(work.view, self.result.keep, self.result.unchanged_base, &self.result, Plan.choice, work.options.cancellation) };
                },
                .output => |*cursor| {
                    const span = (try cursor.nextWithin(if (quota == std.math.maxInt(usize)) null else cursor.rows.scanned +| @max(1, (quota - work.spent) / 16))) orelse {
                        self.mode = .done;
                        return true;
                    };
                    try work.poll(span.len +| 16);
                    self.result.summary.output_bytes = try writer.addOutputLength(self.result.summary.output_bytes, span.len);
                },
                .done => return true,
            }
        }
        return self.mode == .done;
    }
};

pub const Result = struct {
    pub const digest_algorithm = "blake2s-256";
    input: pin.Stamp,
    donor: ?pin.Stamp = null,
    policy: Policy,
    emitted_bytes: u64,
    digest: [32]u8,
};

/// The caller acquires the input before start and keeps both it and the plan
/// alive until completion or disposal. Each chunk must be accepted only after
/// the sink consumes it. Closing the input revokes subsequent pulls.
pub const Pull = struct {
    plan: *const Plan,
    cursor: writer.Filtered,
    remaining: []const u8 = "",
    count: u64 = 0,
    accepted: u64 = 0,
    // Source digest uses SHA-256. Keep its WASM code generation independent
    // of the transform's incremental chunk hashing.
    hash: std.crypto.hash.blake2.Blake2s256 = .init(.{}),
    options: Options,
    failed: bool = false,

    pub fn init(plan: *const Plan, input: *const pin.Borrow, options: Options) !Pull {
        try plan.checkInput(input);
        return .{
            .plan = plan,
            .cursor = try writer.Filtered.init(input, plan.keep, plan.unchanged_base, plan, Plan.choice, options.cancellation),
            .options = options,
        };
    }
    pub fn next(self: *Pull, buffer: []u8) !?[]const u8 {
        if (self.failed) return error.TransformIncomplete;
        if (self.accepted != self.count) return error.ChunkPending;
        if (buffer.len == 0) return error.InvalidChunkSize;
        errdefer self.failed = true;
        try self.cursor.rows.borrow.check();
        if (self.options.cancellation) |signal| try signal.check();
        if (self.count == self.plan.summary.output_bytes) return null;
        const chunk = try writer.copySpans(&self.cursor, &self.remaining, buffer);
        if (chunk.len == 0 or self.count + chunk.len > self.plan.summary.output_bytes) return error.TransformIncomplete;
        self.hash.update(chunk);
        self.count += chunk.len;
        return chunk;
    }
    pub fn accept(self: *Pull) !void {
        if (self.failed or self.accepted == self.count) return error.NoPendingChunk;
        errdefer self.failed = true;
        try self.cursor.rows.borrow.check();
        if (self.options.cancellation) |signal| try signal.check();
        self.accepted = self.count;
    }
    pub fn result(self: *const Pull) !Result {
        if (self.failed or self.accepted != self.plan.summary.output_bytes) return error.TransformIncomplete;
        var hash = self.hash;
        return .{ .input = self.plan.stamp, .policy = self.plan.policy, .emitted_bytes = self.accepted, .digest = hash.finalResult() };
    }
    pub fn cancel(self: *Pull) void {
        self.failed = true;
    }
};

const Role = enum {
    aggregate,
    nest,
    containment,
    voids,
    fills,
    projects,
    adheres,
    port,
    typing,
    properties,
    template,
    material,
    classification,
    document,
    library,
    approval,
    constraint,
    group,
    coordinate_op,
    connects_ports,
    connects_realizing,
    connects_elements,
    space_boundary,
    services_buildings,
    referenced_spatial,
    assigns_product,
    structural_member,
    structural_activity,
    structural_element,
    covers_elements,
    covers_spaces,
    flow_control,
    defines_by_object,
    positions,
    interferes,
    declares,
    styled,
    layer,
    colour,
    texture,
    aspect,
    material_rep,
    material_properties,
    profile_properties,
};
const RoleSpec = struct {
    name: []const u8,
    a: []const u8,
    a_alt: []const u8 = "",
    b: []const u8 = "",
    c: []const u8 = "",
    opt_a: []const u8 = "",
    opt_b: []const u8 = "",
    members: bool = false,
    induced: bool = false,
};
const roles = std.enums.EnumArray(Role, RoleSpec).init(.{
    .aggregate = .{ .name = "IFCRELAGGREGATES", .a = "RelatingObject", .b = "RelatedObjects", .members = true },
    .nest = .{ .name = "IFCRELNESTS", .a = "RelatingObject", .b = "RelatedObjects", .members = true },
    .containment = .{ .name = "IFCRELCONTAINEDINSPATIALSTRUCTURE", .a = "RelatingStructure", .b = "RelatedElements", .members = true },
    .voids = .{ .name = "IFCRELVOIDSELEMENT", .a = "RelatingBuildingElement", .b = "RelatedOpeningElement" },
    .fills = .{ .name = "IFCRELFILLSELEMENT", .a = "RelatingOpeningElement", .b = "RelatedBuildingElement" },
    .projects = .{ .name = "IFCRELPROJECTSELEMENT", .a = "RelatingElement", .b = "RelatedFeatureElement" },
    .adheres = .{ .name = "IFCRELADHERESTOELEMENT", .a = "RelatingElement", .b = "RelatedSurfaceFeatures", .members = true },
    .port = .{ .name = "IFCRELCONNECTSPORTTOELEMENT", .a = "RelatedElement", .b = "RelatingPort" },
    .typing = .{ .name = "IFCRELDEFINESBYTYPE", .a = "RelatingType", .b = "RelatedObjects", .members = true },
    .properties = .{ .name = "IFCRELDEFINESBYPROPERTIES", .a = "RelatingPropertyDefinition", .b = "RelatedObjects", .members = true },
    .template = .{ .name = "IFCRELDEFINESBYTEMPLATE", .a = "RelatingTemplate", .b = "RelatedPropertySets", .members = true },
    .material = .{ .name = "IFCRELASSOCIATESMATERIAL", .a = "RelatingMaterial", .b = "RelatedObjects", .members = true },
    .classification = .{ .name = "IFCRELASSOCIATESCLASSIFICATION", .a = "RelatingClassification", .b = "RelatedObjects", .members = true },
    .document = .{ .name = "IFCRELASSOCIATESDOCUMENT", .a = "RelatingDocument", .b = "RelatedObjects", .members = true },
    .library = .{ .name = "IFCRELASSOCIATESLIBRARY", .a = "RelatingLibrary", .b = "RelatedObjects", .members = true },
    .approval = .{ .name = "IFCRELASSOCIATESAPPROVAL", .a = "RelatingApproval", .b = "RelatedObjects", .members = true },
    .constraint = .{ .name = "IFCRELASSOCIATESCONSTRAINT", .a = "RelatingConstraint", .b = "RelatedObjects", .members = true },
    .group = .{ .name = "IFCRELASSIGNSTOGROUP", .a = "RelatingGroup", .b = "RelatedObjects", .members = true },
    .coordinate_op = .{ .name = "IFCCOORDINATEOPERATION", .a = "SourceCRS", .b = "TargetCRS" },
    .connects_ports = .{ .name = "IFCRELCONNECTSPORTS", .a = "RelatingPort", .b = "RelatedPort", .opt_a = "RealizingElement", .induced = true },
    .connects_realizing = .{ .name = "IFCRELCONNECTSWITHREALIZINGELEMENTS", .a = "RelatingElement", .b = "RelatedElement", .c = "RealizingElements", .induced = true },
    .connects_elements = .{ .name = "IFCRELCONNECTSELEMENTS", .a = "RelatingElement", .b = "RelatedElement", .induced = true },
    .space_boundary = .{ .name = "IFCRELSPACEBOUNDARY", .a = "RelatingSpace", .b = "RelatedBuildingElement", .opt_a = "ParentBoundary", .opt_b = "CorrespondingBoundary", .induced = true },
    .services_buildings = .{ .name = "IFCRELSERVICESBUILDINGS", .a = "RelatingSystem", .b = "RelatedBuildings", .members = true, .induced = true },
    .referenced_spatial = .{ .name = "IFCRELREFERENCEDINSPATIALSTRUCTURE", .a = "RelatingStructure", .b = "RelatedElements", .members = true, .induced = true },
    .assigns_product = .{ .name = "IFCRELASSIGNSTOPRODUCT", .a = "RelatingProduct", .b = "RelatedObjects", .members = true, .induced = true },
    .structural_member = .{ .name = "IFCRELCONNECTSSTRUCTURALMEMBER", .a = "RelatingStructuralMember", .b = "RelatedStructuralConnection", .induced = true },
    .structural_activity = .{ .name = "IFCRELCONNECTSSTRUCTURALACTIVITY", .a = "RelatingElement", .b = "RelatedStructuralActivity", .induced = true },
    .structural_element = .{ .name = "IFCRELCONNECTSSTRUCTURALELEMENT", .a = "RelatingElement", .b = "RelatedStructuralMember", .induced = true },
    .covers_elements = .{ .name = "IFCRELCOVERSBLDGELEMENTS", .a = "RelatingBuildingElement", .b = "RelatedCoverings", .members = true, .induced = true },
    .covers_spaces = .{ .name = "IFCRELCOVERSSPACES", .a = "RelatingSpace", .a_alt = "RelatedSpace", .b = "RelatedCoverings", .members = true, .induced = true },
    .flow_control = .{ .name = "IFCRELFLOWCONTROLELEMENTS", .a = "RelatingFlowElement", .b = "RelatedControlElements", .members = true, .induced = true },
    .defines_by_object = .{ .name = "IFCRELDEFINESBYOBJECT", .a = "RelatingObject", .b = "RelatedObjects", .members = true, .induced = true },
    .positions = .{ .name = "IFCRELPOSITIONS", .a = "RelatingPositioningElement", .b = "RelatedProducts", .members = true, .induced = true },
    .interferes = .{ .name = "IFCRELINTERFERESELEMENTS", .a = "RelatingElement", .b = "RelatedElement", .opt_a = "InterferenceSpace", .induced = true },
    .declares = .{ .name = "IFCRELDECLARES", .a = "RelatingContext", .b = "RelatedDefinitions", .members = true, .induced = true },
    .styled = .{ .name = "IFCSTYLEDITEM", .a = "Item" },
    .layer = .{ .name = "IFCPRESENTATIONLAYERASSIGNMENT", .a = "", .b = "AssignedItems", .members = true },
    .colour = .{ .name = "IFCINDEXEDCOLOURMAP", .a = "MappedTo" },
    .texture = .{ .name = "IFCTEXTURECOORDINATE", .a = "MappedTo" },
    .aspect = .{ .name = "IFCSHAPEASPECT", .a = "PartOfProductDefinitionShape", .b = "ShapeRepresentations", .members = true },
    .material_rep = .{ .name = "IFCMATERIALDEFINITIONREPRESENTATION", .a = "RepresentedMaterial" },
    .material_properties = .{ .name = "IFCMATERIALPROPERTIES", .a = "Material" },
    .profile_properties = .{ .name = "IFCPROFILEPROPERTIES", .a = "ProfileDefinition" },
});

const no_col = std.math.maxInt(u16);
const BoundRole = struct {
    kind: Role,
    a: u16 = no_col,
    b: u16 = no_col,
    c: u16 = no_col,
    opt_a: u16 = no_col,
    opt_b: u16 = no_col,

    fn col(value: u16) ?u16 {
        return if (value == no_col) null else value;
    }
};
const RepresentationOwner = enum { product_representation, map, aspect };
const BoundRepresentationOwner = struct { kind: RepresentationOwner, column: u16 };
const Rules = struct {
    table: [2048]?BoundRole = @splat(null),
    product: ?u16,
    spatial: ?u16,
    spatial_structure: ?u16,
    project: ?u16,
    root: ?u16,
    group: ?u16,
    port: ?u16,
    relationship: ?u16,
    placement: ?u16,
    context: ?u16,
    subcontext: ?u16,
    unit: ?u16,
    type_product: ?u16,
    type_object: ?u16,
    product_shape: ?u16,
    product_representation: ?u16,
    representation: ?u16,
    representation_item: ?u16,
    representation_map: ?u16,
    shape_aspect: ?u16,
    shape_model: ?u16,
    representation_owners: [2048]?BoundRepresentationOwner = @splat(null),
    material_properties: ?u16,
    profile_properties: ?u16,

    fn init(schema: Schema) Rules {
        var result: Rules = .{
            .product = schema.entityIndex("IFCPRODUCT"),
            .spatial = schema.entityIndex("IFCSPATIALELEMENT") orelse schema.entityIndex("IFCSPATIALSTRUCTUREELEMENT"),
            .spatial_structure = schema.entityIndex("IFCSPATIALSTRUCTUREELEMENT"),
            .project = schema.entityIndex("IFCPROJECT"),
            .root = schema.entityIndex("IFCROOT"),
            .group = schema.entityIndex("IFCGROUP"),
            .port = schema.entityIndex("IFCPORT"),
            .relationship = schema.entityIndex("IFCRELATIONSHIP"),
            .placement = schema.entityIndex("IFCOBJECTPLACEMENT"),
            .context = schema.entityIndex("IFCREPRESENTATIONCONTEXT"),
            .subcontext = schema.entityIndex("IFCGEOMETRICREPRESENTATIONSUBCONTEXT"),
            .unit = schema.entityIndex("IFCUNITASSIGNMENT"),
            .type_product = schema.entityIndex("IFCTYPEPRODUCT"),
            .type_object = schema.entityIndex("IFCTYPEOBJECT"),
            .product_shape = schema.entityIndex("IFCPRODUCTDEFINITIONSHAPE"),
            .product_representation = schema.entityIndex("IFCPRODUCTREPRESENTATION"),
            .representation = schema.entityIndex("IFCREPRESENTATION"),
            .representation_item = schema.entityIndex("IFCREPRESENTATIONITEM"),
            .representation_map = schema.entityIndex("IFCREPRESENTATIONMAP"),
            .shape_aspect = schema.entityIndex("IFCSHAPEASPECT"),
            .shape_model = schema.entityIndex("IFCSHAPEMODEL"),
            .material_properties = schema.entityIndex("IFCMATERIALPROPERTIES"),
            .profile_properties = schema.entityIndex("IFCPROFILEPROPERTIES"),
        };
        const owner_columns = .{
            .{ result.product_representation, "Representations", RepresentationOwner.product_representation },
            .{ result.representation_map, "MappedRepresentation", RepresentationOwner.map },
            .{ result.shape_aspect, "ShapeRepresentations", RepresentationOwner.aspect },
        };
        for (0..schema.entityCount()) |i| {
            const entity: u16 = @intCast(i);
            inline for (owner_columns) |owner| {
                if (owner[0]) |base| {
                    if (schema.isA(entity, base)) {
                        if (schema.attrIndex(entity, owner[1])) |col|
                            result.representation_owners[i] = .{ .kind = owner[2], .column = col };
                    }
                }
            }
            for (std.enums.values(Role)) |kind| {
                const rule = roles.get(kind);
                const base = schema.entityIndex(rule.name) orelse continue;
                if (schema.isA(entity, base)) {
                    const a_col = (if (rule.a.len != 0) schema.attrIndex(entity, rule.a) else null) orelse
                        (if (rule.a_alt.len != 0) schema.attrIndex(entity, rule.a_alt) else null);
                    result.table[i] = .{
                        .kind = kind,
                        .a = a_col orelse no_col,
                        .b = (if (rule.b.len != 0) schema.attrIndex(entity, rule.b) else null) orelse no_col,
                        .c = (if (rule.c.len != 0) schema.attrIndex(entity, rule.c) else null) orelse no_col,
                        .opt_a = (if (rule.opt_a.len != 0) schema.attrIndex(entity, rule.opt_a) else null) orelse no_col,
                        .opt_b = (if (rule.opt_b.len != 0) schema.attrIndex(entity, rule.opt_b) else null) orelse no_col,
                    };
                    break;
                }
            }
        }
        return result;
    }

    fn get(self: *const Rules, row: Row) ?BoundRole {
        return if (row.type_id < self.table.len) self.table[row.type_id] else null;
    }
};

/// A bounded-size allocation per queue page. Pop releases exhausted pages.
const Queue = struct {
    const Page = struct { next: ?*Page = null, count: usize = 0, slots: [1020]u32 = undefined };
    head: ?*Page = null,
    tail: ?*Page = null,
    pos: usize = 0,

    fn push(self: *Queue, a: Allocator, slot: u32) !void {
        if (self.tail == null or self.tail.?.count == self.tail.?.slots.len) {
            const page = try a.create(Page);
            page.* = .{};
            if (self.tail) |tail| tail.next = page else self.head = page;
            self.tail = page;
        }
        const tail = self.tail.?;
        tail.slots[tail.count] = slot;
        tail.count += 1;
    }
    fn pop(self: *Queue, a: Allocator) ?u32 {
        const head = self.head orelse return null;
        const slot = head.slots[self.pos];
        self.pos += 1;
        if (self.pos == head.count) {
            self.head = head.next;
            if (self.head == null) self.tail = null;
            self.pos = 0;
            a.destroy(head);
        }
        return slot;
    }
    fn deinit(self: *Queue, a: Allocator) void {
        while (self.head) |page| {
            self.head = page.next;
            a.destroy(page);
        }
        self.* = .{};
    }
};

const Inverse = struct {
    const Edge = struct { holder: u32, next: u32 };
    heads: []u32 = &.{},
    edges: std.ArrayList(Edge) = .empty,

    fn deinit(self: *Inverse, a: Allocator) void {
        a.free(self.heads);
        self.edges.deinit(a);
        self.* = .{};
    }
    fn add(self: *Inverse, a: Allocator, key: u32, holder: u32) !void {
        const index: u32 = std.math.cast(u32, self.edges.items.len) orelse return error.ResourceLimit;
        if (index == none) return error.ResourceLimit;
        try self.edges.append(a, .{ .holder = holder, .next = self.heads[key] });
        self.heads[key] = index;
    }
};

fn scanRow(work: *Work, rows: *pin.Rows, quota: usize) !?Row {
    const before = rows.scanned;
    const limit = if (quota == std.math.maxInt(usize)) null else before +| @max(1, (quota - work.spent) / 16);
    const row = try rows.nextWithin(limit);
    try work.poll(@as(usize, @intCast(rows.scanned - before)) *| 16);
    return row;
}

const ExtractWork = struct {
    request: Request.Extract,
    rows: pin.Rows,
    branches: Queue = .{},
    induced: std.ArrayList(u32) = .empty,
    induced_index: usize = 0,
    induced_done: bool = false,
    selected: usize = 0,
    phase: enum { products, spatial, index, branches, closure, induced, trim, omissions } = .products,

    fn init(work: *Work, request: Request.Extract) !ExtractWork {
        work.branch = try Mask.initEmpty(work.a, work.view.slotBound());
        return .{ .request = request, .rows = work.view.rows() };
    }

    fn deinit(self: *ExtractWork, a: Allocator) void {
        self.branches.deinit(a);
        self.induced.deinit(a);
    }

    fn finishClosure(self: *ExtractWork, work: *Work) void {
        work.inverse.deinit(work.a);
        work.branch.deinit(work.a);
        work.branch = .{};
        work.ifc2x3_groups.deinit(work.a);
        work.ifc2x3_groups = .empty;
        self.induced.deinit(work.a);
        self.induced = .empty;
        self.rows = work.view.rows();
        self.phase = .trim;
    }

    fn advance(self: *ExtractWork, work: *Work, quota: usize) !bool {
        while (work.spent < quota) switch (self.phase) {
            .products, .spatial => {
                const spatial = self.phase == .spatial;
                const selection = if (spatial) self.request.spatial_branches else self.request.products;
                if (self.selected < selection.len) {
                    const id = selection[self.selected];
                    self.selected += 1;
                    try work.poll(16);
                    const row = work.lookup(id);
                    const valid = if (row) |found|
                        if (spatial) work.is(found, work.rules.spatial) else (work.is(found, work.rules.product) or work.is(found, work.rules.group))
                    else
                        false;
                    if (!valid) {
                        work.plan.summary.ignored_ids += 1;
                        continue;
                    }
                    const chosen = row.?;
                    try work.include(chosen, null);
                    if ((spatial or work.is(chosen, work.rules.group)) and !work.branch.isSet(chosen.slot)) {
                        work.branch.set(chosen.slot);
                        try self.branches.push(work.a, chosen.slot);
                    }
                } else if (!spatial) {
                    self.selected = 0;
                    self.phase = .spatial;
                } else {
                    if (work.queue.head == null) return work.fail(.{ .kind = .invalid_selection, .entity = 0 });
                    work.inverse.heads = try work.a.alloc(u32, work.view.slotBound());
                    @memset(work.inverse.heads, none);
                    self.phase = .index;
                }
            },
            .index => {
                if (try scanRow(work, &self.rows, quota)) |row| try work.indexExtract(row, &self.induced) else self.phase = .branches;
            },
            .branches => {
                if (self.branches.pop(work.a)) |slot| {
                    try work.poll(16);
                    try work.expandBranch(slot, &self.branches);
                } else self.phase = .closure;
            },
            .closure => {
                if (work.queue.pop(work.a)) |slot| {
                    try work.poll(16);
                    try work.expandClosure(slot);
                } else if (try work.expandRequiredGroups()) {
                    // Required IFC2X3 group assignment was queued; continue closure.
                } else if (!self.induced_done) {
                    self.induced_done = true;
                    self.induced_index = 0;
                    self.phase = .induced;
                } else {
                    self.finishClosure(work);
                }
            },
            .induced => {
                if (self.induced_index < self.induced.items.len) {
                    const slot = self.induced.items[self.induced_index];
                    self.induced_index += 1;
                    try work.poll(16);
                    if (work.plan.keep.isSet(slot)) continue;
                    const row = work.view.rowAt(slot).?;
                    const role = work.rules.get(row).?;
                    if (try work.shouldKeepInduced(row, role)) try work.include(row, null);
                } else if (work.queue.head != null) {
                    self.phase = .closure;
                } else {
                    self.finishClosure(work);
                }
            },
            .trim => {
                const row = (try scanRow(work, &self.rows, quota)) orelse {
                    self.rows = work.view.rows();
                    self.phase = .omissions;
                    continue;
                };
                if (!work.plan.keep.isSet(row.slot)) continue;
                const role = work.rules.get(row) orelse continue;
                if (Work.trimColumn(role)) |col| try work.trim(row, col, work.plan.keep);
                if (work.plan.keep.isSet(row.slot)) try work.trimOptionalRefs(row, role);
            },
            .omissions => {
                const row = (try scanRow(work, &self.rows, quota)) orelse return true;
                if (work.plan.keep.isSet(row.slot)) continue;
                if (!work.is(row, work.rules.relationship)) continue;
                try work.recordOmission(row);
            },
        };
        return false;
    }
};

const StripWork = struct {
    request: Request.Strip,
    rows: pin.Rows,
    candidates: Mask = .{},
    forced: Mask = .{},
    conditional_mask: Mask = .{},
    conditional: std.ArrayList(u32) = .empty,
    pending: std.ArrayList(u32) = .empty,
    index: usize = 0,
    waiting: usize = 0,
    changed: bool = false,
    has_candidates: bool = false,
    phase: enum { dense, seed, collect, pending, roots, keep, revive, finalize } = .dense,

    fn init(work: *Work, request: Request.Strip) !StripWork {
        if (request.reserved != 0 or (!request.geometry and !request.properties)) return error.InvalidArgument;
        var state: StripWork = .{ .request = request, .rows = work.view.rows() };
        errdefer state.deinit(work.a);
        state.candidates = try Mask.initEmpty(work.a, work.view.slotBound());
        state.forced = try Mask.initEmpty(work.a, work.view.slotBound());
        state.conditional_mask = try Mask.initEmpty(work.a, work.view.slotBound());
        work.prepareDenseIDs();
        return state;
    }

    fn deinit(self: *StripWork, a: Allocator) void {
        self.candidates.deinit(a);
        self.forced.deinit(a);
        self.conditional_mask.deinit(a);
        self.conditional.deinit(a);
        self.pending.deinit(a);
    }

    fn advance(self: *StripWork, work: *Work, quota: usize) !bool {
        const schema = work.view.schema();
        while (work.spent < quota) switch (self.phase) {
            .dense => {
                const file = work.view.reader().file;
                if (work.dense_ids.len == 0 or self.index == file.count()) {
                    self.index = 0;
                    self.phase = .seed;
                    continue;
                }
                const count = @min(file.count(), self.index +| @max(1, (quota - work.spent) / 16));
                for (self.index..count) |slot| {
                    try work.poll(16);
                    work.dense_ids[@intCast(file.express_ids.at(slot) - work.first_id)] = @intCast(slot);
                }
                self.index = count;
            },
            .seed => {
                const row = (try scanRow(work, &self.rows, quota)) orelse {
                    self.phase = .collect;
                    continue;
                };
                if (work.rules.get(row)) |role| {
                    if (self.request.properties and role.kind == .properties) {
                        _ = try work.seed(row, BoundRole.col(role.a).?, &self.candidates);
                        self.candidates.set(row.slot);
                        self.forced.set(row.slot);
                        continue;
                    }
                    if (Work.conditionalColumn(role, self.request) != null) try self.pending.append(work.a, row.slot);
                }
                if (self.request.geometry and work.is(row, work.rules.product))
                    try work.detach(row, schema.attrIndex(row.type_id, "Representation"), &self.candidates);
                if (self.request.geometry and work.is(row, work.rules.type_product))
                    try work.detach(row, schema.attrIndex(row.type_id, "RepresentationMaps"), &self.candidates);
                if (self.request.properties and work.is(row, work.rules.type_object))
                    try work.detach(row, schema.attrIndex(row.type_id, "HasPropertySets"), &self.candidates);
            },
            .collect => {
                if (work.queue.pop(work.a)) |slot| {
                    try work.poll(16);
                    try work.collectOne(slot, &self.candidates, self.request.geometry);
                } else if (self.changed) {
                    self.index = 0;
                    self.waiting = 0;
                    self.changed = false;
                    self.phase = .pending;
                } else {
                    self.has_candidates = self.candidates.count() != 0;
                    self.rows = work.view.rows();
                    self.phase = .roots;
                }
                if (self.phase == .collect) self.changed = true;
            },
            .pending => {
                if (self.index == self.pending.items.len) {
                    self.pending.shrinkRetainingCapacity(self.waiting);
                    self.index = 0;
                    self.phase = .collect;
                    continue;
                }
                try work.poll(16);
                const slot = self.pending.items[self.index];
                self.index += 1;
                const row = work.view.rowAt(slot).?;
                const role = work.rules.get(row).?;
                if (!try self.touches(work, row, role, self.candidates)) {
                    self.pending.items[self.waiting] = slot;
                    self.waiting += 1;
                    continue;
                }
                try self.conditional.append(work.a, slot);
                self.conditional_mask.set(slot);
                try work.candidate(row, &self.candidates, true);
                if (role.kind == .template) _ = try work.seed(row, BoundRole.col(role.a).?, &self.candidates);
            },
            .roots => {
                const row = (try scanRow(work, &self.rows, quota)) orelse {
                    if (!self.has_candidates) return true;
                    self.changed = true;
                    self.phase = .keep;
                    continue;
                };
                if (self.candidates.isSet(row.slot)) continue;
                work.plan.keep.set(row.slot);
                if (self.has_candidates) try work.keepEdges(row, self.candidates, self.forced, null);
            },
            .keep => {
                if (work.queue.pop(work.a)) |slot| {
                    const row = work.view.rowAt(slot).?;
                    const skip = if (self.conditional_mask.isSet(slot)) Work.conditionalColumn(work.rules.get(row).?, self.request) else null;
                    try work.keepEdges(row, self.candidates, self.forced, skip);
                } else {
                    self.index = 0;
                    self.phase = if (self.changed) .revive else .finalize;
                    self.changed = false;
                }
            },
            .revive => {
                if (self.index == self.conditional.items.len) {
                    self.phase = .keep;
                    continue;
                }
                try work.poll(16);
                const slot = self.conditional.items[self.index];
                self.index += 1;
                if (work.plan.keep.isSet(slot)) continue;
                const row = work.view.rowAt(slot).?;
                const role = work.rules.get(row).?;
                if (!try self.touches(work, row, role, work.plan.keep)) continue;
                if (role.kind == .aspect and schema == .ifc2x3) return work.requiredShape(row, role);
                try work.include(row, null);
                self.changed = true;
            },
            .finalize => {
                if (self.index == self.conditional.items.len) {
                    work.affected = self.candidates;
                    self.candidates = .{};
                    return true;
                }
                try work.poll(16);
                const slot = self.conditional.items[self.index];
                self.index += 1;
                if (work.plan.keep.isSet(slot)) try work.finishConditional(slot);
            },
        };
        return false;
    }

    fn touches(self: *const StripWork, work: *Work, row: Row, role: BoundRole, mask: Mask) !bool {
        const col = Work.conditionalColumn(role, self.request).?;
        return try work.touches(row, col, mask, true) or
            (role.kind == .aspect and work.ref(row, col) == null and try work.touches(row, BoundRole.col(role.b).?, mask, true));
    }
};

const GraphWork = struct {
    rows: pin.Rows,
    bound: InverseRules,
    check_usage: bool,
    graph: Graph = .{},
    reachable: Mask = .{},
    checked: Mask = .{},
    visiting: Mask = .{},
    stack: std.ArrayList(Graph.Visit) = .empty,
    verifying: bool = false,

    fn init(work: *Work) GraphWork {
        const policy = work.plan.policy;
        return .{
            .rows = work.view.rows(),
            .bound = InverseRules.init(work.view.schema()),
            .check_usage = policy == .strip and policy.strip.geometry and work.affected.capacity() != 0,
        };
    }

    fn deinit(self: *GraphWork, a: Allocator) void {
        self.graph.deinit(a);
        self.reachable.deinit(a);
        self.checked.deinit(a);
        self.visiting.deinit(a);
        self.stack.deinit(a);
    }

    fn advance(self: *GraphWork, work: *Work, quota: usize) !bool {
        while (work.spent < quota) {
            if (try scanRow(work, &self.rows, quota)) |row| {
                if (self.verifying) try work.verifyGraph(row, self) else try work.inspectGraph(row, &self.graph, &self.bound, self.check_usage);
            } else if (self.verifying) {
                return true;
            } else {
                if (self.graph.projects == 0 and (work.plan.policy == .extract or self.graph.parents.count() != 0))
                    return work.fail(.{ .kind = .spatial_unreachable, .entity = 0, .role = "IfcProject", .min = 1, .max = 1 });
                const slots = work.view.slotBound();
                self.reachable = try Mask.initEmpty(work.a, slots);
                self.checked = try Mask.initEmpty(work.a, slots);
                self.visiting = try Mask.initEmpty(work.a, slots);
                self.rows = work.view.rows();
                self.verifying = true;
            }
        }
        return false;
    }
};

const Work = struct {
    a: Allocator,
    view: *const pin.Borrow,
    plan: *Plan,
    rules: Rules,
    options: Options,
    queue: Queue = .{},
    inverse: Inverse = .{},
    branch: Mask = .{},
    ifc2x3_groups: std.ArrayList(u32) = .empty,
    affected: Mask = .{},
    work: usize = 0,
    spent: usize = 0,
    dense_ids: []u32 = &.{},
    first_id: u64 = 0,
    shape_holders: std.AutoHashMapUnmanaged(u32, u64) = .empty,

    fn prepareDenseIDs(self: *Work) void {
        const input = self.view.reader();
        const file = input.file;
        if (file.count() < 32768) return;
        self.first_id = file.express_ids.at(if (input.id_order) |order| order[0] else 0);
        const span = file.max_express_id - self.first_id;
        if (span >= @as(u64, file.count()) * 3 / 2 or span >= (44 << 20) / @sizeOf(u32)) return;
        self.dense_ids = self.a.alloc(u32, @intCast(span + 1)) catch return;
        @memset(self.dense_ids, none);
    }

    fn lookup(self: *const Work, id: u64) ?Row {
        if (id >= self.first_id and id - self.first_id < self.dense_ids.len) {
            const slot = self.dense_ids[@intCast(id - self.first_id)];
            return if (slot == none) null else self.view.rowAt(slot);
        }
        return self.view.byId(id);
    }

    fn deinit(self: *Work) void {
        self.a.free(self.dense_ids);
        self.shape_holders.deinit(self.a);
        self.affected.deinit(self.a);
        self.queue.deinit(self.a);
        self.inverse.deinit(self.a);
        self.branch.deinit(self.a);
        self.ifc2x3_groups.deinit(self.a);
    }
    fn pollNow(self: *Work) !void {
        try self.view.check();
        if (self.options.cancellation) |signal| try signal.check();
    }
    fn poll(self: *Work, amount: usize) !void {
        self.spent +|= amount;
        self.work +|= amount;
        if (self.work < 32768) return;
        self.work = 0;
        try self.pollNow();
    }
    fn fail(self: *Work, detail: Conflict) error{TransformConflict} {
        self.plan.conflict = detail;
        return error.TransformConflict;
    }
    fn is(self: *const Work, row: Row, query: ?u16) bool {
        return row.type_id != edit.unknown_type and self.view.schema().isA(row.type_id, query orelse return false);
    }
    fn attr(self: *const Work, row: Row, col: ?u16) []const u8 {
        return self.view.attribute(row, col orelse return "") orelse "";
    }
    fn ref(self: *const Work, row: Row, col: ?u16) ?u64 {
        const value = lazy.scan(self.attr(row, col)) orelse return null;
        return if (value.kind == .ref) value.ref else null;
    }
    fn roleName(self: *const Work, row: Row, index: u16) []const u8 {
        return self.view.schema().attributeNameAt(row.type_id, index) orelse "";
    }
    fn node(self: *const Work, row: Row, col: u16) Node {
        const schema = self.view.schema();
        return schema.validationTable().node(schema.validationTypeAt(row.type_id, col));
    }
    fn record(self: *const Work, row: Row) []const u8 {
        return self.plan.patches.get(row.slot) orelse self.view.record(row);
    }
    fn include(self: *Work, row: Row, expansion: ?Expansion) !void {
        if (self.plan.keep.isSet(row.slot)) return;
        if (self.plan.policy == .extract and self.view.schema() == .ifc2x3 and self.is(row, self.rules.group))
            try self.ifc2x3_groups.append(self.a, row.slot);
        self.plan.keep.set(row.slot);
        try self.queue.push(self.a, row.slot);
        if (expansion) |entry| if (self.is(row, self.rules.product)) {
            self.plan.summary.expanded_products += 1;
            try self.plan.expansions.append(self.a, entry);
        };
    }

    fn indexExtract(self: *Work, row: Row, induced: *std.ArrayList(u32)) !void {
        if (self.is(row, self.rules.project)) try self.include(row, null);
        const role = self.rules.get(row) orelse return;
        if (roles.get(role.kind).induced) {
            try induced.append(self.a, row.slot);
            return;
        }
        for ([_]?u16{
            switch (role.kind) {
                .aggregate, .nest, .containment, .group, .coordinate_op, .voids, .projects, .adheres, .port, .styled, .colour, .texture, .aspect, .material_rep, .material_properties, .profile_properties => BoundRole.col(role.a),
                else => null,
            },
            if (role.kind == .coordinate_op) null else BoundRole.col(role.b),
        }) |col| {
            var refs = Scanner.initFragment(self.attr(row, col));
            while (refs.next()) |id| {
                try self.poll(16);
                if (self.lookup(id)) |endpoint| try self.inverse.add(self.a, endpoint.slot, row.slot);
            }
        }
    }

    fn expandRequiredGroups(self: *Work) !bool {
        if (self.view.schema() != .ifc2x3 or self.ifc2x3_groups.items.len == 0) return false;
        var i: usize = 0;
        while (i < self.ifc2x3_groups.items.len) : (i += 1) {
            try self.poll(16);
            const slot = self.ifc2x3_groups.items[i];
            if (self.branch.isSet(slot)) continue;
            const group = self.view.rowAt(slot).?;
            var has_kept_rel = false;
            var index = self.inverse.heads[slot];
            while (index != none) {
                const link = self.inverse.edges.items[index];
                index = link.next;
                const holder = self.view.rowAt(link.holder).?;
                const role = self.rules.get(holder).?;
                if (role.kind == .group and self.ref(holder, BoundRole.col(role.a)) == group.id and self.plan.keep.isSet(holder.slot)) {
                    has_kept_rel = true;
                    break;
                }
            }
            if (has_kept_rel) continue;
            self.branch.set(slot);
            var added = false;
            index = self.inverse.heads[slot];
            while (index != none) {
                try self.poll(16);
                const link = self.inverse.edges.items[index];
                index = link.next;
                const holder = self.view.rowAt(link.holder).?;
                const role = self.rules.get(holder).?;
                if (role.kind != .group or self.ref(holder, BoundRole.col(role.a)) != group.id) continue;
                try self.include(holder, null);
                added = true;
                const b_col = BoundRole.col(role.b) orelse continue;
                var refs = Scanner.initFragment(self.attr(holder, b_col));
                while (refs.next()) |id| {
                    try self.poll(16);
                    const child = self.lookup(id) orelse return self.fail(.{ .kind = .missing_reference, .entity = id, .holder = holder.id, .role = self.roleName(holder, b_col) });
                    try self.include(child, .{ .entity = child.id, .holder = holder.id, .reason = .required_owner });
                }
            }
            if (added) return true;
        }
        return false;
    }

    fn expandBranch(self: *Work, slot: u32, branches: *Queue) !void {
        const parent = self.view.rowAt(slot).?;
        const is_group = self.is(parent, self.rules.group);
        var index = self.inverse.heads[slot];
        while (index != none) {
            try self.poll(16);
            const link = self.inverse.edges.items[index];
            index = link.next;
            const holder = self.view.rowAt(link.holder).?;
            const role = self.rules.get(holder).?;
            if (is_group) {
                if (role.kind != .group) continue;
            } else {
                if (role.kind != .aggregate and role.kind != .nest and role.kind != .containment) continue;
            }
            if (self.ref(holder, BoundRole.col(role.a)) != parent.id) continue;
            if (is_group) try self.include(holder, null);
            const b_col = BoundRole.col(role.b) orelse continue;
            var refs = Scanner.initFragment(self.attr(holder, b_col));
            while (refs.next()) |id| {
                try self.poll(16);
                const child = self.lookup(id) orelse return self.fail(.{ .kind = .missing_reference, .entity = id, .holder = holder.id, .role = self.roleName(holder, b_col) });
                try self.include(child, .{ .entity = child.id, .holder = holder.id, .reason = .descendants });
                if ((!is_group or self.is(child, self.rules.group)) and !self.branch.isSet(child.slot)) {
                    self.branch.set(child.slot);
                    try branches.push(self.a, child.slot);
                }
            }
        }
    }

    fn expandClosure(self: *Work, slot: u32) !void {
        const row = self.view.rowAt(slot).?;
        try self.followForward(row);
        var index = self.inverse.heads[slot];
        while (index != none) {
            const link = self.inverse.edges.items[index];
            index = link.next;
            try self.poll(16);
            const holder = self.view.rowAt(link.holder).?;
            const role = self.rules.get(holder).?;
            switch (role.kind) {
                .aggregate, .containment, .group => if (self.ref(holder, BoundRole.col(role.a)) == row.id) continue,
                .nest => if (self.ref(holder, BoundRole.col(role.a)) == row.id) {
                    if (BoundRole.col(role.b)) |b_col| {
                        var has_port = false;
                        var refs = Scanner.initFragment(self.attr(holder, b_col));
                        while (refs.next()) |id| {
                            try self.poll(16);
                            const child = self.lookup(id) orelse return self.fail(.{ .kind = .missing_reference, .entity = id, .holder = holder.id, .role = self.roleName(holder, b_col) });
                            if (self.is(child, self.rules.port)) {
                                try self.include(child, .{ .entity = child.id, .holder = holder.id, .reason = .required_owner });
                                has_port = true;
                            }
                        }
                        if (has_port) try self.include(holder, null);
                    }
                    continue;
                },
                else => {},
            }
            try self.include(holder, null);
        }
    }

    fn hasKeptRef(self: *Work, row: Row, col: ?u16) !?u64 {
        var refs = Scanner.initFragment(self.attr(row, col));
        while (refs.next()) |id| {
            try self.poll(16);
            if (self.lookup(id)) |target| if (self.plan.keep.isSet(target.slot)) return id;
        }
        return null;
    }

    fn shouldKeepInduced(self: *Work, row: Row, role: BoundRole) !bool {
        const a_col = BoundRole.col(role.a) orelse return false;
        const a_id = self.ref(row, a_col) orelse return false;
        const a_row = self.lookup(a_id) orelse return false;
        if (!self.plan.keep.isSet(a_row.slot)) return false;

        if (BoundRole.col(role.b)) |b_col| {
            if (roles.get(role.kind).members) {
                if ((try self.hasKeptRef(row, b_col)) == null) return false;
            } else {
                const raw = self.attr(row, b_col);
                const val = lazy.scan(raw) orelse return false;
                if (val.kind == .omitted and self.view.schema().attributeOptionalAt(row.type_id, b_col)) {
                    // Optional secondary endpoint (e.g. IFC2X3 virtual IfcRelSpaceBoundary).
                } else {
                    if (val.kind != .ref) return false;
                    const b_row = self.lookup(val.ref) orelse return false;
                    if (!self.plan.keep.isSet(b_row.slot)) return false;
                }
            }
        }
        if (BoundRole.col(role.c)) |c_col| {
            if ((try self.hasKeptRef(row, c_col)) == null) return false;
        }
        return true;
    }

    fn trimColumn(role: BoundRole) ?u16 {
        if (BoundRole.col(role.c)) |col| return col;
        return if (roles.get(role.kind).members and role.kind != .adheres and role.kind != .aspect) BoundRole.col(role.b) else null;
    }

    fn trimOptionalRefs(self: *Work, row: Row, role: BoundRole) !void {
        for ([_]?u16{ BoundRole.col(role.opt_a), BoundRole.col(role.opt_b) }) |maybe_col| {
            const col = maybe_col orelse continue;
            const id = self.ref(row, col) orelse continue;
            if (self.lookup(id)) |target| {
                if (!self.plan.keep.isSet(target.slot)) try self.splice(row, col, "$");
            }
        }
    }

    fn recordOmission(self: *Work, row: Row) !void {
        const role = self.rules.get(row);
        if (role == null) {
            // Skip IfcRoot attributes (0..3: GlobalId, OwnerHistory, Name, Description)
            // so shared OwnerHistory never flags unrelated dropped relationships.
            var attrs = self.view.attributes(row);
            var col: u16 = 0;
            while (attrs.next()) |raw| : (col += 1) {
                if (col < 4) continue;
                var scan = Scanner.initFragment(raw);
                while (scan.next()) |id| {
                    try self.poll(16);
                    if (self.lookup(id)) |target| if (self.plan.keep.isSet(target.slot)) {
                        self.plan.summary.omitted_relationships += 1;
                        try self.plan.omissions.append(self.a, .{
                            .entity = row.id,
                            .kept_entity = id,
                            .type_name = self.view.schema().entityName(row.type_id),
                            .reason = .unsupported_relationship,
                        });
                        return;
                    };
                }
            }
            return;
        }
        const bound = role.?;
        for ([_]?u16{
            BoundRole.col(bound.a),
            BoundRole.col(bound.b),
            BoundRole.col(bound.c),
            BoundRole.col(bound.opt_a),
            BoundRole.col(bound.opt_b),
        }) |maybe_col| {
            const col = maybe_col orelse continue;
            if (try self.hasKeptRef(row, col)) |id| {
                self.plan.summary.omitted_relationships += 1;
                try self.plan.omissions.append(self.a, .{
                    .entity = row.id,
                    .kept_entity = id,
                    .type_name = self.view.schema().entityName(row.type_id),
                    .reason = .excluded_endpoint,
                });
                return;
            }
        }
    }

    fn followForward(self: *Work, row: Row) !void {
        const role = self.rules.get(row);
        const bytes = self.view.record(row);
        try self.poll(bytes.len +| 16);
        if (role == null) {
            var scan = Scanner.init(bytes);
            while (scan.next()) |id| try self.follow(row, id, null);
            return;
        }
        const bound = role.?;
        const trim_col = trimColumn(bound);
        const opt_a = BoundRole.col(bound.opt_a);
        const opt_b = BoundRole.col(bound.opt_b);
        var attrs = self.view.attributes(row);
        var col: u16 = 0;
        while (attrs.next()) |raw| : (col += 1) {
            if (trim_col == col or opt_a == col or opt_b == col) continue;
            var scan = Scanner.initFragment(raw);
            while (scan.next()) |id| try self.follow(row, id, role);
        }
    }
    fn follow(self: *Work, holder: Row, id: u64, role: ?BoundRole) !void {
        try self.poll(16);
        const target = self.lookup(id) orelse return self.fail(.{ .kind = .missing_reference, .entity = id, .holder = holder.id });
        if (self.plan.keep.isSet(target.slot)) return;
        if (!self.is(target, self.rules.product)) return self.include(target, null);
        const reason: Expansion = .{
            .entity = id,
            .holder = holder.id,
            .reason = if (role) |edge| switch (edge.kind) {
                .containment => .spatial_ancestry,
                .aggregate, .nest => .aggregate_parent,
                .fills => .fill_opening,
                .voids => if (self.ref(holder, BoundRole.col(edge.a)) == id) .opening_host else .host_opening,
                .projects, .adheres, .port => .required_owner,
                else => return self.fail(.{ .kind = .unsupported_edge, .entity = id, .holder = holder.id }),
            } else .required_owner,
        };
        if (self.is(target, self.rules.product) and role == null)
            return self.fail(.{ .kind = .unsupported_edge, .entity = id, .holder = holder.id });
        try self.include(target, if (self.is(target, self.rules.product)) reason else null);
    }

    fn splice(self: *Work, row: Row, col: u16, replacement: []const u8) !void {
        const bytes = self.record(row);
        const raw = edit.EditOverlay.attr(bytes, col) orelse return self.fail(.{ .kind = .unsupported_edge, .entity = row.id, .role = self.roleName(row, col) });
        const start = @intFromPtr(raw.ptr) - @intFromPtr(bytes.ptr);
        const next = try std.mem.concat(self.a, u8, &.{ bytes[0..start], replacement, bytes[start + raw.len ..] });
        errdefer self.a.free(next);
        const previous = try self.plan.patches.fetchPut(self.a, row.slot, next);
        if (previous) |patch| self.a.free(patch.value);
    }

    fn trim(self: *Work, row: Row, col: u16, keep: Mask) !void {
        const raw = self.attr(row, col);
        const list = lazy.scan(raw) orelse return self.invalid(row, col, null);
        if (list.kind != .list) return self.invalid(row, col, null);
        var scan = Scanner.initFragment(raw);
        var removed = false;
        var count: usize = 0;
        while (scan.next()) |id| {
            try self.poll(16);
            const endpoint = self.lookup(id) orelse return self.fail(.{ .kind = .missing_reference, .entity = id, .holder = row.id, .role = self.roleName(row, col) });
            if (keep.isSet(endpoint.slot)) count += 1 else removed = true;
        }
        if (!removed) return;
        const node_info = self.node(row, col);
        if (count == 0) {
            self.plan.keep.unset(row.slot);
            return;
        }
        if (!safe.withinAggregateBounds(node_info, count)) return self.bounds(row, col, node_info);
        var out: std.Io.Writer.Allocating = .init(self.a);
        defer out.deinit();
        try out.writer.writeByte('(');
        var refs = list.refs() catch return self.invalid(row, col, null);
        var written: usize = 0;
        while (refs.next() catch return self.invalid(row, col, null)) |id| {
            try self.poll(16);
            if (!keep.isSet(self.lookup(id).?.slot)) continue;
            if (written != 0) try out.writer.writeByte(',');
            try out.writer.print("#{d}", .{id});
            written += 1;
        }
        try out.writer.writeByte(')');
        try self.splice(row, col, out.written());
    }

    fn invalid(self: *Work, row: Row, col: u16, target: ?u64) error{TransformConflict} {
        return self.fail(.{ .kind = .invalid_endpoint, .entity = target orelse row.id, .holder = row.id, .role = self.roleName(row, col) });
    }
    fn bounds(self: *Work, row: Row, col: u16, desc: Node) error{TransformConflict} {
        return self.fail(.{
            .kind = .list_cardinality,
            .entity = row.id,
            .role = self.roleName(row, col),
            .min = @intCast(@max(0, desc.lower)),
            .max = if (desc.upper < 0) null else @intCast(desc.upper),
        });
    }

    fn finishConditional(self: *Work, slot: u32) !void {
        const schema = self.view.schema();
        const row = self.view.rowAt(slot).?;
        const role = self.rules.get(row).?;
        switch (role.kind) {
            .layer, .template => {
                const col = BoundRole.col(role.b).?;
                if (!try self.touches(row, col, self.plan.keep, true))
                    return self.requiredHolder(row, col);
                try self.trim(row, col, self.plan.keep);
            },
            .aspect => {
                if (schema == .ifc2x3)
                    return self.requiredShape(row, role);
                const col = BoundRole.col(role.a).?;
                if (self.ref(row, col)) |id| if (self.lookup(id)) |parent| {
                    if (!self.plan.keep.isSet(parent.slot)) try self.splice(row, col, "$");
                };
            },
            .styled, .colour, .texture => {
                const col = BoundRole.col(role.a).?;
                if (!try self.touches(row, col, self.plan.keep, true))
                    return self.requiredHolder(row, col);
            },
            else => unreachable,
        }
    }

    fn conditionalColumn(role: BoundRole, request: Request.Strip) ?u16 {
        return switch (role.kind) {
            .layer => if (request.geometry) BoundRole.col(role.b) else null,
            .aspect, .styled, .colour, .texture => if (request.geometry) BoundRole.col(role.a) else null,
            .template => if (request.properties) BoundRole.col(role.b) else null,
            else => null,
        };
    }

    fn detach(self: *Work, row: Row, column: ?u16, candidates: *Mask) !void {
        const col = column orelse return;
        if (!try self.seed(row, col, candidates)) return;
        if (!self.view.schema().attributeOptionalAt(row.type_id, col))
            return self.requiredHolder(row, col);
        try self.splice(row, col, "$");
    }

    fn seed(self: *Work, row: Row, col: u16, candidates: *Mask) !bool {
        var refs = Scanner.initFragment(self.attr(row, col));
        var visited = false;
        while (refs.next()) |id| {
            try self.poll(16);
            const target = self.lookup(id) orelse return self.fail(.{ .kind = .missing_reference, .entity = id, .holder = row.id, .role = self.roleName(row, col) });
            try self.candidate(target, candidates, true);
            visited = true;
        }
        return visited;
    }

    fn candidate(self: *Work, row: Row, candidates: *Mask, explicit: bool) !void {
        if (candidates.isSet(row.slot)) return;
        if (!explicit and (self.is(row, self.rules.root) or self.is(row, self.rules.placement) or
            self.is(row, self.rules.context) or self.is(row, self.rules.unit) or
            self.is(row, self.rules.material_properties) or self.is(row, self.rules.profile_properties))) return;
        candidates.set(row.slot);
        try self.queue.push(self.a, row.slot);
    }

    fn collectOne(self: *Work, slot: u32, candidates: *Mask, geometry: bool) !void {
        const row = self.view.rowAt(slot).?;
        // A layer/template list is a set of independent consumers, never
        // an ownership edge from one member to all its siblings.
        const role = self.rules.get(row);
        if (role != null and role.?.kind == .template) return;
        const bytes = self.view.record(row);
        try self.poll(bytes.len +| 16);
        if (role != null and role.?.kind == .layer) {
            var attrs = self.view.attributes(row);
            var col: u32 = 0;
            while (attrs.next()) |raw| : (col += 1) {
                if (col == BoundRole.col(role.?.b).?) continue;
                var refs = Scanner.initFragment(raw);
                while (refs.next()) |id| try self.collectEdge(id, candidates, geometry);
            }
        } else {
            var refs = Scanner.init(bytes);
            while (refs.next()) |id| try self.collectEdge(id, candidates, geometry);
        }
    }

    fn collectEdge(self: *Work, id: u64, candidates: *Mask, geometry: bool) !void {
        try self.poll(16);
        const row = self.lookup(id) orelse return;
        if (!geometry and (self.is(row, self.rules.representation) or self.is(row, self.rules.representation_item) or
            self.is(row, self.rules.representation_map) or self.is(row, self.rules.product_representation) or
            self.is(row, self.rules.shape_aspect))) return;
        try self.candidate(row, candidates, false);
    }

    fn touches(self: *Work, row: Row, col: u16, mask: Mask, value: bool) !bool {
        var refs = Scanner.initFragment(self.attr(row, col));
        while (refs.next()) |id| {
            try self.poll(16);
            if (self.lookup(id)) |target| if (mask.isSet(target.slot) == value) return true;
        }
        return false;
    }

    fn keepEdges(self: *Work, row: Row, candidates: Mask, forced: Mask, skip: ?u16) !void {
        const bytes = self.record(row);
        try self.poll(bytes.len +| 16);
        if (skip) |ignore| {
            var attrs = AttrIterator.init(bytes);
            var col: u16 = 0;
            while (attrs.next()) |raw| : (col += 1) {
                if (ignore == col) continue;
                var refs = Scanner.initFragment(raw);
                while (refs.next()) |id| try self.keepEdge(row, id, candidates, forced);
            }
        } else {
            var refs = Scanner.init(bytes);
            while (refs.next()) |id| try self.keepEdge(row, id, candidates, forced);
        }
    }

    fn keepEdge(self: *Work, row: Row, id: u64, candidates: Mask, forced: Mask) !void {
        try self.poll(16);
        const target = self.lookup(id) orelse return self.fail(.{ .kind = .missing_reference, .entity = id, .holder = row.id });
        if (!candidates.isSet(target.slot)) return;
        if (forced.isSet(target.slot))
            return self.fail(.{ .kind = .required_reference, .entity = id, .holder = row.id, .role = self.referenceRole(row, id) });
        if (self.view.schema() == .ifc2x3 and (self.is(target, self.rules.product_shape) or
            (self.rules.get(target) != null and self.rules.get(target).?.kind == .aspect)))
        {
            const holder = try self.shape_holders.getOrPut(self.a, target.slot);
            if (!holder.found_existing) holder.value_ptr.* = row.id;
        }
        try self.include(target, null);
    }

    fn requiredShape(self: *Work, row: Row, role: BoundRole) error{TransformConflict} {
        const shape = self.ref(row, BoundRole.col(role.a)) orelse row.id;
        const holder = self.shape_holders.get(row.slot) orelse
            if (self.lookup(shape)) |target| self.shape_holders.get(target.slot) else null;
        return self.fail(.{
            .kind = .required_reference,
            .entity = shape,
            .holder = row.id,
            .blocking_holder = holder,
            .role = "PartOfProductDefinitionShape",
            .min = 1,
            .max = 1,
        });
    }

    fn requiredHolder(self: *Work, row: Row, col: u16) error{TransformConflict} {
        return self.fail(.{ .kind = .required_reference, .entity = self.ref(row, col) orelse row.id, .holder = row.id, .role = self.roleName(row, col), .min = 1 });
    }

    fn referenceRole(self: *Work, row: Row, id: u64) []const u8 {
        var attrs = AttrIterator.init(self.record(row));
        var col: u16 = 0;
        while (attrs.next()) |raw| : (col += 1) {
            var scan = Scanner.initFragment(raw);
            while (scan.next()) |target| if (target == id) return self.roleName(row, col);
        }
        return "";
    }

    fn inspectGraph(self: *Work, row: Row, graph: *Graph, bound: *const InverseRules, check_usage: bool) !void {
        const schema = self.view.schema();
        if (check_usage and row.type_id < self.rules.representation_owners.len) {
            if (self.rules.representation_owners[row.type_id]) |owner|
                try self.noteRepresentationOwner(graph, row, owner);
        }
        if (!self.plan.keep.isSet(row.slot)) return;
        // Strip has already proved closure as it marked the survivors:
        // keepEdges checked every retained forward edge outside the
        // conditional slots, which were checked when finalized.
        if (self.affected.capacity() == 0) try self.checkClosure(row);
        if (self.is(row, self.rules.project)) {
            graph.projects += 1;
            if (graph.projects > 1)
                return self.fail(.{ .kind = .inverse_cardinality, .entity = row.id, .role = "IfcProject", .min = 1, .max = 1 });
        }
        if (self.rules.get(row)) |role| try self.checkRole(graph, row, role);
        var owners = bound.present(row.type_id);
        while (owners != 0) {
            const index: usize = @ctz(owners);
            owners &= owners - 1;
            const rule = bound.rules[index];
            const col = schema.attrIndex(row.type_id, rule.attribute) orelse continue;
            var refs = Scanner.initFragment(edit.EditOverlay.attr(self.record(row), col) orelse "");
            while (refs.next()) |id| {
                try self.poll(16);
                const target = self.lookup(id).?;
                if (!self.is(target, rule.target)) continue;
                try graph.noteRequired(self, index, rule, target, row);
            }
        }
    }

    fn verifyGraph(self: *Work, row: Row, state: *GraphWork) !void {
        const graph = &state.graph;
        const bound = &state.bound;
        const check_usage = state.check_usage;
        if (!self.plan.keep.isSet(row.slot)) return;
        if (check_usage and self.affected.isSet(row.slot)) {
            if (graph.representation_usage.get(row.slot)) |usage| {
                if (usage.source.satisfiesWR11() and !usage.output.satisfiesWR11())
                    return self.fail(.{
                        .kind = if (usage.last_retained == none) .missing_required_inverse else .inverse_cardinality,
                        .entity = row.id,
                        .holder = if (usage.last_retained == none) null else self.view.rowAt(usage.last_retained).?.id,
                        .role = "IfcShapeModel.WR11",
                        .min = 1,
                    });
            }
        }
        var required = bound.required(row.type_id);
        while (required != 0) {
            const index: usize = @ctz(required);
            required &= required - 1;
            const rule = bound.rules[index];
            // Strip preserves the structural graph and unrelated orphan
            // resources. Check attachment inverses only where touched.
            if (self.plan.policy == .strip and rule.strip_optional and
                (self.affected.capacity() == 0 or !self.affected.isSet(row.slot))) continue;
            if (!graph.required.contains(.{ .slot = row.slot, .rule = @intCast(index) }))
                return self.fail(.{ .kind = .missing_required_inverse, .entity = row.id, .role = rule.inverse, .min = 1, .max = rule.max });
        }
        if (!state.checked.isSet(row.slot) and (graph.parents.contains(row.slot) or graph.nests.contains(row.slot)))
            try self.checkCycles(graph, row, &state.checked, &state.visiting, &state.stack);
        if (self.is(row, self.rules.spatial_structure) and !state.reachable.isSet(row.slot))
            try self.checkSpatial(graph, row, &state.reachable, &state.stack);
    }

    fn noteRepresentationOwner(self: *Work, graph: *Graph, row: Row, owner: BoundRepresentationOwner) !void {
        // Strip can remove these holders, but never rewrites these columns.
        const retained = self.plan.keep.isSet(row.slot);
        var refs = Scanner.initFragment(self.attr(row, owner.column));
        while (refs.next()) |id| {
            try self.poll(16);
            const target = self.lookup(id) orelse continue;
            if (!self.affected.isSet(target.slot) or !self.plan.keep.isSet(target.slot) or
                !self.is(target, self.rules.shape_model)) continue;
            const usage = try graph.representation_usage.getOrPut(self.a, target.slot);
            if (!usage.found_existing) usage.value_ptr.* = .{};
            usage.value_ptr.note(row.slot, owner.kind, retained);
        }
    }

    fn checkClosure(self: *Work, row: Row) !void {
        const bytes = self.record(row);
        try self.poll(bytes.len);
        var scan = Scanner.init(bytes);
        while (scan.next()) |id| {
            try self.poll(16);
            const target = self.lookup(id) orelse return self.fail(.{ .kind = .missing_reference, .entity = id, .holder = row.id, .role = self.referenceRole(row, id) });
            if (!self.plan.keep.isSet(target.slot))
                return self.fail(.{ .kind = .required_reference, .entity = id, .holder = row.id, .role = self.referenceRole(row, id) });
        }
    }

    fn checkSpatial(self: *Work, graph: *const Graph, row: Row, reachable: *Mask, stack: *std.ArrayList(Graph.Visit)) !void {
        var current = row;
        while (!reachable.isSet(current.slot) and !self.is(current, self.rules.project)) {
            try self.poll(16);
            try stack.append(self.a, .{ .slot = current.slot });
            const parent = graph.parents.get(current.slot) orelse return self.fail(.{
                .kind = .missing_required_inverse,
                .entity = current.id,
                .role = "Decomposes",
                .min = 1,
                .max = 1,
            });
            current = self.view.rowAt(parent).?;
            if (!self.is(current, self.rules.project) and !self.is(current, self.rules.spatial_structure))
                return self.fail(.{ .kind = .spatial_unreachable, .entity = row.id, .holder = current.id, .role = "Decomposes" });
        }
        for (stack.items) |entry| reachable.set(entry.slot);
        stack.clearRetainingCapacity();
    }

    fn checkCycles(self: *Work, graph: *const Graph, row: Row, checked: *Mask, visiting: *Mask, stack: *std.ArrayList(Graph.Visit)) !void {
        try stack.append(self.a, .{ .slot = row.slot });
        while (stack.pop()) |entry| {
            try self.poll(16);
            if (entry.leave) {
                visiting.unset(entry.slot);
                checked.set(entry.slot);
                continue;
            }
            if (checked.isSet(entry.slot)) continue;
            if (visiting.isSet(entry.slot))
                return self.fail(.{ .kind = .spatial_cycle, .entity = self.view.rowAt(entry.slot).?.id, .role = "Decomposes/Nests" });
            visiting.set(entry.slot);
            try stack.append(self.a, .{ .slot = entry.slot, .leave = true });
            if (graph.parents.get(entry.slot)) |parent|
                try stack.append(self.a, .{ .slot = parent });
            if (graph.nests.get(entry.slot)) |parent|
                try stack.append(self.a, .{ .slot = parent });
        }
    }

    fn checkRole(self: *Work, graph: *Graph, row: Row, role: BoundRole) !void {
        const bytes = self.record(row);
        const a = if (BoundRole.col(role.a)) |col| try self.checkEndpoint(row, bytes, col) else null;
        if (role.kind == .coordinate_op) {
            if (a) |source| if (self.is(source, self.rules.subcontext))
                return self.invalid(row, BoundRole.col(role.a).?, source.id);
        }
        if (BoundRole.col(role.b)) |col| {
            if (!roles.get(role.kind).members) {
                const b = try self.checkEndpoint(row, bytes, col);
                if (role.kind == .fills) {
                    const fill = b orelse return self.invalid(row, col, null);
                    try graph.unique(self, &graph.fills, fill, a.?, row, "FillsVoids");
                    try self.checkFillPlacement(row, a.?, fill);
                }
            } else {
                try self.checkMemberList(graph, row, bytes, col, role.kind, a);
            }
        }
        if (BoundRole.col(role.c)) |col| {
            try self.checkMemberList(graph, row, bytes, col, role.kind, a);
        }
        for ([_]?u16{ BoundRole.col(role.opt_a), BoundRole.col(role.opt_b) }) |maybe_col| {
            if (maybe_col) |col| _ = try self.checkEndpoint(row, bytes, col);
        }
    }

    fn checkMemberList(self: *Work, graph: *Graph, row: Row, bytes: []const u8, col: u16, kind: Role, a: ?Row) !void {
        const raw = edit.EditOverlay.attr(bytes, col) orelse return self.invalid(row, col, null);
        const value = lazy.scan(raw) orelse return self.invalid(row, col, null);
        if (value.kind != .list) return self.invalid(row, col, null);
        const desc = self.node(row, col);
        const child = self.view.schema().validationTable().node(desc.target);
        var items = value.refs() catch return self.invalid(row, col, null);
        var count: usize = 0;
        while (items.next() catch return self.invalid(row, col, null)) |id| {
            try self.poll(16);
            const target = self.lookup(id) orelse return self.invalid(row, col, id);
            if (!safe.admits(self.view.schema(), child, target.type_id)) return self.invalid(row, col, id);
            switch (kind) {
                .aggregate => {
                    if (self.view.schema() == .ifc2x3 and graph.nests.contains(target.slot)) return self.competingParent(target, row);
                    try graph.unique(self, &graph.parents, target, a.?, row, "Decomposes");
                },
                .nest => {
                    const legacy = self.view.schema() == .ifc2x3;
                    if (legacy and graph.parents.contains(target.slot)) return self.competingParent(target, row);
                    try graph.unique(self, &graph.nests, target, a.?, row, if (legacy) "Decomposes" else "Nests");
                },
                .containment => {
                    if (self.is(target, self.rules.spatial_structure)) return self.invalid(row, col, id);
                    try graph.unique(self, &graph.containers, target, a.?, row, "ContainedInStructure");
                },
                .typing => if (self.view.schema() != .ifc2x3) try graph.unique(self, &graph.types, target, a.?, row, "IsTypedBy"),
                else => {},
            }
            count += 1;
        }
        if (!safe.withinAggregateBounds(desc, count)) return self.bounds(row, col, desc);
    }

    fn competingParent(self: *Work, member: Row, relation: Row) error{TransformConflict} {
        return self.fail(.{ .kind = .inverse_cardinality, .entity = member.id, .holder = relation.id, .role = "Decomposes", .max = 1 });
    }

    fn checkEndpoint(self: *Work, row: Row, bytes: []const u8, col: u16) !?Row {
        const raw = edit.EditOverlay.attr(bytes, col) orelse return self.invalid(row, col, null);
        const value = lazy.scan(raw) orelse return self.invalid(row, col, null);
        if (value.kind == .omitted and self.view.schema().attributeOptionalAt(row.type_id, col)) return null;
        const desc = self.node(row, col);
        const schema = self.view.schema();
        if (value.kind == .typed and std.ascii.eqlIgnoreCase(value.payload, "IFCPROPERTYSETDEFINITIONSET") and
            self.rules.get(row).?.kind == .properties)
        {
            const definition = schema.entityIndex("IFCPROPERTYSETDEFINITION").?;
            const list = value.child(0) orelse return self.invalid(row, col, null);
            if (list.kind != .list or value.childCount() != 1) return self.invalid(row, col, null);
            var members = list.refs() catch return self.invalid(row, col, null);
            var count: usize = 0;
            while (members.next() catch return self.invalid(row, col, null)) |id| {
                try self.poll(16);
                const item = self.lookup(id) orelse return self.invalid(row, col, id);
                if (!self.is(item, definition)) return self.invalid(row, col, id);
                count += 1;
            }
            if (count == 0) return self.invalid(row, col, null);
            return null;
        }
        if (value.kind != .ref) return self.invalid(row, col, null);
        const target = self.lookup(value.ref) orelse return self.invalid(row, col, value.ref);
        if (!safe.admits(schema, desc, target.type_id)) return self.invalid(row, col, value.ref);
        return target;
    }

    fn checkFillPlacement(self: *Work, rel: Row, opening: Row, filling: Row) !void {
        const schema = self.view.schema();
        for ([_]Row{ opening, filling }) |product|
            try self.checkPlacementChain(rel, product, schema.attrIndex(product.type_id, "ObjectPlacement"));
    }

    fn checkPlacementChain(self: *Work, rel: Row, product: Row, col: ?u16) !void {
        const schema = self.view.schema();
        var placement = self.ref(product, col) orelse return;
        // IFC's placement recommendation allows independent relative chains.
        // Both chains must remain closed and acyclic, including when a fill
        // reaches its opening through multiple nested local placements.
        var left = self.view.count();
        while (left != 0) : (left -= 1) {
            try self.poll(16);
            const current = self.lookup(placement) orelse return self.fail(.{ .kind = .missing_reference, .entity = placement, .holder = rel.id, .role = "PlacementRelTo" });
            if (!self.is(current, self.rules.placement)) return self.fail(.{ .kind = .invalid_endpoint, .entity = placement, .holder = rel.id, .role = "ObjectPlacement" });
            placement = self.ref(current, schema.attrIndex(current.type_id, "PlacementRelTo")) orelse return;
        }
        return self.fail(.{ .kind = .spatial_cycle, .entity = product.id, .holder = rel.id, .role = "PlacementRelTo" });
    }
};

const InverseRules = struct {
    const Rule = struct {
        attribute: []const u8,
        target: ?u16,
        inverse: []const u8,
        max: ?u32,
        strip_optional: bool,
    };
    const attachment_inverses = [_]safe.RequiredRelation{
        .{ .name = "IFCPRODUCT", .attribute = "Representation", .target = "IFCPRODUCTDEFINITIONSHAPE", .inverse = "ShapeOfProduct" },
        .{ .name = "IFCPRODUCT", .attribute = "ObjectPlacement", .target = "IFCOBJECTPLACEMENT", .inverse = "PlacesObject", .ifc2x3_only = true },
    };
    const count = safe.required_relations.len + safe.required_members.len + attachment_inverses.len;
    const Bits = u32;
    const schema_capacity = 2048;
    rules: [count]Rule = undefined,
    holders: [schema_capacity]Bits = @splat(0),
    targets: [schema_capacity]Bits = @splat(0),

    fn init(schema: Schema) InverseRules {
        var result: InverseRules = .{};
        for (safe.required_relations ++ safe.required_members ++ attachment_inverses, 0..) |rule, i| {
            if (rule.ifc2x3_only and schema != .ifc2x3) continue;
            const holder = schema.entityIndex(rule.name) orelse continue;
            const target = schema.entityIndex(if (schema == .ifc4x3_add2 and i == safe.required_relations.len) "IFCSEGMENT" else rule.target) orelse continue;
            const bit: Bits = @as(Bits, 1) << @as(u5, @intCast(i));
            const single = switch (i) {
                0...6 => true,
                else => std.mem.eql(u8, rule.inverse, "PlacesObject") or
                    (schema == .ifc2x3 and std.mem.eql(u8, rule.inverse, "ShapeOfProduct")) or
                    std.mem.startsWith(u8, rule.inverse, "To") or std.mem.eql(u8, rule.inverse, "OfTable") or std.mem.eql(u8, rule.inverse, "AnnotatedSurface"),
            };
            result.rules[i] = .{
                .attribute = rule.attribute,
                .target = target,
                .inverse = rule.inverse,
                .max = if (single) 1 else null,
                .strip_optional = i >= safe.required_relations.len,
            };
            for (0..schema.entityCount()) |j| {
                if (schema.isA(@intCast(j), holder)) result.holders[j] |= bit;
                if (schema.isA(@intCast(j), target)) result.targets[j] |= bit;
            }
        }
        return result;
    }
    fn present(self: *const InverseRules, type_id: u16) Bits {
        return if (type_id < schema_capacity) self.holders[type_id] else 0;
    }
    fn required(self: *const InverseRules, type_id: u16) Bits {
        return if (type_id < schema_capacity) self.targets[type_id] else 0;
    }
};

const RepresentationUsage = struct {
    const Counts = struct {
        by_kind: [3]u2 = @splat(0),

        fn add(self: *Counts, owner: RepresentationOwner) void {
            self.by_kind[@backingInt(owner)] +|= 1;
        }

        fn satisfiesWR11(self: Counts) bool {
            const product = self.by_kind[@backingInt(RepresentationOwner.product_representation)] == 1;
            const map = self.by_kind[@backingInt(RepresentationOwner.map)] == 1;
            const aspect = self.by_kind[@backingInt(RepresentationOwner.aspect)] == 1;
            return (product != map) != aspect;
        }
    };

    source: Counts = .{},
    output: Counts = .{},
    last_seen: u32 = none,
    last_retained: u32 = none,

    fn note(self: *RepresentationUsage, holder: u32, owner: RepresentationOwner, retained: bool) void {
        // The inverses count distinct holders even if a forward list repeats a shape.
        if (holder == self.last_seen) return;
        self.last_seen = holder;
        self.source.add(owner);
        if (retained) {
            self.output.add(owner);
            self.last_retained = holder;
        }
    }
};

const Graph = struct {
    const Visit = struct { slot: u32, leave: bool = false };
    const ParentMap = std.AutoHashMapUnmanaged(u32, u32);
    const Key = struct { slot: u32, rule: u8 };
    projects: u32 = 0,
    parents: ParentMap = .empty,
    nests: ParentMap = .empty,
    containers: ParentMap = .empty,
    fills: ParentMap = .empty,
    types: ParentMap = .empty,
    representation_usage: std.AutoHashMapUnmanaged(u32, RepresentationUsage) = .empty,
    required: std.AutoHashMapUnmanaged(Key, void) = .empty,

    fn deinit(self: *Graph, allocator: Allocator) void {
        self.parents.deinit(allocator);
        self.nests.deinit(allocator);
        self.containers.deinit(allocator);
        self.fills.deinit(allocator);
        self.types.deinit(allocator);
        self.representation_usage.deinit(allocator);
        self.required.deinit(allocator);
    }
    fn unique(_: *Graph, work: *Work, map: *ParentMap, member: Row, owner: Row, relation: Row, role: []const u8) !void {
        const existing = try map.getOrPut(work.a, member.slot);
        if (existing.found_existing)
            return work.fail(.{ .kind = .inverse_cardinality, .entity = member.id, .holder = relation.id, .role = role, .max = 1 });
        existing.value_ptr.* = owner.slot;
    }
    fn noteRequired(self: *Graph, work: *Work, index: usize, rule: InverseRules.Rule, target: Row, holder: Row) !void {
        const item = try self.required.getOrPut(work.a, .{ .slot = target.slot, .rule = @intCast(index) });
        if (item.found_existing and rule.max != null)
            return work.fail(.{ .kind = .inverse_cardinality, .entity = target.id, .holder = holder.id, .role = rule.inverse, .min = 1, .max = rule.max });
    }
};
