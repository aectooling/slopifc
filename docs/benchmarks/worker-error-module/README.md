# Consolidated worker error module: startup controls

Raw benchmark data formerly stored here lives in git history at `36f882c/docs/benchmarks/worker-error-module/` (historical reference). Historical filenames below refer to that snapshot; write new raw output to an ignored directory or a CI artifact.

The worker error transport helpers now live beside the existing error classes.
Their bodies are unchanged. Three consumers reuse their existing `errors.js`
imports, leaving the worker protocol module as types only. Public package exports
and error categories/report ownership are unchanged; no loader, bundler or cache
behavior changed.

The narrow backport is based on report adapters `d974ae8` (PR199). Performance was
measured first in the combined roadmap prototype based on `d5a62a9`, with exactly
the [five-file source patch](prototype.patch). Both source reviews were clean.
These are cumulative-prototype measurements, not an isolated PR199 benchmark.

## Method and provenance

Windows x64, Node 22.22.3, default V8 tiering. The [driver](startup.mjs) runs
25 alternating pairs in fresh child processes. File reads and process creation
are outside the interval; dynamic package import, runtime creation/WASM compile,
model open and first default preparation are measured separately. Other agents
held builds and benchmarks during both runs. Paired IQRs use inclusive
quartiles (zero-based sorted indices 6 and 18 for 25 pairs), not Python's default
exclusive convention. They describe sample spread, not statistical significance.
The source is the existing
`model_190.ifc`; raw JSON records its SHA-256. All 50 results in each comparison
have identical memory/cache counters and 601 render instances (6,927 source
entities). This driver checks counts/counters, not a complete geometry hash.

The isolated comparison uses the same packaged WASM on both sides:
1,904,424 bytes, SHA-256
`30303cd284bc0ee0813c1f0525f44e2be4d0884b834ea5a9374fc558c2aaccfc`.
There was no Zig rebuild. The module graph (raw data in git history, 36f882c) (historical reference) shrinks from
23 files / 218,230 bytes to 22 / 217,906. The functions simply moved, so most
of the 324-byte reduction is redundant import/module framing.

The raw isolated results (raw data in git history, 36f882c) (historical reference), main comparison (raw data in git history, 36f882c) (historical reference), and
[paired summary](summary.json) retain every sample. The candidate raw Git HEAD
is `d5a62a9` because the source move was uncommitted at measurement time; the
summary hashes the preserved prototype patch and the module graph hashes each
loaded JS file.

## Same-WASM isolated result

| Stage | Current JS median ms | Consolidated JS median ms | Paired median change | Paired IQR |
| --- | ---: | ---: | ---: | --- |
| import_ms | 11.9757 | 11.5389 | -4.18% | -7.57% to -0.18% |
| compile_ms | 2.8295 | 2.4837 | -13.49% | -15.44% to -10.05% |
| open_ms | 5.7420 | 5.7088 | -0.61% | -2.45% to +1.41% |
| first_prepare_ms | 27.8989 | 27.8403 | -0.25% | -2.47% to +1.83% |
| total_ms | 48.4151 | 47.2852 | -2.02% | -3.36% to -0.20% |

The import reduction supports the simple consolidation. Total time also fell,
but it must not all be attributed to one fewer module: the separately measured
compile interval fell despite identical WASM bytes. Runtime scheduling or JIT
state can affect this cold path. These observations are not a promise of a
specific improvement on other hosts or a change to geometry algorithms.

## Remaining cumulative cost

Main `c78e547` versus the combined prototype with this move still has total
startup medians **44.6310 → 47.2247 ms (+5.81%, +2.5937 ms)**. The paired median
is +5.71%, with IQR +3.91% to +7.70%. Import is 10.7061 → 11.2169 ms and first
preparation is 25.7848 → 28.0168 ms. The consolidation does **not** resolve the
remaining cumulative startup cost.

This second comparison uses each revision's actual package binary: main is
5,350,822 bytes, SHA-256
`5e64492feedea73eec2815d550a6f68f245855160ac8c7975ea034ee16c35e53`;
the combined prototype is the 1,904,424-byte binary above. It intentionally
includes the accumulated roadmap/runtime/packaging differences.

## Verification and reproduction

The combined prototype passed all 200 existing WASM tests, typecheck, package
build/archive checks, and packed Node/TypeScript/Vite plus all three example
consumer checks. No new test was added for the pure move.

The standalone PR199 backport passed all **187 existing WASM tests**, typecheck,
build/archive checks, and the same packed Node/TypeScript/Vite and three example
consumer checks. It reuses PR199's recorded ReleaseFast WASM without a Zig
rebuild: 5,676,412 bytes, SHA-256
`f5fb3c7e66098fb30a723b60d358218f409c0ec4f10bd5efc1767ca677f7da27`.
The first consumer run hit PR199's known Windows short-TEMP path encoding bug;
using the long temporary path made the existing script pass. No unrelated
consumer-script change was added here. Both independent reviewers rechecked
the final backport contexts and measurement audit without actionable findings.

To reproduce the isolated run, prepare one package at `d5a62a9` and a second at
that revision with `prototype.patch` applied. Build both TypeScript packages
using the same final WASM artifact (`SLOPIFC_SKIP_ZIG_BUILD=1`); verify the packaged
SHA-256 matches above. Set `SLOPIFC_BASE` and `SLOPIFC_CAND` to the checkout paths,
`SLOPIFC_SAMPLES` to the directory containing `model_190.ifc`, and
`SLOPIFC_OUTPUT` to an existing output directory. Run `node startup.mjs` on an
otherwise idle machine. For the cumulative comparison, set `SLOPIFC_BASE` to
`c78e547` with its actual package artifact instead. The output is `startup.json`.
