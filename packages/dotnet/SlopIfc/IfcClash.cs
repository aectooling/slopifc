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
    string StoreyGlobalId, double? Elevation);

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
        return new(clashes, root.GetProperty("partial").GetBoolean(), root.GetProperty("work").GetUInt64(), json);
    }

    private static double[] Point(JsonElement e) => e.EnumerateArray().Select(v => v.GetDouble()).ToArray();

    private static IfcClashElement Element(JsonElement e)
    {
        var id = e.GetProperty("express_id");
        var elevation = e.GetProperty("elevation_m");
        return new(id.ValueKind == JsonValueKind.String ? ulong.Parse(id.GetString()!, CultureInfo.InvariantCulture) : id.GetUInt64(),
            e.GetProperty("guid").GetString()!, e.GetProperty("ifc_class").GetString()!, e.GetProperty("name").GetString()!,
            e.GetProperty("storey").GetString()!, e.GetProperty("storey_guid").GetString()!,
            elevation.ValueKind == JsonValueKind.Null ? null : elevation.GetDouble());
    }
}

/// <summary>Native clash detection over prepared triangle meshes.</summary>
public static class IfcClashDetector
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
    /// bare meshes (the <c>Ignore*</c> relationship switches then have nothing to act on).</summary>
    public static IfcClashReport Detect(IfcPreparedGeometry geometry, IfcModel? source,
        IReadOnlyCollection<ulong>? setA = null, IReadOnlyCollection<ulong>? setB = null,
        IfcClashOptions? options = null, CancellationToken cancellationToken = default)
    {
        ArgumentNullException.ThrowIfNull(geometry);
        if (source is not null && geometry.Provenance.Rendered.OwnerGeneration != 0 && geometry.Provenance.Rendered != source.GeometryRevision)
            throw new ArgumentException("The prepared geometry does not belong to the supplied source model.", nameof(source));
        var native = (options ?? new()).ToNative();
        var a = setA?.ToArray();
        var b = setB?.ToArray();
        native.SetFlags = (a is null ? 0u : 1) | (b is null ? 0u : 2);
        return source is null ? Run(null, geometry, native, a, b, cancellationToken)
            : source.WithHandle(handle => Run(handle, geometry, native, a, b, cancellationToken));
    }

    private static unsafe IfcClashReport Run(ModelHandle? file, IfcPreparedGeometry geometry, NativeClashOptions options,
        ulong[]? a, ulong[]? b, CancellationToken cancellationToken)
    {
        cancellationToken.ThrowIfCancellationRequested();
        using var scope = new NativeCancellationScope(cancellationToken);
        var cancellation = scope.Handle;
        nint report;
        fixed (ulong* setA = a) fixed (ulong* setB = b)
        {
            options.SetA = (nint)setA; options.SetACount = (ulong)(a?.Length ?? 0);
            options.SetB = (nint)setB; options.SetBCount = (ulong)(b?.Length ?? 0);
            var status = file is null
                ? ClashNative.DetectBare(0, geometry.Handle, in options, cancellation, out report)
                : ClashNative.Detect(file, geometry.Handle, in options, cancellation, out report);
            Native.Check(status, cancellationToken);
        }
        try
        {
            Native.Check(ClashNative.ReportJson(report, out var text));
            return IfcClashReport.Parse(text.Decode());
        }
        finally { ClashNative.ReportClose(report); }
    }
}

public sealed partial class IfcModel
{
    /// <summary>Prepares this model's geometry and detects clashes in it (see <see cref="IfcClashDetector.Detect(IIfcReader, IReadOnlyCollection{ulong}?, IReadOnlyCollection{ulong}?, IfcClashOptions?, CancellationToken)"/>).</summary>
    public IfcClashReport DetectClashes(IReadOnlyCollection<ulong>? setA = null, IReadOnlyCollection<ulong>? setB = null,
        IfcClashOptions? options = null, CancellationToken cancellationToken = default)
    {
        using var geometry = PrepareGeometry(null, cancellationToken);
        return IfcClashDetector.Detect(geometry, this, setA, setB, options, cancellationToken);
    }

    internal T WithHandle<T>(Func<ModelHandle, T> read)
    {
        lock (gate)
        {
            using var lease = new HandleLease(handle);
            CheckOpen();
            return read(handle);
        }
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
}

internal static partial class ClashNative
{
    [LibraryImport(Native.Library, EntryPoint = "slopifc_native_clash_detect")]
    internal static partial uint Detect(ModelHandle file, GeometryHandle geometry, in NativeClashOptions options,
        CancellationHandle token, out nint report);
    [LibraryImport(Native.Library, EntryPoint = "slopifc_native_clash_detect")]
    internal static partial uint DetectBare(nint file, GeometryHandle geometry, in NativeClashOptions options,
        CancellationHandle token, out nint report);
    [LibraryImport(Native.Library, EntryPoint = "slopifc_native_clash_report_json")]
    internal static partial uint ReportJson(nint report, out NativeText text);
    [LibraryImport(Native.Library, EntryPoint = "slopifc_native_clash_report_close")]
    internal static partial void ReportClose(nint report);
}
