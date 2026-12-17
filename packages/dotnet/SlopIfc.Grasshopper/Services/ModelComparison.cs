using System.Globalization;
using System.Text;
using System.Text.Json;
using Grasshopper.Kernel.Types;
using SlopIfc.Grasshopper.Types;

namespace SlopIfc.Grasshopper.Services;

/// <summary>IFC Diff's Status per product (section 4): M7's row status, or <see cref="Unpaired"/> when the row's
/// unresolved reasons are a duplicate or an invalid GlobalId (E6 decision 1).</summary>
public enum DiffStatus { Added, Removed, Changed, Unresolved, Unpaired }

/// <summary>One M7 product summary row with its elements. Removed and Before-only rows hold the Before element;
/// every other row holds the After element.</summary>
public sealed record DiffProduct(long Key, string Method, DiffStatus Status, ElementGoo? Before, ElementGoo? After,
    string[] Categories, string[] Unresolved, string Coverage)
{
    public ElementGoo? Element => Status == DiffStatus.Removed ? Before : After ?? Before;
    public string StatusText => Status.ToString().ToLowerInvariant();
}

/// <summary>An M7 compare result owned by one IFC Diff (the <c>IFC Comparison</c> type). It keeps the native
/// report, which pins one snapshot of each endpoint until it is disposed, so Diff Details can page detail rows by
/// product key. Product rows are copied at creation and outlive the report.</summary>
public sealed class ModelComparison : IDisposable
{
    internal static readonly string[] CategoryNames = ["attributes", "relationships", "properties", "representation", "placement", "provenance"];
    private static int live;
    /// <summary>Native reports currently held by comparisons (tests prove release on replace, close and removal).</summary>
    internal static int LiveReports => Volatile.Read(ref live);

    private readonly IfcComparison report;
    private readonly Dictionary<(ModelSession, ulong), long> keys = new();
    private int disposed;

    public ModelSession Before { get; }
    public ModelSession After { get; }
    public IReadOnlyList<DiffProduct> Products { get; }
    public JsonElement Summary { get; }
    public bool FastPathRan { get; }
    public ulong HashedBaseRows { get; }
    public IfcCompareMode Mode { get; }
    /// <summary>The native compare alone (M7's compare_views), for section 3.7's overhead budget.</summary>
    public double NativeMilliseconds { get; private set; }
    /// <summary>Detail entries attributed to no product (E6 decision 2), read once here and shared by Summary and
    /// Diff Details: entity and relationship rows, and others such as unresolved incomplete references or
    /// provenance.</summary>
    internal IReadOnlyList<JsonElement> ProductlessRows { get; }
    public int ProductlessEntity { get; }
    public int ProductlessRelationship { get; }
    public int ProductlessOther { get; }
    public ulong Entries { get; }
    public string[] PartialCategories { get; }
    public string Text { get; }
    public bool IsAlive => Volatile.Read(ref disposed) == 0 && Before.IsAlive && After.IsAlive;
    /// <summary>Semantic mode on two schema releases: M7 compares nothing and offers GlobalId-only mode.</summary>
    public bool SchemaMismatch => Summary.GetProperty("status").GetString() == "schema_mismatch";
    internal const string SchemaMismatchMessage = "Before and After use different IFC schema releases. Choose Mode → GlobalId only in the menu to compare which elements exist on each side.";

    private ModelComparison(IfcComparison report, ModelSession before, ModelSession after, IfcCompareMode mode, CancellationToken token)
    {
        this.report = report;
        Before = before;
        After = after;
        Mode = mode;
        Summary = report.Summary;
        FastPathRan = report.FastPathRan;
        HashedBaseRows = report.HashedBaseRows;

        var rows = new List<(long Key, string Method, string Status, ulong? From, ulong? To, string[] Categories, string[] Unresolved, string Coverage)>();
        foreach (var row in Pages(IfcComparePageKind.Products, new(), token))
        {
            static ulong? Id(JsonElement side) => side.ValueKind == JsonValueKind.Object ? ulong.Parse(side.GetProperty("id").GetString()!, CultureInfo.InvariantCulture) : null;
            rows.Add((row.GetProperty("key").GetInt64(), row.GetProperty("method").GetString()!, row.GetProperty("status").GetString()!,
                Id(row.GetProperty("from")), Id(row.GetProperty("to")), Strings(row.GetProperty("categories")),
                Strings(row.GetProperty("unresolved")), row.GetProperty("coverage").GetString()!));
        }
        var fromElements = Elements(before, rows.Select(r => r.From), token);
        var toElements = Elements(after, rows.Select(r => r.To), token);
        var products = new DiffProduct[rows.Count];
        for (var i = 0; i < rows.Count; i++)
        {
            var r = rows[i];
            products[i] = new(r.Key, r.Method, Status(r.Status, r.Unresolved), fromElements[i], toElements[i], r.Categories, r.Unresolved, r.Coverage);
            if (r.From is { } from) keys.TryAdd((before, from), r.Key);
            if (r.To is { } to) keys.TryAdd((after, to), r.Key);
        }
        Products = products;

        // Rows with no product come from the detail pages (M7's summary counts entries by category only), in one
        // pass whose rows Diff Details reuses.
        ulong entries = 0;
        var productless = new List<JsonElement>();
        foreach (var row in Pages(IfcComparePageKind.Entries, new(), token))
        {
            entries++;
            if (row.GetProperty("products").GetArrayLength() != 0) continue;
            // Parsed on its own, so the kept row does not keep its whole page alive (the page's rows are already a
            // clone, so row.Clone() would share that clone's document).
            using var own = JsonDocument.Parse(row.GetRawText());
            productless.Add(own.RootElement.Clone());
        }
        Entries = entries;
        ProductlessRows = productless;
        ProductlessEntity = productless.Count(r => r.GetProperty("category").GetString() == "entity");
        ProductlessRelationship = productless.Count(r => r.GetProperty("category").GetString() == "relationship");
        ProductlessOther = productless.Count - ProductlessEntity - ProductlessRelationship;
        var coverage = Summary.GetProperty("coverage");
        PartialCategories = CategoryNames.Where(c => coverage.GetProperty(c).GetProperty("state").GetString() is not ("complete" or "not_requested")).ToArray();
        Text = Describe();
    }

    /// <summary>Compares two models on the caller's worker. Each endpoint is pinned through M7's view handles only
    /// for the call; the returned report keeps its own pins.</summary>
    internal static ModelComparison Run(ModelSession before, ModelSession after, IfcCompareOptions options,
        CancellationToken token, Action<string>? progress = null)
    {
        IfcComparison? report = null;
        var native = 0.0;
        try
        {
            progress?.Invoke("Pinning views");
            // A model against itself pins one view: each view takes one of the owner's snapshot slots.
            using (var from = before.AcquireCompareView(token))
            {
                var to = ReferenceEquals(before, after) ? from : after.AcquireCompareView(token);
                try
                {
                    progress?.Invoke("Comparing");
                    var timer = System.Diagnostics.Stopwatch.StartNew();
                    report = IfcComparison.Compare(from, to, options, token);
                    native = timer.Elapsed.TotalMilliseconds;
                }
                finally { if (!ReferenceEquals(to, from)) to.Dispose(); }
            }
            Interlocked.Increment(ref live);
            try
            {
                progress?.Invoke("Reading products");
                return new ModelComparison(report, before, after, options.Mode, token) { NativeMilliseconds = native };
            }
            catch { Interlocked.Decrement(ref live); throw; }
        }
        catch (IfcEditException error) when (error.Code == IfcEditErrorCode.ResourceLimit && error.Message.Contains("PinCapacity", StringComparison.Ordinal))
        {
            report?.Dispose();
            throw new InvalidOperationException(PinCapacityMessage, error);
        }
        catch { report?.Dispose(); throw; }
    }

    internal const string PinCapacityMessage = "A model holds at most eight live comparisons. Remove or disable another IFC Diff that compares this model, then recompute.";

    /// <summary>The report-scoped product key of an element of either side, or null when the element is not a
    /// row of this comparison.</summary>
    public long? ProductKey(ElementReference element) =>
        keys.TryGetValue((element.Session, element.ExpressId), out var key) ? key : null;

    internal IEnumerable<JsonElement> Pages(IfcComparePageKind kind, IfcComparePageRequest request, CancellationToken token)
    {
        string? cursor = null;
        request = request with { Rows = 500 };
        do
        {
            token.ThrowIfCancellationRequested();
            IfcComparePage page;
            try { page = Page(kind, request, cursor); }
            catch (IfcCompareException error) when (error.Code is IfcEditErrorCode.ClosedModel or IfcEditErrorCode.EndpointExpired)
            {
                throw new InvalidOperationException("A model of this comparison closed. Recompute IFC Diff.", error);
            }
            foreach (var row in page.Rows.EnumerateArray()) yield return row;
            cursor = page.NextCursor;
        } while (cursor is not null);
    }

    /// <summary>The content summary (execution details and process-local endpoint data omitted), which C1a's
    /// equivalence control compares between the fast and the full path.</summary>
    internal ReadOnlyMemory<byte> ContentSummaryBytes => report.ContentSummaryBytes;

    private IfcComparePage Page(IfcComparePageKind kind, IfcComparePageRequest request, string? cursor)
    {
        ObjectDisposedException.ThrowIf(Volatile.Read(ref disposed) != 0, this);
        return report.GetPage(kind, request, cursor);
    }

    private static DiffStatus Status(string status, string[] unresolved)
    {
        if (unresolved.Any(r => r is "duplicate_guid" or "invalid_guid")) return DiffStatus.Unpaired;
        return status switch
        {
            "added" => DiffStatus.Added,
            "removed" => DiffStatus.Removed,
            "changed" => DiffStatus.Changed,
            _ => DiffStatus.Unresolved,
        };
    }

    private static string[] Strings(JsonElement array) => array.EnumerateArray().Select(e => e.GetString()!).ToArray();

    private static ElementGoo?[] Elements(ModelSession session, IEnumerable<ulong?> ids, CancellationToken token)
    {
        var all = ids.ToArray();
        var present = all.OfType<ulong>().Distinct().ToArray();
        var found = session.Elements(present, token);
        var byId = present.Zip(found).ToDictionary(p => p.First, p => p.Second);
        return all.Select(id => id is { } value ? byId[value] : null).ToArray();
    }

    public int Count(DiffStatus status) => Products.Count(p => p.Status == status);

    /// <summary>`41 changed · 3 added · 1 removed`, or the partial categories (section 4, IFC Diff message).</summary>
    public string Message => PartialCategories.Length > 0
        ? "partial: " + string.Join(", ", PartialCategories.Select(Singular)) + " coverage"
        : $"{Count(DiffStatus.Changed):N0} changed · {Count(DiffStatus.Added):N0} added · {Count(DiffStatus.Removed):N0} removed";

    private static string Singular(string category) => category switch
    {
        "attributes" => "attribute", "relationships" => "relationship", "properties" => "property", _ => category,
    };

    public override string ToString()
    {
        var coverage = PartialCategories.Length == 0 ? "coverage complete" : "coverage partial";
        return $"{Before.DisplayName} → {After.DisplayName} · {Count(DiffStatus.Changed):N0} changed · {coverage}";
    }


    private string Describe()
    {
        var text = new StringBuilder();
        static string N(long value) => value.ToString("N0", CultureInfo.InvariantCulture);
        text.Append("Before: ").Append(Before.DisplayName).Append(" · After: ").Append(After.DisplayName).Append('\n');
        text.Append("Mode: ").Append(Mode == IfcCompareMode.GuidOnly ? "GlobalId only" : "semantic")
            .Append(" · Status: ").Append(Summary.GetProperty("status").GetString()).Append('\n');
        text.Append("Path: ").Append(FastPathRan ? $"same-base fast path ({HashedBaseRows.ToString("N0", CultureInfo.InvariantCulture)} base rows hashed)" : "full comparison");
        var execution = Summary.GetProperty("execution");
        if (!FastPathRan && execution.TryGetProperty("fast_path_fallback", out var fallback) && fallback.ValueKind == JsonValueKind.String)
            text.Append(" · fast path not taken: ").Append(fallback.GetString()!.Replace('_', ' '));
        text.Append('\n');
        text.Append("Products: ").Append(N(Count(DiffStatus.Changed))).Append(" changed · ").Append(N(Count(DiffStatus.Added))).Append(" added · ")
            .Append(N(Count(DiffStatus.Removed))).Append(" removed · ").Append(N(Count(DiffStatus.Unresolved))).Append(" unresolved · ")
            .Append(N(Count(DiffStatus.Unpaired))).Append(" unpaired\n");
        text.Append("Rows without a product: ").Append(N(ProductlessEntity)).Append(" entity · ").Append(N(ProductlessRelationship)).Append(" relationship");
        if (ProductlessOther > 0) text.Append(" · ").Append(N(ProductlessOther)).Append(" other");
        text.Append('\n');
        var coverage = Summary.GetProperty("coverage");
        text.Append("Coverage:");
        foreach (var category in CategoryNames)
        {
            var entry = coverage.GetProperty(category);
            text.Append("\n  ").Append(category).Append(": ").Append(entry.GetProperty("state").GetString()!.Replace('_', ' '));
            if (entry.TryGetProperty("reason", out var reason) && reason.ValueKind == JsonValueKind.String)
                text.Append(" (").Append(reason.GetString()!.Replace('_', ' ')).Append(')');
            if (entry.TryGetProperty("unresolved", out var unresolved) && unresolved.GetInt64() > 0)
                text.Append(" · ").Append(N(unresolved.GetInt64())).Append(" unresolved");
        }
        var counts = Summary.GetProperty("counts");
        var invalid = counts.GetProperty("invalid");
        var unmatched = counts.GetProperty("unmatched");
        text.Append("\nGroups: duplicate_guid ").Append(N(counts.GetProperty("duplicate_groups").GetInt64()))
            .Append(" · invalid GlobalIds ").Append(N(invalid.GetProperty("from").GetInt64() + invalid.GetProperty("to").GetInt64()))
            .Append(" · unmatched_key ").Append(N(unmatched.GetProperty("from").GetInt64() + unmatched.GetProperty("to").GetInt64()))
            .Append(" · unit_mismatch ").Append(N(Summary.GetProperty("units").GetArrayLength()));
        return text.ToString();
    }

    public void Dispose()
    {
        if (Interlocked.Exchange(ref disposed, 1) != 0) return;
        report.Dispose();
        Interlocked.Decrement(ref live);
    }
}

public sealed partial class ModelSession
{
    /// <summary>Pins this model for M7 compare: the frozen edit base at revision zero for an opened file (the same
    /// base Apply uses, so a model against its own edits takes the same-base fast path), the overlay for an Apply
    /// result, or the current revision of a live edit model (section 3.6, Endpoints).</summary>
    internal IfcEditView AcquireCompareView(CancellationToken token)
    {
        lock (gate)
        {
            ObjectDisposedException.ThrowIf(!IsAlive, this);
            if (live is not null) return live.AcquireView(IfcViewSelector.Current);
            if (edited is not null) return edited.View;
        }
        var digest = GetSourceDigest(token);
        return source.EditBase.Get(digest, token).View;
    }
}
