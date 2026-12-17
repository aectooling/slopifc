using System.Globalization;
using System.Windows.Forms;
using GH_IO.Serialization;
using Grasshopper.Kernel;
using Grasshopper.Kernel.Types;
using SlopIfc.Grasshopper.Services;
using SlopIfc.Grasshopper.Types;

namespace SlopIfc.Grasshopper.Components;

/// <summary>A brand-new model: project, site, building and storeys, in memory. Every downstream
/// component reads it as it reads an opened file.</summary>
public sealed class NewIfcComponent : AuthoringComponent
{
    private bool millimetres;
    public NewIfcComponent() : base("New IFC", "IFC New",
        "Create a new IFC model in memory: project, site, building and storeys. Elevations use Rhino document units. Write IFC saves it.", ModelGroup) { }
    public override Guid ComponentGuid => new("5a1c7e03-9b2d-4f6e-8c41-7d2e9f0a6b35");
    /// <summary>The project length unit: millimetres, else metres.</summary>
    public bool Millimetres
    {
        get => millimetres;
        set => SetOption(ref millimetres, value, "Units");
    }
    internal static readonly string[] Schemas = ["IFC4", "IFC2X3", "IFC4X3"];

    protected override void RegisterInputParams(GH_InputParamManager p)
    {
        p.AddTextParameter("Schema", "Schema", "IFC4, IFC2X3 or IFC4X3. Right-click for presets.", GH_ParamAccess.tree, "IFC4");
        p.AddTextParameter("Project", "Project", "Project name.", GH_ParamAccess.tree, "Project");
        p.AddTextParameter("Site", "Site", "Site name.", GH_ParamAccess.tree, "Site");
        p.AddTextParameter("Building", "Building", "Building name.", GH_ParamAccess.tree, "Building");
        p.AddTextParameter("Storeys", "Storeys", "Storey names, bottom first.", GH_ParamAccess.tree, "Level 1");
        p.AddNumberParameter("Elevations", "Elevations", "One elevation per storey, in Rhino document units.", GH_ParamAccess.tree, 0.0);
    }

    protected override void RegisterOutputParams(GH_OutputParamManager p)
    {
        p.AddParameter(new ModelParameter(), "Model", "Model", "The new model (in memory). Wire it to Create Elements, Apply Edits or Write IFC.", GH_ParamAccess.item);
        p.AddParameter(new ElementParameter(), "Storeys", "Storeys", "The created IfcBuildingStorey elements, in input order.", GH_ParamAccess.list);
        p.AddTextParameter("Info", "Info", "Schema, units, spatial structure and the seed.", GH_ParamAccess.item);
    }

    private readonly record struct RequestKey(IfcEditSchema Schema, string Project, string Site, string Building, string Storeys,
        string Elevations, bool Millimetres, string Seed, global::Rhino.UnitSystem Units);

    protected override void Solve(IGH_DataAccess data)
    {
        var schema = Authoring.ParseSchema(Single<GH_String>(data, 0).Value);
        string Name(int index, string what) => Single<GH_String>(data, index).Value is { Length: > 0 } text && text.Trim().Length > 0 ? text
            : throw new ArgumentException($"Provide a {what} name.");
        var project = Name(1, "project");
        var site = Name(2, "site");
        var building = Name(3, "building");
        var storeys = Texts(data, 4).Select(s => s ?? "").ToList();
        if (storeys.Count == 0) throw new ArgumentException("Provide at least one storey name.");
        if (storeys.Any(s => s.Trim().Length == 0)) throw new ArgumentException("Storey names cannot be empty.");
        var elevations = Numbers(data, 5);
        if (elevations.Count != storeys.Count)
            throw new ArgumentException($"Provide one elevation per storey ({storeys.Count} storeys, {elevations.Count} elevations).");
        var units = Authoring.DocumentUnits();
        var seed = Seed();
        var mm = millimetres;
        var key = new RequestKey(schema, project, site, building, string.Join("\n", storeys),
            string.Join(",", elevations.Select(e => e.ToString("R", CultureInfo.InvariantCulture))), mm, Convert.ToHexString(seed), units);
        Compute(key, (token, report) => Create(schema, project, site, building, storeys, elevations, mm, units, seed, token, report), outcome =>
        {
            PublishModel(data, outcome, 2);
            data.SetDataList(1, outcome.Elements.Select(e => e?.Duplicate()));
            Message = $"{outcome.Model.Schema} · {ModelText.Count(storeys.Count, "storey")}";
        });
    }

    internal static AuthoredModel Create(IfcEditSchema schema, string project, string site, string building, IReadOnlyList<string> storeys,
        IReadOnlyList<double> elevations, bool millimetres, global::Rhino.UnitSystem units, byte[] seed, CancellationToken token, Action<string>? report = null)
    {
        report?.Invoke("Creating model");
        var toModel = Authoring.Metres(units) / (millimetres ? 0.001 : 1);
        var entropy = Authoring.Entropy(seed, "new-ifc", 7 + storeys.Count);
        var version = typeof(NewIfcComponent).Assembly.GetName().Version?.ToString(3) ?? "0.0.0";
        using var model = IfcEditModel.Create(schema, new IfcBootstrapOptions(project)
        {
            Spatial = new(site, building, storeys[0]),
            LengthPrefix = millimetres ? "MILLI" : null,
            // IFC2X3 requires an owner history on every rooted entity.
            Owner = schema == IfcEditSchema.Ifc2X3 ? new("Grasshopper", "SlopIfc", "SlopIfc for Grasshopper", "SlopIfc.Grasshopper", version, 946684800) : null,
            RandomBytes = entropy[..112],
        }, out var ids, Authoring.FixedTimestamp, cancellationToken: token);
        var storeyIds = new List<ulong> { ids.Storey };
        if (elevations[0] != 0) Elevate(model, ids.Storey, elevations[0] * toModel, token);
        if (storeys.Count > 1)
        {
            var rows = storeys.Skip(1).Select((name, i) => new IfcStorey(name, elevations[i + 1] * toModel)).ToArray();
            storeyIds.AddRange(model.AddStoreys(ids.Building, rows, ids.OwnerHistory, entropy[112..], cancellationToken: token).CreatedIds!.RowIds);
        }
        var guids = storeyIds.Select(id => Authoring.GlobalId(model, id)).ToArray();
        report?.Invoke("Saving model");
        using var saved = model.SaveBuffered(cancellationToken: token);
        var info = $"Schema: {model.Schema}\nUnits: {(millimetres ? "millimetres" : "metres")}\nProject: {project}\nSite: {site}\nBuilding: {building}\n" +
            "Storeys:\n" + string.Join("\n", storeys.Select((s, i) => $"  {s} @ {(elevations[i] * toModel).ToString("0.###", CultureInfo.InvariantCulture)} {(millimetres ? "mm" : "m")}"));
        return Finish(saved.Bytes, Label(project), guids, [], info, [], seed, token, report);
    }

    /// <summary>Moves the bootstrap storey to <paramref name="elevation"/>: a placement of its own (the
    /// bootstrap shares one axis placement among the project's spatial elements) and its Elevation.</summary>
    private static void Elevate(IfcEditModel model, ulong storey, double elevation, CancellationToken token)
    {
        var entity = model.Find(storey)!.Value;
        var placement = entity.GetAttribute(5).ReferenceId;
        using var transaction = model.BeginTransaction(cancellationToken: token);
        var axis = Authoring.OriginAxis(transaction, elevation);
        // Raw attribute edits (the semantic SetAttribute takes product attributes only): IfcLocalPlacement
        // RelativePlacement is attribute 1 and IfcBuildingStorey Elevation attribute 9 in every schema.
        transaction.StageAttributes([new IfcAttributeEdit(placement, 1, IfcEditValue.Reference(axis)), new IfcAttributeEdit(storey, 9, IfcEditValue.Real(elevation))]);
        transaction.Publish();
    }

    private static string Label(string project)
    {
        var invalid = System.IO.Path.GetInvalidFileNameChars();
        return new string(project.Trim().Select(c => invalid.Contains(c) ? '_' : c).ToArray()) + " (new IFC)";
    }

    protected override void AppendAdditionalComponentMenuItems(ToolStripDropDown menu)
    {
        base.AppendAdditionalComponentMenuItems(menu);
        Menu_AppendSeparator(menu);
        var schemas = Menu_AppendItem(menu, "Schema");
        var unwired = Params.Input[0].SourceCount == 0;
        foreach (var schema in Schemas) Menu_AppendItem(schemas.DropDown, schema, (_, _) => SetPreset(0, new GH_String(schema), "Schema"), unwired);
        var unitsItem = Menu_AppendItem(menu, "Units");
        Menu_AppendItem(unitsItem.DropDown, "Meters", (_, _) => Millimetres = false, true, !millimetres);
        Menu_AppendItem(unitsItem.DropDown, "Millimeters", (_, _) => Millimetres = true, true, millimetres);
    }

    public override bool Write(GH_IWriter writer)
    {
        writer.SetBoolean("Millimetres", millimetres);
        return base.Write(writer);
    }

    public override bool Read(GH_IReader reader)
    {
        millimetres = reader.ItemExists("Millimetres") && reader.GetBoolean("Millimetres");
        return base.Read(reader);
    }
}
