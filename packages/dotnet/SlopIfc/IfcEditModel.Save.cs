using System.Buffers;
using System.Text;
using Microsoft.Win32.SafeHandles;

namespace SlopIfc;

internal sealed class EditSaveHandle : SafeHandleZeroOrMinusOneIsInvalid
{
    internal EditSaveHandle(nint pointer) : base(true) => SetHandle(pointer);
    protected override bool ReleaseHandle() { EditNative.ReleaseSave(handle); return true; }
}

public sealed class IfcSaveReceipt : IDisposable
{
    internal EditSaveHandle Handle { get; }
    public ulong Revision { get; }
    internal IfcSaveReceipt(EditSaveHandle handle, ulong revision) { Handle = handle; Revision = revision; }
    public void Dispose() => Handle.Dispose();
}

public sealed record IfcBufferedSave(byte[] Bytes, IfcSaveReceipt Receipt) : IDisposable
{
    public void Dispose() => Receipt.Dispose();
}

/// <summary>The delivered byte count and, for deferred acknowledgement, the owned save receipt.</summary>
public sealed record IfcStreamSave(ulong ByteCount, IfcSaveReceipt? Receipt) : IDisposable
{
    public void Dispose() => Receipt?.Dispose();
}

/// <summary>The sink failed and may have persisted some or all of the offered bytes.</summary>
public sealed class IfcStreamSaveException : IfcEditException
{
    public bool AllChunksAccepted { get; }
    internal IfcStreamSaveException(Exception failure, bool allChunksAccepted)
        : base(IfcEditErrorCode.ExternalOutcomeUnknown, failure.Message, null, failure) =>
        AllChunksAccepted = allChunksAccepted;
}

public sealed partial class IfcEditModel
{
    /// <summary>Installs the current revision at a destination atomically and marks it saved. After any
    /// failure the old file is in place and the model stays unsaved.</summary>
    /// <remarks>Saves of one process take turns for the destination check and the swap, whatever their
    /// paths. A waiting save sees a cancellation when its turn comes.</remarks>
    public IfcExportOutcome Save(string path, IfcExportOptions? options = null, ulong? expectedRevision = null,
        CancellationToken cancellationToken = default)
    {
        Require(1UL << 6);
        return IfcEditedModel.Publish(handle, path, options, expectedRevision, 0, cancellationToken);
    }

    public unsafe IfcBufferedSave SaveBuffered(ulong? expectedRevision = null, CancellationToken cancellationToken = default)
    {
        using var lease = Lease();
        using var cancellation = new EditCancellation(cancellationToken);
        var revision = expectedRevision ?? GetRevision();
        var options = Options(cancellation, revision);
        var status = EditNative.SaveBuffered(handle, &options, out var result, out var save, out var error);
        using var owned = new EditResult(result);
        var receipt = new EditSaveHandle(save);
        try
        {
            EditNative.Check(status, error, cancellationToken);
            var bytes = Native.Copy<byte>(owned.View().Bytes);
            return new(bytes, new(receipt, revision));
        }
        catch { receipt.Dispose(); throw; }
    }

    public unsafe void MarkSaved(IfcSaveReceipt receipt, ulong? expectedRevision = null, CancellationToken cancellationToken = default)
    {
        ArgumentNullException.ThrowIfNull(receipt);
        using var lease = Lease();
        using var cancellation = new EditCancellation(cancellationToken);
        var options = Options(cancellation, expectedRevision ?? receipt.Revision);
        EditNative.Check(EditNative.MarkSaved(handle, receipt.Handle, &options, out var error), error, cancellationToken);
    }

    public void ReleaseSave(IfcSaveReceipt receipt)
    {
        ArgumentNullException.ThrowIfNull(receipt);
        receipt.Dispose();
    }

    /// <summary>Copies one chunk at a time before calling the sink. With deferred acknowledgement,
    /// the caller owns the returned receipt and controls when the sink is flushed.</summary>
    public IfcStreamSave WriteTo(Stream destination, uint chunkSize = 0, ulong? expectedRevision = null, bool markSaved = true,
        CancellationToken cancellationToken = default)
    {
        ArgumentNullException.ThrowIfNull(destination);
        using var cancellation = new EditCancellation(cancellationToken);
        var receipt = BeginSave(chunkSize, expectedRevision, cancellation, cancellationToken);
        byte[]? buffer = null;
        var transferred = false;
        try
        {
            ulong written = 0;
            while (true)
            {
                cancellationToken.ThrowIfCancellationRequested();
                var chunk = CopyChunk(receipt, ref buffer, cancellationToken);
                if (chunk is null) break;
                var (count, ordinal, final) = chunk.Value;
                try { destination.Write(buffer.AsSpan(0, count)); }
                catch (Exception failure) { throw new IfcStreamSaveException(failure, allChunksAccepted: false); }
                AcceptChunk(receipt, ordinal, cancellationToken);
                written += (ulong)count;
                if (final) break;
            }

            if (markSaved)
            {
                try { destination.Flush(); }
                catch (Exception failure) { throw new IfcStreamSaveException(failure, allChunksAccepted: true); }
                cancellationToken.ThrowIfCancellationRequested();
                MarkSaved(receipt, cancellationToken: cancellationToken);
            }
            var result = new IfcStreamSave(written, markSaved ? null : receipt);
            transferred = !markSaved;
            return result;
        }
        finally
        {
            if (buffer is not null) ArrayPool<byte>.Shared.Return(buffer);
            if (!transferred) receipt.Dispose();
        }
    }

    /// <summary>Copies one chunk before each asynchronous write. Deferred acknowledgement
    /// leaves the receipt and sink flushing to the caller. Cancellation thrown by the sink is
    /// reported as <see cref="IfcEditErrorCode.ExternalOutcomeUnknown"/> because it may have written bytes.</summary>
    public async Task<IfcStreamSave> WriteToAsync(Stream destination, uint chunkSize = 0, ulong? expectedRevision = null, bool markSaved = true,
        CancellationToken cancellationToken = default)
    {
        ArgumentNullException.ThrowIfNull(destination);
        using var cancellation = new EditCancellation(cancellationToken);
        var receipt = BeginSave(chunkSize, expectedRevision, cancellation, cancellationToken);
        byte[]? buffer = null;
        var transferred = false;
        try
        {
            ulong written = 0;
            while (true)
            {
                cancellationToken.ThrowIfCancellationRequested();
                var chunk = CopyChunk(receipt, ref buffer, cancellationToken);
                if (chunk is null) break;
                var (count, ordinal, final) = chunk.Value;
                try { await destination.WriteAsync(buffer.AsMemory(0, count), cancellationToken).ConfigureAwait(false); }
                catch (Exception failure) { throw new IfcStreamSaveException(failure, allChunksAccepted: false); }
                AcceptChunk(receipt, ordinal, cancellationToken);
                written += (ulong)count;
                if (final) break;
            }

            if (markSaved)
            {
                try { await destination.FlushAsync(cancellationToken).ConfigureAwait(false); }
                catch (Exception failure) { throw new IfcStreamSaveException(failure, allChunksAccepted: true); }
                cancellationToken.ThrowIfCancellationRequested();
                MarkSaved(receipt, cancellationToken: cancellationToken);
            }
            var result = new IfcStreamSave(written, markSaved ? null : receipt);
            transferred = !markSaved;
            return result;
        }
        finally
        {
            if (buffer is not null) ArrayPool<byte>.Shared.Return(buffer);
            if (!transferred) receipt.Dispose();
        }
    }

    private unsafe IfcSaveReceipt BeginSave(uint chunkSize, ulong? expectedRevision, EditCancellation cancellation, CancellationToken token)
    {
        using var lease = Lease();
        var revision = expectedRevision ?? GetRevision();
        var options = Options(cancellation, revision);
        var status = EditNative.SaveBegin(handle, chunkSize, &options, out var save, out var error);
        EditNative.Check(status, error, token);
        return new(new EditSaveHandle(save), revision);
    }

    private static EditResult NextChunk(IfcSaveReceipt receipt, CancellationToken token)
    {
        var status = EditNative.SaveNext(receipt.Handle.DangerousGetHandle(), out var result, out var error);
        var owned = new EditResult(result);
        try { EditNative.Check(status, error, token); return owned; }
        catch { owned.Dispose(); throw; }
    }

    private static (int Count, ulong Ordinal, bool Final)? CopyChunk(IfcSaveReceipt receipt, ref byte[]? buffer, CancellationToken token)
    {
        using var chunk = NextChunk(receipt, token);
        if (chunk.Pointer == 0) return null;
        var view = chunk.View();
        var bytes = Native.ReadSpan<byte>(view.Bytes);
        // The requested chunk size is a ceiling. Small files need only
        // their actual payload. Never keep the native span across sink I/O.
        if (buffer is null || bytes.Length > buffer.Length)
        {
            var next = ArrayPool<byte>.Shared.Rent(bytes.Length);
            if (buffer is not null) ArrayPool<byte>.Shared.Return(buffer);
            buffer = next;
        }
        bytes.CopyTo(buffer);
        return (bytes.Length, view.Ordinal, view.Final != 0);
    }

    private static void AcceptChunk(IfcSaveReceipt receipt, ulong ordinal, CancellationToken token) =>
        EditNative.Check(EditNative.SaveAccept(receipt.Handle.DangerousGetHandle(), ordinal, out var error), error, token);
}
