using System.Globalization;
using System.Text;
using Grasshopper.Kernel;
using Grasshopper.Kernel.Data;
using Grasshopper.Kernel.Types;
using Rhino;
using SlopIfc.Grasshopper.Services;
using SlopIfc.Grasshopper.Types;

namespace SlopIfc.Grasshopper.Components;

/// <summary>Live elements for Rhino objects, aligned with the input slots (null where unmatched).</summary>
public sealed record FromRhinoOutcome(ElementGoo?[] Elements, string Summary);

/// <summary>Rhino objects baked by IFC Bake (or stamped with IFC.GlobalId / IFC.ExpressId UserText)
/// back to live elements of a model.</summary>
public sealed class FromRhinoComponent : AsyncComponent<FromRhinoOutcome>
{
    internal const string GlobalIdKey = "IFC.GlobalId", ExpressIdKey = "IFC.ExpressId";

    public FromRhinoComponent() : base("From Rhino", "IFC From Rhino",
        "Find the live elements of a model for Rhino objects baked by IFC Bake, or stamped with IFC.GlobalId or IFC.ExpressId UserText. Matches by GlobalId; objects without one match by Express ID. UserText is read when the component solves: recompute after editing it in Rhino.", SelectGroup, GH_Exposure.secondary) { }
    public override Guid ComponentGuid => new("8c1d5a7e-4b02-4f93-a6e8-d2f0b3c95e71");
    public override IEnumerable<string> Keywords => ["ifc", "slopifc", "rhino", "baked", "usertext", "globalid", "reference", "round trip"];

    protected override void RegisterInputParams(GH_InputParamManager p)
    {
        p.AddParameter(new ModelParameter(), "Model", "Model", "The model to find the elements in.", GH_ParamAccess.tree);
        p.AddGenericParameter("Objects", "Objects", "Rhino objects: object IDs (GUIDs or their text), or referenced Rhino geometry (right-click a Geometry parameter > Set one/multiple).", GH_ParamAccess.tree);
    }

    protected override void RegisterOutputParams(GH_OutputParamManager p)
    {
        p.AddParameter(new ElementParameter(), "Elements", "Elements", "The live element per object, aligned with Objects; null where none matched.", GH_ParamAccess.tree);
        p.AddBooleanParameter("Matched", "Matched", "Whether each object matched an element, aligned with Objects.", GH_ParamAccess.tree);
        p.AddTextParameter("Summary", "Summary", "Matched, unmatched and missing objects, and why.", GH_ParamAccess.item);
    }

    /// <summary>What the UI thread reads from the Rhino document for one input slot.</summary>
    internal readonly record struct Stamp(Guid Object, bool Found, string? GlobalId, string? ExpressId)
    {
        public override string ToString() => $"{Object:N}:{(Found ? 1 : 0)}:{GlobalId}:{ExpressId}";
    }

    private readonly record struct RequestKey(ModelSession Model, string Stamps);

    protected override void Solve(IGH_DataAccess data)
    {
        var model = Single<ModelGoo>(data, 0);
        if (!model.IsValid) throw new InvalidOperationException(model.IsValidWhyNot);
        var session = model.Value;
        if (!data.GetDataTree<IGH_Goo>(1, out var objects)) throw new ArgumentException("Connect Rhino objects.");
        // RhinoDoc is read here, on the UI thread; the worker only sees these strings.
        var document = RhinoDoc.ActiveDoc;
        var stamps = new List<Stamp>();
        var branches = new List<(GH_Path Path, int Count)>();
        for (var b = 0; b < objects.PathCount; b++)
        {
            branches.Add((objects.Paths[b], objects.Branches[b].Count));
            foreach (var item in objects.Branches[b]) stamps.Add(Read(document, ObjectId(item)));
        }
        var key = new RequestKey(session, string.Join("\n", stamps));
        Compute(key, (token, report) =>
        {
            report("Finding elements");
            return Find(session, stamps, token);
        }, outcome =>
        {
            data.SetDataTree(0, ElementTree.Aligned(branches, outcome.Elements.Select(e => e?.Duplicate() as ElementGoo)));
            data.SetDataTree(1, ElementTree.Aligned(branches, outcome.Elements.Select(e => new GH_Boolean(e is not null))));
            data.SetData(2, outcome.Summary);
            var found = outcome.Elements.Count(e => e is not null);
            if (found < outcome.Elements.Length) AddRuntimeMessage(GH_RuntimeMessageLevel.Remark, $"{ModelText.Count(outcome.Elements.Length - found, "object")} matched no element. Summary says why.");
            Message = $"{found:N0}/{outcome.Elements.Length:N0} matched";
        });
    }

    /// <summary>The Rhino object an input item names, or Guid.Empty.</summary>
    internal static Guid ObjectId(IGH_Goo? item) => item switch
    {
        null => Guid.Empty,
        GH_Guid guid => guid.Value,
        IGH_GeometricGoo { IsReferencedGeometry: true } geometry => geometry.ReferenceID,
        GH_String text => Guid.TryParse(text.Value?.Trim(), out var parsed) ? parsed : Guid.Empty,
        GH_ObjectWrapper { Value: Guid wrapped } => wrapped,
        _ => item.CastTo(out Guid id) ? id : Guid.Empty,
    };

    /// <summary>The object's IFC identity UserText (object attributes first, then its geometry). UI thread only.</summary>
    internal static Stamp Read(RhinoDoc? document, Guid id)
    {
        if (id == Guid.Empty || document?.Objects.FindId(id) is not { IsDeleted: false } found) return new(id, false, null, null);
        string? Get(string key) => found.Attributes.GetUserString(key) is { Length: > 0 } value ? value
            : found.Geometry?.GetUserString(key) is { Length: > 0 } stored ? stored : null;
        return new(id, true, Get(GlobalIdKey), Get(ExpressIdKey));
    }

    /// <summary>GlobalId first; Express ID only for an object that carries no usable GlobalId, since an
    /// Express ID names an element only within the model it was baked from.</summary>
    internal static FromRhinoOutcome Find(ModelSession session, IReadOnlyList<Stamp> stamps, CancellationToken token)
    {
        static bool Usable(string? guid) => guid is { Length: 22 } && guid != "(none)";
        var byGuid = stamps.Select(s => Usable(s.GlobalId) ? s.GlobalId! : null).ToArray();
        var guidMatches = session.ElementsByGlobalId(byGuid, token);
        var fallback = stamps.Select((s, i) => (s, i)).Where(p => byGuid[p.i] is null && p.s.ExpressId is { Length: > 0 }).ToArray();
        var expressMatches = fallback.Length == 0 ? [] : session.FindElements([], fallback.Select(p => p.s.ExpressId!).ToArray(), token);
        var elements = (ElementGoo?[])guidMatches.Clone();
        var how = new string[stamps.Count];
        for (var k = 0; k < fallback.Length; k++) elements[fallback[k].i] = expressMatches[k];
        for (var i = 0; i < stamps.Count; i++)
        {
            var s = stamps[i];
            how[i] = s.Object == Guid.Empty ? "not a Rhino object"
                : !s.Found ? "not in the Rhino document"
                : elements[i] is not null ? (byGuid[i] is not null ? "GlobalId" : "Express ID")
                : byGuid[i] is not null ? $"GlobalId {s.GlobalId} is not in this model"
                : s.ExpressId is { Length: > 0 } ? $"Express ID {s.ExpressId} is not in this model"
                : "no IFC.GlobalId or IFC.ExpressId UserText";
        }
        static string N(int n) => n.ToString("N0", CultureInfo.InvariantCulture);
        var summary = new StringBuilder($"Matched {N(elements.Count(e => e is not null))} of {N(stamps.Count)} objects");
        foreach (var group in how.GroupBy(h => h.StartsWith("GlobalId ", StringComparison.Ordinal) ? "GlobalId not in this model"
                     : h.StartsWith("Express ID ", StringComparison.Ordinal) ? "Express ID not in this model" : h).OrderBy(g => g.Key, StringComparer.Ordinal))
            summary.Append($"\n  {group.Key}: {N(group.Count())}");
        summary.Append($"\nModel: {session.DisplayName}");
        return new(elements, summary.ToString());
    }
}
