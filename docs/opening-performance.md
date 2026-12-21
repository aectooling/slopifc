# Opening and boolean performance

All openings of a host are cut in one evaluation, and so are chains of boolean
operations. [Boolean evaluation](internals.md#boolean-evaluation) describes the
method and its limits. The triangle count follows the shape of the result: a
rectangular hole through a wall adds 20 triangles, whichever other holes there are.

The measurements below are from December 2026 on Windows x64 with Zig 0.17.1 and
ReleaseSafe. They compare release 0.2.3 with the evaluation that replaced its
sequential cuts. Times cover preparing the render geometry on one thread, not
parsing.

## Walls with many openings

Four rows of separate rectangular openings with staggered positions, best of three
runs. Volumes agree with the exact value within 1e-6.

| Openings | 0.2.3 | Now | Triangles now |
|---:|---:|---:|---:|
| 10 | 3 ms | 5 ms | 212 |
| 33 | 311 ms, wall lost | 7 ms | 672 |
| 100 | 811 ms, wall lost | 18 ms | 2,012 |
| 200 | 787 ms, wall lost | 35 ms | 4,012 |
| 1,000 | 814 ms, wall lost | 493 ms | 20,012 |
| 2,000 | 771 ms, wall lost | 410 ms, uncut and reported | 12 |

The last wall exceeds the 64 MiB of scratch memory for one item. It keeps its
uncut mesh with an `opening_fallback` / `resource_limit` record, and strict
preparation rejects it.

## Sample models

Products from the public web-ifc sample models that needed the most triangles:

| Model | Product | 0.2.3 | Now |
|---|---|---:|---:|
| ISSUE_068 | #43810 | 77,954 | 636 |
| ISSUE_129 | #333923 | 78,938 | 1,720 |
| ISSUE_129 | #335218 | 72,014 | 1,624 |
| ISSUE_129 | #9094 | 40,746 | 492 |
| ISSUE_129 | #12381 | 32,964 | 3,892 |
| ISSUE_129 | #7526 | 25,188 | 2,024 |

Models with many small evaluations can take longer than before, because every
operand that is not convex is checked for overlaps with itself. ISSUE_098 went
from 0.75 s to 1.42 s. ISSUE_129 went from 1.67 s to 0.42 s.
