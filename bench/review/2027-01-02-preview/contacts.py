"""Check recovered indexed faces in isolation. Requires NumPy and Shapely 2."""
import argparse
import json
import os
from pathlib import Path
import re
import sys
import tempfile

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "2027-01-02"))
import faces
import corpus


CASES = {
    "gni-2025-132": [14605],
    "gni-2025-204": [68879],
    "gni-2025-55": [115154, 134349],
    "gni-2025-6": [615720],
}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("exe", type=Path)
    parser.add_argument("--gni", type=Path, default=os.environ.get("IFC_GNI"))
    args = parser.parse_args()
    args.corpora = None
    models = corpus.load_manifest("^(" + "|".join(CASES) + ")$")
    for model, path in corpus.resolve(models, args):
        if corpus.sha256(path) != model["sha256"]:
            sys.exit(f"source changed for {model['id']}")
        data = path.read_text("latin1")
        records = {int(m[1]): m for m in re.finditer(
            r"^#(\d+)\s*=\s*(IFC\w+)\s*\((.*?)\)\s*;", data, re.M | re.S)}
        unit = re.search(r"IFCSIUNIT\(\*,\.LENGTHUNIT\.,([^,]+),\.METRE\.\)", data)[1]
        for key in CASES[model["id"]]:
            with tempfile.TemporaryDirectory() as temp:
                # Include every face in the independent net vector area.
                # A point contact must not exclude an entire ring.
                row = faces.measure(args.exe.resolve(), records, key, unit, Path(temp), False)
                print(json.dumps({"id": model["id"], **row}, allow_nan=False))
                if row["relative_error"] > 1e-5:
                    sys.exit(f"area mismatch for {model['id']} #{key}")


if __name__ == "__main__":
    main()
