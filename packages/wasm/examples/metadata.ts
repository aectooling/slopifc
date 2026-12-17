/**
 * Compile-only example: metadata access.
 *
 * This file is type-checked, never executed. It exists so the public API is
 * proved usable — and stays usable — from consumer-shaped code.
 */
import {
  UNRESOLVED_ENTITY_INDEX,
  createSlopIfc,
  type IfcEntity,
} from '../src/index.js'

export async function listWallNames(file: File): Promise<string[]> {
  const runtime = await createSlopIfc()
  const model = await runtime.open(file, { sourceName: file.name })

  using prepared = await model.prepare({
    render: false,
    metadata: {
      entityTypes: ['IFCPRODUCT'],
      includeSubtypes: true,
      attributes: ['GlobalId', 'Name', 'ObjectType'],
    },
  })

  const table = prepared.getMetadata()
  if (table === undefined) return []

  const names = table.column('Name')
  if (names?.kind !== 'utf8') return []

  const out: string[] = []
  for (let row = 0; row < table.count; row += 1) {
    const name = names.get(row)
    if (name !== undefined) out.push(name)
  }
  return out
}

/** Lazy, per-entity access: nothing is materialised until it is asked for. */
export async function describeEntity(
  file: File,
  expressID: bigint,
): Promise<string | undefined> {
  const runtime = await createSlopIfc()
  using model = await runtime.open(file)

  const entity: IfcEntity | undefined = model.getEntities().get(expressID)
  if (entity === undefined) return undefined

  const owner = entity.getRef('OwnerHistory')
  return [
    entity.getTypeName(),
    entity.getString('Name') ?? '<unnamed>',
    `#${entity.getExpressID()}`,
    owner === undefined ? 'no owner' : `owner #${owner.getExpressID()}`,
  ].join(' ')
}

/** Bulk filtering runs over columns, without a JavaScript object per row. */
export function countResolvedRefs(
  column: { kind: string },
  entityIndices: Uint32Array,
): number {
  if (column.kind !== 'ref') return 0
  let resolved = 0
  for (const index of entityIndices) {
    if (index !== UNRESOLVED_ENTITY_INDEX) resolved += 1
  }
  return resolved
}
