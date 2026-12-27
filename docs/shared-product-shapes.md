# Sharing product shapes

Use the same `IfcProductDefinitionShape` ID for products that should share
all their representations. A change to the shared definition affects every
product that references it. Use different IDs when products need different
geometry. The builder does no geometry comparison.

In IFC4 and IFC4X3, supply one definition per row, either already in the
model or created earlier in the transaction. An `IfcShapeRepresentation`
or an `IfcMappedItem` alone is insufficient. The builder rejects missing
or deleted definitions, zero IDs and IFC2X3 batches. It still generates a
local placement for every row and groups relationships by parent and kind.
See the [Python](python.md#share-a-shape-between-products) and
[.NET](../packages/dotnet/README.md#share-a-shape-between-products) examples.

## File size with repeated floor panels

The following measurements use the .NET builder and the full uncompressed
IFC4 output of `SaveBuffered`. Both runs use the same placement generation.

| Panels | Item ranges (bytes) | One shared definition (bytes) | Reduction |
| ---: | ---: | ---: | ---: |
| 50,000 | 17,399,985 | 11,150,110 | 35.9% |
| 200,000 | 70,711,246 | 45,509,108 | 35.6% |

To repeat the comparison, bootstrap a storey and create a single mapped
item for a 0.6 × 0.6 × 0.03 m rectangular extrusion. Create one
`IfcElementAssembly` per 1,000 panels, spaced 4 m apart vertically. Within
each assembly place a 100 × 10 grid of `IfcCovering` products at 0.6 m
intervals. Set each name to `Panel` and the predefined type to `FLOORING`.

* With item ranges, repeat the mapped item ID once per row and use offsets
  from zero through the panel count.
* With shared shapes, create one Body `IfcShapeRepresentation` of type
  `MappedRepresentation` containing the item. Wrap it in one
  `IfcProductDefinitionShape` and repeat that definition's ID in `Shapes`.

The second run saves two records per panel after the initial pair. Both
runs write a point, an axis placement and a local placement for each panel.
The larger reduction in [issue #298](https://github.com/aectooling/slopifc/issues/298)
also reused points and axes across assemblies.
