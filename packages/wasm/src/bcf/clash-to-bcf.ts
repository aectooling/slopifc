import { writeBcfArchive } from './bcf-archive.js'
import type { BcfArchive, BcfClippingPlane, BcfExportResult, BcfTopic, BcfViewpoint } from './bcf-model.js'
import type { IfcClashFinding, IfcClashReportSummaryAndRows } from '../core/clash.types.js'
import type { IfcPoint3 } from '../core/coordinates.js'

export interface ClashToBcfOptions {
  projectName?: string
  ifcProjectGuid?: string
  author?: string
  creationDate?: string
  groupBy?: 'clash' | 'element'
  isolateInViewpoint?: boolean
  sectionBoxPaddingMetres?: number
  colorA?: string
  colorB?: string
  snapshotProvider?: (row: IfcClashFinding) => Uint8Array | undefined | Promise<Uint8Array | undefined>
  /**
   * Topic fields for a row; the default status is 'Open'. With
   * `groupBy: 'element'` it is called for the first row of each topic.
   */
  topic?: (row: IfcClashFinding) => Pick<Partial<BcfTopic>, 'topicStatus' | 'labels' | 'index'>
  compression?: 'store' | 'deflate'
}

async function derivedUuid(seed: string): Promise<string> {
  const hash = new Uint8Array(await crypto.subtle.digest('SHA-1', new TextEncoder().encode(seed)))
  hash[6] = (hash[6]! & 0x0f) | 0x50
  hash[8] = (hash[8]! & 0x3f) | 0x80
  const hex = Array.from(hash.subarray(0, 16), (b) => b.toString(16).padStart(2, '0')).join('')
  return `${hex.slice(0, 8)}-${hex.slice(8, 12)}-${hex.slice(12, 16)}-${hex.slice(16, 20)}-${hex.slice(20, 32)}`
}

async function uniqueUuid(preferred: string, key: string, used: Set<string>): Promise<string> {
  if (!used.has(preferred)) {
    used.add(preferred)
    return preferred
  }
  for (let salt = 0; ; salt++) {
    const candidate = await derivedUuid(`slopifc-clash-bcf:${key}:${salt}`)
    if (!used.has(candidate)) {
      used.add(candidate)
      return candidate
    }
  }
}

async function viewpoint(
  row: IfcClashFinding,
  guid: string,
  opts: ClashToBcfOptions,
  warnings: string[],
): Promise<BcfViewpoint> {
  const [lo, hi] = row.clash_aabb
  const center: IfcPoint3 = [(lo[0] + hi[0]) / 2, (lo[1] + hi[1]) / 2, (lo[2] + hi[2]) / 2]
  const radius = Math.max(0.25, Math.hypot(hi[0] - lo[0], hi[1] - lo[1], hi[2] - lo[2]) / 2)
  const pad = opts.sectionBoxPaddingMetres ?? Math.max(1, 1.5 * radius)
  if (!Number.isFinite(pad) || pad < 0) throw new RangeError('Invalid section box padding')
  const length = Math.hypot(1, 1, 0.7)
  const direction: IfcPoint3 = [-1 / length, 1 / length, -0.7 / length]
  const distance = (radius * 2.2) / Math.tan(Math.PI / 6)
  const position: IfcPoint3 = [
    center[0] - distance * direction[0],
    center[1] - distance * direction[1],
    center[2] - distance * direction[2],
  ]
  const up: IfcPoint3 = [-0.7 / (Math.SQRT2 * length), 0.7 / (Math.SQRT2 * length), Math.SQRT2 / length]
  const clippingPlanes: BcfClippingPlane[] = []
  for (const axis of [0, 1, 2] as const) {
    for (const sign of [-1, 1]) {
      const location: [number, number, number] = [...center],
        normal: [number, number, number] = [0, 0, 0]
      location[axis] = sign < 0 ? lo[axis] - pad : hi[axis] + pad
      normal[axis] = sign
      clippingPlanes.push({ location, direction: normal })
    }
  }
  const coloring = [row.a, row.b].flatMap((element, i) => {
    if (!/^[0-9A-Za-z_$]{22}$/.test(element.guid)) {
      warnings.push('Missing valid IFC GUID for #' + element.express_id + ' in ' + row.clash_id)
      return []
    }
    const color = (i === 0 ? (opts.colorA ?? 'E53935') : (opts.colorB ?? 'FB8C00')).toUpperCase()
    if (!/^[0-9A-F]{6}$/.test(color)) throw new RangeError('BCF coloring requires six hex digits')
    return [{ color, components: [{ ifcGuid: element.guid }] }]
  })
  const selection = coloring.flatMap((c) => c.components)
  const snapshot = await opts.snapshotProvider?.(row)
  return {
    guid,
    viewpointFile: guid + '.bcfv',
    ...(snapshot ? { snapshot } : {}),
    visualization: {
      guid,
      clippingPlanes,
      perspectiveCamera: { kind: 'perspective', fieldOfView: 60, position, direction, up },
      components: {
        ...(selection.length ? { selection, coloring } : {}),
        visibility: {
          defaultVisibility: !opts.isolateInViewpoint,
          exceptions: opts.isolateInViewpoint ? selection : [],
        },
      },
      ...(row.kind === 'clearance' ? { lines: [{ startPoint: row.witness_a, endPoint: row.witness_b }] } : {}),
    },
  }
}

export async function exportClashesToBcf(
  report: IfcClashReportSummaryAndRows,
  options: ClashToBcfOptions = {},
): Promise<BcfExportResult> {
  const topics = new Map<string, BcfTopic>(),
    usedTopicGuids = new Set<string>(),
    usedViewpointGuids = new Set<string>(),
    warnings: string[] = []
  const creationDate = options.creationDate ?? new Date().toISOString()
  for (const row of report.rows) {
    const pairKey = `${row.clash_id}:${row.a.model_id}:${row.a.express_id}:${row.b.model_id}:${row.b.express_id}`
    const group = options.groupBy === 'element' ? row.a.model_id + '#' + row.a.express_id : pairKey
    let topic = topics.get(group)
    if (!topic) {
      const topicGuid = await uniqueUuid(row.clash_id, `topic:${group}`, usedTopicGuids)
      const { topicStatus = 'Open', labels, index } = options.topic?.(row) ?? {}
      topic = {
        guid: topicGuid,
        title:
          options.groupBy === 'element'
            ? 'Clashes for ' + (row.a.name || '#' + row.a.express_id)
            : row.kind + ' clash between #' + row.a.express_id + ' and #' + row.b.express_id,
        topicType: 'Clash',
        topicStatus,
        creationAuthor: options.author ?? 'slopifc-clash',
        creationDate,
        ...(options.ifcProjectGuid ? { headerFiles: [{ ifcProject: options.ifcProjectGuid }] } : {}),
        ...(labels ? { labels: [...labels] } : {}),
        ...(index !== undefined ? { index } : {}),
        viewpoints: [],
      }
      topics.set(group, topic)
    }
    const vpGuid = await uniqueUuid(row.clash_id, `vp:${pairKey}`, usedViewpointGuids)
    topic.viewpoints!.push(await viewpoint(row, vpGuid, options, warnings))
  }
  const archive: BcfArchive = {
    version: '2.1',
    topics: [...topics.values()],
    extraEntries: new Map(),
    ...(options.projectName
      ? {
          project: {
            projectId: options.ifcProjectGuid ?? options.projectName,
            name: options.projectName,
            extensionSchema: '',
          },
        }
      : {}),
  }
  const result = await writeBcfArchive(archive, options.compression ? { compression: options.compression } : {})
  return { bytes: result.bytes, warnings: [...warnings, ...result.warnings] }
}
