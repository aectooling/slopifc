//! Sparse, schema-aware IFC semantic relationship index.

const std = @import("std");
const reader = @import("reader.zig");
const RefIterator = reader.Refs;
const RecordStore = @import("../parser/record_store.zig").RecordStore;
const TypeLookup = @import("../parser/record_store.zig").TypeLookup;
const ParseError = @import("../parser/error.zig").Error;
const Cancellation = RecordStore.Cancellation;
const Schema = @import("../schema/metadata.zig").Schema;
const step_fixture = @import("../testing/step_fixture.zig");

pub const queries = @import("queries.zig");

fn BuildError(comptime Poller: type) type {
    return if (Poller == void) ParseError else ParseError || error{Cancelled};
}

pub const SemanticEdgeKind = enum(u8) {
    property_definition = 0,
    quantity_definition = 1,
    material_assignment = 2,
    type_assignment = 3,
    spatial_container = 4,
    aggregate_parent = 5,
};

pub const SemanticEdge = struct {
    target_entity_index: u32,
    kind: SemanticEdgeKind,
};

/// Caller-owned Express-ID lookup. Missing references return null.
pub const IdLookup = struct {
    context: *const anyopaque,
    rowForExpressIdFn: *const fn (*const anyopaque, u64) ?u32,

    pub fn rowForExpressId(self: IdLookup, express_id: u64) ?u32 {
        return self.rowForExpressIdFn(self.context, express_id);
    }
};

/// Location of malformed relationship syntax, when requested by the caller.
pub const BuildDiagnostic = struct {
    entity_index: ?u32 = null,
    express_id: ?u64 = null,
    attribute_index: ?u16 = null,
};

pub const BuildOptions = struct {
    /// Retain the originating relationship (or type object's HasPropertySets).
    /// Disabled by default to preserve legacy edge deduplication and storage.
    provenance: bool = false,
    /// Fail atomically on missing/invalid relation endpoints. Legacy callers
    /// retain their tolerant reference-skipping behavior unless requested.
    validate_references: bool = false,
    /// Skip a semantic relationship when its required subject aggregate is `$`.
    /// The IFC remains invalid; this mode lets tolerant consumers retain the
    /// rest of the semantic index and report the skipped relationship count.
    skip_omitted_subjects: bool = false,
};

pub const EdgeRange = struct {
    target_entity_indices: []const u32 = &.{},
    edge_kinds: []const SemanticEdgeKind = &.{},
    source_entity_indices: ?[]const u32 = null,

    pub fn len(self: EdgeRange) usize {
        return self.target_entity_indices.len;
    }

    pub fn first(self: EdgeRange, kind: SemanticEdgeKind) ?u32 {
        for (self.edge_kinds, self.target_entity_indices) |candidate, target| {
            if (candidate == kind) return target;
        }
        return null;
    }

    pub fn filter(self: EdgeRange, kind: SemanticEdgeKind) FilterIterator {
        return .{ .range = self, .kind = kind };
    }
};

pub const FilterIterator = struct {
    range: EdgeRange,
    kind: SemanticEdgeKind,
    cursor: usize = 0,

    pub fn next(self: *FilterIterator) ?u32 {
        while (self.cursor < self.range.len()) {
            const index = self.cursor;
            self.cursor += 1;
            if (self.range.edge_kinds[index] == self.kind) {
                return self.range.target_entity_indices[index];
            }
        }
        return null;
    }
};

pub const CombinedEdgeRanges = struct {
    occurrence: EdgeRange,
    type: EdgeRange,
    type_entity_index: ?u32,
};

pub const max_parent_depth: usize = 64;

pub const ParentWalkResult = union(enum) {
    root: u32,
    cycle: u32,
    depth_limit: u32,
};

pub const SpatialContainerResult = union(enum) {
    found: u32,
    none,
    cycle: u32,
    depth_limit: u32,
};

pub const SemanticRelationIndex = struct {
    allocator: std.mem.Allocator,
    subject_entity_indices: []u32,
    edge_offsets: []u32,
    target_entity_indices: []u32,
    edge_kinds: []SemanticEdgeKind,
    source_entity_indices: ?[]u32 = null,
    skipped_omitted_subject_count: u32,

    pub fn init(
        allocator: std.mem.Allocator,
        schema: Schema,
        store: *const RecordStore,
        id_lookup: IdLookup,
    ) ParseError!SemanticRelationIndex {
        return initWithOptionsAndDiagnostic(allocator, schema, store, id_lookup, .{}, null);
    }

    pub fn initWithDiagnostic(
        allocator: std.mem.Allocator,
        schema: Schema,
        store: *const RecordStore,
        id_lookup: IdLookup,
        diagnostic: ?*BuildDiagnostic,
    ) ParseError!SemanticRelationIndex {
        return initWithOptionsAndDiagnostic(allocator, schema, store, id_lookup, .{}, diagnostic);
    }

    pub fn initWithOptionsAndDiagnostic(
        allocator: std.mem.Allocator,
        schema: Schema,
        store: *const RecordStore,
        id_lookup: IdLookup,
        options: BuildOptions,
        diagnostic: ?*BuildDiagnostic,
    ) ParseError!SemanticRelationIndex {
        if (diagnostic) |out| out.* = .{};
        if (Schema.forName(store.schema()) != schema or
            (store.typeIdCapacity() != schema.entityCount() and store.schemaTypeCapacity() != schema.entityCount())) return error.UnsupportedSchema;
        if (store.count() > std.math.maxInt(u32)) return error.ResourceLimit;

        return initSource(allocator, schema, .{ .records = .{ .store = store, .lookup = id_lookup } }, options, diagnostic);
    }

    /// Opt-in eager-file constructor. The file and its IDs remain unmodified.
    pub fn initFile(allocator: std.mem.Allocator, file: *const @import("../parser/ifc_file.zig").IfcFile, options: BuildOptions) ParseError!SemanticRelationIndex {
        const schema = Schema.forName(file.header.schemaName() orelse return error.UnsupportedSchema) orelse return error.UnsupportedSchema;
        return initSource(allocator, schema, .{ .file = file }, options, null);
    }

    pub inline fn initSource(allocator: std.mem.Allocator, schema: Schema, source: reader.Source, options: BuildOptions, diagnostic: ?*BuildDiagnostic) ParseError!SemanticRelationIndex {
        return initSourceWithPoller(allocator, schema, source, options, diagnostic, {});
    }

    pub fn initSourceCancellable(allocator: std.mem.Allocator, schema: Schema, source: reader.Source, options: BuildOptions, cancellation: Cancellation) (ParseError || error{Cancelled})!SemanticRelationIndex {
        return initSourceWithPoller(allocator, schema, source, options, null, cancellation);
    }

    inline fn initSourceWithPoller(allocator: std.mem.Allocator, schema: Schema, source: reader.Source, options: BuildOptions, diagnostic: ?*BuildDiagnostic, poller: anytype) BuildError(@TypeOf(poller))!SemanticRelationIndex {
        if (source.count() > std.math.maxInt(u32)) return error.ResourceLimit;
        switch (source) {
            inline else => |payload, source_kind| {
                if (options.provenance) return buildSource(true, source_kind, allocator, schema, payload, options, diagnostic, poller);
                return buildSource(false, source_kind, allocator, schema, payload, options, diagnostic, poller);
            },
        }
    }

    fn buildSource(comptime keep_provenance: bool, comptime source_kind: std.meta.Tag(reader.Source), allocator: std.mem.Allocator, schema: Schema, source: @FieldType(reader.Source, @tagName(source_kind)), options: BuildOptions, diagnostic: ?*BuildDiagnostic, poller: anytype) BuildError(@TypeOf(poller))!SemanticRelationIndex {
        var builder = Builder(keep_provenance, source_kind, @TypeOf(poller)){
            .allocator = allocator,
            .schema = schema,
            .source = source,
            .options = options,
            .diagnostic = diagnostic,
            .poller = poller,
        };
        defer builder.deinit();
        try builder.build();
        const has_opaque_rows = if (source_kind == .records)
            source.store.local_type_names.len != 0
        else
            builder.has_opaque_rows;
        if (has_opaque_rows) try builder.removeOpaqueEdges();
        return builder.finish();
    }

    pub fn deinit(self: *SemanticRelationIndex) void {
        if (self.source_entity_indices) |indices| self.allocator.free(indices);
        self.allocator.free(self.subject_entity_indices);
        self.allocator.free(self.edge_offsets);
        self.allocator.free(self.target_entity_indices);
        self.allocator.free(self.edge_kinds);
        self.* = undefined;
    }

    pub fn retainedBytes(self: *const SemanticRelationIndex) usize {
        return self.subject_entity_indices.len * @sizeOf(u32) +
            self.edge_offsets.len * @sizeOf(u32) +
            self.target_entity_indices.len * @sizeOf(u32) +
            self.edge_kinds.len * @sizeOf(SemanticEdgeKind) +
            (if (self.source_entity_indices) |indices| indices.len * @sizeOf(u32) else @as(usize, 0));
    }

    pub fn edgeCount(self: *const SemanticRelationIndex) usize {
        return self.target_entity_indices.len;
    }

    pub fn edgesFor(self: *const SemanticRelationIndex, entity_index: u32) EdgeRange {
        var low: usize = 0;
        var high = self.subject_entity_indices.len;
        while (low < high) {
            const mid = low + (high - low) / 2;
            const subject = self.subject_entity_indices[mid];
            if (subject == entity_index) {
                const start: usize = self.edge_offsets[mid];
                const end: usize = self.edge_offsets[mid + 1];
                return .{
                    .target_entity_indices = self.target_entity_indices[start..end],
                    .edge_kinds = self.edge_kinds[start..end],
                    .source_entity_indices = if (self.source_entity_indices) |indices| indices[start..end] else null,
                };
            }
            if (subject < entity_index) low = mid + 1 else high = mid;
        }
        return .{ .source_entity_indices = if (self.source_entity_indices != null) &.{} else null };
    }

    /// Direct occurrence edges and the first deterministic related type's edges.
    pub fn edgesForProduct(self: *const SemanticRelationIndex, entity_index: u32) CombinedEdgeRanges {
        const occurrence = self.edgesFor(entity_index);
        const type_index = occurrence.first(.type_assignment);
        return .{
            .occurrence = occurrence,
            .type = if (type_index) |row| self.edgesFor(row) else .{},
            .type_entity_index = type_index,
        };
    }

    pub fn walkAggregateParents(self: *const SemanticRelationIndex, start: u32) ParentWalkResult {
        var visited: [max_parent_depth]u32 = undefined;
        var current = start;
        for (0..max_parent_depth) |depth| {
            for (visited[0..depth]) |prior| if (prior == current) return .{ .cycle = current };
            visited[depth] = current;
            current = self.edgesFor(current).first(.aggregate_parent) orelse
                return .{ .root = current };
        }
        return .{ .depth_limit = current };
    }

    /// Find direct containment, or follow aggregate parents until containment.
    pub fn resolveSpatialContainer(self: *const SemanticRelationIndex, start: u32) SpatialContainerResult {
        var visited: [max_parent_depth]u32 = undefined;
        var current = start;
        for (0..max_parent_depth) |depth| {
            for (visited[0..depth]) |prior| if (prior == current) return .{ .cycle = current };
            visited[depth] = current;
            const edges = self.edgesFor(current);
            if (edges.first(.spatial_container)) |container| return .{ .found = container };
            current = edges.first(.aggregate_parent) orelse return .none;
        }
        return .{ .depth_limit = current };
    }
};

const DispatchKind = enum { none, properties, type_assignment, type_object, material, containment, aggregate };

const Dispatch = struct {
    kind: DispatchKind = .none,
    subjects_attribute: u16 = 0,
    target_attribute: u16 = 0,
};

const DefinitionTarget = struct { row: u32, kind: SemanticEdgeKind };

fn Builder(comptime keep_provenance: bool, comptime source_kind: std.meta.Tag(reader.Source), comptime Poller: type) type {
    return struct {
        const Self = @This();
        const Error = BuildError(Poller);
        const Source = @FieldType(reader.Source, @tagName(source_kind));
        // Specialize once at construction, so legacy compact-file builds do not
        // dispatch on the source representation for every attribute and edge.
        inline fn sourceView(source: Source) reader.Source {
            return @unionInit(reader.Source, @tagName(source_kind), source);
        }
        const Cursor = struct {
            source: Source,
            row: u32,
            inline fn id(self: Cursor) u64 {
                return sourceView(self.source).id(self.row);
            }
            inline fn attribute(self: Cursor, index: u16) ?reader.Value {
                return sourceView(self.source).attribute(self.row, index);
            }
            inline fn refAt(self: Cursor, index: u16) ?u64 {
                return (self.attribute(index) orelse return null).ref();
            }
        };
        const TempEdge = struct {
            subject: u32,
            target: u32,
            kind: SemanticEdgeKind,
            source: if (keep_provenance) u32 else void,
        };
        fn edgeSource(row: u32) if (keep_provenance) u32 else void {
            return if (keep_provenance) row else {};
        }
        allocator: std.mem.Allocator,
        schema: Schema,
        source: Source,
        options: BuildOptions,
        diagnostic: ?*BuildDiagnostic,
        poller: Poller,
        edges: std.ArrayListUnmanaged(TempEdge) = .empty,
        definitions: std.ArrayListUnmanaged(DefinitionTarget) = .empty,
        quantity_type: u16 = 0,
        skipped_omitted_subject_count: u32 = 0,
        // Compact sources can use the opening type table after the scan.
        has_opaque_rows: if (source_kind == .records) void else bool = if (source_kind == .records) {} else false,

        fn deinit(self: *Self) void {
            self.edges.deinit(self.allocator);
            self.definitions.deinit(self.allocator);
        }

        inline fn poll(self: *const Self, index: usize) Error!void {
            if (Poller != void and index & 1023 == 0) try self.poller.check();
        }

        fn build(self: *Self) Error!void {
            self.quantity_type = self.schema.entityIndex("IFCELEMENTQUANTITY") orelse
                return error.UnsupportedSchema;
            const dispatch = try self.allocator.alloc(Dispatch, self.schema.entityCount());
            defer self.allocator.free(dispatch);
            @memset(dispatch, .{});
            try self.populateDispatch(dispatch);

            for (0..sourceView(self.source).count()) |raw_row| {
                try self.poll(raw_row);
                const row: u32 = @intCast(raw_row);
                const type_id = sourceView(self.source).typeId(self.schema, row) orelse {
                    if (source_kind == .file) self.noteOpaqueRow();
                    continue;
                };
                // Model-local extension IDs have no semantic dispatch entry.
                if (type_id >= dispatch.len) {
                    @branchHint(.cold);
                    if (source_kind != .records) self.noteOpaqueRow();
                    continue;
                }
                const action = dispatch[type_id];
                if (action.kind == .none) continue;
                const cursor: Cursor = .{ .source = self.source, .row = row };
                switch (action.kind) {
                    .none => unreachable,
                    .properties => try self.buildPropertyRelation(cursor, action),
                    .type_assignment => try self.buildSimpleRelation(cursor, action, .type_assignment),
                    .type_object => try self.buildTypeProperties(cursor, action),
                    .material => try self.buildSimpleRelation(cursor, action, .material_assignment),
                    .containment => try self.buildSimpleRelation(cursor, action, .spatial_container),
                    .aggregate => try self.buildSimpleRelation(cursor, action, .aggregate_parent),
                }
            }
        }

        noinline fn noteOpaqueRow(self: *Self) void {
            @branchHint(.cold);
            self.has_opaque_rows = true;
        }

        // Relationships can mention opaque rows in their original STEP, but
        // those rows do not participate in the semantic graph.
        noinline fn removeOpaqueEdges(self: *Self) Error!void {
            @branchHint(.cold);
            const schema_types = self.schema.entityCount();
            const source = sourceView(self.source);
            var retained: usize = 0;
            for (self.edges.items, 0..) |edge, index| {
                try self.poll(index);
                const subject = source.typeId(self.schema, edge.subject) orelse continue;
                const target = source.typeId(self.schema, edge.target) orelse continue;
                if (subject >= schema_types or target >= schema_types) continue;
                self.edges.items[retained] = edge;
                retained += 1;
            }
            self.edges.items.len = retained;
        }

        fn populateDispatch(self: *Self, dispatch: []Dispatch) ParseError!void {
            const properties = self.schema.entityIndex("IFCRELDEFINESBYPROPERTIES") orelse return error.UnsupportedSchema;
            const type_relation = self.schema.entityIndex("IFCRELDEFINESBYTYPE") orelse return error.UnsupportedSchema;
            const type_object = self.schema.entityIndex("IFCTYPEOBJECT") orelse return error.UnsupportedSchema;
            const material = self.schema.entityIndex("IFCRELASSOCIATESMATERIAL") orelse return error.UnsupportedSchema;
            const containment = self.schema.entityIndex("IFCRELCONTAINEDINSPATIALSTRUCTURE") orelse return error.UnsupportedSchema;
            const aggregate = self.schema.entityIndex("IFCRELAGGREGATES") orelse return error.UnsupportedSchema;

            for (dispatch, 0..) |*entry, raw_type| {
                const type_id: u16 = @intCast(raw_type);
                if (self.schema.isA(type_id, properties)) {
                    entry.* = try self.relationDispatch(type_id, .properties, "RelatedObjects", "RelatingPropertyDefinition");
                } else if (self.schema.isA(type_id, type_relation)) {
                    entry.* = try self.relationDispatch(type_id, .type_assignment, "RelatedObjects", "RelatingType");
                } else if (self.schema.isA(type_id, type_object)) {
                    entry.* = .{
                        .kind = .type_object,
                        .subjects_attribute = self.schema.attrIndex(type_id, "HasPropertySets") orelse return error.UnsupportedSchema,
                    };
                } else if (self.schema.isA(type_id, material)) {
                    entry.* = try self.relationDispatch(type_id, .material, "RelatedObjects", "RelatingMaterial");
                } else if (self.schema.isA(type_id, containment)) {
                    entry.* = try self.relationDispatch(type_id, .containment, "RelatedElements", "RelatingStructure");
                } else if (self.schema.isA(type_id, aggregate)) {
                    entry.* = try self.relationDispatch(type_id, .aggregate, "RelatedObjects", "RelatingObject");
                }
            }
        }

        fn relationDispatch(
            self: *Self,
            type_id: u16,
            kind: DispatchKind,
            subjects_name: []const u8,
            target_name: []const u8,
        ) ParseError!Dispatch {
            return .{
                .kind = kind,
                .subjects_attribute = self.schema.attrIndex(type_id, subjects_name) orelse return error.UnsupportedSchema,
                .target_attribute = self.schema.attrIndex(type_id, target_name) orelse return error.UnsupportedSchema,
            };
        }

        fn buildSimpleRelation(self: *Self, cursor: Cursor, action: Dispatch, kind: SemanticEdgeKind) Error!void {
            // Missing required scalar targets retain the eager extractor's policy:
            // skip their edges, but still validate the relationship aggregate.
            const target = if (cursor.refAt(action.target_attribute)) |target_id|
                self.resolve(target_id)
            else
                null;
            if (target == null and self.options.validate_references) return self.fail(cursor, action.target_attribute, error.UnknownRef);
            var subjects = (try self.subjectRefs(cursor, action.subjects_attribute)) orelse return;
            while (subjects.next() catch |err| return self.fail(cursor, action.subjects_attribute, err)) |subject_id| {
                const subject = self.resolve(subject_id) orelse {
                    if (self.options.validate_references) return self.fail(cursor, action.subjects_attribute, error.UnknownRef);
                    continue;
                };
                if (target) |target_row| {
                    try self.appendEdge(.{ .subject = subject, .target = target_row, .kind = kind, .source = edgeSource(cursor.row) });
                }
            }
        }

        fn buildTypeProperties(self: *Self, cursor: Cursor, action: Dispatch) Error!void {
            const value = cursor.attribute(action.subjects_attribute) orelse
                return self.fail(cursor, action.subjects_attribute, error.MalformedToken);
            if (value.kind() == .omitted) return;
            var refs = value.refs() catch |err| return self.fail(cursor, action.subjects_attribute, err);
            while (refs.next() catch |err| return self.fail(cursor, action.subjects_attribute, err)) |target_id| {
                const target = self.resolve(target_id) orelse {
                    if (self.options.validate_references) return self.fail(cursor, action.subjects_attribute, error.UnknownRef);
                    continue;
                };
                try self.appendEdge(.{
                    .subject = cursor.row,
                    .target = target,
                    .kind = self.definitionKind(target),
                    .source = edgeSource(cursor.row),
                });
            }
        }

        fn buildPropertyRelation(self: *Self, cursor: Cursor, action: Dispatch) Error!void {
            self.definitions.clearRetainingCapacity();
            self.collectDefinitions(cursor, action.target_attribute) catch |err|
                return self.fail(cursor, action.target_attribute, err);

            var subjects = (try self.subjectRefs(cursor, action.subjects_attribute)) orelse return;
            while (subjects.next() catch |err| return self.fail(cursor, action.subjects_attribute, err)) |subject_id| {
                const subject = self.resolve(subject_id) orelse {
                    if (self.options.validate_references) return self.fail(cursor, action.subjects_attribute, error.UnknownRef);
                    continue;
                };
                for (self.definitions.items) |definition| {
                    try self.appendEdge(.{ .subject = subject, .target = definition.row, .kind = definition.kind, .source = edgeSource(cursor.row) });
                }
            }
        }

        fn collectDefinitions(self: *Self, cursor: Cursor, attribute: u16) Error!void {
            const value = cursor.attribute(attribute) orelse return error.MalformedToken;
            switch (value.kind()) {
                .ref => try self.appendDefinition(value.ref() orelse return error.MalformedToken),
                .omitted => if (self.options.validate_references) return error.MalformedToken else return,
                .typed => {
                    if (!std.ascii.eqlIgnoreCase(value.typeName() orelse return error.MalformedToken, "IFCPROPERTYSETDEFINITIONSET")) {
                        return error.MalformedToken;
                    }
                    var wrapper = try value.children();
                    const list = try wrapper.next() orelse return error.MalformedToken;
                    if (try wrapper.next() != null) return error.MalformedToken;
                    var refs = try list.refs();
                    while (try refs.next()) |express_id| try self.appendDefinition(express_id);
                },
                else => return error.MalformedToken,
            }
        }

        fn appendDefinition(self: *Self, express_id: u64) Error!void {
            const row = self.resolve(express_id) orelse {
                if (self.options.validate_references) return error.UnknownRef;
                return;
            };
            try self.poll(self.definitions.items.len);
            try self.definitions.append(self.allocator, .{ .row = row, .kind = self.definitionKind(row) });
        }

        inline fn subjectRefs(self: *Self, cursor: Cursor, attribute: u16) Error!?RefIterator {
            const value = cursor.attribute(attribute) orelse
                return self.fail(cursor, attribute, error.MalformedToken);
            if (value.kind() == .omitted and self.options.skip_omitted_subjects) {
                self.skipped_omitted_subject_count = std.math.add(
                    u32,
                    self.skipped_omitted_subject_count,
                    1,
                ) catch return error.ResourceLimit;
                return null;
            }
            return value.refs() catch |err| self.fail(cursor, attribute, err);
        }

        fn definitionKind(self: *Self, row: u32) SemanticEdgeKind {
            const type_id = sourceView(self.source).typeId(self.schema, row) orelse return .property_definition;
            return if (self.schema.isA(type_id, self.quantity_type)) .quantity_definition else .property_definition;
        }

        fn resolve(self: *Self, express_id: u64) ?u32 {
            return sourceView(self.source).row(express_id);
        }

        fn appendEdge(self: *Self, edge: TempEdge) Error!void {
            try self.poll(self.edges.items.len);
            if (self.edges.items.len >= std.math.maxInt(u32)) return error.ResourceLimit;
            try self.edges.append(self.allocator, edge);
        }

        fn fail(self: *Self, cursor: Cursor, attribute: u16, err: Error) Error {
            if (self.diagnostic) |out| out.* = .{
                .entity_index = cursor.row,
                .express_id = cursor.id(),
                .attribute_index = attribute,
            };
            return err;
        }

        fn finish(self: *Self) Error!SemanticRelationIndex {
            try self.poll(0);
            std.sort.pdq(TempEdge, self.edges.items, {}, struct {
                fn less(_: void, lhs: TempEdge, rhs: TempEdge) bool {
                    return edgeLessThan({}, lhs, rhs);
                }
            }.less);
            var unique_count: usize = 0;
            for (self.edges.items, 0..) |edge, index| {
                try self.poll(index);
                if (unique_count != 0 and edgeEqual(self.edges.items[unique_count - 1], edge)) continue;
                self.edges.items[unique_count] = edge;
                unique_count += 1;
            }
            self.edges.items.len = unique_count;

            var subject_count: usize = 0;
            var previous: ?u32 = null;
            for (self.edges.items, 0..) |edge, index| {
                try self.poll(index);
                if (previous == null or previous.? != edge.subject) {
                    subject_count += 1;
                    previous = edge.subject;
                }
            }

            const subjects = try self.allocator.alloc(u32, subject_count);
            errdefer self.allocator.free(subjects);
            const offsets = try self.allocator.alloc(u32, subject_count + 1);
            errdefer self.allocator.free(offsets);
            const targets = try self.allocator.alloc(u32, unique_count);
            errdefer self.allocator.free(targets);
            const kinds = try self.allocator.alloc(SemanticEdgeKind, unique_count);
            errdefer self.allocator.free(kinds);
            const sources: ?[]u32 = if (keep_provenance) try self.allocator.alloc(u32, unique_count) else null;
            errdefer if (sources) |indices| self.allocator.free(indices);

            var subject_index: usize = 0;
            previous = null;
            for (self.edges.items, 0..) |edge, edge_index| {
                try self.poll(edge_index);
                if (previous == null or previous.? != edge.subject) {
                    subjects[subject_index] = edge.subject;
                    offsets[subject_index] = @intCast(edge_index);
                    subject_index += 1;
                    previous = edge.subject;
                }
                targets[edge_index] = edge.target;
                kinds[edge_index] = edge.kind;
                if (keep_provenance) sources.?[edge_index] = edge.source;
            }
            offsets[subject_count] = @intCast(unique_count);
            return .{
                .allocator = self.allocator,
                .subject_entity_indices = subjects,
                .edge_offsets = offsets,
                .target_entity_indices = targets,
                .edge_kinds = kinds,
                .source_entity_indices = sources,
                .skipped_omitted_subject_count = self.skipped_omitted_subject_count,
            };
        }
    };
}

fn edgeLessThan(_: void, left: anytype, right: @TypeOf(left)) bool {
    if (left.subject != right.subject) return left.subject < right.subject;
    if (left.kind != right.kind) return @backingInt(left.kind) < @backingInt(right.kind);
    if (left.target != right.target) return left.target < right.target;
    return if (@TypeOf(left.source) == void) false else left.source < right.source;
}

fn edgeEqual(left: anytype, right: @TypeOf(left)) bool {
    return left.subject == right.subject and left.target == right.target and left.kind == right.kind and (if (@TypeOf(left.source) == void) true else left.source == right.source);
}

fn schemaContext(schema: Schema) *const anyopaque {
    return @ptrFromInt(@as(usize, @backingInt(schema)) + 1);
}

fn schemaFromContext(context: *const anyopaque) Schema {
    return @fromBackingInt(@intCast(@as(usize, @intFromPtr(context)) - 1));
}

fn schemaEntityIndex(context: *const anyopaque, name: []const u8) ?u16 {
    return schemaFromContext(context).entityIndex(name);
}

fn schemaEntityName(context: *const anyopaque, type_id: u16) []const u8 {
    return schemaFromContext(context).entityName(type_id);
}

fn lookupFor(schema: Schema) TypeLookup {
    return .{
        .context = schemaContext(schema),
        .entityIndex = schemaEntityIndex,
        .entityCount = schema.entityCount(),
        .entityName = schemaEntityName,
    };
}

fn testRowForExpressId(context: *const anyopaque, express_id: u64) ?u32 {
    const store: *const RecordStore = @ptrCast(@alignCast(context));
    for (0..store.count()) |row| {
        if (store.idAt(row).? == express_id) return @intCast(row);
    }
    return null;
}

const ifc4_fixture = step_fixture.document("IFC4", &.{
    "#1=IFCWALL($);",
    "#2=IFCBUILDINGSTOREY($);",
    "#3=IFCBUILDING($);",
    "#4=IFCPROPERTYSET($);",
    "#5=IFCELEMENTQUANTITY($);",
    "#6=IFCMATERIAL($);",
    "#7=IFCWALLTYPE($,$,$,$,$,(#4,#5));",
    "#20=IFCRELDEFINESBYPROPERTIES($,$,$,$,(#1),IFCPROPERTYSETDEFINITIONSET((#4,#5)));",
    "#21=IFCRELDEFINESBYTYPE($,$,$,$,(#1),#7);",
    "#22=IFCRELASSOCIATESMATERIAL($,$,$,$,(#1,#7),#6);",
    "#23=IFCRELCONTAINEDINSPATIALSTRUCTURE($,$,$,$,(#1),#2);",
    "#24=IFCRELAGGREGATES($,$,$,$,#3,(#2));",
    "#25=IFCRELDEFINESBYPROPERTIES($,$,$,$,(#1),#4);",
});

const ifc2x3_parity_fixture = step_fixture.document("IFC2X3", &.{
    "#1=IFCWALL($);",
    "#2=IFCBUILDINGSTOREY($);",
    "#3=IFCBUILDING($);",
    "#4=IFCPROPERTYSET($);",
    "#5=IFCELEMENTQUANTITY($);",
    "#6=IFCMATERIAL($);",
    "#7=IFCWALLTYPE($,$,$,$,$,(#4,#5));",
    "#20=IFCRELDEFINESBYPROPERTIES($,$,$,$,(#1),#4);",
    "#21=IFCRELDEFINESBYPROPERTIES($,$,$,$,(#1),#5);",
    "#22=IFCRELDEFINESBYTYPE($,$,$,$,(#1),#7);",
    "#23=IFCRELASSOCIATESMATERIAL($,$,$,$,(#1,#7),#6);",
    "#24=IFCRELCONTAINEDINSPATIALSTRUCTURE($,$,$,$,(#1),#2);",
    "#25=IFCRELAGGREGATES($,$,$,$,#3,(#2));",
    "#26=IFCRELOVERRIDESPROPERTIES($,$,$,$,(#1),#4,(#4));",
});

const ifc4x3_parity_fixture = step_fixture.document("IFC4X3_ADD2", &.{
    "#1=IFCWALL($);",
    "#2=IFCBUILDINGSTOREY($);",
    "#3=IFCBUILDING($);",
    "#4=IFCPROPERTYSET($);",
    "#5=IFCELEMENTQUANTITY($);",
    "#6=IFCMATERIAL($);",
    "#7=IFCWALLTYPE($,$,$,$,$,(#4,#5));",
    "#20=IFCRELDEFINESBYPROPERTIES($,$,$,$,(#1),#4);",
    "#21=IFCRELDEFINESBYPROPERTIES($,$,$,$,(#1),#5);",
    "#22=IFCRELDEFINESBYTYPE($,$,$,$,(#1),#7);",
    "#23=IFCRELASSOCIATESMATERIAL($,$,$,$,(#1,#7),#6);",
    "#24=IFCRELCONTAINEDINSPATIALSTRUCTURE($,$,$,$,(#1),#2);",
    "#25=IFCRELAGGREGATES($,$,$,$,#3,(#2));",
    "#26=IFCRELDEFINESBYPROPERTIES($,$,$,$,(#1),#4);",
});

fn expectParityFixture(schema: Schema, source: []const u8) !void {
    const owned = try std.testing.allocator.dupe(u8, source);
    var store = try RecordStore.initOwnedWithLookup(std.testing.allocator, owned, lookupFor(schema));
    defer store.deinit();
    const lookup = IdLookup{ .context = &store, .rowForExpressIdFn = testRowForExpressId };
    var index = try SemanticRelationIndex.init(std.testing.allocator, schema, &store, lookup);
    defer index.deinit();

    const wall = index.edgesFor(0);
    try std.testing.expectEqual(@as(usize, 5), wall.len());
    try std.testing.expectEqual(@as(?u32, 3), wall.first(.property_definition));
    try std.testing.expectEqual(@as(?u32, 4), wall.first(.quantity_definition));
    try std.testing.expectEqual(@as(?u32, 5), wall.first(.material_assignment));
    try std.testing.expectEqual(@as(?u32, 6), wall.first(.type_assignment));
    try std.testing.expectEqual(@as(?u32, 1), wall.first(.spatial_container));
    const type_edges = index.edgesFor(6);
    try std.testing.expectEqual(@as(usize, 3), type_edges.len());
    try std.testing.expectEqual(@as(?u32, 2), index.edgesFor(1).first(.aggregate_parent));
}

test "semantic index builds typed and direct IFC4 relationships and deduplicates" {
    const owned = try std.testing.allocator.dupe(u8, ifc4_fixture);
    var store = try RecordStore.initOwnedWithLookup(std.testing.allocator, owned, lookupFor(.ifc4));
    defer store.deinit();
    const lookup = IdLookup{ .context = &store, .rowForExpressIdFn = testRowForExpressId };
    var index = try SemanticRelationIndex.init(std.testing.allocator, .ifc4, &store, lookup);
    defer index.deinit();

    const wall = index.edgesFor(0);
    try std.testing.expectEqual(@as(usize, 5), wall.len());
    try std.testing.expectEqual(@as(?u32, 3), wall.first(.property_definition));
    try std.testing.expectEqual(@as(?u32, 4), wall.first(.quantity_definition));
    try std.testing.expectEqual(@as(?u32, 5), wall.first(.material_assignment));
    try std.testing.expectEqual(@as(?u32, 6), wall.first(.type_assignment));
    try std.testing.expectEqual(@as(?u32, 1), wall.first(.spatial_container));

    const combined = index.edgesForProduct(0);
    try std.testing.expectEqual(@as(?u32, 6), combined.type_entity_index);
    try std.testing.expectEqual(@as(?u32, 3), combined.type.first(.property_definition));
    try std.testing.expectEqual(@as(?u32, 4), combined.type.first(.quantity_definition));
    try std.testing.expectEqual(@as(?u32, 5), combined.type.first(.material_assignment));
    try std.testing.expectEqual(ParentWalkResult{ .root = 2 }, index.walkAggregateParents(1));
    try std.testing.expectEqual(SpatialContainerResult{ .found = 1 }, index.resolveSpatialContainer(0));
    try std.testing.expectEqual(
        index.subject_entity_indices.len * @sizeOf(u32) + index.edge_offsets.len * @sizeOf(u32) +
            index.edgeCount() * (@sizeOf(u32) + @sizeOf(SemanticEdgeKind)),
        index.retainedBytes(),
    );
}

test "IFC2X3 and IFC4X3 ADD2 produce equivalent semantic edges" {
    try expectParityFixture(.ifc2x3, ifc2x3_parity_fixture);
    try expectParityFixture(.ifc4x3_add2, ifc4x3_parity_fixture);
}
