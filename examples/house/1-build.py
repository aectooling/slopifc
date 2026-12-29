"""1. Build: a small house with walls, a door, windows, a roof and two rooms."""
import slopifc

CLAY, OAK, GLASS, ROOF = (.87, .84, .79, 1), (.62, .47, .33, 1), (.70, .80, .84, .4), (.36, .37, .38, 1)
L, W, H, T = 8.0, 5.0, 2.6, .3  # metres

with slopifc.create("IFC4") as model:
    ids = model.bootstrap("Small house", spatial={"site": "Garden", "building": "House", "storey": "Ground floor"}).created_ids.bootstrap

    def make(command, **inputs):
        return model.execute_bim_command(command, inputs).output

    def wall(name, start, end, thickness=T):
        return make("create_straight_wall", storey_id=ids.storey, name=name, start=start, end=end, base_z=0, height=H, thickness=thickness, body_rgba=CLAY)["wall_id"]

    # Walls run along their middle line. Joined, their corners are mitred.
    south, east, north, west = walls = [
        wall("South wall", (0, 0), (L, 0)), wall("East wall", (L, 0), (L, W)), wall("North wall", (L, W), (0, W)), wall("West wall", (0, W), (0, 0))]
    for a, b in zip(walls, walls[1:] + walls[:1]):
        make("join_walls", wall_a_id=a, wall_b_id=b)
    wall("Partition", (5, T / 2), (5, W - T / 2), .12)

    # Doors and windows sit in a wall and cut their own opening.
    make("place_hosted_door", wall_id=south, name="Front door", offset_along_wall=3.6, width=1, height=2.1, frame_width=.06, frame_depth=.1, frame_rgba=OAK, panel_rgba=OAK)
    for name, host, along, width in ("Kitchen window", south, 1, 1.6), ("Bedroom window", south, 5.8, 1.4), ("Garden window", north, 4.2, 2.6):
        make("place_hosted_window", wall_id=host, name=name, offset_along_wall=along, sill_height=.9, width=width, height=1.3, frame_width=.06, frame_depth=.1, frame_rgba=OAK, glass_rgba=GLASS)

    edge = T / 2
    make("create_slab", storey_id=ids.storey, name="Floor", outline=[(-edge, -edge), (L + edge, -edge), (L + edge, W + edge), (-edge, W + edge)], base_z=-.2, thickness=.2, body_rgba=CLAY)
    make("create_roof", storey_id=ids.storey, name="Roof", outline=[(-.7, -.7), (L + .7, -.7), (L + .7, W + .7), (-.7, W + .7)], eave_z=H, thickness=.25, pitch_radians=0, body_rgba=ROOF)
    for name, x0, x1 in ("Living room", edge, 4.94), ("Bedroom", 5.06, L - edge):
        make("create_space", storey_id=ids.storey, name=name, outline=[(x0, edge), (x1, edge), (x1, W - edge), (x0, W - edge)], base_z=0, height=H)

    model.save("house.ifc")
print("house.ifc")
