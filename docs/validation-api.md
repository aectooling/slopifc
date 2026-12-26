# Partial validation reports

Validation is opt-in. Opening a file, querying it, and preparing geometry do not
run validation. The bindings check the complete parsed instance graph, including
topology records, with the existing `ifc-instance-v1` profile. They do not repeat
the strict STEP exchange-structure checks of `schema-check --json`.

All bindings return the same JSON format version 1 used by the CLI. Inspect
`phase` and `verdict`: a successful API call means a report was produced.
`invalid` and `indeterminate` are ordinary report outcomes. Unsupported or missing
schema declarations produce `phase: "bind"` with a null verdict. Current generated
metadata does not cover every EXPRESS rule, so a report without detected errors
is generally `indeterminate`, not proof of IFC conformance.

WASM can open an unsupported schema for positional reads and validation.
A missing schema declaration still fails during WASM indexing.

`diagnostics[*].instance_id` is a decimal string, preserving all unsigned 64-bit
Express IDs. Reports are owned and remain usable after the model is closed.
Out-of-memory and invalid API arguments are operational errors, not verdicts.

Generated type checks include aliases, enum/logical literals, nested aggregate
bounds and element types, and SELECT membership, typed payloads and reference
targets. Derived redeclarations require `*` in their inherited slots; other
attributes cannot use it. SET and explicit UNIQUE aggregates of entity references
reject repeated IDs, including entity-only SELECTs; equal-valued but distinct
instances remain distinct. Diagnostic `duplicate_aggregate` (113) names each
repeated position. STRING/BINARY width and FIXED qualifiers check decoded character
counts and significant bit lengths, including nested/SELECT values. Ambiguous
legacy encoding leaves a string's width indeterminate with an attribute diagnostic.
Entity UNIQUE rules compare declared string/reference keys across the declaring
type and its subtypes. Repeated keys use `duplicate_unique` (114) and the EXPRESS
rule name in `rule_id`; uncheckable keys produce indeterminate diagnostics.
Homogeneous string/numeric UNIQUE aggregates and ordered nested LIST values also
use diagnostic 113. Numeric comparisons retain exact full-width integers and
equate integer/real representations of the same number. Ambiguously encoded text
is indeterminate. Mixed SELECT and other aggregate equality remain incomplete.

Self-references and indirect cycles produce `reference_cycle` (116) and an
`invalid` verdict. The diagnostic identifies the record and attribute that
close the cycle, with a zero-based position for list members. The three
independent checks use these `rule_id` values.

| Rule | Directed link |
| --- | --- |
| `IfcRelAggregates.RelatedObjects` | RelatingObject to each RelatedObjects member, reported on the relationship |
| `IfcLocalPlacement.PlacementRelTo` | Local placement to its parent local placement |
| `IfcComplexProperty.HasProperties` | Complex property to each nested complex property |

These checks do not evaluate general EXPRESS WHERE expressions. The metadata
coverage notice and omissions still apply.
See the [parser contract](parser-contract.md) for coverage and encoding limitations.

The diagnostic cap defaults to 1000. Zero retains only counts and outcome;
`truncated` indicates diagnostics were omitted. The optional unsigned 64-bit work
budget counts records indexed and validated (normally two units per record).
Zero stops validation immediately. It does not bound parsing/materialization,
allocation, individual record size, or elapsed time. Stopping through budget or
cancellation yields a partial report; an already detected error still makes the
verdict invalid.

```python
with slopifc.open("model.ifc") as model:
    report = model.validate(max_diagnostics=100, work_budget=100_000)
print(report["verdict"])
```

```ts
const model = await runtime.open(source)
const report = await model.validate({ maxDiagnostics: 100, workBudget: 100_000n })
const prepared = await model.prepare()
```

WASM validation must run while the model is open, before `prepare()`. It temporarily
materializes the full record graph and streams JSON through the existing output
bridge; JavaScript receives an owned report. Repeated calls release temporary
allocations, though linear memory retains its high-water capacity. Calls after
preparation are rejected before allocation, preserving borrowed prepared views.

```csharp
using var model = IfcModel.Open("model.ifc");
var report = model.Validate(maxDiagnostics: 100, workBudget: 100_000);
Console.WriteLine(report.GetProperty("verdict").GetString());
```

.NET returns an owned `JsonElement`. Its optional `CancellationToken` uses the
existing native token and returns a partial report when cancellation is observed,
including an already-cancelled token.

Native callers use `slopifc_native_validate`, then
`slopifc_native_validation_json` to borrow UTF-8 bytes from the returned report.
Close that report with `slopifc_native_validation_close`; its lifetime is independent
of the file. `has_work_budget` must be 0 (unlimited) or 1 (use `work_budget`). A null
cancellation token disables cancellation. The existing ABI versions and descriptor
layouts are unchanged. Python's private export reuses `slopifc_free_string` for
its owned JSON string; both high-level bindings release native report storage
after copying the result.

## Live validation, budget version 2 and preflight (M6 A1b)

Edit sessions validate a pinned committed revision without saving or
reopening it, and compare two revisions for export. Both run the same
validator over the live rows; every report equals validating the saved and
reopened bytes with the same options.

```ts
const report = await session.validate({ maxDiagnostics: 100, workBudget: 1_000_000n, memoryLimit: 128 << 20 })
const { delta } = await session.validatePreflight({ maxDiagnostics: 20 })
if (delta.status === 'unknown') { /* needs "Export without a complete check" */ }
```

Native callers use `slopifc_native_edit_validate` and
`slopifc_native_edit_validate_preflight` (edit feature bit 25,
`include/slopifc_native.h`).

**Work accounting.** Budget version 1 keeps the legacy charges above.
Version 2 (the default for these calls) charges, in this order, one unit per
header field (the top-level parameters of each header entity), one per row in
the ID pass (also when the owner's index proves IDs unique), and in the rule
pass one per visited row, one per value token (every attribute slot and every
nested value) and one per rule member visit. Those visits include each member
an aggregate UNIQUE rule records or hashes, each entity UNIQUE rule evaluated,
each inverse minimum seeded, FOR member visited and inverse bound checked.
Cycle checks charge one unit per placement parent reference or list member
examined during collection, then one per stored edge traversed after the
inverse checks. A run stops
before the next unit once the budget is spent. `memoryLimit` bounds the run's
working memory (row scratch, the UNIQUE index and key copies, inverse
counts, hierarchy graphs, aggregate
scratch, finding messages while they are keyed, and preflight keys) and stops
the run the same way, at a point that depends only on the request sequence.
Copied diagnostics are not working memory: `maxDiagnostics` bounds them and
the limit never sees them, so a run charges the same bytes at the same points
whatever it copies, and the cap never changes counts, coverage, the stop or a
preflight delta.

**Report format 2** (budget version 2) adds to format 1: `budget_version`,
`input` (the pin stamp as decimal strings), `consumed_work`, `limits`, `stop`
(`{pass, reason}` with pass `header`, `id_pass` or `rule_pass` and reason
`work_budget_exhausted`, `cancelled` or `memory_limit_exceeded`), `counts`
(observed `error_findings`, `warning_findings`, `coverage`, `run_control`),
`coverage` (`entities`, `covered_entities`, `complete`), `omissions` (rule
families outside the profile with their section counts) and each
diagnostic's `kind` (`finding`, `coverage` or `run_control`). Only
error-severity findings make the verdict invalid, at any cap. A stop or a
coverage gap without findings is `indeterminate`.

**Preflight.** The delta compares bounded exact multisets of finding and
coverage rows keyed by kind, code, severity, entity ID, attribute, rule and
message (no offsets), whatever `maxDiagnostics` copies. A rule the validator
skips without a row of its own (a complex instance, dynamic bounds, a UNIQUE
aggregate of a mixed SELECT such as `IfcTrimmedCurve.Trim1`, an unsupported
type or an over-deep value) is still keyed as a coverage gap by entity,
attribute and rule, so a candidate that adds one is `unknown`; reports and
their counts do not change. Every coverage key of a record also carries a
digest of that whole record's decoded values, not only the unchecked value.
So any edit to a record that holds a value the validator could not check is
a new gap, not an identical one, and the delta is `unknown` rather than
`no_new_errors`. That covers an edit inside the unchecked value (an existing
`Trim1` gaining a repeated member, say), and equally an edit to another
attribute of the same record. Unedited records decode to the same values on
both sides and keep their keys. The baseline defaults to the opened revision.
Both views must belong to the session (or, natively, to one model);
another session's view is refused with `wrong_owner`. The WASM transport
caches one complete baseline and serves it only to a request with the same
stamp, accounting, `keyLimit`, `workBudget` and `memoryLimit`, so a cached
answer equals an uncached one byte for byte (`baselineCached` says which).
Status:

| Status | When |
| --- | --- |
| `no_new_errors` | Both sides complete; no error-severity finding occurs more often in the candidate. |
| `new_errors` | Both sides complete; `new_errors` counts the extra occurrences. |
| `unknown` | Either side stopped or reached `keyLimit`, the candidate met a coverage gap the baseline did not, including an edited record whose values the validator cannot check (`coverage_changed`), or the schema, profile or budget version differ (`incompatible`). |

A fixed schema-level gap, such as the metadata coverage notice every bundled
release reports today, is identical on both sides and keeps the delta
complete, so exporting an unedited clean file needs no override. An
`unknown` delta still reports what it proves: new findings when the baseline
is complete, resolved ones when the candidate is complete. The `new` and
`resolved` previews hold at most `maxDiagnostics` rows; their counts are
never capped.
