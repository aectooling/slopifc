"""Tests for openings.py: python openings_test.py [--slopifc EXE] (needs IfcOpenShell).

With an executable, its own report on the generated model is explained too.
"""
import json
import math
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

import ifcopenshell
import ifcopenshell.guid
import numpy as np

import openings


TOLERANCE = 1e-5
CUBE = np.array([[0, 2, 1], [0, 3, 2], [4, 5, 6], [4, 6, 7], [0, 1, 5], [0, 5, 4],
                 [1, 2, 6], [1, 6, 5], [2, 3, 7], [2, 7, 6], [3, 0, 4], [3, 4, 7]])
EXE = None
# A 4 m wall, 0.2 m thick and 3 m high, whose outline already has a 1 m doorway.
WALL = [(0, 0), (1, 0), (1, 2), (2, 2), (2, 0), (4, 0), (4, 3), (0, 3)]


def box(lo, hi):
    x, y, z = zip(lo, hi)
    points = [(x[i], y[j], z[k]) for k in (0, 1) for i, j in ((0, 0), (1, 0), (1, 1), (0, 1))]
    return np.array(points, float), CUBE


def turned(mesh, degrees, shift=(0, 0, 0)):
    c, s = math.cos(math.radians(degrees)), math.sin(math.radians(degrees))
    return mesh[0] @ np.array([[c, s, 0], [-s, c, 0], [0, 0, 1]]) + shift, mesh[1]


def joined(*meshes):
    offset, points, faces = 0, [], []
    for p, f in meshes:
        points.append(p)
        faces.append(f + offset)
        offset += len(p)
    return np.concatenate(points), np.concatenate(faces)


def report_of(*records, **changes):
    return dict(dict(version=2, failure=None, truncated=False, observed_count=len(records),
                     stored_count=len(records), records=list(records)), **changes)


def miss(product, opening, count=1, **changes):
    return dict(dict(product_id=str(product), sub_id=str(opening), reason="opening_fallback",
                     detail=openings.DETAIL, occurrences=count), **changes)


# The same wall as touching boxes would hide inner faces, so build the prism.
def doorway(outline=WALL):
    n = len(outline)
    points = np.array([(x, y, z) for y in (0, 0.2) for x, z in outline], float)
    cap = [(0, 1, 2), (0, 2, 7), (7, 2, 3), (7, 3, 6), (6, 3, 4), (6, 4, 5)]
    faces = cap + [(c + n, b + n, a + n) for a, b, c in cap]
    for i in range(n):
        j = (i + 1) % n
        faces += [(i, n + i, n + j), (i, n + j, j)]
    return points, np.array(faces)


class Measures(unittest.TestCase):
    def test_shared_volume_matches_known_solids(self):
        a = box((0, 0, 0), (1, 1, 1))
        self.assertAlmostEqual(openings.shared_volume(a, box((.5, .5, .5), (2, 2, 2)), openings.Budget()), .125, 12)
        self.assertAlmostEqual(openings.shared_volume(a, box((.2, .2, .2), (.4, .4, .4)), openings.Budget()), .008, 12)
        self.assertAlmostEqual(openings.shared_volume(a, box((1, 0, 0), (2, 1, 1)), openings.Budget()), 0, 12)
        # A unit square and the same square turned by 45 degrees share an octagon.
        centered = box((-.5, -.5, 0), (.5, .5, 1))
        self.assertAlmostEqual(openings.shared_volume(centered, turned(centered, 45), openings.Budget()), 2 * (math.sqrt(2) - 1), 12)
        wall = doorway()
        self.assertIsNone(openings.defect(*wall, openings.Budget()))
        self.assertAlmostEqual(openings.shared_volume(wall, box((-1, -1, -1), (5, 1, 4)), openings.Budget()), 2, 12)
        self.assertAlmostEqual(openings.shared_volume(box((.5, 0, 0), (2.5, .2, 1)), wall, openings.Budget()), .2, 12)

    def test_distance_between_faces_edges_and_corners(self):
        a = box((0, 0, 0), (1, 1, 1))
        self.assertAlmostEqual(openings.distance(a, box((1.25, 0, 0), (2, 1, 1)), openings.Budget()), .25, 12)
        self.assertAlmostEqual(openings.distance(a, box((2, 2, 2), (3, 3, 3)), openings.Budget()), math.sqrt(3), 12)
        # Two crossed bars: only the middles of their edges are close.
        bar = box((-5, -.1, 0), (5, .1, .2))
        edge = np.array([[1, 0, 0], [0, math.sqrt(.5), -math.sqrt(.5)], [0, math.sqrt(.5), math.sqrt(.5)]])
        ridge = (box((-5, -.1, -.1), (5, .1, .1))[0] @ edge.T, CUBE)
        low = (ridge[0][:, [1, 0, 2]] * [-1, 1, 1] - [0, 0, .5], CUBE)
        self.assertAlmostEqual(openings.distance(ridge, low, openings.Budget()), .5 - .2 * math.sqrt(2), 12)
        self.assertAlmostEqual(openings.distance(bar, turned(bar, 90, (0, 0, .7)), openings.Budget()), .5, 12)


class Classes(unittest.TestCase):
    def classify(self, opening, host=None):
        return openings.classify(host or doorway(), opening, TOLERANCE, openings.Budget())

    def relation(self, opening, host=None):
        return self.classify(opening, host)["relation"]

    def test_each_relation(self):
        for expected, lo, hi in (
                ("cuts", (2.5, -.1, 1), (3, .3, 2)),
                ("cuts", (.999, -.1, 0), (2, .3, 2)),
                ("separated", (4.001, 0, 0), (5, .2, 1)),
                ("separated", (1, .2011, 0), (2, .4, 1)),
                ("touching", (4, 0, 0), (5, .2, 1)),
                ("touching", (4.000005, 0, 0), (5, .2, 1)),
                ("touching", (3.999995, 0, 0), (5, .2, 1)),
                ("void_candidate", (1, 0, 0), (2, .2, 2)),
                ("void_candidate", (1, -1, 0), (2, 1, 2)),
                ("void_candidate", (1.2, -.1, .2), (1.8, .3, 1.8)),
                # Below the wall, or reaching out of the doorway both ways.
                ("touching", (1, 0, -1), (2, .2, 0)),
                ("ambiguous", (1.2, -.5, -1), (1.8, .5, 1))):
            with self.subTest(lo=lo, hi=hi):
                self.assertEqual(self.relation(box(lo, hi)), expected)

    def test_box_overlap_alone_is_not_a_cut_or_a_void(self):
        host = turned(box((-2, -.1, 0), (2, .1, 3)), 45)
        self.assertEqual(self.relation(box((1, -1, 1), (1.2, -.8, 2)), host), "separated")
        # One pier on either side of a corner that only dips into the host's box.
        piers = joined(box((0, 0, 0), (1, .2, 3)), box((2, 0, 0), (3, .2, 3)))
        found = self.classify(box((1.2, -2, 2.8), (1.8, .05, 5)), piers)
        self.assertEqual((found["relation"], found["enclosed"]), ("ambiguous", 1))

    def test_a_wide_gap_is_not_a_void(self):
        # A U with 0.2 m legs, 9.6 m apart. The opening has material on both sides.
        host = doorway([(0, 0), (.2, 0), (.2, 3), (9.8, 3), (9.8, 0), (10, 0), (10, 4), (0, 4)])
        self.assertIsNone(openings.defect(*host, openings.Budget()))
        for name, x, z, gap in (("floating", 4, 1, 1), ("at one leg", .2, 1, 0)):
            with self.subTest(name):
                found = self.classify(box((x, 0, z), (x + 1, .2, z + 1)), host)
                self.assertEqual((found["relation"], found["enclosed"], found["filled"]), ("ambiguous", 1, 0))
                self.assertAlmostEqual(found["distance_m"], gap, 9)
        self.assertEqual(self.relation(box((.2, 0, 0), (9.8, .2, 1)), host), "void_candidate")

    def test_thin_openings_get_finer_samples_or_none(self):
        # Two thin strips in the doorway, which the coarse samples miss.
        strips = joined(box((1.1, .02, .1), (1.13, .18, 1.9)), box((1.87, .02, .1), (1.9, .18, 1.9)))
        found = self.classify(strips)
        self.assertEqual((found["relation"], found["enclosed"], found["filled"]), ("ambiguous", 1, 0))
        self.assertGreaterEqual(found["samples"], openings.SAMPLES)
        strips = joined(box((1.1, .02, .1), (1.101, .18, 1.9)), box((1.899, .02, .1), (1.9, .18, 1.9)))
        found = self.classify(strips)
        self.assertEqual((found["relation"], found["samples"], found["enclosed"]), ("ambiguous", 0, None))
        self.assertAlmostEqual(found["distance_m"], .1, 9)
        # Only the bounds of this turned box enter the wall's box, so it needs no samples.
        found = self.classify(turned(box((-.5, -.5, 1), (.5, .5, 2)), 45, (4.3, .8, 0)))
        self.assertEqual(found["relation"], "separated")
        self.assertNotIn("samples", found)

    def test_few_samples_do_not_make_a_void(self):
        opening = box((1, 0, 0), (2, .2, 2))
        real = openings.enclosed
        self.addCleanup(setattr, openings, "enclosed", real)
        for samples, expected in ((openings.SAMPLES - 1, "ambiguous"), (openings.SAMPLES, "void_candidate")):
            openings.enclosed = lambda *_: (1.0, 1.0, samples)
            self.assertEqual(self.relation(opening), expected)

    def test_small_overlap_is_neither_hidden_nor_called_a_cut(self):
        # The corner of a turned box reaches 1 mm into the wall's face.
        r = math.sqrt(.5)
        found = self.classify(turned(box((-.5, -.5, 1), (.5, .5, 2)), 45, (3, .2 + r - .001, 0)))
        self.assertAlmostEqual(found["shared_volume_m3"], 1e-6, 12)
        self.assertEqual(found["relation"], "ambiguous")

    def test_unsound_meshes_are_rejected(self):
        cube = box((0, 0, 0), (1, 1, 1))
        points, faces = cube
        flat = np.append(faces, [[0, 1, 1]], 0)
        inward = (box((2, 0, 0), (3, .5, .5))[0], faces[:, ::-1])
        crossed = joined(cube, turned(box((-.5, -.5, .2), (.5, .5, .8)), 30, (1, .5, 0)))
        for mesh, reason in (((points, faces[1:]), "open mesh"), ((points, faces[:, ::-1]), "without positive volume"),
                             ((points, faces[:0]), "empty"), ((points * np.nan, faces), "non-finite"),
                             ((points, flat), "degenerate"), (joined(cube, cube), "duplicated"),
                             (joined(cube, box((.1, .1, .1), (.9, .9, .9))), "overlapping"),
                             (joined(cube, inward), "inverted"), (crossed, "overlapping")):
            with self.subTest(reason=reason):
                self.assertIn(reason, openings.defect(*mesh, openings.Budget()) or "sound")
        hollow = joined(cube, (box((.2, .2, .2), (.8, .8, .8))[0], faces[:, ::-1]))
        for mesh in (cube, doorway(), hollow, joined(cube, box((2, 0, 0), (3, 1, 1)))):
            self.assertIsNone(openings.defect(*mesh, openings.Budget()))

    def test_bounds_gap_is_a_lower_bound(self):
        a, b = box((0, 0, 0), (1, 1, 1)), box((4, 5, 0), (5, 6, 1))
        self.assertAlmostEqual(openings.bounds_gap(a, b), 5, 12)
        self.assertLessEqual(openings.bounds_gap(a, b), openings.distance(a, b, openings.Budget()) + 1e-12)
        self.assertEqual(openings.bounds_gap(a, box((.5, .5, .5), (2, 2, 2))), 0)
        self.assertEqual(openings.bounds_gap(a, (b[0], b[1][:0])), 0)
        self.assertEqual(openings.bounds_gap(a, (b[0][:0], b[1][:0])), 0)
        points = b[0].copy()
        points[3, 2] = np.inf
        self.assertEqual(openings.bounds_gap(a, (points, b[1])), 0)

    def test_coverage(self):
        small, large = box((.2, .2, .2), (.8, .8, .8)), box((0, 0, 0), (1, 1, 1))
        # Its bounds contain the small one, which is partly in its gap.
        pair = joined(box((0, 0, 0), (.4, 1, 1)), box((.6, 0, 0), (1, 1, 1)))
        meshes = dict(a=small, b=large, c=large, d=pair)
        self.assertEqual(openings.coverage(meshes, TOLERANCE, openings.Budget()),
                         dict(a=["b", "c"], b=["c"], c=["b"], d=["b", "c"]))
        self.assertEqual(openings.coverage(meshes, TOLERANCE, openings.Budget(total=1)), dict.fromkeys("abcd"))
        many = {k: large for k in range(2001)}
        self.assertEqual(set(openings.coverage(many, TOLERANCE, openings.Budget()).values()), {None})

    def test_work_is_bounded(self):
        cube = box((0, 0, 0), (1, 1, 1))
        for call in (openings.shared_volume, openings.distance, openings.enclosed):
            with self.assertRaises(openings.TooMuchWork):
                call(cube, cube, openings.Budget(step=100))
        budget = openings.Budget()
        openings.shared_volume(cube, cube, budget)
        cost = openings.TOTAL - budget.left
        # Clipping overlapping pieces is charged on top of comparing their bounds.
        self.assertGreater(cost, openings.CALL)
        budget = openings.Budget(total=cost)
        openings.shared_volume(cube, cube, budget)
        with self.assertRaises(openings.TooMuchWork):
            openings.shared_volume(cube, cube, budget)
        with self.assertRaises(openings.TooMuchWork):
            openings.defect(cube[0], np.zeros((10**6, 3), int), openings.Budget())


class Model:
    def __init__(self):
        f = self.f = ifcopenshell.file(schema="IFC4")
        p = f.createIfcCartesianPoint((0., 0., 0.))
        self.axes = f.createIfcAxis2Placement3D(p)
        self.context = f.createIfcGeometricRepresentationContext("Body", "Model", 3, 1e-5, self.axes)
        units = f.createIfcUnitAssignment([f.createIfcSIUnit(None, "LENGTHUNIT", None, "METRE")])
        f.createIfcProject(self.guid(), Name="p", RepresentationContexts=[self.context], UnitsInContext=units)
        c, s = math.cos(.5), math.sin(.5)
        self.place = f.createIfcLocalPlacement(None, f.createIfcAxis2Placement3D(
            f.createIfcCartesianPoint((700., -300., 12.)), f.createIfcDirection((0., 0., 1.)), f.createIfcDirection((c, s, 0.))))

    guid = staticmethod(ifcopenshell.guid.new)

    def product(self, kind, outline, y, depth):
        f = self.f
        # The sketch is in X and Z. Its normal, -Y, makes the sweep start at y + depth.
        at = f.createIfcAxis2Placement3D(f.createIfcCartesianPoint((0., y + depth, 0.)),
                                         f.createIfcDirection((0., -1., 0.)), f.createIfcDirection((1., 0., 0.)))
        points = [f.createIfcCartesianPoint((float(x), float(z))) for x, z in outline]
        profile = f.createIfcArbitraryClosedProfileDef("AREA", None, f.createIfcPolyline(points + points[:1]))
        solid = f.createIfcExtrudedAreaSolid(profile, at, f.createIfcDirection((0., 0., 1.)), depth)
        shape = f.createIfcShapeRepresentation(self.context, "Body", "SweptSolid", [solid])
        return f.create_entity(kind, self.guid(), ObjectPlacement=self.place,
                               Representation=f.createIfcProductDefinitionShape(None, None, [shape]))

    def wall(self, *cuts):
        wall = self.product("IfcWall", WALL, 0., .2)
        ids = []
        for x0, x1, z0, z1 in cuts:
            hole = self.product("IfcOpeningElement", [(x0, z0), (x1, z0), (x1, z1), (x0, z1)], -.1, .4)
            self.f.createIfcRelVoidsElement(self.guid(), RelatingBuildingElement=wall, RelatedOpeningElement=hole)
            ids.append(hole.id())
        return wall.id(), ids


class Reports(unittest.TestCase):
    def setUp(self):
        self.model = Model()
        self.wall, self.holes = self.model.wall((2.5, 3, 1, 2), (2.5, 3, 1, 2), (1, 2, 0, 2), (4.5, 5, 0, 1), (4, 5, 1, 2))
        self.reader = openings.Reader(self.model.f)

    def explain(self, first, count):
        return openings.explain(self.reader, self.wall, first, count, TOLERANCE)

    def test_every_opening_is_explained_and_counted(self):
        rows = self.explain(self.holes[2], 3)
        self.assertEqual([r["relation"] for r in rows], ["cuts", "cuts", "void_candidate", "separated", "touching"])
        self.assertEqual([r["covered_by"] for r in rows], [[self.holes[1]], [self.holes[0]], [], [], []])
        self.assertAlmostEqual(rows[3]["distance_m"], .5, 9)
        # Only one has its ID in the report. The siblings that cut are not in it.
        self.assertEqual([r["report"] for r in rows], ["not_reported", "not_reported", "named", "counted", "counted"])
        self.assertTrue(all(r["agrees"] for r in rows))

    def test_disagreement_is_visible(self):
        rows = self.explain(self.holes[2], 2)
        self.assertFalse(rows[0]["agrees"])
        self.assertEqual([r["report"] for r in rows], ["unknown", "unknown", "named", "unknown", "unknown"])
        self.assertFalse(self.explain(self.holes[0], 3)[0]["agrees"])

    def test_too_much_work_is_unresolved(self):
        for budget in (openings.Budget(step=200), openings.Budget(total=9000)):
            rows = openings.explain(self.reader, self.wall, self.holes[2], 3, TOLERANCE, budget)
            self.assertEqual(len(rows), 5)
            self.assertEqual(rows[-1]["relation"], "unresolved")
            self.assertIn("work limit", rows[-1]["reason"])
            self.assertFalse(rows[-1]["agrees"])
            self.assertEqual(rows[-1]["report"], "unknown")
            # Bounds are cheap and still tell this one apart.
            self.assertEqual(rows[3]["relation"], "separated")
            self.assertGreater(rows[3].get("distance_at_least_m", rows[3].get("distance_m")), .499)

    def test_open_surfaces_are_judged_by_bounds_alone(self):
        # Drop a triangle of the wall, then of every opening, then of both.
        read = self.reader.mesh
        for damaged in ({self.wall}, set(self.holes), {self.wall, *self.holes}):
            with self.subTest(damaged=len(damaged)):
                self.reader.mesh = lambda e: (lambda p, f, m: (p, f[1:] if e.id() in damaged else f, m))(*read(e))
                rows = self.explain(self.holes[3], 1)
                self.assertEqual([r["relation"] for r in rows], ["unresolved"] * 3 + ["separated", "unresolved"])
                self.assertAlmostEqual(rows[3]["distance_at_least_m"], .5, 9)
                self.assertNotIn("distance_m", rows[3])
                self.assertIn("open mesh", rows[3]["reason"])
                # As many misses as reported, but the unresolved ones may be misses too.
                self.assertEqual((rows[3]["measured_misses"], rows[3]["reported_misses"]), (1, 1))
                self.assertFalse(any(r["agrees"] for r in rows))
                self.assertEqual([r["report"] for r in rows], ["unknown"] * 3 + ["named", "unknown"])
                if self.holes[0] in damaged:
                    self.assertTrue(all(r["covered_by"] is None for r in rows))

    def test_missing_geometry_is_unresolved(self):
        self.model.f.by_id(self.holes[3]).Representation = None
        rows = self.explain(self.holes[2], 3)
        self.assertEqual(rows[3]["relation"], "unresolved")
        self.assertIn("opening:", rows[3]["reason"])
        self.assertFalse(rows[0]["agrees"])

    def test_placements(self):
        read, expected = self.reader.mesh, self.explain(self.holes[2], 3)
        mirror = np.diag([-1., 1, 1, 1])

        def change(ids, edit):
            self.reader.mesh = lambda e: edit(*read(e)) if e.id() in ids else read(e)
            return self.explain(self.holes[2], 3)

        # The same solids, described in mirrored axes.
        for ids in ({self.wall}, set(self.holes), {self.wall, *self.holes}):
            rows = change(ids, lambda p, f, m: (p @ mirror[:3, :3], f[:, ::-1], m @ mirror))
            self.assertEqual([r["relation"] for r in rows], [r["relation"] for r in expected])
            self.assertAlmostEqual(rows[0]["shared_volume_m3"], expected[0]["shared_volume_m3"], 9)
            self.assertTrue(rows[0]["agrees"])
        for bad in (np.zeros((4, 4)), np.diag([1., 1, 0, 1]), np.diag([2., 2, 2, 1]), np.full((4, 4), np.nan)):
            for ids in ({self.wall}, {self.holes[3]}):
                rows = change(ids, lambda p, f, m: (p, f, bad))
                self.assertEqual(rows[3]["relation"], "unresolved")
                self.assertIn("placement", rows[3]["reason"])
                self.assertFalse(rows[3]["agrees"])

    def test_wrong_or_incomplete_reports_are_refused(self):
        for product, opening in ((self.wall, 1), (self.holes[0], self.holes[1]), (10**7, self.holes[0]), (2**63, 1)):
            with self.assertRaisesRegex(ValueError, "another model"):
                self.reader.openings(product, opening)
        self.assertEqual(openings.records(report_of()), {})
        self.assertEqual(openings.records(report_of(miss(1, 2, 3), dict(detail="unspecified"))), {1: (2, 3)})
        row = miss(1, 2)
        no_failure = report_of()
        del no_failure["failure"]
        for bad in ([], None, "x", {}, no_failure, report_of(version=1), report_of(truncated=True),
                    report_of(truncated=0),
                    report_of(failure="OutOfMemory"), report_of(records=None), report_of(records={}),
                    report_of(row, stored_count=2), report_of(row, observed_count=2), report_of(row, stored_count=True),
                    report_of(7), report_of({}), report_of(dict(detail=None)), report_of(row, row),
                    *(report_of(dict(row, occurrences=n)) for n in (0, -1, True, 1.0, "1", None)),
                    *(report_of(dict(row, **{key: i})) for key in ("product_id", "sub_id")
                      for i in (None, 2, "", "0", "-2", " 2", "2\n", "x", "9" * 30)),
                    *(report_of(dict(row, reason=r)) for r in (None, "unsupported_item"))):
            with self.subTest(bad=bad), self.assertRaises(ValueError):
                openings.records(bad)

    def test_unusable_input_is_not_reported_as_disagreement(self):
        with tempfile.TemporaryDirectory() as tmp:
            model, other, report = Path(tmp, "m.ifc"), Path(tmp, "other.ifc"), Path(tmp, "r.json")
            self.model.f.write(str(model))
            text = model.read_text()
            self.assertIn("FILE_SCHEMA(('IFC4'))", text)
            other.write_text(text.replace("FILE_SCHEMA(('IFC4'))", "FILE_SCHEMA(('IFC4X2'))"))
            full = json.dumps(report_of(miss(self.wall, self.holes[2], 3)))
            none = json.dumps(report_of())
            for name, path, content, expected in (
                    ("good", model, full, 0), ("no misses", model, none, 0),
                    ("wrong count", model, json.dumps(report_of(miss(self.wall, self.holes[2], 2))), 1),
                    ("schema", other, full, 2), ("missing model", Path(tmp, "no.ifc"), none, 2),
                    ("not a model", report, none, 2), ("another model", model, json.dumps(report_of(miss(1, 2))), 2),
                    ("failed", model, json.dumps(report_of(failure="OutOfMemory")), 2),
                    ("cut short", model, full[:-9], 2), ("not text", model, "\0", 2), ("list", model, "[]", 2),
                    ("nested", model, "[" * 200_000, 2)):
                with self.subTest(name):
                    report.write_text(content)
                    run = subprocess.run([sys.executable, openings.__file__, path, report],
                                         capture_output=True, text=True, timeout=60)
                    self.assertEqual(run.returncode, expected, run.stderr)
                    self.assertNotIn("Traceback", run.stderr)
                    if expected == 2:
                        self.assertEqual(run.stdout, "")

    def test_engine_report(self):
        if not EXE:
            self.skipTest("no --slopifc executable")
        script = str(Path(openings.__file__))
        with tempfile.TemporaryDirectory() as tmp:
            model, report = Path(tmp, "walls.ifc"), Path(tmp, "report.json")
            self.model.f.write(str(model))
            before = model.read_bytes()
            subprocess.run([EXE, "convert", model, "--output", Path(tmp, "out.glb"), "--geometry-report", report,
                            "--diagnostic-capacity", "100"], check=True, capture_output=True, timeout=60)
            run = subprocess.run([sys.executable, script, model, report], capture_output=True, text=True, timeout=60)
            self.assertEqual(run.returncode, 0, run.stderr)
            rows = [json.loads(line) for line in run.stdout.splitlines()]
            self.assertEqual([r["relation"] for r in rows], ["cuts", "cuts", "void_candidate", "separated", "touching"])
            self.assertEqual({r["reported_misses"] for r in rows}, {3})
            self.assertEqual(model.read_bytes(), before)
            # One count that is off has to fail the command.
            data = json.loads(report.read_bytes())
            next(r for r in data["records"] if r["detail"] == openings.DETAIL)["occurrences"] += 1
            report.write_text(json.dumps(data))
            run = subprocess.run([sys.executable, script, model, report], capture_output=True, text=True, timeout=60)
            self.assertEqual(run.returncode, 1, run.stderr)


if __name__ == "__main__":
    if "--slopifc" in sys.argv:
        at = sys.argv.index("--slopifc")
        EXE = os.path.abspath(sys.argv[at + 1])
        del sys.argv[at:at + 2]
    unittest.main()
