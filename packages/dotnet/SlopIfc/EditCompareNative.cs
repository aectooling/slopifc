using System.Runtime.InteropServices;

namespace SlopIfc;

[StructLayout(LayoutKind.Sequential)]
internal struct EditViewSelector
{
    public uint AbiVersion, DescriptorSize;
    public ulong Reserved;
    public uint Kind, Flags;
    public IfcViewStamp Stamp;
    public nint View;
    public NativeSpan Point;
}

[StructLayout(LayoutKind.Sequential)]
internal unsafe struct EditViewInfo
{
    public uint AbiVersion, DescriptorSize;
    public IfcViewStamp Stamp;
    public ulong LiveCount, SlotBound, BaseRows, HeaderBytes;
    public uint Utf8Bom, SchemaLength;
    public fixed byte Schema[32];
}

[StructLayout(LayoutKind.Sequential)]
internal struct EditCompareRequest
{
    public uint Version, DescriptorSize, Mode, Categories, Flags, Reserved;
    public double ToleranceMetres;
    public ulong Work, ToleranceVisits, TolerancePayloadBytes, Roots, WalkRows, CancelAtWork, ScratchLimitBytes;
    public uint MemoEntries, Issues, Depth, PageRows, PreviewBytes, WalkPasses;
    public NativeSpan FromName, ToName;
}

[StructLayout(LayoutKind.Sequential)]
internal struct EditCompareRequestV2
{
    public EditCompareRequest Base;
    public nint Admitted, Context;
}

[StructLayout(LayoutKind.Sequential)]
internal struct EditCompareResultView
{
    public uint AbiVersion, DescriptorSize, ContractVersion, EvidenceVersion;
    public uint Status, Flags, FastPathFallback, PageRows;
    public ulong HashedBaseRows, HashedEditedRows, Entries, Products, ScratchPeakBytes, ResultBytes;
    public IfcViewStamp From, To;
    public NativeSpan Summary, ContentSummary;
}

[StructLayout(LayoutKind.Sequential)]
internal struct EditComparePageRequest
{
    public uint Version, DescriptorSize, Kind, Rows;
    public int Section, EntryKind;
    public long Product;
    public int Side, Status, Category;
    public uint Reserved;
    public ulong Id;
}

internal static unsafe partial class EditNative
{
    internal const ulong FeatureCompareV1 = 1UL << 26;
    internal const ulong FeatureCompareHeadV1 = 1UL << 32;

    internal static void CheckCompare(uint status, nint error)
    {
        if (status != 0) throw Exception(status, error, compare: true);
        if (error != 0) ErrorRelease(error);
    }

    [LibraryImport(Library, EntryPoint = "slopifc_native_edit_view_acquire")]
    internal static partial uint AcquireView(nint model, EditViewSelector* selector, out nint view, out nint error);

    [LibraryImport(Library, EntryPoint = "slopifc_native_edit_view_info")]
    internal static partial uint ViewInfo(nint view, EditViewInfo* info, uint capacity, out nint error);

    [LibraryImport(Library, EntryPoint = "slopifc_native_edit_view_release")]
    internal static partial void ReleaseView(nint view);

    [LibraryImport(Library, EntryPoint = "slopifc_native_edit_point_retain")]
    internal static partial uint RetainPoint(nint model, byte* name, ulong length, EditOptions* options,
        out IfcViewStamp stamp, out nint error);

    [LibraryImport(Library, EntryPoint = "slopifc_native_edit_point_release")]
    internal static partial uint ReleasePoint(nint model, IfcViewStamp* stamp, byte* name, ulong length, out nint error);

    [LibraryImport(Library, EntryPoint = "slopifc_native_edit_point_list")]
    internal static partial uint ListPoints(nint model, out nint result, out nint error);

    [LibraryImport(Library, EntryPoint = "slopifc_native_edit_compare_views")]
    internal static partial uint CompareViews(nint from, nint to, EditCompareRequest* request, nint cancellation,
        out nint result, out nint error);

    [LibraryImport(Library, EntryPoint = "slopifc_native_edit_result_compare_view")]
    internal static partial uint ResultCompareView(nint result, EditCompareResultView* view, uint capacity);

    [LibraryImport(Library, EntryPoint = "slopifc_native_edit_compare_page")]
    internal static partial uint ComparePage(nint result, EditComparePageRequest* request, byte* cursor, byte* next,
        out nint page, out nint error);

    [LibraryImport(Library, EntryPoint = "slopifc_native_edit_compare_value")]
    internal static partial uint CompareValue(nint result, uint side, ulong id, uint attribute, ulong offset, uint length,
        out nint value, out nint error);
}
