export interface IdsOptions {
  maxFailures?: number
  workBudget?: number | bigint
  memoryLimit?: number
  signal?: AbortSignal
}
export type IdsStatus = 'pass' | 'fail' | 'indeterminate' | 'unsupported_pattern' | 'skipped'
export interface IdsSpecification {
  specId: string
  name: string
  status: IdsStatus
  applicableCount: number
  passedCount: number
  failedCount: number
  unsupportedCount: number
  minOccurs: number
  maxOccurs: number
}
export interface IdsFailure {
  expressId: string
  globalId: string | null
  entityType: string
  specIndex: number
  specId: string
  facetIndex: number
  facetKind: 'entity' | 'attribute' | 'property' | 'classification' | 'material' | 'partOf'
  cardinality: 'required' | 'optional' | 'prohibited'
  status: 'fail'
  expected: string
  actual: string | null
}
export interface IdsReportV1 {
  version: 1
  stamp: { owner: string; revision: string; storage: string }
  schema: string
  verdict: 'pass' | 'fail' | 'indeterminate'
  stop: null | 'work_budget' | 'memory_limit' | 'cancelled'
  elapsed_ms: number | null
  consumed_work: number
  specifications: IdsSpecification[]
  failures: IdsFailure[]
  totalFailures: number
  truncated: boolean
}
