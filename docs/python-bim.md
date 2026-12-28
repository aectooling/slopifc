# Python BIM commands

Call `EditableFile.execute_bim_command(name, inputs, *, expected_revision=None, cancellation=None)`
on an [editable model](python.md#editing). Each command is one undoable edit.
The returned `BimResult` has an `output` dictionary of Express IDs and a
`mutation` with the revision and change information. Pass the revision you
read as `expected_revision` to reject stale edits.

If the edit succeeds but the native library cannot encode the IDs, `output`
is `{"committed": True, "encoding_error": True}`. The mutation still reports
the published revision. Inspect the updated model before making another
edit. Retrying the same command could duplicate it.

## Assign containers, types and materials

Pass distinct element IDs and a destination from the same editable model.
Each call is one undoable revision. Containment preserves world placement.
Mapped types refresh occurrence geometry and require an existing placement.

```python
model.set_container(wall_ids, upper_storey_id)
model.set_type(wall_ids, wall_type_id)
model.set_material(wall_ids, steel_id)
```

See [batch assignments](bim-assignments.md) for supported combinations and restrictions.

## Place a door, join two walls and save

```python
import slopifc
from slopifc import bim

with slopifc.create("IFC4") as model:
    seed = model.bootstrap("House", spatial=dict(site="Site", building="House", storey="Ground"))
    assert seed.created_ids is not None
    at = seed.created_ids.bootstrap
    assert at is not None and at.storey is not None
    storey_id = at.storey
    run = model.execute_bim_command

    def wall(start: bim.Point, end: bim.Point, name: str) -> int:
        inputs = bim.CreateStraightWall(
            storey_id=storey_id, start=start, end=end, base_z=0,
            thickness=0.3, height=2.5, name=name,
        )
        return run("create_straight_wall", inputs).output["wall_id"]

    a = wall((0, 0), (5, 0), "South")
    b = wall((5, 0), (5, 5), "East")
    door = run("place_hosted_door", bim.PlaceHostedDoor(
        wall_id=a, offset_along_wall=1, width=0.9, height=2.1,
        frame_width=0.05, frame_depth=0.08, name="Entrance",
    ))
    join = run("join_walls", {"wall_a_id": a, "wall_b_id": b},
               expected_revision=door.mutation.revision)
    door_id = door.output["door_id"]
    connection_id = join.output["connection_id"]
    data = model.save_buffered().bytes

with slopifc.open_for_edit_bytes(data) as model:
    assert model.by_id(door_id).Name == "Entrance"
    assert model.by_id(connection_id).is_a("IfcRelConnectsPathElements")
    changed = model.execute_bim_command("update_hosted_door", {"door_id": door_id, "width": 1.0})
    assert changed.output["door_id"] == door_id
```

## Reading the tables

- Use ordinary mappings or the [`slopifc.bim` TypedDicts](../packages/python/src/slopifc/bim.py).
  Each command has a matching type in PascalCase, such as `JoinWalls` for
  `join_walls`. Construct it with keywords or annotate a dictionary as
  `inputs: bim.JoinWalls`. These types give editors and static checkers field
  names and literal choices. At runtime they produce dictionaries. Unknown
  fields are rejected by the native API. Omit optional fields to use defaults
  on creation or keep existing values on update.
- Supply positive Express IDs as integers, `slopifc.Ref` values or entities
  from the model. Outputs are integers, with lists for plural ID fields.
  Names, tags and style names are strings.
- Lengths use **project length units** (metres with the default bootstrap,
  millimetres with `length_prefix="MILLI"`). Angles are **radians**. Use
  finite numbers and positive dimensions. Points are `(x, y)` tuples or
  two-element lists in the local plan of the storey or other container.
  `base_z` and `eave_z` are local heights. An `outline` or `void_ring` is a
  simple polygon with at least three distinct points, for example
  `[(0, 0), (5, 0), (5, 4), (0, 4)]`. Closing it by repeating the first
  point is optional.
- Each `*_rgba` takes four numbers in 0–1, in red, green, blue, opacity
  order. `body_style_name` requires `body_rgba` and allows style reuse.
  `owner_history` selects an IfcOwnerHistory by ID.
- Omit `random_bytes` to use OS entropy. For reproducible GlobalIds, pass
  distinct 16-byte blocks as `bytes`, `bytearray`, `memoryview` or a Base64
  string. A new join needs one block, hosted openings and gable roofs five
  each, and other creations two each except curtain walls. A curtain wall
  needs three blocks plus one per member and plate on creation, and one per
  newly created member or plate on update.

## Diagnosing a rejected command

Catch `slopifc.IfcEditError` and branch on `error.code`. The message identifies
the input to correct. For example, `create_straight_wall.thickness` expects a
finite number and `create_grid.u_axes[0].start` expects a two-number point.
Array indexes start at zero. The same paths appear in .NET
`IfcEditException.Message` for `ExecuteBimCommand`. A rejected command leaves
the revision unchanged.

If the entropy pool is too short, `error.required_random_bytes` gives the
minimum total byte count (`Details.RequiredRandomBytes` in .NET). For example,
a new curtain wall with four columns and two rows needs 448 bytes.

## Walls and connections

| Command | Required fields | Optional fields | Output IDs |
| --- | --- | --- | --- |
| `create_straight_wall` | `storey_id`, `start`, `end`, `base_z`, `thickness`, `height`, `name` | `justification`, `body_rgba`, `body_style_name`, `owner_history`, `random_bytes` | `wall_id` |
| `update_wall` | `wall_id` | `start`, `end`, `base_z`, `thickness`, `height` | `wall_id` |
| `join_walls` | `wall_a_id`, `wall_b_id` | `mode`, `max_extension`, `min_angle_radians`, `owner_history`, `random_bytes` | `wall_a_id`, `wall_b_id`, `connection_id` |
| `unjoin_wall` | `wall_id` | — | `wall_id` |
| `clip_wall_to_roof` | `wall_id`, `roof_id` | — | `wall_id` |
| `unclip_wall` | `wall_id` | — | `wall_id` |

- `justification` places the wall on the `"center"` (default), `"left"` or
  `"right"` of the line looking from `start` to `end`.
- Join `mode` is `"auto"` (default), `"l_miter"`, `"l_butt"` or `"t_butt"`.
  Automatic mode mitres corners and butts tees. For an explicit tee, wall A
  runs through the junction. `max_extension` defaults to twice the greater
  wall thickness. `min_angle_radians` defaults to π/12 and accepts 0 to π/2.
  `connection_id` identifies the IfcRelConnectsPathElements relationship.
- `unjoin_wall` and `unclip_wall` also accept a bare wall ID, for example
  `model.execute_bim_command("unjoin_wall", a)`.

## Hosted openings

| Command | Required fields | Optional fields | Output IDs |
| --- | --- | --- | --- |
| `place_hosted_window` | `wall_id`, `offset_along_wall`, `sill_height`, `width`, `height`, `frame_width`, `frame_depth`, `name` | `frame_rgba`, `glass_rgba`, `random_bytes` | `wall_id`, `opening_id`, `window_id` |
| `update_hosted_window` | `window_id` | `offset_along_wall`, `sill_height`, `width`, `height` | `wall_id`, `opening_id`, `window_id` |
| `place_hosted_door` | `wall_id`, `offset_along_wall`, `width`, `height`, `frame_width`, `frame_depth`, `name` | `sill_height`, `frame_rgba`, `panel_rgba`, `random_bytes` | `wall_id`, `opening_id`, `door_id` |
| `update_hosted_door` | `door_id` | `offset_along_wall`, `sill_height`, `width`, `height` | `wall_id`, `opening_id`, `door_id` |

Measure `offset_along_wall` from the wall start to the near edge of the
opening and `sill_height` from the wall base to its bottom. A door defaults
to a sill of zero. Keep the opening inside the wall and clear of other
openings. Use the door or window ID to update the filling element.

## Storeys and grids

| Command | Required fields | Optional fields | Output IDs |
| --- | --- | --- | --- |
| `create_storey` | `building_id`, `name`, `elevation` | `owner_history`, `random_bytes` | `storey_id` |
| `update_storey` | `storey_id` | `name`, `elevation` | `storey_id` |
| `create_grid` | `container_id`, `name`, `u_axes`, `v_axes` | `elevation`, `owner_history`, `random_bytes` | `grid_id`, `u_axis_ids`, `v_axis_ids` |
| `update_grid` | `grid_id` | `name`, `elevation`, `u_axes`, `v_axes` | `grid_id`, `u_axis_ids`, `v_axis_ids` |

A grid belongs to a site, building or storey and defaults to elevation zero.
Each axis list must be nonempty with unique tags within that direction.
Every `bim.GridAxis` requires `tag`, `start` and `end`, for example
`{"tag": "A", "start": (0, 0), "end": (0, 6)}`. On update, each supplied
list replaces the whole direction. Include the optional `axis_id` in a
`bim.GridAxisUpdate` to reuse an axis from that direction.

## Slabs and spaces

| Command | Required fields | Optional fields | Output IDs |
| --- | --- | --- | --- |
| `create_slab` | `storey_id`, `outline`, `base_z`, `thickness`, `name` | `voids`, `predefined_type`, `body_rgba`, `body_style_name`, `owner_history`, `random_bytes` | `slab_id` |
| `update_slab` | `slab_id` | `outline`, `voids`, `base_z`, `thickness`, `name` | `slab_id` |
| `add_slab_void` | `slab_id`, `void_ring` | — | `slab_id` |
| `create_space` | `storey_id`, `outline`, `height`, `name` | `base_z`, `long_name`, `body_rgba`, `body_style_name`, `owner_history`, `random_bytes` | `space_id` |
| `update_space` | `space_id` | `outline`, `base_z`, `height`, `name`, `long_name` | `space_id` |

Slab `predefined_type` is case-sensitive. Use `"FLOOR"` (default), `"ROOF"`,
`"LANDING"`, `"BASESLAB"` or `"NOTDEFINED"`. Supply `voids` as a list of
non-overlapping rings inside the outline. It defaults to an empty list on
creation. Supply `[]` to clear holes or use `add_slab_void` to append one.
Space `base_z` defaults to zero.

## Roofs

| Command | Required fields | Optional fields | Output IDs |
| --- | --- | --- | --- |
| `create_roof` | `storey_id`, `outline`, `eave_z`, `thickness`, `name` | `pitch_radians`, `slope_direction`, `body_rgba`, `body_style_name`, `owner_history`, `random_bytes` | `roof_id` |
| `update_roof` | `roof_id` | `outline`, `eave_z`, `thickness`, `pitch_radians`, `slope_direction`, `name` | `roof_id` |
| `create_gable_roof` | `storey_id`, `ridge_start`, `ridge_end`, `span`, `eave_z`, `thickness`, `pitch_radians`, `name` | `body_rgba`, `body_style_name`, `owner_history`, `random_bytes` | `roof_id`, `slab1_id`, `slab2_id` |
| `update_gable_roof` | `roof_id` | `ridge_start`, `ridge_end`, `span`, `eave_z`, `thickness`, `pitch_radians`, `name` | `roof_id`, `slab1_id`, `slab2_id` |

A single-plane roof defaults to zero pitch (flat). Its `slope_direction`
is an uphill XY vector, default `(1, 0)`, and must be nonzero for a slope.
For a gable, supply the ridge endpoints in plan, the full eave-to-eave
`span` perpendicular to the ridge and a positive pitch. Both kinds allow
a maximum pitch of 75° (`math.radians(75)`). The two gable slabs belong
to the returned IfcRoof.

## Curtain walls

| Command | Required fields | Optional fields | Output IDs |
| --- | --- | --- | --- |
| `create_curtain_wall` | `storey_id`, `start`, `end`, `base_z`, `height`, `columns`, `rows`, `mullion_width`, `mullion_depth`, `transom_height`, `panel_thickness`, `name` | `frame_rgba`, `glass_rgba`, `owner_history`, `random_bytes` | `curtain_wall_id`, `member_ids`, `plate_ids` |
| `update_curtain_wall` | `curtain_wall_id` | `start`, `end`, `base_z`, `height`, `columns`, `rows`, `mullion_width`, `mullion_depth`, `transom_height`, `panel_thickness`, `name`, `random_bytes` | `curtain_wall_id`, `member_ids`, `plate_ids` |

Use integer panel counts of 1–64 `columns` and 1–32 `rows`.
For positive bay widths, `(columns + 1) * mullion_width` must be less
than the distance between `start` and `end`. For positive bay heights,
`(rows + 1) * transom_height` must be less than `height`. Updates use
the existing dimensions for omitted fields.
`member_ids` identifies the frame members and `plate_ids` the panels.

## Native output compatibility

The dictionary includes **both** descriptive and native keys. Code reading
a native key still works. Code comparing or serializing the entire dictionary
will also see the additional keys.

| Commands | Descriptive key → native key |
| --- | --- |
| Place or update a door | `door_id` → `window_id` |
| Create or update a gable roof | `roof_id` → `wall_id`, `slab1_id` → `opening_id`, `slab2_id` → `window_id` |
| Join walls | `wall_a_id` → `wall_id`, `wall_b_id` → `opening_id`, `connection_id` → `window_id` |
| Storey, slab (including void), space and single-plane roof commands | `storey_id`, `slab_id`, `space_id` or `roof_id` → `id` |
| Unjoin, clip or unclip a wall | `wall_id` → `id` |

Straight wall creation and update keep zero placeholders for `opening_id`
and `window_id`. Window, grid and curtain wall commands already use descriptive
keys. Queries such as `model.execute_bim_query("recognize_wall", a)` return
the native result directly, without aliases or a new revision.
