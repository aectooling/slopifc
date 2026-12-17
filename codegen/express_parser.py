# express_parser.py — partial EXPRESS (.exp) parser for schema codegen.

from __future__ import annotations

import re
from dataclasses import dataclass, field


# ---------------------------------------------------------------------------
# AST
# ---------------------------------------------------------------------------

@dataclass
class Attribute:
    name: str
    base_type: str          # resolved leaf type name (e.g. "IfcLabel", "REAL", "IfcWall")
    optional: bool = False
    aggregate: str | None = None   # "LIST" | "SET" | "ARRAY" | None
    bound_lower: int | None = None
    bound_upper: int | None = None  # None == unbounded ("?")
    inverse: bool = False           # set for INVERSE attributes
    inverse_for: str | None = None  # the FOR <attr> of an inverse attr
    type_expression: str = ""       # complete RHS, separate from projection metadata


@dataclass
class Entity:
    name: str
    supertype: str | None = None    # direct parent entity, or None for a root
    abstract: bool = False
    oneof: list[str] = field(default_factory=list)  # declared concrete subtypes
    attributes: list[Attribute] = field(default_factory=list)   # own (non-inverse)
    inverse: list[Attribute] = field(default_factory=list)
    # Derived replacements keep inherited STEP positions; computed attributes
    # introduced in DERIVE have no positional slot and are not stored here.
    derived_redeclarations: list[tuple[str, str]] = field(default_factory=list)
    unique_rules: list[tuple[str | None, list[str]]] = field(default_factory=list)

    def is_root(self) -> bool:
        return self.supertype is None


@dataclass
class TypeDef:
    name: str
    kind: str                       # simple | alias | enum | select | aggregate
    base: str | None = None         # underlying type name
    enum_values: list[str] = field(default_factory=list)
    select_values: list[str] = field(default_factory=list)
    aggregate: str | None = None
    bound_lower: int | None = None
    bound_upper: int | None = None
    expression: str = ""            # retains nested aggregates and width/FIXED qualifiers


@dataclass
class Schema:
    name: str
    types: dict[str, TypeDef] = field(default_factory=dict)
    entities: dict[str, Entity] = field(default_factory=dict)
    inventory: dict[str, int] = field(default_factory=dict)

    def entity(self, name: str) -> Entity | None:
        # Case-insensitive: STEP files use UPPERCASE tokens (IFCWALL) but the
        # EXPRESS source and this AST use the original camel names (IfcWall).
        if name in self.entities:
            return self.entities[name]
        target = name.lower()
        for key, ent in self.entities.items():
            if key.lower() == target:
                return ent
        return None

    def all_entity_names(self) -> list[str]:
        return sorted(self.entities.keys())

    def all_type_names(self) -> list[str]:
        return sorted(self.types.keys())

    # --- inheritance helpers ------------------------------------------------

    def ancestors(self, name: str) -> list[str]:
        """Return [self, parent, grandparent, ...] up to a root.

        Case-insensitive on `name` (handles UPPERCASE STEP tokens)."""
        chain: list[str] = []
        cur: str | None = name
        seen: set[str] = set()
        while cur is not None and cur.lower() not in seen:
            seen.add(cur.lower())
            chain.append(cur)
            ent = self.entity(cur)
            cur = ent.supertype if ent else None
        return chain

    def is_a(self, instance_type: str, query_type: str) -> bool:
        """Subtype-aware isinstance check. Both names compared case-insensitively."""
        if instance_type.lower() == query_type.lower():
            return True
        for anc in self.ancestors(instance_type):
            if anc.lower() == query_type.lower():
                return True
        return False

    def own_attribute_count(self, name: str) -> int:
        ent = self.entity(name)
        return len(ent.attributes) if ent else 0

    def cumulative_attribute_count(self, name: str) -> int:
        """Total attributes inherited+self (own, non-inverse). Used to compute
        the absolute argument index of an entity's first own attribute in a
        STEP record."""
        total = 0
        for anc in reversed(self.ancestors(name)):  # root first
            ent = self.entity(anc)
            if ent:
                total += len(ent.attributes)
        return total

    def attributes_with_offset(self, name: str) -> list[tuple[int, Attribute]]:
        """[(absolute_index, attr)] for every own+inherited attribute of `name`,
        root-first. The index is the position in a STEP record's arg list."""
        out: list[tuple[int, Attribute]] = []
        idx = 0
        for anc in reversed(self.ancestors(name)):  # root .. self
            ent = self.entity(anc)
            if not ent:
                continue
            for a in ent.attributes:
                out.append((idx, a))
                idx += 1
        return out


# ---------------------------------------------------------------------------
# Comment stripping
# ---------------------------------------------------------------------------

def strip_comments(text: str) -> str:
    """Remove EXPRESS comments: nestable (* ... *) and line comments -- ... .

    Replaces removed text with spaces (not newlines stripped) so line numbers
    in error messages stay close. We keep newlines so line-based block
    scanning below still aligns."""
    out: list[str] = []
    i = 0
    n = len(text)
    depth = 0
    while i < n:
        if depth > 0:
            if text[i:i + 2] == "(*":
                depth += 1
                out.append("  ")
                i += 2
                continue
            if text[i:i + 2] == "*)":
                depth -= 1
                out.append("  ")
                i += 2
                continue
            out.append("\n" if text[i] == "\n" else " ")
            i += 1
            continue
        # not in a block comment
        if text[i:i + 2] == "(*":
            depth = 1
            out.append("  ")
            i += 2
            continue
        if text[i:i + 2] == "--":
            # line comment until newline
            j = text.find("\n", i)
            if j == -1:
                j = n
            out.append(" " * (j - i))
            i = j
            continue
        out.append(text[i])
        i += 1
    return "".join(out)


# ---------------------------------------------------------------------------
# Tokenizing into top-level blocks
# ---------------------------------------------------------------------------

# A keyword that starts a top-level declaration on its own line.
_BLOCK_START = re.compile(r"^(SCHEMA|TYPE|ENTITY|FUNCTION|RULE|END_SCHEMA)\b", re.I)


def _split_top_level(text: str) -> list[tuple[str, str]]:
    """Return [(kind, body_text), ...] for top-level blocks, skipping
    FUNCTION and RULE entirely."""
    lines = text.split("\n")
    blocks: list[tuple[str, str]] = []
    i = 0
    while i < len(lines):
        m = _BLOCK_START.match(lines[i].strip())
        if not m:
            i += 1
            continue
        kind = m.group(1).upper()
        if kind == "END_SCHEMA":
            i += 1
            continue
        if kind == "SCHEMA":
            blocks.append(("SCHEMA", lines[i]))
            i += 1
            continue
        # TYPE ... END_TYPE, ENTITY ... END_ENTITY, FUNCTION ... END_FUNCTION,
        # RULE ... END_RULE
        end_kw = {
            "TYPE": "END_TYPE",
            "ENTITY": "END_ENTITY",
            "FUNCTION": "END_FUNCTION",
            "RULE": "END_RULE",
        }[kind]
        start = i
        i += 1
        while i < len(lines) and not lines[i].strip().upper().startswith(end_kw):
            i += 1
        body = "\n".join(lines[start:i])  # excludes the END_* line
        i += 1
        if kind in ("TYPE", "ENTITY"):
            blocks.append((kind, body))
        # FUNCTION/RULE dropped
    return blocks


# ---------------------------------------------------------------------------
# Attribute type parsing
# ---------------------------------------------------------------------------

_AGG_RE = re.compile(
    r"(LIST|SET|ARRAY|BAG)\s*(?:\[\s*([^:\]]*)\s*:\s*([^:\]]*)\s*\])?\s*OF\s+(.+)",
    re.I,
)


def parse_attribute_type(raw: str) -> Attribute:
    """Parse the RHS of `Name : <type>;` into an Attribute (without a name).

    Examples:
      IfcLabel                         -> base=IfcLabel
      OPTIONAL IfcOwnerHistory         -> base=IfcOwnerHistory, optional
      LIST [1:?] OF IfcCartesianPoint  -> aggregate=LIST, base=IfcCartesianPoint
      OPTIONAL LIST [1:?] OF IfcReal   -> aggregate=LIST, optional, base=IfcReal
      SET [0:?] OF IfcRelAssigns       -> aggregate=SET
    """
    s = raw.strip()
    optional = False
    if s.upper().startswith("OPTIONAL "):
        optional = True
        s = s[len("OPTIONAL "):].strip()

    m = _AGG_RE.match(s)
    if m:
        kind = m.group(1).upper()
        lo = m.group(2)
        hi = m.group(3)
        base = m.group(4).strip().rstrip(";").strip()
        return Attribute(
            name="",
            type_expression=s.rstrip(";").strip(),
            base_type=_trim_base(base),
            optional=optional,
            aggregate=kind,
            bound_lower=_parse_bound(lo),
            bound_upper=_parse_bound(hi),
        )
    return Attribute(name="", base_type=_trim_base(s.rstrip(";").strip()), optional=optional,
                     type_expression=s.rstrip(";").strip())


def _trim_base(base: str) -> str:
    # Rare trailing bits like "AGGREGATE OF" already consumed; just clean.
    return base.strip().rstrip(";").strip()


def _parse_bound(tok: str | None) -> int | None:
    if tok is None or tok == "" or tok == "?":
        return None
    if tok == "'":
        return None  # the '?' written as a quoted token in some files
    try:
        return int(tok)
    except ValueError:
        return None


# ---------------------------------------------------------------------------
# ENTITY parsing
# ---------------------------------------------------------------------------

# A line that looks like an attribute declaration: `<ident> : <stuff>`
_ATTR_LINE = re.compile(r"^\s*([A-Za-z0-9_]+)\s*:\s*(.+)$")
_INVERSE_FOR = re.compile(r"FOR\s+([A-Za-z0-9_]+)\s*;?\s*$", re.I)
_SUBTYPE_OF = re.compile(r"SUBTYPE\s+OF\s*\(\s*([A-Za-z0-9_]+)", re.I)
_ONEOF = re.compile(r"ONEOF\s*\((.*)\)", re.I | re.S)


def parse_entity(body: str) -> Entity:
    """body starts with `ENTITY <Name>` and excludes the END_ENTITY line."""
    first = body.split("\n", 1)[0]
    name_m = re.match(r"\s*ENTITY\s+([A-Za-z0-9_]+)", first, re.I)
    assert name_m, f"bad entity header: {first!r}"
    name = name_m.group(1)
    lines = body.split("\n")

    # Find the first attribute line (a body line matching _ATTR_LINE that is NOT
    # a SUBTYPE/SUPERTYPE header clause). Everything before it is the header.
    header_parts: list[str] = [first]
    body_start = 1
    constraint_mode = False
    for idx in range(1, len(lines)):
        stripped = lines[idx].strip()
        up = stripped.upper()
        if up in ("UNIQUE", "WHERE", "DERIVE"):
            constraint_mode = True
        if constraint_mode:
            continue
        if up == "INVERSE":
            body_start = idx
            break
        # header clauses
        if up.startswith("ABSTRACT") or up.startswith("SUPERTYPE") or up.startswith("SUBTYPE"):
            header_parts.append(stripped)
            continue
        # a potential attribute line
        if _ATTR_LINE.match(lines[idx]):
            body_start = idx
            break
        # otherwise keep as header (continuation of a multi-line SUPERTYPE ONEOF)
        header_parts.append(stripped)

    header = " ".join(header_parts)
    supertype_m = _SUBTYPE_OF.search(header)
    supertype = supertype_m.group(1) if supertype_m else None
    abstract = bool(re.search(r"\bABSTRACT\b", header, re.I))
    oneof: list[str] = []
    om = _ONEOF.search(header)
    if om:
        oneof = [p.strip().rstrip(")") for p in om.group(1).split(",") if p.strip()]

    ent = Entity(name=name, supertype=supertype, abstract=abstract, oneof=oneof)

    # Walk the body: accumulate lines into a statement until ';', classify.
    mode = "own"  # "own" | "inverse" | "derive" | "unique" | "done"
    buf = ""
    for idx in range(body_start, len(lines)):
        raw_line = lines[idx]
        stripped = raw_line.strip()
        up = stripped.upper()
        if up == "INVERSE":
            _flush(ent, mode, buf)
            buf = ""
            mode = "inverse"
            continue
        if up in ("UNIQUE", "WHERE", "DERIVE"):
            _flush(ent, mode, buf)
            buf = ""
            mode = {"DERIVE": "derive", "UNIQUE": "unique", "WHERE": "done"}[up]
            continue
        if mode == "done":
            continue
        if not stripped:
            continue
        buf = (buf + " " + stripped).strip() if buf else stripped
        if buf.endswith(";"):
            _flush(ent, mode, buf)
            buf = ""
    _flush(ent, mode, buf)
    return ent


def _flush(ent: Entity, mode: str, buf: str) -> None:
    if not buf:
        return
    buf = buf.strip()
    if not buf.endswith(";"):
        if mode == "unique":
            raise ValueError(f"unterminated UNIQUE rule in {ent.name}: {buf}")
        return
    if mode == "unique":
        rule = re.fullmatch(r"(?:([A-Za-z_][A-Za-z0-9_]*)\s*:\s*)?(.+);", buf)
        if not rule:
            raise ValueError(f"unsupported UNIQUE rule in {ent.name}: {buf}")
        label, fields = rule.groups()
        references = [value.strip() for value in fields.split(",")]
        if not all(re.fullmatch(r"(?:SELF\s*\\\s*[A-Za-z_][A-Za-z0-9_]*\s*\.\s*)?[A-Za-z_][A-Za-z0-9_]*", value, re.I)
                   for value in references):
            raise ValueError(f"unsupported UNIQUE attribute in {ent.name}: {buf}")
        ent.unique_rules.append((label, references))
        return
    if mode == "derive":
        if re.match(r"SELF\b", buf, re.I):
            redeclaration = re.match(r"SELF\s*\\\s*([A-Za-z0-9_]+)\s*\.\s*([A-Za-z0-9_]+)\s*:\s*.+?\s*:=", buf, re.I)
            if not redeclaration:
                raise ValueError(f"unsupported derived redeclaration in {ent.name}: {buf}")
            ent.derived_redeclarations.append(redeclaration.groups())
        elif not _ATTR_LINE.match(buf) or ":=" not in buf:
            raise ValueError(f"unsupported derived declaration in {ent.name}: {buf}")
        return
    m = _ATTR_LINE.match(buf)
    if not m:
        return
    attr_name = m.group(1)
    type_rhs = m.group(2)
    if mode == "inverse":
        # Inverse attribute RHS is `<AGG> [a:b] OF <Entity> FOR <attr>` —
        # split off the FOR clause (it's metadata, not part of the type).
        fm = _INVERSE_FOR.search(type_rhs)
        attr_inverse_for = fm.group(1) if fm else None
        if fm:
            type_rhs = type_rhs[: fm.start()].strip()
        attr = parse_attribute_type(type_rhs)
        attr.name = attr_name
        attr.inverse = True
        attr.inverse_for = attr_inverse_for
        ent.inverse.append(attr)
        return
    attr = parse_attribute_type(type_rhs)
    attr.name = attr_name
    ent.attributes.append(attr)


# ---------------------------------------------------------------------------
# TYPE parsing
# ---------------------------------------------------------------------------

def parse_type(body: str) -> TypeDef:
    """body starts with `TYPE <Name> = ...` and excludes the END_TYPE line."""
    # Collapse the whole definition to one logical line (handles multi-line
    # ENUMERATION / SELECT). Keep newlines as spaces.
    flat = " ".join(part.strip() for part in body.split("\n") if part.strip())
    m = re.match(r"\s*TYPE\s+([A-Za-z0-9_]+)\s*=\s*(.+?);\s*$", flat, re.I | re.S)
    assert m, f"bad type header: {flat[:80]!r}"
    name = m.group(1)
    # WHERE rules follow the type declaration's first semicolon and are not
    # part of the underlying type expression.
    rhs = m.group(2).split(";", 1)[0].strip()

    up = rhs.upper()
    if up.startswith("ENUMERATION"):
        vals = re.findall(r"([A-Za-z0-9_]+)", rhs[rhs.find("(") + 1: rhs.rfind(")")])
        # drop the trailing OF token if present; ENUMERATION OF (a,b) -> find is fine
        vals = [v for v in vals if v.upper() != "OF"]
        return TypeDef(name=name, kind="enum", enum_values=_dedup(vals), expression=rhs)
    if up.startswith("SELECT"):
        vals = re.findall(r"([A-Za-z0-9_]+)", rhs[rhs.find("(") + 1: rhs.rfind(")")])
        vals = [v for v in vals if v.upper() != "WITH" and v.upper() != "FROM"]
        return TypeDef(name=name, kind="select", select_values=_dedup(vals), expression=rhs)
    agg = _AGG_RE.match(rhs)
    if agg:
        return TypeDef(
            name=name,
            kind="aggregate",
            aggregate=agg.group(1).upper(),
            bound_lower=_parse_bound(agg.group(2)),
            bound_upper=_parse_bound(agg.group(3)),
            base=_trim_base(agg.group(4)),
            expression=rhs,
        )
    # simple or alias. Strip a trailing length bound, e.g. STRING(255) -> STRING.
    base = _strip_length_bound(rhs.strip())
    return TypeDef(name=name, kind=_simple_or_alias(base), base=base, expression=rhs)


_SIMPLE_TYPES = {"REAL", "INTEGER", "NUMBER", "STRING", "BOOLEAN", "BINARY", "LOGICAL"}


def _simple_or_alias(rhs: str) -> str:
    return "simple" if rhs.strip().upper() in _SIMPLE_TYPES else "alias"


# A trailing EXPRESS length bound on a string/binary, optionally FIXED:
# `STRING(255)`, `BINARY(32)`, `STRING(22) FIXED`.
_LEN_BOUND = re.compile(r"\(\s*\d+\s*\)\s*(?:FIXED)?\s*$", re.I)


def _strip_length_bound(rhs: str) -> str:
    return _LEN_BOUND.sub("", rhs).strip()


def _dedup(xs: list[str]) -> list[str]:
    seen: set[str] = set()
    out: list[str] = []
    for x in xs:
        if x in seen:
            continue
        seen.add(x)
        out.append(x)
    return out


# ---------------------------------------------------------------------------
# Top-level parse
# ---------------------------------------------------------------------------

def parse_file(path: str) -> Schema:
    with open(path, "r", encoding="utf-8", errors="replace") as f:
        text = f.read()
    return parse_string(text)


def parse_string(text: str) -> Schema:
    clean = strip_comments(text)
    inventory_names = {
        "global_rules": "RULE",
        "functions": "FUNCTION",
        "procedures": "PROCEDURE",
        "where_sections": "WHERE",
        "unique_sections": "UNIQUE",
        "derive_sections": "DERIVE",
        "inverse_sections": "INVERSE",
    }
    schema = Schema(
        name="UNKNOWN",
        inventory={
            name: len(re.findall(rf"^\s*{keyword}\b", clean, re.I | re.M))
            for name, keyword in inventory_names.items()
        },
    )
    for kind, body in _split_top_level(clean):
        if kind == "SCHEMA":
            m = re.match(r"\s*SCHEMA\s+([A-Za-z0-9_]+)", body, re.I)
            if m:
                schema.name = m.group(1)
        elif kind == "TYPE":
            t = parse_type(body)
            schema.types[t.name] = t
        elif kind == "ENTITY":
            e = parse_entity(body)
            schema.entities[e.name] = e
    return schema


if __name__ == "__main__":
    import sys
    sch = parse_file(sys.argv[1])
    print(f"schema: {sch.name}")
    print(f"entities: {len(sch.entities)}")
    print(f"types: {len(sch.types)}")
    for ename in ("IfcRoot", "IfcWall", "IfcProject"):
        e = sch.entity(ename)
        if e:
            chain = " -> ".join(reversed(sch.ancestors(ename)))
            print(f"  {ename}: supertype={e.supertype} attrs={len(e.attributes)} "
                  f"chain={chain}")
