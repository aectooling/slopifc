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
//!   first, in source order; the rest pair by digest. Leftovers are tried in
//!   source order first; when that fails, pairwise checks (and exact bipartite
//!   matching for bounded leftover sets) distinguish proved changes from
//!   within-tolerance reorderings and genuine ambiguity.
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
    /// LIST/ARRAY and SET/BAG attributes own their full member delta. Typed
    /// wrappers can also produce member steps, but remain scalar witnesses.
    aggregate: bool = false,
    member: u32 = none,
    type_name: []const u8,
    from: u64,
    to: u64,
};
pub const none: u32 = std.math.maxInt(u32);

/// A typed value or aggregate can end in member steps. The enclosing
/// attribute owns the full STEP value used for previews and value chunks.
pub fn attributePath(path: []const Step) []const Step {
    var end = path.len;
    while (end > 0 and path[end - 1].member != none) end -= 1;
    return path[0..end];
}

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
    trail: std.ArrayList([2]u32) = .empty,
    next: u32 = 0,

    fn deinit(self: *Labels, a: std.mem.Allocator) void {
        self.left.deinit(a);
        self.right.deinit(a);
        self.trail.deinit(a);
    }

    fn assign(self: *Labels, a: std.mem.Allocator, l_slot: u32, r_slot: u32) !void {
        try self.left.put(a, l_slot, self.next);
        errdefer _ = self.left.remove(l_slot);
        try self.right.put(a, r_slot, self.next);
        errdefer _ = self.right.remove(r_slot);
        try self.trail.append(a, .{ l_slot, r_slot });
        self.next += 1;
    }

    fn mark(self: *const Labels) usize {
        return self.trail.items.len;
    }

    fn rollback(self: *Labels, saved_mark: usize) void {
        while (self.trail.items.len > saved_mark) {
            const pair = self.trail.pop().?;
            _ = self.left.remove(pair[0]);
            _ = self.right.remove(pair[1]);
            self.next -= 1;
        }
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
    /// Shallowest active-stack depth hit by any coinductive cycle check in the
    /// current subtree (`none` = no open ancestor cycle assumption).
    cycle_low: u32 = none,
    /// Over-budget and exhausted outcomes so far: an outcome below which one
    /// happened depends on this run (depth reached, allowance left), so it is
    /// never memoised unless it is a proved change.
    volatile_events: u64 = 0,
    stats: Stats = .{},
    memo: std.AutoHashMapUnmanaged(u64, Memo) = .empty,
    witnesses: std.ArrayList(Outcome) = .empty,
    /// Active `(l.slot, r.slot)` pairs mapped to their entry depth on the stack.
    active: std.AutoHashMapUnmanaged(u64, u32) = .empty,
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

    /// Two SET members with the same text: equal and complete full member digests.
    fn sameMember(self: *Descent, text: []const u8) !bool {
        const v = lazy.scan(text) orelse return true;
        if (v.kind != .ref) return true;
        const l = self.left.borrow.byId(v.ref) orelse return false;
        const r = self.right.borrow.byId(v.ref) orelse return false;
        const lf = self.left.table.flagsOf(l.type_id);
        const rf = self.right.table.flagsOf(r.type_id);
        if (lf.root or rf.root) {
            if (!(lf.root and rf.root)) return false;
            const lg = ev.readGuid(self.left.borrow, l);
            const rg = ev.readGuid(self.right.borrow, r);
            if (!lg.valid or !rg.valid) return false;
            if (!std.mem.eql(u8, lg.text, rg.text)) return false;
            return !self.left.duplicates.contains(lg.text[0..22].*);
        }
        if (lf.topological != rf.topological) return false;
        if (lf.topological) {
            if (l.slot == r.slot and self.left.standIn(l) and self.right.standIn(r)) return true;
            const ld = try self.left.scopeDigest(l, 0);
            const rd = try self.right.scopeDigest(r, 0);
            return ld.eql(rd) and !ld.flags.incomplete() and !rd.flags.incomplete();
        }
        const s = try self.same(l, r);
        return s.equal and !s.flags.incomplete();
    }

    pub fn exhausted(self: *Descent) Outcome {
        self.stats.exhausted = true;
        self.volatile_events += 1;
        return .{ .verdict = .unresolved, .reason = .tolerance_unresolved, .exhausted_limit = self.stats.exhausted_limit };
    }

    fn charge(self: *Descent, bytes: u64) !bool {
        try self.left.work.charge(1, self.left.borrow);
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
        const unordered = bit(info.unordered, index);
        const outcome = try self.value(lv, rv, bit(info.length, index), unordered);
        return self.prefix(.{
            .attribute = index,
            .aggregate = lv.kind == .list or rv.kind == .list,
            .type_name = self.left.table.typeName(l.type_id),
            .from = l.id,
            .to = r.id,
        }, outcome);
    }

    fn value(self: *Descent, lv: lazy.Value, rv: lazy.Value, length: bool, unordered: bool) anyerror!Outcome {
        if (!try self.charge(16)) return self.exhausted();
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

    fn memberDigest(evidence: *ev.Evidence, text: []const u8) !ev.Digest {
        const v = lazy.scan(text) orelse return .{ .bytes = @splat(0) };
        if (v.kind == .ref) {
            if (evidence.borrow.byId(v.ref)) |row| {
                if (!evidence.table.flagsOf(row.type_id).root) return evidence.referenceDigest(row.slot);
            }
        }
        return evidence.valueDigest(v);
    }

    const Member = struct {
        key: [32]u8,
        incomplete: bool = false,
        text: []const u8,
        position: u32,
        fn less(_: void, x: @This(), y: @This()) bool {
            const order = std.mem.order(u8, &x.key, &y.key);
            return if (order == .eq) x.position < y.position else order == .lt;
        }
    };

    const MatchedPair = struct { l: []const u8, r: []const u8 };

    const max_bipartite: usize = 64;
    const Edge = enum(u8) { unknown, equal, within, changed, unresolved };

    fn edgeOf(outcome: Outcome) Edge {
        return switch (outcome.verdict) {
            .equal => .equal,
            .within => .within,
            .changed => .changed,
            .unresolved => .unresolved,
        };
    }

    fn unorderedList(self: *Descent, lv: lazy.Value, rv: lazy.Value, length: bool) anyerror!Outcome {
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
        if (lm.items.len != rm.items.len) return self.changed(lv.text, rv.text);
        const total = lm.items.len;
        if (total == 0) return .{};
        // Outside topology scopes, members with the same text on both sides
        // that are equal pair first, in source order. The rest pair by
        // digest; only they need one.
        if (self.labels == null) try self.pairSameText(&lm, &rm);
        for (lm.items) |*m| {
            const d = try memberDigest(self.left, m.text);
            m.key = d.bytes;
            m.incomplete = d.flags.incomplete();
        }
        for (rm.items) |*m| {
            const d = try memberDigest(self.right, m.text);
            m.key = d.bytes;
            m.incomplete = d.flags.incomplete();
        }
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
        // Merge: complete matched members pair in canonical order; incomplete
        // or unmatched members stay as leftovers.
        var matched: std.ArrayList(MatchedPair) = .empty;
        defer matched.deinit(self.scratch);
        var ls: std.ArrayList(Member) = .empty;
        defer ls.deinit(self.scratch);
        var rs: std.ArrayList(Member) = .empty;
        defer rs.deinit(self.scratch);
        var i: usize = 0;
        var j: usize = 0;
        while (i < lm.items.len or j < rm.items.len) {
            const order: std.math.Order = if (i == lm.items.len) .gt else if (j == rm.items.len) .lt else std.mem.order(u8, &lm.items[i].key, &rm.items[j].key);
            switch (order) {
                .eq => {
                    if (lm.items[i].incomplete or rm.items[j].incomplete) {
                        try ls.append(self.scratch, lm.items[i]);
                        try rs.append(self.scratch, rm.items[j]);
                    } else if (self.labels != null) {
                        try matched.append(self.scratch, .{ .l = lm.items[i].text, .r = rm.items[j].text });
                    }
                    i += 1;
                    j += 1;
                },
                .lt => {
                    try ls.append(self.scratch, lm.items[i]);
                    i += 1;
                },
                .gt => {
                    try rs.append(self.scratch, rm.items[j]);
                    j += 1;
                },
            }
        }
        const lcount = ls.items.len;
        const rcount = rs.items.len;
        const label_mark = if (self.labels) |labels| labels.mark() else 0;
        var keep_labels = false;
        defer if (!keep_labels) if (self.labels) |labels| labels.rollback(label_mark);
        if (lcount == 0 and rcount == 0) {
            // Equal multisets. In a topology scope the labels still need the
            // members visited in canonical order; ties leave that unproved.
            if (self.labels != null) {
                if (tie) return .{ .verdict = .unresolved, .reason = .topology_unresolved };
                var matched_outcome: Outcome = .{};
                for (matched.items) |pair| {
                    const a = lazy.scan(pair.l) orelse continue;
                    const b = lazy.scan(pair.r) orelse continue;
                    const outcome = try self.value(a, b, length, false);
                    if (outcome.verdict == .unresolved and outcome.reason == .tolerance_unresolved) return outcome;
                    if (outcome.verdict == .changed) {
                        if (self.tolerance > 0 and total > 1) {
                            self.labels.?.rollback(label_mark);
                            return self.recheckExactTopology(lv, rv, total, matched.items, length, outcome, &keep_labels);
                        }
                        return outcome;
                    }
                    matched_outcome.merge(outcome);
                }
                // Unique canonical exact-digest pairing (`!tie`, `lcount == 0`)
                // is non-speculative: keep labels assigned before any deep
                // depth cutoff so sibling faces can still detect topology edits,
                // while propagating `matched_outcome` (including `.unresolved`).
                keep_labels = true;
                return matched_outcome;
            }
            keep_labels = true;
            return .{};
        }
        var matched_outcome: Outcome = .{};
        if (self.labels != null) for (matched.items) |pair| {
            const a = lazy.scan(pair.l) orelse continue;
            const b = lazy.scan(pair.r) orelse continue;
            const outcome = try self.value(a, b, length, false);
            if (outcome.verdict == .unresolved and outcome.reason == .tolerance_unresolved) return outcome;
            if (outcome.verdict == .changed) {
                if (self.tolerance > 0) {
                    self.labels.?.rollback(label_mark);
                    return self.recheckFullSet(lv, rv, total, ls.items, rs.items, length, tie, &keep_labels);
                }
                return if (tie) .{ .verdict = .unresolved, .reason = .topology_unresolved } else outcome;
            }
            matched_outcome.merge(outcome);
        };
        if (lcount != rcount) return self.changed(lv.text, rv.text);
        const cancelled_any = lcount < total;
        if (lcount > 1) {
            const byPosition = struct {
                fn less(_: void, x: Member, y: Member) bool {
                    return x.position < y.position;
                }
            }.less;
            try self.left.work.checkNow(self.left.borrow);
            wasm_sort.sortUnstable(Member, ls.items, {}, byPosition);
            try self.left.work.checkNow(self.left.borrow);
            wasm_sort.sortUnstable(Member, rs.items, {}, byPosition);
            const outcome = try self.matchLeftovers(ls.items, rs.items, lv, rv, length, tie);
            if (outcome.verdict == .equal or outcome.verdict == .within) {
                var final = outcome;
                final.merge(matched_outcome);
                if (final.verdict == .equal or final.verdict == .within) keep_labels = true;
                return final;
            }
            if (outcome.verdict == .unresolved and outcome.reason == .tolerance_unresolved) return outcome;
            // Exact-pair cancellation is only transitive when tolerance is 0.
            // Under active numeric tolerance, recheck the full set before
            // returning changed so tolerance chains across cancelled members
            // are never missed.
            if (cancelled_any and self.tolerance > 0) {
                if (self.labels) |labels| labels.rollback(label_mark);
                return self.recheckFullSet(lv, rv, total, ls.items, rs.items, length, tie, &keep_labels);
            }
            var final = outcome;
            final.merge(matched_outcome);
            return final;
        }
        if (lcount == 1) {
            const a = lazy.scan(ls.items[0].text) orelse return self.changed(lv.text, rv.text);
            const b = lazy.scan(rs.items[0].text) orelse return self.changed(lv.text, rv.text);
            const outcome = try self.value(a, b, length, false);
            if (outcome.verdict == .equal or outcome.verdict == .within) {
                var final = outcome;
                final.merge(matched_outcome);
                if (final.verdict == .equal or final.verdict == .within) keep_labels = true;
                return final;
            }
            if (self.labels) |labels| labels.rollback(label_mark);
            if (outcome.verdict == .unresolved and outcome.reason == .tolerance_unresolved) return outcome;
            if (outcome.verdict == .changed and self.labels != null and tie) return .{ .verdict = .unresolved, .reason = .topology_unresolved };
            if (cancelled_any and self.tolerance > 0) {
                const full = try self.recheckFullSet(lv, rv, total, ls.items, rs.items, length, tie, &keep_labels);
                if (full.verdict != .changed) return full;
                // Full set confirmed changed: preserve the detailed leaf witness
                // when the single leftover itself produced `.changed`.
                if (outcome.verdict == .changed) return outcome;
                return full;
            }
            var final = outcome;
            final.merge(matched_outcome);
            return final;
        }
        return .{ .verdict = .unresolved, .reason = if (self.labels != null) .topology_unresolved else .ambiguous };
    }

    fn collectMembers(a: std.mem.Allocator, inner: []const u8, total: usize, out: *std.ArrayList(Member)) !void {
        try out.ensureTotalCapacity(a, total);
        var position: u32 = 0;
        var it = lazy.ElementIterator.init(inner);
        while (it.next()) |text| : (position += 1) out.appendAssumeCapacity(.{ .key = undefined, .text = text, .position = position });
    }

    /// Try pairing `all_l` and `all_r` in source order inside the active
    /// topology scope. Keeps the assigned labels only if every pair proves
    /// equal or within tolerance.
    fn tryTopologySourceWitness(self: *Descent, all_l: []const Member, all_r: []const Member, lv: lazy.Value, rv: lazy.Value, length: bool) anyerror!Outcome {
        const labels = self.labels.?;
        const mark = labels.mark();
        var keep = false;
        defer if (!keep) labels.rollback(mark);
        var witness: Outcome = .{};
        for (all_l, all_r) |x, y| {
            const a = lazy.scan(x.text) orelse return self.changed(lv.text, rv.text);
            const b = lazy.scan(y.text) orelse return self.changed(lv.text, rv.text);
            const outcome = try self.value(a, b, length, false);
            if (outcome.verdict == .unresolved and outcome.reason == .tolerance_unresolved) return outcome;
            if (outcome.verdict != .equal and outcome.verdict != .within) return outcome;
            witness.merge(outcome);
        }
        keep = true;
        return witness;
    }

    /// Reconsider an all-exact topology multiset (`lcount == 0`, `!tie`,
    /// `total > 1`) whose canonical exact-digest pairing hit a label conflict
    /// under active numeric tolerance. Only returns `.changed` if the exact-
    /// digest bijection is proved unique even under standalone tolerance (no
    /// member can match any non-partner member standalone).
    fn recheckExactTopology(self: *Descent, lv: lazy.Value, rv: lazy.Value, total: usize, matched: []const MatchedPair, length: bool, exact_outcome: Outcome, keep_labels: *bool) anyerror!Outcome {
        var all_l: std.ArrayList(Member) = .empty;
        defer all_l.deinit(self.scratch);
        try collectMembers(self.scratch, lv.inner, total, &all_l);

        var all_r: std.ArrayList(Member) = .empty;
        defer all_r.deinit(self.scratch);
        try collectMembers(self.scratch, rv.inner, total, &all_r);

        const witness = try self.tryTopologySourceWitness(all_l.items, all_r.items, lv, rv, length);
        if (witness.verdict == .equal or witness.verdict == .within) {
            keep_labels.* = true;
            return witness;
        }
        if (witness.verdict == .unresolved) return witness;

        if (total > max_bipartite) return .{ .verdict = .unresolved, .reason = .topology_unresolved };

        const saved = self.labels;
        self.labels = null;
        defer self.labels = saved;
        for (matched, 0..) |p_pair, p| {
            const a = lazy.scan(p_pair.l) orelse continue;
            for (matched, 0..) |q_pair, q| {
                if (p == q) continue;
                const b = lazy.scan(q_pair.r) orelse continue;
                const outcome = try self.value(a, b, length, false);
                if (outcome.verdict == .unresolved) return outcome;
                if (outcome.verdict != .changed) return .{ .verdict = .unresolved, .reason = .topology_unresolved };
            }
        }
        return exact_outcome;
    }

    /// Recheck the full multiset (including previously cancelled exact pairs)
    /// when active numeric tolerance may admit a bijection across cancelled
    /// members (e.g. `[1.000000, 1.000008]` vs `[1.000008, 1.000016]`).
    fn recheckFullSet(self: *Descent, lv: lazy.Value, rv: lazy.Value, total: usize, ls: []const Member, rs: []const Member, length: bool, tie: bool, keep_labels: *bool) anyerror!Outcome {
        var all_l: std.ArrayList(Member) = .empty;
        defer all_l.deinit(self.scratch);
        try collectMembers(self.scratch, lv.inner, total, &all_l);

        var all_r: std.ArrayList(Member) = .empty;
        defer all_r.deinit(self.scratch);
        try collectMembers(self.scratch, rv.inner, total, &all_r);

        if (self.labels != null) {
            // First try the full source-order bijection with active topology
            // labels: if all members pair within tolerance with consistent
            // sharing, the multisets are proved within tolerance.
            const witness = try self.tryTopologySourceWitness(all_l.items, all_r.items, lv, rv, length);
            if (witness.verdict == .equal or witness.verdict == .within) {
                keep_labels.* = true;
                return witness;
            }
            if (witness.verdict == .unresolved) return witness;
            if (tie) return .{ .verdict = .unresolved, .reason = .topology_unresolved };

            // Otherwise test order-independent standalone disproof across all
            // leftovers against the full opposite set.
            var first_unresolved: ?Outcome = null;
            const saved = self.labels;
            self.labels = null;
            defer self.labels = saved;
            for (ls) |x| {
                const fa = lazy.scan(x.text) orelse return self.changed(lv.text, rv.text);
                var left_possible = false;
                for (all_r.items) |y| {
                    const b = lazy.scan(y.text) orelse return self.changed(lv.text, rv.text);
                    const outcome = try self.value(fa, b, length, false);
                    if (outcome.verdict == .unresolved and outcome.reason == .tolerance_unresolved) return outcome;
                    if (outcome.verdict == .unresolved and first_unresolved == null) first_unresolved = outcome;
                    if (outcome.verdict != .changed) {
                        left_possible = true;
                        break;
                    }
                }
                if (!left_possible) return self.changed(lv.text, rv.text);
            }
            for (rs) |y| {
                const fb = lazy.scan(y.text) orelse return self.changed(lv.text, rv.text);
                var right_possible = false;
                for (all_l.items) |x| {
                    const a = lazy.scan(x.text) orelse return self.changed(lv.text, rv.text);
                    const outcome = try self.value(a, fb, length, false);
                    if (outcome.verdict == .unresolved and outcome.reason == .tolerance_unresolved) return outcome;
                    if (outcome.verdict == .unresolved and first_unresolved == null) first_unresolved = outcome;
                    if (outcome.verdict != .changed) {
                        right_possible = true;
                        break;
                    }
                }
                if (!right_possible) return self.changed(lv.text, rv.text);
            }
            return first_unresolved orelse Outcome{ .verdict = .unresolved, .reason = .topology_unresolved };
        }

        const grid: ?[]Edge = if (total <= max_bipartite) try self.scratch.alloc(Edge, total * total) else null;
        defer if (grid) |g| self.scratch.free(g);
        if (grid) |g| @memset(g, .unknown);
        var first_unresolved: ?Outcome = null;

        // Order-independent full-set disproof across every leftover on both sides.
        for (ls) |x| {
            const row: usize = x.position;
            const fa = lazy.scan(all_l.items[row].text) orelse return self.changed(lv.text, rv.text);
            var left_possible = false;
            for (all_r.items, 0..) |y, col| {
                if (grid) |g| {
                    const cached = g[row * total + col];
                    if (cached != .unknown) {
                        if (cached != .changed) {
                            left_possible = true;
                            break;
                        }
                        continue;
                    }
                }
                const b = lazy.scan(y.text) orelse return self.changed(lv.text, rv.text);
                const outcome = try self.value(fa, b, length, false);
                if (outcome.verdict == .unresolved and outcome.reason == .tolerance_unresolved) return outcome;
                if (outcome.verdict == .unresolved and first_unresolved == null) first_unresolved = outcome;
                if (grid) |g| g[row * total + col] = edgeOf(outcome);
                if (outcome.verdict != .changed) {
                    left_possible = true;
                    break;
                }
            }
            if (!left_possible) return self.changed(lv.text, rv.text);
        }
        for (rs) |y| {
            const col: usize = y.position;
            const fb = lazy.scan(all_r.items[col].text) orelse return self.changed(lv.text, rv.text);
            var right_possible = false;
            for (all_l.items, 0..) |x, row| {
                if (grid) |g| {
                    const cached = g[row * total + col];
                    if (cached != .unknown) {
                        if (cached != .changed) {
                            right_possible = true;
                            break;
                        }
                        continue;
                    }
                }
                const a = lazy.scan(x.text) orelse return self.changed(lv.text, rv.text);
                const outcome = try self.value(a, fb, length, false);
                if (outcome.verdict == .unresolved and outcome.reason == .tolerance_unresolved) return outcome;
                if (outcome.verdict == .unresolved and first_unresolved == null) first_unresolved = outcome;
                if (grid) |g| g[row * total + col] = edgeOf(outcome);
                if (outcome.verdict != .changed) {
                    right_possible = true;
                    break;
                }
            }
            if (!right_possible) return self.changed(lv.text, rv.text);
        }

        const g = grid orelse return first_unresolved orelse Outcome{ .verdict = .unresolved, .reason = .ambiguous };
        return self.solveBipartite(all_l.items, all_r.items, lv, rv, length, g, first_unresolved);
    }

    fn matchLeftovers(self: *Descent, ls: []const Member, rs: []const Member, lv: lazy.Value, rv: lazy.Value, length: bool, tie: bool) anyerror!Outcome {
        const k = ls.len;
        // Snapshot tentative topology labels before Phase 1 so any failure or
        // error rolls back all speculative insertions cleanly.
        const label_mark = if (self.labels) |labels| labels.mark() else 0;
        var keep_labels = false;
        defer if (!keep_labels) if (self.labels) |labels| labels.rollback(label_mark);

        // Phase 1: try leftovers in source order as a fast witness bijection.
        var witness: Outcome = .{};
        var diag_within: [max_bipartite]bool = @splat(false);
        var fail_idx: ?usize = null;
        var fail_outcome: Outcome = .{};
        for (ls, rs, 0..) |x, y, idx| {
            const a = lazy.scan(x.text) orelse return self.changed(lv.text, rv.text);
            const b = lazy.scan(y.text) orelse return self.changed(lv.text, rv.text);
            const outcome = try self.value(a, b, length, false);
            if (outcome.verdict == .unresolved and outcome.reason == .tolerance_unresolved) return outcome;
            if (outcome.verdict != .equal and outcome.verdict != .within) {
                fail_idx = idx;
                fail_outcome = outcome;
                break;
            }
            if (idx < max_bipartite) diag_within[idx] = outcome.verdict == .within;
            witness.merge(outcome);
        }
        const fi = fail_idx orelse {
            keep_labels = true;
            return witness;
        };
        if (self.labels) |labels| labels.rollback(label_mark);

        // Inside a shared topology scope, standalone comparisons ignore
        // cross-member sharing so they cannot prove equality, but they can
        // prove inequality: scan every leftover on both sides (starting at
        // `fi` for fast disproof) so classification is independent of source
        // order.
        if (self.labels != null) {
            if (fail_outcome.verdict == .unresolved) return fail_outcome;
            if (tie) return .{ .verdict = .unresolved, .reason = .topology_unresolved };
            var first_unresolved: ?Outcome = null;
            const saved = self.labels;
            self.labels = null;
            defer self.labels = saved;
            for (0..k) |lstep| {
                const i = (fi + lstep) % k;
                const a = lazy.scan(ls[i].text) orelse return self.changed(lv.text, rv.text);
                var left_possible = false;
                for (0..k) |rstep| {
                    const j = (i + rstep) % k;
                    const b = lazy.scan(rs[j].text) orelse return self.changed(lv.text, rv.text);
                    const outcome = try self.value(a, b, length, false);
                    if (outcome.verdict == .unresolved and outcome.reason == .tolerance_unresolved) return outcome;
                    if (outcome.verdict == .unresolved and first_unresolved == null) first_unresolved = outcome;
                    if (outcome.verdict != .changed) {
                        left_possible = true;
                        break;
                    }
                }
                if (!left_possible) return self.changed(lv.text, rv.text);
            }
            for (0..k) |rstep| {
                const j = (fi + rstep) % k;
                const b = lazy.scan(rs[j].text) orelse return self.changed(lv.text, rv.text);
                var right_possible = false;
                for (0..k) |lstep| {
                    const i = (j + lstep) % k;
                    const a = lazy.scan(ls[i].text) orelse return self.changed(lv.text, rv.text);
                    const outcome = try self.value(a, b, length, false);
                    if (outcome.verdict == .unresolved and outcome.reason == .tolerance_unresolved) return outcome;
                    if (outcome.verdict == .unresolved and first_unresolved == null) first_unresolved = outcome;
                    if (outcome.verdict != .changed) {
                        right_possible = true;
                        break;
                    }
                }
                if (!right_possible) return self.changed(lv.text, rv.text);
            }
            return first_unresolved orelse Outcome{ .verdict = .unresolved, .reason = .topology_unresolved };
        }

        // Outside topology scopes: allocate the compatibility grid only when k
        // fits the bounded exact bipartite matching.
        const grid: ?[]Edge = if (k <= max_bipartite) try self.scratch.alloc(Edge, k * k) else null;
        defer if (grid) |g| self.scratch.free(g);
        if (grid) |g| {
            @memset(g, .unknown);
            for (0..fi) |d| g[d * k + d] = if (diag_within[d]) .within else .equal;
            g[fi * k + fi] = edgeOf(fail_outcome);
        }
        var first_unresolved: ?Outcome = if (fail_outcome.verdict == .unresolved) fail_outcome else null;

        // Phase 2: O(k) disproof — if ls[fi] or rs[fi] is incompatible with
        // every member on the opposite side, no bijection can exist.
        if (fail_outcome.verdict == .changed) {
            const fa = lazy.scan(ls[fi].text) orelse return self.changed(lv.text, rv.text);
            var left_possible = false;
            for (rs, 0..) |y, j| {
                if (j == fi) continue;
                const b = lazy.scan(y.text) orelse return self.changed(lv.text, rv.text);
                const outcome = try self.value(fa, b, length, false);
                if (outcome.verdict == .unresolved and outcome.reason == .tolerance_unresolved) return outcome;
                if (outcome.verdict == .unresolved and first_unresolved == null) first_unresolved = outcome;
                if (grid) |g| g[fi * k + j] = edgeOf(outcome);
                if (outcome.verdict != .changed) {
                    left_possible = true;
                    break;
                }
            }
            if (!left_possible) return self.changed(lv.text, rv.text);

            const fb = lazy.scan(rs[fi].text) orelse return self.changed(lv.text, rv.text);
            var right_possible = false;
            for (ls, 0..) |x, i| {
                if (i == fi) continue;
                const a = lazy.scan(x.text) orelse return self.changed(lv.text, rv.text);
                const outcome = try self.value(a, fb, length, false);
                if (outcome.verdict == .unresolved and outcome.reason == .tolerance_unresolved) return outcome;
                if (outcome.verdict == .unresolved and first_unresolved == null) first_unresolved = outcome;
                if (grid) |g| g[i * k + fi] = edgeOf(outcome);
                if (outcome.verdict != .changed) {
                    right_possible = true;
                    break;
                }
            }
            if (!right_possible) return self.changed(lv.text, rv.text);
        }

        // Phase 3: exact bipartite matching over bounded leftover sets, or
        // order-independent zero-partner disproof when k > max_bipartite.
        const g = grid orelse {
            for (ls, 0..) |x, row| {
                if (row < fi or (row == fi and fail_outcome.verdict == .changed)) continue;
                const a = lazy.scan(x.text) orelse return self.changed(lv.text, rv.text);
                var row_possible = false;
                for (rs, 0..) |y, col| {
                    if (row == fi and col == fi) {
                        if (fail_outcome.verdict != .changed) {
                            row_possible = true;
                            break;
                        }
                        continue;
                    }
                    const b = lazy.scan(y.text) orelse return self.changed(lv.text, rv.text);
                    const outcome = try self.value(a, b, length, false);
                    if (outcome.verdict == .unresolved and outcome.reason == .tolerance_unresolved) return outcome;
                    if (outcome.verdict == .unresolved and first_unresolved == null) first_unresolved = outcome;
                    if (outcome.verdict != .changed) {
                        row_possible = true;
                        break;
                    }
                }
                if (!row_possible) return self.changed(lv.text, rv.text);
            }
            for (rs, 0..) |y, col| {
                if (col < fi or (col == fi and fail_outcome.verdict == .changed)) continue;
                const b = lazy.scan(y.text) orelse return self.changed(lv.text, rv.text);
                var col_possible = false;
                for (ls, 0..) |x, row| {
                    if (row == fi and col == fi) {
                        if (fail_outcome.verdict != .changed) {
                            col_possible = true;
                            break;
                        }
                        continue;
                    }
                    const a = lazy.scan(x.text) orelse return self.changed(lv.text, rv.text);
                    const outcome = try self.value(a, b, length, false);
                    if (outcome.verdict == .unresolved and outcome.reason == .tolerance_unresolved) return outcome;
                    if (outcome.verdict == .unresolved and first_unresolved == null) first_unresolved = outcome;
                    if (outcome.verdict != .changed) {
                        col_possible = true;
                        break;
                    }
                }
                if (!col_possible) return self.changed(lv.text, rv.text);
            }
            return first_unresolved orelse Outcome{ .verdict = .unresolved, .reason = .ambiguous };
        };
        return self.solveBipartite(ls, rs, lv, rv, length, g, first_unresolved);
    }

    fn solveBipartite(self: *Descent, ls: []const Member, rs: []const Member, lv: lazy.Value, rv: lazy.Value, length: bool, g: []Edge, initial_unresolved: ?Outcome) anyerror!Outcome {
        const k = ls.len;
        var first_unresolved = initial_unresolved;
        for (0..k) |row| {
            const a = lazy.scan(ls[row].text) orelse return self.changed(lv.text, rv.text);
            var row_possible = false;
            for (0..k) |col| {
                const idx = row * k + col;
                if (g[idx] == .unknown) {
                    const b = lazy.scan(rs[col].text) orelse return self.changed(lv.text, rv.text);
                    const outcome = try self.value(a, b, length, false);
                    if (outcome.verdict == .unresolved and outcome.reason == .tolerance_unresolved) return outcome;
                    if (outcome.verdict == .unresolved and first_unresolved == null) first_unresolved = outcome;
                    g[idx] = edgeOf(outcome);
                }
                if (g[idx] != .changed) row_possible = true;
            }
            if (!row_possible) return self.changed(lv.text, rv.text);
        }
        for (0..k) |col| {
            var col_possible = false;
            for (0..k) |row| {
                if (g[row * k + col] != .changed) {
                    col_possible = true;
                    break;
                }
            }
            if (!col_possible) return self.changed(lv.text, rv.text);
        }

        var match_r: [max_bipartite]u8 = undefined;
        if (try self.maxMatching(k, g, false, match_r[0..k]) == k) {
            var any_within = false;
            for (0..k) |col| {
                if (g[@as(usize, match_r[col]) * k + col] == .within) {
                    any_within = true;
                    break;
                }
            }
            return .{ .verdict = if (any_within) .within else .equal };
        }
        if (first_unresolved == null) return self.changed(lv.text, rv.text);
        if (try self.maxMatching(k, g, true, match_r[0..k]) < k) return self.changed(lv.text, rv.text);
        return first_unresolved.?;
    }

    fn maxMatching(self: *Descent, k: usize, grid: []const Edge, allow_unresolved: bool, match_r: []u8) !usize {
        @memset(match_r, 0xff);
        var matched_count: usize = 0;
        for (0..k) |u| {
            try self.left.work.charge(1, self.left.borrow);
            var visited: [max_bipartite]bool = @splat(false);
            if (augment(k, grid, allow_unresolved, u, match_r, &visited)) {
                matched_count += 1;
            }
        }
        return matched_count;
    }

    fn augment(k: usize, grid: []const Edge, allow_unresolved: bool, u: usize, match_r: []u8, visited: *[max_bipartite]bool) bool {
        for (0..k) |v| {
            if (visited[v]) continue;
            const ok = switch (grid[u * k + v]) {
                .equal, .within => true,
                .unresolved => allow_unresolved,
                .changed, .unknown => false,
            };
            if (!ok) continue;
            visited[v] = true;
            if (match_r[v] == 0xff or augment(k, grid, allow_unresolved, match_r[v], match_r, visited)) {
                match_r[v] = @intCast(u);
                return true;
            }
        }
        return false;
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
                try labels.assign(self.scratch, l.slot, r.slot);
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
            try labels.assign(self.scratch, l.slot, r.slot);
            self.labels = &labels;
            defer self.labels = null;
            var outcome = try self.node(l, r, false);
            if (outcome.verdict == .changed and (ld.flags.tie or rd.flags.tie)) outcome = .{ .verdict = .unresolved, .reason = .topology_unresolved };
            return outcome;
        }
        return self.node(l, r, self.labels == null);
    }

    fn node(self: *Descent, l: pin.Row, r: pin.Row, memoise: bool) anyerror!Outcome {
        const key = (@as(u64, l.slot) << 32) | r.slot;
        if (self.active.get(key)) |hit_depth| {
            self.cycle_low = @min(self.cycle_low, hit_depth);
            return .{};
        }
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
        if (!try self.charge(@sizeOf(Step))) return self.exhausted();
        const events = self.volatile_events;
        const entry_depth = self.depth;
        const parent_cycle_low = self.cycle_low;
        self.cycle_low = none;
        defer if (self.cycle_low < entry_depth) {
            self.cycle_low = @min(parent_cycle_low, self.cycle_low);
        } else {
            self.cycle_low = parent_cycle_low;
        };
        self.depth += 1;
        defer self.depth -= 1;
        const lname = self.left.table.typeName(l.type_id);
        const rname = self.right.table.typeName(r.type_id);
        var outcome: Outcome = .{};
        if (!std.mem.eql(u8, lname, rname)) {
            outcome = self.changed(lname, rname);
        } else {
            try self.active.put(self.scratch, key, entry_depth);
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
        // An exhausted allowance, depth bound, or coinductive assumption on an
        // active ancestor cycle is a property of this traversal stack, not the
        // pair itself.
        if (memoise and self.cycle_low >= entry_depth and (outcome.verdict == .changed or self.volatile_events == events)) {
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
            if (!try self.charge(1)) return self.exhausted();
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

const MultiItemTest = struct {
    const engine = @import("engine.zig");
    const result_mod = @import("result.zig");
    const Model = @import("../pin_test.zig").Model;

    fn buildBoxes(a: std.mem.Allocator, lengths: []const []const u8, extra_ref: ?u64) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(a);
        errdefer out.deinit();
        const w = &out.writer;
        try w.writeAll(
            \\ISO-10303-21;
            \\HEADER;
            \\FILE_DESCRIPTION((''),'2;1');
            \\FILE_NAME('','2026-01-01T00:00:00',(''),(''),'','','');
            \\FILE_SCHEMA(('IFC4'));
            \\ENDSEC;
            \\DATA;
            \\#1=IFCPROJECT('0000000000000000000001',$,'P',$,$,$,$,(#2),#3);
            \\#2=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-5,#4,$);
            \\#3=IFCUNITASSIGNMENT((#5));
            \\#4=IFCAXIS2PLACEMENT3D(#6,$,$);
            \\#5=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);
            \\#6=IFCCARTESIANPOINT((0.,0.,0.));
            \\#7=IFCLOCALPLACEMENT($,#4);
            \\#8=IFCDIRECTION((0.,0.,1.));
            \\#9=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,0.5,0.3);
            \\
        );
        for (lengths, 0..) |len_str, idx| {
            try w.print("#{d}=IFCEXTRUDEDAREASOLID(#9,$,#8,{s});\n", .{ 20 + idx, len_str });
        }
        try w.writeAll("#11=IFCSHAPEREPRESENTATION(#2,'Body','SweptSolid',(");
        for (lengths, 0..) |_, idx| {
            if (idx != 0) try w.writeByte(',');
            try w.print("#{d}", .{20 + idx});
        }
        if (extra_ref) |ref| {
            if (lengths.len != 0) try w.writeByte(',');
            try w.print("#{d}", .{ref});
        }
        try w.writeAll(
            \\));
            \\#12=IFCPRODUCTDEFINITIONSHAPE($,$,(#11));
            \\#13=IFCDUCTFITTING('0000000000000000000002',$,'Tee',$,$,#7,#12,$,$);
            \\ENDSEC;
            \\END-ISO-10303-21;
            \\
        );
        return out.toOwnedSlice();
    }

    fn comparePair(a: std.mem.Allocator, left_bytes: []const u8, right_bytes: []const u8, request: engine.Request) !*result_mod.Result {
        const l = try Model.open(a, left_bytes, 701);
        defer l.deinit();
        const r = try Model.open(a, right_bytes, 702);
        defer r.deinit();
        const ls = try l.acquire();
        defer ls.releaseLocked();
        const rs = try r.acquire();
        defer rs.releaseLocked();
        var lb = try pin.Borrow.begin(ls);
        defer lb.end();
        var rb = try pin.Borrow.begin(rs);
        defer rb.end();
        return engine.compare(a, .{ .borrow = &lb }, .{ .borrow = &rb }, request);
    }
};

test "compare (#143): multi-item shape changes report changed/representation instead of unresolved/ambiguous" {
    const t = std.testing;
    const a = t.allocator;

    const Case = struct {
        from: []const []const u8,
        to: []const []const u8,
        expect_changed: bool,
    };
    const cases = [_]Case{
        // One box of three changed.
        .{ .from = &.{ "1.", "2.", "3." }, .to = &.{ "1.", "2.", "4." }, .expect_changed = true },
        // Two boxes of three changed (#143 primary reproducer).
        .{ .from = &.{ "1.", "2.", "3." }, .to = &.{ "1.", "5.", "4." }, .expect_changed = true },
        // All three boxes changed.
        .{ .from = &.{ "1.", "2.", "3." }, .to = &.{ "4.", "5.", "6." }, .expect_changed = true },
        // Mixed unchanged + 2 changed.
        .{ .from = &.{ "1.", "2.", "3.", "4." }, .to = &.{ "1.", "9.", "3.", "8." }, .expect_changed = true },
        // Reordered identical boxes -> unchanged.
        .{ .from = &.{ "1.", "2.", "3." }, .to = &.{ "3.", "1.", "2." }, .expect_changed = false },
        // Reordered within-tolerance boxes -> unchanged.
        .{ .from = &.{ "1.", "2.", "3." }, .to = &.{ "3.000001", "1.000001", "2.000001" }, .expect_changed = false },
        // Reordered 2 within tolerance + 1 changed beyond tolerance -> changed.
        .{ .from = &.{ "1.", "2.", "3." }, .to = &.{ "2.000001", "1.000001", "5." }, .expect_changed = true },
        // Multiplicity mismatch within tolerance -> changed (Hall's condition).
        .{ .from = &.{ "1.", "1.", "2." }, .to = &.{ "1.000001", "2.000001", "2.000002" }, .expect_changed = true },
    };

    for (cases) |tc| {
        const left = try MultiItemTest.buildBoxes(a, tc.from, null);
        defer a.free(left);
        const right = try MultiItemTest.buildBoxes(a, tc.to, null);
        defer a.free(right);
        const res = try MultiItemTest.comparePair(a, left, right, .{});
        defer res.destroy();
        try t.expectEqual(MultiItemTest.result_mod.Status.complete, res.status);
        if (tc.expect_changed) {
            try t.expectEqual(@as(usize, 1), res.products.items.len);
            const product = res.products.items[0];
            try t.expectEqual(types.ProductStatus.changed, product.status);
            try t.expectEqual(@as(u32, 1), product.counts[@backingInt(types.Category.representation)]);
            try t.expectEqual(@as(usize, 0), product.reasons.count());
        } else {
            try t.expectEqual(@as(usize, 0), res.products.items.len);
        }
    }

    // Dangling refs alongside a single changed box remain unresolved (each
    // dangling ref could have been the opposite known box).
    {
        const left = try MultiItemTest.buildBoxes(a, &.{"1."}, 9991);
        defer a.free(left);
        const right = try MultiItemTest.buildBoxes(a, &.{"5."}, 9992);
        defer a.free(right);
        const res = try MultiItemTest.comparePair(a, left, right, .{});
        defer res.destroy();
        try t.expectEqual(@as(usize, 1), res.products.items.len);
        const product = res.products.items[0];
        try t.expectEqual(types.ProductStatus.unresolved, product.status);
        try t.expect(product.reasons.contains(.incomplete_reference));
    }

    // Two distinct changed boxes plus only one dangling ref on each side:
    // even pairing the dangling refs with opposite boxes leaves a mismatch.
    {
        const left = try MultiItemTest.buildBoxes(a, &.{ "1.", "2." }, 9991);
        defer a.free(left);
        const right = try MultiItemTest.buildBoxes(a, &.{ "5.", "6." }, 9992);
        defer a.free(right);
        const res = try MultiItemTest.comparePair(a, left, right, .{});
        defer res.destroy();
        try t.expectEqual(@as(usize, 1), res.products.items.len);
        const product = res.products.items[0];
        try t.expectEqual(types.ProductStatus.changed, product.status);
        try t.expectEqual(@as(u32, 1), product.counts[@backingInt(types.Category.representation)]);
    }

    // Large leftover set (> max_bipartite = 64) still proves changed via Phase 2 O(k) disproof.
    {
        var from_buf: [70][16]u8 = undefined;
        var to_buf: [70][16]u8 = undefined;
        var from_slices: [70][]const u8 = undefined;
        var to_slices: [70][]const u8 = undefined;
        for (0..70) |idx| {
            from_slices[idx] = try std.fmt.bufPrint(&from_buf[idx], "{d}.", .{idx + 1});
            to_slices[idx] = try std.fmt.bufPrint(&to_buf[idx], "{d}.", .{idx + 200});
        }
        const left = try MultiItemTest.buildBoxes(a, &from_slices, null);
        defer a.free(left);
        const right = try MultiItemTest.buildBoxes(a, &to_slices, null);
        defer a.free(right);
        const res = try MultiItemTest.comparePair(a, left, right, .{});
        defer res.destroy();
        try t.expectEqual(MultiItemTest.result_mod.Status.complete, res.status);
        try t.expectEqual(@as(usize, 1), res.products.items.len);
        try t.expectEqual(types.ProductStatus.changed, res.products.items[0].status);
        try t.expectEqual(@as(u32, 1), res.products.items[0].counts[@backingInt(types.Category.representation)]);
    }
}

test "compare (#143): mapped door switching between two-box RepresentationMaps reports changed with fast/full parity" {
    const t = std.testing;
    const a = t.allocator;
    const base_src =
        \\ISO-10303-21;
        \\HEADER;
        \\FILE_DESCRIPTION((''),'2;1');
        \\FILE_NAME('','2026-01-01T00:00:00',(''),(''),'','','');
        \\FILE_SCHEMA(('IFC4'));
        \\ENDSEC;
        \\DATA;
        \\#1=IFCPROJECT('0000000000000000000001',$,'P',$,$,$,$,(#2),#3);
        \\#2=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-5,#4,$);
        \\#3=IFCUNITASSIGNMENT((#5));
        \\#4=IFCAXIS2PLACEMENT3D(#6,$,$);
        \\#5=IFCSIUNIT(*,.LENGTHUNIT.,.MILLI.,.METRE.);
        \\#6=IFCCARTESIANPOINT((0.,0.,0.));
        \\#7=IFCLOCALPLACEMENT($,#4);
        \\#8=IFCDIRECTION((0.,0.,1.));
        \\#20=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,900.,60.);
        \\#21=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,800.,60.);
        \\#22=IFCEXTRUDEDAREASOLID(#20,#4,#8,2100.);
        \\#23=IFCEXTRUDEDAREASOLID(#21,#4,#8,2000.);
        \\#24=IFCSHAPEREPRESENTATION(#2,'Body','SweptSolid',(#22,#23));
        \\#30=IFCREPRESENTATIONMAP(#4,#24);
        \\#31=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,1100.,60.);
        \\#32=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,1000.,60.);
        \\#33=IFCEXTRUDEDAREASOLID(#31,#4,#8,2100.);
        \\#34=IFCEXTRUDEDAREASOLID(#32,#4,#8,2000.);
        \\#35=IFCSHAPEREPRESENTATION(#2,'Body','SweptSolid',(#33,#34));
        \\#40=IFCREPRESENTATIONMAP(#4,#35);
        \\#50=IFCCARTESIANTRANSFORMATIONOPERATOR3D($,$,#6,$,$);
        \\#51=IFCMAPPEDITEM(#30,#50);
        \\#52=IFCSHAPEREPRESENTATION(#2,'Body','MappedRepresentation',(#51));
        \\#53=IFCPRODUCTDEFINITIONSHAPE($,$,(#52));
        \\#54=IFCDOOR('0000000000000000000002',$,'Door',$,$,#7,#53,$,2100.,900.,$,$,$);
        \\ENDSEC;
        \\END-ISO-10303-21;
        \\
    ;
    const model = try MultiItemTest.Model.open(a, base_src, 703);
    defer model.deinit();
    const before = try model.acquire();
    defer before.releaseLocked();
    try model.overlay.begin();
    try model.replace(51, "#51=IFCMAPPEDITEM(#40,#50);");
    _ = try model.overlay.commit(model.base());
    const after = try model.acquire();
    defer after.releaseLocked();

    var lb = try pin.Borrow.begin(before);
    defer lb.end();
    var rb = try pin.Borrow.begin(after);
    defer rb.end();
    var cats: types.Categories = .empty;
    cats.insert(.representation);
    const res = try MultiItemTest.engine.compare(a, .{ .borrow = &lb }, .{ .borrow = &rb }, .{ .categories = cats });
    defer res.destroy();
    try t.expectEqual(MultiItemTest.result_mod.Status.complete, res.status);
    try t.expectEqual(@as(usize, 1), res.products.items.len);
    const product = res.products.items[0];
    try t.expectEqual(types.ProductStatus.changed, product.status);
    try t.expectEqual(@as(u32, 1), product.counts[@backingInt(types.Category.representation)]);
    try t.expectEqual(@as(usize, 0), product.reasons.count());
}

test "compare (#143 review): tolerance chains across exact-matched members do not falsely report changed" {
    const t = std.testing;
    const a = t.allocator;

    // 3-item chain: 1.000008 matches exactly on both sides, but greedy
    // cancellation leaves (1.000000, 1.000016) > 1e-5 even though
    // 1.000000<->1.000008, 1.000008<->1.000016, 2.000000<->2.000001 is within 1e-5.
    {
        const left = try MultiItemTest.buildBoxes(a, &.{ "1.000000", "1.000008", "2.000000" }, null);
        defer a.free(left);
        const right = try MultiItemTest.buildBoxes(a, &.{ "1.000008", "1.000016", "2.000001" }, null);
        defer a.free(right);
        const res = try MultiItemTest.comparePair(a, left, right, .{});
        defer res.destroy();
        try t.expectEqual(MultiItemTest.result_mod.Status.complete, res.status);
        try t.expectEqual(@as(usize, 0), res.products.items.len);
    }

    // 2-item chain (single leftover after greedy cancellation).
    {
        const left = try MultiItemTest.buildBoxes(a, &.{ "1.000000", "1.000008" }, null);
        defer a.free(left);
        const right = try MultiItemTest.buildBoxes(a, &.{ "1.000008", "1.000016" }, null);
        defer a.free(right);
        const res = try MultiItemTest.comparePair(a, left, right, .{});
        defer res.destroy();
        try t.expectEqual(MultiItemTest.result_mod.Status.complete, res.status);
        try t.expectEqual(@as(usize, 0), res.products.items.len);
    }

    // Negative control: 3rd box actually changed beyond tolerance -> changed.
    {
        const left = try MultiItemTest.buildBoxes(a, &.{ "1.000000", "1.000008", "2.000000" }, null);
        defer a.free(left);
        const right = try MultiItemTest.buildBoxes(a, &.{ "1.000008", "1.000016", "5.000000" }, null);
        defer a.free(right);
        const res = try MultiItemTest.comparePair(a, left, right, .{});
        defer res.destroy();
        try t.expectEqual(MultiItemTest.result_mod.Status.complete, res.status);
        try t.expectEqual(@as(usize, 1), res.products.items.len);
        try t.expectEqual(types.ProductStatus.changed, res.products.items[0].status);
        try t.expectEqual(@as(u32, 1), res.products.items[0].counts[@backingInt(types.Category.representation)]);
    }

    // Large n > max_bipartite (70 items) with a tolerance chain across a
    // cancelled member stays unresolved (never a false changed).
    {
        var from_buf: [70][16]u8 = undefined;
        var to_buf: [70][16]u8 = undefined;
        var from_slices: [70][]const u8 = undefined;
        var to_slices: [70][]const u8 = undefined;
        from_slices[0] = "1.000000";
        from_slices[1] = "1.000008";
        to_slices[0] = "1.000008";
        to_slices[1] = "1.000016";
        for (2..70) |idx| {
            from_slices[idx] = try std.fmt.bufPrint(&from_buf[idx], "{d}.000000", .{idx + 10});
            to_slices[idx] = try std.fmt.bufPrint(&to_buf[idx], "{d}.000000", .{idx + 10});
        }
        const left = try MultiItemTest.buildBoxes(a, &from_slices, null);
        defer a.free(left);
        const right = try MultiItemTest.buildBoxes(a, &to_slices, null);
        defer a.free(right);
        const res = try MultiItemTest.comparePair(a, left, right, .{});
        defer res.destroy();
        try t.expectEqual(@as(usize, 1), res.products.items.len);
        try t.expectEqual(types.ProductStatus.unresolved, res.products.items[0].status);
        try t.expect(res.products.items[0].reasons.contains(.ambiguous));
    }
}

test "compare (#143 review): coinductive active-cycle assumptions never poison memo across products" {
    const t = std.testing;
    const a = t.allocator;

    const buildCyclic = struct {
        fn make(alloc: std.mem.Allocator, g1: []const u8, g2: []const u8, p1_items: []const u8, d22: []const u8, d24: []const u8) ![]u8 {
            return std.fmt.allocPrint(alloc,
                \\ISO-10303-21;
                \\HEADER;
                \\FILE_DESCRIPTION((''),'2;1');
                \\FILE_NAME('','2026-01-01T00:00:00',(''),(''),'','','');
                \\FILE_SCHEMA(('IFC4'));
                \\ENDSEC;
                \\DATA;
                \\#1=IFCPROJECT('0000000000000000000001',$,'P',$,$,$,$,(#2),#3);
                \\#2=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-5,#4,$);
                \\#3=IFCUNITASSIGNMENT((#5));
                \\#4=IFCAXIS2PLACEMENT3D(#6,$,$);
                \\#5=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);
                \\#6=IFCCARTESIANPOINT((0.,0.,0.));
                \\#7=IFCLOCALPLACEMENT($,#4);
                \\#8=IFCDIRECTION((0.,0.,1.));
                \\#9=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,0.5,0.3);
                \\#22=IFCEXTRUDEDAREASOLID(#9,$,#8,{s});
                \\#23=IFCEXTRUDEDAREASOLID(#9,$,#8,2.000);
                \\#24=IFCEXTRUDEDAREASOLID(#9,$,#8,{s});
                \\#20=IFCBOOLEANRESULT(.UNION.,#21,#22);
                \\#21=IFCBOOLEANRESULT(.UNION.,#20,#23);
                \\#30=IFCSHAPEREPRESENTATION(#2,'Body','CSG',({s}));
                \\#31=IFCPRODUCTDEFINITIONSHAPE($,$,(#30));
                \\#32=IFCDUCTFITTING('{s}',$,'P1',$,$,#7,#31,$,$);
                \\#40=IFCSHAPEREPRESENTATION(#2,'Body','CSG',(#21));
                \\#41=IFCPRODUCTDEFINITIONSHAPE($,$,(#40));
                \\#42=IFCDUCTFITTING('{s}',$,'P2',$,$,#7,#41,$,$);
                \\ENDSEC;
                \\END-ISO-10303-21;
                \\
            , .{ d22, d24, p1_items, g1, g2 });
        }
    }.make;

    // Test both GUID orders (P1 first vs P2 first) and reordered members on P1.
    const orders = [_][2][]const u8{
        .{ "0000000000000000000002", "0000000000000000000003" },
        .{ "0000000000000000000003", "0000000000000000000002" },
    };
    for (orders) |guids| {
        const left = try buildCyclic(a, guids[0], guids[1], "#20,#24", "1.000", "3.000");
        defer a.free(left);
        const right = try buildCyclic(a, guids[0], guids[1], "#24,#20", "5.000", "7.000");
        defer a.free(right);
        const res = try MultiItemTest.comparePair(a, left, right, .{});
        defer res.destroy();
        try t.expectEqual(MultiItemTest.result_mod.Status.complete, res.status);
        try t.expectEqual(@as(usize, 2), res.products.items.len);
        for (res.products.items) |product| {
            try t.expectEqual(types.ProductStatus.changed, product.status);
            try t.expectEqual(@as(u32, 1), product.counts[@backingInt(types.Category.representation)]);
            try t.expectEqual(@as(usize, 0), product.reasons.count());
        }
    }
}

test "compare (#143 review): candidate descent charges global limits.work and cancel_at_work" {
    const t = std.testing;
    const a = t.allocator;

    // 40 boxes reversed and perturbed within tolerance forces quadratic
    // candidate grid probing in solveBipartite.
    const n = 40;
    var from_buf: [n][16]u8 = undefined;
    var to_buf: [n][16]u8 = undefined;
    var from_slices: [n][]const u8 = undefined;
    var to_slices: [n][]const u8 = undefined;
    for (0..n) |idx| {
        from_slices[idx] = try std.fmt.bufPrint(&from_buf[idx], "{d}.000000", .{idx + 1});
        to_slices[n - 1 - idx] = try std.fmt.bufPrint(&to_buf[n - 1 - idx], "{d}.000001", .{idx + 1});
    }
    const left = try MultiItemTest.buildBoxes(a, &from_slices, null);
    defer a.free(left);
    const right = try MultiItemTest.buildBoxes(a, &to_slices, null);
    defer a.free(right);

    // Unbounded: completes as unchanged and global work accounts for descent visits.
    const full = try MultiItemTest.comparePair(a, left, right, .{});
    defer full.destroy();
    try t.expectEqual(MultiItemTest.result_mod.Status.complete, full.status);
    try t.expectEqual(@as(usize, 0), full.products.items.len);
    try t.expect(full.execution.descent_visits > 1000);
    try t.expect(full.execution.work >= full.execution.descent_visits);

    // Tight limits.work stops during candidate descent with partial / work_limit.
    const capped = try MultiItemTest.comparePair(a, left, right, .{ .limits = .{ .work = 300 } });
    defer capped.destroy();
    try t.expectEqual(MultiItemTest.result_mod.Status.partial, capped.status);
    const rep = capped.coverage[@backingInt(types.Category.representation)];
    try t.expectEqual(types.CoverageState.partial, rep.state);
    try t.expectEqualStrings("work_limit", rep.reason);

    // Deterministic cancel_at_work cancels mid-descent.
    try t.expectError(error.Cancelled, MultiItemTest.comparePair(a, left, right, .{ .cancel_at_work = 300 }));
}

test "compare (#143 review): failed topology source-order witness rolls back tentative labels" {
    const t = std.testing;
    const a = t.allocator;

    // Two shared vertices #v1/#v2 appear in Face 1's unordered Bounds SET
    // (reordered within tolerance in `to`) AND in Face 2's EdgeLoop (same
    // order, within tolerance). Without rollback, Phase 1 on Face 1 leaks
    // wrong tentative labels for (#v1, #v2') and causes Face 2 to falsely
    // return `.changed` instead of `.unresolved(.topology_unresolved)`.
    const buildShell = struct {
        fn make(alloc: std.mem.Allocator, x1: []const u8, x2: []const u8, face1_bounds: []const u8) ![]u8 {
            return std.fmt.allocPrint(alloc,
                \\ISO-10303-21;
                \\HEADER;
                \\FILE_DESCRIPTION((''),'2;1');
                \\FILE_NAME('','2026-01-01T00:00:00',(''),(''),'','','');
                \\FILE_SCHEMA(('IFC4'));
                \\ENDSEC;
                \\DATA;
                \\#1=IFCPROJECT('0000000000000000000001',$,'P',$,$,$,$,(#2),#3);
                \\#2=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-5,#4,$);
                \\#3=IFCUNITASSIGNMENT((#5));
                \\#4=IFCAXIS2PLACEMENT3D(#6,$,$);
                \\#5=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);
                \\#6=IFCCARTESIANPOINT((0.,0.,0.));
                \\#7=IFCLOCALPLACEMENT($,#4);
                \\#20=IFCCARTESIANPOINT(({s},0.,0.));
                \\#21=IFCCARTESIANPOINT(({s},0.,0.));
                \\#22=IFCVERTEXPOINT(#20);
                \\#23=IFCVERTEXPOINT(#21);
                \\#24=IFCVERTEXLOOP(#22);
                \\#25=IFCVERTEXLOOP(#23);
                \\#26=IFCFACEBOUND(#24,.T.);
                \\#27=IFCFACEBOUND(#25,.T.);
                \\#28=IFCFACE(({s}));
                \\#29=IFCEDGE(#22,#23);
                \\#30=IFCORIENTEDEDGE(*,*,#29,.T.);
                \\#31=IFCEDGELOOP((#30));
                \\#32=IFCFACEBOUND(#31,.T.);
                \\#33=IFCFACE((#32));
                \\#34=IFCCLOSEDSHELL((#28,#33));
                \\#35=IFCSHAPEREPRESENTATION(#2,'Body','Brep',(#34));
                \\#36=IFCPRODUCTDEFINITIONSHAPE($,$,(#35));
                \\#37=IFCDUCTFITTING('0000000000000000000002',$,'Shell',$,$,#7,#36,$,$);
                \\ENDSEC;
                \\END-ISO-10303-21;
                \\
            , .{ x1, x2, face1_bounds });
        }
    }.make;

    // Reordered within tolerance: must stay unresolved (topology_unresolved), NOT false changed.
    {
        const left = try buildShell(a, "0.000000", "1.000000", "#26,#27");
        defer a.free(left);
        const right = try buildShell(a, "0.000001", "1.000001", "#27,#26");
        defer a.free(right);
        const res = try MultiItemTest.comparePair(a, left, right, .{});
        defer res.destroy();
        try t.expectEqual(@as(usize, 1), res.products.items.len);
        const product = res.products.items[0];
        try t.expectEqual(types.ProductStatus.unresolved, product.status);
        try t.expect(product.reasons.contains(.topology_unresolved));
    }

    // Genuine coordinate change beyond tolerance: still proves changed.
    {
        const left = try buildShell(a, "0.000000", "1.000000", "#26,#27");
        defer a.free(left);
        const right = try buildShell(a, "5.000000", "6.000000", "#27,#26");
        defer a.free(right);
        const res = try MultiItemTest.comparePair(a, left, right, .{});
        defer res.destroy();
        try t.expectEqual(MultiItemTest.result_mod.Status.complete, res.status);
        try t.expectEqual(@as(usize, 1), res.products.items.len);
        const product = res.products.items[0];
        try t.expectEqual(types.ProductStatus.changed, product.status);
        try t.expectEqual(@as(u32, 1), product.counts[@backingInt(types.Category.representation)]);
    }
}

test "compare (#143 round-2 review): exact topology cancellation under tolerance and depth-limit propagation" {
    const t = std.testing;
    const a = t.allocator;

    const SurfaceOpts = struct {
        x2: []const u8 = "1.000006",
        x3: []const u8 = "1.000007",
        x4: []const u8 = "1.000009",
        z915: []const u8 = "3.000000",
        faces: []const u8 = "#44,#49,#54,#59",
        items: []const u8 = "#901,#910",
        redirect_v31: bool = false,
    };

    const buildSurface = struct {
        fn make(alloc: std.mem.Allocator, o: SurfaceOpts) ![]u8 {
            const v_f2: []const u8 = if (o.redirect_v31) "#35" else "#31";
            const extra_v: []const u8 = if (o.redirect_v31) "#35=IFCVERTEXPOINT(#21);\n" else "";
            return std.fmt.allocPrint(alloc,
                \\ISO-10303-21;
                \\HEADER;
                \\FILE_DESCRIPTION((''),'2;1');
                \\FILE_NAME('','2026-01-01T00:00:00',(''),(''),'','','');
                \\FILE_SCHEMA(('IFC4'));
                \\ENDSEC;
                \\DATA;
                \\#1=IFCPROJECT('0000000000000000000001',$,'P',$,$,$,$,(#2),#3);
                \\#2=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-5,#4,$);
                \\#3=IFCUNITASSIGNMENT((#5));
                \\#4=IFCAXIS2PLACEMENT3D(#6,$,$);
                \\#5=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);
                \\#6=IFCCARTESIANPOINT((0.,0.,0.));
                \\#7=IFCLOCALPLACEMENT($,#4);
                \\#8=IFCDIRECTION((0.,0.,1.));
                \\#9=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,0.5,0.3);
                \\#20=IFCCARTESIANPOINT((1.000000,0.,0.));
                \\#30=IFCVERTEXPOINT(#20);
                \\#21=IFCCARTESIANPOINT((1.000003,0.,0.));
                \\#31=IFCVERTEXPOINT(#21);
                \\#22=IFCCARTESIANPOINT(({s},0.,0.));
                \\#32=IFCVERTEXPOINT(#22);
                \\#23=IFCCARTESIANPOINT(({s},0.,0.));
                \\#33=IFCVERTEXPOINT(#23);
                \\#24=IFCCARTESIANPOINT(({s},0.,0.));
                \\#34=IFCVERTEXPOINT(#24);
                \\{s}#40=IFCEDGE(#30,#31);
                \\#41=IFCORIENTEDEDGE(*,*,#40,.T.);
                \\#42=IFCEDGELOOP((#41,#101,#103));
                \\#43=IFCFACEBOUND(#42,.T.);
                \\#44=IFCFACE((#43));
                \\#45=IFCEDGE({s},#32);
                \\#46=IFCORIENTEDEDGE(*,*,#45,.T.);
                \\#47=IFCEDGELOOP((#46,#105,#107));
                \\#48=IFCFACEBOUND(#47,.T.);
                \\#49=IFCFACE((#48));
                \\#50=IFCEDGE(#32,#33);
                \\#51=IFCORIENTEDEDGE(*,*,#50,.T.);
                \\#52=IFCEDGELOOP((#51,#109,#111));
                \\#53=IFCFACEBOUND(#52,.T.);
                \\#54=IFCFACE((#53));
                \\#55=IFCEDGE(#33,#34);
                \\#56=IFCORIENTEDEDGE(*,*,#55,.T.);
                \\#57=IFCEDGELOOP((#56,#113,#115));
                \\#58=IFCFACEBOUND(#57,.T.);
                \\#59=IFCFACE((#58));
                \\#900=IFCCONNECTEDFACESET(({s}));
                \\#60=IFCCARTESIANPOINT((0.,1.,0.));
                \\#61=IFCVERTEXPOINT(#60);
                \\#100=IFCEDGE(#31,#61);
                \\#101=IFCORIENTEDEDGE(*,*,#100,.T.);
                \\#102=IFCEDGE(#61,#30);
                \\#103=IFCORIENTEDEDGE(*,*,#102,.T.);
                \\#104=IFCEDGE(#32,#61);
                \\#105=IFCORIENTEDEDGE(*,*,#104,.T.);
                \\#106=IFCEDGE(#61,{s});
                \\#107=IFCORIENTEDEDGE(*,*,#106,.T.);
                \\#108=IFCEDGE(#33,#61);
                \\#109=IFCORIENTEDEDGE(*,*,#108,.T.);
                \\#110=IFCEDGE(#61,#32);
                \\#111=IFCORIENTEDEDGE(*,*,#110,.T.);
                \\#112=IFCEDGE(#34,#61);
                \\#113=IFCORIENTEDEDGE(*,*,#112,.T.);
                \\#114=IFCEDGE(#61,#33);
                \\#115=IFCORIENTEDEDGE(*,*,#114,.T.);
                \\#901=IFCFACEBASEDSURFACEMODEL((#900));
                \\#910=IFCFACEBASEDSURFACEMODEL((#911));
                \\#911=IFCCONNECTEDFACESET((#912));
                \\#912=IFCFACE((#913));
                \\#913=IFCFACEOUTERBOUND(#914,.T.);
                \\#914=IFCPOLYLOOP((#915,#916,#917));
                \\#915=IFCCARTESIANPOINT((0.,0.,{s}));
                \\#916=IFCCARTESIANPOINT((1.,0.,3.));
                \\#917=IFCCARTESIANPOINT((0.,1.,3.));
                \\#1000=IFCSHAPEREPRESENTATION(#2,'Body','SurfaceModel',({s}));
                \\#1001=IFCPRODUCTDEFINITIONSHAPE($,$,(#1000));
                \\#1002=IFCDUCTFITTING('0000000000000000000002',$,'P0',$,$,#7,#1001,$,$);
                \\ENDSEC;
                \\END-ISO-10303-21;
                \\
            , .{ o.x2, o.x3, o.x4, extra_v, v_f2, o.faces, v_f2, o.z915, o.items });
        }
    }.make;

    const from_src = try buildSurface(a, .{});
    defer a.free(from_src);

    // 1. Exact topology cancellation under tolerance (from.ifc vs to.ifc):
    //    all coordinate deltas <= 4 um with preserved sharing -> unchanged (within).
    {
        const to_src = try buildSurface(a, .{ .x2 = "1.000008", .x3 = "1.000003", .x4 = "1.000006", .z915 = "3.000001" });
        defer a.free(to_src);
        const res = try MultiItemTest.comparePair(a, from_src, to_src, .{});
        defer res.destroy();
        try t.expectEqual(MultiItemTest.result_mod.Status.complete, res.status);
        try t.expectEqual(@as(usize, 0), res.products.items.len);
    }

    // Reversed face order variant of to.ifc: must stay conservatively unresolved, never false changed.
    {
        const to_rev = try buildSurface(a, .{ .x2 = "1.000008", .x3 = "1.000003", .x4 = "1.000006", .z915 = "3.000001", .faces = "#59,#54,#49,#44" });
        defer a.free(to_rev);
        const res = try MultiItemTest.comparePair(a, from_src, to_rev, .{});
        defer res.destroy();
        try t.expectEqual(@as(usize, 1), res.products.items.len);
        try t.expectEqual(types.ProductStatus.unresolved, res.products.items[0].status);
        try t.expect(res.products.items[0].reasons.contains(.topology_unresolved));
    }

    // 2. Depth exhaustion on redirected shared vertex (from.ifc vs redirected.ifc):
    //    depth=8 must report partial/unresolved (never silently unchanged). At
    //    default tol=1e-5 the 9 um faces are mutually within tolerance, so the
    //    all-exact topology check stays conservatively unresolved; at tol=0 (or
    //    with well-separated 1 m faces at tol=1e-5) it proves changed.
    {
        const redirected = try buildSurface(a, .{ .z915 = "3.000001", .items = "#910,#901", .redirect_v31 = true });
        defer a.free(redirected);

        const at_8 = try MultiItemTest.comparePair(a, from_src, redirected, .{ .limits = .{ .depth = 8 } });
        defer at_8.destroy();
        try t.expectEqual(MultiItemTest.result_mod.Status.partial, at_8.status);
        try t.expectEqual(@as(usize, 1), at_8.products.items.len);
        try t.expectEqual(types.ProductStatus.unresolved, at_8.products.items[0].status);
        try t.expect(at_8.products.items[0].reasons.contains(.over_budget));

        const at_192 = try MultiItemTest.comparePair(a, from_src, redirected, .{ .limits = .{ .depth = 192 } });
        defer at_192.destroy();
        try t.expectEqual(@as(usize, 1), at_192.products.items.len);
        try t.expectEqual(types.ProductStatus.unresolved, at_192.products.items[0].status);
        try t.expect(at_192.products.items[0].reasons.contains(.topology_unresolved));

        const exact = try MultiItemTest.comparePair(a, from_src, redirected, .{ .geometry_tolerance_metres = 0 });
        defer exact.destroy();
        try t.expectEqual(MultiItemTest.result_mod.Status.complete, exact.status);
        try t.expectEqual(@as(usize, 1), exact.products.items.len);
        try t.expectEqual(types.ProductStatus.changed, exact.products.items[0].status);
        try t.expectEqual(@as(u32, 1), exact.products.items[0].counts[@backingInt(types.Category.representation)]);

        // Well-separated faces (beyond 1e-5 of each other) prove changed at tol=1e-5.
        const wide_from = try buildSurface(a, .{ .x2 = "2.000000", .x3 = "3.000000", .x4 = "4.000000" });
        defer a.free(wide_from);
        const wide_redir = try buildSurface(a, .{ .x2 = "2.000000", .x3 = "3.000000", .x4 = "4.000000", .z915 = "3.000001", .items = "#910,#901", .redirect_v31 = true });
        defer a.free(wide_redir);
        const wide_res = try MultiItemTest.comparePair(a, wide_from, wide_redir, .{});
        defer wide_res.destroy();
        try t.expectEqual(MultiItemTest.result_mod.Status.complete, wide_res.status);
        try t.expectEqual(@as(usize, 1), wide_res.products.items.len);
        try t.expectEqual(types.ProductStatus.changed, wide_res.products.items[0].status);
        try t.expectEqual(@as(u32, 1), wide_res.products.items[0].counts[@backingInt(types.Category.representation)]);
    }
}

test "compare (#143 round-2 review): large-set classification (n > 64) is independent of source order" {
    const t = std.testing;
    const a = t.allocator;

    for ([_]usize{ 65, 70 }) |n| {
        const from_buf = try a.alloc([16]u8, n);
        defer a.free(from_buf);
        const to_buf = try a.alloc([16]u8, n);
        defer a.free(to_buf);
        const from_slices = try a.alloc([]const u8, n);
        defer a.free(from_slices);
        const to_slices = try a.alloc([]const u8, n);
        defer a.free(to_slices);

        // Both orderings of the two changed members (#20/#21 vs #21/#20):
        // one within tolerance (1 -> 1.000001) and one genuinely changed (2 -> 299).
        for ([_]bool{ false, true }) |swapped| {
            for (0..n) |idx| {
                from_slices[idx] = try std.fmt.bufPrint(&from_buf[idx], "{d}.000000", .{idx + 1});
                to_slices[idx] = try std.fmt.bufPrint(&to_buf[idx], "{d}.000000", .{idx + 1});
            }
            if (!swapped) {
                to_slices[0] = "1.000001";
                to_slices[1] = "299.000000";
            } else {
                from_slices[0] = "2.000000";
                from_slices[1] = "1.000000";
                to_slices[0] = "299.000000";
                to_slices[1] = "1.000001";
            }
            const left = try MultiItemTest.buildBoxes(a, from_slices, null);
            defer a.free(left);
            const right = try MultiItemTest.buildBoxes(a, to_slices, null);
            defer a.free(right);
            const res = try MultiItemTest.comparePair(a, left, right, .{});
            defer res.destroy();
            try t.expectEqual(MultiItemTest.result_mod.Status.complete, res.status);
            try t.expectEqual(@as(usize, 1), res.products.items.len);
            try t.expectEqual(types.ProductStatus.changed, res.products.items[0].status);
            try t.expectEqual(@as(u32, 1), res.products.items[0].counts[@backingInt(types.Category.representation)]);
        }

        // Also test n > 64 with zero cancelled items: first two swapped within
        // tolerance and index 2 changed to 299 -> still proved changed.
        for (0..n) |idx| {
            from_slices[idx] = try std.fmt.bufPrint(&from_buf[idx], "{d}.000000", .{idx + 1});
            to_slices[idx] = try std.fmt.bufPrint(&to_buf[idx], "{d}.000001", .{idx + 1});
        }
        to_slices[0] = "2.000001";
        to_slices[1] = "1.000001";
        to_slices[2] = "299.000000";
        const left = try MultiItemTest.buildBoxes(a, from_slices, null);
        defer a.free(left);
        const right = try MultiItemTest.buildBoxes(a, to_slices, null);
        defer a.free(right);
        const res = try MultiItemTest.comparePair(a, left, right, .{});
        defer res.destroy();
        try t.expectEqual(MultiItemTest.result_mod.Status.complete, res.status);
        try t.expectEqual(@as(usize, 1), res.products.items.len);
        try t.expectEqual(types.ProductStatus.changed, res.products.items[0].status);
        try t.expectEqual(@as(u32, 1), res.products.items[0].counts[@backingInt(types.Category.representation)]);
    }
}

test "compare (#143 round-3 review): all-exact topology permutations, depth propagation, and large shared-topology order independence" {
    const t = std.testing;
    const a = t.allocator;

    const buildRing = struct {
        fn make(alloc: std.mem.Allocator, offset: usize, face_order: [4][]const u8) ![]u8 {
            const pts = [4][2][]const u8{
                .{ "1.000000", "0.000000" },
                .{ "1.000008", "0.000000" },
                .{ "1.000008", "0.000008" },
                .{ "1.000000", "0.000008" },
            };
            const p0 = pts[(0 + offset) % 4];
            const p1 = pts[(1 + offset) % 4];
            const p2 = pts[(2 + offset) % 4];
            const p3 = pts[(3 + offset) % 4];
            const p4 = pts[(4 + offset) % 4];
            return std.fmt.allocPrint(alloc,
                \\ISO-10303-21;
                \\HEADER;
                \\FILE_DESCRIPTION((''),'2;1');
                \\FILE_NAME('','2026-01-01T00:00:00',(''),(''),'','','');
                \\FILE_SCHEMA(('IFC4'));
                \\ENDSEC;
                \\DATA;
                \\#1=IFCPROJECT('0000000000000000000001',$,'P',$,$,$,$,(#2),#3);
                \\#2=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-5,#4,$);
                \\#3=IFCUNITASSIGNMENT((#5));
                \\#4=IFCAXIS2PLACEMENT3D(#6,$,$);
                \\#5=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);
                \\#6=IFCCARTESIANPOINT((0.,0.,0.));
                \\#7=IFCLOCALPLACEMENT($,#4);
                \\#20=IFCCARTESIANPOINT(({s},0.,{s}));
                \\#30=IFCVERTEXPOINT(#20);
                \\#21=IFCCARTESIANPOINT(({s},0.,{s}));
                \\#31=IFCVERTEXPOINT(#21);
                \\#22=IFCCARTESIANPOINT(({s},0.,{s}));
                \\#32=IFCVERTEXPOINT(#22);
                \\#23=IFCCARTESIANPOINT(({s},0.,{s}));
                \\#33=IFCVERTEXPOINT(#23);
                \\#24=IFCCARTESIANPOINT(({s},0.,{s}));
                \\#34=IFCVERTEXPOINT(#24);
                \\#40=IFCEDGE(#30,#31);
                \\#41=IFCORIENTEDEDGE(*,*,#40,.T.);
                \\#42=IFCEDGELOOP((#41,#101,#103));
                \\#43=IFCFACEBOUND(#42,.T.);
                \\#44=IFCFACE((#43));
                \\#45=IFCEDGE(#31,#32);
                \\#46=IFCORIENTEDEDGE(*,*,#45,.T.);
                \\#47=IFCEDGELOOP((#46,#105,#107));
                \\#48=IFCFACEBOUND(#47,.T.);
                \\#49=IFCFACE((#48));
                \\#50=IFCEDGE(#32,#33);
                \\#51=IFCORIENTEDEDGE(*,*,#50,.T.);
                \\#52=IFCEDGELOOP((#51,#109,#111));
                \\#53=IFCFACEBOUND(#52,.T.);
                \\#54=IFCFACE((#53));
                \\#55=IFCEDGE(#33,#34);
                \\#56=IFCORIENTEDEDGE(*,*,#55,.T.);
                \\#57=IFCEDGELOOP((#56,#113,#115));
                \\#58=IFCFACEBOUND(#57,.T.);
                \\#59=IFCFACE((#58));
                \\#900=IFCCONNECTEDFACESET(({s},{s},{s},{s}));
                \\#60=IFCCARTESIANPOINT((0.,1.,0.));
                \\#61=IFCVERTEXPOINT(#60);
                \\#100=IFCEDGE(#31,#61);
                \\#101=IFCORIENTEDEDGE(*,*,#100,.T.);
                \\#102=IFCEDGE(#61,#30);
                \\#103=IFCORIENTEDEDGE(*,*,#102,.T.);
                \\#104=IFCEDGE(#32,#61);
                \\#105=IFCORIENTEDEDGE(*,*,#104,.T.);
                \\#106=IFCEDGE(#61,#31);
                \\#107=IFCORIENTEDEDGE(*,*,#106,.T.);
                \\#108=IFCEDGE(#33,#61);
                \\#109=IFCORIENTEDEDGE(*,*,#108,.T.);
                \\#110=IFCEDGE(#61,#32);
                \\#111=IFCORIENTEDEDGE(*,*,#110,.T.);
                \\#112=IFCEDGE(#34,#61);
                \\#113=IFCORIENTEDEDGE(*,*,#112,.T.);
                \\#114=IFCEDGE(#61,#33);
                \\#115=IFCORIENTEDEDGE(*,*,#114,.T.);
                \\#901=IFCFACEBASEDSURFACEMODEL((#900));
                \\#910=IFCFACEBASEDSURFACEMODEL((#911));
                \\#911=IFCCONNECTEDFACESET((#912));
                \\#912=IFCFACE((#913));
                \\#913=IFCFACEOUTERBOUND(#914,.T.);
                \\#914=IFCPOLYLOOP((#915,#916,#917));
                \\#915=IFCCARTESIANPOINT((0.,0.,3.000000));
                \\#916=IFCCARTESIANPOINT((1.,0.,3.));
                \\#917=IFCCARTESIANPOINT((0.,1.,3.));
                \\#1000=IFCSHAPEREPRESENTATION(#2,'Body','SurfaceModel',(#901,#910));
                \\#1001=IFCPRODUCTDEFINITIONSHAPE($,$,(#1000));
                \\#1002=IFCDUCTFITTING('0000000000000000000002',$,'P0',$,$,#7,#1001,$,$);
                \\ENDSEC;
                \\END-ISO-10303-21;
                \\
            , .{
                p0[0],         p0[1],         p1[0],         p1[1],
                p2[0],         p2[1],         p3[0],         p3[1],
                p4[0],         p4[1],         face_order[0], face_order[1],
                face_order[2], face_order[3],
            });
        }
    }.make;

    const base_faces = [4][]const u8{ "#44", "#49", "#54", "#59" };
    const ring_l = try buildRing(a, 0, base_faces);
    defer a.free(ring_l);
    const ring_r = try buildRing(a, 1, base_faces);
    defer a.free(ring_r);

    // 1. Depth propagation on ringL vs ringR: depths 9 and 10 must report
    //    partial/depth_limit (never false changed); depths 11 and 192 report unchanged.
    for ([_]u32{ 9, 10 }) |depth| {
        const res = try MultiItemTest.comparePair(a, ring_l, ring_r, .{ .limits = .{ .depth = depth } });
        defer res.destroy();
        try t.expectEqual(MultiItemTest.result_mod.Status.partial, res.status);
        try t.expectEqual(@as(usize, 1), res.products.items.len);
        try t.expectEqual(types.ProductStatus.unresolved, res.products.items[0].status);
        try t.expectEqualStrings("depth_limit", res.coverage[@backingInt(types.Category.representation)].reason);
    }
    for ([_]u32{ 11, 192 }) |depth| {
        const res = try MultiItemTest.comparePair(a, ring_l, ring_r, .{ .limits = .{ .depth = depth } });
        defer res.destroy();
        try t.expectEqual(MultiItemTest.result_mod.Status.complete, res.status);
        try t.expectEqual(@as(usize, 0), res.products.items.len);
    }

    // 2. All 24 face permutations of ringR vs ringL: identity is unchanged,
    //    all other 23 permutations stay conservatively unresolved (never false changed).
    var perm_count: usize = 0;
    for (0..4) |p0| for (0..4) |p1| {
        if (p1 == p0) continue;
        for (0..4) |p2| {
            if (p2 == p0 or p2 == p1) continue;
            for (0..4) |p3| {
                if (p3 == p0 or p3 == p1 or p3 == p2) continue;
                perm_count += 1;
                const perm_src = try buildRing(a, 1, .{ base_faces[p0], base_faces[p1], base_faces[p2], base_faces[p3] });
                defer a.free(perm_src);
                const res = try MultiItemTest.comparePair(a, ring_l, perm_src, .{});
                defer res.destroy();
                if (p0 == 0 and p1 == 1 and p2 == 2 and p3 == 3) {
                    try t.expectEqual(MultiItemTest.result_mod.Status.complete, res.status);
                    try t.expectEqual(@as(usize, 0), res.products.items.len);
                } else {
                    try t.expectEqual(@as(usize, 1), res.products.items.len);
                    try t.expectEqual(types.ProductStatus.unresolved, res.products.items[0].status);
                    try t.expect(res.products.items[0].reasons.contains(.topology_unresolved));
                }
            }
        }
    };
    try t.expectEqual(@as(usize, 24), perm_count);

    // 3. Large shared-topology fan (65 and 70 faces) with unmatched last face:
    //    both unswapped and first-two-swapped orderings prove changed.
    const buildFan = struct {
        fn make(alloc: std.mem.Allocator, n: usize, edited: bool, swap_first_two: bool) ![]u8 {
            var out: std.Io.Writer.Allocating = .init(alloc);
            errdefer out.deinit();
            const w = &out.writer;
            try w.writeAll(
                \\ISO-10303-21;
                \\HEADER;
                \\FILE_DESCRIPTION((''),'2;1');
                \\FILE_NAME('','2026-01-01T00:00:00',(''),(''),'','','');
                \\FILE_SCHEMA(('IFC4'));
                \\ENDSEC;
                \\DATA;
                \\#1=IFCPROJECT('0000000000000000000001',$,'P',$,$,$,$,(#2),#3);
                \\#2=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-5,#4,$);
                \\#3=IFCUNITASSIGNMENT((#5));
                \\#4=IFCAXIS2PLACEMENT3D(#6,$,$);
                \\#5=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);
                \\#6=IFCCARTESIANPOINT((0.,0.,0.));
                \\#7=IFCLOCALPLACEMENT($,#4);
                \\#60=IFCCARTESIANPOINT((0.,1.,0.));
                \\#61=IFCVERTEXPOINT(#60);
                \\
            );
            const frac: []const u8 = if (edited) "000001" else "000000";
            for (0..n + 1) |i| {
                const x: usize = if (edited and i == n) 299 else i + 1;
                try w.print("#{d}=IFCCARTESIANPOINT(({d}.{s},0.,0.));\n#{d}=IFCVERTEXPOINT(#{d});\n", .{ 100 + i, x, frac, 200 + i, 100 + i });
            }
            for (0..n) |i| {
                const j: usize = 10000 + 10 * i;
                const vs = [4]usize{ 200 + i, 201 + i, 61, 200 + i };
                for (0..3) |k| {
                    const b = j + 2 * k;
                    try w.print("#{d}=IFCEDGE(#{d},#{d});\n#{d}=IFCORIENTEDEDGE(*,*,#{d},.T.);\n", .{ b, vs[k], vs[k + 1], b + 1, b });
                }
                try w.print("#{d}=IFCEDGELOOP((#{d},#{d},#{d}));\n#{d}=IFCFACEBOUND(#{d},.T.);\n#{d}=IFCFACE((#{d}));\n", .{ j + 6, j + 1, j + 3, j + 5, j + 7, j + 6, j + 8, j + 7 });
            }
            try w.writeAll("#900=IFCCONNECTEDFACESET((");
            for (0..n) |idx| {
                const i = if (swap_first_two and idx == 0) 1 else if (swap_first_two and idx == 1) 0 else idx;
                if (idx != 0) try w.writeByte(',');
                try w.print("#{d}", .{10000 + 10 * i + 8});
            }
            try w.print(
                \\));
                \\#901=IFCFACEBASEDSURFACEMODEL((#900));
                \\#910=IFCFACEBASEDSURFACEMODEL((#911));
                \\#911=IFCCONNECTEDFACESET((#912));
                \\#912=IFCFACE((#913));
                \\#913=IFCFACEOUTERBOUND(#914,.T.);
                \\#914=IFCPOLYLOOP((#915,#916,#917));
                \\#915=IFCCARTESIANPOINT((0.,0.,3.{s}));
                \\#916=IFCCARTESIANPOINT((1.,0.,3.));
                \\#917=IFCCARTESIANPOINT((0.,1.,3.));
                \\#1000=IFCSHAPEREPRESENTATION(#2,'Body','SurfaceModel',(#901,#910));
                \\#1001=IFCPRODUCTDEFINITIONSHAPE($,$,(#1000));
                \\#1002=IFCDUCTFITTING('0000000000000000000002',$,'P0',$,$,#7,#1001,$,$);
                \\ENDSEC;
                \\END-ISO-10303-21;
                \\
            , .{frac});
            return out.toOwnedSlice();
        }
    }.make;

    for ([_]usize{ 65, 70 }) |n| {
        const fan0 = try buildFan(a, n, false, false);
        defer a.free(fan0);
        for ([_]bool{ false, true }) |swapped| {
            const fan_edit = try buildFan(a, n, true, swapped);
            defer a.free(fan_edit);
            const res = try MultiItemTest.comparePair(a, fan0, fan_edit, .{});
            defer res.destroy();
            try t.expectEqual(MultiItemTest.result_mod.Status.complete, res.status);
            try t.expectEqual(@as(usize, 1), res.products.items.len);
            try t.expectEqual(types.ProductStatus.changed, res.products.items[0].status);
            try t.expectEqual(@as(u32, 1), res.products.items[0].counts[@backingInt(types.Category.representation)]);
        }
    }
}
