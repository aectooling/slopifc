namespace SlopIfc.Tests;

internal static class SchemaInspectionChecks
{
    internal static void Run(Action<bool, string> check)
    {
        foreach (var schema in new[] { IfcEditSchema.Ifc2X3, IfcEditSchema.Ifc4, IfcEditSchema.Ifc4X3 })
        {
            var old = schema == IfcEditSchema.Ifc2X3;
            var latest = schema == IfcEditSchema.Ifc4X3;
            var material = IfcEditModel.IfcAttributes(schema, "ifcmaterial")!;
            check(material.Count == (old ? 1 : 3) && material[0] is { Name: "Name", Optional: false },
                $"{schema} material layout");
            check(old || material[2] is { Name: "Category", TypeName: "IfcLabel", Optional: true },
                $"{schema} material category");
            check(IfcEditModel.IfcEntityInfo(schema, "IfcRoot") is { Abstract: true, Supertype: null },
                $"{schema} abstract root");
            check(IfcEditModel.IfcAttributes(schema, "IfcRepresentationItem") is { Count: 0 },
                $"{schema} empty declaration");
            check((IfcEditModel.IfcAttributes(schema, "IfcRoad") != null) == latest, $"{schema} road");
            check((IfcEditModel.IfcAttributes(schema, "IfcWindowStyle") != null) == !latest, $"{schema} window style");
            var stairs = IfcEditModel.IfcEntityInfo(schema, "IfcStairFlight")!;
            check(!stairs.Abstract && stairs.Supertype == (latest ? "IFCBUILTELEMENT" : "IFCBUILDINGELEMENT")
                && stairs.Attributes[8].Name == (old ? "NumberOfRiser" : "NumberOfRisers"), $"{schema} stair flight");
            var unit = IfcEditModel.IfcAttributes(schema, "IfcSIUnit")!;
            check(unit[0] is { Derived: true, Kind: "entity" }
                && unit[2] is { Optional: true, Kind: "enumeration", TypeName: "IfcSIPrefix" }, $"{schema} unit");
            var axes = IfcEditModel.IfcAttributes(schema, "IfcGrid")![7];
            check(axes is { Kind: "entity", TypeName: "IfcGridAxis" }
                && axes.Aggregates is [{ Kind: "list", Unique: true, Lower: 1, Upper: null }], $"{schema} grid axes");
            check(IfcEditModel.IfcAttributes(schema, "IfcSite")![9] is
                { TypeName: "IfcCompoundPlaneAngleMeasure", Kind: "integer", Aggregates: [{ Lower: 3, Upper: 4 }] },
                $"{schema} named aggregate");
            if (!old)
                check(IfcEditModel.IfcAttributes(schema, "IfcCartesianPointList3D")![0] is
                    { TypeName: "IfcLengthMeasure", Aggregates: [{ Lower: 1, Upper: null }, { Lower: 3, Upper: 3 }] },
                    $"{schema} nested list");
        }
    }
}
