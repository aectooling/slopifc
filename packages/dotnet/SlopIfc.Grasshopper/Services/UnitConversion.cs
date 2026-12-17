using Rhino;

namespace SlopIfc.Grasshopper.Services;

/// <summary>How Property Value shows numbers with a known unit.</summary>
public enum UnitDisplayMode { AsAuthored = 0, DocumentUnits = 1, SI = 2 }

/// <summary>Converts lengths, areas, volumes and plane angles between their written units. Units it
/// does not know are never converted.</summary>
public static class UnitConversion
{
    public enum Quantity { Length = 1, Area = 2, Volume = 3, Angle = 4 }

    /// <summary>Metres per unit of each length symbol. Symbols are case-sensitive: Mm is a megametre,
    /// not a millimetre, and is left unconverted.</summary>
    private static readonly Dictionary<string, double> LengthSymbols = new(StringComparer.Ordinal)
    {
        ["mm"] = 0.001, ["cm"] = 0.01, ["dm"] = 0.1, ["m"] = 1, ["km"] = 1000, ["µm"] = 1e-6, ["μm"] = 1e-6, ["um"] = 1e-6,
        ["in"] = 0.0254, ["\""] = 0.0254, ["ft"] = 0.3048, ["'"] = 0.3048, ["yd"] = 0.9144, ["mi"] = 1609.344,
    };

    /// <summary>Metres per unit of each length name, in any case (IFC writes FOOT or foot).</summary>
    private static readonly Dictionary<string, double> LengthNames = new(StringComparer.OrdinalIgnoreCase)
    {
        ["millimetre"] = 0.001, ["millimeter"] = 0.001, ["millimetres"] = 0.001, ["millimeters"] = 0.001,
        ["centimetre"] = 0.01, ["centimeter"] = 0.01, ["centimetres"] = 0.01, ["centimeters"] = 0.01,
        ["decimetre"] = 0.1, ["decimeter"] = 0.1,
        ["metre"] = 1, ["meter"] = 1, ["metres"] = 1, ["meters"] = 1,
        ["kilometre"] = 1000, ["kilometer"] = 1000,
        ["micrometre"] = 1e-6, ["micrometer"] = 1e-6,
        ["inch"] = 0.0254, ["inches"] = 0.0254,
        ["foot"] = 0.3048, ["feet"] = 0.3048,
        ["yard"] = 0.9144, ["yards"] = 0.9144,
        ["mile"] = 1609.344, ["miles"] = 1609.344,
    };

    /// <summary>Recognizes a unit: its quantity and its size in SI (m, m², m³ or rad).</summary>
    public static bool TryParse(string? unit, out Quantity quantity, out double toSI)
    {
        quantity = 0;
        toSI = 0;
        var text = (unit ?? "").Trim();
        if (text.Length == 0) return false;
        // Symbols keep their case (mrad, not Mrad); names may be written in any case.
        var spelled = text.Replace('_', ' ');
        var name = spelled.ToLowerInvariant();
        if (spelled is "rad" || name is "radian" or "radians") { quantity = Quantity.Angle; toSI = 1; return true; }
        if (spelled is "°" || name is "deg" or "degree" or "degrees") { quantity = Quantity.Angle; toSI = Math.PI / 180; return true; }
        if (spelled is "mrad" || name is "milliradian" or "milliradians") { quantity = Quantity.Angle; toSI = 0.001; return true; }
        // "square foot", "cubic metre", "m²", "m2", "m^2", "sq ft".
        var power = 1;
        var stem = spelled;
        foreach (var (prefix, p) in new[] { ("square ", 2), ("sq ", 2), ("sq. ", 2), ("cubic ", 3), ("cu ", 3), ("cu. ", 3) })
            if (stem.StartsWith(prefix, StringComparison.OrdinalIgnoreCase)) { power = p; stem = stem[prefix.Length..].Trim(); break; }
        if (power == 1)
            foreach (var (suffix, p) in new[] { ("²", 2), ("^2", 2), ("2", 2), ("³", 3), ("^3", 3), ("3", 3) })
                if (stem.EndsWith(suffix, StringComparison.Ordinal) && stem.Length > suffix.Length) { power = p; stem = stem[..^suffix.Length].Trim(); break; }
        // Names in IFC spell the plural in the stem's own way ("square feet").
        if (!LengthSymbols.TryGetValue(stem, out var metres) && !LengthNames.TryGetValue(stem, out metres)) return false;
        quantity = (Quantity)power;
        toSI = Math.Pow(metres, power);
        return true;
    }

    /// <summary>The target unit of a quantity: its symbol and its size in SI. Angles show in degrees.</summary>
    public static (string Symbol, double ToSI) Target(Quantity quantity, UnitSystem lengthUnit)
    {
        if (quantity == Quantity.Angle) return ("°", Math.PI / 180);
        var symbol = Symbol(lengthUnit);
        var metres = RhinoMath.UnitScale(lengthUnit, UnitSystem.Meters);
        return quantity switch
        {
            Quantity.Length => (symbol, metres),
            Quantity.Area => (symbol + "²", metres * metres),
            _ => (symbol + "³", metres * metres * metres),
        };
    }

    /// <summary>Whether <see cref="Symbol"/> knows a Rhino length unit (hectometres, nanometres, mils
    /// and other units are not converted to).</summary>
    public static bool Supports(UnitSystem unit) => unit is UnitSystem.Millimeters or UnitSystem.Centimeters or UnitSystem.Decimeters
        or UnitSystem.Meters or UnitSystem.Kilometers or UnitSystem.Microns or UnitSystem.Inches or UnitSystem.Feet
        or UnitSystem.Yards or UnitSystem.Miles;

    /// <summary>A Rhino length unit's symbol.</summary>
    public static string Symbol(UnitSystem unit) => unit switch
    {
        UnitSystem.Millimeters => "mm", UnitSystem.Centimeters => "cm", UnitSystem.Decimeters => "dm", UnitSystem.Meters => "m",
        UnitSystem.Kilometers => "km", UnitSystem.Microns => "µm", UnitSystem.Inches => "in", UnitSystem.Feet => "ft",
        UnitSystem.Yards => "yd", UnitSystem.Miles => "mi",
        _ => throw new ArgumentException($"Unit conversion does not support {unit} documents."),
    };

    /// <summary>Converts <paramref name="value"/> written in <paramref name="unit"/> for <paramref name="mode"/>.
    /// Returns false (and nothing to change) when the mode keeps authored units, the unit is unknown or
    /// it already is the target.</summary>
    public static bool TryConvert(double value, string? unit, UnitDisplayMode mode, UnitSystem documentUnits,
        out double converted, out string symbol)
    {
        converted = value;
        symbol = unit ?? "";
        if (mode == UnitDisplayMode.AsAuthored || !TryParse(unit, out var quantity, out var toSI)) return false;
        var (target, targetSI) = Target(quantity, mode == UnitDisplayMode.SI ? UnitSystem.Meters : documentUnits);
        if (string.Equals(target, unit!.Trim(), StringComparison.Ordinal)) return false;
        converted = value * toSI / targetSI;
        symbol = target;
        return true;
    }
}
