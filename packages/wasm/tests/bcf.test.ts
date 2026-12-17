import { spawnSync } from 'node:child_process'
import { fileURLToPath } from 'node:url'
import { describe, expect, it } from 'vitest'
import {
  readBcfArchive, writeBcfArchive, bcfCameraToViewer, viewerCameraToBcf, bcfClippingPlanesToViewer, viewerClippingPlanesToBcf,
  type BcfArchive, type BcfCamera, type BcfVisualization,
} from '../src/bcf/index.js'
import { parentLocalToProject, type IfcPoint3 } from '../src/core/coordinates.js'
import { readZip, writeZip } from '../src/bcf/zip.js'
import { parseXml, writeXml } from '../src/bcf/xml-tree.js'

const topicId = '00000000-0000-4000-8000-000000000001'
const viewId = '00000000-0000-4000-8000-000000000002'
const commentId = '00000000-0000-4000-8000-000000000003'
const date = '2026-12-06T11:00:00+08:00'
const utf8 = (s: string) => new TextEncoder().encode(s)
const decode = (b: Uint8Array | undefined) => new TextDecoder().decode(b)
const xyz: IfcPoint3 = [3.125, 4.25, 5.75]
function fixture(): BcfArchive {
  const component = { ifcGuid: 'a'.repeat(22), originatingSystem: 'Test <Tool>', authoringToolId: '42' }
  const visualization: BcfVisualization = {
    guid: viewId,
    components: {
      viewSetupHints: { spacesVisible: true, spaceBoundariesVisible: false, openingsVisible: true },
      selection: [component], visibility: { defaultVisibility: false, exceptions: [component] },
      coloring: [{ color: 'EE123456', components: [component] }, { color: 'ABCDEF', components: [{}] }],
    },
    orthogonalCamera: { kind: 'orthogonal', position: xyz, direction: [0, 0, -1], up: [1, 0, 0], viewToWorldScale: 17 },
    perspectiveCamera: { kind: 'perspective', position: xyz, direction: [0, 1, 0], up: [0, 0, 1], fieldOfView: 55 },
    lines: [{ startPoint: xyz, endPoint: [-1, 2, 3] }],
    clippingPlanes: [{ location: xyz, direction: [0, 0, 1] }],
    bitmaps: [{ format: 'JPG', reference: 'image.jpg', location: xyz, normal: [1, 0, 0], up: [0, 0, 1], height: 4.15 }],
  }
  return {
    version: '2.1', detailedVersion: '2.1', project: { projectId: 'P01', name: 'Project', extensionSchema: 'extensions.xml' },
    topics: [{
      guid: topicId, folder: topicId, topicType: 'Issue', topicStatus: 'Open', referenceLinks: ['a', 'b'],
      title: 'Issue & <door> 😀', priority: 'High', index: -2, labels: ['Doors', 'Coordination'],
      creationDate: date, creationAuthor: 'A', modifiedDate: date, modifiedAuthor: 'B', dueDate: date,
      assignedTo: 'C', stage: 'Design', description: 'line 1\nline 2',
      headerFiles: [{ ifcProject: component.ifcGuid, ifcSpatialStructureElement: component.ifcGuid, isExternal: true, filename: 'model.ifc', date, reference: 'ref' }],
      bimSnippet: { reference: 'snippet', referenceSchema: 'IFC4', snippetType: 'IFC', isExternal: false },
      documentReferences: [{ guid: commentId, referencedDocument: 'docs/ref', description: 'doc', isExternal: false }],
      relatedTopics: [commentId],
      comments: [{ guid: commentId, date, author: 'A', comment: 'text', viewpointGuid: viewId, modifiedDate: date, modifiedAuthor: 'B' }],
      viewpoints: [{ guid: viewId, index: 0, viewpointFile: 'viewpoint.bcfv', snapshotFile: 'snapshot.png', snapshot: Uint8Array.of(0, 1, 255), visualization }],
    }],
    extraEntries: new Map([
      ['extensions.xml', utf8('<ExtensionSchema/>')], [topicId + '/docs/ref', Uint8Array.of(255, 0, 188)],
      [topicId + '/image.jpg', Uint8Array.of(17, 3)], [topicId + '/snippet', utf8('snippet')],
    ]),
  }
}
const markup = topicId + '/markup.bcf', visinfo = topicId + '/viewpoint.bcfv'
async function modify(path: string, edit: (xml: string) => string) {
  const entries = await readZip((await writeBcfArchive(fixture())).bytes)
  entries.set(path, utf8(edit(decode(entries.get(path)))))
  return writeZip(entries)
}

describe('BCF 2.1 exchange', () => {
  it.each(['store', 'deflate'] as const)('round trips every standard field and binary attachment with %s', async compression => {
    const a = fixture()
    const { bytes, warnings } = await writeBcfArchive(a, { compression })
    expect(warnings).toEqual([])
    const header = new DataView(bytes.buffer)
    expect(header.getUint16(6, true)).toBe(0x800)
    expect(header.getUint16(8, true)).toBe(compression === 'store' ? 0 : 8)
    const restored = await readBcfArchive(bytes)
    expect(restored).toEqual(a)
    expect((await writeBcfArchive(restored, { compression })).bytes).toEqual(bytes)
  })

  it('reads a Python zipfile stream with descriptors, UTF-8 filenames and a comment', async () => {
    // Produced with ZIP_DEFLATED and a non-seekable output. Local CRC and size fields are zero.
    const bytes = Buffer.from('UEsDBBQACAAIAE2Lhl0AAAAAAAAAAAAAAAALAAAAYmNmLnZlcnNpb26zCUstKs7Mz1OA0p4ptkpGeoZK+nYAUEsHCKZ04akWAAAAGgAAAFBLAwQUAAgICABNi4ZdAAAAAAAAAAAAAAAAEAAAAHZlbmRvci9jYWbDqS50eHRLy6woKS1KBQBQSwcI7kDlBQkAAAAHAAAAUEsBAhQAFAAIAAgATYuGXaZ04akWAAAAGgAAAAsAAAAAAAAAAAAAAIABAAAAAGJjZi52ZXJzaW9uUEsBAhQAFAAICAgATYuGXe5A5QUJAAAABwAAABAAAAAAAAAAAAAAAIABTwAAAHZlbmRvci9jYWbDqS50eHRQSwUGAAAAAAIAAgB3AAAAlgAAAA8AYXJjaGl2ZSBjb21tZW50', 'base64')
    const a = await readBcfArchive(bytes)
    expect(a.version).toBe('2.1')
    expect(decode(a.extraEntries.get('vendor/café.txt'))).toBe('fixture')
    expect(await readBcfArchive((await writeBcfArchive(a, { compression: 'deflate' })).bytes)).toEqual(a)
  })

  it('normalizes colors, omits invalid IFC IDs and reports FOV clamping', async () => {
    const a = await readBcfArchive(await modify(visinfo, xml => xml.replace('>55<', '>42<').replace('EE123456', '#ee123456')))
    const v = a.topics[0]!.viewpoints![0]!.visualization!
    expect(v.perspectiveCamera!.fieldOfView).toBe(42)
    v.components!.selection![0]!.ifcGuid = 'bad'
    const result = await writeBcfArchive(a)
    expect(result.warnings.join('\n')).toMatch(/FieldOfView from 42 to 45/)
    expect(result.warnings.join('\n')).toMatch(/omitted invalid IfcGuid/)
    const xml = decode((await readZip(result.bytes)).get(visinfo))
    expect(xml).toContain('Color="EE123456"')
    expect(xml).toContain('<Selection><Component>')
    expect(xml).toContain('<FieldOfView>45</FieldOfView>')
    const importedInvalidGuid = await readBcfArchive(await modify(visinfo, xml => xml.replace('a'.repeat(22), 'bad')))
    expect('ifcGuid' in importedInvalidGuid.topics[0]!.viewpoints![0]!.visualization!.components!.selection![0]!).toBe(false)
    for (const badFov of [0, 1, 179, 180, -10]) {
      v.perspectiveCamera!.fieldOfView = badFov
      await expect(writeBcfArchive(a)).rejects.toThrow(/fov/)
    }
    v.perspectiveCamera!.fieldOfView = 55
    await expect(readBcfArchive(await modify(visinfo, xml => xml.replace('>55<', '>179<')))).rejects.toThrow(/fov/)
    await expect(readBcfArchive(await modify(markup, xml => xml.replace(topicId, 'bad')))).rejects.toThrow(/uuid/)
    a.topics[0]!.comments![0]!.guid = 'bad'
    await expect(writeBcfArchive(a)).rejects.toThrow(/uuid/)
  })

  it('recognizes namespaced BCF, preserving nested vendor nodes and attributes on request', async () => {
    const bytes = await modify(markup, xml => xml.replace(/<(\/?)([A-Z]\w*)/g, '<$1b:$2')
      .replace('<b:Markup>', '<b:Markup xmlns:b="urn:bcf" xmlns:v="urn:vendor">')
      .replace('<b:Topic ', '<b:Topic v:Rating="5" ')
      .replace('<b:Title>Issue', '<v:Title>vendor title</v:Title><b:Title>Is<v:Anchor/>sue'))
    const a = await readBcfArchive(bytes)
    expect(a.topics[0]!.title).toBe(fixture().topics[0]!.title)
    expect(a.topics[0]!.preservedXml?.size).toBeGreaterThan(0)
    const strict = decode((await readZip((await writeBcfArchive(a)).bytes)).get(markup))
    expect(strict).not.toContain('urn:vendor')
    const preserved = (await writeBcfArchive(a, { preserveUnknownXml: true })).bytes
    expect(decode((await readZip(preserved)).get(markup))).toContain('<v:Title>vendor title</v:Title><b:Title>Is<v:Anchor/>sue')
    expect(await readBcfArchive(preserved)).toEqual(a)
    expect((await readBcfArchive(await modify(visinfo, xml => xml.replace('<VisualizationInfo ', '<VisualizationInfo xmlns="urn:bcf" '))))
      .topics[0]!.viewpoints![0]!.visualization!.lines).toHaveLength(1)
  })

  it('decodes UTF-16 XML and preserves a project extension with no Project element', async () => {
    const xml = '<?xml version="1.0" encoding="UTF-16"?><Version VersionId="2.1"><DetailedVersion>例</DetailedVersion></Version>'
    const entries = new Map([['bcf.version', new Uint8Array(Buffer.from('\uFEFF' + xml, 'utf16le'))],
      ['project.bcfp', utf8('<ProjectExtension><ExtensionSchema/></ProjectExtension>')]])
    const archive = await readBcfArchive(await writeZip(entries))
    expect(archive.detailedVersion).toBe('例')
    expect(archive.project).toEqual({ extensionSchema: '' })
    expect(await readBcfArchive((await writeBcfArchive(archive)).bytes)).toEqual(archive)
  })

  it('omits empty optional lists while retaining the required Visibility element', async () => {
    const a = fixture()
    a.topics[0]!.headerFiles = []
    const v = a.topics[0]!.viewpoints![0]!.visualization!
    v.components = { selection: [], visibility: { exceptions: [] }, coloring: [] }
    v.lines = []
    const entries = await readZip((await writeBcfArchive(a)).bytes)
    expect(decode(entries.get(markup))).not.toContain('<Header')
    expect(decode(entries.get(visinfo))).toContain('<Components><Visibility/></Components>')
    expect(decode(entries.get(visinfo))).not.toContain('<Lines')
  })

  it('rejects unsupported versions, missing visibility, unsafe links and sequence errors', async () => {
    await expect(readBcfArchive(await modify('bcf.version', xml => xml.replace('VersionId="2.1"', 'VersionId="3.0"')))).rejects.toThrow(/Unsupported BCF version: 3.0/)
    await expect(readBcfArchive(await modify(visinfo, xml => xml.replace(/<Visibility .*?<\/Visibility>/, '')))).rejects.toThrow(/missing Visibility/)
    await expect(readBcfArchive(await modify(markup, xml => xml.replace('snapshot.png', '../escape')))).rejects.toThrow(/unsafe path/)
    await expect(readBcfArchive(await modify(markup, xml => xml.replace('</Title>', '</Title><Title/>')))).rejects.toThrow(/sequence/)
  })
})

describe('bounded ZIP', () => {
  const oneEntry = (data = utf8('hello!'), compression: 'store' | 'deflate' = 'store') => writeZip(new Map([['abcdefg', data]]), { compression })
  it.each(['../evil', '/absxxx', 'C:\\absx', '\\absxxx', 'nul\0xxx'])('rejects unsafe path %j on both boundaries', async name => {
    await expect(writeZip(new Map([[name, new Uint8Array()]]))).rejects.toThrow(/unsafe path/)
    const bytes = await oneEntry()
    const central = new DataView(bytes.buffer).getUint32(bytes.length - 6, true)
    bytes.set(utf8(name), 30)
    bytes.set(utf8(name), central + 46)
    await expect(readZip(bytes)).rejects.toThrow(/unsafe path/)
  })
  it('rejects duplicate normalized names on read and write', async () => {
    const entries = new Map([['a/b', utf8('first')], ['a\\b', utf8('second')]])
    await expect(writeZip(entries)).rejects.toThrow(/duplicate/)
    entries.delete('a\\b')
    entries.set('a/c', utf8('more'))
    const bytes = await writeZip(entries)
    // Mutate the final byte of the second filename in each header.
    const second = 30 + 3 + 5
    const central = new DataView(bytes.buffer).getUint32(bytes.length - 6, true)
    bytes[second + 32] = bytes[central + 49 + 48] = 98
    await expect(readZip(bytes)).rejects.toThrow(/duplicate/)
  })
  it('checks actual CRC, declared limits, and actual streamed output', async () => {
    const damaged = await oneEntry()
    damaged[37] = 0
    await expect(readZip(damaged)).rejects.toThrow(/CRC32 mismatch/)
    for (const [size, error] of [[33 * 1024 * 1024, /size limit/], [9000, /ratio/], [3, /exceeds declared size/]] as const) {
      const bytes = await oneEntry(utf8('hello!'), 'deflate')
      const view = new DataView(bytes.buffer)
      view.setUint32(22, size, true)
      view.setUint32(view.getUint32(bytes.length - 6, true) + 24, size, true)
      await expect(readZip(bytes)).rejects.toThrow(error)
    }
  })
  it('bounds the number and total size of entries before writing payloads', async () => {
    const empty = new Uint8Array()
    const entries = new Map(Array.from({ length: 10_001 }, (_, i) => [String(i), empty] as const))
    await expect(writeZip(entries)).rejects.toThrow(/entry count limit/)
    const data = new Uint8Array(32 * 1024 * 1024)
    await expect(writeZip(new Map(['a', 'b', 'c', 'd', 'e'].map(key => [key, data])))).rejects.toThrow(/size limit/)
    const bytes = await writeZip(new Map([['compressible', data.subarray(0, 100_000)]]), { compression: 'deflate' })
    expect(new DataView(bytes.buffer).getUint16(8, true)).toBe(0)
    expect((await readZip(bytes)).get('compressible')!.length).toBe(100_000)
  })
})

describe('bounded XML 1.0', () => {
  it.each(['<!DOCTYPE x><x/>', '<!ENTITY x "value"><x/>', '<x>&vendor;</x>', '<x>&#0;</x>', '<x>&#xD800;</x>',
    '<x>&#xDFFF;</x>', '<x>&#x110000;</x>', '<x>&#xFFFE;</x>', '<x>a]]>b</x>', '<p:x/>',
    '<x a="1" a="2"/>', '<a/><b/>', '<a></A>', '<x><!--bad--comment--></x>', '<x a="1"b="2"/>',
    '<a>'.repeat(129) + '</a>'.repeat(129), '<x ' + Array.from({ length: 257 }, (_, i) => 'a' + i + '=""').join(' ') + '/>'])(
    'refuses malformed or oversized input %#', xml => expect(() => parseXml(xml)).toThrow(/XML:/))
  it('retains ordered mixed content and escapes text and attributes', () => {
    const root = parseXml('<?xml version="1.0"?><x a="&#9;&apos;&quot;"><![CDATA[a&b]]><!-- ignored --><y/>&lt;&#62;&#x1F600;</x>')
    expect(root.attributes.a).toBe('\t\'"')
    expect(root.children[0]).toBe('a&b')
    root.children.push('\u0007')
    expect(writeXml(root)).toContain('<x a="&#9;\'&quot;">a&amp;b<y/>&lt;&gt;😀</x>')
  })
})

it('preserves world-space camera frames and retained clipping half-spaces below 1e-12 m', () => {
  const offset: IfcPoint3 = [-1000, -20, 2000]
  const c = Math.cos(0.71), s = Math.sin(0.71)
  const a: IfcPoint3 = [c, s, 0], b: IfcPoint3 = [-s, c, 0], z: IfcPoint3 = [0, 0, 1]
  const location = parentLocalToProject(xyz, { origin: [1050.5, 2350.75, 58.7], axes: [a, b, z] })
  const checkPoint = (got: IfcPoint3, want: IfcPoint3) => expect(Math.hypot(got[0] - want[0], got[1] - want[1], got[2] - want[2])).toBeLessThan(1e-12)
  const cameras: BcfCamera[] = [
    { kind: 'perspective', fieldOfView: 56, position: location, direction: a, up: z },
    { kind: 'orthogonal', viewToWorldScale: 19, position: location, direction: [0, 0, -1], up: b },
  ]
  for (const camera of cameras) {
    const viewer = bcfCameraToViewer(camera, offset)
    checkPoint(viewer.position, [location[0] - 1000, location[2] - 20, 2000 - location[1]])
    checkPoint(viewer.up, [camera.up[0], camera.up[2], -camera.up[1]])
    const restored = viewerCameraToBcf(viewer, offset)
    for (const key of ['up', 'direction', 'position'] as const) checkPoint(restored[key], camera[key])
    expect(restored.kind).toBe(camera.kind)
  }
  const box = [a, b, z].flatMap(direction => [1, -1].map(sign => ({
    direction: direction.map(n => n * sign) as unknown as IfcPoint3,
    location: location.map((v, i) => v + 2 * sign * direction[i]!) as unknown as IfcPoint3,
  })))
  for (const planes of [box, [...box, { location, direction: [0, 0.6, 0.8] as IfcPoint3 }]]) {
    const viewer = bcfClippingPlanesToViewer(planes, offset)
    viewer.forEach(({ normal }, i) => {
      const [x, y, z] = planes[i]!.direction
      checkPoint(normal, [-x, -z, y])
    })
    const restored = viewerClippingPlanesToBcf(viewer, offset)
    expect(restored).toHaveLength(planes.length)
    restored.forEach((p, i) => { checkPoint(p.location, planes[i]!.location); checkPoint(p.direction, planes[i]!.direction) })
  }
  expect(() => bcfClippingPlanesToViewer([{ location, direction: [0, 0, 0] }], offset)).toThrow()
  expect(() => bcfClippingPlanesToViewer([{ location, direction: [Number.NaN, 0, 1] }], offset)).toThrow()
  expect(() => viewerClippingPlanesToBcf([{ location, normal: [0, 0, 0] }], offset)).toThrow()
  expect(() => viewerClippingPlanesToBcf([{ location, normal: [Number.POSITIVE_INFINITY, 0, 0] }], offset)).toThrow()
})

// Opt-in independent XSD gate. The ordinary package suite needs only its existing JS dependencies.
// Set BCF_XSD_PYTHON to a Python interpreter with lxml installed to make both validations mandatory.
it.runIf(process.env.BCF_XSD_PYTHON).each(['store', 'deflate'] as const)('validates the %s archive against all four stock BCF schemas', async compression => {
  const dir = fileURLToPath(new URL('../../../examples/ifc-viewer/tests/bcf-2.1/', import.meta.url))
  const bytes = (await writeBcfArchive(fixture(), { compression })).bytes
  const result = spawnSync(process.env.BCF_XSD_PYTHON!, ['-c', [
    'import io, sys, zipfile, pathlib',
    'from lxml import etree',
    'schemas = {"bcf.version":"version", "project.bcfp":"project", "markup.bcf":"markup", "viewpoint.bcfv":"visinfo"}',
    'seen = set()',
    'with zipfile.ZipFile(io.BytesIO(sys.stdin.buffer.read())) as z:',
    '  for path in z.namelist():',
    '    schema = schemas.get(path.split("/")[-1])',
    '    if schema:',
    '      etree.XMLSchema(etree.parse(str(pathlib.Path(sys.argv[1])/(schema+".xsd")))).assertValid(etree.fromstring(z.read(path)))',
    '      seen.add(schema)',
    'assert seen == set(schemas.values())',
    'print("version, project, markup, visinfo: 0 XSD errors")',
  ].join('\n'), dir], { input: bytes, encoding: 'utf8' })
  expect(result.status, result.error?.message ?? result.stderr).toBe(0)
  console.log(compression + ' — ' + result.stdout.trim())
})
