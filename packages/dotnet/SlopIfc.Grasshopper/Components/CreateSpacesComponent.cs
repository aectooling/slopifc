using System.Globalization;
using Grasshopper.Kernel;
using Grasshopper.Kernel.Types;
using Rhino.Geometry;
using SlopIfc.Grasshopper.Services;
using SlopIfc.Grasshopper.Types;

namespace SlopIfc.Grasshopper.Components;

/// <summary>One space outline: its curve (a private copy on the worker) and per-item values (lengths in metres).</summary>
public sealed record SpaceSlot(Curve Outline, StoreyChoice Storey, double Height, double BaseZ, string Name, string? LongName);

/// <summary>IfcSpaces (rooms) extruded from closed planar outlines and aggregated by their storey.</summary>
public sealed class CreateSpacesComponent : BimComponent
{
    public CreateSpacesComponent() : base("Create Spaces", "IFC Spaces",
        "Create IfcSpaces (rooms) from closed planar outlines in the background, aggregated by their storey. Lengths use Rhino document units. The result is a new model; the input never changes.") { }
    public override Guid ComponentGuid => new("2f8a5c07-b913-4e6d-8a4f-0c6e3b9d7a12");
    public override IEnumerable<string> Keywords => ["ifc", "slopifc", "space", "room", "zone", "bim", "author", "outline"];

    protected override void RegisterInputParams(GH_InputParamManager p)
    {
        AddModelInput(p, "A model from New IFC, Open IFC, Apply Edits or another authoring component.");
        p.AddCurveParameter("Outlines", "Outlines", "Closed, planar, horizontal room outlines in Rhino document units and model coordinates, one space each. Curved outlines are approximated by straight edges; tilted outlines are refused. Curve Z is ignored: Base Z sets the height.", GH_ParamAccess.tree);
        AddStoreyInput(p);
        p.AddNumberParameter("Height", "Height", "Space height per outline, " + DocumentUnits + ". Unconnected: 3 m.", GH_ParamAccess.tree);
        Optional(p);
        p.AddNumberParameter("Base Z", "Base Z", "Space floor above its storey, " + DocumentUnits + ". Unconnected: 0.", GH_ParamAccess.tree);
        Optional(p);
        p.AddTextParameter("Name", "Name", "Optional. Space name (often the room number) per outline. Unconnected: Space.", GH_ParamAccess.tree);
        Optional(p);
        p.AddTextParameter("Long name", "Long name", "Optional. Descriptive name per outline, such as Kitchen.", GH_ParamAccess.tree);
        Optional(p);
    }

    protected override void RegisterOutputParams(GH_OutputParamManager p)
    {
        p.AddParameter(new ModelParameter(), "Model", "Model", "A new model with the spaces.", GH_ParamAccess.item);
        p.AddParameter(new ElementParameter(), "Spaces", "Spaces", "The created IfcSpaces, one per outline; null where one was refused.", GH_ParamAccess.list);
        p.AddTextParameter("Summary", "Summary", "Spaces, refusals, units and the seed.", GH_ParamAccess.item);
    }

    protected override void Solve(IGH_DataAccess data)
    {
        data.GetDataTree<IGH_Goo>(2, out var storeys);
        data.GetDataTree<GH_Number>(3, out var height);
        data.GetDataTree<GH_Number>(4, out var baseZ);
        data.GetDataTree<GH_String>(5, out var names);
        data.GetDataTree<GH_String>(6, out var longNames);
        SolveCurves(data, "create-spaces", "space", "Provide at least one outline.", (item, metres) =>
        {
            var slot = new SpaceSlot(item.Curve, Storey(Aligned(storeys, item.Path, item.Index)), Metres(height, item.Path, item.Index, 3.0, metres),
                Metres(baseZ, item.Path, item.Index, 0, metres), Text(names, item.Path, item.Index, "Space"),
                Aligned(longNames, item.Path, item.Index)?.Value is { Length: > 0 } longName ? longName : null);
            if (!(slot.Height > 0)) throw new ArgumentException("Height must be positive.");
            return (slot, Key(item, slot.Storey, slot.Height, slot.BaseZ, slot.Name, slot.LongName));
        }, s => s with { Outline = s.Outline.DuplicateCurve() }, s => s.Outline, Create);
    }

    private static BimOutcome Create(BimRun run, IReadOnlyList<SpaceSlot> slots, List<string> warnings)
    {
        var guids = new string?[slots.Count];
        var status = new string[slots.Count];
        for (var i = 0; i < slots.Count; i++)
        {
            run.Progress("Creating spaces", i, slots.Count);
            var slot = slots[i];
            var (outline, note, problem) = BimCurves.Polygon(slot.Outline, run.Settings.Tolerance);
            if (outline is null) { status[i] = Refuse(warnings, $"Outline {i}", problem!); continue; }
            if (note is not null) warnings.Add($"Outline {i}: {note}.");
            var (storey, toLocal) = run.Storey(slot.Storey);
            try
            {
                var id = run.Copy.CreateSpace(storey, outline.Select(p => run.Plan(p, toLocal)).ToArray(), run.Length(slot.Height), slot.Name, slot.LongName,
                    run.Length(slot.BaseZ), run.Entropy("create_space", i.ToString(CultureInfo.InvariantCulture)), cancellationToken: run.Token).Id();
                guids[i] = run.GlobalId(id);
                status[i] = "created";
            }
            catch (Exception error) when (Refusable(error))
            {
                status[i] = Refuse(warnings, $"Outline {i}", Problem(error));
            }
        }
        var created = guids.Count(g => g is not null);
        return new(guids, status, created, $"Created {created.ToString("N0", CultureInfo.InvariantCulture)} of {ModelText.Count(slots.Count, "space")}");
    }
}
