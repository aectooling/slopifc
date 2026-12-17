"""Prepare a trimesh mesh or scene for EditableFile.place_geometry."""

import numpy as np


def trimesh_to_asset(obj, *, source_units="m", up_axis="Z", pivot="origin"):
    import trimesh

    unit = {"mm": 0.001, "cm": 0.01, "dm": 0.1, "m": 1.0, "ft": 0.3048, "in": 0.0254}.get(
        source_units, source_units
    )
    if not isinstance(unit, (float, int)) or not np.isfinite(unit) or unit <= 0 or up_axis not in ("Y", "Z"):
        raise ValueError("Invalid source coordinate system")
    rotation = np.eye(3) if up_axis == "Z" else np.array([[1.0, 0, 0], [0, 0, -1], [0, 1, 0]])
    scene = trimesh.Scene(obj) if isinstance(obj, trimesh.Trimesh) else obj
    parts, transforms, groups, materials, palette = [], [], {}, [], []
    corners = []
    loss = dict(
        sourceFormat="trimesh",
        strippedTextures=0,
        strippedUvSets=0,
        strippedVertexNormals=0,
        strippedVertexColors=0,
        strippedMorphTargets=0,
        strippedSkins=0,
        strippedAnimations=0,
        strippedPbrChannels=[],
        droppedNonTrianglePrimitives=0,
        unindexedPrimitivesSynthesized=0,
        degenerateTrianglesRemoved=0,
        nonUniformOrShearedNodesBaked=0,
        warnings=[],
    )
    for node in scene.graph.nodes_geometry:
        matrix, key = scene.graph[node]
        mesh = scene.geometry[key]
        if not isinstance(mesh, trimesh.Trimesh):
            raise ValueError("Scene node has no triangle mesh")
        linear = rotation @ matrix[:3, :3] @ rotation.T
        scale = np.linalg.norm(linear, axis=0)
        if not np.isfinite(matrix).all() or not np.isfinite(scale).all() or (scale <= 1e-12).any():
            raise ValueError("Singular scene transform")
        basis = linear / scale
        determinant = np.linalg.det(basis)
        if abs(determinant) <= 1e-12:
            raise ValueError("Singular scene transform")
        mirror = determinant < 0
        shear = not np.allclose(basis.T @ basis, np.eye(3), rtol=0, atol=1e-6)
        translation = unit * (rotation @ matrix[:3, 3])
        group = (key, node if shear else None, mirror)
        if group not in groups:
            v = np.ascontiguousarray(unit * (mesh.vertices @ rotation.T), dtype="f8")
            f = np.ascontiguousarray(mesh.faces, dtype="u4")
            if len(f) == 0 or not np.isfinite(v).all() or f.max() >= len(v):
                raise ValueError("Invalid triangle mesh")
            normal = np.cross(v[f[:, 1]] - v[f[:, 0]], v[f[:, 2]] - v[f[:, 0]])
            valid = np.linalg.norm(normal, axis=1) > 0
            if not valid.all():
                loss["degenerateTrianglesRemoved"] += int((~valid).sum())
                f = f[valid]
            if not len(f):
                raise ValueError("Empty mesh after degeneracy culling")
            if shear:
                v = np.ascontiguousarray(v @ linear.T + translation)
                loss["nonUniformOrShearedNodesBaked"] += 1
            elif mirror:
                v[:, 1] *= -1
            if mirror:
                f = np.ascontiguousarray(f[:, [0, 2, 1]])
            solid = trimesh.Trimesh(v, f, process=False)
            closed = solid.is_watertight and solid.is_winding_consistent and abs(solid.volume) > 1e-18
            visual = mesh.visual
            material = getattr(visual, "material", None)
            color = getattr(material, "baseColorFactor", None)
            if color is None:
                color = getattr(visual, "main_color", [204, 204, 204, 255])
            rgba = tuple((np.asarray(color, dtype=float) / 255).tolist())
            name = getattr(material, "name", None) or ""
            entry = rgba, name, bool(getattr(material, "doubleSided", True))
            if entry not in palette:
                palette.append(entry)
            materials.append(palette.index(entry))
            loss["strippedTextures"] += int(
                material is not None and getattr(material, "baseColorTexture", None) is not None
            )
            loss["strippedUvSets"] += int(getattr(visual, "uv", None) is not None)
            loss["strippedVertexColors"] += int(visual.kind == "vertex")
            loss["strippedVertexNormals"] += int("vertex_normals" in mesh._cache.cache)
            groups[group] = len(parts)
            parts.append((v, f, closed))
        group_id = groups[group]
        if shear:
            basis, scale, translation, mirror = np.eye(3), np.ones(3), np.zeros(3), False
        else:
            z = basis[:, 2]
            x = basis[:, 0] - np.dot(basis[:, 0], z) * z
            basis[:, 0] = x / np.linalg.norm(x)
            basis[:, 1] = np.cross(z, basis[:, 0])
            mirror = False
        world = parts[group_id][0] @ (basis * scale).T + translation
        corners.extend([world.min(axis=0), world.max(axis=0)])
        transforms.append((group_id, translation, basis[:, 2], basis[:, 0], scale, mirror))
    if not transforms:
        raise ValueError("Empty scene")
    low, high = np.min(corners, axis=0), np.max(corners, axis=0)
    if isinstance(pivot, str):
        if pivot not in ("origin", "bottom-center", "center"):
            raise ValueError("Unknown pivot")
        shift = np.zeros(3) if pivot == "origin" else (low + high) / 2
        if pivot == "bottom-center":
            shift[2] = low[2]
    else:
        shift = unit * (rotation @ pivot)
    if shift.shape != (3,) or not np.isfinite(shift).all():
        raise ValueError("Invalid pivot")
    offsets = np.cumsum([(0, 0)] + [(len(v), len(f)) for v, f, _ in parts[:-1]], axis=0, dtype="u8")
    if offsets.max() > np.iinfo("u4").max:
        raise ValueError("Mesh columns exceed u32 offsets")
    nodes, pos, axes, refs, scales, mirrored = zip(*transforms)
    colors, names, sidedness = zip(*palette)
    encoded = [name.encode("utf-8") for name in names]
    return dict(
        positions=np.concatenate([v for v, _, _ in parts]),
        indices=np.concatenate([f for _, f, _ in parts]),
        offsets=offsets.astype("u4"),
        closed=np.array([c for _, _, c in parts], dtype="u1"),
        materials=np.array(materials, dtype="i4"),
        rgba=np.array(colors, dtype="f8"),
        material_flags=np.array(sidedness, dtype="u1"),
        names=np.frombuffer(b"".join(encoded), dtype="u1"),
        name_offsets=np.cumsum([0] + [len(name) for name in encoded], dtype="u8"),
        parts=np.arange(len(parts), dtype="u4"),
        groups=np.arange(len(parts) + 1, dtype="u8"),
        nodes=np.array(nodes, dtype="u4"),
        positions_xyz=np.asarray(pos) - shift,
        axes=np.ascontiguousarray(axes),
        refs=np.ascontiguousarray(refs),
        scales=np.ascontiguousarray(scales),
        mirrored=np.asarray(mirrored, dtype="u1"),
        loss_report=loss,
    )
