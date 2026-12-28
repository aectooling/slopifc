using System.Text;
using System.Text.RegularExpressions;

namespace SlopIfc.Tests;

internal static partial class BimAuthoringChecks
{
    private static void MoveElements(Action<bool, string> check)
    {
        using var source = Create(out var ids);
        var a = source.CreateStraightWall(ids.Storey, (0, 0), (6, 0), 0.2, 3, "A").Id("wall_id");
        var b = source.CreateStraightWall(ids.Storey, (6, 0), (6, 4), 0.2, 3, "B").Id("wall_id");
        var c = source.CreateStraightWall(ids.Storey, (6, 4), (1, 4), 0.2, 3, "C").Id("wall_id");
        var inside = source.JoinWalls(a, b, "l_miter").Id("connection_id");
        var outside = source.JoinWalls(b, c, "l_miter").Id("connection_id");
        using var bytes = source.SaveBuffered();
        const ulong large = (1UL << 53) + 1;
        var text = Regex.Replace(Encoding.UTF8.GetString(bytes.Bytes), $@"#{b}\b", $"#{large}");
        b = large;
        using var model = IfcEditModel.Open(Encoding.UTF8.GetBytes(text));
        var end = model.RecognizeWallDetails(b).EndSkew;
        var start = model.RecognizeWallDetails(c).StartSkew;
        check(end != 0 && start != 0, "both boundary ends are mitred");
        var revision = model.GetRevision();
        Refused<IfcEditException>(model, () => model.MoveElements([], (0, 0, 0)));
        Refused<IfcEditException>(model, () => model.MoveElements([a, a], (0, 0, 0)));
        Refused<OperationCanceledException>(model, () => model.MoveElements([a], (1, 0, 0), cancellationToken: new(true)));
        var noop = model.MoveElements([b], (0, 0, 0));
        check(noop.Ids().Single() == b && noop.Parted().Count == 0 && model.GetRevision() == revision,
            "zero displacement leaves the group intact");
        var moved = model.MoveElements([b, a], (1, -2, 0.5), expectedRevision: revision);
        check(moved.Mutation?.Revision == revision + 1 && moved.Ids().SequenceEqual([b, a]) &&
            moved.Parted().Single() == new IfcPartedJoint(outside, b, c), "one revision reports the crossing path");
        Refused<IfcStaleRevisionException>(model, () => model.MoveElements([a], (1, 0, 0), expectedRevision: revision));
        model.Undo();
        check(model.Find(outside) != null && model.RecognizeWallDetails(b).ConnectedWallIds.Count == 2,
            "undo restores the boundary joint");
        model.Redo();
        using var saved = Reopen(model);
        check(saved.Find(inside) != null && saved.Find(outside) == null &&
            saved.RecognizeWallDetails(b).ConnectedWallIds.SequenceEqual([a]), "only the original internal joint remains");
        check(saved.RecognizeWallDetails(b).EndSkew == end && saved.RecognizeWallDetails(c).StartSkew == start,
            "the moving and stationary cuts survive reopening");
        double[] Origin(ulong id) => saved.RecognizeWall(id).GetProperty("local_origin").EnumerateArray()
            .Select(value => value.GetDouble()).ToArray();
        check(Origin(a).SequenceEqual([1, -2, 0.5]) && Origin(b).SequenceEqual([7, -2, 0.5]) &&
            Origin(c).SequenceEqual([6, 4, 0]), "only selected walls translate");
    }
}
