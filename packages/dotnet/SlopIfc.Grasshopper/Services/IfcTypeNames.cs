using System.Collections.Frozen;

namespace SlopIfc.Grasshopper.Services;

internal static class IfcTypeNames
{
    // Display spellings generated from ENTITY declarations in codegen/schemas/*.exp.
    private static readonly FrozenDictionary<string, string> Names = Read();
    private static FrozenDictionary<string, string> Read()
    {
        using var stream = typeof(IfcTypeNames).Assembly.GetManifestResourceStream("SlopIfc.Grasshopper.Services.IfcTypeNames.txt")!;
        using var reader = new StreamReader(stream);
        return reader.ReadToEnd().Split('\n', StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries)
            .ToFrozenDictionary(n => n, StringComparer.OrdinalIgnoreCase);
    }
    internal static string Display(string authored) => Names.GetValueOrDefault(authored, authored);
}
