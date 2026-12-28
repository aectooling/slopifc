# Clash detection across IFC sessions

Pass open sessions to the runtime in the order you want them numbered. The first session is model 0, the second is model 1, and so on. The runtime reads each session's committed geometry, product metadata, relationship exclusions and map operations. A prior snapshot is optional.

```ts
const architecture = await runtime.openSession(architectureBytes)
try {
  const services = await runtime.openSession(servicesBytes)
  try {
    const { rows } = await runtime.detectClashes([architecture, services], {
      betweenModelsOnly: true,
      hardToleranceM: 0.001,
    })
    for (const { a, b } of rows) {
      console.log(a.model_id, a.express_id, a.name, b.model_id, b.express_id, b.name)
    }
  } finally {
    services.dispose()
  }
} finally {
  architecture.dispose()
}
```

Use the pair of model ID and EXPRESS ID to identify a product. Two files can use the same EXPRESS ID. Relationships such as hosting and assembly membership apply only within their source model.

By default, the engine also tests pairs within each model. Setting `betweenModelsOnly` skips those pairs before detailed geometry tests. To check one file against two others, use the model IDs in the sets. You can narrow a set entry with `expressIDs`.

```ts
await runtime.detectClashes([architecture, structure, services], {
  setA: [{ modelId: 0 }],
  setB: [{ modelId: 1 }, { modelId: 2 }],
})
```

The work budget covers metadata reads across all sessions and the final scene run. A value of `0` selects the engine default of 50 million work units.

## Coordinates

With the default `alignment: 'auto'`, files without any map operations share their local engineering frame. If any file has a map operation, each must have exactly one supported operation. The operation must cover the only 3D root context. Separate 2D plans are allowed, and every subcontext must resolve to a root. The projected CRS names must be nonblank and match. Specified geodetic datums, vertical datums, projections and zones must agree. Comparisons ignore ASCII letter case and surrounding spaces, tabs, carriage returns and line feeds. No reprojection between different CRSs is attempted.

The runtime converts the map output to metres using each target unit. It keeps placement translations in double precision. Tolerances, measured distances and returned coordinates are in metres. Use `alignment: 'local'` to ignore map operations only when the files already share engineering coordinates.

## Prepared render data

The existing `runtime.detectClashes([{ modelId, renderData }], options)` form uses the supplied origins and render matrices. The caller provides any alignment, metadata and exclusions. It also accepts `betweenModelsOnly`, `setA` and `setB`. Use a single input form per call.
