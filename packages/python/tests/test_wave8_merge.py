"""Regression tests for Wave 8 merge enhancements (#249 unit union, #248 material/style dedup)."""

from __future__ import annotations

import ctypes
import json
from functools import lru_cache

import pytest
import slopifc
from slopifc import Enumeration as E, Ref, TypedValue
from slopifc._edit_abi import ResultView, _ptr, _u8, _u32, _u64
from slopifc.edit import _lib


class _TransformRequest(ctypes.Structure):
    _fields_ = [
        ("abi_version", _u32),
        ("descriptor_size", _u32),
        ("reserved", _u64),
        ("operation", _u32),
        ("flags", _u32),
        ("products", _ptr),
        ("product_count", _u64),
        ("spatial_branches", _ptr),
        ("spatial_branch_count", _u64),
        ("entropy", _u8 * 16),
    ]


class _TransformStamp(ctypes.Structure):
    _fields_ = [("owner", _u64), ("revision", _u64), ("storage", _u64)]


class _TransformReceipt(ctypes.Structure):
    _fields_ = [
        ("abi_version", _u32),
        ("descriptor_size", _u32),
        ("incomplete", _u32),
        ("operation", _u32),
        ("input", _TransformStamp),
        ("donor", _TransformStamp),
        ("emitted_bytes", _u64),
        ("blake2s_256", _u8 * 32),
    ]


_SINK_CB = ctypes.CFUNCTYPE(_u32, _ptr, ctypes.POINTER(_u8), _u64)


def _bind_transform_abi():
    if getattr(_lib, "_wave8_transform_bound", False):
        return
    _lib.slopifc_native_edit_transform_plan.argtypes = [
        _ptr, _ptr, _ptr, _ptr, ctypes.POINTER(_TransformRequest), _ptr,
        ctypes.POINTER(_ptr), ctypes.POINTER(_ptr),
    ]
    _lib.slopifc_native_edit_transform_plan.restype = _u32
    _lib.slopifc_native_edit_transform_report.argtypes = [
        _ptr, _u32, _u32, ctypes.POINTER(_ptr), ctypes.POINTER(_ptr),
    ]
    _lib.slopifc_native_edit_transform_report.restype = _u32
    _lib.slopifc_native_edit_transform_write.argtypes = [
        _ptr, _ptr, _ptr, _ptr, _ptr, _ptr, _u32, _SINK_CB, _ptr,
        ctypes.POINTER(_TransformReceipt), _u32, ctypes.POINTER(_ptr),
    ]
    _lib.slopifc_native_edit_transform_write.restype = _u32
    _lib.slopifc_native_edit_transform_release.argtypes = [_ptr]
    _lib.slopifc_native_edit_transform_release.restype = None
    _lib._wave8_transform_bound = True


def _merge_sessions(target, donor) -> tuple[dict, bytes | None]:
    _bind_transform_abi()
    req = _TransformRequest(
        abi_version=1,
        descriptor_size=ctypes.sizeof(_TransformRequest),
        operation=3,  # SLOPIFC_EDIT_TRANSFORM_MERGE
    )
    plan = _ptr()
    err = _ptr()
    status = _lib.slopifc_native_edit_transform_plan(
        target._gate.pointer, None, donor._gate.pointer, None,
        ctypes.byref(req), None, ctypes.byref(plan), ctypes.byref(err),
    )
    if err:
        _lib.slopifc_native_edit_error_release(err)
    assert status == 0, f"transform_plan failed with status {status}"
    try:
        res = _ptr()
        err = _ptr()
        status = _lib.slopifc_native_edit_transform_report(
            plan, 0, 256, ctypes.byref(res), ctypes.byref(err),
        )
        if err:
            _lib.slopifc_native_edit_error_release(err)
        assert status == 0, f"transform_report failed with status {status}"
        try:
            view = ResultView()
            view.abi_version = 1
            view.descriptor_size = ctypes.sizeof(ResultView)
            assert _lib.slopifc_native_edit_result_view(
                res, ctypes.byref(view), ctypes.sizeof(view),
            ) == 0
            raw = ctypes.string_at(view.bytes.ptr, view.bytes.len)
            report = json.loads(raw.decode("utf-8"))
        finally:
            _lib.slopifc_native_edit_result_release(res)

        if report["conflict"] is not None:
            return report, None

        chunks: list[bytes] = []

        @_SINK_CB
        def sink(_ctx, ptr, length):
            chunks.append(ctypes.string_at(ptr, length))
            return 0

        receipt = _TransformReceipt()
        err = _ptr()
        status = _lib.slopifc_native_edit_transform_write(
            plan, target._gate.pointer, None, donor._gate.pointer, None, None,
            65536, sink, None, ctypes.byref(receipt), ctypes.sizeof(receipt), ctypes.byref(err),
        )
        if err:
            _lib.slopifc_native_edit_error_release(err)
        assert status == 0, f"transform_write failed with status {status}"
        merged = b"".join(chunks)
        assert len(merged) == receipt.emitted_bytes
        return report, merged
    finally:
        _lib.slopifc_native_edit_transform_release(plan)


def _merge_bytes(target_bytes: bytes, donor_bytes: bytes) -> tuple[dict, bytes | None]:
    with slopifc.open_for_edit_bytes(target_bytes) as target, slopifc.open_for_edit_bytes(donor_bytes) as donor:
        return _merge_sessions(target, donor)


# Only successful checks are cached, keyed by the complete serialized model.
@lru_cache(maxsize=64)
def _validate_ifcopenshell(ifc_bytes: bytes) -> None:
    ifcopenshell = pytest.importorskip("ifcopenshell")
    import ifcopenshell.validate

    parsed = ifcopenshell.file.from_string(ifc_bytes.decode("utf-8"))
    logger = ifcopenshell.validate.json_logger()
    ifcopenshell.validate.validate(parsed, logger, express_rules=True)
    if logger.statements:
        raise AssertionError(logger.statements)


def _ifc4(body: str) -> bytes:
    return (
        "ISO-10303-21;\n"
        "HEADER;\n"
        "FILE_DESCRIPTION(('ViewDefinition [CoordinationView]'),'2;1');\n"
        "FILE_NAME('test.ifc','2026-01-01T00:00:00',(''),(''),'','','');\n"
        "FILE_SCHEMA(('IFC4'));\n"
        "ENDSEC;\n"
        "DATA;\n"
        + body
        + "ENDSEC;\n"
        "END-ISO-10303-21;\n"
    ).encode("utf-8")


def _ifc2x3(body: str) -> bytes:
    return (
        "ISO-10303-21;\n"
        "HEADER;\n"
        "FILE_DESCRIPTION(('ViewDefinition [CoordinationView]'),'2;1');\n"
        "FILE_NAME('test.ifc','2026-01-01T00:00:00',(''),(''),'','','');\n"
        "FILE_SCHEMA(('IFC2X3'));\n"
        "ENDSEC;\n"
        "DATA;\n"
        + body
        + "ENDSEC;\n"
        "END-ISO-10303-21;\n"
    ).encode("utf-8")


def _count(ifc_bytes: bytes, entity: str) -> int:
    return ifc_bytes.decode("utf-8").count(f"={entity}(")


# ------------------------------------------------------------------ #249


def test_issue_249_unit_union_both_directions_and_derived_unit():
    """#249: merge unions non-contradicting unit lists (shorter/longer + derived unit)."""
    def make_file(tag: str, units: str, extra_decls: str = "") -> bytes:
        return _ifc4(
            f"#1=IFCPROJECT('0000000000000000000001',$,'P',$,$,$,$,(#2),#3);\n"
            f"#2=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-5,#4,$);\n"
            f"#3=IFCUNITASSIGNMENT(({units}));\n"
            f"#4=IFCAXIS2PLACEMENT3D(#6,$,$);\n"
            f"#6=IFCCARTESIANPOINT((0.,0.,0.));\n"
            f"#7=IFCLOCALPLACEMENT($,#4);\n"
            f"#20=IFCSIUNIT(*,.LENGTHUNIT.,.MILLI.,.METRE.);\n"
            f"#21=IFCSIUNIT(*,.AREAUNIT.,$,.SQUARE_METRE.);\n"
            f"{extra_decls}"
            f"#10=IFCBUILDING('0000000000000000000010',$,'House',$,$,#7,$,$,.ELEMENT.,$,$,$);\n"
            f"#13=IFCRELAGGREGATES('{tag}000000000000000000013',$,$,$,#1,(#10));\n"
            f"#14=IFCDOOR('{tag}000000000000000000014',$,'Door',$,$,#7,$,$,2100.,900.,.DOOR.,.SINGLE_SWING_LEFT.,$);\n"
            f"#15=IFCRELCONTAINEDINSPATIALSTRUCTURE('{tag}000000000000000000015',$,$,$,(#14),#10);\n"
        )

    short_t = make_file("1", "#20,#21")
    long_d = make_file(
        "2",
        "#21,#20,#22,#25",
        "#22=IFCSIUNIT(*,.MASSUNIT.,.KILO.,.GRAM.);\n"
        "#23=IFCDERIVEDUNITELEMENT(#22,1);\n"
        "#24=IFCDERIVEDUNITELEMENT(#20,-3);\n"
        "#25=IFCDERIVEDUNIT((#23,#24),.MASSDENSITYUNIT.,$);\n",
    )

    # Shorter target + longer donor -> union of both.
    report_td, merged_td = _merge_bytes(short_t, long_d)
    assert report_td["conflict"] is None
    assert merged_td is not None
    assert _count(merged_td, "IFCUNITASSIGNMENT") == 1
    assert _count(merged_td, "IFCSIUNIT") == 3
    assert _count(merged_td, "IFCDERIVEDUNIT") == 1
    _validate_ifcopenshell(merged_td)

    # Longer target + shorter donor -> union of both.
    long_t = make_file(
        "1",
        "#20,#21,#22",
        "#22=IFCSIUNIT(*,.MASSUNIT.,.KILO.,.GRAM.);\n",
    )
    short_d = make_file("2", "#20,#21")
    report_dt, merged_dt = _merge_bytes(long_t, short_d)
    assert report_dt["conflict"] is None
    assert merged_dt is not None
    assert _count(merged_dt, "IFCUNITASSIGNMENT") == 1
    assert _count(merged_dt, "IFCSIUNIT") == 3
    _validate_ifcopenshell(merged_dt)


def test_issue_249_conflicts_name_unit_type_and_catch_omitted_unit_measures():
    """#249: incompatible_units names conflicting UnitType and catches unitless measures/quantities."""
    target_mm_kg = _ifc4(
        "#1=IFCPROJECT('0000000000000000000001',$,'P',$,$,$,$,(#2),#3);\n"
        "#2=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-5,#4,$);\n"
        "#3=IFCUNITASSIGNMENT((#20,#22));\n"
        "#4=IFCAXIS2PLACEMENT3D(#6,$,$);\n"
        "#6=IFCCARTESIANPOINT((0.,0.,0.));\n"
        "#7=IFCLOCALPLACEMENT($,#4);\n"
        "#20=IFCSIUNIT(*,.LENGTHUNIT.,.MILLI.,.METRE.);\n"
        "#22=IFCSIUNIT(*,.MASSUNIT.,.KILO.,.GRAM.);\n"
        "#10=IFCBUILDING('0000000000000000000010',$,'House',$,$,#7,$,$,.ELEMENT.,$,$,$);\n"
        "#13=IFCRELAGGREGATES('1000000000000000000013',$,$,$,#1,(#10));\n"
    )

    # 1. Contradicting LENGTHUNIT (mm vs m).
    donor_m = _ifc4(
        "#1=IFCPROJECT('0000000000000000000001',$,'P',$,$,$,$,(#2),#3);\n"
        "#2=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-5,#4,$);\n"
        "#3=IFCUNITASSIGNMENT((#20));\n"
        "#4=IFCAXIS2PLACEMENT3D(#6,$,$);\n"
        "#6=IFCCARTESIANPOINT((0.,0.,0.));\n"
        "#7=IFCLOCALPLACEMENT($,#4);\n"
        "#20=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);\n"
        "#10=IFCBUILDING('0000000000000000000010',$,'House',$,$,#7,$,$,.ELEMENT.,$,$,$);\n"
        "#13=IFCRELAGGREGATES('2000000000000000000013',$,$,$,#1,(#10));\n"
    )
    report, merged = _merge_bytes(target_mm_kg, donor_m)
    assert merged is None
    assert report["conflict"]["kind"] == "incompatible_units"
    assert report["conflict"]["role"] == "LENGTHUNIT"

    # 2. Donor omits MASSUNIT while using unitless IFCMASSMEASURE.
    donor_unitless_mass = _ifc4(
        "#1=IFCPROJECT('0000000000000000000001',$,'P',$,$,$,$,(#2),#3);\n"
        "#2=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-5,#4,$);\n"
        "#3=IFCUNITASSIGNMENT((#20));\n"
        "#4=IFCAXIS2PLACEMENT3D(#6,$,$);\n"
        "#6=IFCCARTESIANPOINT((0.,0.,0.));\n"
        "#7=IFCLOCALPLACEMENT($,#4);\n"
        "#20=IFCSIUNIT(*,.LENGTHUNIT.,.MILLI.,.METRE.);\n"
        "#10=IFCBUILDING('0000000000000000000010',$,'House',$,$,#7,$,$,.ELEMENT.,$,$,$);\n"
        "#13=IFCRELAGGREGATES('2000000000000000000013',$,$,$,#1,(#10));\n"
        "#30=IFCPROPERTYSINGLEVALUE('Weight',$,IFCMASSMEASURE(12.5),$);\n"
        "#31=IFCPROPERTYSET('2000000000000000000031',$,'Pset_Mass',$,(#30));\n"
        "#32=IFCRELDEFINESBYPROPERTIES('2000000000000000000032',$,$,$,(#10),#31);\n"
    )
    report, merged = _merge_bytes(target_mm_kg, donor_unitless_mass)
    assert merged is None
    assert report["conflict"]["kind"] == "incompatible_units"
    assert report["conflict"]["role"] == "MASSUNIT"
    assert report["conflict_side"] == "donor"

    # 3. Donor omits MASSUNIT while using unitless IfcQuantityWeight.
    donor_unitless_qty = _ifc4(
        "#1=IFCPROJECT('0000000000000000000001',$,'P',$,$,$,$,(#2),#3);\n"
        "#2=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-5,#4,$);\n"
        "#3=IFCUNITASSIGNMENT((#20));\n"
        "#4=IFCAXIS2PLACEMENT3D(#6,$,$);\n"
        "#6=IFCCARTESIANPOINT((0.,0.,0.));\n"
        "#7=IFCLOCALPLACEMENT($,#4);\n"
        "#20=IFCSIUNIT(*,.LENGTHUNIT.,.MILLI.,.METRE.);\n"
        "#10=IFCBUILDING('0000000000000000000010',$,'House',$,$,#7,$,$,.ELEMENT.,$,$,$);\n"
        "#13=IFCRELAGGREGATES('2000000000000000000013',$,$,$,#1,(#10));\n"
        "#30=IFCQUANTITYWEIGHT('NetWeight',$,$,12.5,$);\n"
        "#31=IFCELEMENTQUANTITY('2000000000000000000031',$,'Qto_Building',$,$,(#30));\n"
        "#32=IFCRELDEFINESBYPROPERTIES('2000000000000000000032',$,$,$,(#10),#31);\n"
    )
    report, merged = _merge_bytes(target_mm_kg, donor_unitless_qty)
    assert merged is None
    assert report["conflict"]["kind"] == "incompatible_units"
    assert report["conflict"]["role"] == "MASSUNIT"

    # 4. Donor omits MASSUNIT but names an explicit unit on IfcPropertySingleValue -> succeeds.
    donor_explicit_mass = _ifc4(
        "#1=IFCPROJECT('0000000000000000000001',$,'P',$,$,$,$,(#2),#3);\n"
        "#2=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-5,#4,$);\n"
        "#3=IFCUNITASSIGNMENT((#20));\n"
        "#4=IFCAXIS2PLACEMENT3D(#6,$,$);\n"
        "#6=IFCCARTESIANPOINT((0.,0.,0.));\n"
        "#7=IFCLOCALPLACEMENT($,#4);\n"
        "#20=IFCSIUNIT(*,.LENGTHUNIT.,.MILLI.,.METRE.);\n"
        "#29=IFCSIUNIT(*,.MASSUNIT.,$,.GRAM.);\n"
        "#10=IFCBUILDING('0000000000000000000010',$,'House',$,$,#7,$,$,.ELEMENT.,$,$,$);\n"
        "#13=IFCRELAGGREGATES('2000000000000000000013',$,$,$,#1,(#10));\n"
        "#30=IFCPROPERTYSINGLEVALUE('Weight',$,IFCMASSMEASURE(12500.),#29);\n"
        "#31=IFCPROPERTYSET('2000000000000000000031',$,'Pset_Mass',$,(#30));\n"
        "#32=IFCRELDEFINESBYPROPERTIES('2000000000000000000032',$,$,$,(#10),#31);\n"
    )
    report, merged = _merge_bytes(target_mm_kg, donor_explicit_mass)
    assert report["conflict"] is None
    assert merged is not None
    _validate_ifcopenshell(merged)


# ------------------------------------------------------------------ #248


def test_issue_248_deduplicate_materials_styles_sets_and_undo_redo():
    """#248: equal materials/styles/layer-sets deduplicate; edits/undo/redo toggle dedup cleanly."""
    def build_model(name: str, *, density: float = 700.0, red: float = 0.8):
        model = slopifc.create("IFC4", timestamp="2026-01-01T00:00:00Z")
        boot = model.bootstrap(
            name, spatial={"site": "S", "building": "B", "storey": name}
        ).created_ids.bootstrap
        slab_id = model.execute_bim_command("create_slab", {
            "storey_id": boot.storey,
            "outline": [[0.0, 0.0], [1.0, 0.0], [1.0, 1.0], [0.0, 1.0]],
            "base_z": 0.0,
            "thickness": 0.2,
            "name": name,
            "body_rgba": [red, 0.7, 0.6, 1.0],
            "body_style_name": "Oak",
        }).output["id"]
        with model.transaction() as tx:
            oak = tx.create_typed("IfcMaterial", Name="Oak", Category="wood")
            prop = tx.create_typed(
                "IfcPropertySingleValue",
                Name="MassDensity",
                NominalValue=TypedValue("IfcRatioMeasure", density),
            )
            tx.create_typed(
                "IfcMaterialProperties",
                Name="Pset_MaterialCommon",
                Properties=[Ref(prop)],
                Material=Ref(oak),
            )
            layer = tx.create_typed("IfcMaterialLayer", Material=Ref(oak), LayerThickness=0.2)
            layer_set = tx.create_typed(
                "IfcMaterialLayerSet", MaterialLayers=[Ref(layer)], LayerSetName="OakSlab"
            )
            usage = tx.create_typed(
                "IfcMaterialLayerSetUsage",
                ForLayerSet=Ref(layer_set),
                LayerSetDirection=E("AXIS3"),
                DirectionSense=E("POSITIVE"),
                OffsetFromReferenceLine=0.0,
            )
            tx.create_typed(
                "IfcRelAssociatesMaterial",
                GlobalId=slopifc.generate_global_id(),
                RelatedObjects=[Ref(slab_id)],
                RelatingMaterial=Ref(usage),
            )
        return model, oak

    target, _ = build_model("House")
    donor, donor_oak = build_model("Stairs")
    try:
        # 1. Equal material, properties, layer set, usage, surface style, and colour -> 1 each.
        report, merged = _merge_sessions(target, donor)
        assert report["conflict"] is None
        assert merged is not None
        assert _count(merged, "IFCBUILDINGSTOREY") == 2
        assert _count(merged, "IFCMATERIAL") == 1
        assert _count(merged, "IFCMATERIALPROPERTIES") == 1
        assert _count(merged, "IFCMATERIALLAYER") == 1
        assert _count(merged, "IFCMATERIALLAYERSET") == 1
        assert _count(merged, "IFCMATERIALLAYERSETUSAGE") == 1
        assert _count(merged, "IFCSURFACESTYLE") == 1
        assert _count(merged, "IFCCOLOURRGB") == 1
        _validate_ifcopenshell(merged)

        # 2. Add an extra IfcMaterialProperties on donor's Oak -> materials & layer sets stay separate, style still deduped.
        with donor.transaction() as tx:
            extra = tx.create_typed(
                "IfcPropertySingleValue",
                Name="ThermalConductivity",
                NominalValue=TypedValue("IfcRatioMeasure", 0.13),
            )
            tx.create_typed(
                "IfcMaterialProperties",
                Name="Pset_MaterialThermal",
                Properties=[Ref(extra)],
                Material=Ref(donor_oak),
            )
        report_diff, merged_diff = _merge_sessions(target, donor)
        assert report_diff["conflict"] is None
        assert merged_diff is not None
        assert _count(merged_diff, "IFCMATERIAL") == 2
        assert _count(merged_diff, "IFCMATERIALPROPERTIES") == 3
        assert _count(merged_diff, "IFCMATERIALLAYERSET") == 2
        assert _count(merged_diff, "IFCSURFACESTYLE") == 1
        assert _count(merged_diff, "IFCCOLOURRGB") == 1
        _validate_ifcopenshell(merged_diff)

        # 3. Undo restores equality -> back to 1 material; redo separates them again.
        donor.undo()
        report_undo, merged_undo = _merge_sessions(target, donor)
        assert report_undo["conflict"] is None
        assert merged_undo is not None
        assert _count(merged_undo, "IFCMATERIAL") == 1
        assert _count(merged_undo, "IFCMATERIALLAYERSET") == 1
        assert merged_undo == merged

        donor.redo()
        report_redo, merged_redo = _merge_sessions(target, donor)
        assert report_redo["conflict"] is None
        assert merged_redo is not None
        assert _count(merged_redo, "IFCMATERIAL") == 2
        assert merged_redo == merged_diff
    finally:
        target.close()
        donor.close()


def test_issue_248_ifc2x3_presentation_style_and_distinct_colours():
    """#248: IFC2X3 IfcPresentationStyleAssignment deduplicates when equal, stays split when colour differs."""
    def make_2x3(tag: str, red: str) -> bytes:
        return _ifc2x3(
            "#1=IFCPERSON($,'U',$,$,$,$,$,$);\n"
            "#2=IFCORGANIZATION($,'O',$,$,$);\n"
            "#3=IFCPERSONANDORGANIZATION(#1,#2,$);\n"
            "#4=IFCAPPLICATION(#2,'1','T','T');\n"
            "#5=IFCOWNERHISTORY(#3,#4,$,.ADDED.,$,$,$,1700000000);\n"
            "#6=IFCCARTESIANPOINT((0.,0.,0.));\n"
            "#7=IFCAXIS2PLACEMENT3D(#6,$,$);\n"
            "#8=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);\n"
            "#9=IFCUNITASSIGNMENT((#8));\n"
            "#10=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-5,#7,$);\n"
            "#11=IFCPROJECT('0000000000000000000011',#5,'P',$,$,$,$,(#10),#9);\n"
            "#12=IFCLOCALPLACEMENT($,#7);\n"
            "#13=IFCBUILDING('0000000000000000000013',#5,'B',$,$,#12,$,$,.ELEMENT.,$,$,$);\n"
            f"#14=IFCRELAGGREGATES('{tag}000000000000000000014',#5,$,$,#11,(#13));\n"
            "#17=IFCLOCALPLACEMENT(#12,#7);\n"
            f"#15=IFCWALL('{tag}000000000000000000015',#5,'W',$,$,#17,$,$);\n"
            f"#16=IFCRELCONTAINEDINSPATIALSTRUCTURE('{tag}000000000000000000016',#5,$,$,(#15),#13);\n"
            f"#20=IFCCOLOURRGB($,{red},0.5,0.5);\n"
            "#21=IFCSURFACESTYLERENDERING(#20,0.,$,$,$,$,$,$,.NOTDEFINED.);\n"
            "#22=IFCSURFACESTYLE('Concrete',.BOTH.,(#21));\n"
            "#23=IFCPRESENTATIONSTYLEASSIGNMENT((#22));\n"
            "#24=IFCSTYLEDITEM($,(#23),$);\n"
            "#25=IFCSTYLEDREPRESENTATION(#10,'Style','Material',(#24));\n"
            "#30=IFCMATERIAL('Concrete');\n"
            "#31=IFCMATERIALDEFINITIONREPRESENTATION($,$,(#25),#30);\n"
            "#32=IFCGENERALMATERIALPROPERTIES(#30,$,$,2400.);\n"
            f"#33=IFCRELASSOCIATESMATERIAL('{tag}000000000000000000033',#5,$,$,(#15),#30);\n"
        )

    report_eq, merged_eq = _merge_bytes(make_2x3("1", "0.5"), make_2x3("2", "0.5"))
    assert report_eq["conflict"] is None
    assert merged_eq is not None
    assert _count(merged_eq, "IFCPRESENTATIONSTYLEASSIGNMENT") == 1
    assert _count(merged_eq, "IFCSURFACESTYLE") == 1
    assert _count(merged_eq, "IFCCOLOURRGB") == 1
    assert _count(merged_eq, "IFCMATERIAL") == 1
    assert _count(merged_eq, "IFCMATERIALDEFINITIONREPRESENTATION") == 1
    assert _count(merged_eq, "IFCGENERALMATERIALPROPERTIES") == 1
    _validate_ifcopenshell(merged_eq)

    report_ne, merged_ne = _merge_bytes(make_2x3("1", "0.5"), make_2x3("2", "0.51"))
    assert report_ne["conflict"] is None
    assert merged_ne is not None
    assert _count(merged_ne, "IFCPRESENTATIONSTYLEASSIGNMENT") == 2
    assert _count(merged_ne, "IFCSURFACESTYLE") == 2
    assert _count(merged_ne, "IFCCOLOURRGB") == 2
    assert _count(merged_ne, "IFCMATERIAL") == 2
    assert _count(merged_ne, "IFCMATERIALDEFINITIONREPRESENTATION") == 2
    _validate_ifcopenshell(merged_ne)


def base_ifc(tag: str, units: str, extra: str, shape_ref: str = "$") -> bytes:
    return _ifc4(
        "#1=IFCPROJECT('0000000000000000000001',$,'P',$,$,$,$,(#2),#3);\n"
        "#2=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-5,#4,$);\n"
        f"#3=IFCUNITASSIGNMENT(({units}));\n"
        "#4=IFCAXIS2PLACEMENT3D(#6,$,$);\n"
        "#6=IFCCARTESIANPOINT((0.,0.,0.));\n"
        "#7=IFCLOCALPLACEMENT($,#4);\n"
        "#20=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);\n"
        "#10=IFCBUILDING('0000000000000000000010',$,'House',$,$,#7,$,$,.ELEMENT.,$,$,$);\n"
        f"#13=IFCRELAGGREGATES('{tag}000000000000000000013',$,$,$,#1,(#10));\n"
        "#17=IFCLOCALPLACEMENT(#7,#4);\n"
        f"#14=IFCWALL('{tag}000000000000000000014',$,'Wall',$,$,#17,{shape_ref},$,$);\n"
        f"#15=IFCRELCONTAINEDINSPATIALSTRUCTURE('{tag}000000000000000000015',$,$,$,(#14),#10);\n"
        + extra
    )


def test_issue_249_cancelled_temperature_shifts_preserve_implicit_readings():
    def model(tag: str, base: str, *shifts: str) -> bytes:
        unit = 22
        rows = [f"#22=IFCSIUNIT(*,.THERMODYNAMICTEMPERATUREUNIT.,$,.{base}.);"]
        if shifts:
            rows.append("#21=IFCDIMENSIONALEXPONENTS(0,0,0,0,1,0,0);")
        for shift in shifts:
            rows.append(f"#{unit+1}=IFCMEASUREWITHUNIT(IFCTHERMODYNAMICTEMPERATUREMEASURE(1.),#{unit});")
            rows.append(
                f"#{unit+2}=IFCCONVERSIONBASEDUNITWITHOFFSET(#21,.THERMODYNAMICTEMPERATUREUNIT.,"
                f"'Shift {unit+2}',#{unit+1},{shift});"
            )
            unit += 2
        return base_ifc(
            tag, f"#20,#{unit}", "\n".join(rows) + "\n"
            "#30=IFCPROPERTYSINGLEVALUE('Temperature',$,IFCTHERMODYNAMICTEMPERATUREMEASURE(300.),$);\n"
            f"#31=IFCPROPERTYSET('{tag}000000000000000000031',$,'P',$,(#30));\n"
            f"#32=IFCRELDEFINESBYPROPERTIES('{tag}000000000000000000032',$,$,$,(#14),#31);\n",
        )

    cancelled = model("1", "DEGREE_CELSIUS", "2.E18", "-2.E18")
    celsius = model("2", "DEGREE_CELSIUS")
    rounded = model("2", "KELVIN", "-256.")
    for data in (cancelled, celsius, rounded):
        _validate_ifcopenshell(data)
    for left, right in ((cancelled, rounded), (rounded, cancelled)):
        report, out = _merge_bytes(left, right)
        assert out is None
        assert report["conflict"]["kind"] == "incompatible_units"
        assert report["conflict"]["role"] == "THERMODYNAMICTEMPERATUREUNIT"
    for left, right in ((cancelled, celsius), (celsius, cancelled)):
        report, out = _merge_bytes(left, right)
        assert report["conflict"] is None
        assert out.count(b"IFCTHERMODYNAMICTEMPERATUREMEASURE(300.),$") == 2
        _validate_ifcopenshell(out)


def test_round1_review_regressions_units_and_dedup_express_valid():
    """Round-1 regression suite covering all 8 findings with full IfcOpenShell EXPRESS validation."""
    ifcopenshell = pytest.importorskip("ifcopenshell")

    # 1. Incompatible derived-unit dimensions (kg/m^3 vs kg/m^2 and s/m^3).
    t_kg_m3 = base_ifc(
        "1", "#20,#25",
        "#22=IFCSIUNIT(*,.MASSUNIT.,.KILO.,.GRAM.);\n"
        "#23=IFCDERIVEDUNITELEMENT(#22,1);\n"
        "#24=IFCDERIVEDUNITELEMENT(#20,-3);\n"
        "#25=IFCDERIVEDUNIT((#23,#24),.MASSDENSITYUNIT.,$);\n",
    )
    d_kg_m2 = base_ifc(
        "2", "#20,#25",
        "#22=IFCSIUNIT(*,.MASSUNIT.,.KILO.,.GRAM.);\n"
        "#23=IFCDERIVEDUNITELEMENT(#22,1);\n"
        "#24=IFCDERIVEDUNITELEMENT(#20,-2);\n"
        "#25=IFCDERIVEDUNIT((#23,#24),.MASSDENSITYUNIT.,$);\n",
    )
    rep, out = _merge_bytes(t_kg_m3, d_kg_m2)
    assert out is None and rep["conflict"]["kind"] == "incompatible_units"
    assert rep["conflict"]["role"] == "MASSDENSITYUNIT"

    t_user_kg = base_ifc(
        "1", "#20,#25",
        "#22=IFCSIUNIT(*,.MASSUNIT.,.KILO.,.GRAM.);\n"
        "#23=IFCDERIVEDUNITELEMENT(#22,1);\n"
        "#24=IFCDERIVEDUNITELEMENT(#20,-3);\n"
        "#25=IFCDERIVEDUNIT((#23,#24),.USERDEFINED.,'strength');\n",
    )
    d_user_s = base_ifc(
        "2", "#20,#25",
        "#22=IFCSIUNIT(*,.TIMEUNIT.,$,.SECOND.);\n"
        "#23=IFCDERIVEDUNITELEMENT(#22,1);\n"
        "#24=IFCDERIVEDUNITELEMENT(#20,-3);\n"
        "#25=IFCDERIVEDUNIT((#23,#24),.USERDEFINED.,'strength');\n",
    )
    rep, out = _merge_bytes(t_user_kg, d_user_s)
    assert out is None and rep["conflict"]["kind"] == "incompatible_units"
    assert rep["conflict"]["role"] == "USERDEFINED"

    # 2, 7, 8: IfcPropertyTableValue slots (5/6), STEP comments on $, and IfcTimeSeries.Unit.
    t_m_kg = base_ifc("1", "#20,#22", "#22=IFCSIUNIT(*,.MASSUNIT.,.KILO.,.GRAM.);\n")
    d_table_bad = base_ifc(
        "2", "#20",
        "#30=IFCPROPERTYTABLEVALUE('T',$,(IFCLENGTHMEASURE(5.)),(IFCMASSMEASURE(1.)),$,$,$,.LINEAR.);\n"
        "#31=IFCPROPERTYSET('2000000000000000000031',$,'P',$,(#30));\n"
        "#32=IFCRELDEFINESBYPROPERTIES('2000000000000000000032',$,$,$,(#14),#31);\n",
    )
    rep, out = _merge_bytes(t_m_kg, d_table_bad)
    assert out is None and rep["conflict"]["kind"] == "incompatible_units"
    assert rep["conflict"]["role"] == "MASSUNIT"

    d_table_ok = base_ifc(
        "2", "#20",
        "#29=IFCSIUNIT(*,.MASSUNIT.,$,.GRAM.);\n"
        "#30=IFCPROPERTYTABLEVALUE('T',$,(IFCLENGTHMEASURE(5.)),(IFCMASSMEASURE(1.)),$,$,#29,.LINEAR.);\n"
        "#31=IFCPROPERTYSET('2000000000000000000031',$,'P',$,(#30));\n"
        "#32=IFCRELDEFINESBYPROPERTIES('2000000000000000000032',$,$,$,(#14),#31);\n",
    )
    rep, out = _merge_bytes(t_m_kg, d_table_ok)
    assert rep["conflict"] is None and out is not None
    _validate_ifcopenshell(out)

    d_comment_omitted = base_ifc(
        "2", "#20",
        "#30=IFCQUANTITYWEIGHT('NetWeight',$,$/*unspecified*/,1.,$);\n"
        "#31=IFCELEMENTQUANTITY('2000000000000000000031',$,'Q',$,$,(#30));\n"
        "#32=IFCRELDEFINESBYPROPERTIES('2000000000000000000032',$,$,$,(#14),#31);\n",
    )
    rep, out = _merge_bytes(t_m_kg, d_comment_omitted)
    assert out is None and rep["conflict"]["kind"] == "incompatible_units"
    assert rep["conflict"]["role"] == "MASSUNIT"

    d_ts_explicit = base_ifc(
        "2", "#20",
        "#29=IFCSIUNIT(*,.MASSUNIT.,$,.GRAM.);\n"
        "#30=IFCTIMESERIESVALUE((IFCMASSMEASURE(1.)));\n"
        "#31=IFCREGULARTIMESERIES('Weight',$,'2025-01-01T00:00:00','2025-01-02T00:00:00',.CONTINUOUS.,.MEASURED.,$,#29,86400.,(#30));\n"
        "#43=IFCCLASSIFICATIONREFERENCE('https://example.org/','ABC','Class',$,$,$);\n"
        "#44=IFCEXTERNALREFERENCERELATIONSHIP($,$,#43,(#31));\n",
    )
    rep, out = _merge_bytes(t_m_kg, d_ts_explicit)
    assert rep["conflict"] is None and out is not None
    _validate_ifcopenshell(out)

    d_ts_omitted = base_ifc(
        "2", "#20",
        "#30=IFCTIMESERIESVALUE((IFCMASSMEASURE(1.)));\n"
        "#31=IFCREGULARTIMESERIES('Weight',$,'2025-01-01T00:00:00','2025-01-02T00:00:00',.CONTINUOUS.,.MEASURED.,$,$,86400.,(#30));\n"
        "#43=IFCCLASSIFICATIONREFERENCE('https://example.org/','ABC','Class',$,$,$);\n"
        "#44=IFCEXTERNALREFERENCERELATIONSHIP($,$,#43,(#31));\n",
    )
    rep, out = _merge_bytes(t_m_kg, d_ts_omitted)
    assert out is None and rep["conflict"]["kind"] == "incompatible_units"
    assert rep["conflict"]["role"] == "MASSUNIT"

    # 3. Tapering profile set usage keeps distinct ForProfileEndSet properties separate.
    def taper(tag: str, val: str) -> bytes:
        return base_ifc(
            tag, "#20",
            "#40=IFCMATERIAL('Oak',$,'wood');\n"
            "#74=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,1.,1.);\n"
            "#75=IFCMATERIALPROFILE($,$,#40,#74,$,$);\n"
            "#76=IFCMATERIALPROFILESET('Set',$,(#75),$);\n"
            "#77=IFCMATERIALPROFILE('End',$,#40,#74,$,$);\n"
            "#78=IFCMATERIALPROFILESET('End',$,(#77),$);\n"
            "#79=IFCMATERIALPROFILESETUSAGETAPERING(#76,$,$,#78,$);\n"
            f"#80=IFCPROPERTYSINGLEVALUE('Test',$,IFCREAL({val}),$);\n"
            "#81=IFCMATERIALPROPERTIES('P',$,(#80),#78);\n"
            f"#39=IFCRELASSOCIATESMATERIAL('{tag}000000000000000000039',$,$,$,(#14),#79);\n",
        )
    rep, out = _merge_bytes(taper("1", "0.1"), taper("2", "0.5"))
    assert rep["conflict"] is None and out is not None
    _validate_ifcopenshell(out)
    parsed = ifcopenshell.file.from_string(out.decode("utf-8"))
    vals = sorted(
        rel.RelatingMaterial.ForProfileEndSet.HasProperties[0].Properties[0].NominalValue.wrappedValue
        for rel in parsed.by_type("IfcRelAssociatesMaterial")
    )
    assert vals == [0.1, 0.5]

    # 4. Textured style and IfcIndexedTriangleTextureMap stay linked to the same texture ID.
    def uv(tag: str) -> bytes:
        return _ifc4(
            "#1=IFCPROJECT('0000000000000000000001',$,'P',$,$,$,$,(#2),#3);\n"
            "#2=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-5,#4,$);\n"
            "#3=IFCUNITASSIGNMENT((#20));\n"
            "#4=IFCAXIS2PLACEMENT3D(#6,$,$);\n"
            "#6=IFCCARTESIANPOINT((0.,0.,0.));\n"
            "#7=IFCLOCALPLACEMENT($,#4);\n"
            "#20=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);\n"
            "#10=IFCBUILDING('0000000000000000000010',$,'House',$,$,#7,$,$,.ELEMENT.,$,$,$);\n"
            f"#13=IFCRELAGGREGATES('{tag}000000000000000000013',$,$,$,#1,(#10));\n"
            "#17=IFCLOCALPLACEMENT(#7,#4);\n"
            f"#14=IFCWALL('{tag}000000000000000000014',$,'Wall',$,$,#17,#65,$,$);\n"
            f"#15=IFCRELCONTAINEDINSPATIALSTRUCTURE('{tag}000000000000000000015',$,$,$,(#14),#10);\n"
            "#50=IFCIMAGETEXTURE(.T.,.T.,$,$,$,'oak.png');\n"
            "#51=IFCSURFACESTYLEWITHTEXTURES((#50));\n"
            "#52=IFCSURFACESTYLE('Oak',.BOTH.,(#51));\n"
            "#53=IFCSTYLEDITEM(#61,(#52),$);\n"
            "#60=IFCCARTESIANPOINTLIST3D(((0.,0.,0.),(1.,0.,0.),(0.,1.,0.)));\n"
            "#61=IFCTRIANGULATEDFACESET(#60,$,.F.,((1,2,3)),$);\n"
            "#62=IFCTEXTUREVERTEXLIST(((0.,0.),(1.,0.),(0.,0.5)));\n"
            "#63=IFCINDEXEDTRIANGLETEXTUREMAP((#50),#61,#62,((1,2,3)));\n"
            "#64=IFCSHAPEREPRESENTATION(#2,'Body','Tessellation',(#61));\n"
            "#65=IFCPRODUCTDEFINITIONSHAPE($,$,(#64));\n"
        )
    rep, out = _merge_bytes(uv("1"), uv("2"))
    assert rep["conflict"] is None and out is not None
    _validate_ifcopenshell(out)
    parsed = ifcopenshell.file.from_string(out.decode("utf-8"))
    pairs = [
        (m.Maps[0].id(), m.MappedTo.StyledByItem[0].Styles[0].Styles[0].Textures[0].id())
        for m in parsed.by_type("IfcIndexedTriangleTextureMap")
    ]
    assert len(pairs) == 2 and all(x == y for x, y in pairs)

    # 5. External reference on property inside IfcMaterialProperties prevents detaching.
    ext_t = base_ifc(
        "1", "#20",
        "#40=IFCMATERIAL('Oak',$,'wood');\n"
        "#41=IFCPROPERTYSINGLEVALUE('Test',$,IFCREAL(0.9),$);\n"
        "#42=IFCMATERIALPROPERTIES('P',$,(#41),#40);\n"
        "#39=IFCRELASSOCIATESMATERIAL('1000000000000000000039',$,$,$,(#14),#40);\n",
    )
    ext_d = base_ifc(
        "2", "#20",
        "#40=IFCMATERIAL('Oak',$,'wood');\n"
        "#41=IFCPROPERTYSINGLEVALUE('Test',$,IFCREAL(0.9),$);\n"
        "#42=IFCMATERIALPROPERTIES('P',$,(#41),#40);\n"
        "#39=IFCRELASSOCIATESMATERIAL('2000000000000000000039',$,$,$,(#14),#40);\n"
        "#43=IFCCLASSIFICATIONREFERENCE('https://example.org/','ABC','Class',$,$,$);\n"
        "#44=IFCEXTERNALREFERENCERELATIONSHIP($,$,#43,(#41));\n",
    )
    rep, out = _merge_bytes(ext_t, ext_d)
    assert rep["conflict"] is None and out is not None
    _validate_ifcopenshell(out)
    parsed = ifcopenshell.file.from_string(out.decode("utf-8"))
    ext_counts = sorted(
        len(rel.RelatingMaterial.HasProperties[0].Properties[0].HasExternalReferences)
        for rel in parsed.by_type("IfcRelAssociatesMaterial")
    )
    assert ext_counts == [0, 1]

    # 6. EXPRESS SET deduplication prevents duplicate refs in IfcStyledItem.Styles.
    dup_t = base_ifc(
        "1", "#20",
        "#50=IFCCOLOURRGB($,0.8,0.7,0.6);\n"
        "#51=IFCSURFACESTYLERENDERING(#50,0.2,$,$,$,$,$,$,.MATT.);\n"
        "#52=IFCSURFACESTYLE('Oak',.BOTH.,(#51));\n"
        "#60=IFCSTYLEDITEM($,(#52),$);\n"
        "#61=IFCSTYLEDREPRESENTATION(#2,'Style','Material',(#60));\n",
    )
    dup_d = base_ifc(
        "2", "#20",
        "#50=IFCCOLOURRGB($,0.8,0.7,0.6);\n"
        "#51=IFCSURFACESTYLERENDERING(#50,0.2,$,$,$,$,$,$,.MATT.);\n"
        "#52=IFCSURFACESTYLE('Oak',.BOTH.,(#51));\n"
        "#59=IFCSURFACESTYLE('Oak',.BOTH.,(#51));\n"
        "#60=IFCSTYLEDITEM($,(#52,#59),$);\n"
        "#61=IFCSTYLEDREPRESENTATION(#2,'Style','Material',(#60));\n",
    )
    rep, out = _merge_bytes(dup_t, dup_d)
    assert rep["conflict"] is None and out is not None
    _validate_ifcopenshell(out)
    parsed = ifcopenshell.file.from_string(out.decode("utf-8"))
    for item in parsed.by_type("IfcStyledItem"):
        ids = [s.id() for s in item.Styles]
        assert len(ids) == len(set(ids))


def test_round2_review_regressions_express_valid():
    """Round-2 regression suite covering all 4 findings with full IfcOpenShell EXPRESS validation."""
    ifcopenshell = pytest.importorskip("ifcopenshell")

    # 1a & 1b: Two equal donor textures (two distinct UVs, and mapped + unmapped) keep distinct bindings.
    uv_t = base_ifc(
        "1", "#20",
        "#50=IFCIMAGETEXTURE(.T.,.T.,$,$,$,'oak.png');\n"
        "#51=IFCSURFACESTYLEWITHTEXTURES((#50));\n"
        "#52=IFCSURFACESTYLE('Oak',.BOTH.,(#51));\n"
        "#53=IFCSTYLEDITEM(#61,(#52),$);\n"
        "#60=IFCCARTESIANPOINTLIST3D(((0.,0.,0.),(1.,0.,0.),(0.,1.,0.)));\n"
        "#61=IFCTRIANGULATEDFACESET(#60,$,.F.,((1,2,3)),$);\n"
        "#62=IFCTEXTUREVERTEXLIST(((0.,0.),(1.,0.),(0.,0.5)));\n"
        "#63=IFCINDEXEDTRIANGLETEXTUREMAP((#50),#61,#62,((1,2,3)));\n"
        "#64=IFCSHAPEREPRESENTATION(#2,'Body','Tessellation',(#61));\n"
        "#65=IFCPRODUCTDEFINITIONSHAPE($,$,(#64));\n",
        shape_ref="#65",
    )
    uv_two = base_ifc(
        "2", "#20",
        "#50=IFCIMAGETEXTURE(.T.,.T.,$,$,$,'oak.png');\n"
        "#70=IFCIMAGETEXTURE(.T.,.T.,$,$,$,'oak.png');\n"
        "#51=IFCSURFACESTYLEWITHTEXTURES((#50,#70));\n"
        "#52=IFCSURFACESTYLE('Oak',.BOTH.,(#51));\n"
        "#53=IFCSTYLEDITEM(#61,(#52),$);\n"
        "#60=IFCCARTESIANPOINTLIST3D(((0.,0.,0.),(1.,0.,0.),(0.,1.,0.)));\n"
        "#61=IFCTRIANGULATEDFACESET(#60,$,.F.,((1,2,3)),$);\n"
        "#62=IFCTEXTUREVERTEXLIST(((0.,0.),(1.,0.),(0.,0.5)));\n"
        "#63=IFCINDEXEDTRIANGLETEXTUREMAP((#50),#61,#62,((1,2,3)));\n"
        "#71=IFCTEXTUREVERTEXLIST(((0.,0.),(1.,0.),(0.,0.8)));\n"
        "#72=IFCINDEXEDTRIANGLETEXTUREMAP((#70),#61,#71,((1,2,3)));\n"
        "#64=IFCSHAPEREPRESENTATION(#2,'Body','Tessellation',(#61));\n"
        "#65=IFCPRODUCTDEFINITIONSHAPE($,$,(#64));\n",
        shape_ref="#65",
    )
    rep, out = _merge_bytes(uv_t, uv_two)
    assert rep["conflict"] is None and out is not None
    _validate_ifcopenshell(out)
    parsed = ifcopenshell.file.from_string(out.decode("utf-8"))
    face = parsed.by_guid("2000000000000000000014").Representation.Representations[0].Items[0]
    texs = face.StyledByItem[0].Styles[0].Styles[0].Textures
    uvs = [sorted(m.TexCoords.TexCoordsList[-1][-1] for m in face.HasTextures if t in m.Maps) for t in texs]
    assert uvs == [[0.5], [0.8]]

    uv_one = base_ifc(
        "2", "#20",
        "#50=IFCIMAGETEXTURE(.T.,.T.,$,$,$,'oak.png');\n"
        "#70=IFCIMAGETEXTURE(.T.,.T.,$,$,$,'oak.png');\n"
        "#51=IFCSURFACESTYLEWITHTEXTURES((#50,#70));\n"
        "#52=IFCSURFACESTYLE('Oak',.BOTH.,(#51));\n"
        "#53=IFCSTYLEDITEM(#61,(#52),$);\n"
        "#60=IFCCARTESIANPOINTLIST3D(((0.,0.,0.),(1.,0.,0.),(0.,1.,0.)));\n"
        "#61=IFCTRIANGULATEDFACESET(#60,$,.F.,((1,2,3)),$);\n"
        "#62=IFCTEXTUREVERTEXLIST(((0.,0.),(1.,0.),(0.,0.5)));\n"
        "#63=IFCINDEXEDTRIANGLETEXTUREMAP((#50),#61,#62,((1,2,3)));\n"
        "#64=IFCSHAPEREPRESENTATION(#2,'Body','Tessellation',(#61));\n"
        "#65=IFCPRODUCTDEFINITIONSHAPE($,$,(#64));\n",
        shape_ref="#65",
    )
    rep, out = _merge_bytes(uv_t, uv_one)
    assert rep["conflict"] is None and out is not None
    _validate_ifcopenshell(out)
    parsed = ifcopenshell.file.from_string(out.decode("utf-8"))
    face = parsed.by_guid("2000000000000000000014").Representation.Representations[0].Items[0]
    texs = face.StyledByItem[0].Styles[0].Styles[0].Textures
    uvs = [sorted(m.TexCoords.TexCoordsList[-1][-1] for m in face.HasTextures if t in m.Maps) for t in texs]
    assert uvs == [[0.5], []]

    # 2. Deeply nested (33) IfcComplexProperty fails closed and preserves donor external reference.
    def deep_mat(tag: str, with_ext: bool) -> bytes:
        lines = [
            "#40=IFCMATERIAL('Oak',$,'wood');",
            "#100=IFCPROPERTYSINGLEVALUE('Leaf',$,IFCREAL(0.9),$);",
        ]
        for i in range(33):
            lines.append(f"#{101 + i}=IFCCOMPLEXPROPERTY('C{i}',$,'U',(#{100 + i}));")
        lines.append("#200=IFCMATERIALPROPERTIES('P',$,(#133),#40);")
        lines.append(f"#201=IFCRELASSOCIATESMATERIAL('{tag}000000000000000000201',$,$,$,(#14),#40);")
        if with_ext:
            lines.append("#202=IFCCLASSIFICATIONREFERENCE('https://example.org/','A','C',$,$,$);")
            lines.append("#203=IFCEXTERNALREFERENCERELATIONSHIP($,$,#202,(#100));")
        return base_ifc(tag, "#20", "\n".join(lines) + "\n")

    rep, out = _merge_bytes(deep_mat("1", False), deep_mat("2", True))
    assert rep["conflict"] is None and out is not None
    _validate_ifcopenshell(out)
    parsed = ifcopenshell.file.from_string(out.decode("utf-8"))
    rel = next(r for r in parsed.by_type("IfcRelAssociatesMaterial") if r.RelatedObjects[0].GlobalId.startswith("2"))
    prop = rel.RelatingMaterial.HasProperties[0].Properties[0]
    while prop.is_a("IfcComplexProperty"):
        prop = prop.HasProperties[0]
    assert len(prop.HasExternalReferences) == 1

    # 3. IfcDerivedProfileDef parent with IfcProfileProperties stays intact after merge.
    def derived_profile(tag: str, with_props: bool) -> bytes:
        extra = (
            "#94=IFCPROPERTYSINGLEVALUE('Test2',$,IFCREAL(0.5),$);\n"
            "#95=IFCPROFILEPROPERTIES('EndProperties',$,(#94),#74);\n"
            if with_props else ""
        )
        return base_ifc(
            tag, "#20",
            "#40=IFCMATERIAL('Oak',$,'wood');\n"
            "#74=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,1.,1.);\n"
            "#75=IFCMATERIALPROFILE($,$,#40,#74,$,$);\n"
            "#76=IFCMATERIALPROFILESET('Set',$,(#75),$);\n"
            "#91=IFCCARTESIANPOINT((0.,0.));\n"
            "#92=IFCCARTESIANTRANSFORMATIONOPERATOR2D($,$,#91,2.);\n"
            "#93=IFCDERIVEDPROFILEDEF(.AREA.,$,#74,#92,$);\n"
            "#77=IFCMATERIALPROFILE('End',$,#40,#93,$,$);\n"
            "#78=IFCMATERIALPROFILESET('End',$,(#77),$);\n"
            "#79=IFCMATERIALPROFILESETUSAGETAPERING(#76,$,$,#78,$);\n"
            f"#39=IFCRELASSOCIATESMATERIAL('{tag}000000000000000000039',$,$,$,(#14),#79);\n"
            + extra,
        )

    rep, out = _merge_bytes(derived_profile("1", False), derived_profile("2", True))
    assert rep["conflict"] is None and out is not None
    _validate_ifcopenshell(out)
    parsed = ifcopenshell.file.from_string(out.decode("utf-8"))
    rel = next(r for r in parsed.by_type("IfcRelAssociatesMaterial") if r.RelatedObjects[0].GlobalId.startswith("2"))
    names = [p.Name for p in rel.RelatingMaterial.ForProfileEndSet.MaterialProfiles[0].Profile.ParentProfile.HasProperties]
    assert names == ["EndProperties"]

    # 4. Explicit IfcRegularTimeSeries.Unit does not suppress TimeStep TIMEUNIT check.
    t_ms = base_ifc("1", "#20,#21", "#21=IFCSIUNIT(*,.TIMEUNIT.,.MILLI.,.SECOND.);\n")
    d_ts = base_ifc(
        "2", "#20",
        "#22=IFCSIUNIT(*,.MASSUNIT.,$,.GRAM.);\n"
        "#30=IFCTIMESERIESVALUE((IFCMASSMEASURE(1.)));\n"
        "#31=IFCREGULARTIMESERIES('Weight',$,'2025-01-01T00:00:00','2025-01-02T00:00:00',.CONTINUOUS.,.MEASURED.,$,#22,86400.,(#30));\n"
        "#43=IFCCLASSIFICATIONREFERENCE('https://example.org/','ABC','Class',$,$,$);\n"
        "#44=IFCEXTERNALREFERENCERELATIONSHIP($,$,#43,(#31));\n",
    )
    rep, out = _merge_bytes(t_ms, d_ts)
    assert out is None and rep["conflict"]["kind"] == "incompatible_units"
    assert rep["conflict"]["role"] == "TIMEUNIT"


def _merged_model(target: bytes, donor: bytes):
    ifcopenshell = pytest.importorskip("ifcopenshell")
    report, data = _merge_bytes(target, donor)
    assert report["conflict"] is None and data is not None
    _validate_ifcopenshell(data)
    return ifcopenshell.file.from_string(data.decode())


def _merged_walls(target: bytes, donor: bytes):
    model = _merged_model(target, donor)
    # Keep the IfcOpenShell file alive while callers follow inverse references.
    yield from sorted(model.by_type("IfcWall"), key=lambda wall: wall.GlobalId)


def _oak(tag: str, extra: str, shape: str = "$") -> bytes:
    return base_ifc(
        tag, "#20",
        f"#39=IFCRELASSOCIATESMATERIAL('{tag}000000000000000000039',$,$,$,(#14),#40);\n"
        "#40=IFCMATERIAL('Oak',$,'wood');\n" + extra, shape,
    )


def _both_orders(model):
    one, two = model("1"), model("2")
    _validate_ifcopenshell(one)
    _validate_ifcopenshell(two)
    yield one, two
    yield two, one


@pytest.mark.parametrize("left,right,enumeration", [
    ("#25,#20,#22", "#20,#22,#25", True),
    ("#22,#20,#25", "#25,#22,#20", False),
    ("#20,#25,#22", "#22,#25,#20", True),
    ("#25,#20", "#25,#20,#26", True),
    ("#25,#20,#22", "#20,#25", True),
    ("#22,#20,#25", "#25,#20", False),
    ("#25,#20,#22", "#20", False),
])
def test_explicit_density_uses_project_unit_in_any_assignment_order(left, right, enumeration):
    def model(tag):
        units = left if tag == "1" else right
        elements = "#23,#24" if tag == "1" else "#24,#23"
        extra = (
            "#22=IFCSIUNIT(*,.MASSUNIT.,.KILO.,.GRAM.);\n"
            "#23=IFCDERIVEDUNITELEMENT(#22,1);\n"
            "#24=IFCDERIVEDUNITELEMENT(#20,-3);\n"
            f"#25=IFCDERIVEDUNIT(({elements}),.MASSDENSITYUNIT.,$);\n"
        )
        if "#26" in units:
            extra += "#26=IFCSIUNIT(*,.TIMEUNIT.,$,.SECOND.);\n"
        if enumeration:
            extra += (
                "#41=IFCPROPERTYENUMERATION('Density',(IFCMASSDENSITYMEASURE(700.)),#25);\n"
                "#42=IFCPROPERTYENUMERATEDVALUE('Density',$,(IFCMASSDENSITYMEASURE(700.)),#41);\n"
                f"#51=IFCPROPERTYSET('{tag}000000000000000000051',$,'Pset_Panel{tag}',$,(#42));\n"
                f"#52=IFCRELDEFINESBYPROPERTIES('{tag}000000000000000000052',$,$,$,(#14),#51);\n"
            )
        else:
            extra += (
                f"#39=IFCRELASSOCIATESMATERIAL('{tag}000000000000000000039',$,$,$,(#14),#40);\n"
                "#40=IFCMATERIAL('Oak',$,'wood');\n"
                "#41=IFCPROPERTYSINGLEVALUE('Density',$,IFCMASSDENSITYMEASURE(700.),#25);\n"
                "#42=IFCMATERIALPROPERTIES('P',$,(#41),#40);\n"
            )
        return base_ifc(tag, units, extra)

    for target, donor in _both_orders(model):
        merged = _merged_model(target, donor)
        density, = merged.by_type("IfcDerivedUnit")
        assignment, = merged.by_type("IfcUnitAssignment")
        assert density in assignment.Units
        mass, = [u for u in merged.by_type("IfcSIUnit") if u.UnitType == "MASSUNIT"]
        assert (mass in assignment.Units) == ("#22" in left or "#22" in right)
        assert {e.Unit for e in density.Elements if e.Exponent == 1} == {mass}
        owner, = merged.by_type("IfcPropertyEnumeration" if enumeration else "IfcMaterial")
        for wall in merged.by_type("IfcWall"):
            if enumeration:
                prop = wall.IsDefinedBy[0].RelatingPropertyDefinition.HasProperties[0]
                assert prop.EnumerationReference == owner and owner.Unit == density
            else:
                assert wall.HasAssociations[0].RelatingMaterial == owner
                assert owner.HasProperties[0].Properties[0].Unit == density


@pytest.mark.parametrize("assign", ["1", ""])
def test_reuse_explicit_mass_across_enum_material_and_wall(assign):
    def model(tag):
        unit = "#22=IFCSIUNIT(*,.MASSUNIT.,.KILO.,.GRAM.);\n"
        rows = (
            "#41=IFCPROPERTYENUMERATION('Weight',(IFCMASSMEASURE(2.)),#22);\n"
            "#42=IFCPROPERTYENUMERATEDVALUE('Weight',$,(IFCMASSMEASURE(2.)),#41);\n"
            "#43=IFCPROPERTYSINGLEVALUE('Other',$,IFCMASSMEASURE(5.),#22);\n"
            f"#44=IFCPROPERTYSET('{tag}000000000000000000044',$,'P',$,(#42,#43));\n"
            f"#45=IFCRELDEFINESBYPROPERTIES('{tag}000000000000000000045',$,$,$,(#14),#44);\n"
            "#50=IFCMATERIAL('Oak',$,'wood');\n"
            "#51=IFCPROPERTYSINGLEVALUE('Weight',$,IFCMASSMEASURE(2.),#22);\n"
            "#52=IFCMATERIALPROPERTIES('P',$,(#51),#50);\n"
            f"#53=IFCRELASSOCIATESMATERIAL('{tag}000000000000000000053',$,$,$,(#14),#50);\n"
        )
        return base_ifc(tag, "#20,#22" if tag in assign else "#20", unit + rows if tag == "1" else rows + unit)

    for left, right in _both_orders(model):
        merged = _merged_model(left, right)
        enum, = merged.by_type("IfcPropertyEnumeration")
        material, = merged.by_type("IfcMaterial")
        assignment, = merged.by_type("IfcUnitAssignment")
        assert len(assignment.Units) == 1 + bool(assign)
        assert (enum.Unit in assignment.Units) == bool(assign)
        assert enum.Unit.Prefix == "KILO"
        assert material.HasProperties[0].Properties[0].Unit == enum.Unit
        assert len(merged.by_type("IfcSIUnit")) == 2
        for wall in merged.by_type("IfcWall"):
            assert wall.HasAssociations[0].RelatingMaterial == material
            props = {p.Name: p for p in wall.IsDefinedBy[0].RelatingPropertyDefinition.HasProperties}
            assert props["Weight"].EnumerationReference == enum
            assert props["Other"].Unit == enum.Unit

        if assign:
            # An explicit kilogram elsewhere does not supply a missing default.
            def implicit(data):
                if b"IFCUNITASSIGNMENT((#20))" in data:
                    return data.replace(b"IFCMASSMEASURE(5.),#22", b"IFCMASSMEASURE(5.),$")
                return data

            report, data = _merge_bytes(implicit(left), implicit(right))
            assert data is None and report["conflict"]["kind"] == "incompatible_units"
            assert report["conflict"]["role"] == "MASSUNIT"


@pytest.mark.parametrize("change", ["none", "thickness", "property", "external"])
def test_layer_assembly_matches_through_equal_material_copies(change):
    def assembly(tag, n, name, wall, thickness):
        return (
            f"#{n+1}=IFCMATERIALLAYER(#{n},{thickness},$,$,$,$,$);\n"
            f"#{n+2}=IFCMATERIALLAYERSET((#{n+1}),'Assembly {name}',$);\n"
            f"#{n+3}=IFCMATERIALLAYERSETUSAGE(#{n+2},.AXIS2.,.POSITIVE.,0.,$);\n"
            f"#{n+4}=IFCRELASSOCIATESMATERIAL('{tag}{n+4:021}',$,$,$,(#{wall}),#{n+3});\n"
        )

    def oak(n):
        return f"#{n}=IFCMATERIAL('Oak',$,'wood');\n"

    rows = (
        assembly("1", 40, "A", 60, "0.1") + assembly("1", 50, "B", 14, "0.1")
        + "#60=IFCWALL('1000000000000000000060',$,'Wall A',$,$,#7,$,$,$);\n"
    )
    if change == "property":
        rows += (
            "#61=IFCPROPERTYSINGLEVALUE('Finish',$,IFCLABEL('Gloss'),$);\n"
            "#62=IFCMATERIALPROPERTIES('P',$,(#61),#50);\n"
        )
    if change == "external":
        rows += (
            "#61=IFCCLASSIFICATIONREFERENCE('https://example.org/','B','Board',$,$,$);\n"
            "#62=IFCEXTERNALREFERENCERELATIONSHIP($,$,#61,(#50));\n"
        )
    thickness = "0.3" if change == "thickness" else "0.1"
    donor = base_ifc("2", "#20", oak(50) + assembly("2", 50, "B", 14, thickness))
    _validate_ifcopenshell(donor)
    for declarations in (oak(40) + oak(50), oak(50) + oak(40)):
        target = base_ifc("1", "#20", declarations + rows).replace(b"(#14),#10", b"(#14,#60),#10")
        _validate_ifcopenshell(target)
        merged = _merged_model(target, donor)
        expected = 2 if change == "none" else 3
        assert len(merged.by_type("IfcMaterialLayerSet")) == expected
        assert len(merged.by_type("IfcMaterialLayerSetUsage")) == expected
        assert len(merged.by_type("IfcMaterial")) == 2
        assert merged[43].ForLayerSet.MaterialLayers[0].Material == merged[40]
        assert merged[53].ForLayerSet.MaterialLayers[0].Material == merged[50]
        wall, = (w for w in merged.by_type("IfcWall") if w.GlobalId.startswith("2"))
        usage = wall.HasAssociations[0].RelatingMaterial
        assert (usage == merged[53]) == (change == "none")
        assert usage.ForLayerSet.LayerSetName == "Assembly B"
        layer, = usage.ForLayerSet.MaterialLayers
        assert layer.LayerThickness == float(thickness)
        if change in ("property", "external"):
            assert layer.Material == merged[40]
            if change == "property":
                assert merged[62].Material == merged[50]
            else:
                assert merged[62].RelatedResourceObjects == (merged[50],)


@pytest.mark.parametrize("first,second,size", [
    ("colour", "colour", 10),
    ("copies", "shading", 2),
    ("colour", "copies", 2),
    ("copies", "different", 2),
])
def test_palette_reuses_named_styles_across_equal_colours_and_shading(first, second, size):
    names = ["Oak", "Ash"] + [f"Wood{i}" for i in range(2, size)]

    def model(tag):
        mode = first if tag == "1" else second
        rows = []
        for i, name in enumerate(names):
            n = 100 + 10 * i
            colour = 100 if mode in ("colour", "shading") else n
            shade = 101 if mode == "shading" else n + 1
            transparency = "0.3" if mode == "different" and name == "Ash" else "$"
            rows.append(
                (f"#{n}=IFCCOLOURRGB($,0.5,0.5,0.5);\n" if colour == n else "")
                + (f"#{shade}=IFCSURFACESTYLESHADING(#{colour},{transparency});\n" if shade == n + 1 else "")
                + f"#{n+2}=IFCSURFACESTYLE('{name}',.BOTH.,(#{shade}));\n"
                f"#{n+3}=IFCSTYLEDITEM($,(#{n+2}),$);\n"
                f"#{n+4}=IFCSTYLEDREPRESENTATION(#2,'Style','Material',(#{n+3}));\n"
                f"#{n+5}=IFCMATERIALDEFINITIONREPRESENTATION($,$,(#{n+4}),#{n+6});\n"
                f"#{n+6}=IFCMATERIAL('{name}',$,'wood');\n"
            )
        if tag == "1":
            rows.reverse()
        return base_ifc(
            tag, "#20",
            f"#39=IFCRELASSOCIATESMATERIAL('{tag}000000000000000000039',$,$,$,(#14),#106);\n"
            + "".join(rows),
        )

    for target, donor in _both_orders(model):
        merged = _merged_model(target, donor)
        expected = sorted(names + (["Ash"] if second == "different" else []))
        materials = merged.by_type("IfcMaterial")
        assert sorted(m.Name for m in materials) == expected
        assert sorted(s.Name for s in merged.by_type("IfcSurfaceStyle")) == expected
        oak, = (m for m in materials if m.Name == "Oak")
        assert all(w.HasAssociations[0].RelatingMaterial == oak for w in merged.by_type("IfcWall"))
        for material in materials:
            rep, = material.HasRepresentation[0].Representations
            assert rep.Items[0].Styles[0].Name == material.Name


@pytest.mark.parametrize("nested", [False, True])
def test_material_density_stays_shared_with_its_wall(nested):
    def model(tag):
        prop = "#43" if nested else "#41"
        return _oak(
            tag,
            "#41=IFCPROPERTYSINGLEVALUE('Density',$,IFCMASSDENSITYMEASURE(700.),$);\n"
            f"#42=IFCMATERIALPROPERTIES('P',$,({prop}),#40);\n"
            f"#51=IFCPROPERTYSET('{tag}000000000000000000051',$,'Pset_Panel{tag}',$,(#41));\n"
            f"#52=IFCRELDEFINESBYPROPERTIES('{tag}000000000000000000052',$,$,$,(#14),#51);\n"
            + ("#43=IFCCOMPLEXPROPERTY('Outer',$,'U',(#41));\n" if nested else ""),
        )

    for left, right in _both_orders(model):
        for wall in _merged_walls(left, right):
            pset = wall.IsDefinedBy[0].RelatingPropertyDefinition
            assert pset.Name == "Pset_Panel" + wall.GlobalId[0]
            prop = wall.HasAssociations[0].RelatingMaterial.HasProperties[0].Properties[0]
            if nested:
                prop, = prop.HasProperties
            assert prop.PartOfPset == (pset,)
            assert prop == pset.HasProperties[0]


def test_material_keeps_aliases_between_equal_valued_nested_properties():
    # Both materials contain one shared and one private leaf. Which branches
    # share a leaf cannot be inferred from the values or inbound counts alone.
    def model(tag):
        middle, last = ("#41", "#45") if tag == "1" else ("#45", "#41")
        return _oak(
            tag,
            "#41=IFCPROPERTYSINGLEVALUE('Density',$,IFCREAL(700.),$);\n"
            "#42=IFCMATERIALPROPERTIES('P',$,(#43,#44,#46),#40);\n"
            "#43=IFCCOMPLEXPROPERTY('A',$,'U',(#41));\n"
            f"#44=IFCCOMPLEXPROPERTY('B',$,'U',({middle}));\n"
            "#45=IFCPROPERTYSINGLEVALUE('Density',$,IFCREAL(700.),$);\n"
            f"#46=IFCCOMPLEXPROPERTY('C',$,'U',({last}));\n",
        )

    for left, right in _both_orders(model):
        for wall in _merged_walls(left, right):
            mat = wall.HasAssociations[0].RelatingMaterial
            leaves = {p.Name: p.HasProperties[0] for p in mat.HasProperties[0].Properties}
            assert leaves["B"] != leaves["C"]
            assert leaves["A"] == leaves["B" if wall.GlobalId[0] == "1" else "C"]


def test_material_reuses_reordered_properties_bound_to_the_project_unit():
    def model(tag):
        properties = "#41,#42" if tag == "1" else "#42,#41"
        return _oak(
            tag,
            "#41=IFCPROPERTYSINGLEVALUE('Length',$,IFCLENGTHMEASURE(1.),#20);\n"
            "#42=IFCPROPERTYSINGLEVALUE('Height',$,IFCLENGTHMEASURE(2.),#20);\n"
            f"#43=IFCMATERIALPROPERTIES('P',$,({properties}),#40);\n",
        )

    for left, right in _both_orders(model):
        merged = _merged_model(left, right)
        material, = merged.by_type("IfcMaterial")
        unit, = merged.by_type("IfcUnitAssignment")[0].Units
        props, = material.HasProperties
        assert {p.Name: p.Unit for p in props.Properties} == {"Length": unit, "Height": unit}
        for wall in merged.by_type("IfcWall"):
            assert wall.HasAssociations[0].RelatingMaterial == material


def test_profile_outer_curve_keeps_its_own_style():
    def model(tag):
        colour = "1.,0.,0." if tag == "1" else "0.,0.,1."
        return base_ifc(
            tag, "#20",
            f"#39=IFCRELASSOCIATESMATERIAL('{tag}000000000000000000039',$,$,$,(#14),#44);\n"
            "#40=IFCMATERIAL('Oak',$,'wood');\n"
            "#41=IFCARBITRARYCLOSEDPROFILEDEF(.AREA.,$,#50);\n"
            "#42=IFCMATERIALPROFILE($,$,#40,#41,$,$);\n"
            "#43=IFCMATERIALPROFILESET('Panel',$,(#42),$);\n"
            "#44=IFCMATERIALPROFILESETUSAGE(#43,$,$);\n"
            "#50=IFCPOLYLINE((#51,#52,#53,#51));\n"
            "#51=IFCCARTESIANPOINT((0.,0.));\n"
            "#52=IFCCARTESIANPOINT((1.,0.));\n"
            "#53=IFCCARTESIANPOINT((0.,1.));\n"
            "#54=IFCSTYLEDITEM(#50,(#55),$);\n"
            "#55=IFCCURVESTYLE('Edge',$,$,#56,$);\n"
            f"#56=IFCCOLOURRGB($,{colour});\n",
        )

    for left, right in _both_orders(model):
        for wall in _merged_walls(left, right):
            panel = wall.HasAssociations[0].RelatingMaterial.ForProfileSet
            curve = panel.MaterialProfiles[0].Profile.OuterCurve
            item, = curve.StyledByItem
            colour = item.Styles[0].CurveColour
            expected = (1., 0., 0.) if wall.GlobalId[0] == "1" else (0., 0., 1.)
            assert (colour.Red, colour.Green, colour.Blue) == expected


@pytest.mark.parametrize("shared", ["face", "representation", "item", "private", "colour"])
def test_material_style_keeps_geometry_and_parent_representation(shared):
    def model(tag):
        item = "#61" if shared == "face" else "$"
        other = ""
        if shared in ("representation", "item"):
            rep = "#54" if shared == "representation" else "#58"
            other = (
                f"#56=IFCMATERIAL('Trim{tag}',$,$);\n"
                f"#57=IFCMATERIALDEFINITIONREPRESENTATION($,$,({rep}),#56);\n"
            )
            if shared == "item":
                other += "#58=IFCSTYLEDREPRESENTATION(#2,'Trim','Material',(#53));\n"
        if shared == "colour":
            other = (
                "#56=IFCSURFACESTYLESHADING(#50,0.5);\n"
                "#57=IFCSURFACESTYLE('Glass',.BOTH.,(#56));\n"
            )
        colour = "#50=IFCCOLOURRGB($,0.5,0.5,0.5);\n"
        return _oak(
            tag,
            (colour if tag == "1" else "")
            + "#51=IFCSURFACESTYLESHADING(#50,$);\n"
            "#52=IFCSURFACESTYLE('Oak',.BOTH.,(#51));\n"
            f"#53=IFCSTYLEDITEM({item},(#52),$);\n"
            "#54=IFCSTYLEDREPRESENTATION(#2,'Style','Material',(#53));\n"
            "#55=IFCMATERIALDEFINITIONREPRESENTATION($,$,(#54),#40);\n"
            "#60=IFCCARTESIANPOINTLIST3D(((0.,0.,0.),(1.,0.,0.),(0.,1.,0.)));\n"
            "#61=IFCTRIANGULATEDFACESET(#60,$,.F.,((1,2,3)),$);\n"
            "#64=IFCSHAPEREPRESENTATION(#2,'Body','Tessellation',(#61));\n"
            "#65=IFCPRODUCTDEFINITIONSHAPE($,$,(#64));\n" + other
            + (colour if tag == "2" else ""), "#65",
        )

    for left, right in _both_orders(model):
        merged = _merged_model(left, right)
        materials = merged.by_type("IfcMaterial")
        reuse = shared in ("private", "colour")
        assert len([m for m in materials if m.Name == "Oak"]) == (1 if reuse else 2)
        styles = merged.by_type("IfcSurfaceStyle")
        style, = (s for s in styles if s.Name == "Oak")
        if shared == "colour":
            glass, = (s for s in styles if s.Name == "Glass")
            assert glass.Styles[0].SurfaceColour == style.Styles[0].SurfaceColour
        for wall in merged.by_type("IfcWall"):
            mat = wall.HasAssociations[0].RelatingMaterial
            rep = mat.HasRepresentation[0].Representations[0]
            item, = rep.Items
            assert item.Styles == (style,)
            if shared == "face":
                face = wall.Representation.Representations[0].Items[0]
                assert item.Item == face and face.StyledByItem == (item,)
            elif not reuse:
                trim, = (m for m in materials if m.Name == "Trim" + wall.GlobalId[0])
                other = trim.HasRepresentation[0].Representations[0]
                assert (rep == other) == (shared == "representation")
                assert other.Items == (item,)


@pytest.mark.parametrize("oak_first", [False, True])
@pytest.mark.parametrize("change", [None, "image", "transform"])
def test_equal_unbound_textures_match_through_named_styles(oak_first, change):
    def model(tag):
        url = "walnut.png" if tag == "2" and change == "image" else "grain.png"
        transform = "#58" if tag == "2" and change == "transform" else "$"
        images = [f"#50=IFCIMAGETEXTURE(.T.,.T.,$,{transform},$,'{url}');\n"]
        extra = (
            "#51=IFCSURFACESTYLEWITHTEXTURES((#50));\n"
            "#52=IFCSURFACESTYLE('Oak',.BOTH.,(#51));\n"
            "#53=IFCSTYLEDITEM($,(#52),$);\n"
            "#54=IFCSTYLEDREPRESENTATION(#2,'Style','Material',(#53));\n"
            "#55=IFCMATERIALDEFINITIONREPRESENTATION($,$,(#54),#40);\n"
        )
        if transform != "$":
            extra += (
                "#57=IFCCARTESIANPOINT((0.5,0.));\n"
                "#58=IFCCARTESIANTRANSFORMATIONOPERATOR2D($,$,#57,1.);\n"
            )
        if tag == "1":
            images.append("#60=IFCIMAGETEXTURE(.T.,.T.,$,$,$,'grain.png');\n")
            if not oak_first:
                images.reverse()
            extra += (
                "#61=IFCSURFACESTYLEWITHTEXTURES((#60));\n"
                "#62=IFCSURFACESTYLE('Ash',.BOTH.,(#61));\n"
                "#63=IFCSTYLEDITEM($,(#62),$);\n"
                "#64=IFCSTYLEDREPRESENTATION(#2,'Style','Material',(#63));\n"
                "#65=IFCMATERIALDEFINITIONREPRESENTATION($,$,(#64),#66);\n"
                "#66=IFCMATERIAL('Ash',$,'wood');\n"
            )
        return _oak(tag, "".join(images) + extra)

    for left, right in _both_orders(model):
        merged = _merged_model(left, right)
        for kind in ("IfcMaterial", "IfcMaterialDefinitionRepresentation", "IfcSurfaceStyle"):
            assert len(merged.by_type(kind)) == (2 if change is None else 3)
        walls = sorted(merged.by_type("IfcWall"), key=lambda w: w.GlobalId)
        oak = [w.HasAssociations[0].RelatingMaterial for w in walls]
        assert len(set(oak)) == (1 if change is None else 2)
        for i, material in enumerate(oak):
            rep = material.HasRepresentation[0].Representations[0]
            style, = rep.Items[0].Styles
            texture, = style.Styles[0].Textures
            assert material.Name == style.Name == "Oak"
            assert texture.URLReference == ("walnut.png" if i and change == "image" else "grain.png")
            assert (texture.TextureTransform is not None) == (i == 1 and change == "transform")


@pytest.mark.parametrize("original,other", [
    ("#50,#51", "#50,#51"),
    ("#50,#51", "#50,#50"),
    ("#50,#51", "#50"),
    ("#50,#51", "#51,#50,#52"),
    ("#50,#52", "#52,#50"),
])
def test_texture_lists_keep_distinct_slots_and_repeated_references(original, other):
    urls = {"#50": "grain.png", "#51": "grain.png", "#52": "bump.png"}

    def model(tag):
        slots = original if tag == "1" else other
        images = "".join(
            f"{slot}=IFCIMAGETEXTURE(.T.,.T.,$,$,$,'{urls[slot]}');\n"
            for slot in sorted(set(slots.split(",")))
        )
        return _oak(
            tag,
            images + f"#53=IFCSURFACESTYLEWITHTEXTURES(({slots}));\n"
            "#54=IFCSURFACESTYLE('Oak',.BOTH.,(#53));\n"
            "#55=IFCSTYLEDITEM($,(#54),$);\n"
            "#56=IFCSTYLEDREPRESENTATION(#2,'Style','Material',(#55));\n"
            "#57=IFCMATERIALDEFINITIONREPRESENTATION($,$,(#56),#40);\n",
        )

    for left, right in _both_orders(model):
        merged = _merged_model(left, right)
        assert len(merged.by_type("IfcSurfaceStyle")) == (1 if other == original else 2)
        for wall in merged.by_type("IfcWall"):
            material = wall.HasAssociations[0].RelatingMaterial
            rep = material.HasRepresentation[0].Representations[0]
            textures = rep.Items[0].Styles[0].Styles[0].Textures
            slots = (original if wall.GlobalId[0] == "1" else other).split(",")
            assert len(set(textures)) == len(set(slots))
            assert [t.URLReference for t in textures] == [urls[slot] for slot in slots]


def test_material_representation_keeps_texture_and_layer_bindings():
    def model(tag, binding):
        return _oak(
            tag,
            "#50=IFCIMAGETEXTURE(.T.,.T.,$,#58,$,'oak.png');\n"
            "#51=IFCSURFACESTYLEWITHTEXTURES((#50));\n"
            "#52=IFCSURFACESTYLE('Oak',.BOTH.,(#51));\n"
            "#53=IFCSTYLEDITEM($,(#52),$);\n"
            "#54=IFCSTYLEDREPRESENTATION(#2,'Style','Material',(#53));\n"
            "#55=IFCMATERIALDEFINITIONREPRESENTATION($,$,(#54),#40);\n"
            "#57=IFCCARTESIANPOINT((0.,0.));\n"
            "#58=IFCCARTESIANTRANSFORMATIONOPERATOR2D($,$,#57,1.);\n"
            "#60=IFCCARTESIANPOINTLIST3D(((0.,0.,0.),(1.,0.,0.),(0.,1.,0.)));\n"
            "#61=IFCTRIANGULATEDFACESET(#60,$,.F.,((1,2,3)),$);\n"
            "#64=IFCSHAPEREPRESENTATION(#2,'Body','Tessellation',(#61));\n"
            "#65=IFCPRODUCTDEFINITIONSHAPE($,$,(#64));\n" + binding, "#65",
        )

    uv = (
        "#62=IFCTEXTUREVERTEXLIST(((0.,0.),(1.,0.),(0.,0.5)));\n"
        "#63=IFCINDEXEDTRIANGLETEXTUREMAP((#50),#61,#62,((1,2,3)));\n"
    )
    layer = "#56=IFCPRESENTATIONLAYERASSIGNMENT('MaterialLayer',$,(#58),$);\n"

    def styled_transform(tag):
        return model(
            tag,
            "#71=IFCCOLOURRGB($,0.5,0.5,0.5);\n"
            "#72=IFCSURFACESTYLESHADING(#71,$);\n"
            f"#73=IFCSURFACESTYLE('Style {tag}',.BOTH.,(#72));\n"
            "#74=IFCSTYLEDITEM(#58,(#73),$);\n",
        )

    for left, right in _both_orders(styled_transform):
        for wall in _merged_walls(left, right):
            mat = wall.HasAssociations[0].RelatingMaterial
            rep = mat.HasRepresentation[0].Representations[0]
            texture = rep.Items[0].Styles[0].Styles[0].Textures[0]
            item, = texture.TextureTransform.StyledByItem
            assert item.Styles[0].Name == "Style " + wall.GlobalId[0]

    for left, right, expected in [
        ("", uv, [([], [], []), ([True], [], [])]),
        (uv, "", [([True], [], []), ([], [], [])]),
        ("", layer, [([], [], []), ([], [], ["MaterialLayer"])]),
        ("#63=IFCTEXTURECOORDINATEGENERATOR((#50),'SPHERE',$);\n",
         "#63=IFCTEXTURECOORDINATEGENERATOR((#50),'COORD',$);\n",
         [([], ["SPHERE"], []), ([], ["COORD"], [])]),
    ]:
        bindings = []
        for wall in _merged_walls(model("1", left), model("2", right)):
            material = wall.HasAssociations[0].RelatingMaterial
            rep = material.HasRepresentation[0].Representations[0]
            texture = rep.Items[0].Styles[0].Styles[0].Textures[0]
            face = wall.Representation.Representations[0].Items[0]
            maps = [texture in mapping.Maps for mapping in face.HasTextures]
            modes = [m.Mode for m in texture.IsMappedBy if m.is_a("IfcTextureCoordinateGenerator")]
            layers = [item.Name for item in texture.TextureTransform.LayerAssignment]
            bindings.append((maps, modes, layers))
        assert bindings == expected


@pytest.mark.parametrize("converted,linked", [("2", "2"), ("2", ""), ("12", "2"), ("12", "12")])
def test_project_unit_union_preserves_explicit_units_and_external_bindings(converted, linked):
    # Tags select which files declare a conversion unit and which attach a classification.
    def model(tag):
        unit = "#32" if tag in converted else "#20"
        conversion = (
            "#30=IFCDIMENSIONALEXPONENTS(1,0,0,0,0,0,0);\n"
            "#31=IFCMEASUREWITHUNIT(IFCLENGTHMEASURE(1.),#20);\n"
            "#32=IFCCONVERSIONBASEDUNIT(#30,.LENGTHUNIT.,'metre',#31);\n"
        )
        classification = (
            f"#33=IFCCLASSIFICATIONREFERENCE('https://example.org/','{tag}','Class',$,$,$);\n"
            "#34=IFCEXTERNALREFERENCERELATIONSHIP($,$,#33,(#32));\n"
        )
        return base_ifc(
            tag, unit + (",#35" if tag == "2" else ""),
            (conversion if tag in converted else "")
            + (classification if tag in linked else "")
            + ("#35=IFCSIUNIT(*,.MASSUNIT.,.KILO.,.GRAM.);\n" if tag == "2" else "")
            + f"#36=IFCPROPERTYSINGLEVALUE('L{tag}',$,IFCLENGTHMEASURE(1.),{unit});\n"
            f"#37=IFCPROPERTYSET('{tag}000000000000000000037',$,'P',$,(#36));\n"
            f"#38=IFCRELDEFINESBYPROPERTIES('{tag}000000000000000000038',$,$,$,(#14),#37);\n",
        )

    one, two = model("1"), model("2")
    for target, donor, tag in [(one, two, "1"), (two, one, "2")]:
        merged = _merged_model(target, donor)
        units = {p.Name: p.Unit for p in merged.by_type("IfcPropertySingleValue")}
        assert units["L1"].is_a() == ("IfcConversionBasedUnit" if "1" in converted else "IfcSIUnit")
        assert units["L2"].is_a("IfcConversionBasedUnit")
        assert units["L1"] != units["L2"]
        assignment, = merged.by_type("IfcUnitAssignment")
        assert len(assignment.Units) == 2 and units["L" + tag] in assignment.Units
        assert {u.UnitType for u in assignment.Units} == {"LENGTHUNIT", "MASSUNIT"}
        links = merged.by_type("IfcExternalReferenceRelationship")
        assert sorted(r.RelatingReference.Identification for r in links) == list(linked)
        for link in links:
            assert link.RelatedResourceObjects == (units["L" + link.RelatingReference.Identification],)


@pytest.mark.parametrize("classified", ["12", "2", ""])
def test_unique_enumeration_respects_conversion_unit_bindings(classified):
    def model(tag):
        link = (
            f"#33=IFCCLASSIFICATIONREFERENCE('https://example.org/','ABC{tag}','Class',$,$,$);\n"
            "#34=IFCEXTERNALREFERENCERELATIONSHIP($,$,#33,(#32));\n"
        )
        return base_ifc(
            tag, "#32" if tag == "1" else "#32,#35",
            "#30=IFCDIMENSIONALEXPONENTS(1,0,0,0,0,0,0);\n"
            "#31=IFCMEASUREWITHUNIT(IFCLENGTHMEASURE(1.),#20);\n"
            "#32=IFCCONVERSIONBASEDUNIT(#30,.LENGTHUNIT.,'metre',#31);\n"
            + (link if tag in classified else "")
            + ("#35=IFCSIUNIT(*,.MASSUNIT.,.KILO.,.GRAM.);\n" if tag == "2" else "")
            + "#41=IFCPROPERTYENUMERATION('LengthValues',(IFCLENGTHMEASURE(1.),IFCLENGTHMEASURE(2.)),#32);\n"
            "#42=IFCPROPERTYENUMERATEDVALUE('Length',$,(IFCLENGTHMEASURE(1.)),#41);\n"
            f"#51=IFCPROPERTYSET('{tag}000000000000000000051',$,'Pset_Panel{tag}',$,(#42));\n"
            f"#52=IFCRELDEFINESBYPROPERTIES('{tag}000000000000000000052',$,$,$,(#14),#51);\n",
        )

    for left, right in _both_orders(model):
        if classified:
            report, data = _merge_bytes(left, right)
            assert data is None
            assert report["conflict"]["kind"] == "duplicate_unique"
            assert report["conflict"]["entity"] == 41
            assert report["conflict"]["holder"] == 41
            assert report["conflict"]["role"] == "IfcPropertyEnumeration.UR1"
        else:
            merged = _merged_model(left, right)
            enum, = merged.by_type("IfcPropertyEnumeration")
            assignment, = merged.by_type("IfcUnitAssignment")
            assert enum.Unit in assignment.Units
            for wall in merged.by_type("IfcWall"):
                prop = wall.IsDefinedBy[0].RelatingPropertyDefinition.HasProperties[0]
                assert prop.EnumerationReference == enum


@pytest.mark.parametrize("kind", ["layer", "document", "organization"])
def test_material_property_reference_keeps_resource_owner(kind):
    def model(tag):
        resource = {
            "layer": (
                "#50=IFCMATERIALLAYER($,0.1,$,'Veneer',$,$,$);\n"
                f"#51=IFCMATERIALLAYERSET((#50),'Panel {tag}',$);\n"
            ),
            "document": (
                "#50=IFCDOCUMENTREFERENCE('spec.pdf',$,'Product spec',$,$);\n"
                f"#51=IFCRELASSOCIATESDOCUMENT('{tag}000000000000000000051',$,$,$,(#14),#50);\n"
            ),
            "organization": (
                "#50=IFCORGANIZATION($,'Oak division',$,$,$);\n"
                f"#51=IFCORGANIZATION($,'Parent {tag}',$,$,$);\n"
                "#52=IFCORGANIZATIONRELATIONSHIP($,$,#51,(#50));\n"
            ),
        }[kind]
        return _oak(
            tag,
            "#41=IFCPROPERTYREFERENCEVALUE('Resource',$,$,#50);\n"
            "#42=IFCMATERIALPROPERTIES('P',$,(#43),#40);\n"
            "#43=IFCCOMPLEXPROPERTY('Outer',$,'Usage',(#41));\n" + resource,
        )

    one, two = model("1"), model("2")
    for left, right in [(one, two), (two, one)]:
        for wall in _merged_walls(left, right):
            tag = wall.GlobalId[0]
            mat, = (r.RelatingMaterial for r in wall.HasAssociations if r.is_a("IfcRelAssociatesMaterial"))
            ref = mat.HasProperties[0].Properties[0].HasProperties[0].PropertyReference
            if kind == "layer":
                assert ref.ToMaterialLayerSet[0].LayerSetName == f"Panel {tag}"
            elif kind == "document":
                assert ref.DocumentRefForObjects[0].RelatedObjects == (wall,)
            else:
                assert ref.IsRelatedBy[0].RelatingOrganization.Name == f"Parent {tag}"


@pytest.mark.parametrize("kind,first_shared", [
    ("direct", True), ("direct", False), ("parent", False), ("composite", False), ("component", False),
])
def test_material_profile_sharing_with_geometry(kind, first_shared):
    def model(tag, shared):
        profile = "#41"
        composite = "$"
        swept = "#41" if shared else "#49"
        extra = "" if shared else "#49=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,0.2,0.3);\n"
        if kind == "parent":
            profile = "#47"
            extra += (
                "#45=IFCCARTESIANPOINT((0.,0.));\n"
                "#46=IFCCARTESIANTRANSFORMATIONOPERATOR2D($,$,#45,2.);\n"
                "#47=IFCDERIVEDPROFILEDEF(.AREA.,$,#41,#46,$);\n"
            )
        elif kind in ("composite", "component"):
            profile = "#45"
            composite = "#47"
            if kind == "composite" and shared:
                swept = "#47"
            extra += (
                "#45=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,0.4,0.5);\n"
                "#46=IFCCIRCLEPROFILEDEF(.AREA.,$,$,0.1);\n"
                "#47=IFCCOMPOSITEPROFILEDEF(.AREA.,$,(#41,#46),$);\n"
            )
        return base_ifc(
            tag, "#20",
            f"#39=IFCRELASSOCIATESMATERIAL('{tag}000000000000000000039',$,$,$,(#14),#44);\n"
            "#40=IFCMATERIAL('Oak',$,'wood');\n"
            "#41=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,0.2,0.3);\n"
            f"#42=IFCMATERIALPROFILE($,$,#40,{profile},$,$);\n"
            f"#43=IFCMATERIALPROFILESET('Panel',$,(#42),{composite});\n"
            "#44=IFCMATERIALPROFILESETUSAGE(#43,$,$);\n"
            "#50=IFCDIRECTION((0.,0.,1.));\n"
            f"#51=IFCEXTRUDEDAREASOLID({swept},#4,#50,2.);\n"
            "#52=IFCSHAPEREPRESENTATION(#2,'Body','SweptSolid',(#51));\n"
            "#53=IFCPRODUCTDEFINITIONSHAPE($,$,(#52));\n"
            "#60=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,0.2,0.3);\n"
            "#61=IFCMATERIALPROFILE($,$,#40,#60,$,$);\n"
            "#62=IFCMATERIALPROFILESET('Private',$,(#61),$);\n" + extra, "#53",
        )

    one, two = model("1", first_shared), model("2", True)
    for left, right in [(one, two), (two, one)]:
        merged = _merged_model(left, right)
        assert len(merged.by_type("IfcMaterial")) == 1
        sets = merged.by_type("IfcMaterialProfileSet")
        assert sorted(s.Name for s in sets) == ["Panel", "Panel", "Private"]
        for wall in merged.by_type("IfcWall"):
            panel = wall.HasAssociations[0].RelatingMaterial.ForProfileSet
            profile = panel.MaterialProfiles[0].Profile
            swept = wall.Representation.Representations[0].Items[0].SweptArea
            if kind == "parent":
                profile = profile.ParentProfile
            elif kind == "composite":
                profile = panel.CompositeProfile
            elif kind == "component":
                profile, = (p for p in panel.CompositeProfile.Profiles if p.is_a("IfcRectangleProfileDef"))
            assert (profile == swept) == (first_shared or wall.GlobalId[0] == "2")


def test_material_reference_keeps_nested_inverse_properties():
    def model(tag, density):
        return _oak(
            tag,
            "#41=IFCPROPERTYREFERENCEVALUE('Veneer',$,$,#50);\n"
            "#42=IFCMATERIALPROPERTIES('P',$,(#41),#40);\n"
            "#50=IFCMATERIAL('Veneer',$,'wood');\n"
            "#51=IFCMATERIALPROPERTIES('P',$,(#52),#50);\n"
            f"#52=IFCPROPERTYSINGLEVALUE('Density',$,IFCREAL({density}.),$);\n",
        )

    densities = []
    for wall in _merged_walls(model("1", 700), model("2", 900)):
        oak = wall.HasAssociations[0].RelatingMaterial
        veneer = oak.HasProperties[0].Properties[0].PropertyReference
        densities.append(veneer.HasProperties[0].Properties[0].NominalValue.wrappedValue)
    assert densities == [700, 900]


@pytest.mark.parametrize("endpoints,inverse", [
    ("#44,#41", "PropertyDependsOn"),
    ("#41,#44", "PropertyForDependance"),
])
def test_material_property_dependency_keeps_both_endpoints(endpoints, inverse):
    props = (
        "#41=IFCPROPERTYSINGLEVALUE('Test',$,IFCREAL(0.9),$);\n"
        "#42=IFCMATERIALPROPERTIES('P',$,(#43),#40);\n"
        "#43=IFCCOMPLEXPROPERTY('Outer',$,'Usage',(#41));\n"
    )
    dependency = (
        "#44=IFCPROPERTYSINGLEVALUE('Source',$,IFCREAL(0.3),$);\n"
        f"#45=IFCPROPERTYDEPENDENCYRELATIONSHIP('D',$,{endpoints},'Source * 3');\n"
    )
    expressions = []
    for wall in _merged_walls(_oak("1", props), _oak("2", props + dependency)):
        mat = wall.HasAssociations[0].RelatingMaterial
        prop = mat.HasProperties[0].Properties[0].HasProperties[0]
        expressions.append([rel.Expression for rel in getattr(prop, inverse)])
    assert expressions == [[], ["Source * 3"]]


@pytest.mark.parametrize("columns,other,implicit", [
    ("(#32,#33)", "", False),
    ("(#32,#33)", "#36=IFCTABLE('Other',(#31),(#32,#33));\n", False),
    ("(#32,#33)", "#36=IFCTABLE('Other',(#31),$);\n", True),
    ("(#32,#32)", "#36=IFCTABLE('Other',(#31),(#32,#33));\n", True),
    ("(#33,#32)", "", True),
    ("(#32)", "", True),
    ("$", "", True),
])
def test_table_cell_units_by_position_and_owner(columns, other, implicit):
    kg = base_ifc("1", "#20,#22", "#22=IFCSIUNIT(*,.MASSUNIT.,.KILO.,.GRAM.);\n")
    table = base_ifc(
        "2", "#20",
        f"#30=IFCTABLE('Weights',(#31),{columns});\n"
        "#31=IFCTABLEROW((IFCLABEL('item, a'),/* , */IFCMASSMEASURE(12500.)),.F.);\n"
        "#32=IFCTABLECOLUMN('ID','Label',$,/* implicit */$,$);\n"
        "#33=IFCTABLECOLUMN('M','Mass',$,#34,$);\n"
        "#34=IFCSIUNIT(*,.MASSUNIT.,$,.GRAM.);\n" + other,
    )
    for left, right, side in [(kg, table, "donor"), (table, kg, "target")]:
        report, data = _merge_bytes(left, right)
        if implicit:
            assert data is None and report["conflict"]["kind"] == "incompatible_units"
            assert report["conflict"]["role"] == "MASSUNIT"
            assert report["conflict_side"] == side
        else:
            assert report["conflict"] is None and data is not None
            _validate_ifcopenshell(data)
            assert b"IFCMASSMEASURE(12500.)" in data
