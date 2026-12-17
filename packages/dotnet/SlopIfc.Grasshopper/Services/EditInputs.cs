using Grasshopper.Kernel.Data;
using Grasshopper.Kernel.Types;
using SlopIfc.Grasshopper.Types;

namespace SlopIfc.Grasshopper.Services;

/// <summary>One input of an edit component and its tree.</summary>
internal sealed record EditInput(string Name, GH_Structure<IGH_Goo> Tree, bool Optional = false);

/// <summary>Tree alignment for edit components (section 4): inputs with more than one branch need
/// identical path sets and are matched by path; an input with one branch is broadcast to every
/// branch. Within a branch, Elements has n items and every other input one item (broadcast) or n.</summary>
internal static class EditAlignment
{
    internal sealed record Branch(GH_Path Path, IGH_Goo?[][] Rows);

    /// <summary>Rows of <paramref name="inputs"/> (Elements first), one per element, in branch order.</summary>
    internal static Branch[] Align(IReadOnlyList<EditInput> inputs)
    {
        var elements = inputs[0];
        if (elements.Tree.PathCount == 0) return [];
        var multi = inputs.Where(input => input.Tree.PathCount > 1).ToArray();
        GH_Path[] paths;
        if (multi.Length == 0) paths = [elements.Tree.Paths[0]];
        else
        {
            paths = [.. multi[0].Tree.Paths];
            var expected = paths.Select(p => p.ToString()).ToHashSet(StringComparer.Ordinal);
            foreach (var input in multi.Skip(1))
            {
                var actual = input.Tree.Paths.Select(p => p.ToString()).ToHashSet(StringComparer.Ordinal);
                if (!expected.SetEquals(actual))
                    throw new ArgumentException($"{input.Name} has {Count(input.Tree.PathCount, "branch")} and {multi[0].Name} has " +
                        $"{Count(multi[0].Tree.PathCount, "branch")} with different paths. Inputs with more than one branch need the same paths.");
            }
        }
        var result = new Branch[paths.Length];
        for (var b = 0; b < paths.Length; b++)
        {
            var path = paths[b];
            var items = inputs.Select(input => BranchOf(input, path)).ToArray();
            var n = items[0].Count;
            for (var i = 1; i < inputs.Count; i++)
            {
                var count = items[i].Count;
                if (count == 1 || count == n || (count == 0 && inputs[i].Optional)) continue;
                throw new ArgumentException($"{inputs[i].Name} has {Count(count, "item")} in branch {path} and {inputs[0].Name} has {n}. " +
                    $"Give {inputs[i].Name} one item or one per element.");
            }
            var rows = new IGH_Goo?[n][];
            for (var r = 0; r < n; r++)
                rows[r] = items.Select(list => list.Count == 0 ? null : list[list.Count == 1 ? 0 : r]).ToArray();
            result[b] = new(path, rows);
        }
        return result;
    }

    private static IList<IGH_Goo> BranchOf(EditInput input, GH_Path path)
    {
        var tree = input.Tree;
        if (tree.PathCount == 0) return [];
        if (tree.PathCount == 1) return tree.Branches[0];
        return tree.PathExists(path) ? tree[path] : [];
    }

    private static string Count(int count, string noun) => count == 1 ? $"1 {noun}" : $"{count} {(noun == "branch" ? "branches" : noun + "s")}";
}

/// <summary>Conversions from Grasshopper data to edit targets and values.</summary>
internal static class EditValues
{
    /// <summary>The target of <paramref name="element"/>: its GlobalId and, for an element of an opened
    /// file, the source-bound local target that picks it among duplicate GlobalIds.</summary>
    internal static (IfcEditTarget Target, string? Type, string? Name) Target(IGH_Goo element, string input)
    {
        if (element is ElementGoo { Value: { } reference } goo)
        {
            if (!goo.IsValid) throw new InvalidOperationException(goo.IsValidWhyNot);
            var digest = Convert.FromHexString(reference.Session.SourceDigest);
            var guid = reference.GlobalId is { Length: 22 } valid ? valid : null;
            return (new(guid, new IfcLocalTarget(digest, reference.ExpressId)), reference.ConcreteType, reference.Name);
        }
        var text = element.ScriptVariable() as string ?? (element is GH_String s ? s.Value : null);
        if (text is { } globalId && globalId.Trim().Length == 22) return (new(globalId.Trim()), null, null);
        throw new ArgumentException($"{input} needs IFC Elements or 22-character GlobalIds; got {element.TypeName} \"{element}\".");
    }

    /// <summary>A Set Property value: Text, Boolean, Integer or a finite Number.</summary>
    internal static IfcEditValue Property(IGH_Goo value, string input) => Scalar(value, input);

    /// <summary>A Set Attribute value. Text spelled .X. is an enumeration, as is any text for
    /// PredefinedType. Empty text clears the attribute when <paramref name="clearEmpty"/> is set.</summary>
    internal static IfcEditValue Attribute(IGH_Goo value, string attribute, bool clearEmpty, string input)
    {
        if (Text(value) is { } text)
        {
            if (text.Length == 0 && clearEmpty) return IfcEditValue.Omitted;
            var trimmed = text.Trim();
            if (trimmed.Length > 2 && trimmed[0] == '.' && trimmed[^1] == '.' && Identifier(trimmed[1..^1])) return IfcEditValue.Enumeration(trimmed);
            if (attribute.Equals("PredefinedType", StringComparison.OrdinalIgnoreCase) && Identifier(trimmed)) return IfcEditValue.Enumeration(trimmed);
            return IfcEditValue.Text(text);
        }
        return Scalar(value, input);
    }

    private static IfcEditValue Scalar(IGH_Goo value, string input) => value.ScriptVariable() switch
    {
        string text => IfcEditValue.Text(text),
        bool flag => IfcEditValue.Boolean(flag),
        int integer => IfcEditValue.Integer(integer),
        long integer => IfcEditValue.Integer(integer),
        double real when double.IsFinite(real) => IfcEditValue.Real(real),
        double => throw new ArgumentException($"value_kind: {input} holds a number that is not finite. Edits need finite numbers."),
        _ => throw new ArgumentException($"{input} needs Text, Boolean, Integer or Number values; got {value.TypeName}."),
    };

    private static string? Text(IGH_Goo value) => value is GH_String s ? s.Value : value.ScriptVariable() as string;

    internal static bool Identifier(string text) => text.Length > 0 && char.IsAsciiLetter(text[0]) && text.All(c => char.IsAsciiLetterOrDigit(c) || c == '_');
}
