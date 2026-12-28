# Scaled representation maps

Prepared geometry can store the scale of an `IfcMappedItem` in the instance
matrix. For example, 5,000 copies of a metre-long rod with different lengths
now use one 46-point mesh. The local bounds describe that one mesh. Apply each
instance matrix to place it in the model, then restore the model origin for
world coordinates. Transform normals by the inverse transpose of the linear
part and normalize them. The non-rigid flag is `0x04`. Python's
`instance_mesh()` already performs these operations.

## How sharing works

The renderer keeps the source mesh local for measured triangulated and
polygonal face sets, faceted B-reps and eligible perpendicular extrusions.
It checks the composed map, including nested maps and the inverse mapping
origin. It can reuse the same mesh with or without a retained cache entry.
Product placement, material overrides and the final precision check belong
to each occurrence.

* Flat faces and straight rectangular or polyline profiles need no extra
  samples. Stretch along an extrusion's axis leaves both profile curves
  unchanged. The chord calculation uses the first two columns of the placed
  solid frame, which span the profile plane.
* For circles, hollow circles and ellipses, the renderer rounds the bound on
  profile stretch up to successive powers of two, starting at one with the
  same small rotation allowance used by rigid maps. Each level has its own
  mesh in the shared cache, the current product and the upload. A level can
  use more segments than a single exact-scale build. If it exceeds the
  requested segment limit, the original per-copy calculation decides.
* Before retaining a scale, the renderer accounts for the measured source
  error, conversion to binary32 metres and rounding of the linear transform
  over the mesh bounds. If the bound exceeds the precision budget, it bakes
  that copy from the source coordinates. Final checks still cover the actual
  upload, placement and batch origin for every copy.
* A faceted mesh can use a substitute normal when the sum of its incident
  area vectors is too small to normalize. A scaled copy of such a mesh is
  rebuilt so the normal is computed at the new size.
* Reflections, shear, subtraction of host openings and nonuniform scales
  with crease normals keep the baked path. The same fallback applies to
  unmeasured sources, unsupported profile enlargements and masters requiring
  an automatic midpoint. Other curved solids keep their previous sampling
  and sharing rules. World and text exporters retain their existing paths.

## Smooth shading under nonuniform scale

Default preparation keeps shared vertex indices for topology operations.
An extrusion stores one smooth normal per vertex, formed from the unit
normals of its incident source triangles. Instances transform that sum by
the inverse transpose and normalize the result. Under nonuniform scale,
the lengths of the transformed face normals differ. Normalizing each face
before summing, as a newly tessellated extrusion does, gives a different
weight to each face.

This can visibly change smooth shading at a sharp corner. In the test box
scaled by (3, 0.5, 6) and turned 90 degrees, the largest difference from
an independently built box is 51.34 degrees. The face directions and
winding agree. Use crease normals for sharp edges. In this mode the box
has 24 vertices, each with the normal of its face, and the scaled and
independently built boxes agree. GLB already uses crease normals.

## Reproduction

Build the local Python library and run the measurement from the checkout
root with NumPy installed. On Windows, add `-Dtarget=x86_64-windows-gnu`
to the build command.

```sh
zig build python -Doptimize=fast -j2
python -I docs/benchmarks/scaled-maps/measure.py
```

The script writes IFC4, reopens it and calls `prepare_geometry` with default
options. Run the same script against the library built at `2fe6ca7` for the
baseline. Bytes count the used vertex, normal and index data, with six
binary32 values per point and three 32-bit indices per triangle. They exclude
instance tables, allocation slack, parser and scratch memory.

| Workload | Instances | Meshes before → after | Points before → after | Bytes before → after |
| --- | ---: | ---: | ---: | ---: |
| Equal rods | 5,000 | 1 → 1 | 46 → 46 | 2,160 → 2,160 |
| Uniform scale | 5,000 | 5,000 → 3 | 315,600 → 200 | 14,908,800 → 9,456 |
| Length only | 5,000 | 5,000 → 1 | 315,600 → 46 | 14,908,800 → 2,160 |
| Tetrahedra at 1.5× | 1,000 | 1,000 → 1 | 4,000 → 4 | 144,000 → 144 |
| Synthetic wood | 7,338 | 7,338 → 36 | 1,467,600 → 7,200 | 47,021,904 → 230,688 |

The rods follow [issue #173](https://github.com/aectooling/slopifc/issues/173)
with radius 0.05 m and factors from 1 to just under 3. The wood is a
synthetic control with 3,669 plants, 18 source maps and two items per map.
Each plant has a rectangular trunk and a crown of 128 triangulated leaves.
Its scale lies between 0.85 and 1.15. The original forest file was unavailable.

The [focused tests](../../../src/slopifc/geom/scaled_map_test.zig) verify
endpoints, profile orientation, chord bounds, nested transforms, normals,
winding, bounds, opening volume and spatial batches. They also exercise
singular scales, insufficient segment budgets, a local cast whose error
would grow above 2 mm, cancellation at a distant map origin, a 50 km
extrusion, millimetre uploads and a tiny YZ triangle enlarged to a metre.
