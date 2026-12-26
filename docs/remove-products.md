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
