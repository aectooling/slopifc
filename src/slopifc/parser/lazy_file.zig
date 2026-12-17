//! Compact, lazy STEP entity index for memory-constrained hosts.
//!
//! `LazyFile` is the public name for [`RecordStore`]: one source copy, schema
//! type IDs, adaptive Express IDs, and on-demand attribute slicing.

const record_store = @import("record_store.zig");

pub const ExpressIdColumn = record_store.ExpressIdColumn;
pub const RecordStore = record_store.RecordStore;
pub const TypeLookup = record_store.TypeLookup;
pub const LazyFile = RecordStore;
