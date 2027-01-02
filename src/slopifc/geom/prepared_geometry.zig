//! Shared geometry preparation for WASM offsets and native pointer descriptors.
//! The caller owns the result and frees it with the same allocator.
const std = @import("std");
const absolute = @import("faceted_error.zig");
const parser = @import("../parser/parser.zig");
const parser_file = @import("../parser/ifc_file.zig");
const LimitedAllocator = @import("../limited_allocator.zig").LimitedAllocator;
const ReusableScratchAllocator = @import("../reusable_scratch_allocator.zig").ReusableScratchAllocator;
const pure = @import("pure_mesh.zig");
const planar_boolean = @import("planar_boolean.zig");
const geom = @import("geom.zig");
const final_source = @import("final_source_witness.zig");
const SourceMarkers = @import("preparation_context.zig").SourceMarkers;
const mesh_cache = @import("mesh_cache.zig");
const geom_scope = @import("scope.zig");
const mapping = @import("mapping.zig");
const vec = @import("vec.zig");
const render_rounding = @import("render_rounding.zig");
const units = @import("../units.zig");
const curve_quality = @import("curve_quality.zig");
const color_mod = @import("../materials/color.zig");
const material_mod = @import("../materials/material_table.zig");
const unresolved_entity_index = std.math.maxInt(u32);
const builtin = @import("builtin");
const threaded = !builtin.single_threaded;
/// Only for mutexes and conditions, which need no state of their own. An
/// instance of one's own would replace the host's signal handlers.
const io = std.Io.Threaded.global_single_threaded.io();
/// Windows commits all of it. Real models use 0.5 MiB, or 1.4 MiB in a debug build.
const thread_stack_bytes = 4 * 1024 * 1024;
/// Automatic thread count, further limited by the CPU count.
const auto_workers = 8;
/// Fewer products per thread than this do not pay for starting it, so models
/// under twice as many stay on the calling thread. Measured on 63 real files.
const auto_products_per_thread = 32;
// Deterministic work guard; compiled out of production evaluation paths.
pub threadlocal var test_render_evaluations: usize = 0;
pub const prepare_flag_scope_building: u32 = 0x08;
pub const prepare_flag_scope_analytical: u32 = 0x10;
pub const prepare_flag_subtract_openings: u32 = 0x20;
pub const prepare_flag_coordinate_to_origin: u32 = 0x40;
pub const prepare_flag_include_bounds: u32 = 0x80;
pub const prepare_flag_include_normals: u32 = 0x100;
pub const prepare_flag_scope_void: u32 = 0x400;
pub const prepare_flag_crease_normals: u32 = 0x1000;
/// Private to GLB conversion. Never accepted by the public prepare APIs.
pub const glb_mesh_preview: u32 = 0x80000000;

/// Scene frame of a rebased preparation (M6 B1 product refresh). The frame
/// is the bounds reference, in source length units, and the rebase origin, in
/// metres; every instance translation is `(t - reference) * scale - (origin -
/// reference * scale)`. A `fixed` frame replaces the reference the first
/// uploaded group would choose and the origin of the prepared bounds, so a
/// product patch lands in the displayed scene's frame bit for bit. After a
/// preparation the struct holds the frame it used; `captured` is false when
/// no group was uploaded (no reference was chosen).
pub const RenderFrame = struct {
    fixed: bool = false,
    reference: [3]f64 = .{ 0, 0, 0 },
    origin: [3]f64 = .{ 0, 0, 0 },
    captured: bool = false,
};

/// Execution settings leave the prepared triangles unchanged.
pub const Execution = struct {
    /// Threads that walk products; 1 uses the calling thread only, and 0
    /// chooses from the CPU count and the number of products. With more than
    /// one, the caller's allocator must be thread-safe.
    workers: u32 = 1,
    /// Store equal meshes once, however the model expresses them.
    instancing: bool = false,
    /// Keep placement precision for source-backed clashes only.
    clash_translations: bool = false,
};

/// The prepared model's entity rows, behind one concrete interface so each
/// `Implementation` compiles a single preparation body rather than one per
/// caller's lookup type.
pub const EntityIndex = struct {
    context: *const anyopaque,
    vtable: *const VTable,

    const VTable = struct {
        indexOfExpressId: *const fn (*const anyopaque, u64) u32,
        expressIdAt: *const fn (*const anyopaque, u32) u64,
        typeIdAt: *const fn (*const anyopaque, u32) u16,
    };

    /// `lookup` points at any value with these three methods; it must outlive
    /// the returned index.
    pub fn of(lookup: anytype) EntityIndex {
        const Lookup = @typeInfo(@TypeOf(lookup)).pointer.child;
        const erased = struct {
            fn cast(context: *const anyopaque) *const Lookup {
                return @ptrCast(@alignCast(context));
            }
            fn indexOf(context: *const anyopaque, id: u64) u32 {
                return cast(context).*.indexOfExpressId(id);
            }
            fn idAt(context: *const anyopaque, row: u32) u64 {
                return cast(context).*.expressIdAt(row);
            }
            fn typeAt(context: *const anyopaque, row: u32) u16 {
                return cast(context).*.typeIdAt(row);
            }
            const vtable: VTable = .{ .indexOfExpressId = indexOf, .expressIdAt = idAt, .typeIdAt = typeAt };
        };
        return .{ .context = @ptrCast(lookup), .vtable = &erased.vtable };
    }

    pub fn indexOfExpressId(self: EntityIndex, id: u64) u32 {
        return self.vtable.indexOfExpressId(self.context, id);
    }

    pub fn expressIdAt(self: EntityIndex, row: u32) u64 {
        return self.vtable.expressIdAt(self.context, row);
    }

    pub fn typeIdAt(self: EntityIndex, row: u32) u16 {
        return self.vtable.typeIdAt(self.context, row);
    }
};

pub fn Implementation(comptime Span: type, comptime RenderDescriptor: type) type {
    return struct {
        // This limits retained vertex/index capacity and optional clash translations,
        // not total Wasm memory. The old
        // 160 MiB ceiling rejected otherwise valid campus-scale models even when the
        // browser had ample memory. Per-product intermediates have their own tighter
        // guard below, so the retained renderer payload can use a larger allowance.
        const render_data_budget_bytes: usize = 512 * 1024 * 1024;
        const render_chunk_slot_bytes: usize = 4 * 1024 * 1024;
        const render_chunk_payload_bytes: usize = render_chunk_slot_bytes - 64;

        const RenderByteBudget = struct {
            limit_bytes: usize,
            retained_bytes: usize = 0,
            high_water_bytes: usize = 0,
            report: ?*geom.diagnostics.Report = null,

            fn reserve(self: *RenderByteBudget, bytes: usize) bool {
                if (bytes > self.limit_bytes -| self.retained_bytes) {
                    if (self.report) |report| report.fatal(.resource_limit);
                    return false;
                }
                self.retained_bytes += bytes;
                self.high_water_bytes = @max(self.high_water_bytes, self.retained_bytes);
                return true;
            }

            fn release(self: *RenderByteBudget, bytes: usize) void {
                std.debug.assert(bytes <= self.retained_bytes);
                self.retained_bytes -= bytes;
            }
        };

        fn ChunkStorage(comptime T: type) type {
            return struct {
                chunks: [][]T = &.{},
                spans: []Span = &.{},

                pub fn deinit(self: *@This(), abi_allocator: std.mem.Allocator) void {
                    for (self.chunks) |chunk| abi_allocator.free(chunk);
                    abi_allocator.free(self.chunks);
                    abi_allocator.free(self.spans);
                    self.* = .{};
                }
            };
        }

        fn ChunkedRenderList(comptime T: type) type {
            return struct {
                chunks: std.ArrayListUnmanaged([]T) = .empty,
                used: std.ArrayListUnmanaged(u32) = .empty,
                total_len: usize = 0,
                budget: *RenderByteBudget,
                abi_allocator: std.mem.Allocator,
                chunk_bytes: usize = render_chunk_payload_bytes,

                const Self = @This();
                const Reservation = struct {
                    chunk_index: u32,
                    offset: u32,
                    items: []T,
                };

                fn init(abi_allocator: std.mem.Allocator, budget: *RenderByteBudget) Self {
                    return .{ .budget = budget, .abi_allocator = abi_allocator };
                }

                fn reserve(self: *Self, count: usize) RenderBuildError!Reservation {
                    const abi_allocator = self.abi_allocator;
                    if (count > std.math.maxInt(u32) or
                        self.total_len > std.math.maxInt(u32) - count)
                        return error.GeometryTooLarge;

                    if (self.chunks.items.len != 0) {
                        const last = self.chunks.items.len - 1;
                        const used: usize = self.used.items[last];
                        const chunk = self.chunks.items[last];
                        if (count <= chunk.len - used) {
                            self.used.items[last] = @intCast(used + count);
                            self.total_len += count;
                            return .{
                                .chunk_index = @intCast(last),
                                .offset = @intCast(used),
                                .items = chunk[used..][0..count],
                            };
                        }
                    }

                    const default_elements = self.chunk_bytes / @sizeOf(T);
                    const capacity = @max(default_elements, count);
                    const byte_capacity = std.math.mul(usize, capacity, @sizeOf(T)) catch
                        return error.GeometryTooLarge;
                    if (!self.budget.reserve(byte_capacity)) return error.GeometryTooLarge;
                    const chunk = abi_allocator.alloc(T, capacity) catch {
                        self.budget.release(byte_capacity);
                        return error.OutOfMemory;
                    };
                    errdefer {
                        abi_allocator.free(chunk);
                        self.budget.release(byte_capacity);
                    }
                    self.chunks.append(abi_allocator, chunk) catch return error.OutOfMemory;
                    errdefer _ = self.chunks.pop();
                    self.used.append(abi_allocator, @intCast(count)) catch return error.OutOfMemory;
                    self.total_len += count;
                    return .{
                        .chunk_index = @intCast(self.chunks.items.len - 1),
                        .offset = 0,
                        .items = chunk[0..count],
                    };
                }

                fn intoStorage(self: *Self) RenderBuildError!ChunkStorage(T) {
                    const abi_allocator = self.abi_allocator;
                    const chunks = self.chunks.toOwnedSlice(abi_allocator) catch
                        return error.OutOfMemory;
                    errdefer {
                        for (chunks) |chunk| abi_allocator.free(chunk);
                        abi_allocator.free(chunks);
                    }
                    const spans = abi_allocator.alloc(Span, chunks.len) catch
                        return error.OutOfMemory;
                    errdefer abi_allocator.free(spans);
                    for (chunks, self.used.items, spans) |chunk, used, *span| {
                        span.* = Span.ofSlice(T, chunk[0..used]);
                    }
                    self.used.deinit(abi_allocator);
                    self.* = init(abi_allocator, self.budget);
                    return .{ .chunks = chunks, .spans = spans };
                }

                const Checkpoint = struct { chunks: usize, last_used: u32, total_len: usize };

                fn checkpoint(self: *const Self) Checkpoint {
                    const chunks = self.chunks.items.len;
                    return .{ .chunks = chunks, .last_used = if (chunks == 0) 0 else self.used.items[chunks - 1], .total_len = self.total_len };
                }

                /// Discard reservations made after `point`, freeing chunks it
                /// did not have and releasing their budget.
                fn rewind(self: *Self, point: Checkpoint) void {
                    while (self.chunks.items.len > point.chunks) {
                        const chunk = self.chunks.pop().?;
                        _ = self.used.pop();
                        self.budget.release(chunk.len * @sizeOf(T));
                        self.abi_allocator.free(chunk);
                    }
                    if (point.chunks != 0) self.used.items[point.chunks - 1] = point.last_used;
                    self.total_len = point.total_len;
                }

                /// Keep compacted prefixes and free chunks left empty.
                fn retainUsed(self: *Self, used: []const usize, chunk_remap: []u32) void {
                    var kept: usize = 0;
                    self.total_len = 0;
                    for (self.chunks.items, used, chunk_remap) |chunk, count, *remap| {
                        if (count == 0) {
                            self.budget.release(chunk.len * @sizeOf(T));
                            self.abi_allocator.free(chunk);
                            remap.* = std.math.maxInt(u32);
                            continue;
                        }
                        self.chunks.items[kept] = chunk;
                        self.used.items[kept] = @intCast(count);
                        self.total_len += count;
                        remap.* = @intCast(kept);
                        kept += 1;
                    }
                    self.chunks.shrinkRetainingCapacity(kept);
                    self.used.shrinkRetainingCapacity(kept);
                }

                fn deinit(self: *Self) void {
                    const abi_allocator = self.abi_allocator;
                    for (self.chunks.items) |chunk| {
                        self.budget.release(chunk.len * @sizeOf(T));
                        abi_allocator.free(chunk);
                    }
                    self.chunks.deinit(abi_allocator);
                    self.used.deinit(abi_allocator);
                    self.* = init(abi_allocator, self.budget);
                }
            };
        }

        pub const RenderStorage = struct {
            vertex_chunks: ChunkStorage(f32) = .{},
            index_chunks: ChunkStorage(u32) = .{},
            geometry_vertex_chunk_indices: []u32 = &.{},
            geometry_index_chunk_indices: []u32 = &.{},
            geometry_vertex_offsets: []u32 = &.{},
            geometry_vertex_counts: []u32 = &.{},
            geometry_index_offsets: []u32 = &.{},
            geometry_index_counts: []u32 = &.{},
            geometry_bounds: []f32 = &.{},
            geometry_representation_item_ids: []u64 = &.{},
            /// GLB only, one entry per geometry when a preview was requested.
            preview_source_triangles: []u32 = &.{},
            instance_geometry_indices: []u32 = &.{},
            instance_material_indices: []u32 = &.{},
            instance_entity_indices: []u32 = &.{},
            entity_express_ids: []u64 = &.{},
            entity_type_ids: []u16 = &.{},
            instance_matrices: []f32 = &.{},
            /// Optional XYZ triples in the instance matrix frame, outside the render ABI.
            clash_translations: []f64 = &.{},
            instance_flags: []u8 = &.{},
            batch_geometry_indices: []u32 = &.{},
            batch_material_indices: []u32 = &.{},
            batch_instance_offsets: []u32 = &.{},
            batch_instance_counts: []u32 = &.{},
            batch_flags: []u8 = &.{},
            material_rgba: []f32 = &.{},
            material_name_data: []u8 = &.{},
            material_name_offsets: []u32 = &.{},
            model_origin: []f64 = &.{},
            world_from_model: []f64 = &.{},
            model_bounds: []f32 = &.{},

            pub fn deinit(self: *RenderStorage, abi_allocator: std.mem.Allocator) void {
                self.vertex_chunks.deinit(abi_allocator);
                self.index_chunks.deinit(abi_allocator);
                inline for (@typeInfo(RenderStorage).@"struct".field_names) |field_name| {
                    const Field = @TypeOf(@field(self, field_name));
                    if (Field != ChunkStorage(f32) and Field != ChunkStorage(u32)) {
                        abi_allocator.free(@field(self, field_name));
                    }
                }
                self.* = .{};
            }
        };

        pub const Result = struct {
            render_storage: RenderStorage = .{},
            render: RenderDescriptor = .{},
            prepare_scratch_high_water_bytes: usize = 0,
            shared_cache_retained_bytes: usize = 0,
            shared_cache_hits: usize = 0,
            shared_cache_misses: usize = 0,
            shared_cache_evictions: usize = 0,
            render_data_bytes: usize = 0,
            render_capacity_bytes: usize = 0,
            products: geom.diagnostics.Coverage = .{},

            pub fn setProducts(self: *Result, products: geom.diagnostics.Coverage) void {
                self.products = products;
                if (@hasField(RenderDescriptor, "products_with_body")) {
                    self.render.products_with_body = products.with_body;
                    self.render.products_emitted = products.emitted;
                    self.render.products_left_out = products.left_out;
                }
            }
        };
        pub const BuildError = geom.Error || error{ Parse, InvalidOptions };
        const RenderBuildError = BuildError || error{Cancelled};

        // The benchmark's largest product reaches 92.09 MiB while retaining exact
        // geometry output. Keep a small guard band without allowing unbounded growth.
        const product_scratch_budget_bytes: usize = 96 * 1024 * 1024;
        // Leave allocator bookkeeping outside the common 4 MiB WASM size class.
        const product_scratch_chunk_bytes: usize = 4 * 1024 * 1024 - 64;
        // Boolean subtraction can multiply a product mesh several times before the
        // final result becomes small again. Bound those intermediate mesh buffers per
        // product so one pathological opening degrades locally instead of exhausting
        // the worker's entire wasm32 address space.
        const product_mesh_budget_bytes: usize = 128 * 1024 * 1024;
        const shared_geometry_cache_budget_bytes = mesh_cache.defaultBudgetBytes;

        fn initScratch(allocator: std.mem.Allocator) ReusableScratchAllocator {
            return if (threaded)
                .initInTwo(allocator, product_scratch_budget_bytes, product_scratch_chunk_bytes)
            else
                .init(allocator, product_scratch_budget_bytes, product_scratch_chunk_bytes);
        }

        const TempInstance = struct {
            mapped_style: bool = false,
            double_sided_surface: bool = false,
            geometry_index: u32,
            material_index: u32,
            entity_index: u32,
            matrix: mapping.Mat4,
            flags: u8,
            walked: WalkedProduct,
            location: geom.diagnostics.Location,
            deferred_render: bool = false,
            // Source (or completed mesh for unmeasured paths) -> shared SI upload.
            // Scaling can amplify the same local error differently for every copy.
            // Shared geometry must never supply another occurrence's bound.
            render_upload_error: absolute.Bound = .{ 0, 0, 0 },

            fn lessThan(_: void, a: TempInstance, b: TempInstance) bool {
                if (a.geometry_index != b.geometry_index) return a.geometry_index < b.geometry_index;
                // FaceGroup must see a single palette run even when mapped
                // overrides interleave by material, flags or entity.
                if (a.mapped_style != b.mapped_style) return !a.mapped_style;
                if (a.material_index != b.material_index) return a.material_index < b.material_index;
                if (a.flags != b.flags) return a.flags < b.flags;
                return a.entity_index < b.entity_index;
            }
        };

        /// A product's walk outcome, kept so a later exclusion can recount it.
        const WalkedProduct = struct {
            outcome: geom.diagnostics.Outcome,
            exported: bool,
            summary: geom.diagnostics.Summary,
        };

        const WalkCounts = struct {
            products: [@typeInfo(geom.diagnostics.Outcome).@"enum".field_names.len]u64,
            exported: u64,

            fn of(report: *const geom.diagnostics.Report) WalkCounts {
                return .{ .products = report.counts.products, .exported = report.counts.exported_products };
            }

            /// Render preparation walks one product at a time, so exactly one
            /// outcome changed unless the product was not counted.
            fn since(self: WalkCounts, report: *const geom.diagnostics.Report, product_id: u64) WalkedProduct {
                var outcome: geom.diagnostics.Outcome = .failed;
                for (std.enums.values(geom.diagnostics.Outcome)) |candidate| {
                    if (report.counts.products[@backingInt(candidate)] != self.products[@backingInt(candidate)]) {
                        outcome = candidate;
                        break;
                    }
                }
                return .{ .outcome = outcome, .exported = report.counts.exported_products != self.exported, .summary = if (report.last_product_id == product_id) report.last_summary else .{} };
            }
        };

        // Walks products in row order for one consumer: `peek` selects the
        // next product, `take` commits it and `done` lets go of it. Threads
        // walk ahead in short runs of consecutive products. Each product keeps
        // its own limits, report, markers and measurements, and each thread its
        // own memory, so an outcome does not depend on who walked the product or
        // when. With no threads the consumer walks every product.
        const Walker = struct {
            const run_len = 8;
            /// Runs per thread that may be walked or waiting at a time.
            const window = 4;

            const Walked = struct {
                mesh: LimitedAllocator = undefined,
                report: geom.diagnostics.Report = .{},
                records: []geom.diagnostics.Record = &.{},
                // A product with many different warped solids can exceed the
                // fixed cause catalog. Grow only that worker slot, on demand.
                extended: std.ArrayListUnmanaged(geom.diagnostics.Record) = .empty,
                record_limit: usize = 0,
                record_oom: bool = false,
                markers: SourceMarkers,
                measurements: absolute.Groups,
                headers: std.ArrayListUnmanaged(geom.ItemMesh) = .empty,
                masters: mesh_cache.Masters.Held = .empty,
                result: geom.Error!?[]geom.ItemMesh = null,

                fn init(allocator: std.mem.Allocator) Walked {
                    return .{ .markers = .{ .allocator = allocator }, .measurements = .{ .allocator = allocator } };
                }

                fn extendRecords(raw: *anyopaque, _: geom.diagnostics.Record) void {
                    const self: *Walked = @ptrCast(@alignCast(raw));
                    const used = self.report.stored_count;
                    if (used < self.report.records.len or used >= self.record_limit or self.record_oom) return;
                    const size = @min(self.record_limit, used *| 2);
                    self.extended.ensureTotalCapacityPrecise(self.measurements.allocator, size) catch {
                        self.record_oom = true;
                        return;
                    };
                    if (self.extended.items.len == 0) self.extended.appendSliceAssumeCapacity(self.records);
                    self.extended.items.len = size;
                    self.report.records = self.extended.items;
                }

                fn discard(self: *Walked) void {
                    if (self.result catch null) |groups| for (groups) |*group| group.mesh.deinit();
                    self.result = null;
                    mesh_cache.Masters.release(&self.masters);
                }

                // Only the group headers live in the reusable walk arena.
                // Keep their meshes and any borrowed masters in this slot.
                fn retainHeaders(self: *Walked, groups: []geom.ItemMesh) error{OutOfMemory}!void {
                    self.headers.clearRetainingCapacity();
                    try self.headers.appendSlice(self.measurements.allocator, groups);
                    self.result = self.headers.items;
                }

                fn bytes(self: *const Walked) usize {
                    var total: usize = 0;
                    if (self.result catch null) |groups| for (groups) |group| {
                        total += group.mesh.ownBytes();
                    };
                    var masters = self.masters.valueIterator();
                    while (masters.next()) |master| total += master.mesh.ownBytes();
                    return total;
                }

                /// Return everything a thread allocated for this product.
                fn forget(self: *Walked) void {
                    self.discard();
                    self.extended.deinit(self.measurements.allocator);
                    self.masters.clearAndFree(self.measurements.allocator);
                    self.markers.entries.clearAndFree(self.markers.allocator);
                    self.headers.clearAndFree(self.measurements.allocator);
                    self.measurements.values.clearAndFree(self.measurements.allocator);
                }
            };

            const Slot = struct { ready: bool = false, items: []Walked, bytes: usize = 0 };

            /// Memory of one walk at a time, whatever other threads do.
            const Scratch = struct {
                arena: *ReusableScratchAllocator,
                masters: mesh_cache.Masters,

                fn init(self: *const Walker, arena: *ReusableScratchAllocator) Scratch {
                    // Keep only a quarter of the usual first chunk per worker.
                    const masters = arena.smallerSibling(arena.chunk_bytes / 4);
                    return .{ .arena = arena, .masters = .{ .arena = masters, .meshes = self.shared } };
                }
            };

            a: std.mem.Allocator,
            /// Scratch, meshes and lists of the threads.
            shared: std.mem.Allocator,
            file: *parser.IfcFile,
            prep: *geom.PreparationContext,
            options: geom.ConvertGeomOptions,
            mode: geom.diagnostics.Mode,
            record_limit: usize,
            extrusions: ?*pure.ExtrudeCache,
            cancellation: ?*const std.atomic.Value(u32),
            own: Walked,
            current: *Walked = undefined,
            pending_row: ?usize = null,

            threads: []std.Thread = &.{},
            started: usize = 0,
            rows: []u32 = &.{},
            slots: []Slot = &.{},
            items: []Walked = &.{},
            records: []geom.diagnostics.Record = &.{},
            /// The consumer's.
            scratch: Scratch = undefined,
            cursor: usize = 0,

            /// Guards the fields below and every slot's `ready`.
            mutex: std.Io.Mutex = .init,
            room: std.Io.Condition = .init,
            filled: std.Io.Condition = .init,
            claimed: usize = 0,
            consumed: usize = 0,
            /// Held by finished products. A thread starts no other while this is
            /// over the scratch limit, except in the run the consumer needs next.
            ahead_bytes: usize = 0,
            /// Also skips the rest of a run.
            stop: std.atomic.Value(bool) = .init(false),

            fn create(shared: std.mem.Allocator, file: *parser.IfcFile, opts: geom.ConvertGeomOptions, report: *const geom.diagnostics.Report, cancellation: ?*const std.atomic.Value(u32), context: BuildContext) error{OutOfMemory}!*Walker {
                const a = if (context.stream != null) shared else context.preparation.allocator;
                const self = try a.create(Walker);
                errdefer a.destroy(self);
                const per_product: usize = if (report.capture_details or report.record_observer != null) geom.diagnostics.key_count else 0;
                self.* = .{
                    .a = a,
                    .shared = shared,
                    .file = file,
                    .prep = context.preparation,
                    .options = opts,
                    .mode = report.mode,
                    .record_limit = if (report.record_observer != null) std.math.maxInt(usize) else report.records.len,
                    .extrusions = pure.extrude_cache,
                    .cancellation = cancellation,
                    .own = .init(shared),
                };
                self.own.records = try a.alloc(geom.diagnostics.Record, per_product);
                self.scratch = .init(self, context.product_scratch);
                // Without memory for them, the consumer does the same work alone.
                self.start(context, per_product) catch self.stopThreads();
                return self;
            }

            fn start(self: *Walker, context: BuildContext, per_product: usize) !void {
                // A live projection resolves records through a binding of the
                // calling thread, into state that is not shared.
                if (parser_file.currentLive() != null) return;
                var wanted: usize = context.execution.workers;
                if (wanted == 1) return;
                if (wanted == 0) wanted = @min(std.Thread.getCpuCount() catch 1, auto_workers);
                if (wanted < 2) return;

                const a = self.a;
                var filter = geom_scope.ProductFilter.init(self.file, self.options);
                var rows: std.ArrayListUnmanaged(u32) = .empty;
                defer rows.deinit(a);
                for (0..self.file.instanceCount()) |row| {
                    if (context.selection) |selected| if (!selected.contains(self.file.ids.items[row])) continue;
                    if (filter.matchesAt(row)) try rows.append(a, @intCast(row));
                }
                if (context.execution.workers == 0) wanted = @min(wanted, rows.items.len / auto_products_per_thread);
                const count = @min(wanted, @divCeil(rows.items.len, run_len));
                if (count < 2) return;

                self.rows = try rows.toOwnedSlice(a);
                self.threads = try a.alloc(std.Thread, count);
                self.slots = try a.alloc(Slot, count * window);
                self.items = try a.alloc(Walked, self.slots.len * run_len);
                for (self.items) |*item| item.* = .init(self.shared);
                self.records = try a.alloc(geom.diagnostics.Record, self.items.len * per_product);
                for (self.items, 0..) |*item, i| item.records = self.records[i * per_product ..][0..per_product];
                for (self.slots, 0..) |*slot, i| slot.* = .{ .items = self.items[i * run_len ..][0..run_len] };
                for (self.threads) |*thread| {
                    thread.* = std.Thread.spawn(.{ .stack_size = thread_stack_bytes }, run, .{self}) catch break;
                    self.started += 1;
                }
                if (self.started == 0) return error.OutOfMemory;
            }

            fn cancelled(self: *const Walker) bool {
                return if (self.cancellation) |token| token.load(.acquire) != 0 else false;
            }

            fn walk(self: *Walker, item: *Walked, scratch: *Scratch, backing_limit: ?*bool, row: usize) void {
                const arena = scratch.arena;
                arena.restart();
                scratch.masters.begin(&item.masters);
                item.mesh = LimitedAllocator.init(self.shared, product_mesh_budget_bytes);
                item.report = .{ .mode = self.mode, .capture_details = item.records.len != 0, .records = if (item.extended.items.len != 0) item.extended.items else item.records };
                item.record_oom = false;
                item.record_limit = self.record_limit;
                if (item.records.len != 0 and item.report.records.len < self.record_limit)
                    item.report.record_observer = .{ .context = item, .notify = Walked.extendRecords };
                item.markers.rollback(0);
                clearProductLimits(arena, &item.mesh, backing_limit);
                var opts = self.options;
                opts.diagnostics = &item.report;
                opts.internal_product_limit_flags = .{ &arena.last_failure_was_limit, &item.mesh.last_failure_was_limit, backing_limit, &scratch.masters.arena.last_failure_was_limit };
                opts.internal_masters = &scratch.masters;
                item.result = geom.walkElementGroupedForRenderMeasured(self.prep, self.file, arena.allocator(), item.mesh.allocator(), self.file.instanceAt(row), opts, &item.markers, &item.measurements) catch |err| limited: {
                    if (err == error.OutOfMemory and opts.productLimitHit() and item.report.failure != .out_of_memory) {
                        item.report.fatal(.resource_limit);
                        break :limited error.GeometryTooLarge;
                    }
                    break :limited err;
                };
            }

            fn run(self: *Walker) void {
                pure.extrude_cache = self.extrusions;
                planar_boolean.cancellation = self.cancellation;
                var precisions: geom.item_precision.Scope = .{ .allocator = self.shared, .file = self.file, .selector = self.options.internal_representation };
                precisions.enter();
                defer precisions.leave();
                var arena = self.scratch.arena.sibling();
                defer arena.deinit();
                var scratch: Scratch = .init(self, &arena);
                defer scratch.masters.arena.deinit();
                self.mutex.lockUncancelable(io);
                defer self.mutex.unlock(io);
                while (!self.stop.load(.monotonic) and self.claimed * run_len < self.rows.len) {
                    if (self.claimed - self.consumed == self.slots.len or self.tooFarAhead(self.claimed)) {
                        self.room.waitUncancelable(io, &self.mutex);
                        continue;
                    }
                    const index = self.claimed;
                    const slot = &self.slots[index % self.slots.len];
                    self.claimed += 1;
                    slot.bytes = 0;
                    for (self.rows[index * run_len ..][0..@min(run_len, self.rows.len - index * run_len)], 0..) |row, i| {
                        while (self.tooFarAhead(index) and !self.stop.load(.monotonic)) self.room.waitUncancelable(io, &self.mutex);
                        if (self.stop.load(.monotonic) or self.cancelled()) break;
                        const item = &slot.items[i];
                        self.mutex.unlock(io);
                        self.walkAhead(item, &scratch, row);
                        const bytes = item.bytes();
                        self.mutex.lockUncancelable(io);
                        slot.bytes += bytes;
                        self.ahead_bytes += bytes;
                    }
                    slot.ready = true;
                    self.filled.signal(io);
                }
            }

            /// The mutex is held. The consumer's next run is always claimed or
            /// free to claim, and never waits: so it cannot wait for ever.
            fn tooFarAhead(self: *const Walker, index: usize) bool {
                return index != self.consumed and self.ahead_bytes > self.scratch.arena.limit_bytes;
            }

            fn walkAhead(self: *Walker, item: *Walked, scratch: *Scratch, row: usize) void {
                self.walk(item, scratch, null, row);
                const groups = (item.result catch null) orelse return mesh_cache.Masters.release(&item.masters);
                item.retainHeaders(groups) catch |err| {
                    item.discard();
                    item.result = err;
                };
            }

            /// Do not publish the walk's report or source obligations until
            /// this batch accepts the product. Errors are consumed by take.
            fn peek(self: *Walker, row: usize, backing_limit: ?*bool) error{Cancelled}!?[]geom.ItemMesh {
                if (self.pending_row) |pending| {
                    std.debug.assert(pending == row);
                    self.pending_row = null;
                    return self.current.result catch unreachable;
                }
                self.current = &self.own;
                if (self.started != 0) {
                    const slot = &self.slots[(self.cursor / run_len) % self.slots.len];
                    if (self.cursor % run_len == 0) {
                        self.mutex.lockUncancelable(io);
                        defer self.mutex.unlock(io);
                        while (!slot.ready) self.filled.waitUncancelable(io, &self.mutex);
                    }
                    std.debug.assert(self.rows[self.cursor] == row);
                    self.current = &slot.items[self.cursor % run_len];
                }
                if (self.cancelled()) return error.Cancelled;
                if (self.started == 0) self.walk(&self.own, &self.scratch, backing_limit, row);
                if (self.current.record_oom) return null;
                return self.current.result catch null;
            }

            /// Leave the worker cursor on this slot. The calling thread also
            /// needs its headers to survive the current batch's final checks.
            fn postpone(self: *Walker, row: usize, groups: []geom.ItemMesh) error{OutOfMemory}!void {
                if (self.started == 0) try self.own.retainHeaders(groups);
                self.pending_row = row;
            }

            /// The next product's meshes, which the caller frees before `done`.
            fn take(self: *Walker, markers: *SourceMarkers, report: *geom.diagnostics.Report, id: u64) RenderBuildError!?[]geom.ItemMesh {
                const item = self.current;
                errdefer item.discard();
                if (self.cancelled()) return error.Cancelled;
                if (item.record_oom) {
                    report.fatal(.out_of_memory);
                    return error.OutOfMemory;
                }
                const walked = (WalkCounts{ .products = @splat(0), .exported = 0 }).since(&item.report, id);
                report.absorb(&item.report, item.report.details(), id, walked.outcome, walked.exported);
                const groups = try item.result;
                for (item.markers.entries.items) |marker| try markers.append(marker);
                item.result = null;
                return groups;
            }

            fn done(self: *Walker) void {
                mesh_cache.Masters.release(&self.current.masters);
                if (self.started == 0) return;
                self.cursor += 1;
                if (self.cursor % run_len != 0) return;
                self.mutex.lockUncancelable(io);
                const slot = &self.slots[self.consumed % self.slots.len];
                slot.ready = false;
                self.ahead_bytes -= slot.bytes;
                self.consumed += 1;
                self.mutex.unlock(io);
                self.room.broadcast(io);
            }

            fn stopThreads(self: *Walker) void {
                if (self.started != 0) {
                    self.mutex.lockUncancelable(io);
                    self.stop.store(true, .monotonic);
                    self.mutex.unlock(io);
                    self.room.broadcast(io);
                    for (self.threads[0..self.started]) |thread| thread.join();
                }
                self.started = 0;
                for (self.items) |*item| item.forget();
                self.a.free(self.records);
                self.a.free(self.items);
                self.a.free(self.slots);
                self.a.free(self.threads);
                self.a.free(self.rows);
                self.records = &.{};
                self.items = &.{};
                self.slots = &.{};
                self.threads = &.{};
                self.rows = &.{};
            }

            fn destroy(self: *Walker) void {
                self.stopThreads();
                self.own.forget();
                self.scratch.masters.arena.deinit();
                self.a.free(self.own.records);
                self.a.destroy(self);
            }
        };

        /// State of the walk that a batch iterator keeps between its batches,
        /// so threads can walk ahead of the batch being filled.
        pub const Stream = struct {
            walker: ?*Walker = null,
            /// Live projections keep their existing byte boundaries.
            spatial_batches: bool = true,
            /// Memory of all threads and the mesh cache.
            shared: std.mem.Allocator,

            /// Must run before the preparation context or the caps go away.
            pub fn close(self: *Stream) void {
                if (self.walker) |walker| walker.destroy();
                self.walker = null;
            }
        };

        const ProductBounds = struct {
            entity_index: u32,
            bounds: [6]f64,
            primary: bool,
        };

        const empty_bounds = [6]f64{
            std.math.inf(f64),
            std.math.inf(f64),
            std.math.inf(f64),
            -std.math.inf(f64),
            -std.math.inf(f64),
            -std.math.inf(f64),
        };

        /// Product-local failures that best effort excludes. Allocation failure,
        /// cancellation and whole-result ABI limits are returned directly.
        fn failureReason(err: anyerror) geom.diagnostics.Reason {
            return switch (err) {
                error.OutOfMemory => .out_of_memory,
                error.GeometryTooLarge => .resource_limit,
                error.Cancelled => .cancelled,
                else => .invalid_geometry,
            };
        }

        const PrecisionUndo = struct {
            geometry: u32,
            value: RenderPrecision,
        };

        /// A shared upload inserted by the product being uploaded.
        const SharedInsert = union(enum) {
            shared: SharedGeometryKey,
            reference: SharedGeometryKey,
            structural: usize,
        };

        /// Per-product limit flags describe one product operation only.
        fn clearProductLimits(scratch: *ReusableScratchAllocator, mesh: *LimitedAllocator, backing: ?*bool) void {
            scratch.last_failure_was_limit = false;
            mesh.last_failure_was_limit = false;
            if (backing) |flag| flag.* = false;
        }

        /// Middle of the `primary` products in the fullest cube of this width, or
        /// null if it holds them all. Cubes overlap by half, and an equal count
        /// goes to the lowest, so the order of products does not matter.
        fn densestCentre(allocator: std.mem.Allocator, products: []const ProductBounds, primary: bool, bounds: [6]f64, width: f64) error{OutOfMemory}!?[3]f64 {
            const Cube = [3]i64;
            const of = struct {
                fn cell(product: [6]f64, low: [6]f64, size: f64) Cube {
                    var at: Cube = undefined;
                    for (&at, 0..) |*value, axis| {
                        const middle = product[axis] * 0.5 + product[axis + 3] * 0.5 - low[axis];
                        value.* = @intFromFloat(@min(middle / size, 0x1p60));
                    }
                    return at;
                }
            };
            var counts: std.AutoHashMapUnmanaged(Cube, usize) = .empty;
            defer counts.deinit(allocator);
            var fullest: Cube = undefined;
            var most: usize = 0;
            var total: usize = 0;
            for (products) |product| {
                if (product.primary != primary) continue;
                total += 1;
                const last = of.cell(product.bounds, bounds, width / 2);
                for (0..8) |corner| {
                    var cube = last;
                    for (&cube, 0..) |*value, axis| value.* -= @intCast(corner >> @intCast(axis) & 1);
                    const entry = try counts.getOrPutValue(allocator, cube, 0);
                    entry.value_ptr.* += 1;
                    if (entry.value_ptr.* < most or (entry.value_ptr.* == most and std.mem.order(i64, &cube, &fullest) != .lt)) continue;
                    most = entry.value_ptr.*;
                    fullest = cube;
                }
            }
            if (most == total) return null;
            var middle = empty_bounds;
            for (products) |product| {
                if (product.primary != primary) continue;
                const at = of.cell(product.bounds, bounds, width / 2);
                for (at, fullest) |value, first| {
                    if (value != first and value != first + 1) break;
                } else {
                    updateBounds(&middle, product.bounds[0..3].*);
                    updateBounds(&middle, product.bounds[3..6].*);
                }
            }
            var centre: [3]f64 = undefined;
            for (&centre, 0..) |*value, axis| value.* = middle[axis] * 0.5 + middle[axis + 3] * 0.5;
            return centre;
        }

        const Exclusion = struct {
            location: geom.diagnostics.Location,
            reason: geom.diagnostics.Reason,
            detail: geom.diagnostics.Detail,
            walked: WalkedProduct,
        };

        fn noteExclusion(allocator: std.mem.Allocator, excluded: *std.AutoArrayHashMapUnmanaged(u32, Exclusion), instance: TempInstance, reason: geom.diagnostics.Reason, detail: geom.diagnostics.Detail) error{OutOfMemory}!void {
            const entry = try excluded.getOrPut(allocator, instance.entity_index);
            if (!entry.found_existing) entry.value_ptr.* = .{ .location = instance.location, .reason = reason, .detail = detail, .walked = instance.walked };
        }

        /// Keep only materials a retained instance uses, in their original
        /// order, so instance order and batch grouping are unchanged.
        fn compactMaterials(allocator: std.mem.Allocator, instances: []TempInstance, materials: *material_mod.MaterialTable) error{OutOfMemory}!void {
            const unused = std.math.maxInt(u32);
            const remap = try allocator.alloc(u32, materials.list.items.len);
            defer allocator.free(remap);
            @memset(remap, unused);
            for (instances) |instance| remap[instance.material_index] = 0;
            var kept: u32 = 0;
            for (remap, 0..) |*slot, index| {
                if (slot.* == unused) continue;
                materials.list.items[kept] = materials.list.items[index];
                slot.* = kept;
                kept += 1;
            }
            materials.list.shrinkRetainingCapacity(kept);
            for (instances) |*instance| instance.material_index = remap[instance.material_index];
        }

        const GeometryColumns = struct {
            vertex_chunk_indices: *std.ArrayListUnmanaged(u32),
            index_chunk_indices: *std.ArrayListUnmanaged(u32),
            vertex_offsets: *std.ArrayListUnmanaged(u32),
            vertex_counts: *std.ArrayListUnmanaged(u32),
            index_offsets: *std.ArrayListUnmanaged(u32),
            index_counts: *std.ArrayListUnmanaged(u32),
            bounds: *std.ArrayListUnmanaged(f32),
            item_ids: *std.ArrayListUnmanaged(u64),
        };

        // Intern equal GLB uploads as soon as their SI positions and topology
        // are known. Each item still owns its precision, diagnostics, face map
        // and material row. The ranges stay immutable through placement checks.
        const Uploads = struct {
            candidates: std.AutoHashMapUnmanaged(u64, u32) = .empty,
            shared: bool = false,

            fn reuse(self: *Uploads, a: std.mem.Allocator, vertices: *ChunkedRenderList(f32), indices: *ChunkedRenderList(u32), columns: GeometryColumns, g: u32) !bool {
                const count = columns.vertex_counts.items[g];
                const length = columns.index_counts.items[g];
                if (length < 3 * 64) return false;
                const base = columns.vertex_offsets.items[g];
                const size = @as(usize, count) * 3;
                const fields = vertices.chunks.items[columns.vertex_chunk_indices.items[g]][3 * @as(usize, base) ..][0..size];
                const bytes = std.mem.sliceAsBytes(fields);
                const entry = try self.candidates.getOrPut(a, std.hash.Wyhash.hash(length, bytes));
                if (!entry.found_existing) {
                    entry.value_ptr.* = g;
                    return false;
                }
                const prev = entry.value_ptr.*;
                if (columns.vertex_counts.items[prev] != count or columns.index_counts.items[prev] != length) return false;
                const other = columns.vertex_offsets.items[prev];
                const existing = vertices.chunks.items[columns.vertex_chunk_indices.items[prev]][3 * @as(usize, other) ..][0..size];
                if (!std.mem.eql(u8, bytes, std.mem.sliceAsBytes(existing))) return false;
                const left = indices.chunks.items[columns.index_chunk_indices.items[prev]][columns.index_offsets.items[prev]..][0..length];
                const right = indices.chunks.items[columns.index_chunk_indices.items[g]][columns.index_offsets.items[g]..][0..length];
                for (left, right) |x, y| if (x - other != y - base) return false;
                inline for (.{ "vertex_chunk_indices", "index_chunk_indices", "vertex_offsets", "index_offsets" }) |name| {
                    const values = @field(columns, name).items;
                    values[g] = values[prev];
                }
                self.shared = true;
                return true;
            }
        };

        /// Release each xyz chunk before reserving its shaded replacement.
        fn stagePositions(allocator: std.mem.Allocator, scratch: *ReusableScratchAllocator, vertices: *ChunkedRenderList(f32), chunk: usize, cancellation: ?*const std.atomic.Value(u32)) RenderBuildError![]const f32 {
            const original = vertices.chunks.items[chunk];
            scratch.restart();
            if (cancellation) |token| if (token.load(.monotonic) != 0) return error.Cancelled;
            const positions = try scratch.allocator().dupe(f32, original[0..vertices.used.items[chunk]]);
            vertices.budget.release(original.len * @sizeOf(f32));
            allocator.free(original);
            vertices.chunks.items[chunk] = &.{};
            return positions;
        }

        /// Shade the meshes of one input chunk on several threads, into the same
        /// places with the same bits as `shadeCreases` does alone. Returns false
        /// with nothing changed if the chunk is small. The arena grows no more
        /// than it does for one mesh at a time.
        const crease = @import("crease_normals.zig");

        fn shadeChunk(pool: *crease.Batch.Pool, allocator: std.mem.Allocator, scratch: *ReusableScratchAllocator, vertices: *ChunkedRenderList(f32), output: *ChunkedRenderList(f32), indices: *ChunkedRenderList(u32), columns: GeometryColumns, src_chunks: []const u32, target: usize, instancing: bool, threads: usize, cancellation: ?*const std.atomic.Value(u32)) RenderBuildError!bool {
            var jobs: std.ArrayListUnmanaged(crease.Job) = .empty;
            defer jobs.deinit(allocator);
            const Row = struct { geometry: u32, job: u32 };
            var rows: std.ArrayListUnmanaged(Row) = .empty;
            defer rows.deinit(allocator);
            var masters: std.AutoHashMapUnmanaged(u32, u32) = .empty;
            defer masters.deinit(allocator);
            for (src_chunks, 0..) |chunk, g| {
                if (chunk != target) continue;
                if (cancellation) |token| if (token.load(.monotonic) != 0) return error.Cancelled;
                const base = columns.vertex_offsets.items[g];
                var job: u32 = @intCast(jobs.items.len);
                if (instancing) {
                    const entry = masters.getOrPut(allocator, base) catch return false;
                    if (entry.found_existing) job = entry.value_ptr.* else entry.value_ptr.* = job;
                }
                rows.append(allocator, .{ .geometry = @intCast(g), .job = job }) catch return false;
                if (job == jobs.items.len) jobs.append(allocator, .{
                    .base = base,
                    .vertex_count = columns.vertex_counts.items[g],
                    .indices = indices.chunks.items[columns.index_chunk_indices.items[g]][columns.index_offsets.items[g]..][0..columns.index_counts.items[g]],
                }) catch return false;
            }
            // A second arena chunk reserves all that its limit leaves. So shade as
            // many meshes at once as fit beside the positions in the first.
            const position_bytes = vertices.used.items[target] * @sizeOf(f32);
            const alignment_slack = 64;
            const spare = @min(scratch.chunk_bytes, scratch.limit_bytes) -| position_bytes -| alignment_slack;
            const corners = crease.Batch.capacity(jobs.items, threads, spare) orelse return false;
            const positions = try stagePositions(allocator, scratch, vertices, target, cancellation);
            const shading: crease.Scratch = try .init(scratch.allocator(), corners, cancellation);
            jobs.lockPointers();
            defer jobs.unlockPointers();
            var done: usize = 0;
            while (done < jobs.items.len) {
                const batch: crease.Batch = .init(jobs.items[done..], shading, positions, threads);
                try pool.run(&batch, .prepare);
                for (batch.jobs) |*job| {
                    const slot = try output.reserve(job.size);
                    job.out = slot.items;
                    job.out_chunk = slot.chunk_index;
                    job.out_vertex = slot.offset / 6;
                }
                try pool.run(&batch, .write);
                done += batch.jobs.len;
            }
            for (rows.items) |row| {
                const job = jobs.items[row.job];
                columns.vertex_chunk_indices.items[row.geometry] = job.out_chunk;
                columns.vertex_offsets.items[row.geometry] = job.out_vertex;
                columns.vertex_counts.items[row.geometry] = @intCast(job.size / 6);
            }
            return true;
        }

        // A vertex offset of at most r changes the two edge vectors by
        // at most 2r each. For longest edge L, the cross product changes
        // by at most 4rL + 4r². An altitude above 6r keeps its sign, even
        // allowing for rounding of the instance matrix. Convert the bound
        // to local metres using the least possible stretch of this instance.
        fn previewAltitude(linear: mapping.Mat4, serialized: []const f32, bounds: [6]f32) f64 {
            const sv = singularBounds(linear) orelse return std.math.inf(f64);
            const delta = allOrdersRowErrors(serializedToRounded(serialized), linear, bounds) orelse return std.math.inf(f64);
            return 6 * vec.length(delta) / sv.sigma_min;
        }

        // Work on final material primitives, once per shared index range. The
        // following crease pass packs only the vertices still referenced.
        fn previewMeshes(allocator: std.mem.Allocator, scratch: *ReusableScratchAllocator, vertices: *ChunkedRenderList(f32), indices: *ChunkedRenderList(u32), columns: GeometryColumns, instances: []const TempInstance, matrices: []const f32, threads: usize, cancellation: ?*const std.atomic.Value(u32)) RenderBuildError![]u32 {
            const preview = @import("mesh_preview.zig");
            const counts = columns.index_counts.items;
            const Range = struct {
                occurrences: u32 = 0,
                min_altitude: f64 = 0,
                kept: ?u32 = null,

                fn key(cols: GeometryColumns, g: usize) [2]u32 {
                    return .{ cols.index_chunk_indices.items[g], cols.index_offsets.items[g] };
                }
            };
            var ranges: std.AutoHashMapUnmanaged([2]u32, Range) = .empty;
            defer ranges.deinit(allocator);
            for (instances, 0..) |instance, i| {
                const g = instance.geometry_index;
                if (counts[g] < preview.minimum * 3) continue;
                const entry = try ranges.getOrPut(allocator, Range.key(columns, g));
                if (!entry.found_existing) entry.value_ptr.* = .{};
                entry.value_ptr.occurrences += 1;
                const bound = previewAltitude(instance.matrix, matrices[16 * i ..][0..16], columns.bounds.items[6 * @as(usize, g) ..][0..6].*);
                entry.value_ptr.min_altitude = @max(entry.value_ptr.min_altitude, bound);
            }
            if (ranges.count() == 0) return &.{};
            const source = try allocator.alloc(u32, counts.len);
            errdefer allocator.free(source);
            var jobs: std.ArrayList(preview.Job) = .empty;
            defer jobs.deinit(allocator);
            for (counts, 0..) |count, g| {
                source[g] = count / 3;
                if (source[g] < preview.minimum) continue;
                const key = Range.key(columns, g);
                const range = ranges.getPtr(key) orelse continue;
                if (range.kept != null or !preview.eligible(source[g], range.occurrences)) continue;
                const base = columns.vertex_offsets.items[g];
                range.kept = count; // Queue this shared range exactly once.
                try jobs.append(allocator, .{
                    .fields = vertices.chunks.items[columns.vertex_chunk_indices.items[g]][3 * @as(usize, base) ..][0 .. 3 * @as(usize, columns.vertex_counts.items[g])],
                    .base = base,
                    .indices = indices.chunks.items[key[0]][key[1]..][0..count],
                    .min_altitude = range.min_altitude,
                    .kept = &range.kept,
                });
            }
            try preview.runJobs(jobs.items, scratch, threads, cancellation);
            var changed = false;
            for (counts, 0..) |*count, g| {
                if (source[g] < preview.minimum) continue;
                const range = ranges.get(Range.key(columns, g)) orelse continue;
                const kept = range.kept orelse continue;
                if (count.* != kept) changed = true;
                count.* = kept;
            }
            if (changed) return source;
            allocator.free(source);
            return &.{};
        }

        // Creases belong to shading, not the source topology. Run only after
        // the final geometry proofs and alias compacted masters just once.
        fn shadeCreases(allocator: std.mem.Allocator, scratch: *ReusableScratchAllocator, vertices: *ChunkedRenderList(f32), indices: *ChunkedRenderList(u32), columns: GeometryColumns, instancing: bool, threads: usize, cancellation: ?*const std.atomic.Value(u32)) RenderBuildError!void {
            var output = ChunkedRenderList(f32).init(allocator, vertices.budget);
            errdefer output.deinit();
            output.chunk_bytes = vertices.chunk_bytes * 2;
            const max_indices = try allocator.alloc(u32, vertices.chunks.items.len);
            defer allocator.free(max_indices);
            @memset(max_indices, 0);
            for (columns.vertex_chunk_indices.items, columns.index_counts.items) |chunk, n|
                max_indices[chunk] = @max(max_indices[chunk], n);
            var pool: crease.Batch.Pool = .{};
            defer if (threaded) pool.deinit();
            var shading: crease.Scratch = undefined;
            defer scratch.reset();
            var masters: std.AutoHashMapUnmanaged([2]u32, usize) = .empty;
            defer masters.deinit(allocator);
            // Snapshot immutable source chunk indices before mutating output
            // columns so geometries spilling into a later output chunk are
            // never revisited when processing subsequent source chunks.
            const src_chunks = try allocator.dupe(u32, columns.vertex_chunk_indices.items);
            defer allocator.free(src_chunks);
            for (0..vertices.chunks.items.len) |target_chunk| {
                if (vertices.chunks.items[target_chunk].len == 0) continue;
                if (threaded and threads > 1 and try shadeChunk(&pool, allocator, scratch, vertices, &output, indices, columns, src_chunks, target_chunk, instancing, threads, cancellation)) continue;
                var staged = false;
                var source: []const f32 = &.{};
                for (src_chunks, 0..) |chunk, g| {
                    if (cancellation) |token| if (token.load(.monotonic) != 0) return error.Cancelled;
                    if (chunk != target_chunk) continue;
                    const base = columns.vertex_offsets.items[g];
                    if (instancing) {
                        const entry = try masters.getOrPut(allocator, .{ chunk, base });
                        if (entry.found_existing) {
                            inline for (.{ "vertex_chunk_indices", "vertex_offsets", "vertex_counts" }) |name| {
                                @field(columns, name).items[g] = @field(columns, name).items[entry.value_ptr.*];
                            }
                            continue;
                        }
                        entry.value_ptr.* = g;
                    }
                    if (!staged) {
                        staged = true;
                        source = try stagePositions(allocator, scratch, vertices, target_chunk, cancellation);
                        const available = scratch.limit_bytes -| scratch.chunk_bytes -| (source.len * @sizeOf(f32)) -| 64;
                        shading = try .initBounded(scratch.allocator(), max_indices[target_chunk], cancellation, available);
                    }
                    const fields = source[3 * @as(usize, base) ..][0 .. 3 * @as(usize, columns.vertex_counts.items[g])];
                    const tris = indices.chunks.items[columns.index_chunk_indices.items[g]][columns.index_offsets.items[g]..][0..columns.index_counts.items[g]];
                    const slot = try output.reserve(try shading.prepare(fields, base, tris));
                    const offset = slot.offset / 6;
                    try shading.write(fields, base, tris, slot.items, offset);
                    columns.vertex_chunk_indices.items[g] = slot.chunk_index;
                    columns.vertex_offsets.items[g] = offset;
                    columns.vertex_counts.items[g] = @intCast(slot.items.len / 6);
                }
            }
            vertices.deinit();
            vertices.* = output;
        }

        const GeometryTriFaces = struct {
            tri_faces: []u32,
            source_face_count: u32,
        };
        const TriFaceMap = std.AutoHashMapUnmanaged(u32, GeometryTriFaces);

        const FaceGroup = struct {
            end: usize,
            palette: ?color_mod.FaceColors = null,
            tri_faces: ?[]const u32 = null,

            fn read(instances: []const TempInstance, start: usize, columns: GeometryColumns, materials: *material_mod.MaterialTable, tri_face_map: *const TriFaceMap, cancellation: ?*const std.atomic.Value(u32)) RenderBuildError!FaceGroup {
                if (cancellation) |token| if (token.load(.acquire) != 0) return error.Cancelled;
                const first = instances[start];
                const g = first.geometry_index;
                var end = start + 1;
                while (end < instances.len and instances[end].geometry_index == g and instances[end].mapped_style == first.mapped_style) : (end += 1) {
                    if (end % 1024 == 0) if (cancellation) |token| if (token.load(.acquire) != 0) return error.Cancelled;
                }
                // Cuts and dropped faces invalidate the original face ordering.
                if (!first.mapped_style) {
                    if (materials.colors.by_face.get(columns.item_ids.items[g])) |palette| {
                        const tri_count = columns.index_counts.items[g] / 3;
                        if (tri_face_map.get(g)) |face_map| {
                            if (face_map.source_face_count == palette.indices.len and face_map.tri_faces.len == tri_count) {
                                return .{ .end = end, .palette = palette, .tri_faces = face_map.tri_faces };
                            }
                        } else if (palette.indices.len == tri_count) {
                            return .{ .end = end, .palette = palette };
                        }
                    }
                }
                return .{ .end = end };
            }
        };

        /// Wide temporary rows and their matrices coexist with replacement
        /// geometry until final instance serialization. Keep that charge scoped
        /// separately from the retained vertex/index capacity.
        const FaceRows = struct {
            budget: *RenderByteBudget,
            bytes: usize = 0,

            fn reserve(self: *FaceRows, rows: usize) RenderBuildError!void {
                std.debug.assert(self.bytes == 0);
                const bytes = rows *| (@sizeOf(TempInstance) + 16 * @sizeOf(f32));
                if (!self.budget.reserve(bytes)) return error.GeometryTooLarge;
                self.bytes = bytes;
            }

            fn release(self: *FaceRows) void {
                self.budget.release(self.bytes);
                self.bytes = 0;
            }
        };

        /// Partition only after the whole solid passes the precision checks.
        /// A material subset alone is generally an open surface. Reuse each
        /// partition for every occurrence of its original geometry.
        fn splitFaceColors(a: std.mem.Allocator, expansion: *FaceRows, instances: *std.ArrayList(TempInstance), matrices: *std.ArrayList(f32), stride: u32, vertices: *ChunkedRenderList(f32), indices: *ChunkedRenderList(u32), columns: GeometryColumns, materials: *material_mod.MaterialTable, tri_face_map: *const TriFaceMap, cancellation: ?*const std.atomic.Value(u32)) RenderBuildError!bool {
            if (materials.colors.by_face.count() == 0) return false;
            // Preflight the cross product before allocating any output. Count
            // only palette entries actually referenced by emitted triangles.
            var local: std.AutoHashMapUnmanaged(u32, u32) = .empty;
            defer local.deinit(a);
            var start: usize = 0;
            var rows: usize = 0;
            var changed = false;
            while (start < instances.items.len) {
                const group = try FaceGroup.read(instances.items, start, columns, materials, tri_face_map, cancellation);
                var partitions: usize = 1;
                if (group.palette) |palette| {
                    changed = true;
                    local.clearAndFree(a);
                    if (group.tri_faces) |tf| {
                        for (tf, 0..) |face_idx, i| {
                            if (i % 1024 == 0) if (cancellation) |token| if (token.load(.acquire) != 0) return error.Cancelled;
                            try local.put(a, @intCast(palette.indices[face_idx].value.integer), 0);
                        }
                    } else {
                        for (palette.indices, 0..) |arg, i| {
                            if (i % 1024 == 0) if (cancellation) |token| if (token.load(.acquire) != 0) return error.Cancelled;
                            try local.put(a, @intCast(arg.value.integer), 0);
                        }
                    }
                    partitions = local.count();
                }
                // Saturate into the budget check, including on wasm32.
                rows +|= (group.end - start) *| partitions;
                start = group.end;
            }
            if (!changed) return false;
            try expansion.reserve(rows);
            var output: std.ArrayList(TempInstance) = .empty;
            defer output.deinit(a);
            var transforms: std.ArrayList(f32) = .empty;
            defer transforms.deinit(a);
            try output.ensureTotalCapacityPrecise(a, rows);
            try transforms.ensureTotalCapacityPrecise(a, rows * 16);
            var faces: std.ArrayList(u32) = .empty;
            defer faces.deinit(a);
            // A colour map may contain a distinct RGBA per face. Avoid
            // scanning every earlier material for every palette entry.
            var slots: std.AutoHashMapUnmanaged([4]u32, u32) = .empty;
            defer slots.deinit(a);
            for (materials.entries(), 0..) |m, index| {
                if (std.mem.eql(u8, m.name, "default"))
                    try slots.put(a, @bitCast([4]f32{ m.r, m.g, m.b, m.a }), @intCast(index));
            }
            start = 0;
            while (start < instances.items.len) {
                const g = instances.items[start].geometry_index;
                const item_id = columns.item_ids.items[g];
                const group = try FaceGroup.read(instances.items, start, columns, materials, tri_face_map, cancellation);
                const end = group.end;
                defer start = end;
                const palette = group.palette orelse {
                    output.appendSliceAssumeCapacity(instances.items[start..end]);
                    transforms.appendSliceAssumeCapacity(matrices.items[start * 16 .. end * 16]);
                    continue;
                };
                const source_vertices = vertices.chunks.items[columns.vertex_chunk_indices.items[g]];
                const source_indices = indices.chunks.items[columns.index_chunk_indices.items[g]][columns.index_offsets.items[g]..][0..columns.index_counts.items[g]];
                const tri_count = source_indices.len / 3;
                const SortCtx = struct {
                    palette: color_mod.FaceColors,
                    tri_faces: ?[]const u32,
                    fn faceIndex(self: @This(), tri: u32) usize {
                        return if (self.tri_faces) |tf| tf[tri] else tri;
                    }
                    fn less(self: @This(), l: u32, r: u32) bool {
                        const li = self.palette.indices[self.faceIndex(l)].value.integer;
                        const ri = self.palette.indices[self.faceIndex(r)].value.integer;
                        return if (li == ri) l < r else li < ri;
                    }
                };
                const sort_ctx = SortCtx{ .palette = palette, .tri_faces = group.tri_faces };
                faces.clearRetainingCapacity();
                try faces.resize(a, tri_count);
                for (faces.items, 0..) |*tri, i| tri.* = @intCast(i);
                @import("../wasm_sort.zig").sortUnstable(u32, faces.items, sort_ctx, SortCtx.less);
                var lo: usize = 0;
                while (lo < faces.items.len) {
                    if (cancellation) |token| if (token.load(.acquire) != 0) return error.Cancelled;
                    const first_face = sort_ctx.faceIndex(faces.items[lo]);
                    const first_key = palette.indices[first_face].value.integer;
                    const color = palette.at(first_face);
                    var hi = lo + 1;
                    while (hi < faces.items.len and palette.indices[sort_ctx.faceIndex(faces.items[hi])].value.integer == first_key) hi += 1;
                    defer lo = hi;
                    const corners = try indices.reserve((hi - lo) * 3);
                    if (local.capacity() / 32 > hi - lo) local.clearAndFree(a) else local.clearRetainingCapacity();
                    for (faces.items[lo..hi], 0..) |f, i| {
                        if (i % 1024 == 0) if (cancellation) |token| if (token.load(.acquire) != 0) return error.Cancelled;
                        for (source_indices[3 * f ..][0..3], 0..) |v, j| {
                            const entry = try local.getOrPut(a, v);
                            if (!entry.found_existing) entry.value_ptr.* = local.count() - 1;
                            corners.items[3 * i + j] = entry.value_ptr.*;
                        }
                    }
                    const values = try vertices.reserve(std.math.mul(usize, local.count(), stride) catch return error.GeometryTooLarge);
                    const base = values.offset / stride;
                    for (corners.items) |*v| v.* += base;
                    var bounds: [6]f32 = .{ std.math.inf(f32), std.math.inf(f32), std.math.inf(f32), -std.math.inf(f32), -std.math.inf(f32), -std.math.inf(f32) };
                    var it = local.iterator();
                    var copied: usize = 0;
                    while (it.next()) |entry| : (copied += 1) {
                        if (copied % 1024 == 0) if (cancellation) |token| if (token.load(.acquire) != 0) return error.Cancelled;
                        const old = source_vertices[entry.key_ptr.* * stride ..][0..stride];
                        @memcpy(values.items[entry.value_ptr.* * stride ..][0..stride], old);
                        for (0..3) |axis| {
                            bounds[axis] = @min(bounds[axis], old[axis]);
                            bounds[axis + 3] = @max(bounds[axis + 3], old[axis]);
                        }
                    }
                    const part = columns.item_ids.items.len;
                    try appendChecked(u64, a, columns.item_ids, item_id);
                    try columns.vertex_chunk_indices.append(a, values.chunk_index);
                    try columns.vertex_offsets.append(a, base);
                    try columns.vertex_counts.append(a, local.count());
                    try columns.index_chunk_indices.append(a, corners.chunk_index);
                    try columns.index_offsets.append(a, corners.offset);
                    try columns.index_counts.append(a, @intCast(corners.items.len));
                    try columns.bounds.appendSlice(a, &bounds);
                    const slot = try slots.getOrPut(a, @bitCast([4]f32{ color.r, color.g, color.b, color.a }));
                    if (!slot.found_existing) {
                        slot.value_ptr.* = @intCast(materials.list.items.len);
                        try appendChecked(material_mod.MaterialEntry, a, &materials.list, .{ .r = color.r, .g = color.g, .b = color.b, .a = color.a, .name = color.name });
                    }
                    for (instances.items[start..end], start..) |instance, i| {
                        if (i % 1024 == 0) if (cancellation) |token| if (token.load(.acquire) != 0) return error.Cancelled;
                        var copy = instance;
                        copy.geometry_index = @intCast(part);
                        copy.material_index = slot.value_ptr.*;
                        copy.flags = (copy.flags & ~@as(u8, 2)) | (if (color.a < 1) @as(u8, 2) else 0);
                        if (lo != 0) copy.flags |= color_mod.face_continuation;
                        output.appendAssumeCapacity(copy);
                        transforms.appendSliceAssumeCapacity(matrices.items[i * 16 ..][0..16]);
                    }
                }
            }
            std.debug.assert(output.items.len == rows);
            std.mem.swap(std.ArrayList(TempInstance), instances, &output);
            std.mem.swap(std.ArrayList(f32), matrices, &transforms);
            return true;
        }

        /// Drop uploads that no retained instance references, then free chunks
        /// left empty. Each list reserves in geometry order within its last
        /// chunk, so a retained range only moves toward its chunk's start.
        fn compactGeometry(allocator: std.mem.Allocator, instances: []TempInstance, vertex_stride: u32, vertex_data: *ChunkedRenderList(f32), indices: *ChunkedRenderList(u32), columns: GeometryColumns, instancing: bool) error{OutOfMemory}!void {
            const unused = std.math.maxInt(u32);
            const geometry_count = columns.vertex_offsets.items.len;
            const remap = try allocator.alloc(u32, geometry_count);
            defer allocator.free(remap);
            @memset(remap, unused);
            for (instances) |instance| remap[instance.geometry_index] = 0;
            const vertex_used = try allocator.alloc(usize, vertex_data.chunks.items.len);
            defer allocator.free(vertex_used);
            @memset(vertex_used, 0);
            const index_used = try allocator.alloc(usize, indices.chunks.items.len);
            defer allocator.free(index_used);
            @memset(index_used, 0);
            const vertex_chunk_remap = try allocator.alloc(u32, vertex_data.chunks.items.len);
            defer allocator.free(vertex_chunk_remap);
            const index_chunk_remap = try allocator.alloc(u32, indices.chunks.items.len);
            defer allocator.free(index_chunk_remap);

            const RangeKey = struct {
                v_chunk: u32,
                v_offset: u32,
                i_chunk: u32,
                i_offset: u32,
            };
            const CompactedSlot = struct {
                v_chunk: u32,
                i_chunk: u32,
                v_offset: u32,
                v_count: u32,
                i_offset: u32,
                i_count: u32,
            };
            // Pre-pass: record every uploaded range referenced by at least one
            // kept geometry so a dropped first-owner range is still compacted
            // in ascending offset order before later geometries overwrite it.
            var needed_ranges: std.AutoHashMapUnmanaged(RangeKey, void) = .empty;
            defer needed_ranges.deinit(allocator);
            for (0..geometry_count) |g| {
                if (remap[g] == unused) continue;
                try needed_ranges.put(allocator, .{
                    .v_chunk = columns.vertex_chunk_indices.items[g],
                    .v_offset = columns.vertex_offsets.items[g],
                    .i_chunk = columns.index_chunk_indices.items[g],
                    .i_offset = columns.index_offsets.items[g],
                }, {});
            }

            var compacted_ranges: std.AutoHashMapUnmanaged(RangeKey, CompactedSlot) = .empty;
            defer compacted_ranges.deinit(allocator);
            var masters: std.AutoHashMapUnmanaged(u64, CompactedSlot) = .empty;
            defer masters.deinit(allocator);
            var kept: usize = 0;
            for (0..geometry_count) |g| {
                const vertex_chunk_index = columns.vertex_chunk_indices.items[g];
                const index_chunk_index = columns.index_chunk_indices.items[g];
                const old_vertex = columns.vertex_offsets.items[g];
                const old_index = columns.index_offsets.items[g];
                const range_key: RangeKey = .{
                    .v_chunk = vertex_chunk_index,
                    .v_offset = old_vertex,
                    .i_chunk = index_chunk_index,
                    .i_offset = old_index,
                };
                if (!needed_ranges.contains(range_key)) continue;

                const slot: CompactedSlot = if (compacted_ranges.get(range_key)) |existing|
                    existing
                else resolve: {
                    const vertex_chunk = vertex_data.chunks.items[vertex_chunk_index];
                    const index_chunk = indices.chunks.items[index_chunk_index];
                    const v_count = columns.vertex_counts.items[g];
                    const value_count = @as(usize, v_count) * vertex_stride;
                    const index_count = columns.index_counts.items[g];
                    // Only alias fully validated uploads. Keep each source item
                    // row so per-instance provenance survives compaction.
                    const hash: u64 = if (instancing)
                        std.hash.Wyhash.hash(index_count, std.mem.sliceAsBytes(vertex_chunk[@as(usize, old_vertex) * vertex_stride ..][0..value_count]))
                    else
                        0;
                    if (instancing) {
                        const bytes = std.mem.sliceAsBytes(vertex_chunk[@as(usize, old_vertex) * vertex_stride ..][0..value_count]);
                        if (masters.get(hash)) |master| exact: {
                            if (master.v_count != v_count or master.i_count != index_count) break :exact;
                            const base = master.v_offset;
                            const data = vertex_data.chunks.items[master.v_chunk][@as(usize, base) * vertex_stride ..][0..value_count];
                            if (!std.mem.eql(u8, bytes, std.mem.sliceAsBytes(data))) break :exact;
                            const tris = indices.chunks.items[master.i_chunk][master.i_offset..][0..index_count];
                            for (tris, index_chunk[old_index..][0..index_count]) |l, r| if (l - base != r - old_vertex) break :exact;
                            try compacted_ranges.put(allocator, range_key, master);
                            break :resolve master;
                        }
                    }
                    const vertex_start = vertex_used[vertex_chunk_index];
                    std.debug.assert(vertex_start <= @as(usize, old_vertex) * vertex_stride);
                    std.mem.copyForwards(f32, vertex_chunk[vertex_start..][0..value_count], vertex_chunk[@as(usize, old_vertex) * vertex_stride ..][0..value_count]);
                    vertex_used[vertex_chunk_index] = vertex_start + value_count;
                    const new_vertex: u32 = @intCast(vertex_start / vertex_stride);
                    const index_start = index_used[index_chunk_index];
                    std.debug.assert(index_start <= old_index);
                    const moved = index_chunk[index_start..][0..index_count];
                    std.mem.copyForwards(u32, moved, index_chunk[old_index..][0..index_count]);
                    for (moved) |*corner| corner.* -= old_vertex - new_vertex;
                    index_used[index_chunk_index] = index_start + index_count;

                    const created: CompactedSlot = .{
                        .v_chunk = vertex_chunk_index,
                        .i_chunk = index_chunk_index,
                        .v_offset = new_vertex,
                        .v_count = v_count,
                        .i_offset = @intCast(index_start),
                        .i_count = index_count,
                    };
                    if (instancing) {
                        const gop = try masters.getOrPut(allocator, hash);
                        if (!gop.found_existing) gop.value_ptr.* = created;
                    }
                    try compacted_ranges.put(allocator, range_key, created);
                    break :resolve created;
                };

                if (remap[g] == unused) continue;
                columns.vertex_chunk_indices.items[kept] = slot.v_chunk;
                columns.index_chunk_indices.items[kept] = slot.i_chunk;
                columns.vertex_offsets.items[kept] = slot.v_offset;
                columns.vertex_counts.items[kept] = slot.v_count;
                columns.index_offsets.items[kept] = slot.i_offset;
                columns.index_counts.items[kept] = slot.i_count;
                std.mem.copyForwards(f32, columns.bounds.items[6 * kept ..][0..6], columns.bounds.items[6 * g ..][0..6]);
                columns.item_ids.items[kept] = columns.item_ids.items[g];
                remap[g] = @intCast(kept);
                kept += 1;
            }
            inline for (.{ "vertex_chunk_indices", "index_chunk_indices", "vertex_offsets", "vertex_counts", "index_offsets", "index_counts", "item_ids" }) |name| {
                @field(columns, name).shrinkRetainingCapacity(kept);
            }
            columns.bounds.shrinkRetainingCapacity(6 * kept);
            for (instances) |*instance| instance.geometry_index = remap[instance.geometry_index];
            vertex_data.retainUsed(vertex_used, vertex_chunk_remap);
            indices.retainUsed(index_used, index_chunk_remap);
            for (columns.vertex_chunk_indices.items) |*chunk| chunk.* = vertex_chunk_remap[chunk.*];
            for (columns.index_chunk_indices.items) |*chunk| chunk.* = index_chunk_remap[chunk.*];
        }

        const RenderPrecision = struct {
            declared: f64 = 0,
            measurement: std.meta.Tag(absolute.Measurement) = .none,
            holed_extrusion: bool = false,
            faceted: bool = false,
            oblique_extrusion: bool = false,
            // Placement-only residual from a completed local mesh through SI upload.
            // It confers no source, profile, opening or Boolean approval.
            placement_upload_error: absolute.Bound = .{ 0, 0, 0 },
            upload_loss: @import("render_matrix.zig").RenderLoss = .{},
            minimum_altitude: f64,
            magnitude: [3]f64,
            // Non-zero when uploaded directly from a pinned MapMeshCache master.
            immutable_master_id: usize = 0,
            borrowed_unit_scale_exact: bool = false,
            borrowed_scale_err_ready: bool = false,
            borrowed_max_scale_err: [3]f64 = .{ 0, 0, 0 },
        };

        const PlanarBucket = struct {
            count: usize = 0,
            min_edge_sum: f64 = std.math.inf(f64),
            min_area_over_edge_sum: f64 = std.math.inf(f64),
        };

        const VolStats = struct {
            volume6: f64 = 0,
            area_sum: f64 = 0,
            len_sum: f64 = 0,
            cubic_sum: f64 = 0,

            inline fn addTriangle(self: *VolStats, p0: [3]f64, p1: [3]f64, p2: [3]f64, origin: [3]f64) void {
                const a0 = vec.sub(p0, origin);
                const b0 = vec.sub(p1, origin);
                const c0 = vec.sub(p2, origin);
                const bc = vec.cross(b0, c0);
                const ca = vec.cross(c0, a0);
                const ab = vec.cross(a0, b0);
                const la = vec.length(a0);
                const lb = vec.length(b0);
                const lc = vec.length(c0);
                self.volume6 += vec.dot(a0, bc);
                self.area_sum += vec.length(bc) + vec.length(ca) + vec.length(ab);
                self.len_sum += la + lb + lc;
                // Rotation-invariant pre-cancellation upper bound on |a0·(b0×c0)|.
                self.cubic_sum += la * lb * lc;
            }
        };

        /// Lazy, immutable per-geometry summary computed at most once per shared
        /// uploaded geometry. Provides sound O(1) sufficient certificates for
        /// rebased precision, all-orders positive support, closed volume, and
        /// distinct-vertex separation; any uncertain case falls back to the exact
        /// per-vertex/per-triangle check.
        const MeshSummary = struct {
            tri_ready: bool = false,
            valid_layout: bool = false,
            has_nonzero_normal: bool = false,
            all_normals_nonzero: bool = false,
            planar: [3]PlanarBucket = .{ .{}, .{}, .{} },
            general: PlanarBucket = .{},
            min_edge_len: f64 = std.math.inf(f64),
            min_longest_edge: f64 = std.math.inf(f64),
            min_edge_sum: f64 = std.math.inf(f64),
            min_area_over_edge_sum: f64 = std.math.inf(f64),
            // Exact origin-matched volume statistics:
            // vol_v0 uses vertices[0] (matching render_matrix.renderedSupport),
            // vol_i0 uses vertices[indices[0] - vertex_offset] (matching render_tolerance.acceptableWithBounds).
            vol_v0: VolStats = .{},
            vol_i0: VolStats = .{},
            nt: usize = 0,
            max_tri_area: f64 = 0,
            max_tri_edge_sum: f64 = 0,
            // Up to 4 actual mesh vertices forming a maximal-volume simplex,
            // giving sound per-axis lower bounds on transformed mesh extents.
            witness_verts: [4][3]f32 = .{ .{ 0, 0, 0 }, .{ 0, 0, 0 }, .{ 0, 0, 0 }, .{ 0, 0, 0 } },
            witness_count: u8 = 0,
            gap_ready: bool = false,
            min_distinct_gap: f64 = 0,

            fn ensureTriangles(self: *MeshSummary, vertices: []const f32, indices: []const u32, stride: usize, vertex_offset: u32, count: usize) void {
                if (self.tri_ready) return;
                self.tri_ready = true;
                if ((stride != 3 and stride != 6) or count == 0 or count > vertices.len / stride or indices.len == 0 or indices.len % 3 != 0) return;
                var min_x_idx: usize = 0;
                var max_x_idx: usize = 0;
                for (0..count) |v| {
                    const base = v * stride;
                    if (!std.math.isFinite(vertices[base]) or !std.math.isFinite(vertices[base + 1]) or !std.math.isFinite(vertices[base + 2])) return;
                    if (vertices[base] < vertices[min_x_idx * stride]) min_x_idx = v;
                    if (vertices[base] > vertices[max_x_idx * stride]) max_x_idx = v;
                }
                // Pick up to 4 actual mesh vertices spanning the mesh in 3D.
                const v0_pt: [3]f64 = .{ vertices[min_x_idx * stride], vertices[min_x_idx * stride + 1], vertices[min_x_idx * stride + 2] };
                var w1_idx = max_x_idx;
                var best_d2: f64 = -1;
                if (w1_idx == min_x_idx) {
                    for (0..count) |v| {
                        const base = v * stride;
                        const d = vec.sub(.{ vertices[base], vertices[base + 1], vertices[base + 2] }, v0_pt);
                        const d2 = vec.dot(d, d);
                        if (d2 > best_d2) {
                            best_d2 = d2;
                            w1_idx = v;
                        }
                    }
                }
                const v1_pt: [3]f64 = .{ vertices[w1_idx * stride], vertices[w1_idx * stride + 1], vertices[w1_idx * stride + 2] };
                const seg = vec.sub(v1_pt, v0_pt);
                var w2_idx = w1_idx;
                var best_area2: f64 = -1;
                for (0..count) |v| {
                    const base = v * stride;
                    const cr = vec.cross(seg, vec.sub(.{ vertices[base], vertices[base + 1], vertices[base + 2] }, v0_pt));
                    const a2 = vec.dot(cr, cr);
                    if (a2 > best_area2) {
                        best_area2 = a2;
                        w2_idx = v;
                    }
                }
                const v2_pt: [3]f64 = .{ vertices[w2_idx * stride], vertices[w2_idx * stride + 1], vertices[w2_idx * stride + 2] };
                const plane_n = vec.cross(seg, vec.sub(v2_pt, v0_pt));
                var w3_idx = w2_idx;
                var best_vol: f64 = -1;
                for (0..count) |v| {
                    const base = v * stride;
                    const vol = @abs(vec.dot(plane_n, vec.sub(.{ vertices[base], vertices[base + 1], vertices[base + 2] }, v0_pt)));
                    if (vol > best_vol) {
                        best_vol = vol;
                        w3_idx = v;
                    }
                }
                const w_indices = [4]usize{ min_x_idx, w1_idx, w2_idx, w3_idx };
                for (w_indices, 0..) |wi, slot| {
                    const b = wi * stride;
                    self.witness_verts[slot] = .{ vertices[b], vertices[b + 1], vertices[b + 2] };
                }
                self.witness_count = 4;

                const first_idx = indices[0];
                if (first_idx < vertex_offset or first_idx - vertex_offset >= count) return;
                const origin_v0: [3]f64 = .{ vertices[0], vertices[1], vertices[2] };
                const i0_local: usize = first_idx - vertex_offset;
                const origin_i0: [3]f64 = .{ vertices[i0_local * stride], vertices[i0_local * stride + 1], vertices[i0_local * stride + 2] };
                const distinct_origins = i0_local != 0;

                var all_nonzero = true;
                var has_nonzero = false;
                var vol_v0: VolStats = .{};
                var vol_i0: VolStats = .{};
                var i: usize = 0;
                while (i < indices.len) : (i += 3) {
                    var p: [3][3]f64 = undefined;
                    inline for (0..3) |corner| {
                        const idx = indices[i + corner];
                        if (idx < vertex_offset or idx - vertex_offset >= count) return;
                        const base = @as(usize, idx - vertex_offset) * stride;
                        p[corner] = .{ vertices[base], vertices[base + 1], vertices[base + 2] };
                    }
                    const e0 = vec.sub(p[1], p[0]);
                    const e1 = vec.sub(p[2], p[0]);
                    const e2 = vec.sub(p[2], p[1]);
                    const n0 = vec.cross(e0, e1);
                    const area = vec.length(n0);
                    const lu = vec.length(e0);
                    const lv = vec.length(e1);
                    const lw = vec.length(e2);
                    if (!std.math.isFinite(area) or !std.math.isFinite(lu) or !std.math.isFinite(lv) or !std.math.isFinite(lw)) return;
                    const edge_sum = lu + lv;
                    if (n0[0] == 0 and n0[1] == 0 and n0[2] == 0) {
                        all_nonzero = false;
                    } else if (edge_sum > 0) {
                        has_nonzero = true;
                        const min_e = render_rounding.minF64(lu, render_rounding.minF64(lv, lw));
                        const max_e = render_rounding.maxF64(lu, render_rounding.maxF64(lv, lw));
                        const ratio = area / edge_sum;
                        self.min_edge_len = render_rounding.minF64(self.min_edge_len, min_e);
                        self.min_longest_edge = render_rounding.minF64(self.min_longest_edge, max_e);
                        self.min_edge_sum = render_rounding.minF64(self.min_edge_sum, edge_sum);
                        self.min_area_over_edge_sum = render_rounding.minF64(self.min_area_over_edge_sum, ratio);
                        if (area > self.max_tri_area) {
                            self.max_tri_area = area;
                            self.max_tri_edge_sum = edge_sum;
                        }
                        const bucket: *PlanarBucket = if (e0[0] == 0 and e1[0] == 0)
                            &self.planar[0]
                        else if (e0[1] == 0 and e1[1] == 0)
                            &self.planar[1]
                        else if (e0[2] == 0 and e1[2] == 0)
                            &self.planar[2]
                        else
                            &self.general;
                        bucket.count += 1;
                        bucket.min_edge_sum = render_rounding.minF64(bucket.min_edge_sum, edge_sum);
                        bucket.min_area_over_edge_sum = render_rounding.minF64(bucket.min_area_over_edge_sum, ratio);
                    } else {
                        all_nonzero = false;
                    }
                    vol_v0.addTriangle(p[0], p[1], p[2], origin_v0);
                    if (distinct_origins) vol_i0.addTriangle(p[0], p[1], p[2], origin_i0);
                }
                self.valid_layout = true;
                self.all_normals_nonzero = all_nonzero;
                self.has_nonzero_normal = has_nonzero;
                self.vol_v0 = vol_v0;
                self.vol_i0 = if (distinct_origins) vol_i0 else vol_v0;
                self.nt = indices.len / 3;
            }

            fn ensureDistinctGap(self: *MeshSummary, allocator: std.mem.Allocator, vertices: []const f32, indices: []const u32, stride: usize, vertex_offset: u32, count: usize) void {
                if (self.gap_ready) return;
                self.gap_ready = true;
                self.ensureTriangles(vertices, indices, stride, vertex_offset, count);
                if (!self.valid_layout) return;
                // Collect unique referenced vertex positions via a small sort+dedup.
                const Point = [3]f32;
                const seen = allocator.alloc(bool, count) catch return;
                defer allocator.free(seen);
                @memset(seen, false);
                var unique_count: usize = 0;
                for (indices) |idx| {
                    const local = idx - vertex_offset;
                    if (!seen[local]) {
                        seen[local] = true;
                        unique_count += 1;
                    }
                }
                if (unique_count <= 1) {
                    self.min_distinct_gap = std.math.inf(f64);
                    return;
                }
                const pts = allocator.alloc(Point, unique_count) catch return;
                defer allocator.free(pts);
                var n: usize = 0;
                for (0..count) |v| {
                    if (!seen[v]) continue;
                    const base = v * stride;
                    pts[n] = .{ vertices[base], vertices[base + 1], vertices[base + 2] };
                    n += 1;
                }
                std.sort.pdq(Point, pts, {}, struct {
                    fn less(_: void, a: Point, b: Point) bool {
                        if (a[0] != b[0]) return a[0] < b[0];
                        if (a[1] != b[1]) return a[1] < b[1];
                        return a[2] < b[2];
                    }
                }.less);
                // Deduplicate identical positions (e.g. split-normal vertices).
                var uniq: usize = 0;
                for (pts) |pt| {
                    if (uniq == 0 or pts[uniq - 1][0] != pt[0] or pts[uniq - 1][1] != pt[1] or pts[uniq - 1][2] != pt[2]) {
                        pts[uniq] = pt;
                        uniq += 1;
                    }
                }
                if (uniq <= 1) {
                    self.min_distinct_gap = std.math.inf(f64);
                    return;
                }
                const unique_pts = pts[0..uniq];
                var best_sq: f64 = std.math.inf(f64);
                var best: f64 = std.math.inf(f64);
                var comparisons: usize = 0;
                for (unique_pts, 0..) |a, idx| {
                    for (unique_pts[idx + 1 ..]) |b| {
                        const dx = @as(f64, b[0]) - @as(f64, a[0]);
                        if (dx >= best) break;
                        comparisons += 1;
                        if (comparisons > 200_000) {
                            self.min_distinct_gap = 0;
                            return;
                        }
                        const dy = @as(f64, b[1]) - @as(f64, a[1]);
                        if (@abs(dy) >= best) continue;
                        const dz = @as(f64, b[2]) - @as(f64, a[2]);
                        if (@abs(dz) >= best) continue;
                        const dsq = dx * dx + dy * dy + dz * dz;
                        if (dsq < best_sq) {
                            best_sq = dsq;
                            best = @sqrt(dsq);
                        }
                    }
                }
                if (std.math.isFinite(best) and best > 0) self.min_distinct_gap = best;
            }
        };

        const SingularBounds = struct {
            sigma_min: f64,
            sigma_max: f64,
            det_abs: f64,
        };

        /// Sound lower/upper singular-value bounds via Gershgorin discs on L^T L.
        /// Exact to ~1e-14 for orthonormal rotations and uniform scales.
        fn singularBounds(linear: mapping.Mat4) ?SingularBounds {
            const c = [3][3]f64{
                .{ linear.m[0], linear.m[4], linear.m[8] },
                .{ linear.m[1], linear.m[5], linear.m[9] },
                .{ linear.m[2], linear.m[6], linear.m[10] },
            };
            var g: [3][3]f64 = undefined;
            for (0..3) |i| for (0..3) |j| {
                const v = vec.dot(c[i], c[j]);
                if (!std.math.isFinite(v)) return null;
                g[i][j] = v;
            };
            var lam_min: f64 = std.math.inf(f64);
            var lam_max: f64 = 0;
            for (0..3) |i| {
                const off = @abs(g[i][(i + 1) % 3]) + @abs(g[i][(i + 2) % 3]);
                const eps_g = 64 * std.math.floatEps(f64) * (g[i][i] + off);
                lam_min = render_rounding.minF64(lam_min, g[i][i] - off - eps_g);
                lam_max = render_rounding.maxF64(lam_max, g[i][i] + off + eps_g);
            }
            const det = @abs(vec.dot(c[0], vec.cross(c[1], c[2])));
            if (!std.math.isFinite(lam_min) or !std.math.isFinite(lam_max) or !std.math.isFinite(det) or lam_min <= 0 or lam_max <= 0 or det <= 0) return null;
            return .{
                .sigma_min = @sqrt(lam_min),
                .sigma_max = @sqrt(lam_max),
                .det_abs = det,
            };
        }

        /// Strict per-axis upper bound on |roundedPoint(p, rounded)[row] - (L*p + rounded_t)[row]|
        /// for all p in `bounds`. Returns null if any row may overflow f32.
        fn canonicalRowErrors(rounded: [12]f32, linear: mapping.Mat4, bounds: [6]f32) ?[3]f64 {
            const u: f64 = std.math.floatEps(f32);
            const tmin: f64 = std.math.floatTrueMin(f32);
            var out: [3]f64 = undefined;
            for (0..3) |row| {
                const r = [4]f32{ rounded[4 * row], rounded[4 * row + 1], rounded[4 * row + 2], rounded[4 * row + 3] };
                if (render_rounding.rowBounds(r, bounds) == null) return null;
                var linear_mag: f64 = 0;
                var coeff_err: f64 = 0;
                var active: usize = 0;
                var unit_only = true;
                for (0..3) |col| {
                    const rv: f64 = r[col];
                    const extent = render_rounding.maxF64(@abs(@as(f64, bounds[col])), @abs(@as(f64, bounds[3 + col])));
                    if (rv != 0) {
                        active += 1;
                        if (@abs(rv) != 1) unit_only = false;
                    }
                    linear_mag += @abs(rv) * extent;
                    coeff_err += @abs(rv - linear.m[4 * row + col]) * extent;
                }
                const linear_eval_err = if (unit_only and active <= 1) 0 else 2 * u * linear_mag + 4 * tmin;
                const t_abs: f64 = @abs(@as(f64, r[3]));
                const final_add_err = if (t_abs == 0 or linear_mag == 0) 0 else blk: {
                    const peak = (t_abs + linear_mag * (1 + 4 * u) + 4 * tmin) * (1 + 8 * std.math.floatEps(f64));
                    break :blk 0.5 * @import("render_tolerance.zig").step(peak);
                };
                const err = (coeff_err + linear_eval_err + final_add_err) * (1 + 16 * std.math.floatEps(f64));
                if (!std.math.isFinite(err)) return null;
                out[row] = err;
            }
            return out;
        }

        /// Strict per-axis upper bound on all-orders shader evaluation error relative to (L*p + rounded_t).
        fn allOrdersRowErrors(rounded: [12]f32, linear: mapping.Mat4, bounds: [6]f32) ?[3]f64 {
            var out: [3]f64 = undefined;
            for (0..3) |row| {
                const r = [4]f32{ rounded[4 * row], rounded[4 * row + 1], rounded[4 * row + 2], rounded[4 * row + 3] };
                if (render_rounding.rowBounds(r, bounds) == null) return null;
                const row_err = render_rounding.rowError(r, bounds) orelse return null;
                var coeff_err: f64 = 0;
                for (0..3) |col| {
                    const extent = render_rounding.maxF64(@abs(@as(f64, bounds[col])), @abs(@as(f64, bounds[3 + col])));
                    coeff_err += @abs(@as(f64, r[col]) - linear.m[4 * row + col]) * extent;
                }
                const err = (row_err + coeff_err) * (1 + 16 * std.math.floatEps(f64));
                if (!std.math.isFinite(err)) return null;
                out[row] = err;
            }
            return out;
        }

        /// O(1) sound certificate that every triangle in `summary` preserves
        /// positive orientation and stays strictly within the 5-degree facet cone
        /// under any per-axis vertex perturbation bounded by `delta`.
        /// Declines whenever any triangle has a locally zero normal so exact
        /// validation handles collinear/degenerate facets under rotation.
        fn allBucketsPreserveCone(summary: *const MeshSummary, linear: mapping.Mat4, sv: SingularBounds, delta: [3]f64) bool {
            if (!summary.valid_layout or !summary.all_normals_nonzero or !summary.has_nonzero_normal) return false;
            const t: f64 = 0.087488663525924 * (1 - 1e-9);
            const c_cone: f64 = (t / (1 + t)) * (1 - 1e-6);
            const r_iso = @sqrt(delta[0] * delta[0] + delta[1] * delta[1] + delta[2] * delta[2]) * (1 + 1e-9);
            if (!std.math.isFinite(r_iso)) return false;
            const sigma_min_sq = sv.sigma_min * sv.sigma_min;
            if (summary.general.count != 0) {
                const b = summary.general;
                if (b.min_edge_sum <= 0 or !std.math.isFinite(b.min_area_over_edge_sum)) return false;
                const lhs = 2 * r_iso * sv.sigma_max + (4 * r_iso * r_iso) / b.min_edge_sum;
                if (!std.math.isFinite(lhs) or lhs > c_cone * sigma_min_sq * b.min_area_over_edge_sum) return false;
            }
            for (0..3) |a| {
                const b = summary.planar[a];
                if (b.count == 0) continue;
                if (b.min_edge_sum <= 0 or !std.math.isFinite(b.min_area_over_edge_sum)) return false;
                // Check whether local cardinal plane x_a = const maps into a world cardinal plane y_w = const.
                const a1 = (a + 1) % 3;
                const a2 = (a + 2) % 3;
                var mapped_axis: ?usize = null;
                for (0..3) |w| {
                    if (linear.m[4 * w + a1] == 0 and linear.m[4 * w + a2] == 0 and linear.m[4 * w + a] != 0) {
                        mapped_axis = w;
                        break;
                    }
                }
                if (mapped_axis) |w| {
                    const w1 = (w + 1) % 3;
                    const w2 = (w + 2) % 3;
                    const r_plane = @sqrt(delta[w1] * delta[w1] + delta[w2] * delta[w2]) * (1 + 1e-9);
                    const r_out = delta[w] * (1 + 1e-9);
                    const e_min = sigma_min_sq * b.min_area_over_edge_sum;
                    const alpha_in = (2 * r_plane * sv.sigma_max + (4 * r_plane * r_plane) / b.min_edge_sum) * (1 + 1e-6);
                    const alpha_out = (2 * r_out * sv.sigma_max + (6 * r_out * r_plane) / b.min_edge_sum) * (1 + 1e-6);
                    if (!std.math.isFinite(alpha_in) or !std.math.isFinite(alpha_out)) return false;
                    if (alpha_in >= e_min or alpha_out > t * (e_min - alpha_in)) return false;
                } else {
                    const lhs = 2 * r_iso * sv.sigma_max + (4 * r_iso * r_iso) / b.min_edge_sum;
                    if (!std.math.isFinite(lhs) or lhs > c_cone * sigma_min_sq * b.min_area_over_edge_sum) return false;
                }
            }
            return true;
        }

        /// O(1) sound certificate that closed signed volume6 remains finite and nonzero
        /// under vertex perturbation bounded by Euclidean radius `r`, using a
        /// pre-cancellation rotation-invariant product bound so flat shells with
        /// f64 rounding residuals never falsely pass.
        fn volumePreserved(vol: VolStats, nt: usize, sv: SingularBounds, r: f64) bool {
            if (!std.math.isFinite(vol.volume6) or vol.volume6 == 0 or !std.math.isFinite(vol.cubic_sum)) return false;
            const s1 = sv.sigma_max;
            const s2 = s1 * s1;
            const s3 = s2 * s1;
            const nt_f: f64 = @floatFromInt(nt);
            const fp_factor = (64.0 + 4.0 * nt_f) * 6.0 * std.math.floatEps(f64);
            const local_fp_err = fp_factor * vol.cubic_sum;
            const local_min = @abs(vol.volume6) - local_fp_err;
            if (!std.math.isFinite(local_min) or local_min <= 0) return false;
            const det_min = sv.det_abs - 64.0 * std.math.floatEps(f64) * s3;
            if (!std.math.isFinite(det_min) or det_min <= 0) return false;
            const ideal_min = det_min * local_min;
            const geom_pert = (2.0 * r * s2 * vol.area_sum + 4.0 * r * r * s1 * vol.len_sum + 8.0 * r * r * r * nt_f) * (1.0 + 1e-6);
            const transformed_fp_err = fp_factor * (s3 * vol.cubic_sum + geom_pert);
            const total_err = geom_pert + transformed_fp_err;
            return std.math.isFinite(ideal_min) and std.math.isFinite(total_err) and ideal_min > total_err;
        }

        fn serializedToRounded(serialized: []const f32) [12]f32 {
            var rounded: [12]f32 = undefined;
            for (0..3) |row| for (0..4) |col| {
                rounded[4 * row + col] = serialized[4 * col + row];
            };
            return rounded;
        }

        fn preservesPositiveSupportFast(summary: *MeshSummary, vertices: []const f32, indices: []const u32, stride: usize, vertex_offset: u32, count: usize, bounds: [6]f32, linear: mapping.Mat4, serialized: []const f32) bool {
            if (serialized.len != 16) return false;
            summary.ensureTriangles(vertices, indices, stride, vertex_offset, count);
            if (!summary.valid_layout or !summary.all_normals_nonzero or !summary.has_nonzero_normal) return false;
            const sv = singularBounds(linear) orelse return false;
            const delta = allOrdersRowErrors(serializedToRounded(serialized), linear, bounds) orelse return false;
            return allBucketsPreserveCone(summary, linear, sv, delta);
        }

        fn renderedSupportFast(summary: *MeshSummary, vertices: []const f32, indices: []const u32, stride: usize, vertex_offset: u32, count: usize, bounds: [6]f32, linear: mapping.Mat4, serialized: []const f32, closed: bool) bool {
            if (serialized.len != 16) return false;
            summary.ensureTriangles(vertices, indices, stride, vertex_offset, count);
            if (!summary.valid_layout or !summary.has_nonzero_normal) return false;
            const sv = singularBounds(linear) orelse return false;
            const delta = canonicalRowErrors(serializedToRounded(serialized), linear, bounds) orelse return false;
            const r = @sqrt(delta[0] * delta[0] + delta[1] * delta[1] + delta[2] * delta[2]) * (1 + 1e-9);
            if (!std.math.isFinite(r)) return false;
            const max_area_min = sv.sigma_min * sv.sigma_min * summary.max_tri_area;
            const max_area_err = (2 * r * sv.sigma_max * summary.max_tri_edge_sum + 4 * r * r) * (1 + 1e-6);
            if (!std.math.isFinite(max_area_min) or !std.math.isFinite(max_area_err) or max_area_min <= max_area_err) return false;
            if (closed and !volumePreserved(summary.vol_v0, summary.nt, sv, r)) return false;
            return true;
        }

        fn checkDistinctPositionsWithinFast(allocator: std.mem.Allocator, summary: *MeshSummary, vertices: []const f32, indices: []const u32, stride: usize, vertex_offset: u32, count: usize, bounds: [6]f32, rounded: [12]f32, linear: mapping.Mat4, tolerance: f64) bool {
            if (!std.math.isFinite(tolerance) or tolerance < 0) return false;
            summary.ensureDistinctGap(allocator, vertices, indices, stride, vertex_offset, count);
            if (!summary.valid_layout or summary.min_distinct_gap <= 0) return false;
            const sv = singularBounds(linear) orelse return false;
            const delta = canonicalRowErrors(rounded, linear, bounds) orelse return false;
            const r = @sqrt(delta[0] * delta[0] + delta[1] * delta[1] + delta[2] * delta[2]) * (1 + 1e-9);
            if (!std.math.isFinite(r)) return false;
            return sv.sigma_min * summary.min_distinct_gap > 2 * r * (1 + 1e-6);
        }

        /// O(1) sound certificate for `render_tolerance.acceptableWithBounds` (and
        /// zero canonical triangle loss when `zero_loss_out` is set to true).
        fn acceptableOccurrenceFast(summary: *MeshSummary, vertices: []const f32, indices: []const u32, stride: usize, vertex_offset: u32, count: usize, bounds: [6]f32, residual: absolute.Bound, nominal: mapping.Mat4, serialized: []const f32, scale: f64, reference: [3]f64, origin_offset: [3]f64, closed: bool, zero_loss_out: ?*bool) bool {
            if (zero_loss_out) |z| z.* = false;
            if (serialized.len != 16 or !std.math.isFinite(scale) or scale <= 0) return false;
            const rounded = serializedToRounded(serialized);
            const sf = @import("source_frame.zig");
            const tol = @import("render_tolerance.zig");
            var difference: [3]render_rounding.Interval = undefined;
            for (0..3) |axis| {
                const row = rounded[4 * axis ..][0..4].*;
                for (row) |v| if (!std.math.isFinite(v)) return false;
                if (!std.math.isFinite(residual[axis]) or residual[axis] < 0) return false;
                const trans = render_rounding.subtract(render_rounding.multiply(render_rounding.subtract(sf.exact(nominal.m[4 * axis + 3]), sf.exact(reference[axis])), sf.exact(scale)), sf.exact(origin_offset[axis]));
                if (!sf.finite(trans)) return false;
                const roundoff = render_rounding.rowError(row, bounds) orelse return false;
                difference[axis] = render_rounding.subtract(sf.exact(row[3]), trans);
                for (0..3) |col| {
                    const nom = nominal.m[4 * axis + col];
                    if (!std.math.isFinite(nom)) return false;
                    const change = render_rounding.subtract(sf.exact(row[col]), sf.exact(nom));
                    difference[axis] = sf.add(difference[axis], render_rounding.multiply(change, .{ .low = bounds[col], .high = bounds[col + 3] }));
                }
                difference[axis] = sf.add(sf.add(difference[axis], .{ .low = -roundoff, .high = roundoff }), .{ .low = -residual[axis], .high = residual[axis] });
            }
            if (render_rounding.displacement(difference, .{ 0, 0, 0 }) > tol.displacement_metres) return false;
            summary.ensureTriangles(vertices, indices, stride, vertex_offset, count);
            if (!summary.valid_layout or !summary.has_nonzero_normal) return false;
            const sv = singularBounds(nominal) orelse return false;
            const delta = canonicalRowErrors(rounded, nominal, bounds) orelse return false;
            if (!allBucketsPreserveCone(summary, nominal, sv, delta)) return false;
            const r = @sqrt(delta[0] * delta[0] + delta[1] * delta[1] + delta[2] * delta[2]) * (1 + 1e-9);
            if (closed and !volumePreserved(summary.vol_i0, summary.nt, sv, r)) return false;
            if (zero_loss_out) |z| z.* = summary.all_normals_nonzero;
            return true;
        }

        fn renderMinimumAltitude(vertices: []const f32, indices: []const u32, stride: usize, vertex_offset: u32) f64 {
            var feature = std.math.inf(f64);
            var index: usize = 0;
            while (index + 2 < indices.len) : (index += 3) {
                var p: [3][3]f64 = undefined;
                for (0..3) |corner| {
                    const base = @as(usize, indices[index + corner] - vertex_offset) * stride;
                    p[corner] = .{ vertices[base], vertices[base + 1], vertices[base + 2] };
                }
                const a = vec.sub(p[1], p[0]);
                const b = vec.sub(p[2], p[0]);
                const c = vec.sub(p[2], p[1]);
                const longest = @sqrt(render_rounding.maxF64(vec.dot(a, a), render_rounding.maxF64(vec.dot(b, b), vec.dot(c, c))));
                const area = vec.length(vec.cross(a, b));
                if (!std.math.isFinite(longest) or !std.math.isFinite(area) or longest == 0 or area == 0) return 0;
                feature = render_rounding.minF64(feature, area / longest);
            }
            return if (std.math.isFinite(feature)) feature else 0;
        }

        const roundedPoint = @import("render_matrix.zig").roundedPoint;
        const renderedSupport = @import("render_matrix.zig").renderedSupport;

        // Check the final f32 transform after choosing the shared model origin.
        // The existing conservative bound and vertex check remain the fast
        // paths. When a tiny triangle makes that bound inconclusive, check the
        // actual instance position and each triangle's edges and oriented area.
        fn checkRebasedInstance(allocator: ?std.mem.Allocator, vertices: []const f32, indices: []const u32, stride: usize, vertex_offset: u32, count: usize, precision: RenderPrecision, matrix: mapping.Mat4, unit_scale: f64, reference: [3]f64, origin_offset: [3]f64) error{ GeometryTooLarge, IncompleteGeometry, OutOfMemory }!void {
            return checkRebasedInstanceReportedCached(allocator, null, null, vertices, indices, stride, vertex_offset, count, precision, matrix, unit_scale, reference, origin_offset, null);
        }

        fn checkRebasedInstanceReported(allocator: ?std.mem.Allocator, vertices: []const f32, indices: []const u32, stride: usize, vertex_offset: u32, count: usize, precision: RenderPrecision, matrix: mapping.Mat4, unit_scale: f64, reference: [3]f64, origin_offset: [3]f64, detail: ?*geom.diagnostics.Detail) error{ GeometryTooLarge, IncompleteGeometry, OutOfMemory }!void {
            return checkRebasedInstanceReportedCached(allocator, null, null, vertices, indices, stride, vertex_offset, count, precision, matrix, unit_scale, reference, origin_offset, detail);
        }

        /// O(1) sound certificate for `checkRebasedInstanceReported` when a cached
        /// `MeshSummary` and uploaded `bounds` are available. Returns true only when
        /// every check in `checkRebasedInstanceReported` is mathematically guaranteed
        /// to succeed; false falls back to the exact per-vertex/per-triangle check.
        fn checkRebasedInstanceSummaryFast(allocator: std.mem.Allocator, summary: *MeshSummary, bounds: [6]f32, vertices: []const f32, indices: []const u32, stride: usize, vertex_offset: u32, count: usize, precision: RenderPrecision, matrix: mapping.Mat4, rounded: [12]f32, ideal_translation: [3]f64) bool {
            summary.ensureTriangles(vertices, indices, stride, vertex_offset, count);
            if (!summary.valid_layout or !summary.all_normals_nonzero or !summary.has_nonzero_normal) return false;
            const sv = singularBounds(matrix) orelse return false;
            const edge_delta = canonicalRowErrors(rounded, matrix, bounds) orelse return false;
            const r_edge = @sqrt(edge_delta[0] * edge_delta[0] + edge_delta[1] * edge_delta[1] + edge_delta[2] * edge_delta[2]) * (1 + 1e-9);
            if (!std.math.isFinite(r_edge)) return false;
            var point_err: [3]f64 = undefined;
            var max_point_err: f64 = 0;
            for (0..3) |row| {
                const t_err = @abs(ideal_translation[row] - @as(f64, rounded[4 * row + 3]));
                const p_err = (edge_delta[row] + t_err) * (1 + 1e-9);
                if (!std.math.isFinite(p_err)) return false;
                point_err[row] = p_err;
                max_point_err = render_rounding.maxF64(max_point_err, p_err);
            }
            const floor = render_rounding.minF64(precision.declared, 0.0001);
            // 1. Per-axis displacement against sound witness-vertex lower bounds
            // on the transformed mesh extent (never overestimating a thin axis).
            var w_min: [3]f64 = @splat(std.math.inf(f64));
            var w_max: [3]f64 = @splat(-std.math.inf(f64));
            for (summary.witness_verts[0..summary.witness_count]) |wv| {
                const tp = matrix.transformVec(.{ wv[0], wv[1], wv[2] });
                for (0..3) |axis| {
                    if (!std.math.isFinite(tp[axis])) return false;
                    w_min[axis] = render_rounding.minF64(w_min[axis], tp[axis]);
                    w_max[axis] = render_rounding.maxF64(w_max[axis], tp[axis]);
                }
            }
            for (0..3) |axis| {
                const w_span = render_rounding.maxF64(0, (w_max[axis] - w_min[axis]) * (1.0 - 1e-12));
                const axis_limit = @import("render_tolerance.zig").relative(w_span, precision.declared);
                if (point_err[axis] > axis_limit) return false;
            }
            const tri_limit = @import("render_tolerance.zig").relative(sv.sigma_min * summary.min_longest_edge, precision.declared);
            if (max_point_err > tri_limit) return false;
            // 2. Per-triangle edge error <= relative(length, declared).
            const edge_limit = @import("render_tolerance.zig").relative(sv.sigma_min * summary.min_edge_len, precision.declared);
            if (2 * r_edge > edge_limit) return false;
            // 3. Per-triangle area error <= area / 1024 + floor * (|e0| + |e1|) + floor^2.
            if (2 * r_edge > floor) {
                const excess_lin = (2 * r_edge - floor) * sv.sigma_max;
                const excess_quad = render_rounding.maxF64(0, 4 * r_edge * r_edge - floor * floor) / summary.min_edge_sum;
                const area_margin = sv.sigma_min * sv.sigma_min * summary.min_area_over_edge_sum / 1024.0;
                if (!std.math.isFinite(excess_lin + excess_quad) or excess_lin + excess_quad > area_margin) return false;
            }
            // 4. Positive orientation + 5-degree cone (all-orders, covering both singleton and Gate A).
            const all_delta = allOrdersRowErrors(rounded, matrix, bounds) orelse return false;
            if (!allBucketsPreserveCone(summary, matrix, sv, all_delta)) return false;
            // 5. Distinct vertex positions do not collapse.
            return checkDistinctPositionsWithinFast(allocator, summary, vertices, indices, stride, vertex_offset, count, bounds, rounded, matrix, @import("render_tolerance.zig").seam(precision.declared));
        }

        fn checkRebasedInstanceReportedCached(allocator: ?std.mem.Allocator, summary_opt: ?*MeshSummary, bounds_opt: ?[6]f32, vertices: []const f32, indices: []const u32, stride: usize, vertex_offset: u32, count: usize, precision: RenderPrecision, matrix: mapping.Mat4, unit_scale: f64, reference: [3]f64, origin_offset: [3]f64, detail: ?*geom.diagnostics.Detail) error{ GeometryTooLarge, IncompleteGeometry, OutOfMemory }!void {
            var rounded: [12]f32 = undefined;
            var ideal_translation: [3]f64 = undefined;
            var error_bound: f64 = 0;
            var singleton_domain = true;
            for (0..3) |row| {
                ideal_translation[row] = (matrix.m[4 * row + 3] - reference[row]) * unit_scale - origin_offset[row];
                const translation: f32 = @floatCast(ideal_translation[row]);
                if (!std.math.isFinite(translation)) return error.GeometryTooLarge;
                rounded[4 * row + 3] = translation;
                singleton_domain = singleton_domain and (translation == 0 or @abs(translation) >= 0x1p-126);
                var bound = @abs(@as(f64, translation) - ideal_translation[row]);
                var magnitude = @abs(@as(f64, translation));
                var active: usize = 0;
                for (0..3) |column| {
                    const value: f32 = @floatCast(matrix.m[4 * row + column]);
                    if (!std.math.isFinite(value)) return error.GeometryTooLarge;
                    rounded[4 * row + column] = value;
                    if (value != 0) {
                        active += 1;
                        singleton_domain = singleton_domain and @abs(value) == 1;
                    }
                    bound += @abs(@as(f64, value) - matrix.m[4 * row + column]) * precision.magnitude[column];
                    magnitude += @abs(@as(f64, value)) * precision.magnitude[column];
                }
                singleton_domain = singleton_domain and active <= 1;
                error_bound = render_rounding.maxF64(error_bound, bound + 4 * std.math.floatEps(f32) * magnitude + 4 * @as(f64, std.math.floatTrueMin(f32)));
            }
            const x = matrix.transformVec(.{ 1, 0, 0 });
            const y = matrix.transformVec(.{ 0, 1, 0 });
            const z = matrix.transformVec(.{ 0, 0, 1 });
            const maximum = render_rounding.maxF64(vec.length(x), render_rounding.maxF64(vec.length(y), vec.length(z)));
            const det = @abs(vec.dot(x, vec.cross(y, z)));
            if (!std.math.isFinite(maximum) or !std.math.isFinite(det) or maximum == 0 or det == 0) return error.IncompleteGeometry;
            if (!std.math.isFinite(precision.minimum_altitude) or precision.minimum_altitude <= 0) return error.IncompleteGeometry;
            const minimum_scale = if (matrix.isRigid()) 1 else det / (3 * maximum * maximum);
            const tolerance = precision.minimum_altitude * minimum_scale / 1024;
            if (error_bound <= tolerance) return;
            if (bounds_opt) |bounds| {
                // Tighter O(1) canonical rounding bound before scanning vertices.
                if (canonicalRowErrors(rounded, matrix, bounds)) |canon_err| {
                    var max_err: f64 = 0;
                    for (0..3) |row| {
                        const t_err = @abs(ideal_translation[row] - @as(f64, rounded[4 * row + 3]));
                        max_err = render_rounding.maxF64(max_err, (canon_err[row] + t_err) * (1 + 1e-9));
                    }
                    if (max_err <= tolerance) return;
                }
                if (allocator) |full_alloc| if (summary_opt) |summary| {
                    if (checkRebasedInstanceSummaryFast(full_alloc, summary, bounds, vertices, indices, stride, vertex_offset, count, precision, matrix, rounded, ideal_translation)) return;
                };
            }
            var axis_error: [3]f64 = @splat(0);
            for (0..count) |index| {
                const base = index * stride;
                const point = [3]f32{ vertices[base], vertices[base + 1], vertices[base + 2] };
                const actual = try roundedPoint(point, rounded);
                // As in render_matrix's gate A, these rows reduce every
                // supported association/contraction to the same one addition.
                // Exclude DAZ/FTZ-sensitive inputs and results from that proof.
                for (point) |q| singleton_domain = singleton_domain and (q == 0 or @abs(q) >= 0x1p-126);
                for (actual) |q| singleton_domain = singleton_domain and (q == 0 or @abs(q) >= 0x1p-126);
                const relative_ideal = matrix.transformVec(.{ point[0], point[1], point[2] });
                for (0..3) |row| {
                    const i = 4 * row;
                    // Subtract the f32 translation before adding it to the
                    // ideal point: even f64 can lose local detail at huge
                    // offsets, falsely making a collapsed point look exact.
                    const actual_relative = actual[row] - @as(f64, rounded[i + 3]);
                    const ideal_relative = relative_ideal[row] + (ideal_translation[row] - @as(f64, rounded[i + 3]));
                    axis_error[row] = render_rounding.maxF64(axis_error[row], @abs(actual_relative - ideal_relative));
                }
            }
            if (render_rounding.maxF64(axis_error[0], render_rounding.maxF64(axis_error[1], axis_error[2])) <= tolerance) return;
            const full_allocator = allocator orelse return error.IncompleteGeometry;

            // Keep displacement bounded in each axis against its extent.
            // For an axis with zero extent, use the smallest nonzero extent.
            // This retains the shared-origin guard without comparing rounding
            // in one axis to an unrelated, possibly tiny span in another.
            var bounds_min: [3]f64 = @splat(std.math.inf(f64));
            var bounds_max: [3]f64 = @splat(-std.math.inf(f64));
            for (0..count) |index| {
                const base = index * stride;
                const local: [3]f32 = .{ vertices[base], vertices[base + 1], vertices[base + 2] };
                const point = matrix.transformVec(.{ local[0], local[1], local[2] });
                for (0..3) |axis| {
                    bounds_min[axis] = render_rounding.minF64(bounds_min[axis], point[axis]);
                    bounds_max[axis] = render_rounding.maxF64(bounds_max[axis], point[axis]);
                }
            }
            var extent = std.math.inf(f64);
            for (0..3) |axis| {
                const span = bounds_max[axis] - bounds_min[axis];
                if (span > 0) extent = render_rounding.minF64(extent, span);
            }
            if (!std.math.isFinite(extent)) return error.IncompleteGeometry;
            var floor_recovery = false;
            for (0..3) |axis| {
                const span = bounds_max[axis] - bounds_min[axis];
                const length = if (span > 0) span else extent;
                if (axis_error[axis] > @import("render_tolerance.zig").relative(length, precision.declared)) return error.IncompleteGeometry;
                floor_recovery = floor_recovery or axis_error[axis] > length / 1024;
            }

            var index: usize = 0;
            while (index + 2 < indices.len) : (index += 3) {
                var source: [3][3]f64 = undefined;
                var actual: [3][3]f64 = undefined;
                var triangle_error: f64 = 0;
                for (0..3) |corner| {
                    const base = @as(usize, indices[index + corner] - vertex_offset) * stride;
                    const point: [3]f32 = .{ vertices[base], vertices[base + 1], vertices[base + 2] };
                    source[corner] = .{ point[0], point[1], point[2] };
                    actual[corner] = try roundedPoint(point, rounded);
                    const relative_ideal = matrix.transformVec(source[corner]);
                    for (0..3) |row| {
                        const translation = @as(f64, rounded[4 * row + 3]);
                        const actual_relative = actual[corner][row] - translation;
                        const ideal_relative = relative_ideal[row] + (ideal_translation[row] - translation);
                        triangle_error = render_rounding.maxF64(triangle_error, @abs(actual_relative - ideal_relative));
                    }
                }
                var expected_edges: [3][3]f64 = undefined;
                var actual_edges: [3][3]f64 = undefined;
                var longest: f64 = 0;
                for (0..3) |edge| {
                    const next = (edge + 1) % 3;
                    expected_edges[edge] = matrix.transformVec(vec.sub(source[next], source[edge]));
                    actual_edges[edge] = vec.sub(actual[next], actual[edge]);
                    const length = vec.length(expected_edges[edge]);
                    const edge_error = vec.length(vec.sub(actual_edges[edge], expected_edges[edge]));
                    if (!std.math.isFinite(length) or length == 0 or edge_error > @import("render_tolerance.zig").relative(length, precision.declared)) {
                        if (std.math.isFinite(length) and length > 0) {
                            if (detail) |d| d.* = .render_precision;
                        }
                        return error.IncompleteGeometry;
                    }
                    longest = render_rounding.maxF64(longest, length);
                    floor_recovery = floor_recovery or edge_error > length / 1024;
                }
                // A big bounding box must not mask a displaced small feature.
                if (triangle_error > @import("render_tolerance.zig").relative(longest, precision.declared)) {
                    if (detail) |d| d.* = .render_precision;
                    return error.IncompleteGeometry;
                }
                floor_recovery = floor_recovery or triangle_error > longest / 1024;
                // Use the same first-corner edges as gate A. Negating the
                // third edge preserves its already-computed linear transform.
                const expected_normal = vec.cross(expected_edges[0], vec.scale(expected_edges[2], -1));
                const actual_normal = vec.cross(actual_edges[0], vec.scale(actual_edges[2], -1));
                const area = vec.length(expected_normal);
                const floor = render_rounding.minF64(precision.declared, 0.0001);
                const area_budget = area / 1024 + floor * (vec.length(expected_edges[0]) + vec.length(expected_edges[1])) + floor * floor;
                const area_error = vec.length(vec.sub(actual_normal, expected_normal));
                if (!std.math.isFinite(area) or area == 0 or vec.dot(actual_normal, expected_normal) <= 0 or area_error > area_budget) return error.IncompleteGeometry;
                if (singleton_domain and area_error > area / 1024) {
                    const sideways = vec.length(vec.cross(expected_normal, actual_normal));
                    if (!std.math.isFinite(sideways) or sideways > (0.087488663525924 * (1 - 1e-10)) * vec.dot(actual_normal, expected_normal)) {
                        if (detail) |d| d.* = .render_precision;
                        return error.IncompleteGeometry;
                    }
                }
                floor_recovery = floor_recovery or area_error > area / 1024;
            }

            // Every success purchased by the floor must pass gate A, including
            // mapped legacy occurrences that have no final source marker.
            // Singleton rows were proved above in the existing vertex/triangle
            // traversal: every facet has positive support, and either its old
            // 1/1024 area bound implies the cone or the cone was checked directly.
            // General rows still require the full supported-domain gate A.
            if (floor_recovery and !singleton_domain) {
                var serialized: [16]f32 = @splat(0);
                serialized[15] = 1;
                for (0..3) |row| for (0..4) |column| {
                    serialized[4 * column + row] = rounded[4 * row + column];
                };
                if (!try @import("render_matrix.zig").preservesPositiveSupport(vertices, stride, vertices, stride, count, indices, vertex_offset, matrix, &serialized)) {
                    if (detail) |d| d.* = .render_precision;
                    return error.IncompleteGeometry;
                }
            }

            @import("render_matrix.zig").checkDistinctPositionsWithin(full_allocator, vertices, indices, stride, vertex_offset, count, rounded, matrix, @import("render_tolerance.zig").seam(precision.declared)) catch |err| {
                if (err == error.IncompleteGeometry) {
                    if (detail) |d| d.* = .render_precision;
                }
                return err;
            };
        }

        fn matrixPreview(matrix: mapping.Mat4, scale: f64, reference: [3]f64, offset: ?[3]f64) ?[16]f32 {
            var output: [16]f32 = undefined;
            for (0..4) |row| for (0..4) |column| {
                const v: f32 = @floatCast(@import("render_matrix.zig").component(matrix, row, column, scale, reference, offset));
                if (!std.math.isFinite(v)) return null;
                output[4 * column + row] = v;
            };
            return output;
        }

        fn acceptableRender(vertices: []const f32, corners: []const u32, stride: usize, offset: u32, count: usize, residual: absolute.Bound, nominal: mapping.Mat4, serialized: []const f32, scale: f64, reference: [3]f64, origin_offset: [3]f64, closed: bool, uploaded_bounds: [6]f32) bool {
            if (builtin.is_test) test_render_evaluations += 1;
            return @import("render_tolerance.zig").acceptableWithBounds(vertices, corners, stride, offset, count, nominal, serialized, scale, reference, origin_offset, residual, closed, uploaded_bounds);
        }

        fn sourceFailure(report: ?*geom.diagnostics.Report, err: RenderBuildError) RenderBuildError {
            if (report) |observed| observed.fatal(switch (err) {
                error.OutOfMemory => .out_of_memory,
                error.GeometryTooLarge => .resource_limit,
                error.Cancelled => .cancelled,
                else => .invalid_geometry,
            });
            return err;
        }

        const SharedGeometryKey = struct {
            representation_map_id: u64,
            item_id: u64,
            sampling_level: u8,
            anchored: bool,
        };

        fn appendChecked(comptime T: type, abi_allocator: std.mem.Allocator, list: *std.ArrayListUnmanaged(T), value: T) RenderBuildError!void {
            if (list.items.len >= std.math.maxInt(u32)) return error.GeometryTooLarge;
            try list.append(abi_allocator, value);
        }

        inline fn renderFloat(value: f64, report: ?*geom.diagnostics.Report) RenderBuildError!f32 {
            const result: f32 = @floatCast(value);
            if (!std.math.isFinite(result)) {
                if (report) |observed| observed.fatal(.resource_limit);
                return error.GeometryTooLarge;
            }
            return result;
        }

        fn renderBound(value: f64, upper: bool, report: ?*geom.diagnostics.Report) RenderBuildError!f32 {
            return render_rounding.outward(value, upper) orelse {
                if (report) |observed| observed.fatal(.resource_limit);
                return error.GeometryTooLarge;
            };
        }

        fn appendMatrix(abi_allocator: std.mem.Allocator, list: *std.ArrayListUnmanaged(f32), matrix: mapping.Mat4, unit_scale: f64, reference: [3]f64, origin_offset: ?[3]f64, report: ?*geom.diagnostics.Report) RenderBuildError!void {
            if (list.items.len > std.math.maxInt(u32) - 16) return error.GeometryTooLarge;
            // Mat4 is row-major internally; the ABI is column-major.
            for (0..4) |column| {
                for (0..4) |row| {
                    const value = @import("render_matrix.zig").component(matrix, row, column, unit_scale, reference, origin_offset);
                    try list.append(abi_allocator, try renderFloat(value, report));
                }
            }
        }

        fn determinant(matrix: mapping.Mat4) f64 {
            return matrix.m[0] * (matrix.m[5] * matrix.m[10] - matrix.m[6] * matrix.m[9]) -
                matrix.m[1] * (matrix.m[4] * matrix.m[10] - matrix.m[6] * matrix.m[8]) +
                matrix.m[2] * (matrix.m[4] * matrix.m[9] - matrix.m[5] * matrix.m[8]);
        }

        inline fn updateBounds(bounds: *[6]f64, point: [3]f64) void {
            if (point[0] < bounds[0]) bounds[0] = point[0];
            if (point[1] < bounds[1]) bounds[1] = point[1];
            if (point[2] < bounds[2]) bounds[2] = point[2];
            if (point[0] > bounds[3]) bounds[3] = point[0];
            if (point[1] > bounds[4]) bounds[4] = point[1];
            if (point[2] > bounds[5]) bounds[5] = point[2];
        }

        fn meshToWorld(group: *const geom.ItemMesh) mapping.Mat4 {
            const mesh_to_product = if (group.map_transform_baked) mapping.Mat4.identity() else group.map_transform;
            return mapping.Mat4.mul(group.placement_transform, mesh_to_product);
        }

        /// Tight bounds in metres relative to the batch reference. Use the
        /// same calculation for admission and upload, including baked maps.
        fn extendGroupBounds(product_bounds: *[6]f64, group: *const geom.ItemMesh, mesh_to_world: mapping.Mat4, bounds_reference: [3]f64, unit_scale: f64) error{GeometryTooLarge}!void {
            const ref_delta = [3]f64{
                mesh_to_world.m[3] - bounds_reference[0],
                mesh_to_world.m[7] - bounds_reference[1],
                mesh_to_world.m[11] - bounds_reference[2],
            };
            var fast_bounds_done = false;
            if (group.mesh.raw_bounds) |rb| {
                // Exact O(1) bounds for finite signed-axis linear transforms (identity,
                // 90-degree rotations, axis reflections): bit-identical to scanning all verts.
                const m = mesh_to_world.m;
                var active_col: [3]usize = undefined;
                var active_sign: [3]f64 = undefined;
                var is_signed = true;
                for (0..3) |row| {
                    var found = false;
                    for (0..3) |col| {
                        const c = m[row * 4 + col];
                        if (c == 0) continue;
                        if (found or (c != 1 and c != -1)) {
                            is_signed = false;
                            break;
                        }
                        found = true;
                        active_col[row] = col;
                        active_sign[row] = c;
                    }
                    if (!found or !is_signed) {
                        is_signed = false;
                        break;
                    }
                }
                if (is_signed) {
                    var lo: [3]f64 = undefined;
                    var hi: [3]f64 = undefined;
                    for (0..3) |row| {
                        const col = active_col[row];
                        const d_lo = if (active_sign[row] > 0) @as(f64, rb[col]) else -@as(f64, rb[col + 3]);
                        const d_hi = if (active_sign[row] > 0) @as(f64, rb[col + 3]) else -@as(f64, rb[col]);
                        lo[row] = (d_lo + ref_delta[row]) * unit_scale;
                        hi[row] = (d_hi + ref_delta[row]) * unit_scale;
                        if (!std.math.isFinite(lo[row]) or !std.math.isFinite(hi[row])) return error.GeometryTooLarge;
                    }
                    updateBounds(product_bounds, lo);
                    updateBounds(product_bounds, hi);
                    fast_bounds_done = true;
                }
            }
            if (!fast_bounds_done) {
                const m = mesh_to_world.m;
                const V = @Vector(4, f64);
                const inf_v: V = @splat(std.math.inf(f64));
                var vx_lo: V = @splat(std.math.inf(f64));
                var vx_hi: V = @splat(-std.math.inf(f64));
                var vy_lo: V = @splat(std.math.inf(f64));
                var vy_hi: V = @splat(-std.math.inf(f64));
                var vz_lo: V = @splat(std.math.inf(f64));
                var vz_hi: V = @splat(-std.math.inf(f64));
                const m00: V = @splat(m[0]);
                const m01: V = @splat(m[1]);
                const m02: V = @splat(m[2]);
                const m10: V = @splat(m[4]);
                const m11: V = @splat(m[5]);
                const m12: V = @splat(m[6]);
                const m20: V = @splat(m[8]);
                const m21: V = @splat(m[9]);
                const m22: V = @splat(m[10]);
                const verts = group.mesh.verts;
                const nv: usize = group.mesh.nv;
                var vi: usize = 0;
                if (unit_scale > 0) {
                    while (vi + 4 <= nv) : (vi += 4) {
                        const b = vi * 3;
                        const px: V = .{ verts[b], verts[b + 3], verts[b + 6], verts[b + 9] };
                        const py: V = .{ verts[b + 1], verts[b + 4], verts[b + 7], verts[b + 10] };
                        const pz: V = .{ verts[b + 2], verts[b + 5], verts[b + 8], verts[b + 11] };
                        const dx = m00 * px + m01 * py + m02 * pz;
                        const dy = m10 * px + m11 * py + m12 * pz;
                        const dz = m20 * px + m21 * py + m22 * pz;
                        if (!@reduce(.And, @abs(dx) < inf_v) or !@reduce(.And, @abs(dy) < inf_v) or !@reduce(.And, @abs(dz) < inf_v)) return error.GeometryTooLarge;
                        vx_lo = @min(vx_lo, dx);
                        vx_hi = @max(vx_hi, dx);
                        vy_lo = @min(vy_lo, dy);
                        vy_hi = @max(vy_hi, dy);
                        vz_lo = @min(vz_lo, dz);
                        vz_hi = @max(vz_hi, dz);
                    }
                    if (vi > 0) {
                        const lo = [3]f64{
                            (@reduce(.Min, vx_lo) + ref_delta[0]) * unit_scale,
                            (@reduce(.Min, vy_lo) + ref_delta[1]) * unit_scale,
                            (@reduce(.Min, vz_lo) + ref_delta[2]) * unit_scale,
                        };
                        const hi = [3]f64{
                            (@reduce(.Max, vx_hi) + ref_delta[0]) * unit_scale,
                            (@reduce(.Max, vy_hi) + ref_delta[1]) * unit_scale,
                            (@reduce(.Max, vz_hi) + ref_delta[2]) * unit_scale,
                        };
                        for (0..3) |axis| {
                            if (!std.math.isFinite(lo[axis]) or !std.math.isFinite(hi[axis])) return error.GeometryTooLarge;
                        }
                        updateBounds(product_bounds, lo);
                        updateBounds(product_bounds, hi);
                    }
                }
                while (vi < nv) : (vi += 1) {
                    const base = vi * 3;
                    const displacement = mesh_to_world.transformVec(.{
                        verts[base],
                        verts[base + 1],
                        verts[base + 2],
                    });
                    const sx = (displacement[0] + ref_delta[0]) * unit_scale;
                    const sy = (displacement[1] + ref_delta[1]) * unit_scale;
                    const sz = (displacement[2] + ref_delta[2]) * unit_scale;
                    if (!std.math.isFinite(sx) or !std.math.isFinite(sy) or !std.math.isFinite(sz)) return error.GeometryTooLarge;
                    updateBounds(product_bounds, .{ sx, sy, sz });
                }
            }
        }

        fn walkedBounds(groups: []const geom.ItemMesh, reference: [3]f64, scale: f64) ?[6]f64 {
            var bounds = empty_bounds;
            for (groups) |*group| {
                if (group.mesh.nv == 0 or group.mesh.nt == 0) continue;
                // Leave any failure to upload for normal attribution and rollback.
                extendGroupBounds(&bounds, group, meshToWorld(group), reference, scale) catch return null;
            }
            return if (bounds[0] <= bounds[3]) bounds else null;
        }

        fn exceedsBatchSpan(current: [6]f64, candidate: [6]f64) bool {
            // Aim for at most 4 km from the midpoint. This is a batching
            // heuristic only. The final serialized transforms still need proof.
            var combined = current;
            updateBounds(&combined, candidate[0..3].*);
            updateBounds(&combined, candidate[3..6].*);
            return vec.distance(combined[0..3].*, combined[3..6].*) > 8000;
        }

        fn ownList(comptime T: type, abi_allocator: std.mem.Allocator, list: *std.ArrayListUnmanaged(T)) RenderBuildError![]T {
            return list.toOwnedSlice(abi_allocator) catch return error.OutOfMemory;
        }

        fn renderStorageBytes(storage: *const RenderStorage) usize {
            var total: usize = 0;
            for (storage.vertex_chunks.spans) |span| total += @as(usize, @intCast(span.len)) * @sizeOf(f32);
            for (storage.index_chunks.spans) |span| total += @as(usize, @intCast(span.len)) * @sizeOf(u32);
            inline for (@typeInfo(RenderStorage).@"struct".field_names) |field_name| {
                const Field = @TypeOf(@field(storage, field_name));
                if (Field != ChunkStorage(f32) and Field != ChunkStorage(u32)) {
                    const slice = @field(storage, field_name);
                    total += slice.len * @sizeOf(std.meta.Child(Field));
                }
            }
            return total;
        }

        pub fn buildSelectedReportedQuality(abi_allocator: std.mem.Allocator, geom_file: *parser.IfcFile, model: anytype, flags: u32, cancellation: ?*const std.atomic.Value(u32), express_ids: ?[]const u64, report: ?*geom.diagnostics.Report, quality: ?curve_quality.Options, execution: Execution) RenderBuildError!Result {
            return buildSelectedWithFrame(abi_allocator, geom_file, model, flags, cancellation, express_ids, report, quality, execution, false, .{});
        }

        /// GLB chooses its frame automatically; explicit prepare APIs do not.
        pub fn buildSelectedForGlb(abi_allocator: std.mem.Allocator, geom_file: *parser.IfcFile, model: anytype, flags: u32, cancellation: ?*const std.atomic.Value(u32), express_ids: ?[]const u64, report: ?*geom.diagnostics.Report, quality: ?curve_quality.Options, execution: Execution) RenderBuildError!Result {
            return buildSelectedWithFrame(abi_allocator, geom_file, model, flags, cancellation, express_ids, report, quality, execution, true, .{});
        }

        pub fn buildSelectedWithFrame(abi_allocator: std.mem.Allocator, geom_file: *parser.IfcFile, model: anytype, flags: u32, cancellation: ?*const std.atomic.Value(u32), express_ids: ?[]const u64, report: ?*geom.diagnostics.Report, quality: ?curve_quality.Options, execution: Execution, auto_glb_frame: bool, selector: @import("representation.zig").Selector) RenderBuildError!Result {
            try selector.validate();
            if (cancellation) |token| if (token.load(.acquire) != 0) return error.Cancelled;
            var selected: std.AutoHashMapUnmanaged(u64, void) = .empty;
            defer selected.deinit(abi_allocator);
            if (express_ids) |ids| {
                for (ids) |id| try selected.put(abi_allocator, id, {});
            }
            var preparation = geom.PreparationContext.initWithQuality(
                abi_allocator,
                geom_file,
                shared_geometry_cache_budget_bytes,
                quality,
            ) catch |err| {
                if (report) |r| switch (err) {
                    error.OutOfMemory => r.fatal(.out_of_memory),
                    error.GeometryTooLarge => r.fatal(.resource_limit),
                    else => {},
                };
                return err;
            };
            defer preparation.deinit();

            var product_scratch = initScratch(abi_allocator);
            defer product_scratch.deinit();

            var colors = color_mod.ColorIndex.build(geom_file, abi_allocator) catch
                return error.OutOfMemory;
            defer colors.deinit(abi_allocator);
            return buildWithContext(abi_allocator, geom_file, model, flags, cancellation, report, .{
                .preparation = &preparation,
                .product_scratch = &product_scratch,
                .colors = &colors,
                .selection = if (express_ids == null) null else &selected,
                .auto_glb_frame = auto_glb_frame,
                .selector = selector,
                .execution = execution,
            }, null);
        }

        /// Whole-revision counts for mapped-mesh cache admission.
        pub const MappedCounts = struct {
            mapped_items: usize,
            representation_maps: usize,
            /// M6 B1: enable the cache from the start, as the displayed full
            /// scene ran it, when the preflight alone would not.
            force_cache: bool = false,
        };

        /// The mapped-mesh cache decision of one scoped preparation. Normals
        /// are in the legacy cached mode, so an admission change between two
        /// revisions can change untouched products' mapped normals; scene
        /// consumers compare this record and route a change to a full refresh.
        pub const CacheOutcome = struct {
            /// The whole-revision sharing-ratio preflight admitted the cache.
            preflight_enabled: bool = false,
            /// Enabled after preparation (preflight, or re-enabled for
            /// products that share a representation) and not bailed out.
            enabled: bool = false,
            bailed_out: bool = false,
            hits: usize = 0,
            misses: usize = 0,
            evictions: usize = 0,
        };

        /// Prepare a scoped live projection of an edited revision. Identical to
        /// `buildSelectedReportedQuality` except that cache admission uses the
        /// revision's whole-model mapped counts, as a save/reopen would see
        /// them, rather than the rows present in the scoped projection.
        pub fn buildScoped(abi_allocator: std.mem.Allocator, geom_file: *parser.IfcFile, model: anytype, flags: u32, cancellation: ?*const std.atomic.Value(u32), express_ids: ?[]const u64, report: ?*geom.diagnostics.Report, quality: ?curve_quality.Options, counts: MappedCounts, outcome: ?*CacheOutcome, frame: ?*RenderFrame, execution: Execution) RenderBuildError!Result {
            if (cancellation) |token| if (token.load(.acquire) != 0) return error.Cancelled;
            var selected: std.AutoHashMapUnmanaged(u64, void) = .empty;
            defer selected.deinit(abi_allocator);
            if (express_ids) |ids| {
                for (ids) |id| try selected.put(abi_allocator, id, {});
            }
            var preparation = geom.PreparationContext.initWithQuality(abi_allocator, geom_file, shared_geometry_cache_budget_bytes, quality) catch |err| {
                if (report) |r| switch (err) {
                    error.OutOfMemory => r.fatal(.out_of_memory),
                    error.GeometryTooLarge => r.fatal(.resource_limit),
                    else => {},
                };
                return err;
            };
            defer preparation.deinit();
            preparation.map_meshes.deinit();
            preparation.map_meshes = mesh_cache.MapMeshCache.initForCountsWithBudget(abi_allocator, counts.mapped_items, counts.representation_maps, shared_geometry_cache_budget_bytes);
            const preflight_enabled = !preparation.map_meshes.disabled.load(.acquire);
            if (counts.force_cache and counts.mapped_items != 0) preparation.map_meshes.disabled.store(false, .release);
            defer if (outcome) |out| {
                const cache = &preparation.map_meshes;
                out.* = .{
                    .preflight_enabled = preflight_enabled,
                    .enabled = !cache.disabled.load(.acquire) and !cache.bailed_out,
                    .bailed_out = cache.bailed_out,
                    .hits = cache.hits,
                    .misses = cache.misses,
                    .evictions = cache.evictions,
                };
            };
            var product_scratch = initScratch(abi_allocator);
            defer product_scratch.deinit();
            var colors = color_mod.ColorIndex.build(geom_file, abi_allocator) catch return error.OutOfMemory;
            defer colors.deinit(abi_allocator);
            return buildWithContext(abi_allocator, geom_file, model, flags, cancellation, report, .{
                .preparation = &preparation,
                .product_scratch = &product_scratch,
                .colors = &colors,
                .selection = if (express_ids == null) null else &selected,
                .frame = frame,
                .execution = execution,
            }, null);
        }

        /// Internal reusable state for the owned batch API. No cached allocation
        /// escapes into the result; all result arrays use abi_allocator.
        pub const BuildContext = struct {
            preparation: *geom.PreparationContext,
            product_scratch: *ReusableScratchAllocator,
            colors: *const color_mod.ColorIndex,
            selection: ?*const std.AutoHashMapUnmanaged(u64, void),
            auto_glb_frame: bool = false,
            /// Limit flag of an allocator backing `product_scratch`, such as the
            /// batch scratch cap. Its exhaustion is also product-local.
            scratch_backing_limit: ?*bool = null,
            /// Live scoped preparations only (M6 B1): fixed and captured frame.
            frame: ?*RenderFrame = null,
            selector: @import("representation.zig").Selector = .{},
            execution: Execution = .{},
            /// Batches of one iterator only.
            stream: ?*Stream = null,
        };

        pub const BatchControl = struct {
            next_row: usize = 0,
            output: *LimitedAllocator,
            target_bytes: usize,
            chunk_bytes: usize,
        };

        /// The cache's IFC preflight counts MappedItem records, but several
        /// products can reference the same mapped representation record. Admit
        /// that sharing before the first lookup; the normal hit-rate bailout
        /// still disables the cache if the actual leaves are not reused.
        fn enableCacheForRepeatedProducts(file: *const parser.IfcFile, preparation: *geom.PreparationContext, opts: geom_scope.ConvertGeomOptions, selection: ?*const std.AutoHashMapUnmanaged(u64, void), cancellation: ?*const std.atomic.Value(u32)) RenderBuildError!void {
            const cache = &preparation.map_meshes;
            if (!cache.disabled.load(.acquire) or cache.mapped_items == 0 or cache.budget_bytes == 0 or cache.hits != 0 or cache.misses != 0) return;
            // A fixed bloom filter has no false negatives. Verify possible
            // repeats against earlier products, with at most eight rescans;
            // after that, enable the adaptive cache rather than miss sharing.
            var seen: [128]u64 = @splat(0);
            var confirmations: usize = 0;
            var filter = geom_scope.ProductFilter.init(file, opts);
            for (0..file.instanceCount()) |index| {
                if (cancellation) |token| if (token.load(.acquire) != 0) return error.Cancelled;
                if (selection) |selected| if (!selected.contains(file.ids.items[index])) continue;
                if (!filter.matchesAt(index)) continue;
                const representation = file.instanceAt(index).refIdAt(6) orelse continue;
                const hash = std.hash.Wyhash.hash(0, std.mem.asBytes(&representation));
                const first: usize = @intCast(hash & 8191);
                const second: usize = @intCast((hash >> 13) & 8191);
                const first_mask = @as(u64, 1) << @intCast(first & 63);
                const second_mask = @as(u64, 1) << @intCast(second & 63);
                const possible_repeat = seen[first >> 6] & first_mask != 0 and seen[second >> 6] & second_mask != 0;
                seen[first >> 6] |= first_mask;
                seen[second >> 6] |= second_mask;
                if (!possible_repeat) continue;
                if (confirmations == 8) {
                    cache.disabled.store(false, .release);
                    return;
                }
                confirmations += 1;
                var prior_filter = geom_scope.ProductFilter.init(file, opts);
                for (0..index) |prior| {
                    if (cancellation) |token| if (token.load(.acquire) != 0) return error.Cancelled;
                    if (selection) |selected| if (!selected.contains(file.ids.items[prior])) continue;
                    if (!prior_filter.matchesAt(prior)) continue;
                    if (file.instanceAt(prior).refIdAt(6) == representation) {
                        cache.disabled.store(false, .release);
                        return;
                    }
                }
            }
        }

        pub fn buildWithContext(abi_allocator: std.mem.Allocator, geom_file: *parser.IfcFile, model: anytype, flags: u32, cancellation: ?*const std.atomic.Value(u32), caller_report: ?*geom.diagnostics.Report, context: BuildContext, batch: ?*BatchControl) RenderBuildError!Result {
            // Even a passing scale can move the frame enough to invalidate a
            // neighbour. Retry the entire frame once from source, restoring the
            // report and accepted row range before rebuilding bounds and uploads.
            const before = if (caller_report) |r| r.* else null;
            const first = if (batch) |b| b.next_row else 0;
            var end: ?usize = null;
            for ([_]bool{ false, true }) |bake_scaled| {
                return buildEntities(abi_allocator, geom_file, .of(&model), flags, cancellation, caller_report, context, batch, bake_scaled, end) catch |err| switch (err) {
                    error.RetryScaled => {
                        if (caller_report) |r| r.* = before.?;
                        if (batch) |b| {
                            end = b.next_row;
                            b.next_row = first;
                        }
                        continue;
                    },
                    else => |failure| return failure,
                };
            }
            unreachable;
        }

        const Loss = @import("render_matrix.zig").RenderLoss;
        const LossMap = std.AutoHashMapUnmanaged(u32, struct { loss: Loss, location: geom.diagnostics.Location });
        const Marker = @import("preparation_context.zig").SourceMarker;

        // A bare error returned from E!?E propagates through the outer error
        // union. Wrap occurrence failures so the ordered caller can apply
        // best-effort exclusion or strict reporting, even after worker replay.
        const OccurrenceFailure = struct { reason: RenderBuildError };

        // Instances are sorted by geometry. Each worker only needs the bounds
        // of its current geometry, even when several workers validate the same
        // mesh. Keep the lazy cache out of the shared precision metadata.
        const FinalBounds = struct {
            const Bounds = @import("render_matrix.zig").CanonicalLossBounds;
            geometry: ?u32 = null,
            bounds: Bounds = .{},
            summary: MeshSummary = .{},

            fn forGeometry(self: *FinalBounds, g: u32) *Bounds {
                if (self.geometry != g) self.* = .{ .geometry = g };
                return &self.bounds;
            }

            fn summaryForGeometry(self: *FinalBounds, g: u32) *MeshSummary {
                if (self.geometry != g) self.* = .{ .geometry = g };
                return &self.summary;
            }
        };

        fn acceptableOccurrence(data: anytype, cache: ?*FinalBounds, instance: TempInstance, serialized: []const f32, closed: bool, zero_loss_out: ?*bool) bool {
            const g = instance.geometry_index;
            const fields = data.vertex_data.chunks.items[data.geometry_vertex_chunk_indices.items[g]][@as(usize, data.geometry_vertex_offsets.items[g]) * data.vertex_stride ..];
            const corners = data.indices.chunks.items[data.geometry_index_chunk_indices.items[g]][data.geometry_index_offsets.items[g]..][0..data.geometry_index_counts.items[g]];
            const ref = if (data.frame_rebased) data.bounds_reference else [3]f64{ 0, 0, 0 };
            const off = if (data.frame_rebased) data.origin_offset else [3]f64{ 0, 0, 0 };
            const g_bounds = data.geometry_bounds.items[6 * @as(usize, g) ..][0..6].*;
            if (cache) |c| {
                if (acceptableOccurrenceFast(c.summaryForGeometry(g), fields, corners, data.vertex_stride, data.geometry_vertex_offsets.items[g], data.geometry_vertex_counts.items[g], g_bounds, instance.render_upload_error, instance.matrix, serialized, data.unit_scale, ref, off, closed, zero_loss_out)) {
                    if (builtin.is_test) test_render_evaluations += 1;
                    return true;
                }
            }
            if (zero_loss_out) |z| z.* = false;
            return acceptableRender(fields, corners, data.vertex_stride, data.geometry_vertex_offsets.items[g], data.geometry_vertex_counts.items[g], instance.render_upload_error, instance.matrix, serialized, data.unit_scale, ref, off, closed, g_bounds);
        }

        fn checkFinal(data: anytype, cache: *FinalBounds, instance: TempInstance, index: usize, marker: ?Marker, render_losses: *LossMap, failure_detail: *geom.diagnostics.Detail) RenderBuildError!?OccurrenceFailure {
            const checked: RenderBuildError!void = instance_check: {
                const serialized = data.instance_matrices.items[16 * index ..][0..16];
                const representation_item = data.geom_file.byId(data.representation_item_ids.items[instance.geometry_index]);
                const ordinary_faceted = data.geometry_precision.items[instance.geometry_index].faceted;
                const measured_extrude = !ordinary_faceted and data.geometry_precision.items[instance.geometry_index].measurement == .source and if (representation_item) |item| geom.measuredExtrusionItem(data.geom_file, item) else false;
                const measured_sweep = data.geometry_precision.items[instance.geometry_index].measurement == .source and if (representation_item) |item| mapping.isSweptDisk(item) else false;
                const measured_holed = data.geometry_precision.items[instance.geometry_index].holed_extrusion;
                const ordinary_precision = if (ordinary_faceted or measured_extrude or measured_sweep) precision: {
                    const product = data.geom_file.byId(data.model.expressIdAt(instance.entity_index)) orelse break :instance_check error.IncompleteGeometry;
                    const item = representation_item orelse break :instance_check error.IncompleteGeometry;
                    const analytical = data.report != null and data.opts.scopes.analytical and geom_scope.isSpace(data.geom_file, product.type_name);
                    if (ordinary_faceted or measured_sweep) break :precision geom.ordinaryProductPrecision(data.abi_allocator, data.geom_file, product, item, analytical) catch |err| switch (err) {
                        error.OutOfMemory => break :instance_check error.OutOfMemory,
                        error.InvalidContext => if (ordinary_faceted) break :instance_check error.IncompleteGeometry else null,
                        error.IncompleteGeometry => break :instance_check error.IncompleteGeometry,
                    };
                    break :precision geom.ordinaryExtrusionPrecision(data.abi_allocator, data.geom_file, product, item, analytical) catch |err| switch (err) {
                        error.InvalidContext => null,
                        error.IncompleteGeometry => break :instance_check error.IncompleteGeometry,
                        error.OutOfMemory => break :instance_check error.OutOfMemory,
                        error.GeometryTooLarge => break :instance_check error.GeometryTooLarge,
                    };
                } else null;
                const legacy_measured = (ordinary_faceted or measured_extrude or measured_sweep) and ordinary_precision == null;
                const placement_stage = data.geometry_precision.items[instance.geometry_index].measurement == .placement or
                    data.geometry_precision.items[instance.geometry_index].measurement == .placement_candidate;
                if (marker != null and placement_stage) break :instance_check error.IncompleteGeometry;
                if (marker) |obligation| {
                    if (data.cancellation) |token| if (token.load(.acquire) != 0) break :instance_check error.Cancelled;
                    defer data.product_scratch.reset();
                    const g = instance.geometry_index;
                    const vertex_chunk = data.vertex_data.chunks.items[data.geometry_vertex_chunk_indices.items[g]];
                    const vertex_start = @as(usize, data.geometry_vertex_offsets.items[g]) * data.vertex_stride;
                    const vertex_count = data.geometry_vertex_counts.items[g];
                    const index_chunk = data.indices.chunks.items[data.geometry_index_chunk_indices.items[g]];
                    const index_start = data.geometry_index_offsets.items[g];
                    clearProductLimits(data.product_scratch, data.product_mesh_limit, data.backing_limit);
                    if (!(final_source.verifyReported(data.scratch, data.geom_file, obligation, vertex_chunk[vertex_start..][0 .. @as(usize, vertex_count) * data.vertex_stride], index_chunk[index_start..][0..data.geometry_index_counts.items[g]], data.vertex_stride, data.geometry_vertex_offsets.items[g], vertex_count, serialized, data.origin, data.unit_scale, data.preparation.curve_quality, data.cancellation, failure_detail, instance.matrix, !data.exclude_failed_products) catch |err| {
                        if (data.cancellation) |token| if (token.load(.acquire) != 0) break :instance_check error.Cancelled;
                        const limited = err == error.OutOfMemory and (data.product_scratch.last_failure_was_limit or
                            if (data.backing_limit) |flag| flag.* else false);
                        clearProductLimits(data.product_scratch, data.product_mesh_limit, data.backing_limit);
                        break :instance_check if (limited) error.GeometryTooLarge else err;
                    })) break :instance_check error.IncompleteGeometry;
                    if (data.cancellation) |token| if (token.load(.acquire) != 0) break :instance_check error.Cancelled;
                }
                var loss_checked = false;
                var recovered = false;
                const render_checked: RenderBuildError!void = render_check: {
                    if (data.geometry_precision.items[instance.geometry_index].oblique_extrusion) {
                        const g = instance.geometry_index;
                        const fields = data.vertex_data.chunks.items[data.geometry_vertex_chunk_indices.items[g]][@as(usize, data.geometry_vertex_offsets.items[g]) * data.vertex_stride ..];
                        const corners = data.indices.chunks.items[data.geometry_index_chunk_indices.items[g]][data.geometry_index_offsets.items[g]..][0..data.geometry_index_counts.items[g]];
                        if (!try @import("slab_source.zig").boundsPlacedPrism(data.abi_allocator, fields, data.vertex_stride, data.geometry_vertex_counts.items[g], corners, data.geometry_vertex_offsets.items[g], serialized)) {
                            failure_detail.* = .render_precision;
                            break :instance_check error.IncompleteGeometry;
                        }
                    }
                    if (marker == null and !placement_stage and (legacy_measured or (data.coordinate_to_origin and !ordinary_faceted and !measured_extrude and !measured_sweep))) {
                        const g = instance.geometry_index;
                        const chunk = data.vertex_data.chunks.items[data.geometry_vertex_chunk_indices.items[g]];
                        const offset = @as(usize, data.geometry_vertex_offsets.items[g]) * data.vertex_stride;
                        const count = data.geometry_vertex_counts.items[g];
                        const index_chunk = data.indices.chunks.items[data.geometry_index_chunk_indices.items[g]];
                        const index_offset = data.geometry_index_offsets.items[g];
                        const index_slice = index_chunk[index_offset..][0..data.geometry_index_counts.items[g]];
                        var precision = data.geometry_precision.items[g];
                        if (representation_item) |item| {
                            const product = data.geom_file.byId(data.model.expressIdAt(instance.entity_index)) orelse break :instance_check error.IncompleteGeometry;
                            const analytical = data.opts.scopes.analytical and geom_scope.isSpace(data.geom_file, product.type_name);
                            const declared = geom.ordinaryProductPrecision(data.abi_allocator, data.geom_file, product, item, analytical) catch |err| if (err == error.OutOfMemory) break :instance_check error.OutOfMemory else null;
                            if (declared) |value| precision.declared = value * data.unit_scale;
                        }
                        if (legacy_measured) {
                            // Faceted admission requires usable units; ordinary
                            // extrusion keeps its established legacy unit fallback.
                            if (ordinary_faceted and data.strict_unit_scale == null) {
                                failure_detail.* = .invalid_attribute;
                                break :instance_check error.IncompleteGeometry;
                            }
                            if (ordinary_faceted or measured_holed or measured_sweep)
                                precision.minimum_altitude = renderMinimumAltitude(chunk[offset..], index_slice, data.vertex_stride, data.geometry_vertex_offsets.items[g]);
                        }
                        checkRebasedInstanceReportedCached(data.abi_allocator, cache.summaryForGeometry(g), data.geometry_bounds.items[6 * @as(usize, g) ..][0..6].*, chunk[offset..], index_slice, data.vertex_stride, data.geometry_vertex_offsets.items[g], count, precision, instance.matrix, data.unit_scale, if (data.frame_rebased) data.bounds_reference else .{ 0, 0, 0 }, if (data.frame_rebased) data.origin_offset else .{ 0, 0, 0 }, failure_detail) catch |err| break :render_check err;
                    }
                    if ((ordinary_faceted or measured_extrude or measured_sweep) and marker == null) {
                        const g = instance.geometry_index;
                        var at_declared = false;
                        if (!legacy_measured) {
                            if (data.geometry_precision.items[g].measurement != .source) break :instance_check error.IncompleteGeometry;
                            const error_bound = instance.render_upload_error;
                            const declared_scale = data.strict_unit_scale orelse {
                                failure_detail.* = .invalid_attribute;
                                break :instance_check error.IncompleteGeometry;
                            };
                            if (declared_scale != data.unit_scale) break :instance_check error.IncompleteGeometry;
                            const source_precision = ordinary_precision orelse break :instance_check error.IncompleteGeometry;
                            const declared = render_rounding.multiply(.{ .low = source_precision, .high = source_precision }, .{ .low = data.unit_scale, .high = data.unit_scale }).low;
                            const precision = @import("render_tolerance.zig").forBounds(declared, data.geometry_bounds.items[6 * @as(usize, g) ..][0..6].*, serialized);
                            // The render bin allowance belongs only to placement.
                            // Authenticated source-to-upload error must still fit
                            // this occurrence's declared SI precision.
                            if (!data.exclude_failed_products and !absolute.within(error_bound, declared)) {
                                failure_detail.* = .render_precision;
                                break :instance_check error.IncompleteGeometry;
                            }
                            const fields = data.vertex_data.chunks.items[data.geometry_vertex_chunk_indices.items[g]][@as(usize, data.geometry_vertex_offsets.items[g]) * data.vertex_stride ..];
                            // Private uploads are finite and immutable; their rounded extrema
                            // were retained even when public bounds were omitted.
                            const corners = data.indices.chunks.items[data.geometry_index_chunk_indices.items[g]][data.geometry_index_offsets.items[g]..][0..data.geometry_index_counts.items[g]];
                            const g_bounds = data.geometry_bounds.items[6 * @as(usize, g) ..][0..6].*;
                            // Try O(1) whole-box declared-precision proof first. If that misses in
                            // best-effort mode, try the O(1) SI recovery + zero-loss certificate
                            // before falling into `absolute.finalPrepared`'s per-vertex interval loop.
                            const whole_box_declared = absolute.finalPreparedWholeBox(g_bounds, error_bound, instance.matrix, serialized, data.unit_scale, data.origin, declared);
                            if (!whole_box_declared and data.exclude_failed_products) {
                                const closed_fast = if (ordinary_faceted) (!instance.double_sided_surface and geom.closedSolidItem(data.geom_file, representation_item.?)) else true;
                                var zero_loss = false;
                                if (acceptableOccurrenceFast(cache.summaryForGeometry(g), fields, corners, data.vertex_stride, data.geometry_vertex_offsets.items[g], data.geometry_vertex_counts.items[g], g_bounds, instance.render_upload_error, instance.matrix, serialized, data.unit_scale, if (data.frame_rebased) data.bounds_reference else .{ 0, 0, 0 }, if (data.frame_rebased) data.origin_offset else .{ 0, 0, 0 }, closed_fast, &zero_loss) and zero_loss) {
                                    if (builtin.is_test) test_render_evaluations += 1;
                                    recovered = true;
                                    loss_checked = true;
                                    break :render_check;
                                }
                            }
                            // Admission and output honesty are different obligations.
                            // Preserve the allocation-free original proof first.
                            at_declared = whole_box_declared or absolute.finalPrepared(fields, data.vertex_stride, data.geometry_vertex_counts.items[g], error_bound, instance.matrix, serialized, data.unit_scale, data.origin, declared, g_bounds);
                            if (at_declared) {
                                loss_checked = true;
                                const loss = try @import("render_matrix.zig").canonicalLossCached(fields, data.vertex_stride, corners, data.geometry_vertex_offsets.items[g], instance.matrix, serialized, g_bounds, precision, cache.forGeometry(g));
                                if (loss.large_reversed != 0) {
                                    failure_detail.* = .render_precision;
                                    break :render_check error.IncompleteGeometry;
                                }
                                if (loss.total() != 0) {
                                    const entry = try render_losses.getOrPut(data.abi_allocator, instance.entity_index);
                                    if (!entry.found_existing) entry.value_ptr.* = .{ .loss = .{}, .location = instance.location };
                                    entry.value_ptr.loss.collapsed += loss.collapsed;
                                    entry.value_ptr.loss.reversed += loss.reversed;
                                    entry.value_ptr.loss.large_collapsed += loss.large_collapsed;
                                    entry.value_ptr.loss.damage_reversed += loss.damage_reversed;
                                }
                            } else {
                                // For thin sweeps, the widened compatibility proof can
                                // require interval evaluation at every triangle. Try
                                // the independent final SI proof first. Retain the
                                // compatibility path on a miss and in strict mode.
                                if (measured_sweep and data.exclude_failed_products and acceptableOccurrence(data, cache, instance, serialized, true, null)) {
                                    recovered = true;
                                    break :render_check;
                                }
                                // Only recovery relies on an all-orders support proof,
                                // the 5 degree cone, widened B and tiny-edge allowance.
                                if (!absolute.finalPrepared(fields, data.vertex_stride, data.geometry_vertex_counts.items[g], error_bound, instance.matrix, serialized, data.unit_scale, data.origin, precision, g_bounds) or
                                    (!preservesPositiveSupportFast(cache.summaryForGeometry(g), fields, corners, data.vertex_stride, data.geometry_vertex_offsets.items[g], data.geometry_vertex_counts.items[g], g_bounds, instance.matrix, serialized) and
                                        !try @import("render_matrix.zig").preservesPositiveSupport(fields, data.vertex_stride, fields, data.vertex_stride, data.geometry_vertex_counts.items[g], corners, data.geometry_vertex_offsets.items[g], instance.matrix, serialized)))
                                {
                                    failure_detail.* = .render_precision;
                                    break :render_check error.IncompleteGeometry;
                                }
                                const rounded = serializedToRounded(serialized);
                                const seam_tol = @import("render_tolerance.zig").seam(declared);
                                if (!checkDistinctPositionsWithinFast(data.abi_allocator, cache.summaryForGeometry(g), fields, corners, data.vertex_stride, data.geometry_vertex_offsets.items[g], data.geometry_vertex_counts.items[g], g_bounds, rounded, instance.matrix, seam_tol)) {
                                    @import("render_matrix.zig").checkDistinctPositionsWithin(data.abi_allocator, fields, corners, data.vertex_stride, data.geometry_vertex_offsets.items[g], data.geometry_vertex_counts.items[g], rounded, instance.matrix, seam_tol) catch |err| {
                                        if (err == error.IncompleteGeometry) failure_detail.* = .render_precision;
                                        break :render_check err;
                                    };
                                }
                            }
                        }
                        const fields = data.vertex_data.chunks.items[data.geometry_vertex_chunk_indices.items[g]][@as(usize, data.geometry_vertex_offsets.items[g]) * data.vertex_stride ..];
                        const item = representation_item orelse break :render_check error.IncompleteGeometry;
                        const corners = data.indices.chunks.items[data.geometry_index_chunk_indices.items[g]][data.geometry_index_offsets.items[g]..][0..data.geometry_index_counts.items[g]];
                        if (ordinary_faceted) {
                            const closed = !instance.double_sided_surface and geom.closedSolidItem(data.geom_file, item);
                            // The preceding absolute proof covers every actual point;
                            // upload indices remain validated and immutable here.
                            const g_bounds = data.geometry_bounds.items[6 * @as(usize, g) ..][0..6].*;
                            const supported: RenderBuildError!bool = if (renderedSupportFast(cache.summaryForGeometry(g), fields, corners, data.vertex_stride, data.geometry_vertex_offsets.items[g], data.geometry_vertex_counts.items[g], g_bounds, instance.matrix, serialized, closed))
                                true
                            else if (!legacy_measured and !closed)
                                @import("render_matrix.zig").preparedOpenSupport(fields, corners, data.vertex_stride, data.geometry_vertex_offsets.items[g], data.geometry_vertex_counts.items[g], serialized)
                            else
                                renderedSupport(fields, corners, data.vertex_stride, data.geometry_vertex_offsets.items[g], data.geometry_vertex_counts.items[g], serialized, closed);
                            if (!(supported catch |err| break :render_check err)) {
                                // A closed-volume refusal always excludes. A wholly
                                // collapsed open mesh may remain inspectable, but
                                // failure of baseline support is engine damage,
                                // never tolerance-only clean-up.
                                if (!closed) {
                                    if (render_losses.getPtr(instance.entity_index)) |entry| {
                                        entry.loss.large_collapsed += entry.loss.collapsed + entry.loss.reversed;
                                        entry.loss.collapsed = 0;
                                        entry.loss.reversed = 0;
                                        break :render_check;
                                    }
                                }
                                break :render_check error.IncompleteGeometry;
                            }
                        }
                        if (measured_sweep or measured_holed) {
                            {
                                const supported = if (legacy_measured or at_declared)
                                    try @import("render_matrix.zig").preservesBaselineClosedSupport(fields, data.vertex_stride, fields, data.vertex_stride, data.geometry_vertex_counts.items[g], corners, data.geometry_vertex_offsets.items[g], instance.matrix, serialized)
                                else
                                    try @import("render_matrix.zig").preservesClosedSupport(fields, data.vertex_stride, fields, data.vertex_stride, data.geometry_vertex_counts.items[g], corners, data.geometry_vertex_offsets.items[g], instance.matrix, serialized);
                                if (!supported) break :render_check error.IncompleteGeometry;
                            }
                        } else if (measured_extrude and !legacy_measured) {
                            // Legacy occurrences already passed this full check above.
                            var precision = data.geometry_precision.items[g];
                            precision.declared = (ordinary_precision orelse 0) * data.unit_scale;
                            const ref = if (data.frame_rebased) data.bounds_reference else [3]f64{ 0, 0, 0 };
                            const off = if (data.frame_rebased) data.origin_offset else [3]f64{ 0, 0, 0 };
                            const g_bounds = data.geometry_bounds.items[6 * @as(usize, g) ..][0..6].*;
                            // Try O(1) cached summary / legacy fast paths before
                            // allocating or evaluating extrusionDomainBetween.
                            var summary_ok = false;
                            {
                                const rounded = serializedToRounded(serialized);
                                var ideal_t: [3]f64 = undefined;
                                var t_ok = true;
                                for (0..3) |row| {
                                    ideal_t[row] = (instance.matrix.m[4 * row + 3] - ref[row]) * data.unit_scale - off[row];
                                    const tf: f32 = @floatCast(ideal_t[row]);
                                    if (!std.math.isFinite(tf) or tf != rounded[4 * row + 3]) t_ok = false;
                                }
                                if (t_ok) {
                                    summary_ok = checkRebasedInstanceSummaryFast(data.abi_allocator, cache.summaryForGeometry(g), g_bounds, fields, corners, data.vertex_stride, data.geometry_vertex_offsets.items[g], data.geometry_vertex_counts.items[g], precision, instance.matrix, rounded, ideal_t);
                                }
                            }
                            if (!summary_ok) {
                                // Try only the existing allocation-free legacy successes first.
                                // Any inconclusive result retains the original domain/full-guard order.
                                const legacy_fast = if (checkRebasedInstanceReportedCached(null, null, g_bounds, fields, corners, data.vertex_stride, data.geometry_vertex_offsets.items[g], data.geometry_vertex_counts.items[g], precision, instance.matrix, data.unit_scale, ref, off, null)) |_| true else |_| false;
                                if (!legacy_fast and !try geom.extrusionDomainBetween(data.abi_allocator, fields, data.vertex_stride, fields, data.vertex_stride, data.geometry_vertex_counts.items[g], corners, data.geometry_vertex_offsets.items[g], serialized)) {
                                    // Declared absolute precision was independently checked above.
                                    checkRebasedInstanceReportedCached(data.abi_allocator, cache.summaryForGeometry(g), g_bounds, fields, corners, data.vertex_stride, data.geometry_vertex_offsets.items[g], data.geometry_vertex_counts.items[g], precision, instance.matrix, data.unit_scale, ref, off, failure_detail) catch |err| break :render_check err;
                                }
                            }
                        }
                    }
                };
                var render_failed = false;
                render_checked catch |err| {
                    if (!data.exclude_failed_products or err != error.IncompleteGeometry) break :instance_check err;
                    render_failed = true;
                };
                // A deferred proof is an occurrence obligation, independent
                // of primitive classification, selected frame or fast exits
                // from the compatibility checks above.
                // A rebased compatibility fast path can pass on rounded
                // uploads even when no unrebased proof was deferred. Any
                // retained upload residual still owes the combined SI budget.
                const upload_changed = data.geometry_precision.items[instance.geometry_index].measurement != .source and
                    (instance.render_upload_error[0] != 0 or instance.render_upload_error[1] != 0 or instance.render_upload_error[2] != 0);
                if (!recovered and (render_failed or instance.deferred_render or upload_changed)) {
                    if (instance.deferred_render or upload_changed) failure_detail.* = .render_precision;
                    const closed = if (representation_item) |item| !instance.double_sided_surface and (geom.closedSolidItem(data.geom_file, item) or item.isType("IFCBOOLEANRESULT") or item.isType("IFCBOOLEANCLIPPINGRESULT")) else false;
                    var zero_loss = false;
                    if (!acceptableOccurrence(data, cache, instance, serialized, closed, &zero_loss)) break :instance_check error.IncompleteGeometry;
                    recovered = true;
                    if (zero_loss) loss_checked = true;
                }
                const g = instance.geometry_index;
                var additional_loss = data.geometry_precision.items[g].upload_loss;
                if ((recovered or (placement_stage and data.exclude_failed_products)) and !loss_checked) {
                    const fields = data.vertex_data.chunks.items[data.geometry_vertex_chunk_indices.items[g]][@as(usize, data.geometry_vertex_offsets.items[g]) * data.vertex_stride ..];
                    const corners = data.indices.chunks.items[data.geometry_index_chunk_indices.items[g]][data.geometry_index_offsets.items[g]..][0..data.geometry_index_counts.items[g]];
                    const loss = try @import("render_matrix.zig").canonicalLossCached(fields, data.vertex_stride, corners, data.geometry_vertex_offsets.items[g], instance.matrix, serialized, data.geometry_bounds.items[6 * @as(usize, g) ..][0..6].*, @import("render_tolerance.zig").displacement_metres, cache.forGeometry(g));
                    if (loss.large_reversed != 0) {
                        failure_detail.* = .render_precision;
                        break :instance_check error.IncompleteGeometry;
                    }
                    inline for (.{ "collapsed", "reversed", "large_collapsed", "damage_reversed", "large_reversed" }) |field| @field(additional_loss, field) += @field(loss, field);
                }
                if (additional_loss.total() != 0) {
                    const entry = try render_losses.getOrPut(data.abi_allocator, instance.entity_index);
                    if (!entry.found_existing) entry.value_ptr.* = .{ .loss = .{}, .location = instance.location };
                    inline for (.{ "collapsed", "reversed", "large_collapsed", "damage_reversed", "large_reversed" }) |field| @field(entry.value_ptr.loss, field) += @field(additional_loss, field);
                }

                break :instance_check;
            };
            checked catch |err| return .{ .reason = err };
            return null;
        }

        const Proof = union(enum) { pending, ordered, passed, loss: Loss };

        /// A check that finds no memory stays pending.
        fn parallelFinal(data: anytype, instances: []const TempInstance, markers: *const SourceMarkers, count: usize) ?[]Proof {
            if (instances.len < 64) return null;
            const proofs = data.abi_allocator.alloc(Proof, instances.len) catch return null;
            @memset(proofs, .pending);
            // Source witnesses require ordered consumption and product scratch.
            for (markers.entries.items) |marker| proofs[marker.instance_index] = .ordered;
            const Task = struct {
                input: @TypeOf(data),
                items: []const TempInstance,
                results: []Proof,
                cursor: std.atomic.Value(usize) = .init(0),

                fn run(self: *@This()) void {
                    var losses: LossMap = .empty;
                    defer losses.deinit(self.input.abi_allocator);
                    var precisions: geom.item_precision.Scope = .{ .allocator = self.input.abi_allocator, .file = self.input.geom_file, .selector = self.input.opts.internal_representation };
                    precisions.enter();
                    defer precisions.leave();
                    var cache: FinalBounds = .{};
                    const chunk = 16;
                    while (true) {
                        const start = self.cursor.fetchAdd(chunk, .monotonic);
                        if (start >= self.items.len) return;
                        for (start..@min(start + chunk, self.items.len)) |i| {
                            if (self.results[i] == .ordered) continue;
                            var detail: geom.diagnostics.Detail = .precision_loss;
                            losses.clearRetainingCapacity();
                            const failure = checkFinal(self.input, &cache, self.items[i], i, null, &losses, &detail) catch continue;
                            // Each proof starts with an empty loss map. Preserve the
                            // first contribution without sharing mutable product state.
                            if (failure == null) {
                                self.results[i] = if (losses.get(self.items[i].entity_index)) |entry|
                                    .{ .loss = entry.loss }
                                else
                                    .passed;
                            }
                        }
                    }
                }
            };
            var task = Task{ .input = data, .items = instances, .results = proofs };
            var threads: [31]std.Thread = undefined;
            var started: usize = 0;
            while (started < @min(count - 1, threads.len)) : (started += 1)
                threads[started] = std.Thread.spawn(.{ .stack_size = thread_stack_bytes }, Task.run, .{&task}) catch break;
            task.run();
            for (threads[0..started]) |thread| thread.join();
            return proofs;
        }

        fn buildEntities(abi_allocator: std.mem.Allocator, geom_file: *parser.IfcFile, model: EntityIndex, flags: u32, cancellation: ?*const std.atomic.Value(u32), caller_report: ?*geom.diagnostics.Report, context: BuildContext, batch: ?*BatchControl, bake_scaled: bool, replay_end: ?usize) (RenderBuildError || error{RetryScaled})!Result {
            if (context.auto_glb_frame and batch != null) return error.InvalidOptions;
            if (flags & glb_mesh_preview != 0) {
                const required = prepare_flag_crease_normals | prepare_flag_include_normals;
                if (!context.auto_glb_frame or flags & required != required or context.execution.clash_translations or
                    (caller_report != null and caller_report.?.mode == .strict)) return error.InvalidOptions;
            }
            // Diagnostics off prepares exactly as best effort, without returning
            // the report: it is never stricter, and failed products are excluded.
            var internal_report: geom.diagnostics.Report = .{ .capture_details = false };
            const report: ?*geom.diagnostics.Report = caller_report orelse &internal_report;
            const exclude_failed_products = report.?.mode == .best_effort;
            var result: Result = .{};
            const products_before = geom.diagnostics.Coverage.of(&report.?.counts);
            const preparation = context.preparation;
            // Threads of a stream read the context between its batches as well.
            const streaming = if (context.stream) |stream| stream.walker != null else false;
            if (!streaming) preparation.cancellation = cancellation;
            defer if (context.stream == null) {
                preparation.cancellation = null;
            };
            var source_markers: SourceMarkers = .{ .allocator = preparation.allocator };
            defer source_markers.deinit();
            var measured_groups: absolute.Groups = .{ .allocator = abi_allocator };
            defer measured_groups.values.deinit(abi_allocator);
            const product_scratch = context.product_scratch;
            const scratch = product_scratch.allocator();
            var product_mesh_limit = LimitedAllocator.init(abi_allocator, product_mesh_budget_bytes);
            const product_mesh_allocator = product_mesh_limit.allocator();
            var render_groups_buf: std.ArrayListUnmanaged(geom.ItemMesh) = .empty;
            defer render_groups_buf.deinit(abi_allocator);
            const colors = context.colors;
            var materials: material_mod.MaterialTable = .{ .colors = colors };
            defer materials.deinit(abi_allocator);

            // Keep the caller's established budget error: off reports OutOfMemory.
            var render_budget: RenderByteBudget = .{ .limit_bytes = render_data_budget_bytes, .report = caller_report };
            var vertex_data = ChunkedRenderList(f32).init(abi_allocator, &render_budget);
            errdefer vertex_data.deinit();
            var indices = ChunkedRenderList(u32).init(abi_allocator, &render_budget);
            if (batch) |b| {
                vertex_data.chunk_bytes = b.chunk_bytes;
                indices.chunk_bytes = b.chunk_bytes;
            }
            errdefer indices.deinit();
            var geometry_vertex_chunk_indices: std.ArrayListUnmanaged(u32) = .empty;
            errdefer geometry_vertex_chunk_indices.deinit(abi_allocator);
            var geometry_index_chunk_indices: std.ArrayListUnmanaged(u32) = .empty;
            errdefer geometry_index_chunk_indices.deinit(abi_allocator);
            var geometry_vertex_offsets: std.ArrayListUnmanaged(u32) = .empty;
            errdefer geometry_vertex_offsets.deinit(abi_allocator);
            var geometry_vertex_counts: std.ArrayListUnmanaged(u32) = .empty;
            errdefer geometry_vertex_counts.deinit(abi_allocator);
            var geometry_index_offsets: std.ArrayListUnmanaged(u32) = .empty;
            errdefer geometry_index_offsets.deinit(abi_allocator);
            var geometry_index_counts: std.ArrayListUnmanaged(u32) = .empty;
            errdefer geometry_index_counts.deinit(abi_allocator);
            var geometry_bounds: std.ArrayListUnmanaged(f32) = .empty;
            defer geometry_bounds.deinit(abi_allocator);
            var geometry_precision: std.ArrayListUnmanaged(RenderPrecision) = .empty;
            defer geometry_precision.deinit(abi_allocator);
            var geometry_tri_faces: TriFaceMap = .empty;
            defer {
                var tf_it = geometry_tri_faces.valueIterator();
                while (tf_it.next()) |entry| abi_allocator.free(entry.tri_faces);
                geometry_tri_faces.deinit(abi_allocator);
            }
            var representation_item_ids: std.ArrayListUnmanaged(u64) = .empty;
            errdefer representation_item_ids.deinit(abi_allocator);
            var temp_instances: std.ArrayListUnmanaged(TempInstance) = .empty;
            defer temp_instances.deinit(abi_allocator);
            var shared_geometry: std.AutoHashMapUnmanaged(SharedGeometryKey, u32) = .empty;
            defer shared_geometry.deinit(abi_allocator);
            // Content-addressed structural instancing for unmapped identical solids.
            var structural_geometry: std.AutoHashMapUnmanaged(usize, u32) = .empty;
            defer structural_geometry.deinit(abi_allocator);
            // Reference fields must never alias an ordinary producer's entry.
            // This rare upload table stores geometry, not source approval.
            var reference_geometry: std.AutoHashMapUnmanaged(SharedGeometryKey, u32) = .empty;
            defer reference_geometry.deinit(abi_allocator);

            const include_bounds = flags & prepare_flag_include_bounds != 0;
            const include_normals = flags & prepare_flag_include_normals != 0;
            // Crease normals depend only on positions and topology. Keep the
            // validated xyz columns packed until shading emits the final xyz+n.
            const shade = include_normals and flags & prepare_flag_crease_normals != 0;
            const vertex_stride: u32 = if (include_normals and !shade) 6 else 3;
            if (shade) vertex_data.chunk_bytes /= 2;
            const coordinate_to_origin = flags & prepare_flag_coordinate_to_origin != 0;
            const subtract_openings = flags & prepare_flag_subtract_openings != 0;
            const unit_scale = units.resolveLength(geom_file).scale_to_metres;
            const opts: geom_scope.ConvertGeomOptions = .{
                .internal_representation = context.selector,
                .internal_colors = colors,
                .internal_bake_scaled = bake_scaled,
                .scopes = .{
                    .building = flags & prepare_flag_scope_building != 0,
                    .analytical = flags & prepare_flag_scope_analytical != 0,
                    .void = flags & prepare_flag_scope_void != 0,
                },
                .subtract_openings = subtract_openings,
                .diagnostics = report,
                .internal_unrebased_render_unit_scale = if (coordinate_to_origin) null else unit_scale,
                .internal_render_include_normals = include_normals,
                .internal_render_crease_normals = shade,
                .internal_product_limit_flags = .{ &product_scratch.last_failure_was_limit, &product_mesh_limit.last_failure_was_limit, context.scratch_backing_limit, null },
            };
            const prev_borrow_masters = preparation.map_meshes.borrow_identity_masters;
            if (!streaming) {
                try enableCacheForRepeatedProducts(geom_file, preparation, opts, context.selection, cancellation);
                preparation.map_meshes.borrow_identity_masters = true;
            }
            defer if (context.stream == null) {
                preparation.map_meshes.borrow_identity_masters = prev_borrow_masters;
            };
            var world_bounds = [6]f64{
                std.math.inf(f64),
                std.math.inf(f64),
                std.math.inf(f64),
                -std.math.inf(f64),
                -std.math.inf(f64),
                -std.math.inf(f64),
            };
            // Void geometry can be requested for room overlays or export, but
            // must not displace the primary building/analytical render frame.
            // A void-only request falls back to its own complete bounds.
            var frame_bounds = world_bounds;
            var has_frame_bounds = false;
            // Keep the reference in source units: subtracting before converting
            // to metres preserves nearby placements at large coordinates.
            var bounds_reference: [3]f64 = .{ 0, 0, 0 };
            var has_reference = false;
            if (context.frame) |frame| if (frame.fixed) {
                bounds_reference = frame.reference;
                has_reference = true;
            };
            var has_bounds = false;
            // Retained per product so final-stage exclusions also leave model bounds.
            var product_world_bounds: std.ArrayListUnmanaged(ProductBounds) = .empty;
            defer product_world_bounds.deinit(abi_allocator);
            const geometry_columns: GeometryColumns = .{
                .vertex_chunk_indices = &geometry_vertex_chunk_indices,
                .index_chunk_indices = &geometry_index_chunk_indices,
                .vertex_offsets = &geometry_vertex_offsets,
                .vertex_counts = &geometry_vertex_counts,
                .index_offsets = &geometry_index_offsets,
                .index_counts = &geometry_index_counts,
                .bounds = &geometry_bounds,
                .item_ids = &representation_item_ids,
            };
            // Final-stage exclusions can leave uploads no published instance uses.
            var compact_geometry = false;
            var uploads: Uploads = .{};
            defer uploads.candidates.deinit(abi_allocator);

            // Shared uploads inserted by the current product, forgotten if it is excluded.
            var product_shared_inserts: std.ArrayListUnmanaged(SharedInsert) = .empty;
            // Earlier uploads whose accumulated precision this product changed.
            var product_precision_undo: std.ArrayListUnmanaged(PrecisionUndo) = .empty;
            defer product_precision_undo.deinit(abi_allocator);
            defer product_shared_inserts.deinit(abi_allocator);

            const previous_cache = pure.extrude_cache;
            // WASM has no caller for it, and must not carry the code.
            const instancing = threaded and context.execution.instancing;
            const prev_structural_enabled = preparation.structural_meshes.enabled.load(.acquire);
            const enable_structural = !streaming and instancing and batch == null;
            if (enable_structural) {
                preparation.structural_meshes.enabled.store(true, .release);
            }
            const cache = if (instancing and batch == null) abi_allocator.create(pure.ExtrudeCache) catch null else null;
            if (cache) |c| c.* = .{ .allocator = abi_allocator };
            pure.extrude_cache = cache;
            const previous_cancellation = planar_boolean.cancellation;
            planar_boolean.cancellation = cancellation;
            defer {
                if (enable_structural) {
                    preparation.structural_meshes.enabled.store(prev_structural_enabled, .release);
                }
                planar_boolean.cancellation = previous_cancellation;
                pure.extrude_cache = previous_cache;
                if (cache) |c| {
                    c.deinit();
                    abi_allocator.destroy(c);
                }
            }
            // The stream may already hold the next batch's first product. Replay
            // exactly the accepted rows on a private walker, leaving it intact.
            const walker = if (threaded) if (replay_end != null and context.stream != null) replay: {
                var serial = context;
                serial.execution.workers = 1;
                break :replay try Walker.create(context.stream.?.shared, geom_file, opts, report.?, cancellation, serial);
            } else if (streaming) context.stream.?.walker.? else created: {
                const made = try Walker.create(if (context.stream) |stream| stream.shared else abi_allocator, geom_file, opts, report.?, cancellation, context);
                if (context.stream) |stream| stream.walker = made;
                break :created made;
            } else {};
            defer if (threaded) {
                if (context.stream == null or replay_end != null) walker.destroy();
            };
            // Beside the limits of a product and of the output: what is kept for
            // the checks must not decide what fits.
            var precisions: geom.item_precision.Scope = .{ .allocator = if (threaded) walker.shared else preparation.allocator, .file = geom_file, .selector = context.selector };
            precisions.enter();
            defer precisions.leave();
            const backing_limit = context.scratch_backing_limit;
            const spatial_batches = replay_end == null and threaded and batch != null and context.stream != null and context.stream.?.spatial_batches and
                context.frame == null and coordinate_to_origin and exclude_failed_products;
            var retained_scale = false;
            var product_filter = geom_scope.ProductFilter.init(geom_file, opts);
            for ((if (batch) |b| b.next_row else 0)..(replay_end orelse geom_file.instanceCount())) |entity_index| {
                if (cancellation) |token| if (token.load(.acquire) != 0) return error.Cancelled;
                if (batch) |b| {
                    // The walk's measurements are scratch, and are held
                    // elsewhere where there can be threads.
                    const walked_bytes = measured_groups.values.capacity * @sizeOf(absolute.Measurement);
                    if (replay_end == null and temp_instances.items.len != 0 and b.output.active_bytes - walked_bytes >= b.target_bytes) break;
                    b.next_row = entity_index + 1;
                }
                if (context.selection) |selected| if (!selected.contains(geom_file.ids.items[entity_index])) continue;
                if (!product_filter.matchesAt(entity_index)) continue;
                const product = geom_file.instanceAt(entity_index);
                const marker_start = source_markers.committed;
                const walked_before = WalkCounts.of(report.?);
                // A limit hit by an earlier product must not classify this
                // product's allocation failure as product-local.
                clearProductLimits(product_scratch, &product_mesh_limit, backing_limit);
                var preview_bounds: ?[6]f64 = null;
                if (threaded) {
                    const candidate = walker.peek(entity_index, backing_limit) catch |err| return sourceFailure(report, err);
                    // Always admit the first product, even if it alone exceeds
                    // the span. A postponed row starts the next batch.
                    if (spatial_batches and has_bounds and candidate != null) {
                        preview_bounds = walkedBounds(candidate.?, bounds_reference, unit_scale);
                        if (preview_bounds) |bounds| if (exceedsBatchSpan(world_bounds, bounds)) {
                            try walker.postpone(entity_index, candidate.?);
                            batch.?.next_row = entity_index;
                            break;
                        };
                    }
                }
                defer if (threaded) walker.done();
                const walked_groups = if (threaded)
                    walker.take(&source_markers, report.?, product.id)
                else
                    geom.walkElementGroupedForRenderMeasured(
                        preparation,
                        geom_file,
                        scratch,
                        product_mesh_allocator,
                        product,
                        opts,
                        &source_markers,
                        &measured_groups,
                    ) catch |err| limited: {
                        if (report != null and err == error.OutOfMemory and opts.productLimitHit() and report.?.failure != .out_of_memory) {
                            report.?.fatal(.resource_limit);
                            break :limited error.GeometryTooLarge;
                        }
                        break :limited err;
                    };
                // A cancelled walk ends like one that ran out of its budget.
                if (if (walked_groups) |found| found == null else |_| true) {
                    if (cancellation) |token| if (token.load(.acquire) != 0) return sourceFailure(report, error.Cancelled);
                }
                const groups = (walked_groups catch |err| {
                    if (report) |observed| if (observed.failure == null) {
                        observed.fatal(failureReason(err));
                        observed.attribute(product.id, 0);
                    };
                    return err;
                }) orelse {
                    clearProductLimits(product_scratch, &product_mesh_limit, backing_limit);
                    if (source_markers.committed != marker_start) return sourceFailure(report, error.IncompleteGeometry);
                    product_scratch.reset();
                    continue;
                };
                // A limit the walk already turned into an exclusion must not
                // classify a later allocation failure, such as output packing.
                clearProductLimits(product_scratch, &product_mesh_limit, backing_limit);

                const walked = walked_before.since(report.?, product.id);
                const measurements = if (threaded) walker.current.measurements.values.items else measured_groups.values.items;
                // Copy the small group headers out of product scratch, then invalidate
                // the faceted pools before reserving the final render chunks. Retaining
                // reusable chunks avoids repeatedly returning arena nodes through the
                // WASM free lists while keeping total scratch bounded.
                render_groups_buf.clearRetainingCapacity();
                render_groups_buf.appendSlice(abi_allocator, groups) catch {
                    for (groups) |*group| group.mesh.deinit();
                    return error.OutOfMemory;
                };
                const render_groups = render_groups_buf.items;
                var consumed_groups: usize = 0;
                defer {
                    for (render_groups[consumed_groups..]) |*group| group.mesh.deinit();
                }
                product_scratch.reset();

                // Best effort excludes a product whose upload fails a final-render
                // safety check: its instances, source obligations and new shared
                // uploads are discarded, and orphaned uploads are compacted away.
                const product_instance_start = temp_instances.items.len;
                var product_scaled = false;
                const vertex_checkpoint = vertex_data.checkpoint();
                const index_checkpoint = indices.checkpoint();
                // Interning only appends: entries added for this product are
                // referenced by no earlier product.
                const material_checkpoint = materials.list.items.len;
                const product_geometry_start = geometry_vertex_offsets.items.len;
                product_shared_inserts.clearRetainingCapacity();
                product_precision_undo.clearRetainingCapacity();
                const reference_checkpoint = .{ has_reference, bounds_reference };
                var product_bounds = preview_bounds orelse empty_bounds;
                var failing_location: geom.diagnostics.Location = .{};
                errdefer if (report) |observed| observed.attribute(product.id, failing_location.item_id);
                var group_marker = marker_start;
                const uploaded: RenderBuildError!void = if (measurements.len != groups.len) error.IncompleteGeometry else upload: for (render_groups, 0..) |*group, group_ordinal| {
                    failing_location = group.diagnosticLocation();
                    const marked = group_marker < source_markers.entries.items.len and
                        source_markers.entries.items[group_marker].group_ordinal == group_ordinal;
                    if (group_marker < source_markers.entries.items.len and
                        source_markers.entries.items[group_marker].group_ordinal < group_ordinal)
                        break :upload error.IncompleteGeometry;
                    defer {
                        group.mesh.deinit();
                        consumed_groups += 1;
                    }
                    if (group.mesh.nv == 0 or group.mesh.nt == 0) {
                        if (marked) break :upload error.IncompleteGeometry;
                        continue;
                    }

                    const mesh_to_world = meshToWorld(group);
                    if (!has_reference) {
                        bounds_reference = .{ mesh_to_world.m[3], mesh_to_world.m[7], mesh_to_world.m[11] };
                        has_reference = true;
                    }
                    if (preview_bounds == null)
                        extendGroupBounds(&product_bounds, group, mesh_to_world, bounds_reference, unit_scale) catch |err| break :upload err;

                    const combined = mapping.Mat4.mul(
                        group.placement_transform,
                        group.map_transform,
                    );
                    const rigid = combined.isRigid();
                    const map_rigid = group.map_transform.isRigid();
                    if (!map_rigid and group.map_sampling_level != null) product_scaled = true;
                    const placement_rigid = group.placement_transform.isRigid();
                    const localize_map = group.map_transform_baked and rigid and map_rigid;
                    const retained_map = !group.map_transform_baked;
                    const has_host_openings = subtract_openings and
                        preparation.openings.contains(product.id);
                    const reference_map = if (marked and retained_map and group.map_transform.isIdentity() and
                        rigid and map_rigid and !has_host_openings and measurements[group_ordinal] == .none)
                    reference: {
                        const marker = source_markers.entries.items[group_marker];
                        if (marker.kind != .mapped_axis_voided) break :reference null;
                        const path = marker.mapped_path orelse break :upload error.IncompleteGeometry;
                        if (marker.product_id != product.id or marker.item_id != group.item_id or path.leaf_item_id != group.item_id)
                            break :upload error.IncompleteGeometry;
                        break :reference @as(?u64, path.source_map_id);
                    } else @as(?u64, null);
                    const can_share_structural = !marked and group.structural_master != null and
                        rigid and map_rigid and !has_host_openings and
                        !materials.colors.by_face.contains(group.item_id);
                    const structural_key: usize = if (group.structural_master) |m| @intFromPtr(m) else 0;
                    const can_share_map = reference_map != null or (!marked and group.representation_map_id != null and
                        ((rigid and map_rigid) or (retained_map and group.map_sampling_level != null)) and !has_host_openings);
                    const can_share = can_share_map or can_share_structural;
                    const shared_key: SharedGeometryKey = .{
                        .representation_map_id = reference_map orelse group.representation_map_id orelse 0,
                        .item_id = group.item_id,
                        .sampling_level = group.map_sampling_level orelse 0,
                        .anchored = group.map_anchored,
                    };
                    const sharing = if (reference_map != null) &reference_geometry else &shared_geometry;
                    const cached_geometry = if (can_share_structural)
                        structural_geometry.get(structural_key)
                    else if (can_share_map)
                        sharing.get(shared_key)
                    else
                        null;
                    const structural_alias = can_share_structural and cached_geometry != null;

                    const instance_matrix = if (localize_map or retained_map) combined else if (placement_rigid) group.placement_transform else mapping.Mat4.identity();
                    const measurement = measurements[group_ordinal];
                    const measured: ?absolute.Bound = if (measurement == .source) measurement.source else null;
                    const group_item = geom_file.byId(group.item_id);
                    const measured_sweep = measured != null and if (group_item) |item| mapping.isSweptDisk(item) else false;
                    const measured_extrude = !group.faceted and measured != null and if (group_item) |item| geom.measuredExtrusionItem(geom_file, item) else false;
                    // Recentered through-openings produce the same multi-ring
                    // topology as a voided profile. Single-ring domain checks
                    // would reject the additional cap and opening triangles.
                    const holed_extrusion = measured_extrude and (group.projected_openings or geom.hasVoidedProfile(geom_file, group_item.?));
                    const nonvoided_extrude = measured_extrude and !holed_extrusion;
                    const placement_owed = measurement == .placement;
                    const placement_candidate = coordinate_to_origin and measurement == .none and !marked and !can_share and
                        ((unit_scale == 1 and placement_rigid) or @import("render_matrix.zig").signedAxis(instance_matrix)) and group.map_transform.isIdentity() and
                        if (group_item) |item| item.isType("IFCEXTRUDEDAREASOLID") or (item.isType("IFCBOOLEANRESULT") and try geom.directSourceSelection(scratch, geom_file, product, item, report != null and opts.scopes.analytical and geom_scope.isSpace(geom_file, product.type_name)) != null) else false;
                    if (placement_owed and (marked or can_share)) break :upload error.IncompleteGeometry;
                    var geometry_index: u32 = undefined;
                    if (structural_alias) {
                        // Reuse the master's uploaded vertex/index buffers without
                        // allocating or copying geometry data, while keeping a
                        // lightweight per-item row so per-instance provenance
                        // (`geometry_representation_item_ids`) survives intact.
                        const master_g = cached_geometry.?;
                        if (geometry_vertex_offsets.items.len >= std.math.maxInt(u32))
                            return error.GeometryTooLarge;
                        geometry_index = @intCast(geometry_vertex_offsets.items.len);
                        try appendChecked(u32, abi_allocator, &geometry_vertex_chunk_indices, geometry_vertex_chunk_indices.items[master_g]);
                        try appendChecked(u32, abi_allocator, &geometry_index_chunk_indices, geometry_index_chunk_indices.items[master_g]);
                        try appendChecked(u32, abi_allocator, &geometry_vertex_offsets, geometry_vertex_offsets.items[master_g]);
                        try appendChecked(u32, abi_allocator, &geometry_vertex_counts, geometry_vertex_counts.items[master_g]);
                        try appendChecked(u32, abi_allocator, &geometry_index_offsets, geometry_index_offsets.items[master_g]);
                        try appendChecked(u32, abi_allocator, &geometry_index_counts, geometry_index_counts.items[master_g]);
                        try appendChecked(u64, abi_allocator, &representation_item_ids, group.item_id);
                        const master_prec = geometry_precision.items[master_g];
                        try appendChecked(RenderPrecision, abi_allocator, &geometry_precision, .{
                            .measurement = if (measured != null) .source else .none,
                            .holed_extrusion = holed_extrusion,
                            .faceted = group.faceted,
                            .oblique_extrusion = group.mesh.oblique,
                            .upload_loss = master_prec.upload_loss,
                            .minimum_altitude = master_prec.minimum_altitude,
                            .magnitude = master_prec.magnitude,
                        });
                        inline for (0..6) |axis| try appendChecked(
                            f32,
                            abi_allocator,
                            &geometry_bounds,
                            geometry_bounds.items[6 * @as(usize, master_g) + axis],
                        );
                    } else if (cached_geometry) |cached| {
                        geometry_index = cached;
                    } else {
                        if (geometry_vertex_offsets.items.len >= std.math.maxInt(u32))
                            return error.GeometryTooLarge;
                        geometry_index = @intCast(geometry_vertex_offsets.items.len);
                        const vertex_value_count = std.math.mul(usize, group.mesh.nv, vertex_stride) catch
                            return error.GeometryTooLarge;
                        const index_count = std.math.mul(u32, group.mesh.nt, 3) catch
                            return error.GeometryTooLarge;
                        const before_vertices = vertex_data.checkpoint();
                        const before_indices = indices.checkpoint();
                        const vertex_output = try vertex_data.reserve(vertex_value_count);
                        const index_output = try indices.reserve(index_count);
                        if (vertex_output.offset % vertex_stride != 0) return error.GeometryTooLarge;
                        const vertex_offset = vertex_output.offset / vertex_stride;
                        const index_offset = index_output.offset;
                        try appendChecked(u32, abi_allocator, &geometry_vertex_chunk_indices, vertex_output.chunk_index);
                        try appendChecked(u32, abi_allocator, &geometry_index_chunk_indices, index_output.chunk_index);
                        try appendChecked(u32, abi_allocator, &geometry_vertex_offsets, vertex_offset);
                        try appendChecked(u32, abi_allocator, &geometry_vertex_counts, group.mesh.nv);
                        try appendChecked(u32, abi_allocator, &geometry_index_offsets, index_offset);
                        try appendChecked(u32, abi_allocator, &geometry_index_counts, index_count);
                        try appendChecked(u64, abi_allocator, &representation_item_ids, group.item_id);

                        const inverse = if (localize_map)
                            group.map_transform.invertOrthonormal()
                        else
                            mapping.Mat4.identity();
                        var local_bounds = [6]f64{
                            std.math.inf(f64),
                            std.math.inf(f64),
                            std.math.inf(f64),
                            -std.math.inf(f64),
                            -std.math.inf(f64),
                            -std.math.inf(f64),
                        };
                        const direct_local = !localize_map and (retained_map or placement_rigid);
                        if (direct_local and unit_scale == 1 and !include_normals and group.mesh.raw_bounds != null) {
                            const rb = group.mesh.raw_bounds.?;
                            local_bounds = .{ rb[0], rb[1], rb[2], rb[3], rb[4], rb[5] };
                            const count_f32 = @as(usize, group.mesh.nv) * 3;
                            @memcpy(vertex_output.items[0..count_f32], group.mesh.verts[0..count_f32]);
                        } else {
                            const xform = if (localize_map) inverse else group.placement_transform;
                            const out_verts = vertex_output.items;
                            const src_verts = group.mesh.verts;
                            const src_norms = group.mesh.norms;
                            const has_rb = direct_local and group.mesh.raw_bounds != null and unit_scale > 0;
                            if (has_rb) {
                                const rb = group.mesh.raw_bounds.?;
                                inline for (0..6) |axis| local_bounds[axis] = @as(f64, rb[axis]) * unit_scale;
                            }
                            for (0..group.mesh.nv) |vertex_index| {
                                const base = vertex_index * 3;
                                const output_base = vertex_index * vertex_stride;
                                const mesh_point: [3]f64 = .{ src_verts[base], src_verts[base + 1], src_verts[base + 2] };
                                const point = if (direct_local) mesh_point else xform.transformPoint(mesh_point);
                                const scaled_point: [3]f64 = if (unit_scale == 1)
                                    point
                                else
                                    .{ point[0] * unit_scale, point[1] * unit_scale, point[2] * unit_scale };
                                if (!has_rb) updateBounds(&local_bounds, scaled_point);
                                inline for (0..3) |axis| {
                                    const f: f32 = if (direct_local and unit_scale == 1) src_verts[base + axis] else @floatCast(scaled_point[axis]);
                                    if (!std.math.isFinite(f)) break :upload error.GeometryTooLarge;
                                    out_verts[output_base + axis] = f;
                                }
                                if (include_normals) {
                                    if (direct_local) {
                                        inline for (0..3) |axis| {
                                            const n = src_norms[base + axis];
                                            if (!std.math.isFinite(n)) break :upload error.GeometryTooLarge;
                                            if (!shade) out_verts[output_base + 3 + axis] = n;
                                        }
                                    } else {
                                        const normal = xform.transformVec(.{ src_norms[base], src_norms[base + 1], src_norms[base + 2] });
                                        inline for (0..3) |axis| {
                                            const n = renderFloat(normal[axis], null) catch |err| break :upload err;
                                            if (!shade) out_verts[output_base + 3 + axis] = n;
                                        }
                                    }
                                }
                            }
                        }
                        for (group.mesh.tris, 0..) |index, output_index| {
                            const rebased = std.math.add(u32, index, vertex_offset) catch
                                return error.GeometryTooLarge;
                            index_output.items[output_index] = rebased;
                        }
                        const master_id = if (direct_local and group.mesh.borrowed) group.immutable_master_id else 0;
                        try appendChecked(RenderPrecision, abi_allocator, &geometry_precision, .{
                            .measurement = if (measured != null) .source else .none,
                            .holed_extrusion = holed_extrusion,
                            .faceted = group.faceted,
                            .oblique_extrusion = group.mesh.oblique,
                            // Numeric property of these immutable uploaded fields, not source approval.
                            .minimum_altitude = if (nonvoided_extrude or (measured == null and coordinate_to_origin)) renderMinimumAltitude(vertex_output.items, index_output.items, vertex_stride, vertex_offset) else 0,
                            .magnitude = .{
                                render_rounding.maxF64(@abs(local_bounds[0]), @abs(local_bounds[3])),
                                render_rounding.maxF64(@abs(local_bounds[1]), @abs(local_bounds[4])),
                                render_rounding.maxF64(@abs(local_bounds[2]), @abs(local_bounds[5])),
                            },
                            .immutable_master_id = master_id,
                            .borrowed_unit_scale_exact = master_id != 0 and unit_scale == 1,
                        });
                        {
                            // Also retained privately when bounds are omitted: model
                            // bounds must contain the serialized render expression.
                            inline for (0..6) |axis| try appendChecked(
                                f32,
                                abi_allocator,
                                &geometry_bounds,
                                renderFloat(local_bounds[axis], null) catch |err| break :upload err,
                            );
                        }
                        if (context.auto_glb_frame and shade and try uploads.reuse(abi_allocator, &vertex_data, &indices, geometry_columns, geometry_index)) {
                            vertex_data.rewind(before_vertices);
                            indices.rewind(before_indices);
                        }
                        if (can_share_structural) {
                            try product_shared_inserts.append(abi_allocator, .{ .structural = structural_key });
                            try structural_geometry.put(abi_allocator, structural_key, geometry_index);
                        } else if (can_share_map) {
                            try product_shared_inserts.append(abi_allocator, if (reference_map != null) .{ .reference = shared_key } else .{ .shared = shared_key });
                            try sharing.put(abi_allocator, shared_key, geometry_index);
                        }
                        if (group.mesh.tri_faces.len == group.mesh.nt and group.mesh.source_face_count != 0 and
                            materials.colors.by_face.contains(group.item_id))
                        {
                            const owned = try abi_allocator.dupe(u32, group.mesh.tri_faces);
                            errdefer abi_allocator.free(owned);
                            try geometry_tri_faces.put(abi_allocator, geometry_index, .{
                                .tri_faces = owned,
                                .source_face_count = group.mesh.source_face_count,
                            });
                        }
                    }

                    if ((measured != null or placement_owed or placement_candidate) and geometry_index < product_geometry_start)
                        try product_precision_undo.append(abi_allocator, .{ .geometry = geometry_index, .value = geometry_precision.items[geometry_index] });
                    var render_upload_error: absolute.Bound = .{ 0, 0, 0 };
                    if (measured) |before| {
                        const g = geometry_index;
                        const offset = geometry_vertex_offsets.items[g];
                        const count = geometry_vertex_counts.items[g];
                        const fields = vertex_data.chunks.items[geometry_vertex_chunk_indices.items[g]][@as(usize, offset) * vertex_stride ..][0 .. @as(usize, count) * vertex_stride];
                        const corners = indices.chunks.items[geometry_index_chunk_indices.items[g]][geometry_index_offsets.items[g]..][0..geometry_index_counts.items[g]];
                        if (count != group.mesh.nv or corners.len != group.mesh.tris.len) break :upload error.IncompleteGeometry;
                        const same_pinned_master = cached_geometry != null and group.mesh.borrowed and group.immutable_master_id != 0 and group.immutable_master_id == geometry_precision.items[g].immutable_master_id;
                        if (cached_geometry != null and !same_pinned_master) {
                            for (corners, group.mesh.tris) |actual, source| if (actual < offset or actual - offset != source) break :upload error.IncompleteGeometry;
                        }
                        if (geometry_precision.items[g].measurement != .source) break :upload error.IncompleteGeometry;
                        if (measured_sweep and (!retained_map or localize_map)) break :upload error.IncompleteGeometry;
                        const ordinary_holed = measured_extrude and !nonvoided_extrude;
                        if (ordinary_holed) {
                            var linear = if (localize_map) group.map_transform.invertOrthonormal() else if (retained_map or placement_rigid) mapping.Mat4.identity() else group.placement_transform;
                            for (0..3) |row| for (0..3) |column| {
                                linear.m[row * 4 + column] *= unit_scale;
                            };
                            if (!try @import("render_matrix.zig").preservesPositiveSupport(group.mesh.verts, 3, fields, vertex_stride, count, corners, offset, linear, null)) {
                                if (!exclude_failed_products or !@import("render_tolerance.zig").uploadAcceptable(group.mesh.verts, fields, vertex_stride, count, corners, offset, linear)) break :upload error.IncompleteGeometry;
                                geometry_precision.items[g].upload_loss = try @import("render_matrix.zig").conversionLoss(group.mesh.verts, fields, vertex_stride, count, corners, offset, linear);
                            }
                        } else if (measured_extrude) {
                            if ((localize_map and !group.map_transform.isIdentity()) or (!retained_map and !placement_rigid)) break :upload error.IncompleteGeometry;
                            // Ordinary shared uploads retain their map. At unit one the
                            // first upload already proved these exact stored inputs;
                            // the generic measured-mesh cache supplies no such authority.
                            const proved_upload = same: {
                                if (cached_geometry == null or reference_map != null or marked or !retained_map or unit_scale != 1) break :same false;
                                const item = group_item orelse break :same false;
                                if (!item.isType("IFCEXTRUDEDAREASOLID")) break :same false;
                                if (same_pinned_master and geometry_precision.items[g].borrowed_unit_scale_exact) break :same true;
                                for (0..count) |i| for (0..3) |axis| {
                                    const original = group.mesh.verts[3 * i + axis];
                                    const actual = fields[vertex_stride * i + axis];
                                    if (!std.math.isFinite(original) or @as(u32, @bitCast(original)) != @as(u32, @bitCast(actual))) break :same false;
                                };
                                break :same true;
                            };
                            if (!proved_upload and !try geom.extrusionDomainBetween(abi_allocator, group.mesh.verts, 3, fields, vertex_stride, count, corners, offset, null)) {
                                var linear = mapping.Mat4.identity();
                                for (0..3) |axis| linear.m[5 * axis] = unit_scale;
                                if (!exclude_failed_products or !@import("render_tolerance.zig").uploadAcceptable(group.mesh.verts, fields, vertex_stride, count, corners, offset, linear)) break :upload error.IncompleteGeometry;
                                geometry_precision.items[g].upload_loss = try @import("render_matrix.zig").conversionLoss(group.mesh.verts, fields, vertex_stride, count, corners, offset, linear);
                            }
                        }
                        const fast_occ = same_pinned_master and geometry_precision.items[g].borrowed_unit_scale_exact and std.mem.eql(f64, &mesh_to_world.m, &instance_matrix.m) and finite_mat: {
                            for (mesh_to_world.m) |mv| if (!std.math.isFinite(mv)) break :finite_mat false;
                            break :finite_mat true;
                        };
                        if (fast_occ) {
                            absolute.occurrence(&render_upload_error, before, .{ 0, 0, 0 }, .{ 0, 0, 0 }, mesh_to_world, instance_matrix, 1) catch |err| break :upload err;
                        } else {
                            absolute.occurrences(&render_upload_error, before, group.mesh.verts, fields, vertex_stride, count, mesh_to_world, instance_matrix, unit_scale) catch |err| break :upload err;
                        }
                    } else if (cached_geometry != null and geometry_precision.items[geometry_index].measurement != .none) break :upload error.IncompleteGeometry;

                    if (placement_owed or placement_candidate) {
                        const g = geometry_index;
                        const offset = geometry_vertex_offsets.items[g];
                        const count = geometry_vertex_counts.items[g];
                        const fields = vertex_data.chunks.items[geometry_vertex_chunk_indices.items[g]][@as(usize, offset) * vertex_stride ..];
                        const corners = indices.chunks.items[geometry_index_chunk_indices.items[g]][geometry_index_offsets.items[g]..][0..geometry_index_counts.items[g]];
                        if (count != group.mesh.nv or corners.len != group.mesh.tris.len) break :upload error.IncompleteGeometry;
                        if (cached_geometry != null) {
                            for (corners, group.mesh.tris) |actual, source| if (actual < offset or actual - offset != source) break :upload error.IncompleteGeometry;
                        }
                        // Exact algebraic zero for this stage, not a source bound:
                        // identical finite transforms, unit one and unchanged points.
                        var exact = unit_scale == 1 and std.mem.eql(f64, &mesh_to_world.m, &instance_matrix.m);
                        for (mesh_to_world.m) |value| exact = exact and std.math.isFinite(value);
                        for (0..count) |i| for (0..3) |axis| {
                            const source = group.mesh.verts[3 * i + axis];
                            const output = fields[i * vertex_stride + axis];
                            exact = exact and std.math.isFinite(source) and source == output;
                        };
                        if (placement_owed and !exact) break :upload error.IncompleteGeometry;
                        if (exact) geometry_precision.items[g].measurement = if (placement_owed) .placement else .placement_candidate;
                        if (!exact and placement_candidate and @import("render_matrix.zig").signedAxis(instance_matrix) and
                            std.mem.eql(f64, &mesh_to_world.m, &instance_matrix.m))
                        {
                            // Preserve all original clipped triangles through the SI cast,
                            // then retain its outward error against the completed mesh.
                            var scaled = mapping.Mat4.identity();
                            for (0..3) |axis| scaled.m[5 * axis] = unit_scale;
                            if (try @import("render_matrix.zig").preservesCoordinateSeparation(abi_allocator, group.mesh.verts, fields, vertex_stride, count) and
                                try @import("render_matrix.zig").preservesPositiveSupport(group.mesh.verts, 3, fields, vertex_stride, count, corners, offset, scaled, null))
                            {
                                try absolute.occurrences(&geometry_precision.items[g].placement_upload_error, .{ 0, 0, 0 }, group.mesh.verts, fields, vertex_stride, count, mesh_to_world, instance_matrix, unit_scale);
                                geometry_precision.items[g].measurement = .placement_candidate;
                            }
                        }
                    }

                    // Retain every unmeasured occurrence's actual upload residual
                    // before the completed mesh dies, including deferred .none and
                    // reused uploads. Measured routes already include it in source.
                    if (exclude_failed_products and measured == null) {
                        const g = geometry_index;
                        const offset = geometry_vertex_offsets.items[g];
                        const count = geometry_vertex_counts.items[g];
                        const fields = vertex_data.chunks.items[geometry_vertex_chunk_indices.items[g]][@as(usize, offset) * vertex_stride ..];
                        const corners = indices.chunks.items[geometry_index_chunk_indices.items[g]][geometry_index_offsets.items[g]..][0..geometry_index_counts.items[g]];
                        if (count != group.mesh.nv or corners.len != group.mesh.tris.len) break :upload error.IncompleteGeometry;
                        const same_pinned_master = cached_geometry != null and group.mesh.borrowed and group.immutable_master_id != 0 and group.immutable_master_id == geometry_precision.items[g].immutable_master_id;
                        if (cached_geometry != null and !same_pinned_master) {
                            for (corners, group.mesh.tris) |actual, source| if (actual < offset or actual - offset != source) break :upload error.IncompleteGeometry;
                        }
                        const fast_occ = same_pinned_master and geometry_precision.items[g].borrowed_unit_scale_exact and std.mem.eql(f64, &mesh_to_world.m, &instance_matrix.m) and finite_mat: {
                            for (mesh_to_world.m) |mv| if (!std.math.isFinite(mv)) break :finite_mat false;
                            break :finite_mat true;
                        };
                        if (!fast_occ) {
                            absolute.occurrences(&render_upload_error, .{ 0, 0, 0 }, group.mesh.verts, fields, vertex_stride, count, mesh_to_world, instance_matrix, unit_scale) catch |err| break :upload err;
                        }
                    }

                    const material_index_usize = materials.internItem(
                        abi_allocator,
                        geom_file,
                        product,
                        group.mapped_style_id orelse group.item_id,
                    ) catch return error.OutOfMemory;
                    if (material_index_usize > std.math.maxInt(u32))
                        return error.GeometryTooLarge;
                    const material = materials.get(material_index_usize);
                    var instance_flags: u8 = 0;
                    if (determinant(combined) < 0) instance_flags |= 0x01;
                    if (material.a < 1.0) instance_flags |= 0x02;
                    if (!rigid) instance_flags |= 0x04;
                    const instance_entity_index = model.indexOfExpressId(product.id);
                    if (marked) {
                        const marker = &source_markers.entries.items[group_marker];
                        if (marker.product_id != product.id or marker.item_id != group.item_id or
                            group.representation_map_id != null or marker.geometry_index != std.math.maxInt(u32) or
                            marker.instance_index != std.math.maxInt(u32))
                            break :upload error.IncompleteGeometry;
                        marker.geometry_index = geometry_index;
                        marker.entity_index = instance_entity_index;
                        group_marker += 1;
                    }
                    try appendChecked(TempInstance, abi_allocator, &temp_instances, .{
                        // Preserve ordinary batch ordering when no palette can be overridden.
                        .mapped_style = group.mapped_style_id != null and materials.colors.by_face.contains(group.item_id),
                        .geometry_index = geometry_index,
                        .material_index = @intCast(material_index_usize),
                        .entity_index = instance_entity_index,
                        .matrix = instance_matrix,
                        .flags = instance_flags,
                        .walked = walked,
                        .location = group.diagnosticLocation(),
                        .deferred_render = group.deferred_render,
                        .double_sided_surface = group.double_sided_surface,
                        .render_upload_error = render_upload_error,
                    });
                } else if (group_marker != source_markers.entries.items.len) error.IncompleteGeometry else {};
                uploaded catch |err| {
                    if (!exclude_failed_products or (err != error.IncompleteGeometry and err != error.GeometryTooLarge))
                        return sourceFailure(report, err);
                    temp_instances.shrinkRetainingCapacity(product_instance_start);
                    source_markers.rollback(marker_start);
                    for (product_shared_inserts.items) |inserted| switch (inserted) {
                        .shared => |k| _ = shared_geometry.remove(k),
                        .reference => |k| _ = reference_geometry.remove(k),
                        .structural => |k| _ = structural_geometry.remove(k),
                    };
                    // Drop every column of this product's uploads, including a
                    // partially appended one, so later uploads stay aligned,
                    // and reclaim their reservations before later products.
                    // A candidate can point into the product being unwound.
                    uploads.candidates.clearRetainingCapacity();
                    vertex_data.rewind(vertex_checkpoint);
                    indices.rewind(index_checkpoint);
                    materials.rollback(material_checkpoint);
                    // Restore shared uploads' precision and the bounds reference
                    // so the excluded product cannot affect retained proofs.
                    var undo = product_precision_undo.items.len;
                    while (undo != 0) {
                        undo -= 1;
                        const saved = product_precision_undo.items[undo];
                        geometry_precision.items[saved.geometry] = saved.value;
                    }
                    has_reference = reference_checkpoint[0];
                    bounds_reference = reference_checkpoint[1];
                    for (product_geometry_start..geometry_vertex_offsets.items.len) |dropped_g| {
                        if (geometry_tri_faces.fetchRemove(@intCast(dropped_g))) |removed| {
                            abi_allocator.free(removed.value.tri_faces);
                        }
                    }
                    inline for (.{ &geometry_vertex_chunk_indices, &geometry_index_chunk_indices, &geometry_vertex_offsets, &geometry_vertex_counts, &geometry_index_offsets, &geometry_index_counts, &representation_item_ids, &geometry_precision }) |column| {
                        column.shrinkRetainingCapacity(@min(column.items.len, product_geometry_start));
                    }
                    geometry_bounds.shrinkRetainingCapacity(@min(geometry_bounds.items.len, 6 * product_geometry_start));
                    report.?.excludeProductAt(product.id, failing_location, failureReason(err), walked.outcome, walked.exported, walked.summary);
                    continue;
                };
                retained_scale = retained_scale or product_scaled;
                if (product_bounds[0] <= product_bounds[3]) {
                    const primary_frame = !geom_scope.isFeatureSubtraction(geom_file, product.type_name);
                    for (0..3) |axis| {
                        world_bounds[axis] = render_rounding.minF64(world_bounds[axis], product_bounds[axis]);
                        world_bounds[axis + 3] = render_rounding.maxF64(world_bounds[axis + 3], product_bounds[axis + 3]);
                        if (primary_frame) {
                            frame_bounds[axis] = render_rounding.minF64(frame_bounds[axis], product_bounds[axis]);
                            frame_bounds[axis + 3] = render_rounding.maxF64(frame_bounds[axis + 3], product_bounds[axis + 3]);
                        }
                    }
                    has_frame_bounds = has_frame_bounds or primary_frame;
                    has_bounds = true;
                    try product_world_bounds.append(abi_allocator, .{ .entity_index = model.indexOfExpressId(product.id), .bounds = product_bounds, .primary = primary_frame });
                }
            }
            materials.finishInterning(abi_allocator);
            // A request during the last walk can have cut it short.
            if (cancellation) |token| if (token.load(.acquire) != 0) return sourceFailure(report, error.Cancelled);
            std.sort.pdq(TempInstance, temp_instances.items, {}, TempInstance.lessThan);
            source_markers.order(temp_instances.items) catch |err| return sourceFailure(report, err);

            var origin: [3]f64 = .{ 0, 0, 0 };
            var origin_offset: [3]f64 = .{ 0, 0, 0 };
            const origin_bounds = if (has_frame_bounds) frame_bounds else world_bounds;
            if (coordinate_to_origin and has_bounds) for (0..3) |axis| {
                const reference_metres = bounds_reference[axis] * unit_scale;
                origin[axis] = reference_metres + (origin_bounds[axis] * 0.5 + origin_bounds[axis + 3] * 0.5);
                if (!std.math.isFinite(origin[axis])) {
                    if (report) |observed| observed.fatal(.resource_limit);
                    return error.GeometryTooLarge;
                }
                origin_offset[axis] = origin[axis] - reference_metres;
            };
            if (context.frame) |frame| {
                if (frame.fixed and coordinate_to_origin) for (0..3) |axis| {
                    origin[axis] = frame.origin[axis];
                    origin_offset[axis] = frame.origin[axis] - bounds_reference[axis] * unit_scale;
                };
                frame.reference = bounds_reference;
                frame.captured = has_reference and !frame.fixed;
            }

            var instance_geometry_indices: std.ArrayListUnmanaged(u32) = .empty;
            errdefer instance_geometry_indices.deinit(abi_allocator);
            var instance_material_indices: std.ArrayListUnmanaged(u32) = .empty;
            errdefer instance_material_indices.deinit(abi_allocator);
            var instance_entity_indices: std.ArrayListUnmanaged(u32) = .empty;
            errdefer instance_entity_indices.deinit(abi_allocator);
            var render_entity_express_ids: std.ArrayListUnmanaged(u64) = .empty;
            errdefer render_entity_express_ids.deinit(abi_allocator);
            var render_entity_type_ids: std.ArrayListUnmanaged(u16) = .empty;
            errdefer render_entity_type_ids.deinit(abi_allocator);
            var render_entity_indices: std.AutoHashMapUnmanaged(u32, u32) = .empty;
            defer render_entity_indices.deinit(abi_allocator);
            var instance_matrices: std.ArrayListUnmanaged(f32) = .empty;
            errdefer instance_matrices.deinit(abi_allocator);
            var instance_flags: std.ArrayListUnmanaged(u8) = .empty;
            errdefer instance_flags.deinit(abi_allocator);
            var batch_geometry_indices: std.ArrayListUnmanaged(u32) = .empty;
            errdefer batch_geometry_indices.deinit(abi_allocator);
            var batch_material_indices: std.ArrayListUnmanaged(u32) = .empty;
            errdefer batch_material_indices.deinit(abi_allocator);
            var batch_instance_offsets: std.ArrayListUnmanaged(u32) = .empty;
            errdefer batch_instance_offsets.deinit(abi_allocator);
            var batch_instance_counts: std.ArrayListUnmanaged(u32) = .empty;
            errdefer batch_instance_counts.deinit(abi_allocator);
            var batch_flags: std.ArrayListUnmanaged(u8) = .empty;
            errdefer batch_flags.deinit(abi_allocator);

            const instance_count = temp_instances.items.len;
            const matrix_value_count = std.math.mul(usize, instance_count, 16) catch
                return error.GeometryTooLarge;
            instance_geometry_indices.ensureTotalCapacityPrecise(abi_allocator, instance_count) catch
                return error.OutOfMemory;
            instance_material_indices.ensureTotalCapacityPrecise(abi_allocator, instance_count) catch
                return error.OutOfMemory;
            instance_entity_indices.ensureTotalCapacityPrecise(abi_allocator, instance_count) catch
                return error.OutOfMemory;
            instance_matrices.ensureTotalCapacityPrecise(abi_allocator, matrix_value_count) catch
                return error.OutOfMemory;
            instance_flags.ensureTotalCapacityPrecise(abi_allocator, instance_count) catch
                return error.OutOfMemory;

            // File-level facts; preserve optional failure at each consumer below.
            const strict_unit_scale = preparation.strict_unit_scale;
            var frame_rebased = coordinate_to_origin;
            var rendered_bounds: [6]f64 = .{ std.math.inf(f64), std.math.inf(f64), std.math.inf(f64), -std.math.inf(f64), -std.math.inf(f64), -std.math.inf(f64) };
            var marker_cursor: usize = 0;
            // Select the frame on actual reserved matrix storage. Uploaded fields
            // and completed matrices remain immutable throughout final validation.
            // Best effort excludes every instance of a product with a failed
            // final check. Keep its first failure; report after frame selection.
            var excluded: std.AutoArrayHashMapUnmanaged(u32, Exclusion) = .empty;
            defer excluded.deinit(abi_allocator);
            // Lazy, once-only preflight of immutable uploads and both frames.
            // Cache per-product alternate support for the candidate-specific
            // gain vote; a global veto/gain is independent of iteration order.
            var alternate_ready = false;
            var alternate_veto = false;
            var alternate_gain = false;
            const FrameViability = struct { preferred: bool = true, alternate: bool = true };
            var alternate_products: std.AutoHashMapUnmanaged(u32, FrameViability) = .empty;
            defer alternate_products.deinit(abi_allocator);
            // Checks take their memory where the threads do, so that a batch's
            // output limit sees the same bytes whoever makes them.
            const check_allocator = if (threaded) walker.shared else abi_allocator;
            var render_losses: LossMap = .empty;
            defer render_losses.deinit(check_allocator);
            // Placement in binary32 loses millimetres some 10 km from the origin,
            // so one stray product can cost all others theirs. When the midpoint
            // rejects products, also try the densest parts of the model, and keep
            // the origin that rejects the fewest. The midpoint wins a tie. Only
            // primary products count where there are any, as for the midpoint.
            const middle = .{ origin, origin_offset };
            var centre: ?[3]f64 = null;
            var best: ?[3]f64 = null;
            var fewest: usize = std.math.maxInt(usize);
            const fixed_frame = if (context.frame) |frame| frame.fixed else false;
            var widths: []const f64 = if (coordinate_to_origin and exclude_failed_products and !fixed_frame) &.{ 65536, 32768, 16384, 8192, 4096 } else &.{};
            const can_retry_scaled = retained_scale and !bake_scaled;
            matrix_frame: while (true) {
                for (temp_instances.items) |instance| {
                    var failure_detail: geom.diagnostics.Detail = .precision_loss;
                    errdefer if (report) |observed| {
                        if (observed.failure) |reason| observed.fatalItemDetailAt(model.expressIdAt(instance.entity_index), instance.location, reason, if (reason == .invalid_geometry) failure_detail else geom.diagnostics.defaultDetail(reason), instance.walked.summary);
                    };
                    if (cancellation) |token| if (token.load(.acquire) != 0) return sourceFailure(report, error.Cancelled);
                    if (instance.entity_index == unresolved_entity_index) return error.GeometryTooLarge;
                    const geometry_index = instance.geometry_index;
                    const candidate = geometry_precision.items[geometry_index].measurement == .placement_candidate;
                    var placement_required = geometry_precision.items[geometry_index].measurement == .placement or
                        (coordinate_to_origin and !frame_rebased and candidate);
                    if (candidate and frame_rebased) {
                        const fields = vertex_data.chunks.items[geometry_vertex_chunk_indices.items[geometry_index]][@as(usize, geometry_vertex_offsets.items[geometry_index]) * vertex_stride ..];
                        const corners = indices.chunks.items[geometry_index_chunk_indices.items[geometry_index]][geometry_index_offsets.items[geometry_index]..][0..geometry_index_counts.items[geometry_index]];
                        checkRebasedInstance(abi_allocator, fields, corners, vertex_stride, geometry_vertex_offsets.items[geometry_index], geometry_vertex_counts.items[geometry_index], geometry_precision.items[geometry_index], instance.matrix, unit_scale, bounds_reference, origin_offset) catch |err| {
                            if (err == error.GeometryTooLarge and exclude_failed_products) {
                                // This instance's matrix is outside f32: exclude its product.
                                try instance_matrices.appendNTimes(abi_allocator, 0, 16);
                                try noteExclusion(abi_allocator, &excluded, instance, .resource_limit, .resource_limit);
                                continue;
                            }
                            if (err != error.IncompleteGeometry) return sourceFailure(report, err);
                            placement_required = true;
                        };
                    }
                    const matrix_start = instance_matrices.items.len;
                    appendMatrix(abi_allocator, &instance_matrices, instance.matrix, unit_scale, bounds_reference, if (frame_rebased) origin_offset else null, null) catch |err| {
                        // An instance matrix outside f32 belongs to its product.
                        if (err != error.GeometryTooLarge or !exclude_failed_products or matrix_start > std.math.maxInt(u32) - 16)
                            return sourceFailure(report, err);
                        instance_matrices.shrinkRetainingCapacity(matrix_start);
                        try instance_matrices.appendNTimes(abi_allocator, 0, 16);
                        try noteExclusion(abi_allocator, &excluded, instance, .resource_limit, .resource_limit);
                        continue;
                    };
                    const serialized = instance_matrices.items[instance_matrices.items.len - 16 ..][0..16];
                    if (placement_required) {
                        var placement_rounding = false;
                        const checked: RenderBuildError!void = placement_check: {
                            const g = instance.geometry_index;
                            const product = geom_file.byId(model.expressIdAt(instance.entity_index)) orelse break :placement_check error.IncompleteGeometry;
                            const item = geom_file.byId(representation_item_ids.items[g]) orelse break :placement_check error.IncompleteGeometry;
                            const analytical = report != null and opts.scopes.analytical and geom_scope.isSpace(geom_file, product.type_name);
                            const source_precision = (geom.ordinaryProductPrecision(check_allocator, geom_file, product, item, analytical) catch |err| break :placement_check if (err == error.OutOfMemory) error.OutOfMemory else error.IncompleteGeometry) orelse break :placement_check error.IncompleteGeometry;
                            if ((strict_unit_scale orelse break :placement_check error.IncompleteGeometry) != unit_scale) break :placement_check error.IncompleteGeometry;
                            placement_rounding = true;
                            const declared = render_rounding.multiply(.{ .low = source_precision, .high = source_precision }, .{ .low = unit_scale, .high = unit_scale }).low;
                            const precision = @import("render_tolerance.zig").forBounds(declared, geometry_bounds.items[6 * @as(usize, g) ..][0..6].*, serialized);
                            if (!exclude_failed_products and unit_scale != 1 and !absolute.within(geometry_precision.items[g].placement_upload_error, declared)) break :placement_check error.IncompleteGeometry;
                            const fields = vertex_data.chunks.items[geometry_vertex_chunk_indices.items[g]][@as(usize, geometry_vertex_offsets.items[g]) * vertex_stride ..];
                            const corners = indices.chunks.items[geometry_index_chunk_indices.items[g]][geometry_index_offsets.items[g]..][0..geometry_index_counts.items[g]];
                            const accurate = if (unit_scale == 1)
                                @import("render_matrix.zig").placementAccurate(fields, corners, vertex_stride, geometry_vertex_offsets.items[g], geometry_vertex_counts.items[g], instance.matrix, serialized, unit_scale, origin, declared)
                            else
                                @import("render_matrix.zig").scaledAxisPlacementAccurate(fields, corners, vertex_stride, geometry_vertex_offsets.items[g], geometry_vertex_counts.items[g], geometry_precision.items[g].placement_upload_error, instance.matrix, serialized, unit_scale, origin, declared);
                            const at_declared = accurate catch |err| break :placement_check err;
                            const admitted = if (at_declared) true else recovery: {
                                const widened = if (unit_scale == 1)
                                    @import("render_matrix.zig").placementAccurate(fields, corners, vertex_stride, geometry_vertex_offsets.items[g], geometry_vertex_counts.items[g], instance.matrix, serialized, unit_scale, origin, precision) catch |err| break :placement_check err
                                else
                                    @import("render_matrix.zig").scaledAxisPlacementAccurate(fields, corners, vertex_stride, geometry_vertex_offsets.items[g], geometry_vertex_counts.items[g], geometry_precision.items[g].placement_upload_error, instance.matrix, serialized, unit_scale, origin, precision) catch |err| break :placement_check err;
                                break :recovery widened and @import("render_matrix.zig").preservesClosedSupport(fields, vertex_stride, fields, vertex_stride, geometry_vertex_counts.items[g], corners, geometry_vertex_offsets.items[g], instance.matrix, serialized) catch |err| break :placement_check err;
                            };
                            if (!admitted) {
                                const alternate_safe = if (!exclude_failed_products) true else if (!context.auto_glb_frame or centre != null or !frame_rebased or geometry_precision.items[g].measurement != .placement_candidate) false else alternate: {
                                    // A product unrenderable in both frames has no vote.
                                    if (!alternate_ready) {
                                        for (temp_instances.items) |sibling| {
                                            const sg = sibling.geometry_index;
                                            const sf = vertex_data.chunks.items[geometry_vertex_chunk_indices.items[sg]][@as(usize, geometry_vertex_offsets.items[sg]) * vertex_stride ..];
                                            const si = indices.chunks.items[geometry_index_chunk_indices.items[sg]][geometry_index_offsets.items[sg]..][0..geometry_index_counts.items[sg]];
                                            const closed = if (geom_file.byId(representation_item_ids.items[sg])) |sibling_item| (geom.closedSolidItem(geom_file, sibling_item) or sibling_item.isType("IFCBOOLEANRESULT") or sibling_item.isType("IFCBOOLEANCLIPPINGRESULT")) else false;
                                            var alternate_matrix = matrixPreview(sibling.matrix, unit_scale, .{ 0, 0, 0 }, null);
                                            var preferred = matrixPreview(sibling.matrix, unit_scale, bounds_reference, origin_offset);
                                            const sg_bounds = geometry_bounds.items[6 * @as(usize, sg) ..][0..6].*;
                                            const alternate_ok = alternate_matrix != null and acceptableRender(sf, si, vertex_stride, geometry_vertex_offsets.items[sg], geometry_vertex_counts.items[sg], sibling.render_upload_error, sibling.matrix, &alternate_matrix.?, unit_scale, .{ 0, 0, 0 }, .{ 0, 0, 0 }, closed, sg_bounds);
                                            const preferred_ok = preferred != null and acceptableRender(sf, si, vertex_stride, geometry_vertex_offsets.items[sg], geometry_vertex_counts.items[sg], sibling.render_upload_error, sibling.matrix, &preferred.?, unit_scale, bounds_reference, origin_offset, closed, sg_bounds);
                                            const vote = try alternate_products.getOrPut(abi_allocator, sibling.entity_index);
                                            if (!vote.found_existing) vote.value_ptr.* = .{};
                                            vote.value_ptr.preferred = vote.value_ptr.preferred and preferred_ok;
                                            vote.value_ptr.alternate = vote.value_ptr.alternate and alternate_ok;
                                        }
                                        // Publication/exclusion is atomic per product. An
                                        // item cannot vote for a frame its product fails.
                                        var votes = alternate_products.valueIterator();
                                        while (votes.next()) |vote| {
                                            alternate_veto = alternate_veto or (vote.preferred and !vote.alternate);
                                            alternate_gain = alternate_gain or (vote.alternate and !vote.preferred);
                                        }
                                        alternate_ready = true;
                                    }
                                    break :alternate !alternate_veto and (alternate_gain or ((alternate_products.get(instance.entity_index) orelse FrameViability{ .preferred = false, .alternate = false }).alternate));
                                };
                                if (context.auto_glb_frame and centre == null and frame_rebased and geometry_precision.items[g].measurement == .placement_candidate and alternate_safe) {
                                    if (cancellation) |token| if (token.load(.acquire) != 0) break :placement_check error.Cancelled;
                                    // Retry only final placement. Geometry and source obligations stay immutable.
                                    frame_rebased = false;
                                    excluded.clearRetainingCapacity();
                                    origin = .{ 0, 0, 0 };
                                    origin_offset = .{ 0, 0, 0 };
                                    instance_matrices.clearRetainingCapacity();
                                    continue :matrix_frame;
                                }
                                break :placement_check error.IncompleteGeometry;
                            }
                            var rounded: [12]f32 = undefined;
                            for (0..3) |row| for (0..4) |column| {
                                rounded[4 * row + column] = serialized[4 * column + row];
                            };
                            @import("render_matrix.zig").checkDistinctPositionsWithin(abi_allocator, fields, corners, vertex_stride, geometry_vertex_offsets.items[g], geometry_vertex_counts.items[g], rounded, instance.matrix, @import("render_tolerance.zig").seam(declared)) catch |err| {
                                if (err == error.IncompleteGeometry) failure_detail = .render_precision;
                                break :placement_check err;
                            };

                            break :placement_check;
                        };
                        checked catch |err| {
                            if (err != error.IncompleteGeometry and err != error.GeometryTooLarge) return sourceFailure(report, err);
                            const g = instance.geometry_index;
                            const fields = vertex_data.chunks.items[geometry_vertex_chunk_indices.items[g]][@as(usize, geometry_vertex_offsets.items[g]) * vertex_stride ..];
                            const corners = indices.chunks.items[geometry_index_chunk_indices.items[g]][geometry_index_offsets.items[g]..][0..geometry_index_counts.items[g]];
                            if (exclude_failed_products and err == error.IncompleteGeometry and placement_rounding and
                                acceptableRender(fields, corners, vertex_stride, geometry_vertex_offsets.items[g], geometry_vertex_counts.items[g], instance.render_upload_error, instance.matrix, serialized, unit_scale, if (frame_rebased) bounds_reference else .{ 0, 0, 0 }, if (frame_rebased) origin_offset else .{ 0, 0, 0 }, true, geometry_bounds.items[6 * @as(usize, g) ..][0..6].*)) continue;
                            if (can_retry_scaled and err == error.IncompleteGeometry) return error.RetryScaled;
                            if (!exclude_failed_products) return sourceFailure(report, err);
                            try noteExclusion(abi_allocator, &excluded, instance, failureReason(err), if (err == error.IncompleteGeometry) failure_detail else geom.diagnostics.defaultDetail(failureReason(err)));
                        };
                    }
                }
                if (threaded) product_scratch.restart();
                var validation = .{
                    .abi_allocator = check_allocator,
                    .geom_file = geom_file,
                    .model = model,
                    .opts = &opts,
                    .report = report,
                    .geometry_precision = geometry_precision,
                    .representation_item_ids = representation_item_ids,
                    .cancellation = cancellation,
                    .product_scratch = product_scratch,
                    .product_mesh_limit = &product_mesh_limit,
                    .backing_limit = backing_limit,
                    .scratch = scratch,
                    .preparation = preparation,
                    .vertex_data = &vertex_data,
                    .indices = &indices,
                    .geometry_vertex_chunk_indices = geometry_vertex_chunk_indices,
                    .geometry_vertex_offsets = geometry_vertex_offsets,
                    .geometry_vertex_counts = geometry_vertex_counts,
                    .geometry_index_chunk_indices = geometry_index_chunk_indices,
                    .geometry_index_offsets = geometry_index_offsets,
                    .geometry_index_counts = geometry_index_counts,
                    .vertex_stride = vertex_stride,
                    .unit_scale = unit_scale,
                    .origin = origin,
                    .frame_rebased = frame_rebased,
                    .bounds_reference = bounds_reference,
                    .origin_offset = origin_offset,
                    .strict_unit_scale = strict_unit_scale,
                    .coordinate_to_origin = coordinate_to_origin,
                    .geometry_bounds = geometry_bounds,
                    .exclude_failed_products = exclude_failed_products,
                    .instance_matrices = instance_matrices,
                };
                const proofs: ?[]Proof = if (threaded and walker.started > 1)
                    parallelFinal(&validation, temp_instances.items, &source_markers, walker.started)
                else
                    null;
                defer if (proofs) |results| check_allocator.free(results);
                var final_bounds: FinalBounds = .{};
                for (temp_instances.items, 0..) |instance, index| {
                    var failure_detail: geom.diagnostics.Detail = if (instance.deferred_render) .render_precision else .precision_loss;
                    errdefer if (report) |observed| {
                        if (observed.failure) |reason| observed.fatalItemDetailAt(model.expressIdAt(instance.entity_index), instance.location, reason, if (reason == .invalid_geometry) failure_detail else geom.diagnostics.defaultDetail(reason), instance.walked.summary);
                    };
                    const marker = if (source_markers.committed != 0)
                        source_markers.consume(&marker_cursor, index, instance.geometry_index, instance.entity_index, model.expressIdAt(instance.entity_index), representation_item_ids.items[instance.geometry_index]) catch |err| return sourceFailure(report, err)
                    else
                        null;
                    // Already excluded: its marker is consumed in order, but its
                    // remaining checks cannot publish anything.
                    if (excluded.contains(instance.entity_index)) continue;
                    if (proofs) |results| switch (results[index]) {
                        .passed => continue,
                        .loss => |loss| {
                            // Open-support recovery can reclassify prior losses. Replay
                            // when this product already has a contribution in order.
                            const entry = try render_losses.getOrPut(check_allocator, instance.entity_index);
                            if (!entry.found_existing) {
                                entry.value_ptr.* = .{ .loss = loss, .location = instance.location };
                                continue;
                            }
                        },
                        .ordered, .pending => {},
                    };
                    if (try checkFinal(&validation, &final_bounds, instance, index, marker, &render_losses, &failure_detail)) |failure| {
                        const err = failure.reason;
                        if (can_retry_scaled and err == error.IncompleteGeometry) return error.RetryScaled;
                        if (!exclude_failed_products or (err != error.IncompleteGeometry and err != error.GeometryTooLarge)) return sourceFailure(report, err);
                        try noteExclusion(abi_allocator, &excluded, instance, failureReason(err), if (err == error.IncompleteGeometry) failure_detail else geom.diagnostics.defaultDetail(failureReason(err)));
                    }
                }
                if (can_retry_scaled and render_losses.count() != 0) return error.RetryScaled;
                var rejected: usize = 0;
                if (excluded.count() != 0) for (product_world_bounds.items) |product| {
                    rejected += @intFromBool(product.primary == has_frame_bounds and excluded.contains(product.entity_index));
                };
                if (rejected < fewest) {
                    fewest = rejected;
                    best = centre;
                }
                if (fewest == 0) break;
                centre = while (widths.len != 0) {
                    defer widths = widths[1..];
                    const found = try densestCentre(check_allocator, product_world_bounds.items, has_frame_bounds, origin_bounds, widths[0]) orelse continue;
                    // A narrower cube often holds the same products.
                    if (best == null or !std.mem.eql(f64, &best.?, &found)) break found;
                } else if (std.meta.eql(centre, best)) break else best;
                origin, origin_offset = middle;
                if (centre) |found| for (0..3) |axis| {
                    const reference_metres = bounds_reference[axis] * unit_scale;
                    origin[axis] = reference_metres + found[axis];
                    origin_offset[axis] = origin[axis] - reference_metres;
                };
                frame_rebased = coordinate_to_origin;
                excluded.clearRetainingCapacity();
                render_losses.clearRetainingCapacity();
                instance_matrices.clearRetainingCapacity();
                marker_cursor = 0;
            }
            if (context.frame) |frame| frame.origin = origin;
            var strict_render_loss = false;
            for (temp_instances.items) |instance| {
                if (excluded.contains(instance.entity_index)) continue;
                if (render_losses.fetchRemove(instance.entity_index)) |entry| {
                    if (report) |observed| {
                        observed.renderLossAt(model.expressIdAt(instance.entity_index), entry.value.location, instance.walked.outcome, instance.walked.summary, entry.value.loss.collapsed + entry.value.loss.reversed, entry.value.loss.large_collapsed + entry.value.loss.damage_reversed);
                        if (observed.mode == .strict and !strict_render_loss) {
                            observed.fatal(.invalid_geometry);
                            observed.attribute(model.expressIdAt(instance.entity_index), entry.value.location.item_id);
                            strict_render_loss = true;
                        }
                    }
                }
            }
            if (strict_render_loss) return error.IncompleteGeometry;
            if (!source_markers.complete(marker_cursor)) return sourceFailure(report, error.IncompleteGeometry);
            // Packing allocates only from the caller's allocator.
            clearProductLimits(product_scratch, &product_mesh_limit, backing_limit);
            if (excluded.count() != 0) {
                // No instance, upload or bound of an excluded product is published.
                // Retained instances were validated against this unchanged frame.
                for (excluded.keys(), excluded.values()) |entity_index, exclusion| {
                    report.?.excludeProductDetailAt(model.expressIdAt(entity_index), exclusion.location, exclusion.reason, exclusion.detail, exclusion.walked.outcome, exclusion.walked.exported, exclusion.walked.summary);
                }
                var kept: usize = 0;
                for (temp_instances.items, 0..) |instance, index| {
                    if (excluded.contains(instance.entity_index)) continue;
                    if (kept != index) {
                        temp_instances.items[kept] = instance;
                        @memcpy(instance_matrices.items[16 * kept ..][0..16], instance_matrices.items[16 * index ..][0..16]);
                    }
                    kept += 1;
                }
                temp_instances.shrinkRetainingCapacity(kept);
                instance_matrices.shrinkRetainingCapacity(16 * kept);
                world_bounds = empty_bounds;
                has_bounds = false;
                for (product_world_bounds.items) |entry| {
                    if (excluded.contains(entry.entity_index)) continue;
                    for (0..3) |axis| {
                        world_bounds[axis] = render_rounding.minF64(world_bounds[axis], entry.bounds[axis]);
                        world_bounds[axis + 3] = render_rounding.maxF64(world_bounds[axis + 3], entry.bounds[axis + 3]);
                    }
                    has_bounds = true;
                }
                compact_geometry = true;
            }
            var expansion = FaceRows{ .budget = &render_budget };
            defer expansion.release();
            if (try splitFaceColors(abi_allocator, &expansion, &temp_instances, &instance_matrices, vertex_stride, &vertex_data, &indices, geometry_columns, &materials, &geometry_tri_faces, cancellation)) compact_geometry = true;
            // Final-stage exclusions can leave materials only they referenced.
            if (compact_geometry) try compactMaterials(abi_allocator, temp_instances.items, &materials);
            if (compact_geometry or instancing) try compactGeometry(abi_allocator, temp_instances.items, vertex_stride, &vertex_data, &indices, geometry_columns, instancing);
            var storage: RenderStorage = .{};
            errdefer storage.deinit(abi_allocator);
            const threads: usize = if (!threaded or !shade) 1 else if (context.execution.workers != 0) context.execution.workers else std.Thread.getCpuCount() catch 1;
            if (flags & glb_mesh_preview != 0)
                storage.preview_source_triangles = try previewMeshes(abi_allocator, product_scratch, &vertex_data, &indices, geometry_columns, temp_instances.items, instance_matrices.items, threads, cancellation);
            if (shade) {
                shadeCreases(abi_allocator, product_scratch, &vertex_data, &indices, geometry_columns, instancing or uploads.shared, threads, cancellation) catch |err| {
                    const limited = product_scratch.last_failure_was_limit or (if (backing_limit) |flag| flag.* else false);
                    if (err == error.GeometryTooLarge or (err == error.OutOfMemory and limited)) {
                        if (report) |observed| observed.fatal(.resource_limit);
                        return error.GeometryTooLarge;
                    }
                    return err;
                };
            }
            // Only final rows survive filtering and face-color splitting. Use the
            // same frame as appendMatrix, before its binary32 conversion.
            if (context.execution.clash_translations) {
                const count = std.math.mul(usize, 3, temp_instances.items.len) catch return error.GeometryTooLarge;
                if (!render_budget.reserve(count *| @sizeOf(f64))) return error.GeometryTooLarge;
                storage.clash_translations = try abi_allocator.alloc(f64, count);
            }
            for (temp_instances.items, 0..) |instance, index| {
                const serialized = instance_matrices.items[16 * index ..][0..16];
                if (context.execution.clash_translations) {
                    for (0..3) |row| {
                        storage.clash_translations[3 * index + row] = @import("render_matrix.zig").component(
                            instance.matrix,
                            row,
                            3,
                            unit_scale,
                            bounds_reference,
                            if (frame_rebased) origin_offset else null,
                        );
                    }
                }
                const entity_gop = render_entity_indices.getOrPut(
                    abi_allocator,
                    instance.entity_index,
                ) catch return error.OutOfMemory;
                if (!entity_gop.found_existing) {
                    if (render_entity_express_ids.items.len >= std.math.maxInt(u32))
                        return error.GeometryTooLarge;
                    entity_gop.value_ptr.* = @intCast(render_entity_express_ids.items.len);
                    try appendChecked(
                        u64,
                        abi_allocator,
                        &render_entity_express_ids,
                        model.expressIdAt(instance.entity_index),
                    );
                    try appendChecked(
                        u16,
                        abi_allocator,
                        &render_entity_type_ids,
                        model.typeIdAt(instance.entity_index),
                    );
                }
                try appendChecked(u32, abi_allocator, &instance_geometry_indices, instance.geometry_index);
                try appendChecked(u32, abi_allocator, &instance_material_indices, instance.material_index);
                try appendChecked(u32, abi_allocator, &instance_entity_indices, entity_gop.value_ptr.*);
                const bounds = geometry_bounds.items[6 * @as(usize, instance.geometry_index) ..][0..6].*;
                for (0..3) |axis| {
                    const interval = render_rounding.rowBounds(.{ serialized[axis], serialized[4 + axis], serialized[8 + axis], serialized[12 + axis] }, bounds) orelse {
                        if (report) |observed| observed.fatal(.resource_limit);
                        return error.GeometryTooLarge;
                    };
                    rendered_bounds[axis] = render_rounding.minF64(rendered_bounds[axis], interval.low);
                    rendered_bounds[axis + 3] = render_rounding.maxF64(rendered_bounds[axis + 3], interval.high);
                }
                try appendChecked(u8, abi_allocator, &instance_flags, instance.flags);
                const starts_batch = index == 0 or
                    instance.geometry_index != temp_instances.items[index - 1].geometry_index or
                    instance.material_index != temp_instances.items[index - 1].material_index or
                    instance.flags != temp_instances.items[index - 1].flags;
                if (starts_batch) {
                    try appendChecked(u32, abi_allocator, &batch_geometry_indices, instance.geometry_index);
                    try appendChecked(u32, abi_allocator, &batch_material_indices, instance.material_index);
                    try appendChecked(u32, abi_allocator, &batch_instance_offsets, @intCast(index));
                    try appendChecked(u32, abi_allocator, &batch_instance_counts, 1);
                    try appendChecked(u8, abi_allocator, &batch_flags, instance.flags);
                } else {
                    batch_instance_counts.items[batch_instance_counts.items.len - 1] += 1;
                }
            }
            // The final compact columns now own every value. Release the much wider
            // f64 TempInstance array before material tables and descriptors allocate.
            temp_instances.deinit(abi_allocator);
            temp_instances = .empty;
            expansion.release();

            var material_rgba: std.ArrayListUnmanaged(f32) = .empty;
            errdefer material_rgba.deinit(abi_allocator);
            var material_name_data: std.ArrayListUnmanaged(u8) = .empty;
            errdefer material_name_data.deinit(abi_allocator);
            var material_name_offsets: std.ArrayListUnmanaged(u32) = .empty;
            errdefer material_name_offsets.deinit(abi_allocator);
            for (materials.entries()) |entry| {
                try appendChecked(u32, abi_allocator, &material_name_offsets, @intCast(material_name_data.items.len));
                inline for ([_]f32{ entry.r, entry.g, entry.b, entry.a }) |channel| {
                    try appendChecked(f32, abi_allocator, &material_rgba, channel);
                }
                for (entry.name) |byte| try appendChecked(u8, abi_allocator, &material_name_data, byte);
            }
            try appendChecked(u32, abi_allocator, &material_name_offsets, @intCast(material_name_data.items.len));

            storage.vertex_chunks = try vertex_data.intoStorage();
            storage.index_chunks = try indices.intoStorage();
            storage.geometry_vertex_chunk_indices = try ownList(u32, abi_allocator, &geometry_vertex_chunk_indices);
            storage.geometry_index_chunk_indices = try ownList(u32, abi_allocator, &geometry_index_chunk_indices);
            storage.geometry_vertex_offsets = try ownList(u32, abi_allocator, &geometry_vertex_offsets);
            storage.geometry_vertex_counts = try ownList(u32, abi_allocator, &geometry_vertex_counts);
            storage.geometry_index_offsets = try ownList(u32, abi_allocator, &geometry_index_offsets);
            storage.geometry_index_counts = try ownList(u32, abi_allocator, &geometry_index_counts);
            if (include_bounds) storage.geometry_bounds = try ownList(f32, abi_allocator, &geometry_bounds);
            storage.geometry_representation_item_ids = try ownList(u64, abi_allocator, &representation_item_ids);
            storage.instance_geometry_indices = try ownList(u32, abi_allocator, &instance_geometry_indices);
            storage.instance_material_indices = try ownList(u32, abi_allocator, &instance_material_indices);
            storage.instance_entity_indices = try ownList(u32, abi_allocator, &instance_entity_indices);
            storage.entity_express_ids = try ownList(u64, abi_allocator, &render_entity_express_ids);
            storage.entity_type_ids = try ownList(u16, abi_allocator, &render_entity_type_ids);
            storage.instance_matrices = try ownList(f32, abi_allocator, &instance_matrices);
            storage.instance_flags = try ownList(u8, abi_allocator, &instance_flags);
            storage.batch_geometry_indices = try ownList(u32, abi_allocator, &batch_geometry_indices);
            storage.batch_material_indices = try ownList(u32, abi_allocator, &batch_material_indices);
            storage.batch_instance_offsets = try ownList(u32, abi_allocator, &batch_instance_offsets);
            storage.batch_instance_counts = try ownList(u32, abi_allocator, &batch_instance_counts);
            storage.batch_flags = try ownList(u8, abi_allocator, &batch_flags);
            storage.material_rgba = try ownList(f32, abi_allocator, &material_rgba);
            storage.material_name_data = try ownList(u8, abi_allocator, &material_name_data);
            storage.material_name_offsets = try ownList(u32, abi_allocator, &material_name_offsets);

            storage.model_origin = try abi_allocator.alloc(f64, 3);
            @memcpy(storage.model_origin, &origin);
            storage.world_from_model = try abi_allocator.alloc(f64, 16);
            @memset(storage.world_from_model, 0);
            storage.world_from_model[0] = 1;
            storage.world_from_model[5] = 1;
            storage.world_from_model[10] = 1;
            storage.world_from_model[15] = 1;
            storage.world_from_model[12] = origin[0];
            storage.world_from_model[13] = origin[1];
            storage.world_from_model[14] = origin[2];
            storage.model_bounds = try abi_allocator.alloc(f32, 6);
            if (has_bounds) {
                inline for (0..3) |axis| {
                    const offset = if (frame_rebased) origin_offset[axis] else -bounds_reference[axis] * unit_scale;
                    storage.model_bounds[axis] = try renderBound(render_rounding.minF64(world_bounds[axis] - offset, rendered_bounds[axis]), false, report);
                    storage.model_bounds[axis + 3] = try renderBound(render_rounding.maxF64(world_bounds[axis + 3] - offset, rendered_bounds[axis + 3]), true, report);
                }
            } else {
                @memset(storage.model_bounds, 0);
            }

            result.render_storage = storage;
            result.render = .{
                .feature_flags = if (include_bounds) 0x01 else 0,
                .vertex_stride = if (shade) 6 else vertex_stride,
                .vertex_chunks = Span.ofSlice(Span, storage.vertex_chunks.spans),
                .index_chunks = Span.ofSlice(Span, storage.index_chunks.spans),
                .geometry_count = @intCast(storage.geometry_vertex_offsets.len),
                .instance_count = @intCast(storage.instance_geometry_indices.len),
                .batch_count = @intCast(storage.batch_geometry_indices.len),
                .material_count = @intCast(materials.entries().len),
                .entity_count = @intCast(storage.entity_express_ids.len),
                .geometry_vertex_offsets = Span.ofSlice(u32, storage.geometry_vertex_offsets),
                .geometry_vertex_counts = Span.ofSlice(u32, storage.geometry_vertex_counts),
                .geometry_index_offsets = Span.ofSlice(u32, storage.geometry_index_offsets),
                .geometry_index_counts = Span.ofSlice(u32, storage.geometry_index_counts),
                .geometry_vertex_chunk_indices = Span.ofSlice(u32, storage.geometry_vertex_chunk_indices),
                .geometry_index_chunk_indices = Span.ofSlice(u32, storage.geometry_index_chunk_indices),
                .geometry_bounds = Span.ofSlice(f32, storage.geometry_bounds),
                .geometry_representation_item_ids = Span.ofSlice(u64, storage.geometry_representation_item_ids),
                .instance_geometry_indices = Span.ofSlice(u32, storage.instance_geometry_indices),
                .instance_material_indices = Span.ofSlice(u32, storage.instance_material_indices),
                .instance_entity_indices = Span.ofSlice(u32, storage.instance_entity_indices),
                .instance_matrices = Span.ofSlice(f32, storage.instance_matrices),
                .instance_flags = Span.ofSlice(u8, storage.instance_flags),
                .batch_geometry_indices = Span.ofSlice(u32, storage.batch_geometry_indices),
                .batch_material_indices = Span.ofSlice(u32, storage.batch_material_indices),
                .batch_instance_offsets = Span.ofSlice(u32, storage.batch_instance_offsets),
                .batch_instance_counts = Span.ofSlice(u32, storage.batch_instance_counts),
                .batch_flags = Span.ofSlice(u8, storage.batch_flags),
                .material_rgba = Span.ofSlice(f32, storage.material_rgba),
                .material_name_data = Span.of(storage.material_name_data),
                .material_name_offsets = Span.ofSlice(u32, storage.material_name_offsets),
                .entity_express_ids = Span.ofSlice(u64, storage.entity_express_ids),
                .entity_type_ids = Span.ofSlice(u16, storage.entity_type_ids),
                .model_origin = Span.ofSlice(f64, storage.model_origin),
                .world_from_model = Span.ofSlice(f64, storage.world_from_model),
                .model_bounds = Span.ofSlice(f32, storage.model_bounds),
            };
            result.prepare_scratch_high_water_bytes = std.math.add(
                usize,
                product_scratch.high_water_bytes,
                product_mesh_limit.high_water_bytes,
            ) catch std.math.maxInt(usize);
            {
                preparation.map_meshes.lock();
                defer preparation.map_meshes.unlock();
                result.shared_cache_retained_bytes = preparation.map_meshes.retained_bytes;
                result.shared_cache_hits = preparation.map_meshes.hits;
                result.shared_cache_misses = preparation.map_meshes.misses;
                result.shared_cache_evictions = preparation.map_meshes.evictions;
            }
            result.render_data_bytes = renderStorageBytes(&storage);
            result.render_capacity_bytes = render_budget.retained_bytes;
            result.setProducts(geom.diagnostics.Coverage.of(&report.?.counts).since(products_before));
            return result;
        }
    };
}

test "rebased precision accepts accurately transformed sliver triangles" {
    const render = Implementation(struct {}, struct {});
    // The first triangle has a tiny altitude, but rebasing mostly moves its
    // long edge tangentially. Its edge and area changes remain far below 0.1%.
    const vertices = [_]f32{
        0.9748132824897766, -0.005460486747324467, 2.5,
        1.2319048643112183, -0.01528994645923376,  2.5,
        1.2319048643112183, -0.015278049744665623, 2.5,
        0,                  -0.15,                 0,
        5,                  -0.15,                 0,
        0,                  0.15,                  2.5,
    };
    // Indices belong to a later geometry in a shared vertex chunk.
    const indices = [_]u32{ 7, 8, 9, 10, 11, 12 };
    const precision = render.RenderPrecision{
        .minimum_altitude = render.renderMinimumAltitude(&vertices, &indices, 3, 7),
        .magnitude = .{ 5, 0.15, 2.5 },
    };
    try std.testing.expect(precision.minimum_altitude / 1024 < 5.960464477539063e-8);
    try render.checkRebasedInstance(std.testing.allocator, &vertices, &indices, 3, 7, 6, precision, mapping.Mat4.identity(), 1, .{ 0, 0, 0 }, .{ 2.5, 0, 1.25 });
    var with_normals: [36]f32 = @splat(0);
    for (0..6) |i| {
        @memcpy(with_normals[6 * i ..][0..3], vertices[3 * i ..][0..3]);
        with_normals[6 * i + 5] = 1;
    }
    try render.checkRebasedInstance(std.testing.allocator, &with_normals, &indices, 6, 7, 6, precision, mapping.Mat4.identity(), 1, .{ 0, 0, 0 }, .{ 2.5, 0, 1.25 });
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    try std.testing.expectError(error.OutOfMemory, render.checkRebasedInstance(failing.allocator(), &vertices, &indices, 3, 7, 6, precision, mapping.Mat4.identity(), 1, .{ 0, 0, 0 }, .{ 2.5, 0, 1.25 }));
}

test "shadeCreases does not revisit geometries spilled into later output chunks" {
    const a = std.testing.allocator;
    const render = Implementation(struct {}, struct {});
    var budget: render.RenderByteBudget = .{ .limit_bytes = 64 * 1024 };
    var vertices = render.ChunkedRenderList(f32).init(a, &budget);
    defer vertices.deinit();
    vertices.chunk_bytes = 96; // Fits 8 positions per input chunk.
    var indices = render.ChunkedRenderList(u32).init(a, &budget);
    defer indices.deinit();
    indices.chunk_bytes = 192;

    var v_chunks: std.ArrayListUnmanaged(u32) = .empty;
    defer v_chunks.deinit(a);
    var i_chunks: std.ArrayListUnmanaged(u32) = .empty;
    defer i_chunks.deinit(a);
    var v_offsets: std.ArrayListUnmanaged(u32) = .empty;
    defer v_offsets.deinit(a);
    var v_counts: std.ArrayListUnmanaged(u32) = .empty;
    defer v_counts.deinit(a);
    var i_offsets: std.ArrayListUnmanaged(u32) = .empty;
    defer i_offsets.deinit(a);
    var i_counts: std.ArrayListUnmanaged(u32) = .empty;
    defer i_counts.deinit(a);
    var bounds: std.ArrayListUnmanaged(f32) = .empty;
    defer bounds.deinit(a);
    var item_ids: std.ArrayListUnmanaged(u64) = .empty;
    defer item_ids.deinit(a);

    // 3 independent 4-vertex meshes with two perpendicular triangles (forces crease
    // splitting from 4 -> 6 vertices, spilling mesh 1 from chunk 0 into output chunk 1
    // while source mesh 2 already lives in source chunk 1).
    const mesh_verts = [_]f32{
        0, 0, 0,
        1, 0, 0,
        0, 1, 0,
        0, 0, 1,
    };
    const mesh_tris = [_]u32{ 0, 1, 2, 1, 0, 3 };
    for (0..3) |g| {
        const vslot = try vertices.reserve(mesh_verts.len);
        @memcpy(vslot.items, &mesh_verts);
        const voff: u32 = @intCast(vslot.offset / 3);
        const islot = try indices.reserve(mesh_tris.len);
        for (mesh_tris, 0..) |idx, k| islot.items[k] = idx + voff;
        try v_chunks.append(a, vslot.chunk_index);
        try i_chunks.append(a, islot.chunk_index);
        try v_offsets.append(a, voff);
        try v_counts.append(a, 4);
        try i_offsets.append(a, islot.offset);
        try i_counts.append(a, 6);
        try bounds.appendSlice(a, &.{ 0, 0, 0, 1, 1, 1 });
        try item_ids.append(a, 100 + g);
    }
    try std.testing.expectEqual(@as(usize, 2), vertices.chunks.items.len);

    var scratch = ReusableScratchAllocator.init(a, 1024 * 1024, 64 * 1024);
    defer scratch.deinit();
    const cols: render.GeometryColumns = .{
        .vertex_chunk_indices = &v_chunks,
        .index_chunk_indices = &i_chunks,
        .vertex_offsets = &v_offsets,
        .vertex_counts = &v_counts,
        .index_offsets = &i_offsets,
        .index_counts = &i_counts,
        .bounds = &bounds,
        .item_ids = &item_ids,
    };
    try render.shadeCreases(a, &scratch, &vertices, &indices, cols, false, 1, null);
    for (v_counts.items, 0..) |vc, g| {
        try std.testing.expectEqual(@as(u32, 6), vc);
        const chunk = vertices.chunks.items[v_chunks.items[g]];
        try std.testing.expect(@as(usize, v_offsets.items[g] + vc) * 6 <= chunk.len);
    }
}

test "shadeCreases places the same bits on one thread and on several" {
    if (!threaded) return error.SkipZigTest;
    const render = Implementation(struct {}, struct {});
    const a = std.testing.allocator;
    const Model = struct {
        budget: render.RenderByteBudget = .{ .limit_bytes = 64 * 1024 * 1024 },
        vertices: render.ChunkedRenderList(f32) = undefined,
        indices: render.ChunkedRenderList(u32) = undefined,
        columns: [6]std.ArrayListUnmanaged(u32) = @splat(.empty),

        fn shade(self: *@This(), arena: std.mem.Allocator, instancing: bool, threads: usize) !void {
            self.vertices = .init(a, &self.budget);
            self.vertices.chunk_bytes = 512 * 1024;
            self.indices = .init(a, &self.budget);
            self.indices.chunk_bytes = 1024 * 1024;
            var prng = std.Random.DefaultPrng.init(17);
            const random = prng.random();
            for (0..120) |m| {
                // Every third mesh repeats the one before it.
                if (instancing and m % 3 == 2) {
                    for (&self.columns) |*column| try column.append(arena, column.getLast());
                    continue;
                }
                const side: u32 = 20 + random.uintLessThan(u32, 30);
                const slot = try self.vertices.reserve(3 * side * side);
                const base = slot.offset / 3;
                for (0..side * side) |i| slot.items[3 * i ..][0..3].* = .{ @floatFromInt(i % side), @floatFromInt(i / side), random.float(f32) };
                const tris = try self.indices.reserve(6 * (side - 1) * (side - 1));
                for (0..(side - 1) * (side - 1)) |cell| {
                    const i: u32 = @intCast(base + cell / (side - 1) * side + cell % (side - 1));
                    tris.items[6 * cell ..][0..6].* = .{ i, i + 1, i + side, i + side, i + 1, i + side + 1 };
                }
                for (&self.columns, [_]u32{ slot.chunk_index, base, side * side, tris.chunk_index, tris.offset, @intCast(tris.items.len) }) |*column, value| try column.append(arena, value);
            }
            const first_bytes = 2 * 1024 * 1024;
            var scratch = ReusableScratchAllocator.initInTwo(a, 32 * 1024 * 1024, first_bytes);
            defer scratch.deinit();
            // Several threads must not reserve the second chunk either.
            defer std.debug.assert(scratch.high_water_bytes == first_bytes);
            try render.shadeCreases(a, &scratch, &self.vertices, &self.indices, .{
                .vertex_chunk_indices = &self.columns[0],
                .vertex_offsets = &self.columns[1],
                .vertex_counts = &self.columns[2],
                .index_chunk_indices = &self.columns[3],
                .index_offsets = &self.columns[4],
                .index_counts = &self.columns[5],
                .bounds = undefined,
                .item_ids = undefined,
            }, instancing, threads, null);
        }
    };
    for ([_]bool{ false, true }) |instancing| {
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        var one: Model = .{};
        defer one.vertices.deinit();
        defer one.indices.deinit();
        try one.shade(arena.allocator(), instancing, 1);
        var several: Model = .{};
        defer several.vertices.deinit();
        defer several.indices.deinit();
        try several.shade(arena.allocator(), instancing, 5);
        for (one.columns, several.columns) |x, y| try std.testing.expectEqualSlices(u32, x.items, y.items);
        try std.testing.expect(one.vertices.chunks.items.len > 2);
        try std.testing.expectEqualSlices(u32, one.vertices.used.items, several.vertices.used.items);
        for (one.vertices.chunks.items, several.vertices.chunks.items, one.vertices.used.items) |x, y, used|
            try std.testing.expectEqualSlices(u8, std.mem.sliceAsBytes(x[0..used]), std.mem.sliceAsBytes(y[0..used]));
        for (one.indices.chunks.items, several.indices.chunks.items, one.indices.used.items) |x, y, used|
            try std.testing.expectEqualSlices(u32, x[0..used], y[0..used]);
    }
}

test "compactGeometry deduplicates three separately uploaded identical meshes when instancing" {
    const a = std.testing.allocator;
    const render = Implementation(struct {}, struct {});
    var budget: render.RenderByteBudget = .{ .limit_bytes = 64 * 1024 };
    var vertices = render.ChunkedRenderList(f32).init(a, &budget);
    defer vertices.deinit();
    vertices.chunk_bytes = 192;
    var indices = render.ChunkedRenderList(u32).init(a, &budget);
    defer indices.deinit();
    indices.chunk_bytes = 192;

    var v_chunks: std.ArrayListUnmanaged(u32) = .empty;
    defer v_chunks.deinit(a);
    var i_chunks: std.ArrayListUnmanaged(u32) = .empty;
    defer i_chunks.deinit(a);
    var v_offsets: std.ArrayListUnmanaged(u32) = .empty;
    defer v_offsets.deinit(a);
    var v_counts: std.ArrayListUnmanaged(u32) = .empty;
    defer v_counts.deinit(a);
    var i_offsets: std.ArrayListUnmanaged(u32) = .empty;
    defer i_offsets.deinit(a);
    var i_counts: std.ArrayListUnmanaged(u32) = .empty;
    defer i_counts.deinit(a);
    var bounds: std.ArrayListUnmanaged(f32) = .empty;
    defer bounds.deinit(a);
    var item_ids: std.ArrayListUnmanaged(u64) = .empty;
    defer item_ids.deinit(a);

    const mesh_verts = [_]f32{
        0, 0, 0, 0, 0, 1,
        1, 0, 0, 0, 0, 1,
        1, 1, 0, 0, 0, 1,
        0, 1, 0, 0, 0, 1,
    };
    const mesh_tris = [_]u32{ 0, 1, 2, 0, 2, 3 };
    var instances: [3]render.TempInstance = undefined;
    for (0..3) |g| {
        const vslot = try vertices.reserve(mesh_verts.len);
        @memcpy(vslot.items, &mesh_verts);
        const voff: u32 = @intCast(vslot.offset / 6);
        const islot = try indices.reserve(mesh_tris.len);
        for (mesh_tris, 0..) |idx, k| islot.items[k] = idx + voff;
        try v_chunks.append(a, vslot.chunk_index);
        try i_chunks.append(a, islot.chunk_index);
        try v_offsets.append(a, voff);
        try v_counts.append(a, 4);
        try i_offsets.append(a, islot.offset);
        try i_counts.append(a, 6);
        try bounds.appendSlice(a, &.{ 0, 0, 0, 1, 1, 0 });
        try item_ids.append(a, 200 + g);
        instances[g] = .{
            .geometry_index = @intCast(g),
            .material_index = 0,
            .entity_index = @intCast(g),
            .matrix = mapping.Mat4.identity(),
            .flags = 0,
            .walked = .{ .outcome = .complete, .exported = true, .summary = .{} },
            .location = .{ .item_id = 200 + g, .source_id = 200 + g },
        };
    }

    const cols: render.GeometryColumns = .{
        .vertex_chunk_indices = &v_chunks,
        .index_chunk_indices = &i_chunks,
        .vertex_offsets = &v_offsets,
        .vertex_counts = &v_counts,
        .index_offsets = &i_offsets,
        .index_counts = &i_counts,
        .bounds = &bounds,
        .item_ids = &item_ids,
    };
    try render.compactGeometry(a, &instances, 6, &vertices, &indices, cols, true);
    // All 3 rows must alias the single compacted master at chunk 0, offset 0,
    // while retaining their distinct source item IDs.
    try std.testing.expectEqual(@as(usize, 1), vertices.chunks.items.len);
    for (0..3) |g| {
        try std.testing.expectEqual(@as(u32, 0), v_chunks.items[g]);
        try std.testing.expectEqual(@as(u32, 0), v_offsets.items[g]);
        try std.testing.expectEqual(@as(u32, 0), i_chunks.items[g]);
        try std.testing.expectEqual(@as(u32, 0), i_offsets.items[g]);
        try std.testing.expectEqual(@as(u64, 200 + g), item_ids.items[g]);
    }
}

test "rebased precision rejects separate vertices that round together" {
    const render = Implementation(struct {}, struct {});
    const vertices = [_]f32{
        0,   0,       0,
        1,   0,       0,
        0.5, 0.00001, 0,
        0,   0,       0.00001,
        1,   0,       0.00001,
        0.5, 0.00001, 0.00001,
        0,   0,       1,
        1,   0,       1,
        0,   1,       1,
    };
    const indices = [_]u32{ 0, 1, 2, 3, 4, 5, 6, 7, 8 };
    const precision = render.RenderPrecision{
        .minimum_altitude = render.renderMinimumAltitude(&vertices, &indices, 3, 0),
        .magnitude = .{ 1, 1, 1 },
    };
    // Each triangle retains its shape, but two distinct faces coincide.
    try std.testing.expectError(error.IncompleteGeometry, render.checkRebasedInstance(std.testing.allocator, &vertices, &indices, 3, 0, 9, precision, mapping.Mat4.identity(), 1, .{ 0, 0, 0 }, .{ 0, 0, -1000 }));
}

test "crease shading replaces a shared upload within a one-chunk output budget" {
    const render = Implementation(struct {}, struct {});
    const a = std.testing.allocator;
    // Exactly one 6-vertex chunk and six indices. A second vertex chunk
    // cannot coexist with the first.
    var budget = render.RenderByteBudget{ .limit_bytes = 144 + 24 };
    var scratch = ReusableScratchAllocator.init(a, 4096, 512);
    defer scratch.deinit();
    var vertices = render.ChunkedRenderList(f32).init(a, &budget);
    defer vertices.deinit();
    vertices.chunk_bytes = 72;
    var indices = render.ChunkedRenderList(u32).init(a, &budget);
    defer indices.deinit();
    indices.chunk_bytes = 24;
    const fields = (try vertices.reserve(12)).items;
    @memset(fields, 0);
    fields[3] = 1;
    fields[7] = 1;
    fields[11] = 1;
    @memcpy((try indices.reserve(6)).items, &[_]u32{ 0, 1, 2, 1, 0, 3 });
    var zero = [_]u32{ 0, 0 };
    var counts = [_]u32{ 4, 4 };
    var lengths = [_]u32{ 6, 6 };
    var offsets = std.ArrayList(u32).initBuffer(&zero);
    offsets.items.len = 2;
    var sizes = std.ArrayList(u32).initBuffer(&counts);
    sizes.items.len = 2;
    var ns = std.ArrayList(u32).initBuffer(&lengths);
    ns.items.len = 2;
    const columns = render.GeometryColumns{
        .vertex_chunk_indices = &offsets,
        .vertex_offsets = &offsets,
        .vertex_counts = &sizes,
        .index_chunk_indices = &offsets,
        .index_offsets = &offsets,
        .index_counts = &ns,
        .bounds = undefined,
        .item_ids = undefined,
    };
    var cancel = std.atomic.Value(u32).init(1);
    try std.testing.expectError(error.Cancelled, render.shadeCreases(a, &scratch, &vertices, &indices, columns, true, 1, &cancel));
    cancel.store(0, .monotonic);
    try render.shadeCreases(a, &scratch, &vertices, &indices, columns, true, 1, &cancel);
    try std.testing.expectEqual([_]u32{ 6, 6 }, counts);
    try std.testing.expectEqual(1, vertices.chunks.items.len);
    try std.testing.expectEqual(budget.limit_bytes, budget.high_water_bytes);
    try std.testing.expect(scratch.high_water_bytes <= scratch.limit_bytes);
}

test "face palette expansion charges occurrences and transforms before allocation" {
    const render = Implementation(struct {}, struct {});
    var budget = render.RenderByteBudget{ .limit_bytes = render.render_data_budget_bytes };
    var expansion = render.FaceRows{ .budget = &budget };
    try std.testing.expectError(error.GeometryTooLarge, expansion.reserve(10000 * 10000));
    try std.testing.expectError(error.GeometryTooLarge, expansion.reserve(std.math.maxInt(usize)));
    try std.testing.expectEqual(0, budget.retained_bytes);
    budget.limit_bytes = 6 * (@sizeOf(render.TempInstance) + 64) + 128;
    try std.testing.expect(budget.reserve(128));
    {
        defer expansion.release();
        try expansion.reserve(6);
        try std.testing.expect(!budget.reserve(1));
    }
    // The explicit release at serialization and deferred error cleanup are
    // both safe and leave the original upload charge intact.
    expansion.release();
    try std.testing.expectEqual(128, budget.retained_bytes);
}

test "interleaved mapped overrides leave one face palette run per geometry" {
    const Instance = Implementation(struct {}, struct {}).TempInstance;
    var instances: [16]Instance = undefined;
    for (&instances, 0..) |*instance, i| {
        instance.* = .{
            .geometry_index = @intCast(i / 8),
            .mapped_style = i % 2 != 0,
            .material_index = @intCast(i % 4),
            .flags = @intCast(1 - (i / 4) % 2),
            .entity_index = @intCast(i),
            .matrix = mapping.Mat4.identity(),
            .walked = undefined,
            .location = undefined,
        };
    }
    std.sort.pdq(Instance, &instances, {}, Instance.lessThan);
    for (instances, 0..) |instance, i| {
        try std.testing.expectEqual(i / 8, instance.geometry_index);
        try std.testing.expectEqual(i % 8 >= 4, instance.mapped_style);
        try std.testing.expectEqual(i % 4 / 2 * 2 + i % 8 / 4, instance.material_index);
        try std.testing.expectEqual(i % 2, instance.flags);
    }
}

test "cached MeshSummary precision checks match exact checks including collapsing offsets" {
    const render = Implementation(struct {}, struct {});
    const a = std.testing.allocator;
    // Closed 20x20x50 mm box (8 vertices, 12 outward triangles).
    const verts = [_]f32{
        -0.01, -0.01, 0.0,
        0.01,  -0.01, 0.0,
        0.01,  0.01,  0.0,
        -0.01, 0.01,  0.0,
        -0.01, -0.01, 0.05,
        0.01,  -0.01, 0.05,
        0.01,  0.01,  0.05,
        -0.01, 0.01,  0.05,
    };
    const tris = [_]u32{
        0, 2, 1, 0, 3, 2, // bottom (-z)
        4, 5, 6, 4, 6, 7, // top (+z)
        0, 1, 5, 0, 5, 4, // front (-y)
        1, 2, 6, 1, 6, 5, // right (+x)
        2, 3, 7, 2, 7, 6, // back (+y)
        3, 0, 4, 3, 4, 7, // left (-x)
    };
    const bounds = [6]f32{ -0.01, -0.01, 0.0, 0.01, 0.01, 0.05 };
    const prec = render.RenderPrecision{
        .declared = 1e-5,
        .minimum_altitude = render.renderMinimumAltitude(&verts, &tris, 3, 0),
        .magnitude = .{ 0.01, 0.01, 0.05 },
    };
    const c = @cos(@as(f64, 0.37));
    const s = @sin(@as(f64, 0.37));
    var summary: render.MeshSummary = .{};

    // Valid rotated placements at 0 m, 500 m, and 2000 m: cached fast paths agree with exact checks.
    for ([_]f64{ 0.0, 500.0, 2000.0 }) |dist| {
        const mat: mapping.Mat4 = .{ .m = .{
            c, -s, 0, dist,
            s, c,  0, 0,
            0, 0,  1, 0,
            0, 0,  0, 1,
        } };
        var serialized: [16]f32 = undefined;
        for (0..4) |col| for (0..4) |row| {
            serialized[4 * col + row] = @floatCast(@import("render_matrix.zig").component(mat, row, col, 1.0, .{ 0, 0, 0 }, .{ dist * 0.5, 0, 0 }));
        };
        var zero_loss = false;
        try std.testing.expect(render.acceptableOccurrenceFast(&summary, &verts, &tris, 3, 0, 8, bounds, .{ 0, 0, 0 }, mat, &serialized, 1.0, .{ 0, 0, 0 }, .{ dist * 0.5, 0, 0 }, true, &zero_loss));
        try std.testing.expect(zero_loss);
        try std.testing.expect(render.renderedSupportFast(&summary, &verts, &tris, 3, 0, 8, bounds, mat, &serialized, true));
        try std.testing.expect(render.preservesPositiveSupportFast(&summary, &verts, &tris, 3, 0, 8, bounds, mat, &serialized));
        try std.testing.expect(render.checkDistinctPositionsWithinFast(a, &summary, &verts, &tris, 3, 0, 8, bounds, render.serializedToRounded(&serialized), mat, 1e-8));
    }

    // Negative control 1: extreme far offset where 20 mm box collapses in f32 MUST be rejected.
    const collapse_dist: f64 = 1.0e8;
    const far_mat: mapping.Mat4 = .{ .m = .{
        c, -s, 0, collapse_dist,
        s, c,  0, 0,
        0, 0,  1, 0,
        0, 0,  0, 1,
    } };
    var far_ser: [16]f32 = undefined;
    for (0..4) |col| for (0..4) |row| {
        far_ser[4 * col + row] = @floatCast(@import("render_matrix.zig").component(far_mat, row, col, 1.0, .{ 0, 0, 0 }, .{ 0, 0, 0 }));
    };
    var far_zero_loss = false;
    try std.testing.expect(!render.acceptableOccurrenceFast(&summary, &verts, &tris, 3, 0, 8, bounds, .{ 0, 0, 0 }, far_mat, &far_ser, 1.0, .{ 0, 0, 0 }, .{ 0, 0, 0 }, true, &far_zero_loss));
    try std.testing.expect(!render.renderedSupportFast(&summary, &verts, &tris, 3, 0, 8, bounds, far_mat, &far_ser, true));
    try std.testing.expect(!render.preservesPositiveSupportFast(&summary, &verts, &tris, 3, 0, 8, bounds, far_mat, &far_ser));
    try std.testing.expectError(error.IncompleteGeometry, render.checkRebasedInstanceReportedCached(a, &summary, bounds, &verts, &tris, 3, 0, 8, prec, far_mat, 1.0, .{ 0, 0, 0 }, .{ 0, 0, 0 }, null));

    // Negative control 2: distinct vertices separated by 1e-5 m that merge at z = -1000 m MUST still be rejected.
    const close_verts = [_]f32{
        0,   0,       0,
        1,   0,       0,
        0.5, 0.00001, 0,
        0,   0,       0.00001,
        1,   0,       0.00001,
        0.5, 0.00001, 0.00001,
        0,   0,       1,
        1,   0,       1,
        0,   1,       1,
    };
    const close_tris = [_]u32{ 0, 1, 2, 3, 4, 5, 6, 7, 8 };
    const close_bounds = [6]f32{ 0, 0, 0, 1, 1, 1 };
    const close_prec = render.RenderPrecision{
        .minimum_altitude = render.renderMinimumAltitude(&close_verts, &close_tris, 3, 0),
        .magnitude = .{ 1, 1, 1 },
    };
    var close_summary: render.MeshSummary = .{};
    try std.testing.expectError(error.IncompleteGeometry, render.checkRebasedInstanceReportedCached(a, &close_summary, close_bounds, &close_verts, &close_tris, 3, 0, 9, close_prec, mapping.Mat4.identity(), 1, .{ 0, 0, 0 }, .{ 0, 0, -1000 }, null));
}

test "rotated mapped copies share one geometry with exact transforms and sound bounds" {
    const a = std.testing.allocator;
    const Model = struct {
        file: *const parser.IfcFile,
        pub fn expressIdAt(self: *const @This(), row: usize) u64 {
            return self.file.ids.items[row];
        }
        pub fn typeIdAt(self: *const @This(), row: usize) u16 {
            return self.file.type_ids.items[row];
        }
        pub fn indexOfExpressId(self: *const @This(), id: u64) u32 {
            return @intCast(self.file.rowById(id) orelse return std.math.maxInt(u32));
        }
    };
    const Span = struct {
        ptr: ?*const anyopaque = null,
        len: u64 = 0,
        pub fn ofSlice(comptime T: type, s: []const T) @This() {
            return .{ .ptr = if (s.len == 0) null else @ptrCast(s.ptr), .len = s.len };
        }
        pub fn of(s: []const u8) @This() {
            return ofSlice(u8, s);
        }
    };
    const Desc = struct {
        feature_flags: u32 = 0,
        vertex_stride: u32 = 0,
        vertex_chunks: Span = .{},
        index_chunks: Span = .{},
        geometry_count: u32 = 0,
        instance_count: u32 = 0,
        batch_count: u32 = 0,
        material_count: u32 = 0,
        entity_count: u32 = 0,
        geometry_vertex_offsets: Span = .{},
        geometry_vertex_counts: Span = .{},
        geometry_index_offsets: Span = .{},
        geometry_index_counts: Span = .{},
        geometry_vertex_chunk_indices: Span = .{},
        geometry_index_chunk_indices: Span = .{},
        geometry_bounds: Span = .{},
        geometry_representation_item_ids: Span = .{},
        instance_geometry_indices: Span = .{},
        instance_material_indices: Span = .{},
        instance_entity_indices: Span = .{},
        instance_matrices: Span = .{},
        instance_flags: Span = .{},
        batch_geometry_indices: Span = .{},
        batch_material_indices: Span = .{},
        batch_instance_offsets: Span = .{},
        batch_instance_counts: Span = .{},
        batch_flags: Span = .{},
        material_rgba: Span = .{},
        material_name_data: Span = .{},
        material_name_offsets: Span = .{},
        entity_express_ids: Span = .{},
        entity_type_ids: Span = .{},
        model_origin: Span = .{},
        world_from_model: Span = .{},
        model_bounds: Span = .{},
    };
    const render = Implementation(Span, Desc);
    const source =
        \\ISO-10303-21;
        \\HEADER;
        \\FILE_DESCRIPTION((''),'2;1');
        \\FILE_NAME('','2026-01-01T00:00:00',(''),(''),'','','');
        \\FILE_SCHEMA(('IFC4'));
        \\ENDSEC;
        \\DATA;
        \\#1=IFCPROJECT('0000000000000000000001',$,'P',$,$,$,$,(#2),#3);
        \\#2=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-5,#4,$);
        \\#3=IFCUNITASSIGNMENT((#5));
        \\#4=IFCAXIS2PLACEMENT3D(#6,$,$);
        \\#5=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);
        \\#6=IFCCARTESIANPOINT((0.,0.,0.));
        \\#7=IFCDIRECTION((0.,0.,1.));
        \\#8=IFCCARTESIANPOINTLIST3D(((0.,0.,0.),(1.,0.,0.),(1.,1.,0.),(0.,1.,0.),(0.,0.,1.),(1.,0.,1.),(1.,1.,1.),(0.,1.,1.)));
        \\#9=IFCTRIANGULATEDFACESET(#8,$,.T.,((1,3,2),(1,4,3),(5,6,7),(5,7,8),(1,2,6),(1,6,5),(2,3,7),(2,7,6),(3,4,8),(3,8,7),(4,1,5),(4,5,8)),$);
        \\#10=IFCSHAPEREPRESENTATION(#2,'Body','Tessellation',(#9));
        \\#11=IFCREPRESENTATIONMAP(#4,#10);
        \\#20=IFCDIRECTION((0.8,0.6,0.));
        \\#21=IFCDIRECTION((-0.6,0.8,0.));
        \\#22=IFCCARTESIANPOINT((0.,0.,0.));
        \\#23=IFCCARTESIANPOINT((0.,0.,400.));
        \\#24=IFCCARTESIANTRANSFORMATIONOPERATOR3D(#20,#21,#22,1.,#7);
        \\#25=IFCCARTESIANTRANSFORMATIONOPERATOR3D(#20,#21,#23,1.,#7);
        \\#26=IFCMAPPEDITEM(#11,#24);
        \\#27=IFCMAPPEDITEM(#11,#25);
        \\#28=IFCSHAPEREPRESENTATION(#2,'Body','MappedRepresentation',(#26,#27));
        \\#29=IFCPRODUCTDEFINITIONSHAPE($,$,(#28));
        \\#30=IFCLOCALPLACEMENT($,#4);
        \\#31=IFCMEMBER('0000000000000000000031',$,'M',$,$,#30,#29,$,$);
        \\ENDSEC;
        \\END-ISO-10303-21;
    ;
    var file = try @import("../parser/parser.zig").parseBytes(a, source, "mapped-rot.ifc");
    defer file.deinit();
    const model = Model{ .file = &file };
    const flags = prepare_flag_include_bounds | prepare_flag_include_normals | prepare_flag_coordinate_to_origin | prepare_flag_scope_building;
    var report = geom.diagnostics.Report{ .mode = .best_effort };
    var res = try render.buildSelectedReportedQuality(a, &file, model, flags, null, null, &report, null, .{});
    defer res.render_storage.deinit(a);
    try std.testing.expectEqual(@as(u32, 1), res.render.geometry_count);
    try std.testing.expectEqual(@as(u32, 2), res.render.instance_count);
    try std.testing.expectEqual(@as(usize, 0), report.observed_count);
    // Check rotation entries (col-major: [0]=0.8, [1]=0.6, [4]=-0.6, [5]=0.8) and z separation = 400 m.
    const m0 = res.render_storage.instance_matrices[0..16];
    const m1 = res.render_storage.instance_matrices[16..32];
    try std.testing.expectApproxEqAbs(@as(f32, 0.8), m0[0], 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 0.6), m0[1], 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, -0.6), m0[4], 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 0.8), m0[5], 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 400.0), @abs(m1[14] - m0[14]), 1e-3);
}

test "volumePreserved rejects mathematically flat tetrahedron with f64 residual" {
    const a = std.testing.allocator;
    const render = Implementation(struct {}, struct {});
    // Flat closed tetrahedron on z = x + y (exact volume = 0, local f64 residual ~1.39e-17).
    const denom: f32 = 4194304.0;
    const verts = [_]f32{
        0.0,                0.0,                0.0,
        364413.0 / denom,   -2496010.0 / denom, -2131597.0 / denom,
        -3314609.0 / denom, -729891.0 / denom,  -4044500.0 / denom,
        3341992.0 / denom,  -4108703.0 / denom, -766711.0 / denom,
    };
    const tris = [_]u32{ 0, 2, 1, 0, 1, 3, 0, 3, 2, 3, 1, 2 };
    var bounds = [6]f32{ std.math.inf(f32), std.math.inf(f32), std.math.inf(f32), -std.math.inf(f32), -std.math.inf(f32), -std.math.inf(f32) };
    for (0..4) |v| for (0..3) |axis| {
        bounds[axis] = @min(bounds[axis], verts[3 * v + axis]);
        bounds[axis + 3] = @max(bounds[axis + 3], verts[3 * v + axis]);
    };
    // Rotation (x, y, z) -> (x, -z, y) makes transformed volume exact 0.
    const rot: mapping.Mat4 = .{ .m = .{
        1, 0, 0,  0,
        0, 0, -1, 0,
        0, 1, 0,  0,
        0, 0, 0,  1,
    } };
    const ser = [_]f32{
        1, 0,  0, 0,
        0, 0,  1, 0,
        0, -1, 0, 0,
        0, 0,  0, 1,
    };
    var summary: render.MeshSummary = .{};
    var zero_loss = false;
    try std.testing.expect(!render.renderedSupportFast(&summary, &verts, &tris, 3, 0, 4, bounds, rot, &ser, true));
    try std.testing.expect(!render.acceptableOccurrenceFast(&summary, &verts, &tris, 3, 0, 4, bounds, .{ 0, 0, 0 }, rot, &ser, 1.0, .{ 0, 0, 0 }, .{ 0, 0, 0 }, true, &zero_loss));
    try std.testing.expect(!try @import("render_matrix.zig").renderedSupport(&verts, &tris, 3, 0, 4, &ser, true));

    // End-to-end IFC check under both full cache (1 MiB) and evicted cache (1 byte):
    // must emit 0 instances and record diagnostics in both modes.
    const Model = struct {
        file: *const parser.IfcFile,
        pub fn expressIdAt(self: *const @This(), row: usize) u64 {
            return self.file.ids.items[row];
        }
        pub fn typeIdAt(self: *const @This(), row: usize) u16 {
            return self.file.type_ids.items[row];
        }
        pub fn indexOfExpressId(self: *const @This(), id: u64) u32 {
            return @intCast(self.file.rowById(id) orelse return std.math.maxInt(u32));
        }
    };
    const Span = struct {
        ptr: ?*const anyopaque = null,
        len: u64 = 0,
        pub fn ofSlice(comptime T: type, s: []const T) @This() {
            return .{ .ptr = if (s.len == 0) null else @ptrCast(s.ptr), .len = s.len };
        }
        pub fn of(s: []const u8) @This() {
            return ofSlice(u8, s);
        }
    };
    const Desc = struct {
        feature_flags: u32 = 0,
        vertex_stride: u32 = 0,
        vertex_chunks: Span = .{},
        index_chunks: Span = .{},
        geometry_count: u32 = 0,
        instance_count: u32 = 0,
        batch_count: u32 = 0,
        material_count: u32 = 0,
        entity_count: u32 = 0,
        geometry_vertex_offsets: Span = .{},
        geometry_vertex_counts: Span = .{},
        geometry_index_offsets: Span = .{},
        geometry_index_counts: Span = .{},
        geometry_vertex_chunk_indices: Span = .{},
        geometry_index_chunk_indices: Span = .{},
        geometry_bounds: Span = .{},
        geometry_representation_item_ids: Span = .{},
        instance_geometry_indices: Span = .{},
        instance_material_indices: Span = .{},
        instance_entity_indices: Span = .{},
        instance_matrices: Span = .{},
        instance_flags: Span = .{},
        batch_geometry_indices: Span = .{},
        batch_material_indices: Span = .{},
        batch_instance_offsets: Span = .{},
        batch_instance_counts: Span = .{},
        batch_flags: Span = .{},
        material_rgba: Span = .{},
        material_name_data: Span = .{},
        material_name_offsets: Span = .{},
        entity_express_ids: Span = .{},
        entity_type_ids: Span = .{},
        model_origin: Span = .{},
        world_from_model: Span = .{},
        model_bounds: Span = .{},
    };
    const full_render = Implementation(Span, Desc);
    const source = try std.fmt.allocPrint(a,
        \\ISO-10303-21;
        \\HEADER;
        \\FILE_DESCRIPTION((''),'2;1');
        \\FILE_NAME('','2026-01-01T00:00:00',(''),(''),'','','');
        \\FILE_SCHEMA(('IFC4'));
        \\ENDSEC;
        \\DATA;
        \\#1=IFCPROJECT('0000000000000000000001',$,'P',$,$,$,$,(#2),#3);
        \\#2=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-5,#4,$);
        \\#3=IFCUNITASSIGNMENT((#5));
        \\#4=IFCAXIS2PLACEMENT3D(#6,$,$);
        \\#5=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);
        \\#6=IFCCARTESIANPOINT((0.,0.,0.));
        \\#7=IFCDIRECTION((1.,0.,0.));
        \\#8=IFCDIRECTION((0.,0.,1.));
        \\#9=IFCDIRECTION((0.,-1.,0.));
        \\#10=IFCCARTESIANPOINTLIST3D(((0.,0.,0.),({d:.17},{d:.17},{d:.17}),({d:.17},{d:.17},{d:.17}),({d:.17},{d:.17},{d:.17})));
        \\#11=IFCTRIANGULATEDFACESET(#10,$,.T.,((1,3,2),(1,2,4),(1,4,3),(4,2,3)),$);
        \\#12=IFCSHAPEREPRESENTATION(#2,'Body','Tessellation',(#11));
        \\#13=IFCREPRESENTATIONMAP(#4,#12);
        \\#14=IFCCARTESIANTRANSFORMATIONOPERATOR3D(#7,#8,#6,1.,#9);
        \\#15=IFCMAPPEDITEM(#13,#14);
        \\#16=IFCCARTESIANPOINT((5.,0.,0.));
        \\#17=IFCCARTESIANTRANSFORMATIONOPERATOR3D(#7,#8,#16,1.,#9);
        \\#18=IFCMAPPEDITEM(#13,#17);
        \\#19=IFCSHAPEREPRESENTATION(#2,'Body','MappedRepresentation',(#15,#18));
        \\#20=IFCPRODUCTDEFINITIONSHAPE($,$,(#19));
        \\#21=IFCLOCALPLACEMENT($,#4);
        \\#22=IFCMEMBER('0000000000000000000022',$,'Flat',$,$,#21,#20,$,$);
        \\ENDSEC;
        \\END-ISO-10303-21;
    , .{
        @as(f64, verts[3]), @as(f64, verts[4]),  @as(f64, verts[5]),
        @as(f64, verts[6]), @as(f64, verts[7]),  @as(f64, verts[8]),
        @as(f64, verts[9]), @as(f64, verts[10]), @as(f64, verts[11]),
    });
    defer a.free(source);
    var file = try @import("../parser/parser.zig").parseBytes(a, source, "flat-tet.ifc");
    defer file.deinit();
    const model = Model{ .file = &file };
    const flags = prepare_flag_include_bounds | prepare_flag_include_normals | prepare_flag_coordinate_to_origin | prepare_flag_scope_building;
    for ([_]usize{ 1, 1024 * 1024 }) |budget| {
        var prep = try geom.PreparationContext.initWithQuality(a, &file, budget, null);
        defer prep.deinit();
        var scratch = full_render.initScratch(a);
        defer scratch.deinit();
        var colors = try color_mod.ColorIndex.build(&file, a);
        defer colors.deinit(a);
        var report = geom.diagnostics.Report{ .mode = .best_effort };
        var res = try full_render.buildWithContext(a, &file, model, flags, null, &report, .{
            .preparation = &prep,
            .product_scratch = &scratch,
            .colors = &colors,
            .selection = null,
        }, null);
        defer res.render_storage.deinit(a);
        try std.testing.expectEqual(@as(u32, 0), res.render.instance_count);
        try std.testing.expectEqual(@as(usize, 1), report.observed_count);
    }
}

test "checkRebasedInstanceSummaryFast rejects thin-Z tetrahedron flattened in f32" {
    const a = std.testing.allocator;
    const render = Implementation(struct {}, struct {});
    const verts = [_]f32{
        0.0,  0.0,   0.0,
        0.04, 0.0,   0.0,
        0.02, 0.011, 0.0,
        0.06, 0.011, 0.0000075,
    };
    const tris = [_]u32{ 0, 2, 1, 0, 1, 3, 1, 2, 3, 2, 0, 3 };
    const bounds = [6]f32{ 0.0, 0.0, 0.0, 0.06, 0.011, 0.0000075 };
    const prec = render.RenderPrecision{
        .declared = 0.000013,
        .minimum_altitude = render.renderMinimumAltitude(&verts, &tris, 3, 0),
        .magnitude = .{ 0.06, 0.011, 0.0000075 },
    };
    var summary: render.MeshSummary = .{};
    for ([_]f64{ 1.0, 1.01 }) |sx| {
        const mat: mapping.Mat4 = .{ .m = .{
            sx, 0, 0, 0,
            0,  1, 0, 0,
            0,  0, 1, 128.0000075,
            0,  0, 0, 1,
        } };
        var rounded: [12]f32 = undefined;
        for (0..3) |row| for (0..4) |col| {
            rounded[4 * row + col] = @floatCast(mat.m[4 * row + col]);
        };
        const ideal_t = [3]f64{ 0.0, 0.0, 128.0000075 };
        try std.testing.expect(!render.checkRebasedInstanceSummaryFast(a, &summary, bounds, &verts, &tris, 3, 0, 4, prec, mat, rounded, ideal_t));
        try std.testing.expectError(error.IncompleteGeometry, render.checkRebasedInstance(a, &verts, &tris, 3, 0, 4, prec, mat, 1.0, .{ 0, 0, 0 }, .{ 0, 0, 0 }));
        try std.testing.expectError(error.IncompleteGeometry, render.checkRebasedInstanceReportedCached(a, &summary, bounds, &verts, &tris, 3, 0, 4, prec, mat, 1.0, .{ 0, 0, 0 }, .{ 0, 0, 0 }, null));
    }
}

test "preservesPositiveSupportFast declines mesh containing locally collinear zero-normal triangle" {
    const render = Implementation(struct {}, struct {});
    const verts = [_]f32{
        0, 0, 0,
        3, 1, 0,
        9, 3, 0,
        0, 1, 0,
    };
    const tris = [_]u32{ 0, 1, 2, 0, 1, 3 };
    const bounds = [6]f32{ 0, 0, 0, 9, 3, 0 };
    const rot: mapping.Mat4 = .{ .m = .{
        0.8, -0.6, 0, 0,
        0.6, 0.8,  0, 0,
        0,   0,    1, 0,
        0,   0,    0, 1,
    } };
    const ser = [_]f32{
        0.8,  0.6, 0, 0,
        -0.6, 0.8, 0, 0,
        0,    0,   1, 0,
        0,    0,   0, 1,
    };
    var summary: render.MeshSummary = .{};
    var zero_loss = false;
    try std.testing.expect(!render.preservesPositiveSupportFast(&summary, &verts, &tris, 3, 0, 4, bounds, rot, &ser));
    try std.testing.expect(!render.acceptableOccurrenceFast(&summary, &verts, &tris, 3, 0, 4, bounds, .{ 0, 0, 0 }, rot, &ser, 1.0, .{ 0, 0, 0 }, .{ 0, 0, 0 }, false, &zero_loss));
    try std.testing.expect(!try @import("render_matrix.zig").preservesPositiveSupport(&verts, 3, &verts, 3, 4, &tris, 0, rot, &ser));
}

test "ensureDistinctGap OOM fallback cleanly disables gap certificate with zero leaks" {
    const render = Implementation(struct {}, struct {});
    const verts = [_]f32{
        0, 0, 0,
        1, 0, 0,
        0, 1, 0,
    };
    const tris = [_]u32{ 0, 1, 2 };
    const bounds = [6]f32{ 0, 0, 0, 1, 1, 0 };
    const rounded = [_]f32{ 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0 };
    for ([_]usize{ 0, 1 }) |fail_index| {
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = fail_index });
        var summary: render.MeshSummary = .{};
        try std.testing.expect(!render.checkDistinctPositionsWithinFast(failing.allocator(), &summary, &verts, &tris, 3, 0, 3, bounds, rounded, mapping.Mat4.identity(), 1e-6));
        try std.testing.expect(summary.gap_ready);
        try std.testing.expectEqual(@as(f64, 0), summary.min_distinct_gap);
    }
}

test "rotated 91-vertex asymmetric grid produces identical model origin across cache budgets" {
    const a = std.testing.allocator;
    const Model = struct {
        file: *const parser.IfcFile,
        pub fn expressIdAt(self: *const @This(), row: usize) u64 {
            return self.file.ids.items[row];
        }
        pub fn typeIdAt(self: *const @This(), row: usize) u16 {
            return self.file.type_ids.items[row];
        }
        pub fn indexOfExpressId(self: *const @This(), id: u64) u32 {
            return @intCast(self.file.rowById(id) orelse return std.math.maxInt(u32));
        }
    };
    const Span = struct {
        ptr: ?*const anyopaque = null,
        len: u64 = 0,
        pub fn ofSlice(comptime T: type, s: []const T) @This() {
            return .{ .ptr = if (s.len == 0) null else @ptrCast(s.ptr), .len = s.len };
        }
        pub fn of(s: []const u8) @This() {
            return ofSlice(u8, s);
        }
    };
    const Desc = struct {
        feature_flags: u32 = 0,
        vertex_stride: u32 = 0,
        vertex_chunks: Span = .{},
        index_chunks: Span = .{},
        geometry_count: u32 = 0,
        instance_count: u32 = 0,
        batch_count: u32 = 0,
        material_count: u32 = 0,
        entity_count: u32 = 0,
        geometry_vertex_offsets: Span = .{},
        geometry_vertex_counts: Span = .{},
        geometry_index_offsets: Span = .{},
        geometry_index_counts: Span = .{},
        geometry_vertex_chunk_indices: Span = .{},
        geometry_index_chunk_indices: Span = .{},
        geometry_bounds: Span = .{},
        geometry_representation_item_ids: Span = .{},
        instance_geometry_indices: Span = .{},
        instance_material_indices: Span = .{},
        instance_entity_indices: Span = .{},
        instance_matrices: Span = .{},
        instance_flags: Span = .{},
        batch_geometry_indices: Span = .{},
        batch_material_indices: Span = .{},
        batch_instance_offsets: Span = .{},
        batch_instance_counts: Span = .{},
        batch_flags: Span = .{},
        material_rgba: Span = .{},
        material_name_data: Span = .{},
        material_name_offsets: Span = .{},
        entity_express_ids: Span = .{},
        entity_type_ids: Span = .{},
        model_origin: Span = .{},
        world_from_model: Span = .{},
        model_bounds: Span = .{},
    };
    const render = Implementation(Span, Desc);
    // Asymmetric 91-vertex (13 x 7) right-triangular mesh: vertices (x, y, 0) for x=0..12, y=0..6
    // with y <= x/2, creating an asymmetric triangle in XY whose tight rotated Y bounds differ
    // sharply from its transformed OBB bounds (nv = 91 > 64).
    var buf: std.ArrayListUnmanaged(u8) = .empty;
    defer buf.deinit(a);
    try buf.appendSlice(a,
        \\ISO-10303-21;
        \\HEADER;
        \\FILE_DESCRIPTION((''),'2;1');
        \\FILE_NAME('','2026-01-01T00:00:00',(''),(''),'','','');
        \\FILE_SCHEMA(('IFC4'));
        \\ENDSEC;
        \\DATA;
        \\#1=IFCPROJECT('0000000000000000000001',$,'P',$,$,$,$,(#2),#3);
        \\#2=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-5,#4,$);
        \\#3=IFCUNITASSIGNMENT((#5));
        \\#4=IFCAXIS2PLACEMENT3D(#6,$,$);
        \\#5=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);
        \\#6=IFCCARTESIANPOINT((0.,0.,0.));
        \\#7=IFCDIRECTION((0.,0.,1.));
        \\#8=IFCCARTESIANPOINTLIST3D((
    );
    var pt_count: usize = 0;
    for (0..13) |ix| {
        for (0..7) |iy| {
            if (pt_count != 0) try buf.append(a, ',');
            // Shear y upward only near x=0 so the point cloud lies along the diagonal (0,12)-(12,0),
            // giving tight rotated bounds completely distinct from the OBB.
            const fx: f64 = @floatFromInt(ix);
            const fy: f64 = @as(f64, @floatFromInt(iy)) * (12.0 - fx) / 6.0;
            try buf.print(a, "({d:.6},{d:.6},0.)", .{ fx, fy });
            pt_count += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 91), pt_count);
    try buf.appendSlice(a, "));\n#9=IFCTRIANGULATEDFACESET(#8,$,.F.,(");
    var tri_count: usize = 0;
    for (0..12) |ix| {
        for (0..6) |iy| {
            const p00 = ix * 7 + iy + 1;
            const p10 = (ix + 1) * 7 + iy + 1;
            const p01 = ix * 7 + (iy + 1) + 1;
            const p11 = (ix + 1) * 7 + (iy + 1) + 1;
            if (tri_count != 0) try buf.append(a, ',');
            try buf.print(a, "({d},{d},{d}),({d},{d},{d})", .{ p00, p10, p11, p00, p11, p01 });
            tri_count += 2;
        }
    }
    try buf.appendSlice(a,
        \\),$);
        \\#10=IFCSHAPEREPRESENTATION(#2,'Body','Tessellation',(#9));
        \\#11=IFCREPRESENTATIONMAP(#4,#10);
        \\#20=IFCDIRECTION((0.8,0.6,0.));
        \\#21=IFCDIRECTION((-0.6,0.8,0.));
        \\#24=IFCCARTESIANTRANSFORMATIONOPERATOR3D(#20,#21,#6,1.,#7);
        \\#26=IFCMAPPEDITEM(#11,#24);
        \\#28=IFCSHAPEREPRESENTATION(#2,'Body','MappedRepresentation',(#26));
        \\#29=IFCPRODUCTDEFINITIONSHAPE($,$,(#28));
        \\#30=IFCLOCALPLACEMENT($,#4);
        \\#31=IFCMEMBER('0000000000000000000031',$,'A',$,$,#30,#29,$,$);
        \\#32=IFCMEMBER('0000000000000000000032',$,'B',$,$,#30,#29,$,$);
        \\#33=IFCMEMBER('0000000000000000000033',$,'C',$,$,#30,#29,$,$);
        \\ENDSEC;
        \\END-ISO-10303-21;
    );

    var file = try @import("../parser/parser.zig").parseBytes(a, buf.items, "asym-91.ifc");
    defer file.deinit();
    const model = Model{ .file = &file };
    const flags = prepare_flag_include_bounds | prepare_flag_include_normals | prepare_flag_coordinate_to_origin | prepare_flag_scope_building;

    const Case = struct { budget: usize, workers: u32 };
    var origins: [3][3]f64 = undefined;
    var bounds_out: [3][6]f32 = undefined;
    for ([_]Case{
        .{ .budget = 1, .workers = 1 },
        .{ .budget = 1024 * 1024, .workers = 1 },
        .{ .budget = 1024 * 1024, .workers = 2 },
    }, 0..) |cfg, ci| {
        var prep = try geom.PreparationContext.initWithQuality(a, &file, cfg.budget, null);
        defer prep.deinit();
        var scratch = render.initScratch(a);
        defer scratch.deinit();
        var colors = try color_mod.ColorIndex.build(&file, a);
        defer colors.deinit(a);
        var report = geom.diagnostics.Report{ .mode = .best_effort };
        var res = try render.buildWithContext(a, &file, model, flags, null, &report, .{
            .preparation = &prep,
            .product_scratch = &scratch,
            .colors = &colors,
            .selection = null,
            .execution = .{ .workers = cfg.workers },
        }, null);
        defer res.render_storage.deinit(a);
        try std.testing.expectEqual(@as(u32, 3), res.render.instance_count);
        @memcpy(&origins[ci], res.render_storage.model_origin[0..3]);
        @memcpy(&bounds_out[ci], res.render_storage.model_bounds[0..6]);
    }
    // Tight rotated vertex bounds: corners (0,0)->(0,0), (12,0)->(9.6,7.2), (0,12)->(-7.2,9.6),
    // so rotated Y is in [0, 9.6], exact midpoint Y = 4.8 (NOT OBB midpoint 8.4!).
    try std.testing.expectApproxEqAbs(@as(f64, 4.8), origins[0][1], 1e-6);
    try std.testing.expectEqualSlices(f64, &origins[0], &origins[1]);
    try std.testing.expectEqualSlices(f64, &origins[0], &origins[2]);
    try std.testing.expectEqualSlices(f32, &bounds_out[0], &bounds_out[1]);
    try std.testing.expectEqualSlices(f32, &bounds_out[0], &bounds_out[2]);
}

test "rounded interior XY support produces cache-independent model origin" {
    const a = std.testing.allocator;
    const Model = struct {
        file: *const parser.IfcFile,
        pub fn expressIdAt(self: *const @This(), row: usize) u64 {
            return self.file.ids.items[row];
        }
        pub fn typeIdAt(self: *const @This(), row: usize) u16 {
            return self.file.type_ids.items[row];
        }
        pub fn indexOfExpressId(self: *const @This(), id: u64) u32 {
            return @intCast(self.file.rowById(id) orelse return std.math.maxInt(u32));
        }
    };
    const Span = struct {
        ptr: ?*const anyopaque = null,
        len: u64 = 0,
        pub fn ofSlice(comptime T: type, s: []const T) @This() {
            return .{ .ptr = if (s.len == 0) null else @ptrCast(s.ptr), .len = s.len };
        }
        pub fn of(s: []const u8) @This() {
            return ofSlice(u8, s);
        }
    };
    const Desc = struct {
        feature_flags: u32 = 0,
        vertex_stride: u32 = 0,
        vertex_chunks: Span = .{},
        index_chunks: Span = .{},
        geometry_count: u32 = 0,
        instance_count: u32 = 0,
        batch_count: u32 = 0,
        material_count: u32 = 0,
        entity_count: u32 = 0,
        geometry_vertex_offsets: Span = .{},
        geometry_vertex_counts: Span = .{},
        geometry_index_offsets: Span = .{},
        geometry_index_counts: Span = .{},
        geometry_vertex_chunk_indices: Span = .{},
        geometry_index_chunk_indices: Span = .{},
        geometry_bounds: Span = .{},
        geometry_representation_item_ids: Span = .{},
        instance_geometry_indices: Span = .{},
        instance_material_indices: Span = .{},
        instance_entity_indices: Span = .{},
        instance_matrices: Span = .{},
        instance_flags: Span = .{},
        batch_geometry_indices: Span = .{},
        batch_material_indices: Span = .{},
        batch_instance_offsets: Span = .{},
        batch_instance_counts: Span = .{},
        batch_flags: Span = .{},
        material_rgba: Span = .{},
        material_name_data: Span = .{},
        material_name_offsets: Span = .{},
        entity_express_ids: Span = .{},
        entity_type_ids: Span = .{},
        model_origin: Span = .{},
        world_from_model: Span = .{},
        model_bounds: Span = .{},
    };
    const render = Implementation(Span, Desc);
    // The second vertex lies just inside edge 1-3. Its rounded X projection exceeds both endpoints by one ULP.
    var buf: std.ArrayListUnmanaged(u8) = .empty;
    defer buf.deinit(a);
    try buf.appendSlice(a,
        \\ISO-10303-21;
        \\HEADER;
        \\FILE_DESCRIPTION((''),'2;1');
        \\FILE_NAME('','2026-01-01T00:00:00',(''),(''),'','','');
        \\FILE_SCHEMA(('IFC4'));
        \\ENDSEC;
        \\DATA;
        \\#1=IFCPROJECT('0000000000000000000001',$,'P',$,$,$,$,(#2),#3);
        \\#2=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-5,#4,$);
        \\#3=IFCUNITASSIGNMENT((#5));
        \\#4=IFCAXIS2PLACEMENT3D(#6,$,$);
        \\#5=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);
        \\#6=IFCCARTESIANPOINT((0.,0.,0.));
        \\#7=IFCDIRECTION((0.,0.,1.));
        \\#8=IFCCARTESIANPOINTLIST3D((
    );
    try buf.appendSlice(a, "(1.,-4.E-17,0.),(1.000686168670654296875,0.0024015903472900390625,0.),(1.25,0.875,0.),(1.,1.,0.)");
    for (0..32) |i| try buf.print(a, ",({d:.16},{d:.16},0.)", .{ 1 + @as(f64, @floatFromInt(i + 1)) / 132, 1 - @as(f64, @floatFromInt(i + 1)) / 264 });
    try buf.appendSlice(a, "));\n#9=IFCTRIANGULATEDFACESET(#8,$,.F.,((1,2,4)");
    for (0..33) |i| try buf.print(a, ",({d},2,{d})", .{ i + 4, if (i == 32) @as(usize, 3) else i + 5 });
    try buf.appendSlice(a,
        \\),$);
        \\#10=IFCSHAPEREPRESENTATION(#2,'Body','Tessellation',(#9));
        \\#11=IFCREPRESENTATIONMAP(#4,#10);
        \\#20=IFCDIRECTION((7.,2.,0.));
        \\#21=IFCDIRECTION((-2.,7.,0.));
        \\#24=IFCCARTESIANTRANSFORMATIONOPERATOR3D(#20,#21,#6,1.,#7);
        \\#26=IFCMAPPEDITEM(#11,#24);
        \\#28=IFCSHAPEREPRESENTATION(#2,'Body','MappedRepresentation',(#26));
        \\#29=IFCPRODUCTDEFINITIONSHAPE($,$,(#28));
        \\#30=IFCLOCALPLACEMENT($,#4);
        \\#31=IFCMEMBER('0000000000000000000031',$,'A',$,$,#30,#29,$,$);
        \\#32=IFCMEMBER('0000000000000000000032',$,'B',$,$,#30,#29,$,$);
        \\#33=IFCMEMBER('0000000000000000000033',$,'C',$,$,#30,#29,$,$);
        \\ENDSEC;
        \\END-ISO-10303-21;
    );

    var file = try @import("../parser/parser.zig").parseBytes(a, buf.items, "near-edge-36.ifc");
    defer file.deinit();
    const model = Model{ .file = &file };
    const flags = prepare_flag_include_bounds | prepare_flag_include_normals | prepare_flag_coordinate_to_origin | prepare_flag_scope_building;

    const Case = struct { budget: usize, workers: u32 };
    var origins: [3][3]f64 = undefined;
    var bounds_out: [3][6]f32 = undefined;
    for ([_]Case{
        .{ .budget = 1, .workers = 1 },
        .{ .budget = 1024 * 1024, .workers = 1 },
        .{ .budget = 1024 * 1024, .workers = 2 },
    }, 0..) |cfg, ci| {
        var prep = try geom.PreparationContext.initWithQuality(a, &file, cfg.budget, null);
        defer prep.deinit();
        var scratch = render.initScratch(a);
        defer scratch.deinit();
        var colors = try color_mod.ColorIndex.build(&file, a);
        defer colors.deinit(a);
        var report = geom.diagnostics.Report{ .mode = .best_effort };
        var res = try render.buildWithContext(a, &file, model, flags, null, &report, .{
            .preparation = &prep,
            .product_scratch = &scratch,
            .colors = &colors,
            .selection = null,
            .execution = .{ .workers = cfg.workers },
        }, null);
        defer res.render_storage.deinit(a);
        try std.testing.expectEqual(@as(u32, 3), res.render.instance_count);
        @memcpy(&origins[ci], res.render_storage.model_origin[0..3]);
        @memcpy(&bounds_out[ci], res.render_storage.model_bounds[0..6]);
    }

    try std.testing.expectEqualSlices(u8, std.mem.asBytes(&origins[0]), std.mem.asBytes(&origins[1]));
    try std.testing.expectEqualSlices(u8, std.mem.asBytes(&origins[0]), std.mem.asBytes(&origins[2]));
    try std.testing.expectEqualSlices(u8, std.mem.asBytes(&bounds_out[0]), std.mem.asBytes(&bounds_out[1]));
    try std.testing.expectEqualSlices(u8, std.mem.asBytes(&bounds_out[0]), std.mem.asBytes(&bounds_out[2]));
}
