import type { IfcPoint3 } from '../core/coordinates.js'
import type { XmlElement } from './xml-tree.js'

/** Vendor attributes and children grouped by their containing standard element's path. */
export interface BcfXmlExtension {
  qualifiedName?: string
  attributes: Readonly<Record<string, string>>
  /** Positions count standard siblings, or UTF-16 text units inside a scalar field. */
  children: readonly { index: number; element: XmlElement }[]
}
export type BcfPreservedXml = ReadonlyMap<string, BcfXmlExtension>
interface Extensible { preservedXml?: BcfPreservedXml }

export interface BcfArchive extends Extensible {
  version: string
  detailedVersion?: string
  project?: BcfProject
  topics: BcfTopic[]
  extraEntries: ReadonlyMap<string, Uint8Array>
}
export interface BcfProject extends Extensible {
  projectId?: string
  name?: string
  extensionSchema: string
}
export interface BcfHeaderFile {
  ifcProject?: string
  ifcSpatialStructureElement?: string
  isExternal?: boolean
  filename?: string
  date?: string
  reference?: string
}
export interface BcfComment {
  guid: string
  date: string
  author: string
  comment: string
  viewpointGuid?: string
  modifiedDate?: string
  modifiedAuthor?: string
}
export interface BcfTopic extends Extensible {
  /** Original archive folder, defaults to the topic GUID for new topics. */
  folder?: string
  headerFiles?: BcfHeaderFile[]
  guid: string
  topicType?: string
  topicStatus?: string
  referenceLinks?: string[]
  title: string
  priority?: string
  index?: number
  labels?: string[]
  creationDate: string
  creationAuthor: string
  modifiedDate?: string
  modifiedAuthor?: string
  dueDate?: string
  assignedTo?: string
  stage?: string
  description?: string
  bimSnippet?: { reference: string; referenceSchema: string; snippetType: string; isExternal?: boolean }
  documentReferences?: { guid?: string; isExternal?: boolean; referencedDocument?: string; description?: string }[]
  relatedTopics?: string[]
  comments?: BcfComment[]
  viewpoints?: BcfViewpoint[]
}
interface CameraFrame { position: IfcPoint3; direction: IfcPoint3; up: IfcPoint3 }
export interface BcfPerspectiveCamera extends CameraFrame { kind: 'perspective'; fieldOfView: number }
export interface BcfOrthogonalCamera extends CameraFrame { kind: 'orthogonal'; viewToWorldScale: number }
export type BcfCamera = BcfPerspectiveCamera | BcfOrthogonalCamera
export interface BcfClippingPlane { location: IfcPoint3; direction: IfcPoint3 }
export interface BcfLine { startPoint: IfcPoint3; endPoint: IfcPoint3 }
export interface BcfBitmap { format: 'PNG' | 'JPG'; reference: string; location: IfcPoint3; normal: IfcPoint3; up: IfcPoint3; height: number }
export interface BcfComponent { ifcGuid?: string; originatingSystem?: string; authoringToolId?: string }
export interface BcfVisibility { defaultVisibility?: boolean; exceptions?: BcfComponent[] }
export interface BcfColoring { color?: string; components: BcfComponent[] }
export interface BcfComponents {
  viewSetupHints?: { spacesVisible?: boolean; spaceBoundariesVisible?: boolean; openingsVisible?: boolean }
  selection?: BcfComponent[]
  visibility: BcfVisibility
  coloring?: BcfColoring[]
}
export interface BcfVisualization extends Extensible {
  guid: string
  components?: BcfComponents
  orthogonalCamera?: BcfOrthogonalCamera
  perspectiveCamera?: BcfPerspectiveCamera
  lines?: BcfLine[]
  clippingPlanes?: BcfClippingPlane[]
  bitmaps?: BcfBitmap[]
}
export interface BcfViewpoint {
  guid: string
  viewpointFile?: string
  visualization?: BcfVisualization
  snapshotFile?: string
  snapshot?: Uint8Array
  index?: number
}
export interface BcfExportResult { bytes: Uint8Array<ArrayBuffer>; warnings: string[] }
export interface BcfExportOptions {
  compression?: 'store' | 'deflate'
  /** Default output contains only standard BCF XML. Opt in to restore vendor extensions. */
  preserveUnknownXml?: boolean
  /** Set false to restore vendor extensions. An explicit preserveUnknownXml takes precedence. */
  strictXsd?: boolean
}
