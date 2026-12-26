"""Common representation types for product rows and mapped sources (#265)."""

from itertools import accumulate, permutations

import pytest

import slopifc
from slopifc import Ref


def _parts(model, schema):
    ids = model.bootstrap(
        "Sprinkler", spatial={"site": "S", "building": "B", "storey": "G"},
        owner={"person": "Ada", "organization": "Org", "application": "App",
               "application_identifier": "app", "application_version": "1", "timestamp": 1700000000},
    ).created_ids.bootstrap
    nut, = model.add_swept_solids({
        "profile_kinds": [1], "profile_parameters": [[0.12, 0, 0, 0]],
        "placements": [[0.0, 0, 0]], "kinds": [0], "directions": [[0.0, 0, 1]],
        "depths_or_angles": [0.1],
    }).created_ids.row_ids
    with model.transaction() as tx:
        points = [Ref(tx.create_typed("IfcCartesianPoint", [[3.0, 0.0, z]])) for z in (0.0, 1.0)]
        line = tx.create_typed("IfcPolyline", [points])
        params = [0.0, 1.0] if schema == "IFC2X3" else [None, None]
        arm = tx.create_typed("IfcSweptDiskSolid", [Ref(line), 0.02, None, *params])
    mesh, = model.add_triangle_meshes(
        [[6., 0., 0.], [7., 0., 0.], [6., 1., 0.], [6., 0., 1.]],
        [[0, 2, 1], [0, 1, 3], [1, 2, 3], [0, 3, 2]], [0, 4], [0, 4], [1],
    ).created_ids.row_ids
    return ids, int(nut), int(arm), int(mesh)


def _products(ids, rows):
    return {
        "type_names": ["IfcBuildingElementProxy"] * len(rows), "names": ["Part"] * len(rows),
        "containers": [ids.storey] * len(rows), "body_context": ids.body_context,
        "owner_history": ids.owner_history, "placements": [[0., 0., 0.]] * len(rows),
        "items": [item for row in rows for item in row],
        "item_offsets": list(accumulate(map(len, rows), initial=0)),
    }


def _source(ids, items):
    return {"body_context": ids.body_context, "items": items, "transforms": [[0., 0., 0.]]}


def _body(model, product):
    rep, = model.by_id(product).Representation.Representations
    return rep


@pytest.mark.parametrize("schema", ["IFC2X3", "IFC4", "IFC4X3_ADD2"])
def test_common_types_and_mapped_reuse(tmp_path, schema):
    path = tmp_path / "parts.ifc"
    with slopifc.create(schema) as model:
        ids, nut, arm, mesh = _parts(model, schema)
        legacy = schema == "IFC2X3"
        mixed_mesh = "SolidModel" if legacy else "SurfaceOrSolidModel"
        cases = [
            ((nut,), "SweptSolid"), ((arm,), "AdvancedSweptSolid"),
            ((mesh,), "Brep" if legacy else "Tessellation"),
            ((nut, arm), "SolidModel" if legacy else "AdvancedSweptSolid"),
            ((nut, mesh), mixed_mesh), ((nut, arm, mesh), mixed_mesh),
        ]
        rows = [(row, kind) for items, kind in cases for row in permutations(items)]
        with model.transaction() as tx:
            direct = tx.add_products(_products(ids, [row for row, _ in rows])).row_ids
            maps = [tx.add_mapped_items(_source(ids, row)) for row, _ in rows]
            reused = tx.add_mapped_items({
                "body_context": ids.body_context, "representation_map": maps[-1].map_id,
                "transforms": [[0., 5., 0.], [0., 10., 0.]],
            })
            instances = [m.row_ids[0] for m in maps] + list(reused.row_ids)
            indirect = tx.add_products(_products(ids, [[item] for item in instances])).row_ids
        model.save(path)

    with slopifc.open(path) as reopened:
        assert len(reopened.by_type("IfcRepresentationMap")) == len(rows)
        for product, source, (items, kind) in zip(direct, maps, rows, strict=True):
            for rep in (_body(reopened, product), reopened.by_id(source.map_id).MappedRepresentation):
                assert rep.RepresentationType == kind
                assert [item.id for item in rep.Items] == list(items)
        for product, source in zip(indirect, maps + [maps[-1]] * 2, strict=True):
            rep = _body(reopened, product)
            assert rep.RepresentationType == "MappedRepresentation"
            assert rep.Items[0].MappingSource.id == source.map_id

        # The three parts occupy distinct X intervals. Check both construction
        # paths and verify that both additional map transforms are applied.
        geom = reopened.prepare_geometry(slopifc.GeometryOptions(diagnostics="strict"))
        seen = {}
        for i, index in enumerate(geom.instances.entity_indices):
            product = int(geom.entities.express_ids[index])
            vertices = geom.instance_mesh(i).vertices
            seen.setdefault(product, set()).update((round(x / 3), round(y / 5)) for x, y in vertices[:, :2])
        for product, offset in [(direct[-1], 0), (indirect[-3], 0), (indirect[-2], 1), (indirect[-1], 2)]:
            assert seen[product] == {(0, offset), (1, offset), (2, offset)}

    ifcopenshell = pytest.importorskip("ifcopenshell")
    import ifcopenshell.validate

    parsed = ifcopenshell.open(str(path))
    logger = ifcopenshell.validate.json_logger()
    ifcopenshell.validate.validate(parsed, logger, express_rules=True)
    assert not logger.statements, logger.statements


@pytest.mark.parametrize("mapped", [False, True])
def test_incompatible_and_invalid_items_are_atomic(mapped):
    with slopifc.create("IFC4") as model:
        ids, nut, arm, mesh = _parts(model, "IFC4")
        source = model.add_mapped_items(_source(ids, [nut, arm])).created_ids
        instance = int(source.row_ids[0])
        before = model.save_buffered().bytes
        for items, reason in [
            ([nut, arm, mesh, instance], "MixedRepresentationTypes"),
            ([instance, nut], "MixedRepresentationTypes"),
            ([nut, arm, nut], "DuplicateRepresentationItem"),
            ([nut, ids.storey], "InvalidRepresentationItem"),
            ([nut, source.map_id], "InvalidRepresentationItem"),
        ]:
            with pytest.raises(slopifc.IfcEditError, match=reason) as caught:
                if mapped:
                    model.add_mapped_items(_source(ids, items))
                else:
                    model.add_products(_products(ids, [[nut, arm], items]))
            error = caught.value
            assert error.code == "invalid_representation"
            assert error.column == "items"
            assert int(error.entity_id) == items[-1]
            if not mapped:
                assert error.request_index == 1
            assert model.save_buffered().bytes == before
