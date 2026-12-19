"""Compile IDS XML to the shared little-endian IDS1 format."""

from __future__ import annotations

import re
import struct
import xml.etree.ElementTree as ET

_KINDS = ("entity", "attribute", "property", "material", "classification", "partOf")
_RELATIONS = (
    "",
    "IFCRELAGGREGATES",
    "IFCRELNESTS",
    "IFCRELASSIGNSTOGROUP",
    "IFCRELCONTAINEDINSPATIALSTRUCTURE",
    "IFCRELVOIDSELEMENT",
    "IFCRELFILLSELEMENT",
)
_FIELDS = (
    ("name", "predefinedType"),
    ("name", "value"),
    ("propertySet", "baseName", "value"),
    ("value",),
    ("value", "system"),
    ("name", "predefinedType"),
)
_OPS = (
    "any",
    "simpleValue",
    "enumeration",
    "minInclusive",
    "maxInclusive",
    "minExclusive",
    "maxExclusive",
    "length",
    "minLength",
    "maxLength",
)
_VERSIONS = {"IFC2X3": 1, "IFC4": 2, "IFC4X3_ADD2": 4}


def _pattern(pattern):
    """Compile sequence, choice, repetition and Unicode scalar ranges."""
    if len(pattern) > 4096:
        return None
    pos = 0
    states = [[4, 0, 0, 0], [0, 0, 0, 0]]

    def take():
        nonlocal pos
        pos += 1
        return pattern[pos - 1]

    def char():
        nonlocal pos
        c = take()
        if c == "\\":
            c = take()
            if c in ("p", "P"):
                negated = c == "P"
                if take() != "{":
                    raise ValueError
                end = pattern.index("}", pos)
                block = pattern[pos:end]
                pos = end + 1
                if block == "IsBasicLatin":
                    return [(128, 0x10FFFF)] if negated else [(0, 127)]
                if block == "IsLatin-1Supplement":
                    return [(0, 127), (256, 0x10FFFF)] if negated else [(128, 255)]
                raise ValueError
            if c == "S":
                return [(0, 8), (11, 12), (14, 31), (33, 0x10FFFF)]
            if c == "s":
                return [(9, 10), (13, 13), (32, 32)]
            if c in "nrt":
                c = {"n": "\n", "r": "\r", "t": "\t"}[c]
            elif c not in r"\/|.-?*+{}()[]^$":
                raise ValueError
        return [(ord(c), ord(c))]

    def expr(depth):
        nonlocal pos
        if depth > 64:
            raise ValueError
        branches = []
        while True:
            nodes = []
            while pos < len(pattern) and pattern[pos] not in ")|":
                if pattern[pos] == "(":
                    pos += 1
                    node = expr(depth + 1)
                    if take() != ")":
                        raise ValueError
                elif pattern[pos] == "[":
                    pos += 1
                    neg = pattern[pos] == "^"
                    pos += neg
                    ranges = []
                    while pattern[pos] != "]":
                        if pattern[pos] == "[":
                            raise ValueError
                        r = char()
                        if pattern[pos] == "-" and pattern[pos + 1] != "]":
                            pos += 1
                            if pattern[pos] == "[":
                                raise ValueError
                            end = char()
                            if len(r) != 1 or len(end) != 1 or end[0][0] < r[0][0]:
                                raise ValueError
                            r = [(r[0][0], end[0][0])]
                        ranges.extend(r)
                    pos += 1
                    if not ranges:
                        raise ValueError
                    if neg:
                        inverse = []
                        lo = 0
                        for a, b in sorted(ranges):
                            if a > lo:
                                inverse.append((lo, a - 1))
                            lo = max(lo, b + 1)
                        if lo <= 0x10FFFF:
                            inverse.append((lo, 0x10FFFF))
                        ranges = inverse
                    node = ("ranges", ranges)
                elif pattern[pos] == "\\" and pattern[pos + 1 : pos + 2] in (
                    "d",
                    "D",
                    "w",
                    "W",
                ):
                    node = ("class", 5 + "dDwW".index(pattern[pos + 1]))
                    pos += 2
                elif pattern[pos] == ".":
                    pos += 1
                    node = ("dot",)
                else:
                    if pattern[pos] in "?*+{}]":
                        raise ValueError
                    node = ("ranges", char())
                q = pattern[pos : pos + 1]
                if q in ("+", "?", "*"):
                    pos += 1
                    node = ("repeat", node, int(q == "+"), 1 if q == "?" else None)
                elif q == "{":
                    m = re.match(r"\{([0-9]+)(?:,([0-9]*))?\}", pattern[pos:])
                    if not m:
                        raise ValueError
                    low = int(m[1])
                    high = low if m[2] is None else int(m[2]) if m[2] else None
                    if low > 512 or high is not None and not low <= high <= 512:
                        raise ValueError
                    pos += m.end()
                    node = ("repeat", node, low, high)
                nodes.append(node)
            branches.append(("seq", nodes))
            if pattern[pos : pos + 1] != "|":
                break
            pos += 1
        return ("alt", branches)

    def add(*state):
        if len(states) >= 512:
            raise ValueError
        states.append(list(state))
        return len(states) - 1

    steps = 0

    def emit(node, after):
        nonlocal steps
        steps += 1
        if steps > 4096:
            raise ValueError
        op = node[0]
        if op == "class":
            return add(node[1], after, 0, 0)
        if op == "dot":
            return add(2, after, 0, 0)
        if op == "seq":
            for item in reversed(node[1]):
                after = emit(item, after)
            return after
        if op == "repeat":
            _, item, low, high = node
            if high is None:
                loop = add(3, 0, after, 0)
                states[loop][1] = emit(item, loop)
                after = loop
            else:
                for _ in range(high - low):
                    after = add(3, emit(item, after), after, 0)
            for _ in range(low):
                after = emit(item, after)
            return after
        choices = (
            [add(1, after, lo, hi) for lo, hi in node[1]]
            if op == "ranges"
            else [emit(item, after) for item in node[1]]
        )
        start = choices[0]
        for choice in choices[1:]:
            start = add(3, start, choice, 0)
        return start

    try:
        ast = expr(0)
        if pos != len(pattern):
            return None
        states[0][1] = emit(ast, 1)
        return states
    except (ValueError, IndexError, RecursionError):
        return None


def compile_ids(xml: str) -> bytes:
    if (
        not isinstance(xml, str)
        or len(xml) > 8 * 1024 * 1024
        or re.search(r"<!DOCTYPE|<!ENTITY", xml, re.I)
    ):
        raise ValueError("invalid IDS XML")
    root = ET.fromstring(xml)
    namespace = root.tag.rpartition("}")[0]
    if namespace and namespace != "{http://standards.buildingsmart.org/IDS":
        raise ValueError("unexpected IDS namespace")
    for el in root.iter():
        if el.tag.rpartition("}")[0] not in (
            namespace,
            "{http://www.w3.org/2001/XMLSchema",
        ):
            raise ValueError("unexpected element namespace")
        el.tag = el.tag.rsplit("}", 1)[-1]
    if root.tag != "ids":
        raise ValueError("expected IDS")
    pool, strings = bytearray(), {}
    matchers, states, facets, specs = [[0, 0, 0, 0]], [], [], []

    def intern(s):
        if s not in strings:
            strings[s] = len(pool)
            encoded = s.encode()
            pool.extend(struct.pack("<I", len(encoded)))
            pool.extend(encoded)
        return strings[s]

    intern("")

    def matcher(element, integer=False):
        if element is None:
            return 0
        if len(matchers) >= 65536:
            raise ValueError("too many IDS matchers")
        (node,) = element
        start = len(matchers)
        if node.tag == "simpleValue" and not len(node):
            if integer and not re.fullmatch(r"[+-]?[0-9]+", node.text or ""):
                raise ValueError("invalid IDS integer literal")
            matchers.append([1, intern(node.text or ""), 0, 0])
        elif node.tag == "restriction" and len(node):
            if len(matchers) + len(node) > 65536:
                raise ValueError("too many IDS matchers")
            for clause in sorted(node, key=lambda c: c.tag != "enumeration"):
                value = clause.attrib["value"]
                if (
                    integer
                    and clause.tag == "enumeration"
                    and not re.fullmatch(r"[+-]?[0-9]+", value)
                ):
                    raise ValueError("invalid IDS integer literal")
                count = 0
                if clause.tag == "pattern":
                    fast = re.fullmatch(r"(\.\*)?([A-Za-z0-9 _-]+)(\.\*)?", value)
                    if fast and (fast[1] or fast[3]):
                        op = (12 if fast[3] else 11) if fast[1] else 10
                        arg = intern(fast[2])
                    else:
                        code = _pattern(value)
                        if code:
                            op, arg, count = 13, len(states), len(code)
                            if (len(states) + len(code)) * 16 > 8 * 1024 * 1024:
                                raise ValueError("IDS program exceeds size limit")
                            states.extend(code)
                        else:
                            op, arg = 14, intern(value)
                else:
                    op, arg = _OPS.index(clause.tag), intern(value)
                    if op < 2:
                        raise ValueError("invalid restriction")
                matchers.append([op, arg, count, 1])
            matchers[-1][3] = 0
        else:
            raise ValueError("invalid IDS matcher")
        return start

    def group(container):
        start = len(facets)
        for facet in container if container is not None else ():
            if len(facets) >= 8192:
                raise ValueError("too many IDS facets")
            kind = _KINDS.index(facet.tag)
            card = ("required", "optional", "prohibited").index(
                facet.get("cardinality", "required")
            )
            source = facet.find("entity") if kind == 5 else facet
            required = (
                ("name",)
                if kind in (0, 1, 5)
                else ("propertySet", "baseName")
                if kind == 2
                else ()
            )
            if source is None or any(source.find(key) is None for key in required):
                raise ValueError("missing facet parameter")
            if any(node.tag not in _FIELDS[kind] for node in source) or len(
                {node.tag for node in source}
            ) != len(source):
                raise ValueError("unexpected facet parameter")
            integer = kind == 2 and facet.get("dataType", "").upper() in (
                "INTEGER",
                "IFCINTEGER",
                "IFCPOSITIVEINTEGER",
            )
            args = [
                matcher(source.find(field), integer and field == "value")
                for field in _FIELDS[kind]
            ]
            extra = (
                _RELATIONS.index(facet.get("relation", ""))
                if kind == 5
                else intern(facet.get("dataType", ""))
            )
            facets.append([kind, card, *args, *([0] * (3 - len(args))), extra])
        return start, len(facets) - start

    for spec in root.findall("./specifications/specification"):
        if len(specs) >= 64:
            raise ValueError("too many IDS specifications")
        app = spec.find("applicability")
        if app is None:
            raise ValueError("missing applicability")
        mask = 0
        for version in spec.attrib["ifcVersion"].split():
            mask |= _VERSIONS[version]
        name = spec.attrib["name"]
        min_occurs = int(app.get("minOccurs", "1"))
        maximum = app.get("maxOccurs", "unbounded")
        max_occurs = 0xFFFFFFFF if maximum == "unbounded" else int(maximum)
        if not 0 <= min_occurs <= max_occurs <= 0xFFFFFFFF:
            raise ValueError("invalid IDS occurrence bounds")
        specs.append(
            [
                intern(spec.get("identifier", name)),
                intern(name),
                mask,
                min_occurs,
                max_occurs,
                *group(app),
                *group(spec.find("requirements")),
            ]
        )
    if not 0 < len(specs) <= 64 or len(facets) > 8192 or len(matchers) > 65536:
        raise ValueError("IDS table limits exceeded")
    tables = matchers, states, facets, specs
    output = bytearray(struct.pack("<4s6I", b"IDS1", 1, len(pool), *map(len, tables)))
    output.extend(pool)
    for table in tables:
        for row in table:
            output.extend(struct.pack("<" + "I" * len(row), *row))
    if len(output) > 8 * 1024 * 1024:
        raise ValueError("IDS program exceeds size limit")
    return bytes(output)


def run_ids(
    model,
    ids,
    *,
    max_failures=10000,
    work_budget=2**64 - 1,
    memory_limit=64 * 1024 * 1024,
    cancellation=None,
):
    """Evaluate XML or a compiled IDS1 program against an EditableFile."""
    from .edit import _borrow_token

    program = compile_ids(ids) if isinstance(ids, str) else bytes(ids)
    if len(program) > 8 * 1024 * 1024:
        raise ValueError("IDS program exceeds size limit")
    for value, bits in ((max_failures, 32), (work_budget, 64), (memory_limit, 32)):
        if isinstance(value, bool) or not isinstance(value, int) or not 0 <= value < 1 << bits:
            raise ValueError("invalid IDS limit")
    with (
        _borrow_token(cancellation) as token,
        model._call(
            "slopifc_native_ids_evaluate",
            program,
            len(program),
            max_failures,
            work_budget,
            memory_limit,
            token,
        ) as result,
    ):
        return result.json()
