using System.Globalization;
using System.Text;

namespace SlopIfc;

public sealed record IfcTypedEntity(string TypeName, IReadOnlyList<IfcEditValue?> Attributes, ulong ExpressId = 0);
public sealed record IfcSpatialNames(string Site, string Building, string Storey);
public sealed record IfcBootstrapOwner(string Person, string Organization, string Application,
    string ApplicationIdentifier, string ApplicationVersion, long Timestamp);
public sealed record IfcHeaderStamp(string Timestamp, IReadOnlyList<string>? Authors = null, string? OriginatingSystem = null);

public sealed record IfcBootstrapOptions(string ProjectName)
{
    public string? LengthPrefix { get; init; }
    public IfcSpatialNames? Spatial { get; init; }
    public IfcBootstrapOwner? Owner { get; init; }
    public IfcHeaderStamp? Header { get; init; }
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

    public unsafe IfcMutationResult Bootstrap(IfcBootstrapOptions options, ulong? expectedRevision = null,
        CancellationToken cancellationToken = default)
    {
        Require(1UL << 15);
        ArgumentNullException.ThrowIfNull(options);
        using var lease = Lease();
        using var cancellation = new EditCancellation(cancellationToken);
        using var inputs = new EditInputs();
        var native = new EditBootstrap
        {
            Header = EditHeader.For<EditBootstrap>(), ProjectName = inputs.Text(options.ProjectName),
            Flags = (options.Spatial is null ? 0u : 1u) | (options.Owner is null ? 0u : 2u) |
                (options.Header is null ? 0u : 4u) | (options.LengthPrefix is null ? 0u : 8u) |
                (options.RandomBytes is null ? 0u : 16u),
            LengthPrefix = inputs.Text(options.LengthPrefix?.ToUpperInvariant()),
            Site = inputs.Text(options.Spatial?.Site), Building = inputs.Text(options.Spatial?.Building), Storey = inputs.Text(options.Spatial?.Storey),
            Person = inputs.Text(options.Owner?.Person), Organization = inputs.Text(options.Owner?.Organization),
            Application = inputs.Text(options.Owner?.Application), ApplicationIdentifier = inputs.Text(options.Owner?.ApplicationIdentifier),
            ApplicationVersion = inputs.Text(options.Owner?.ApplicationVersion), OwnerTimestamp = options.Owner?.Timestamp ?? 0,
            HeaderStamp = options.Header is { } header ? HeaderInput(inputs, header) : default,
            Random = inputs.Pin(options.RandomBytes),
        };
        var operation = Options(cancellation, expectedRevision);
        var status = EditNative.Bootstrap(handle, &native, &operation, out var result, out var error);
        return Mutation(status, result, error, cancellationToken, created: true);
    }

    public unsafe IfcMutationResult StampHeader(IfcHeaderStamp stamp, ulong? expectedRevision = null,
        CancellationToken cancellationToken = default)
    {
        Require(1UL << 15);
        using var lease = Lease();
        using var cancellation = new EditCancellation(cancellationToken);
        using var inputs = new EditInputs();
        var input = HeaderInput(inputs, stamp);
        var operation = Options(cancellation, expectedRevision);
        var status = EditNative.StampHeader(handle, &input, &operation, out var result, out var error);
        return Mutation(status, result, error, cancellationToken);
    }

    private static EditHeaderStamp HeaderInput(EditInputs inputs, IfcHeaderStamp stamp) => new()
    {
        Header = EditHeader.For<EditHeaderStamp>(), Timestamp = inputs.Text(stamp.Timestamp),
        Authors = inputs.Pin(stamp.Authors?.Select(inputs.Text).ToArray()), OriginatingSystem = inputs.Text(stamp.OriginatingSystem),
    };
}
