import type { IfcCleanupOptions } from './bulk.js'
import { requireEditTarget, type EditValidationContext } from './edit-validation.js'
import { copyArray, copyBytes, copyEditValue, editEntityId, type EditValue, type EditValueInput } from '../abi/edit-values.js'
import { IfcInvalidArgumentError, IfcError, editErrorContext, namedEditError } from '../errors.js'
import type { EditSchema, IfcAttributeName, IfcEntityName, IfcSchemaRelease } from './edit-schema.js'
import type { PropertyRenames } from './property-renames.js'
import { createPropertyNameLookup, propertyWrapper } from './property-lookup.js'
import type { IfcPropertyEditor, IfcPropertyEdit, IfcOwnerHistory } from './property-editor.js'

export type { IfcAttributeName, IfcEntityName, IfcSchemaRelease } from './edit-schema.js'
/** Checked inside the owning model's synchronous mutation/serialized worker call. */
export interface IfcMutationOptions { expectedRevision?: number | bigint }
export interface IfcNamedEditOptions extends IfcMutationOptions {
  /** Explicit selection replaces the single id argument; never expands to other owners by default. */
  products?: readonly (number | bigint)[]
}
export type IfcEditTarget = number | bigint | { products: readonly (number | bigint)[] }
export type IfcNamedPropertyOptions = IfcNamedEditOptions & {
  scope?: 'only-this' | 'shared'
  /** Create a missing property inside an existing set. Requires explicit valueType. */
  create?: boolean
  ownerHistory?: IfcOwnerHistory
  /** Optional deterministic entropy, useful for reproducible bulk transforms. */
  randomBytes?: Uint8Array
} & (
  /** Intentional wrapper conversion always requires a named target type. */
  { convert: true; valueType: string } | { convert?: false; valueType?: string })
export type IfcPropertyInput = string | number | bigint | boolean | EditValueInput
export interface IfcNamedAttributeEdit<T extends IfcEntityName = IfcEntityName, R extends IfcSchemaRelease = IfcSchemaRelease> extends IfcNamedEditOptions {
  expressID: number | bigint
  name: IfcAttributeName<T, R>
  value: string | EditValueInput
}
export interface IfcNamedEditResult {
  revision: bigint
  /** One entry per selected product; IDs reflect splits/overrides after the commit. */
  products: { expressID: bigint; propertySet?: bigint; property?: bigint }[]
}
/** Shared signatures for synchronous models and async local/worker sessions. */
export interface IfcNamedEditor<Result = IfcNamedEditResult> {
  /** Set a scalar schema attribute on any schema entity, including inherited names. Refuses identity and structural slots. */
  setAttribute<T extends IfcEntityName = IfcEntityName, R extends IfcSchemaRelease = IfcSchemaRelease>(id: IfcEditTarget, name: IfcAttributeName<T, R>, value: string | EditValueInput, options?: IfcNamedEditOptions): Result
  /** Resolve every name before committing the entire selection as one transaction and undo step. */
  setAttributes<T extends IfcEntityName = IfcEntityName, R extends IfcSchemaRelease = IfcSchemaRelease>(edits: readonly IfcNamedAttributeEdit<T, R>[], options?: IfcNamedEditOptions): Result
  /** Edit a scalar or select one enumerated value. Referenced choices constrain conversions too. Defaults to only-this occurrence isolation. */
  setProperty(id: IfcEditTarget, psetName: string, propName: string, value: IfcPropertyInput, options?: IfcNamedPropertyOptions): Result
}

export function copyCleanupOptions(options?: IfcCleanupOptions, extra?: string): IfcCleanupOptions {
  const settings = copyMutationOptions(options)
  for (const key in options) {
    if (key !== 'expectedRevision' && key !== 'dryRun' && key !== extra) throw new IfcInvalidArgumentError('Unknown cleanup option ' + key)
  }
  const dryRun = options?.dryRun
  if (dryRun !== undefined && typeof dryRun !== 'boolean') throw new IfcInvalidArgumentError('Expected a boolean dryRun')
  return { ...settings, dryRun: dryRun === true }
}

export function copyMutationOptions(options?: IfcMutationOptions): IfcMutationOptions {
  // Ignoring a misspelling would commit without the check the caller asked for.
  for (const key in options) {
    if (key === 'expectedRevision' || !/^expect/i.test(key) || options[key as keyof IfcMutationOptions] === undefined) continue
    throw new IfcInvalidArgumentError(`An edit has no option "${key}". Did you mean "expectedRevision"?`)
  }
  const expectedRevision = options?.expectedRevision
  return expectedRevision === undefined ? {} : { expectedRevision }
}

export function checkExpectedRevision(actual: bigint, options?: IfcMutationOptions): void {
  const expected = options?.expectedRevision
  if (expected === undefined) return
  if ((typeof expected !== 'bigint' && (typeof expected !== 'number' || !Number.isSafeInteger(expected))) || expected < 0) {
    throw new IfcInvalidArgumentError('expectedRevision must be a non-negative bigint or safe integer. Read the current revision and retry.')
  }
  if (BigInt(expected) !== actual) namedEditError('stale_revision', `Expected revision ${expected}, current revision ${actual}.`, { expectedRevision: BigInt(expected), currentRevision: actual }, 'Re-read the current revision and retry the mutation.')
}

function copyNamedOptions(options?: IfcNamedEditOptions): IfcNamedEditOptions {
  const settings = copyMutationOptions(options)
  const products = options?.products
  return products === undefined ? settings : { ...settings, products: copyArray(products) }
}

export function copyNamedAttributeOptions(options?: IfcNamedEditOptions): IfcNamedEditOptions {
  const settings = copyNamedOptions(options)
  // Keep the unsupported field so named attribute validation can reject it.
  return options && 'scope' in options ? Object.assign(settings, { scope: options.scope }) : settings
}

export function copyNamedTarget(target: IfcEditTarget): IfcEditTarget {
  return typeof target === 'object' ? { products: copyArray(target.products) } : target
}

export function copyNamedAttributes<T extends IfcEntityName, R extends IfcSchemaRelease>(edits: readonly IfcNamedAttributeEdit<T, R>[]): IfcNamedAttributeEdit<T, R>[] {
  return copyArray(edits, edit => {
    const settings = copyNamedAttributeOptions(edit)
    const { expressID, name, value } = edit
    return { ...settings, expressID, name, value: typeof value === 'string' ? value : copyEditValue(value) }
  })
}

export function copyNamedPropertyOptions(options?: IfcNamedPropertyOptions): IfcNamedPropertyOptions {
  const settings = copyNamedOptions(options)
  const { scope, create, ownerHistory, randomBytes, convert, valueType } = options ?? {}
  return {
    ...settings, scope, create, valueType, convert,
    ownerHistory: typeof ownerHistory === 'object' && ownerHistory !== null
      ? { user: ownerHistory.user, application: ownerHistory.application, timestamp: ownerHistory.timestamp }
      : ownerHistory,
    randomBytes: randomBytes === undefined ? undefined : copyBytes(randomBytes, 'randomBytes'),
  } as IfcNamedPropertyOptions
}

function selection(target: IfcEditTarget, options: IfcNamedEditOptions): bigint[] {
  const ids = (typeof target === 'object' ? target.products : options.products ?? [target]).map((id, productIndex) => {
    try { return editEntityId(id) } catch (error) { return editErrorContext(error, { productIndex }) }
  })
  if (ids.length === 0) throw new IfcInvalidArgumentError('edit: EmptyProducts')
  if (typeof target === 'object' && options.products !== undefined) namedEditError('ambiguous_selection', 'Products were supplied twice.', {}, 'Supply products only in the target object.')
  if (typeof target !== 'object' && options.products !== undefined && ids[0] !== editEntityId(target)) namedEditError('ambiguous_selection', 'The positional id must equal the first selected product.', { entityId: editEntityId(target) }, 'Use { products: [...] } as the target, without a positional id.')
  if (new Set(ids).size !== ids.length) throw new IfcInvalidArgumentError('edit: DuplicateProduct')
  return ids
}
function editable(name: string, category: string): boolean { return !['GlobalId', 'OwnerHistory'].includes(name) && Object.hasOwn(kinds, category) && !['entity', 'aggregate'].includes(category) }
function editableNames(table: EditSchema, type: string): string[] {
  const result = new Set<string>()
  while (type) { const entity = table.entities[type]; if (!entity) break; for (const [name, [, category]] of Object.entries(entity[1])) if (editable(name, category)) result.add(name); type = entity[0] }
  return [...result].sort()
}
const kinds: Record<string, readonly string[]> = {
  string: ['string'], real: ['real32', 'real64', 'integer'], integer: ['integer'],
  boolean: ['boolean'], logical: ['logical', 'boolean'], enum: ['enumeration'],
  binary: ['binary'], aggregate: ['list'], entity: ['ref'], select: ['typed'],
}
function coerceForCategory(category: string | undefined, value: EditValue): EditValue {
  if (value.kind !== 'enumeration' || typeof value.value !== 'string') return value
  const upper = value.value.toUpperCase()
  if (category === 'boolean') {
    if (upper === 'T') return { kind: 'boolean', value: true }
    if (upper === 'F') return { kind: 'boolean', value: false }
  } else if (category === 'logical') {
    if (upper === 'T') return { kind: 'logical', value: true }
    if (upper === 'F') return { kind: 'logical', value: false }
    if (upper === 'U') return { kind: 'logical', value: 'unknown' }
  }
  return value
}
function matches(category: string, value: EditValue): boolean {
  return value.kind === 'omitted' || value.kind === 'derived' || (kinds[category]?.includes(value.kind) ?? false)
}
function attribute(table: EditSchema, type: string, name: string): readonly [number, string, string] | undefined {
  while (type !== '') {
    const entity = Object.hasOwn(table.entities, type) ? table.entities[type] : undefined
    if (!entity) return undefined
    if (Object.hasOwn(entity[1], name)) return entity[1][name]
    type = entity[0]
  }
  return undefined
}
function scalar(value: Exclude<IfcPropertyInput, EditValueInput>): EditValue {
  switch (typeof value) {
    case 'string': return { kind: 'string', value }
    case 'number': return { kind: 'real64', value }
    case 'bigint': return { kind: 'integer', value }
    case 'boolean': return { kind: 'boolean', value }
  }
}

function scalarRecovery(wrapper: string | undefined, category: string | undefined, value: IfcPropertyInput): string {
  const suffix = wrapper ? ` to keep ${wrapper}.` : '.'
  switch (category) {
    case 'string': return `Pass a string${suffix}`
    case 'boolean': return `Pass a boolean (true or false)${suffix}`
    case 'logical': return `Pass a boolean or a logical EditValue${suffix}`
    case 'integer': return typeof value === 'number' && Number.isSafeInteger(value) ? `Use ${value}n (a bigint)${suffix}` : `Pass a bigint${suffix}`
    case 'real': return `Pass a finite number or a bigint${suffix}`
    case 'binary': return `Pass a binary EditValue${suffix}`
    case 'aggregate': return `Pass a list EditValue${suffix}`
    default: return 'Pass a scalar matching the expected IFC wrapper.'
  }
}

/** Only adapts names/values; the existing core transaction owns all publication and rollback. */
export function createNamedEditor(editor: Pick<IfcPropertyEditor, 'commit' | 'getRevision' | 'referenceOwners'>, context: () => EditValidationContext, createRenames: () => PropertyRenames, commitProperties: (requests: readonly IfcPropertyEdit[], randomBytes: Uint8Array | undefined, options: IfcMutationOptions, routes: import('../abi/raw-api.types.js').RawEditPropertyRoute[]) => bigint): IfcNamedEditor {
  const metadata = () => {
    const { entities, schema, table } = context()
    if (!table) throw new IfcInvalidArgumentError(`Unsupported edit schema ${schema}. Open an IFC2X3, IFC4 or IFC4X3_ADD2 model.`)
    return { entities, table, schema }
  }
  const setAttributes: IfcNamedEditor['setAttributes'] = (input, settings) => {
    const options = copyNamedAttributeOptions(settings)
    const edits = copyNamedAttributes(input)
    const currentRevision = editor.getRevision()
    checkExpectedRevision(currentRevision, options)
    if (edits.length === 0) throw new IfcInvalidArgumentError('At least one attribute edit is required. Supply a named attribute and value.')
    if (options.products !== undefined && edits.length > 1) namedEditError('ambiguous_selection', 'Batch-level products cannot be combined with multiple attribute edits.', {}, 'Put products on each edit, or use setAttribute({ products }, name, value).')
    const { entities, table, schema } = metadata()
    const origins: { requestIndex: number; productIndex: number; entityId: bigint }[] = []
    const renames = createRenames()
    const pairs = new Set<string>()
    const ids = new Set<bigint>()
    const staged = edits.flatMap((edit, requestIndex) => {
      try {
        const settings = { ...options, ...edit }
        checkExpectedRevision(currentRevision, settings)
        if ('scope' in settings) namedEditError('invalid_argument', 'Attribute edits have no scope option.', { requestIndex }, 'Remove scope and select the attribute targets explicitly.')
        return selection(edit.expressID, settings).map((id, productIndex) => {
          try {
            requireEditTarget(context(), id, null)
            const entity = entities.get(id)
            if (!entity) throw new IfcInvalidArgumentError(`edit: UnknownEntity; entity #${id}`)
            const type = entity.getTypeName().toUpperCase()
            const attr = attribute(table, type, edit.name)
            if (!attr) namedEditError('attribute_not_found', `${type} has no attribute '${edit.name}' in ${schema}. Editable names: ${editableNames(table, type).join(', ')}.`, { entityId: id, entityType: type, attributeName: edit.name, productIndex }, 'Choose one of the listed editable names for the opened schema.')
            const [index, category] = attr
            const rawValue = typeof edit.value === 'string' ? { kind: 'string' as const, value: edit.value } : (edit.value as EditValue)
            const scalarSelect = rawValue?.kind === 'typed' &&
              !['list', 'ref', 'typed', 'omitted', 'derived'].includes(rawValue.value.kind)
            if (edit.name === 'GlobalId' || edit.name === 'OwnerHistory' || category === 'entity' || category === 'aggregate' || (category === 'select' && !scalarSelect)) {
              namedEditError(['GlobalId', 'OwnerHistory'].includes(edit.name) ? 'identity_attribute' : 'structural_attribute', `${type}.${edit.name} is identity or structural data.`, { entityId: id, entityType: type, attributeName: edit.name, productIndex }, 'Use an explicit indexed commit after checking identity and references.')
            }
            const value = rawValue && typeof rawValue === 'object' ? coerceForCategory(category, rawValue) : rawValue
            if (!value || typeof value !== 'object' || !matches(category, value)) return editErrorContext(new IfcInvalidArgumentError('edit: value_kind'), { entityId: id, entityType: type, attributeName: edit.name, expectedKind: category, receivedKind: value?.kind ?? typeof value })
            const pair = `${id}:${index}`
            if (pairs.has(pair)) namedEditError('duplicate_attribute', `Attribute ${edit.name} on #${id} is targeted twice.`, { requestIndex, productIndex, entityId: id, entityType: type, attributeName: edit.name }, 'Supply one value per target and attribute in a batch.')
            if (edit.name === 'Name') renames.add(table, type, id, { name: value.kind === 'string' ? value.value : undefined, requestIndex, productIndex })
            pairs.add(pair); origins.push({ requestIndex, productIndex, entityId: id })
            ids.add(id)
            return { expressID: id, attribute: index, value }
          } catch (error) { return editErrorContext(error, { productIndex, entityId: id }) }
        })
      } catch (error) { return editErrorContext(error, { requestIndex }) }
    })
    renames.validate(entities)
    let revision: bigint
    try { revision = editor.commit(staged, options) } catch (error) {
      if (error instanceof IfcError && error.requestIndex !== undefined) { const origin = origins[error.requestIndex]; if (origin) { error.requestIndex = origin.requestIndex; error.productIndex = origin.productIndex; error.entityId ??= origin.entityId } }
      throw error
    }
    return { revision, products: [...ids].map(expressID => ({ expressID })) }
  }
  return {
    setAttributes,
    setAttribute(id, name, value, options) {
      const settings = copyNamedAttributeOptions(options)
      const ids = selection(copyNamedTarget(id), settings)
      return setAttributes([{ expressID: ids[0]!, name, value, products: ids }], settings)
    },
    setProperty(id, psetName, propName, input, settings) {
      const options = copyNamedPropertyOptions(settings)
      const target = copyNamedTarget(id)
      const value = typeof input === 'object' && input !== null ? copyEditValue(input) : input
      checkExpectedRevision(editor.getRevision(), options)
      const ids = selection(target, options)
      if (options.scope !== undefined && !['only-this', 'shared'].includes(options.scope)) throw new IfcInvalidArgumentError('Unknown scope. Use only-this or shared.')
      const { entities, table } = metadata()
      ids.forEach((id, productIndex) => { try { requireEditTarget(context(), id) } catch (error) { editErrorContext(error, { requestIndex: productIndex, productIndex }) } })
      const lookup = createPropertyNameLookup(entities, ids, (id, kind) => editor.referenceOwners(id, kind))
      const requests: IfcPropertyEdit[] = []
      const productsOf = new Map<string, bigint[]>()
      for (const [requestIndex, expressID] of ids.entries()) {
        try {
          const found = lookup(expressID, psetName, propName)
          const entityType = entities.get(expressID)!.getTypeName()
          if (found.propertySet === undefined) namedEditError('property_not_found', `${entityType} #${expressID} has no set '${psetName}'.`, { entityId: expressID, entityType, setName: psetName, propertyName: propName }, 'Add the named set with addPropertySet, or choose an existing set.')
          if (found.property === undefined && !options.create) namedEditError('property_not_found', `Set #${found.propertySet} (${psetName}) exists but has no property '${propName}'.`, { entityId: expressID, entityType, propertySetId: found.propertySet, setName: psetName, propertyName: propName }, 'Pass create: true with an explicit valueType to add this property to the existing set.')
          if (found.property === undefined && !options.valueType) namedEditError('invalid_argument', 'Creating a property requires valueType.', { entityId: expressID, entityType }, 'Supply valueType, for example IFCLABEL for a string.')
          const quantity = entities.get(found.propertySet)?.getTypeName().toUpperCase() === 'IFCELEMENTQUANTITY'
          if (quantity && (options.convert || options.valueType || found.property === undefined))
            throw new IfcInvalidArgumentError('Changing the measure type or adding a quantity requires a new quantity definition.')
          const expected = quantity || found.property === undefined ? undefined : propertyWrapper(entities.get(found.property))
          const details = { entityId: expressID, entityType, propertyId: found.property, propertySetId: found.propertySet, setName: psetName, propertyName: propName }
          if (options.convert && !options.valueType) namedEditError('invalid_argument', 'convert requires valueType.', details, 'Supply the target wrapper explicitly for the intentional conversion.')
          const hint = options.valueType?.toUpperCase()
          if (expected && hint && hint !== expected && !options.convert) namedEditError('property_type_change', `Expected existing wrapper ${expected}, received creation hint ${hint}.`, { ...details, expectedKind: expected, receivedKind: typeof value === 'object' && value !== null ? value.kind === 'typed' ? value.value.kind : value.kind : scalar(value).kind }, `Omit the creation hint for this existing property. ${scalarRecovery(expected, table.wrappers[expected], value)}`)
          const initialWrapper = options.convert || expected === undefined ? hint ?? expected : expected
          let input: EditValue = typeof value === 'object' && value !== null ? value : scalar(value as Exclude<IfcPropertyInput, EditValueInput>)
          if (!input || typeof input.kind !== 'string' || (input.kind === 'typed' && (typeof input.name !== 'string' || !input.value))) {
            namedEditError('property_type_change', `Expected ${initialWrapper ?? 'an explicit valueType'}, received ${typeof value}.`, { ...details, expectedKind: initialWrapper ?? 'an explicit valueType', receivedKind: typeof value }, scalarRecovery(initialWrapper, initialWrapper === undefined ? undefined : table.wrappers[initialWrapper], value))
          }
          const suppliedWrapper = input.kind === 'typed' ? input.name.toUpperCase() : undefined
          const wrapper = options.convert ? hint ?? expected : expected === undefined ? hint ?? suppliedWrapper : expected
          const category = wrapper === undefined ? undefined : table.wrappers[wrapper]
          let payload = input.kind === 'typed' ? input.value : input
          if (payload && typeof payload === 'object') {
            const coerced = coerceForCategory(category, payload)
            if (coerced !== payload) {
              payload = coerced
              input = input.kind === 'typed' ? { kind: 'typed', name: input.name, value: coerced } : coerced
            }
          }
          // No inference from lexical payload: the schema determines the wrapper category.
          if (!quantity && input.kind !== 'omitted' && (!wrapper || !category || !matches(category, payload) || payload.kind === 'derived' || (suppliedWrapper !== undefined && suppliedWrapper !== wrapper))) {
            namedEditError('property_type_change', `Expected ${wrapper ?? 'an explicit valueType'}, received ${suppliedWrapper && suppliedWrapper !== wrapper ? `${suppliedWrapper} (${payload.kind} payload)` : payload.kind}.`, { ...details, expectedKind: wrapper ?? 'an explicit valueType for an untyped/empty value', receivedKind: payload.kind }, scalarRecovery(wrapper, category, value))
          }
          if (!quantity && input.kind !== 'typed' && input.kind !== 'omitted') input = { kind: 'typed', name: wrapper!, value: input }
          const key = `${found.propertySet}/${found.property ?? 0n}`
          const sharing = productsOf.get(key)
          if (sharing) { sharing.push(expressID); continue }
          const products = [expressID]
          productsOf.set(key, products)
          requests.push({ products, propertySet: found.propertySet, property: found.property ?? 0n, ...(found.property === undefined ? { createName: propName } : {}), value: input,
            scope: options.scope ?? 'only-this',
            ...(options.convert || expected === undefined ? (options.valueType === undefined ? {} : { valueType: options.valueType }) : {}),
            ...(options.ownerHistory === undefined ? {} : { ownerHistory: options.ownerHistory }) })
        } catch (error) { return editErrorContext(error, { requestIndex, productIndex: requestIndex, entityId: expressID, setName: psetName, propertyName: propName }) }
      }
      // Result objects and input-to-output mappings exist before the transaction.
      // Native fills these slots directly; no fallible post-commit name lookup.
      const byProduct = new Map(ids.map(expressID => [expressID, { expressID, propertySet: 0n, property: 0n }]))
      const result: IfcNamedEditResult = { revision: 0n, products: ids.map(id => byProduct.get(id)!) }
      const routes = requests.flatMap(request => request.products.map(id => byProduct.get(BigInt(id))!))
      try { result.revision = commitProperties(requests, options.randomBytes, options, routes) }
      catch (error) {
        if (error instanceof IfcError && error.requestIndex !== undefined) {
          const request = requests[error.requestIndex]
          if (request) {
            const product = request.products.find(id => BigInt(id) === error.entityId) ?? request.products[0]!
            const index = ids.indexOf(BigInt(product))
            error.requestIndex = index; error.productIndex = index
          }
        }
        throw error
      }
      return result
    },
  }
}
