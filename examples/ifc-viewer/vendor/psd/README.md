# buildingSMART property-set release data

The XML files are unmodified buildingSMART PSD publications, vendored from
[Standards-builds](https://github.com/buildingSMART/Standards-builds). The exact
commit, download URLs, archive entries and SHA-256 hashes are in `sources.json`.
Copyright buildingSMART International Limited. See `LICENSE.md` for CC BY-ND 4.0
and the express permission to use the specification in software development and
translate it into another computer language with attribution.

The generated JSON is a factual software index (names, applicable classes and
scalar types; surrounding XML attribute whitespace is normalized), not a modified copy of specification prose. The original XML is
preserved byte for byte. No translations, descriptions or definitions are copied
into the index. This data retains its upstream licence; the viewer code uses the
repository licence.

Coverage: six Pset_*Common sets (Wall, Slab, Column, Beam, Door, Window), separately
for IFC2X3 TC1, IFC4 ADD2 TC1 and IFC4X3 ADD2. The generator resolves inherited
class applicability and scalar kinds against the SDK's generated EXPRESS tables.
Unsupported schema releases receive no suggested templates. No release silently
falls back to another release. Only templates applicable to every selected class
are offered. Existing occurrence set names are excluded across the selection.
Only single-value scalar properties can be created; structured PSD rows are
displayed read-only. Blank template rows are skipped. Custom sets remain possible.

From `examples/ifc-viewer`, regenerate offline with:

```sh
python scripts/generate-pset-templates.py
```

`--download` refreshes the unmodified source subset and records a new upstream
commit. The generator uses `packages/wasm/src/core/schema-tables.ts`; regenerate
that SDK table through its existing workflow when adding a schema release.
