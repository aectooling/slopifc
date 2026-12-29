# A house in four steps

A small house, written the same way in Python, C#, TypeScript and Zig. Each step
is one file of 15 to 55 lines that uses only the public API.

![The house, and the plan that step 4 draws](house.png)

| Step | What it shows | Writes |
| --- | --- | --- |
| `1-build` | walls that join, a door and windows that cut their openings, floor, roof, rooms | `house.ifc` |
| `2-read` | parts by type, a schedule of the openings, relations between entities | |
| `3-change` | a wider window, a property set for four walls, what differs from the first file | `house-2.ifc` |
| `4-draw` | the triangles of every part, cut into a floor plan | `plan.svg` |

## Run

`run.sh` builds the binding and runs the four steps. It needs Zig, and uv for
Python and C#, the .NET 10 SDK for C#, or Bun and Node 22.18 for TypeScript.

```bash
./examples/house/run.sh python
./examples/house/run.sh csharp
./examples/house/run.sh typescript
./examples/house/run.sh zig
```

After that, run a single step from this folder with `python 2-read.py`
(`PYTHONPATH` set to `packages/python/src`), `dotnet run 2-read.cs`,
`node 2-read.ts` or `zig build 2-read`.

All four print the same lines and draw the same plan; the order of the lines
in step 3 can change. The IFC files differ only in their time stamp and in the
GlobalIds, which are random here. Pass your own random bytes to get the same
file every time.

## Good to know

- Lengths are metres.
- In TypeScript an edit makes entities that were read before it out of date.
  Take their IDs first, as step 3 does.
- `slopifc.zig` is a thin layer over the C interface in
  `include/slopifc_native.h`. Copy it to use slopifc in a Zig program of your
  own; `build.zig` shows how to link the library.
