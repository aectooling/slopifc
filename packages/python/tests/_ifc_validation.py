"""EXPRESS validation for buffered IFC test outputs."""

from functools import lru_cache

import pytest


# Only successful checks are cached, keyed by the complete serialized model.
@lru_cache(maxsize=64)
def validate_ifcopenshell(ifc_bytes: bytes) -> None:
    ifcopenshell = pytest.importorskip("ifcopenshell")
    import ifcopenshell.validate

    parsed = ifcopenshell.file.from_string(ifc_bytes.decode("utf-8"))
    logger = ifcopenshell.validate.json_logger()
    ifcopenshell.validate.validate(parsed, logger, express_rules=True)
    assert not logger.statements, logger.statements
