# Mapped-cache clone profile

Raw benchmark data formerly stored here lives in git history at `36f882c/docs/benchmarks/mapped-cache-clones/` (historical reference). Historical filenames below refer to that snapshot; write new raw output to an ignored directory or a CI artifact.

This is historical attribution from the PR203 development stack, not a profile
of current main. The measured stack included unmerged PR199/203 work; this
documentation does not release its report or batch APIs.

The profile supports retaining the measured owned-mesh contract. It does not
justify introducing borrowed cache masters or a new ownership abstraction.
Clone allocation/copy time is about 5.6% of total preparation on the largest real
case measured. Larger synthetic shared meshes spend much more time in repeated
identity transformation/normal normalization and bounds scans than in copying or
final packing. Any follow-up should first target those operations with equivalent
output; this change makes no production optimization or regression-free claim.

## Method and provenance

The exact source was `ede5a30480f87daef279b497182186a9ce5afdc0`
(PR203 (historical reference)), built with
Zig 0.16.0 `ReleaseFast` on Windows x64. An ordinary Python DLL was saved before
applying the [temporary instrumentation patch](instrumentation.patch), then the
same build command produced the instrumented DLL. The patch is an artifact only:
production sources, exports and ownership are unchanged by this documentation PR.

Raw measurements (raw data in git history, 36f882c) (historical reference) include both DLL sizes/SHA-256 hashes, every input
hash, all nine samples per case, output hashes, cache counters and packed output
sizes. Each child process explicitly selects one DLL for preparation and parses
its input once. Importing the shared Python snapshot-copy helper also eagerly
loads the package's default DLL (the build copies it beside the Python sources);
that second DLL is not used for measured preparation. Its bytes match the recorded
instrumented DLL. Its presence can affect library placement, so these are not
isolated single-library process controls. Three warmups
precede nine measured preparations; parse, Python snapshot copies and hashing are
outside the timer. Every output is checked for deterministic hashing, and the
ordinary/instrumented output hashes match for all seven cases. No other builds or
tests ran during the measurements.

Instrumented timers use Windows performance-counter ticks around allocation/copy,
the subsequent transform loop, per-occurrence world bounds, and new mesh packing.
They include timer overhead and can change code layout. The ordinary total is a
control, not a paired optimization comparison; differences between the two DLLs
must not be read as a regression estimate. Component medians need not sum to the
median total. This local attribution does not predict savings on other hardware.

## Results

Times are milliseconds. Clone MB is cumulative payload copied across the whole
preparation, in decimal megabytes; it is **not** peak resident memory. Product
clones are released after use. Transform time includes normal normalization even
when the supplied matrix is identity.

| Fixture | Ordinary total | Instrumented total | Clone MB | Copy | Transform | Bounds | Packing |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| model_190.ifc | 1.147 | 1.201 | 0.230 | 0.039 | 0.026 | 0.037 | 0.083 |
| model_109.ifc | 38.865 | 38.093 | 0.000 | 0.000 | 0.000 | 0.589 | 1.567 |
| model_93.ifc | 104.764 | 103.698 | 37.960 | 5.842 | 3.415 | 3.329 | 4.618 |
| repeated-layer-materials.ifc | 4.735 | 5.061 | 1.680 | 0.351 | 0.249 | 0.209 | 0.008 |
| mapped-grid64-500.ifc | 16.149 | 16.613 | 99.852 | 0.752 | 7.681 | 7.232 | 0.070 |
| mapped-grid128-500.ifc | 65.220 | 67.448 | 396.300 | 5.373 | 30.393 | 28.627 | 0.183 |
| mapped-grid32-scale2-100.ifc | 5.790 | 5.808 | 0.000 | 0.000 | 0.000 | 0.374 | 1.029 |

All 5,542 real-case cache clones and all synthetic cache clones used identity
transforms in the render path. That does not make the loop a no-op: it normalizes
master normals and applies floating-point matrix operations before render sharing.

| Fixture | Cache hits / misses | Master payload bytes retained | Render shared hits / packed meshes | Unshareable meshes |
|---|---:|---:|---:|---:|
| model_190 | 280 / 71 | 40,176 | 280 / 321 | 250 |
| model_109 | 0 / 0 | 0 | 456 / 1,750 | 838 |
| model_93 | 3,837 / 1,354 | 20,437,116 | 3,837 / 1,519 | 165 |
| tiny mesh × 5,000 | 4,999 / 1 | 336 | 4,999 / 1 | 0 |
| grid64 × 500 | 499 / 1 | 199,704 | 499 / 1 | 0 |
| grid128 × 500 | 499 / 1 | 792,600 | 499 / 1 | 0 |
| scale2 grid32 × 100 | 0 / 0 | 0 | 0 / 100 | 100 |

Cache misses also return a clone, so the clone count includes first builds. The preflight sharing
gate disables model109's mesh cache (278 mapped items / 181 representation maps,
below 2). Later render sharing still deduplicates 456 occurrences. Other cases
leave the cache enabled. No measured case evicted a master or triggered the online
hit-rate bailout. The scale2 case demonstrates the existing non-rigid exclusion.
Real cases enable opening subtraction (`0x1a8`); synthetic controls use `0x188`.

The grid128 fixture copies 396.3 MB cumulatively while retaining one 792,600-byte
master and packing one mesh. Its 30.4 ms identity loop and 28.6 ms bounds scan are
the larger targets. The earlier tiny 336-byte master × 5,000 fixture alone would
understate the repeated-vertex work.

## Decision and constraints

Retain owned copies, the current cache budget, sharing-ratio and hit-rate gates,
and exclusions for openings/non-rigid transforms. An immutable cache redesign
would add lifetime and consumer-pinning obligations to remove only the measured
copy portion; this evidence does not support that complexity now.

A later identity fast path must retain normal normalization and account for
signed zero/non-finite coordinates. A bounds fast path must prove equivalence
under the separate mapped/product transforms and unit conversion; transforming
an AABB through a rotation or shear generally yields a different bound from
scanning the actual vertices. Reusing rounded output bounds also changes precision.
Neither operation should be skipped based only on an identity-looking fixture.
Exact output, failure behavior, cache budgets and owner lifetimes remain gates for
any implementation.

## Reproduce

Use a lightweight worktree at the exact source above. Materialize only the three
named sample files (or set `SLOPIFC_SAMPLES` to their already materialized directory).
Use Windows x64, Zig 0.16.0, and Python with NumPy. The scripts and patch were
archived later and are absent from that historical checkout. Below, replace
`<profile-docs>` with the absolute path to `docs/benchmarks/mapped-cache-clones`
in this documentation checkout. Run from the historical worktree so the driver
imports its private snapshot-copy helper from the measured Python package:

1. Create `.work`, run `zig build python -Doptimize=ReleaseFast -j1`, and copy
   `zig-out/lib/_slopifc_core.dll` to `.work/baseline-ede5a30.dll`.
2. Apply the zero-context patch with
   `git apply --unidiff-zero "<profile-docs>/instrumentation.patch"`,
   repeat the same build and copy the DLL to
   `.work/instrumented-ede5a30.dll`. These extra exports are measurement-only.
3. Run `python "<profile-docs>/make_fixtures.py"`, then
   `python "<profile-docs>/profile.py"` with no concurrent builds/tests.
   The result is `.work/mapped-clone-profile.json`.
4. Discard the temporary source patch. Do not ship the instrumented DLL.

The scripts default to the current working directory as the repository and its
`.work` directory for artifacts. `SLOPIFC_PROFILE_REPO` and
`SLOPIFC_PROFILE_WORKDIR` override those paths. The fixture generator recreates the
three grid cases and the earlier tiny-master/material case; no large synthetic
IFC file is committed. `raw.json` retains original machine paths only as provenance.
