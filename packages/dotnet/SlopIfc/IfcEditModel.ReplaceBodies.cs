using System.Runtime.InteropServices;

namespace SlopIfc;

/// <summary>Staged mesh IDs in input order and the old entities removed by this call.
/// Both changes take effect when the transaction publishes.</summary>
public sealed record IfcBodyReplacement(IfcCreatedIds Meshes, IReadOnlyList<ulong> RemovedIds);

public sealed partial class IfcEditModel
{
    /// <summary>Replace one existing Body per product in a single revision. XYZ coordinates are
    /// product-local in project length units, with mesh-local indices as in AddTriangleMeshes.
    /// Omit styles or use zero to inherit the first surface colour. IFC2X3 overrides require
    /// an IfcPresentationStyleAssignment. A shared definition with shape aspects cannot be split.
    /// CreatedIds.RowIds gives mesh IDs in product order. RemovedIds includes reclaimed geometry.</summary>
    public IfcMutationResult ReplaceBodies(ReadOnlySpan<ulong> products, ReadOnlySpan<double> positions,
        ReadOnlySpan<uint> indices, ReadOnlySpan<ulong> vertexOffsets, ReadOnlySpan<ulong> triangleOffsets,
        ReadOnlySpan<byte> closed, ReadOnlySpan<ulong> styles = default, ulong? expectedRevision = null,
        CancellationToken cancellationToken = default)
    {
        using var tx = BeginTransaction(expectedRevision, cancellationToken);
        var staged = tx.ReplaceBodies(products, positions, indices, vertexOffsets, triangleOffsets, closed, styles);
        return tx.Publish() with { CreatedIds = staged.Meshes, RemovedIds = staged.RemovedIds };
    }

    /// <inheritdoc cref="ReplaceBodies(ReadOnlySpan{ulong},ReadOnlySpan{double},ReadOnlySpan{uint},ReadOnlySpan{ulong},ReadOnlySpan{ulong},ReadOnlySpan{byte},ReadOnlySpan{ulong},ulong?,CancellationToken)"/>
    public IfcMutationResult ReplaceBodies(ReadOnlySpan<ulong> products, ReadOnlySpan<float> positions,
        ReadOnlySpan<uint> indices, ReadOnlySpan<ulong> vertexOffsets, ReadOnlySpan<ulong> triangleOffsets,
        ReadOnlySpan<byte> closed, ReadOnlySpan<ulong> styles = default, ulong? expectedRevision = null,
        CancellationToken cancellationToken = default)
    {
        using var tx = BeginTransaction(expectedRevision, cancellationToken);
        var staged = tx.ReplaceBodies(products, positions, indices, vertexOffsets, triangleOffsets, closed, styles);
        return tx.Publish() with { CreatedIds = staged.Meshes, RemovedIds = staged.RemovedIds };
    }
}

public sealed partial class IfcEditTransaction
{
    /// <summary>Stage a batch as in IfcEditModel.ReplaceBodies. Failure aborts the whole transaction.</summary>
    public IfcBodyReplacement ReplaceBodies(ReadOnlySpan<ulong> products, ReadOnlySpan<double> positions,
        ReadOnlySpan<uint> indices, ReadOnlySpan<ulong> vertexOffsets, ReadOnlySpan<ulong> triangleOffsets,
        ReadOnlySpan<byte> closed, ReadOnlySpan<ulong> styles = default) =>
        ReplaceBodiesCore(products, positions, indices, vertexOffsets, triangleOffsets, closed, styles);

    /// <summary>Stage a batch with single-precision product-local coordinates in project length units.</summary>
    public IfcBodyReplacement ReplaceBodies(ReadOnlySpan<ulong> products, ReadOnlySpan<float> positions,
        ReadOnlySpan<uint> indices, ReadOnlySpan<ulong> vertexOffsets, ReadOnlySpan<ulong> triangleOffsets,
        ReadOnlySpan<byte> closed, ReadOnlySpan<ulong> styles = default) =>
        ReplaceBodiesCore(products, positions, indices, vertexOffsets, triangleOffsets, closed, styles);

    private unsafe IfcBodyReplacement ReplaceBodiesCore<T>(ReadOnlySpan<ulong> products, ReadOnlySpan<T> positions,
        ReadOnlySpan<uint> indices, ReadOnlySpan<ulong> vertexOffsets, ReadOnlySpan<ulong> triangleOffsets,
        ReadOnlySpan<byte> closed, ReadOnlySpan<ulong> styles) where T : unmanaged
    {
        lock (gate)
        {
            try
            {
                using var lease = Lease();
                IfcEditModel.Require(1UL << 48);
                if (products.IsEmpty || products.Length != closed.Length)
                    throw new ArgumentException("Supply one product per mesh.", nameof(products));
                if (!styles.IsEmpty && styles.Length != products.Length)
                    throw new ArgumentException("Supply one style per product or omit the column.", nameof(styles));
                var meshes = model.AddTriangleMeshesCore(positions, indices, vertexOffsets, triangleOffsets, closed,
                    null, cancellationToken, token).CreatedIds!;
                if (meshes.RowIds.Count != products.Length)
                    throw new IfcException("Unexpected mesh count from the native builder.");
                var ids = meshes.RowIds as ulong[] ?? meshes.RowIds.ToArray();
                fixed (ulong* targets = products, items = ids, overrides = styles)
                {
                    var status = EditNative.StageReplaceBodies(model.Handle, token, targets, items, overrides,
                        (ulong)products.Length, out var result, out var error);
                    var changes = IfcEditModel.Mutation(status, result, error, cancellationToken, helper: true);
                    cancellationToken.ThrowIfCancellationRequested();
                    return new(meshes, changes.RemovedIds);
                }
            }
            catch { Dispose(); throw; }
        }
    }
}

internal static unsafe partial class EditNative
{
    [LibraryImport(Library, EntryPoint = "slopifc_native_edit_stage_replace_bodies")]
    internal static partial uint StageReplaceBodies(EditModelHandle model, ulong token, ulong* products,
        ulong* items, ulong* styles, ulong count, out nint result, out nint error);
}
