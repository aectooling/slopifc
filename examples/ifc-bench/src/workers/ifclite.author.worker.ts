/// <reference lib="webworker" />
import { StepExporter } from '@ifc-lite/export'
import { MutablePropertyView, StoreEditor } from '@ifc-lite/mutations'
import {
  EntityExtractor,
  IfcParser,
  createSyntheticDataStore,
} from '@ifc-lite/parser'
import {
  AUTHOR_MESH_TRIANGLES,
  AUTHOR_MESH_VERTICES,
  assertIdentityAxes,
  assertIdentityAxis2d,
  authorExtrusion,
  authorMeshData,
  authorPosition,
  authorProductName,
  runAuthorEngine,
  type VerifiedContainment,
} from '../bench/author'
import {
  BENCH_STEP_TIMESTAMP,
  benchGuid,
  extractStepFileSchema,
  normalizeAttribute,
  normalizeType,
} from '../bench/workload'

function silenceDiagnostics(): () => void {
  const saved = {
    log: console.log,
    info: console.info,
    debug: console.debug,
    warn: console.warn,
  }
  const noop = () => {}
  console.log = noop
  console.info = noop
  console.debug = noop
  console.warn = noop
  return () => Object.assign(console, saved)
}

const utf8Decoder = new TextDecoder('utf-8')

const STEP_INT_RE = /^[+-]?\d+$/
const STEP_NUM_RE = /^[+-]?\d+(?:\.\d*)?(?:[Ee][+-]?\d+)?$/

function parseRawNumber(raw: string | undefined): number {
  if (raw === undefined || !STEP_NUM_RE.test(raw)) return Number.NaN
  return Number(raw)
}

function parseRawInteger(raw: string | undefined): number {
  if (raw === undefined || !STEP_INT_RE.test(raw)) return Number.NaN
  return Number(raw)
}

/**
 * Split a STEP parameter list at top-level commas while respecting `'...'`
 * strings (with `''` escapes), nested parentheses, and `/* ... *\/` comments.
 */
function splitStepTopLevel(inner: string): string[] {
  const args: string[] = []
  let depth = 0
  let inString = false
  let current = ''
  let i = 0
  while (i < inner.length) {
    const ch = inner[i]
    if (inString) {
      current += ch
      if (ch === "'") {
        if (inner[i + 1] === "'") {
          current += "'"
          i += 2
          continue
        }
        inString = false
      }
      i += 1
      continue
    }
    if (ch === '/' && inner[i + 1] === '*') {
      const end = inner.indexOf('*/', i + 2)
      if (end < 0) {
        throw new Error('ifc-lite verification encountered unclosed STEP comment')
      }
      i = end + 2
      continue
    }
    if (ch === "'") {
      inString = true
      current += ch
    } else if (ch === '(') {
      depth += 1
      current += ch
    } else if (ch === ')') {
      depth -= 1
      if (depth < 0) {
        throw new Error('ifc-lite verification encountered unbalanced STEP parentheses')
      }
      current += ch
    } else if (ch === ',' && depth === 0) {
      args.push(current.trim())
      current = ''
    } else {
      current += ch
    }
    i += 1
  }
  if (inString || depth !== 0) {
    throw new Error('ifc-lite verification encountered malformed STEP parameter list')
  }
  const tail = current.trim()
  if (tail.length > 0 || args.length > 0) {
    args.push(tail)
  }
  return args
}

function extractRawStepArgs(
  source: Uint8Array,
  ref: { byteOffset: number; byteLength: number },
): string[] {
  const text = utf8Decoder.decode(
    source.subarray(ref.byteOffset, ref.byteOffset + ref.byteLength),
  )
  let inString = false
  let open = -1
  let close = -1
  let depth = 0
  for (let i = 0; i < text.length; i += 1) {
    const ch = text[i]
    if (inString) {
      if (ch === "'") {
        if (text[i + 1] === "'") i += 1
        else inString = false
      }
      continue
    }
    if (ch === '/' && text[i + 1] === '*') {
      const end = text.indexOf('*/', i + 2)
      if (end < 0) {
        throw new Error('ifc-lite verification encountered unclosed STEP comment')
      }
      i = end + 1
      continue
    }
    if (ch === "'") {
      inString = true
    } else if (ch === '(') {
      if (open < 0) open = i
      depth += 1
    } else if (ch === ')') {
      depth -= 1
      if (open >= 0 && depth === 0) {
        close = i
        break
      }
    }
  }
  if (inString || open < 0 || close < open) {
    throw new Error('ifc-lite verification encountered malformed STEP entity syntax')
  }
  return splitStepTopLevel(text.slice(open + 1, close))
}

function parseRawListItems(raw: string | undefined): string[] | null {
  if (raw === undefined || !raw.startsWith('(') || !raw.endsWith(')')) {
    return null
  }
  const inner = raw.slice(1, -1).trim()
  if (inner === '') return []
  return splitStepTopLevel(inner)
}

function parseRawPair(raw: string | undefined): [number, number] {
  const items = parseRawListItems(raw)
  if (items === null || items.length !== 2) {
    throw new Error('ifc-lite verification expected a 2-element numeric tuple')
  }
  return [parseRawNumber(items[0]), parseRawNumber(items[1])]
}

function parseRawTriple(raw: string | undefined): [number, number, number] {
  const items = parseRawListItems(raw)
  if (items === null || items.length !== 3) {
    throw new Error('ifc-lite verification expected a 3-element numeric tuple')
  }
  return [
    parseRawNumber(items[0]),
    parseRawNumber(items[1]),
    parseRawNumber(items[2]),
  ]
}

function parseRawIntTriple(raw: string | undefined): [number, number, number] {
  const items = parseRawListItems(raw)
  if (items === null || items.length !== 3) {
    throw new Error('ifc-lite verification expected a 3-element integer tuple')
  }
  return [
    parseRawInteger(items[0]),
    parseRawInteger(items[1]),
    parseRawInteger(items[2]),
  ]
}

function parseRawTripleList(
  raw: string | undefined,
  integerOnly: boolean,
): [number, number, number][] {
  const items = parseRawListItems(raw)
  if (items === null) {
    throw new Error('ifc-lite verification expected a STEP tuple list')
  }
  const parseTuple = integerOnly ? parseRawIntTriple : parseRawTriple
  const out: [number, number, number][] = new Array(items.length)
  for (let i = 0; i < items.length; i += 1) {
    out[i] = parseTuple(items[i])
  }
  return out
}

function parseRawOptionalIntList(
  raw: string | undefined,
  label: string,
): number[] | null {
  if (raw === '$') return null
  const items = parseRawListItems(raw)
  if (items === null) {
    throw new Error(`ifc-lite verification malformed ${label}`)
  }
  return items.map((item) => parseRawInteger(item))
}

function parseRawRefOrNull(raw: string | undefined): number | null {
  if (raw === undefined) return null
  const match = /^#(\d+)$/.exec(raw)
  return match !== null ? Number(match[1]) : null
}

function parseRawRef(raw: string | undefined, label: string): number {
  const id = parseRawRefOrNull(raw)
  if (id === null) {
    throw new Error(`ifc-lite verification expected #ref for ${label}, got ${raw ?? 'missing'}`)
  }
  return id
}

function parseRawOptionalRef(
  raw: string | undefined,
  label: string,
): number | null {
  if (raw === '$') return null
  return parseRawRef(raw, label)
}

function parseRawRefList(raw: string | undefined): number[] | null {
  if (raw === undefined || !raw.startsWith('(') || !raw.endsWith(')')) {
    return null
  }
  const inner = raw.slice(1, -1).trim()
  if (inner === '') return []
  const items = splitStepTopLevel(inner)
  const ids: number[] = new Array(items.length)
  for (let i = 0; i < items.length; i += 1) {
    const id = parseRawRefOrNull(items[i])
    if (id === null) return null
    ids[i] = id
  }
  return ids
}

function parseRawEnum(raw: string | undefined): string {
  if (raw === undefined) return ''
  const match = /^\.([A-Za-z0-9_]+)\.$/.exec(raw)
  return match !== null ? match[1].toUpperCase() : ''
}

function parseRawBoolean(raw: string | undefined): boolean | null {
  const token = parseRawEnum(raw)
  if (token === 'T') return true
  if (token === 'F') return false
  return null
}

runAuthorEngine(
  'ifc-lite',
  async ({ kind, count, collector, phase, markVerify }) => {
    const restore = silenceDiagnostics()
    try {
      const parser = await phase('init', () => new IfcParser())

      const meshes =
        kind === 'mesh'
          ? Array.from({ length: count }, (_, index) => authorMeshData(index))
          : null

      let store!: ReturnType<typeof createSyntheticDataStore>
      let view!: MutablePropertyView

      await phase('author', () => {
        store = createSyntheticDataStore({
          schemaVersion: 'IFC4',
          fileSize: 0,
          entities: [],
        })
        view = new MutablePropertyView(store.properties, 'author')
        const editor = new StoreEditor(store, view)

        const u1 = editor.addEntity('IfcSIUnit', ['*', '.LENGTHUNIT.', null, '.METRE.']).expressId
        const u2 = editor.addEntity('IfcSIUnit', ['*', '.AREAUNIT.', null, '.SQUARE_METRE.']).expressId
        const u3 = editor.addEntity('IfcSIUnit', ['*', '.VOLUMEUNIT.', null, '.CUBIC_METRE.']).expressId
        const u4 = editor.addEntity('IfcSIUnit', ['*', '.PLANEANGLEUNIT.', null, '.RADIAN.']).expressId
        const units = editor.addEntity('IfcUnitAssignment', [
          [`#${u1}`, `#${u2}`, `#${u3}`, `#${u4}`],
        ]).expressId
        const origin = editor.addEntity('IfcCartesianPoint', [
          [{ real: 0 }, { real: 0 }, { real: 0 }],
        ]).expressId
        const axis = editor.addEntity('IfcAxis2Placement3D', [
          `#${origin}`,
          null,
          null,
        ]).expressId
        const context = editor.addEntity('IfcGeometricRepresentationContext', [
          null,
          'Model',
          3,
          { real: 1e-5 },
          `#${axis}`,
          null,
        ]).expressId
        const body = editor.addEntity('IfcGeometricRepresentationSubContext', [
          'Body',
          'Model',
          '*',
          '*',
          '*',
          '*',
          `#${context}`,
          null,
          '.MODEL_VIEW.',
          null,
        ]).expressId
        const project = editor.addEntity('IfcProject', [
          benchGuid(16),
          null,
          'IFC Bench',
          null,
          null,
          null,
          null,
          [`#${context}`],
          `#${units}`,
        ]).expressId
        const sitePlacement = editor.addEntity('IfcLocalPlacement', [
          null,
          `#${axis}`,
        ]).expressId
        const site = editor.addEntity('IfcSite', [
          benchGuid(18),
          null,
          'Site',
          null,
          null,
          `#${sitePlacement}`,
          null,
          null,
          '.ELEMENT.',
          null,
          null,
          null,
          null,
          null,
        ]).expressId
        const bldgPlacement = editor.addEntity('IfcLocalPlacement', [
          `#${sitePlacement}`,
          `#${axis}`,
        ]).expressId
        const building = editor.addEntity('IfcBuilding', [
          benchGuid(20),
          null,
          'Building',
          null,
          null,
          `#${bldgPlacement}`,
          null,
          null,
          '.ELEMENT.',
          null,
          null,
          null,
        ]).expressId
        const storeyPlacement = editor.addEntity('IfcLocalPlacement', [
          `#${bldgPlacement}`,
          `#${axis}`,
        ]).expressId
        const storey = editor.addEntity('IfcBuildingStorey', [
          benchGuid(22),
          null,
          'Storey',
          null,
          null,
          `#${storeyPlacement}`,
          null,
          null,
          '.ELEMENT.',
          null,
        ]).expressId
        editor.addEntity('IfcRelAggregates', [
          benchGuid(23),
          null,
          null,
          null,
          `#${project}`,
          [`#${site}`],
        ])
        editor.addEntity('IfcRelAggregates', [
          benchGuid(24),
          null,
          null,
          null,
          `#${site}`,
          [`#${building}`],
        ])
        editor.addEntity('IfcRelAggregates', [
          benchGuid(25),
          null,
          null,
          null,
          `#${building}`,
          [`#${storey}`],
        ])

        const zDir =
          kind === 'extrusion'
            ? editor.addEntity('IfcDirection', [
                [{ real: 0 }, { real: 0 }, { real: 1 }],
              ]).expressId
            : 0
        const memberRefs: string[] = new Array(count)

        for (let index = 0; index < count; index += 1) {
          let itemId: number
          let repType: string
          if (kind === 'extrusion') {
            const [width, height, depth] = authorExtrusion(index)
            const profile = editor.addEntity('IfcRectangleProfileDef', [
              '.AREA.',
              null,
              null,
              { real: width },
              { real: height },
            ]).expressId
            itemId = editor.addEntity('IfcExtrudedAreaSolid', [
              `#${profile}`,
              `#${axis}`,
              `#${zDir}`,
              { real: depth },
            ]).expressId
            repType = 'SweptSolid'
          } else {
            const data = meshes![index]
            const points: [number, number, number][] = new Array(
              AUTHOR_MESH_VERTICES,
            )
            for (let v = 0; v < AUTHOR_MESH_VERTICES; v += 1) {
              points[v] = [
                data.positions[v * 3],
                data.positions[v * 3 + 1],
                data.positions[v * 3 + 2],
              ]
            }
            const triangles: [number, number, number][] = new Array(
              AUTHOR_MESH_TRIANGLES,
            )
            for (let t = 0; t < AUTHOR_MESH_TRIANGLES; t += 1) {
              triangles[t] = [
                data.indices[t * 3] + 1,
                data.indices[t * 3 + 1] + 1,
                data.indices[t * 3 + 2] + 1,
              ]
            }
            const ptList = editor.addEntity('IfcCartesianPointList3D', [
              points,
            ]).expressId
            itemId = editor.addEntity('IfcTriangulatedFaceSet', [
              `#${ptList}`,
              null,
              true,
              triangles,
              null,
            ]).expressId
            repType = 'Tessellation'
          }

          const shape = editor.addEntity('IfcShapeRepresentation', [
            `#${body}`,
            'Body',
            repType,
            [`#${itemId}`],
          ]).expressId
          const definition = editor.addEntity('IfcProductDefinitionShape', [
            null,
            null,
            [`#${shape}`],
          ]).expressId
          const pos = authorPosition(index)
          const locPt = editor.addEntity('IfcCartesianPoint', [
            [{ real: pos[0] }, { real: pos[1] }, { real: pos[2] }],
          ]).expressId
          const locAxis = editor.addEntity('IfcAxis2Placement3D', [
            `#${locPt}`,
            null,
            null,
          ]).expressId
          const local = editor.addEntity('IfcLocalPlacement', [
            `#${storeyPlacement}`,
            `#${locAxis}`,
          ]).expressId
          const prod = editor.addEntity('IfcBuildingElementProxy', [
            benchGuid(30_000_000 + index),
            null,
            authorProductName(index),
            null,
            null,
            `#${local}`,
            `#${definition}`,
            null,
            '.NOTDEFINED.',
          ]).expressId
          memberRefs[index] = `#${prod}`
        }

        editor.addEntity('IfcRelContainedInSpatialStructure', [
          benchGuid(50_000_000),
          null,
          null,
          null,
          memberRefs,
          `#${storey}`,
        ])
      })

      const savedBytes = await phase('save', () =>
        new StepExporter(store, view).export({
          schema: 'IFC4',
          applyMutations: true,
          timeStamp: BENCH_STEP_TIMESTAMP,
        }).content,
      )

      // Round-trip verify authored scaffold, containment and geometry outside timers.
      markVerify()
      collector.checkSavedStep(savedBytes)

      const verifyBuffer = savedBytes.buffer.slice(
        savedBytes.byteOffset,
        savedBytes.byteOffset + savedBytes.byteLength,
      )
      const verifyStore = await parser.parseColumnar(verifyBuffer)
      if (verifyStore.source === undefined) {
        throw new Error('ifc-lite verification produced no source buffer')
      }
      const extractor = new EntityExtractor(verifyStore.source)
      const sourceBytes = verifyStore.source.materialize()
      const lookupRef = (id: number) =>
        verifyStore.entityIndex.byId.get(id) ??
        verifyStore.deferredEntityIndex?.get(id)
      const getEntity = (id: number) => {
        const ref = lookupRef(id)
        const entity = ref ? extractor.extractEntity(ref) : null
        if (entity === null) {
          throw new Error(`ifc-lite verification could not read #${id}`)
        }
        return entity
      }
      const getRawArgs = (id: number, expectedType?: string): string[] => {
        if (expectedType !== undefined) {
          const entity = getEntity(id)
          if (normalizeType(entity.type) !== expectedType) {
            throw new Error(
              `ifc-lite verification expected ${expectedType} for #${id}, got ${entity.type}`,
            )
          }
        }
        const ref = lookupRef(id)
        if (ref === undefined) {
          throw new Error(`ifc-lite verification could not locate raw #${id}`)
        }
        return extractRawStepArgs(sourceBytes, ref)
      }

      const schema = extractStepFileSchema(savedBytes)
      const firstId = (type: string) =>
        verifyStore.entityIndex.byType.get(type)?.[0] ?? null

      const readAxis3dOrigin = (
        axisId: number,
        label: string,
      ): [number, number, number] => {
        const raw = getRawArgs(axisId, 'IFCAXIS2PLACEMENT3D')
        const locId = parseRawRef(raw[0], `${label} Location`)
        const axisDirId = parseRawOptionalRef(raw[1], `${label} Axis`)
        const refDirId = parseRawOptionalRef(raw[2], `${label} RefDirection`)
        assertIdentityAxes(
          label,
          axisDirId !== null
            ? parseRawTriple(getRawArgs(axisDirId, 'IFCDIRECTION')[0])
            : null,
          refDirId !== null
            ? parseRawTriple(getRawArgs(refDirId, 'IFCDIRECTION')[0])
            : null,
        )
        return parseRawTriple(getRawArgs(locId, 'IFCCARTESIANPOINT')[0])
      }

      const readAxis2dOrigin = (
        axisId: number,
        label: string,
      ): [number, number] => {
        const raw = getRawArgs(axisId, 'IFCAXIS2PLACEMENT2D')
        const locId = parseRawRef(raw[0], `${label} Location`)
        const refDirId = parseRawOptionalRef(raw[1], `${label} RefDirection`)
        const origin = parseRawPair(getRawArgs(locId, 'IFCCARTESIANPOINT')[0])
        assertIdentityAxis2d(
          label,
          origin,
          refDirId !== null
            ? parseRawPair(getRawArgs(refDirId, 'IFCDIRECTION')[0])
            : null,
        )
        return origin
      }

      const isZeroTriple = (triple: readonly [number, number, number]) =>
        Math.abs(triple[0]) <= 1e-5 &&
        Math.abs(triple[1]) <= 1e-5 &&
        Math.abs(triple[2]) <= 1e-5

      const aggregates: [number, number][] = []
      let malformedAggregates = false
      for (const relId of verifyStore.entityIndex.byType.get('IFCRELAGGREGATES') ??
        []) {
        const raw = getRawArgs(relId)
        const parent = parseRawRefOrNull(raw[4])
        const children = parseRawRefList(raw[5])
        if (parent === null || children === null || children.length === 0) {
          malformedAggregates = true
          continue
        }
        for (const child of children) {
          aggregates.push([parent, child])
        }
      }

      const containments: VerifiedContainment[] = []
      for (const relId of verifyStore.entityIndex.byType.get(
        'IFCRELCONTAINEDINSPATIALSTRUCTURE',
      ) ?? []) {
        const raw = getRawArgs(relId)
        const structureId = parseRawRefOrNull(raw[5])
        const productIds = parseRawRefList(raw[4])
        containments.push({ relId, structureId, productIds })
      }

      const siUnitCount = (
        verifyStore.entityIndex.byType.get('IFCSIUNIT') ?? []
      ).length
      let hasBodySubcontext = false
      for (const subId of verifyStore.entityIndex.byType.get(
        'IFCGEOMETRICREPRESENTATIONSUBCONTEXT',
      ) ?? []) {
        const sub = getEntity(subId)
        if (
          normalizeAttribute(sub.attributes[0]) === 'Body' &&
          normalizeAttribute(sub.attributes[1]) === 'Model'
        ) {
          hasBodySubcontext = true
          break
        }
      }

      const projectId = firstId('IFCPROJECT')
      const siteId = firstId('IFCSITE')
      const buildingId = firstId('IFCBUILDING')
      const storeyId = firstId('IFCBUILDINGSTOREY')

      let storeyPlacementId: number | null = null
      let spatialOriginOk = false
      if (siteId !== null && buildingId !== null && storeyId !== null) {
        const sitePlId = parseRawRefOrNull(getRawArgs(siteId)[5])
        const bldgPlId = parseRawRefOrNull(getRawArgs(buildingId)[5])
        const storeyPlId = parseRawRefOrNull(getRawArgs(storeyId)[5])
        if (sitePlId !== null && bldgPlId !== null && storeyPlId !== null) {
          storeyPlacementId = storeyPlId
          const sitePlRaw = getRawArgs(sitePlId, 'IFCLOCALPLACEMENT')
          const bldgPlRaw = getRawArgs(bldgPlId, 'IFCLOCALPLACEMENT')
          const storeyPlRaw = getRawArgs(storeyPlId, 'IFCLOCALPLACEMENT')
          const siteOrigin = readAxis3dOrigin(
            parseRawRef(sitePlRaw[1], 'site RelativePlacement'),
            'site',
          )
          const bldgOrigin = readAxis3dOrigin(
            parseRawRef(bldgPlRaw[1], 'building RelativePlacement'),
            'building',
          )
          const storeyOrigin = readAxis3dOrigin(
            parseRawRef(storeyPlRaw[1], 'storey RelativePlacement'),
            'storey',
          )
          spatialOriginOk =
            parseRawOptionalRef(sitePlRaw[0], 'site PlacementRelTo') === null &&
            parseRawOptionalRef(bldgPlRaw[0], 'building PlacementRelTo') ===
              sitePlId &&
            parseRawOptionalRef(storeyPlRaw[0], 'storey PlacementRelTo') ===
              bldgPlId &&
            isZeroTriple(siteOrigin) &&
            isZeroTriple(bldgOrigin) &&
            isZeroTriple(storeyOrigin)
        }
      }

      collector.setScaffold({
        schema,
        projectId,
        siteId,
        buildingId,
        storeyId,
        storeyPlacementId,
        spatialOriginOk,
        aggregates,
        malformedAggregates,
        containments,
        siUnitCount,
        hasBodySubcontext,
      })

      for (const productId of verifyStore.entityIndex.byType.get(
        'IFCBUILDINGELEMENTPROXY',
      ) ?? []) {
        const product = getEntity(productId)
        const productRaw = getRawArgs(productId)
        const name = normalizeAttribute(product.attributes[2])
        const localId = parseRawRef(productRaw[5], `${name} ObjectPlacement`)
        const localRaw = getRawArgs(localId, 'IFCLOCALPLACEMENT')
        const parentPlacementId = parseRawOptionalRef(
          localRaw[0],
          `${name} PlacementRelTo`,
        )
        const placement = readAxis3dOrigin(
          parseRawRef(localRaw[1], `${name} RelativePlacement`),
          name,
        )

        const pdsId = parseRawRef(productRaw[6], `${name} Representation`)
        const repIds = parseRawRefList(
          getRawArgs(pdsId, 'IFCPRODUCTDEFINITIONSHAPE')[2],
        )
        if (repIds === null || repIds.length !== 1) {
          throw new Error(`ifc-lite verification expected 1 representation on ${name}`)
        }
        const itemIds = parseRawRefList(
          getRawArgs(repIds[0], 'IFCSHAPEREPRESENTATION')[3],
        )
        if (itemIds === null || itemIds.length !== 1) {
          throw new Error(`ifc-lite verification expected 1 geometry item on ${name}`)
        }
        const itemId = itemIds[0]
        const item = getEntity(itemId)
        const itemRaw = getRawArgs(itemId)

        if (kind === 'extrusion') {
          if (normalizeType(item.type) !== 'IFCEXTRUDEDAREASOLID') {
            throw new Error(
              `ifc-lite verification expected IfcExtrudedAreaSolid on ${name}, got ${item.type}`,
            )
          }
          const profileId = parseRawRef(itemRaw[0], `${name} SweptArea`)
          const profile = getEntity(profileId)
          const profileRaw = getRawArgs(profileId)
          if (normalizeType(profile.type) !== 'IFCRECTANGLEPROFILEDEF') {
            throw new Error(
              `ifc-lite verification expected IfcRectangleProfileDef on ${name}, got ${profile.type}`,
            )
          }
          if (parseRawEnum(profileRaw[0]) !== 'AREA') {
            throw new Error(
              `ifc-lite verification expected ProfileType=.AREA. on ${name}`,
            )
          }
          const profilePosId = parseRawOptionalRef(
            profileRaw[2],
            `${name} profile Position`,
          )
          const profileOrigin: [number, number] =
            profilePosId !== null
              ? readAxis2dOrigin(profilePosId, `${name} profile`)
              : [0, 0]
          const solidPosId = parseRawOptionalRef(
            itemRaw[1],
            `${name} solid Position`,
          )
          const solidOrigin: [number, number, number] =
            solidPosId !== null
              ? readAxis3dOrigin(solidPosId, `${name} solid`)
              : [0, 0, 0]
          const dirId = parseRawRef(itemRaw[2], `${name} ExtrudedDirection`)
          const extrusionDirection = parseRawTriple(
            getRawArgs(dirId, 'IFCDIRECTION')[0],
          )
          collector.addExtrusion(
            productId,
            name,
            placement,
            parentPlacementId,
            extrusionDirection,
            solidOrigin,
            profileOrigin,
            parseRawNumber(profileRaw[3]),
            parseRawNumber(profileRaw[4]),
            parseRawNumber(itemRaw[3]),
          )
        } else {
          if (normalizeType(item.type) !== 'IFCTRIANGULATEDFACESET') {
            throw new Error(
              `ifc-lite verification expected IfcTriangulatedFaceSet on ${name}, got ${item.type}`,
            )
          }
          const ptListId = parseRawRef(itemRaw[0], `${name} Coordinates`)
          const ptListRaw = getRawArgs(ptListId, 'IFCCARTESIANPOINTLIST3D')
          const vertices = parseRawTripleList(ptListRaw[0], false)
          const triangles = parseRawTripleList(itemRaw[3], true)
          const pnIndex = parseRawOptionalIntList(
            itemRaw[4],
            `PnIndex on ${name}`,
          )
          collector.addMesh(
            productId,
            name,
            placement,
            parentPlacementId,
            parseRawBoolean(itemRaw[2]),
            vertices,
            triangles,
            pnIndex,
          )
        }
      }

      return {
        engineVersion: __IFC_LITE_VERSION__,
        schema,
        entities: verifyStore.entityCount,
        savedByteLength: savedBytes.byteLength,
        notes: [
          'Builds overlay entities in createSyntheticDataStore + @ifc-lite/mutations StoreEditor, then formats and serializes every STEP line in @ifc-lite/export StepExporter during save.',
          'Parser console diagnostics are silenced during the run.',
        ],
      }
    } finally {
      restore()
    }
  },
)
