//! The records of one file that cannot be read, such as a point with the
//! coordinate `nan`, and which products need them.
//!
//! Entity cursors and accessors report an unreadable value as missing. A walk
//! would then place a wall at the origin or leave out a face without a word.
//! So the walk asks here first and leaves out the whole product:
//!
//! 1. While a compact projection loads, it checks every record and calls `note`
//!    for each unreadable one. A file without any has no `Damage` at all.
//! 2. `settle` then adds what a product needs without a reference to it: units,
//!    the project, and relationships that cut or aggregate products.
//! 3. Before a walk reads a product, `neededBy` follows the references from its
//!    placement and its representation. It returns the unreadable record that it
//!    meets, which goes into the report.
//!
//! Strict calls do not get this far: `IfcFile.usable` fails with the first record.
const std = @import("std");
const EntityInstance = @import("entity_instance.zig").EntityInstance;
const ifc_file = @import("ifc_file.zig");
const IfcFile = ifc_file.IfcFile;
const Error = ifc_file.ParseError;

pub const Damage = struct {
    allocator: std.mem.Allocator,
    /// Finds the type and the source text of a record by its ID, in the file or
    /// in the edited revision that is projected.
    context: *const anyopaque,
    lookup: *const fn (*const anyopaque, u64) ?Record,
    /// The first unreadable record, for calls that accept none.
    id: u64,
    reason: Error,
    /// What is known so far: record ID to the unreadable record that it needs,
    /// or to 0 when it needs none. An unreadable record maps to itself. Faces and
    /// loops that need none are not kept: they are most of a file, rarely shared.
    known: std.AutoHashMapUnmanaged(u64, u64) = .empty,
    /// An unreadable record that every product needs, such as the length unit.
    everything: u64 = 0,
    mutex: std.atomic.Mutex = .unlocked,

    pub const Record = struct { type_name: []const u8, text: []const u8 };

    /// Adds an unreadable record to `damage`, which it creates for the first.
    pub fn note(damage: *?*Damage, allocator: std.mem.Allocator, context: *const anyopaque, lookup: *const fn (*const anyopaque, u64) ?Record, id: u64, reason: Error) !void {
        if (reason == error.OutOfMemory) return error.OutOfMemory;
        if (damage.* == null) {
            damage.* = try allocator.create(Damage);
            damage.*.?.* = .{ .allocator = allocator, .context = context, .lookup = lookup, .id = id, .reason = reason };
        }
        try damage.*.?.known.put(allocator, id, id);
    }

    pub fn destroy(self: *Damage) void {
        self.known.deinit(self.allocator);
        self.allocator.destroy(self);
    }

    /// Finds what products need without a reference to it. Call it when a
    /// projection is loaded, before its first `neededBy`. The windows of a stream
    /// share one `Damage`, so this may run again after searches.
    pub fn settle(self: *Damage, file: *const IfcFile) !void {
        // Products whose openings are unknown, with the relationship at fault.
        var uncertain: std.AutoHashMapUnmanaged(u64, u64) = .empty;
        defer uncertain.deinit(self.allocator);
        var entries = self.known.iterator();
        while (entries.next()) |entry| {
            const id = entry.key_ptr.*;
            if (id != entry.value_ptr.*) continue;
            const record = self.lookup(self.context, id) orelse continue;
            if (isAny(record, &.{ "IFCPROJECT", "IFCUNITASSIGNMENT", "IFCGEOMETRICREPRESENTATIONCONTEXT" })) self.everything = id;
            const cuts = isAny(record, &.{"IFCRELVOIDSELEMENT"});
            if (!cuts and !isAny(record, &.{"IFCRELAGGREGATES"})) continue;
            var affected = std.mem.splitScalar(u8, if (cuts) lastTwo(record.text) else lastList(record.text), ',');
            while (affected.next()) |argument| {
                // Without a plain reference it may be any product.
                const product = plainReference(argument) orelse {
                    self.everything = id;
                    break;
                };
                try uncertain.put(self.allocator, product, id);
            }
        }
        // A part inherits the openings of every whole above it.
        var grew = uncertain.count() != 0;
        while (grew) {
            grew = false;
            var aggregates = file.byType("IFCRELAGGREGATES");
            while (aggregates.next()) |aggregate| {
                const id = uncertain.get(aggregate.refIdAt(4) orelse continue) orelse continue;
                for (aggregate.listAt(5) orelse continue) |part| {
                    const entry = try uncertain.getOrPut(self.allocator, part.value.asRef() orelse continue);
                    if (entry.found_existing) continue;
                    entry.value_ptr.* = id;
                    grew = true;
                }
            }
        }
        var products = uncertain.iterator();
        while (products.next()) |product| {
            const entry = try self.known.getOrPut(self.allocator, product.key_ptr.*);
            if (!entry.found_existing or entry.value_ptr.* == 0) entry.value_ptr.* = product.value_ptr.*;
        }
        var assignments = file.byType("IFCUNITASSIGNMENT");
        while (assignments.next()) |assignment| {
            var refs: References = .{ .text = assignment.source };
            while (refs.next()) |unit| {
                const record = self.lookup(self.context, unit) orelse continue;
                // A damaged measure of mass moves nothing. A damaged unit may be of any kind.
                if (!self.known.contains(unit) and std.mem.indexOf(u8, record.text, "LENGTHUNIT") == null and std.mem.indexOf(u8, record.text, "PLANEANGLEUNIT") == null) continue;
                const found = try self.search(unit);
                if (found != 0) self.everything = found;
            }
        }
    }

    /// The unreadable record that the shape or the place of `product` needs, or
    /// 0. Safe to call from several threads.
    pub fn neededBy(self: *Damage, product: EntityInstance) error{OutOfMemory}!u64 {
        while (!self.mutex.tryLock()) if (!@import("builtin").single_threaded) std.Thread.yield() catch {};
        defer self.mutex.unlock();
        const own = self.known.get(product.id) orelse 0;
        // Without a shape there is nothing to leave out.
        if (own != product.id and product.refIdAt(6) == null) return 0;
        if (self.everything != 0) return self.everything;
        if (own != 0) return own;
        for ([_]usize{ 5, 6 }) |index| {
            const found = try self.search(product.refIdAt(index) orelse continue);
            if (found != 0) return found;
        }
        return 0;
    }

    /// The unreadable record that `root` is or leads to, or 0. Breadth first; each
    /// step keeps where it came from, so a hit is remembered for the whole path.
    fn search(self: *Damage, root: u64) error{OutOfMemory}!u64 {
        const Step = struct { from: u32, topology: bool = false };
        var trail: std.AutoArrayHashMapUnmanaged(u64, Step) = .empty;
        defer trail.deinit(self.allocator);
        try trail.put(self.allocator, root, .{ .from = 0 });
        var at: usize = 0;
        while (at < trail.count()) : (at += 1) {
            const id = trail.keys()[at];
            if (self.known.get(id)) |found| {
                if (found == 0) continue;
                while (at != 0) {
                    at = trail.values()[at].from;
                    try self.known.put(self.allocator, trail.keys()[at], found);
                }
                return found;
            }
            const record = self.lookup(self.context, id) orelse continue;
            // Geometry takes a precision from a context, but no place or turn.
            if (isAny(record, &.{"IFCGEOMETRICREPRESENTATIONCONTEXT"})) continue;
            trail.values()[at].topology = ifc_file.isSourceBackedTopologyName(record.type_name);
            var refs: References = .{ .text = record.text };
            while (refs.next()) |ref| {
                const entry = try trail.getOrPut(self.allocator, ref);
                if (!entry.found_existing) entry.value_ptr.* = .{ .from = @intCast(at) };
            }
        }
        for (trail.keys(), trail.values()) |id, step| if (!step.topology) try self.known.put(self.allocator, id, 0);
        return 0;
    }
};

fn isAny(record: Damage.Record, names: []const []const u8) bool {
    for (names) |name| if (std.ascii.eqlIgnoreCase(record.type_name, name)) return true;
    return false;
}

/// The last two arguments of a record: what an IfcRelVoidsElement cuts, and the opening.
fn lastTwo(text: []const u8) []const u8 {
    const last = std.mem.lastIndexOfScalar(u8, text, ',') orelse return "";
    const start = std.mem.lastIndexOfScalar(u8, text[0..last], ',') orelse return "";
    return std.mem.cutSuffix(u8, std.mem.trimEnd(u8, text[start + 1 ..], " \t\r\n;"), ")") orelse "";
}

/// The last list of a record: the parts in an IfcRelAggregates.
fn lastList(text: []const u8) []const u8 {
    const start = std.mem.lastIndexOfScalar(u8, text, '(') orelse return "";
    const end = std.mem.indexOfScalarPos(u8, text, start, ')') orelse return "";
    return text[start + 1 .. end];
}

fn plainReference(argument: []const u8) ?u64 {
    const text = std.mem.trim(u8, argument, " \t\r\n");
    if (text.len < 2 or text[0] != '#' or std.mem.indexOfNone(u8, text[1..], "0123456789") != null) return null;
    return std.fmt.parseInt(u64, text[1..], 10) catch null;
}

/// Every `#id` in a record outside its strings and comments.
const References = struct {
    text: []const u8,
    pos: usize = 0,

    fn next(self: *References) ?u64 {
        while (std.mem.indexOfAnyPos(u8, self.text, self.pos, "#'/")) |start| {
            self.pos = start + 1;
            if (self.text[start] == '/') {
                if (std.mem.startsWith(u8, self.text[self.pos..], "*"))
                    self.pos = (std.mem.indexOfPos(u8, self.text, self.pos + 1, "*/") orelse return null) + 2;
                continue;
            }
            if (self.text[start] == '\'') {
                self.pos = (std.mem.indexOfScalarPos(u8, self.text, self.pos, '\'') orelse return null) + 1;
                continue;
            }
            while (self.pos < self.text.len and std.ascii.isDigit(self.text[self.pos])) self.pos += 1;
            return std.fmt.parseInt(u64, self.text[start + 1 .. self.pos], 10) catch continue;
        }
        return null;
    }
};
