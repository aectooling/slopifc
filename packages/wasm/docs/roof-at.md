# Roof heights at project XY coordinates

Call `model.edit.roofAt()` while the model is open or editing. Pass the whole set of points in one call. The model prepares the selected geometry once from the current committed revision. This also works on imported geometry without recognizing an authoring recipe.

If you plan to call `model.prepare()`, run the direct query first. Preparation seals the model. While it is sealed, pass `prepared.renderData` to [`roofAtGeometry`](#prepared-worker-and-historical-geometry) before disposing the prepared scene. The direct query is available again after `model.enterEditing()`.

```ts
const hits = model.edit.roofAt({
  roofId,
  points: [[5950, 2650], [5950, 3500]],
})
for (const hit of hits) {
  if (hit) console.log(hit.slabId, hit.top, hit.underside)
}
```

- XY and both Z values are in the project's length units and absolute IFC engineering frame, including storey and parent placements. No viewer rotation or map projection is applied.
- An `IfcRoof` selects its own body and its immediate `IfcSlab` components through `IfcRelAggregates`. An explicit slab ID selects just that slab. Other targets raise an argument error.
- Each point returns a hit or `null`, in input order. Outside the roof or inside a through-hole there is no hit. Openings are subtracted during preparation and their own bodies are excluded.
- The product with the highest intersection wins. Among tops within 1 micrometre of that maximum, the lowest Express ID wins. Its ID is `slabId`, including when the body belongs to the roof itself. The underside is that same product's lowest intersection. Disconnected layers of one product therefore give its full vertical extent. A single surface has equal heights.
- Projected edges, vertices and hole rims are included. For each product, the query uses all actual intersections at the requested XY. Only when that product has none does it use edges within 1 micrometre. Vertical faces have no isolated intersection. Results follow the rendered triangles, including their float32 precision, curve sampling and any geometry fallbacks. Missing geometry gives no hit.

## Prepared, worker and historical geometry

Use `roofAtGeometry` to query existing render data. Supply the exact roof and slab IDs for the revision. Raw render tables have no decomposition graph, so this helper trusts that list. Leave out opening IDs even if the scene includes the void scope. Prepare with opening subtraction enabled, as it is by default.

```ts
import { roofAtGeometry } from '@aectooling/slopifc-wasm'

const productIds = [slab1Id, slab2Id]
const { metresPerUnit } = await session.getLengthUnit()
const { renderData } = await session.prepareEditedGeometry({ expressIDs: productIds })
const hits = roofAtGeometry({ renderData, productIds, points, metresPerUnit })
```

For a pinned view, pass the render data from `session.prepareViewGeometry(view, { expressIDs: productIds })` and the length scale for that view. Omitting `metresPerUnit` selects metres for both input and output. A synchronous iterable such as `model.iterEditedGeometry(...)` also works. Each batch uses its own entity table and `worldFromModel`, which already includes `modelOrigin`. Pass absolute coordinates without subtracting the origin.

This query does not change roof recognition or editing of pierced slopes.
