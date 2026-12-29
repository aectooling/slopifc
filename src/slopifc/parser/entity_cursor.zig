//! Source-backed entity cursor over a compact [`RecordStore`].
//!
//! Scans one STEP record without allocating an `Argument` tree. Geometry
//! preparation uses this for topology decode and for projecting a temporary
//! `IfcFile` without a second full-file parse.

const std = @import("std");
const lazy_value = @import("lazy_value.zig");
const record_store = @import("record_store.zig");
const step_tokenizer = @import("step_tokenizer.zig");

pub const RecordStore = record_store.RecordStore;
pub const Value = lazy_value.Value;
pub const RefIterator = lazy_value.RefIterator;

pub const CartesianPointValue = struct {
    coordinates: [3]f64,
    dimension: u8,
};

pub const FaceOuterBoundValue = struct {
    loop_ref: u64,
    /// Verbatim `.T.` / `.F.` token, dots included, matching `ArgumentValue.enum_`.
    orientation: []const u8,
};

/// Streams the flat reference aggregate used by IFCPOLYLOOP and IFCFACE.
///
/// Their single attribute is a flat list of `#id`, so this scans for `#` and
/// accumulates digits in place: no attribute split, no value classification,
/// and none of the quote/nesting bookkeeping a general element scan needs.
/// Anything that is not a reference is skipped, as in the generic path.
pub const DenseRefIterator = struct {
    text: []const u8,
    pos: usize,
    /// True when the decoder skipped, truncated or defaulted malformed input.
    discarded: bool = false,

    pub fn next(self: *DenseRefIterator) ?u64 {
        const text = self.text;
        var pos = self.pos;
        while (pos < text.len) {
            skipWhitespace(text, &pos);
            if (pos >= text.len) break;
            const byte = text[pos];
            if (byte == ')') break;
            if (byte != '#') {
                if (byte != ',' and !std.ascii.isWhitespace(byte)) self.discarded = true;
                pos += 1;
                continue;
            }
            pos += 1;
            const digits_start = pos;
            var id: u64 = 0;
            while (pos < text.len and text[pos] >= '0' and text[pos] <= '9') : (pos += 1) {
                id = std.math.mul(u64, id, 10) catch {
                    self.discarded = true;
                    return null;
                };
                id = std.math.add(u64, id, text[pos] - '0') catch {
                    self.discarded = true;
                    return null;
                };
            }
            if (pos == digits_start) {
                self.discarded = true;
                continue;
            }
            self.pos = pos;
            return id;
        }
        self.pos = text.len;
        return null;
    }
};

/// Streams the nested real triples in IFCCARTESIANPOINTLIST3D's CoordList.
pub const DensePoint3Iterator = struct {
    text: []const u8,
    pos: usize,
    /// True when the decoder skipped, truncated or defaulted malformed input.
    discarded: bool = false,
    done: bool = false,

    fn initAt(text: []const u8, start: usize) ?DensePoint3Iterator {
        var pos = start;
        skipWhitespace(text, &pos);
        if (!consume(text, &pos, '(')) return null;
        return .{ .text = text, .pos = pos };
    }

    pub fn next(self: *DensePoint3Iterator) ?[3]f64 {
        if (!self.done and self.pos < self.text.len and self.text[self.pos] == '(') {
            var p = self.pos + 1;
            if (parseFastF64Until(self.text, &p, ',')) |x| {
                if (parseFastF64Until(self.text, &p, ',')) |y| {
                    if (parseFastF64Until(self.text, &p, ')')) |z| {
                        if (p < self.text.len) {
                            const next_b = self.text[p];
                            if (next_b == ',') {
                                self.pos = p + 1;
                                return .{ x, y, z };
                            } else if (next_b == ')') {
                                self.pos = p;
                                return .{ x, y, z };
                            }
                        }
                    }
                }
            }
        }
        while (!self.done) {
            skipWhitespace(self.text, &self.pos);
            if (self.pos >= self.text.len or self.text[self.pos] == ')') {
                self.done = true;
                return null;
            }
            if (!consume(self.text, &self.pos, '(')) {
                self.discarded = true;
                self.done = true;
                return null;
            }

            var point: [3]f64 = .{ 0, 0, 0 };
            var count: usize = 0;
            var valid = true;
            while (true) {
                skipWhitespace(self.text, &self.pos);
                if (self.pos >= self.text.len) {
                    self.discarded = true;
                    self.done = true;
                    return null;
                }
                if (self.text[self.pos] == ')') {
                    self.pos += 1;
                    break;
                }

                const start = self.pos;
                self.pos = scalarEnd(self.text, self.pos);
                if (self.pos >= self.text.len) {
                    self.discarded = true;
                    self.done = true;
                    return null;
                }
                if (count < 3) {
                    point[count] = scalarReal(self.text[start..self.pos]) orelse blk: {
                        self.discarded = true;
                        valid = false;
                        break :blk 0;
                    };
                }
                count += 1;
                if (self.text[self.pos] == ')') {
                    self.pos += 1;
                    break;
                }
                self.pos += 1;
            }

            if (!finishAggregateItem(self.text, &self.pos)) {
                self.discarded = true;
                self.done = true;
            }
            if (count != 3) self.discarded = true;
            if (valid and count != 0) return point;
        }
        return null;
    }
};

/// Streams the first three indices from each CoordIndex tuple.
pub const DenseIndexTripletIterator = struct {
    text: []const u8,
    pos: usize,
    /// True when the decoder skipped, truncated or defaulted malformed input.
    discarded: bool = false,
    /// Triples read so far, including malformed ones that were skipped.
    seen: usize = 0,
    done: bool = false,

    fn initAt(text: []const u8, start: usize) ?DenseIndexTripletIterator {
        var pos = start;
        skipWhitespace(text, &pos);
        if (!consume(text, &pos, '(')) return null;
        return .{ .text = text, .pos = pos };
    }

    pub fn next(self: *DenseIndexTripletIterator) ?[3]u32 {
        if (!self.done and self.pos < self.text.len and self.text[self.pos] == '(') {
            var p = self.pos + 1;
            if (parseFastU32Until(self.text, &p, ',')) |a| {
                if (parseFastU32Until(self.text, &p, ',')) |b| {
                    if (parseFastU32Until(self.text, &p, ')')) |c| {
                        if (p < self.text.len) {
                            const next_b = self.text[p];
                            if (next_b == ',') {
                                self.seen += 1;
                                self.pos = p + 1;
                                return .{ a, b, c };
                            } else if (next_b == ')') {
                                self.seen += 1;
                                self.pos = p;
                                return .{ a, b, c };
                            }
                        }
                    }
                }
            }
        }
        while (!self.done) {
            skipWhitespace(self.text, &self.pos);
            if (self.pos >= self.text.len or self.text[self.pos] == ')') {
                self.done = true;
                return null;
            }
            if (!consume(self.text, &self.pos, '(')) {
                self.discarded = true;
                self.done = true;
                return null;
            }

            self.seen += 1;
            var indices: [3]u32 = undefined;
            var count: usize = 0;
            var valid = true;
            while (true) {
                skipWhitespace(self.text, &self.pos);
                if (self.pos >= self.text.len) {
                    self.discarded = true;
                    self.done = true;
                    return null;
                }
                if (self.text[self.pos] == ')') {
                    self.pos += 1;
                    break;
                }

                const start = self.pos;
                self.pos = scalarEnd(self.text, self.pos);
                if (self.pos >= self.text.len) {
                    self.discarded = true;
                    self.done = true;
                    return null;
                }
                if (count < 3) {
                    indices[count] = scalarIndex(self.text[start..self.pos]) orelse blk: {
                        self.discarded = true;
                        valid = false;
                        break :blk 0;
                    };
                }
                count += 1;
                if (self.text[self.pos] == ')') {
                    self.pos += 1;
                    break;
                }
                self.pos += 1;
            }

            if (!finishAggregateItem(self.text, &self.pos)) {
                self.discarded = true;
                self.done = true;
            }
            if (count != 3) self.discarded = true;
            if (valid and count >= 3) return indices;
        }
        return null;
    }

    /// PnIndex follows CoordIndex in the known IFCTRIANGULATEDFACESET shape.
    /// Call after `next()` returns null so `pos` is at CoordIndex's closing paren.
    pub fn followingIndexList(self: DenseIndexTripletIterator) ?DenseIndexIterator {
        if (!self.done) return null;
        var pos = self.pos;
        skipWhitespace(self.text, &pos);
        if (!consume(self.text, &pos, ')')) return null;
        skipWhitespace(self.text, &pos);
        if (!consume(self.text, &pos, ',')) return null;
        return DenseIndexIterator.initAt(self.text, pos);
    }
};

/// IfcTriangulatedFaceSet or its terrain subtype, which only adds Flags.
pub fn isTriangulatedFaceSet(type_name: []const u8) bool {
    return std.ascii.eqlIgnoreCase(type_name, "IFCTRIANGULATEDFACESET") or
        std.ascii.eqlIgnoreCase(type_name, "IFCTRIANGULATEDIRREGULARNETWORK");
}

/// Streams a flat positive-integer aggregate such as PnIndex.
pub const DenseIndexIterator = struct {
    text: []const u8,
    pos: usize,
    /// True when the decoder skipped, truncated or defaulted malformed input.
    discarded: bool = false,
    /// True when list syntax itself is invalid (e.g. trailing comma or bad token).
    syntax_error: bool = false,
    /// True when the last emitted item was followed by a comma, requiring another item.
    expect_item: bool = false,
    done: bool = false,

    fn initAt(text: []const u8, start: usize) ?DenseIndexIterator {
        var pos = start;
        skipWhitespace(text, &pos);
        if (!consume(text, &pos, '(')) return null;
        return .{ .text = text, .pos = pos };
    }

    pub fn next(self: *DenseIndexIterator) ?u32 {
        if (self.done) return null;
        if (self.pos < self.text.len) {
            const first = self.text[self.pos];
            if (first >= '0' and first <= '9') {
                var p = self.pos;
                var val: u64 = 0;
                while (p < self.text.len) : (p += 1) {
                    const d = self.text[p] -% '0';
                    if (d > 9) break;
                    val = val * 10 + d;
                    if (val > std.math.maxInt(u32)) break;
                }
                if (val <= std.math.maxInt(u32) and p < self.text.len) {
                    const delim = self.text[p];
                    if (delim == ',') {
                        self.pos = p + 1;
                        self.expect_item = true;
                        return @intCast(val);
                    } else if (delim == ')') {
                        self.pos = p;
                        self.expect_item = false;
                        self.done = true;
                        return @intCast(val);
                    }
                }
            }
        }
        skipWhitespace(self.text, &self.pos);
        if (self.pos >= self.text.len) {
            self.discarded = true;
            self.syntax_error = true;
            self.done = true;
            return null;
        }
        if (self.text[self.pos] == ')') {
            if (self.expect_item) {
                self.discarded = true;
                self.syntax_error = true;
            }
            self.done = true;
            return null;
        }
        const start = self.pos;
        self.pos = scalarEnd(self.text, self.pos);
        if (self.pos >= self.text.len) {
            self.discarded = true;
            self.syntax_error = true;
            self.done = true;
            return null;
        }
        const raw = self.text[start..self.pos];
        if (self.text[self.pos] == ',') {
            self.pos += 1;
            self.expect_item = true;
        } else if (self.text[self.pos] == ')') {
            self.expect_item = false;
            self.done = true;
        } else {
            self.discarded = true;
            self.syntax_error = true;
            self.done = true;
            return null;
        }
        if (scalarIndex(raw)) |result| return result;
        self.discarded = true;
        if (lazy_value.scan(raw) != null) return 0;
        self.syntax_error = true;
        self.done = true;
        return null;
    }

    /// Confirm that a single-list entity record such as `IFCINDEXEDPOLYGONALFACE((...));`
    /// closes both parens and terminates cleanly after exhausting `next()`.
    pub fn finishSingleListRecord(self: *const DenseIndexIterator) bool {
        if (!self.done or self.syntax_error) return false;
        var p = self.pos;
        if (p + 2 < self.text.len and self.text[p] == ')' and self.text[p + 1] == ')' and self.text[p + 2] == ';') {
            return true;
        }
        skipWhitespace(self.text, &p);
        if (!consume(self.text, &p, ')')) return false;
        skipWhitespace(self.text, &p);
        if (!consume(self.text, &p, ')')) return false;
        skipWhitespace(self.text, &p);
        return consume(self.text, &p, ';');
    }
};

pub const EntityCursor = struct {
    store: *const RecordStore,
    row: u32,

    pub fn init(store: *const RecordStore, row: u32) ?EntityCursor {
        if (row >= store.count()) return null;
        return .{ .store = store, .row = row };
    }

    pub fn id(self: EntityCursor) u64 {
        return self.store.express_ids.at(self.row);
    }

    pub fn typeName(self: EntityCursor) []const u8 {
        return self.store.typeAt(self.row) orelse "";
    }

    pub fn record(self: EntityCursor) []const u8 {
        return self.store.recordAt(self.row) orelse "";
    }

    pub fn attrCount(self: EntityCursor) usize {
        return self.store.attrCountAt(self.row);
    }

    pub fn attribute(self: EntityCursor, index: u16) ?Value {
        const raw = self.store.attrAt(self.row, index) orelse return null;
        return lazy_value.scan(raw);
    }

    pub fn refAt(self: EntityCursor, index: u16) ?u64 {
        const value = self.attribute(index) orelse return null;
        return switch (value.kind) {
            .ref => value.ref,
            else => null,
        };
    }

    /// Stream one aggregate attribute as strict direct references. The caller
    /// retains this cursor's row and `index`, so an iterator error can be
    /// reported with relationship context without storing it per element.
    pub fn refListAt(self: EntityCursor, index: u16) !RefIterator {
        const raw = self.store.attrAt(self.row, index) orelse return error.MalformedToken;
        const value = lazy_value.scan(raw) orelse return error.MalformedToken;
        return value.refs();
    }

    pub fn realAt(self: EntityCursor, index: u16) ?f64 {
        const value = self.attribute(index) orelse return null;
        return switch (value.kind) {
            .real => value.real,
            .integer => @floatFromInt(value.integer),
            else => null,
        };
    }

    pub fn stringAt(self: EntityCursor, index: u16) ?[]const u8 {
        const value = self.attribute(index) orelse return null;
        return switch (value.kind) {
            .string => value.payload,
            else => null,
        };
    }

    pub fn enumAt(self: EntityCursor, index: u16) ?[]const u8 {
        const value = self.attribute(index) orelse return null;
        return switch (value.kind) {
            .enum_ => value.payload,
            else => null,
        };
    }

    /// Decode the single nested reference aggregate used by IFCPOLYLOOP and
    /// IFCFACE directly from the record. Callers already know the entity type.
    pub fn denseRefList(self: EntityCursor) ?DenseRefIterator {
        const record_ = self.record();
        return .{ .text = record_, .pos = nestedAggregateStart(record_) orelse return null };
    }

    /// Coordinate triples from IFCCARTESIANPOINTLIST3D without Argument nodes.
    pub fn cartesianPointList3DCoordinates(self: EntityCursor) ?DensePoint3Iterator {
        if (!std.ascii.eqlIgnoreCase(self.typeName(), "IFCCARTESIANPOINTLIST3D")) return null;
        const record_ = self.record();
        return DensePoint3Iterator.initAt(record_, attributesStart(record_) orelse return null);
    }

    /// CoordIndex list from IFCINDEXEDPOLYGONALFACE without Argument nodes.
    pub fn indexedPolygonalFaceCoordIndices(self: EntityCursor) ?DenseIndexIterator {
        if (!std.ascii.eqlIgnoreCase(self.typeName(), "IFCINDEXEDPOLYGONALFACE")) return null;
        const record_ = self.record();
        return .{ .text = record_, .pos = nestedAggregateStart(record_) orelse return null };
    }

    /// CoordIndex triples from a triangulated face set without Argument nodes.
    pub fn triangulatedFaceCoordIndices(self: EntityCursor) ?DenseIndexTripletIterator {
        if (!isTriangulatedFaceSet(self.typeName())) return null;
        const record_ = self.record();
        return DenseIndexTripletIterator.initAt(
            record_,
            attributeValueStart(record_, 3) orelse return null,
        );
    }

    /// IFCCARTESIANPOINT coordinates and dimension, decoded in one attribute
    /// scan. Geometry callers use this to avoid a separate child-count pass.
    pub fn cartesianPointValue(self: EntityCursor) ?CartesianPointValue {
        if (!std.ascii.eqlIgnoreCase(self.typeName(), "IFCCARTESIANPOINT")) return null;
        const record_ = self.record();
        var pos = nestedAggregateStart(record_) orelse return null;

        // Fast path for the common 3D compact form `(x,y,z)` with no inner whitespace/comments.
        if (pos < record_.len) {
            var p = pos;
            if (parseFastF64Until(record_, &p, ',')) |x| {
                if (parseFastF64Until(record_, &p, ',')) |y| {
                    if (parseFastF64Until(record_, &p, ')')) |z| {
                        return .{ .coordinates = .{ x, y, z }, .dimension = 3 };
                    }
                }
            }
        }

        var out: [3]f64 = .{ 0, 0, 0 };
        var n: usize = 0;
        var after_comma = false;
        while (true) {
            skipWhitespace(record_, &pos);
            if (pos >= record_.len or record_[pos] == ')') {
                // `(1.,)` — the generic element scan classified the empty tail
                // as no value at all and failed the lookup; so does this.
                if (after_comma) return null;
                break;
            }
            // More than three: the first three are the point.
            if (n == 3) break;

            const start = pos;
            pos = scalarEnd(record_, pos);
            if (pos >= record_.len) return null; // unterminated aggregate
            out[n] = scalarReal(record_[start..pos]) orelse return null;
            n += 1;

            if (record_[pos] != ',') break;
            pos += 1;
            after_comma = true;
        }
        if (n == 0) return null;
        return .{ .coordinates = out, .dimension = @intCast(n) };
    }

    /// The loop reference of an IFCFACEBOUND or IFCFACEOUTERBOUND — the only
    /// part geometry consumes. Both share the `(#loop,.orientation.)` shape, and
    /// the caller re-checks that the target is an IFCPOLYLOOP, so this skips
    /// both the type-name compare and the orientation scan.
    pub fn faceBoundLoopRef(self: EntityCursor) ?u64 {
        const record_ = self.record();
        var pos = attributesStart(record_) orelse return null;
        if (!consume(record_, &pos, '#')) return null;
        const digits_start = pos;
        var loop_ref: u64 = 0;
        while (pos < record_.len and record_[pos] >= '0' and record_[pos] <= '9') : (pos += 1) {
            loop_ref = std.math.mul(u64, loop_ref, 10) catch return null;
            loop_ref = std.math.add(u64, loop_ref, record_[pos] - '0') catch return null;
        }
        if (pos == digits_start) return null;
        return loop_ref;
    }

    /// Decode IFCFACEOUTERBOUND's loop reference and orientation together,
    /// avoiding two independent `attrAt` scans of the same record. Trailing
    /// attributes are tolerated, matching the generic accessors this replaced.
    pub fn faceOuterBoundValue(self: EntityCursor) ?FaceOuterBoundValue {
        if (!std.ascii.eqlIgnoreCase(self.typeName(), "IFCFACEOUTERBOUND")) return null;
        const record_ = self.record();
        var pos = attributesStart(record_) orelse return null;
        if (!consume(record_, &pos, '#')) return null;
        const digits_start = pos;
        while (pos < record_.len and std.ascii.isDigit(record_[pos])) pos += 1;
        const loop_ref = step_tokenizer.parseU64Decimal(record_[digits_start..pos]) orelse return null;

        skipWhitespace(record_, &pos);
        if (!consume(record_, &pos, ',')) return null;
        skipWhitespace(record_, &pos);
        const orientation_start = pos;
        if (!consume(record_, &pos, '.')) return null;
        while (pos < record_.len and record_[pos] != '.') pos += 1;
        if (pos == orientation_start + 1 or !consume(record_, &pos, '.')) return null;
        return .{
            .loop_ref = loop_ref,
            .orientation = record_[orientation_start..pos],
        };
    }
};

/// Position of the first attribute in `#id=TYPE(...)`, leading whitespace skipped.
fn attributesStart(record_: []const u8) ?usize {
    var pos = record_store.argumentListStart(record_) orelse return null;
    skipWhitespace(record_, &pos);
    return pos;
}

/// Position just inside the sole nested aggregate of IFCPOLYLOOP, IFCFACE, and
/// IFCCARTESIANPOINT — all three wrap their only attribute in a second paren.
fn nestedAggregateStart(record_: []const u8) ?usize {
    var pos = attributesStart(record_) orelse return null;
    if (!consume(record_, &pos, '(')) return null;
    return pos;
}

/// Consume the comma after an inner tuple. The outer closing paren remains for
/// the next call, which then reports end of iteration.
fn finishAggregateItem(text: []const u8, pos: *usize) bool {
    skipWhitespace(text, pos);
    if (pos.* >= text.len) return false;
    if (text[pos.*] == ',') {
        pos.* += 1;
        return true;
    }
    return text[pos.*] == ')';
}

fn attributeValueStart(record_: []const u8, index: usize) ?usize {
    var attrs = record_store.AttrIterator.init(record_);
    for (0..index) |_| _ = attrs.next() orelse return null;
    if (attrs.done) return null;
    skipWhitespace(record_, &attrs.pos);
    return attrs.pos;
}

fn skipWhitespace(text: []const u8, pos: *usize) void {
    while (pos.* < text.len) {
        if (std.ascii.isWhitespace(text[pos.*])) {
            pos.* += 1;
            continue;
        }
        if (text[pos.*] == '/' and pos.* + 1 < text.len and text[pos.* + 1] == '*') {
            const close = std.mem.indexOf(u8, text[pos.* + 2 ..], "*/") orelse {
                pos.* = text.len;
                return;
            };
            pos.* += close + 4;
            continue;
        }
        return;
    }
}

fn scalarEnd(text: []const u8, start: usize) usize {
    var scanner = step_tokenizer.StructuralScanner.init(text, start);
    while (scanner.nextTrusted()) |item| {
        if (item.byte == ',' or item.byte == ')') return item.offset;
    }
    return text.len;
}

inline fn parseFastF64Until(text: []const u8, pos: *usize, comptime delim: u8) ?f64 {
    var p = pos.*;
    const val = step_tokenizer.parseF64ExactPrefix(text, &p) orelse return null;
    if (p >= text.len or text[p] != delim) return null;
    pos.* = p + 1;
    return val;
}

inline fn parseFastU32Until(text: []const u8, pos: *usize, comptime delim: u8) ?u32 {
    var i = pos.*;
    const start = i;
    const fast_limit = @min(text.len, i + 9);
    var val32: u32 = 0;
    while (i < fast_limit) : (i += 1) {
        const d = text[i] -% '0';
        if (d > 9) break;
        val32 = val32 * 10 + d;
    }
    if (i < text.len and text[i] == delim) {
        if (i == start) return null;
        pos.* = i + 1;
        return val32;
    }
    var val: u64 = val32;
    while (i < text.len) : (i += 1) {
        const d = text[i] -% '0';
        if (d > 9) break;
        val = val * 10 + d;
        if (val > std.math.maxInt(u32)) return null;
    }
    if (i == start or i >= text.len or text[i] != delim) return null;
    pos.* = i + 1;
    return @intCast(val);
}

fn scalarReal(raw: []const u8) ?f64 {
    const text = std.mem.trim(u8, raw, " \t\r\n");
    if (std.mem.indexOfScalar(u8, text, '/') == null) return step_tokenizer.parseF64Fast(text);
    var tokens = step_tokenizer.LazyTokenizer.init(text);
    const token = tokens.next() catch return null;
    const number = switch (token) {
        .integer, .real => |number| number,
        else => return null,
    };
    if ((tokens.next() catch return null) != .eof) return null;
    return step_tokenizer.parseF64Fast(number);
}

fn scalarIndex(raw: []const u8) ?u32 {
    const text = std.mem.trim(u8, raw, " \t\r\n");
    if (std.mem.indexOfScalar(u8, text, '/') == null) return step_tokenizer.parseU32Decimal(text);
    var tokens = step_tokenizer.LazyTokenizer.init(text);
    const token = tokens.next() catch return null;
    if (token != .integer or (tokens.next() catch return null) != .eof) return null;
    return step_tokenizer.parseU32Decimal(token.integer);
}

fn consume(text: []const u8, pos: *usize, expected: u8) bool {
    if (pos.* >= text.len or text[pos.*] != expected) return false;
    pos.* += 1;
    return true;
}

test "eager and lazy cursors agree on trivia and empty tuples" {
    const source = @import("../testing/step_fixture.zig").document("IFC4", &.{
        "#1=IFCEMPTY();",
        "#2=IFCEMPTY( \t\r\n );",
        "#3=IFCEMPTY /* ( , ) ' */ ( /* ) ( , */ /* more */ );",
        "#4=IFCTEST /* ( , ) */ ('a''b', /* ) , */ (#42,IFCLABEL /* ( */ ('x'),(/* empty */)),IFCLABEL(/* empty */));",
    });
    var eager = try @import("parser.zig").parseBytesWithOptions(std.testing.allocator, source, "trivia.ifc", .{});
    defer eager.deinit();
    try std.testing.expect(!eager.hasErrors());
    var store = try RecordStore.initOwned(std.testing.allocator, try std.testing.allocator.dupe(u8, source));
    defer store.deinit();

    for (0..store.count()) |row| {
        const cursor = EntityCursor.init(&store, @intCast(row)).?;
        const instance = eager.file.?.instanceAt(row);
        try std.testing.expectEqual(instance.args.len, cursor.attrCount());
        if (row < 3) try std.testing.expectEqual(@as(?Value, null), cursor.attribute(0));
    }

    const instance = eager.file.?.instanceAt(3);
    const cursor = EntityCursor.init(&store, 3).?;
    var decoded: [32]u8 = undefined;
    try std.testing.expectEqualStrings(instance.args[0].value.string, lazy_value.decodeString(cursor.stringAt(0).?, &decoded));
    const eager_list = instance.args[1].value.list;
    const lazy_list = cursor.attribute(1).?;
    try std.testing.expectEqual(eager_list.len, lazy_list.childCount());
    try std.testing.expectEqual(eager_list[0].value.ref_, lazy_list.child(0).?.ref);
    try std.testing.expectEqualStrings(eager_list[1].value.typed_wrapper.name, lazy_list.child(1).?.payload);
    try std.testing.expectEqual(eager_list[2].value.list.len, lazy_list.child(2).?.childCount());
    try std.testing.expectEqual(instance.args[2].value.typed_wrapper.inner.len, cursor.attribute(2).?.childCount());
}

test "entity cursor directly decodes dense faceted topology" {
    const source = try std.testing.allocator.dupe(
        u8,
        "ISO-10303-21;HEADER;FILE_SCHEMA(('IFC4'));ENDSEC;DATA;" ++
            "#1=IFCCARTESIANPOINT(( 1., -2, 3.5 ));" ++
            "#2=IFCPOLYLOOP((#1, $, #4294967295, #4294967296, #3));" ++
            "#3=IFCFACE(( #10, #11 ));" ++
            "#4=IFCFACEOUTERBOUND( #2, .T. );" ++
            "#5=IFCCARTESIANPOINTLIST3D(((1., 2, 3.5), (-4, 5., 6)));" ++
            "#6=IFCTRIANGULATEDFACESET(#5,$,.T.,((1,2,3),(3,2,1,99)),(2,1,3));" ++
            "ENDSEC;END-ISO-10303-21;",
    );
    var store = try RecordStore.initOwned(std.testing.allocator, source);
    defer store.deinit();

    const point = EntityCursor.init(&store, 0).?.cartesianPointValue().?;
    try std.testing.expectEqual(@as(u8, 3), point.dimension);
    try std.testing.expectEqual(@as(f64, -2), point.coordinates[1]);

    var loop_refs = EntityCursor.init(&store, 1).?.denseRefList().?;
    try std.testing.expectEqual(@as(?u64, 1), loop_refs.next());
    try std.testing.expectEqual(@as(?u64, std.math.maxInt(u32)), loop_refs.next());
    try std.testing.expectEqual(@as(?u64, 4294967296), loop_refs.next());
    try std.testing.expectEqual(@as(?u64, 3), loop_refs.next());
    try std.testing.expectEqual(@as(?u64, null), loop_refs.next());

    var face_refs = EntityCursor.init(&store, 2).?.denseRefList().?;
    try std.testing.expectEqual(@as(?u64, 10), face_refs.next());
    try std.testing.expectEqual(@as(?u64, 11), face_refs.next());
    try std.testing.expectEqual(@as(?u64, null), face_refs.next());

    const bound = EntityCursor.init(&store, 3).?.faceOuterBoundValue().?;
    try std.testing.expectEqual(@as(u64, 2), bound.loop_ref);
    // Verbatim, dotted form — the same text the eager typed column stores.
    try std.testing.expectEqualStrings(".T.", bound.orientation);
    try std.testing.expectEqual(@as(?u64, 2), EntityCursor.init(&store, 3).?.faceBoundLoopRef());

    var points = EntityCursor.init(&store, 4).?.cartesianPointList3DCoordinates().?;
    try std.testing.expectEqual([3]f64{ 1, 2, 3.5 }, points.next().?);
    try std.testing.expectEqual([3]f64{ -4, 5, 6 }, points.next().?);
    try std.testing.expectEqual(@as(?[3]f64, null), points.next());

    const triangulated = EntityCursor.init(&store, 5).?;
    try std.testing.expectEqual(@as(?u64, 5), triangulated.refAt(0));
    var triangles = triangulated.triangulatedFaceCoordIndices().?;
    try std.testing.expectEqual([3]u32{ 1, 2, 3 }, triangles.next().?);
    try std.testing.expectEqual([3]u32{ 3, 2, 1 }, triangles.next().?);
    try std.testing.expectEqual(@as(?[3]u32, null), triangles.next());
    var pn_indices = triangles.followingIndexList().?;
    try std.testing.expectEqual(@as(?u32, 2), pn_indices.next());
    try std.testing.expectEqual(@as(?u32, 1), pn_indices.next());
    try std.testing.expectEqual(@as(?u32, 3), pn_indices.next());
    try std.testing.expectEqual(@as(?u32, null), pn_indices.next());
}

test "triangulated indices after dense normals keep their PnIndex and terrain flags" {
    const source = try std.testing.allocator.dupe(u8, @import("../testing/step_fixture.zig").document("IFC4X3_ADD2", &.{
        "#1=IFCTRIANGULATEDIRREGULARNETWORK(#2,(" ++
            "(0.123456789,0.234567891,0.345678912),(0.123456789,0.234567891,0.345678912)," ++
            "(0.123456789,0.234567891,0.345678912),(0.123456789,0.234567891,0.345678912)," ++
            "(0.123456789,0.234567891,0.345678912),/* ),( */(0.,0.,1.)),.F.,/* , */((3,2,1),(4,5,6)),(6,5,4,3,2,1),(-1,0));",
    }));
    var store = try RecordStore.initOwned(std.testing.allocator, source);
    defer store.deinit();
    const cursor = EntityCursor.init(&store, 0).?;
    var triangles = cursor.triangulatedFaceCoordIndices().?;
    try std.testing.expectEqual([3]u32{ 3, 2, 1 }, triangles.next().?);
    try std.testing.expectEqual([3]u32{ 4, 5, 6 }, triangles.next().?);
    try std.testing.expect(triangles.next() == null);
    var pn = triangles.followingIndexList().?;
    try std.testing.expectEqual(6, pn.next().?);
    try std.testing.expectEqualStrings("(-1,0)", cursor.attribute(5).?.text);
}

test "DenseIndexIterator rejects trailing comma and malformed single-list faces" {
    const source = try std.testing.allocator.dupe(u8, @import("../testing/step_fixture.zig").document("IFC4", &.{
        "#1=IFCINDEXEDPOLYGONALFACE((1,2,3));",
        "#2=IFCINDEXEDPOLYGONALFACE((1,2,3,));",
        "#3=IFCINDEXEDPOLYGONALFACE((1,2,3),4);",
        "#4=IFCINDEXEDPOLYGONALFACE((1, 2, 3 /* ok */ ));",
        "#5=IFCINDEXEDPOLYGONALFACE((1, $, 2, 3));",
    }));
    var store = try RecordStore.initOwned(std.testing.allocator, source);
    defer store.deinit();

    var good = EntityCursor.init(&store, 0).?.indexedPolygonalFaceCoordIndices().?;
    try std.testing.expectEqual(@as(?u32, 1), good.next());
    try std.testing.expectEqual(@as(?u32, 2), good.next());
    try std.testing.expectEqual(@as(?u32, 3), good.next());
    try std.testing.expectEqual(@as(?u32, null), good.next());
    try std.testing.expect(!good.discarded);
    try std.testing.expect(good.finishSingleListRecord());

    var trailing = EntityCursor.init(&store, 1).?.indexedPolygonalFaceCoordIndices().?;
    try std.testing.expectEqual(@as(?u32, 1), trailing.next());
    try std.testing.expectEqual(@as(?u32, 2), trailing.next());
    try std.testing.expectEqual(@as(?u32, 3), trailing.next());
    try std.testing.expectEqual(@as(?u32, null), trailing.next());
    try std.testing.expect(trailing.discarded);
    try std.testing.expect(trailing.syntax_error);
    try std.testing.expect(!trailing.finishSingleListRecord());

    var extra = EntityCursor.init(&store, 2).?.indexedPolygonalFaceCoordIndices().?;
    while (extra.next() != null) {}
    try std.testing.expect(!extra.finishSingleListRecord());

    var commented = EntityCursor.init(&store, 3).?.indexedPolygonalFaceCoordIndices().?;
    try std.testing.expectEqual(@as(?u32, 1), commented.next());
    try std.testing.expectEqual(@as(?u32, 2), commented.next());
    try std.testing.expectEqual(@as(?u32, 3), commented.next());
    try std.testing.expectEqual(@as(?u32, null), commented.next());
    try std.testing.expect(!commented.discarded);
    try std.testing.expect(commented.finishSingleListRecord());

    var omitted_corner = EntityCursor.init(&store, 4).?.indexedPolygonalFaceCoordIndices().?;
    try std.testing.expectEqual(@as(?u32, 1), omitted_corner.next());
    try std.testing.expectEqual(@as(?u32, 0), omitted_corner.next());
    try std.testing.expectEqual(@as(?u32, 2), omitted_corner.next());
    try std.testing.expectEqual(@as(?u32, 3), omitted_corner.next());
    try std.testing.expectEqual(@as(?u32, null), omitted_corner.next());
    try std.testing.expect(omitted_corner.discarded);
    try std.testing.expect(!omitted_corner.syntax_error);
    try std.testing.expect(omitted_corner.finishSingleListRecord());
}
