namespace SlopIfc;

/// <summary>Additional project units, independent of LengthPrefix.</summary>
[Flags]
public enum IfcBootstrapUnits : uint
{
    None = 0,
    Kilograms = 1 << 0,
    Seconds = 1 << 1,
    Watts = 1 << 2,
    Kilopascals = 1 << 3,
    DegreesCelsius = 1 << 4,
    Kilonewtons = 1 << 5,
    KilogramsPerCubicMetre = 1 << 6,
    MetresPerSecond = 1 << 7,
    WattsPerSquareMetreKelvin = 1 << 8,
    CubicMetresPerHour = 1 << 9,
}
