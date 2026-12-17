using SlopIfc.Grasshopper.Types;

namespace SlopIfc.Grasshopper.Services;

internal static class EntityInputs
{
    internal static void Validate(IReadOnlyList<ElementGoo> entities)
    {
        foreach (var entity in entities)
            if (entity is null || !entity.IsValid) throw new InvalidOperationException(entity?.IsValidWhyNot ?? "Null IFC element input; connect live IFC Elements.");
    }

    internal static EntityInputKey Key(IReadOnlyList<ElementGoo> entities)
    {
        Validate(entities);
        return new(entities.Select(entity => entity.Value).ToArray());
    }

    internal static IfcEntityRef Resolve(ModelReader model, ulong id) =>
        model.Find(id) ?? throw new ArgumentException($"IFC entity #{id} does not exist in this model.");
}

// Compare the lightweight identities directly; no large concatenated string or
// metadata traversal is needed to detect whether an entity input changed.
internal sealed class EntityInputKey(ElementReference[] values) : IEquatable<EntityInputKey>
{
    private readonly ElementReference[] values = values;
    public bool Equals(EntityInputKey? other) => other is not null && values.AsSpan().SequenceEqual(other.values);
    public override bool Equals(object? other) => other is EntityInputKey key && Equals(key);
    public override int GetHashCode() => values.Length;
}
