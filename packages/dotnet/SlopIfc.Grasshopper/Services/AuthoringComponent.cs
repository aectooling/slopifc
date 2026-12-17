using System.Globalization;
using System.Windows.Forms;
using GH_IO.Serialization;
using Grasshopper.Kernel;
using Grasshopper.Kernel.Data;
using Grasshopper.Kernel.Types;
using SlopIfc.Grasshopper.Types;

namespace SlopIfc.Grasshopper.Services;

/// <summary>A component that writes a new immutable model on a background worker and never changes
/// its input. New GlobalIds derive from a persisted 16-byte seed (Reset seed draws another; a pasted
/// copy draws its own), so re-solving one definition writes byte-identical IFC.</summary>
public abstract class AuthoringComponent : AsyncComponent<AuthoredModel>, IGH_InstanceDescription
{
    // Null for a component that mints no GlobalIds (Replace Geometry keeps every identity).
    private readonly ComponentSeed? seed;

    protected AuthoringComponent(string name, string nickname, string description, string subcategory,
        GH_Exposure exposure = GH_Exposure.primary, bool seeded = true) : base(name, nickname, description, subcategory, exposure)
    {
        if (seeded) seed = new();
    }

    /// <summary>The stored seed of new GlobalIds, drawn when the component is created.</summary>
    public string SeedHex => seed?.Hex ?? "";

    protected override void Release(AuthoredModel value) => value.Model.Dispose();

    protected static void AddModelInput(GH_InputParamManager p, string description) =>
        p.AddParameter(new ModelParameter(), "Model", "Model", description, GH_ParamAccess.tree);

    /// <summary>The stored seed, with a warning while it is a redrawn replacement of an unreadable one.</summary>
    protected byte[] Seed()
    {
        if (seed!.Redrawn) AddRuntimeMessage(GH_RuntimeMessageLevel.Warning, ComponentSeed.RedrawnWarning);
        return seed.Bytes;
    }

    /// <summary>The one live model on <paramref name="index"/>.</summary>
    protected ModelSession Model(IGH_DataAccess data, int index)
    {
        var model = Single<ModelGoo>(data, index);
        if (!model.IsValid) throw new InvalidOperationException(model.IsValidWhyNot);
        return model.Value;
    }

    /// <summary>Text values of a list input, nulls kept as null.</summary>
    protected static List<string?> Texts(IGH_DataAccess data, int index) =>
        data.GetDataTree<GH_String>(index, out var tree) ? tree.AllData(false).Select(g => (g as GH_String)?.Value).ToList() : [];

    protected static List<double> Numbers(IGH_DataAccess data, int index) =>
        data.GetDataTree<GH_Number>(index, out var tree) ? tree.AllData(true).OfType<GH_Number>().Select(n => n.Value).ToList() : [];

    /// <summary>The item of <paramref name="tree"/> for slot (<paramref name="path"/>, <paramref name="index"/>):
    /// the same path when it exists, else the only branch, else the last; the last item when the branch is shorter.</summary>
    internal static T? Aligned<T>(GH_Structure<T> tree, GH_Path path, int index) where T : class, IGH_Goo
    {
        if (tree.DataCount == 0) return null;
        var branch = tree.PathExists(path) ? tree[path] : tree.Branches[tree.PathCount - 1];
        return branch.Count == 0 ? null : branch[Math.Min(index, branch.Count - 1)];
    }

    /// <summary>A Storey input item: a storey Element (by GlobalId), a storey name, or null (the lowest storey).</summary>
    protected static StoreyChoice Storey(IGH_Goo? value) => value switch
    {
        null => new StoreyChoice(null, null),
        ElementGoo { Value.GlobalId: { Length: > 0 } guid } => new StoreyChoice(guid, null),
        ElementGoo element => throw new ArgumentException($"Storey {element} has no GlobalId."),
        var other => new StoreyChoice(null, other.ToString()),
    };

    /// <summary>Publishes the model on output 0 and the summary on <paramref name="summary"/>, with
    /// warnings as runtime messages.</summary>
    protected void PublishModel(IGH_DataAccess data, AuthoredModel outcome, int summary)
    {
        data.SetData(0, new ModelGoo(outcome.Model));
        data.SetData(summary, outcome.Summary);
        foreach (var warning in outcome.Warnings) AddRuntimeMessage(GH_RuntimeMessageLevel.Warning, warning);
    }

    /// <summary>Opens authored bytes as a new model and resolves its created GlobalIds on it. The summary
    /// gains the entity count, the SHA-256, the seed (when one minted GlobalIds) and the warnings.</summary>
    internal static AuthoredModel Finish(byte[] bytes, string label, string?[] guids, string[] status, string summary,
        IReadOnlyList<string> warnings, byte[]? seed, CancellationToken token, Action<string>? report)
    {
        var result = ModelSession.FromBytes(bytes, label, token, report);
        try
        {
            var elements = result.ElementsByGlobalId(guids, token);
            var text = summary + $"\nEntities: {result.EntityCount.ToString("N0", CultureInfo.InvariantCulture)}\nSHA-256: {result.SourceDigest}" +
                (seed is null ? "" : $"\nSeed: {Convert.ToHexString(seed).ToLowerInvariant()}");
            if (warnings.Count > 0) text += "\n" + string.Join("\n", warnings);
            return new(result, elements, status, text, warnings.ToArray());
        }
        catch { result.Dispose(); throw; }
    }

    /// <summary>Status lines as counts by their first word.</summary>
    internal static string Counts(IEnumerable<string> status) => string.Join("\n", status.GroupBy(s => s.Split(' ')[0].TrimEnd(':'))
        .OrderBy(g => g.Key, StringComparer.Ordinal).Select(g => $"  {g.Key}: {g.Count().ToString("N0", CultureInfo.InvariantCulture)}"));

    /// <summary>A refusal of one item, as its status and a warning.</summary>
    internal static string Refuse(List<string> warnings, string item, string problem)
    {
        warnings.Add($"{item}: {problem}");
        return "refused: " + problem;
    }

    /// <summary>Whether a failed item is refused (and the run goes on) rather than failing the solve.</summary>
    internal static bool Refusable(Exception error) => error is IfcEditException or InvalidOperationException or ArgumentException;

    internal static string Problem(Exception problem) => problem is IfcEditException edit && edit.Details?.Column is { Length: > 0 } column
        ? $"{edit.Message.TrimEnd('.')} ({column})" : problem.Message;

    protected override void AppendAdditionalComponentMenuItems(ToolStripDropDown menu)
    {
        base.AppendAdditionalComponentMenuItems(menu);
        if (seed is null) return;
        Menu_AppendSeparator(menu);
        seed.AppendMenu(this, menu, "Draw a new seed. Created elements, storeys and relationships get new GlobalIds.");
    }

    public override bool Write(GH_IWriter writer)
    {
        seed?.Write(writer);
        return base.Write(writer);
    }

    public override bool Read(GH_IReader reader)
    {
        seed?.Read(reader);
        return base.Read(reader);
    }

    // Paste and duplicate give the copy a new instance ID through this interface method (GH_Document.
    // MutateAllIds); opening a file restores the saved ID through NewInstanceGuid(Guid) instead. A copy
    // then mints its own GlobalIds rather than its original's, and a reopened file keeps its seed.
    void IGH_InstanceDescription.NewInstanceGuid()
    {
        NewInstanceGuid();
        seed?.Reset();
    }
}
