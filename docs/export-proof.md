# Local export proof

The viewer keeps byte fidelity and validation as separate receipt checks. Small
files are validated automatically after byte comparison and SHA-256 finish.
Files over 50,000,000 bytes require **Validate download**. The redundant 12×/1 GiB
condition has been removed; the 50 MB threshold always took precedence. The receipt explains the
rough time and memory cost before that action. Byte verification still runs.

Validation reopens the original and saved bytes in separate disposable workers,
with at most one active validation worker across documents. Completed original
reports are cached per session; later downloads need only one pass and say
**Original already checked**. Each runtime has a 3 GiB WASM cap, 10,000 diagnostic
cap and two-minute timeout. **Stop check**, superseding the receipt, and disposing
the document terminate active workers and remove obsolete queued jobs. Stopping
retains byte verification. **Check again** reuses the saved Blob without another
IFC download, and reuses a completed original report after a stopped output pass.

Progress shows pass 1 of 2 / 2 of 2 (or 1 of 1 with a cached original), elapsed
seconds after three seconds, and Stop check. Only the summary line is a live
region. Copy summary and Export JSON retain time and peak parser memory; those
technical metrics are omitted from the receipt itself.

Diagnostic identities include code, severity, record ID, attribute, rule and
message, with multiplicity. Moving byte offsets are ignored. File-wide coverage
notices are caveats, not problems. Instance-specific unavailable rules such as
UR1 after a missing GlobalId remain diagnostics and are nested under their
cause. Counts report both new and no-longer-reported diagnostics and reconcile
with the totals. Incomplete reports and inconclusive verdicts do not earn a
successful check. Known metadata coverage limits use the schema-specific caveat.

The check covers supported attribute types, required values and GlobalId format
and uniqueness rules. It is not IFC certification. Memory numbers are peak WASM
linear-memory allocation, excluding the viewer, JS heap and Blob bytes. Times
include runtime creation, opening and validation. An explicit large-file check
can still reach the unavailable/OOM state on a constrained machine.

## IfcOpenShell oracle (local only)

Build the SDK with the repository's Zig toolchain, then create a Python venv and
install the independent reader. There is no CI job and the test never invokes pip.

```powershell
zig build wasm
bun install --cwd packages/wasm --frozen-lockfile
$env:SLOPIFC_SKIP_ZIG_BUILD='1'
bun run --cwd packages/wasm build
python -m venv bench/interop/.venv
bench/interop/.venv/Scripts/python.exe -m pip install ifcopenshell
# Unpack the GNI BIM Dataset under samples/ first (see root README).
bench/interop/.venv/Scripts/Activate.ps1
python bench/interop/ifcopenshell_oracle.py --negative-controls
```

On POSIX use `python3 -m venv bench/interop/.venv`, then
`source bench/interop/.venv/bin/activate` before pip and the final command.
Without IfcOpenShell the command prints **SKIP** and exits 0. Missing corpus
bytes or failed assertions exit nonzero. `--fixtures-only` runs the 14 SDK cases
smoke check; it is not the corpus gate. The full lane produces 54 cases and
`.build/interop/summary.json` plus saved IFCs for inspection.

Each of the five corpus files receives a small deterministic graph containing
four walls, an occurrence-shared property, an unshared property, a type-shared
property, and two property relationships. The original corpus records remain
intact. This deliberately tests each edit route on both releases without
depending on author-specific property names. Two standalone fixtures exercise
the same routes without corpus data. These are controlled-graph edits within
real corpus files, and a separate rename edits a real pre-existing corpus element in every file.
The Unicode name and identifier cases assert the STEP \X2\ round-trip. REAL,
INTEGER, BOOLEAN and IDENTIFIER values and wrappers are checked independently.

Node writes using slopifc. Python independently reopens every output with
IfcOpenShell and walks occurrence/type relationships. For rename, pset value,
only-this clone, add set, type override and bulk edits, it asserts edited values,
old neighbour/sharer values, unchanged original GUIDs, unchanged type membership,
exact `IfcRelDefinesByProperties` membership and entity-count deltas (0 for
rename/unshared/typed values; 3 for each clone/add/override/bulk case). Expected values
and deltas are fixed in Python, never derived from the slopifc diff. Newly created IfcRoot GUIDs must be valid
compressed 128-bit identifiers, unique among new roots and absent from the
original GUID set. `ifcopenshell.validate` runs before and after every edit, with
`express_rules=False`; a diagnostic multiset comparison asserts no worse. On
files up to 15 MB, `get_info()` is compared for every untouched original entity,
canonicalising references as class/ID pairs. The six negative controls corrupt
a neighbour, reuse original GUIDs, duplicate new GUIDs, write malformed GUIDs,
change Tag during a Name-only rename or change an added IFCLABEL into IFCTEXT;
each must fail the positive assertions. Changed original records compare every
attribute except the specifically edited Name, NominalValue or RelatedObjects.
New properties, property sets and relationships assert their types and complete
expected attributes independently, including nominal-value wrappers. IfcOpenShell 0.9's absolute
`codegen` import is isolated to its bundled module to avoid this repository's
unrelated generator package.

## Browser evidence

Screenshots and scoped axe reports were written to
`examples/ifc-viewer/e2e/screenshots/hc3-export-proof/review-round2/`. The browser lane, since removed, checked
no-worse and new-issues receipts, unavailable/OOM states, size gating, pass progress, stop/retry, baseline caching,
single-worker disposal and grouped add-set reversion. The new-issues test injects
a missing GlobalId into the actual save response before download; both byte and
fresh-runtime validation checks run on those delivered bytes. Unavailable/OOM
UI tests inject worker failures. Normal and new-issues states run the real WASM
validator. Both themes and 1440/390 widths get axe checks and a 10 px minimum
text-size assertion. Model_1 timing and parser memory go to
`review-round2/model_1_arc-validation.json` when its filtered source is supplied.
The round-one captures include progress, unavailable, not-run and stopped, as
well as results and the add-set disclosure. Desktop captures retain the receipt
heading. The model_1 lane explicitly opts in and verifies one-pass reuse on its
next download.

Added sets appear as one ledger row with a property/record disclosure. Group
revert uses `removeAddedPropertySet` on the model/session: it only removes
records added since the last saved baseline, refuses existing or shared
properties/owners, checks the revision and commits once. Unrelated later edits
remain. Undo restores the whole group; redo removes it again. Raw ledger rows
and record differences remain available to receipts and programmatic callers.

## Review round 2: ownership, keyboard use and estimates

Disposal unregisters opened-file provenance as well as receipt jobs and cached
reports.

Validate download, Stop check and Check again move focus to the persistent status
line before removing the initiating button. That line has `tabIndex=-1`; later
progress/results retain focus without stealing it from a user who moved away.
Missing jobs can be rebuilt from the receipt's saved Blob and the still-opened
source. Fixed diagnostic/work limits explain why retry cannot complete the same
comparison and suppress Check again. OOM and transient worker failures remain
retryable. Resolved problems have their own disclosure, and every available rule
name is separate secondary text, including built-in rule identifiers.

The cost warning estimates elapsed seconds and **extra renderer memory on top of
the open viewer**, not just WASM allocation. It scales by source/download size:
padded time anchors of 3/5/18 seconds at 52/106/187 MB (interpolating by
file size, then rounding up), 55% of that for a cached original, and
`ceil(1 + MB × 0.04)` GB extra memory. Thus 60 MB says about 4 s / up to ~4 GB,
and 187 MB about 18 s / up to ~9 GB. The 18 s model_1 anchor also reflects earlier
13–20 s runs. These are estimates with headroom, not a hard memory cap or guarantee;
model structure, browser GC and computer load vary.
The three calibration files and measured peaks are recorded in the round-two
evidence README. The earlier observed model_1 renderer peaks of 5.9–7.5 GiB are
included in the allowance. The 3 GiB per-runtime WASM cap does not bound the
renderer, which also holds viewer geometry, JS heaps and source/saved bytes.

To reproduce the three real-file measurements, set `RECEIPT_CALIBRATE=1` alongside
`SLOPIFC_LEDGER_MODEL`, then run the browser command above with
`--grep receipt.validation.time`. Materialize only
`samples/2026_BIMprojects/model_4_arc.ifc` and `model_2_arc.ifc` in addition to
model_1 if necessary. Each file starts in a new browser context. OS lifetime peak
private commit, before/after counters, runtime samples and timings are saved to
`review-round2/model_{1,2,4}_arc-validation.json`.
