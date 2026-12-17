# Render precision recovery evidence

This page records #327's historical measurements. Best-effort render admission
now also has the fixed 1 mm actual-displacement alternative described in the
[render contract](../../geometry-diagnostics.md#render-precision-contract); strict
retains the policy measured here. The 0.1 mm sliver notice cap is unchanged.

Windows x64, Zig 0.17.1, 2026-11-09. Baseline `bd23fe0`; base main
`91b87ab`. All eight corpus models use viewer scopes `0x4f8`. Inputs, including
the real architecture model, are read-only. Only filtered LFS pulls were used.
Generated JSON, meshes, exports and test logs remain in ignored `.work/pr327-final/`.

## Admission and output reporting

Recovery beyond declared precision P keeps gate A: positive support over all
supported association, contraction and DAZ/FTZ evaluations, the five-degree
geometric facet cone, and distinct-position/tiny-seam checks. Every success
enabled by the declared floor also passes that gate, including mapped legacy
routes. The original support and closed-volume gates remain active at P.
Singleton rows prove the same supported-domain and cone obligations in the
existing traversal, excluding nonzero subnormal inputs, translations and results.
The old 1/1024 area bound implies the cone; larger changes check it explicitly.
General rows still use the full interval gate.
Closed support/volume failure excludes a product. Total collapse of an open mesh
may remain inspectable as `partial`, but is engine `render_damage`, never
tolerance-only clean-up. A reversal beyond B also excludes with `render_precision`.
Thus publication is not an unconditional “never excluded” guarantee.

For other products admitted at P, only actual canonical support loss changes
coverage; inconclusive alternative evaluation order alone does not. Actual loss
remains `partial`, and strict rejects it with a populated failure product/item.
`dropped_topology/render_sliver` has tolerance origin only when the lost source
altitude is at most `min(B, 0.1 mm)`. Above that threshold collapse is engine
`render_damage`, outside the clean-up section; reversals within B remain partial
engine damage even when above the classification cap. Coarse declared P cannot
enlarge the tolerance-origin threshold. No `complete` exemption is used.

The source-area calculation has an exact expansion fallback: products of
binary32 coordinates are exact in f64, and their six signed products are summed
without losing cancellation residuals. The conservative resolution screen
keeps this work on the cold path. A zero fast cross is never taken as proof of
source degeneracy. The independent benchmark uses a well-conditioned corner
and f128 arithmetic. All three cyclic rotations have regression coverage.
The common scan uses conservative induced matrix norms and a determinant lower
bound, with exact edge transforms only on the cold path. Signed axes use the
half-bin bound for their one addition; general rows retain the products/additions
bound. SIMD f64 arithmetic and an isolated exact predicate keep preparation
within budget. These screens establish absence of loss; they grant no admission.
Uploaded positions, normals and indices remain immutable for sharing/instancing;
zero index triangles are removed and zero-area rendered triangles draw nothing.

Partial/sliver counts depend on the chosen frame, so selected builds and batches
can legitimately differ from a whole-model build. Mixed scopes retain opening
overlays and choose the primary building/analytical frame. The route-specific
[contract](../../geometry-diagnostics.md#render-precision-contract) distinguishes
source-at-P routes from completed-local-CSG and legacy placement checks.

## Corpus coverage and preparation

Nine alternating AB/BA pairs after one warmup pair, with browsers and compilers
stopped. Timing covers native preparation only, excluding parsing, dumps and
the independent post-timer support oracle. Product counts are complete / partial /
failed; empty and unsupported counts are unchanged.

| Model | Complete / partial / failed before → after | render_precision | render_sliver records | render_damage records | Triangles before → after | Prep median ms before → after | Change |
|---|---|---:|---:|---:|---:|---:|---:|
| model_1_arc | 33,727 / 161 / 226 → 33,607 / 502 / 5 | 222 → 1 | 0 → 436 | 0 → 0 | 6,614,150 → 6,834,870 | 954.72 → 981.23 | +2.78% |
| model_190 | 110 / 18 / 0 → 109 / 19 / 0 | 0 → 0 | 0 → 4 | 0 → 0 | 14,476 → 14,476 | 9.23 → 9.71 | +5.15% |
| model_109 | 563 / 94 / 1 → 539 / 118 / 1 | 0 → 0 | 0 → 72 | 0 → 0 | 293,211 → 293,211 | 77.70 → 80.73 | +3.90% |
| model_93 | 465 / 69 / 0 → 455 / 79 / 0 | 0 → 0 | 0 → 53 | 0 → 0 | 1,370,775 → 1,370,775 | 133.63 → 139.42 | +4.34% |
| model_0_arc | 2,043 / 25 / 0 → 1,920 / 148 / 0 | 0 → 0 | 0 → 146 | 0 → 0 | 268,416 → 268,416 | 31.41 → 32.81 | +4.48% |
| model_0_structure | 149 / 0 / 0 → 149 / 0 / 0 | 0 → 0 | 0 → 0 | 0 → 0 | 37,288 → 37,288 | 7.43 → 7.66 | +3.04% |
| model_1_structure | 285 / 0 / 6 → 286 / 0 / 5 | 1 → 0 | 0 → 0 | 0 → 0 | 5,002 → 6,228 | 4.87 → 4.99 | +2.65% |
| model_2_arc | 509 / 36 / 0 → 505 / 40 / 0 | 0 → 0 | 0 → 5 | 0 → 0 | 797,796 → 797,796 | 171.64 → 175.98 | +2.53% |

Every baseline-published product remains on all eight models; failed counts do
not increase and triangle totals meet or exceed baseline. Each model passes
the preparation limit `max(5% of baseline, 2 ms)`. Arc retains all 33,888 baseline
products and all 221 recoveries. model_1_structure retains its additional recovery.
model_190's 5.15% increase is only 0.48 ms, below the 2 ms allowance.

## Canonical support and meshes

The independent full scan agrees with diagnostic occurrences. All corpus losses
fit the capped sliver classification; render_damage records and large-reversal
exclusions are zero across all eight models.

| Model | Collapsed triangles before → after | Reversed triangles before → after | Sliver triangles / products after |
|---|---:|---:|---:|
| model_1_arc | 7,546 → 7,060 | 89,112 → 84,727 | 91,787 / 436 |
| model_190 | 7 → 7 | 1 → 1 | 8 / 4 |
| model_109 | 249 → 247 | 2,389 → 2,386 | 2,633 / 72 |
| model_93 | 1,415 → 1,415 | 7,534 → 7,534 | 8,949 / 53 |
| model_0_arc | 97 → 97 | 501 → 501 | 598 / 146 |
| model_0_structure | 0 → 0 | 0 → 0 | 0 / 0 |
| model_1_structure | 0 → 0 | 0 → 0 | 0 / 0 |
| model_2_arc | 0 → 0 | 14 → 14 | 14 / 5 |

Fresh mesh checks on every model assert that the baseline product set is a subset
of the candidate, and compare immutable uploaded fields, normalized indices and
linear matrices. No baseline product is removed. Arc checks 3,503,271 common
vertices across 33,888 products; maximum restored-world displacement is
7.354736 μm, Z only. All 221 recovered products / 220,720 triangles match baseline
OBJ bidirectionally within 6.972286 μm, with maximum facet angle 1.218475° and
bounds error 6.835938 μm. Every recovered triangle has positive area.
The additional model_1_structure product / 1,226 triangles matches OBJ within
0.777347 μm. Opening #989425 still fails its source-at-P obligation and is excluded.

OBJ/MTL are byte-identical to baseline on all eight models. Native payloads,
meshes, complete OBJ/MTL exports and reports are deterministic at 1/2/8/32 workers
on all eight. Native preparation is
synchronous; the worker setting controls OBJ export. With forward-slash source
spelling and the same output basename, SHA-256 is:

- OBJ: `ffa342496be5549820b52b4731e29de5520d35d00278bb91ef17c86729cca533`
- MTL: `c4bee911061beee6d93cf4a71fec2a8a1f8e72527e51a049f603b74827e78e9b`

The 0.1 mm ceiling is positional, not a relative-thickness guarantee. The closed
0.2 mm foil can still render at 0.244140625 mm (+22.07%). Retained vertex normals
drive shading; use source/OBJ geometry when thin-feature accuracy matters.

## Reviewer reproductions

Every IFC in both reviewer folders was rerun in best effort, strict, GLB and
strict GLB, with and without normals, plus a combined 8 MiB batch. C/P/F means
complete / partial / failed. Native flags reproduce the reviewed frame; the
batch uses `0x5c8`, so frame changes can legitimately change its result.
The added closed-box and closed-panel fixtures cover P = 1 mm / thickness
0.4 mm and P = 5 cm / thickness 20 mm, respectively. Both retain a far primary
product so GLB cannot remove the collapse by centering only one product.

| Repro | Native flags (both layouts) | Native C/P/F | Strict | GLB C/P/F | Strict GLB | Combined batch C/P/F | Native details |
|---|---|---|---|---|---|---|---|
| pr327-rereview/floor-tilt.ifc | 0x1c8, 0xc8 | 2/0/0 | accept | 2/0/0 | accept | 2/0/0 | none |
| pr327-rereview/huge-area-rotated.ifc | 0x4c8, 0x5c8 | 2/1/0 | reject | 2/1/0 | reject | 2/1/0 | render_sliver |
| pr327-rereview/huge-area.ifc | 0x4c8, 0x5c8 | 2/1/0 | reject | 2/1/0 | reject | 2/1/0 | render_sliver |
| pr327-rereview/huge-large-loss.ifc | 0x4c8, 0x5c8 | 0/0/3 | reject | 0/0/3 | reject | 0/0/3 | render_precision |
| pr327-rereview/mapped-collapse.ifc | 0x4c8, 0x5c8 | 3/1/0 | reject | 3/1/0 | reject | 3/1/0 | render_damage |
| pr327-rereview/mapped-floor-tilt-P.ifc | 0x1c8, 0xc8 | 1/0/1 | reject | 1/0/1 | reject | 1/0/1 | render_precision |
| pr327-rereview/mapped-floor-tilt.ifc | 0x1c8, 0xc8 | 1/0/1 | reject | 1/0/1 | reject | 1/0/1 | render_precision |
| pr327-rereview/visible-collapse.ifc | 0x4c8, 0x5c8 | 2/1/0 | reject | 2/1/0 | reject | 2/1/0 | render_damage |
| pr327-adversarial/association.ifc | 0x188, 0x88 | 0/0/1 | reject | 0/0/1 | reject | 0/0/1 | render_precision |
| pr327-adversarial/closed-foil.ifc | 0x188, 0x88 | 1/0/0 | accept | 1/0/0 | accept | 1/0/0 | none |
| pr327-adversarial/nonuniform.ifc | 0x188, 0x88 | 0/0/1 | reject | 0/0/1 | reject | 1/0/0 | render_precision |
| pr327-adversarial/normal-tilt.ifc | 0x188, 0x88 | 0/0/1 | reject | 0/0/1 | reject | 1/0/0 | render_precision |
| pr327-adversarial/origin-collapse-foil.ifc | 0x4c8, 0x5c8 | 2/1/0 | reject | 2/1/0 | reject | 2/1/0 | render_damage |
| pr327-adversarial/origin-collapse.ifc | 0x4c8, 0x5c8 | 2/1/0 | reject | 2/1/0 | reject | 2/1/0 | render_sliver |
| pr327-adversarial/thin-foil-mm.ifc | 0x188, 0x88 | 1/0/0 | accept | 1/0/0 | accept | 1/0/0 | none |
| pr327-adversarial/thin-foil.ifc | 0x188, 0x88 | 1/0/0 | accept | 1/0/0 | accept | 1/0/0 | none |
| pr327-final/closed-box.ifc | 0x188, 0x88 | 1/0/1 | reject | 1/0/1 | reject | 1/0/1 | precision_loss |
| pr327-final/closed-panel.ifc | 0x188, 0x88 | 1/0/1 | reject | 1/0/1 | reject | 1/0/1 | precision_loss |
| pr327-final/visible-reversal.ifc | 0x4c8, 0x5c8 | 1/1/0 | reject | 1/1/0 | reject | 1/1/0 | render_damage |
| pr327-final/huge-area-third.ifc | 0x4c8, 0x5c8 | 2/1/0 | reject | 2/1/0 | reject | 2/1/0 | render_sliver |

The mapped floor tilt is excluded in every route, including the combined batch.
Both huge-area orderings now report partial sliver loss and strict rejects;
the native regression also covers the third cyclic ordering. visible-collapse
is partial render_damage with engine origin, never tolerance. The original
association, large-error and 45-degree tilt refusals remain intact in their
reviewed frames. The floor-tilt control and thin foils remain admitted where
their actual output passes the established gates.

## Viewer and converter

The architecture notice shows 33,607 complete / 163 partial / 5 failed,
12 unsupported, 32 fallbacks, and 339 with sub-resolution slivers; 180 affected
elements. The raw report remains 33,607 / 502 / 5. Of 436 sliver-bearing products,
97 also have other issues and correctly remain in the partial headline.
Tolerance-only elements are excluded from the affected headline. A model whose
only issues are tolerance-origin uses “Minor clean-up” and starts collapsed;
the surrounding accessible region and restore button use “Geometry notices”.
The converter uses the same separate sliver count. Truncated or overflowed
details are not treated as proof that tolerance is the only cause.

The clean-up section and guidance state the under-0.1-mm rule, distance from
the origin, and availability in IFC/file exports and source/OBJ geometry.
There are no unconditional harmlessness or normal-zoom visibility claims.
Default BCF exclusion remains, with a browser regression that exports zero BCF
topics for a tolerance-only model. No colours were added.

The expanded, monochrome 1440×900 architecture notice was saved to the requested
temporary `pr327-visuals/notice-headline.png` and opened for visual inspection:
the complete headline is legible and within the viewport. The PNG is not committed.
Owner visual review is still required before merge.

## Validation

- Zig fast and safe: `zig build test native-test`, 1,353 passed / three skipped
  in each; all targets pass. `test-wasm32` safe compiles.
- `zig build wasm`; frozen WASM install and skipped-Zig build; WASM suite:
  417 passed / eight skipped.
- Python: 250 passed / one skipped. .NET: 110,669 managed checks.
- Viewer frozen install and `bun run check`: lint, 262 unit tests / one skipped,
  production build and structural performance gate pass.
- Converter frozen install and `bun run check`: lint, three tests and production
  build pass.
- Installed Chrome: 12 passed / one optional four-model capture test skipped.
  Both real-model tests and the deployed model_190 test run. Architecture first
  frame 4.904 s, notice ready 118.8 ms, inspection 0.5 ms. BCF without snapshots
  takes 140.5 ms of measured work; bounded snapshot export 10.218 s. All first-frame,
  inspection, interaction, snapshot and BCF gates pass; no page errors.
- All eight native corpus/mesh checks and both reviewer folders rerun. Strict
  attribution, closed box/panel gates, mapped floor recovery, cyclic cancellation,
  visible-collapse classification and the quiet notice have regressions.

## Reproduction

Use absolute paths. Compile [the probe](../../../bench/render-precision.zig)
against each revision's `native_geometry.zig`:

```text
zig build-exe -O fast -lc --dep native -Mroot=<absolute-probe.zig> -Mnative=<absolute-native_geometry.zig> -femit-bin=<absolute-probe.exe>
```

A source-only `git archive bd23fe0 src` supplies baseline sources without LFS
copies. The [paired runner](../../../bench/render-precision.py) accepts a JSON
array of `{ "label": "model_1_arc", "path": "<absolute-read-only-input.ifc>",
"before_flags": "0x4f8", "after_flags": "0x4f8" }`; run with `--pairs 9`.
The third probe argument writes a canonical world mesh and uploaded fingerprints.
A fourth argument `strict` runs the strict contract.

The [mesh oracle](../../../bench/render-precision-mesh.py) checks baseline product
retention, immutable fields and oriented OBJ matching. The
[determinism harness](../../../bench/render-precision-determinism.py) checks
1/2/8/32 workers and OBJ/MTL identity. Both accept absolute input/output paths.
