#!/bin/sh
set -eu
SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
REPO_ROOT=$(CDPATH= cd -- "$SCRIPT_DIR/../.." && pwd)
cd "$REPO_ROOT"
zig build python -Doptimize=fast
PYTHONPATH="$REPO_ROOT/packages/python/src${PYTHONPATH:+:$PYTHONPATH}" \
    uv run --project "$SCRIPT_DIR" --locked python "$SCRIPT_DIR/geometry.py" "$@"
