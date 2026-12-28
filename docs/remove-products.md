# Remove several products in one edit

Run these examples from the repository root with the matching native library.
Both remove two walls from [rich.ifc](../testdata/rich.ifc) in memory.
The preview lists walls 9 and 11 for removal and containment relationship
10 for update. Passing the preview revision to the edit protects against
changes made between the two calls.

## Python

```python
import slopifc

with slopifc.open_for_edit("testdata/rich.ifc") as model:
    ids = [11, 9]
    plan = model.remove_products(ids, dry_run=True)
    print(plan.removed_ids, plan.updated_ids, plan.surviving_part_ids)
    result = model.remove_products(ids, expected_revision=plan.revision)
    assert result.applied and result.removed_ids == (9, 11)
    model.undo()  # Restores both walls and their containment.
```

## .NET

```csharp
using SlopIfc;

using var model = IfcEditModel.Open("testdata/rich.ifc");
ulong[] ids = [11, 9];
var plan = model.RemoveProducts(ids, dryRun: true);
Console.WriteLine(string.Join(", ", plan.RemovedIds));
Console.WriteLine(string.Join(", ", plan.UpdatedIds));
if (plan.SurvivingPartIds is { } parts)
    Console.WriteLine(string.Join(", ", parts));
var result = model.RemoveProducts(ids, expectedRevision: plan.Revision);
model.Undo();
```

Supply at least one product and list each ID once. A bad ID, stale revision
or surviving reference that blocks deletion leaves the whole selection intact.
The same cascade options apply as for single removal. Shapes still used by
surviving products stay in the model. The sorted result IDs include the
dependencies removed or updated by the cascade.

C callers can check `SLOPIFC_EDIT_FEATURE_REMOVE_PRODUCTS` before calling
`slopifc_native_edit_remove_products` in [the native header](../include/slopifc_native.h).

## TypeScript and WASM

With an editable model and a generated curtain wall, preview the removal
before publishing it. Pass the same cascade option to both calls.

```ts
const ids = [curtainWallId]
const options = { cascadeParts: false }
const plan = model.edit.previewProductDelete(ids, options)
console.log(plan.survivingPartIds)
const result = model.edit.removeProductsWithResult(ids, {
  ...options, expectedRevision: plan.revision,
})
console.log(result.revision, result.survivingPartIds)
model.edit.undo()
```

A four-column, two-row curtain wall leaves 17 members and 8 plates by
default. Set `cascadeParts: true` to remove exclusively owned parts
recursively, including nested distribution ports. Shared parts with
another surviving owner stay in the model. Both reports contain every
surviving direct part ID in ascending order, even when the preview
samples only 64 rows per group. An empty array means none survived.

`removeProducts(ids, options)` still returns a revision as a `bigint`.
Local and worker sessions expose the same methods asynchronously.
With older WASM binaries, default removal still works and preview omits
`survivingPartIds`. Detailed removal and requests to cascade parts fail
before publication when the binary lacks support.

## Which parts stay in the model?

Single and bulk product removals report `surviving_part_ids` in Python and
`SurvivingPartIds` in .NET, both in previews and after publication. These
sorted, unique IDs identify live `IfcProduct` records that lost a direct
owner during this removal. For example, removing a stair can leave its
flights in place. Removing a generated gable roof can leave both slabs.

| Removed owner | Relationship | Surviving products reported |
| --- | --- | --- |
| `RelatingObject` | `IfcRelAggregates` or `IfcRelNests` | Direct members of `RelatedObjects` |
| `RelatedElement` | `IfcRelConnectsPortToElement` | `RelatingPort` |

A product qualifies even if it still has another owner or storey. A
grandchild whose link to its parent remains intact does not qualify.
Removing one member does not report its siblings. Spatial containment,
fillings, shared definitions and geometry alone never qualify.

The report accounts for the whole selection and all cascades. For example,
an IFC2X3 port removed to satisfy a mandatory inverse is absent. Reporting
adds no deletions, touched records or undo steps. To remove selected parts
too, include their IDs alongside the owner in a new bulk preview and check
that preview before publishing.

An empty tuple or list means no qualifying product survived. Older native
libraries and other operations return `None` in Python or `null` in .NET.
C callers can test `SLOPIFC_EDIT_FEATURE_SURVIVING_PART_IDS` before calling
`slopifc_native_edit_result_surviving_part_ids`. The array belongs to the
result and stays valid until the result is released, even after model close.

## Remove owned parts too

Use the same options for preview and publication. For example, to remove a
stair and its flights in Python, given an open model and a stair ID,

```python
plan = model.remove_product(stair, cascade_parts=True, dry_run=True)
print(plan.removed_ids, plan.updated_ids, plan.surviving_part_ids)
result = model.remove_product(stair, cascade_parts=True, expected_revision=plan.revision)
```

In .NET, combine the flag with the usual actions. The bulk example also
removes the slabs of a generated gable roof.

```csharp
var flags = IfcRemoveProductFlags.Default | IfcRemoveProductFlags.CascadeParts;
var plan = model.RemoveProducts([stair, roof], flags, dryRun: true);
var result = model.RemoveProducts([stair, roof], flags, expectedRevision: plan.Revision);
```

Both single and bulk calls accept the option. It is off by default and
requires relationship cleanup. C callers should check
`SLOPIFC_EDIT_FEATURE_CASCADE_PARTS` and pass `31u | SLOPIFC_EDIT_REMOVE_CASCADE_PARTS`.
The flag is 64 and zero still selects 31. Python and .NET reject requests
for this option if the loaded native library lacks the feature.

The planner follows `IfcRelAggregates` and `IfcRelNests` from a non-spatial
product to its non-spatial product members, recursively. That includes
curtain wall members and plates, ceiling trim and nested distribution ports.
A surviving aggregate, nest or `IfcRelConnectsPortToElement` owner keeps
the part and its subtree. Removing all eligible owners together can therefore
remove more parts than removing just one. Explicitly selected products are
always submitted for removal, even when shared. Listing a part alongside
its owner is allowed. Repeating an explicit ID is still an error.

Storey containment and port connections are cleaned up as relationships.
They never select products for removal. A part with its own containment
can still be removed. Spatial products neither start nor extend the cascade.
A legacy port-to-element link alone keeps its existing behavior, including
mandatory inverse checks in IFC2X3. Openings and fillings retain their own
cascade flags. Parts of a removed filling are eligible too.

The opt-in planner reads the staged ownership relationships once and uses
temporary memory proportional to their endpoints. Malformed ownership
attributes that prevent a reliable count can refuse the operation even
outside the selection. A cycle that still has owners inside it stays in
place unless the selection breaks the cycle. Check the direct survivor
report before publishing. The preview and the edit run the same reference
checks and the entire edit takes one undo step.

## Reproduce the timing

Build the Python library and run the [benchmark](../bench/python/remove_products.py).
On Windows add `-Dtarget=x86_64-windows-gnu` to the build command.

```sh
zig build python -Doptimize=fast
python bench/python/remove_products.py --boxes 5000 --remove 500 --repeat 3
```

Each run opens identical IFC4 bytes and removes one extra box to warm the
indexes. Only the next 500 removals are timed. The script checks that both
paths save identical bytes and that the batch adds one undo step.
