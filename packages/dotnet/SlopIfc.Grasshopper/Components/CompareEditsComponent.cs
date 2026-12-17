using System.Globalization;
using Grasshopper.Kernel;
using SlopIfc.Grasshopper.Services;
using SlopIfc.Grasshopper.Types;

namespace SlopIfc.Grasshopper.Components;

/// <summary>A set comparison of two edit lists on edit keys (section 4, Compare Edits): the operation, the
/// target's GlobalId (its local part only when it has none) and the attribute, or the Pset and property. Value
/// and options decide Different or Same. Targets are not resolved.</summary>
public sealed class CompareEditsComponent : IfcComponent
{
    public CompareEditsComponent() : base("Compare Edits", "IFC Compare Edits",
        "Compare two edit lists by key: the operation, the target and the attribute or property. Value and options decide Different or Same. Targets are not resolved.", EditGroup, GH_Exposure.tertiary) { }
    public override Guid ComponentGuid => new("3c7a5e19-8b2d-4f04-a6e1-9d0c84b2f573");

    protected override void RegisterInputParams(GH_InputParamManager p)
    {
        p.AddParameter(new EditParameter(), "A", "A", "The first edit list, flattened.", GH_ParamAccess.tree);
        p.AddParameter(new EditParameter(), "B", "B", "The second edit list, flattened.", GH_ParamAccess.tree);
        p[0].Optional = true;
        p[1].Optional = true;
    }

    protected override void RegisterOutputParams(GH_OutputParamManager p)
    {
        p.AddParameter(new EditParameter(), "Only A", "Only A", "Edits of A whose key is not in B.", GH_ParamAccess.list);
        p.AddParameter(new EditParameter(), "Only B", "Only B", "Edits of B whose key is not in A.", GH_ParamAccess.list);
        p.AddParameter(new EditParameter(), "Different", "Different", "Edits of B whose key is in A with a different value or options, and every edit, from either side, of a key that repeats on either side.", GH_ParamAccess.list);
        p.AddParameter(new EditParameter(), "Same", "Same", "Edits of A whose key and value match an edit of B.", GH_ParamAccess.list);
    }

    protected override void Solve(IGH_DataAccess data)
    {
        var a = Items<EditGoo>(data, 0).Where(e => e is { IsValid: true }).ToArray();
        var b = Items<EditGoo>(data, 1).Where(e => e is { IsValid: true }).ToArray();
        var result = Compare(a, b);
        data.SetDataList(0, result.OnlyA.Select(e => e.Duplicate()));
        data.SetDataList(1, result.OnlyB.Select(e => e.Duplicate()));
        data.SetDataList(2, result.Different.Select(e => e.Duplicate()));
        data.SetDataList(3, result.Same.Select(e => e.Duplicate()));
        if (result.Repeated > 0)
            AddRuntimeMessage(GH_RuntimeMessageLevel.Warning, $"{result.Repeated:N0} keys repeat on one side. Every edit of a repeated key is listed under Different.");
        Message = $"{result.Different.Count:N0} different · {result.Same.Count:N0} same";
    }

    internal sealed record Comparison(List<EditGoo> OnlyA, List<EditGoo> OnlyB, List<EditGoo> Different, List<EditGoo> Same, int Repeated);

    internal static Comparison Compare(IReadOnlyList<EditGoo> a, IReadOnlyList<EditGoo> b)
    {
        var left = a.GroupBy(e => Key(e.Value.Edit), StringComparer.Ordinal).ToDictionary(g => g.Key, g => g.ToList(), StringComparer.Ordinal);
        var right = b.GroupBy(e => Key(e.Value.Edit), StringComparer.Ordinal).ToDictionary(g => g.Key, g => g.ToList(), StringComparer.Ordinal);
        // A key repeated on either side has no single counterpart: all its edits, from both sides, are Different.
        var repeated = left.Concat(right).Where(g => g.Value.Count > 1).Select(g => g.Key).ToHashSet(StringComparer.Ordinal);
        var result = new Comparison([], [], [], [], repeated.Count);
        foreach (var edit in a)
        {
            var key = Key(edit.Value.Edit);
            if (repeated.Contains(key)) result.Different.Add(edit);
            else if (!right.ContainsKey(key)) result.OnlyA.Add(edit);
        }
        foreach (var edit in b)
        {
            var key = Key(edit.Value.Edit);
            if (repeated.Contains(key)) result.Different.Add(edit);
            else if (!left.TryGetValue(key, out var match)) result.OnlyB.Add(edit);
            else if (Content(match[0].Value.Edit, match[0].Value.Edit.Target).SequenceEqual(Content(edit.Value.Edit, match[0].Value.Edit.Target)))
                result.Same.Add(match[0]);
            else result.Different.Add(edit);
        }
        return result;
    }

    /// <summary>The edit key: operation, target and attribute or Pset and property, case-sensitive.</summary>
    internal static string Key(IfcEdit edit)
    {
        var target = edit.Target.GlobalId is { } guid ? "guid:" + guid
            : edit.Target.Local is { } local ? "local:" + Convert.ToHexString(local.SourceDigest.AsSpan()) + ":" + local.ExpressId.ToString(CultureInfo.InvariantCulture)
            : "";
        var slot = edit.Operation switch
        {
            IfcEditOperation.SetAttribute => edit.Attribute,
            IfcEditOperation.SetProperty => edit.PropertySet + "\u001f" + edit.Property,
            IfcEditOperation.RemovePropertySet => edit.PropertySet,
            _ => "",
        };
        return edit.Operation + "\u001e" + target + "\u001e" + slot;
    }

    // Value and options, with one shared target so a GlobalId edit's local part never decides Different.
    private static byte[] Content(IfcEdit edit, IfcEditTarget target) => new IfcEditList([edit with { Target = target }]).ToJsonBytes();
}
