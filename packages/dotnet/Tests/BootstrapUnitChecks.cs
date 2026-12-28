using System.Text;

namespace SlopIfc.Tests;

internal static class BootstrapUnitChecks
{
    internal static void Run(Action<bool, string> check)
    {
        foreach (var (unit, type) in new[]
        {
            (IfcBootstrapUnits.Kilograms, "MASSUNIT"),
            (IfcBootstrapUnits.Seconds, "TIMEUNIT"),
            (IfcBootstrapUnits.Watts, "POWERUNIT"),
            (IfcBootstrapUnits.Kilopascals, "PRESSUREUNIT"),
            (IfcBootstrapUnits.DegreesCelsius, "THERMODYNAMICTEMPERATUREUNIT"),
            (IfcBootstrapUnits.Kilonewtons, "FORCEUNIT"),
            (IfcBootstrapUnits.KilogramsPerCubicMetre, "MASSDENSITYUNIT"),
            (IfcBootstrapUnits.MetresPerSecond, "LINEARVELOCITYUNIT"),
            (IfcBootstrapUnits.WattsPerSquareMetreKelvin, "THERMALTRANSMITTANCEUNIT"),
            (IfcBootstrapUnits.CubicMetresPerHour, "VOLUMETRICFLOWRATEUNIT"),
        })
        {
            using var single = IfcEditModel.Create(IfcEditSchema.Ifc4);
            single.Bootstrap(new("Single") { Units = unit });
            using var output = single.SaveBuffered();
            check(Encoding.UTF8.GetString(output.Bytes).Contains($".{type}."), $"Bootstrap {unit}");
        }

        using var model = IfcEditModel.Create(IfcEditSchema.Ifc4);
        try
        {
            model.Bootstrap(new("Invalid") { Units = (IfcBootstrapUnits)1024 });
            check(false, "Bootstrap rejects unknown unit bits");
        }
        catch (ArgumentOutOfRangeException) { }

        model.Bootstrap(new("Plant")
        {
            LengthPrefix = "MILLI",
            Units = IfcBootstrapUnits.Kilograms | IfcBootstrapUnits.KilogramsPerCubicMetre |
                IfcBootstrapUnits.CubicMetresPerHour,
        });
        using var saved = model.SaveBuffered();
        var text = Encoding.UTF8.GetString(saved.Bytes);
        check(text.Contains(".MASSUNIT.,.KILO.,.GRAM.") && text.Contains(".MASSDENSITYUNIT.") &&
            text.Contains(".VOLUMETRICFLOWRATEUNIT.") && text.Contains(".LENGTHUNIT.,$,.METRE."),
            "Bootstrap writes SI factors independently of the project length prefix");
    }
}
