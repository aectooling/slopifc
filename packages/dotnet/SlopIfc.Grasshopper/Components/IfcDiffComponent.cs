using System.Windows.Forms;
using GH_IO.Serialization;
using Grasshopper.Kernel;
using Grasshopper.Kernel.Types;
using SlopIfc.Grasshopper.Services;
using SlopIfc.Grasshopper.Types;

namespace SlopIfc.Grasshopper.Components;

/// <summary>Compares two models through M7's compare (section 3.6) on a worker. The published comparison keeps
/// the native report for Diff Details; a replaced input, removal or document close releases it.</summary>
public sealed class IfcDiffComponent : AsyncComponent<ModelComparison>
{
    private IfcCompareMode mode = IfcCompareMode.Semantic;
    public IfcDiffComponent() : base("IFC Diff", "IFC Diff",
        "Compare two IFC models: what was added, removed and changed, matched by GlobalId and owner path, never by Express ID. A model against its own edits takes the same-base fast path.", ModelGroup) { }
    public override Guid ComponentGuid => new("5b1e9d27-c4a3-4f86-8e0d-71a2c9f43b65");

    public IfcCompareMode Mode
    {
        get => mode;
        set
        {
            if (mode == value) return;
            RecordUndoEvent("IFC Diff mode");
            mode = value;
            ExpireSolution(true);
        }
    }

    protected override void RegisterInputParams(GH_InputParamManager p)
    {
        p.AddParameter(new ModelParameter(), "Before", "Before", "The earlier model: an opened file or an edited model.", GH_ParamAccess.tree);
        p.AddParameter(new ModelParameter(), "After", "After", "The later model.", GH_ParamAccess.tree);
        p.AddTextParameter("Categories", "Categories", "Optional. Any of attributes, relationships, properties, representation, placement, provenance. Default: all but provenance. Excluded categories do no work; properties alone does no geometry or placement work.", GH_ParamAccess.tree);
        p[2].Optional = true;
    }

    protected override void RegisterOutputParams(GH_OutputParamManager p)
    {
        p.AddParameter(new ComparisonParameter(), "Comparison", "Comparison", "The comparison, for Diff Details.", GH_ParamAccess.item);
        p.AddParameter(new ElementParameter(), "Added", "Added", "Elements of After with no counterpart in Before.", GH_ParamAccess.list);
        p.AddParameter(new ElementParameter(), "Removed", "Removed", "Elements of Before with no counterpart in After.", GH_ParamAccess.list);
        p.AddParameter(new ElementParameter(), "Changed", "Changed", "Elements of After whose compared data changed.", GH_ParamAccess.list);
        p.AddParameter(new ElementParameter(), "Elements", "Elements", "Every differing or unresolved element, aligned with Status, for IFC Preview's Value elements. Removed and Before-only elements come from Before.", GH_ParamAccess.list);
        p.AddTextParameter("Status", "Status", "added, removed, changed, unresolved or unpaired (a duplicate or invalid GlobalId), aligned with Elements. For IFC Preview's Values with Color by → Change.", GH_ParamAccess.list);
        p.AddTextParameter("Summary", "Summary", "Coverage per category, counts by status, rows without a product, and M7's duplicate, invalid, unmatched and unit groups.", GH_ParamAccess.item);
    }

    protected override void Release(ModelComparison value) => value.Dispose();

    private readonly record struct RequestKey(ModelSession Before, ModelSession After, IfcCompareCategories? Categories, IfcCompareMode Mode);

    protected override void Solve(IGH_DataAccess data)
    {
        var before = Single<ModelGoo>(data, 0);
        var after = Single<ModelGoo>(data, 1);
        if (!before.IsValid) throw new InvalidOperationException("Before: " + before.IsValidWhyNot);
        if (!after.IsValid) throw new InvalidOperationException("After: " + after.IsValidWhyNot);
        if (LargeFullDiffBytes(before.Value, after.Value) is { } bytes)
            AddRuntimeMessage(GH_RuntimeMessageLevel.Warning, $"Before and After are Full models of {bytes / (1024 * 1024):N0} MB of IFC. " +
                "Open them in Data only mode (Open IFC → Mode) to diff with less memory.");
        var categories = ParseCategories(Items<GH_String>(data, 2).Select(s => s?.Value));
        var request = new RequestKey(before.Value, after.Value, categories, mode);
        var options = new IfcCompareOptions { Mode = mode, Categories = categories };
        Compute(request, (token, report) => ModelComparison.Run(request.Before, request.After, options, token, report),
            comparison => Publish(data, comparison));
    }

    private void Publish(IGH_DataAccess data, ModelComparison comparison)
    {
        data.SetData(0, new ComparisonGoo(comparison));
        data.SetData(6, comparison.Text);
        if (comparison.SchemaMismatch)
        {
            AddRuntimeMessage(GH_RuntimeMessageLevel.Warning, ModelComparison.SchemaMismatchMessage);
            Message = "schema mismatch";
            return;
        }
        ElementGoo[] Of(DiffStatus status, bool before) => comparison.Products.Where(p => p.Status == status)
            .Select(p => before ? p.Before : p.After).OfType<ElementGoo>().ToArray();
        data.SetDataList(1, Of(DiffStatus.Added, false).Select(e => e.Duplicate()));
        data.SetDataList(2, Of(DiffStatus.Removed, true).Select(e => e.Duplicate()));
        data.SetDataList(3, Of(DiffStatus.Changed, false).Select(e => e.Duplicate()));
        var listed = comparison.Products.Where(p => p.Element is not null).ToArray();
        data.SetDataList(4, listed.Select(p => p.Element!.Duplicate()));
        data.SetDataList(5, listed.Select(p => p.StatusText));
        if (comparison.PartialCategories.Length > 0)
            AddRuntimeMessage(GH_RuntimeMessageLevel.Warning, "Coverage is partial for " + string.Join(", ", comparison.PartialCategories) +
                ". Unvisited items are unknown, not unchanged; Summary lists the reasons.");
        if (comparison.Count(DiffStatus.Unpaired) > 0)
            AddRuntimeMessage(GH_RuntimeMessageLevel.Remark, $"{comparison.Count(DiffStatus.Unpaired):N0} elements have a duplicate or invalid GlobalId and are unpaired on both sides.");
        Message = comparison.Message;
    }

    /// <summary>Above this many bytes of source, diffing two Full models suggests Data only mode.</summary>
    internal const long LargeDiffBytes = 200L * 1024 * 1024;

    /// <summary>The combined source size of two Full models over <see cref="LargeDiffBytes"/>, else null.
    /// Models of one opened file count it once: they share its native state.</summary>
    internal static long? LargeFullDiffBytes(ModelSession before, ModelSession after)
    {
        if (before.DataOnly || after.DataOnly) return null;
        var bytes = before.SourceLength + (before.SharesSource(after) ? 0 : after.SourceLength);
        return bytes > LargeDiffBytes ? bytes : null;
    }

    /// <summary>Category names, case-insensitive, separated by commas, semicolons or whitespace. None is null
    /// (M7's semantic default).</summary>
    internal static IfcCompareCategories? ParseCategories(IEnumerable<string?> items)
    {
        var names = items.Where(s => s is not null)
            .SelectMany(s => s!.Split([',', ';', ' ', '\t', '\r', '\n'], StringSplitOptions.RemoveEmptyEntries)).ToArray();
        if (names.Length == 0) return null;
        var mask = IfcCompareCategories.None;
        foreach (var name in names)
            mask |= name.ToLowerInvariant() switch
            {
                "attributes" => IfcCompareCategories.Attributes,
                "relationships" => IfcCompareCategories.Relationships,
                "properties" => IfcCompareCategories.Properties,
                "representation" => IfcCompareCategories.Representation,
                "placement" => IfcCompareCategories.Placement,
                "provenance" => IfcCompareCategories.Provenance,
                _ => throw new ArgumentException($"Categories: unknown category \"{name}\". Use any of {string.Join(", ", ModelComparison.CategoryNames)}."),
            };
        return mask;
    }

    protected override void AppendAdditionalComponentMenuItems(ToolStripDropDown menu)
    {
        base.AppendAdditionalComponentMenuItems(menu);
        Menu_AppendSeparator(menu);
        var modes = Menu_AppendItem(menu, "Mode");
        Menu_AppendItem(modes.DropDown, "Semantic", (_, _) => Mode = IfcCompareMode.Semantic, true, mode == IfcCompareMode.Semantic)
            .ToolTipText = "Compare attributes, relationships, properties and geometry. Both models must use the same IFC schema release.";
        Menu_AppendItem(modes.DropDown, "GlobalId only", (_, _) => Mode = IfcCompareMode.GuidOnly, true, mode == IfcCompareMode.GuidOnly)
            .ToolTipText = "Compare which GlobalIds and entity types exist on each side. Works across IFC2X3, IFC4 and IFC4X3.";
    }

    public override bool Write(GH_IWriter writer)
    {
        writer.SetInt32("Mode", (int)mode);
        return base.Write(writer);
    }

    public override bool Read(GH_IReader reader)
    {
        var value = 0;
        reader.TryGetInt32("Mode", ref value);
        mode = Enum.IsDefined((IfcCompareMode)value) ? (IfcCompareMode)value : IfcCompareMode.Semantic;
        return base.Read(reader);
    }
}
