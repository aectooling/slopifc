using System.Text.RegularExpressions;
using System.Xml.Linq;
using Grasshopper.Kernel.Types;
using SlopIfc;
using SlopIfc.Grasshopper.Services;

// Session checks that need no host. SlopIfc.Grasshopper.Tests covers the components inside Rhino.
var checks = 0;
void Check(bool condition, string message) { if (!condition) throw new Exception(message); checks++; }
string Asset(string name) => Path.Combine(AppContext.BaseDirectory, name);

// The expected rows were written by the release before the property table.
static string Text(ElementSemantics data) => data.Status + "\n" + string.Concat(data.Rows.Select(r =>
    $"{r.Set}|{r.Key}|{(r.Value is null ? "null" : r.Value.GetType().Name + ":" + r.Value)}|{r.Unit}|{r.Source}\n"));
var expected = File.ReadAllText(Asset("properties.expected.txt")).ReplaceLineEndings("\n");
using (var session = ModelSession.Open(Asset("properties.ifc"), default))
{
    var rows = session.QuerySemantics([1, 2, 3, 4, 10]);
    Check(string.Concat(new ulong[] { 1, 2, 3 }.Select(id => $"#{id}\n{Text(rows[id])}")) == expected, "rows, units, sources and order of every property kind");
    Check(rows[4] is { Rows.Length: 0, Status: "complete; project: missing" } && rows[10] is { Rows.Length: 0, Status: "wrong_type; project: missing" }, "elements without rows");
    Check(session.QuerySemantics([2], includeType: false)[2].Rows.Length == 0, "type rows are left out on request");

    // One key finds what a search of all rows finds, however it is written.
    foreach (var row in rows[1].Rows.Where(r => r.Set != "Pset_WallCommon"))
        Check(session.ResolveValues([1], row.QualifiedKey.ToUpperInvariant())[0] is { Found: true } found && found.Source == row.Source && found.Unit == row.Unit, row.QualifiedKey);
    Check(session.ResolveValues([1], "Complex.Inner.List").Single().Found == false, "a nested key needs its set");
    Check(session.ResolveValues([1], "thermaltransmittance").Single() is { Found: true, Value: GH_Number { Value: 0.24 } }, "a bare key");
    Check(session.ResolveValues([1], "Pset_WallCommon.IsExternal").Single() is { Conflict: false, Problem: false, Value: GH_Boolean { Value: false } }, "a value of the occurrence only");
    Check(session.ResolveValues([1], "Pset_WallCommon.FireRating").Single() is { Conflict: true, Value: GH_String { Value: "EI90" } }, "the occurrence wins over its type");
    Check(session.ResolveValues([2], "Pset_WallCommon.FireRating").Single() is { Problem: true, Value: null }, "two values of one type");
    Check(session.ResolveValues([1, 4], "Pset_WallCommon.Nope").All(v => !v.Found && v.Source.StartsWith("missing; extraction: ")), "a missing key");
}

// Sets are listed in the order of their records, which express ids need not follow.
{
    var text = File.ReadAllText(Asset("properties.ifc"));
    foreach (var (from, to) in new[] { ("#10", "#913"), ("#13", "#910"), ("#11", "#912"), ("#12", "#911") })
        text = Regex.Replace(text, from + @"\b", to);
    var path = Asset("renumbered.ifc");
    File.WriteAllText(path, text);
    using var renumbered = ModelSession.Open(path, default);
    using var original = ModelSession.Open(Asset("properties.ifc"), default);
    Check(Text(renumbered.QuerySemantics([1])[1]) == Text(original.QuerySemantics([1])[1]), "rows follow the records, not the express ids");
}

// Saved canvases find every component they use, with its name and its inputs and outputs.
{
    var root = new DirectoryInfo(AppContext.BaseDirectory);
    while (!Directory.Exists(Path.Combine(root.FullName, "examples", "grasshopper"))) root = root.Parent!;
    var sources = new[] { "Components", "Services" }.SelectMany(folder => Directory.GetFiles(Path.Combine(root.FullName, "packages/dotnet/SlopIfc.Grasshopper", folder), "*.cs"))
        .Select(File.ReadAllText).ToArray();
    var all = string.Concat(sources); // Some inputs are registered by a shared helper.
    var components = sources
        .SelectMany(source => Regex.Split(source, @"(?=public sealed class )").Skip(1)).Where(source => source.Contains("ComponentGuid =>"))
        .ToDictionary(source => Guid.Parse(Regex.Match(source, @"ComponentGuid => new\(""([^""]+)""").Groups[1].Value));
    var used = 0;
    foreach (var canvas in Directory.GetFiles(Path.Combine(root.FullName, "examples", "grasshopper"), "*.ghx"))
        foreach (var item in XDocument.Load(canvas).Descendants("chunk").Where(chunk => (string?)chunk.Attribute("name") == "Object"))
        {
            static string? Item(XElement chunk, string name) => chunk.Element("items")?.Elements("item").FirstOrDefault(i => (string?)i.Attribute("name") == name)?.Value;
            var container = item.Element("chunks")!.Elements("chunk").Single(chunk => (string?)chunk.Attribute("name") == "Container");
            var plugin = Item(item, "Lib") == "b18f1d3e-19b4-4c19-924b-1e355df73f1c";
            if (!components.TryGetValue(Guid.Parse(Item(item, "GUID")!), out var source)) { Check(!plugin, $"{Path.GetFileName(canvas)}: {Item(item, "Name")} has no component"); continue; }
            Check(source.Contains($"\"{Item(item, "Name")}\""), $"{Path.GetFileName(canvas)}: {Item(item, "Name")} keeps its name");
            foreach (var parameter in container.Descendants("chunk").Where(chunk => (string?)chunk.Attribute("name") is "param_input" or "param_output"))
                Check(all.Contains($"\"{Item(parameter, "Name")}\""), $"{Path.GetFileName(canvas)}: {Item(item, "Name")} keeps {Item(parameter, "Name")}");
            used++;
        }
    Check(used > 50, $"the examples use the plug-in's components ({used})");
}

Console.WriteLine($"Passed {checks} Grasshopper session checks (no host).");
