using System.Collections.Immutable;
using System.Globalization;

namespace SlopIfc.Grasshopper.Services;

/// <summary>The layers of an Apply chain, most upstream first, and the chain's seed (its most
/// upstream Apply's). Layers hold no handle; every Apply re-applies them to the frozen base.</summary>
public sealed record EditChain(ImmutableArray<IfcEditList> Layers, ImmutableArray<byte> Seed)
{
    public int EditCount => Layers.Sum(layer => layer.Count);
}

/// <summary>One Apply: the published model (null when fail mode refused an edit) and the report.</summary>
public sealed record ApplyResult(ModelSession? Model, IfcApplyReport Report, bool SeedIgnored);

/// <summary>The opened file's frozen edit base, shared by every Apply, IFC Diff and Write IFC of it.
/// A Full model attaches the base to its eager reader on first use (M5 hybrid attach): the base
/// indexes the bytes Open IFC already holds, so nothing is read from disk again and the source is
/// not held twice. A Data only model opens with its base.</summary>
internal sealed class EditBaseSlot : IDisposable
{
    private readonly object gate = new();
    private readonly IfcModel? eager;
    private IfcEditBase? opened;
    private bool disposed;
    /// <summary>Bases attached to an eager reader (host checks count them).</summary>
    internal static int Attaches;

    internal EditBaseSlot(IfcModel eager) => this.eager = eager;
    internal EditBaseSlot(IfcEditBase opened) => this.opened = opened;

    internal IfcEditBase Get(string digest, CancellationToken token)
    {
        lock (gate)
        {
            ObjectDisposedException.ThrowIf(disposed, this);
            if (opened is not null) return opened;
            var created = IfcEditBase.Attach(eager!, cancellationToken: token);
            Interlocked.Increment(ref Attaches);
            // The attached base hashes the reader's own opening bytes, which Open IFC hashed too.
            if (!Convert.ToHexString(created.GetSourceDigest()).Equals(digest, StringComparison.OrdinalIgnoreCase))
            {
                created.Dispose();
                throw new InvalidOperationException("The edit base does not reproduce the bytes Open IFC read. Reload Open IFC.");
            }
            return opened = created;
        }
    }

    public void Dispose()
    {
        lock (gate)
        {
            disposed = true;
            // Edited models keep the native base alive until they are disposed.
            opened?.Dispose();
            opened = null;
        }
    }
}

public sealed partial class ModelSession
{
    /// <summary>Null for an opened file. An Apply result records the layers that produced it.</summary>
    public EditChain? Chain { get; }
    public int EditCount => Chain?.EditCount ?? 0;
    internal IfcApplyReport? ApplyReport => Chain is null ? null : edited?.Report;

    private static IReadOnlySet<ulong> AffectedForCache(IfcApplyReport report) =>
        report.AffectedProducts.ToHashSet();

    /// <summary>Applies <paramref name="layer"/> downstream of this model's own layers to the frozen
    /// base of its file. The caller owns the returned model. A refusal in fail mode returns no model.</summary>
    public ApplyResult ApplyEdits(IfcEditList layer, ReadOnlySpan<byte> seed, bool skipRefused,
        CancellationToken token = default, Action<string>? report = null)
    {
        ArgumentNullException.ThrowIfNull(layer);
        if (seed.Length != 16) throw new ArgumentException("A GlobalId seed is 16 bytes.", nameof(seed));
        CancellationTokenSource linked;
        lock (gate)
        {
            ObjectDisposedException.ThrowIf(!IsAlive, this);
            linked = CancellationTokenSource.CreateLinkedTokenSource(token, lifetime.Token);
            source.Retain();
        }
        using (linked)
        {
            var released = false;
            try
            {
                var cancellation = linked.Token;
                var digest = GetSourceDigest(cancellation, report);
                report?.Invoke("Opening edit base");
                var editBase = source.EditBase.Get(digest, cancellation);
                var resolved = ResolveTemplateWrappers(layer, editBase.GetSourceDigest(), cancellation);
                var layers = (Chain?.Layers ?? []).Add(resolved);
                // A chain mints with its most upstream seed (section 3.4).
                var chainSeed = Chain?.Seed ?? [.. seed];
                var ignored = Chain is not null && !chainSeed.AsSpan().SequenceEqual(seed);
                report?.Invoke($"Applying {layers.Sum(l => l.Count).ToString("N0", CultureInfo.InvariantCulture)} edits");
                IfcEditedModel overlay;
                try
                {
                    overlay = editBase.Apply([.. layers], new() { Seed = [.. chainSeed], SkipRefused = skipRefused }, cancellation);
                }
                catch (IfcEditListRefusedException refused)
                {
                    CheckReplay(refused.Report, layers.Length);
                    return new(null, refused.Report, ignored);
                }
                try
                {
                    CheckReplay(overlay.Report, layers.Length);
                    report?.Invoke("Publishing edited model");
                    // The chain records each Apply's published outcome (section 3.3): its layer
                    // with template types resolved and, in skip mode, without its refused edits
                    // (its output equals that list). Replaying it from the base gives the same
                    // state before every later layer, so it never refuses again.
                    var last = layers.Length - 1;
                    var refusedIndices = overlay.Report.Outcomes
                        .Where(o => o.Layer == last && o.Outcome == IfcEditOutcomeKind.Refused).Select(o => o.Index).ToHashSet();
                    var kept = refusedIndices.Count == 0 ? layers
                        : layers.SetItem(last, new IfcEditList(layers[last].Edits.Where((_, i) => !refusedIndices.Contains(i))));
                    var session = new ModelSession(source, overlay, Path, sourceStamp, cancellation, report, chain: new(kept, chainSeed))
                        { sourceDigest = digest };
                    released = true; // The new session owns the retained source reference.
                    return new(session, overlay.Report, ignored);
                }
                catch { overlay.Dispose(); throw; }
            }
            finally { if (!released) source.Release(); }
        }
    }

    /// A recorded layer replays to its published outcome, so it can never be refused. A refusal in
    /// any layer but the last means the replay diverged from the published chain.
    internal static void CheckReplay(IfcApplyReport report, int layers)
    {
        if (report.Outcomes.Any(o => o.Layer < layers - 1 && o.Outcome == IfcEditOutcomeKind.Refused))
            throw new InvalidOperationException("Chain replay diverged: an upstream layer that published refused on replay.");
    }

    // Section 4, Set Property: a missing property takes the standard Pset template's wrapper. Only
    // Apply can tell missing from existing, and an existing property keeps its wrapper. valueType
    // applies to every cell an edit covers, so it is set only where that is one cell: an only-this
    // edit on a product. A shared edit covers every user of the set, each of which keeps the
    // wrapper it reads now (native rule), so it gets no template type.
    // Layers lower one at a time (section 3.3), so the native planner gives an untyped cell the
    // wrapper the state before its layer holds. Template inference reads that same state, the replay
    // origin: the base for an opened model, this model for an Apply result (exactly the replay of
    // its chain). An overlay attached with WithEdits or WithLiveEdits is not the origin: Apply
    // replays from the frozen base.
    private IfcEditList ResolveTemplateWrappers(IfcEditList layer, byte[] digest, CancellationToken token)
    {
        var edits = layer.Edits.ToArray();
        var candidates = new List<(int Index, IfcEdit Edit, string Type, ulong Id)>();
        for (var i = 0; i < layer.Count; i++)
        {
            var edit = layer.Edits[i];
            if (edit is not { Operation: IfcEditOperation.SetProperty, Scope: IfcEditScope.OnlyThis, ValueType: null,
                Value.Kind: not IfcEditValueKind.Typed and not IfcEditValueKind.Omitted }) continue;
            if (PsetTemplates.Wrapper(Schema, edit.PropertySet!, edit.Property!, edit.Value.Kind) is not { } type) continue;
            if (TargetId(edit.Target, digest, token) is { } id && IsProduct(id, token)) candidates.Add((i, edit, type, id));
        }
        if (candidates.Count == 0) return new IfcEditList(edits);
        var ids = candidates.Select(c => c.Id).Distinct().ToArray();
        var rows = ReplayOriginRows(ids, token);
        foreach (var (index, edit, type, id) in candidates)
        {
            var key = edit.PropertySet + "." + edit.Property;
            if (rows.TryGetValue(id, out var data) && data.Rows.Any(r => r.QualifiedKey.Equals(key, StringComparison.OrdinalIgnoreCase))) continue;
            edits[index] = edit with { ValueType = type };
        }
        return new IfcEditList(edits);
    }

    private IReadOnlyDictionary<ulong, ElementSemantics> ReplayOriginRows(ulong[] ids, CancellationToken token) =>
        Chain is not null
            ? ReadShared((_, cancellation) => properties.Query(ids, true, cancellation, null), token)
            : source.Properties.Query(ids, true, token, null);

    // Target identity reads the replay origin too (E4 review round 5): the oracle reopens the
    // previous stage's output and looks the target up there, so a row an upstream layer retired
    // no longer competes for its GlobalId.
    private bool IsProduct(ulong id, CancellationToken token)
    {
        if (Chain is not null) return Read((reader, _) => reader.Find(id)?.IsA("IfcProduct") == true, token);
        lock (gate) return source.Reader.Find(id)?.IsA("IfcProduct") == true;
    }

    /// The entity a Set Property target names for template inference: its `local` row when the
    /// digest matches, else the last row in STEP order that holds the GlobalId, as Find Element
    /// reports it, in the replay origin.
    private ulong? TargetId(IfcEditTarget target, byte[] digest, CancellationToken token)
    {
        if (target.Local is { } local && local.SourceDigest.AsSpan().SequenceEqual(digest)) return local.ExpressId;
        if (target.GlobalId is not { Length: 22 } guid) return null;
        ulong? last;
        lock (gate) last = source.Reader.FindByGuid(guid)?.ExpressId;
        // No base row holds the GlobalId: in a chain only a created set or relationship can,
        // which is never a product, so there is no template target either way.
        if (Chain is null || last is not { } id) return last;
        // A live row keeps its GlobalId and a live GlobalId is never minted again, so while the
        // base's last holder is live it is still the last holder. Only when an upstream layer
        // retired it does the lookup scan the replay origin.
        return Read((reader, _) => reader.Find(id) is not null ? id : reader.FindByGuid(guid)?.ExpressId, token);
    }


}
