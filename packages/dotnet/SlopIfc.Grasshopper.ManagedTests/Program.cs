using System.Reflection;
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

// A value in money shows its currency.
{
    var path = Asset("money.ifc");
    File.WriteAllText(path, File.ReadAllText(Asset("properties.ifc")).Replace("IFCSIUNIT(*,.LENGTHUNIT.,.MILLI.,.METRE.)", "IFCMONETARYUNIT('EUR')"));
    using var session = ModelSession.Open(path, default);
    Check(session.ResolveValues([1], "Quantities.Length").Single() is { Found: true, Unit: "EUR" }, "the currency of a monetary unit");
}

// A property set may be named like the materials.
{
    var path = Asset("material-set.ifc");
    File.WriteAllText(path, File.ReadAllText(Asset("properties.ifc")).Replace("'Quantities'", "'Material'"));
    using var session = ModelSession.Open(path, default);
    Check(session.ResolveValues([1], "Material").Single() is { Found: true, Value: GH_String { Value: "12.5; 3" } }, "the rows of a set named Material");
}

// A damaged record of a material or unit fails on its own: every other element keeps its rows.
{
    const string materials = """
        #210=IFCMATERIAL('Concrete',$,$);
        #211=IFCMATERIAL('Brick',$,$);
        #212=IFCMATERIALLAYER(#210,0.2,$,$,$,$,$);
        #213=IFCMATERIALLAYER(#211,0.1,$,$,$,$,$);
        #214=IFCMATERIALLAYERSET((#212,#213),'Set',$);
        #216=IFCRELASSOCIATESMATERIAL('0Prop00000000000000216',$,$,$,(#4),#214);
        ENDSEC;
        END-ISO
        """;
    var text = File.ReadAllText(Asset("properties.ifc")).ReplaceLineEndings("\n");
    text = text.Replace("ENDSEC;\nEND-ISO", materials.ReplaceLineEndings("\n"));
    var path = Asset("damaged.ifc");
    ElementSemantics Damaged(string record, string damaged)
    {
        Check(text.Contains(record), "the record to damage: " + record);
        File.WriteAllText(path, text.Replace(record, damaged));
        using var session = ModelSession.Open(path, default);
        var rows = session.QuerySemantics([1, 2, 4]);
        Check(rows[2].Rows.Length == 5 && session.ResolveValues([1], "Pset_WallCommon.FireRating").Single().Found, "other elements beside " + damaged);
        return rows[record.StartsWith("#61") ? 1UL : 4UL];
    }
    static string Names(ElementSemantics rows) => rows.Status.Split(';')[0] + ": " + string.Join(", ", rows.Rows.Select(row => $"{row.Key}={row.Value?.ToString() ?? "null"}{(row.Source.Contains("malformed") ? "!" : "")}"));
    foreach (var (record, damaged, expect) in new[]
    {
        ("'Concrete',$,$)", "'Concrete',$,$,$)", "complete: Concrete=Concrete, Brick=Brick"), // An attribute too many.
        ("0.2,$,$,$,$,$)", "0.2,$,$,$,$,$,$)", "complete: Concrete=Concrete, Brick=Brick"),
        ("'Concrete',", "1.2.3,", "partial: #210=null!, Brick=Brick"),
        ("LAYER(#210,", "LAYER(1.2.3,", "partial: #212=null!, Brick=Brick"),
        ("LAYERSET((#212,#213)", "LAYERSET((1.2.3,#213)", "partial: #214=null!"),
    })
        Check(Names(Damaged(record, damaged)) is var names && names == expect, $"{damaged}: {names}");
    Check(Damaged("#61=IFCSIUNIT(*,.LENGTHUNIT.,.MILLI.,.METRE.)", "#61=IFCSIUNIT(*,.LENGTHUNIT.,.MILLI.,1.2.3)").Rows.Any(row => row is { QualifiedKey: "Quantities.Length", Unit: "IFCSIUNIT #61" }), "a damaged unit");
    using var last = ModelSession.Open(path, default);
    Check(last.ResolveValues([1], "Pset_WallCommon.IsExternal").Single().Found, "a key beside a damaged unit");
}

// The first request for a few elements reads only theirs, and finds the same as a read of all.
{
    using var few = ModelSession.Open(Asset("properties.ifc"), default);
    var kept = typeof(ModelSession).GetField("elementRows", BindingFlags.NonPublic | BindingFlags.Instance)!;
    ulong[] some = [2, 10, 2, 3, 999_999];
    var first = few.QuerySemantics(some);
    Check(kept.GetValue(few) is null, "the rows of a few elements are not kept");
    few.QuerySemantics(some, once: true);
    Check(kept.GetValue(few) is null, "a read for an edit does not lead to a read of all");
    var second = few.QuerySemantics(some);
    Check(kept.GetValue(few) is not null && some.All(id => Text(first[id]) == Text(second[id])), "a few elements read alone have the rows they have among all");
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

// Open IFC components on one file share a session, which closes with its last user.
{
    var path = Asset("shared.ifc");
    var text = File.ReadAllText(Asset("properties.ifc"));
    File.WriteAllText(path, text);
    var opened = new ModelSession[4];
    Parallel.For(0, opened.Length, i => opened[i] = ModelSession.Open(path, default));
    var first = opened[0];
    Check(opened.All(session => ReferenceEquals(session, first)), "components that open one file at once share its session");
    foreach (var session in opened.Skip(1)) session.Dispose();
    Check(first.IsAlive && first.QuerySemantics([2])[2].Rows.Length == 5, "the session serves its last user");

    // The same bytes in a new file, as after a copy or a write in place.
    var identity = first.SourceFileIdentity;
    File.Move(path, path + ".old", true);
    File.WriteAllText(path, text);
    Check(first.HeldIn(path, null, null), "the file still holds the session's bytes");
    Check(!OperatingSystem.IsWindows() || !identity!.SequenceEqual(first.SourceFileIdentity!), "the source guard follows the new file");
    using (var again = ModelSession.Open(path, default)) Check(ReferenceEquals(again, first), "reopening the same bytes keeps the session");

    // Other bytes of the same length get their own session, beside the one still in use.
    File.Move(path, path + ".old2", true);
    File.WriteAllText(path, text.Replace("EI90", "EI60"));
    Check(!first.HeldIn(path, null, null), "changed bytes are noticed at the same length");
    using var changed = ModelSession.Open(path, default);
    Check(!ReferenceEquals(changed, first) && changed.ResolveValues([1], "Pset_WallCommon.FireRating")[0].Value is GH_String { Value: "EI60" } &&
        first.ResolveValues([1], "Pset_WallCommon.FireRating")[0].Value is GH_String { Value: "EI90" }, "each session keeps its own content");
    first.Dispose();
    Check(!first.IsAlive && first.SourceReleased.Wait(10_000) && changed.IsAlive, "the last user closes the session");
    using var other = ModelSession.Open(Asset("properties.ifc"), default);
    Check(!ReferenceEquals(other, changed), "another file has its own session");
}

// Open IFC waits for the release of its previous model, so a part that fails must not stop it.
{
    var path = Asset("broken.ifc");
    File.Copy(Asset("properties.ifc"), path, true);
    var broken = ModelSession.Open(path, default);
    var flags = BindingFlags.NonPublic | BindingFlags.Instance;
    var source = typeof(ModelSession).GetField("source", flags)!.GetValue(broken)!;
    var native = (IfcModel)source.GetType().GetProperty("Eager", flags)!.GetValue(source)!;
    source.GetType().GetField("<Breps>k__BackingField", flags)!.SetValue(source, null);
    broken.Dispose();
    Check(broken.SourceReleased.Wait(10_000), "a release completes when one part fails");
    var released = false;
    try { native.QueryType("IfcWall"); } catch (ObjectDisposedException) { released = true; }
    Check(released, "the parts after the failing one are released too");
}

// Messages name the failure and its causes; advice of the plug-in reads as written.
{
    static string Shown(Action action) { try { action(); } catch (Exception failure) { return Failures.Describe(failure); } return ""; }
    Check(Shown(() => throw new InvalidOperationException("Connect a model.")) == "Connect a model.", "advice has no type");
    Check(Shown(() => _ = new Uri("")) is var outside && outside.EndsWith("[UriFormatException]"), "a failure names its type: " + outside);
    Check(Shown(() => throw new IOException("Not read.", new UnauthorizedAccessException("Denied."))) ==
        "Not read. [IOException]\nCause: Denied. [UnauthorizedAccessException]", "a failure names its cause");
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
