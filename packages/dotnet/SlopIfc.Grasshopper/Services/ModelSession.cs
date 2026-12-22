using System.Security.Cryptography;

namespace SlopIfc.Grasshopper.Services;

public sealed record IfcTypeCount(string Type, ulong Count);

/// <summary>How Open IFC reads a file (E7). Full parses it for geometry and data; Data only opens
/// only the frozen edit base, which serves every data, edit, write and diff read with one parsed copy
/// of the source and no geometry.</summary>
public enum ModelOpenMode { Full = 0, DataOnly = 1 }

/// <summary>The producing component owns a session. Goo duplicates share its identity.
/// Invalidation is immediate; disposal waits off the UI thread for active native work.</summary>
/// <remarks>Locking: every read holds a lease (<see cref="EnterLease"/>) that disposal drains before
/// it releases native state. <c>gate</c> serializes the session's managed caches (spatial index,
/// captured elements, selections) and every read of a live edit session. Reads of an immutable
/// session that touch only self-synchronized state (the property cache, the snapshot cache and the
/// native readers, which any number of threads may use) take only the lease, so a cache hit never waits
/// behind geometry preparation or a long semantic query on the same session.</remarks>
public sealed partial class ModelSession : IDisposable
{
    private readonly object gate = new();
    private readonly object leaseGate = new();
    private int leases;
    private readonly ModelSource source;
    private readonly ModelReader reader;
    private readonly IfcEditedModel? edited;
    private readonly IfcEditModel? live;
    private readonly GeometrySnapshotCache? liveSnapshots;
    private readonly SlopIfc.Rhino.BrepConversionCache? liveBreps;
    private ulong observedRevision;
    private readonly CancellationTokenSource lifetime = new();
    private int closed;
    internal SlopIfc.Rhino.BrepConversionCache BrepCache => liveBreps ?? source.Breps;
    private GeometrySnapshotCache Snapshots => liveSnapshots ?? source.Snapshots;
    internal IfcGeometryRevision GeometryRevision => live?.GeometryRevision ?? EditedGeometry?.GeometryRevision ?? source.Geometry.GeometryRevision;
    /// <summary>An applied model whose publication changed geometry: it renders its own projection,
    /// with its own snapshot and Brep caches, instead of the opened model's.</summary>
    private IfcEditedModel? EditedGeometry => edited is { Report.GeometryChanged: true } ? edited : null;
    /// <summary>Opened in Data only mode: no eager reader, so no geometry, analytics or georeferencing.</summary>
    public bool DataOnly => source.DataOnly;
    internal const string DataOnlyMessage = "This model was opened in Data only mode. Right-click Open IFC and switch Mode to Full to prepare geometry.";
    /// <summary>Throws the Data only message for a model without geometry.</summary>
    internal void RequireGeometry()
    {
        if (DataOnly && live is null) throw new InvalidOperationException(DataOnlyMessage);
    }
    /// <summary>The byte length of the file Open IFC read.</summary>
    internal long SourceLength => sourceStamp.Length;
    /// <summary>Whether two sessions read the same opened file (and share its native state).</summary>
    internal bool SharesSource(ModelSession other) => ReferenceEquals(source, other.source);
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
        CancellationToken token, Action<string>? report, IfcEditModel? live = null, EditChain? chain = null)
    {
        this.source = source;
        this.edited = edited;
        this.live = live;
        Chain = chain;
        IIfcReader? overlay = live ?? (IIfcReader?)edited;
        reader = overlay is null ? source.Reader : new(overlay, source.Eager);
        // A live model keeps its own rows. A published Apply result reads unaffected products
        // through to the opened model's rows; affected ones get their own (section 3.8).
        properties = live is not null ? new(reader, EditedCacheBytes)
            : edited is { Report.Revision: > 0 } ? new(reader, EditedCacheBytes - PropertyCache.ProductLookupBytes, source.Properties, AffectedForCache(edited.Report))
            : source.Properties;
        if (live is not null) observedRevision = live.GetRevision();
        if (live is not null || EditedGeometry is not null)
        {
            liveSnapshots = new();
            liveBreps = new();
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

    public static ModelSession Open(string path, CancellationToken token, Action<string>? report = null,
        ModelOpenMode mode = ModelOpenMode.Full) => Open(path, token, report, null, null, mode);

    /// <param name="typed">The path as the user typed it, kept for Write IFC's check of a deleted
    /// source: `Path.GetFullPath` expands a short (8.3) name while the file exists, so the typed
    /// spelling is otherwise lost.</param>
    /// <param name="definitionFolder">The saved definition's folder, against which Write IFC
    /// resolves a relative destination.</param>
    /// <param name="mode">Full parses an eager reader (geometry and data); Data only opens the frozen
    /// edit base from the same held bytes and reads every element through it.</param>
    internal static ModelSession Open(string path, CancellationToken token, Action<string>? report, string? typed, string? definitionFolder = null,
        ModelOpenMode mode = ModelOpenMode.Full)
    {
        if (!Enum.IsDefined(mode)) throw new ArgumentOutOfRangeException(nameof(mode));
        token.ThrowIfCancellationRequested();
        report?.Invoke("Opening file");
        ModelSource? opened = null;
        try
        {
            path = System.IO.Path.GetFullPath(path);
            // One handle, shared for reading only, so nobody writes, renames or deletes the file
            // while it is read. The parser reads that handle's bytes (a read-only mapping), the
            // source digest hashes the same bytes, and the source's identity comes from the same
            // handle: whatever a path names later, they all describe the file Open IFC holds.
            using var source = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.Read);
            var stamp = SourceStamp.Read(source);
            var fileId = FileHandleIdentity.Of(source.SafeFileHandle);
            var finalPath = FileHandleIdentity.FinalPath(source.SafeFileHandle) is { } final ? OrdinaryPath(final) : null;
            byte[] sha256;
            HeldRead read;
            if (mode == ModelOpenMode.DataOnly)
            {
                // One parse, into the frozen base Apply, Write IFC and IFC Diff use anyway. Its
                // revision-zero overlay is the reader: no eager reader, no second copy of the source.
                var editBase = IfcEditBase.OpenHeld(source, out sha256, out read, cancellationToken: token);
                IfcEditedModel? data = null;
                try
                {
                    data = editBase.Apply(IfcEditList.Empty, cancellationToken: token);
                    opened = new(editBase, data);
                }
                catch
                {
                    data?.Dispose();
                    editBase.Dispose();
                    throw;
                }
            }
            else
            {
                // The parser cannot cancel during open.
                var model = IfcModel.OpenHeld(source, out sha256, out read);
                try { opened = new(model); }
                catch { model.Dispose(); throw; }
            }
            opened.Read = read;
            token.ThrowIfCancellationRequested();
            CheckSourceStamp(source, stamp);
            // E5: Write IFC's source guard. The key is the location of the handle's file (its final
            // path), kept only if that entry is the same file; the file ID and the spellings that
            // named it are kept beside it (E5 review rounds 3 and 4).
            opened.FileIdentity = fileId;
            opened.DestinationKey = IdentifySource(finalPath ?? (OperatingSystem.IsWindows() ? null : path), fileId);
            opened.OpenPaths = SourceSpellings(path, finalPath, typed, definitionFolder);
            var digest = Convert.ToHexString(sha256).ToLowerInvariant();
            return new(opened, null, path, stamp, token, report) { sourceDigest = digest };
        }
        catch { opened?.Release(); throw; }
    }

    /// <summary>Creates a session over an applied overlay of this file. On success the returned
    /// session owns the overlay. The caller retains ownership if session creation fails.</summary>
    public ModelSession WithEdits(IfcEditedModel overlay, CancellationToken token = default, Action<string>? report = null)
    {
        ArgumentNullException.ThrowIfNull(overlay);
        return WithOverlay(overlay, overlay.GetSourceDigest(), token, report);
    }

    /// <summary>Creates a session that reads a live edit model. The session owns it on success.</summary>
    public ModelSession WithLiveEdits(IfcEditModel overlay, CancellationToken token = default, Action<string>? report = null)
    {
        ArgumentNullException.ThrowIfNull(overlay);
        return WithOverlay(overlay, overlay.GetSourceDigest(), token, report);
    }

    private ModelSession WithOverlay(IIfcReader overlay, byte[] overlayDigest, CancellationToken token, Action<string>? report)
    {
        var digest = GetSourceDigest(token);
        if (!Convert.ToHexString(overlayDigest).Equals(digest, StringComparison.OrdinalIgnoreCase))
            throw new ArgumentException("The edited model must come from this IFC source.", nameof(overlay));
        CancellationTokenSource linked;
        lock (gate)
        {
            ObjectDisposedException.ThrowIf(!IsAlive, this);
            linked = CancellationTokenSource.CreateLinkedTokenSource(token, lifetime.Token);
            source.Retain();
        }
        // The source lease protects construction while the parent can continue serving reads.
        using (linked)
        {
            try
            {
                linked.Token.ThrowIfCancellationRequested();
                return new ModelSession(source, overlay as IfcEditedModel, Path, sourceStamp, linked.Token, report, overlay as IfcEditModel) { sourceDigest = digest };
            }
            catch { source.Release(); throw; }
        }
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
        (edited is not null || live is not null) && typeNames.TryGetValue(entity.TypeId, out var name) ? name : entity.TypeName;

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
            if (live?.GetRevision() is { } revision && revision != observedRevision)
            {
                ClearDataCaches();
                observedRevision = revision;
            }
            var result = operation(reader, linked.Token);
            linked.Token.ThrowIfCancellationRequested();
            return result;
        }
    }

    /// <summary>A read that touches only self-synchronized state: the property cache and the native
    /// readers. An immutable session runs it under the lease alone, concurrently with other reads; a
    /// live session serializes it with <see cref="Read{T}"/> so its revision check still runs first.</summary>
    internal T ReadShared<T>(Func<ModelReader, CancellationToken, T> operation, CancellationToken token)
    {
        if (live is not null) return Read(operation, token);
        using var lease = EnterLease();
        using var linked = CancellationTokenSource.CreateLinkedTokenSource(token, lifetime.Token);
        linked.Token.ThrowIfCancellationRequested();
        var result = operation(reader, linked.Token);
        linked.Token.ThrowIfCancellationRequested();
        return result;
    }

    // Frozen overlays that left geometry alone share the base geometry; one that changed geometry
    // renders its own projection. Live sessions prepare their own revision. Any number of threads may
    // use an eager reader, and the snapshot cache serializes its own preparation, so geometry of an
    // immutable session holds only the lease: data reads and cache hits do not wait behind it.
    internal T ReadGeometry<T>(Func<IIfcReader, CancellationToken, T> operation, CancellationToken token)
    {
        if (live is not null) return Read((_, cancellation) => operation(live, cancellation), token);
        RequireGeometry();
        if (EditedGeometry is { } overlay) return ReadShared((_, cancellation) => operation(overlay, cancellation), token);
        return ReadShared((_, cancellation) => operation(source.Geometry, cancellation), token);
    }

    /// <summary>Runs <paramref name="read"/> on the eager reader that analytics and georeferencing use:
    /// the live session's projection of its committed revision, an applied model's own projection when
    /// it changed geometry, else the opened model. Call it inside a session read.</summary>
    private T WithGeometryModel<T>(Func<IfcModel, T> read, CancellationToken token)
    {
        if (live is not null) return live.WithProjection(read, token);
        RequireGeometry();
        return read(EditedGeometry?.GeometryModel ?? source.Geometry);
    }

    public void Dispose()
    {
        if (Interlocked.Exchange(ref closed, 1) != 0) return;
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
                ClearDataCaches();
                liveBreps?.Dispose();
                live?.Dispose();
                edited?.Dispose();
                source.Release();
            }
            lock (digestGate) lifetime.Dispose();
        });
    }

    private sealed class ModelSource
    {
        private int references = 1;
        /// <summary>The eager reader; null in Data only mode.</summary>
        internal IfcModel? Eager { get; }
        /// <summary>The eager reader, for geometry, analytics and georeferencing.</summary>
        internal IfcModel Geometry => Eager ?? throw new InvalidOperationException(DataOnlyMessage);
        internal bool DataOnly => Eager is null;
        /// <summary>Data only mode's reader: the revision-zero overlay of the frozen base.</summary>
        internal IfcEditedModel? DataReader { get; }
        internal ModelReader Reader { get; }
        internal PropertyCache Properties { get; }
        internal GeometrySnapshotCache Snapshots { get; } = new();
        internal SlopIfc.Rhino.BrepConversionCache Breps { get; } = new();
        /// <summary>The opened model's type spellings, shared by its Apply results.</summary>
        internal Dictionary<uint, string>? TypeNames { get; set; }
        internal EditBaseSlot EditBase { get; }
        internal IfcDestinationKey? DestinationKey { get; set; }
        internal byte[]? FileIdentity { get; set; }
        internal string[] OpenPaths { get; set; } = [];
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
            Properties = new(Reader, MaxCacheBytes);
            EditBase = new(eager);
        }

        internal ModelSource(IfcEditBase editBase, IfcEditedModel data)
        {
            DataReader = data;
            Reader = new(data);
            Properties = new(Reader, MaxCacheBytes);
            EditBase = new(editBase);
        }

        internal void Retain() => Interlocked.Increment(ref references);

        internal void Release()
        {
            if (Interlocked.Decrement(ref references) != 0) return;
            Properties.Clear();
            DataReader?.Dispose();
            EditBase.Dispose();
            Breps.Dispose();
            Eager?.Dispose();
            DestinationKey?.Dispose();
            Released.TrySetResult();
        }
    }
}
