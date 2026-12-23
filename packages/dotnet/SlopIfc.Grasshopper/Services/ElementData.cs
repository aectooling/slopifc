using Grasshopper.Kernel.Types;
using SlopIfc.Grasshopper.Types;

namespace SlopIfc.Grasshopper.Services;

public sealed record ResolvedValue(IGH_Goo? Value, string Unit, bool Found, string Source, bool Conflict = false, bool Problem = false);

public sealed partial class ModelSession
{
    private readonly object rowsGate = new();
    private ElementRows? elementRows;
    private bool readFew;

    /// <summary>The rows of this model, read once. When the first request is for few elements, it reads only theirs
    /// and keeps nothing: that takes less than half the time, and an edited model often gets no other request.
    /// A read for an edit is no sign of more to come: with <paramref name="once"/> it does not count as a request.
    /// Do not call it inside <see cref="Read{T}"/>: it takes the session's cache lock for a moment after the long
    /// native read.</summary>
    private ElementRows Rows(ulong[] ids, CancellationToken token, Action<string>? report = null, bool once = false)
    {
        lock (rowsGate)
        {
            if (elementRows is { } known) return known;
            report?.Invoke("Reading properties");
            var few = ids.Length <= 1000 && (once || !readFew);
            var table = ReadShared((model, cancellation) => model.ReadProperties(few ? ids : null, cancellation), token);
            var rows = Read((model, cancellation) => new ElementRows(table, model, this, cancellation), token);
            if (!few) elementRows = rows;
            else if (!once) readFew = true;
            return rows;
        }
    }

    /// <summary>Caller-owned rows and Goo of each element.</summary>
    public IReadOnlyDictionary<ulong, ElementSemantics> QuerySemantics(ulong[] ids, bool includeType = true, CancellationToken token = default,
        Action<string>? report = null, bool once = false)
    {
        var rows = Rows(ids, token, report, once);
        var result = new Dictionary<ulong, ElementSemantics>(ids.Length);
        foreach (var id in ids)
        {
            token.ThrowIfCancellationRequested();
            if (!result.ContainsKey(id)) result.Add(id, rows.Read(id, includeType));
        }
        return result;
    }

    internal IReadOnlyDictionary<string, int> PropertyCoverage(ulong[] ids, bool includeType, CancellationToken token)
    {
        var rows = Rows(ids, token);
        var counts = new Dictionary<string, int>(StringComparer.OrdinalIgnoreCase);
        foreach (var id in ids)
        {
            token.ThrowIfCancellationRequested();
            foreach (var key in rows.Read(id, includeType).Rows.Select(r => r.QualifiedKey).Distinct(StringComparer.OrdinalIgnoreCase))
                counts[key] = counts.GetValueOrDefault(key) + 1;
        }
        return counts;
    }

    public ResolvedValue[] ResolveValues(ulong[] ids, string key, bool includeType = true, CancellationToken token = default) =>
        ResolveKeys(ids, [key], includeType, token)[0];

    public ResolvedValue[][] ResolveKeys(ulong[] ids, string[] keys, bool includeType = true, CancellationToken token = default,
        Action<string>? report = null)
    {
        var result = new ResolvedValue[keys.Length][];
        ElementRows? rows = null;
        for (var k = 0; k < keys.Length; k++)
        {
            var key = keys[k].Trim();
            if (key.Length == 0) throw new ArgumentException("Choose or wire at least one nonempty property key.");
            var property = new PropertyKey(key);
            var values = property.IsQualified || property.IsMaterial ? new ResolvedValue?[ids.Length] : ResolveAttributes(ids, key, token);
            if (values.Contains(null))
            {
                rows ??= Rows(ids, token, report);
                for (var i = 0; i < ids.Length; i++)
                {
                    token.ThrowIfCancellationRequested();
                    values[i] ??= ResolveProperty(rows.Read(ids[i], includeType, property), property);
                }
            }
            result[k] = values!;
        }
        return result;
    }

    /// <summary>The values of an attribute, Type, TypeName or Storey; null where <paramref name="key"/> can only be a property.</summary>
    private ResolvedValue?[] ResolveAttributes(ulong[] ids, string key, CancellationToken token) => Read((native, cancellation) =>
    {
        var result = new ResolvedValue?[ids.Length];
        for (var i = 0; i < ids.Length; i++)
        {
            cancellation.ThrowIfCancellationRequested();
            var entity = EntityInputs.Resolve(native, ids[i]);
            if (key.Equals("Type", StringComparison.OrdinalIgnoreCase)) result[i] = new(new GH_String(IfcTypeNames.Display(entity.TypeName)), "", true, "attribute: IFC type");
            else if (key.Equals("Storey", StringComparison.OrdinalIgnoreCase) || key.Equals("TypeName", StringComparison.OrdinalIgnoreCase))
            {
                var index = GetSpatialIndex(cancellation);
                var isStorey = key.Equals("Storey", StringComparison.OrdinalIgnoreCase);
                var target = isStorey ? index.ResolveStorey(ids[i], cancellation) : index.ResolveType(ids[i]);
                var goo = target.Id is { } id ? Capture(EntityInputs.Resolve(native, id)) : null;
                IGH_Goo? value = isStorey ? goo : goo is null || goo.Value.Name.Length == 0 ? null : new GH_String(goo.Value.Name);
                result[i] = new(value, "", value is not null, target.Source, Problem: target.Ambiguous);
            }
            else if (AttributeIndex(entity, key) is { } attribute)
            {
                var value = ReadValue(native, entity, [attribute], cancellation);
                result[i] = new(value, "", value is not null, "attribute: " + key);
            }
            else if (key.Equals("Name", StringComparison.OrdinalIgnoreCase) || key.Equals("Description", StringComparison.OrdinalIgnoreCase)
                || key.Equals("GlobalId", StringComparison.OrdinalIgnoreCase) || key.Equals("ObjectType", StringComparison.OrdinalIgnoreCase)
                || key.Equals("Tag", StringComparison.OrdinalIgnoreCase) || key.Equals("PredefinedType", StringComparison.OrdinalIgnoreCase))
                result[i] = new(null, "", false, "missing attribute: " + key);
        }
        return result;
    }, token);

    /// <param name="data">The rows that match <paramref name="key"/>.</param>
    private static ResolvedValue ResolveProperty(ElementSemantics data, PropertyKey key)
    {
        var matches = data.Rows;
        if (matches.Length == 0) return new(null, "", false, "missing; extraction: " + data.Status);
        if (matches.Length == 1) return new(matches[0].Value, matches[0].Unit, true, matches[0].Source);
        var candidates = matches.Select(r => r.QualifiedKey).Distinct(StringComparer.OrdinalIgnoreCase).ToArray();
        if (!key.IsMaterial && candidates.Length > 1) throw new ArgumentException($"Ambiguous key '{key.Text}': {string.Join(", ", candidates)}. Use a qualified key.");
        // The rows of the occurrence come first and win over those of its type.
        var own = matches.TakeWhile(r => r.Source.StartsWith("occurrence;", StringComparison.Ordinal)).Count();
        var selected = own > 0 ? matches[..own] : matches;
        var inherited = own > 0 ? matches[own..] : [];
        if (key.IsMaterial)
        {
            var names = string.Join("; ", selected.Select(r => r.Value?.ToString()).Distinct());
            var conflict = inherited.Any(t => !selected.Any(o => TypedValues.Same(o.Value, t.Value)));
            return new(new GH_String(names), "", true, string.Join(" | ", selected.Select(r => r.Source).Distinct()) + (conflict ? "; conflict with type material" : ""), conflict);
        }
        var first = selected[0];
        bool Differs(PropertyRow row) => !TypedValues.Same(first.Value, row.Value) || first.Unit != row.Unit;
        static string Describe(IEnumerable<PropertyRow> rows) => string.Join(" | ", rows.Select(r => (r.Value?.ToString() ?? "null") + " " + r.Unit + " (" + r.Source + ")"));
        if (selected.Any(Differs)) return new(null, "", true, $"Conflicting assignments for '{key.Text}': {Describe(selected)}", Problem: true);
        var differs = inherited.Any(Differs);
        return new(first.Value, first.Unit, true, first.Source + (differs ? "; conflict with type: " + Describe(inherited) : ""), differs);
    }

    internal IGH_Goo? ReadValue(ModelReader native, IfcEntityRef entity, ulong[] path, CancellationToken token, int depth = 0)
    {
        token.ThrowIfCancellationRequested();
        var value = entity.GetAttribute(path);
        return value.Kind switch
        {
            IfcValueKind.Integer => TypedValues.Integer(value.Integer),
            IfcValueKind.Real => new GH_Number(value.Real),
            IfcValueKind.String => new GH_String(value.Text),
            IfcValueKind.Enumeration => TypedValues.Logical(value.Text),
            IfcValueKind.Reference => Capture(EntityInputs.Resolve(native, value.ReferenceId)),
            IfcValueKind.Omitted or IfcValueKind.Derived => null,
            IfcValueKind.TypedWrapper when value.ChildCount == 1 && depth < 32 => ReadValue(native, entity, [..path, 0], token, depth + 1),
            _ => new GH_String(value.Text.Length > 0 ? value.Text : $"{value.Kind} ({value.ChildCount} items)"),
        };
    }
}
