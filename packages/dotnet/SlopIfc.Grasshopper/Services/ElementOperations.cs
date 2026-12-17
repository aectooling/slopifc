using System.Globalization;
using System.Text.RegularExpressions;
using Grasshopper.Kernel.Types;
using SlopIfc.Grasshopper.Types;

namespace SlopIfc.Grasshopper.Services;

public sealed record ElementGroups(ElementGoo[][] Groups, string[] Labels, int Problems);
public sealed record ElementMask(bool[] Mask, int Problems);

public sealed class ElementCondition
{
    public static readonly string[] Choices = ["=", "≠", "contains", ">", "≥", "<", "≤", "between", "exists", "missing"];
    public string Operator { get; }
    private readonly object? lower, upper;
    private ElementCondition(string operation, object? lower, object? upper) { Operator = operation; this.lower = lower; this.upper = upper; }
    public static ElementCondition Parse(string expression, IGH_Goo? value = null)
    {
        var match = Regex.Match(expression.Trim(), @"^(between|contains|exists|missing|>=|<=|!=|<>|=|≠|≥|≤|>|<)(?:\s*(.*))$", RegexOptions.IgnoreCase);
        if (!match.Success) throw new ArgumentException("Choose a condition: " + string.Join(", ", Choices));
        var operation = match.Groups[1].Value.ToLowerInvariant() switch { ">=" => "≥", "<=" => "≤", "!=" or "<>" => "≠", var op => op };
        var inline = match.Groups[2].Value.Trim();
        var operand = inline.Length > 0 ? inline : Unwrap(value);
        if (operation is "exists" or "missing") return new(operation, null, null);
        if (operation == "between")
        {
            var bounds = Regex.Split(operand?.ToString()?.Trim() ?? "", @"[\s,;]+");
            if (bounds.Length != 2 || !Number(bounds[0], out var a) || !Number(bounds[1], out var b) || a > b)
                throw new ArgumentException("between needs two finite numbers in ascending order, e.g. between 2 4 (inclusive).");
            return new(operation, a, b);
        }
        if (operand is null) throw new ArgumentException("Provide a comparison Value, or include it in Condition.");
        return new(operation, operand, null);
    }
    public bool Matches(IGH_Goo? value)
    {
        var actual = Unwrap(value);
        // Missing/UNKNOWN/conflicting values only match missing, including for ≠ and exists.
        if (actual is null) return Operator == "missing";
        if (Operator == "missing") return false;
        if (Operator == "exists") return true;
        if (actual is double number)
        {
            if (!double.IsFinite(number) || !Number(lower, out var other)) return false;
            return Operator switch { "=" => number == other, "≠" => number != other, ">" => number > other, "≥" => number >= other,
                "<" => number < other, "≤" => number <= other, "between" => number >= other && number <= (double)upper!, _ => false };
        }
        if (actual is bool boolean)
        {
            var valid = lower is bool || lower is string s && bool.TryParse(s, out _);
            if (!valid) return false;
            var other = lower is bool b ? b : bool.Parse((string)lower!);
            return Operator switch { "=" => boolean == other, "≠" => boolean != other, _ => false };
        }
        if (actual is string text && lower is string expected)
            return Operator switch { "=" => text.Equals(expected, StringComparison.OrdinalIgnoreCase),
                "≠" => !text.Equals(expected, StringComparison.OrdinalIgnoreCase), "contains" => text.Contains(expected, StringComparison.OrdinalIgnoreCase), _ => false };
        return false;
    }
    internal static object? Unwrap(IGH_Goo? value) => value switch
    {
        GH_Number n => n.Value, GH_Integer n => (double)n.Value, GH_Boolean b => b.Value,
        GH_String s => s.Value, ElementGoo e => e.Value.Name,
        GH_ObjectWrapper w when w.Value is IGH_Goo goo => Unwrap(goo),
        GH_ObjectWrapper w => w.Value switch { double n => n, int n => (double)n, bool b => b, string s => s, _ => null },
        _ => null,
    };
    private static bool Number(object? value, out double number)
    {
        if (value is double n) { number = n; return double.IsFinite(n); }
        number = 0;
        return value is string s && double.TryParse(s, NumberStyles.Float, CultureInfo.InvariantCulture, out number) && double.IsFinite(number);
    }
}

public static class ElementOperations
{
    private static ResolvedValue[] Values(ElementGoo[] elements, string key, CancellationToken token, Action<string>? report)
    {
        EntityInputs.Validate(elements); token.ThrowIfCancellationRequested();
        var result = new ResolvedValue[elements.Length];
        foreach (var session in elements.Select((e, i) => (e, i)).GroupBy(p => p.e.Value.Session))
        {
            var rows = session.ToArray();
            var values = session.Key.ResolveKeys(rows.Select(p => p.e.Value.ExpressId).ToArray(), [key], true, token, report)[0];
            for (var i = 0; i < rows.Length; i++) { token.ThrowIfCancellationRequested(); result[rows[i].i] = values[i]; }
        }
        return result;
    }
    public static ElementMask Filter(ElementGoo[] elements, string key, ElementCondition condition, CancellationToken token = default, Action<string>? report = null)
    {
        var values = Values(elements, key, token, report);
        var mask = new bool[elements.Length];
        for (var i = 0; i < mask.Length; i++) { token.ThrowIfCancellationRequested(); mask[i] = condition.Matches(values[i].Value); }
        return new(mask, values.Count(v => v.Problem));
    }
    public static ElementGroups Group(ElementGoo[] elements, string key, CancellationToken token = default, Action<string>? report = null)
    {
        var values = Values(elements, key, token, report);
        // Scalar types remain distinct; references use model session + Express ID,
        // independently of their display names (including unnamed references).
        var groups = new Dictionary<GroupKey, (string Label, List<ElementGoo> Elements)>(new GroupKeyComparer());
        for (var i = 0; i < elements.Length; i++)
        {
            token.ThrowIfCancellationRequested();
            var goo = values[i].Value;
            while (goo is GH_ObjectWrapper { Value: IGH_Goo wrapped }) goo = wrapped;
            var reference = goo as ElementGoo;
            var value = ElementCondition.Unwrap(goo);
            var label = value is double n ? n.ToString("R", CultureInfo.InvariantCulture) : value?.ToString() ?? "(none)";
            var identity = reference is not null
                ? new GroupKey(typeof(ElementGoo), "", reference.Value.Session, reference.Value.ExpressId)
                : new GroupKey(value?.GetType(), value is null ? "" : label, null, 0);
            if (!groups.TryGetValue(identity, out var group)) groups[identity] = group = (label, []);
            group.Elements.Add(elements[i]);
        }
        var duplicateLabels = groups.Values.GroupBy(g => g.Label, StringComparer.OrdinalIgnoreCase)
            .Where(g => g.Count() > 1).Select(g => g.Key).ToHashSet(StringComparer.OrdinalIgnoreCase);
        var ordered = groups.Select(g => (g.Key, g.Value.Elements, Label:
                g.Key.Session is not null && duplicateLabels.Contains(g.Value.Label) ? $"{g.Value.Label} #{g.Key.Id}" : g.Value.Label))
            .OrderBy(g => g.Key.Type is null ? 1 : 0).ThenBy(g => g.Label, NaturalTextComparer.Instance)
            .ThenBy(g => g.Key.Type?.FullName, StringComparer.Ordinal).ThenBy(g => g.Key.Id).ToArray();
        return new(ordered.Select(g => g.Elements.ToArray()).ToArray(), ordered.Select(g => g.Label).ToArray(), values.Count(v => v.Problem));
    }
    private readonly record struct GroupKey(Type? Type, string Scalar, ModelSession? Session, ulong Id);
    private sealed class GroupKeyComparer : IEqualityComparer<GroupKey>
    {
        public bool Equals(GroupKey a, GroupKey b) => a.Type == b.Type && ReferenceEquals(a.Session, b.Session) && a.Id == b.Id &&
            StringComparer.OrdinalIgnoreCase.Equals(a.Scalar, b.Scalar);
        public int GetHashCode(GroupKey value) => HashCode.Combine(value.Type, value.Session, value.Id, StringComparer.OrdinalIgnoreCase.GetHashCode(value.Scalar));
    }
}

internal sealed class NaturalTextComparer : IComparer<string>
{
    internal static NaturalTextComparer Instance { get; } = new();
    public int Compare(string? a, string? b)
    {
        a ??= ""; b ??= "";
        var i = 0; var j = 0;
        while (i < a.Length && j < b.Length)
        {
            if (char.IsAsciiDigit(a[i]) && char.IsAsciiDigit(b[j]))
            {
                var startA = i; var startB = j;
                while (i < a.Length && char.IsAsciiDigit(a[i])) i++;
                while (j < b.Length && char.IsAsciiDigit(b[j])) j++;
                var aa = a.AsSpan(startA, i - startA).TrimStart('0'); var bb = b.AsSpan(startB, j - startB).TrimStart('0');
                var numeric = aa.Length.CompareTo(bb.Length);
                if (numeric == 0) numeric = aa.SequenceCompareTo(bb);
                if (numeric != 0) return numeric;
            }
            else
            {
                var comparison = char.ToUpperInvariant(a[i++]).CompareTo(char.ToUpperInvariant(b[j++]));
                if (comparison != 0) return comparison;
            }
        }
        var length = (a.Length - i).CompareTo(b.Length - j);
        return length != 0 ? length : StringComparer.OrdinalIgnoreCase.Compare(a, b);
    }
}
