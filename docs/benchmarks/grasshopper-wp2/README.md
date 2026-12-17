# Grasshopper WP2 selection benchmarks

Measured locally on 2026-11-08, Release/.NET 8, Rhino 8.36.26296.17001,
Windows x64. Timings cover a complete asynchronous component request, GH
scheduling, and output tree publication. Open/capture and spatial index/storey
discovery happen in setup. Each component is explicitly reset between four
runs; warm figures are medians of runs 1–3. These short runs include the host's
scheduling floor and normal GC variation, rather than isolated kernel timings.

| Input | Products | Selected by storey | Select warm | Filter first / warm | Group warm |
| --- | ---: | ---: | ---: | ---: | ---: |
| model_2_arc.ifc | 589 | 179 | 15 ms | 2,993 / 47 ms | 31 ms |
| Synthetic (16,384 walls + storey) | 16,385 | 16,385 | 93 ms | 2,394 / 106 ms | 94 ms |

Select uses the most populated storey (including aggregated descendants).
Filter reads `Pset_WallCommon.IsExternal = true` on all products; Group uses
`Storey` on all products. First Filter includes native semantic extraction and
WP1's semantic cache population. Subsequent filters reuse that cache. Warm
managed allocations (all threads, including GH output publication) were
0.51 / 0.55 / 0.77 MiB for Select / Filter / Group on model_2_arc, and
16.67 / 27.75 / 21.78 MiB on the synthetic fixture.

Reproduce from the repository root after staging the native library:

```powershell
dotnet run --project packages/dotnet/SlopIfc.Grasshopper.Tests -c Release -- --rhino "C:/Program Files/Rhino 8/System" --benchmark selection --benchmark-file samples/2026_BIMprojects/model_2_arc.ifc --benchmark-output .work/bench/model_2_arc.json
dotnet run --project packages/dotnet/SlopIfc.Grasshopper.Tests -c Release -- --rhino "C:/Program Files/Rhino 8/System" --benchmark selection-stress --benchmark-output .work/bench/synthetic.json
```

Raw JSON remains under ignored `.work/bench/`. The stress mode creates and
removes its temporary IFC fixture; no large fixture is committed.

See [the E1 review measurements](e1-review/README.md) for the same-host
comparison, the 65,537-product selection and the raw timing files.
