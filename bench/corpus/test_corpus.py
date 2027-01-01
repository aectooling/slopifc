"""Self-contained tests: python -m unittest discover -s bench/corpus"""
import argparse
import contextlib
import copy
import io
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest import mock

import numpy as np

import corpus
import repairs

CUBE = np.array([[x, y, z] for x in (0, 1) for y in (0, 1) for z in (0, 1)], np.float32)
FACES = np.array([[0, 1, 3], [0, 3, 2], [4, 6, 7], [4, 7, 5], [0, 4, 5], [0, 5, 1],
                  [2, 3, 7], [2, 7, 6], [0, 2, 6], [0, 6, 4], [1, 5, 7], [1, 7, 3]], np.uint32)


def write_glb(path, points=CUBE, faces=FACES, move=(0, 0, 0), flip=1):
    binary = points.tobytes() + faces.tobytes()
    doc = {"nodes": [{"children": [1], "matrix": [1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 10, 0, 0, 1]},
                     {"mesh": 0, "extras": {"ifcExpressId": "7"},
                      "matrix": [flip, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, *move, 1]}],
           "meshes": [{"primitives": [{"attributes": {"POSITION": 0}, "indices": 1}]}],
           "accessors": [{"bufferView": 0, "componentType": 5126, "count": len(points), "type": "VEC3"},
                         {"bufferView": 1, "componentType": 5125, "count": faces.size, "type": "SCALAR"}],
           "bufferViews": [{"byteLength": points.nbytes}, {"byteOffset": points.nbytes, "byteLength": faces.nbytes}]}
    text = json.dumps(doc).encode()
    text += b" " * (-len(text) % 4)
    size = 28 + len(text) + len(binary)
    path.write_bytes(b"glTF" + b"".join(n.to_bytes(4, "little") for n in (2, size, len(text))) +
                     b"JSON" + text + len(binary).to_bytes(4, "little") + b"BIN\0" + binary)


def model(name="m"):
    items = dict.fromkeys(("empty_items", "unsupported_items", "failed_items", "partial_items"), 0)
    return {"id": name, "sha256": "s", "parse": {"exit": 0, "stdout": "p"},
            "glb": {"exit": 0, "stdout": "g", "output": "o"},
            "report": {"failure": None, "truncated": False, "attempted": 5, "exported": 4,
                       "products": {"complete": 3, "partial": 1, "empty": 0, "unsupported": 1, "failed": 0},
                       "items": {"attempted_items": 9, "emitted_items": 8, **items}, "reasons": {"x": 1}, "details": {"x/a/model": 1}},
            "mesh": {"products": 1, "triangles": 12, "open_edges": 0}}


class Mesh(unittest.TestCase):
    def measure(self, **kw):
        with tempfile.TemporaryDirectory() as d:
            write_glb(Path(d) / "m.glb", **kw)
            ids, table = corpus.products(Path(d) / "m.glb")
        self.assertEqual(ids.tolist(), [7])
        return dict(zip(corpus.COLUMNS, table[0].tolist()))

    def test_closed_cube(self):
        row = self.measure(move=(0, 5, 0))
        self.assertEqual([row[k] for k in ("triangles", "open_edges", "crowded_edges", "degenerate")], [12, 0, 0, 0])
        self.assertAlmostEqual(row["area"], 6)
        self.assertAlmostEqual(row["volume"], 1)
        self.assertEqual([row[k] for k in corpus.COLUMNS[corpus.BOUNDS:]], [10, 5, 0, 11, 6, 1])

    def test_mirrored_placement_keeps_volume(self):
        self.assertAlmostEqual(self.measure(flip=-1)["volume"], 1)

    def test_open_and_degenerate(self):
        self.assertEqual(self.measure(faces=FACES[1:])["open_edges"], 3)
        row = self.measure(faces=np.vstack((FACES, [[0, 1, 1]])).astype(np.uint32))
        self.assertEqual((row["degenerate"], row["open_edges"]), (1, 0))

    def test_balanced_non_manifold_edge(self):
        # Two cubes that share only one edge: four users, two each way.
        other = CUBE + np.float32([1, 1, 0])
        row = self.measure(points=np.vstack((CUBE, other)), faces=np.vstack((FACES, FACES + 8)).astype(np.uint32))
        self.assertEqual((row["open_edges"], row["crowded_edges"]), (0, 1))

    def test_rejects_bad_data(self):
        bad = CUBE.copy()
        bad[0, 0] = np.nan
        with self.assertRaises(ValueError):
            self.measure(points=bad)
        with self.assertRaises(ValueError):
            self.measure(faces=FACES + np.uint32(1))


class Compare(unittest.TestCase):
    def changes(self, edit, before=None):
        a = before or model()
        b = copy.deepcopy(a)
        edit(b)
        return {c[0] for c in corpus.compare_model(a, b, None, None)}

    def test_identical(self):
        self.assertEqual(self.changes(lambda m: None), set())

    def test_repaired_hash_change_does_not_skip_a_regression(self):
        before = {**model(), "repaired_sha256": "a" * 64}
        kinds = self.changes(lambda m: m.update(repaired_sha256="b" * 64, glb={**m["glb"], "exit": 1}), before)
        self.assertIn("~repair output changed", kinds)
        self.assertIn("glb exit", kinds)

    def test_identical_output_requires_a_successful_export(self):
        self.assertTrue(corpus.same_glb(model()["glb"], model()["glb"]))
        for glb in ({"exit": 5}, {"exit": 0}, {"exit": 5, "output": "partial"}):
            self.assertFalse(corpus.same_glb(glb, glb))

    def test_exit_signs(self):
        def leave(code):
            return lambda m: m["parse"].update(exit=code, stdout="other")
        failed = model()
        failed["parse"]["exit"] = 5
        self.assertEqual(self.changes(leave(3)), {"parse exit"})
        self.assertEqual(self.changes(leave(0), failed), {"+parse exit"})
        self.assertEqual(self.changes(leave(3), failed), {"~parse exit"})
        for crash in ("timeout", -11, 0xC0000005):
            self.assertEqual(self.changes(leave(crash), failed), {"parse exit"})

    def test_item_counts(self):
        for key in ("attempted_items", "emitted_items"):
            self.assertEqual(self.changes(lambda m: m["report"]["items"].update({key: 1})), {f"fewer {key}"})
        self.assertEqual(self.changes(lambda m: m["report"].update(attempted=4)), {"fewer attempted products"})

    def test_lost_results_despite_success(self):
        self.assertEqual(self.changes(lambda m: m.pop("report")),
                         {"export succeeded without a report", "report missing"})

        def lose(m):
            del m["mesh"], m["glb"]["output"]
        self.assertEqual(self.changes(lose), {"export succeeded without a mesh", "mesh missing"})
        lost = model()
        lose(lost)
        self.assertEqual(self.changes(lambda m: None, lost), {"~still: export succeeded without a mesh"})

    def test_product_status_order(self):
        def better(m):
            m["report"]["products"].update(unsupported=0, partial=2)
        self.assertEqual(self.changes(better), {"+fewer products unsupported"})

        def worse(m):
            m["report"]["products"].update(complete=2, partial=2)
        self.assertEqual(self.changes(worse), {"more products not complete"})

    def test_item_status_order(self):
        before = model()
        before["report"]["items"].update(unsupported_items=1)

        def better(m):
            m["report"]["items"].update(unsupported_items=0, partial_items=1)
        self.assertEqual(self.changes(better, before), {"+fewer unsupported_items"})
        self.assertEqual(self.changes(lambda m: m["report"]["items"].update(partial_items=1)),
                         {"more items not complete"})

    def test_report_failure(self):
        failed = model()
        failed["report"]["failure"] = "A"
        self.assertEqual(self.changes(lambda m: m["report"].update(failure="A")), {"report failure"})
        self.assertEqual(self.changes(lambda m: m["report"].update(failure="B"), failed), {"report failure"})
        self.assertEqual(self.changes(lambda m: m["report"].update(failure=None), failed), {"+report failure"})

    def test_cause_shift_with_same_reason(self):
        for cause in ("x/b/model", "x/a/engine"):
            self.assertEqual(self.changes(lambda m: m["report"].update(details={cause: 1})),
                             {"+fewer detail x/a/model", f"more detail {cause}"})
        self.assertEqual(self.changes(lambda m: m["report"].update(details={"x/a/model": 2})),
                         {"more detail x/a/model"})

    def test_improvement_does_not_offset(self):
        def both(m):
            m["report"]["reasons"] = {"y": 1}
        self.assertEqual(self.changes(both), {"+fewer reason x", "more reason y"})

    def test_products(self):
        row = [12, 6, 1, 0, 0, 0, 0, 0, 0, 1, 1, 1]

        def kinds(ids, **edit):
            new = list(row)
            for k, v in edit.items():
                new[corpus.COLUMNS.index(k)] = v
            a = {"ids": np.array([1, 2]), "table": np.array([row, row], float)}
            b = {"ids": np.array(ids), "table": np.array([new] * len(ids), float)}
            return {c[0] for c in corpus.compare_products(a, b)}
        self.assertEqual(kinds([1, 2]), set())
        self.assertEqual(kinds([1, 3]), {"lost product", "+new product"})
        self.assertEqual(kinds([1, 2], x1=1.01), {"bounds moved (m)"})
        self.assertEqual(kinds([1, 2], area=6.1, volume=-1), {"area (m2)", "volume (m3)"})
        self.assertEqual(kinds([1, 2], crowded_edges=1), {"non-manifold edges"})
        self.assertEqual(kinds([1, 2], triangles=24), set())


class AuditFile(unittest.TestCase):
    def read(self, names, only=None, tables=True, stale=False, sha="s", repaired=False, digest=None):
        """Read an audit of these models against a manifest that pins a and b."""
        with tempfile.TemporaryDirectory() as d:
            d = Path(d)
            (d / "manifest.json").write_text(json.dumps({"models": [{"id": k, "sha256": "s"} for k in "ab"]}))
            (d / "products").mkdir()
            if tables:
                for k in names:
                    np.savez(d / "products" / f"{k}.npz", ids=[1], table=np.zeros((1, len(corpus.COLUMNS))))
            with mock.patch.object(corpus, "MANIFEST", d / "manifest.json"):
                head = {"only": only, "manifest_sha256": "old" if stale else corpus.manifest_hash()}
                if repaired:
                    head["repaired"] = True
                rows = [{**model(k), "sha256": sha} for k in names]
                if digest is not None:
                    for row in rows:
                        row["repaired_sha256"] = digest
                (d / "audit.jsonl").write_text("\n".join(map(json.dumps, [head, *rows])))
                return list(corpus.read_audit(d)[1])

    def test_complete(self):
        self.assertEqual(self.read("ab"), ["a", "b"])
        self.assertEqual(self.read("a", only="^a"), ["a"])

    def test_repaired_provenance(self):
        self.assertEqual(self.read("ab", repaired=True, digest="a" * 64), ["a", "b"])
        for flag, value in ((True, None), (True, "bad"), (False, "a" * 64)):
            with self.assertRaisesRegex(SystemExit, "repair metadata"):
                self.read("ab", repaired=flag, digest=value)

    def test_cannot_mix_modes(self):
        with mock.patch.object(corpus, "read_audit", side_effect=[({}, {}), ({"repaired": True}, {})]):
            with self.assertRaisesRegex(SystemExit, "raw audit"):
                corpus.compare(argparse.Namespace(before="old", after="new"))

    def test_refused(self):
        for message, names, options in (
                ("missing, unknown", "a", {}), ("missing, unknown", "", {}), ("missing, unknown", "abc", {}),
                ("missing, unknown", "ab", {"only": "^a"}), ("missing, unknown", "ab", {"sha": "other"}),
                ("duplicate", "aab", {}), ("another manifest", "ab", {"stale": True}),
                ("unreadable product table", "ab", {"tables": False})):
            with self.subTest(names=names, **options), self.assertRaisesRegex(SystemExit, message):
                self.read(names, **options)


class Repairs(unittest.TestCase):
    def audit(self, writes, changes=()):
        outputs = iter(writes)

        def launch(argv, cwd):
            (cwd / argv[-1]).write_bytes(next(outputs))
            return {"exit": 0}

        with tempfile.TemporaryDirectory() as d, mock.patch.object(corpus, "launch", launch), \
                mock.patch.object(repairs, "differences", return_value=changes):
            source = Path(d) / "test.ifc"
            source.write_bytes(b"source")
            entry = {"id": "sample", "sha256": corpus.sha256(source)}
            return repairs.check((["old", "new"], entry, source, d))

    def test_full_audit_exports_even_unchanged_repair(self):
        def launch(command, cwd):
            (cwd / command[-1]).write_bytes(b"same")
            return {"exit": 0}

        seen = []

        def invoke(exe, source, op, cwd):
            seen.append((op, source.name))
            (cwd / "stdout").write_bytes(b"")
            return {"exit": 0}

        with tempfile.TemporaryDirectory() as tmp, mock.patch.object(corpus, "launch", launch), \
                mock.patch.object(corpus, "invoke", invoke):
            source = Path(tmp) / "original.ifc"
            source.write_bytes(b"same")
            entry = {"id": "test", "sha256": corpus.sha256(source)}
            row = corpus.audit_model(("cli", entry, source, Path(tmp)), repaired=True)
            self.assertEqual(row["repaired_sha256"], entry["sha256"])
            self.assertEqual(seen, [("parse", "first.ifc"), ("glb", "first.ifc")])
            with mock.patch.object(corpus, "repair", return_value=({}, ["second repair changed the file"])):
                with self.assertRaisesRegex(RuntimeError, "second repair changed"):
                    corpus.audit_model(("cli", entry, source, Path(tmp)), repaired=True)

    def test_second_pass_required_for_both_builds(self):
        self.assertEqual(self.audit([b"x"] * 4)["status"], "identical")
        for index in (1, 3):
            data = [b"x"] * 4
            data[index] = b"changed"
            self.assertEqual(self.audit(data)["status"], "failed")

    def test_file_changes_need_review_and_loss_fails(self):
        data = [b"a", b"a", b"b", b"b"]
        self.assertEqual(self.audit(data)["status"], "review-required")
        row = self.audit(data, [{"kind": "lost product", "product": 4, "status": "failed"}])
        self.assertEqual(row["status"], "failed")
        self.assertIn("lost product", row["failures"])


class Check(unittest.TestCase):
    def test_parser_cross_check_requires_both_directions_and_exact_repairs(self):
        args = argparse.Namespace(before=Path("old"), after=Path("new"))
        old = dict(id="m", schema="IFC4", repaired_sha256="a", parse=dict(stdout="old"))
        new = dict(old, repaired_sha256="b", parse=dict(stdout="new"))
        self.assertFalse(corpus.cross_parse(args, old, old))
        self.assertFalse(corpus.cross_parse(args, old, dict(new, schema="IFC2X3")))
        with mock.patch.object(corpus, "load_manifest"), \
                mock.patch.object(corpus, "resolve", return_value=[({"sha256": "s"}, Path("source"))]), \
                mock.patch.object(corpus, "sha256", return_value="s"), \
                mock.patch.object(corpus, "repair") as repair, mock.patch.object(corpus, "invoke") as invoke:
            def run(first="old", second="new", digest="b", error=0):
                repair.side_effect = [({"first": {"sha256": h}}, []) for h in ("a", digest)]
                invoke.side_effect = [dict(stdout=first, exit=0), dict(stdout=second, exit=error)]
                return corpus.cross_parse(args, old, new)

            self.assertTrue(run())
            self.assertEqual([call.args[0] for call in invoke.call_args_list],
                             [args.after.resolve(), args.before.resolve()])
            self.assertFalse(run(first="different"))
            self.assertFalse(run(second="different"))
            self.assertFalse(run(error=1))
            with self.assertRaisesRegex(RuntimeError, "repair changed"):
                run(digest="unstable")


    def test_paired_paths_and_exit_status(self):
        for comparison, timing in (([1, 0], 0), ([0, 1], 0), ([0, 0], 1), ([0, 0], 0)):
            with tempfile.TemporaryDirectory() as tmp, mock.patch.object(corpus, "audit") as audit, \
                    mock.patch.object(corpus, "compare", side_effect=comparison), \
                    mock.patch.object(corpus, "timing", return_value=timing) as timed:
                args = argparse.Namespace(out=Path(tmp), before="base", after="head", jobs=1, reports=False,
                                          only="scene", corpora=None, gni=None)
                self.assertEqual(corpus.check(args), int(any(comparison) or timing))
                self.assertEqual([(c.args[0].exe, c.args[0].repaired) for c in audit.call_args_list],
                                 [("base", False), ("head", False), ("base", True), ("head", True)])
                timed.assert_called_once()


class Roots(unittest.TestCase):
    def test_only_needed_roots(self):
        with tempfile.TemporaryDirectory() as d:
            (Path(d) / "m.ifc").write_bytes(b"x")
            entry = {"id": "m", "source": "gni", "path": "m.ifc", "bytes": 1, "sha256": "s" * 64}
            args = argparse.Namespace(gni=Path(d), corpora=None)
            self.assertEqual(corpus.resolve([entry], args), [(entry, Path(d) / "m.ifc")])
            with self.assertRaisesRegex(SystemExit, "IFC_CORPORA"):
                corpus.resolve([{**entry, "source": "web-ifc"}], args)


class Guard(unittest.TestCase):
    limits = argparse.Namespace(time_each=.1, time_total=.03, cpu_total=.05, time_floor=5, memory_each=.05, memory_total=.02)

    def guard(self, before, after, mib=(100, 100), exits=(0, 0), ops=corpus.OPS, again=None, again_exits=(0, 0)):
        def side(ms, size, code):
            return {"exit": code, "ms": ms, "cpu_ms": ms, "peak_rss": [size << 20] * 3, "peak_commit": [size << 20] * 3}
        rows = [{"id": "m", "op": op, "before": side(before, mib[0], exits[0]),
                 "after": side(after, mib[1], exits[1])} for op in ops]
        flags = []
        with contextlib.redirect_stdout(io.StringIO()):
            code = corpus.guard(rows, flags, self.limits,
                                lambda r: {**r, "before": {**r["before"], "exit": again_exits[0]},
                                           "after": {**r["after"], "ms": again or after, "exit": again_exits[1]}})
        self.assertEqual(code, bool(flags))
        return flags

    def test_ok(self):
        self.assertEqual(self.guard([100, 101, 102], [101, 100, 103]), [])

    def test_slower_despite_old_outlier(self):
        self.assertTrue(any(f.startswith("m parse ms") for f in self.guard([100, 101, 300], [150, 151, 152])))

    def test_slower_needs_confirmation(self):
        self.assertEqual(self.guard([100] * 3, [150] * 3, again=[100]), [])
        flags = self.guard([100] * 3, [150] * 3, again=[140])
        self.assertIn("m parse ms: 100.0 -> 140.0 ms (+40.0%)", flags)
        self.assertIn("parse ms: total +40.0%", flags)

    def test_repeat_that_fails_is_not_a_speedup(self):
        for exits in ((0, 139), (0, "timeout"), (5, 0), (5, 5)):
            flags = self.guard([100] * 3, [150] * 3, again=[2], again_exits=exits)
            self.assertIn(f"m parse: exit {exits[0]} -> {exits[1]} when repeated", flags)

    def test_zero_before(self):
        self.assertIn("m parse ms: 0.0 -> 10.0 ms (from zero)", self.guard([0] * 3, [10] * 3))
        self.assertIn("parse cpu_ms: total from zero", self.guard([0] * 3, [2000] * 3))
        self.assertEqual(self.guard([0] * 3, [0] * 3), [])

    def test_untimed_pair_still_checks_results(self):
        def invoke(exe, source, op, cwd):
            calls.append(exe)
            return {"exit": 139 if calls == ["b"] else 0, "stdout": "", "ms": len(calls), "cpu_ms": 1,
                    "peak_rss": 1, "peak_commit": 1}
        calls, flags = [], []
        with mock.patch.object(corpus, "invoke", invoke):
            row = corpus.measure(["a", "b"], {"id": "m"}, None, "parse", 2, None, flags)
        self.assertEqual(flags, ["m parse: after output varies between runs"])
        self.assertEqual(len(row["after"]["ms"]), 2)

    def test_small_uniform_slowdown(self):
        self.assertIn("parse ms: total +6.0%", self.guard([100] * 3, [106] * 3))

    def test_cpu_total(self):
        self.assertIn("parse cpu_ms: total +8.0%", self.guard([2000] * 3, [2160] * 3))

    def test_memory(self):
        self.assertTrue(any("m glb peak_rss" in f for f in self.guard([100] * 3, [100] * 3, mib=(100, 120))))

    def test_nothing_succeeded(self):
        self.assertEqual(len(self.guard([1] * 3, [1] * 3, exits=(5, 5))), 2)
        self.assertEqual(len(self.guard([1] * 3, [1] * 3, ops=("parse",))), 1)
        self.assertTrue(any("exit 0 -> 5" in f for f in self.guard([1] * 3, [1] * 3, exits=(0, 5))))

    def test_rejects_zero_repeats(self):
        for option in ("--repeat", "--sample"):
            p = subprocess.run([sys.executable, corpus.__file__, "time", "a", "b", option, "0"], capture_output=True)
            self.assertEqual(p.returncode, 2)


class Manifest(unittest.TestCase):
    def test_pinned(self):
        models = corpus.load_manifest()
        self.assertEqual(len({m["id"] for m in models}), len(models))
        self.assertEqual(len({m["sha256"] for m in models}), len(models))
        self.assertGreaterEqual(sum(m["kind"] == "project" for m in models), 100)


if __name__ == "__main__":
    unittest.main()
