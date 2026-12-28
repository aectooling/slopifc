import { namedEditError } from '../errors.js'
import type { EditSchema } from './edit-schema.js'
import type { IfcEntityStore } from './entities.types.js'
import type { IfcValue } from './values.types.js'

type Rename = { name: string | undefined; requestIndex: number; productIndex: number }
type Names = Map<string, bigint>

function refs(value: IfcValue): bigint[] {
  if (value.kind === 'ref') return [value.expressID]
  return value.kind === 'list' || value.kind === 'typed' ? value.values.flatMap(refs) : []
}

function isSet(type: string) {
  return type === 'IFCPROPERTYSET' || type === 'IFCELEMENTQUANTITY'
}

/** Named attributes are scalar, so membership is fixed throughout this batch. */
export class PropertyRenames {
  private readonly targets = new Map<bigint, Rename>()
  private members = false
  private sets = false

  add(table: EditSchema, type: string, id: bigint, edit: Rename) {
    if (isSet(type)) this.sets = true
    else {
      while (type && type !== 'IFCPROPERTY' && type !== 'IFCPHYSICALQUANTITY') type = table.entities[type]?.[0] ?? ''
      if (!type) return
      this.members = true
    }
    this.targets.set(id, edit)
  }

  validate(entities: IfcEntityStore) {
    if (!this.targets.size) return
    const cache = new Map<bigint, string | undefined>()
    const check = (names: Names, id: bigint, set: boolean) => {
      if (!names.size) return
      if (!cache.has(id)) {
        const entity = entities.get(id)
        const name = this.targets.has(id) ? this.targets.get(id)?.name
          : entity && (!set || isSet(entity.getTypeName().toUpperCase())) ? entity.getString('Name') : undefined
        cache.set(id, name)
      }
      const name = cache.get(id)
      if (name === undefined) return
      const target = names.get(name)
      if (target === undefined || target === id) return
      const { requestIndex, productIndex } = this.targets.get(target)!
      namedEditError(set ? 'duplicate_set_name' : 'duplicate_property',
        `Name '${name}' is already used by #${id}.`,
        { entityId: target, attributeName: 'Name', requestIndex, productIndex }, 'Choose a unique name within this owner.')
    }
    if (this.members) {
      for (const [type, attr] of [['IfcPropertySet', 'HasProperties'], ['IfcComplexProperty', 'HasProperties'],
        ['IfcElementQuantity', 'Quantities'], ['IfcPhysicalComplexQuantity', 'HasQuantities']] as const) {
        for (const holder of entities.byType(type)) {
          const ids = refs(holder.get(attr))
          const names: Names = new Map()
          for (const id of ids) {
            const name = this.targets.get(id)?.name
            if (name !== undefined) names.set(name, id)
          }
          for (const id of ids) check(names, id, false)
        }
      }
    }
    if (!this.sets) return
    // Keep direct type ownership separate from occurrence overrides. Two
    // passes catch siblings on earlier relationships without indexing all sets.
    const owners = new Map<bigint, Names>()
    for (const collect of [true, false]) {
      const visit = (ids: bigint[], sets: bigint[]) => {
        for (const set of sets) {
          const name = this.targets.get(set)?.name
          if (collect && name === undefined) continue
          for (const owner of ids) {
            let names = owners.get(owner)
            if (collect) {
              if (!names) owners.set(owner, names = new Map())
              names.set(name!, set)
            } else if (names) check(names, set, true)
          }
        }
      }
      for (const rel of entities.byType('IfcRelDefinesByProperties', { includeSubtypes: true })) {
        visit(refs(rel.get('RelatedObjects')), refs(rel.get('RelatingPropertyDefinition')))
      }
      for (const type of entities.byType('IfcTypeObject', { includeSubtypes: true })) {
        visit([type.getExpressID()], refs(type.get('HasPropertySets')))
      }
      if (!owners.size) break
    }
  }
}
