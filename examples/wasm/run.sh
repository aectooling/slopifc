#!/bin/sh
set -eu

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
REPO_ROOT=$(CDPATH= cd -- "$SCRIPT_DIR/../.." && pwd)
PORT=${PORT:-8080}

cd "$REPO_ROOT"
(cd packages/wasm && bun run build)

printf 'Serving the WASM example at http://localhost:%s/examples/wasm/\n' "$PORT"
printf 'Press Ctrl+C to stop.\n'
cd "$REPO_ROOT"
python3 -m http.server "$PORT"
