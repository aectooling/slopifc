const std = @import("std");

pub fn print(w: *std.Io.Writer) !void {
    try w.writeAll(
        \\slopifc: IFC conversion tools written in Zig
        \\
        \\USAGE:
        \\  slopifc <command> [options]
        \\
        \\CORE COMMANDS:
        \\  repair-geometry <in.ifc> -o <new.ifc>
        \\  repair-faces <in.ifc> -o <new.ifc>
        \\                       Split simple warped IfcFacetedBrep faces in a new file. Holes are skipped.
        \\  convert <in.ifc> --output <out.{ifc,obj,json,step,dxf,glb}>
        \\                       Convert an IFC file to another format.
        \\                       [--geometry-scope <building|analytical|void>]
        \\                       [--geometry-report <report.json>]
        \\                       [--geometry-mode <best_effort|strict>]
        \\                       [--diagnostic-capacity <count>] (default: 0)
        \\                       [--product-ids <id,id,...>]
        \\                       [--dxf-layers <class|single|product>] [--dxf-colors <item|layer|none>]
        \\                       [--dxf-geometry <polyface|faces>] [--dxf-units <model|m|mm>]
        \\                       [--step-mode <auto|brep|tessellated>]
        \\                       [--mesh-preview] Simplify dense meshes for display (best-effort GLB only)
        \\                       [--curve-chord-error-metres <error>]
        \\                       [--curve-max-angle-radians <angle>] (default: 0.1)
        \\                       [--curve-max-segments <count>] (default: 4096)
        \\  parse <file>         Parse a STEP/IFC file and print a summary.
        \\  edit <in.ifc> --spec <edits.json|edits.csv> --output <out.ifc>
        \\                       Apply a JSON v1 or CSV v1 edit spec, then install
        \\                       the output atomically. [--in-place] [--no-replace]
        \\                       [--dry-run] [--format json|csv]
        \\  create --schema <IFC4|IFC2X3|IFC4X3_ADD2> --spec <author.json> --output <new.ifc>
        \\                       Author a new model from a JSON v1 spec.
        \\                       [--timestamp <ISO 8601>] [--no-replace] [--dry-run]
        \\  session (<in.ifc> | --schema <name>) --spec <history.json>
        \\                       Run ordered edit, query, history and save actions;
        \\                       one JSON result line each. [--keep-going]
        \\  compare <before.ifc> <after.ifc> [--head] [--page entries|products --rows N --all]
        \\                       Compare immutable IFC views. [--request request.json]
        \\                       [--before-spec edits.json] [--after-spec edits.json]
        \\  extract <in.ifc> [--product ID]... [--spatial-branch ID]... --output <out.ifc>
        \\  strip <in.ifc> [--geometry] [--properties] --output <out.ifc>
        \\  merge <target.ifc> <donor.ifc> --output <out.ifc>
        \\                       Write a new IFC and print its BLAKE2s-256 receipt.
        \\                       Use --dry-run to print the plan instead.
        \\
        \\DEBUG / DEVELOPMENT COMMANDS:
        \\  version              Print the slopifc version.
        \\  schema-entities <file>
        \\                       Bind the exact declared schema and inspect only
        \\                       entity names and inheritance. This is not validation.
        \\  schema-check --profile ifc-instance-v1 [--json] <file>
        \\                       Validate against the named bounded profile.
        \\                       --json writes a structured report to stdout.
        \\  step-roundtrip <in>  Parse -> write -> re-parse -> compare
        \\                       (round-trip fidelity check).
        \\  corpus-compare <in>  Strict eager/lazy recursive value comparison
        \\                       used by the pinned release corpus job.
        \\
    );
}
