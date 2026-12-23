"""Compact validation metadata; independent of the existing projection kinds."""

import re

from .express_parser import Schema


class ValidationTypes:
    # Must match schema/validation_types.zig. Bounds and widths retain qualifiers
    # even when this validation slice does not yet implement their semantics.
    UNIQUE, OPTIONAL, FIXED, WIDTH, UNKNOWN_BOUNDS = 1, 2, 4, 8, 16
    UNIQUE_REFERENCES = 32
    UNIQUE_VALUES = 64
    REAL = 128  # Preserve REAL versus NUMBER for schema-directed write encoding.
    MAX_DEPTH = 64

    def __init__(self, schema: Schema):
        self.schema = schema
        self.entities = {name.upper(): i for i, name in enumerate(
            sorted(schema.entities, key=str.upper))}
        self.types = {name.upper(): value for name, value in schema.types.items()}
        self.nodes = []
        self.interned = {}
        self.resolved = {}
        self.strings = bytearray()
        self.string_offsets = {}
        self.members = []
        self.alternatives = []
        self.alternative_ids = {}
        self.select_members = []
        self.selections = {}
        self.unsupported_expressions = set()
        self.derived_masks = {}
        self.intern("unsupported")
        for name in sorted(self.types):
            self.named(name, ())
        for name in sorted(schema.entities, key=str.upper):
            self.derived_mask(name)

    def derived_mask(self, name, ancestors=()):
        key = name.upper()
        if key in self.derived_masks:
            return self.derived_masks[key]
        if key in ancestors or len(ancestors) >= self.MAX_DEPTH:
            raise ValueError(f"cyclic or excessively nested entity inheritance: {name}")
        entity = self.schema.entity(name)
        if entity is None:
            raise ValueError(f"unknown entity in derived-slot inheritance: {name}")
        mask = self.derived_mask(entity.supertype, ancestors + (key,)) if entity.supertype else 0
        parents = {parent.upper() for parent in self.schema.ancestors(name)[1:]}
        seen = set()
        for owner, attribute in entity.derived_redeclarations:
            declaration = (owner.upper(), attribute.upper())
            if owner.upper() not in parents or declaration in seen:
                raise ValueError(f"invalid derived redeclaration in {name}: {owner}.{attribute}")
            seen.add(declaration)
            slots = [index for index, attr in self.schema.attributes_with_offset(owner)
                     if attr.name.upper() == attribute.upper()]
            if len(slots) != 1:
                raise ValueError(f"unresolved or ambiguous derived slot in {name}: {owner}.{attribute}")
            if slots[0] >= 64:
                raise ValueError(f"derived slot exceeds u64 mask in {name}: {slots[0]}")
            mask |= 1 << slots[0]
        self.derived_masks[key] = mask
        return mask

    def intern(self, kind, target=0, flags=0, lower=-1, upper=-1):
        node = (kind, target, flags, lower, upper)
        if node not in self.interned:
            if len(self.nodes) >= 65535:
                raise ValueError("validation type table exceeds u16 IDs")
            self.interned[node] = len(self.nodes)
            self.nodes.append(node)
        return self.interned[node]

    def named(self, name, ancestors):
        name = name.upper()
        if name in self.resolved:
            return self.resolved[name]
        if name in ancestors or len(ancestors) >= self.MAX_DEPTH:
            raise ValueError(f"cyclic or excessively nested validation type: {name}")
        if name in self.entities:
            return self.intern("entity", target=self.entities[name])
        typedef = self.types.get(name)
        if typedef is None:
            self.unsupported_expressions.add(name)
            return 0
        if typedef.kind == "select":
            # Only direct nested SELECT declarations flatten. A defined alias of
            # a SELECT retains its name and therefore an extra typed parameter.
            ids = []
            for member in sorted(self.select_leaves(name, ())):
                if member not in self.alternative_ids:
                    node_id = self.named(member, ancestors + (name,))
                    if len(self.alternatives) >= 65535:
                        raise ValueError("SELECT alternatives exceed u16 IDs")
                    self.alternative_ids[member] = len(self.alternatives)
                    self.alternatives.append((member, node_id))
                ids.append(self.alternative_ids[member])
            key = tuple(ids)
            if key not in self.selections:
                self.selections[key] = len(self.select_members)
                self.select_members.extend(ids)
            result = self.intern("select", lower=self.selections[key], upper=len(ids))
        elif typedef.kind == "enum":
            # EXPRESS declaration order, as the TS registry keeps it: the native
            # enumeration_values export returns these members, and membership
            # checks (Table.enumContains) scan them linearly.
            start = len(self.members)
            for literal in dict.fromkeys(v.upper() for v in typedef.enum_values):
                if literal not in self.string_offsets:
                    self.string_offsets[literal] = len(self.strings)
                    self.strings.extend(literal.encode("ascii") + b"\0")
                self.members.append(self.string_offsets[literal])
            result = self.intern("enumeration", lower=start, upper=len(self.members) - start)
        else:
            result = self.expression(typedef.expression, ancestors + (name,))
        self.resolved[name] = result
        return result

    def select_leaves(self, name, ancestors):
        if name in ancestors or len(ancestors) >= self.MAX_DEPTH:
            raise ValueError(f"cyclic or excessively nested SELECT: {name}")
        typedef = self.types.get(name)
        if typedef is None:
            if name not in self.entities:
                raise ValueError(f"unknown SELECT alternative: {name}")
            return {name}
        if typedef.kind != "select":
            return {name}
        return set().union(*(self.select_leaves(member.upper(), ancestors + (name,))
                             for member in typedef.select_values))

    def homogeneous_value(self, node_id):
        kind, target, _, _, _ = self.nodes[node_id]
        # One declared element type governs the entire comparison. Mixed SELECT
        # alternatives need nominal type compatibility, which this slice omits.
        return kind in ("integer", "number", "string") or (
            kind == "list" and self.homogeneous_value(target))

    def expression(self, expression, ancestors=()):
        value = expression.strip().upper()
        if len(ancestors) >= self.MAX_DEPTH:
            raise ValueError("validation type expression nesting limit exceeded")
        aggregate = re.fullmatch(
            r"(LIST|SET|ARRAY|BAG)\s*(?:\[\s*([^:\]]+)\s*:\s*([^\]]+)\s*\])?\s+OF\s+(.+)", value)
        if aggregate:
            kind, lo, hi, child = aggregate.groups()
            flags = self.UNIQUE if kind == "SET" else 0
            while True:
                qualifier = re.match(r"(UNIQUE|OPTIONAL)\s+(.+)", child)
                if not qualifier:
                    break
                flag, child = qualifier.groups()
                flags |= self.UNIQUE if flag == "UNIQUE" else self.OPTIONAL
            bounds = []
            for token in (lo, hi):
                if token is None or token.strip() == "?":
                    bounds.append(-1)
                    if kind == "ARRAY":
                        flags |= self.UNKNOWN_BOUNDS
                elif re.fullmatch(r"-?\d+", token.strip()) and -(2**31) <= int(token) < 2**31:
                    bounds.append(int(token))
                else:
                    bounds.append(-1)
                    flags |= self.UNKNOWN_BOUNDS
            target = self.expression(child, ancestors + (value,))
            element = self.nodes[target]
            # Direct nested SELECTs were flattened already. An alias of a SELECT
            # needs a typed wrapper, so leave its equality explicitly uncovered.
            references = element[0] == "entity" or (element[0] == "select" and
                all(self.nodes[self.alternatives[i][1]][0] == "entity"
                    for i in self.select_members[element[3]:element[3] + element[4]]))
            if flags & self.UNIQUE and references:
                flags |= self.UNIQUE_REFERENCES
            elif flags & self.UNIQUE and self.homogeneous_value(target):
                flags |= self.UNIQUE_VALUES
            return self.intern(kind.lower(), target=target,
                               flags=flags, lower=bounds[0], upper=bounds[1])
        simple = re.fullmatch(r"(REAL|NUMBER|INTEGER|STRING|BOOLEAN|LOGICAL|BINARY)(?:\s*\(\s*(\d+)\s*\))?(?:\s+(FIXED))?", value)
        if simple:
            name, width, fixed = simple.groups()
            flags = (self.WIDTH if width is not None else 0) | (self.FIXED if fixed else 0)
            if (width is not None and int(width) >= 2**31) or (fixed and width is None) or (flags and name not in ("STRING", "BINARY")):
                self.unsupported_expressions.add(value)
                return 0
            if name == "REAL":
                flags |= self.REAL
            return self.intern({"REAL": "number", "NUMBER": "number", "INTEGER": "integer",
                                "STRING": "string", "BOOLEAN": "boolean", "LOGICAL": "logical",
                                "BINARY": "binary"}[name], flags=flags, upper=int(width) if width else -1)
        if re.fullmatch(r"[A-Z][A-Z0-9_]*", value):
            return self.named(value, ancestors)
        self.unsupported_expressions.add(value)
        return 0

    def entity_unique_rules(self):
        rules = []
        for owner in sorted(self.schema.entities, key=str.upper):
            entity = self.schema.entities[owner]
            labels = set()
            for ordinal, (label, references) in enumerate(entity.unique_rules):
                label = label or f"UNIQUE[{ordinal}]"
                if label.upper() in labels:
                    raise ValueError(f"duplicate UNIQUE label in {owner}: {label}")
                labels.add(label.upper())
                slots = []
                supported = len(references) <= 2
                for reference in references:
                    parts = re.split(r"\s*\\\s*|\s*\.\s*", reference)
                    declaration = parts[1] if len(parts) == 3 else owner
                    name = parts[-1]
                    if declaration.upper() not in {ancestor.upper() for ancestor in self.schema.ancestors(owner)}:
                        raise ValueError(f"unknown UNIQUE attribute owner in {owner}: {reference}")
                    matches = [(index, attr) for index, attr in self.schema.attributes_with_offset(declaration)
                               if attr.name.upper() == name.upper()]
                    if len(matches) != 1 or matches[0][0] >= 65535:
                        raise ValueError(f"unresolved UNIQUE attribute in {owner}: {reference}")
                    index, attr = matches[0]
                    slots.append(index)
                    node = self.nodes[self.expression(attr.type_expression or attr.base_type)]
                    supported &= node[0] in ("string", "entity") and not (self.derived_mask(owner) & (1 << index))
                rules.append((self.entities[owner.upper()], f"{owner}.{label}", slots, supported))
        if len(rules) > 32:
            raise ValueError("entity UNIQUE rules exceed u32 masks")
        return rules

    def render_inverse_rules(self, names):
        # Resolve FOR against the declaring schema, including inherited slots.
        # SET [0:?] imposes no cardinality constraint. A scalar is mandatory.
        rules = []
        for owner in names:
            for attr in self.schema.entity(owner).inverse:
                if attr.aggregate not in (None, "SET") or not attr.inverse_for:
                    raise ValueError(f"unsupported INVERSE declaration {owner}.{attr.name}")
                lower, upper = (attr.bound_lower, attr.bound_upper) if attr.aggregate else (1, 1)
                if lower == 0 and upper is None:
                    continue
                source = attr.base_type.upper()
                slots = [i for i, field in self.schema.attributes_with_offset(source)
                         if field.name.upper() == attr.inverse_for.upper()]
                if len(slots) != 1 or lower is None:
                    raise ValueError(f"unresolved INVERSE declaration {owner}.{attr.name}")
                rules.append((owner, source, slots[0], lower, upper, attr.name))
        if len(rules) > 64:
            raise ValueError("bounded INVERSE declarations exceed u64 masks")
        lines = ["const validation_inverse_rules = [_]validation_types.InverseRule{"]
        for owner, _, slot, lower, upper, name in rules:
            lines.append(f'    .{{ .owner = {self.entities[owner]}, .slot = {slot}, .lower = {lower}, '
                         f'.upper = {upper if upper is not None else "null"}, .name = "{name}" }},')
        lines.append("};")
        for field, side in (("sources", 1), ("required", 0)):
            masks = [sum(1 << i for i, rule in enumerate(rules)
                         if (side or rule[3]) and self.schema.is_a(name, rule[side])) for name in names]
            lines.append(f"const validation_inverse_{field} = [_]u64{{ " + ", ".join(map(str, masks)) + " };")
        return lines

    def render(self, attribute_ids):
        unique_rules = self.entity_unique_rules()
        lines = ["// Validation-only metadata. Parser and projection tables are unchanged.",
                 'const validation_types = @import("validation_types.zig");',
                 "const validation_nodes = [_]validation_types.Node{"]
        for kind, target, flags, lower, upper in self.nodes:
            lines.append(f"    .{{ .kind = .{kind}, .target = {target}, .flags = {flags}, .lower = {lower}, .upper = {upper} }},")
        lines += ["};", "const validation_attributes = [_]u16{ " + ", ".join(map(str, attribute_ids)) + " };",
                  "const validation_enum_members = [_]u32{ " + ", ".join(map(str, self.members)) + " };",
                  "const validation_enum_strings ="]
        # Splitting only at terminators keeps generated source readable and deterministic.
        strings = self.strings.decode("ascii").split("\0")[:-1]
        for index in range(0, len(strings), 8):
            chunk = "\\x00".join(strings[index:index + 8]) + "\\x00"
            lines.append(f'    "{chunk}" ++')
        lines += ['    "";', "const validation_select_alternatives = [_]validation_types.Alternative{"]
        offset = 0
        for name, node_id in self.alternatives:
            lines.append(f"    .{{ .name_offset = {offset}, .type_id = {node_id} }},")
            offset += len(name) + 1
        lines += ["};", "const validation_select_names ="]
        for index in range(0, len(self.alternatives), 6):
            chunk = "\\x00".join(name for name, _ in self.alternatives[index:index + 6]) + "\\x00"
            lines.append(f'    "{chunk}" ++')
        lines += ['    "";', "const validation_select_members = [_]u16{ " + ", ".join(map(str, self.select_members)) + " };",
                  "const validation_unique_rules = [_]validation_types.UniqueRule{"]
        offset = 0
        for owner, name, slots, supported in unique_rules:
            fields = (slots + [0, 0])[:2]
            lines.append(f"    .{{ .name_offset = {offset}, .owner = {owner}, .attributes = .{{ {fields[0]}, {fields[1]} }}, .count = {min(len(slots), 2)}, .supported = {str(supported).lower()} }},")
            offset += len(name) + 1
        lines += ["};", "const validation_unique_names ="]
        for _, name, _, _ in unique_rules:
            lines.append(f'    "{name}\\x00" ++')
        names = sorted(self.entities, key=self.entities.get)
        masks = [sum(1 << i for i, rule in enumerate(unique_rules) if self.schema.is_a(name, names[rule[0]])) for name in names]
        lines += ['    "";', "const validation_unique_masks = [_]u32{ " + ", ".join(map(str, masks)) + " };",
                  *self.render_inverse_rules(names),
                  "pub const validation_table: validation_types.Table = .{",
                  "    .inverse_rules = &validation_inverse_rules,",
                  "    .inverse_sources = &validation_inverse_sources,",
                  "    .inverse_required = &validation_inverse_required,",
                  "    .nodes = &validation_nodes,", "    .enum_members = &validation_enum_members,", "    .enum_strings = validation_enum_strings,",
                  "    .select_alternatives = &validation_select_alternatives,", "    .select_names = validation_select_names,", "    .select_members = &validation_select_members,",
                  "    .unique_rules = &validation_unique_rules,", "    .unique_names = validation_unique_names,", "    .unique_masks = &validation_unique_masks,", "};",
                  "pub const validation_coverage: validation_types.Coverage = .{",
                  f"    .named_types = {len(self.types)},", f"    .type_nodes = {len(self.nodes)},",
                  f"    .enum_types = {sum(t.kind == 'enum' for t in self.types.values())},", f"    .enum_literals = {len(self.members)},",
                  f"    .select_types = {sum(t.kind == 'select' for t in self.types.values())},",
                  f"    .select_alternatives = {len(self.alternatives)},", f"    .select_members = {len(self.select_members)},",
                  "    .select_types_unchecked = 0,",
                  f"    .width_constraints_supported = {sum(bool(node[2] & self.WIDTH) for node in self.nodes)},",
                  "    .width_constraints_unchecked = 0,",
                  f"    .dynamic_bounds_unchecked = {sum(bool(node[2] & self.UNKNOWN_BOUNDS) for node in self.nodes)},",
                  f"    .unsupported_expressions = {len(self.unsupported_expressions)},",
                  "    .derived_redeclarations = true,",
                  f"    .derived_redeclaration_count = {sum(len(e.derived_redeclarations) for e in self.schema.entities.values())},",
                  f"    .derived_entity_count = {sum(bool(mask) for mask in self.derived_masks.values())},",
                  f"    .derived_slot_count = {sum(mask.bit_count() for mask in self.derived_masks.values())},",
                  f"    .unique_reference_nodes = {sum(bool(node[2] & self.UNIQUE_REFERENCES) for node in self.nodes)},",
                  f"    .unique_value_nodes = {sum(bool(node[2] & self.UNIQUE_VALUES) for node in self.nodes)},",
                  f"    .unique_nodes_unchecked = {sum(bool(node[2] & self.UNIQUE) and not bool(node[2] & (self.UNIQUE_REFERENCES | self.UNIQUE_VALUES)) for node in self.nodes)},",
                  f"    .entity_unique_rules_supported = {sum(rule[3] for rule in unique_rules)},",
                  f"    .entity_unique_rules_unchecked = {sum(not rule[3] for rule in unique_rules)},",
                  "};",
                  "pub fn validationTypeAt(entity: u16, index: u16) ?u16 {",
                  "    return validation_attributes[attributePoolIndex(entity, index) orelse return null];", "}",
                  "pub fn derivedSlotMask(entity: u16) u64 {", "    return switch (entity) {"]
        for name, index in sorted(self.entities.items(), key=lambda item: item[1]):
            if mask := self.derived_masks[name]:
                lines.append(f"        {index} => {mask},")
        lines += ["        else => 0,", "    };", "}"]
        lines += self.render_enumeration_registry()
        return "\n".join(lines)

    def render_enumeration_registry(self):
        """Every named type that resolves to an enumeration (the TS edit-schema
        `enums` keys), sorted case-insensitively for binary search. It stays
        outside validation_table, so code that only validates (WASM included)
        does not link it."""
        names = sorted((name for name, node in self.resolved.items() if self.nodes[node][0] == "enumeration"), key=str.lower)
        lines = ["/// Enumeration types by name, sorted case-insensitively; each entry names",
                 "/// its enumeration node, whose members are in declaration order.",
                 "const enumeration_names ="]
        for index in range(0, len(names), 6):
            chunk = "\\x00".join(names[index:index + 6]) + "\\x00"
            lines.append(f'    "{chunk}" ++')
        lines += ['    "";', "const enumeration_entries = [_]validation_types.EnumerationEntry{"]
        offset = 0
        for name in names:
            lines.append(f"    .{{ .name_offset = {offset}, .node = {self.resolved[name]} }},")
            offset += len(name) + 1
        lines += ["};", "pub const enumeration_registry: validation_types.EnumerationRegistry = .{ .names = enumeration_names, .entries = &enumeration_entries };"]
        return lines
