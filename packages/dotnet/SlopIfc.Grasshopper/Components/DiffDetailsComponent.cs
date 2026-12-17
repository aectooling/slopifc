using System.Globalization;
using System.Text.Json;
using System.Windows.Forms;
using GH_IO.Serialization;
using Grasshopper.Kernel;
using Grasshopper.Kernel.Data;
using Grasshopper.Kernel.Types;
using SlopIfc.Grasshopper.Services;
using SlopIfc.Grasshopper.Types;

namespace SlopIfc.Grasshopper.Components;

/// <summary>One detail row of a comparison. Field is M7's key, or null where M7 marks the field non-editable;
/// Path still names it for the Fields filter. Before and After are display text, not edit-ready values.</summary>
public sealed record DiffRow(ElementGoo? Element, string Category, string? Field, string Path, string? Before, string? After, string Method);

/// <summary>Detail rows in branches: one per product (in product order), then one per product-less root.</summary>
public sealed record DiffDetails(IReadOnlyList<IReadOnlyList<DiffRow>> Branches, ulong Rows, bool Truncated, int NotInComparison, int NotEditable);

/// <summary>Reads a comparison's detail rows through M7's pages (500 rows each) on a worker (section 4, Diff
/// Details). The Elements filter uses M7's product key; Fields filter rows by key, with wildcards.</summary>
public sealed class DiffDetailsComponent : AsyncComponent<DiffDetails>
{
    // Section 4: 10,000 rows by default, with a menu to raise it.
    internal static readonly int[] Limits = [10_000, 1_000_000];
    private int limit = Limits[0];
    public DiffDetailsComponent() : base("Diff Details", "IFC Diff Details",
        "The rows of an IFC Diff: one branch per element, then one branch per changed set or relationship that belongs to no element. Before and After are display text; they are not fed back to Set Property.", ModelGroup) { }
    public override Guid ComponentGuid => new("9d4f2c86-1b7e-4a35-b0c9-e83f5a61d27c");

    protected override void RegisterInputParams(GH_InputParamManager p)
    {
        p.AddParameter(new ComparisonParameter(), "Comparison", "Comparison", "A comparison from IFC Diff.", GH_ParamAccess.tree);
        p.AddParameter(new ElementParameter(), "Elements", "Elements", "Optional. Only these elements' rows, from either side. Rows that belong to no element are then left out.", GH_ParamAccess.tree);
        p.AddTextParameter("Fields", "Fields", "Optional. Field keys or wildcards, as in IFC Bake's Properties: Name, Pset_WallCommon.FireRating, Pset_*.*, FireRating.", GH_ParamAccess.tree);
        p[1].Optional = true;
        p[2].Optional = true;
    }

    protected override void RegisterOutputParams(GH_OutputParamManager p)
    {
        p.AddParameter(new ElementParameter(), "Elements", "Elements", "The element of each row: After's, or Before's for a removed element. Null for rows that belong to no element.", GH_ParamAccess.tree);
        p.AddTextParameter("Category", "Category", "M7's category: entity, relationship, property, representation, placement, provenance or unresolved.", GH_ParamAccess.tree);
        p.AddTextParameter("Field", "Field", "The stable field key: an attribute name or Pset.Property, which Set Property can take with your own value. Null where M7 marks the field non-editable, which includes every relationship role (Type, Storey, Material, Aggregate). Rows that belong to no element give the attribute name, or added or removed.", GH_ParamAccess.tree);
        p.AddGenericParameter("Before", "Before", "The Before value as display text (M7's value, or its STEP text for lists, references and binary; … when cut). Not an edit-ready value. Null when absent.", GH_ParamAccess.tree);
        p.AddGenericParameter("After", "After", "The After value as display text, as Before. Null when absent.", GH_ParamAccess.tree);
        p.AddTextParameter("Method", "Method", "How the row was matched: global_id, owner_path or unpaired.", GH_ParamAccess.tree);
    }

    private readonly record struct RequestKey(ModelComparison Comparison, EntityInputKey Elements, bool Filtered, string Fields, int Limit);

    protected override void Solve(IGH_DataAccess data)
    {
        var goo = Single<ComparisonGoo>(data, 0);
        if (!goo.IsValid) throw new InvalidOperationException(goo.IsValidWhyNot);
        var comparison = goo.Value;
        var filter = Items<ElementGoo>(data, 1).Where(e => e?.Value is not null).Select(e => e.Value).ToArray();
        var fields = string.Join("\n", Items<GH_String>(data, 2).Where(s => s is not null).Select(s => s.Value));
        var selection = fields.Trim().Length == 0 ? null : new BakePropertySelection(fields);
        var hasFilter = Params.Input[1].SourceCount > 0 || filter.Length > 0;
        var request = new RequestKey(comparison, new EntityInputKey(filter), hasFilter, fields, limit);
        Compute(request, token => Read(comparison, hasFilter ? filter : null, selection, request.Limit, token), outcome => Publish(data, outcome));
    }

    internal static DiffDetails Read(ModelComparison comparison, ElementReference[]? filter, BakePropertySelection? fields, int limit, CancellationToken token)
    {
        var branches = new List<IReadOnlyList<DiffRow>>();
        ulong rows = 0;
        var truncated = false;
        int notIn = 0, notEditable = 0;
        IEnumerable<DiffProduct> products = comparison.Products;
        if (filter is not null)
        {
            var byKey = comparison.Products.ToDictionary(p => p.Key);
            var chosen = new List<DiffProduct>();
            var seen = new HashSet<long>();
            foreach (var element in filter)
            {
                if (comparison.ProductKey(element) is not { } key) { notIn++; continue; }
                if (seen.Add(key)) chosen.Add(byKey[key]);
            }
            products = chosen;
        }
        // The Fields filter and the limit come before a row is built. Truncated only when a row beyond the limit exists.
        DiffRow? Take(JsonElement entry, ElementGoo? element)
        {
            var path = Path(entry);
            if (fields is not null && !Matches(fields, path)) return null;
            if (rows >= (ulong)limit) { truncated = true; return null; }
            rows++;
            var row = Row(entry, element, path);
            if (row.Field is null) notEditable++;
            return row;
        }
        foreach (var product in products)
        {
            var branch = new List<DiffRow>();
            foreach (var entry in comparison.Pages(IfcComparePageKind.Entries, new() { Product = product.Key }, token))
            {
                if (Take(entry, product.Element) is { } row) branch.Add(row);
                if (truncated) break;
            }
            // A branch the limit cut keeps the rows it has.
            if (!truncated || branch.Count > 0) branches.Add(branch);
            if (truncated) break;
        }
        if (filter is null && !truncated)
        {
            // One branch per product-less root, keyed by GlobalId or owner path, in M7's order (E6 decision 2),
            // from the rows the comparison read once.
            var roots = new Dictionary<string, List<DiffRow>>(StringComparer.Ordinal);
            var order = new List<string>();
            foreach (var entry in comparison.ProductlessRows)
            {
                token.ThrowIfCancellationRequested();
                if (Take(entry, null) is not { } row)
                {
                    if (truncated) break;
                    continue;
                }
                var key = entry.TryGetProperty("key", out var k) && k.ValueKind == JsonValueKind.String ? k.GetString()! : row.Path;
                if (!roots.TryGetValue(key, out var list)) { roots.Add(key, list = []); order.Add(key); }
                list.Add(row);
            }
            branches.AddRange(order.Select(k => (IReadOnlyList<DiffRow>)roots[k]));
        }
        return new(branches, rows, truncated, notIn, notEditable);
    }

    private static bool Matches(BakePropertySelection fields, string field)
    {
        var dot = field.IndexOf('.');
        return fields.Matches(field, dot > 0 ? field[(dot + 1)..] : field);
    }

    /// <summary>The row's field path: M7's key, its structured path, the attribute name, or the change kind.</summary>
    private static string Path(JsonElement entry)
    {
        if (entry.TryGetProperty("field", out var f) && f.ValueKind == JsonValueKind.Object)
        {
            if (f.TryGetProperty("key", out var key) && key.ValueKind == JsonValueKind.String) return key.GetString()!;
            var set = f.TryGetProperty("set", out var s) && s.ValueKind == JsonValueKind.String ? s.GetString() + "." : "";
            return set + (f.TryGetProperty("path", out var p) && p.ValueKind == JsonValueKind.Array
                ? string.Join(".", p.EnumerateArray().Select(x => x.ValueKind == JsonValueKind.String ? x.GetString() : x.ToString())) : "");
        }
        if (entry.TryGetProperty("attribute", out var attribute) && attribute.ValueKind == JsonValueKind.Object)
            return attribute.GetProperty("name").GetString()!;
        return entry.GetProperty("kind").GetString()!;
    }

    internal static DiffRow Row(JsonElement entry, ElementGoo? element, string path)
    {
        // Field follows M7's editable flag: a field M7 marks non-editable has no key (rule 1).
        var editable = !entry.TryGetProperty("field", out var f) || f.ValueKind != JsonValueKind.Object ||
            f.TryGetProperty("editable", out var e) && e.ValueKind == JsonValueKind.True;
        return new(element, entry.GetProperty("category").GetString()!, editable ? path : null, path,
            Display(entry, "before"), Display(entry, "after"), entry.GetProperty("method").GetString()!);
    }

    /// <summary>M7's own value as display text: the decoded value, else its STEP text (lists, references, binary),
    /// with … when M7 cut it to its preview. Null when absent.</summary>
    private static string? Display(JsonElement entry, string side)
    {
        if (!entry.TryGetProperty(side, out var value) || value.ValueKind != JsonValueKind.Object) return null;
        if (value.GetProperty("kind").GetString() is "omitted" or "derived") return null;
        var text = value.TryGetProperty("value", out var v) && v.ValueKind == JsonValueKind.String ? v.GetString()
            : value.TryGetProperty("step", out var step) && step.ValueKind == JsonValueKind.String ? step.GetString() : null;
        return text is not null && value.TryGetProperty("truncated", out var t) && t.ValueKind == JsonValueKind.True ? text + "…" : text;
    }

    private void Publish(IGH_DataAccess data, DiffDetails details)
    {
        var elements = new GH_Structure<ElementGoo>();
        var categories = new GH_Structure<GH_String>();
        var fields = new GH_Structure<GH_String>();
        var befores = new GH_Structure<IGH_Goo>();
        var afters = new GH_Structure<IGH_Goo>();
        var methods = new GH_Structure<GH_String>();
        for (var i = 0; i < details.Branches.Count; i++)
        {
            var path = new GH_Path(i);
            elements.EnsurePath(path); categories.EnsurePath(path); fields.EnsurePath(path);
            befores.EnsurePath(path); afters.EnsurePath(path); methods.EnsurePath(path);
            foreach (var row in details.Branches[i])
            {
                elements.Append((ElementGoo)row.Element?.Duplicate()!, path); // A null row element is a null item.
                categories.Append(new GH_String(row.Category), path);
                fields.Append(row.Field is null ? null! : new GH_String(row.Field), path);
                befores.Append(row.Before is null ? null! : new GH_String(row.Before), path);
                afters.Append(row.After is null ? null! : new GH_String(row.After), path);
                methods.Append(new GH_String(row.Method), path);
            }
        }
        data.SetDataTree(0, elements); data.SetDataTree(1, categories); data.SetDataTree(2, fields);
        data.SetDataTree(3, befores); data.SetDataTree(4, afters); data.SetDataTree(5, methods);
        if (details.Truncated)
            AddRuntimeMessage(GH_RuntimeMessageLevel.Warning, $"Showing the first {limit:N0} rows. Raise the row limit in the menu, or filter by Elements or Fields.");
        if (details.NotInComparison > 0)
            AddRuntimeMessage(GH_RuntimeMessageLevel.Remark, $"{details.NotInComparison:N0} filter elements did not differ and have no rows.");
        if (details.NotEditable > 0)
            AddRuntimeMessage(GH_RuntimeMessageLevel.Remark, $"{details.NotEditable:N0} rows have a field M7 marks non-editable (relationship roles, nested, ambiguous or unsupported). Their Field is null.");
        Message = details.Rows.ToString("N0", CultureInfo.InvariantCulture) + " rows" + (details.Truncated ? " (truncated)" : "");
    }

    protected override void AppendAdditionalComponentMenuItems(ToolStripDropDown menu)
    {
        base.AppendAdditionalComponentMenuItems(menu);
        Menu_AppendSeparator(menu);
        var rows = Menu_AppendItem(menu, "Row limit");
        foreach (var value in Limits)
            Menu_AppendItem(rows.DropDown, value.ToString("N0", CultureInfo.InvariantCulture), (_, _) => SetLimit(value), true, limit == value);
    }

    internal void SetLimit(int value)
    {
        if (limit == value) return;
        RecordUndoEvent("Diff Details row limit");
        limit = value;
        ExpireSolution(true);
    }

    public override bool Write(GH_IWriter writer)
    {
        writer.SetInt32("RowLimit", limit);
        return base.Write(writer);
    }

    public override bool Read(GH_IReader reader)
    {
        var value = Limits[0];
        reader.TryGetInt32("RowLimit", ref value);
        limit = Limits.Contains(value) ? value : Limits[0];
        return base.Read(reader);
    }
}
