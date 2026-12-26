"""Explicit IfcProductDefinitionShape columns for add_products (#298)."""

import numpy as np
import pytest

import slopifc
from slopifc import edit
from slopifc.edit_values import Ref


def bootstrap(model):
    return model.bootstrap("Panels", spatial={"site": "S", "building": "B", "storey": "G"}).created_ids.bootstrap


def solid(tx, depth=0.03):
    return tx.add_swept_solids({
        "profile_kinds": [0], "profile_parameters": [[0.6, 0.6, 0, 0]],
        "placements": [[0, 0, 0]], "kinds": [0], "directions": [[0, 0, 1]],
        "depths_or_angles": [depth],
    }).row_ids[0]


def definition(tx, context, item):
    body = tx.create_typed("IfcShapeRepresentation", (Ref(context), "Body", "SweptSolid", [Ref(item)]))
    return tx.create_typed("IfcProductDefinitionShape", (None, None, [Ref(body)]))


@pytest.mark.parametrize("schema", ["IFC4", "IFC4X3_ADD2"])
def test_staged_shapes_round_trip_and_remove_one_user(schema):
    guids = [slopifc.generate_global_id(i.to_bytes(16, "big")) for i in range(1, 4)]
    with slopifc.create(schema) as model:
        ids = bootstrap(model)
        with model.transaction() as tx:
            first = definition(tx, ids.body_context, solid(tx))
            second = definition(tx, ids.body_context, solid(tx, 0.06))
            panels = tx.add_products({
                "type_names": ["IfcCovering"] * 3, "tags": ["A", "B", "C"], "global_ids": guids,
                "predefined_types": ["FLOORING"] * 3, "containers": [ids.storey] * 3,
                "placements": [(0, 0, 0), (1, 0, 0), (2, 0, 0)],
                "shapes": np.array([first, second, first], dtype=np.uint64),
            })
        assert panels.record_count == 13
        assert len(set(panels.placement_ids)) == 3
        data = model.save_buffered().bytes
    with slopifc.open_for_edit_bytes(data) as model:
        assert len(model.by_type("IfcProductDefinitionShape")) == len(model.by_type("IfcShapeRepresentation")) == 2
        rows = [model.by_id(i) for i in panels.row_ids]
        assert [row.Representation.id for row in rows] == [first, second, first]
        assert [row.GlobalId for row in rows] == guids
        assert [row.Tag for row in rows] == ["A", "B", "C"]
        assert tuple(row.ObjectPlacement.id for row in rows) == panels.placement_ids
        assert len(model.by_type("IfcRelContainedInSpatialStructure")) == 1
        model.remove_products([panels.row_ids[0]])
        assert rows[2].Representation.id == first
        with slopifc.open_bytes(model.save_buffered().bytes) as file:
            drawn = file.prepare_geometry()
            assert drawn.products.emitted == 2
            centers = sorted(drawn.instance_mesh(i).vertices[:, 0].mean() for i in range(2))
            assert centers[1] - centers[0] == pytest.approx(1)


def test_shape_references_and_transaction_refusals(monkeypatch):
    with slopifc.create("IFC4") as model:
        ids = bootstrap(model)
        with model.transaction() as tx:
            shape = definition(tx, ids.body_context, solid(tx))
        columns = {"kinds": [0, 0], "placements": [(0, 0, 0), (1, 0, 0)], "containers": [ids.storey] * 2}
        shared = columns | {"shapes": [model.by_id(shape), Ref(shape)], "bodyContext": ids.body_context}
        made = model.add_products(shared).created_ids
        assert made.record_count == 9
        assert all(model.by_id(i).Representation.id == shape for i in made.row_ids)
        before = model.get_revision()
        for bad in (0, ids.body_context, 999_999):
            with pytest.raises(edit.IfcEditError) as exc:
                with model.transaction() as tx:
                    staged = tx.create_typed("IfcMaterial", ("Temporary", None, None))
                    tx.add_products(columns | {"shapes": [shape, bad]})
            assert exc.value.code == "invalid_columns" and exc.value.column == "shapes"
            assert exc.value.request_index == 1 and staged not in model
        for shapes in ([], [shape], [shape] * 3):
            with pytest.raises(edit.IfcEditError) as exc:
                model.add_products(columns | {"shapes": shapes})
            assert exc.value.column == "shapes"
        for key in ("items", "item_offsets", "itemOffsets", "extra_representations", "extraRepresentations"):
            with pytest.raises(edit.IfcEditError, match="shapes cannot be combined"):
                model.add_products(shared | {key: []})
        with pytest.raises(edit.IfcEditError, match="uint64"):
            model.add_products(columns | {"shapes": np.array([shape, shape], dtype=np.int64)})
        with pytest.raises(edit.IfcEditError, match="contiguous"):
            model.add_products(columns | {"shapes": np.full(4, shape, dtype=np.uint64)[::2]})
        token = edit.CancellationToken()
        try:
            token.cancel()
            with pytest.raises(edit.IfcEditCancelledError):
                model.add_products(shared, cancellation=token)
        finally:
            token.release()
        features = edit.edit_features() & ~edit.abi.FEATURE_PRODUCT_SHAPES
        monkeypatch.setattr(edit, "edit_features", lambda: features)
        with pytest.raises(edit.UnsupportedOperationError, match="product shapes"):
            model.add_products(shared)
        assert model.get_revision() == before
        assert model.add_products(columns | {"items": [], "item_offsets": [0, 0, 0]}).created_ids.record_count == 9


def test_stable_relationship_ids_match_generated_bodies():
    guids = [slopifc.generate_global_id(i.to_bytes(16, "big")) for i in (9, 10)]
    relationships = []
    for shared in (False, True):
        with slopifc.create("IFC4") as model:
            ids = bootstrap(model)
            columns = {"kinds": [0, 0], "placements": [(0, 0, 0), (1, 0, 0)],
                       "containers": [ids.storey] * 2, "globalIds": guids, "body_context": ids.body_context}
            with model.transaction() as tx:
                item = solid(tx)
                if shared:
                    shape = definition(tx, ids.body_context, item)
                    columns["shapes"] = [shape, shape]
                else:
                    columns.update(items=[item, item], item_offsets=[0, 1, 2])
                made = tx.add_products(columns)
            assert made.record_count == (9 if shared else 13)
            assert [model.by_id(i).GlobalId for i in made.row_ids] == guids
            relation, = model.by_type("IfcRelContainedInSpatialStructure")
            relationships.append(relation.GlobalId)
            with pytest.raises(edit.IfcEditError) as exc:
                model.add_products(columns)
            assert exc.value.code == "duplicate_global_id"
    assert relationships[0] == relationships[1]


def test_shape_mode_refuses_ifc2x3():
    with slopifc.create("IFC2X3") as model:
        with pytest.raises(edit.IfcEditError) as exc:
            model.add_products({"kinds": [0], "containers": [1], "placements": [(0, 0, 0)], "shapes": [2]})
        assert exc.value.code == "invalid_columns" and exc.value.column == "shapes"
        assert model.get_revision() == 0
