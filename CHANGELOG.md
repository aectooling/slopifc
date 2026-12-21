# Changelog

## Unreleased

- Draw `IfcLShapeProfileDef`, `IfcTShapeProfileDef`, `IfcRoundedRectangleProfileDef`, `IfcEllipseProfileDef` and `IfcDerivedProfileDef`, and arbitrary profiles bounded by a whole circle or ellipse, wherever a solid sweeps a profile (#26).

## 0.2.3

- Restore missing frame and socket geometry, preserve thin shell faces and correct volumes for banked sweeps.
- Support IFC4.3 stations and sectioned solids. Improve opening cuts in inherited and faceted geometry.
- Align GlobalId and reference handling across bindings, and match IDS version, pattern, integer and tolerance rules.
- Preserve analytic STEP cylinders and handle conversion-based length units in exports.

## 0.2.2

- Improve wall opening meshes, including rotated and mitred walls, and handle polygonal clipping boundaries.
- Use the model origin by default for Python geometry, matching .NET and WebAssembly.
- Keep valid products in OBJ, STEP and DXF exports and update the WebAssembly build for 32-bit targets.
- Package the .NET 8 binding with native libraries for Windows, Linux and macOS.
