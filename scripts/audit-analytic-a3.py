#!/usr/bin/env python3
"""A3 all-product before/after audit. Raw batches stay in ignored out/analytic.

Build main first; run --capture baseline. Build A3; run --capture candidate,
then --compare. Only the four named, materialized samples are queried.
"""
import argparse
from collections import Counter
import hashlib
import json
from pathlib import Path
import sys

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / 'packages/python/src'))
import slopifc

SAMPLES = [f'samples/2026_BIMprojects/model_{m}.ifc' for m in ('2_arc', '7_arc', '8_structure')]
SAMPLES += ['samples/2025_BIMfundamentals/model_49.ifc']
OUT = ROOT / 'out/analytic'


def capture(label):
    OUT.mkdir(parents=True, exist_ok=True)
    for sample in SAMPLES:
        path = ROOT / sample
        source = path.read_bytes()
        if source.startswith(b'version https://git-lfs'):
            raise ValueError(f'Unmaterialized sample: {sample}')
        with slopifc.open_bytes(source, name=path.name) as model:
            ids = sorted(map(int, model.fast_by_type_ids('IfcProduct')))
            batch = model.query_analytic(ids)
            data = {'sample': sample, 'sha256': hashlib.sha256(source).hexdigest(),
                    'classes': {str(i): model.by_id(i).is_a() for i in ids}, 'batch': batch}
        (OUT / f'a3-{label}-{path.stem}.json').write_text(json.dumps(data), encoding='utf8')
        print(label, path.stem, len(ids), 'products')


def signature(r):
    return tuple(r.get(k) for k in ('kind', 'source', 'source_item_id', 'reference'))


def compare():
    for sample in SAMPLES:
        stem = Path(sample).stem
        old = json.loads((OUT / f'a3-baseline-{stem}.json').read_text())
        new = json.loads((OUT / f'a3-candidate-{stem}.json').read_text())
        assert old['sha256'] == new['sha256']
        changes = Counter()
        unchanged = 0
        unexpected = []
        for p, q in zip(old['batch']['products'], new['batch']['products'], strict=True):
            assert p['express_id'] == q['express_id']
            cls = old['classes'][p['express_id']]
            matched = set()
            for r in p['records']:
                if r['status'] != 'complete':
                    continue
                candidates = [(i, s) for i, s in enumerate(q['records']) if signature(s) == signature(r) and i not in matched]
                if not candidates:
                    unexpected.append((p['express_id'], signature(r), 'missing'))
                    continue
                i, s = candidates[0]
                matched.add(i)
                # Only verified polyhedra gain payload; all other pre-existing
                # complete records must be structurally identical in full.
                prior_fields = {k: v for k, v in s.items() if k not in ('faces', 'solid')} if r['reference'] == 'polyhedron' else s
                if prior_fields == r:
                    unchanged += 1
                else:
                    unexpected.append((p['express_id'], signature(r), 'changed'))
            for kind in ('axis', 'outline'):
                was = any(r['kind'] == kind and r['status'] == 'complete' for r in p['records'])
                now = any(r['kind'] == kind and r['status'] == 'complete' for r in q['records'])
                if now and not was:
                    changes[(cls, kind)] += 1
            for r in q['records']:
                if r.get('solid'):
                    changes[(cls, 'solid')] += 1
        print(stem, 'unchanged complete records:', unchanged, 'gains:', dict(changes), 'unexpected:', unexpected[:10])
        assert not unexpected


def source_checks():
    """Independent source-coordinate algebra, not analytic measurement calls."""
    import numpy as np

    def direction(entity):
        v = np.array(entity.DirectionRatios, dtype=float)
        return v / np.linalg.norm(v)

    def placement(entity):
        if entity is None:
            return np.eye(4)
        if entity.is_a('IfcLocalPlacement'):
            return placement(entity.PlacementRelTo) @ placement(entity.RelativePlacement)
        mat = np.eye(4)
        coords = entity.Location.Coordinates
        mat[:len(coords), 3] = coords
        if entity.is_a('IfcAxis2Placement2D'):
            x = direction(entity.RefDirection) if entity.RefDirection else np.array([1., 0.])
            mat[:2, :2] = [[x[0], -x[1]], [x[1], x[0]]]
        else:
            z = direction(entity.Axis) if entity.Axis else np.array([0., 0., 1.])
            x = direction(entity.RefDirection) if entity.RefDirection else np.array([1., 0., 0.])
            x -= z * np.dot(x, z)
            x /= np.linalg.norm(x)
            mat[:3, :3] = np.column_stack((x, np.cross(z, x), z))
        return mat

    def point(mat, value):
        return (mat @ np.array([*value, 1.]))[:3]

    def volume(faces):
        origin = np.array(faces[0][0][0])
        signed = 0.
        for bounds in faces:
            for bound in bounds:
                pts = np.array(bound) - origin
                for i in range(1, len(pts) - 1):
                    signed += np.dot(pts[0], np.cross(pts[i], pts[i+1])) / 6
        return abs(signed)

    for sample in SAMPLES:
        stem = Path(sample).stem
        data = json.loads((OUT / f'a3-candidate-{stem}.json').read_text())
        axes, rooms, slopes = [], [], []
        with slopifc.open(ROOT / sample) as model:
            # Read the project assignment independently; model_7 uses mm.
            projects = model.by_type('IfcProject')
            assert len(projects) == 1
            units = [u for u in projects[0].UnitsInContext.Units if u.is_a('IfcSIUnit') and u.UnitType == 'LENGTHUNIT']
            assert len(units) == 1 and units[0].Name == 'METRE'
            factor = {None: 1., 'MILLI': .001}[units[0].Prefix]
            scale = np.diag([factor, factor, factor, 1.])
            for product in data['batch']['products']:
                entity = model.by_id(int(product['express_id']))
                for record in product['records']:
                    if record['status'] != 'complete':
                        continue
                    item = model.by_id(int(record['source_item_id'])) if record['source_item_id'] else None
                    if (record['kind'] == 'axis' and record['source'] == 'derived' and item
                            and item.is_a('IfcExtrudedAreaSolid') and item.SweptArea.is_a('IfcCompositeProfileDef')):
                        children = item.SweptArea.Profiles
                        # Independently establish this corpus's nonoverlap:
                        # a centred rectangle exactly fills the other child's void.
                        hollow = [c for c in children if c.is_a('IfcRectangleHollowProfileDef')]
                        filled = [c for c in children if c.type == 'IFCRECTANGLEPROFILEDEF']
                        assert len(hollow) == len(filled) == 1 and len(children) == 2
                        assert np.max(np.abs(placement(hollow[0].Position) - placement(filled[0].Position))) < 1e-12
                        assert abs(hollow[0].XDim - 2*hollow[0].WallThickness - filled[0].XDim) < 1e-12
                        assert abs(hollow[0].YDim - 2*hollow[0].WallThickness - filled[0].YDim) < 1e-12
                        area, moment = 0., np.zeros(3)
                        for child in children:
                            assert child.type in ('IFCRECTANGLEPROFILEDEF', 'IFCRECTANGLEHOLLOWPROFILEDEF')
                            a = child.XDim * child.YDim
                            if child.is_a('IfcRectangleHollowProfileDef'):
                                a -= (child.XDim - 2 * child.WallThickness) * (child.YDim - 2 * child.WallThickness)
                            centroid = point(placement(child.Position), (0., 0., 0.))
                            area += a
                            moment += a * centroid
                        centroid = moment / area
                        mat = scale @ placement(entity.ObjectPlacement) @ placement(item.Position)
                        start = point(mat, centroid)
                        end = point(mat, centroid + direction(item.ExtrudedDirection) * item.Depth)
                        segment = record['curve']['segments'][0]
                        error = max(np.linalg.norm(start - segment['a']), np.linalg.norm(end - segment['b']))
                        assert error < 1e-9
                        axes.append({'id': entity.id, 'item': item.id, 'child_areas_m2': [c.XDim*c.YDim - ((c.XDim-2*c.WallThickness)*(c.YDim-2*c.WallThickness) if c.is_a('IfcRectangleHollowProfileDef') else 0) for c in children],
                                     'local_centroid': centroid.tolist(), 'world_start': start.tolist(), 'endpoint_error_m': error})
                    if record.get('solid'):
                        assert item.is_a('IfcFacetedBrep')
                        # Confirm direct Body occurrence before using only object placement.
                        assert any(i.id == item.id for rep in entity.Representation.Representations for i in rep.Items)
                        mat = scale @ placement(entity.ObjectPlacement)
                        source_faces = []
                        for face in item.Outer.CfsFaces:
                            outer = [b for b in face.Bounds if b.is_a('IfcFaceOuterBound')]
                            assert len(outer) == 1
                            bounds = outer + [b for b in face.Bounds if b.id != outer[0].id]
                            loops = []
                            for bound in bounds:
                                coords = [point(mat, tuple(p.Coordinates)) for p in bound.Bound.Polygon]
                                assert bound.Orientation in ('T', 'F')
                                loops.append(coords if bound.Orientation == 'T' else coords[::-1])
                            source_faces.append(loops)
                        returned = [[loop['segments'][0]['points'][:-1] for loop in [f['outer'], *f['inner']]] for f in record['faces']]
                        # Source face/bound order and every transformed corner survive.
                        assert len(source_faces) == len(returned)
                        for source_face, result_face in zip(source_faces, returned, strict=True):
                            for source_loop, result_loop in zip(source_face, result_face, strict=True):
                                assert np.max(np.abs(np.array(source_loop) - result_loop)) < 1e-9
                        source_volume, built_volume = volume(source_faces), volume(returned)
                        relative = max(abs(source_volume / record['volume'] - 1), abs(built_volume / record['volume'] - 1))
                        assert relative < 1e-9
                        rooms.append({'id': entity.id, 'item': item.id, 'faces': len(returned), 'source_volume_m3': source_volume,
                                      'returned_face_volume_m3': built_volume, 'reported_volume_m3': record['volume'], 'relative_error': relative})
                    if record.get('outline_plane'):
                        assert item.is_a('IfcExtrudedAreaSolid')
                        mat = scale @ placement(entity.ObjectPlacement) @ placement(item.Position)
                        normal = np.cross(mat[:3, 0], mat[:3, 1]); normal /= np.linalg.norm(normal)
                        assert np.linalg.norm(normal - record['outline_plane']['z_axis']) < 1e-9
                        sweep = mat[:3, :3] @ direction(item.ExtrudedDirection); sweep /= np.linalg.norm(sweep)
                        points = [p for loop in [record['outline']['outer'], *record['outline']['inner']]
                                  for segment in loop['segments'] for p in segment['points']]
                        distance = max(abs(np.dot(np.array(p) - mat[:3, 3], normal)) for p in points)
                        assert distance < 1e-8
                        slopes.append({'id': entity.id, 'item': item.id, 'normal': normal.tolist(), 'sweep_direction': sweep.tolist(),
                                       'max_plane_distance_m': distance})
        evidence = {'axes': axes, 'rooms': rooms, 'slopes': slopes}
        (OUT / f'a3-source-{stem}.json').write_text(json.dumps(evidence, indent=2), encoding='utf8')
        print(stem, 'source checks:', len(axes), 'axes,', len(rooms), 'rooms,', len(slopes), 'planes')
        for key in evidence:
            if evidence[key]:
                print(key, evidence[key][0])


if __name__ == '__main__':
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument('--capture', choices=('baseline', 'candidate'))
    ap.add_argument('--compare', action='store_true')
    ap.add_argument('--source-checks', action='store_true')
    args = ap.parse_args()
    if args.capture:
        capture(args.capture)
    if args.compare:
        compare()
    if args.source_checks:
        source_checks()
