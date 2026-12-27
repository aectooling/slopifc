# Parser, schema, and validation contract

slopifc treats parsing, schema binding, and validation as separate operations.
Parsing builds a schema-neutral ordered record model. Binding selects one exact
generated schema. Validation applies one named profile to a bound model. A
successful parse is not a schema-validity or IFC-conformance claim.

## Shipped schema registry

| Release | Canonical `FILE_SCHEMA` name | Accepted aliases |
| --- | --- | --- |
| IFC2X3 TC1 | `IFC2X3` | `IFC2X3TC1` |
| IFC4 ADD2 TC1 | `IFC4` | `IFC4ADD2`, `IFC4ADD2TC1` |
| IFC4X3 ADD2 | `IFC4X3_ADD2` | None |

Names are compared case-insensitively and exactly. In particular, `IFC4X3` and
`IFC4X3_DEV` are unsupported and never fall back to IFC4 or IFC4X3 ADD2.

## Operations

| Operation | Public entry point or command | Meaning of success |
| --- | --- | --- |
| Parse | `parseBytesWithOptions`, `parseFileWithOptions`, `parse` | The supported Part 21 syntax and exchange structure were accepted. |
| Bind and inspect names | `validator.bind`, `schema-entities` | The declared name selected one exact schema and every instance name is present in it. This is not validation. |
| Validate | `validator.validate`, `schema-check --profile ifc-instance-v1` | `valid` is printed only if every profile check ran and no error was found. |

The owning parse result contains either a file or one primary parse diagnostic.
Its `deinit` method releases both the file and owned diagnostic text. The legacy
`parseBytes` and `parseFile` functions retain their previous permissive
structure behavior and duplicate-ID rejection for the compatibility period.

`strict` mode stops at the first syntax or structure error. `compatible` mode
currently has recovery-table version 1 with no entries, so it accepts exactly
the same input and emits no recovery warnings. New compatible recoveries must
be named, versioned, and diagnosed.

## Locating failures in the bindings

Python, .NET and WASM open errors identify the physical line (starting at 1)
and byte offset (starting at 0, including a UTF-8 BOM). CRLF counts as one
line break, as do LF and CR. A record error includes the STEP `#id` once the
scanner has read it. For example, a literal backslash in a STEP string must
be doubled. A single backslash before `Office` produces a message like
`MalformedToken at line 8, byte offset 142, #1: \O is not a STEP escape (use \\ for a literal backslash)`.

The location marks the failed directive, unexpected token, repeated declaration
or end of input. Errors between records have no instance ID. The scanner
counts lines on failure and does not print the record. Well-formed extension
header entries and schema-neutral reads of unknown schema names remain supported.

Opening builds an index. Validation may be the first operation to decode a
malformed value. Read-only Python and .NET models return a validation report
with a parse diagnostic containing `instance_id` and `byte_offset` when known.
Python and .NET edit models raise an exception with the location in its
message. WASM rejects `model.validate()` and `session.validate()` with the
location in the error message. Live validation reports physical offsets only
when the pinned revision is unchanged and the failed record still borrows
the original bytes. Even a header-only edit can move a record. Save and
reopen the edited file to get locations in the new bytes.

## Supported strict exchange profile

Strict parsing requires:

- ASCII source bytes, or a UTF-8 BOM followed by valid UTF-8;
- `ISO-10303-21;`, one `HEADER;`, and one unparameterized `DATA;` section;
- `FILE_DESCRIPTION`, `FILE_NAME`, and `FILE_SCHEMA` exactly once and in that
  order, with their required arities and value shapes;
- implementation level `2;1` and exactly one schema identifier;
- `ENDSEC;` after each section and `END-ISO-10303-21;` with only whitespace or
  comments afterward.

Parameterized or multiple data sections and edition 3 `ANCHOR`, `REFERENCE`,
and `SIGNATURE` sections return `UnsupportedFeature`. Complex entity-instance
syntax remains available to schema-neutral parsing and source round trips, but
the initial validation profile cannot interpret it.

The structural scanner ignores punctuation and section words inside strings
and `/* ... */` comments. Unterminated strings and comments are errors.

## Values

| Value | Strict lexical and decoded representation |
| --- | --- |
| INTEGER | Optional sign and decimal digits; decoded as `i64`. Overflow returns `ValueOutOfRange`. |
| REAL | Decimal integer part, optional fractional part, and optional decimal exponent; decoded as finite `f64`. Infinity and nonzero underflow to zero return `ValueOutOfRange`. NaN, hexadecimal floats, and locale separators are not tokens. |
| Enumeration/logical | Two surrounding dots, alphabetic first character, then ASCII letters, digits, or `_`. Schema membership is a validation check. |
| String | Apostrophe-delimited. Doubled apostrophes and doubled reverse soliduses, `\X\hh`, `\X2\...\X0\`, `\X4\...\X0\`, `\PA\` through `\PI\`, and `\S\` are decoded to UTF-8. Raw CR/LF line breaks (including within escape directives) and printer directives `\N\` and `\F\` are ignored when decoding. Malformed directives fail. |
| Binary | Double-quote-delimited hexadecimal form. The leading nibble is the unused-bit count `0...3`; padding bits must be zero. Decoded values contain packed bytes and a significant bit length. The owning instance retains the original token as part of its source body. `"0"` is empty. |
| Reference | `#` followed by decimal digits; represented as `u64`. Resolution is a validation check. |
| Aggregate | Parenthesized, comma-separated values with a maximum nesting depth of 64. |
| Typed value | An EXPRESS identifier and one parenthesized value list. Wrapper compatibility and arity are validation checks. |

The source-verbatim STEP serializer writes each original instance body, so it
retains original number, string, enumeration, and binary spelling without a
second raw slice on every decoded argument. String decoding supports STEP alphabet
pages A-I (ISO-8859-1 through -9), scoped to each string with A as the default;
the Unicode mappings include ISO-8859-7:2003 and ISO-8859-8:1999. This follows
the undated ISO-8859 references in [Part 21 edition 3, sections 2 and 6.4.3.2](https://www.steptools.com/stds/step/IS_final_p21e3.html).
Short hex escapes remain independent of the selected page. Undefined alphabet
slots and malformed directives fail strict validation; ordinary decoding retains
the complete original payload on failure. General decoded-value formatting
is deterministic, but is not advertised as a canonical Part 21 serializer.
The internal [typed-write value encoder](plans/ifc-write-edit-m1/value-encoding.md)
provides canonical ASCII string and width-preserving real output for mutations;
its f32 text round-trips through both direct decimal-to-f32 parsing and the
existing decimal-to-f64-then-narrow path. Extra significant digits are emitted
only when needed for compatibility (the two known boundary patterns use eight).

Binary lifetimes differ by surface: Zig and C borrow bytes until the file is
closed, Python copies into immutable `bytes`, and TypeScript copies into a
`Uint8Array` before the next WASM call.

## Diagnostics, limits, and validation status

Diagnostic numeric codes, phases, severities, offsets, `u64` instance IDs, and
paths are declared in `parser/diagnostic.zig`. Aggregate indexes in paths are
zero-based. Native results own messages and paths until `deinit`. The
[validation APIs](validation-api.md) return owned reports across C, Python,
TypeScript/WASM, and .NET.

`schema-check --json` exposes the same diagnostics and honest verdict through
the [CLI JSON report](./cli.md). Validation's optional `work_budget` counts both
records inserted into the ID index and records checked against the schema.
Cancellation is checked before reserving the index, between records in both
passes, and during nested value traversal. An interrupted index is never used
to diagnose unresolved references.
These are record-level limits; one record can contain many nested values.

Native entity IDs and references are `u64`. Source offsets use `usize` while
scanning and are checked when converted to `u64`. WASM rows and offsets are
`u32` because linear memory is 32-bit. Type names use `u16` interner IDs.
Capacity exhaustion reports `ResourceLimit`, range conversion reports
`ValueOutOfRange`, nesting reports `NestingLimit`, and allocator failure alone
reports `OutOfMemory`.

Validation verdict precedence is `invalid`, then `indeterminate`, then `valid`.
Stored diagnostics default to 1,000 while `observed_count` continues to count
checks that ran. Cancellation and work-budget exhaustion cause
`indeterminate` unless a completed check already proved `invalid`.

The validator checks unique IDs, reference resolution and ambiguity, known and
abstract entities, positional attribute counts, required omissions, scalar kinds,
enum literals, nested aggregate bounds and element types, and entity-reference
targets inside aggregates and SELECTs. Type aliases are resolved by the generator. BOOLEAN
accepts `.T.`/`.F.`; LOGICAL also accepts `.U.`. ENUMERATION values must be declared
literals, and strings cannot substitute for enum or logical tokens.

SELECT validation preserves declared type identity: sharing the same underlying
REAL or STRING does not make two named alternatives interchangeable. Entity
alternatives use references and accept subtypes. Other alternatives require a
typed parameter with the member's name and exactly one argument, whose type and
aggregate bounds are then checked. For example, `IfcValue` accepts
`IFCLABEL('text')`, while `IFCLABEL(123)` and a bare string are invalid.

Direct nested SELECT declarations flatten into the outer selection. A defined
alias of a SELECT keeps an additional typed-parameter layer, as specified in
[ISO 10303-21 section 12.1.8](https://www.steptools.com/stds/step/IS_final_p21e3.html).
The generator checks cycles and depth before emitting sorted, deduplicated
closures; validation does not recursively traverse a schema graph at runtime.

Explicit attributes redeclared as DERIVE retain their inherited positional slot
and require `*`, including originally optional attributes. Ordinary explicit
attributes and aggregate members cannot use that marker. This follows
[ISO 10303-21 section 12.2.6](https://www.steptools.com/stds/step/IS_final_p21e3.html).
The generator resolves redeclarations and propagates them to subtypes; computed
DERIVE attributes add no positions. Validation does not evaluate DERIVE expressions.

Generated validation metadata is separate from parser/projection tables. Its
coverage manifest counts type nodes, enum members, SELECT alternatives and closure
members, derived redeclarations and affected slots, supported/unchecked interned
width constraints, dynamic bounds, and unsupported expressions. Width/FIXED and aggregate UNIQUE/OPTIONAL
qualifiers are retained. SET and explicit UNIQUE aggregates of entity references
are checked by full Express ID, including entity-only SELECTs. Distinct instances
with equal attributes remain distinct, and ordinary LIST/BAG aggregates may repeat
references. Each repeated position produces `duplicate_aggregate` (113).
The manifest counts covered reference-unique nodes, homogeneous value-unique
nodes and remaining unchecked unique nodes separately. Homogeneous STRING,
INTEGER and NUMBER/REAL elements and ordered LIST compositions are compared by
value. Lists preserve element order and length; numeric equality does not round
wide integers through floating point, and integer/real representations of the
same exact number compare equal. Positive and negative zero are equal. String
equality uses decoded code points without case folding or Unicode normalization;
ambiguous encodings produce an indeterminate attribute diagnostic. Hash collisions
undergo full value comparison. The temporary map borrows values only during the
aggregate check and is released on failure or cancellation.

This covers IfcMove.PunchList in IFC2X3, recurrence day/week/month sets and
IfcStructuralLoadConfiguration.Locations in IFC4/IFC4X3, and unique integer indices
inside face/texture hole lists. There are 1/3/3 supported interned value-unique
nodes and 4/3/2 unchecked unique nodes, respectively. Mixed
SELECT, enumeration, binary, and SET/BAG/ARRAY-valued elements remain outside
this slice; no alias equivalence is inferred from a shared primitive type.
The validator does not evaluate EXPRESS WHERE expressions. Consequently every
schema still has zero complete `ifc-instance-v1` coverage and otherwise clean
reports remain `indeterminate`. No command describes that result as valid IFC.

STRING widths count decoded Unicode code points, including combining characters
separately; BINARY widths count significant bits, excluding padding. FIXED requires
exactly the declared width; other width declarations set a maximum. These checks
also apply inside nested aggregates and typed SELECT parameters. A mismatch uses
`attribute_type` (103). The distinction between character count and exchange-byte
length is described in [buildingSMART's IfcLabel definition](https://standards.buildingsmart.org/IFC/RELEASE/IFC4/ADD2_TC1/HTML/schema/ifcmeasureresource/lexical/ifclabel.htm).

The width manifest counts interned constraints, not the number of values
successfully checked. Ordinary opening can preserve legacy bytes or malformed
UTF-8 that strict parsing rejects. Non-ASCII values from a legacy-encoded source,
and values that are not valid UTF-8, leave width checking indeterminate and emit
`unsupported_validation_feature` at that attribute. ASCII values remain checkable;
ASCII source with STEP escapes and valid UTF-8 source with a BOM have established
decoded character counts. Validation does not guess a legacy code page or alter
opening behavior.

Inverse bounds use the active schema's FOR attribute and include subtypes.
A scalar inverse requires one referring instance. SET bounds count distinct
referring instances, including when several members of one forward list
refer to the same target. An out-of-bounds count yields `attribute_type`
with rule `inverse_bounds` and the inverse attribute name on the target.
The validator only checks counts after visiting all records, so a stopped
scan cannot create a false missing-link finding.

The profile independently checks [three hierarchies](validation-api.md) for
self-references and indirect cycles across all bundled schemas. It follows
only unambiguous, type-compatible links in the specified attributes. After
the inverse checks, an iterative depth-first walk visits aggregation,
local placement and complex property links separately, in that order.
Roots and outgoing links follow first occurrence in the saved records.
Each edge back to an active ancestor (including the current node) yields
`reference_cycle` (116) on the closing record. Links to completed nodes
allow shared subgraphs. The validator visits each stored link once and
does not enumerate every possible path around a cycle. This check leaves
the WHERE omission and generated coverage counts unchanged.

Entity UNIQUE rules currently support one or two declared string/reference
attributes. The generator resolves inherited slots and emits applicable-rule masks
for each entity type; a parent's rule spans its entire population, including
different subtypes. String keys compare decoded code points case-sensitively,
without Unicode normalization; reference keys compare full Express IDs. Composite
keys compare every component, and hash collisions undergo complete key comparison.
`duplicate_unique` (114) reports each repeated key after its first occurrence,
with the EXPRESS rule name in `rule_id` (for example `IfcApplication.UR2`). A
single-attribute rule includes its attribute path; composite duplicates use null.

This follows EXPRESS instance equality and population scope in ISO 10303-11
sections 9.2.2.1 and 9.2.3 ([published JIS translation](https://kikakurui.com/b3/B3700-11-2002-01.html)).
Omitted, computed, malformed, ambiguously encoded, or otherwise unsupported keys
are not compared; they produce an indeterminate diagnostic naming the rule.
Supported-rule counts describe declarations, not proof that every instance key
was checkable. All bundled rules fit this slice (17 IFC2X3 rules; four each for
IFC4 and IFC4X3), while the complete profile remains incomplete. Rule metadata is
validation-only, and its temporary hash map borrows values only during validation.

Value traversal is capped at the parser's aggregate nesting limit and polls
cancellation inside aggregates. Unsupported or depth-limited checks remain
indeterminate; they are not inferred type mismatches. Version 1 work budgets
count records. [Version 2](validation-api.md) also charges individual values
and rule visits.

Reference uniqueness uses a temporary set per checked aggregate, released before
returning or on cancellation/allocation failure. It adds no work to file opening,
querying or geometry preparation. Equality follows EXPRESS instance identity
([ISO 10303-11 sections 8.2 and 12.2.2, JIS translation](https://kikakurui.com/b3/B3700-11-2002-01.html));
it does not traverse entity attributes.

CLI exit statuses are stable: `0` success, `1` arguments, `2` parse, `3`
geometry, `4` I/O or operational failure, `5` schema bind, `6` invalid, and `7`
indeterminate.

The scheduled and release corpus job downloads
`buildingSMART/Certification-datasets` at commit
`e6f1c1d80ac216e1c1d6f88d4650f13d8c8277b7`, verifies archive SHA-256
`2ad80433565d5d83c1dd0ab7cae2ad6edc4c8a0d04bfdc9a8f61193eb6e09fb9`,
and recursively compares every eager and lazy decoded value. It publishes file
hashes, schema names, counts, results, and diagnostics as JSON. Ordinary pull
requests use local fixtures and do not depend on the upstream service.
