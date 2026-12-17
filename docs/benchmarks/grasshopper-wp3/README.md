# Grasshopper WP3 review fixes

Measured 2026-11-08 on Windows, Rhino 8.36.26296.17001, .NET 8.0.33.
Baseline is WP3 after merging main (`6602909`), before the review fixes. Both
variants use the native library built from main `3e6f8e0` and the same host harness.
Only the two Geometry/Preview component sources were restored for the baseline;
the benchmark harness and native library were held constant.

One warmup and three fresh-session samples per variant; table values are medians.
Geometry includes native preparation, worker scheduling, conversion, metadata and
GH publication. Preview is a warm CPU solve (three warmups, median of nine).
Cached recompute includes downstream Preview. Managed MB means decimal MB.
Viewport/GPU drawing is excluded. CPU timings are noisy local measurements.

| Dataset | Branches before → after | Empty branches before → after | Geometry ms before → after | Geometry managed MB before → after | Cached ms before → after | Cached managed MB before → after |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| model_2_arc | 589 → 481 | 108 → 0 | 563.4 → 524.0 | 72.331 → 71.977 | 43.6 → 64.1 | 5.045 → 4.934 |
| Synthetic: 10k visible + 10k without representations | 20,000 → 10,000 | 10,000 → 0 | 358.1 → 322.9 | 69.171 → 50.021 | 140.5 → 106.4 | 21.502 → 15.176 |

The sparse synthetic fixture reduces Geometry allocation by 27.7% and cached
allocation by 29.4%. Model-only capture now reads metadata only for products that
produced meshes. Explicit Elements selections still preserve empty branches and
duplicate input slots for alignment.

Warm Type Preview ms before → after were 35.4 → 39.6 on model_2_arc and
17.7 → 22.0 on the synthetic fixture. Warm Preview allocation was 0.618 → 0.619 MB
and 0.407 → 0.407 MB respectively. The new two-pass display lists retain capacity
across solves. These results do not claim a CPU Preview speedup or measure frame rate.

Both variants have identical geometry totals:

| Dataset | Meshes | Vertices | Faces |
| --- | ---: | ---: | ---: |
| model_2_arc | 15,099 | 446,863 | 796,628 |
| Synthetic | 10,000 | 80,000 | 120,000 |

The real-model face count differs from the original PR's earlier measurement
because main now includes the faceted inner-bound fix (#314). It matches between
the baseline and reviewed variant here.

## Reproduction

Build/stage the local native library, then run:

```powershell
dotnet run --project packages/dotnet/SlopIfc.Grasshopper.Tests -c Release -- --rhino "C:/Program Files/Rhino 8/System" --benchmark display --benchmark-file samples/2026_BIMprojects/model_2_arc.ifc --benchmark-output .work/wp3/model2.json
```

The synthetic fixture repeats the box representation in ElementGeometryChecks
for wall IDs 1000–10999, with one mesh each. It adds wall IDs 20000–29999 without
representations. Run the same command with that IFC as `--benchmark-file`.
The harness reports branch/empty-branch counts in addition to timing, allocation
and geometry totals. Local raw reports are ignored under `.work/wp3`.
