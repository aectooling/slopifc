//! Model-owned state shared by one geometry preparation pass.
//!
//! The caller chooses the backing allocator, so the same geometry code works
//! with native allocators and wasm linear memory. Nothing in this context is
//! process-global: caches borrow from exactly one immutable IFC model and are
//! released with that model's preparation state.

const std = @import("std");
const builtin = @import("builtin");
const IfcFile = @import("../parser/ifc_file.zig").IfcFile;
const mesh_cache_mod = @import("mesh_cache.zig");
const structural_cache_mod = @import("structural_cache.zig");
const void_graph = @import("void_graph.zig");
const quality = @import("curve_quality.zig");

pub const PreparationContext = struct {
    allocator: std.mem.Allocator,
    openings: void_graph.OpeningsIndex,
    projections: void_graph.Projections = .{},
    map_meshes: mesh_cache_mod.MapMeshCache,
    structural_meshes: structural_cache_mod.StructuralCache = .empty,
    strict_unit_scale: ?f64 = null,
    linear_placement: @import("mapping.zig").LinearPlacementCache = .{},
    /// Fixed at construction. Changing this while retaining cache entries is invalid.
    curve_quality: ?quality.Resolved = null,
    /// Polled while one item is built. The owner of the token then reports the
    /// cancellation: to the walk it looks like an item without a budget.
    /// Shared map masters ignore it, as a cached failure would outlive it.
    cancellation: ?*const std.atomic.Value(u32) = null,

    pub fn init(
        allocator: std.mem.Allocator,
        file: *const IfcFile,
    ) !PreparationContext {
        return initWithCacheBudget(allocator, file, std.math.maxInt(usize));
    }

    pub fn initWithCacheBudget(
        allocator: std.mem.Allocator,
        file: *const IfcFile,
        cache_budget_bytes: usize,
    ) !PreparationContext {
        return initWithQuality(allocator, file, cache_budget_bytes, null);
    }

    pub fn initWithQuality(
        allocator: std.mem.Allocator,
        file: *const IfcFile,
        cache_budget_bytes: usize,
        options: ?quality.Options,
    ) !PreparationContext {
        const resolved: ?quality.Resolved = if (options) |requested| try quality.Resolved.init(file, requested) else null;
        var openings = try void_graph.buildOpeningsIndex(file, allocator);
        errdefer void_graph.deinitOpeningsIndex(&openings, allocator);
        return .{
            .allocator = allocator,
            .openings = openings,
            .projections = try void_graph.Projections.init(file, allocator),
            .curve_quality = resolved,
            .strict_unit_scale = @import("../units.zig").resolveLengthStrict(file),
            .map_meshes = mesh_cache_mod.MapMeshCache.initForFileWithBudget(
                allocator,
                file,
                cache_budget_bytes,
            ),
            .structural_meshes = structural_cache_mod.StructuralCache.initWithBudget(
                allocator,
                cache_budget_bytes,
            ),
        };
    }

    pub fn deinit(self: *PreparationContext) void {
        self.structural_meshes.deinit();
        self.map_meshes.deinit();
        void_graph.deinitOpeningsIndex(&self.openings, self.allocator);
        self.projections.deinit(self.allocator);
        self.* = undefined;
    }
};

/// Allocator used by model preparation when the embedding layer does not
/// provide one explicitly. wasm must retain geometry in linear memory and is
/// built single-threaded; native exporters use libc's thread-safe allocator.
pub fn targetAllocator() std.mem.Allocator {
    return if (builtin.target.cpu.arch.isWasm())
        @import("../wasm/page_heap.zig").allocator
    else
        std.heap.c_allocator;
}

/// Private final-source routing only; never a cached certificate.
pub const SourceMarker = struct {
    kind: enum(u8) { axis_voided, mapped_axis_voided } = .axis_voided,
    mapped_path: ?@import("identity_map_source.zig").Path = null,
    product_id: u64,
    item_id: u64,
    shape_id: u64,
    representation_id: u64,
    analytical: bool,
    group_ordinal: usize,
    geometry_index: u32 = std.math.maxInt(u32),
    entity_index: u32 = std.math.maxInt(u32),
    instance_index: u32 = std.math.maxInt(u32),
};

/// Build-local rare vector. The separate commitment count detects lost records.
pub const SourceMarkers = struct {
    allocator: std.mem.Allocator,
    entries: std.ArrayListUnmanaged(SourceMarker) = .empty,
    committed: usize = 0,

    pub fn deinit(self: *SourceMarkers) void {
        self.entries.deinit(self.allocator);
        self.* = undefined;
    }

    pub fn rollback(self: *SourceMarkers, checkpoint: usize) void {
        self.entries.items.len = checkpoint;
        self.committed = checkpoint;
    }

    pub fn append(self: *SourceMarkers, marker: SourceMarker) error{ OutOfMemory, GeometryTooLarge, IncompleteGeometry }!void {
        if (self.entries.items.len != self.committed) return error.IncompleteGeometry;
        if (self.committed >= std.math.maxInt(u32)) return error.GeometryTooLarge;
        try self.entries.append(self.allocator, marker);
        self.committed += 1;
    }

    pub fn order(self: *SourceMarkers, instances: anytype) error{IncompleteGeometry}!void {
        if (self.committed != self.entries.items.len) return error.IncompleteGeometry;
        if (self.entries.items.len == 0) return;
        std.mem.sortUnstable(SourceMarker, self.entries.items, {}, struct {
            fn less(_: void, a: SourceMarker, b: SourceMarker) bool {
                return a.geometry_index < b.geometry_index or
                    (a.geometry_index == b.geometry_index and a.entity_index < b.entity_index);
            }
        }.less);
        for (self.entries.items, 0..) |*marker, i| {
            if (marker.geometry_index == std.math.maxInt(u32) or marker.entity_index == std.math.maxInt(u32) or
                (i != 0 and marker.geometry_index == self.entries.items[i - 1].geometry_index and
                    marker.entity_index == self.entries.items[i - 1].entity_index)) return error.IncompleteGeometry;
            marker.instance_index = std.math.maxInt(u32);
        }
        // Instance order also includes material and flags. Bind once to that
        // actual order rather than assuming entity order within a shared mesh.
        for (instances, 0..) |instance, index| {
            var low: usize = 0;
            var high = self.entries.items.len;
            while (low < high) {
                const middle = low + (high - low) / 2;
                const marker = self.entries.items[middle];
                if (marker.geometry_index < instance.geometry_index or
                    (marker.geometry_index == instance.geometry_index and marker.entity_index < instance.entity_index))
                    low = middle + 1
                else
                    high = middle;
            }
            if (low == self.entries.items.len) continue;
            const marker = &self.entries.items[low];
            if (marker.geometry_index != instance.geometry_index or marker.entity_index != instance.entity_index) continue;
            if (marker.instance_index != std.math.maxInt(u32) or index >= std.math.maxInt(u32)) return error.IncompleteGeometry;
            marker.instance_index = @intCast(index);
        }
        for (self.entries.items) |marker| if (marker.instance_index == std.math.maxInt(u32)) return error.IncompleteGeometry;
        std.mem.sortUnstable(SourceMarker, self.entries.items, {}, struct {
            fn less(_: void, a: SourceMarker, b: SourceMarker) bool {
                return a.instance_index < b.instance_index;
            }
        }.less);
    }

    pub fn consume(self: *const SourceMarkers, cursor: *usize, instance: usize, geometry: u32, entity: u32, product: u64, item: u64) error{IncompleteGeometry}!?SourceMarker {
        if (self.committed != self.entries.items.len or cursor.* > self.entries.items.len) return error.IncompleteGeometry;
        if (cursor.* == self.entries.items.len) return null;
        const marker = self.entries.items[cursor.*];
        if (marker.instance_index < instance) return error.IncompleteGeometry;
        if (marker.instance_index != instance) return null;
        if (marker.geometry_index != geometry or marker.entity_index != entity or marker.product_id != product or marker.item_id != item) return error.IncompleteGeometry;
        cursor.* += 1;
        return marker;
    }

    pub fn complete(self: *const SourceMarkers, cursor: usize) bool {
        return self.committed == self.entries.items.len and cursor == self.committed;
    }
};
