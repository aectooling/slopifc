using System.Text.Json;
using Microsoft.Win32.SafeHandles;

namespace SlopIfc;

/// <summary>A Compare v1 operation or endpoint failed. <see cref="IfcEditException.Code"/> is the native edit status.</summary>
public sealed class IfcCompareException : IfcEditException
{
    internal IfcCompareException(IfcEditErrorCode code, string reason = "", IfcEditErrorDetails? details = null)
        : base(code, reason, details) { }
}

public enum IfcCompareMode : uint { Semantic, GuidOnly }

public enum IfcCompareGroupMode : uint { None = 0, SameChange = 1 }

/// <summary>Compare categories. A null category mask selects the mode's defaults.</summary>
[Flags]
public enum IfcCompareCategories : uint
{
    None = 0, Attributes = 1 << 0, Relationships = 1 << 1, Properties = 1 << 2,
    Representation = 1 << 3, Placement = 1 << 4, Provenance = 1 << 5,
}

/// <summary>Execution and budget limits for Compare v1. Zero leaves a limit at its engine default.</summary>
public sealed record IfcCompareLimits
{
    /// <summary>Node, edge and leaf visits across evidence hashing and descent. Default: 0 (unbounded).</summary>
    public ulong Work { get; init; }
    /// <summary>Paired node, edge or leaf visits for tolerance and mismatch descent. Default (0): 4,194,304 (scales at 32 per paired root).</summary>
    public ulong ToleranceVisits { get; init; }
    /// <summary>Typed tolerance-path payload bytes charged during descent. Default (0): 128 MiB (scales at 512 bytes per paired root).</summary>
    public ulong TolerancePayloadBytes { get; init; }
    /// <summary>Maximum root descriptors per side before capacity_exceeded. Default: 0 (unbounded).</summary>
    public ulong Roots { get; init; }
    /// <summary>Same-base fast path: marked rows before overflowing to the full comparison. Default (0): 1,048,576.</summary>
    public ulong WalkRows { get; init; }
    /// <summary>Fault-injection work count at which to cancel deterministically. Default: 0 (disabled).</summary>
    public ulong CancelAtWork { get; init; }
    /// <summary>Total memory cap in bytes for the comparison job and its result. Default: 0 (unbounded).</summary>
    public ulong ScratchLimitBytes { get; init; }
    /// <summary>Owner-local shared subgraph digest memo entries per side. Default (0): 1,048,576.</summary>
    public uint MemoEntries { get; init; }
    /// <summary>Maximum retained unresolved entries; further issues are counted only. Default (0): 10,000.</summary>
    public uint Issues { get; init; }
    /// <summary>Recursion depth bound for anonymous subgraphs; deeper scopes are over_budget. Default (0): 192.</summary>
    public uint Depth { get; init; }
    /// <summary>Default rows per page (up to 500). Default (0): 50.</summary>
    public uint PageRows { get; init; }
    /// <summary>Maximum bytes retained in each STEP value preview. Default (0): 4,096.</summary>
    public uint PreviewBytes { get; init; }
    /// <summary>Same-base fast path: upward walk passes before overflowing to the full comparison. Default (0): 16.</summary>
    public uint WalkPasses { get; init; }
}

public sealed record IfcCompareOptions
{
    public uint Version { get; init; } = 1;
    public IfcCompareMode Mode { get; init; }
    public IfcCompareCategories? Categories { get; init; }
    public double? GeometryToleranceMetres { get; init; }
    /// <summary>Sets the native FAST_PATH_OFF flag to force the full comparison.</summary>
    public bool FastPathOff { get; init; }
    /// <summary>Requests a first-page report for a large same-base comparison.</summary>
    public bool Head { get; init; }
    /// <summary>Collapses identical changes in core memory (<see cref="IfcCompareGroupMode.SameChange"/>).</summary>
    public IfcCompareGroupMode Group { get; init; }
    public IfcCompareLimits Limits { get; init; } = new();

    internal unsafe EditCompareRequest ToNative()
    {
        if (Group is not IfcCompareGroupMode.None and not IfcCompareGroupMode.SameChange)
            throw new IfcCompareException(IfcEditErrorCode.InvalidArgument, $"Unknown compare group mode {Group}.");
        return new()
        {
            Version = Version, DescriptorSize = (uint)sizeof(EditCompareRequest), Mode = (uint)Mode,
            Categories = (uint?)Categories ?? uint.MaxValue,
            Flags = (GeometryToleranceMetres.HasValue ? 1u : 0u) | (FastPathOff ? 2u : 0u) | (Head ? 8u : 0u)
                | (Group == IfcCompareGroupMode.SameChange ? 16u : 0u),
            ToleranceMetres = GeometryToleranceMetres.GetValueOrDefault(),
            Work = Limits.Work, ToleranceVisits = Limits.ToleranceVisits, TolerancePayloadBytes = Limits.TolerancePayloadBytes,
            Roots = Limits.Roots, WalkRows = Limits.WalkRows, CancelAtWork = Limits.CancelAtWork,
            ScratchLimitBytes = Limits.ScratchLimitBytes, MemoEntries = Limits.MemoEntries, Issues = Limits.Issues,
            Depth = Limits.Depth, PageRows = Limits.PageRows, PreviewBytes = Limits.PreviewBytes, WalkPasses = Limits.WalkPasses,
        };
    }
}

public enum IfcComparePageKind : uint { Entries = 1, Products = 2, Groups = 3 }
public enum IfcCompareStatus : uint { Complete, Partial, SchemaMismatch, Head }
public enum IfcCompareSide { From, To }
public enum IfcCompareSection { Entity, Relationship, Property, Representation, Placement, Provenance, Unresolved }
public enum IfcCompareEntryKind
{
    Added, Removed, TypeChanged, AttributeChanged, IdentityChanged, MembershipChanged, PropertyChanged,
    PropertyAdded, PropertyRemoved, SourceChanged, RepresentationChanged, PlacementChanged, HeaderChanged,
    OwnerHistoryChanged, DuplicateGuid, InvalidGuid, UnmatchedKey, UnitMismatch, ToleranceUnresolved,
    TopologyUnresolved, CycleUnresolved, Ambiguous, OverBudget, Unsupported,
}
public enum IfcCompareProductStatus { Added, Removed, Changed, Unresolved }
public enum IfcCompareCategory { Attributes, Relationships, Properties, Representation, Placement, Provenance }

public sealed record IfcComparePageRequest
{
    /// <summary>Rows per page, up to 500. Zero uses the report's page size.</summary>
    public uint Rows { get; init; }
    public IfcCompareSection? Section { get; init; }
    public IfcCompareEntryKind? EntryKind { get; init; }
    /// <summary>A product key from this report's product rows.</summary>
    public long? Product { get; init; }
    public IfcCompareSide? Side { get; init; }
    public ulong? Id { get; init; }
    public IfcCompareProductStatus? Status { get; init; }
    public IfcCompareCategory? Category { get; init; }

    internal unsafe EditComparePageRequest ToNative(IfcComparePageKind kind)
    {
        if (Side.HasValue != Id.HasValue || Product is < 0)
            throw new IfcCompareException(IfcEditErrorCode.InvalidArgument, "Supply side and ID together and a nonnegative product key.");
        return new()
        {
            Version = 1, DescriptorSize = (uint)sizeof(EditComparePageRequest), Kind = (uint)kind, Rows = Rows,
            Section = (int?)Section ?? -1, EntryKind = (int?)EntryKind ?? -1, Product = Product ?? -1,
            Side = (int?)Side ?? -1, Status = (int?)Status ?? -1, Category = (int?)Category ?? -1, Id = Id ?? 0,
        };
    }
}

/// <summary>An owned Compare v1 page. The rows preserve the native JSON, including decimal-string Express IDs.</summary>
public sealed class IfcComparePage
{
    public ReadOnlyMemory<byte> JsonBytes { get; }
    public JsonElement Rows { get; }
    /// <summary>The number of matching rows, or null on a head report.</summary>
    public ulong? Total { get; }
    /// <summary>An opaque cursor for the next page, or null on the last page or a head report.</summary>
    public string? NextCursor { get; }

    internal IfcComparePage(byte[] bytes)
    {
        JsonBytes = bytes;
        using var document = JsonDocument.Parse(bytes);
        var page = document.RootElement;
        Rows = page.GetProperty("rows").Clone();
        var total = page.GetProperty("total");
        Total = total.ValueKind == JsonValueKind.Null ? null : total.GetUInt64();
        NextCursor = page.GetProperty("next").GetString();
    }
}

internal sealed class EditComparisonHandle : SafeHandleZeroOrMinusOneIsInvalid
{
    internal EditComparisonHandle() : base(true) { }
    internal void Initialize(nint pointer) => SetHandle(pointer);
    protected override bool ReleaseHandle() { EditNative.ResultRelease(handle); return true; }
}

/// <summary>An owned, pageable report over two exact views. The report pins both revisions until it is disposed
/// or either model closes. The copied summary, pages and value chunks outlive the report.</summary>
public sealed class IfcComparison : IDisposable
{
    private readonly EditComparisonHandle handle;
    private readonly Func<bool> fromClosed, toClosed;
    private int disposed;

    // Test probe on the calling thread before and after the blocking native compare.
    [ThreadStatic] internal static Action<bool, uint>? CompareViewsProbe;
    /// <summary>Optional native admission callback used by the consumer's close-race test.</summary>
    /// <remarks>An admission callback must not close any edit model, and must not wait, directly or indirectly
    /// (for example by joining another thread), for any edit-model close.
    /// A close waiting for this comparison proceeds after the callback returns.</remarks>
    [ThreadStatic] internal static nint CompareAdmittedProbe;

    public JsonElement Summary { get; }
    public IfcCompareStatus Status { get; }
    public string SummaryJson { get; }
    /// <summary>Grouped changes when <see cref="IfcCompareGroupMode.SameChange"/> was requested; null otherwise.</summary>
    public IReadOnlyList<JsonElement>? Groups { get; }
    /// <summary>The exact UTF-8 summary with execution details and process-local endpoint data omitted.</summary>
    public ReadOnlyMemory<byte> ContentSummaryBytes { get; }
    public bool FastPathRan { get; }
    public ulong HashedBaseRows { get; }

    private unsafe IfcComparison(EditComparisonHandle handle, Func<bool> fromClosed, Func<bool> toClosed)
    {
        this.handle = handle;
        this.fromClosed = fromClosed;
        this.toClosed = toClosed;
        EditCompareResultView view;
        EditNative.CheckView(EditNative.ResultCompareView(handle.DangerousGetHandle(), &view, (uint)sizeof(EditCompareResultView)));
        SummaryJson = Native.Decode(view.Summary);
        using var document = JsonDocument.Parse(SummaryJson);
        Summary = document.RootElement.Clone();
        Status = (IfcCompareStatus)view.Status;
        ContentSummaryBytes = Native.Copy<byte>(view.ContentSummary);
        FastPathRan = (view.Flags & 1) != 0;
        HashedBaseRows = view.HashedBaseRows;
        if (Summary.TryGetProperty("group", out var groupProp) && groupProp.GetString() == "same_change")
        {
            var collected = new List<JsonElement>();
            string? cursor = null;
            do
            {
                var page = GetPage(IfcComparePageKind.Groups, new() { Rows = 500 }, cursor);
                foreach (var row in page.Rows.EnumerateArray()) collected.Add(row.Clone());
                cursor = page.NextCursor;
            } while (cursor is not null);
            Groups = collected;
        }
    }

    /// <summary>Compares two pinned revisions synchronously.</summary>
    /// <remarks>Disposing either endpoint owner revokes an active comparison and waits for its pins on
    /// both owners to be released. Caller cancellation throws <see cref="IfcCompareException"/> with
    /// <see cref="IfcEditErrorCode.Cancelled"/>. Closing an endpoint throws <see cref="IfcCompareException"/>
    /// with <see cref="IfcEditErrorCode.ClosedModel"/>. Compare observes close at the next checkpoint.
    /// It checks at record, value, row and page-entry boundaries and in bounded batches of simple
    /// iterations. The wait is bounded by work on the largest single record, aggregate, row or
    /// page entry and does not grow with model size. Byte loops that already poll use 64 KiB
    /// checkpoints as an implementation detail. Shared STEP parsing processes a token or value
    /// atomically. Bulk zeroing and freeing of compare-owned buffers and scanning empty words or
    /// slots of compare-owned bitsets and hash tables are not counted. Raising the depth limit raises
    /// the bound for cycle detection along the active record path proportionally.</remarks>
    public static unsafe IfcComparison Compare(IfcEditView from, IfcEditView to, IfcCompareOptions? options = null,
        CancellationToken cancellationToken = default)
    {
        ArgumentNullException.ThrowIfNull(from);
        ArgumentNullException.ThrowIfNull(to);
        if (options?.Head == true) IfcEditModel.Require(EditNative.FeatureCompareHeadV1);
        EditComparisonHandle? owned = null;
        try
        {
            using var fromCompare = from.Owner.EnterCompare();
            using var toCompare = to.Owner.EnterCompare();
            using var fromLease = from.Lease();
            using var toLease = to.Lease();
            IfcEditView.CheckOwner(from.OwnerClosed);
            IfcEditView.CheckOwner(to.OwnerClosed);
            using var cancellation = new EditCancellation(cancellationToken, allowPreCancelled: true);
            var request = new EditCompareRequestV2 { Base = (options ?? new()).ToNative(), Admitted = CompareAdmittedProbe };
            if (request.Admitted != 0) request.Base.DescriptorSize = (uint)sizeof(EditCompareRequestV2);
            var fromName = EditNative.Utf8(from.Name);
            var toName = EditNative.Utf8(to.Name);
            fixed (byte* first = fromName, second = toName)
            {
                request.Base.FromName = new() { Pointer = (nint)first, Length = (ulong)fromName.Length };
                request.Base.ToName = new() { Pointer = (nint)second, Length = (ulong)toName.Length };
                var probe = CompareViewsProbe;
                probe?.Invoke(true, 0);
                owned = new EditComparisonHandle();
                var status = EditNative.CompareViews(from.Pointer, to.Pointer, &request.Base, cancellation.Pointer,
                    out var pointer, out var error);
                owned.Initialize(pointer);
                try { EditNative.CheckCompare(status, error); }
                finally { probe?.Invoke(false, status); }
                IfcEditView.CheckOwner(from.OwnerClosed);
                IfcEditView.CheckOwner(to.OwnerClosed);
                return new(owned, from.OwnerClosed, to.OwnerClosed);
            }
        }
        catch
        {
            // Lease cleanup can throw after native Compare succeeded.
            owned?.Dispose();
            throw;
        }
    }

    public unsafe IfcComparePage GetPage(IfcComparePageKind kind, IfcComparePageRequest? request = null, string? cursor = null)
    {
        using var lease = Lease();
        var native = (request ?? new()).ToNative(kind);
        byte[]? bytes = null;
        if (cursor is not null)
        {
            if (cursor.Length != 128) throw InvalidCursor();
            try { bytes = Convert.FromHexString(cursor); }
            catch (FormatException) { throw InvalidCursor(); }
        }
        fixed (byte* resume = bytes)
        {
            var status = EditNative.ComparePage(handle.DangerousGetHandle(), &native, resume, null, out var result, out var error);
            using var owned = new EditResult(result);
            EditNative.CheckCompare(status, error);
            return new(Native.Copy<byte>(owned.View().Bytes));
        }
    }

    private static IfcCompareException InvalidCursor() =>
        new(IfcEditErrorCode.InvalidCursor, "Expected a 64-byte Compare cursor in hexadecimal.");

    /// <summary>Copies up to 64 KiB of verbatim STEP from an attribute on the selected endpoint.</summary>
    public byte[] ReadValue(IfcCompareSide side, ulong id, uint attribute, ulong offset = 0, uint length = 65536)
    {
        using var lease = Lease();
        var status = EditNative.CompareValue(handle.DangerousGetHandle(), (uint)side, id, attribute, offset, length,
            out var result, out var error);
        using var owned = new EditResult(result);
        EditNative.CheckCompare(status, error);
        return Native.Copy<byte>(owned.View().Bytes);
    }

    private HandleLease Lease()
    {
        ObjectDisposedException.ThrowIf(Volatile.Read(ref disposed) != 0, this);
        IfcEditView.CheckOwner(fromClosed);
        IfcEditView.CheckOwner(toClosed);
        return new(handle);
    }

    public void Dispose()
    {
        if (Interlocked.Exchange(ref disposed, 1) == 0) handle.Dispose();
    }
}
