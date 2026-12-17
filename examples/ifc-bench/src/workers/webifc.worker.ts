/// <reference lib="webworker" />
import {
  IFCBOOLEAN,
  IFCIDENTIFIER,
  IFCINTEGER,
  IFCLABEL,
  IFCLENGTHMEASURE,
  IFCOWNERHISTORY,
  IFCPRODUCT,
  IFCPROPERTYSET,
  IFCPROPERTYSINGLEVALUE,
  IFCRELDEFINESBYPROPERTIES,
  IFCTEXT,
  INTEGER,
  IfcAPI,
  LABEL,
  REAL,
  REF,
  STRING,
} from 'web-ifc'
import { runEngine } from '../bench/harness'
import {
  BENCH_PSET_PROPERTIES,
  extractStepFileSchema,
  measureQueryCycles,
  normalizeAttribute,
  normalizeOptionalAttribute,
  normalizePropertyScalar,
  normalizeType,
  type BenchPropertyIfcType,
  type VerifiedPropertyEntry,
} from '../bench/workload'

/** Embind Vector handles expose `.delete()` at runtime outside the `.d.ts`. */
function disposeVector(vector: unknown): void {
  const handle = vector as { delete?: () => void } | null | undefined
  handle?.delete?.()
}

/**
 * Normalize raw STEP arguments returned by `GetRawLineData` before passing
 * them back to `WriteRawLineData`. In `web-ifc@0.0.77`, `GetRawLineData`
 * returns `REAL`/`INTEGER` tokens with string `value` and no numeric
 * `internalValue`, and `LABEL` tokens with `typecode` instead of `label` +
 * `valueType`; passing those straight to `web-ifc.wasm`'s `WriteLine` fails
 * Embind's `double`/`std::string` conversions (or emits `nan`).
 */
function normalizeRawArg(api: IfcAPI, modelId: number, arg: unknown): unknown {
  if (arg === null || arg === undefined) return arg
  if (Array.isArray(arg)) {
    return arg.map((item) => normalizeRawArg(api, modelId, item))
  }
  if (typeof arg === 'object') {
    const token = arg as {
      type?: number
      typecode?: number
      value?: unknown
    }
    if (token.type === REAL) {
      const n = Number(token.value)
      return { type: REAL, value: n, internalValue: n }
    }
    if (token.type === INTEGER) {
      const n = Number(token.value)
      return { type: INTEGER, value: n, internalValue: n }
    }
    if (token.type === LABEL && typeof token.typecode === 'number') {
      const typed = api.CreateIfcType(modelId, token.typecode, token.value) as {
        type: number
        name: string
        value: unknown
      }
      if (typed.type === REAL) {
        const n = Number(typed.value)
        return {
          type: LABEL,
          label: typed.name,
          valueType: REAL,
          value: n,
          internalValue: n,
        }
      }
      if (typed.type === INTEGER) {
        const n = Number(typed.value)
        return {
          type: LABEL,
          label: typed.name,
          valueType: INTEGER,
          value: n,
          internalValue: n,
        }
      }
      return {
        type: LABEL,
        label: typed.name,
        valueType: typed.type,
        value: Array.isArray(typed.value)
          ? typed.value.map((item) => normalizeRawArg(api, modelId, item))
          : typed.value,
      }
    }
  }
  return arg
}

/** web-ifc wraps every attribute as `{ type, value }`. */
function attribute(line: Record<string, unknown>, name: string): string {
  const slot = line[name] as { value?: unknown } | null | undefined
  return normalizeAttribute(slot?.value)
}

function optionalAttribute(
  line: Record<string, unknown>,
  name: string,
): string | null {
  const slot = line[name] as { value?: unknown } | null | undefined
  if (slot === null || slot === undefined) return null
  return normalizeOptionalAttribute(slot.value)
}

function webIfcPropertyTypeCode(ifcType: BenchPropertyIfcType): number {
  switch (ifcType) {
    case 'IfcLabel':
      return IFCLABEL
    case 'IfcInteger':
      return IFCINTEGER
    case 'IfcLengthMeasure':
      return IFCLENGTHMEASURE
    case 'IfcBoolean':
      return IFCBOOLEAN
    case 'IfcText':
      return IFCTEXT
  }
}

/**
 * `GetNameFromTypeCode` crosses into WASM on every call, and a model has a
 * couple of dozen product classes spread over thousands of products. Resolve
 * each type code once instead of once per instance.
 */
function typeNamer(api: IfcAPI): (code: number) => string {
  const names = new Map<number, string>()
  return (code) => {
    const cached = names.get(code)
    if (cached !== undefined) return cached
    const name = normalizeType(api.GetNameFromTypeCode(code))
    names.set(code, name)
    return name
  }
}

runEngine('web-ifc', async ({
  bytes,
  wasmUrl,
  collector,
  queries,
  editProof,
  phase,
  markVerify,
}) => {
  if (wasmUrl === undefined) {
    throw new Error('web-ifc worker did not receive a WASM URL')
  }
  const api = await phase('init', async () => {
    const instance = new IfcAPI()
    // Keep the same single-active-compute-thread budget as the other adapters.
    await instance.Init(
      (path) => (path.endsWith('.wasm') ? wasmUrl : new URL(path, wasmUrl).href),
      true,
    )
    return instance
  })

  const modelId = await phase('parse', () =>
    api.OpenModel(new Uint8Array(bytes)),
  )
  let sourceModelOpen = true
  const closeSourceModel = () => {
    if (!sourceModelOpen) return
    sourceModelOpen = false
    api.CloseModel(modelId)
  }

  try {
    const nameOfType = typeNamer(api)
    let extractedLines: Record<string, unknown>[] = []

    await phase('extract', () => {
      const ids = api.GetLineIDsWithType(modelId, IFCPRODUCT, true)
      const expressIds: number[] = new Array(ids.size())
      try {
        for (let i = 0; i < expressIds.length; i += 1) expressIds[i] = ids.get(i)
      } finally {
        disposeVector(ids)
      }

      // `GetLines` takes the whole id array and crosses into WASM once, where
      // per-instance `GetLine` is just `GetLines(id, [one])[0]`. Materializing
      // the full product set in one call is also what the other two engines do,
      // so this is the comparable shape as well as the faster one.
      extractedLines = api.GetLines(modelId, expressIds) as Record<
        string,
        unknown
      >[]
      for (const line of extractedLines) {
        // Each line carries its own id and type code, so neither needs a second
        // crossing. Read the id off the line rather than zipping against
        // `expressIds`: `GetLines` drops entries it cannot construct.
        collector.add(
          line.expressID as number,
          nameOfType(line.type as number),
          attribute(line, 'GlobalId'),
          attribute(line, 'Name'),
        )
      }
    })

    const plan = collector.queryPlan()
    // Type names are fixed plan data. Resolve their WASM-backed codes once rather
    // than adding string marshalling to every measured cycle.
    const typePlan = plan.types.map((query) => ({
      query,
      code: api.GetTypeCodeFromName(query.type),
    }))

    const runPointCycle = (capture: boolean) => {
      let checksum = 0
      for (const query of plan.points) {
        const line = api.GetLine(modelId, query.expressId) as
          | Record<string, unknown>
          | undefined
        if (line === undefined) {
          throw new Error(`web-ifc could not resolve #${query.expressId}`)
        }
        const type = nameOfType(line.type as number)
        const globalId = attribute(line, 'GlobalId')
        const name = attribute(line, 'Name')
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
      for (const { query, code } of typePlan) {
        const matches = api.GetLineIDsWithType(
          modelId,
          code,
          query.includeSubtypes,
        )
        let matchCount = 0
        let expressIds: number[] | undefined
        try {
          matchCount = matches.size()
          expressIds = capture ? new Array(matchCount) : undefined
          for (let index = 0; index < matchCount; index += 1) {
            const expressId = matches.get(index)
            if (expressIds !== undefined) expressIds[index] = expressId
            checksum = (checksum + expressId) >>> 0
          }
        } finally {
          disposeVector(matches)
        }
        typeMatches += matchCount
        if (expressIds !== undefined) queries.addType(query, expressIds)
      }
      return {
        pointLookups: 0,
        typeQueries: typePlan.length,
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

    // Capture source totals before mutating the model.
    const allLines = api.GetAllLines(modelId)
    let entityCount = 0
    try {
      entityCount = allLines.size()
    } finally {
      disposeVector(allLines)
    }
    const schema = normalizeType(api.GetModelSchema(modelId) ?? '')
    const editPlan = collector.editPlan(entityCount, bytes)

    return {
      engineVersion: __WEB_IFC_VERSION__,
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
        'Extract uses the bulk GetLines(modelID, expressIDs) path, so the whole product set costs one WASM crossing rather than one per instance.',
        'editPrepare resolves OwnerHistory and high-water Express ID on the already-open model. Attribute renames use GetRawLineData/WriteRawLineData (normalizing REAL/INTEGER/LABEL tokens for web-ifc.wasm); property values use CreateIfcEntity/WriteLine to preserve SELECT wrappers, and save calls SaveModel.',
      ],
      runWrite: async () => {
        let ownerHistoryId: number | null = null
        let nextId = 0
        let createdPsetId: number | undefined
        let createdRelId: number | undefined
        let savedBytes: Uint8Array

        try {
          await phase('editPrepare', () => {
            if (editPlan.psetTargets.length > 0) {
              const firstRaw = api.GetRawLineData(
                modelId,
                editPlan.psetTargets[0],
              )
              const slot1 = firstRaw?.arguments?.[1] as
                | { type?: number; value?: number }
                | null
                | undefined
              if (
                slot1 != null &&
                slot1.type === REF &&
                typeof slot1.value === 'number'
              ) {
                ownerHistoryId = slot1.value
              } else {
                const owners = api.GetLineIDsWithType(
                  modelId,
                  IFCOWNERHISTORY,
                  false,
                )
                try {
                  for (let i = 0; i < owners.size(); i += 1) {
                    const candidate = owners.get(i)
                    if (
                      ownerHistoryId === null ||
                      candidate < ownerHistoryId
                    ) {
                      ownerHistoryId = candidate
                    }
                  }
                } finally {
                  disposeVector(owners)
                }
              }
            }
            nextId = api.GetMaxExpressID(modelId) + 1
          })

          // Capture untouched product descriptions outside timers for verification.
          const productDescriptions = new Map<number, string | null>()
          for (const line of extractedLines) {
            productDescriptions.set(
              line.expressID as number,
              optionalAttribute(line, 'Description'),
            )
          }
          extractedLines = []
          editProof.setBaseline({
            schema: extractStepFileSchema(bytes) || schema,
            entityCount,
            ownerHistoryId,
            productDescriptions,
          })

          await phase('editRename', () => {
            for (const edit of editPlan.renames) {
              const line = api.GetRawLineData(modelId, edit.expressId)
              line.arguments = line.arguments.map((arg: unknown) =>
                normalizeRawArg(api, modelId, arg),
              )
              line.arguments[2] = { type: STRING, value: edit.newName }
              api.WriteRawLineData(modelId, line)
            }
          })

          await phase('editPset', () => {
            if (editPlan.psetTargets.length === 0) return
            const ownerArg =
              ownerHistoryId === null
                ? null
                : { type: REF, value: ownerHistoryId }
            const propIds: number[] = []
            for (const prop of BENCH_PSET_PROPERTIES) {
              const entity = api.CreateIfcEntity(
                modelId,
                IFCPROPERTYSINGLEVALUE,
                api.CreateIfcType(modelId, IFCIDENTIFIER, prop.name),
                null,
                api.CreateIfcType(
                  modelId,
                  webIfcPropertyTypeCode(prop.ifcType),
                  prop.value,
                ),
                null,
              )
              entity.expressID = nextId++
              api.WriteLine(modelId, entity)
              propIds.push(entity.expressID)
            }
            const psetId = nextId++
            api.WriteRawLineData(modelId, {
              ID: psetId,
              type: IFCPROPERTYSET,
              arguments: [
                { type: STRING, value: editPlan.psetGuid },
                ownerArg,
                { type: STRING, value: editPlan.psetName },
                null,
                propIds.map((id) => ({ type: REF, value: id })),
              ],
            })
            const relId = nextId++
            api.WriteRawLineData(modelId, {
              ID: relId,
              type: IFCRELDEFINESBYPROPERTIES,
              arguments: [
                { type: STRING, value: editPlan.relGuid },
                ownerArg,
                null,
                null,
                editPlan.psetTargets.map((id) => ({ type: REF, value: id })),
                { type: REF, value: psetId },
              ],
            })
            createdPsetId = psetId
            createdRelId = relId
          })

          savedBytes = await phase('save', () => api.SaveModel(modelId))
          markVerify()
        } finally {
          closeSourceModel()
        }

        // Round-trip verify the saved STEP bytes outside the timers.
        const verifyModelId = api.OpenModel(savedBytes)
        try {
          const verifyAll = api.GetAllLines(verifyModelId)
          let savedEntityCount = 0
          try {
            savedEntityCount = verifyAll.size()
          } finally {
            disposeVector(verifyAll)
          }
          editProof.setSavedMeta(
            extractStepFileSchema(savedBytes),
            savedEntityCount,
          )

          const ids = api.GetLineIDsWithType(verifyModelId, IFCPRODUCT, true)
          const expressIds: number[] = new Array(ids.size())
          try {
            for (let i = 0; i < expressIds.length; i += 1) {
              expressIds[i] = ids.get(i)
            }
          } finally {
            disposeVector(ids)
          }
          const lines = api.GetLines(verifyModelId, expressIds) as Record<
            string,
            unknown
          >[]
          for (const line of lines) {
            editProof.addProduct(
              line.expressID as number,
              nameOfType(line.type as number),
              attribute(line, 'GlobalId'),
              attribute(line, 'Name'),
              optionalAttribute(line, 'Description'),
            )
          }

          if (editPlan.psetTargets.length > 0) {
            type PsetLine = {
              GlobalId?: { value?: unknown }
              OwnerHistory?: { value?: number } | null
              Name?: { value?: unknown }
              HasProperties?: { value?: number }[]
            }
            type RelLine = {
              GlobalId?: { value?: unknown }
              OwnerHistory?: { value?: number } | null
              RelatingPropertyDefinition?: { value?: number }
              RelatedObjects?: { value?: number }[]
            }

            const readPset = (
              candidateId: number,
            ):
              | {
                  id: number
                  globalId: string
                  name: string
                  ownerHistoryId: number | null
                  props: VerifiedPropertyEntry[]
                }
              | undefined => {
              const psetLine = api.GetLine(verifyModelId, candidateId) as
                | PsetLine
                | undefined
              const globalId = normalizeAttribute(psetLine?.GlobalId?.value)
              if (globalId !== editPlan.psetGuid) return undefined
              const name = normalizeAttribute(psetLine?.Name?.value)
              const psetOwnerId =
                typeof psetLine?.OwnerHistory?.value === 'number'
                  ? psetLine.OwnerHistory.value
                  : null
              const props: VerifiedPropertyEntry[] = []
              for (const propRef of psetLine?.HasProperties ?? []) {
                if (typeof propRef.value !== 'number') continue
                const propLine = api.GetLine(verifyModelId, propRef.value) as
                  | {
                      Name?: { value?: unknown }
                      NominalValue?: { name?: unknown; value?: unknown }
                    }
                  | undefined
                const propName = propLine?.Name?.value
                const nominal = propLine?.NominalValue
                if (
                  typeof propName === 'string' &&
                  nominal !== undefined &&
                  typeof nominal.name === 'string'
                ) {
                  props.push({
                    name: propName,
                    ifcType: normalizeType(nominal.name),
                    value: normalizePropertyScalar(nominal.name, nominal.value),
                  })
                }
              }
              return {
                id: candidateId,
                globalId,
                name,
                ownerHistoryId: psetOwnerId,
                props,
              }
            }

            let foundPset =
              createdPsetId !== undefined ? readPset(createdPsetId) : undefined
            if (foundPset === undefined) {
              const psetIds = api.GetLineIDsWithType(
                verifyModelId,
                IFCPROPERTYSET,
                false,
              )
              try {
                for (let i = psetIds.size() - 1; i >= 0; i -= 1) {
                  foundPset = readPset(psetIds.get(i))
                  if (foundPset !== undefined) break
                }
              } finally {
                disposeVector(psetIds)
              }
            }

            if (foundPset !== undefined) {
              const readRel = (
                candidateId: number,
              ):
                | {
                    expressId: number
                    globalId: string
                    ownerHistoryId: number | null
                    relatedIds: number[]
                  }
                | undefined => {
                const relLine = api.GetLine(verifyModelId, candidateId) as
                  | RelLine
                  | undefined
                const globalId = normalizeAttribute(relLine?.GlobalId?.value)
                if (
                  globalId !== editPlan.relGuid ||
                  relLine?.RelatingPropertyDefinition?.value !== foundPset.id
                ) {
                  return undefined
                }
                const relOwnerId =
                  typeof relLine?.OwnerHistory?.value === 'number'
                    ? relLine.OwnerHistory.value
                    : null
                const relatedIds: number[] = []
                for (const obj of relLine?.RelatedObjects ?? []) {
                  if (typeof obj.value === 'number') relatedIds.push(obj.value)
                }
                return {
                  expressId: candidateId,
                  globalId,
                  ownerHistoryId: relOwnerId,
                  relatedIds,
                }
              }

              let foundRel =
                createdRelId !== undefined ? readRel(createdRelId) : undefined
              if (foundRel === undefined) {
                const relIds = api.GetLineIDsWithType(
                  verifyModelId,
                  IFCRELDEFINESBYPROPERTIES,
                  false,
                )
                try {
                  for (let i = relIds.size() - 1; i >= 0; i -= 1) {
                    foundRel = readRel(relIds.get(i))
                    if (foundRel !== undefined) break
                  }
                } finally {
                  disposeVector(relIds)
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
        } finally {
          api.CloseModel(verifyModelId)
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
    closeSourceModel()
    throw error
  }
})
