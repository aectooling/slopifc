#!/usr/bin/env python3
"""Python binding benchmark orchestrator."""
from __future__ import annotations

import argparse
import os
import subprocess
import sys
from pathlib import Path

_PYTHON_ROOT = Path(__file__).resolve().parent
_REPO_ROOT = _PYTHON_ROOT.parents[1]
if str(_PYTHON_ROOT) not in sys.path:
    sys.path.insert(0, str(_PYTHON_ROOT))

from lib import common, corpus


def _forward(args: argparse.Namespace, *names: str) -> list[str]:
    out: list[str] = []
    for name in names:
        value = getattr(args, name.replace("-", "_"), None)
        flag = f"--{name}"
        if name == "warmup":
            if value:
                out.append(flag)
            continue
        if value is None:
            continue
        out.extend([flag, str(value)])
    return out


def _python_env() -> dict[str, str]:
    env = os.environ.copy()
    parts = [str(_PYTHON_ROOT), str(common.PYTHON_SRC)]
    existing = env.get("PYTHONPATH", "")
    if existing:
        parts.append(existing)
    env["PYTHONPATH"] = os.pathsep.join(parts)
    return env


def cmd_parse(args: argparse.Namespace) -> int:
    cmd = [
        sys.executable,
        str(_PYTHON_ROOT / "parse.py"),
        *_forward(args, "corpus", "limit", "repeat", "warmup", "results-dir"),
    ]
    print(f"$ {' '.join(cmd)}", flush=True)
    return int(subprocess.run(cmd, cwd=_REPO_ROOT, env=_python_env()).returncode)


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(
        description="slopifc Python binding benchmark orchestrator",
        formatter_class=argparse.RawDescriptionHelpFormatter,
        epilog="""examples:
  uv run --project bench/python python bench/python/run.py parse --warmup --repeat 3
""",
    )
    sub = ap.add_subparsers(dest="command", required=True)
    p_parse = sub.add_parser("parse", help="slopifc.open_bytes")
    p_parse.add_argument("--corpus", default=None)
    p_parse.add_argument("--limit", type=int, default=None)
    p_parse.add_argument("--repeat", type=int, default=1)
    p_parse.add_argument("--warmup", action="store_true")
    p_parse.add_argument("--results-dir", default=None)
    p_parse.set_defaults(func=cmd_parse)

    args = ap.parse_args(argv)
    try:
        root = common.resolve_corpus(args.corpus)
        files = corpus.discover_ifc_files(root, limit=args.limit)
        if not files:
            print(f"error: no .ifc files under {root}", file=sys.stderr)
            return 2
    except FileNotFoundError as e:
        print(f"error: {e}", file=sys.stderr)
        return 2
    except ValueError as e:
        print(f"error: {e}", file=sys.stderr)
        return 2
    return int(args.func(args))


if __name__ == "__main__":
    raise SystemExit(main())
