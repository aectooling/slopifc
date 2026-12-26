"""Named and staged scalar edits of IfcPropertyEnumeratedValue (#242)."""

import pytest

import slopifc
from slopifc import TypedValue


MODEL = br"""ISO-10303-21;
HEADER;
FILE_SCHEMA(('IFC4'));
ENDSEC;
DATA;
#1=IFCWALL('0000000000000000000001',$,'A',$,$,$,$,$,$);
#2=IFCWALL('0000000000000000000002',$,'B',$,$,$,$,$,$);
#3=IFCWALL('0000000000000000000003',$,'C',$,$,$,$,$,$);
#5=IFCPROPERTYENUMERATION('PEnum_ElementStatus',(IFCLABEL('NEW'),IFCLABEL('EXISTING'),IFCLABEL('DEMOLISH'),IFCLABEL('Caf\X2\00E9\X0\')),$);
#6=IFCPROPERTYENUMERATEDVALUE('Status','phase',(IFCLABEL('EXISTING')),#5);
#7=IFCPROPERTYENUMERATEDVALUE('Free',$,(IFCIDENTIFIER('A'),IFCIDENTIFIER('B')),$);
#8=IFCPROPERTYSINGLEVALUE('Note',$,IFCTEXT('keep'),$);
#9=IFCPROPERTYENUMERATEDVALUE('Empty',$,$,#5);
#10=IFCPROPERTYSET('0000000000000000000010',$,'Pset_WallCommon','metadata',(#6,#7,#8,#9));
#11=IFCPROPERTYSET('0000000000000000000011',$,'Other',$,(#6));
#12=IFCRELDEFINESBYPROPERTIES('0000000000000000000012',$,$,$,(#1,#2),#10);
#13=IFCRELDEFINESBYPROPERTIES('0000000000000000000013',$,$,$,(#3),#11);
ENDSEC;
END-ISO-10303-21;
"""
SET = "Pset_WallCommon"


def selection(model, wall, name="Status", pset=SET):
    found = model.find_property_by_name(wall, pset, name)
    return model.by_id(found.property)


def test_enum_split_history_and_roundtrip():
    with slopifc.open_for_edit_bytes(MODEL) as model:
        result = model.set_property(1, SET, "Status", "DEMOLISH")
        changed = selection(model, 1)
        assert result.products[0].property == changed.id != 6
        assert changed.Description == "phase"
        assert changed.EnumerationReference.id == 5
        assert changed.EnumerationValues == [TypedValue("IFCLABEL", ("DEMOLISH",))]
        assert selection(model, 2).id == selection(model, 3, pset="Other").id == 6
        assert model.by_id(result.products[0].property_set).Description == "metadata"
        assert model.find_property_by_name(1, SET, "Note").property == 8
        model.undo()
        assert selection(model, 1).id == 6
        model.redo()
        model.set_property(1, SET, "Status", "NEW", value_type="IfcLabel", convert=True)
        saved = model.save_buffered().bytes
    with slopifc.open_for_edit_bytes(saved) as reopened:
        assert selection(reopened, 1).EnumerationValues == [TypedValue("IFCLABEL", ("NEW",))]
        assert selection(reopened, 2).EnumerationValues == [TypedValue("IFCLABEL", ("EXISTING",))]
        assert len(reopened.by_type("IfcPropertyEnumeration")) == 1
        assert selection(reopened, 1).EnumerationReference.id == 5


def test_shared_scope_isolates_other_sets_and_infers_from_reference_or_selection():
    with slopifc.open_for_edit_bytes(MODEL) as model:
        model.set_property(1, SET, "Status", "Caf\u00e9", scope="shared", value_type="IFCLABEL")
        assert selection(model, 1).id == selection(model, 2).id != 6
        assert selection(model, 3, pset="Other").id == 6
        model.set_property(1, SET, "Empty", "DEMOLISH")
        assert selection(model, 1, "Empty").EnumerationValues == [TypedValue("IFCLABEL", ("DEMOLISH",))]
        model.set_property(1, SET, "Free", "C")
        assert selection(model, 1, "Free").EnumerationValues == [TypedValue("IFCIDENTIFIER", ("C",))]
        assert len(selection(model, 2, "Free").EnumerationValues) == 2
        model.set_property(1, SET, "Note", "updated")
        assert selection(model, 1, "Note").NominalValue == TypedValue("IFCTEXT", ("updated",))


@pytest.mark.parametrize("value, options", [
    ("demolish", {}), ("INVALID", {"value_type": "IFCLABEL", "convert": True}),
    ("NEW", {"value_type": "IFCTEXT", "convert": True}),
    (TypedValue("IFCIDENTIFIER", "NEW"), {}), (1, {}),
])
def test_invalid_enum_aborts_staged_split(value, options):
    with slopifc.open_for_edit_bytes(MODEL) as model:
        revision = model.get_revision()
        with pytest.raises(slopifc.IfcEditError):
            model.apply_commands([
                {"op": "set_property", "target": 1, "set": SET, "property": "Note", "value": "discard"},
                {"op": "set_property", "target": 1, "set": SET, "property": "Status", "value": value, "options": options},
            ])
        assert model.get_revision() == revision
        assert model.find_property_by_name(1, SET, "Note").property_set == 10
        assert selection(model, 1).id == 6
        assert model.by_id(8).NominalValue == TypedValue("IFCTEXT", ("keep",))
        assert len(model.by_type("IfcPropertySet")) == 2
