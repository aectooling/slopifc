# IFC engine bench (React + TypeScript + Vite + Tailwind)

An interactive, browser-side comparison of three IFC APIs completing
**the same requested read, query, edit, author and STEP write workflows**:

| Engine | npm packages benchmarked | What it is |
| --- | --- | --- |
| slopifc | [`@aectooling/slopifc-wasm`](../../packages/wasm/) | this repo's Zig IFC parser, editor, author and STEP writer compiled to `wasm32-freestanding` |
| ifc-lite | [`@ifc-lite/parser`](https://www.npmjs.com/package/@ifc-lite/parser), `@ifc-lite/mutations`, `@ifc-lite/export` | TypeScript columnar parser + mutation overlay + `StepExporter` |
| web-ifc | [`web-ifc`](https://www.npmjs.com/package/web-ifc) | C++ IFC loader and STEP writer compiled with Emscripten |

There is deliberately **no 3D**: a viewer would drag in Three.js and three
different render adapters, and it would measure tessellation rather than
IFC data handling. Instead the demo proves each engine did the work by showing
the data it parsed, queried, edited and wrote back — product counts, a per-IFC-class
histogram, a sample element table, and SHA-256 digests verified across engines
(including re-parsing every engine's serialized STEP output).

```bash
./run.sh          # → http://127.0.0.1:5174
```

Pick any `.ifc` file (or drop one on the page, or click **4k fixture** to
generate a ~5 MB, 4,000-product IFC4 model locally with 5 storeys, per-element
geometry, property sets, types and materials), or switch to **Author from
scratch** to benchmark creating extruded solids or closed triangle meshes from
zero. Nothing is uploaded; every engine runs in a Web Worker in your tab.

Pushes to `main` publish this app on the shared Cloudflare Worker at
`/bench/`. See [`examples/README.md`](../README.md) for the deploy workflow.

## Modes and workloads

### 1. File workflow (`src/bench/workload.ts`)

Every adapter implements the same nine-phase workflow on the loaded `.ifc`
file, timed by the shared harness in [`src/bench/harness.ts`](src/bench/harness.ts):

1. **init** — after the worker module has loaded, construct and initialize its
   API object, compiling and instantiating WASM where applicable.
   - slopifc — `createSlopIfc({ wasmUrl })`
   - ifc-lite — `new IfcParser()` (pure TypeScript; nothing to compile)
   - web-ifc — `new IfcAPI()` + `await api.Init(locateFile, true)`
2. **parse** — turn the file bytes into a queryable model.
   - slopifc — `runtime.open(bytes)`
   - ifc-lite — `parser.parseColumnar(bytes)`
   - web-ifc — `api.OpenModel(new Uint8Array(bytes))`
3. **extract** — enumerate every `IfcProduct` instance, subtypes included, and
   read its IFC class, `GlobalId` and `Name`, building a per-class histogram.
   - slopifc — `model.prepare({ metadata: { entityTypes: ['IFCPRODUCT'], includeSubtypes: true, attributes: ['GlobalId', 'Name'] } })`, then read the columns
   - ifc-lite — walk `entityIndex.byType` for classes inheriting `IfcProduct`, then `entities.getGlobalId` / `getName`
   - web-ifc — `GetLineIDsWithType(model, IFCPRODUCT, true)`, then one bulk `GetLines(model, expressIds)` for the whole set
4. **point** — repeatedly perform the same cycle of 2,048 deterministic valid
   Express-ID lookups for at least 250 ms, reading the returned product's IFC
   class, `GlobalId` and `Name`.
   - slopifc — `entities.get(expressId)`, then lazy attribute getters
   - ifc-lite — check `entityIndex.byId`, then read the columnar entity table
   - web-ifc — `GetLine(modelID, expressId)`, materializing one schema object
5. **typeQuery** — repeatedly query the eight most common exact product classes
   plus up to four seeded rarer classes for at least 250 ms, consuming every
   returned Express ID.
   - slopifc — `entities.byType(type).expressIDs()`, answered from a lazy JS
     per-type row index built during timed `extract`
   - ifc-lite — read `entityIndex.byType`
   - web-ifc — `GetLineIDsWithType(modelID, typeCode, false)`
6. **editPrepare** — transition from the post-query handle to an editable model
   and resolve `OwnerHistory` using one shared policy (preferring the first
   property-set target's `OwnerHistory`, else the lowest-Express-ID
   `IfcOwnerHistory`, else `null`).
   - slopifc — `model.enterEditing()` in place (no reparse), resolve `OwnerHistory`
   - ifc-lite — `new MutablePropertyView` + `new StoreEditor` + resolve `OwnerHistory`
   - web-ifc — resolve `OwnerHistory` + `api.GetMaxExpressID(modelID)`
7. **editRename** — rename `Name` on up to 1,000 deterministic `IfcProduct`
   instances. When two or more products exist, one shared control product is
   reserved and excluded from both `editRename` and `editPset`.
   - slopifc — `editModel.edit.commit(edits)`
   - ifc-lite — `StoreEditor.setAttribute(expressId, 'Name', newName)`
   - web-ifc — `GetRawLineData`, normalize `REAL`/`INTEGER`/`LABEL` tokens, update `arguments[2]`, then `WriteRawLineData`
8. **editPset** — create one shared five-property `IfcPropertySet`
   (`IfcLabel`, `IfcInteger`, `IfcLengthMeasure`, `IfcBoolean`, `IfcText`) with
   collision-free deterministic `GlobalId`s and link it to up to 5,000
   deterministic products.
   - slopifc — `editModel.edit.addPropertySet(...)`
   - ifc-lite — `StoreEditor.addEntity` for `IfcPropertySingleValue` ×5, `IfcPropertySet` and `IfcRelDefinesByProperties`
   - web-ifc — `CreateIfcEntity`/`WriteLine` for typed `IfcPropertySingleValue` ×5, then `WriteRawLineData` for `IfcPropertySet` and `IfcRelDefinesByProperties`
9. **save** — serialize the complete edited model to ISO-10303-21 STEP bytes.
   - slopifc — `editModel.edit.save()`
   - ifc-lite — `new StepExporter(store, mutationView).export({ schema, applyMutations: true })`
   - web-ifc — `api.SaveModel(modelID)`

### 2. Author from scratch (`src/bench/author.ts`)

Benchmarks pure IFC4 model creation and STEP serialization from zero across
two configurable geometry presets — **Extruded solids** (`500`, `2,000`, `5,000`
placed `IfcExtrudedAreaSolid` products) and **Triangle meshes** (`50`, `200`,
`500` closed 502-vertex / 1,000-triangle `IfcTriangulatedFaceSet` products):

1. **init** — initialize engine API / WASM.
2. **author** — create a fresh IFC4 model (`runtime.createModel`,
   `createSyntheticDataStore` + `StoreEditor`, `api.CreateModel`), build the
   spatial hierarchy (`IfcProject`, `IfcSite`, `IfcBuilding`,
   `IfcBuildingStorey`) and all `N` placed geometry products with spatial
   containment.
3. **save** — serialize to ISO-10303-21 STEP bytes, then reopen and verify
   valid derived `*` markers, spatial hierarchy, storey containment, placements
   and full extrusion/mesh geometry outside the timers.

## Fairness rules

- Each engine gets **one unmeasured warm-up** followed by three measured runs.
- The measured rounds use a **cyclic Latin-square order**. Every engine occupies
  first, second and third position exactly once.
- Engines run **one at a time** in freshly spawned dedicated workers.
- All adapters use a **single-active-compute-thread budget**: ifc-lite's default
  scan worker runs only while its parent adapter worker awaits it, and web-ifc's
  multithreaded build is disabled.
- Each worker receives **its own transferred copy** of the file bytes.
- Every `.wasm` is served from content-hashed immutable assets on the **same origin**.
- Reading the file, building deterministic query/edit plans, pre-generating
  mesh vertices, capturing baseline product descriptions, sorting, hashing,
  round-trip verification of saved STEP bytes (reported under an untimed
  `verify` status), counting total entities and disposing models all happen
  **outside the timers**.
- Editable-handle setup is timed explicitly as `editPrepare`, and the UI reports
  both **already-open edit + save** (`editRename + editPset + save`) and the
  **full post-query edit workflow** (`editPrepare + editRename + editPset +
  save`) so reopening/index-scan costs are never hidden.
- `@ifc-lite/parser` emits parse diagnostics to the console; those diagnostic
  sinks are silenced during its run so logging is not billed as parse time.
- Results are the **median of three samples** with an interquartile range.

The phase split is informative, not normative — these engines divide the work
differently:
- For **startup**, ifc-lite front-loads `GlobalId`/`Name` interning into `parse`
  while slopifc defers projection to `prepare()`, so the comparable headline is
  **init + parse + extract**.
- For **editing and authoring**, ifc-lite queues changes in a JS overlay and
  materializes rewritten STEP lines and new entities inside `StepExporter.export`
  during `save`, while slopifc and web-ifc apply mutations eagerly during
  `edit`/`author`. Comparable headlines are therefore **editRename + editPset +
  save** (shown alongside **editPrepare** / full workflow total) in file mode
  and **author + save** in author mode.

## Proving they agree

- In **File workflow**, each engine reports three SHA-256 digests:
  - `recordDigest` over sorted `[GlobalId, IFC class, Name]` records,
  - `queryDigest` over one deterministic point-lookup and type-query cycle,
  - `editDigest` over the **re-parsed saved STEP output**: preserved output
    schema, exact total entity count (`source + 7` when attaching the property
    set), every product's `[ExpressID, GlobalId, IFC class, Name, Description]`,
    and the newly authored property set's collision-free `GlobalId`s,
    `OwnerHistory`, typed values and sorted target Express IDs. Untouched
    non-product attributes and raw decimal precision beyond IEEE-754 double on
    rewritten lines are not exhaustively hashed.
  Startup, query and write workloads are isolated and assessed independently: a
  save error, verification failure, or unstable `editDigest` withholds only the
  write leaderboard while preserving valid startup and query rankings.
- In **Author from scratch**, each engine validates the saved IFC4 STEP bytes
  for valid derived `*` attributes (rejecting malformed `.*.` enums), re-parses
  the file outside timers, verifies the `Project -> Site -> Building -> Storey`
  aggregation graph, storey containment of all `N` products, finite placements
  and extrusion dimensions or complete closed 502-vertex / 1,000-triangle mesh
  topology, and hashes the full verified result (`authorDigest`).

## Scripts

```bash
bun run dev        # prepare assets, then Vite dev server
bun run build      # tsc -b && vite build
bun run lint
bun run test
bun run check      # lint + test + build
```

`bun run assets` needs `zig build wasm` to have produced
`zig-out/wasm/slopifc.wasm`; `run.sh` does that for you.

## CLI write workloads (M4-E)

Run the Node/Python write comparison from the repository root after building
the local WASM SDK and installing the example dependencies:

```powershell
bun install --frozen-lockfile --cwd packages/wasm
bun run --cwd packages/wasm build
bun install --frozen-lockfile --cwd examples/ifc-bench
node examples/ifc-bench/scripts/write-bench.mjs slopifc rename IFC4 none
```

The command starts a dedicated Node worker for each slopifc or web-ifc job
and a pinned Python process for an IfcOpenShell job. After saving, a separate
IfcOpenShell 0.9.0.post1 process reopens and verifies the file using
`uv run --with ifcopenshell==0.9.0.post1`. Each job keeps its input IFC, output
IFC, job descriptor and JSONL observations in `zig-out/m4e/demo` by default.

| Command argument | Default workload | Verification |
| --- | --- | --- |
| `rename IFC4 none` | Rename 1,000 of 10,002 products | Ordered IDs and selected/control names |
| `pset IFC4 none` | One shared five-value set on 10,000 products | Wrapper types, values, relationship membership and controls |
| `mesh IFC4 f32` / `f64` | 10 million triangles across 10,000 meshes | Point lists, ordered triangle indices and winding |
| `mesh IFC2X3 f32` / `f64` | Same mesh inputs using faceted topology | Connected loops, oriented bounds, faces and shells |
| `extrusion IFC4 none` | 100,000 extruded products | Profile dimensions, depth, placements and hierarchy |
| `mapped IFC4 none` | 1 million mapped items, 100 per product | One shared map, transforms, placement and hierarchy |
| `brep IFC4 none` | Fixed tetrahedron topology | Loop, face and shell connectivity and orientation |

The recorded matrix, source hashes and input specification are linked from
the [M4-E release evidence](../../bench/review/m4-overlay-reads/README.md).
