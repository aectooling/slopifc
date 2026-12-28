# Inspect a schema without opening a model

Look up an IFC entity before writing it to another release. For example,
`IfcMaterial` has only `Name` in IFC2X3. In IFC4 and IFC4X3_ADD2 it also has
optional `Description` and `Category` slots. A query for `IfcRoad` succeeds
only in IFC4X3_ADD2.

## Python

```python
from slopifc import ifc_attributes, ifc_entity_info, ifc_enumeration_values

material = ifc_attributes("IfcMaterial", "IFC4")
assert [a.name for a in material] == ["Name", "Description", "Category"]
assert material[2].optional and material[2].type_name == "IfcLabel"
assert ifc_entity_info("IfcRoad", "IFC2X3") is None

unit = ifc_entity_info("IfcSIUnit")
assert unit.supertype == "IFCNAMEDUNIT" and not unit.abstract
assert unit.attributes[0].derived
prefix = unit.attributes[2]
assert prefix.kind == "enumeration"
assert "MILLI" in ifc_enumeration_values(prefix.type_name)
```

## .NET

```csharp
using SlopIfc;

var schema = IfcEditSchema.Ifc4;
var material = IfcEditModel.IfcAttributes(schema, "IfcMaterial");
var category = material?.FirstOrDefault(a => a.Name == "Category");
Console.WriteLine(category?.TypeName); // IfcLabel

var root = IfcEditModel.IfcEntityInfo(schema, "IfcRoot");
Console.WriteLine(root?.Abstract); // True
```

## TypeScript

Import the static schema entry point. These queries need no WASM runtime.

```ts
import { ifcAttributes, ifcEntityInfo } from '@aectooling/slopifc-wasm/schema'

const stairs = ifcEntityInfo('IfcStairFlight', 'IFC2X3')
console.log(stairs?.attributes[8]?.name) // NumberOfRiser
const coordinates = ifcAttributes('IfcCartesianPointList3D', 'IFC4')?.[0]
console.log(coordinates?.typeName) // IfcLengthMeasure
console.log(coordinates?.aggregates.map(d => [d.lower, d.upper])) // [[1, null], [3, 3]]
```

## Reading the result

Entity lookups ignore ASCII case. Python and TypeScript default to IFC4
and accept IFC2X3, IFC4, IFC4X3_ADD2 and the aliases IFC2X3TC1, IFC4ADD2
and IFC4ADD2TC1. In .NET use `IfcEditSchema.Ifc2X3`, `Ifc4` or `Ifc4X3`.
An unsupported schema raises an edit error in Python and .NET. TypeScript
returns `undefined`.

The legacy TypeScript helper `ifcAttributeIndex` treats any release beginning
with `IFC4X3` as `IFC4X3_ADD2`. For example, it finds `IfcRoad.Name` at
index 2 for `IFC4X3_DEV`. The inspection functions `ifcEntityInfo` and
`ifcAttributes` return `undefined` for that unsupported release. Use
`IFC4X3_ADD2` to get consistent results across all three functions.

An absent entity, including a defined value type such as `IfcLabel`, returns
`None`, `null` or `undefined` respectively. A known entity with zero slots,
such as `IfcRepresentationItem`, returns an empty sequence from the attribute
query. The full entity result gives its uppercase STEP name, abstract flag,
direct supertype (null for a root) and the same ordered attributes.

Attributes include inherited slots, root first. The sequence index is the
zero-based STEP position. Inverse attributes and new computed properties
have no slot. When DERIVE replaces an inherited slot, `derived` is true and
the slot takes `*`. The `optional` flag reports the explicit declaration.

The following field names use TypeScript spelling. Python uses `type_name`
and .NET uses PascalCase throughout.

| Field | Meaning |
| --- | --- |
| `name` | EXPRESS attribute name |
| `typeName` | Declared value or element type, preserving named aliases such as `IfcPositiveLengthMeasure` |
| `kind` | Resolved element kind, one of `entity` (reference), `enumeration`, `select`, `number`, `integer`, `string`, `boolean`, `logical` or `binary` |
| `aggregates` | Dimensions from outermost to innermost. Each gives `kind` (list, set, array or bag), `lower`, `upper` (null if unbounded) and `unique`. Empty for a scalar. |

For example, `IfcSite.RefLatitude` retains the name `IfcCompoundPlaneAngleMeasure`
and resolves to a list of three or four integers. For an enumeration, pass
its declared name and the same schema to the enumeration-values API.

## Native and generated metadata

Check `SLOPIFC_EDIT_FEATURE_SCHEMA_INSPECTION` (bit 45) before calling
`slopifc_native_edit_entity_info`. The result owns its JSON bytes until
released. Older binaries keep their existing editing and enumeration APIs.
The new Python and .NET queries report unsupported operation on those binaries.

Regenerate the TypeScript tables together with
`python packages/wasm/scripts/generate-edit-schema.py`. The inspection rows
use the generated entity order. With the Python binding and IfcOpenShell
installed, run `python packages/python/tests/verify_schema_oracle.py` to
check every bundled release.
