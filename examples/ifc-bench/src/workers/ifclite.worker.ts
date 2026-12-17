/// <reference lib="webworker" />
import { StepExporter } from '@ifc-lite/export'
import { MutablePropertyView, StoreEditor } from '@ifc-lite/mutations'
import {
  EntityExtractor,
  IfcParser,
  getInheritanceChainAcrossSchemas,
  type IfcDataStore,
} from '@ifc-lite/parser'
import { runEngine } from '../bench/harness'
import {
  BENCH_PSET_PROPERTIES,
  BENCH_STEP_TIMESTAMP,
  PRODUCT_ROOT,
  extractStepFileSchema,
  measureQueryCycles,
  normalizeAttribute,
  normalizeOptionalAttribute,
  normalizePropertyScalar,
  normalizeType,
  type VerifiedPropertyEntry,
} from '../bench/workload'

/**
 * `@ifc-lite/parser` emits parse diagnostics to the console. That is real wall
 * time this benchmark should not charge it for, so its diagnostic sinks are
 * stubbed for the duration of the run.
 */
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

/** `IfcProduct` subtypes, resolved once per class rather than per instance. */
function isProductClass(type: string): boolean {
  return getInheritanceChainAcrossSchemas(type)
    .map(normalizeType)
    .includes(PRODUCT_ROOT)
}

function toExportSchema(schema: string): 'IFC2X3' | 'IFC4' | 'IFC4X3' {
  const normalized = normalizeType(schema)
  if (normalized.startsWith('IFC2X3')) return 'IFC2X3'
  if (normalized.startsWith('IFC4X3')) return 'IFC4X3'
  return 'IFC4'
}

runEngine('ifc-lite', async ({
  bytes,
  collector,
  queries,
  editProof,
  phase,
  markVerify,
}) => {
  const restore = silenceDiagnostics()
  let diagnosticsActive = true
  const releaseDiagnostics = () => {
    if (!diagnosticsActive) return
    diagnosticsActive = false
    restore()
  }

  try {
    const parser = await phase('init', () => new IfcParser())

    const store: IfcDataStore = await phase('parse', () =>
      // Keep the package's normal public path. Its scan worker runs while this
      // adapter worker awaits it, so it does not parallelize the parse.
      parser.parseColumnar(bytes),
    )

    await phase('extract', () => {
      const entities = store.entities
      for (const [type, expressIds] of store.entityIndex.byType) {
        if (!isProductClass(type)) continue
        for (const expressId of expressIds) {
          collector.add(
            expressId,
            normalizeType(entities.getTypeName(expressId)),
            normalizeAttribute(entities.getGlobalId(expressId)),
            normalizeAttribute(entities.getName(expressId)),
          )
        }
      }
    })

    const plan = collector.queryPlan()
    const schema = normalizeType(store.schemaVersion ?? '')
    const entityCount = store.entityCount
    const editPlan = collector.editPlan(entityCount, bytes)

    const runPointCycle = (capture: boolean) => {
      const entities = store.entities
      let checksum = 0
      for (const query of plan.points) {
        if (!store.entityIndex.byId.has(query.expressId)) {
          throw new Error(`ifc-lite could not resolve #${query.expressId}`)
        }
        const type = normalizeType(entities.getTypeName(query.expressId))
        const globalId = normalizeAttribute(
          entities.getGlobalId(query.expressId),
        )
        const name = normalizeAttribute(entities.getName(query.expressId))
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
        if (query.includeSubtypes) {
          throw new Error('ifc-lite adapter only implements the exact-class workload')
        }
        const matches = store.entityIndex.byType.get(query.type) ?? []
        for (const expressId of matches) {
          checksum = (checksum + expressId) >>> 0
        }
        typeMatches += matches.length
        if (capture) queries.addType(query, matches)
      }
      return {
        pointLookups: 0,
        typeQueries: plan.types.length,
        typeMatches,
        checksum,
      }
    }

    runPointCycle(true)
    runTypeCycle(true)
    const pointTotals = await phase('point', () =>
      measureQueryCycles(() => runPointCycle(false)),
    )
    const typeTotals = await phase('typeQuery', () =>
      measureQueryCycles(() => runTypeCycle(false)),
    )

    return {
      engineVersion: __IFC_LITE_VERSION__,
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
        'Parse builds the columnar entity table with GlobalId and Name already interned, so extract only reads it back.',
        'editPrepare times constructing MutablePropertyView + StoreEditor (which scans entity indexes for high-water IDs) and resolving OwnerHistory; edits accumulate in the JS overlay and StepExporter rewrites/emits STEP lines during save.',
        'Parser console diagnostics are silenced during the run so its own logging is not billed as parse time.',
      ],
      runWrite: async () => {
        try {
          const exportSchema = toExportSchema(schema)
          const sourceLookup = (id: number) =>
            store.entityIndex.byId.get(id) ?? store.deferredEntityIndex?.get(id)
          const sourceExtractor =
            store.source !== undefined ? new EntityExtractor(store.source) : null

          let mutationView!: MutablePropertyView
          let editor!: StoreEditor
          let ownerHistoryId: number | null = null

          await phase('editPrepare', () => {
            mutationView = new MutablePropertyView(store.properties, 'bench')
            editor = new StoreEditor(store, mutationView)
            if (editPlan.psetTargets.length > 0) {
              if (sourceExtractor !== null) {
                const targetRef = sourceLookup(editPlan.psetTargets[0])
                const targetEntity = targetRef
                  ? sourceExtractor.extractEntity(targetRef)
                  : null
                if (typeof targetEntity?.attributes[1] === 'number') {
                  ownerHistoryId = targetEntity.attributes[1]
                }
              }
              if (ownerHistoryId === null) {
                const ownerIds = store.entityIndex.byType.get('IFCOWNERHISTORY')
                if (ownerIds !== undefined && ownerIds.length > 0) {
                  let minOwner = ownerIds[0]
                  for (let i = 1; i < ownerIds.length; i += 1) {
                    if (ownerIds[i] < minOwner) minOwner = ownerIds[i]
                  }
                  ownerHistoryId = minOwner
                }
              }
            }
          })

          // Capture untouched product descriptions outside timers for verification.
          const productDescriptions = new Map<number, string | null>()
          if (sourceExtractor !== null) {
            for (const expressId of collector.productMap().keys()) {
              const ref = sourceLookup(expressId)
              const parsed = ref ? sourceExtractor.extractEntity(ref) : null
              productDescriptions.set(
                expressId,
                normalizeOptionalAttribute(parsed?.attributes[3]),
              )
            }
          }
          editProof.setBaseline({
            schema: extractStepFileSchema(bytes) || schema,
            entityCount,
            ownerHistoryId,
            productDescriptions,
          })

          let createdPsetId: number | undefined
          let createdRelId: number | undefined
          const ownerHistoryRef =
            ownerHistoryId === null ? null : `#${ownerHistoryId}`

          await phase('editRename', () => {
            for (const edit of editPlan.renames) {
              editor.setAttribute(edit.expressId, 'Name', edit.newName)
            }
          })

          await phase('editPset', () => {
            if (editPlan.psetTargets.length === 0) return
            const propRefs: string[] = []
            for (const prop of BENCH_PSET_PROPERTIES) {
              const propRef = editor.addEntity('IfcPropertySingleValue', [
                prop.name,
                null,
                { typed: { type: prop.ifcType, value: prop.value } },
                null,
              ])
              propRefs.push(`#${propRef.expressId}`)
            }
            const psetRef = editor.addEntity('IfcPropertySet', [
              editPlan.psetGuid,
              ownerHistoryRef,
              editPlan.psetName,
              null,
              propRefs,
            ])
            const relRef = editor.addEntity('IfcRelDefinesByProperties', [
              editPlan.relGuid,
              ownerHistoryRef,
              null,
              null,
              editPlan.psetTargets.map((id) => `#${id}`),
              `#${psetRef.expressId}`,
            ])
            createdPsetId = psetRef.expressId
            createdRelId = relRef.expressId
          })

          const savedBytes = await phase('save', () =>
            new StepExporter(store, mutationView).export({
              schema: exportSchema,
              applyMutations: true,
              timeStamp: BENCH_STEP_TIMESTAMP,
            }).content,
          )

          // Round-trip verify the saved STEP bytes outside the timers.
          markVerify()
          const verifyBuffer = savedBytes.buffer.slice(
            savedBytes.byteOffset,
            savedBytes.byteOffset + savedBytes.byteLength,
          )
          const verifyStore = await parser.parseColumnar(verifyBuffer)
          editProof.setSavedMeta(
            extractStepFileSchema(savedBytes),
            verifyStore.entityCount,
          )

          const verifyEntities = verifyStore.entities
          const verifyExtractor =
            verifyStore.source !== undefined
              ? new EntityExtractor(verifyStore.source)
              : null
          const lookupRef = (id: number) =>
            verifyStore.entityIndex.byId.get(id) ??
            verifyStore.deferredEntityIndex?.get(id)

          for (const [type, expressIds] of verifyStore.entityIndex.byType) {
            if (!isProductClass(type)) continue
            for (const expressId of expressIds) {
              let description: string | null = null
              if (verifyExtractor !== null) {
                const ref = lookupRef(expressId)
                const parsed = ref ? verifyExtractor.extractEntity(ref) : null
                description = normalizeOptionalAttribute(parsed?.attributes[3])
              }
              editProof.addProduct(
                expressId,
                normalizeType(verifyEntities.getTypeName(expressId)),
                normalizeAttribute(verifyEntities.getGlobalId(expressId)),
                normalizeAttribute(verifyEntities.getName(expressId)),
                description,
              )
            }
          }

          if (editPlan.psetTargets.length > 0 && verifyExtractor !== null) {
            const readPset = (
              psetId: number,
            ):
              | {
                  id: number
                  globalId: string
                  name: string
                  ownerHistoryId: number | null
                  props: VerifiedPropertyEntry[]
                }
              | undefined => {
              const ref = lookupRef(psetId)
              const parsed = ref ? verifyExtractor.extractEntity(ref) : null
              if (parsed === null || parsed.attributes[0] !== editPlan.psetGuid) {
                return undefined
              }
              const name = normalizeAttribute(parsed.attributes[2])
              const psetOwnerId =
                typeof parsed.attributes[1] === 'number'
                  ? parsed.attributes[1]
                  : null
              const props: VerifiedPropertyEntry[] = []
              const propIds = Array.isArray(parsed.attributes[4])
                ? (parsed.attributes[4] as unknown[])
                : []
              for (const rawId of propIds) {
                if (typeof rawId !== 'number') continue
                const propRef = lookupRef(rawId)
                const propEntity = propRef
                  ? verifyExtractor.extractEntity(propRef)
                  : null
                const propName = propEntity?.attributes[0]
                const nominal = propEntity?.attributes[2]
                if (
                  typeof propName === 'string' &&
                  Array.isArray(nominal) &&
                  nominal.length >= 2 &&
                  typeof nominal[0] === 'string'
                ) {
                  props.push({
                    name: propName,
                    ifcType: normalizeType(nominal[0]),
                    value: normalizePropertyScalar(nominal[0], nominal[1]),
                  })
                }
              }
              return {
                id: psetId,
                globalId: String(parsed.attributes[0]),
                name,
                ownerHistoryId: psetOwnerId,
                props,
              }
            }

            let foundPset =
              createdPsetId !== undefined ? readPset(createdPsetId) : undefined
            if (foundPset === undefined) {
              const psetIds =
                verifyStore.entityIndex.byType.get('IFCPROPERTYSET') ?? []
              for (let i = psetIds.length - 1; i >= 0; i -= 1) {
                foundPset = readPset(psetIds[i])
                if (foundPset !== undefined) break
              }
            }

            if (foundPset !== undefined) {
              const readRel = (
                relId: number,
              ):
                | {
                    expressId: number
                    globalId: string
                    ownerHistoryId: number | null
                    relatedIds: number[]
                  }
                | undefined => {
                const relRef = lookupRef(relId)
                const relEntity = relRef
                  ? verifyExtractor.extractEntity(relRef)
                  : null
                if (
                  relEntity === null ||
                  relEntity.attributes[0] !== editPlan.relGuid ||
                  relEntity.attributes[5] !== foundPset.id
                ) {
                  return undefined
                }
                const relOwnerId =
                  typeof relEntity.attributes[1] === 'number'
                    ? relEntity.attributes[1]
                    : null
                const relatedIds: number[] = []
                const rawTargets = relEntity.attributes[4]
                if (Array.isArray(rawTargets)) {
                  for (const target of rawTargets) {
                    if (typeof target === 'number') relatedIds.push(target)
                  }
                }
                return {
                  expressId: relId,
                  globalId: String(relEntity.attributes[0]),
                  ownerHistoryId: relOwnerId,
                  relatedIds,
                }
              }

              let foundRel =
                createdRelId !== undefined ? readRel(createdRelId) : undefined
              if (foundRel === undefined) {
                const relIds =
                  verifyStore.entityIndex.byType.get(
                    'IFCRELDEFINESBYPROPERTIES',
                  ) ?? []
                for (let i = relIds.length - 1; i >= 0; i -= 1) {
                  foundRel = readRel(relIds[i])
                  if (foundRel !== undefined) break
                }
              }

              if (foundRel !== undefined) {
                editProof.setPropertySet({
                  expressId: foundPset.id,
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

          editProof.verify(editPlan, collector)

          return {
            renamedProducts: editPlan.renames.length,
            psetTargets: editPlan.psetTargets.length,
            psetProperties:
              editPlan.psetTargets.length > 0 ? BENCH_PSET_PROPERTIES.length : 0,
            savedByteLength: savedBytes.byteLength,
          }
        } finally {
          releaseDiagnostics()
        }
      },
    }
  } catch (error) {
    releaseDiagnostics()
    throw error
  }
})
