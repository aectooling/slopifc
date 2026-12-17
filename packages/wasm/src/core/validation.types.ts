/** Partial instance checks on an already opened file, not full IFC conformance. */
export interface IfcValidationOptions {
  /** Diagnostic cap, defaults to 1000. Zero retains counts/verdict only. */
  readonly maxDiagnostics?: number
  /** Record indexing/validation budget. Excludes parsing/materialization and is not a time limit. */
  readonly workBudget?: bigint | number
}

export interface IfcValidationDiagnostic {
  readonly code: number
  readonly name: string
  readonly phase: 'parse' | 'bind' | 'validate'
  readonly severity: 'error' | 'warning'
  readonly byte_offset: number | null
  readonly byte_length: number | null
  /** Decimal u64 string; never converted to a JavaScript number. */
  readonly instance_id: string | null
  readonly attribute_path: string | null
  readonly declared_schema_name: string | null
  readonly schema_release: string | null
  readonly rule_id: string | null
  readonly message: string
}

/** Owned JSON-format-v1 report, safe to retain after model.close(). */
export interface IfcValidationReport {
  readonly format_version: 1
  readonly phase: 'bind' | 'validate'
  readonly profile: 'ifc-instance-v1'
  readonly verdict: 'valid' | 'invalid' | 'indeterminate' | null
  readonly schema_release: string | null
  readonly stored_count: number
  readonly observed_count: number
  readonly truncated: boolean
  readonly diagnostics: readonly IfcValidationDiagnostic[]
}
