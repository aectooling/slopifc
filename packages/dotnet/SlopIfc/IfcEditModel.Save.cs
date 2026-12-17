using System.Buffers;
using System.Text;
using Microsoft.Win32.SafeHandles;

namespace SlopIfc;

internal sealed class EditSaveHandle : SafeHandleZeroOrMinusOneIsInvalid
{
    internal EditSaveHandle(nint pointer) : base(true) => SetHandle(pointer);
    protected override bool ReleaseHandle() { EditNative.ReleaseSave(handle); return true; }
}

internal sealed class EditPathReceiptHandle : SafeHandleZeroOrMinusOneIsInvalid
{
    internal EditPathReceiptHandle(nint pointer) : base(true) => SetHandle(pointer);
    protected override bool ReleaseHandle() { EditNative.ReleasePathReceipt(handle); return true; }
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

public sealed record IfcPathSave(IfcExportOutcome Outcome, IfcPathSaveReceipt? Receipt) : IDisposable
{
    public void Dispose() => Receipt?.Dispose();
}

/// <summary>A publication installed bytes but could not acknowledge them, or observed a newer install.</summary>
public sealed class IfcPathSaveException : IfcEditException
{
    public IfcPathSave Publication { get; }
    internal IfcPathSaveException(IfcEditException cause, IfcPathSave publication)
        : base(cause.Code, cause.Reason, cause.Details) => Publication = publication;
}

public sealed class IfcPathSaveReceipt : IDisposable
{
    private readonly EditPathReceiptHandle handle;
    internal IfcPathSaveReceipt(nint pointer) => handle = new(pointer);
    public void Dispose() => handle.Dispose();

    public IfcExportOutcome MarkSaved(TimeSpan? verificationTimeout = null, CancellationToken cancellationToken = default) =>
        Observe(true, verificationTimeout, cancellationToken);

    public IfcExportOutcome GetStatus(TimeSpan? verificationTimeout = null, CancellationToken cancellationToken = default) =>
        Observe(false, verificationTimeout, cancellationToken);

    private unsafe IfcExportOutcome Observe(bool mark, TimeSpan? timeout, CancellationToken token)
    {
        using var lease = new HandleLease(handle);
        using var cancellation = new EditCancellation(token);
        var options = IfcEditModel.Options(cancellation);
        options.VerificationTimeoutMs = IfcEditModel.VerificationTimeout(timeout);
        var status = mark
            ? EditNative.MarkPathSaved(handle, &options, out var outcome, out var error)
            : EditNative.PathPublicationStatus(handle, &options, out outcome, out error);
        try
        {
            if (status != 0)
            {
                var failure = EditNative.Exception(status, error, token);
                if (outcome != 0 && failure is IfcEditException editFailure)
                    throw new IfcPathSaveException(editFailure, new(IfcEditedModel.Outcome(outcome), this));
                throw failure;
            }
            EditNative.Check(status, error, token);
            return IfcEditedModel.Outcome(outcome);
        }
        finally { if (outcome != 0) EditNative.PathOutcomeRelease(outcome); }
    }
}

public sealed partial class IfcEditModel
{
    internal static uint VerificationTimeout(TimeSpan? timeout)
    {
        if (timeout is null) return 0;
        var milliseconds = Math.Ceiling(timeout.Value.TotalMilliseconds);
        if (milliseconds <= 0 || milliseconds > uint.MaxValue) throw new ArgumentOutOfRangeException(nameof(timeout));
        return (uint)milliseconds;
    }

    /// <summary>Atomically delivers and acknowledges a revision at a destination.</summary>
    public unsafe IfcPathSave Save(string path, IfcExportOptions? options = null, ulong? expectedRevision = null,
        CancellationToken cancellationToken = default)
    {
        ArgumentException.ThrowIfNullOrEmpty(path);
        Require(1UL << 6);
        options ??= new();
        var digest = options.ExpectedDestinationDigest;
        if (digest is not null && (digest.Length != 32 || options.NoReplace))
            throw new ArgumentException("ExpectedDestinationDigest requires 32 bytes and is exclusive with NoReplace.", nameof(options));
        var name = Encoding.UTF8.GetBytes(path);
        using var lease = Lease();
        using var cancellation = new EditCancellation(cancellationToken);
        var native = Options(cancellation, expectedRevision);
        if (options.NoReplace) native.Flags |= EditNative.NoReplace;
        native.VerificationTimeoutMs = VerificationTimeout(options.VerificationTimeout);
        var key = options.ExpectedKey?.Handle;
        var added = false;
        nint receipt = 0;
        try
        {
            key?.DangerousAddRef(ref added);
            nint outcome, error;
            uint status;
            fixed (byte* p = name)
            fixed (byte* expected = digest)
                status = EditNative.SavePublishPathEx(handle, p, (ulong)name.Length, &native,
                    key?.DangerousGetHandle() ?? 0, expected, 0, out outcome, &receipt, out error);
            try
            {
                var failure = status == 0 ? null : EditNative.Exception(status, error, cancellationToken);
                if (status == 0) EditNative.Check(status, error, cancellationToken);
                if (outcome == 0) throw failure ?? new IfcException("Path publication returned no outcome.");
                if (failure is not null and not IfcEditException) throw failure;
                var copied = IfcEditedModel.Outcome(outcome);
                var ownedReceipt = receipt == 0 ? null : new IfcPathSaveReceipt(receipt);
                receipt = 0;
                var publication = new IfcPathSave(copied, ownedReceipt);
                if (failure is IfcEditException editFailure) throw new IfcPathSaveException(editFailure, publication);
                return publication;
            }
            finally { if (outcome != 0) EditNative.PathOutcomeRelease(outcome); }
        }
        finally
        {
            if (receipt != 0) EditNative.ReleasePathReceipt(receipt);
            if (added) key!.DangerousRelease();
        }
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
            buffer = RentChunkBuffer(chunkSize);
            ulong written = 0;
            while (true)
            {
                cancellationToken.ThrowIfCancellationRequested();
                var chunk = CopyChunk(receipt, buffer, cancellationToken);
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
            buffer = RentChunkBuffer(chunkSize);
            ulong written = 0;
            while (true)
            {
                cancellationToken.ThrowIfCancellationRequested();
                var chunk = CopyChunk(receipt, buffer, cancellationToken);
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

    private static byte[] RentChunkBuffer(uint chunkSize) =>
        ArrayPool<byte>.Shared.Rent(chunkSize == 0 ? 65536 : checked((int)chunkSize));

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

    private static (int Count, ulong Ordinal, bool Final)? CopyChunk(IfcSaveReceipt receipt, byte[] buffer, CancellationToken token)
    {
        using var chunk = NextChunk(receipt, token);
        if (chunk.Pointer == 0) return null;
        var view = chunk.View();
        var bytes = Native.ReadSpan<byte>(view.Bytes);
        bytes.CopyTo(buffer);
        return (bytes.Length, view.Ordinal, view.Final != 0);
    }

    private static void AcceptChunk(IfcSaveReceipt receipt, ulong ordinal, CancellationToken token) =>
        EditNative.Check(EditNative.SaveAccept(receipt.Handle.DangerousGetHandle(), ordinal, out var error), error, token);
}
