# Grasshopper persona workflows

For SlopIfc **0.1.0-beta.1**, Rhino **8.21+ / .NET 8**. Install the prerelease
`slopifc` package with Rhino's PackageManager, then open one definition:

| Definition | Task | Bundled sample result |
| --- | --- | --- |
| [explore-model.ghx](explore-model.ghx) | Browse Spatial Tree, select a storey, inspect Previous/Next; preview by Storey with inspected Element highlighted | Level 1: two walls and one slab |
| [qa-missing-property.ghx](qa-missing-property.ghx) | Select Walls, read FireRating, Filter missing; identity-aligned Values preview, red missing and ghost others | 1 missing / 3 walls (#120 missing) |
| [design-context.ghx](design-context.ghx) | Select Walls + Slabs on Level 1, transform meshes to original placement; prepare IFC Bake | Three world meshes around (100, 200) metres; Bake waits for Button |
| [quantities-schedule.ghx](quantities-schedule.ghx) | Group Walls by Storey, read NetSideArea, Mass Addition per branch with units | Level 1: 22 m²; Level 2: 8 m² |
| [bake-by-storey.ghx](bake-by-storey.ghx) | Focused full-model bake with World, layered identity metadata and explicit Button | Four physical elements, no automatic bake |
| [fill-fire-rating.ghx](fill-fire-rating.ghx) | Paste GlobalId and FireRating columns, Find Element, Set Property (only fill where missing), Apply Edits, Write IFC | #120 gets `30min`; #20 keeps `60min` (skipped: has value); `fire-rated.ifc` on Write |
| [rename-storeys.ghx](rename-storeys.ghx) | Select storeys, read Name, Replace Text, Set Attribute Name, Apply Edits, Write IFC | `Storey 1`, `Storey 2` in `renamed.ifc` on Write |
| [review-two-drops.ghx](review-two-drops.ghx) | Open two drops, IFC Diff, preview Removed from drop 1 and everything from drop 2 by Change, read Diff Details | 5 changed, 1 added, 3 removed, 3 unpaired; partial attribute and relationship coverage |
| [create-from-rhino.ghx](create-from-rhino.ghx) | New IFC, Create Elements from internalized Breps and a mesh, Set Property, Apply Edits, then Geometry, IFC Preview, Validate IFC and Write IFC | An IFC4 wall, column and desk on two storeys; valid; `created-from-rhino.ifc` on Write (no file to open). The internalized shapes are in metres: use a metre Rhino document, or set your own |
| [bim-ids-clash.ghx](bim-ids-clash.ghx) | New IFC, Create Walls from an internalized rectangle, Place Openings, Create Slabs with a void, Create Spaces, then IFC IDS Check (inline IDS XML), IFC Clash Check and Validate IFC | Four joined walls, a door and three windows, a slab and room 101 "Living"; both IDS specifications pass; no clashes; valid (no file to open). The internalized curves are in metres: use a metre Rhino document, or draw your own |
| [qa-fix-missing-psets.ghx](qa-fix-missing-psets.ghx) | Filter walls missing Pset_WallCommon.IsExternal, Set Property with grafted keys and values, check the edited model, Write IFC | Three walls get IsExternal false and LoadBearing true; the check is empty; `qa-fixed.ifc` on Write |

Every definition has numbered groups and scribbles. **Path is blank on purpose**.
Right-click **Open IFC → Choose IFC file…** and select your file, or the packaged
`misc/planar-opening.ifc`. In this repository choose [demo.ifc.txt](https://github.com/aectooling/slopifc-public/blob/main/examples/grasshopper/demo.ifc.txt)
using **All files**. The Yak package puts these definitions beside the sample in
`misc`, with this guide named `EXAMPLES.md`. Nothing uses a saved absolute path.

The sample extends the planar wall/through-opening fixture with two storeys,
three walls and a slab. Walls #20/#121 have FireRating `60min`/`90min`; #120 lacks
it. All walls have `Qto_WallBaseQuantities.NetSideArea`, explicitly in m²:
10 + 12 on Level 1, 8 on Level 2. These are authored schedule values, not areas
recomputed from meshes. The project length unit is metres.

For your file, edit `Level 1` to a real storey name and pick the exact property/
quantity key. Check Found/Source/Units before accepting a total; missing quantities
are not zero and mixed units require normalization. Preserve schedule branches.
Geometry preview is hidden so IFC Preview draws once. Value elements is always
the same selection used for Property Value; null slots must stay aligned.

World meshes applies Geometry's World transform once for downstream design.
IFC Bake instead takes the original meshes and World separately: do not transform
twice. No example bakes until its Button is pressed. Read Geometry's Summary for
coverage, including skipped/partial products.

The former view-everything, inspect-properties and walls examples are folded
into explore-model/design-context; filter-walls is replaced by the QA workflow.
The tutorial and complete contracts are in the
[plugin README](https://github.com/aectooling/slopifc-public/blob/main/packages/dotnet/SlopIfc.Grasshopper/README.md).

From the repo root, regenerate and check the saved definitions in a licensed
headless Rhino host:

```powershell
dotnet run --project packages/dotnet/SlopIfc.Grasshopper.Tests -c Release -- --rhino "C:/Program Files/Rhino 8/System" --examples examples/grasshopper
dotnet run --project packages/dotnet/SlopIfc.Grasshopper.Tests -c Release -- --rhino "C:/Program Files/Rhino 8/System" --check-examples examples/grasshopper
```

ExampleChecks opens every shipped `.ghx`, supplies the sample, solves it and
asserts key results, units, tree paths, Inspector navigation, placement and that
the bake Button stays idle on open.

### Edit and write: fill-fire-rating, rename-storeys, qa-fix-missing-psets

Each builds edits as data, applies them once with Apply Edits and ends in
Write IFC. **Nothing writes until you press the WRITE bar** on Write IFC: not
opening the definition, not recomputing. Path is relative, so it resolves
beside the saved definition; save the definition first or give an absolute
path. Write IFC's Summary shows what was written and its SHA-256.

- **fill-fire-rating** stands in for a spreadsheet: paste one GlobalId per
  line and one rating per line into the two panels. Find Element returns a
  null for a row that matches nothing, and Set Property skips and counts it.
  With Only fill where missing, a wall that already has a rating keeps it.
  The values are fixed, so you can also write over the source with Allow
  overwriting a source file.
- **rename-storeys** derives the new names from the current ones (Level →
  Storey), so write to a new path: re-applying a derived edit to its own
  output would rename again.
- **qa-fix-missing-psets** grafts the keys and the values (two Boolean
  toggles), so each key is one branch and the matched walls broadcast to
  both. The second Select and Filter read Apply's Model: the check before
  the write must be empty.

The sample's GlobalIds are 22 characters (`1wallmissing0000000000` for #120),
as IFC requires and edit targets need.

### review-two-drops.ghx

Reviews what changed between two consultant drops. Open `misc/drop-1.ifc`
and `misc/drop-2.ifc` from the Yak package; in this repository,
`scripts/make-diff-example --out FOLDER` writes them from the LFS sample
(they are not committed). IFC Diff compares them; drop 1's Geometry takes only
the Removed elements and drop 2's takes everything, both with Coordinate to
origin off so they share a frame; IFC Preview colors them by Change from IFC
Diff's Elements and Status. Diff Details lists each change with its Before
and After.

Drop 2 is derived from a 3.2 MB sample by
[`scripts/make-diff-example`](../../scripts/make-diff-example), which is
deterministic: three walls renamed, one moved and one given a conflicting
property set (changed); two doors deleted (removed); a wall copied under a
new GlobalId (added); and one beam given another's GlobalId (both beams
unpaired, the first's own GlobalId removed, and the relationships that list
them partial). The legend counts meshes: the two doors are 21 of the 23
removed.

### analytic-overview.ghx

Exact centre lines and room volumes, with Source/Reference/Status visible.
Choose a model on Open IFC (blank path is portable). Geometry's World output
places the analytics over rebased meshes; Spaces enables room meshes. Auto
chooses class-specific records; change Kind and Source through text or the saved
menu picker. The bundled sample supports slab outlines; wall axes can be unsupported. It has
no rooms or columns, so use a room-bearing model to see prism volumes.
Ordinary GH Bake restores true placement and IFC identity. IFC Bake curve input
is a follow-up.
