using System.Numerics;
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
        public double Magnitude => Math.Max(Math.Abs(X), Math.Max(Math.Abs(Y), Math.Abs(Z)));
        public int Largest => X > Y ? (X > Z ? 0 : 2) : (Y > Z ? 1 : 2);
    }

    private readonly struct RayDirection
    {
        public readonly Vec Scaled, Original, Uncertainty;
        public readonly double Length;
        public readonly int Downshift;

        public RayDirection(Vec direction)
        {
            Original = direction;
            int shift = -Math.ILogB(direction.Magnitude);
            Scaled = new(Math.ScaleB(direction.X, shift), Math.ScaleB(direction.Y, shift), Math.ScaleB(direction.Z, shift));
            Length = Math.Sqrt(Scaled.Dot(Scaled));

            // Power-of-two scaling is exact except when a component underflows.
            // In that case use the original direction for every triangle predicate.
            static bool Tiny(double x, double scaled) => x != 0 && !double.IsNormal(scaled);
            if (shift < 0 && (Tiny(direction.X, Scaled.X) || Tiny(direction.Y, Scaled.Y) || Tiny(direction.Z, Scaled.Z)))
            {
                Downshift = -shift;
                // Half a subnormal step times any finite ray parameter is below 2^-51.
                const double bound = 2 * Roundoff;
                Uncertainty = new(bound, bound, bound);
            }
        }

        public Vec Displacement(double t)
        {
            if (Downshift == 0) return Scaled * t;
            var originalT = Math.ScaleB(t, -Downshift);
            double Delta(double scaled, double raw) => double.IsNormal(scaled) ? scaled * t : raw * originalT;
            return new(Delta(Scaled.X, Original.X), Delta(Scaled.Y, Original.Y), Delta(Scaled.Z, Original.Z));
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

    private ulong Nearest(Vec origin, in RayDirection ray, HashSet<ulong>? products, out double distance)
    {
        var direction = ray.Scaled;
        var best = new Hit(0, double.PositiveInfinity, double.PositiveInfinity, double.PositiveInfinity, default);
        // A 2/3 split reaches a leaf in fewer than 64 steps even for int.MaxValue items.
        Span<int> meshStack = stackalloc int[64];
        var outer = new Traversal(scene, origin, direction, stackalloc int[64], best.Upper, ray.Uncertainty);
        while (outer.Next(best.Upper, out int i))
        {
            ref readonly var instance = ref instances[i];
            if (products != null && !products.Contains(instance.Product)) continue;
            if (instance.Bounds.Entry(origin, direction, best.Upper, ray.Uncertainty) == double.PositiveInfinity) continue;
            var mesh = instance.Mesh;
            var placement = instance.Placement;
            var inner = new Traversal(mesh.Tree, instance.ToLocal(origin - placement.Origin),
                instance.ToLocal(direction), meshStack, best.Upper, instance.Padding(origin, ray.Uncertainty));
            var vertices = mesh.Vertices.Span;
            var indices = mesh.Indices.Span;
            while (inner.Next(best.Upper, out int triangle))
            {
                var k = mesh.Offset + triangle * 3;
                var a = placement.Point(Vec.Vertex(vertices, (int)indices[k] * mesh.Stride));
                var b = placement.Point(Vec.Vertex(vertices, (int)indices[k + 1] * mesh.Stride));
                var c = placement.Point(Vec.Vertex(vertices, (int)indices[k + 2] * mesh.Stride));
                if (ray.Downshift == 0)
                    Consider(origin, direction, new(a, b, c), instance.Product, ref best);
                else
                    ResolveExact(origin, ray.Original, new(a, b, c), instance.Product, ref best, ray.Downshift);
            }
        }
        distance = best.T;
        // A grazing crossing can have certain signs and order but a poorly conditioned
        // quotient. Refine only the final parameter if its interval spans over 2^-36
        // of the estimate. This output precision check never decides a hit or a tie.
        if (best.Product != 0 && best.Upper - best.Lower > best.T * (1.0 / (1L << 36)))
        {
            var (n, d) = ExactIntersection(origin, direction, best.Face);
            distance = Quotient(n, d);
        }
        return best.Product;
    }

    private readonly record struct Triangle(Vec A, Vec B, Vec C);
    private readonly record struct Hit(ulong Product, double T, double Lower, double Upper, Triangle Face);

    private static void Consider(in Vec origin, in Vec direction, in Triangle face, ulong product, ref Hit best)
    {
        var ab = face.B - face.A;
        var ac = face.C - face.A;
        var offset = origin - face.A;
        var normal = ab.Cross(ac);
        var den = normal.Dot(direction);
        // Common axis-aligned parallel faces can be rejected without an exact determinant.
        if (den == 0 && ((direction.X == 0 && ab.X == 0 && ac.X == 0) ||
                         (direction.Y == 0 && ab.Y == 0 && ac.Y == 0) ||
                         (direction.Z == 0 && ab.Z == 0 && ac.Z == 0))) return;
        var num = -normal.Dot(offset);
        var cross = offset.Cross(direction);
        double u = cross.Dot(ab), v = -cross.Dot(ac);
        if (den < 0) (den, num, u, v) = (-den, -num, -u, -v);
        var w = den - u - v;

        // Filter only. A scalar triple product sums six signed products with at most
        // eight roundings each (including the initial coordinate differences).
        // Bound each by the product of max components. |direction|_inf < 2.
        const double error = 64 * Roundoff;
        double x = ab.Magnitude, y = ac.Magnitude, z = offset.Magnitude;
        double denError = 2 * error * x * y, numError = error * x * y * z;
        double edgeError = denError + 2 * error * (x + y) * z; // includes subtraction for w
        if (den > denError && double.IsNormal(denError) && double.IsNormal(numError) && double.IsFinite(edgeError))
        {
            if (u < -edgeError || v < -edgeError || w < -edgeError || num < -numError) return;
            if (u > edgeError && v > edgeError && w > edgeError && num > numError)
            {
                // Prune using an upper bound, never the possibly rounded-down best estimate.
                var lower = (num - numError) / (den + denError);
                if (lower > best.Upper) return;
                var upper = (num + numError) / (den - denError);
                if (upper < best.Lower)
                {
                    best = new(product, num / den, lower, upper, face);
                    return;
                }
            }
        }
        ResolveExact(origin, direction, face, product, ref best);
    }

    // Ambiguous signs and overlapping distance intervals require the original binary
    // inputs. Compare rational ray parameters before rounding either one to double.
    private static void ResolveExact(in Vec origin, in Vec direction, in Triangle face, ulong product, ref Hit best,
        int downshift = 0)
    {
        var (n, d) = ExactIntersection(origin, direction, face);
        if (d.IsZero) return;
        if (best.Product != 0)
        {
            var (oldN, oldD) = ExactIntersection(origin, direction, best.Face);
            int order = (n * oldD).CompareTo(oldN * d);
            if (order > 0 || (order == 0 && product >= best.Product))
            {
                // Round the winner the same way regardless of traversal order.
                var previous = Quotient(oldN << downshift, oldD);
                best = new(best.Product, previous, previous, previous, best.Face);
                return;
            }
        }
        var t = Quotient(n << downshift, d);
        if (double.IsFinite(t)) best = new(product, t, t, t, face);
    }

    private static (BigInteger Numerator, BigInteger Denominator) ExactIntersection(
        in Vec origin, in Vec direction, in Triangle face)
    {
        // The same power of two multiplies all coordinates. Its cube cancels in t.
        int scale = Math.Min(Math.Min(Exponent(origin), Exponent(direction)),
            Math.Min(Exponent(face.A), Math.Min(Exponent(face.B), Exponent(face.C))));
        var a = IntegerVec.From(face.A, scale);
        var ab = IntegerVec.From(face.B, scale) - a;
        var ac = IntegerVec.From(face.C, scale) - a;
        var offset = IntegerVec.From(origin, scale) - a;
        var ray = IntegerVec.From(direction, scale);
        var normal = ab.Cross(ac);
        var den = normal.Dot(ray);
        if (den.IsZero) return default;
        var num = -normal.Dot(offset);
        var cross = offset.Cross(ray);
        var u = cross.Dot(ab);
        var v = -cross.Dot(ac);
        if (den.Sign < 0) (den, num, u, v) = (-den, -num, -u, -v);
        return num.Sign < 0 || u.Sign < 0 || v.Sign < 0 || u + v > den ? default : (num, den);
    }

    private static int Exponent(Vec v)
    {
        static int Lowest(double x) => x == 0 ? int.MaxValue : Math.ILogB(x);
        return Math.Min(Lowest(v.X), Math.Min(Lowest(v.Y), Lowest(v.Z)));
    }

    private readonly record struct IntegerVec(BigInteger X, BigInteger Y, BigInteger Z)
    {
        public static IntegerVec From(Vec v, int scale)
        {
            BigInteger Units(double x)
            {
                if (x == 0) return default;
                int exponent = Math.ILogB(x);
                long significand = (long)Math.ScaleB(x, 52 - exponent);
                return new BigInteger(significand) << (exponent - scale);
            }
            return new(Units(v.X), Units(v.Y), Units(v.Z));
        }

        public static IntegerVec operator -(IntegerVec a, IntegerVec b) => new(a.X - b.X, a.Y - b.Y, a.Z - b.Z);
        public BigInteger Dot(IntegerVec b) => X * b.X + Y * b.Y + Z * b.Z;
        public IntegerVec Cross(IntegerVec b) => new(Y * b.Z - Z * b.Y, Z * b.X - X * b.Z, X * b.Y - Y * b.X);
    }

    // Round a nonnegative ratio once, to nearest with ties to even. The determinants
    // themselves can exceed double range even when their ratio is small.
    private static double Quotient(BigInteger n, BigInteger d)
    {
        if (n.IsZero) return 0;
        int exponent = (int)(n.GetBitLength() - d.GetBitLength());
        if ((n << -exponent) < d) exponent--;
        int shift = Math.Min(1074, 52 - exponent);
        if (shift >= 0) n <<= shift; else d <<= -shift;
        var q = BigInteger.DivRem(n, d, out var remainder);
        int half = (remainder << 1).CompareTo(d);
        if (half > 0 || (half == 0 && !q.IsEven)) q++;
        return Math.ScaleB((double)q, -shift);
    }
}
