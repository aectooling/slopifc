using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Text;

namespace SlopIfc;

public sealed record IfcEditBaseOptions
{
    /// <summary>Native cap for the base's record store and editing allocations; 0 is uncapped.</summary>
    public ulong MemoryCapBytes { get; init; }
}

public sealed record IfcApplyOptions
{
    /// <summary>The 16-byte seed of derived GlobalIds (section 3.4); null is the zero seed.</summary>
    public byte[]? Seed { get; init; }
    /// <summary>Emit the rest when edits are refused. The output then equals the list without them.
    /// By default any refusal publishes nothing and throws <see cref="IfcEditListRefusedException"/>.</summary>
    public bool SkipRefused { get; init; }
    /// <summary>Native cap for the overlay, including the engine's scratch; 0 is uncapped.</summary>
    public ulong MemoryCapBytes { get; init; }
}

public enum IfcEditOutcomeKind { Applied = 1, Unchanged = 2, Overridden = 3, Duplicate = 4, Skipped = 5, Refused = 6 }
/// <summary>Why an edit was refused. TargetDeletedUpstream and NotSupported are retired (E9) and
/// never reported: an element an earlier layer deleted is UnresolvedTarget.</summary>
public enum IfcEditRefusalReason
{
    None = 0, UnresolvedTarget = 1, AmbiguousTarget = 2, TargetDeletedUpstream = 3, Conflict = 4, NotEditable = 5,
    ValueKind = 6, QuantityUnsupported = 7, OwnerHistoryRequired = 8, NotSupported = 9,
}

/// <summary>The outcome of one input edit, in layer then input order.</summary>
public sealed record IfcEditOutcome(int Layer, int Index, IfcEditOutcomeKind Outcome, IfcEditRefusalReason Reason,
    ulong? Entity, ulong? Related, uint OverridesUpstream);

/// <summary>An owned report of one Apply: per-input outcomes, affected products, the change summary
/// and the canonical JSON report. It holds no handle.</summary>
public sealed class IfcApplyReport
{
    public bool Emitted { get; }
    public ulong Revision { get; }
    public ulong Applied { get; }
    public ulong Unchanged { get; }
    public ulong Overridden { get; }
    public ulong Duplicate { get; }
    public ulong Skipped { get; }
    public ulong Refused { get; }
    public IReadOnlyList<IfcEditOutcome> Outcomes { get; }
    /// <summary>Every product whose effective data changed, sorted.</summary>
    public IReadOnlyList<ulong> AffectedProducts { get; }
    /// <summary>Records written or created by the publication, sorted.</summary>
    public IReadOnlyList<ulong> TouchedIds { get; }
    public bool SemanticsChanged { get; }
    public bool GeometryChanged { get; }
    /// <summary>Canonical JSON report, one line per input edit.</summary>
    public string Json { get; }

    internal unsafe IfcApplyReport(nint result)
    {
        EditListView list;
        EditNative.CheckView(EditNative.ResultEditListView(result, &list, (uint)sizeof(EditListView)));
        var view = new EditResult(result).View();
        Emitted = list.Emitted != 0;
        Revision = list.Revision;
        Applied = list.Applied; Unchanged = list.Unchanged; Overridden = list.Overridden;
        Duplicate = list.Duplicate; Skipped = list.Skipped; Refused = list.Refused;
        var outcomes = Native.ReadSpan<EditListOutcome>(list.Outcomes);
        var copied = new IfcEditOutcome[outcomes.Length];
        for (var i = 0; i < outcomes.Length; i++)
        {
            var o = outcomes[i];
            copied[i] = new((int)o.Layer, (int)o.Index, (IfcEditOutcomeKind)o.Outcome, (IfcEditRefusalReason)o.Reason,
                o.Entity == 0 ? null : o.Entity, o.Related == ulong.MaxValue ? null : o.Related, o.OverridesUpstream);
        }
        Outcomes = Array.AsReadOnly(copied);
        AffectedProducts = Array.AsReadOnly(Native.Copy<ulong>(list.AffectedProducts));
        TouchedIds = Array.AsReadOnly(view.Kind == 9 ? Native.Copy<ulong>(view.Change.TouchedIds) : []);
        SemanticsChanged = view.Change.SemanticsChanged != 0;
        GeometryChanged = view.Change.GeometryChanged != 0;
        Json = Native.Decode(list.Report);
    }
}

/// <summary>Fail mode refused at least one edit. Nothing was published; <see cref="Report"/> says why.</summary>
public sealed class IfcEditListRefusedException : IfcEditException
{
    public IfcApplyReport Report { get; }
    internal IfcEditListRefusedException(IfcApplyReport report)
        : base(IfcEditErrorCode.EditListRefused, $"{report.Refused} of {report.Outcomes.Count} edits were refused.") => Report = report;
}

/// <summary>Shared, reference-counted state of one frozen base: the native base reference and
/// the lazily opened eager reader that serves base-geometry reads. The base and each edited model
/// hold one reference, so disposal order is free and native release waits for the last one.</summary>
internal sealed class EditBaseCore
{
    private int references = 1;
    private readonly object eagerGate = new();
    private IfcModel? eager;
    private EditModelHandle Handle { get; }
    internal byte[] SourceDigest { get; }
    internal string Schema { get; }

    internal EditBaseCore(EditModelHandle handle)
    {
        Handle = handle;
        SourceDigest = EditReads.SourceDigest(handle);
        Schema = EditReads.Schema(handle);
    }

    internal bool TryAcquire()
    {
        while (true)
        {
            var current = Volatile.Read(ref references);
            if (current == 0) return false;
            if (Interlocked.CompareExchange(ref references, current + 1, current) == current) return true;
        }
    }

    internal void Release()
    {
        var interrupt = new CloseInterrupt();
        Release(ref interrupt);
        interrupt.Rethrow();
    }

    internal void Release(ref CloseInterrupt interrupt)
    {
        if (Interlocked.Decrement(ref references) != 0) return;
        interrupt.Enter(eagerGate);
        try
        {
            if (eager is { } reader) interrupt.DisposeReader(reader);
            eager = null;
        }
        finally
        {
            Monitor.Exit(eagerGate);
            Handle.Dispose();
        }
    }

    internal int References => Volatile.Read(ref references);

    internal unsafe EditModelHandle OpenOverlay(nint cancellation = 0, ulong memoryCapBytes = 0,
        CancellationToken cancellationToken = default)
    {
        using var lease = Handle.Lease();
        var options = EditOptions.Create(cancellation);
        options.MemoryCapBytes = memoryCapBytes;
        var status = EditNative.OpenOverlay(Handle, &options, out var pointer, out var error);
        EditNative.Check(status, error, cancellationToken);
        return new(pointer);
    }

    /// <summary>The eager reader of the unedited source, opened on first use from the base's own pull save
    /// (byte-identical to the source; the SHA-256 is checked against the source digest).</summary>
    internal unsafe IfcModel Eager()
    {
        lock (eagerGate)
        {
            if (eager is not null) return eager;
            if (References == 0) throw new ObjectDisposedException(nameof(IfcEditBase));
            using var lease = new HandleLease(Handle);
            var options = EditOptions.Create(0);
            var status = EditNative.SaveBuffered(Handle, &options, out var bytes, out var save, out var error);
            using var owned = new EditResult(bytes);
            try
            {
                EditNative.Check(status, error);
                var source = Native.ReadSpan<byte>(owned.View().Bytes);
                if (!SHA256.HashData(source).AsSpan().SequenceEqual(SourceDigest))
                    throw new IfcException("The frozen base no longer reproduces its source bytes.");
                eager = IfcModel.Open(source);
                return eager;
            }
            finally { if (save != 0) EditNative.ReleaseSave(save); }
        }
    }
}

/// <summary>An immutable, reference-counted base for edited models: one opened IFC frozen at revision zero.
/// <see cref="Apply(IReadOnlyList{IfcEditList}, IfcApplyOptions?, CancellationToken)"/> opens a new overlay per call.
/// Disposing the base never invalidates edited models already applied over it.</summary>
public sealed partial class IfcEditBase : IDisposable
{
    private readonly EditBaseCore core;
    private readonly object viewGate = new();
    private EditModelHandle? viewOwner;
    private int disposed;

    private IfcEditBase(EditBaseCore core) => this.core = core;

    /// <summary>Opens and freezes <paramref name="path"/>. <see cref="Attach"/> freezes an open
    /// <see cref="IfcModel"/>'s bytes instead, without reading the path again.</summary>
    public static unsafe IfcEditBase Open(string path, IfcEditBaseOptions? options = null, CancellationToken cancellationToken = default)
    {
        ArgumentException.ThrowIfNullOrEmpty(path);
        var name = Encoding.UTF8.GetBytes(path);
        fixed (byte* p = name) return Open(p, (ulong)name.Length, fromPath: true, options, cancellationToken);
    }

    /// <summary>Opens and freezes a copy of <paramref name="bytes"/>.</summary>
    public static unsafe IfcEditBase Open(ReadOnlySpan<byte> bytes, IfcEditBaseOptions? options = null, CancellationToken cancellationToken = default)
    {
        fixed (byte* p = bytes) return Open(p, (ulong)bytes.Length, fromPath: false, options, cancellationToken);
    }

    /// <summary>Freezes the exact opening bytes of <paramref name="model"/> (M5 hybrid attach): the base
    /// indexes the bytes the eager reader already holds, so nothing is read from its path again and the
    /// source bytes are not copied a second time. The base holds the eager reader's native state, so
    /// disposing <paramref name="model"/> never invalidates the base or the edited models applied over it;
    /// that state is released with the last of them.</summary>
    public static IfcEditBase Attach(IfcModel model, IfcEditBaseOptions? options = null, CancellationToken cancellationToken = default)
    {
        ArgumentNullException.ThrowIfNull(model);
        EditNative.EnsureFeatures();
        var status = model.AttachNative(options?.MemoryCapBytes ?? 0, cancellationToken, out var attached, out var error);
        EditNative.Check(status, error, cancellationToken);
        return Freeze(attached, cancellationToken);
    }

    private static unsafe IfcEditBase Open(byte* data, ulong length, bool fromPath, IfcEditBaseOptions? options, CancellationToken cancellationToken)
    {
        EditNative.EnsureFeatures();
        using var cancellation = new EditCancellation(cancellationToken);
        var native = EditOptions.Create(cancellation.Pointer);
        native.MemoryCapBytes = options?.MemoryCapBytes ?? 0;
        var status = fromPath
            ? EditNative.OpenPath(data, length, &native, out var model, out var error)
            : EditNative.OpenBytes(data, length, &native, out model, out error);
        EditNative.Check(status, error, cancellationToken);
        return Freeze(model, cancellationToken);
    }

    /// <summary>Freezes a freshly opened model and takes ownership of the opener's reference.</summary>
    private static IfcEditBase Freeze(nint model, CancellationToken cancellationToken)
    {
        uint status;
        nint error;
        nint frozen;
        try
        {
            status = EditNative.FreezeBase(model, out frozen, out error);
            if (status != 0) EditNative.Close(model);
            EditNative.Check(status, error, cancellationToken);
        }
        finally
        {
            // The opener's reference; the frozen base is another strong reference to the same model.
            EditNative.Release(model);
        }
        var handle = new EditModelHandle(frozen);
        try { return new(new EditBaseCore(handle)); }
        catch { handle.Dispose(); throw; }
    }

    private EditBaseCore Core => Volatile.Read(ref disposed) == 0 ? core : throw new ObjectDisposedException(nameof(IfcEditBase));

    public string Schema => Core.Schema;
    public bool IsDisposed => Volatile.Read(ref disposed) != 0;

    /// <summary>Acquires a new view of the frozen base. Dispose the returned view.</summary>
    /// <remarks>Every read acquires a native snapshot pin. Each owner has eight snapshot slots.
    /// Dispose every result, and never chain a read such as <c>edited.View.Stamp</c>.</remarks>
    public IfcEditView View
    {
        get
        {
            lock (viewGate)
            {
                Func<bool> isClosed = () => IsDisposed;
                IfcEditView.CheckOwner(isClosed);
                if (viewOwner is null)
                {
                    IfcEditModel.Require(EditNative.FeatureCompareV1);
                    // The core's owner stays open for lazy geometry reads by surviving overlays.
                    // A pristine overlay shares its store and gives public views a revocable owner.
                    viewOwner = core.OpenOverlay();
                }
                return IfcEditView.Acquire(viewOwner, isClosed, IfcViewSelector.Original);
            }
        }
    }

    /// <summary>SHA-256 of the opening bytes (M5 <c>getSourceDigest</c>).</summary>
    public byte[] GetSourceDigest() => (byte[])Core.SourceDigest.Clone();

    /// <summary>Edited models still holding this base (diagnostic).</summary>
    public int LiveEditedModels => Math.Max(0, core.References - (IsDisposed ? 0 : 1));

    public IfcEditedModel Apply(IfcEditList list, IfcApplyOptions? options = null, CancellationToken cancellationToken = default) =>
        Apply([list ?? throw new ArgumentNullException(nameof(list))], options, cancellationToken);

    /// <summary>Opens a fresh overlay, decides <paramref name="layers"/> (most upstream first) against the
    /// unedited base, lowers them in one staged transaction and publishes once. The result is immutable.
    /// A refusal in fail mode, a failure or a cancellation before publication publishes nothing and
    /// leaves no overlay.</summary>
    public IfcEditedModel Apply(IReadOnlyList<IfcEditList> layers, IfcApplyOptions? options = null, CancellationToken cancellationToken = default)
    {
        ArgumentNullException.ThrowIfNull(layers);
        var documents = new byte[layers.Count][];
        for (var i = 0; i < documents.Length; i++)
            documents[i] = (layers[i] ?? throw new ArgumentNullException(nameof(layers))).ToJsonBytes();
        return ApplyDocuments(Array.ConvertAll(documents, document => (ReadOnlyMemory<byte>)document), options, cancellationToken);
    }

    /// <summary>Applies edit list v1 documents as given (canonical or not).</summary>
    public IfcEditedModel ApplyJson(IReadOnlyList<ReadOnlyMemory<byte>> layers, IfcApplyOptions? options = null, CancellationToken cancellationToken = default)
    {
        ArgumentNullException.ThrowIfNull(layers);
        return ApplyDocuments([.. layers], options, cancellationToken);
    }

    /// <summary>Test probe on the calling thread: (true, 0) just before native apply_edit_list, and
    /// (false, status) just after it returns.</summary>
    [ThreadStatic] internal static Action<bool, uint>? ApplyEditListProbe;

    private unsafe IfcEditedModel ApplyDocuments(IReadOnlyList<ReadOnlyMemory<byte>> layers, IfcApplyOptions? options, CancellationToken cancellationToken)
    {
        var seed = options?.Seed;
        if (seed is not null && seed.Length != 16) throw new ArgumentException("A GlobalId seed is 16 bytes.", nameof(options));
        var shared = Core;
        if (!shared.TryAcquire()) throw new ObjectDisposedException(nameof(IfcEditBase));
        EditModelHandle? overlay = null;
        var pins = new System.Buffers.MemoryHandle[layers.Count];
        try
        {
            using var cancellation = new EditCancellation(cancellationToken);
            overlay = shared.OpenOverlay(cancellation.Pointer, options?.MemoryCapBytes ?? 0, cancellationToken);
            var spans = new NativeSpan[layers.Count];
            for (var i = 0; i < spans.Length; i++)
            {
                pins[i] = layers[i].Pin();
                spans[i] = new NativeSpan { Pointer = (nint)pins[i].Pointer, Length = (ulong)layers[i].Length };
            }
            var list = new EditListOptions
            {
                AbiVersion = 1, DescriptorSize = (uint)sizeof(EditListOptions),
                Flags = (options?.SkipRefused == true ? EditNative.ListSkipRefused : 0) | (seed is null ? 0 : EditNative.ListSeed),
                Cancellation = cancellation.Pointer,
            };
            if (seed is not null) for (var i = 0; i < 16; i++) list.Seed[i] = seed[i];
            IfcApplyReport report;
            using (var lease = new HandleLease(overlay))
            fixed (NativeSpan* input = spans)
            {
                ApplyEditListProbe?.Invoke(true, 0);
                var status = EditNative.ApplyEditList(overlay, input, (ulong)spans.Length, &list, out var result, out var error);
                ApplyEditListProbe?.Invoke(false, status);
                using var owned = new EditResult(result);
                if (status == (uint)IfcEditErrorCode.EditListRefused && result != 0)
                {
                    // The report carries the refusal; release the error first so a failed report read cannot leak it.
                    if (error != 0) EditNative.ErrorRelease(error);
                    throw new IfcEditListRefusedException(new IfcApplyReport(result));
                }
                EditNative.Check(status, error, cancellationToken);
                report = new IfcApplyReport(result);
            }
            var edited = new IfcEditedModel(shared, overlay, report);
            overlay = null;
            return edited;
        }
        catch
        {
            overlay?.Dispose();
            shared.Release();
            throw;
        }
        finally
        {
            foreach (var pin in pins) pin.Dispose();
        }
    }

    /// <summary>Closes this base's views and comparisons. The shared store stays alive for its edited models.</summary>
    /// <remarks>Waits until comparisons have released their pins on this owner and their peers.
    /// An interrupted wait finishes draining the leases before rethrowing <see cref="ThreadInterruptedException"/>.</remarks>
    /// <exception cref="IfcCompareException">Called synchronously from a Compare admission callback.
    /// The code is <see cref="IfcEditErrorCode.InvalidState"/>.</exception>
    public void Dispose()
    {
        EditNative.CheckCloseAllowed();
        var interrupt = new CloseInterrupt();
        bool releaseCore;
        EditModelHandle? owner;
        interrupt.Enter(viewGate);
        try
        {
            releaseCore = Interlocked.Exchange(ref disposed, 1) == 0;
            owner = viewOwner;
        }
        finally { Monitor.Exit(viewGate); }
        try { owner?.CloseOwner(ref interrupt); }
        finally { if (releaseCore) core.Release(ref interrupt); }
        interrupt.Rethrow();
    }
}
