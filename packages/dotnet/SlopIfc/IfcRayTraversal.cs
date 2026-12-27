namespace SlopIfc;

public sealed partial class IfcRayIndex
{
    private readonly record struct Vec(double X, double Y, double Z)
    {
        public static Vec Read(ReadOnlySpan<double> a, int i) => new(a[i], a[i + 1], a[i + 2]);
        public static Vec Vertex(ReadOnlySpan<float> a, int i) => new(a[i], a[i + 1], a[i + 2]);
        public bool Finite => double.IsFinite(X) && double.IsFinite(Y) && double.IsFinite(Z);
        public double this[int axis] => axis == 0 ? X : axis == 1 ? Y : Z;
        public static Vec operator +(Vec a, Vec b) => new(a.X + b.X, a.Y + b.Y, a.Z + b.Z);
        public static Vec operator -(Vec a, Vec b) => new(a.X - b.X, a.Y - b.Y, a.Z - b.Z);
        public static Vec operator *(Vec a, double k) => new(a.X * k, a.Y * k, a.Z * k);
        public static Vec operator /(Vec a, double k) => new(a.X / k, a.Y / k, a.Z / k);
        public double Dot(Vec b) => X * b.X + Y * b.Y + Z * b.Z;
        public Vec Cross(Vec b) => new(Y * b.Z - Z * b.Y, Z * b.X - X * b.Z, X * b.Y - Y * b.X);
        public Vec Min(Vec b) => new(Math.Min(X, b.X), Math.Min(Y, b.Y), Math.Min(Z, b.Z));
        public Vec Max(Vec b) => new(Math.Max(X, b.X), Math.Max(Y, b.Y), Math.Max(Z, b.Z));
        public Vec Abs => new(Math.Abs(X), Math.Abs(Y), Math.Abs(Z));
        public int Largest => X > Y ? (X > Z ? 0 : 2) : (Y > Z ? 1 : 2);
        public Vec Unit()
        {
            var scaled = this / Abs[Abs.Largest];
            return scaled / Math.Sqrt(scaled.Dot(scaled));
        }
    }

    private readonly record struct Box(Vec Min, Vec Max)
    {
        public Box Include(Vec p) => new(Min.Min(p), Max.Max(p));
        public Box Union(Box b) => new(Min.Min(b.Min), Max.Max(b.Max));

        public static Box Transform(Box local, Vec origin, Vec x, Vec y, Vec z)
        {
            var a = x * local.Min.X;
            var b = x * local.Max.X;
            var c = y * local.Min.Y;
            var d = y * local.Max.Y;
            var e = z * local.Min.Z;
            var f = z * local.Max.Z;
            return new(origin + (a.Min(b) + c.Min(d) + e.Min(f)), origin + (a.Max(b) + c.Max(d) + e.Max(f)));
        }

        // Return the entry distance so the nearer subtree can shorten the search first.
        public double Entry(Vec o, Vec d, double limit)
        {
            double near = 0;
            // A triangle's weighted depth can round just below its box entry. Keep ties in play.
            if (double.IsFinite(limit)) limit = Math.BitIncrement(limit);
            return Clip(o.X, d.X, Min.X, Max.X, ref near, ref limit) &&
                   Clip(o.Y, d.Y, Min.Y, Max.Y, ref near, ref limit) &&
                   Clip(o.Z, d.Z, Min.Z, Max.Z, ref near, ref limit) ? near : double.PositiveInfinity;
        }

        private static bool Clip(double o, double d, double lo, double hi, ref double near, ref double far)
        {
            if (d == 0) return o >= lo && o <= hi;
            var a = (lo - o) / d;
            var b = (hi - o) / d;
            near = Math.Max(near, Math.Min(a, b));
            far = Math.Min(far, Math.Max(a, b));
            return near <= far;
        }
    }

    private readonly record struct Node(Box Bounds, int Start, int Count);

    // Both levels use the same flat BVH. Reorder only integer references, never the source data.
    private sealed class Tree
    {
        public readonly int[] Order;
        public readonly Node[] Nodes;
        public Box Root => Nodes[0].Bounds;

        public Tree(Box[] bounds, int leafSize)
        {
            Order = new int[bounds.Length];
            for (int i = 0; i < Order.Length; i++) Order[i] = i;
            if (Order.Length == 0) { Nodes = []; return; }
            var nodes = new List<Node>(1 + 2 * (bounds.Length / leafSize)) { default };
            Build(0, 0, Order.Length);
            Nodes = nodes.ToArray();

            void Build(int node, int start, int end)
            {
                var box = bounds[Order[start]];
                for (int i = start + 1; i < end; i++) box = box.Union(bounds[Order[i]]);
                var count = end - start;
                if (count <= leafSize)
                {
                    nodes[node] = new(box, start, count);
                    return;
                }

                var axis = (box.Max - box.Min).Largest;
                var pivot = box.Min[axis] + box.Max[axis];
                var middle = start;
                for (int i = start; i < end; i++)
                {
                    ref readonly var item = ref bounds[Order[i]];
                    if (item.Min[axis] + item.Max[axis] >= pivot) continue;
                    (Order[middle], Order[i]) = (Order[i], Order[middle]);
                    middle++;
                }
                // Bound depth even for coincident centroids. Each child has at most 2/3 of the items.
                if (3L * Math.Min(middle - start, end - middle) < count) middle = start + count / 2;
                var left = nodes.Count;
                nodes[node] = new(box, left, 0);
                nodes.Add(default);
                nodes.Add(default);
                Build(left, start, middle);
                Build(left + 1, middle, end);
            }
        }
    }

    private ref struct Traversal
    {
        private readonly Tree tree;
        private readonly Vec origin, direction;
        private readonly Span<int> stack;
        private int depth, next, end;

        public Traversal(Tree tree, Vec origin, Vec direction, Span<int> stack, double limit)
        {
            this.tree = tree;
            this.origin = origin;
            this.direction = direction;
            this.stack = stack;
            if (tree.Nodes.Length != 0 && tree.Root.Entry(origin, direction, limit) < double.PositiveInfinity)
                stack[depth++] = 0;
        }

        public bool Next(double limit, out int item)
        {
            while (next == end)
            {
                if (depth == 0) { item = -1; return false; }
                ref readonly var node = ref tree.Nodes[stack[--depth]];
                if (node.Count > 0)
                {
                    next = node.Start;
                    end = next + node.Count;
                    break;
                }

                var left = node.Start;
                var right = left + 1;
                var a = tree.Nodes[left].Bounds.Entry(origin, direction, limit);
                var b = tree.Nodes[right].Bounds.Entry(origin, direction, limit);
                if (a > b) { (left, right) = (right, left); (a, b) = (b, a); }
                if (b < double.PositiveInfinity) stack[depth++] = right;
                if (a < double.PositiveInfinity) stack[depth++] = left;
            }
            item = tree.Order[next++];
            return true;
        }
    }

    private ulong Nearest(Vec origin, Vec direction, HashSet<ulong>? products, ref double distance)
    {
        ulong product = 0;
        // A 2/3 split reaches a leaf in fewer than 64 steps even for int.MaxValue items.
        Span<int> meshStack = stackalloc int[64];
        var outer = new Traversal(scene, origin, direction, stackalloc int[64], distance);
        while (outer.Next(distance, out int i))
        {
            ref readonly var instance = ref instances[i];
            if (products != null && !products.Contains(instance.Product)) continue;
            if (instance.Bounds.Entry(origin, direction, distance) == double.PositiveInfinity) continue;
            var mesh = instance.Mesh;
            var o = instance.ToLocal(origin - instance.Origin);
            // Keep the world ray parameter under nonuniform scale and reflection.
            var d = instance.ToLocal(direction);
            var inner = new Traversal(mesh.Tree, o, d, meshStack, distance);
            var vertices = mesh.Vertices.Span;
            var indices = mesh.Indices.Span;
            var test = new TriangleTest(d);
            while (inner.Next(distance, out int triangle))
            {
                var k = mesh.Offset + triangle * 3;
                var a = Vec.Vertex(vertices, (int)indices[k] * mesh.Stride) - o;
                var b = Vec.Vertex(vertices, (int)indices[k + 1] * mesh.Stride) - o;
                var c = Vec.Vertex(vertices, (int)indices[k + 2] * mesh.Stride) - o;
                var t = test.Distance(a, b, c);
                if (t >= 0 && (t < distance || (t == distance && instance.Product < product)))
                {
                    distance = t;
                    product = instance.Product;
                }
            }
        }
        return product;
    }

    // Shear the ray onto its dominant axis. Adjacent triangles evaluate the same projected
    // edge with opposite sign, so a ray through a shared edge can hit either winding.
    private readonly struct TriangleTest
    {
        private readonly int x, y, z;
        private readonly double sx, sy, sz;

        public TriangleTest(Vec d)
        {
            z = d.Abs.Largest;
            x = (z + 1) % 3;
            y = (x + 1) % 3;
            sx = d[x] / d[z];
            sy = d[y] / d[z];
            sz = 1 / d[z];
        }

        public double Distance(Vec a, Vec b, Vec c)
        {
            double ax = a[x] - sx * a[z], ay = a[y] - sy * a[z];
            double bx = b[x] - sx * b[z], by = b[y] - sy * b[z];
            double cx = c[x] - sx * c[z], cy = c[y] - sy * c[z];
            double u = bx * cy - by * cx, v = cx * ay - cy * ax, w = ax * by - ay * bx;
            if ((u < 0 || v < 0 || w < 0) && (u > 0 || v > 0 || w > 0)) return -1;
            var det = u + v + w;
            return det == 0 ? -1 : ((u * a[z] + v * b[z] + w * c[z]) / det) * sz;
        }
    }
}
