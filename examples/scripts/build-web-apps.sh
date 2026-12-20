#!/bin/sh
# Assemble the hosted demo site into examples/.site/ for one Cloudflare Worker.
#
# Cloudflare cannot compile slopifc.wasm, so this script (CI and local deploy)
# builds WASM first, then each Vite app with an absolute base path, then copies
# the hub + dist trees into one directory:
#
#   examples/.site/
#     index.html 404.html _headers _redirects   ← hub (examples/pages/)
#     version.json                              ← {"commit": "<built commit>"}
#     viewer/                                   ← examples/ifc-viewer/dist
#     converter/                                ← examples/ifc-converter/dist
#     bench/                                    ← examples/ifc-bench/dist
#
# Wrangler uploads that directory as static assets. There is still one Worker
# (slopifcdemo); the three apps are just folders on it.
set -eu

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
REPO_ROOT=$(CDPATH= cd -- "$SCRIPT_DIR/../.." && pwd)
SITE="$REPO_ROOT/examples/.site"
WASM_PKG="$REPO_ROOT/packages/wasm"
WASM_OUT="$REPO_ROOT/zig-out/wasm/slopifc.wasm"

build_app() {
  app=$1
  base=$2
  printf 'Building examples/%s (base %s)\n' "$app" "$base"
  cd "$REPO_ROOT/examples/$app"
  bun install --frozen-lockfile
  # Absolute Vite base so JS/CSS/WASM URLs are /viewer/assets/… on the Worker,
  # not relative ./assets/… (local `vite preview` still uses './' when unset).
  # Git Bash otherwise rewrites /viewer/ to a local Windows installation path.
  MSYS2_ENV_CONV_EXCL=SLOPIFC_SITE_BASE SLOPIFC_SITE_BASE=$base bun run build
  if ! grep -Fq "src=\"${base}assets/" dist/index.html; then
    echo "Expected the built script URL to start with ${base}assets/" >&2
    exit 1
  fi
}

cd "$REPO_ROOT"
zig build wasm
if [ ! -s "$WASM_OUT" ]; then
  echo "zig build wasm did not write $WASM_OUT" >&2
  exit 1
fi

# Example `tsc -b` resolves @aectooling/slopifc-wasm through package.json `types`/`exports`
# (packages/wasm/dist), not the Vite source aliases. Build that package once.
cd "$WASM_PKG"
bun install --frozen-lockfile
SLOPIFC_SKIP_ZIG_BUILD=1 bun run build

build_app ifc-viewer /viewer/
# Vite only emits this chunk when prepareSnapshot constructs the worker as
# `new Worker(new URL('../parser.worker.js', import.meta.url), ...)`.
set -- "$REPO_ROOT/examples/ifc-viewer/dist/assets/"*parser.worker*.js
if [ ! -f "$1" ]; then
  echo "Vite did not emit a bundled parser.worker chunk under examples/ifc-viewer/dist/assets" >&2
  exit 1
fi

build_app ifc-converter /converter/
build_app ifc-bench /bench/

rm -rf "$SITE"
mkdir -p "$SITE/viewer" "$SITE/converter" "$SITE/bench"

cp "$REPO_ROOT/examples/pages/index.html" "$SITE/index.html"
cp "$REPO_ROOT/examples/pages/404.html" "$SITE/404.html"
cp "$REPO_ROOT/examples/pages/_headers" "$SITE/_headers"
cp "$REPO_ROOT/examples/pages/_redirects" "$SITE/_redirects"

cp -R "$REPO_ROOT/examples/ifc-viewer/dist/." "$SITE/viewer/"
cp -R "$REPO_ROOT/examples/ifc-converter/dist/." "$SITE/converter/"
cp -R "$REPO_ROOT/examples/ifc-bench/dist/." "$SITE/bench/"

# Record the source checkout and distinguish local builds from clean commits.
commit=$(git -C "$REPO_ROOT" rev-parse HEAD)
dirty=false
if [ -n "$(git -C "$REPO_ROOT" status --porcelain)" ]; then dirty=true; fi
version=$(cd "$WASM_PKG" && node -p "require('./package.json').version")
printf '{"commit":"%s","dirty":%s,"version":"%s"}\n' "$commit" "$dirty" "$version" > "$SITE/version.json"

printf 'Assembled Cloudflare Worker assets at %s\n' "$SITE"
