# codegen — EXPRESS → Zig schema generator.

from __future__ import annotations

import os
from .express_parser import parse_file, Schema
from .templates import render

# Bundled EXPRESS schemas (key → .exp filename in schemas/).
SCHEMAS: dict[str, str] = {
    "IFC4X3_ADD2": "IFC4X3_ADD2.exp",  # IFC 4.3 ADD2
    "IFC4": "IFC4.exp",      # IFC4 ADD2 TC1
    "IFC2X3": "IFC2X3.exp",  # IFC2x3 TC1
}

_SCHEMA_DIR = os.path.join(os.path.dirname(__file__), "schemas")


def schema_path(schema_key: str) -> str:
    fname = SCHEMAS[schema_key.upper()]
    return os.path.join(_SCHEMA_DIR, fname)


def load_schema(schema_key: str) -> Schema:
    return parse_file(schema_path(schema_key))


def generate(schema_key: str) -> str:
    """Return the Zig source text for a bundled schema."""
    key = schema_key.upper()
    if key not in SCHEMAS:
        raise KeyError(f"unknown schema {schema_key!r}; known: {list(SCHEMAS)}")
    schema = load_schema(key)
    source = SCHEMAS[key]
    return render(schema, schema_key=key, source=source, banner=f"slopifc {key} schema")
