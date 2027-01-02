# Changelog

## 0.5.0

### Upgrading

- **Breaking CLI change** — The executable is now `slopifc`. Replace `zigcconvert` in scripts and shell commands. Existing subcommands and flags still work (#446).
- Use the JavaScript wrapper and WebAssembly binary from this release together. The WebAssembly ABI remains 11. Native builds use Zig 0.17.1.
- Grasshopper 0.1.0-beta.6 includes the updated native libraries for Windows and macOS.

### Export controls

- Choose DXF layers, colours, units and geometry in the CLI and WebAssembly. For example, `slopifc convert model.ifc -o parts.dxf --dxf-layers product --dxf-units mm` writes one layer per product in millimetres. STEP can use automatic selection, B-Rep only or tessellation only (#453).
- GLB shares identical geometry across items and materials. Use `convert --mesh-preview` for a smaller, lossy display copy of dense or heavily repeated meshes. Simplification is opt-in (#451, #452).
- The CLI stages geometry report files before replacing them. OBJ comments report the full source record count even when WebAssembly loads a compact geometry view (#453).

### Geometry and repair

- `slopifc repair-geometry model.ifc -o repaired.ifc` writes a separate IFC copy. It can join split boundaries, recover mirrored placements, separate crossed prisms and ceiling regions, remove duplicate closures, and improve how other readers mesh bends and spline intersections. Review the result before using it for quantities or fabrication (#448, #449).
- Repair can split warped indexed faces with holes while preserving their directed boundaries and colours. It can also correct open swept-disk rails with a false closing transition (#450, #451).
- Indexed polygons with subdivided edges and holes get a second triangulation attempt when ear clipping stalls. A cutout can touch its outer boundary at one exact vertex. Nearly collinear corners no longer exaggerate a quad's measured warp. Thin triangles on planar faces and extrusion caps can use better interior diagonals (#450, #451).
- Opening cuts can use a watertight cutter without an explicit closed flag. Faceted hosts with back-to-back flaps can retry closure after removing zero-volume layers. Strict GLB export can preserve fine detail on distant extrusions by storing vertices relative to the solid's position (#449, #450).

### Performance and memory

- OBJ, DXF and STEP reuse temporary storage across products and share immutable meshes across placements. Best-effort OBJ and DXF release batches as they write. STEP streams tessellated points and packs merged face boundaries (#453–455).
- Native OBJ and DXF can prepare the next batch while writing. OBJ batches vertex formatting and overlaps regular file writes with conversion. Large polyface DXF and tessellated STEP exports format groups in parallel and write them in source order (#454, #455).
- Dense meshes use less temporary memory during point collection and shading. Native rendering batches crease normals and reuses shading workers. GLB releases duplicate uploads early. STEP scans and GLB writing use SIMD where available (#448–452).
- WebAssembly assembles downloads from immutable Blob parts. Python validates stream chunk sizes before delivery. .NET rents buffers sized for actual chunks (#453).
- Large OBJ material palettes export faster, especially when names collide. Small OBJ files start with a smaller normal table. Clash detection can skip mesh indexing when bounds rule out a finding (#448).
- STEP aggregate reads and multi-column queries skip redundant scans. Python tables use fewer temporary objects, and uncapped edit sessions can reuse GlobalId lookups (#448).

### Comparison and integration

- Model comparison accounts for inherited materials and project map alignment (#447).
- The native interface can also be built as a static WebAssembly library (#439).

## 0.4.0

### Editing and authoring

- Set scalar attributes by name and inspect live referrers. Update relationship members in one undoable batch. Typed edits check enumeration values and reference classes (#63, #438).
- Assign containers, types and materials in batches. Move elements between storeys with their owned parts. When removing products, choose whether to remove owned parts recursively and see which direct parts and ports survive (#376, #389, #392, #407, #420, #429).
- Wall edits preserve straight joints, face alignment and reference lines. Joined walls can move together. Gable and single-slope roof edits retain external through openings (#57–59, #354, #409, #410).
- Start projects with stable GlobalIds and optional units. Set the STEP file name and model view without overwriting unrelated header fields. Python and TypeScript reject unknown header keys (#92, #105, #400, #436).
- Select enumerated property values and preserve property metadata during edits. WASM reads project units for bounded and list properties. .NET can create quantity sets (#85, #104, #349, #366).
- Bulk builders accept assemblies without geometry, surface features, nested spaces, hollow round and rectangular profiles, polygonal face sets, CSG primitives and sectioned solids. Placement directions no longer contain negative zero (#62, #65, #73, #90).

### Bindings and Grasshopper

- Python adds BIM commands and transactional creation of distribution ports and connections. Bulk builders accept `bytes`, `bytearray` and byte `memoryview` columns directly and `create_typed_many` packs attributes in batches (#111, #112, #383, #424).
- .NET adds typed BIM commands, recognition, named attribute reads and `GetAttributes`. Replace several triangle bodies in one undoable edit (#355, #379, #425).
- TypeScript adds transactional creation, bulk reads and atomic cleanup. Generate GlobalIds without opening a model and set memory limits per transform plan (#49, #374, #377, #427).
- In Grasshopper 0.1.0-beta.5, **Create Roof** returns the gable roof's GlobalId and **Place Openings** returns the door's GlobalId when placing a door.

### Geometry and rendering

- Refresh eligible rigid placement edits by updating transforms. Smaller local coordinate frames keep round parts visible along long routes and preserve thin sloped parts far from the origin. Alignment sweeps retain sharp early bends and sectioned solids starting just before a joint (#52, #109, #114, #372, #391, #417).
- Draw planar curve-bounded surfaces with holes, spherical and toroidal B-rep faces, spline surfaces, curved surface generators, shell boundaries and additive projections. Sweeps support offset sections, bent spines, spline rails and bounded polynomial rails for swept disks (#73, #75, #91, #287, #333, #428, #434).
- Added circular centre lines, rounded crane rails, 2D B-spline profiles and filleted polygonal swept disks. Alignment sweeps handle rounded cant inputs, linear roll and lift transitions and vertical polynomial grades with a nonzero constant (#72, #73, #115, #125, #153, #264).
- Small sections retain their caps across project units. Rounded, slanted and densely sampled outlines tolerate short or nearly collinear edges. Thin hollow circles use matching inner and outer segment counts (#79, #83, #101, #116, #147, #205).
- Arc sampling, swept-disk joins and tapered extrusion cuts respect model precision at large offsets. Walls with grids of openings, thin curved plates and triangulated terrain can keep their cuts within the work limit (#51, #80, #82, #88, #113, #117, #292).
- Reuse named body colours and share matching styles within an edit session. Rendering handles more indexed colours and layer styles and applies the base colour once. GLB exports split normals at sharp edges (#54, #57–59, #77, #94).
- Measure closure, area and volume of drawn instances. Sample roof heights with TypeScript's `roofAtGeometry` or cast batches of rays with .NET's `FirstHits` (#367, #398, #399).

### Coordination and comparison

- Choose representations for geometry and independently for each side of a clash check. Python checks a single file or edited snapshot. Native, .NET and TypeScript can check separate georeferenced models in map metres (#381, #416, #431, #433).
- Read IFC2X3 map conversion and projected coordinate system properties. Python can place a project on a map in one undoable edit. Extraction preserves georeferencing, ports, groups and connections (#321, #426, #432).
- Clash depths account for local thickness at notches and hollow ducts passing through beams. Flush sheets and grazing contacts produce fewer false hard clashes. .NET preserves apostrophes and backslashes in clash metadata (#55, #119, #135, #251, #253, #259).
- Filter clashes by relationship and inspect the excluded pair count with TypeScript's `summary.excluded_pairs` or .NET's `ExcludedPairs`. The nonphysical filter also skips provision-for-void proxies identified by occurrence or type (#108, #132).
- Group repeated changes and trace material, profile, style and presentation layer changes to affected products. Merges retain compatible units, reuse matching materials and styles and can join matching spaces and spatial zones (#96, #356, #357, #403).

### Diagnostics and compatibility

- Locate malformed STEP records on open. Validation detects cycles in aggregation, placements and complex properties and checks inverse constraints such as multiple spatial containers. Inspect schema attributes without a model (#98, #375, #387, #405).
- TypeScript errors identify invalid columns, argument counts, abstract types, enumeration values and reference type mismatches (#107, #358).
- Large curved faces and solids can retry at coarser quality. Geometry reports identify unsupported surfaces, curves and directrices, non-planar faces, reduced quality and chord error for coarsened cuts (#103, #287, #359, #384, #435).
- Strict and batch errors distinguish scratch, mesh and swept-disk intersection limits. Coverage counts products with opening fallbacks even with detailed diagnostics off (#56, #88).
- Use the JavaScript wrapper and WASM binary from the same release. The WASM ABI remains 11.

### Performance

- The STEP reader scans dense lists in blocks when locating triangulated face indices (#440). Python allocates fewer ctypes objects for batches of named attribute edits (#441).
- Known regression on the Windows x64 viewer sample in #440. Compared with 0.3.0, `prepare_geometry` went from 4.92 to 7.18 ms with one worker and from 3.35 to 3.73 ms with default settings. The slowdown predates #440. These timings apply only to that sample and setup.
- Native libraries use SHA-NI when available on x86-64. Python `len(model)` and .NET `Count` and `EntityAt` use constant-time reads. Indexed lookups cover GlobalIds, property and quantity sets and geometry replacement. Batch removal rewrites each affected member list once (#60, #291).
- Identical extrusions and distant mapped parts share meshes. Workers can split occurrences of a shared shape. Deep translation chains require less repeated work. Geometry preparation reuses precision checks, skips distant openings and uses less memory for excavation cuts. Dense profiles use spatial indexes to triangulate and distinguish nested from overlapping holes (#69, #90, #100, #102, #240, #258, #288).
- Clash checks reuse connected components and narrow the search for parallel pipes, large ground meshes and overlapping triangles (#106, #118, #146, #289).

## 0.3.0

- Grasshopper: property, quantity and material keys are read from one table per model. On a model of 34,000 products the first key takes 0.8 s instead of 4.6 s and every later one 0.05 s instead of 2 to 3 s, and reading all of them needs less memory. A first request for up to 1,000 elements reads only theirs: on that model 0.2 s instead of 0.5 s, and 0.3 s instead of 0.7 s after each edit. Apply Edits then reads the elements it edits itself, 0.3 s on that model, when it has to find out the type of a value. In a valid file values, units, sources and order are unchanged. In a damaged one a record that cannot be read no longer fails the keys of every element. Some statuses differ there: a property set that cannot be read is left out instead of listed as `malformed`, missing properties come after the others of their set, and a property whose own unit is missing from the file gets the project's unit.
- Grasshopper: Open IFC no longer has a **Data only** mode, and IFC Diff no longer suggests it for large files. Opening a file fully is now faster and smaller than Data only was (0.4 s and 246 MB instead of 1.4 s and 291 MB on a model of 34,000 products). Definitions saved with it open as usual, and their geometry works.
- Grasshopper: Open IFC components on the same file share one model, so a second one costs a check of the file (0.2 s on a 187 MB file) and no memory. Reload, or a file saved again with the same bytes, keeps the model and nothing downstream recomputes. The model stays available while the file is checked.
- Grasshopper: Open IFC no longer stays at "Reloading" for ever when a part of the previous model fails to close. Errors name the type of the failure and its cause. IFC IDS Check and Write IFC no longer look at files on Rhino's UI thread, and IFC Preview no longer checks and measures its meshes again when only the highlight or the values change.
- Grasshopper: Write IFC and IFC IDS Check resolve a relative path beside a definition on a network share. They looked for `\\server\shareproject\out.ifc` instead of `\\server\share\project\out.ifc`.
- Grasshopper: a property or quantity in money shows its currency, such as `EUR`, instead of `IfcMonetaryUnit #61`.
- Grasshopper: IFC Preview joins the elements that look the same for drawing. On a model with 44,000 meshes a frame takes under 1 ms of Rhino's UI thread instead of 500 ms, also with a highlight, and with **Ghost others**, where it took 800 ms. Rhino needs a gigabyte less for that model.
- Grasshopper: IFC Preview shows the edges of highlighted elements and no longer every triangle, and a selected Preview no longer covers the model with green lines.
- Grasshopper and `SlopIfc.Rhino`: flat walls and slabs are shaded flat, also when baked. Meshes have separate corners where faces meet at 30° or more, so they have half as many vertices again, or up to twice as many, and the first Preview of a large model takes up to 0.5 s longer. They are as closed as before, and Breps are the same.
- WebAssembly: apps that use the package build with Next.js again, with webpack and Turbopack.
- WebAssembly: a parser worker or `slopifc.wasm` that does not load is reported with its URL and the cause, a worker
  that never starts no longer hangs the call, and the worker may live on another origin. The README has esbuild and
  CDN recipes.
- WebAssembly, breaking: opening, reading, geometry and validation calls refuse an option key they do not know, so a
  misspelt `expressIDs` no longer selects the whole model. Editing calls refuse a misspelt `expectedRevision`. Clash
  sets now spell it `expressIDs` too (was `expressIds`).
- WebAssembly, breaking: `ifcAttributeIndex` and `ifcEnumerationValues` moved to `@aectooling/slopifc-wasm/schema`.
  Editing reads the schema from the WASM module (ABI 11), so the package's main entry and its worker are each 450 KB
  smaller.
- WebAssembly: a page that only uses worker sessions no longer bundles the engine: 192 KB of JavaScript instead of
  906 KB. The engine loads the first time it runs on the page's own thread.
- WebAssembly: the package no longer ships source maps. They pointed at TypeScript files that are not in it.
- WebAssembly: one heap serves the whole module. It reuses freed memory for any later size and grows in larger steps. On a 187 MB model, JSON export and validation need less than half the WebAssembly memory, and OBJ export is more than three times faster in Chromium and Node, where growing memory is slow. Firefox speed is unchanged.
- Parsed files reserve what they need instead of up to 2.5 times as much, in every binding.
- WebAssembly: an edit that changes nothing adds no undo step and leaves the revision as it is, as in the other bindings.
- WebAssembly: `IfcCompareOwnerStats` no longer has `freeRegionBytes`; released stores return their memory to the heap.
- Fix wrong validation reports when several threads validate a freshly opened model at once. Reading a file no longer writes to it.
- Editing no longer slows down as a session grows, and setting one property on many elements takes time in proportion to their number, also when they all share one property set.
- Creating elements one at a time uses about 5 KB each instead of 70 KB, and stays fast as the model grows.
- **Breaking:** mutation results no longer report history bytes. Read them from `get_state()` (Python), `GetState()` (.NET) or `slopifc_native_edit_get_state` (C).
- File errors name the path and the cause, such as a read-only target or a missing folder. Column errors name the column.
- C, .NET and Python open a file several times faster and hold a third to a half of the memory: a 180 MB model opens in 0.17 s instead of 0.88 s and takes 324 MB instead of 907 MB. Opening indexes the records and leaves the values to the calls that read them. Opening and preparing geometry together takes about 0.8 s instead of 1.2 s. The first GlobalId lookup and the first geometry of a file build what they need, so each takes longer than a later one. Reading one value takes up to 0.1 µs more, and preparing geometry again on one thread about a quarter longer. Elements of a long list cost the same in every order.
- **Breaking (C, .NET, Python):** a malformed number, enumeration or nesting no longer stops a file from opening. The call that reads the value fails and names the record: `SLOPIFC_PARSE_ERROR` in C, `IfcException` in .NET, `RuntimeError` in Python. `validate` reports it as a parse failure. Files with damaged structure, records without an end, duplicate IDs or damaged strings still do not open, and the CLI still refuses all of them. Best-effort geometry and batches leave out the products that need a damaged record and name it in the report. Strict or unreported geometry, analytic and clash calls fail with the record.
- WebAssembly: a damaged value no longer draws a product at the origin or without a face. Best-effort geometry, also of an edited model, leaves out the products that need the record and names it. Strict preparation, preparation without diagnostics and OBJ and GLB conversion without them fail with an `IfcParseError` that names it. Analytic queries fail too.
- **Breaking (Python):** `query_analytic()` raises `ValueError`, as geometry does, when the file has a damaged value or an unsupported schema. It raised `RuntimeError`.
- A point with more than three coordinates uses its first three everywhere. Meshes left such a point out.
- Python: `psets()` and `table()` warn when they leave out malformed or dangling items, and `by_guid()` raises `MemoryError` instead of returning `None` when memory runs out.
- **Breaking (C):** `slopifc_native_type_counts` lists types in order of first use in the file. In the Python library, `slopifc_entity_query_value`, `_children` and `_numeric` return 9 for a malformed value and 10 for exhausted memory, and `slopifc_entity_get_attr_count` returns `UINT64_MAX` for a record that cannot be read.
- An open file may be read, validated and tessellated from many threads at once in C.
- WebAssembly: a file with complex entity instances no longer fails geometry preparation.
- Semantic queries on edited models and in WebAssembly report a property of a type outside the schema as `unsupported` instead of `wrong_type`.
- Refuse property records with missing attributes instead of reading past them.
- A `zigcconvert convert` that stops with an error leaves an existing output file as it was. Failed items still return status 3 and write the rest of the model.
- `zigcconvert` output appends when the shell opened the file for appending.
- A Python transaction that is begun and then dropped no longer locks the model.
- Read all property and quantity sets, or chosen attributes of many entities, in one call: `File.psets()` and `File.table()` in Python, `ReadProperties` and `ReadColumns` in .NET, and property and column tables in the C ABI. An occurrence's value wins over its type's in `psets()` and in `Find` on the .NET table. They work on parsed and edited models.
- **Breaking (Python):** every read of a closed file or of its entities raises `RuntimeError("file is closed")`, also when the close interrupts an iteration. Reads returned `""`, `0`, `[]` or `{}`, or raised `KeyError` or `AttributeError`. Geometry calls raised `ValueError`. `File.close()` no longer waits for reads on other threads.
- **Breaking (Python):** `.T.`, `.F.` and `.U.` are `True`, `False` and `"UNKNOWN"` in attribute reads, `get_info()` and `table()`, as they already were in `psets()`. They were `"T"`, `"F"` and `"U"`.
- **Breaking (Python):** a type name that no supported schema has raises `ValueError` instead of finding nothing. This covers `by_type`, `fast_by_type_ids`, `is_a`, `table`, `psets` and the `entity_types` of geometry. Read-only and editable models raise the same error for a type name or GlobalId of a wrong type or with a NUL, and for an unknown ID in `table` and `psets`.
- **Breaking (Python):** all calls check Express IDs in one way. They take entities of the file, integers and decimal strings, and refuse entities of another file, also as values of an edit. A wrong type raises `TypeError`, where some calls raised `ValueError`.
- Python: entities of one file with the same Express ID are equal and have the same hash.
- Python: text that is not UTF-8 no longer fails a read. It keeps its bytes as surrogate escapes, and writing it back raises a clear error.
- Python: reading one attribute takes between a quarter and two thirds of the time on one thread, `get_info()` less than half, and neither slows down beside a busy Python thread any more. `get_info()` on an edited model reads the record once.
- Python: open Windows paths of more than 260 characters, stay silent at interpreter exit with an open geometry iterator, and ship type information (`py.typed`).
- Remove the JSON `QuerySemantics` from .NET. Use `ReadProperties`, or `QuerySemanticBatch` for materials and project units.
- Prepare native geometry in parallel by default, with the same result for any number of workers. This covers whole models, selections, reports, strict mode and batches. Set `GeometryOptions.Workers` in .NET, `workers` in Python or `workers` in the C options to choose the number; 0 (`None` in Python) is automatic and 1 uses no threads.
- The scratch limit of a native batch iterator applies to each product, on whichever thread, and no longer to the iterator as a whole. What fits does not depend on other threads or on the mesh cache, and more products fit than before. The total can reach twice the limit per worker, and `memory()` reports it. The mesh cache now counts as scratch and not as context. Use one worker or a lower limit where the total must stay small.
- Strict geometry reports always name the reason and the product that failed. Both could be missing in the native bindings and in WebAssembly. Python messages say "geometry preparation failed:" again.
- Count the products with a body, those emitted and those left out in every geometry result, with diagnostics off too: `products_with_body`, `products_emitted` and `products_left_out` in C, `Products` in .NET and `products` in Python. CLI conversions print a warning when products are left out.
- Fix normals of mapped items whose last bit depended on whether the mesh cache had room, and batch boundaries that could depend on it.
- **Breaking, C:** one `slopifc_native_geometry_prepare` with a `SlopIfcGeometryOptions` struct replaces all other prepare functions, and one `slopifc_native_geometry_iterator_create` takes the same options with separate `SlopIfcGeometryBatchLimits`. The native and geometry ABI versions are 2, the Python library's is 8 and the render descriptor is 512 bytes. The Python library returns the same geometry statuses as the native library.
- **Breaking, Python:** `workers` defaults to `None` (automatic) instead of 1.
- **Breaking, .NET:** geometry failures always throw `IfcGeometryException`, a subclass of `IfcException`.
- Property and analytic queries finish on files whose nested sets share members. They used to run for hours or fill memory. A product that needs more than 131,072 property nodes or analytic items is `partial`, and what was left out has the status `depth_limit`.
- One element far from the rest no longer empties the model. When the middle of the model is too far from its products for `float32` placement, the origin moves to where most of them are, and only the strays are reported.
- Extra arguments of an IFC2X3 record are named by position, such as `_8`, and not after an IFC4 attribute.
- Python: an editable model names attributes that have no schema name `_0`, as a read-only model does, and not `0`.
- .NET: any number of threads may read one `IfcModel` at once. Reads no longer wait for geometry, validation or each other, and `Dispose` and finalizers wait for nobody.
- .NET: the native library also loads in self-extracting single files, `dotnet fsi` and PowerShell. When it is missing, the error lists the platform and the paths that were tried. The package is trimmable and works with NativeAOT; geometry reports and BIM commands failed there.
- .NET: `IfcEntityRef` compares by model and Express ID. All references of a model had one hash code, so a set of 8,000 took seconds.
- .NET: `IsA` on a live edit model no longer lists every entity of the type for each call, and attribute reads on edited models no longer go through JSON.
- .NET: `QueryAnalytic` indexes the openings of a model once and not in every call. It and `ProjectMetadata` take a cancellation token, and `QuerySemanticBatch` stops between products.
- **Breaking, .NET:** `IIfcReader.QueryAnalytic` and `IIfcReader.ProjectMetadata` have a `CancellationToken` parameter, and a missing native library is always a `DllNotFoundException`, also on platforms that the package does not support.
- **Breaking, C:** `slopifc_semantic_context_create`, `slopifc_analytic_query` and `slopifc_native_edit_project_metadata` take a nullable cancellation token before their outputs. Creating a semantic context builds its index, and queries on one semantic or analytic context may overlap. `slopifc_native_edit_value` and `slopifc_native_edit_is_a` are new.
- Slabs, walls and faceted elements keep their holes when there are many. A slab with 30 round or 100 square holes was missing, and a faceted face lost its holes. A slab with 1,000 round holes takes 0.4 s. The work for one face is limited, at about 1,300 such round or 5,000 square holes: a profile above that is left out with the reason `resource_limit`, a faceted face loses its holes as before.
- Products with very many items no longer disappear. One with more than some 8,000 mapped or 16,000 direct items was missing, and the time grew with the square of their number: 5,000 mapped items took 5.4 s and now take 0.02 s. A product whose items need more than the 96 MB of scratch memory is still left out, with the reason `resource_limit`.
- Saving an edited model to a path no longer reads the written file again to hash it. The byte count and SHA-256 come from the write. `save` takes about 40 % less time.
- After a save to a path fails, the old file is always in place and the model stays unsaved, also when memory runs out. A save that succeeds always marks the model saved.
- Saves of one process take turns while they check and replace the destination, also when their paths differ. A waiting save sees a cancellation when its turn comes. A path on a server that does not answer holds up only its own save. On Windows, a save no longer fails because `Identify` (.NET) or `slopifc_native_edit_path_identity` (C) looks at the same file. Opening a model from that path, or looking at it through a symbolic link, can still make it fail with `destination_in_use` or `replacement_failed`.
- **Breaking, C:** `slopifc_native_edit_mark_path_saved`, `_path_publication_status`, `_release_path_receipt` and `_drain_path_verifiers` are gone, with the receipt argument of both save functions, `verification_timeout_ms`, the `SLOPIFC_EDIT_PUBLICATION_*` states and the statuses 53, 60, 61 and 62. `SlopIfcEditPathOutcomeView` is 144 bytes and `SlopIfcEditPathTimings` 32. The edit ABI version is 3.
- **Breaking, Python:** `save()` has no `verification_timeout_ms`. `PathReceipt`, `InstalledNotAcknowledgedError` and `SupersededError` are gone, and `PathPublication` has no `publication`, `cause`, `generation`, `current_identity` or `receipt`.
- **Breaking, .NET:** `IfcEditModel.Save` returns `IfcExportOutcome`, which needs no `Dispose`. `IfcPathSave`, `IfcPathSaveReceipt`, `IfcPathSaveException`, `IfcPublication` and `IfcExportOptions.VerificationTimeout` are gone, with `Publication`, `Cause`, `Generation` and `CurrentIdentity` of the outcome, four of its timings and four `IfcEditErrorCode` members.
- **Breaking, CLI:** `zigcconvert session` has no `mark_path_saved`, `path_publication_status` and `release_path_receipt`, and `save` takes no `as`. The exit statuses 10 and 11 are gone, and the outcome JSON has no `publication` state and no `generation`.

## 0.2.3

- Restore missing frame and socket geometry, preserve thin shell faces and correct volumes for banked sweeps.
- Support IFC4.3 stations and sectioned solids. Improve opening cuts in inherited and faceted geometry.
- Align GlobalId and reference handling across bindings, and match IDS version, pattern, integer and tolerance rules.
- Preserve analytic STEP cylinders and handle conversion-based length units in exports.

## 0.2.2

- Improve wall opening meshes, including rotated and mitred walls, and handle polygonal clipping boundaries.
- Use the model origin by default for Python geometry, matching .NET and WebAssembly.
- Keep valid products in OBJ, STEP and DXF exports and update the WebAssembly build for 32-bit targets.
- Package the .NET 8 binding with native libraries for Windows, Linux and macOS.
