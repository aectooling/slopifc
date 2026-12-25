using System.Runtime.InteropServices;

namespace SlopIfc;

[StructLayout(LayoutKind.Sequential)]
internal struct NativeText
{
    public uint AbiVersion, DescriptorSize;
    public ulong Reserved;
    public NativeSpan Text;
    public string Decode()
    {
        Native.ValidateDescriptor(AbiVersion, DescriptorSize, Reserved, 32);
        return Native.Decode(Text);
    }
}
[StructLayout(LayoutKind.Sequential)]
internal struct NativeEntity
{
    public uint AbiVersion, DescriptorSize;
    public ulong Reserved, Id;
    public uint TypeId, AttributeCount;
    public NativeSpan TypeName, Guid;
    public void Validate() => Native.ValidateDescriptor(AbiVersion, DescriptorSize, Reserved, 64);
}
[StructLayout(LayoutKind.Sequential)]
internal struct NativeTypeCount
{
    public uint AbiVersion, DescriptorSize;
    public ulong Reserved, Count;
    public uint TypeId, ReservedType;
    public NativeSpan Name;
    public IfcTypeSummary Copy()
    {
        Native.ValidateDescriptor(AbiVersion, DescriptorSize, Reserved, 48);
        if (ReservedType != 0) throw new IfcException("Invalid type count reserved bytes.");
        return new(Native.Decode(Name), Count, TypeId);
    }
}
[StructLayout(LayoutKind.Sequential)]
internal struct NativeValue
{
    public uint AbiVersion, DescriptorSize;
    public ulong Reserved, KindAndReserved, ChildCount;
    public long Integer;
    public double Real;
    public NativeSpan Text;
    public ulong ReferenceId;
    public NativeSpan Binary;
    public ulong BitLength;
    public IfcValue Copy()
    {
        Native.ValidateDescriptor(AbiVersion, DescriptorSize, Reserved, 96);
        if (KindAndReserved > 9) throw new IfcException("Invalid value kind or reserved bytes.");
        return IfcValue.FromNative((IfcValueKind)KindAndReserved, ChildCount, Integer, Real,
            Native.ReadSpan<byte>(Text), ReferenceId, Native.Copy<byte>(Binary), BitLength);
    }
}
internal sealed class CancellationHandle : Microsoft.Win32.SafeHandles.SafeHandleZeroOrMinusOneIsInvalid
{
    internal CancellationHandle(nint value) : base(true) => SetHandle(value);
    protected override bool ReleaseHandle() { Native.CancellationClose(handle); return true; }
}
/// <summary>A native cancellation token that a managed token requests, for the scope of one call.
/// <see cref="Pointer"/> is null when the managed token cannot be cancelled.</summary>
internal readonly struct NativeCancellationScope : IDisposable
{
    private readonly CancellationTokenRegistration registration;
    private readonly CancellationHandle? handle;
    internal nint Pointer => handle?.DangerousGetHandle() ?? 0;
    internal NativeCancellationScope(CancellationToken token)
    {
        if (!token.CanBeCanceled) return;
        Native.Check(Native.CancellationCreate(out var pointer));
        handle = new CancellationHandle(pointer);
        registration = token.Register(static state => Native.CancellationRequest((CancellationHandle)state!), handle);
    }
    public void Dispose() { registration.Dispose(); handle?.Dispose(); }
}
/// <summary>A native semantic or analytic context. It keeps the parser open, whatever the order of finalizers.</summary>
internal sealed class ContextHandle : Microsoft.Win32.SafeHandles.SafeHandleZeroOrMinusOneIsInvalid
{
    private readonly HandleLease fileLease;
    private readonly Action<nint> close;
    internal ContextHandle(nint value, ModelHandle file, Action<nint> close) : base(true)
    {
        this.close = close;
        fileLease = new(file);
        SetHandle(value);
    }
    protected override bool ReleaseHandle()
    {
        close(handle);
        fileLease.Dispose();
        return true;
    }
}
internal static partial class Native
{
    [LibraryImport(Library, EntryPoint = "slopifc_native_open_path")]
    internal static unsafe partial uint OpenPath(byte* path, ulong length, out nint model);
    [LibraryImport(Library, EntryPoint = "slopifc_native_open_bytes")]
    internal static unsafe partial uint OpenBytes(byte* bytes, ulong length, out nint model);
    [LibraryImport(Library, EntryPoint = "slopifc_native_count")]
    internal static partial uint Count(nint model, out ulong count);
    [LibraryImport(Library, EntryPoint = "slopifc_native_type_counts")]
    internal static unsafe partial uint TypeCounts(nint model, NativeTypeCount* output, ulong capacity, out ulong required);
    [LibraryImport(Library, EntryPoint = "slopifc_native_schema")]
    internal static partial uint Schema(nint model, out NativeText text);
    [LibraryImport(Library, EntryPoint = "slopifc_native_entity_at")]
    internal static partial uint EntityAt(nint model, ulong index, out NativeEntity entity);
    [LibraryImport(Library, EntryPoint = "slopifc_native_entity")]
    internal static partial uint Entity(nint model, ulong id, out NativeEntity entity);
    [LibraryImport(Library, EntryPoint = "slopifc_native_by_guid")]
    internal static unsafe partial uint ByGuid(nint model, byte* guid, ulong length, out ulong id);
    [LibraryImport(Library, EntryPoint = "slopifc_native_is_a")]
    internal static unsafe partial uint IsA(nint model, ulong id, byte* name, ulong length, out uint result);
    [LibraryImport(Library, EntryPoint = "slopifc_native_attribute_name")]
    internal static partial uint AttributeName(nint model, ulong id, ulong index, out NativeText text);
    [LibraryImport(Library, EntryPoint = "slopifc_native_value")]
    internal static unsafe partial uint Value(nint model, ulong id, ulong* path, ulong length, out NativeValue value);
    [LibraryImport(Library, EntryPoint = "slopifc_native_query_type")]
    internal static unsafe partial uint QueryType(nint model, byte* name, ulong length, uint subtypes, ulong* ids, ulong capacity, out ulong required);
    [LibraryImport(Library, EntryPoint = "slopifc_native_metadata")]
    internal static unsafe partial uint Metadata(nint model, ulong* ids, ulong count, NativeEntity* output, ulong capacity);
    [LibraryImport(Library, EntryPoint = "slopifc_native_geometry_memory")]
    internal static partial uint GeometryMemory(GeometryHandle geometry, out ulong dataBytes, out ulong allocatedBytes);
    [LibraryImport(Library, EntryPoint = "slopifc_native_cancellation_create")]
    internal static partial uint CancellationCreate(out nint token);
    [LibraryImport(Library, EntryPoint = "slopifc_native_cancellation_request")]
    internal static partial void CancellationRequest(CancellationHandle token);
    [LibraryImport(Library, EntryPoint = "slopifc_native_cancellation_close")]
    internal static partial void CancellationClose(nint token);
    [LibraryImport(Library, EntryPoint = "slopifc_native_validate")]
    internal static partial uint Validate(nint model, uint maxDiagnostics, ulong workBudget, uint hasWorkBudget, nint token, out nint report);
    [LibraryImport(Library, EntryPoint = "slopifc_native_validation_json")]
    internal static partial uint ValidationJson(nint report, out NativeText text);
    [LibraryImport(Library, EntryPoint = "slopifc_native_validation_close")]
    internal static partial void ValidationClose(nint report);
    [LibraryImport(Library, EntryPoint = "slopifc_native_georeferencing")]
    internal static partial uint Georeferencing(nint model, out nint report);
    [LibraryImport(Library, EntryPoint = "slopifc_native_georeferencing_json")]
    internal static partial uint GeoreferencingJson(nint report, out NativeText text);
    [LibraryImport(Library, EntryPoint = "slopifc_native_georeferencing_close")]
    internal static partial void GeoreferencingClose(nint report);
    [LibraryImport(Library, EntryPoint = "slopifc_semantic_context_create")]
    internal static partial uint SemanticContextCreate(nint model, nint token, out nint context);
    [LibraryImport(Library, EntryPoint = "slopifc_semantic_context_close")]
    internal static partial void SemanticContextClose(nint context);
    [LibraryImport(Library, EntryPoint = "slopifc_semantic_query_binary")]
    internal static unsafe partial uint SemanticQueryBinary(nint context, ulong* ids, ulong count, uint includeType, nint token, out nint result);
    [LibraryImport(Library, EntryPoint = "slopifc_semantic_binary")]
    internal static partial uint SemanticBinary(nint result, out nint pointer, out ulong length);
    [LibraryImport(Library, EntryPoint = "slopifc_semantic_result_close")]
    internal static partial void SemanticResultClose(nint result);
    [LibraryImport(Library, EntryPoint = "slopifc_analytic_context_create")]
    internal static partial uint AnalyticContextCreate(nint model, out nint context);
    [LibraryImport(Library, EntryPoint = "slopifc_analytic_context_close")]
    internal static partial void AnalyticContextClose(nint context);
    [LibraryImport(Library, EntryPoint = "slopifc_analytic_query")]
    internal static unsafe partial uint AnalyticQuery(nint context, ulong* ids, ulong count, uint kinds, nint token, out nint result);
    [LibraryImport(Library, EntryPoint = "slopifc_analytic_json")]
    internal static partial uint AnalyticJson(nint result, out nint pointer, out ulong length);
    [LibraryImport(Library, EntryPoint = "slopifc_analytic_result_close")]
    internal static partial void AnalyticResultClose(nint result);
}
