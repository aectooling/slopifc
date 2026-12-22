//! Internal, borrowed views of semantic values in a record index and its edits.
const std = @import("std");
const entity = @import("../parser/entity_instance.zig");
const lazy = @import("../parser/lazy_value.zig");
const tokenizer = @import("../parser/step_tokenizer.zig");
const ParseError = @import("../parser/error.zig").Error;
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
    records: struct { store: *const @import("../parser/record_store.zig").RecordStore, lookup: relations.IdLookup },

    pub inline fn count(self: Source) usize {
        return switch (self) {
            .overlay => |o| o.slots,
            .records => |r| r.store.count(),
        };
    }
    pub inline fn id(self: Source, row_index: u32) u64 {
        return switch (self) {
            .overlay => |o| o.idFn(o.context, row_index),
            .records => |r| r.store.idAt(row_index).?,
        };
    }
    pub inline fn row(self: Source, express_id: u64) ?u32 {
        const result = switch (self) {
            .overlay => |o| o.lookup.rowForExpressId(express_id),
            .records => |r| r.lookup.rowForExpressId(express_id),
        };
        const index = result orelse return null;
        return if (index < self.count()) index else null;
    }
    pub inline fn typeId(self: Source, row_index: u32) ?u16 {
        return switch (self) {
            .overlay => |o| o.typeFn(o.context, row_index),
            .records => |r| r.store.typeIdAt(row_index),
        };
    }
    /// The type name of a record whose type is not in the schema.
    pub fn opaqueTypeName(self: Source, row_index: u32) ?[]const u8 {
        return switch (self) {
            .overlay => |o| o.store.opaqueTypeName(o.typeFn(o.context, row_index) orelse return null),
            .records => |r| r.store.opaqueTypeName(r.store.typeIdAt(row_index) orelse return null),
        };
    }
    pub fn isComplex(self: Source, row_index: u32) bool {
        return if (self.opaqueTypeName(row_index)) |name| name.len == 0 else false;
    }
    pub inline fn attribute(self: Source, row_index: u32, index: u16) ?Value {
        return switch (self) {
            .overlay => |o| .{ .raw = lazy.scan(o.attrFn(o.context, row_index, index) orelse return null) orelse return null },
            .records => |r| .{ .raw = lazy.scan(r.store.attrAt(row_index, index) orelse return null) orelse return null },
        };
    }
};

pub const Value = struct {
    raw: lazy.Value,

    pub inline fn kind(self: Value) lazy.Kind {
        return self.raw.kind;
    }
    pub inline fn ref(self: Value) ?u64 {
        return if (self.raw.kind == .ref) self.raw.ref else null;
    }
    pub inline fn typeName(self: Value) ?[]const u8 {
        // lazy.scan already validates the keyword/opening token and strips
        // head trivia; reuse that result rather than tokenize it twice.
        return if (self.raw.kind == .typed) self.raw.payload else null;
    }
    pub inline fn children(self: Value) ParseError!Children {
        if (self.kind() != .list and self.kind() != .typed) return error.MalformedToken;
        return .{ .elements = lazy.ElementIterator.init(self.raw.inner) };
    }
    pub inline fn refs(self: Value) ParseError!Refs {
        if (self.kind() != .list) return error.MalformedToken;
        return self.raw.refs();
    }

    /// Every slice is copied. Requires an arena: partially copied children are
    /// reclaimed with it on error.
    pub fn copy(self: Value, allocator: std.mem.Allocator, depth: usize) ParseError!entity.ArgumentValue {
        if (depth > entity.max_aggregate_nesting) return error.NestingLimit;
        const v = self.raw;
        if (v.kind == .list or v.kind == .typed) {
            var values: std.ArrayListUnmanaged(entity.Argument) = .empty;
            defer values.deinit(allocator);
            var it = try self.children();
            while (try it.next()) |child| try values.append(allocator, .{ .value = try child.copy(allocator, depth + 1) });
            const owned = try values.toOwnedSlice(allocator);
            return if (v.kind == .list) .{ .list = owned } else .{ .typed_wrapper = .{
                .name = try allocator.dupe(u8, v.payload),
                .inner = owned,
            } };
        }
        var tokens = tokenizer.LazyTokenizer.init(v.text);
        _ = try tokens.next();
        if (try tokens.next() != .eof) return error.MalformedToken;
        return switch (v.kind) {
            .omitted => .omitted,
            .derived => .derived,
            .integer => .{ .integer = v.integer },
            .real => .{ .real = v.real },
            .ref => .{ .ref_ = v.ref },
            .enum_ => .{ .enum_ = try allocator.dupe(u8, v.text) },
            .string => blk: {
                const buffer = try allocator.alloc(u8, v.payload.len);
                break :blk .{ .string = try @import("../parser/step_string.zig").decodeStringPayloadStrict(v.payload, buffer) };
            },
            .binary => .{ .binary = try @import("../parser/step_binary.zig").decode(allocator, v.text) },
            .list, .typed => unreachable,
        };
    }
};

pub const Children = struct {
    elements: lazy.ElementIterator,
    saw_value: bool = false,

    pub inline fn next(self: *Children) ParseError!?Value {
        const text = (try self.elements.nextChecked()) orelse return null;
        if (lazy.scan(text)) |value| {
            self.saw_value = true;
            return .{ .raw = value };
        }
        var tokens = tokenizer.LazyTokenizer.init(text);
        if (try tokens.next() == .eof) {
            if (!self.saw_value and self.elements.done) return null;
        }
        return error.MalformedToken;
    }
};

pub const Refs = lazy.RefIterator;
