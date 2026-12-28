import pytest

import slopifc as ifc
from slopifc import Ref, _ports


def test_bulk_guid_encoding(monkeypatch):
    bits = bytes(range(32)) + bytes([255]) * 16
    monkeypatch.setattr(_ports.os, "urandom", lambda n: bits[:n])
    assert list(_ports._guids(3)) == [
        ifc.generate_global_id(bits[i:i + 16]).encode() for i in range(0, 48, 16)
    ]


@pytest.mark.parametrize("schema", ["IFC2X3", "IFC4", "IFC4X3_ADD2"])
def test_ports_roundtrip(schema):
    legacy = schema == "IFC2X3"
    with ifc.create(schema) as model:
        seed = model.bootstrap("P", spatial=dict(site="S", building="B", storey="G"),
                               owner=dict(person="P", organization="O", application="A",
                                          application_identifier="I", application_version="1", timestamp=0))
        boot = seed.created_ids.bootstrap
        with model.transaction() as tx:
            owners, parents = [], []
            for i in range(2):
                point = tx.create_typed("IfcCartesianPoint", ([float(i), 0., 0.],))
                axis = tx.create_typed("IfcAxis2Placement3D", (Ref(point), None, None))
                parent = tx.create_typed("IfcLocalPlacement", (None, Ref(axis)))
                owners.append(tx.create_typed("IfcFlowSegment" if legacy else "IfcPipeSegment",
                                              GlobalId=ifc.generate_global_id(), OwnerHistory=Ref(boot.owner_history),
                                              ObjectPlacement=Ref(parent)))
                parents.append(parent)
            columns = dict(owners=owners + owners[:1], owner_placements=parents + parents[:1],
                           positions=[[0, 0, 1], [0, 0, 0], [0, 0, 1]],
                           directions=[[1, 0, 0], [0, 0, -1], [1, 0, 0]],
                           names=["Out", "In", None], flow_directions=["source", "SINK", None],
                           owner_history=boot.owner_history, connections=[(0, 1)])
            if not legacy:
                columns.update(predefined_types=["PIPE"] * 3, system_types=["CHILLEDWATER"] * 3)
            ids = tx.add_ports(columns)
            assert not model.by_type("IfcDistributionPort")
        assert tx.result.content_revision == seed.content_revision + 1
        saved = model.save_buffered().bytes
        model.undo()
        assert not model.by_type("IfcDistributionPort")
        model.redo()
        assert model.save_buffered().bytes == saved

    with ifc.open_for_edit_bytes(saved) as model:
        ports = [model.by_id(i) for i in ids.row_ids]
        assert [p.Name for p in ports] == ["Out", "In", None]
        assert [p.ObjectPlacement.id for p in ports] == list(ids.placement_ids)
        assert [p.ObjectPlacement.PlacementRelTo.id for p in ports] == columns["owner_placements"]
        axis = ports[0].ObjectPlacement.RelativePlacement
        assert tuple(axis.Location.Coordinates) == (0., 0., 1.)
        assert tuple(axis.Axis.DirectionRatios) == (1., 0., 0.)
        assert tuple(axis.RefDirection.DirectionRatios) == (0., 1., 0.)
        assert ports[2].ObjectPlacement.RelativePlacement.id == axis.id
        assert ports[0].FlowDirection == "SOURCE"
        links = [model.by_id(i) for i in ids.attachment_ids]
        if legacy:
            assert [r.RelatingPort.id for r in links] == list(ids.row_ids)
            assert [r.RelatedElement.id for r in links] == columns["owners"]
            assert not model.by_type("IfcRelNests")
        else:
            assert ports[1].PredefinedType == "PIPE" and ports[1].SystemType == "CHILLEDWATER"
            assert [r.RelatingObject.id for r in links] == owners
            assert [[p.id for p in r.RelatedObjects] for r in links] == [list(ids.row_ids[::2]), [ids.row_ids[1]]]
        joint, = [model.by_id(i) for i in ids.connection_ids]
        assert (joint.RelatingPort.id, joint.RelatedPort.id) == ids.row_ids[:2]
        assert all(r.OwnerHistory.id == boot.owner_history for r in ports + links + [joint])


@pytest.mark.parametrize("bad", [
    dict(connections=[(0, 2)]), dict(connections=[(1, 1)]), dict(connections=[(-1, 0)]),
    dict(connections=[(0, 1), (0, 1)]), dict(connections=[(False, 1)]),
    dict(flow_directions=["BAD", None]), dict(names=["short"]), dict(system_types=["BAD", None]),
    dict(owner_placements=[2, 3]), dict(positions=[[0, 0, float("nan")]] * 2),
    dict(directions=[[0, 0, 0]] * 2), dict(directions=[[1, 0, 0]]), dict(owners=[0, 1]),
    dict(typo=[]),
])
def test_invalid_columns_abort_previous_work(bad):
    with ifc.create("IFC4") as model:
        with pytest.raises(ifc.TransactionAbortedError):
            with model.transaction() as tx:
                tx.create_typed("IfcCartesianPoint", ([0., 0., 0.],))
                with pytest.raises(ifc.IfcEditError):
                    tx.add_ports(dict(dict(owners=[1, 1], owner_placements=[2, 2], positions=[[0, 0, 0]] * 2), **bad))
        assert len(model) == 0


def test_legacy_and_publish_refusals():
    columns = dict(owners=[999], owner_placements=[998], positions=[[0, 0, 0]])
    with ifc.create("IFC2X3") as model:
        with pytest.raises(ifc.IfcEditError, match="owner_history"), model.transaction() as tx:
            tx.add_ports(columns)
        with pytest.raises(ifc.IfcEditError, match="system_types"), model.transaction() as tx:
            tx.add_ports(dict(columns, owner_history=1, system_types=["CHILLEDWATER"]))
    with ifc.create("IFC4") as model:
        with pytest.raises(ifc.IfcEditError, match="missing_reference"), model.transaction() as tx:
            tx.add_ports(columns)
        assert len(model) == 0
        with model.transaction() as tx:
            assert tx.add_ports(dict(owners=[], owner_placements=[], positions=[])).row_ids == ()
        with pytest.raises(ifc.TransactionAbortedError):
            tx.add_ports(columns)


def test_numpy_products_and_unconnected_ports():
    np = pytest.importorskip("numpy")
    with ifc.create("IFC4") as model:
        b = model.bootstrap("P", spatial=dict(site="S", building="B", storey="G")).created_ids.bootstrap
        with model.transaction() as tx:
            pipes = tx.add_products(dict(type_names=["IfcPipeSegment"] * 2, containers=[b.storey] * 2,
                                         placements=[[0, 0, 0], [0, 0, 1]], items=[], item_offsets=[0, 0, 0]))
            ids = tx.add_ports(dict(owners=np.asarray(pipes.row_ids, dtype=np.uint64),
                                    owner_placements=np.asarray(pipes.placement_ids, dtype=np.uint64),
                                    positions=np.zeros((2, 3))))
        assert not ids.connection_ids
        assert len(ids.attachment_ids) == 2
        assert model.by_id(ids.placement_ids[1]).PlacementRelTo.id == pipes.placement_ids[1]
        assert model.by_id(ids.row_ids[0]).FlowDirection is None


def test_native_failure_after_placements_aborts_everything(monkeypatch):
    monkeypatch.setattr(_ports, "_guids", lambda count: iter([b"0" * 22] * count))
    with ifc.create("IFC4") as model:
        with pytest.raises(ifc.TransactionAbortedError):
            with model.transaction() as tx:
                with pytest.raises(ifc.IfcEditError, match="duplicate_global_id"):
                    tx.add_ports(dict(owners=[999] * 2, owner_placements=[998] * 2, positions=[[0, 0, 0]] * 2))
        assert len(model) == 0


@pytest.mark.parametrize("schema", ["IFC2X3", "IFC4", "IFC4X3_ADD2"])
@pytest.mark.parametrize("changes, error", [
    (dict(owners=[10, Ref(10)], owner_placements=[12, 12]), "different elements"),
    (dict(flow_directions=["SOURCE", "source"]), "flow_directions"),
    (dict(flow_directions=["sink", "SINK"]), "flow_directions"),
    (dict(flow_directions=["SINK", "SOURCE"]), "flow_directions"),
    (dict(flow_directions=["SINK", None]), "flow_directions"),
    (dict(flow_directions=["SOURCEANDSINK", "SOURCE"]), "flow_directions"),
    (dict(connections=[(0, 1), (0, 1)]), "repeated source"),
])
def test_connection_refusal_precedes_geometry(schema, changes, error, monkeypatch):
    columns = dict(owners=[10, 11], owner_placements=[12, 13], owner_history=14,
                   positions=[[0, 0, 0]] * 2, connections=[(0, 1)], flow_directions=["SOURCE", "SINK"])
    columns.update(changes)
    monkeypatch.setattr(_ports, "_axes", lambda *_: pytest.fail("staged geometry before checking pairs"))
    with ifc.create(schema) as model:
        with pytest.raises(ifc.TransactionAbortedError):
            with model.transaction() as tx:
                tx.create_typed("IfcCartesianPoint", ([0., 0., 0.],))
                with pytest.raises(ifc.IfcEditError, match=r"connections\[\d+\].*" + error):
                    tx.add_ports(columns)
        assert len(model) == 0


@pytest.mark.parametrize("schema", ["IFC4", "IFC4X3_ADD2"])
@pytest.mark.parametrize("name, values", [
    ("predefined_types", ["pipe", "DUCT"]),
    ("system_types", ["CHILLEDWATER", "ventilation"]),
])
def test_conflicting_port_types(schema, name, values, monkeypatch):
    monkeypatch.setattr(_ports, "_axes", lambda *_: pytest.fail("staged geometry before checking pairs"))
    with ifc.create(schema) as model:
        with pytest.raises(ifc.IfcEditError, match=r"connections\[0\].*" + name), model.transaction() as tx:
            tx.add_ports(dict(owners=[10, 11], owner_placements=[12, 13], positions=[[0, 0, 0]] * 2,
                              connections=[(0, 1)], **{name: values}))
        assert len(model) == 0


@pytest.mark.parametrize("flows", [
    None, [None, "SINK"], ["SOURCE", "NOTDEFINED"], ["SOURCEANDSINK", "SINK"],
    ["SOURCE", "SOURCEANDSINK"], ["SOURCEANDSINK", "SOURCEANDSINK"],
])
def test_unspecified_and_bidirectional_connections(flows):
    with ifc.create("IFC4") as model:
        b = model.bootstrap("P", spatial=dict(site="S", building="B", storey="G")).created_ids.bootstrap
        with model.transaction() as tx:
            pipes = tx.add_products(dict(type_names=["IfcPipeSegment"] * 2, containers=[b.storey] * 2,
                                         placements=[[0, 0, 0], [0, 0, 1]], items=[], item_offsets=[0, 0, 0]))
            columns = dict(owners=pipes.row_ids, owner_placements=pipes.placement_ids,
                           positions=[[0, 0, 0]] * 2, connections=[(0, 1)],
                           predefined_types=["pipe", "NOTDEFINED"], system_types=[None, "CHILLEDWATER"])
            if flows is not None:
                columns["flow_directions"] = iter(flows)
            ids = tx.add_ports(columns)
        assert len(ids.connection_ids) == 1
        ports = [model.by_id(i) for i in ids.row_ids]
        assert [p.FlowDirection for p in ports] == (flows or [None, None])
        assert [p.PredefinedType for p in ports] == ["PIPE", "NOTDEFINED"]
        assert [p.SystemType for p in ports] == [None, "CHILLEDWATER"]
