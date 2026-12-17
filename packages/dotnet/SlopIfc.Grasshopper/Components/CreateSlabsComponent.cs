using System.Globalization;
using Grasshopper.Kernel;
using Grasshopper.Kernel.Types;
using Rhino.Geometry;
using SlopIfc.Grasshopper.Services;
using SlopIfc.Grasshopper.Types;

namespace SlopIfc.Grasshopper.Components;

/// <summary>One slab outline: its curve (a private copy on the worker), tree path and per-item values (lengths in metres).</summary>
public sealed record SlabSlot(Curve Outline, string Path, StoreyChoice Storey, double Thickness, double BaseZ, string Name);

/// <summary>A void: its curve (a private copy on the worker) and the outline path it matches (or null: any outline).</summary>
public sealed record VoidSlot(Curve Curve, string? Path);

/// <summary>IfcSlabs extruded from closed planar outlines, with voids.</summary>
public sealed class CreateSlabsComponent : BimComponent
{
    public CreateSlabsComponent() : base("Create Slabs", "IFC Slabs",
        "Create IfcSlabs from closed planar outlines in the background, with optional voids. Lengths use Rhino document units. The result is a new model; the input never changes.") { }
    public override Guid ComponentGuid => new("c9b3f6e1-2a47-4d85-b0c2-e7a5d81f3640");
    public override IEnumerable<string> Keywords => ["ifc", "slopifc", "slab", "floor", "bim", "author", "outline"];

    protected override void RegisterInputParams(GH_InputParamManager p)
    {
        AddModelInput(p, "A model from New IFC, Open IFC, Apply Edits or another authoring component.");
        p.AddCurveParameter("Outlines", "Outlines", "Closed, planar, horizontal outlines in Rhino document units and model coordinates, one slab each. Curved outlines are approximated by straight edges; tilted outlines are refused. Curve Z is ignored: Base Z sets the height.", GH_ParamAccess.tree);
        p.AddCurveParameter("Voids", "Voids", "Optional closed planar holes. A Voids branch with an outline's path cuts that branch's outlines; otherwise each void cuts the outline that encloses it. A void whose edges cross or touch its outline's is left out with a warning.", GH_ParamAccess.tree);
        Optional(p);
        AddStoreyInput(p);
        p.AddNumberParameter("Thickness", "Thickness", "Slab thickness per outline, " + DocumentUnits + ". Unconnected: 0.25 m.", GH_ParamAccess.tree);
        Optional(p);
        p.AddNumberParameter("Base Z", "Base Z", "Slab underside above its storey, " + DocumentUnits + "; the slab extrudes up from it. Unconnected: 0.", GH_ParamAccess.tree);
        Optional(p);
        p.AddTextParameter("Name", "Name", "Optional. Slab name per outline. Unconnected: Slab.", GH_ParamAccess.tree);
        Optional(p);
    }

    protected override void RegisterOutputParams(GH_OutputParamManager p)
    {
        p.AddParameter(new ModelParameter(), "Model", "Model", "A new model with the slabs.", GH_ParamAccess.item);
        p.AddParameter(new ElementParameter(), "Slabs", "Slabs", "The created IfcSlabs, one per outline; null where one was refused.", GH_ParamAccess.list);
        p.AddTextParameter("Summary", "Summary", "Slabs, voids, refusals, units and the seed.", GH_ParamAccess.item);
    }

    protected override void Solve(IGH_DataAccess data)
    {
        data.GetDataTree<GH_Curve>(1, out var outlines);
        data.GetDataTree<GH_Curve>(2, out var voids);
        data.GetDataTree<IGH_Goo>(3, out var storeys);
        data.GetDataTree<GH_Number>(4, out var thickness);
        data.GetDataTree<GH_Number>(5, out var baseZ);
        data.GetDataTree<GH_String>(6, out var names);
        SolveBim(data, "create-slabs", "slab", metres =>
        {
            var items = CurveItems(outlines);
            if (items.Count == 0) throw new ArgumentException("Provide at least one outline.");
            var described = new System.Text.StringBuilder();
            var slabs = items.Select(item =>
            {
                var slot = new SlabSlot(item.Curve, item.Path.ToString(), Storey(Aligned(storeys, item.Path, item.Index)), Metres(thickness, item.Path, item.Index, 0.25, metres),
                    Metres(baseZ, item.Path, item.Index, 0, metres), Text(names, item.Path, item.Index, "Slab"));
                if (!(slot.Thickness > 0)) throw new ArgumentException("Thickness must be positive.");
                described.Append(Key(item, slot.Storey, slot.Thickness, slot.BaseZ, slot.Name));
                return slot;
            }).ToArray();
            var paths = slabs.Select(s => s.Path).ToHashSet();
            var holes = CurveItems(voids).Select(hole =>
            {
                described.Append("void\t").Append(Key(hole));
                return new VoidSlot(hole.Curve, paths.Contains(hole.Path.ToString()) ? hole.Path.ToString() : null);
            }).ToArray();
            return ((slabs, holes), described.ToString());
        }, input => (input.slabs.Select(s => s with { Outline = s.Outline.DuplicateCurve() }).ToArray(), input.holes.Select(h => h with { Curve = h.Curve.DuplicateCurve() }).ToArray()),
            input => input.slabs.Select(s => s.Outline).Concat(input.holes.Select(h => h.Curve)), (run, input, warnings) => Create(run, input.slabs, input.holes, warnings));
    }

    private static BimOutcome Create(BimRun run, SlabSlot[] slots, VoidSlot[] voids, List<string> warnings)
    {
        var tolerance = run.Settings.Tolerance;
        var polygons = slots.Select(s => BimCurves.Polygon(s.Outline, tolerance)).ToArray();
        var holes = slots.Select(_ => new List<Point3d[]>()).ToArray();
        for (var v = 0; v < voids.Length; v++)
        {
            var (hole, note, problem) = BimCurves.Polygon(voids[v].Curve, tolerance);
            if (hole is null) { warnings.Add($"Void {v}: {problem}; it was left out."); continue; }
            if (note is not null) warnings.Add($"Void {v}: {note}.");
            // Corners inside are not enough for a concave outline: the void's edges must not cross it either.
            var enclosing = Enumerable.Range(0, slots.Length).Where(k => polygons[k].Points is { } outline &&
                (voids[v].Path is null || voids[v].Path == slots[k].Path) && hole.All(p => BimCurves.Contains(outline, p))).ToArray();
            var host = enclosing.Where(k => !BimCurves.EdgesMeet(polygons[k].Points!, hole, tolerance)).DefaultIfEmpty(-1).First();
            if (host >= 0) holes[host].Add(hole);
            else if (enclosing.Length > 0) warnings.Add($"Void {v} crosses or touches the edge of outline {enclosing[0]}; it was left out.");
            else warnings.Add($"Void {v} lies inside no outline; it was left out.");
        }
        var guids = new string?[slots.Length];
        var status = new string[slots.Length];
        for (var i = 0; i < slots.Length; i++)
        {
            run.Progress("Creating slabs", i, slots.Length);
            var slot = slots[i];
            var (outline, note, problem) = polygons[i];
            if (outline is null) { status[i] = Refuse(warnings, $"Outline {i}", problem!); continue; }
            if (note is not null) warnings.Add($"Outline {i}: {note}.");
            var (storey, toLocal) = run.Storey(slot.Storey);
            try
            {
                var id = run.Copy.CreateSlab(storey, outline.Select(p => run.Plan(p, toLocal)).ToArray(), run.Length(slot.Thickness), slot.Name, run.Length(slot.BaseZ),
                    holes[i].Select(h => (IReadOnlyList<IfcPlanPoint>)h.Select(p => run.Plan(p, toLocal)).ToArray()).ToArray(),
                    run.Entropy("create_slab", i.ToString(CultureInfo.InvariantCulture)), cancellationToken: run.Token).Id();
                guids[i] = run.GlobalId(id);
                status[i] = holes[i].Count == 0 ? "created" : $"created ({ModelText.Count(holes[i].Count, "void")})";
            }
            catch (Exception error) when (Refusable(error))
            {
                status[i] = Refuse(warnings, $"Outline {i}", Problem(error));
            }
        }
        var created = guids.Count(g => g is not null);
        var cut = Enumerable.Range(0, slots.Length).Where(i => guids[i] is not null).Sum(i => holes[i].Count);
        return new(guids, status, created, $"Created {created.ToString("N0", CultureInfo.InvariantCulture)} of {ModelText.Count(slots.Length, "slab")} with {ModelText.Count(cut, "void")}");
    }
}
