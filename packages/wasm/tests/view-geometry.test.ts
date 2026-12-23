import { readFileSync } from 'node:fs'
import { describe, expect, it } from 'vitest'

import {
  IfcInvalidArgumentError,
  IfcReadViewError,
  createSlopIfc,
} from '../src/index.js'

const wall = readFileSync(new URL('../../../testdata/wall_with_opening.ifc', import.meta.url))
const wasmBinary = readFileSync(new URL('../dist/slopifc.wasm', import.meta.url))

it('splits sharp corners only when crease normals are requested', async () => {
  const runtime = await createSlopIfc({ wasmBinary })
  const bytes = readFileSync(new URL('../../../src/slopifc/testing/geometry.ifc.txt', import.meta.url))
  for (const [includeNormals, creaseNormals, vertices] of [[true, false, 8], [true, true, 24], [false, true, 8]] as const) {
    const { renderData } = await runtime.prepareSnapshot(bytes, { worker: false, render: { includeNormals, creaseNormals } })
    expect(Array.from(renderData!.geometries.vertexCounts)).toEqual([vertices])
  }
})

describe('session.prepareViewGeometry & modelOrigin', () => {
  it('prepares historical revision geometry after deletion with fixed modelOrigin and translates read-view errors', async () => {
    const runtime = await createSlopIfc({ wasmBinary })
    const session = await runtime.openSession(wall, { worker: false })
    const other = await runtime.openSession(wall, { worker: false })
    try {
      const origin = Float64Array.of(12, -4, 3)
      const before = await session.prepareEditedGeometry({ expressIDs: [20], modelOrigin: origin })
      expect(before.renderData.instances.count).toBe(1)
      expect(Array.from(before.renderData.modelOrigin)).toEqual([12, -4, 3])

      await session.removeProducts([20])
      const after = await session.prepareEditedGeometry({ expressIDs: [20], modelOrigin: origin })
      expect(after.renderData.instances.count).toBe(0)

      // Selector form ('original') still yields deleted wall #20 in the requested modelOrigin frame.
      const historical = await session.prepareViewGeometry('original', { expressIDs: [20], modelOrigin: origin })
      expect(historical.renderData.instances.count).toBe(1)
      expect(Array.from(historical.renderData.modelOrigin)).toEqual([12, -4, 3])
      expect(historical.renderData.instances.matrices).toEqual(before.renderData.instances.matrices)

      // Empty expressIDs yields 0 instances.
      const empty = await session.prepareViewGeometry('original', { expressIDs: [] })
      expect(empty.renderData.instances.count).toBe(0)

      // Missing named point maps to IfcReadViewError.
      await expect(session.prepareViewGeometry({ point: 'missing-point' }, { expressIDs: [20] })).rejects.toBeInstanceOf(IfcReadViewError)

      // Released view maps to IfcReadViewError.
      const view = await session.acquireReadView({ at: 'original' })
      await view.release()
      await expect(session.prepareViewGeometry(view, { expressIDs: [20] })).rejects.toBeInstanceOf(IfcReadViewError)

      // Cross-session view is rejected with IfcReadViewError.
      const foreignView = await other.acquireReadView({ at: 'original' })
      try {
        await expect(session.prepareViewGeometry(foreignView, { expressIDs: [20] })).rejects.toBeInstanceOf(IfcReadViewError)
      } finally {
        await foreignView.release()
      }

      // Disallowed options and invalid modelOrigin throw IfcInvalidArgumentError.
      await expect(
        session.prepareViewGeometry('original', { expressIDs: [20], coordinateToOrigin: false, modelOrigin: origin }),
      ).rejects.toBeInstanceOf(IfcInvalidArgumentError)
      await expect(
        session.prepareViewGeometry('original', { expressIDs: [20], modelOrigin: [1, 2] as unknown as [number, number, number] }),
      ).rejects.toBeInstanceOf(IfcInvalidArgumentError)
      await expect(
        session.prepareViewGeometry('original', { expressIDs: [20], entityTypes: ['IfcWall'] } as never),
      ).rejects.toBeInstanceOf(IfcInvalidArgumentError)
      await expect(
        session.prepareViewGeometry('original', { expressIDs: [20], expectedRevision: 0 } as never),
      ).rejects.toBeInstanceOf(IfcInvalidArgumentError)
      await expect(
        session.iterEditedGeometry({ modelOrigin: origin } as never),
      ).rejects.toBeInstanceOf(IfcInvalidArgumentError)
    } finally {
      other.dispose()
      session.dispose()
    }
  })
})
