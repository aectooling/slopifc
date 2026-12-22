//! Internal, borrowed views of semantic values in eager and compact files.
const std = @import("std");
const entity = @import("../parser/entity_instance.zig");
const lazy = @import("../parser/lazy_value.zig");
const tokenizer = @import("../parser/step_tokenizer.zig");
const ParseError = @import("../parser/error.zig").Error;
const Schema = @import("../schema/metadata.zig").Schema;
const relations = @import("relation_index.zig");

/// Borrowed facade for edited STEP bodies. count is a slot bound; inactive
/// rows return no type/attribute and cannot resolve through lookup.
pub const OverlaySource = struct {
    context: *const anyopaque,
    slots: usize,
    lookup: relations.IdLookup,
    idFn: *const fn (*const anyopaque, u32) u64,
    typeFn: *const fn (*const anyopaque, u32) ?u16,
    attrFn: *const fn (*const anyopaque, u32, u16) ?[]const u8,
    /// Names the types outside the schema; edits cannot add one.
    store: *const @import("../parser/record_store.zig").RecordStore,
};

pub const Source = union(enum) {
    overlay: *const OverlaySource,
    file: *const @import("../parser/ifc_file.zig").IfcFile,
    records: struct { store: *const @import("../parser/record_store.zig").RecordStore, lookup: relations.IdLookup },

    pub inline fn count(self: Source) usize {
        return switch (self) {
            .overlay => |o| o.slots,
            .file => |f| f.instanceCount(),
            .records => |r| r.store.count(),
        };
    }
    pub inline fn id(self: Source, row_index: u32) u64 {
        return switch (self) {
            .overlay => |o| o.idFn(o.context, row_index),
            .file => |f| f.ids.items[row_index],
            .records => |r| r.store.idAt(row_index).?,
        };
    }
    pub inline fn row(self: Source, express_id: u64) ?u32 {
        const result = switch (self) {
            .overlay => |o| o.lookup.rowForExpressId(express_id),
            .file => |f| f.rowById(express_id),
            .records => |r| r.lookup.rowForExpressId(express_id),
        };
        const index = result orelse return null;
        return if (index < self.count()) index else null;
    }
    pub inline fn typeId(self: Source, schema: Schema, row_index: u32) ?u16 {
        return switch (self) {
            .overlay => |o| o.typeFn(o.context, row_index),
            .file => |f| schema.entityIndex(f.instanceAt(row_index).type_name),
            .records => |r| r.store.typeIdAt(row_index),
        };
    }
    /// The type name of a record whose type is not in the schema.
    pub fn opaqueTypeName(self: Source, row_index: u32) ?[]const u8 {
        return switch (self) {
            .overlay => |o| o.store.opaqueTypeName(o.typeFn(o.context, row_index) orelse return null),
            .file => |f| f.types.name(f.typeIdAt(row_index)),
            .records => |r| r.store.opaqueTypeName(r.store.typeIdAt(row_index) orelse return null),
        };
    }
    pub inline fn attribute(self: Source, row_index: u32, index: u16) ?Value {
        return switch (self) {
            .overlay => |o| .{ .raw = lazy.scan(o.attrFn(o.context, row_index, index) orelse return null) orelse return null },
            .file => |f| if (f.instanceAt(row_index).valueAt(index)) |v| .{ .eager = v } else null,
            .records => |r| .{ .raw = lazy.scan(r.store.attrAt(row_index, index) orelse return null) orelse return null },
        };
    }
};

pub const Value = union(enum) {
    eager: entity.ArgumentValue,
    raw: lazy.Value,

    pub inline fn kind(self: Value) lazy.Kind {
        return switch (self) {
            .raw => |v| v.kind,
            .eager => |v| switch (v) {
                .omitted => .omitted,
                .derived => .derived,
                .integer => .integer,
                .real => .real,
                .string => .string,
                .enum_ => .enum_,
                .ref_ => .ref,
                .list => .list,
                .typed_wrapper => .typed,
                .binary => .binary,
            },
        };
    }
    pub inline fn ref(self: Value) ?u64 {
        return switch (self) {
            .eager => |v| v.asRef(),
            .raw => |v| if (v.kind == .ref) v.ref else null,
        };
    }
    pub inline fn typeName(self: Value) ?[]const u8 {
        return switch (self) {
            .eager => |v| if (v == .typed_wrapper) v.typed_wrapper.name else null,
            // lazy.scan already validates the keyword/opening token and strips
            // head trivia; reuse that result rather than tokenize it twice.
            .raw => |v| if (v.kind == .typed) v.payload else null,
        };
    }
    pub inline fn children(self: Value) ParseError!Children {
        if (self.kind() != .list and self.kind() != .typed) return error.MalformedToken;
        return switch (self) {
            .eager => |v| .{ .eager = if (v == .list) v.list else v.typed_wrapper.inner },
            .raw => |v| .{ .raw = .{ .elements = lazy.ElementIterator.init(v.inner) } },
        };
    }
    pub inline fn refs(self: Value) ParseError!Refs {
        if (self.kind() != .list) return error.MalformedToken;
        return switch (self) {
            .eager => |v| .{ .eager = v.list },
            .raw => |v| .{ .raw = try v.refs() },
        };
    }

    /// Every slice is copied, including strings which the eager parser borrows.
    /// Requires an arena: partially copied children are reclaimed with it on error.
    pub fn copy(self: Value, allocator: std.mem.Allocator, depth: usize) ParseError!entity.ArgumentValue {
        if (depth > entity.max_aggregate_nesting) return error.NestingLimit;
        if (self.kind() == .list or self.kind() == .typed) {
            var values: std.ArrayListUnmanaged(entity.Argument) = .empty;
            defer values.deinit(allocator);
            var it = try self.children();
            while (try it.next()) |child| try values.append(allocator, .{ .value = try child.copy(allocator, depth + 1) });
            const owned = try values.toOwnedSlice(allocator);
            return if (self.kind() == .list) .{ .list = owned } else .{ .typed_wrapper = .{
                .name = try allocator.dupe(u8, self.typeName() orelse return error.MalformedToken),
                .inner = owned,
            } };
        }
        return switch (self) {
            .eager => |v| switch (v) {
                .string => |s| .{ .string = try allocator.dupe(u8, s) },
                .enum_ => |s| .{ .enum_ = try allocator.dupe(u8, s) },
                .binary => |b| .{ .binary = .{ .data = try allocator.dupe(u8, b.data), .bit_length = b.bit_length } },
                else => v,
            },
            .raw => |v| scalar: {
                var tokens = tokenizer.LazyTokenizer.init(v.text);
                _ = try tokens.next();
                if (try tokens.next() != .eof) return error.MalformedToken;
                break :scalar switch (v.kind) {
                    .omitted => .omitted,
                    .derived => .derived,
                    .integer => .{ .integer = v.integer },
                    .real => .{ .real = v.real },
                    .ref => .{ .ref_ = self.ref() orelse return error.MalformedToken },
                    .enum_ => .{ .enum_ = try allocator.dupe(u8, v.text) },
                    .string => blk: {
                        const buffer = try allocator.alloc(u8, v.payload.len);
                        break :blk .{ .string = try @import("../parser/step_string.zig").decodeStringPayloadStrict(v.payload, buffer) };
                    },
                    .binary => .{ .binary = try @import("../parser/step_binary.zig").decode(allocator, v.text) },
                    .list, .typed => unreachable,
                };
            },
        };
    }
};

pub const Children = union(enum) {
    eager: []const entity.Argument,
    raw: struct { elements: lazy.ElementIterator, saw_value: bool = false },
    pub inline fn next(self: *Children) ParseError!?Value {
        return switch (self.*) {
            .eager => |values| blk: {
                if (values.len == 0) break :blk null;
                self.eager = values[1..];
                break :blk .{ .eager = values[0].value };
            },
            .raw => |*it| blk: {
                const text = (try it.elements.nextChecked()) orelse return null;
                if (lazy.scan(text)) |value| {
                    it.saw_value = true;
                    break :blk .{ .raw = value };
                }
                var tokens = tokenizer.LazyTokenizer.init(text);
                if (try tokens.next() == .eof) {
                    if (!it.saw_value and it.elements.done) break :blk null;
                }
                return error.MalformedToken;
            },
        };
    }
};

pub const Refs = union(enum) {
    eager: []const entity.Argument,
    raw: lazy.RefIterator,
    pub inline fn next(self: *Refs) ParseError!?u64 {
        return switch (self.*) {
            .eager => |values| blk: {
                if (values.len == 0) break :blk null;
                self.eager = values[1..];
                break :blk values[0].value.asRef() orelse error.MalformedToken;
            },
            .raw => |*it| it.next(),
        };
    }
};
