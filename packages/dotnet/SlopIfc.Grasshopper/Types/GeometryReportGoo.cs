using System.Collections.Frozen;
using Grasshopper.Kernel;
using Grasshopper.Kernel.Types;
using SlopIfc.Grasshopper.Services;

namespace SlopIfc.Grasshopper.Types;

/// <summary>Owned diagnostics plus the exact mesh membership of this preparation, not a later session cache.</summary>
public sealed class GeometryReportReference
{
    public ModelSession Session { get; }
    public GeometryDiagnosticReport? Report { get; }
    public IReadOnlySet<ulong> MeshProductIds { get; }
    public IReadOnlyList<ulong> ElementIds { get; }

    public GeometryReportReference(ModelSession session, GeometryDiagnosticReport? report, IEnumerable<ulong> meshProductIds)
    {
        Session = session;
        Report = report is null ? null : report with { Records = Array.AsReadOnly(report.Records.ToArray()) };
        MeshProductIds = meshProductIds.ToFrozenSet();
        ElementIds = Array.AsReadOnly((report?.Records.Select(r => ulong.Parse(r.ProductId,
            System.Globalization.CultureInfo.InvariantCulture)) ?? []).Where(id => id != 0).Distinct().Order().ToArray());
    }
}

public sealed class GeometryReportGoo : GH_Goo<GeometryReportReference>
{
    public GeometryReportGoo() { }
    public GeometryReportGoo(GeometryReportReference report) => Value = report;
    public override bool IsValid => Value?.Session.IsAlive == true;
    public override string IsValidWhyNot => IsValid ? string.Empty : "IFC geometry report belongs to a closed model; recompute Open IFC and Geometry.";
    public override string TypeName => "IFC Geometry Report";
    public override string TypeDescription => "Geometry coverage, affected product IDs and mesh membership from one live model session.";
    public override IGH_Goo Duplicate() => new GeometryReportGoo { Value = Value };
    public override string ToString() => !IsValid ? "Closed IFC geometry report" : Value.Report is { } report
        ? $"IFC geometry report: {report.StoredCount}/{report.ObservedCount} causes" : "IFC geometry coverage unavailable";
}

// Volatile session identity, like ModelParameter/ElementParameter; never serialize native handles.
public sealed class GeometryReportParameter : GH_Param<GeometryReportGoo>
{
    public GeometryReportParameter() : base("IFC Geometry Report", "Report", "A report from Geometry in a live model.", "SlopIfc", "6 Geometry", GH_ParamAccess.item) { }
    public override Guid ComponentGuid => new("d92cf7fb-05cf-46d9-8f0a-d8c4a4a2f190");
    protected override System.Drawing.Bitmap Icon => ComponentIcons.Get("IFC Geometry Report");
}
