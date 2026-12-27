const std = @import("std");
const t = std.testing;
const a = t.allocator;
const ct = @import("../compare_test.zig");
const pin = @import("../pin.zig");
const compare = @import("../compare.zig");

const ports =
    \\#200=IFCDISTRIBUTIONPORT('0Cmp000000000000000200',#2,'A',$,$,$,$,$,$,$);
    \\#201=IFCDISTRIBUTIONPORT('0Cmp000000000000000201',#2,'B',$,$,$,$,$,$,$);
    \\#202=IFCDISTRIBUTIONPORT('0Cmp000000000000000202',#2,'C',$,$,$,$,$,$,$);
    \\#210=IFCRELNESTS('0Cmp000000000000000210',#2,$,$,#110,(#200));
    \\#211=IFCRELNESTS('0Cmp000000000000000211',#2,$,$,#120,(#201));
    \\#212=IFCRELNESTS('0Cmp000000000000000212',#2,$,$,#130,(#202));
    \\
;
const joint = "#220=IFCRELCONNECTSPORTS('0Cmp000000000000000100',#2,$,$,#200,#201,$);\n";

test "compare #152: a self-connected port preserves the earlier boundary gap and both unresolved roles" {
    const source = try ct.Fixture.source(a, .{ .extra_records = ports ++
        \\#220=IFCRELCONNECTSPORTS('0Cmp000000000000000100',#2,$,$,#200,#200,$);
        \\#230=IFCRELSPACEBOUNDARY('0Cmp000000000000000230',#2,$,$,#40,#120,$,.PHYSICAL.,.INTERNAL.);
        \\
    });
    defer a.free(source);
    const result = try ct.compareSources(source, source, .{ .categories = .init(.{ .relationships = true }) });
    defer result.destroy();
    const coverage = result.coverage[@backingInt(compare.Category.relationships)];
    try t.expectEqual(.partial, coverage.state);
    try t.expectEqualStrings("boundary_endpoint", coverage.reason);
    try t.expectEqual(2, result.entries.items.len);
    for (result.entries.items, [_][]const u8{ "PortConnections", "BoundedSpaces" }) |entry, role| {
        try t.expectEqual(.unresolved, entry.section);
        try t.expectEqualStrings(role, entry.role);
    }
}

test "compare #152: regenerated and reversed joint cannot prove a loss on an unowned port" {
    const before = try ct.Fixture.source(a, .{ .extra_records = ports ++ joint });
    defer a.free(before);
    const after = try ct.Fixture.source(a, .{ .extra_records = ports ++
        "#221=IFCRELCONNECTSPORTS('0Cmp000000000000000221',#2,$,$,#201,#200,$);\n" ++
        "#222=IFCRELCONNECTSPORTTOELEMENT('0Cmp000000000000000222',#2,$,$,#201,#130);\n" });
    defer a.free(after);
    for ([_][]const u8{ before, after }, [_][]const u8{ after, before }) |l, r| {
        const result = try ct.compareSources(l, r, .{});
        defer result.destroy();
        try t.expectEqual(.partial, result.status);
        try t.expectEqual(2, result.products.items.len);
        for (result.products.items) |product| try t.expectEqual(.unresolved, product.status);
        for (result.entries.items) |entry| try t.expect(entry.kind != .membership_changed);
    }
}

test "compare #152: pinned second-level space boundary routes only its first two endpoints" {
    const source = try ct.Fixture.source(a, .{ .extra_records =
        \\#201=IFCSPACE('0Cmp000000000000000201',#2,'Room',$,$,$,$,$,.ELEMENT.,$,$);
        \\#202=IFCRELSPACEBOUNDARY2NDLEVEL('0Cmp000000000000000202',#2,$,$,#201,#110,$,.PHYSICAL.,.INTERNAL.,$,$);
        \\
    });
    defer a.free(source);
    const model = try ct.openModel(source, 1);
    defer model.deinit();
    const base = try model.acquire();
    defer base.releaseLocked();
    try model.overlay.begin();
    try model.replace(202, "#202=IFCRELSPACEBOUNDARY2NDLEVEL('0Cmp000000000000000202',#2,$,$,#201,#120,$,.PHYSICAL.,.INTERNAL.,$,$);");
    _ = try model.overlay.commit(model.base());
    const head = try model.acquire();
    defer head.releaseLocked();
    const moved = try parity(base, head, 0);
    defer moved.destroy();
    try t.expect(moved.execution.fast_path);
    try t.expectEqual(3, moved.products.items.len);
    for (moved.products.items, [_]u64{ 110, 120, 201 }) |product, id| {
        try t.expectEqual(id, product.from.?.id);
        try t.expectEqual(1, product.counts[@backingInt(compare.Category.relationships)]);
    }
}

test "compare #152: invalid overlay boundary and a repair with regenerated GUID cannot prove membership" {
    const source = try ct.Fixture.source(a, .{ .extra_records =
        \\#201=IFCSPACE('0Cmp000000000000000201',#2,'Room',$,$,$,$,$,.ELEMENT.,$,$);
        \\#202=IFCRELSPACEBOUNDARY('0Cmp000000000000000202',#2,$,$,#201,#110,$,.PHYSICAL.,.INTERNAL.);
        \\
    });
    defer a.free(source);
    const model = try ct.openModel(source, 1);
    defer model.deinit();
    const base = try model.acquire();
    defer base.releaseLocked();
    for ([_][]const u8{
        "#202=IFCRELSPACEBOUNDARY('0Cmp000000000000000202',#2,$,$,#201,(#110,#120),$,.PHYSICAL.,.INTERNAL.);",
        "#202=IFCRELSPACEBOUNDARY('0Cmp000000000000000203',#2,$,$,#130,#110,$,.PHYSICAL.,.INTERNAL.);",
    }) |statement| {
        try model.overlay.begin();
        try model.replace(202, statement);
        _ = try model.overlay.commit(model.base());
        const head = try model.acquire();
        defer head.releaseLocked();
        for ([_]bool{ false, true }) |reverse| {
            const result = if (reverse) try parity(head, base, 0) else try parity(base, head, 0);
            defer result.destroy();
            try t.expectEqual(.partial, result.coverage[@backingInt(compare.Category.relationships)].state);
            try t.expectEqual(2, result.products.items.len);
            for (result.products.items) |p| {
                try t.expectEqual(.unresolved, p.status);
                try t.expect(p.from.?.id == 201 or p.from.?.id == 110);
            }
        }
    }
}

// Count traversal checkpoints rather than timing the machine. Re-scanning
// every holder for every boundary would take at least n*n checkpoints.
test "compare #152: bulk boundary identity edits visit a shared space's holders once" {
    const control = @import("control.zig");
    const Probe = struct {
        visits: std.atomic.Value(u32) = .init(0),

        fn observe(ctx: *anyopaque, phase: control.Phase, _: usize, after: bool) void {
            if (after or phase != .traversal) return;
            const self: *@This() = @ptrCast(@alignCast(ctx));
            _ = self.visits.fetchAdd(1, .monotonic);
        }
    };
    const n = 256;
    var rows = std.Io.Writer.Allocating.init(a);
    defer rows.deinit();
    try rows.writer.writeAll("#201=IFCSPACE('0Cmp000000000000000201',#2,'Room',$,$,$,$,$,.ELEMENT.,$,$);\n");
    const pattern = "#{d}=IFCRELSPACEBOUNDARY('0Cmp{d:0>18}',#2,$,$,#201,#{d},$,.PHYSICAL.,.INTERNAL.);";
    for (0..n) |i| {
        try rows.writer.print("#{d}=IFCWALL('0Cmp{d:0>18}',#2,$,$,$,$,$,$,$);\n", .{ 1000 + i, 1000 + i });
        try rows.writer.print(pattern ++ "\n", .{ 2000 + i, 2000 + i, 1000 + i });
    }
    const source = try ct.Fixture.source(a, .{ .extra_records = rows.written() });
    defer a.free(source);
    const model = try ct.openModel(source, 1);
    defer model.deinit();
    const base = try model.acquire();
    defer base.releaseLocked();
    for ([_]bool{ false, true }) |remove| {
        try model.overlay.begin();
        for (0..n) |i| {
            if (remove) {
                _ = try model.overlay.delete(model.base(), model.rowOf(2000 + i));
            } else {
                var buf: [128]u8 = undefined;
                try model.replace(2000 + i, try std.fmt.bufPrint(&buf, pattern, .{ 2000 + i, 3000 + i, 1000 + i }));
            }
        }
        _ = try model.overlay.commit(model.base());
        const head = try model.acquire();
        defer head.releaseLocked();
        var pair = try ct.Pair.initSnapshots(base, head);
        defer pair.deinit();
        var probe: Probe = .{};
        const result = try pair.runWithCensus(.{
            .categories = .init(.{ .relationships = true }),
            .control = .{ .probe = .{ .context = &probe, .observe = Probe.observe } },
        });
        defer result.destroy();
        try t.expect(result.execution.fast_path);
        try t.expect(probe.visits.load(.monotonic) < n * 128);
        if (remove) {
            try t.expectEqual(n + 1, result.products.items.len);
        } else {
            try t.expectEqual(n, result.counts.owner_path_pairs);
            try t.expectEqual(0, result.products.items.len);
        }
    }
}

fn parity(base: *pin.Snapshot, head: *pin.Snapshot, expected: usize) !*compare.Result {
    var pair = try ct.Pair.initSnapshots(base, head);
    defer pair.deinit();
    const auto = try pair.runWithCensus(.{});
    errdefer auto.destroy();
    const full = try pair.run(.{ .fast_path = .off });
    defer full.destroy();
    const x = try ct.content(a, auto, 1);
    defer a.free(x);
    const y = try ct.content(a, full, 1);
    defer a.free(y);
    try t.expectEqualStrings(y, x);
    var count: usize = 0;
    for (auto.entries.items) |entry| {
        if (entry.kind != .membership_changed or !std.mem.eql(u8, entry.role, "PortConnections")) continue;
        try t.expectEqual(1, entry.products.len);
        try t.expect(entry.from.?.id == 110 or entry.from.?.id == 120 or entry.from.?.id == 130);
        count += 1;
    }
    try t.expectEqual(expected, count);
    return auto;
}

test "compare #152: pinned joint additions, deletions and ownership-only changes" {
    const source = try ct.Fixture.source(a, .{ .extra_records = ports });
    defer a.free(source);
    const model = try ct.openModel(source, 1);
    defer model.deinit();
    const before = try model.acquire();
    defer before.releaseLocked();
    const overlay = &model.overlay;
    try overlay.begin();
    const id = try overlay.reserveIds(model.base(), 1);
    var buf: [128]u8 = undefined;
    _ = try overlay.create(model.base(), try std.fmt.bufPrint(&buf, "#{d}=IFCRELCONNECTSPORTS('0Cmp000000000000000100',#2,$,$,#200,#201,$);", .{id}));
    _ = try overlay.commit(model.base());
    const connected = try model.acquire();
    defer connected.releaseLocked();
    (try parity(before, connected, 2)).destroy();
    (try parity(connected, before, 2)).destroy();

    // Reopen so the joint is in the immutable base, outside the patch.
    const saved = try model.save();
    defer a.free(saved);
    const reopened = try ct.openModel(saved, 2);
    defer reopened.deinit();
    const start = try reopened.acquire();
    defer start.releaseLocked();
    try reopened.overlay.begin();
    try reopened.replace(211, "#211=IFCRELNESTS('0Cmp000000000000000211',#2,$,$,#130,(#201));");
    _ = try reopened.overlay.commit(reopened.base());
    const moved = try reopened.acquire();
    defer moved.releaseLocked();
    const result = try parity(start, moved, 3);
    defer result.destroy();
    try t.expectEqual(4, result.products.items.len); // Plus the port's direct Nest change.
    try reopened.overlay.begin();
    _ = try reopened.overlay.delete(reopened.base(), reopened.rowOf(211));
    _ = try reopened.overlay.commit(reopened.base());
    const orphan = try reopened.acquire();
    defer orphan.releaseLocked();
    for ([_]bool{ false, true }) |reverse| {
        const gap = if (reverse) try parity(orphan, start, 0) else try parity(start, orphan, 0);
        defer gap.destroy();
        try t.expectEqual(.partial, gap.coverage[@backingInt(compare.Category.relationships)].state);
    }
    try reopened.overlay.begin();
    _ = try reopened.overlay.delete(reopened.base(), reopened.rowOf(id));
    _ = try reopened.overlay.commit(reopened.base());
    const removed = try reopened.acquire();
    defer removed.releaseLocked();
    (try parity(start, removed, 2)).destroy();
}

test "compare #152: unknown owners in the base survive unrelated edits, gating and cancellation" {
    const source = try ct.Fixture.source(a, .{ .extra_records = joint ++ ports ++
        "#213=IFCRELCONNECTSPORTTOELEMENT('0Cmp000000000000000213',#2,$,$,#201,#130);\n" });
    defer a.free(source);
    const model = try ct.openModel(source, 1);
    defer model.deinit();
    const base = try model.acquire();
    defer base.releaseLocked();
    try model.overlay.begin();
    try model.replace(40, "#40=IFCBUILDINGSTOREY('0Cmp000000000000000040',#2,'New',$,$,#41,$,$,.ELEMENT.,0.);");
    _ = try model.overlay.commit(model.base());
    const head = try model.acquire();
    defer head.releaseLocked();
    const gap = try parity(base, head, 0);
    defer gap.destroy();
    try t.expectEqual(.partial, gap.status);
    try t.expectEqual(2, gap.products.items.len);
    var pair = try ct.Pair.initSnapshots(base, head);
    defer pair.deinit();
    const attrs = try pair.runWithCensus(.{ .categories = .init(.{ .attributes = true }) });
    defer attrs.destroy();
    try t.expectEqual(.complete, attrs.status);
    try t.expectEqual(1, attrs.products.items.len);
    const rels = compare.Categories.init(.{ .relationships = true });
    const finished = try pair.run(.{ .categories = rels });
    defer finished.destroy();
    const work = finished.execution.work;
    try t.expect(work > 1);
    try t.expectError(error.Cancelled, pair.run(.{ .categories = rels, .cancel_at_work = work }));
    const limited = try pair.run(.{ .categories = rels, .limits = .{ .work = work - 1 } });
    defer limited.destroy();
    try t.expectEqualStrings("work_limit", limited.coverage[@backingInt(compare.Category.relationships)].reason);
    (try parity(base, head, 0)).destroy();
}
