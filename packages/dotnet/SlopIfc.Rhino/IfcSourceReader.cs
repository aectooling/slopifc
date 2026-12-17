using Rhino.Geometry;

namespace SlopIfc.Rhino;

// Attribute names, rather than positional offsets, keep IFC2X3/4/4X3 variants local.
internal sealed class IfcSourceReader(IIfcReader model, Action check, BrepConversionProfile? profile = null)
{
    private readonly Dictionary<(string, string), ulong?> attributes = [];
    private double? angleScale;
    internal IIfcReader Model => model;
    internal void Check() => check();
    internal static string Type(IfcEntityRef e) => e.TypeName.ToUpperInvariant();
    internal static NotSupportedException Unsupported(string reason) => new(reason);
    internal IfcEntityRef Entity(ulong id) { using var timing = profile?.Measure("source"); Check(); return model.Find(id) ?? throw Unsupported("missing entity #" + id); }
    internal IfcValue? Value(IfcEntityRef e, string name, params ulong[] children)
    {
        using var timing = profile?.Measure("source");
        Check();
        var key = (Type(e), name);
        if (!attributes.TryGetValue(key, out var index))
        {
            for (ulong i = 0; i < e.AttributeCount; i++)
                if (e.GetAttributeName(i).Equals(name, StringComparison.OrdinalIgnoreCase)) { index = i; break; }
            attributes.Add(key, index);
        }
        if (!index.HasValue) return null;
        var v = e.GetAttribute(new[] { index.Value }.Concat(children).ToArray());
        return v.Kind is IfcValueKind.Omitted or IfcValueKind.Derived ? null : v;
    }
    internal IfcEntityRef? Ref(IfcEntityRef e, string name) => Value(e, name) is { Kind: IfcValueKind.Reference } v ? Entity(v.ReferenceId) : null;
    internal IfcEntityRef Required(IfcEntityRef e, string name) => Ref(e, name) ?? throw Unsupported("missing " + name);
    internal double Number(IfcEntityRef e, string name, double? fallback = null) => Value(e, name) is { } v ? Numeric(v) : fallback ?? throw Unsupported("missing " + name);
    internal static double Numeric(IfcValue v)
    {
        var n = v.Kind switch { IfcValueKind.Real => v.Real, IfcValueKind.Integer => v.Integer, _ => throw Unsupported("non-numeric value") };
        return double.IsFinite(n) ? n : throw Unsupported("non-finite value");
    }
    internal bool Bool(IfcEntityRef e, string name, bool fallback = true) => Value(e, name) is { } v ? v.Text.Trim('.').Equals("T", StringComparison.OrdinalIgnoreCase) : fallback;
    internal int Count(IfcEntityRef e, string name, params ulong[] path)
    {
        var count = Value(e, name, path)?.ChildCount ?? 0;
        if (count > 40_000) throw Unsupported("source list limit");
        return (int)count;
    }
    internal IEnumerable<IfcEntityRef> Refs(IfcEntityRef e, string name)
    {
        var count = Count(e, name);
        for (ulong i = 0; i < (ulong)count; i++)
        {
            var v = Value(e, name, i);
            if (v?.Kind != IfcValueKind.Reference) throw Unsupported("invalid " + name);
            yield return Entity(v.ReferenceId);
        }
    }
    internal double[] Numbers(IfcEntityRef e, string name, params ulong[] path)
    {
        var n = Count(e, name, path);
        return Enumerable.Range(0, n).Select(i => Numeric(Value(e, name, path.Concat([(ulong)i]).ToArray())!)).ToArray();
    }
    internal Point3d Point(IfcEntityRef e)
    {
        var v = Numbers(e, "Coordinates");
        if (v.Length is not (2 or 3)) throw Unsupported("invalid point dimension");
        return new(v[0], v[1], v.Length == 3 ? v[2] : 0);
    }
    internal Vector3d Direction(IfcEntityRef? e, Vector3d fallback)
    {
        if (e is not { } entity) return fallback;
        var v = Numbers(entity, "DirectionRatios");
        if (v.Length is not (2 or 3)) throw Unsupported("invalid direction dimension");
        var d = new Vector3d(v[0], v[1], v.Length == 3 ? v[2] : 0);
        if (!d.Unitize()) throw Unsupported("zero direction");
        return d;
    }
    internal Transform Axis(IfcEntityRef? e)
    {
        if (e is not { } entity) return Transform.Identity;
        var origin = Point(Required(entity, "Location"));
        var x = Direction(Ref(entity, "RefDirection"), Vector3d.XAxis);
        var z = Type(entity) == "IFCAXIS2PLACEMENT2D" ? Vector3d.ZAxis : Direction(Ref(entity, "Axis"), Vector3d.ZAxis);
        var y = Vector3d.CrossProduct(z, x);
        if (!y.Unitize()) throw Unsupported("degenerate placement axes");
        x = Vector3d.CrossProduct(y, z);
        return Basis(origin, x, y, z);
    }
    internal static Transform Basis(Point3d o, Vector3d x, Vector3d y, Vector3d z)
    {
        var t = Transform.Identity;
        for (var i = 0; i < 3; i++) { t[i, 0] = x[i]; t[i, 1] = y[i]; t[i, 2] = z[i]; t[i, 3] = o[i]; }
        return t;
    }
    internal Transform Placement(IfcEntityRef? e, int depth = 0)
    {
        Check();
        if (e is not { } entity) return Transform.Identity;
        if (depth > 48) throw Unsupported("placement depth/cycle limit");
        if (Type(entity) != "IFCLOCALPLACEMENT") throw Unsupported("unsupported placement: " + entity.TypeName);
        return Placement(Ref(entity, "PlacementRelTo"), depth + 1) * Axis(Ref(entity, "RelativePlacement"));
    }
    internal Transform Operator(IfcEntityRef e)
    {
        var is2d = Type(e).Contains("2D");
        if (Type(e) is not ("IFCCARTESIANTRANSFORMATIONOPERATOR2D" or "IFCCARTESIANTRANSFORMATIONOPERATOR2DNONUNIFORM" or
            "IFCCARTESIANTRANSFORMATIONOPERATOR3D" or "IFCCARTESIANTRANSFORMATIONOPERATOR3DNONUNIFORM")) throw Unsupported("unsupported mapping operator: " + e.TypeName);
        var axis1 = Ref(e, "Axis1"); var axis2 = Ref(e, "Axis2"); var axis3 = Ref(e, "Axis3");
        var x = Vector3d.XAxis; var y = Vector3d.YAxis; var z = Vector3d.ZAxis;
        // IfcBaseAxis projects supplied axes onto an orthogonal frame. Axis2
        // chooses handedness, not a shear; this mirrors mapping.zig's strict path.
        if (is2d)
        {
            if (axis1.HasValue)
            {
                x = Direction(axis1, x); y = new(-x.Y, x.X, 0);
                if (axis2.HasValue && Direction(axis2, y) * y < 0) y = -y;
            }
            else if (axis2.HasValue) { y = Direction(axis2, y); x = new(y.Y, -y.X, 0); }
        }
        else if (axis1.HasValue || axis2.HasValue || axis3.HasValue)
        {
            z = Direction(axis3, z);
            var suppliedX = Direction(axis1, x);
            y = Vector3d.CrossProduct(z, suppliedX);
            if (!axis1.HasValue && y.SquareLength == 0) y = Vector3d.CrossProduct(z, Vector3d.YAxis);
            if (!y.Unitize()) throw Unsupported("degenerate mapping axes");
            x = Vector3d.CrossProduct(y, z);
            var suppliedY = Direction(axis2, Vector3d.YAxis); var factor = suppliedY * y;
            var error = 8 * 2.220446049250313e-16 * (Math.Abs(suppliedY.X*y.X)+Math.Abs(suppliedY.Y*y.Y)+Math.Abs(suppliedY.Z*y.Z));
            if (Math.Abs(factor) <= error && axis2.HasValue) throw Unsupported("degenerate second mapping axis");
            if (factor < -error) y = -y;
        }
        var s = Number(e, "Scale", 1);
        var sy = Number(e, "Scale2", s);
        var sz = is2d ? 1 : Number(e, "Scale3", s);
        if (s <= 0 || sy <= 0 || sz <= 0) throw Unsupported("invalid mapping scale");
        return Basis(Point(Required(e, "LocalOrigin")), x * s, y * sy, z * sz);
    }
    internal double LengthScale()
    {
        var projects = model.QueryType("IfcProject", false);
        if (projects.Count == 0) return 1; // Native legacy default for minimal exchange fixtures.
        if (projects.Count != 1) throw Unsupported("ambiguous project length unit");
        var assignment = Ref(projects[0], "UnitsInContext");
        // The native legacy default for a project without an assignment is metres.
        if (assignment is null) return 1;
        var units = Refs(assignment.Value, "Units").Where(u => Value(u, "UnitType")?.Text.Trim('.').Equals("LENGTHUNIT", StringComparison.OrdinalIgnoreCase) == true).ToArray();
        if (units.Length != 1) throw Unsupported("ambiguous/missing project length unit");
        return Unit(units[0], 0);
    }
    internal double AngleScale()
    {
        Check();
        return angleScale ??= ResolveAngleScale();
    }
    private double ResolveAngleScale()
    {
        var projects = model.QueryType("IfcProject", false);
        if (projects.Count == 0) return 1;
        if (projects.Count != 1) throw Unsupported("ambiguous project angle unit");
        var assignment = Ref(projects[0], "UnitsInContext");
        if (assignment is null) return 1;
        var units = Refs(assignment.Value, "Units").Where(u => Value(u,"UnitType")?.Text.Trim('.').Equals("PLANEANGLEUNIT",StringComparison.OrdinalIgnoreCase)==true).ToArray();
        if (units.Length == 0) return 1;
        if (units.Length != 1) throw Unsupported("ambiguous project angle unit");
        var factor = AngleUnit(units[0],0);
        if (!double.IsFinite(factor) || factor <= 0) throw Unsupported("invalid project angle unit");
        return factor;
    }
    private double AngleUnit(IfcEntityRef unit, int depth)
    {
        Check();
        if (depth > 12) throw Unsupported("angle unit depth/cycle limit");
        if (Type(unit) == "IFCSIUNIT" && Value(unit,"Name")?.Text.Trim('.').ToUpperInvariant()=="RADIAN" && Value(unit,"Prefix") is null) return 1;
        if (Type(unit) == "IFCCONVERSIONBASEDUNIT")
        {
            var factor = Required(unit,"ConversionFactor");
            var value = Value(factor,"ValueComponent") ?? throw Unsupported("missing angle unit factor");
            if (value.Kind == IfcValueKind.TypedWrapper) value = Value(factor,"ValueComponent",0)!;
            return Numeric(value)*AngleUnit(Required(factor,"UnitComponent"),depth+1);
        }
        throw Unsupported("unsupported angle unit: " + unit.TypeName);
    }
    private double Unit(IfcEntityRef e, int depth)
    {
        if (depth > 12) throw Unsupported("unit depth/cycle limit");
        if (Type(e) == "IFCSIUNIT")
        {
            if (Value(e, "Name")?.Text.Trim('.').ToUpperInvariant() != "METRE") throw Unsupported("unsupported length unit");
            return Value(e, "Prefix")?.Text.Trim('.').ToUpperInvariant() switch
            {
                null => 1, "EXA" => 1e18, "PETA" => 1e15, "TERA" => 1e12, "GIGA" => 1e9, "MEGA" => 1e6,
                "KILO" => 1e3, "HECTO" => 1e2, "DECA" => 1e1, "DECI" => 1e-1, "CENTI" => 1e-2,
                "MILLI" => 1e-3, "MICRO" => 1e-6, "NANO" => 1e-9, "PICO" => 1e-12, "FEMTO" => 1e-15, "ATTO" => 1e-18,
                _ => throw Unsupported("unsupported unit prefix"),
            };
        }
        if (Type(e) == "IFCCONVERSIONBASEDUNIT")
        {
            var factor = Required(e, "ConversionFactor");
            var value = Value(factor, "ValueComponent") ?? throw Unsupported("missing unit factor");
            if (value.Kind == IfcValueKind.TypedWrapper) value = Value(factor, "ValueComponent", 0)!;
            return Numeric(value) * Unit(Required(factor, "UnitComponent"), depth + 1);
        }
        throw Unsupported("unsupported length unit: " + e.TypeName);
    }

    internal sealed record Occurrence(IfcEntityRef Item, Transform Mapping);
    internal List<Occurrence> Items(IfcEntityRef product)
    {
        var result = new List<Occurrence>();
        if (Ref(product, "Representation") is not { } shape) return result;
        foreach (var representation in Refs(shape, "Representations"))
            foreach (var item in Refs(representation, "Items")) Walk(item, Transform.Identity, 0);
        return result;
        void Walk(IfcEntityRef item, Transform mapping, int depth)
        {
            Check();
            if (depth > 32 || result.Count >= 4096) throw Unsupported("representation depth/size limit");
            if (Type(item) == "IFCMAPPEDITEM")
            {
                var source = Required(item, "MappingSource");
                var origin = Axis(Ref(source, "MappingOrigin"));
                if (!origin.TryGetInverse(out var inverse)) throw Unsupported("singular mapping origin");
                var transform = mapping * Operator(Required(item, "MappingTarget")) * inverse;
                foreach (var child in Refs(Required(source, "MappedRepresentation"), "Items")) Walk(child, transform, depth + 1);
            }
            else result.Add(new(item, mapping));
        }
    }
}
