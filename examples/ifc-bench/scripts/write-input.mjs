import { readFileSync } from 'node:fs'

export const spec = JSON.parse(readFileSync(new URL('./write-spec.json', import.meta.url)))
export const scaffold = { owner: 5, position: 12, body: 14, project: 16, storeyPlacement: 21, storey: 22 }
export const productID = index => 100 + index
export const rename = index => 'Renamed ' + index
export const baseName = index => 'Fixture ' + index
export const productName = index => 'Product ' + index
export const position = index => [index % 400, Math.floor(index / 400), 0]
export const mapPosition = index => [index / 16, 0, 0]
export const extrusion = index => [2 + (index % 16) / 8, 1, 3 + (index % 8) / 4]
export const guid = index => index.toString(10).padStart(22, '0')

export function entropy(first, count) {
  const bytes = new Uint8Array(count * 16)
  const view = new DataView(bytes.buffer)
  for (let i = 0; i < count; i++) view.setUint32(i * 16 + 12, first + i)
  return bytes
}

export function mesh(index, width) {
  const points = []
  const triangles = []
  const round = width === 'f32' ? Math.fround : n => n
  const origin = index / 16
  const edge = 125
  const fraction = 1 / 12345
  for (let i = 0; i < 4 * edge; i++) {
    const step = i % edge
    const [x, y] = [[step, 0], [edge, step], [edge - step, edge], [0, edge - step]][Math.floor(i / edge)]
    points.push([round(origin + x * fraction), round(y * fraction), 0])
    const next = (i + 1) % (4 * edge)
    triangles.push([500, i, next], [501, next, i])
  }
  points.push([round(origin + edge * fraction / 2), round(edge * fraction / 2), 1])
  points.push([round(origin + edge * fraction / 2), round(edge * fraction / 2), -1])
  return { points, triangles }
}

export function fixture(schema, count = 0) {
  const rows = [
    "IFCPERSON($,'Writer',$,$,$,$,$,$)",
    "IFCORGANIZATION($,'Benchmark',$,$,$)",
    'IFCPERSONANDORGANIZATION(#1,#2,$)',
    "IFCAPPLICATION(#2,'1','IFC bench','ifc-bench')",
    'IFCOWNERHISTORY(#3,#4,$,.ADDED.,1767225600,$,$,1767225600)',
    'IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.)',
    'IFCSIUNIT(*,.AREAUNIT.,$,.SQUARE_METRE.)',
    'IFCSIUNIT(*,.VOLUMEUNIT.,$,.CUBIC_METRE.)',
    'IFCSIUNIT(*,.PLANEANGLEUNIT.,$,.RADIAN.)',
    'IFCUNITASSIGNMENT((#6,#7,#8,#9))',
    'IFCCARTESIANPOINT((0.,0.,0.))',
    'IFCAXIS2PLACEMENT3D(#11,$,$)',
    "IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-5,#12,$)",
    "IFCGEOMETRICREPRESENTATIONSUBCONTEXT('Body','Model',*,*,*,*,#13,$,.MODEL_VIEW.,$)",
    "IFCGEOMETRICREPRESENTATIONSUBCONTEXT('Axis','Model',*,*,*,*,#13,$,.GRAPH_VIEW.,$)",
    "IFCPROJECT('" + guid(16) + "',#5,'M4-E',$,$,$,$,(#13),#10)",
    'IFCLOCALPLACEMENT($,#12)',
    "IFCSITE('" + guid(18) + "',#5,'Site',$,$,#17,$,$,.ELEMENT.,$,$,$,$,$)",
    'IFCLOCALPLACEMENT(#17,#12)',
    "IFCBUILDING('" + guid(20) + "',#5,'Building',$,$,#19,$,$,.ELEMENT.,$,$,$)",
    'IFCLOCALPLACEMENT(#19,#12)',
    "IFCBUILDINGSTOREY('" + guid(22) + "',#5,'Storey',$,$,#21,$,$,.ELEMENT.,$)",
    "IFCRELAGGREGATES('" + guid(23) + "',#5,$,$,#16,(#18))",
    "IFCRELAGGREGATES('" + guid(24) + "',#5,$,$,#18,(#20))",
    "IFCRELAGGREGATES('" + guid(25) + "',#5,$,$,#20,(#22))",
  ].map((row, index) => '#' + (index + 1) + '=' + row + ';')
  const members = []
  for (let index = 0; index < count; index++) {
    const id = productID(index)
    const tail = schema === 'IFC2X3' ? '.ELEMENT.' : '.NOTDEFINED.'
    rows.push("#" + id + "=IFCBUILDINGELEMENTPROXY('" + guid(id) + "',#5,'" + baseName(index) + "',$,$,#21,$,$," + tail + ');')
    members.push('#' + id)
  }
  if (members.length) rows.push("#26=IFCRELCONTAINEDINSPATIALSTRUCTURE('" + guid(26) + "',#5,$,$,(" + members.join(',') + '),#22);')
  return [
    'ISO-10303-21;', 'HEADER;', "FILE_DESCRIPTION(('M4-E demo input'),'2;1');",
    "FILE_NAME('m4e.ifc','" + spec.timestamp + "',(''),(''),'','','');",
    "FILE_SCHEMA(('" + schema + "'));", 'ENDSEC;', 'DATA;', ...rows, 'ENDSEC;', 'END-ISO-10303-21;', '',
  ].join('\n')
}
