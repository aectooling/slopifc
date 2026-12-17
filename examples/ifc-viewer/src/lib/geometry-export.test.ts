import { writeBcfArchive } from '@aectooling/slopifc-wasm/bcf'
import { readFile } from 'node:fs/promises'
import { Box3, Vector3 } from 'three'
import { describe, expect, it } from 'vitest'
import { validateXML } from 'xmllint-wasm'
import { readStoreZip } from '../../tests/read-store-zip'
import { buildIssueArchive, csvCell, issueCamera, stableUuid, viewerDirectionToIfc, viewerToIfc } from './geometry-export'
import { visibleIssues } from './geometry-guidance'
import type { IssueElement, IssueIdentity } from './geometry-issues'

// BCF and CSV exports are read by other tools, so their formats are checked
// against independent references: the official XSDs, a separate ZIP reader,
// and published CRC32 and UUIDv5 vectors.
const issues = visibleIssues([{ product_id: '42', item_id: '10', source_id: '10', sub_id: '123', detail: 'opening_no_intersection', occurrences: 1, reason: 'opening_fallback', origin: 'model' }, { product_id: '42', item_id: '11', source_id: '11', sub_id: '0', reason: 'dropped_topology', detail: 'triangulation_failed', origin: 'engine', occurrences: 89 }])
const element: IssueElement = { id: '42', issues, origin: 'model', type: 'Wall type', class: 'IFCWALL', storey: 'Level 1' }
const identity: IssueIdentity = { id: '42', globalId: '0123456789abcdefABCDEF', tag: '315846', class: 'IFCWALL', name: 'Basic Wall:<300> & "load bearing"', type: 'Wall, concrete', storey: 'Level 1' }
const identities = new Map([['42', identity]])
const box = new Box3(new Vector3(-2, 0, -0.1), new Vector3(2, 3, 0.1))
const offset: [number, number, number] = [-1000, -20, 2000]

describe('issue exports', () => {
  it('validates every BCF XML document against the unmodified official BCF 2.1 XSDs', async () => {
    const archive = await buildIssueArchive(['example.ifc', [element], identities, () => box, offset, true, () => crypto.randomUUID(), new Date('2026-11-08T00:00:00Z')])
    const entries = readStoreZip((await writeBcfArchive(archive)).bytes)
    expect(entries.size).toBe(3)
    for (const [name, data] of entries) {
      const schemaName = name === 'bcf.version' ? 'version' : name.endsWith('.bcfv') ? 'visinfo' : 'markup'
      const schema = await readFile(new URL(`../../tests/bcf-2.1/${schemaName}.xsd`, import.meta.url), 'utf8')
      const result = await validateXML({ xml: [{ fileName: name, contents: new TextDecoder().decode(data) }], schema: [schema] })
      expect(result.errors, result.rawOutput).toEqual([])
    }
  })

  it('writes a store ZIP that an independent reader accepts', async () => {
    const archive = await buildIssueArchive(['example.ifc', [element], identities, () => box])
    const payload = new TextEncoder().encode('123456789')
    archive.extraEntries = new Map([['0-crc-vector', payload]])
    const { bytes } = await writeBcfArchive(archive)
    expect(new DataView(bytes.buffer).getUint32(14, true)).toBe(0xcbf43926)
    const files = readStoreZip(bytes)
    expect(files.size).toBe(4)
    expect(files.get('0-crc-vector')).toEqual(payload)
  })

  it('derives stable, model-scoped BCF IDs from RFC 4122 UUIDv5', async () => {
    expect(stableUuid('www.widgets.com')).toBe('21f7f8de-8051-5b89-8680-0195ef798b6a')
    const names = async (model: string) => (await buildIssueArchive(['renamable.ifc', [element], identities, () => box, undefined, false, undefined, undefined, false, model])).topics.map(topic => topic.guid)
    expect(await names('file-sha')).toEqual(await names('file-sha'))
    expect(await names('file-sha')).not.toEqual(await names('other-file-sha'))
  })

  it('restores IFC world coordinates and Z-up camera vectors', () => {
    expect(viewerToIfc([3, 4, 5], offset)).toEqual([1003, 1995, 24])
    expect(viewerDirectionToIfc([0, 1, 0])).toEqual([0, -0, 1])
    const camera = issueCamera(box, offset)
    const target = viewerToIfc(box.getCenter(new Vector3()).toArray(), offset)
    const toward = new Vector3(...target).sub(new Vector3(...camera.position)).normalize()
    expect(toward.distanceTo(new Vector3(...camera.direction))).toBeLessThan(1e-10)
    expect(camera.direction.reduce((sum, value, axis) => sum + value * camera.up[axis]!, 0)).toBeCloseTo(0)
  })

  it('quotes CSV cells and neutralizes spreadsheet formulas', () => {
    expect(csvCell('a,"b"\r\nc')).toBe('"a,""b""\r\nc"')
    expect(csvCell('=HYPERLINK("x")')).toBe('"\'=HYPERLINK(""x"")"')
    expect(csvCell('\t+cmd')).toBe("'\t+cmd")
  })
})
