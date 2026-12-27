using System.Text;

namespace SlopIfc;

public sealed record IfcAttributeEdit(ulong ExpressId, uint AttributeIndex, IfcEditValue Value);
public sealed record IfcNamedAttributeEdit(ulong ExpressId, string Name, IfcEditValue Value)
{
    public ulong[]? Products { get; init; }
    public ulong? ExpectedRevision { get; init; }
}

public enum IfcPropertyScope : uint { OnlyThis, Shared }
public enum IfcDropPropertyScope : uint { Products, Types, SharedDefinition }
[Flags]
public enum IfcRemoveProductFlags : uint
{
    Relationships = 1, Placement = 2, Representation = 4, PropertySets = 8, CascadeDependents = 16,
    CascadeFillings = 32,
    /// <summary>Include recursively owned non-spatial product parts. Requires Relationships.</summary>
    CascadeParts = 64,
    Default = Relationships | Placement | Representation | PropertySets | CascadeDependents,
}

public sealed class IfcOwnerHistory
{
    internal EditOwnerHistory Value { get; }

    private IfcOwnerHistory(EditOwnerHistory value) => Value = value;
    public static IfcOwnerHistory Existing(ulong id) => new(new EditOwnerHistory { Kind = 1, Id = id });
    public static IfcOwnerHistory CreateOrReuse(ulong user, ulong application, long timestamp) =>
        new(new EditOwnerHistory { Kind = 2, User = user, Application = application, Timestamp = timestamp });
}

public sealed record IfcNamedPropertyOptions
{
    public IfcPropertyScope Scope { get; init; }
    public bool Create { get; init; }
    public bool Convert { get; init; }
    public string? ValueType { get; init; }
    public IfcOwnerHistory? OwnerHistory { get; init; }
    public byte[]? RandomBytes { get; init; }
}

public sealed record IfcPropertyEdit(ulong[] Products, ulong PropertySetId, ulong PropertyId, IfcEditValue Value)
{
    public IfcPropertyScope Scope { get; init; }
    public ulong? ExpectedRevision { get; init; }
    public string? CreateName { get; init; }
    public string? ValueType { get; init; }
    public IfcOwnerHistory? OwnerHistory { get; init; }
}

public sealed record IfcSingleProperty(string Name, IfcEditValue Value);
public sealed record IfcPropertySetEdit(ulong[] Products, string Name, IReadOnlyList<IfcSingleProperty> Properties)
{
    public IfcOwnerHistory? OwnerHistory { get; init; }
    public byte[]? RandomBytes { get; init; }
    public ulong? ExpectedRevision { get; init; }
}

public sealed record IfcMembershipEdit(ulong RelationshipId, ulong[] Add, ulong[] Remove);

public sealed partial class IfcEditModel
{
    private const uint Expected = 1, CreateProperty = 2, Random = 4, Products = 8, ConvertProperty = 16,
        ValueType = 32, DryRun = 64, QuantitySet = 128;

    private static EditHelperOptions HelperOptions(EditInputs inputs, EditCancellation cancellation, ulong? revision,
        byte[]? random = null, bool dryRun = false) => new()
    {
        Header = EditHeader.For<EditHelperOptions>(), Cancellation = cancellation.Pointer,
        Flags = (revision.HasValue ? Expected : 0) | (random is null ? 0 : Random) | (dryRun ? DryRun : 0),
        ExpectedRevision = revision.GetValueOrDefault(), Random = inputs.Pin(random),
    };

    public unsafe IfcMutationResult Commit(ReadOnlySpan<IfcAttributeEdit> edits, ulong? expectedRevision = null,
        CancellationToken cancellationToken = default)
    {
        using var lease = Lease();
        using var cancellation = new EditCancellation(cancellationToken);
        using var inputs = new EditInputs();
        var rows = inputs.Attributes(edits);
        var options = Options(cancellation, expectedRevision);
        fixed (EditAttributeInput* p = rows)
        {
            var status = EditNative.Commit(handle, p, (ulong)rows.Length, &options, out var result, out var error);
            return Mutation(status, result, error, cancellationToken);
        }
    }

    public IfcMutationResult SetAttribute(ulong id, string name, IfcEditValue value, ulong? expectedRevision = null,
        CancellationToken cancellationToken = default) => SetAttributeCore(id, default, false, name, value, expectedRevision, cancellationToken);

    public IfcMutationResult SetAttribute(ReadOnlySpan<ulong> products, string name, IfcEditValue value,
        ulong? expectedRevision = null, CancellationToken cancellationToken = default) =>
        SetAttributeCore(0, products, true, name, value, expectedRevision, cancellationToken);

    private unsafe IfcMutationResult SetAttributeCore(ulong id, ReadOnlySpan<ulong> products, bool selectProducts,
        string name, IfcEditValue value, ulong? expectedRevision, CancellationToken token)
    {
        Require(1UL << 9);
        using var lease = Lease();
        using var cancellation = new EditCancellation(token);
        var nameBytes = Encoding.UTF8.GetBytes(name);
        var valueBytes = value.Encode();
        fixed (ulong* selected = products)
        fixed (byte* attributeName = nameBytes)
        fixed (byte* data = valueBytes)
        {
            var options = new EditNamedOptions
            {
                Header = EditHeader.For<EditNamedOptions>(), Cancellation = cancellation.Pointer,
                Flags = (expectedRevision.HasValue ? Expected : 0) | (selectProducts ? Products : 0),
                ExpectedRevision = expectedRevision.GetValueOrDefault(), Products = Span(selected, products.Length),
            };
            var status = EditNative.SetAttribute(handle, id, attributeName, (ulong)nameBytes.Length, 1,
                data, (ulong)valueBytes.Length, &options, out var result, out var error);
            return Mutation(status, result, error, token, helper: true);
        }
    }

    public unsafe IfcMutationResult SetAttributes(ReadOnlySpan<IfcNamedAttributeEdit> edits, ulong? expectedRevision = null,
        CancellationToken cancellationToken = default)
    {
        Require(1UL << 9);
        using var lease = Lease();
        using var inputs = new EditInputs();
        using var cancellation = new EditCancellation(cancellationToken);
        var rows = new EditNamedAttribute[edits.Length];
        for (var i = 0; i < rows.Length; i++)
        {
            var edit = edits[i];
            rows[i] = new()
            {
                Header = EditHeader.For<EditNamedAttribute>(), Id = edit.ExpressId,
                Flags = (edit.ExpectedRevision.HasValue ? Expected : 0) | (edit.Products is null ? 0 : Products),
                ExpectedRevision = edit.ExpectedRevision.GetValueOrDefault(), Products = inputs.Pin(edit.Products),
                Name = inputs.Text(edit.Name), WireVersion = 1, Value = inputs.Value(edit.Value),
            };
        }
        var options = new EditNamedOptions
        {
            Header = EditHeader.For<EditNamedOptions>(), Cancellation = cancellation.Pointer,
            Flags = expectedRevision.HasValue ? Expected : 0, ExpectedRevision = expectedRevision.GetValueOrDefault(),
        };
        fixed (EditNamedAttribute* p = rows)
        {
            var status = EditNative.SetAttributes(handle, p, (ulong)rows.Length, &options, out var result, out var error);
            return Mutation(status, result, error, cancellationToken, helper: true);
        }
    }

    /// <summary>Edit a scalar or select one value from an enumerated property. A referenced enumeration constrains both type and value.</summary>
    public IfcMutationResult SetProperty(ulong id, string set, string property, IfcEditValue value,
        IfcNamedPropertyOptions? options = null, ulong? expectedRevision = null, CancellationToken cancellationToken = default) =>
        SetPropertyCore(id, default, false, set, property, value, options, expectedRevision, cancellationToken);

    /// <summary>Edit a scalar or select one enumerated value atomically across the selected products.</summary>
    public IfcMutationResult SetProperty(ReadOnlySpan<ulong> products, string set, string property, IfcEditValue value,
        IfcNamedPropertyOptions? options = null, ulong? expectedRevision = null, CancellationToken cancellationToken = default) =>
        SetPropertyCore(0, products, true, set, property, value, options, expectedRevision, cancellationToken);

    private unsafe IfcMutationResult SetPropertyCore(ulong id, ReadOnlySpan<ulong> products, bool selectProducts,
        string set, string property, IfcEditValue value, IfcNamedPropertyOptions? options, ulong? revision, CancellationToken token)
    {
        Require(1UL << 9);
        using var lease = Lease();
        using var inputs = new EditInputs();
        using var cancellation = new EditCancellation(token);
        options ??= new();
        var setName = inputs.Text(set);
        var propertyName = inputs.Text(property);
        var data = inputs.Value(value);
        fixed (ulong* selected = products)
        {
            var native = new EditNamedPropertyOptions
            {
                Header = EditHeader.For<EditNamedPropertyOptions>(), Cancellation = cancellation.Pointer,
                Flags = (revision.HasValue ? Expected : 0) | (selectProducts ? Products : 0) |
                    (options.Create ? CreateProperty : 0) | (options.Convert ? ConvertProperty : 0) |
                    (options.ValueType is null ? 0 : ValueType) | (options.RandomBytes is null ? 0 : Random),
                Scope = (uint)options.Scope, ExpectedRevision = revision.GetValueOrDefault(),
                Products = Span(selected, products.Length), ValueType = inputs.Text(options.ValueType),
                OwnerHistory = options.OwnerHistory?.Value ?? default, Random = inputs.Pin(options.RandomBytes),
            };
            var status = EditNative.SetProperty(handle, id, (byte*)setName.Pointer, setName.Length, (byte*)propertyName.Pointer,
                propertyName.Length, 1, (byte*)data.Pointer, data.Length, &native, out var result, out var error);
            return Mutation(status, result, error, token, helper: true);
        }
    }

    private static EditPropertyInput PropertyInput(EditInputs inputs, IfcPropertyEdit edit) => new()
    {
        Header = EditHeader.For<EditPropertyInput>(),
        Flags = (edit.ExpectedRevision.HasValue ? Expected : 0) | (edit.CreateName is null ? 0 : CreateProperty) |
            (edit.ValueType is null ? 0 : ValueType),
        Scope = (uint)edit.Scope, ExpectedRevision = edit.ExpectedRevision.GetValueOrDefault(),
        Products = inputs.Pin(edit.Products), Set = edit.PropertySetId, Property = edit.PropertyId,
        CreateName = inputs.Text(edit.CreateName), ValueType = inputs.Text(edit.ValueType), WireVersion = 1,
        Value = inputs.Value(edit.Value), OwnerHistory = edit.OwnerHistory?.Value ?? default,
    };

    public unsafe IfcMutationResult SetPropertyValue(IfcPropertyEdit edit, byte[]? randomBytes = null,
        ulong? expectedRevision = null, CancellationToken cancellationToken = default)
    {
        Require(1UL << 7);
        using var lease = Lease();
        using var inputs = new EditInputs();
        using var cancellation = new EditCancellation(cancellationToken);
        var row = PropertyInput(inputs, edit);
        var options = HelperOptions(inputs, cancellation, expectedRevision, randomBytes);
        var status = EditNative.SetPropertyValue(handle, &row, &options, out var result, out var error);
        return Mutation(status, result, error, cancellationToken, helper: true);
    }

    public unsafe IfcMutationResult SetPropertyValues(ReadOnlySpan<IfcPropertyEdit> edits, byte[]? randomBytes = null,
        ulong? expectedRevision = null, CancellationToken cancellationToken = default)
    {
        Require(1UL << 7);
        using var lease = Lease();
        using var inputs = new EditInputs();
        using var cancellation = new EditCancellation(cancellationToken);
        var rows = new EditPropertyInput[edits.Length];
        for (var i = 0; i < rows.Length; i++) rows[i] = PropertyInput(inputs, edits[i]);
        var options = HelperOptions(inputs, cancellation, expectedRevision, randomBytes);
        fixed (EditPropertyInput* p = rows)
        {
            var status = EditNative.SetPropertyValues(handle, p, (ulong)rows.Length, &options, out var result, out var error);
            return Mutation(status, result, error, cancellationToken, helper: true);
        }
    }

    public IfcMutationResult AddPropertySet(IfcPropertySetEdit edit, CancellationToken cancellationToken = default) =>
        AddDefinition(edit, quantity: false, cancellationToken);

    /// <summary>Create an IfcElementQuantity from typed length, area, volume, count, mass or time measures.</summary>
    public IfcMutationResult AddQuantitySet(IfcPropertySetEdit edit, CancellationToken cancellationToken = default) =>
        AddDefinition(edit, quantity: true, cancellationToken);

    private unsafe IfcMutationResult AddDefinition(IfcPropertySetEdit edit, bool quantity, CancellationToken cancellationToken)
    {
        Require(1UL << 7);
        using var lease = Lease();
        using var inputs = new EditInputs();
        using var cancellation = new EditCancellation(cancellationToken);
        var properties = new EditSingleValue[edit.Properties.Count];
        for (var i = 0; i < properties.Length; i++)
        {
            var property = edit.Properties[i];
            properties[i] = new() { Name = inputs.Text(property.Name), WireVersion = 1, Value = inputs.Value(property.Value) };
        }
        var input = new EditAddSet
        {
            Header = EditHeader.For<EditAddSet>(), Products = inputs.Pin(edit.Products), Name = inputs.Text(edit.Name),
            Properties = inputs.Pin(properties), OwnerHistory = edit.OwnerHistory?.Value ?? default,
            Flags = (edit.ExpectedRevision.HasValue ? Expected : 0) | (edit.RandomBytes is null ? 0 : Random) |
                (quantity ? QuantitySet : 0),
            ExpectedRevision = edit.ExpectedRevision.GetValueOrDefault(), Random = inputs.Pin(edit.RandomBytes),
        };
        var options = HelperOptions(inputs, cancellation, null);
        var status = EditNative.AddPropertySet(handle, &input, &options, out var result, out var error);
        return Mutation(status, result, error, cancellationToken, helper: true);
    }

    public unsafe IfcMutationResult UpdateRelationshipMembers(ReadOnlySpan<IfcMembershipEdit> edits,
        ulong? expectedRevision = null, CancellationToken cancellationToken = default)
    {
        Require(1UL << 7);
        using var lease = Lease();
        using var inputs = new EditInputs();
        using var cancellation = new EditCancellation(cancellationToken);
        var rows = new EditMembership[edits.Length];
        for (var i = 0; i < rows.Length; i++)
        {
            var edit = edits[i];
            rows[i] = new()
            {
                Header = EditHeader.For<EditMembership>(), Relationship = edit.RelationshipId,
                Add = inputs.Pin(edit.Add), Remove = inputs.Pin(edit.Remove),
            };
        }
        var options = HelperOptions(inputs, cancellation, expectedRevision);
        fixed (EditMembership* p = rows)
        {
            var status = EditNative.UpdateRelationshipMembers(handle, p, (ulong)rows.Length, &options, out var result, out var error);
            return Mutation(status, result, error, cancellationToken, helper: true);
        }
    }

    public unsafe IfcMutationResult RemoveAddedPropertySet(ulong propertySet, ulong? expectedRevision = null,
        CancellationToken cancellationToken = default)
    {
        Require(1UL << 7);
        using var lease = Lease();
        using var cancellation = new EditCancellation(cancellationToken);
        using var inputs = new EditInputs();
        var options = HelperOptions(inputs, cancellation, expectedRevision);
        var status = EditNative.RemoveAddedPropertySet(handle, propertySet, &options, out var result, out var error);
        return Mutation(status, result, error, cancellationToken, helper: true);
    }

    public unsafe IfcMutationResult Delete(ReadOnlySpan<ulong> ids, ulong? expectedRevision = null,
        CancellationToken cancellationToken = default)
    {
        Require(1UL << 11);
        using var lease = Lease();
        using var cancellation = new EditCancellation(cancellationToken);
        using var inputs = new EditInputs();
        var options = HelperOptions(inputs, cancellation, expectedRevision);
        fixed (ulong* p = ids)
        {
            var status = EditNative.Delete(handle, p, (ulong)ids.Length, &options, out var result, out var error);
            return Mutation(status, result, error, cancellationToken, helper: true);
        }
    }

    public unsafe IfcMutationResult RemoveProduct(ulong id, IfcRemoveProductFlags flags = IfcRemoveProductFlags.Default,
        bool dryRun = false, ulong? expectedRevision = null, CancellationToken cancellationToken = default)
    {
        Require(1UL << 12);
        if ((flags & IfcRemoveProductFlags.CascadeParts) != 0) Require(1UL << 43);
        using var lease = Lease();
        using var cancellation = new EditCancellation(cancellationToken);
        using var inputs = new EditInputs();
        var options = HelperOptions(inputs, cancellation, expectedRevision, dryRun: dryRun);
        var status = EditNative.RemoveProduct(handle, id, (uint)flags, &options, out var result, out var error);
        return Mutation(status, result, error, cancellationToken, helper: true, productRemoval: true);
    }

    /// <summary>Remove a nonempty set of distinct products in one undo step using the same flags as
    /// <see cref="RemoveProduct"/>. A dry run reports removed, updated and surviving part IDs without publishing.</summary>
    public unsafe IfcMutationResult RemoveProducts(ReadOnlySpan<ulong> ids, IfcRemoveProductFlags flags = IfcRemoveProductFlags.Default,
        bool dryRun = false, ulong? expectedRevision = null, CancellationToken cancellationToken = default)
    {
        Require(1UL << 40);
        if ((flags & IfcRemoveProductFlags.CascadeParts) != 0) Require(1UL << 43);
        using var lease = Lease();
        using var cancellation = new EditCancellation(cancellationToken);
        using var inputs = new EditInputs();
        var options = HelperOptions(inputs, cancellation, expectedRevision, dryRun: dryRun);
        fixed (ulong* p = ids)
        {
            var status = EditNative.RemoveProducts(handle, p, (ulong)ids.Length, (uint)flags, &options, out var result, out var error);
            return Mutation(status, result, error, cancellationToken, helper: true, productRemoval: true);
        }
    }

    public unsafe IfcMutationResult RemoveRelationshipMember(ulong relationship, ulong member, bool cascadeDependents = false,
        bool dryRun = false, ulong? expectedRevision = null, CancellationToken cancellationToken = default)
    {
        Require(1UL << 12);
        using var lease = Lease();
        using var cancellation = new EditCancellation(cancellationToken);
        using var inputs = new EditInputs();
        var options = HelperOptions(inputs, cancellation, expectedRevision, dryRun: dryRun);
        var status = EditNative.RemoveRelationshipMember(handle, relationship, member, cascadeDependents ? 1u : 0u,
            &options, out var result, out var error);
        return Mutation(status, result, error, cancellationToken, helper: true);
    }

    public unsafe IfcMutationResult DropPropertySet(ulong propertySet, IfcDropPropertyScope scope = IfcDropPropertyScope.Products,
        ReadOnlySpan<ulong> owners = default, byte[]? randomBytes = null, bool dryRun = false, ulong? expectedRevision = null,
        CancellationToken cancellationToken = default)
    {
        Require(1UL << 12);
        using var lease = Lease();
        using var cancellation = new EditCancellation(cancellationToken);
        using var inputs = new EditInputs();
        var options = HelperOptions(inputs, cancellation, expectedRevision, randomBytes, dryRun);
        fixed (ulong* p = owners)
        {
            var status = EditNative.DropPropertySet(handle, propertySet, (uint)scope, p, (ulong)owners.Length,
                &options, out var result, out var error);
            return Mutation(status, result, error, cancellationToken, helper: true);
        }
    }

    public unsafe IfcMutationResult PurgeUnreferenced(ReadOnlySpan<string> types = default, bool dryRun = false,
        ulong? expectedRevision = null, CancellationToken cancellationToken = default)
    {
        Require(1UL << 12);
        using var lease = Lease();
        using var cancellation = new EditCancellation(cancellationToken);
        using var inputs = new EditInputs();
        var names = new NativeSpan[types.Length];
        for (var i = 0; i < names.Length; i++) names[i] = inputs.Text(types[i]);
        var options = HelperOptions(inputs, cancellation, expectedRevision, dryRun: dryRun);
        fixed (NativeSpan* p = names)
        {
            var status = EditNative.PurgeUnreferenced(handle, p, (ulong)names.Length, &options, out var result, out var error);
            return Mutation(status, result, error, cancellationToken, helper: true);
        }
    }

    public IfcMutationResult Undo(ulong? expectedRevision = null, CancellationToken cancellationToken = default) =>
        ChangeHistory(HistoryOperation.Undo, expectedRevision, cancellationToken);

    public IfcMutationResult Redo(ulong? expectedRevision = null, CancellationToken cancellationToken = default) =>
        ChangeHistory(HistoryOperation.Redo, expectedRevision, cancellationToken);

    public IfcMutationResult ClearHistory(ulong? expectedRevision = null, CancellationToken cancellationToken = default) =>
        ChangeHistory(HistoryOperation.Clear, expectedRevision, cancellationToken);

    private enum HistoryOperation { Undo, Redo, Clear }

    private unsafe IfcMutationResult ChangeHistory(HistoryOperation operation, ulong? expectedRevision, CancellationToken token)
    {
        using var lease = Lease();
        using var cancellation = new EditCancellation(token);
        var options = Options(cancellation, expectedRevision);
        nint result, error;
        var status = operation switch
        {
            HistoryOperation.Undo => EditNative.Undo(handle, &options, out result, out error),
            HistoryOperation.Redo => EditNative.Redo(handle, &options, out result, out error),
            _ => EditNative.ClearHistory(handle, &options, out result, out error),
        };
        return Mutation(status, result, error, token);
    }
}
