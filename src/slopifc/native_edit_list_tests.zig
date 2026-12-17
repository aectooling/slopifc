//! Native edit lists: idempotence and random chains against the
//! export/reopen/apply oracle.
const std = @import("std");
const list = @import("native_edit_list.zig");
const native = @import("native_edit_abi.zig");
const session = @import("native_edit_session.zig");
const named = @import("native_edit_named.zig");
const properties = @import("edit/properties.zig");
const edit = @import("edit/overlay.zig");
const a = std.testing.allocator;
const eq = std.testing.expectEqual;
const Owner = session.Owner;
const Status = native.Status;

/// A small IFC4 base: a set shared by three walls, a property record shared
/// by two sets, types with a single-holder set and a set shared by two
/// types, multi-definition relationships, a set with an extra holder, a
/// storey and a duplicate GlobalId. Walls J and L hold nothing; wall K is
/// named by a property record (#9002), so the product helper refuses its delete.
pub const fixture =
    \\ISO-10303-21;
    \\HEADER;
    \\FILE_DESCRIPTION(('ViewDefinition [CoordinationView]'),'2;1');
    \\FILE_NAME('e2.ifc','2026-11-23T00:00:00',(''),(''),'','','');
    \\FILE_SCHEMA(('IFC4'));
    \\ENDSEC;
    \\DATA;
    \\#1=IFCPERSON($,$,'u',$,$,$,$,$);
    \\#2=IFCORGANIZATION($,'o',$,$,$);
    \\#3=IFCPERSONANDORGANIZATION(#1,#2,$);
    \\#4=IFCAPPLICATION(#2,'1','a','a');
    \\#5=IFCOWNERHISTORY(#3,#4,$,.NOCHANGE.,$,$,$,0);
    \\#6=IFCPROJECT('0Project00000000000000',#5,'P',$,$,$,$,$,$);
    \\#10=IFCWALL('1WallA0000000000000000',#5,'A',$,$,$,$,$,$);
    \\#11=IFCWALL('1WallB0000000000000000',#5,'B',$,$,$,$,$,$);
    \\#12=IFCWALL('1WallC0000000000000000',#5,'C',$,$,$,$,$,$);
    \\#13=IFCWALL('1WallD0000000000000000',#5,'D',$,$,$,$,$,$);
    \\#14=IFCWALL('1WallE0000000000000000',#5,'E',$,$,$,$,$,$);
    \\#15=IFCWALL('1WallE0000000000000000',#5,'E2',$,$,$,$,$,$);
    \\#16=IFCBUILDINGSTOREY('1Storey00000000000000S',#5,'L1',$,$,$,$,$,.ELEMENT.,$);
    \\#17=IFCRELCONTAINEDINSPATIALSTRUCTURE('1Contain000000000000Q0',#5,$,$,(#10,#11),#16);
    \\#20=IFCPROPERTYSINGLEVALUE('Category',$,IFCLABEL('Base'),$);
    \\#21=IFCPROPERTYSINGLEVALUE('Mark',$,IFCLABEL('M'),$);
    \\#22=IFCPROPERTYSET('1SetShared00000000000S',#5,'Pset_Shared',$,(#20,#21));
    \\#23=IFCRELDEFINESBYPROPERTIES('1RelShared00000000000R',#5,$,$,(#10,#11,#12),#22);
    \\#24=IFCPROPERTYSET('1SetOther000000000000S',#5,'Pset_Other',$,(#20));
    \\#25=IFCRELDEFINESBYPROPERTIES('1RelOther000000000000R',#5,$,$,(#13),#24);
    \\#30=IFCPROPERTYSINGLEVALUE('Fire',$,IFCLABEL('60'),$);
    \\#31=IFCPROPERTYSET('1SetType1000000000000S',#5,'Pset_Type',$,(#30));
    \\#32=IFCWALLTYPE('1Type10000000000000000',#5,'T1',$,$,(#31),$,$,$,.STANDARD.);
    \\#33=IFCPROPERTYSINGLEVALUE('Fire',$,IFCLABEL('90'),$);
    \\#34=IFCPROPERTYSET('1SetType2000000000000S',#5,'Pset_Type',$,(#33));
    \\#35=IFCWALLTYPE('1Type20000000000000000',#5,'T2',$,$,(#34),$,$,$,.STANDARD.);
    \\#36=IFCWALLTYPE('1Type30000000000000000',#5,'T3',$,$,(#34),$,$,$,.STANDARD.);
    \\#37=IFCRELDEFINESBYTYPE('1RelType1000000000000R',#5,$,$,(#12,#13),#32);
    \\#38=IFCRELDEFINESBYTYPE('1RelType2000000000000R',#5,$,$,(#14),#35);
    \\#40=IFCWALL('1WallF0000000000000000',#5,'F',$,$,$,$,$,$);
    \\#41=IFCWALL('1WallG0000000000000000',#5,'G',$,$,$,$,$,$);
    \\#42=IFCWALL('1WallH0000000000000000',#5,'H',$,$,$,$,$,$);
    \\#50=IFCPROPERTYSINGLEVALUE('Grade',$,IFCLABEL('G1'),$);
    \\#51=IFCPROPERTYSET('1SetMulti000000000000S',#5,'Pset_Multi',$,(#50));
    \\#52=IFCPROPERTYSINGLEVALUE('X',$,IFCLABEL('x'),$);
    \\#53=IFCPROPERTYSET('1SetX0000000000000000S',#5,'Pset_X',$,(#52));
    \\#54=IFCPROPERTYSET('1SetY0000000000000000S',#5,'Pset_Y',$,(#52));
    \\#55=IFCRELDEFINESBYPROPERTIES('1RelMultiA00000000000R',#5,$,$,(#40,#41),IFCPROPERTYSETDEFINITIONSET((#51,#53)));
    \\#56=IFCRELDEFINESBYPROPERTIES('1RelMultiB00000000000R',#5,$,$,(#42),IFCPROPERTYSETDEFINITIONSET((#51,#54)));
    \\#60=IFCPROPERTYSINGLEVALUE('Code',$,IFCLABEL('c'),$);
    \\#61=IFCPROPERTYSET('1SetExtra000000000000S',#5,'Pset_Extra',$,(#60));
    \\#62=IFCRELDEFINESBYPROPERTIES('1RelExtra000000000000R',#5,$,$,(#40),#61);
    \\#63=IFCCLASSIFICATIONREFERENCE($,'X1',$,$,$,$);
    \\#64=IFCRELASSOCIATESCLASSIFICATION('1RelClass000000000000R',#5,$,$,(#61),#63);
    \\#9000=IFCWALL('1WallJ0000000000000000',#5,'J',$,$,$,$,$,$);
    \\#9001=IFCWALL('1WallK0000000000000000',#5,'K',$,$,$,$,$,$);
    \\#9002=IFCPROPERTYSINGLEVALUE('Ref',$,IFCLABEL('k'),#9001);
    \\#9003=IFCWALL('1WallL0000000000000000',#5,'L',$,$,$,$,$,$);
    \\ENDSEC;
    \\END-ISO-10303-21;
    \\
;

pub const G = struct {
    pub const A = "1WallA0000000000000000";
    pub const B = "1WallB0000000000000000";
    pub const C = "1WallC0000000000000000";
    pub const D = "1WallD0000000000000000";
    pub const E = "1WallE0000000000000000";
    pub const F = "1WallF0000000000000000";
    pub const Gw = "1WallG0000000000000000";
    pub const H = "1WallH0000000000000000";
    pub const J = "1WallJ0000000000000000";
    pub const K = "1WallK0000000000000000";
    pub const L = "1WallL0000000000000000";
    pub const storey = "1Storey00000000000000S";
    pub const t1 = "1Type10000000000000000";
    pub const t2 = "1Type20000000000000000";
    pub const t3 = "1Type30000000000000000";
};

// ---------------------------------------------------------------- list builders

pub const Opts = struct { shared: bool = false, fill: bool = false, value_type: ?[]const u8 = null, local: ?[]const u8 = null, guid: bool = true };

pub fn str(arena: std.mem.Allocator, text: []const u8) ![]const u8 {
    return std.fmt.allocPrint(arena, "{{\"kind\":\"string\",\"value\":\"{s}\"}}", .{text});
}
fn target(arena: std.mem.Allocator, guid: []const u8, opts: Opts) ![]const u8 {
    if (opts.local) |local| {
        if (!opts.guid) return std.fmt.allocPrint(arena, "{{\"local\":{s}}}", .{local});
        return std.fmt.allocPrint(arena, "{{\"guid\":\"{s}\",\"local\":{s}}}", .{ guid, local });
    }
    return std.fmt.allocPrint(arena, "{{\"guid\":\"{s}\"}}", .{guid});
}
pub fn prop(arena: std.mem.Allocator, guid: []const u8, pset: []const u8, property: []const u8, value: []const u8, opts: Opts) ![]const u8 {
    const value_type = if (opts.value_type) |t| try std.fmt.allocPrint(arena, ",\"valueType\":\"{s}\"", .{t}) else "";
    return std.fmt.allocPrint(arena, "{{\"op\":\"set_property\",\"target\":{s},\"pset\":\"{s}\",\"property\":\"{s}\",\"value\":{s},\"scope\":\"{s}\",\"fill\":{}{s}}}", .{
        try target(arena, guid, opts), pset, property, value, if (opts.shared) "shared" else "only_this", opts.fill, value_type,
    });
}
pub fn attr(arena: std.mem.Allocator, guid: []const u8, attribute: []const u8, value: []const u8, opts: Opts) ![]const u8 {
    return std.fmt.allocPrint(arena, "{{\"op\":\"set_attribute\",\"target\":{s},\"attribute\":\"{s}\",\"value\":{s},\"fill\":{}}}", .{ try target(arena, guid, opts), attribute, value, opts.fill });
}
pub fn remove(arena: std.mem.Allocator, guid: []const u8, pset: []const u8) ![]const u8 {
    return std.fmt.allocPrint(arena, "{{\"op\":\"remove_property_set\",\"target\":{s},\"pset\":\"{s}\"}}", .{ try target(arena, guid, .{}), pset });
}
pub fn delete(arena: std.mem.Allocator, guid: []const u8) ![]const u8 {
    return std.fmt.allocPrint(arena, "{{\"op\":\"delete_element\",\"target\":{s}}}", .{try target(arena, guid, .{})});
}
pub fn layer(arena: std.mem.Allocator, entries: []const []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(arena, "{\"version\":1,\"edits\":[");
    for (entries, 0..) |entry, i| {
        if (i != 0) try out.append(arena, ',');
        try out.appendSlice(arena, entry);
    }
    try out.appendSlice(arena, "]}");
    return out.items;
}

// ---------------------------------------------------------------- harness

pub fn openBytes(source: []const u8) !*Owner {
    var handle: ?*Owner = null;
    try eq(Status.ok, native.slopifc_native_edit_open_bytes(source.ptr, source.len, null, &handle, null));
    return handle.?;
}
pub fn close(owner: *Owner) void {
    native.slopifc_native_edit_close(owner);
    native.slopifc_native_edit_release(owner);
}
/// A frozen base: the opened model and its own frozen reference.
pub const Base = struct {
    owner: *Owner,

    pub fn open(source: []const u8) !Base {
        const owner = try openBytes(source);
        errdefer close(owner);
        var frozen: ?*Owner = null;
        try eq(Status.ok, list.slopifc_native_edit_freeze_base(owner, &frozen, null));
        try eq(owner, frozen.?);
        native.slopifc_native_edit_release(frozen.?);
        return .{ .owner = owner };
    }
    pub fn deinit(self: Base) void {
        close(self.owner);
    }
    pub fn overlay(self: Base) !*Owner {
        var out: ?*Owner = null;
        try eq(Status.ok, list.slopifc_native_edit_open_overlay(self.owner, null, &out, null));
        return out.?;
    }
};

pub const Applied = struct {
    model: *Owner,
    run: *list.Run,
    bytes: []u8,
    digest: [32]u8,

    pub fn deinit(self: *Applied) void {
        self.run.deinit();
        a.destroy(self.run);
        a.free(self.bytes);
        close(self.model);
    }
    pub fn report(self: *Applied) ![]u8 {
        return list.reportJson(self.run, a);
    }
    pub fn outcome(self: *Applied, layer_index: u32, index: u32) list.Outcome {
        for (self.run.engine.edits.items) |e| if (e.layer == layer_index and e.index == index) {
            return reportOutcomeOf(e);
        };
        unreachable;
    }
    pub fn reason(self: *Applied, layer_index: u32, index: u32) list.Reason {
        for (self.run.engine.edits.items) |e| if (e.layer == layer_index and e.index == index) return e.reason;
        unreachable;
    }
    /// The raw NominalValue `product` reads (own set first, else its type).
    pub fn value(self: *Applied, product: u64, pset: []const u8, property: []const u8) !?[]const u8 {
        return readValue(self.model, product, pset, property);
    }
};
fn reportOutcomeOf(e: anytype) list.Outcome {
    if (e.reason != .none) return .refused;
    if (e.won != 0) return if (e.won_write != 0) .applied else .unchanged;
    if (e.duplicate_of != null) return .duplicate;
    if (e.entry.fill and e.skipped) return .skipped;
    return .overridden;
}

var value_buffer: [256]u8 = undefined;
pub fn readValue(owner: *Owner, product: u64, pset: []const u8, property: []const u8) !?[]const u8 {
    var arena: std.heap.ArenaAllocator = .init(a);
    defer arena.deinit();
    owner.lock();
    defer owner.unlock();
    var context: native.Context = .{};
    var lookup = try named.Lookup.init(owner, &.{product}, arena.allocator(), &context);
    const found = try lookup.find(product, pset, property, &context);
    if (found.property == 0) return null;
    const body = try properties.record(&owner.overlay, owner.base(), found.property);
    const raw = edit.EditOverlay.attr(body, 2).?;
    @memcpy(value_buffer[0..raw.len], raw);
    return value_buffer[0..raw.len];
}

pub fn saveBytes(owner: *Owner) ![]u8 {
    owner.lock();
    const save = session.Save.begin(owner, null, null, 64 * 1024, false) catch |err| {
        owner.unlock();
        return err;
    };
    owner.unlock();
    defer save.release();
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    while (try save.next()) |chunk| {
        defer chunk.release();
        try out.appendSlice(a, chunk.bytes);
        try save.accept(chunk.view.ordinal);
    }
    return out.toOwnedSlice(a);
}

pub fn applyTo(base: Base, layers: []const []const u8, options: list.RunOptions) !Applied {
    return applySharing(base, layers, options, true);
}
/// `share` false builds the overlay's own base index, the pre-E8 control.
fn applySharing(base: Base, layers: []const []const u8, options: list.RunOptions, share: bool) !Applied {
    const model = try base.overlay();
    errdefer close(model);
    if (!share) model.overlay.shared_reference = null;
    const run = try a.create(list.Run);
    errdefer a.destroy(run);
    run.* = .{ .arena = .init(a) };
    errdefer run.deinit();
    model.lock();
    _ = list.applyForTest(model, layers, options, run) catch |err| {
        model.unlock();
        return err;
    };
    model.unlock();
    const bytes = try saveBytes(model);
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    return .{ .model = model, .run = run, .bytes = bytes, .digest = digest };
}

const skip: list.RunOptions = .{ .mode = .skip };

// ---------------------------------------------------------------- one layer

fn expectOutcomes(applied: *Applied, expected: []const struct { u32, u32, list.Outcome, list.Reason }) !void {
    for (expected) |row| {
        eq(row[2], applied.outcome(row[0], row[1])) catch |err| {
            std.debug.print("layer {d} index {d}\n", .{ row[0], row[1] });
            return err;
        };
        eq(row[3], applied.reason(row[0], row[1])) catch |err| {
            std.debug.print("layer {d} index {d}\n", .{ row[0], row[1] });
            return err;
        };
    }
}
test "edit list idempotence: a fixed list on its own output is unchanged" {
    var arena: std.heap.ArenaAllocator = .init(a);
    defer arena.deinit();
    const s = arena.allocator();
    const base = try Base.open(fixture);
    defer base.deinit();
    const edits = try layer(s, &.{
        try prop(s, G.A, "Pset_Shared", "Category", try str(s, "Shared"), .{ .shared = true }),
        try prop(s, G.B, "Pset_Shared", "Category", try str(s, "Mine"), .{}),
        try prop(s, G.A, "Pset_New", "P", try str(s, "1"), .{}),
        try prop(s, G.t2, "Pset_Type", "Fire", try str(s, "100"), .{}),
        try attr(s, G.storey, "Name", try str(s, "Level 1"), .{}),
    });
    var first = try applyTo(base, &.{edits}, .{});
    defer first.deinit();
    const output = try Base.open(first.bytes);
    defer output.deinit();
    var second = try applyTo(output, &.{edits}, .{});
    defer second.deinit();
    for (0..5) |i| try expectOutcomes(&second, &.{.{ 0, @intCast(i), .unchanged, .none }});
    try std.testing.expectEqualSlices(u8, first.bytes, second.bytes);
    // A local target on a duplicate GlobalId binds the source digest.
    const digest = std.fmt.bytesToHex(base.owner.sourceDigest()[0..32].*, .lower);
    const local = try std.fmt.allocPrint(s, "{{\"digest\":\"{s}\",\"id\":\"15\"}}", .{&digest});
    const on_dup = try layer(s, &.{try attr(s, G.E, "Description", try str(s, "d"), .{ .local = local })});
    var third = try applyTo(output, &.{on_dup}, skip);
    defer third.deinit();
    try expectOutcomes(&third, &.{.{ 0, 0, .refused, .unresolved_target }});
    const report = try third.report();
    defer a.free(report);
    try std.testing.expect(std.mem.indexOf(u8, report, "source differs") != null);
}

/// A fixture for the chain differential: A, B and C share Pset_S (Lab IFCLABEL, Txt IFCTEXT); D
/// only inherits Pset_T (TLab, TTxt, TBool IFCBOOLEAN) from type T; E has no set.
pub const seq_fixture =
    \\ISO-10303-21;
    \\HEADER;
    \\FILE_DESCRIPTION(('ViewDefinition [CoordinationView]'),'2;1');
    \\FILE_NAME('seq.ifc','2026-11-24T00:00:00',(''),(''),'','','');
    \\FILE_SCHEMA(('IFC4'));
    \\ENDSEC;
    \\DATA;
    \\#1=IFCPERSON($,$,'u',$,$,$,$,$);
    \\#2=IFCORGANIZATION($,'o',$,$,$);
    \\#3=IFCPERSONANDORGANIZATION(#1,#2,$);
    \\#4=IFCAPPLICATION(#2,'1','a','a');
    \\#5=IFCOWNERHISTORY(#3,#4,$,.NOCHANGE.,$,$,$,0);
    \\#6=IFCPROJECT('0Project00000000000000',#5,'P',$,$,$,$,$,$);
    \\#10=IFCWALL('2SeqA00000000000000000',#5,'A',$,$,$,$,$,$);
    \\#11=IFCWALL('2SeqB00000000000000000',#5,'B',$,$,$,$,$,$);
    \\#12=IFCWALL('2SeqC00000000000000000',#5,'C',$,$,$,$,$,$);
    \\#13=IFCWALL('2SeqD00000000000000000',#5,'D',$,$,$,$,$,$);
    \\#14=IFCWALL('2SeqE00000000000000000',#5,'E',$,$,$,$,$,$);
    \\#20=IFCPROPERTYSINGLEVALUE('Lab',$,IFCLABEL('l'),$);
    \\#21=IFCPROPERTYSINGLEVALUE('Txt',$,IFCTEXT('t'),$);
    \\#22=IFCPROPERTYSET('2SeqSetS0000000000000S',#5,'Pset_S',$,(#20,#21));
    \\#23=IFCRELDEFINESBYPROPERTIES('2SeqRelS0000000000000R',#5,$,$,(#10,#11,#12),#22);
    \\#30=IFCPROPERTYSINGLEVALUE('TLab',$,IFCLABEL('tl'),$);
    \\#31=IFCPROPERTYSINGLEVALUE('TTxt',$,IFCTEXT('tt'),$);
    \\#32=IFCPROPERTYSINGLEVALUE('TBool',$,IFCBOOLEAN(.T.),$);
    \\#33=IFCPROPERTYSET('2SeqSetT0000000000000S',#5,'Pset_T',$,(#30,#31,#32));
    \\#34=IFCWALLTYPE('2SeqTypeT000000000000T',#5,'T',$,$,(#33),$,$,$,.STANDARD.);
    \\#35=IFCRELDEFINESBYTYPE('2SeqRelT0000000000000R',#5,$,$,(#13),#34);
    \\ENDSEC;
    \\END-ISO-10303-21;
    \\
;
const S = struct {
    const A = "2SeqA00000000000000000";
    const B = "2SeqB00000000000000000";
    const D = "2SeqD00000000000000000";
    const E = "2SeqE00000000000000000";
    const T = "2SeqTypeT000000000000T";
};

fn boolean(arena: std.mem.Allocator, v: bool) ![]const u8 {
    return std.fmt.allocPrint(arena, "{{\"kind\":\"boolean\",\"value\":{}}}", .{v});
}
fn typedText(arena: std.mem.Allocator, text: []const u8) ![]const u8 {
    return std.fmt.allocPrint(arena, "{{\"kind\":\"typed\",\"type\":\"IFCTEXT\",\"value\":{{\"kind\":\"string\",\"value\":\"{s}\"}}}}", .{text});
}
const omitted_value = "{\"kind\":\"omitted\"}";

/// The layer's array of the canonical report, re-serialised for comparison.
fn reportLayer(s: std.mem.Allocator, applied: *Applied, layer_index: usize) ![]const u8 {
    const json = try applied.report();
    defer a.free(json);
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, s, json, .{});
    const layers = parsed.object.get("layers").?.array;
    return std.json.Stringify.valueAlloc(s, layers.items[layer_index], .{});
}

const Stage = []const []const u8;

/// Section 3.3's oracle: each stage applies its layer, with the chain's seed and mode, to the
/// previous stage's exported and reopened output. The chain applies the published layers (each
/// earlier stage's layer without its refused edits) plus the new raw layer to the base in one
/// call. At every stage they must agree on emission, bytes, the new layer's report rows, that
/// layer's mints and the union of affected products, and no earlier chain row may be refused.
fn expectOracle(s: std.mem.Allocator, source: []const u8, stages: []const Stage, modes: []const list.Mode, seed: [16]u8) !void {
    return expectOracleWith(s, source, stages, modes, seed, .{});
}

const OracleOptions = struct {
    /// Require section 3.3's third normalisation at this stage (the case really occurs).
    blank_lines_at: ?usize = null,
};

fn blankLines(bytes: []const u8) usize {
    var n: usize = 0;
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    while (lines.next()) |line| {
        if (std.mem.trim(u8, line, " \t\r").len == 0) n += 1;
    }
    return n;
}

/// `bytes` with every record's Express ID replaced by its ordinal in the file, in definitions
/// and in references outside strings (one record per line).
fn renumbered(s: std.mem.Allocator, bytes: []const u8) ![]const u8 {
    var ordinal: std.AutoHashMapUnmanaged(u64, usize) = .empty;
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    while (lines.next()) |line| {
        if (line.len < 2 or line[0] != '#') continue;
        const at = std.mem.indexOfScalar(u8, line, '=') orelse continue;
        const id = std.fmt.parseInt(u64, line[1..at], 10) catch continue;
        try ordinal.put(s, id, ordinal.count() + 1);
    }
    var out: std.ArrayList(u8) = .empty;
    var quoted = false;
    var i: usize = 0;
    while (i < bytes.len) : (i += 1) {
        const c = bytes[i];
        if (c == '\'') quoted = !quoted;
        if (quoted or c != '#' or i + 1 >= bytes.len or !std.ascii.isDigit(bytes[i + 1])) {
            try out.append(s, c);
            continue;
        }
        var j = i + 1;
        while (j < bytes.len and std.ascii.isDigit(bytes[j])) j += 1;
        const id = try std.fmt.parseInt(u64, bytes[i + 1 .. j], 10);
        if (ordinal.get(id)) |n| try out.print(s, "#r{d}", .{n}) else try out.appendSlice(s, bytes[i..j]);
        i = j - 1;
    }
    return out.items;
}

/// Lines of `bytes` that hold more than whitespace, joined with newlines.
fn withoutBlankLines(s: std.mem.Allocator, bytes: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    while (lines.next()) |line| {
        if (std.mem.trim(u8, line, " \t\r").len == 0) continue;
        try out.appendSlice(s, line);
        try out.append(s, '\n');
    }
    return out.items;
}

fn expectOracleWith(s: std.mem.Allocator, source: []const u8, stages: []const Stage, modes: []const list.Mode, seed: [16]u8, options: OracleOptions) !void {
    var current: []const u8 = source;
    var published: std.ArrayList([]const u8) = .empty;
    var affected: std.AutoArrayHashMapUnmanaged(u64, void) = .empty;
    for (stages, modes, 0..) |entries, mode, k| {
        errdefer {
            std.debug.print("oracle stage {d} of {d}, mode {t}\n", .{ k, stages.len, mode });
            for (stages[0 .. k + 1], modes[0 .. k + 1], 0..) |st, m, j| for (st) |e| std.debug.print("  stage {d} ({t}): {s}\n", .{ j, m, e });
        }
        const raw = try layer(s, entries);
        const stage_base = try Base.open(current);
        defer stage_base.deinit();
        var stage = try applyTo(stage_base, &.{raw}, .{ .mode = mode, .seed = seed });
        defer stage.deinit();
        const chain_base = try Base.open(source);
        defer chain_base.deinit();
        var chain = try applyTo(chain_base, try std.mem.concat(s, []const u8, &.{ published.items, &.{raw} }), .{ .mode = mode, .seed = seed });
        defer chain.deinit();
        try eq(stage.run.emitted, chain.run.emitted);
        for (chain.run.engine.edits.items) |e| if (e.layer < k) try eq(list.Reason.none, e.reason);
        try std.testing.expectEqualStrings(try reportLayer(s, &stage, 0), try reportLayer(s, &chain, k));
        if (!stage.run.emitted) return; // A failed stage publishes nothing; the chain ends here.
        // Section 3.3's third normalisation: a row an earlier layer created and this layer deletes
        // was a base row of the reopened file, so the export keeps a whitespace-only line where it
        // was; the chain never wrote it. Then, and only then, the bytes differ: by such lines, and
        // (E9) by the Express IDs of rows created after them, since the chain keeps the deleted
        // rows' IDs reserved and the reopened file reuses them. Compare those stages without
        // blank lines and with IDs renumbered in file order.
        if (options.blank_lines_at == k) try std.testing.expect(!std.mem.eql(u8, &stage.digest, &chain.digest));
        if (!std.mem.eql(u8, &stage.digest, &chain.digest)) {
            try std.testing.expect(blankLines(stage.bytes) > blankLines(chain.bytes));
            try std.testing.expectEqualStrings(try renumbered(s, try withoutBlankLines(s, stage.bytes)), try renumbered(s, try withoutBlankLines(s, chain.bytes)));
        }
        const mints = chain.run.mints;
        try std.testing.expect(mints.len >= stage.run.mints.len);
        for (stage.run.mints, mints[mints.len - stage.run.mints.len ..]) |m, c| try std.testing.expectEqualSlices(u8, &m.id, &c.id);
        for (stage.run.affected) |id| try affected.put(s, id, {});
        const expected = try s.dupe(u64, affected.keys());
        std.mem.sort(u64, expected, {}, std.sort.asc(u64));
        try std.testing.expectEqualSlices(u64, expected, chain.run.affected);
        // Publish: the stage's layer without its refused edits, in order.
        var kept: std.ArrayList([]const u8) = .empty;
        for (entries, 0..) |entry, i| {
            if (stage.reason(0, @intCast(i)) == .none) try kept.append(s, entry);
        }
        try published.append(s, try layer(s, kept.items));
        current = try s.dupe(u8, stage.bytes);
    }
}

/// Edits over every atom of the matrix: targets A, B, D, E and T; an own property (Pset_S.Lab),
/// a type-only one (Pset_T.TBool) and a missing one (Pset_S.New); string, Boolean, $, typed
/// IFCTEXT and valueType IFCIDENTIFIER values; both scopes; fill or not. Plus Name set and clear,
/// Remove of an own, a type, an inherited and an absent set, and Delete.
fn seqAtoms(s: std.mem.Allocator) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    const targets = [_][]const u8{ S.A, S.B, S.D, S.E, S.T };
    const keys = [_][2][]const u8{ .{ "Pset_S", "Lab" }, .{ "Pset_T", "TBool" }, .{ "Pset_S", "New" } };
    for (targets) |t| {
        for (keys) |k| {
            const values = [_]struct { []const u8, ?[]const u8 }{
                .{ try str(s, "v"), null },
                .{ try boolean(s, false), null },
                .{ omitted_value, null },
                .{ try typedText(s, "w"), null },
                .{ try str(s, "x"), "IFCIDENTIFIER" },
            };
            for (values) |v| for ([_]bool{ false, true }) |shared| for ([_]bool{ false, true }) |fill| {
                try out.append(s, try prop(s, t, k[0], k[1], v[0], .{ .shared = shared, .fill = fill, .value_type = v[1] }));
            };
        }
        try out.append(s, try attr(s, t, "Name", try str(s, "n"), .{}));
        try out.append(s, try attr(s, t, "Description", omitted_value, .{}));
    }
    try out.append(s, try remove(s, S.A, "Pset_S"));
    try out.append(s, try remove(s, S.T, "Pset_T"));
    try out.append(s, try remove(s, S.D, "Pset_T"));
    try out.append(s, try remove(s, S.E, "Pset_N"));
    try out.append(s, try delete(s, S.B));
    try out.append(s, try delete(s, S.E));
    return out.items;
}

test "edit list chains: 2,000 random three- to five-stage chains match the oracle" {
    var arena: std.heap.ArenaAllocator = .init(a);
    defer arena.deinit();
    const s = arena.allocator();
    const atoms = try seqAtoms(s);
    var prng: std.Random.DefaultPrng = .init(0x5e9e);
    const random = prng.random();
    for (0..2000) |_| {
        var scratch: std.heap.ArenaAllocator = .init(a);
        defer scratch.deinit();
        const t = scratch.allocator();
        const count = random.intRangeAtMost(usize, 3, 5);
        const stages = try t.alloc(Stage, count);
        const modes = try t.alloc(list.Mode, count);
        for (stages, modes) |*stage, *mode| {
            const edits = try t.alloc([]const u8, random.intRangeAtMost(usize, 1, 3));
            for (edits) |*e| e.* = atoms[random.uintLessThan(usize, atoms.len)];
            stage.* = edits;
            mode.* = if (random.boolean()) .fail else .skip;
        }
        try expectOracle(t, seq_fixture, stages, modes, @splat(3));
    }
}

// ---------------------------------------------------------------- E8 shared base index

fn sharedLayers(s: std.mem.Allocator, n: usize) ![]const []const u8 {
    const walls = [_][]const u8{ G.A, G.B, G.C, G.D, G.F, G.H };
    const layers = try s.alloc([]const u8, n);
    for (layers, 0..) |*out, i| {
        const wall = walls[i % walls.len];
        const value = try str(s, try std.fmt.allocPrint(s, "v{d}", .{i}));
        out.* = try layer(s, &.{
            try prop(s, wall, "Pset_Shared", "Category", value, .{ .shared = i % 3 == 0 }),
            try prop(s, walls[(i + 1) % walls.len], "Pset_Layer", "N", value, .{}),
            try attr(s, wall, "Description", value, .{}),
        });
    }
    return layers;
}

test "E8: overlays borrow one base segment and write the unshared bytes" {
    var arena: std.heap.ArenaAllocator = .init(a);
    defer arena.deinit();
    const s = arena.allocator();
    const base = try Base.open(fixture);
    defer base.deinit();
    const layers = try sharedLayers(s, 3);
    try eq(@as(u32, 0), base.owner.reference_shared.builds);
    var first = try applyTo(base, layers, .{});
    defer first.deinit();
    try eq(@as(u32, 1), base.owner.reference_shared.builds);
    var second = try applyTo(base, layers, .{});
    defer second.deinit();
    // The second overlay built no base segment.
    try eq(@as(u32, 1), base.owner.reference_shared.builds);
    try std.testing.expect(second.model.overlay.reference_index != null);
    const template = &base.owner.reference_shared.template.?;
    try eq(template.holders.ptr, second.model.overlay.reference_index.?.holders.ptr);
    try std.testing.expect(template.filter.ptr != second.model.overlay.reference_index.?.filter.ptr);
    var control = try applySharing(base, layers, .{}, false);
    defer control.deinit();
    try eq(@as(u32, 1), base.owner.reference_shared.builds);
    try std.testing.expectEqualSlices(u8, control.bytes, first.bytes);
    try std.testing.expectEqualSlices(u8, control.bytes, second.bytes);
}

test "E8: disposal order is free between a frozen base and its overlays" {
    var arena: std.heap.ArenaAllocator = .init(a);
    defer arena.deinit();
    const s = arena.allocator();
    const layers = try sharedLayers(s, 2);
    const base = try Base.open(fixture);
    var first = try applyTo(base, layers, .{});
    var second = try applyTo(base, layers, .{});
    // The base goes first; the overlays keep the segment alive.
    base.deinit();
    try std.testing.expectEqualSlices(u8, first.bytes, second.bytes);
    first.deinit();
    const again = try saveBytes(second.model);
    defer a.free(again);
    try std.testing.expectEqualSlices(u8, second.bytes, again);
    second.deinit();
}

const ConcurrentApply = struct {
    base: Base,
    layers: []const []const u8,
    digest: [32]u8 = undefined,
    failed: ?anyerror = null,

    fn run(self: *ConcurrentApply) void {
        var applied = applyTo(self.base, self.layers, .{}) catch |err| {
            self.failed = err;
            return;
        };
        defer applied.deinit();
        self.digest = applied.digest;
    }
};

test "E8: concurrent open_overlay and apply over one frozen base" {
    var arena: std.heap.ArenaAllocator = .init(a);
    defer arena.deinit();
    const s = arena.allocator();
    const base = try Base.open(fixture);
    defer base.deinit();
    const layers = try sharedLayers(s, 4);
    var control = try applySharing(base, layers, .{}, false);
    defer control.deinit();
    try eq(@as(u32, 0), base.owner.reference_shared.builds);
    var jobs: [8]ConcurrentApply = @splat(.{ .base = base, .layers = layers });
    var threads: [jobs.len]std.Thread = undefined;
    for (&threads, &jobs) |*thread, *job| thread.* = try std.Thread.spawn(.{}, ConcurrentApply.run, .{job});
    for (threads) |thread| thread.join();
    for (jobs) |job| {
        if (job.failed) |err| return err;
        try std.testing.expectEqualSlices(u8, &control.digest, &job.digest);
    }
    try eq(@as(u32, 1), base.owner.reference_shared.builds);
}

test "E8: an 80-layer chain over a shared segment equals the unshared chain" {
    var arena: std.heap.ArenaAllocator = .init(a);
    defer arena.deinit();
    const s = arena.allocator();
    const base = try Base.open(fixture);
    defer base.deinit();
    const layers = try sharedLayers(s, 80);
    var shared = try applyTo(base, layers, .{});
    defer shared.deinit();
    var control = try applySharing(base, layers, .{}, false);
    defer control.deinit();
    try std.testing.expectEqualSlices(u8, control.bytes, shared.bytes);
    try eq(@as(u32, 1), base.owner.reference_shared.builds);
    // The last layer's values win.
    try std.testing.expectEqualStrings("IFCLABEL('v79')", (try shared.value(12, "Pset_Layer", "N")).?);
    // Every sync left the dense dirty list empty.
    try eq(@as(usize, 0), shared.model.overlay.reference_dirty_rows.items.len);
}

/// Output digests (zero seed). They pin the fresh-process requirement: every
/// run, and the C driver in its own process, must reproduce them. Read by
/// bench/bindings-edit/abi-smoke.py and packages/dotnet/Tests/EditTests.cs.
pub const golden = struct {
    pub const model_1_shared = "7f6938f9ffe5334389fc0086895ab7f673903ba285a1e99561bb37e0f0f2417d";
    pub const model_1_spelled = "0cb9b930ae7f1d8b8c553d9f0c70091fe97c6dd24c1d3c6698308d8ed55f45b8";
    pub const model_149_fixture = "3c8f234556549b2c4996e97f5b37339955aa6e57dd0844aa9f04b87af8efa2ca";
    pub const model_149_thousand = "7049f8e5215f9f48a71d1c7034ee3c646bb301228c55ca84f4c227a19667a4a6";
    pub const model_1_thousand = "7fb4c67264a716a18fe3a0427846c8d8d65d8afd134f6150508541e82a072a83";
};
