# Viewer editing

There is no edit mode and no Edit/Done button. Every loaded model is editable
in place in the inspector, and the viewer keeps one way to save:
**Export IFC…** (Ctrl/Cmd+S, the Changes tab, or the File menu). There is no
separate Download IFC.

The edit UI follows the light viewer tokens: paper, wash, rule, line, faint,
mute, soft and ink, Host Grotesk / Fragment Mono, square controls and one-pixel
borders. Yellow marks selection only; red marks failures only.

## Where editing happens

- **Inspector** (right sheet, P): the selection's Identity, property sets,
  Quantities and Materials. Values are text at rest; Enter or double-click a
  value to open it, Enter applies, Esc reverts. **Find property** (`/`) filters
  by set, name and value. **Add property set** sits at the foot; the header's ⋯
  holds Delete, Replace geometry… and Copy GlobalId.
- **Changes tab** (R): Undo, Redo, the edit state, **Export IFC…**, and the
  ledger of unsaved changes, each with **Revert**. The same tab compares
  revisions through its Before and After pickers.
- **Build** (B, toolbar): authoring tools and the Add product, Import geometry,
  Grids and Levels dialogs. Undo and Redo cover authored steps too.
- **Title block**: a black square on the model name and a count on the Changes
  tab show unsaved changes in every open model.

## Behaviour and decisions

- **The first edit intent opens the model for editing.** Double-click or Enter
  on a value, F2, **Edit common fields**, **Add property set**, **Edit
  geometry**, **Build**, Import geometry…, Replace geometry…, or Export IFC…
  awaits the dedicated parser session's `enterEditing()` once. The value shows
  **Preparing…** in place while it runs; keys typed meanwhile are kept as its
  draft. The owned render snapshot remains revision zero. The edit document
  then lasts until the model is removed or replaced; switching the active model
  keeps it.
- Identity offers Name, Description, Object type (IfcObject), and Tag
  (IfcElement). GlobalId is read-only. Property editing offers scalar
  IfcPropertySingleValue records; complex, reference and geometry attributes are
  not offered. Quantities, materials and classifications remain visible below
  the editable fields, with a reason on every read-only row (hover names it).
  Existing scalar wrapper types are preserved.
- Boolean and logical values use selects; integer input is checked losslessly
  against the signed 64-bit range; real input must be finite. Enum tokens retain
  their existing type. Add-set supports Label, Text, Boolean, Integer and Real.
- The badge describes the shared **selected set**, through occurrence
  relationships and type assignments. The scope preview counts the property's
  current visible users, excluding occurrences with overrides. A scope dialog
  appears only for a shared set and defaults to
  **Only this element**. **All N elements** invokes the existing core
  `shared-definition` helper once on that set, with one selected product for
  validation. Property-record reuse across other sets is invisible: the core
  clones the record for this set, preserving the other sets. There is no global
  scope across every set that reuses a property record. Only-this type edits
  create an occurrence override.
  The core's ownership checks still enforce isolation. Unnamed inherited sets
  retain the core's explicit refusal when an occurrence override cannot shadow
  them by name.
- **Multi-selection edits every selected element in one undo step.** Selecting
  several elements of one model shows **Edit common fields**; once the model is
  open for editing, the inspector lists the fields they share and one edit
  applies to all of them. The limit is 500 elements. A selection that spans
  models cannot be edited together; the inspector says so.
- Removing or replacing a model with unsaved changes asks **Keep model** /
  **Discard and continue**; a model with no unsaved changes closes without
  asking. Open, sample replacement and drag-drop use the same guard.
  Closing/refreshing the page with unsaved changes requests the browser's
  normal leave confirmation.
- Unsaved changes count net IFC records from the core diff relative to the last
  saved export, including undo, redo and divergent history. Values that
  return to their baseline disappear; structural records remain visible even
  when field values are equal. Clearing history retains the saved body handles.
  Black squares compare displayed values with the last saved canonical values,
  including newly added properties; the Model tab marks changed elements the
  same way. Clearing an optional identity field or single value writes omitted
  (`$`), never an empty string. Scalar control templates survive occurrence
  cloning and selection changes, so a cleared Boolean can be restored as a
  Boolean during the session. Equivalent parsed values (such as `2.50` and
  `2.5`) create no transaction.
- The Changes tab's header reads **No changes** before the first save, then
  **Saved HH:MM** with the unsaved count when dirty. Revision numbers are in
  its tooltip. Undo and Redo name the step they act on.
- Ctrl/Cmd+Z and Ctrl/Cmd+Shift+Z use model undo/redo outside dialogs, including
  from a closed field. An **unapplied draft** owns native text undo instead.
  Other text controls (Find element, Find property, add-set inputs,
  contenteditable) always keep native undo. Modal dialogs own their keys and
  trap Tab/Shift+Tab until closed.
- **Export IFC…** (`ExportDialog`, `export-store`, `lib/export-flow`) is
  the only way to save. It submits open drafts and drains all prior commits,
  undo, redo and ledger reverts first, so the exported model matches history.
  Then it runs `validatePreflight` bound to the current revision, so the check
  is already running when the dialog appears.
  A complete delta with no new errors exports directly; new errors need
  **Export with issues**; an unknown or failed check needs the checked
  **Export without a complete check** confirmation, which shows any proven new
  errors. A check of an older revision must be run again or skipped for the
  new one. Counts are exact; previews show at most 50 rows and 160 characters
  per message, and **Export report JSON** keeps everything. The optional
  FILE_NAME review applies `stampHeader` as its own undo entry,
  **File header (FILE_NAME)**, and checks the new revision. Delivery uses the
  M5 pull save in 1 MiB chunks with backpressure. A save-picker file is
  acknowledged (the final chunk accepted) only after it closes. A browser
  download is **Download requested** and keeps its token until **Mark as
  saved** accepts it for the same revision; a newer revision refuses it and
  stays unsaved. A lost acknowledgement is retried on its own, after checking
  whether it already landed. Cancel, write or close failure release the token
  and leave the saved point unchanged. The receipt records name, destination,
  revision, bytes, streamed SHA-256, read-back check, header stamp, time and
  the validation choice; **Copy summary** and **Export JSON** keep it, and the
  Changes tab footer links to the last one. `exportStore.savedPointHook` is
  where named saved points attach.
- Failed writes preserve the typed text and put the error directly below
  the field (`role=alert`, linked with `aria-describedby`) with **Retry** and
  **Revert**. Enter retries; blur does not repeatedly retry a failed write.
  Failed drafts survive selection changes in memory; **Unapplied drafts** in the
  inspector links back to the exact field or discards only that draft. Export
  stops while an unresolved draft remains: the focused Unapplied drafts panel
  says **Resolve or discard N unapplied drafts**. Closing the tab also warns for
  drafts.
- OOM keeps that same draft. **Clear history and apply** appears only after a
  fitting preflight, rechecks before clearing, and retries the edit in one action.
  It clears the undo boundary, not the saved-value baseline. A failed shared edit
  returns to its field. Only the explicit Clear history and apply action may
  reuse scope for that exact failed draft generation. Text changes, Revert,
  Discard and selection changes expire that approval. A new Enter commit of a
  shared value always asks for scope. No automatic history trimming occurs.
- When an edit changes geometry the 3D view may lag the document. The status
  block then says **3D shows revision N** with **Refresh 3D**.

## Keyboard edit loop

From a freshly loaded sample, with no selection: **F2** opens the Model tab's
**Find element**; type `Ground slab`; **Enter** selects the first match and
focuses its Name; **Enter** opens Name with its text selected; type the
replacement name; **Enter** applies.

| Key | Action |
| --- | --- |
| F2, outside text controls | Open the model for editing if needed; focus Name if an element is selected, otherwise Model ▸ Find element |
| F6, once editing | Open the inspector and focus the first editable field, or Model ▸ Find element |
| Enter, in Find element | Select the first match and focus Name |
| Down, in Find element | Focus the first tree row |
| Enter, F2 or double-click, on a closed value | Open it for typing, text selected |
| Enter, in an open field | Apply and close the field |
| Tab / Shift+Tab | Apply on blur and move forward/backward; never disable fields while applying |
| Esc, in an open field | Revert unapplied text and close the field |
| Esc, on a closed field | Return to Model ▸ Find element |
| Ctrl/Cmd+Z / Shift+Z | Model undo/redo, also from a closed field; native undo/redo in an unapplied draft |
| Ctrl/Cmd+S | Submit open drafts, drain the action queue, and open Export IFC… with its check running |
| `/`, outside text controls | Focus the find field of the list in front (Find property in the inspector) |
| Esc, outside controls | One step of the Esc ladder; with nothing else open, clear the selection |

Keyboard edit/selection requests focus after inspection. Pointer selection and
canvas clicks do not request field focus. Scope Apply, Cancel and Escape return
focus to the invoking field. Cancel/Escape keep the typed text as an unapplied
draft, paused until Enter or a text change (ordinary blur does not reopen a
cancelled scope question). Enter accepts **Only this element**. The dialog shows
old → new. Review the first 20 current elements, class counts and names before
choosing a scope. The keyboard-scrollable list resolves at most 20 labels at a
time. **Show in model** isolates those users without editing; **Undo show in
model** or closing the dialog restores the previous visibility settings.
Choosing All changes the submit label to **Apply to N** (localized count),
requiring a separate confirmation of the wider scope. Large cohorts reuse the
inspection's core-resolved visible count; IDs cross the worker boundary only
when explicitly isolating the cohort.

The inspector header uses schema class spelling, with the assigned type name and
storey below the element name. In-field unit suffixes use project units from
IfcUnitAssignment, with explicit property/quantity units taking precedence.
Numeric fields use four significant figures, adding detail from geometric
precision only for lengths in the project length unit. Nonzero values never
round to zero; integers remain lossless. Opening a field shows the full scalar.
Focusing, filtering or blurring an unchanged formatted value never writes the
rounded display value. Quantity snapshots keep an optional full scalar when
their existing compact label has rounded it.

Find property hides rows without unmounting their draft controls; Esc in it
clears the filter. Undo and Redo titles in the Changes tab include Ctrl+Z and
Ctrl+Shift+Z.

Fields keep their logical keys across revisions and occurrence cloning. Refresh
keeps the last inspection visible with a reserved, quiet status line. Field jobs
queue in order; each captures the live revision at dispatch and resolves cloned
property IDs before writing. A later draft typed during a commit remains intact.
Only the applying field has `aria-busy`; other fields remain editable.

Field states are rest, editing, draft, applying, unsaved (black square),
failed and read-only. An implicit commit (Tab, selecting another element, or
clicking empty canvas) shows **Applied Name on #54** in the status block for
2.5 seconds, through a polite live region that stays mounted when the
inspector empties.

## Session and cache integration

The existing package exposed property helpers on `model.edit`, but not through
`IfcModelSession`. This package adds the local/worker bridge:
`setPropertyValues`, `addPropertySet`, `inspectEdit`, `saveBuffered`, `markSaved`
and `releaseSave`. Save acknowledgement and buffer release are also available
on `model.edit`. The public ABI is unchanged. The performance follow-up also
includes a small, regression-tested native reference-scan shortcut, documented
in [the profiling report](EDITING-PERFORMANCE.md).

Operations share the session's existing FIFO. Mutations clear the host cache and
discard the worker/local resolver. Inspection returns owned editor data tagged
with the native revision; stale worker responses and stale UI requests cannot
publish into a newer revision. The viewer opts into Description on live identity
queries; default identity and rich-query output retain their immutable read
contract.

The viewer invalidates assembled properties and geometry-issue identities on
every mutation, refreshes touched identities and entity counts, and updates the
tree, storey, room and grid labels from live identity overrides. Rich queries
remain lazy; mutations do not request every product's properties. The historical
render snapshot remains unchanged. Edit ownership counts are built once per
topology generation from the owned semantic index; proven scalar edits retain
that index. Inspection then visits only the
selected element's sets and scalar values. Export uses lazy field baselines
without inspecting each affected element. Shared edits never expand product
lists or fetch per-product baselines. Long operations retain visible progress.

Shared drafts capture their originating model, revision and cancellation token.
Apply owns busy state before awaiting the constant-size revision preflight;
Cancel invalidates the token, and a late response cannot edit either the old
model or a subsequently selected model. Cancellation stops at native dispatch.

## Review history

The sections below record the M1 and HC2 review rounds. They describe the UI of
that time: a top bar, an edit bar, a Download action, a dark theme and panel
names that the Frame overhaul has since replaced. The decisions about history,
queues, scope and save acknowledgement still hold; the control names and
locations do not. The screenshots under `e2e/screenshots/` are kept as proof of
those rounds and show the earlier UI.

### Review round 1: intent and history ownership

The model's history is the source of truth. One ordered queue owns field commits,
add-set, undo, redo, history clear and export. Export IFC… and Ctrl/Cmd+S
capture mounted drafts before enqueuing their barrier; they also wait for prior
history jobs, including work submitted while an earlier commit was pending.
Barriers drain that work and keep multiple export requests in their
original order. No queued job awaits a barrier behind itself.

Every text change gets a new draft generation. Enter submits that generation and
immediately routes Ctrl/Cmd+Z to model history, queued after the commit. Completion
only clears its own generation, even after selecting away and remounting a field.
A → B → A submits all three intents; only repeated submission of the same
unchanged generation shares a promise. Published scalar values drive clean
inputs while inspection refreshes, so undo cannot leave an obsolete text draft.

Undo/Redo buttons preserve input focus. If an unapplied draft is open, the button
first discards that draft without creating a transaction; click again for model
history. Ctrl/Cmd+Z in text being edited still uses native text undo. Normal blur
applies and briefly shows **Applied Name on #54** in the top-bar polite status, including
after a canvas click deselects the element.
Window blur does not apply (`document.hasFocus()` must be true).

There is no bare E editing shortcut: E remains a camera key, satisfying the
single-character shortcut rule without requiring a preference switch. F2 opens the
model for editing (if needed) only from outside text controls. Typing
elsewhere cancels pending asynchronous focus requests, so late inspection cannot
redirect the rest of a word from Find element into Name.

### Review round 2: feedback after deselection

Implicit commits (Tab, selecting another element, or clicking empty canvas) show
**Applied Name on #54** in the top-bar status for 2.5 seconds. That polite live
region remains present when the properties panel switches to No element selected.
The confirmation is also visible alongside busy feedback if another action is
running. Explicit commits keep their existing per-field announcement.

Discarding the final unapplied draft returns focus to the blocked Export IFC…
button (also after Ctrl/Cmd+S), without replaying that action. A draft
card that was not opened by a blocked action returns focus to an editable field.
Status and discard-dialog copy use **1 unsaved change**, with plural **changes** for
zero or multiple changes.

### Review screenshots

These M1 screenshots show the earlier UI (top bar, edit bar, and light and dark
themes), not the current Frame shell. Playwright captured the real
dedicated-worker flow at **1440 × 900**: the edit bar, active property fields,
shared scope, add-set form, and a mocked native OOM response with fitting clear
preflight. They are kept as review evidence; the current e2e suite does not
regenerate them, and the viewer no longer has a dark theme.

| View | Light | Dark |
| --- | --- | --- |
| Top bar | [light](e2e/screenshots/m1-edit/topbar-light.png) | [dark](e2e/screenshots/m1-edit/topbar-dark.png) |
| Properties | [light](e2e/screenshots/m1-edit/properties-light.png) | [dark](e2e/screenshots/m1-edit/properties-dark.png) |
| Shared set | [light](e2e/screenshots/m1-edit/shared-set-light.png) | [dark](e2e/screenshots/m1-edit/shared-set-dark.png) |
| Add set | [light](e2e/screenshots/m1-edit/add-property-set-light.png) | [dark](e2e/screenshots/m1-edit/add-property-set-dark.png) |
| OOM | [light](e2e/screenshots/m1-edit/oom-light.png) | [dark](e2e/screenshots/m1-edit/oom-dark.png) |

### Review round 3

A successful native mutation is recorded synchronously before any follow-up
inspection, identity query or cache refresh. Revision, undo/redo history, unsaved
count, changed values and new-property baseline markers therefore survive a
metadata read failure. The operation returns success and closes its dialog;
metadata failures show a separate friendly display notice, not an edit-failure
or edit-OOM message. Failed inspection promises are evicted, and the next
selection or Try again performs a fresh read. The panel shares the store's
pending inspection so early publication adds no duplicate worker request.

Only-this edits immediately detach aliases whose set ownership may change.
This keeps a failed follow-up from leaving a private value linked to its former
shared set during a later edit/download. Successful inspection repairs current
bindings and the corresponding history entry.

All post-mutation awaits were audited: commit/undo/redo/history-clear publish
through the same path; add-set markers now publish inside that path; download
keeps dirty state if acknowledgement fails and publishes saved state before
releasing the save token. Cleanup failure cannot revoke an acknowledged save or
leave the store busy. Preflight/core failures still reject without history and
preserve the round-2 shared-draft retry rules.

Local validation: **301 unit tests passed
(one opt-in skip), 34 browser tests passed (six opt-in skips), lint/build and
structural performance gate passed**. Viewer-only changes; no package/core/build
or guard input changed, so the read guard was not rerun. Existing approved
screenshots remain unchanged. No CI, workflows, deployment or merge.

### Review round 2

Both review findings are fixed with viewer-only changes:

- Recoverable shared-draft failures retain the dialog-owned operation token while
  its model and revision remain valid. Correcting the scope or clearing history
  after fitting OOM preflight can retry Apply in the same dialog. Success,
  cancellation, model changes and revision changes still invalidate the attempt.
  One-shot field operations consume their tokens on failure.
- Property edits capture the primary element's authoritative post-commit
  inspection before releasing busy state, then reuse it in the panel. Undo/redo
  restore the before/after set links alongside field values, including when that
  element is unselected. Shared baseline keys identify the set and logical
  property name, so core scalar-record cloning does not break the link. Download
  retains its constant-size save request with no per-element inspections.

Committed regressions cover native unnamed-type override refusal followed by a
successful All-N retry, shared OOM/history-clear/retry, cancellation and model /
revision invalidation after failure, and the two-column override-undo-shared-save
marker reproduction (including redo and changing back to the original value).
Viewer lint/build/structural gate, 292 unit tests (one opt-in skip), 32 browser
tests (six opt-in skips), and all 652 WASM tests passed locally with
`SLOPIFC_LFS_OBJECTS` set. No package or native source changed this round; the
read guard was not rerun. Approved layouts/screenshots remain unchanged. No CI,
workflow edits, deployment or merge.

### Review round 1

All nine review findings are addressed. Add-set names
are checked against occurrence sets before dispatch; input changes clear stale
errors and native error codes receive friendly messages. Native dialogs retain
their own undo/redo keyboard handling. Geometry-notice memoization takes an
immutable revision so an already-open notice follows rename, undo and redo.

### Corrected model_1 interaction timings

The earlier 3.6–11.1-second figures included Playwright pre-click actionability
waits, typing and scope selection. They are retained as historical automation
workflow evidence and are **not interaction latency**. The corrected probe starts
at the real DOM click and stops when the native revision, field and dialog settle.

| Operation | Click-to-settled |
| --- | ---: |
| Enter editing | 431 ms |
| Single-element edit | 1,380 ms |
| Shared-definition edit | 948 ms |
| Undo scalar clone / shared edit | 124 / 132 ms |
| Redo | 60 ms |
| Download through save acknowledgement | 99 ms |

The owner accepts approximately 1.5 seconds for single-element editing in M1.
The original 1.0-second objective remains a **known gap**. The native helper
accounts for about 1.30 seconds in the sampled first-edit profile, while semantic
rebuilding is eliminated and inspection is about 2 ms. Retained core discovery
is a separate core PR; M1 does not introduce that retained native index.

Most-shared set: **Other #29010**, **17,747 live users**, selected product #28554,
property **Family Name**. Shared scope still means one helper call on this set.
Download split: native save 26.1 ms, owned-byte copy 19.5 ms, Blob 32.7 ms.

[Full profile, decisions and reproduction](EDITING-PERFORMANCE.md) ·
[Raw click timings](m1-edit-interactive-timings.json) ·
[Compact main/worker profile](m1-edit-performance-profile.json).
Profiling is opt-in; no normal viewer flow enables it.

### Local validation

- Viewer lint, 301 passing unit tests (one opt-in skip), TypeScript / production
  build, and structural performance gate.
- Full browser suite: real-worker editing, cancellation on the same model and
  across model switches, set-only scope, first-click draft flushing, omitted
  values verified by reopening the download, parsed no-ops, duplicate validation,
  removal/open/drop confirmation, native-dialog keyboard handling, stale names,
  shared-request size and zero download inspections, plus existing viewer tests.
  The full suite passed 34 tests with six opt-in skips. Previously approved light/dark
  screenshots are retained; this update changes no control layout.
- Full WASM package check: 652 tests, typecheck/build, 257-entry pack validation
  and packed viewer/converter/benchmark consumers passed (31/3/1 resolutions).
  Existing optional Three peer declarations remain partially verified. No
  ABI changes. The reference-allocation scan has a small, regression-tested
  skip for bodies with no possible reference.
- Native tests: 1,420 passed, including differential reference-reservation coverage.
- A fresh local read guard covers the package and native scan changes. The
  original Milestone 1 evidence below remains historical; review-round evidence
  records the new merged candidate separately.

No CI, workflow edits, deployment, merge, main-plan changes or guard-tooling
changes are part of this package. Visuals were approved by the owner. The retained core-discovery design is
explicitly deferred to a separate core PR.

### Accepted performance follow-up read guard

**PER-PR: PASS / M1-EXIT: PASS**, zero overrides. Fresh foreground protocol and
required summary both exited 0. Guarded candidate:
`e2be6b5234fca08c9b9ccef99764ccdc2d870b47`; merged base:
`fe5935c9ec03fc391e6b01f44fa125a37dca0335`. Final timing/evidence/doc changes
retain identical package and native source inputs. Total elapsed: **784.601 s**.
Exact checks passed 17 small fixtures and both large models. CLI fuel passed
four fixtures / 37 workloads / 1,802 processes. Dynamic fuel passed 23 fixtures /
27,327 stores / 46 exhaustion cases; all 27 rejection controls passed. The edited
oracle passed. The harness is pinned to the merged base, using Zig 0.17.1 and
the requested Wasmtime 50.0.1 executable. No override or guard-tooling edit.

[Summary, commands and all shared-code coverage warnings](m1-edit-performance-read-guard.txt) ·
[Artifact provenance, paired timings and controls](m1-edit-performance-read-guard.json).
Shared-code ungated coverage warnings for `overlay.zig` are disclosed in the
summary and PR description. Timing remains advisory, with uncontrolled machine
activity. Recorded flags:

- read-small / open: unresolved-control-flag; estimated MDE 23.10%; calibrated=False.
- read-small / aggregate: unresolved-control-flag; estimated MDE 29.11%; calibrated=False.
- read-small / session_open: unresolved-control-flag; estimated MDE 43.13%; calibrated=False.
- read-small / element: unresolved-control-flag; estimated MDE 30.10%; calibrated=False.
- read-small-65537 / open: unresolved-control-flag; estimated MDE 17.44%; calibrated=False.
- read-small-65537 / session_open: unconfirmed-positive-flag; estimated MDE 19.24%; calibrated=True.

### Review round 1 read guard (historical)

**PER-PR: PASS / M1-EXIT: PASS**, zero overrides. A fresh foreground run and its
required `--summary` both passed. Guarded candidate: `eb9b6466db5b89a3a42fe819fbc4ae1670149d7a`;
merged base: `fe5935c9ec03fc391e6b01f44fa125a37dca0335`. The final evidence commit changes
only documentation/evidence; package and Zig source inputs match this candidate.

```text
LOCAL READ GUARD: pre-merge M1 -> ifc-write-edit
prepare: PASS; wall=339.728s
exact: PASS; wall=84.289s
fuel-cli: PASS; wall=1332.051s
fuel-dynamic: PASS; wall=357.508s
edited: PASS; wall=1.760s
timing: ADVISORY; wall=12.329s
CLI fixtures: read-small, read-small-65537, prepared, id_order-105
CLI processes: 1802; dynamic stores: 27327
Dynamic controls: 27; all rejected=True
Overrides: 0; printed and recorded
Total local elapsed: 1671.783s (post-prepare commands run concurrently)
PER-PR: PASS / M1-EXIT: PASS
```

[Summary and commands](m1-edit-review-round1-read-guard.txt) ·
[Compact provenance, paired samples and controls](m1-edit-review-round1-read-guard.json).
The previous interrupted directory is archived locally; this run started with a
fresh `.build/read-guard`. No guard tooling or allowance was modified.

Timing is advisory, with uncontrolled concurrent activity. These flags do not
establish a read-speed regression or improvement:

- read-small / open: unresolved-control-flag; estimated MDE 13.63%; calibrated=False.
- read-small / session_open: unresolved-control-flag; estimated MDE 7.98%; calibrated=False.
- read-small / session_prepare: unresolved-control-flag; estimated MDE 841.17%; calibrated=False.
- read-small / element: unresolved-control-flag; estimated MDE 22.26%; calibrated=False.
- read-small-65537 / open: unresolved-control-flag; estimated MDE 16.14%; calibrated=False.
- read-small-65537 / session_open: unresolved-control-flag; estimated MDE 14.51%; calibrated=False.

### Initial implementation read guard (historical)

**PER-PR: PASS / M1-EXIT: PASS**, zero overrides. Guarded package implementation:
`8159e9d769931a25538aba74be91e57dd0800826`; merge-base:
`35712a845e512273c6239fe0e9cda4fce598c098`. Later changes affect only viewer
controls/tests and this evidence; WASM package and Zig source inputs match the
guarded commit. The fresh local protocol and its required summary both passed
with Zig 0.17.1 and the requested Wasmtime 50.0.1 executable.

The exact comparator passed 17 small/prepared fixtures and both large models.
CLI fuel passed four fixtures / 37 workloads / 1,802 fresh processes; dynamic
fuel passed 23 fixtures / 27,327 stores and all 27 rejection controls. The edited
oracle passed. Total local wall time was 2,465.980 seconds. No guard override or
allowance was changed.

[Compact source/artifact provenance, paired timings and control evidence](m1-edit-read-guard.json).
Timing remains advisory, and concurrent machine activity was uncontrolled. The
compact JSON retains all paired times and statistics, omitting repeated exact
payloads from timing samples. The original raw outputs remain in
`.build/read-guard`. Reported timing flags:

- read-small / open: unresolved-control-flag; estimated MDE 17.10%; calibrated=False.
- read-small / session_open: unresolved-control-flag; estimated MDE 15.10%; calibrated=False.
- read-small / session_prepare: unresolved-control-flag; estimated MDE 26.89%; calibrated=False.
- read-small / element: unresolved-control-flag; estimated MDE 54.60%; calibrated=False.
- read-small-65537 / cli: unconfirmed-positive-flag; estimated MDE 35.29%; calibrated=True.
- read-small-65537 / session_open: unconfirmed-positive-flag; estimated MDE 21.11%; calibrated=True.
- read-small-65537 / session_prepare: unconfirmed-positive-flag; estimated MDE 8.10%; calibrated=True.

These representative, noisy samples do not establish a universal read-speed
claim. No blocking M1 design questions remain; visuals were approved by the owner. Retained core discovery is deferred.

### HC2-C review round 1

Context refreshes are revision guarded and keyed by the current set/property
IDs. Cloned explicit units stay explicit; derived units and currencies are
resolved in IFC2X3 and IFC4. Identity-only revisions reuse validated context
payloads, the unit lookup is indexed once, and read-only sections are memoised.
Common scalar types live in tooltips; unusual types may appear beside the label.
The schema presentation tables are generated with
`bun packages/wasm/scripts/generate-presentation.mjs` from the checked-in EXPRESS
files, rather than maintaining a hand-written class/measure list.

View mode has one editing hint per panel. Read-only groups explain their reason
once, hide when empty, and wrap textual values. On phones, Show in model keeps
the isolation active while collapsing the dialog to a bottom bar. The bar stays
modal like the desktop dialog, so the palette, tools and Reset view cannot run
under it and its undo always meets the view it left (#543).
Back to scope restores the form; Cancel restores the prior view and keeps the
draft. The dialog is portalled so collapsing a drawer cannot hide scope review.
Round 2 screenshots and measurements live in `e2e/screenshots/hc2-context/round2/`.
Its README and `validation.json` include both initial failures and corrected
reruns. The interleaved rename gate passes all six runs: pooled median 74.40 ms
versus base 70.35 ms; head frame/driver maxima 162.30 / 252.18 ms. Scope open
and first-page readiness maxima are 48.20 / 91.10 ms. The ledger repeat passes
at 16.50 ms maximum; the initial 27.70 ms outlier run is retained as evidence.

### HC2-C review round 2

Merged HC2-A (`7597bdc2`) and rebuilt WASM before validation. View and edit now
share decimal-string formatting with at least four significant figures and
every integer place retained. Finite upper bounds stay finite. Scalar kinds
are keyed by schema release, including CountMeasure's NUMBER/INTEGER split.
Project and explicit unit symbols agree in both views; named units use readable
symbols such as `ft` and `°` with raw-name fallback.

Common type labels are tooltip-only. LOGICAL, ENUM and unitless measures retain
useful inline labels. Focus rings include the unit suffix. Phone scope preview
frames the cohort, temporarily hides Geometry notices, and restores the camera
on Back/Cancel without changing the notice layout used by HC2-B.

Current evidence is in `e2e/screenshots/hc2-context/round3/`: 20 changed PNGs,
22 clean axe states, 786 SDK / 372 viewer unit tests, and 115 production e2e
tests passing. Rename frame/driver maxima are 119.60 / 190.54 ms; scope open
and first-page maxima are 30.40 / 78.70 ms; ledger maximum is 15.50 ms.

### HC2-C final merge with HC2-B

Merged `76073f7b` while retaining B's pipeline/warmup, source/ID section keys,
logical focus restoration, compact drawers and general notice rules. C's
context, scope dialog and preview-only rules remain layered on top. Cancel
after a phone resize returns to the invoking field; Back focuses the isolation
toggle. View values attach angular symbols directly and ellipsize long tokens
with full tooltips.

Current evidence is in `e2e/screenshots/hc2-context/round4/`: 790 SDK and 387
viewer unit tests pass, including 960 delayed/reordered transport operations
with zero mismatches. Production e2e passes 121 cases (nine opt-in skips).
Both themes and widths pass 22 recorded axe states. Rename frame/driver maxima
are 76.00 / 145.54 ms. The identical ledger gate passes on both merged base
and head: maximum combined cost 14.80 / 12.50 ms respectively, 25 samples each.
