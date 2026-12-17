/// <reference lib="webworker" />
import {
  ENUM,
  IFCAXIS2PLACEMENT2D,
  IFCAXIS2PLACEMENT3D,
  IFCBUILDING,
  IFCBUILDINGELEMENTPROXY,
  IFCBUILDINGSTOREY,
  IFCCARTESIANPOINT,
  IFCCARTESIANPOINTLIST3D,
  IFCDIRECTION,
  IFCEXTRUDEDAREASOLID,
  IFCGEOMETRICREPRESENTATIONCONTEXT,
  IFCGEOMETRICREPRESENTATIONSUBCONTEXT,
  IFCLOCALPLACEMENT,
  IFCPRODUCTDEFINITIONSHAPE,
  IFCPROJECT,
  IFCRECTANGLEPROFILEDEF,
  IFCRELAGGREGATES,
  IFCRELCONTAINEDINSPATIALSTRUCTURE,
  IFCSHAPEREPRESENTATION,
  IFCSITE,
  IFCSIUNIT,
  IFCTRIANGULATEDFACESET,
  IFCUNITASSIGNMENT,
  INTEGER,
  IfcAPI,
  REAL,
  REF,
  STRING,
  Schemas,
} from 'web-ifc'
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
  benchGuid,
  decodeStepString,
  extractStepFileSchema,
} from '../bench/workload'

const ref = (value: number) => ({ type: REF, value })
const real = (value: number) => ({ type: REAL, value, internalValue: value })
const int = (value: number) => ({ type: INTEGER, value, internalValue: value })
const str = (value: string) => ({ type: STRING, value })
const en = (value: string) => ({ type: ENUM, value })
/** `web-ifc` serializes `undefined` as STEP `*` (derived) and `null` as `$`. */
const derived = () => undefined

function disposeVector(vector: unknown): void {
  const handle = vector as { delete?: () => void } | null | undefined
  handle?.delete?.()
}

function readIdsOfType(api: IfcAPI, modelId: number, typeCode: number): number[] {
  const vec = api.GetLineIDsWithType(modelId, typeCode, false)
  const out: number[] = new Array(vec.size())
  try {
    for (let i = 0; i < out.length; i += 1) out[i] = vec.get(i)
  } finally {
    disposeVector(vec)
  }
  return out
}

interface RawToken {
  type: number
  value: unknown
}

function isRawToken(entry: unknown): entry is RawToken {
  return (
    typeof entry === 'object' &&
    entry !== null &&
    'type' in entry &&
    'value' in entry
  )
}

function rawRefOrNull(arg: unknown): number | null {
  return isRawToken(arg) && arg.type === REF && typeof arg.value === 'number'
    ? arg.value
    : null
}

function rawRef(arg: unknown, label: string): number {
  const id = rawRefOrNull(arg)
  if (id === null) {
    throw new Error(`web-ifc verification expected #ref for ${label}`)
  }
  return id
}

function rawOptionalRef(arg: unknown, label: string): number | null {
  if (arg === null) return null
  return rawRef(arg, label)
}

function rawRefList(arg: unknown): number[] | null {
  if (!Array.isArray(arg)) return null
  const ids: number[] = new Array(arg.length)
  for (let i = 0; i < arg.length; i += 1) {
    const id = rawRefOrNull(arg[i])
    if (id === null) return null
    ids[i] = id
  }
  return ids
}

function rawNumber(entry: unknown): number {
  if (!isRawToken(entry) || (entry.type !== REAL && entry.type !== INTEGER)) {
    return Number.NaN
  }
  return Number(entry.value)
}

function rawInteger(entry: unknown): number {
  if (!isRawToken(entry) || entry.type !== INTEGER) {
    return Number.NaN
  }
  return Number(entry.value)
}

function rawString(entry: unknown): string {
  if (!isRawToken(entry) || entry.type !== STRING || typeof entry.value !== 'string') {
    return ''
  }
  return decodeStepString(entry.value)
}

function rawEnum(entry: unknown): string {
  if (!isRawToken(entry) || entry.type !== ENUM || typeof entry.value !== 'string') {
    return ''
  }
  return entry.value.trim().toUpperCase()
}

function rawBoolean(entry: unknown): boolean | null {
  if (!isRawToken(entry) || entry.type !== ENUM) return null
  if (entry.value === true) return true
  if (entry.value === false) return false
  if (typeof entry.value === 'string') {
    const token = entry.value.trim().toUpperCase()
    if (token === 'T') return true
    if (token === 'F') return false
  }
  return null
}

function rawPair(values: unknown): [number, number] {
  if (!Array.isArray(values) || values.length !== 2) {
    throw new Error('web-ifc verification expected a 2-element tuple')
  }
  return [rawNumber(values[0]), rawNumber(values[1])]
}

function rawTriple(values: unknown): [number, number, number] {
  if (!Array.isArray(values) || values.length !== 3) {
    throw new Error('web-ifc verification expected a 3-element tuple')
  }
  return [rawNumber(values[0]), rawNumber(values[1]), rawNumber(values[2])]
}

function rawIntTriple(values: unknown): [number, number, number] {
  if (!Array.isArray(values) || values.length !== 3) {
    throw new Error('web-ifc verification expected a 3-element integer tuple')
  }
  return [rawInteger(values[0]), rawInteger(values[1]), rawInteger(values[2])]
}

runAuthorEngine(
  'web-ifc',
  async ({ kind, count, wasmUrl, collector, phase, markVerify }) => {
    if (wasmUrl === undefined) {
      throw new Error('web-ifc author worker did not receive a WASM URL')
    }
    const api = await phase('init', async () => {
      const instance = new IfcAPI()
      await instance.Init(
        (path) =>
          path.endsWith('.wasm') ? wasmUrl : new URL(path, wasmUrl).href,
        true,
      )
      return instance
    })

    const meshes =
      kind === 'mesh'
        ? Array.from({ length: count }, (_, index) => authorMeshData(index))
        : null

    let modelId = -1
    let savedBytes: Uint8Array
    try {
      await phase('author', () => {
        modelId = api.CreateModel({ schema: Schemas.IFC4 })
        let nextId = 1
        const add = (type: number, args: unknown[]) => {
          const ID = nextId++
          api.WriteRawLineData(modelId, { ID, type, arguments: args })
          return ID
        }
        const point = (xyz: readonly [number, number, number]) =>
          add(IFCCARTESIANPOINT, [xyz.map(real)])
        const placement3d = (xyz: readonly [number, number, number]) =>
          add(IFCAXIS2PLACEMENT3D, [ref(point(xyz)), null, null])

        const u1 = add(IFCSIUNIT, [derived(), en('LENGTHUNIT'), null, en('METRE')])
        const u2 = add(IFCSIUNIT, [derived(), en('AREAUNIT'), null, en('SQUARE_METRE')])
        const u3 = add(IFCSIUNIT, [derived(), en('VOLUMEUNIT'), null, en('CUBIC_METRE')])
        const u4 = add(IFCSIUNIT, [derived(), en('PLANEANGLEUNIT'), null, en('RADIAN')])
        const units = add(IFCUNITASSIGNMENT, [[ref(u1), ref(u2), ref(u3), ref(u4)]])
        const axis = placement3d([0, 0, 0])
        const context = add(IFCGEOMETRICREPRESENTATIONCONTEXT, [
          null,
          str('Model'),
          int(3),
          real(1e-5),
          ref(axis),
          null,
        ])
        const body = add(IFCGEOMETRICREPRESENTATIONSUBCONTEXT, [
          str('Body'),
          str('Model'),
          derived(),
          derived(),
          derived(),
          derived(),
          ref(context),
          null,
          en('MODEL_VIEW'),
          null,
        ])
        const project = add(IFCPROJECT, [
          str(benchGuid(16)),
          null,
          str('IFC Bench'),
          null,
          null,
          null,
          null,
          [ref(context)],
          ref(units),
        ])
        const sitePlacement = add(IFCLOCALPLACEMENT, [null, ref(axis)])
        const site = add(IFCSITE, [
          str(benchGuid(18)),
          null,
          str('Site'),
          null,
          null,
          ref(sitePlacement),
          null,
          null,
          en('ELEMENT'),
          null,
          null,
          null,
          null,
          null,
        ])
        const bldgPlacement = add(IFCLOCALPLACEMENT, [ref(sitePlacement), ref(axis)])
        const building = add(IFCBUILDING, [
          str(benchGuid(20)),
          null,
          str('Building'),
          null,
          null,
          ref(bldgPlacement),
          null,
          null,
          en('ELEMENT'),
          null,
          null,
          null,
        ])
        const storeyPlacement = add(IFCLOCALPLACEMENT, [ref(bldgPlacement), ref(axis)])
        const storey = add(IFCBUILDINGSTOREY, [
          str(benchGuid(22)),
          null,
          str('Storey'),
          null,
          null,
          ref(storeyPlacement),
          null,
          null,
          en('ELEMENT'),
          null,
        ])
        add(IFCRELAGGREGATES, [str(benchGuid(23)), null, null, null, ref(project), [ref(site)]])
        add(IFCRELAGGREGATES, [str(benchGuid(24)), null, null, null, ref(site), [ref(building)]])
        add(IFCRELAGGREGATES, [str(benchGuid(25)), null, null, null, ref(building), [ref(storey)]])

        const zDir =
          kind === 'extrusion'
            ? add(IFCDIRECTION, [[real(0), real(0), real(1)]])
            : 0
        const members: { type: number; value: number }[] = new Array(count)

        for (let index = 0; index < count; index += 1) {
          let itemId: number
          let repType: string
          if (kind === 'extrusion') {
            const [width, height, depth] = authorExtrusion(index)
            const profile = add(IFCRECTANGLEPROFILEDEF, [
              en('AREA'),
              null,
              null,
              real(width),
              real(height),
            ])
            itemId = add(IFCEXTRUDEDAREASOLID, [
              ref(profile),
              ref(axis),
              ref(zDir),
              real(depth),
            ])
            repType = 'SweptSolid'
          } else {
            const data = meshes![index]
            const coordList = new Array(AUTHOR_MESH_VERTICES)
            for (let v = 0; v < AUTHOR_MESH_VERTICES; v += 1) {
              coordList[v] = [
                real(data.positions[v * 3]),
                real(data.positions[v * 3 + 1]),
                real(data.positions[v * 3 + 2]),
              ]
            }
            const coordIndex = new Array(AUTHOR_MESH_TRIANGLES)
            for (let t = 0; t < AUTHOR_MESH_TRIANGLES; t += 1) {
              coordIndex[t] = [
                int(data.indices[t * 3] + 1),
                int(data.indices[t * 3 + 1] + 1),
                int(data.indices[t * 3 + 2] + 1),
              ]
            }
            const ptList = add(IFCCARTESIANPOINTLIST3D, [coordList])
            itemId = add(IFCTRIANGULATEDFACESET, [
              ref(ptList),
              null,
              en('T'),
              coordIndex,
              null,
            ])
            repType = 'Tessellation'
          }

          const shape = add(IFCSHAPEREPRESENTATION, [
            ref(body),
            str('Body'),
            str(repType),
            [ref(itemId)],
          ])
          const definition = add(IFCPRODUCTDEFINITIONSHAPE, [null, null, [ref(shape)]])
          const local = add(IFCLOCALPLACEMENT, [
            ref(storeyPlacement),
            ref(placement3d(authorPosition(index))),
          ])
          const prodId = add(IFCBUILDINGELEMENTPROXY, [
            str(benchGuid(30_000_000 + index)),
            null,
            str(authorProductName(index)),
            null,
            null,
            ref(local),
            ref(definition),
            null,
            en('NOTDEFINED'),
          ])
          members[index] = ref(prodId)
        }

        add(IFCRELCONTAINEDINSPATIALSTRUCTURE, [
          str(benchGuid(50_000_000)),
          null,
          null,
          null,
          members,
          ref(storey),
        ])
      })

      savedBytes = await phase('save', () => api.SaveModel(modelId))
      markVerify()
    } finally {
      if (modelId >= 0) api.CloseModel(modelId)
    }

    // Round-trip verify authored scaffold, containment and geometry outside timers.
    collector.checkSavedStep(savedBytes)

    const verifyId = api.OpenModel(savedBytes)
    let entityCount = 0
    let schema = ''
    try {
      const allLines = api.GetAllLines(verifyId)
      try {
        entityCount = allLines.size()
      } finally {
        disposeVector(allLines)
      }
      schema = extractStepFileSchema(savedBytes)
      const getRaw = (id: number, expectedType?: number, label?: string) => {
        const line = api.GetRawLineData(verifyId, id) as {
          ID: number
          type: number
          arguments: unknown[]
        }
        if (expectedType !== undefined && line.type !== expectedType) {
          throw new Error(
            `web-ifc verification unexpected entity type for ${label ?? `#${id}`}`,
          )
        }
        return line
      }

      const readAxis3dOrigin = (
        axisId: number,
        label: string,
      ): [number, number, number] => {
        const axis = getRaw(axisId, IFCAXIS2PLACEMENT3D, label)
        const locId = rawRef(axis.arguments[0], `${label} Location`)
        const axisDirId = rawOptionalRef(axis.arguments[1], `${label} Axis`)
        const refDirId = rawOptionalRef(
          axis.arguments[2],
          `${label} RefDirection`,
        )
        const axisDir =
          axisDirId !== null
            ? rawTriple(
                getRaw(axisDirId, IFCDIRECTION, `${label} Axis`).arguments[0],
              )
            : null
        const refDir =
          refDirId !== null
            ? rawTriple(
                getRaw(refDirId, IFCDIRECTION, `${label} RefDirection`)
                  .arguments[0],
              )
            : null
        assertIdentityAxes(label, axisDir, refDir)
        return rawTriple(
          getRaw(locId, IFCCARTESIANPOINT, `${label} Location`).arguments[0],
        )
      }

      const readAxis2dOrigin = (
        axisId: number,
        label: string,
      ): [number, number] => {
        const axis = getRaw(axisId, IFCAXIS2PLACEMENT2D, label)
        const locId = rawRef(axis.arguments[0], `${label} Location`)
        const refDirId = rawOptionalRef(
          axis.arguments[1],
          `${label} RefDirection`,
        )
        const origin = rawPair(
          getRaw(locId, IFCCARTESIANPOINT, `${label} 2D Location`).arguments[0],
        )
        const refDir =
          refDirId !== null
            ? rawPair(
                getRaw(refDirId, IFCDIRECTION, `${label} 2D RefDirection`)
                  .arguments[0],
              )
            : null
        assertIdentityAxis2d(label, origin, refDir)
        return origin
      }

      const isZeroTriple = (triple: readonly [number, number, number]) =>
        Math.abs(triple[0]) <= 1e-5 &&
        Math.abs(triple[1]) <= 1e-5 &&
        Math.abs(triple[2]) <= 1e-5

      const aggregates: [number, number][] = []
      let malformedAggregates = false
      for (const relId of readIdsOfType(api, verifyId, IFCRELAGGREGATES)) {
        const rel = getRaw(relId)
        const parent = rawRefOrNull(rel.arguments[4])
        const children = rawRefList(rel.arguments[5])
        if (parent === null || children === null || children.length === 0) {
          malformedAggregates = true
          continue
        }
        for (const child of children) {
          aggregates.push([parent, child])
        }
      }

      const containments: VerifiedContainment[] = []
      for (const relId of readIdsOfType(
        api,
        verifyId,
        IFCRELCONTAINEDINSPATIALSTRUCTURE,
      )) {
        const rel = getRaw(relId)
        const structureId = rawRefOrNull(rel.arguments[5])
        const productIds = rawRefList(rel.arguments[4])
        containments.push({ relId, structureId, productIds })
      }

      const siUnitCount = readIdsOfType(api, verifyId, IFCSIUNIT).length
      let hasBodySubcontext = false
      for (const subId of readIdsOfType(
        api,
        verifyId,
        IFCGEOMETRICREPRESENTATIONSUBCONTEXT,
      )) {
        const sub = getRaw(subId)
        if (
          rawString(sub.arguments[0]) === 'Body' &&
          rawString(sub.arguments[1]) === 'Model'
        ) {
          hasBodySubcontext = true
          break
        }
      }

      const projectId = readIdsOfType(api, verifyId, IFCPROJECT)[0] ?? null
      const siteId = readIdsOfType(api, verifyId, IFCSITE)[0] ?? null
      const buildingId = readIdsOfType(api, verifyId, IFCBUILDING)[0] ?? null
      const storeyId = readIdsOfType(api, verifyId, IFCBUILDINGSTOREY)[0] ?? null

      let storeyPlacementId: number | null = null
      let spatialOriginOk = false
      if (siteId !== null && buildingId !== null && storeyId !== null) {
        const sitePlId = rawRefOrNull(getRaw(siteId).arguments[5])
        const bldgPlId = rawRefOrNull(getRaw(buildingId).arguments[5])
        const storeyPlId = rawRefOrNull(getRaw(storeyId).arguments[5])
        if (sitePlId !== null && bldgPlId !== null && storeyPlId !== null) {
          storeyPlacementId = storeyPlId
          const sitePl = getRaw(sitePlId, IFCLOCALPLACEMENT, 'site ObjectPlacement')
          const bldgPl = getRaw(
            bldgPlId,
            IFCLOCALPLACEMENT,
            'building ObjectPlacement',
          )
          const storeyPl = getRaw(
            storeyPlId,
            IFCLOCALPLACEMENT,
            'storey ObjectPlacement',
          )
          const siteOrigin = readAxis3dOrigin(
            rawRef(sitePl.arguments[1], 'site RelativePlacement'),
            'site',
          )
          const bldgOrigin = readAxis3dOrigin(
            rawRef(bldgPl.arguments[1], 'building RelativePlacement'),
            'building',
          )
          const storeyOrigin = readAxis3dOrigin(
            rawRef(storeyPl.arguments[1], 'storey RelativePlacement'),
            'storey',
          )
          spatialOriginOk =
            rawOptionalRef(sitePl.arguments[0], 'site PlacementRelTo') === null &&
            rawOptionalRef(bldgPl.arguments[0], 'building PlacementRelTo') ===
              sitePlId &&
            rawOptionalRef(storeyPl.arguments[0], 'storey PlacementRelTo') ===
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

      for (const productId of readIdsOfType(
        api,
        verifyId,
        IFCBUILDINGELEMENTPROXY,
      )) {
        const product = getRaw(productId)
        const name = rawString(product.arguments[2])
        const local = getRaw(
          rawRef(product.arguments[5], `${name} ObjectPlacement`),
          IFCLOCALPLACEMENT,
          `${name} ObjectPlacement`,
        )
        const parentPlacementId = rawOptionalRef(
          local.arguments[0],
          `${name} PlacementRelTo`,
        )
        const placement = readAxis3dOrigin(
          rawRef(local.arguments[1], `${name} RelativePlacement`),
          name,
        )

        const pds = getRaw(
          rawRef(product.arguments[6], `${name} Representation`),
          IFCPRODUCTDEFINITIONSHAPE,
          `${name} Representation`,
        )
        const repIds = rawRefList(pds.arguments[2])
        if (repIds === null || repIds.length !== 1) {
          throw new Error(`web-ifc verification expected 1 representation on ${name}`)
        }
        const rep = getRaw(
          repIds[0],
          IFCSHAPEREPRESENTATION,
          `${name} ShapeRepresentation`,
        )
        const itemIds = rawRefList(rep.arguments[3])
        if (itemIds === null || itemIds.length !== 1) {
          throw new Error(`web-ifc verification expected 1 geometry item on ${name}`)
        }
        const item = getRaw(itemIds[0])

        if (kind === 'extrusion') {
          if (item.type !== IFCEXTRUDEDAREASOLID) {
            throw new Error(
              `web-ifc verification expected IfcExtrudedAreaSolid on ${name}`,
            )
          }
          const profile = getRaw(rawRef(item.arguments[0], `${name} SweptArea`))
          if (profile.type !== IFCRECTANGLEPROFILEDEF) {
            throw new Error(
              `web-ifc verification expected IfcRectangleProfileDef on ${name}`,
            )
          }
          if (rawEnum(profile.arguments[0]) !== 'AREA') {
            throw new Error(
              `web-ifc verification expected ProfileType=.AREA. on ${name}`,
            )
          }
          const profilePosId = rawOptionalRef(
            profile.arguments[2],
            `${name} profile Position`,
          )
          const profileOrigin: [number, number] =
            profilePosId !== null
              ? readAxis2dOrigin(profilePosId, `${name} profile`)
              : [0, 0]
          const solidPosId = rawOptionalRef(
            item.arguments[1],
            `${name} solid Position`,
          )
          const solidOrigin: [number, number, number] =
            solidPosId !== null
              ? readAxis3dOrigin(solidPosId, `${name} solid`)
              : [0, 0, 0]
          const dirLine = getRaw(
            rawRef(item.arguments[2], `${name} ExtrudedDirection`),
            IFCDIRECTION,
            `${name} ExtrudedDirection`,
          )
          const extrusionDirection = rawTriple(dirLine.arguments[0])
          collector.addExtrusion(
            productId,
            name,
            placement,
            parentPlacementId,
            extrusionDirection,
            solidOrigin,
            profileOrigin,
            rawNumber(profile.arguments[3]),
            rawNumber(profile.arguments[4]),
            rawNumber(item.arguments[3]),
          )
        } else {
          if (item.type !== IFCTRIANGULATEDFACESET) {
            throw new Error(
              `web-ifc verification expected IfcTriangulatedFaceSet on ${name}`,
            )
          }
          const ptList = getRaw(
            rawRef(item.arguments[0], `${name} Coordinates`),
            IFCCARTESIANPOINTLIST3D,
            `${name} Coordinates`,
          )
          const coords = ptList.arguments[0]
          const coordIndex = item.arguments[3]
          if (!Array.isArray(coords) || !Array.isArray(coordIndex)) {
            throw new Error(`web-ifc verification missing mesh data on ${name}`)
          }
          const rawPnIndex = item.arguments[4]
          let pnIndex: number[] | null
          if (rawPnIndex === null || rawPnIndex === undefined) {
            pnIndex = null
          } else if (Array.isArray(rawPnIndex)) {
            pnIndex = rawPnIndex.map((entry) => rawInteger(entry))
          } else {
            throw new Error(`web-ifc verification malformed PnIndex on ${name}`)
          }
          const vertices = coords.map((entry) => rawTriple(entry))
          const triangles = coordIndex.map((entry) => rawIntTriple(entry))
          collector.addMesh(
            productId,
            name,
            placement,
            parentPlacementId,
            rawBoolean(item.arguments[2]),
            vertices,
            triangles,
            pnIndex,
          )
        }
      }
    } finally {
      api.CloseModel(verifyId)
    }

    return {
      engineVersion: __WEB_IFC_VERSION__,
      schema,
      entities: entityCount,
      savedByteLength: savedBytes.byteLength,
      notes: [
        'Uses CreateModel(IFC4) and WriteRawLineData per entity (with undefined for STEP derived "*" slots), then SaveModel to serialize the STEP file.',
      ],
    }
  },
)
