# Ear clipping on slotted bars

At 14,000 cuts, median geometry preparation fell from 988 to 419 ms.
At 14,400 cuts the baseline exhausted its work budget and omitted the bar.
The changed build produced one closed body with 230,412 triangles, volume
168.75 m³ and no diagnostics.

| Cuts | Before ms | After ms | Before ear work | After ear work |
| ---: | ---: | ---: | ---: | ---: |
| 300 | 4.08 | 4.04 | 184,802 | 19,287 |
| 600 | 8.65 | 7.36 | 729,602 | 41,295 |
| 1,200 | 20.43 | 15.84 | 2,899,202 | 88,299 |
| 1,400 | 22.80 | 17.89 | 3,942,402 | 104,499 |
| 1,800 | 33.21 | 24.26 | 6,508,802 | 137,426 |
| 2,400 | 49.04 | 42.17 | 11,558,402 | 188,295 |
| 4,800 | 147.10 | 83.24 | 46,156,802 | 400,275 |
| 9,600 | 480.11 | 224.68 | 184,473,602 | 848,223 |
| 14,000 | 988.24 | 418.62 | 392,224,002 | 1,274,046 |
| 14,400 | omitted | 451.60 | 396,918,208 (partial) | 1,313,246 |

For each of the other 20 inputs, hashes of ordered vertex and index buffers,
instance indices, transforms and the diagnostic report matched. These included
six perforated slabs and five public web-ifc models. A separate comparison of
the clipping loops on 450 rings with varied slot depths, orientations and
starting vertices matched every triangle in order.

Long, thin ears touch only a short part of the row of slot corners. For wider
point distributions the three edge searches may prune nothing and the worst
case remains quadratic. On AC20-FZK-Haus, ear work increased from 49,113 to
55,505 units (26.29 to 26.59 ms overall). On Office_A_20110811 it increased
from 35,452 to 37,813 (79.12 to 80.87 ms). Other builds ran concurrently,
so small timing differences are inconclusive. The slabs use a different clipper.

## Reproduce

Compare `3f6a954d9a924e86da0c0bbb72feed8a295d0842` and this change using
`zig build python-release -j2` in clean checkouts. Use the bar generator from
[issue 90](https://github.com/aectooling/slopifc/issues/90) once per cut count
and reuse the saved IFC files. Run each file in a fresh Python process per
build, alternating build order between inputs. From each checkout, run the
following with `python -I -B bench.py path/to/bar.ifc`. Measurements used
Windows x64, Zig 0.17.1, Python 3.12.9, NumPy 2.5.5 and `OPENBLAS_NUM_THREADS=1`.

```python
import statistics, sys, time
sys.path.insert(0, "packages/python/src")
import slopifc

options = slopifc.GeometryOptions(diagnostics="best_effort", diagnostic_capacity=5)
with slopifc.open(sys.argv[1]) as model:
    times = []
    for _ in range(5):
        start = time.perf_counter()
        g = model.prepare_geometry(options, workers=1)
        times.append(1000 * (time.perf_counter() - start))
        print(g.products, g.bodies().volume, g.report["records"])
        del g
    print(statistics.median(times))
```

Measure counters separately. In both fast builds (`-Ofast -fno-llvm`), sum
the decrease in `self.budget.work` across `Triangulator.isEar` calls, including
error returns. Record the maximum `limit.high_water_bytes` in `poly_csg.zig`
and `product_scratch.high_water_bytes` in `prepared_geometry.zig`. Neither
peak changed on any input. At 14,000 cuts the CSG peak was 66,153,992 bytes
under the existing 64 MiB limit. Each new search comparison costs one work
unit and the remaining range still costs its full length plus one.
