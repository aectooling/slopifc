using System.Globalization;
using System.Text;
using System.Text.Json;
using System.Windows.Forms;
using GH_IO.Serialization;
using Grasshopper.Kernel;
using Grasshopper.Kernel.Data;
using Grasshopper.Kernel.Types;
using SlopIfc.Grasshopper.Services;
using SlopIfc.Grasshopper.Types;

namespace SlopIfc.Grasshopper.Components;

/// <summary>One Apply result: the edited model (none when fail mode refused an edit), the elements
/// whose effective data changed, one report line per input edit, and the summary.</summary>
public sealed record ApplyOutcome(ApplyResult Result, ElementGoo[] Changed, string[] Lines, string Summary);

public sealed class ApplyEditsComponent : AsyncComponent<ApplyOutcome>
{
    private readonly ComponentSeed seed = new();
    private bool skipRefused;
    public ApplyEditsComponent() : base("Apply Edits", "IFC Apply",
        "Apply a list of edits to a model in the background. The result is a new read-only model; the input model never changes.", EditGroup) { }
    public override Guid ComponentGuid => new("c3e8a915-4d27-4b6f-9a0e-2f71d5b8c640");
    /// <summary>The stored 16-byte seed of derived GlobalIds, drawn when the component is created.</summary>
    public string SeedHex => seed.Hex;
    public bool SkipRefused => skipRefused;

    protected override void RegisterInputParams(GH_InputParamManager p)
    {
        p.AddParameter(new ModelParameter(), "Model", "Model", "An opened model or an edited model. Edits apply downstream of an edited model's own.", GH_ParamAccess.tree);
        p.AddParameter(new EditParameter(), "Edits", "Edits", "Edits from Set Attribute, Set Property, Remove Property Set and Delete Elements, flattened. Input order does not matter.", GH_ParamAccess.tree);
        p.AddTextParameter("Seed", "Seed", "Optional. Overrides the stored seed of new GlobalIds: 32 hex digits, or any text (hashed).", GH_ParamAccess.tree);
        p[2].Optional = true;
    }

    protected override void RegisterOutputParams(GH_OutputParamManager p)
    {
        p.AddParameter(new ModelParameter(), "Model", "Model", "The edited model. None when an edit is refused and Refused edits is fail.", GH_ParamAccess.item);
        p.AddParameter(new ElementParameter(), "Changed", "Changed", "Elements of the edited model whose effective data changed. Deleted elements are not in it.", GH_ParamAccess.list);
        p.AddTextParameter("Report", "Report", "One line per input edit, on the Edits paths.", GH_ParamAccess.tree);
        p.AddTextParameter("Summary", "Summary", "Counts by outcome, layers, affected products and the seed.", GH_ParamAccess.item);
    }

    protected override void Release(ApplyOutcome outcome) => outcome.Result.Model?.Dispose();

    private readonly record struct RequestKey(ModelSession Model, string Layer, string Seed, bool Skip);

    protected override void Solve(IGH_DataAccess data)
    {
        var model = Single<ModelGoo>(data, 0);
        if (!model.IsValid) throw new InvalidOperationException(model.IsValidWhyNot);
        var session = model.Value;
        var slots = new List<(GH_Path Path, EditGoo? Edit)>();
        if (data.GetDataTree<EditGoo>(1, out var tree))
            for (var b = 0; b < tree.PathCount; b++)
                foreach (var item in tree.Branches[b]) slots.Add((tree.Paths[b], item is { IsValid: true } ? item : null));
        var list = new IfcEditList(slots.Where(s => s.Edit is not null).Select(s => s.Edit!.Value.Edit));
        var effectiveSeed = One<GH_String>(data, 2, "value for Seed") is { } given ? ComponentSeed.Parse(given.Value) : seed.Bytes;
        if (seed.Redrawn && ReferenceEquals(effectiveSeed, seed.Bytes)) AddRuntimeMessage(GH_RuntimeMessageLevel.Warning, ComponentSeed.RedrawnWarning);
        // The key holds the list in input order, not its canonical form. Canonical lists apply
        // identically, but Report lines and their conflict and duplicate indices follow input order,
        // so a reorder must not reuse a cached report.
        var layer = Convert.ToBase64String(list.ToJsonBytes());
        var key = new RequestKey(session, layer, Convert.ToHexString(effectiveSeed), skipRefused);
        var skip = skipRefused;
        Compute(key, (token, report) =>
        {
            var result = session.ApplyEdits(list, effectiveSeed, skip, token, report);
            try
            {
                var changed = result.Model is { } edited ? edited.LiveElements([.. result.Report.AffectedProducts], token) : [];
                return new ApplyOutcome(result, changed, Lines(result.Report), Summary(result, list.Count));
            }
            catch { result.Model?.Dispose(); throw; }
        }, outcome => Publish(data, outcome, slots));
    }

    private void Publish(IGH_DataAccess data, ApplyOutcome outcome, List<(GH_Path Path, EditGoo? Edit)> slots)
    {
        var report = outcome.Result.Report;
        var lines = new GH_Structure<GH_String>();
        var next = 0;
        foreach (var (path, edit) in slots)
            lines.Append(new GH_String(edit is null ? "null: not an edit" : next < outcome.Lines.Length ? outcome.Lines[next++] : ""), path);
        data.SetDataTree(2, lines);
        data.SetData(3, outcome.Summary);
        if (outcome.Result.SeedIgnored)
            AddRuntimeMessage(GH_RuntimeMessageLevel.Warning, "Seed ignored: a chain mints GlobalIds with its most upstream Apply's seed.");
        if (outcome.Result.Model is not { } model)
        {
            AddRuntimeMessage(GH_RuntimeMessageLevel.Error, $"{report.Refused:N0} of {report.Outcomes.Count:N0} edits were refused, so no model was produced. " +
                "Report says why. Choose Refused edits → Skip in the menu to apply the rest.");
            Message = $"{report.Refused:N0} refused";
            return;
        }
        data.SetData(0, new ModelGoo(model));
        data.SetDataList(1, outcome.Changed.Select(e => e.Duplicate()));
        if (report.Refused > 0)
            AddRuntimeMessage(GH_RuntimeMessageLevel.Warning, $"{report.Refused:N0} refused edits were skipped. The model holds the rest; Report says why.");
        Message = $"{report.Applied:N0} applied · {report.Unchanged:N0} unchanged" + (report.Refused > 0 ? $" · {report.Refused:N0} refused" : "");
    }

    /// <summary>Report lines of this component's layer (the chain's last), in input order.</summary>
    internal static string[] Lines(IfcApplyReport report)
    {
        using var json = JsonDocument.Parse(report.Json);
        var layers = json.RootElement.GetProperty("layers");
        if (layers.GetArrayLength() == 0) return [];
        var own = layers[layers.GetArrayLength() - 1];
        var lines = new string[own.GetArrayLength()];
        foreach (var line in own.EnumerateArray()) lines[line.GetProperty("index").GetInt32()] = Line(line);
        return lines;
    }

    private static string Line(JsonElement line)
    {
        var text = new StringBuilder();
        var outcome = line.GetProperty("outcome").GetString()!;
        text.Append(outcome switch { "skipped" => "skipped", _ => outcome });
        if (line.TryGetProperty("reason", out var reason)) text.Append(": ").Append(reason.GetString()!.Replace('_', ' '));
        if (line.TryGetProperty("duplicateOf", out var duplicate)) text.Append(" of ").Append(duplicate.GetInt32());
        if (line.TryGetProperty("candidates", out var candidates))
            text.Append(" (").Append(string.Join(", ", candidates.EnumerateArray().Select(id => "#" + id.GetString()))).Append(')');
        if (line.TryGetProperty("conflictWith", out var conflicts))
            text.Append(" with ").Append(string.Join(", ", conflicts.EnumerateArray().Select(i => i.GetInt32().ToString(CultureInfo.InvariantCulture))));
        if (line.TryGetProperty("detail", out var detail)) text.Append(": ").Append(detail.GetString());
        var entity = line.GetProperty("entity").GetString();
        if (entity is { Length: > 0 } and not "0") text.Append(" · #").Append(entity);
        return text.ToString();
    }

    private static string Summary(ApplyResult result, int edits)
    {
        var r = result.Report;
        static string N(ulong value) => value.ToString("N0", CultureInfo.InvariantCulture);
        var chain = result.Model?.Chain;
        return $"Edits: {edits.ToString("N0", CultureInfo.InvariantCulture)}\n" +
            $"Applied {N(r.Applied)} · Unchanged {N(r.Unchanged)} · Overridden {N(r.Overridden)} · Duplicate {N(r.Duplicate)} · " +
            $"Skipped {N(r.Skipped)} · Refused {N(r.Refused)}\n" +
            $"Model: {(r.Emitted ? "published" : "none")}" + (chain is null ? "" : $" · {chain.Layers.Length} layer{(chain.Layers.Length == 1 ? "" : "s")} · {chain.EditCount.ToString("N0", CultureInfo.InvariantCulture)} edits in chain") + "\n" +
            $"Affected products: {r.AffectedProducts.Count.ToString("N0", CultureInfo.InvariantCulture)}\n" +
            $"Geometry changed: {(r.GeometryChanged ? "yes (base geometry shown)" : "no")}" +
            (chain is null ? "" : $"\nSeed: {Convert.ToHexString(chain.Seed.AsSpan()).ToLowerInvariant()}");
    }

    protected override void AppendAdditionalComponentMenuItems(ToolStripDropDown menu)
    {
        base.AppendAdditionalComponentMenuItems(menu);
        Menu_AppendSeparator(menu);
        var refused = Menu_AppendItem(menu, "Refused edits");
        Menu_AppendItem(refused.DropDown, "Fail (no model)", (_, _) => SetSkip(false), true, !skipRefused);
        Menu_AppendItem(refused.DropDown, "Skip (apply the rest)", (_, _) => SetSkip(true), true, skipRefused);
        seed.AppendMenu(this, menu, "Draw a new seed. New sets, relationships and split copies get new GlobalIds.");
    }

    private void SetSkip(bool value) => SetOption(ref skipRefused, value, "Refused edits");

    public override bool Write(GH_IWriter writer)
    {
        seed.Write(writer);
        writer.SetBoolean("SkipRefused", skipRefused);
        return base.Write(writer);
    }

    public override bool Read(GH_IReader reader)
    {
        seed.Read(reader);
        skipRefused = reader.ItemExists("SkipRefused") && reader.GetBoolean("SkipRefused");
        return base.Read(reader);
    }
}
