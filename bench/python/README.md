# Python benchmarks

uv-managed harnesses for the `slopifc` Python binding.

| Command | Measured surface | Default selection | Output |
|---|---|---|---|
| `parse` | in-process `slopifc.open_bytes(data)` only | full `samples/` | `bench/results/parse/python.json` |

File reads, `model.close()`, and reporting stay outside the timer.

## Setup

```bash
uv sync --project bench/python --locked
zig build python -Doptimize=fast
```

The harness puts `packages/python/src` on `PYTHONPATH` so it prefers the
repository package over any unrelated installed `slopifc`.

## Recipes

```bash
uv run --project bench/python python bench/python/run.py parse --limit 3 --repeat 2 --warmup
```

Or call the harness directly:

```bash
uv run --project bench/python python bench/python/parse.py --limit 3 --repeat 2 --warmup
```

Common flags: `--corpus`, `--limit`, `--repeat`, `--warmup`, `--results-dir`, `--out`.

## Timing

- Bytes are read before the timer starts; `model.close()` runs after.
- `--repeat N` means N measured runs; rows store `samples_ms` and `median_ms`.
- `--warmup` means one unmeasured run on the first selected file.
- Rows also record `schema` and `entity_count`; inconsistent fingerprints across
  repeats fail the row.

Type-query access benchmarks use generated inputs and need no LFS corpus:

```bash
uv run --project bench/python python bench/python/type_queries.py --repeat 7
```

The cases cover exact queries, a parent matching one type, dense multiple-type
parents, and sparse multiple-type parents with unordered 64-bit IDs. Each case
gets one warmup. Parsing and correctness checks are outside the timer; the two
ABI calls and returned list/NumPy construction are inside. The regular result
envelope records individual samples, input/output fingerprints, native library
path/hash, NumPy version, and measured source revision. `--source-root` compares
an isolated checkout using its own binding/library; build that checkout first
with `zig build python -Doptimize=fast -j2`. Use `--out` to retain separate
baseline and changed results, and run comparisons sequentially.

## Layout

```text
bench/python/
├── README.md
├── pyproject.toml / uv.lock
├── run.py          # orchestrator
├── parse.py        # harness
└── lib/            # shared helpers
```

See [`../README.md`](../README.md) for shared result schema and other bindings.

## Native type diversity

The generated fixture needs no LFS samples. The default cases hold record
count and type-name length constant while varying the number of schema-neutral
custom types and repeating upper/lowercase spellings. Names use a minimum of
four digits, so type-name length remains constant through 10,000 distinct
types. Custom `--types` values above 10,000 produce some longer names and vary
input size as well as type diversity. Parsing is permissive, so the records
are not schema-valid IFC entities. This measures the whole native open path;
per-type allocation/indexing costs also vary.

```bash
zig build python -Doptimize=fast -j2
python3 bench/python/type_diversity.py --build-mode ReleaseFast --repeat 7 --warmup
```

Each case checks entity count, schema, canonical spelling, and source-ordered
case-insensitive type queries outside the timer. Results use schema version 1
with individual samples, fixture hashes, source revision/dirty state, native
library path/hash, interner source hash, and harness hash. `--build-mode` records
the caller's build configuration; it does not inspect compiler flags in a
binary. Open excludes close and validation, unlike the archived review probe's
open-plus-close timings.

Use `--repo /path/to/isolated/checkout --out /path/to/baseline.json` to run the
same harness against another revision built in its own checkout. Build each
revision explicitly before measuring, run comparisons sequentially on an idle
machine, and keep historical review outputs unchanged. `--records` and
`--types` select the scaling cases. No timing threshold is asserted by tests.

Attribute access benchmarks use generated walls and need no LFS corpus:

```bash
uv run --project bench/python python bench/python/attributes.py --repeat 7
```

The cases read `Name` from fresh entity views with cold file metadata, reuse
warmed entity views, and read the same values positionally. Parsing, entity
construction, cache resets, and value checks are outside the timer. Each case
gets one warmup; outputs use the regular result envelope with all samples,
input/output fingerprints, source revision, and native library path/hash.
`--source-root` selects an isolated binding and native build for comparisons;
build it with `zig build python -Doptimize=fast -j2` first. Use distinct
`--out` files and run baseline/changed measurements sequentially.
