# CLI benchmarks

Bun/TypeScript harnesses for the `zigcconvert` binary.

| Command | Measured surface | Default selection | Output |
|---|---|---|---|
| `parse` | subprocess wall time of `zigcconvert parse FILE` | full `samples/` | `bench/results/parse/cli.json` |
| `export` | subprocess wall time of `zigcconvert parse` + `convert` | full `samples/` | `bench/results/export/` |

## Setup

```bash
(cd bench/cli && bun install)
zig build -Doptimize=fast
```

## Recipes

```bash
(cd bench/cli && bun run parse -- --limit 3 --repeat 2 --warmup)
(cd bench/cli && bun run export -- --limit 3 --formats obj,dxf --warmup)
(cd bench/cli && bun run all -- --limit 1 --warmup)
```

Common flags: `--corpus`, `--limit`, `--repeat`, `--warmup`, `--results-dir`, `--binary`.
Export also accepts `--formats obj,dxf`.

Both harnesses accept `--build-mode debug|safe|fast|small` and the legacy
`Debug|ReleaseSafe|ReleaseFast|ReleaseSmall` spellings. Results normalize to legacy
labels for compatibility. The default remains `unknown`; this is caller-supplied provenance, not a mode inferred
from the binary. JSON records the executable and fixture SHA-256 hashes, CPU/OS,
tool versions and harness checkout revision. When `--binary` points outside that
checkout, the recorded revision does not establish the binary's source revision;
use the reference probe's `--repo` for revision comparisons. Hashing is outside
timers, after measured runs.

**Warning:** a full export corpus run can take hours and write a large amount of
disk under `bench/results/export/`. Prefer `--limit` first.

## Timing

- Input discovery, reporting, and artifact inspection stay **outside** timers.
- Timers wrap whole `zigcconvert` subprocess wall time (stdout/stderr captured).
- `--repeat N` means N measured runs; rows store `samples_ms` and `median_ms`.
- `--warmup` means one unmeasured run on the first selected file.

Export also records per-format convert times and
`convert_minus_parse_ms` (estimate from separate processes; may be negative).
Outputs mirror corpus-relative paths, e.g.
`samples/a/model.ifc` → `bench/results/export/obj/a/model.obj`.

## Layout

```text
bench/cli/
├── README.md
├── package.json
├── run.ts                 # orchestrator
├── parse.ts / export.ts   # harnesses
└── lib/{common,corpus}.ts
```

See [`../README.md`](../README.md) for shared result schema and other bindings.

## Reproducible audit reference

The stdlib-only `reference.py` probe records parse and OBJ export wall times,
time to the first observed nonempty OBJ file, and maximum resident memory from
a separate `/usr/bin/time` run. It supports macOS and Linux. Default fixtures
cover three parse sizes and three geometry/export sizes; it reads only those
files and rejects LFS pointers. Use `--fixture-root` to read already materialized
fixtures from another checkout, without copying the dataset.

```sh
zig build -Doptimize=fast -j2
python3 bench/cli/reference.py \
  --build-command 'zig build -Doptimize=fast -j2' \
  --fixture-root /path/to/materialized/checkout \
  --repeat 3 --warmup 1 --threads 4 \
  --out bench/results/audit-cli.json
```

Use repeated `--case parse:PATH` / `--case obj:PATH` options to override the
default cases. Paths are relative to `--fixture-root`. `--repo` selects the
checkout containing `zig-out/bin/zigcconvert`; build that checkout explicitly
before measuring. The build command is caller-supplied provenance, not inferred
from the executable. Results include its hash, source revision/dirty state,
fixture hashes/sizes, harness hash, host/tool versions, exact child commands,
stdout/stderr, every warmup and measured run, and raw RSS output with byte units.

Wall timers include startup, input reads, parsing, conversion, output writes,
and child cleanup. Output inspection and deletion are outside timers. First
output is a filesystem observation with a default 1 ms polling interval: its
timestamp is an upper bound affected by OS scheduling and the CLI's 512 KiB
output buffer. Small exports may only be observed at process exit, marked
`at_exit`. It does not measure the first internally prepared mesh or viewer
first paint. RSS is measured separately to avoid including the time wrapper
in ordinary wall samples; its wall time is not part of the reported median.

Every case gets its own warmups. Hashing fixtures also warms file contents;
these are warm-cache probes. Export runs must succeed and contain vertices and
faces; object/vertex/face counts must agree across runs. This detects empty or
inconsistent results, but does not certify geometric correctness. No timing
threshold is enforced. Run on an idle host, write raw JSON under ignored `bench/results/`,
commit a summary and limitations with a CI-artifact or historical-commit reference,
and compare only matching fixtures and options.
The [September audit baseline](../review/2026-09-26/README.md) uses this probe.
