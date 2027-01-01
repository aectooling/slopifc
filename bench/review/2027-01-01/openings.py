"""Explain the opening_no_intersection records of a geometry report.

The report names the first such opening of each product and counts the rest.
This reads the model with IfcOpenShell, measures every direct opening of those
products against the host without its openings, and prints one JSON line per
opening. It changes neither the model nor the report.

  separated       a measured gap lies between the opening and the host
  touching        they meet within the tolerance and share no volume
  void_candidate  the host seems to leave this space empty already: every
                  sampled point has material on both sides, and the opening
                  takes up at least half of that gap. A hint from samples, not
                  proof that the gap was meant for this opening
  ambiguous       only part of it is like that, the gap is much wider, there
                  are too few samples to say, or the shared volume is too
                  small to tell a cut from rounding
  cuts            they share volume, so the opening is not one of the misses
  unresolved      unusable geometry or too much work; the reason is given

Distances are measured on closed meshes. Where a mesh is not sound or too large,
a gap between the bounds of both still shows that they are apart. Such a row has
distance_at_least_m in place of distance_m, and says in "reason" what was wrong.

Exits with 1 if any product has another number of misses than its report says or
an unresolved opening, and with 2 if the input cannot be used, such as a failed
or incomplete report, one from another model, or a model that IfcOpenShell does
not read.
"""
import argparse
from collections import Counter
import json
from pathlib import Path
import re
import sys

import numpy as np


DETAIL = "opening_no_intersection"
MISSES = ("separated", "touching", "void_candidate", "ambiguous")
# Most pairs of triangles, or of points and triangles, to compare at once, in
# one measurement and for one product. Each measurement costs at least CALL.
CHUNK, STEP, TOTAL, CALL = 200_000, 4_000_000, 60_000_000, 1_000
# A void_candidate needs this many samples, and has to span this share of the gap.
SAMPLES, FILL = 27, 0.5
ADVICE = dict(
    separated="Compare the opening's position and host relationship with the authoring model.",
    touching="Check whether the opening should reach into this host or belongs to its neighbor.",
    void_candidate="The host seems to have this gap already. Confirm in the authoring model that it is the intended one.",
    ambiguous="Inspect the opening and host together; the geometry does not settle it.",
    cuts="Not a miss. If covered_by is set, check whether both openings are needed.",
    unresolved="Resolve the stated problem before judging this opening.",
)


class TooMuchWork(Exception):
    pass


class Budget:
    """Bounds the work on one product, so that a huge mesh is left unresolved."""

    def __init__(self, total=None, step=None):
        self.left, self.step = total or TOTAL, step or STEP

    def charge(self, a, b):
        if a * b > self.step:
            raise TooMuchWork(f"work limit: {a} x {b} comparisons")
        self.spend(max(a * b, CALL))

    def spend(self, work):
        if work > self.left:
            raise TooMuchWork("work limit for this product")
        self.left -= work


def area_vectors(points, faces):
    p = points[faces]
    return np.cross(p[:, 1] - p[:, 0], p[:, 2] - p[:, 0])


def volume_of(points, faces):
    p = points[faces] - points.mean(axis=0)
    return float(np.einsum("ij,ij->i", p[:, 0], np.cross(p[:, 1], p[:, 2])).sum() / 6)


def defect(points, faces, budget):
    """Why a mesh does not bound a volume exactly once, or None."""
    if not len(faces) or not np.isfinite(points).all():
        return "empty or non-finite mesh"
    if len(faces) ** 2 > budget.step:
        raise TooMuchWork(f"work limit: {len(faces)} triangles")
    if not area_vectors(points, faces).any(axis=1).all():
        return "degenerate triangle"
    _, ids = np.unique(points, axis=0, return_inverse=True)
    t = ids.ravel()[faces]
    edges = Counter(zip(t.ravel().tolist(), t[:, [1, 2, 0]].ravel().tolist()))
    if any(edges[b, a] != n for (a, b), n in edges.items()):
        return "open mesh"
    if max(edges.values()) > 1:
        return "non-manifold edge or duplicated face"
    volume = volume_of(points, faces)
    if volume <= 0:
        return "mesh without positive volume"
    # With w turns of the surface around a point, this integrates w * w and
    # volume integrates w. They differ unless w is 0 or 1 everywhere, as in
    # duplicated or overlapping bodies, stray inverted ones and crossed faces.
    if abs(shared_volume((points, faces), (points, faces), budget) - volume) > 1e-6 * volume:
        return "overlapping, inverted or self-intersecting shells"
    return None


def volumes(tets):
    e = tets[:, 1:] - tets[:, :1]
    return np.einsum("ij,ij->i", e[:, 0], np.cross(e[:, 1], e[:, 2])) / 6


def clip(tets, weights, origin, normal):
    """Keep what lies behind one plane per tetrahedron, as tetrahedra."""
    d = np.einsum("nij,nj->ni", tets - origin[:, None], normal)
    order = np.argsort(d, axis=1, kind="stable")
    d = np.take_along_axis(d, order, 1)
    t = np.take_along_axis(tets, order[:, :, None], 1)
    inside = (d <= 0).sum(axis=1)
    rows = [np.flatnonzero(inside == 4)]
    parts = [t[rows[0]]]

    def cross(at, i, j):
        f = d[at, i] / (d[at, i] - d[at, j])
        return t[at, i] + f[:, None] * (t[at, j] - t[at, i])

    one = np.flatnonzero(inside == 1)
    parts.append(np.stack([t[one, 0]] + [cross(one, 0, j) for j in (1, 2, 3)], 1))
    rows.append(one)
    for count, ends in ((2, (((0, 0), (0, 2), (0, 3)), ((1, 1), (1, 2), (1, 3)))),
                        (3, (((0, 0), (1, 1), (2, 2)), ((0, 3), (1, 3), (2, 3))))):
        at = np.flatnonzero(inside == count)
        a, b = ([t[at, i] if i == j else cross(at, i, j) for i, j in end] for end in ends)
        for corners in ((a[0], a[1], a[2], b[0]), (a[1], a[2], b[0], b[1]), (a[2], b[0], b[1], b[2])):
            parts.append(np.stack(corners, 1))
            rows.append(at)
    return np.concatenate(parts), weights[np.concatenate(rows)], np.concatenate(rows)


def blocks(count, width):
    """Slices of count rows which are each compared with width others."""
    size = max(1, CHUNK // max(width, 1))
    return (slice(i, i + size) for i in range(0, count, size))


def shared_volume(a, b, budget):
    """Volume inside both closed meshes, from signed tetrahedra."""
    budget.charge(len(a[1]), len(b[1]))
    origin = (b[0].min(axis=0) + b[0].max(axis=0)) / 2
    solids = []
    for points, faces in (a, b):
        tets = np.concatenate([np.zeros((len(faces), 1, 3)), points[faces] - origin], 1)
        size = volumes(tets)
        keep = size != 0
        solids.append((tets[keep], np.sign(size[keep])))
    (ta, sa), (tb, sb) = solids
    total = 0.0
    for part in blocks(len(ta), len(tb)):
        here, signs = ta[part], sa[part]
        apart = ((here.min(1)[:, None] >= tb.max(1)[None]) | (tb.min(1)[None] >= here.max(1)[:, None])).any(2)
        i, j = np.nonzero(~apart)
        tets, weights, cutters = here[i], signs[i] * sb[j], tb[j]
        for k in range(4):
            budget.spend(len(tets))
            corners = cutters[:, [n for n in range(4) if n != k]]
            normal = np.cross(corners[:, 1] - corners[:, 0], corners[:, 2] - corners[:, 0])
            side = np.einsum("ij,ij->i", cutters[:, k] - corners[:, 0], normal)
            tets, weights, rows = clip(tets, weights, corners[:, 0], normal * -np.sign(side)[:, None])
            cutters = cutters[rows]
        total += float((abs(volumes(tets)) * weights).sum())
    return total


def point_triangle(points, tri):
    """Squared distance from each point to each triangle's face or edges."""
    best = np.full((len(points), len(tri)), np.inf)
    normal = np.cross(tri[:, 1] - tri[:, 0], tri[:, 2] - tri[:, 0])
    size = (normal * normal).sum(1)
    within = np.broadcast_to(size > 0, best.shape).copy()
    for k in range(3):
        start, edge = tri[:, k], tri[:, (k + 1) % 3] - tri[:, k]
        off = points[:, None] - start[None]
        length = (edge * edge).sum(1)
        t = np.clip((off * edge).sum(2) / np.where(length > 0, length, 1), 0, 1)
        gap = off - t[:, :, None] * edge
        best = np.minimum(best, (gap * gap).sum(2))
        within &= (off * np.cross(normal, edge)).sum(2) >= 0
    plane = ((points[:, None] - tri[None, :, 0]) * normal).sum(2) ** 2 / np.where(size > 0, size, 1)
    return np.where(within, plane, best)


def nearest(points, tri):
    return min(point_triangle(points[part], tri).min() for part in blocks(len(points), len(tri)))


def distance(a, b, budget):
    """Smallest distance between the surfaces of two meshes that share no volume."""
    if len(a[1]) > len(b[1]):
        a, b = b, a
    budget.charge(len(a[1]), len(b[1]))
    budget.charge(len(a[0]), len(b[1]))
    budget.charge(len(b[0]), len(a[1]))
    ta, tb = a[0][a[1]], b[0][b[1]]
    best = min(nearest(a[0], tb), nearest(b[0], ta))
    # Crossing edges. The closest points at the ends are covered above.
    p, d = ta.reshape(-1, 3), (ta[:, [1, 2, 0]] - ta).reshape(-1, 3)
    q, e = tb.reshape(-1, 3), (tb[:, [1, 2, 0]] - tb).reshape(-1, 3)
    for start, edge in zip(p, d):
        n = np.cross(edge, e)
        size = (n * n).sum(1)
        ok = size > 1e-18 * (edge @ edge) * (e * e).sum(1)
        w, n, size = (q - start)[ok], n[ok], size[ok]
        s = (np.cross(w, e[ok]) * n).sum(1) / size
        t = (np.cross(w, edge) * n).sum(1) / size
        hit = (s >= 0) & (s <= 1) & (t >= 0) & (t <= 1)
        if hit.any():
            best = min(best, ((w * n).sum(1)[hit] ** 2 / size[hit]).min())
    return float(np.sqrt(best))


def crossings(mesh, points, direction, budget):
    """Per ray: how often it meets the mesh ahead, and the nearest hits ahead and behind."""
    budget.charge(len(points), len(mesh[1]))
    p = mesh[0][mesh[1]]
    a, e1, e2 = p[:, 0], p[:, 1] - p[:, 0], p[:, 2] - p[:, 0]
    q = np.cross(direction, e2)
    det = (e1 * q).sum(1)
    keep = abs(det) > 1e-14
    a, e1, e2, q, det = a[keep], e1[keep], e2[keep], q[keep], det[keep]
    count, ahead, behind = np.zeros(len(points), int), np.full(len(points), np.inf), np.full(len(points), np.inf)
    for part in blocks(len(points), len(a)):
        s = points[part][:, None] - a
        r = np.cross(s, e1)
        u, v, t = (s * q).sum(2) / det, (r @ direction) / det, (r * e2).sum(2) / det
        hit = (u >= 0) & (v >= 0) & (u + v <= 1)
        count[part] = (hit & (t > 0)).sum(1)
        ahead[part] = np.where(hit & (t > 0), t, np.inf).min(1, initial=np.inf)
        behind[part] = np.where(hit & (t < 0), -t, np.inf).min(1, initial=np.inf)
    return count, ahead, behind


def enclosed(host, opening, budget):
    """(enclosed, filled, samples) of the part of the opening within the host's box.

    enclosed is the share of samples with host material on both sides along an
    axis of the host's own placement. filled also needs the opening to span
    enough of that gap. Both are None without samples.
    """
    lo = np.maximum(host[0].min(axis=0), opening[0].min(axis=0))
    hi = np.minimum(host[0].max(axis=0), opening[0].max(axis=0))
    # A slight tilt keeps rays off shared edges.
    tilt = np.array([1.1e-6, 1.7e-6, 2.3e-6])
    points = np.empty((0, 3))
    for count in (9, 27):  # the finer grid is for thin or slanted openings
        steps = (np.arange(count) + 0.47) / count
        grid = lo + (hi - lo) * np.stack(np.meshgrid(steps, steps, steps, indexing="ij"), -1).reshape(-1, 3)
        try:
            points = grid[crossings(opening, grid, np.array([1, 0, 0]) + tilt, budget)[0] % 2 == 1]
        except TooMuchWork:
            if count == 9:
                raise
        if len(points) >= SAMPLES:
            break
    if not len(points):
        return None, None, 0
    between, filled = np.zeros(len(points), bool), np.zeros(len(points), bool)
    for axis in np.eye(3):
        gap = np.add(*crossings(host, points, axis + tilt, budget)[1:])
        chord = np.add(*crossings(opening, points, axis + tilt, budget)[1:])
        between |= np.isfinite(gap)
        filled |= np.isfinite(gap) & (chord >= FILL * gap)
    return float(between.mean()), float(filled.mean()), len(points)


def block(lo, hi):
    """The mesh of a box."""
    points = np.array([[(lo, hi)[i >> k & 1][k] for k in range(3)] for i in range(8)])
    return points, np.array([[0, 2, 3], [0, 3, 1], [4, 5, 7], [4, 7, 6], [0, 1, 5], [0, 5, 4],
                             [2, 6, 7], [2, 7, 3], [0, 4, 6], [0, 6, 2], [1, 3, 7], [1, 7, 5]])


def classify(host, opening, tolerance, budget):
    """Relation and measurements of two sound (points, faces) meshes in the host's frame."""
    lo = np.maximum(host[0].min(axis=0), opening[0].min(axis=0))
    hi = np.minimum(host[0].max(axis=0), opening[0].max(axis=0))
    extent = np.sort(hi - lo)
    result, near, void = {}, False, False
    if extent[0] > tolerance:
        shared = shared_volume(host, opening, budget)
        result["shared_volume_m3"] = max(shared, 0.0)
        # More than a film over the whole common box is a cut. Less can still
        # be a small cut, unless it is as thin as the tolerance both ways.
        if shared > tolerance * extent[1] * extent[2]:
            return dict(relation="cuts", **result)
        film = 10 * tolerance ** 2 * extent[2]
        # The opening's bounds can enter the host's box where the opening does not.
        if shared > film or shared_volume(opening, block(lo, hi), budget) > film:
            share, filled, samples = enclosed(host, opening, budget)
            result.update(enclosed=share, filled=filled, samples=samples)
            if shared > film:
                return dict(relation="ambiguous", **result)
            # Without a sample nothing is known about the sides.
            near = share is None or share > 0
            # A hole may be longer than the host is thick, but its outline has to
            # lie within the host. A corner dipping into the host's box is no hint.
            inside = (opening[0].min(axis=0) >= lo - tolerance) & (opening[0].max(axis=0) <= hi + tolerance)
            void = filled == 1 and samples >= SAMPLES and inside.sum() >= 2
    gap = result["distance_m"] = distance(host, opening, budget)
    relation = "void_candidate" if void else "ambiguous" if near else "separated" if gap > tolerance else "touching"
    return dict(relation=relation, **result)


def bounds_gap(a, b):
    """Lower bound of the distance between two meshes, closed or not; 0 if unknown."""
    if not all(len(points) and len(faces) and np.isfinite(points).all() for points, faces in (a, b)):
        return 0.0
    gaps = np.maximum(a[0].min(axis=0) - b[0].max(axis=0), b[0].min(axis=0) - a[0].max(axis=0))
    return float(np.linalg.norm(np.maximum(gaps, 0)))


def coverage(meshes, tolerance, budget):
    """{opening: others that contain it, up to a film}, or None for what was not finished."""
    keys = list(meshes)
    result = dict.fromkeys(keys)
    if len(keys) > 2000:
        return result
    lo = np.array([meshes[k][0].min(axis=0) for k in keys]).reshape(-1, 3)
    hi = np.array([meshes[k][0].max(axis=0) for k in keys]).reshape(-1, 3)
    for i, key in enumerate(keys):
        around = (lo <= lo[i] + tolerance).all(1) & (hi >= hi[i] - tolerance).all(1)
        around[i] = False
        found = []
        try:
            for j in np.flatnonzero(around):
                volume = volume_of(*meshes[key])
                area = np.linalg.norm(area_vectors(*meshes[key]), axis=1).sum() / 2
                shared = shared_volume(meshes[keys[j]], meshes[key], budget)
                if shared >= volume - min(tolerance * area, 1e-3 * volume):
                    found.append(keys[j])
        except TooMuchWork:
            continue
        result[key] = found
    return result


def records(report):
    """Affected products as {product: (first opening, count)}; refuses anything but a complete report."""
    def whole(value, least=0):
        return type(value) is int and value >= least

    if not isinstance(report, dict) or report.get("version") != 2:
        raise ValueError("expected a version 2 geometry report")
    if report.get("failure", "missing") is not None:
        raise ValueError(f"the report is of a failed conversion: {report.get('failure', 'no failure field')}")
    if report.get("truncated") is not False:
        raise ValueError("the report is truncated; raise --diagnostic-capacity")
    rows = report.get("records")
    if not isinstance(rows, list) or not all(
            isinstance(row, dict) and isinstance(row.get("detail"), str) for row in rows):
        raise ValueError("the report has malformed records")
    if not all(whole(report.get(key)) and report[key] == len(rows) for key in ("observed_count", "stored_count")):
        raise ValueError("the report does not have as many records as it says")
    found = {}
    for row in rows:
        if row["detail"] != DETAIL:
            continue
        ids = [row.get("product_id"), row.get("sub_id")]
        if not all(isinstance(i, str) and re.fullmatch("[1-9][0-9]{0,19}", i) for i in ids):
            raise ValueError(f"{DETAIL} record with invalid IDs: {ids}")
        product, opening = map(int, ids)
        if row.get("reason") != "opening_fallback" or not whole(row.get("occurrences"), 1):
            raise ValueError(f"#{product} has a {DETAIL} record with an invalid reason or count")
        if product in found:
            raise ValueError(f"#{product} has two {DETAIL} records")
        found[product] = opening, row["occurrences"]
    return found


class Reader:
    def __init__(self, model):
        import ifcopenshell.geom
        self.create = ifcopenshell.geom.create_shape
        self.settings = ifcopenshell.geom.settings()
        self.settings.set("disable-opening-subtractions", True)
        self.model = model

    def mesh(self, element):
        shape = self.create(self.settings, element)
        points = np.array(shape.geometry.verts, dtype=float).reshape(-1, 3)
        faces = np.array(shape.geometry.faces, dtype=np.int64).reshape(-1, 3)
        return points, faces, np.array(shape.transformation.matrix).reshape(4, 4).T

    def openings(self, product, first):
        """Direct openings; refuses a report which belongs to another model."""
        try:
            host = self.model.by_id(product)
        except (RuntimeError, OverflowError):
            host = None
        found = {rel.RelatedOpeningElement.id(): rel.RelatedOpeningElement
                 for rel in getattr(host, "HasOpenings", None) or () if rel.RelatedOpeningElement}
        if first not in found:
            raise ValueError(f"#{first} is not an opening of #{product}; the report is from another model")
        return host, found


def explain(reader, product, first, count, tolerance, budget=None):
    """One row for each direct opening of a product, whether it misses or not."""
    budget = budget or Budget()
    host, openings = reader.openings(product, first)

    def read(name, element):
        """(mesh, frame, problem) of one element. An unsound mesh is returned too."""
        mesh = frame = None
        try:
            points, faces, frame = reader.mesh(element)
            # Distances only hold between rigid placements. A mirrored one is fine.
            turn = frame[:3, :3]
            if not (np.isfinite(frame).all() and np.allclose(turn.T @ turn, np.eye(3), atol=1e-6)):
                raise ValueError("placement is singular, scaled or not finite")
            mesh = points, faces
            problem = defect(points, faces, budget)
        except (RuntimeError, ValueError, TooMuchWork) as error:
            problem = str(error).strip() or "no geometry"
        return mesh, frame, problem and f"{name}: {problem}"

    body, frame, problem = read("host", host)
    found, meshes = {}, {}
    for key, opening in openings.items():
        mesh, placement, reason = read("opening", opening)
        if body and mesh:
            m = np.linalg.inv(frame) @ placement
            # Mirroring turns a mesh inside out, so turn its triangles back.
            faces = mesh[1] if np.linalg.det(m[:3, :3]) > 0 else mesh[1][:, ::-1]
            mesh = mesh[0] @ m[:3, :3].T + m[:3, 3], faces
            if not reason:
                meshes[key] = mesh
        reason = "; ".join(filter(None, (problem, reason)))
        if not reason:
            try:
                found[key] = classify(body, mesh, tolerance, budget)
                continue
            except TooMuchWork as error:
                reason = str(error)
        gap = bounds_gap(body, mesh) if body and mesh else 0.0
        found[key] = dict(relation="separated", distance_at_least_m=gap, reason=reason) if gap > tolerance else \
            dict(relation="unresolved", reason=reason)
    covered = coverage(meshes, tolerance, budget)
    # The report only counts the others, so say whether this check agrees. An
    # unresolved opening could be a miss too, so equal counts prove nothing then.
    relations = [f["relation"] for f in found.values()]
    misses = sum(r in MISSES for r in relations)
    agrees = misses == count and found[first]["relation"] in MISSES and "unresolved" not in relations
    rows = []
    for key, f in found.items():
        # Only the first miss has its ID in the report.
        status = "named" if key == first else "unknown" if not agrees else \
            "counted" if f["relation"] in MISSES else "not_reported"
        rows.append(dict(product=product, type=host.is_a(), global_id=host.GlobalId, opening=key,
                         opening_global_id=openings[key].GlobalId, report=status, **f, covered_by=covered.get(key),
                         reported_misses=count, measured_misses=misses, agrees=agrees, check=ADVICE[f["relation"]]))
    return rows


def open_model(path):
    import ifcopenshell
    try:
        return Reader(ifcopenshell.open(path))
    except (ifcopenshell.Error, RuntimeError) as error:
        raise ValueError(f"IfcOpenShell cannot read the model: {error}") from error


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("model", type=Path)
    parser.add_argument("report", type=Path, help="from convert --geometry-report")
    parser.add_argument("--tolerance", type=float, default=1e-5, help="metres (default: 1e-5)")
    options = parser.parse_args()
    if not 0 < options.tolerance < 1:
        parser.error("the tolerance must be between 0 and 1 metre")
    try:
        affected = records(json.loads(options.report.read_bytes()))
    except RecursionError as error:
        raise ValueError("the report is nested too deeply") from error
    reader = open_model(options.model)
    for product, (opening, _) in affected.items():
        reader.openings(product, opening)
    named, every, disagree = Counter(), Counter(), 0
    for product, (opening, count) in affected.items():
        rows = explain(reader, product, opening, count, options.tolerance)
        for row in rows:
            print(json.dumps(row))
            every[row["relation"]] += 1
            if row["report"] == "named":
                named[row["relation"]] += 1
        disagree += not rows[0]["agrees"]
    print(json.dumps(dict(products=len(affected), named_openings=named, all_openings=every,
                          products_disagreeing=disagree)), file=sys.stderr)
    return 1 if disagree else 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (OSError, ValueError) as error:
        print(f"openings.py: {error}", file=sys.stderr)
        sys.exit(2)
