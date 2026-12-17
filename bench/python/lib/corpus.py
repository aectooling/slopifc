"""Deterministic recursive IFC corpus discovery."""
from __future__ import annotations

from pathlib import Path


def discover_ifc_files(corpus_root: Path, *, limit: int | None = None) -> list[Path]:
    """Find ``*.ifc`` files under ``corpus_root``.

    Discovery is recursive and case-insensitive. Symlinks are not followed.
    Results are sorted by corpus-relative POSIX path; ``limit`` applies only
    after that sort.
    """
    root = corpus_root.resolve()
    if not root.is_dir():
        raise FileNotFoundError(f"corpus not found: {root}")

    files: list[Path] = []
    for path in root.rglob("*"):
        if path.is_symlink():
            continue
        if not path.is_file():
            continue
        if path.suffix.lower() != ".ifc":
            continue
        files.append(path)

    files.sort(key=lambda p: p.relative_to(root).as_posix())
    if limit is not None:
        if limit < 0:
            raise ValueError("--limit must be >= 0")
        files = files[:limit]
    return files


def relative_posix(path: Path, corpus_root: Path) -> str:
    return path.resolve().relative_to(corpus_root.resolve()).as_posix()


def load_manifest(manifest_path: Path, repo_root: Path) -> list[Path]:
    """Load a newline-delimited list of repo-relative IFC paths."""
    lines = manifest_path.read_text(encoding="utf-8").splitlines()
    files: list[Path] = []
    for raw in lines:
        line = raw.strip()
        if not line or line.startswith("#"):
            continue
        path = (repo_root / line).resolve()
        if not path.is_file():
            raise FileNotFoundError(f"manifest entry missing: {line}")
        files.append(path)
    return files
