# Batch assignments

Each command takes distinct IDs and one destination. It returns the requested IDs in input order and publishes the relationship and geometry changes together. Undo restores the original assignments. Invalid combinations, ambiguous direct assignments and unsupported geometry abort the batch.

| .NET | Python | BIM v1 tuple after the opcode |
| --- | --- | --- |
| `model.SetContainer(ids, storey)` | `model.set_container(ids, storey)` | 28, `[ids, container_id, random_bytes]` |
| `model.SetType(ids, doorType)` | `model.set_type(ids, door_type)` | 29, `[ids, type_id, random_bytes]` |
| `model.SetMaterial(ids, steel)` | `model.set_material(ids, steel)` | 30, `[ids, material_id, random_bytes]` |

The Python commands also accept the matching `bim.SetContainer`, `bim.SetType` and `bim.SetMaterial` dictionaries through `execute_bim_command`. Omit random bytes for OS entropy or supply 16 bytes for a new relationship GlobalId. Existing destination relationships retain their IDs. Empty sources are removed or reused for containment. Unselected members retain their assignments.

- **Container** assigns elements to spatial elements, including previously uncontained parts. Placed elements require supported 3D local placements. Hosts carry their owned parts and preserve world placement. Use `MoveToStorey` with `keep="height"` for a relative storey height.
- **Type** requires the nearest concrete type family. For example, IfcWallStandardCase accepts IfcWallType and IfcPump requires IfcPumpType. Door and window styles are accepted only in IFC2X3. Mapped types require an existing object placement. Unplaced products can receive shapeless types. It replaces old type maps, retains mapping transforms and unrelated views, and copies shared shapes as needed. A local representation takes precedence in an occupied view. Conflicting representation contexts, duplicate map slots and edits requiring shape-aspect changes are rejected.
- **Material** replaces direct associations on elements or element types. Inherited material stays on its type. Use a material, list, layer set, profile set or constituent set supported by the schema. Virtual elements, subtraction features such as openings, material usage objects and ambiguous multiple associations are refused.
