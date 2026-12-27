"""Compare every entity and inherited STEP slot with IfcOpenShell.

Run with slopifc and ifcopenshell installed. The IfcOpenShell schema wrapper
does not expose LIST OF UNIQUE, so uniqueness is covered by the Zig tests.
"""

import ifcopenshell

from slopifc import ifc_entity_info


def declared_type(value):
    dimensions = []
    name = None
    while True:
        if value.as_aggregation_type():
            upper = value.bound2()
            dimensions.append((value.type_of_aggregation_string(), value.bound1(), None if upper == -1 else upper))
            value = value.type_of_element()
        elif value.as_simple_type():
            primitive = value.declared_type()
            kind = "number" if primitive == "real" else primitive
            return name or primitive.upper(), kind, dimensions
        else:
            declaration = value.declared_type()
            name = name or declaration.name()
            if declaration.as_type_declaration():
                value = declaration.declared_type()
                continue
            if declaration.as_entity():
                kind = "entity"
            elif declaration.as_enumeration_type():
                kind = "enumeration"
            else:
                assert declaration.as_select_type()
                kind = "select"
            return name, kind, dimensions


def verify(schema):
    entities = ifcopenshell.schema_by_name(schema).entities()
    slots = 0
    for entity in entities:
        key = schema, entity.name()
        actual = ifc_entity_info(entity.name(), schema)
        assert actual is not None and actual.name == entity.name().upper(), key
        assert actual.abstract == entity.is_abstract(), key
        parent = entity.supertype()
        assert actual.supertype == (parent.name().upper() if parent else None), key
        for field, expected, derived in zip(actual.attributes, entity.all_attributes(), entity.derived(), strict=True):
            slot = (*key, expected.name())
            assert field.name == expected.name(), slot
            assert field.optional == expected.optional(), slot
            assert field.derived == derived, slot
            # The wrapper drops the inline width in IFC2X3.exp, IfcPixelTexture.Pixel.
            type_name = field.type_name
            if slot == ("IFC2X3", "IfcPixelTexture", "Pixel"):
                assert type_name == "BINARY(32)"
                type_name = type_name.partition("(")[0]
            actual_type = type_name, field.kind, [(a.kind, a.lower, a.upper) for a in field.aggregates]
            expected_type = declared_type(expected.type_of_attribute())
            assert actual_type == expected_type, (slot, actual_type, expected_type)
            slots += 1
    print(f"{schema} matched {len(entities)} entities and {slots} slots")


if __name__ == "__main__":
    for release in ("IFC2X3", "IFC4", "IFC4X3_ADD2"):
        verify(release)
