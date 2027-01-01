# Openings that remove nothing

A geometry report lists `opening_no_intersection` when an opening takes nothing
from its host. That is all the record says. [openings.py](openings.py) reads the
model with IfcOpenShell and measures why. It changes neither the model nor the
report, and it does not move, drop or reassign an opening.

## Use

Python needs `ifcopenshell` and `numpy`. Write a complete report, then explain it:

```sh
slopifc convert model.ifc --output model.glb \
  --geometry-report report.json --diagnostic-capacity 100000
python openings.py model.ifc report.json > openings.jsonl
```

The report names the first such opening of each product and counts the others.
The output has a line for **every** direct opening of those products. Its
`report` field tells them apart:

| `report` | Meaning |
| --- | --- |
| `named` | The report gives this opening's ID. |
| `counted` | It is also a miss, but is only in the report's count. |
| `not_reported` | It cuts the host. It is listed so that a wall can be judged as a whole. |
| `unknown` | The counts differ or an opening is `unresolved`, so it cannot be matched to the report. |

| `relation` | Evidence | What to do |
| --- | --- | --- |
| `separated` | `distance_m` is the gap between both surfaces. | Compare the position and host relationship with the authoring model. |
| `touching` | They meet within the tolerance and share no volume. | Check whether it should reach into this host or belongs to its neighbor. |
| `void_candidate` | Every sampled point has host material on both sides, the opening spans at least half of that gap, and its outline lies within the host. | The host seems to have this gap already. Confirm that it is the intended one. |
| `ambiguous` | Only part of it is like that, the gap is much wider, there are fewer than 27 samples, or the shared volume is too small to tell a cut from rounding. | Inspect both together. |
| `cuts` | `shared_volume_m3` is the overlap with the host. | Not a miss. |
| `unresolved` | `reason` names the problem. | Fix that first. |

`samples` is how many points inside the opening were tested. `enclosed` is the
share with material on both sides, and `filled` the share where the opening also
spans half of the gap. With 0 samples both are `null` and the row is `ambiguous`.
The fields are absent if the opening does not reach into the host's bounds.

`covered_by` lists openings of the same host that contain this one, including
exact duplicates. It is `null` if that was not checked. Duplicates that cut are
never misses: conversion tests each opening against the host before any cut.

The exit code is 0 if every product has as many misses as its report says and no
`unresolved` opening. It is 1 if one does not, and 2 if the input cannot be used.
That includes a failed, truncated or malformed report and an unreadable model,
even if the report has no misses.

## Limits

- `void_candidate` is a hint from samples on a 9 x 9 x 9 grid, or 27 x 27 x 27 for
  thin and slanted openings. It does not show that the gap was made for this
  opening. Half of the gap and 27 samples are chosen limits, not derived ones.
- Distances and volumes need closed meshes. Open, degenerate, non-manifold,
  duplicated, overlapping and self-intersecting ones are rejected. If the bounds
  of both are apart, the row is still `separated`, with `distance_at_least_m` and
  the `reason`. This covers the surfaces that IfcOpenShell returned.
- Comparisons are bounded for each product, not for the whole run. A mesh of more
  than 2,000 triangles is judged by its bounds or left `unresolved`. The time
  IfcOpenShell takes to read the model and build its meshes is not bounded.
- Mirrored placements are handled. Singular or scaled ones are `unresolved`.
- Curved shapes are compared as IfcOpenShell's default facets.
- IfcOpenShell has to support the schema. It refuses IFC4X2, for example.

## Results on 23 models

The inputs are the 23 files pinned in [slivers.jsonl](slivers.jsonl). They were
converted **after** `repair-geometry`, so they match its `repaired_sha256`. That
differs from the source's `sha256` for 16 of them. The reports come from a local
CLI built at the base commit `1a9de55`. That
binary and the models are not in the repository. Its SHA-256 is
`bd907368055c1225eef5d957ab218bdb89e5257e6a5f95457b4daf7562c418c3`. The meshes
come from IfcOpenShell 0.9.0.post1.

Nine models have misses: 547 on 428 products. The tool found the same number on
each of these products, and none of the openings was unresolved.

| Relation | Named | Named and counted |
| --- | ---: | ---: |
| `separated` | 292 | 322 |
| `touching` | 115 | 171 |
| `void_candidate` | 17 | 48 |
| `ambiguous` | 4 | 6 |
| Total | 428 | 547 |

Of the six `ambiguous` openings, two lie in a much wider gap. Two gave no sample,
because only a sliver of them reaches into the host's bounds. The other two have
material on both sides in only part of their samples.

Of the named `separated` openings, 283 have a measured gap above 1 mm. Another
eight have hosts with open meshes and are at least 1.1 m away by their bounds.
The same products have 236 openings that cut. No opening was covered by another,
so this set has no exact duplicates.

As a further check, IfcOpenShell's own kernel cut each host by one opening at a
time. This covered all 236 cuts and the 86 misses whose bounds overlap the host.
The removed volume matched `shared_volume_m3` within 5e-8 m³ in every case. To
repeat it, save this next to `openings.py` and pass the model and `openings.jsonl`:

```python
import json, sys
import ifcopenshell, ifcopenshell.geom as geom, numpy as np
from openings import volume_of

model = ifcopenshell.open(sys.argv[1])
rows = [r for r in map(json.loads, open(sys.argv[2])) if "shared_volume_m3" in r]
cut, whole = geom.settings(), geom.settings()
whole.set("disable-opening-subtractions", True)

def volume(element, settings):
    mesh = geom.create_shape(settings, element).geometry
    return volume_of(np.array(mesh.verts).reshape(-1, 3), np.array(mesh.faces).reshape(-1, 3))

# In memory only: hand all openings to a spare wall, then lend the host one at a time.
spare, errors = model.create_entity("IfcWall", ifcopenshell.guid.new()), []
for product in {r["product"] for r in rows}:
    host = model.by_id(product)
    voids = {v.RelatedOpeningElement.id(): v for v in host.HasOpenings}
    for void in voids.values():
        void.RelatingBuildingElement = spare
    for row in (r for r in rows if r["product"] == product):
        voids[row["opening"]].RelatingBuildingElement = host
        errors.append(abs(volume(host, whole) - volume(host, cut) - row["shared_volume_m3"]))
        voids[row["opening"]].RelatingBuildingElement = spare
print(len(errors), "openings, largest difference", max(errors, default=0), "m3")
```

The [tests](openings_test.py) generate their own models. With an executable they
also convert one and explain its report:

```sh
python openings_test.py --slopifc path/to/slopifc
```
