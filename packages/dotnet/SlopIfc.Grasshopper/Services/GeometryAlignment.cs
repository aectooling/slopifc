using Grasshopper.Kernel.Data;
using Grasshopper.Kernel.Types;
using SlopIfc.Grasshopper.Types;

namespace SlopIfc.Grasshopper.Services;

/// <summary>The shared Preview/Bake contract: identical paths, one identity per slot or per branch.</summary>
public static class GeometryAlignment
{
    public static List<ElementGoo> Elements<T>(GH_Structure<ElementGoo> elements, GH_Structure<T> geometry)
        where T : IGH_Goo
    {
        if (elements.PathCount != geometry.PathCount)
            throw new ArgumentException("Elements and geometry must have matching tree paths.");
        var flat = new List<ElementGoo>(geometry.DataCount);
        for (var b = 0; b < geometry.PathCount; b++)
        {
            var path = geometry.Paths[b]; var count = geometry.Branches[b].Count;
            if (!elements.Paths[b].IsCoincident(path))
                throw new ArgumentException($"Elements is missing geometry branch {path}.");
            var branch = elements.Branches[b];
            if (branch.Count != count && !(branch.Count == 1 && count > 0))
                throw new ArgumentException($"Elements at {path} must have one item per geometry slot, or one per element branch.");
            for (var i = 0; i < count; i++) flat.Add(branch[branch.Count == 1 ? 0 : i]);
        }
        EntityInputs.Validate(flat);
        return flat;
    }

    public static void SameShape<T, U>(GH_Structure<T> a, GH_Structure<U> b, string name)
        where T : IGH_Goo where U : IGH_Goo
    {
        if (a.PathCount != b.PathCount || Enumerable.Range(0, a.PathCount).Any(i =>
            !a.Paths[i].IsCoincident(b.Paths[i]) || a.Branches[i].Count != b.Branches[i].Count))
            throw new ArgumentException(name + " must match geometry paths and item counts.");
    }
}
