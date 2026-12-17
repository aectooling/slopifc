//! Shared bound of the reader's hole-separation sweep, which the polyline
//! profile builder must stay under for every placement.

/// Candidate edge pairs the reader compares per voided extrusion before it
/// refuses the profile with `IncompleteGeometry`.
pub const max_comparisons: usize = 1_000_000;
