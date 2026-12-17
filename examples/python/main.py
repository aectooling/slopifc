#!/usr/bin/env python3
"""Parse an IFC file with slopifc and print a small model summary."""

from __future__ import annotations

import argparse
from collections import Counter
from pathlib import Path

import slopifc

from example_data import ROOT as REPO_ROOT, DEFAULT_MODEL, materialize_model


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "model",
        nargs="?",
        type=Path,
        default=DEFAULT_MODEL,
        help=f"IFC file to parse (default: {DEFAULT_MODEL.relative_to(REPO_ROOT)})",
    )
    parser.add_argument(
        "--path",
        action="store_true",
        help="read the model through slopifc.open() instead of open_bytes()",
    )
    args = parser.parse_args()

    try:
        model_path = materialize_model(args.model)
    except ValueError as exc:
        parser.error(str(exc))
    if args.path:
        model = slopifc.open(model_path)
    else:
        model = slopifc.open_bytes(model_path.read_bytes(), name=str(model_path))

    print(f"File: {model_path}")
    print(f"Schema: {model.schema}")
    print(f"Entities: {len(model):,}")

    counts = Counter(entity.is_a() for entity in model)
    print("\nTop entity types:")
    for type_name, count in counts.most_common(10):
        print(f"  {type_name:<32} {count:>6,}")

    walls = model.by_type("IfcWall")
    print(f"\nWalls ({len(walls)}):")
    for wall in walls[:10]:
        info = wall.get_info()
        print(
            f"  #{wall.id:<5} "
            f"GlobalId={info.get('GlobalId')!r} "
            f"Name={info.get('Name')!r}"
        )

    if walls:
        wall = model.by_id(walls[0].id)
        guid = wall.get_info().get("GlobalId")
        if guid:
            print(f"\nGUID lookup: {guid} -> {model.by_guid(guid)!r}")


if __name__ == "__main__":
    main()
