// 1. Build: a small house with walls, a door, windows, a roof and two rooms.
using SlopIfc;

double[] clay = [.87, .84, .79, 1], oak = [.62, .47, .33, 1], glass = [.70, .80, .84, .4], dark = [.36, .37, .38, 1];
const double L = 8, W = 5, H = 2.6, T = .3; // metres

using var model = IfcEditModel.Create(IfcEditSchema.Ifc4, new IfcBootstrapOptions("Small house") { Spatial = new("Garden", "House", "Ground floor") }, out var ids);

ulong Wall(string name, IfcPlanPoint start, IfcPlanPoint end, double thickness = T) =>
    model.CreateStraightWall(ids.Storey, start, end, thickness, H, name, bodyRgba: clay).Id("wall_id");

// Walls run along their middle line. Joined, their corners are mitred.
ulong south = Wall("South wall", new(0, 0), new(L, 0)), east = Wall("East wall", new(L, 0), new(L, W));
ulong north = Wall("North wall", new(L, W), new(0, W)), west = Wall("West wall", new(0, W), new(0, 0));
foreach (var (a, b) in new[] { (south, east), (east, north), (north, west), (west, south) }) model.JoinWalls(a, b);
Wall("Partition", new(5, T / 2), new(5, W - T / 2), .12);

// Doors and windows sit in a wall and cut their own opening.
model.PlaceHostedDoor(south, 3.6, 1, 2.1, "Front door", frameWidth: .06, frameDepth: .1, frameRgba: oak, panelRgba: oak);
foreach (var (name, host, along, width) in new[] { ("Kitchen window", south, 1, 1.6), ("Bedroom window", south, 5.8, 1.4), ("Garden window", north, 4.2, 2.6) })
    model.PlaceHostedWindow(host, along, .9, width, 1.3, name, .06, .1, frameRgba: oak, glassRgba: glass);

const double Edge = T / 2;
model.CreateSlab(ids.Storey, [new(-Edge, -Edge), new(L + Edge, -Edge), new(L + Edge, W + Edge), new(-Edge, W + Edge)], .2, "Floor", baseZ: -.2, bodyRgba: clay);
model.CreateRoof(ids.Storey, [new(-.7, -.7), new(L + .7, -.7), new(L + .7, W + .7), new(-.7, W + .7)], H, .25, "Roof", bodyRgba: dark);
foreach (var (name, x0, x1) in new[] { ("Living room", Edge, 4.94), ("Bedroom", 5.06, L - Edge) })
    model.CreateSpace(ids.Storey, [new(x0, Edge), new(x1, Edge), new(x1, W - Edge), new(x0, W - Edge)], H, name);

model.Save("house.ifc");
Console.WriteLine("house.ifc");
