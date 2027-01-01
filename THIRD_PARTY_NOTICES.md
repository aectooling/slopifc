# Third-party notices

The MIT License in [`LICENSE`](./LICENSE) covers slopifc's original source code
and documentation. It does not replace the rights or license terms attached to
third-party material in this repository.

## IFC schema material

The following files contain or are generated from IFC schema material
copyrighted by buildingSMART International Limited:

- `codegen/schemas/IFC2X3.exp`
- `codegen/schemas/IFC4.exp`
- `codegen/schemas/IFC4X3_ADD2.exp`
- `src/slopifc/schema/ifc2x3.zig`
- `src/slopifc/schema/ifc4.zig`
- `src/slopifc/schema/ifc4x3_add2.zig`

The IFC2X3 and IFC4 source files contain buildingSMART's copyright and use
notices. `IFC4X3_ADD2.exp` is the unmodified EXPRESS listing from the official
[IFC 4.3.2.0 publication](https://standards.buildingsmart.org/IFC/RELEASE/IFC4_3/HTML/IFC4X3_ADD2.exp),
which buildingSMART publishes under the
[Creative Commons Attribution-NoDerivatives 4.0 license](https://creativecommons.org/licenses/by-nd/4.0/).
Those terms govern the schema material. The slopifc MIT License does not
relicense it.

The bundled inputs are pinned exactly:

| File | Release and source | SHA-256 |
| --- | --- | --- |
| `codegen/schemas/IFC2X3.exp` | [IFC2X3 TC1 EXPRESS](https://standards.buildingsmart.org/IFC/RELEASE/IFC2x3/TC1/IFC2X3_TC1.exp) | `49a2f28b3922382ea25d737dbe207a909237d2b8b7c639e300cec723e92c2459` |
| `codegen/schemas/IFC4.exp` | [IFC4 ADD2 TC1 EXPRESS](https://standards.buildingsmart.org/IFC/RELEASE/IFC4/ADD2_TC1/IFC4_ADD2_TC1.exp) | `8aa0cbdbde9015796a226e325a67cfc743b338e9b4ade36e5b36b2931b5d4423` |
| `codegen/schemas/IFC4X3_ADD2.exp` | [IFC4.3 ADD2 EXPRESS](https://standards.buildingsmart.org/IFC/RELEASE/IFC4_3/HTML/IFC4X3_ADD2.exp) | `f67c8762b13a099c28082061e6f16b9ef1284ceec34069792afc702725675860` |

The exact identifiers, aliases, release names, paths, sources, checksums, and
schema inventory counts are also compiled into
`src/slopifc/schema/registry.zig` so schema-dependent code uses one registry.

## Arc tangent

The vectorised arc tangent in `src/slopifc/geom/crease_normals.zig` is derived
from `s_atan.c` and `e_atan2.c` of FreeBSD's msun, by way of
[musl](https://git.musl-libc.org/cgit/musl/tree/src/math/atan.c) and the Zig
standard library:

> Copyright (C) 1993 by Sun Microsystems, Inc. All rights reserved.
>
> Developed at SunPro, a Sun Microsystems, Inc. business. Permission to use,
> copy, modify, and distribute this software is freely granted, provided that
> this notice is preserved.

## IFC model files

The optional [GNI BIM Dataset](https://doi.org/10.5281/zenodo.19722012)
is distributed separately by Zijian Wang, Stefan Fuchs, Jiabin Wu,
Sebastian Esser, Tamira Wrabel and André Borrmann (Technical University
of Munich, Georg Nemetschek Institute, 2026) under
[CC BY 4.0](https://creativecommons.org/licenses/by/4.0/).
It is not bundled with this source snapshot.

## BCF 2.1 XML schemas

`examples/ifc-viewer/tests/bcf-2.1/*.xsd` are unmodified buildingSMART
BCF-XML 2.1 schemas from commit `92fdcf4bfaa8f0576e7562730f341fc7781e2065`
([source](https://github.com/buildingSMART/BCF-XML/tree/release_2_1/Schemas)).
Copyright buildingSMART International Ltd. The upstream project's
Creative Commons Attribution-NoDerivatives 4.0 International licence is
reproduced in `examples/ifc-viewer/tests/bcf-2.1/LICENSE`; the licence text is
from upstream's `release_3_0/LICENSE` (the 2.1 branch has no licence file).
The schemas are redistributed unchanged, for test validation only.

