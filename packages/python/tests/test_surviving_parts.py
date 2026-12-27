"""Product removal reports direct parts and ports without deleting them (#169)."""

import pytest

import slopifc
from slopifc import Enumeration as E, Ref, edit


def storey(model):
    return model.bootstrap("P", spatial=dict(site="S", building="B", storey="G")).created_ids.bootstrap.storey


def test_nested_pipe_port_survives_single_removal_and_history():
    with slopifc.create("IFC4") as model:
        level = storey(model)
        guid = slopifc.generate_global_id
        with model.transaction() as tx:
            pipe = tx.create_typed("IfcPipeSegment", [
                guid(), None, "Pipe", None, None, None, None, None, E("RIGIDSEGMENT")])
            port = tx.create_typed("IfcDistributionPort", [
                guid(), None, "Inlet", None, None, None, None, E("SINK"), E("PIPE"), E("CHEMICAL")])
            nest = tx.create_typed("IfcRelNests", [guid(), None, None, None, Ref(pipe), [Ref(port)]])
            containment = tx.create_typed("IfcRelContainedInSpatialStructure", [
                guid(), None, None, None, [Ref(pipe)], Ref(level)])
        before = model.get_state()
        for dry in (True, False):
            with pytest.raises(edit.StaleRevisionError):
                model.remove_product(pipe, dry_run=dry, expected_revision=before.revision - 1)
            with pytest.raises(edit.ReferencedEntityError):
                model.remove_product(pipe, dry_run=dry, relationships=False)
        plan = model.remove_product(pipe, dry_run=True)
        assert not plan.applied and plan.surviving_part_ids == (port,)
        assert plan.removed_ids == (pipe, nest, containment) and plan.updated_ids == ()
        assert model.get_state().undo_count == before.undo_count and nest in model
        result = model.remove_product(pipe, expected_revision=plan.revision)
        assert result.applied and result.removed_ids == plan.removed_ids
        assert port in model and nest not in model and port not in result.change.touched_ids
        assert model.undo().surviving_part_ids is None
        assert nest in model and pipe in model
        model.redo()
        assert port in model and pipe not in model
    assert result.surviving_part_ids == (port,)
    assert result.to_json()["survivingPartIDs"] == [str(port)]


def test_cascade_reports_parts_of_a_removed_filling_only_when_its_own_link_is_lost():
    source = b"""ISO-10303-21;
HEADER;FILE_SCHEMA(('IFC4'));ENDSEC;DATA;
#1=IFCWALL('0000000000000000000001',$,'Host',$,$,$,$,$,$);
#2=IFCOPENINGELEMENT('0000000000000000000002',$,$,$,$,$,$,$,.OPENING.);
#3=IFCWALL('0000000000000000000003',$,'Filling',$,$,$,$,$,$);
#4=IFCWALL('0000000000000000000004',$,'Part',$,$,$,$,$,$);
#5=IFCRELVOIDSELEMENT('0000000000000000000005',$,$,$,#1,#2);
#6=IFCRELFILLSELEMENT('0000000000000000000006',$,$,$,#2,#3);
#7=IFCRELAGGREGATES('0000000000000000000007',$,$,$,#1,(#3));
#8=IFCRELAGGREGATES('0000000000000000000008',$,$,$,#3,(#4));
ENDSEC;END-ISO-10303-21;"""
    with slopifc.open_for_edit_bytes(source) as model:
        assert model.remove_product(1, dry_run=True).surviving_part_ids == (3,)
        plan = model.remove_product(1, dry_run=True, cascade_fillings=True)
        result = model.remove_product(1, cascade_fillings=True)
        assert plan.surviving_part_ids == result.surviving_part_ids == (4,)
        assert result.removed_ids == (1, 2, 3, 5, 6, 7, 8)


@pytest.mark.parametrize("columns, rows, count", [(4, 2, 25), (8, 4, 81)])
def test_generated_curtain_wall_reports_all_parts_and_filters_selected_ones(columns, rows, count):
    with slopifc.create("IFC4") as model:
        wall = model.execute_bim_command("create_curtain_wall", dict(
            storey_id=storey(model), start=(0, 0), end=(8, 0), base_z=0, height=4,
            columns=columns, rows=rows, mullion_width=0.05, mullion_depth=0.15,
            transom_height=0.05, panel_thickness=0.028, name="Front")).output
        owner = wall["curtain_wall_id"]
        parts = tuple(sorted(wall["member_ids"] + wall["plate_ids"]))
        assert len(parts) == count
        assert model.remove_product(parts[0], dry_run=True).surviving_part_ids == ()
        plan = model.remove_products([owner], dry_run=True)
        assert plan.surviving_part_ids == parts
        result = model.remove_products([owner])
        assert result.surviving_part_ids == parts
        assert all(part in model for part in parts)
        model.undo()
        mixed = [owner, parts[-1], parts[0]]
        preview = model.remove_products(mixed, dry_run=True)
        result = model.remove_products(reversed(mixed), expected_revision=preview.revision)
        assert preview.surviving_part_ids == result.surviving_part_ids == parts[1:-1]
        assert preview.removed_ids == result.removed_ids
        assert not set(parts[1:-1]).intersection(result.change.touched_ids)
        model.undo()
        all_removed = model.remove_products([owner, *parts])
        assert all_removed.surviving_part_ids == ()
        assert all_removed.to_json()["survivingPartIDs"] == []
        model.undo()
        cascade = model.remove_products([owner], cascade_parts=True, dry_run=True)
        assert cascade.removed_ids == all_removed.removed_ids and cascade.surviving_part_ids == ()
        published = model.remove_products(reversed(mixed), cascade_parts=True, expected_revision=cascade.revision)
        assert published.removed_ids == cascade.removed_ids and published.updated_ids == cascade.updated_ids
        assert all(part not in model for part in parts)
        model.undo()
        assert all(part in model for part in parts)


def test_gable_slabs_and_older_native_library(monkeypatch):
    with slopifc.create("IFC4") as model:
        roof = model.execute_bim_command("create_gable_roof", dict(
            storey_id=storey(model), ridge_start=(0, 3), ridge_end=(6, 3), span=4,
            eave_z=2.6, thickness=0.2, pitch_radians=0.5, name="Gable")).output
        owner = roof["roof_id"]
        slabs = (roof["slab1_id"], roof["slab2_id"])
        with monkeypatch.context() as old:
            features = edit.edit_features() & ~edit.abi.FEATURE_SURVIVING_PART_IDS
            old.setattr(edit, "edit_features", lambda: features)
            old.setattr(edit._lib, "slopifc_native_edit_result_surviving_part_ids", None)
            plan = model.remove_product(owner, dry_run=True)
            assert plan.surviving_part_ids is None and "survivingPartIDs" not in plan.to_json()
            assert model.remove_products([owner]).surviving_part_ids is None
            model.undo()
        assert model.remove_product(owner, dry_run=True).surviving_part_ids == slabs
        assert model.remove_product(owner).surviving_part_ids == slabs
        assert all(slab in model for slab in slabs)
        model.undo()
        with monkeypatch.context() as old:
            features = edit.edit_features() & ~edit.abi.FEATURE_CASCADE_PARTS
            old.setattr(edit, "edit_features", lambda: features)
            for dry in (True, False):
                with pytest.raises(edit.UnsupportedOperationError):
                    model.remove_product(owner, cascade_parts=True, dry_run=dry)
                with pytest.raises(edit.UnsupportedOperationError):
                    model.remove_products([owner], cascade_parts=True, dry_run=dry)
            assert model.remove_product(owner, dry_run=True).surviving_part_ids == slabs
        with pytest.raises(edit.IfcEditError):
            model.remove_product(owner, cascade_fillings=2)
        with pytest.raises(edit.IfcEditError):
            model.remove_products([owner], cascade_parts=True, relationships=False)
        plan = model.remove_product(owner, cascade_parts=True, dry_run=True)
        result = model.remove_product(owner, cascade_parts=True, expected_revision=plan.revision)
        assert plan.removed_ids == result.removed_ids and result.surviving_part_ids == ()
        assert all(slab in result.removed_ids and slab not in model for slab in slabs)
        model.undo()
        with pytest.raises(edit.StaleRevisionError):
            model.remove_product(owner, cascade_parts=True, expected_revision=plan.revision)
        assert all(slab in model for slab in slabs)


def test_nested_ports_do_not_take_peers_or_ports_with_a_surviving_element():
    source = b"""ISO-10303-21;
HEADER;FILE_SCHEMA(('IFC4'));ENDSEC;DATA;
#1=IFCPIPESEGMENT('0000000000000000000001',$,'Pipe',$,$,$,$,$,.RIGIDSEGMENT.);
#2=IFCDISTRIBUTIONPORT('0000000000000000000002',$,'Outlet',$,$,$,$,.SOURCE.,.PIPE.,.CHEMICAL.);
#3=IFCPIPESEGMENT('0000000000000000000003',$,'Peer',$,$,$,$,$,.RIGIDSEGMENT.);
#4=IFCDISTRIBUTIONPORT('0000000000000000000004',$,'Inlet',$,$,$,$,.SINK.,.PIPE.,.CHEMICAL.);
#5=IFCDISTRIBUTIONPORT('0000000000000000000005',$,'Shared',$,$,$,$,.SINK.,.PIPE.,.CHEMICAL.);
#6=IFCRELNESTS('0000000000000000000006',$,$,$,#1,(#2,#5));
#7=IFCRELNESTS('0000000000000000000007',$,$,$,#3,(#4));
#8=IFCRELCONNECTSPORTS('0000000000000000000008',$,$,$,#2,#4,$);
#9=IFCRELCONNECTSPORTTOELEMENT('0000000000000000000009',$,$,$,#5,#3);
ENDSEC;END-ISO-10303-21;"""
    with slopifc.open_for_edit_bytes(source) as model:
        plan = model.remove_product(1, cascade_parts=True, dry_run=True)
        result = model.remove_product(1, cascade_parts=True, expected_revision=plan.revision)
        assert plan.removed_ids == result.removed_ids == (1, 2, 6, 8)
        assert plan.surviving_part_ids == result.surviving_part_ids == (5,)
        assert all(i in model for i in (3, 4, 5, 7, 9))
        model.undo()
        assert model.save_buffered().bytes == source
        assert model.remove_products([3, 1], cascade_parts=True).removed_ids == tuple(range(1, 10))


def test_cascade_parts_respects_openings_fillings_and_rolls_back_blockers():
    source = b"""ISO-10303-21;
HEADER;FILE_SCHEMA(('IFC4'));ENDSEC;DATA;
#1=IFCCOVERING('0000000000000000000001',$,'Ceiling',$,$,$,$,$,.CEILING.);
#2=IFCOPENINGELEMENT('0000000000000000000002',$,$,$,$,$,$,$,.OPENING.);
#3=IFCLIGHTFIXTURE('0000000000000000000003',$,'Light',$,$,$,$,$,$);
#4=IFCMEMBER('0000000000000000000004',$,'Angle',$,$,$,$,$,$);
#5=IFCRELVOIDSELEMENT('0000000000000000000005',$,$,$,#1,#2);
#6=IFCRELFILLSELEMENT('0000000000000000000006',$,$,$,#2,#3);
#7=IFCRELAGGREGATES('0000000000000000000007',$,$,$,#1,(#4));
#8=IFCRELNESTS('0000000000000000000008',$,$,$,#3,(#9));
#9=IFCMEMBER('0000000000000000000009',$,'Light part',$,$,$,$,$,$);
ENDSEC;END-ISO-10303-21;"""
    with slopifc.open_for_edit_bytes(source) as model:
        for dry in (True, False):
            with pytest.raises(edit.IfcEditError) as refused:
                model.remove_product(1, cascade_parts=True, cascade_dependents=False, dry_run=dry)
            assert refused.value.code == "required_inverse"
            assert model.get_state().undo_count == 0 and model.save_buffered().bytes == source
        assert model.remove_product(1, cascade_parts=True, dry_run=True).removed_ids == (1, 2, 4, 5, 6, 7)
        assert model.remove_product(1, cascade_parts=True, cascade_fillings=True).removed_ids == tuple(range(1, 10))
        model.undo()
        assert model.save_buffered().bytes == source

    blocked = source.replace(b"ENDSEC;END-ISO", b"#10=IFCLOCALPLACEMENT($,#4);\nENDSEC;END-ISO")
    with slopifc.open_for_edit_bytes(blocked) as model:
        for dry in (True, False):
            with pytest.raises(edit.ReferencedEntityError):
                model.remove_products([1], cascade_parts=True, dry_run=dry)
            assert model.get_state().undo_count == 0 and model.save_buffered().bytes == blocked


def test_later_filling_batch_removes_an_opening_that_lost_its_host():
    with slopifc.create("IFC4") as model:
        guid = slopifc.generate_global_id
        with model.transaction() as tx:
            walls, openings, links = [], [], []
            for _ in range(3):
                walls.append(tx.create_typed("IfcWall", [guid(), None, None, None, None, None, None, None, None]))
                openings.append(tx.create_typed("IfcOpeningElement", [
                    guid(), None, None, None, None, None, None, None, E("OPENING")]))
            for opening in openings:
                links.append(tx.create_typed("IfcRelVoidsElement", [
                    guid(), None, None, None, Ref(walls[0]), Ref(opening)]))
            for opening, filling in zip(openings, walls[1:]):
                links.append(tx.create_typed("IfcRelFillsElement", [
                    guid(), None, None, None, Ref(opening), Ref(filling)]))
            for wall, opening in zip(walls, openings):
                links.append(tx.create_typed("IfcRelNests", [
                    guid(), None, None, None, Ref(wall), [Ref(opening)]]))

        before = model.save_buffered().bytes
        history = model.get_state().undo_count
        flags = dict(cascade_parts=True, cascade_fillings=True, cascade_dependents=False)
        explicit = model.remove_products([walls[0], openings[-1]], dry_run=True, **flags)
        preview = model.remove_product(walls[0], dry_run=True, **flags)
        assert preview.removed_ids == explicit.removed_ids == tuple(sorted(walls + openings + links))
        assert model.save_buffered().bytes == before and model.get_state().undo_count == history
        result = model.remove_product(walls[0], expected_revision=preview.revision, **flags)
        assert result.removed_ids == preview.removed_ids and result.surviving_part_ids == ()
        assert model.get_state().undo_count == history + 1
        model.undo()
        assert model.save_buffered().bytes == before and model.get_state().undo_count == history
