# Curve-bounded surfaces

A standalone `Body` / `Surface3D` item can describe a planar patch with holes.
The coordinates are local to the basis plane. The mesh follows the plane's
positive normal, even when the outer polyline runs clockwise.

* For `IfcCurveBoundedPlane`, use a closed 2D `IfcPolyline` for the outer loop
  and each inner loop. An empty inner set gives a patch without holes.
* For `IfcCurveBoundedSurface`, use an `IfcPlane` and set `ImplicitOuter` to
  false. Each `IfcBoundaryCurve` consists of `IfcCompositeCurveSegment` entries
  whose parent is an `IfcPcurve` on that same plane. Its reference curve is a
  2D polyline. Segment order and `SameSense` determine how the pieces join.
  An `IfcOuterBoundaryCurve` identifies the outer loop. If none is marked,
  the enclosing loop is selected by area and checked against the holes.
  The order of the boundary set does not matter.

Endpoints must coincide exactly, including the closing point. Rings must be
simple, with disjoint holes strictly inside the outer loop. An invalid hole
rejects the whole patch. The limit is 4,096 vertices across all rings,
excluding repeated closing points and shared segment endpoints.

Curved bases, implicit outer boundaries, surface-curve segments and nonlinear
reference curves remain unsupported. The geometry report distinguishes these
from invalid geometry such as an open ring or a pcurve on another plane.
