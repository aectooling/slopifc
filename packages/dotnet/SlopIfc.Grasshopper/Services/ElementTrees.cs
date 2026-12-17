using Grasshopper.Kernel;
using Grasshopper.Kernel.Data;
using Grasshopper.Kernel.Types;
using SlopIfc.Grasshopper.Types;

namespace SlopIfc.Grasshopper.Services;

internal sealed class ElementTree
{
    internal ElementGoo[] Elements { get; }
    private readonly (GH_Path Path, int Count)[] branches;
    internal object Key => (EntityInputs.Key(Elements), string.Join("|", branches.Select(b => b.Path + ":" + b.Count)));
    internal ElementTree(IGH_DataAccess data, int input)
    {
        if (!data.GetDataTree<ElementGoo>(input, out var tree)) throw new ArgumentException("Connect IFC Elements.");
        branches = tree.Paths.Select((path, i) => (new GH_Path(path), tree.Branches[i].Count)).ToArray();
        Elements = tree.AllData(true).Cast<ElementGoo>().ToArray();
        EntityInputs.Validate(Elements);
    }
    // Geometry expands each input slot into its own mesh branch, retaining ancestor paths
    // and duplicate elements. Empty input branches also survive the expansion.
    internal GH_Path[] PerElementPaths() => branches.SelectMany(branch =>
        Enumerable.Range(0, branch.Count).Select(i => branch.Path.AppendElement(i))).ToArray();
    internal IEnumerable<GH_Path> EmptyPaths => branches.Where(b => b.Count == 0).Select(b => b.Path);
    internal GH_Structure<IGH_Goo> Aligned(IReadOnlyList<IGH_Goo?> values, int? key = null)
    {
        if (values.Count != Elements.Length) throw new InvalidOperationException("Element data lost input alignment.");
        return Aligned(branches.Select(b => (key.HasValue ? b.Path.AppendElement(key.Value) : b.Path, b.Count)).ToArray(), values.Select(v => v?.Duplicate()));
    }
    /// <summary>Flat <paramref name="values"/> back on the input <paramref name="branches"/>, in order (empty branches kept).</summary>
    internal static GH_Structure<T> Aligned<T>(IReadOnlyList<(GH_Path Path, int Count)> branches, IEnumerable<T?> values) where T : class, IGH_Goo
    {
        var result = new GH_Structure<T>();
        using var next = values.GetEnumerator();
        foreach (var (path, count) in branches)
        {
            result.EnsurePath(path);
            for (var i = 0; i < count; i++)
            {
                if (!next.MoveNext()) throw new InvalidOperationException("Element data lost input alignment.");
                result.Append(next.Current!, path);
            }
        }
        if (next.MoveNext()) throw new InvalidOperationException("Element data lost input alignment.");
        return result;
    }
    internal GH_Structure<IGH_Goo> PerElement(IReadOnlyList<PropertyRow[]> rows, Func<PropertyRow, IGH_Goo?> select)
    {
        var result = new GH_Structure<IGH_Goo>();
        var index = 0;
        foreach (var branch in branches)
        {
            if (branch.Count == 0) result.EnsurePath(branch.Path);
            for (var i = 0; i < branch.Count; i++)
            {
                var path = branch.Path.AppendElement(i);
                result.EnsurePath(path);
                foreach (var row in rows[index++]) result.Append(select(row)!, path);
            }
        }
        return result;
    }
    internal (GH_Structure<IGH_Goo> Matched, GH_Structure<IGH_Goo> Rejected, GH_Structure<IGH_Goo> Mask) FilterOutputs(bool[] mask)
    {
        if (mask.Length != Elements.Length) throw new InvalidOperationException("Element mask lost input alignment.");
        var matched = new GH_Structure<IGH_Goo>();
        var rejected = new GH_Structure<IGH_Goo>();
        var flags = new GH_Structure<IGH_Goo>();
        var index = 0;
        foreach (var branch in branches)
        {
            matched.EnsurePath(branch.Path);
            rejected.EnsurePath(branch.Path);
            flags.EnsurePath(branch.Path);
            for (var i = 0; i < branch.Count; i++, index++)
            {
                var output = mask[index] ? matched : rejected;
                output.Append(Elements[index].Duplicate(), branch.Path);
                flags.Append(new GH_Boolean(mask[index]), branch.Path);
            }
        }
        return (matched, rejected, flags);
    }
}
