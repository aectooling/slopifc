# Revolving a profile about its boundary

`addSweptSolids` (Python `add_swept_solids`) writes an
`IfcRevolvedAreaSolid` for each revolution row. Give the axis origin and
direction in the profile's local XY plane. The whole section must fit on
one side of that line. A vertex or an edge may lie on the line. There is
no minimum bore radius or pipe diameter.

For a polyline, sign the perpendicular distance of each outline vertex
from the line. Both signs mean the axis cuts the section, including for
a concave outline. For a centred circle, compare the centre distance
with the outer radius. Rectangles and I-sections use the projection of
their four extreme corners. These checks apply before curve sampling.
Polyline voids remain extrusion-only. For tubular bends, use the hollow
circle profile with its outer radius and wall thickness.

## Examples in metres and radians

The following rows can be passed together to a model bootstrapped with
the default units. The rectangle makes a disc of radius and height 20 mm.
The second row makes a 90-degree DN40 elbow with a bend radius of 1.5
times its 48.3 mm outside diameter.

```python
from math import pi, tau
from slopifc import IfcProfileKind as Profile, IfcSweepKind as Sweep

solids = model.add_swept_solids({
    "profile_kinds": [Profile.RECTANGLE, Profile.CIRCLE_HOLLOW],
    "profile_parameters": [(0.02, 0.02, 0, 0), (0.02415, 0.002, 0, 0)],
    "placements": [(0, 0, 0), (0, 0, 0)],
    "kinds": [Sweep.REVOLUTION, Sweep.REVOLUTION],
    "directions": [(0, 1, 0), (0, 1, 0)],
    "axis_origins": [(-0.01, 0, 0), (-0.07245, 0, 0)],
    "depths_or_angles": [tau, pi / 2],
}).created_ids.row_ids
```

Scale all lengths, including the axis origin, to the project's length
unit. Directions are ratios. Angles use project plane-angle units and
must convert to at least 0.001 radians and at most one turn. The reader
treats angles within 1e-7 radians of a full turn as closed.

## Mesh behaviour and precision

An axis edge sweeps out zero area. Its endpoints become stationary
poles shared by the adjacent triangles. Partial turns include both
end caps. On a full turn an isolated point of contact produces two
fans meeting at the same position with independent vertex indices and
normals. Welding those coincident vertices would create a non-manifold
vertex.

Anchor an oblique axis near the profile. Authoring accounts for binary64
rounding of the input coordinates as well as the projection. With an
extremely distant anchor, cancellation can hide a small residual of
either sign. A real gap or a shallow crossing below the precision of
the projection can look like contact. If the uncertainty at contact
exceeds mesh resolution, authoring rejects the axis.

The reader checks the placed geometry independently. For an oblique
axis it accounts for rounding in the local coordinates even when the
placement cancels a large offset. For a distant polyline revolution,
if the placement and local offset largely cancel in one coordinate,
the reader stores the mesh relative to a point on the axis near the
profile. This keeps a small bore from being rounded away by the offset.
The diagnostic `revolution_axis_clearance` covers unresolved clearance
and crossings.

Keep the profile and axis near their local origin and use the placement
to position the part. The mesh still uses float32 coordinates. A small
feature far from the mesh origin can lose precision even when the bore
is preserved. For example, a 1 mm lip on a 1,000 m tall profile can
measure 0.97656 mm. A collapsed or reversed triangle causes tessellation
to fail instead of leaving an open shell.

The analytical volume equals the profile area times the centroid's
distance from the axis times the angle in radians. For the disc above
this is 25.133 cm³. Chordal tessellation gives a slightly smaller volume.
Reduce the chord and angular limits in `CurveQuality` to improve agreement.
