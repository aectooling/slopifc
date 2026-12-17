using System.Globalization;
using System.Text.Json;
using Grasshopper.Kernel;
using Grasshopper.Kernel.Types;
using SlopIfc.Grasshopper.Services;
using SlopIfc.Grasshopper.Types;

namespace SlopIfc.Grasshopper.Components;

/// <summary>One validation: the verdict, error and warning lines, the entity each error names, and a summary.</summary>
public sealed record ValidationOutcome(bool Valid, string[] Errors, string[] Warnings, ElementGoo?[] Elements, string Summary);

/// <summary>Schema validation of any model: opened, created or edited.</summary>
public sealed class ValidateIfcComponent : AsyncComponent<ValidationOutcome>
{
    // The validator's note that its schema metadata is incomplete: a coverage limit, not a model error.
    // Rows carry it as their code name; rule_id holds the rule a row is about, so it does not classify.
    private const string CoverageName = "unsupported_validation_feature";
    private const int CoverageCode = 110;
    // Run-control rows: the run stopped early, so its result is incomplete (not a model error).
    private static readonly HashSet<string> StopNames = new(StringComparer.Ordinal) { "cancelled", "work_budget_exhausted", "memory_limit_exceeded" };

    public ValidateIfcComponent() : base("Validate IFC", "IFC Validate",
        "Validate a model against its IFC schema in the background: opened, created and edited models alike (an edited model validates the content Write IFC would write).", ModelGroup, GH_Exposure.secondary) { }
    public override Guid ComponentGuid => new("7b04c3e8-2d5f-4a91-8e6b-c0f3a92d14e7");

    protected override void RegisterInputParams(GH_InputParamManager p)
    {
        p.AddParameter(new ModelParameter(), "Model", "Model", "Any model.", GH_ParamAccess.tree);
        p.AddIntegerParameter("Max diagnostics", "Max", "The most diagnostics to report.", GH_ParamAccess.tree, 500);
    }

    protected override void RegisterOutputParams(GH_OutputParamManager p)
    {
        p.AddBooleanParameter("Valid", "Valid", "True when validation found no errors and ran to the end. Schema coverage notes are warnings, not errors. A report truncated at Max still counts every error, so Valid stays true when the rows left out are not errors.", GH_ParamAccess.item);
        p.AddTextParameter("Errors", "Errors", "One line per error: entity, rule, attribute and message.", GH_ParamAccess.list);
        p.AddTextParameter("Warnings", "Warnings", "Warnings and coverage notes.", GH_ParamAccess.list);
        p.AddParameter(new ElementParameter(), "Elements", "Elements", "The entity each error names, aligned with Errors. Null for a model-level error.", GH_ParamAccess.list);
        p.AddTextParameter("Summary", "Summary", "Verdict, counts and the schema release.", GH_ParamAccess.item);
    }

    private readonly record struct RequestKey(ModelSession Model, uint Max);

    protected override void Solve(IGH_DataAccess data)
    {
        var model = Single<ModelGoo>(data, 0);
        if (!model.IsValid) throw new InvalidOperationException(model.IsValidWhyNot);
        var session = model.Value;
        var max = Single<GH_Integer>(data, 1).Value;
        if (max < 1) throw new ArgumentException("Max diagnostics must be at least 1.");
        Compute(new RequestKey(session, (uint)max), (token, report) =>
        {
            report("Validating");
            return Validate(session, (uint)max, token);
        }, outcome =>
        {
            data.SetData(0, outcome.Valid);
            data.SetDataList(1, outcome.Errors);
            data.SetDataList(2, outcome.Warnings);
            data.SetDataList(3, outcome.Elements.Select(e => e?.Duplicate()));
            data.SetData(4, outcome.Summary);
            if (!outcome.Valid && outcome.Errors.Length == 0)
                AddRuntimeMessage(GH_RuntimeMessageLevel.Warning, "Not valid, with no error listed. " + outcome.Summary.Split('\n')[0]);
            Message = outcome.Valid ? "Valid" : outcome.Errors.Length == 0 ? "Not valid" : ModelText.Count(outcome.Errors.Length, "error");
        });
    }

    internal static ValidationOutcome Validate(ModelSession session, uint max, CancellationToken token) =>
        FromReport(session.ValidateContent(max, token), session, max, token);

    /// <summary>Classifies a validator report's rows: errors, coverage notes and run stops.</summary>
    internal static ValidationOutcome FromReport(JsonElement report, ModelSession session, uint max, CancellationToken token)
    {
        var verdict = report.GetProperty("verdict").GetString() ?? "";
        var errors = new List<(string Line, string? Id)>();
        var warnings = new List<string>();
        var coverage = 0;
        var stopped = false;
        foreach (var diagnostic in report.GetProperty("diagnostics").EnumerateArray())
        {
            string? Field(string name) => diagnostic.TryGetProperty(name, out var value) && value.ValueKind == JsonValueKind.String ? value.GetString() : null;
            var name = Field("name") ?? "";
            var code = diagnostic.TryGetProperty("code", out var c) && c.ValueKind == JsonValueKind.Number && c.TryGetInt32(out var n) ? n : 0;
            var rule = Field("rule_id") ?? name;
            var id = Field("instance_id");
            var line = (id is null ? "" : "#" + id + " ") + rule + (Field("attribute_path") is { } path ? " " + path : "") + ": " + Field("message");
            if (name == CoverageName || code == CoverageCode) { coverage++; warnings.Add("coverage: " + line); }
            else if (StopNames.Contains(name)) { stopped = true; warnings.Add("incomplete: " + line); }
            else if (Field("severity") == "error") errors.Add((line, id));
            else warnings.Add(line);
        }
        var elements = session.ElementsOrNull(errors.Select(e => ulong.TryParse(e.Id, NumberStyles.None, CultureInfo.InvariantCulture, out var id) ? id : 0).ToArray(), token);
        var truncated = report.TryGetProperty("truncated", out var t) && t.ValueKind == JsonValueKind.True;
        // The verdict counts every finding, listed or not, so a truncated report is invalid exactly when
        // it left out errors; coverage notes alone never make a model invalid.
        var valid = errors.Count == 0 && verdict != "invalid" && !stopped;
        var release = report.TryGetProperty("schema_release", out var r) ? r.GetString() : session.Schema;
        var why = valid || errors.Count > 0 ? "" : stopped ? " (validation stopped early; see Warnings)" : !truncated ? ""
            : $" (errors beyond the first {max.ToString("N0", CultureInfo.InvariantCulture)} diagnostics; raise Max to list them)";
        var summary = $"Verdict: {verdict}{(coverage > 0 && valid ? " (schema coverage incomplete; no errors found)" : why)}\n" +
            $"Errors: {errors.Count.ToString("N0", CultureInfo.InvariantCulture)} · Warnings: {warnings.Count.ToString("N0", CultureInfo.InvariantCulture)}" +
            (truncated ? $" (truncated at {max.ToString("N0", CultureInfo.InvariantCulture)})" : "") +
            $"\nSchema: {release}\nModel: {session.DisplayName}";
        return new(valid, errors.Select(e => e.Line).ToArray(), warnings.ToArray(), elements, summary);
    }
}
