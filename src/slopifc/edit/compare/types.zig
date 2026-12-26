//! Compare v1 vocabulary shared by the engine, the result store and the wire.
//!
//! Every enum here is part of the v1 contract: the JSON spelling is the tag
//! name, and C1b/C3 adapters map it one to one. Add values only at the end.
const std = @import("std");

pub const contract_version: u32 = 1;
/// Canonical encoding and digest framing (see `evidence.zig`).
pub const evidence_version: u32 = 1;

pub const Mode = enum(u8) { semantic, guid_only };

pub const GroupMode = enum(u8) { none, same_change };

/// Request categories. Root identity and type matching always run.
pub const Category = enum(u8) {
    attributes,
    relationships,
    properties,
    representation,
    placement,
    provenance,

    pub const count = 6;
};

pub const Categories = std.EnumSet(Category);

pub fn defaultCategories(mode: Mode) Categories {
    return switch (mode) {
        .guid_only => .empty,
        .semantic => .init(.{ .attributes = true, .relationships = true, .properties = true, .representation = true, .placement = true }),
    };
}

/// Detail page sections, in page order.
pub const Section = enum(u8) {
    entity,
    relationship,
    property,
    representation,
    placement,
    provenance,
    unresolved,

    pub fn ofCategory(category: Category) Section {
        return switch (category) {
            .attributes => .entity,
            .relationships => .relationship,
            .properties => .property,
            .representation => .representation,
            .placement => .placement,
            .provenance => .provenance,
        };
    }
};

pub const Method = enum(u8) { global_id, owner_path, unpaired };

pub const Kind = enum(u8) {
    added,
    removed,
    type_changed,
    attribute_changed,
    /// A role-paired relationship whose rooted identity changed.
    identity_changed,
    membership_changed,
    property_changed,
    property_added,
    property_removed,
    source_changed,
    representation_changed,
    placement_changed,
    header_changed,
    owner_history_changed,
    duplicate_guid,
    invalid_guid,
    unmatched_key,
    unit_mismatch,
    tolerance_unresolved,
    topology_unresolved,
    cycle_unresolved,
    ambiguous,
    over_budget,
    unsupported,
};

/// Why a product or scope is unresolved. Bit positions are the wire order.
pub const Reason = enum(u8) {
    duplicate_guid,
    invalid_guid,
    unmatched_key,
    unit_mismatch,
    tolerance_unresolved,
    topology_unresolved,
    cycle_unresolved,
    ambiguous,
    over_budget,
    unsupported,
    incomplete_reference,
    issue_cap,
};
pub const Reasons = std.EnumSet(Reason);

pub fn kindOfReason(reason: Reason) Kind {
    return switch (reason) {
        .duplicate_guid => .duplicate_guid,
        .invalid_guid => .invalid_guid,
        .unmatched_key => .unmatched_key,
        .unit_mismatch => .unit_mismatch,
        .tolerance_unresolved => .tolerance_unresolved,
        .topology_unresolved => .topology_unresolved,
        .cycle_unresolved => .cycle_unresolved,
        .ambiguous => .ambiguous,
        .over_budget, .issue_cap => .over_budget,
        .unsupported, .incomplete_reference => .unsupported,
    };
}

pub const ProductStatus = enum(u8) { added, removed, changed, unresolved };

pub const CoverageState = enum(u8) { complete, partial, not_requested };

pub const Side = enum(u1) {
    from,
    to,
    pub fn other(self: Side) Side {
        return if (self == .from) .to else .from;
    }
};

/// Errors a request can return before any result exists.
pub const RequestError = error{
    UnsupportedVersion,
    SchemaMismatch,
    InvalidArgument,
    CapacityExceeded,
    Cancelled,
    EndpointExpired,
    ClosedModel,
    OutOfMemory,
};

pub const default_tolerance_visits: u64 = 4_194_304;
pub const default_tolerance_payload_bytes: u64 = 128 << 20;
/// Minimum default tolerance budget per paired root so large models sharing a
/// changed representation complete under the default limits.
pub const tolerance_visits_per_pair: u64 = 32;
pub const tolerance_payload_bytes_per_pair: u64 = 512;

pub const Limits = struct {
    /// Node, edge and leaf visits across evidence hashing and descent. 0 = unbounded.
    work: u64 = 0,
    /// Owner-local memo entries per side (shared subgraph digests).
    memo_entries: u32 = 1 << 20,
    /// Retained unresolved entries; further issues are counted only.
    issues: u32 = 10_000,
    /// Paired node/edge or leaf visits for tolerance and mismatch descent.
    /// 0 selects the engine default (`default_tolerance_visits`, scaling with paired roots).
    tolerance_visits: u64 = 0,
    /// Typed tolerance-path payload bytes (charged encoded size on native).
    /// 0 selects the engine default (`default_tolerance_payload_bytes`, scaling with paired roots).
    tolerance_payload_bytes: u64 = 0,
    /// Recursion bound for anonymous subgraphs; deeper scopes are over_budget.
    depth: u32 = 192,
    /// Default and maximum page size.
    page_rows: u32 = 50,
    /// Bytes of each value preview.
    preview_bytes: u32 = 4096,
    /// Root descriptors per side before `capacity_exceeded`. 0 = unbounded.
    roots: u64 = 0,
    /// Same-base fast path: marked rows before the upward walk overflows to the full path.
    walk_rows: u64 = 1 << 20,
    /// Same-base fast path: upward walk passes before overflow.
    walk_passes: u32 = 16,

    /// Effective tolerance visit budget for `paired` root pairs. Nonzero values
    /// are explicit overrides and are never scaled upward.
    pub fn effectiveToleranceVisits(self: Limits, paired: u64) u64 {
        if (self.tolerance_visits != 0) return self.tolerance_visits;
        return @max(default_tolerance_visits, paired *| tolerance_visits_per_pair);
    }

    /// Effective tolerance payload byte budget for `paired` root pairs. Nonzero
    /// values are explicit overrides and are never scaled upward.
    pub fn effectiveTolerancePayloadBytes(self: Limits, paired: u64) u64 {
        if (self.tolerance_payload_bytes != 0) return self.tolerance_payload_bytes;
        return @max(default_tolerance_payload_bytes, paired *| tolerance_payload_bytes_per_pair);
    }
};

pub const max_page_rows: u32 = 500;
pub const max_chunk_bytes: u32 = 64 * 1024;
pub const max_tolerance_metres: f64 = 0.001;

pub fn isGuidChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c == '$';
}

/// The compressed IFC GUID form: 22 characters of the IFC base-64 alphabet,
/// the first encoding at most two bits.
pub fn validGuid(text: []const u8) bool {
    if (text.len != 22) return false;
    if (text[0] < '0' or text[0] > '3') return false;
    for (text) |c| if (!isGuidChar(c)) return false;
    return true;
}
