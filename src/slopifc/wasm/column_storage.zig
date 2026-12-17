//! Owned metadata columns shared by the model and projection builders.

const schema_metadata = @import("../schema/metadata.zig");
const abi_allocator = @import("memory.zig").abi_allocator;
const ColumnDescriptor = @import("types.zig").ColumnDescriptor;
const Span = @import("types.zig").Span;

pub const ColumnStorage = struct {
    name: []const u8,
    present: []u8,
    data: union(schema_metadata.AttributeKind) {
        unsupported: void,
        number: []f64,
        integer: []i64,
        ref: struct {
            express_ids: []u64,
            entity_indices: []u32,
        },
        utf8: struct {
            bytes: []u8,
            offsets: []u32,
        },
    },

    pub fn deinit(self: *ColumnStorage) void {
        abi_allocator.free(self.present);
        switch (self.data) {
            .unsupported => {},
            .number => |values| abi_allocator.free(values),
            .integer => |values| abi_allocator.free(values),
            .ref => |values| {
                abi_allocator.free(values.express_ids);
                abi_allocator.free(values.entity_indices);
            },
            .utf8 => |values| {
                abi_allocator.free(values.bytes);
                abi_allocator.free(values.offsets);
            },
        }
        self.* = undefined;
    }

    pub fn descriptor(self: *const ColumnStorage) ColumnDescriptor {
        var out = ColumnDescriptor{
            .kind = @backingInt(self.data),
            .name = Span.of(self.name),
            .present = Span.of(self.present),
        };
        switch (self.data) {
            .unsupported => unreachable,
            .number => |values| out.values = Span.ofSlice(f64, values),
            .integer => |values| out.values = Span.ofSlice(i64, values),
            .ref => |values| {
                out.values = Span.ofSlice(u64, values.express_ids);
                out.aux0 = Span.ofSlice(u32, values.entity_indices);
            },
            .utf8 => |values| {
                out.values = Span.of(values.bytes);
                out.aux0 = Span.ofSlice(u32, values.offsets);
            },
        }
        return out;
    }
};
