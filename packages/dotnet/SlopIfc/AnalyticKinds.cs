namespace SlopIfc;

/// <summary>Analytic record kinds. All candidates retain source and extraction status.</summary>
[Flags]
public enum AnalyticKinds : uint
{
    None = 0, Axis = 1, Outline = 2, Prism = 4, Placement = 8, Box = 16, GridAxis = 32,
    All = Axis | Outline | Prism | Placement | Box | GridAxis
}
