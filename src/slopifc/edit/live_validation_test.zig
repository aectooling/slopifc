//! Live (v1) validation against the save/reopen oracle. Platform neutral:
//! compiled for the native core suite and for wasm32-wasi.
//!
//! Oracle. Every live report is compared, as exact v1 JSON, with validating
//! the pinned revision after a minimal-diff save and a fresh parse of the
//! saved bytes.
const std = @import("std");
const t = std.testing;
const pin = @import("pin.zig");
const pin_test = @import("pin_test.zig");
const live = @import("live_validation.zig");
const header = @import("header.zig");
const validator = @import("../validator.zig");
const parser = @import("../parser/parser.zig");
const Schema = @import("../schema/metadata.zig").Schema;
const document = @import("../testing/step_fixture.zig").document;
const Model = pin_test.Model;
const a = t.allocator;

fn liveJson(allocator: std.mem.Allocator, snapshot: *const pin.Snapshot, options: live.Options) ![:0]u8 {
    var borrow = try pin.Borrow.begin(snapshot);
    defer borrow.end();
    return live.json(allocator, &borrow, options);
}

fn oracleJson(snapshot: *const pin.Snapshot, options: live.Options) ![:0]u8 {
    const bytes = try pin_test.saveSnapshot(a, snapshot);
    defer a.free(bytes);
    var file = parser.IfcFile.init(a, "saved.ifc");
    defer file.deinit();
    try file.loadFromBytes(bytes);
    return validator.fileJson(a, &file, options);
}

fn expectParity(snapshot: *const pin.Snapshot, options: live.Options) !void {
    const expected = try oracleJson(snapshot, options);
    defer a.free(expected);
    const actual = try liveJson(a, snapshot, options);
    defer a.free(actual);
    try t.expectEqualStrings(expected, actual);
}

/// Cancels on the `limit`-th poll; counts polls when never cancelling.
const PollCounter = struct {
    polls: usize = 0,
    limit: ?usize = null,

    fn poll(context: *const anyopaque) bool {
        const self: *PollCounter = @ptrCast(@alignCast(@constCast(context)));
        self.polls += 1;
        return if (self.limit) |limit| self.polls >= limit else false;
    }
    fn options(self: *PollCounter, base: live.Options) live.Options {
        var result = base;
        result.cancellation = .{ .context = self, .is_cancelled = poll };
        return result;
    }
};

/// Compare at every work budget through both passes, every cancellation
/// point, and several diagnostic caps including zero.
fn sweep(snapshot: *const pin.Snapshot) !void {
    const rows: u64 = snapshot.reader.count();
    try expectParity(snapshot, .{});
    for ([_]usize{ 0, 1, 2, 5 }) |cap| try expectParity(snapshot, .{ .max_diagnostics = cap });
    var budget: u64 = 0;
    while (budget <= 2 * rows + 1) : (budget += 1) {
        try expectParity(snapshot, .{ .work_budget = budget });
        try expectParity(snapshot, .{ .work_budget = budget, .max_diagnostics = 0 });
    }

    // Both sources poll cancellation at the same points.
    var counted: PollCounter = .{};
    const live_text = try liveJson(a, snapshot, counted.options(.{}));
    a.free(live_text);
    var oracle_counted: PollCounter = .{};
    const oracle_text = try oracleJson(snapshot, oracle_counted.options(.{}));
    a.free(oracle_text);
    try t.expectEqual(oracle_counted.polls, counted.polls);
    for (1..counted.polls + 2) |limit| {
        var left: PollCounter = .{ .limit = limit };
        var right: PollCounter = .{ .limit = limit };
        const expected = try oracleJson(snapshot, right.options(.{}));
        defer a.free(expected);
        const actual = try liveJson(a, snapshot, left.options(.{}));
        defer a.free(actual);
        try t.expectEqualStrings(expected, actual);
        try t.expectEqual(right.polls, left.polls);
    }
}

test "hierarchy traversal matches reopened validation at every cancellation point and v1 budget" {
    const model = try Model.open(a, document("IFC4", &.{
        "#1=IFCLOCALPLACEMENT(#2,#3);",
        "#2=IFCLOCALPLACEMENT(#1,#3);",
        "#3=IFCAXIS2PLACEMENT3D(#4,$,$);",
        "#4=IFCCARTESIANPOINT((0.,0.,0.));",
    }), 98);
    defer model.deinit();
    const snapshot = try model.acquire();
    defer snapshot.releaseLocked();
    try sweep(snapshot);
}

pub fn wallLine(comptime schema: Schema, comptime id: []const u8, comptime guid: []const u8) []const u8 {
    return switch (schema) {
        .ifc2x3 => "#" ++ id ++ "=IFCWALL(" ++ guid ++ ",$,'Wall',$,$,$,$,$);",
        else => "#" ++ id ++ "=IFCWALL(" ++ guid ++ ",$,'Wall',$,$,$,$,$,.NOTDEFINED.);",
    };
}

fn releaseName(comptime schema: Schema) []const u8 {
    return switch (schema) {
        .ifc2x3 => "IFC2X3",
        .ifc4 => "IFC4",
        .ifc4x3_add2 => "IFC4X3_ADD2",
    };
}

/// Valid rows, nested SELECT and aggregate values, and invalid pre-existing
/// data: dangling and wrong-type references, SELECT and aggregate member
/// mismatches, a logical in a boolean slot, an omitted required GlobalId and
/// GlobalIds that repeat, one spelled through a STEP escape. Descending
/// sparse IDs force the owner's sorted lookup.
pub fn fixture(comptime schema: Schema) []const u8 {
    return comptime document(releaseName(schema), &.{
        "#9000=IFCCARTESIANPOINT((1,2.,3.));",
        "#8000=IFCPOLYLOOP((#9000,#7000,#6900));",
        "#7900=IFCFACEOUTERBOUND(#8000,.T.);",
        "#7800=IFCAXIS2PLACEMENT2D(#7000,$);",
        "#7000=IFCCARTESIANPOINT((0.,0.));",
        "#6900=IFCCARTESIANPOINT((1.,0.));",
        "#6000=IFCPROPERTYSINGLEVALUE('label',$,IFCLABEL('text'),$);",
        "#5900=IFCPROPERTYSINGLEVALUE('complex',$,IFCCOMPLEXNUMBER((1.,2.)),$);",
        "#5800=IFCCOLOURRGB($,1.,1.,1.);",
        "#5700=IFCSURFACESTYLERENDERING(#5800,$,IFCNORMALISEDRATIOMEASURE(0.5),#5800,$,$,$,$,.NOTDEFINED.);",
        if (schema == .ifc2x3) "#5600=IFCMATERIAL('material');" else "#5600=IFCMATERIAL('material',$,$);",
        "#5500=IFCPROPERTYREFERENCEVALUE('material',$,$,#5600);",
        "#5000=IFCPOLYLOOP((#9000,#9000,#99));",
        "#4900=IFCPROPERTYSINGLEVALUE('p',$,IFCLABEL(123),$);",
        "#4800=IFCPROPERTYSINGLEVALUE('p',$,#5800,$);",
        "#4700=IFCSURFACESTYLERENDERING(#5800,$,IFCRATIOMEASURE(0.5),$,$,$,$,$,.NOTDEFINED.);",
        "#4600=IFCCARTESIANPOINT((1.,'x',3.));",
        "#4500=IFCFACEOUTERBOUND(#8000,.U.);",
        "#4400=IFCPROPERTYSINGLEVALUE('p',$,IFCCOMPLEXNUMBER((1.,'x')),$);",
        wallLine(schema, "4000", "'0123456789ABCDEFGHIJKL'"),
        wallLine(schema, "3900", "'0123456789ABCDEFGHIJ\\X2\\00E9\\X0\\'"),
        wallLine(schema, "3800", "'0123456789ABCDEFGHIJKL'"),
        wallLine(schema, "3700", "$"),
        wallLine(schema, "3600", "'0123456789ABCDEFGHIJ\\X2\\00E9\\X0\\'"),
    });
}

fn print(buffer: []u8, comptime format: []const u8, args: anytype) ![]const u8 {
    return std.fmt.bufPrint(buffer, format, args);
}

const Checkpoints = struct {
    items: std.ArrayList(*pin.Snapshot) = .empty,

    fn take(self: *Checkpoints, model: *Model) !void {
        const snapshot = try model.acquire();
        errdefer snapshot.releaseLocked();
        try self.items.append(a, snapshot);
    }
    fn deinit(self: *Checkpoints) void {
        for (self.items.items) |snapshot| snapshot.releaseLocked();
        self.items.deinit(a);
    }
};

fn runEdits(comptime schema: Schema) !void {
    const model = try Model.open(a, fixture(schema), 11);
    defer model.deinit();
    const base = model.base();
    const o = &model.overlay;
    var points: Checkpoints = .{};
    defer points.deinit();
    var buffer: [256]u8 = undefined;
    try points.take(model); // rev 0: base-only pin

    // Repair one SELECT, break another, rewire a placement to a wrong-type
    // target, drop an unreferenced row and append a wall repeating a base
    // GlobalId plus a polyloop over a new point and a colour. Commit checks
    // refuse new dangling references, so those stay pre-existing (#5000).
    try o.begin();
    try model.replace(4900, "#4900=IFCPROPERTYSINGLEVALUE('p',$,IFCLABEL('fixed'),$);");
    try model.replace(6000, "#6000=IFCPROPERTYSINGLEVALUE('label',$,IFCLABEL(123),$);");
    try model.replace(7800, "#7800=IFCAXIS2PLACEMENT2D(#5800,$);");
    try o.delete(base, model.rowOf(4600));
    const first = try o.reserveIds(base, 3);
    _ = try o.create(base, try print(&buffer, "#{d}=IFCCARTESIANPOINT((7.,8.,9.));", .{first}));
    _ = try o.create(base, try print(&buffer, "#{d}=IFCPOLYLOOP((#{d},#9000,#5800));", .{ first + 1, first }));
    _ = try o.create(base, try print(&buffer, comptime wallLine(schema, "{d}", "'0123456789ABCDEFGHIJKL'"), .{first + 2}));
    _ = try o.commit(base);
    try points.take(model); // rev 1

    // A repaired GlobalId, an appended row replaced in place and a header stamp.
    try o.begin();
    try model.replace(3700, comptime wallLine(schema, "3700", "'3700456789ABCDEFGHIJKL'"));
    try model.replace(first, try print(&buffer, "#{d}=IFCCARTESIANPOINT((7.,'y',9.));", .{first}));
    try header.stage(o, base, .{ .timestamp = "2026-11-23T10:00:00", .authors = &.{"M4-D"}, .originating_system = "live validation test" });
    _ = try o.commit(base);
    try points.take(model); // rev 2

    _ = try o.undo();
    try points.take(model); // rev 3 = rev 1 content
    _ = try o.redo();
    try points.take(model); // rev 4 = rev 2 content
    _ = try o.undo();
    _ = try o.undo();
    try o.begin(); // Discard the redo branch with a tombstoned append.
    _ = try o.create(base, try print(&buffer, "#{d}=IFCCARTESIANPOINT((1.,1.));", .{try o.reserveIds(base, 1)}));
    try o.delete(base, model.rowOf(4000));
    _ = try o.commit(base);
    try points.take(model); // rev 5

    // Older pins keep their exact revision through clear history.
    model.registry.invalidate();
    _ = try o.clearHistory(std.math.maxInt(u64));
    for (points.items.items) |snapshot| try sweep(snapshot);

    // The fixture's seeded errors are observed on every revision.
    for (points.items.items) |snapshot| {
        var borrow = try pin.Borrow.begin(snapshot);
        defer borrow.end();
        var report = try live.validate(a, &borrow, try live.bind(&borrow), .{});
        defer report.deinit();
        try t.expectEqual(validator.Verdict.invalid, report.report.verdict);
        try t.expect(report.stamp.eql(snapshot.stamp));
        var duplicate_guids: usize = 0;
        for (report.report.diagnostics) |diagnostic| {
            if (diagnostic.code == .duplicate_unique and diagnostic.attribute_path != null and
                std.mem.eql(u8, diagnostic.attribute_path.?, "GlobalId")) duplicate_guids += 1;
        }
        // The escaped repeat (#3600 of #3900) survives its row arena, so it
        // is still found; the plain repeat goes once rev 5 deletes #4000.
        var escaped_repeat = false;
        for (report.report.diagnostics) |diagnostic| {
            if (diagnostic.code == .duplicate_unique and diagnostic.instance_id == 3600) escaped_repeat = true;
        }
        try t.expect(escaped_repeat);
        try t.expect(duplicate_guids >= 1);
    }
}

test "live validation equals save/reopen on IFC2X3, IFC4 and IFC4X3 at every budget and cancellation point" {
    try runEdits(.ifc2x3);
    try runEdits(.ifc4);
    try runEdits(.ifc4x3_add2);
}

test "only the unchanged pin reports physical validation offsets" {
    const model = try Model.open(a, document("IFC4", &.{
        "#1=IFCCARTESIANPOINT((1.,0.));",
        "#73=IFCDIRECTION((nan,0.));",
    }), 73);
    defer model.deinit();
    const original = try model.acquire();
    defer original.releaseLocked();
    try model.overlay.begin();
    try header.stage(&model.overlay, model.base(), .{ .timestamp = "2026-11-23T10:00:00", .authors = &.{"Anne"}, .originating_system = "CAD" });
    _ = try model.overlay.commit(model.base());
    const stamped = try model.acquire();
    defer stamped.releaseLocked();
    _ = try model.overlay.undo();
    try model.overlay.begin();
    try model.replace(1, "#1=IFCCARTESIANPOINT((12345.,0.));");
    _ = try model.overlay.commit(model.base());
    const changed = try model.acquire();
    defer changed.releaseLocked();

    for ([_]*pin.Snapshot{ original, stamped, changed }) |snapshot| {
        var borrow = try pin.Borrow.begin(snapshot);
        defer borrow.end();
        var detail: @import("../parser/record_store.zig").OpenErrorDetail = .{};
        try t.expectError(error.MalformedToken, live.jsonWithDetail(a, &borrow, .{}, &detail));
        if (snapshot == original) {
            try t.expect(std.mem.indexOf(u8, detail.slice().?, "#73") != null);
        } else {
            try t.expect(detail.slice() == null);
        }
    }
}
