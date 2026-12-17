# codegen CLI — `python3 -m codegen --schema IFC4 --output ...`

from __future__ import annotations

import argparse
import os
import sys

from . import SCHEMAS, generate, load_schema


def main(argv: list[str] | None = None) -> int:
    p = argparse.ArgumentParser(
        prog="codegen",
        description="Generate a Zig schema module from an EXPRESS (.exp) schema.",
    )
    p.add_argument("--schema", help=f"Schema key: one of {sorted(SCHEMAS)}")
    p.add_argument("--output", "-o", help="Output .zig path")
    p.add_argument("--list", action="store_true", help="List bundled schemas and exit")
    args = p.parse_args(argv)

    if args.list:
        for k in sorted(SCHEMAS):
            print(f"{k}\t{SCHEMAS[k]}")
        return 0

    if args.schema is None or args.output is None:
        p.error("--schema and --output are required unless --list is used")

    try:
        text = generate(args.schema)
    except KeyError as e:
        print(f"error: {e}", file=sys.stderr)
        return 2

    out_dir = os.path.dirname(os.path.abspath(args.output))
    os.makedirs(out_dir, exist_ok=True)
    with open(args.output, "w", encoding="utf-8", newline="\n") as f:
        f.write(text)

    schema = load_schema(args.schema.upper())
    print(
        f"generated {args.output}: schema={schema.name} "
        f"entities={len(schema.entities)} types={len(schema.types)} "
        f"({len(text)} bytes)"
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
