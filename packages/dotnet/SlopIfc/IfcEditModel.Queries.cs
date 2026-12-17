using System.Text;
using System.Text.Json;

namespace SlopIfc;

public sealed partial class IfcEditModel
{
    public JsonElement InspectEdit(ulong id, CancellationToken cancellationToken = default)
    {
        Require(1UL << 10);
        using var lease = Lease();
        using var cancellation = new EditCancellation(cancellationToken);
        var status = EditNative.InspectEdit(handle, id, cancellation.Pointer, out var result, out var error);
        return OwnedJson(status, result, error, cancellationToken);
    }

    public unsafe JsonElement InspectEdits(ReadOnlySpan<ulong> ids, CancellationToken cancellationToken = default)
    {
        Require(1UL << 10);
        using var lease = Lease();
        using var cancellation = new EditCancellation(cancellationToken);
        fixed (ulong* p = ids)
        {
            var status = EditNative.InspectEdits(handle, p, (ulong)ids.Length, cancellation.Pointer, out var result, out var error);
            return OwnedJson(status, result, error, cancellationToken);
        }
    }

    public JsonElement GetPropertyScope(ulong propertySet, ulong property, ulong offset = 0, bool includeIds = false, CancellationToken cancellationToken = default)
    {
        Require(1UL << 10);
        using var lease = Lease();
        using var cancellation = new EditCancellation(cancellationToken);
        var status = EditNative.GetPropertyScope(handle, propertySet, property, offset, includeIds ? 1u : 0u, cancellation.Pointer, out var result, out var error);
        return OwnedJson(status, result, error, cancellationToken);
    }

    public JsonElement GetEditLedger(IfcEditBaseline baseline = IfcEditBaseline.Saved, CancellationToken cancellationToken = default)
    {
        Require(1UL << 24);
        using var lease = Lease();
        using var cancellation = new EditCancellation(cancellationToken);
        var status = EditNative.GetEditLedger(handle, (uint)baseline, cancellation.Pointer, out var result, out var error);
        return OwnedJson(status, result, error, cancellationToken);
    }

    public unsafe JsonElement GetLedgerElements(ReadOnlySpan<ulong> ids, string filter = "", ulong offset = 0, ulong limit = 50, CancellationToken cancellationToken = default)
    {
        Require(1UL << 24);
        using var lease = Lease();
        using var cancellation = new EditCancellation(cancellationToken);
        var utf8 = Encoding.UTF8.GetBytes(filter);
        fixed (ulong* p = ids)
        fixed (byte* text = utf8)
        {
            var status = EditNative.GetLedgerElements(handle, p, (ulong)ids.Length, text, (ulong)utf8.Length, offset, limit, cancellation.Pointer, out var result, out var error);
            return OwnedJson(status, result, error, cancellationToken);
        }
    }

    public ulong[] ReferenceOwners(ulong id, IfcReferenceRole role, CancellationToken cancellationToken = default)
    {
        Require(1UL << 8);
        using var lease = Lease();
        using var cancellation = new EditCancellation(cancellationToken);
        var status = EditNative.ReferenceOwners(handle, id, (uint)role, cancellation.Pointer, out var result, out var error);
        return OwnedIntegers(status, result, error, cancellationToken);
    }

    public JsonElement? GetElementData(ulong id, bool includeContext = false, CancellationToken cancellationToken = default)
    {
        Require(1UL << 28);
        using var lease = Lease();
        using var cancellation = new EditCancellation(cancellationToken);
        var status = EditNative.GetElementData(handle, id, includeContext ? 1u : 0u, cancellation.Pointer, out var result, out var error);
        var value = OwnedJson(status, result, error, cancellationToken);
        return value.ValueKind == JsonValueKind.Null ? null : value;
    }

    /// <summary>Returns the context object. A missing entity has no data field.</summary>
    public JsonElement GetEditContext(ulong id, CancellationToken cancellationToken = default)
    {
        Require(1UL << 28);
        using var lease = Lease();
        using var cancellation = new EditCancellation(cancellationToken);
        var status = EditNative.GetEditContext(handle, id, cancellation.Pointer, out var result, out var error);
        return OwnedJson(status, result, error, cancellationToken);
    }

    public JsonElement? GetElementIdentity(ulong id, bool includeDescription = false)
    {
        Require(1UL << 28);
        using var lease = Lease();
        var status = EditNative.GetElementIdentity(handle, id, includeDescription ? 1u : 0u, out var result, out var error);
        var value = OwnedJson(status, result, error);
        return value.ValueKind == JsonValueKind.Null ? null : value;
    }

    public void ClearCache()
    {
        Require(1UL << 28);
        using var lease = Lease();
        EditNative.Check(EditNative.ClearCache(handle, out var error), error);
    }

    public ulong? GetOwnerHistory(ulong id)
    {
        Require(1UL << 8);
        using var lease = Lease();
        var status = EditNative.GetOwnerHistory(handle, id, out var result, out var error);
        var ids = OwnedIntegers(status, result, error, default);
        return ids.Length == 0 || ids[0] == 0 ? null : ids[0];
    }

    public IfcReferenceIndexInfo PrepareEditReferences(CancellationToken cancellationToken = default) =>
        PrepareReferenceIndex(cancellationToken: cancellationToken);

    public IfcReferenceIndexInfo GetReferenceIndexInfo()
    {
        Require(1UL << 8);
        using var lease = Lease();
        var status = EditNative.GetReferenceIndexInfo(handle, out var result, out var error);
        return EditReader.ReferenceIndex(status, result, error);
    }

    public IfcReferenceIndexInfo ReleaseReferenceIndex()
    {
        Require(1UL << 8);
        using var lease = Lease();
        var status = EditNative.ReleaseReferenceIndex(handle, out var result, out var error);
        return EditReader.ReferenceIndex(status, result, error);
    }

    public unsafe JsonElement Validate(uint maxDiagnostics = 1000, ulong? workBudget = null,
        CancellationToken cancellationToken = default)
    {
        Require(1UL << 25);
        using var lease = Lease();
        using var cancellation = new EditCancellation(cancellationToken);
        var request = new EditValidateRequest
        {
            AbiVersion = 1, DescriptorSize = (uint)sizeof(EditValidateRequest), Profile = 1, BudgetVersion = 1,
            MaxDiagnostics = maxDiagnostics, Flags = workBudget.HasValue ? 1u : 0u, WorkBudget = workBudget.GetValueOrDefault(),
        };
        var status = EditNative.Validate(handle, 0, &request, cancellation.Pointer, out var result, out var error);
        return OwnedJson(status, result, error, cancellationToken);
    }

    public static unsafe IReadOnlyList<string>? IfcEnumerationValues(IfcEditSchema schema, string typeName)
    {
        Require(1UL << 27);
        var name = Encoding.UTF8.GetBytes(typeName);
        fixed (byte* p = name)
        {
            var status = EditNative.EnumerationValues((uint)schema, p, (ulong)name.Length, out var result, out var error);
            var json = OwnedJson(status, result, error);
            return json.ValueKind == JsonValueKind.Null ? null : json.EnumerateArray().Select(item => item.GetString()!).ToArray();
        }
    }

    public static string GenerateGlobalId() => GenerateGlobalIdCore(default, false);
    public static string GenerateGlobalId(ReadOnlySpan<byte> randomBytes) => GenerateGlobalIdCore(randomBytes, true);

    private static unsafe string GenerateGlobalIdCore(ReadOnlySpan<byte> randomBytes, bool supplied)
    {
        Require(1UL << 7);
        byte* output = stackalloc byte[22];
        fixed (byte* p = randomBytes)
        {
            var status = EditNative.GenerateGlobalId(p, (ulong)randomBytes.Length, supplied ? Random : 0u, output, out var error);
            EditNative.Check(status, error);
        }
        return Encoding.ASCII.GetString(new ReadOnlySpan<byte>(output, 22));
    }
}
