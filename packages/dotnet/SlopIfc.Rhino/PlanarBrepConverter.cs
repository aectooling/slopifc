using Rhino.Geometry;

namespace SlopIfc.Rhino;

/// <summary>A caller-owned planar Brep, or no Brep and an explanation. The source mesh is unchanged.</summary>
public sealed record PlanarBrepResult(Brep? Brep, string Status);

/// <summary>Converts connected coplanar mesh regions into trimmed planar faces, retaining holes.
/// This does not reconstruct the original analytic surfaces or smooth tessellated curvature.</summary>
public static class PlanarBrepConverter
{
    public const int MaxInputFaces = 20_000;
    public const int MaxInputVertices = MaxInputFaces * 4;
    public const int MaxPlanarRegions = 256;
    public const int MaxBoundaryEdges = 40_000;
    public const int MaxBoundaryLoops = 512;

    /// <summary>Tolerance uses the mesh's current units. Work is bounded by input faces, planar regions
    /// and boundary edges. Rhino's individual native operations cannot be interrupted mid-call.</summary>
    public static PlanarBrepResult Convert(Mesh mesh, double tolerance, CancellationToken cancellationToken = default)
    {
        ArgumentNullException.ThrowIfNull(mesh);
        if (!double.IsFinite(tolerance) || tolerance <= 0) throw new ArgumentOutOfRangeException(nameof(tolerance));
        cancellationToken.ThrowIfCancellationRequested();
        if (mesh.Faces.Count > MaxInputFaces) return new(null, "Face limit");
        if (mesh.Vertices.Count > MaxInputVertices) return new(null, "Vertex limit");
        if (mesh.Faces.Count == 0 || !mesh.IsValid) return new(null, "Invalid mesh");
        using var work = mesh.DuplicateMesh();
        work.Ngons.Clear();
        // IFC render buffers often have separate vertices for each triangle or normal seam.
        work.Vertices.CombineIdentical(true, true);
        if (!work.IsValid) return new(null, "Invalid mesh");
        if (!work.IsManifold(true, out var oriented, out _) || !oriented) return new(null, "Non-manifold or unoriented mesh");
        cancellationToken.ThrowIfCancellationRequested();
        work.Ngons.AddPlanarNgons(tolerance, 3, 1, true);
        cancellationToken.ThrowIfCancellationRequested();
        var regions = Enumerable.Repeat(-1, work.Faces.Count).ToArray();
        var regionCount = 0;
        foreach (var ngon in work.Ngons)
        {
            foreach (var face in ngon.FaceIndexList())
            {
                if ((face & 1023) == 0) cancellationToken.ThrowIfCancellationRequested();
                regions[face] = regionCount;
            }
            regionCount++;
        }
        for (var face = 0; face < regions.Length; face++)
        {
            if ((face & 1023) == 0) cancellationToken.ThrowIfCancellationRequested();
            if (regions[face] == -1) regions[face] = regionCount++;
        }
        if (regionCount > MaxPlanarRegions) return new(null, "Region limit");

        var boundaries = Enumerable.Range(0, regionCount).Select(_ => new Dictionary<(int A, int B), (int From, int To)>()).ToArray();
        var normals = new Vector3d[regionCount];
        for (var i = 0; i < regions.Length; i++)
        {
            if ((i & 1023) == 0) cancellationToken.ThrowIfCancellationRequested();
            var face = work.Faces[i];
            var region = regions[i];
            var edges = boundaries[region];
            Edge(face.A, face.B); Edge(face.B, face.C);
            if (face.IsTriangle) Edge(face.C, face.A);
            else { Edge(face.C, face.D); Edge(face.D, face.A); }
            if (normals[region].SquareLength == 0)
                normals[region] = Vector3d.CrossProduct(work.Vertices.Point3dAt(face.B) - work.Vertices.Point3dAt(face.A),
                    work.Vertices.Point3dAt(face.C) - work.Vertices.Point3dAt(face.A));
            void Edge(int from, int to)
            {
                var key = from < to ? (from, to) : (to, from);
                if (!edges.Remove(key)) edges.Add(key, (from, to));
            }
        }
        if (boundaries.Sum(edges => edges.Count) > MaxBoundaryEdges) return new(null, "Boundary limit");

        var patches = new List<Brep>();
        Brep[]? joined = null;
        Brep? output = null;
        var loopCount = 0;
        try
        {
            for (var region = 0; region < boundaries.Length; region++)
            {
                cancellationToken.ThrowIfCancellationRequested();
                var edges = boundaries[region].Values;
                var next = new Dictionary<int, int>();
                foreach (var edge in edges)
                    if (!next.TryAdd(edge.From, edge.To)) return new(null, "Invalid planar boundary");
                var loops = new List<Curve>();
                try
                {
                    // Capture starts once: repeatedly enumerating a dictionary after
                    // removing entries would scan old slots again for every hole.
                    foreach (var start in next.Keys.ToArray())
                    {
                        if (!next.ContainsKey(start)) continue;
                        if (++loopCount > MaxBoundaryLoops) return new(null, "Boundary limit");
                        var current = start;
                        var points = new List<Point3d>();
                        do
                        {
                            if ((points.Count & 1023) == 0) cancellationToken.ThrowIfCancellationRequested();
                            points.Add(work.Vertices.Point3dAt(current));
                            if (!next.Remove(current, out current)) return new(null, "Invalid planar boundary");
                        } while (current != start);
                        if (points.Count < 3) return new(null, "Invalid planar boundary");
                        points.Add(points[0]);
                        var curve = new PolylineCurve(points);
                        loops.Add(curve);
                        if (!curve.TryGetPlane(out _, tolerance)) return new(null, "Invalid planar boundary");
                    }
                    if (loops.Count == 0) return new(null, "Invalid planar boundary");
                    var created = Brep.CreatePlanarBreps(loops, tolerance);
                    if (created is null || created.Length != 1)
                    {
                        if (created is not null) foreach (var patch in created) patch.Dispose();
                        return new(null, "Conversion failed");
                    }
                    var brep = created[0];
                    patches.Add(brep);
                    if (!brep.IsValid || !brep.Faces[0].TryGetPlane(out var plane, tolerance)) return new(null, "Conversion failed");
                    if (plane.Normal * normals[region] < 0) brep.Flip();
                }
                finally { foreach (var curve in loops) curve.Dispose(); }
            }
            cancellationToken.ThrowIfCancellationRequested();
            joined = Brep.JoinBreps(patches, tolerance);
            cancellationToken.ThrowIfCancellationRequested();
            if (joined is null || joined.Length == 0) return new(null, "Conversion failed");
            output = new Brep();
            foreach (var part in joined) output.Append(part);
            if (!output.IsValid || (work.IsClosed && !output.IsSolid)) return new(null, "Conversion failed");
            cancellationToken.ThrowIfCancellationRequested();
            var result = new PlanarBrepResult(output, "Converted");
            output = null;
            return result;
        }
        finally
        {
            output?.Dispose();
            if (joined is not null) foreach (var brep in joined) brep.Dispose();
            foreach (var brep in patches) brep.Dispose();
        }
    }
}
