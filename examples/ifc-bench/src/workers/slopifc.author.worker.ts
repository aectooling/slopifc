/// <reference lib="webworker" />
import {
  IfcProductKind,
  createSlopIfc,
  type IfcEntity,
  type IfcEntityStore,
  type IfcModel,
  type IfcValue,
} from '@aectooling/slopifc-wasm'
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
  BENCH_ISO_TIMESTAMP,
  benchEntropy,
  extractStepFileSchema,
  normalizeAttribute,
  normalizeType,
} from '../bench/workload'

function asNumber(value: IfcValue | undefined): number {
  if (value === undefined) return Number.NaN
  if (value.kind === 'real') return value.value
  if (value.kind === 'integer') return Number(value.value)
  return Number.NaN
}

function asInteger(value: IfcValue | undefined): number {
  return value?.kind === 'integer' ? Number(value.value) : Number.NaN
}

function asBoolean(value: IfcValue | undefined): boolean | null {
  if (value?.kind !== 'enum') return null
  const token = value.value.trim().toUpperCase()
  if (token === 'T') return true
  if (token === 'F') return false
  return null
}

function asEnum(value: IfcValue | undefined): string {
  if (value?.kind !== 'enum') return ''
  return value.value.trim().toUpperCase()
}

function asPair(value: IfcValue | undefined): [number, number] {
  if (value === undefined || value.kind !== 'list' || value.values.length !== 2) {
    throw new Error('slopifc verification expected a 2-element numeric tuple')
  }
  return [asNumber(value.values[0]), asNumber(value.values[1])]
}

function asTriple(value: IfcValue | undefined): [number, number, number] {
  if (value === undefined || value.kind !== 'list' || value.values.length !== 3) {
    throw new Error('slopifc verification expected a 3-element numeric tuple')
  }
  return [
    asNumber(value.values[0]),
    asNumber(value.values[1]),
    asNumber(value.values[2]),
  ]
}

function asIntTriple(value: IfcValue | undefined): [number, number, number] {
  if (value === undefined || value.kind !== 'list' || value.values.length !== 3) {
    throw new Error('slopifc verification expected a 3-element integer tuple')
  }
  return [
    asInteger(value.values[0]),
    asInteger(value.values[1]),
    asInteger(value.values[2]),
  ]
}

function assertEntityType(
  entity: IfcEntity | undefined,
  expectedType: string,
  label: string,
): IfcEntity {
  if (entity === undefined || normalizeType(entity.getTypeName()) !== expectedType) {
    throw new Error(
      `slopifc verification expected ${expectedType} for ${label}, got ${entity?.getTypeName() ?? 'missing'}`,
    )
  }
  return entity
}

function readAxis3dOrigin(
  axis3d: IfcEntity | undefined,
  label: string,
): [number, number, number] {
  const axis = assertEntityType(axis3d, 'IFCAXIS2PLACEMENT3D', label)
  const axisVal = axis.get('Axis')
  if (axisVal !== undefined && axisVal.kind !== 'omitted' && axisVal.kind !== 'ref') {
    throw new Error(`slopifc verification malformed Axis on ${label}`)
  }
  const refDirVal = axis.get('RefDirection')
  if (
    refDirVal !== undefined &&
    refDirVal.kind !== 'omitted' &&
    refDirVal.kind !== 'ref'
  ) {
    throw new Error(`slopifc verification malformed RefDirection on ${label}`)
  }
  assertIdentityAxes(
    label,
    axisVal?.kind === 'ref'
      ? asTriple(
          assertEntityType(
            axis.getRef('Axis'),
            'IFCDIRECTION',
            `${label} Axis`,
          ).get('DirectionRatios'),
        )
      : null,
    refDirVal?.kind === 'ref'
      ? asTriple(
          assertEntityType(
            axis.getRef('RefDirection'),
            'IFCDIRECTION',
            `${label} RefDirection`,
          ).get('DirectionRatios'),
        )
      : null,
  )
  const loc = assertEntityType(
    axis.getRef('Location'),
    'IFCCARTESIANPOINT',
    `${label} Location`,
  )
  return asTriple(loc.get('Coordinates'))
}

function readAxis2dOrigin(
  axis2d: IfcEntity | undefined,
  label: string,
): [number, number] {
  const axis = assertEntityType(axis2d, 'IFCAXIS2PLACEMENT2D', label)
  const loc = assertEntityType(
    axis.getRef('Location'),
    'IFCCARTESIANPOINT',
    `${label} 2D Location`,
  )
  const origin = asPair(loc.get('Coordinates'))
  const refDirVal = axis.get('RefDirection')
  if (
    refDirVal !== undefined &&
    refDirVal.kind !== 'omitted' &&
    refDirVal.kind !== 'ref'
  ) {
    throw new Error(`slopifc verification malformed 2D RefDirection on ${label}`)
  }
  assertIdentityAxis2d(
    label,
    origin,
    refDirVal?.kind === 'ref'
      ? asPair(
          assertEntityType(
            axis.getRef('RefDirection'),
            'IFCDIRECTION',
            `${label} 2D RefDirection`,
          ).get('DirectionRatios'),
        )
      : null,
  )
  return origin
}

function readPlacement(product: IfcEntity): {
  placement: [number, number, number]
  parentPlacementId: number | null
} {
  const local = assertEntityType(
    product.getRef('ObjectPlacement'),
    'IFCLOCALPLACEMENT',
    `#${product.getExpressID()} ObjectPlacement`,
  )
  const relToVal = local.get('PlacementRelTo')
  if (
    relToVal !== undefined &&
    relToVal.kind !== 'omitted' &&
    relToVal.kind !== 'ref'
  ) {
    throw new Error(
      `slopifc verification malformed PlacementRelTo on #${product.getExpressID()}`,
    )
  }
  const relTo =
    relToVal?.kind === 'ref'
      ? assertEntityType(
          local.getRef('PlacementRelTo'),
          'IFCLOCALPLACEMENT',
          `#${product.getExpressID()} PlacementRelTo`,
        )
      : null
  const placement = readAxis3dOrigin(
    local.getRef('RelativePlacement'),
    `#${product.getExpressID()}`,
  )
  return {
    placement,
    parentPlacementId: relTo !== null ? Number(relTo.getExpressID()) : null,
  }
}

function isZeroTriple(triple: readonly [number, number, number]): boolean {
  return (
    Math.abs(triple[0]) <= 1e-5 &&
    Math.abs(triple[1]) <= 1e-5 &&
    Math.abs(triple[2]) <= 1e-5
  )
}

function firstRepresentationItem(
  entities: IfcEntityStore,
  product: IfcEntity,
): IfcEntity {
  const pds = assertEntityType(
    product.getRef('Representation'),
    'IFCPRODUCTDEFINITIONSHAPE',
    `#${product.getExpressID()} Representation`,
  )
  const reps = pds.get('Representations')
  if (
    reps?.kind !== 'list' ||
    reps.values.length !== 1 ||
    reps.values[0]?.kind !== 'ref'
  ) {
    throw new Error(
      `slopifc verification expected 1 representation on #${product.getExpressID()}`,
    )
  }
  const rep = assertEntityType(
    entities.get(reps.values[0].expressID),
    'IFCSHAPEREPRESENTATION',
    `#${product.getExpressID()} ShapeRepresentation`,
  )
  const items = rep.get('Items')
  if (
    items?.kind !== 'list' ||
    items.values.length !== 1 ||
    items.values[0]?.kind !== 'ref'
  ) {
    throw new Error(
      `slopifc verification expected 1 geometry item on #${product.getExpressID()}`,
    )
  }
  const item = entities.get(items.values[0].expressID)
  if (item === undefined) {
    throw new Error(
      `slopifc verification dangling item on #${product.getExpressID()}`,
    )
  }
  return item
}

function firstIdOfType(entities: IfcEntityStore, type: string): number | null {
  for (const entity of entities.byType(type)) {
    return Number(entity.getExpressID())
  }
  return null
}

runAuthorEngine(
  'slopifc',
  async ({ kind, count, wasmUrl, collector, phase, markVerify }) => {
    if (wasmUrl === undefined) {
      throw new Error('slopifc author worker did not receive a WASM URL')
    }
    const runtime = await phase('init', () =>
      createSlopIfc({ wasmUrl: new URL(wasmUrl) }),
    )

    // Pre-generate raw mesh vertices/indices outside the author timer so JS
    // fixture math is not billed as engine authoring time.
    const meshes =
      kind === 'mesh'
        ? Array.from({ length: count }, (_, index) => authorMeshData(index))
        : null
    const bootstrapEntropy = benchEntropy(10_000, 7)
    const productEntropy = benchEntropy(100_000_000, count + 1)

    let model: IfcModel | undefined
    let savedBytes: Uint8Array
    try {
      await phase('author', async () => {
        model = await runtime.createModel({
          schema: 'IFC4',
          timestamp: BENCH_ISO_TIMESTAMP,
        })
        const scaffold = model.edit.bootstrap({
          projectName: 'IFC Bench',
          spatial: { site: 'Site', building: 'Building', storey: 'Storey' },
          randomBytes: bootstrapEntropy,
        })
        const storey = scaffold.spatial?.storey
        if (storey === undefined) {
          throw new Error('slopifc bootstrap did not create spatial storey')
        }

        let geometryIds: BigUint64Array
        if (kind === 'extrusion') {
          const params = new Float64Array(count * 4)
          const directions = new Float64Array(count * 3)
          const depths = new Float64Array(count)
          for (let row = 0; row < count; row += 1) {
            const [width, height, depth] = authorExtrusion(row)
            params[row * 4] = width
            params[row * 4 + 1] = height
            directions[row * 3 + 2] = 1
            depths[row] = depth
          }
          geometryIds = model.edit.addSweptSolids({
            kinds: new Uint8Array(count),
            profileKinds: new Uint8Array(count),
            profileParameters: params,
            placements: { positions: new Float64Array(count * 3) },
            directions,
            depthsOrAngles: depths,
          }).solidIDs
        } else {
          const positions = new Float32Array(count * AUTHOR_MESH_VERTICES * 3)
          const indices = new Uint32Array(count * AUTHOR_MESH_TRIANGLES * 3)
          const offsets = new Uint32Array(count * 2)
          for (let row = 0; row < count; row += 1) {
            const data = meshes![row]
            positions.set(data.positions, row * AUTHOR_MESH_VERTICES * 3)
            indices.set(data.indices, row * AUTHOR_MESH_TRIANGLES * 3)
            offsets[row * 2] = row * AUTHOR_MESH_VERTICES
            offsets[row * 2 + 1] = row * AUTHOR_MESH_TRIANGLES
          }
          geometryIds = model.edit.addTriangleMeshes({
            positions,
            indices,
            offsets,
            closed: new Uint8Array(count).fill(1),
          }).meshIDs
        }

        const positions = new Float64Array(count * 3)
        const names = new Array<string>(count)
        const itemOffsets = new BigUint64Array(count + 1)
        for (let row = 0; row < count; row += 1) {
          const [x, y, z] = authorPosition(row)
          positions[row * 3] = x
          positions[row * 3 + 1] = y
          positions[row * 3 + 2] = z
          names[row] = authorProductName(row)
          itemOffsets[row + 1] = BigInt(row + 1)
        }

        model.edit.addProducts({
          kinds: new Uint8Array(count).fill(IfcProductKind.buildingElementProxy),
          placements: { positions },
          containers: new BigUint64Array(count).fill(storey),
          bodyContext: scaffold.bodyContext,
          items: geometryIds,
          itemOffsets,
          names,
          randomBytes: productEntropy,
        })
      })

      savedBytes = await phase('save', () => model!.edit.save())
      markVerify()
    } finally {
      model?.close()
    }

    // Round-trip verify authored scaffold, containment and geometry outside timers.
    collector.checkSavedStep(savedBytes)

    const verify = await runtime.open(savedBytes, { sourceName: 'authored.ifc' })
    let entityCount = 0
    let schema = ''
    try {
      entityCount = verify.getEntityCount()
      schema = extractStepFileSchema(savedBytes)
      const entities = verify.getEntities()

      const aggregates: [number, number][] = []
      let malformedAggregates = false
      for (const rel of entities.byType('IFCRELAGGREGATES')) {
        const relating = rel.get(4)
        const related = rel.get(5)
        if (
          relating.kind !== 'ref' ||
          related.kind !== 'list' ||
          related.values.length === 0
        ) {
          malformedAggregates = true
          continue
        }
        for (const item of related.values) {
          if (item.kind === 'ref') {
            aggregates.push([Number(relating.expressID), Number(item.expressID)])
          } else {
            malformedAggregates = true
          }
        }
      }

      const containments: VerifiedContainment[] = []
      for (const rel of entities.byType('IFCRELCONTAINEDINSPATIALSTRUCTURE')) {
        const relId = Number(rel.getExpressID())
        const structure = rel.get(5)
        const elements = rel.get(4)
        const structureId =
          structure.kind === 'ref' ? Number(structure.expressID) : null
        let productIds: number[] | null = null
        if (elements.kind === 'list') {
          const parsed: number[] = []
          let valid = true
          for (const item of elements.values) {
            if (item.kind === 'ref') {
              parsed.push(Number(item.expressID))
            } else {
              valid = false
              break
            }
          }
          if (valid) productIds = parsed
        }
        containments.push({ relId, structureId, productIds })
      }

      let siUnitCount = 0
      for (const unit of entities.byType('IFCSIUNIT')) {
        void unit
        siUnitCount += 1
      }

      let hasBodySubcontext = false
      for (const sub of entities.byType('IFCGEOMETRICREPRESENTATIONSUBCONTEXT')) {
        if (
          normalizeAttribute(sub.getString('ContextIdentifier')) === 'Body' &&
          normalizeAttribute(sub.getString('ContextType')) === 'Model'
        ) {
          hasBodySubcontext = true
          break
        }
      }

      const projectId = firstIdOfType(entities, 'IFCPROJECT')
      const siteId = firstIdOfType(entities, 'IFCSITE')
      const buildingId = firstIdOfType(entities, 'IFCBUILDING')
      const storeyId = firstIdOfType(entities, 'IFCBUILDINGSTOREY')

      let storeyPlacementId: number | null = null
      let spatialOriginOk = false
      if (siteId !== null && buildingId !== null && storeyId !== null) {
        const siteEnt = entities.get(siteId)
        const bldgEnt = entities.get(buildingId)
        const storeyEnt = entities.get(storeyId)
        const sitePl = siteEnt?.getRef('ObjectPlacement')
        const bldgPl = bldgEnt?.getRef('ObjectPlacement')
        const storeyPl = storeyEnt?.getRef('ObjectPlacement')
        if (
          sitePl &&
          bldgPl &&
          storeyPl &&
          normalizeType(sitePl.getTypeName()) === 'IFCLOCALPLACEMENT' &&
          normalizeType(bldgPl.getTypeName()) === 'IFCLOCALPLACEMENT' &&
          normalizeType(storeyPl.getTypeName()) === 'IFCLOCALPLACEMENT'
        ) {
          storeyPlacementId = Number(storeyPl.getExpressID())
          const siteOrigin = readAxis3dOrigin(
            sitePl.getRef('RelativePlacement'),
            'site',
          )
          const bldgOrigin = readAxis3dOrigin(
            bldgPl.getRef('RelativePlacement'),
            'building',
          )
          const storeyOrigin = readAxis3dOrigin(
            storeyPl.getRef('RelativePlacement'),
            'storey',
          )
          const siteRelTo = sitePl.get('PlacementRelTo')
          spatialOriginOk =
            (siteRelTo === undefined || siteRelTo.kind === 'omitted') &&
            bldgPl.getRef('PlacementRelTo')?.getExpressID() ===
              sitePl.getExpressID() &&
            storeyPl.getRef('PlacementRelTo')?.getExpressID() ===
              bldgPl.getExpressID() &&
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

      for (const product of entities.byType('IFCBUILDINGELEMENTPROXY')) {
        const expressId = Number(product.getExpressID())
        const name = normalizeAttribute(product.getString('Name'))
        const { placement, parentPlacementId } = readPlacement(product)
        const item = firstRepresentationItem(entities, product)
        if (kind === 'extrusion') {
          if (normalizeType(item.getTypeName()) !== 'IFCEXTRUDEDAREASOLID') {
            throw new Error(
              `slopifc verification expected IfcExtrudedAreaSolid on ${name}, got ${item.getTypeName()}`,
            )
          }
          const profile = item.getRef('SweptArea')
          const dirEnt = item.getRef('ExtrudedDirection')
          if (profile === undefined || dirEnt === undefined) {
            throw new Error(
              `slopifc verification missing profile or direction on ${name}`,
            )
          }
          if (normalizeType(profile.getTypeName()) !== 'IFCRECTANGLEPROFILEDEF') {
            throw new Error(
              `slopifc verification expected IfcRectangleProfileDef on ${name}, got ${profile.getTypeName()}`,
            )
          }
          if (asEnum(profile.get('ProfileType')) !== 'AREA') {
            throw new Error(
              `slopifc verification expected ProfileType=.AREA. on ${name}`,
            )
          }
          const profilePosVal = profile.get('Position')
          let profileOrigin: [number, number]
          if (profilePosVal === undefined || profilePosVal.kind === 'omitted') {
            profileOrigin = [0, 0]
          } else if (profilePosVal.kind === 'ref') {
            profileOrigin = readAxis2dOrigin(
              profile.getRef('Position'),
              `${name} profile`,
            )
          } else {
            throw new Error(
              `slopifc verification malformed profile Position on ${name}`,
            )
          }
          const solidPosVal = item.get('Position')
          let solidOrigin: [number, number, number]
          if (solidPosVal === undefined || solidPosVal.kind === 'omitted') {
            solidOrigin = [0, 0, 0]
          } else if (solidPosVal.kind === 'ref') {
            solidOrigin = readAxis3dOrigin(
              item.getRef('Position'),
              `${name} solid`,
            )
          } else {
            throw new Error(
              `slopifc verification malformed solid Position on ${name}`,
            )
          }
          const extrusionDirection = asTriple(
            assertEntityType(
              dirEnt,
              'IFCDIRECTION',
              `${name} ExtrudedDirection`,
            ).get('DirectionRatios'),
          )
          collector.addExtrusion(
            expressId,
            name,
            placement,
            parentPlacementId,
            extrusionDirection,
            solidOrigin,
            profileOrigin,
            asNumber(profile.get('XDim')),
            asNumber(profile.get('YDim')),
            asNumber(item.get('Depth')),
          )
        } else {
          if (normalizeType(item.getTypeName()) !== 'IFCTRIANGULATEDFACESET') {
            throw new Error(
              `slopifc verification expected IfcTriangulatedFaceSet on ${name}, got ${item.getTypeName()}`,
            )
          }
          const ptList = assertEntityType(
            item.getRef('Coordinates'),
            'IFCCARTESIANPOINTLIST3D',
            `${name} Coordinates`,
          )
          const coordList = ptList.get('CoordList')
          const coordIndex = item.get('CoordIndex')
          if (coordList?.kind !== 'list' || coordIndex?.kind !== 'list') {
            throw new Error(`slopifc verification missing mesh data on ${name}`)
          }
          const pnVal = item.get('PnIndex')
          let pnIndex: number[] | null
          if (pnVal === undefined || pnVal.kind === 'omitted') {
            pnIndex = null
          } else if (pnVal.kind === 'list') {
            pnIndex = pnVal.values.map(asInteger)
          } else {
            throw new Error(`slopifc verification malformed PnIndex on ${name}`)
          }
          const vertices = coordList.values.map((entry) => asTriple(entry))
          const triangles = coordIndex.values.map((entry) => asIntTriple(entry))
          collector.addMesh(
            expressId,
            name,
            placement,
            parentPlacementId,
            asBoolean(item.get('Closed')),
            vertices,
            triangles,
            pnIndex,
          )
        }
      }
    } finally {
      verify.close()
    }

    return {
      engineVersion: runtime.version,
      schema,
      entities: entityCount,
      savedByteLength: savedBytes.byteLength,
      notes: [
        kind === 'extrusion'
          ? 'Includes createModel() inside author alongside columnar bootstrap(), addSweptSolids() and addProducts() builders, then edit.save().'
          : 'Includes createModel() inside author alongside columnar bootstrap(), addTriangleMeshes() and addProducts() builders, then edit.save().',
      ],
    }
  },
)
