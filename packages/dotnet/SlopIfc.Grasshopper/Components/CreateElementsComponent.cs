using System.Globalization;
using System.Windows.Forms;
using GH_IO.Serialization;
using Grasshopper.Kernel;
using Grasshopper.Kernel.Data;
using Grasshopper.Kernel.Types;
using Rhino.Geometry;
using SlopIfc.Grasshopper.Services;
using SlopIfc.Grasshopper.Types;

namespace SlopIfc.Grasshopper.Components;

/// <summary>Rhino geometry to IFC products: Breps as exact Advanced or Faceted bodies, meshes as
/// triangle meshes, in one transaction on a copy of the input model.</summary>
public sealed class CreateElementsComponent : AuthoringComponent
{
    private AuthoringEncoding encoding;
    public CreateElementsComponent() : base("Create Elements", "IFC Create",
        "Create IFC products from Rhino Breps, extrusions, surfaces, SubDs and meshes in the background. Geometry uses Rhino document units in model coordinates. The result is a new model; the input never changes.", CreateGroup) { }
    public override Guid ComponentGuid => new("c47f2a90-6e1d-4b38-9f5c-2a8d0e7b1c63");
    public override IEnumerable<string> Keywords => ["ifc", "slopifc", "create", "author", "brep", "mesh", "rhino to ifc"];
    /// <summary>How Breps are written (right-click Encoding): Auto, the default, writes faceted B-reps where every
    /// face is planar and meshes otherwise, which Geometry and the viewer draw.</summary>
    public AuthoringEncoding Encoding
    {
        get => encoding;
        set => SetOption(ref encoding, Enum.IsDefined(value) ? value : throw new ArgumentOutOfRangeException(nameof(value)), "Encoding");
    }

    protected override void RegisterInputParams(GH_InputParamManager p)
    {
        AddModelInput(p, "A model from New IFC, Open IFC, Apply Edits or another authoring component.");
        p.AddGeometryParameter("Geometry", "Geometry", "Breps, extrusions, surfaces, SubDs or meshes, in Rhino document units and model coordinates. One product per item.", GH_ParamAccess.tree);
        p.AddTextParameter("Type", "Type", "IFC class per item, such as IfcWall or IfcSlab. Right-click for presets. Wall, beam, column, slab, proxy, furniture, door, window and space take exact Brep bodies; other classes take mesh bodies.", GH_ParamAccess.tree, "IfcBuildingElementProxy");
        p.AddTextParameter("Name", "Name", "Optional. Name per item; one value applies to all.", GH_ParamAccess.tree);
        p[3].Optional = true;
        p.AddGenericParameter("Storey", "Storey", "Optional. A storey Element or storey name per item. Unconnected: the model's lowest storey (by elevation).", GH_ParamAccess.tree);
        p[4].Optional = true;
    }

    protected override void RegisterOutputParams(GH_OutputParamManager p)
    {
        p.AddParameter(new ModelParameter(), "Model", "Model", "A new model with every original and created element.", GH_ParamAccess.item);
        p.AddParameter(new ElementParameter(), "Elements", "Elements", "The created products, on the Geometry paths. Null where an item made none.", GH_ParamAccess.tree);
        p.AddTextParameter("Status", "Status", "Per item: advanced_brep, faceted_brep, mesh, mesh (fallback: reason), or refused: reason. On the Geometry paths.", GH_ParamAccess.tree);
        p.AddTextParameter("Summary", "Summary", "Counts by status, units and the seed.", GH_ParamAccess.item);
    }

    private readonly record struct RequestKey(ModelSession Model, string Slots, AuthoringEncoding Encoding, string Seed, global::Rhino.UnitSystem Units);

    protected override void Solve(IGH_DataAccess data)
    {
        var session = Model(data, 0);
        data.GetDataTree<IGH_GeometricGoo>(1, out var geometry);
        data.GetDataTree<GH_String>(2, out var types);
        data.GetDataTree<GH_String>(3, out var names);
        data.GetDataTree<IGH_Goo>(4, out var storeys);
        var encoding = this.encoding;
        var units = Authoring.DocumentUnits();
        var seed = Seed();

        // The UI thread only reads shared input shapes for their fingerprints; a cache miss hands the
        // worker private copies, which it converts, meshes and disposes.
        var items = new List<(GeometryBase Geometry, string Type, string? Name, StoreyChoice Storey)?>();
        var paths = new List<(GH_Path Path, int Count)>();
        var described = new System.Text.StringBuilder();
        for (var b = 0; b < geometry.PathCount; b++)
        {
            var path = geometry.Paths[b];
            var branch = geometry.Branches[b];
            paths.Add((path, branch.Count));
            for (var i = 0; i < branch.Count; i++)
            {
                if (branch[i] is null || GH_Convert.ToGeometryBase(branch[i]) is not { } shape) { items.Add(null); described.Append("null\n"); continue; }
                var type = Authoring.CanonicalType(Aligned(types, path, i)?.ToString());
                var name = Aligned(names, path, i)?.ToString();
                var storey = Storey(Aligned(storeys, path, i));
                items.Add((shape, type, name, storey));
                described.Append(Authoring.Fingerprint(shape)).Append('\t').Append(type).Append('\t').Append(name ?? "\0").Append('\t').Append(storey).Append('\n');
            }
        }
        if (items.Count == 0) throw new ArgumentException("Provide geometry for at least one element.");
        var key = new RequestKey(session, described.ToString(), encoding, Convert.ToHexString(seed), units);
        Compute(key, () => items.Select(item => item is { } s ? new CreateSlot(s.Geometry.Duplicate(), s.Type, s.Name, s.Storey) : null).ToArray(),
            (slots, token, report) =>
            {
                try { return Create(session, slots, encoding, units, seed, token, report); }
                finally { foreach (var slot in slots) slot?.Geometry.Dispose(); }
            }, outcome =>
        {
            PublishModel(data, outcome, 3);
            data.SetDataTree(1, ElementTree.Aligned(paths, outcome.Elements.Select(e => e?.Duplicate() as ElementGoo)));
            data.SetDataTree(2, ElementTree.Aligned(paths, outcome.Status.Select(s => new GH_String(s))));
            var created = outcome.Elements.Count(e => e is not null);
            var fallbacks = outcome.Status.Count(s => s.Contains("fallback", StringComparison.Ordinal));
            var refused = outcome.Status.Count(s => s.StartsWith("refused", StringComparison.Ordinal));
            if (fallbacks > 0) AddRuntimeMessage(GH_RuntimeMessageLevel.Remark, $"{ModelText.Count(fallbacks, "Brep")} fell back to meshes. Status says why.");
            Message = $"{created:N0} created" + (fallbacks > 0 ? $" · {fallbacks:N0} meshed" : "") + (refused > 0 ? $" · {refused:N0} refused" : "");
        });
    }

    internal static AuthoredModel Create(ModelSession session, IReadOnlyList<CreateSlot?> slots, AuthoringEncoding encoding,
        global::Rhino.UnitSystem units, byte[] seed, CancellationToken token, Action<string>? report = null)
    {
        var (bytes, (guids, status, warnings)) = session.Author((copy, cancellation) =>
            Authoring.CreateElements(session, copy, slots, encoding, units, seed, cancellation, report), token, report);
        var created = guids.Count(g => g is not null);
        var summary = $"Created {created.ToString("N0", CultureInfo.InvariantCulture)} of {ModelText.Count(slots.Count, "item")} (encoding {encoding}, document units {units}):\n{Counts(status)}";
        return Finish(bytes, session.DerivedLabel(ModelText.Count(created, "element")), guids, status, summary, warnings, seed, token, report);
    }

    protected override void AppendAdditionalComponentMenuItems(ToolStripDropDown menu)
    {
        base.AppendAdditionalComponentMenuItems(menu);
        Menu_AppendSeparator(menu);
        var unwired = Params.Input[2].SourceCount == 0;
        var types = Menu_AppendItem(menu, "Type");
        var exact = Authoring.TypePresets.Where(Authoring.HasExactBodies).ToArray();
        foreach (var type in exact) Menu_AppendItem(types.DropDown, type, (_, _) => SetPreset(2, new GH_String(type), "Type"), unwired);
        types.DropDown.Items.Add(new ToolStripSeparator());
        foreach (var type in Authoring.TypePresets.Except(exact)) Menu_AppendItem(types.DropDown, type + " (mesh body)", (_, _) => SetPreset(2, new GH_String(type), "Type"), unwired);
        var encodings = Menu_AppendItem(menu, "Encoding");
        foreach (var (value, label, tip) in new[]
        {
            (AuthoringEncoding.Auto, "Auto", "Faceted B-reps where every face is planar, else meshes; Geometry and the viewer draw both."),
            (AuthoringEncoding.Advanced, "Advanced B-rep", "Exact B-reps, curved faces included. Geometry, IFC Preview and the viewer do not draw them yet."),
            (AuthoringEncoding.Faceted, "Faceted B-rep", "Planar-faced B-reps; a curved Brep falls back to a mesh."),
            (AuthoringEncoding.Mesh, "Mesh", "Triangle meshes for every item."),
        })
            Menu_AppendItem(encodings.DropDown, label, (_, _) => Encoding = value, true, encoding == value).ToolTipText = tip;
    }

    public override bool Write(GH_IWriter writer)
    {
        writer.SetInt32("Encoding", (int)encoding);
        return base.Write(writer);
    }

    public override bool Read(GH_IReader reader)
    {
        encoding = ReadEnum(reader, "Encoding", AuthoringEncoding.Auto);
        return base.Read(reader);
    }
}
