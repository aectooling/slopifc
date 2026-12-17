"""Compare each buildingSMART test-case pair with IfcTester.

uv run --with ifcopenshell --with ifctester python verify_ids_oracle.py PATH/TO/TestCases
"""

import argparse
import os
from collections import Counter
from pathlib import Path

import ifcopenshell
from ifctester import ids
import slopifc


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("cases", type=Path)
    args = parser.parse_args()
    cases = args.cases.resolve()
    # With a long worktree path, Windows may otherwise report an existing
    # IFC pair as missing. Preserve UNC paths as well as ordinary drive paths.
    if os.name == "nt" and not str(cases).startswith("\\\\?\\"):
        path = str(cases)
        cases = Path(
            "\\\\?\\UNC\\" + path[2:] if path.startswith("\\\\") else "\\\\?\\" + path
        )
    counts = Counter()
    files = sorted(cases.rglob("*.ids"))
    if not files:
        parser.error("no IDS specifications found")
    for xml in files:
        path = xml.with_suffix(".ifc")
        if not path.is_file():
            counts["without_ifc"] += 1
            continue
        try:
            oracle = ids.open(str(xml))
            reference = ifcopenshell.open(str(path))
            oracle.validate(reference, should_filter_version=True)
            expected = [s.status for s in oracle.specifications if s.is_ifc_version]
            with slopifc.open_for_edit_bytes(path.read_bytes()) as model:
                report = model.run_ids(xml.read_text(encoding="utf-8-sig"))
            observed = [
                s["status"]
                for s in report["specifications"]
                if s["status"] != "skipped"
            ]
            correct = observed == ["pass" if ok else "fail" for ok in expected]
            counts["matched" if correct else "mismatch"] += 1
            if not correct:
                print(xml.relative_to(cases), expected, observed)
        except Exception as exc:
            counts["errors"] += 1
            print(xml.relative_to(cases), type(exc).__name__, exc)
    print(dict(counts))
    if not counts["matched"] or counts["mismatch"] or counts["errors"]:
        raise SystemExit(1)


if __name__ == "__main__":
    main()
