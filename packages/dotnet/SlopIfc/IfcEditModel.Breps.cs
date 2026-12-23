namespace SlopIfc;

/// <summary>The encoding used for items without their own encoding column.</summary>
public enum IfcBrepEncoding : byte { Auto, Advanced, Faceted }
public enum IfcBrepItemKind : byte { Solid, Surface }
public enum IfcBrepSurfaceKind : byte { Plane, Cylinder, Sphere, Torus, BSpline }
public enum IfcBrepCurveKind : byte { Line, Circle, Ellipse, Polyline, BSpline }

/// <summary>Borrowed analytic Brep columns. Vertex positions are XYZ triples and edge vertices are start/end pairs.</summary>
/// <remarks>Indices are item-local. Offsets count rows and include a final sentinel. Coordinates are in project units.</remarks>
public readonly ref struct IfcAnalyticBrepColumns
{
    public ReadOnlySpan<byte> ItemKinds { get; init; }
    public ReadOnlySpan<byte> ItemEncodings { get; init; }
    public ReadOnlySpan<ulong> SurfaceOffsets { get; init; }
    public ReadOnlySpan<ulong> CurveOffsets { get; init; }
    public ReadOnlySpan<ulong> VertexOffsets { get; init; }
    public ReadOnlySpan<ulong> EdgeOffsets { get; init; }
    public ReadOnlySpan<ulong> ShellOffsets { get; init; }
    public ReadOnlySpan<byte> SurfaceKinds { get; init; }
    public ReadOnlySpan<ulong> SurfaceRealOffsets { get; init; }
    public ReadOnlySpan<double> SurfaceReals { get; init; }
    public ReadOnlySpan<ulong> SurfaceIntOffsets { get; init; }
    public ReadOnlySpan<uint> SurfaceInts { get; init; }
    public ReadOnlySpan<byte> CurveKinds { get; init; }
    public ReadOnlySpan<ulong> CurveRealOffsets { get; init; }
    public ReadOnlySpan<double> CurveReals { get; init; }
    public ReadOnlySpan<ulong> CurveIntOffsets { get; init; }
    public ReadOnlySpan<uint> CurveInts { get; init; }
    public ReadOnlySpan<double> VertexPositions { get; init; }
    public ReadOnlySpan<uint> EdgeVertices { get; init; }
    public ReadOnlySpan<uint> EdgeCurves { get; init; }
    public ReadOnlySpan<byte> EdgeSameSense { get; init; }
    public ReadOnlySpan<byte> ShellClosed { get; init; }
    public ReadOnlySpan<ulong> ShellFaceOffsets { get; init; }
    public ReadOnlySpan<uint> FaceSurfaces { get; init; }
    public ReadOnlySpan<byte> FaceSameSense { get; init; }
    public ReadOnlySpan<ulong> FaceLoopOffsets { get; init; }
    public ReadOnlySpan<byte> LoopOrientations { get; init; }
    public ReadOnlySpan<byte> LoopOuter { get; init; }
    public ReadOnlySpan<ulong> LoopEdgeOffsets { get; init; }
    public ReadOnlySpan<uint> LoopVertices { get; init; }
    public ReadOnlySpan<uint> UseEdges { get; init; }
    public ReadOnlySpan<byte> UseOrientations { get; init; }
}

/// <summary>Array-backed analytic Brep tables for hosts constructing columnar input.</summary>
public sealed class IfcAnalyticBrepTables
{
    public byte[] ItemKinds { get; init; } = [];
    public byte[] ItemEncodings { get; init; } = [];
    public ulong[] SurfaceOffsets { get; init; } = [];
    public ulong[] CurveOffsets { get; init; } = [];
    public ulong[] VertexOffsets { get; init; } = [];
    public ulong[] EdgeOffsets { get; init; } = [];
    public ulong[] ShellOffsets { get; init; } = [];
    public byte[] SurfaceKinds { get; init; } = [];
    public ulong[] SurfaceRealOffsets { get; init; } = [];
    public double[] SurfaceReals { get; init; } = [];
    public ulong[] SurfaceIntOffsets { get; init; } = [];
    public uint[] SurfaceInts { get; init; } = [];
    public byte[] CurveKinds { get; init; } = [];
    public ulong[] CurveRealOffsets { get; init; } = [];
    public double[] CurveReals { get; init; } = [];
    public ulong[] CurveIntOffsets { get; init; } = [];
    public uint[] CurveInts { get; init; } = [];
    public double[] VertexPositions { get; init; } = [];
    public uint[] EdgeVertices { get; init; } = [];
    public uint[] EdgeCurves { get; init; } = [];
    public byte[] EdgeSameSense { get; init; } = [];
    public byte[] ShellClosed { get; init; } = [];
    public ulong[] ShellFaceOffsets { get; init; } = [];
    public uint[] FaceSurfaces { get; init; } = [];
    public byte[] FaceSameSense { get; init; } = [];
    public ulong[] FaceLoopOffsets { get; init; } = [];
    public byte[] LoopOrientations { get; init; } = [];
    public byte[] LoopOuter { get; init; } = [];
    public ulong[] LoopEdgeOffsets { get; init; } = [];
    public uint[] LoopVertices { get; init; } = [];
    public uint[] UseEdges { get; init; } = [];
    public byte[] UseOrientations { get; init; } = [];

    public IfcAnalyticBrepColumns AsColumns() => new()
    {
        ItemKinds = ItemKinds,
        ItemEncodings = ItemEncodings,
        SurfaceOffsets = SurfaceOffsets,
        CurveOffsets = CurveOffsets,
        VertexOffsets = VertexOffsets,
        EdgeOffsets = EdgeOffsets,
        ShellOffsets = ShellOffsets,
        SurfaceKinds = SurfaceKinds,
        SurfaceRealOffsets = SurfaceRealOffsets,
        SurfaceReals = SurfaceReals,
        SurfaceIntOffsets = SurfaceIntOffsets,
        SurfaceInts = SurfaceInts,
        CurveKinds = CurveKinds,
        CurveRealOffsets = CurveRealOffsets,
        CurveReals = CurveReals,
        CurveIntOffsets = CurveIntOffsets,
        CurveInts = CurveInts,
        VertexPositions = VertexPositions,
        EdgeVertices = EdgeVertices,
        EdgeCurves = EdgeCurves,
        EdgeSameSense = EdgeSameSense,
        ShellClosed = ShellClosed,
        ShellFaceOffsets = ShellFaceOffsets,
        FaceSurfaces = FaceSurfaces,
        FaceSameSense = FaceSameSense,
        FaceLoopOffsets = FaceLoopOffsets,
        LoopOrientations = LoopOrientations,
        LoopOuter = LoopOuter,
        LoopEdgeOffsets = LoopEdgeOffsets,
        LoopVertices = LoopVertices,
        UseEdges = UseEdges,
        UseOrientations = UseOrientations,
    };
}

public sealed partial class IfcEditModel
{
    /// <summary>Appends one analytic representation item per input item in one transaction.</summary>
    public IfcMutationResult AddAnalyticBreps(IfcAnalyticBrepColumns columns,
        IfcBrepEncoding encoding = IfcBrepEncoding.Auto, ulong? expectedRevision = null,
        CancellationToken cancellationToken = default) =>
        AddAnalyticBrepsCore(columns, encoding, expectedRevision, cancellationToken, null);

    internal unsafe IfcMutationResult AddAnalyticBrepsCore(IfcAnalyticBrepColumns columns,
        IfcBrepEncoding encoding, ulong? expectedRevision,
        CancellationToken cancellationToken, ulong? transaction)
    {
        Require(1UL << 30);
        using var lease = Lease();
        using var cancellation = new EditCancellation(cancellationToken);
        var options = BuilderOptions(cancellation, expectedRevision, transaction);
        fixed (byte* itemKinds = columns.ItemKinds, itemEncodings = columns.ItemEncodings, surfaceKinds = columns.SurfaceKinds)
        fixed (byte* curveKinds = columns.CurveKinds, edgeSameSense = columns.EdgeSameSense, shellClosed = columns.ShellClosed)
        fixed (byte* faceSameSense = columns.FaceSameSense, loopOrientations = columns.LoopOrientations, loopOuter = columns.LoopOuter)
        fixed (byte* useOrientations = columns.UseOrientations)
        fixed (ulong* surfaceOffsets = columns.SurfaceOffsets, curveOffsets = columns.CurveOffsets, vertexOffsets = columns.VertexOffsets)
        fixed (ulong* edgeOffsets = columns.EdgeOffsets, shellOffsets = columns.ShellOffsets, surfaceRealOffsets = columns.SurfaceRealOffsets)
        fixed (ulong* surfaceIntOffsets = columns.SurfaceIntOffsets, curveRealOffsets = columns.CurveRealOffsets, curveIntOffsets = columns.CurveIntOffsets)
        fixed (ulong* shellFaceOffsets = columns.ShellFaceOffsets, faceLoopOffsets = columns.FaceLoopOffsets, loopEdgeOffsets = columns.LoopEdgeOffsets)
        fixed (uint* surfaceInts = columns.SurfaceInts, curveInts = columns.CurveInts, edgeVertices = columns.EdgeVertices)
        fixed (uint* edgeCurves = columns.EdgeCurves, faceSurfaces = columns.FaceSurfaces, loopVertices = columns.LoopVertices)
        fixed (uint* useEdges = columns.UseEdges)
        fixed (double* surfaceReals = columns.SurfaceReals, curveReals = columns.CurveReals, vertexPositions = columns.VertexPositions)
        {
            var native = new EditBrepColumns
            {
                Header = EditHeader.For<EditBrepColumns>(), TableVersion = 1, Encoding = (uint)encoding, RealWidth = 8,
                ItemKinds = Span(itemKinds, columns.ItemKinds.Length),
                ItemEncodings = Span(itemEncodings, columns.ItemEncodings.Length),
                SurfaceOffsets = Span(surfaceOffsets, columns.SurfaceOffsets.Length),
                CurveOffsets = Span(curveOffsets, columns.CurveOffsets.Length),
                VertexOffsets = Span(vertexOffsets, columns.VertexOffsets.Length),
                EdgeOffsets = Span(edgeOffsets, columns.EdgeOffsets.Length),
                ShellOffsets = Span(shellOffsets, columns.ShellOffsets.Length),
                SurfaceKinds = Span(surfaceKinds, columns.SurfaceKinds.Length),
                SurfaceRealOffsets = Span(surfaceRealOffsets, columns.SurfaceRealOffsets.Length),
                SurfaceReals = Span(surfaceReals, columns.SurfaceReals.Length),
                SurfaceIntOffsets = Span(surfaceIntOffsets, columns.SurfaceIntOffsets.Length),
                SurfaceInts = Span(surfaceInts, columns.SurfaceInts.Length),
                CurveKinds = Span(curveKinds, columns.CurveKinds.Length),
                CurveRealOffsets = Span(curveRealOffsets, columns.CurveRealOffsets.Length),
                CurveReals = Span(curveReals, columns.CurveReals.Length),
                CurveIntOffsets = Span(curveIntOffsets, columns.CurveIntOffsets.Length),
                CurveInts = Span(curveInts, columns.CurveInts.Length),
                VertexPositions = Span(vertexPositions, VectorCount(columns.VertexPositions.Length, 3, nameof(columns.VertexPositions))),
                EdgeVertices = Span(edgeVertices, VectorCount(columns.EdgeVertices.Length, 2, nameof(columns.EdgeVertices))),
                EdgeCurves = Span(edgeCurves, columns.EdgeCurves.Length),
                EdgeSameSense = Span(edgeSameSense, columns.EdgeSameSense.Length),
                ShellClosed = Span(shellClosed, columns.ShellClosed.Length),
                ShellFaceOffsets = Span(shellFaceOffsets, columns.ShellFaceOffsets.Length),
                FaceSurfaces = Span(faceSurfaces, columns.FaceSurfaces.Length),
                FaceSameSense = Span(faceSameSense, columns.FaceSameSense.Length),
                FaceLoopOffsets = Span(faceLoopOffsets, columns.FaceLoopOffsets.Length),
                LoopOrientations = Span(loopOrientations, columns.LoopOrientations.Length),
                LoopOuter = Span(loopOuter, columns.LoopOuter.Length),
                LoopEdgeOffsets = Span(loopEdgeOffsets, columns.LoopEdgeOffsets.Length),
                LoopVertices = Span(loopVertices, columns.LoopVertices.Length),
                UseEdges = Span(useEdges, columns.UseEdges.Length),
                UseOrientations = Span(useOrientations, columns.UseOrientations.Length),
            };
            var status = EditNative.AnalyticBreps(handle, &native, &options.Base, out var result, out var error);
            try { return Mutation(status, result, error, cancellationToken, created: true); }
            catch (IfcEditException refusal) when (refusal.Code == IfcEditErrorCode.BrepEncodingUnavailable)
            {
                var requested = encoding;
                if (!columns.ItemEncodings.IsEmpty)
                {
                    if (refusal.Details?.TableRow is not { } row || row >= (ulong)columns.ItemEncodings.Length) throw;
                    requested = (IfcBrepEncoding)columns.ItemEncodings[(int)row];
                }
                // Keep this dispatch in sync with itemEncoding in src/slopifc/edit/breps.zig,
                // the sole BrepEncodingUnavailable site. It rejects Faceted for non-polyhedral
                // geometry and rejects Advanced (including resolved Auto) only for IFC2X3.
                throw new IfcEditException(refusal, requested == IfcBrepEncoding.Faceted
                    ? "Faceted Brep encoding cannot represent this geometry. It requires planar faces and polygonal boundaries."
                    : "Advanced Breps require IFC4 or IFC4X3 and cannot be written in IFC2X3.");
            }
        }
    }
}
