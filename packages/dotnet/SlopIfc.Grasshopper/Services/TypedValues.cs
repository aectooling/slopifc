using System.Globalization;
using System.Text.Json;
using Grasshopper.Kernel.Types;

namespace SlopIfc.Grasshopper.Services;

public static class TypedValues
{
    public static IGH_Goo Integer(long value) => value is >= int.MinValue and <= int.MaxValue
        ? new GH_Integer((int)value) : new GH_String(value.ToString(CultureInfo.InvariantCulture));

    /// <summary>Grasshopper data for an authored semantic value; null for absent, $, * and UNKNOWN.</summary>
    public static IGH_Goo? FromValue(IfcSemanticValue? value) => value is { } v ? FromValue(v) : null;

    private static IGH_Goo? FromValue(IfcSemanticValue value) => value.Kind switch
    {
        IfcSemanticValueKind.Omitted or IfcSemanticValueKind.Derived => null,
        IfcSemanticValueKind.Typed => value.Count == 1 ? FromValue(value.Item(0)) : new GH_String(Describe(value)),
        IfcSemanticValueKind.List => new GH_String(Describe(value)),
        IfcSemanticValueKind.Integer => Integer(value.Integer),
        IfcSemanticValueKind.Real => new GH_Number(value.Real),
        IfcSemanticValueKind.Enumeration => Logical(value.Text),
        IfcSemanticValueKind.String => new GH_String(value.Text),
        IfcSemanticValueKind.InvalidUtf8String => new GH_String("Invalid UTF-8: " + Hex(value.Bytes)),
        IfcSemanticValueKind.Reference => new GH_String("#" + value.ReferenceId.ToString(CultureInfo.InvariantCulture)),
        // The tagged JSON spelling of a binary value, as earlier releases showed it.
        _ => new GH_String($"{{\"kind\":\"binary\",\"bytes_hex\":\"{Hex(value.Bytes)}\",\"bit_length\":\"{value.BitLength.ToString(CultureInfo.InvariantCulture)}\"}}"),
    };

    private static string Describe(IfcSemanticValue value, int depth = 0)
    {
        if (depth >= 16) return "… (depth limit)";
        if (value.Kind is IfcSemanticValueKind.List or IfcSemanticValueKind.Typed)
        {
            var count = value.Count;
            var parts = new string[Math.Min(count, 32)];
            for (var i = 0; i < parts.Length; i++) parts[i] = Describe(value.Item(i), depth + 1);
            var text = string.Join(", ", parts);
            if (count > 32) text += ", … (" + count + " items)";
            return (value.Kind == IfcSemanticValueKind.Typed ? value.Name : "list") + "(" + text + ")";
        }
        var result = FromValue(value)?.ToString() ?? "null";
        return result.Length > 2048 ? result[..2047] + "…" : result;
    }

    /// <summary>The scalar text of a value (reals round-trip, invariant);
    /// empty for absent, $, *, aggregates, wrappers, binary and invalid UTF-8.</summary>
    internal static string ScalarText(IfcSemanticValue? value) => value is not { } v ? string.Empty : v.Kind switch
    {
        IfcSemanticValueKind.Integer => v.Integer.ToString(CultureInfo.InvariantCulture),
        IfcSemanticValueKind.Real => v.Real.ToString("R", CultureInfo.InvariantCulture),
        IfcSemanticValueKind.String or IfcSemanticValueKind.Enumeration => v.Text,
        IfcSemanticValueKind.Reference => v.ReferenceId.ToString(CultureInfo.InvariantCulture),
        _ => string.Empty,
    };

    /// <summary>Whether the value's tagged JSON spelling mentions .U. (an UNKNOWN logical).</summary>
    internal static bool MentionsUnknown(IfcSemanticValue value)
    {
        switch (value.Kind)
        {
            case IfcSemanticValueKind.String: case IfcSemanticValueKind.Enumeration:
                return value.Text.Contains(".U.", StringComparison.OrdinalIgnoreCase);
            case IfcSemanticValueKind.List: case IfcSemanticValueKind.Typed:
                if (value.Name.Contains(".U.", StringComparison.OrdinalIgnoreCase)) return true;
                for (var i = 0; i < value.Count; i++) if (MentionsUnknown(value.Item(i))) return true;
                return false;
            default: return false;
        }
    }

    private static string Hex(ReadOnlySpan<byte> bytes) => Convert.ToHexString(bytes).ToLowerInvariant();

    internal static IGH_Goo? Logical(string text) => text.Trim('.').ToUpperInvariant() switch
    {
        "T" or "TRUE" => new GH_Boolean(true),
        "F" or "FALSE" => new GH_Boolean(false),
        "U" or "UNKNOWN" => null,
        _ => new GH_String(text.Trim('.')),
    };

    internal static string Text(JsonElement node, string key) => node.ValueKind == JsonValueKind.Object &&
        node.TryGetProperty(key, out var value) && value.ValueKind != JsonValueKind.Null ? value.ToString() : string.Empty;

    internal static bool Same(IGH_Goo? a, IGH_Goo? b) => a?.GetType() == b?.GetType() && a?.ToString() == b?.ToString();
}
