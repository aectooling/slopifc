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

| Openings | 0.2.3 | General solver | Triangles with general solver |
|---:|---:|---:|---:|
| 10 | 2 ms | 3 ms | 212 |
| 33 | 182 ms, wall lost | 4 ms | 672 |
| 100 | 545 ms, wall lost | 11 ms | 2,012 |
| 200 | 571 ms, wall lost | 26 ms | 4,012 |
| 1,000 | 590 ms, wall lost | 380 ms | 20,012 |
| 2,000 | 549 ms, wall lost | 366 ms, uncut and reported | 12 |

The general solver exceeds 64 MiB of scratch memory on the last wall.
Axis-aligned box hosts with separate rectangular through openings now use
one planar triangulation for both faces. Where rows share straight margins,
the triangulator sorts the holes and fills the strips between them directly.
Other layouts, including slots that reach one edge of the face, use the
general face triangulator. Recesses, overlapping cuts and cuts too
close to survive rounding use the general solver.

In the regular grid from [#88](https://github.com/aectooling/slopifc/issues/88),
2,000 and 4,000 openings produced 40,012 and 80,012 triangles. Both walls
had the expected volume, 625 and 1,250 m³ respectively. Preparation took
25 and 50 ms on Windows x64 with Zig 0.17.0 in ReleaseFast, median of five
runs using Python's default geometry options. Arranging 4,000 openings in
one row or one column gave the same volume and took 50 and 49 ms respectively.

When a wall still exceeds the limit, it keeps its uncut mesh with an
`opening_fallback` / `resource_limit` record, and strict preparation rejects it. With diagnostics off, Python's
`geometry.products.opening_fallbacks` still counts the affected wall once,
even when several cuts failed. The count also includes partially cut hosts
and openings that did not intersect their host.

## Slabs with many holes

A profile or a flat face with holes is triangulated by joining every hole to the
outline and cutting off ears. The search for the joins grows with the cube of the
number of holes, so above a fixed amount of work the triangulator of the boolean
evaluation takes over. It sweeps over the holes once. Both give the same area with
the same number of triangles; below that point nothing changed.

One slab, single-threaded, best of five runs in December 2026 (Windows x64,
ReleaseFast). A round hole of 0.1 m radius has 63 corners, in the brep 24. "Lost"
means that the slab was missing and reported, "filled" that it had lost its holes.

| Slab | Holes | Before | Now |
|---|---:|---:|---:|
| Profile with voids | 99 square | 13 ms | 13 ms |
| | 100 square | lost | 13 ms |
| | 1,000 square | lost | 29 ms |
| | 30 round | lost | 3 ms |
| | 1,000 round | lost | 366 ms |
| Opening elements | 1,000 square | lost | 34 ms |
| | 1,000 round | lost | 400 ms |
| Faceted brep | 1,000 square | filled | 65 ms |
| | 1,000 round | filled | 291 ms |

One face can have 100,000 corners, and the work for it is limited. How many
holes fit depends on their corners and their arrangement. Measured for one slab
with its holes in a square grid:

| Holes | Corners each | Profile cuts | Profile fails | Face cuts | Face fails |
|---|---:|---:|---:|---:|---:|
| Square | 4 | 5,000 | 6,000 | 5,041 | 6,084 |
| Round | 24 | 2,000 | 2,500 | 2,025 | 2,500 |
| Round | 63 | 1,330 | 1,369 | 1,225 | 1,296 |

Holes in few long rows reach the limit earlier: 5,000 slots of 0.1 m by 0.8 m in
rows of 500 are too many, in a square grid 6,000 fit. A concave outline can have
3,100 corners beside its holes, but not 3,200.

An extruded profile above the limit is left out with the reason
`resource_limit`. A face of a faceted element only loses its holes, which is
reported as `face_void_fallback`, and the other faces keep theirs. The working
memory of a face is freed after it and is apart from the memory of its product,
so one brep can have several such faces: 40 plates with 625 square holes each
fit, 60 do not.
That product limit is reached earlier in WebAssembly, where two plates with 1,024
round holes of 48 corners each are already lost.

On a tilted slab, rounding can make the caps of slots a few millimetres wide
invalid. Such a slab is left out as before when it has too many holes for the
first of the two searches.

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
evaluation checks that its operands and its result are closed. ISSUE_098 has 2,700
of them. The browser module was measured in Node 22 on the same machine.

| Model | | 0.2.3 | Now |
|---|---|---:|---:|
| ISSUE_098 | native | 0.55 s | 0.83 s |
| ISSUE_098 | browser module | 1.15 s | 1.30 s |
| ISSUE_129 | native | 1.23 s | 0.27 s |
| ISSUE_129 | browser module | 2.08 s | 0.41 s |
