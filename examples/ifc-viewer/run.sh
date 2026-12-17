#!/bin/sh
set -eu

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
REPO_ROOT=$(CDPATH= cd -- "$SCRIPT_DIR/../.." && pwd)

cd "$REPO_ROOT"
zig build wasm

cd "$SCRIPT_DIR"
bun install --frozen-lockfile
bun run dev --host "${HOST:-127.0.0.1}" --port "${PORT:-5173}"
