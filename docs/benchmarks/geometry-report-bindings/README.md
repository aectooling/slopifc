# Report adapter default-path controls

Raw benchmark data formerly stored here lives in git history at `36f882c/docs/benchmarks/geometry-report-bindings/` (historical reference). Historical filenames below refer to that snapshot; write new raw output to an ignored directory or a CI artifact.

Windows x64, Zig 0.16.0 ReleaseFast, Node 22.22.3. The baseline is core
diagnostics runtime `09f5ca5` (checkout `1b2670b` adds documentation only).
The candidate is that runtime plus the report adapters in `96203f3`. Measurements
precede the candidate commit, whose functional source is identical to the tested
working tree; the raw files retain exact binary/input hashes.
No other builds or geometry benchmarks ran during the paired controls.

These measure reporting **off**. Opt-in reporting costs and coverage are in the
[core audit](../geometry-diagnostics/README.md). Native flags are `0x188` (no
opening subtraction or coordinate rebasing). WASM uses its existing default
render options, including opening subtraction and rebasing, so timings across
the two APIs are not directly comparable.

| Fixture | Raw native prepare, 51 pairs | Python copied geometry, 9 pairs | WASM prepare, 9 pairs |
| --- | ---: | ---: | ---: |
| model_190 | +1.37% (1.1973 → 1.2137 ms) | +2.22% | +1.39% |
| model_109 | +0.32% (36.1561 → 36.2701 ms) | +1.31% | -0.95% |
| model_93 | +1.17% (94.5425 → 95.6484 ms) | -0.29% | +0.67% |
| mapped5000 | +3.39% (3.9302 → 4.0636 ms) | +7.39% | +1.75% |

The synthetic copied-Python increase persisted in a separate 25-pair check:
4.4552 → 4.7610 ms (+6.86%, +0.306 ms). Direct DLL preparation excludes Python
option validation and copying, and narrows the native portion to +0.133 ms.
These results do not establish zero default overhead. Real-model differences
are small; the repeated mapped model retains the disclosed synthetic cost.

All copied-native and WASM geometry hashes match the baseline on every run.
All exposed WASM memory/cache counters also match. Raw native controls time the
legacy C entrypoint and close separately, using one DLL and one parsed handle
per variant; they do not copy or hash output inside the timing interval.

Two attempted optimizations are recorded and **discarded**. Specializing the
whole preparation body did not improve copied mapped preparation (+8.96%) and
grew WASM to 6,196,657 bytes. Specializing only the small matrix writer changed
raw mapped overhead from +0.133 to +0.110 ms, too small to establish a useful
gain. Neither change remains in the implementation. The final adapter WASM is
5,676,412 bytes versus 5,511,423 bytes for the baseline (+3.0%); Python/native
DLLs are 1,563,648/1,591,808 bytes versus 1,515,520/1,538,560 bytes (+3.2%/+3.5%).

## Reproduce

Build the baseline and candidate with `zig build python native wasm
-Doptimize=ReleaseFast -j1`, and build the candidate WASM package with
`SLOPIFC_SKIP_ZIG_BUILD=1 bun run build`. Use a quiet machine. The Python
drivers use Windows DLLs; `native_copied.py` needs NumPy and records process peak
working set (including interpreter, parse and warmup), not allocator-only use.
The WASM driver reuses one runtime per binary, with two warmups per case and
explicit GC outside timing. Creating fresh runtimes would contaminate the
measurement with lazy V8 compilation.

Set these environment variables to existing absolute paths:

- `SLOPIFC_BASE`: baseline checkout.
- `SLOPIFC_CAND`: candidate checkout.
- `SLOPIFC_SAMPLES`: directory containing `model_190.ifc`, `model_109.ifc`, `model_93.ifc`.
- `SLOPIFC_MAPPED`: synthetic mapped fixture; generate it with
  [generate_mapped.py](../geometry-diagnostics/generate_mapped.py).
- `SLOPIFC_OUTPUT`: an existing writable results directory.

Run sequentially:

```sh
python native_copied.py
python native_raw.py
node --no-liftoff --expose-gc wasm.mjs
```

For the copied-Python confirmation, set `SLOPIFC_REPEATS=25` and
`SLOPIFC_MAPPED_ONLY=1` before running `native_copied.py`. The checked-in `raw/`
files include every sample and the discarded experiments, so the negative
results are visible alongside the retained implementation's controls.
