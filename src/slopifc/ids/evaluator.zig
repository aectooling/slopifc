const std = @import("std");

const ir = @import("ir.zig");
const nfa = @import("nfa.zig");
const reports = @import("report.zig");
pub fn Engine(comptime support: type) type {
    return struct {
        const Report = reports.Report(support);
        const pin = support.pin;
        const lazy = support.lazy;
        const strings = support.strings;
        const routing = support.routing;
        const ev = support.evidence;
        const units = support.units;
        const Control = support.control.Control;
        const Counter = support.counter.Counter;
        const Row = pin.Row;
        const eq = std.mem.eql;
        const ci = std.ascii.eqlIgnoreCase;
        const Result = enum { missing, mismatch, match };
        // Classification references are often shared by a whole type. Keep the
        // failed matcher and its evidence together, including on cache hits.
        const Classification = struct { result: Result, matcher: u32, actual: ?[]const u8 };
        pub const Options = struct { max_failures: u32 = 10000, work_budget: u64 = std.math.maxInt(u64), memory_limit: u64 = 64 * 1024 * 1024, control: Control = .{} };
        const Value = struct { text: []const u8, number: ?f64 = null, integer: ?i64 = null, insensitive: bool = false, boolean: bool = false };
        const Field = struct { set: []const u8, name: []const u8, row: Row, attribute: ?u16 = null };
        const Context = struct {
            a: std.mem.Allocator,
            b: *const pin.Borrow,
            p: ir.Program,
            opt: Options,
            r: *Report,
            work: u64 = 0,
            table: ev.TypeTable = undefined,
            evidence: ev.Evidence = undefined,
            unit: units.Units = .{},
            edges: []const routing.Edge = &.{},
            offsets: []u32 = &.{},
            fields: std.AutoHashMapUnmanaged(u32, []const Field) = .empty,
            memo: std.AutoHashMapUnmanaged(u64, Result) = .empty,
            classifications: std.AutoHashMapUnmanaged(u64, Classification) = .empty,
            expected: u32 = 0,
            actual: ?[]const u8 = null,
            fn edgesOf(c: *Context, slot: u32) []const routing.Edge {
                if (c.offsets.len == 0) return &.{};
                return c.edges[c.offsets[slot]..c.offsets[slot + 1]];
            }
            fn collectEdges(c: *Context, plan: routing.Spec, row: Row, edges: *std.ArrayList(routing.Edge)) !void {
                const target = if (plan.target_attr == ev.none16) row.slot else blk: {
                    const ref = c.val(row, plan.target_attr) orelse return;
                    if (ref.kind != .ref) return;
                    break :blk (c.b.byId(ref.ref) orelse return).slot;
                };
                const members = c.val(row, plan.member_attr) orelse return;
                var it = lazy.ElementIterator.init(if (members.kind == .list) members.inner else members.text);
                while (it.next()) |raw| {
                    try c.charge(1);
                    const ref = lazy.scan(raw) orelse continue;
                    if (ref.kind != .ref) continue;
                    const member = c.b.byId(ref.ref) orelse continue;
                    try edges.append(c.a, .{ .member = member.slot, .target = target, .rel = row.slot, .role = plan.role_member });
                    c.offsets[member.slot + 1] += 1;
                }
            }
            fn charge(c: *Context, n: u64) !void {
                if (n > c.opt.work_budget - c.work) return error.WorkLimit;
                const before = c.work;
                c.work += n;
                if (before == 0 or before >> 8 != c.work >> 8) try c.opt.control.check(.walk, 0);
            }
            fn integerType(dt: []const u8) bool {
                return ci(dt, "INTEGER") or ci(dt, "IFCINTEGER") or ci(dt, "IFCPOSITIVEINTEGER");
            }
            fn simple(c: *Context, index: u32) ?[]const u8 {
                const m = c.p.matchers[index];
                return if (m[0] == @backingInt(ir.Op.simple) and m[3] == 0) c.p.string(m[1]) else null;
            }
            fn integerValueIndex(c: *Context, entity_type: ?u16, f: ir.Facet) ?u32 {
                if (f[0] == @backingInt(ir.Kind.property) and integerType(c.p.string(f[5]))) return f[4];
                if (f[0] != @backingInt(ir.Kind.attribute)) return null;
                const t = entity_type orelse return null;
                const schema = c.b.schema();
                const ix = schema.attrIndex(t, c.simple(f[2]) orelse return null) orelse return null;
                return if (schema.attributeKindAt(t, ix) == .integer) f[3] else null;
            }
            fn match(c: *Context, index: u32, v: Value) !bool {
                if (index == 0) return true;
                var i = index;
                var enumeration: ?bool = null;
                var pattern: ?bool = null;
                while (true) : (i += 1) {
                    try c.charge(1);
                    const m = c.p.matchers[i];
                    const op: ir.Op = @fromBackingInt(@intCast(m[0]));
                    // The compilers place the complete enumeration group first.
                    if (op != .enumeration and enumeration == false) return false;
                    if (pattern == true and switch (op) {
                        .prefix, .suffix, .contains, .pattern => true,
                        else => false,
                    }) {
                        if (m[3] == 0) return true;
                        continue;
                    }
                    const s = if (op == .pattern) "" else c.p.string(m[1]);
                    const ok = switch (op) {
                        .any => true,
                        .simple, .enumeration => blk: {
                            if (v.integer) |x| {
                                const y = support.tokenizer.parseI64Decimal(s) orelse break :blk false;
                                break :blk x == y;
                            }
                            if (v.number) |x| {
                                const y = support.tokenizer.parseFiniteF64(s) orelse break :blk false;
                                // Inclusive IDS bounds are relative to the requested value.
                                // Round the tolerance outward to retain decimal endpoints.
                                const tolerance = std.math.nextAfter(f64, 1e-6 * @abs(y) + 1e-6, std.math.inf(f64));
                                break :blk x >= y - tolerance and x <= y + tolerance;
                            }
                            if (v.boolean) break :blk if (ci(v.text, "T")) eq(u8, s, "true") or eq(u8, s, "1") else eq(u8, s, "false") or eq(u8, s, "0");
                            break :blk if (v.insensitive) ci(v.text, s) else eq(u8, v.text, s);
                        },
                        .minInclusive, .minExclusive, .maxInclusive, .maxExclusive => blk: {
                            const x = v.number orelse support.tokenizer.parseFiniteF64(v.text) orelse break :blk false;
                            const y = support.tokenizer.parseFiniteF64(s) orelse break :blk false;
                            break :blk switch (op) {
                                .minInclusive => x >= y,
                                .minExclusive => x > y,
                                .maxInclusive => x <= y,
                                else => x < y,
                            };
                        },
                        .length, .minLength, .maxLength => blk: {
                            const x = std.unicode.utf8CountCodepoints(v.text) catch break :blk false;
                            const y = std.fmt.parseInt(u32, s, 10) catch break :blk false;
                            break :blk switch (op) {
                                .length => x == y,
                                .minLength => x >= y,
                                else => x <= y,
                            };
                        },
                        .prefix => v.number == null and !v.boolean and std.mem.startsWith(u8, v.text, s) and std.mem.indexOfAny(u8, v.text, "\r\n") == null,
                        .suffix => v.number == null and !v.boolean and std.mem.endsWith(u8, v.text, s) and std.mem.indexOfAny(u8, v.text, "\r\n") == null,
                        .contains => v.number == null and !v.boolean and std.mem.indexOf(u8, v.text, s) != null and std.mem.indexOfAny(u8, v.text, "\r\n") == null,
                        .pattern => blk: {
                            if (v.number != null or v.boolean) break :blk false;
                            try c.charge(@as(u64, v.text.len) * m[2]);
                            break :blk try nfa.matchesControlled(c.p.states[m[1]..][0..m[2]], v.text, c.opt.control);
                        },
                        .unsupported_pattern => return error.UnsupportedPattern,
                    };
                    switch (op) {
                        .enumeration => enumeration = (enumeration orelse false) or ok,
                        .prefix, .suffix, .contains, .pattern => pattern = (pattern orelse false) or ok,
                        else => if (!ok) return false,
                    }
                    if (m[3] == 0) return (enumeration orelse true) and (pattern orelse true);
                }
            }
            fn val(c: *Context, row: Row, index: u32) ?lazy.Value {
                return lazy.scan(c.b.attribute(row, index) orelse return null);
            }
            fn named(c: *Context, row: Row, name: []const u8) ?lazy.Value {
                return c.val(row, c.b.schema().attrIndex(row.type_id, name) orelse return null);
            }
            fn decoded(c: *Context, v: lazy.Value) ![]const u8 {
                return if (try strings.decodeOwnedIfNeeded(c.a, v.payload)) |o| o.text else v.payload;
            }
            fn text(c: *Context, v: ?lazy.Value) ![]const u8 {
                const x = v orelse return "";
                return switch (x.kind) {
                    .string => try c.decoded(x),
                    .enum_ => x.payload,
                    else => "",
                };
            }
            fn scalar(c: *Context, v: lazy.Value, idx: u32, dt: []const u8, unit: units.Unit) anyerror!Result {
                return c.scalarAt(v, idx, dt, unit, 0);
            }
            fn scalarAt(c: *Context, v: lazy.Value, idx: u32, dt: []const u8, unit: units.Unit, depth: usize) anyerror!Result {
                if (depth >= 64) return .mismatch;
                switch (v.kind) {
                    .omitted, .derived => return .missing,
                    .typed => return c.scalarAt(lazy.scan(v.inner) orelse return .missing, idx, v.payload, unit, depth + 1),
                    .list => {
                        var it = lazy.ElementIterator.init(v.inner);
                        var res: Result = .missing;
                        while (it.next()) |e| {
                            try c.charge(1);
                            const x = try c.scalarAt(lazy.scan(e) orelse continue, idx, dt, unit, depth + 1);
                            if (x == .match) return x;
                            if (x != .missing) res = x;
                        }
                        return res;
                    },
                    else => {},
                }
                const t = if (v.kind == .string) try c.decoded(v) else if (v.kind == .enum_) v.payload else v.text;
                if (t.len == 0 or (v.kind == .enum_ and ci(t, "U") and (ci(dt, "IFCLOGICAL") or ci(dt, "LOGICAL")))) return .mismatch;
                c.actual = t;
                const num: ?f64 = switch (v.kind) {
                    .integer => @floatFromInt(v.integer),
                    .real => v.real,
                    else => null,
                };
                // A measure may use an integer STEP token and still need unit conversion.
                const integer = integerType(dt);
                if (integer and v.kind != .integer) return .mismatch;
                return if (try c.match(idx, .{
                    .text = t,
                    .number = if (num) |x| x * unit.scale + unit.offset else null,
                    .integer = if (integer) v.integer else null,
                    .insensitive = v.kind == .enum_,
                    .boolean = ci(dt, "IFCBOOLEAN") or ci(dt, "IFCLOGICAL") and !ci(t, "U"),
                })) .match else .mismatch;
            }
            // IFC2X3 has type products whose corresponding occurrence class
            // did not yet exist. A generic occurrence can carry that exact
            // logical class through its assigned type (e.g. IfcAirTerminal).
            fn canMapType(c: *Context, matcher: u32) bool {
                if (c.b.schema() != .ifc2x3) return false;
                const m = c.p.matchers[matcher];
                return m[0] != 1 or c.b.schema().entityIndex(c.p.string(m[1])) == null;
            }
            fn mappedName(c: *Context, row: Row, matcher: u32) !bool {
                if (!c.table.flagsOf(row.type_id).product or !c.canMapType(matcher)) return false;
                for (c.edgesOf(row.slot)) |e| {
                    if (e.role != .type) continue;
                    const assigned = c.b.rowAt(e.target) orelse continue;
                    if (!c.table.flagsOf(assigned.type_id).type_product) continue;
                    const name = c.table.typeName(assigned.type_id);
                    const len = if (std.mem.endsWith(u8, name, "TYPE")) name.len - 4 else if (std.mem.endsWith(u8, name, "STYLE")) name.len - 5 else continue;
                    const logical = name[0..len];
                    if (c.b.schema().entityIndex(logical) == null and try c.match(matcher, .{ .text = logical })) return true;
                }
                return false;
            }
            noinline fn entity(c: *Context, row: Row, name: u32, pre: u32) !Result {
                @branchHint(.cold);
                if (!try c.match(name, .{ .text = c.table.typeName(row.type_id) }) and !try c.mappedName(row, name)) return .mismatch;
                if (pre == 0) return .match;
                var target = row;
                var value = try c.text(c.named(target, "PredefinedType"));
                if (value.len == 0 or ci(value, "NOTDEFINED")) for (c.edgesOf(row.slot)) |e| {
                    if (e.role == .type) {
                        target = c.b.rowAt(e.target) orelse continue;
                        value = try c.text(c.named(target, "PredefinedType"));
                        break;
                    }
                };
                const custom = ci(value, "USERDEFINED");
                if (custom) {
                    if (try c.match(pre, .{ .text = value })) return .match;
                    value = try c.text(c.named(target, "ElementType") orelse c.named(target, "ProcessType") orelse c.named(target, "ObjectType"));
                }
                return if (value.len != 0 and try c.match(pre, .{ .text = value })) .match else .mismatch;
            }
            noinline fn setFields(c: *Context, set: Row) ![]const Field {
                @branchHint(.cold);
                if (c.fields.get(set.slot)) |f| return f;
                var out: std.ArrayList(Field) = .empty;
                const flags = c.table.flagsOf(set.type_id);
                const name = try c.text(c.named(set, "Name"));
                const value = if (flags.property_set) c.val(set, 4) else if (flags.element_quantity) c.val(set, 5) else c.named(set, "Properties") orelse c.named(set, "ExtendedProperties");
                if (value) |list| {
                    var it = lazy.ElementIterator.init(list.inner);
                    while (it.next()) |raw| {
                        try c.charge(1);
                        const ref = lazy.scan(raw) orelse continue;
                        const row = c.b.byId(ref.ref) orelse continue;
                        try out.append(c.a, .{ .set = name, .name = try c.text(c.val(row, 0)), .row = row });
                    }
                }
                if (value == null and flags.pset_definition) {
                    for (4..@max(4, c.b.schema().totalAttributeCount(set.type_id))) |i| {
                        const ix: u16 = @intCast(i);
                        const key = c.b.schema().attributeNameAt(set.type_id, ix) orelse continue;
                        try out.append(c.a, .{ .set = name, .name = key, .row = set, .attribute = ix });
                    }
                }
                try c.fields.put(c.a, set.slot, out.items);
                return out.items;
            }
            fn propertyValue(c: *Context, f: ir.Facet, row: Row) !Result {
                @branchHint(.cold);
                const typ = c.table.typeName(row.type_id);
                const quant = std.mem.startsWith(u8, typ, "IFCQUANTITY");
                const bounded = eq(u8, typ, "IFCPROPERTYBOUNDEDVALUE");
                const list = eq(u8, typ, "IFCPROPERTYLISTVALUE");
                const enumeration = eq(u8, typ, "IFCPROPERTYENUMERATEDVALUE");
                const table = eq(u8, typ, "IFCPROPERTYTABLEVALUE");
                if (!table and !quant and !bounded and !list and !enumeration and !eq(u8, typ, "IFCPROPERTYSINGLEVALUE")) return .mismatch;
                const values = if (table) &[_]u8{ 2, 3 } else if (bounded) &[_]u8{ 2, 3, 5 } else if (quant) &[_]u8{3} else &[_]u8{2};
                var result: Result = .missing;
                for (values) |index| {
                    const v = c.val(row, index) orelse continue;
                    if (v.kind == .omitted or v.kind == .derived) continue;
                    const first = if (v.kind == .list) v.child(0) orelse continue else v;
                    const dt = if (first.kind == .typed) first.payload else c.b.schema().attributeTypeNameAt(row.type_id, index) orelse "";
                    if (c.p.string(f[5]).len != 0 and !ci(dt, c.p.string(f[5]))) {
                        result = .mismatch;
                        continue;
                    }
                    var buf: [64]u8 = undefined;
                    var u = if (units.measureUnitType(&buf, dt)) |key| c.unit.get(key) else units.Unit{};
                    if (!enumeration) if (c.val(row, if (table) @as(u32, index) + 3 else if (quant) 2 else if (bounded) 4 else 3)) |ref| {
                        if (ref.kind == .ref) if (c.b.byId(ref.ref)) |unit_row| {
                            u = try units.resolveUnit(&c.evidence, unit_row, 0);
                        };
                    };
                    result = try c.scalar(v, f[4], dt, u);
                    if (result == .match) return result;
                }
                return result;
            }
            fn inspectSet(c: *Context, f: ir.Facet, set: Row, direct: []const Field) !Result {
                @branchHint(.cold);
                var result: Result = .missing;
                outer: for (try c.setFields(set)) |field| {
                    try c.charge(1);
                    if (!try c.match(f[2], .{ .text = field.set }) or !try c.match(f[3], .{ .text = field.name })) continue;
                    for (direct) |d| if (eq(u8, d.set, field.set) and eq(u8, d.name, field.name)) continue :outer;
                    const r = if (field.attribute) |ix| blk: {
                        const dt = c.b.schema().attributeTypeNameAt(field.row.type_id, ix) orelse "";
                        if (c.p.string(f[5]).len != 0 and !ci(c.p.string(f[5]), dt)) break :blk Result.mismatch;
                        var buf: [64]u8 = undefined;
                        const unit = if (units.measureUnitType(&buf, dt)) |key| c.unit.get(key) else units.Unit{};
                        break :blk try c.scalar(c.val(field.row, ix) orelse continue, f[4], dt, unit);
                    } else try c.propertyValue(f, field.row);
                    if (r == .mismatch) return r;
                    if (r == .match) result = r;
                }
                return result;
            }
            // A restriction can select several distinct set names. Every selected
            // set must contribute a matching property. Occurrence and type sets
            // of the same name form one effective set.
            const SetResults = std.StringHashMapUnmanaged(bool);
            fn trackSet(c: *Context, sets: *SetResults, matcher: u32, set: Row, result: Result) !void {
                if (c.p.matchers[matcher][0] == 1) return;
                const name = try c.text(c.named(set, "Name"));
                if (try c.match(matcher, .{ .text = name })) {
                    const entry = try sets.getOrPut(c.a, name);
                    entry.value_ptr.* = result == .match or (entry.found_existing and entry.value_ptr.*);
                }
            }
            fn setResult(sets: *SetResults, result: Result) Result {
                if (result == .match) {
                    var it = sets.valueIterator();
                    while (it.next()) |found| if (!found.*) return .mismatch;
                }
                return result;
            }
            fn property(c: *Context, fi: u32, row: Row) !Result {
                @branchHint(.cold);
                const f = c.p.facets[fi];
                var direct: std.ArrayList(Field) = .empty;
                var sets_matched: SetResults = .empty;
                var result: Result = .missing;
                var target = row;
                for (c.edgesOf(row.slot)) |edge| {
                    try c.charge(1);
                    const dest = c.b.rowAt(edge.target) orelse continue;
                    if (edge.role == .type) target = dest;
                    if (edge.role != .properties) continue;
                    const r = try c.inspectSet(f, dest, &.{});
                    if (r == .mismatch) return r;
                    try c.trackSet(&sets_matched, f[2], dest, r);
                    if (r == .match) result = r;
                    try direct.appendSlice(c.a, try c.setFields(dest));
                }
                if (!c.table.flagsOf(target.type_id).type_object) return setResult(&sets_matched, result);
                const key = (@as(u64, fi) << 32) | target.slot;
                if (direct.items.len == 0) if (c.memo.get(key)) |cached| return cached;
                if (c.val(target, 5)) |sets| {
                    var it = lazy.ElementIterator.init(sets.inner);
                    while (it.next()) |raw| {
                        try c.charge(1);
                        const ref = lazy.scan(raw) orelse continue;
                        const set = c.b.byId(ref.ref) orelse continue;
                        const r = try c.inspectSet(f, set, direct.items);
                        if (r == .mismatch) return r;
                        try c.trackSet(&sets_matched, f[2], set, r);
                        if (r == .match) result = r;
                    }
                }
                result = setResult(&sets_matched, result);
                if (direct.items.len == 0) try c.memo.put(c.a, key, result);
                return result;
            }
            fn classification(c: *Context, f: ir.Facet, first: Row) !Classification {
                @branchHint(.cold);
                var row = first;
                var matched = f[2] == 0;
                var code: ?[]const u8 = null;
                var path: [16]u32 = undefined;
                for (0..path.len) |depth| {
                    try c.charge(1);
                    if (std.mem.indexOfScalar(u32, path[0..depth], row.slot) != null) break;
                    path[depth] = row.slot;
                    if (eq(u8, c.table.typeName(row.type_id), "IFCCLASSIFICATION")) {
                        if (!matched) break;
                        const system = try c.text(c.named(row, "Name"));
                        return .{ .result = if (try c.match(f[3], .{ .text = system })) .match else .mismatch, .matcher = f[3], .actual = system };
                    }
                    for ([_][]const u8{ "Identification", "ItemReference", "Name" }) |field| {
                        const txt = try c.text(c.named(row, field));
                        if (txt.len == 0) continue;
                        if (code == null) code = txt;
                        if (try c.match(f[2], .{ .text = txt })) {
                            code = txt;
                            matched = true;
                        }
                    }
                    if (matched and f[3] == 0) return .{ .result = .match, .matcher = f[2], .actual = code };
                    const ref = c.named(row, "ReferencedSource") orelse break;
                    row = c.b.byId(ref.ref) orelse break;
                }
                return if (matched)
                    .{ .result = .mismatch, .matcher = f[3], .actual = null }
                else
                    .{ .result = .mismatch, .matcher = f[2], .actual = code };
            }
            fn material(c: *Context, f: ir.Facet, row: Row, path: *[64]u32, depth: usize) anyerror!Result {
                @branchHint(.cold);
                try c.charge(1);
                if (depth == 64 or std.mem.indexOfScalar(u32, path[0..depth], row.slot) != null) return .mismatch;
                path[depth] = row.slot;
                if (f[2] == 0) return .match;
                for ([_][]const u8{ "Name", "LayerSetName", "Category" }) |attr| {
                    const txt = try c.text(c.named(row, attr));
                    if (txt.len > 0 and try c.match(f[2], .{ .text = txt })) return .match;
                }
                for ([_][]const u8{ "Material", "Materials", "ForLayerSet", "MaterialLayers", "MaterialConstituents", "MaterialProfiles", "ForProfileSet" }) |attr| {
                    if (c.named(row, attr)) |v| {
                        var it = lazy.ElementIterator.init(if (v.kind == .list) v.inner else v.text);
                        while (it.next()) |raw| {
                            try c.charge(1);
                            const ref = lazy.scan(raw) orelse continue;
                            const child = c.b.byId(ref.ref) orelse continue;
                            if (try c.material(f, child, path, depth + 1) == .match) return .match;
                        }
                    }
                }
                return .mismatch;
            }
            fn associated(c: *Context, fi: u32, slot: u32, role: routing.Role) !Result {
                @branchHint(.cold);
                var result: Result = .missing;
                for (c.edgesOf(slot)) |e| {
                    try c.charge(1);
                    if (e.role != role) continue;
                    const target = c.b.rowAt(e.target) orelse continue;
                    const key = (@as(u64, fi) << 32) | target.slot;
                    const r = if (role == .classification) blk: {
                        const entry = try c.classifications.getOrPut(c.a, key);
                        if (!entry.found_existing) entry.value_ptr.* = try c.classification(c.p.facets[fi], target);
                        const evidence = entry.value_ptr.*;
                        c.expected = evidence.matcher;
                        c.actual = evidence.actual;
                        break :blk evidence.result;
                    } else c.memo.get(key) orelse blk: {
                        var path: [64]u32 = undefined;
                        const r = try c.material(c.p.facets[fi], target, &path, 0);
                        try c.memo.put(c.a, key, r);
                        break :blk r;
                    };
                    if (r == .match) return r;
                    result = r;
                }
                return result;
            }
            fn parent(c: *Context, f: ir.Facet, slot: u32, path: *[64]u32, depth: usize) anyerror!Result {
                @branchHint(.cold);
                if (depth >= 64 or std.mem.indexOfScalar(u32, path[0..depth], slot) != null) return .missing;
                path[depth] = slot;
                const desired = f[5];
                var result: Result = .missing;
                for (c.edgesOf(slot)) |e| {
                    try c.charge(1);
                    const relation: u32 = switch (e.role) {
                        .aggregate => 1,
                        .nest => 2,
                        .group => 3,
                        .storey => 4,
                        .voids => 5,
                        .fills => 6,
                        else => continue,
                    };
                    if (desired != 0 and desired != relation) continue;
                    const row = c.b.rowAt(e.target) orelse continue;
                    result = try c.entity(row, f[2], f[3]);
                    if (result == .match) return result;
                    if ((e.role == .nest or e.role == .aggregate or desired == 0) and try c.parent(f, row.slot, path, depth + 1) == .match) return .match;
                }
                return result;
            }
            fn facet(c: *Context, fi: u32, row: Row) !Result {
                @branchHint(.cold);
                try c.charge(1);
                const f = c.p.facets[fi];
                c.expected = if (f[4] != 0) f[4] else if (f[3] != 0) f[3] else f[2];
                c.actual = null;
                switch (@as(ir.Kind, @fromBackingInt(@intCast(f[0])))) {
                    .entity => return c.entity(row, f[2], f[3]),
                    .attribute => {
                        var r: Result = .missing;
                        const schema = c.b.schema();
                        for (0..schema.totalAttributeCount(row.type_id)) |i| {
                            const ix: u16 = @intCast(i);
                            const name = schema.attributeNameAt(row.type_id, ix) orelse continue;
                            if (!try c.match(f[2], .{ .text = name })) continue;
                            const v = c.val(row, ix) orelse continue;
                            const x = try c.scalar(v, f[3], schema.attributeTypeNameAt(row.type_id, ix) orelse "", .{});
                            if (x == .match) return x;
                            if (x != .missing) r = x;
                        }
                        return r;
                    },
                    .property => return c.property(fi, row),
                    .classification, .material => {
                        const role: routing.Role = if (f[0] == 3) .material else .classification;
                        const own = try c.associated(fi, row.slot, role);
                        if (own == .match or (role == .material and own != .missing)) return own;
                        for (c.edgesOf(row.slot)) |e| if (e.role == .type) {
                            const r = try c.associated(fi, e.target, role);
                            if (r != .missing) return r;
                        };
                        return own;
                    },
                    .partOf => {
                        var path: [64]u32 = undefined;
                        return c.parent(f, row.slot, &path, 0);
                    },
                }
            }
            fn run(c: *Context) !void {
                @branchHint(.cold);
                try c.opt.control.check(.walk, 0);
                if (c.opt.work_budget == 0) return error.WorkLimit;
                if (c.opt.memory_limit == 0) return error.OutOfMemory;
                c.table = try ev.TypeTable.init(c.a, c.b.schema());
                var work: ev.Work = .{ .control = c.opt.control, .limit = c.opt.work_budget };
                const duplicates: ev.GuidSet = .empty;
                c.evidence = try ev.Evidence.init(c.a, c.b, &c.table, &work, &duplicates, 32, 8);
                const masks = try c.a.alloc(u64, c.b.schema().entityCount());
                @memset(masks, 0);
                var roles = std.EnumSet(routing.Role).empty;
                specs: for (c.p.specs, 0..) |s, i| {
                    const summary = &c.r.specs[i];
                    const app_facets = c.p.facets[s[5]..][0..s[6]];
                    const entity_type = for (app_facets) |f| {
                        if (f[0] == @backingInt(ir.Kind.entity)) break c.b.schema().entityIndex(c.simple(f[2]) orelse continue);
                    } else null;
                    for ([2][]align(1) const ir.Facet{ app_facets, c.p.facets[s[7]..][0..s[8]] }) |fs| for (fs) |f| {
                        // Typed literals must be valid even on a prohibited facet
                        // or a specification with no applicable rows.
                        const integer_index = c.integerValueIndex(entity_type, f);
                        for (f[2..5]) |start| {
                            var m = start;
                            while (true) : (m += 1) {
                                try c.charge(1);
                                const matcher = c.p.matchers[m];
                                if (integer_index == start and (matcher[0] == @backingInt(ir.Op.simple) or matcher[0] == @backingInt(ir.Op.enumeration)) and
                                    support.tokenizer.parseI64Decimal(c.p.string(matcher[1])) == null)
                                {
                                    summary.status = .fail;
                                    continue :specs;
                                }
                                if (c.p.matchers[m][0] == 14) summary.status = .unsupported_pattern;
                                if (c.p.matchers[m][3] == 0) break;
                            }
                        }
                        switch (f[0]) {
                            0 => if (f[3] != 0 or c.canMapType(f[2])) {
                                roles.insert(.type);
                            },
                            2 => {
                                roles.insert(.properties);
                                roles.insert(.type);
                            },
                            3 => {
                                roles.insert(.material);
                                roles.insert(.type);
                            },
                            4 => {
                                roles.insert(.classification);
                                roles.insert(.type);
                            },
                            5 => {
                                if (f[3] != 0 or c.canMapType(f[2])) roles.insert(.type);
                                inline for (.{ .aggregate, .nest, .group, .storey, .fills, .voids }) |role| roles.insert(role);
                            },
                            else => {},
                        }
                    };
                    for (masks, 0..) |*mask, t| {
                        for (c.p.facets[s[5]..][0..s[6]]) |f| {
                            if (f[0] == 0 and c.table.flagsOf(@intCast(t)).product and c.canMapType(f[2])) continue;
                            if (f[0] == 0 and !(c.match(f[2], .{ .text = c.table.typeName(@intCast(t)) }) catch |err| if (err == error.UnsupportedPattern) true else return err)) break;
                        } else mask.* |= @as(u64, 1) << @intCast(i);
                    }
                }
                var edges: std.ArrayList(routing.Edge) = .empty;
                var candidates: std.ArrayList(u32) = .empty;
                const plans = try c.a.alloc(?routing.Spec, masks.len);
                @memset(plans, null);
                var project: ?Row = null;
                if (roles.count() != 0) {
                    c.offsets = try c.a.alloc(u32, @as(usize, c.b.slotBound()) + 1);
                    @memset(c.offsets, 0);
                    for (plans, 0..) |*plan, i| {
                        const t: u16 = @intCast(i);
                        const name = c.table.typeName(t);
                        if (c.table.flagsOf(t).relationship) {
                            if (routing.spec(&c.table, t)) |r| {
                                if (roles.contains(r.role_member)) plan.* = r;
                            }
                        }
                        if (roles.contains(.classification) and eq(u8, name, "IFCEXTERNALREFERENCERELATIONSHIP"))
                            plan.* = .{ .member_attr = 3, .target_attr = 2, .role_member = .classification };
                        if (roles.contains(.properties) and (eq(u8, name, "IFCMATERIALPROPERTIES") or eq(u8, name, "IFCEXTENDEDMATERIALPROPERTIES"))) {
                            if (c.b.schema().attrIndex(t, "Material")) |attr| plan.* = .{ .member_attr = attr, .target_attr = ev.none16, .role_member = .properties };
                        }
                    }
                }
                for (0..c.b.slotBound()) |i| {
                    try c.charge(1);
                    const slot: u32 = @intCast(i);
                    const t = c.b.reader().liveType(slot) orelse continue;
                    if (t >= masks.len) continue;
                    if (masks[t] != 0) try candidates.append(c.a, slot);
                    if (plans[t]) |p| try c.collectEdges(p, c.b.rowAt(slot).?, &edges);
                    if (project == null and c.table.ids.project == t) project = c.b.rowAt(slot);
                }
                if (c.offsets.len != 0) {
                    var sum: u32 = 0;
                    for (c.offsets, 0..) |*offset, j| {
                        try c.opt.control.rows(.traversal, j);
                        sum += offset.*;
                        offset.* = sum;
                    }
                    // Count ends become starts as temporary edges are scattered.
                    const sorted = try c.a.alloc(routing.Edge, edges.items.len);
                    var i = edges.items.len;
                    while (i != 0) {
                        i -= 1;
                        try c.opt.control.rows(.traversal, i);
                        const edge = edges.items[i];
                        c.offsets[edge.member + 1] -= 1;
                        sorted[c.offsets[edge.member + 1]] = edge;
                    }
                    @memmove(c.offsets[0 .. c.offsets.len - 1], c.offsets[1..]);
                    c.offsets[c.offsets.len - 1] = sum;
                    c.edges = sorted;
                }
                if (roles.contains(.properties)) if (project) |row| {
                    c.unit = try units.resolveProject(c.a, &c.evidence, row);
                };
                for (candidates.items) |slot| {
                    try c.charge(1);
                    const row = c.b.rowAt(slot) orelse continue;
                    var mask = masks[row.type_id];
                    while (mask != 0) : (mask &= mask - 1) {
                        const si = @ctz(mask);
                        const s = c.p.specs[si];
                        const summary = &c.r.specs[si];
                        for (s[5]..s[5] + s[6]) |fi| {
                            const app = c.facet(@intCast(fi), row) catch |err| {
                                if (err != error.UnsupportedPattern) return err;
                                summary.unsupportedCount += 1;
                                break;
                            };
                            if (app != .match) break;
                        } else {
                            summary.applicableCount += 1;
                            if (summary.status == .unsupported_pattern) {
                                summary.unsupportedCount += 1;
                                continue;
                            }
                            if (summary.maxOccurs == 0) {
                                summary.failedCount += 1;
                                c.r.total += 1;
                                if (c.r.failures.items.len < c.opt.max_failures) {
                                    const first = if (s[6] == 0) null else c.p.facets[s[5]];
                                    try c.r.failures.append(c.a, .{
                                        .expressId = try std.fmt.allocPrint(c.a, "{d}", .{row.id}),
                                        .globalId = c.b.rootGuid(row),
                                        .entityType = c.table.typeName(row.type_id),
                                        .specIndex = si,
                                        .specId = summary.specId,
                                        .facetIndex = 0,
                                        .facetKind = if (first) |f| @fromBackingInt(@intCast(f[0])) else .entity,
                                        .cardinality = .prohibited,
                                        .status = .fail,
                                        .expected = "no applicable entity",
                                        .actual = c.table.typeName(row.type_id),
                                    });
                                }
                                continue;
                            }
                            var passed = true;
                            for (s[7]..s[7] + s[8]) |fi| {
                                const f = c.p.facets[fi];
                                const r = try c.facet(@intCast(fi), row);
                                const card: ir.Card = @fromBackingInt(@intCast(f[1]));
                                if (switch (card) {
                                    .required => r == .match,
                                    .optional => r != .mismatch,
                                    .prohibited => r != .match,
                                }) continue;
                                passed = false;
                                c.r.total += 1;
                                if (c.r.failures.items.len < c.opt.max_failures) {
                                    const m = c.p.matchers[c.expected];
                                    try c.r.failures.append(c.a, .{ .expressId = try std.fmt.allocPrint(c.a, "{d}", .{row.id}), .globalId = c.b.rootGuid(row), .entityType = c.table.typeName(row.type_id), .specIndex = si, .specId = summary.specId, .facetIndex = @intCast(fi - s[7]), .facetKind = @fromBackingInt(@intCast(f[0])), .cardinality = card, .status = .fail, .expected = if (m[0] == 13) "pattern" else c.p.string(m[1]), .actual = c.actual });
                                }
                            }
                            if (passed) summary.passedCount += 1 else summary.failedCount += 1;
                        }
                    }
                }
                try c.charge(work.total());
                try c.opt.control.check(.walk, 0);
            }
        };
        pub fn evaluate(a: std.mem.Allocator, b: *const pin.Borrow, input: []const u8, opt: Options) ![]u8 {
            @branchHint(.cold);
            const p = try ir.decode(input);
            var counter: Counter = .{ .child = a, .limit = opt.memory_limit };
            var arena = std.heap.ArenaAllocator.init(counter.interface());
            defer arena.deinit();
            var report: Report = .{ .count = p.specs.len };
            // ifcVersion is metadata. Applicability facets select the model rows.
            for (p.specs, 0..) |s, i| report.specs[i] = .{ .specId = p.string(s[0]), .name = p.string(s[1]), .minOccurs = s[3], .maxOccurs = s[4] };
            var c: Context = .{ .a = arena.allocator(), .b = b, .p = p, .r = &report, .opt = opt };
            c.run() catch |err| return report.json(a, b, switch (err) {
                error.WorkLimit => .work_budget,
                error.OutOfMemory => if (counter.refused or opt.memory_limit == 0) .memory_limit else return err,
                error.Cancelled => .cancelled,
                else => return err,
            }, c.work);
            return report.json(a, b, null, c.work);
        }
    };
}
