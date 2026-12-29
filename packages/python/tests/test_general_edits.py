"""Named values, schema relationship aggregates and live inverse edges (#140)."""
import pytest

import slopifc as s


def guid(i):
    return s.generate_global_id(bytes([i]) * 16)


def test_schedule():
    with s.create("IFC4") as model:
        with model.transaction() as tx:
            time = tx.create_typed("IfcTaskTime", ScheduleDuration="PT8H")
            tasks = [tx.create_typed("IfcTask", GlobalId=guid(i), IsMilestone=False,
                                     TaskTime=s.Ref(time)) for i in range(70)]
            nest = tx.create_typed("IfcRelNests", GlobalId=guid(90), RelatingObject=s.Ref(tasks[0]),
                                   RelatedObjects=[s.Ref(tasks[1])])
            prop = tx.create_typed("IfcPropertySingleValue", Name="Cost")
        before = model.get_revision()
        assert model.referrers(time) == tasks
        assert model.get_revision() == before
        model.set_attributes([
            dict(express_id=time, name="ScheduleDuration", value="PT16H"),
            dict(express_id=nest, name="Name", value="Work"),
            dict(express_id=prop, name="NominalValue", value=s.TypedValue("IFCLABEL", "Test")),
        ])
        assert model.by_id(time).get_info()["ScheduleDuration"] == "PT16H"
        assert model.by_id(prop).get_info()["NominalValue"].values == ("Test",)
        assert model.by_id(nest).get_info()["Name"] == "Work"
        for target, name, value in [(nest, "GlobalId", guid(99)), (nest, "RelatedObjects", []),
                                    (time, "IsCritical", "yes"), (time, "Missing", "x"),
                                    (prop, "NominalValue", s.TypedValue("IFCDOOR", "x"))]:
            with pytest.raises(s.IfcEditError):
                model.set_attribute(target, name, value)
        assert model.get_revision() == before + 1
        model.update_relationship_members([dict(relationship=nest, add=[tasks[2], tasks[2]])])
        assert [x.id for x in model.by_id(nest).get_info()["RelatedObjects"]] == [tasks[1], tasks[2], tasks[2]]
        assert model.referrers(tasks[2]) == [nest]
        model.undo()
        assert model.referrers(tasks[2]) == []
        model.redo()
        assert model.referrers(tasks[2]) == [nest]
        with pytest.raises(s.IfcEditError):
            model.update_relationship_members([dict(relationship=nest, remove=[tasks[2]]),
                                               dict(relationship=nest, add=[time])])
        assert model.referrers(tasks[2]) == [nest]


def test_sets_and_resource_relationships():
    with s.create("IFC4") as model:
        with model.transaction() as tx:
            mats = [tx.create_typed("IfcMaterial", Name=n) for n in ("Oak", "Ash")]
            ref = tx.create_typed("IfcClassificationReference", Identification="A")
            rels = [tx.create_typed("IfcExternalReferenceRelationship", RelatingReference=s.Ref(ref),
                                    RelatedResourceObjects=[s.Ref(m)]) for m in mats]
        model.update_relationship_members([dict(relationship=rels[0], remove=[mats[0]]),
                                           dict(relationship=rels[1], add=[mats[0], mats[0], mats[1]])])
        assert model.referrers(ref) == [rels[1]]
        assert model.referrers(mats[0]) == [rels[1]]
        assert [x.id for x in model.by_id(rels[1]).get_info()["RelatedResourceObjects"]] == mats[::-1]
        model.undo()
        assert model.referrers(ref) == rels

@pytest.mark.parametrize("schema", ["IFC4", "IFC4X3_ADD2"])
def test_group_type_material_and_repeated_edits(schema):
    with s.create(schema) as model:
        with model.transaction() as tx:
            walls = [tx.create_typed("IfcWall", GlobalId=guid(i)) for i in range(4)]
            group = tx.create_typed("IfcGroup", GlobalId=guid(10))
            material = tx.create_typed("IfcMaterial", Name="Oak")
            wall_type = tx.create_typed("IfcWallType", GlobalId=guid(11), PredefinedType=s.Enumeration("NOTDEFINED"))
            relations = [
                tx.create_typed("IfcRelAssignsToGroup", GlobalId=guid(20), RelatingGroup=s.Ref(group),
                                RelatedObjects=[s.Ref(walls[0])]),
                tx.create_typed("IfcRelAssociatesMaterial", GlobalId=guid(21), RelatingMaterial=s.Ref(material),
                                RelatedObjects=[s.Ref(walls[0])]),
                tx.create_typed("IfcRelDefinesByType", GlobalId=guid(22), RelatingType=s.Ref(wall_type),
                                RelatedObjects=[s.Ref(walls[0])]),
            ]
        model.set_attribute(material, "Name", "Ash")
        model.update_relationship_members([dict(relationship=rel, add=[wall])
                                           for rel in relations for wall in walls[1:]])
        assert model.referrers(walls[3]) == relations
        for rel in relations:
            assert [x.id for x in model.by_id(rel).get_info()["RelatedObjects"]] == walls
        model.update_relationship_members([dict(relationship=relations[0], remove=walls),
                                           dict(relationship=relations[0], add=[walls[2]])])
        assert model.referrers(walls[0]) == relations[1:]
        assert model.referrers(walls[2]) == relations


def test_reopened_typed_references_and_named_cost():
    with s.create("IFC4") as model:
        with model.transaction() as tx:
            cost = tx.create_typed("IfcCostValue", Name="Labour")
            wall = tx.create_typed("IfcWall", GlobalId=guid(1))
            prop = tx.create_typed("IfcPropertySingleValue", Name="A")
            sets = [tx.create_typed("IfcPropertySet", GlobalId=guid(i), Name=str(i),
                                    HasProperties=[s.Ref(prop)]) for i in (2, 3)]
            rel = tx.create_typed("IfcRelDefinesByProperties", GlobalId=guid(4),
                                  RelatedObjects=[s.Ref(wall)],
                                  RelatingPropertyDefinition=s.TypedValue(
                                      "IFCPROPERTYSETDEFINITIONSET", [s.Ref(x) for x in sets]))
        model.set_attribute(cost, "AppliedValue", s.TypedValue("IFCMONETARYMEASURE", 125.0))
        data = model.save_buffered().bytes
    with s.open_for_edit_bytes(data) as reopened:
        assert reopened.by_id(cost).get_info()["AppliedValue"].values == (125.0,)
        assert reopened.referrers(prop) == sets
        assert reopened.referrers(sets[0]) == [rel]
        assert reopened.referrers(sets[1]) == [rel]
        reopened.update_relationship_members([dict(relationship=rel, remove=[wall])])
        assert reopened.referrers(sets[0]) == []
        reopened.undo()
        assert reopened.referrers(sets[0]) == [rel]


def test_definition_set_moves_and_conflicts():
    with s.create("IFC4") as model:
        with model.transaction() as tx:
            walls = [tx.create_typed("IfcWall", GlobalId=guid(i)) for i in range(2)]
            prop = tx.create_typed("IfcPropertySingleValue", Name="A")
            sets = [tx.create_typed("IfcPropertySet", GlobalId=guid(i + 10), Name=name,
                                    HasProperties=[s.Ref(prop)]) for i, name in enumerate(("A", "B", "C", "C"))]
            rel = tx.create_typed("IfcRelDefinesByProperties", GlobalId=guid(20),
                                  RelatedObjects=[s.Ref(walls[0])],
                                  RelatingPropertyDefinition=s.TypedValue(
                                      "IFCPROPERTYSETDEFINITIONSET", [s.Ref(x) for x in sets[:2]]))
            other = tx.create_typed("IfcRelDefinesByProperties", GlobalId=guid(21),
                                    RelatedObjects=[s.Ref(walls[1])], RelatingPropertyDefinition=s.Ref(sets[3]))
        revision = model.get_revision()
        for batch in [
            [dict(relationship=rel, add=[sets[2], walls[1]])],
            [dict(relationship=rel, add=[sets[2]]), dict(relationship=rel, add=[walls[1]])],
            [dict(relationship=rel, add=[walls[1]]), dict(relationship=rel, add=[sets[2]])],
            [dict(relationship=rel, add=[sets[2]]), dict(relationship=other, add=[walls[0]])],
            [dict(relationship=rel, add=[sets[2], sets[3]])],
        ]:
            with pytest.raises(s.IfcEditError):
                model.update_relationship_members(batch)
            assert model.get_revision() == revision
            assert model.referrers(sets[2]) == []
            assert model.referrers(walls[1]) == [other]
        model.update_relationship_members([dict(relationship=rel, add=[sets[2], sets[2]], remove=[sets[0]])])
        assert model.referrers(sets[2]) == [rel]
        assert model.referrers(sets[0]) == []
        assert model.reference_owners(sets[2], "set") == [rel]
        model.update_relationship_members([dict(relationship=rel, remove=[sets[1]])])
        assert model.by_id(rel).get_info()["RelatingPropertyDefinition"].id == sets[2]
        model.update_relationship_members([dict(relationship=rel, remove=[sets[2]])])
        assert model.referrers(walls[0]) == []
        model.undo()
        assert model.referrers(sets[2]) == [rel]


@pytest.mark.parametrize("indexed", [False, True])
@pytest.mark.parametrize("definitions", [False, True])
def test_final_occurrence_name_swaps(indexed, definitions):
    with s.create("IFC4") as model:
        with model.transaction() as tx:
            walls = [tx.create_typed("IfcWall", GlobalId=guid(i)) for i in range(2)]
            prop = tx.create_typed("IfcPropertySingleValue", Name="A")
            names = "PQQP" if definitions else "PP"
            sets = [tx.create_typed("IfcPropertySet", GlobalId=guid(10 + i), Name=name,
                                    HasProperties=[s.Ref(prop)]) for i, name in enumerate(names)]
            rels = [tx.create_typed("IfcRelDefinesByProperties", GlobalId=guid(20 + i),
                                    RelatedObjects=[s.Ref(walls[0 if definitions else i])],
                                    RelatingPropertyDefinition=s.Ref(sets[i])) for i in range(2)]
        data = model.save_buffered().bytes

    with s.open_for_edit_bytes(data) as model:
        if indexed:
            model.prepare_reference_index()
        else:
            model.release_reference_index()
        old, new = (sets[:2], sets[2:]) if definitions else (walls, walls[::-1])
        moves = [dict(relationship=rel, remove=[a], add=[b]) for rel, a, b in zip(rels, old, new)]
        before = model.save_buffered().bytes
        for order in (moves, moves[::-1]):
            revision = model.get_revision()
            with pytest.raises(s.IfcEditError) as exc:
                model.update_relationship_members(order[:1])
            assert exc.value.code == "duplicate_set_name"
            assert model.get_revision() == revision
            assert model.save_buffered().bytes == before
            model.update_relationship_members(order)
            assert [model.referrers(i) for i in new] == [[rels[0]], [rels[1]]]
            model.undo()
            assert model.save_buffered().bytes == before


def test_ifc2x3_overrides_independent_columns():
    data = b"""ISO-10303-21;
HEADER;
FILE_DESCRIPTION((''),'2;1');
FILE_NAME('model.ifc','2026-11-22T12:00:00',('A'),(''),'','','');
FILE_SCHEMA(('IFC2X3'));
ENDSEC;
DATA;
#1=IFCWALL('0000000000000000000001',$,$,$,$,$,$,$);
#2=IFCWALL('0000000000000000000002',$,$,$,$,$,$,$);
#3=IFCPROPERTYSINGLEVALUE('A',$,$,$);
#4=IFCPROPERTYSINGLEVALUE('B',$,$,$);
#5=IFCPROPERTYSET('0000000000000000000005',$,'P',$,(#3));
#6=IFCRELOVERRIDESPROPERTIES('0000000000000000000006',$,$,$,(#1),#5,(#3));
ENDSEC;
END-ISO-10303-21;"""
    with s.open_for_edit_bytes(data) as model:
        add = dict(relationship=6, add=[2])
        remove = dict(relationship=6, remove=[1])
        before = model.save_buffered().bytes
        for order in ([add, remove], [remove, add]):
            model.update_relationship_members(order)
            assert model.referrers(2) == [6]
            assert model.referrers(1) == []
            model.undo()
        revision = model.get_revision()
        for additions in ([2], [2, 4], [5]):
            with pytest.raises(s.IfcEditError):
                model.update_relationship_members([dict(relationship=6, add=additions)])
            assert model.get_revision() == revision
            assert model.save_buffered().bytes == before
        assert model.referrers(4) == []
        model.update_relationship_members([dict(relationship=6, add=[4]), dict(relationship=6, remove=[1], add=[2])])
        assert model.referrers(4) == [6]
        assert model.referrers(2) == [6]
        assert model.referrers(1) == []
        model.update_relationship_members([dict(relationship=6, remove=[3, 4])])
        assert model.referrers(2) == []


def test_required_inverse_after_final_batch():
    with s.create("IFC4X3_ADD2") as model:
        with model.transaction() as tx:
            wall = tx.create_typed("IfcWall", GlobalId=guid(1))
            features = [tx.create_typed("IfcSurfaceFeature", GlobalId=guid(i)) for i in (2, 3)]
            rels = [tx.create_typed("IfcRelAdheresToElement", GlobalId=guid(i + 10),
                                    RelatingElement=s.Ref(wall), RelatedSurfaceFeatures=[s.Ref(feature)])
                    for i, feature in enumerate(features)]
        remove = dict(relationship=rels[0], remove=[features[0]])
        with pytest.raises(s.IfcEditError) as error:
            model.update_relationship_members([remove])
        assert error.value.code == "required_inverse"
        assert model.referrers(features[0]) == [rels[0]]
        model.update_relationship_members([remove, dict(relationship=rels[1], add=[features[0]])])
        assert model.referrers(features[0]) == [rels[1]]


@pytest.mark.parametrize("has_time", [False, True])
def test_ifc2x3_optional_time_inverse_matches_safe_removal(has_time):
    data = b"""ISO-10303-21;
HEADER;
FILE_DESCRIPTION((''),'2;1');
FILE_NAME('model.ifc','2026-11-22T12:00:00',('A'),(''),'','','');
FILE_SCHEMA(('IFC2X3'));
ENDSEC;
DATA;
#1=IFCTASK('0000000000000000000001',$,$,$,$,'T',$,$,.F.,$);
#2=IFCWORKSCHEDULE('0000000000000000000002',$,$,$,$,'S',$,$,$,$,$,$,$,$,$);
#3=IFCSCHEDULETIMECONTROL('0000000000000000000003',$,$,$,$,$,$,$,$,$,$,$,$,$,$,$,$,$,$,$,$,$,$,$,$,$,$);
#4=IFCRELASSIGNSTASKS('0000000000000000000004',$,$,$,(#1),$,#2,TIME);
ENDSEC;
END-ISO-10303-21;""".replace(b",TIME)", b",#3)" if has_time else b",$)")
    with s.open_for_edit_bytes(data) as model:
        if has_time:
            for remove in (lambda: model.remove_relationship_member(4, 1, dry_run=True),
                           lambda: model.update_relationship_members([dict(relationship=4, remove=[1])])):
                with pytest.raises(s.IfcEditError) as error:
                    remove()
                assert error.value.code == "required_inverse"
                assert model.referrers(1) == [4]
        else:
            model.remove_relationship_member(4, 1, dry_run=True)
            model.update_relationship_members([dict(relationship=4, remove=[1])])
            assert model.referrers(1) == []


def test_invalid_definition_graph_does_not_rewrite_owners():
    with s.create("IFC4") as model:
        with model.transaction() as tx:
            wall = tx.create_typed("IfcWall", GlobalId=guid(1))
            wall_type = tx.create_typed("IfcWallType", GlobalId=guid(2), PredefinedType=s.Enumeration("NOTDEFINED"))
            prop = tx.create_typed("IfcPropertySingleValue", Name="A")
            sets = [tx.create_typed("IfcPropertySet", GlobalId=guid(i), Name=str(i),
                                    HasProperties=[s.Ref(prop)]) for i in (3, 4, 5)]
            rel = tx.create_typed("IfcRelDefinesByProperties", GlobalId=guid(6),
                                  RelatedObjects=[s.Ref(wall)],
                                  RelatingPropertyDefinition=s.TypedValue(
                                      "IFCPROPERTYSETDEFINITIONSET", [s.Ref(x) for x in sets[:2]]))
        original = model.save_buffered().bytes
    refs = f"(#{sets[0]},#{sets[1]})".encode()
    for data in [
        original.replace(refs, refs + b"," + refs),
        original.replace(f"(#{wall}),IFCPROPERTYSETDEFINITIONSET".encode(),
                         f"(#{wall_type}),IFCPROPERTYSETDEFINITIONSET".encode()),
    ]:
        assert data != original
        with s.open_for_edit_bytes(data) as reopened:
            before = reopened.get_revision()
            with pytest.raises(s.IfcEditError):
                reopened.update_relationship_members([dict(relationship=rel, add=[sets[2]])])
            assert reopened.get_revision() == before
            assert reopened.referrers(sets[2]) == []
