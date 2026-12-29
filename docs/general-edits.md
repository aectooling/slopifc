# Named edits, membership moves and referrers

Use the names declared by the opened schema, including inherited attributes.
Named edits accept scalar values on any known entity. For a SELECT such as
`NominalValue` or `AppliedValue`, supply the scalar's IFC type explicitly.
Identity attributes (`GlobalId`, `OwnerHistory`), references and aggregates
still require deliberate indexed edits. A failed batch leaves the revision unchanged.

```python
model.set_attributes([
    {"express_id": time, "name": "ScheduleDuration", "value": "PT16H"},
    {"express_id": cost, "name": "AppliedValue",
     "value": slopifc.TypedValue("IFCMONETARYMEASURE", 125.0)},
])
model.update_relationship_members([{"relationship": nest, "add": [task]}])
holders = model.referrers(task)
```

```ts
model.edit.setAttribute<'IfcTaskTime'>(time, 'ScheduleDuration', 'PT16H')
model.edit.updateRelationshipMembers([{ relationship: nest, add: [task] }])
const holders = model.edit.referrers(task)
```

A move between existing containment relationships takes one undo step.
Here `upperRelation` is the destination relationship ID, and `wall` is the wall ID.

```csharp
var holders = model.Referrers(wall).ToHashSet();
var source = model.QueryType("IfcRelContainedInSpatialStructure")
    .Single(e => holders.Contains(e.ExpressId)).ExpressId;
model.UpdateRelationshipMembers([new(source, [], [wall]), new(upperRelation, [wall], [])]);
```

Requests run in order. Each removes all occurrences of the specified members
before appending additions. SET and UNIQUE aggregates keep one copy. Ordinary
LISTs preserve order and repeated IDs, including IFC4 nests. The editor infers
the aggregate from the relationship schema and member types. An ambiguous or
incompatible selection fails. An empty relationship is deleted when the batch
is published. Property-set edits retain their occurrence and name checks.
Each request targets one collection. In IFC4 and IFC4X3, pass property set
or quantity set IDs to edit the definition side of an
`IfcRelDefinesByProperties`. Two or more definitions use
`IfcPropertySetDefinitionSet`. A single remaining definition becomes a direct
reference. In IFC2X3, pass property IDs to edit `OverridingProperties` on
`IfcRelOverridesProperties`. To edit both sides, use separate requests in one
batch. Removing a required inverse without a replacement fails the batch.

Membership edits change references only. They do not remap geometry, adjust
placements or create missing relationships.

The referrer query returns direct holder IDs once each in ascending numeric
order, including references inside lists and typed values. It uses the session
reference index with an exact scan fallback and reflects commit, undo and redo.
It has no delete diagnostic limit and leaves the revision unchanged.
