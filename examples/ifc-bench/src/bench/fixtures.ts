/**
 * In-browser synthetic IFC4 fixture generator for immediate read/query/edit/save
 * benchmarking without hunting for a local `.ifc` file.
 */

import { BENCH_ISO_TIMESTAMP, benchGuid } from './workload'

export const SYNTHETIC_FIXTURE_PRODUCTS = 4_000

const STOREY_COUNT = 5

const PRODUCT_CLASSES = [
  'IFCWALL',
  'IFCSLAB',
  'IFCCOLUMN',
  'IFCBEAM',
  'IFCDOOR',
  'IFCWINDOW',
  'IFCMEMBER',
  'IFCPLATE',
  'IFCRAILING',
  'IFCSTAIR',
  'IFCCOVERING',
  'IFCBUILDINGELEMENTPROXY',
] as const

const TYPE_CLASSES = [
  'IFCWALLTYPE',
  'IFCSLABTYPE',
  'IFCCOLUMNTYPE',
  'IFCBEAMTYPE',
  'IFCDOORTYPE',
  'IFCWINDOWTYPE',
  'IFCMEMBERTYPE',
  'IFCPLATETYPE',
  'IFCRAILINGTYPE',
  'IFCSTAIRTYPE',
  'IFCCOVERINGTYPE',
  'IFCBUILDINGELEMENTPROXYTYPE',
] as const

const MATERIAL_NAMES = [
  'Concrete',
  'Steel',
  'Timber',
  'Glass',
  'Gypsum',
  'Aluminum',
] as const

function stepReal(value: number): string {
  return value.toFixed(2).replace(/0+$/, '')
}

/**
 * Generates a realistic in-browser IFC4 STEP model (~5.2 MB / ~92k entities at
 * the default 4,000 products) containing `productCount` placed `IfcProduct`
 * instances distributed across 12 IFC classes and 5 building storeys, each
 * with its own extruded polyline representation, `IfcPropertySet` with six
 * typed `IfcPropertySingleValue` entries, `IfcRelDefinesByType` and
 * `IfcRelAssociatesMaterial` relationships.
 */
export function buildSyntheticIfc(productCount = SYNTHETIC_FIXTURE_PRODUCTS): {
  name: string
  bytes: ArrayBuffer
} {
  const lines: string[] = [
    'ISO-10303-21;',
    'HEADER;',
    "FILE_DESCRIPTION(('IFC Engine Bench synthetic fixture'),'2;1');",
    `FILE_NAME('synthetic-${productCount}.ifc','${BENCH_ISO_TIMESTAMP}',(''),(''),'ifc-bench','ifc-bench','');`,
    "FILE_SCHEMA(('IFC4'));",
    'ENDSEC;',
    'DATA;',
    "#1=IFCPERSON($,'Bench',$,$,$,$,$,$);",
    "#2=IFCORGANIZATION($,'IFC Bench',$,$,$);",
    '#3=IFCPERSONANDORGANIZATION(#1,#2,$);',
    "#4=IFCAPPLICATION(#2,'1','IFC Bench','ifc-bench');",
    '#5=IFCOWNERHISTORY(#3,#4,$,.ADDED.,1767225600,$,$,1767225600);',
    '#6=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);',
    '#7=IFCSIUNIT(*,.AREAUNIT.,$,.SQUARE_METRE.);',
    '#8=IFCSIUNIT(*,.VOLUMEUNIT.,$,.CUBIC_METRE.);',
    '#9=IFCSIUNIT(*,.PLANEANGLEUNIT.,$,.RADIAN.);',
    '#10=IFCUNITASSIGNMENT((#6,#7,#8,#9));',
    '#11=IFCCARTESIANPOINT((0.,0.,0.));',
    '#12=IFCAXIS2PLACEMENT3D(#11,$,$);',
    "#13=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-5,#12,$);",
    "#14=IFCGEOMETRICREPRESENTATIONSUBCONTEXT('Body','Model',*,*,*,*,#13,$,.MODEL_VIEW.,$);",
    `#15=IFCPROJECT('${benchGuid(15)}',#5,'Synthetic Bench',$,$,$,$,(#13),#10);`,
    '#16=IFCLOCALPLACEMENT($,#12);',
    `#17=IFCSITE('${benchGuid(17)}',#5,'Site',$,$,#16,$,$,.ELEMENT.,$,$,$,$,$);`,
    '#18=IFCLOCALPLACEMENT(#16,#12);',
    `#19=IFCBUILDING('${benchGuid(19)}',#5,'Building',$,$,#18,$,$,.ELEMENT.,$,$,$);`,
    `#20=IFCRELAGGREGATES('${benchGuid(20)}',#5,$,$,#15,(#17));`,
    `#21=IFCRELAGGREGATES('${benchGuid(21)}',#5,$,$,#17,(#19));`,
    '#22=IFCDIRECTION((0.,0.,1.));',
    '#23=IFCDIRECTION((1.,0.,0.));',
  ]

  let nextId = 100

  // Five building storeys so spatial containment resembles a multi-level export.
  const storeyIds: number[] = []
  const storeyPlaceIds: number[] = []
  const storeyMembers: string[][] = []
  for (let storey = 0; storey < STOREY_COUNT; storey += 1) {
    const elevation = stepReal(storey * 3.5)
    const ptId = nextId++
    const axisId = nextId++
    const placeId = nextId++
    const storeyId = nextId++
    lines.push(`#${ptId}=IFCCARTESIANPOINT((0.,0.,${elevation}));`)
    lines.push(`#${axisId}=IFCAXIS2PLACEMENT3D(#${ptId},$,$);`)
    lines.push(`#${placeId}=IFCLOCALPLACEMENT(#18,#${axisId});`)
    lines.push(
      `#${storeyId}=IFCBUILDINGSTOREY('${benchGuid(storeyId)}',#5,'Storey ${storey + 1}',$,$,#${placeId},$,$,.ELEMENT.,${elevation});`,
    )
    storeyIds.push(storeyId)
    storeyPlaceIds.push(placeId)
    storeyMembers.push([])
  }
  const storeyAggId = nextId++
  lines.push(
    `#${storeyAggId}=IFCRELAGGREGATES('${benchGuid(storeyAggId)}',#5,$,$,#19,(${storeyIds.map((id) => `#${id}`).join(',')}));`,
  )

  const materialIds: number[] = []
  const materialMembers: string[][] = []
  for (const name of MATERIAL_NAMES) {
    const id = nextId++
    lines.push(`#${id}=IFCMATERIAL('${name}',$,$);`)
    materialIds.push(id)
    materialMembers.push([])
  }

  const typeIds: number[] = []
  const typeMembers: string[][] = []
  for (let index = 0; index < TYPE_CLASSES.length; index += 1) {
    const id = nextId++
    const typeClass = TYPE_CLASSES[index]
    const extra =
      typeClass === 'IFCDOORTYPE' || typeClass === 'IFCWINDOWTYPE'
        ? ',.NOTDEFINED.,.NOTDEFINED.,$,$'
        : ',.NOTDEFINED.'
    lines.push(
      `#${id}=${typeClass}('${benchGuid(id)}',#5,'Type ${index + 1}',$,$,$,$,$,$${extra});`,
    )
    typeIds.push(id)
    typeMembers.push([])
  }

  for (let index = 0; index < productCount; index += 1) {
    // Weighted distribution so common and long-tail classes both exist.
    const bucket = index % 32
    const classIndex =
      bucket < 8
        ? 0
        : bucket < 14
          ? 1
          : bucket < 19
            ? 2
            : bucket < 23
              ? 3
              : bucket < 26
                ? 4
                : bucket < 28
                  ? 5
                  : 6 + (index % (PRODUCT_CLASSES.length - 6))
    const cls = PRODUCT_CLASSES[classIndex]
    const storeyIndex = index % STOREY_COUNT
    const x = stepReal((index % 50) * 3.2)
    const y = stepReal(Math.floor(index / 50) * 3.2)

    const ptId = nextId++
    const axisId = nextId++
    const placeId = nextId++
    lines.push(`#${ptId}=IFCCARTESIANPOINT((${x},${y},0.));`)
    lines.push(`#${axisId}=IFCAXIS2PLACEMENT3D(#${ptId},#22,#23);`)
    lines.push(
      `#${placeId}=IFCLOCALPLACEMENT(#${storeyPlaceIds[storeyIndex]},#${axisId});`,
    )

    // Per-product extruded polyline representation (~11 geometry entities/element).
    const width = stepReal(1.5 + (index % 5) * 0.4)
    const thickness = stepReal(0.25 + (index % 3) * 0.1)
    const height = stepReal(2.6 + (index % 4) * 0.2)
    const p1 = nextId++
    const p2 = nextId++
    const p3 = nextId++
    const p4 = nextId++
    const polylineId = nextId++
    const profileId = nextId++
    const solidPtId = nextId++
    const solidAxisId = nextId++
    const solidId = nextId++
    const shapeId = nextId++
    const defId = nextId++
    lines.push(`#${p1}=IFCCARTESIANPOINT((0.,0.));`)
    lines.push(`#${p2}=IFCCARTESIANPOINT((${width},0.));`)
    lines.push(`#${p3}=IFCCARTESIANPOINT((${width},${thickness}));`)
    lines.push(`#${p4}=IFCCARTESIANPOINT((0.,${thickness}));`)
    lines.push(`#${polylineId}=IFCPOLYLINE((#${p1},#${p2},#${p3},#${p4},#${p1}));`)
    lines.push(
      `#${profileId}=IFCARBITRARYCLOSEDPROFILEDEF(.AREA.,$,#${polylineId});`,
    )
    lines.push(`#${solidPtId}=IFCCARTESIANPOINT((0.,0.,0.));`)
    lines.push(`#${solidAxisId}=IFCAXIS2PLACEMENT3D(#${solidPtId},#22,#23);`)
    lines.push(
      `#${solidId}=IFCEXTRUDEDAREASOLID(#${profileId},#${solidAxisId},#22,${height});`,
    )
    lines.push(
      `#${shapeId}=IFCSHAPEREPRESENTATION(#14,'Body','SweptSolid',(#${solidId}));`,
    )
    lines.push(`#${defId}=IFCPRODUCTDEFINITIONSHAPE($,$,(#${shapeId}));`)

    const prodId = nextId++
    const tail =
      cls === 'IFCDOOR' || cls === 'IFCWINDOW'
        ? ',2.1,0.9,.NOTDEFINED.,$,$'
        : ',.NOTDEFINED.'
    lines.push(
      `#${prodId}=${cls}('${benchGuid(prodId)}',#5,'Element ${index}',$,$,#${placeId},#${defId},$${tail});`,
    )
    storeyMembers[storeyIndex].push(`#${prodId}`)
    typeMembers[classIndex].push(`#${prodId}`)
    materialMembers[classIndex % MATERIAL_NAMES.length].push(`#${prodId}`)

    // Per-product property set matching typical BIM exports.
    const propRefId = nextId++
    const propBearingId = nextId++
    const propExternalId = nextId++
    const propFireId = nextId++
    const propThermalId = nextId++
    const propMarkId = nextId++
    const psetId = nextId++
    const relPropId = nextId++
    lines.push(
      `#${propRefId}=IFCPROPERTYSINGLEVALUE('Reference',$,IFCIDENTIFIER('T-${classIndex}-${index % 20}'),$);`,
    )
    lines.push(
      `#${propBearingId}=IFCPROPERTYSINGLEVALUE('LoadBearing',$,IFCBOOLEAN(.${index % 2 === 0 ? 'T' : 'F'}.),$);`,
    )
    lines.push(
      `#${propExternalId}=IFCPROPERTYSINGLEVALUE('IsExternal',$,IFCBOOLEAN(.${index % 3 === 0 ? 'T' : 'F'}.),$);`,
    )
    lines.push(
      `#${propFireId}=IFCPROPERTYSINGLEVALUE('FireRating',$,IFCLABEL('REI60'),$);`,
    )
    lines.push(
      `#${propThermalId}=IFCPROPERTYSINGLEVALUE('ThermalTransmittance',$,IFCTHERMALTRANSMITTANCEMEASURE(0.24),$);`,
    )
    lines.push(
      `#${propMarkId}=IFCPROPERTYSINGLEVALUE('Mark',$,IFCLABEL('M-${index}'),$);`,
    )
    lines.push(
      `#${psetId}=IFCPROPERTYSET('${benchGuid(psetId)}',#5,'Pset_ElementCommon',$,(#${propRefId},#${propBearingId},#${propExternalId},#${propFireId},#${propThermalId},#${propMarkId}));`,
    )
    lines.push(
      `#${relPropId}=IFCRELDEFINESBYPROPERTIES('${benchGuid(relPropId)}',#5,$,$,(#${prodId}),#${psetId});`,
    )
  }

  for (let storey = 0; storey < STOREY_COUNT; storey += 1) {
    if (storeyMembers[storey].length === 0) continue
    const relId = nextId++
    lines.push(
      `#${relId}=IFCRELCONTAINEDINSPATIALSTRUCTURE('${benchGuid(relId)}',#5,$,$,(${storeyMembers[storey].join(',')}),#${storeyIds[storey]});`,
    )
  }
  for (let index = 0; index < typeIds.length; index += 1) {
    if (typeMembers[index].length === 0) continue
    const relId = nextId++
    lines.push(
      `#${relId}=IFCRELDEFINESBYTYPE('${benchGuid(relId)}',#5,$,$,(${typeMembers[index].join(',')}),#${typeIds[index]});`,
    )
  }
  for (let index = 0; index < materialIds.length; index += 1) {
    if (materialMembers[index].length === 0) continue
    const relId = nextId++
    lines.push(
      `#${relId}=IFCRELASSOCIATESMATERIAL('${benchGuid(relId)}',#5,$,$,(${materialMembers[index].join(',')}),#${materialIds[index]});`,
    )
  }

  lines.push('ENDSEC;', 'END-ISO-10303-21;', '')
  const encoded = new TextEncoder().encode(lines.join('\n'))
  return {
    name: `synthetic-${productCount}.ifc`,
    bytes: encoded.buffer.slice(
      encoded.byteOffset,
      encoded.byteOffset + encoded.byteLength,
    ),
  }
}
