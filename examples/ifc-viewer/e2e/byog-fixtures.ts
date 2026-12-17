// Two occurrences share one shape in a translated, quarter-turned millimetre storey.
export const rotatedStorey = `ISO-10303-21;
HEADER;
FILE_DESCRIPTION(('ViewDefinition [CoordinationView]'),'2;1');
FILE_NAME('rotated-mm.ifc','2026-01-01T00:00:00',('Viewer'),('Viewer'),'Viewer','Viewer','');
FILE_SCHEMA(('IFC4'));
ENDSEC;
DATA;
#1=IFCSIUNIT(*,.LENGTHUNIT.,.MILLI.,.METRE.);
#2=IFCUNITASSIGNMENT((#1));
#3=IFCCARTESIANPOINT((0.,0.,0.));
#4=IFCAXIS2PLACEMENT3D(#3,$,$);
#5=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,0.01,#4,$);
#6=IFCGEOMETRICREPRESENTATIONSUBCONTEXT('Body','Model',*,*,*,*,#5,$,.MODEL_VIEW.,$);
#7=IFCPROJECT('0000000000000000000007',$,'Project',$,$,$,$,(#5),#2);
#8=IFCCARTESIANPOINT((4000.,-2000.,1000.));
#9=IFCDIRECTION((0.,1.,0.));
#10=IFCAXIS2PLACEMENT3D(#8,#15,#9);
#11=IFCLOCALPLACEMENT($,#10);
#12=IFCBUILDINGSTOREY('0000000000000000000012',$,'Rotated storey',$,$,#11,$,$,.ELEMENT.,1000.);
#80=IFCCARTESIANPOINT((0.,0.,5000.));
#81=IFCAXIS2PLACEMENT3D(#80,$,$);
#82=IFCLOCALPLACEMENT(#11,#81);
#83=IFCBUILDINGSTOREY('0000000000000000000083',$,'Upper storey',$,$,#82,$,$,.ELEMENT.,6000.);
#13=IFCRELAGGREGATES('0000000000000000000013',$,$,$,#7,(#12,#83));
#14=IFCRECTANGLEPROFILEDEF(.AREA.,$,$,650.,700.);
#15=IFCDIRECTION((0.,0.,1.));
#16=IFCEXTRUDEDAREASOLID(#14,#4,#15,900.);
#17=IFCSHAPEREPRESENTATION(#6,'Body','SweptSolid',(#16));
#18=IFCPRODUCTDEFINITIONSHAPE($,$,(#17));
#19=IFCCARTESIANPOINT((-1600.,0.,0.));
#20=IFCAXIS2PLACEMENT3D(#19,$,$);
#21=IFCLOCALPLACEMENT(#11,#20);
#22=IFCCARTESIANPOINT((1600.,0.,0.));
#23=IFCAXIS2PLACEMENT3D(#22,$,$);
#24=IFCLOCALPLACEMENT(#82,#23);
#25=IFCBUILDINGELEMENTPROXY('0000000000000000000025',$,'West plinth',$,$,#21,#18,$,.NOTDEFINED.);
#26=IFCBUILDINGELEMENTPROXY('0000000000000000000026',$,'East plinth',$,$,#24,#18,$,.NOTDEFINED.);
#27=IFCRELCONTAINEDINSPATIALSTRUCTURE('0000000000000000000027',$,$,$,(#25),#12);
#84=IFCRELCONTAINEDINSPATIALSTRUCTURE('0000000000000000000084',$,$,$,(#26),#83);
ENDSEC;
END-ISO-10303-21;`

export function twoMaterialGlb() {
  const bin = Buffer.from(new Float32Array([
    0, 0, 0, 0.7, 0, 0, 0, 0.9, 0,
    0, 0, 0, 0, 0.9, 0, 0, 0, 0.8,
    0, 0, 1, 0, 0, 1, 0, 0, 1,
  ]).buffer)
  const json = Buffer.from(JSON.stringify({
    asset: { version: '2.0' }, scene: 0, scenes: [{ nodes: [0, 1] }], nodes: [{ mesh: 0 }, { mesh: 0, translation: [0.8, 0, 0] }],
    meshes: [{ primitives: [{ attributes: { POSITION: 0, NORMAL: 2 }, material: 0 }, { attributes: { POSITION: 1 }, material: 1 }] }],
    materials: ['Coral', 'Jade'].map((name, i) => ({ name, doubleSided: true, pbrMetallicRoughness: { baseColorFactor: i ? [0, 0.8, 0.2, 1] : [1, 0.1, 0.05, 1] } })),
    buffers: [{ byteLength: bin.length }], bufferViews: [0, 36, 72].map(byteOffset => ({ buffer: 0, byteOffset, byteLength: 36 })),
    accessors: [[0.7, 0.9, 0], [0, 0.9, 0.8], [0, 0, 1]].map((max, bufferView) => ({
      bufferView, componentType: 5126, count: 3, type: 'VEC3', min: bufferView === 2 ? max : [0, 0, 0], max,
    })),
  }))
  const padded = Math.ceil(json.length / 4) * 4
  const buffer = Buffer.alloc(28 + padded + bin.length, 0x20)
  buffer.write('glTF'); buffer.writeUInt32LE(2, 4); buffer.writeUInt32LE(buffer.length, 8)
  buffer.writeUInt32LE(padded, 12); buffer.write('JSON', 16); json.copy(buffer, 20)
  buffer.writeUInt32LE(bin.length, 20 + padded); buffer.write('BIN\0', 24 + padded); bin.copy(buffer, 28 + padded)
  return { name: 'Stool.glb', mimeType: 'model/gltf-binary', buffer }
}

export const replacements = {
  stl: [{ name: 'fin.stl', mimeType: 'application/octet-stream', buffer: Buffer.from('solid fin\nfacet normal 0 -1 0\nouter loop\nvertex 0 0 0\nvertex 2 0 0\nvertex 0 0 1\nendloop\nendfacet\nendsolid fin') }],
  obj: [
    { name: 'fin.obj', mimeType: 'text/plain', buffer: Buffer.from('mtllib fin.mtl\nusemtl Amber\nv 0 0 0\nv 2 0 0\nv 0 0 1\nf 1 2 3') },
    { name: 'fin.mtl', mimeType: 'text/plain', buffer: Buffer.from('newmtl Amber\nKd 1 0.5 0\nd 0.7') },
  ],
}
