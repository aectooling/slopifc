"""Check winding after binary32 placement, using the pinned inputs from both audits."""
import argparse
from collections import Counter
import json
from pathlib import Path
import sys
import tempfile

HERE = Path(__file__).resolve().parent
sys.path[:0] = [str(HERE.parents[1] / "corpus"), str(HERE.parent / "2027-01-01")]
import corpus
import numpy as np
from slivers import inspect_glb, read_glb, replay as place


def local_losses(path, total):
    # The historic replay excludes triangles without a reference normal from
    # placement losses. Account for them per product as a disjoint category.
    losses = Counter()
    if total:
        doc, array = read_glb(path)
        for node in doc["nodes"]:
            if "mesh" not in node:
                continue
            m = np.asarray(node["matrix"], dtype=np.float32).reshape(4, 4)[:, :3]
            for primitive in doc["meshes"][node["mesh"]]["primitives"]:
                v = array(primitive["attributes"]["POSITION"])
                t = array(primitive["indices"]).reshape(-1, 3)
                expected, _ = place(v, t, m)
                losses[node["extras"]["ifcExpressId"]] += int((expected == 0).all(axis=1).sum())
        if sum(losses.values()) != total:
            raise ValueError("inconsistent reference normal count")
    return +losses


def replay(exe, path, entry, cwd):
    cwd.mkdir()
    repair, failures = corpus.repair(exe, path, cwd)
    if failures or repair["first"]["sha256"] != entry["repaired_sha256"]:
        raise ValueError(f"{entry['id']}: repair does not match audit")
    export = corpus.invoke(exe, cwd / "first.ifc", "glb", cwd)
    if not corpus.same_glb(export, entry["glb"]):
        raise ValueError(f"{entry['id']}: GLB does not match audit")
    stats, losses, _ = inspect_glb(cwd / "m.glb")
    return stats, losses, local_losses(cwd / "m.glb", stats["local_flat"])


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("before", type=Path)
    parser.add_argument("after", type=Path)
    parser.add_argument("old_audit", type=Path)
    parser.add_argument("new_audit", type=Path)
    parser.add_argument("--corpora", type=Path, required=True)
    parser.add_argument("--gni", type=Path, required=True)
    args = parser.parse_args()
    exes = (args.before.resolve(), args.after.resolve())
    audits = []
    for exe, directory in zip(exes, (args.old_audit, args.new_audit)):
        head, entries = corpus.read_audit(directory)
        if head["exe_sha256"] != corpus.sha256(exe) or head.get("only") or not head.get("repaired"):
            parser.error("need both full repaired audits and their matching executables")
        audits.append(entries)
    pins = {json.loads(line)["sha256"] for line in
            (HERE.parent / "2027-01-01" / "slivers.jsonl").read_text("utf-8").splitlines()}
    if len(pins) != 23:
        parser.error("expected 23 distinct inputs")
    missing = pins.copy()
    failures = 0
    for model, path in corpus.resolve(corpus.load_manifest(), args):
        key = model["id"]
        old, new = (rows[key] for rows in audits)
        in_sample = model["sha256"] in pins
        if not in_sample and not any("dropped_topology/render_sliver/tolerance" in
                                     r.get("report", {}).get("details", {}) for r in (old, new)):
            continue
        if corpus.sha256(path) != model["sha256"]:
            raise ValueError(f"{key}: source changed")
        missing.discard(model["sha256"])
        same = corpus.same_glb(old["glb"], new["glb"])
        with tempfile.TemporaryDirectory() as tmp:
            a, first, old_flat = replay(exes[0], path, old, Path(tmp) / "old")
            b, last, new_flat = (a, first, old_flat) if same else replay(exes[1], path, new, Path(tmp) / "new")
        worse = Counter(last) - Counter(first)
        local_worse = new_flat - old_flat
        combined_worse = (new_flat + last) - (old_flat + first)
        failures += bool(worse or local_worse or any(b[k] > a[k] for k in ("local_flat", "flat", "reversed")))
        print(json.dumps(dict(id=key, sample=in_sample, same=same, before=a, after=b,
                              worse=worse, local_worse=local_worse, combined_worse=combined_worse,
                              sha256=model["sha256"])), flush=True)
    if missing or failures:
        sys.exit(f"{len(missing)} sample files missing and {failures} files with more winding losses")


if __name__ == "__main__":
    main()
