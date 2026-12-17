using System.Globalization;
using Grasshopper.Kernel;
using Grasshopper.Kernel.Types;
using SlopIfc.Grasshopper.Services;
using SlopIfc.Grasshopper.Types;

namespace SlopIfc.Grasshopper.Components;

public sealed record AttributeResult(object[] Values, string[] Kinds, string[] ChildCounts);

public sealed class AttributesComponent : AsyncComponent<AttributeResult>
{
    public AttributesComponent() : base("Attributes", "IFC Attributes", "Read one attribute by name or zero-based index. Child indices inspect lists/wrappers without decoding whole graphs.", DataGroup, GH_Exposure.tertiary) { }
    public override Guid ComponentGuid => new("3a6c8298-4207-4303-ad75-155dd9c87967");
    protected override void RegisterInputParams(GH_InputParamManager p)
    {
        p.AddParameter(new ElementParameter(), "Elements", "Elements", "IFC Elements; incoming branches are flattened in order.", GH_ParamAccess.tree);
        p.AddTextParameter("Attribute", "Attribute", "One attribute name or zero-based index.", GH_ParamAccess.tree, "Name");
        p.AddIntegerParameter("Child path", "Path", "Optional zero-based child indices into a list or typed wrapper.", GH_ParamAccess.tree);
        p[2].Optional = true;
    }
    protected override void RegisterOutputParams(GH_OutputParamManager p)
    {
        p.AddGenericParameter("Values", "Values", "Typed leaf values or aggregate descriptors. Integers outside int32 use exact text; references are IFC Elements.", GH_ParamAccess.list);
        p.AddTextParameter("Kinds", "Kinds", "IFC value kinds distinguish omitted, derived and aggregate values.", GH_ParamAccess.list);
        p.AddTextParameter("Child counts", "Children", "Exact decimal child counts; inspect children through Child path.", GH_ParamAccess.list);
    }
    protected override void Solve(IGH_DataAccess data)
    {
        var entities = Items<ElementGoo>(data, 0);
        var selector = Single<GH_String>(data, 1).Value.Trim();
        var children = Items<GH_Integer>(data, 2).Select(index => index.Value >= 0 ? (ulong)index.Value : throw new ArgumentException("Child indices must be nonnegative.")).ToArray();
        var key = (EntityInputs.Key(entities), selector, string.Join(",", children));
        Compute(key, (token, report) =>
        {
            report($"Reading attributes 0/{entities.Count}");
            var values = new object[entities.Count];
            var kinds = new string[entities.Count];
            var counts = new string[entities.Count];
            var indices = new Dictionary<(ModelSession Session, uint Type), ulong>();
            var path = new ulong[children.Length + 1];
            children.CopyTo(path, 1);
            for (var start = 0; start < entities.Count;)
            {
                var session = entities[start].Value.Session;
                var end = start + 1;
                // Preserve input order and release the model between small runs.
                while (end < entities.Count && end - start < 128 && ReferenceEquals(entities[end].Value.Session, session)) end++;
                session.Read((model, cancellation) =>
                {
                    for (var i = start; i < end; i++)
                    {
                        cancellation.ThrowIfCancellationRequested();
                        var reference = entities[i].Value;
                        var entity = EntityInputs.Resolve(model, reference.ExpressId);
                        path[0] = AttributeIndex(entity, selector, session, indices);
                        var value = entity.GetAttribute(path);
                        values[i] = Leaf(value, session, model);
                        kinds[i] = value.Kind.ToString();
                        counts[i] = value.ChildCount.ToString(CultureInfo.InvariantCulture);
                        if ((i + 1) % 128 == 0 || i + 1 == entities.Count) report($"Reading attributes {i + 1}/{entities.Count}");
                    }
                    return true;
                }, token);
                start = end;
            }
            return new AttributeResult(values, kinds, counts);
        }, result =>
        {
            EntityInputs.Validate(entities);
            data.SetDataList(0, result.Values);
            data.SetDataList(1, result.Kinds);
            data.SetDataList(2, result.ChildCounts);
            Message = $"{entities.Count:N0} values";
        });
    }
    private static ulong AttributeIndex(IfcEntityRef entity, string selector, ModelSession session,
        Dictionary<(ModelSession Session, uint Type), ulong> indices)
    {
        var count = entity.AttributeCount;
        if (ulong.TryParse(selector, NumberStyles.None, CultureInfo.InvariantCulture, out var index))
        {
            if (index >= count) throw new ArgumentException($"Attribute index {index} is out of range for {session.TypeName(entity)}.");
            return index;
        }
        var type = entity.TypeId;
        var key = (session, type);
        // Validate the authored count even for cached schema positions, and do
        // not share the unknown schema ID between unrelated extension types.
        if (type != uint.MaxValue && indices.TryGetValue(key, out index) && index < count) return index;
        for (ulong i = 0; i < count; i++)
            if (entity.GetAttributeName(i).Equals(selector, StringComparison.OrdinalIgnoreCase))
            {
                if (type != uint.MaxValue) indices[key] = i;
                return i;
            }
        throw new ArgumentException($"Attribute '{selector}' does not exist on {session.TypeName(entity)}.");
    }
    private static object Leaf(IfcValue value, ModelSession session, ModelReader native) => value.Kind switch
    {
        IfcValueKind.Integer => TypedValues.Integer(value.Integer),
        IfcValueKind.Real => value.Real,
        IfcValueKind.String or IfcValueKind.Enumeration => value.Text,
        IfcValueKind.Reference => session.Capture(EntityInputs.Resolve(native, value.ReferenceId)),
        IfcValueKind.Omitted => "$",
        IfcValueKind.Derived => "*",
        // Preserve the owned descriptor, including binary bit length and aggregate
        // child count, while callers inspect individual children on demand.
        _ => new GH_ObjectWrapper(value),
    };
}
