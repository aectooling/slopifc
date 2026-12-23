//! Property helper requests shared by the WASM and native edit adapters.
//! Each adapter decodes its own wire into these requests and owns the
//! transaction; this module only stages a batch and reports failure context.
const std = @import("std");
const wasm_sort = @import("../wasm_sort.zig");
const properties = @import("properties.zig");
const values = @import("value.zig");

pub const Value = values.Value;
pub const ValueRoute = properties.ValueRoute;

/// Exact source request context; cleared before batch-wide flush/commit work.
pub const Failure = struct {
    request_index: ?usize = null,
    property: ?u64 = null,
    property_set: ?u64 = null,
    received_kind: ?[]const u8 = null,
};

pub const ValueRequest = struct {
    products: []const u64,
    set: u64,
    /// Zero when `create_name` names a new property in `set`.
    property: u64 = 0,
    create_name: ?[]const u8 = null,
    value: Value,
    shared: bool = false,
    owner_history: properties.OwnerHistory = .omitted,
    value_type: ?[]const u8 = null,
};

/// Route rows in request product order, written before publication.
pub const Routes = struct {
    rows: []align(1) ValueRoute,
    written: usize = 0,
    seen: std.AutoHashMapUnmanaged(u64, void) = .empty,

    /// Every selected product appears exactly once across the batch.
    pub fn reserve(self: *Routes, a: std.mem.Allocator, products: []const u64) !void {
        if (products.len > self.rows.len -| self.written) return error.InvalidPropertyRequest;
        for (products) |id| {
            const entry = try self.seen.getOrPut(a, id);
            if (entry.found_existing) return error.DuplicateProduct;
        }
    }
    pub fn complete(self: *const Routes) !void {
        if (self.written != self.rows.len) return error.InvalidPropertyRequest;
    }
};

pub fn receivedKind(value: Value) []const u8 {
    return @tagName(value);
}

/// Stage one value edit. `failure.request_index` must already identify it.
pub fn editValue(batch: *properties.Batch, request: ValueRequest, routes: ?*Routes, failure: *Failure, scratch: std.mem.Allocator) !u64 {
    failure.property_set = request.set;
    failure.property = if (request.create_name != null) null else request.property;
    failure.received_kind = receivedKind(request.value);
    if (routes) |output| try output.reserve(scratch, request.products);
    const route_start = batch.value_results.items.len;
    const result = try batch.editValue(.{
        .products = request.products,
        .set = request.set,
        .property = request.property,
        .create_name = request.create_name,
        .value = request.value,
        .scope = if (request.shared) .shared_definition else .products,
        .owner_history = request.owner_history,
        .value_type = request.value_type,
    });
    if (routes) |output| {
        // Only core-produced routes are returned. Order them to match this
        // request before publication; any failure still aborts the batch.
        const produced = batch.value_results.items[route_start..];
        if (produced.len != request.products.len) return error.InvalidPropertyGraph;
        // Products are unique within the request; share the runtime-width sorter on wasm32.
        wasm_sort.sortUnstable(ValueRoute, produced, {}, struct {
            fn less(_: void, lhs: ValueRoute, rhs: ValueRoute) bool {
                return lhs.product < rhs.product;
            }
        }.less);
        for (request.products) |id| {
            var low: usize = 0;
            var high = produced.len;
            while (low < high) {
                const mid = low + (high - low) / 2;
                if (produced[mid].product < id) low = mid + 1 else high = mid;
            }
            if (low == produced.len or produced[low].product != id) return error.InvalidPropertyGraph;
            output.rows[output.written] = produced[low];
            output.written += 1;
        }
    }
    return result;
}

/// Stage a new occurrence set. A per-property failure reports its index and
/// an unpublished property ID of zero.
pub fn addSet(batch: *properties.Batch, kind: properties.SetKind, products: []const u64, name: []const u8, props: []const properties.Property, history: properties.OwnerHistory, failure: *Failure) !u64 {
    return batch.addDefinition(kind, products, name, props, history) catch |err| {
        failure.request_index = batch.property_request_index;
        if (batch.property_request_index) |index| {
            failure.property = 0;
            const value = props[index].value;
            failure.received_kind = if (value == .typed) @tagName(value.typed.value.*) else @tagName(value);
        }
        return err;
    };
}

/// Batch-wide flush. Failures are not blamed on the last request.
pub fn finish(batch: *properties.Batch, routes: ?*Routes, failure: *Failure) !void {
    failure.* = .{};
    if (routes) |output| try output.complete();
    try batch.flush();
}
