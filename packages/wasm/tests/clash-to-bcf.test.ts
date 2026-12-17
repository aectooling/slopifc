import { spawnSync } from 'node:child_process'
import { fileURLToPath } from 'node:url'
import { expect, it } from 'vitest'
import { exportClashesToBcf, readBcfArchive } from '../src/bcf/index.js'
import type { IfcClashReportSummaryAndRows } from '../src/index.js'

const a = { model_id: 1, express_id: 4, guid: 'a'.repeat(22), name: 'Pipe', ifc_class: 'IFCPIPESEGMENT', storey: 'L1' }
const report: IfcClashReportSummaryAndRows = {
  summary: {
    version: 1,
    hard: 0,
    clearance: 1,
    partial: false,
    peak_bytes: 0,
    by_storey: [],
    by_discipline: [],
    by_element: [],
  },
  rows: [
    {
      a,
      b: { ...a, guid: 'b'.repeat(22), model_id: 2 },
      kind: 'clearance',
      clash_id: '01234567-0123-5123-8123-0123456789ab',
      clash_aabb: [
        [500000, 2, 4],
        [500000, 2.05, 4],
      ],
      contact_point: [500000, 2.025, 4],
      witness_a: [500000, 2, 4],
      witness_b: [500000, 2.05, 4],
      clearance_distance_m: 0.05,
      penetration_depth_m: 0,
      containment: false,
    },
  ],
}
const opts = { creationDate: '2026-12-06T00:00:00Z', projectName: 'Federation', isolateInViewpoint: true }
it('writes stable BCF topics with both colors, outward section box and witnesses', async () => {
  const { bytes, warnings } = await exportClashesToBcf(report, opts)
  expect(warnings).toEqual([])
  expect((await exportClashesToBcf(report, opts)).bytes).toEqual(bytes)
  const [topic] = (await readBcfArchive(bytes)).topics
  expect(topic?.guid).toBe(report.rows[0]?.clash_id)
  const v = topic?.viewpoints?.[0]?.visualization
  expect(v?.components?.coloring?.map((c) => c.color)).toEqual(['E53935', 'FB8C00'])
  expect(v?.components?.visibility.exceptions).toEqual(v?.components?.selection)
  expect(v?.perspectiveCamera?.fieldOfView).toBe(60)
  expect(v?.clippingPlanes?.map((p) => p.direction)).toEqual([
    [-1, 0, 0],
    [1, 0, 0],
    [0, -1, 0],
    [0, 1, 0],
    [0, 0, -1],
    [0, 0, 1],
  ])
  expect(v?.lines?.[0]).toEqual({ startPoint: report.rows[0]!.witness_a, endPoint: report.rows[0]!.witness_b })
})
it('takes topic status, labels and index from the topic callback', async () => {
  const [plain] = (await readBcfArchive((await exportClashesToBcf(report, opts)).bytes)).topics
  expect(plain).toMatchObject({ topicStatus: 'Open' })
  expect(plain?.labels ?? []).toEqual([])
  expect(plain?.index).toBeUndefined()
  const seen: string[] = []
  const topic = (row: (typeof report.rows)[number]) => {
    seen.push(row.clash_id)
    return { topicStatus: 'Closed', labels: ['Resolved'], index: 7 }
  }
  const [closed] = (await readBcfArchive((await exportClashesToBcf(report, { ...opts, topic })).bytes)).topics
  expect(seen).toEqual([report.rows[0]!.clash_id])
  expect(closed).toMatchObject({ topicStatus: 'Closed', labels: ['Resolved'], index: 7, guid: report.rows[0]!.clash_id })
})
it.runIf(process.env.BCF_XSD_PYTHON)(
  'validates clash markup, viewpoint, project and version with the stock 2.1 XSDs',
  async () => {
    const { bytes } = await exportClashesToBcf(report, opts)
    const root = fileURLToPath(new URL('../../../examples/ifc-viewer/tests/bcf-2.1/', import.meta.url))
    const check = spawnSync(
      process.env.BCF_XSD_PYTHON!,
      [
        '-c',
        [
          'import sys, io, zipfile, pathlib',
          'from lxml import etree',
          'schema={".bcfv":"visinfo",".bcf":"markup",".bcfp":"project",".version":"version"}',
          'with zipfile.ZipFile(io.BytesIO(sys.stdin.buffer.read())) as z:',
          ' assert len(z.namelist()) == 4',
          ' for f in z.namelist():',
          '  xsd=pathlib.Path(sys.argv[1])/(schema[pathlib.Path(f).suffix]+".xsd")',
          '  etree.XMLSchema(etree.parse(str(xsd))).assertValid(etree.fromstring(z.read(f)))',
        ].join('\n'),
        root,
      ],
      { input: bytes, encoding: 'utf8' },
    )
    expect(check.status, check.stderr).toBe(0)
  },
)
