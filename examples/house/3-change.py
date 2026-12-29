"""3. Change: a wider window and a fire rating for the outer walls, in a new file. Then compare the two."""
import slopifc
from slopifc import TypedValue

with slopifc.open_for_edit("house.ifc") as old, slopifc.open_for_edit("house.ifc") as new:
    garden = next(w.id for w in new.by_type("IfcWindow") if w.Name == "Garden window")
    outer = [w.id for w in new.by_type("IfcWall") if w.Name != "Partition"]
    new.execute_bim_command("update_hosted_window", {"window_id": garden, "offset_along_wall": 3.9, "width": 3.2})
    new.add_property_set({"products": outer, "name": "Pset_WallCommon", "properties": [
        {"name": "FireRating", "value": TypedValue("IFCLABEL", "REI 60")}, {"name": "IsExternal", "value": TypedValue("IFCBOOLEAN", True)}]})
    new.save("house-2.ifc")

    with old.acquire_view("current") as before, new.acquire_view("current") as after, slopifc.compare(before, after) as report:
        for page in report.pages("products"):
            for row in page["rows"]:
                name = new.by_guid((row["to"] or row["from"])["guid"]).Name
                print(f"{row['status']:10} {name or '':15} {', '.join(row['categories'])}")
