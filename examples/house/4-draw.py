"""4. Draw: a floor plan as SVG. Every shape becomes triangles; where they cross a level plane there is a line."""
from pathlib import Path

import slopifc

LEVEL, SCALE = 1.2, 100  # metres above the floor, pixels per metre
lines = []
with slopifc.open("house-2.ifc") as file:
    geometry = file.prepare_geometry()
    for i in range(len(geometry.instances)):
        mesh = geometry.instance_mesh(i)
        for triangle in mesh.triangles:
            corners, cut = [mesh.vertices[k] for k in triangle], []
            for p, q in zip(corners, corners[1:] + corners[:1]):
                if (p[2] > LEVEL) != (q[2] > LEVEL):
                    t = (LEVEL - p[2]) / (q[2] - p[2])
                    cut += [p[0] + t * (q[0] - p[0]), -(p[1] + t * (q[1] - p[1]))]
            if cut:
                lines.append("M{:.2f} {:.2f}L{:.2f} {:.2f}".format(*(v * SCALE for v in cut)))
Path("plan.svg").write_text(f'<svg xmlns="http://www.w3.org/2000/svg" viewBox="-60 -560 920 620"><path d="{"".join(lines)}" fill="none" stroke="#222" stroke-width="2"/></svg>', encoding="utf-8")
print(f"plan.svg, {len(lines)} lines")
