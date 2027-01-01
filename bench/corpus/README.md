# Real model corpus

A pinned set of 279 IFC files (3.74 GB) for catching geometry, speed and memory
regressions. [manifest.json](manifest.json) records the source, path, size and
SHA-256 of each file. No model data is stored here.

| Source | Files | Size | Licence |
| --- | ---: | ---: | --- |
| [GNI BIM Dataset](https://doi.org/10.5281/zenodo.19722012), 2025 and 2026 sets | 224 | 3,304 MB | CC BY 4.0 |
| [web-ifc public models](https://github.com/ThatOpen/engine_web-ifc), pinned commit | 25 | 415 MB | repository MPL-2.0, individual models vary |
| [buildingSMART sample scenes](https://github.com/buildingSMART/Certification-datasets), pinned commit | 30 | 16 MB | CC BY 4.0 |

The first two rows are 249 `project` models. The scenes are small demonstration
files, kept for schema coverage and marked `scene`. Every SHA-256 is distinct,
but many GNI 2025 files look like variants from a shared template: the 249
projects have 198 distinct `IfcProject` ids. Read results as 249 files, not 249
independent buildings. By schema: 211 IFC4, 55 IFC2X3, 11 IFC4X3_ADD2, and one
each of IFC4X2 and IFC4X3_RC2.

## Compare display geometry

```bash
python bench/corpus/mesh_preview.py path/to/slopifc --jobs 4 > preview.jsonl
python bench/review/2027-01-02-preview/placed.py path/to/slopifc preview.jsonl > placed.jsonl
```

The first command exports each file with full detail and with
`--mesh-preview`. It checks node identity, transforms, materials, local
bounds, index ranges on simplified meshes, unchanged primitives, topology
defect counts, area change below 1% and matching coverage reports. Files
without any simplification must have identical bytes. Each JSON row includes
sizes, times and resident memory in full/preview order. Review any nonzero
`exit` values. The second command replays the stored transforms of every
changed placement and lists increases in flat or reversed triangles.

Use `--reference other/slopifc` to verify an equivalent full-detail build.
Its measurements appear third. The comparison checks decoded mesh arrays,
so identical geometry can share storage. Use `--runs 5` with one job for
alternating serial timings and repeated hash checks. `--only` takes a
regular expression over model IDs.

## Run the complete comparison

Build the base revision once with the same Zig compiler, target and
`-Doptimize=fast`. From the candidate checkout, set the two roots below,
then run the following with Python 3.11+ and NumPy on PATH.

```sh
zig build corpus-check -Doptimize=fast -- /path/to/base/slopifc .work/comparison --repeat 5 --sample 12
```

Use an empty or new output directory. The build step resolves Python only
when requested. It builds the candidate and invokes the equivalent of
`python bench/corpus/corpus.py check --candidate CANDIDATE BASE OUT`.
Every model runs twice per CLI, first in its original state and then after
`repair-geometry`. The repaired audit requires a byte-identical second
repair and an unchanged source. It checks every repaired GLB, even when
both CLIs wrote identical IFC files. Both audits pin the original input and
the repaired audit also stores the repaired SHA-256. Comparisons reject mixed
modes. Changed repair hashes are listed for review. If two different
repairs yield different parse summaries, `check` reproduces each repair
and runs the other parser on the same bytes. Both parsers must agree on
each file and the schema must stay the same. Standalone `compare` has no
executables to cross-check, so it flags all summary changes. This distinction
only affects parser results. All geometry comparisons still run.

`--sample` limits only the serial timing and memory comparison. Omit it to
time every file. `--only REGEX` selects a subset for all checks. Add
`--reports` to retain the full diagnostic reports locally. The runner
saves both audits per mode, `raw.jsonl`, `repaired.jsonl` and `time.jsonl`.
Any failed comparison or timing guardrail makes the step fail. Audit one CLI
with `audit EXE OUT --repaired` to reuse the results in multiple comparisons.

[The pull request workflow](../../.github/workflows/geometry.yml) uses the
30 pinned public buildingSMART scenes and a read-only token. It compares
the proposed merge with the base SHA on the same hosted runner. The hosted
timing check uses seven pairs, a 10 ms floor, 25% per-file and 15% total
wall-time limits, 15% total CPU and 10% per-file and 5% total memory limits.
The stricter local defaults below are intended for a quiet machine. The full
279-model run stays local and uses the separately downloaded sources.

## Use

Needs Python 3.11+ and numpy. Set the source directories by environment variable
or option. Only the sources of the selected models are needed.

| Variable | Option | Sources | Directory |
| --- | --- | --- | --- |
| `IFC_GNI` | `--gni` | GNI | holds `2025_BIMfundamentals` and `2026_BIMprojects` |
| `IFC_CORPORA` | `--corpora` | web-ifc, buildingSMART | `.cache/corpora` of an ifc-bench checkout, holds `web-ifc-models` and `buildingsmart-samples` |

Git LFS pointers are fine when the objects are in that checkout's LFS cache. A
missing or changed file is an error.

```sh
python bench/corpus/corpus.py audit BEFORE.exe .work/before   # about 40 s, 8 jobs
python bench/corpus/corpus.py audit AFTER.exe .work/after
python bench/corpus/corpus.py compare .work/before .work/after --json .work/changes.jsonl
python bench/corpus/corpus.py time BEFORE.exe AFTER.exe --sample 12   # about a minute
python bench/corpus/corpus.py time BEFORE.exe AFTER.exe               # every model
python -m unittest discover -s bench/corpus
```

`--only REGEX` selects models by id, for example `audit --only '^gni-2025-1'
...`. An audit records its selection. `compare` accepts such a subset only when
both audits cover the same models, and prints `SUBSET`. `compare` and `time`
exit 1 on a regression.

## What is checked

`audit` parses each file, exports GLB with a full diagnostic report, and measures
every product in the placed mesh: triangles, area, signed volume, bounds, open
edges, edges with more than two users, and zero-area triangles. Known failures
are recorded as they are, not skipped.

`compare` fails on a lost product, model, report or mesh, a worse exit status, a
new or different report failure, fewer attempted or emitted items, more
diagnostics of any kind, and more mesh defects in any single product.
Diagnostics are counted per model as occurrences of each reason/detail/origin,
so a shift from one cause to another fails even when the total is the same.
Products and items that go from unsupported to partial are not counted as worse,
but a new cause they report is. It also fails when bounds move over 1 mm, or
area or closed volume changes over 0.1%. An intended repair can trigger these,
so review them; there is no allow list. Improvements are listed separately and
never offset a regression. Triangle count alone is not a failure. Truncated
reports fail. Audits are refused when they are duplicated or incomplete, were
made with another `manifest.json`, or hold models or hashes that the manifest
does not.

`time` runs both executables serially in alternating pairs. Limits are +10% wall
time or +5% peak memory for one model, and +3% wall, +5% CPU or +2% memory in
total. The CPU limit applies from 1 s of total CPU time. A model over a limit is
measured again with more pairs, and that longer run decides. Both outcomes are
printed. A repeat that does not succeed with both executables fails. Changed
exits, output that varies between runs, or no successful model also fail. Run it
on a quiet machine: with other jobs running, the same executable against itself
has differed by 9% in wall time. Times and memory inside an audit come from
parallel jobs, so do not compare them.

## Repairs

```sh
python bench/corpus/repairs.py BEFORE.exe AFTER.exe > .work/repairs.jsonl
```

Runs `repair-geometry` twice with both executables on each pinned file. It takes
the same `--gni`, `--corpora`, `--only` and `--jobs` options (5 jobs by default).
Repaired files go to the system temporary directory and are removed per model.
Each model is one JSON line, followed by a summary line. Local paths are left out.

| Status | Meaning |
| --- | --- |
| `identical` | both executables wrote the same bytes, and a second repair changed nothing |
| `review-required` | the repaired files differ; `changes` lists every difference `compare` would report |
| `failed` | a repair failed or wrote nothing, a second repair changed the file, the source changed, or a product, export, report or mesh was lost |

A changed repair is never counted as verified, even when `changes` is empty or
holds only improvements (`+`). The exit code is 1 after any failure, 3 when
models only need review, and 0 when all are identical.

## Recorded baseline

[baseline.jsonl](baseline.jsonl) is the audit of the executable whose SHA-256 is on
its first line. It is a record; `compare` also needs the per-product tables, so
audit both executables. Repeating that audit gave identical GLB bytes for all 278 successful exports.

* All 279 files parse. 278 export; the IFC4X3_RC2 road returns `UnsupportedSchema`.
* 306,171 of 314,468 attempted products have a mesh. 8,285 are empty, 6 unsupported
  and 6 failed. 22,908 are partial.
* 15,566 exported products have open edges. This includes surfaces that are open
  by design, so only changes are meaningful.

These checks compare two slopifc builds. They do not show that either one matches
the designer's intent.
