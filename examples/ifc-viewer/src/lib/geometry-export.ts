import { viewerToEngineering } from '@aectooling/slopifc-wasm'
import { viewerDirectionToEngineering, type BcfArchive, type BcfTopic } from '@aectooling/slopifc-wasm/bcf'
import { Box3, Vector3 } from 'three'
import type { LoadedIfc, ViewerWorldOffset } from '../types'
import { geometryGuidance } from './geometry-guidance'
import { reasonLabel } from './geometry-coverage'
import type { IssueElement, IssueIdentity } from './geometry-issues'


export function csvCell(value: unknown): string {
  // Quoting alone does not stop spreadsheet formula execution.
  const text = String(value ?? '')
  const safe = /^[\s]*[=+@-]/.test(text) ? `'${text}` : text
  return /[",\r\n]/.test(safe) ? `"${safe.replaceAll('"', '""')}"` : safe
}

export function issuesCsv(elements: readonly IssueElement[], identities: ReadonlyMap<string, IssueIdentity>): string {
  const rows: unknown[][] = [['GlobalId', 'Authoring tool ID (Tag)', 'IFC class', 'Name', 'Type', 'Storey', 'Reason', 'Detail', 'Origin', 'Occurrences', 'Referenced entity Express ID', 'Display status', 'Guidance']]
  for (const element of elements) {
    const identity = identities.get(element.id)
    for (const issue of element.issues) {
      const guidance = geometryGuidance(issue.reason, issue.detail, issue.origin)
      rows.push([identity?.globalId, identity?.tag, identity?.class ?? element.class, identity?.name, identity?.type ?? element.type, identity?.storey ?? element.storey, issue.reason, issue.detail, issue.origin, issue.occurrences, issue.sub_id === '0' ? '' : issue.sub_id, element.hasMesh === false ? 'Not shown in 3D' : '', `${guidance.happened}. ${guidance.check}`])
    }
  }
  return '\uFEFF' + rows.map(row => row.map(csvCell).join(',')).join('\r\n') + '\r\n'
}

/** Viewer = R_x(-90°) * IFC-world-metres + workspaceOffset. Render rebasing
 * has already been restored by worldFromModel; do not subtract it twice.
 * IFC MapConversion describes another CRS and is not applied by this viewer. */
export function viewerToIfc(point: readonly [number, number, number], offset: ViewerWorldOffset = [0, 0, 0]) {
  return viewerToEngineering(point, offset)
}
export const viewerDirectionToIfc = viewerDirectionToEngineering
export function issueCamera(box: Box3, offset: ViewerWorldOffset = [0, 0, 0]) {
  const center = box.getCenter(new Vector3())
  const radius = Math.max(1, box.getSize(new Vector3()).length() / 2)
  const direction = new Vector3(-1, -0.7, -1).normalize()
  const position = center.clone().addScaledVector(direction, -radius / Math.sin(Math.PI / 8) * 1.25)
  // Orthogonal up vector, matching the camera direction.
  const right = direction.clone().cross(new Vector3(0, 1, 0)).normalize()
  const up = right.cross(direction).normalize()
  return { position: viewerToIfc(position.toArray(), offset), direction: viewerDirectionToIfc(direction.toArray()), up: viewerDirectionToIfc(up.toArray()), fieldOfView: 45 }
}

function* issueTopics(name: string, elements: readonly IssueElement[], identities: ReadonlyMap<string, IssueIdentity>, bounds: (id: string) => Box3, offset: ViewerWorldOffset = [0, 0, 0], includeViewerIssues = false, uuid: (name: string) => string = stableUuid, now = new Date(), includeUnknown = false, modelIdentity = name): Generator<{ id: string; box: Box3; topic: BcfTopic }> {
  const globalIds = new Map<string, Set<string>>()
  for (const element of elements) {
    const guid = identities.get(element.id)?.globalId
    if (!guid) continue
    if (!globalIds.has(guid)) globalIds.set(guid, new Set())
    globalIds.get(guid)!.add(element.id)
  }
  const projectId = uuid(`project:${modelIdentity}`)
  for (const element of elements) {
    if (!element.issues.some(issue => issue.origin === 'model' || (includeUnknown && issue.origin === 'unknown') || (includeViewerIssues && (issue.origin === 'engine' || issue.origin === 'tolerance')))) continue
    const identity = identities.get(element.id)
    if (!identity) throw new Error(`Missing identity for element ${element.id}; retry the export.`)
    const duplicate = (globalIds.get(identity.globalId)?.size ?? 0) > 1
    const topic = uuid(JSON.stringify([modelIdentity, identity.globalId || element.id, ...(duplicate ? [`express:${element.id}`] : []), ...element.issues.map(issue => `${issue.reason}:${issue.detail}`).sort()]))
    const viewpoint = uuid(`viewpoint:${topic}`)
    const description = [
      `BCF project ID: ${projectId}\nGlobalId: ${identity.globalId || 'not supplied'}\nIFC Express ID: #${element.id}\nAuthoring tool ID (Tag): ${identity.tag || 'not supplied'}\nType: ${identity.type}\nStorey: ${identity.storey}`,
      element.hasMesh === false ? 'Not shown in 3D' : '',
      duplicate ? `Duplicate GlobalId: ${identity.globalId} is shared by multiple exported products. Check and repair these duplicate identities in the authoring model; Express ID #${element.id} disambiguates this topic.` : '',
      ...element.issues.map(issue => {
        const guidance = geometryGuidance(issue.reason, issue.detail, issue.origin)
        return `${issue.reason} / ${issue.detail} (${issue.origin}, ${issue.occurrences} occurrences)${issue.sub_id !== '0' ? `\nReferenced entity #${issue.sub_id}` : ''}\nWhat happened: ${guidance.happened}\n${issue.origin === 'model' ? 'What to check in your authoring tool' : 'Guidance'}: ${guidance.check}`
      }),
      identity.anchorNote ?? '',
      'Snapshot omitted to keep export bounded; open the viewpoint to locate the element.',
    ].filter(Boolean).join('\n\n')
    const labels = [...new Set(element.issues.flatMap(issue => [issue.origin, issue.reason]))]
    const box = bounds(element.id)
    const hasCamera = !box.isEmpty()
    yield { id: element.id, box, topic: {
      guid: topic, title: `${identity.class} ${identity.name} — ${element.issues.map(issue => reasonLabel(issue.reason)).join('; ')}`,
      headerFiles: [{ isExternal: true, filename: name }], topicType: 'Issue', topicStatus: 'Open',
      labels, creationDate: now.toISOString(), creationAuthor: 'slopifc viewer', description,
      viewpoints: [{ guid: viewpoint, viewpointFile: 'viewpoint.bcfv', visualization: {
        guid: viewpoint, components: { selection: [{ ifcGuid: identity.globalId, originatingSystem: 'slopifc viewer',
          authoringToolId: identity.tag || undefined }], visibility: { defaultVisibility: true } },
        perspectiveCamera: hasCamera ? { kind: 'perspective', ...issueCamera(box, offset) } : undefined,
      } }],
    } }
  }
}


/** RFC 4122 UUIDv5 (SHA-1), fixed DNS namespace; names are unambiguous JSON tuples. */
export function stableUuid(name: string): string {
  const namespace = '6ba7b8109dad11d180b400c04fd430c8'
  const text = new TextEncoder().encode(name)
  const length = 16 + text.length
  const bytes = new Uint8Array(Math.ceil((length + 9) / 64) * 64)
  for (let i = 0; i < 16; i++) bytes[i] = parseInt(namespace.slice(i * 2, i * 2 + 2), 16)
  bytes.set(text, 16); bytes[length] = 0x80
  const view = new DataView(bytes.buffer)
  view.setUint32(bytes.length - 4, length * 8)
  const h = [0x67452301, 0xefcdab89, 0x98badcfe, 0x10325476, 0xc3d2e1f0]
  const w = new Int32Array(80)
  const rot = (x: number, n: number) => (x << n) | (x >>> (32 - n))
  for (let offset = 0; offset < bytes.length; offset += 64) {
    for (let i = 0; i < 16; i++) w[i] = view.getInt32(offset + i * 4)
    for (let i = 16; i < 80; i++) w[i] = rot(w[i - 3]! ^ w[i - 8]! ^ w[i - 14]! ^ w[i - 16]!, 1)
    let [a, b, c, d, e] = h as [number, number, number, number, number]
    for (let i = 0; i < 80; i++) {
      const f = i < 20 ? (b & c) | (~b & d) : i < 40 ? b ^ c ^ d : i < 60 ? (b & c) | (b & d) | (c & d) : b ^ c ^ d
      const k = i < 20 ? 0x5a827999 : i < 40 ? 0x6ed9eba1 : i < 60 ? 0x8f1bbcdc : 0xca62c1d6
      const t = (rot(a, 5) + f + e + k + w[i]!) | 0
      e = d; d = c; c = rot(b, 30); b = a; a = t
    }
    ;[a, b, c, d, e].forEach((n, i) => { h[i] = (h[i]! + n) | 0 })
  }
  const result = new Uint8Array(16)
  const out = new DataView(result.buffer)
  h.slice(0, 4).forEach((n, i) => out.setInt32(i * 4, n))
  result[6] = (result[6]! & 15) | 0x50; result[8] = (result[8]! & 63) | 0x80
  const hex = [...result].map(n => n.toString(16).padStart(2, '0')).join('')
  return `${hex.slice(0, 8)}-${hex.slice(8, 12)}-${hex.slice(12, 16)}-${hex.slice(16, 20)}-${hex.slice(20)}`
}

export type BcfBuildOptions = {
  signal?: AbortSignal
  onProgress?: (completed: number, total: number) => void
  snapshot?: (id: string, box: Box3) => Promise<Uint8Array | undefined>
  snapshotCap?: number
  snapshotBudgetMs?: number
}
export async function buildIssueArchive(args: Parameters<typeof issueTopics>, options: BcfBuildOptions = {}): Promise<BcfArchive> {
  const topics: BcfTopic[] = []
  let snapshotAttempts = 0, snapshotMs = 0
  let yieldedAt = performance.now()
  for (const { id, box, topic } of issueTopics(...args)) {
    options.signal?.throwIfAborted()
    let tookSnapshot = false
    if (options.snapshot && snapshotAttempts < (options.snapshotCap ?? 200) && snapshotMs < (options.snapshotBudgetMs ?? 10_000)) {
      snapshotAttempts++
      const started = performance.now()
      let png: Uint8Array | undefined
      try { png = await options.snapshot(id, box) } catch { options.signal?.throwIfAborted() }
      snapshotMs += performance.now() - started
      if (png) {
        tookSnapshot = true
        const view = topic.viewpoints![0]!
        view.snapshot = png
        view.snapshotFile = 'snapshot.png'
        topic.description = topic.description?.replace('Snapshot omitted to keep export bounded', 'Snapshot included')
      }
    }
    topics.push(topic)
    options.onProgress?.(topics.length, args[1].length)
    // A timer per topic costs seconds even after the snapshot cap is exhausted.
    // Give each attempted capture a paint; ordinary topics share an 8 ms slice.
    if (tookSnapshot || performance.now() - yieldedAt >= 8) {
      await new Promise(resolve => setTimeout(resolve, 0))
      yieldedAt = performance.now()
    }
  }
  options.signal?.throwIfAborted()
  return { version: '2.1', topics, extraEntries: new Map() }
}

const boundsIndices = new WeakMap<LoadedIfc, Map<number, Box3>>()
/** One instance walk per loaded immutable model, reused by every topic. */
export function productBoundsIndex(model: LoadedIfc): ReadonlyMap<number, Box3> {
  let index = boundsIndices.get(model)
  if (!index) {
    index = new Map()
    for (const item of model.instances) {
      const box = new Box3(new Vector3(item.minX, item.minElevation, item.minZ), new Vector3(item.maxX, item.maxElevation, item.maxZ))
      const existing = index.get(item.expressID)
      if (existing) existing.union(box)
      else index.set(item.expressID, box)
    }
    boundsIndices.set(model, index)
  }
  return index
}

export function elementIssueBounds(model: LoadedIfc, id: string, identity?: IssueIdentity): Box3 {
  const box = productBoundsIndex(model).get(Number(id))?.clone() ?? new Box3()
  if (box.isEmpty() && identity?.anchor) box.setFromCenterAndSize(new Vector3(...identity.anchor), new Vector3(2, 2, 2))
  return box
}

export function downloadBlob(name: string, blob: Blob) {
  const url = URL.createObjectURL(blob)
  const link = document.createElement('a')
  link.href = url; link.download = name; link.click()
  setTimeout(() => URL.revokeObjectURL(url), 60_000)
}

/** ZIP CRC/copy work runs away from the UI thread and can be terminated immediately. */
export function packBcf(archive: BcfArchive, signal?: AbortSignal): Promise<Uint8Array<ArrayBuffer>> {
  signal?.throwIfAborted()
  return new Promise((resolve, reject) => {
    const worker = new Worker(new URL('./geometry-zip.worker.ts', import.meta.url), { type: 'module' })
    const cleanup = () => { worker.terminate(); signal?.removeEventListener('abort', abort) }
    const abort = () => { cleanup(); reject(signal?.reason ?? new DOMException('Cancelled', 'AbortError')) }
    signal?.addEventListener('abort', abort, { once: true })
    worker.onmessage = event => { cleanup(); if (event.data.error) reject(new Error(event.data.error)); else resolve(event.data.bytes) }
    worker.onerror = event => { cleanup(); reject(new Error(event.message)) }
    worker.postMessage(archive)
  })
}
