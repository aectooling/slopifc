import { createSlopIfc } from '@aectooling/slopifc-wasm'
/** The exact README acceptance snippet, exercised against public built exports. */
export async function editByName(file: Uint8Array) {
  const runtime = await createSlopIfc()
  const model = await runtime.open(file)
  try {
    model.edit.setAttribute(103, 'Name', 'Renamed wall')
    model.edit.setProperty(103, 'Pset_WallCommon', 'FireRating', '90 min', { create: true, valueType: 'IFCLABEL' })
    return model.edit.save()
  } finally { model.close() }
}
