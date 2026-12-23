using System.Globalization;
using Grasshopper.Kernel;
using Grasshopper.Kernel.Data;
using Grasshopper.Kernel.Types;
using SlopIfc.Grasshopper.Services;
using SlopIfc.Grasshopper.Types;

namespace SlopIfc.Grasshopper.Components;

/// <summary>One opening: its host wall's GlobalId (null when none was given), door or window, and its sizes in metres.</summary>
public sealed record OpeningSlot(string? Wall, bool Door, double Offset, double Width, double Height, double Sill, string Name);

/// <summary>Doors and windows hosted in authored walls, each filling a new opening that voids the wall.</summary>
public sealed class PlaceOpeningsComponent : BimComponent
{
    public PlaceOpeningsComponent() : base("Place Openings", "IFC Openings",
        "Place doors and windows in authored walls in the background: each fills a new opening that cuts its wall. Lengths use Rhino document units. One opening per Offset item; the other inputs match it by tree path, as in Create Walls. The result is a new model; the input never changes.") { }
    public override Guid ComponentGuid => new("71c0e9a3-5d28-4b6f-a14e-8f3b2d6c9e05");
    public override IEnumerable<string> Keywords => ["ifc", "slopifc", "door", "window", "opening", "bim", "author", "hosted"];

    protected override void RegisterInputParams(GH_InputParamManager p)
    {
        AddModelInput(p, "A model holding the walls, such as Create Walls' Model.");
        p.AddParameter(new ElementParameter(), "Walls", "Walls", "Host walls (IfcWall made by Create Walls), found in Model by GlobalId, matched to Offset by path and index (the last item repeats, so one wall can take several openings).", GH_ParamAccess.tree);
        p.AddTextParameter("Kind", "Kind", "Door or Window, per opening.", GH_ParamAccess.tree, "Window");
        p.AddNumberParameter("Offset", "Offset", "Distance along the wall from its start to the opening's near side, " + DocumentUnits + ". One opening per item.", GH_ParamAccess.tree);
        p.AddNumberParameter("Width", "Width", "Opening width, " + DocumentUnits + ". Unconnected: 0.9 m for doors, 1.2 m for windows.", GH_ParamAccess.tree);
        Optional(p);
        p.AddNumberParameter("Height", "Height", "Opening height, " + DocumentUnits + ". Unconnected: 2.1 m for doors, 1.2 m for windows.", GH_ParamAccess.tree);
        Optional(p);
        p.AddNumberParameter("Sill", "Sill", "Height of the opening's bottom above the wall base, " + DocumentUnits + ". Wired values apply to doors and windows alike (set a door's Sill to 0 explicitly). Unconnected: 0 for doors, 0.9 m for windows.", GH_ParamAccess.tree);
        Optional(p);
        p.AddTextParameter("Name", "Name", "Optional. Door or window name. Unconnected: Door or Window.", GH_ParamAccess.tree);
        Optional(p);
    }

    protected override void RegisterOutputParams(GH_OutputParamManager p)
    {
        p.AddParameter(new ModelParameter(), "Model", "Model", "A new model with the doors, windows and their openings.", GH_ParamAccess.item);
        p.AddParameter(new ElementParameter(), "Elements", "Elements", "The placed IfcDoors and IfcWindows, one per opening; null where one was refused.", GH_ParamAccess.list);
        p.AddParameter(new ElementParameter(), "Openings", "Openings", "The IfcOpeningElements, aligned with Elements.", GH_ParamAccess.list);
        p.AddTextParameter("Summary", "Summary", "Placed and refused openings, units and the seed.", GH_ParamAccess.item);
    }

    protected override void Solve(IGH_DataAccess data)
    {
        data.GetDataTree<ElementGoo>(1, out var walls);
        data.GetDataTree<GH_String>(2, out var kinds);
        data.GetDataTree<GH_Number>(3, out var offsets);
        data.GetDataTree<GH_Number>(4, out var widths);
        data.GetDataTree<GH_Number>(5, out var heights);
        data.GetDataTree<GH_Number>(6, out var sills);
        data.GetDataTree<GH_String>(7, out var names);
        if (!walls.AllData(true).Any()) throw new ArgumentException("Provide at least one wall.");
        if (!offsets.AllData(true).Any()) throw new ArgumentException("Provide an Offset along the wall.");
        SolveBim(data, "place-openings", "opening", metres =>
        {
            var slots = new List<OpeningSlot>();
            var described = new System.Text.StringBuilder();
            for (var b = 0; b < offsets.PathCount; b++)
                for (var i = 0; i < offsets.Branches[b].Count; i++)
                {
                    if (offsets.Branches[b][i] is not { } offset) continue;
                    var path = offsets.Paths[b];
                    var wall = Aligned(walls, path, i);
                    if (wall is not null && (!wall.IsValid || wall.Value.GlobalId is not { Length: > 0 })) throw new ArgumentException($"Wall {wall} is not a live element with a GlobalId.");
                    var kind = Aligned(kinds, path, i)?.Value?.Trim().ToLowerInvariant() ?? "window";
                    var door = kind switch { "door" or "ifcdoor" => true, "window" or "ifcwindow" => false, _ => throw new ArgumentException($"Kind must be Door or Window, not '{kind}'.") };
                    double Length(GH_Structure<GH_Number> values, double doorDefault, double windowDefault) => Metres(values, path, i, door ? doorDefault : windowDefault, metres);
                    var slot = new OpeningSlot(wall?.Value.GlobalId, door, offset.Value * metres, Length(widths, 0.9, 1.2), Length(heights, 2.1, 1.2), Length(sills, 0, 0.9),
                        Text(names, path, i, door ? "Door" : "Window"));
                    if (!(slot.Width > 0) || !(slot.Height > 0)) throw new ArgumentException("Width and Height must be positive.");
                    if (slot.Offset < 0 || slot.Sill < 0) throw new ArgumentException("Offset and Sill cannot be negative.");
                    slots.Add(slot);
                    described.Append(string.Create(CultureInfo.InvariantCulture, $"{slot.Wall}\t{slot.Door}\t{slot.Offset:R}\t{slot.Width:R}\t{slot.Height:R}\t{slot.Sill:R}\t{slot.Name}\n"));
                }
            return (slots.ToArray(), described.ToString());
        }, slots => slots, _ => [], Place);
    }

    /// <summary>The doors and windows, then their openings, each aligned with Status.</summary>
    private static BimOutcome Place(BimRun run, OpeningSlot[] slots, List<string> warnings)
    {
        var fills = new string?[slots.Length];
        var openings = new string?[slots.Length];
        var status = new string[slots.Length];
        for (var i = 0; i < slots.Length; i++)
        {
            run.Progress("Placing openings", i, slots.Length);
            var slot = slots[i];
            var what = slot.Door ? "door" : "window";
            if (slot.Wall is null || run.Copy.FindByGuid(slot.Wall) is not { } wall || !wall.IsA("IfcWall"))
            {
                status[i] = Refuse(warnings, $"Opening {i}", slot.Wall is null ? "no host wall" : $"wall {slot.Wall} is not an IfcWall of this model");
                continue;
            }
            try
            {
                var (offset, sill, width, height) = (run.Length(slot.Offset), run.Length(slot.Sill), run.Length(slot.Width), run.Length(slot.Height));
                var (frameWidth, frameDepth) = (run.Length(0.05), run.Length(0.08));
                var entropy = run.Entropy(slot.Door ? "place_hosted_door" : "place_hosted_window", i.ToString(CultureInfo.InvariantCulture));
                var result = slot.Door
                    ? run.Copy.PlaceHostedDoor(wall.ExpressId, offset, width, height, slot.Name, sill, frameWidth, frameDepth, entropy, cancellationToken: run.Token)
                    : run.Copy.PlaceHostedWindow(wall.ExpressId, offset, sill, width, height, slot.Name, frameWidth, frameDepth, entropy, cancellationToken: run.Token);
                fills[i] = run.GlobalId(result.Id(slot.Door ? "door_id" : "window_id"));
                openings[i] = run.GlobalId(result.Id("opening_id"));
                status[i] = what;
            }
            catch (Exception problem) when (Refusable(problem))
            {
                status[i] = Refuse(warnings, $"Opening {i} ({what})", Problem(problem));
            }
        }
        var placed = fills.Count(g => g is not null);
        return new([.. fills, .. openings], status, placed, $"Placed {placed.ToString("N0", CultureInfo.InvariantCulture)} of {ModelText.Count(slots.Length, "opening")}");
    }
}
