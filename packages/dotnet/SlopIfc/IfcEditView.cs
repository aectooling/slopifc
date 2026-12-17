using System.Runtime.InteropServices;
using System.Text;
using System.Text.Json;
using Microsoft.Win32.SafeHandles;

namespace SlopIfc;

/// <summary>The owner, content revision and storage generation of a pinned view.</summary>
[StructLayout(LayoutKind.Sequential)]
public readonly record struct IfcViewStamp(ulong OwnerGeneration, ulong Revision, ulong StorageGeneration);

/// <summary>Selects a revision to pin on an edit model.</summary>
public readonly struct IfcViewSelector
{
    private enum Kind : uint { Current = 0, Original = 2, Saved = 3, Revision = 4, Named = 5 }

    private readonly Kind kind;
    private readonly IfcViewStamp stamp;
    private readonly string? point;

    private IfcViewSelector(Kind kind, IfcViewStamp stamp = default, string? point = null) =>
        (this.kind, this.stamp, this.point) = (kind, stamp, point);

    public static IfcViewSelector Original => new(Kind.Original);
    public static IfcViewSelector Saved => new(Kind.Saved);
    public static IfcViewSelector Current => new(Kind.Current);
    public static IfcViewSelector Revision(IfcViewStamp stamp) => new(Kind.Revision, stamp);
    public static IfcViewSelector Named(string point) => new(Kind.Named, point: point ?? throw new ArgumentNullException(nameof(point)));

    internal string Name => kind == Kind.Named ? point! : kind.ToString().ToLowerInvariant();
    internal byte[]? EncodePoint() => kind == Kind.Named ? IfcEditView.EncodePointName(point!) : null;

    internal unsafe EditViewSelector ToNative(byte* text, int length, IfcViewStamp? expected)
    {
        if (expected.HasValue && kind is Kind.Original or Kind.Revision)
            throw new IfcCompareException(IfcEditErrorCode.InvalidArgument, "The selector already identifies an exact revision.");
        return new()
        {
            AbiVersion = 1, DescriptorSize = (uint)sizeof(EditViewSelector), Kind = (uint)kind,
            Stamp = expected ?? stamp, Flags = expected.HasValue ? 1u : 0u,
            Point = new NativeSpan { Pointer = (nint)text, Length = (ulong)length },
        };
    }
}

internal sealed class EditViewHandle : SafeHandleZeroOrMinusOneIsInvalid
{
    internal EditViewHandle(nint pointer) : base(true) => SetHandle(pointer);
    protected override bool ReleaseHandle() { EditNative.ReleaseView(handle); return true; }
}

/// <summary>A pinned, immutable revision. Each acquired view owns a pin and must be disposed.</summary>
public sealed class IfcEditView : IDisposable
{
    private static readonly UTF8Encoding PointNameEncoding = new(false, true);
    private readonly EditViewHandle handle;
    private int disposed;
    internal EditModelHandle Owner { get; }
    internal Func<bool> OwnerClosed { get; }
    internal nint Pointer => handle.DangerousGetHandle();

    public IfcViewStamp Stamp { get; }
    public string Name { get; }

    private unsafe IfcEditView(EditViewHandle handle, EditModelHandle owner, string name, Func<bool> ownerClosed)
    {
        this.handle = handle;
        Owner = owner;
        OwnerClosed = ownerClosed;
        Name = name;
        EditViewInfo info;
        EditNative.CheckCompare(EditNative.ViewInfo(Pointer, &info, (uint)sizeof(EditViewInfo), out var error), error);
        Stamp = info.Stamp;
    }

    internal static unsafe IfcEditView Acquire(EditModelHandle model, Func<bool> ownerClosed,
        IfcViewSelector selector, IfcViewStamp? expected = null)
    {
        IfcEditModel.Require(EditNative.FeatureCompareV1);
        CheckOwner(ownerClosed);
        using var lease = LeaseModel(model);
        var point = selector.EncodePoint();
        fixed (byte* text = point)
        {
            var request = selector.ToNative(text, point?.Length ?? 0, expected);
            var status = EditNative.AcquireView(model.DangerousGetHandle(), &request, out var pointer, out var error);
            var owned = new EditViewHandle(pointer);
            try
            {
                EditNative.CheckCompare(status, error);
                return new(owned, model, selector.Name, ownerClosed);
            }
            catch { owned.Dispose(); throw; }
        }
    }

    internal static byte[] EncodePointName(string name)
    {
        if (name.Length is > 0 and <= 128)
        {
            try
            {
                var bytes = PointNameEncoding.GetBytes(name);
                if (bytes.Length <= 128) return bytes;
            }
            catch (EncoderFallbackException) { }
        }
        throw new IfcCompareException(IfcEditErrorCode.InvalidArgument, "Point names must contain 1–128 UTF-8 bytes.");
    }

    internal static void CheckOwner(Func<bool> isClosed)
    {
        if (isClosed()) throw new IfcCompareException(IfcEditErrorCode.ClosedModel);
    }

    internal static HandleLease LeaseModel(EditModelHandle model)
    {
        try { return model.Lease(); }
        catch (ObjectDisposedException) { throw new IfcCompareException(IfcEditErrorCode.ClosedModel); }
    }

    internal HandleLease Lease()
    {
        ObjectDisposedException.ThrowIf(Volatile.Read(ref disposed) != 0, this);
        return new(handle);
    }

    public void Dispose()
    {
        if (Interlocked.Exchange(ref disposed, 1) == 0) handle.Dispose();
    }
}

public sealed partial class IfcEditModel
{
    /// <summary>Pins the selected revision. An expected stamp can guard a current, saved or named lookup.</summary>
    public IfcEditView AcquireView(IfcViewSelector selector, IfcViewStamp? expected = null) =>
        IfcEditView.Acquire(handle, () => handle.IsClosing, selector, expected);

    /// <summary>Retains the current revision. Named points survive clearing history.</summary>
    public unsafe IfcViewStamp RetainPoint(string? name = null, ulong? expectedRevision = null)
    {
        Require(EditNative.FeatureCompareV1);
        using var lease = IfcEditView.LeaseModel(handle);
        using var cancellation = new EditCancellation(default);
        var options = Options(cancellation, expectedRevision);
        var encoded = name is null ? null : IfcEditView.EncodePointName(name);
        fixed (byte* text = encoded)
        {
            var status = EditNative.RetainPoint(handle.DangerousGetHandle(), text, (ulong)(encoded?.Length ?? 0),
                &options, out var stamp, out var error);
            EditNative.CheckCompare(status, error);
            return stamp;
        }
    }

    public unsafe void ReleasePoint(IfcViewStamp stamp)
    {
        Require(EditNative.FeatureCompareV1);
        using var lease = IfcEditView.LeaseModel(handle);
        EditNative.CheckCompare(EditNative.ReleasePoint(handle.DangerousGetHandle(), &stamp, null, 0, out var error), error);
    }

    public unsafe void ReleasePoint(string name)
    {
        ArgumentNullException.ThrowIfNull(name);
        Require(EditNative.FeatureCompareV1);
        using var lease = IfcEditView.LeaseModel(handle);
        var encoded = IfcEditView.EncodePointName(name);
        fixed (byte* text = encoded)
            EditNative.CheckCompare(EditNative.ReleasePoint(handle.DangerousGetHandle(), null, text,
                (ulong)encoded.Length, out var error), error);
    }

    /// <summary>Returns the aliases, retained points, save generation and capacity as owned JSON.</summary>
    public JsonElement GetPoints()
    {
        Require(EditNative.FeatureCompareV1);
        using var lease = IfcEditView.LeaseModel(handle);
        var status = EditNative.ListPoints(handle.DangerousGetHandle(), out var result, out var error);
        using var owned = new EditResult(result);
        EditNative.CheckCompare(status, error);
        using var document = EditReads.Json(owned);
        return document.RootElement.Clone();
    }
}
