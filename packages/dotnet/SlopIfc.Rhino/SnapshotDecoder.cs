namespace SlopIfc.Rhino;

// Decode chunk ranges with managed arrays so descriptor validation can run without a Rhino host.
internal static class SnapshotDecoder
{
    internal sealed record MeshData(double[] Vertices, float[] Normals, int[] Indices);

    internal static MeshData ReadGeometry(GeometrySnapshot snapshot, int geometry, CancellationToken cancellationToken = default)
    {
        if (snapshot.VertexStride is not (3 or 6)) throw Invalid("Vertex stride must be 3 or 6.");
        var stride = checked((int)snapshot.VertexStride);
        var vertexChunk = snapshot.GeometryVertexChunkIndices[geometry];
        var indexChunk = snapshot.GeometryIndexChunkIndices[geometry];
        if (vertexChunk >= snapshot.VertexChunks.Length || indexChunk >= snapshot.IndexChunks.Length) throw Invalid("Missing geometry chunk.");
        var vertices = snapshot.VertexChunks[vertexChunk];
        var indices = snapshot.IndexChunks[indexChunk];
        var vertexOffset = snapshot.GeometryVertexOffsets[geometry];
        var vertexCount = snapshot.GeometryVertexCounts[geometry];
        var indexOffset = snapshot.GeometryIndexOffsets[geometry];
        var indexCount = snapshot.GeometryIndexCounts[geometry];
        if (((ulong)vertexOffset + vertexCount) * (ulong)stride > (ulong)vertices.Length ||
            (ulong)indexOffset + indexCount > (ulong)indices.Length || indexCount % 3 != 0)
            throw Invalid("Invalid geometry range or triangle index count.");
        var points = new double[checked((int)vertexCount * 3)];
        var normals = stride == 6 ? new float[points.Length] : [];
        for (var i = 0; i < vertexCount; i++)
        {
            if ((i & 4095) == 0) cancellationToken.ThrowIfCancellationRequested();
            var start = checked(((int)vertexOffset + i) * stride);
            for (var k = 0; k < stride; k++)
                if (!float.IsFinite(vertices[start + k])) throw Invalid("Geometry contains a non-finite vertex or normal.");
            for (var k = 0; k < 3; k++)
            {
                points[i * 3 + k] = vertices[start + k];
                if (stride == 6) normals[i * 3 + k] = vertices[start + 3 + k];
            }
        }
        var localIndices = new int[checked((int)indexCount)];
        for (var i = 0; i < localIndices.Length; i++)
        {
            if ((i & 4095) == 0) cancellationToken.ThrowIfCancellationRequested();
            var index = indices[checked((int)indexOffset + i)];
            if (index < vertexOffset || (ulong)index >= (ulong)vertexOffset + vertexCount)
                throw Invalid("Triangle references a vertex outside its geometry range.");
            localIndices[i] = checked((int)(index - vertexOffset));
        }
        return new MeshData(points, normals, localIndices);
    }

    internal static double[] WorldMatrix(GeometrySnapshot snapshot, double metresToUnits)
    {
        if (!double.IsFinite(metresToUnits) || metresToUnits <= 0)
            throw new ArgumentOutOfRangeException(nameof(metresToUnits), "Unit scale must be finite and positive.");
        ValidateMatrix(snapshot.WorldFromModel);
        var result = (double[])snapshot.WorldFromModel.Clone();
        for (var row = 0; row < 3; row++)
        {
            result[12 + row] *= metresToUnits;
            if (!double.IsFinite(result[12 + row])) throw Invalid("Unit conversion overflowed the world placement.");
        }
        return result;
    }

    internal static void ValidateMatrix(ReadOnlySpan<double> matrix)
    {
        if (matrix.Length != 16) throw Invalid("A transform must have 16 elements.");
        foreach (var value in matrix)
            if (!double.IsFinite(value)) throw Invalid("Transform contains a non-finite value.");
        if (matrix[3] != 0 || matrix[7] != 0 || matrix[11] != 0 || matrix[15] != 1)
            throw Invalid("Expected an affine transform.");
    }

    internal static void ValidateTables(GeometrySnapshot s)
    {
        var geometries = s.GeometryVertexCounts.Length;
        if (s.GeometryVertexOffsets.Length != geometries || s.GeometryIndexOffsets.Length != geometries ||
            s.GeometryIndexCounts.Length != geometries || s.GeometryVertexChunkIndices.Length != geometries || s.GeometryIndexChunkIndices.Length != geometries)
            throw Invalid("Geometry table lengths differ.");
        var instances = s.InstanceGeometryIndices.Length;
        if (s.InstanceEntityIndices.Length != instances || s.InstanceMaterialIndices.Length != instances ||
            s.InstanceFlags.Length != instances || s.InstanceMatrices.Length != checked(instances * 16))
            throw Invalid("Instance table lengths differ.");
    }

    private static ArgumentException Invalid(string message) => new(message, "snapshot");
}
