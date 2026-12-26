"""2. Read: what is in the file? Lists the parts, a window schedule and what fills each wall."""
from collections import Counter

import slopifc

with slopifc.open("house.ifc") as file:
    for kind, count in sorted(Counter(e.is_a() for e in file.by_type("IfcElement")).items()):
        print(f"{count:3} {kind}")

    print("\nOpenings")
    for e in [*file.by_type("IfcDoor"), *file.by_type("IfcWindow")]:
        print(f"  {e.Name:15} {e.OverallWidth:.2f} x {e.OverallHeight:.2f} m")

    # Relations are entities too: wall, opening, window are joined by two of them.
    print("\nWalls")
    fills = {r.RelatingOpeningElement.id: r.RelatedBuildingElement.Name for r in file.by_type("IfcRelFillsElement")}
    for wall in file.by_type("IfcWall"):
        inside = [fills[r.RelatedOpeningElement.id] for r in file.by_type("IfcRelVoidsElement") if r.RelatingBuildingElement.id == wall.id]
        print(f"  {wall.Name:15} {', '.join(inside) or '-'}")
