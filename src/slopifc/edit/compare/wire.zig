//! Compare v1 binary request and page shapes shared by every transport:
//! the WASM worker (`wasm/compare_exports.zig`, M7 C1b) and the native C ABI
//! (`compare_views`, M7 C3). The byte layouts are part of the contract; each
//! transport wraps them (the WASM `RequestV1` appends its two 16-byte
//! endpoints at 112, the C request appends its display names).
//!
//! | Struct | Bytes |
//! | --- | --- |
//! | `RequestV1` | 112 |
//! | `PageRequestV1` | 56 |
//! | Page cursor (`Result.Cursor`) | 64, written in page JSON as 128 hex digits |
const std = @import("std");
const types = @import("types.zig");
const engine = @import("engine.zig");
const result = @import("result.zig");

pub const contract_version: u32 = 1;

pub const flag_tolerance: u32 = 1 << 0;
pub const flag_fast_path_off: u32 = 1 << 1;
/// Transport-specific: the WASM worker polls its host for cancellation. The
/// C ABI keeps bit 2 reserved and refuses it.
pub const flag_host_poll: u32 = 1 << 2;
pub const flag_head: u32 = 1 << 3;
pub const flag_group_same_change: u32 = 1 << 4;
pub const categories_default: u32 = std.math.maxInt(u32);

/// The request fields every transport shares, bytes 0–111. Limit fields of
/// zero select the C1a default (`types.Limits`); `work`, `roots` and
/// `scratch_limit_bytes` zero are unbounded. `size` is the size of the
/// transport's whole request, which embeds this prefix first.
pub const RequestV1 = extern struct {
    version: u32 = contract_version,
    size: u32 = 0,
    /// 0 semantic, 1 guid_only.
    mode: u32 = 0,
    /// Bit i is `types.Category` i; all ones selects the mode default.
    categories: u32 = categories_default,
    flags: u32 = 0,
    reserved: u32 = 0,
    tolerance_metres: f64 = 0,
    work: u64 = 0,
    tolerance_visits: u64 = 0,
    tolerance_payload_bytes: u64 = 0,
    roots: u64 = 0,
    walk_rows: u64 = 0,
    cancel_at_work: u64 = 0,
    /// Cap on every byte the job requests, the result included. A refusal
    /// is `CapacityExceeded` with nothing retained.
    scratch_limit_bytes: u64 = 0,
    memo_entries: u32 = 0,
    issues: u32 = 0,
    depth: u32 = 0,
    page_rows: u32 = 0,
    preview_bytes: u32 = 0,
    walk_passes: u32 = 0,
};

/// One page request (`Result.page`).
pub const PageRequestV1 = extern struct {
    version: u32 = contract_version,
    size: u32 = @sizeOf(PageRequestV1),
    /// 1 entries, 2 products, 3 groups.
    kind: u32 = 1,
    /// 0 is the result's page size; at most `types.max_page_rows`.
    rows: u32 = 0,
    /// -1 is no filter.
    section: i32 = -1,
    entry_kind: i32 = -1,
    product: i64 = -1,
    side: i32 = -1,
    status: i32 = -1,
    category: i32 = -1,
    reserved: u32 = 0,
    id: u64 = 0,
};

pub const cursor_bytes: usize = @sizeOf(result.Result.Cursor);
pub const cursor_hex_digits: usize = cursor_bytes * 2;

comptime {
    std.debug.assert(@sizeOf(RequestV1) == 112);
    std.debug.assert(@offsetOf(RequestV1, "tolerance_metres") == 24);
    std.debug.assert(@offsetOf(RequestV1, "work") == 32);
    std.debug.assert(@offsetOf(RequestV1, "scratch_limit_bytes") == 80);
    std.debug.assert(@offsetOf(RequestV1, "memo_entries") == 88);
    std.debug.assert(@offsetOf(RequestV1, "walk_passes") == 108);
    std.debug.assert(@sizeOf(PageRequestV1) == 56);
    std.debug.assert(@offsetOf(PageRequestV1, "product") == 24);
    std.debug.assert(@offsetOf(PageRequestV1, "id") == 48);
    std.debug.assert(cursor_bytes == 64);
}

pub const Error = error{ UnsupportedVersion, InvalidArgument };

pub fn limits(p: RequestV1) types.Limits {
    const d: types.Limits = .{};
    return .{
        .work = p.work,
        .memo_entries = if (p.memo_entries == 0) d.memo_entries else p.memo_entries,
        .issues = if (p.issues == 0) d.issues else p.issues,
        .tolerance_visits = p.tolerance_visits,
        .tolerance_payload_bytes = p.tolerance_payload_bytes,
        .depth = if (p.depth == 0) d.depth else p.depth,
        .page_rows = if (p.page_rows == 0) d.page_rows else p.page_rows,
        .preview_bytes = if (p.preview_bytes == 0) d.preview_bytes else p.preview_bytes,
        .roots = p.roots,
        .walk_rows = if (p.walk_rows == 0) d.walk_rows else p.walk_rows,
        .walk_passes = if (p.walk_passes == 0) d.walk_passes else p.walk_passes,
    };
}

pub fn categories(bits: u32) Error!?types.Categories {
    if (bits == categories_default) return null;
    if (bits >> types.Category.count != 0) return error.InvalidArgument;
    var set: types.Categories = .empty;
    inline for (comptime std.enums.values(types.Category)) |c| {
        if (bits & (@as(u32, 1) << @backingInt(c)) != 0) set.insert(c);
    }
    return set;
}

/// Validate a prefix carried in a request of `carrier_size` bytes and decode
/// it into an engine request (no clock, poll or cancellation token: those
/// are the transport's). `allowed_flags` names the flag bits the transport
/// accepts.
pub fn request(p: RequestV1, carrier_size: u32, allowed_flags: u32) Error!engine.Request {
    if (p.version != contract_version or p.size != carrier_size) return error.UnsupportedVersion;
    if (p.mode > 1 or p.reserved != 0 or p.flags & ~allowed_flags != 0) return error.InvalidArgument;
    return .{
        .mode = if (p.mode == 1) .guid_only else .semantic,
        .categories = try categories(p.categories),
        .geometry_tolerance_metres = if (p.flags & flag_tolerance != 0) p.tolerance_metres else null,
        .limits = limits(p),
        .fast_path = if (p.flags & flag_fast_path_off != 0) .off else .auto,
        .head = p.flags & flag_head != 0,
        .group = if (p.flags & flag_group_same_change != 0) .same_change else .none,
        .cancel_at_work = p.cancel_at_work,
    };
}

fn optionalEnum(comptime E: type, value: i32) Error!?E {
    if (value < 0) return null;
    if (value >= std.enums.values(E).len) return error.InvalidArgument;
    return @fromBackingInt(@intCast(value));
}

pub const Page = struct { kind: result.Result.PageKind, filter: result.Result.Filter, rows: u32 };

pub fn page(p: PageRequestV1) Error!Page {
    if (p.version != contract_version or p.size != @sizeOf(PageRequestV1) or p.reserved != 0) return error.InvalidArgument;
    if (p.section < -1 or p.entry_kind < -1 or p.product < -1 or p.side < -1 or
        p.status < -1 or p.category < -1) return error.InvalidArgument;
    if (p.id != 0 and p.side == -1) return error.InvalidArgument;
    const kind: result.Result.PageKind = switch (p.kind) {
        1 => .entries,
        2 => .products,
        3 => .groups,
        else => return error.InvalidArgument,
    };
    return .{ .kind = kind, .rows = p.rows, .filter = .{
        .section = try optionalEnum(types.Section, p.section),
        .kind = try optionalEnum(types.Kind, p.entry_kind),
        .product = if (p.product < 0) null else std.math.cast(u32, p.product) orelse return error.InvalidArgument,
        .side = try optionalEnum(types.Side, p.side),
        .id = p.id,
        .status = try optionalEnum(types.ProductStatus, p.status),
        .category = try optionalEnum(types.Category, p.category),
    } };
}
