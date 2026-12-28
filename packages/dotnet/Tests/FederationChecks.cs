using System.Text;
using SlopIfc;

namespace SlopIfc.Tests;

internal static class FederationChecks
{
    internal static void Run(Action<bool, string> check)
    {
        var fixture = File.ReadAllText(Path.Combine(AppContext.BaseDirectory, "clash-placement.ifc.txt")).ReplaceLineEndings("\n");
        IfcModel Open(string extra, string name = "Cupboard") => IfcModel.Open(Encoding.UTF8.GetBytes(
            fixture.Replace("Cupboard", name).Replace("ENDSEC;\nEND-ISO", extra + "\nENDSEC;\nEND-ISO")));
        const string map = """
            #40=IFCPROJECTEDCRS('EPSG:28992',$,$,$,$,$,#5);
            #41=IFCMAPCONVERSION(#2,#40,161250.,385400.,17.,1.,0.,1.);
            """;
        using var first = Open(map);
        using var far = Open(map.Replace("161250.", "161350."));
        using var local = Open("");
        using var mismatch = Open(map.Replace("28992", "12345"));
        using var invalid = Open(map.Replace("1.,0.,1.", "0.,0.,1."));
        using var ambiguous = Open(map + "\n#42=IFCMAPCONVERSION(#2,#40,0.,0.,0.,1.,0.,1.);");
        // Rotate the origin by 90 degrees, then translate it in millimetres.
        // A 2x map scale puts the other cupboard's nearer edge at x=0.4.
        using var rotated = Open("""
            #40=IFCPROJECTEDCRS('EPSG:28992',$,$,$,$,$,#42);
            #41=IFCMAPCONVERSION(#2,#40,161250900.,385400000.,17000.,0.,1.,2000.);
            #42=IFCSIUNIT(*,.LENGTHUNIT.,.MILLI.,.METRE.);
            """, "Rotated");
        var options = new IfcClashOptions { Geometry = new() { ExpressIds = [18], Diagnostics = GeometryDiagnosticMode.BestEffort } };
        var result = IfcClashDetector.Detect([first, rotated], options, betweenModelsOnly: true);
        var row = result.Clashes.Single();
        check(row.ElementA is { ModelId: 0, ExpressId: 18, Name: "Cupboard", IfcClass: "IFCFURNITURE" } &&
            row.ElementB is { ModelId: 1, ExpressId: 18, Name: "Rotated" } && row.ElementB.GlobalId.Length == 22 &&
            Math.Abs(row.Distance - 0.1) < 1e-6 && Math.Abs(row.Point[0] - 161250.45) < 1e-6 &&
            result.ReaderReports.Count == 2 && result.ReaderReports.All(r => r != null), result.RawJson);
        check(IfcClashDetector.Detect([first, far], options).Clashes.Count == 0, "different map origins");
        foreach (var other in new[] { local, mismatch, invalid, ambiguous })
        {
            try
            {
                IfcClashDetector.Detect([first, other], options);
                throw new Exception("Expected incompatible georeferencing");
            }
            catch (IfcException ex) when (ex.Message.Contains("georeferencing")) { }
            check(IfcClashDetector.Detect([first, other], options, alignment: IfcClashAlignment.Local)
                .Clashes.Count == 1, "explicit local alignment");
        }
        var all = IfcClashDetector.Detect([local, local]);
        var cross = IfcClashDetector.Detect([local, local], betweenModelsOnly: true);
        check(all.Clashes.Count == cross.Clashes.Count + 2 && cross.Work < all.Work &&
            cross.Clashes.All(c => c.ElementA.ModelId != c.ElementB.ModelId) &&
            cross.Clashes.Count(c => Math.Abs(c.Distance - 0.0011) < 1e-7) == 2, "precise cross-reader offsets");
        var capped = IfcClashDetector.Detect([local, local, local], new() { MaxClashes = 1 }, betweenModelsOnly: true);
        check(capped.Partial && capped.Clashes.Count == 1, "one findings limit across the federation");
        try
        {
            IfcClashDetector.Detect([local, local], new() { WorkBudget = cross.Work - 1 }, betweenModelsOnly: true);
            throw new Exception("Expected a shared work limit");
        }
        catch (IfcException ex) when (ex.Message.Contains("WorkBudget")) { }
        try
        {
            IfcClashDetector.Detect([local, local], new() { RepresentationA = "Body" });
            throw new Exception("Expected rejection of side-specific selectors");
        }
        catch (ArgumentException) { }
        // Two coincident bins 20 km away and a 1.1 mm near-origin overlap.
        // Put the distant products first in both file and EXPRESS ID order.
        var bin = fixture.Split('\n').Single(line => line.StartsWith("#27="));
        foreach (var farFirst in new[] { false, true })
        {
            var bins = bin + "\n" + bin.Replace("#27=", "#28=").Replace("0027'", "0028'");
            var text = farFirst
                ? fixture.Replace(bin, "").Replace("#18=", bins.Replace("#27=", "#13=").Replace("#28=", "#14=") + "\n#18=")
                : fixture.Replace(bin, bins);
            using var mixed = IfcModel.Open(Encoding.UTF8.GetBytes(text));
            foreach (var rebase in new[] { false, true })
            {
                var settings = new IfcClashOptions { Geometry = new() {
                    CoordinateToOrigin = rebase, Diagnostics = GeometryDiagnosticMode.BestEffort } };
                var strict = mixed.DetectClashes(options: settings with { Geometry = settings.Geometry with {
                    Diagnostics = GeometryDiagnosticMode.Strict, ExpressIds = farFirst ? [13, 14] : [27, 28] } });
                check(Math.Abs(strict.Clashes.Single().Distance - 0.1) < 1e-7, "strict distant pair");
                var single = mixed.DetectClashes(options: settings);
                var pair = IfcClashDetector.Detect([mixed, mixed], settings, betweenModelsOnly: true);
                check(single.GeometryReport?.Counts.GetProperty("exported_products").GetInt32() == 4 &&
                    pair.ReaderReports.All(r => r?.Counts.GetProperty("exported_products").GetInt32() == 4),
                    "private clash frame retains both near and distant products");
                foreach (var hits in new[] { single.Clashes, pair.Clashes })
                {
                    var near = hits.Single(h => h.ElementA.ExpressId == 18 && h.ElementB.ExpressId == 37);
                    var distant = hits.Single(h => h.ElementA.ExpressId == (farFirst ? 13UL : 27UL) &&
                        h.ElementB.ExpressId == (farFirst ? 14UL : 28UL));
                    check(Math.Abs(near.Distance - 0.0011) < 1e-7 && Math.Abs(near.Point[0] - 0.49945) < 1e-6 &&
                        Math.Abs(distant.Distance - 0.1) < 1e-7 && Math.Abs(distant.Point[0] - 20000.001) < 1e-6,
                        "reader clashes restore world positions across a 20 km span");
                }
            }
        }
        using var hosted = Open("#44=IFCRELAGGREGATES('0000000000000000000044',$,$,$,#18,(#37));");
        var filtered = IfcClashDetector.Detect([local, hosted]);
        check(filtered.ExcludedPairs == 1 && filtered.Clashes.Count == all.Clashes.Count - 1 &&
            filtered.Clashes.Any(c => c.ElementA.ModelId == 0 && c.ElementB.ModelId == 0), "model-scoped exclusions");
    }
}
