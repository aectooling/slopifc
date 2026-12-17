#!/usr/bin/env python3
"""Prepare IFC geometry, inspect instances, and export coloured OBJ/MTL files."""
from __future__ import annotations

import argparse
import sys
from collections import Counter
from pathlib import Path

import slopifc

from example_data import ROOT, DEFAULT_MODEL, materialize_model


def export_obj(geometry: slopifc.Geometry, path: Path) -> None:
    """Materialize placements and export right-handed Y-up, matching the CLI."""
    mtl = path.with_suffix(".mtl")
    with mtl.open("w", encoding="utf-8") as stream:
        for index, rgba in enumerate(geometry.materials.rgba):
            r, g, b, a = map(float, rgba)
            stream.write(f"newmtl material_{index}\nKd {r:.6g} {g:.6g} {b:.6g}\nd {a:.6g}\n\n")
    with path.open("w", encoding="utf-8") as stream:
        stream.write(f"# slopifc geometry, metres, Y-up, original world placement\nmtllib {mtl.name}\n")
        offset = 1
        for index in range(len(geometry.instances)):
            mesh = geometry.instance_mesh(index)
            row = int(geometry.instances.entity_indices[index])
            express_id = int(geometry.entities.express_ids[row])
            material = int(geometry.instances.material_indices[index])
            stream.write(f"\no IFC_{express_id}\nusemtl material_{material}\n")
            # Rotate IFC Z-up to OBJ Y-up, as in the native CLI serializer.
            # This preserves handedness, so triangle winding stays unchanged.
            for x, y, z in mesh.vertices:
                stream.write(f"v {x:.9g} {z:.9g} {-y:.9g}\n")
            if mesh.normals is not None:
                for x, y, z in mesh.normals:
                    stream.write(f"vn {x:.9g} {z:.9g} {-y:.9g}\n")
            for triangle in mesh.triangles:
                refs = [int(vertex) + offset for vertex in triangle]
                if mesh.normals is None:
                    stream.write("f " + " ".join(map(str, refs)) + "\n")
                else:
                    stream.write("f " + " ".join(f"{v}//{v}" for v in refs) + "\n")
            offset += len(mesh.vertices)


def preview(geometry: slopifc.Geometry, path: Path, *, model_name: str) -> None:
    """Optional PNG preview using the example uv environment."""
    import numpy as np
    import matplotlib
    matplotlib.use("Agg")
    import matplotlib.pyplot as plt
    from mpl_toolkits.mplot3d.art3d import Poly3DCollection
    from matplotlib.ticker import MaxNLocator

    fig = plt.figure(figsize=(8, 7), facecolor="#f5f6f8")
    ax = fig.add_subplot(projection="3d", facecolor="#f5f6f8")
    triangles = []
    colors = []
    for index in range(len(geometry.instances)):
        mesh = geometry.instance_mesh(index, world_coordinates=False)
        rgba = geometry.materials.rgba[int(geometry.instances.material_indices[index])]
        triangles.append(mesh.vertices[mesh.triangles])
        colors.append(np.tile(rgba, (len(mesh.triangles), 1)))
    if triangles:
        # Sort all faces together so whole-instance ordering cannot hide a facade.
        ax.add_collection3d(Poly3DCollection(
            np.concatenate(triangles), facecolors=np.concatenate(colors),
            linewidths=0, shade=True))
    low, high = geometry.model_bounds
    extent = high - low
    for setter, a, b in zip((ax.set_xlim, ax.set_ylim, ax.set_zlim), low, high):
        margin = max(float(b - a) * 0.1, 0.05)
        setter(float(a) - margin, float(b) + margin)
    ax.set_box_aspect([max(float(v), 0.1) for v in extent])
    ax.view_init(elev=38, azim=-60)
    ax.set(xlabel="X (m)", ylabel="Y (m)", zlabel="Z (m)")
    for axis in (ax.xaxis, ax.yaxis, ax.zaxis):
        axis.set_major_locator(MaxNLocator(nbins=3))
    mesh_label = "mesh" if len(geometry.geometries) == 1 else "meshes"
    ax.set_title(f"{model_name}\n{len(geometry.instances):,} instances · {len(geometry.geometries):,} unique {mesh_label}")
    fig.savefig(path, dpi=150, bbox_inches="tight")
    plt.close(fig)


def print_coverage(report: dict | None, *, failed: bool = False) -> None:
    if report is None:
        return
    stream = sys.stderr if failed else sys.stdout
    coverage = report["counts"]
    if failed:
        print(f"Observed before the failure ({report['mode']}): "
              f"{coverage['attempted_products']:,} products attempted; "
              f"{coverage['skipped_products']:,} skipped.", file=stream)
        print("No output file was produced. These counts may cover only part of the model.", file=stream)
    else:
        print(f"Geometry coverage ({report['mode']}): "
              f"{coverage['exported_products']:,}/{coverage['attempted_products']:,} products exported; "
              f"{coverage['skipped_products']:,} skipped", file=stream)
    print("Product outcomes: " + ", ".join(
        f"{name}: {count:,}" for name, count in coverage["products"].items()), file=stream)
    print(f"Fallbacks: {coverage['fallback_count']:,}", file=stream)
    if not failed and report["mode"] == "best_effort":
        print("Best-effort output may be incomplete; exported does not mean complete.", file=stream)


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("model", nargs="?", type=Path, default=DEFAULT_MODEL,
                        help=f"IFC file, defaults to {DEFAULT_MODEL.relative_to(ROOT)}")
    parser.add_argument("--output", type=Path, default=Path("geometry.obj"))
    parser.add_argument("--preview", type=Path, help="also render a PNG")
    parser.add_argument("--no-openings", action="store_true", help="disable opening subtraction")
    parser.add_argument("--strict", action="store_true", help="reject incomplete geometry instead of best effort")
    args = parser.parse_args()

    try:
        model_path = materialize_model(args.model)
    except ValueError as exc:
        parser.error(str(exc))

    print(f"File: {model_path}")
    with slopifc.open(model_path) as model:
        try:
            geometry = model.prepare_geometry(slopifc.GeometryOptions(
                coordinate_to_origin=True, subtract_openings=not args.no_openings,
                diagnostics="strict" if args.strict else "best_effort"))
        except slopifc.GeometryError as exc:
            print(f"Geometry preparation failed: {exc}", file=sys.stderr)
            print_coverage(exc.report, failed=True)
            raise SystemExit(1) from None
        print(f"{model.schema}: {len(model):,} IFC entities")
        print_coverage(geometry.report)
        counts = Counter()
        for index, express_id in enumerate(geometry.entities.express_ids):
            entity = model.by_id(int(express_id))
            counts[entity.type] += 1
            if index < 8:
                print(f"  #{entity.id}: {entity.type}, {entity.get_info().get('Name')!r}")
        print(f"Rendered IFC products: {len(geometry.entities):,}")
        print("Product types: " + ", ".join(f"{name}: {count}" for name, count in counts.most_common()))

    # Every array owns Python memory and remains usable after the file closes.
    print(f"Unique meshes: {len(geometry.geometries):,}")
    print(f"Instances: {len(geometry.instances):,}")
    print(f"Stored triangles: {sum(map(int, geometry.geometries.index_counts)) // 3:,}")
    print(f"Materials: {len(geometry.materials):,}")
    print(f"Rebasing origin, metres: {geometry.model_origin.tolist()}")
    export_obj(geometry, args.output)
    print(f"Wrote {args.output} and {args.output.with_suffix('.mtl')}")
    if args.preview:
        preview(geometry, args.preview, model_name=model_path.name)
        print(f"Wrote {args.preview}")


if __name__ == "__main__":
    main()
