# Profile-set display materials control

Raw benchmark data formerly stored here lives in git history at `36f882c/docs/benchmarks/profile-materials/` (historical reference). Historical filenames below refer to that snapshot; write new raw output to an ignored directory or a CI artifact.

The resolver adds representative material colors for profile sets and their usages.
The source change is `c9ee99094203d17c249737442c39ea93f60da201`, compared with exact
main `c78e547d42a76eb9322abc5767e8bb7ba1919e23`. Both Python libraries were built
with Zig 0.16.0, `ReleaseFast`, on Windows x64. The candidate passed all 661
ReleaseSafe tests and two independent adversarial reviews before this control.

Raw results (raw data in git history, 36f882c) (historical reference) contain source and binary SHA-256 hashes, binary
sizes, input hashes and all nine alternating pairs. Each pair uses fresh Python
processes; one preparation warms each parsed model before the timed preparation.
Timing includes native preparation and copied NumPy output, and excludes parsing,
imports and output hashing. Flags are `0x188` (building geometry, normals, bounds,
no opening subtraction). No other builds or tests ran during the measurements.

| Input | Baseline ms | Candidate ms | Difference | Output check |
|---|---:|---:|---:|---|
| model 190 | 1.2429 | 1.2438 | +0.07% | Full snapshot hash identical |
| 5,000 mapped layer-material columns | 4.3919 | 4.3192 | −1.66% | Full snapshot hash identical |
| model 21, profile-associated targets | 1.9311 | 1.9182 | −0.67% | World geometry and display assignments identical |
| 1,000 mapped profile-material columns | 1.3500 | 1.4751 | +9.27% (+0.1251 ms) | World geometry identical; all 1,000 display assignments corrected |

The affected synthetic case adds material-resolution work that the baseline did
not perform. Its increase is reported separately from the unchanged controls.
The Python DLL grows from 1,472,000 to 1,476,608 bytes (+4,608, +0.31%). These local
controls establish no material regression in the measured unchanged paths; they
do not promise zero cost for every model or platform.

Real-data inventory found profile sets in three already-materialized samples.
Model 21 has 273 associated targets, of which 192 render; their existing display
style remains unchanged. Full-model preparation fails on an unrelated unsupported
boolean in both versions, so this control explicitly selects the profile-associated
targets before timing. Model 3's 89 targets and model 97's four targets produce no
rendered instances when selected, so neither supplies evidence of recovered color.
No additional real-model coverage is claimed from this inventory.

The generated affected fixture reuses the mapped-column control, keeps 1,000
products and replaces its layer selector with a profile-set selector. It changes
the previous generic material to the intended green glass. Since material batching
can reorder instances, affected controls compare sorted per-product/item world
mesh hashes independently of material order. Actual material-assignment hashes,
display choices and changed counts are retained in the raw result.

## Reproduce

Build `zig build python -Doptimize=ReleaseFast -j1` in lightweight worktrees at the
two source revisions. Set `SLOPIFC_BASE`, `SLOPIFC_CAND`, `SLOPIFC_SAMPLES` (the
already-materialized `samples/2025_BIMfundamentals` directory), and optionally
`SLOPIFC_OUTPUT`. Run `python control.py` from a quiet machine with NumPy installed.
The driver generates the mapped controls from the repository's small geometry
fixture. `SLOPIFC_MAPPED` can point to an existing 5,000-column layer-material
control instead; that input is never modified. `SLOPIFC_REPEATS` defaults to nine.

`SLOPIFC_SYNTHETIC_ONLY=1` appends the affected synthetic run to an existing result,
as used for the final short timing window here. Machine paths in the raw data are
provenance only. Generated IFC text is not committed.
