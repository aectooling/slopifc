import { MathUtils, Vector3 } from 'three'
import { create } from 'zustand'
import {
  bcfCameraToViewer, readBcfArchive, viewerCameraToBcf, writeBcfArchive,
  type BcfArchive, type BcfCamera, type BcfTopic, type BcfViewpoint,
} from '@aectooling/slopifc-wasm/bcf'
import { activePlanes, captureComponents, exportPlanes, importPlanes, resolveComponents, validateCameraPose, type ComponentColors } from '../lib/bcf-viewer'
import { clipShown, viewerStore } from './viewer-store'

const author = 'slopifc viewer'
const now = () => new Date().toISOString()
type SceneCapture = { pose: () => BcfCamera; distance: () => number; snapshot: () => Promise<Uint8Array | undefined> }
let scene: SceneCapture | undefined
export function registerReviewScene(value: SceneCapture) {
  scene = value
  return () => { if (scene === value) scene = undefined }
}

interface Review {
  open: boolean
  archive: BcfArchive
  /** The archive's file name, once one is imported: the Check list and the export name it. */
  fileName?: string
  topicId?: string
  /** A topic is open: Topics shows its detail rather than the list. */
  topicOpen: boolean
  bcfColoring: ComponentColors
}
export const useBcfStore = create<Review>(() => ({
  open: false, archive: { version: '2.1', project: { projectId: MathUtils.generateUUID(), extensionSchema: '' }, topics: [], extraEntries: new Map() },
  topicOpen: false, bcfColoring: new Map(),
}))

/**
 * Takes off what Topics put on the scene: the colours, and the cut, if the
 * scene's cut is still at the version Topics last wrote (`topicsClipVersion`:
 * a viewpoint restore, or a reveal of a cut Topics owned). Ownership is the
 * version and nothing else: any other write since (a cut, Remove cut, a
 * Section drag) makes the cut the user's, on or off, and it stays. Esc on a
 * Section drag puts the drag's starting version back (`restoreClip`), and
 * with it Topics' ownership.
 * Every exit from a topic and from Topics comes through here (rule C).
 */
export function releaseViewpoint() {
  if (useBcfStore.getState().bcfColoring.size) useBcfStore.setState({ bcfColoring: new Map() })
  const { clipVersion, topicsClipVersion } = viewerStore.getState()
  if (topicsClipVersion === null) return
  viewerStore.setState(clipVersion === topicsClipVersion
    ? { clipping: false, cropBounds: null, customClippingPlanes: [], topicsClipVersion: null }
    : { topicsClipVersion: null })
}

/** Opens a topic's detail; the last topic's viewpoint goes. */
export function openTopic(topicId: string) {
  releaseViewpoint()
  useBcfStore.setState({ topicId, topicOpen: true })
}

/** Back to the topic list: the topic's viewpoint goes. */
export function closeTopic() {
  releaseViewpoint()
  if (useBcfStore.getState().topicOpen) useBcfStore.setState({ topicOpen: false })
}

// A reset (Reset view, a model removed, the workspace replaced) ends the colours.
let lastReviewResetToken = viewerStore.getState().reviewResetToken
viewerStore.subscribe(state => {
  if (state.reviewResetToken === lastReviewResetToken) return
  lastReviewResetToken = state.reviewResetToken
  if (useBcfStore.getState().bcfColoring.size) useBcfStore.setState({ bcfColoring: new Map() })
})

/** Imports an archive and shows its topic list. */
export async function openArchive(file: File) {
  const archive = await readBcfArchive(new Uint8Array(await file.arrayBuffer()))
  closeTopic()
  useBcfStore.setState({ archive, fileName: file.name, topicId: archive.topics[0]?.guid })
}
export function exportArchive() { return writeBcfArchive(useBcfStore.getState().archive) }

export function createTopic(title: string) {
  const topic: BcfTopic = { guid: MathUtils.generateUUID(), title, topicType: 'Issue', topicStatus: 'Open', creationAuthor: author, creationDate: now() }
  releaseViewpoint()
  useBcfStore.setState(({ archive }) => ({ archive: { ...archive, topics: [...archive.topics, topic] }, topicId: topic.guid, topicOpen: true }))
}

function updateTopic(id: string, change: (topic: BcfTopic) => Partial<BcfTopic>) {
  useBcfStore.setState(({ archive }) => ({ archive: { ...archive, topics: archive.topics.map(topic => topic.guid === id
    ? { ...topic, ...change(topic), modifiedAuthor: author, modifiedDate: now() } : topic) } }))
}
export function editTopic(id: string, patch: Pick<Partial<BcfTopic>, 'title' | 'description' | 'topicStatus'>) {
  updateTopic(id, () => patch)
}
export function commentOnTopic(id: string, comment: string) {
  updateTopic(id, topic => ({ comments: [...topic.comments ?? [], { guid: MathUtils.generateUUID(), date: now(), author, comment }] }))
}

export function changeProjection(orthogonal: boolean) {
  if (!scene) return
  const pose = scene.pose()
  const distance = Math.max(0.001, scene.distance())
  if (orthogonal && pose.kind === 'perspective') {
    viewerStore.getState().applyCameraPose({ ...pose, kind: 'orthogonal',
      viewToWorldScale: 2 * distance * Math.tan(pose.fieldOfView * Math.PI / 360) }, distance)
  } else if (!orthogonal && pose.kind === 'orthogonal') {
    const fieldOfView = 45
    const dir = new Vector3(...pose.direction).normalize()
    const target = new Vector3(...pose.position).addScaledVector(dir, distance)
    const nextDistance = Math.max(0.001, pose.viewToWorldScale / (2 * Math.tan(fieldOfView * Math.PI / 360)))
    const position = target.clone().addScaledVector(dir, -nextDistance).toArray()
    viewerStore.getState().applyCameraPose({ ...pose, kind: 'perspective', position, fieldOfView }, nextDistance)
  }
}

export async function captureViewpoint(id: string) {
  if (!scene) throw new Error('Open a model to capture a viewpoint.')
  const state = viewerStore.getState()
  const offset = state.workspaceOffset ?? [0, 0, 0]
  const camera = viewerCameraToBcf(scene.pose(), offset)
  const guid = MathUtils.generateUUID()
  const components = captureComponents(state.models, useBcfStore.getState().bcfColoring)
  components.viewSetupHints = { spacesVisible: state.geometryMode === 'rooms', openingsVisible: state.showOpenings }
  const visualization = { guid, components,
    // The cut as drawn: one a scope preview hides is not in the view.
    clippingPlanes: clipShown(state) ? exportPlanes(activePlanes(state.cropBounds, state.customClippingPlanes), offset) : [],
    ...(camera.kind === 'orthogonal' ? { orthogonalCamera: camera } : { perspectiveCamera: camera }) }
  const snapshot = await scene.snapshot()
  if (!snapshot) throw new Error('Could not capture the viewport image.')
  updateTopic(id, topic => ({ viewpoints: [...topic.viewpoints ?? [], { guid, visualization, snapshot }] }))
}

export function restoreViewpoint(view: BcfViewpoint) {
  const vis = view.visualization
  if (!vis) return
  const state = viewerStore.getState()
  const offset = state.workspaceOffset ?? [0, 0, 0]
  const planes = importPlanes(vis.clippingPlanes ?? [], offset)
  const { models, colors } = resolveComponents(vis.components, state.models)
  const camera = vis.orthogonalCamera ?? vis.perspectiveCamera
  if (camera) validateCameraPose(camera)
  state.restoreReviewModels(models)
  const hints = vis.components?.viewSetupHints
  // A viewpoint's camera and planes are in built positions: no explode.
  // It replaces the cut Section was showing: Section ends.
  viewerStore.setState(current => ({ ...planes, storeyCut: null, explodeGap: 0, ...(current.tool === 'section' ? { tool: 'select' as const } : {}), geometryMode: hints?.spacesVisible ? 'rooms' : 'building', showOpenings: hints?.openingsVisible ?? false }))
  useBcfStore.setState({ bcfColoring: colors })
  viewerStore.setState(current => ({ topicsClipVersion: planes.clipping ? current.clipVersion : null }))
  if (camera) state.applyCameraPose(bcfCameraToViewer(camera, offset))
}

export function colorSelection(color: string) {
  const colors = new Map(useBcfStore.getState().bcfColoring)
  for (const entry of viewerStore.getState().models) {
    if (!entry.selected.size) continue
    const group = new Map(colors.get(entry.id))
    for (const id of entry.selected) group.set(id, color.slice(1).toUpperCase())
    colors.set(entry.id, group)
  }
  useBcfStore.setState({ bcfColoring: colors })
}
