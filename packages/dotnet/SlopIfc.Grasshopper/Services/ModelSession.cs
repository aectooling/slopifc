using System.Collections.Concurrent;
using System.Security.Cryptography;

namespace SlopIfc.Grasshopper.Services;

public sealed record IfcTypeCount(string Type, ulong Count);

/// <summary>The producing component owns a session; Open IFC components on one file share it, and the
/// last one to dispose it closes it. Goo duplicates share its identity.
/// Invalidation is immediate; disposal waits off the UI thread for active native work.</summary>
/// <remarks>Locking: every read holds a lease (<see cref="EnterLease"/>) that disposal drains before
/// it releases native state. A session never changes, so reads that touch only self-synchronized state
/// (the snapshot cache and the native readers, which any number of threads may use)
/// take only the lease. <c>gate</c> serializes the session's managed caches (spatial index, captured
/// elements, selections).</remarks>
public sealed partial class ModelSession : IDisposable
{
    private readonly object gate = new();
    private readonly object leaseGate = new();
    private int leases, users = 1;
    private readonly ModelSource source;
    private readonly ModelReader reader;
    private readonly IfcEditedModel? edited;
    private readonly GeometrySnapshotCache? editedSnapshots;
    private readonly SlopIfc.Rhino.BrepConversionCache? editedBreps;
    private readonly CancellationTokenSource lifetime = new();
    private int closed;
    internal SlopIfc.Rhino.BrepConversionCache BrepCache => editedBreps ?? source.Breps;
    private GeometrySnapshotCache Snapshots => editedSnapshots ?? source.Snapshots;
    /// <summary>An applied model whose publication changed geometry: it renders its own projection,
    /// with its own snapshot and Brep caches, instead of the opened model's.</summary>
    private IfcEditedModel? EditedGeometry => edited is { Report.GeometryChanged: true } ? edited : null;
    public string Path { get; }
    private readonly SourceStamp sourceStamp;
    private readonly object digestGate = new();
    private string? sourceDigest;
    public string SourceDigest => GetSourceDigest(CancellationToken.None);
    public string Schema { get; }
    public ulong EntityCount { get; }
    public IReadOnlyList<IfcTypeCount> AvailableTypes { get { EnsureDetails(); return availableTypes; } }
    private IReadOnlyList<IfcTypeCount> availableTypes = [];
    // An applied model shares its opened model's spellings; it never adds to them.
    private readonly Dictionary<uint, string> typeNames;
    private int detailsReady;
    public bool IsAlive => Volatile.Read(ref closed) == 0;

    private readonly record struct SourceStamp(long Length, DateTime LastWrite, DateTime Created)
    {
        internal static SourceStamp Read(FileStream source) => new(source.Length,
            File.GetLastWriteTimeUtc(source.SafeFileHandle), File.GetCreationTimeUtc(source.SafeFileHandle));
    }

    private ModelSession(ModelSource source, IfcEditedModel? edited, string path, SourceStamp stamp,
        CancellationToken token, Action<string>? report, EditChain? chain = null)
    {
        this.source = source;
        this.edited = edited;
        Chain = chain;
        reader = edited is null ? source.Reader : new(edited, source.Eager);
        if (EditedGeometry is not null)
        {
            editedSnapshots = new();
            editedBreps = new();
        }
        Path = path;
        sourceStamp = stamp;
        Schema = reader.Schema;
        EntityCount = reader.Count;
        if (chain is not null)
        {
            // An Apply result: counting types would enumerate every live row of the overlay. Model
            // Info and the type menu compute them on first use; spellings come from the opened model.
            typeNames = source.TypeNames ?? [];
            token.ThrowIfCancellationRequested();
            return;
        }
        typeNames = [];
        ReadDetails(token, report);
        source.TypeNames ??= typeNames;
        token.ThrowIfCancellationRequested();
    }

    private void ReadDetails(CancellationToken token, Action<string>? report)
    {
        var types = reader.GetTypeCounts(token, (completed, total) => report?.Invoke($"Reading types {completed}/{total}"));
        if (Chain is null)
            foreach (var type in types)
            {
                // Extension types share the unknown ID, so resolve their names by entity.
                if (type.TypeId != uint.MaxValue) typeNames.Add(type.TypeId, type.Type);
            }
        availableTypes = Array.AsReadOnly(types.Select(type => new IfcTypeCount(type.Type, type.Count)).ToArray());
        ReadModelInfo(sourceStamp.Length, token);
        Volatile.Write(ref detailsReady, 1);
    }

    internal bool DetailsReady => Volatile.Read(ref detailsReady) != 0;

    // Apply results read their details on first use, under the session lease. Model Info calls this
    // on its worker; other getters fall back to it.
    internal void EnsureDetails(CancellationToken token = default)
    {
        if (Volatile.Read(ref detailsReady) != 0) return;
        Read((_, cancellation) =>
        {
            if (detailsReady == 0) ReadDetails(cancellation, null);
            return 0;
        }, token);
    }

    public static ModelSession Open(string path, CancellationToken token, Action<string>? report = null) => Open(path, token, report, null);

    /// <param name="typed">The path as the user typed it, kept for Write IFC's check of a deleted
    /// source: `Path.GetFullPath` expands a short (8.3) name while the file exists, so the typed
    /// spelling is otherwise lost.</param>
    /// <param name="definitionFolder">The saved definition's folder, against which Write IFC
    /// resolves a relative destination.</param>
    internal static ModelSession Open(string path, CancellationToken token, Action<string>? report, string? typed, string? definitionFolder = null)
    {
        token.ThrowIfCancellationRequested();
        report?.Invoke("Opening file");
        path = System.IO.Path.GetFullPath(path);
        var file = OpenFiles.GetOrAdd(path, _ => new());
        // A second Open IFC of this file waits for the first and then shares its session.
        lock (file)
        {
            token.ThrowIfCancellationRequested();
            // One handle, shared for reading only, so nobody writes, renames or deletes the file
            // while it is read. The parser reads that handle's bytes (a read-only mapping), the
            // source digest hashes the same bytes, and the source's identity comes from the same
            // handle: whatever a path names later, they all describe the file Open IFC holds.
            using var source = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.Read);
            if (file.Session is { } shared && shared.TryShare(source, typed, definitionFolder)) return shared;
            return file.Session = Open(source, path, token, report, typed, definitionFolder);
        }
    }

    /// <summary>The live session of each file opened in this process.</summary>
    private sealed class OpenFile { internal ModelSession? Session; }
    private static readonly ConcurrentDictionary<string, OpenFile> OpenFiles = new(StringComparer.Ordinal);

    /// <summary>Counts another user of this session when <paramref name="file"/> holds its very bytes.</summary>
    private bool TryShare(FileStream file, string? typed, string? definitionFolder)
    {
        lock (leaseGate)
        {
            if (!IsAlive) return false;
            users++;
        }
        var same = false;
        try { same = HeldIn(file, typed, definitionFolder); }
        finally { if (!same) Dispose(); }
        return same;
    }

    /// <summary>Whether the file at <paramref name="path"/> holds this session's bytes. Hashes it.</summary>
    internal bool HeldIn(string path, string? typed, string? definitionFolder)
    {
        using var file = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.Read);
        return System.IO.Path.GetFullPath(path) == Path && HeldIn(file, typed, definitionFolder);
    }

    // The same bytes may be in a new file, as after a copy or a write in place: Write IFC's source
    // guard then protects that one.
    private bool HeldIn(FileStream file, string? typed, string? definitionFolder)
    {
        if (file.Length != sourceStamp.Length || Convert.ToHexString(SHA256.HashData(file)).ToLowerInvariant() != sourceDigest) return false;
        source.Identify(file, Path, typed, definitionFolder);
        return true;
    }

    private static ModelSession Open(FileStream source, string path, CancellationToken token, Action<string>? report, string? typed, string? definitionFolder)
    {
        ModelSource? opened = null;
        try
        {
            var stamp = SourceStamp.Read(source);
            // The parser cannot cancel during open.
            var model = IfcModel.OpenHeld(source, out var sha256, out var read);
            try { opened = new(model); }
            catch { model.Dispose(); throw; }
            opened.Read = read;
            token.ThrowIfCancellationRequested();
            CheckSourceStamp(source, stamp);
            opened.Identify(source, path, typed, definitionFolder);
            var digest = Convert.ToHexString(sha256).ToLowerInvariant();
            return new(opened, null, path, stamp, token, report) { sourceDigest = digest };
        }
        catch { opened?.Release(); throw; }
    }

    /// <summary>The SHA-256 of the bytes Open IFC holds, computed from them at open. It is never
    /// read from disk again, so a source changed on disk never changes it (E5 review round 3).</summary>
    internal string GetSourceDigest(CancellationToken token, Action<string>? report = null) =>
        sourceDigest ?? throw new InvalidOperationException("The source digest is computed when the model opens.");

    /// <summary>The source's destination key. Every path form Open IFC accepts identifies: an
    /// extended-length path is identified by its ordinary spelling (#379 refuses the prefix), and
    /// junctions, SUBST drives and short names resolve natively. Null only when the provider
    /// cannot identify the file; Write IFC then treats this model as a potential source of any
    /// destination (E5 review round 2).
    /// <para>A weak key (an SMB share, a provider without stable file IDs) is a known key with
    /// weak semantics, as #379's publisher treats it: it equals only a weak destination key with
    /// the same canonical parent and leaf. Only a source whose key could not be read, or whose
    /// strong key names another file than the one Open IFC read, is unknown (E5 review round 4).</para></summary>
    internal static IfcDestinationKey? IdentifySource(string? path, byte[]? fileId)
    {
        if (path is null) return null;
        IfcDestinationKey key;
        try { key = IfcDestinationKey.Identify(path); }
        catch (IfcException) { return null; }
        if (!key.Exists) { key.Dispose(); return null; }
        if (key.Strength != IfcIdentityStrength.FileId) return key;
        // A strong key must name the file whose bytes Open IFC holds.
        if (fileId is not null && (key.EntryIdentity is not { } entry || !entry.AsSpan().SequenceEqual(fileId)))
        {
            key.Dispose();
            return null;
        }
        return key;
    }

    /// <summary>`\\?\C:\a` as `C:\a`, and `\\?\UNC\server\share` as `\\server\share`. Any
    /// other extended-length form (a volume GUID path) is returned unchanged.</summary>
    internal static string OrdinaryPath(string path)
    {
        if (path.StartsWith(@"\\?\UNC\", StringComparison.OrdinalIgnoreCase)) return @"\\" + path[8..];
        return path.Length >= 7 && path.StartsWith(@"\\?\", StringComparison.Ordinal) && char.IsAsciiLetter(path[4]) && path[5] == ':' && path[6] == '\\'
            ? path[4..] : path;
    }

    /// <summary>The spellings Write IFC compares a destination that does not exist against (E5
    /// review rounds 3 and 4). `Path.GetFullPath` expands a short (8.3) name while the file
    /// exists, and a deleted file's alias cannot be expanded, so each spelling is kept lexically,
    /// with `.` and `..` folded and nothing expanded:
    /// <list type="bullet">
    /// <item>the full and final paths, and the full path's short spelling;</item>
    /// <item>a fully qualified typed path, as typed;</item>
    /// <item>a relative typed path, joined to the working directory Open IFC resolved it against
    /// and to the definition folder Write IFC resolves destinations against, each kept only if it
    /// names the opened file now.</item>
    /// </list></summary>
    internal static string[] SourceSpellings(string path, string? finalPath, string? typed, string? definitionFolder)
    {
        var spellings = new List<string?> { path, finalPath, FileHandleIdentity.ShortPath(path) };
        if (typed is not null && System.IO.Path.IsPathFullyQualified(typed)) spellings.Add(Lexical(typed));
        else if (typed is not null && !System.IO.Path.IsPathRooted(typed))
            foreach (var folder in new[] { Environment.CurrentDirectory, definitionFolder })
            {
                if (folder is null || !System.IO.Path.IsPathFullyQualified(folder)) continue;
                var joined = Lexical(System.IO.Path.Join(folder, typed));
                if (joined is null) continue;
                bool names;
                try { names = string.Equals(System.IO.Path.GetFullPath(joined), path, StringComparison.OrdinalIgnoreCase); }
                catch (Exception problem) when (problem is ArgumentException or NotSupportedException or PathTooLongException) { names = false; }
                if (names) spellings.Add(joined);
            }
        return spellings.OfType<string>().Distinct(StringComparer.OrdinalIgnoreCase).ToArray();
    }

    /// <summary>A fully qualified path with `.` and `..` folded and repeated separators merged,
    /// without consulting the file system (no short-name expansion).</summary>
    internal static string? Lexical(string path)
    {
        if (!System.IO.Path.IsPathFullyQualified(path)) return null;
        var root = System.IO.Path.GetPathRoot(path)!;
        var parts = new List<string>();
        foreach (var segment in path[root.Length..].Split('\\', '/'))
        {
            if (segment.Length == 0 || segment == ".") continue;
            if (segment == "..") { if (parts.Count > 0) parts.RemoveAt(parts.Count - 1); continue; }
            parts.Add(segment);
        }
        return root.Replace('/', System.IO.Path.DirectorySeparatorChar) + string.Join(System.IO.Path.DirectorySeparatorChar, parts);
    }

    private static void CheckSourceStamp(FileStream source, SourceStamp expected)
    {
        if (SourceStamp.Read(source) != expected)
            throw new IOException("The IFC source changed. Reload Open IFC to refresh its source fingerprint.");
    }

    internal string TypeName(IfcMetadata metadata, int index) =>
        typeNames.TryGetValue(metadata.TypeIds[index], out var name) ? name : metadata.GetTypeName(index);

    internal string TypeName(IfcEntityRef entity) =>
        edited is not null && typeNames.TryGetValue(entity.TypeId, out var name) ? name : entity.TypeName;

    internal Dictionary<ulong, string> GeometryTypeNames(GeometrySnapshot snapshot, CancellationToken token) =>
        Read((native, cancellation) =>
        {
            if (snapshot.EntityExpressIds.Length != snapshot.EntityTypeIds.Length)
                throw new IfcException("Geometry entity ID and type tables differ in length.");
            var result = new Dictionary<ulong, string>(snapshot.EntityExpressIds.Length);
            var unknown = new List<ulong>();
            for (var i = 0; i < snapshot.EntityExpressIds.Length; i++)
            {
                cancellation.ThrowIfCancellationRequested();
                if (typeNames.TryGetValue(snapshot.EntityTypeIds[i], out var name))
                    result.Add(snapshot.EntityExpressIds[i], name);
                else unknown.Add(snapshot.EntityExpressIds[i]);
            }
            if (unknown.Count > 0)
            {
                var metadata = native.ProjectMetadata(unknown.ToArray());
                for (var i = 0; i < unknown.Count; i++)
                {
                    cancellation.ThrowIfCancellationRequested();
                    result.Add(unknown[i], metadata.GetTypeName(i));
                }
            }
            return result;
        }, token);

    /// <summary>A lease on this session's native state: disposal waits for every lease before it
    /// releases it. Taking one never waits for another read.</summary>
    private Lease EnterLease()
    {
        lock (leaseGate)
        {
            ObjectDisposedException.ThrowIf(!IsAlive, this);
            leases++;
        }
        return new(this);
    }

    private readonly struct Lease(ModelSession session) : IDisposable
    {
        public void Dispose()
        {
            lock (session.leaseGate)
                if (--session.leases == 0) Monitor.PulseAll(session.leaseGate);
        }
    }

    public T Read<T>(Func<ModelReader, CancellationToken, T> operation, CancellationToken token)
    {
        using var lease = EnterLease();
        lock (gate)
        {
            ObjectDisposedException.ThrowIf(!IsAlive, this);
            using var linked = CancellationTokenSource.CreateLinkedTokenSource(token, lifetime.Token);
            linked.Token.ThrowIfCancellationRequested();
            var result = operation(reader, linked.Token);
            linked.Token.ThrowIfCancellationRequested();
            return result;
        }
    }

    /// <summary>A read that touches only self-synchronized state, such as the native readers. It runs under the lease alone, concurrently with other reads.</summary>
    internal T ReadShared<T>(Func<ModelReader, CancellationToken, T> operation, CancellationToken token)
    {
        using var lease = EnterLease();
        using var linked = CancellationTokenSource.CreateLinkedTokenSource(token, lifetime.Token);
        linked.Token.ThrowIfCancellationRequested();
        var result = operation(reader, linked.Token);
        linked.Token.ThrowIfCancellationRequested();
        return result;
    }

    // Frozen overlays that left geometry alone share the base geometry; one that changed geometry
    // renders its own projection. Any number of threads may use an eager reader, and the snapshot
    // cache serializes its own preparation, so data reads and cache hits do not wait behind geometry.
    internal T ReadGeometry<T>(Func<IIfcReader, CancellationToken, T> operation, CancellationToken token)
    {
        if (EditedGeometry is { } overlay) return ReadShared((_, cancellation) => operation(overlay, cancellation), token);
        return ReadShared((_, cancellation) => operation(source.Eager, cancellation), token);
    }

    /// <summary>Runs <paramref name="read"/> on the eager reader that analytics and georeferencing use:
    /// an applied model's own projection when it changed geometry, else the opened model. Use it inside
    /// a session read.</summary>
    private IfcModel GeometryModel => EditedGeometry?.GeometryModel ?? source.Eager;

    public void Dispose()
    {
        lock (leaseGate)
        {
            if (!IsAlive || --users > 0) return;
            closed = 1;
        }
        if (OpenFiles.TryGetValue(Path, out var file)) Interlocked.CompareExchange(ref file.Session, null, this);
        lifetime.Cancel();
        _ = Task.Run(() =>
        {
            // A Write IFC job keeps this model's native state until it reports (section 3.11).
            writesIdle.Wait();
            // Reads in flight see the cancelled lifetime; wait for them to return their leases.
            lock (leaseGate)
                while (leases != 0) Monitor.Wait(leaseGate);
            lock (gate)
            {
                Snapshots.Remove(this);
                elementRows = null;
                spatialIndex = null;
                capturedElements.Clear();
                duplicateGlobalIds = null;
                defaultSelection = null;
                attributeIndices.Clear();
                editedBreps?.Dispose();
                edited?.Dispose();
                source.Release();
            }
            lock (digestGate) lifetime.Dispose();
        });
    }

    private sealed class ModelSource
    {
        private int references = 1;
        /// <summary>The opened model.</summary>
        internal IfcModel Eager { get; }
        internal ModelReader Reader { get; }
        internal GeometrySnapshotCache Snapshots { get; } = new();
        internal SlopIfc.Rhino.BrepConversionCache Breps { get; } = new();
        /// <summary>The opened model's type spellings, shared by its Apply results.</summary>
        internal Dictionary<uint, string>? TypeNames { get; set; }
        internal EditBaseSlot EditBase { get; }
        internal IfcDestinationKey? DestinationKey { get; private set; }
        internal byte[]? FileIdentity { get; private set; }
        internal string[] OpenPaths { get; private set; } = [];
        // A guard may be reading an earlier key, so all of them live as long as the source.
        private readonly List<IfcDestinationKey> keys = [];

        /// <summary>E5: Write IFC's source guard. The key is the location of the handle's file (its final
        /// path), kept only if that entry is the same file; the file ID and the spellings that
        /// named it are kept beside it (E5 review rounds 3 and 4).</summary>
        internal void Identify(FileStream file, string path, string? typed, string? definitionFolder)
        {
            var fileId = FileHandleIdentity.Of(file.SafeFileHandle);
            var finalPath = FileHandleIdentity.FinalPath(file.SafeFileHandle) is { } final ? OrdinaryPath(final) : null;
            var key = IdentifySource(finalPath ?? (OperatingSystem.IsWindows() ? null : path), fileId);
            lock (keys)
            {
                if (key is not null) keys.Add(key);
                (DestinationKey, FileIdentity) = (key, fileId);
                OpenPaths = OpenPaths.Union(SourceSpellings(path, finalPath, typed, definitionFolder), StringComparer.OrdinalIgnoreCase).ToArray();
            }
        }

        /// <summary>Created in memory (New IFC and the authoring components): no file backs it, so it
        /// is the source of no destination.</summary>
        internal bool Virtual { get; init; }
        // How Open IFC read the file: a mapping on a local fixed disk, else a buffer (E5 review round 4).
        internal HeldRead Read { get; set; }
        internal TaskCompletionSource Released { get; } = new(TaskCreationOptions.RunContinuationsAsynchronously);

        internal ModelSource(IfcModel eager)
        {
            Eager = eager;
            Reader = new(eager);
            EditBase = new(eager);
        }

        internal void Retain() => Interlocked.Increment(ref references);

        internal void Release()
        {
            if (Interlocked.Decrement(ref references) != 0) return;
            EditBase.Dispose();
            Breps.Dispose();
            Eager.Dispose();
            lock (keys) foreach (var key in keys) key.Dispose();
            Released.TrySetResult();
        }
    }
}
