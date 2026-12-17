namespace SlopIfc.Grasshopper.Services;

public static class UnitFormatting
{
    private static string Clean(string value) => value.Trim('.').ToUpperInvariant();
    public static string Symbol(string name, string prefix = "")
    {
        var p = Clean(prefix) switch
        {
            "EXA" => "E", "PETA" => "P", "TERA" => "T", "GIGA" => "G", "MEGA" => "M", "KILO" => "k",
            "HECTO" => "h", "DECA" => "da", "DECI" => "d", "CENTI" => "c", "MILLI" => "m", "MICRO" => "µ",
            "NANO" => "n", "PICO" => "p", "FEMTO" => "f", "ATTO" => "a", _ => "",
        };
        return Clean(name) switch
        {
            "METRE" => p + "m", "SQUARE_METRE" => p + "m²", "CUBIC_METRE" => p + "m³",
            "GRAM" => p + "g", "SECOND" => p + "s", "AMPERE" => p + "A", "KELVIN" => p + "K",
            "MOLE" => p + "mol", "CANDELA" => p + "cd", "RADIAN" => p + "rad", "STERADIAN" => p + "sr",
            "HERTZ" => p + "Hz", "NEWTON" => p + "N", "PASCAL" => p + "Pa", "JOULE" => p + "J",
            "WATT" => p + "W", "COULOMB" => p + "C", "VOLT" => p + "V", "FARAD" => p + "F",
            "OHM" => p + "Ω", "SIEMENS" => p + "S", "WEBER" => p + "Wb", "TESLA" => p + "T",
            "HENRY" => p + "H", "DEGREE_CELSIUS" => "°C", "LUMEN" => p + "lm", "LUX" => p + "lx",
            "BECQUEREL" => p + "Bq", "GRAY" => p + "Gy", "SIEVERT" => p + "Sv", _ => name.Trim('.'),
        };
    }

    internal static string AttributeText(IfcSemanticNode node, string name)
    {
        for (var i = 0; i < node.AttributeCount; i++)
            if (node.AttributeName(i).Equals(name, StringComparison.OrdinalIgnoreCase))
                return TypedValues.ScalarText(node.AttributeValue(i));
        return string.Empty;
    }
    public static string Format(IfcSemanticNode node, int depth = 0)
    {
        if (depth >= 24) return "unit (truncated)";
        var name = AttributeText(node, "Name");
        var type = node.TypeName;
        if (type.Equals("IfcSIUnit", StringComparison.OrdinalIgnoreCase) && name.Length > 0) return Symbol(name, AttributeText(node, "Prefix"));
        if (name.Length > 0) return name.Trim('.'); // Authored conversion-based/context-dependent unit name.
        if (type.Equals("IfcDerivedUnit", StringComparison.OrdinalIgnoreCase))
        {
            var parts = new List<string>();
            for (var i = 0; i < node.ChildCount; i++)
            {
                var element = node.Child(i);
                var exponent = AttributeText(element, "Exponent");
                for (var j = 0; j < element.ChildCount; j++)
                    parts.Add(Format(element.Child(j), depth + 1) + (exponent == "1" ? "" : "^" + exponent));
            }
            if (parts.Count > 0) return string.Join("·", parts);
        }
        return type + " #" + node.ExpressId.ToString(System.Globalization.CultureInfo.InvariantCulture);
    }

    internal static string MeasureUnit(string measure, string attribute, string nodeType)
    {
        var m = Clean(measure).Replace("IFC", "").Replace("POSITIVE", "").Replace("NONNEGATIVE", "");
        if (m.Length == 0 && nodeType.StartsWith("IfcQuantity", StringComparison.OrdinalIgnoreCase)) m = attribute.ToUpperInvariant().Replace("VALUE", "") + "MEASURE";
        return m switch
        {
            "LENGTHMEASURE" => "LENGTHUNIT", "AREAMEASURE" => "AREAUNIT", "VOLUMEMEASURE" => "VOLUMEUNIT",
            "MASSMEASURE" or "WEIGHTMEASURE" => "MASSUNIT", "TIMEMEASURE" => "TIMEUNIT",
            "PLANEANGLEMEASURE" => "PLANEANGLEUNIT", "SOLIDANGLEMEASURE" => "SOLIDANGLEUNIT",
            "FORCEMEASURE" => "FORCEUNIT", "PRESSUREMEASURE" => "PRESSUREUNIT", "POWERMEASURE" => "POWERUNIT",
            "ENERGYMEASURE" => "ENERGYUNIT", "THERMODYNAMICTEMPERATUREMEASURE" => "THERMODYNAMICTEMPERATUREUNIT",
            "ELECTRICCURRENTMEASURE" => "ELECTRICCURRENTUNIT", "ELECTRICVOLTAGEMEASURE" => "ELECTRICVOLTAGEUNIT",
            "FREQUENCYMEASURE" => "FREQUENCYUNIT", "ILLUMINANCEMEASURE" => "ILLUMINANCEUNIT",
            "LUMINOUSFLUXMEASURE" => "LUMINOUSFLUXUNIT", "LUMINOUSINTENSITYMEASURE" => "LUMINOUSINTENSITYUNIT",
            "AMOUNTOFSUBSTANCEMEASURE" => "AMOUNTOFSUBSTANCEUNIT", "ELECTRICCHARGEMEASURE" => "ELECTRICCHARGEUNIT",
            "ELECTRICCAPACITANCEMEASURE" => "ELECTRICCAPACITANCEUNIT", "ELECTRICRESISTANCEMEASURE" => "ELECTRICRESISTANCEUNIT",
            "ELECTRICCONDUCTANCEMEASURE" => "ELECTRICCONDUCTANCEUNIT", "MAGNETICFLUXMEASURE" => "MAGNETICFLUXUNIT",
            "MAGNETICFLUXDENSITYMEASURE" => "MAGNETICFLUXDENSITYUNIT", "INDUCTANCEMEASURE" => "INDUCTANCEUNIT",
            "RADIOACTIVITYMEASURE" => "RADIOACTIVITYUNIT", "ABSORBEDDOSEMEASURE" => "ABSORBEDDOSEUNIT",
            "DOSEEQUIVALENTMEASURE" => "DOSEEQUIVALENTUNIT",
            // IFC derived measure/unit names use the same stem (e.g. THERMALTRANSMITTANCE).
            _ => m.EndsWith("MEASURE", StringComparison.Ordinal) ? m[..^7] + "UNIT" : "",
        };
    }

    internal static string ValueUnit(IfcSemanticValue? value, string attribute, string nodeType, int depth = 0)
    {
        if (depth >= 16) return "";
        var direct = MeasureUnit(value?.Name ?? "", attribute, nodeType);
        if (direct.Length > 0) return direct;
        if (value is not { Kind: IfcSemanticValueKind.List or IfcSemanticValueKind.Typed } aggregate) return "";
        var candidates = new HashSet<string>();
        for (var i = 0; i < aggregate.Count; i++) candidates.Add(ValueUnit(aggregate.Item(i), "", "", depth + 1));
        return candidates.Count == 1 ? candidates.First() : "";
    }
}
