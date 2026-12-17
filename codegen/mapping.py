# mapping.py — EXPRESS type → Zig carrier/category for codegen.

from __future__ import annotations

from dataclasses import dataclass

from .express_parser import Schema, TypeDef


# EXPRESS simple type -> Zig carrier type + category.
SIMPLE_TO_ZIG: dict[str, tuple[str, str]] = {
    # (zig_type, category)
    "REAL": ("f64", "real"),
    "NUMBER": ("f64", "real"),       # NUMBER is the supertype of INTEGER+REAL; f64 holds both
    "INTEGER": ("i64", "integer"),
    "STRING": ("[]const u8", "string"),
    "BOOLEAN": ("bool", "boolean"),
    "BINARY": ("[]const u8", "binary"),
    "LOGICAL": ("ArgumentValue", "logical"),  # tri-state; reuse the late-bound union
}


# ---------------------------------------------------------------------------
# Resolved type
# ---------------------------------------------------------------------------

@dataclass
class Resolved:
    zig_type: str          # the carrier Zig type for a single value
    category: str          # real | integer | string | boolean | binary | logical
                           # | enum | select | entity | aggregate | unknown
    ref_name: str | None = None  # for entity/select: the named type (e.g. "IfcWall")
    agg_zig: str | None = None   # for aggregate: the Zig type for the whole list


def resolve(schema: Schema, type_name: str) -> Resolved:
    """Resolve a (possibly named) EXPRESS type to a Zig carrier + category.

    Walks TYPE aliases down to a simple type, an enumeration, a select, or an
    entity reference."""
    name = type_name.strip()
    up = name.upper()

    # 1. EXPRESS simple type
    if up in SIMPLE_TO_ZIG:
        zt, cat = SIMPLE_TO_ZIG[up]
        return Resolved(zig_type=zt, category=cat)

    # 2. Entity reference (capitalized Ifc* name in the entity table)
    if name in schema.entities:
        return Resolved(zig_type="u32", category="entity", ref_name=name)

    # 3. Defined TYPE
    td = schema.types.get(name)
    if td is None:
        # Unknown named type (e.g. a select member that's itself a type we
        # didn't capture). Treat as opaque late-bound value.
        return Resolved(zig_type="ArgumentValue", category="unknown", ref_name=name)

    if td.kind == "simple":
        zt, cat = SIMPLE_TO_ZIG.get((td.base or "").upper(), ("ArgumentValue", "unknown"))
        return Resolved(zig_type=zt, category=cat)

    if td.kind == "aggregate":
        inner = resolve(schema, td.base or "")
        # Lists of entity refs -> slice of u32; lists of reals -> []const f64; etc.
        return Resolved(
            zig_type=inner.zig_type,
            category="aggregate",
            ref_name=inner.ref_name or td.base,
            agg_zig=f"[]const {inner.zig_type}",
        )

    if td.kind == "enum":
        return Resolved(zig_type="ArgumentValue", category="enum", ref_name=name)

    if td.kind == "select":
        return Resolved(zig_type="u32", category="select", ref_name=name)

    if td.kind == "alias":
        return resolve(schema, td.base or "")

    return Resolved(zig_type="ArgumentValue", category="unknown", ref_name=name)


def carrier_for_attr(schema: Schema, attr) -> str:
    """The Zig return type for a getter over `attr` on a late-bound entity.

    Aggregates and enums/selects come back through the late-bound `list` /
    `enum_` ArgumentValue variants, so their getter returns ArgumentValue.
    Scalars map to their Zig carrier. Optional scalars can still be `$`
    (omitted) in the file, so scalar getters return an optional wrapper to
    stay sound."""
    if attr.aggregate:
        return "ArgumentValue"
    r = resolve(schema, attr.base_type)
    if r.category in ("real", "integer", "string", "boolean", "binary"):
        return f"?{r.zig_type}"
    # entity ref, select, enum, logical, unknown -> late-bound
    return "ArgumentValue"


def is_entity_ref(schema: Schema, type_name: str) -> bool:
    return resolve(schema, type_name).category == "entity"


def zig_default(cat: str) -> str:
    """A Zig literal for an unset value of a given category (used in docs)."""
    return {
        "real": "0.0",
        "integer": "0",
        "string": "\"\"",
        "boolean": "false",
    }.get(cat, "null")
