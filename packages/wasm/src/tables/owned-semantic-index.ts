import { profileSync, profileBytes } from '../diagnostics/edit-profile.js'
import { SealedMemory } from '../abi/memory-views.js'
import { createSemanticRelationIndex } from './semantic-relation-index.js'
import { SLOPIFC_WASM_ABI_VERSION } from '../abi/constants.js'
import type { IfcSemanticRelationIndex } from './semantic-relation-index.types.js'

/** Copy the four columns, then run the same descriptor validation as borrowed views. */
export function ownSemanticIndex(index: IfcSemanticRelationIndex, slotHighWater: number) {
  return profileSync('semantic.copyValidate', () => ownSemanticIndexInner(index, slotHighWater))
}
function ownSemanticIndexInner(index: IfcSemanticRelationIndex, slotHighWater: number) {
  const columns = [index.subjectEntityIndices, index.edgeOffsets, index.targetEntityIndices, index.edgeKindCodes]
  const byteLength = columns.reduce((sum, column) => sum + column.byteLength, 0)
  profileBytes('semantic.columns', byteLength)
  const buffer = new ArrayBuffer(64 + byteLength)
  const view = new DataView(buffer)
  // Descriptor version, features and counts (see SemanticIndexDescriptor).
  view.setUint32(8, SLOPIFC_WASM_ABI_VERSION, true)
  view.setUint32(12, 56, true)
  view.setUint32(16, index.featureFlags, true)
  view.setUint32(20, index.subjectCount, true)
  view.setUint32(24, index.edgeCount, true)
  view.setUint32(28, index.skippedOmittedSubjectCount, true)
  let offset = 64
  columns.forEach((column, i) => {
    view.setUint32(32 + i * 8, column.length === 0 ? 0 : offset, true)
    view.setUint32(36 + i * 8, column.length, true)
    new Uint8Array(buffer, offset, column.byteLength).set(new Uint8Array(column.buffer, column.byteOffset, column.byteLength))
    offset += column.byteLength
  })
  const memory = new SealedMemory(buffer)
  return { index: createSemanticRelationIndex(memory, 8, slotHighWater), revoke: () => memory.detach(), byteLength }
}
