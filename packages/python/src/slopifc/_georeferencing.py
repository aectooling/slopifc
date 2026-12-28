"""Transactional placement of a project's Model context on a metre map."""

import math
from numbers import Real

from . import DERIVED, Enumeration, Ref, TypedValue, _lib
from .edit import _unsupported

_PREFIX = {
    None: 1., "EXA": 1e18, "PETA": 1e15, "TERA": 1e12, "GIGA": 1e9, "MEGA": 1e6,
    "KILO": 1e3, "HECTO": 1e2, "DECA": 1e1, "DECI": 1e-1, "CENTI": 1e-2,
    "MILLI": 1e-3, "MICRO": 1e-6, "NANO": 1e-9, "PICO": 1e-12, "FEMTO": 1e-15,
    "ATTO": 1e-18,
}
_CRS = "ePSet_ProjectedCRS"
_CONVERSION = "ePSet_MapConversion"


def _number(value, name, *, positive=False):
    try:
        number = float(value) if isinstance(value, Real) and not isinstance(value, bool) else math.nan
    except OverflowError:
        number = math.inf
    if not math.isfinite(number) or (positive and number <= 0):
        raise ValueError(f"{name} must be a finite {'positive ' if positive else ''}number")
    return number


def _vector(values, size, name):
    if not isinstance(values, (str, bytes)) and hasattr(values, "__iter__"):
        result = tuple(_number(v, name) for v in values)
        if len(result) == size:
            return result
    raise ValueError(f"{name} must have {size} components")


def _direction(axis, turn):
    if axis is None:
        radians = math.radians(_number(0 if turn is None else turn, "turn"))
        return math.cos(radians), math.sin(radians)
    if turn is not None:
        raise ValueError("supply only one of x_axis and turn")
    x, y = _vector(axis, 2, "x_axis")
    largest = _number(max(abs(x), abs(y)), "x_axis length", positive=True)
    x, y = x / largest, y / largest
    length = math.hypot(x, y)
    return x / length, y / length


def _metres(unit, seen):
    if unit is None or unit.id in seen or len(seen) >= 16 or getattr(unit, "UnitType", None) != "LENGTHUNIT":
        raise ValueError("invalid project length unit")
    seen.add(unit.id)
    if unit.type == "IFCSIUNIT" and unit.Name == "METRE" and unit.Prefix in _PREFIX:
        return _PREFIX[unit.Prefix]
    if unit.is_a("IfcConversionBasedUnit") and getattr(unit, "ConversionOffset", 0) == 0:
        dims = unit.Dimensions
        if dims is None or tuple(dims[i] for i in range(7)) != (1, 0, 0, 0, 0, 0, 0):
            raise ValueError("invalid length unit dimensions")
        factor = unit.ConversionFactor
        value = factor.ValueComponent if factor else None
        if isinstance(value, TypedValue) and len(value.values) == 1:
            ratio = _number(value.values[0], "conversion factor", positive=True)
            return ratio * _metres(factor.UnitComponent, seen)
    raise ValueError("unsupported project length unit")


def _remove(tx, entity, *, only_unused=False):
    if not hasattr(_lib, "slopifc_python_edit_stage_removal"):
        raise _unsupported("replacing map metadata requires a native library with staged removal")
    tx._staged("slopifc_python_edit_stage_removal", entity.id, int(only_unused))


def _clean_units(tx, units):
    # Revisit base units after removing conversion factors that used them.
    pending = {unit.id: unit for unit in units if unit is not None}
    seen = set()
    while pending:
        factors = {}
        for unit in pending.values():
            if unit.is_a("IfcConversionBasedUnit") and unit.id not in seen:
                seen.add(unit.id)
                factor = unit.ConversionFactor
                if factor:
                    factors[factor.id] = factor
                if unit.Dimensions:
                    factors[unit.Dimensions.id] = unit.Dimensions
            _remove(tx, unit, only_unused=True)
        pending = {}
        for entity in factors.values():
            if entity.type == "IFCMEASUREWITHUNIT" and entity.UnitComponent:
                base = entity.UnitComponent
                pending[base.id] = base
            _remove(tx, entity, only_unused=True)


def _replace_operations(model, tx, context):
    targets = {}
    for op in model.by_type("IfcCoordinateOperation"):
        if op.SourceCRS and op.SourceCRS.id == context.id:
            target = op.TargetCRS
            if target and target.type in ("IFCPROJECTEDCRS", "IFCGEOGRAPHICCRS"):
                targets[target.id] = target
            _remove(tx, op)
    units = []
    for target in targets.values():
        if target.type == "IFCGEOGRAPHICCRS":
            units.extend((target.AngleUnit, target.HeightUnit))
        else:
            units.append(target.MapUnit)
        _remove(tx, target, only_unused=True)
    _clean_units(tx, units)


def _replace_sets(model, tx, project):
    candidates = {}
    for pset in model.by_type("IfcPropertySet"):
        name = (pset.Name or "").lower()
        if name in (_CRS.lower(), _CONVERSION.lower()):
            candidates[pset.id] = name
    if not candidates:
        return
    # The reader pairs sets per owner, but all sites use the project's Model
    # context. Never silently discard a competing site's placement.
    bindings = []
    owners = set()
    for rel in model.by_type("IfcRelDefinesByProperties"):
        pset = rel.RelatingPropertyDefinition
        if not pset or pset.id not in candidates:
            continue
        objects = rel.RelatedObjects
        bindings.append((rel, pset, objects))
        if candidates[pset.id] == _CONVERSION.lower():
            owners.update(o.id for o in objects if o.id == project.id or o.type == "IFCSITE")
    if len(owners) > 1:
        raise ValueError("ambiguous IFC2X3 map conversions on multiple owners")
    owners.add(project.id)
    sets = {}
    for rel, pset, objects in bindings:
        others = [Ref(o.id) for o in objects if o.id not in owners]
        if len(others) == len(objects):
            continue
        if others:
            tx.stage_attributes([(rel.id, 4, others)])
        else:
            _remove(tx, rel)
        sets[pset.id] = pset
    props = {p.id: p for pset in sets.values() for p in pset.HasProperties}
    units = [p.Unit for p in props.values() if p.type == "IFCPROPERTYSINGLEVALUE"]
    for entity in (*sets.values(), *props.values()):
        _remove(tx, entity, only_unused=True)
    _clean_units(tx, units)


def _write_sets(model, tx, project, metre, crs, datum, origin, axis, scale):
    owner = Ref(project.OwnerHistory.id)

    def prop(name, kind, value, unit=None):
        return Ref(tx.create_typed("IfcPropertySingleValue", [
            name, None, TypedValue(kind, (value,)), unit]))

    def attach(name, properties):
        pset = tx.create_typed("IfcPropertySet", [model.generate_global_id(), owner, name, None, properties])
        tx.create_typed("IfcRelDefinesByProperties", [
            model.generate_global_id(), owner, None, None, [Ref(project.id)], Ref(pset)])

    labels = [prop("Name", "IFCLABEL", crs), prop("MapUnit", "IFCLABEL", "METRE")]
    if datum is not None:
        labels.append(prop("VerticalDatum", "IFCLABEL", datum))
    attach(_CRS, labels)
    lengths = [prop(name, "IFCLENGTHMEASURE", v, metre)
               for name, v in zip(("Eastings", "Northings", "OrthogonalHeight"), origin)]
    reals = [prop(name, "IFCREAL", v)
             for name, v in zip(("XAxisAbscissa", "XAxisOrdinate", "Scale"), (*axis, scale))]
    attach(_CONVERSION, lengths + reals)


def place_on_map(model, crs, origin, datum, x_axis, turn, map_scale, expected_revision):
    for name, label in (("crs", crs), ("vertical_datum", datum)):
        if name == "vertical_datum" and label is None:
            continue
        if not isinstance(label, str) or not label.strip() or len(label) > 255:
            raise ValueError(f"{name} must be a nonempty IFC label of up to 255 characters")
    origin = _vector(origin, 3, "origin")
    axis = _direction(x_axis, turn)
    map_scale = _number(map_scale, "map_scale", positive=True)

    with model.transaction(expected_revision=expected_revision) as tx:
        projects = model.by_type("IfcProject")
        if len(projects) != 1:
            raise ValueError("expected exactly one IfcProject")
        project = projects[0]
        contexts = [c for c in project.RepresentationContexts or ()
                    if c.type == "IFCGEOMETRICREPRESENTATIONCONTEXT" and (c.ContextType or "").lower() == "model"]
        if len(contexts) != 1:
            raise ValueError("expected exactly one project Model context")
        context = contexts[0]
        assignment = project.UnitsInContext
        lengths = [u for u in (assignment.Units if assignment else ())
                   if getattr(u, "UnitType", None) == "LENGTHUNIT"]
        if len(lengths) != 1:
            raise ValueError("expected exactly one project length unit")
        scale = _number(map_scale * _metres(lengths[0], set()), "Scale", positive=True)
        stale = ["TrueNorth"] if context.TrueNorth is not None else []
        sites = model.by_type("IfcSite")
        stale.extend(name for name in ("RefLatitude", "RefLongitude")
                     if any(getattr(site, name) is not None for site in sites))

        legacy = model.schema == "IFC2X3"
        if legacy:
            if project.OwnerHistory is None:
                raise ValueError("IFC2X3 requires project OwnerHistory")
            _replace_sets(model, tx, project)
        else:
            _replace_operations(model, tx, context)
        metre = Ref(tx.create_typed("IfcSIUnit", [
            DERIVED, Enumeration("LENGTHUNIT"), None, Enumeration("METRE")]))
        if legacy:
            _write_sets(model, tx, project, metre, crs, datum, origin, axis, scale)
        else:
            target = tx.create_typed("IfcProjectedCRS", [crs, None, None, datum, None, None, metre])
            tx.create_typed("IfcMapConversion", [Ref(context.id), Ref(target), *origin, *axis, scale])
    return tuple(stale)
