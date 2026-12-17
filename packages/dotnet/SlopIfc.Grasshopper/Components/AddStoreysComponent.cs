using System.Globalization;
using Grasshopper.Kernel;
using SlopIfc.Grasshopper.Services;
using SlopIfc.Grasshopper.Types;

namespace SlopIfc.Grasshopper.Components;

/// <summary>Adds storeys to the first building of any model, giving a new model.</summary>
public sealed class AddStoreysComponent : AuthoringComponent
{
    public AddStoreysComponent() : base("Add Storeys", "IFC Storeys",
        "Add storeys to a model's building in the background. Elevations use Rhino document units. The result is a new model; the input never changes.", CreateGroup) { }
    public override Guid ComponentGuid => new("8e3b6d21-4c7a-4f09-a2d5-1b9e6c3f7a48");

    protected override void RegisterInputParams(GH_InputParamManager p)
    {
        AddModelInput(p, "A model from New IFC, Open IFC, Apply Edits or another authoring component.");
        p.AddTextParameter("Names", "Names", "Storey names.", GH_ParamAccess.tree);
        p.AddNumberParameter("Elevations", "Elevations", "One elevation per storey, in Rhino document units, relative to the building.", GH_ParamAccess.tree);
    }

    protected override void RegisterOutputParams(GH_OutputParamManager p)
    {
        p.AddParameter(new ModelParameter(), "Model", "Model", "The model with the new storeys.", GH_ParamAccess.item);
        p.AddParameter(new ElementParameter(), "Storeys", "Storeys", "The added storeys, in input order.", GH_ParamAccess.list);
        p.AddTextParameter("Summary", "Summary", "The added storeys, the building and the seed.", GH_ParamAccess.item);
    }

    private readonly record struct RequestKey(ModelSession Model, string Names, string Elevations, string Seed, global::Rhino.UnitSystem Units);

    protected override void Solve(IGH_DataAccess data)
    {
        var session = Model(data, 0);
        var names = Texts(data, 1).Select(s => s ?? "").ToList();
        if (names.Count == 0) throw new ArgumentException("Provide at least one storey name.");
        if (names.Any(s => s.Trim().Length == 0)) throw new ArgumentException("Storey names cannot be empty.");
        var elevations = Numbers(data, 2);
        if (elevations.Count != names.Count)
            throw new ArgumentException($"Provide one elevation per storey ({names.Count} names, {elevations.Count} elevations).");
        var units = Authoring.DocumentUnits();
        var seed = Seed();
        var key = new RequestKey(session, string.Join("\n", names),
            string.Join(",", elevations.Select(e => e.ToString("R", CultureInfo.InvariantCulture))), Convert.ToHexString(seed), units);
        Compute(key, (token, report) => Add(session, names, elevations, units, seed, token, report), outcome =>
        {
            PublishModel(data, outcome, 2);
            data.SetDataList(1, outcome.Elements.Select(e => e?.Duplicate()));
            Message = "+" + ModelText.Count(names.Count, "storey");
        });
    }

    internal static AuthoredModel Add(ModelSession session, IReadOnlyList<string> names, IReadOnlyList<double> elevations,
        global::Rhino.UnitSystem units, byte[] seed, CancellationToken token, Action<string>? report = null)
    {
        var (bytes, (guids, building, unit, note)) = session.Author((copy, cancellation) =>
        {
            var building = Authoring.Building(copy);
            var placed = Authoring.EnsurePlacement(copy, building, cancellation);
            var metres = session.ProjectUnitMetres(copy, cancellation);
            var toModel = Authoring.Metres(units) / metres;
            report?.Invoke($"Adding {names.Count} storeys");
            var rows = names.Select((name, i) => new IfcStorey(name, elevations[i] * toModel)).ToArray();
            var entropy = Authoring.Entropy(seed, "add-storeys\n" + session.ContentKey, names.Count + 1);
            var ids = copy.AddStoreys(building, rows, Authoring.OwnerHistory(copy), entropy, cancellationToken: cancellation).CreatedIds!.RowIds;
            return (ids.Select(id => Authoring.GlobalId(copy, id)).ToArray(), building, metres, placed);
        }, token, report);
        var summary = $"Added {ModelText.Count(names.Count, "storey")} to building #{building}:\n" +
            string.Join("\n", names.Select((n, i) => $"  {n} @ {elevations[i].ToString("0.###", CultureInfo.InvariantCulture)} ({units})")) +
            $"\nProject length unit: {unit.ToString("G6", CultureInfo.InvariantCulture)} m";
        return Finish(bytes, session.DerivedLabel(ModelText.Count(names.Count, "storey")), guids, [], summary, note is null ? [] : [note], seed, token, report);
    }
}
