# Rounding checks on dense profiles

The 60,000-corner star from [issue 90](https://github.com/aectooling/slopifc/issues/90)
produced one closed plate with 239,996 triangles, volume 7,850.054626 m³
and no diagnostics. In an earlier native control on `3f6a954d`, the rounding
check passed at 45,000 corners and returned `GeometryTooLarge` at 50,000
and 60,000. The release measurements below used the grouped check before
#410 landed.

| Corners | Median preparation ms | Triangles |
| ---: | ---: | ---: |
| 7,500 | 7.88 | 29,996 |
| 15,000 | 15.75 | 59,996 |
| 30,000 | 33.49 | 119,996 |
| 45,000 | 53.64 | 179,996 |
| 50,000 | 56.74 | 199,996 |
| 60,000 | 125.22 | 239,996 |

When no single-axis sweep fits the one-million-pair budget, the fallback
groups up to four consecutive edges in a 3D box, including the final
endpoint even where the ring closes. Sort keys and boxes reuse the existing
edge interval buffer. A gap greater than the tolerance on any axis rules
out the entire pair of groups. An independent count for the 60,000-corner
star gave 156,302 box visits and 330,000 edge-pair visits, or 486,302 units
against the same million. Count both decrements of `remaining` in
`checkRingBlocks`, including self and terminating box tests and adjacent edges.

Edge and corner precision checks are unchanged. Surviving nonadjacent pairs
use the same source distance and near-parallel checks, then test separation
and orientation on the actual rounded points of both extrusion caps when
needed. Densely overlapping boxes can still exhaust the budget and return
`GeometryTooLarge`, as in the rotated comb test.

All 34 combinations in the issue programs plus the 45,000- and 50,000-corner
stars and a 14,400-cut bar passed seven times each. All bodies closed, with
expected triangle counts, aggregate volumes within 5 ppm, no omissions,
opening fallbacks or diagnostics. A separate 61 calls using the issue's
original settings matched the benchmark mesh and transform hashes, including
beam chains with one and four workers.

## Reproduce

Run `zig build python-release -j1` from the checkout root. Use the issue's
public generators for plates, perforated slabs, slotted bars and beam chains.
For the table, call `plate("star.ifc", star(n, 100))` from the outline
program for each corner count. This alternates radii of 100 and 99.95 m,
rounds coordinates to six decimals and extrudes by 0.25 m. Save the following
as `bench.py` and run `python -I -B bench.py star.ifc` once per saved input.

```python
import statistics, sys, time
sys.path.insert(0, "packages/python/src")
import slopifc

options = slopifc.GeometryOptions(diagnostics="best_effort", diagnostic_capacity=5)
with slopifc.open(sys.argv[1]) as model:
    times = []
    for _ in range(7):
        start = time.perf_counter()
        g = model.prepare_geometry(options, workers=1)
        times.append(1000 * (time.perf_counter() - start))
        bodies = g.bodies()
        print(g.products, bodies.closed.sum(), g.geometries.index_counts.sum() // 3,
              bodies.volume.sum(), g.report["observed_count"])
        del bodies, g
    print(statistics.median(times))
```

Measurements used Windows x64, Zig 0.17.1, CPython 3.12.9 and NumPy 2.5.5.
Each case ran in a fresh process with one open model. Medians exclude opening,
hashing and body checks. Other builds ran concurrently. These local medians
are neither speed thresholds nor directly comparable to the issue's single
calls or best of five.
