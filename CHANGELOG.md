# Changelog

## Unreleased

- Core performance: add runtime x86_64 CPUID SHA-NI dispatch in baseline libraries, batch `removeProducts` member-list rewrites once per relationship, make `.NET` `EntityAt`/`Count` and Python `len(model)` O(1) via `slopifc_native_edit_read_state`, index `ReplaceProductGeometry` holder lookups across base and bulk rows, cache product property-set assignment indexes for `psets([id])`, and keep `addPropertySet`/`addQuantitySet` GUID and occurrence-name checks O(1) (#268, #271, #254, #237, #137, #129).
- Localized planar CSG cuts, multi-level spatial plane-hash indexing, windowed plane-pair tracing, and face-backed opening intersection pre-checks allow large triangulated ground meshes and thin curved plates with hundreds of openings to cut cleanly within the per-product work budget (#133, #148).
- `IfcAdvancedBrep` faces on an `IfcSphericalSurface` or an `IfcToroidalSurface` are drawn, with or without a seam and with any holes. A record for a face that cannot be drawn names its surface or curve (#255).
- `IfcSweptDiskSolidPolygonal` rounds its corners with a `FilletRadius` (#125).
- A solid with several large curved faces is drawn coarser instead of left out when it exceeds its limits, and one large face no longer depends on how late it does (#122).
- Clash detection adds a cached vertex-bounded PCA cylinder broad-phase filter for oblique parallel pipes, localizes crossed-pair vertex probing to overlapping BVH leaves on large meshes, and measures through-obstruction depth when a thin-walled hollow duct passes through a solid beam (#119, #146).
- Unmapped identical `IfcExtrudedAreaSolid` elements share canonical local-frame master meshes via content-addressed structural auto-instancing (retaining rigid `Position` placements in `f64` and per-instance item provenance), and multi-hole profile validation, hole-separation checks, bridging, ear clipping, and failure classification use 2D AABB BVHs to eliminate quadratic scaling and classify nested/overlapping holes accurately beyond 90–2,000+ holes (#123, #90).
- Alignment sweeps preserve sharp bends near the start at map coordinates, accept 6-decimal cant lift/direction tolerances, interpolate roll and lift linearly across continuous `IfcLine` cant transitions, and accept nonzero constant terms in `IfcPolynomialCurve` vertical grades (#114, #115, #153, #264).
- Tapered extrusions evaluate exact `f64` operands in CSG Booleans at any product offset and compact short stored sides within declared context precision; thin circular hollow profiles match inner/outer chord counts at coarse curve quality (#113, #117, #147).
- Slanted extrusions with near-collinear corners and wavy profiles above 256 points (up to 4096 vertices with stack-256 fast paths) render cleanly, off-origin mapped parts retain shared instancing via localized masters, and distant faceted-brep/surface-model openings are culled before allocation without tripping per-product resource limits (#116, #205, #240, #258).
- Clash detection accelerates large ground meshes with nearer-child-first BVH distance and ray traversal, excludes `PROVISIONFORVOID` proxies/types under `ignoreNonPhysical`, avoids false hard clashes on flush open surfaces and grazing contact spikes, and preserves apostrophes and backslashes in .NET clash metadata (#118, #132, #135, #251, #253, #259).
- Python bulk builders pass `bytes`, `bytearray` and byte `memoryview` columns directly without element-by-element checks, and `create_typed_many` packs attributes and reuses a scratch decode arena (#111, #112).
- Clash containment checks weld connected components once per mesh instead of casting a ray for every triangle corner, and expose named `ignore*` switches plus `excluded_pairs` in TypeScript and .NET (#106, #108).
- Thin sloped parts far from the model middle and `IfcSectionedSolidHorizontal` solids starting just before an alignment joint are no longer dropped due to float32 quantization (#52, #109).
- Strict and batch geometry errors name the per-product limit reached (`product_scratch_limit`, `product_mesh_limit`, `sweep_intersection_limit`), and TypeScript transaction and bulk-builder errors report offending enum values, expected/received reference types, abstract types, arity counts and columns (#56, #107).
- Bulk builders accept empty-representation assemblies, `IfcSurfaceFeature`, nested spaces, hollow circular/rectangular swept profiles, `IfcPolygonalFaceSet`, CSG primitives and sectioned solids; 2D B-spline profiles and composite B-spline rails are now drawn (#62, #73, #90).
- Rounded piers and outlines with very short edges now retain their extrusion when endpoint rounding stays within model precision (#79, #101).
- Geometry preparation avoids repeated precision checks on distant swept disks and uses less memory for large excavation cuts (#100, #102).
- Large spline faces can retry with coarser display sampling and report the reduced quality. Product diagnostics distinguish scratch, mesh and swept-disk intersection limits (#103, #56).
- Added circular centre lines, rounded crane rails, spline rails for swept disks, curved surface generators and linear cant transitions (#72, #73).
- Header stamps can set model view descriptions and preserve other header fields. Unknown keys are rejected in Python and TypeScript (#105).
- WASM reads project units for bounded and list properties. .NET can create quantity sets (#104, #85).
- Bootstrap accepts stable GlobalIds. BIM creation can reuse named body colours, and bulk placement directions no longer emit negative zero (#92, #59, #65).
- Typed edits check enumeration members and reference classes. Validation now counts constrained inverse relationships, including multiple spatial containers (#63, #98).
- Walls with large grids of rectangular openings keep their cuts. Geometry coverage includes a count of products with opening fallbacks even when detailed diagnostics are disabled (#88).
- Fine arc sampling, distant solids and swept-disk joins respect the precision of the geometry more consistently (#51, #80, #82).
- Repeated small authoring operations use indexed GUID and property lookups. Geometry preparation distributes occurrences of a shared shape across workers and accelerates triangulation and deep translation chains (#60, #69, #90).
- Wall joins handle face justification and remove superseded private geometry. Equal body colours share a style within an editing session, and rendering no longer repeats the base colour as a diffuse multiplier (#57–59).
- Added transactional creation in TypeScript, BIM commands in Python, named attributes and additional BIM options in .NET, and expanded property and quantity editing (#47, #48, #66, #85, #92).
- Rendering now supports additional profiles, sweeps, shell boundaries, alignment segments and additive projections. Indexed colours and layer styles have wider coverage. GLB exports split normals at sharp edges (#54, #72, #73, #75, #77, #91, #94).
- Hard clashes now account for the local thickness of overlapping solids. A wall that barely enters the notch of an L-shaped slab no longer reports the full slab thickness as penetration (#55).
- Small extrusions retain their end caps across project units, including kilometre files. This also fixes missing circular and I-shaped sections (#83).
- Semantic comparison follows material and profile properties, item styles and presentation layers back to the products they describe. Changes to density, inertia, colour and layer names now appear in comparison results (#96).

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
