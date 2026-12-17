import { describe, expect, it } from 'vitest'
import type { IfcClashElement } from '@aectooling/slopifc-wasm'
import type { ClashEntry } from '../lib/clash-viewer'
import { clashFigure, clashReason, memberDetail, memberName } from './clash-text'

const element = (name: string, express_id = 42, ifc_class = 'IFCWALL'): IfcClashElement =>
  ({ model_id: 0, express_id, ifc_class, name, guid: '', storey: 'L1' }) as IfcClashElement

describe('clash text (spec 6.7)', () => {
  it('names a member tail first, splitting only on the spaced middle dot', () => {
    expect(memberName(element('W300 Concrete facade · South D–E'))).toBe('South D–E · W300 Concrete facade')
    // Revit-style names keep their colons: the trailing number is not a tail.
    expect(memberName(element('Basic Wall:Generic 200mm:348123'))).toBe('Basic Wall:Generic 200mm:348123')
    expect(memberName(element('Beam'))).toBe('Beam')
    expect(memberName(element('', 7, 'IFCBEAM'))).toBe('IfcBeam #7')
    expect(memberDetail(element('W300 Concrete facade · South D–E'))).toBe('IfcWall · W300 Concrete facade · South D–E')
  })

  it('reads hard, gap and was figures, and the notice names B as the rows do', () => {
    const finding = { a: element('A'), b: element('W300 Concrete facade · North C–E', 424), kind: 'clearance', penetration_depth_m: 0, clearance_distance_m: 0.018 }
    const entry = { key: 'k', marker: 1, status: 'new', models: ['m', 'm'], finding } as unknown as ClashEntry
    expect(clashFigure(entry)).toBe('gap 18 mm')
    expect(clashFigure({ ...entry, finding: { ...finding, kind: 'hard', penetration_depth_m: 0.042 } } as ClashEntry)).toBe('hard 42 mm')
    expect(clashFigure({ ...entry, status: 'resolved' })).toBe('was 18 mm')
    expect(clashReason(entry)).toBe('Clash 01: gap 18 mm with North C–E · W300 Concrete facade #424.')
    expect(clashReason({ ...entry, status: 'resolved', finding: { ...finding, b: element('', 9, 'IFCBEAM') } } as ClashEntry)).toBe('Clash 01 · resolved: was 18 mm with IfcBeam #9.')
    // Shown on B because A was deleted: A is the counterpart.
    expect(clashReason({ ...entry, status: 'resolved', finding: { ...finding, a: element('Facade · North A–C', 381) } } as ClashEntry, 'b'))
      .toBe('Clash 01 · resolved: was 18 mm with North A–C · Facade #381 (deleted).')
  })
})
