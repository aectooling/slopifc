# Replacing product bodies in .NET

Use one mesh per distinct product. Each product must have an IfcProductDefinitionShape with exactly one Body shape representation. This includes spatial products and openings. The method leaves the product, placement, relationships, properties and non-Body representations in place. It keeps the Body context. It does not update quantities or bake opening cuts into a mesh.

```csharp
// Two tetrahedra in a millimetre project. The second is twice as tall.
double[] xyz = [
    0,0,0, 1000,0,0, 0,1000,0, 0,0,1000,
    0,0,0, 1000,0,0, 0,1000,0, 0,0,2000
];
uint[] faces = [0,2,1, 0,1,3, 0,3,2, 1,2,3];
var result = model.ReplaceBodies([desk, cabinet], xyz, [.. faces, .. faces],
    [0, 4, 8], [0, 4, 8], [1, 1]);
var meshes = result.CreatedIds!.RowIds;
var removed = result.RemovedIds;
model.Undo(); // restores both original bodies
```

As with `AddTriangleMeshes`, positions are float or double XYZ triples in product-local **project length units**. Convert metre coordinates to millimetres by multiplying by 1000 in a millimetre project. Indices restart at zero for each mesh. Vertex and triangle offsets count triples and include the final total. Each closed flag is 0 or 1.

For a larger transaction, call `tx.ReplaceBodies(...)` on an open `IfcEditTransaction`. The returned `Meshes.RowIds` and `RemovedIds` describe the staged operation. Call `tx.Publish()` once after all edits. A failed row aborts the transaction, including previously staged edits. Disposing without publishing also aborts it.

Omit the optional `styles` column to inherit the first surface colour in Body item order. The search skips styles without surface shading or rendering, checks the members of presentation style assignments and keeps the matching assignment intact. An item's own colour takes precedence over mapped source items and Boolean operands, which are searched recursively. A zero entry inherits. A nonzero entry identifies an existing presentation style or schema-compatible presentation style assignment. In IFC2X3 an explicit override must reference an IfcPresentationStyleAssignment. Each new mesh gets at most one style or assignment. Per-face colours and multiple materials are outside this operation.

An independent shape aspect stays attached to its product definition. A shared definition or Body branches where necessary. If several products share a definition with shape aspects, the entire batch is rejected because the split would leave aspect ownership ambiguous. A mapped occurrence gets a direct mesh, leaving other occurrences and type maps intact. Cleanup runs after all replacements using the same ownership rules as single-product geometry replacement. Removed IDs include unreferenced old items, attachments and style resources. Unrelated orphans remain untouched.
