# Assigned plane-angle units

Raw benchmark data formerly stored here lives in git history at `36f882c/docs/benchmarks/plane-angle-units/` (historical reference). Historical filenames below refer to that snapshot; write new raw output to an ignored directory or a CI artifact.

The candidate runtime is `d7ed76e`, compared with exact PR 204 head
`c0c628032f8d1f81794da5cecca2650f3ef7f15e`. The baseline runtime source is unchanged
from `2fb582f`; subsequent PR 204 commits are documentation only. Both Python
libraries were built from these trees with Zig 0.16.0, ReleaseFast, Windows x64.
The final candidate passed 711 ReleaseSafe tests, with the existing Windows
hard-link fixture skipped. Two independent adversarial source reviews are clean.
The Python DLL grows from 1,577,472 to 1,583,104 bytes (+5,632, +0.36%).

## Corrected real geometry

The already-materialized `2026_BIMprojects/model_2_arc.ifc` contains 96 rendered
`IfcRevolvedAreaSolid` items, each with source Angle `180.`. Its project assigns
the degree conversion unit #14 through unit assignment #6, with factor
`0.0174532925199433` to radians. The baseline interpreted those values as 180
radians. The candidate converts them to half turns.

Baseline inventory (raw data in git history, 36f882c) (historical reference) and
candidate inventory (raw data in git history, 36f882c) (historical reference) retain each item's vertex and
triangle counts and local bounds. Those 96 meshes change from 138,624 to 3,072
triangles; all 96 remain rendered. The total 13,787 geometries, 15,099 instances,
and diagnostic counts remain unchanged. This corrects the shape of existing
geometry; it is not newly recovered coverage. Counts alone could not identify the
old angular error. The existing tessellation sampling policy is retained.

The [inventory script](inventory.py) uses native/Python best-effort preparation,
building scope and no opening subtraction (`0x188`), with summary diagnostics.
It makes no timing claim. Run it with `PYTHONPATH` pointing at each built package:
`python inventory.py PATH_TO_MODEL OUTPUT_JSON`. Input SHA-256 is recorded in
both files; no additional large sample checkout is required.

## Unchanged-output controls

Nine alternating pairs (raw data in git history, 36f882c) (historical reference) include every sample,
exact source/binary hashes, input hashes, full output hashes and process peak
working sets. Each fresh child parses the file and performs one warmup before
timing copied Python `prepare_geometry`. Parsing, imports and output hashing are
excluded; native preparation and NumPy snapshot copying are included. Controls
use `0x188`; no other builds or tests ran during the timing windows.

| Input | Baseline ms | Candidate ms | Difference |
|---|---:|---:|---:|
| model 190 | 1.3885 | 1.3755 | −0.94% |
| model 109 | 37.7946 | 37.6261 | −0.45% |
| model 93 | 108.4331 | 108.2798 | −0.14% |
| 5,000 mapped columns | 4.8232 | 4.9459 | +2.54% (+0.1227 ms) |

Every full snapshot hash matches. The mapped case uses rectangular extrusions and
does not enter either changed angular path. A separate
25-pair mapped confirmation (raw data in git history, 36f882c) (historical reference)
measured 4.7775 → 4.8381 ms, **+1.27% (+0.0606 ms)**, again with identical output.
Both positive residuals are retained; they are not proof of a direct angular-path
cost, nor are they dismissed as entirely noise. No speculative optimization was
added to chase the difference. These local controls do not guarantee identical
timing on every workload or platform.

To reproduce, use the existing
[copied-Python driver](../geometry-report-bindings/native_copied.py). Set
`SLOPIFC_BASE`, `SLOPIFC_CAND`, `SLOPIFC_SAMPLES`, `SLOPIFC_MAPPED`, and
`SLOPIFC_OUTPUT`, then run the driver on a quiet machine. It defaults to nine pairs;
the confirmation additionally sets `SLOPIFC_MAPPED_ONLY=1` and
`SLOPIFC_REPEATS=25`. The mapped control is reproducible with the
standalone fixture generator (historical reference)
from the mapped-cache-clone audit. Raw machine paths are provenance only.
