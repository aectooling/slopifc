import argparse
import collections
import json
from pathlib import Path
import re

parser = argparse.ArgumentParser(description="Summarize locally generated CPU profiles.")
parser.add_argument("directory", type=Path, help="Directory containing base/candidate-{1,2}.cpuprofile and .json outputs")
root = parser.parse_args().directory

def normalized(name):
    name = re.sub(r'__(anon|struct)_\d+', r'__\1', name)
    for variant in ('buildSelectedReported__anon', 'buildSelected__anon', 'buildWithContext__anon'):
        name = name.replace(variant, 'build__normalized')
    name = name.replace('walkElementGroupedCore', 'walkElementGroupedImpl')
    return name

results = []
for key, number in [('base', 1), ('candidate', 1), ('candidate', 2), ('base', 2)]:
    profile = json.loads((root / f'{key}-{number}.cpuprofile').read_text())
    meta = json.loads((root / f'{key}-{number}.json').read_text())
    nodes = {node['id']: node for node in profile['nodes']}
    parents = {child: node['id'] for node in profile['nodes'] for child in node.get('children', [])}
    chains = {}
    for idx in nodes:
        chain = [idx]
        while chain[-1] in parents:
            chain.append(parents[chain[-1]])
        chains[idx] = chain
    phase_us = collections.Counter()
    self_us = collections.Counter()
    inclusive_us = collections.Counter()
    counts = collections.Counter()
    selected_samples = 0
    for idx, duration in zip(profile['samples'], profile['timeDeltas']):
        names = [nodes[item]['callFrame']['functionName'] for item in chains[idx]]
        if not any(name == 'wasm_abi.slopifc_wasm_prepare' for name in names):
            continue
        selected_samples += 1
        if any('IfcFile.loadFromRecordStore' in name for name in names):
            phase = 'projection'
        elif any('walkElementGrouped' in name for name in names):
            phase = 'grouped_geometry'
        elif any('prepared_geometry' in name and '.build' in name for name in names):
            phase = 'builder_setup_packing_and_teardown'
        else:
            phase = 'other_prepare'
        phase_us[phase] += duration
        name = normalized(names[0])
        self_us[name] += duration
        counts[name] += 1
        for ancestor in set(normalized(name) for name in names):
            inclusive_us[ancestor] += duration
    factor = meta['repeats'] * 1000
    row = {
        'key': key, 'round': number, 'prepare_median_ms_with_profiler': meta['prepare_median_ms'],
        'profiled_prepare_samples': selected_samples,
        'phase_ms_per_preparation': {name: duration / factor for name, duration in phase_us.items()},
        'self_ms_per_preparation': {name: duration / factor for name, duration in self_us.items()},
        'inclusive_ms_per_preparation': {name: duration / factor for name, duration in inclusive_us.items()},
        'self_sample_counts': counts,
    }
    results.append(row)

aggregate = {}
for key in ('base', 'candidate'):
    rows = [row for row in results if row['key'] == key]
    aggregate[key] = {}
    for field in ('phase_ms_per_preparation', 'self_ms_per_preparation', 'inclusive_ms_per_preparation'):
        names = {name for row in rows for name in row[field]}
        aggregate[key][field] = {name: sum(row[field].get(name, 0) for row in rows) / len(rows) for name in names}

comparison = {}
for field in ('phase_ms_per_preparation', 'self_ms_per_preparation', 'inclusive_ms_per_preparation'):
    names = set(aggregate['base'][field]) | set(aggregate['candidate'][field])
    comparison[field] = sorted([
        {'function_or_phase': name, 'base': aggregate['base'][field].get(name, 0),
         'candidate': aggregate['candidate'][field].get(name, 0),
         'delta_ms': aggregate['candidate'][field].get(name, 0) - aggregate['base'][field].get(name, 0)}
        for name in names
    ], key=lambda row: row['delta_ms'], reverse=True)

report = {'method': 'CPU sample timeDeltas attributed only to descendants of wasm_abi.slopifc_wasm_prepare; excludes open, JS descriptors, explicit GC and close. Average of two independent profiles per binary. Sampling estimates and profiled timings are attribution data, not paired regression measurements.',
          'profiles': results, 'aggregate': aggregate, 'comparison': comparison}
(root / 'analysis.json').write_text(json.dumps(report, indent=2))
for row in results:
    print(row['key'], row['round'], row['phase_ms_per_preparation'])
for field in ('phase_ms_per_preparation', 'self_ms_per_preparation'):
    print(field)
    for row in comparison[field][:18]:
        print(json.dumps(row))
