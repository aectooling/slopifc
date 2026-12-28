# Swept-disk geometry

`IfcSweptDiskSolid` supports three-dimensional polylines, indexed lines and
arcs, and composite curves containing those forms or `IfcTrimmedCurve`
on `IfcCircle`. A standalone `IfcBSplineCurveWithKnots` or
`IfcRationalBSplineCurveWithKnots` uses the curve's native knot domain for
StartParam and EndParam. The sampler trims each span before subdivision
and keeps both tangents at an interior knot. The chord budget covers all
spans together. Without a physical tolerance the sampler uses one percent
of the disk radius for spline chord error.

A standalone `IfcPolynomialCurve` needs a 3D axis placement and finite
`StartParam` and `EndParam` with the start strictly below the end. For
example, the wire `(t, 0, 0.01 t^2)` over `[0, 10]` rises one metre in a
metre model. Its midpoint lies 0.25 m below the endpoint chord. Coefficients
run from constant to highest power. At least two coordinate lists must be
present. An omitted coordinate is zero and a singleton list is accepted as
a constant. The bounded interval becomes one Bezier span, sampled with the
spline chord and angle limits above. The maximum degree is 15 after
discarding trailing zeros. A bound on the second derivative limits chord
error even across inflections. The conversion uses binary128 arithmetic
and reports `precision_loss` when cancellation or rounding could erase
significant features of the wire.

A standalone `IfcGradientCurve` with one straight plan segment and one
constant grade uses horizontal station for both trims. Each curve can end
with a zero-length station marker. For example, stations 20 to 60 on a
1-in-50 descent give a 40 m run and a 0.8 m drop. The disk caps are normal
to the 3D slope. Curved plans and grade transitions on this directrix
remain unsupported.

The section is a 64-sided disk by default. Optional
`CurveQuality` controls both section and rail sampling; rail sampling uses the
bend's outer radius (bend radius plus disk radius); section sampling accounts
for mitre stretch. Analytic rail tangents keep
line/arc tangencies smooth rather than introducing a mitre at each sampled chord.
Sharp line joins use the tangent-bisector mitre, with no invented round elbow.
Closed rails connect the final section to the first without end caps. Open
hollow sweeps have annular caps and an inward-facing inner shell.

The reader checks required references, finite 3D coordinates, nonzero lines,
segment connectivity, traversal cycles/depth, parameters and radii. A bend's
radius must be strictly greater than the disk radius, including very tight
valid bends. Crossing sampled rails, reversing joins, inverted longitudinal
strips and degenerate output fail. This is bounded geometry preparation, not a
complete EXPRESS or global swept-surface self-intersection validator. Source
traversal is limited to 16 curves of depth, 4,096 analytic segments and 16,384
stations. The intersection check requires the square of the sampled segment
count to be at most 8,000,000, allowing 2,828 segments. Exceeding a work,
point, mesh or allocation budget does not relax sampling or validity.

Polyline parameters count edges, independent of physical length. Composite
parameters accumulate the native ranges of their segments: one two-point line
contributes 1; a trimmed circular arc contributes its angular span in the
project's plane-angle unit. `SameSense` reverses traversal while preserving that
range. Start/EndParam are applied in that accumulated domain before sampling.
For example, a line/90-degree-arc/line/90-degree-arc/line rail has domain
`[0,183]` in a degree-based project. IFC4 omitted endpoints use the bounded rail;
IFC2X3 still requires both endpoints. Trims by parameter and Cartesian point on
circles are supported. `InnerRadius` must be positive and smaller than `Radius`.

IFC does not define the parameter of an `IfcIndexedPolyCurve`. Each line edge
counts 1 and each arc its angular span, like a trimmed circle: in the project's
plane-angle unit, or in radians when none is assigned. Some files without that
unit still write a line, a half circle and a line as `[0,182]`. Best effort
draws such a rail if its end parameter is exactly the full length in degrees. It
keeps an `invalid_attribute` diagnostic, and strict mode rejects it.
Reparameterized composite segments remain `unsupported_curve_parameter`.
Other directrix types (including ellipses, nested splines and unbounded lines) report
`unsupported_curve` with the nested entity ID. Missing references report
`missing_reference`; malformed coordinates, indices and ranges report
`invalid_geometry`. Segment gaps report `disconnected_directrix`; no edge is
invented to bridge them. A bend at/below the disk radius reports `bend_radius`.

## Fillets

`IfcSweptDiskSolidPolygonal` replaces each corner by an arc of its FilletRadius,
tangent to both edges at `FilletRadius * tan(turn / 2)` from the corner. Two
arcs may use up the whole edge between them, as in a hook. Arcs that need more
than the edge report `bend_radius`, as does a positive FilletRadius below the
disk radius (`CorrectRadii`) or a bent corner with `FilletRadius == Radius`
(whose inner wall pinches to a singularity, matching circular swept-disk bends),
and a reversal reports `invalid_direction`. A straight corner needs no
arc. StartParam and EndParam still count the edges of the polyline as written:
an arc takes the parameters of the two pieces that it replaces. A closed
polyline without a trim is also rounded where it begins. The schema does not
say so, but such a bar has no ends.

## Closure and best effort

The final composite transition declares whether the curve closes. An open bar
normally ends in `DISCONTINUOUS`. A continuous final transition whose endpoint
does not meet the first point is a real contradiction, not an inappropriate
closed-profile check. Best effort retains only the explicit bounded rail and
records `invalid_composite_closure`; the item and product remain **partial**.
Strict mode rejects it. This preserves the pre-existing recovery contract; it
neither invents a closing segment nor labels the source complete. Other
unsupported items under a product leave successful siblings and partial product
coverage. Genuine gaps, invalid radii and malformed directrices emit no mesh.

These rules follow the buildingSMART [swept-disk definition](https://standards.buildingsmart.org/IFC/RELEASE/IFC4_1/FINAL/HTML/schema/ifcgeometricmodelresource/lexical/ifcsweptdisksolid.htm)
and [composite domain/closure definition](https://standards.buildingsmart.org/IFC/RELEASE/IFC4/ADD2_TC1/HTML/schema/ifcgeometryresource/lexical/ifccompositecurve.htm).

## Native render precision

Render preparation builds each disk sweep relative to its rail anchor, retaining
the anchor and outer placement in f64 until the actual render frame is chosen.
Rigid mapped occurrences retain sharing. Non-rigid mappings bake their linear
part before the cast. The measured local f64-to-f32 position error follows the
actual upload and instance into the existing declared-context precision proof.
Final validation also preserves every triangle's positive orientation/support
and the closed-volume witness. Without a usable declared precision, the existing
conservative relative-resolution check still applies. Extremely strict contexts,
collapsed sections and unrepresentable transforms continue to exclude the whole
product. The rules for other geometry kinds are unchanged.

`model_5_structure` has 9,922 straight and 284 arc-bearing swept disks. All 10,206
have contradictory final closure transitions. Previously the straight reader
recovered partial meshes, but rebased final render validation excluded their
products: small ring triangles had already been rounded at coordinates around
3,900 m, and the relative-resolution guard could not certify them. A partial
item alone was not the reason for product exclusion. Local construction plus the
measured final proof fixes the precision failure while retaining honest closure
diagnostics. See the [corpus and cost evidence](benchmarks/swept-disk-rebar/README.md).

## Rhino best-effort source Breps (B2)

The Rhino adapter
reuses its shared curve reader for polyline, indexed, composite and trimmed
directrices, preserving StartParam/EndParam before constructing pipe skins.
Straight rails use cylinders; circular rails use true revolutions. Mixed
line/arc rails use Rhino's segmented pipe with rail fitting disabled, admitting
only planar, cylindrical or toroidal faces. Open hollow pipes have annular end
caps; closed hollow pipes retain an inward inner shell.

Polyline corners are mitred: adjoining cylindrical skins meet at the tangent
bisector, without an invented round elbow or spherical join. The handwritten
right-angle fixture has outer/inner radii 0.25/0.125 and two five-unit legs; its
analytic material volume is `pi * (0.25² - 0.125²) * 10`. Nonzero polygonal
FilletRadius is explicitly unsupported. The adapter also declines elliptic
rails and explicit indexed-arc parameter trimming, which it does not map yet.
Ordinary polyline/indexed-line and accumulated
composite/trimmed-conic parameters are tested, including reversed segments and
assigned degree/radian units.

Every published source Brep needs
the actual native mesh's bounds, closed state, outward orientation and volume
(or open area) witness. An unsupported native path is not recovered. If
native mitres disagree, verification rejects the Brep and retains the native
mesh/planar fallback. See [the Brep design](plans/grasshopper-breps.md).
