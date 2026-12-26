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
for B, A loses the room, and B gains it. An omitted building element
(optional in IFC2X3) contributes no edge. A change confined to connection geometry, classification,
parent boundary, or corresponding boundary stays on the relationship.

## Connected ports

For each view, the comparison looks up each `IfcPort` in two ownership
relationships. `IfcRelNests` lists ports in `RelatedObjects` with an
`IfcElement` as `RelatingObject`. `IfcRelConnectsPortToElement`, commonly
used in IFC2X3, supplies `RelatingPort` and `RelatedElement`. Repeated claims
for the same element agree. Direct nesting changes still appear on the nested
product.

Each `IfcRelConnectsPorts` contributes one neighbour in each direction.
Reconnecting A–B to A–C changes all three owners, including A. Reversing a
joint or changing only its `RealizingElement` leaves the two memberships
unchanged. Two parallel joints contribute two occurrences of the neighbour.

Missing, conflicting, wrongly typed or unkeyable owners make relationship
coverage partial (`port_ownership`). Identifiable owners receive unresolved
evidence for the affected role, including the counterpart of a matched joint.
For unpaired joints, an uncertain connection can also qualify an apparent
addition or removal sharing its known owner. If neither owner is known,
coverage can be partial without an attributable product row.

The ownership index is built once per view. Pinned comparisons requesting
relationships use the full comparison when the base or either overlay contains
port joints. This covers edits to ownership records even when no joint record
changed. Space boundaries use ordinary incremental routing.
