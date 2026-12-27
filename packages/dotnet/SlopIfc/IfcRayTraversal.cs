using System.Runtime.CompilerServices;

namespace SlopIfc;

public sealed partial class IfcRayIndex
{
    private const double Roundoff = 2.220446049250313e-16;

    private readonly record struct Vec(double X, double Y, double Z)
    {
        public static Vec Read(ReadOnlySpan<double> a, int i) => new(a[i], a[i + 1], a[i + 2]);
        [MethodImpl(MethodImplOptions.AggressiveInlining)]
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
        // Power-of-two scaling preserves direction ratios, including exact parallelism.
        public Vec Rescale()
        {
            int shift = -Math.ILogB(Abs[Abs.Largest]);
            return new(Math.ScaleB(X, shift), Math.ScaleB(Y, shift), Math.ScaleB(Z, shift));
        }
    }

    private readonly record struct Box(Vec Min, Vec Max)
    {
        public Box Include(Vec p) => new(Min.Min(p), Max.Max(p));
        public Box Union(Box b) => new(Min.Min(b.Min), Max.Max(b.Max));

        public Box Transform(in Placement p)
        {
            var a = p.X * Min.X;
            var b = p.X * Max.X;
            var c = p.Y * Min.Y;
            var d = p.Y * Max.Y;
            var e = p.Z * Min.Z;
            var f = p.Z * Max.Z;
            return new(p.Origin + (a.Min(b) + c.Min(d) + e.Min(f)), p.Origin + (a.Max(b) + c.Max(d) + e.Max(f)));
        }

        // Return the entry distance so the nearer subtree can shorten the search first.
        [MethodImpl(MethodImplOptions.AggressiveInlining)]
        public double Entry(in Vec o, in Vec d, double limit, in Vec padding = default)
        {
            double near = 0;
            return Clip(o.X, d.X, Min.X - padding.X, Max.X + padding.X, ref near, ref limit) &&
                   Clip(o.Y, d.Y, Min.Y - padding.Y, Max.Y + padding.Y, ref near, ref limit) &&
                   Clip(o.Z, d.Z, Min.Z - padding.Z, Max.Z + padding.Z, ref near, ref limit) ? near : double.PositiveInfinity;
        }

        [MethodImpl(MethodImplOptions.AggressiveInlining)]
        private static bool Clip(double o, double d, double lo, double hi, ref double near, ref double far)
        {
            if (d == 0) return o >= lo && o <= hi;
            if (d < 0) (lo, hi) = (hi, lo);
            var a = (lo - o) / d;
            var b = (hi - o) / d;
            if (a > near) near = a;
            if (b < far) far = b;
            // Allow for rounding of the slab and triangle divisions during culling only.
            return near <= far * (1 + 8 * Roundoff);
        }
    }

    private readonly struct Node(Box bounds, int start, int count)
    {
        public readonly Box Bounds = bounds;
        public readonly int Start = start, Count = count;
    }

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
        private readonly Vec padding;
        private int depth, next, end;

        public Traversal(Tree tree, Vec origin, Vec direction, Span<int> stack, double limit, Vec padding = default)
        {
            this.tree = tree;
            this.origin = origin;
            this.direction = direction;
            this.stack = stack;
            this.padding = padding;
            if (tree.Nodes.Length != 0 && tree.Root.Entry(origin, direction, limit, padding) < double.PositiveInfinity)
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
                var a = tree.Nodes[left].Bounds.Entry(origin, direction, limit, padding);
                var b = tree.Nodes[right].Bounds.Entry(origin, direction, limit, padding);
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
            var placement = instance.Placement;
            var inner = new Traversal(mesh.Tree, instance.ToLocal(origin - placement.Origin),
                instance.ToLocal(direction), meshStack, distance, instance.Padding(origin));
            var vertices = mesh.Vertices.Span;
            var indices = mesh.Indices.Span;
            while (inner.Next(distance, out int triangle))
            {
                var k = mesh.Offset + triangle * 3;
                var a = placement.Point(Vec.Vertex(vertices, (int)indices[k] * mesh.Stride));
                var b = placement.Point(Vec.Vertex(vertices, (int)indices[k + 1] * mesh.Stride));
                var c = placement.Point(Vec.Vertex(vertices, (int)indices[k + 2] * mesh.Stride));
                var t = Intersection(origin, direction, a, b, c);
                if (t >= 0 && (t < distance || (t == distance && instance.Product < product)))
                {
                    distance = t;
                    product = instance.Product;
                }
            }
        }
        return product;
    }

    private static bool Before(Vec a, Vec b) =>
        a.X != b.X ? a.X < b.X : a.Y != b.Y ? a.Y < b.Y : a.Z < b.Z;

    // Intersect the plane directly. This avoids introducing a nonzero depth at the ray
    // origin or a spurious crossing when projecting a coplanar ray onto an axis.
    private static double Intersection(in Vec origin, in Vec direction, Vec a, Vec b, Vec c)
    {
        // A canonical vertex order keeps plane and edge tests identical under reindexing.
        if (Before(b, a)) (a, b) = (b, a);
        if (Before(c, a)) (a, c) = (c, a);
        if (Before(c, b)) (b, c) = (c, b);
        var ab = b - a;
        var ac = c - a;
        var normal = ab.Cross(ac);
        double denominator = normal.Dot(direction);
        if (denominator == 0) return -1;
        var offset = origin - a;
        var cross = offset.Cross(direction);
        double u = cross.Dot(ab), v = -cross.Dot(ac);
        if (denominator < 0 ? u > 0 || v > 0 : u < 0 || v < 0) return -1;
        double w = (origin - b).Cross(direction).Dot(c - b);
        if (denominator < 0 ? w > 0 : w < 0) return -1;
        return -normal.Dot(offset) / denominator;
    }
}
