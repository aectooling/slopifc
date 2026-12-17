import json
import argparse
import pathlib
import subprocess

parser = argparse.ArgumentParser()
parser.add_argument('checkout', type=pathlib.Path)
ROOT = parser.parse_args().checkout.resolve()
OUT = ROOT / '.work' / 'quality-cli-smoke'
OUT.mkdir(parents=True, exist_ok=True)
EXE = ROOT / 'zig-out/bin/zigcconvert.exe'
FIXTURE = ROOT / 'src/slopifc/testing/curve-quality.ifc.txt'
BARE = OUT / 'bare.ifc'
BARE.write_text('\n'.join(line for line in FIXTURE.read_text().splitlines() if not line.startswith('#10=')))
results = []

def run(label, fixture, extension, args, expected):
    output = OUT / (label + '.' + extension)
    report = OUT / (label + '.report.json')
    command = [str(EXE), 'convert', str(fixture), '--output', str(output), *args]
    if expected != 'invalid':
        command += ['--geometry-report', str(report)]
    completed = subprocess.run(command, capture_output=True, text=True)
    record = dict(label=label, command=command, exit=completed.returncode,
                  stdout=completed.stdout, stderr=completed.stderr,
                  bytes=output.stat().st_size if output.exists() else None)
    if report.exists():
        record['report'] = json.loads(report.read_text())
    results.append(record)
    if expected == 'success':
        assert completed.returncode == 0, record
        assert output.stat().st_size > 0, record
    else:
        assert completed.returncode != 0, record
        if expected == 'cap':
            assert completed.returncode == 3, record
            assert record['report']['failure'] == 'resource_limit', record
        else:
            assert not output.exists(), record
    return record

fine = ['--curve-chord-error-metres', '0.0001']
cap = [*fine, '--curve-max-segments', '3']
for kind, fixture, formats in [('product', FIXTURE, ('obj', 'glb', 'step', 'dxf')),
                               ('bare', BARE, ('obj', 'step', 'dxf'))]:
    for extension in formats:
        normal = run(f'{kind}-{extension}-default', fixture, extension, [], 'success')
        refined = run(f'{kind}-{extension}-fine', fixture, extension, fine, 'success')
        # STEP recognizes the cylinder analytically; finer sampling need not
        # grow that representation. Mesh formats must gain geometry.
        if extension != 'step':
            assert refined['bytes'] > normal['bytes'], (normal, refined)
        run(f'{kind}-{extension}-cap', fixture, extension, cap, 'cap')

for label, extension, args in [
    ('zero', 'obj', ['--curve-chord-error-metres', '0']),
    ('nan', 'obj', ['--curve-chord-error-metres', 'nan']),
    ('angle-only', 'obj', ['--curve-max-angle-radians', '0.1']),
    ('json', 'json', fine),
    ('ifc', 'ifc', fine),
]:
    run(label, FIXTURE, extension, args, 'invalid')

(OUT / 'results.json').write_text(json.dumps(results, indent=2) + '\n')
print(json.dumps(dict(checks=len(results), success=True, report=str(OUT / 'results.json'))))
