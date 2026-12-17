"""Locate the repository sample and materialize only the selected LFS file."""
from pathlib import Path
import subprocess

ROOT = Path(__file__).resolve().parents[2]
DEFAULT_MODEL = ROOT / "examples/ifc-viewer/public/sample.ifc"


def materialize_model(path: Path) -> Path:
    path = path.resolve()
    with path.open("rb") as stream:
        is_pointer = stream.read(80).startswith(b"version https://git-lfs.github.com/spec/v1")
    if is_pointer:
        try:
            relative = path.relative_to(ROOT)
        except ValueError as exc:
            raise ValueError("the input is a Git LFS pointer; fetch it in its owning repository first") from exc
        print(f"Fetching Git LFS sample: {relative}", flush=True)
        subprocess.run(["git", "-C", str(ROOT), "lfs", "pull",
                        f"--include={relative.as_posix()}", "--exclude="], check=True)
    return path
