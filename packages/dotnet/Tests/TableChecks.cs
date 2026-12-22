using System.Runtime.InteropServices;
using System.Text;

namespace SlopIfc;

/// <summary>Compares property tables with the semantic batch of the same selection, value by value.
/// The two readers share no extraction code, so this is the correctness check of the table.</summary>
public static class TableChecks
{
    private static readonly string[] CommonSkipped = ["Name", "Description", "Specification"];
    // Attribute of each value row, by kind; the batch names attributes, the table orders them.
    private static readonly Dictionary<IfcPropertyKind, string[]> Fields = new()
    {
        [IfcPropertyKind.Single] = ["NominalValue"],
        [IfcPropertyKind.Enumerated] = ["EnumerationValues", "EnumerationReference"],
        [IfcPropertyKind.List] = ["ListValues"],
        [IfcPropertyKind.Bounded] = ["UpperBoundValue", "LowerBoundValue", "SetPointValue", "Description"],
        [IfcPropertyKind.Table] = ["DefiningValues", "DefinedValues", "Expression", "CurveInterpolation", "Description"],
        [IfcPropertyKind.Reference] = ["PropertyReference", "UsageName", "Description"],
        [IfcPropertyKind.Complex] = ["UsageName", "Description"],
        [IfcPropertyKind.ComplexQuantity] = ["Discrimination", "Quality", "Usage", "Description"],
    };

    private static void Assert(bool condition, string message) { if (!condition) throw new Exception("property table: " + message); }

    /// <summary>Returns the number of properties compared, once for every place that holds one.</summary>
    public static long SameAsBatch(IfcPropertyTable table, IfcSemanticBatch batch)
    {
        long compared = 0;
        var products = table.Products;
        Assert(products.Length == batch.ProductCount, $"{products.Length} products, batch has {batch.ProductCount}");
        for (var p = 0; p < products.Length; p++)
        {
            var expected = batch.Product(p);
            var where = $"product #{expected.ExpressId}";
            Assert(products[p].ExpressId == expected.ExpressId, where);
            var assignments = table.AssignmentsOf(products[p]);
            // The batch orders sets by record and the table by precedence, so match them by provenance.
            var rows = new Dictionary<(ulong Type, ulong Relationship, ulong Set), uint>();
            foreach (var row in assignments)
                Assert(row.Product == p && rows.TryAdd((row.TypeId, row.RelationshipId, table.Sets[(int)row.Set].ExpressId), row.Set), where + ": repeated assignment");
            for (var a = 0; a < expected.AssignmentCount; a++)
            {
                var assignment = expected.Assignment(a);
                if (assignment.Kind == "material") continue;
                var inherited = assignment.Origin == "type";
                var key = (inherited ? assignment.OwnerId : 0, (inherited ? assignment.TypeRelationshipId : assignment.RelationshipId) ?? 0, assignment.Definition.ExpressId);
                Assert(rows.Remove(key, out var set), where + ": provenance");
                compared += SameSet(table, table.Sets[(int)set], assignment.Definition, assignment.Kind, where);
            }
            Assert(rows.Count == 0, where + ": too many assignments");
        }
        return compared;
    }

    private static long SameSet(IfcPropertyTable table, in IfcTableSet set, IfcSemanticNode node, string kind, string where)
    {
        where += $" set #{node.ExpressId}";
        Assert(set.ExpressId == node.ExpressId && table.GetSymbol(set.Type) == node.TypeName && SameText(table, set.Name, Attribute(node, "Name")), where);
        Assert(set.Kind == IfcTableSetKind.Quantities == (kind == "quantity_set"), where + ": kind");
        var members = table.Members(set);
        if (set.Kind != IfcTableSetKind.Predefined) return SameMembers(table, members, node, set.Kind == IfcTableSetKind.Quantities ? "Quantities" : "HasProperties", where);
        // The attributes after GlobalId, OwnerHistory, Name and Description.
        Assert(members.Length == node.AttributeCount - 4, where + ": attributes");
        for (var i = 0; i < members.Length; i++)
        {
            var property = table.Properties[(int)members[i]];
            Assert(property.Kind == IfcPropertyKind.Attribute && property.ExpressId == 0 && table.GetString(property.Name) == node.AttributeName(i + 4), where);
            SameValue(table, table.Values(property)[0], node.AttributeValue(i + 4), where + "." + node.AttributeName(i + 4));
        }
        return members.Length;
    }

    private static long SameMembers(IfcPropertyTable table, ReadOnlySpan<uint> members, IfcSemanticNode node, string attribute, string where)
    {
        long compared = 0;
        var next = 0;
        for (var c = 0; c < node.ChildCount; c++)
        {
            if (node.ChildAttribute(c) != attribute) continue;
            Assert(next < members.Length, where + ": too few members");
            compared += SameProperty(table, table.Properties[(int)members[next++]], node.Child(c), where);
        }
        Assert(next == members.Length, where + ": too many members");
        return compared;
    }

    private static long SameProperty(IfcPropertyTable table, in IfcTableProperty property, IfcSemanticNode node, string where)
    {
        where += $" property #{node.ExpressId}";
        Assert(node.Status == "complete", where + ": batch status " + node.Status);
        Assert(property.ExpressId == node.ExpressId && table.GetSymbol(property.Type) == node.TypeName && SameText(table, property.Name, Attribute(node, "Name")), where);
        var quantity = property.Kind == IfcPropertyKind.Quantity;
        var fields = quantity ? [node.AttributeName(3)] : Fields[property.Kind];
        var values = table.Values(property);
        Assert(values.Length == fields.Length, where + ": value count");
        for (var i = 0; i < fields.Length; i++)
        {
            var at = Find(node, fields[i]);
            if (at < 0) Assert(values[i].Kind == IfcTableValueKind.Missing, $"{where}: {fields[i]} is not in this schema");
            else SameValue(table, values[i], node.AttributeValue(at), where + "." + fields[i]);
        }
        // Every other attribute the batch has must be one the table documents as left out or holds elsewhere.
        for (var i = 0; i < node.AttributeCount; i++)
        {
            var name = node.AttributeName(i);
            Assert(fields.Contains(name) || CommonSkipped.Contains(name) || name is "Unit" or "DefiningUnit" or "DefinedUnit" or "HasProperties" or "HasQuantities" ||
                (quantity && name == "Formula"), $"{where}: {name} is not covered");
        }
        if (property.Kind == IfcPropertyKind.Enumerated)
            SameUnit(table, property.Unit, Child(node, "EnumerationReference") is { } enumeration ? Child(enumeration, "Unit") : null, where);
        else SameUnit(table, property.Unit, Child(node, "Unit") ?? Child(node, "DefiningUnit"), where);
        SameUnit(table, property.DefinedUnit, Child(node, "DefinedUnit"), where);
        return 1 + property.Kind switch
        {
            IfcPropertyKind.Complex => SameMembers(table, table.Members(property), node, "HasProperties", where),
            IfcPropertyKind.ComplexQuantity => SameMembers(table, table.Members(property), node, "HasQuantities", where),
            _ => 0,
        };
    }

    private static void SameUnit(IfcPropertyTable table, uint unit, IfcSemanticNode? expected, string where)
    {
        Assert(expected.HasValue == (unit != IfcTable.None), where + ": unit");
        if (expected is not { } node) return;
        var row = table.Units[(int)unit];
        Assert(row.ExpressId == node.ExpressId && table.GetSymbol(row.Type) == node.TypeName, where + ": unit record");
        var name = node.TypeName switch { "IFCDERIVEDUNIT" => "UserDefinedType", "IFCMONETARYUNIT" => "Currency", _ => "Name" };
        Assert(SameText(table, row.UnitType, Attribute(node, "UnitType")) && SameText(table, row.Prefix, Attribute(node, "Prefix")) &&
            SameText(table, row.Name, Attribute(node, name)), where + ": unit names");
    }

    private static int Find(IfcSemanticNode node, string name)
    {
        for (var i = 0; i < node.AttributeCount; i++) if (node.AttributeName(i) == name) return i;
        return name == "Description" ? Find(node, "Specification") : -1;
    }
    private static IfcSemanticValue? Attribute(IfcSemanticNode node, string name) => Find(node, name) is >= 0 and var at ? node.AttributeValue(at) : null;
    private static IfcSemanticNode? Child(IfcSemanticNode node, string attribute)
    {
        for (var c = 0; c < node.ChildCount; c++) if (node.ChildAttribute(c) == attribute) return node.Child(c);
        return null;
    }
    private static bool SameText(IfcPropertyTable table, IfcText text, IfcSemanticValue? expected) => table.GetString(text) == expected?.Kind switch
    {
        IfcSemanticValueKind.String => expected.Value.Text,
        IfcSemanticValueKind.InvalidUtf8String => Encoding.UTF8.GetString(expected.Value.Bytes),
        IfcSemanticValueKind.Enumeration => expected.Value.Text.Trim('.'),
        _ => "",
    };

    private static void SameValue(IfcTable table, in IfcTableValue value, IfcSemanticValue? wanted, string where)
    {
        if (wanted is not { } expected) { Assert(value.Kind == IfcTableValueKind.Missing, where + ": absent"); return; }
        // The table keeps the type of a wrapper around one plain value next to that value.
        if (value.Measure != IfcTable.None)
        {
            Assert(expected.Kind == IfcSemanticValueKind.Typed && table.GetSymbol(value.Measure) == expected.Name, where + ": measure");
            if (value.Kind != IfcTableValueKind.Typed) { Assert(expected.Count == 1, where); expected = expected.Item(0); }
        }
        else Assert(expected.Kind != IfcSemanticValueKind.Typed, where + ": measure is missing");
        Assert((uint)value.Kind == (uint)expected.Kind, $"{where}: {value.Kind}, batch has {expected.Kind}");
        switch (value.Kind)
        {
            case IfcTableValueKind.Integer: Assert(value.Integer == expected.Integer, where); break;
            case IfcTableValueKind.Real: Assert(BitConverter.DoubleToInt64Bits(value.Real) == BitConverter.DoubleToInt64Bits(expected.Real), where); break;
            case IfcTableValueKind.Reference: Assert(value.ReferenceId == expected.ReferenceId, where); break;
            case IfcTableValueKind.String: Assert(table.GetString(value.Text) == expected.Text, where); break;
            case IfcTableValueKind.Enumeration: Assert(table.GetString(value.Text) == expected.Text.Trim('.'), where); break;
            case IfcTableValueKind.InvalidUtf8String: Assert(table.GetUtf8(value.Text).SequenceEqual(expected.Bytes), where); break;
            case IfcTableValueKind.Binary: Assert(value.BitLength == expected.BitLength && table.GetUtf8(value.Text).SequenceEqual(expected.Bytes), where); break;
            case IfcTableValueKind.List: case IfcTableValueKind.Typed:
                var items = table.Items(value);
                Assert(items.Length == expected.Count, where + ": items");
                for (var i = 0; i < items.Length; i++) SameValue(table, items[i], expected.Item(i), $"{where}[{i}]");
                break;
        }
    }

    /// <summary>Two tables with the same rows and text.</summary>
    public static void Same(IfcPropertyTable expected, IfcPropertyTable actual)
    {
        static void Rows<T>(ReadOnlySpan<T> left, ReadOnlySpan<T> right) where T : unmanaged =>
            Assert(MemoryMarshal.AsBytes(left).SequenceEqual(MemoryMarshal.AsBytes(right)), typeof(T).Name + " rows differ");
        Rows(expected.Products, actual.Products);
        Rows(expected.Assignments, actual.Assignments);
        Rows(expected.Sets, actual.Sets);
        Rows(expected.Properties, actual.Properties);
        Rows(expected.Units, actual.Units);
        SameValues(expected, actual);
        foreach (ref readonly var set in expected.Sets)
        {
            Assert(expected.GetUtf8(set.Name).SequenceEqual(actual.GetUtf8(set.Name)) && expected.GetSymbol(set.Type) == actual.GetSymbol(set.Type), "set text differs");
            Rows(expected.Members(set), actual.Members(set));
        }
        foreach (ref readonly var property in expected.Properties)
            Assert(expected.GetUtf8(property.Name).SequenceEqual(actual.GetUtf8(property.Name)) && expected.GetSymbol(property.Type) == actual.GetSymbol(property.Type), "property text differs");
    }
    public static void SameValues(IfcTable expected, IfcTable actual)
    {
        Assert(MemoryMarshal.AsBytes(expected.AllValues).SequenceEqual(MemoryMarshal.AsBytes(actual.AllValues)) && expected.Skipped == actual.Skipped, "values differ");
        foreach (ref readonly var value in expected.AllValues)
            Assert(expected.GetUtf8(value.Text).SequenceEqual(actual.GetUtf8(value.Text)), "text differs");
    }
}
