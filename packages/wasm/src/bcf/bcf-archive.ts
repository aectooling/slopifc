import * as bcf21 from './bcf21-codec.js'
import type { BcfArchive, BcfExportOptions, BcfExportResult, BcfTopic } from './bcf-model.js'
import { readZip, writeZip, zipPath } from './zip.js'

function codec(version: string) {
  if (version === '2.1') return bcf21
  throw new Error('Unsupported BCF version: ' + version)
}
const encoder = new TextEncoder()
function xmlText(bytes: Uint8Array) {
  // XML 1.0's mandatory encodings. UTF-16 files may carry a BOM or begin with "<?".
  const [a, b, c, d] = bytes
  let encoding = 'utf-8'
  if ((a === 0xff && b === 0xfe) || (a === 60 && b === 0 && c === 63 && d === 0)) encoding = 'utf-16le'
  if ((a === 0xfe && b === 0xff) || (a === 0 && b === 60 && c === 0 && d === 63)) encoding = 'utf-16be'
  const text = new TextDecoder(encoding, { fatal: true }).decode(bytes)
  const declared = /^<\?xml\s[^?]*?\sencoding\s*=\s*["']([^"']+)/.exec(text)?.[1]?.toLowerCase()
  if (declared && declared !== encoding && !(declared === 'utf-16' && encoding.startsWith('utf-16'))) {
    throw new Error('Unsupported or inconsistent BCF XML encoding: ' + declared)
  }
  return text
}
function topicFolder(folder: string) {
  const path = zipPath(folder)
  if (path.includes('/')) throw new Error('Invalid BCF topic folder: ' + folder)
  return path
}
function linkedPath(folder: string, file: string) {
  const path = zipPath(file)
  if (path.endsWith('/')) throw new Error('Expected BCF file: ' + file)
  return folder + '/' + path
}

export async function readBcfArchive(bytes: Uint8Array): Promise<BcfArchive> {
  const entries = await readZip(bytes)
  const extraEntries = new Map(entries)
  function take(path: string) {
    const value = entries.get(path)
    if (!value) throw new Error('Missing BCF entry: ' + path)
    extraEntries.delete(path)
    return value
  }
  const version = bcf21.readVersion(xmlText(take('bcf.version')))
  const format = codec(version.version)
  const project = entries.has('project.bcfp') ? format.readProject(xmlText(take('project.bcfp'))) : undefined
  const topics: BcfTopic[] = []
  const topicIds = new Set<string>()
  for (const name of entries.keys()) {
    if (!/^[^/]+\/markup\.bcf$/.test(name)) continue
    const folder = name.slice(0, name.indexOf('/'))
    const topic = format.readMarkup(xmlText(take(name)))
    if (topicIds.has(topic.guid.toLowerCase())) throw new Error('Duplicate BCF topic ' + topic.guid)
    topicIds.add(topic.guid.toLowerCase())
    topic.folder = folder
    const viewpointIds = new Set<string>()
    for (const view of topic.viewpoints ?? []) {
      if (viewpointIds.has(view.guid.toLowerCase())) throw new Error('Duplicate BCF viewpoint ' + view.guid)
      viewpointIds.add(view.guid.toLowerCase())
      if (view.viewpointFile !== undefined) {
        const path = linkedPath(folder, view.viewpointFile)
        view.visualization = format.readVisualization(xmlText(take(path)))
        if (view.guid.toLowerCase() !== view.visualization.guid.toLowerCase()) throw new Error('Viewpoint GUID mismatch in ' + path)
      }
      if (view.snapshotFile !== undefined) view.snapshot = take(linkedPath(folder, view.snapshotFile))
    }
    topics.push(topic)
  }
  return { ...version, ...(project ? { project } : {}), topics, extraEntries }
}

export async function writeBcfArchive(archive: BcfArchive, options: BcfExportOptions = {}): Promise<BcfExportResult> {
  const format = codec(archive.version)
  const warnings: string[] = []
  const ctx = { warnings, options }
  const entries = new Map<string, Uint8Array>()
  function add(path: string, value: Uint8Array | string) {
    path = zipPath(path)
    if (entries.has(path)) throw new Error('Duplicate BCF entry: ' + path)
    entries.set(path, typeof value === 'string' ? encoder.encode(value) : value)
  }
  for (const [name, bytes] of archive.extraEntries) add(name, bytes)
  add('bcf.version', format.writeVersion(archive, ctx))
  if (archive.project) add('project.bcfp', format.writeProject(archive.project, ctx))
  const topicIds = new Set<string>()
  for (const topic of archive.topics) {
    const folder = topicFolder(topic.folder ?? topic.guid)
    if (topicIds.has(topic.guid.toLowerCase())) throw new Error('Duplicate BCF topic ' + topic.guid)
    topicIds.add(topic.guid.toLowerCase())
    const viewpointIds = new Set<string>()
    const snapshots = new Map<string, Uint8Array>()
    const viewpoints = (topic.viewpoints ?? []).map(view => {
      if (viewpointIds.has(view.guid.toLowerCase())) throw new Error('Duplicate BCF viewpoint ' + view.guid)
      viewpointIds.add(view.guid.toLowerCase())
      const result = { ...view }
      if (view.visualization) {
        if (view.guid.toLowerCase() !== view.visualization.guid.toLowerCase()) throw new Error('Viewpoint GUID mismatch: ' + view.guid)
        result.viewpointFile ??= view.guid + '.bcfv'
        add(linkedPath(folder, result.viewpointFile), format.writeVisualization(view.visualization, ctx))
      } else if (result.viewpointFile !== undefined) throw new Error('Missing visualization for ' + result.viewpointFile)
      if (view.snapshot) {
        result.snapshotFile ??= view.guid + '.png'
        const path = linkedPath(folder, result.snapshotFile)
        const previous = snapshots.get(path)
        if (previous && previous !== view.snapshot && (previous.length !== view.snapshot.length || !previous.every((b, i) => b === view.snapshot![i]))) {
          throw new Error('Conflicting snapshots: ' + path)
        }
        if (!previous) add(path, view.snapshot)
        snapshots.set(path, view.snapshot)
      } else if (result.snapshotFile !== undefined) throw new Error('Missing snapshot for ' + result.snapshotFile)
      return result
    })
    add(folder + '/markup.bcf', format.writeMarkup({ ...topic, viewpoints }, ctx))
  }
  return { bytes: await writeZip(entries, options), warnings }
}
