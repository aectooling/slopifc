/// <reference lib="webworker" />
import { createSlopIfc, type EditValue } from '@aectooling/slopifc-wasm'
import { runEngine } from '../bench/harness'
import {
  BENCH_PSET_PROPERTIES,
  PRODUCT_ATTRIBUTES,
  PRODUCT_ROOT,
  extractStepFileSchema,
  measureQueryCycles,
  normalizeAttribute,
  normalizeOptionalAttribute,
  normalizePropertyScalar,
  normalizeType,
  type BenchPropertySpec,
  type VerifiedPropertyEntry,
} from '../bench/workload'

function toSlopIfcPropertyValue(prop: BenchPropertySpec): EditValue {
  const typeName = prop.ifcType.toUpperCase()
  if (prop.ifcType === 'IfcInteger') {
    return {
      kind: 'typed',
      name: typeName,
      value: { kind: 'integer', value: BigInt(prop.value as number) },
    }
  }
  if (prop.ifcType === 'IfcLengthMeasure') {
    return {
      kind: 'typed',
      name: typeName,
      value: { kind: 'real64', value: prop.value as number },
    }
  }
  if (prop.ifcType === 'IfcBoolean') {
    return {
      kind: 'typed',
      name: typeName,
      value: { kind: 'boolean', value: prop.value as boolean },
    }
  }
  return {
    kind: 'typed',
    name: typeName,
    value: { kind: 'string', value: prop.value as string },
  }
}

runEngine('slopifc', async ({
  bytes,
  fileName,
  wasmUrl,
  collector,
  queries,
  editProof,
  phase,
  markVerify,
}) => {
  if (wasmUrl === undefined) {
    throw new Error('slopifc worker did not receive a WASM URL')
  }
  const runtime = await phase('init', () =>
    createSlopIfc({ wasmUrl: new URL(wasmUrl) }),
  )

  const model = await phase('parse', () =>
    runtime.open(bytes, { sourceName: fileName }),
  )

  try {
    const schema = normalizeType(model.getSchema())
    const entityCount = model.getEntityCount()

    await phase('extract', async () => {
      // slopifc projects the requested attributes for the requested class into
      // columnar tables in one WASM call; the loop below only decodes them.
      const result = await model.prepare({
        render: false,
        metadata: {
          entityTypes: [PRODUCT_ROOT],
          includeSubtypes: true,
          attributes: [...PRODUCT_ATTRIBUTES],
        },
      })
      const table = result.getMetadata()
      if (table === undefined) throw new Error('slopifc returned no metadata table')

      const globalIds = table.column('GlobalId')
      const names = table.column('Name')
      const entities = model.getEntities()
      const typeNames = new Map<number, string>()

      for (let row = 0; row < table.count; row += 1) {
        const entityIndex = table.entityIndices[row]
        const typeId = table.typeIDs[row]
        let type = typeNames.get(typeId)
        if (type === undefined) {
          // The public model API resolves a name through an entity. Do that once
          // per projected type instead of allocating an entity and crossing into
          // WASM for every product row.
          type = normalizeType(entities.at(entityIndex)?.getTypeName() ?? '')
          typeNames.set(typeId, type)
        }
        collector.add(
          Number(table.expressIDs[row]),
          type,
          globalIds?.kind === 'utf8' ? normalizeAttribute(globalIds.get(row)) : '',
          names?.kind === 'utf8' ? normalizeAttribute(names.get(row)) : '',
        )
      }
      // Pay for the lazy JS per-type row index inside timed startup, matching
      // ifc-lite building its entityIndex.byType map inside timed parse.
      entities.byType('IFCPROJECT').expressIDs()
    })

    const plan = collector.queryPlan()
    const editPlan = collector.editPlan(entityCount, bytes)
    const entities = model.getEntities()

    const runPointCycle = (capture: boolean) => {
      let checksum = 0
      for (const query of plan.points) {
        const entity = entities.get(query.expressId)
        if (entity === undefined) {
          throw new Error(`slopifc could not resolve #${query.expressId}`)
        }
        const type = normalizeType(entity.getTypeName())
        const globalId = normalizeAttribute(entity.getString('GlobalId'))
        const name = normalizeAttribute(entity.getString('Name'))
        checksum =
          (checksum + query.expressId + type.length + globalId.length + name.length) >>>
          0
        if (capture) {
          queries.addPoint(query.expressId, type, globalId, name)
        }
      }
      return {
        pointLookups: plan.points.length,
        typeQueries: 0,
        typeMatches: 0,
        checksum,
      }
    }

    const runTypeCycle = (capture: boolean) => {
      let checksum = 0
      let typeMatches = 0
      for (const query of plan.types) {
        const ids = entities
          .byType(query.type, { includeSubtypes: query.includeSubtypes })
          .expressIDs()
        const expressIds: number[] | undefined = capture ? [] : undefined
        for (let index = 0; index < ids.length; index += 1) {
          const expressId = Number(ids[index])
          expressIds?.push(expressId)
          checksum = (checksum + expressId) >>> 0
        }
        typeMatches += ids.length
        if (expressIds !== undefined) queries.addType(query, expressIds)
      }
      return {
        pointLookups: 0,
        typeQueries: plan.types.length,
        typeMatches,
        checksum,
      }
    }

    // One shared correctness pass also warms lazy getters and type-name caches.
    runPointCycle(true)
    runTypeCycle(true)
    const pointTotals = await phase('point', () =>
      measureQueryCycles(() => runPointCycle(false)),
    )
    const typeTotals = await phase('typeQuery', () =>
      measureQueryCycles(() => runTypeCycle(false)),
    )

    return {
      engineVersion: runtime.version,
      schema,
      totals: {
        entities: entityCount,
        products: collector.productCount,
        namedProducts: collector.namedCount,
      },
      queryTotals: {
        pointLookups: pointTotals.pointLookups,
        typeQueries: typeTotals.typeQueries,
        typeMatches: typeTotals.typeMatches,
      },
      notes: [
        'Exact-class selection uses slopifc’s public entities.byType(...).expressIDs(), backed by a lazy JS per-type row index built during timed extract and returning a fresh Uint32Array (or BigUint64Array when IDs exceed 2^32−1) per query.',
        'editPrepare times switching the sealed read model to editing in place (enterEditing(), no reparse; prepared metadata views are released) and resolving OwnerHistory; edit + save and the full post-query edit workflow are both reported.',
      ],
      runWrite: async () => {
        let ownerHistory: bigint | undefined
        let savedBytes: Uint8Array
        let createdPsetId: bigint | undefined

        try {
          await phase('editPrepare', async () => {
            model.enterEditing()
            if (editPlan.psetTargets.length > 0) {
              ownerHistory = model.getOwnerHistory(editPlan.psetTargets[0])
              if (ownerHistory === undefined) {
                let minOwner: bigint | undefined
                for (const candidate of model
                  .getEntities()
                  .byType('IFCOWNERHISTORY')) {
                  const id = candidate.getExpressID()
                  if (minOwner === undefined || id < minOwner) minOwner = id
                }
                ownerHistory = minOwner
              }
            }
          })

          // Capture untouched product descriptions outside timers for verification.
          const editEntities = model.getEntities()
          const productDescriptions = new Map<number, string | null>()
          for (const expressId of collector.productMap().keys()) {
            productDescriptions.set(
              expressId,
              normalizeOptionalAttribute(
                editEntities.get(expressId)?.getString('Description'),
              ),
            )
          }
          editProof.setBaseline({
            schema: extractStepFileSchema(bytes) || schema,
            entityCount,
            ownerHistoryId:
              ownerHistory === undefined ? null : Number(ownerHistory),
            productDescriptions,
          })

          await phase('editRename', () => {
            if (editPlan.renames.length === 0) return
            model.edit.commit(
              editPlan.renames.map((edit) => ({
                expressID: edit.expressId,
                attribute: 2,
                value: { kind: 'string' as const, value: edit.newName },
              })),
            )
          })

          await phase('editPset', () => {
            if (editPlan.psetTargets.length === 0) return
            createdPsetId = model.edit.addPropertySet({
              products: editPlan.psetTargets,
              name: editPlan.psetName,
              properties: BENCH_PSET_PROPERTIES.map((prop) => ({
                name: prop.name,
                value: toSlopIfcPropertyValue(prop),
              })),
              ...(ownerHistory === undefined ? {} : { ownerHistory }),
              randomBytes: editPlan.psetRandomBytes,
            })
          })

          savedBytes = await phase('save', () => model.edit.save())
          markVerify()
        } finally {
          model.close()
        }

        // Round-trip verify the saved STEP bytes outside the timers.
        const verifyModel = await runtime.open(savedBytes, {
          sourceName: `edited-${fileName}`,
        })
        let verifyPrepared:
          | Awaited<ReturnType<typeof verifyModel.prepare>>
          | undefined
        try {
          editProof.setSavedMeta(
            extractStepFileSchema(savedBytes),
            verifyModel.getEntityCount(),
          )
          verifyPrepared = await verifyModel.prepare({
            render: false,
            metadata: {
              entityTypes: [PRODUCT_ROOT],
              includeSubtypes: true,
              attributes: ['GlobalId', 'Name', 'Description'],
            },
          })
          const table = verifyPrepared.getMetadata()
          if (table === undefined) {
            throw new Error('slopifc verification returned no metadata table')
          }
          const globalIds = table.column('GlobalId')
          const names = table.column('Name')
          const descriptions = table.column('Description')
          const verifyEntities = verifyModel.getEntities()
          const typeNames = new Map<number, string>()
          for (let row = 0; row < table.count; row += 1) {
            const entityIndex = table.entityIndices[row]
            const typeId = table.typeIDs[row]
            let type = typeNames.get(typeId)
            if (type === undefined) {
              type = normalizeType(
                verifyEntities.at(entityIndex)?.getTypeName() ?? '',
              )
              typeNames.set(typeId, type)
            }
            editProof.addProduct(
              Number(table.expressIDs[row]),
              type,
              globalIds?.kind === 'utf8'
                ? normalizeAttribute(globalIds.get(row))
                : '',
              names?.kind === 'utf8' ? normalizeAttribute(names.get(row)) : '',
              descriptions?.kind === 'utf8'
                ? normalizeOptionalAttribute(descriptions.get(row))
                : null,
            )
          }

          if (editPlan.psetTargets.length > 0) {
            const readPset = (
              pset: ReturnType<typeof verifyEntities.get>,
            ):
              | {
                  id: bigint
                  globalId: string
                  name: string
                  ownerHistoryId: number | null
                  props: VerifiedPropertyEntry[]
                }
              | undefined => {
              if (
                pset === undefined ||
                normalizeType(pset.getTypeName()) !== 'IFCPROPERTYSET'
              ) {
                return undefined
              }
              const globalId = normalizeAttribute(pset.getString('GlobalId'))
              if (globalId !== editPlan.psetGuid) return undefined
              const name = normalizeAttribute(pset.getString('Name'))
              const ownerVal = pset.get(1)
              const ownerHistoryId =
                ownerVal.kind === 'ref' ? Number(ownerVal.expressID) : null
              const props: VerifiedPropertyEntry[] = []
              const list = pset.get(4)
              if (list.kind === 'list') {
                for (const item of list.values) {
                  if (item.kind !== 'ref') continue
                  const prop = verifyEntities.get(item.expressID)
                  const propName = prop?.getString('Name')
                  const nominal = prop?.get('NominalValue')
                  if (
                    propName !== undefined &&
                    nominal !== undefined &&
                    nominal.kind === 'typed'
                  ) {
                    const inner = nominal.values[0]
                    const rawValue =
                      inner !== undefined && 'value' in inner ? inner.value : ''
                    props.push({
                      name: propName,
                      ifcType: normalizeType(nominal.typeName),
                      value: normalizePropertyScalar(nominal.typeName, rawValue),
                    })
                  }
                }
              }
              return {
                id: pset.getExpressID(),
                globalId,
                name,
                ownerHistoryId,
                props,
              }
            }

            let foundPset =
              createdPsetId !== undefined
                ? readPset(verifyEntities.get(createdPsetId))
                : undefined
            if (foundPset === undefined) {
              for (const pset of verifyEntities.byType('IFCPROPERTYSET')) {
                foundPset = readPset(pset)
                if (foundPset !== undefined) break
              }
            }

            if (foundPset !== undefined) {
              const readRel = (
                rel: ReturnType<typeof verifyEntities.get>,
              ):
                | {
                    expressId: number
                    globalId: string
                    ownerHistoryId: number | null
                    relatedIds: number[]
                  }
                | undefined => {
                if (
                  rel === undefined ||
                  normalizeType(rel.getTypeName()) !==
                    'IFCRELDEFINESBYPROPERTIES'
                ) {
                  return undefined
                }
                const globalId = normalizeAttribute(rel.getString('GlobalId'))
                if (globalId !== editPlan.relGuid) return undefined
                const relating = rel.get(5)
                if (
                  relating.kind !== 'ref' ||
                  relating.expressID !== foundPset.id
                ) {
                  return undefined
                }
                const ownerVal = rel.get(1)
                const relOwnerHistoryId =
                  ownerVal.kind === 'ref' ? Number(ownerVal.expressID) : null
                const relatedIds: number[] = []
                const related = rel.get(4)
                if (related.kind === 'list') {
                  for (const item of related.values) {
                    if (item.kind === 'ref') {
                      relatedIds.push(Number(item.expressID))
                    }
                  }
                }
                return {
                  expressId: Number(rel.getExpressID()),
                  globalId,
                  ownerHistoryId: relOwnerHistoryId,
                  relatedIds,
                }
              }

              let foundRel = readRel(verifyEntities.get(foundPset.id + 1n))
              if (foundRel === undefined) {
                for (const rel of verifyEntities.byType(
                  'IFCRELDEFINESBYPROPERTIES',
                )) {
                  foundRel = readRel(rel)
                  if (foundRel !== undefined) break
                }
              }

              if (foundRel !== undefined) {
                editProof.setPropertySet({
                  expressId: Number(foundPset.id),
                  globalId: foundPset.globalId,
                  name: foundPset.name,
                  ownerHistoryId: foundPset.ownerHistoryId,
                  properties: foundPset.props,
                  relExpressId: foundRel.expressId,
                  relGlobalId: foundRel.globalId,
                  relOwnerHistoryId: foundRel.ownerHistoryId,
                  relatedIds: foundRel.relatedIds,
                })
              }
            }
          }
        } finally {
          if (verifyPrepared !== undefined) {
            verifyPrepared.dispose()
          } else {
            verifyModel.close()
          }
        }

        editProof.verify(editPlan, collector)

        return {
          renamedProducts: editPlan.renames.length,
          psetTargets: editPlan.psetTargets.length,
          psetProperties:
            editPlan.psetTargets.length > 0 ? BENCH_PSET_PROPERTIES.length : 0,
          savedByteLength: savedBytes.byteLength,
        }
      },
    }
  } catch (error) {
    model.close()
    throw error
  }
})
