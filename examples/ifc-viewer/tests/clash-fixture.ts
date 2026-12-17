/** Three 1 m cubes at engineering coordinates, plus a remote host and its fill.
 * The beam and pipe coincide. Both are 20 mm from the wall. */
export function coordinationIfc(resolved = false) {
  const x = 500000
  const placement = (id: number, offset: number) => [
    '#' + id + '=IFCCARTESIANPOINT((' + (x + offset).toFixed(3) + ',1000.,2.));',
    '#' + (id + 1) + '=IFCAXIS2PLACEMENT3D(#' + id + ',#21,#22);',
    '#' + (id + 2) + '=IFCLOCALPLACEMENT(#40,#' + (id + 1) + ');',
  ].join('\n')
  return [
    "ISO-10303-21;", "HEADER;", "FILE_DESCRIPTION(('Coordination test'),'2;1');",
    "FILE_NAME('coordination.ifc','2026-01-01T00:00:00',('test'),('test'),'slopifc','slopifc','');",
    "FILE_SCHEMA(('IFC4'));", "ENDSEC;", "DATA;",
    "#10=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);",
    "#13=IFCUNITASSIGNMENT((#10));",
    "#20=IFCCARTESIANPOINT((0.,0.,0.));",
    "#21=IFCDIRECTION((0.,0.,1.));",
    "#22=IFCDIRECTION((1.,0.,0.));",
    "#23=IFCAXIS2PLACEMENT3D(#20,#21,#22);",
    "#25=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-5,#23,$);",
    "#26=IFCGEOMETRICREPRESENTATIONSUBCONTEXT('Body','Model',*,*,*,*,#25,$,.MODEL_VIEW.,$);",
    "#30=IFCPROJECT('3t0PFb5fT24xHq4hB8b0A0',$,'Coordination',$,$,$,$,(#25),#13);",
    "#33=IFCBUILDINGSTOREY('3t0PFb5fT24xHq4hB8b0A3',$,'Level 1',$,$,#40,$,$,.ELEMENT.,0.);",
    "#34=IFCRELAGGREGATES('3t0PFb5fT24xHq4hB8b0B0',$,$,$,#30,(#33));",
    "#40=IFCLOCALPLACEMENT($,#23);",
    "#50=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,1.,1.);",
    "#51=IFCEXTRUDEDAREASOLID(#50,#23,#21,1.);",
    "#52=IFCSHAPEREPRESENTATION(#26,'Body','SweptSolid',(#51));",
    "#53=IFCPRODUCTDEFINITIONSHAPE($,$,(#52));",
    placement(60, 0), placement(70, resolved ? 5 : 1.02), placement(80, 10), placement(90, resolved ? 3 : 0),
    "#101=IFCBEAM('3t0PFb5fT24xHq4hB8b0C1',$,'Beam',$,$,#62,#53,$,$);",
    "#102=IFCPIPESEGMENT('3t0PFb5fT24xHq4hB8b0C2',$,'Pipe',$,$,#92,#53,$,$);",
    "#103=IFCWALL('3t0PFb5fT24xHq4hB8b0C3',$,'Wall',$,$,#72,#53,$,$);",
    "#104=IFCWALL('3t0PFb5fT24xHq4hB8b0C4',$,'Host',$,$,#82,#53,$,$);",
    "#105=IFCOPENINGELEMENT('3t0PFb5fT24xHq4hB8b0C5',$,'Opening',$,$,#82,$,$,$);",
    "#106=IFCWINDOW('3t0PFb5fT24xHq4hB8b0C6',$,'Window',$,$,#82,#53,$,$,$,$,$,$);",
    "#110=IFCRELVOIDSELEMENT('3t0PFb5fT24xHq4hB8b0D1',$,$,$,#104,#105);",
    "#111=IFCRELFILLSELEMENT('3t0PFb5fT24xHq4hB8b0D2',$,$,$,#105,#106);",
    "#112=IFCRELCONTAINEDINSPATIALSTRUCTURE('3t0PFb5fT24xHq4hB8b0D3',$,$,$,(#101,#102,#103,#104,#106),#33);",
    'ENDSEC;', 'END-ISO-10303-21;',
  ].join('\n')
}
