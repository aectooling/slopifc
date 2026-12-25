"""Regression tests for GitHub issue #336: transaction-scoped batch dedup across edits."""
from __future__ import annotations

import pytest

import slopifc


def _swept_columns(
    np,
    n: int = 2,
    *,
    direction=(0.0, 0.0, 1.0),
    position=(0.0, 0.0, 0.0),
    with_axes: bool = True,
):
    from slopifc import IfcProfileKind, IfcSweepKind

    placements = {"positions": np.tile(list(position), (n, 1))}
    if with_axes:
        placements["axes"] = np.tile([0.0, 0.0, 1.0], (n, 1))
        placements["ref_directions"] = np.tile([1.0, 0.0, 0.0], (n, 1))
    return {
        "profile_kinds": np.full(n, IfcProfileKind.RECTANGLE, np.uint8),
        "profile_parameters": np.tile([2.0, 1.0, 0.0, 0.0], (n, 1)),
        "placements": placements,
        "kinds": np.full(n, IfcSweepKind.EXTRUSION, np.uint8),
        "directions": np.tile(list(direction), (n, 1)),
        "depths_or_angles": np.full(n, 3.0),
        "ring_points": np.zeros((0, 2)),
        "ring_offsets": np.zeros(1, np.uint64),
        "profile_ring_offsets": np.zeros(n + 1, np.uint64),
    }


def _repro_counts(np, mode: str, batches: int):
    with slopifc.create("IFC4X3_ADD2", timestamp="2026-01-01T00:00:00Z") as model:
        ids = model.bootstrap("P", random_bytes=bytes(16)).created_ids.bootstrap
        cols = _swept_columns(np, 2)
        solid_ids = []
        if mode == "separate":
            with model.transaction() as tx:
                tx.stage_attributes([(ids.project, 3, "a description")])
            for _ in range(batches):
                solid_ids.extend(model.add_swept_solids(cols).created_ids.row_ids)
        else:
            with model.transaction() as tx:
                if mode == "before":
                    tx.stage_attributes([(ids.project, 3, "a description")])
                for i in range(batches):
                    solid_ids.extend(tx.add_swept_solids(cols).row_ids)
                    if mode == "after" and i == 0:
                        tx.stage_attributes([(ids.project, 3, "a description")])
        dirs = len(model.by_type("IfcDirection"))
        pts = len(model.by_type("IfcCartesianPoint"))
        saved = bytes(model.save_buffered().bytes)
        return dirs, pts, solid_ids, saved


@pytest.mark.parametrize("batches", [2, 20])
def test_unrelated_attribute_edit_preserves_batch_dedup_and_ids(batches: int):
    """#336: staging an unrelated attribute before or after a batch must not break dedup."""
    np = pytest.importorskip("numpy")

    sep_dirs, sep_pts, sep_ids, sep_bytes = _repro_counts(np, "separate", batches)
    never_dirs, never_pts, never_ids, never_bytes = _repro_counts(np, "never", batches)
    before_dirs, before_pts, before_ids, before_bytes = _repro_counts(np, "before", batches)
    after_dirs, after_pts, after_ids, after_bytes = _repro_counts(np, "after", batches)

    assert (never_dirs, never_pts) == (sep_dirs, sep_pts)
    assert (before_dirs, before_pts) == (sep_dirs, sep_pts)
    assert (after_dirs, after_pts) == (sep_dirs, sep_pts)
    # Exact #336 counts: 2 dirs ((0,0,1) and (1,0,0)), 2 pts (bootstrap origin + swept origin).
    assert (before_dirs, before_pts) == (2, 2)
    assert (after_dirs, after_pts) == (2, 2)
    assert never_ids == sep_ids
    assert before_ids == sep_ids
    assert after_ids == sep_ids
    assert before_bytes == sep_bytes
    assert after_bytes == sep_bytes
    # `never` differs from `before`/`after` solely by the unset project description attribute.
    assert b"'a description'" in before_bytes
    assert b"'a description'" not in never_bytes
    assert before_bytes.replace(b"'a description'", b"$", 1) == never_bytes


def test_mutating_cached_direction_or_point_mid_transaction_does_not_reuse_mutated():
    """Mutating a committed or staged cached direction/point forces fresh creation with exact coords."""
    np = pytest.importorskip("numpy")

    with slopifc.create("IFC4", timestamp="2026-01-01T00:00:00Z") as model:
        ids = model.bootstrap("P", random_bytes=bytes(16)).created_ids.bootstrap
        cols = _swept_columns(np, 1, with_axes=False)

        # Commit batch 1 so its direction & point are in the committed intern cache.
        solid1, = model.add_swept_solids(cols).created_ids.row_ids
        dir1 = model.by_id(solid1).ExtrudedDirection.id
        pt1 = model.by_id(solid1).Position.Location.id

        with model.transaction() as tx:
            # Unrelated edit + mutate committed direction `dir1` to (1, 0, 0).
            tx.stage_attributes([
                (ids.project, 3, "mutated"),
                (dir1, 0, [1.0, 0.0, 0.0]),
            ])
            solid2, = tx.add_swept_solids(cols).row_ids
            solid3, = tx.add_swept_solids(cols).row_ids

        dir2 = model.by_id(solid2).ExtrudedDirection.id
        dir3 = model.by_id(solid3).ExtrudedDirection.id
        pt2 = model.by_id(solid2).Position.Location.id
        pt3 = model.by_id(solid3).Position.Location.id

        assert dir2 != dir1
        assert dir2 == dir3
        assert list(model.by_id(dir2).DirectionRatios) == [0.0, 0.0, 1.0]
        # Unrelated committed point was preserved and reused.
        assert pt2 == pt1
        assert pt3 == pt1

        # Now test mutating a STAGED point inside the same transaction.
        cols_offset = _swept_columns(np, 1, position=(5.0, 6.0, 7.0), with_axes=False)
        with model.transaction() as tx:
            r_a = tx.add_swept_solids(cols_offset)
            # Batch 1 interns (point3, axis3) as the prefix before the solid row:
            # r_a.first_id is the new point3 (5, 6, 7).
            pt_a = r_a.first_id
            tx.stage_attributes([(pt_a, 0, [99.0, 99.0, 99.0])])
            s_b, = tx.add_swept_solids(cols_offset).row_ids
            s_c, = tx.add_swept_solids(cols_offset).row_ids

        pt_b = model.by_id(s_b).Position.Location.id
        pt_c = model.by_id(s_c).Position.Location.id
        assert pt_b != pt_a
        assert pt_b == pt_c
        assert list(model.by_id(pt_a).Coordinates) == [99.0, 99.0, 99.0]
        assert list(model.by_id(pt_b).Coordinates) == [5.0, 6.0, 7.0]


def test_deleting_cached_direction_or_point_recreates_and_validates(tmp_path):
    """Deleting a cached direction/point must never leave dangling refs in later transaction batches."""
    np = pytest.importorskip("numpy")

    with slopifc.create("IFC4", timestamp="2026-01-01T00:00:00Z") as model:
        ids = model.bootstrap("P", random_bytes=bytes(16)).created_ids.bootstrap
        cols = _swept_columns(np, 1, with_axes=False)

        solid1, = model.add_swept_solids(cols).created_ids.row_ids
        axis1 = model.by_id(solid1).Position.id
        pt1 = model.by_id(solid1).Position.Location.id
        dir1 = model.by_id(solid1).ExtrudedDirection.id

        model.delete([solid1, axis1, pt1, dir1])

        with model.transaction() as tx:
            tx.stage_attributes([(ids.project, 3, "after delete")])
            solid2, = tx.add_swept_solids(cols).row_ids
            solid3, = tx.add_swept_solids(cols).row_ids

        dir2 = model.by_id(solid2).ExtrudedDirection.id
        dir3 = model.by_id(solid3).ExtrudedDirection.id
        pt2 = model.by_id(solid2).Position.Location.id
        pt3 = model.by_id(solid3).Position.Location.id
        assert dir2 != dir1
        assert dir2 == dir3
        assert pt2 != pt1
        assert pt2 == pt3

        out_path = tmp_path / "deleted_intern.ifc"
        model.save(out_path)
    with slopifc.open(out_path) as reopened:
        assert dir1 not in reopened
        assert pt1 not in reopened
        assert list(reopened.by_id(dir2).DirectionRatios) == [0.0, 0.0, 1.0]
        assert list(reopened.by_id(pt2).Coordinates) == [0.0, 0.0, 0.0]


def test_aborted_transaction_keeps_committed_dedup_intact():
    """An aborted transaction must not corrupt committed intern cache or leave dangling IDs."""
    np = pytest.importorskip("numpy")

    with slopifc.create("IFC4", timestamp="2026-01-01T00:00:00Z") as model:
        ids = model.bootstrap("P", random_bytes=bytes(16)).created_ids.bootstrap
        cols = _swept_columns(np, 1, with_axes=False)

        solid1, = model.add_swept_solids(cols).created_ids.row_ids
        dir1 = model.by_id(solid1).ExtrudedDirection.id
        pt1 = model.by_id(solid1).Position.Location.id

        with pytest.raises(RuntimeError, match="abort"):
            with model.transaction() as tx:
                tx.stage_attributes([
                    (ids.project, 3, "aborted"),
                    (dir1, 0, [1.0, 0.0, 0.0]),
                ])
                tx.add_swept_solids(cols)
                raise RuntimeError("abort")

        # Subsequent transaction must cleanly reuse committed dir1 and pt1.
        with model.transaction() as tx:
            tx.stage_attributes([(ids.project, 3, "ok")])
            solid2, = tx.add_swept_solids(cols).row_ids

        assert model.by_id(solid2).ExtrudedDirection.id == dir1
        assert model.by_id(solid2).Position.Location.id == pt1


def test_undo_after_mutating_and_recreating_direction_reuses_original():
    """Mutating a committed direction, recreating it, committing, then undoing restores original reuse."""
    np = pytest.importorskip("numpy")

    with slopifc.create("IFC4", timestamp="2026-01-01T00:00:00Z") as model:
        model.bootstrap("P", random_bytes=bytes(16))
        cols = _swept_columns(np, 1, with_axes=False)

        solid1, = model.add_swept_solids(cols).created_ids.row_ids
        dir1 = model.by_id(solid1).ExtrudedDirection.id

        with model.transaction() as tx:
            tx.stage_attributes([(dir1, 0, [1.0, 0.0, 0.0])])
            solid2, = tx.add_swept_solids(cols).row_ids

        dir2 = model.by_id(solid2).ExtrudedDirection.id
        assert dir2 != dir1

        model.undo()
        solid3, = model.add_swept_solids(cols).created_ids.row_ids
        assert model.by_id(solid3).ExtrudedDirection.id == dir1


def test_undo_redo_of_bulk_and_staged_batches_restores_intern_reuse():
    """Bulk undo+redo and staged-mutation redo preserve unaffected intern cache entries."""
    np = pytest.importorskip("numpy")

    # 1. Multi-batch bulk undo + redo reuses restored point without duplicating it.
    with slopifc.create("IFC4", timestamp="2026-01-01T00:00:00Z") as model:
        model.bootstrap("P", random_bytes=bytes(16))
        cols1 = _swept_columns(np, 1, position=(0.0, 0.0, 0.0), with_axes=False)
        cols2 = _swept_columns(np, 1, position=(42.0, 0.0, 0.0), with_axes=False)

        model.add_swept_solids(cols1)
        solid2, = model.add_swept_solids(cols2).created_ids.row_ids
        pt42 = model.by_id(solid2).Position.Location.id

        model.undo()
        model.redo()
        solid3, = model.add_swept_solids(cols2).created_ids.row_ids
        assert model.by_id(solid3).Position.Location.id == pt42

    # 2. Mutating two successive staged directions leaves 3 unaffected entries restored on redo.
    with slopifc.create("IFC4", timestamp="2026-01-01T00:00:00Z") as model:
        model.bootstrap("P", random_bytes=bytes(16))
        cols = _swept_columns(np, 1, with_axes=False)

        with model.transaction() as tx:
            r1 = tx.add_swept_solids(cols)
            # Prefix order for rectangle + point3 + axis3 + direction: direction is first_id + 3.
            dir_a = r1.first_id + 3
            tx.stage_attributes([(dir_a, 0, [1.0, 0.0, 0.0])])
            r2 = tx.add_swept_solids(cols)
            dir_b = r2.first_id
            tx.stage_attributes([(dir_b, 0, [0.0, 1.0, 0.0])])

        solid1 = r1.row_ids[0]
        rect1 = model.by_id(solid1).SweptArea.id
        axis1 = model.by_id(solid1).Position.id
        pt1 = model.by_id(solid1).Position.Location.id

        model.undo()
        model.redo()

        solid_after, = model.add_swept_solids(cols).created_ids.row_ids
        assert model.by_id(solid_after).SweptArea.id == rect1
        assert model.by_id(solid_after).Position.id == axis1
        assert model.by_id(solid_after).Position.Location.id == pt1
        dir_after = model.by_id(solid_after).ExtrudedDirection.id
        assert dir_after not in (dir_a, dir_b)
        assert list(model.by_id(dir_after).DirectionRatios) == [0.0, 0.0, 1.0]
