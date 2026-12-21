import { toSafeNumber } from '../core/values.js'
import type { IfcEntity } from '../core/entities.types.js'
import type { IfcModel } from '../core/model.types.js'
import type { IfcValue } from '../core/values.types.js'
import { IfcIntegerRangeError, IfcInvalidArgumentError } from '../errors.js'
import type { IfcSemanticRelationIndex } from '../tables/semantic-relation-index.types.js'
import {
  resolveLocalPlacement,
  transformPoint,
} from './placement.js'

export type IfcGridAxisSnapshot = {
  readonly gridExpressID: number
  readonly axisExpressID: number
  readonly tag: string
  /** XYZ points in the IFC world coordinate system, normalized to metres. */
  readonly points: Float64Array
}

export type IfcGridSnapshot = {
  readonly expressID: number
  readonly name: string
  readonly axes: readonly IfcGridAxisSnapshot[]
}

export type IfcLevelSnapshot = {
  readonly expressID: number
  readonly name: string
  /** Absolute IFC-world Z elevation in metres; null when it cannot be resolved. */
  readonly elevation: number | null
}

export type IfcProductStructureSnapshot = {
  readonly expressID: number
  /** IFCBUILDINGSTOREY containing this product, when the relation is present. */
  readonly levelExpressID: number | null
  /** Related IFC type entity, such as IFCWALLTYPE. */
  readonly typeEntity: string | null
  readonly predefinedType: string | null
  readonly typeName: string | null
}

type Vec3 = [number, number, number]

const SI_PREFIX_SCALE: Readonly<Record<string, number>> = {
  EXA: 1e18,
  PETA: 1e15,
  TERA: 1e12,
  GIGA: 1e9,
  MEGA: 1e6,
  KILO: 1e3,
  HECTO: 1e2,
  DECA: 1e1,
  DECI: 1e-1,
  CENTI: 1e-2,
  MILLI: 1e-3,
  MICRO: 1e-6,
  NANO: 1e-9,
  PICO: 1e-12,
  FEMTO: 1e-15,
  ATTO: 1e-18,
}

function numbers(value: IfcValue): number[] {
  if (value.kind === 'real') return [value.value]
  if (value.kind === 'integer') return [Number(value.value)]
  if (value.kind === 'typed' || value.kind === 'list') return value.values.flatMap(numbers)
  return []
}

function refs(model: IfcModel, value: IfcValue): IfcEntity[] {
  if (value.kind === 'ref') {
    const entity = model.getEntities().get(value.expressID)
    return entity === undefined ? [] : [entity]
  }
  if (value.kind === 'typed' || value.kind === 'list') return value.values.flatMap((item) => refs(model, item))
  return []
}

function text(value: IfcValue): string | undefined {
  if (value.kind !== 'enum' && value.kind !== 'string') return undefined
  const result = value.value.trim()
  return result.length === 0 ? undefined : result
}

function optionalText(entity: IfcEntity, attribute: string): string | undefined {
  try {
    return text(entity.get(attribute))
  } catch (reason) {
    if (
      reason instanceof IfcInvalidArgumentError
      && reason.message.startsWith(`unknown attribute "${attribute}" for `)
    ) return undefined
    throw reason
  }
}

function point(entity: IfcEntity | undefined): Vec3 | undefined {
  if (entity?.getTypeName().toUpperCase() !== 'IFCCARTESIANPOINT') return undefined
  const values = numbers(entity.get('Coordinates'))
  if (values.length < 2) return undefined
  return [values[0] ?? 0, values[1] ?? 0, values[2] ?? 0]
}

function booleanValue(value: IfcValue, fallback = true) {
  if (value.kind !== 'enum') return fallback
  return value.value.toUpperCase() !== 'F' && value.value.toUpperCase() !== 'FALSE'
}

function polylinePoints(model: IfcModel, curve: IfcEntity): Vec3[] {
  const type = curve.getTypeName().toUpperCase()
  if (type === 'IFCPOLYLINE') return refs(model, curve.get('Points')).flatMap((item) => {
    const value = point(item)
    return value === undefined ? [] : [value]
  })
  if (type === 'IFCINDEXEDPOLYCURVE') {
    const pointList = curve.getRef('Points')
    if (pointList === undefined) return []
    const coordinates = pointList.get('CoordList')
    if (coordinates.kind !== 'list') return []
    return coordinates.values.flatMap((row) => {
      const values = numbers(row)
      return values.length < 2 ? [] : [[values[0] ?? 0, values[1] ?? 0, values[2] ?? 0] as Vec3]
    })
  }
  return []
}

export function resolveLengthScale(model: IfcModel) {
  let hasProjectAssignment = false
  for (const project of model.getEntities().byType('IFCPROJECT', { includeSubtypes: true })) {
    // UnitsInContext is attribute 8 in every bundled IFC schema.
    const assignmentValue = optionalUnitAttribute(project, 8)
    if (assignmentValue?.kind !== 'ref') continue
    hasProjectAssignment = true
    const assignment = model.getEntities().get(assignmentValue.expressID)
    const scale = assignmentLengthScale(model, assignment)
    if (scale !== undefined) return scale
  }
  // An explicit project assignment makes unrelated unit declarations irrelevant.
  if (hasProjectAssignment) return 1

  let hasAssignment = false
  for (const assignment of model.getEntities().byType('IFCUNITASSIGNMENT')) {
    hasAssignment = true
    const scale = assignmentLengthScale(model, assignment)
    if (scale !== undefined) return scale
  }
  if (hasAssignment) return 1

  // Keep support for older focused fixtures containing only a bare unit.
  for (const unit of model.getEntities().byType('IFCCONVERSIONBASEDUNIT', { includeSubtypes: true })) {
    const scale = lengthUnitScale(unit)
    if (scale !== undefined) return scale
  }
  for (const unit of model.getEntities().byType('IFCSIUNIT')) {
    const scale = lengthUnitScale(unit)
    if (scale !== undefined) return scale
  }
  return 1
}

function assignmentLengthScale(model: IfcModel, assignment: IfcEntity | undefined): number | undefined {
  if (assignment?.getTypeName().toUpperCase() !== 'IFCUNITASSIGNMENT') return undefined
  const units = optionalUnitAttribute(assignment, 0)
  if (units === undefined) return undefined
  for (const unit of refs(model, units)) {
    const scale = lengthUnitScale(unit)
    if (scale !== undefined) return scale
  }
  return undefined
}

function optionalUnitAttribute(entity: IfcEntity, index: number): IfcValue | undefined {
  if (entity.getAttributeCount() <= index) return undefined
  try {
    return entity.get(index)
  } catch (error) {
    // Tolerant indexing can expose an empty field, including UNITASSIGNMENT().
    if (error instanceof IfcIntegerRangeError) return undefined
    throw error
  }
}

function lengthUnitScale(unit: IfcEntity | undefined, path = new Set<bigint>()): number | undefined {
  if (unit === undefined || path.size >= 16) return undefined
  const type = unit.getTypeName().toUpperCase()
  if (type !== 'IFCSIUNIT' && type !== 'IFCCONVERSIONBASEDUNIT' && type !== 'IFCCONVERSIONBASEDUNITWITHOFFSET') return undefined
  if (optionalText(unit, 'UnitType')?.toUpperCase() !== 'LENGTHUNIT') return undefined
  if (type === 'IFCSIUNIT') {
    if (optionalText(unit, 'Name')?.toUpperCase() !== 'METRE') return undefined
    const prefix = unit.get('Prefix')
    return prefix.kind === 'omitted' ? 1
      : prefix.kind === 'enum' ? SI_PREFIX_SCALE[prefix.value.toUpperCase()] : undefined
  }
  const expressID = unit.getExpressID()
  if (path.has(expressID)) return undefined
  path.add(expressID)
  try {
    const factor = unit.getRef('ConversionFactor')
    const value = factor === undefined ? undefined : numbers(factor.get('ValueComponent'))[0]
    const baseScale = lengthUnitScale(factor?.getRef('UnitComponent'), path)
    if (value === undefined || baseScale === undefined) return undefined
    const scale = value * baseScale
    return Number.isFinite(scale) && scale > 0 ? scale : undefined
  } finally {
    path.delete(expressID)
  }
}

function aggregateParents(model: IfcModel): Map<bigint, IfcEntity> {
  const parents = new Map<bigint, IfcEntity>()
  for (const relation of model.getEntities().byType('IFCRELAGGREGATES', { includeSubtypes: true })) {
    const parent = relation.getRef('RelatingObject')
    if (parent === undefined) continue
    for (const child of refs(model, relation.get('RelatedObjects'))) {
      parents.set(child.getExpressID(), parent)
    }
  }
  return parents
}

type ParentLookup = (entity: IfcEntity) => IfcEntity | undefined

function parentLookup(
  model: IfcModel,
  semanticIndex: IfcSemanticRelationIndex | undefined,
): ParentLookup {
  if (semanticIndex === undefined) {
    const parents = aggregateParents(model)
    return (entity) => parents.get(entity.getExpressID())
  }
  const entities = model.getEntities()
  return (entity) => {
    const edges = semanticIndex.edgesForEntityIndex(entity.getEntityIndex())
    const parents = edges?.edgesOfKind('aggregate-parent')
    const parentIndex = parents?.targetEntityIndices[0]
    return parentIndex === undefined ? undefined : entities.at(parentIndex)
  }
}

export interface IfcRoomSnapshot {
  readonly expressID: number
  readonly name: string | null
  readonly longName: string | null
  readonly levelExpressID: number | null
}
export function extractRoomSnapshots(model: IfcModel, structure: readonly IfcProductStructureSnapshot[]): IfcRoomSnapshot[] {
  const levelByProduct = new Map(structure.map(p => [p.expressID, p.levelExpressID]))
  return [...model.getEntities().byType('IFCSPACE', {includeSubtypes:true})].map(room => {
    const expressID = toSafeNumber(room.getExpressID(), 'room express ID')
    return {
      expressID,
      name: room.getString('Name') ?? null,
      longName: room.getString('LongName') ?? null,
      levelExpressID: levelByProduct.get(expressID) ?? null,
    }
  })
}
function containingStorey(
  entity: IfcEntity | undefined,
  parentFor: ParentLookup,
): IfcEntity | undefined {
  const visited = new Set<bigint>()
  let current = entity
  while (current !== undefined && !visited.has(current.getExpressID())) {
    if (current.getTypeName().toUpperCase() === 'IFCBUILDINGSTOREY') return current
    visited.add(current.getExpressID())
    current = parentFor(current)
  }
  return undefined
}

function owningBuilding(
  level: IfcEntity,
  parentFor: ParentLookup,
): IfcEntity | undefined {
  const visited = new Set<bigint>()
  let parent = parentFor(level)
  while (parent !== undefined && !visited.has(parent.getExpressID())) {
    if (parent.getTypeName().toUpperCase() === 'IFCBUILDING') return parent
    visited.add(parent.getExpressID())
    parent = parentFor(parent)
  }
  return undefined
}

function levelElevation(
  level: IfcEntity,
  parentFor: ParentLookup,
  scale: number,
): number | null {
  const placement = resolveLocalPlacement(level.getRef('ObjectPlacement'))
  if (placement !== undefined) return transformPoint(placement, [0, 0, 0], scale)[2]

  const legacyElevation = level.getNumber('Elevation')
  if (legacyElevation === undefined) return null
  const building = owningBuilding(level, parentFor)
  const buildingPlacement = resolveLocalPlacement(building?.getRef('ObjectPlacement'))
  return buildingPlacement === undefined
    ? legacyElevation * scale
    : transformPoint(buildingPlacement, [0, 0, legacyElevation], scale)[2]
}

/** Extract absolute IFC-world storey elevations, normalized to metres. */
export function extractLevelSnapshots(
  model: IfcModel,
  scale = resolveLengthScale(model),
  semanticIndex?: IfcSemanticRelationIndex,
): IfcLevelSnapshot[] {
  const parentFor = parentLookup(model, semanticIndex)
  const levels = [...model.getEntities().byType('IFCBUILDINGSTOREY', { includeSubtypes: true })]
    .map((level) => ({
      expressID: toSafeNumber(level.getExpressID(), 'level express ID'),
      name: level.getString('Name')?.trim() || `Level #${level.getExpressID()}`,
      elevation: levelElevation(level, parentFor, scale),
    }))
  levels.sort((a, b) => {
    if (a.elevation == null) return b.elevation == null ? a.name.localeCompare(b.name) : 1
    if (b.elevation == null) return -1
    return a.elevation - b.elevation || a.name.localeCompare(b.name)
  })
  return levels
}

/**
 * Resolve product-to-storey containment and IFC type assignments while the
 * lazy model is open. The viewer uses this compact semantic data after the
 * parser worker has been released.
 */
export function extractProductStructureSnapshots(
  model: IfcModel,
  semanticIndex?: IfcSemanticRelationIndex,
  inheritSpatialContainment = true,
): IfcProductStructureSnapshot[] {
  const entities = model.getEntities()
  const parents = semanticIndex === undefined ? aggregateParents(model) : undefined
  const containers = new Map<bigint, IfcEntity>()
  const parentFor = parents === undefined ? parentLookup(model, semanticIndex) : (entity: IfcEntity) => parents.get(entity.getExpressID())
  const ancestorFor: ParentLookup = !inheritSpatialContainment ? parentFor : entity => {
    if (semanticIndex === undefined) return containers.get(entity.getExpressID()) ?? parentFor(entity)
    const index = semanticIndex.edgesForEntityIndex(entity.getEntityIndex())?.edgesOfKind('spatial-container')?.targetEntityIndices[0]
    return index === undefined ? parentFor(entity) : entities.at(index)
  }
  const levelByProduct = new Map<bigint, number>()
  const typeByProduct = new Map<bigint, Omit<IfcProductStructureSnapshot, 'expressID' | 'levelExpressID'>>()

  if (semanticIndex === undefined) {
    for (const relation of entities.byType('IFCRELCONTAINEDINSPATIALSTRUCTURE', { includeSubtypes: true })) {
      const container = relation.getRef('RelatingStructure')
      if (container === undefined) continue
      for (const product of refs(model, relation.get('RelatedElements'))) {
        const id = product.getExpressID()
        const previous = containers.get(id)
        if (!previous || !containingStorey(previous, ancestorFor)) containers.set(id, container)
      }
    }
    for (const [id, container] of containers) {
      const storey = containingStorey(container, ancestorFor)
      if (storey !== undefined) levelByProduct.set(id, toSafeNumber(storey.getExpressID(), 'level express ID'))
    }

    for (const relation of model.getEntities().byType('IFCRELDEFINESBYTYPE', { includeSubtypes: true })) {
      const relatedType = relation.getRef('RelatingType')
      if (relatedType === undefined) continue
      const assignment = {
        typeEntity: relatedType.getTypeName().toUpperCase(),
        predefinedType: optionalText(relatedType, 'PredefinedType') ?? null,
        typeName: relatedType.getString('Name')?.trim() || null,
      }
      for (const product of refs(model, relation.get('RelatedObjects'))) {
        typeByProduct.set(product.getExpressID(), assignment)
      }
    }

    // Spaces and decomposed product parts inherit their ancestor's storey.
    const aggregateChildren = inheritSpatialContainment ? parents!.keys() :
      [...entities.byType('IFCSPACE', { includeSubtypes: true })].map(room => room.getExpressID())
    for (const id of aggregateChildren) {
      if (levelByProduct.has(id)) continue
      const child = entities.get(id)
      if (!child || child.getTypeName().toUpperCase() === 'IFCBUILDINGSTOREY') continue
      const storey = containingStorey(child, ancestorFor)
      if (storey !== undefined) {
        levelByProduct.set(
          id,
          toSafeNumber(storey.getExpressID(), 'level express ID'),
        )
      }
    }
  } else {
    const entities = model.getEntities()
    // Memoize container-to-storey and type-object lookups so 250k+ products
    // sharing 1k storeys do not repeat entity/WASM walks on every subject.
    const storeyIdByContainerIndex = new Map<number, number | null>()
    const typeInfoByTypeIndex = new Map<number, {
      typeEntity: string
      predefinedType: string | null
      typeName: string | null
    } | null>()
    const resolveContainerStoreyID = (containerIndex: number): number | null => {
      const cached = storeyIdByContainerIndex.get(containerIndex)
      if (cached !== undefined) return cached
      const storey = containingStorey(entities.at(containerIndex), ancestorFor)
      const id = storey === undefined ? null : toSafeNumber(storey.getExpressID(), 'level express ID')
      storeyIdByContainerIndex.set(containerIndex, id)
      return id
    }
    const resolveTypeInfo = (typeIndex: number) => {
      const cached = typeInfoByTypeIndex.get(typeIndex)
      if (cached !== undefined) return cached
      const relatedType = entities.at(typeIndex)
      const info = relatedType === undefined
        ? null
        : {
            typeEntity: relatedType.getTypeName().toUpperCase(),
            predefinedType: optionalText(relatedType, 'PredefinedType') ?? null,
            typeName: relatedType.getString('Name')?.trim() || null,
          }
      typeInfoByTypeIndex.set(typeIndex, info)
      return info
    }
    for (const subjectIndex of semanticIndex.subjectEntityIndices) {
      const subject = entities.at(subjectIndex)
      const edges = semanticIndex.edgesForEntityIndex(subjectIndex)
      if (subject === undefined || edges === undefined) continue
      const subjectID = subject.getExpressID()
      edges.forEachTargetOfKind('spatial-container', (containerIndex) => {
        const storeyID = resolveContainerStoreyID(containerIndex)
        if (storeyID !== null) {
          levelByProduct.set(subjectID, storeyID)
        }
      })
      edges.forEachTargetOfKind('type-assignment', (typeIndex) => {
        const info = resolveTypeInfo(typeIndex)
        if (info !== null) typeByProduct.set(subjectID, info)
      })
      if (!levelByProduct.has(subjectID)) {
        const storey = containingStorey(subject, ancestorFor)
        if (storey !== undefined) {
          levelByProduct.set(
            subjectID,
            toSafeNumber(storey.getExpressID(), 'level express ID'),
          )
        }
      }
    }
  }

  const ids = new Set([...levelByProduct.keys(), ...typeByProduct.keys()])
  return [...ids].map((expressID) => ({
    expressID: toSafeNumber(expressID, 'product express ID'),
    levelExpressID: levelByProduct.get(expressID) ?? null,
    ...(typeByProduct.get(expressID) ?? {
      typeEntity: null,
      predefinedType: null,
      typeName: null,
    }),
  }))
}

/** Extract viewer-ready grid polylines while the lazy IFC model is still open. */
export function extractGridSnapshots(
  model: IfcModel,
  scale = resolveLengthScale(model),
): IfcGridSnapshot[] {
  const grids: IfcGridSnapshot[] = []
  for (const grid of model.getEntities().byType('IFCGRID')) {
    const transform = resolveLocalPlacement(grid.getRef('ObjectPlacement'))
    const gridExpressID = toSafeNumber(grid.getExpressID(), 'grid express ID')
    const axes: IfcGridAxisSnapshot[] = []
    for (const attribute of ['UAxes', 'VAxes', 'WAxes']) {
      for (const axis of refs(model, grid.get(attribute))) {
        const curve = axis.getRef('AxisCurve')
        if (curve === undefined) continue
        const local = polylinePoints(model, curve)
        if (!booleanValue(axis.get('SameSense'))) local.reverse()
        if (local.length < 2) continue
        axes.push({
          gridExpressID,
          axisExpressID: toSafeNumber(axis.getExpressID(), 'grid axis express ID'),
          tag: axis.getString('AxisTag')?.trim() || String(axes.length + 1),
          points: Float64Array.from(local.flatMap((item) => (
            transform === undefined ? item.map((coordinate) => coordinate * scale) : transformPoint(transform, item, scale)
          ))),
        })
      }
    }
    grids.push({
      expressID: gridExpressID,
      name: grid.getString('Name')?.trim() || `Grid #${gridExpressID}`,
      axes,
    })
  }
  return grids
}
