using SlopIfc.Grasshopper.Types;

namespace SlopIfc.Grasshopper.Services;

public sealed partial class ModelSession
{
    /// <summary>Evaluates a compiled IDS program against this model's current content, under a lease and
    /// the session's lifetime: a live session at its committed revision, an applied or Data only model
    /// through its overlay, and an opened or created model through the frozen edit base attached to the
    /// bytes it already holds (no second parse, no geometry).</summary>
    internal IfcIdsReport EvaluateIds(IfcIdsProgram program, IfcIdsOptions options, CancellationToken token)
    {
        ArgumentNullException.ThrowIfNull(program);
        if (live is not null) return Read((_, cancellation) => live.EvaluateIds(program, options, cancellation), token);
        return WithContent((overlay, cancellation) =>
        {
            var report = overlay is not null ? overlay.EvaluateIds(program, options, cancellation)
                : source.EditBase.Get(GetSourceDigest(cancellation), cancellation).EvaluateIds(program, options, cancellation);
            cancellation.ThrowIfCancellationRequested();
            return report;
        }, token);
    }

    /// <summary>Clash detection over this model's drawn geometry: the live projection, an applied model's
    /// own projection when it changed geometry, else the opened model. Distances and points are metres in
    /// IFC world coordinates. Express IDs in the report are this session's.</summary>
    internal IfcClashReport DetectClashes(IReadOnlyCollection<ulong>? setA, IReadOnlyCollection<ulong>? setB, IfcClashOptions options,
        CancellationToken token)
    {
        RequireGeometry();
        return ReadGeometry((reader, cancellation) => IfcClashDetector.Detect(reader, setA, setB, options, cancellation), token);
    }

    /// <summary>This model's elements for <paramref name="ids"/>, aligned, null where the model holds none.</summary>
    internal ElementGoo?[] ElementsOrNull(IReadOnlyList<ulong> ids, CancellationToken token = default) => Read((native, cancellation) =>
    {
        var result = new ElementGoo?[ids.Count];
        for (var i = 0; i < ids.Count; i++)
        {
            cancellation.ThrowIfCancellationRequested();
            if (ids[i] != 0 && native.Find(ids[i]) is { } entity) result[i] = Capture(entity);
        }
        return result;
    }, token);
}
