#!/bin/sh
# ./run.sh python|csharp|typescript|zig    builds that binding, then runs the four steps
set -eu

cd "$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
REPO_ROOT=$(CDPATH= cd -- ../.. && pwd)

case "${1:-python}" in
python)
    (cd "$REPO_ROOT" && zig build python -Doptimize=fast)
    export PYTHONPATH="$REPO_ROOT/packages/python/src"
    for step in 1-build 2-read 3-change 4-draw; do uv run --with numpy python "$step.py"; done ;;
csharp)
    RID=$(dotnet --info | sed -n 's/^ *RID: *//p')
    (cd "$REPO_ROOT" && uv run python scripts/build-dotnet-package --native-only --rid "$RID")
    for step in 1-build 2-read 3-change 4-draw; do dotnet run "$step.cs"; done ;;
typescript)
    (cd "$REPO_ROOT/packages/wasm" && bun install && bun run build)
    bun install
    for step in 1-build 2-read 3-change 4-draw; do node "$step.ts"; done ;;
zig)
    (cd "$REPO_ROOT" && zig build native -Doptimize=fast)
    for step in 1-build 2-read 3-change 4-draw; do zig build "$step"; done ;;
*) echo "usage: $0 python|csharp|typescript|zig" >&2; exit 2 ;;
esac
