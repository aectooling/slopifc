using System.Drawing;
using System.Globalization;
using Grasshopper.Kernel.Types;

namespace SlopIfc.Grasshopper.Services;

public enum PreviewColorBy { Type, Storey, Material, Values, Change }
/// <summary>How a mesh and its legend swatch draw: a solid fill, a solid fill with dark feature edges, the
/// transparent ghost, or its feature edges only, solid or dashed (Color by → Change).</summary>
public enum PreviewSwatch { Fill, Ghost, Outline, Dashed, EdgedFill }
public sealed record PreviewLegendEntry(string Label, Color Color, int Count, PreviewSwatch Swatch)
{
    public PreviewLegendEntry(string label, Color color, int count) : this(label, color, count, PreviewSwatch.Fill) { }
}

/// <summary>Pure solve-time palette/legend logic. Integers remain categorical; only real Numbers form a gradient.</summary>
public static class PreviewColors
{
    public static Color Category(string key)
    {
        var hash = 2166136261u;
        foreach (var c in key) hash = unchecked((hash ^ c) * 16777619);
        ReadOnlySpan<int> palette = [0x4E79A7, 0xF28E2B, 0xE15759, 0x76B7B2, 0x59A14F, 0xEDC948, 0xB07AA1, 0xFF9DA7, 0x9C755F, 0xBAB0AC, 0x6B8ECA, 0x88B47A];
        var rgb = palette[(int)(hash % (uint)palette.Length)];
        return Color.FromArgb(255, (rgb >> 16) & 255, (rgb >> 8) & 255, rgb & 255);
    }

    public static Color Gradient(double value, double min, double max)
    {
        // Halving avoids overflow for finite bounds spanning -double.MaxValue..MaxValue.
        var t = Fraction(value, min, max);
        return Color.FromArgb(255, (int)Math.Round(40 + 200 * t), (int)Math.Round(110 + 50 * t), (int)Math.Round(220 - 180 * t));
    }

    private static double Fraction(double value, double min, double max)
    {
        if (min == max) return 0.5;
        var range = max - min;
        // Use the ordinary difference for tiny/subnormal ranges; halve only on overflow.
        return Math.Clamp(double.IsFinite(range) ? (value - min) / range
            : (value / 2 - min / 2) / (max / 2 - min / 2), 0, 1);
    }

    public static IGH_Goo? Unwrap(IGH_Goo? value)
    {
        // Generic wires can contain nested/cyclic wrappers. Bound traversal before using
        // the primitive converters so a malformed wrapper cannot overflow the host stack.
        for (var depth = 0; depth < 8 && value is GH_ObjectWrapper wrapper; depth++)
        {
            value = wrapper.Value switch
            {
                IGH_Goo goo => goo, null => null,
                double number => new GH_Number(number), float number => new GH_Number(number),
                int integer => new GH_Integer(integer), bool boolean => new GH_Boolean(boolean),
                string text => new GH_String(text), _ => new GH_String(wrapper.Value.ToString()),
            };
        }
        return value is GH_ObjectWrapper ? null : value;
    }

    public static bool Missing(IGH_Goo? value) => value is null || !value.IsValid || value is GH_Number n && !double.IsFinite(n.Value);

    public static (Color[] Colors, PreviewLegendEntry[] Legend) Values(IReadOnlyList<IGH_Goo?> input, Color missing)
    {
        var values = input.Select(Unwrap).ToArray();
        var numeric = values.Where(v => !Missing(v)).All(v => v is GH_Number);
        var numbers = values.OfType<GH_Number>().Where(n => double.IsFinite(n.Value)).Select(n => n.Value).ToArray();
        var min = numbers.Length == 0 ? 0 : numbers.Min();
        var max = numbers.Length == 0 ? 0 : numbers.Max();
        var colors = new Color[values.Length];
        var legend = new Dictionary<string, PreviewLegendEntry>(StringComparer.Ordinal);
        for (var i = 0; i < values.Length; i++)
        {
            var value = values[i];
            string key, label;
            Color color;
            Color? legendColor = null;
            if (Missing(value)) { key = "missing"; label = "Missing"; color = missing; }
            else if (numeric)
            {
                var number = ((GH_Number)value!).Value;
                // Seven bounded legend bins, labelled with authored min/max at the ends.
                var t = Fraction(number, min, max);
                var bin = min == max ? 0 : Math.Min(6, (int)(t * 7));
                var low = min == max ? min : min * (1 - bin / 7.0) + max * (bin / 7.0);
                var high = min == max ? max : min * (1 - (bin + 1) / 7.0) + max * ((bin + 1) / 7.0);
                key = "number:" + bin;
                label = min == max ? Format(min) : $"{Format(low)} – {Format(high)}";
                color = Gradient(number, min, max);
                legendColor = Gradient(low / 2 + high / 2, min, max);
            }
            else
            {
                label = value!.ToString() ?? "";
                key = value.TypeName + ":" + label;
                color = Category(key);
            }
            colors[i] = color;
            if (legend.TryGetValue(key, out var existing)) legend[key] = existing with { Count = existing.Count + 1 };
            else legend.Add(key, new(label, legendColor ?? color, 1));
        }
        return (colors, legend.OrderBy(p => p.Key, StringComparer.Ordinal).Select(p => p.Value).ToArray());
    }

    // Color by → Change (section 4, IFC Preview): monochrome, with states told apart by drawing as well as tone.
    internal static readonly Color AddedFill = Color.FromArgb(255, 235, 235, 235);
    internal static readonly Color ChangedFill = Color.FromArgb(255, 45, 45, 45);
    internal static readonly Color EdgeInk = Color.FromArgb(255, 20, 20, 20);
    internal static readonly Color EdgeHalo = Color.FromArgb(255, 245, 245, 245);
    // Mid-grey reads on Rhino's light-grey and on a dark background without a halo.
    internal static readonly Color DashInk = Color.FromArgb(255, 95, 95, 95);
    internal static readonly Color Ghost = Color.FromArgb(45, 150, 150, 150);
    private static readonly (string Status, string Label, Color Color, PreviewSwatch Swatch)[] ChangeStates =
    [
        ("added", "Added", AddedFill, PreviewSwatch.EdgedFill),
        ("changed", "Changed", ChangedFill, PreviewSwatch.Fill),
        ("removed", "Removed", EdgeInk, PreviewSwatch.Outline),
        // Unpaired (a duplicate or invalid GlobalId) is one of M7's unresolved reasons: one state, one drawing.
        ("unresolved", "Unresolved", DashInk, PreviewSwatch.Dashed),
        ("", "Unchanged", Ghost, PreviewSwatch.Ghost),
    ];

    /// <summary>IFC Diff's Status per mesh: null means the element is not listed (unchanged, ghosted). A listed
    /// element whose value is not a status uses the Missing color.</summary>
    public static (Color[] Colors, PreviewSwatch[] Swatches, PreviewLegendEntry[] Legend) Change(IReadOnlyList<(bool Listed, IGH_Goo? Value)> input, Color missing)
    {
        var colors = new Color[input.Count];
        var swatches = new PreviewSwatch[input.Count];
        var counts = new int[ChangeStates.Length];
        var missingCount = 0;
        for (var i = 0; i < input.Count; i++)
        {
            var (listed, value) = input[i];
            var status = !listed ? "" : Unwrap(value) is GH_String text ? text.Value.Trim().ToLowerInvariant() : null;
            if (status == "unpaired") status = "unresolved";
            var state = status is null ? -1 : Array.FindIndex(ChangeStates, s => s.Status == status);
            if (state < 0) { colors[i] = missing; swatches[i] = PreviewSwatch.Fill; missingCount++; continue; }
            colors[i] = ChangeStates[state].Color;
            swatches[i] = ChangeStates[state].Swatch;
            counts[state]++;
        }
        var legend = ChangeStates.Select((s, i) => new PreviewLegendEntry(s.Label, s.Color, counts[i], s.Swatch)).Where(e => e.Count > 0).ToList();
        if (missingCount > 0) legend.Add(new("Missing", missing, missingCount));
        return (colors, swatches, legend.ToArray());
    }

    public static PreviewLegendEntry[] Bounded(IReadOnlyList<PreviewLegendEntry> legend, int limit)
    {
        limit = Math.Max(1, limit);
        var ordered = legend.OrderByDescending(e => e.Count).ThenBy(e => e.Label, StringComparer.Ordinal).ToArray();
        if (ordered.Length <= limit) return ordered;
        return ordered.Take(limit).Append(new($"… {ordered.Length - limit} more", Color.Gray, ordered.Skip(limit).Sum(e => e.Count))).ToArray();
    }
    private static string Format(double value) => value.ToString("G6", CultureInfo.InvariantCulture);
}
