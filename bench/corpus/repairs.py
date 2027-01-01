"""Run repair-geometry twice with two slopifc CLIs on the pinned corpus.

See README.md. Prints one JSON line per model, then a summary line.
"""
import argparse
from collections import Counter
from concurrent.futures import ProcessPoolExecutor
import json
import os
from pathlib import Path
import re
import sys
import tempfile

import corpus

# Lost output. Every other difference between repaired models needs a person to review it.
LOST = {"lost product", "fewer attempted products", "fewer exported products", "parse exit", "glb exit",
        "mesh missing", "report missing", "report failure", "report truncated", "invalid mesh",
        "export succeeded without a report", "export succeeded without a mesh"}


def public(text, *paths):
    """The first line of an error, without local paths."""
    for path in paths:
        text = text.replace(str(path), "<path>")
    text = re.sub(r"""(?:\b[A-Za-z]:[\\/]|(?<![\w<.])/)[^"'\n]*""", "<path>", text.strip())
    return text.partition("\n")[0][:300]


def repair(exe, source, cwd):
    """Repair the source, then its output. Returns the record and any failures."""
    row, failures, given = {}, [], source
    for name in ("first", "second"):
        output = cwd / f"{name}.ifc"
        code = corpus.launch([exe, "repair-geometry", given, "-o", output.name], cwd)["exit"]
        row[name] = {"exit": code}
        if code != 0:
            row[name]["error"] = public((cwd / "stderr").read_text("utf-8", "replace"), source, cwd)
            return row, [f"{name} repair failed"]
        if not output.is_file():
            return row, [f"{name} repair wrote no output"]
        row[name]["sha256"] = corpus.sha256(output)
        given = output
    if row["first"]["sha256"] != row["second"]["sha256"]:
        failures.append("second repair changed the file")
    (cwd / "second.ifc").unlink()
    return row, failures


def differences(model, exes, folders):
    """Audit both repaired files and describe every change between them."""
    audits = []
    for exe, folder in zip(exes, folders):
        (folder / "products").mkdir()
        source = folder / "first.ifc"
        pinned = {"id": model["id"], "sha256": corpus.sha256(source)}
        # compare_model refuses different inputs, but here they are what is being compared.
        audits.append({**corpus.audit_model((exe, pinned, source, folder)), "sha256": model["sha256"]})
    for kind, product, x, y in corpus.compare_model(*audits, *folders):
        yield {"kind": kind, "product": None if product is None else int(product), "before": x, "after": y,
               "status": "failed" if kind in LOST else "review-required"}
    if not any("mesh" in a for a in audits):
        yield {"kind": "no mesh to compare", "status": "review-required"}


def check(job):
    exes, model, source, temp = job
    row, failures = {"id": model["id"]}, []
    try:
        with tempfile.TemporaryDirectory(dir=temp) as directory:
            if corpus.sha256(source) != model["sha256"]:
                raise RuntimeError("source does not match the manifest")
            folders = [Path(directory) / name for name in ("before", "after")]
            for exe, folder in zip(exes, folders):
                folder.mkdir()
                row[folder.name], found = repair(exe, source, folder)
                failures += [f"{folder.name}: {f}" for f in found]
            hashes = [row[f.name]["first"].get("sha256") for f in folders]
            row["same"] = None not in hashes and hashes[0] == hashes[1]
            if None not in hashes and not row["same"]:
                row["changes"] = list(differences(model, exes, folders))
                row["counts"] = Counter(c["kind"] for c in row["changes"])
                failures += sorted({c["kind"] for c in row["changes"] if c["status"] == "failed"})
            if corpus.sha256(source) != model["sha256"]:
                failures.append("source changed during the run")
    except Exception as error:  # one bad model must be reported, not hide the others
        failures.append(public(f"{type(error).__name__}: {error}", source, temp, *exes))
    row["failures"] = failures
    row["status"] = "failed" if failures else "identical" if row["same"] else "review-required"
    return row


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("before", type=Path)
    parser.add_argument("after", type=Path)
    parser.add_argument("--corpora", type=Path, default=os.environ.get("IFC_CORPORA") or None)
    parser.add_argument("--gni", type=Path, default=os.environ.get("IFC_GNI") or None)
    parser.add_argument("--only", help="regular expression on model ids")
    parser.add_argument("--jobs", type=int, default=5)
    args = parser.parse_args()
    if args.jobs < 1:
        parser.error("--jobs must be at least 1")
    exes = [args.before.resolve(), args.after.resolve()]
    hashes = [corpus.sha256(exe) for exe in exes]
    models = sorted(corpus.resolve(corpus.load_manifest(args.only), args), key=lambda m: -m[0]["bytes"])
    total = Counter()
    with tempfile.TemporaryDirectory() as temp, ProcessPoolExecutor(args.jobs) as pool:
        for row in pool.map(check, [(exes, m, path.resolve(), temp) for m, path in models]):
            total[row["status"]] += 1
            print(json.dumps(row, default=float), flush=True)
    print(json.dumps({"summary": total, "models": len(models), "corpus": len(corpus.load_manifest()),
                      "only": args.only, "before_sha256": hashes[0], "after_sha256": hashes[1],
                      "manifest_sha256": corpus.manifest_hash()}))
    return 1 if total["failed"] else 3 if total["review-required"] else 0


if __name__ == "__main__":
    sys.exit(main())
