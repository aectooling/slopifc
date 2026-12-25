"""Regression and memory-scaling tests for selective geometry decoding (#299)."""

from __future__ import annotations

import json
from pathlib import Path
import subprocess
import sys

import pytest

import slopifc
from slopifc.edit_values import Enumeration, Ref, TypedValue


def _build_scene(path: Path, *, extra_props: int = 0, extra_loads: int = 0, extra_actions: int = 0) -> dict[str, int]:
    """Create a multi-feature IFC4 model (walls, opening, styles, materials) plus optional non-geometric bulk."""
    model = slopifc.create("IFC4", timestamp="2026-01-01T00:00:00Z")
    at = model.bootstrap("P", spatial={"site": "S", "building": "B", "storey": "G"}).created_ids.bootstrap
    ids: dict[str, int] = {}
    with model.transaction() as tx:
        def new(kind: str, *args) -> Ref:
            return Ref(tx.create_typed(kind, args))

        origin = new("IfcCartesianPoint", (0.0, 0.0, 0.0))
        z_dir = new("IfcDirection", (0.0, 0.0, 1.0))
        x_dir = new("IfcDirection", (1.0, 0.0, 0.0))
        axes = new("IfcAxis2Placement3D", origin, z_dir, x_dir)
        placement = new("IfcLocalPlacement", None, axes)

        # Wall 1: extruded solid with opening and styled item color
        wall_profile = new("IfcRectangleProfileDef", Enumeration("AREA"), None, None, 4.0, 0.2)
        wall_solid = new("IfcExtrudedAreaSolid", wall_profile, axes, z_dir, 3.0)
        wall_rep = new("IfcShapeRepresentation", Ref(at.body_context), "Body", "SweptSolid", [wall_solid])
        wall_shape = new("IfcProductDefinitionShape", None, None, [wall_rep])
        wall = new(
            "IfcWall",
            slopifc.generate_global_id(),
            None,
            "Wall-A",
            None,
            None,
            placement,
            wall_shape,
            None,
            None,
        )
        ids["wall"] = wall.express_id

        # Opening voiding Wall 1
        open_pt = new("IfcCartesianPoint", (1.0, 0.0, 0.5))
        open_axes = new("IfcAxis2Placement3D", open_pt, z_dir, x_dir)
        open_place = new("IfcLocalPlacement", placement, open_axes)
        open_prof = new("IfcRectangleProfileDef", Enumeration("AREA"), None, None, 1.0, 0.5)
        open_solid = new("IfcExtrudedAreaSolid", open_prof, axes, z_dir, 1.5)
        open_rep = new("IfcShapeRepresentation", Ref(at.body_context), "Body", "SweptSolid", [open_solid])
        open_shape = new("IfcProductDefinitionShape", None, None, [open_rep])
        opening = new(
            "IfcOpeningElement",
            slopifc.generate_global_id(),
            None,
            "Opening-1",
            None,
            None,
            open_place,
            open_shape,
            None,
            None,
        )
        new("IfcRelVoidsElement", slopifc.generate_global_id(), None, None, None, wall, opening)

        # Styled item colour on Wall 1
        rgb = new("IfcColourRgb", "Brick", 0.75, 0.25, 0.2)
        shading = new("IfcSurfaceStyleShading", rgb, None)
        style = new("IfcSurfaceStyle", "Brick", Enumeration("BOTH"), [shading])
        new("IfcStyledItem", wall_solid, [style], None)

        # Wall 2 with type-inherited material colour
        w2_pt = new("IfcCartesianPoint", (1.5, 0.05, 0.0))
        w2_axes = new("IfcAxis2Placement3D", w2_pt, z_dir, x_dir)
        w2_place = new("IfcLocalPlacement", None, w2_axes)
        w2_block = new("IfcBlock", axes, 2.0, 0.2, 2.5)
        w2_rep = new("IfcShapeRepresentation", Ref(at.body_context), "Body", "CSG", [w2_block])
        w2_shape = new("IfcProductDefinitionShape", None, None, [w2_rep])
        wall2 = new(
            "IfcWall",
            slopifc.generate_global_id(),
            None,
            "Wall-B",
            None,
            None,
            w2_place,
            w2_shape,
            None,
            None,
        )
        ids["wall2"] = wall2.express_id

        wall_type = new(
            "IfcWallType",
            slopifc.generate_global_id(),
            None,
            "ConcreteWallType",
            None,
            None,
            None,
            None,
            None,
            None,
            Enumeration("STANDARD"),
        )
        new("IfcRelDefinesByType", slopifc.generate_global_id(), None, None, None, [wall2], wall_type)
        mat = new("IfcMaterial", "Concrete", None, None)
        mat_rgb = new("IfcColourRgb", "Concrete", 0.5, 0.5, 0.55)
        mat_shade = new("IfcSurfaceStyleShading", mat_rgb, None)
        mat_style = new("IfcSurfaceStyle", "Concrete", Enumeration("BOTH"), [mat_shade])
        mat_si = new("IfcStyledItem", None, [mat_style], None)
        mat_sr = new("IfcStyledRepresentation", Ref(at.body_context), "Style", "Material", [mat_si])
        new("IfcMaterialDefinitionRepresentation", None, None, [mat_sr], mat)
        new("IfcRelAssociatesMaterial", slopifc.generate_global_id(), None, None, None, [wall_type], mat)
        new("IfcRelContainedInSpatialStructure", slopifc.generate_global_id(), None, None, None, [wall, wall2], Ref(at.storey))

        # Non-geometric records that must not bloat geometry preparation
        if extra_props > 0:
            prop_refs: list[Ref] = []
            for start in range(0, extra_props, 10_000):
                batch_end = min(start + 10_000, extra_props)
                created = tx.create_typed_many([
                    ("IfcPropertySingleValue", (f"Prop_{i}", None, TypedValue("IFCLABEL", f"Val_{i}"), None))
                    for i in range(start, batch_end)
                ])
                if start == 0:
                    ids["first_prop"] = created[0]
                    prop_refs = [Ref(cid) for cid in created[:5]]
            pset = new("IfcPropertySet", slopifc.generate_global_id(), None, "Pset_WallCommon", None, prop_refs)
            new("IfcRelDefinesByProperties", slopifc.generate_global_id(), None, None, None, [wall], pset)
            ids["pset"] = pset.express_id

        if extra_loads > 0:
            first_load = 0
            for start in range(0, extra_loads, 10_000):
                batch_end = min(start + 10_000, extra_loads)
                created = tx.create_typed_many([
                    ("IfcStructuralLoadSingleForce", (None, float(i), 0.0, -10.0, None, None, None))
                    for i in range(start, batch_end)
                ])
                if first_load == 0:
                    first_load = created[0]
            ids["first_load"] = first_load
            if extra_actions > 0:
                for start in range(0, extra_actions, 10_000):
                    batch_end = min(start + 10_000, extra_actions)
                    created = tx.create_typed_many([
                        (
                            "IfcStructuralPointAction",
                            (
                                slopifc.generate_global_id(),
                                None,
                                f"Act_{i}",
                                None,
                                None,
                                placement,
                                None,
                                Ref(first_load),
                                Enumeration("GLOBAL_COORDS"),
                                False,
                            ),
                        )
                        for i in range(start, batch_end)
                    ])
                    if start == 0:
                        ids["first_action"] = created[0]

    model.save(path)
    model.close()
    return ids


def test_non_geometric_records_do_not_change_geometry_or_semantic_reads(tmp_path: Path):
    pytest.importorskip("numpy")
    clean_path = tmp_path / "clean.ifc"
    heavy_path = tmp_path / "heavy.ifc"
    _build_scene(clean_path)
    ids = _build_scene(heavy_path, extra_props=25_000, extra_loads=25_000, extra_actions=5_000)

    opts = slopifc.GeometryOptions(diagnostics="strict")
    with slopifc.open(clean_path) as clean_file, slopifc.open(heavy_path) as heavy_file:
        clean_geom = clean_file.prepare_geometry(opts)
        heavy_geom = heavy_file.prepare_geometry(opts)

        # 100% identical meshes, placements, styles, materials, openings, and diagnostics
        assert heavy_geom.products.emitted == clean_geom.products.emitted == 2
        assert heavy_geom.entities.express_ids.tolist() == clean_geom.entities.express_ids.tolist()
        assert heavy_geom.instances.entity_indices.tolist() == clean_geom.instances.entity_indices.tolist()
        assert heavy_geom.instances.material_indices.tolist() == clean_geom.instances.material_indices.tolist()
        assert heavy_geom.materials.rgba.tolist() == clean_geom.materials.rgba.tolist()
        assert heavy_geom.instances.matrices.tolist() == clean_geom.instances.matrices.tolist()
        assert len(heavy_geom.instances.entity_indices) == len(clean_geom.instances.entity_indices)
        for i in range(len(clean_geom.instances.entity_indices)):
            cm = clean_geom.instance_mesh(i)
            hm = heavy_geom.instance_mesh(i)
            assert hm.vertices.tolist() == cm.vertices.tolist()
            assert hm.triangles.tolist() == cm.triangles.tolist()

        # Batch iterator also emits the exact same products
        with heavy_file.iter_geometry() as batches:
            batch_ids = [int(eid) for batch in batches for eid in batch.entities.express_ids]
        assert batch_ids == clean_geom.entities.express_ids.tolist()

        # Full property, structural-load, and semantic queries still work cleanly after prepare_geometry()
        assert len(heavy_file.fast_by_type_ids("IfcPropertySingleValue")) == 25_000
        assert len(heavy_file.fast_by_type_ids("IfcStructuralLoadSingleForce")) == 25_000
        assert len(heavy_file.fast_by_type_ids("IfcStructuralPointAction")) == 5_000
        prop = heavy_file.by_id(ids["first_prop"])
        assert prop.Name == "Prop_0"
        assert prop.NominalValue == TypedValue("IFCLABEL", ("Val_0",))
        load = heavy_file.by_id(ids["first_load"])
        assert load.ForceX == 0.0
        assert load.ForceZ == -10.0
        sem = heavy_file.query_semantics([ids["wall"]])
        assignments = sem["products"][0]["assignments"]
        pset_def = next(a["definition"] for a in assignments if a["kind"] == "property_set")
        pset_attrs = {attr["name"]: attr["value"] for attr in pset_def["attributes"]}
        assert pset_attrs["Name"] == {"kind": "string", "value": "Pset_WallCommon"}
        first_prop_node = pset_def["children"][0]["node"]
        first_prop_attrs = {attr["name"]: attr["value"] for attr in first_prop_node["attributes"]}
        assert first_prop_attrs["Name"] == {"kind": "string", "value": "Prop_0"}
        assert first_prop_attrs["NominalValue"] == {
            "kind": "typed",
            "name": "IFCLABEL",
            "values": [{"kind": "string", "value": "Val_0"}],
        }

        # Analytic queries still classify omitted non-product records as wrong_type (not missing)
        analytic = heavy_file.query_analytic([ids["wall"], ids["first_prop"], ids["first_load"]])
        statuses = {int(p["express_id"]): p["status"] for p in analytic["products"]}
        assert statuses[ids["wall"]] == "complete"
        assert statuses[ids["first_prop"]] == "wrong_type"
        assert statuses[ids["first_load"]] == "wrong_type"


def test_malformed_omitted_record_still_respects_strict_and_best_effort():
    pytest.importorskip("numpy")
    src = (
        "ISO-10303-21;HEADER;FILE_DESCRIPTION((''),'2;1');"
        "FILE_NAME('m.ifc','2026-01-01',(''),(''),'','','');"
        "FILE_SCHEMA(('IFC4'));ENDSEC;DATA;\n"
        "#1=IFCCARTESIANPOINT((0.,0.,0.));\n"
        "#2=IFCAXIS2PLACEMENT3D(#1,$,$);\n"
        "#3=IFCLOCALPLACEMENT($,#2);\n"
        "#4=IFCBLOCK(#2,4.,0.2,3.);\n"
        "#5=IFCSHAPEREPRESENTATION($,'Body','CSG',(#4));\n"
        "#6=IFCPRODUCTDEFINITIONSHAPE($,$,(#5));\n"
        "#7=IFCWALL('0000000000000000000007',$,'Wall',$,$,#3,#6,$,$);\n"
        "#8=IFCPROPERTYSINGLEVALUE('Broken',$,nan,$);\n"
        "ENDSEC;END-ISO-10303-21;\n"
    ).encode()
    with slopifc.open_bytes(src) as file:
        with pytest.raises(ValueError, match="#8: malformed STEP token"):
            file.prepare_geometry(slopifc.GeometryOptions(diagnostics="strict"))
        drawn = file.prepare_geometry(slopifc.GeometryOptions(diagnostics="best_effort"))
        assert drawn.products.emitted == 1


def test_drawing_memory_stays_bounded_with_many_properties_and_loads(tmp_path: Path):
    """Issue #299 reproducer: 200k properties + 200k loads + 50k actions add only a few MB during draw."""
    pytest.importorskip("numpy")
    path = tmp_path / "issue299.ifc"
    _build_scene(path, extra_props=200_000, extra_loads=200_000, extra_actions=50_000)

    probe = (
        "import ctypes, json, sys\n"
        "sys.path.insert(0, sys.argv[1])\n"
        "import slopifc\n"
        "def peak_bytes():\n"
        "    if sys.platform == 'win32':\n"
        "        class PMC(ctypes.Structure):\n"
        "            _fields_ = [\n"
        "                ('cb', ctypes.c_uint32), ('PageFaultCount', ctypes.c_uint32),\n"
        "                ('PeakWorkingSetSize', ctypes.c_size_t), ('WorkingSetSize', ctypes.c_size_t),\n"
        "                ('QuotaPeakPagedPoolUsage', ctypes.c_size_t), ('QuotaPagedPoolUsage', ctypes.c_size_t),\n"
        "                ('QuotaPeakNonPagedPoolUsage', ctypes.c_size_t), ('QuotaNonPagedPoolUsage', ctypes.c_size_t),\n"
        "                ('PagefileUsage', ctypes.c_size_t), ('PeakPagefileUsage', ctypes.c_size_t),\n"
        "            ]\n"
        "        pmc = PMC(); pmc.cb = ctypes.sizeof(PMC)\n"
        "        k32 = ctypes.WinDLL('kernel32', use_last_error=True)\n"
        "        psapi = ctypes.WinDLL('psapi', use_last_error=True)\n"
        "        k32.GetCurrentProcess.restype = ctypes.c_void_p\n"
        "        psapi.GetProcessMemoryInfo.argtypes = [ctypes.c_void_p, ctypes.c_void_p, ctypes.c_uint32]\n"
        "        psapi.GetProcessMemoryInfo.restype = ctypes.c_int\n"
        "        assert psapi.GetProcessMemoryInfo(k32.GetCurrentProcess(), ctypes.byref(pmc), pmc.cb)\n"
        "        assert pmc.PeakWorkingSetSize > 0\n"
        "        return int(pmc.PeakWorkingSetSize)\n"
        "    import resource\n"
        "    rss = resource.getrusage(resource.RUSAGE_SELF).ru_maxrss\n"
        "    return int(rss if sys.platform == 'darwin' else rss * 1024)\n"
        "with slopifc.open(sys.argv[2]) as f:\n"
        "    opened = peak_bytes()\n"
        "    drawn = f.prepare_geometry()\n"
        "    after = peak_bytes()\n"
        "    print(json.dumps({'opened': opened, 'after': after, 'emitted': drawn.products.emitted}))\n"
    )
    pkg_parent = str(Path(slopifc.__file__).resolve().parent.parent)
    res = subprocess.run(
        [sys.executable, "-I", "-c", probe, pkg_parent, str(path)],
        capture_output=True,
        text=True,
        check=True,
    )
    data = json.loads(res.stdout)
    assert data["emitted"] == 2
    delta_mb = (data["after"] - data["opened"]) / 1e6
    # Before #299, 200k props + 200k loads + 50k actions added ~150+ MB during draw;
    # with selective decoding it stays under ~5 MB (record_rows is 4 bytes * 450k ~= 1.8 MB).
    assert delta_mb < 25.0, f"drawing memory grew by {delta_mb:.1f} MB for 450k non-geometric records"
