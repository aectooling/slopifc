import { checkOptionKeys, elementDataKeys } from '../core/option-keys.js'
import { profileSync } from '../diagnostics/edit-profile.js'
import { modelHasPublishedEdits } from '../core/model-access.js'
import { toExpressID, toSafeNumber } from '../core/values.js'
import type { IfcEntity } from '../core/entities.types.js'
import type { IfcModel } from '../core/model.types.js'
import type { IfcValue } from '../core/values.types.js'
import {
  IfcClosedModelError,
  IfcInvalidArgumentError,
  IfcParseError,
} from '../errors.js'
import type { IfcSemanticRelationIndex } from '../tables/semantic-relation-index.types.js'
import { cacheLimit, putCached } from './session-common.js'

export type IfcElementValueSnapshot = {
  readonly name: string
  readonly value: string
  readonly valueType: string | null
  readonly unit: string | null
  /** Full numeric scalar when the compact label was rounded; present only with { includeContext: true }. */
  readonly fullValue?: string
}

export type IfcElementPropertySetSnapshot = {
  readonly expressID: number
  readonly name: string
  readonly kind: 'property-set' | 'quantity-set'
  readonly source: 'occurrence' | 'type'
  readonly values: readonly IfcElementValueSnapshot[]
}

export type IfcElementMaterialSnapshot = {
  readonly name: string
  readonly kind: string
  readonly source: 'occurrence' | 'type'
  readonly details: readonly IfcElementValueSnapshot[]
}

export type IfcElementDataSnapshot = {
  readonly expressID: number
  /** Schema, model precision and project length-unit label; present only with { includeContext: true }. */
  readonly numericContext?: { schema: string; precision: number; projectLengthUnit: string }
  /** Lazy identity also covers products excluded from the render/metadata tables. */
  readonly identity?: Readonly<Record<string, string>>
  readonly renderAnchor?: readonly [number, number, number] | undefined
  readonly propertySets: readonly IfcElementPropertySetSnapshot[]
  readonly materials: readonly IfcElementMaterialSnapshot[]
}

/** Presentation enrichment is explicit; omitted/false preserves pre-M1 reads.
 * Unknown keys are refused, but values are not checked: use boolean values
 * as declared. Sessions enable context only for literal true; the standalone
 * resolver's resolve options use truthiness for untyped JavaScript values. */
export type IfcElementDataOptions = { readonly includeContext?: boolean }

export type IfcElementIdentitySnapshot = Pick<IfcElementDataSnapshot, 'expressID' | 'identity' | 'renderAnchor'>

/** Identity-only lookup: no semantic/property/material traversal or cache growth. */
export function readElementIdentity(model: IfcModel, expressID: number, includeDescription = false, includeLongName = true): IfcElementIdentitySnapshot | undefined {
  return profileSync('element.identity', () => readElementIdentityInner(model, expressID, includeDescription, includeLongName))
}
function readElementIdentityInner(model: IfcModel, expressID: number, includeDescription: boolean, includeLongName: boolean): IfcElementIdentitySnapshot | undefined {
  const product = model.getEntities().get(expressID)
  if (product === undefined) return undefined
  const fields = ['GlobalId', 'Name']
  if (includeLongName) fields.push('LongName')
  if (includeDescription) fields.push('Description')
  fields.push('ObjectType', 'Tag')
  return {
    expressID,
    identity: Object.fromEntries([
      ['IFC class', product.getTypeName()],
      ...fields.map(name => [name, get(product, name)?.kind === 'string' ? product.getString(name) ?? '' : '']),
    ]),
    renderAnchor: model.getProductAnchor(expressID),
  }
}

type PropertyGroup = { name: string | null; values: readonly IfcElementValueSnapshot[] }
// Identity stays private and follows the shared values array across cached
// occurrence/type snapshots. It is recorded before flattening/display omission.
const propertyIdentity = new WeakMap<readonly IfcElementValueSnapshot[], { setName: string | null; groups: readonly PropertyGroup[] }>()
function originalName(entity: IfcEntity): string | null {
  const value = get(entity, 'Name')
  return value?.kind === 'string' ? value.value : null
}

/** Resolve original property names, including omitted values and whole complex
 * properties, before selecting the display leaves. Cached snapshots stay immutable. */
export function applicablePropertySets(sets: readonly IfcElementPropertySetSnapshot[]): IfcElementPropertySetSnapshot[] {
  const overrides = new Map<string, Set<string>>()
  for (const set of sets) {
    if (set.source !== 'occurrence' || set.kind !== 'property-set') continue
    const identity = propertyIdentity.get(set.values)
    if (identity === undefined || identity.setName === null) continue
    const names = overrides.get(identity.setName) ?? new Set<string>()
    for (const group of identity.groups) if (group.name !== null) names.add(group.name)
    overrides.set(identity.setName, names)
  }
  return sets.flatMap(set => {
    if (set.values.length === 0) return []
    const identity = propertyIdentity.get(set.values)
    const names = set.source === 'type' && identity?.setName != null ? overrides.get(identity.setName) : undefined
    if (names === undefined || identity === undefined) return [set]
    const values = identity.groups.filter(group => group.name === null || !names.has(group.name)).flatMap(group => group.values)
    return values.length === 0 ? [] : [{ ...set, values }]
  })
}

type ElementDataBuilder = {
  propertySets: IfcElementPropertySetSnapshot[]
  materials: IfcElementMaterialSnapshot[]
  propertySetKeys: Set<string>
  materialKeys: Set<string>
}

export type IfcElementDataResolverCacheMetrics = {
  readonly definitionEntries: number
  readonly definitionHits: number
  readonly definitionMisses: number
  readonly materialEntries: number
  readonly materialHits: number
  readonly materialMisses: number
  readonly projectUnitsResolved: boolean
}

export interface IfcElementDataResolver extends Disposable {
  /** Accepts safe numbers or bigints fitting the presentation snapshot range. */
  resolve(expressID: number | bigint, options?: IfcElementDataOptions): IfcElementDataSnapshot | undefined
  /** Release cached payloads; already returned snapshots remain valid. */
  clearCache(): void
  getCacheMetrics(): IfcElementDataResolverCacheMetrics
  isDisposed(): boolean
  dispose(): void
}

export const MAX_ELEMENT_DATA_NESTING_DEPTH = 64

type NestedElementDataKind = 'property' | 'quantity'

function nestedElementDataError(
  kind: NestedElementDataKind,
  entity: IfcEntity,
  reason: string,
): IfcParseError {
  return new IfcParseError(
    `Could not read element ${kind === 'property' ? 'properties' : 'quantities'} near IFC #${entity.getExpressID()} because the complex ${kind} graph ${reason}. The file may be malformed.`,
  )
}

function enterNestedElementData(
  kind: NestedElementDataKind,
  entity: IfcEntity,
  depth: number,
  path: Set<bigint>,
): bigint {
  const expressID = entity.getExpressID()
  if (path.has(expressID)) {
    throw nestedElementDataError(kind, entity, 'contains a cycle')
  }
  if (depth >= MAX_ELEMENT_DATA_NESTING_DEPTH) {
    throw nestedElementDataError(
      kind,
      entity,
      `is nested more than ${MAX_ELEMENT_DATA_NESTING_DEPTH} levels`,
    )
  }
  path.add(expressID)
  return expressID
}

const SI_PREFIX_SYMBOLS: Readonly<Record<string, string>> = {
  EXA: 'E',
  PETA: 'P',
  TERA: 'T',
  GIGA: 'G',
  MEGA: 'M',
  KILO: 'k',
  HECTO: 'h',
  DECA: 'da',
  DECI: 'd',
  CENTI: 'c',
  MILLI: 'm',
  MICRO: 'µ',
  NANO: 'n',
  PICO: 'p',
  FEMTO: 'f',
  ATTO: 'a',
}

const SI_UNIT_SYMBOLS: Readonly<Record<string, string>> = {
  AMPERE: 'A',
  BECQUEREL: 'Bq',
  CANDELA: 'cd',
  COULOMB: 'C',
  CUBIC_METRE: 'm³',
  DEGREE_CELSIUS: '°C',
  FARAD: 'F',
  GRAM: 'g',
  GRAY: 'Gy',
  HENRY: 'H',
  HERTZ: 'Hz',
  JOULE: 'J',
  KELVIN: 'K',
  LUMEN: 'lm',
  LUX: 'lx',
  METRE: 'm',
  MOLE: 'mol',
  NEWTON: 'N',
  OHM: 'Ω',
  PASCAL: 'Pa',
  RADIAN: 'rad',
  SECOND: 's',
  SIEMENS: 'S',
  SIEVERT: 'Sv',
  SQUARE_METRE: 'm²',
  STERADIAN: 'sr',
  TESLA: 'T',
  VOLT: 'V',
  WATT: 'W',
  WEBER: 'Wb',
}

const QUANTITY_UNIT_TYPES: Readonly<Record<string, string>> = {
  IFCQUANTITYAREA: 'AREAUNIT',
  IFCQUANTITYLENGTH: 'LENGTHUNIT',
  IFCQUANTITYTIME: 'TIMEUNIT',
  IFCQUANTITYVOLUME: 'VOLUMEUNIT',
  IFCQUANTITYWEIGHT: 'MASSUNIT',
}

const QUANTITY_VALUE_ATTRIBUTES: Readonly<Record<string, string>> = {
  IFCQUANTITYAREA: 'AreaValue',
  IFCQUANTITYCOUNT: 'CountValue',
  IFCQUANTITYLENGTH: 'LengthValue',
  IFCQUANTITYNUMBER: 'NumberValue',
  IFCQUANTITYTIME: 'TimeValue',
  IFCQUANTITYVOLUME: 'VolumeValue',
  IFCQUANTITYWEIGHT: 'WeightValue',
}

function get(entity: IfcEntity, attribute: string): IfcValue | undefined {
  try {
    return entity.get(attribute)
  } catch (reason) {
    if (
      reason instanceof IfcInvalidArgumentError
      && reason.message.startsWith(`unknown attribute "${attribute}" for `)
    ) return undefined
    throw reason
  }
}

function ref(model: IfcModel, entity: IfcEntity, attribute: string): IfcEntity | undefined {
  const value = get(entity, attribute)
  if (value?.kind !== 'ref') return undefined
  return model.getEntities().get(value.expressID)
}

function refs(model: IfcModel, value: IfcValue | undefined): IfcEntity[] {
  if (value?.kind === 'ref') {
    const entity = model.getEntities().get(value.expressID)
    return entity === undefined ? [] : [entity]
  }
  if (value?.kind === 'typed' || value?.kind === 'list') {
    return value.values.flatMap((item) => refs(model, item))
  }
  return []
}

function text(value: IfcValue | undefined): string | undefined {
  if (value?.kind !== 'enum' && value?.kind !== 'string') return undefined
  const result = value.value.trim()
  return result.length === 0 ? undefined : result
}

function attributeText(entity: IfcEntity, attribute: string): string | undefined {
  return text(get(entity, attribute))
}

function displayNumber(value: number): string {
  if (!Number.isFinite(value)) return String(value)
  return Number.isInteger(value) ? String(value) : String(Number(value.toPrecision(12)))
}

function displayValue(value: IfcValue | undefined): { value: string; valueType: string | null } | undefined {
  if (value === undefined || value.kind === 'omitted' || value.kind === 'derived') return undefined
  switch (value.kind) {
    case 'integer':
      return { value: String(value.value), valueType: 'INTEGER' }
    case 'real':
      return { value: displayNumber(value.value), valueType: 'REAL' }
    case 'string':
      return { value: value.value, valueType: 'STRING' }
    case 'enum': {
      const normalized = value.value.toUpperCase()
      if (normalized === 'T' || normalized === 'TRUE') return { value: 'Yes', valueType: 'BOOLEAN' }
      if (normalized === 'F' || normalized === 'FALSE') return { value: 'No', valueType: 'BOOLEAN' }
      if (normalized === 'U' || normalized === 'UNKNOWN') return { value: 'Unknown', valueType: 'LOGICAL' }
      return { value: value.value, valueType: 'ENUM' }
    }
    case 'ref':
      return { value: `#${value.expressID}`, valueType: 'REFERENCE' }
    case 'list': {
      const values = value.values.flatMap((item) => {
        const display = displayValue(item)
        return display === undefined ? [] : [display.value]
      })
      return values.length === 0 ? undefined : { value: values.join(', '), valueType: 'LIST' }
    }
    case 'typed': {
      const values = value.values.flatMap((item) => {
        const display = displayValue(item)
        return display === undefined ? [] : [display.value]
      })
      return values.length === 0 ? undefined : {
        value: values.join(', '),
        valueType: value.typeName.toUpperCase(),
      }
    }
  }
}

function legacyUnitSymbol(unit: IfcEntity | undefined): string | undefined {
  if (unit === undefined) return undefined
  const type = unit.getTypeName().toUpperCase()
  if (type === 'IFCSIUNIT') {
    const name = attributeText(unit, 'Name')?.toUpperCase()
    if (name === undefined) return undefined
    const symbol = SI_UNIT_SYMBOLS[name] ?? name.replaceAll('_', ' ').toLowerCase()
    const prefix = attributeText(unit, 'Prefix')?.toUpperCase()
    if (prefix === undefined) return symbol
    const prefixSymbol = SI_PREFIX_SYMBOLS[prefix] ?? `${prefix.toLowerCase()} `
    if (name === 'SQUARE_METRE') return `${prefixSymbol}m²`
    if (name === 'CUBIC_METRE') return `${prefixSymbol}m³`
    return `${prefixSymbol}${symbol}`
  }
  return attributeText(unit, 'Name') ?? type.replace(/^IFC/, '')
}

function snapshotUnit(unit: IfcEntity | undefined, model: IfcModel, includeContext: boolean): string | undefined {
  return includeContext ? unitSymbol(unit, model) : legacyUnitSymbol(unit)
}

export function unitSymbol(unit: IfcEntity | undefined, model?: IfcModel, path = new Set<bigint>()): string | undefined {
  if (unit === undefined) return undefined
  const id = unit.getExpressID()
  if (path.has(id) || path.size > 32) return undefined
  path = new Set(path); path.add(id)
  const type = unit.getTypeName().toUpperCase()
  if (type === 'IFCMONETARYUNIT') return attributeText(unit, 'Currency')
  if (type === 'IFCDERIVEDUNIT') {
    if (!model) return undefined
    const positive: string[] = [], negative: string[] = []
    const power = (value: number) => value === 1 ? '' : String(value).replace(/[-0123456789]/g, char => ({ '-': '⁻', '0': '⁰', '1': '¹', '2': '²', '3': '³', '4': '⁴', '5': '⁵', '6': '⁶', '7': '⁷', '8': '⁸', '9': '⁹' })[char]!)
    for (const element of refs(model, get(unit, 'Elements'))) {
      const exponent = Number(element.getInteger('Exponent') ?? 0n)
      const symbol = unitSymbol(ref(model, element, 'Unit'), model, path)
      if (!symbol || !exponent) continue
      ;(exponent > 0 ? positive : negative).push(`${symbol}${power(Math.abs(exponent))}`)
    }
    const numerator = positive.join('·') || '1', denominator = negative.join('·')
    return denominator ? `${numerator}/${negative.length > 1 ? `(${denominator})` : denominator}` : positive.length ? numerator : undefined
  }
  if (type === 'IFCSIUNIT') {
    const name = attributeText(unit, 'Name')?.toUpperCase()
    if (name === undefined) return undefined
    const symbol = SI_UNIT_SYMBOLS[name] ?? name.replaceAll('_', ' ').toLowerCase()
    const prefix = attributeText(unit, 'Prefix')?.toUpperCase()
    if (prefix === undefined) return symbol
    const prefixSymbol = SI_PREFIX_SYMBOLS[prefix] ?? `${prefix.toLowerCase()} `
    if (name === 'SQUARE_METRE') return `${prefixSymbol}m²`
    if (name === 'CUBIC_METRE') return `${prefixSymbol}m³`
    return `${prefixSymbol}${symbol}`
  }
  const name = attributeText(unit, 'Name')
  const named: Record<string, string> = { DEGREE: '°', DEGREES: '°', RADIAN: 'rad', RADIANS: 'rad', FOOT: 'ft', FEET: 'ft', INCH: 'in', INCHES: 'in', YARD: 'yd', YARDS: 'yd', MILE: 'mi', MILES: 'mi', 'SQUARE FOOT': 'ft²', 'SQUARE FEET': 'ft²', 'CUBIC FOOT': 'ft³', 'CUBIC FEET': 'ft³', LITRE: 'L', LITER: 'L', MINUTE: 'min', HOUR: 'h', DAY: 'd' }
  return name ? named[name.toUpperCase().replaceAll('_', ' ')] ?? name : undefined
}

export function modelPrecision(model: IfcModel): number {
  for (const context of model.getEntities().byType('IfcGeometricRepresentationContext')) {
    const value = get(context, 'Precision')
    if (value?.kind === 'real' && value.value > 0) return value.value
  }
  return 0.001
}

export function projectUnits(model: IfcModel): Map<string, string> {
  return readProjectUnits(model, true)
}

function readProjectUnits(model: IfcModel, includeContext: boolean): Map<string, string> {
  const result = new Map<string, string>()
  for (const project of model.getEntities().byType('IFCPROJECT', { includeSubtypes: true })) {
    const assignment = ref(model, project, 'UnitsInContext')
    for (const unit of refs(model, assignment === undefined ? undefined : get(assignment, 'Units'))) {
      const unitType = includeContext && unit.getTypeName().toUpperCase() === 'IFCMONETARYUNIT' ? 'MONETARYUNIT' : attributeText(unit, 'UnitType')?.toUpperCase()
      const symbol = snapshotUnit(unit, model, includeContext)
      if (unitType !== undefined && symbol !== undefined && !result.has(unitType)) {
        result.set(unitType, symbol)
      }
    }
    if (result.size > 0) break
  }
  return result
}

function valueSnapshot(
  name: string,
  value: IfcValue | undefined,
  unit: string | undefined,
  includeContext = false,
): IfcElementValueSnapshot | undefined {
  const display = displayValue(value)
  if (display === undefined) return undefined
  let scalar = includeContext ? value : undefined
  while (scalar?.kind === 'typed' && scalar.values.length === 1) scalar = scalar.values[0]
  return {
    name,
    value: display.value,
    ...(includeContext && scalar?.kind === 'real' && String(scalar.value) !== display.value ? { fullValue: String(scalar.value) } : {}),
    valueType: display.valueType,
    unit: unit ?? null,
  }
}

function projectValueUnit(value: IfcValue | undefined, units: ReadonlyMap<string, string>): string | undefined {
  if (value === undefined) return undefined
  // One label describes the whole list. Never infer it from a mixed list.
  let key: string | undefined
  for (const item of value.kind === 'list' ? value.values : [value]) {
    if (item.kind !== 'typed') return undefined
    const measure = item.typeName.toUpperCase().replace(/^IFC(POSITIVE|NONNEGATIVE)?/, '').replace(/MEASURE$/, '')
    if (key !== undefined && key !== measure) return undefined
    key = measure
  }
  return key === undefined ? undefined : units.get(`${key}UNIT`)
}

function propertyValues(
  model: IfcModel,
  property: IfcEntity,
  units: ReadonlyMap<string, string>,
  prefix = '',
  depth = 0,
  path = new Set<bigint>(),
  originalPropertyName?: string | null,
  includeContext = false,
): IfcElementValueSnapshot[] {
  const type = property.getTypeName().toUpperCase()
  const name = (originalPropertyName === undefined ? attributeText(property, 'Name') : originalPropertyName?.trim()) || `Property #${property.getExpressID()}`
  const qualifiedName = prefix.length === 0 ? name : `${prefix} / ${name}`
  const unitOwner = includeContext && type === 'IFCPROPERTYENUMERATEDVALUE'
    ? ref(model, property, 'EnumerationReference') : property
  const explicitUnit = unitOwner && snapshotUnit(ref(model, unitOwner, 'Unit'), model, includeContext)
  const snapshot = (label: string, attribute: string) => {
    const raw = get(property, attribute)
    const unit = explicitUnit ?? (includeContext ? projectValueUnit(raw, units) : undefined)
    const value = valueSnapshot(label, raw, unit, includeContext)
    return value === undefined ? [] : [value]
  }

  if (type === 'IFCCOMPLEXPROPERTY') {
    const expressID = enterNestedElementData('property', property, depth, path)
    try {
      return refs(model, get(property, 'HasProperties')).flatMap((child) => (
        propertyValues(model, child, units, qualifiedName, depth + 1, path, undefined, includeContext)
      ))
    } finally {
      path.delete(expressID)
    }
  }
  if (type === 'IFCPROPERTYSINGLEVALUE') {
    return snapshot(qualifiedName, 'NominalValue')
  }
  if (type === 'IFCPROPERTYENUMERATEDVALUE') {
    return snapshot(qualifiedName, 'EnumerationValues')
  }
  if (type === 'IFCPROPERTYLISTVALUE') {
    return snapshot(qualifiedName, 'ListValues')
  }
  if (type === 'IFCPROPERTYBOUNDEDVALUE') {
    return ([
      ['Lower bound', 'LowerBoundValue'],
      ['Upper bound', 'UpperBoundValue'],
      ['Set point', 'SetPointValue'],
    ] as const).flatMap(([label, attribute]) => snapshot(`${qualifiedName} ${label.toLowerCase()}`, attribute))
  }
  if (type === 'IFCPROPERTYTABLEVALUE') {
    const inputs = get(property, 'DefiningValues')
    const outputs = get(property, 'DefinedValues')
    const defining = displayValue(inputs)?.value
    const defined = displayValue(outputs)?.value
    if (defining === undefined && defined === undefined) return []
    const columnUnit = (attribute: string, raw: IfcValue | undefined) => includeContext
      ? unitSymbol(ref(model, property, attribute), model) ?? projectValueUnit(raw, units) : undefined
    const from = columnUnit('DefiningUnit', inputs)
    const to = columnUnit('DefinedUnit', outputs)
    return [{
      name: qualifiedName,
      value: [defining, defined].filter((item) => item !== undefined).join(' → '),
      valueType: 'TABLE',
      unit: from === to ? from ?? null : `${from ?? '—'} → ${to ?? '—'}`,
    }]
  }
  if (type === 'IFCPROPERTYREFERENCEVALUE') {
    const target = ref(model, property, 'PropertyReference')
    if (target === undefined) return []
    return [{
      name: qualifiedName,
      value: attributeText(target, 'Name') ?? `#${target.getExpressID()}`,
      valueType: target.getTypeName().toUpperCase(),
      unit: null,
    }]
  }
  return []
}

function quantityValues(
  model: IfcModel,
  quantity: IfcEntity,
  units: ReadonlyMap<string, string>,
  prefix = '',
  depth = 0,
  path = new Set<bigint>(),
  includeContext = false,
): IfcElementValueSnapshot[] {
  const type = quantity.getTypeName().toUpperCase()
  const name = attributeText(quantity, 'Name') ?? `Quantity #${quantity.getExpressID()}`
  const qualifiedName = prefix.length === 0 ? name : `${prefix} / ${name}`
  if (type === 'IFCPHYSICALCOMPLEXQUANTITY') {
    const expressID = enterNestedElementData('quantity', quantity, depth, path)
    try {
      return refs(model, get(quantity, 'HasQuantities')).flatMap((child) => (
        quantityValues(model, child, units, qualifiedName, depth + 1, path, includeContext)
      ))
    } finally {
      path.delete(expressID)
    }
  }

  const valueAttribute = QUANTITY_VALUE_ATTRIBUTES[type]
  if (valueAttribute === undefined) return []
  const explicitUnit = snapshotUnit(ref(model, quantity, 'Unit'), model, includeContext)
  const projectUnit = units.get(QUANTITY_UNIT_TYPES[type] ?? '')
  const value = valueSnapshot(qualifiedName, get(quantity, valueAttribute), explicitUnit ?? projectUnit, includeContext)
  return value === undefined ? [] : [value]
}

function propertySetSnapshot(
  model: IfcModel,
  definition: IfcEntity,
  source: IfcElementPropertySetSnapshot['source'],
  units: ReadonlyMap<string, string>,
  includeContext = false,
  applyOverrides = false,
): IfcElementPropertySetSnapshot | undefined {
  const type = definition.getTypeName().toUpperCase()
  const expressID = toSafeNumber(definition.getExpressID(), 'property set express ID')
  if (type === 'IFCPROPERTYSET') {
    if (!applyOverrides) return {
      expressID,
      name: attributeText(definition, 'Name') ?? `Property set #${expressID}`,
      kind: 'property-set',
      source,
      values: refs(model, get(definition, 'HasProperties')).flatMap(property => propertyValues(model, property, units)),
    }
    const setName = originalName(definition)
    const groups = refs(model, get(definition, 'HasProperties')).map(property => {
      const name = originalName(property)
      return { name, values: propertyValues(model, property, units, '', 0, new Set<bigint>(), name, includeContext) }
    })
    const values = groups.flatMap(group => group.values)
    propertyIdentity.set(values, { setName, groups })
    return {
      expressID,
      name: setName?.trim() || `Property set #${expressID}`,
      kind: 'property-set',
      source,
      values,
    }
  }
  if (type === 'IFCELEMENTQUANTITY') {
    return {
      expressID,
      name: attributeText(definition, 'Name') ?? `Quantities #${expressID}`,
      kind: 'quantity-set',
      source,
      values: refs(model, get(definition, 'Quantities')).flatMap((quantity) => (
        quantityValues(model, quantity, units, '', 0, new Set<bigint>(), includeContext)
      )),
    }
  }
  return undefined
}

function materialKind(type: string): string {
  const labels: Readonly<Record<string, string>> = {
    IFCMATERIAL: 'Material',
    IFCMATERIALLIST: 'Material list',
    IFCMATERIALLAYERSET: 'Material layer set',
    IFCMATERIALLAYERSETUSAGE: 'Material layer set usage',
    IFCMATERIALLAYERSETUSAGETAPERING: 'Tapered material layer set usage',
    IFCMATERIALCONSTITUENTSET: 'Material constituent set',
    IFCMATERIALPROFILESET: 'Material profile set',
    IFCMATERIALPROFILESETUSAGE: 'Material profile set usage',
    IFCMATERIALPROFILESETUSAGETAPERING: 'Tapered material profile set usage',
  }
  return labels[type.toUpperCase()] ?? type.replace(/^IFC/i, 'Ifc')
}

function materialSnapshot(
  model: IfcModel,
  selection: IfcEntity,
  source: IfcElementMaterialSnapshot['source'],
  units: ReadonlyMap<string, string>,
  includeContext = false,
): IfcElementMaterialSnapshot | undefined {
  const visited = new Set<bigint>()
  const details: IfcElementValueSnapshot[] = []

  const collect = (entity: IfcEntity, role?: string): string[] => {
    if (visited.has(entity.getExpressID())) return []
    visited.add(entity.getExpressID())
    const type = entity.getTypeName().toUpperCase()
    if (type === 'IFCMATERIAL') {
      const name = attributeText(entity, 'Name') ?? `Material #${entity.getExpressID()}`
      const category = attributeText(entity, 'Category')
      if (category !== undefined) details.push({
        name: role === undefined ? 'Category' : `${role} category`,
        value: category,
        valueType: 'STRING',
        unit: null,
      })
      return [name]
    }
    if (type === 'IFCMATERIALLAYERSETUSAGE' || type === 'IFCMATERIALLAYERSETUSAGETAPERING') {
      const set = ref(model, entity, 'ForLayerSet')
      return set === undefined ? [] : collect(set, role)
    }
    if (type === 'IFCMATERIALPROFILESETUSAGE' || type === 'IFCMATERIALPROFILESETUSAGETAPERING') {
      const set = ref(model, entity, 'ForProfileSet')
      return set === undefined ? [] : collect(set, role)
    }
    if (type === 'IFCMATERIALLAYERSET') {
      const layerUnit = units.get('LENGTHUNIT')
      return refs(model, get(entity, 'MaterialLayers')).flatMap((layer, index) => {
        const material = ref(model, layer, 'Material')
        const names = material === undefined ? [] : collect(material, `Layer ${index + 1}`)
        if (names.length > 0) details.push({
          name: `Layer ${index + 1} material`,
          value: names.join(', '),
          valueType: 'IFCMATERIAL',
          unit: null,
        })
        const thicknessValue = get(layer, 'LayerThickness')
        const thickness = displayValue(thicknessValue)?.value
        if (thickness !== undefined) {
          const unit = snapshotUnit(ref(model, layer, 'Unit'), model, includeContext) ?? layerUnit
          details.push({
            ...(includeContext ? valueSnapshot(`Layer ${index + 1} thickness`, thicknessValue, unit, true)! : {
              name: `Layer ${index + 1} thickness`, value: thickness,
              valueType: 'IFCPOSITIVELENGTHMEASURE', unit: unit ?? null,
            }),
            valueType: 'IFCPOSITIVELENGTHMEASURE',
          })
        }
        return names
      })
    }
    if (type === 'IFCMATERIALCONSTITUENTSET') {
      return refs(model, get(entity, 'MaterialConstituents')).flatMap((constituent, index) => {
        const material = ref(model, constituent, 'Material')
        const role = attributeText(constituent, 'Name') ?? `Constituent ${index + 1}`
        const names = material === undefined ? [] : collect(material, role)
        if (names.length > 0) details.push({
          name: `${role} material`,
          value: names.join(', '),
          valueType: 'IFCMATERIAL',
          unit: null,
        })
        return names
      })
    }
    if (type === 'IFCMATERIALPROFILESET') {
      return refs(model, get(entity, 'MaterialProfiles')).flatMap((profile, index) => {
        const material = ref(model, profile, 'Material')
        const role = attributeText(profile, 'Name') ?? `Profile ${index + 1}`
        const names = material === undefined ? [] : collect(material, role)
        if (names.length > 0) details.push({
          name: `${role} material`,
          value: names.join(', '),
          valueType: 'IFCMATERIAL',
          unit: null,
        })
        return names
      })
    }
    if (type === 'IFCMATERIALLIST') {
      return refs(model, get(entity, 'Materials')).flatMap((material, index) => (
        collect(material, `Material ${index + 1}`)
      ))
    }
    if (type === 'IFCMATERIALLAYER' || type === 'IFCMATERIALCONSTITUENT' || type === 'IFCMATERIALPROFILE') {
      const material = ref(model, entity, 'Material')
      return material === undefined ? [] : collect(material, role)
    }
    return []
  }

  const names = collect(selection)
  const ownName = attributeText(selection, 'LayerSetName')
    ?? attributeText(selection, 'Name')
  const name = ownName ?? [...new Set(names)].join(', ')
  if (name.length === 0) return undefined
  return {
    name,
    kind: materialKind(selection.getTypeName()),
    source,
    details,
  }
}

type CachedPropertyDefinition = {
  readonly occurrence: IfcElementPropertySetSnapshot | null
  readonly type: IfcElementPropertySetSnapshot | null
}

type CachedMaterial = {
  readonly occurrence: IfcElementMaterialSnapshot | null
  readonly type: IfcElementMaterialSnapshot | null
}

/**
 * Resolve one product's semantic data without walking unrelated products.
 * Decoded definitions and materials are shared until clearing/disposal or
 * optional FIFO eviction. Project units stay cached until clearing/disposal.
 */
export function createElementDataResolver(
  model: IfcModel,
  semanticIndex: IfcSemanticRelationIndex,
  maxCacheEntries?: number,
  options: IfcElementDataOptions = {},
): IfcElementDataResolver {
  const includeContext = options.includeContext === true
  const applyOverrides = includeContext || modelHasPublishedEdits(model)
  let contextResolver: IfcElementDataResolver | undefined
  const limit = cacheLimit(maxCacheEntries)
  const definitions = new Map<number, CachedPropertyDefinition>()
  const materials = new Map<number, CachedMaterial>()
  let units: ReadonlyMap<string, string> | undefined
  let precision: number | undefined
  let definitionHits = 0
  let definitionMisses = 0
  let materialHits = 0
  let materialMisses = 0
  let disposed = false

  const assertUsable = () => {
    if (disposed) {
      throw new IfcClosedModelError('the element-data resolver is disposed')
    }
  }
  const getUnits = () => {
    units ??= readProjectUnits(model, includeContext)
    return units
  }
  const definitionFor = (
    entityIndex: number,
    source: IfcElementPropertySetSnapshot['source'],
  ) => {
    let cached = definitions.get(entityIndex)
    if (cached === undefined) {
      definitionMisses += 1
      const definition = model.getEntities().at(entityIndex)
      const occurrence = definition === undefined
        ? null
        : propertySetSnapshot(model, definition, 'occurrence', getUnits(), includeContext, applyOverrides) ?? null
      cached = {
        occurrence,
        type: occurrence === null
          ? null
          : { ...occurrence, source: 'type' },
      }
      putCached(definitions, entityIndex, cached, limit)
    } else {
      definitionHits += 1
    }
    return cached[source]
  }
  const materialFor = (
    entityIndex: number,
    source: IfcElementMaterialSnapshot['source'],
  ) => {
    let cached = materials.get(entityIndex)
    if (cached === undefined) {
      materialMisses += 1
      const selection = model.getEntities().at(entityIndex)
      const occurrence = selection === undefined
        ? null
        : materialSnapshot(model, selection, 'occurrence', getUnits(), includeContext) ?? null
      cached = {
        occurrence,
        type: occurrence === null
          ? null
          : { ...occurrence, source: 'type' },
      }
      putCached(materials, entityIndex, cached, limit)
    } else {
      materialHits += 1
    }
    return cached[source]
  }

  const resolver: IfcElementDataResolver = {
    resolve(inputID, settings = {}) {
      checkOptionKeys(settings, elementDataKeys, 'resolve()')
      assertUsable()
      if (settings.includeContext && !includeContext) {
        contextResolver ??= createElementDataResolver(model, semanticIndex, maxCacheEntries, { includeContext: true })
        return contextResolver.resolve(inputID)
      }
      const expressID = toSafeNumber(toExpressID(inputID), 'element data express ID')
      const product = model.getEntities().get(expressID)
      if (product === undefined) return undefined

      const propertySets: IfcElementPropertySetSnapshot[] = []
      const resolvedMaterials: IfcElementMaterialSnapshot[] = []
      const definitionKeys = new Set<string>()
      const materialKeys = new Set<string>()
      const typeRows: number[] = []
      const typeRowSet = new Set<number>()

      const collectSubject = (
        entityIndex: number,
        source: IfcElementPropertySetSnapshot['source'],
      ) => {
        const edges = semanticIndex.edgesForEntityIndex(entityIndex)
        if (edges === undefined) return
        for (const kind of ['property-definition', 'quantity-definition'] as const) {
          edges.forEachTargetOfKind(kind, (targetIndex) => {
            const key = `${targetIndex}:${source}`
            if (definitionKeys.has(key)) return
            definitionKeys.add(key)
            const snapshot = definitionFor(targetIndex, source)
            if (snapshot !== null && ((applyOverrides && snapshot.kind === 'property-set') || snapshot.values.length > 0)) {
              propertySets.push(snapshot)
            }
          })
        }
        edges.forEachTargetOfKind('material-assignment', (targetIndex) => {
          const key = `${targetIndex}:${source}`
          if (materialKeys.has(key)) return
          materialKeys.add(key)
          const snapshot = materialFor(targetIndex, source)
          if (snapshot !== null) resolvedMaterials.push(snapshot)
        })
      }

      const productIndex = product.getEntityIndex()
      collectSubject(productIndex, 'occurrence')
      semanticIndex.edgesForEntityIndex(productIndex)
        ?.forEachTargetOfKind('type-assignment', (typeIndex) => {
          if (typeRowSet.has(typeIndex)) return
          typeRowSet.add(typeIndex)
          typeRows.push(typeIndex)
        })
      for (const typeIndex of typeRows) collectSubject(typeIndex, 'type')

      return {
        expressID,
        ...(includeContext && units ? { numericContext: { schema: model.getSchema(), precision: precision ??= modelPrecision(model), projectLengthUnit: units.get('LENGTHUNIT') ?? '' } } : {}),
        ...readElementIdentity(model, expressID, false, includeContext),
        propertySets: applyOverrides ? applicablePropertySets(propertySets) : propertySets,
        materials: resolvedMaterials,
      }
    },
    getCacheMetrics() {
      assertUsable()
      const context = contextResolver?.getCacheMetrics()
      return {
        definitionEntries: definitions.size + (context?.definitionEntries ?? 0),
        definitionHits: definitionHits + (context?.definitionHits ?? 0),
        definitionMisses: definitionMisses + (context?.definitionMisses ?? 0),
        materialEntries: materials.size + (context?.materialEntries ?? 0),
        materialHits: materialHits + (context?.materialHits ?? 0),
        materialMisses: materialMisses + (context?.materialMisses ?? 0),
        projectUnitsResolved: units !== undefined || (context?.projectUnitsResolved ?? false),
      }
    },
    clearCache() {
      assertUsable()
      definitions.clear()
      materials.clear()
      units = undefined
      precision = undefined
      contextResolver?.clearCache()
    },
    isDisposed() {
      return disposed
    },
    dispose() {
      if (disposed) return
      disposed = true
      definitions.clear()
      materials.clear()
      units = undefined
      precision = undefined
      contextResolver?.dispose()
      contextResolver = undefined
    },
    [Symbol.dispose]() {
      resolver.dispose()
    },
  }
  return resolver
}

/** Extract product property sets, quantities and semantic material assignments. */
export function extractElementDataSnapshots(
  model: IfcModel,
  semanticIndex?: IfcSemanticRelationIndex,
  options: IfcElementDataOptions = {},
): IfcElementDataSnapshot[] {
  const includeContext = options.includeContext === true
  const applyOverrides = includeContext || modelHasPublishedEdits(model)
  const units = readProjectUnits(model, includeContext)
  const builders = new Map<bigint, ElementDataBuilder>()
  const productsByType = new Map<bigint, Set<bigint>>()
  const typesByProduct = new Map<bigint, IfcEntity[]>()
  const semanticTypeRows = new Set<number>()
  if (semanticIndex !== undefined) {
    for (const entity of model.getEntities().byType('IFCTYPEOBJECT', { includeSubtypes: true })) {
      semanticTypeRows.add(entity.getEntityIndex())
    }
  }
  const propertySetSnapshots = new Map<string, IfcElementPropertySetSnapshot | null>()
  const materialSnapshots = new Map<string, IfcElementMaterialSnapshot | null>()

  const builderFor = (expressID: bigint) => {
    let builder = builders.get(expressID)
    if (builder === undefined) {
      builder = {
        propertySets: [],
        materials: [],
        propertySetKeys: new Set(),
        materialKeys: new Set(),
      }
      builders.set(expressID, builder)
    }
    return builder
  }

  const addTypeAssignment = (product: IfcEntity, type: IfcEntity) => {
    const assignedProducts = productsByType.get(type.getExpressID()) ?? new Set<bigint>()
    assignedProducts.add(product.getExpressID())
    productsByType.set(type.getExpressID(), assignedProducts)
    const assignedTypes = typesByProduct.get(product.getExpressID()) ?? []
    assignedTypes.push(type)
    typesByProduct.set(product.getExpressID(), assignedTypes)
  }

  if (semanticIndex === undefined) {
    for (const relation of model.getEntities().byType('IFCRELDEFINESBYTYPE', { includeSubtypes: true })) {
      const type = ref(model, relation, 'RelatingType')
      if (type === undefined) continue
      for (const product of refs(model, get(relation, 'RelatedObjects'))) {
        addTypeAssignment(product, type)
      }
    }
  } else {
    const entities = model.getEntities()
    for (const subjectIndex of semanticIndex.subjectEntityIndices) {
      const product = entities.at(subjectIndex)
      const edges = semanticIndex.edgesForEntityIndex(subjectIndex)
      if (product === undefined || edges === undefined) continue
      edges.forEachTargetOfKind('type-assignment', (typeIndex) => {
        const type = entities.at(typeIndex)
        if (type !== undefined) addTypeAssignment(product, type)
      })
    }
  }

  const targetProducts = (
    target: IfcEntity,
  ): { ids: Iterable<bigint>; source: 'occurrence' | 'type' } => {
    const products = productsByType.get(target.getExpressID())
    return products === undefined
      ? { ids: [target.getExpressID()], source: 'occurrence' }
      : { ids: products, source: 'type' }
  }

  const addPropertySet = (productID: bigint, definition: IfcEntity, source: 'occurrence' | 'type') => {
    const key = `${definition.getExpressID()}:${source}`
    let snapshot = propertySetSnapshots.get(key)
    if (snapshot === undefined) {
      snapshot = propertySetSnapshot(model, definition, source, units, includeContext, applyOverrides) ?? null
      propertySetSnapshots.set(key, snapshot)
    }
    if (snapshot === null || (!(applyOverrides && snapshot.kind === 'property-set') && snapshot.values.length === 0)) return
    const builder = builderFor(productID)
    if (builder.propertySetKeys.has(key)) return
    builder.propertySetKeys.add(key)
    builder.propertySets.push(snapshot)
  }

  if (semanticIndex === undefined) {
    for (const relation of model.getEntities().byType('IFCRELDEFINESBYPROPERTIES', { includeSubtypes: true })) {
      const definition = applyOverrides ? undefined : ref(model, relation, 'RelatingPropertyDefinition')
      const definitions = applyOverrides ? refs(model, get(relation, 'RelatingPropertyDefinition')) : definition ? [definition] : []
      if (definitions.length === 0) continue
      for (const target of refs(model, get(relation, 'RelatedObjects'))) {
        const resolved = targetProducts(target)
        for (const definition of definitions) for (const productID of resolved.ids) addPropertySet(productID, definition, resolved.source)
      }
    }

    for (const [productID, types] of typesByProduct) {
      for (const type of types) {
        for (const definition of refs(model, get(type, 'HasPropertySets'))) {
          addPropertySet(productID, definition, 'type')
        }
      }
    }
  } else {
    const entities = model.getEntities()
    const addDefinitions = (
      subject: IfcEntity,
      productIDs: Iterable<bigint>,
      source: 'occurrence' | 'type',
    ) => {
      const edges = semanticIndex.edgesForEntityIndex(subject.getEntityIndex())
      if (edges === undefined) return
      for (const kind of ['property-definition', 'quantity-definition'] as const) {
        edges.forEachTargetOfKind(kind, (definitionIndex) => {
          const definition = entities.at(definitionIndex)
          if (definition === undefined) return
          for (const productID of productIDs) addPropertySet(productID, definition, source)
        })
      }
    }
    for (const subjectIndex of semanticIndex.subjectEntityIndices) {
      const subject = entities.at(subjectIndex)
      if (
        subject === undefined
        || semanticTypeRows.has(subjectIndex)
        || productsByType.has(subject.getExpressID())
      ) continue
      addDefinitions(subject, [subject.getExpressID()], 'occurrence')
    }
    for (const [productID, types] of typesByProduct) {
      for (const type of types) addDefinitions(type, [productID], 'type')
    }
  }

  const addMaterial = (
    productIDs: Iterable<bigint>,
    selection: IfcEntity,
    source: 'occurrence' | 'type',
  ) => {
    const key = `${selection.getExpressID()}:${source}`
    let snapshot = materialSnapshots.get(key)
    if (snapshot === undefined) {
      snapshot = materialSnapshot(model, selection, source, units, includeContext) ?? null
      materialSnapshots.set(key, snapshot)
    }
    if (snapshot === null) return
    for (const productID of productIDs) {
      const builder = builderFor(productID)
      if (builder.materialKeys.has(key)) continue
      builder.materialKeys.add(key)
      builder.materials.push(snapshot)
    }
  }

  if (semanticIndex === undefined) {
    for (const relation of model.getEntities().byType('IFCRELASSOCIATESMATERIAL', { includeSubtypes: true })) {
      const selection = ref(model, relation, 'RelatingMaterial')
      if (selection === undefined) continue
      for (const target of refs(model, get(relation, 'RelatedObjects'))) {
        const resolved = targetProducts(target)
        addMaterial(resolved.ids, selection, resolved.source)
      }
    }
  } else {
    const entities = model.getEntities()
    const addMaterials = (
      subject: IfcEntity,
      productIDs: Iterable<bigint>,
      source: 'occurrence' | 'type',
    ) => {
      semanticIndex.edgesForEntityIndex(subject.getEntityIndex())
        ?.forEachTargetOfKind('material-assignment', (selectionIndex) => {
          const selection = entities.at(selectionIndex)
          if (selection !== undefined) addMaterial(productIDs, selection, source)
        })
    }
    for (const subjectIndex of semanticIndex.subjectEntityIndices) {
      const subject = entities.at(subjectIndex)
      if (
        subject === undefined
        || semanticTypeRows.has(subjectIndex)
        || productsByType.has(subject.getExpressID())
      ) continue
      addMaterials(subject, [subject.getExpressID()], 'occurrence')
    }
    for (const [productID, types] of typesByProduct) {
      for (const type of types) addMaterials(type, [productID], 'type')
    }
  }

  const numericContext = includeContext ? { schema: model.getSchema(), precision: modelPrecision(model), projectLengthUnit: units.get('LENGTHUNIT') ?? '' } : undefined
  return [...builders].map(([expressID, builder]) => ({
    expressID: toSafeNumber(expressID, 'element data express ID'),
    ...(numericContext ? { numericContext } : {}),
    propertySets: applyOverrides ? applicablePropertySets(builder.propertySets) : builder.propertySets,
    materials: builder.materials,
  }))
}
