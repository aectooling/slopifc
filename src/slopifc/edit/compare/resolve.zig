//! Compare's locality hint for an ascending base ID column.
const std = @import("std");
const pin = @import("../pin.zig");

pub const Resolver = struct {
    delta: u64 = 1,

    pub fn row(self: *Resolver, borrow: *const pin.Borrow, id: u64) ?pin.Row {
        const reader = &borrow.snapshot.reader;
        // Overlay IDs have their own index, including holes and tombstones.
        if (reader.overlay) |overlay| {
            if (overlay.first_new_id) |first| if (id >= first) return borrow.byId(id);
        }
        if (reader.id_order != null) return borrow.byId(id);
        const slot = self.ascendingSlot(borrow, id) orelse return null;
        return borrow.rowAt(slot);
    }

    pub fn baseSlot(self: *Resolver, borrow: *const pin.Borrow, id: u64) ?u32 {
        if (borrow.snapshot.reader.id_order == null) return self.ascendingSlot(borrow, id);
        const slot = borrow.snapshot.reader.baseIndexOfExpressId(id);
        return if (slot == std.math.maxInt(u32)) null else slot;
    }

    fn ascendingSlot(self: *Resolver, borrow: *const pin.Borrow, id: u64) ?u32 {
        const ids = borrow.snapshot.reader.file.express_ids;
        const count = ids.len();
        if (count == 0) return null;
        const guess: usize = @intCast(@min(id -% self.delta, count - 1));
        if (ids.at(guess) == id) return @intCast(guess);
        const slot = gallop(ids, guess, id) orelse return null;
        self.delta = id -% slot;
        return @intCast(slot);
    }
};

const Ids = @import("../../parser/record_store.zig").ExpressIdColumn;

noinline fn gallop(ids: Ids, guess: usize, id: u64) ?usize {
    var lo: usize = 0;
    var hi = ids.len();
    var step: usize = 1;
    if (ids.at(guess) < id) {
        lo = guess + 1;
        while (step < hi - guess) : (step *|= 2) {
            const next = guess + step;
            const key = ids.at(next);
            if (key == id) return next;
            if (key > id) {
                hi = next;
                break;
            }
            lo = next + 1;
        }
    } else {
        hi = guess;
        while (step <= guess) : (step *|= 2) {
            const next = guess - step;
            const key = ids.at(next);
            if (key == id) return next;
            if (key < id) {
                lo = next + 1;
                break;
            }
            hi = next;
        }
    }
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        const key = ids.at(mid);
        if (key == id) return mid;
        if (key < id) lo = mid + 1 else hi = mid;
    }
    return null;
}
