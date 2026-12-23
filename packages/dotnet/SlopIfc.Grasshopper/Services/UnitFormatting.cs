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

    /// <summary>The unit type a measure such as IFCLENGTHMEASURE is given in, or empty.</summary>
    private static string MeasureUnit(string measure)
    {
        var m = Clean(measure).Replace("IFC", "").Replace("POSITIVE", "").Replace("NONNEGATIVE", "");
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

    /// <summary>The unit type of a value: from its measure, its quantity type (such as IfcQuantityLength)
    /// or the one measure all its items have. Empty when it has none.</summary>
    internal static string ValueUnit(IfcTable table, in IfcTableValue value, string quantity = "", int depth = 0)
    {
        if (depth >= 16) return "";
        var direct = MeasureUnit(value.Measure != IfcTable.None ? table.GetSymbol(value.Measure)
            : quantity.Length > 0 ? quantity["IfcQuantity".Length..] + "Measure" : "");
        if (direct.Length > 0) return direct;
        string? shared = null;
        foreach (ref readonly var item in table.Items(value))
        {
            var unit = ValueUnit(table, item, depth: depth + 1);
            if (shared is not null && shared != unit) return "";
            shared = unit;
        }
        return shared ?? "";
    }
}
