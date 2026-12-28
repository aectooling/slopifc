import { readFileSync } from 'node:fs'
import { expect, it } from 'vitest'

import { createSlopIfc } from '../src/index.js'

const wasmBinary = readFileSync(new URL('../dist/slopifc.wasm', import.meta.url))

function model(schema: string, zone: boolean, donor: boolean) {
  const id = donor ? 42 : 12
  const tag = donor ? '1' : '0'
  const spatial = zone ? 'IFCSPATIALZONE' : 'IFCSPACE'
  const attrs = zone ? '.VENTILATION.' : '.ELEMENT.,.INTERNAL.,$'
  const furnishing = schema === 'IFC2X3' ? 'IFCFURNISHINGELEMENT' : 'IFCMEDICALDEVICE'
  const history = schema === 'IFC2X3' ? '#50' : '$'
  return new TextEncoder().encode(`ISO-10303-21;
HEADER;FILE_DESCRIPTION((''),'2;1');FILE_NAME('','2026-01-01T00:00:00',(''),(''),'','','');FILE_SCHEMA(('${schema}'));ENDSEC;
DATA;
#1=IFCPROJECT('0000000000000000000001',${history},'P',$,$,$,$,(#2),#3);
#2=IFCGEOMETRICREPRESENTATIONCONTEXT($,'Model',3,1.E-5,#4,$);
#3=IFCUNITASSIGNMENT((#5));
#4=IFCAXIS2PLACEMENT3D(#6,$,$);
#5=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);
#6=IFCCARTESIANPOINT((0.,0.,0.));
#7=IFCLOCALPLACEMENT($,#4);
#8=IFCLOCALPLACEMENT(#7,#4);
#9=IFCLOCALPLACEMENT(#8,#4);
#10=IFCBUILDING('0000000000000000000010',${history},'Hospital',$,$,#7,$,$,.ELEMENT.,$,$,$);
#11=IFCBUILDINGSTOREY('0000000000000000000011',${history},'First floor',$,$,#8,$,$,.ELEMENT.,0.);
#${id}=${spatial}('0000000000000000000012',${history},'1.01',$,$,#9,${donor ? '$,$' : "#30,'Patient room'"},${attrs});
#13=IFCRELAGGREGATES('${tag}000000000000000000013',${history},$,$,#1,(#10));
#14=IFCRELAGGREGATES('${tag}000000000000000000014',${history},$,$,#10,(#11));
#15=IFCRELAGGREGATES('${tag}000000000000000000015',${history},$,$,#11,(#${id}));
#17=IFCCARTESIANPOINT((${donor ? '2.' : '1.'},1.,0.));
#18=IFCAXIS2PLACEMENT3D(#17,$,$);
#19=IFCLOCALPLACEMENT(#9,#18);
#20=${furnishing}('${tag}000000000000000000020',${history},'${donor ? 'Bed' : 'Chair'}',$,$,#19,$,$${schema === 'IFC2X3' ? '' : ',$'});
#21=IFCRELCONTAINEDINSPATIALSTRUCTURE('${tag}000000000000000000021',${history},$,$,(#20),#${id});
${donor ? '' : `#30=IFCPRODUCTDEFINITIONSHAPE($,$,(#31));
#31=IFCSHAPEREPRESENTATION(#2,'Box','BoundingBox',(#32));
#32=IFCBOUNDINGBOX(#6,4.,3.,2.);`}
${schema !== 'IFC2X3' ? '' : `#50=IFCOWNERHISTORY(#51,#52,$,.ADDED.,$,$,$,1);
#51=IFCPERSONANDORGANIZATION(#53,#54,$);
#52=IFCAPPLICATION(#54,'1','Model','Model');
#53=IFCPERSON($,'Author',$,$,$,$,$,$);
#54=IFCORGANIZATION($,'Firm',$,$,$);`}
ENDSEC;END-ISO-10303-21;`)
}

it.each([
  ['IFC2X3', false], ['IFC4', false], ['IFC4', true], ['IFC4X3_ADD2', false], ['IFC4X3_ADD2', true],
] as const)('joins matching spatial anchors in %s (zone=%s) only when requested (#144)', async (schema, zone) => {
  const runtime = await createSlopIfc({ wasmBinary })
  const target = await runtime.openSession(model(schema, zone, false), { worker: false })
  const donor = await runtime.openSession(model(schema, zone, true), { worker: false })
  try {
    const refused = await target.planTransform({ kind: 'merge', donor })
    try {
      expect(refused.conflict).toMatchObject({ kind: 'duplicate_global_id', entity: 42n, side: 'donor' })
    } finally {
      await refused.release()
    }

    const entropy = new Uint8Array(16).fill(7)
    for (const options of [
      { regenerateDonorConflicts: true, entropy },
      { joinSpacesAndZones: true },
      { joinSpacesAndZones: true, regenerateDonorConflicts: true, entropy },
    ]) {
      const plan = await target.planTransform({ kind: 'merge', donor, ...options })
      try {
        expect(plan.conflict).toBeNull()
        expect(plan.guidChangeCount).toBe(options.joinSpacesAndZones ? 0 : 1)
        let text = ''
        const receipt = await target.writeTransform(plan, chunk => { text += new TextDecoder().decode(chunk) })
        expect(receipt.policy).toEqual(plan.policy)
        expect(plan.policy).toMatchObject({ joinSpacesAndZones: options.joinSpacesAndZones ?? false })
        const spatial = text.match(/=IFC(SPACE|SPATIALZONE)\(/g)
        expect(spatial).toHaveLength(options.joinSpacesAndZones ? 1 : 2)
        if (!options.joinSpacesAndZones) continue
        const mappings = await plan.readMappings()
        expect(mappings.find(m => m.donor === 42n)).toMatchObject({
          kind: 'spatial', target: 12n, metadataDiffers: true,
          metadataFields: expect.arrayContaining(['LongName', 'Representation']),
        })
        const bed = mappings.find(m => m.donor === 20n)!
        expect(bed.kind).toBe('remapped')
        expect(text).toContain(`(#20,#${bed.target}),#12);`)
        expect(text).toContain("#30,'Patient room'")
        expect(text).toContain('#32=IFCBOUNDINGBOX(#6,4.,3.,2.)')
        expect(text).toContain("'Chair'")
        expect(text).toContain("'Bed'")
        expect(text).toContain('IFCCARTESIANPOINT((2.,1.,0.))')
        expect(text).toContain('IFCCARTESIANPOINT((1.,1.,0.))')
        expect(text.match(/=IFCRELCONTAINEDINSPATIALSTRUCTURE\(/g)).toHaveLength(1)
      } finally {
        await plan.release()
      }
    }
  } finally {
    await donor.dispose()
    await target.dispose()
  }
})

it.each([
  [true, false], [true, true], [false, true],
] as const)('snapshots merge getters once (join=%s, regenerate=%s)', async (join, regenerate) => {
  const runtime = await createSlopIfc({ wasmBinary })
  const target = await runtime.openSession(model('IFC4', false, false), { worker: false })
  const donor = await runtime.openSession(model('IFC4', false, true), { worker: false })
  try {
    let joins = 0
    let regenerations = 0
    let donors = 0
    let seeds = 0
    class Join {
      readonly kind = 'merge'
      readonly donor = donor
      get joinSpacesAndZones() { joins++; return true }
      readonly regenerateDonorConflicts = regenerate
    }
    class JoinWithEntropy extends Join {
      readonly entropy = new Uint8Array(16).fill(7)
    }
    const changing = {
      kind: 'merge' as const,
      get donor() { return ++donors === 1 ? donor : target },
      get joinSpacesAndZones() { return ++joins !== 1 },
      get regenerateDonorConflicts() { return ++regenerations === 1 },
      get entropy() { return new Uint8Array(++seeds === 1 ? 16 : 0).fill(7) },
    }
    const request = !join ? changing : regenerate ? new JoinWithEntropy() : new Join()
    const plan = await target.planTransform(request)
    try {
      const policy = { kind: 'merge', joinSpacesAndZones: join, regenerateDonorConflicts: regenerate }
      expect(plan.policy).toEqual(policy)
      expect(plan.conflict).toBeNull()
      expect(plan.guidChangeCount).toBe(join ? 0 : 1)
      const changes = await plan.readGuidChanges()
      let text = ''
      const receipt = await target.writeTransform(plan, chunk => { text += new TextDecoder().decode(chunk) })
      expect(receipt.policy).toEqual(policy)
      const rooms = Array.from(text.matchAll(/#(\d+)=IFCSPACE\('([^']+)'/g), match => [match[1], match[2]])
      const original = ['12', '0000000000000000000012']
      const room = (await plan.readMappings()).find(mapping => mapping.donor === 42n)!
      expect(rooms).toEqual(join ? [original] : [original, [String(room.target), changes[0]!.new]])
      expect(joins).toBe(1)
      if (!join) expect([regenerations, donors, seeds]).toEqual([1, 1, 1])
    } finally {
      await plan.release()
    }
  } finally {
    await donor.dispose()
    await target.dispose()
  }
})
