# Move elements to another storey

`moveToStorey` changes containment and reparents local placements in one undoable
edit. Products keep their Express IDs, GlobalIds and shape representations.

```ts
// Raise the shaft cover and machine by the change in storey elevation.
const { revision, ids } = model.edit.moveToStorey({
  ids: [coverId, machineId],
  storeyId: roofId,
  keep: 'height',
})

// Correct a slab's storey while leaving the slab in place.
model.edit.moveToStorey({ ids: [slabId], storeyId: secondId }, { expectedRevision: revision })
```

The default `keep: 'place'` preserves world position and orientation. With
`keep: 'height'`, a cover 900 mm above a storey at 3000 mm ends up at 6900 mm
when reassigned to a storey at 6000 mm. This mode translates along world Z by
the difference between storey origins and requires upright storeys. XY and
orientation stay fixed. The model's length units do not change.

Pass a nonempty array of distinct, directly contained element IDs and a target
`IfcBuildingStorey` ID. Use positive safe integers or bigints. Select the wall
to include its openings and fillings, or the assembly to include its parts.
Move joined walls together. For `'height'`, joined walls must start on the
same storey. Spaces, individual dependents, conflicting parents, unsupported
connections and unresolvable placements can cause the whole edit to fail.

The result contains the new `revision` and the requested `ids` as bigints in
input order. Implicit dependents are excluded. A stale `expectedRevision` or
invalid request leaves the model unchanged. Use `model.edit.undo()` and
`model.edit.redo()` to undo or reapply the entire move.

The optional `randomBytes` field takes a 16-byte `Uint8Array` for a possible
new containment GlobalId. By default the binding obtains these bytes from
`crypto.getRandomValues`, even when the move can reuse a relation.

Both local and worker sessions copy the request when called and return a
promise. Use the same inputs and revision guard with either transport.

```ts
const expectedRevision = await session.getRevision()
await session.moveToStorey({ ids: [coverId], storeyId: roofId, keep: 'height' }, { expectedRevision })
await session.undo()
```
