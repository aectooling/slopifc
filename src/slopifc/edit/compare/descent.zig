//! Compare v1 mismatch descent (C1a): walks two subgraphs in parallel only
//! where their digests differ, proving topology and correspondence before
//! verifying numeric leaves under the pairwise metre tolerance.
//!
//! - Equal complete digests are equality; nothing below them is visited.
//!   Under the same-base shortcut, equality of full digests is decided
//!   without hashing what both sides share (`same`): the same unmarked
//!   base row, or equal shortcut digests, are equal; the same unedited row
//!   on both sides compares reference by reference; anything else compares
//!   full digests. The answer is always the full digests' answer.
//! - Length leaves (declared `*LengthMeasure` attributes and wrappers) differ
//!   within tolerance when |a·sa − b·sb| ≤ tolerance in metres; every other
//!   number compares exactly. Tolerance is pairwise, never a quantised key.
//! - SET/BAG members with the same text on both sides that are equal pair
//!   first, in source order; the rest pair by digest. One leftover on each
//!   side is compared, more is ambiguous and stays unresolved.
//! - Inside a topology scope, topological rows carry parallel labels, so a
//!   redirected shared instance is a change even when every leaf is equal.
//! - Cycles compare coinductively: a pair already on the path is equal.
//! - The visit and payload allowances are shared by the whole comparison;
//!   when either runs out the remaining scopes are `tolerance_unresolved`.
const std = @import("std");
const wasm_sort = @import("../../wasm_sort.zig");
const pin = @import("../pin.zig");
const lazy = @import("../../parser/lazy_value.zig");
const ev = @import("evidence.zig");
const types = @import("types.zig");

pub const Verdict = enum(u8) { equal, within, changed, unresolved };

/// Equality of two full digests and their merged evidence flags.
pub const Same = struct { equal: bool, flags: ev.Flags };

pub const Step = struct {
    attribute: u16,
    member: u32 = none,
    type_name: []const u8,
    from: u64,
    to: u64,
};
pub const none: u32 = std.math.maxInt(u32);

pub const ExhaustedLimit = enum(u8) {
    none,
    tolerance_visits,
    tolerance_payload_bytes,

    pub fn reason(self: ExhaustedLimit) []const u8 {
        return switch (self) {
            .none => "",
            .tolerance_visits => "tolerance_visits",
            .tolerance_payload_bytes => "tolerance_payload_bytes",
        };
    }
};

pub const Outcome = struct {
    verdict: Verdict = .equal,
    reason: types.Reason = .tolerance_unresolved,
    exhausted_limit: ExhaustedLimit = .none,
    path: []const Step = &.{},
    before: []const u8 = "",
    after: []const u8 = "",

    fn rank(self: Outcome) u8 {
        return switch (self.verdict) {
            .equal => 0,
            .within => 1,
            .unresolved => 2,
            .changed => 3,
        };
    }
    /// Keep the stronger outcome: a proved change wins over unresolved.
    pub fn merge(self: *Outcome, other: Outcome) void {
        if (other.rank() > self.rank()) self.* = other;
    }
};

/// Equal and within-tolerance outcomes never carry a witness. Store those
/// directly in the map; the other verdicts index the original outcome.
const Memo = enum(u32) {
    equal,
    within,
    _,

    fn unwrap(self: Memo, witnesses: []const Outcome) Outcome {
        return switch (self) {
            .equal => .{},
            .within => .{ .verdict = .within },
            else => witnesses[@backingInt(self) - 2],
        };
    }
};

pub const Stats = struct {
    visits: u64 = 0,
    /// Length leaves whose bits differ and that were proved within tolerance.
    verified_leaves: u64 = 0,
    /// Length leaves that differ beyond tolerance.
    changed_leaves: u64 = 0,
    payload_bytes: u64 = 0,
    memo_hits: u64 = 0,
    exhausted: bool = false,
    exhausted_limit: ExhaustedLimit = .none,
};

const Labels = struct {
    left: std.AutoHashMapUnmanaged(u32, u32) = .empty,
    right: std.AutoHashMapUnmanaged(u32, u32) = .empty,
    next: u32 = 0,
    fn deinit(self: *Labels, a: std.mem.Allocator) void {
        self.left.deinit(a);
        self.right.deinit(a);
    }
};

pub const Descent = struct {
    left: *ev.Evidence,
    right: *ev.Evidence,
    /// Owns returned paths and leaf text (the result arena).
    arena: std.mem.Allocator,
    scratch: std.mem.Allocator,
    tolerance: f64,
    left_scale: f64,
    right_scale: f64,
    visit_limit: u64,
    payload_limit: u64,
    preview: u32,
    /// Nested node comparisons before a pair is `over_budget`.
    depth_limit: u32,
    depth: u32 = 0,
    /// Over-budget and exhausted outcomes so far: an outcome below which one
    /// happened depends on this run (depth reached, allowance left), so it is
    /// never memoised unless it is a proved change.
    volatile_events: u64 = 0,
    stats: Stats = .{},
    memo: std.AutoHashMapUnmanaged(u64, Memo) = .empty,
    witnesses: std.ArrayList(Outcome) = .empty,
    active: std.AutoHashMapUnmanaged(u64, void) = .empty,
    labels: ?*Labels = null,
    /// Full-digest equality of row pairs decided under the shortcut.
    same_memo: std.AutoHashMapUnmanaged(u64, bool) = .empty,
    /// Row pairs on the `sameText` stack: a cycle falls back to digests.
    same_active: std.AutoHashMapUnmanaged(u64, void) = .empty,

    pub fn deinit(self: *Descent) void {
        self.memo.deinit(self.scratch);
        self.witnesses.deinit(self.scratch);
        self.active.deinit(self.scratch);
        self.same_memo.deinit(self.scratch);
        self.same_active.deinit(self.scratch);
        self.* = undefined;
    }

    // -----------------------------------------------------------------------
    // Full-digest equality under the same-base shortcut

    /// Both views read one base store and the walk marks are set.
    fn shared(self: *const Descent) bool {
        return self.left.marked != null and self.right.marked != null;
    }

    /// Whether two rows have equal full digests, with their merged flags
    /// (the shortcut digests' flags are the full flags: the walk marks every
    /// row with an incomplete reference, so no stand-in hides one).
    pub fn same(self: *Descent, l: pin.Row, r: pin.Row) !Same {
        if (l.slot == r.slot and self.left.standIn(l) and self.right.standIn(r)) return .{ .equal = true, .flags = .{} };
        const lf = try self.left.fastNodeDigest(l.slot);
        const rf = try self.right.fastNodeDigest(r.slot);
        var flags = lf.flags;
        flags.merge(rf.flags);
        if (lf.eql(rf) or !self.shared()) return .{ .equal = lf.eql(rf), .flags = flags };
        return .{ .equal = try self.sameRow(l, r, 0), .flags = flags };
    }

    /// Whether one attribute of two rows has equal full digests.
    pub fn sameAttribute(self: *Descent, l: pin.Row, r: pin.Row, index: u16) !bool {
        const lraw = std.mem.trim(u8, self.left.borrow.attribute(l, index) orelse "", " \t\r\n");
        const rraw = std.mem.trim(u8, self.right.borrow.attribute(r, index) orelse "", " \t\r\n");
        if (self.shared() and std.mem.eql(u8, lraw, rraw)) {
            if (lazy.scan(lraw)) |v| {
                const info = self.left.table.of(l.type_id);
                if (try self.sameValue(v, bit(info.unordered, index), false, 0)) |decided| return decided;
            }
        }
        return (try self.left.attributeDigest(l, index)).eql(try self.right.attributeDigest(r, index));
    }

    fn sameRow(self: *Descent, l: pin.Row, r: pin.Row, depth: u32) anyerror!bool {
        try self.left.work.checkNow(self.left.borrow);
        if (l.slot == r.slot and self.left.standIn(l) and self.right.standIn(r)) return true;
        if (!self.shared()) return (try self.left.nodeDigest(l.slot)).eql(try self.right.nodeDigest(r.slot));
        const key = (@as(u64, l.slot) << 32) | r.slot;
        if (self.same_memo.get(key)) |hit| return hit;
        const equal = blk: {
            if ((try self.left.fastNodeDigest(l.slot)).eql(try self.right.fastNodeDigest(r.slot))) break :blk true;
            if (try self.sameText(l, r, depth)) |decided| break :blk decided;
            break :blk (try self.left.nodeDigest(l.slot)).eql(try self.right.nodeDigest(r.slot));
        };
        try self.same_memo.put(self.scratch, key, equal);
        return equal;
    }

    /// The same unedited base row on both sides reads the same text: its
    /// full digests are equal exactly when every reference resolves equal.
    /// Null when that does not apply (an edited row, a cycle, the depth bound).
    fn sameText(self: *Descent, l: pin.Row, r: pin.Row, depth: u32) anyerror!?bool {
        if (l.slot != r.slot or !self.left.baseRow(l) or !self.right.baseRow(r)) return null;
        if (depth > self.depth_limit) return null;
        const key = (@as(u64, l.slot) << 32) | r.slot;
        if ((try self.same_active.getOrPut(self.scratch, key)).found_existing) return null;
        defer _ = self.same_active.remove(key);
        const info = self.left.table.of(l.type_id);
        const topological = self.left.table.flagsOf(l.type_id).topological;
        var attributes = self.left.borrow.attributes(l);
        var index: u16 = 0;
        while (attributes.next()) |raw| : (index += 1) {
            const v = lazy.scan(raw) orelse continue;
            const decided = try self.sameValue(v, bit(info.unordered, index), topological, depth) orelse return null;
            if (!decided) return false;
        }
        return true;
    }

    /// One value with the same text on both sides.
    fn sameValue(self: *Descent, v: lazy.Value, unordered: bool, in_topology: bool, depth: u32) anyerror!?bool {
        try self.left.work.checkNow(self.left.borrow);
        switch (v.kind) {
            .ref => return self.sameRef(v.ref, in_topology, depth),
            .list, .typed => {
                var differing: std.ArrayList([]const u8) = .empty;
                defer differing.deinit(self.scratch);
                var elements = lazy.ElementIterator.init(v.inner);
                while (elements.next()) |element| {
                    const child = lazy.scan(element) orelse continue;
                    const decided = try self.sameValue(child, false, in_topology, depth) orelse return null;
                    if (decided) continue;
                    if (!unordered) return false;
                    try differing.append(self.scratch, element);
                }
                if (differing.items.len == 0) return true;
                // Equal positions cancel; the multisets are equal exactly
                // when the differing members' full digests are.
                var keys: [2]std.ArrayList([32]u8) = .{ .empty, .empty };
                defer for (&keys) |*k| k.deinit(self.scratch);
                for (differing.items) |text| {
                    const child = lazy.scan(text).?;
                    try keys[0].append(self.scratch, (try self.left.valueDigest(child)).bytes);
                    try keys[1].append(self.scratch, (try self.right.valueDigest(child)).bytes);
                }
                for (&keys) |*k| {
                    try self.left.work.checkNow(self.left.borrow);
                    wasm_sort.sortUnstable([32]u8, k.items, {}, lessKey);
                }
                try self.left.work.checkNow(self.left.borrow);
                for (keys[0].items, keys[1].items) |x, y| if (!std.mem.eql(u8, &x, &y)) return false;
                return true;
            },
            else => return true,
        }
    }

    /// A reference with the same Express ID on both sides.
    fn sameRef(self: *Descent, id: u64, in_topology: bool, depth: u32) anyerror!?bool {
        const lr = self.left.borrow.byId(id);
        const rr = self.right.borrow.byId(id);
        if (lr == null or rr == null) return lr == null and rr == null;
        const l = lr.?;
        const r = rr.?;
        const lf = self.left.table.flagsOf(l.type_id);
        const rf = self.right.table.flagsOf(r.type_id);
        if (lf.root or rf.root) {
            if (!(lf.root and rf.root)) return false;
            const lg = ev.readGuid(self.left.borrow, l);
            const rg = ev.readGuid(self.right.borrow, r);
            return lg.valid == rg.valid and std.mem.eql(u8, lg.text, rg.text);
        }
        if (lf.topological != rf.topological) return false;
        if (lf.topological and !in_topology) {
            if (l.slot == r.slot and self.left.standIn(l) and self.right.standIn(r)) return true;
            return (try self.left.scopeDigest(l, 0)).eql(try self.right.scopeDigest(r, 0));
        }
        return try self.sameRow(l, r, depth + 1);
    }

    /// Two SET members with the same text: equal full member digests.
    fn sameMember(self: *Descent, text: []const u8) !bool {
        const v = lazy.scan(text) orelse return true;
        if (v.kind != .ref) return true;
        if (try self.sameRef(v.ref, false, 0)) |decided| return decided;
        return std.mem.eql(u8, &(try memberDigest(self.left, text)), &(try memberDigest(self.right, text)));
    }

    fn exhausted(self: *Descent) Outcome {
        self.stats.exhausted = true;
        self.volatile_events += 1;
        return .{ .verdict = .unresolved, .reason = .tolerance_unresolved, .exhausted_limit = self.stats.exhausted_limit };
    }

    fn charge(self: *Descent, bytes: u64) bool {
        self.stats.visits += 1;
        self.stats.payload_bytes += bytes;
        if (self.stats.visits > self.visit_limit) {
            if (self.stats.exhausted_limit == .none) self.stats.exhausted_limit = .tolerance_visits;
            return false;
        }
        if (self.stats.payload_bytes > self.payload_limit) {
            if (self.stats.exhausted_limit == .none) self.stats.exhausted_limit = .tolerance_payload_bytes;
            return false;
        }
        return true;
    }

    fn leaf(self: *Descent, text: []const u8) []const u8 {
        const n = @min(text.len, self.preview);
        return self.arena.dupe(u8, text[0..n]) catch text[0..0];
    }

    fn changed(self: *Descent, before: []const u8, after: []const u8) Outcome {
        return .{ .verdict = .changed, .before = self.leaf(before), .after = self.leaf(after) };
    }

    fn prefix(self: *Descent, step: Step, outcome: Outcome) Outcome {
        if (outcome.verdict != .changed and outcome.verdict != .unresolved) return outcome;
        var out = outcome;
        const path = self.arena.alloc(Step, outcome.path.len + 1) catch return outcome;
        path[0] = step;
        @memcpy(path[1..], outcome.path);
        out.path = path;
        return out;
    }

    /// Compare one attribute of two rows (the root entry point).
    pub fn attribute(self: *Descent, l: pin.Row, r: pin.Row, index: u16) !Outcome {
        try self.left.work.checkNow(self.left.borrow);
        const lraw = self.left.borrow.attribute(l, index) orelse "";
        const rraw = self.right.borrow.attribute(r, index) orelse "";
        const lv = lazy.scan(lraw) orelse return if (std.mem.eql(u8, lraw, rraw)) .{} else self.changed(lraw, rraw);
        const rv = lazy.scan(rraw) orelse return self.changed(lraw, rraw);
        const info = self.left.table.of(l.type_id);
        const outcome = try self.value(lv, rv, bit(info.length, index), bit(info.unordered, index));
        return self.prefix(.{ .attribute = index, .type_name = self.left.table.typeName(l.type_id), .from = l.id, .to = r.id }, outcome);
    }

    fn value(self: *Descent, lv: lazy.Value, rv: lazy.Value, length: bool, unordered: bool) anyerror!Outcome {
        try self.left.work.checkNow(self.left.borrow);
        if (!self.charge(16)) return self.exhausted();
        if (lv.kind != rv.kind) return self.changed(lv.text, rv.text);
        switch (lv.kind) {
            .omitted, .derived => return .{},
            .integer => return if (lv.integer == rv.integer) .{} else self.changed(lv.text, rv.text),
            .real => {
                if (ev.canonicalBits(lv.real) == ev.canonicalBits(rv.real)) return .{};
                if (length and self.tolerance > 0) {
                    const d = @abs(lv.real * self.left_scale - rv.real * self.right_scale);
                    if (d <= self.tolerance) {
                        self.stats.verified_leaves += 1;
                        return .{ .verdict = .within };
                    }
                }
                if (length) self.stats.changed_leaves += 1;
                return self.changed(lv.text, rv.text);
            },
            .string, .enum_, .binary => {
                const ld = try self.left.valueDigest(lv);
                const rd = try self.right.valueDigest(rv);
                return if (ld.eql(rd)) .{} else self.changed(lv.text, rv.text);
            },
            .typed => {
                if (!std.ascii.eqlIgnoreCase(lv.payload, rv.payload)) return self.changed(lv.text, rv.text);
                const is_length = containsIgnoreCase(lv.payload, "LENGTHMEASURE");
                return self.ordered(lv.inner, rv.inner, is_length, lv.text, rv.text);
            },
            .list => {
                if (!unordered) return self.ordered(lv.inner, rv.inner, length, lv.text, rv.text);
                return self.unorderedList(lv, rv, length);
            },
            .ref => return self.reference(lv, rv),
        }
    }

    fn ordered(self: *Descent, linner: []const u8, rinner: []const u8, length: bool, ltext: []const u8, rtext: []const u8) anyerror!Outcome {
        var li = lazy.ElementIterator.init(linner);
        var ri = lazy.ElementIterator.init(rinner);
        var result: Outcome = .{};
        var member: u32 = 0;
        while (true) : (member += 1) {
            const le = li.next();
            const re = ri.next();
            if (le == null and re == null) break;
            if (le == null or re == null) return self.changed(ltext, rtext);
            const lv = lazy.scan(le.?) orelse return self.changed(ltext, rtext);
            const rv = lazy.scan(re.?) orelse return self.changed(ltext, rtext);
            var outcome = try self.value(lv, rv, length, false);
            if (outcome.path.len != 0 or outcome.verdict == .changed or outcome.verdict == .unresolved) {
                outcome = self.prefix(.{ .attribute = std.math.maxInt(u16), .member = member, .type_name = "", .from = 0, .to = 0 }, outcome);
            }
            if (outcome.verdict == .changed) return outcome;
            result.merge(outcome);
        }
        return result;
    }

    fn memberDigest(evidence: *ev.Evidence, text: []const u8) ![32]u8 {
        const v = lazy.scan(text) orelse return @splat(0);
        if (v.kind == .ref) {
            if (evidence.borrow.byId(v.ref)) |row| {
                if (!evidence.table.flagsOf(row.type_id).root) return (try evidence.referenceDigest(row.slot)).bytes;
            }
        }
        return (try evidence.valueDigest(v)).bytes;
    }

    fn unorderedList(self: *Descent, lv: lazy.Value, rv: lazy.Value, length: bool) anyerror!Outcome {
        const Member = struct {
            key: [32]u8,
            text: []const u8,
            position: u32,
            fn less(_: void, x: @This(), y: @This()) bool {
                const order = std.mem.order(u8, &x.key, &y.key);
                return if (order == .eq) x.position < y.position else order == .lt;
            }
        };
        var lm: std.ArrayList(Member) = .empty;
        defer lm.deinit(self.scratch);
        var rm: std.ArrayList(Member) = .empty;
        defer rm.deinit(self.scratch);
        var position: u32 = 0;
        var li = lazy.ElementIterator.init(lv.inner);
        while (li.next()) |text| : (position += 1) try lm.append(self.scratch, .{ .key = undefined, .text = text, .position = position });
        position = 0;
        var ri = lazy.ElementIterator.init(rv.inner);
        while (ri.next()) |text| : (position += 1) try rm.append(self.scratch, .{ .key = undefined, .text = text, .position = position });
        // Outside topology scopes, members with the same text on both sides
        // that are equal pair first, in source order. The rest pair by
        // digest; only they need one.
        if (self.labels == null) try self.pairSameText(&lm, &rm);
        for (lm.items) |*m| m.key = try memberDigest(self.left, m.text);
        for (rm.items) |*m| m.key = try memberDigest(self.right, m.text);
        try self.left.work.checkNow(self.left.borrow);
        wasm_sort.sortUnstable(Member, lm.items, {}, Member.less);
        try self.left.work.checkNow(self.left.borrow);
        wasm_sort.sortUnstable(Member, rm.items, {}, Member.less);
        try self.left.work.checkNow(self.left.borrow);
        var tie = false;
        for ([_][]const Member{ lm.items, rm.items }) |items| {
            if (items.len > 1) for (items[1..], 0..) |member, i| {
                if (std.mem.eql(u8, &member.key, &items[i].key)) tie = true;
            };
        }
        // Merge: matched members pair in canonical order; the rest are leftovers.
        const Matched = struct { l: []const u8, r: []const u8 };
        var matched: std.ArrayList(Matched) = .empty;
        defer matched.deinit(self.scratch);
        var left_rest: ?[]const u8 = null;
        var right_rest: ?[]const u8 = null;
        var lcount: usize = 0;
        var rcount: usize = 0;
        var i: usize = 0;
        var j: usize = 0;
        while (i < lm.items.len or j < rm.items.len) {
            const order: std.math.Order = if (i == lm.items.len) .gt else if (j == rm.items.len) .lt else std.mem.order(u8, &lm.items[i].key, &rm.items[j].key);
            switch (order) {
                .eq => {
                    if (self.labels != null) try matched.append(self.scratch, .{ .l = lm.items[i].text, .r = rm.items[j].text });
                    i += 1;
                    j += 1;
                },
                .lt => {
                    lcount += 1;
                    left_rest = lm.items[i].text;
                    i += 1;
                },
                .gt => {
                    rcount += 1;
                    right_rest = rm.items[j].text;
                    j += 1;
                },
            }
        }
        if (lcount == 0 and rcount == 0) {
            // Equal multisets. In a topology scope the labels still need the
            // members visited in canonical order; ties leave that unproved.
            if (self.labels != null) {
                if (tie) return .{ .verdict = .unresolved, .reason = .topology_unresolved };
                for (matched.items) |pair| {
                    const a = lazy.scan(pair.l) orelse continue;
                    const b = lazy.scan(pair.r) orelse continue;
                    const outcome = try self.value(a, b, length, false);
                    if (outcome.verdict == .changed) return outcome;
                }
            }
            return .{};
        }
        if (self.labels != null) for (matched.items) |pair| {
            const a = lazy.scan(pair.l) orelse continue;
            const b = lazy.scan(pair.r) orelse continue;
            const outcome = try self.value(a, b, length, false);
            if (outcome.verdict == .changed) return if (tie) .{ .verdict = .unresolved, .reason = .topology_unresolved } else outcome;
        };
        if (lcount != rcount) return self.changed(lv.text, rv.text);
        if (lcount > 1) {
            // No digest correspondence: try the leftovers in their source
            // order as a witness bijection. Every pair equal or within
            // tolerance proves the multisets equal; anything else stays
            // ambiguous (never a proved change).
            var ls: std.ArrayList(Member) = .empty;
            defer ls.deinit(self.scratch);
            var rs: std.ArrayList(Member) = .empty;
            defer rs.deinit(self.scratch);
            try leftovers(&ls, lm.items, rm.items, self.scratch);
            try leftovers(&rs, rm.items, lm.items, self.scratch);
            const byPosition = struct {
                fn less(_: void, x: Member, y: Member) bool {
                    return x.position < y.position;
                }
            }.less;
            try self.left.work.checkNow(self.left.borrow);
            wasm_sort.sortUnstable(Member, ls.items, {}, byPosition);
            try self.left.work.checkNow(self.left.borrow);
            wasm_sort.sortUnstable(Member, rs.items, {}, byPosition);
            var witness: Outcome = .{};
            for (ls.items, rs.items) |x, y| {
                const a = lazy.scan(x.text) orelse return self.changed(lv.text, rv.text);
                const b = lazy.scan(y.text) orelse return self.changed(lv.text, rv.text);
                const outcome = try self.value(a, b, length, false);
                if (outcome.verdict == .unresolved and outcome.reason == .tolerance_unresolved) return outcome;
                if (outcome.verdict != .equal and outcome.verdict != .within) {
                    witness = .{ .verdict = .unresolved, .reason = if (self.labels != null) .topology_unresolved else .ambiguous };
                    break;
                }
                witness.merge(outcome);
            }
            return witness;
        }
        if (lcount == 1) {
            const a = lazy.scan(left_rest.?) orelse return self.changed(lv.text, rv.text);
            const b = lazy.scan(right_rest.?) orelse return self.changed(lv.text, rv.text);
            const outcome = try self.value(a, b, length, false);
            if (outcome.verdict == .changed and self.labels != null and tie) return .{ .verdict = .unresolved, .reason = .topology_unresolved };
            return outcome;
        }
        return .{ .verdict = .unresolved, .reason = if (self.labels != null) .topology_unresolved else .ambiguous };
    }

    /// Remove from both member lists the pairs with the same text that are
    /// equal (in source order within each text).
    fn pairSameText(self: *Descent, lm: anytype, rm: anytype) !void {
        const Item = @TypeOf(lm.items[0]);
        const byText = struct {
            fn less(_: void, x: Item, y: Item) bool {
                const order = std.mem.order(u8, std.mem.trim(u8, x.text, " \t\r\n"), std.mem.trim(u8, y.text, " \t\r\n"));
                return if (order == .eq) x.position < y.position else order == .lt;
            }
        }.less;
        const byPosition = struct {
            fn less(_: void, x: Item, y: Item) bool {
                return x.position < y.position;
            }
        }.less;
        try self.left.work.checkNow(self.left.borrow);
        wasm_sort.sortUnstable(Item, lm.items, {}, byText);
        try self.left.work.checkNow(self.left.borrow);
        wasm_sort.sortUnstable(Item, rm.items, {}, byText);
        try self.left.work.checkNow(self.left.borrow);
        var lkeep: std.ArrayList(Item) = .empty;
        defer lkeep.deinit(self.scratch);
        var rkeep: std.ArrayList(Item) = .empty;
        defer rkeep.deinit(self.scratch);
        var i: usize = 0;
        var j: usize = 0;
        while (i < lm.items.len or j < rm.items.len) {
            const order: std.math.Order = if (i == lm.items.len) .gt else if (j == rm.items.len) .lt else std.mem.order(u8, std.mem.trim(u8, lm.items[i].text, " \t\r\n"), std.mem.trim(u8, rm.items[j].text, " \t\r\n"));
            switch (order) {
                .lt => {
                    try lkeep.append(self.scratch, lm.items[i]);
                    i += 1;
                },
                .gt => {
                    try rkeep.append(self.scratch, rm.items[j]);
                    j += 1;
                },
                .eq => {
                    try self.left.work.checkNow(self.left.borrow);
                    if (!try self.sameMember(lm.items[i].text)) {
                        try lkeep.append(self.scratch, lm.items[i]);
                        try rkeep.append(self.scratch, rm.items[j]);
                    }
                    i += 1;
                    j += 1;
                },
            }
        }
        try self.left.work.checkNow(self.left.borrow);
        wasm_sort.sortUnstable(Item, lkeep.items, {}, byPosition);
        try self.left.work.checkNow(self.left.borrow);
        wasm_sort.sortUnstable(Item, rkeep.items, {}, byPosition);
        lm.clearRetainingCapacity();
        try lm.appendSlice(self.scratch, lkeep.items);
        rm.clearRetainingCapacity();
        try rm.appendSlice(self.scratch, rkeep.items);
    }

    fn reference(self: *Descent, lv: lazy.Value, rv: lazy.Value) anyerror!Outcome {
        const l = self.left.borrow.byId(lv.ref) orelse return .{ .verdict = .unresolved, .reason = .incomplete_reference };
        const r = self.right.borrow.byId(rv.ref) orelse return .{ .verdict = .unresolved, .reason = .incomplete_reference };
        const lf = self.left.table.flagsOf(l.type_id);
        const rf = self.right.table.flagsOf(r.type_id);
        if (lf.root or rf.root) {
            if (!(lf.root and rf.root)) return self.changed(lv.text, rv.text);
            const lg = ev.readGuid(self.left.borrow, l);
            const rg = ev.readGuid(self.right.borrow, r);
            if (!lg.valid or !rg.valid) return .{ .verdict = .unresolved, .reason = .incomplete_reference };
            if (!std.mem.eql(u8, lg.text, rg.text)) return self.changed(lg.text, rg.text);
            if (self.left.duplicates.contains(lg.text[0..22].*)) return .{ .verdict = .unresolved, .reason = .duplicate_guid };
            return .{};
        }
        if (lf.topological != rf.topological) return self.changed(lv.text, rv.text);
        if (lf.topological) {
            if (self.labels) |labels| {
                const a = labels.left.get(l.slot);
                const b = labels.right.get(r.slot);
                if (a != null or b != null) {
                    if (a != null and b != null and a.? == b.?) return .{};
                    return self.changed(lv.text, rv.text);
                }
                try labels.left.put(self.scratch, l.slot, labels.next);
                try labels.right.put(self.scratch, r.slot, labels.next);
                labels.next += 1;
                return self.node(l, r, false);
            }
            // Enter a scope: equal scope digests prove equal sharing.
            if (l.slot == r.slot and self.left.standIn(l) and self.right.standIn(r)) return .{};
            const ld = try self.left.scopeDigest(l, 0);
            const rd = try self.right.scopeDigest(r, 0);
            if (ld.eql(rd) and !ld.flags.incomplete() and !rd.flags.incomplete()) return .{};
            // Without repeated instances on either side the labelled graph
            // is the plain tree: compare (and memoise) it as such.
            if (!ld.flags.sharing and !rd.flags.sharing) return self.node(l, r, true);
            var labels: Labels = .{};
            defer labels.deinit(self.scratch);
            try labels.left.put(self.scratch, l.slot, 0);
            try labels.right.put(self.scratch, r.slot, 0);
            labels.next = 1;
            self.labels = &labels;
            defer self.labels = null;
            var outcome = try self.node(l, r, false);
            if (outcome.verdict == .changed and (ld.flags.tie or rd.flags.tie)) outcome = .{ .verdict = .unresolved, .reason = .topology_unresolved };
            return outcome;
        }
        return self.node(l, r, self.labels == null);
    }

    fn node(self: *Descent, l: pin.Row, r: pin.Row, memoise: bool) anyerror!Outcome {
        try self.left.work.checkNow(self.left.borrow);
        const key = (@as(u64, l.slot) << 32) | r.slot;
        if (self.active.contains(key)) return .{};
        if (memoise) {
            if (self.memo.get(key)) |hit| {
                self.stats.memo_hits += 1;
                return hit.unwrap(self.witnesses.items);
            }
            const s = try self.same(l, r);
            if (s.equal and !s.flags.incomplete()) return .{};
        }
        if (self.depth >= self.depth_limit) {
            self.volatile_events += 1;
            return .{ .verdict = .unresolved, .reason = .over_budget };
        }
        if (!self.charge(@sizeOf(Step))) return self.exhausted();
        const events = self.volatile_events;
        self.depth += 1;
        defer self.depth -= 1;
        const lname = self.left.table.typeName(l.type_id);
        const rname = self.right.table.typeName(r.type_id);
        var outcome: Outcome = .{};
        if (!std.mem.eql(u8, lname, rname)) {
            outcome = self.changed(lname, rname);
        } else {
            try self.active.put(self.scratch, key, {});
            defer _ = self.active.remove(key);
            const count = @max(self.left.borrow.attributeCount(l), self.right.borrow.attributeCount(r));
            var index: u16 = 0;
            while (index < count) : (index += 1) {
                const step = try self.attribute(l, r, index);
                if (step.verdict == .changed) {
                    outcome = step;
                    break;
                }
                outcome.merge(step);
            }
        }
        if (outcome.verdict != .changed) outcome.merge(try self.attachments(l, r));
        // An exhausted allowance or the depth reached is a property of this
        // run, not of the pair.
        if (memoise and (outcome.verdict == .changed or self.volatile_events == events)) {
            self.remember(key, outcome) catch {};
        }
        return outcome;
    }

    /// Equal payloads pair in canonical order. A mismatching pair is
    /// compared without following its anchor back into the active node.
    fn attachments(self: *Descent, l: pin.Row, r: pin.Row) anyerror!Outcome {
        const left = self.left.attachments.of(l.slot);
        const right = self.right.attachments.of(r.slot);
        var i: usize = 0;
        var j: usize = 0;
        var a: ?pin.Row = null;
        var b: ?pin.Row = null;
        while (i < left.len or j < right.len) {
            try self.left.work.checkNow(self.left.borrow);
            if (!self.charge(1)) return self.exhausted();
            const order: std.math.Order = if (i == left.len) .gt else if (j == right.len) .lt else std.mem.order(u8, &left[i].payload.bytes, &right[j].payload.bytes);
            if (order == .lt and a == null) a = self.left.borrow.rowAt(left[i].holder);
            if (order == .gt and b == null) b = self.right.borrow.rowAt(right[j].holder);
            if (a != null and b != null) break;
            if (order != .gt) i += 1;
            if (order != .lt) j += 1;
        }
        if (a == null and b == null) return .{};
        if (a != null and b != null and a.?.type_id == b.?.type_id) {
            const info = self.left.table.of(a.?.type_id);
            var index: u16 = 0;
            while (index < info.attribute_count) : (index += 1) {
                if (index == info.attachment_target) continue;
                const step = try self.attribute(a.?, b.?, index);
                if (step.verdict == .changed or step.verdict == .unresolved) return step;
            }
        }
        return self.changed(if (a) |row| self.left.borrow.record(row) else "$", if (b) |row| self.right.borrow.record(row) else "$");
    }

    fn remember(self: *Descent, key: u64, outcome: Outcome) !void {
        try self.memo.ensureUnusedCapacity(self.scratch, 1);
        const entry: Memo = switch (outcome.verdict) {
            .equal => .equal,
            .within => .within,
            .changed, .unresolved => blk: {
                const index = std.math.cast(u32, self.witnesses.items.len + 2) orelse return;
                try self.witnesses.append(self.scratch, outcome);
                break :blk @fromBackingInt(@intCast(index));
            },
        };
        self.memo.putAssumeCapacityNoClobber(key, entry);
    }
};

/// Members of `side` whose key has no counterpart left in `other`
/// (multiset difference over sorted members).
fn leftovers(out: anytype, side: anytype, other: anytype, a: std.mem.Allocator) !void {
    var i: usize = 0;
    var j: usize = 0;
    while (i < side.len) {
        if (j == other.len) {
            try out.append(a, side[i]);
            i += 1;
            continue;
        }
        switch (std.mem.order(u8, &side[i].key, &other[j].key)) {
            .eq => {
                i += 1;
                j += 1;
            },
            .lt => {
                try out.append(a, side[i]);
                i += 1;
            },
            .gt => j += 1,
        }
    }
}

fn lessKey(_: void, x: [32]u8, y: [32]u8) bool {
    return std.mem.order(u8, &x, &y) == .lt;
}

fn bit(mask: u64, index: u16) bool {
    return index < 64 and mask & (@as(u64, 1) << @intCast(index)) != 0;
}

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len > haystack.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i..][0..needle.len], needle)) return true;
    }
    return false;
}
