"""Compare each buildingSMART test-case pair with IfcTester or its published verdict.

uv run --with ifcopenshell --with ifctester python verify_ids_oracle.py PATH/TO/TestCases
python verify_ids_oracle.py PATH/TO/TestCases --official
"""

import argparse
import os
from collections import Counter
from pathlib import Path

import slopifc
from slopifc.ids import compile_ids


def official(xml, path):
    # TestCases/scripts.md accepts either rejection or failed requirements
    # for an invalid IDS. A skipped or indeterminate check never suffices.
    expected = xml.name.split("-", 1)[0]
    if expected not in ("pass", "fail", "invalid"):
        raise ValueError("missing buildingSMART verdict in filename")
    try:
        program = compile_ids(xml.read_text(encoding="utf-8-sig"))
    except (ValueError, SyntaxError):
        return expected, "rejected", expected == "invalid"
    with slopifc.open_for_edit_bytes(path.read_bytes()) as model:
        report = model.run_ids(program)
    statuses = [s["status"] for s in report["specifications"]]
    if expected == "pass":
        return expected, statuses, bool(statuses) and all(s == "pass" for s in statuses)
    return expected, statuses, "fail" in statuses


def ifctester(xml, path):
    import ifcopenshell
    from ifctester import ids

    oracle = ids.open(str(xml))
    reference = ifcopenshell.open(str(path))
    oracle.validate(reference, should_filter_version=False)
    expected = ["pass" if s.status else "fail" for s in oracle.specifications]
    with slopifc.open_for_edit_bytes(path.read_bytes()) as model:
        report = model.run_ids(xml.read_text(encoding="utf-8-sig"))
    observed = [s["status"] for s in report["specifications"]]
    return expected, observed, observed == expected


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("cases", type=Path)
    parser.add_argument(
        "--official", action="store_true", help="use buildingSMART filename verdicts"
    )
    args = parser.parse_args()
    compare = official if args.official else ifctester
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
            expected, observed, correct = compare(xml, path)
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
