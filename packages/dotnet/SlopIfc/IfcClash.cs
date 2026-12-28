using System.Globalization;
using System.Runtime.InteropServices;
using System.Text.Json;

namespace SlopIfc;

/// <summary>What one clash run looks for. Distances are metres in the prepared geometry's world frame.
/// An element is never tested against itself; the <c>Ignore*</c> switches drop related pairs.</summary>
public sealed record IfcClashOptions
{
    /// <summary>Report interpenetrations deeper than <see cref="HardClashTolerance"/>.</summary>
    public bool DetectHard { get; init; } = true;
    /// <summary>Penetration depth below which touching elements are not a hard clash.</summary>
    public double HardClashTolerance { get; init; } = 0.001;
    /// <summary>When positive, also reports separated pairs closer than this (soft clashes).</summary>
    public double Clearance { get; init; }
    /// <summary>Report an element wholly inside another as a hard clash.</summary>
    public bool CheckContainment { get; init; } = true;
    /// <summary>Openings, and fillings with their hosts (IfcRelVoidsElement, IfcRelFillsElement).</summary>
    public bool IgnoreHosted { get; init; } = true;
    /// <summary>Elements joined by IfcRelConnectsPathElements (wall joins).</summary>
    public bool IgnorePathConnected { get; init; } = true;
    /// <summary>Parts of the same IfcRelAggregates assembly.</summary>
    public bool IgnoreSameAssembly { get; init; } = true;
    /// <summary>Elements joined by IfcRelConnectsElements.</summary>
    public bool IgnoreConnected { get; init; }
    /// <summary>Spaces, openings, annotations and other non-physical products.</summary>
    public bool IgnoreNonPhysical { get; init; } = true;
    /// <summary>Findings kept. Past it the report is <see cref="IfcClashReport.Partial"/>,
    /// or the run fails when <see cref="FailWhenLimited"/> is set.</summary>
    public uint MaxClashes { get; init; } = 10_000;
    public bool FailWhenLimited { get; init; }
    /// <summary>Engine steps; null is the engine default (50,000,000).</summary>
    public ulong? WorkBudget { get; init; }
    /// <summary>Peak engine memory; null is unlimited.</summary>
    public ulong? MemoryLimitBytes { get; init; }
    /// <summary>Common settings for automatic geometry preparation. Reader checks always allow
    /// internal rebasing and restore world points regardless of CoordinateToOrigin. Selected representations are
    /// prepared for each side's eligible IDs, or their union when both sides share a selector.</summary>
    public GeometryOptions? Geometry { get; init; }
    /// <summary>Override the corresponding common geometry selector for side A or B. Omitted fields inherit independently.</summary>
    public string? RepresentationA { get; init; }
    public string? RepresentationB { get; init; }
    public ulong? ContextIdA { get; init; }
    public ulong? ContextIdB { get; init; }
    public double? TargetScaleA { get; init; }
    public double? TargetScaleB { get; init; }

    internal bool HasSelector => Geometry?.HasSelector == true || RepresentationA is not null || RepresentationB is not null ||
        ContextIdA.HasValue || ContextIdB.HasValue || TargetScaleA.HasValue || TargetScaleB.HasValue;

    internal NativeClashOptions ToNative()
    {
        if (!double.IsFinite(HardClashTolerance) || HardClashTolerance < 0)
            throw new ArgumentOutOfRangeException(nameof(HardClashTolerance));
        if (!double.IsFinite(Clearance) || Clearance < 0) throw new ArgumentOutOfRangeException(nameof(Clearance));
        var flags = (DetectHard ? 1u : 0) | (Clearance > 0 ? 2u : 0) | (FailWhenLimited ? 16u : 0) | (CheckContainment ? 32u : 0);
        if ((flags & 3) == 0) throw new ArgumentException("Enable hard detection or set a positive clearance.");
        return new()
        {
            AbiVersion = 1,
            DescriptorSize = (uint)Marshal.SizeOf<NativeClashOptions>(),
            Flags = flags,
            ExclusionFlags = (IgnoreHosted ? 1u : 0) | (IgnorePathConnected ? 2u : 0) | (IgnoreSameAssembly ? 4u : 0) |
                (IgnoreConnected ? 8u : 0) | (IgnoreNonPhysical ? 16u : 0),
            HardTolerance = HardClashTolerance,
            Clearance = Clearance,
            WorkBudget = WorkBudget ?? 0,
            MemoryLimit = MemoryLimitBytes ?? 0,
            MaxFindings = MaxClashes,
        };
    }
}

/// <summary>One side of a clash. Names and storeys are empty when the run had no model metadata.</summary>
public sealed record IfcClashElement(ulong ExpressId, string GlobalId, string IfcClass, string Name, string Storey,
    string StoreyGlobalId, double? Elevation)
{
    /// <summary>Zero-based input reader index. Zero for a single model.</summary>
    public uint ModelId { get; init; }
}

/// <summary>A clash between two elements. <see cref="Distance"/> is the penetration depth of a hard
/// clash or the gap of a clearance clash. Points and bounds are world coordinates in metres.</summary>
public sealed record IfcClash(string Id, IfcClashKind Kind, IfcClashElement ElementA, IfcClashElement ElementB,
    double Distance, double[] Point, double[] BoundsMin, double[] BoundsMax, bool Containment,
    double[] WitnessA, double[] WitnessB);

public enum IfcClashKind { Hard, Clearance }

/// <summary>Findings ordered hard first, then by depth or gap. <see cref="Partial"/> is set when
/// <see cref="IfcClashOptions.MaxClashes"/> cut the list short.</summary>
public sealed record IfcClashReport(IReadOnlyList<IfcClash> Clashes, bool Partial, ulong Work, string RawJson)
{
    /// <summary>Broad-phase overlapping candidate pairs skipped by relationship exclusion rules
    /// (<see cref="IfcClashOptions.IgnoreHosted"/>, <see cref="IfcClashOptions.IgnorePathConnected"/>,
    /// <see cref="IfcClashOptions.IgnoreSameAssembly"/>, <see cref="IfcClashOptions.IgnoreConnected"/>).
    /// Non-physical products filtered by <see cref="IfcClashOptions.IgnoreNonPhysical"/> are excluded before broad-phase.</summary>
    public ulong ExcludedPairs { get; init; }
    /// <summary>Federation diagnostics indexed by ModelId, with null entries when disabled.</summary>
    public IReadOnlyList<GeometryDiagnosticReport?> ReaderReports { get; init; } = [];
    /// <summary>Single-reader side A diagnostics.</summary>
    public GeometryDiagnosticReport? GeometryReportA { get; init; }
    public GeometryDiagnosticReport? GeometryReportB { get; init; }
    public GeometryDiagnosticReport? GeometryReport => GeometryReportA;
    /// <summary>Hosts with failed opening cuts, summed once per preparation.</summary>
    public ulong OpeningFallbacks { get; init; }

    internal static IfcClashReport Read(nint report, GeometryDiagnosticReport? a, GeometryDiagnosticReport? b, ulong fallbacks)
    {
        Native.Check(ClashNative.ReportJson(report, out var text));
        return Parse(text.Decode()) with { GeometryReportA = a, GeometryReportB = b, OpeningFallbacks = fallbacks };
    }

    internal static IfcClashReport Parse(string json)
    {
        using var document = JsonDocument.Parse(json);
        var root = document.RootElement;
        var clashes = root.GetProperty("findings").EnumerateArray().Select(f =>
        {
            var kind = f.GetProperty("kind").GetString() == "hard" ? IfcClashKind.Hard : IfcClashKind.Clearance;
            var bounds = f.GetProperty("clash_aabb");
            return new IfcClash(f.GetProperty("clash_id").GetString()!, kind, Element(f.GetProperty("a")),
                Element(f.GetProperty("b")),
                f.GetProperty(kind == IfcClashKind.Hard ? "penetration_depth_m" : "clearance_distance_m").GetDouble(),
                Point(f.GetProperty("contact_point")), Point(bounds[0]), Point(bounds[1]),
                f.GetProperty("containment").GetBoolean(), Point(f.GetProperty("witness_a")), Point(f.GetProperty("witness_b")));
        }).ToArray();
        var excludedPairs = root.TryGetProperty("excluded_pairs", out var excluded) ? excluded.GetUInt64() : 0UL;
        return new(clashes, root.GetProperty("partial").GetBoolean(), root.GetProperty("work").GetUInt64(), json)
        {
            ExcludedPairs = excludedPairs,
        };
    }

    private static double[] Point(JsonElement e) => e.EnumerateArray().Select(v => v.GetDouble()).ToArray();

    private static IfcClashElement Element(JsonElement e)
    {
        var id = e.GetProperty("express_id");
        var elevation = e.GetProperty("elevation_m");
        return new(id.ValueKind == JsonValueKind.String ? ulong.Parse(id.GetString()!, CultureInfo.InvariantCulture) : id.GetUInt64(),
            e.GetProperty("guid").GetString()!, e.GetProperty("ifc_class").GetString()!, e.GetProperty("name").GetString()!,
            e.GetProperty("storey").GetString()!, e.GetProperty("storey_guid").GetString()!,
            elevation.ValueKind == JsonValueKind.Null ? null : elevation.GetDouble()) { ModelId = e.GetProperty("model_id").GetUInt32() };
    }
}

/// <summary>Native clash detection over prepared triangle meshes.</summary>
public static partial class IfcClashDetector
{
    /// <summary>Detects clashes in any reader. Edited and live models are checked at their committed
    /// revision. Set A and set B restrict the pairs to A×B (or A×everything, everything×B when one is
    /// null); both null tests every element against every other.</summary>
    public static IfcClashReport Detect(IIfcReader reader, IReadOnlyCollection<ulong>? setA = null,
        IReadOnlyCollection<ulong>? setB = null, IfcClashOptions? options = null, CancellationToken cancellationToken = default) =>
        reader switch
        {
            IfcModel model => model.DetectClashes(setA, setB, options, cancellationToken),
            IfcEditModel live => live.DetectClashes(setA, setB, options, cancellationToken),
            IfcEditedModel edited => edited.DetectClashes(setA, setB, options, cancellationToken),
            null => throw new ArgumentNullException(nameof(reader)),
            _ => throw new NotSupportedException($"Clash detection does not support {reader.GetType().Name}."),
        };

    /// <summary>Detects clashes in geometry already prepared from <paramref name="source"/>. Pass the
    /// model it was prepared from for names, storeys and relationship exclusions, or null to test
    /// bare meshes (the <c>Ignore*</c> relationship switches then have nothing to act on).
    /// This overload uses the supplied float render matrices. Reader checks retain double-precision translations.
    /// This overload rejects representation selectors. Use the reader overload to select other roots.</summary>
    public static IfcClashReport Detect(IfcPreparedGeometry geometry, IfcModel? source,
        IReadOnlyCollection<ulong>? setA = null, IReadOnlyCollection<ulong>? setB = null,
        IfcClashOptions? options = null, CancellationToken cancellationToken = default)
    {
        ArgumentNullException.ThrowIfNull(geometry);
        if (options?.HasSelector == true)
            throw new ArgumentException("Select representations on the source model before preparing geometry.", nameof(options));
        if (source is not null && geometry.Provenance.Rendered.OwnerGeneration != 0 && geometry.Provenance.Rendered != source.GeometryRevision)
            throw new ArgumentException("The prepared geometry does not belong to the supplied source model.", nameof(source));
        var native = (options ?? new()).ToNative();
        var a = setA?.ToArray();
        var b = setB?.ToArray();
        if (source is null) return Run(0, geometry, native, a, b, cancellationToken);
        using var lease = source.Lease();
        return Run(lease.Pointer, geometry, native, a, b, cancellationToken);
    }

    private static unsafe IfcClashReport Run(nint file, IfcPreparedGeometry geometry, NativeClashOptions options,
        ulong[]? a, ulong[]? b, CancellationToken cancellationToken)
    {
        cancellationToken.ThrowIfCancellationRequested();
        using var cancellation = new NativeCancellationScope(cancellationToken);
        nint report = 0;
        try
        {
            fixed (ulong* setA = a) fixed (ulong* setB = b)
            {
                options.BindSets(setA, a?.Length, setB, b?.Length);
                Native.Check(ClashNative.Detect(file, geometry.Handle, in options, cancellation.Pointer, out report), cancellationToken);
            }
            return IfcClashReport.Read(report, geometry.Report, geometry.Report, geometry.Products.OpeningFallbacks);
        }
        finally { if (report != 0) ClashNative.ReportClose(report); }
    }
}

public sealed partial class IfcModel
{
    /// <summary>Prepares this model's geometry and detects clashes in it (see <see cref="IfcClashDetector.Detect(IIfcReader, IReadOnlyCollection{ulong}?, IReadOnlyCollection{ulong}?, IfcClashOptions?, CancellationToken)"/>).</summary>
    public IfcClashReport DetectClashes(IReadOnlyCollection<ulong>? setA = null, IReadOnlyCollection<ulong>? setB = null,
        IfcClashOptions? options = null, CancellationToken cancellationToken = default)
    {
        cancellationToken.ThrowIfCancellationRequested();
        options ??= new();
        return DetectSelected(options.Geometry ?? new(), options, setA?.ToArray(), setB?.ToArray(), cancellationToken);
    }

    private unsafe IfcClashReport DetectSelected(GeometryOptions common, IfcClashOptions options,
        ulong[]? a, ulong[]? b, CancellationToken token)
    {
        common.ValidateSelector();
        var left = common with { Representation = options.RepresentationA ?? common.Representation,
            ContextId = options.ContextIdA ?? common.ContextId, TargetScale = options.TargetScaleA ?? common.TargetScale };
        var right = common with { Representation = options.RepresentationB ?? common.Representation,
            ContextId = options.ContextIdB ?? common.ContextId, TargetScale = options.TargetScaleB ?? common.TargetScale };
        var nameA = left.EncodeIdentifier();
        var nameB = right.EncodeIdentifier();
        var shared = left.ContextId == right.ContextId && left.TargetScale == right.TargetScale && SameIdentifier(nameA, nameB);
        var native = options.ToNative();
        using var lease = Lease();
        var allowed = SelectGeometry(lease.Pointer, common, token);
        // Filter before tessellation so strict diagnostics only cover products requested on this side.
        ulong[]? Filter(IEnumerable<ulong>? members) => members is null ? allowed?.ToArray()
            : (allowed is null ? members.Distinct() : members.Intersect(allowed)).ToArray();
        // With default representations, explicit geometry IDs define diagnostic coverage.
        var union = a is not null && b is not null && (options.HasSelector || common.ExpressIds is null)
            ? a.Concat(b) : null;
        var idsA = shared ? Filter(union) : Filter(a);
        var idsB = shared ? null : Filter(b);
        var quality = common.CurveQuality?.ToNative() ?? default;
        using var cancellation = new NativeCancellationScope(token);
        nint report = 0, reportA = 0, reportB = 0;
        try
        {
            uint status;
            ulong fallbacks;
            fixed (ulong* setA = a, setB = b, inputA = idsA, inputB = idsB)
            fixed (byte* identifierA = nameA, identifierB = nameB)
            {
                native.BindSets(setA, a?.Length, setB, b?.Length);
                var first = left.ToNative(inputA, idsA?.Length, &quality, identifierA, nameA?.Length ?? 0);
                var second = right.ToNative(inputB, idsB?.Length, &quality, identifierB, nameB?.Length ?? 0);
                status = ClashNative.DetectSelected(lease.Pointer, in first, shared ? null : &second, in native,
                    cancellation.Pointer, out report, out reportA, out reportB, out fallbacks);
            }
            var message = status == 0 ? "" : Marshal.PtrToStringUTF8(Native.LastError()) ?? "Clash detection failed.";
            var firstReport = reportA == 0 ? null : GeometryDiagnosticReport.Read(reportA);
            var secondReport = reportB == 0 ? null : GeometryDiagnosticReport.Read(reportB);
            if (status != 0)
            {
                // Status 10 is a clash limit even without diagnostics. Other statuses can occur in either phase.
                var lastPreparation = shared ? firstReport : secondReport;
                if (status == 10 || lastPreparation is { Failure: null })
                {
                    if (status == 7) throw new OperationCanceledException(message, token);
                    throw new IfcException(message, status);
                }
                var failed = firstReport?.Failure is not null ? firstReport : secondReport;
                throw IfcGeometryException.From(status, message, failed, token);
            }
            return IfcClashReport.Read(report, firstReport, shared ? firstReport : secondReport, fallbacks);
        }
        finally
        {
            if (reportB != 0) Native.GeometryReportClose(reportB);
            if (reportA != 0) Native.GeometryReportClose(reportA);
            if (report != 0) ClashNative.ReportClose(report);
        }
    }

    // Native identifiers fold ASCII letters only. Unicode case folding could merge distinct roots.
    private static bool SameIdentifier(byte[]? a, byte[]? b)
    {
        static int Fold(byte c) => c is >= (byte)'A' and <= (byte)'Z' ? c + ('a' - 'A') : c;
        if (a is null || b is null) return a == b;
        if (a.Length != b.Length) return false;
        for (var i = 0; i < a.Length; i++)
            if (Fold(a[i]) != Fold(b[i])) return false;
        return true;
    }
}

public sealed partial class IfcEditModel
{
    /// <summary>Detects clashes at the committed revision, including authored and edited elements.</summary>
    public IfcClashReport DetectClashes(IReadOnlyCollection<ulong>? setA = null, IReadOnlyCollection<ulong>? setB = null,
        IfcClashOptions? options = null, CancellationToken cancellationToken = default) =>
        WithProjection(model => model.DetectClashes(setA, setB, options, cancellationToken), cancellationToken);
}

public sealed partial class IfcEditedModel
{
    /// <summary>Detects clashes in the edited content. When no edit affected geometry, names and
    /// storeys come from the base geometry model.</summary>
    public IfcClashReport DetectClashes(IReadOnlyCollection<ulong>? setA = null, IReadOnlyCollection<ulong>? setB = null,
        IfcClashOptions? options = null, CancellationToken cancellationToken = default) =>
        GetGeometryModel(cancellationToken).DetectClashes(setA, setB, options, cancellationToken);
}

[StructLayout(LayoutKind.Sequential)]
internal struct NativeClashOptions
{
    public uint AbiVersion, DescriptorSize, Flags, ExclusionFlags;
    public double HardTolerance, Clearance;
    public ulong WorkBudget, MemoryLimit;
    public uint MaxFindings, SetFlags;
    public nint SetA;
    public ulong SetACount;
    public nint SetB;
    public ulong SetBCount;

    internal unsafe void BindSets(ulong* a, int? countA, ulong* b, int? countB)
    {
        SetFlags = (countA.HasValue ? 1u : 0) | (countB.HasValue ? 2u : 0);
        SetA = (nint)a; SetACount = (ulong)(countA ?? 0);
        SetB = (nint)b; SetBCount = (ulong)(countB ?? 0);
    }
}

internal static partial class ClashNative
{
    [LibraryImport(Native.Library, EntryPoint = "slopifc_native_clash_detect")]
    internal static partial uint Detect(nint file, GeometryHandle geometry, in NativeClashOptions options, nint token, out nint report);
    [LibraryImport(Native.Library, EntryPoint = "slopifc_native_clash_detect_selected")]
    internal static unsafe partial uint DetectSelected(nint file, in NativeGeometryOptionsV2 a, NativeGeometryOptionsV2* b,
        in NativeClashOptions options, nint token, out nint report, out nint reportA, out nint reportB, out ulong openingFallbacks);
    [LibraryImport(Native.Library, EntryPoint = "slopifc_native_clash_report_json")]
    internal static partial uint ReportJson(nint report, out NativeText text);
    [LibraryImport(Native.Library, EntryPoint = "slopifc_native_clash_report_close")]
    internal static partial void ReportClose(nint report);
}
