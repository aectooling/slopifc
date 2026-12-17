export const SECTION_SEGMENT_LIMIT = 2_000_000

export type SectionGeometryPayload = {
  vertexChunk: number
  indexChunk: number
  positionCount: number
  positionOffset: number
  positionStride: number
  indexOffset: number
  indexCount: number
}

/** Transfer each shared geometry chunk exactly once during worker init. */
export type SectionCacheChunksMessage = {
  type: 'cacheChunks'
  vertexChunks: Float32Array<ArrayBuffer>[]
  indexChunks: Uint32Array<ArrayBuffer>[]
}

/** Send once per unique geometry; worker retains the buffers. */
export type SectionCacheGeometryMessage = {
  type: 'cacheGeometry'
  geometryId: number
  geometry: SectionGeometryPayload
}

export type SectionStartMessage = {
  type: 'start'
  requestId: number
  /** Flattened world-space plane equations: nx, ny, nz, constant. */
  planeValues: Float64Array<ArrayBuffer>
}

/** After cache init, requests only send geometry IDs + placements. */
export type SectionDrawMessage = {
  type: 'draw'
  requestId: number
  geometryId: number
  placementMatrices: Float32Array<ArrayBuffer>
}

export type SectionFinishMessage = { type: 'finish'; requestId: number }

export type SectionDisposeMessage = { type: 'dispose' }

export type SectionWorkerRequest =
  | SectionCacheChunksMessage
  | SectionCacheGeometryMessage
  | SectionStartMessage
  | SectionDrawMessage
  | SectionFinishMessage
  | SectionDisposeMessage

export type SectionReadyMessage = { type: 'ready' }

export type SectionChunkMessage = { type: 'chunk'; requestId: number }

export type SectionResultMessage = {
  type: 'result'
  requestId: number
  sections: {
    planeIndex: number
    positions: Float32Array<ArrayBuffer>
    length: number
    fillPositions: Float32Array<ArrayBuffer>
    fillLength: number
  }[]
}

export type SectionLimitMessage = {
  type: 'limit'
  requestId: number
  segmentLimit: number
}

export type SectionErrorMessage = {
  type: 'error'
  requestId: number
  message: string
}

export type SectionWorkerResponse =
  | SectionReadyMessage
  | SectionChunkMessage
  | SectionResultMessage
  | SectionLimitMessage
  | SectionErrorMessage
