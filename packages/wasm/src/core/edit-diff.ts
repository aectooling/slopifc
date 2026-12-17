import { IfcAbiError } from '../errors.js'
export type IfcDiffBaseline = 'original' | 'saved'
export type IfcRecordChange = {
  expressID: bigint
  kind: 'modified' | 'added' | 'removed'
  before: string | null
  after: string | null
  geometryChanged: boolean
  attributes: { attribute: number; before: string | null; after: string | null }[]
}
export type IfcEditDiff = { baseline: IfcDiffBaseline; revision: number; baselineRevision: number; records: IfcRecordChange[]; headerChanged?: true }
export function decodeEditDiff(bytes: Uint8Array, baseline: IfcDiffBaseline): IfcEditDiff {
  const view = new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength), decoder = new TextDecoder('utf-8', { fatal: true })
  let offset = 0
  const u32 = () => { const value = view.getUint32(offset, true); offset += 4; return value }
  const u64 = () => { const value = view.getBigUint64(offset, true); offset += 8; return value }
  const string = () => { const length = u32(); if (length === 0xffffffff) return null; const end = offset + length; if (end > bytes.length) throw new IfcAbiError('Invalid diff string span'); const value = decoder.decode(bytes.subarray(offset, end)); offset = end; return value }
  const version = u32()
  if (version !== 1 && version !== 2) throw new IfcAbiError('Unsupported edit diff wire version')
  const count = u32(), revision = Number(u64()), baselineRevision = Number(u64())
  if (!Number.isSafeInteger(revision) || !Number.isSafeInteger(baselineRevision)) throw new IfcAbiError('Unsafe edit diff revision')
  const headerFlag = version === 2 ? u32() : 0
  if (headerFlag > 1) throw new IfcAbiError('Invalid edit diff header flag')
  const records: IfcRecordChange[] = []
  for (let i = 0; i < count; i++) {
    const expressID = u64(), code = u32(), geometryChanged = u32() !== 0, before = string(), after = string(), attributes: IfcRecordChange['attributes'] = []
    if (code > 2) throw new IfcAbiError('Invalid edit diff change kind')
    const length = u32()
    for (let j = 0; j < length; j++) attributes.push({ attribute: u32(), before: string(), after: string() })
    records.push({ expressID, kind: (['modified', 'added', 'removed'] as const)[code]!, before, after, geometryChanged, attributes })
  }
  if (offset !== bytes.length) throw new IfcAbiError('Unexpected trailing diff bytes')
  records.sort((a, b) => a.expressID < b.expressID ? -1 : a.expressID > b.expressID ? 1 : 0)
  return { baseline, revision, baselineRevision, records, ...(headerFlag === 1 ? { headerChanged: true } : {}) }
}
