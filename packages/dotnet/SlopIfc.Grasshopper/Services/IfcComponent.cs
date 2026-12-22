using System.Globalization;
using GH_IO.Serialization;
using Grasshopper.Kernel;
using Grasshopper.Kernel.Types;

namespace SlopIfc.Grasshopper.Services;

public abstract class IfcComponent : GH_Component
{
    protected const string ModelGroup = "1 Model";
    protected const string SelectGroup = "2 Select";
    protected const string DataGroup = "3 Data";
    protected const string CreateGroup = "4 Create";
    protected const string EditGroup = "5 Edit";
    protected const string GeometryGroup = "6 Geometry";
    protected const string DisplayGroup = "7 Display";

    private readonly GH_Exposure exposure;
    protected bool Solved { get; private set; }

    protected IfcComponent(string name, string nickname, string description, string subcategory,
        GH_Exposure exposure = GH_Exposure.primary)
        : base(name, nickname, description, "SlopIfc", subcategory)
    {
        this.exposure = exposure;
    }

    public override GH_Exposure Exposure => exposure;
    public override IEnumerable<string> Keywords => ["ifc", "slopifc"];
    protected override System.Drawing.Bitmap Icon => ComponentIcons.Get(Name);

    protected override void BeforeSolveInstance()
    {
        Solved = false;
        base.BeforeSolveInstance();
    }

    protected sealed override void SolveInstance(IGH_DataAccess data)
    {
        Solved = true;
        // Pending requests and missing results should not insert synthetic nulls.
        data.DisableGapLogic();
        try { Solve(data); }
        catch (Exception failure)
        {
            OnSolveError();
            AddRuntimeMessage(GH_RuntimeMessageLevel.Error, Failures.Describe(failure));
        }
    }

    protected abstract void Solve(IGH_DataAccess data);
    protected virtual void OnSolveError() { }

    protected TItem Single<TItem>(IGH_DataAccess data, int index) where TItem : IGH_Goo
    {
        if (!data.GetDataTree<TItem>(index, out var tree) || tree.DataCount != 1 ||
            tree.AllData(false).FirstOrDefault() is not TItem item)
            throw new ArgumentException($"Provide exactly one value for {Params.Input[index].Name}.");
        return item;
    }

    protected static List<TItem> Items<TItem>(IGH_DataAccess data, int index) where TItem : IGH_Goo =>
        data.GetDataTree<TItem>(index, out var tree) ? tree.AllData(true).Cast<TItem>().ToList() : [];

    /// <summary>The one value of an optional tree input, or null when it has none.</summary>
    protected static TItem? One<TItem>(IGH_DataAccess data, int index, string name) where TItem : class, IGH_Goo
    {
        var items = Items<TItem>(data, index);
        return items.Count switch { 0 => null, 1 => items[0], _ => throw new ArgumentException($"Provide one {name}.") };
    }

    /// <summary>Sets an unwired input's persistent value from a menu preset, with undo.</summary>
    protected void SetPreset<TGoo>(int input, TGoo value, string undo) where TGoo : class, IGH_Goo
    {
        if (Params.Input[input].SourceCount != 0) return;
        var parameter = (GH_PersistentParam<TGoo>)Params.Input[input];
        RecordUndoEvent(undo);
        parameter.PersistentData.Clear();
        parameter.PersistentData.Append(value);
        parameter.ExpireSolution(false);
        ExpireSolution(true);
    }

    /// <summary>Changes a persisted menu option, with undo, and re-solves when it changed.</summary>
    protected void SetOption<T>(ref T field, T value, string undo)
    {
        if (EqualityComparer<T>.Default.Equals(field, value)) return;
        RecordUndoEvent(undo);
        field = value;
        ExpireSolution(true);
    }

    /// <summary>A persisted enum option (saved as its integer), else <paramref name="fallback"/>.</summary>
    protected static T ReadEnum<T>(GH_IReader reader, string key, T fallback) where T : struct, Enum
    {
        var value = Convert.ToInt32(fallback, CultureInfo.InvariantCulture);
        reader.TryGetInt32(key, ref value);
        var result = (T)Enum.ToObject(typeof(T), value);
        return Enum.IsDefined(result) ? result : fallback;
    }
}

internal static class ModelText
{
    /// <summary>"1 wall", "1,204 walls": an invariant count with its noun.</summary>
    internal static string Count(long count, string singular, string? plural = null) =>
        $"{count.ToString("N0", CultureInfo.InvariantCulture)} {(count == 1 ? singular : plural ?? singular + "s")}";
}
