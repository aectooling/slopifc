using System.Globalization;
using Grasshopper.Kernel;
using Grasshopper.Kernel.Data;
using Grasshopper.Kernel.Types;
using SlopIfc.Grasshopper.Services;
using SlopIfc.Grasshopper.Types;

namespace SlopIfc.Grasshopper.Components;

/// <summary>One IDS check: the report, the failed elements per specification and a summary.</summary>
public sealed record IdsOutcome(IfcIdsReport Report, ElementGoo?[][] Failed, string Summary);

/// <summary>IDS 1.0 checking of any model: opened, created and edited. No geometry.</summary>
public sealed class IdsCheckComponent : AsyncComponent<IdsOutcome>
{
    public IdsCheckComponent() : base("IFC IDS Check", "IFC IDS",
        "Check a model against an IDS 1.0 document in the background: opened, created and edited models alike. Needs no geometry.", ModelGroup, GH_Exposure.secondary) { }
    public override Guid ComponentGuid => new("e3a91c5d-7f24-4b0e-9d63-51c8a2f40b7e");
    public override IEnumerable<string> Keywords => ["ifc", "slopifc", "ids", "information delivery specification", "check", "qa", "requirements"];

    protected override void RegisterInputParams(GH_InputParamManager p)
    {
        p.AddParameter(new ModelParameter(), "Model", "Model", "Any model: opened, created or edited.", GH_ParamAccess.tree);
        p.AddTextParameter("IDS", "IDS", "An .ids or .xml file path, or the IDS 1.0 XML itself (text starting with '<'). A relative path resolves beside the saved definition (save it first). An edited file is re-read on the next solve.", GH_ParamAccess.tree);
        p.AddIntegerParameter("Max failures", "Max", "The most failures to list; the total is always counted.", GH_ParamAccess.tree, 10_000);
        p[2].Optional = true;
    }

    protected override void RegisterOutputParams(GH_OutputParamManager p)
    {
        p.AddBooleanParameter("Passed", "Passed", "True when every specification passed and the check ran to the end.", GH_ParamAccess.item);
        p.AddTextParameter("Specs", "Specs", "One line per specification: id, name, status and counts.", GH_ParamAccess.list);
        p.AddBooleanParameter("Spec passed", "Spec passed", "Per specification, aligned with Specs.", GH_ParamAccess.list);
        p.AddParameter(new ElementParameter(), "Failed", "Failed", "The elements that failed each specification, one branch per specification {index}. Wire to IFC Preview, Geometry or Set Property.", GH_ParamAccess.tree);
        p.AddTextParameter("Reasons", "Reasons", "One line per listed failure, one branch per specification {index}.", GH_ParamAccess.tree);
        p.AddTextParameter("Summary", "Summary", "Verdict, specification counts, failures and why a check stopped early.", GH_ParamAccess.item);
    }

    // The IDS file as the last check read it.
    private FileStamp? seen;

    private readonly record struct RequestKey(ModelSession Model, string Source, string Stamp, uint Max);

    protected override void Solve(IGH_DataAccess data)
    {
        var model = Single<ModelGoo>(data, 0);
        if (!model.IsValid) throw new InvalidOperationException(model.IsValidWhyNot);
        var session = model.Value;
        var text = One<GH_String>(data, 1, "IDS")?.Value;
        if (string.IsNullOrWhiteSpace(text)) throw new ArgumentException("Provide an IDS file path or IDS XML.");
        var max = One<GH_Integer>(data, 2, "Max failures")?.Value ?? 10_000;
        if (max < 1) throw new ArgumentException("Max failures must be at least 1.");
        // XML pasted from a file can keep its byte order mark.
        var trimmed = text.TrimStart().TrimStart('\uFEFF').TrimStart();
        string? path = null;
        string stamp;
        // Inline XML is its own stamp: a changed document changes the key and re-runs the check.
        if (trimmed.StartsWith('<')) stamp = text = trimmed;
        else
        {
            path = Resolve(text.Trim().Trim('"'));
            // Editing the file raises its revision and re-runs the check.
            stamp = FileRevision.ToString(CultureInfo.InvariantCulture);
        }
        Compute(new RequestKey(session, path ?? "inline", stamp, (uint)max), (token, report) =>
        {
            report("Reading IDS");
            var xml = text;
            if (path is not null)
            {
                var file = Path.GetFullPath(path);
                seen = FileStamp.Of(file);
                if (seen is null) throw new FileNotFoundException($"IDS file not found: {file}", file);
                xml = File.ReadAllText(file);
            }
            token.ThrowIfCancellationRequested();
            report("Compiling IDS");
            var program = IfcIdsProgram.Compile(xml);
            report("Checking IDS");
            return Check(session, program, (uint)max, token);
        }, outcome => Publish(data, outcome));
        if (path is not null) Look(() => FileStamp.Of(path) != seen);
    }

    internal string Resolve(string path)
    {
        if (Path.IsPathRooted(path)) return path;
        // Never resolve against the process working directory, which the user cannot see.
        var folder = OnPingDocument()?.FilePath is { Length: > 0 } saved ? Path.GetDirectoryName(saved) : null;
        if (string.IsNullOrEmpty(folder))
            throw new ArgumentException($"The IDS path '{path}' is relative: save the definition first (it resolves beside it), or give a full path.");
        return Path.Combine(folder, path);
    }

    internal static IdsOutcome Check(ModelSession session, IfcIdsProgram program, uint max, CancellationToken token)
    {
        var report = session.EvaluateIds(program, new IfcIdsOptions { MaxFailures = max }, token);
        var ids = report.Specifications.SelectMany(s => s.FailedEntityIds).ToArray();
        var found = session.ElementsOrNull(ids, token);
        var failed = new ElementGoo?[report.Specifications.Count][];
        for (int s = 0, k = 0; s < failed.Length; s++)
        {
            var count = report.Specifications[s].FailedEntityIds.Count;
            failed[s] = found.AsSpan(k, count).ToArray();
            k += count;
        }
        return new(report, failed, Summarize(report, session, max));
    }

    /// <summary>One Specs line. An IDS without identifiers repeats the name as the id: show it once.</summary>
    internal static string Spec(IfcIdsSpecification s) =>
        (string.IsNullOrEmpty(s.Id) || string.Equals(s.Id, s.Name, StringComparison.OrdinalIgnoreCase) ? s.Name : $"{s.Id}: {s.Name}") + $" — {s.Status} ({s.PassedCount.ToString("N0", CultureInfo.InvariantCulture)}/{s.ApplicableCount.ToString("N0", CultureInfo.InvariantCulture)} passed, " +
        $"{s.FailedCount.ToString("N0", CultureInfo.InvariantCulture)} failed)";

    private static string Summarize(IfcIdsReport report, ModelSession session, uint max)
    {
        static string N(long n) => n.ToString("N0", CultureInfo.InvariantCulture);
        var specs = report.Specifications;
        var passed = specs.Count(s => s.Passed);
        var skipped = specs.Count(s => s.Status == "skipped");
        var failed = specs.Count - passed - skipped;
        var lines = new List<string>
        {
            $"Verdict: {report.Verdict}" + (report.Stop is { Length: > 0 } stop ? $" (stopped: {stop})" : ""),
            $"Specifications: {N(specs.Count)} · passed {N(passed)} · not passed {N(failed)} · skipped {N(skipped)}",
            $"Failures: {N((long)report.TotalFailures)}" + (report.Truncated ? $" (listing the first {N(max)}; raise Max to list more)" : ""),
            $"Schema: {report.Schema}",
            $"Model: {session.DisplayName}",
        };
        return string.Join("\n", lines);
    }

    private void Publish(IGH_DataAccess data, IdsOutcome outcome)
    {
        var report = outcome.Report;
        data.SetData(0, report.Passed);
        data.SetDataList(1, report.Specifications.Select(Spec));
        data.SetDataList(2, report.Specifications.Select(s => s.Passed || s.Status == "skipped"));
        var failed = new GH_Structure<ElementGoo>();
        var reasons = new GH_Structure<GH_String>();
        for (var s = 0; s < report.Specifications.Count; s++)
        {
            var path = new GH_Path(s);
            failed.EnsurePath(path);
            reasons.EnsurePath(path);
            foreach (var element in outcome.Failed[s]) failed.Append((element?.Duplicate() as ElementGoo)!, path);
            foreach (var reason in report.Specifications[s].FailureReasons) reasons.Append(new GH_String(reason), path);
        }
        data.SetDataTree(3, failed);
        data.SetDataTree(4, reasons);
        data.SetData(5, outcome.Summary);
        if (report.Stop is { Length: > 0 } stop) AddRuntimeMessage(GH_RuntimeMessageLevel.Warning, $"The IDS check stopped early ({stop}); the verdict is {report.Verdict}.");
        if (report.Specifications.Any(s => s.Status is "indeterminate" or "unsupported_pattern"))
            AddRuntimeMessage(GH_RuntimeMessageLevel.Remark, "Some specifications are indeterminate or use unsupported patterns. Specs says which.");
        var notPassed = report.Specifications.Count(s => !s.Passed && s.Status != "skipped");
        Message = report.Passed ? "Passed" : notPassed > 0 ? $"{notPassed:N0} of {report.Specifications.Count:N0} failed" : report.Verdict;
    }
}
