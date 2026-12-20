# SlopIfc for Grasshopper

`0.1.0-beta.2` brings native IFC reading, immutable editing, semantic diffing,
Rhino/parametric BIM authoring, schema validation, IDS 1.0 checking and BVH
clash detection to Grasshopper 1 in **Rhino 8.21+ running .NET 8**. The Windows
x64 host is tested. Mac native assets can be packaged; the Mac Grasshopper host
has not been validated. Rhino's legacy .NET Framework runtime cannot load
SlopIfc.

## Install

Run `PackageManager` in Rhino, enable prerelease packages, search for `slopifc`
and restart Rhino after installing. The **SlopIfc** tab contains **1 Model**,
**2 Select**, **3 Data**, **4 Create**, **5 Edit**, **6 Geometry** and **7 Display**.

The package's `misc` folder contains 12 annotated `.ghx` definitions,
`planar-opening.ifc` and the two drops IFC Diff's example compares. Definitions
that open a file have a blank Path: right-click **Open IFC → Choose IFC file…**,
or wire a File Path parameter. For a first run, choose
`misc/planar-opening.ifc`; no developer machine path is saved in the examples.
In the repository the same sample is `examples/grasshopper/demo.ifc.txt`; select
**All files** in the file chooser to open it.

For a manual installation, keep `SlopIfc.Grasshopper.gha`, `SlopIfc.Rhino.dll`,
`SlopIfc.dll` and `runtimes/` together in a Grasshopper library folder. Rhino
provides RhinoCommon, Grasshopper and GH_IO; exclude these from the copied folder.

## A five-minute quick start

1. Open `misc/explore-model.ghx` and choose the bundled sample on **Open IFC**.
   Put its **Info** output in a Panel to see schema, products, units and storeys.
2. Read **Spatial Tree → Paths**. The sample has Level 1 and Level 2. The storey
   Panel feeding **Select Elements → Storeys** starts at `Level 1`; it selects
   two walls and one slab. On your own model, edit that Panel to an actual name.
3. Right-click **Element Inspector → Next element / Previous element**. Its
   Report Panel follows the inspected element, and **Element → IFC Preview →
   Highlight** keeps that element highlighted in the viewport. Leave Index
   unwired to use the menu; a wired zero-based Index controls it instead.
4. **Geometry → Elements + Meshes** feeds **IFC Preview → Elements + Meshes**.
   Geometry's ordinary preview is hidden to prevent double drawing. Preview's
   **Color by → Storey** menu is already set in this definition.
5. Change the storey or choose Types in Select Elements' searchable checklist.
   Wait for the component message bars to finish; use **Zoom Extents** in Rhino
   if the result is outside the current view. Read Geometry's **Summary** for
   skipped or partial products before relying on completeness.

To build from an empty canvas, wire **Open IFC → Model → Select Elements →
Elements → Geometry → Elements + Meshes → IFC Preview**. Geometry can obtain
the model from its Elements; its Model input is optional in that case.

## How do I…

### Explore a consultant model by storey

Use `explore-model.ghx`. Spatial Tree mirrors Project/Site/Building/Storey and
optionally Space. Feed storey names, or storey Elements from its Nodes tree, to
Select Elements' Storeys input. Nodes includes other spatial kinds too: select
the storey branches before wiring them. Types accepts IFC names or Common
families such as `Walls`, `Slabs` or `MEP`; no Types selects products except
openings and virtual elements. Storey-filtered broad selections omit spatial
elements unless explicitly requested, for example `Spaces`.

Use **Element Info** for aligned names, IDs, storeys and type objects. Use
**Element Properties** for every property/quantity/material row, or Inspector
for a single readable report. Inspector's Element output drives Highlight.
**Find Element** accepts GlobalId text or IFC Elements on **GlobalIds**, and
decimal Express ID text (optional `#`) on **Express IDs**. To carry a
selection across revisions, wire the old selection to **GlobalIds** and the
new model to **Model**. Lookup is model-specific and GlobalIds are case-sensitive.
Null, invalid, missing and ambiguous IDs leave an aligned null. Each warning
names the input, original branch path and one-based item index within that branch.
Find Element accepts any GlobalId indexed by the file, including nonstandard
22-byte values. A duplicate GlobalId warning lists every
matching Express ID. Use **Express IDs** to select a specific match in that file.

### Find walls with a missing FireRating

Use `qa-missing-property.ghx`:

1. Select `Walls`. Feed the same selection to **Property Value**, **Filter
   Elements**, **Geometry → Elements** and **IFC Preview → Value elements**.
2. Set Property Value's Keys and Filter's Key to `Pset_WallCommon.FireRating`.
   Set Filter's Condition to `missing`. Filter resolves the key itself; it
   accepts Elements, not Property Value's Values.
3. Wire Property Value's **Values → Preview → Values**, Geometry's **Elements
   + Meshes → Preview**, and **Filter → Matched → Preview → Highlight**.
4. Choose Preview's **Color by → Values** and set **Ghost others = True**.
   Null values are red by default; matched elements stay visible and other
   displayed elements turn transparent grey. With no visible highlights,
   Preview draws normally. Use **List Length** on Matched for the missing count
   and Select Elements' Count for the total. Legend counts count mesh instances.

The sample has **1 missing / 3 walls**: #120 has no FireRating, while the other
walls have `60min` and `90min`. Missing also includes authored null/UNKNOWN and
conflicts, so inspect **Found + Source** to distinguish them. To check wrong
values, use conditions such as `≠ 60min`, `contains min`, `> 3.5`, `between 2 4`
or `= true`. Inline operands override Value; `between` includes both endpoints.
Null/conflicting values match only `missing`, including for `≠` and `exists`.
Incompatible comparison types never match.

### Bring walls and slabs into a design, then bake

Use `design-context.ghx`. Select **Walls + Slabs**, with the chosen Storeys
Panel, and send Elements to Geometry. Meshes use the active Rhino document's
physical units and preserve IFC Z-up. With **Coordinate to origin** enabled
(the default), meshes sit near the origin. For downstream design in the model's
original placement, use GH **Transform** with **Meshes + World from model**.
The example's hidden **World meshes** parameter carries that result.

For **IFC Bake**, wire the original Geometry **Elements + Meshes**, optional
Breps/Colors, and **World from model**. Connect a GH **Button** to Bake. Wait
for **Ready**, then press it. Apply World exactly once: the already transformed
World meshes must not be baked with World again. The sample's original location
is around (100, 200) metres, so the transform is observable.

Choose Geometry's **Mode = 1 (Best-effort Breps)** to reconstruct analytic source
Breps, then fall back to merged planar mesh regions, then meshes. Mode 0
(**Meshes**) remains the default. Meshes are always retained. The appended
**Brep status** output aligns with Elements/Meshes/Breps/Colors, including null
Brep slots, duplicate elements and empty branches. Status starts with `exact`,
`exact+booleans`, `planar` or `mesh`, with fallback reasons; Summary and the
component message report method counts. Existing output positions keep their
meanings; Mode replaces NURBS and Brep budget is appended.

Source conversion supports extrusions and feasible tapers, parameterized and
arbitrary/voided profiles, exact lines/arcs/conics, mapped leaves, faceted Breps/void shells,
polygonal/triangulated faces and shell/face-based surface models of planar
poly-loop faces. B2 adds nested clipping/CSG (difference, union, intersection),
planar and polygonally bounded half-spaces, CSG primitives, full/partial true
revolutions, hollow swept disks with parameter trimming and mitred line/arc
paths, and straight/circular sweeps with provable fixed or planar reference frames. Varying
revolution tapers, polygonal-pipe fillets, elliptic pipe rails and varying
reference frames fall back with a reason. Unsupported or malformed source falls
back explicitly. It only reconstructs meshes emitted by native preparation. Supported openings are cut
with Rhino booleans; failed cuts fall back to the native already-cut mesh.
Every exact result must be valid and agree in bounds and closed state. Solids
must be outward and agree in volume within max(1%, tolerance × surface area);
open results must agree in area. These are sanity checks, not proof of equal
shape or topology. See the [design](../../../docs/plans/grasshopper-breps.md).

**Brep budget** defaults to 30 seconds; source booleans and openings share a
two-second per-element budget. On expiry, `mesh (budget)` and a warning count the remaining meshes.
Right-click **Continue Brep conversion** to give them another budget. A model
session cache reuses completed results across solves and overlapping selections,
including origin shifts. It retains up to 256 MiB/20,000 compressed entries and
clears with the session. Source/instance identity, native witness, units,
tolerance and opening options determine reuse; changes or eviction may require
rebuilding. Returned geometry has independent ownership. Conversion remains on
the existing serial worker under the model lease. Native calls cannot be
interrupted mid-call, so deadlines are cooperative. Regenerated examples use
the new saved sockets; replace Geometry in older definitions.

For a focused bake workflow, use `bake-by-storey.ghx`. Its default layers are
`IFC::{Storey}::{Type}` and object names are `{Name}`. Templates also support
`{Building}`, `{TypeName}`, `{Material}` and `{Key:Pset.Prop}`. `::` creates
nested layers; token values are sanitized and missing values become `(none)`
(Rhino may escape that name). Existing layers retain their appearance.

Every bake writes `IFC.GlobalId`, `IFC.ExpressId`, `IFC.IfcType` and `IFC.Storey`
UserText. **Properties** empty/`false` means identity only; `*`/`true` adds all
property, quantity and material rows. Supply keys/wildcards such as
`Pset_WallCommon.*`, `Qto_*.NetVolume` or `FireRating` for a smaller set, or use
**Choose bake properties**. Separate entries with list items, lines, commas or
semicolons. Property UserText includes readable units and provenance suffixes
when multiple assignments need separate keys; `IFC.BakeIssues` records conflicts.

**Color source → Material** uses Geometry's IFC diffuse color/opacity; **Layer**
uses layer appearance; **Preview colors** requires an exact per-slot Colors
tree. Preview's Legend colors are category summaries and cannot supply it.
Valid Breps take precedence over meshes in the same slot. Each multi-mesh
element becomes one Rhino group. Re-baking replaces objects tracked by this
component unless **Keep previous bakes** is on; **Delete baked objects** removes
its tracked objects. Each bake is one Rhino undo record. Opening an example
never bakes. Ordinary GH Bake on Geometry/Preview also restores World placement
and identity attributes; IFC Bake provides templates and replacement tracking.

### Make a per-storey quantity schedule

Use `quantities-schedule.ghx`: **Select Walls → Group Elements (By = Storey) →
Property Value (Keys = Qto_WallBaseQuantities.NetSideArea) → Mass Addition**.
Keep branches intact. Group's Labels, Counts and numeric sums share `{i}` paths.
The sample gives **Level 1: 2 walls, 22 m²; Level 2: 1 wall, 8 m²**. Panels show
the labels, counts, authored quantities, units, Found mask and branch totals.

Use the key picker to find the exact quantity key in your file: other files
may use a different set name or omit it. Check **Found**, **Source** and every
unit before accepting the schedule. Missing values are not zero quantities;
GH's arithmetic can omit nulls, giving an incomplete total. Property Value
does not convert units, so normalize mixed units before summing. Group by Type,
Material, TypeName or another key for different schedules. No CSV exporter is
included; the output is a GH tree you can use downstream.

## Concepts

### IFC Element and model lifetime

An **IFC Element** carries a model session, Express ID, concrete IFC type,
Name and GlobalId when authored. Its display label is `IfcWall #20 "Wall"`.
Standard Text parameters display that label. Get the ID from **Element Info →
GlobalId** or explicitly cast the element to Text in code. Find Element reads
the captured GlobalId directly, even after the originating model reloads. Use
**Element Info → Express ID** for the file-specific Express ID. Open IFC owns the
session.
Duplicating a Model/Element shares it. Reloading, changing the file, removing
Open IFC or unloading/closing the GH document invalidates old references.
Saved definitions contain settings and paths, never native handles.

Reload acts on a false-to-true transition. Open IFC also checks file size and
last-write time when it solves; there is no background file watcher.

Right-click **Open IFC → Mode**: **Full** (the default, also for older saved
definitions) prepares geometry and reads data. **Data only** parses the file
once into the frozen edit base, with no geometry: every data, edit, write and
diff component works on one parsed copy, while Geometry and IFC Analytic say
the model is Data only and Model Info skips georeferencing. IFC Diff suggests
Data only when it compares two Full models over 200 MB.

#### Migrating older definitions

Replace the legacy **Open IFC** with a new **Open IFC**. Reconnect **Path**,
**Reload**, **Model** and **Info**. Wire **Model** into **Model Info** and move the
seven former metadata wires there. **Counts** and **Entities** now emit
Grasshopper integers. The old component shows this migration error when the
definition solves. **Source** reports the path and SHA-256; the fingerprint is
computed in the background on first request. If the file changes before that
first request, reload **Open IFC** to obtain a fingerprint.

### Keys, typed values, units and provenance

Keys include direct attributes (`Name`, `Tag`, `Description`, `PredefinedType`),
qualified properties (`Pset_WallCommon.FireRating`), quantities
(`Qto_WallBaseQuantities.NetSideArea`), and `Type`, `TypeName`, `Storey`,
`Material`. A bare property name searches sets; matches in multiple sets
report ambiguity with qualified candidates. Prefer qualified keys.

Property Value's searchable picker lists qualified keys and coverage on the
incoming selection. It computes coverage lazily on a worker; **Computing keys…**
is temporary. A wire to Keys overrides menu choices. **Include type** defaults
to true: occurrence values take display precedence, while Source and a remark
identify differing type values. Element Properties retains separate assignments.

Reals become GH Numbers, int32 values Integers, booleans Booleans and strings/
enums Text. Wider integers stay exact Text. Missing data yields null with
Found=false. Authored UNKNOWN yields null with Found=true and a Source note.
Conflicting assignments yield null with Found=true, candidates in Source and
a warning. Units are readable authored symbols such as `mm` or `m²`; standard
measure types can resolve project units, labelled in Source. Unresolved units
remain empty with a note. Extraction status describes the read, not IFC validity.

Values are shown as authored. Right-click Property Value → **Display units**
converts length, area, volume and angle values to the Rhino document's units
(**Document units**) or metres (**SI**), angles to degrees; Source then ends
with `(converted from <unit>)`. Other and unresolved units are never
converted. Symbols are case-sensitive (`Mm` is a megametre), names such as
`FOOT` are not. A document unit Display units cannot show keeps authored
units with a warning. Switching modes never re-reads the model.

### Trees, alignment and Value elements

Element Info and single-key Property Value preserve input paths and every slot,
including nulls. Multiple keys append a zero-based key index to each input path.
Element Properties appends an element index and emits all rows per element.
Inspector flattens the input in branch order, chooses Index and bounds its report
to 2,048 rows; use Element Properties for all rows. Attributes is advanced raw
EXPRESS access: it flattens branches and supports attribute/child indices.

Geometry appends an element index to each input path and repeats the Element
for every mesh in that branch. Elements/Meshes/Breps/Colors align item for item.
With Elements wired, products without geometry keep empty branches; a connected
empty selection selects none. Model-only geometry emits products with geometry.
Preserve these trees together when filtering or baking.

**Value elements** is the selection that produced Preview's Values. Wire it for
property coloring: Preview matches values to meshes by model session + Express
ID, so geometry-less elements or repeated mesh instances cannot shift colors.
Use one property key, with input-aligned paths/items or a flat selection-aligned
list. Select one key branch and restore the input paths (or flatten it) before
using a multi-key result. Conflicting duplicate values warn and use Missing.
Without Value elements, Values must align with Geometry's branches/meshes or
distinct displayed elements in first-seen order.

Real Numbers use a gradient; Integers, Text and Booleans use categorical colors.
Null/nonfinite values are Missing (red by default). Storey colors use storey
identity; colliding names get ` #id`. Preview's full output legend can be larger
than its bounded viewport legend. **Show viewport legend** toggles that drawing.

### Editing: edits are data

Set Attribute, Set Property, Remove Property Set and Delete Elements build
**IFC Edit** values. They never touch a model: an edit is an operation, a target, a key and a value, and it can be
internalised in an IFC Edit parameter and saved with the definition (as edit
list v1). Apply Edits applies the whole list to the opened file in the
background and returns a new read-only model. Open IFC's model and every
reader wired to it are unchanged; wire readers to Apply's Model to see the
edits.

- **Targets.** An element carries its GlobalId and, within its own file, its
  Express ID bound to the file's SHA-256, so edits pick the right one of two
  elements that share a GlobalId. Edits built on one drop apply to a later
  drop by GlobalId, whatever its Express IDs. A GlobalId given as text that
  names two elements is refused with both Express IDs.
- **Input order does not matter.** Two different values for one cell in one
  Apply are both refused as a conflict. To override, chain a second Apply:
  Apply → Apply applies the downstream list to the upstream result, exactly
  as if that result were exported, reopened and edited (it replays every
  upstream list from the original file, one at a time). A shared edit
  downstream covers the set's users as they stand after the upstream edits,
  so an element an upstream edit split off keeps its own value. One Apply per
  branch of a definition is cheapest.
- **Scope.** By default Set Property splits a set other elements share, so only
  the named elements change. The menu's shared option changes the shared
  definition for every user. A missing property or set is created. An
  existing property keeps its IFC type. With the default scope, a missing
  standard Pset property (Pset_WallCommon and the other common element sets)
  gets its template's type. With the shared scope, each element keeps the type
  it reads now, and an element without the property gets the value's default
  type (IfcLabel for text). Wire Type to choose one.
- **Values** are written as given, in the model's project units. There is no
  Rhino unit conversion. Quantities (`Qto_*`) are not editable yet.
- **Remove Property Set** removes an element's own set by name. A set other
  elements share stays with them, and an IFC4 relationship that holds several
  sets keeps the others. Removing a set the element does not have reports
  `unchanged`. A set the element only inherits from its type is refused
  (`inherited set`): remove it from the type instead, which removes it for
  every occurrence of that type. Removing one property of a set is not
  available yet.
- **Delete Elements** deletes products together with their relationship
  memberships, placement, geometry and the property sets only they hold. The
  elements of one Apply are deleted together, so a wall and the door in its
  opening can go in one list. A delete another record still needs is
  refused, and Report names that record: `refused: not editable: referenced
  by #90 IFCPROPERTYSINGLEVALUE · #13`. Deleted elements are not in Apply's
  Changed output, and a later Apply cannot target them (`unresolved
  target`). Type objects are not products and cannot be deleted yet.
- **Refused edits.** By default one refused edit means no model; Report says
  why, one line per input edit on the Edits paths. The menu's skip option
  applies the rest with a warning.
- **New GlobalIds** of created sets, relationships and split copies derive from
  a seed stored in Apply Edits, so a definition writes the same bytes in any
  session. Copy and paste keep the seed; Reset seed draws a new one. A chain
  uses its most upstream Apply's seed.
- **Derive edits from the opened model**, not from Apply's output. A value
  computed from the edited model (a rename that appends a suffix) changes
  again every time it is re-applied.
- Apply can edit schema-defined entities in files that also contain extension
  types. Extension records remain read-only and keep their original STEP
  bytes and references.
- Geometry on an edited model is the original file's geometry, without the
  products the edits deleted. When an edit touched a geometry-affecting
  record (a storey elevation, a delete), Geometry, Model Info and Apply say
  so: deleting an opening element, for example, still shows its wall voided.

**Alignment for edit components.** Edit components align on trees, not on
Grasshopper's longest list. Inputs with more than one branch must have the
same paths; branch P of one input is matched with branch P of the others. An
input with one branch is broadcast to every branch. Within a branch, Elements
has n items and Key, Value and Type each have one item (broadcast) or n. Any
other shape is an error naming the input and both counts. A flat Elements
list therefore broadcasts to grafted Key and Value branches, one branch of
edits per key. Rows with a null element or value are skipped and counted:
they are not edits.

### Writing: Write IFC

Write IFC writes one model to a file when you press its **WRITE** bar, or
choose Write now in its menu. Nothing else writes: not opening or loading a
definition, pasting, placing, recomputing, undo or redo, a toggle upstream,
or enable and disable. There is no Boolean trigger input.

- **The press** writes the model and Path of the last completed solve. If an
  Apply upstream is still working, or its result is not yet published, the
  press writes nothing: `Not written: model pending`. With no valid model it
  writes nothing (`Not written: no valid model`), and a model that arrives
  later does not write. A press while writing is ignored: `Write in
  progress`. Cancel write, closing the document or removing the component
  stops the write before it installs; once it installs, Write IFC reports
  what happened.
- **What it writes.** A temporary file beside the destination, then M5's
  per-destination slot and an atomic install. File, Bytes and Digest
  (SHA-256) describe the installed file; Summary says what was written and
  which guard applied. Nothing is acknowledged or marked saved: the edited
  model keeps no saved state. A model with no edits writes bytes identical
  to its source file. The written file reopens with the reported digest.
- **Path.** A relative path resolves against the saved definition's folder,
  never Rhino's working directory; in an unsaved definition, give an absolute
  path. The path is checked as you typed it: a name ending in a dot or a
  space, `.` or `..`, a character a file name cannot hold (a stream such as
  `a.ifc::$DATA`, `*`, NUL), a device name (`NUL`, `COM1.ifc`), `\\?\`
  and `\\.\` prefixes, and drive- or root-relative forms (`C:a.ifc`,
  `\a.ifc`) give `Not written: invalid destination path`, and nothing is
  created.
- **`Stale`** means the model has changed since the last write: its content
  is neither the content that was written nor the installed file.
- **The destination is bound at the press.** The press resolves the file's
  identity (its folder's file ID and the file name, so short names, case,
  relative paths, junctions and SUBST drives are one destination). If the
  destination changes between the press and the install, nothing is written
  and the message is `Not written: destination changed`. That covers a
  retargeted junction, a file created where none was, and a file another
  program replaced. The existing file is kept.
- **Source files.** A destination that is the source of any Open IFC in the
  document is refused (`Not written: destination is a source file`) unless
  **Allow overwriting a source file** is on in the menu. With it on, the
  file must still hold exactly the bytes Open IFC read when the write
  installs. Otherwise nothing is written: `Not written: source changed on
  disk` (a newer drop was saved over it, it was deleted, two Open IFCs hold
  it at different contents, or another in-place write from the same model
  installed first). Reload Open IFC and press again.
- **What the source guard does not protect.** Another program that replaces
  the file after the check and before the rename is not detected.
- **Weak identity.** On file systems without stable file IDs (FAT, exFAT,
  some network and mapped drives), two spellings of one file can look like
  different files, so the guard cannot prove a destination is not a source.
  An existing destination there is refused unless the option is on. With
  it on, the write is unguarded and Summary says `weak destination
  identity: source guard not applied`.
- **After an in-place write** Open IFC reloads the file: it shows no model
  for one solution, waits for the previous file's models to be released
  (`Reloading`), then opens the new file, so two copies of a large model
  never coexist. Edits that were written re-apply as unchanged, and Write
  IFC is not Stale.
- **What is written never comes from the disk again.** Open IFC reads the
  file once, through one handle, and keeps its SHA-256 and identity from
  that same read. The handle is released once the file is parsed, so Open
  IFC locks the file against writes only while it loads. An Apply result
  writes its edited model, and an opened model writes the bytes Open IFC
  read. Apply Edits, IFC Diff and Write IFC share one edit base attached to
  the bytes Open IFC already holds; none of them opens the file again. So a
  model whose source changed or was deleted since still applies, compares
  and writes to another path. Only to decide whether to warn, a copy elsewhere hashes
  the source file on disk, and Summary warns when it differs. Written in
  place, the same model gives `Not written: source changed on disk`, with or
  without an Apply, even when the newer file has the same size and time. A
  source that was deleted is still recognised under the spellings that named
  it at open, including a short (8.3) name, typed absolute or relative.
- **How Open IFC reads.** On a local fixed disk it parses a read-only
  mapping of the file, which keeps the open within the memory budget. A
  hardware read failure on that disk while the file is mapped ends Rhino;
  nothing can catch it. On removable, network and other volumes it reads the
  same handle into memory instead, so a disconnect during the open is an
  ordinary error.
- **Sources on a network share** (SMB) have a weak identity: Write IFC
  compares them by folder path and name, as the publisher does, so they do
  not block writes elsewhere. An existing destination on a share is also
  matched to an opened source by the file ID its server reports, so the
  same file reached through another host name or IP address still gets the
  source guard. **Limitation:** where the server reports no file ID,
  writing to the same file through a different host name, IP address or
  share spelling cannot be detected as the source. Summary then always says
  `weak destination identity: source guard not applied`. Keep **Allow
  overwriting a source file** off for network files.
- **An opened file Write IFC cannot identify** (a provider that gives no
  file identity at all) could be any destination: writes are refused unless
  the option is on, and then Summary says the source guard was not applied.
- A disabled Write IFC does not write, and its WRITE bar is grey. While it
  checks whether the model changed since the last write, the message reads
  `Checking`.

### Authoring: New IFC, Create Elements, Replace Geometry, Validate IFC

Authoring components never change their input: each copies its model, applies
one operation and returns a new in-memory model that every other component,
Write IFC, IFC Diff and Apply Edits read like an opened file. Lengths are in
Rhino document units and model coordinates and convert to the model's length
unit. Storey takes a storey Element or name; the default is the lowest storey
by Elevation.

- **New IFC** creates a project, site, building and storeys in IFC4, IFC2X3 or
  IFC4X3, in metres (right-click → Units for millimetres). **Add Storeys**
  adds storeys to the first building of a created or an opened model.
- **Create Elements** turns Brep, Extrusion, Surface, SubD and Mesh items into
  IFC products in one batch. Type, Name and Storey align per item; a single
  value applies to every item. Right-click → **Encoding** chooses the body:
  **Auto** (default) writes a `faceted_brep` for planar Breps and a mesh
  otherwise, because Geometry, IFC Preview and the viewer do not draw
  advanced B-reps yet; **Advanced B-rep** writes curved Breps exactly (with a
  warning that they are not drawn; IFC2X3 falls back to a mesh); **Faceted
  B-rep** meshes curved Breps with the reason; **Mesh** forces meshes. Status
  reads `mesh (fallback: reason)` or `refused: reason` per item. Classes
  other than walls, slabs, beams, columns, doors, windows, furniture, spaces
  and proxies take a mesh body.
- **Replace Geometry** swaps each element's body and keeps its GlobalId,
  properties, relationships and non-body representations. For shapes from
  Geometry with Coordinate to origin on, wire its **World** output. Several
  items for one element are joined; Color sets a surface style.
- **Validate IFC** checks the schema on any model, one line per error with its
  entity in Elements. Validator coverage gaps are warnings (`coverage:`).
  Valid is true when no errors were found and validation ran to the end.
- **Create Walls**, **Place Openings**, **Create Slabs**, **Create Spaces**
  and **Create Roof** are parametric BIM components on the native BIM engine.
  Plan curves' Z is ignored; Base Z and Eave Z are relative to the storey.
  - **Create Walls** makes one wall per straight segment (0.2 m thick, 3 m
    high, centred by default; **left**/**right** Justification puts the body
    on that side of the curve, looking along it). Walls lists them in input
    order, with a null where a curve or segment was refused. With Join on,
    ends that meet or tee within the document tolerance or 2 mm are joined;
    near-parallel pairs (under 15°) are not, and Summary counts them.
  - **Place Openings** makes one door or window, with its opening, per Offset
    item. Walls, Kind, Width, Height, Sill and Name match it by tree path and
    index; the last item of a shorter list repeats. Unwired Sill is 0 for
    doors and 0.9 m for windows; a wired Sill applies to both.
  - **Create Slabs** extrudes closed planar outlines by Thickness; Voids cut
    the outline that encloses them, and a void crossing its outline is left
    out with a warning. **Create Spaces** makes IfcSpaces with Name and Long
    name. **Create Roof** takes a closed outline (flat at Pitch 0, else a
    mono pitch up to 75°) or an open ridge line with Span > 0 for a gable.
  - Curved wall segments are refused and curved outlines approximated with a
    note; tilted outlines are refused. Summary counts results by status.
- **GlobalIds** come from a 16-byte seed stored with each component, the
  operation and the input model, so re-solving and reopening give the same
  bytes. Right-click → Reset seed draws a new one; a pasted copy draws its
  own.

### Checking: IFC IDS Check and IFC Clash Check

- **IFC IDS Check** runs an IDS 1.0 document against any model. IDS takes an
  `.ids`/`.xml` path (relative to the saved definition; edits are re-read on
  the next solve) or the XML itself when it starts with `<`. Specs and Spec
  passed have one row per specification; Failed and Reasons one branch
  `{spec}` each, with the live failing elements.
- **IFC Clash Check** finds hard clashes (deeper than Tolerance, default 1 mm)
  and, with Clearance > 0, pairs closer than Clearance, in document units.
  Set A and Set B restrict the pairs (unwired means every element; a wired
  empty set gives none). Elements of an upstream model, such as Create
  Walls' Walls beside Place Openings' Model, are found in Model by GlobalId;
  any not found are left out with a warning. Points and Bounds are in IFC
  world coordinates, or Geometry's rebased frame when **World from model** is
  wired. The menu holds Detect hard, Check containment and the Ignore filters
  (hosted openings, path-connected walls, same assembly, connected,
  non-physical).
- **From Rhino** (2 Select) maps Rhino objects back to live elements by the
  `IFC.GlobalId` (else `IFC.ExpressId`) UserText IFC Bake writes. Objects
  takes object IDs, referenced geometry or GUID text; Elements and Matched
  stay aligned, with nulls and false where an object is missing, unstamped
  or not in the model, and Summary says why. Recompute after editing UserText.

Try [bim-ids-clash.ghx](../../../examples/grasshopper/bim-ids-clash.ghx).

### Comparing: IFC Diff

IFC Diff compares two models through the shared M7 compare and never by
Express ID: elements pair by GlobalId, and rows without one by their owner's
path. Its Message reads `41 changed · 3 added · 1 removed`, or names the
categories whose coverage is partial.

- **Before and After** can be any two models: an opened file, an Apply
  result, two Apply results of one file, or two files. A model against its
  own edits runs the same-base fast path, which skips the rows neither side
  touched; Summary says which path ran and how many base rows it hashed.
- **Outputs.** Added (elements of After), Removed (elements of Before),
  Changed (elements of After), and Elements with Status for IFC Preview.
  Status is `added`, `removed`, `changed`, `unresolved`, or `unpaired` for
  an element with a duplicate or invalid GlobalId. Summary lists coverage per
  category, counts by status, the rows that belong to no element, and the
  duplicate, invalid, unmatched and unit groups.
- **Categories** limits the work: `properties` alone does no geometry or
  placement comparison and reports the rest `not_requested`.
- **Mode** (menu): Semantic needs one IFC schema release on both sides; two
  releases report `schema mismatch`, and GlobalId only compares which
  elements exist on each side.
- **Diff Details** reads the comparison's rows: one branch per element, then
  one branch per changed set or relationship that belongs to no element
  (null element). Field is the stable key: an attribute name, or
  `Pset_WallCommon.FireRating`, which you can wire into Set Property with
  your own values. It is null where M7 marks the field non-editable (every
  relationship role such as `Type` or `Storey`, a member of a complex
  property, an ambiguous path).
  **Before and After are display text**, M7's own value (or its STEP text
  for lists, references and binary, with … when cut): they show what
  changed and are not fed back to Set Property. Elements
  and Fields filter (wildcards as in IFC Bake's Properties). It shows 10,000
  rows unless the menu raises the limit, and says when it truncates.
- **Lifetime.** The comparison keeps one pin on each model. Replacing an
  input, removing IFC Diff or closing the document releases it. An opened
  model allows eight live comparisons; the ninth IFC Diff says so.
- **IFC Preview, Color by → Change**: wire IFC Diff's Elements to Value
  elements and Status to Values. Added draws as a light fill with a dark
  edge, changed as a dark fill, removed as a heavy outline only, unresolved
  (unpaired included) as a mid-grey dashed outline; elements not listed are
  ghosted, and so is every state under Ghost others. Drop 1's Geometry
  takes only Removed, drop 2's everything. Turn off Coordinate to origin on
  both Geometry components so the two drops share one frame.
- **Compare Edits** (5 Edit) sorts two edit lists by key (operation, target
  GlobalId, and attribute or Pset and property) into Only A, Only B,
  Different and Same. It does not resolve targets.

### Storeys and ambiguity

Storey membership follows containment through spaces and aggregated children.
Ambiguous containment is excluded by storey selection with a warning; data
outputs retain nulls and Source candidates. Duplicate storey names can refer to
different objects: use storey Elements when a name is insufficient. Group uses
session + Express ID for reference keys, labels them by Name and adds ` #id`
only on collisions. Labels sort naturally (Level 2 before Level 10), with `(none)`
last. Matched/Rejected retain input paths; Filter's Mask retains every slot.

Spatial Tree's Contained includes directly contained and aggregated non-spatial
elements, recursively including children. Hidden spaces roll contents to their
nearest visible ancestor; shown spaces own those elements exclusively. Elevations
convert project length units to Rhino document units; unresolved units and
non-storey nodes have null elevations. Cycles/missing parents yield warnings and
usable roots. Recompute after changing Rhino document units; custom/unspecified
length units are rejected by geometry and spatial elevation conversion.

### Cache and performance

Loading, semantic queries and geometry preparation run on background workers.
Message bars show progress while busy and result counts when complete. Right-click
**Cancel current work** stops publication; **Retry cancelled work** or changing
inputs retries. Native parsing cannot stop mid-call. Geometry cancellation is
cooperative between products. Superseded work cannot publish stale results.

Semantic rows are read as native binary batches and kept within a **192 MiB
estimated retained-memory budget** (rows, Goo, strings, keys and bookkeeping),
with LRU eviction and no element-count cap; Attributes and Type/Storey/TypeName
bypass semantic extraction. A session keeps up to two prepared geometry
snapshots for active Geometry components within a 128 MiB target, LRU evicted;
a larger snapshot stays alone until another is prepared or its last consumer
leaves. Select fewer elements before querying large property sets. See
[WP1 measurements](https://github.com/aectooling/slopifc/blob/main/docs/benchmarks/grasshopper-wp1/README.md).

Geometry uses best-effort preparation: valid siblings remain available when
some products/items cannot be converted. **Summary** reports omitted, partial and
empty products and fallback totals. Connect its final **Report** output to
**Geometry Issues** to read the causes and advice.

Geometry Issues groups one branch per affected product, ordered by Express ID,
with one row per reason/detail cause. Elements, Status, Origin, codes, advice,
Occurrences and Item/Source/Sub/Product IDs have identical paths and slots.
**Not shown** means the product has no mesh in this preparation; **Partial**
means geometry remains alongside a cause; **Fallback used** identifies a
fallback cause with a mesh. Several rows for one product are several causes,
not additional elements. Counts by origin or reason can overlap.

**Elements** includes products without meshes, even when Geometry has only a
Model input. Feed these Elements to Filter Elements, or back to Geometry for
an aligned selection feeding Preview and Bake; they retain the same live model
session. Preview's Highlight also accepts them. A meshless product has no
displayable/bakeable geometry and does not gain a Brep. Product ID **0** is a
standalone solid without an element: its row retains a **null Elements slot**.
Remove nulls before downstream element operations.

Ordinary **absent_representation** is excluded by default and never counted as a
fault. Turn on **Include no representation** to inspect those elements.
Origin comes from the core report: **model** suggests a source problem,
**engine** a geometry implementation limit, **unknown** needs comparison before
editing, and **tolerance** describes clean-up. On Geometry, tolerance-only
coverage is a Remark; clean results stay silent. Other incomplete coverage
raises a Warning. Geometry Issues keeps ordinary issue rows silent; its
Summary and component message retain the counts. It warns only when details
are truncated, with retained/observed cause counts (for example 5,000/8,200).
A whole-result **Failure** is an Error on both components: no geometry from
that result is usable.

Geometry retains up to **5,000 cause records**, including ordinary absent
representations. Both components visibly report truncation and stored/observed
counts; aggregate product/reason counts remain available when rows do not fit.
Sparse per-item cause overflow can also mark truncation even if stored and
observed counts match. Narrow Geometry's Elements input to inspect a smaller
set. Report/Elements become stale when Open IFC reloads or closes; recompute
from the new model. Coverage describes preparation, not IFC validation.
Cancellation and resource limits can still stop the operation. See the
[real-model capacity audit](../../../docs/audits/2026-11-09-grasshopper-geometry-issues.md).

## IFC Analytic: curves, room volumes and frames

Use **IFC Analytic** in **6 Geometry** for exact geometry without meshing.
Connect Elements, or Model alone for all products. **Kind** accepts Auto, Axis,
Outline, Prism/Volume, Placement, Box or Grid. Both Kind and Source have saved
right-click defaults; wired text takes precedence.

Auto uses axes for columns, beams, members, piles and walls, and for any product
with a swept-disk directrix; outlines for slabs, plates, coverings and footings;
prisms for spaces; grid axes for grids; placement for other products.
**Prefer authored** selects complete authored candidates if present, otherwise
complete derived candidates. Every record of that source survives, including
incomplete siblings. **Authored only** and **Derived only** never substitute.
Source, Reference, Uncut and Status make that choice visible. Authored beam axes
can intentionally extend beyond the solid; derived column centre lines do not
imply an authored structural axis. Incomplete records retain null geometry slots.
The message and runtime warning count sources, statuses and elements with no record.

All twelve outputs align by input path + element index, retaining duplicate
inputs and empty branches. One record occupies at least one slot. Outline and
prism loops occupy consecutive slots (outer, then holes); Breps and Planes occupy
the first slot, as do Area and Volume, so holes never duplicate measurements.
Length is each output curve's length in document units. Area and Volume come
from analytic records and use document units squared/cubed. Verified polyhedral
spaces return one closed solid in Breps, with Area and Volume in its single
record slot. Open shells, oversized face payloads and failed conversions retain
only available measurements and an explicit Status. Sloped extrusion outlines
retain their profile plane in Planes; they are not horizontal projections.
Composite column axes use a centroid only after disjoint interiors are verified.
Skew or mirrored frames cannot be a Rhino
Plane and are reported explicitly; boxes preserve their full returned basis.

Wire Geometry's **World from model** to IFC Analytic to overlay rebased meshes.
Leave it unwired for true IFC world coordinates. Ordinary Grasshopper Bake
restores true world placement and writes IFC identity with BakeAttributes.
To bake them, wire Analytic's Elements and Curves to IFC Bake's Elements and
**Curves**: each curve gets its element's IFC layer, name and UserText. When
IFC Bake's World from model is wired, wire the same World into IFC Analytic:
its curves are then rebased like the meshes, and Bake restores both once.
Geometry's **Spaces** switch includes IfcSpace meshes (formerly labelled
Analytical); its GUID and input position are unchanged.
Try [analytic-overview.ghx](../../../examples/grasshopper/analytic-overview.ghx).

## Component reference

Toolbar exposure puts the main workflow first, refinement second and advanced
lookup/raw attributes last. GH sorts names within each exposure tier.

| Subcategory | Component | Inputs → outputs / menu |
| --- | --- | --- |
| 1 Model | Open IFC | Path, Reload → Model, Info |
| 1 Model | Model Info | Model → Schema, Project, Units, Georeferencing, Types, Counts (integer), Entities (integer), Source |
| 1 Model | Write IFC | Model, Path → File, Bytes, Digest, Summary; WRITE bar, Write now, Cancel write, Allow overwriting a source file |
| 1 Model | IFC Diff | Before, After, Categories → Comparison, Added, Removed, Changed, Elements, Status, Summary; Mode (Semantic, GlobalId only) |
| 1 Model | Diff Details | Comparison, Elements, Fields → Elements, Category, Field, Before, After, Method; Row limit |
| 1 Model | New IFC | Schema, Project, Site, Building, Storeys, Elevations → Model, Storeys, Info; Schema presets, Units (Meters, Millimeters), Reset seed |
| 1 Model | Validate IFC | Model, Max diagnostics → Valid, Errors, Warnings, Elements, Summary |
| 1 Model | IFC IDS Check | Model, IDS (path or XML), Max failures → Passed, Specs, Spec passed, Failed, Reasons, Summary |
| 2 Select | Select Elements | Model, Types, Storeys, Include subtypes → Elements, Count, Summary; searchable type checklist |
| 2 Select | Spatial Tree | Model → Nodes, Paths, Names, Kinds, Elevations, Contained; Include spaces |
| 2 Select | Filter Elements | Elements, Key, Condition, Value → Matched, Rejected, Mask; condition picker |
| 2 Select | Group Elements | Elements, By → Groups, Labels, Counts; Group by menu |
| 2 Select | Find Element | Model, GlobalIds, Express IDs → Elements; nulls for missing requests |
| 2 Select | From Rhino | Model, Objects → Elements, Matched, Summary |
| 3 Data | Element Info | Elements → Name, IFC type, GlobalId, Express ID, ObjectType, PredefinedType, Tag, Description, Storey, Storey name, Type object, Type name, Source |
| 3 Data | Property Value | Elements, Keys, Include type → Values, Units, Found, Source; key picker, Display units (As authored, Document units, SI) |
| 3 Data | Element Inspector | Elements, Index, Include type → Report, Set names, Keys, Values, Units, Source, Element; Previous/Next |
| 3 Data | Element Properties | Elements, Include type → Set names, Keys, Values, Units, Source |
| 3 Data | Attributes | Elements, Attribute, Child path → Values, Kinds, Child counts |
| 4 Create | Add Storeys | Model, Names, Elevations → Model, Storeys, Summary; Reset seed |
| 4 Create | Create Elements | Model, Geometry, Type, Name, Storey → Model, Elements, Status, Summary; Type presets, Encoding (Auto, Advanced B-rep, Faceted B-rep, Mesh), Reset seed |
| 4 Create | Create Walls | Model, Curves, Storey, Thickness, Height, Base Z, Justification, Name, Join → Model, Walls, Summary; Reset seed |
| 4 Create | Place Openings | Model, Walls, Kind, Offset, Width, Height, Sill, Name → Model, Elements, Openings, Summary; Reset seed |
| 4 Create | Create Slabs | Model, Outlines, Voids, Storey, Thickness, Base Z, Name → Model, Slabs, Summary; Reset seed |
| 4 Create | Create Spaces | Model, Outlines, Storey, Height, Base Z, Name, Long name → Model, Spaces, Summary; Reset seed |
| 4 Create | Create Roof | Model, Outlines, Storey, Eave Z, Thickness, Pitch, Span, Name → Model, Roofs, Summary; Reset seed |
| 5 Edit | Set Attribute | Elements, Attribute, Value → Edits; attribute presets, Empty text clears the attribute |
| 5 Edit | Set Property | Elements, Key, Value, Type → Edits; key picker, Change the shared definition, Only fill where missing |
| 5 Edit | Remove Property Set | Elements, Pset → Edits |
| 5 Edit | Delete Elements | Elements → Edits |
| 5 Edit | Apply Edits | Model, Edits, Seed → Model, Changed, Report, Summary; Refused edits (fail/skip), Reset seed |
| 5 Edit | Compare Edits | A, B → Only A, Only B, Different, Same |
| 5 Edit | Replace Geometry | Model, Elements, Geometry, Color, World → Model, Elements, Status, Summary |
| 6 Geometry | IFC Analytic | Elements and/or Model, Kind, Source, World from model → Elements, Curves, Breps, Planes, Length, Area, Volume, Kind, Source, Reference, Uncut, Status |
| 6 Geometry | Geometry | Model and/or Elements, Building, Spaces, Voids, Subtract openings, Coordinate to origin, Mode, Brep budget → Elements, Meshes, Breps, Colors, World from model, Summary, Brep status, Report |
| 6 Geometry | IFC Clash Check | Model, Set A, Set B, Tolerance, Clearance, World from model, Max clashes → Element A, Element B, Kind, Distance, Points, Bounds, Summary; Detect hard, Check containment, Ignore filters |
| 6 Geometry | Geometry Issues | Report, Include no representation → Elements, Status, Origin, Reason code, Detail code, What happened, What to check, Occurrences, Item ID, Source ID, Sub ID, Product ID, Summary |
| 7 Display | IFC Preview | Elements, Meshes, Values, Highlight, Ghost others, Missing color, Value elements, World from model → Legend labels, Legend colors, Legend counts; Color by (Type, Storey, Material, Values, Change) / Show viewport legend |
| 7 Display | IFC Bake | Elements, Meshes, Breps, Layer template, Object name, Properties, Colors, World from model, Bake, Curves → Baked IDs, Layers, Summary; bake/property/color/tracking menus |

Voids displays separate opening objects; Subtract openings cuts their host
products. Geometry presets affect unwired defaults only. Select Elements' wired
Types overrides its saved checklist. Clear removes restrictions; Select all
visible adds search matches across Common/product/Other entity types menus.
Toggle several entries, then close once to commit one undo/recompute.

## Migrating from beta.5

Recreate affected components using the beta.6 examples; old saved parameter
layouts are not supported. **Type Picker / Query Entities → Select Elements**;
**Entity Info → Element Info**. Geometry's old parallel type/ID outputs are
replaced by element-aligned trees. Connect its Elements + Meshes to Preview;
Preview now outputs legend labels/colors/counts. Connect the selection feeding
Property Value to Preview's Value elements. Read Summary for coverage instead
of wiring removed geometry status outputs.

The old view-everything/inspect-properties/walls examples are consolidated into
explore-model and design-context. filter-walls becomes qa-missing-property;
bake-by-storey remains the focused bake example.

## Build, test and package

From the repository root, use Zig **0.17.1**, .NET 8 SDK (or newer) and Python.
Builds use pinned Rhino SDK NuGet references; host tests require licensed Rhino 8.
Only materialize the fixtures you need:

```sh
python scripts/build-dotnet-package --rid win-x64 --native-only
dotnet build packages/dotnet/SlopIfc.Grasshopper -c Release
dotnet run --project packages/dotnet/Tests -c Release
dotnet run --project packages/dotnet/SlopIfc.Rhino.Tests -c Release -- --managed
```

CI builds the plugin, runs managed checks and verifies the Yak archive. The
optional pre-commit hook also runs host checks when Rhino is installed.
Enable it once per clone with

```sh
git config core.hooksPath .githooks
```

When a commit stages Grasshopper, Rhino or `packages/dotnet/SlopIfc` sources,
`examples/grasshopper`, `shared/geometry-advice.json` or
`scripts/build-dotnet-package`, the hook builds the host native library if it is
missing, builds the plugin, runs the managed Rhino tests and, when Rhino 8 is
installed, runs the example check below. Set `SLOPIFC_RHINO_SYSTEM` if Rhino is
not in `C:/Program Files/Rhino 8/System`. Skip it with `git commit --no-verify`.
The example check generates the two comparison models from the bundled demo.
`.githooks` also carries the standard Git LFS hooks, because `core.hooksPath`
replaces `.git/hooks`.

Run the host command below to exercise Rhino and Grasshopper and verify their
exit status.

```powershell
dotnet run --project packages/dotnet/SlopIfc.Grasshopper.Tests -c Release -- --rhino "C:/Program Files/Rhino 8/System" --check-examples examples/grasshopper
```

The isolated headless host loads and solves every shipped definition, checks
portable paths, Inspector navigation/highlight, the missing count, quantity
sums/units, true placement and bake readiness. To regenerate definitions from
their annotated builders, replace `--check-examples` with `--examples`.
Add `--screenshots <folder>` to capture the SlopIfc toolbar and solved canvases.
These checks do not install the plugin in your normal GH library.

Use each host run's exit code: 0 means checks and teardown completed, 1 a
failed check or teardown exception, 2 that checks passed but the host overran
its 15-second deadline for the report, output flushes and disposal (a timeout
after a failed check still returns 1). Drain a host's output while it runs.

Rhino 8.36.26296.17001 can open an “Update Available” confirmation at
shutdown; the hosts dismiss it by its English title and the Toolbars plug-in's
callback (`/language=1033`). Non-English Rhino is untested.

Build a local Yak package without publishing:

```sh
python scripts/release-yak --platform win --skip-native
dotnet run --project packages/dotnet/SlopIfc.Grasshopper.Tests -c Release -- --package out/grasshopper/yak/slopifc-0.1.0-beta.2-rh8_21-win.yak
```

The script checks manifest/project versions, runs binding/managed adapter tests,
builds the plugin and verifies all twelve examples, the sample and native runtime
in the archive, including the two generated comparison models. Output is under
`out/grasshopper/yak`. Set `YAK_BIN` to the Yak executable if it is outside
PATH. Use `--platform any` for Windows and macOS or `--platform mac` for
both Mac architectures. Omit `--skip-native` to build the required assets.

CI packages the plugin on Windows. The licensed host check above is needed to
validate loading in a Rhino host.
