using System.Runtime.InteropServices;
using System.Text;
using System.Text.Json;

namespace SlopIfc;

/// <summary>One aggregate dimension. An unbounded upper limit is null.</summary>
public sealed record IfcAggregateInfo(string Kind, int? Lower, int? Upper, bool Unique);

/// <summary>Declared IFC type name, resolved element kind and outermost-first dimensions.</summary>
public sealed record IfcAttributeInfo(string Name, bool Optional, bool Derived, string TypeName,
    string Kind, IReadOnlyList<IfcAggregateInfo> Aggregates);

/// <summary>Uppercase entity and direct supertype names, with inherited STEP slots.</summary>
public sealed record IfcEntityInfo(string Name, bool Abstract, string? Supertype,
    IReadOnlyList<IfcAttributeInfo> Attributes);

public sealed partial class IfcEditModel
{
    /// <summary>Look up an entity case-insensitively, returning null if absent.</summary>
    public static unsafe IfcEntityInfo? IfcEntityInfo(IfcEditSchema schema, string typeName)
    {
        Require(1UL << 45);
        var name = Encoding.UTF8.GetBytes(typeName);
        fixed (byte* p = name)
        {
            var status = EditNative.EntityInfo((uint)schema, p, (ulong)name.Length, out var result, out var error);
            var json = OwnedJson(status, result, error);
            if (json.ValueKind == JsonValueKind.Null) return null;
            return new IfcEntityInfo(json.GetProperty("name").GetString()!, json.GetProperty("abstract").GetBoolean(),
                json.GetProperty("supertype").GetString(), json.GetProperty("attributes").EnumerateArray()
                    .Select(a => new IfcAttributeInfo(a.GetProperty("name").GetString()!,
                        a.GetProperty("optional").GetBoolean(), a.GetProperty("derived").GetBoolean(),
                        a.GetProperty("typeName").GetString()!, a.GetProperty("kind").GetString()!,
                        a.GetProperty("aggregates").EnumerateArray().Select(ReadAggregate).ToArray())).ToArray());
        }
    }

    private static IfcAggregateInfo ReadAggregate(JsonElement dimension)
    {
        static int? Bound(JsonElement value) => value.ValueKind == JsonValueKind.Null ? null : value.GetInt32();
        return new IfcAggregateInfo(dimension.GetProperty("kind").GetString()!,
            Bound(dimension.GetProperty("lower")), Bound(dimension.GetProperty("upper")),
            dimension.GetProperty("unique").GetBoolean());
    }

    /// <summary>Inherited STEP slots in order, including derived (*) positions, or null for an unknown entity.</summary>
    public static IReadOnlyList<IfcAttributeInfo>? IfcAttributes(IfcEditSchema schema, string typeName)
        => IfcEntityInfo(schema, typeName)?.Attributes;
}

internal static unsafe partial class EditNative
{
    [LibraryImport(Library, EntryPoint = "slopifc_native_edit_entity_info")]
    internal static partial uint EntityInfo(uint schema, byte* name, ulong length, out nint result, out nint error);
}
