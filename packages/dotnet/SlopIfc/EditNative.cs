using System.Runtime.InteropServices;
using System.Text;
using Microsoft.Win32.SafeHandles;

namespace SlopIfc;

/// <summary>Native edit ABI v1 status codes (<c>SlopIfcEditStatus</c>).</summary>
public enum IfcEditErrorCode : uint
{
    Ok = 0, InvalidArgument = 1, OutOfMemory = 2, ClosedModel = 3, StaleRevision = 4, Cancelled = 5,
    InvalidState = 6, UnknownEntity = 7, WrongValueKind = 8, RequiredAttribute = 9, DerivedAttribute = 10,
    Arity = 11, AttributeIndex = 12, MissingReference = 13, PropertyNotInSet = 14, DuplicateSetName = 15,
    UnnamedInheritedSet = 16, PropertyTypeChange = 17, ProductNotOwner = 18, WrongEntityType = 19,
    OwnerHistoryRequired = 20, DuplicateProperty = 21, AmbiguousOccurrenceSet = 22, EntityNotEditable = 23,
    InvalidValue = 24, InvalidPropertyRequest = 25, InvalidPropertyGraph = 26, InvalidOwnerHistory = 27,
    EmptyProducts = 28, DuplicateProduct = 29, EmptyProperties = 30, DuplicateGlobalId = 31,
    InsufficientEntropy = 32, ResourceLimit = 33, InvalidEntityId = 34, AttributeNotFound = 35,
    IdentityAttribute = 36, StructuralAttribute = 37, DuplicateAttribute = 38, AmbiguousSelection = 39,
    PropertyNotFound = 40, InternalError = 41, UnsupportedOperation = 42, ReferrersBlocked = 43,
    ParseError = 44, IoError = 45, TransactionActive = 46, SaveChunkPending = 47, SaveChunkMismatch = 48,
    SaveDeliveryIncomplete = 49, WrongOwner = 50, SaveReleased = 51, SaveFailed = 52,
    InvalidDestinationPath = 54, DestinationChanged = 55, DestinationIdentityUnavailable = 56,
    DestinationExists = 57, DestinationInUse = 58, ReplacementFailed = 59,
    ExternalOutcomeUnknown = 63, DestinationContentChanged = 64,
    InheritedPropertySet = 65, TypeNotOwner = 66, RequiredInverse = 67, EmptyTypes = 68, DuplicateType = 69,
    StringTooLong = 70, MissingEntropy = 71, InvalidColumns = 72, InvalidDirection = 73,
    InvalidPlacement = 74, InvalidProfile = 75, InvalidSweep = 76, RevolutionAxisClearance = 77,
    InvalidUnits = 78, InvalidBodyContext = 79, InvalidRepresentation = 80, InvalidContainer = 81,
    InvalidMappingScale = 82, EndpointExpired = 90, InvalidCursor = 91, CapacityExceeded = 92,
    Frozen = 93, EditListRefused = 94, UnsupportedVersion = 97,
    InvalidTopology = 98, InvalidBrepGeometry = 99, BrepEncodingUnavailable = 100,
}

/// <summary>Owned details of a native edit error. Absent indices and revisions are null; absent IDs are 0.</summary>
public sealed record IfcDeleteReferrer(ulong EntityId, ulong TargetId, uint? AttributeIndex, string EntityType);

public sealed record IfcEditErrorDetails(
    ulong? RequestIndex, ulong? ProductIndex, ulong? ExpectedRevision, ulong? CurrentRevision,
    ulong EntityId, ulong ReferencedId, ulong? AttributeIndex, string? EntityType, string? AttributeName,
    string? ExpectedKind, string? ReceivedKind, string? PropertyName, string? SetName)
{
    public ulong? RequestedAttributeIndex { get; init; }
    public ulong? RecordArity { get; init; }
    public ulong? SchemaArity { get; init; }
    public ulong? RequiredRandomBytes { get; init; }
    public ulong PropertyId { get; init; }
    public ulong PropertySetId { get; init; }
    public string? ExpectedType { get; init; }
    public string? RequestedAttributeName { get; init; }
    public string? Column { get; init; }
    public ulong? RingIndex { get; init; }
    public ulong? TableRow { get; init; }
}

/// <summary>A refusal or failure from the native edit ABI, with its stable code and details.</summary>
public class IfcEditException : IfcException
{
    public IfcEditErrorCode Code { get; }
    public string Reason { get; }
    public IfcEditErrorDetails? Details { get; }
    private static string Describe(IfcEditErrorCode code, string reason, IfcEditErrorDetails? details)
    {
        if (details?.EntityType is not { } entity)
            return reason.Length == 0 ? code.ToString() : $"{code}: {reason}";
        var row = details.RequestIndex is { } index ? $"row {index}, " :
            details.EntityId != 0 ? $"#{details.EntityId} " : "";
        var attribute = details.AttributeName is { } name ? $".{name}" : "";
        var expected = details.SchemaArity is { } arity ? $"{arity} attributes" : details.ExpectedType ?? details.ExpectedKind;
        var suffix = expected is null ? "" : $", expected {expected}";
        return $"{code}: {row}{entity}{attribute}: {reason}{suffix}";
    }

    public IfcEditException(IfcEditErrorCode code, string reason, IfcEditErrorDetails? details = null)
        : base(Describe(code, reason, details), (uint)code)
    {
        Code = code; Reason = reason; Details = details;
    }

    internal IfcEditException(IfcEditException source, string message)
        : base(message, (uint)source.Code, source)
    {
        Code = source.Code; Reason = source.Reason; Details = source.Details;
    }

    protected IfcEditException(IfcEditErrorCode code, string reason, IfcEditErrorDetails? details, Exception innerException)
        : base(Describe(code, reason, details), (uint)code, innerException)
    {
        Code = code; Reason = reason; Details = details;
    }
}

public sealed class IfcStaleRevisionException : IfcEditException
{
    internal IfcStaleRevisionException(string reason, IfcEditErrorDetails? details)
        : base(IfcEditErrorCode.StaleRevision, reason, details) { }
}

public sealed class IfcReferencedEntityException : IfcEditException
{
    public ulong ReferrerCount { get; }
    public IReadOnlyList<IfcDeleteReferrer> Referrers { get; }

    internal IfcReferencedEntityException(string reason, IfcEditErrorDetails? details, ulong count,
        IReadOnlyList<IfcDeleteReferrer> referrers) : base(IfcEditErrorCode.ReferrersBlocked, reason, details)
    {
        ReferrerCount = count;
        Referrers = referrers;
    }
}

[StructLayout(LayoutKind.Sequential)]
internal struct EditOptions
{
    public uint AbiVersion, DescriptorSize;
    public ulong Reserved;
    public uint Flags, ReservedFlags;
    public ulong ExpectedRevision, MemoryCapBytes;
    public nint Cancellation;
    internal static EditOptions Create(nint cancellation) =>
        new() { AbiVersion = 1, DescriptorSize = (uint)Marshal.SizeOf<EditOptions>(), Cancellation = cancellation };
}

[StructLayout(LayoutKind.Sequential)]
internal struct EditState
{
    public uint Lifecycle, Dirty;
    public ulong Revision, SavedRevision, StorageGeneration, EntityCount, SlotHighWater, UndoCount, RedoCount,
        RequestedBytes, PeakRequestedBytes, OwnerGeneration;
}

[StructLayout(LayoutKind.Sequential)]
internal struct EditChange
{
    public ulong Revision;
    public uint SemanticsChanged, GeometryChanged;
    public NativeSpan TouchedIds;
    public ulong EntityCount, SlotHighWater;
}

[StructLayout(LayoutKind.Sequential)]
internal struct EditClearPreflight { public ulong Needed, Available, Live, Reclaimable; public uint Fits, Reserved; }

[StructLayout(LayoutKind.Sequential)]
internal struct EditResultView
{
    public uint AbiVersion, DescriptorSize;
    public ulong Reserved;
    public uint Kind, Final;
    public ulong Ordinal;
    public EditState State;
    public EditChange Change;
    public EditClearPreflight Preflight;
    public NativeSpan Bytes;
    public ulong HistoryBytes;
}

[StructLayout(LayoutKind.Sequential)]
internal struct EditCursor
{
    public uint AbiVersion, DescriptorSize;
    public ulong Reserved, OwnerGeneration, Revision, StorageGeneration, NextSlot;
}

[StructLayout(LayoutKind.Sequential)]
internal struct EditReadRow
{
    public ulong Id, Slot;
    public uint TypeId, AttributeCount;
    public NativeSpan TypeName, Guid;
    internal NativeEntity ToEntity() => new()
    {
        AbiVersion = 1, DescriptorSize = 64, Id = Id, TypeId = TypeId, AttributeCount = AttributeCount,
        TypeName = TypeName, Guid = Guid,
    };
}

[StructLayout(LayoutKind.Sequential)]
internal struct EditReadView
{
    public uint AbiVersion, DescriptorSize;
    public ulong Reserved;
    public EditCursor Cursor;
    public ulong Count;
    public nint Rows, Integers;
    public NativeSpan Bytes;
}

[StructLayout(LayoutKind.Sequential)]
internal struct EditErrorView
{
    public uint AbiVersion, DescriptorSize;
    public ulong Reserved;
    public uint Code, ReservedStatus;
    public NativeSpan Reason;
    public ulong RequestIndex, ProductIndex, ExpectedRevision, CurrentRevision, EntityId, ReferencedId,
        AttributeIndex, RequestedAttributeIndex, RecordArity, SchemaArity, RequiredRandomBytes, PropertyId, PropertySetId;
    public NativeSpan EntityType, ExpectedType, AttributeName, RequestedAttributeName, ExpectedKind, ReceivedKind,
        PropertyName, SetName, Column;
    public ulong RingIndex, TableRow;
}

[StructLayout(LayoutKind.Sequential)]
internal unsafe struct EditFileIdentity { public ulong Volume; public fixed byte File[16]; }

[StructLayout(LayoutKind.Sequential)]
internal struct EditPathIdentityView
{
    public uint AbiVersion, DescriptorSize;
    public ulong Reserved;
    public uint IdentityStrength, Exists;
    public EditFileIdentity ParentIdentity, FileIdentity;
    public NativeSpan CanonicalParent, CanonicalLeaf, ResolvedPath;
}

[StructLayout(LayoutKind.Sequential)]
internal struct EditPathTimings
{
    public ulong ProduceNs, FlushNs, QueueNs, ReplaceNs;
}

[StructLayout(LayoutKind.Sequential)]
internal unsafe struct EditPathOutcomeView
{
    public uint AbiVersion, DescriptorSize;
    public ulong Reserved;
    public uint IdentityStrength;
    public ulong Revision, ByteCount;
    public EditFileIdentity InstalledIdentity;
    public NativeSpan ResolvedPath;
    public fixed byte Sha256[32];
    public EditPathTimings Timings;
}

[StructLayout(LayoutKind.Sequential)]
internal unsafe struct EditListOptions
{
    public uint AbiVersion, DescriptorSize;
    public ulong Reserved;
    public uint Flags, ReservedFlags;
    public fixed byte Seed[16];
    public nint Cancellation;
}

[StructLayout(LayoutKind.Sequential)]
internal struct EditListOutcome
{
    public uint Layer, Index, Outcome, Reason;
    public ulong Entity, Related;
    public uint OverridesUpstream, Reserved;
}

[StructLayout(LayoutKind.Sequential)]
internal struct EditListView
{
    public uint AbiVersion, DescriptorSize;
    public ulong Reserved;
    public uint Emitted, ReservedEmitted;
    public ulong Revision, Applied, Unchanged, Overridden, Duplicate, Skipped, Refused;
    public NativeSpan Outcomes, AffectedProducts;
    public NativeSpan Report;
}

[StructLayout(LayoutKind.Sequential)]
internal struct EditReferenceIndexInfo
{
    public ulong SegmentBytes, DeltaBytes, FilterBytes, CoveredTargets, Edges, BuildPeak, FallbackScans,
        ScannedBodies, LinkOperations;
    public uint Present, Flags;
}

// A close must complete even when a managed monitor wait is interrupted.
internal struct CloseInterrupt
{
    private ThreadInterruptedException? interrupted;
    // Test probe on the disposing thread after interruption of a gate acquisition.
    [ThreadStatic] internal static Action? GateInterruptedProbe;

    internal void Enter(object gate)
    {
        var taken = false;
        while (!taken)
        {
            try { Monitor.Enter(gate, ref taken); }
            catch (ThreadInterruptedException error)
            {
                interrupted ??= error;
                GateInterruptedProbe?.Invoke();
            }
        }
    }

    internal void Wait(object gate)
    {
        try { Monitor.Wait(gate); }
        catch (ThreadInterruptedException error) { interrupted ??= error; }
    }

    internal void Rethrow()
    {
        if (interrupted is not null) System.Runtime.ExceptionServices.ExceptionDispatchInfo.Throw(interrupted);
    }
}

/// <summary>One strong reference to a native edit model. Final release closes and releases it,
/// after every <see cref="HandleLease"/> taken for a call has been returned.</summary>
internal sealed class EditModelHandle : SafeHandleZeroOrMinusOneIsInvalid
{
    private static long live;
    private readonly object compareGate = new();
    private int compares;
    private bool closeComplete;
    private int closing;
    // Test probe immediately before waiting for managed comparison leases or another disposer.
    [ThreadStatic] internal static Action<bool>? CompareCloseWaitingProbe;
    internal bool IsClosing => Volatile.Read(ref closing) != 0;
    /// <summary>Native edit model references owned by managed handles in this process.</summary>
    internal static long Live => Interlocked.Read(ref live);
    internal EditModelHandle(nint value) : base(true)
    {
        SetHandle(value);
        Interlocked.Increment(ref live);
    }
    internal HandleLease Lease()
    {
        ObjectDisposedException.ThrowIf(IsClosing, this);
        var lease = new HandleLease(this);
        if (!IsClosing) return lease;
        lease.Dispose();
        throw new ObjectDisposedException(nameof(EditModelHandle));
    }

    internal void CloseOwner(ref CloseInterrupt interrupt)
    {
        var completing = Interlocked.Exchange(ref closing, 1) == 0;
        if (completing)
        {
            try
            {
                using var lease = new HandleLease(this);
                EditNative.Close(handle);
            }
            finally
            {
                Dispose();
                WaitForClose(completing, ref interrupt);
            }
        }
        else WaitForClose(completing, ref interrupt);
    }

    private void WaitForClose(bool completing, ref CloseInterrupt interrupt)
    {
        interrupt.Enter(compareGate);
        try
        {
            // Native close releases its pins before returning. Managed
            // calls still have to unwind their leases on the input views.
            while (completing ? compares != 0 : !closeComplete)
            {
                CompareCloseWaitingProbe?.Invoke(completing);
                interrupt.Wait(compareGate);
            }
            if (completing)
            {
                closeComplete = true;
                Monitor.PulseAll(compareGate);
            }
        }
        finally { Monitor.Exit(compareGate); }
    }

    internal CompareLease EnterCompare()
    {
        lock (compareGate)
        {
            if (IsClosing) throw new IfcCompareException(IfcEditErrorCode.ClosedModel);
            compares++;
        }
        return new(this);
    }

    internal readonly struct CompareLease(EditModelHandle owner) : IDisposable
    {
        public void Dispose()
        {
            var interrupt = new CloseInterrupt();
            interrupt.Enter(owner.compareGate);
            try { if (--owner.compares == 0) Monitor.PulseAll(owner.compareGate); }
            finally { Monitor.Exit(owner.compareGate); }
            interrupt.Rethrow();
        }
    }

    protected override bool ReleaseHandle()
    {
        if (!IsClosing) EditNative.Close(handle);
        EditNative.Release(handle);
        Interlocked.Decrement(ref live);
        return true;
    }
}

internal sealed class EditCancellationHandle : SafeHandleZeroOrMinusOneIsInvalid
{
    internal EditCancellationHandle(nint value) : base(true) => SetHandle(value);
    protected override bool ReleaseHandle() { EditNative.CancelRelease(handle); return true; }
}

internal sealed class EditPathIdentityHandle : SafeHandleZeroOrMinusOneIsInvalid
{
    internal EditPathIdentityHandle(nint value) : base(true) => SetHandle(value);
    protected override bool ReleaseHandle() { EditNative.PathIdentityRelease(handle); return true; }
}

/// <summary>A native cancellation token bound to a managed token for the duration of one call.</summary>
internal sealed class EditCancellation : IDisposable
{
    private readonly EditCancellationHandle? handle;
    private readonly CancellationTokenRegistration registration;
    private readonly HandleLease lease;
    internal nint Pointer { get; }
    internal EditCancellation(CancellationToken token, bool allowPreCancelled = false)
    {
        if (!allowPreCancelled) token.ThrowIfCancellationRequested();
        if (!token.CanBeCanceled) return;
        EditNative.Check(EditNative.CancelCreate(out var pointer), 0);
        handle = new(pointer);
        var leased = false;
        try
        {
            lease = new(handle);
            leased = true;
            Pointer = pointer;
            registration = token.Register(static state => EditNative.CancelRequest(((EditCancellationHandle)state!).DangerousGetHandle()), handle);
        }
        catch
        {
            // Register can throw (for example on a disposed token source); release the native token now.
            if (leased) lease.Dispose();
            handle.Dispose();
            throw;
        }
    }
    public void Dispose()
    {
        if (handle is null) return;
        registration.Dispose();
        lease.Dispose();
        handle.Dispose();
    }
}

/// <summary>An owned native result released on dispose.</summary>
internal readonly struct EditResult : IDisposable
{
    internal nint Pointer { get; }
    internal EditResult(nint pointer) => Pointer = pointer;
    public void Dispose() { if (Pointer != 0) EditNative.ResultRelease(Pointer); }
    internal unsafe EditResultView View()
    {
        EditResultView view;
        EditNative.CheckView(EditNative.ResultView(Pointer, &view, (uint)sizeof(EditResultView)));
        return view;
    }
    internal unsafe EditReadView Read()
    {
        EditReadView view;
        EditNative.CheckView(EditNative.ResultReadView(Pointer, &view, (uint)sizeof(EditReadView)));
        return view;
    }
    internal ReadOnlySpan<byte> Bytes() => Native.ReadSpan<byte>(Read().Bytes);
    internal ReadOnlySpan<ulong> Integers()
    {
        var view = Read();
        return Native.ReadSpan<ulong>(new NativeSpan { Pointer = view.Integers, Length = view.Count });
    }
    internal ReadOnlySpan<EditReadRow> Rows()
    {
        var view = Read();
        return Native.ReadSpan<EditReadRow>(new NativeSpan { Pointer = view.Rows, Length = view.Count });
    }
}

internal static unsafe partial class EditNative
{
    private const string Library = Native.Library;
    internal const uint FeatureOverlayBase = 1u << 22, FeatureEditListV1 = 1u << 23;
    internal const uint ListSkipRefused = 1u << 0, ListSeed = 1u << 1;
    internal const uint PathDeliveryOnly = 1u << 0, NoReplace = 1u << 1;

    internal static void CheckCloseAllowed() => CheckCompare(CloseChecked(0, out var error), error);

    internal const uint ExpectedAbiVersion = 3;

    internal static void EnsureFeatures()
    {
        if (AbiVersion() != ExpectedAbiVersion) throw new IfcException($"SlopIfc native edit ABI mismatch: managed binding requires {ExpectedAbiVersion}.");
        const ulong required = FeatureOverlayBase | FeatureEditListV1;
        if ((Features() & required) != required)
            throw new IfcException("The loaded SlopIfc native library lacks frozen bases and edit lists.");
    }

    internal static void CheckView(uint status)
    {
        if (status != 0) throw new IfcException("Incompatible native edit result view.", status);
    }

    /// <summary>Throws for a failed call and releases its error handle.</summary>
    internal static void Check(uint status, nint error, CancellationToken cancellationToken = default)
    {
        if (status == 0) { if (error != 0) ErrorRelease(error); return; }
        throw Exception(status, error, cancellationToken);
    }

    internal static Exception Exception(uint status, nint error, CancellationToken cancellationToken = default,
        bool compare = false)
    {
        string reason;
        IfcEditErrorDetails? details = null;
        try
        {
            if (error != 0)
            {
                EditErrorView view = new() { TableRow = ulong.MaxValue };
                if (ErrorView(error, &view, (uint)sizeof(EditErrorView)) == 0)
                {
                    reason = Native.Decode(view.Reason);
                    details = new(Optional(view.RequestIndex), Optional(view.ProductIndex), Optional(view.ExpectedRevision),
                        Optional(view.CurrentRevision), view.EntityId, view.ReferencedId, Optional(view.AttributeIndex),
                        Text(view.EntityType), Text(view.AttributeName), Text(view.ExpectedKind), Text(view.ReceivedKind),
                        Text(view.PropertyName), Text(view.SetName))
                    {
                        RequestedAttributeIndex = Optional(view.RequestedAttributeIndex), RecordArity = Optional(view.RecordArity),
                        SchemaArity = Optional(view.SchemaArity), RequiredRandomBytes = Optional(view.RequiredRandomBytes),
                        PropertyId = view.PropertyId, PropertySetId = view.PropertySetId, ExpectedType = Text(view.ExpectedType),
                        RequestedAttributeName = Text(view.RequestedAttributeName), Column = Text(view.Column),
                        RingIndex = Optional(view.RingIndex), TableRow = Optional(view.TableRow),
                    };
                }
                else reason = Marshal.PtrToStringUTF8(LastError()) ?? "";
                if (status == (uint)IfcEditErrorCode.ReferrersBlocked)
                {
                    EditReferrerView blocked;
                    if (ErrorReferrers(error, &blocked, (uint)sizeof(EditReferrerView)) == 0)
                    {
                        var rows = Native.ReadSpan<EditReferrer>(new NativeSpan { Pointer = blocked.Referrers, Length = blocked.Count });
                        var copied = new IfcDeleteReferrer[rows.Length];
                        for (var i = 0; i < rows.Length; i++)
                        {
                            var row = rows[i];
                            copied[i] = new(row.Entity, row.Target,
                                row.AttributeIndex == uint.MaxValue ? null : row.AttributeIndex, Native.Decode(row.Type));
                        }
                        return new IfcReferencedEntityException(reason, details, blocked.Total, copied);
                    }
                }
            }
            else reason = Marshal.PtrToStringUTF8(LastError()) ?? "";
        }
        finally { if (error != 0) ErrorRelease(error); }
        var code = (IfcEditErrorCode)status;
        if (code == IfcEditErrorCode.StaleRevision) return new IfcStaleRevisionException(reason, details);
        if (compare) return new IfcCompareException(code, reason, details);
        if (code == IfcEditErrorCode.Cancelled) return new OperationCanceledException(reason.Length == 0 ? "Cancelled." : reason, cancellationToken);
        if (code == IfcEditErrorCode.ClosedModel) return new ObjectDisposedException("IFC edit model", reason);
        if (code == IfcEditErrorCode.ReferrersBlocked) return new IfcReferencedEntityException(reason, details, 0, []);
        return new IfcEditException(code, reason, details);
    }
    private static ulong? Optional(ulong value) => value == ulong.MaxValue ? null : value;
    private static string? Text(NativeSpan span) => span.Length == 0 ? null : Native.Decode(span);

    internal static byte[] Utf8(string text) => Encoding.UTF8.GetBytes(text);

    [LibraryImport(Library, EntryPoint = "slopifc_native_edit_abi_version")] internal static partial uint AbiVersion();
    [LibraryImport(Library, EntryPoint = "slopifc_native_edit_features")] internal static partial ulong Features();
    [LibraryImport(Library, EntryPoint = "slopifc_native_edit_last_error")] internal static partial nint LastError();
    [LibraryImport(Library, EntryPoint = "slopifc_native_edit_error_view")] internal static partial uint ErrorView(nint error, EditErrorView* view, uint capacity);
    [LibraryImport(Library, EntryPoint = "slopifc_native_edit_error_release")] internal static partial void ErrorRelease(nint error);
    [LibraryImport(Library, EntryPoint = "slopifc_native_edit_result_view")] internal static partial uint ResultView(nint result, EditResultView* view, uint capacity);
    [LibraryImport(Library, EntryPoint = "slopifc_native_edit_result_read_view")] internal static partial uint ResultReadView(nint result, EditReadView* view, uint capacity);
    [LibraryImport(Library, EntryPoint = "slopifc_native_edit_result_edit_list_view")] internal static partial uint ResultEditListView(nint result, EditListView* view, uint capacity);
    [LibraryImport(Library, EntryPoint = "slopifc_native_edit_result_release")] internal static partial void ResultRelease(nint result);
    [LibraryImport(Library, EntryPoint = "slopifc_native_edit_cancel_create")] internal static partial uint CancelCreate(out nint token);
    [LibraryImport(Library, EntryPoint = "slopifc_native_edit_cancel_request")] internal static partial void CancelRequest(nint token);
    [LibraryImport(Library, EntryPoint = "slopifc_native_edit_cancel_release")] internal static partial void CancelRelease(nint token);

    [LibraryImport(Library, EntryPoint = "slopifc_native_edit_open_bytes")] internal static partial uint OpenBytes(byte* data, ulong length, EditOptions* options, out nint model, out nint error);
    [LibraryImport(Library, EntryPoint = "slopifc_native_edit_open_path")] internal static partial uint OpenPath(byte* path, ulong length, EditOptions* options, out nint model, out nint error);
    [LibraryImport(Library, EntryPoint = "slopifc_native_edit_close")] internal static partial void Close(nint model);
    [LibraryImport(Library, EntryPoint = "slopifc_native_edit_close_checked")] private static partial uint CloseChecked(nint model, out nint error);
    [LibraryImport(Library, EntryPoint = "slopifc_native_edit_release")] internal static partial void Release(nint model);
    [LibraryImport(Library, EntryPoint = "slopifc_native_edit_get_state")] internal static partial uint GetState(EditModelHandle model, out nint result, out nint error);
    [LibraryImport(Library, EntryPoint = "slopifc_native_edit_read_state")] internal static partial uint ReadState(EditModelHandle model, EditState* state, uint capacity, out nint error);

    [LibraryImport(Library, EntryPoint = "slopifc_native_edit_cursor_begin")] internal static partial uint CursorBegin(EditModelHandle model, EditCursor* cursor, uint capacity, out nint error);
    [LibraryImport(Library, EntryPoint = "slopifc_native_edit_read_entities")] internal static partial uint ReadEntities(EditModelHandle model, EditCursor* cursor, uint limit, out nint result, out nint error);
    [LibraryImport(Library, EntryPoint = "slopifc_native_edit_find_entity")] internal static partial uint FindEntity(EditModelHandle model, ulong id, out nint result, out nint error);
    [LibraryImport(Library, EntryPoint = "slopifc_native_edit_find_element_by_guid")] internal static partial uint FindElementByGuid(EditModelHandle model, byte* guid, ulong length, out nint result, out nint error);
    [LibraryImport(Library, EntryPoint = "slopifc_native_edit_project_metadata")] internal static partial uint ProjectMetadata(EditModelHandle model, ulong* ids, ulong count, nint cancellation, out nint result, out nint error);
    [LibraryImport(Library, EntryPoint = "slopifc_native_edit_get_type_counts")] internal static partial uint GetTypeCounts(EditModelHandle model, out nint result, out nint error);
    [LibraryImport(Library, EntryPoint = "slopifc_native_edit_query_type")] internal static partial uint QueryType(EditModelHandle model, byte* name, ulong length, uint includeSubtypes, out nint result, out nint error);
    [LibraryImport(Library, EntryPoint = "slopifc_native_edit_get_schema")] internal static partial uint GetSchema(EditModelHandle model, out nint result, out nint error);
    [LibraryImport(Library, EntryPoint = "slopifc_native_edit_get_open_diagnostics")] internal static partial uint GetOpenDiagnostics(EditModelHandle model, out nint result, out nint error);
    [LibraryImport(Library, EntryPoint = "slopifc_native_edit_get_attribute_name")] internal static partial uint GetAttributeName(EditModelHandle model, ulong id, uint index, out nint result, out nint error);
    [LibraryImport(Library, EntryPoint = "slopifc_native_edit_value")] internal static partial uint Value(EditModelHandle model, ulong id, uint* path, ulong count, out NativeValue value, out nint result, out nint error);
    [LibraryImport(Library, EntryPoint = "slopifc_native_edit_is_a")] internal static partial uint IsA(EditModelHandle model, ulong id, byte* name, ulong length, out uint result, out nint error);
    [LibraryImport(Library, EntryPoint = "slopifc_native_edit_query_semantics_binary")] internal static partial uint QuerySemanticsBinary(EditModelHandle model, ulong* ids, ulong count, uint includeType, nint cancellation, out nint result, out nint error);
    [LibraryImport(Library, EntryPoint = "slopifc_native_edit_get_source_digest")] internal static partial uint GetSourceDigest(EditModelHandle model, out nint result, out nint error);

    [LibraryImport(Library, EntryPoint = "slopifc_native_edit_save_begin")] internal static partial uint SaveBegin(EditModelHandle model, uint chunkSize, EditOptions* options, out nint save, out nint error);
    [LibraryImport(Library, EntryPoint = "slopifc_native_edit_save_next")] internal static partial uint SaveNext(nint save, out nint result, out nint error);
    [LibraryImport(Library, EntryPoint = "slopifc_native_edit_save_accept")] internal static partial uint SaveAccept(nint save, ulong ordinal, out nint error);
    [LibraryImport(Library, EntryPoint = "slopifc_native_edit_save_buffered")] internal static partial uint SaveBuffered(EditModelHandle model, EditOptions* options, out nint bytes, out nint save, out nint error);
    [LibraryImport(Library, EntryPoint = "slopifc_native_edit_release_save")] internal static partial void ReleaseSave(nint save);
    [LibraryImport(Library, EntryPoint = "slopifc_native_edit_save_publish_path_ex")] internal static partial uint SavePublishPathEx(EditModelHandle model, byte* path, ulong length, EditOptions* options, nint expectedDestination, byte* expectedSha256, uint flags, out nint outcome, out nint error);
    [LibraryImport(Library, EntryPoint = "slopifc_native_edit_path_identity")] internal static partial uint PathIdentity(byte* path, ulong length, out nint identity, out nint error);
    [LibraryImport(Library, EntryPoint = "slopifc_native_edit_path_identity_view")] internal static partial uint PathIdentityView(EditPathIdentityHandle identity, EditPathIdentityView* view, uint capacity);
    [LibraryImport(Library, EntryPoint = "slopifc_native_edit_path_identity_release")] internal static partial void PathIdentityRelease(nint identity);
    [LibraryImport(Library, EntryPoint = "slopifc_native_edit_path_outcome_view")] internal static partial uint PathOutcomeView(nint outcome, EditPathOutcomeView* view, uint capacity);
    [LibraryImport(Library, EntryPoint = "slopifc_native_edit_path_outcome_release")] internal static partial void PathOutcomeRelease(nint outcome);

    [LibraryImport(Library, EntryPoint = "slopifc_native_edit_find_property_by_name")] internal static partial uint FindPropertyByName(EditModelHandle model, ulong id, byte* set, ulong setLength, byte* property, ulong propertyLength, out nint result, out nint error);
    [LibraryImport(Library, EntryPoint = "slopifc_native_edit_find_properties_by_name")] internal static partial uint FindPropertiesByName(EditModelHandle model, ulong* ids, ulong count, byte* set, ulong setLength, byte* property, ulong propertyLength, out nint result, out nint error);
    [LibraryImport(Library, EntryPoint = "slopifc_native_edit_visible_property_users")] internal static partial uint VisiblePropertyUsers(EditModelHandle model, ulong set, ulong property, nint cancellation, out nint result, out nint error);
    [LibraryImport(Library, EntryPoint = "slopifc_native_edit_visible_property_user_count")] internal static partial uint VisiblePropertyUserCount(EditModelHandle model, ulong set, ulong property, nint cancellation, out nint result, out nint error);
    [LibraryImport(Library, EntryPoint = "slopifc_native_edit_prepare_reference_index")] internal static partial uint PrepareReferenceIndex(EditModelHandle model, ulong capBytes, nint cancellation, out nint result, out nint error);

    [LibraryImport(Library, EntryPoint = "slopifc_native_edit_freeze_base")] internal static partial uint FreezeBase(nint model, out nint frozen, out nint error);
    [LibraryImport(Library, EntryPoint = "slopifc_native_edit_open_overlay")] internal static partial uint OpenOverlay(EditModelHandle frozen, EditOptions* options, out nint overlay, out nint error);
    [LibraryImport(Library, EntryPoint = "slopifc_native_edit_apply_edit_list")] internal static partial uint ApplyEditList(EditModelHandle model, NativeSpan* layers, ulong count, EditListOptions* options, out nint result, out nint error);
    [LibraryImport(Library, EntryPoint = "slopifc_native_edit_canonical_edit_list")] internal static partial uint CanonicalEditList(byte* data, ulong length, out nint result, out nint error);
}
