using System.Runtime.CompilerServices;

namespace SlopIfc;

public sealed partial class IfcRayIndex
{
    // A managed snapshot and a leased native descriptor use the same chunk-relative indices.
    private readonly record struct Chunk<T>(T[]? Array, NativeSpan NativeData) where T : unmanaged
    {
        public ReadOnlySpan<T> Span => Array is null ? Native.ReadSpan<T>(NativeData) : Array;
    }

    private readonly ref struct Source
    {
        public readonly int Stride;
        public readonly ReadOnlySpan<uint> VertexOffsets, VertexCounts, IndexOffsets, IndexCounts, VertexChunks, IndexChunks;
        public readonly ReadOnlySpan<uint> Geometries, Entities;
        public readonly ReadOnlySpan<ulong> Products;
        public readonly ReadOnlySpan<float> Matrices;
        public readonly ReadOnlySpan<double> World;
        private readonly GeometrySnapshot? snapshot;
        private readonly ReadOnlySpan<NativeSpan> vertices, indices;

        public Source(GeometrySnapshot s)
        {
            snapshot = s;
            Stride = checked((int)s.VertexStride);
            VertexOffsets = s.GeometryVertexOffsets;
            VertexCounts = s.GeometryVertexCounts;
            IndexOffsets = s.GeometryIndexOffsets;
            IndexCounts = s.GeometryIndexCounts;
            VertexChunks = s.GeometryVertexChunkIndices;
            IndexChunks = s.GeometryIndexChunkIndices;
            Geometries = s.InstanceGeometryIndices;
            Entities = s.InstanceEntityIndices;
            Products = s.EntityExpressIds;
            Matrices = s.InstanceMatrices;
            World = s.WorldFromModel;
        }

        public Source(RenderDescriptor d)
        {
            if (d.Reserved != 0 || (d.FeatureFlags & ~1u) != 0)
                throw new IfcException("Incompatible native geometry descriptor.");
            Stride = checked((int)d.VertexStride);
            VertexOffsets = Native.ReadSpan<uint>(d.GeometryVertexOffsets);
            VertexCounts = Native.ReadSpan<uint>(d.GeometryVertexCounts);
            IndexOffsets = Native.ReadSpan<uint>(d.GeometryIndexOffsets);
            IndexCounts = Native.ReadSpan<uint>(d.GeometryIndexCounts);
            VertexChunks = Native.ReadSpan<uint>(d.GeometryVertexChunkIndices);
            IndexChunks = Native.ReadSpan<uint>(d.GeometryIndexChunkIndices);
            Geometries = Native.ReadSpan<uint>(d.InstanceGeometryIndices);
            Entities = Native.ReadSpan<uint>(d.InstanceEntityIndices);
            Products = Native.ReadSpan<ulong>(d.EntityExpressIds);
            Matrices = Native.ReadSpan<float>(d.InstanceMatrices);
            World = Native.ReadSpan<double>(d.WorldFromModel);
            vertices = Native.ReadSpan<NativeSpan>(d.VertexChunks);
            indices = Native.ReadSpan<NativeSpan>(d.IndexChunks);
        }

        public Mesh ReadMesh(int g)
        {
            var v = VertexChunks[g];
            var i = IndexChunks[g];
            if (v >= (snapshot?.VertexChunks.Length ?? vertices.Length) ||
                i >= (snapshot?.IndexChunks.Length ?? indices.Length))
                throw new ArgumentException("Missing geometry chunk.");
            Chunk<float> positions = snapshot is null ? new(null, vertices[(int)v]) : new(snapshot.VertexChunks[v], default);
            Chunk<uint> triangles = snapshot is null ? new(null, indices[(int)i]) : new(snapshot.IndexChunks[i], default);
            var end = (ulong)VertexOffsets[g] + VertexCounts[g];
            if (end * (ulong)Stride > (ulong)positions.Span.Length ||
                (ulong)IndexOffsets[g] + IndexCounts[g] > (ulong)triangles.Span.Length || IndexCounts[g] % 3 != 0)
                throw new ArgumentException("Invalid triangle range.");
            return new(positions, triangles, Stride, (int)IndexOffsets[g], (int)IndexCounts[g], VertexOffsets[g], end);
        }
    }

    private sealed class Mesh
    {
        public readonly Chunk<float> Vertices;
        public readonly Chunk<uint> Indices;
        public readonly int Stride, Offset;
        public readonly Tree Tree;

        public Mesh(Chunk<float> vertices, Chunk<uint> indices, int stride, int offset, int count, uint first, ulong end)
        {
            Vertices = vertices;
            Indices = indices;
            Stride = stride;
            Offset = offset;
            var bounds = new Box[count / 3];
            var v = vertices.Span;
            var ids = indices.Span.Slice(offset, count);
            for (int i = 0; i < count; i++)
            {
                if (ids[i] < first || ids[i] >= end)
                    throw new ArgumentException("Triangle references a vertex outside its mesh.");
                var point = Vec.Vertex(v, (int)ids[i] * stride);
                if (!point.Finite) throw new ArgumentException("Non-finite vertex.");
                bounds[i / 3] = i % 3 == 0 ? new(point, point) : bounds[i / 3].Include(point);
            }
            Tree = new(bounds, 8);
        }
    }

    private readonly record struct Placement(Vec Origin, Vec X, Vec Y, Vec Z)
    {
        [MethodImpl(MethodImplOptions.AggressiveInlining)]
        public Vec Point(Vec v) => new(
            Origin.X + (X.X * v.X + Y.X * v.Y + Z.X * v.Z),
            Origin.Y + (X.Y * v.X + Y.Y * v.Y + Z.Y * v.Z),
            Origin.Z + (X.Z * v.X + Y.Z * v.Y + Z.Z * v.Z));
    }

    private readonly record struct Instance(ulong Product, Mesh Mesh, Placement Placement, Box Bounds,
        Vec RowX, Vec RowY, Vec RowZ, Vec BasePadding)
    {
        public Vec ToLocal(Vec v) => new(RowX.Dot(v), RowY.Dot(v), RowZ.Dot(v));

        public Vec Padding(Vec origin, Vec uncertainty)
        {
            var scale = origin.Abs * (16 * Roundoff) + uncertainty;
            return BasePadding + new Vec(RowX.Abs.Dot(scale), RowY.Abs.Dot(scale), RowZ.Abs.Dot(scale));
        }
    }

    private readonly Instance[] instances;
    private readonly Tree scene;

    internal IfcRayIndex(RenderDescriptor descriptor) : this(ReadNative(descriptor)) { }

    private static List<Instance> ReadNative(RenderDescriptor descriptor)
    {
        var result = new List<Instance>();
        AddInstances(result, new Source(descriptor));
        return result;
    }

    private IfcRayIndex(List<Instance> items)
    {
        instances = items.ToArray();
        scene = new(items.Select(i => i.Bounds).ToArray(), 2);
    }

    private static void AddInstances(List<Instance> items, Source s)
    {
        var count = s.VertexCounts.Length;
        if (s.Stride is not (3 or 6) || s.VertexOffsets.Length != count || s.IndexOffsets.Length != count ||
            s.IndexCounts.Length != count || s.VertexChunks.Length != count || s.IndexChunks.Length != count ||
            s.Entities.Length != s.Geometries.Length || s.Matrices.Length != 16L * s.Geometries.Length)
            throw new ArgumentException("Invalid geometry or instance table.");
        var world = s.World;
        if (world.Length != 16 || world[3] != 0 || world[7] != 0 || world[11] != 0 || world[15] != 1)
            throw new ArgumentException("Expected an affine world matrix.");
        var wx = Vec.Read(world, 0);
        var wy = Vec.Read(world, 4);
        var wz = Vec.Read(world, 8);
        var shift = Vec.Read(world, 12);
        Vec Transform(Vec v) => wx * v.X + wy * v.Y + wz * v.Z;
        items.EnsureCapacity(checked(items.Count + s.Geometries.Length));
        var meshes = new Mesh?[count];
        for (int i = 0; i < s.Geometries.Length; i++)
        {
            if (s.Geometries[i] >= count || s.Entities[i] >= s.Products.Length)
                throw new ArgumentException("Invalid instance reference.");
            var product = s.Products[(int)s.Entities[i]];
            if (product == 0) throw new ArgumentException("Product ID zero is reserved for misses.");
            var g = (int)s.Geometries[i];
            var mesh = meshes[g] ??= s.ReadMesh(g);
            if (s.IndexCounts[g] == 0) continue;
            var m = s.Matrices.Slice(i * 16, 16);
            if (m[3] != 0 || m[7] != 0 || m[11] != 0 || m[15] != 1)
                throw new ArgumentException("Expected an affine instance matrix.");
            var x = Transform(Vec.Vertex(m, 0));
            var y = Transform(Vec.Vertex(m, 4));
            var z = Transform(Vec.Vertex(m, 8));
            var origin = shift + Transform(Vec.Vertex(m, 12));
            var det = x.Dot(y.Cross(z));
            if (!origin.Finite || !double.IsFinite(det) || det == 0)
                throw new ArgumentException("Expected a finite, invertible placement.");

            var placement = new Placement(origin, x, y, z);
            var bounds = mesh.Tree.Root.Transform(placement);
            if (!bounds.Min.Finite || !bounds.Max.Finite)
                throw new ArgumentException("Placement overflows world coordinates.");
            Vec rx = y.Cross(z) / det, ry = z.Cross(x) / det, rz = x.Cross(y) / det;
            var extent = mesh.Tree.Root.Min.Abs.Max(mesh.Tree.Root.Max.Abs);
            var scale = origin.Abs + bounds.Min.Abs.Max(bounds.Max.Abs) +
                x.Abs * extent.X + y.Abs * extent.Y + z.Abs * extent.Z;

            // Bound (inverse * forward - I) over the whole mesh. Cancellation when
            // computing the inverse can move a ray outside even a zero-width leaf.
            double Padding(Vec row, Vec axis)
            {
                var residual = new Vec(row.Dot(x), row.Dot(y), row.Dot(z)) - axis;
                return residual.Abs.Dot(extent) + 16 * Roundoff * row.Abs.Dot(scale);
            }
            var padding = new Vec(Padding(rx, new(1, 0, 0)), Padding(ry, new(0, 1, 0)), Padding(rz, new(0, 0, 1)));
            items.Add(new(product, mesh, placement, bounds, rx, ry, rz, padding));
        }
    }
}
