"""Compare a fresh Node process and the native CLI with best-effort geometry."""
from argparse import ArgumentParser
import json
import os
from pathlib import Path
import shutil
import subprocess
from tempfile import TemporaryDirectory

from audit import corpus


def compare(exe, path, root, fmt):
    name = "export." + fmt
    command = [exe, "convert", "model.ifc", "-o", name]
    if fmt not in ("ifc", "json"):
        command.extend(["--geometry-report", "report.json"])
    subprocess.run(command, cwd=root, check=True, stdout=subprocess.DEVNULL)
    files = [name, "export.mtl"] if fmt == "obj" else [name]
    expected = [corpus.sha256(root / file) for file in files]
    result = json.loads(subprocess.check_output(["node", Path(__file__).with_name("node_export.mjs"), path, fmt]))
    if result["hashes"] != expected:
        raise ValueError((path.name, fmt, "Node and native outputs differ"))
    return result


if __name__ == "__main__":
    parser = ArgumentParser(description=__doc__)
    parser.add_argument("exe", type=Path)
    parser.add_argument("--corpora", type=Path, default=os.environ.get("IFC_CORPORA"))
    args = parser.parse_args()
    for model, path in corpus.resolve(corpus.load_manifest("^web-(schependomlaan|office-a-20110811)$"), args):
        assert corpus.sha256(path) == model["sha256"]
        with TemporaryDirectory() as tmp:
            root = Path(tmp)
            shutil.copyfile(path, root / "model.ifc")
            for fmt in ("ifc", "json", "glb", "obj", "step", "dxf"):
                result = compare(args.exe.resolve(), path.resolve(), root, fmt)
                print(json.dumps(dict(id=model["id"], **result), separators=(",", ":")))
