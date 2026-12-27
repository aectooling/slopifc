"""Regression tests for wave 6 core edit bugs (#168, #151, #139, #136)."""

from __future__ import annotations

from functools import lru_cache
from itertools import count

import pytest
import slopifc
from slopifc import Enumeration as E, Ref, TypedValue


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


def _tetra_asset(height: float, *, rgba=(0.6, 0.5, 0.4, 1.0)) -> dict:
    asset = {
        "positions": [0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, height],
        "indices": [0, 2, 1, 0, 1, 3, 0, 3, 2, 1, 2, 3],
        "offsets": [0, 0],
        "closed": [1],
        "parts": [0],
        "groups": [0, 1],
    }
    if rgba is not None:
        asset.update({
            "materials": [0],
            "rgba": list(rgba),
            "material_flags": [1],
            "names": b"",
            "name_offsets": [0, 0],
        })
    else:
        asset.update({
            "materials": [-1],
            "name_offsets": [0],
        })
    return asset


# ------------------------------------------------------------------ #168


@pytest.mark.parametrize("schema", ["IFC4", "IFC2X3"])
def test_issue_168_replace_product_geometry_reclaims_old_mesh_and_style(schema: str):
    """#168: replace_product_geometry reclaims old mesh, styled item, and unshared styles."""
    with slopifc.create(schema, timestamp="2026-01-01T00:00:00Z") as model:
        boot = model.bootstrap(
            "P",
            spatial={"site": "S", "building": "B", "storey": "G"},
            owner={
                "person": "Test",
                "organization": "Org",
                "application": "App",
                "application_identifier": "app",
                "application_version": "1",
                "timestamp": 0,
            },
        ).created_ids.bootstrap
        placed = model.place_geometry(
            _tetra_asset(1.0),
            storey_id=boot.storey,
            name="Desk",
            ifc_class="IfcFurniture",
        )
        desk_id = placed.created_ids.row_ids[0]
        count_after_place = model.get_state().entity_count
        mesh_type = "IfcTriangulatedFaceSet" if schema != "IFC2X3" else "IfcFacetedBrep"
        assert len(model.by_type(mesh_type)) == 1
        assert len(model.by_type("IfcStyledItem")) == 1
        assert len(model.by_type("IfcSurfaceStyle")) == 1
        saved_after_place = model.save_buffered().bytes

        for height in (2.0, 3.0, 4.0):
            model.replace_product_geometry(desk_id, _tetra_asset(height))

        assert model.get_state().entity_count == count_after_place
        assert len(model.by_type(mesh_type)) == 1
        assert len(model.by_type("IfcStyledItem")) == 1
        assert len(model.by_type("IfcSurfaceStyle")) == 1
        assert len(model.by_type("IfcColourRgb")) == 1

        purged = model.purge_unreferenced()
        assert purged.removed_ids == ()

        saved_after_replace = model.save_buffered().bytes
        _validate_ifcopenshell(saved_after_replace)

        # Undo all 3 replacements restores exact placed bytes; redo restores replaced bytes.
        for _ in range(3):
            model.undo()
        assert model.save_buffered().bytes == saved_after_place
        for _ in range(3):
            model.redo()
        assert model.save_buffered().bytes == saved_after_replace


def test_issue_168_purge_unreferenced_styled_items_and_boolean_operands():
    """#168: purge_unreferenced removes orphaned styled items/meshes while keeping live, shared, and boolean-operand styles."""
    with slopifc.create("IFC4", timestamp="2026-01-01T00:00:00Z") as model:
        boot = model.bootstrap("P", spatial={"site": "S", "building": "B", "storey": "G"}).created_ids.bootstrap
        guid = slopifc.generate_global_id
        with model.transaction() as tx:
            new = lambda kind, **values: Ref(tx.create_typed(kind, **values))
            origin = new("IfcCartesianPoint", Coordinates=[0.0, 0.0, 0.0])
            axis = new("IfcAxis2Placement3D", Location=origin)
            z_dir = new("IfcDirection", DirectionRatios=[0.0, 0.0, 1.0])
            place = new("IfcLocalPlacement", RelativePlacement=axis)

            # Shared surface style used by BOTH a live mesh and an orphaned mesh.
            shared_rgb = new("IfcColourRgb", Red=0.6, Green=0.5, Blue=0.4)
            shared_rend = new("IfcSurfaceStyleRendering", SurfaceColour=shared_rgb, Transparency=0.0, ReflectanceMethod=E("NOTDEFINED"))
            shared_style = new("IfcSurfaceStyle", Name="Shared", Side=E("BOTH"), Styles=[shared_rend])

            live_pts = new("IfcCartesianPointList3D", CoordList=[[0.0, 0.0, 0.0], [1.0, 0.0, 0.0], [0.0, 1.0, 0.0], [0.0, 0.0, 1.0]])
            live_mesh = new("IfcTriangulatedFaceSet", Coordinates=live_pts, Closed=True, CoordIndex=[[1, 3, 2], [1, 2, 4], [1, 4, 3], [2, 3, 4]])
            live_si = new("IfcStyledItem", Item=live_mesh, Styles=[shared_style])
            live_rep = new("IfcShapeRepresentation", ContextOfItems=Ref(boot.body_context), RepresentationIdentifier="Body", RepresentationType="Tessellation", Items=[live_mesh])
            live_pds = new("IfcProductDefinitionShape", Representations=[live_rep])
            desk = new("IfcFurniture", GlobalId=guid(), Name="LiveDesk", ObjectPlacement=place, Representation=live_pds)
            new("IfcRelContainedInSpatialStructure", GlobalId=guid(), RelatedElements=[desk], RelatingStructure=Ref(boot.storey))

            # Orphaned mesh styled with BOTH a unique style and the shared style.
            orphan_rgb = new("IfcColourRgb", Red=0.9, Green=0.1, Blue=0.1)
            orphan_rend = new("IfcSurfaceStyleRendering", SurfaceColour=orphan_rgb, Transparency=0.0, ReflectanceMethod=E("NOTDEFINED"))
            orphan_style = new("IfcSurfaceStyle", Name="Orphan", Side=E("BOTH"), Styles=[orphan_rend])
            orphan_pts = new("IfcCartesianPointList3D", CoordList=[[0.0, 0.0, 0.0], [1.0, 0.0, 0.0], [0.0, 1.0, 0.0], [0.0, 0.0, 2.0]])
            orphan_mesh = new("IfcTriangulatedFaceSet", Coordinates=orphan_pts, Closed=True, CoordIndex=[[1, 3, 2], [1, 2, 4], [1, 4, 3], [2, 3, 4]])
            orphan_si = new("IfcStyledItem", Item=orphan_mesh, Styles=[orphan_style, shared_style])

            # Live IfcBooleanClippingResult whose FirstOperand carries a style.
            origin2d = new("IfcCartesianPoint", Coordinates=[0.0, 0.0])
            axis2d = new("IfcAxis2Placement2D", Location=origin2d)
            prof = new("IfcRectangleProfileDef", ProfileType=E("AREA"), Position=axis2d, XDim=1.0, YDim=0.3)
            solid = new("IfcExtrudedAreaSolid", SweptArea=prof, Position=axis, ExtrudedDirection=z_dir, Depth=3.0)
            plane = new("IfcPlane", Position=axis)
            halfspace = new("IfcHalfSpaceSolid", BaseSurface=plane, AgreementFlag=False)
            clipped = new("IfcBooleanClippingResult", Operator=E("DIFFERENCE"), FirstOperand=solid, SecondOperand=halfspace)
            clip_rgb = new("IfcColourRgb", Red=0.2, Green=0.4, Blue=0.8)
            clip_rend = new("IfcSurfaceStyleRendering", SurfaceColour=clip_rgb, Transparency=0.0, ReflectanceMethod=E("NOTDEFINED"))
            clip_style = new("IfcSurfaceStyle", Name="Clipped", Side=E("BOTH"), Styles=[clip_rend])
            clip_si = new("IfcStyledItem", Item=solid, Styles=[clip_style])
            clip_rep = new("IfcShapeRepresentation", ContextOfItems=Ref(boot.body_context), RepresentationIdentifier="Body", RepresentationType="Clipping", Items=[clipped])
            clip_pds = new("IfcProductDefinitionShape", Representations=[clip_rep])
            wall = new("IfcWall", GlobalId=guid(), Name="ClippedWall", ObjectPlacement=place, Representation=clip_pds)
            new("IfcRelContainedInSpatialStructure", GlobalId=guid(), RelatedElements=[wall], RelatingStructure=Ref(boot.storey))

        dry = model.purge_unreferenced(dry_run=True)
        res = model.purge_unreferenced()
        assert res.removed_ids == dry.removed_ids
        removed = set(res.removed_ids)
        for dead in (orphan_mesh, orphan_pts, orphan_si, orphan_style, orphan_rend, orphan_rgb):
            assert dead.express_id in removed
        # Live mesh, shared style, and boolean operand + style all survive.
        for alive in (live_mesh, live_si, shared_style, shared_rend, shared_rgb, solid, clipped, clip_si, clip_style, clip_rend, clip_rgb):
            assert alive.express_id not in removed
            assert model.by_id(alive.express_id) is not None

        _validate_ifcopenshell(model.save_buffered().bytes)

        # Now orphan the clipped boolean by replacing the wall's geometry and purging.
        model.replace_product_geometry(wall.express_id, _tetra_asset(1.5, rgba=None))
        model.purge_unreferenced()
        assert len(model.by_type("IfcBooleanClippingResult")) == 0
        assert len(model.by_type("IfcExtrudedAreaSolid")) == 0
        assert len(model.by_type("IfcStyledItem")) == 1  # only live_si remains
        _validate_ifcopenshell(model.save_buffered().bytes)


@pytest.mark.parametrize("indexed", [False, True])
def test_issue_168_mapped_replacement_reclaims_unshared_map_and_preserves_shared_map(indexed: bool):
    """#168 (round-1 finding 1): repeated mapped replacement keeps entity count flat while preserving shared maps."""
    with slopifc.create("IFC4", timestamp="2026-01-01T00:00:00Z") as model:
        boot = model.bootstrap(
            "P",
            spatial={"site": "S", "building": "B", "storey": "G"},
            owner={
                "person": "Test",
                "organization": "Org",
                "application": "App",
                "application_identifier": "app",
                "application_version": "1",
                "timestamp": 0,
            },
        ).created_ids.bootstrap
        placed = model.place_geometry(
            _tetra_asset(1.0),
            storey_id=boot.storey,
            name="Desk",
            ifc_class="IfcFurniture",
        )
        desk_id = placed.created_ids.row_ids[0]
        if indexed:
            model.prepare_reference_index()
        else:
            model.release_reference_index()

        count_after_first = None
        for height in (2.0, 3.0, 4.0):
            model.replace_product_geometry(
                desk_id,
                _tetra_asset(height),
                local_placement={"position": [1.0, 0.0, 0.0]},
            )
            if count_after_first is None:
                count_after_first = model.get_state().entity_count
            assert model.get_state().entity_count == count_after_first
            assert len(model.by_type("IfcTriangulatedFaceSet")) == 1
            assert len(model.by_type("IfcStyledItem")) == 1
            assert len(model.by_type("IfcSurfaceStyle")) == 1
            assert len(model.by_type("IfcRepresentationMap")) == 1

        assert model.purge_unreferenced().removed_ids == ()
        _validate_ifcopenshell(model.save_buffered().bytes)

        # Shared IfcRepresentationMap negative control: add a second product referencing the same map.
        rep_map = model.by_type("IfcRepresentationMap")[0]
        guid = slopifc.generate_global_id
        with model.transaction() as tx:
            new = lambda kind, **values: Ref(tx.create_typed(kind, **values))
            pt = new("IfcCartesianPoint", Coordinates=[0.0, 0.0, 0.0])
            ax = new("IfcAxis2Placement3D", Location=pt)
            lp = new("IfcLocalPlacement", RelativePlacement=ax)
            op = new("IfcCartesianTransformationOperator3D", LocalOrigin=pt)
            mi = new("IfcMappedItem", MappingSource=Ref(rep_map.id), MappingTarget=op)
            rep = new("IfcShapeRepresentation", ContextOfItems=Ref(boot.body_context), RepresentationIdentifier="Body", RepresentationType="MappedRepresentation", Items=[mi])
            pds = new("IfcProductDefinitionShape", Representations=[rep])
            other = new("IfcFurniture", GlobalId=guid(), Name="DeskCopy", ObjectPlacement=lp, Representation=pds)
            new("IfcRelContainedInSpatialStructure", GlobalId=guid(), RelatedElements=[other], RelatingStructure=Ref(boot.storey))

        model.replace_product_geometry(desk_id, _tetra_asset(5.0))
        # Shared map + its mesh + its styled item MUST survive for DeskCopy.
        assert model.by_id(rep_map.id) is not None
        assert len(model.by_type("IfcRepresentationMap")) == 1
        assert len(model.by_type("IfcTriangulatedFaceSet")) == 2
        assert len(model.by_type("IfcStyledItem")) == 2
        _validate_ifcopenshell(model.save_buffered().bytes)


@pytest.mark.parametrize("indexed", [False, True])
def test_issue_168_externally_referenced_styled_item_preserved_on_replacement(indexed: bool):
    """#168 (round-1 finding 3): replacement succeeds and preserves an externally referenced IfcStyledItem."""
    with slopifc.create("IFC4", timestamp="2026-01-01T00:00:00Z") as model:
        boot = model.bootstrap(
            "P",
            spatial={"site": "S", "building": "B", "storey": "G"},
            owner={
                "person": "Test",
                "organization": "Org",
                "application": "App",
                "application_identifier": "app",
                "application_version": "1",
                "timestamp": 0,
            },
        ).created_ids.bootstrap
        placed = model.place_geometry(
            _tetra_asset(1.0),
            storey_id=boot.storey,
            name="Desk",
            ifc_class="IfcFurniture",
        )
        desk_id = placed.created_ids.row_ids[0]
        styled_item = model.by_type("IfcStyledItem")[0]
        old_mesh_id = styled_item.Item.id

        with model.transaction() as tx:
            new = lambda kind, **values: Ref(tx.create_typed(kind, **values))
            mat = new("IfcMaterial", Name="Wood")
            srep = new("IfcStyledRepresentation", ContextOfItems=Ref(boot.model_context), RepresentationIdentifier="Style", RepresentationType="Style", Items=[Ref(styled_item.id)])
            new("IfcMaterialDefinitionRepresentation", Representations=[srep], RepresentedMaterial=mat)

        if indexed:
            model.prepare_reference_index()
        else:
            model.release_reference_index()

        before = model.save_buffered().bytes
        model.replace_product_geometry(desk_id, _tetra_asset(2.0, rgba=None))
        after = model.save_buffered().bytes

        assert model.by_id(styled_item.id) is not None
        assert model.by_id(old_mesh_id) is not None
        assert len(model.by_type("IfcTriangulatedFaceSet")) == 2
        assert len(model.by_type("IfcStyledItem")) == 1
        _validate_ifcopenshell(after)

        model.undo()
        assert model.save_buffered().bytes == before
        model.redo()
        assert model.save_buffered().bytes == after


# ------------------------------------------------------------------ #151


@pytest.mark.parametrize("indexed", [False, True])
def test_issue_151_remove_product_room_with_corresponding_and_parent_boundary(indexed: bool):
    """#151: remove_product removes an IFC4 room and clears partner CorrespondingBoundary and child ParentBoundary."""
    with slopifc.create("IFC4", timestamp="2026-01-01T00:00:00Z") as model:
        storey = Ref(model.bootstrap("P", spatial={"site": "S", "building": "B", "storey": "G"}).created_ids.bootstrap.storey)
        with model.transaction() as tx:
            new = lambda kind, **values: Ref(tx.create_typed(kind, GlobalId=slopifc.generate_global_id(), **values))
            rooms = [new("IfcSpace", Name=name, CompositionType=E("ELEMENT")) for name in ("Office", "Corridor")]
            new("IfcRelAggregates", RelatingObject=storey, RelatedObjects=rooms)
            wall = new("IfcWall", Name="Partition")
            window = new("IfcWindow", Name="Transom")
            new("IfcRelContainedInSpatialStructure", RelatedElements=[wall, window], RelatingStructure=storey)
            sides = [
                new(
                    "IfcRelSpaceBoundary2ndLevel",
                    Name="2ndLevel",
                    Description="2a",
                    RelatingSpace=room,
                    RelatedBuildingElement=wall,
                    PhysicalOrVirtualBoundary=E("PHYSICAL"),
                    InternalOrExternalBoundary=E("INTERNAL"),
                )
                for room in rooms
            ]
            child = new(
                "IfcRelSpaceBoundary2ndLevel",
                Name="Child",
                Description="2a",
                RelatingSpace=rooms[1],
                RelatedBuildingElement=window,
                PhysicalOrVirtualBoundary=E("PHYSICAL"),
                InternalOrExternalBoundary=E("INTERNAL"),
                ParentBoundary=sides[0],
            )
            tx.stage_attributes([
                (sides[0].express_id, 10, sides[1]),
                (sides[1].express_id, 10, sides[0]),
            ])

        if indexed:
            model.prepare_reference_index()
        else:
            model.release_reference_index()

        before_bytes = model.save_buffered().bytes
        dry = model.remove_product(rooms[0].express_id, dry_run=True)
        assert set(dry.removed_ids) == {rooms[0].express_id, sides[0].express_id}
        assert sides[1].express_id in dry.updated_ids
        assert child.express_id in dry.updated_ids

        actual = model.remove_product(rooms[0].express_id)
        assert actual.removed_ids == dry.removed_ids
        assert actual.updated_ids == dry.updated_ids

        partner = model.by_id(sides[1].express_id)
        assert partner.CorrespondingBoundary is None
        child_after = model.by_id(child.express_id)
        assert child_after.ParentBoundary is None

        after_bytes = model.save_buffered().bytes
        _validate_ifcopenshell(after_bytes)

        # Undo/redo round-trip.
        model.undo()
        assert model.save_buffered().bytes == before_bytes
        assert model.by_id(sides[1].express_id).CorrespondingBoundary.id == sides[0].express_id
        model.redo()
        assert model.save_buffered().bytes == after_bytes
        assert model.by_id(sides[1].express_id).CorrespondingBoundary is None

        # Removing both rooms in sequence after undo also cleans up cleanly.
        model.undo()
        r1 = model.remove_product(rooms[0].express_id)
        assert {rooms[0].express_id, sides[0].express_id} == set(r1.removed_ids)
        r2 = model.remove_product(rooms[1].express_id)
        assert {rooms[1].express_id, sides[1].express_id, child.express_id} <= set(r2.removed_ids)
        assert len(model.by_type("IfcRelSpaceBoundary2ndLevel")) == 0
        _validate_ifcopenshell(model.save_buffered().bytes)


# ------------------------------------------------------------------ #139


def test_issue_139_typed_value_on_empty_property_and_plain_values_in_set_property_values():
    """#139: set_property honors TypedValue on empty property; set_property_values accepts plain values;
    ReferencedEntityError names referrers; remove_relationship_member supports resource-level relationships."""
    with slopifc.create("IFC4", timestamp="2026-01-01T00:00:00Z") as model:
        model.bootstrap("P")
        guid = slopifc.generate_global_id
        with model.transaction() as tx:
            new = lambda kind, **values: Ref(tx.create_typed(kind, **values))
            pump = new("IfcPump", GlobalId=guid(), Name="Pump")
            full = new("IfcPropertySingleValue", Name="Full", NominalValue=TypedValue("IfcIdentifier", "A"))
            empty = new("IfcPropertySingleValue", Name="Empty")
            count = new("IfcPropertySingleValue", Name="Count", NominalValue=TypedValue("IfcInteger", 1))
            flag = new("IfcPropertySingleValue", Name="Flag", NominalValue=TypedValue("IfcBoolean", False))
            length = new("IfcPropertySingleValue", Name="Length", NominalValue=TypedValue("IfcLengthMeasure", 1.5))
            pset = new("IfcPropertySet", GlobalId=guid(), Name="Set", HasProperties=[full, empty, count, flag, length])
            new("IfcRelDefinesByProperties", GlobalId=guid(), RelatedObjects=[pump], RelatingPropertyDefinition=pset)
            manual = new("IfcDocumentInformation", Identification="M-1", Name="Manual")
            code = new("IfcClassificationReference", Identification="A.1", Name="Manuals")
            other = new("IfcDocumentInformation", Identification="M-2", Name="Other manual")
            link = new("IfcExternalReferenceRelationship", RelatingReference=code, RelatedResourceObjects=[manual, other])

        # 1. set_property with TypedValue on empty property honors the explicit TypedValue type.
        with pytest.raises(slopifc.IfcEditError) as exc_plain_empty:
            model.set_property(pump, "Set", "Empty", "B")
        assert exc_plain_empty.value.code == "property_type_change"

        model.set_property(pump, "Set", "Empty", TypedValue("IfcIdentifier", "B"))
        nv = model.by_id(empty.express_id).NominalValue
        assert isinstance(nv, TypedValue)
        assert nv.type_name == "IFCIDENTIFIER"
        assert nv.values == ("B",)

        # Wrong TypedValue on a non-empty property is still refused without convert=True.
        with pytest.raises(slopifc.IfcEditError) as exc_wrong_type:
            model.set_property(pump, "Set", "Full", TypedValue("IfcLabel", "D"))
        assert exc_wrong_type.value.code == "property_type_change"

        # 2. set_property_values / set_property_value accept plain Python values alongside TypedValue.
        model.set_property_values([
            {"products": [pump], "property_set": pset, "property": full, "value": "E"},
            {"products": [pump], "property_set": pset, "property": count, "value": 42},
            {"products": [pump], "property_set": pset, "property": flag, "value": True},
            {"products": [pump], "property_set": pset, "property": length, "value": 2.75},
        ])
        assert model.by_id(full.express_id).NominalValue == TypedValue("IFCIDENTIFIER", ("E",))
        assert model.by_id(count.express_id).NominalValue == TypedValue("IFCINTEGER", (42,))
        assert model.by_id(flag.express_id).NominalValue == TypedValue("IFCBOOLEAN", (True,))
        assert model.by_id(length.express_id).NominalValue == TypedValue("IFCLENGTHMEASURE", (2.75,))

        # TypedValue still works in set_property_value(s).
        model.set_property_value({"products": [pump], "property_set": pset, "property": full, "value": TypedValue("IfcIdentifier", "F")})
        assert model.by_id(full.express_id).NominalValue == TypedValue("IFCIDENTIFIER", ("F",))

        # Mismatched plain scalar is rejected cleanly.
        with pytest.raises(slopifc.IfcEditError) as exc_mismatch:
            model.set_property_values([{"products": [pump], "property_set": pset, "property": full, "value": 123}])
        assert exc_mismatch.value.code == "wrong_value_kind"

        # 3. delete() ReferencedEntityError string includes referrer ID and type.
        with pytest.raises(slopifc.ReferencedEntityError) as exc_ref:
            model.delete([manual])
        assert f"#{link.express_id}" in str(exc_ref.value)
        assert "IFCEXTERNALREFERENCERELATIONSHIP" in str(exc_ref.value)

        # 4. remove_relationship_member handles IfcExternalReferenceRelationship, enabling delete(manual).
        model.remove_relationship_member(link, manual)
        model.delete([manual])
        assert [r.id for r in model.by_id(link.express_id).RelatedResourceObjects] == [other.express_id]
        _validate_ifcopenshell(model.save_buffered().bytes)


# ------------------------------------------------------------------ #136


@pytest.mark.parametrize("indexed", [False, True])
@pytest.mark.parametrize("extra", ["nothing else", "template", "declares", "document", "classification"])
def test_issue_136_metadata_relations_edit_in_place_and_clean_remove_product(extra: str, indexed: bool):
    """#136: template/declares/document/classification relations do not force pset copies or block remove_product."""
    def build():
        model = slopifc.create("IFC4", timestamp="2026-01-01T00:00:00Z")
        # Keep IDs distinct within each model and stable across edit modes.
        project = model.bootstrap("Template", random_bytes=bytes(16)).created_ids.bootstrap.project
        ids = count(1)

        def guid():
            return slopifc.generate_global_id(next(ids).to_bytes(16, "big"))

        with model.transaction() as tx:
            new = lambda kind, **values: Ref(tx.create_typed(kind, **values))
            pump = new("IfcPump", GlobalId=guid(), Name="Pump")
            serial = new("IfcPropertySingleValue", Name="SerialNumber", NominalValue=TypedValue("IfcIdentifier", "OLD"))
            pset = new("IfcPropertySet", GlobalId=guid(), Name="Client_Asset", HasProperties=[serial])
            new("IfcRelDefinesByProperties", GlobalId=guid(), RelatedObjects=[pump], RelatingPropertyDefinition=pset)
            if extra == "template":
                field = new("IfcSimplePropertyTemplate", GlobalId=guid(), Name="SerialNumber", TemplateType=E("P_SINGLEVALUE"))
                template = new("IfcPropertySetTemplate", GlobalId=guid(), Name="Client_Asset", HasPropertyTemplates=[field])
                new("IfcRelDefinesByTemplate", GlobalId=guid(), RelatedPropertySets=[pset], RelatingTemplate=template)
            elif extra == "declares":
                new("IfcRelDeclares", GlobalId=guid(), RelatingContext=Ref(project), RelatedDefinitions=[pset])
            elif extra == "document":
                new("IfcRelAssociatesDocument", GlobalId=guid(), RelatedObjects=[pset], RelatingDocument=new("IfcDocumentReference", Name="Manual"))
            elif extra == "classification":
                new("IfcRelAssociatesClassification", GlobalId=guid(), RelatedObjects=[pset], RelatingClassification=new("IfcClassificationReference", Identification="A.1", Name="Class"))
        if indexed:
            model.prepare_reference_index()
        else:
            model.release_reference_index()
        return model, pump, pset, serial

    for scope in ("only-this", "shared"):
        model, pump, pset, _ = build()
        try:
            model.set_property(pump, "Client_Asset", "SerialNumber", "NEW", scope=scope)
            sets = {x.id: x.HasProperties[0].NominalValue.values[0] for x in model.by_type("IfcPropertySet")}
            assert sets == {pset.express_id: "NEW"}
            has = [x.RelatingPropertyDefinition.id for x in model.by_type("IfcRelDefinesByProperties")]
            assert has == [pset.express_id]
            if extra == "template":
                follows = [p.id for x in model.by_type("IfcRelDefinesByTemplate") for p in x.RelatedPropertySets]
                assert follows == [pset.express_id]
            _validate_ifcopenshell(model.save_buffered().bytes)
        finally:
            model.close()

    # set_property_values also edits in place.
    model, pump, pset, serial = build()
    try:
        model.set_property_values([{"products": [pump], "property_set": pset, "property": serial, "value": "NEW"}])
        sets = {x.id: x.HasProperties[0].NominalValue.values[0] for x in model.by_type("IfcPropertySet")}
        assert sets == {pset.express_id: "NEW"}
        _validate_ifcopenshell(model.save_buffered().bytes)
    finally:
        model.close()

    # remove_product deletes the pset and its property completely.
    model, pump, _, _ = build()
    try:
        before = model.save_buffered().bytes
        model.remove_product(pump)
        assert list(model.by_type("IfcPropertySet")) == []
        assert list(model.by_type("IfcPropertySingleValue")) == []
        after = model.save_buffered().bytes
        _validate_ifcopenshell(after)
        model.undo()
        assert model.save_buffered().bytes == before
        model.redo()
        assert model.save_buffered().bytes == after
    finally:
        model.close()


def test_issue_136_shared_pset_with_template_still_copies_on_write():
    """#136 negative control: two products (or product + type) sharing a templated pset still copy on write."""
    with slopifc.create("IFC4", timestamp="2026-01-01T00:00:00Z") as model:
        model.bootstrap("Shared")
        guid = slopifc.generate_global_id
        with model.transaction() as tx:
            new = lambda kind, **values: Ref(tx.create_typed(kind, **values))
            pump1 = new("IfcPump", GlobalId=guid(), Name="Pump1")
            pump2 = new("IfcPump", GlobalId=guid(), Name="Pump2")
            serial = new("IfcPropertySingleValue", Name="SerialNumber", NominalValue=TypedValue("IfcIdentifier", "OLD"))
            pset = new("IfcPropertySet", GlobalId=guid(), Name="Client_Asset", HasProperties=[serial])
            new("IfcRelDefinesByProperties", GlobalId=guid(), RelatedObjects=[pump1, pump2], RelatingPropertyDefinition=pset)
            field = new("IfcSimplePropertyTemplate", GlobalId=guid(), Name="SerialNumber", TemplateType=E("P_SINGLEVALUE"))
            template = new("IfcPropertySetTemplate", GlobalId=guid(), Name="Client_Asset", HasPropertyTemplates=[field])
            new("IfcRelDefinesByTemplate", GlobalId=guid(), RelatedPropertySets=[pset], RelatingTemplate=template)

        # only-this must split so pump2 stays OLD.
        model.set_property(pump1, "Client_Asset", "SerialNumber", "P1_NEW")
        assert len(model.by_type("IfcPropertySet")) == 2
        assert model.psets([pump1.express_id])[pump1.express_id]["Client_Asset"]["SerialNumber"] == "P1_NEW"
        assert model.psets([pump2.express_id])[pump2.express_id]["Client_Asset"]["SerialNumber"] == "OLD"
        _validate_ifcopenshell(model.save_buffered().bytes)

        # Undo and test scope="shared": edits original pset in place for both pumps!
        model.undo()
        model.set_property(pump1, "Client_Asset", "SerialNumber", "BOTH_NEW", scope="shared")
        assert len(model.by_type("IfcPropertySet")) == 1
        assert model.psets([pump1.express_id])[pump1.express_id]["Client_Asset"]["SerialNumber"] == "BOTH_NEW"
        assert model.psets([pump2.express_id])[pump2.express_id]["Client_Asset"]["SerialNumber"] == "BOTH_NEW"
        _validate_ifcopenshell(model.save_buffered().bytes)
