using System.Globalization;
using System.Text;
using GH_IO.Serialization;
using Grasshopper.Kernel;
using Grasshopper.Kernel.Types;
using SlopIfc.Grasshopper.Services;

namespace SlopIfc.Grasshopper.Types;

/// <summary>One edit and, for display only, the type and name of the element it was built from.</summary>
public sealed record EditItem(IfcEdit Edit, string? TargetType = null, string? TargetName = null);

/// <summary>An immutable edit. It holds no handle and belongs to no model: it serializes with the
/// definition as a one-entry edit list v1 document in canonical form.</summary>
public sealed class EditGoo : GH_Goo<EditItem>
{
    public EditGoo() { }
    public EditGoo(EditItem item) => Value = item;
    public override bool IsValid => Value is not null;
    public override string IsValidWhyNot => IsValid ? string.Empty : "Empty IFC edit.";
    public override string TypeName => "IFC Edit";
    public override string TypeDescription => "An IFC edit: operation, target, key and value. Apply Edits applies a list of them to a model.";
    public override IGH_Goo Duplicate() => new EditGoo { Value = Value };

    public override string ToString()
    {
        if (Value is not { Edit: var edit } item) return "Empty IFC edit";
        var key = edit.Operation switch
        {
            IfcEditOperation.SetAttribute => edit.Attribute,
            IfcEditOperation.SetProperty => edit.PropertySet + "." + edit.Property,
            IfcEditOperation.RemovePropertySet => edit.PropertySet,
            _ => null,
        };
        var text = new StringBuilder();
        text.Append(edit.Operation switch
        {
            IfcEditOperation.SetAttribute or IfcEditOperation.SetProperty => edit.Fill ? "fill" : "set",
            IfcEditOperation.RemovePropertySet => "remove",
            _ => "delete",
        });
        if (key is not null) text.Append(' ').Append(key);
        if (edit.Value is { } value) text.Append(" = ").Append(Display(value));
        if (edit.ValueType is { } type) text.Append(" as ").Append(type);
        if (edit.Scope == IfcEditScope.Shared) text.Append(" (shared)");
        text.Append(" · ");
        if (item.TargetType is { Length: > 0 } targetType) text.Append(targetType).Append(' ');
        if (item.TargetName is { Length: > 0 } name) text.Append('"').Append(name).Append("\" ");
        text.Append(edit.Target.GlobalId is { } guid ? guid[..Math.Min(6, guid.Length)] + "…" : "#" + edit.Target.Local?.ExpressId.ToString(CultureInfo.InvariantCulture));
        return text.ToString();
    }

    private static string Display(IfcEditValue value) => value.Kind switch
    {
        IfcEditValueKind.String => "\"" + value.TextValue + "\"",
        IfcEditValueKind.Omitted => "empty",
        IfcEditValueKind.Boolean => value.BooleanValue == true ? "true" : "false",
        _ => value.ToString(),
    };

    public override bool CastFrom(object source)
    {
        if (source is EditItem item) { Value = item; return true; }
        if (source is IfcEdit edit) { Value = new(edit); return true; }
        return false;
    }

    public override bool CastTo<T>(ref T target)
    {
        if (Value is not null && (typeof(T) == typeof(GH_String) || typeof(T) == typeof(string)))
        {
            var json = Serialize(Value.Edit);
            target = typeof(T) == typeof(string) ? (T)(object)json : (T)(object)new GH_String(json);
            return true;
        }
        return base.CastTo(ref target);
    }

    /// <summary>The canonical edit list v1 bytes of a one-entry layer holding <paramref name="edit"/>.</summary>
    internal static string Serialize(IfcEdit edit) => Encoding.UTF8.GetString(new IfcEditList([edit]).ToCanonicalBytes());

    internal static IfcEdit Deserialize(string json) => IfcEditList.Parse(json).Edits.Single();

    public override bool Write(GH_IWriter writer)
    {
        if (Value is null) return true;
        writer.SetString("EditListV1", Serialize(Value.Edit));
        if (Value.TargetType is { } type) writer.SetString("TargetType", type);
        if (Value.TargetName is { } name) writer.SetString("TargetName", name);
        return true;
    }

    public override bool Read(GH_IReader reader)
    {
        if (!reader.ItemExists("EditListV1")) { Value = null!; return true; }
        Value = new(Deserialize(reader.GetString("EditListV1")),
            reader.ItemExists("TargetType") ? reader.GetString("TargetType") : null,
            reader.ItemExists("TargetName") ? reader.GetString("TargetName") : null);
        return true;
    }
}

/// <summary>Edits can be internalised: the parameter persists them as edit list v1.</summary>
public sealed class EditParameter : GH_PersistentParam<EditGoo>
{
    public EditParameter() : base("IFC Edit", "Edit", "An IFC edit from Set Attribute or Set Property.", "SlopIfc", "5 Edit") { }
    public override Guid ComponentGuid => new("4f1d7f0b-2a51-4c55-9a7d-6b1f3a2e8c01");
    protected override System.Drawing.Bitmap Icon => ComponentIcons.Get("IFC Edit");
    protected override GH_GetterResult Prompt_Singular(ref EditGoo value) => GH_GetterResult.cancel;
    protected override GH_GetterResult Prompt_Plural(ref List<EditGoo> values) => GH_GetterResult.cancel;
}
