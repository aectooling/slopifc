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

## Checking volume differences

With the Python binding, NumPy and IfcOpenShell installed, pass a model and
one or more product IDs to this optional diagnostic.

```bash
python bench/python/compare_volumes.py model.ifc 101 102
python bench/python/test_compare_volumes.py
```

Each JSON line compares the same product in world metres. Both signed sums
use the centre of the reference bounds. Open meshes and inconsistent face
directions can make these sums depend on the origin. The separate gross
estimate propagates consistent winding across each connected component
without changing the input triangles. It only joins exact coordinates
within an instance or reference item. Open edges, overused edges, collapsed
faces and conflicting orientation constraints prevent a gross total.

Gross volume adds absolute component volumes. It can double-count overlaps
or nested shells and does not detect self-intersections. Selected-product
tessellation can differ from a whole-file run. This check is independent
of the timed benchmarks and the geometry export path.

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

## IfcOpenShell comparison

Build with `zig build python -Doptimize=fast`. From the repository root in
PowerShell 7, point `$samples` at the GNI dataset's samples directory.

```powershell
$samples = "samples"
foreach ($v in "0.8.5", "0.9.0.post1", "slopifc") {
    $dep = if ($v -eq "slopifc") { "numpy" } else { "ifcopenshell==$v" }
    uv run --no-project --python 3.12 --with $dep python bench/python/compare_open.py $v $samples > "$v.jsonl"
    if ($LASTEXITCODE) { throw "Failed on $v" }
}
python bench/python/compare_summary.py 0.8.5.jsonl 0.9.0.post1.jsonl slopifc.jsonl
```

The comparison uses the ten geometry-default models. Append model numbers
after the samples path to select a subset. Each run opens a fresh file from
a warm filesystem cache, calls `by_type("IfcProduct")` once and reads each
product's `Name`. The summary discards run zero and sums per-model medians.
It checks entity counts and sorted product ID/name fingerprints across engines.

Models 190 and 188 also exercise geometry after the reads. IfcOpenShell
uses a one-worker default iterator and counts triangles via the face buffer
while each shape is live. SlopIFC prepares an owned snapshot with default
options. The timer covers snapshot creation, with instance triangle counts
computed afterward. Rendered IDs and tessellation can differ across engines.

## Opening subtraction

Save a copy of the baseline `packages/python/src/slopifc` directory including
its native library before rebuilding. Compare both packages in one process
with NumPy installed. Omit the final model number for the full ten files.

```powershell
uv run --no-project --python 3.12 --with numpy python bench/python/boolean_mesh.py $samples path/to/baseline/slopifc 188
```

The harness alternates execution order, excludes parsing and one warmup,
and reports median preparation times in milliseconds (five full-model runs
and eleven runs restricted to products with changed triangle counts).
It checks rendered ID sets and reports maximum relative changes in triangle
area and absolute signed volume on changed products. Internal partition
faces count toward triangle area. These comparisons alone cannot establish
geometric equivalence.

Set `$env:IFCOPENSHELL_REFERENCE = "1"` and add
`--with ifcopenshell==0.9.0.post1` before `python` to time the same changed
products using a one-worker IfcOpenShell iterator. The reference includes
reading each face buffer and reports whether per-product counts match.

For isolated window and door cuts, replace the samples path with
`--fixtures` and omit the model number. This uses the bundled wall fixture
with one window, one door, two doors, a door plus a window, and a door
extending below the floor. Three additional cases place a door and a window
in a rotated rectangle, a trapezoidal wall with mitred ends, and a rotated
trapezoidal wall. Output times are median microseconds over 101
measured preparations per build, alternating order after one warmup.

## Parallel snapshots

```powershell
uv run --no-project --python 3.12 --with numpy python bench/python/parallel_geometry.py $samples 5
```

Pass model numbers after the repeat count to restrict the default corpus.
The harness checks an untimed snapshot per mode against serial output,
then rotates the execution order for timed preparations. It compares
placement, material, source IDs, bounds and mesh bytes per occurrence
independently of batch order. Reported bytes count vertex and index buffers
returned to Python, excluding metadata, scratch and unused native capacity.

Set `SLOPIFC_BASELINE_PACKAGE` to a second source package directory containing
`__init__.py` and its native library to interleave two builds. Both must
support the worker and instancing options. This runs one and eight workers
with instancing off and on, checking both builds against the baseline's
serial output before timing. Parsing and fingerprinting are outside the timer.

## Adaptive curve sampling

```powershell
uv run --no-project --python 3.12 --with numpy python bench/python/adaptive_geometry.py $samples 7
```

Compare legacy sampling and `CurveQuality.adaptive()` with one and eight
workers. Each model is opened once. The benchmark includes analytical and
void products, enables opening subtraction and leaves implicit instancing
off. It verifies source occurrences, transforms and materials across
sampling policies and exact mesh equality between worker counts within
each policy. It warms each case once, rotates timed calls and reports
medians. Triangle counts include each occurrence. Bytes count returned
vertex and index buffers once per upload.

Pass paths relative to the samples directory after the repeat count to
test other files. Use `--rebase` to center coordinates for both policies.
For exploratory runs, `--explore` records coverage differences and
`matches_serial` in the output instead of aborting on a mismatch.

```powershell
uv run --no-project --python 3.12 --with numpy python bench/python/adaptive_geometry.py --explore $samples 3 2026_BIMprojects/model_1_arc.ifc 2026_BIMprojects/model_6_arc.ifc
```
