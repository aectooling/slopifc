using System.Globalization;
using Grasshopper.Kernel;
using Grasshopper.Kernel.Data;
using Grasshopper.Kernel.Types;
using SlopIfc.Grasshopper.Services;
using SlopIfc.Grasshopper.Types;

namespace SlopIfc.Grasshopper.Components;

public sealed record GeometryIssueRow(ElementGoo? Element, GeometryDiagnosticRecord Record, string Status, string Happened, string Check);
public sealed record GeometryIssueRows(IReadOnlyList<GeometryIssueRow> Rows);

public sealed class GeometryIssuesComponent : AsyncComponent<GeometryIssueRows>
{
    internal Action<int>? ElementSliceCompleted { get; set; }
    public GeometryIssuesComponent() : base("Geometry Issues", "IFC Issues", "Explain each geometry cause, including elements without meshes. Branches group causes by product; all columns have identical paths and slots.", GeometryGroup) { }
    public override Guid ComponentGuid => new("cb7d408b-7b0b-47db-956b-ac55db141a90");
    protected override void RegisterInputParams(GH_InputParamManager p)
    {
        p.AddParameter(new GeometryReportParameter(), "Report", "Report", "One report from Geometry in a live model session.", GH_ParamAccess.tree);
        p.AddBooleanParameter("Include no representation", "Include empty", "Include ordinary absent_representation records. These are not geometry faults.", GH_ParamAccess.tree, false);
    }
    protected override void RegisterOutputParams(GH_OutputParamManager p)
    {
        p.AddParameter(new ElementParameter(), "Elements", "Elements", "One live element per cause, including products without meshes. Product 0 has a null slot (standalone fallback); remove nulls before downstream element operations.", GH_ParamAccess.tree);
        foreach (var (name, nick, description) in new[] {
            ("Status", "Status", "Not shown when no mesh exists; Partial for retained geometry with a cause; Fallback used for fallback causes. Product 0 has no element."),
            ("Origin", "Origin", "Attribution from the report: model, engine, tolerance or unknown."),
            ("Reason code", "Reason", "Core geometry reason code."),
            ("Detail code", "Detail", "Core geometry cause detail."),
            ("What happened", "Happened", "Explanation of the geometry cause."),
            ("What to check", "Check", "Advice for investigating this cause; engine limits do not imply a model defect."),
            ("Occurrences", "Occurrences", "Exact decimal occurrence count in this product; several causes can describe the same occurrence."),
            ("Item ID", "Item", "First affected representation item ID; 0 means unavailable or product-level."),
            ("Source ID", "Source", "Outermost representation map or direct leaf ID; 0 means unavailable."),
            ("Sub ID", "Sub", "First offending nested entity ID; 0 means unavailable."),
            ("Product ID", "Product", "Exact decimal product ID; 0 denotes standalone fallback without an element.") })
            p.AddTextParameter(name, nick, description, GH_ParamAccess.tree);
        p.AddTextParameter("Summary", "Summary", "Coverage, retained row counts, truncation and whole-result failure. Origin totals can overlap.", GH_ParamAccess.item);
    }
    protected override void Solve(IGH_DataAccess data)
    {
        var goo = Single<GeometryReportGoo>(data, 0);
        if (!goo.IsValid) throw new InvalidOperationException(goo.IsValidWhyNot);
        var context = goo.Value;
        var includeEmpty = Single<GH_Boolean>(data, 1).Value;
        Compute((context, includeEmpty), token =>
        {
            var records = context.Report?.Records.Where(r => includeEmpty || r.Reason != "absent_representation").ToArray() ?? [];
            var ids = records.Select(r => ulong.Parse(r.ProductId, CultureInfo.InvariantCulture)).Where(id => id != 0).ToHashSet();
            var elements = new Dictionary<ulong, ElementGoo>();
            var slices = 0;
            // Release the model gate between slices. Advice and tree assembly need no native lease.
            foreach (var slice in context.ElementIds.Where(ids.Contains).Chunk(128))
            {
                token.ThrowIfCancellationRequested();
                foreach (var element in context.Session.Elements(slice, token)) elements.Add(element.Value.ExpressId, element);
                ElementSliceCompleted?.Invoke(++slices);
            }
            var rows = new List<GeometryIssueRow>();
            foreach (var record in records.OrderBy(r => ulong.Parse(r.ProductId, CultureInfo.InvariantCulture)).ThenBy(r => r.Reason, StringComparer.Ordinal).ThenBy(r => r.Detail, StringComparer.Ordinal))
            {
                token.ThrowIfCancellationRequested();
                var id = ulong.Parse(record.ProductId, CultureInfo.InvariantCulture);
                var advice = GeometryAdvice.Get(record.Reason, record.Detail, record.Origin);
                var status = id == 0 ? "Standalone fallback (no element)" : !context.MeshProductIds.Contains(id) ? "Not shown" :
                    record.Reason.EndsWith("_fallback", StringComparison.Ordinal) ? "Fallback used" : "Partial";
                rows.Add(new(id == 0 ? null : elements[id], record, status, advice.Happened, advice.Check));
            }
            ObjectDisposedException.ThrowIf(!context.Session.IsAlive, context.Session);
            return new GeometryIssueRows(rows.AsReadOnly());
        }, result =>
        {
            ObjectDisposedException.ThrowIf(!context.Session.IsAlive, context.Session);
            var elements = new GH_Structure<ElementGoo>();
            var columns = Enumerable.Range(0, 11).Select(_ => new GH_Structure<GH_String>()).ToArray();
            var branch = -1; string? product = null;
            foreach (var row in result.Rows)
            {
                var r = row.Record;
                if (r.ProductId != product) { branch++; product = r.ProductId; }
                var path = new GH_Path(branch);
                elements.Append(row.Element is null ? null! : (ElementGoo)row.Element.Duplicate(), path);
                var values = new[] { row.Status, r.Origin, r.Reason, r.Detail, row.Happened, row.Check,
                    r.Occurrences.ToString(CultureInfo.InvariantCulture), r.ItemId, r.SourceId, r.SubId, r.ProductId };
                for (var i = 0; i < columns.Length; i++) columns[i].Append(new GH_String(values[i]), path);
            }
            data.SetDataTree(0, elements);
            for (var i = 0; i < columns.Length; i++) data.SetDataTree(i + 1, columns[i]);
            data.SetData(12, $"{result.Rows.Count} retained causes in {branch + 1} product groups (product 0 has no element).\n" + GeometryCoverage.Summary(context.Report));
            if (context.Report?.Failure is { } failure)
                AddRuntimeMessage(GH_RuntimeMessageLevel.Error, $"IFC geometry failed: {failure}; no geometry from this result is usable. Product {context.Report.FailureProductId}, item {context.Report.FailureItemId}.");
            else if (context.Report is { Truncated: true } report)
                AddRuntimeMessage(GH_RuntimeMessageLevel.Warning, $"Diagnostic details truncated: {report.StoredCount.ToString("N0", CultureInfo.InvariantCulture)}/{report.ObservedCount.ToString("N0", CultureInfo.InvariantCulture)} causes retained; some causes are unavailable. Narrow Elements in Geometry to inspect more details.");
            Message = $"{result.Rows.Count} causes";
        });
    }
}
