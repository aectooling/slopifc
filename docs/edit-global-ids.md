# GlobalIds in editable models

Typed creation checks the GlobalId of each IfcRoot as the row is staged. A
duplicate aborts the transaction, including earlier rows in the same batch.
This applies to positional, named and reserved-ID creates. The error reports
the conflicting value, the GlobalId attribute and, for native batches, the
zero-based request index. The code is `duplicate_global_id` in Python and
TypeScript and `IfcEditErrorCode.DuplicateGlobalId` in .NET.

The check covers live records from the opened file, published edits and earlier
staged changes. Changing or deleting the last holder releases its key. Raw STEP
editing remains available for repairs. Opening a file with duplicates still
works. Use validation to report duplicates already in the file.

.NET `FindByGuid` and Python `by_guid` only see published rows. For a duplicate,
the last record in STEP output order wins (source order, then appended Express
ID order). The index stores decoded 22-byte keys and row numbers, never
borrowed record text. A cold build visits the model once. Repeated hits and
misses use a hash lookup. Typed batches consume the pending change log once,
and fully indexed unique appends keep the index warm across publication.
Other edits, undo and redo can require a rebuild. Reads fall back to a scan
if the session budget cannot accommodate the index. After a budget refusal,
reads keep scanning until more budget is available or the revision changes.
Typed creation still checks for duplicates on every staged create.
