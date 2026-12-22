import type { SealedMemory } from '../abi/memory-views.js'
import {
  readSemanticIndexDescriptor,
} from '../abi/raw-api.js'
import {
  SEMANTIC_EDGE_AGGREGATE_PARENT,
  SEMANTIC_EDGE_MATERIAL_ASSIGNMENT,
  SEMANTIC_EDGE_PROPERTY_DEFINITION,
  SEMANTIC_EDGE_QUANTITY_DEFINITION,
  SEMANTIC_EDGE_SPATIAL_CONTAINER,
  SEMANTIC_EDGE_TYPE_ASSIGNMENT
} from '../abi/constants.js'
import type {
  IfcSemanticEdgeKind,
  IfcSemanticEdgeRange,
  IfcSemanticRelationIndex,
} from './semantic-relation-index.types.js'

export type {
  IfcSemanticEdgeKind,
  IfcSemanticEdgeRange,
  IfcSemanticRelationIndex,
} from './semantic-relation-index.types.js'

const EDGE_KINDS = [
  'property-definition',
  'quantity-definition',
  'material-assignment',
  'type-assignment',
  'spatial-container',
  'aggregate-parent',
] as const satisfies readonly IfcSemanticEdgeKind[]

function edgeKindCode(kind: IfcSemanticEdgeKind): number {
  switch (kind) {
    case 'property-definition':
      return SEMANTIC_EDGE_PROPERTY_DEFINITION
    case 'quantity-definition':
      return SEMANTIC_EDGE_QUANTITY_DEFINITION
    case 'material-assignment':
      return SEMANTIC_EDGE_MATERIAL_ASSIGNMENT
    case 'type-assignment':
      return SEMANTIC_EDGE_TYPE_ASSIGNMENT
    case 'spatial-container':
      return SEMANTIC_EDGE_SPATIAL_CONTAINER
    case 'aggregate-parent':
      return SEMANTIC_EDGE_AGGREGATE_PARENT
  }
}

function lowerBound(
  values: Uint8Array,
  start: number,
  end: number,
  needle: number,
) {
  let low = start
  let high = end
  while (low < high) {
    const middle = low + Math.floor((high - low) / 2)
    if (values[middle]! < needle) low = middle + 1
    else high = middle
  }
  return low
}

/** Decode a semantic descriptor into borrowed public views. */
export function createSemanticRelationIndex(
  memory: SealedMemory,
  descriptorPtr: number,
  entityCount: number,
): IfcSemanticRelationIndex {
  const descriptor = readSemanticIndexDescriptor(
    memory.buffer,
    descriptorPtr,
    entityCount,
  )
  const subjectEntityIndices = memory.view(
    'u32',
    descriptor.subjectEntityIndices,
    'semanticIndex.subjectEntityIndices',
    descriptor.subjectCount,
  )
  const edgeOffsets = memory.view(
    'u32',
    descriptor.edgeOffsets,
    'semanticIndex.edgeOffsets',
    descriptor.subjectCount + 1,
  )
  const targetEntityIndices = memory.view(
    'u32',
    descriptor.targetEntityIndices,
    'semanticIndex.targetEntityIndices',
    descriptor.edgeCount,
  )
  const edgeKindCodes = memory.view(
    'u8',
    descriptor.edgeKinds,
    'semanticIndex.edgeKindCodes',
    descriptor.edgeCount,
  )

  const range = (start: number, end: number): IfcSemanticEdgeRange => {
    const targets = targetEntityIndices.subarray(start, end)
    const kinds = edgeKindCodes.subarray(start, end)
    const firstForKind = (kind: IfcSemanticEdgeKind) => {
      const code = edgeKindCode(kind)
      const first = lowerBound(edgeKindCodes, start, end, code)
      return first === end || edgeKindCodes[first] !== code ? -1 : first
    }
    const result: IfcSemanticEdgeRange = {
      count: end - start,
      targetEntityIndices: targets,
      edgeKindCodes: kinds,
      kindAt(index) {
        memory.assertUsable()
        if (!Number.isInteger(index) || index < 0 || index >= kinds.length) {
          return undefined
        }
        return EDGE_KINDS[kinds[index]!]
      },
      edgesOfKind(kind) {
        memory.assertUsable()
        const first = firstForKind(kind)
        if (first < 0) return undefined
        const after = lowerBound(
          edgeKindCodes,
          first,
          end,
          edgeKindCode(kind) + 1,
        )
        return range(first, after)
      },
      forEachTargetOfKind(kind, visit) {
        memory.assertUsable()
        const first = firstForKind(kind)
        if (first < 0) return
        const after = lowerBound(
          edgeKindCodes,
          first,
          end,
          edgeKindCode(kind) + 1,
        )
        for (let index = first; index < after; index += 1) {
          visit(targetEntityIndices[index]!)
        }
      },
    }
    return result
  }

  return {
    featureFlags: descriptor.featureFlags,
    subjectCount: descriptor.subjectCount,
    edgeCount: descriptor.edgeCount,
    skippedOmittedSubjectCount: descriptor.skippedOmittedSubjectCount,
    subjectEntityIndices,
    edgeOffsets,
    targetEntityIndices,
    edgeKindCodes,
    edgesForEntityIndex(entityIndex) {
      memory.assertUsable()
      if (
        !Number.isInteger(entityIndex) ||
        entityIndex < 0 ||
        entityIndex >= entityCount
      ) {
        return undefined
      }
      let low = 0
      let high = subjectEntityIndices.length
      while (low < high) {
        const middle = low + Math.floor((high - low) / 2)
        const subject = subjectEntityIndices[middle]!
        if (subject < entityIndex) low = middle + 1
        else high = middle
      }
      if (
        low === subjectEntityIndices.length ||
        subjectEntityIndices[low] !== entityIndex
      ) {
        return undefined
      }
      return range(edgeOffsets[low]!, edgeOffsets[low + 1]!)
    },
  }
}
