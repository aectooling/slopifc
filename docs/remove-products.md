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
    print(plan.removed_ids, plan.updated_ids)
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
