//! A file opened through the C ABI: the source text, its compact index, and
//! what later calls derive from them.
//!
//! Opening indexes the records and parses no attribute values. A read parses
//! the value it returns from the source text, so a malformed value is an error
//! of the read that meets it, not of the open.
//!
//! Threads. Everything set by `open` is immutable. The GlobalId map and the
//! geometry projection are built by the first caller that needs them, under
//! `mutex`, and are read without a lock once published. A failed build
//! publishes nothing, so the next caller tries again. Decoded text has its own
//! short lock. The marks of a long list are built without a lock by the first
//! read that goes far into it.
const std = @import("std");
const builtin = @import("builtin");
const record_store = @import("parser/record_store.zig");
const parse_error = @import("parser/error.zig");
const step_binary = @import("parser/step_binary.zig");
const step_string = @import("parser/step_string.zig");
const step_tokenizer = @import("parser/step_tokenizer.zig");
const IfcFile = @import("parser/ifc_file.zig").IfcFile;
const Schema = @import("schema/metadata.zig").Schema;
const relations = @import("semantic/relation_index.zig");
const semantic = @import("semantic/reader.zig");
const property_table = @import("semantic/property_table.zig");
const table_values = @import("semantic/table_values.zig");
const RecordStore = record_store.RecordStore;
const Tokenizer = step_tokenizer.Tokenizer;

pub const Error = parse_error.Error;

/// The repository's blocking lock for plain threads.
const io = std.Io.Threaded.global_single_threaded.io();

/// One attribute value or list element. Text lives as long as the file.
pub const Value = union(enum) {
    omitted,
    derived,
    integer: i64,
    real: f64,
    string: []const u8,
    /// Without its dots.
    enum_: []const u8,
    ref_: u64,
    binary: step_binary.Binary,
    list: List,
    typed_wrapper: struct { name: []const u8, inner: List },
};

/// A parenthesized list in the source, named by the offset after its `(`.
pub const List = struct {
    start: u32,
    kind: enum { attributes, aggregate } = .aggregate,
};

const no_row = std.math.maxInt(u32);

pub const NativeFile = struct {
    allocator: std.mem.Allocator,
    store: RecordStore,
    /// Null when this build has no tables for the declared schema.
    schema: ?Schema,
    names: std.heap.ArenaAllocator,
    /// First spelling in the file, by type ID. Complex instances have "".
    type_names: []const [:0]const u8,
    rows: union(enum) { dense: []u32, sparse: std.AutoHashMapUnmanaged(u64, u32) },
    /// Row numbers grouped by type, in source order within a type.
    type_rows: []u32,
    /// `type_rows` of type `t` is `type_starts[t]..type_starts[t + 1]`.
    type_starts: []u32,
    mutex: std.Io.Mutex = .init,
    guids: std.atomic.Value(?*Guids) = .init(null),
    projection: std.atomic.Value(?*IfcFile) = .init(null),
    property_index: std.atomic.Value(?*property_table.Index) = .init(null),
    text: DecodedText,
    /// Chains of `Marks`, by the source page a list starts on.
    long_lists: []std.atomic.Value(?*Marks),

    /// Copies `bytes`.
    pub fn openBytes(allocator: std.mem.Allocator, bytes: []const u8) Error!*NativeFile {
        return openBytesWithDetail(allocator, bytes, null);
    }

    pub fn openBytesWithDetail(allocator: std.mem.Allocator, bytes: []const u8, detail: ?*record_store.OpenErrorDetail) Error!*NativeFile {
        return openOwnedWithDetail(allocator, try allocator.dupe(u8, bytes), detail);
    }

    /// Takes `source`, on failure too.
    pub fn openOwned(allocator: std.mem.Allocator, source: []u8) Error!*NativeFile {
        return openOwnedWithDetail(allocator, source, null);
    }

    pub fn openOwnedWithDetail(allocator: std.mem.Allocator, source: []u8, detail: ?*record_store.OpenErrorDetail) Error!*NativeFile {
        const self = allocator.create(NativeFile) catch |err| {
            allocator.free(source);
            return err;
        };
        errdefer allocator.destroy(self);
        // Offsets are 32 bits wide.
        if (source.len > std.math.maxInt(u32)) {
            allocator.free(source);
            return error.FileTooBig;
        }
        var store = RecordStore.initReaderWithDetail(allocator, source, detail) catch |err| return openError(err);
        errdefer store.deinit();
        const schema = Schema.forName(store.schema());
        var names: std.heap.ArenaAllocator = .init(allocator);
        errdefer names.deinit();
        const type_names = try store.bindReaderTypes(if (schema) |*s| .{
            .context = s,
            .entityIndex = schemaTypeByName,
            .entityCount = s.entityCount(),
            .entityName = schemaTypeName,
        } else null, names.allocator());

        const count = store.count();
        if (count >= no_row) return error.ResourceLimit;
        const type_starts = try allocator.alloc(u32, type_names.len + 1);
        errdefer allocator.free(type_starts);
        const type_rows = try allocator.alloc(u32, count);
        errdefer allocator.free(type_rows);
        groupByType(&store, type_starts, type_rows);
        const long_lists = try allocator.alloc(std.atomic.Value(?*Marks), (source.len >> Marks.page_bits) + 1);
        errdefer allocator.free(long_lists);
        @memset(long_lists, .init(null));

        self.* = .{
            .allocator = allocator,
            .store = store,
            .schema = schema,
            .names = names,
            .type_names = type_names,
            .rows = undefined,
            .type_rows = type_rows,
            .type_starts = type_starts,
            .long_lists = long_lists,
            .text = .{ .arena = .init(allocator) },
        };
        // A table costs less than a hash map up to about three slots an entity.
        const dense_limit = @as(u64, count) * 3;
        if (store.max_express_id <= dense_limit) {
            const table = try allocator.alloc(u32, @as(usize, @intCast(store.max_express_id)) + 1);
            errdefer allocator.free(table);
            @memset(table, no_row);
            for (0..count) |row| {
                const slot = &table[@intCast(store.express_ids.at(row))];
                if (slot.* != no_row) return store.duplicate(detail, row);
                slot.* = @intCast(row);
            }
            self.rows = .{ .dense = table };
        } else {
            var map: std.AutoHashMapUnmanaged(u64, u32) = .empty;
            errdefer map.deinit(allocator);
            try map.ensureTotalCapacity(allocator, @intCast(count));
            for (0..count) |row| {
                const entry = map.getOrPutAssumeCapacity(store.express_ids.at(row));
                if (entry.found_existing) return store.duplicate(detail, row);
                entry.value_ptr.* = @intCast(row);
            }
            self.rows = .{ .sparse = map };
        }
        return self;
    }

    /// No other call may use the file any more.
    pub fn close(self: *NativeFile) void {
        const allocator = self.allocator;
        if (self.projection.load(.acquire)) |file| {
            file.deinit();
            allocator.destroy(file);
        }
        if (self.guids.load(.acquire)) |guids| guids.destroy(allocator);
        if (self.property_index.load(.acquire)) |idx| {
            idx.deinit();
            allocator.destroy(idx);
        }
        self.text.deinit(allocator);
        for (self.long_lists) |*chain| {
            var next = chain.load(.acquire);
            while (next) |marks| {
                next = marks.next;
                marks.destroy(allocator);
            }
        }
        allocator.free(self.long_lists);
        switch (self.rows) {
            .dense => |table| allocator.free(table),
            .sparse => |*map| map.deinit(allocator),
        }
        allocator.free(self.type_rows);
        allocator.free(self.type_starts);
        self.store.deinit();
        self.names.deinit();
        allocator.destroy(self);
    }

    fn groupByType(store: *const RecordStore, starts: []u32, rows: []u32) void {
        var total: u32 = 0;
        for (store.type_counts, starts[0..store.type_counts.len]) |count, *start| {
            start.* = total;
            total += count;
        }
        for (store.type_ids, 0..) |type_id, row| {
            rows[starts[type_id]] = @intCast(row);
            starts[type_id] += 1;
        }
        // Each start has moved to its type's end, the start of the next one.
        std.mem.copyBackwards(u32, starts[1..], starts[0 .. starts.len - 1]);
        starts[0] = 0;
    }

    // Records and types

    pub fn rowById(self: *const NativeFile, id: u64) ?u32 {
        switch (self.rows) {
            .dense => |table| {
                if (id >= table.len) return null;
                const row = table[@intCast(id)];
                return if (row == no_row) null else row;
            },
            .sparse => |*map| return map.get(id),
        }
    }

    /// `rowById` for readers that take a record index.
    pub fn idLookup(self: *const NativeFile) relations.IdLookup {
        return .{ .context = self, .rowForExpressIdFn = lookupRow };
    }

    /// The records as the semantic queries and tables read them.
    pub fn records(self: *const NativeFile) semantic.Source {
        return .{ .records = .{ .store = &self.store, .lookup = self.idLookup() } };
    }

    fn lookupRow(context: *const anyopaque, id: u64) ?u32 {
        const self: *const NativeFile = @ptrCast(@alignCast(context));
        return self.rowById(id);
    }

    pub fn typeName(self: *const NativeFile, row: u32) [:0]const u8 {
        return self.type_names[self.store.type_ids[row]];
    }

    /// Null for a type outside the schema and for a schema without tables.
    pub fn schemaType(self: *const NativeFile, row: u32) ?u16 {
        const type_id = self.store.type_ids[row];
        return if (type_id < self.store.schemaTypeCapacity()) type_id else null;
    }

    /// Matches any case. Null when no entity has this type.
    pub fn typeByName(self: *const NativeFile, name: []const u8) ?u16 {
        if (self.schema) |s| if (s.entityIndex(name)) |type_id| return type_id;
        return self.store.opaqueTypeIndex(name);
    }

    pub fn rowsOfType(self: *const NativeFile, type_id: u16) []const u32 {
        return self.type_rows[self.type_starts[type_id]..self.type_starts[type_id + 1]];
    }

    // Values

    /// Offset after the `(` that opens the record's attributes or, for a
    /// complex instance, its parts.
    pub fn bodyStart(self: *const NativeFile, row: u32) u32 {
        const start = self.store.record_starts[row];
        const record = self.store.source[start..self.store.record_starts[row + 1]];
        // Open refused a record without `(`.
        return start + @as(u32, @intCast(record_store.argumentListStart(record).?));
    }

    /// Null for a complex instance, whose parts have no common numbering.
    pub fn attributes(self: *const NativeFile, row: u32) ?List {
        if (self.typeName(row).len == 0) return null;
        return .{ .start = self.bodyStart(row), .kind = .attributes };
    }

    pub fn attributeCount(self: *const NativeFile, row: u32) Error!u32 {
        return self.length(self.attributes(row) orelse return 0);
    }

    pub fn attribute(self: *NativeFile, row: u32, index: u64) Error!?Value {
        return self.child(self.attributes(row) orelse return null, index);
    }

    /// Element `index`, or null past the end.
    pub fn child(self: *NativeFile, list: List, index: u64) Error!?Value {
        const start = try self.element(list, index) orelse return null;
        return (try self.parse(start)).value;
    }

    pub fn length(self: *const NativeFile, list: List) Error!u32 {
        return (try self.locate(list, no_element)).index;
    }

    /// Offset of element `index`.
    fn element(self: *const NativeFile, list: List, index: u64) Error!?u32 {
        return (try self.locate(list, @intCast(@min(index, no_element)))).start;
    }

    /// More than a source with 32-bit offsets can hold in one list.
    const no_element = std.math.maxInt(u32);

    /// Element `index`, or the end of a shorter list. Costs the same for every
    /// order of reading: a walk over `near` bytes at most, and once for each
    /// long list a walk over all of it.
    fn locate(self: *const NativeFile, list: List, index: u32) Error!struct { index: u32, start: ?u32 } {
        const source = self.store.source;
        const marks = self.marksOf(list) orelse found: {
            var walk = try Walk.init(source, list);
            if (walk.start == null) return .{ .index = 0, .start = null };
            const passed = try walk.skip(index, Marks.near);
            if (passed == index or walk.start == null) return .{ .index = passed, .start = walk.start };
            break :found try self.markList(list);
        };
        if (index >= marks.count) {
            if (marks.failure) |err| return err;
            return .{ .index = marks.count, .start = null };
        }
        const mark = marks.before(index);
        var walk: Walk = .{ .source = source, .list = list, .start = mark.start };
        _ = try walk.skip(index - mark.index, source.len);
        return .{ .index = index, .start = walk.start };
    }

    fn marksOf(self: *const NativeFile, list: List) ?*const Marks {
        var next = self.long_lists[list.start >> Marks.page_bits].load(.acquire);
        while (next) |marks| : (next = marks.next) if (marks.list == list.start) return marks;
        return null;
    }

    fn markList(self: *const NativeFile, list: List) Error!*const Marks {
        const marks = try Marks.build(self.allocator, self.store.source, list);
        const chain = &self.long_lists[list.start >> Marks.page_bits];
        marks.next = chain.load(.acquire);
        while (chain.cmpxchgWeak(marks.next, marks, .acq_rel, .acquire)) |other| marks.next = other;
        // Another thread may have added the same list. Both stay: each is right.
        return marks;
    }

    /// The elements from `first` on.
    pub fn elements(self: *NativeFile, list: List, first: u64) Error!Elements {
        return .{ .file = self, .walk = .{ .source = self.store.source, .list = list, .start = try self.element(list, first) } };
    }

    pub const Elements = struct {
        file: *NativeFile,
        walk: Walk,

        pub fn next(self: *Elements) Error!?Value {
            const start = self.walk.start orelse return null;
            const parsed = try self.file.parse(start);
            if (parsed.end) |end| {
                try self.walk.after(end);
            } else {
                _ = try self.walk.skip(1, self.walk.source.len);
            }
            return parsed.value;
        }
    };

    /// `end` is the separator after a scalar. A list ends where its walk does.
    const Parsed = struct { value: Value, end: ?u32 = null };

    fn parse(self: *NativeFile, start: u32) Error!Parsed {
        const source = self.store.source;
        if (source[start] == '(') return .{ .value = .{ .list = .{ .start = start + 1 } } };
        var tokens = Tokenizer.init(source);
        tokens.pos = start;
        const value: Value = if (plainString(source, start)) |text| plain: {
            tokens.pos += text.len + 2;
            break :plain .{ .string = text };
        } else switch (try tokens.next()) {
            .omitted => .omitted,
            .asterisk => .derived,
            .integer => |raw| .{ .integer = step_tokenizer.parseI64Decimal(raw) orelse return error.ValueOutOfRange },
            .real => |raw| .{ .real = step_tokenizer.parseFiniteF64(raw) orelse return error.ValueOutOfRange },
            .ref_ => |raw| .{ .ref_ = step_tokenizer.parseU64Decimal(raw) orelse return error.ValueOutOfRange },
            .enum_ => |raw| .{ .enum_ = raw[1 .. raw.len - 1] },
            .string => |raw| .{ .string = try self.stringText(raw[1 .. raw.len - 1]) },
            .binary => |raw| .{ .binary = .{ .data = try self.text.binary(self, raw), .bit_length = try step_binary.inspect(raw) } },
            .l_paren => return .{ .value = .{ .list = .{ .start = @intCast(tokens.pos) } } },
            .keyword => |name| {
                if (step_tokenizer.isExchangeMarker(name) or try tokens.next() != .l_paren) return error.MalformedToken;
                return .{ .value = .{ .typed_wrapper = .{ .name = name, .inner = .{ .start = @intCast(tokens.pos) } } } };
            },
            else => return error.MalformedToken,
        };
        try tokens.skipTrivia();
        const separator = tokens.peek();
        if (separator != ')' and separator != ',') return error.MalformedToken;
        return .{ .value = value, .end = @intCast(tokens.pos) };
    }

    fn stringText(self: *NativeFile, payload: []const u8) Error![]const u8 {
        if (!step_string.needsDecoding(payload)) return payload;
        return self.text.string(self, payload);
    }

    // Built on first use

    /// The entity with this GlobalId. When several have it, the last one in the
    /// file. A GlobalId that is not 22 characters long is not indexed.
    pub fn rowByGuid(self: *NativeFile, guid: []const u8) Error!?u32 {
        if (guid.len != Guids.text_length) return null;
        const guids = try self.once(Guids, &self.guids, Guids.build);
        return guids.find(self, guid);
    }

    /// The parsed entities that geometry, analytic queries and clash metadata
    /// read. Points, faces and face sets stay in the source, but every value
    /// has been checked: `damage` lists the records that cannot be read.
    pub fn geometry(self: *NativeFile) Error!*IfcFile {
        return self.once(IfcFile, &self.projection, buildProjection);
    }

    /// Reusable product -> property-set assignment index, built lazily once.
    pub fn propertyIndex(self: *NativeFile, poll: table_values.Poll) property_table.Error!*const property_table.Index {
        if (self.property_index.load(.acquire)) |ready| return ready;
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.property_index.load(.monotonic)) |ready| return ready;
        const built = try self.allocator.create(property_table.Index);
        errdefer self.allocator.destroy(built);
        built.* = try property_table.Index.build(self.allocator, self.schema.?, self.records(), .{}, poll);
        self.property_index.store(built, .release);
        return built;
    }

    fn once(self: *NativeFile, comptime T: type, slot: *std.atomic.Value(?*T), comptime build: fn (*NativeFile) Error!*T) Error!*T {
        if (slot.load(.acquire)) |ready| return ready;
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (slot.load(.monotonic)) |ready| return ready;
        const built = try build(self);
        slot.store(built, .release);
        return built;
    }

    fn buildProjection(self: *NativeFile) Error!*IfcFile {
        const file = try self.allocator.create(IfcFile);
        errdefer self.allocator.destroy(file);
        file.* = .init(self.allocator, "<native>");
        errdefer file.deinit();
        try file.loadFromRecordStore(&self.store);
        return file;
    }

    /// The entity's GlobalId, or null when its type has none or it is no string.
    pub fn guidText(self: *NativeFile, row: u32) Error!?[]const u8 {
        const type_id = self.schemaType(row) orelse return null;
        if (!self.schema.?.hasGlobalId(type_id)) return null;
        const value = try self.attribute(row, 0) orelse return null;
        return if (value == .string) value.string else null;
    }
};

fn schemaTypeByName(context: *const anyopaque, name: []const u8) ?u16 {
    return @as(*const Schema, @ptrCast(@alignCast(context))).entityIndex(name);
}

fn schemaTypeName(context: *const anyopaque, type_id: u16) []const u8 {
    return @as(*const Schema, @ptrCast(@alignCast(context))).entityName(type_id);
}

fn openError(err: anyerror) Error {
    return switch (err) {
        error.OffsetOutOfRange => error.FileTooBig,
        error.TooManyTypes => error.ResourceLimit,
        else => |other| parser: {
            inline for (@typeInfo(Error).error_set.error_names.?) |name| if (other == @field(Error, name)) break :parser @field(Error, name);
            break :parser error.MalformedToken;
        },
    };
}

/// Steps through a list's elements without parsing them. Open checked every
/// string, binary and comment, so the walk only has to pass over them.
const Walk = struct {
    source: []const u8,
    list: List,
    /// Null after the last element.
    start: ?u32,

    fn init(source: []const u8, list: List) Error!Walk {
        var self: Walk = .{ .source = source, .list = list, .start = list.start };
        switch (source[list.start]) {
            ')', '/', 0...' ' => {},
            else => return self, // The first byte of an element.
        }
        var tokens = Tokenizer.init(source);
        tokens.pos = list.start;
        try tokens.skipTrivia();
        if (source[tokens.pos] == ')') try self.close(tokens.pos);
        return self;
    }

    /// Move `n` elements on, or to the end, where `start` is null, and return how
    /// many were passed. Gives up after about `limit` bytes: then fewer were
    /// passed and `start` is of no use.
    fn skip(self: *Walk, n: u32, limit: usize) Error!u32 {
        if (n == 0) return 0;
        var passed: u32 = 0;
        var pos: usize = self.start.?;
        const stop = pos + limit;
        var depth: usize = 0;
        var quote: u8 = 0;
        blocks: while (pos < self.source.len) {
            const block = blockAt(self.source[pos..]);
            var marks = markers(block);
            // Most blocks of a long list hold nothing but commas to count.
            if (depth == 0 and quote == 0 and marks == maskOf(block == @as(Block, @splat(',')))) {
                const commas = @popCount(marks);
                if (passed + commas < n) {
                    passed += commas;
                    marks = 0;
                }
            }
            while (marks != 0) : (marks &= marks - 1) {
                const at = pos + @ctz(marks);
                const byte = self.source[at];
                if (quote != 0) {
                    // A doubled quote closes the string and opens it again.
                    if (byte == quote) quote = 0;
                    continue;
                }
                switch (byte) {
                    '\'', '"' => quote = byte,
                    '(' => depth += 1,
                    ')' => {
                        if (depth == 0) {
                            try self.close(at);
                            return passed + 1;
                        }
                        depth -= 1;
                    },
                    ',' => if (depth == 0) {
                        try self.after(@intCast(at));
                        passed += 1;
                        if (passed == n) return passed;
                    },
                    ';' => return error.MalformedToken,
                    '/' => if (at + 1 < self.source.len and self.source[at + 1] == '*') {
                        pos = (std.mem.indexOfPos(u8, self.source, at + 2, "*/") orelse return error.UnexpectedEof) + 2;
                        continue :blocks;
                    },
                    else => unreachable,
                }
            }
            pos += block_bytes;
            if (pos > stop) return passed;
        }
        return error.UnexpectedEof;
    }

    /// Move past the separator at `end`.
    fn after(self: *Walk, end: u32) Error!void {
        if (self.source[end] == ')') return self.close(end);
        self.start = end + 1;
    }

    /// Nothing but the next separator may follow the `)` at `end`.
    fn close(self: *Walk, end: usize) Error!void {
        var tokens = Tokenizer.init(self.source);
        tokens.pos = end + 1;
        try tokens.skipTrivia();
        const separator = tokens.peek();
        const valid = if (self.list.kind == .attributes) separator == ';' else separator == ',' or separator == ')';
        if (!valid) return error.MalformedToken;
        self.start = null;
    }
};

const block_bytes = std.simd.suggestVectorLength(u8) orelse 16;

const Block = @Vector(block_bytes, u8);
const BlockMask = @Int(.unsigned, block_bytes);

fn blockAt(rest: []const u8) Block {
    if (rest.len >= block_bytes) return rest[0..block_bytes].*;
    var bytes: [block_bytes]u8 = @splat(0);
    @memcpy(bytes[0..rest.len], rest);
    return bytes;
}

fn maskOf(found: @Vector(block_bytes, bool)) BlockMask {
    return @bitCast(found);
}

/// One bit for each byte that can change where an element ends.
fn markers(block: Block) BlockMask {
    var found: @Vector(block_bytes, bool) = @splat(false);
    inline for ("'\"(),;/") |marker| found = found | (block == @as(Block, @splat(marker)));
    return maskOf(found);
}

/// The string at `start` if one search shows that it has no escape or raw line
/// break. Null sends the caller to the tokenizer and strict decoder.
fn plainString(source: []const u8, start: u32) ?[]const u8 {
    if (source[start] != '\'') return null;
    const text = source[start + 1 ..];
    var pos: usize = 0;
    while (pos < text.len) : (pos += block_bytes) {
        const block = blockAt(text[pos..]);
        const marks: BlockMask = @bitCast(
            (block == @as(Block, @splat('\''))) |
                (block == @as(Block, @splat('\\'))) |
                (block == @as(Block, @splat('\n'))) |
                (block == @as(Block, @splat('\r'))),
        );
        if (marks == 0) continue;
        const end = pos + @ctz(marks);
        if (text[end] != '\'' or end + 1 == text.len or step_tokenizer.doubledQuoteEnd(text, end) != null) return null;
        return text[0..end];
    }
    return null;
}

/// Where some elements of a long list start, so that a read far into it does not
/// walk it from its beginning. Never changed once other threads can see it.
const Marks = struct {
    /// A shorter way from the beginning is walked each time.
    const near = 256;
    const spacing = 64;
    const page_bits = 12;
    const Mark = struct { index: u32, start: u32 };

    next: ?*Marks,
    /// `List.start`.
    list: u32,
    /// Elements whose start is known: all of them, unless `failure` says why
    /// the walk ended early.
    count: u32,
    failure: ?Error,
    /// The first element and then the next one after every `spacing` bytes.
    marks: []Mark,

    fn build(allocator: std.mem.Allocator, source: []const u8, list: List) Error!*Marks {
        var marks: std.ArrayList(Mark) = .empty;
        errdefer marks.deinit(allocator);
        var walk = try Walk.init(source, list);
        var index: u32 = 0;
        var failure: ?Error = null;
        while (walk.start) |start| : (index += 1) {
            if (marks.items.len == 0 or start - marks.getLast().start >= spacing) try marks.append(allocator, .{ .index = index, .start = start });
            _ = walk.skip(1, source.len) catch |err| {
                failure = err;
                walk.start = null;
            };
        }
        const self = try allocator.create(Marks);
        errdefer allocator.destroy(self);
        self.* = .{ .next = null, .list = list.start, .count = index, .failure = failure, .marks = try marks.toOwnedSlice(allocator) };
        return self;
    }

    fn destroy(self: *Marks, allocator: std.mem.Allocator) void {
        allocator.free(self.marks);
        allocator.destroy(self);
    }

    /// The last mark at or before element `index`.
    fn before(self: *const Marks, index: u32) Mark {
        const after = std.sort.upperBound(Mark, self.marks, index, struct {
            fn order(wanted: u32, mark: Mark) std.math.Order {
                return std.math.order(wanted, mark.index);
            }
        }.order);
        return self.marks[after - 1];
    }
};

/// Strings with escapes and binary values, decoded on first read and kept until
/// close, since callers borrow them. Keyed by source offset. Other text is
/// borrowed from the source itself.
const DecodedText = struct {
    mutex: std.Io.Mutex = .init,
    arena: std.heap.ArenaAllocator,
    entries: std.AutoHashMapUnmanaged(u32, []const u8) = .empty,

    fn deinit(self: *DecodedText, allocator: std.mem.Allocator) void {
        self.entries.deinit(allocator);
        self.arena.deinit();
    }

    fn string(self: *DecodedText, file: *const NativeFile, payload: []const u8) Error![]const u8 {
        return self.get(file, payload, decodeString);
    }

    fn binary(self: *DecodedText, file: *const NativeFile, raw: []const u8) Error![]const u8 {
        return self.get(file, raw, decodeBinary);
    }

    fn get(self: *DecodedText, file: *const NativeFile, encoded: []const u8, comptime decode: fn ([]const u8, []u8) Error![]const u8) Error![]const u8 {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const entry = try self.entries.getOrPut(file.allocator, @intCast(encoded.ptr - file.store.source.ptr));
        if (entry.found_existing) return entry.value_ptr.*;
        errdefer self.entries.removeByPtr(entry.key_ptr);
        const arena = self.arena.allocator();
        // Decoded text is never longer than its spelling.
        const buffer = try arena.alloc(u8, encoded.len);
        errdefer arena.free(buffer);
        const decoded = try decode(encoded, buffer);
        entry.value_ptr.* = decoded;
        _ = arena.resize(buffer, decoded.len);
        return decoded;
    }

    fn decodeString(payload: []const u8, out: []u8) Error![]const u8 {
        return step_string.decodeStringPayloadStrict(payload, out);
    }

    fn decodeBinary(raw: []const u8, out: []u8) Error![]const u8 {
        return step_binary.decodeInto(raw, out);
    }
};

/// GlobalId to row. Holds rows only; the text is read from the source.
const Guids = struct {
    const text_length = 22;
    /// `no_row` marks a free slot. The length is a power of two.
    slots: []u32,

    fn destroy(self: *Guids, allocator: std.mem.Allocator) void {
        allocator.free(self.slots);
        allocator.destroy(self);
    }

    fn build(file: *NativeFile) Error!*Guids {
        const allocator = file.allocator;
        var capacity: usize = 0;
        if (file.schema) |schema| for (file.store.present_types) |type_id| {
            if (type_id < schema.entityCount() and schema.hasGlobalId(type_id)) capacity += file.rowsOfType(type_id).len;
        };
        const self = try allocator.create(Guids);
        errdefer allocator.destroy(self);
        self.slots = try allocator.alloc(u32, std.math.ceilPowerOfTwoAssert(usize, @max(capacity * 2, 2)));
        errdefer allocator.free(self.slots);
        @memset(self.slots, no_row);
        if (file.schema) |schema| for (file.store.present_types) |type_id| {
            if (type_id >= schema.entityCount() or !schema.hasGlobalId(type_id)) continue;
            for (file.rowsOfType(type_id)) |row| {
                // A record that cannot be read has no GlobalId to find it by.
                const guid = file.guidText(row) catch |err| switch (err) {
                    error.OutOfMemory => return err,
                    else => continue,
                } orelse continue;
                if (guid.len != text_length) continue;
                const slot = try self.slotOf(file, guid);
                if (slot.* == no_row or slot.* < row) slot.* = row;
            }
        };
        return self;
    }

    fn find(self: *const Guids, file: *NativeFile, guid: []const u8) Error!?u32 {
        const row = (try self.slotOf(file, guid)).*;
        return if (row == no_row) null else row;
    }

    fn slotOf(self: *const Guids, file: *NativeFile, guid: []const u8) Error!*u32 {
        const mask = self.slots.len - 1;
        var i: usize = @intCast(std.hash.Wyhash.hash(0, guid) & mask);
        while (self.slots[i] != no_row) : (i = (i + 1) & mask) {
            const other = try file.guidText(self.slots[i]);
            if (std.mem.eql(u8, other.?, guid)) break;
        }
        return &self.slots[i];
    }
};

const testing = std.testing;
const step_fixture = @import("testing/step_fixture.zig");

fn openTest(source: []const u8) !*NativeFile {
    return NativeFile.openBytes(testing.allocator, source);
}

fn attributeOf(file: *NativeFile, id: u64, index: u64) Error!?Value {
    return file.attribute(file.rowById(id).?, index);
}

test "a malformed value fails the read that meets it and no other" {
    const file = try openTest(step_fixture.document("IFC4", &.{
        "#1=IFCWALL('g',$,'n',.X,99999999999999999999,(1,2,'text' 'more');",
        "#2=IFCWALL('g',,IFCLABEL(),IFCLABEL('a','b'),IFCLABEL('a'),(1,,2),/* , */ 1.5E,(1,2)3);",
        "#3=IFCWALL((((1,(2))),$);",
        "#4=IFCWALL('fine', /* ),( */ (1.,2.) , IFCLABEL( 'a' ) );",
    }));
    defer file.close();
    try testing.expectEqualStrings("n", (try attributeOf(file, 1, 2)).?.string);
    try testing.expectError(error.MalformedToken, attributeOf(file, 1, 3));
    try testing.expectError(error.ValueOutOfRange, attributeOf(file, 1, 4));
    const open_list = (try attributeOf(file, 1, 5)).?.list;
    try testing.expectEqual(@as(i64, 2), (try file.child(open_list, 1)).?.integer);
    try testing.expectError(error.MalformedToken, file.child(open_list, 2));
    try testing.expectError(error.MalformedToken, file.attributeCount(file.rowById(1).?));

    try testing.expectEqual(@as(u32, 8), try file.attributeCount(file.rowById(2).?));
    try testing.expectError(error.MalformedToken, attributeOf(file, 2, 1));
    // How many values a typed value wraps is the reader's business.
    try testing.expectEqual(@as(u32, 0), try file.length((try attributeOf(file, 2, 2)).?.typed_wrapper.inner));
    const two = (try attributeOf(file, 2, 3)).?.typed_wrapper.inner;
    try testing.expectEqual(@as(u32, 2), try file.length(two));
    try testing.expectEqualStrings("b", (try file.child(two, 1)).?.string);
    const one = (try attributeOf(file, 2, 4)).?.typed_wrapper.inner;
    try testing.expectEqualStrings("a", (try file.child(one, 0)).?.string);
    try testing.expectEqual(null, try file.child(one, 1));
    const gap = (try attributeOf(file, 2, 5)).?.list;
    try testing.expectError(error.MalformedToken, file.child(gap, 1));
    try testing.expectEqual(@as(i64, 2), (try file.child(gap, 2)).?.integer);
    try testing.expectError(error.MalformedToken, attributeOf(file, 2, 6));
    try testing.expectError(error.MalformedToken, file.length((try attributeOf(file, 2, 7)).?.list));

    try testing.expectError(error.MalformedToken, file.attributeCount(file.rowById(3).?));
    try testing.expectEqual(null, try file.guidText(file.rowById(3).?));

    try testing.expectEqual(@as(u32, 3), try file.attributeCount(file.rowById(4).?));
    try testing.expectEqual(@as(u32, 2), try file.length((try attributeOf(file, 4, 1)).?.list));
    try testing.expectEqualStrings("IFCLABEL", (try attributeOf(file, 4, 2)).?.typed_wrapper.name);
    try testing.expectEqual(null, try attributeOf(file, 4, 3));
    try testing.expectEqual(null, try attributeOf(file, 4, std.math.maxInt(u64)));

    // What needs every value fails as a whole, each time.
    for (0..2) |_| try testing.expect(std.meta.isError((try file.geometry()).usable(false)));
}

test "open still refuses what the index cannot hold" {
    const start = "ISO-10303-21;HEADER;FILE_SCHEMA(('IFC4'));ENDSEC;DATA;";
    const end = "ENDSEC;END-ISO-10303-21;";
    for ([_][]const u8{
        start ++ "#1=IFCWALL($);#1=IFCWALL($);" ++ end,
        start ++ "#1=IFCWALL($);#9000000000=IFCWALL($);#1=IFCWALL($);" ++ end,
        start ++ "#1=IFCWALL($) #2=IFCWALL($);" ++ end,
        start ++ "#1=IFCWALL;" ++ end,
        start ++ "#1=1IFCWALL($);" ++ end,
        start ++ "#1=IFCWALL($);stray" ++ end,
        start ++ "#1=IFCWALL('open);" ++ end,
        start ++ "#1=IFCWALL('\\X2\\00');" ++ end,
        start ++ "#1=IFCWALL(\"5F\");" ++ end,
        start ++ "#1=IFCWALL($);",
        start ++ "#1=IFCWALL($);" ++ end ++ "\n#9=IFCWALL('c');",
        "ISO-10303-21;HEADER;FILE_SCHEMA(('IFC4'));ENDSEC;" ++ end,
        "",
    }) |source| {
        if (openTest(source)) |file| {
            file.close();
            std.debug.print("opened: {s}\n", .{source});
            return error.TestUnexpectedResult;
        } else |_| {}
    }
}

test "open keeps names, order, and ignores trailing comments and zero bytes after end marker" {
    const file = try openTest("ISO-10303-21;HEADER;FILE_SCHEMA(('Ifc4x2'));ENDSEC;DATA;\n" ++
        "/* first */ #20 = IfcWall ( 'a' ) ; #3=IFCWALL('b');#18446744073709551615=ifcSlab();ENDSEC;END-ISO-10303-21;\n/* trailing */\x00\x00");
    defer file.close();
    try testing.expectEqualStrings("Ifc4x2", file.store.schema());
    try testing.expectEqual(null, file.schema);
    try testing.expectEqual(@as(usize, 3), file.store.count());
    for ([_]u64{ 20, 3, std.math.maxInt(u64) }, [_][]const u8{ "IfcWall", "IfcWall", "ifcSlab" }, 0..) |id, name, row| {
        try testing.expectEqual(@as(?u32, @intCast(row)), file.rowById(id));
        try testing.expectEqualStrings(name, file.typeName(@intCast(row)));
        try testing.expectEqual(null, file.schemaType(@intCast(row)));
    }
    try testing.expectEqualSlices(u32, &.{ 0, 1 }, file.rowsOfType(file.typeByName("IFCWALL").?));
    try testing.expectEqual(@as(u32, 0), try file.attributeCount(2));
    // Without schema tables no attribute is known to be a GlobalId.
    try testing.expectEqual(null, try file.rowByGuid("0123456789012345678901"));
}

test "a long list costs the same to read in every order" {
    // Walking a list from its start for each element would take hours here.
    const count = 100_000;
    var source: std.Io.Writer.Allocating = .init(testing.allocator);
    defer source.deinit();
    try source.writer.writeAll("ISO-10303-21;HEADER;FILE_SCHEMA(('IFC4'));ENDSEC;DATA;");
    for ([_]u64{ 1, 2 }) |id| {
        try source.writer.print("#{d}=IFCINDEXEDPOLYCURVE((", .{id});
        for (0..count) |i| try source.writer.print("{s}({d}, 'a),(''{d}')", .{ if (i == 0) "" else ",", i, id });
        try source.writer.writeAll("),$);");
    }
    try source.writer.writeAll("ENDSEC;END-ISO-10303-21;");
    const file = try openTest(source.written());
    defer file.close();
    const lists = [_]List{ (try attributeOf(file, 1, 0)).?.list, (try attributeOf(file, 2, 0)).?.list };
    for (lists) |list| try testing.expectEqual(@as(u32, count), try file.length(list));
    for (0..count) |i| for (lists, 1..) |list, id| {
        // By path from the record each time, as the C calls read it.
        try testing.expectEqual(list.start, (try attributeOf(file, id, 0)).?.list.start);
        const pair = (try file.child(list, i)).?.list;
        try testing.expectEqual(@as(i64, @intCast(i)), (try file.child(pair, 0)).?.integer);
        try testing.expectEqual(@as(u32, 2), try file.length(pair));
        // The attribute after the long list.
        try testing.expectEqual(.omitted, (try attributeOf(file, id, 1)).?);
    };
    var random: std.Random.DefaultPrng = .init(1);
    for (0..count) |i| for ([_]usize{ count - 1 - i, random.random().uintLessThan(usize, count) }) |at| {
        const pair = (try file.child(lists[0], at)).?.list;
        try testing.expectEqual(@as(i64, @intCast(at)), (try file.child(pair, 0)).?.integer);
    };
    try testing.expectEqual(null, try file.child(lists[0], count));
    for ([_]u32{ count - 1, 5, 70_000, 40, 0 }) |i| {
        const pair = (try file.child(lists[1], i)).?.list;
        try testing.expectEqual(@as(i64, i), (try file.child(pair, 0)).?.integer);
        try testing.expectEqualStrings("a),('2", (try file.child(pair, 1)).?.string);
    }
    var tail = try file.elements(lists[0], count - 2);
    var left: usize = 0;
    while (try tail.next()) |_| left += 1;
    try testing.expectEqual(@as(usize, 2), left);
}

test "a long list is readable up to its damaged element from every side" {
    var source: std.Io.Writer.Allocating = .init(testing.allocator);
    defer source.deinit();
    const out = &source.writer;
    try out.writeAll("ISO-10303-21;HEADER;FILE_SCHEMA(('IFC4'));ENDSEC;DATA;#1=IFCPOLYLOOP((");
    try out.splatBytesAll("#1234567,\n", 200);
    try out.writeAll("#7 #8,");
    try out.splatBytesAll("#9,", 200);
    try out.writeAll("#9));#2=IFCPOLYLOOP((");
    try out.splatBytesAll("#1234567,\n", 200);
    try out.writeAll("(#7;ENDSEC;END-ISO-10303-21;");
    const file = try openTest(source.written());
    defer file.close();
    const spaced = (try attributeOf(file, 1, 0)).?.list;
    try testing.expectEqual(@as(u32, 402), try file.length(spaced));
    try testing.expectError(error.MalformedToken, file.child(spaced, 200));
    try testing.expectEqual(@as(u64, 9), (try file.child(spaced, 401)).?.ref_);
    try testing.expectEqual(@as(u64, 1234567), (try file.child(spaced, 199)).?.ref_);
    const open = (try attributeOf(file, 2, 0)).?.list;
    for (0..2) |_| {
        try testing.expectError(error.MalformedToken, file.length(open));
        try testing.expectError(error.MalformedToken, file.child(open, 201));
        try testing.expectEqual(@as(u64, 1234567), (try file.child(open, 199)).?.ref_);
    }
}

test "text is borrowed from the source or decoded once" {
    const file = try openTest(step_fixture.document("IFC4", &.{"#1=IFCWALL('plain','it''s \\X2\\03BB\\X0\\',\"0FF\",.ENUM.);"}));
    defer file.close();
    const source = file.store.source;
    const plain = (try attributeOf(file, 1, 0)).?.string;
    try testing.expect(@intFromPtr(plain.ptr) > @intFromPtr(source.ptr) and @intFromPtr(plain.ptr) < @intFromPtr(source.ptr) + source.len);
    const decoded = (try attributeOf(file, 1, 1)).?.string;
    try testing.expectEqualStrings("it's λ", decoded);
    try testing.expectEqual(decoded.ptr, (try attributeOf(file, 1, 1)).?.string.ptr);
    const binary = (try attributeOf(file, 1, 2)).?.binary;
    try testing.expectEqualStrings("\xff", binary.data);
    try testing.expectEqual(@as(usize, 8), binary.bit_length);
    try testing.expectEqualStrings("ENUM", (try attributeOf(file, 1, 3)).?.enum_);
}

test "GlobalIds: the last of equal ones wins, others are not found" {
    const id = "0123456789012345678901";
    const file = try openTest(step_fixture.document("IFC4", &.{
        "#5=IFCWALL('" ++ id ++ "',$);",
        "#4=ifcWall('" ++ id ++ "',$);",
        "#3=IFCWALL('\\X2\\00310032\\X0\\34567890123456789012',$);",
        "#6=IFCWALL('short',$);",
        "#7=IFCWALL(.X,$);",
        "#8=IFCCARTESIANPOINT('9999999999999999999999');",
        "#9=IFCEXTENSION('8888888888888888888888');",
    }));
    defer file.close();
    try testing.expectEqual(file.rowById(4), try file.rowByGuid(id));
    try testing.expectEqual(file.rowById(3), try file.rowByGuid("1234567890123456789012"));
    for ([_][]const u8{ "", "short", "9999999999999999999999", "8888888888888888888888", "7777777777777777777777" }) |missing| {
        try testing.expectEqual(null, try file.rowByGuid(missing));
    }
    try testing.expectEqualStrings("IFCWALL", file.typeName(file.rowById(4).?));
    try testing.expectEqual(@as(usize, 5), file.rowsOfType(file.typeByName("IfcWall").?).len);
    try testing.expectEqual(@as(usize, 1), file.rowsOfType(file.typeByName("ifcextension").?).len);
    try testing.expectEqual(null, file.typeByName("IFCNOPE"));
}

test "a complex instance opens, has no attributes and leaves geometry alone" {
    const file = try openTest(step_fixture.document("IFC4", &.{
        "#1=(IFCNAMEDUNIT(*,.LENGTHUNIT.)IFCSIUNIT($,.METRE.));",
        "#2=IFCWALL('0123456789012345678901',$,'Wall',$,$,$,$,$,$);",
    }));
    defer file.close();
    const row = file.rowById(1).?;
    try testing.expectEqualStrings("", file.typeName(row));
    try testing.expectEqual(@as(u32, 0), try file.attributeCount(row));
    try testing.expectEqual(null, try file.attribute(row, 0));
    const projection = try file.geometry();
    try testing.expectEqual(null, projection.byId(1));
    try testing.expectEqualStrings("Wall", projection.byId(2).?.args[2].value.string);
}

test "open and every first use give all memory back on failure and then succeed" {
    const source = comptime step_fixture.document("IFC4", &.{
        "#1=IFCWALL('0123456789012345678901',$,'it''s',$,$,$,$,$,$);",
        "#900=IFCEXTENSION((1.,2.));",
        "#3=IFCCARTESIANPOINT((1.,2.));",
    });
    const uses = struct {
        fn open(allocator: std.mem.Allocator) !void {
            (try NativeFile.openBytes(allocator, source)).close();
        }
        fn guid(file: *NativeFile) !void {
            try testing.expectEqual(@as(?u32, 0), try file.rowByGuid("0123456789012345678901"));
        }
        fn geometry(file: *NativeFile) !void {
            try testing.expectEqual(@as(usize, 2), (try file.geometry()).instanceCount());
        }
        fn text(file: *NativeFile) !void {
            try testing.expectEqualStrings("it's", (try file.attribute(0, 2)).?.string);
        }
    };
    try testing.checkAllAllocationFailures(testing.allocator, uses.open, .{});
    inline for (.{ uses.guid, uses.geometry, uses.text }) |use| {
        var failures: usize = 0;
        while (true) : (failures += 1) {
            var failing = testing.FailingAllocator.init(testing.allocator, .{});
            const file = try NativeFile.openBytes(failing.allocator(), source);
            defer file.close();
            failing.fail_index = failing.alloc_index + failures;
            failing.resize_fail_index = 0;
            if (use(file)) |_| break else |err| try testing.expectEqual(error.OutOfMemory, err);
            failing.fail_index = std.math.maxInt(usize);
            try use(file);
        }
        try testing.expect(failures > 0);
    }
}
