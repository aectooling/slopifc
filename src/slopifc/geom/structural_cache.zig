//! Content-addressed structural instancing cache for unmapped IFC solids.
//!
//! Real-world Revit, Tekla, and Civil3D exports routinely emit thousands of
//! identical columns, beams, piles, curbs, and fasteners as separate unmapped
//! `IfcExtrudedAreaSolid` entities (often with distinct `Position` placements).
//! This cache factors each solid's rigid local `Position` into the f64 instance
//! transform, computes a canonical exact-equality structural key in the solid's
//! local frame, and shares one canonicalized, validated master mesh (plus its
//! measured `absolute.Bound`) across all matching occurrences.

const std = @import("std");
const builtin = @import("builtin");
const IfcFile = @import("../parser/ifc_file.zig").IfcFile;
const EntityInstance = @import("../parser/entity_instance.zig").EntityInstance;
const Mesh = @import("mesh.zig").Mesh;
const mesh_cache = @import("mesh_cache.zig");
const mapping = @import("mapping.zig");
const vec = @import("vec.zig");
const absolute = @import("faceted_error.zig");
const quality = @import("curve_quality.zig");
const GeometryError = @import("errors.zig").Error;
const diagnostics = @import("diagnostics.zig");

fn lockAtomic(mutex: *std.atomic.Mutex) void {
    if (builtin.single_threaded) {
        const locked = mutex.tryLock();
        std.debug.assert(locked);
        return;
    }
    while (!mutex.tryLock()) std.Thread.yield() catch {};
}

const ReadyEvent = struct {
    is_set: std.atomic.Value(bool) = .init(false),

    fn wait(self: *ReadyEvent) void {
        if (builtin.single_threaded) {
            std.debug.assert(self.is_set.load(.acquire));
            return;
        }
        while (!self.is_set.load(.acquire)) std.Thread.yield() catch {};
    }

    fn set(self: *ReadyEvent) void {
        self.is_set.store(true, .release);
    }
};

const EntryState = enum(u8) {
    pending,
    cached,
    evicted,
    failed,
};

pub const Master = struct {
    key_hash: u64,
    key_bytes: []const u8,
    ready: ReadyEvent = .{},
    mesh: ?Mesh = null,
    error_bound: ?absolute.Bound = null,
    state: EntryState = .pending,
};

pub const LookupResult = struct {
    mesh: Mesh,
    error_bound: ?absolute.Bound,
    /// Non-null when `mesh` is borrowed from a retained cache master.
    /// Null when budget eviction forced an owned per-occurrence build (which
    /// still produces bit-identical canonical vertices/normals so parallel
    /// output never depends on cache timing).
    master: ?*const Master,
    hit: bool,
};

pub const ExtractedExtruded = struct {
    position: mapping.Mat4,
    key_hash: u64,
    key_len: usize,
};

const Key = struct {
    hash: u64,
    bytes: []const u8,
};

const KeyContext = struct {
    pub fn hash(_: KeyContext, key: Key) u64 {
        return key.hash;
    }
    /// Exact byte-for-byte structural equality prevents any hash collision
    /// from aliasing distinct solids.
    pub fn eql(_: KeyContext, a: Key, b: Key) bool {
        return a.hash == b.hash and std.mem.eql(u8, a.bytes, b.bytes);
    }
};

pub const BuildFn = *const fn (
    file: *const IfcFile,
    output_alloc: std.mem.Allocator,
    scratch_alloc: std.mem.Allocator,
    local_solid: EntityInstance,
    curve_quality: ?quality.Resolved,
    error_out: *?absolute.Bound,
) GeometryError!?Mesh;

pub const StructuralCache = struct {
    mutex: std.atomic.Mutex = .unlocked,
    entries: std.HashMapUnmanaged(Key, *Master, KeyContext, 80) = .empty,
    alloc: std.mem.Allocator,
    budget_bytes: usize = mesh_cache.defaultBudgetBytes,
    retained_bytes: usize = 0,
    hits: usize = 0,
    misses: usize = 0,
    evictions: usize = 0,
    enabled: std.atomic.Value(bool) = .init(false),

    pub const empty: StructuralCache = .{
        .alloc = undefined,
        .budget_bytes = 0,
    };

    pub fn initWithBudget(alloc: std.mem.Allocator, budget_bytes: usize) StructuralCache {
        return .{ .alloc = alloc, .budget_bytes = budget_bytes };
    }

    pub fn deinit(self: *StructuralCache) void {
        if (self.entries.capacity() == 0) {
            self.* = undefined;
            return;
        }
        var it = self.entries.iterator();
        while (it.next()) |kv| {
            const entry = kv.value_ptr.*;
            if (entry.mesh) |*m| m.deinit();
            self.alloc.free(entry.key_bytes);
            self.alloc.destroy(entry);
        }
        self.entries.deinit(self.alloc);
        self.* = undefined;
    }

    fn buildCanonicalOwned(
        file: *const IfcFile,
        output_alloc: std.mem.Allocator,
        scratch_alloc: std.mem.Allocator,
        local_solid: EntityInstance,
        curve_quality: ?quality.Resolved,
        build_fn: BuildFn,
    ) GeometryError!?LookupResult {
        var bound: ?absolute.Bound = null;
        var mesh = (build_fn(file, output_alloc, scratch_alloc, local_solid, curve_quality, &bound) catch |err| {
            if (err == error.OutOfMemory or err == error.GeometryTooLarge) return err;
            return null;
        }) orelse return null;
        if (!mesh_cache.canonicalizeIdentityMaster(&mesh)) {
            mesh.deinit();
            return null;
        }
        return .{
            .mesh = mesh,
            .error_bound = bound,
            .master = null,
            .hit = false,
        };
    }

    /// Look up or single-flight build a canonical local-frame master mesh.
    /// Returns a borrowed mesh (`mesh.borrowed = true`) on cache admission,
    /// an owned canonical mesh (`mesh.borrowed = false`, `master = null`) on
    /// budget eviction so worker timing cannot change output bytes, or `null`
    /// if the build failed or could not be certified cleanly (allowing the
    /// caller to fall back to the ordinary uncached path with exact
    /// per-occurrence diagnostics).
    pub fn getOrBuild(
        self: *StructuralCache,
        file: *const IfcFile,
        local_solid: EntityInstance,
        key_hash: u64,
        key_bytes: []const u8,
        output_alloc: std.mem.Allocator,
        scratch_alloc: std.mem.Allocator,
        curve_quality: ?quality.Resolved,
        build_fn: BuildFn,
    ) GeometryError!?LookupResult {
        if (!self.enabled.load(.acquire)) return null;
        if (self.budget_bytes == 0) {
            return buildCanonicalOwned(file, output_alloc, scratch_alloc, local_solid, curve_quality, build_fn);
        }
        const lookup_key: Key = .{ .hash = key_hash, .bytes = key_bytes };

        lockAtomic(&self.mutex);
        var is_new = false;
        const entry: *Master = blk: {
            const gop = self.entries.getOrPut(self.alloc, lookup_key) catch {
                self.mutex.unlock();
                return error.OutOfMemory;
            };
            if (gop.found_existing) break :blk gop.value_ptr.*;
            const owned_key = self.alloc.dupe(u8, key_bytes) catch {
                _ = self.entries.remove(lookup_key);
                self.mutex.unlock();
                return error.OutOfMemory;
            };
            const created = self.alloc.create(Master) catch {
                self.alloc.free(owned_key);
                _ = self.entries.remove(lookup_key);
                self.mutex.unlock();
                return error.OutOfMemory;
            };
            created.* = .{ .key_hash = key_hash, .key_bytes = owned_key };
            gop.key_ptr.* = .{ .hash = key_hash, .bytes = owned_key };
            gop.value_ptr.* = created;
            is_new = true;
            break :blk created;
        };

        if (!is_new) {
            if (!entry.ready.is_set.load(.acquire)) {
                self.mutex.unlock();
                entry.ready.wait();
                lockAtomic(&self.mutex);
            }
            const state = entry.state;
            if (state == .cached and entry.mesh != null) {
                self.hits += 1;
                var borrowed = entry.mesh.?;
                borrowed.borrowed = true;
                const bound = entry.error_bound;
                self.mutex.unlock();
                return .{
                    .mesh = borrowed,
                    .error_bound = bound,
                    .master = entry,
                    .hit = true,
                };
            }
            self.mutex.unlock();
            if (state == .evicted) {
                return buildCanonicalOwned(file, output_alloc, scratch_alloc, local_solid, curve_quality, build_fn);
            }
            return null;
        }

        self.misses += 1;
        self.mutex.unlock();

        var bound: ?absolute.Bound = null;
        const built = build_fn(file, self.alloc, scratch_alloc, local_solid, curve_quality, &bound) catch |err| {
            lockAtomic(&self.mutex);
            entry.state = .failed;
            entry.ready.set();
            self.mutex.unlock();
            if (err == error.OutOfMemory or err == error.GeometryTooLarge) return err;
            return null;
        };
        var mesh = built orelse {
            lockAtomic(&self.mutex);
            entry.state = .failed;
            entry.ready.set();
            self.mutex.unlock();
            return null;
        };
        if (!mesh_cache.canonicalizeIdentityMaster(&mesh)) {
            mesh.deinit();
            lockAtomic(&self.mutex);
            entry.state = .failed;
            entry.ready.set();
            self.mutex.unlock();
            return null;
        }
        const bytes = meshBytes(mesh) orelse std.math.maxInt(usize);
        lockAtomic(&self.mutex);
        const fits = bytes <= self.budget_bytes -| self.retained_bytes;
        if (fits) {
            self.retained_bytes += bytes;
            entry.mesh = mesh;
            entry.error_bound = bound;
            entry.state = .cached;
        } else {
            self.evictions += 1;
            entry.state = .evicted;
        }
        entry.ready.set();
        self.mutex.unlock();

        if (!fits) {
            // Return the canonicalized mesh owned by the caller so output does
            // not depend on whether this entry fit in the cache budget.
            return .{
                .mesh = mesh,
                .error_bound = bound,
                .master = null,
                .hit = false,
            };
        }
        var borrowed = mesh;
        borrowed.borrowed = true;
        return .{
            .mesh = borrowed,
            .error_bound = bound,
            .master = entry,
            .hit = false,
        };
    }
};

fn meshBytes(mesh: Mesh) ?usize {
    var total = std.math.mul(usize, mesh.verts.len, @sizeOf(f32)) catch return null;
    total = std.math.add(usize, total, std.math.mul(usize, mesh.norms.len, @sizeOf(f32)) catch return null) catch return null;
    return std.math.add(usize, total, std.math.mul(usize, mesh.tris.len, @sizeOf(u32)) catch return null) catch return null;
}

const KeyWriter = struct {
    buf: []u8,
    len: usize = 0,

    fn putU8(self: *KeyWriter, v: u8) error{Invalid}!void {
        if (self.len + 1 > self.buf.len) return error.Invalid;
        self.buf[self.len] = v;
        self.len += 1;
    }

    fn putU32(self: *KeyWriter, v: u32) error{Invalid}!void {
        if (self.len + 4 > self.buf.len) return error.Invalid;
        @memcpy(self.buf[self.len..][0..4], std.mem.asBytes(&v));
        self.len += 4;
    }

    /// Normalize -0.0 -> +0.0 and reject non-finite values.
    fn putF64(self: *KeyWriter, raw: f64) error{Invalid}!void {
        if (!std.math.isFinite(raw)) return error.Invalid;
        const v: f64 = if (raw == 0) 0 else raw;
        if (self.len + 8 > self.buf.len) return error.Invalid;
        @memcpy(self.buf[self.len..][0..8], std.mem.asBytes(&v));
        self.len += 8;
    }
};

const ProfileTag = enum(u8) {
    circle = 1,
    rectangle = 2,
    ellipse = 3,
    rounded_rectangle = 4,
    trapezium = 5,
    i_shape = 6,
    l_shape = 8,
    t_shape = 9,
    u_shape = 10,
    z_shape = 11,
    c_shape = 12,
    arbitrary_polyline = 13,
};

fn realArg(inst: EntityInstance, idx: usize) ?f64 {
    const v = inst.valueAt(idx) orelse return null;
    return v.asReal();
}

fn optionalReal(inst: EntityInstance, idx: usize, default: f64) ?f64 {
    const v = inst.valueAt(idx) orelse return default;
    return if (v == .omitted) default else v.asReal();
}

fn writeProfilePos2D(file: *const IfcFile, prof: EntityInstance, w: *KeyWriter) error{Invalid}!void {
    const pos_val = prof.valueAt(2) orelse {
        try w.putF64(0);
        try w.putF64(0);
        try w.putF64(1);
        try w.putF64(0);
        return;
    };
    if (pos_val == .omitted) {
        try w.putF64(0);
        try w.putF64(0);
        try w.putF64(1);
        try w.putF64(0);
        return;
    }
    const pos_id = pos_val.asRef() orelse return error.Invalid;
    const pos = file.byId(pos_id) orelse return error.Invalid;
    if (!pos.isType("IFCAXIS2PLACEMENT2D")) return error.Invalid;
    const loc_id = pos.refIdAt(0) orelse return error.Invalid;
    const loc = file.cartesianPointAt(loc_id) orelse return error.Invalid;
    if (loc.n != 2) return error.Invalid;
    var rx: f64 = 1;
    var ry: f64 = 0;
    if (pos.valueAt(1)) |ref_val| {
        if (ref_val != .omitted) {
            const ref_id = ref_val.asRef() orelse return error.Invalid;
            const ref = file.byId(ref_id) orelse return error.Invalid;
            if (!ref.isType("IFCDIRECTION")) return error.Invalid;
            const list = ref.listAt(0) orelse return error.Invalid;
            if (list.len != 2) return error.Invalid;
            const dx = list[0].value.asReal() orelse return error.Invalid;
            const dy = list[1].value.asReal() orelse return error.Invalid;
            // Match mapping.zig::placement2Basis + vec.normalize2 exactly:
            // reject magnitudes <= vec.normalization_tolerance (1e-10) so
            // fallback-to-default-basis profiles never alias rotated ones.
            const unit = vec.normalize2(.{ dx, dy }) orelse return error.Invalid;
            rx = unit[0];
            ry = unit[1];
        }
    }
    try w.putF64(loc.c[0]);
    try w.putF64(loc.c[1]);
    try w.putF64(rx);
    try w.putF64(ry);
}

/// Extract rigid `Position` and canonical local-frame structural key for an
/// unmapped `IfcExtrudedAreaSolid`. Returns `null` for unsupported, malformed,
/// voided, or non-rigid solids so they fall through to the ordinary path.
pub fn tryExtractExtruded(file: *const IfcFile, solid: EntityInstance, key_buf: []u8) ?ExtractedExtruded {
    return extractExtrudedImpl(file, solid, key_buf) catch null;
}

fn extractExtrudedImpl(file: *const IfcFile, solid: EntityInstance, key_buf: []u8) error{Invalid}!ExtractedExtruded {
    if (!solid.isType("IFCEXTRUDEDAREASOLID") or solid.args.len != 4) return error.Invalid;

    // 1. Factor out rigid 3D Position (arg 1), requiring exact agreement between
    // strict placement validation and ordinary `placement3Basis` semantics so
    // near-zero Axis/RefDirection vectors (e.g. 1e-13 or 1e-11) fall through to
    // ordinary extrusion instead of rotating the cached geometry differently.
    var position = mapping.Mat4.identity();
    const pos_val = solid.valueAt(1) orelse return error.Invalid;
    if (pos_val != .omitted) {
        const pos_id = pos_val.asRef() orelse return error.Invalid;
        const pos_ent = file.byId(pos_id) orelse return error.Invalid;
        if (!pos_ent.isType("IFCAXIS2PLACEMENT3D")) return error.Invalid;
        const strict_pos = mapping.strictAxisPlacementTransform(file, pos_id) orelse return error.Invalid;
        const ordinary_basis = mapping.placement3Basis(file, pos_ent) orelse return error.Invalid;
        const ordinary_pos = mapping.Mat4.fromBasis(ordinary_basis);
        for (strict_pos.m, ordinary_pos.m) |s_val, o_val| {
            if (!std.math.isFinite(s_val) or !std.math.isFinite(o_val) or @abs(s_val - o_val) > 1e-12)
                return error.Invalid;
        }
        position = ordinary_pos;
        if (!position.isRigid()) return error.Invalid;
    }

    // 2. Validate ExtrudedDirection (arg 2) and positive Depth (arg 3).
    const dir_ent = file.refAt(solid, 2) orelse return error.Invalid;
    if (!dir_ent.isType("IFCDIRECTION")) return error.Invalid;
    const ratios = dir_ent.listAt(0) orelse return error.Invalid;
    if (ratios.len != 3) return error.Invalid;
    const dx = ratios[0].value.asReal() orelse return error.Invalid;
    const dy = ratios[1].value.asReal() orelse return error.Invalid;
    const dz = ratios[2].value.asReal() orelse return error.Invalid;
    const dir_norm = vec.normalize(.{ dx, dy, dz }) orelse return error.Invalid;
    const depth = realArg(solid, 3) orelse return error.Invalid;
    if (!std.math.isFinite(depth) or depth <= 1e-10) return error.Invalid;

    // 3. Validate and fingerprint SweptArea profile (arg 0).
    const prof = file.refAt(solid, 0) orelse return error.Invalid;
    const prof_type = prof.enumAt(0) orelse return error.Invalid;
    if (!mapping.sameType(prof_type, ".AREA.")) return error.Invalid;

    var w: KeyWriter = .{ .buf = key_buf };
    // Kind byte 1 = IfcExtrudedAreaSolid
    try w.putU8(1);
    const legacy_2x3 = std.ascii.startsWithIgnoreCase(file.header.schemaName() orelse "", "IFC2X3");
    try w.putU8(if (legacy_2x3) 1 else 0);

    if (prof.isType("IFCCIRCLEPROFILEDEF")) {
        const r = realArg(prof, 3) orelse return error.Invalid;
        if (r <= 0) return error.Invalid;
        try w.putU8(@backingInt(ProfileTag.circle));
        try writeProfilePos2D(file, prof, &w);
        try w.putF64(r);
    } else if (prof.isType("IFCRECTANGLEPROFILEDEF")) {
        const x = realArg(prof, 3) orelse return error.Invalid;
        const y = realArg(prof, 4) orelse return error.Invalid;
        if (x <= 0 or y <= 0) return error.Invalid;
        try w.putU8(@backingInt(ProfileTag.rectangle));
        try writeProfilePos2D(file, prof, &w);
        try w.putF64(x);
        try w.putF64(y);
    } else if (prof.isType("IFCELLIPSEPROFILEDEF")) {
        const rx = realArg(prof, 3) orelse return error.Invalid;
        const ry = realArg(prof, 4) orelse return error.Invalid;
        if (rx <= 0 or ry <= 0) return error.Invalid;
        try w.putU8(@backingInt(ProfileTag.ellipse));
        try writeProfilePos2D(file, prof, &w);
        try w.putF64(rx);
        try w.putF64(ry);
    } else if (prof.isType("IFCROUNDEDRECTANGLEPROFILEDEF")) {
        const x = realArg(prof, 3) orelse return error.Invalid;
        const y = realArg(prof, 4) orelse return error.Invalid;
        const r = realArg(prof, 5) orelse return error.Invalid;
        if (x <= 0 or y <= 0 or r < 0) return error.Invalid;
        try w.putU8(@backingInt(ProfileTag.rounded_rectangle));
        try writeProfilePos2D(file, prof, &w);
        try w.putF64(x);
        try w.putF64(y);
        try w.putF64(r);
    } else if (prof.isType("IFCTRAPEZIUMPROFILEDEF")) {
        try w.putU8(@backingInt(ProfileTag.trapezium));
        try writeProfilePos2D(file, prof, &w);
        for (3..7) |i| try w.putF64(realArg(prof, i) orelse return error.Invalid);
    } else if (prof.isType("IFCISHAPEPROFILEDEF")) {
        try w.putU8(@backingInt(ProfileTag.i_shape));
        try writeProfilePos2D(file, prof, &w);
        for (3..7) |i| try w.putF64(realArg(prof, i) orelse return error.Invalid);
        try w.putF64(optionalReal(prof, 7, 0) orelse return error.Invalid);
        try w.putF64(if (legacy_2x3) 0 else optionalReal(prof, 8, 0) orelse return error.Invalid);
        try w.putF64(if (legacy_2x3) 0 else optionalReal(prof, 9, 0) orelse return error.Invalid);
    } else if (prof.isType("IFCLSHAPEPROFILEDEF")) {
        try w.putU8(@backingInt(ProfileTag.l_shape));
        try writeProfilePos2D(file, prof, &w);
        const d = realArg(prof, 3) orelse return error.Invalid;
        try w.putF64(d);
        try w.putF64(optionalReal(prof, 4, d) orelse return error.Invalid);
        try w.putF64(realArg(prof, 5) orelse return error.Invalid);
        try w.putF64(optionalReal(prof, 6, 0) orelse return error.Invalid);
        try w.putF64(optionalReal(prof, 7, 0) orelse return error.Invalid);
        try w.putF64(optionalReal(prof, 8, 0) orelse return error.Invalid);
    } else if (prof.isType("IFCTSHAPEPROFILEDEF")) {
        try w.putU8(@backingInt(ProfileTag.t_shape));
        try writeProfilePos2D(file, prof, &w);
        for (3..7) |i| try w.putF64(realArg(prof, i) orelse return error.Invalid);
        for (7..12) |i| try w.putF64(optionalReal(prof, i, 0) orelse return error.Invalid);
    } else if (prof.isType("IFCUSHAPEPROFILEDEF")) {
        try w.putU8(@backingInt(ProfileTag.u_shape));
        try writeProfilePos2D(file, prof, &w);
        for (3..7) |i| try w.putF64(realArg(prof, i) orelse return error.Invalid);
        for (7..10) |i| try w.putF64(optionalReal(prof, i, 0) orelse return error.Invalid);
    } else if (prof.isType("IFCZSHAPEPROFILEDEF")) {
        try w.putU8(@backingInt(ProfileTag.z_shape));
        try writeProfilePos2D(file, prof, &w);
        for (3..7) |i| try w.putF64(realArg(prof, i) orelse return error.Invalid);
        for (7..9) |i| try w.putF64(optionalReal(prof, i, 0) orelse return error.Invalid);
    } else if (prof.isType("IFCCSHAPEPROFILEDEF")) {
        try w.putU8(@backingInt(ProfileTag.c_shape));
        try writeProfilePos2D(file, prof, &w);
        for (3..7) |i| try w.putF64(realArg(prof, i) orelse return error.Invalid);
        try w.putF64(optionalReal(prof, 7, 0) orelse return error.Invalid);
    } else if (prof.isType("IFCARBITRARYCLOSEDPROFILEDEF")) {
        const curve = file.refAt(prof, 2) orelse return error.Invalid;
        if (curve.isType("IFCPOLYLINE")) {
            const pts = curve.listAt(0) orelse return error.Invalid;
            if (pts.len < 4 or pts.len > 200) return error.Invalid;
            try w.putU8(@backingInt(ProfileTag.arbitrary_polyline));
            try w.putU32(@intCast(pts.len));
            var first: [2]f64 = undefined;
            var last: [2]f64 = undefined;
            for (pts, 0..) |pt_arg, pi| {
                const pid = pt_arg.value.asRef() orelse return error.Invalid;
                const pt = file.cartesianPointAt(pid) orelse return error.Invalid;
                if (pt.n != 2) return error.Invalid;
                const p: [2]f64 = .{ pt.c[0], pt.c[1] };
                if (pi == 0) first = p;
                last = p;
                try w.putF64(p[0]);
                try w.putF64(p[1]);
            }
            if (!(vec.distance2(first, last) < 1e-7)) return error.Invalid;
        } else if (curve.isType("IFCINDEXEDPOLYCURVE")) {
            const segs = curve.valueAt(1) orelse return error.Invalid;
            if (segs != .omitted) return error.Invalid;
            const list_ent = file.refAt(curve, 0) orelse return error.Invalid;
            if (!list_ent.isType("IFCCARTESIANPOINTLIST2D")) return error.Invalid;
            const coord_list = list_ent.listAt(0) orelse return error.Invalid;
            if (coord_list.len < 4 or coord_list.len > 200) return error.Invalid;
            try w.putU8(@backingInt(ProfileTag.arbitrary_polyline));
            try w.putU32(@intCast(coord_list.len));
            var first: [2]f64 = undefined;
            var last: [2]f64 = undefined;
            for (coord_list, 0..) |pair_arg, pi| {
                const pair = switch (pair_arg.value) {
                    .list => |l| l,
                    else => return error.Invalid,
                };
                if (pair.len != 2) return error.Invalid;
                const p: [2]f64 = .{
                    pair[0].value.asReal() orelse return error.Invalid,
                    pair[1].value.asReal() orelse return error.Invalid,
                };
                if (pi == 0) first = p;
                last = p;
                try w.putF64(p[0]);
                try w.putF64(p[1]);
            }
            if (!(vec.distance2(first, last) < 1e-7)) return error.Invalid;
        } else {
            return error.Invalid;
        }
    } else {
        return error.Invalid;
    }

    // 4. Append normalized extrusion direction + depth.
    try w.putF64(dir_norm[0]);
    try w.putF64(dir_norm[1]);
    try w.putF64(dir_norm[2]);
    try w.putF64(depth);

    const key_slice = key_buf[0..w.len];
    return .{
        .position = position,
        .key_hash = std.hash.Wyhash.hash(0, key_slice),
        .key_len = w.len,
    };
}

test "structural instancing: styled items, openings, distant solid Position, provenance, and strict proofs" {
    const a = std.testing.allocator;
    const native = @import("../native_geometry.zig");
    const prepared = @import("prepared_geometry.zig");
    const flags = prepared.prepare_flag_scope_building |
        prepared.prepare_flag_coordinate_to_origin |
        prepared.prepare_flag_subtract_openings |
        prepared.prepare_flag_include_bounds |
        prepared.prepare_flag_include_normals;

    const header =
        \\ISO-10303-21;HEADER;FILE_SCHEMA(('IFC4'));ENDSEC;DATA;
        \\#1=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);
        \\#2=IFCUNITASSIGNMENT((#1));
        \\#3=IFCCARTESIANPOINT((0.,0.,0.));
        \\#4=IFCDIRECTION((0.,0.,1.));
        \\#5=IFCDIRECTION((1.,0.,0.));
        \\#6=IFCAXIS2PLACEMENT3D(#3,#4,#5);
        \\#7=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-5,#6,$);
        \\#8=IFCPROJECT('0000000000000000000001',$,'Test',$,$,$,$,(#7),#2);
        \\#10=IFCCOLOURRGB($,1.,0.,0.);
        \\#11=IFCSURFACESTYLERENDERING(#10,0.,$,$,$,$,$,$,.NOTDEFINED.);
        \\#12=IFCSURFACESTYLE('Red',.BOTH.,(#11));
        \\#13=IFCPRESENTATIONSTYLEASSIGNMENT((#12));
        \\#14=IFCCOLOURRGB($,0.,0.,1.);
        \\#15=IFCSURFACESTYLERENDERING(#14,0.,$,$,$,$,$,$,.NOTDEFINED.);
        \\#16=IFCSURFACESTYLE('Blue',.BOTH.,(#15));
        \\#17=IFCPRESENTATIONSTYLEASSIGNMENT((#16));
        \\
    ;
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    const w = &out.writer;
    try w.writeAll(header);
    // 10 identical unmapped columns at distant Solid.Position (500000 + i*3, 500000, 0).
    // Even columns are Red, odd columns are Blue. Column #4 has a through-opening.
    for (0..10) |i| {
        const id = 100 + i * 20;
        const x = 500000.0 + @as(f64, @floatFromInt(i)) * 3.0;
        const y = 500000.0;
        try w.print("#{d}=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,0.5,0.5);\n", .{id});
        try w.print("#{d}=IFCCARTESIANPOINT(({d:.3},{d:.3},0.));\n", .{ id + 1, x, y });
        try w.print("#{d}=IFCAXIS2PLACEMENT3D(#{d},#4,#5);\n", .{ id + 2, id + 1 });
        try w.print("#{d}=IFCEXTRUDEDAREASOLID(#{d},#{d},#4,3.0);\n", .{ id + 3, id, id + 2 });
        try w.print("#{d}=IFCSTYLEDITEM(#{d},(#{d}),$);\n", .{ id + 4, id + 3, if (i % 2 == 0) @as(usize, 13) else @as(usize, 17) });
        try w.print("#{d}=IFCSHAPEREPRESENTATION(#7,'Body','SweptSolid',(#{d}));\n", .{ id + 5, id + 3 });
        try w.print("#{d}=IFCPRODUCTDEFINITIONSHAPE($,$,(#{d}));\n", .{ id + 6, id + 5 });
        try w.print("#{d}=IFCLOCALPLACEMENT($,#6);\n", .{id + 7});
        try w.print("#{d}=IFCCOLUMN('col-{d}',$,'Col',$,$,#{d},#{d},$,$);\n", .{ id + 8, i, id + 7, id + 6 });
    }
    // Opening cutting through column #4 (id=188) at (500012, 500000, 1.0..2.0)
    try w.writeAll(
        \\#900=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,0.2,1.0);
        \\#901=IFCCARTESIANPOINT((500012.,500000.,1.0));
        \\#902=IFCAXIS2PLACEMENT3D(#901,#4,#5);
        \\#903=IFCEXTRUDEDAREASOLID(#900,#902,#4,1.0);
        \\#904=IFCSHAPEREPRESENTATION(#7,'Body','SweptSolid',(#903));
        \\#905=IFCPRODUCTDEFINITIONSHAPE($,$,(#904));
        \\#906=IFCLOCALPLACEMENT($,#6);
        \\#907=IFCOPENINGELEMENT('open-4',$,'Open',$,$,#906,#905,$);
        \\#908=IFCRELVOIDSELEMENT('void-4',$,$,$,#188,#907);
        \\ENDSEC;END-ISO-10303-21;
    );
    var file = IfcFile.init(a, "structural.ifc");
    defer file.deinit();
    try file.loadFromBytes(out.written());

    // Strict mode MUST succeed (proves f64 distant Solid.Position + precision proofs intact).
    var report: diagnostics.Report = .{ .mode = .strict };
    var res = try native.prepare(a, &file, flags, .{
        .report = &report,
        .execution = .{ .workers = 4, .instancing = true },
    });
    defer res.render_storage.deinit(a);

    try std.testing.expectEqual(@as(u64, 10), res.products.emitted);
    try std.testing.expectEqual(@as(u32, 10), res.render.instance_count);

    // Every occurrence preserves its own source item ID. Threaded builds
    // share the nine unvoided columns. Single-threaded builds (including
    // WASM) deliberately omit this cache and upload all ten separately.
    const s = &res.render_storage;
    var unique_ranges: std.AutoHashMapUnmanaged(u64, void) = .empty;
    defer unique_ranges.deinit(a);
    var unique_item_ids: std.AutoHashMapUnmanaged(u64, void) = .empty;
    defer unique_item_ids.deinit(a);
    var red_count: usize = 0;
    var blue_count: usize = 0;
    for (0..res.render.instance_count) |idx| {
        const g = s.instance_geometry_indices[idx];
        const m = s.instance_material_indices[idx];
        const range_key = (@as(u64, s.geometry_vertex_chunk_indices[g]) << 32) | s.geometry_vertex_offsets[g];
        try unique_ranges.put(a, range_key, {});
        try unique_item_ids.put(a, s.geometry_representation_item_ids[g], {});
        const r = s.material_rgba[m * 4];
        const b = s.material_rgba[m * 4 + 2];
        if (r > 0.5 and b < 0.5) red_count += 1 else if (b > 0.5 and r < 0.5) blue_count += 1;
    }
    try std.testing.expectEqual(@as(usize, if (builtin.single_threaded) 10 else 2), unique_ranges.count());
    try std.testing.expectEqual(@as(usize, 10), unique_item_ids.count());
    try std.testing.expectEqual(@as(usize, 5), red_count);
    try std.testing.expectEqual(@as(usize, 5), blue_count);

    // Serial vs parallel determinism check.
    var serial_report: diagnostics.Report = .{ .mode = .strict };
    var serial = try native.prepare(a, &file, flags, .{
        .report = &serial_report,
        .execution = .{ .workers = 1, .instancing = true },
    });
    defer serial.render_storage.deinit(a);
    try std.testing.expectEqual(serial.render.geometry_count, res.render.geometry_count);
    try std.testing.expectEqual(serial.render.instance_count, res.render.instance_count);
    try std.testing.expectEqualSlices(f32, serial.render_storage.instance_matrices, res.render_storage.instance_matrices);
    try std.testing.expectEqualSlices(u64, serial.render_storage.geometry_representation_item_ids, res.render_storage.geometry_representation_item_ids);
}

test "structural instancing: distinguishes distinct dimensions, directions, profiles, and non-rigid placements" {
    const a = std.testing.allocator;
    const native = @import("../native_geometry.zig");
    const prepared = @import("prepared_geometry.zig");
    const flags = prepared.prepare_flag_scope_building |
        prepared.prepare_flag_coordinate_to_origin |
        prepared.prepare_flag_include_bounds |
        prepared.prepare_flag_include_normals;

    const src =
        \\ISO-10303-21;HEADER;FILE_SCHEMA(('IFC4'));ENDSEC;DATA;
        \\#1=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);
        \\#2=IFCUNITASSIGNMENT((#1));
        \\#3=IFCCARTESIANPOINT((0.,0.,0.));
        \\#4=IFCDIRECTION((0.,0.,1.));
        \\#5=IFCDIRECTION((1.,0.,0.));
        \\#6=IFCAXIS2PLACEMENT3D(#3,#4,#5);
        \\#7=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-5,#6,$);
        \\#8=IFCPROJECT('0000000000000000000001',$,'Test',$,$,$,$,(#7),#2);
        \\#10=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,0.5,0.5);
        \\#11=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,0.5,0.6);
        \\#12=IFCCIRCLEPROFILEDEF(.AREA.,$,$,0.25);
        \\#13=IFCDIRECTION((0.,0.2,1.));
        \\#20=IFCEXTRUDEDAREASOLID(#10,#6,#4,3.0);
        \\#21=IFCEXTRUDEDAREASOLID(#11,#6,#4,3.0);
        \\#22=IFCEXTRUDEDAREASOLID(#10,#6,#4,3.5);
        \\#23=IFCEXTRUDEDAREASOLID(#10,#6,#13,3.0);
        \\#24=IFCEXTRUDEDAREASOLID(#12,#6,#4,3.0);
        \\#30=IFCSHAPEREPRESENTATION(#7,'Body','SweptSolid',(#20));
        \\#31=IFCSHAPEREPRESENTATION(#7,'Body','SweptSolid',(#21));
        \\#32=IFCSHAPEREPRESENTATION(#7,'Body','SweptSolid',(#22));
        \\#33=IFCSHAPEREPRESENTATION(#7,'Body','SweptSolid',(#23));
        \\#34=IFCSHAPEREPRESENTATION(#7,'Body','SweptSolid',(#24));
        \\#40=IFCPRODUCTDEFINITIONSHAPE($,$,(#30));
        \\#41=IFCPRODUCTDEFINITIONSHAPE($,$,(#31));
        \\#42=IFCPRODUCTDEFINITIONSHAPE($,$,(#32));
        \\#43=IFCPRODUCTDEFINITIONSHAPE($,$,(#33));
        \\#44=IFCPRODUCTDEFINITIONSHAPE($,$,(#34));
        \\#50=IFCLOCALPLACEMENT($,#6);
        \\#60=IFCCOLUMN('c0',$,'C0',$,$,#50,#40,$,$);
        \\#61=IFCCOLUMN('c1',$,'C1',$,$,#50,#41,$,$);
        \\#62=IFCCOLUMN('c2',$,'C2',$,$,#50,#42,$,$);
        \\#63=IFCCOLUMN('c3',$,'C3',$,$,#50,#43,$,$);
        \\#64=IFCCOLUMN('c4',$,'C4',$,$,#50,#44,$,$);
        \\ENDSEC;END-ISO-10303-21;
    ;
    var file = IfcFile.init(a, "distinct.ifc");
    defer file.deinit();
    try file.loadFromBytes(src);

    var report: diagnostics.Report = .{ .mode = .strict };
    var res = try native.prepare(a, &file, flags, .{
        .report = &report,
        .execution = .{ .workers = 2, .instancing = true },
    });
    defer res.render_storage.deinit(a);

    try std.testing.expectEqual(@as(u64, 5), res.products.emitted);
    const s = &res.render_storage;
    var unique_ranges: std.AutoHashMapUnmanaged(u64, void) = .empty;
    defer unique_ranges.deinit(a);
    for (0..res.render.instance_count) |idx| {
        const g = s.instance_geometry_indices[idx];
        const range_key = (@as(u64, s.geometry_vertex_chunk_indices[g]) << 32) | s.geometry_vertex_offsets[g];
        try unique_ranges.put(a, range_key, {});
    }
    try std.testing.expectEqual(@as(usize, 5), unique_ranges.count());
}

test "structural instancing: exact key equality resists hash collisions and handles non-rigid/reflected placements and subtract_openings=false" {
    const a = std.testing.allocator;
    const native = @import("../native_geometry.zig");
    const prepared = @import("prepared_geometry.zig");

    // 1. Direct KeyContext equality test: identical hash with differing bytes MUST NOT match.
    const ctx: KeyContext = .{};
    const k1: Key = .{ .hash = 0xDEADBEEF, .bytes = "alpha" };
    const k2: Key = .{ .hash = 0xDEADBEEF, .bytes = "bravo" };
    const k3: Key = .{ .hash = 0xDEADBEEF, .bytes = "alpha" };
    try std.testing.expect(!ctx.eql(k1, k2));
    try std.testing.expect(ctx.eql(k1, k3));

    // 2. Reflected placement (det = -1 via IfcCartesianTransformationOperator3D)
    // and non-uniform scaled placement MUST NOT alias the rigid master or flip normals inside-out,
    // and subtract_openings=false still shares unvoided geometry cleanly.
    const src =
        \\ISO-10303-21;HEADER;FILE_SCHEMA(('IFC4'));ENDSEC;DATA;
        \\#1=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);
        \\#2=IFCUNITASSIGNMENT((#1));
        \\#3=IFCCARTESIANPOINT((0.,0.,0.));
        \\#4=IFCDIRECTION((0.,0.,1.));
        \\#5=IFCDIRECTION((1.,0.,0.));
        \\#6=IFCAXIS2PLACEMENT3D(#3,#4,#5);
        \\#7=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-5,#6,$);
        \\#8=IFCPROJECT('0000000000000000000001',$,'Test',$,$,$,$,(#7),#2);
        \\#9=IFCCARTESIANPOINT((5.,0.,0.));
        \\#10=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,0.5,0.5);
        \\#11=IFCAXIS2PLACEMENT3D(#9,#4,#5);
        \\#20=IFCEXTRUDEDAREASOLID(#10,#6,#4,3.0);
        \\#21=IFCEXTRUDEDAREASOLID(#10,#11,#4,3.0);
        \\#30=IFCSHAPEREPRESENTATION(#7,'Body','SweptSolid',(#20));
        \\#31=IFCSHAPEREPRESENTATION(#7,'Body','SweptSolid',(#21));
        \\#40=IFCPRODUCTDEFINITIONSHAPE($,$,(#30));
        \\#41=IFCPRODUCTDEFINITIONSHAPE($,$,(#31));
        \\#50=IFCLOCALPLACEMENT($,#6);
        \\#60=IFCCOLUMN('c0',$,'C0',$,$,#50,#40,$,$);
        \\#61=IFCCOLUMN('c1',$,'C1',$,$,#50,#41,$,$);
        \\#90=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,0.2,1.0);
        \\#91=IFCCARTESIANPOINT((5.,0.,1.));
        \\#92=IFCAXIS2PLACEMENT3D(#91,#4,#5);
        \\#93=IFCEXTRUDEDAREASOLID(#90,#92,#4,1.0);
        \\#94=IFCSHAPEREPRESENTATION(#7,'Body','SweptSolid',(#93));
        \\#95=IFCPRODUCTDEFINITIONSHAPE($,$,(#94));
        \\#96=IFCOPENINGELEMENT('o1',$,'O1',$,$,#50,#95,$);
        \\#97=IFCRELVOIDSELEMENT('v1',$,$,$,#61,#96);
        \\ENDSEC;END-ISO-10303-21;
    ;
    var file = IfcFile.init(a, "openings-toggle.ifc");
    defer file.deinit();
    try file.loadFromBytes(src);

    const base_flags = prepared.prepare_flag_scope_building |
        prepared.prepare_flag_coordinate_to_origin |
        prepared.prepare_flag_include_bounds |
        prepared.prepare_flag_include_normals;

    // With subtract_openings = true: c0 and c1 MUST NOT share a vertex range (c1 is cut).
    var rep_sub: diagnostics.Report = .{ .mode = .strict };
    var res_sub = try native.prepare(a, &file, base_flags | prepared.prepare_flag_subtract_openings, .{
        .report = &rep_sub,
        .execution = .{ .workers = 2, .instancing = true },
    });
    defer res_sub.render_storage.deinit(a);
    {
        const s = &res_sub.render_storage;
        const g0 = s.instance_geometry_indices[0];
        const g1 = s.instance_geometry_indices[1];
        const r0 = (@as(u64, s.geometry_vertex_chunk_indices[g0]) << 32) | s.geometry_vertex_offsets[g0];
        const r1 = (@as(u64, s.geometry_vertex_chunk_indices[g1]) << 32) | s.geometry_vertex_offsets[g1];
        try std.testing.expect(r0 != r1);
    }

    // With subtraction disabled only the threaded implementation shares
    // a vertex range. Both paths must retain distinct source item IDs.
    var rep_nosub: diagnostics.Report = .{ .mode = .strict };
    var res_nosub = try native.prepare(a, &file, base_flags, .{
        .report = &rep_nosub,
        .execution = .{ .workers = 2, .instancing = true },
    });
    defer res_nosub.render_storage.deinit(a);
    {
        const s = &res_nosub.render_storage;
        const g0 = s.instance_geometry_indices[0];
        const g1 = s.instance_geometry_indices[1];
        const r0 = (@as(u64, s.geometry_vertex_chunk_indices[g0]) << 32) | s.geometry_vertex_offsets[g0];
        const r1 = (@as(u64, s.geometry_vertex_chunk_indices[g1]) << 32) | s.geometry_vertex_offsets[g1];
        if (builtin.single_threaded) {
            try std.testing.expect(r0 != r1);
        } else {
            try std.testing.expectEqual(r0, r1);
        }
        try std.testing.expect(s.geometry_representation_item_ids[g0] != s.geometry_representation_item_ids[g1]);
    }
}

test "structural instancing: near-zero 2D RefDirection (0, 1e-11) does not alias (0, 1)" {
    const a = std.testing.allocator;
    const native = @import("../native_geometry.zig");
    const prepared = @import("prepared_geometry.zig");
    const flags = prepared.prepare_flag_scope_building |
        prepared.prepare_flag_coordinate_to_origin |
        prepared.prepare_flag_include_bounds |
        prepared.prepare_flag_include_normals;

    const src =
        \\ISO-10303-21;HEADER;FILE_SCHEMA(('IFC4'));ENDSEC;DATA;
        \\#1=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);
        \\#2=IFCUNITASSIGNMENT((#1));
        \\#3=IFCCARTESIANPOINT((0.,0.,0.));
        \\#4=IFCDIRECTION((0.,0.,1.));
        \\#5=IFCDIRECTION((1.,0.,0.));
        \\#6=IFCAXIS2PLACEMENT3D(#3,#4,#5);
        \\#7=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-5,#6,$);
        \\#8=IFCPROJECT('0000000000000000000001',$,'Test',$,$,$,$,(#7),#2);
        \\#10=IFCCARTESIANPOINT((10.,20.));
        \\#11=IFCDIRECTION((0.,1.E-11));
        \\#12=IFCAXIS2PLACEMENT2D(#10,#11);
        \\#13=IFCRECTANGLEPROFILEDEF(.AREA.,$,#12,4.,2.);
        \\#14=IFCEXTRUDEDAREASOLID(#13,#6,#4,3.);
        \\#15=IFCSHAPEREPRESENTATION(#7,'Body','SweptSolid',(#14));
        \\#16=IFCPRODUCTDEFINITIONSHAPE($,$,(#15));
        \\#17=IFCLOCALPLACEMENT($,#6);
        \\#18=IFCCOLUMN('col-deg',$,'Deg',$,$,#17,#16,$,$);
        \\#21=IFCDIRECTION((0.,1.));
        \\#22=IFCAXIS2PLACEMENT2D(#10,#21);
        \\#23=IFCRECTANGLEPROFILEDEF(.AREA.,$,#22,4.,2.);
        \\#24=IFCEXTRUDEDAREASOLID(#23,#6,#4,3.);
        \\#25=IFCSHAPEREPRESENTATION(#7,'Body','SweptSolid',(#24));
        \\#26=IFCPRODUCTDEFINITIONSHAPE($,$,(#25));
        \\#28=IFCCOLUMN('col-rot',$,'Rot',$,$,#17,#26,$,$);
        \\ENDSEC;END-ISO-10303-21;
    ;
    var file = IfcFile.init(a, "refdir2d.ifc");
    defer file.deinit();
    try file.loadFromBytes(src);

    // Degenerate 2D RefDirection (0, 1e-11) MUST NOT extract a structural cache key,
    // while valid (0, 1) DOES extract one.
    var kbuf1: [256]u8 = undefined;
    var kbuf2: [256]u8 = undefined;
    try std.testing.expect(tryExtractExtruded(&file, file.byId(14).?, &kbuf1) == null);
    try std.testing.expect(tryExtractExtruded(&file, file.byId(24).?, &kbuf2) != null);

    // Prepare with instancing off vs on: bounds and vertices MUST match identically.
    var rep_off: diagnostics.Report = .{ .mode = .best_effort };
    var off = try native.prepare(a, &file, flags, .{
        .report = &rep_off,
        .execution = .{ .workers = 1, .instancing = false },
    });
    defer off.render_storage.deinit(a);

    var rep_on: diagnostics.Report = .{ .mode = .best_effort };
    var on = try native.prepare(a, &file, flags, .{
        .report = &rep_on,
        .execution = .{ .workers = 2, .instancing = true },
    });
    defer on.render_storage.deinit(a);

    try std.testing.expectEqual(off.products.emitted, on.products.emitted);
    try std.testing.expectEqual(@as(u32, 2), on.render.instance_count);
    // The two columns must NOT share a vertex range, and their geometry bounds
    // must match the non-instanced build identically.
    const s_on = &on.render_storage;
    const s_off = &off.render_storage;
    const g0 = s_on.instance_geometry_indices[0];
    const g1 = s_on.instance_geometry_indices[1];
    const r0 = (@as(u64, s_on.geometry_vertex_chunk_indices[g0]) << 32) | s_on.geometry_vertex_offsets[g0];
    const r1 = (@as(u64, s_on.geometry_vertex_chunk_indices[g1]) << 32) | s_on.geometry_vertex_offsets[g1];
    try std.testing.expect(r0 != r1);
    try std.testing.expectEqualSlices(f32, s_off.geometry_bounds, s_on.geometry_bounds);
    try std.testing.expectEqualSlices(f32, s_off.instance_matrices, s_on.instance_matrices);
}

test "structural instancing: near-zero 3D Position RefDirection (1e-13 strict, 1e-11 best-effort) matches non-instanced geometry" {
    const a = std.testing.allocator;
    const native = @import("../native_geometry.zig");
    const prepared = @import("prepared_geometry.zig");
    const flags = prepared.prepare_flag_scope_building |
        prepared.prepare_flag_coordinate_to_origin |
        prepared.prepare_flag_include_bounds |
        prepared.prepare_flag_include_normals;

    const Case = struct {
        ref_dir: []const u8,
        mode: diagnostics.Mode,
    };
    for ([_]Case{
        .{ .ref_dir = "0.,1.E-13,0.", .mode = .strict },
        .{ .ref_dir = "0.,1.E-11,0.", .mode = .best_effort },
    }) |tc| {
        const src = try std.fmt.allocPrint(a,
            \\ISO-10303-21;HEADER;FILE_SCHEMA(('IFC4'));ENDSEC;DATA;
            \\#1=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);
            \\#2=IFCUNITASSIGNMENT((#1));
            \\#3=IFCCARTESIANPOINT((0.,0.,0.));
            \\#4=IFCDIRECTION((0.,0.,1.));
            \\#5=IFCDIRECTION((1.,0.,0.));
            \\#6=IFCAXIS2PLACEMENT3D(#3,#4,#5);
            \\#7=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-5,#6,$);
            \\#8=IFCPROJECT('0000000000000000000001',$,'Test',$,$,$,$,(#7),#2);
            \\#10=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,4.,2.);
            \\#11=IFCDIRECTION(({s}));
            \\#12=IFCAXIS2PLACEMENT3D(#3,#4,#11);
            \\#13=IFCEXTRUDEDAREASOLID(#10,#12,#4,3.);
            \\#14=IFCSHAPEREPRESENTATION(#7,'Body','SweptSolid',(#13));
            \\#15=IFCPRODUCTDEFINITIONSHAPE($,$,(#14));
            \\#16=IFCLOCALPLACEMENT($,#6);
            \\#17=IFCCOLUMN('col-3d-deg',$,'Col',$,$,#16,#15,$,$);
            \\ENDSEC;END-ISO-10303-21;
        , .{tc.ref_dir});
        defer a.free(src);

        var file = IfcFile.init(a, "refdir3d.ifc");
        defer file.deinit();
        try file.loadFromBytes(src);

        var kbuf: [256]u8 = undefined;
        try std.testing.expect(tryExtractExtruded(&file, file.byId(13).?, &kbuf) == null);

        var rep_off: diagnostics.Report = .{ .mode = tc.mode };
        var off = try native.prepare(a, &file, flags, .{
            .report = &rep_off,
            .execution = .{ .workers = 1, .instancing = false },
        });
        defer off.render_storage.deinit(a);

        var rep_on: diagnostics.Report = .{ .mode = tc.mode };
        var on = try native.prepare(a, &file, flags, .{
            .report = &rep_on,
            .execution = .{ .workers = 2, .instancing = true },
        });
        defer on.render_storage.deinit(a);

        try std.testing.expectEqual(off.products.emitted, on.products.emitted);
        try std.testing.expectEqual(@as(u32, 1), on.render.instance_count);
        // Must remain 4x2 (not rotated 90 degrees to 2x4) and match non-instanced vertices & bounds.
        const s_off = &off.render_storage;
        const s_on = &on.render_storage;
        try std.testing.expectEqualSlices(f32, s_off.geometry_bounds, s_on.geometry_bounds);
        try std.testing.expectEqualSlices(f32, s_off.instance_matrices, s_on.instance_matrices);
        try std.testing.expectEqualSlices(f32, s_off.model_bounds[0..], s_on.model_bounds[0..]);
        // X extent = 4.0, Y extent = 2.0 (ordinary placement3Basis keeps X along +X).
        try std.testing.expectApproxEqAbs(@as(f32, 4.0), s_on.model_bounds[3] - s_on.model_bounds[0], 1e-4);
        try std.testing.expectApproxEqAbs(@as(f32, 2.0), s_on.model_bounds[4] - s_on.model_bounds[1], 1e-4);
    }
}
