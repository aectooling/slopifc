//! Validation and georeferencing reports of an open native file.
//!
//! The validator reads the indexed records one at a time, as
//! `edit/live_validation.zig` does for a live revision, so it needs no parsed
//! copy of the file. Georeferencing parses only the records it depends on.
const std = @import("std");
const validator = @import("validator.zig");
const entity = @import("parser/entity_instance.zig");
const record_store = @import("parser/record_store.zig");
const character_decoder = @import("parser/character_decoder.zig");
const diagnostic = @import("parser/diagnostic.zig");
const parse_error = @import("parser/error.zig");
const Tokenizer = @import("parser/step_tokenizer.zig").Tokenizer;
const georeferencing = @import("georeferencing.zig");
const live_outputs = @import("edit/live_outputs.zig");
const IfcFile = @import("parser/ifc_file.zig").IfcFile;
const NativeFile = @import("native_file.zig").NativeFile;
const Argument = entity.Argument;

/// Owned JSON. Open does not look at values, so a malformed one is found here
/// and reported as the command line reports it: a parse failure with its
/// position and no verdict.
pub fn validationJson(allocator: std.mem.Allocator, file: *const NativeFile, options: validator.Options) ![:0]u8 {
    var output: std.Io.Writer.Allocating = .init(allocator);
    defer output.deinit();
    var source: IndexSource = .{ .file = file, .row_arena = .init(allocator), .key_arena = .init(allocator) };
    write(allocator, &output.writer, &source, options) catch |err| return switch (err) {
        error.WriteFailed => error.OutOfMemory,
        else => |other| other,
    };
    return output.toOwnedSliceSentinel(0);
}

fn write(allocator: std.mem.Allocator, writer: *std.Io.Writer, source: *IndexSource, options: validator.Options) !void {
    // The report is written only once validation has finished.
    validator.writeSourceJson(IndexSource, allocator, writer, source.file.store.schema(), source, options) catch |err| switch (err) {
        error.OutOfMemory, error.WriteFailed => return err,
        else => |malformed| try validator.writeFailureJson(writer, .parse, &.{.{
            .code = diagnostic.codeForParserError(malformed),
            .phase = .parse,
            .severity = .error_,
            .byte_offset = if (source.instance_id != null) source.tokens.diagnostic_pos + (source.file.store.owned.len - source.file.store.source.len) else null,
            .instance_id = source.instance_id,
            .message = parse_error.describe(malformed),
        }}),
    };
}

/// Capacity kept between records. A larger one is freed after its record.
const retained_record_bytes = 1 << 20;

const IndexSource = struct {
    file: *const NativeFile,
    /// Arguments of the current record.
    row_arena: std.heap.ArenaAllocator,
    /// Decoded UNIQUE key strings, kept for the whole call.
    key_arena: std.heap.ArenaAllocator,
    tokens: Tokenizer = undefined,
    instance_id: ?u64 = null,
    limited: bool = false,

    pub const Rows = struct {
        next_row: u32 = 0,
        count: u32,

        pub fn next(self: *Rows) error{}!?u32 {
            if (self.next_row == self.count) return null;
            self.next_row += 1;
            return self.next_row - 1;
        }
    };

    pub fn count(self: *const IndexSource) usize {
        return self.file.store.count();
    }
    /// Open refused duplicate IDs, so there is no summary to build.
    pub fn reserveIds(_: *IndexSource, _: std.mem.Allocator, _: usize) error{}!void {}
    pub fn begin(self: *IndexSource, allocator: std.mem.Allocator, _: validator.BoundSchema, limited: bool) error{}!void {
        self.row_arena = .init(allocator);
        self.key_arena = .init(allocator);
        self.limited = limited;
    }
    pub fn end(self: *IndexSource, _: std.mem.Allocator) void {
        self.row_arena.deinit();
        self.key_arena.deinit();
    }
    pub fn headerFields(self: *const IndexSource, allocator: std.mem.Allocator) !u64 {
        var data_start: usize = undefined;
        var header = try record_store.readHeader(allocator, self.file.store.source, &data_start);
        defer header.deinit();
        return validator.headerFieldCount(&header);
    }
    pub fn rows(self: *const IndexSource) Rows {
        return .{ .count = @intCast(self.count()) };
    }
    pub fn indexRow(_: *IndexSource, _: *validator.State, _: u32) error{}!void {}
    pub fn legacyEncoding(self: *const IndexSource) bool {
        return character_decoder.classify(self.file.store.owned) == .iso_8859_1;
    }

    pub fn head(self: *IndexSource, row: u32) !validator.RecordHead {
        const head_: validator.RecordHead = .{
            .id = self.file.store.express_ids.at(row),
            .type_name = self.file.typeName(row),
            .type_id = self.file.schemaType(row),
        };
        self.instance_id = head_.id;
        self.tokens = Tokenizer.init(self.file.store.source);
        self.tokens.pos = self.file.bodyStart(row) - 1;
        // The rules read no arguments of these records, so check their syntax.
        if (head_.type_name.len == 0) {
            _ = try self.tokens.next();
            _ = try entity.parseComplexSource(&self.tokens, false);
            if (try self.tokens.next() != .semicolon) return error.MalformedToken;
        } else if (head_.type_id == null) {
            _ = try self.args(row);
        }
        return head_;
    }

    pub fn args(self: *IndexSource, _: u32) ![]const Argument {
        var top: std.ArrayListUnmanaged(Argument) = .empty;
        var nested: std.ArrayListUnmanaged(Argument) = .empty;
        _ = try entity.parseArgsInto(&self.tokens, self.row_arena.allocator(), &top, &nested);
        if (try self.tokens.next() != .semicolon) return error.MalformedToken;
        return top.items;
    }

    pub fn endRow(self: *IndexSource) void {
        _ = self.row_arena.reset(if (self.limited) .free_all else .{ .retain_with_limit = retained_record_bytes });
    }

    pub fn get(self: *const IndexSource, id: u64) ?validator.IdInfo {
        const row = self.file.rowById(id) orelse return null;
        return .{ .count = 1, .type_id = self.file.schemaType(row) };
    }

    /// A decoded string lives in the row arena, so a stored key needs a copy.
    pub fn keepKey(self: *IndexSource, key: *validator.UniqueKey) !void {
        const source = self.file.store.source;
        for (key.parts[0..key.count]) |*part| switch (part.*) {
            .string => |text| {
                const borrowed = @intFromPtr(text.ptr) >= @intFromPtr(source.ptr) and @intFromPtr(text.ptr) < @intFromPtr(source.ptr) + source.len;
                if (!borrowed) part.* = .{ .string = try self.key_arena.allocator().dupe(u8, text) };
            },
            .ref_ => {},
        };
    }
};

/// Owned JSON, independent of the file.
pub fn georeferencingJson(allocator: std.mem.Allocator, file: *const NativeFile) ![:0]u8 {
    var subset = try georeferencingProjection(allocator, file);
    defer subset.deinit();
    return georeferencing.fileJson(allocator, &subset);
}

/// Caller owns the projection and releases it with deinit().
pub fn georeferencingProjection(allocator: std.mem.Allocator, file: *const NativeFile) !IfcFile {
    const georeferencing_seeds = live_outputs.georeferencingSeeds(file.store.schema());
    const seeds = try allocator.alloc([]const u8, file.type_names.len);
    defer allocator.free(seeds);
    for (file.type_names, seeds) |name, *seed| {
        seed.* = for (georeferencing_seeds) |candidate| {
            if (std.ascii.eqlIgnoreCase(name, candidate)) break candidate;
        } else "";
    }
    var subset: IfcFile = .init(allocator, "<native>");
    errdefer subset.deinit();
    const rows: SeedRows = .{ .file = file, .seeds = seeds };
    try subset.loadDependencyProjectionFrom(rows, file.store.schema(), georeferencing_seeds, false);
    return subset;
}

/// Names only the seed types, since the projection compares every row's name.
const SeedRows = struct {
    file: *const NativeFile,
    seeds: []const []const u8,

    pub fn count(self: SeedRows) usize {
        return self.file.store.count();
    }
    pub fn typeAt(self: SeedRows, row: usize) ?[]const u8 {
        return self.seeds[self.file.store.type_ids[row]];
    }
    pub fn recordAt(self: SeedRows, row: u32) ?[]const u8 {
        return self.file.store.recordAt(row);
    }
    pub fn find(self: SeedRows, id: u64) ?u32 {
        return self.file.rowById(id);
    }
};
