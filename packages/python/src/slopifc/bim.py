"""Optional TypedDict inputs for EditableFile.execute_bim_command.

Use the command name in PascalCase, e.g. PlaceHostedDoor for place_hosted_door.
These construct ordinary dictionaries. See docs/python-bim.md for the full
command reference, units and output IDs.
"""

from typing import Literal, Sequence, TypedDict

from . import Entity
from .edit_values import Ref

EntityId = int | Entity | Ref
Point = tuple[float, float] | list[float]
Ring = Sequence[Point]
Color = tuple[float, float, float, float] | list[float]
RandomBytes = bytes | bytearray | memoryview | str
Justification = Literal["center", "left", "right"]
JoinMode = Literal["auto", "l_miter", "l_butt", "t_butt"]
SlabType = Literal["FLOOR", "ROOF", "LANDING", "BASESLAB", "NOTDEFINED"]


class _Entropy(TypedDict, total=False):
    random_bytes: RandomBytes


class _Creation(_Entropy, total=False):
    owner_history: EntityId


class _Body(_Creation, total=False):
    body_rgba: Color
    body_style_name: str


class _WallOptions(_Body, total=False):
    justification: Justification


class CreateStraightWall(_WallOptions):
    storey_id: EntityId
    start: Point
    end: Point
    base_z: float
    thickness: float
    height: float
    name: str


class _Wall(TypedDict):
    wall_id: EntityId


class UpdateWall(_Wall, total=False):
    start: Point
    end: Point
    base_z: float
    thickness: float
    height: float
    joints: Literal["keep", "part"]


class _JoinOptions(_Creation, total=False):
    mode: JoinMode
    max_extension: float
    min_angle_radians: float


class JoinWalls(_JoinOptions):
    wall_a_id: EntityId
    wall_b_id: EntityId


class UnjoinWall(_Wall):
    """Alternatively pass the wall ID directly."""


class ClipWallToRoof(_Wall):
    roof_id: EntityId


class UnclipWall(_Wall):
    """Alternatively pass the wall ID directly."""


class _Opening(_Wall, _Entropy):
    offset_along_wall: float
    width: float
    height: float
    frame_width: float
    frame_depth: float
    name: str


class _Window(_Opening):
    sill_height: float


class PlaceHostedWindow(_Window, total=False):
    frame_rgba: Color
    glass_rgba: Color


class PlaceHostedDoor(_Opening, total=False):
    sill_height: float
    frame_rgba: Color
    panel_rgba: Color


class _OpeningUpdate(TypedDict, total=False):
    offset_along_wall: float
    sill_height: float
    width: float
    height: float


class UpdateHostedWindow(_OpeningUpdate):
    window_id: EntityId


class UpdateHostedDoor(_OpeningUpdate):
    door_id: EntityId


class CreateStorey(_Creation):
    building_id: EntityId
    name: str
    elevation: float


class _Storey(TypedDict):
    storey_id: EntityId


class UpdateStorey(_Storey, total=False):
    elevation: float
    name: str


class _MoveOptions(_Entropy, total=False):
    keep: Literal["place", "height"]


class MoveToStorey(_Storey, _MoveOptions):
    """Keep world placement (default) or height above the storey.

    Owned parts and hosted openings follow. Output ids echo only the requested
    elements, in input order.
    """

    ids: Sequence[EntityId]


class SetContainer(_Entropy):
    """Assign elements to a spatial container while preserving world placement."""

    ids: Sequence[EntityId]
    container_id: EntityId


class SetType(_Entropy):
    """Assign a matching product type and refresh mapped occurrence shapes."""

    ids: Sequence[EntityId]
    type_id: EntityId


class SetMaterial(_Entropy):
    """Replace direct material associations of elements or element types."""

    ids: Sequence[EntityId]
    material_id: EntityId


class MoveElements(TypedDict):
    """Translate roots and owned dependents in world axes and project units.

    Output ids echo the roots. Each parted joint has relation_id, moved_id
    and outside_id. Both ends retain their cuts.
    """

    ids: Sequence[EntityId]
    by: tuple[float, float, float] | list[float]


class GridAxis(TypedDict):
    tag: str
    start: Point
    end: Point


class GridAxisUpdate(GridAxis, total=False):
    axis_id: EntityId


class _Grid(_Creation):
    container_id: EntityId
    name: str
    u_axes: Sequence[GridAxis]
    v_axes: Sequence[GridAxis]


class CreateGrid(_Grid, total=False):
    elevation: float


class _GridId(TypedDict):
    grid_id: EntityId


class UpdateGrid(_GridId, total=False):
    name: str
    elevation: float
    u_axes: Sequence[GridAxisUpdate]
    v_axes: Sequence[GridAxisUpdate]


class _Slab(_Storey, _Body):
    outline: Ring
    base_z: float
    thickness: float
    name: str


class CreateSlab(_Slab, total=False):
    voids: Sequence[Ring]
    predefined_type: SlabType


class _SlabId(TypedDict):
    slab_id: EntityId


class UpdateSlab(_SlabId, total=False):
    outline: Ring
    voids: Sequence[Ring]
    base_z: float
    thickness: float
    name: str


class AddSlabVoid(_SlabId):
    void_ring: Ring


class _Space(_Storey, _Body):
    outline: Ring
    height: float
    name: str


class CreateSpace(_Space, total=False):
    base_z: float
    long_name: str


class _SpaceId(TypedDict):
    space_id: EntityId


class UpdateSpace(_SpaceId, total=False):
    outline: Ring
    base_z: float
    height: float
    name: str
    long_name: str


class _Roof(_Storey, _Body):
    eave_z: float
    thickness: float
    name: str


class _SingleRoof(_Roof):
    outline: Ring


class CreateRoof(_SingleRoof, total=False):
    pitch_radians: float
    slope_direction: Point


class CreateGableRoof(_Roof):
    ridge_start: Point
    ridge_end: Point
    span: float
    pitch_radians: float


class _RoofId(TypedDict):
    roof_id: EntityId


class _RoofUpdate(_RoofId, total=False):
    eave_z: float
    thickness: float
    pitch_radians: float
    name: str


class UpdateRoof(_RoofUpdate, total=False):
    outline: Ring
    slope_direction: Point


class UpdateGableRoof(_RoofUpdate, total=False):
    ridge_start: Point
    ridge_end: Point
    span: float


class _CurtainWall(_Storey, _Creation):
    start: Point
    end: Point
    base_z: float
    height: float
    columns: int
    rows: int
    mullion_width: float
    mullion_depth: float
    transom_height: float
    panel_thickness: float
    name: str


class CreateCurtainWall(_CurtainWall, total=False):
    frame_rgba: Color
    glass_rgba: Color


class _CurtainWallId(TypedDict):
    curtain_wall_id: EntityId


class UpdateCurtainWall(_CurtainWallId, _Entropy, total=False):
    start: Point
    end: Point
    base_z: float
    height: float
    columns: int
    rows: int
    mullion_width: float
    mullion_depth: float
    transom_height: float
    panel_thickness: float
    name: str
