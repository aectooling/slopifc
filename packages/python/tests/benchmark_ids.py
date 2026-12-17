"""Measure the native IDS ABI on the same 100k-row fixture as the worker SDK.

Pass the IFC and IDS produced by the WASM benchmark fixture generator.
"""

import argparse
from pathlib import Path
from statistics import median
from time import perf_counter
import slopifc
from slopifc.ids import compile_ids

if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("model", type=Path)
    parser.add_argument("ids", type=Path)
    args = parser.parse_args()
    program = compile_ids(args.ids.read_text())
    samples = []
    with slopifc.open_for_edit_bytes(args.model.read_bytes()) as model:
        assert model.get_state().entity_count == 100000
        for _ in range(7):
            start = perf_counter()
            report = model.run_ids(program)
            samples.append((perf_counter() - start) * 1000)
            assert len(report["specifications"]) == 20 and report["verdict"] == "pass"
            assert all(s["passedCount"] == 1000 for s in report["specifications"])
    print(f"native cold {samples[0]:.3f} ms, warm median {median(samples[1:]):.3f} ms")
    assert median(samples[1:]) < 50
