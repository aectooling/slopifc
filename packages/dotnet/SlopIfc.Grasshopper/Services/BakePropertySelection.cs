using System.Text.RegularExpressions;

namespace SlopIfc.Grasshopper.Services;

/// <summary>WP1 row keys: qualified paths or bare keys across any set, case insensitive.</summary>
public sealed class BakePropertySelection
{
    private readonly Regex[] patterns;
    public bool HasProperties => patterns.Length > 0;
    public BakePropertySelection(string text)
    {
        var keys = text.Split(['\r', '\n', ',', ';'], StringSplitOptions.TrimEntries | StringSplitOptions.RemoveEmptyEntries)
            .Where(k => !k.Equals("false", StringComparison.OrdinalIgnoreCase))
            .Select(k => k.Equals("true", StringComparison.OrdinalIgnoreCase) ? "*" : k)
            .Distinct(StringComparer.OrdinalIgnoreCase);
        patterns = keys.Select(k => new Regex("\\A" + Regex.Escape(k).Replace("\\*", ".*").Replace("\\?", ".") + "\\z",
            RegexOptions.IgnoreCase | RegexOptions.CultureInvariant | RegexOptions.NonBacktracking)).ToArray();
    }
    public bool Matches(PropertyRow row) => Matches(row.QualifiedKey, row.Key);
    public bool Matches(string qualified, string key) => patterns.Any(p => p.IsMatch(qualified) || p.IsMatch(key));
}
