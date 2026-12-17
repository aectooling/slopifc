using System.Drawing;
using Rhino.Geometry;

namespace SlopIfc.Rhino;

/// <summary>Material values, independent of a Rhino document.</summary>
public sealed record RhinoMaterial(string Name, Color DiffuseColor, double Opacity);

/// <summary>Meshes and materials have matching indices. Meshes are owned by the caller.</summary>
public sealed record RhinoEntityGeometry(ulong ExpressId, IReadOnlyList<Mesh> Meshes, IReadOnlyList<RhinoMaterial> Materials);

/// <summary>Meshes are in model coordinates and target units. WorldFromModel restores the original placement in those same units.</summary>
public sealed record RhinoGeometryResult(IReadOnlyList<RhinoEntityGeometry> Entities, Transform WorldFromModel)
{
    public ulong OwnerGeneration { get; init; }
    public ulong RenderedRevision { get; init; }
    public ulong? ContentRevision { get; init; }
    public bool IsStale { get; init; }
}

public static class RhinoGeometryConverter
{
    /// <summary>Copies selected visible instances to independent Rhino meshes, retaining IFC Z-up.
    /// Null selects all entities; an empty collection selects none. metresToUnits is 1000 for millimetres.</summary>
    public static RhinoGeometryResult Convert(GeometrySnapshot snapshot, double metresToUnits = 1,
        IReadOnlyCollection<ulong>? expressIds = null, CancellationToken cancellationToken = default)
    {
        ArgumentNullException.ThrowIfNull(snapshot);
        if (!double.IsFinite(metresToUnits) || metresToUnits <= 0)
            throw new ArgumentOutOfRangeException(nameof(metresToUnits), "Unit scale must be finite and positive.");
        cancellationToken.ThrowIfCancellationRequested();
        SnapshotDecoder.ValidateTables(snapshot);
        var world = FromColumnMajor(SnapshotDecoder.WorldMatrix(snapshot, metresToUnits));
        var selected = expressIds?.ToHashSet();
        var entities = new Dictionary<ulong, (List<Mesh> Meshes, List<RhinoMaterial> Materials)>();
        var cache = new Dictionary<uint, Mesh>();
        var materials = ReadMaterials(snapshot);
        try
        {
            for (var i = 0; i < snapshot.InstanceGeometryIndices.Length; i++)
            {
                cancellationToken.ThrowIfCancellationRequested();
                var entityIndex = snapshot.InstanceEntityIndices[i];
                var geometryIndex = snapshot.InstanceGeometryIndices[i];
                var materialIndex = snapshot.InstanceMaterialIndices[i];
                if (entityIndex >= snapshot.EntityExpressIds.Length || geometryIndex >= snapshot.GeometryVertexCounts.Length || materialIndex >= materials.Length)
                    throw Invalid("Instance references a missing entity, geometry or material.");
                var id = snapshot.EntityExpressIds[entityIndex];
                if ((snapshot.InstanceFlags[i] & 0x08) != 0 || (selected is not null && !selected.Contains(id))) continue;
                if (!cache.TryGetValue(geometryIndex, out var source))
                {
                    var data = SnapshotDecoder.ReadGeometry(snapshot, checked((int)geometryIndex), cancellationToken);
                    source = CreateMesh(data, cancellationToken);
                    cache.Add(geometryIndex, source);
                }
                var mesh = source.DuplicateMesh();
                try
                {
                    TransformInstance(mesh, snapshot, i, metresToUnits, cancellationToken);
                    if (!entities.TryGetValue(id, out var entity))
                    {
                        entity = ([], []);
                        entities.Add(id, entity);
                    }
                    entity.Meshes.Add(mesh);
                    entity.Materials.Add(materials[materialIndex]);
                }
                catch { mesh.Dispose(); throw; }
            }
            return new RhinoGeometryResult(entities.Select(pair => new RhinoEntityGeometry(pair.Key,
                pair.Value.Meshes.AsReadOnly(), pair.Value.Materials.AsReadOnly())).ToArray(), world)
            {
                OwnerGeneration = snapshot.OwnerGeneration, RenderedRevision = snapshot.RenderedRevision, ContentRevision = snapshot.ContentRevision, IsStale = snapshot.IsStale,
            };
        }
        catch
        {
            foreach (var entity in entities.Values)
                foreach (var mesh in entity.Meshes) mesh.Dispose();
            throw;
        }
        finally { foreach (var mesh in cache.Values) mesh.Dispose(); }
    }

    internal static void TransformInstance(Mesh mesh, GeometrySnapshot snapshot, int instance, double metresToUnits, CancellationToken token)
    {
        var transform = FromColumnMajor(snapshot.InstanceMatrices.AsSpan(instance * 16, 16));
        for (var row = 0; row < 3; row++)
            for (var col = 0; col < 4; col++)
            {
                transform[row,col] *= metresToUnits;
                if (!double.IsFinite(transform[row,col])) throw Invalid("Unit conversion overflowed an instance transform.");
            }
        var determinant = LinearDeterminant(transform);
        if (!double.IsFinite(determinant) || determinant == 0) throw Invalid("Instance transform is singular or too large.");
        token.ThrowIfCancellationRequested();
        if (!mesh.Transform(transform)) throw Invalid("Instance transform failed.");
        if (determinant < 0) mesh.Flip(true,true,true);
        token.ThrowIfCancellationRequested();
    }

    internal static Mesh CreateMesh(SnapshotDecoder.MeshData data, CancellationToken cancellationToken)
    {
        var mesh = new Mesh();
        try
        {
            mesh.Vertices.UseDoublePrecisionVertices = true;
            var vertexCount = data.Vertices.Length / 3;
            mesh.Vertices.Capacity = vertexCount;
            mesh.Faces.Capacity = data.Indices.Length / 3;
            if (data.Normals.Length > 0) mesh.Normals.Capacity = vertexCount;
            // Bulk native calls avoid one crossing per vertex/normal. Reuse a bounded
            // buffer so large geometry does not require another full-sized copy.
            var points = new Point3d[Math.Min(4096, vertexCount)];
            var normals = data.Normals.Length == 0 ? [] : new Vector3f[points.Length];
            for (var start = 0; start < vertexCount; start += points.Length)
            {
                cancellationToken.ThrowIfCancellationRequested();
                var length = Math.Min(points.Length, vertexCount - start);
                if (length != points.Length)
                {
                    Array.Resize(ref points, length);
                    if (normals.Length > 0) Array.Resize(ref normals, length);
                }
                for (var i = 0; i < length; i++)
                {
                    var offset = (start + i) * 3;
                    points[i] = new(data.Vertices[offset], data.Vertices[offset + 1], data.Vertices[offset + 2]);
                    if (normals.Length > 0) normals[i] = new(data.Normals[offset], data.Normals[offset + 1], data.Normals[offset + 2]);
                }
                mesh.Vertices.AddVertices(points);
                if (normals.Length > 0 && !mesh.Normals.AddRange(normals)) throw Invalid("Copying mesh normals failed.");
            }
            for (var i = 0; i < data.Indices.Length; i += 3)
            {
                if ((i & 4095) == 0) cancellationToken.ThrowIfCancellationRequested();
                mesh.Faces.AddFace(data.Indices[i], data.Indices[i + 1], data.Indices[i + 2]);
            }
            if (data.Normals.Length == 0) mesh.Normals.ComputeNormals();
            cancellationToken.ThrowIfCancellationRequested();
            return mesh;
        }
        catch { mesh.Dispose(); throw; }
    }

    internal static RhinoMaterial[] ReadMaterials(GeometrySnapshot snapshot)
    {
        if (snapshot.MaterialRgba.Length != checked(snapshot.MaterialNames.Length * 4)) throw Invalid("Invalid material table.");
        return snapshot.MaterialNames.Select((name, i) =>
        {
            var offset = i * 4;
            for (var j = 0; j < 4; j++)
                if (!float.IsFinite(snapshot.MaterialRgba[offset + j])) throw Invalid("Material contains a non-finite colour.");
            return new RhinoMaterial(name, Color.FromArgb(Channel(0), Channel(1), Channel(2)),
                Math.Clamp(snapshot.MaterialRgba[offset + 3], 0, 1));
            int Channel(int j) => (int)Math.Round(Math.Clamp(snapshot.MaterialRgba[offset + j], 0, 1) * 255);
        }).ToArray();
    }

    internal static Transform FromColumnMajor(ReadOnlySpan<double> matrix)
    {
        SnapshotDecoder.ValidateMatrix(matrix);
        var result = Transform.Identity;
        for (var row = 0; row < 4; row++)
            for (var col = 0; col < 4; col++)
                result[row, col] = matrix[col * 4 + row];
        return result;
    }

    private static Transform FromColumnMajor(ReadOnlySpan<float> matrix)
    {
        Span<double> values = stackalloc double[16];
        for (var i = 0; i < 16; i++) values[i] = matrix[i];
        return FromColumnMajor(values);
    }

    private static double LinearDeterminant(Transform t) =>
        t.M00 * (t.M11 * t.M22 - t.M12 * t.M21) -
        t.M01 * (t.M10 * t.M22 - t.M12 * t.M20) +
        t.M02 * (t.M10 * t.M21 - t.M11 * t.M20);

    private static ArgumentException Invalid(string message) => new(message, "snapshot");
}
