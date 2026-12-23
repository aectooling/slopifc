using System.Globalization;
using Grasshopper.Kernel;
using Grasshopper.Kernel.Types;
using Rhino;
using Rhino.Geometry;
using SlopIfc.Grasshopper.Services;
using SlopIfc.Grasshopper.Types;

namespace SlopIfc.Grasshopper.Components;

/// <summary>One roof curve (a private copy on the worker) and its per-item values (lengths in metres, pitch in radians).</summary>
public sealed record RoofSlot(Curve Curve, StoreyChoice Storey, double EaveZ, double Thickness, double Pitch, double Span, string Name);

/// <summary>Flat, mono-pitched and gable IfcRoofs.</summary>
public sealed class CreateRoofComponent : BimComponent
{
    public CreateRoofComponent() : base("Create Roof", "IFC Roof",
        "Create IfcRoofs in the background: flat or mono-pitched from closed planar outlines, or a two-slab gable roof along a straight ridge line with a Span. Lengths use Rhino document units; Pitch is in degrees. The result is a new model; the input never changes.") { }
    public override Guid ComponentGuid => new("d06b4e82-9f35-4a1c-bc7e-3a9f5e2d8b14");
    public override IEnumerable<string> Keywords => ["ifc", "slopifc", "roof", "gable", "pitch", "bim", "author"];

    protected override void RegisterInputParams(GH_InputParamManager p)
    {
        AddModelInput(p, "A model from New IFC, Open IFC, Apply Edits or another authoring component.");
        p.AddCurveParameter("Outlines", "Outlines", "Per roof: a closed, planar, horizontal outline (flat or mono-pitched roof; tilted outlines are refused), or an open straight ridge line with Span above 0 (gable roof). Rhino document units and model coordinates; curve Z is ignored.", GH_ParamAccess.tree);
        AddStoreyInput(p);
        p.AddNumberParameter("Eave Z", "Eave Z", "Eave height above the storey, " + DocumentUnits + ". Unconnected: 3 m.", GH_ParamAccess.tree);
        Optional(p);
        p.AddNumberParameter("Thickness", "Thickness", "Roof thickness, " + DocumentUnits + ". Unconnected: 0.25 m.", GH_ParamAccess.tree);
        Optional(p);
        p.AddNumberParameter("Pitch", "Pitch", "Roof pitch in degrees, 0 to 75. 0 is flat; a mono-pitched roof rises along +X of its storey; a gable roof needs a pitch above 0.", GH_ParamAccess.tree, 0.0);
        p.AddNumberParameter("Span", "Span", "Gable roofs only: the full width across the ridge, " + DocumentUnits + ". Above 0 with an open ridge line makes a gable roof.", GH_ParamAccess.tree, 0.0);
        p.AddTextParameter("Name", "Name", "Optional. Roof name per curve. Unconnected: Roof.", GH_ParamAccess.tree);
        Optional(p);
    }

    protected override void RegisterOutputParams(GH_OutputParamManager p)
    {
        p.AddParameter(new ModelParameter(), "Model", "Model", "A new model with the roofs.", GH_ParamAccess.item);
        p.AddParameter(new ElementParameter(), "Roofs", "Roofs", "The created IfcRoofs, one per curve; null where one was refused.", GH_ParamAccess.list);
        p.AddTextParameter("Summary", "Summary", "Roofs by kind, refusals, units and the seed.", GH_ParamAccess.item);
    }

    protected override void Solve(IGH_DataAccess data)
    {
        data.GetDataTree<IGH_Goo>(2, out var storeys);
        data.GetDataTree<GH_Number>(3, out var eave);
        data.GetDataTree<GH_Number>(4, out var thickness);
        data.GetDataTree<GH_Number>(5, out var pitch);
        data.GetDataTree<GH_Number>(6, out var span);
        data.GetDataTree<GH_String>(7, out var names);
        SolveCurves(data, "create-roof", "roof", "Provide at least one outline or ridge line.", (item, metres) =>
        {
            var degrees = Aligned(pitch, item.Path, item.Index)?.Value ?? 0;
            var slot = new RoofSlot(item.Curve, Storey(Aligned(storeys, item.Path, item.Index)), Metres(eave, item.Path, item.Index, 3.0, metres),
                Metres(thickness, item.Path, item.Index, 0.25, metres), Math.PI * degrees / 180.0, Metres(span, item.Path, item.Index, 0, metres),
                Text(names, item.Path, item.Index, "Roof"));
            if (!(slot.Thickness > 0)) throw new ArgumentException("Thickness must be positive.");
            if (!(degrees >= 0 && degrees <= MaxPitchDegrees)) throw new ArgumentException($"Pitch must be from 0 to {MaxPitchDegrees} degrees.");
            if (slot.Span < 0) throw new ArgumentException("Span cannot be negative.");
            return (slot, Key(item, slot.Storey, slot.EaveZ, slot.Thickness, slot.Pitch, slot.Span, slot.Name));
        }, s => s with { Curve = s.Curve.DuplicateCurve() }, s => s.Curve, Create);
    }

    /// <summary>The steepest pitch the native roof commands accept (bim_shell.zig max_pitch).</summary>
    internal const double MaxPitchDegrees = 75;

    private static BimOutcome Create(BimRun run, IReadOnlyList<RoofSlot> slots, List<string> warnings)
    {
        var tolerance = run.Settings.Tolerance;
        var guids = new string?[slots.Count];
        var status = new string[slots.Count];
        for (var i = 0; i < slots.Count; i++)
        {
            run.Progress("Creating roofs", i, slots.Count);
            var slot = slots[i];
            var item = $"Roof {i}";
            var key = i.ToString(CultureInfo.InvariantCulture);
            // A storey that cannot be resolved fails the solve, as in the other BIM components.
            var (storey, toLocal) = run.Storey(slot.Storey);
            try
            {
                if (!slot.Curve.IsClosed)
                {
                    if (slot.Span <= 0) { status[i] = Refuse(warnings, item, "an open curve is a gable ridge line and needs a Span above 0"); continue; }
                    if (!slot.Curve.IsLinear(tolerance)) { status[i] = Refuse(warnings, item, "a gable ridge must be one straight line"); continue; }
                    if (slot.Pitch <= 0) { status[i] = Refuse(warnings, item, "a gable roof needs a Pitch above 0"); continue; }
                    var gable = run.Copy.CreateGableRoof(storey, run.Plan(slot.Curve.PointAtStart, toLocal), run.Plan(slot.Curve.PointAtEnd, toLocal),
                        run.Length(slot.Span), run.Length(slot.EaveZ), run.Length(slot.Thickness), slot.Pitch, slot.Name,
                        run.Entropy("create_gable_roof", key), cancellationToken: run.Token);
                    guids[i] = run.GlobalId(gable.Id("roof_id"));
                    status[i] = "gable";
                }
                else
                {
                    var (outline, note, problem) = BimCurves.Polygon(slot.Curve, tolerance);
                    if (outline is null) { status[i] = Refuse(warnings, item, problem!); continue; }
                    if (note is not null) warnings.Add($"{item}: {note}.");
                    if (slot.Span > 0) warnings.Add($"{item}: Span applies to gable ridge lines only; the closed outline makes a {(slot.Pitch > 0 ? "mono-pitched" : "flat")} roof.");
                    var id = run.Copy.CreateRoof(storey, outline.Select(p => run.Plan(p, toLocal)).ToArray(), run.Length(slot.EaveZ), run.Length(slot.Thickness),
                        slot.Name, slot.Pitch, null, run.Entropy("create_roof", key), cancellationToken: run.Token).Id();
                    guids[i] = run.GlobalId(id);
                    status[i] = slot.Pitch > 0 ? "pitched" : "flat";
                }
            }
            catch (Exception error) when (Refusable(error))
            {
                status[i] = Refuse(warnings, item, Problem(error));
            }
        }
        var created = guids.Count(g => g is not null);
        return new(guids, status, created, $"Created {created.ToString("N0", CultureInfo.InvariantCulture)} of {ModelText.Count(slots.Count, "roof")}");
    }
}
