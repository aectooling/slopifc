# Combining geometry in one Body

`add_products` chooses a representation type for each nonempty slice of
`items` delimited by `item_offsets`. `add_mapped_items` makes the same choice
for its shared source. Supply the item IDs in any order. The builders keep
their order in the file and choose the same label for every permutation.

For example, given an extruded plate, a swept tube and a closed triangle mesh,
this batch creates two products with one Body each.

```python
model.add_products({
    "type_names": ["IfcBuildingElementProxy"] * 2,
    "names": ["Bracket", "Assembly"],
    "containers": [ids.storey] * 2,
    "body_context": ids.body_context,
    "owner_history": ids.owner_history,
    "placements": [[0., 0., 0.], [2., 0., 0.]],
    "items": [plate, tube, plate, tube, mesh],
    "item_offsets": [0, 2, 5],
})
```

The builders apply the schema's `IfcShapeRepresentationTypes` rule to all
items together. A single kind retains its usual label, such as `SweptSolid`
for ordinary extrusions and revolutions.

| Items in one Body | IFC2X3 | IFC4 and IFC4X3 |
| --- | --- | --- |
| Extrusion and swept disk | `SolidModel` | `AdvancedSweptSolid` |
| Extrusion and closed mesh from `add_triangle_meshes` | `SolidModel` | `SurfaceOrSolidModel` |
| Extrusion and faceted B-rep | `SolidModel` | `SolidModel` |
| Faceted B-rep and shell-based surface model | `SurfaceModel` | `SurfaceOrSolidModel` |
| Tessellation and face-based surface model | Tessellation unavailable | `SurfaceModel` |
| Boolean clipping result and ordinary boolean result | `CSG` | `CSG` |

In IFC2X3 the mesh builder writes a closed mesh as a faceted B-rep.
An open surface model cannot share a Body with an extrusion in that schema.

To instance a composite shape, pass the original geometry IDs together in
`add_mapped_items` and use the returned mapped item IDs in products. Pass
`representation_map` on subsequent calls to reuse the same source. A mapped
item can share a Body only with other mapped items.

If no type fits the entire row, the call fails with `invalid_representation`
and `MixedRepresentationTypes` on the first item that rules out the remaining
types. Product errors include the row index. The batch publishes no changes.
Duplicate IDs within a row and unsupported items remain invalid.
