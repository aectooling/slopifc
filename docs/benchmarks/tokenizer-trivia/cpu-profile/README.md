# Default WASM preparation attribution

Raw benchmark data formerly stored here lives in git history at `36f882c/docs/benchmarks/tokenizer-trivia/cpu-profile/` (historical reference). Historical filenames below refer to that snapshot; write new raw output to an ignored directory or a CI artifact.

This is a local investigation of main `c78e547` against assembled integration
`b2fdccd`. It does not change production source. The exact unstripped artifacts
match the original paired controls; their hashes are checked by `profile.mjs`.

Four fresh Node 22.22.3 processes ran sequentially in the exclusive quiet window:
baseline 1, candidate 1, candidate 2, baseline 2. Each uses the baseline JavaScript
wrapper, `--no-liftoff --expose-gc`, one compiled module, 30 untimed model190
preparations, then 600 profiled preparations. Every preparation opens a fresh
model/instance, explicitly collects garbage before opening, disables opening
subtraction, and closes the model afterward. First/last full geometry hashes
match across all four runs.

The inspector sampling interval requested 200 microseconds. Actual sample
intervals vary; `analyze.py` sums the recorded `timeDeltas` only below
`wasm_abi.slopifc_wasm_prepare`. This excludes file opening, JavaScript descriptor
construction, explicit GC and model close from attributed time. Profiled wall
times include sampling overhead and are not a replacement for paired regression
controls. Estimates are averaged over both independent profiles per binary.

| Prepare subtree | Baseline ms | Integration ms | Difference ms |
|---|---:|---:|---:|
| Geometry projection | 2.7175 | 2.8671 | +0.1496 |
| Builder setup, packing and teardown | 0.7978 | 0.8494 | +0.0516 |
| Grouped geometry generation | 1.8280 | 1.8219 | -0.0061 |
| Other preparation | 0.0686 | 0.0424 | -0.0262 |

The strongest narrow hypothesis is tokenizer trivia inlining. Baseline
`TokenizerWithWhitespace(false).next` has a 2,840-byte body and no standalone
`skipTrivia` function. Integration has a 2,625-byte `next` and a 266-byte
`skipTrivia`. PR197 correctly reused that scanner before two aggregate peeks,
but its additional call sites appear to change LLVM's outlining decision.

The integrated standalone scanner accounts for 0.1664 and 0.1634 ms per
preparation in the two profiles. Tokenizer `next` inclusive time increases from
0.7651 to 0.8649 ms, so the change is more than relocation of samples to a new
name. An isolated one-keyword `pub inline fn skipTrivia` variant is proposed for
measurement; the existing empty-aggregate correctness checks must remain. These
samples do not yet prove that variant improves end-to-end preparation or explain
every remaining integration difference.

Reproduce from the integration checkout with `SLOPIFC_BASE`, `SLOPIFC_CAND`,
`SLOPIFC_MODEL`, and `SLOPIFC_OUTPUT` pointing at the exact built trees, model190,
and an output directory. Run `node --no-liftoff --expose-gc profile.mjs base 1`,
then `candidate 1`, `candidate 2`, and `base 2`. Run `python docs/benchmarks/tokenizer-trivia/cpu-profile/analyze.py OUTPUT_DIR`
with the directory containing the four `.cpuprofile` and `.json` pairs to
regenerate `analysis.json` there. To analyze the archived run without restoring
raw data into the tracked tree, extract it under ignored `bench/results/`:

```sh
mkdir -p bench/results/historical-profiles
git archive 36f882c docs/benchmarks/tokenizer-trivia/cpu-profile | tar -x -C bench/results/historical-profiles
python docs/benchmarks/tokenizer-trivia/cpu-profile/analyze.py bench/results/historical-profiles/docs/benchmarks/tokenizer-trivia/cpu-profile
```
