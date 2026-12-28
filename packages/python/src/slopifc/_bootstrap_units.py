"""Project unit choices in SlopIfcEditBootstrap flag order."""
from collections.abc import Mapping

_UNITS = {
    "mass": ("kg", 1 << 6),
    "time": ("s", 1 << 7),
    "power": ("W", 1 << 8),
    "pressure": ("kPa", 1 << 9),
    "temperature": ("C", 1 << 10),
    "force": ("kN", 1 << 11),
    "mass_density": ("kg/m3", 1 << 12),
    "speed": ("m/s", 1 << 13),
    "thermal_transmittance": ("W/m2K", 1 << 14),
    "flow": ("m3/h", 1 << 15),
}


def unit_flags(units: Mapping) -> int:
    if not isinstance(units, Mapping):
        raise TypeError("units must map unit kinds to symbols")
    flags = 0
    for kind, symbol in units.items():
        if kind not in _UNITS:
            raise ValueError(f"Unknown bootstrap unit kind: {kind!r}")
        expected, flag = _UNITS[kind]
        if not isinstance(symbol, str) or symbol != expected:
            raise ValueError(f"Expected {expected!r} for bootstrap unit {kind!r}")
        flags |= flag
    return flags
