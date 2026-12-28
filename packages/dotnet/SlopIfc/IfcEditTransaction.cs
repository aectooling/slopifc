using System.Globalization;
using System.Text;

namespace SlopIfc;

public sealed record IfcTypedEntity(string TypeName, IReadOnlyList<IfcEditValue?> Attributes, ulong ExpressId = 0);
public sealed record IfcSpatialNames(string Site, string Building, string Storey);
public sealed record IfcBootstrapOwner(string Person, string Organization, string Application,
    string ApplicationIdentifier, string ApplicationVersion, long Timestamp);
/// <summary>Header fields for <see cref="IfcEditModel.StampHeader"/> and <see cref="IfcBootstrapOptions.Header"/>.
/// Leaving <paramref name="Authors"/>, <paramref name="OriginatingSystem"/>, <see cref="Description"/>,
/// <see cref="Organizations"/> or <see cref="PreprocessorVersion"/> null keeps the header's existing value
/// (defaulting to a single empty author or <c>"SlopIfc"</c> when the model has none).</summary>
public sealed record IfcHeaderStamp(string Timestamp, IReadOnlyList<string>? Authors = null, string? OriginatingSystem = null)
{
    /// <summary>First FILE_NAME field. Null preserves the current name (initially model.ifc), independent of the save path.</summary>
    public string? Name { get; init; }
    public IReadOnlyList<string>? Description { get; init; }
    public IReadOnlyList<string>? Organizations { get; init; }
    public string? PreprocessorVersion { get; init; }
}

public sealed record IfcBootstrapOptions(string ProjectName)
{
    public string? LengthPrefix { get; init; }
    public IfcBootstrapUnits Units { get; init; }
    public IfcSpatialNames? Spatial { get; init; }
    public IfcBootstrapOwner? Owner { get; init; }
    public IfcHeaderStamp? Header { get; init; }
    /// <summary>Project ID followed by site, building and storey IDs when Spatial is set. Omit RandomBytes.</summary>
    public IReadOnlyList<string>? GlobalIds { get; init; }
    public byte[]? RandomBytes { get; init; }
}

/// <summary>A staged batch. Disposal aborts an unpublished transaction.</summary>
public sealed partial class IfcEditTransaction : IDisposable
{
    private readonly object gate = new();
    private readonly IfcEditModel model;
    private readonly CancellationToken cancellationToken;
    private readonly ulong token;
    private readonly ulong? expected;
    private bool active = true;

    internal unsafe IfcEditTransaction(IfcEditModel model, ulong? expectedRevision, CancellationToken cancellationToken)
    {
        this.model = model;
        this.cancellationToken = cancellationToken;
        expected = expectedRevision;
        using var lease = model.Lease();
        using var cancellation = new EditCancellation(cancellationToken);
        var options = IfcEditModel.Options(cancellation, expectedRevision);
        EditNative.Check(EditNative.BeginTransaction(model.Handle, &options, out token, out var error), error, cancellationToken);
    }

    public unsafe ulong ReserveIds(ulong count)
    {
        lock (gate)
        {
            try
            {
                using var lease = Lease();
                EditNative.Check(EditNative.ReserveIds(model.Handle, token, count, out var first, out var error), error, cancellationToken);
                return first;
            }
            catch { Dispose(); throw; }
        }
    }

    public ulong CreateTyped(string typeName, params IfcEditValue?[] attributes) =>
        CreateTyped([new IfcTypedEntity(typeName, attributes)])[0];

    /// <summary>Create from EXPRESS attribute names. Unspecified slots are omitted or derived by schema.</summary>
    public ulong CreateNamed(string typeName, IReadOnlyDictionary<string, IfcEditValue?> attributes)
    {
        lock (gate)
        {
            try
            {
                using var lease = Lease();
                return CreateTyped(typeName, model.NamedTuple(typeName, attributes));
            }
            catch { Dispose(); throw; }
        }
    }

    public ulong[] CreateTyped(ReadOnlySpan<IfcTypedEntity> entities) => Create(entities, false);
    public void CreateTypedAt(ReadOnlySpan<IfcTypedEntity> entities) => Create(entities, true);

    private unsafe ulong[] Create(ReadOnlySpan<IfcTypedEntity> entities, bool reserved)
    {
        lock (gate)
        {
            try
            {
                using var lease = Lease();
                using var inputs = new EditInputs();
                var rows = new EditTypedInput[entities.Length];
                for (var i = 0; i < rows.Length; i++)
                {
                    var entity = entities[i];
                    rows[i] = new()
                    {
                        Header = EditHeader.For<EditTypedInput>(), Id = entity.ExpressId,
                        Type = inputs.Text(entity.TypeName), WireVersion = 1,
                        Attributes = inputs.Pin(IfcEditValue.EncodeAttributes(entity.Attributes)),
                    };
                }
                var ids = reserved ? [] : new ulong[entities.Length];
                fixed (EditTypedInput* p = rows)
                fixed (ulong* output = ids)
                {
                    var status = reserved
                        ? EditNative.CreateTypedAt(model.Handle, token, p, (ulong)rows.Length, out var error)
                        : EditNative.CreateTyped(model.Handle, token, p, (ulong)rows.Length, output, out error);
                    EditNative.Check(status, error, cancellationToken);
                }
                return ids;
            }
            catch { Dispose(); throw; }
        }
    }

    public unsafe void StageAttributes(ReadOnlySpan<IfcAttributeEdit> edits)
    {
        lock (gate)
        {
            try
            {
                using var lease = Lease();
                using var inputs = new EditInputs();
                var rows = inputs.Attributes(edits);
                fixed (EditAttributeInput* p = rows)
                    EditNative.Check(EditNative.StageAttributes(model.Handle, token, p, (ulong)rows.Length, out var error),
                        error, cancellationToken);
            }
            catch { Dispose(); throw; }
        }
    }

    public unsafe IfcMutationResult Publish(ulong? expectedRevision = null)
    {
        lock (gate)
        {
            try
            {
                using var lease = Lease();
                using var cancellation = new EditCancellation(cancellationToken);
                var options = IfcEditModel.Options(cancellation, expectedRevision ?? expected);
                var status = EditNative.PublishTransaction(model.Handle, token, &options, out var result, out var error);
                if (status == 0) active = false;
                return IfcEditModel.Mutation(status, result, error, cancellationToken);
            }
            catch { Dispose(); throw; }
        }
    }

    private HandleLease Lease()
    {
        ObjectDisposedException.ThrowIf(!active, this);
        cancellationToken.ThrowIfCancellationRequested();
        return model.Lease();
    }

    public void Dispose()
    {
        lock (gate)
        {
            if (!active) return;
            active = false;
            try
            {
                using var lease = model.Lease();
                // Staged calls can already have aborted the token, or a concurrent model close revoked it.
                EditNative.AbortTransaction(model.Handle, token, out var error);
                if (error != 0) EditNative.ErrorRelease(error);
            }
            catch (ObjectDisposedException) { }
        }
    }
}

public sealed partial class IfcEditModel
{
    public static unsafe IfcEditModel Create(IfcEditSchema schema = IfcEditSchema.Ifc4, string? timestamp = null, ulong memoryCapBytes = 0,
        CancellationToken cancellationToken = default)
    {
        Require(1UL << 14);
        timestamp ??= DateTime.UtcNow.ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", CultureInfo.InvariantCulture);
        var stamp = Encoding.UTF8.GetBytes(timestamp);
        using var cancellation = new EditCancellation(cancellationToken);
        var options = Options(cancellation);
        options.MemoryCapBytes = memoryCapBytes;
        fixed (byte* p = stamp)
        {
            var status = EditNative.Create((uint)schema, p, (ulong)stamp.Length, &options, out var model, out var error);
            return OpenResult(status, model, error, cancellationToken);
        }
    }

    public static IfcEditModel Create(IfcEditSchema schema, IfcBootstrapOptions bootstrap, out IfcBootstrapIds ids,
        string? timestamp = null, ulong memoryCapBytes = 0, CancellationToken cancellationToken = default)
    {
        var model = Create(schema, timestamp, memoryCapBytes, cancellationToken);
        try
        {
            ids = model.Bootstrap(bootstrap, cancellationToken: cancellationToken).CreatedIds!.Bootstrap;
            return model;
        }
        catch { model.Dispose(); throw; }
    }

    public IfcEditTransaction BeginTransaction(ulong? expectedRevision = null, CancellationToken cancellationToken = default)
    {
        Require(1UL << 16);
        return new(this, expectedRevision, cancellationToken);
    }

    public IfcMutationResult CreateTyped(string typeName, IReadOnlyList<IfcEditValue?> attributes,
        ulong? expectedRevision = null, CancellationToken cancellationToken = default)
    {
        using var transaction = BeginTransaction(expectedRevision, cancellationToken);
        transaction.CreateTyped([new IfcTypedEntity(typeName, attributes)]);
        return transaction.Publish();
    }

    /// <summary>Test hook invoked between reading omitted FILE_NAME fields and calling native StampHeader/Bootstrap.</summary>
    [ThreadStatic] internal static Action? HeaderStampResolvedProbe;

    private static uint BootstrapUnitFlags(IfcBootstrapUnits units)
    {
        if ((uint)units > 0x3ff) throw new ArgumentOutOfRangeException(nameof(units));
        return (uint)units << 6;
    }

    public unsafe IfcMutationResult Bootstrap(IfcBootstrapOptions options, ulong? expectedRevision = null,
        CancellationToken cancellationToken = default)
    {
        Require(1UL << 15);
        ArgumentNullException.ThrowIfNull(options);
        var snapshot = options.Header is { } rawStamp ? SnapshotHeaderStamp(rawStamp, expectedRevision) : null;
        var needsHeaderRead = snapshot is not null && (snapshot.Authors is null || snapshot.OriginatingSystem is null);
        var maxAttempts = needsHeaderRead && !expectedRevision.HasValue ? 3 : 1;
        for (var attempt = 0; attempt < maxAttempts; attempt++)
        {
            ulong? effectiveRevision = expectedRevision;
            var resolvedHeader = snapshot is not null
                ? ResolveHeaderStamp(snapshot, expectedRevision, cancellationToken, out effectiveRevision)
                : null;
            if (needsHeaderRead) HeaderStampResolvedProbe?.Invoke();
            try
            {
                using var lease = Lease();
                using var cancellation = new EditCancellation(cancellationToken);
                using var inputs = new EditInputs();
                var ids = BuilderIds(options.Spatial is null ? 1 : 4, options.RandomBytes, options.GlobalIds);
                var native = new EditBootstrap
                {
                    Header = EditHeader.For<EditBootstrap>(), ProjectName = inputs.Text(options.ProjectName),
                    Flags = (options.Spatial is null ? 0u : 1u) | (options.Owner is null ? 0u : 2u) |
                        (resolvedHeader is null ? 0u : 4u) | (options.LengthPrefix is null ? 0u : 8u) |
                        ids.Flags | BootstrapUnitFlags(options.Units),
                    LengthPrefix = inputs.Text(options.LengthPrefix?.ToUpperInvariant()),
                    Site = inputs.Text(options.Spatial?.Site), Building = inputs.Text(options.Spatial?.Building), Storey = inputs.Text(options.Spatial?.Storey),
                    Person = inputs.Text(options.Owner?.Person), Organization = inputs.Text(options.Owner?.Organization),
                    Application = inputs.Text(options.Owner?.Application), ApplicationIdentifier = inputs.Text(options.Owner?.ApplicationIdentifier),
                    ApplicationVersion = inputs.Text(options.Owner?.ApplicationVersion), OwnerTimestamp = options.Owner?.Timestamp ?? 0,
                    Fields = resolvedHeader is { } stamp ? HeaderFields(inputs, stamp, expectedRevision) : default,
                    HeaderStamp = resolvedHeader is { } header ? HeaderInput(inputs, header) : default,
                    Random = inputs.Pin(ids.Bytes),
                };
                var operation = Options(cancellation, effectiveRevision);
                if (native.Fields.Flags != 0) native.HeaderStamp.Header.AbiVersion = 2;
                var status = EditNative.Bootstrap(handle, &native, &operation, out var result, out var error);
                return Mutation(status, result, error, cancellationToken, created: true);
            }
            catch (IfcStaleRevisionException) when (needsHeaderRead && !expectedRevision.HasValue && attempt + 1 < maxAttempts)
            {
                // Re-read the newer committed header before retrying.
            }
        }
        throw new IfcStaleRevisionException("The edit revision changed while resolving omitted header fields.", null);
    }

    public unsafe IfcMutationResult StampHeader(IfcHeaderStamp stamp, ulong? expectedRevision = null,
        CancellationToken cancellationToken = default)
    {
        Require(1UL << 15);
        ArgumentNullException.ThrowIfNull(stamp);
        var snapshot = SnapshotHeaderStamp(stamp, expectedRevision);
        var needsHeaderRead = snapshot.Authors is null || snapshot.OriginatingSystem is null;
        var maxAttempts = needsHeaderRead && !expectedRevision.HasValue ? 3 : 1;
        for (var attempt = 0; attempt < maxAttempts; attempt++)
        {
            var resolved = ResolveHeaderStamp(snapshot, expectedRevision, cancellationToken, out var effectiveRevision);
            if (needsHeaderRead) HeaderStampResolvedProbe?.Invoke();
            try
            {
                using var lease = Lease();
                using var cancellation = new EditCancellation(cancellationToken);
                using var inputs = new EditInputs();
                var input = new ExtendedHeaderStamp
                {
                    Prefix = HeaderInput(inputs, resolved),
                    Fields = HeaderFields(inputs, resolved, expectedRevision),
                };
                input.Prefix.Header = EditHeader.For<ExtendedHeaderStamp>();
                if (input.Fields.Flags != 0) input.Prefix.Header.AbiVersion = 2;
                var operation = Options(cancellation, effectiveRevision);
                var status = EditNative.StampHeader(handle, &input.Prefix, &operation, out var result, out var error);
                return Mutation(status, result, error, cancellationToken);
            }
            catch (IfcStaleRevisionException) when (needsHeaderRead && !expectedRevision.HasValue && attempt + 1 < maxAttempts)
            {
                // Re-read the newer committed header before retrying.
            }
        }
        throw new IfcStaleRevisionException("The edit revision changed while resolving omitted header fields.", null);
    }

    // Materialize caller-supplied list collections once up front so custom IReadOnlyList implementations
    // cannot trigger side effects or mutate between header reading and native encoding.
    private IfcHeaderStamp SnapshotHeaderStamp(IfcHeaderStamp stamp, ulong? expectedRevision)
    {
        var authors = SnapshotHeaderList(stamp.Authors, nameof(IfcHeaderStamp.Authors), expectedRevision);
        var description = SnapshotHeaderList(stamp.Description, nameof(IfcHeaderStamp.Description), expectedRevision);
        var organizations = SnapshotHeaderList(stamp.Organizations, nameof(IfcHeaderStamp.Organizations), expectedRevision);
        if (expectedRevision is { } expected && GetRevision() != expected)
            return stamp with { Authors = authors, Description = description, Organizations = organizations };
        if (string.IsNullOrEmpty(stamp.Timestamp))
            throw new IfcEditException(IfcEditErrorCode.InvalidValue, "InvalidHeaderStamp: Timestamp must not be empty.");
        if (authors is { Length: 0 })
            throw new IfcEditException(IfcEditErrorCode.InvalidValue, "InvalidHeaderStamp: Authors must not be empty.");
        if (stamp.OriginatingSystem is { Length: 0 })
            throw new IfcEditException(IfcEditErrorCode.InvalidValue, "InvalidHeaderStamp: OriginatingSystem must not be empty.");
        if (description is { Length: 0 })
            throw new IfcEditException(IfcEditErrorCode.InvalidValue, "InvalidHeaderStamp: Description must not be empty.");
        if (organizations is { Length: 0 })
            throw new IfcEditException(IfcEditErrorCode.InvalidValue, "InvalidHeaderStamp: Organizations must not be empty.");
        return stamp with { Authors = authors, Description = description, Organizations = organizations };
    }

    private string[]? SnapshotHeaderList(IReadOnlyList<string>? items, string fieldName, ulong? expectedRevision)
    {
        if (items is null) return null;
        var copy = new string[items.Count];
        for (var i = 0; i < copy.Length; i++)
        {
            var item = items[i];
            if (item is null)
            {
                if (expectedRevision is { } expected && GetRevision() != expected)
                    return copy;
                throw new IfcEditException(IfcEditErrorCode.InvalidValue, $"InvalidHeaderStamp: {fieldName} must not contain null entries.");
            }
            copy[i] = item;
        }
        return copy;
    }

    private IfcHeaderStamp ResolveHeaderStamp(IfcHeaderStamp stamp, ulong? expectedRevision, CancellationToken cancellationToken,
        out ulong? effectiveRevision)
    {
        if (expectedRevision is { } expected && GetRevision() != expected)
        {
            effectiveRevision = expectedRevision;
            return stamp;
        }
        if (stamp.Authors is not null && stamp.OriginatingSystem is not null)
        {
            effectiveRevision = expectedRevision;
            return stamp;
        }

        var (existing, readRevision) = ReadCurrentFileName(expectedRevision, cancellationToken);
        if (stamp.Authors is null && existing.AuthorsInvalidUtf8)
            throw new IfcEditException(IfcEditErrorCode.InvalidValue,
                "InvalidHeaderStamp: existing FILE_NAME Authors contains non-UTF-8 bytes; supply Authors explicitly.");
        if (stamp.OriginatingSystem is null && existing.OriginatingSystemInvalidUtf8)
            throw new IfcEditException(IfcEditErrorCode.InvalidValue,
                "InvalidHeaderStamp: existing FILE_NAME OriginatingSystem contains non-UTF-8 bytes; supply OriginatingSystem explicitly.");
        effectiveRevision = expectedRevision ?? readRevision;
        return stamp with
        {
            Authors = stamp.Authors ?? (existing.Authors is { Length: > 0 } ? existing.Authors : [""]),
            OriginatingSystem = stamp.OriginatingSystem ?? (string.IsNullOrEmpty(existing.OriginatingSystem) ? "SlopIfc" : existing.OriginatingSystem),
        };
    }

    private (StepHeaderReader.FileNameFields Fields, ulong Revision) ReadCurrentFileName(ulong? expectedRevision, CancellationToken cancellationToken)
    {
        using var cancellation = new EditCancellation(cancellationToken);
        using var receipt = BeginSave(65536, expectedRevision, cancellation, cancellationToken);
        var buffer = System.Buffers.ArrayPool<byte>.Shared.Rent(65536);
        using var header = new MemoryStream();
        try
        {
            while (true)
            {
                cancellationToken.ThrowIfCancellationRequested();
                var chunk = CopyChunk(receipt, buffer, cancellationToken);
                if (chunk is null) break;
                var (count, ordinal, final) = chunk.Value;
                header.Write(buffer, 0, count);
                var span = header.GetBuffer().AsSpan(0, (int)header.Length);
                if (StepHeaderReader.TryReadFileName(span, out var fields, out var reachedEnd))
                    return (fields, receipt.Revision);
                if (final || reachedEnd) break;
                AcceptChunk(receipt, ordinal, cancellationToken);
            }
            return (default, receipt.Revision);
        }
        finally
        {
            System.Buffers.ArrayPool<byte>.Shared.Return(buffer);
        }
    }

    private static readonly UTF8Encoding HeaderNameEncoding = new(false, true);

    private NativeSpan HeaderName(EditInputs inputs, string? name, ulong? expectedRevision)
    {
        if (name is null) return default;
        try { return inputs.Pin(HeaderNameEncoding.GetBytes(name)); }
        catch (EncoderFallbackException)
        {
            // Native header edits check the caller's revision before validating fields.
            if (expectedRevision is { } expected && GetRevision() != expected)
                throw new IfcStaleRevisionException("The expected edit revision does not match the current revision.", null);
            throw new IfcEditException(IfcEditErrorCode.InvalidValue, "InvalidHeaderStamp: Name contains an unpaired UTF-16 surrogate.");
        }
    }

    private EditHeaderFields HeaderFields(EditInputs inputs, IfcHeaderStamp stamp, ulong? expectedRevision) => new()
    {
        Flags = (stamp.Description is null ? 0u : 1u) | (stamp.Organizations is null ? 0u : 2u) |
            (stamp.PreprocessorVersion is null ? 0u : 4u) | (stamp.Name is null ? 0u : 8u),
        Description = inputs.Pin(stamp.Description?.Select(inputs.Text).ToArray()),
        Organizations = inputs.Pin(stamp.Organizations?.Select(inputs.Text).ToArray()),
        PreprocessorVersion = inputs.Text(stamp.PreprocessorVersion),
        Name = HeaderName(inputs, stamp.Name, expectedRevision),
    };

    private static EditHeaderStamp HeaderInput(EditInputs inputs, IfcHeaderStamp stamp) => new()
    {
        Header = EditHeader.For<EditHeaderStamp>(), Timestamp = inputs.Text(stamp.Timestamp),
        Authors = inputs.Pin(stamp.Authors?.Select(inputs.Text).ToArray()), OriginatingSystem = inputs.Text(stamp.OriginatingSystem),
    };
}
