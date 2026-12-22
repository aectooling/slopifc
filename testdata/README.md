# Testdata

Small IFC inputs for the binding smoke tests and docs/examples.

| File | Used by |
|---|---|
| `column.ifc` | Python smoke test; CI LFS pull |
| `wall_with_opening.ifc` | WASM, Python, .NET, Rhino and Grasshopper smoke tests; CI LFS pull; `docs/cli.md` |
| `properties.ifc` | property tables in the parity test: every property and quantity kind, repeated names |
| `rich.ifc` | README / docs CLI & Python examples; `examples/python` default model |
| `compare-parity/` | `walls-*.ifc.txt` feed the Zig compare test; the cases replay through `bench/bindings-edit/abi-smoke.py` |
