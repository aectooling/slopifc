"""Generate factual template indices from unmodified buildingSMART release PSDs.
Run python scripts/generate-pset-templates.py [--download] from the viewer.
No third-party prose is copied into the generated index.
"""
import hashlib, io, json, re, sys, urllib.request, zipfile
from pathlib import Path
from xml.etree import ElementTree as ET

ROOT = Path(__file__).resolve().parents[1]
VENDOR = ROOT / 'vendor' / 'psd'
SETS = ['Wall', 'Slab', 'Column', 'Beam', 'Door', 'Window']
RELEASES = {'IFC2X3': 'IFC2x3/TC1/PSD/IfcSharedBldgElements/', 'IFC4': 'IFC4/ADD2_TC1/HTML/psd/', 'IFC4X3_ADD2': 'IFC4_3/HTML/annex-a-psd.zip'}
if '--download' in sys.argv:
    commit = json.load(urllib.request.urlopen('https://api.github.com/repos/buildingSMART/Standards-builds/commits/main'))['sha']
    base = f'https://raw.githubusercontent.com/buildingSMART/Standards-builds/{commit}/IFC/RELEASE/'
    manifest = {'repository': 'https://github.com/buildingSMART/Standards-builds', 'commit': commit, 'files': []}
    for release, path in RELEASES.items():
        archive = zipfile.ZipFile(io.BytesIO(urllib.request.urlopen(base + path).read())) if path.endswith('.zip') else None
        for name in SETS:
            filename = f'Pset_{name}Common.xml'
            url = base + path + ('' if archive else filename)
            data = archive.read(filename) if archive else urllib.request.urlopen(url).read()
            target = VENDOR / release / filename
            target.parent.mkdir(parents=True, exist_ok=True)
            target.write_bytes(data)
            manifest['files'].append({'file': f'{release}/{filename}', 'url': url, 'archiveEntry': filename if archive else None, 'sha256': hashlib.sha256(data).hexdigest()})
    (VENDOR / 'sources.json').write_text(json.dumps(manifest, indent=2) + '\n', encoding='utf-8')
    license_url = 'https://raw.githubusercontent.com/buildingSMART/IFC4.x-development/ifc4.3-main/LICENSE.md'
    (VENDOR / 'LICENSE.md').write_bytes(urllib.request.urlopen(license_url).read())

schema_source = (ROOT / '../../packages/wasm/src/core/schema-tables.ts').resolve().read_text(encoding='utf-8')
schemas = json.loads(schema_source.split('export const EDIT_SCHEMAS: Record<string, EditSchema> = ', 1)[1].strip())
result = {}
for release in RELEASES:
    schema = schemas[release]
    templates = []
    for file in sorted((VENDOR / release).glob('*.xml')):
        root = ET.fromstring(file.read_bytes())
        applicable = {x.text.upper() for x in root.findall('./ApplicableClasses/ClassName')}
        def matches(name):
            while name:
                if name in applicable: return True
                name = schema['entities'].get(name, ['', {}])[0]
            return False
        classes = [name for name in schema['entities'] if matches(name)]
        properties = []
        for prop in root.findall('./PropertyDefs/PropertyDef'):
            datatype = prop.find('./PropertyType/TypePropertySingleValue/DataType')
            enumeration = prop.find('./PropertyType/TypePropertyEnumeratedValue/EnumList')
            typename = datatype.get('type').strip() if datatype is not None else enumeration.get('name') if enumeration is not None else None
            kind = schema['wrappers'].get((typename or '').upper()) if datatype is not None else 'enumerated' if enumeration is not None else None
            properties.append({'name': prop.findtext('Name'), 'type': typename, 'kind': kind, 'supported': kind in ['string', 'real', 'integer', 'boolean', 'logical']})
        templates.append({'name': root.findtext('Name'), 'classes': classes, 'properties': properties})
    result[release] = templates
output = ROOT / 'src/lib/pset-templates.generated.json'
output.write_text(json.dumps(result, indent=2) + '\n', encoding='utf-8')
print(f'Generated {sum(map(len,result.values()))} release-specific templates')
