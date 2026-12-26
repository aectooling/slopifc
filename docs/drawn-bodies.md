# Measuring drawn bodies

`Geometry.bodies()` measures the triangles in a prepared snapshot. It works
on a whole drawing or on a batch from `iter_geometry()`, even after closing
the file and iterator.

```python
import slopifc

with slopifc.open("model.ifc") as model:
    drawn = model.prepare_geometry()

facts = drawn.bodies()
ids = drawn.entities.express_ids[drawn.instances.entity_indices]
for k, product_id in enumerate(ids):
    print(product_id, facts.area[k], facts.volume[k] if facts.closed[k] else "no volume")
```

The returned `slopifc.BodyTable` has one row per instance, in exactly the
order of `drawn.instances`. Each column is a read-only NumPy array.

| Column | Type | Meaning |
| --- | --- | --- |
| `closed` | `bool` | The triangles form a closed, consistently oriented surface with nonzero net volume. |
| `area` | `float64` | Total triangle area in m², including the sides of cuts and any open faces. |
| `volume` | `float64` | Absolute net signed volume in m³ when closed, otherwise `NaN`. |

A product may have several instances. For example, separate representation
items or face colours can produce separate rows. The check treats each row
independently, so a partition of a closed product can be open. It does not
join partitions or sum quantities by product or material.

## What gets measured

The default drawing includes opening subtraction. Set
`GeometryOptions(subtract_openings=False)` to measure the uncut drawing.
Check `drawn.products.opening_fallbacks` for products whose requested cuts
could not all be applied. Tessellation quality and the precision of the
render buffers affect the numbers, particularly on curves. For example,
the closed 3 × 3 × 1 m frame with a 1 × 1 m through-hole in
[#307](https://github.com/aectooling/slopifc/issues/307) has 32 m² of
surface and 8 m³ of volume. Removing its first triangle leaves 30.5 m²
and no volume.

Shading can split one point into several vertices. The check matches their
exact local XYZ coordinates, treating positive and negative zero alike.
There is no distance tolerance or repair. Every edge must occur exactly
twice, once in each direction, and the triangles around each point must
form one fan. Empty meshes, zero-area triangles, pinched vertices and
collapsed placements fail the check. The test does not detect geometric
self-intersections or infer how disconnected shells nest. Shell winding
matters because their signed volumes are added before taking the absolute
value. A reversed inner shell therefore subtracts a cavity.

The first call computes topology and local measurements once per shared
geometry and caches the table on the snapshot. Computation uses double
precision around a local vertex, independent of placement translations
and model rebasing. Volume scales by the absolute determinant of the
linear transform. When rounding could obscure whether the net volume
or determinant is zero, the check recomputes it exactly from the render
buffers. There is no minimum volume cutoff.

Uniform scale multiplies area by its square. For other
transforms, the calculation reuses the face area vectors and caches the
area for each distinct linear transform. No measurement work or extra
mesh storage is needed during geometry preparation.
