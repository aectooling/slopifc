"""Issue #112 pipe chain, including input preparation and excluding publication."""
import argparse
from statistics import median
import time
import numpy as np
import slopifc
from slopifc.edit_values import Enumeration as E, Ref

guid = slopifc.generate_global_id


def run(n, builder):
    model = slopifc.create("IFC4", timestamp="2026-01-01T00:00:00Z")
    ids = model.bootstrap("Ports", length_prefix="MILLI", spatial={"site": "S", "building": "B", "storey": "G"}).created_ids.bootstrap
    with model.transaction() as tx:
        start = time.perf_counter()
        solid = tx.add_swept_solids({"profile_kinds": [1], "profile_parameters": [[50.0, 0, 0, 0]], "placements": [[0.0, 0, 0]], "kinds": [0], "directions": [[0.0, 0, 1]], "depths_or_angles": [1000.0]}).row_ids[0]
        items = tx.add_mapped_items({"body_context": ids.body_context, "items": [solid], "transforms": np.zeros((n, 3))}).row_ids
        at = np.zeros((n, 3))
        at[:, 2] = np.arange(n) * 1000.0
        made = tx.add_products({"type_names": ["IfcPipeSegment"] * n, "names": ["Pipe"] * n, "predefined_types": ["RIGIDSEGMENT"] * n, "containers": np.full(n, ids.storey, np.uint64),
                                "body_context": ids.body_context, "placements": at, "items": items, "item_offsets": np.arange(n + 1, dtype=np.uint64)})
        products = time.perf_counter() - start

        start = time.perf_counter()
        if builder:
            result = tx.add_ports({
                "owners": np.repeat(made.row_ids, 2),
                "owner_placements": np.repeat(made.placement_ids, 2),
                "positions": [(0., 0., 0.), (0., 0., 1000.)] * n,
                "names": ["In", "Out"] * n,
                "flow_directions": ["SINK", "SOURCE"] * n,
                "predefined_types": ["PIPE"] * (2 * n),
                "system_types": ["CHILLEDWATER"] * (2 * n),
                "connections": [(2 * i + 1, 2 * i + 2) for i in range(n - 1)],
            })
            assert len(result.row_ids) == 2 * n and len(result.connection_ids) == n - 1
        else:
            many = lambda rows: [Ref(i) for i in tx.create_typed_many(rows)]
            points = many([("IfcCartesianPoint", ([0.0, 0.0, z],)) for z in (0.0, 1000.0)])
            axes = many([("IfcAxis2Placement3D", (p, None, None)) for p in points])
            places = many([("IfcLocalPlacement", (Ref(int(p)), a)) for p in made.placement_ids for a in axes])
            ports = many([("IfcDistributionPort", (guid(), None, "In" if i % 2 == 0 else "Out", None, None, place, None, E("SINK" if i % 2 == 0 else "SOURCE"), E("PIPE"), E("CHILLEDWATER"))) for i, place in enumerate(places)])
            many([("IfcRelNests", (guid(), None, None, None, Ref(int(p)), ports[2 * i:2 * i + 2])) for i, p in enumerate(made.row_ids)])
            many([("IfcRelConnectsPorts", (guid(), None, None, None, ports[2 * i + 1], ports[2 * i + 2], None)) for i in range(n - 1)])
        links = time.perf_counter() - start
    model.close()
    return products, links


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--segments", nargs="+", type=int, default=[5000, 20000])
    parser.add_argument("--repeat", type=int, default=3)
    args = parser.parse_args()
    for n in args.segments:
        times = {False: [], True: []}
        for i in range(args.repeat):
            for builder in (bool(i % 2), not i % 2):
                products, ports = run(n, builder)
                times[builder].append(ports)
                print(n, "add_ports" if builder else "create_typed_many",
                      f"products {products:.3f}s ports {ports:.3f}s", flush=True)
        print(f"{2*n:,} ports median speedup {median(times[False])/median(times[True]):.2f}x")
