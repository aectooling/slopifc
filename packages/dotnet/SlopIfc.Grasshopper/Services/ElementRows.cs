using System.Globalization;
using Grasshopper.Kernel.Types;

namespace SlopIfc.Grasshopper.Services;

public sealed record PropertyRow(string Set, string Key, IGH_Goo? Value, string Unit, string Source)
{
    public string QualifiedKey => Set + "." + Key;
}
public sealed record ElementSemantics(PropertyRow[] Rows, string Status);

/// <summary>A requested property key: <c>Material</c>, a qualified <c>Set.Key</c> or a bare key.</summary>
internal readonly record struct PropertyKey(string Text)
{
    internal const string Material = "Material";
    internal bool IsMaterial { get; } = Text.Equals(Material, StringComparison.OrdinalIgnoreCase);
    internal bool IsQualified { get; } = Text.Contains('.');

    internal bool InSet(string set) => IsMaterial ? set == Material
        : !IsQualified || Text.Length > set.Length && Text[set.Length] == '.' && Text.StartsWith(set, StringComparison.OrdinalIgnoreCase);
    /// <summary>Whether a property of this name in a set that <see cref="InSet"/> accepts is meant, or holds the one that is.</summary>
    internal bool Leads(string set, string property)
    {
        var rest = Text.AsSpan(IsQualified ? set.Length + 1 : 0);
        return rest.StartsWith(property, StringComparison.OrdinalIgnoreCase) && (rest.Length == property.Length || rest[property.Length] == '.');
    }
    /// <summary>Whether <paramref name="key"/> is the one meant in a set that <see cref="InSet"/> accepts.</summary>
    internal bool Matches(string set, string key) => IsMaterial ||
        Text.AsSpan(IsQualified ? set.Length + 1 : 0).Equals(key, StringComparison.OrdinalIgnoreCase);
}

/// <summary>The property, quantity and material rows of every product of one model, made on request from one
/// property table. Occurrence rows come first, then those of each type; both list properties, quantities and
/// materials, each in the order of their records. Immutable, and independent of the native model.</summary>
internal sealed class ElementRows
{
    private readonly record struct Link(ulong Target, ulong Relationship);

    private readonly IfcPropertyTable table;
    private readonly bool setPoints;
    private readonly Dictionary<ulong, int> products;
    // The table's assignments, sorted within each product as the rows are.
    private readonly IfcTableAssignment[] assignments;
    private readonly string[] setNames, propertyNames, units;
    private readonly bool[] partialSets;
    private readonly Dictionary<ulong, List<Link>> types, materials;
    private readonly Dictionary<ulong, (string Key, string Name)[]> materialNames;
    private readonly Dictionary<ulong, (string Status, ulong? Id)> projects;
    private readonly Dictionary<ulong, Dictionary<string, List<string>>> projectUnits;
    // References of a damaged set or complex property that the table leaves out.
    private readonly Dictionary<ulong, List<(string Name, string Status)>> lost;

    /// <summary>Reads what the table does not hold. Runs inside a session read.</summary>
    internal ElementRows(IfcPropertyTable table, ModelReader model, ModelSession session, CancellationToken token)
    {
        this.table = table;
        setPoints = !model.Schema.StartsWith("IFC2X3", StringComparison.OrdinalIgnoreCase);
        lost = table.Skipped == 0 ? [] : Lost(table, model, token);
        var names = new Dictionary<IfcText, string>();
        string Name(IfcText text, uint type, ulong id)
        {
            if (text.Length == 0) return table.GetSymbol(type) + " #" + id.ToString(CultureInfo.InvariantCulture);
            if (!names.TryGetValue(text, out var name)) names[text] = name = table.GetString(text);
            return name;
        }
        setNames = new string[table.Sets.Length];
        partialSets = new bool[setNames.Length];
        for (var i = 0; i < setNames.Length; i++)
        {
            ref readonly var set = ref table.Sets[i];
            setNames[i] = Name(set.Name, set.Type, set.ExpressId);
            // The attributes of a predefined set are not interpreted.
            partialSets[i] = set.Kind == IfcTableSetKind.Predefined || lost.ContainsKey(set.ExpressId) || Unreadable(table.Members(set));
        }
        propertyNames = new string[table.Properties.Length];
        for (var i = 0; i < propertyNames.Length; i++)
        {
            ref readonly var property = ref table.Properties[i];
            propertyNames[i] = Name(property.Name, property.Type, property.ExpressId);
        }

        // Express ids need not follow the order of the records.
        var records = new[] { "IfcPropertySetDefinition", "IfcTypeObject", "IfcRelDefines" }.Select(type => model.QueryType(type)).ToArray();
        var order = new Dictionary<ulong, int>(records.Sum(list => list.Count));
        foreach (var list in records)
            foreach (var record in list) order.TryAdd(record.ExpressId, order.Count + 1);
        int Order(ulong id) => order.GetValueOrDefault(id); // 0, the product itself as an owner, comes first.
        var setOrder = new int[setNames.Length];
        for (var i = 0; i < setOrder.Length; i++) // Quantities come after all properties.
            setOrder[i] = Order(table.Sets[i].ExpressId) + (table.Sets[i].Kind == IfcTableSetKind.Quantities ? order.Count + 1 : 0);

        assignments = table.Assignments.ToArray();
        products = new(table.Products.Length);
        for (var i = 0; i < table.Products.Length; i++) products[table.Products[i].ExpressId] = i;
        Parallel.For(0, products.Count, new ParallelOptions { CancellationToken = token }, i =>
        {
            ref readonly var product = ref table.Products[i];
            assignments.AsSpan((int)product.FirstAssignment, (int)product.AssignmentCount).Sort(Compare);
        });
        int Compare(IfcTableAssignment a, IfcTableAssignment b)
        {
            if (a.TypeId != b.TypeId) return Order(a.TypeId).CompareTo(Order(b.TypeId));
            if (a.TypeId != 0 && a.RelationshipId != b.RelationshipId) return Order(a.RelationshipId).CompareTo(Order(b.RelationshipId));
            var compared = setOrder[a.Set].CompareTo(setOrder[b.Set]);
            return compared != 0 ? compared : Order(a.RelationshipId).CompareTo(Order(b.RelationshipId));
        }

        Dictionary<ulong, List<Link>> Links(string relation, string subjects, string target)
        {
            var result = new Dictionary<ulong, List<Link>>();
            foreach (var (relationship, subject, related) in model.Relations(relation, subjects, target, token))
            {
                if (!result.TryGetValue(subject, out var links)) result[subject] = links = [];
                if (!links.Contains(new(related, relationship))) links.Add(new(related, relationship));
            }
            foreach (var links in result.Values)
                links.Sort((a, b) => (Order(a.Target), a.Target, Order(a.Relationship), a.Relationship).CompareTo((Order(b.Target), b.Target, Order(b.Relationship), b.Relationship)));
            return result;
        }
        types = Links("IfcRelDefinesByType", "RelatedObjects", "RelatingType");
        materials = Links("IfcRelAssociatesMaterial", "RelatedObjects", "RelatingMaterial");
        materialNames = [];
        foreach (var material in materials.Values.SelectMany(links => links).Select(link => link.Target).Distinct())
            materialNames.Add(material, session.MaterialNames(material, token));

        units = new string[table.Units.Length];
        for (var i = 0; i < units.Length; i++)
        {
            ref readonly var unit = ref table.Units[i];
            units[i] = table.GetSymbol(unit.Type) is "IfcMonetaryUnit" and var type ? type + " #" + unit.ExpressId.ToString(CultureInfo.InvariantCulture)
                : session.FormatUnit(EntityInputs.Resolve(model, unit.ExpressId), token);
        }
        projects = new(products.Count);
        projectUnits = [];
        foreach (var project in model.QueryType("IfcProject", false))
        {
            projects[project.ExpressId] = ("complete", project.ExpressId);
            var known = projectUnits[project.ExpressId] = new(StringComparer.OrdinalIgnoreCase);
            foreach (var (dimension, unit) in session.ProjectUnits(project, token))
            {
                if (dimension.Length == 0) continue;
                if (!known.TryGetValue(dimension, out var candidates)) known[dimension] = candidates = [];
                candidates.Add(session.FormatUnit(unit, token));
            }
        }
        var spatial = session.GetSpatialIndex(token);
        foreach (var id in products.Keys) FindProject(id);

        // Follow only unambiguous containment and aggregation; never guess a project.
        (string, ulong?) FindProject(ulong id)
        {
            if (projects.TryGetValue(id, out var found)) return found;
            projects[id] = ("cycle", null);
            var parents = spatial.SpatialParents(id).Take(2).ToArray();
            return projects[id] = parents.Length == 0 ? ("missing", null) : parents.Length > 1 ? ("ambiguous", null) : FindProject(parents[0]);
        }
    }

    private static Dictionary<ulong, List<(string, string)>> Lost(IfcPropertyTable table, ModelReader model, CancellationToken token)
    {
        var result = new Dictionary<ulong, List<(string, string)>>();
        var known = new HashSet<ulong>();
        var owners = new List<ulong>();
        foreach (ref readonly var set in table.Sets) if (set.Kind != IfcTableSetKind.Predefined) owners.Add(set.ExpressId);
        foreach (ref readonly var property in table.Properties)
        {
            known.Add(property.ExpressId);
            if (property.Kind == IfcPropertyKind.Complex) owners.Add(property.ExpressId);
        }
        foreach (var (owner, member) in model.References(owners.ToArray(), ["HasProperties", "Quantities", "HasQuantities"], token))
        {
            if (known.Contains(member)) continue;
            if (!result.TryGetValue(owner, out var members)) result[owner] = members = [];
            var type = model.Find(member)?.TypeName;
            members.Add((type + " #" + member.ToString(CultureInfo.InvariantCulture), type is null ? "missing" : "wrong_type"));
        }
        return result;
    }

    private bool Unreadable(ReadOnlySpan<uint> members)
    {
        foreach (var member in members)
        {
            ref readonly var property = ref table.Properties[(int)member];
            if (Unreadable(property) || lost.ContainsKey(property.ExpressId) || Unreadable(table.Members(property))) return true;
        }
        return false;
    }
    private bool Unreadable(in IfcTableProperty property)
    {
        var attributes = Attributes(property);
        for (var i = 0; i < attributes.Length; i++) if (table.Values(property)[i].Kind == IfcTableValueKind.Missing) return true;
        return false;
    }

    private static readonly string[] Single = ["NominalValue"], Enumerated = ["EnumerationValues"], Listed = ["ListValues"],
        Bounded = ["UpperBoundValue", "LowerBoundValue", "SetPointValue"], Tabular = ["DefiningValues", "DefinedValues"], Quantity = ["Value"];
    /// <summary>The attributes that have a row, in the order of the table's values.</summary>
    private ReadOnlySpan<string> Attributes(in IfcTableProperty property) => property.Kind switch
    {
        IfcPropertyKind.Single => Single,
        IfcPropertyKind.Enumerated => Enumerated,
        IfcPropertyKind.List => Listed,
        IfcPropertyKind.Bounded => setPoints ? Bounded : Bounded.AsSpan(0, 2), // IFC2X3 has no set point.
        IfcPropertyKind.Table => Tabular,
        IfcPropertyKind.Quantity => Quantity,
        _ => [],
    };

    /// <summary>For each set, whether it can hold <paramref name="key"/>. Give it to <see cref="Read"/>.</summary>
    internal bool[] Holders(PropertyKey key)
    {
        var holders = new bool[setNames.Length];
        for (var i = 0; i < holders.Length; i++)
        {
            if (!key.InSet(setNames[i])) continue;
            ref readonly var set = ref table.Sets[i];
            holders[i] = set.Kind == IfcTableSetKind.Predefined || lost.ContainsKey(set.ExpressId);
            foreach (var member in table.Members(set)) holders[i] |= key.Leads(setNames[i], propertyNames[member]);
        }
        return holders;
    }

    /// <summary>The rows of one element, or only those of the key <paramref name="wanted"/> and its <paramref name="holders"/>.</summary>
    internal ElementSemantics Read(ulong id, bool includeType, PropertyKey? wanted = null, bool[]? holders = null)
    {
        if (!products.TryGetValue(id, out var index)) return new([], "wrong_type; project: missing");
        ref readonly var product = ref table.Products[index];
        var assigned = assignments.AsSpan((int)product.FirstAssignment, (int)product.AssignmentCount);
        var project = projects[id];
        var known = project.Id is { } projectId ? projectUnits[projectId] : null;
        var rows = new List<PropertyRow>();
        var partial = false;
        Owner(ref assigned, id, default);
        var typed = types.GetValueOrDefault(id);
        if (includeType && typed is not null) foreach (var type in typed) Owner(ref assigned, type.Target, type);
        var status = typed is not null && typed.Any(type => type.Target != typed[0].Target) ? "ambiguous" : partial ? "partial" : "complete";
        return new(rows.ToArray(), $"{status}; project: {project.Status}");

        void Owner(ref Span<IfcTableAssignment> assigned, ulong owner, Link type)
        {
            string Source(ulong relationship) => (type.Target == 0 ? "occurrence" : "type") + "; owner #" + owner.ToString(CultureInfo.InvariantCulture) +
                (relationship == 0 ? "" : "; relationship #" + relationship.ToString(CultureInfo.InvariantCulture)) +
                (type.Target == 0 ? "" : "; type relationship #" + type.Relationship.ToString(CultureInfo.InvariantCulture));
            for (; assigned.Length > 0 && assigned[0].TypeId == type.Target && (type.Target == 0 || assigned[0].RelationshipId == type.Relationship); assigned = assigned[1..])
            {
                var set = (int)assigned[0].Set;
                partial |= partialSets[set];
                if (holders?[set] == false) continue;
                var relationship = type.Target == 0 ? assigned[0].RelationshipId : 0;
                if (table.Sets[set].Kind == IfcTableSetKind.Predefined) Predefined(set, () => Source(relationship));
                else
                {
                    foreach (var member in table.Members(table.Sets[set])) Property((int)member, setNames[set], "", () => Source(relationship));
                    Missing(table.Sets[set].ExpressId, setNames[set], "", () => Source(relationship));
                }
            }
            if (wanted?.InSet(PropertyKey.Material) == false || !materials.TryGetValue(owner, out var links)) return;
            foreach (var link in links)
                foreach (var (key, name) in materialNames[link.Target])
                    if (wanted?.Matches(PropertyKey.Material, key) != false)
                        rows.Add(new(PropertyKey.Material, key, new GH_String(name), "", Source(link.Relationship)));
        }

        void Property(int at, string set, string parent, Func<string> source)
        {
            ref readonly var property = ref table.Properties[at];
            var key = parent.Length == 0 ? propertyNames[at] : parent + "." + propertyNames[at];
            var attributes = Attributes(property);
            for (var i = 0; i < attributes.Length; i++)
            {
                var name = attributes.Length > 1 ? key + "." + attributes[i] : key;
                if (wanted?.Matches(set, name) == false) continue;
                var unit = property.Kind == IfcPropertyKind.Table && i == 1 ? property.DefinedUnit : property.Unit;
                rows.Add(Row(set, name, table.Values(property)[i], unit, property.Kind == IfcPropertyKind.Quantity ? table.GetSymbol(property.Type) : "",
                    source() + (Unreadable(property) ? "; extraction: malformed" : "")));
            }
            foreach (var member in table.Members(property)) Property((int)member, set, key, source);
            Missing(property.ExpressId, set, key, source);
        }

        void Missing(ulong owner, string set, string parent, Func<string> source)
        {
            if (!lost.TryGetValue(owner, out var members)) return;
            foreach (var (name, status) in members)
            {
                var key = parent.Length == 0 ? name : parent + "." + name;
                if (wanted?.Matches(set, key) != false) rows.Add(new(set, key, null, "", source() + "; extraction: " + status));
            }
        }

        void Predefined(int at, Func<string> source)
        {
            var set = setNames[at];
            var values = new List<int>();
            foreach (var member in table.Members(table.Sets[at]))
                if (propertyNames[member].EndsWith("Value", StringComparison.Ordinal) || propertyNames[member].EndsWith("Values", StringComparison.Ordinal)) values.Add((int)member);
            var note = source() + "; extraction: unsupported";
            if (values.Count == 0 && wanted?.Matches(set, set) != false) rows.Add(new(set, set, null, "", note));
            foreach (var value in values)
            {
                var name = values.Count > 1 ? set + "." + propertyNames[value] : set;
                if (wanted?.Matches(set, name) != false) rows.Add(Row(set, name, table.Values(table.Properties[value])[0], IfcTable.None, "", note));
            }
        }

        PropertyRow Row(string set, string key, in IfcTableValue raw, uint explicitUnit, string quantity, string source)
        {
            var value = TypedValues.FromTable(table, raw);
            var unit = explicitUnit == IfcTable.None ? "" : units[explicitUnit];
            var note = "explicit unit";
            if (unit.Length == 0)
            {
                note = "no explicit unit";
                var dimension = UnitFormatting.ValueUnit(table, raw, quantity);
                if (known is not null && known.TryGetValue(dimension, out var candidates) && candidates.Count == 1)
                {
                    unit = candidates[0];
                    note = "resolved from project #" + project.Id!.Value.ToString(CultureInfo.InvariantCulture);
                }
                else if (dimension.Length > 0) note = $"project unit unresolved ({project.Status}; no unique compatible definition)";
            }
            if (value is null && TypedValues.IsUnknown(table, raw)) note += "; UNKNOWN → null";
            if (raw is { Kind: IfcTableValueKind.List, Measure: IfcTable.None }) note += "; aggregate summary (up to 32 items)";
            return new(set, key, value, unit, source + "; " + note);
        }
    }
}
