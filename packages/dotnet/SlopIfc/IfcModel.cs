using System.Text;
using System.Text.Json;

namespace SlopIfc;

public enum IfcValueKind : byte { Omitted, Derived, Integer, Real, String, Enumeration, Reference, List, TypedWrapper, Binary }
/// <summary>An owned value descriptor. Query child paths explicitly to avoid eager graph decoding.</summary>
public sealed record IfcValue(IfcValueKind Kind, ulong ChildCount, long Integer, double Real,
    string Text, ulong ReferenceId, byte[] Binary, ulong BitLength);

/// <summary>A concrete IFC type and its exact instance count. The edit reader assigns model-local IDs to opaque types.
/// The eager reader reports uint.MaxValue for such types.</summary>
public sealed record IfcTypeSummary(string Type, ulong Count, uint TypeId);

/// <summary>Identity reference; metadata and attributes are fetched only when requested.
/// Resolves through the reader that produced it (an <see cref="IfcModel"/> or an <see cref="IfcEditedModel"/>).</summary>
public readonly struct IfcEntityRef
{
    private readonly IEntityBackend owner;
    public ulong ExpressId { get; }
    internal IfcEntityRef(IEntityBackend owner, ulong id) { this.owner = owner; ExpressId = id; }
    private IEntityBackend Owner => owner ?? throw new InvalidOperationException("Uninitialized entity reference.");
    public string TypeName => Owner.EntityTypeName(ExpressId);
    public uint TypeId => Owner.EntityTypeId(ExpressId);
    public string? GlobalId => Owner.EntityGlobalId(ExpressId);
    public uint AttributeCount => Owner.EntityAttributeCount(ExpressId);
    public bool IsA(string typeName) => Owner.IsA(ExpressId, typeName);
    public string GetAttributeName(ulong index) => Owner.AttributeName(ExpressId, index);
    public IfcValue GetAttribute(params ulong[] path) => Owner.Value(ExpressId, path);
}

/// <summary>The per-entity reads behind <see cref="IfcEntityRef"/>.</summary>
internal interface IEntityBackend
{
    string EntityTypeName(ulong id);
    uint EntityTypeId(ulong id);
    uint EntityAttributeCount(ulong id);
    string? EntityGlobalId(ulong id);
    bool IsA(ulong id, string typeName);
    string AttributeName(ulong id, ulong index);
    IfcValue Value(ulong id, ulong[] path);
}

internal sealed class EntityList(IEntityBackend owner, ulong[] ids) : IReadOnlyList<IfcEntityRef>
{
    public int Count => ids.Length;
    public IfcEntityRef this[int index] => new(owner, ids[index]);
    public IEnumerator<IfcEntityRef> GetEnumerator() { foreach (var id in ids) yield return new(owner, id); }
    System.Collections.IEnumerator System.Collections.IEnumerable.GetEnumerator() => GetEnumerator();
}

/// <summary>Owned typed columns. Text columns are copied as UTF-8 and decoded on request.</summary>
public sealed class IfcMetadata
{
    public ulong[] ExpressIds { get; }
    public uint[] TypeIds { get; }
    public uint[] AttributeCounts { get; }
    private readonly byte[][] typeNames;
    private readonly byte[]?[] guids;
    internal IfcMetadata(NativeEntity[] rows)
    {
        ExpressIds = new ulong[rows.Length]; TypeIds = new uint[rows.Length]; AttributeCounts = new uint[rows.Length];
        typeNames = new byte[rows.Length][]; guids = new byte[rows.Length][];
        uint previousType = uint.MaxValue;
        byte[] previousName = [];
        NativeSpan previousSource = default;
        for (var i = 0; i < rows.Length; i++)
        {
            rows[i].Validate();
            ExpressIds[i] = rows[i].Id; TypeIds[i] = rows[i].TypeId; AttributeCounts[i] = rows[i].AttributeCount;
            // Interned adjacent names share one private owned copy. Pointer and
            // length also preserve authored spelling for source-backed records.
            // Unknown IDs can denote unrelated extensions; always copy them.
            typeNames[i] = rows[i].TypeId != uint.MaxValue && rows[i].TypeId == previousType &&
                rows[i].TypeName.Pointer == previousSource.Pointer && rows[i].TypeName.Length == previousSource.Length
                ? previousName : Native.Copy<byte>(rows[i].TypeName);
            previousType = rows[i].TypeId;
            previousName = typeNames[i];
            previousSource = rows[i].TypeName;
            guids[i] = rows[i].Guid.Pointer == 0 ? null : Native.Copy<byte>(rows[i].Guid);
        }
    }
    public string GetTypeName(int index) => Encoding.UTF8.GetString(typeNames[index]);
    public string? GetGlobalId(int index) => guids[index] is { } guid ? Encoding.UTF8.GetString(guid) : null;
}

/// <summary>Owns an IFC parser. Operations on one model are serialized; independent models may run concurrently.</summary>
public sealed partial class IfcModel : IIfcReader, IEntityBackend
{
    private static long nextGeneration;
    public IfcGeometryRevision GeometryRevision { get; } = new((1UL << 63) | unchecked((ulong)Interlocked.Increment(ref nextGeneration)), 0);
    private readonly ModelHandle handle;
    private readonly object gate = new();
    private bool disposed;
    private SemanticContextHandle? semanticContext;
    private IfcModel(nint pointer) => handle = new(pointer);
    public static unsafe IfcModel Open(string path)
    {
        ArgumentException.ThrowIfNullOrEmpty(path);
        var bytes = Encoding.UTF8.GetBytes(path);
        fixed (byte* p = bytes) { Native.Check(Native.OpenPath(p, (ulong)bytes.Length, out var model)); return new(model); }
    }
    public static unsafe IfcModel Open(ReadOnlySpan<byte> bytes)
    {
        fixed (byte* p = bytes) { Native.Check(Native.OpenBytes(p, (ulong)bytes.Length, out var model)); return new(model); }
    }
    /// <summary>Starts an independent edit session over the exact opening bytes of this reader.</summary>
    public IfcEditModel BeginEditing(ulong memoryCapBytes = 0, CancellationToken cancellationToken = default) =>
        WithLease(file => IfcEditModel.Attach(file, memoryCapBytes, cancellationToken));
    /// <summary>Hybrid attach of a frozen base (see <see cref="IfcEditBase.Attach"/>).</summary>
    internal uint AttachNative(ulong memoryCapBytes, CancellationToken cancellationToken, out nint model, out nint error)
    {
        (var status, model, error) = WithLease(file =>
            (IfcEditModel.AttachNative(file, memoryCapBytes, cancellationToken, out var attached, out var failure), attached, failure));
        return status;
    }
    /// <summary>Runs <paramref name="action"/> on the open handle under a lease, outside the gate.</summary>
    private T WithLease<T>(Func<ModelHandle, T> action)
    {
        HandleLease lease;
        lock (gate)
        {
            CheckOpen();
            lease = new HandleLease(handle);
        }
        using (lease) return action(handle);
    }
    public void Dispose()
    {
        lock (gate) { disposed = true; semanticContext?.Dispose(); semanticContext = null; handle.Dispose(); }
    }
    private void CheckOpen() => ObjectDisposedException.ThrowIf(disposed, this);
    public ulong Count { get { lock (gate) { using var lease = new HandleLease(handle); CheckOpen(); Native.Check(Native.Count(handle, out var count)); return count; } } }
    public string Schema { get { lock (gate) { using var lease = new HandleLease(handle); CheckOpen(); Native.Check(Native.Schema(handle, out var text)); return text.Decode(); } } }
    /// <summary>Reads concrete type counts from the parser's type index.
    /// Progress reports zero/total and total/total synchronously under the model lock.</summary>
    public unsafe IReadOnlyList<IfcTypeSummary> GetTypeCounts(CancellationToken cancellationToken = default,
        Action<ulong, ulong>? progress = null)
    {
        lock (gate)
        {
            using var lease = new HandleLease(handle);
            CheckOpen();
            cancellationToken.ThrowIfCancellationRequested();
            Native.Check(Native.Count(handle, out var count));
            progress?.Invoke(0, count);
            CheckOpen();
            cancellationToken.ThrowIfCancellationRequested();
            Native.Check(Native.TypeCounts(handle, null, 0, out var required));
            var rows = new NativeTypeCount[checked((int)required)];
            fixed (NativeTypeCount* output = rows)
                Native.Check(Native.TypeCounts(handle, output, required, out _));
            var types = new IfcTypeSummary[rows.Length];
            for (var i = 0; i < rows.Length; i++)
            {
                cancellationToken.ThrowIfCancellationRequested();
                types[i] = rows[i].Copy();
            }
            if (count != 0) progress?.Invoke(count, count);
            CheckOpen();
            cancellationToken.ThrowIfCancellationRequested();
            Array.Sort(types, (left, right) => StringComparer.Ordinal.Compare(left.Type, right.Type));
            return Array.AsReadOnly(types);
        }
    }
    public IfcEntityRef EntityAt(ulong index)
    {
        lock (gate) { using var lease = new HandleLease(handle); CheckOpen(); Native.Check(Native.EntityAt(handle, index, out var row)); row.Validate(); return new(this, row.Id); }
    }
    public IfcEntityRef? Find(ulong expressId)
    {
        lock (gate)
        {
            using var lease = new HandleLease(handle);
            CheckOpen(); var status = Native.Entity(handle, expressId, out var row);
            if (status == 2) return null;
            Native.Check(status); row.Validate(); return new IfcEntityRef(this, row.Id);
        }
    }
    public unsafe IfcEntityRef? FindByGuid(string guid)
    {
        ArgumentException.ThrowIfNullOrEmpty(guid);
        var bytes = Encoding.UTF8.GetBytes(guid);
        lock (gate)
        {
            using var lease = new HandleLease(handle);
            CheckOpen(); fixed (byte* p = bytes)
            {
                var status = Native.ByGuid(handle, p, (ulong)bytes.Length, out var id);
                if (status == 2) return null;
                Native.Check(status); return new IfcEntityRef(this, id);
            }
        }
    }
    public unsafe IReadOnlyList<IfcEntityRef> QueryType(string typeName, bool includeSubtypes = true)
    {
        lock (gate)
        {
            using var lease = new HandleLease(handle);
            CheckOpen(); return new EntityList(this, QueryTypeIds(typeName, includeSubtypes));
        }
    }
    private unsafe ulong[] QueryTypeIds(string typeName, bool includeSubtypes)
    {
        ArgumentException.ThrowIfNullOrEmpty(typeName);
        var bytes = Encoding.UTF8.GetBytes(typeName);
        fixed (byte* name = bytes)
        {
            Native.Check(Native.QueryType(handle, name, (ulong)bytes.Length, includeSubtypes ? 1u : 0, null, 0, out var count));
            var ids = new ulong[checked((int)count)];
            fixed (ulong* output = ids)
                Native.Check(Native.QueryType(handle, name, (ulong)bytes.Length, includeSubtypes ? 1u : 0, output, count, out _));
            return ids;
        }
    }
    public unsafe IfcMetadata ProjectMetadata(ReadOnlySpan<ulong> expressIds)
    {
        lock (gate)
        {
            using var lease = new HandleLease(handle);
            CheckOpen(); var rows = new NativeEntity[expressIds.Length];
            fixed (ulong* ids = expressIds) fixed (NativeEntity* output = rows)
                Native.Check(Native.Metadata(handle, ids, (ulong)expressIds.Length, output, (ulong)rows.Length));
            return new(rows);
        }
    }
    public unsafe IfcPreparedGeometry PrepareGeometry(GeometryOptions? options = null, CancellationToken cancellationToken = default)
    {
        lock (gate)
        {
            using var lease = new HandleLease(handle);
            CheckOpen(); cancellationToken.ThrowIfCancellationRequested();
            options = (options ?? new()).OwnedCopy();
            var selected = SelectGeometry(options, cancellationToken);
            using var scope = new NativeCancellationScope(cancellationToken);
            var cancellation = scope.Handle;
            if (options.Diagnostics != GeometryDiagnosticMode.Off || options.CurveQuality is not null)
            {
                nint reportedGeometry = 0, nativeReport = 0;
                try
                {
                    var ids = selected?.ToArray();
                    uint status;
                    fixed (ulong* input = ids)
                    {
                        if (options.CurveQuality is { } requested)
                        {
                            var quality = requested.ToNative();
                            status = Native.PrepareGeometryQuality(handle, options.Flags, (uint)options.Diagnostics,
                                options.DiagnosticCapacity, selected is null ? 0u : 1u, input,
                                (ulong)(ids?.Length ?? 0), cancellation, in quality, out reportedGeometry, out nativeReport);
                        }
                        else
                            status = Native.PrepareGeometryReported(handle, options.Flags, (uint)options.Diagnostics,
                                options.DiagnosticCapacity, selected is null ? 0u : 1u, input,
                                (ulong)(ids?.Length ?? 0), cancellation, out reportedGeometry, out nativeReport);
                    }
                    var message = status == 0 ? "" : System.Runtime.InteropServices.Marshal.PtrToStringUTF8(Native.LastError()) ?? "Geometry preparation failed.";
                    GeometryDiagnosticReport? report = null;
                    if (nativeReport != 0)
                    {
                        var reportStatus = Native.GeometryReportJson(nativeReport, out var bytes, out var length);
                        if (reportStatus != 0) throw new IfcGeometryException(message + " Geometry report serialization failed.", reportStatus, null);
                        report = System.Text.Json.JsonSerializer.Deserialize<GeometryDiagnosticReport>(
                            Native.Decode(new NativeSpan { Pointer = bytes, Length = length }),
                            new System.Text.Json.JsonSerializerOptions { PropertyNamingPolicy = System.Text.Json.JsonNamingPolicy.SnakeCaseLower });
                    }
                    if (status == 7)
                    {
                        var error = new OperationCanceledException(message, cancellationToken);
                        error.Data["GeometryReport"] = report;
                        throw error;
                    }
                    if (status != 0) throw new IfcGeometryException(message, status, report);
                    var result = new IfcPreparedGeometry(reportedGeometry, report, options) { Provenance = new(GeometryRevision) };
                    reportedGeometry = 0;
                    return result;
                }
                finally
                {
                    if (reportedGeometry != 0) Native.GeometryClose(reportedGeometry);
                    if (nativeReport != 0) Native.GeometryReportClose(nativeReport);
                }
            }
            nint geometry;
            if (selected is null)
                Native.Check(Native.PrepareGeometry(handle, options.Flags, cancellation, out geometry), cancellationToken);
            else
            {
                var ids = selected.ToArray();
                fixed (ulong* input = ids)
                    Native.Check(Native.PrepareGeometrySelected(handle, options.Flags, input, (ulong)ids.Length, cancellation, out geometry), cancellationToken);
            }
            return new(geometry, options: options) { Provenance = new(GeometryRevision) };
        }
    }
    /// <summary>Prepares copied geometry on demand; the returned iterator must be disposed.</summary>
    public unsafe IfcGeometryBatches PrepareGeometryBatches(GeometryOptions? options = null,
        GeometryBatchOptions? batches = null, CancellationToken cancellationToken = default)
    {
        lock (gate)
        {
            using var lease = new HandleLease(handle);
            CheckOpen(); cancellationToken.ThrowIfCancellationRequested();
            options = (options ?? new()).OwnedCopy();
            var selected = SelectGeometry(options, cancellationToken);
            var ids = selected?.ToArray();
            var native = (batches ?? new()).ToNative(options);
            nint pointer;
            fixed (ulong* input = ids)
            {
                if (options.CurveQuality is { } requested)
                {
                    var quality = requested.ToNative();
                    Native.Check(Native.GeometryIteratorCreateQuality(handle, options.Flags, selected is null ? 0u : 1u,
                        input, (ulong)(ids?.Length ?? 0), in native, in quality, out pointer));
                }
                else
                    Native.Check(Native.GeometryIteratorCreate(handle, options.Flags, selected is null ? 0u : 1u,
                        input, (ulong)(ids?.Length ?? 0), in native, out pointer));
            }
            GeometryIteratorHandle iterator;
            try { iterator = new(pointer, handle, gate); }
            catch { Native.GeometryIteratorClose(pointer); throw; }
            try { return new(iterator, gate, cancellationToken, options) { Provenance = new(GeometryRevision) }; }
            catch { iterator.Dispose(); throw; }
        }
    }
    private HashSet<ulong>? SelectGeometry(GeometryOptions options, CancellationToken cancellationToken)
    {
        if (!Enum.IsDefined(options.Diagnostics) || (options.Diagnostics == GeometryDiagnosticMode.Off && options.DiagnosticCapacity != 0))
            throw new ArgumentException("Diagnostic capacity requires a valid enabled diagnostic mode.", nameof(options));
        HashSet<ulong>? selected = options.ExpressIds is null ? null : new(options.ExpressIds);
        if (options.EntityTypes is not null)
        {
            var typed = new HashSet<ulong>();
            foreach (var type in options.EntityTypes)
            {
                cancellationToken.ThrowIfCancellationRequested();
                typed.UnionWith(QueryTypeIds(type, options.IncludeSubtypes));
            }
            if (selected is null) selected = typed;
            else selected.IntersectWith(typed);
        }
        return selected;
    }
    /// <summary>Owned partial instance-validation report, not proof of conformance.
    /// Does not recheck STEP syntax. IDs are decimal strings; cancellation returns a partial report.
    /// Work budget counts indexed/validated records, excluding parsing, and is not a time limit.</summary>
    public JsonElement Validate(uint maxDiagnostics = 1000, ulong? workBudget = null, CancellationToken cancellationToken = default)
    {
        lock (gate)
        {
            using var lease = new HandleLease(handle);
            CheckOpen();
            using var cancellation = new NativeCancellationScope(cancellationToken);
            Native.Check(Native.Validate(handle, maxDiagnostics, workBudget ?? 0, workBudget.HasValue ? 1u : 0u, cancellation.Handle, out var report));
            try
            {
                Native.Check(Native.ValidationJson(report, out var text));
                using var document = JsonDocument.Parse(text.Decode());
                return document.RootElement.Clone();
            }
            finally { Native.ValidationClose(report); }
        }
    }
    /// <summary>Owned map metadata; does not change geometry. Check operation status.
    /// Matrices are column-major doubles and output target MapUnit coordinates.</summary>
    public JsonElement GetGeoreferencing()
    {
        lock (gate)
        {
            using var lease = new HandleLease(handle);
            CheckOpen();
            Native.Check(Native.Georeferencing(handle, out var report));
            try
            {
                Native.Check(Native.GeoreferencingJson(report, out var text));
                using var document = JsonDocument.Parse(text.Decode());
                return document.RootElement.Clone();
            }
            finally { Native.GeoreferencingClose(report); }
        }
    }

    // Cumulative phase timings for the host benchmark, read through reflection (no public API contract).
    private long semanticContextTicks, semanticExtractTicks, semanticJsonTicks;

    /// <summary>Owned authored semantic data, with decimal-string IDs and integers.
    /// Empty IDs select none. Type assignments retain provenance; values are not merged or converted.</summary>
    public unsafe JsonElement QuerySemantics(ReadOnlySpan<ulong> expressIds, bool includeType = true)
    {
        lock (gate)
        {
            using var lease = new HandleLease(handle);
            CheckOpen();
            var semantic = SemanticContext();
            using var contextLease = new HandleLease(semantic);
            fixed (ulong* ids = expressIds)
            {
                var extractStart = System.Diagnostics.Stopwatch.GetTimestamp();
                Native.Check(Native.SemanticQuery(semantic, ids, (ulong)expressIds.Length, includeType ? 1u : 0u, out var result));
                try
                {
                    Native.Check(Native.SemanticJson(result, out var pointer, out var length));
                    semanticExtractTicks += System.Diagnostics.Stopwatch.GetTimestamp() - extractStart;
                    var jsonStart = System.Diagnostics.Stopwatch.GetTimestamp();
                    using var document = JsonDocument.Parse(new ReadOnlySpan<byte>((void*)pointer, checked((int)length)).ToArray(), new JsonDocumentOptions { MaxDepth = 256 });
                    semanticJsonTicks += System.Diagnostics.Stopwatch.GetTimestamp() - jsonStart;
                    return document.RootElement.Clone();
                }
                finally { Native.SemanticResultClose(result); }
            }
        }
    }

    /// <summary>Owned exact analytic candidates in world metres. Empty IDs select none.</summary>
    public JsonElement QueryAnalytic(ReadOnlySpan<ulong> expressIds, AnalyticKinds kinds = AnalyticKinds.All)
    {
        using var document = QueryAnalyticDocument(expressIds, kinds);
        return document.RootElement.Clone();
    }

    // A2 can consume the document synchronously without cloning the JSON DOM.
    internal unsafe JsonDocument QueryAnalyticDocument(ReadOnlySpan<ulong> expressIds, AnalyticKinds kinds)
    {
        if ((kinds & ~AnalyticKinds.All) != 0) throw new ArgumentOutOfRangeException(nameof(kinds));
        lock (gate)
        {
            using var lease = new HandleLease(handle);
            CheckOpen();
            Native.Check(Native.AnalyticContextCreate(handle, out var pointer));
            AnalyticContextHandle context;
            try { context = new(pointer, handle); }
            catch { Native.AnalyticContextClose(pointer); throw; }
            using (context)
            fixed (ulong* ids = expressIds)
            {
                Native.Check(Native.AnalyticQuery(context, ids, (ulong)expressIds.Length, (uint)kinds, out var result));
                try
                {
                    Native.Check(Native.AnalyticJson(result, out var json, out var length));
                    return JsonDocument.Parse(new ReadOnlySpan<byte>((void*)json, checked((int)length)).ToArray(), new JsonDocumentOptions { MaxDepth = 256 });
                }
                finally { Native.AnalyticResultClose(result); }
            }
        }
    }

    /// <summary>The same selection as <see cref="QuerySemantics"/>, decoded from semantic binary format 1
    /// without a JSON DOM. Cancellation is polled while the relation index builds and between products.</summary>
    public unsafe IfcSemanticBatch QuerySemanticBatch(ReadOnlySpan<ulong> expressIds, bool includeType = true, CancellationToken cancellationToken = default)
    {
        lock (gate)
        {
            using var lease = new HandleLease(handle);
            CheckOpen();
            cancellationToken.ThrowIfCancellationRequested();
            var context = SemanticContext();
            using var contextLease = new HandleLease(context);
            using var cancellation = cancellationToken.CanBeCanceled ? new NativeCancellationScope(cancellationToken) : null;
            fixed (ulong* ids = expressIds)
            {
                var extractStart = System.Diagnostics.Stopwatch.GetTimestamp();
                var token = cancellation?.Handle.DangerousGetHandle() ?? 0;
                Native.Check(Native.SemanticQueryBinary(context, ids, (ulong)expressIds.Length, includeType ? 1u : 0u, token, out var result), cancellationToken);
                try
                {
                    Native.Check(Native.SemanticBinary(result, out var pointer, out var length));
                    semanticExtractTicks += System.Diagnostics.Stopwatch.GetTimestamp() - extractStart;
                    return new IfcSemanticBatch(new ReadOnlySpan<byte>((void*)pointer, checked((int)length)).ToArray());
                }
                finally { Native.SemanticResultClose(result); }
            }
        }
    }

    private SemanticContextHandle SemanticContext()
    {
        if (semanticContext is null)
        {
            var contextStart = System.Diagnostics.Stopwatch.GetTimestamp();
            Native.Check(Native.SemanticContextCreate(handle, out var context));
            semanticContextTicks += System.Diagnostics.Stopwatch.GetTimestamp() - contextStart;
            try { semanticContext = new(context, handle); }
            catch { Native.SemanticContextClose(context); throw; }
        }
        return semanticContext;
    }

    private NativeEntity Entity(ulong id)
    {
        CheckOpen(); Native.Check(Native.Entity(handle, id, out var row)); row.Validate(); return row;
    }
    string IEntityBackend.EntityTypeName(ulong id) => EntityTypeName(id);
    uint IEntityBackend.EntityTypeId(ulong id) => EntityTypeId(id);
    uint IEntityBackend.EntityAttributeCount(ulong id) => EntityAttributeCount(id);
    string? IEntityBackend.EntityGlobalId(ulong id) => EntityGlobalId(id);
    bool IEntityBackend.IsA(ulong id, string typeName) => IsA(id, typeName);
    string IEntityBackend.AttributeName(ulong id, ulong index) => AttributeName(id, index);
    IfcValue IEntityBackend.Value(ulong id, ulong[] path) => Value(id, path);
    internal string EntityTypeName(ulong id) { lock (gate) { using var lease = new HandleLease(handle); return Native.Decode(Entity(id).TypeName); } }
    internal uint EntityTypeId(ulong id) { lock (gate) return Entity(id).TypeId; }
    internal uint EntityAttributeCount(ulong id) { lock (gate) return Entity(id).AttributeCount; }
    internal string? EntityGlobalId(ulong id) { lock (gate) { using var lease = new HandleLease(handle); var row = Entity(id); return row.Guid.Pointer == 0 ? null : Native.Decode(row.Guid); } }
    internal (uint TypeId, uint AttributeCount, string? TypeName, string? GlobalId) DescribeIdentity(ulong id)
    {
        lock (gate)
        {
            using var lease = new HandleLease(handle);
            var row = Entity(id);
            return (row.TypeId, row.AttributeCount, row.TypeId == uint.MaxValue ? Native.Decode(row.TypeName) : null,
                row.Guid.Pointer == 0 ? null : Native.Decode(row.Guid));
        }
    }
    internal unsafe bool IsA(ulong id, string typeName)
    {
        ArgumentException.ThrowIfNullOrEmpty(typeName); var bytes = Encoding.UTF8.GetBytes(typeName);
        lock (gate) { using var lease = new HandleLease(handle); CheckOpen(); fixed (byte* name = bytes) { Native.Check(Native.IsA(handle, id, name, (ulong)bytes.Length, out var result)); return result != 0; } }
    }
    internal string AttributeName(ulong id, ulong index)
    {
        lock (gate) { using var lease = new HandleLease(handle); CheckOpen(); Native.Check(Native.AttributeName(handle, id, index, out var name)); return name.Decode(); }
    }
    internal unsafe IfcValue Value(ulong id, ulong[] path)
    {
        ArgumentNullException.ThrowIfNull(path);
        if (path.Length == 0) throw new ArgumentException("An attribute index is required.", nameof(path));
        lock (gate) { using var lease = new HandleLease(handle); CheckOpen(); fixed (ulong* p = path) { Native.Check(Native.Value(handle, id, p, (ulong)path.Length, out var value)); return value.Copy(); } }
    }
}
