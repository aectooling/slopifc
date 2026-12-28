# Move elements together

Use `moveElements` to translate a selection in one undoable edit. The vector
`by` is measured along world X, Y and Z in project length units. For example,
in a millimetre model this moves two walls one metre east along world X.

```ts
const edit = model.edit
const expectedRevision = edit.getRevision()
const result = edit.moveElements({ ids: [wallA, wallB], by: [1000, 0, 0] }, { expectedRevision })
for (const { relationId, movedId, outsideId } of result.parted) {
  console.log('Removed joint', relationId, 'between', movedId, 'and', outsideId)
}
edit.undo()
edit.redo()
```

Pass a nonempty list of distinct root IDs as positive safe integers or
`bigint` values. Use `bigint` for IDs above `Number.MAX_SAFE_INTEGER`.
Owned parts, openings and fillings follow their owners. Select the owner
once and omit its dependents. Storey membership, orientation, product IDs
and representations stay unchanged.

Joints within the moving group survive. Any nonzero move removes **every**
path joint across the boundary, even if the walls still touch. Both ends
keep their existing cuts. Outside walls stay in place. Use `updateWall`
with `joints: 'keep'` to extend or shorten neighbours of one wall instead.

The result includes the current `revision`, the requested root `ids` in input
order and `parted` sorted by removed relation ID. All IDs are bigints.
Each `relationId` refers to the **previous** revision. The endpoints identify
the moving element and the stationary element, regardless of IFC relation
direction. A zero vector validates IDs and ownership, returns an empty
`parted` and leaves the revision and undo history unchanged. A stale revision,
invalid selection or unsupported connection rejects the whole request.

## Local and worker sessions

Use the same input and optional revision guard with either session.
The session copies the request on submission. Await the result before
reading the edited model.

```ts
const session = await runtime.openSession(bytes, { worker: true }) // false for local
try {
  const expectedRevision = await session.getRevision()
  const { ids, parted, revision } = await session.moveElements(
    { ids: [wallA, wallB], by: [1000, 0, 0] }, { expectedRevision },
  )
  console.log(ids, parted, revision)
  await session.undo()
} finally {
  session.dispose()
}
```
