import type { IfcModelSession, IfcSessionReadView } from '@aectooling/slopifc-wasm'
import { Matrix4, Vector3 } from 'three'
import type { LoadedIfc } from '../types'

const unsupported = () => new Error('This occurrence needs a resolvable local placement for geometry preview.')

export function placementBasisMatrix(origin: Vector3, metres: number, zAxis?: Vector3, xRef?: Vector3) {
  const z = zAxis ? zAxis.clone() : new Vector3(0, 0, 1)
  if (z.lengthSq() <= 1e-24) throw unsupported()
  z.normalize()
  const ref = xRef ? xRef.clone() : (Math.abs(z.y) + Math.abs(z.z) <= 1e-12 ? new Vector3(0, 1, 0) : new Vector3(1, 0, 0))
  const y = new Vector3().crossVectors(z, ref)
  if (y.lengthSq() <= 1e-24) throw unsupported()
  y.normalize()
  const x = new Vector3().crossVectors(y, z).normalize()
  return new Matrix4().makeBasis(x, y, z).setPosition(origin.clone().multiplyScalar(metres))
}

// Render instances include transforms from mapped items inside the body. Resolve the
// product placement itself so a replacement never inherits those old item transforms.
async function productMatrix(session: IfcModelSession, view: IfcSessionReadView, product: number, revision: number, metres: number, signal: AbortSignal) {
  const edges = async (id: bigint | number) => new Map((await view.outgoing(id, {}, { signal })).map(edge => [edge.attribute, edge.target]))
  const type = async (id: bigint) => (await session.getElementIdentity(id))?.identity?.['IFC class']?.toUpperCase()
  let placement = (await edges(product)).get(5)
  const visited = new Set<bigint>()
  const chain: { origin: bigint; x?: bigint; z?: bigint }[] = []
  let ancestorMatrix = new Matrix4()
  while (placement) {
    signal.throwIfAborted()
    if (visited.has(placement) || await type(placement) !== 'IFCLOCALPLACEMENT') throw unsupported()
    // Stop climbing once we reach a building storey whose world matrix can be resolved in O(1).
    if (chain.length > 0) {
      const holders = await view.incoming(placement, { holderType: 'IfcBuildingStorey', attribute: 5 }, { signal })
      if (holders.length > 0) {
        const context = await session.resolveAuthoringContext(holders[0].id, { expectedRevision: revision })
        const [x, y, z] = context.world.axes
        ancestorMatrix = new Matrix4().makeBasis(new Vector3(...x), new Vector3(...y), new Vector3(...z))
          .setPosition(new Vector3(...context.world.origin).multiplyScalar(context.metresPerUnit))
        break
      }
    }
    visited.add(placement)
    const links = await edges(placement), axis = links.get(1)
    if (!axis) throw unsupported()
    const [kind, axes] = await Promise.all([type(axis), edges(axis)])
    if (kind !== 'IFCAXIS2PLACEMENT3D' && kind !== 'IFCAXIS2PLACEMENT2D') throw unsupported()
    const origin = axes.get(0)
    if (!origin) throw unsupported()
    chain.push({ origin, x: axes.get(kind === 'IFCAXIS2PLACEMENT3D' ? 2 : 1), z: kind === 'IFCAXIS2PLACEMENT3D' ? axes.get(1) : undefined })
    placement = links.get(0)
  }

  const vectors = new Map<bigint, Vector3>()
  async function readVectors(entityType: string, ids: Set<bigint>) {
    if (!ids.size) return
    const decoder = new TextDecoder()
    const pending = new Map<bigint, Uint8Array[]>()
    for await (const page of view.pages({ kind: 'rows', type: entityType }, { signal })) {
      for (const fragment of page.fragments) {
        if (!ids.has(fragment.id)) continue
        const parts = fragment.first ? [] : (pending.get(fragment.id) ?? [])
        parts.push(fragment.bytes)
        if (!fragment.last) { pending.set(fragment.id, parts); continue }
        pending.delete(fragment.id)
        let statementBytes: Uint8Array
        if (parts.length === 1) {
          statementBytes = parts[0]!
        } else {
          const total = parts.reduce((sum, part) => sum + part.length, 0)
          statementBytes = new Uint8Array(total)
          let at = 0
          for (const part of parts) { statementBytes.set(part, at); at += part.length }
        }
        const statement = decoder.decode(statementBytes).replace(/\/\*[\s\S]*?\*\//g, '')
        const coordinates = /\(\s*\(([^()]*)\)\s*\)/.exec(statement)?.[1].split(',').map(Number)
        if (!coordinates || coordinates.length < 2 || coordinates.length > 3 || !coordinates.every(Number.isFinite)) throw unsupported()
        vectors.set(fragment.id, new Vector3(coordinates[0], coordinates[1], coordinates[2] ?? 0))
        ids.delete(fragment.id)
        if (!ids.size) return
      }
    }
    throw unsupported()
  }
  await readVectors('IfcCartesianPoint', new Set(chain.map(link => link.origin)))
  await readVectors('IfcDirection', new Set(chain.flatMap(link => [link.x, link.z].filter((id): id is bigint => id !== undefined))))
  const result = ancestorMatrix.clone()
  for (const link of chain.reverse()) {
    result.multiply(placementBasisMatrix(
      vectors.get(link.origin)!,
      metres,
      link.z ? vectors.get(link.z)! : undefined,
      link.x ? vectors.get(link.x)! : undefined,
    ))
  }
  return result
}

export async function byogFrame(model: LoadedIfc, revision: number, target: { storeyId: number } | { productId: number }, signal: AbortSignal) {
  const base = new Matrix4().makeTranslation(...(model.workspaceOffset ?? [0, 0, 0])).multiply(new Matrix4().makeRotationX(-Math.PI / 2))
  if ('storeyId' in target) {
    const [context, projectUnit] = await Promise.all([
      model.session.resolveAuthoringContext(target.storeyId, { expectedRevision: revision }), model.session.getLengthUnit(),
    ])
    const { world, metresPerUnit } = context
    const [x, y, z] = world.axes
    const matrix = new Matrix4().makeBasis(new Vector3(...x), new Vector3(...y), new Vector3(...z))
      .setPosition(new Vector3(...world.origin).multiplyScalar(metresPerUnit))
    const unit = { metresPerUnit, symbol: projectUnit.metresPerUnit === metresPerUnit ? projectUnit.symbol : 'project units' }
    return { base: base.multiply(matrix), unit, hasOpenings: false }
  }
  const unit = await model.session.getLengthUnit()
  signal.throwIfAborted()
  const view = await model.session.acquireReadView()
  try {
    if (view.info.stamp.revision !== BigInt(revision)) throw new Error('The model changed. Reopen the geometry preview.')
    const matrix = await productMatrix(model.session, view, target.productId, revision, unit.metresPerUnit, signal)
    const openings = await view.incoming(target.productId, { holderType: 'IfcRelVoidsElement', attribute: 4 }, { signal })
    return { base: base.multiply(matrix), unit, hasOpenings: openings.length > 0 }
  } finally { await view.release() }
}
