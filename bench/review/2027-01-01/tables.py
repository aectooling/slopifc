"""Run against one checkout with 'zig build python' already completed."""
import argparse
import gc
import json
from pathlib import Path
from statistics import median
import sys
import time
import tracemalloc

HEADER = "ISO-10303-21;\nHEADER;\nFILE_SCHEMA(('IFC4'));\nENDSEC;\nDATA;\n"
FOOTER = "ENDSEC;\nEND-ISO-10303-21;\n"


def measure(model, rows, columns, expected, case, repeat):
    ids = list(range(1, rows + 1))
    samples = []
    for run in range(repeat + 2):
        gc.collect()
        tracing = run == repeat + 1
        if tracing:
            tracemalloc.start()
        start = time.perf_counter_ns()
        result = model.table(ids, columns)
        elapsed = (time.perf_counter_ns() - start) / 1e6
        if tracing:
            peak = tracemalloc.get_traced_memory()[1]
            tracemalloc.stop()
        elif run:
            samples.append(round(elapsed, 3))
        if result != {"id": ids, **{key: [value] * rows for key, value in expected.items()}}:
            raise ValueError(f"Unexpected table contents in {case}")
        del result
    print(json.dumps(dict(case=case, samples_ms=samples, median_ms=median(samples),
                          python_peak_bytes=peak)), flush=True)


def edit_lookups(slopifc, repeat):
    rows = 10_000
    body = "".join(f"#{i}=IFCWALL('{i:022d}',$,'Wall',$,$,$,$,$,.STANDARD.);\n"
                   for i in range(1, rows + 1))
    target = f"{rows:022d}"
    samples = []
    with slopifc.open_for_edit_bytes((HEADER + body + FOOTER).encode()) as model:
        if model.by_guid(target).id != rows:
            raise ValueError("Unexpected initial GlobalId lookup")
        for run in range(repeat + 1):
            start = time.perf_counter_ns()
            for step in range(20):
                model.set_attribute(1, "Name", f"Wall {run}-{step}")
                if model.by_guid(target).id != rows:
                    raise ValueError("Lookup changed after rename")
            if run:
                samples.append(round((time.perf_counter_ns() - start) / 1e6, 3))
    print(json.dumps(dict(case="20 edits and lookups", samples_ms=samples,
                          median_ms=median(samples))), flush=True)


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("checkout", type=Path)
    p.add_argument("--repeat", type=int, default=9)
    opts = p.parse_args()
    if opts.repeat < 1:
        p.error("repeat must be positive")
    sys.path.insert(0, str(opts.checkout.resolve() / "packages/python/src"))
    import slopifc

    edit_lookups(slopifc, opts.repeat)
    rows = 100_000
    body = "".join(f"#{i}=IFCDOOR('door',$,'Door',$,$,$,$,$,2.25,1.5,$,$,$);\n"
                   for i in range(1, rows + 1))
    with slopifc.open_bytes((HEADER + body + FOOTER).encode()) as model:
        for columns in ({2: "Door"}, {8: 2.25}, {2: "Door", 8: 2.25, 9: 1.5}):
            measure(model, rows, list(columns), columns, f"doors {list(columns)}", opts.repeat)

    # Repeated trailing columns isolate rescanning of a large preceding list.
    rows = 400
    refs = ",".join(f"#{i}" for i in range(500, 5501))
    body = "".join(f"#{i}=IFCRELCONTAINEDINSPATIALSTRUCTURE('a',$,'r',$,({refs}),#6000);\n"
                   for i in range(1, rows + 1))
    with slopifc.open_bytes((HEADER + body + FOOTER).encode()) as model:
        for count in (1, 2, 4, 8):
            measure(model, rows, [5] * count, {5: 6000}, f"references x{count}", opts.repeat)


if __name__ == "__main__":
    main()
