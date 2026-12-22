using System.Globalization;
using System.Text.Json;
using Grasshopper.Kernel.Types;

namespace SlopIfc.Grasshopper.Services;

public static class TypedValues
{
    public static IGH_Goo Integer(long value) => value is >= int.MinValue and <= int.MaxValue
        ? new GH_Integer((int)value) : new GH_String(value.ToString(CultureInfo.InvariantCulture));

    /// <summary>Grasshopper data for an authored value; null for absent, $, * and UNKNOWN.</summary>
    internal static IGH_Goo? FromTable(IfcTable table, in IfcTableValue value) => value.Kind switch
    {
        IfcTableValueKind.Omitted or IfcTableValueKind.Derived or IfcTableValueKind.Missing => null,
        IfcTableValueKind.Typed when table.Items(value).Length == 1 => FromTable(table, table.Items(value)[0]),
        IfcTableValueKind.List or IfcTableValueKind.Typed => new GH_String(Items(table, value, 0)),
        IfcTableValueKind.Integer => Integer(value.Integer),
        IfcTableValueKind.Real => new GH_Number(value.Real),
        IfcTableValueKind.Enumeration => Logical(table.GetString(value.Text)),
        IfcTableValueKind.String => new GH_String(table.GetString(value.Text)),
        IfcTableValueKind.InvalidUtf8String => new GH_String("Invalid UTF-8: " + Hex(table.GetUtf8(value.Text))),
        IfcTableValueKind.Reference => new GH_String("#" + value.ReferenceId.ToString(CultureInfo.InvariantCulture)),
        // The tagged JSON spelling of a binary value, as earlier releases showed it.
        _ => new GH_String($"{{\"kind\":\"binary\",\"bytes_hex\":\"{Hex(table.GetUtf8(value.Text))}\",\"bit_length\":\"{value.BitLength.ToString(CultureInfo.InvariantCulture)}\"}}"),
    };

    private static string Items(IfcTable table, in IfcTableValue value, int depth)
    {
        var items = table.Items(value);
        var parts = new string[Math.Min(items.Length, 32)];
        for (var i = 0; i < parts.Length; i++) parts[i] = Describe(table, items[i], depth + 1);
        var text = string.Join(", ", parts) + (items.Length > 32 ? ", … (" + items.Length + " items)" : "");
        return (value.Kind == IfcTableValueKind.Typed ? table.GetSymbol(value.Measure) : "list") + "(" + text + ")";
    }
    private static string Describe(IfcTable table, in IfcTableValue value, int depth)
    {
        if (depth >= 16) return "… (depth limit)";
        // A measure around one plain value or list is held on the value.
        if (value.Measure != IfcTable.None && value.Kind != IfcTableValueKind.Typed)
            return table.GetSymbol(value.Measure) + "(" + (depth + 1 >= 16 ? "… (depth limit)" : Plain(table, value, depth + 1)) + ")";
        return Plain(table, value, depth);
    }
    private static string Plain(IfcTable table, in IfcTableValue value, int depth)
    {
        if (value.Kind is IfcTableValueKind.List or IfcTableValueKind.Typed) return Items(table, value, depth);
        var result = FromTable(table, value)?.ToString() ?? "null";
        return result.Length > 2048 ? result[..2047] + "…" : result;
    }

    /// <summary>Whether the value is the UNKNOWN logical .U.</summary>
    internal static bool IsUnknown(IfcTable table, in IfcTableValue value) =>
        value.Kind == IfcTableValueKind.Typed && table.Items(value).Length == 1 ? IsUnknown(table, table.Items(value)[0])
            : value.Kind == IfcTableValueKind.Enumeration && table.GetString(value.Text).Equals("U", StringComparison.OrdinalIgnoreCase);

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
