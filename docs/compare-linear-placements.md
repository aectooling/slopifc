# Comparing linear placements

Semantic comparison reads each product's composed object placement from its
pinned view. For IFC4.3 it supports `IfcLinearPlacement` with an
`IfcAxis2PlacementLinear` whose location is an `IfcPointByDistanceExpression`
on an `IfcPolyline`. Parents and children can be linear or local placements.

The distance must be a nonnegative `IfcLengthMeasure` or
`IfcNonNegativeLengthMeasure`. Comparison requires STEP numeric tokens for
stations, offsets, coordinates and direction ratios. Hexadecimal floats
and digit separators leave placement unresolved. The polyline must have
2 to 4,097 Cartesian points of one dimension, either 2D or 3D. The geometry
reader and comparison share these station rules.

* Measure distance along the segments in 3D, using zero elevation for 2D.
  A two-point line extends beyond the second point. Longer polylines end
  at the final vertex.
* Subtract the original STEP coordinates in extended precision and keep
  that precision through station lookup and tangent calculation. This
  prevents a large survey northing from changing which side of a bend
  contains the station or the direction of an extended line.
* At a bend use the incoming tangent. Distances within
  `1e-11 * max(1, distance)` model units of a segment end snap to that end.
  The boundary is inclusive. Near it, both readers compare the STEP distance
  and accumulated lengths in decimal arithmetic when they fit the bounded
  decimal representation. This includes diagonals and slopes whose squared
  lengths are perfect squares in common decimal units. When the decimal
  calculation cannot decide, the reader can stream the prefix once more
  to bound its length with integer square roots. Comparison charges the
  extra vertex reads to the same work budget. One grid unit is
  `10^(floor(log10(max(1, distance))) - 93)` model units. Each non-square
  root contributes strictly between zero and one extra grid unit. Truncating
  coordinates to the grid can change a span by less than four units.
  If the resulting bounds still straddle an edge, the reader treats it as
  an inclusive tie. Station interpolation retains the length remainders
  independently of the snap decision.
* Apply longitudinal, lateral and vertical offsets along the tangent,
  horizontal left normal and local up direction, respectively. Longitudinal
  offset translates along the tangent even at a bend. Apply these offsets
  before rounding the station origin to double precision.
* Apply the optional 3D Axis and RefDirection in this moving frame, then
  compose the parent placements. If present, a valid CartesianPosition is
  redundant. Comparison never substitutes it for an unknown station.
* Project RefDirection onto the plane perpendicular to Axis. Positive
  rescaling of either direction or adding a multiple of Axis to RefDirection
  preserves orientation as long as the pair remains usable. An omitted
  linear RefDirection defaults to local X, or local Y when the axis is
  parallel to local X.

Moving a lamp from 10 m to 20 m on a straight line emits `placement_changed`.
Changing a point or direction also emits this entry when the resulting
origin or orientation changes beyond tolerance. Renumbering entities,
extending an unused segment or reparenting while preserving the transform
can leave the placement unchanged.

The existing placement tolerance applies to the origin distance in metres
and to the largest displacement of a one-metre basis vector. It has a
1e-9 m floor. Comparison keeps a rounding remainder for each origin
coordinate through station offsets and cached parent translations.
It subtracts the two origins before rounding the distance. This keeps
the tolerance boundary inclusive even when the move is a few nanometres
at a survey northing.
STEP origin coordinates, station distances, offsets and direction ratios
retain up to 64 significant digits. Even a tiny rounding error in a unit
axis can move a distant child. Station tangents and parent axes retain
the remainder from normalization when applied to a distance. Comparison
renormalizes composed axes to prevent scale drift along long chains.
For 2D local parents, geometry normalizes the STEP direction before
rounding to double precision. This preserves the angle even when both
ratios would round to the same subnormal value.

Comparison converts declared context precision to metres using the
project's SI prefix and nested conversion factors. It combines length
factors as checked decimal products before converting to binary, so
1000 millimetres and one metre have the same scale. Factors or products
that exceed the decimal representation use extended precision. When
two compatible units have slightly different scales, comparison retains
each scale's remainder through subtraction of the two origins in metres.
A declared precision of 0.09 mm therefore gives the same tolerance as
an explicit 0.00009 m override.
Only positive, finite STEP reals can supply context precision. A malformed
declaration is ignored when selecting the strictest valid precision.

For example, a northing of 9,000,000.2 m plus a 0.1 m
northward offset compares equal to 9,000,000.3 m. The displayed coordinates
remain double precision, so a very small movement can have identical
printed origins. Incompatible length units leave placement unresolved.

## Coverage and limits

For chains containing a linear placement, comparison requires translation
magnitudes below both 1e14 metres and 1e20 model units. It checks the
station distance, each component of the polyline start, station origin
and offsets, and each relative and composed origin in the chain, even
when later translations cancel. These conservative limits allow travel
of 1e12 metres in projects using metres through micrometres. Extending a
short segment can amplify rounding in the difference between its endpoints.
At extreme distances even a metre of lateral offset can disappear.

Outside these limits the placement is unresolved (`unsupported`) unless
the basis alone proves a change or only one product has a placement.
The limits do not apply to direction ratios, endpoints used only to
establish direction, unused vertices or chains of local placements alone.
They apply only to comparison. Geometry preparation is unchanged.

Other basis curves, parameter-valued stations, grids, invalid references,
zero-length segments, a vertical tangent at the station, unusable directions
and out-of-range distances leave placement unresolved. The comparison checks
the entire polyline, including points beyond the station. Linear placement
records and the records they reference for the station and axes are limited
to 64 KiB each, including trivia. Parent cycles and chains beyond 256 parent
links report `cycle_unresolved`. A work limit can also make coverage partial.

The base census and full comparison both validate the composed placement,
including local parents. Parallel or anti-parallel directions are
`unsupported` when the cross product of the normalized directions has
length at most 1e-12. This angular cutoff is independent of the placement
tolerance. Even when two directions are well separated, rounding their
ratios before taking the cross product can create a small rotation that
moves a distant child. Comparison uses exact products for small integer
ratios. Where two products can cancel, it retains each multiplication
remainder through subtraction. Leading and trailing zero padding does
not consume this precision. Numeric inputs use extended precision.

Near the cutoff, comparison and the linear placement geometry reader evaluate
`10^24 * |Axis × RefDirection|² > |Axis|² * |RefDirection|²` with integers.
Both use the original STEP ratios when deciding whether an omitted
RefDirection requires the local Y fallback. They align each vector's
components to a common decimal scale and keep 38
digits starting at the largest component's first significant digit. When
further digits could change the result, the placement is `unsupported`.
A non-rigid basis or an origin that overflows in model units or metres
also yields `unsupported`.

A product edit can reuse the census. Edits to anonymous geometry,
including the station expression, axes and polyline vertices, use the
existing full scan so that every product sharing the edited row is checked.
