using System.Windows.Forms;
using GH_IO.Serialization;
using Grasshopper.Kernel;
using Grasshopper.Kernel.Data;
using Grasshopper.Kernel.Types;
using SlopIfc.Grasshopper.Services;
using SlopIfc.Grasshopper.Types;

namespace SlopIfc.Grasshopper.Components;

/// <summary>Builds edits; never touches a model. Shared by Set Property and Set Attribute.</summary>
public abstract class EditComponent : IfcComponent
{
    protected EditComponent(string name, string nickname, string description)
        : base(name, nickname, description, EditGroup) { }

    protected abstract EditItem? Build(IGH_Goo?[] row, string[] names);
    protected abstract int[] Required { get; }

    protected override void RegisterOutputParams(GH_OutputParamManager p) =>
        p.AddParameter(new EditParameter(), "Edits", "Edits", "One edit per element, on the aligned paths. Wire them to Apply Edits.", GH_ParamAccess.tree);

    protected override void Solve(IGH_DataAccess data)
    {
        var inputs = new List<EditInput>();
        // Tree access per input; parameters differ in item type, so read their volatile trees.
        foreach (var parameter in Params.Input) inputs.Add(new(parameter.Name, Tree(parameter.VolatileData), parameter.Optional));
        var names = inputs.Select(input => input.Name).ToArray();
        var output = new GH_Structure<EditGoo>();
        var built = 0;
        var nulls = 0;
        foreach (var branch in EditAlignment.Align(inputs))
        {
            output.EnsurePath(branch.Path);
            foreach (var row in branch.Rows)
            {
                // Null values and null elements are not edits (section 3.3): skip and count them.
                if (Required.Any(i => row[i] is null)) { nulls++; continue; }
                if (Build(row, names) is { } item)
                {
                    output.Append(new EditGoo(item), branch.Path);
                    built++;
                }
                else nulls++;
            }
        }
        data.SetDataTree(0, output);
        if (nulls > 0) AddRuntimeMessage(GH_RuntimeMessageLevel.Remark, $"{nulls:N0} {(nulls == 1 ? "row with a null element or value was" : "rows with a null element or value were")} skipped; they are not edits.");
        Message = $"{built:N0} edits";
    }

    private static GH_Structure<IGH_Goo> Tree(IGH_Structure data)
    {
        var tree = new GH_Structure<IGH_Goo>();
        for (var b = 0; b < data.PathCount; b++)
        {
            var path = data.get_Path(b);
            tree.EnsurePath(path);
            foreach (var item in data.get_Branch(b)) tree.Append((item as IGH_Goo)!, path);
        }
        return tree;
    }
}

public sealed class SetPropertyComponent : EditComponent
{
    private readonly PropertyKeyPicker picker = new();
    private bool shared;
    private bool fill;
    public SetPropertyComponent() : base("Set Property", "IFC Set Prop",
        "Build property edits. A missing property or set is created. A set shared with other elements is split for these elements unless the menu changes the shared definition.") { }
    public override Guid ComponentGuid => new("1f6b2d8e-7c3a-4e59-a1d4-3b8e9c0f5a72");
    public bool SharedScope => shared;
    public bool FillMissing => fill;
    protected override int[] Required => [0, 1, 2];

    protected override void RegisterInputParams(GH_InputParamManager p)
    {
        p.AddGenericParameter("Elements", "Elements", "IFC Elements, or 22-character GlobalIds.", GH_ParamAccess.tree);
        p.AddTextParameter("Key", "Key", "Pset.Property, such as Pset_WallCommon.FireRating. Pick from the right-click menu.", GH_ParamAccess.tree);
        p.AddGenericParameter("Value", "Value", "Text, Boolean, Integer or Number, in the model's project units (no unit conversion).", GH_ParamAccess.tree);
        p.AddTextParameter("Type", "Type", "Optional IFC value type such as IfcLabel. It converts an existing property's wrapper.", GH_ParamAccess.tree);
        p[3].Optional = true;
    }

    protected override EditItem? Build(IGH_Goo?[] row, string[] names)
    {
        var (target, type, name) = EditValues.Target(row[0]!, names[0]);
        var key = (row[1]!.ScriptVariable() as string ?? row[1]!.ToString() ?? "").Trim();
        var dot = key.IndexOf('.');
        if (dot <= 0 || dot == key.Length - 1)
            throw new ArgumentException($"{names[1]} \"{key}\" is not Pset.Property. Use a qualified key such as Pset_WallCommon.FireRating.");
        var set = key[..dot];
        var property = key[(dot + 1)..];
        if (set.StartsWith("Qto_", StringComparison.OrdinalIgnoreCase))
            throw new ArgumentException($"{names[1]} \"{key}\" is a quantity. Quantities are not editable in this version.");
        var valueType = row[3] is { } t ? (t.ScriptVariable() as string ?? t.ToString())?.Trim() : null;
        if (valueType is { Length: 0 }) valueType = null;
        if (valueType is not null && !EditValues.Identifier(valueType))
            throw new ArgumentException($"{names[3]} \"{valueType}\" is not an IFC value type name.");
        var edit = new IfcEdit
        {
            Operation = IfcEditOperation.SetProperty, Target = target, PropertySet = set, Property = property,
            Value = EditValues.Property(row[2]!, names[2]), ValueType = valueType?.ToUpperInvariant(),
            Scope = shared ? IfcEditScope.Shared : IfcEditScope.OnlyThis, Fill = fill,
        };
        return new(edit, type, name);
    }

    protected override void Solve(IGH_DataAccess data)
    {
        var live = Params.Input[0].VolatileData.AllData(true).OfType<ElementGoo>().ToArray();
        if (live.Length > 0 && live.All(e => e.IsValid)) picker.Update(live, true); else picker.Clear();
        base.Solve(data);
    }

    protected override void AppendAdditionalComponentMenuItems(ToolStripDropDown menu)
    {
        base.AppendAdditionalComponentMenuItems(menu);
        picker.Append(this, menu, 1, propertiesOnly: true);
        Menu_AppendItem(menu, "Change the shared definition", (_, _) => Toggle(ref shared, "Shared scope"), true, shared)
            .ToolTipText = "Write the set every user shares instead of splitting it for these elements.";
        Menu_AppendItem(menu, "Only fill where missing", (_, _) => Toggle(ref fill, "Fill missing"), true, fill)
            .ToolTipText = "Apply reports 'skipped: has value' where the element already reads a value.";
    }

    private void Toggle(ref bool option, string undo)
    {
        RecordUndoEvent(undo);
        option = !option;
        ExpireSolution(true);
    }

    public override bool Write(GH_IWriter writer)
    {
        writer.SetBoolean("SharedScope", shared);
        writer.SetBoolean("FillMissing", fill);
        return base.Write(writer);
    }

    public override bool Read(GH_IReader reader)
    {
        shared = reader.ItemExists("SharedScope") && reader.GetBoolean("SharedScope");
        fill = reader.ItemExists("FillMissing") && reader.GetBoolean("FillMissing");
        return base.Read(reader);
    }

    public override void RemovedFromDocument(GH_Document document)
    {
        picker.Clear();
        base.RemovedFromDocument(document);
    }
}

public sealed class SetAttributeComponent : EditComponent
{
    internal static readonly string[] Presets = ["Name", "Description", "ObjectType", "Tag", "LongName", "PredefinedType"];
    private bool clearEmpty;
    public SetAttributeComponent() : base("Set Attribute", "IFC Set Attr",
        "Build attribute edits. Identity, OwnerHistory, reference and aggregate attributes are refused at Apply.") { }
    public override Guid ComponentGuid => new("8a2c4e61-5b9d-4f37-8e1a-c6d02b7f3e94");
    public bool ClearEmpty => clearEmpty;
    protected override int[] Required => [0, 1, 2];

    protected override void RegisterInputParams(GH_InputParamManager p)
    {
        p.AddGenericParameter("Elements", "Elements", "IFC Elements, or 22-character GlobalIds.", GH_ParamAccess.tree);
        p.AddTextParameter("Attribute", "Attribute", "Name, Description, ObjectType, Tag, LongName, PredefinedType or any editable scalar attribute.", GH_ParamAccess.tree, "Name");
        p.AddGenericParameter("Value", "Value", "Text, Boolean, Integer or Number. Text spelled .VALUE. is an enumeration.", GH_ParamAccess.tree);
    }

    protected override EditItem? Build(IGH_Goo?[] row, string[] names)
    {
        var (target, type, name) = EditValues.Target(row[0]!, names[0]);
        var attribute = (row[1]!.ScriptVariable() as string ?? row[1]!.ToString() ?? "").Trim();
        if (!EditValues.Identifier(attribute)) throw new ArgumentException($"{names[1]} \"{attribute}\" is not an attribute name.");
        var text = row[2] is GH_String s ? s.Value : row[2]!.ScriptVariable() as string;
        if (text is { Length: 0 } && !clearEmpty) return null; // Empty text is not an edit unless the menu clears.
        var edit = new IfcEdit
        {
            Operation = IfcEditOperation.SetAttribute, Target = target, Attribute = attribute,
            Value = EditValues.Attribute(row[2]!, attribute, clearEmpty, names[2]),
        };
        return new(edit, type, name);
    }

    protected override void AppendAdditionalComponentMenuItems(ToolStripDropDown menu)
    {
        base.AppendAdditionalComponentMenuItems(menu);
        var presets = Menu_AppendItem(menu, "Attribute");
        foreach (var preset in Presets)
            Menu_AppendItem(presets.DropDown, preset, (_, _) =>
            {
                RecordUndoEvent("Choose attribute");
                var parameter = (global::Grasshopper.Kernel.Parameters.Param_String)Params.Input[1];
                parameter.PersistentData.Clear();
                parameter.PersistentData.Append(new GH_String(preset));
                parameter.ExpireSolution(false);
                ExpireSolution(true);
            }, Params.Input[1].SourceCount == 0);
        Menu_AppendItem(menu, "Empty text clears the attribute", (_, _) =>
        {
            RecordUndoEvent("Clear empty");
            clearEmpty = !clearEmpty;
            ExpireSolution(true);
        }, true, clearEmpty);
    }

    public override bool Write(GH_IWriter writer)
    {
        writer.SetBoolean("ClearEmpty", clearEmpty);
        return base.Write(writer);
    }

    public override bool Read(GH_IReader reader)
    {
        clearEmpty = reader.ItemExists("ClearEmpty") && reader.GetBoolean("ClearEmpty");
        return base.Read(reader);
    }
}
