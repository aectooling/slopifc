# IFC viewer SPA (React + R3F + Vite)

A browser IFC viewer and editor built with:

- [`@aectooling/slopifc-wasm`](../../packages/wasm) for parse, tessellation, owned snapshots, projected metadata and editing
- [React Three Fiber](https://r3f.docs.pmnd.rs/) and Three.js for the interactive 3D viewport
- [Vite](https://vite.dev/) for the TypeScript/React development and production build

All IFC processing runs locally in the browser. Opening a file does not upload
it to a server.

## Run it

Install [Bun](https://bun.sh) 1.3.x before running the example. The exact Bun
release is recorded in `package.json` as `packageManager`.

From the repository root:

```bash
./examples/ifc-viewer/run.sh
```

Open <http://localhost:5173>. The script builds `slopifc.wasm`, installs the
frontend dependencies, copies the WASM module into Vite's public assets, and
starts the development server. Use another host or port with:

```bash
HOST=0.0.0.0 PORT=4173 ./examples/ifc-viewer/run.sh
```

To build the static SPA instead, build the WASM package first. `bun install`
copies the local `@aectooling/slopifc-wasm` package (including its `dist/`
types) at install time, so installing the viewer before the package is built
makes `tsc -b` fail:

```bash
zig build wasm
(cd packages/wasm && bun install --frozen-lockfile && SLOPIFC_SKIP_ZIG_BUILD=1 bun run build)
cd examples/ifc-viewer
bun install --frozen-lockfile
bun run build
bun run preview
```

The viewer imports the repository's `shared/geometry-advice.json` catalogue.
`slopifc.consumerFiles` in `package.json` lists this external input so both
packed-consumer checks copy it with the same relative layout. Deployment builds
in the repository and bundles the catalogue into the generated static assets.

`bun run build` and `bun run dev` stage `slopifc.wasm` from `zig-out/wasm`
with its DWARF debug sections removed (about 2.9 MB instead of 11 MB), the same
artifact the npm package ships. Set `SLOPIFC_WASM_KEEP_DEBUG=1` to keep them.

The plain WASM build defaults to `fast` for maximum parsing throughput.
Use `-Dwasm-optimize=small` only when minimizing the module download is
more important than runtime speed.

The generated `dist/` directory is self-contained and can be hosted by any
static HTTP server. Opening `dist/index.html` directly with a `file://` URL is
not supported because browsers restrict WASM loading from local files.

The shared Cloudflare Worker serves this app at
`/viewer/`. See [`examples/README.md`](../README.md) for the deploy workflow.

Regenerate the bundled Mill Studio model from the viewer directory with
`node scripts/generate-sample.mjs`. Run `node scripts/generate-sample.mjs --check`
to verify the materialized `public/sample.ifc` matches its generator.

## Using the viewer

The viewer opens **Mill Studio.ifc** on start: a four-storey IFC4 sample on
grids A–E and 1–3. The south loggia fronts a shop beneath a double-height
studio and east mezzanine. Three zinc sawtooth rooflights, a glazed dog-leg
stair and a rooftop air-handling unit complete the building. Select a facade,
window or room to inspect its type, material or quantities. With no model open,
the canvas offers **Open IFC…**, **New IFC** and **Open the sample**.

### Layout

The canvas fills the window. Everything else sits on top of it:

- **Title block** (top left). **Find** opens the command palette. The model
  name cell is the File menu: Open…, Add model…, New IFC…, Export IFC…
  (Ctrl/Cmd+S), Export 2D plan…, Model information, Shortcuts (?) and About.
  A black square on the name marks unsaved changes; `+N` counts extra models.
  The **Model**, **Check** and **Changes** tabs open the navigator sheet on the
  left. Check shows the open result count; Changes shows the unsaved count.
- **Inspector sheet** (right): Properties of the selection. P toggles it.
- **Toolbar** (bottom centre): Select, Measure, Section, Walk, Build ▾, then
  View ▾ and Fit.
- **Context bar**, directly above the toolbar: names the active tool or the
  selection, shows its options, and ends with the next Esc step (for example
  `Esc exit Measure`). With a selection it offers Zoom, Isolate, Hide and Ghost
  others. While a check result is focused it becomes the result stepper.
- **View strip** (bottom left): one chip per way the view differs from the
  file (Lens, Isolated, Hidden, Ghost, Section, Storey, Rooms, Explode). Each
  chip's × removes only that change; **Reset view** removes all of them. When
  the chips do not fit they fold into `N view changes`.
- **Status block** (bottom right): loading progress, errors and notices, one at
  a time. Errors stay until dismissed.

Two sheets fit side by side from 1100 px wide; from 720 px one sheet at a time.
Below 720 px (phone) the shell has one top bar, one bottom toolbar and one
bottom sheet. Drag the sheet's header up for full height, down for peek, or
well below peek to close it; a tap toggles the height. The context bar is one
line that scrolls sideways, dialogs open as bottom sheets, and every target is
44 px. While the on-screen keyboard is up for a field in the sheet, the sheet
takes the screen above it; a short landscape screen lowers the peek height.
The view strip always folds on a phone. Which sheets are open is remembered
between visits.

### Opening models

- **Open…** replaces the workspace; **Add model…** appends. Several `.ifc`
  files can be chosen at once.
- Dragging files over the canvas splits it into **Add to scene** and
  **Replace scene** targets: side by side, or stacked on a phone. While a
  dialog is open, the page takes no dropped files.
- Each model keeps its own visibility, selection, isolation and datum state.
  The Model tab's root rows hide, show or remove a model.

### Navigation and selection

- CAD-style perspective navigation: right-drag orbit, middle-drag or
  Command+Shift+left-drag pan, cursor-centred wheel zoom, click selection,
  double-click element focus, and angle-preserving fit (F)
- Shift, Control or Command adds to the selection without moving the camera.
  Dragging a box selects several: left to right contains, right to left crosses.
- WASD moves horizontally and Q/E down/up in orbit mode, keeping the
  camera-to-target relationship
- **Walk** (Space): starts on the floor the cursor points at. The mouse looks
  around, WASD moves, Shift runs, and a click goes to the spot under the
  crosshair. The wheel changes the speed, which the context bar shows in m/s.
  Walls and floor edges stop you; IFC doors do not, and stairs climb.
  On a phone, drag to look and tap to go.
- **Fly** (E in Walk, or Walk | Fly in the context bar): passes through walls and
  follows the view up and down, at a speed that suits the size of the model.
  Q comes down and lands.
- PageUp and PageDown, or the storey menu, change storey in Walk. M opens a
  large map; click it to go there. Esc releases the pointer; Space leaves Walk.
- an interactive ViewCube with animated face, edge, and corner camera snaps
- an optional floor minimap (View ▾ › Minimap) built from retained instance
  bounds, with a separate camera marker layer that avoids a second Three.js
  scene render

### Model tab

The element tree, grouped by **Storey**, **Class** or **Material**. Grouping by
Class or Material turns on that lens; Storey returns to As authored. **Find**
filters by name and `#id`. Each group lists 100 elements at a time. Row actions
hide or isolate a group or element; storey rows have **Cut plan**, which crops
the scene to that storey with the top face 1.1 m above its level. Elements
changed since the last save carry a black square; IDS failures a red one.

### Tools

- **Select** (V): click, box and additive selection.
- **Measure** (M): **Clear span** measures open X / Y / Z spans from a hovered
  surface; **Face or edge** measures from faces, and edges show their full length.
- **Section** (X): a six-plane crop box, initialized from the model or the
  current selection. Click a box face to show its arrow, then drag it. The
  context bar shows the box size and offers **Fit to selection** (elements, or
  selected grids and levels), **Reset** and **Remove cut**. Leaving the tool
  keeps the cut as a Section chip in the view strip.
- **Walk** (Space): see above.
- **Build** (B): opens the model for editing and authors elements. Build ▾
  lists Wall, Wall chain, Door, Window, Slab, Room, Roof, Gable roof and
  Curtain wall, then **Add product…**, **Import geometry…**, **Grids…** and
  **Levels…**. The context bar holds the storey, dimensions, snap and tool
  settings; a started wall or a hosted door/window takes typed dimensions
  (Tab next, Enter apply).

### View ▾

Display (Outline, Shaded, Toon); Lens (As authored, Class with **Shuffle**,
Material); Geometry (Building, Rooms, with Openings in Rooms); Show (Grids,
Levels, Minimap); Camera (Perspective, Orthographic); and an **Explode
storeys** gap slider. Grid axes and level datums are clickable; selected datums
show in the context bar, and Section's Fit to selection crops to them. The
display, lens, geometry, show and camera options are also in the command
palette.

### Inspector and editing

There is no edit mode and no Edit/Done button. Values in the inspector are text
at rest and edit in place: Enter or double-click a value to open it, Enter
applies, Esc reverts, and Ctrl/Cmd+Z undoes. The first edit intent opens the
model's edit document (the value shows **Preparing…** meanwhile). Selecting
several elements of one model offers **Edit common fields**, which edits the
fields they share in one undo step (up to 500 elements). The inspector header's
⋯ menu holds Delete, Replace geometry… and Copy GlobalId; **Add property set**
sits at the foot. **Find property** filters rows by set, name and value.
See [EDITING.md](EDITING.md) for the editing behaviour in detail.

### Export IFC

There is one way to save: **Export IFC…**, from Ctrl/Cmd+S, the Changes tab or
the File menu. The dialog submits open drafts, then validates the current
revision before writing. New errors need **Export with issues**; an incomplete
check needs an explicit confirmation. Each export leaves a receipt: file name,
destination, revision, bytes, streamed SHA-256, validation choice and, when
available, a read-back check. **Copy summary** and **Export JSON** keep it.
The Changes tab footer links to the last receipt.

**Export 2D plan…** in the File menu previews a plan cut of the active model
and downloads it as SVG or DXF.

### Check tab

One list of checks, each with a status glyph, an open count and one line of
detail: every clash test, the IDS file, Geometry coverage and BCF Topics. A
result made out of date by an edit reads `STALE` with a dashed frame. **Run
all** runs every clash test and re-runs a loaded IDS file; **Add ▾** adds a
clash test, an IDS file or a BCF archive.

Opening a row drills into that check, with **‹ Checks** to return and ⋯ for
**End this check**:

- **Clash**: set A and B, mode (Hard + clearance, Hard, Clearance), exclusions,
  results grouped by storey, discipline pair or class pair, paging,
  **Export BCF…** for all clashes or one, and **Export JSON**.
- **IDS**: verdict, specifications with their failures, and **Export BCF…** for
  the failures.
- **Geometry coverage**: see below.
- **Topics**: a BCF archive's topics; create topics, capture and restore
  viewpoints, comment, colour the selection, and **Export BCF…**.

Activating a result selects and frames its element and opens Properties with
the result's reason. While a check is open, N and Shift+N step through its
results, and the context bar becomes a stepper (`Clash 3 / 12 ‹ ›`, or
`IDS 1 / 5`) with Ghost others; a clash also offers Section and **Edit A**.
Leaving a check clears its focus, markers and lens.

### Changes tab

The header holds Undo, Redo, the edit state (`No changes`, or `Saved HH:MM`
with the unsaved count) and **Export IFC…**. Below are the **Before** and
**After** pickers. Each lists every open model at As opened, Last save, kept
points and Now, plus any other IFC file (chosen or dropped; it is not added to
the workspace). Before = Last save or As opened with After = Now shows
**Fields**: the ledger of unsaved changes, each with **Revert**. Any other pair
runs a comparison, shown as **Products** or **Records** and through the Changes
lens. **Options** sets GlobalIds-only and provenance matching, and **Keep
current** names the current revision as a point to compare against. Comparisons
export as JSON. There is no separate compare dialog.

### Command palette

Ctrl/Cmd+K or the **Find** cell opens it. It finds elements across open models
by name, class, `#id` and GlobalId (four or more characters), and runs any
registered command or View option. Enter runs the highlighted row or selects
and frames an element; Shift+Enter selects every element result.

### Keyboard shortcuts

Shortcuts come from one command registry (`src/lib/commands.ts`). The toolbar
tooltips, the palette and the **Shortcuts** dialog (`?`) all read it. Ctrl
means Ctrl or Cmd.

| Group | Keys |
| --- | --- |
| Find | Ctrl+K command palette · `/` find in the list in front |
| Tools | V Select · M Measure · X Section · Space Walk · B Build |
| View | F fit selection or all · Shift+F fit all · H hide · I isolate · G ghost others · Shift+H reset view |
| Panels | T Model · C Check · R Changes · P Inspector |
| Results | N next · Shift+N previous |
| Edit | F2 rename · Delete · Ctrl+Z undo · Ctrl+Shift+Z redo |
| File | Ctrl+S Export IFC… |
| Help | ? Shortcuts · Esc one step back |
| Camera | right drag orbit · middle drag pan · wheel zoom to cursor · W A S D, Q E move |
| Walk | W A S D move · Shift run · click go there · wheel speed · E fly · Q land · PageUp, PageDown storey · M large map |

Esc takes one step back per press, innermost first: close a popover or the
palette, revert a typed dimension, cancel a half-drawn element or a Section
drag, release Walk's pointer, leave the active tool, clear a focused result,
then clear the selection. The context bar shows the next step. In Walk the
letter keys move the camera, and M opens the large map; while an element is half drawn, only camera, panel
and display commands run.

## Geometry coverage

Each file is opened with one parser session and one geometry preparation using
`best_effort` diagnostics (bounded to 20,000 detail records). Products that
prepare completely are shown as authored. A product with some unsupported or
failed items is shown with the parts that did prepare (`partial`); a product
with no usable items is omitted (`unsupported` or `failed`). Fallbacks such
as an opening that could not be cut are counted separately.

When elements need checking, the status block says **N elements need checking**
with **Review**, which opens **Check ▸ Geometry coverage**. That check's row in
the Check list counts the products to check and those not shown in 3D. This is
a geometry coverage report, not a strict model validator.

A product whose final geometry fails validation, or that exceeds a
per-product limit, is excluded and counted as failed. Allocation failures,
whole-model size limits and cancellation still reject the whole model. The
error names the category and, when the engine attributes it, the product and
representation item from the engine's error message, for example
`Geometry preparation stopped at product #20357, item #20280: invalid geometry`.
Nothing partially prepared is displayed in that case. Non-fatal notes, such as
ignored invalid relationships, appear in the status block until dismissed.

Strict whole-model validation is not offered in the viewer; use the package's
`render.diagnostics: 'strict'` option, or the CLI, when incomplete output must
be rejected.

### Actionable geometry issues

**Check ▸ Geometry coverage** lists affected elements, grouped by type/shared
geometry, storey or class, and filtered by **To check**, **All** or one origin:
Your model, Unclear, Viewer limitation or Clean-up. Each element has one row
with all its reasons; its detail opens in place. Absent representations stay
hidden and do not contribute to fault counts. Ambiguous reasons remain unknown.
The viewer consumes the final v2 diagnostics contract. Guidance is checked
against the live repository `src/slopifc/geom/diagnostics.zig`, so vocabulary
or attribution drift fails CI.

An element's detail shows its GlobalId and **Authoring tool ID (Tag)**, each
with Copy. Revit's **Manage → Select by ID** accepts the Tag (for example
`315846`). Other authoring tools can locate the element by GlobalId or their
exported ID. Each reason explains what happened and what to check before
changing the authoring model.

Activating a row selects and frames the element and opens Properties; arrow
keys and N / Shift+N step through rows. Hidden elements are revealed and
incompatible cropping is cleared. **Highlight** turns on the Geometry lens: an
ordered neutral ramp for Unclear, Viewer limitation and Clean-up, a fail
outline for issues in your model, and a pale neutral for unaffected elements.
Its legend shows only under the lens. Products without meshes use a wireframe
marker at an approximate placement origin, preferring the centre of an
available `IfcBoundingBox` representation. The UI and BCF descriptions label
this approximation: family origins can be far from visible Revit geometry.
Full placement chains are validated; missing/invalid references never produce
a valid anchor. Markers obey hidden/isolation/category/storey/geometry/crop
filters. Inspected pages retain at most 256 markers; an unresolved placement
uses the containing storey centre, explicitly labelled, or leaves the camera
unchanged when no location is known.

The footer exports **JSON** (the original report), **BCF…** and, from ⋯,
**CSV**. CSV includes one row per element/reason/detail, identity, exact
occurrence counts, referenced entity Express IDs and guidance, with spreadsheet
formula protection. Expanded rows and BCF descriptions also show the first
referenced entity ID where available. **BCF 2.1** downloads a `.bcfzip`
suitable for BCF tools such as BIMcollab, Solibri, Revit BCF Manager, Archicad
and Tekla: one topic per model-origin element by default, independent opt-ins
for unclear and viewer-limitation/clean-up topics, IFC GUID/Tag selection and a
perspective viewpoint. Viewpoints use IFC world coordinates in metres: the
viewer's Y-up conversion and workspace translation are reversed;
`worldFromModel` already restores the render origin. IFC MapConversion
metadata describes another CRS and is not applied by the renderer or BCF
exporter. Snapshots default on: the existing scene is rendered offscreen with a
detached camera at 512×512, up to 200 topics or 10 seconds of snapshot work.
Remaining topics omit the image. The interactive camera and renderer state are
preserved. A missing placement/storey omits the camera gracefully.

BCF GUIDs use RFC 4122 UUIDv5 over the IfcProject GlobalIds (deferred source
SHA-256 fallback), product GlobalId (Express ID fallback), and sorted
reason/detail pairs; project IDs are stable too and recorded in topic
descriptions. Project-less files are hashed only on first BCF export, with
concurrent requests sharing one result. The parser worker hashes its existing
input allocation and returns only the SHA-256 string; no extra IFC copy or
source closure is retained by the viewer. Optional `project.bcfp` is omitted
because BCF 2.1 requires an extension reference there and this exporter defines
no extension. Missing Tags omit `AuthoringToolId`. Topic construction yields in
batches with progress/cancellation, product bounds are indexed in one instance
walk, and ZIP CRC/copy work runs in a cancellable worker.

Opening a model does no extra issue metadata work. Groups are formed before
paging (50 groups per page); an expanded group shows its first 50 members, and
grouping by storey or class narrows larger groups. Only visible rows and export
requests resolve identities, in batches (four, then 64) that yield between
batches. The identity cache holds 2,048 entries; Properties uses 256-entry
caches. Rows fill in progressively after each batch. The lightweight
`session.getElementIdentity()` request reads identity and placement without
walking full property sets or materials; Properties loads those only on
selection. Diagnostics retain at most 20,000 records; a notice distinguishes
complete product counts from the retained details included in exports. Sparse
cause overflow is disclosed separately.

The ZIP writer is a minimal store-only implementation with CRC32 and no runtime
dependency. The test-only `xmllint-wasm` dependency runs libxml2 XSD validation
portably, without native-library or Python setup. Official BCF 2.1 schemas are
vendored unchanged under `tests/bcf-2.1`; see `THIRD_PARTY_NOTICES.md` for provenance
and licence. Unit tests check exported BCF against those schemas, the ZIP
against an independent reader, CSV quoting and world camera conversion.

The final pair and origin contract is read directly from
`../../src/slopifc/geom/diagnostics.zig` and cross-checked against all 143
production guidance pairs in Vitest. Snapshot caps, stable UUID vectors,
model-only defaults, exact v2 occurrences and nested IDs, and the
100,000-instance / 20,000-product bounds budget have regression coverage.

For `model_1_arc.ifc`, the render report counts **80 model, 309 engine,
0 tolerance and 11 unclear elements**. The 222 render-frame precision
rejections, from 24 source identities, carry
`invalid_geometry/render_precision` and belong to Viewer limitation. One
already has another engine issue; another retains an ambiguous Boolean opening
failure, so origin counts overlap. These elements are absent from 3D, still
present in IFC and file exports, and excluded from default BCF. The viewer
explains that the model is probably fine: it cannot place these elements
accurately enough at the model's size and distance from the origin.

Every meshless row says **not in 3D**, also included in CSV and BCF.
Type/shared-geometry groups do not split when elements have different primary
origins. These 222 elements form six type groups: 130 curtains, 76 lamps, 11
exterior walls, 3 interior walls, 1 opening and 1 proxy. “Referenced entity”
replaces “Face/loop”: the nested ID can identify a solid, mapped item, opening,
placement or Boolean operand as well as topology.

The documented native tessellation probe's 80/88/438/11 counts describe another
preparation route: `serializers/tess.zig` removes zero-area triangles and reports
tolerance cleanup; render preparation does not run that cleanup and includes
void products. Ordinary absent representations (132 here) remain outside issue
sections.

[Real-model export evidence](https://raw.githubusercontent.com/aectooling/slopifc/pr-316-assets/examples/ifc-viewer/docs/evidence/real-issues-performance.json),
[four-model first-frame runs](https://raw.githubusercontent.com/aectooling/slopifc/pr-316-assets/examples/ifc-viewer/docs/evidence/first-frame-corpus.json) and
[10,000-product cache evidence](https://raw.githubusercontent.com/aectooling/slopifc/pr-316-assets/examples/ifc-viewer/docs/evidence/inspection-performance.json)
record the historical pre-rebase validation. New runs write JSON evidence and
the real-model BCF archive under Playwright's ignored `test-results` directory.
The issue performance test measures identity latency
inside the page separately from driver interaction/SwiftShader rendering time.

The screenshot below shows the geometry issues panel in the earlier UI, before
the Frame overhaul:

![Geometry issues in the earlier UI](https://raw.githubusercontent.com/aectooling/slopifc/pr-316-assets/examples/ifc-viewer/docs/screenshots/geometry-issues-light.png)

## How it works

The viewer opens a parser session, prepares an owned render snapshot, and keeps
the session alive for selected-element property queries and editing. The
viewport does not wait for whole-model property traversal.

### 1. Open file → owned snapshot

`use-viewer-app` owns the multi-file picker, drag-and-drop, sample startup, and
session teardown. The File menu's Open… replaces the workspace and Add model…
appends; a drag splits the viewport into Add and Replace targets. Opening
models goes through the Zustand store (`viewer-store`), which validates the
batch before a destructive replace, serializes model preparation to cap peak
CPU and memory pressure, preserves file order, ignores updates from superseded
loads, disposes their eventual results, and calls `loadIfc()`.

`loadIfc()` reuses the main-realm `@aectooling/slopifc-wasm` runtime, opens an
`IfcModelSession`, and calls `session.prepareSnapshot(options)`. In the browser
that defaults to:

1. spawn a parser worker with its own WASM instance
2. open the IFC bytes and prepare render data (origin-centered, openings
   subtracted, per-geometry bounds)
3. project a compact `IFCPRODUCT` metadata table (Name, GlobalId, Description,
   ObjectType, PredefinedType, Tag)
4. resolve product-to-storey containment and related IFC type assignments
5. clone sealed WASM views into owned `ArrayBuffer`s
6. transfer those buffers back to the main thread while keeping the worker session active

The worker reports each boundary to the viewer. The loading card in the status
block shows the active phase, file size and elapsed time, then adds the indexed
entity count and schema as soon as the parser knows them.

Each loaded model keeps an independent worker session so on-demand property
queries remain model-scoped. The compiled `WebAssembly.Module` is shared with
those workers through structured cloning, avoiding a download and compilation
per model. Every worker still owns an independent WASM instance and parser heap;
the main thread does not retain a parser heap for displayed models.
Schema, entity counts, type names, identity metadata, and geometry come from
the owned `IfcOwnedSnapshot`. Clicking an element asks the session for only
that element's property sets, quantities, and materials. The package caches
decoded definitions, and the viewer caches the assembled inspector sections by
Express ID. The viewer does not prefetch unselected elements.

### 2. What the snapshot contains

`snapshot.renderData` is the GPU-facing contract:

| Table | Role |
| --- | --- |
| `geometries` | offsets/counts into chunked vertex and index buffers |
| `vertexChunks` / `indexChunks` | sealed position-only and index payloads (not one giant flat array) |
| `instances` | per-placement matrix, geometry/material/entity indices, flags |
| `batches` | pre-grouped `(geometry, material)` instance ranges ready for instancing |
| `materials` | RGBA + optional names |
| `entities` | compact Express-ID / type-ID rows actually referenced by render instances |
| `worldFromModel` / `modelBounds` | model placement and AABB |

`snapshot.metadata` is a separate projected table used by the inspector and
the command palette. Selection lookups scan that table by Express ID. Property
sets, quantities, and semantic materials come from the live parser session only
when selected.

`snapshot.levels`, `snapshot.grids`, and `snapshot.productStructure` contain
the compact spatial and semantic records used by storey cuts, datums, the model
tree and lenses.

### 3. Build Three.js objects once

From the snapshot, `loadIfc()` builds three main-thread objects:

- **`ViewerInstance[]`** — lightweight rows for category counts, elevation
  bounds, visibility filtering, and selection overlays
- **`ViewerRenderResources`** — final GPU objects
- **`SectionOutlineController`** — lazy section worker wrapper

The viewer asks WASM for position-only vertices because its flat-shaded
materials derive face normals in the fragment shader. This removes three
unused floats per vertex from retained CPU memory and GPU uploads.

`ViewerRenderResources` uses a hybrid path. Highly repeated geometry stays
zero-copy in `InstancedMesh`; low-reuse geometry with the same material is
tightly repacked into `BatchedMesh` to collapse draw calls. Mirrored and
non-instancing placements retain individual `Mesh` fallbacks. Repacking is
capped at 128 MiB and falls back to the zero-copy path if allocation fails.

The first model establishes a shared workspace translation. It is applied to
that model and every append before Float32 render matrices are built, preserving
federation alignment while avoiding precision loss for georeferenced files.
The root Three.js group also applies IFC Z-up → viewer Y-up (`rotateX(-π/2)`)
on top of `worldFromModel`. Camera, ground grid, elevation UI, and crop planes
all treat Y as up.

Placement matrices are written once into typed instance buffers. Materials are
shared by material index. Hide/show only updates visibility / drawn instance
counts; it does not rebuild geometry.

### 4. Session state and UI shell

`viewer-store` owns an ordered workspace of loaded model sessions. Express IDs
are always paired with a model ID, because IFC files may reuse the same numeric
ID. Selection, hidden elements, isolation and datum state are scoped per model.
Crop bounds, explode gap, display mode, lens, palette seed, and fit/focus
tokens remain workspace controls. Appending adds resources without rebuilding
existing Three.js objects. Replacing aborts the active preparation, disposes
every previous session once, then loads the new batch. Removing a model
disposes only that model.

`App.tsx` is a thin shell. The Frame layout lives under `shell/`: the title
block, navigator and inspector sheets over a full-bleed canvas, and a bottom
edge with the view strip, toolbar, context bar and status block.
`stores/ui-store.ts` holds which sheets and popovers are open and persists the
sheets; `lib/safe-frame.ts` gives the part of the canvas no sheet covers, which
fit and focus aim at. `lib/commands.ts` is the command registry the toolbar,
keyboard (`hooks/use-keys.ts`), palette and Shortcuts dialog share. The 3D
canvas lives in `Viewer.tsx` and subscribes only to the store fields it needs.

### 5. Picking, visibility, and cropping

**Picking.** One workspace raycaster hits the batched, instanced, or fallback
meshes of every visible model, using
the same transformed matrices shown with exploded storeys. The
hit's `batchId`, `instanceId`, or fallback mesh maps through `getExpressID()`
to a model ID plus IFC Express ID. The inspector shows identity rows from
`snapshot.metadata` and asynchronously loads the selected element's detailed
data. A later selection hides the prior result and ignores its pending response.

**Visibility.** The viewport filters `ViewerInstance` rows by hidden set and
isolation. The resulting Express-ID set is pushed into
`ViewerRenderResources.setVisibleExpressIDs()`, which compacts which instances
are drawn without recreating meshes. Ghost others (G, with a selection) keeps
the current visible set and gives the other Express IDs a muted per-instance
appearance without rebuilding geometry.

**Cropping.** The Section tool creates six Three.js clipping planes. With no
selection, the box starts at the model bounds. With selected elements, it
starts at their combined bounds with a small margin. Click a box face to show
its normal arrow, then drag the arrow to move only that face. Grid and level
datums are shortened to the box and hidden when they fall outside it. A
storey's **Cut plan** uses the same box and puts its top face 1.1 m above that
level. Leaving the Section tool keeps the cut until it is removed.

`SectionOutlineController` draws depth-tested cuts on all six crop faces, fills
closed cut loops with solid dark gray caps, and hides faces viewed from
inside the crop volume. On first use the
controller copies only chunks used by opaque sectionable geometry into a
dedicated worker and registers geometry descriptors. Later crop changes send
only geometry IDs plus placement matrices for visible, elevation-overlapping instances. Repeated
placements are split by a triangle-test budget so a stale slider request can
be superseded quickly. Turning clipping off terminates the worker and releases
its geometry copies. Turning it back on rebuilds the cache on demand.

### 6. Disposal

`LoadedIfc.dispose()` tears down the section worker, GPU resources, owned
snapshot buffers, and parser session. The store disposes every previous model
on replace, only the target model on remove, and all models on unmount.

## Source map

| Path | Responsibility |
| --- | --- |
| `src/lib/load-ifc.ts` | parser session and render snapshot → instances, render resources, section controller |
| `src/lib/element-properties.ts` | grouped identity, location, type, material, property-set, and quantity rows |
| `src/lib/batched-mesh-groups.ts` | hybrid `BatchedMesh` / `InstancedMesh` / fallback `Mesh` construction |
| `src/lib/section-outline-controller.ts` | section worker cache + draw protocol |
| `src/section-outline.worker.ts` | plane/triangle intersection on cached chunks |
| `src/lib/commands.ts` | command registry: labels, keys, palette entries, Esc ladder |
| `src/stores/viewer-store.ts` | session state, load orchestration, disposal |
| `src/stores/ui-store.ts` | open sheets, tabs, popovers and dialogs |
| `src/stores/edit-store.ts` | edit documents, history, ledger |
| `src/Viewer.tsx` | R3F canvas, picking, clipping, section overlays |
| `src/hooks/use-viewer-app.ts` | picker / drag / sample / cleanup |
| `src/hooks/use-keys.ts` | the one keyboard dispatcher |
| `src/shell/*` | title block, sheets, toolbar, context bar, view strip, status block, palette, menus |
| `src/nav/*` | Model tab tree |
| `src/check/*` | Check tab list, drill-ins, result rows and stepper |
| `src/changes/*` | Changes tab: ledger, Before/After, comparison results |
| `src/inspector/*` | inspector sheet and in-place property rows |
| `src/components/*` | dialogs, editing forms, overlays and panels shared by the shell |

Package contract details live in
[`packages/wasm/README.md`](../../packages/wasm/README.md) and
[`docs/spec-wasm-package-abi.md`](../../docs/spec-wasm-package-abi.md).

## Geometry performance benchmark

WASM open / `prepareSnapshot` corpus harnesses live under [`bench/wasm/`](../../bench/wasm/):

```bash
(cd bench/wasm && bun run geometry -- --warmup --limit 1)
(cd bench/wasm && bun run open -- --warmup --limit 1)
```

See [`bench/README.md`](../../bench/README.md) for methodology and result schema.

A Chromium smoke check runs against the production build:

```bash
bun run build
bunx playwright install --with-deps chromium
bun run test:browser
```

It opens a small real model (`samples/2025_BIMfundamentals/model_190.ifc`, from the optional GNI BIM Dataset) and checks that it loads without an error alert and
that every runtime asset, including the WASM, is served from the configured base
path. CI runs it with software WebGL against a `/viewer/` build.

Use `PLAYWRIGHT_CHANNEL=chrome` to run with installed Chrome instead of downloading
Chromium. In lightweight worktrees, tests can read pointer fixtures directly from
`SLOPIFC_LFS_OBJECTS=/path/to/shared/.git/lfs/objects` without downloading or copying
the corpus. See [the measured before/after results and benchmark commands](./benchmarks/viewer-first-frame-2026-11-07/README.md).

## Memory and load metrics

Session native memory
is available through `await loaded.session.getMemoryStats()`; snapshot bytes
and JavaScript caches are separate allocations.

**Model information** (File menu) reports schema, entities, triangles, meshes,
file size and open time, plus the first rendered frame, scene build, snapshot
buffers, WASM pages, sampled JS heap and estimated GPU buffer bytes.
Loading progress includes snapshot readiness. `performance.getEntriesByName('ifc-load')`
contains the last 16 completed load reports; per-model `ifc-load-*:open`,
`snapshot-ready`, `scene-built` and `first-frame` marks are cleared on removal.
The first-frame measurement waits for an actual mesh draw and the next animation
frame.

Selected-element properties use a 256-entry LRU per model, coordinated with
`openSession({ maxCacheEntries: 256 })`. Calling the loaded viewer session's
`clearCache()` clears both layers. Model removal also clears the property lookup
maps. Cache limits bound entries, not bytes or outstanding queries.

## Scope and next steps

This example is the end-to-end demo for `@aectooling/slopifc-wasm`'s owned viewer snapshot:
parser worker → transferable render/metadata buffers → hybrid Three.js
batching/instancing → cached section outlines, with editing, checking and
export on the same parser session.

A natural follow-up for larger models is progressive/spatial streaming.
