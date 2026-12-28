using System.Collections.Concurrent;
using System.Text;
using System.Text.Json;

namespace SlopIfc;

public enum IfcValueKind : byte { Omitted, Derived, Integer, Real, String, Enumeration, Reference, List, TypedWrapper, Binary }
/// <summary>An owned value descriptor. Query child paths explicitly to avoid eager graph decoding.</summary>
public sealed record IfcValue(IfcValueKind Kind, ulong ChildCount, long Integer, double Real,
    string Text, ulong ReferenceId, byte[] Binary, ulong BitLength)
{
    private readonly string text = Text;
    private byte[]? rawTextStorage;
    private bool hasInvalidUtf8;

    private IfcValue(IfcValueKind kind, ulong childCount, long integer, double real,
        string text, ulong referenceId, byte[] binary, ulong bitLength, byte[]? rawTextStorage)
        : this(kind, childCount, integer, real, text, referenceId, binary, bitLength)
    {
        this.rawTextStorage = rawTextStorage;
        hasInvalidUtf8 = rawTextStorage is not null;
    }

    public string Text
    {
        get => text;
        init
        {
            text = value;
            // Replacing Text via a `with` expression clears any captured invalid-UTF-8 raw bytes.
            rawTextStorage = null;
            hasInvalidUtf8 = false;
        }
    }

    /// <summary>True when the decoded STEP text payload bytes from the file were not valid UTF-8 and
    /// <see cref="Text"/> therefore contains U+FFFD replacement characters. Inspect <see cref="RawTextBytes"/>
    /// (or <see cref="TryGetUtf8Bytes"/>) before writing the text back.</summary>
    public bool HasInvalidUtf8
    {
        get => hasInvalidUtf8;
        init
        {
            hasInvalidUtf8 = value;
            if (!value) rawTextStorage = null;
        }
    }

    /// <summary>The decoded STEP text payload bytes before UTF-8 conversion.
    /// Valid STEP escapes (such as <c>\X2\...</c>) are already UTF-8; when <see cref="HasInvalidUtf8"/> is true,
    /// raw non-UTF-8 literal bytes from the file are preserved alongside them.</summary>
    public ReadOnlyMemory<byte> RawTextBytes => hasInvalidUtf8 && rawTextStorage is not null
        ? rawTextStorage
        : string.IsNullOrEmpty(text) ? ReadOnlyMemory<byte>.Empty : Encoding.UTF8.GetBytes(text);

    /// <summary>Outputs the decoded STEP text payload bytes in <paramref name="bytes"/> and returns <see langword="true"/>
    /// when they are valid UTF-8, or <see langword="false"/> when they contain invalid UTF-8 sequences.</summary>
    public bool TryGetUtf8Bytes(out ReadOnlyMemory<byte> bytes)
    {
        bytes = RawTextBytes;
        return !hasInvalidUtf8;
    }

    public bool Equals(IfcValue? other) => ReferenceEquals(this, other) || (other is not null &&
        Kind == other.Kind && ChildCount == other.ChildCount && Integer == other.Integer &&
        Real.Equals(other.Real) && StringComparer.Ordinal.Equals(text, other.text) &&
        ReferenceId == other.ReferenceId && Binary.AsSpan().SequenceEqual(other.Binary.AsSpan()) &&
        BitLength == other.BitLength && hasInvalidUtf8 == other.hasInvalidUtf8 &&
        (!hasInvalidUtf8 || (rawTextStorage ?? []).AsSpan().SequenceEqual(other.rawTextStorage ?? [])));

    public override int GetHashCode()
    {
        var hash = new HashCode();
        hash.Add(Kind);
        hash.Add(ChildCount);
        hash.Add(Integer);
        hash.Add(Real);
        hash.Add(text, StringComparer.Ordinal);
        hash.Add(ReferenceId);
        hash.Add(BitLength);
        hash.Add(hasInvalidUtf8);
        if (hasInvalidUtf8 && rawTextStorage is not null) hash.AddBytes(rawTextStorage);
        if (Binary is not null) hash.AddBytes(Binary);
        return hash.ToHashCode();
    }

    internal static IfcValue FromNative(IfcValueKind kind, ulong childCount, long integer, double real,
        ReadOnlySpan<byte> textBytes, ulong referenceId, byte[] binary, ulong bitLength)
    {
        if (textBytes.IsEmpty)
            return new(kind, childCount, integer, real, "", referenceId, binary, bitLength);
        var validUtf8 = System.Text.Unicode.Utf8.IsValid(textBytes);
        var decoded = Encoding.UTF8.GetString(textBytes);
        return validUtf8
            ? new(kind, childCount, integer, real, decoded, referenceId, binary, bitLength)
            : new(kind, childCount, integer, real, decoded, referenceId, binary, bitLength, textBytes.ToArray());
    }
}

/// <summary>A concrete IFC type and its exact instance count. The edit reader assigns model-local IDs to opaque types.
/// The eager reader reports uint.MaxValue for such types.</summary>
public sealed record IfcTypeSummary(string Type, ulong Count, uint TypeId);

/// <summary>Identity reference; metadata and attributes are fetched only when requested.
/// Resolves through the reader that produced it (an <see cref="IfcModel"/> or an <see cref="IfcEditedModel"/>).
/// Two references are equal when they come from the same reader and have the same Express ID.</summary>
public readonly struct IfcEntityRef : IEquatable<IfcEntityRef>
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
    public IfcValue GetAttribute(params ulong[] path)
    {
        ArgumentNullException.ThrowIfNull(path);
        return Owner.Value(ExpressId, path);
    }
    /// <summary>Read an attribute by its EXPRESS name, including inherited attributes.</summary>
    public IfcValue GetAttribute(string name)
    {
        ArgumentException.ThrowIfNullOrEmpty(name);
        return Owner.ReadNamedValue(ExpressId, name, default);
    }
    /// <summary>Read all elements of a named list attribute. Returns an empty list when the attribute
    /// is an empty list <c>()</c> or omitted <c>$</c>, and throws <see cref="InvalidOperationException"/>
    /// for non-list values.</summary>
    public IReadOnlyList<IfcValue> GetAttributes(string name)
    {
        ArgumentException.ThrowIfNullOrEmpty(name);
        return Owner.ReadNamedList(ExpressId, name, default);
    }

    internal IfcValue ReadNamedAttributeValue(string name, ReadOnlySpan<ulong> subPath) =>
        Owner.ReadNamedValue(ExpressId, name, subPath);
    internal IReadOnlyList<IfcValue> ReadNamedAttributeList(string name, ReadOnlySpan<ulong> subPath) =>
        Owner.ReadNamedList(ExpressId, name, subPath);

    internal static InvalidOperationException NonListException(string name, ReadOnlySpan<ulong> basePath,
        string typeName, ulong expressId, IfcValueKind kind)
    {
        var location = basePath.Length == 1
            ? $"'{name}'"
            : $"'{name}[{string.Join("][", basePath[1..].ToArray())}]'";
        return new InvalidOperationException(
            $"Attribute {location} on {typeName} (#{expressId}) is {kind}, not a list.");
    }

    public bool Equals(IfcEntityRef other) => ReferenceEquals(owner, other.owner) && ExpressId == other.ExpressId;
    public override bool Equals(object? obj) => obj is IfcEntityRef other && Equals(other);
    public override int GetHashCode() => HashCode.Combine(owner, ExpressId);
    public static bool operator ==(IfcEntityRef left, IfcEntityRef right) => left.Equals(right);
    public static bool operator !=(IfcEntityRef left, IfcEntityRef right) => !left.Equals(right);
}

/// <summary>Named attribute path and nested list helpers for <see cref="IfcEntityRef"/>.
/// Defined as extension methods so existing instance-method resolution for
/// <see cref="IfcEntityRef.GetAttribute(string)"/>, <see cref="IfcEntityRef.GetAttribute(ulong[])"/>,
/// and <see cref="IfcEntityRef.GetAttributes(string)"/> remains unchanged.</summary>
public static class IfcEntityRefExtensions
{
    /// <summary>Read an element of a named list or typed-wrapper attribute by zero-based index.</summary>
    public static IfcValue GetAttribute(this IfcEntityRef entity, string name, int index)
    {
        ArgumentException.ThrowIfNullOrEmpty(name);
        ArgumentOutOfRangeException.ThrowIfNegative(index);
        ReadOnlySpan<ulong> subPath = [(ulong)index];
        return entity.ReadNamedAttributeValue(name, subPath);
    }

    /// <summary>Read an attribute or nested element by its EXPRESS name and child index path.</summary>
    public static IfcValue GetAttribute(this IfcEntityRef entity, string name, params ulong[] path)
    {
        ArgumentException.ThrowIfNullOrEmpty(name);
        ArgumentNullException.ThrowIfNull(path);
        return entity.ReadNamedAttributeValue(name, path);
    }

    /// <summary>Read all elements of a nested list reached from a named attribute by zero-based index.
    /// Returns an empty list when the target value is an empty list <c>()</c> or omitted <c>$</c>,
    /// and throws <see cref="InvalidOperationException"/> for non-list values.</summary>
    public static IReadOnlyList<IfcValue> GetAttributes(this IfcEntityRef entity, string name, int index)
    {
        ArgumentException.ThrowIfNullOrEmpty(name);
        ArgumentOutOfRangeException.ThrowIfNegative(index);
        ReadOnlySpan<ulong> subPath = [(ulong)index];
        return entity.ReadNamedAttributeList(name, subPath);
    }

    /// <summary>Read all elements of a named list attribute or nested list at <paramref name="path"/>.
    /// Returns an empty list when the target value is an empty list <c>()</c> or omitted <c>$</c>,
    /// and throws <see cref="InvalidOperationException"/> for non-list values.</summary>
    public static IReadOnlyList<IfcValue> GetAttributes(this IfcEntityRef entity, string name, params ulong[] path)
    {
        ArgumentException.ThrowIfNullOrEmpty(name);
        ArgumentNullException.ThrowIfNull(path);
        return entity.ReadNamedAttributeList(name, path);
    }
}

// Type IDs are model-local. Cache only schema names returned by the backend, and
// stop at the requested slot so short or malformed rows cannot poison the cache.
internal sealed class AttributeIndices
{
    private readonly ConcurrentDictionary<uint, ConcurrentDictionary<string, uint>> byType = new();

    internal uint Resolve<TState>(uint typeId, uint attributeCount, TState state, string name,
        Func<TState, uint, string> attributeName, Func<TState, string> typeName)
    {
        var indices = byType.GetOrAdd(typeId, static _ => new(StringComparer.OrdinalIgnoreCase));
        if (indices.TryGetValue(name, out uint index)) return index;
        for (uint i = 0; i < attributeCount; i++)
        {
            var key = attributeName(state, i);
            indices.TryAdd(key, i);
            if (string.Equals(key, name, StringComparison.OrdinalIgnoreCase)) return i;
        }
        throw new ArgumentException($"{typeName(state)} has no attribute named '{name}'.", nameof(name));
    }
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
    IfcValue Value(ulong id, ReadOnlySpan<ulong> path);
    IfcValue ReadNamedValue(ulong id, string name, ReadOnlySpan<ulong> subPath);
    IReadOnlyList<IfcValue> ReadNamedList(ulong id, string name, ReadOnlySpan<ulong> subPath);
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
    internal IfcMetadata(int count)
    {
        ExpressIds = new ulong[count]; TypeIds = new uint[count]; AttributeCounts = new uint[count];
        typeNames = new byte[count][]; guids = new byte[count][];
    }
    /// <summary>Copies native rows to the columns from <paramref name="start"/> on.</summary>
    internal void Fill(int start, ReadOnlySpan<NativeEntity> rows)
    {
        uint previousType = uint.MaxValue;
        byte[] previousName = [];
        NativeSpan previousSource = default;
        for (var r = 0; r < rows.Length; r++)
        {
            ref readonly var row = ref rows[r];
            var i = start + r;
            row.Validate();
            ExpressIds[i] = row.Id; TypeIds[i] = row.TypeId; AttributeCounts[i] = row.AttributeCount;
            // Interned adjacent names share one private owned copy. Pointer and
            // length also preserve authored spelling for source-backed records.
            // Unknown IDs can denote unrelated extensions; always copy them.
            typeNames[i] = row.TypeId != uint.MaxValue && row.TypeId == previousType &&
                row.TypeName.Pointer == previousSource.Pointer && row.TypeName.Length == previousSource.Length
                ? previousName : Native.Copy<byte>(row.TypeName);
            previousType = row.TypeId;
            previousName = typeNames[i];
            previousSource = row.TypeName;
            guids[i] = row.Guid.Pointer == 0 ? null : Native.Copy<byte>(row.Guid);
        }
    }
    public string GetTypeName(int index) => Encoding.UTF8.GetString(typeNames[index]);
    public string? GetGlobalId(int index) => guids[index] is { } guid ? Encoding.UTF8.GetString(guid) : null;
}

/// <summary>Owns an IFC parser. The file does not change after opening, so any number of threads may read one
/// model at once. <see cref="Dispose"/> waits for nobody: calls that are running finish, later ones throw.</summary>
public sealed partial class IfcModel : IIfcReader, IEntityBackend
{
    private static long nextGeneration;
    public IfcGeometryRevision GeometryRevision { get; } = new((1UL << 63) | unchecked((ulong)Interlocked.Increment(ref nextGeneration)), 0);
    private readonly ModelHandle handle;
    private volatile bool disposed;
    private readonly object contextGate = new();
    private ContextHandle? semanticContext, analyticContext;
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
    public IfcEditModel BeginEditing(ulong memoryCapBytes = 0, CancellationToken cancellationToken = default)
    {
        using var lease = Lease();
        return IfcEditModel.Attach(handle, memoryCapBytes, cancellationToken);
    }
    /// <summary>Hybrid attach of a frozen base (see <see cref="IfcEditBase.Attach"/>).</summary>
    internal uint AttachNative(ulong memoryCapBytes, CancellationToken cancellationToken, out nint model, out nint error)
    {
        using var lease = Lease();
        return IfcEditModel.AttachNative(handle, memoryCapBytes, cancellationToken, out model, out error);
    }
    public void Dispose()
    {
        disposed = true;
        Interlocked.Exchange(ref semanticContext, null)?.Dispose();
        Interlocked.Exchange(ref analyticContext, null)?.Dispose();
        handle.Dispose();
    }
    /// <summary>Keeps the native file open for one call, and refuses a disposed model.</summary>
    internal HandleLease Lease()
    {
        ObjectDisposedException.ThrowIf(disposed, this);
        return new(handle);
    }
    /// <summary>The context that all queries of one kind share. The first query makes it while others wait.</summary>
    private HandleLease Context(ref ContextHandle? shared, Func<ContextHandle> create)
    {
        if (Volatile.Read(ref shared) is { } ready) return new(ready);
        lock (contextGate)
        {
            if (shared is { } made) return new(made);
            var context = create();
            var lease = new HandleLease(context);
            Interlocked.Exchange(ref shared, context);
            // Dispose does not wait for this lock, so it can have run before the line above.
            // The lease lets this call finish.
            if (disposed) context.Dispose();
            return lease;
        }
    }
    public ulong Count
    {
        get { using var lease = Lease(); Native.Check(Native.Count(lease.Pointer, out var count)); return count; }
    }
    public string Schema
    {
        get { using var lease = Lease(); Native.Check(Native.Schema(lease.Pointer, out var text)); return text.Decode(); }
    }
    /// <summary>Reads concrete type counts from the parser's type index.
    /// Progress reports zero/total and total/total synchronously.</summary>
    public unsafe IReadOnlyList<IfcTypeSummary> GetTypeCounts(CancellationToken cancellationToken = default,
        Action<ulong, ulong>? progress = null)
    {
        using var lease = Lease();
        cancellationToken.ThrowIfCancellationRequested();
        Native.Check(Native.Count(lease.Pointer, out var count));
        progress?.Invoke(0, count);
        cancellationToken.ThrowIfCancellationRequested();
        Native.Check(Native.TypeCounts(lease.Pointer, null, 0, out var required));
        var rows = new NativeTypeCount[checked((int)required)];
        fixed (NativeTypeCount* output = rows)
            Native.Check(Native.TypeCounts(lease.Pointer, output, required, out _));
        var types = Array.ConvertAll(rows, row => row.Copy());
        if (count != 0) progress?.Invoke(count, count);
        cancellationToken.ThrowIfCancellationRequested();
        Array.Sort(types, (left, right) => StringComparer.Ordinal.Compare(left.Type, right.Type));
        return Array.AsReadOnly(types);
    }
    public IfcEntityRef EntityAt(ulong index)
    {
        using var lease = Lease();
        Native.Check(Native.EntityAt(lease.Pointer, index, out var row));
        row.Validate();
        return new(this, row.Id);
    }
    public IfcEntityRef? Find(ulong expressId)
    {
        using var lease = Lease();
        var status = Native.Entity(lease.Pointer, expressId, out var row);
        if (status == 2) return null;
        Native.Check(status);
        row.Validate();
        return new IfcEntityRef(this, row.Id);
    }
    public unsafe IfcEntityRef? FindByGuid(string guid)
    {
        ArgumentException.ThrowIfNullOrEmpty(guid);
        var bytes = Encoding.UTF8.GetBytes(guid);
        using var lease = Lease();
        fixed (byte* p = bytes)
        {
            var status = Native.ByGuid(lease.Pointer, p, (ulong)bytes.Length, out var id);
            if (status == 2) return null;
            Native.Check(status);
            return new IfcEntityRef(this, id);
        }
    }
    public IReadOnlyList<IfcEntityRef> QueryType(string typeName, bool includeSubtypes = true)
    {
        using var lease = Lease();
        return new EntityList(this, QueryTypeIds(lease.Pointer, typeName, includeSubtypes));
    }
    private static unsafe ulong[] QueryTypeIds(nint file, string typeName, bool includeSubtypes)
    {
        ArgumentException.ThrowIfNullOrEmpty(typeName);
        var bytes = Encoding.UTF8.GetBytes(typeName);
        fixed (byte* name = bytes)
        {
            Native.Check(Native.QueryType(file, name, (ulong)bytes.Length, includeSubtypes ? 1u : 0, null, 0, out var count));
            var ids = new ulong[checked((int)count)];
            fixed (ulong* output = ids)
                Native.Check(Native.QueryType(file, name, (ulong)bytes.Length, includeSubtypes ? 1u : 0, output, count, out _));
            return ids;
        }
    }
    public unsafe IfcMetadata ProjectMetadata(ReadOnlySpan<ulong> expressIds, CancellationToken cancellationToken = default)
    {
        using var lease = Lease();
        var metadata = new IfcMetadata(expressIds.Length);
        // Pages keep the native rows small, and cancellation is checked between them.
        var rows = new NativeEntity[Math.Min(expressIds.Length, 1024)];
        fixed (ulong* ids = expressIds) fixed (NativeEntity* output = rows)
            for (var start = 0; start < expressIds.Length; start += rows.Length)
            {
                cancellationToken.ThrowIfCancellationRequested();
                var count = Math.Min(rows.Length, expressIds.Length - start);
                Native.Check(Native.Metadata(lease.Pointer, ids + start, (ulong)count, output, (ulong)count));
                metadata.Fill(start, rows.AsSpan(0, count));
            }
        return metadata;
    }
    public unsafe IfcPreparedGeometry PrepareGeometry(GeometryOptions? options = null, CancellationToken cancellationToken = default)
    {
        using var lease = Lease();
        cancellationToken.ThrowIfCancellationRequested();
        options = (options ?? new()).OwnedCopy();
        var identifier = options.EncodeIdentifier();
        var ids = SelectGeometry(lease.Pointer, options, cancellationToken)?.ToArray();
        using var cancellation = new NativeCancellationScope(cancellationToken);
        nint geometry = 0, nativeReport = 0;
        try
        {
            var quality = options.CurveQuality?.ToNative() ?? default;
            uint status;
            fixed (ulong* input = ids)
            fixed (byte* name = identifier)
                status = Native.PrepareGeometry(lease.Pointer, options.ToNative(input, ids?.Length, &quality,
                    name, identifier?.Length ?? 0), cancellation.Pointer, out geometry, out nativeReport);
            var message = status == 0 ? "" : System.Runtime.InteropServices.Marshal.PtrToStringUTF8(Native.LastError()) ?? "Geometry preparation failed.";
            var report = nativeReport == 0 ? null : GeometryDiagnosticReport.Read(nativeReport);
            if (status != 0) throw IfcGeometryException.From(status, message, report, cancellationToken);
            var owned = new GeometryHandle(geometry);
            geometry = 0;
            try { return new(owned, report, options) { Provenance = new(GeometryRevision) }; }
            catch { owned.Dispose(); throw; }
        }
        finally
        {
            if (geometry != 0) Native.GeometryClose(geometry);
            if (nativeReport != 0) Native.GeometryReportClose(nativeReport);
        }
    }
    /// <summary>Prepares copied geometry on demand; the returned iterator must be disposed.</summary>
    public unsafe IfcGeometryBatches PrepareGeometryBatches(GeometryOptions? options = null,
        GeometryBatchOptions? batches = null, CancellationToken cancellationToken = default)
    {
        using var lease = Lease();
        cancellationToken.ThrowIfCancellationRequested();
        options = (options ?? new()).OwnedCopy();
        var identifier = options.EncodeIdentifier();
        var ids = SelectGeometry(lease.Pointer, options, cancellationToken)?.ToArray();
        var limits = (batches ?? new()).ToNative();
        var quality = options.CurveQuality?.ToNative() ?? default;
        nint pointer;
        fixed (ulong* input = ids)
        fixed (byte* name = identifier)
            Native.Check(Native.GeometryIteratorCreate(lease.Pointer, options.ToNative(input, ids?.Length, &quality,
                name, identifier?.Length ?? 0), in limits, out pointer));
        var iterator = new GeometryIteratorHandle(pointer, handle);
        try { return new(iterator, cancellationToken, options) { Provenance = new(GeometryRevision) }; }
        catch { iterator.Dispose(); throw; }
    }
    private static HashSet<ulong>? SelectGeometry(nint file, GeometryOptions options, CancellationToken cancellationToken)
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
                typed.UnionWith(QueryTypeIds(file, type, options.IncludeSubtypes));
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
        using var lease = Lease();
        using var cancellation = new NativeCancellationScope(cancellationToken);
        Native.Check(Native.Validate(lease.Pointer, maxDiagnostics, workBudget ?? 0, workBudget.HasValue ? 1u : 0u, cancellation.Pointer, out var report));
        try
        {
            Native.Check(Native.ValidationJson(report, out var text));
            using var document = JsonDocument.Parse(text.Decode());
            return document.RootElement.Clone();
        }
        finally { Native.ValidationClose(report); }
    }
    /// <summary>Owned map metadata; does not change geometry. Check operation status.
    /// Matrices are column-major doubles and output target MapUnit coordinates.</summary>
    public JsonElement GetGeoreferencing()
    {
        using var lease = Lease();
        Native.Check(Native.Georeferencing(lease.Pointer, out var report));
        try
        {
            Native.Check(Native.GeoreferencingJson(report, out var text));
            using var document = JsonDocument.Parse(text.Decode());
            return document.RootElement.Clone();
        }
        finally { Native.GeoreferencingClose(report); }
    }

    /// <summary>Owned exact analytic candidates in world metres. Empty IDs select none.
    /// The first query indexes the file's openings for the later ones. Cancellation is checked between products.</summary>
    public JsonElement QueryAnalytic(ReadOnlySpan<ulong> expressIds, AnalyticKinds kinds = AnalyticKinds.All, CancellationToken cancellationToken = default)
    {
        using var document = QueryAnalyticDocument(expressIds, kinds, cancellationToken);
        return document.RootElement.Clone();
    }

    // A2 can consume the document synchronously without cloning the JSON DOM.
    internal unsafe JsonDocument QueryAnalyticDocument(ReadOnlySpan<ulong> expressIds, AnalyticKinds kinds, CancellationToken cancellationToken = default)
    {
        if ((kinds & ~AnalyticKinds.All) != 0) throw new ArgumentOutOfRangeException(nameof(kinds));
        using var lease = Lease();
        cancellationToken.ThrowIfCancellationRequested();
        using var context = Context(ref analyticContext, () =>
        {
            Native.Check(Native.AnalyticContextCreate(handle.DangerousGetHandle(), out var pointer));
            return new(pointer, handle, Native.AnalyticContextClose);
        });
        using var cancellation = new NativeCancellationScope(cancellationToken);
        fixed (ulong* ids = expressIds)
        {
            Native.Check(Native.AnalyticQuery(context.Pointer, ids, (ulong)expressIds.Length, (uint)kinds, cancellation.Pointer, out var result), cancellationToken);
            try
            {
                Native.Check(Native.AnalyticJson(result, out var json, out var length));
                return JsonDocument.Parse(new ReadOnlySpan<byte>((void*)json, checked((int)length)).ToArray(), new JsonDocumentOptions { MaxDepth = 256 });
            }
            finally { Native.AnalyticResultClose(result); }
        }
    }

    /// <summary>The authored properties, quantities, materials and project units of the selected products as records, decoded from semantic binary format 1
    /// without a JSON DOM. The first query builds the relation index. Cancellation is checked during that and between products.</summary>
    public unsafe IfcSemanticBatch QuerySemanticBatch(ReadOnlySpan<ulong> expressIds, bool includeType = true, CancellationToken cancellationToken = default)
    {
        using var lease = Lease();
        cancellationToken.ThrowIfCancellationRequested();
        using var cancellation = new NativeCancellationScope(cancellationToken);
        var token = cancellation.Pointer;
        using var context = Context(ref semanticContext, () =>
        {
            Native.Check(Native.SemanticContextCreate(handle.DangerousGetHandle(), token, out var pointer), cancellationToken);
            return new(pointer, handle, Native.SemanticContextClose);
        });
        fixed (ulong* ids = expressIds)
        {
            Native.Check(Native.SemanticQueryBinary(context.Pointer, ids, (ulong)expressIds.Length, includeType ? 1u : 0u, token, out var result), cancellationToken);
            try
            {
                Native.Check(Native.SemanticBinary(result, out var pointer, out var length));
                return new IfcSemanticBatch(new ReadOnlySpan<byte>((void*)pointer, checked((int)length)).ToArray());
            }
            finally { Native.SemanticResultClose(result); }
        }
    }

    private readonly AttributeIndices attributeIndices = new();

    private static NativeEntity Entity(nint file, ulong id)
    {
        Native.Check(Native.Entity(file, id, out var row));
        row.Validate();
        return row;
    }
    private uint ResolveAttributeIndex(nint file, ulong id, string name, out NativeEntity row)
    {
        row = Entity(file, id);
        return attributeIndices.Resolve(row.TypeId, row.AttributeCount, (file, id, row.TypeName), name,
            static (s, i) => { Native.Check(Native.AttributeName(s.file, s.id, i, out var attr)); return attr.Decode(); },
            static s => Native.Decode(s.TypeName));
    }
    string IEntityBackend.EntityTypeName(ulong id) { using var lease = Lease(); return Native.Decode(Entity(lease.Pointer, id).TypeName); }
    uint IEntityBackend.EntityTypeId(ulong id) { using var lease = Lease(); return Entity(lease.Pointer, id).TypeId; }
    uint IEntityBackend.EntityAttributeCount(ulong id) { using var lease = Lease(); return Entity(lease.Pointer, id).AttributeCount; }
    string? IEntityBackend.EntityGlobalId(ulong id) => DescribeIdentity(id).GlobalId;
    internal (uint TypeId, uint AttributeCount, string? TypeName, string? GlobalId) DescribeIdentity(ulong id)
    {
        using var lease = Lease();
        var row = Entity(lease.Pointer, id);
        return (row.TypeId, row.AttributeCount, row.TypeId == uint.MaxValue ? Native.Decode(row.TypeName) : null,
            row.Guid.Pointer == 0 ? null : Native.Decode(row.Guid));
    }
    unsafe bool IEntityBackend.IsA(ulong id, string typeName)
    {
        ArgumentException.ThrowIfNullOrEmpty(typeName);
        var bytes = Encoding.UTF8.GetBytes(typeName);
        using var lease = Lease();
        fixed (byte* name = bytes) { Native.Check(Native.IsA(lease.Pointer, id, name, (ulong)bytes.Length, out var result)); return result != 0; }
    }
    string IEntityBackend.AttributeName(ulong id, ulong index)
    {
        using var lease = Lease();
        Native.Check(Native.AttributeName(lease.Pointer, id, index, out var name));
        return name.Decode();
    }
    unsafe IfcValue IEntityBackend.Value(ulong id, ReadOnlySpan<ulong> path)
    {
        if (path.IsEmpty) throw new ArgumentException("An attribute index is required.", nameof(path));
        using var lease = Lease();
        fixed (ulong* p = path) { Native.Check(Native.Value(lease.Pointer, id, p, (ulong)path.Length, out var value)); return value.Copy(); }
    }
    unsafe IfcValue IEntityBackend.ReadNamedValue(ulong id, string name, ReadOnlySpan<ulong> subPath)
    {
        using var lease = Lease();
        ulong attributeIndex = ResolveAttributeIndex(lease.Pointer, id, name, out _);
        Span<ulong> full = subPath.Length < 16 ? stackalloc ulong[subPath.Length + 1] : new ulong[subPath.Length + 1];
        full[0] = attributeIndex;
        subPath.CopyTo(full[1..]);
        fixed (ulong* p = full) { Native.Check(Native.Value(lease.Pointer, id, p, (ulong)full.Length, out var value)); return value.Copy(); }
    }
    unsafe IReadOnlyList<IfcValue> IEntityBackend.ReadNamedList(ulong id, string name, ReadOnlySpan<ulong> subPath)
    {
        using var lease = Lease();
        ulong attributeIndex = ResolveAttributeIndex(lease.Pointer, id, name, out var row);
        Span<ulong> basePath = subPath.Length < 16 ? stackalloc ulong[subPath.Length + 1] : new ulong[subPath.Length + 1];
        basePath[0] = attributeIndex;
        subPath.CopyTo(basePath[1..]);
        NativeValue raw;
        fixed (ulong* p = basePath) Native.Check(Native.Value(lease.Pointer, id, p, (ulong)basePath.Length, out raw));
        var descriptor = raw.Copy();
        if (descriptor.Kind == IfcValueKind.Omitted) return Array.Empty<IfcValue>();
        if (descriptor.Kind != IfcValueKind.List)
            throw IfcEntityRef.NonListException(name, basePath, Native.Decode(row.TypeName), id, descriptor.Kind);
        if (descriptor.ChildCount == 0) return Array.Empty<IfcValue>();
        var count = checked((int)descriptor.ChildCount);
        var items = new IfcValue[count];
        Span<ulong> childPath = basePath.Length < 16 ? stackalloc ulong[basePath.Length + 1] : new ulong[basePath.Length + 1];
        basePath.CopyTo(childPath);
        fixed (ulong* cp = childPath)
        {
            for (var i = 0; i < count; i++)
            {
                childPath[basePath.Length] = (ulong)i;
                Native.Check(Native.Value(lease.Pointer, id, cp, (ulong)childPath.Length, out raw));
                items[i] = raw.Copy();
            }
        }
        return Array.AsReadOnly(items);
    }
}
