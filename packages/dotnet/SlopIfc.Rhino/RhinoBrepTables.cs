using Rhino;
using Rhino.Geometry;

namespace SlopIfc.Rhino;

/// <summary>Units for the source Breps and target IFC project.</summary>
public sealed record RhinoBrepOptions(UnitSystem SourceUnits = UnitSystem.Meters, UnitSystem ModelUnits = UnitSystem.Meters,
    IfcBrepEncoding Encoding = IfcBrepEncoding.Auto)
{
    private const string ToleranceObsolete =
        "Analytic recognition is certified at 1e-7 m. Use the constructor without Tolerance.";

    [Obsolete(ToleranceObsolete)]
    public double? Tolerance { get; init; }

    [Obsolete(ToleranceObsolete)]
    public RhinoBrepOptions(UnitSystem SourceUnits, UnitSystem ModelUnits, double? Tolerance,
        IfcBrepEncoding Encoding = IfcBrepEncoding.Auto) : this(SourceUnits, ModelUnits, Encoding)
    {
        this.Tolerance = Tolerance;
    }

    [Obsolete(ToleranceObsolete)]
    public RhinoBrepOptions(double? Tolerance, UnitSystem? SourceUnits = null, UnitSystem? ModelUnits = null,
        IfcBrepEncoding Encoding = IfcBrepEncoding.Auto)
        : this(SourceUnits ?? UnitSystem.Meters, ModelUnits ?? UnitSystem.Meters, Tolerance, Encoding) { }

    [Obsolete(ToleranceObsolete)]
    public RhinoBrepOptions(UnitSystem SourceUnits, double? Tolerance, IfcBrepEncoding Encoding = IfcBrepEncoding.Auto)
        : this(SourceUnits, UnitSystem.Meters, Tolerance, Encoding) { }
}

/// <summary>Measured consistency gaps and display precision risks for one source Rhino Brep.</summary>
/// <param name="MaxEdgeToSurfaceGapMetres">Largest sampled distance from an edge to an incident source surface, in metres.</param>
/// <param name="MaxVertexToEdgeGapMetres">Largest closest-point distance from an endpoint vertex to its source edge, in metres.</param>
/// <param name="FailedClosestPointQueries">Number of failed or non-finite queries. Maxima describe the successful queries.</param>
public sealed record RhinoBrepDiagnostics(double MaxEdgeToSurfaceGapMetres, double MaxVertexToEdgeGapMetres,
    int FailedClosestPointQueries)
{
    /// <summary>Written points may share the reader's paired weld key, or rings or triangles may collapse in item-relative binary32 coordinates.</summary>
    /// <remarks>Conservative for Advanced items. Does not certify the final display positions after placement or upload.</remarks>
    public bool MayCollapseInSinglePrecisionDisplay { get; init; }
}

/// <summary>Converts Rhino Breps into model-space analytic authoring tables.</summary>
public static class RhinoBrepTables
{
    /// <summary>Builds independently owned, item-local columns without modifying the input Breps.</summary>
    /// <remarks>ModelUnits must match the receiving IFC project's length units. One Brep can produce multiple items.</remarks>
    public static IfcAnalyticBrepTables FromBreps(IEnumerable<Brep> breps, RhinoBrepOptions? options = null) =>
        FromBreps(breps, out _, options);

    /// <summary>Builds tables and returns one item offset per source Brep plus the final sentinel.</summary>
    /// <remarks>Offsets index the builder's returned item IDs in the same order as the input Breps.</remarks>
    public static IfcAnalyticBrepTables FromBreps(IEnumerable<Brep> breps, out IReadOnlyList<int> brepItemOffsets,
        RhinoBrepOptions? options = null) => Build(breps, out brepItemOffsets, null, options);

    /// <summary>Builds tables and returns item offsets and source consistency diagnostics.</summary>
    /// <remarks>Diagnostics align with the input Breps. Edge distances are sampled and do not certify tightness.</remarks>
    public static IfcAnalyticBrepTables FromBreps(IEnumerable<Brep> breps, out IReadOnlyList<int> brepItemOffsets,
        out IReadOnlyList<RhinoBrepDiagnostics> brepDiagnostics, RhinoBrepOptions? options = null)
    {
        List<RhinoBrepDiagnostics> diagnostics = [];
        var tables = Build(breps, out brepItemOffsets, diagnostics, options);
        brepDiagnostics = diagnostics.AsReadOnly();
        return tables;
    }

    private static IfcAnalyticBrepTables Build(IEnumerable<Brep> breps, out IReadOnlyList<int> brepItemOffsets,
        List<RhinoBrepDiagnostics>? diagnostics, RhinoBrepOptions? options)
    {
        ArgumentNullException.ThrowIfNull(breps);
        options ??= new();
        if (!Enum.IsDefined(options.Encoding) || !PhysicalUnits(options.SourceUnits) || !PhysicalUnits(options.ModelUnits))
            throw new ArgumentOutOfRangeException(nameof(options), "Physical units and a supported encoding are required.");
        var sourceUnitsPerMetre = RhinoMath.UnitScale(UnitSystem.Meters, options.SourceUnits);
        var scale = RhinoMath.UnitScale(options.SourceUnits, options.ModelUnits);
        if (!double.IsFinite(scale) || scale <= 0) throw new ArgumentOutOfRangeException(nameof(options));
        var modelUnitsPerMetre = RhinoMath.UnitScale(UnitSystem.Meters, options.ModelUnits);
        var builder = new Builder(scale, 1e-7 * sourceUnitsPerMetre, 1e-7 * modelUnitsPerMetre, options.Encoding,
            diagnostics is not null);
        List<int> offsets = [0];
        foreach (var brep in breps)
        {
            builder.Add(brep);
            diagnostics?.Add(MeasureSource(brep, sourceUnitsPerMetre) with
            {
                MayCollapseInSinglePrecisionDisplay = builder.HasDisplayCollapse,
            });
            offsets.Add(builder.ItemCount);
        }
        var tables = builder.Finish();
        brepItemOffsets = offsets.AsReadOnly();
        return tables;
    }

    private static RhinoBrepDiagnostics MeasureSource(Brep brep, double sourceUnitsPerMetre)
    {
        double edgeGap = 0, vertexGap = 0;
        var failedQueries = 0;
        void Record(double distance, ref double max)
        {
            if (double.IsFinite(distance)) max = Math.Max(max, distance);
            else failedQueries++;
        }

        foreach (var edge in brep.Edges)
        {
            foreach (var vertex in new[] { edge.StartVertex, edge.EndVertex })
            {
                var point = vertex.Location;
                Record(edge.ClosestPoint(point, out var t) ? point.DistanceTo(edge.PointAt(t)) : double.NaN, ref vertexGap);
            }
        }
        foreach (var face in brep.Faces)
        {
            var support = face.UnderlyingSurface();
            void Measure(Point3d point) =>
                Record(support.ClosestPoint(point, out var u, out var v) ? point.DistanceTo(support.PointAt(u, v)) : double.NaN,
                    ref edgeGap);
            foreach (var index in face.AdjacentEdges().Distinct())
            {
                var edge = brep.Edges[index];
                Measure(edge.PointAtStart);
                for (var span = 0; span < edge.SpanCount; span++)
                {
                    var domain = edge.SpanDomain(span);
                    for (var sample = 1; sample <= 8; sample++)
                        Measure(edge.PointAt(domain.ParameterAt(sample / 8.0)));
                }
                Measure(edge.PointAtEnd);
            }
        }
        return new(edgeGap / sourceUnitsPerMetre, vertexGap / sourceUnitsPerMetre, failedQueries);
    }

    private static bool PhysicalUnits(UnitSystem units) =>
        Enum.IsDefined(units) && units != UnitSystem.None && units != UnitSystem.CustomUnits && units != UnitSystem.Unset;

    private sealed class Builder(double scale, double supportTolerance, double modelTolerance,
        IfcBrepEncoding encoding, bool measureDisplayPrecision)
    {
        private const double FrameRoundoff = 128 * 2.220446049250313e-16;
        private const string FacetedRingRefusal = "Faceted encoding cannot preserve all written polygon rings on native readback.";
        private readonly List<byte> itemKinds = [], itemEncodings = [], surfaceKinds = [], curveKinds = [],
            edgeSameSense = [], shellClosed = [], faceSameSense = [], loopOrientations = [], loopOuter = [], useOrientations = [];
        private readonly List<ulong> surfaceOffsets = [0], curveOffsets = [0], vertexOffsets = [0], edgeOffsets = [0],
            shellOffsets = [0], surfaceRealOffsets = [0], surfaceIntOffsets = [0], curveRealOffsets = [0], curveIntOffsets = [0],
            shellFaceOffsets = [0], faceLoopOffsets = [0], loopEdgeOffsets = [0];
        private readonly List<double> surfaceReals = [], curveReals = [], vertices = [];
        private readonly List<uint> surfaceInts = [], curveInts = [], edgeVertices = [], edgeCurves = [], faceSurfaces = [],
            loopVertices = [], useEdges = [];
        private string? itemFacetRefusal;

        internal int ItemCount => itemKinds.Count;
        internal bool HasDisplayCollapse { get; private set; }

        private static Point3d WeldOrigin(BoundingBox bounds)
        {
            // Match FacetedBounds.origin in geom/mapping.zig.
            static double Axis(double low, double high) => low >= 1024 || high <= -1024 ? low * 0.5 + high * 0.5 : 0;
            return new(Axis(bounds.Min.X, bounds.Max.X), Axis(bounds.Min.Y, bounds.Max.Y), Axis(bounds.Min.Z, bounds.Max.Z));
        }

        private IEnumerable<Point3d> ItemPoints()
        {
            for (var vertex = (int)vertexOffsets[^1]; vertex < vertices.Count / 3; vertex++)
                yield return ReadPoint(vertices, 3 * vertex);
            for (var curve = (int)curveOffsets[^1]; curve < curveKinds.Count; curve++)
            {
                if (curveKinds[curve] != (byte)IfcBrepCurveKind.Polyline) continue;
                var finish = (int)curveRealOffsets[curve + 1] - 3;
                for (var i = (int)curveRealOffsets[curve] + 3; i < finish; i += 3)
                    yield return ReadPoint(curveReals, i);
            }
        }

        private bool ItemHasDisplayCollapse()
        {
            var bounds = BoundingBox.Empty;
            foreach (var point in ItemPoints()) bounds.Union(point);
            if (!bounds.IsValid) return false;
            var origin = WeldOrigin(bounds);
            var positions = new Dictionary<((uint, uint, uint) Absolute, (uint, uint, uint) Local), Point3d>();
            foreach (var point in ItemPoints())
            {
                var key = (DisplayKey(point, Point3d.Origin), DisplayKey(point, origin));
                if (!positions.TryAdd(key, point) && positions[key] != point) return true;
            }
            // Check face rounding once the bounds of every shell in the item
            // are known. These display checks do not decide the encoding.
            var firstFace = (int)shellFaceOffsets[(int)shellOffsets[^1]];
            for (var face = firstFace; face < faceLoopOffsets.Count - 1; face++)
            {
                var refusal = CollectFacetedRings((int)faceLoopOffsets[face], (int)faceLoopOffsets[face + 1], out var rings);
                if (refusal is null && rings is not null && CheckRings(rings, origin, true).RoundedCollapse) return true;
            }
            return false;
        }

        private static (uint, uint, uint) DisplayKey(Point3d point, Point3d origin) =>
            (DisplayCoordinateKey(point.X - origin.X), DisplayCoordinateKey(point.Y - origin.Y), DisplayCoordinateKey(point.Z - origin.Z));

        private static uint DisplayCoordinateKey(double mapped)
        {
            // The reader maps even an unplaced item, which normalizes signed zero.
            return mapped == 0 ? 0 : BitConverter.SingleToUInt32Bits((float)mapped);
        }

        internal void Add(Brep brep)
        {
            HasDisplayCollapse = false;
            ArgumentNullException.ThrowIfNull(brep);
            if (!brep.IsManifold)
                throw Invalid("Non-manifold Brep edges must be split before authoring.");
            if (!brep.IsValid || brep.Faces.Count == 0)
                throw Invalid("The Brep must be valid and contain faces.");

            var pieces = brep.GetConnectedComponents();
            if (pieces is not { Length: > 0 })
            {
                AddComponents([brep]);
                return;
            }
            try { AddComponents(pieces); }
            finally { foreach (var piece in pieces) piece.Dispose(); }
        }

        private sealed record Shell(Brep Piece, BoundingBox Bounds, Point3d Witness, bool Outward, double Volume)
        {
            internal static Shell Of(Brep piece)
            {
                using var mass = VolumeMassProperties.Compute(piece);
                var orientation = piece.SolidOrientation;
                if (mass is null || !double.IsFinite(mass.Volume) || mass.Volume == 0 || piece.Vertices.Count == 0 ||
                    orientation is not (BrepSolidOrientation.Inward or BrepSolidOrientation.Outward))
                    throw Invalid("A closed shell needs a determinate solid orientation and volume.");
                // Use Rhino's winding classification for the sign and mass properties for the magnitude.
                var outward = orientation == BrepSolidOrientation.Outward;
                return new(piece, piece.GetBoundingBox(true), piece.Vertices[0].Location, outward, Math.Abs(mass.Volume));
            }
        }

        private void AddComponents(Brep[] pieces)
        {
            var shells = pieces.Where(piece => piece.IsSolid).Select(Shell.Of).ToArray();
            var parent = Enumerable.Repeat(-1, shells.Length).ToArray();
            // Pairwise classification is O(n^2) in the number of closed shells in one Brep.
            // Disjoint bounding boxes skip Rhino's boundary and containment calculations.
            for (var i = 0; i < shells.Length; i++)
            for (var j = i + 1; j < shells.Length; j++)
            {
                var a = shells[i];
                var b = shells[j];
                if (!BoundsOverlap(a.Bounds, b.Bounds)) continue;
                CheckDisjointBoundaries(a.Piece, b.Piece);
                // For disjoint, connected boundaries, one point classifies the whole shell.
                var aInsideB = Contains(b, a);
                var bInsideA = Contains(a, b);
                if (aInsideB && bInsideA) throw Invalid("Closed shell containment is ambiguous.");
                if (aInsideB) SetParent(i, j);
                if (bInsideA) SetParent(j, i);
            }

            for (var i = 0; i < shells.Length; i++)
            {
                if (parent[i] >= 0 && shells[parent[i]].Outward == shells[i].Outward)
                    throw Invalid(shells[i].Outward ? "Nested outward shells are ambiguous."
                        : "An inward shell must be inside an outward shell.");
                if (!shells[i].Outward && parent[i] < 0 && parent.Contains(i))
                    throw Invalid("An inward outer shell containing another shell is ambiguous.");
            }

            for (var i = 0; i < shells.Length; i++)
            {
                if (!shells[i].Outward)
                {
                    if (parent[i] >= 0) continue; // Its outward parent writes it as a cavity.
                    using var outward = shells[i].Piece.DuplicateBrep();
                    outward.Flip();
                    WriteShell(outward);
                }
                else WriteShell(shells[i].Piece);
                for (var child = 0; child < shells.Length; child++)
                    if (parent[child] == i) WriteShell(shells[child].Piece);
                EndItem(IfcBrepItemKind.Solid);
            }

            var open = pieces.Where(piece => !piece.IsSolid).ToArray();
            if (open.Length == 0) return;
            foreach (var piece in open) WriteShell(piece);
            EndItem(IfcBrepItemKind.Surface);

            void SetParent(int child, int candidate)
            {
                if (shells[candidate].Volume <= shells[child].Volume)
                    throw Invalid("Closed shell containment is inconsistent with the enclosed volumes.");
                if (parent[child] < 0 || shells[candidate].Volume < shells[parent[child]].Volume)
                    parent[child] = candidate;
            }
        }

        private bool Contains(Shell outer, Shell inner)
        {
            if (!outer.Bounds.Contains(inner.Bounds)) return false;
            if (outer.Outward) return outer.Piece.IsPointInside(inner.Witness, supportTolerance, strictlyIn: true);
            // Rhino's inside test is orientation-sensitive. Query an outward copy while preserving the source shell.
            using var outward = outer.Piece.DuplicateBrep();
            outward.Flip();
            return outward.IsPointInside(inner.Witness, supportTolerance, strictlyIn: true);
        }

        private bool BoundsOverlap(BoundingBox a, BoundingBox b) =>
            a.Min.X <= b.Max.X + supportTolerance && b.Min.X <= a.Max.X + supportTolerance &&
            a.Min.Y <= b.Max.Y + supportTolerance && b.Min.Y <= a.Max.Y + supportTolerance &&
            a.Min.Z <= b.Max.Z + supportTolerance && b.Min.Z <= a.Max.Z + supportTolerance;

        private void CheckDisjointBoundaries(Brep a, Brep b)
        {
            var checkedIntersection = global::Rhino.Geometry.Intersect.Intersection.BrepBrep(
                a, b, supportTolerance, out var curves, out var points);
            try
            {
                if (!checkedIntersection) throw Invalid("The relationship between closed shell boundaries could not be determined.");
                if (curves.Length != 0 || points.Length != 0)
                    throw Invalid("Intersecting closed shells are ambiguous.");
            }
            finally
            {
                if (curves is not null)
                    foreach (var curve in curves) curve.Dispose();
            }
        }

        private void WriteShell(Brep piece)
        {
            // Partition a full sphere or an open dome at its meridians so each IFC face has a 3D boundary.
            if (piece.Faces.Count == 1 && HasSphericalSingularSeam(piece.Faces[0]))
            {
                var face = piece.Faces[0];
                var surface = face.UnderlyingSurface();
                var closed = surface.IsClosed(0) ? 0 : 1;
                var domain = surface.Domain(closed);
                using var first = surface.IsoCurve(1 - closed, domain.ParameterAt(0.25));
                using var middle = surface.IsoCurve(1 - closed, domain.Mid);
                using var last = surface.IsoCurve(1 - closed, domain.ParameterAt(0.75));
                using var equator = piece.IsSolid ? surface.IsoCurve(closed, surface.Domain(1 - closed).Mid) : null;
                using var split = face.Split(equator is null ? [first, middle, last] : [first, middle, last, equator], supportTolerance);
                if (split is null || split.IsSolid != piece.IsSolid || split.Faces.Count < 2 ||
                    split.Faces.Any(HasSphericalSingularSeam))
                    throw Invalid(piece.IsSolid ? "The full sphere could not be partitioned at its pole trims."
                        : "The open spherical face could not be partitioned at its singular seam.");
                if (piece.IsSolid && split.SolidOrientation != piece.SolidOrientation) split.Flip();
                WriteShellGeometry(split, splitSphere: true);
                return;
            }
            WriteShellGeometry(piece, splitSphere: false);
        }

        private void WriteShellGeometry(Brep piece, bool splitSphere)
        {
            var closed = piece.IsSolid;
            var vertexIds = new Dictionary<int, uint>();
            var edgeIds = new Dictionary<int, (uint Id, byte Directions)>();
            uint Vertex(BrepVertex vertex)
            {
                if (vertexIds.TryGetValue(vertex.VertexIndex, out var id)) return id;
                id = (uint)(vertices.Count / 3 - (int)vertexOffsets[^1]);
                vertexIds.Add(vertex.VertexIndex, id);
                Point(vertices, vertex.Location);
                return id;
            }

            foreach (var face in piece.Faces)
            {
                if (!splitSphere && HasSphericalSingularSeam(face))
                    throw Invalid("A spherical face with a singular seam inside a multi-face shell must be partitioned before authoring.");
                var reversed = face.OrientationIsReversed;
                var firstLoop = loopOuter.Count;
                foreach (var loop in face.Loops)
                {
                    if (loop.LoopType is not (BrepLoopType.Outer or BrepLoopType.Inner))
                        throw Invalid($"Unsupported Rhino loop type {loop.LoopType}.");
                    uint? first = null;
                    uint last = 0;
                    BrepVertex? singular = null;
                    foreach (var trim in loop.Trims)
                    {
                        if (trim.TrimType == BrepTrimType.Singular)
                        {
                            singular ??= trim.StartVertex;
                            continue;
                        }
                        var edge = trim.Edge ?? throw Invalid($"Unsupported Rhino trim type {trim.TrimType}.");
                        var forward = !trim.IsReversed();
                        var start = Vertex(edge.StartVertex);
                        var end = Vertex(edge.EndVertex);
                        var next = forward ? start : end;
                        if (first.HasValue && last != next)
                            throw Invalid("A Rhino trim loop is discontinuous.");
                        first ??= next;
                        last = forward ? end : start;
                        if (!edgeIds.TryGetValue(edge.EdgeIndex, out var use))
                        {
                            use.Id = (uint)(edgeCurves.Count - (int)edgeOffsets[^1]);
                            var curve = FitCurve(edge);
                            AddCurve(curve);
                            edgeVertices.AddRange([start, end]);
                            edgeSameSense.Add(Bit(curve.SameSense));
                        }
                        var direction = (byte)(forward != reversed ? 1 : 2);
                        if ((use.Directions & direction) != 0)
                            throw Invalid("A Rhino edge has two uses with the same effective direction.");
                        edgeIds[edge.EdgeIndex] = (use.Id, (byte)(use.Directions | direction));
                        useEdges.Add(use.Id);
                        useOrientations.Add(Bit(forward));
                    }
                    if (first.HasValue && first.Value != last)
                        throw Invalid("A Rhino trim loop does not close.");
                    loopVertices.Add(first.HasValue ? uint.MaxValue :
                        Vertex(singular ?? throw Invalid("An empty loop needs a singular trim vertex.")));
                    loopOrientations.Add(Bit(!reversed));
                    loopOuter.Add(Bit(loop.LoopType == BrepLoopType.Outer));
                    loopEdgeOffsets.Add((ulong)useEdges.Count);
                }
                faceSameSense.Add(Bit(AddSurface(face, splitSphere, firstLoop) != reversed));
                faceLoopOffsets.Add((ulong)loopOuter.Count);
            }
            if (closed && edgeIds.Values.Any(use => use.Directions != 3))
                throw Invalid("A Rhino solid has an unpaired edge.");
            shellClosed.Add(Bit(closed));
            shellFaceOffsets.Add((ulong)faceSurfaces.Count);
        }

        private bool HasSphericalSingularSeam(BrepFace face) =>
            face.Loops.Any(loop => loop.Trims.Any(trim => trim.TrimType == BrepTrimType.Singular) &&
                loop.Trims.GroupBy(trim => trim.Edge?.EdgeIndex).Any(uses => uses.Key.HasValue && uses.Count() > 1)) &&
            face.UnderlyingSurface().TryGetSphere(out _, supportTolerance);

        private sealed record SurfaceFit(IfcBrepSurfaceKind Kind, double[] Reals)
        {
            internal Plane Frame { get; } = ReadFrame(Reals);

            internal Vector3d NormalAt(Point3d point)
            {
                if (Kind == IfcBrepSurfaceKind.Plane) return Frame.Normal;
                var radial = Radial(point, Frame);
                if (Kind == IfcBrepSurfaceKind.Cylinder) return radial;
                radial.Unitize();
                return point - (Frame.Origin + radial * Reals[9]);
            }
        }

        private sealed record CurveGeometry(IfcBrepCurveKind Kind, double[] Reals, uint[] Ints, bool SameSense = true);

        private bool AddSurface(BrepFace face, bool splitSphere, int firstLoop)
        {
            var surface = face.UnderlyingSurface();
            using var patch = splitSphere ? TrimToOuterLoop(surface, face.OuterLoop) : null;
            var source = patch ?? surface;
            using var nurbs = source.ToNurbsSurface() ?? throw Invalid("The Rhino surface has no NURBS form.");
            var u = source.Domain(0).Mid;
            var v = source.Domain(1).Mid;
            var normal = source.NormalAt(u, v);
            Vector3d reference;
            faceSurfaces.Add((uint)(surfaceKinds.Count - (int)surfaceOffsets[^1]));
            var fit = ProposeSurface(source, nurbs, face.GetBoundingBox(true));
            if (fit is not null)
            {
                if (itemFacetRefusal is null && encoding != IfcBrepEncoding.Advanced && fit.Kind == IfcBrepSurfaceKind.Plane)
                    itemFacetRefusal = FacetedRefusal(nurbs, firstLoop);
                surfaceKinds.Add((byte)fit.Kind);
                surfaceReals.AddRange(fit.Reals);
                reference = fit.NormalAt(ModelPoint(source.PointAt(u, v)));
            }
            else
            {
                using var trimmed = Clamped(nurbs) ? null : nurbs.Trim(nurbs.Domain(0), nurbs.Domain(1));
                using var clamped = trimmed?.ToNurbsSurface();
                var form = clamped ?? nurbs;
                if (!Clamped(form)) throw Invalid("The NURBS surface could not be clamped exactly.");
                WriteSurfaceSpline(form);
                reference = form.NormalAt(form.Domain(0).Mid, form.Domain(1).Mid);
            }
            surfaceRealOffsets.Add((ulong)surfaceReals.Count);
            surfaceIntOffsets.Add((ulong)surfaceInts.Count);
            return normal * reference >= 0;
        }

        private SurfaceFit? ProposeSurface(Surface surface, NurbsSurface form, BoundingBox bounds)
        {
            if (surface.TryGetPlane(out var plane, supportTolerance))
            {
                var fitted = new SurfaceFit(IfcBrepSurfaceKind.Plane, FrameValues(plane));
                // A positive-weight tensor product is a convex combination of these control points.
                // Their signed distance slab bounds the entire surface, including between knots.
                var error = PlaneHullError(form, fitted.Frame.Origin, fitted.Frame.Normal);
                if (error <= modelTolerance) return fitted;
            }
            if (surface is not RevSurface revolution) return null;
            var axis = revolution.Axis;
            var budget = modelTolerance / 4;
            // Reserve space for unit scaling and constructing the f64 coordinate frame.
            // The certificate below is uniform under rotation about the source axis.
            if (bounds.GetCorners().Append(axis.From).Append(axis.To)
                .Any(point => ((Vector3d)ModelPoint(point)).Length * FrameRoundoff > budget)) return null;
            if (revolution.Curve is LineCurve line)
            {
                var origin = axis.ClosestPoint(line.PointAtStart, false);
                var frame = new Plane(origin, axis.Direction);
                var radius = ModelPoint(line.PointAtStart).DistanceTo(ModelPoint(origin));
                if (radius <= modelTolerance) return null;
                var fitted = new SurfaceFit(IfcBrepSurfaceKind.Cylinder, [.. FrameValues(frame), radius]);
                var a = Radial(ModelPoint(line.PointAtStart), fitted.Frame);
                var b = Radial(ModelPoint(line.PointAtEnd), fitted.Frame);
                // The line's radial projection is linear. Its departure from a fixed radial vector
                // is bounded by the larger endpoint departure, and spinning preserves distances.
                if (Math.Abs(a.Length - radius) + (a - b).Length <= budget) return fitted;
            }
            else if (revolution.Curve is ArcCurve profile)
            {
                var arc = profile.Arc;
                var origin = axis.ClosestPoint(arc.Center, false);
                var frame = new Plane(origin, axis.Direction);
                var major = ModelPoint(arc.Center).DistanceTo(ModelPoint(origin));
                var minor = Length(arc.Radius);
                if (major <= minor + modelTolerance) return null;
                var fitted = new SurfaceFit(IfcBrepSurfaceKind.Torus, [.. FrameValues(frame), major, minor]);
                var offset = ModelPoint(arc.Center) - fitted.Frame.Origin;
                var radial = Radial(ModelPoint(arc.Center), fitted.Frame);
                var meridianNormal = Vector3d.CrossProduct(fitted.Frame.Normal, radial);
                if (!meridianNormal.Unitize()) return null;
                // Project the profile center to the meridian and rotate its circle into that plane.
                // 2 r sin(angle) bounds the displacement of every point under this rotation.
                var error = Math.Abs(offset * fitted.Frame.Normal) + Math.Abs(radial.Length - major) +
                    2 * minor * Vector3d.CrossProduct(arc.Plane.Normal, meridianNormal).Length;
                if (error <= budget) return fitted;
            }
            return null;
        }

        private double PlaneHullError(NurbsSurface surface, Point3d origin, Vector3d normal)
        {
            double error = 0;
            for (var u = 0; u < surface.Points.CountU; u++)
            for (var v = 0; v < surface.Points.CountV; v++)
            {
                var point = surface.Points.GetControlPoint(u, v);
                if (!(point.Weight > 0 && double.IsFinite(point.Weight))) return double.PositiveInfinity;
                error = Math.Max(error, PlaneDistance(ModelPoint(point.Location), origin, normal));
            }
            return error;
        }

        private static double PlaneDistance(Point3d point, Point3d origin, Vector3d normal)
        {
            var delta = point - origin;
            return Math.Abs(delta * normal) + FrameRoundoff * delta.Length;
        }

        private string? CollectFacetedRings(int firstLoop, int endLoop, out List<List<Point3d>>? rings)
        {
            rings = [];
            var outerIndex = -1;
            for (var loop = firstLoop; loop < endLoop; loop++)
            {
                var ring = FacetedRing(loop);
                if (ring is null)
                {
                    rings = null; // The native encoder already requires Advanced for this geometry.
                    return null;
                }
                // Match collectFaceRings, including its outer-ring swap. A single bound's
                // orientation is applied after triangulation and leaves the projection origin alone.
                if (endLoop - firstLoop > 1 && loopOrientations[loop] == 0) ring.Reverse();
                rings.Add(ring);
                if (ring.Count < 3) return FacetedRingRefusal;
                if (loopOuter[loop] == 0) continue;
                if (outerIndex >= 0) return FacetedRingRefusal;
                outerIndex = rings.Count - 1;
            }
            if (outerIndex < 0) return FacetedRingRefusal;
            (rings[0], rings[outerIndex]) = (rings[outerIndex], rings[0]);
            return null;
        }

        private string? FacetedRefusal(NurbsSurface source, int firstLoop)
        {
            const string planeRefusal =
                "Faceted encoding cannot certify the plane implied by the written polygon and its triangulation within 1e-7 m of the source surface.";
            var refusal = CollectFacetedRings(firstLoop, loopOuter.Count, out var rings);
            if (refusal is not null || rings is null) return refusal;
            var outer = rings[0];
            // Match geom/vec.zig's Newell sum and the first outer point used by projectRings2d.
            var normal = Vector3d.Zero;
            for (var i = 0; i < outer.Count; i++)
            {
                var a = outer[i];
                var b = outer[(i + 1) % outer.Count];
                normal.X += (a.Y - b.Y) * (a.Z + b.Z);
                normal.Y += (a.Z - b.Z) * (a.X + b.X);
                normal.Z += (a.X - b.X) * (a.Y + b.Y);
            }
            if (outer.Count == 3 && rings.Count == 1)
            {
                // The reader emits a single triangle directly, without projection.
                normal = Vector3d.CrossProduct(outer[1] - outer[0], outer[2] - outer[0]);
                if (!normal.Unitize()) return planeRefusal;
            }
            else
            {
                // Match projectRings2d and vec.normalize, including the +Z fallback.
                const double normalizationTolerance = 1e-10;
                var lengthSquared = normal * normal;
                normal = double.IsFinite(lengthSquared) && lengthSquared > normalizationTolerance * normalizationTolerance
                    ? normal * (1.0 / Math.Sqrt(lengthSquared)) : Vector3d.ZAxis;
            }
            // Any reader triangle is a convex combination of written vertices, so it stays
            // within the vertex slab. The source surface stays within its positive-weight
            // control hull slab. At a shared projected point their normal separation is
            // bounded by the sum of the two slabs, regardless of the reader's triangulation.
            var halfBudget = modelTolerance / 2;
            var origin = outer[0];
            if (!rings.All(ring => ring.All(point => PlaneDistance(point, origin, normal) <= halfBudget)) ||
                !(PlaneHullError(source, origin, normal) <= halfBudget)) return planeRefusal;
            // Use the native reader's f64 ring cutoff, projection and hole cut for encoding.
            return rings.Count > 1 && !CheckRings(rings, Point3d.Origin, false).RingsSurvive ? FacetedRingRefusal : null;
        }

        private static (bool RingsSurvive, bool RoundedCollapse) CheckRings(List<List<Point3d>> rings, Point3d origin, bool checkDisplay)
        {
            var lengths = rings.Select(ring => (uint)ring.Count).ToArray();
            var positions = new double[checked(3 * rings.Sum(ring => ring.Count))];
            var offset = 0;
            foreach (var ring in rings)
            foreach (var point in ring)
            {
                positions[offset++] = point.X - origin.X;
                positions[offset++] = point.Y - origin.Y;
                positions[offset++] = point.Z - origin.Z;
            }
            return Native.CheckFacetedRings(positions, lengths, checkDisplay);
        }

        private List<Point3d>? FacetedRing(int loop)
        {
            // Reproduce edit/breps.zig's loop point list from the table values, including
            // polyline interior points in the edge-use direction and without the last endpoint.
            List<Point3d> points = [];
            var end = (int)loopEdgeOffsets[loop + 1];
            var first = (int)loopEdgeOffsets[loop];
            if (first == end) return null;
            for (var use = first; use < end; use++)
            {
                var edge = (int)edgeOffsets[^1] + (int)useEdges[use];
                var curve = (int)curveOffsets[^1] + (int)edgeCurves[edge];
                var forward = useOrientations[use];
                var vertex = (int)vertexOffsets[^1] + (int)edgeVertices[2 * edge + 1 - forward];
                points.Add(ReadPoint(vertices, 3 * vertex));
                switch ((IfcBrepCurveKind)curveKinds[curve])
                {
                    case IfcBrepCurveKind.Line:
                        break;
                    case IfcBrepCurveKind.Polyline:
                        var start = (int)curveRealOffsets[curve] + 3;
                        var finish = (int)curveRealOffsets[curve + 1] - 3;
                        var sameSense = forward == edgeSameSense[edge];
                        for (var point = start; point < finish; point += 3)
                            points.Add(ReadPoint(curveReals, sameSense ? point : finish - 3 - (point - start)));
                        break;
                    default:
                        return null;
                }
            }
            return points;
        }

        private static bool SameBezierLocus(Curve a, Curve b, double bound)
        {
            using var left = a.ToNurbsCurve();
            using var right = b.ToNurbsCurve();
            if (left is null || right is null || left.SpanCount == 0 || left.SpanCount != right.SpanCount) return false;
            if (left.PointAtStart.DistanceTo(right.PointAtStart) > left.PointAtStart.DistanceTo(right.PointAtEnd) &&
                !right.Reverse()) return false;
            var degree = Math.Max(left.Degree, right.Degree);
            if (left.Degree < degree && !left.IncreaseDegree(degree) ||
                right.Degree < degree && !right.IncreaseDegree(degree)) return false;
            // Rhino's Bézier conversion indexes the control polygon, including slots for
            // repeated knots. Pair every nonempty span rather than indexing by span count.
            var leftSpans = BezierSpans(left);
            var rightSpans = BezierSpans(right);
            if (leftSpans.Length != left.SpanCount || leftSpans.Length != rightSpans.Length) return false;
            for (var i = 0; i < leftSpans.Length; i++)
            {
                using var aSpan = left.ConvertSpanToBezier(leftSpans[i]);
                using var bSpan = right.ConvertSpanToBezier(rightSpans[i]);
                if (aSpan is null || bSpan is null || !BezierWithin(aSpan, bSpan, bound)) return false;
            }
            return true;
        }

        private static int[] BezierSpans(NurbsCurve curve)
        {
            var degree = curve.Degree;
            return Enumerable.Range(0, curve.Points.Count - degree)
                .Where(i => curve.Knots[i + degree - 1] < curve.Knots[i + degree]).ToArray();
        }

        private static bool BezierWithin(BezierCurve left, BezierCurve right, double bound)
        {
            using var a = left.ToNurbsCurve();
            using var b = right.ToNurbsCurve();
            if (a is null || b is null || a.Points.Count != b.Points.Count) return false;
            var wa0 = a.Points[0].Weight;
            var wb0 = b.Points[0].Weight;
            var minWeight = double.PositiveInfinity;
            double maxWeightDelta = 0, maxPointDelta = 0, extent = 0;
            for (var i = 0; i < a.Points.Count; i++)
            {
                var p = a.Points[i];
                var q = b.Points[i];
                var w = p.Weight / wa0;
                var v = q.Weight / wb0;
                if (!(w > 0 && v > 0)) return false;
                minWeight = Math.Min(minWeight, Math.Min(w, v));
                maxWeightDelta = Math.Max(maxWeightDelta, Math.Abs(w - v));
                maxPointDelta = Math.Max(maxPointDelta, p.Location.DistanceTo(q.Location));
                extent = Math.Max(extent, q.Location.DistanceTo(b.Points[0].Location));
            }
            // The positional term follows from the convex hull. The L1 difference of the
            // two normalized Bernstein weight vectors is at most 2 max|w-v| / min(w,v).
            return maxPointDelta + extent * (2 * maxWeightDelta / minWeight) <= bound;
        }

        private CurveGeometry FitCurve(BrepEdge edge)
        {
            using var source = edge.ToNurbsCurve() ?? throw Invalid("The Rhino edge has no NURBS form.");
            if ((source.Knots.KnotMultiplicity(0) != source.Degree ||
                source.Knots.KnotMultiplicity(source.Knots.Count - 1) != source.Degree) &&
                !source.Knots.ClampEnd(CurveEnd.Both))
                throw Invalid("The NURBS edge could not be clamped.");
            var start = ModelPoint(edge.StartVertex.Location);
            var end = ModelPoint(edge.EndVertex.Location);
            var sourceStart = ModelPoint(edge.PointAtStart);
            var sourceEnd = ModelPoint(edge.PointAtEnd);
            // The original vertices are written for either encoding. A misplaced source vertex
            // must not be used to construct a replacement for the source curve.
            var bound = modelTolerance - FrameRoundoff * Math.Max(start.DistanceTo(Point3d.Origin), end.DistanceTo(Point3d.Origin));
            if (!(start.DistanceTo(sourceStart) <= bound && end.DistanceTo(sourceEnd) <= bound)) return ExactCurve(source);

            if (start != end && edge.IsLinear(supportTolerance / 4))
            {
                var segment = new Line(start, end);
                // The positive-weight source spline stays in the convex tube about this
                // segment when every control point is in the tube. Its endpoint projections
                // and continuity cover the segment to the same bound in the other direction.
                if (Enumerable.Range(0, source.Points.Count).All(i =>
                {
                    var control = source.Points[i];
                    if (!(control.Weight > 0 && double.IsFinite(control.Weight))) return false;
                    var point = ModelPoint(control.Location);
                    return point.DistanceTo(segment.ClosestPoint(point, limitToFiniteSegment: true)) <= bound;
                }))
                    return new(IfcBrepCurveKind.Line, [.. PointValues(edge.StartVertex.Location), .. DirectionValues(end - start)], []);
                return ExactCurve(source);
            }

            var candidate = ProposeNonlinearCurve(edge);
            if (candidate is null) return ExactCurve(source);
            using var fitted = ReadFittedTrim(edge, candidate);
            if (!fitted.IsValid ||
                fitted.PointAtStart.DistanceTo(candidate.SameSense ? start : end) > bound ||
                fitted.PointAtEnd.DistanceTo(candidate.SameSense ? end : start) > bound) return ExactCurve(source);
            using var modelSource = new NurbsCurve(source);
            for (var i = 0; i < source.Points.Count; i++)
            {
                var control = source.Points[i];
                if (!modelSource.Points.SetPoint(i, ModelPoint(control.Location), Weight(control))) return ExactCurve(source);
            }
            return modelSource.IsValid && SameBezierLocus(fitted, modelSource, bound) ? candidate : ExactCurve(source);
        }

        private CurveGeometry? ProposeNonlinearCurve(BrepEdge edge)
        {
            if (edge.TryGetArc(out var arc, supportTolerance / 4))
                return new(IfcBrepCurveKind.Circle, [.. FrameValues(arc.Plane), Length(arc.Radius)], [], ConicSense(edge, arc.Plane));
            if (edge.TryGetEllipse(out var ellipse, supportTolerance / 4))
                return new(IfcBrepCurveKind.Ellipse, [.. FrameValues(ellipse.Plane), Length(ellipse.Radius1), Length(ellipse.Radius2)],
                    [], ConicSense(edge, ellipse.Plane));
            if (edge.TryGetPolyline(out var polyline))
                return new(IfcBrepCurveKind.Polyline, polyline.SelectMany(PointValues).ToArray(), []);
            return null;
        }

        private CurveGeometry ExactCurve(NurbsCurve curve)
        {
            var knots = Knots(curve.Knots.Count, i => curve.Knots[i], curve.Degree);
            var points = Enumerable.Range(0, curve.Points.Count).Select(i => curve.Points[i]);
            var weights = curve.IsRational ? points.Select(Weight) : [];
            return new(IfcBrepCurveKind.BSpline, [.. points.SelectMany(point => PointValues(point.Location)), .. knots.Values, .. weights],
                [(uint)curve.Degree, (uint)curve.Points.Count, (uint)knots.Values.Count,
                    (uint)(Bit(curve.IsRational) | (Bit(curve.IsClosed) << 1)), .. knots.Multiplicities]);
        }

        private void AddCurve(CurveGeometry geometry)
        {
            edgeCurves.Add((uint)(curveKinds.Count - (int)curveOffsets[^1]));
            curveKinds.Add((byte)geometry.Kind);
            curveReals.AddRange(geometry.Reals);
            curveInts.AddRange(geometry.Ints);
            curveRealOffsets.Add((ulong)curveReals.Count);
            curveIntOffsets.Add((ulong)curveInts.Count);
        }

        private Curve ReadFittedTrim(BrepEdge edge, CurveGeometry geometry)
        {
            var data = geometry.Reals;
            if (geometry.Kind == IfcBrepCurveKind.Polyline)
                return new PolylineCurve(Enumerable.Range(0, data.Length / 3).Select(i => ReadPoint(data, 3 * i)));
            var frame = ReadFrame(data);
            var radiusX = data[9];
            var radiusY = data[^1];
            double Angle(BrepVertex vertex)
            {
                var delta = ModelPoint(vertex.Location) - frame.Origin;
                return Math.Atan2((delta * frame.YAxis) / radiusY, (delta * frame.XAxis) / radiusX);
            }
            var first = geometry.SameSense ? edge.StartVertex : edge.EndVertex;
            var last = geometry.SameSense ? edge.EndVertex : edge.StartVertex;
            var startAngle = Angle(first);
            var sweep = first.VertexIndex == last.VertexIndex ? Math.Tau : Angle(last) - startAngle;
            if (sweep <= 0) sweep += Math.Tau;
            frame.Rotate(startAngle, frame.Normal);
            var interval = new Interval(0, sweep);
            if (geometry.Kind == IfcBrepCurveKind.Circle)
                return new ArcCurve(new Arc(new Circle(frame, radiusX), interval));
            var ellipse = NurbsCurve.CreateFromArc(new Arc(new Circle(frame, 1), interval));
            // Scale along the original conic axes, not the rotated arc-start axes.
            ellipse.Transform(Transform.Scale(ReadFrame(data), radiusX, radiusY, 1));
            return ellipse;
        }

        private static Vector3d Radial(Point3d point, Plane frame)
        {
            var delta = point - frame.Origin;
            return delta - frame.Normal * (delta * frame.Normal);
        }

        private static bool ConicSense(Curve curve, Plane plane)
        {
            var t = curve.Domain.Mid;
            return curve.TangentAt(t) * Vector3d.CrossProduct(plane.Normal, Radial(curve.PointAt(t), plane)) >= 0;
        }

        private static Surface TrimToOuterLoop(Surface surface, BrepLoop loop)
        {
            var bounds = TrimBounds(loop);
            var u = surface.Domain(0);
            var v = surface.Domain(1);
            return surface.Trim(
                new Interval(Math.Max(u.T0, bounds.Min.X), Math.Min(u.T1, bounds.Max.X)),
                new Interval(Math.Max(v.T0, bounds.Min.Y), Math.Min(v.T1, bounds.Max.Y))) ??
                throw Invalid("A spherical patch could not be restricted to its trim domain.");
        }

        private static BoundingBox TrimBounds(BrepLoop loop)
        {
            var bounds = BoundingBox.Empty;
            foreach (var trim in loop.Trims) bounds.Union(trim.GetBoundingBox(true));
            return bounds;
        }

        private static bool Clamped(NurbsSurface surface) =>
            surface.KnotsU.ClampedAtStart && surface.KnotsU.ClampedAtEnd &&
            surface.KnotsV.ClampedAtStart && surface.KnotsV.ClampedAtEnd;

        private void WriteSurfaceSpline(NurbsSurface s)
        {
            var nu = s.Points.CountU;
            var nv = s.Points.CountV;
            var u = Knots(s.KnotsU.Count, i => s.KnotsU[i], s.OrderU - 1);
            var v = Knots(s.KnotsV.Count, i => s.KnotsV[i], s.OrderV - 1);
            surfaceKinds.Add((byte)IfcBrepSurfaceKind.BSpline);
            surfaceInts.AddRange([(uint)(s.OrderU - 1), (uint)(s.OrderV - 1), (uint)nu, (uint)nv,
                (uint)u.Values.Count, (uint)v.Values.Count,
                (uint)(Bit(s.IsRational) | (Bit(s.IsClosed(0)) << 1) | (Bit(s.IsClosed(1)) << 2))]);
            surfaceInts.AddRange(u.Multiplicities);
            surfaceInts.AddRange(v.Multiplicities);
            for (var i = 0; i < nu; i++)
                for (var j = 0; j < nv; j++) Point(surfaceReals, s.Points.GetControlPoint(i, j).Location);
            surfaceReals.AddRange(u.Values);
            surfaceReals.AddRange(v.Values);
            if (s.IsRational)
                for (var i = 0; i < nu; i++)
                    for (var j = 0; j < nv; j++) surfaceReals.Add(Weight(s.Points.GetControlPoint(i, j)));
        }

        private static (List<double> Values, List<uint> Multiplicities) Knots(int count, Func<int, double> get, int degree)
        {
            if (degree is < 1 or > 25 || count < 2)
                throw Invalid("The NURBS degree or knot count is outside the v1 table limits.");
            List<double> values = [get(0)];
            List<uint> multiplicities = [2]; // Rhino omits the first and last clamped knots.
            for (var i = 1; i < count; i++)
            {
                var knot = get(i);
                if (knot == values[^1]) multiplicities[^1]++;
                else
                {
                    if (!(knot > values[^1])) throw Invalid("NURBS knots must increase.");
                    values.Add(knot);
                    multiplicities.Add(1);
                }
            }
            multiplicities[^1]++;
            if (values.Count < 2 || multiplicities.Any(n => n > degree + 1))
                throw Invalid("Invalid clamped NURBS knot multiplicities.");
            return (values, multiplicities);
        }

        private void EndItem(IfcBrepItemKind kind)
        {
            if (encoding == IfcBrepEncoding.Faceted)
            {
                if (itemFacetRefusal is { } reason) throw Invalid(reason);
                var firstFace = (int)shellFaceOffsets[(int)shellOffsets[^1]];
                var firstLoop = (int)faceLoopOffsets[firstFace];
                if (surfaceKinds.Skip((int)surfaceOffsets[^1]).Any(surface => surface != (byte)IfcBrepSurfaceKind.Plane) ||
                    curveKinds.Skip((int)curveOffsets[^1]).Any(curve => curve is not ((byte)IfcBrepCurveKind.Line or (byte)IfcBrepCurveKind.Polyline)) ||
                    loopVertices.Skip(firstLoop).Any(vertex => vertex != uint.MaxValue))
                    throw Invalid("Faceted encoding requires planar faces with polygonal boundaries.");
            }
            itemKinds.Add((byte)kind);
            itemEncodings.Add((byte)(encoding == IfcBrepEncoding.Auto && itemFacetRefusal is not null
                ? IfcBrepEncoding.Advanced : encoding));
            if (measureDisplayPrecision && !HasDisplayCollapse) HasDisplayCollapse = ItemHasDisplayCollapse();
            itemFacetRefusal = null;
            surfaceOffsets.Add((ulong)surfaceKinds.Count);
            curveOffsets.Add((ulong)curveKinds.Count);
            vertexOffsets.Add((ulong)vertices.Count / 3);
            edgeOffsets.Add((ulong)edgeCurves.Count);
            shellOffsets.Add((ulong)shellClosed.Count);
        }

        internal IfcAnalyticBrepTables Finish()
        {
            if (itemKinds.Count == 0) throw Invalid("At least one Brep is required.");
            return new()
            {
                ItemKinds = [.. itemKinds], ItemEncodings = [.. itemEncodings], SurfaceOffsets = [.. surfaceOffsets],
                CurveOffsets = [.. curveOffsets], VertexOffsets = [.. vertexOffsets], EdgeOffsets = [.. edgeOffsets],
                ShellOffsets = [.. shellOffsets], SurfaceKinds = [.. surfaceKinds], SurfaceRealOffsets = [.. surfaceRealOffsets],
                SurfaceReals = [.. surfaceReals], SurfaceIntOffsets = [.. surfaceIntOffsets], SurfaceInts = [.. surfaceInts],
                CurveKinds = [.. curveKinds], CurveRealOffsets = [.. curveRealOffsets], CurveReals = [.. curveReals],
                CurveIntOffsets = [.. curveIntOffsets], CurveInts = [.. curveInts], VertexPositions = [.. vertices],
                EdgeVertices = [.. edgeVertices], EdgeCurves = [.. edgeCurves], EdgeSameSense = [.. edgeSameSense],
                ShellClosed = [.. shellClosed], ShellFaceOffsets = [.. shellFaceOffsets], FaceSurfaces = [.. faceSurfaces],
                FaceSameSense = [.. faceSameSense], FaceLoopOffsets = [.. faceLoopOffsets], LoopOrientations = [.. loopOrientations],
                LoopOuter = [.. loopOuter], LoopEdgeOffsets = [.. loopEdgeOffsets], LoopVertices = [.. loopVertices],
                UseEdges = [.. useEdges], UseOrientations = [.. useOrientations],
            };
        }

        private static ArgumentException Invalid(string message) => new(message, "breps");
        private static byte Bit(bool value) => value ? (byte)1 : (byte)0;
        private static double Weight(ControlPoint point) => double.IsFinite(point.Weight) && point.Weight > 0
            ? point.Weight : throw Invalid("NURBS weights must be positive and finite.");

        private double Length(double value)
        {
            var result = value * scale;
            return double.IsFinite(result) ? result : throw Invalid("The scaled Brep coordinates must be finite.");
        }

        private Point3d ModelPoint(Point3d point) => new(Length(point.X), Length(point.Y), Length(point.Z));

        private double[] PointValues(Point3d point) => [Length(point.X), Length(point.Y), Length(point.Z)];

        private void Point(List<double> output, Point3d point) => output.AddRange(PointValues(point));

        private static double[] DirectionValues(Vector3d vector)
        {
            if (!vector.Unitize()) throw Invalid("A Brep direction must be nonzero and finite.");
            return [vector.X, vector.Y, vector.Z];
        }

        private double[] FrameValues(Plane plane) =>
            [.. PointValues(plane.Origin), .. DirectionValues(plane.Normal), .. DirectionValues(plane.XAxis)];

        private static Point3d ReadPoint(IReadOnlyList<double> values, int offset = 0) =>
            new(values[offset], values[offset + 1], values[offset + 2]);

        // STEP keeps the f64 coordinates and radii. The native writer normalizes direction ratios.
        private static Vector3d WrittenUnit(double[] values, int offset)
        {
            var max = Math.Max(Math.Abs(values[offset]), Math.Max(Math.Abs(values[offset + 1]), Math.Abs(values[offset + 2])));
            var scaled = new Vector3d(values[offset] / max, values[offset + 1] / max, values[offset + 2] / max);
            return scaled / Math.Sqrt(scaled * scaled);
        }

        private static Plane ReadFrame(double[] values)
        {
            var z = WrittenUnit(values, 3);
            var x = WrittenUnit(values, 6);
            // IfcAxis2Placement3D fixes Z and projects the reference direction into its normal plane.
            var y = Vector3d.CrossProduct(z, x);
            return new Plane(ReadPoint(values), Vector3d.CrossProduct(y, z), y);
        }
    }
}
