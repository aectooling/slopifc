using System.Security.Cryptography;

namespace SlopIfc.Grasshopper.Services;

/// <summary>Write IFC's view of a model (section 4): its content key, its source's destination key
/// and a write lease that keeps the model's native state alive until the write job reports.</summary>
public sealed partial class ModelSession
{
    private readonly object writeGate = new();
    private readonly ManualResetEventSlim writesIdle = new(initialState: true);
    private int writers;
    private string? contentKey;

    /// <summary>The destination key of the file Open IFC read, captured at open with #379's
    /// <c>path_identity</c> from the final path of the very handle the parser read, and kept only
    /// if a strong key's entry has the handle's file ID. A weak key (an SMB share) is kept with
    /// weak semantics. Shared by Apply results. Null when the file could not be identified that
    /// way; Write IFC then treats the model as a potential source of every destination. There is
    /// no path-string fallback.</summary>
    internal IfcDestinationKey? SourceKey => source.DestinationKey;

    /// <summary>The volume serial number and file ID of the handle Open IFC read (Windows), or null.</summary>
    internal byte[]? SourceFileIdentity => source.FileIdentity;

    /// <summary>The lexical spellings that named the opened file (see <see cref="SourceSpellings"/>),
    /// for the guard's check of a deleted source (it only adds refusals).</summary>
    internal IReadOnlyList<string> SourcePaths => source.OpenPaths;

    /// <summary>How Open IFC read the file: mapped on a local fixed disk, else buffered.</summary>
    internal HeldRead SourceRead => source.Read;
    internal bool SourceMapped => source.Read == HeldRead.Mapped;

    /// <summary>Completes once this file's opened model, its edit base and every Apply result over
    /// it are released, so a reload can open the new file without two models coexisting.</summary>
    internal Task SourceReleased => source.Released.Task;

    /// <summary>`digest:&lt;d&gt;` when this model's content equals a file with SHA-256 d: an opened
    /// model, or an Apply result whose edits lowered nothing. Otherwise a key over the base
    /// source digest, the canonical layers and the seed (section 4, Stale).</summary>
    internal string ContentKey => contentKey ??= ContentKeyFor(sourceDigest);
    internal string? ContentKeyIfReady => Volatile.Read(ref contentKey);
    private Task<string>? contentKeyTask;

    /// <summary>Computes the content key on a worker once; Write IFC's Stale check waits for it.</summary>
    internal Task<string> ContentKeyAsync()
    {
        lock (writeGate) return contentKeyTask ??= Task.Run(() => ContentKey);
    }

    /// <summary>The content key over a source digest already read at the press; it needs neither
    /// the file nor a live session (the caller holds a write lease).</summary>
    internal string ContentKeyFor(string? digest)
    {
        if (contentKey is not null) return contentKey;
        if (digest is null) return "unknown";
        if (Chain is null || edited is null || edited.Report.Revision == 0) return contentKey = "digest:" + digest;
        using var hash = IncrementalHash.CreateHash(HashAlgorithmName.SHA256);
        hash.AppendData(Convert.FromHexString(digest));
        foreach (var layer in Chain.Layers)
        {
            var bytes = layer.ToCanonicalBytes();
            hash.AppendData(BitConverter.GetBytes((long)bytes.Length));
            hash.AppendData(bytes);
        }
        hash.AppendData(Chain.Seed.AsSpan());
        return contentKey = "edits:" + Convert.ToHexString(hash.GetHashAndReset()).ToLowerInvariant();
    }

    /// <summary>The SHA-256 of the bytes Open IFC holds (computed from them at open, never reread).</summary>
    internal string? HeldSourceDigest => sourceDigest;

    /// <summary>Whether the source file on disk differs from the bytes Open IFC holds: gone,
    /// unreadable, or a different SHA-256. Exact whatever the file's size and times say, so it is
    /// decided the same way every time. Hashes the file: call it off the UI thread.</summary>
    internal bool SourceDiffersOnDisk(CancellationToken token)
    {
        if (IsVirtual) return false; // Created in memory: there is no file to differ from.
        try
        {
            using var stream = new FileStream(Path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete);
            var hash = SHA256.HashDataAsync(stream, token).AsTask().GetAwaiter().GetResult();
            return !Convert.ToHexString(hash).Equals(sourceDigest, StringComparison.OrdinalIgnoreCase);
        }
        catch (IOException) { return true; }
        catch (UnauthorizedAccessException) { return true; }
    }

    /// <summary>Takes a write lease: until it is disposed, disposing this model waits before it
    /// releases native state. Throws <see cref="ObjectDisposedException"/> for a disposed model.</summary>
    internal IDisposable AcquireWriteLease()
    {
        lock (writeGate)
        {
            ObjectDisposedException.ThrowIf(!IsAlive, this);
            if (writers++ == 0) writesIdle.Reset();
        }
        return new WriteLease(this);
    }

    private sealed class WriteLease(ModelSession session) : IDisposable
    {
        private int done;
        public void Dispose()
        {
            if (Interlocked.Exchange(ref done, 1) != 0) return;
            lock (session.writeGate)
                if (--session.writers == 0) session.writesIdle.Set();
        }
    }

    /// <summary>Writes this model with M5's temporary, slot and atomic install, delivery only. The
    /// caller holds a write lease, so this runs even after the producing component replaced the
    /// model. Nothing is read from disk: an Apply result writes its overlay, and an opened model
    /// writes a session attached to the eager reader's own opening bytes, byte-identical to what
    /// Open IFC read, whatever happened to the source file since (E5 review round 2). A Data only
    /// model writes its base's unedited overlay, the same bytes.</summary>
    internal IfcExportOutcome Export(string path, IfcExportOptions options, CancellationToken token)
    {
        if (live is not null) throw new NotSupportedException("Write IFC writes opened files and Apply results, not live edit sessions.");
        if (edited is not null) return edited.Export(path, options, token);
        if (source.DataReader is { } data) return data.Export(path, options, token);
        using var attached = source.Geometry.BeginEditing(cancellationToken: token);
        return attached.ExportDelivery(path, options, token);
    }
}
