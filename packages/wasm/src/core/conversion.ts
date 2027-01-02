import { IfcInvalidArgumentError } from '../errors.js'
import { checkConvertOptions } from './option-keys.js'
import { resolveGeometrySelection } from './prepare-options.js'
import type {
  IfcConversionFormat,
  IfcConversionScope,
  IfcConvertOptions,
} from './conversion.types.js'

export type {
  IfcConversionFormat,
  IfcConversionGeometryOptions,
  IfcConversionResult,
  IfcConversionScope,
  IfcConvertOptions,
} from './conversion.types.js'

const FORMAT_INFO: Readonly<
  Record<
    IfcConversionFormat,
    { extension: string; mediaType: string; geometry: boolean }
  >
> = {
  ifc: { extension: '.ifc', mediaType: 'application/x-step', geometry: false },
  json: { extension: '.json', mediaType: 'application/json', geometry: false },
  obj: { extension: '.obj', mediaType: 'model/obj', geometry: true },
  step: { extension: '.step', mediaType: 'application/step', geometry: true },
  dxf: { extension: '.dxf', mediaType: 'image/vnd.dxf', geometry: true },
  glb: { extension: '.glb', mediaType: 'model/gltf-binary', geometry: true },
}

const ALL_SCOPES = new Set<IfcConversionScope>([
  'building',
  'analytical',
  'void',
])

export function resolveConvertOptions(
  options: IfcConvertOptions,
  sourceName = 'model.ifc',
) {
  checkConvertOptions(options)
  if (options.dxf !== undefined && (options.format !== 'dxf' || options.dxf === null ||
      typeof options.dxf !== 'object' || Array.isArray(options.dxf))) {
    throw new IfcInvalidArgumentError('dxf options require an object and DXF output')
  }
  if (options.stepMode !== undefined && options.format !== 'step') {
    throw new IfcInvalidArgumentError('stepMode requires STEP output')
  }
  const dxf = options.dxf
  const choice = (value: string | undefined, allowed: readonly string[], key: string) => {
    if (value === undefined) return 0
    const index = allowed.indexOf(value)
    if (index < 0) throw new IfcInvalidArgumentError(`invalid ${key}, expected ${allowed.join(' or ')}`)
    return index
  }
  // Same bit layout as wasm/output_exports.zig. Default conversions use zero.
  const formatFlags =
    (choice(dxf?.layers, ['class', 'single', 'product'], 'dxf.layers') << 4) |
    (choice(dxf?.colors, ['item', 'layer', 'none'], 'dxf.colors') << 6) |
    (choice(dxf?.units, ['model', 'm', 'mm'], 'dxf.units') << 8) |
    (choice(dxf?.geometry, ['polyface', 'faces'], 'dxf.geometry') << 10) |
    (choice(options.stepMode, ['auto', 'brep', 'tessellated'], 'stepMode') << 11)

  const info = Object.hasOwn(FORMAT_INFO, options.format) ? FORMAT_INFO[options.format] : undefined
  if (info === undefined) {
    throw new IfcInvalidArgumentError(
      `unknown conversion format ${String(options.format)}`,
    )
  }
  if (!info.geometry && options.geometry !== undefined) {
    throw new IfcInvalidArgumentError(
      `geometry options are not valid for ${options.format} conversion`,
    )
  }

  const scopes = info.geometry
    ? [...(options.geometry?.scopes ?? ['building'])]
    : []
  const diagnostics = options.geometry?.diagnostics ?? 'off'
  const diagnosticCapacity = options.geometry?.diagnosticCapacity ?? 0
  if (!['off', 'best_effort', 'strict'].includes(diagnostics) ||
      !Number.isInteger(diagnosticCapacity) || diagnosticCapacity < 0 || diagnosticCapacity > 0xffffffff ||
      (diagnostics === 'off' && diagnosticCapacity !== 0)) {
    throw new IfcInvalidArgumentError('invalid conversion diagnostic mode or capacity')
  }
  if (info.geometry && scopes.length === 0) {
    throw new IfcInvalidArgumentError(
      'geometry conversion scopes must not be empty',
    )
  }
  const seen = new Set<IfcConversionScope>()
  for (const scope of scopes) {
    if (!ALL_SCOPES.has(scope)) {
      throw new IfcInvalidArgumentError(`unknown conversion scope "${scope}"`)
    }
    if (seen.has(scope)) {
      throw new IfcInvalidArgumentError(`duplicate conversion scope "${scope}"`)
    }
    seen.add(scope)
  }

  const requestedName =
    options.outputName ?? `${sourceStem(sourceName)}${info.extension}`
  const cleanName = basename(requestedName)
  if (cleanName === '') {
    throw new IfcInvalidArgumentError('outputName must not be empty')
  }
  const extension = extensionOf(cleanName)
  const acceptedExtensions =
    options.format === 'step' ? ['.step', '.stp'] : [info.extension]
  if (!acceptedExtensions.includes(extension.toLowerCase())) {
    throw new IfcInvalidArgumentError(
      `outputName must end in ${acceptedExtensions.join(' or ')} for ${options.format} conversion`,
    )
  }

  const suffix = scopeSuffix(scopes)
  const outputName =
    suffix === '' ? cleanName : insertBeforeExtension(cleanName, suffix)
  const sidecarName =
    options.format === 'obj'
      ? `${outputName.slice(0, outputName.lastIndexOf('.'))}.mtl`
      : undefined

  return {
    ...resolveGeometrySelection(options.geometry ?? {}),
    format: options.format,
    formatFlags,
    diagnostics,
    diagnosticCapacity,
    outputName,
    ...(sidecarName === undefined ? {} : { sidecarName }),
    scopes,
    subtractOpenings: info.geometry
      ? (options.geometry?.subtractOpenings ?? true)
      : false,
    mediaType: info.mediaType,
    ...(sidecarName === undefined ? {} : { sidecarMediaType: 'model/mtl' }),
  }
}

/** Fully validated convert options consumed by the ABI adapter. */
export type ResolvedConvertOptions = ReturnType<typeof resolveConvertOptions>

function basename(value: string) {
  return value.trim().replaceAll('\\', '/').split('/').at(-1) ?? ''
}

function sourceStem(sourceName: string) {
  const name = basename(sourceName)
  if (name === '') return 'model'
  const dot = name.lastIndexOf('.')
  return dot > 0 ? name.slice(0, dot) : name
}

function extensionOf(name: string) {
  const dot = name.lastIndexOf('.')
  return dot < 0 ? '' : name.slice(dot)
}

function insertBeforeExtension(name: string, suffix: string) {
  const dot = name.lastIndexOf('.')
  return `${name.slice(0, dot)}${suffix}${name.slice(dot)}`
}

function scopeSuffix(scopes: readonly IfcConversionScope[]) {
  if (scopes.length === 0 || (scopes.length === 1 && scopes[0] === 'building')) {
    return ''
  }
  const canonical = (['building', 'analytical', 'void'] as const).filter(
    (scope) => scopes.includes(scope),
  )
  return `.${canonical.join('-')}`
}
