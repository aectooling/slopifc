# Comparing space boundaries and port connections

Semantic comparisons with the `relationships` category enabled report these
changes on the products involved. With `attributes` enabled, the relationship
record also keeps its own entity-level evidence. A product filter returns the
membership entries for that product.

| Membership role | Product | Compared values |
| --- | --- | --- |
| `BoundaryElements` | Relating space | GlobalIds of its boundary elements |
| `BoundedSpaces` | Related building element | GlobalIds of the spaces it bounds |
| `PortConnections` | Element owning a connected port | GlobalIds of the elements at the other ends of its joints |

Each role compares an unordered collection with multiplicity. Reordering rows,
renumbering STEP references, or regenerating a relationship GlobalId leaves
membership unchanged. A uniquely matched relationship with a new GlobalId
can still produce an `identity_changed` entry.

## Space boundaries

`IfcRelSpaceBoundary` and its first- and second-level subtypes connect
`RelatingSpace` and `RelatedBuildingElement`. Moving a boundary from wall A
to wall B produces three `membership_changed` entries. The room exchanges A
for B, A loses the room, and B gains it. A change confined to connection
geometry, a valid classification, parent boundary, or corresponding boundary
stays on the relationship.

Each endpoint must be a single reference. The space must be an `IfcSpace`
or, in IFC4 and IFC4X3, an `IfcExternalSpatialElement`. The building element
must be an `IfcElement` consistent with the boundary classification.
Physical boundaries require an element other than `IfcVirtualElement`.
Virtual boundaries allow `IfcVirtualElement` and, in IFC4 and IFC4X3,
`IfcOpeningElement`. `NOTDEFINED` permits any element. Only IFC2X3 allows
an omitted element on virtual or undefined boundaries, which contributes
no edge.

A missing required reference, list, wrong class, dangling reference or
ambiguous endpoint identity makes relationship coverage partial
(`boundary_endpoint`). A repair preserves the relationship edit. The
comparison marks affected memberships unresolved on both sides because the
bad endpoint cannot establish what the previous connection was. If neither
endpoint can be identified, coverage can be partial without a product row.

Valid boundaries use incremental routing on pinned views. The comparison
looks up peers once per distinct space GlobalId, even when all boundary IDs
are regenerated together. Uncertain endpoints can require a full comparison
to check both views.

## Connected ports

The comparison resolves each port's owner separately in each view.
IFC2X3 requires `IfcRelConnectsPortToElement` linking `RelatingPort` to an
`IfcElement` in `RelatedElement`. Nesting between ports leaves this owner
unchanged. IFC4 and IFC4X3 require an `IfcDistributionElement` for that
direct relationship and also allow `IfcRelNests` with an `IfcElement` as
`RelatingObject` and ports in `RelatedObjects`. Repeated claims
for the same element agree. Direct nesting changes still appear on the nested
product.

Each `IfcRelConnectsPorts` contributes one neighbour in each direction.
Reconnecting A–B to A–C changes all three owners, including A. Reversing a
joint or changing only its `RealizingElement` leaves the two memberships
unchanged. Two parallel joints contribute two occurrences of the neighbour.

IFC4 and IFC4X3 require two distinct port instances. A self-reference makes
the joint unresolved in these schemas. IFC2X3 allows the same port at both
ends. Two different ports may belong to the same element in all three schemas.

Relationship coverage becomes partial (`port_ownership`) when the schema
disallows a self-reference or an owner is missing, conflicting, wrongly
typed or unkeyable. Identifiable owners receive unresolved
evidence for the affected role, including the counterpart of a matched joint.
For unpaired joints, an uncertain connection can also qualify an apparent
addition or removal sharing its known owner. If neither owner is known,
coverage can be partial without an attributable product row. When boundaries
and port joints both have gaps, the summary keeps the first coverage reason
and the detail rows retain evidence for both roles.

The ownership index is built once per view. Pinned comparisons requesting
relationships use the full comparison when the base or either overlay contains
port joints. This covers edits to ownership records even when no joint record
changed.
