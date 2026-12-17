using System.Windows.Forms;
using GH_IO.Serialization;
using Grasshopper.Kernel;
using Grasshopper.Kernel.Data;
using Grasshopper.Kernel.Types;
using Rhino;
using SlopIfc.Grasshopper.Services;
using SlopIfc.Grasshopper.Types;

namespace SlopIfc.Grasshopper.Components;

public sealed record PropertyValuesResult(ResolvedValue[][] Values, string? Error);

public sealed class PropertyValueComponent : AsyncComponent<PropertyValuesResult>
{
    private readonly PropertyKeyPicker picker = new();
    private UnitDisplayMode unitMode;
    public IReadOnlyList<KeyCoverage> AvailableKeys => picker.AvailableKeys;
    /// <summary>How numbers with a known length, area, volume or angle unit are shown. As authored (the
    /// default) never converts.</summary>
    public UnitDisplayMode UnitMode
    {
        get => unitMode;
        set => SetOption(ref unitMode, Enum.IsDefined(value) ? value : throw new ArgumentOutOfRangeException(nameof(value)), "Display units");
    }
    public PropertyValueComponent() : base("Property Value", "IFC Value", "Read typed values by attribute, Pset.Property, Qto.Quantity or special key. Null values remain aligned with elements.", DataGroup) { }
    public override Guid ComponentGuid => new("8fb528bd-8135-4ef0-81de-c731ade8a7a3");
    protected override void RegisterInputParams(GH_InputParamManager p)
    {
        p.AddParameter(new ElementParameter(), "Elements", "Elements", "Incoming element tree.", GH_ParamAccess.tree);
        p.AddTextParameter("Keys", "Keys", "Attribute, qualified or bare property/quantity, Type, TypeName, Storey or Material. Pick from the right-click menu.", GH_ParamAccess.tree, "Name");
        p[1].Optional = true;
        p.AddBooleanParameter("Include type", "Type", "Include type assignments; occurrence values take display precedence.", GH_ParamAccess.tree, true);
    }
    protected override void RegisterOutputParams(GH_OutputParamManager p)
    {
        p.AddGenericParameter("Values", "Values", "Typed values, null when missing or UNKNOWN. Multiple keys append a key index to every input path.", GH_ParamAccess.tree);
        p.AddTextParameter("Units", "Units", "Readable authored or resolved project units. Source records the distinction. Right-click Display units to convert lengths, areas, volumes and angles.", GH_ParamAccess.tree);
        p.AddBooleanParameter("Found", "Found", "True when the requested property exists (including an authored null/UNKNOWN).", GH_ParamAccess.tree);
        p.AddTextParameter("Source", "Source", "Attribute or occurrence/type provenance, unit resolution and conflicts.", GH_ParamAccess.tree);
    }
    protected override void Solve(IGH_DataAccess data)
    {
        var input = new ElementTree(data, 0);
        var keys = Items<GH_String>(data, 1).Select(k => k.Value.Trim()).ToArray();
        var include = Single<GH_Boolean>(data, 2).Value;
        picker.Update(input.Elements, include);
        // Conversion is a display step on the published values, so changing it never re-reads the model.
        var mode = unitMode;
        var documentUnits = RhinoDoc.ActiveDoc?.ModelUnitSystem ?? UnitSystem.Meters;
        if (mode == UnitDisplayMode.DocumentUnits && !UnitConversion.Supports(documentUnits))
        {
            AddRuntimeMessage(GH_RuntimeMessageLevel.Warning, documentUnits is UnitSystem.None or UnitSystem.Unset or UnitSystem.CustomUnits
                ? "The Rhino document has no physical length unit; values keep their authored units."
                : $"Display units cannot convert to {documentUnits}; values keep their authored units. Use mm, cm, dm, m, km, µm, in, ft, yd or mi.");
            mode = UnitDisplayMode.AsAuthored;
        }
        Compute((input.Key, string.Join("\0", keys), include), (token, report) =>
        {
            var values = keys.Select(_ => new ResolvedValue[input.Elements.Length]).ToArray();
            string? error = keys.Length == 0 ? "Choose or wire at least one property key." : null;
            foreach (var group in input.Elements.Select((e, i) => (e, i)).GroupBy(r => r.e.Value.Session))
            {
                var rows = group.ToArray();
                var ids = rows.Select(r => r.e.Value.ExpressId).ToArray();
                ResolvedValue[][]? resolved = null;
                try { resolved = group.Key.ResolveKeys(ids, keys, include, token, report); }
                catch (ArgumentException problem) { error ??= problem.Message; }
                for (var i = 0; i < rows.Length; i++)
                {
                    token.ThrowIfCancellationRequested();
                    if (resolved is not null) for (var k = 0; k < keys.Length; k++) values[k][rows[i].i] = resolved[k][i];
                }
            }
            return new PropertyValuesResult(values, error);
        }, result =>
        {
            EntityInputs.Validate(input.Elements);
            if (result.Error is { } error) { AddRuntimeMessage(GH_RuntimeMessageLevel.Error, error); Message = "Choose a key"; return; }
            var outputs = Enumerable.Range(0, 4).Select(_ => new GH_Structure<IGH_Goo>()).ToArray();
            for (var k = 0; k < keys.Length; k++)
            {
                var rows = result.Values[k].Select(r => Display(r, mode, documentUnits)).ToArray();
                int? branch = keys.Length > 1 ? k : null;
                outputs[0].MergeStructure(input.Aligned(rows.Select(r => r.Value).ToArray(), branch));
                outputs[1].MergeStructure(input.Aligned(rows.Select(r => (IGH_Goo)new GH_String(r.Unit)).ToArray(), branch));
                outputs[2].MergeStructure(input.Aligned(rows.Select(r => (IGH_Goo)new GH_Boolean(r.Found)).ToArray(), branch));
                outputs[3].MergeStructure(input.Aligned(rows.Select(r => (IGH_Goo)new GH_String(r.Source)).ToArray(), branch));
            }
            for (var i = 0; i < outputs.Length; i++) data.SetDataTree(i, outputs[i]);
            var problems = result.Values.SelectMany(rows => rows.Select((r, i) => (r, i))).Where(p => p.r.Problem).Select(p => p.i).Distinct().Count();
            if (problems > 0) AddRuntimeMessage(GH_RuntimeMessageLevel.Warning, $"{problems} elements have ambiguous relationships or conflicting assignments. Values are null; Source describes the candidates.");
            var conflicts = result.Values.Sum(rows => rows.Count(r => r.Conflict));
            if (conflicts > 0) AddRuntimeMessage(GH_RuntimeMessageLevel.Remark, $"{conflicts} occurrence/type conflicts. Occurrence values are displayed; Source describes the conflicting type values.");
            Message = $"{result.Values.Sum(rows => rows.Count(r => r.Found)):N0}/{input.Elements.Length * keys.Length:N0} found";
        });
    }
    protected override void AfterSolveInstance()
    {
        base.AfterSolveInstance();
        // Required inputs can disappear without Solve being called.
        if (Params.Input[0].VolatileDataCount == 0 || Params.Input[2].VolatileDataCount != 1)
        picker.Clear();
    }
    public override void RemovedFromDocument(GH_Document document)
    {
        picker.Clear(); base.RemovedFromDocument(document);
    }
    public override void DocumentContextChanged(GH_Document document, GH_DocumentContext context)
    {
        if (context is GH_DocumentContext.Close or GH_DocumentContext.Unloaded) picker.Clear();
        base.DocumentContextChanged(document, context);
    }
    /// <summary>A value shown in <paramref name="mode"/>: numbers with a known unit converted, the
    /// unit replaced and the conversion noted in Source. Anything else is returned unchanged.</summary>
    internal static ResolvedValue Display(ResolvedValue row, UnitDisplayMode mode, UnitSystem documentUnits) =>
        row.Value is GH_Number number && UnitConversion.TryConvert(number.Value, row.Unit, mode, documentUnits, out var converted, out var symbol)
            ? row with { Value = new GH_Number(converted), Unit = symbol, Source = row.Source + $" (converted from {row.Unit.Trim()})" }
            : row;

    protected override void AppendAdditionalComponentMenuItems(ToolStripDropDown menu)
    {
        base.AppendAdditionalComponentMenuItems(menu); picker.Append(this, menu, 1);
        var units = Menu_AppendItem(menu, "Display units");
        units.ToolTipText = "Convert numbers with a length, area, volume or angle unit. Other units are never converted.";
        foreach (var (mode, label) in new[] { (UnitDisplayMode.AsAuthored, "As authored"), (UnitDisplayMode.DocumentUnits, "Document units"), (UnitDisplayMode.SI, "SI (m / m² / m³ / °)") })
            Menu_AppendItem(units.DropDown, label, (_, _) => UnitMode = mode, true, unitMode == mode);
    }
    public override bool Write(GH_IWriter writer)
    {
        writer.SetInt32("UnitMode", (int)unitMode);
        return base.Write(writer);
    }
    public override bool Read(GH_IReader reader)
    {
        unitMode = ReadEnum(reader, "UnitMode", UnitDisplayMode.AsAuthored);
        return base.Read(reader);
    }
}
