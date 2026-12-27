using System.Diagnostics;
using System.Numerics;

namespace SlopIfc.Tests;

internal static class RayChecks
{
    private static bool Near(double actual, double expected) => Math.Abs(actual - expected) < 1e-5;

    internal static void Run(string path, Action<bool, string> check)
    {
        void Throws<T>(Action action) where T : Exception
        {
            try { action(); }
            catch (T) { check(true, typeof(T).Name); return; }
            throw new Exception($"Expected {typeof(T).Name} from ray query.");
        }

        double[] origins = [1.5, -2, 1, 0, -2, 1, 0, 2, 1];
        double[] directions = [0, 1, 0, 0, 7, 0, 0, 1, 0];
        using var model = IfcModel.Open(path);
        var hits = model.FirstHits(origins, directions, new() { Products = [20, 20, 99] });
        check(hits.Count == 3 && hits.Products.SequenceEqual([0ul, 20ul, 0ul]) &&
            double.IsPositiveInfinity(hits.Distances[0]) && hits.Points.Take(3).All(double.IsNaN) &&
            Near(hits.Distances[1], 1.9) && Near(hits.Points[4], -0.1), "cut wall, metres and explicit misses");
        check(model.FirstHits(origins, directions, new() { Products = [] }).Products.All(p => p == 0),
            "empty selection");
        using var prepared = model.PrepareGeometry(new() { IncludeBounds = false, SubtractOpenings = false });
        var snapshot = prepared.CopySnapshot();
        using var batches = model.PrepareGeometryBatches();
        var index = IfcRayIndex.Create(batches);
        batches.Dispose();
        model.Dispose();
        check(index.FirstHits(origins, directions).Products.SequenceEqual(hits.Products), "managed batches survive disposal");
        Parallel.For(0, 12, _ =>
        {
            var uncut = prepared.FirstHits(origins, directions);
            if (!uncut.Products.SequenceEqual([20ul, 20ul, 0ul])) throw new Exception("concurrent uncut queries");
        });
        check(prepared.FirstHits(origins, directions, new() { Products = [50] }).Products.All(p => p == 0),
            "filter applies to cached geometry");
        prepared.Dispose();
        Throws<ObjectDisposedException>(() => prepared.FirstHits(origins, directions));
        Throws<ObjectDisposedException>(() => model.FirstHits(origins, directions));
        check(snapshot.CreateRayIndex().FirstHits(origins, directions).Products[0] == 20, "owned snapshot");
        check(index.FirstHits([], []).Count == 0 && IfcRayIndex.Create([]).FirstHits([0, 0, 0], [1, 0, 0]).Products[0] == 0,
            "empty rays and empty scene");
        Throws<ArgumentException>(() => index.FirstHits([1, 2], [1, 0, 0]));
        Throws<ArgumentException>(() => index.FirstHits(origins, [1, 0, 0, 0, 1, 0]));
        Throws<ArgumentException>(() => index.FirstHits(origins, [0, 0, 0]));
        Throws<ArgumentException>(() => index.FirstHits(origins, [0, double.NaN, 1]));
        Throws<ArgumentException>(() => index.FirstHits([double.PositiveInfinity, 0, 1], [1, 0, 0]));
        Throws<ArgumentException>(() => IfcRayIndex.Create([snapshot, snapshot with { OwnerGeneration = 123 }]));
        Throws<ArgumentException>(() => IfcRayIndex.Create([snapshot, snapshot with { RenderedRevision = 123 }]));
        Throws<ArgumentException>(() => (snapshot with { InstanceMatrices = new float[16] }).CreateRayIndex());
        Throws<ArgumentException>(() => (snapshot with { GeometryIndexCounts = [5] }).CreateRayIndex());

        CompareSharedMeshes(snapshot, check);
        Boundaries(snapshot, check);
        Roof(check);
    }

    private static void Boundaries(GeometrySnapshot template, Action<bool, string> check)
    {
        float[] identity = [1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1];
        GeometrySnapshot Triangle(ulong id, float[] vertices) => template with
        {
            VertexStride = 3, VertexChunks = [vertices], IndexChunks = [[0, 1, 2]],
            GeometryVertexChunkIndices = [0], GeometryIndexChunkIndices = [0],
            GeometryVertexOffsets = [0], GeometryIndexOffsets = [0], GeometryVertexCounts = [3], GeometryIndexCounts = [3],
            InstanceGeometryIndices = [0], InstanceEntityIndices = [0], InstanceMatrices = identity,
            EntityExpressIds = [id], ModelOrigin = [0, 0, 0], WorldFromModel = Array.ConvertAll(identity, x => (double)x),
        };
        var rotated = Triangle(7, [0, 0, 0, 1, 0, 0, 0, 1, 0]) with
        {
            InstanceMatrices = [3, 1, 0, 0, -1, 3, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1],
        };
        var vertex = rotated.CreateRayIndex().FirstHits([3, 1, 2, 3, Math.BitIncrement(1d), 2], [0, 0, -1]);
        check(vertex.Products.SequenceEqual([7ul, 0ul]) && vertex.Distances[0] == 2,
            "scaled rotation includes the vertex but excludes a point one ULP outside");
        var scaled = (rotated with
        {
            InstanceMatrices = [1, 8, 0, 0, -8, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1],
        }).CreateRayIndex().FirstHits([1, 8, 2, 1, 8, 2], [0, 0, -1, 0, 0, -1.1]);
        check(scaled.Products.SequenceEqual([7ul, 7ul]) && scaled.Distances.All(t => t == 2),
            "direction scaling preserves the transformed vertex");

        var slope = Triangle(7, [0, 0, 0, 4, 0, 4, 0, 4, 8]).CreateRayIndex(); // z = x + 2y
        var along = slope.FirstHits([-1, -1, -3, 1, 1, 3], [2, 2, 6, 2, 2, Math.BitIncrement(6d)]);
        check(along.Products.SequenceEqual([0ul, 7ul]) && along.Distances[1] == 0,
            "coplanar miss and nearly parallel crossing");
        var start = Triangle(7, [0, 0, 0, 4, 0, 4, 0, 4, 4]).CreateRayIndex()
            .FirstHits([1, 1, 2, 1, 1, Math.BitDecrement(2d)], [3, 1, -1]);
        check(start.Products.SequenceEqual([7ul, 0ul]) && start.Distances[0] == 0,
            "start on slope and one ULP behind");
        // 2.1 - 1.1 is exactly 1 in binary64, but 9 * 2.1 - 9 * 1.1 can round away from 9.
        var plane = Triangle(7, [0, 0, 0, 3, 0, 3, 0, 3, 3]).CreateRayIndex();
        var decimalInputs = plane.FirstHits([1.1, 1, 2.1, 1.1, 1, 2.1, .5, .5, 1],
            [0, 0, 1, 0, 0, -1, 1.1, 1, 2.1]);
        check(decimalInputs.Products.SequenceEqual([7ul, 7ul, 0ul]) &&
            decimalInputs.Distances[0] == 0 && decimalInputs.Distances[1] == 0,
            "exact surface starts on both sides and coplanar ray with fractional inputs");

        var high = Triangle(42, [0, 0, 0, 4, 0, 0, 0, 4, 0]);
        var extreme = high.CreateRayIndex().FirstHits(
            [1, 1, 0, 1, 1, 0, 0, 1, 1, 0, 1, 1],
            [4, 0, double.Epsilon, 1e100, 0, 1e-300, -1e-300, 0, -1e100, 1e-300, 0, -1e100]);
        check(extreme.Products.SequenceEqual([42ul, 42ul, 0ul, 42ul]) && extreme.Distances[0] == 0 &&
            extreme.Distances[1] == 0 && extreme.Distances[3] == 1,
            "underflow during ray scaling preserves crossings and the side of an edge");

        // The local triangle has Z = 0, so changing the third column cannot move it.
        foreach (double z in new[] { 1.3, .3001 })
        {
            var skew = Triangle(7, [0, 0, 0, 1, 0, 0, 0, 1, 0]) with
            {
                WorldFromModel = [1, 0, 0, 0, .2, 1, .3, 0, .2, 1, z, 0, 0, 0, 0, 1],
            };
            var edge = skew.CreateRayIndex().FirstHits(
                [.1, .5, .15, .2, 1, 1, Math.BitIncrement(.1), .5, 1, Math.BitDecrement(.1), .5, 1], [0, 0, -1]);
            check(edge.Products.SequenceEqual([7ul, 7ul, 7ul, 0ul]) && edge.Distances[0] == 0,
                "inverse roundoff cannot cull the surface, vertex or just-inside hit");
        }

        // Aim through the interior of z = x + y at parameter 8. Both determinants
        // have certain signs, but their floating-point quotient loses precision.
        var dzGrazing = Math.ScaleB(1d, -41);
        double[] grazingDirection = [1.1, 1, 2.1 + dzGrazing];
        var grazing = Triangle(7, [0, 0, 0, 48, 0, 48, 0, 48, 48]).CreateRayIndex()
            .FirstHits([8.8, 8, 16.8 - 8 * dzGrazing], grazingDirection);
        check(grazing.Products[0] == 7 && grazing.Distances[0] == 8 * Math.Sqrt(grazingDirection.Sum(x => x * x)) &&
            grazing.Points.SequenceEqual([17.6, 16, 33.6]), "refine grazing distance and world point");

        var low = high with { EntityExpressIds = [7] };
        var dz = Math.ScaleB(1d, -49);
        var translated = (double[])high.WorldFromModel.Clone();
        translated[14] = dz;
        var closer = high with { WorldFromModel = translated, ModelOrigin = [0, 0, dz] };
        foreach (var order in new uint[][] { [0, 1, 2], [2, 0, 1], [1, 2, 0], [0, 2, 1], [1, 0, 2], [2, 1, 0] })
        {
            var permuted = low with { IndexChunks = [order] };
            foreach (var index in new[] { IfcRayIndex.Create([high, permuted]), IfcRayIndex.Create([permuted, high]) })
            {
                var tied = index.FirstHits([.2, .7, 7, -1, -2, 1, 0, -2, -1], [0, 0, -1, 2, 3, -1, 1, 3, 1]);
                check(tied.Products.All(id => id == 7), "coincident triangles prefer smaller ID in either order");
            }
            var distinct = IfcRayIndex.Create([permuted, closer]).FirstHits([.25, .5, 1], [0, 0, -1]);
            check(distinct.Products[0] == 42 && distinct.Distances[0] == 1 - dz, "nearby planes stay distinct");
        }

        var north = Triangle(42, [0, 0, 0, 4, 0, 0, 0, 1, -1]);
        var south = Triangle(7, [0, 0, 0, 4, 0, 0, 0, -3, -1]);
        foreach (var pair in new[] { new[] { north, south }, new[] { south, north } })
        {
            var ridge = IfcRayIndex.Create(pair).FirstHits([.2, 0, 3, 1, 0, .1, 1, 0, 1.1], [0, 0, -1]);
            check(ridge.Products.All(id => id == 7) && ridge.Distances.SequenceEqual([3d, .1, 1.1]),
                "two slopes meet at the ridge");
        }

        // Both distances round to one metre. Only the higher-ID product is closer.
        translated = (double[])high.WorldFromModel.Clone();
        translated[14] = Math.ScaleB(1d, -60);
        closer = high with { WorldFromModel = translated, ModelOrigin = [0, 0, translated[14]] };
        foreach (var pair in new[] { new[] { low, closer }, new[] { closer, low } })
        {
            var distinct = IfcRayIndex.Create(pair).FirstHits([.25, .5, 1], [0, 0, -1]);
            check(distinct.Products[0] == 42 && distinct.Distances[0] == 1,
                "compare distances before rounding to double");
        }
    }

    private static void Roof(Action<bool, string> check)
    {
        using var edit = IfcEditModel.Create(IfcEditSchema.Ifc4, new IfcBootstrapOptions("Roof")
        {
            LengthPrefix = "milli", Spatial = new("Site", "Building", "Ground"),
        }, out var ids);
        var storey = edit.CreateStorey(ids.Building, "Attic", 5600).Id();
        var pitch = 40 * Math.PI / 180;
        var gable = edit.CreateGableRoof(storey, (-350, 3500), (8750, 3500), 7800, 500, 220, pitch, "Gable");
        var slopes = new IfcRayOptions { Products = [gable.Id("slab1_id"), gable.Id("slab2_id")] };
        var flat = edit.CreateSlab(storey, [(0, 0), (8000, 0), (8000, 4000), (0, 4000)], 200, "Flat", 500,
            voids: [[(1000, 1000), (1000, 2000), (2000, 2000), (2000, 1000)]], predefinedType: IfcSlabType.Roof).Id();
        using var drawn = edit.PrepareGeometry(new() { IncludeNormals = false });
        var bottom = drawn.FirstHits([5.95, 2.65, 0], [0, 0, 2], slopes);
        var top = drawn.FirstHits([5.95, 2.65, 30, 9, 2.65, 30], [0, 0, -1], slopes);
        var underside = 6.1 + 3.05 * Math.Tan(pitch);
        check(Near(bottom.Points[2], underside) && Near(top.Points[2], underside + .22 / Math.Cos(pitch)) &&
            top.Products[0] == bottom.Products[0] && top.Products[1] == 0, "sloped roof in mm on elevated storey");
        var select = new IfcRayOptions { Products = [flat] };
        double[] origins = [1.5, 1.5, 12, 3, 1.5, 12];
        var roof = drawn.FirstHits(origins, [0, 0, -1], select);
        check(roof.Products.SequenceEqual([0ul, flat]) && Near(roof.Points[5], 6.3), "roof through-hole and adjacent surface");
        using var batches = edit.PrepareGeometryBatches(new() { Workers = 1 }, new() { TargetBytes = 1 });
        var snapshots = batches.ToArray();
        var combined = IfcRayIndex.Create(snapshots);
        check(snapshots.Length > 1 && snapshots.Select(s => s.ModelOrigin[2]).Distinct().Count() > 1 &&
            Near(combined.FirstHits(origins, [0, 0, -1], select).Points[5], 6.3) &&
            Near(combined.FirstHits([5.95, 2.65, 30], [0, 0, -1], slopes).Points[2], top.Points[2]),
            "independently rebased batches restore world heights");
        edit.UpdateStorey(storey, elevation: 6600);
        check(Near(edit.FirstHits(origins, [0, 0, -1], select).Points[5], 7.3) &&
            Near(drawn.FirstHits(origins, [0, 0, -1], select).Points[5], 6.3), "preparation stays at rendered revision");
    }

    // One open, triangulated surface with a nonzero vertex and index offset in different chunks.
    // The local grid spans [0,1]^2. Alternate rotated instances reflect and shear the mesh.
    private static GeometrySnapshot Grid(GeometrySnapshot template, int side, int resolution)
    {
        var vertices = new List<float> { 0, 0, 0 };
        var indices = new List<uint> { 0, 0, 0 };
        for (int y = 0; y <= resolution; y++)
        for (int x = 0; x <= resolution; x++)
        {
            vertices.AddRange([(float)x / resolution, (float)y / resolution, (float)((x + y) % 3) / 8]);
            if (x == resolution || y == resolution) continue;
            uint a = (uint)(1 + y * (resolution + 1) + x), b = a + (uint)resolution + 1;
            indices.AddRange([a, a + 1, b, b, a + 1, b + 1]);
        }
        int count = side * side;
        var matrices = new List<float>(16 * count);
        for (int i = 0; i < count; i++)
            matrices.AddRange([0, 2, 0, 0, i % 2 == 0 ? 2 : -2, .25f, 0, 0, 0, 0, 1 + i % 4, 0,
                4 * (i % side) + (i % 2 == 0 ? 0 : 2), 4 * (i / side), i % 3, 1]);
        return template with
        {
            VertexStride = 3, VertexChunks = [[], vertices.ToArray()], IndexChunks = [indices.ToArray()],
            GeometryVertexChunkIndices = [1], GeometryIndexChunkIndices = [0], GeometryVertexOffsets = [1],
            GeometryIndexOffsets = [3], GeometryVertexCounts = [(uint)(vertices.Count / 3 - 1)],
            GeometryIndexCounts = [(uint)(indices.Count - 3)], InstanceGeometryIndices = new uint[count],
            InstanceEntityIndices = Enumerable.Range(0, count).Select(i => (uint)i).ToArray(),
            EntityExpressIds = Enumerable.Range(100, count).Select(i => (ulong)i).ToArray(),
            InstanceMatrices = matrices.ToArray(), ModelOrigin = [1e7, 2e7, 0],
            WorldFromModel = [1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 1e7, 2e7, 0, 1],
        };
    }

    private static void CompareSharedMeshes(GeometrySnapshot template, Action<bool, string> check)
    {
        var grid = Grid(template, 4, 4);
        var upper = grid with
        {
            ModelOrigin = [1e7, 2e7, 5], WorldFromModel = [1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 1e7, 2e7, 5, 1],
            EntityExpressIds = grid.EntityExpressIds.Select(id => id + 50).ToArray(),
        };
        var index = IfcRayIndex.Create([grid, upper]);
        var tie = grid with { EntityExpressIds = grid.EntityExpressIds.Select(id => id - 80).ToArray() };
        var edge = IfcRayIndex.Create([grid, tie]).FirstHits([1e7, 2e7, 0], [0, 0, -double.Epsilon]);
        check(edge.Products[0] == 20 && edge.Distances[0] == 0, "shared vertex at origin, exact tie and tiny direction");
        var filtered = index.FirstHits([1e7 + 1, 2e7 + 1, 10], [0, 0, -double.MaxValue], new() { Products = [100] });
        check(filtered.Products[0] == 100 && filtered.Distances[0] > 9, "skip nearer excluded batch");

        // Independent world-triangle reference in a common frame relative to (1e7, 2e7, 0).
        var triangles = new List<(ulong Product, Vector3 A, Vector3 B, Vector3 C)>();
        foreach (var s in new[] { grid, upper })
        for (int i = 0; i < s.InstanceGeometryIndices.Length; i++)
        {
            var m = s.InstanceMatrices.AsSpan(i * 16, 16).ToArray();
            var matrix = new Matrix4x4(m[0], m[1], m[2], m[3], m[4], m[5], m[6], m[7],
                m[8], m[9], m[10], m[11], m[12], m[13], m[14] + (float)s.ModelOrigin[2], m[15]);
            Vector3 Point(int k) => Vector3.Transform(new Vector3(s.VertexChunks[1].AsSpan((int)s.IndexChunks[0][k] * 3, 3)), matrix);
            for (int k = 3; k < s.IndexChunks[0].Length; k += 3)
                triangles.Add((s.EntityExpressIds[i], Point(k), Point(k + 1), Point(k + 2)));
        }
        var random = new Random(227);
        const int count = 800;
        var origins = new double[count * 3];
        var directions = new double[count * 3];
        for (int i = 0; i < count; i++)
        {
            origins[i * 3] = 1e7 + random.NextDouble() * 16;
            origins[i * 3 + 1] = 2e7 + random.NextDouble() * 16;
            origins[i * 3 + 2] = i % 2 == 0 ? 12 : -3;
            directions[i * 3] = random.NextDouble() - .5;
            directions[i * 3 + 1] = random.NextDouble() - .5;
            directions[i * 3 + 2] = i % 2 == 0 ? -3 : 3;
        }
        var hits = index.FirstHits(origins, directions);
        int found = 0;
        for (int i = 0; i < count; i++)
        {
            int k = 3 * i;
            var o = new Vector3((float)(origins[k] - 1e7), (float)(origins[k + 1] - 2e7), (float)origins[k + 2]);
            var d = Vector3.Normalize(new((float)directions[k], (float)directions[k + 1], (float)directions[k + 2]));
            ulong product = 0;
            float distance = float.PositiveInfinity;
            foreach (var (id, a, b, c) in triangles)
            {
                var p = Vector3.Cross(d, c - a);
                var det = Vector3.Dot(b - a, p);
                if (det == 0) continue;
                var u = Vector3.Dot(o - a, p) / det;
                var q = Vector3.Cross(o - a, b - a);
                var v = Vector3.Dot(d, q) / det;
                var t = Vector3.Dot(c - a, q) / det;
                if (u >= 0 && v >= 0 && u + v <= 1 && t >= 0 && t < distance) (product, distance) = (id, t);
            }
            if (product != 0) found++;
            check(product == hits.Products[i] && (product == 0 || (Near(hits.Distances[i], distance) &&
                Near(hits.Points[k], 1e7 + o.X + d.X * distance) && Near(hits.Points[k + 1], 2e7 + o.Y + d.Y * distance) &&
                Near(hits.Points[k + 2], o.Z + d.Z * distance))), $"brute force oblique ray {i}");
        }
        check(found > 100 && found < count, "mixed hits and misses");
    }

    internal static void Benchmark(string path)
    {
        using var model = IfcModel.Open(path);
        using var prepared = model.PrepareGeometry();
        const int side = 100, resolution = 16, rays = 168000;
        var grid = Grid(prepared.CopySnapshot(), side, resolution);
        var origins = new double[3 * rays];
        var random = new Random(227);
        for (int i = 0; i < origins.Length; i += 3)
        {
            origins[i] = 1e7 + random.NextDouble() * side * 4;
            origins[i + 1] = 2e7 + random.NextDouble() * side * 4;
            origins[i + 2] = 10;
        }
        var timer = new Stopwatch();
        var before = GC.GetAllocatedBytesForCurrentThread();
        timer.Start();
        var index = grid.CreateRayIndex();
        timer.Stop();
        var build = GC.GetAllocatedBytesForCurrentThread() - before;
        Console.WriteLine($"{side * side} instances of {2 * resolution * resolution} triangles. Build {timer.Elapsed.TotalMilliseconds:F1} ms, {build} B allocated.");
        index.FirstHits(origins, [0, 0, -1]);
        before = GC.GetAllocatedBytesForCurrentThread();
        timer.Restart();
        var hits = index.FirstHits(origins, [0, 0, -1]);
        timer.Stop();
        var allocated = GC.GetAllocatedBytesForCurrentThread() - before;
        Console.WriteLine($"{rays} rays, {hits.Products.Count(p => p != 0)} hits. Warm {timer.Elapsed.TotalMilliseconds:F1} ms, {allocated} B allocated.");
    }
}
