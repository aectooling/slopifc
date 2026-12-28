using System.Runtime.InteropServices;
using System.Text;
using System.Text.Json;
using System.Text.Json.Serialization;

namespace SlopIfc;

public enum GeometryDiagnosticMode { Off, BestEffort, Strict }
/// <summary>One cause per product, or per solid for non_planar_face. IFC IDs are decimal strings.</summary>
public sealed record GeometryDiagnosticRecord(string ProductId, string ItemId, string SourceId, string SubId,
    string Reason, string Detail, string Origin, ulong Occurrences)
{
    /// <summary>Largest curve chord deviation allowed when adaptive Boolean coarsening recovered from a resource limit, in metres; null when not applicable.</summary>
    [JsonPropertyName("chord_error_metres")]
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public double? ChordErrorMetres { get; init; }

    /// <summary>Largest face deviation on the source solid named by SubId, in metres.</summary>
    [JsonPropertyName("max_deviation_metres")]
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public double? MaxDeviationMetres { get; init; }
}
/// <summary>Version 2 coverage. Counts.reasons counts products; Counts.occurrences retains item/event counts. Counts.origins excludes absent_representation (no fault).</summary>
public sealed record GeometryDiagnosticReport(int Version, string Mode, string? Failure,
    string FailureProductId, string FailureItemId,
    ulong ObservedCount, ulong StoredCount, bool Truncated, JsonElement Counts,
    IReadOnlyList<GeometryDiagnosticRecord> Records)
{
    /// <summary>Reads a native report, which the caller closes.</summary>
    internal static GeometryDiagnosticReport Read(nint report)
    {
        Native.Check(Native.GeometryReportJson(report, out var bytes, out var length));
        return JsonSerializer.Deserialize(Native.ReadSpan<byte>(new() { Pointer = bytes, Length = length }), ReportJson.Default.GeometryDiagnosticReport)
            ?? throw new IfcException("Native geometry report is missing.");
    }
}
[JsonSourceGenerationOptions(PropertyNamingPolicy = JsonKnownNamingPolicy.SnakeCaseLower)]
[JsonSerializable(typeof(GeometryDiagnosticReport))]
internal sealed partial class ReportJson : JsonSerializerContext;

public sealed class IfcGeometryException(string message, uint status, GeometryDiagnosticReport? report) : IfcException(message, status)
{
    public GeometryDiagnosticReport? Report { get; } = report;
    /// <summary>The exception for a failed preparation. A cancelled one carries its report in <c>Data</c>.</summary>
    internal static Exception From(uint status, string message, GeometryDiagnosticReport? report, CancellationToken token) =>
        status == 7 ? new OperationCanceledException(message, token) { Data = { ["GeometryReport"] = report } }
            : new IfcGeometryException(message, status, report);
}

/// <summary>Physical curve sampling, not a certified final-mesh distance bound.
/// Exceeding MaxSegments excludes the product (strict mode fails); it never
/// weakens the requested sampling.</summary>
public sealed record CurveQualityOptions
{
    /// <summary>Interactive sampling with a 0.5 mm chord error and a 0.35 radian angle limit.</summary>
    public static CurveQualityOptions Adaptive { get; } = new() { ChordErrorMetres = 0.0005, MaxAngleRadians = 0.35 };

    public required double ChordErrorMetres { get; init; }
    public double MaxAngleRadians { get; init; } = 0.1;
    public uint MaxSegments { get; init; } = 4096;
    internal NativeCurveQuality ToNative() => new()
    {
        AbiVersion = 1, DescriptorSize = 32, ChordErrorMetres = ChordErrorMetres,
        MaxAngleRadians = MaxAngleRadians, MaxSegments = MaxSegments,
    };
}

[StructLayout(LayoutKind.Sequential)]
internal struct NativeCurveQuality
{
    public uint AbiVersion, DescriptorSize;
    public double ChordErrorMetres, MaxAngleRadians;
    public uint MaxSegments, Reserved;
}

[StructLayout(LayoutKind.Sequential)]
internal unsafe struct NativeGeometryOptions
{
    public uint AbiVersion, DescriptorSize, Flags, Workers, Instancing, Mode;
    public ulong DiagnosticCapacity;
    public uint Selected, Reserved;
    public ulong* ExpressIds;
    public ulong ExpressIdCount;
    public NativeCurveQuality* CurveQuality;
}

[StructLayout(LayoutKind.Sequential)]
internal unsafe struct NativeGeometryOptionsV2
{
    public NativeGeometryOptions Base;
    public uint SelectorFlags, Reserved;
    public byte* Identifier;
    public ulong IdentifierLength, ContextId;
    public double TargetScale;
}

/// <summary>Products with a body to build, how many are present and how many are missing.
/// Counted with diagnostics off too; <see cref="GeometryDiagnosticMode.BestEffort"/> gives the reasons.</summary>
public readonly record struct GeometryProductCounts(ulong WithBody, ulong Emitted, ulong LeftOut)
{
    /// <summary>Hosts with at least one failed opening cut, including partially cut hosts.</summary>
    public ulong OpeningFallbacks { get; init; }
}

// The v2 descriptor keeps its three original counts. Additional counters
// come from accessors on the corresponding native owner.
[StructLayout(LayoutKind.Sequential)]
internal readonly record struct NativeProductCounts(ulong WithBody, ulong Emitted, ulong LeftOut)
{
    internal GeometryProductCounts Copy(ulong fallbacks) =>
        new(WithBody, Emitted, LeftOut) { OpeningFallbacks = fallbacks };
}

public sealed record GeometryOptions
{
    public bool Building { get; init; } = true;
    public bool Analytical { get; init; }
    public bool Voids { get; init; }
    public bool SubtractOpenings { get; init; } = true;
    public bool CoordinateToOrigin { get; init; } = true;
    public bool IncludeBounds { get; init; } = true;
    public bool IncludeNormals { get; init; } = true;
    /// <summary>Split vertices at creases over 30 degrees when normals are included. Off by default.</summary>
    public bool CreaseNormals { get; init; }
    /// <summary>Null leaves IDs unrestricted; an empty list selects no products.</summary>
    public IReadOnlyList<ulong>? ExpressIds { get; init; }
    /// <summary>Whole root RepresentationIdentifier, compared ignoring ASCII case. All selectors must match one root.</summary>
    public string? Representation { get; init; }
    /// <summary>Positive EXPRESS ID of the root's direct representation context.</summary>
    public ulong? ContextId { get; init; }
    /// <summary>Exact positive finite TargetScale of the root's geometric subcontext.</summary>
    public double? TargetScale { get; init; }
    /// <summary>Types are unioned, then intersected with ExpressIds and scopes.</summary>
    public IReadOnlyList<string>? EntityTypes { get; init; }
    public bool IncludeSubtypes { get; init; } = true;
    public GeometryDiagnosticMode Diagnostics { get; init; }
    public ulong DiagnosticCapacity { get; init; }
    /// <summary>Defaults to adaptive sampling. Explicit null selects legacy sampling in file units.
    /// Fixed for the batch iterator's cache lifetime.</summary>
    public CurveQualityOptions? CurveQuality { get; init; } = CurveQualityOptions.Adaptive;
    /// <summary>Native threads including the caller's, up to 32. Zero chooses from the machine
    /// and the model. The result does not depend on it.</summary>
    public uint Workers { get; init; }
    internal bool HasSelector => Representation is not null || ContextId.HasValue || TargetScale.HasValue;
    private static readonly UTF8Encoding StrictUtf8 = new(false, true);
    internal void ValidateSelector()
    {
        if (Representation is not null && (string.IsNullOrWhiteSpace(Representation) || Representation.Contains('\0')))
            throw new ArgumentException("Representation must be nonblank and contain no NUL.", nameof(Representation));
        if (ContextId == 0) throw new ArgumentOutOfRangeException(nameof(ContextId));
        if (TargetScale is double scale && (!double.IsFinite(scale) || scale <= 0))
            throw new ArgumentOutOfRangeException(nameof(TargetScale));
    }
    internal byte[]? EncodeIdentifier()
    {
        ValidateSelector();
        return Representation is null ? null : StrictUtf8.GetBytes(Representation);
    }
    /// <summary>Pin both arrays and keep quality alive until the native call returns. Null count means unrestricted.</summary>
    internal unsafe NativeGeometryOptionsV2 ToNative(ulong* ids, int? count, NativeCurveQuality* quality,
        byte* identifier, int identifierLength) => new()
    {
        Base = new()
        {
            AbiVersion = HasSelector ? 2u : 1u,
            DescriptorSize = (uint)(HasSelector ? sizeof(NativeGeometryOptionsV2) : sizeof(NativeGeometryOptions)),
            Flags = Flags, Workers = Workers, Mode = (uint)Diagnostics, DiagnosticCapacity = DiagnosticCapacity,
            Selected = count.HasValue ? 1u : 0u, ExpressIds = ids, ExpressIdCount = (ulong)(count ?? 0),
            CurveQuality = CurveQuality is null ? null : quality,
        },
        SelectorFlags = (Representation is null ? 0u : 1) | (ContextId.HasValue ? 2u : 0) | (TargetScale.HasValue ? 4u : 0),
        Identifier = identifier, IdentifierLength = (ulong)identifierLength,
        ContextId = ContextId ?? 0, TargetScale = TargetScale ?? 0,
    };
    internal GeometryOptions OwnedCopy() => this with
    {
        ExpressIds = ExpressIds is null ? null : Array.AsReadOnly(ExpressIds.ToArray()),
        EntityTypes = EntityTypes is null ? null : Array.AsReadOnly(EntityTypes.ToArray()),
    };
    internal uint Flags => (Building ? 0x08u : 0) | (Analytical ? 0x10u : 0) |
        (Voids ? 0x400u : 0) | (SubtractOpenings ? 0x20u : 0) |
        (CoordinateToOrigin ? 0x40u : 0) | (IncludeBounds ? 0x80u : 0) |
        (IncludeNormals ? 0x100u : 0) |
        (IncludeNormals && CreaseNormals ? 0x1000u : 0);
}

[StructLayout(LayoutKind.Sequential)]
internal struct RenderDescriptor
{
    internal const uint Version = 2;
    public uint AbiVersion, DescriptorSize, FeatureFlags, VertexStride;
    public uint GeometryCount, InstanceCount, BatchCount, MaterialCount, EntityCount, Reserved;
    public NativeSpan GeometryVertexOffsets, GeometryVertexCounts, GeometryIndexOffsets, GeometryIndexCounts;
    public NativeSpan GeometryBounds, GeometryRepresentationItemIds;
    public NativeSpan InstanceGeometryIndices, InstanceMaterialIndices, InstanceEntityIndices, InstanceMatrices, InstanceFlags;
    public NativeSpan BatchGeometryIndices, BatchMaterialIndices, BatchInstanceOffsets, BatchInstanceCounts, BatchFlags;
    public NativeSpan MaterialRgba, MaterialNameData, MaterialNameOffsets, EntityExpressIds, EntityTypeIds;
    public NativeSpan ModelOrigin, WorldFromModel, ModelBounds, VertexChunks, IndexChunks;
    public NativeSpan GeometryVertexChunkIndices, GeometryIndexChunkIndices;
    public NativeProductCounts Products;
}

/// <summary>Owned managed copies. Coordinates are metres; matrices are column-major.</summary>
public sealed record GeometrySnapshot
{
    /// <summary>Preparation provenance; absent for manually assembled snapshots.</summary>
    public GeometryOptions? PreparationOptions { get; init; }
    public GeometryDiagnosticReport? Report { get; init; }
    /// <summary>For a batch, the products since the batch before it.</summary>
    public GeometryProductCounts Products { get; init; }
    public ulong OwnerGeneration { get; init; }
    public ulong RenderedRevision { get; init; }
    /// <summary>Owner revision at copy time, or null if unavailable.</summary>
    public ulong? ContentRevision { get; init; }
    /// <summary>Whether the live owner had moved on when this snapshot was copied.</summary>
    public bool IsStale { get; init; }
    public required uint VertexStride { get; init; }
    public required uint[] GeometryVertexOffsets { get; init; }
    public required uint[] GeometryVertexCounts { get; init; }
    public required uint[] GeometryIndexOffsets { get; init; }
    public required uint[] GeometryIndexCounts { get; init; }
    public required uint[] GeometryVertexChunkIndices { get; init; }
    public required uint[] GeometryIndexChunkIndices { get; init; }
    public required float[] GeometryBounds { get; init; }
    public required ulong[] GeometryRepresentationItemIds { get; init; }
    public required float[][] VertexChunks { get; init; }
    public required uint[][] IndexChunks { get; init; }
    public required uint[] InstanceGeometryIndices { get; init; }
    public required uint[] InstanceMaterialIndices { get; init; }
    public required uint[] InstanceEntityIndices { get; init; }
    public required float[] InstanceMatrices { get; init; }
    public required byte[] InstanceFlags { get; init; }
    public required uint[] BatchGeometryIndices { get; init; }
    public required uint[] BatchMaterialIndices { get; init; }
    public required uint[] BatchInstanceOffsets { get; init; }
    public required uint[] BatchInstanceCounts { get; init; }
    public required byte[] BatchFlags { get; init; }
    public required float[] MaterialRgba { get; init; }
    public required string[] MaterialNames { get; init; }
    public required ulong[] EntityExpressIds { get; init; }
    public required ushort[] EntityTypeIds { get; init; }
    public required double[] ModelOrigin { get; init; }
    public required double[] WorldFromModel { get; init; }
    public required float[] ModelBounds { get; init; }
    public string Units => "metres";

    /// <summary>Index the drawn triangles in world metres. Keep the vertex and index chunks unchanged while in use.</summary>
    public IfcRayIndex CreateRayIndex() => IfcRayIndex.Create([this]);
}

/// <summary>Native payload and retained requested allocation bytes, excluding allocator bookkeeping.</summary>
public readonly record struct GeometryMemoryStats(ulong DataBytes, ulong AllocatedBytes);

/// <summary>Owns geometry independently of the source model. Dispose to release native arrays.
/// The geometry does not change, so any number of threads may read it.</summary>
public sealed partial class IfcPreparedGeometry : IDisposable
{
    private readonly GeometryHandle handle;
    private readonly GeometryOptions? options;
    public GeometryDiagnosticReport? Report { get; }
    /// <summary>Check <see cref="GeometryProductCounts.LeftOut"/>: it is not zero when geometry is missing.</summary>
    public GeometryProductCounts Products { get; }
    internal IfcPreparedGeometry(GeometryHandle handle, GeometryDiagnosticReport? report = null, GeometryOptions? options = null)
    {
        this.handle = handle; Report = report;
        this.options = options;
        Products = Native.ReadDescriptor<RenderDescriptor>(Native.GeometryDescriptor(handle), RenderDescriptor.Version).Products
            .Copy(Native.GeometryOpeningFallbacks(handle));
    }
    public void Dispose()
    {
        lock (rayGate)
        {
            disposed = true;
            rayIndex = null;
            handle.Dispose();
        }
    }
    /// <summary>For native readers (clash detection); SafeHandle marshalling keeps it alive per call.</summary>
    internal GeometryHandle Handle => handle;
    public GeometryMemoryStats GetMemoryStats()
    {
        Native.Check(Native.GeometryMemory(handle, out var data, out var allocated));
        return new(data, allocated);
    }
    internal GeometryProvenance Provenance { get; set; }

    public GeometrySnapshot CopySnapshot() => CopySnapshot(null);

    internal GeometrySnapshot CopySnapshot(Action<long>? reserveBytes)
    {
        using var lease = new HandleLease(handle);
        return Provenance.Stamp(CopySnapshot(Native.GeometryDescriptor(handle), Products.OpeningFallbacks, Report, reserveBytes, options));
    }
    internal static GeometrySnapshot CopySnapshot(nint pointer, ulong openingFallbacks, GeometryDiagnosticReport? report = null,
        Action<long>? reserveBytes = null, GeometryOptions? preparationOptions = null)
    {
        if (pointer == 0) throw new IfcException("Native geometry descriptor is missing.");
        var d = Native.ReadDescriptor<RenderDescriptor>(pointer, RenderDescriptor.Version);
        if (d.Reserved != 0 || (d.FeatureFlags & ~1u) != 0)
            throw new IfcException("Incompatible native geometry descriptor.");
        reserveBytes?.Invoke(SnapshotBytes(d, report, preparationOptions));
        var names = Native.Copy<byte>(d.MaterialNameData);
        var offsets = Native.Copy<uint>(d.MaterialNameOffsets);
        if (offsets.Length != checked((int)d.MaterialCount + 1) || offsets[0] != 0 || offsets[^1] != names.Length)
            throw new IfcException("Invalid material name offsets.");
        var materialNames = new string[d.MaterialCount];
        for (var i = 0; i < materialNames.Length; i++)
        {
            if (offsets[i] > offsets[i + 1]) throw new IfcException("Invalid material name offsets.");
            materialNames[i] = System.Text.Encoding.UTF8.GetString(names, checked((int)offsets[i]), checked((int)(offsets[i + 1] - offsets[i])));
        }
        return new GeometrySnapshot
        {
            PreparationOptions = preparationOptions,
            Report = report,
            Products = d.Products.Copy(openingFallbacks),
            VertexStride = d.VertexStride,
            GeometryVertexOffsets = Native.Copy<uint>(d.GeometryVertexOffsets), GeometryVertexCounts = Native.Copy<uint>(d.GeometryVertexCounts),
            GeometryIndexOffsets = Native.Copy<uint>(d.GeometryIndexOffsets), GeometryIndexCounts = Native.Copy<uint>(d.GeometryIndexCounts),
            GeometryVertexChunkIndices = Native.Copy<uint>(d.GeometryVertexChunkIndices), GeometryIndexChunkIndices = Native.Copy<uint>(d.GeometryIndexChunkIndices),
            GeometryBounds = Native.Copy<float>(d.GeometryBounds), GeometryRepresentationItemIds = Native.Copy<ulong>(d.GeometryRepresentationItemIds),
            VertexChunks = CopyChunks<float>(d.VertexChunks), IndexChunks = CopyChunks<uint>(d.IndexChunks),
            InstanceGeometryIndices = Native.Copy<uint>(d.InstanceGeometryIndices), InstanceMaterialIndices = Native.Copy<uint>(d.InstanceMaterialIndices),
            InstanceEntityIndices = Native.Copy<uint>(d.InstanceEntityIndices), InstanceMatrices = Native.Copy<float>(d.InstanceMatrices), InstanceFlags = Native.Copy<byte>(d.InstanceFlags),
            BatchGeometryIndices = Native.Copy<uint>(d.BatchGeometryIndices), BatchMaterialIndices = Native.Copy<uint>(d.BatchMaterialIndices),
            BatchInstanceOffsets = Native.Copy<uint>(d.BatchInstanceOffsets), BatchInstanceCounts = Native.Copy<uint>(d.BatchInstanceCounts), BatchFlags = Native.Copy<byte>(d.BatchFlags),
            MaterialRgba = Native.Copy<float>(d.MaterialRgba), MaterialNames = materialNames,
            EntityExpressIds = Native.Copy<ulong>(d.EntityExpressIds), EntityTypeIds = Native.Copy<ushort>(d.EntityTypeIds),
            ModelOrigin = Native.Copy<double>(d.ModelOrigin), WorldFromModel = Native.Copy<double>(d.WorldFromModel), ModelBounds = Native.Copy<float>(d.ModelBounds),
        };
    }

    // Estimate retained managed bytes from the descriptor before allocating the snapshot.
    // Include array/object headers, string storage and the preparation's explicit selection.
    private static long SnapshotBytes(RenderDescriptor d, GeometryDiagnosticReport? report, GeometryOptions? options)
    {
        static long ArrayBytes(NativeSpan span, int stride) => 24 + checked((long)span.Length * stride);
        static long ChunkBytes(NativeSpan chunks)
        {
            var bytes = ArrayBytes(chunks, IntPtr.Size);
            foreach (var chunk in Native.ReadSpan<NativeSpan>(chunks)) bytes += ArrayBytes(chunk, sizeof(uint));
            return bytes;
        }
        static long TextBytes(string? text) => text is null ? 0 : 24L + (text.Length + 1L) * sizeof(char);

        var bytes = 256 + ArrayBytes(d.GeometryVertexOffsets, 4) + ArrayBytes(d.GeometryVertexCounts, 4) +
            ArrayBytes(d.GeometryIndexOffsets, 4) + ArrayBytes(d.GeometryIndexCounts, 4) +
            ArrayBytes(d.GeometryVertexChunkIndices, 4) + ArrayBytes(d.GeometryIndexChunkIndices, 4) +
            ArrayBytes(d.GeometryBounds, 4) + ArrayBytes(d.GeometryRepresentationItemIds, 8) +
            ChunkBytes(d.VertexChunks) + ChunkBytes(d.IndexChunks) +
            ArrayBytes(d.InstanceGeometryIndices, 4) + ArrayBytes(d.InstanceMaterialIndices, 4) +
            ArrayBytes(d.InstanceEntityIndices, 4) + ArrayBytes(d.InstanceMatrices, 4) + ArrayBytes(d.InstanceFlags, 1) +
            ArrayBytes(d.BatchGeometryIndices, 4) + ArrayBytes(d.BatchMaterialIndices, 4) +
            ArrayBytes(d.BatchInstanceOffsets, 4) + ArrayBytes(d.BatchInstanceCounts, 4) + ArrayBytes(d.BatchFlags, 1) +
            ArrayBytes(d.MaterialRgba, 4) + ArrayBytes(d.MaterialNameData, 2) + (32L + IntPtr.Size) * d.MaterialCount +
            ArrayBytes(d.EntityExpressIds, 8) + ArrayBytes(d.EntityTypeIds, 2) +
            ArrayBytes(d.ModelOrigin, 8) + ArrayBytes(d.WorldFromModel, 8) + ArrayBytes(d.ModelBounds, 4) +
            8L * (options?.ExpressIds?.Count ?? 0) + TextBytes(options?.Representation);
        if (report is null) return bytes;
        bytes += 1024 + TextBytes(report.Mode) + TextBytes(report.Failure) + TextBytes(report.FailureProductId) +
            TextBytes(report.FailureItemId) + TextBytes(report.Counts.GetRawText());
        foreach (var row in report.Records)
            bytes += 96 + TextBytes(row.ProductId) + TextBytes(row.ItemId) + TextBytes(row.SourceId) +
                TextBytes(row.SubId) + TextBytes(row.Reason) + TextBytes(row.Detail) + TextBytes(row.Origin);
        return bytes;
    }

    private static T[][] CopyChunks<T>(NativeSpan span) where T : unmanaged => Native.Copy<NativeSpan>(span).Select(Native.Copy<T>).ToArray();
}
