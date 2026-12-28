"""Model-independent IFC entity and STEP attribute declarations."""

from dataclasses import dataclass

from . import _lib
from .edit import _Keep, _call, _require, _schema_number


@dataclass(frozen=True)
class IfcAggregateInfo:
    """One aggregate dimension. An unbounded upper limit is None."""

    kind: str
    lower: int | None
    upper: int | None
    unique: bool


@dataclass(frozen=True)
class IfcAttributeInfo:
    """Declared IFC type name, resolved element kind and outermost-first dimensions."""

    name: str
    optional: bool
    derived: bool
    type_name: str
    kind: str
    aggregates: tuple[IfcAggregateInfo, ...]


@dataclass(frozen=True)
class IfcEntityInfo:
    """Uppercase entity and direct supertype names, with inherited STEP slots."""

    name: str
    abstract: bool
    supertype: str | None
    attributes: tuple[IfcAttributeInfo, ...]


def ifc_entity_info(type_name: str, schema: str = "IFC4") -> IfcEntityInfo | None:
    """Look up an entity case-insensitively, returning None if absent."""
    _require("schema inspection")
    keep = _Keep()
    name = keep.bytes(type_name)
    with _call(_lib.slopifc_native_edit_entity_info, _schema_number(schema), name.ptr, name.len) as result:
        entity = result.json()
    if entity is None:
        return None
    attributes = tuple(
        IfcAttributeInfo(
            field["name"], field["optional"], field["derived"], field["typeName"], field["kind"],
            tuple(IfcAggregateInfo(**dimension) for dimension in field["aggregates"]),
        )
        for field in entity["attributes"]
    )
    return IfcEntityInfo(entity["name"], entity["abstract"], entity["supertype"], attributes)


def ifc_attributes(type_name: str, schema: str = "IFC4") -> tuple[IfcAttributeInfo, ...] | None:
    """Inherited STEP slots in order, including derived (*) positions, or None for an unknown entity."""
    entity = ifc_entity_info(type_name, schema)
    return None if entity is None else entity.attributes
