import { expect, it } from 'vitest'
import { Vector3 } from 'three'
import { readBcfArchive } from '@aectooling/slopifc-wasm/bcf'
import type { IdsReportV1 } from '@aectooling/slopifc-wasm/ids'
import { idsToBcf } from './ids-to-bcf'
import { validateIdsBcf } from '../../tests/validate-ids-bcf'

it('exports one XSD-valid topic per failing spec, selecting each valid IFC GUID once and framing the affected bounds in engineering metres', async () => {
  const globalId = '0000000000000000000100'
  const spec = { specId: 'columns', name: 'Fire & smoke', status: 'fail', applicableCount: 2, passedCount: 0, failedCount: 2, unsupportedCount: 0, minOccurs: 1, maxOccurs: 0xffffffff } as const
  const f = { expressId: '100', globalId, entityType: 'IFCCOLUMN', specIndex: 0, specId: 'columns', facetIndex: 0, facetKind: 'property', cardinality: 'required', status: 'fail', expected: 'EI60', actual: 'EI30' } as const
  const report: IdsReportV1 = {
    version: 1, schema: 'IFC4', verdict: 'fail', stop: null, elapsed_ms: null, consumed_work: 0, stamp: { owner: '1', revision: '17', storage: '1' },
    specifications: [spec, { ...spec, name: 'Required walls', applicableCount: 0, failedCount: 0 }, { ...spec, name: 'Schema mismatch', status: 'skipped' }],
    failures: [f, { ...f, facetIndex: 1, facetKind: 'attribute', actual: null }, { ...f, expressId: '101', globalId: 'invalid' }],
    totalFailures: 4, truncated: true,
  }
  const model = { name: 'school.ifc', workspaceOffset: [-1000, -5, 2000] as const, instances: [100, 101, 999].map((expressID, i) =>
    ({ expressID, minX: i * 4, maxX: i * 4 + 2, minElevation: 0, maxElevation: 4, minZ: 0, maxZ: 2 })) }
  const { bytes, warnings } = await idsToBcf(report, model)
  expect(warnings).toEqual([])
  await validateIdsBcf(bytes)
  const archive = await readBcfArchive(bytes)
  expect(archive.topics).toHaveLength(2)
  const topic = archive.topics.find(t => t.title === spec.name)!
  expect(topic.description).toContain('expected EI60, found EI30')
  expect(topic.description).toContain('attribute 2: expected EI60, found nothing')
  expect(topic.description).toContain('truncated')
  const view = topic.viewpoints![0].visualization!
  expect(view.components?.selection).toEqual([{ ifcGuid: globalId }])
  expect(view.components?.coloring).toEqual([{ color: 'FFFF3B30', components: [{ ifcGuid: globalId }] }])
  const camera = view.perspectiveCamera!
  expect(camera.fieldOfView).toBe(45)
  const direction = new Vector3(...camera.direction)
  expect(direction.dot(new Vector3(...camera.up))).toBeCloseTo(0, 10)
  expect(new Vector3(1003, 1999, 7).sub(new Vector3(...camera.position)).normalize().distanceTo(direction)).toBeLessThan(1e-9)
  const missing = archive.topics.find(t => t.title === 'Required walls')!
  expect(missing.description).toContain('found 0')
  expect(missing.viewpoints![0].visualization!.perspectiveCamera).toBeUndefined()
})
