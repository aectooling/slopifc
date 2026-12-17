import { useRef, useState } from 'react'
import type {
  IfcConversionFormat,
  IfcConversionResult,
  IfcConversionScope,
} from '@aectooling/slopifc-wasm'
import type { WorkerRequest, WorkerResponse } from './ifc.worker'
import { resultCoverage } from './coverage'

const formats = ['obj', 'step', 'dxf', 'glb'] as const satisfies readonly IfcConversionFormat[]
const scopeOptions = ['building', 'analytical', 'void'] as const satisfies readonly IfcConversionScope[]

function formatBytes(bytes: number) {
  if (bytes < 1024) return `${bytes} B`
  const units = ['KiB', 'MiB', 'GiB']
  let value = bytes / 1024
  let unit = units[0]
  for (let index = 1; value >= 1024 && index < units.length; index++) {
    value /= 1024
    unit = units[index]
  }
  return `${value.toFixed(value < 10 ? 1 : 0)} ${unit}`
}

function download(name: string, blob: Blob) {
  const url = URL.createObjectURL(blob)
  const link = document.createElement('a')
  link.href = url
  link.download = name
  link.click()
  setTimeout(() => URL.revokeObjectURL(url), 60_000)
}

function convertInWorker(request: WorkerRequest) {
  const worker = new Worker(new URL('./ifc.worker.ts', import.meta.url), { type: 'module' })
  return new Promise<IfcConversionResult>((resolve, reject) => {
    worker.onmessage = (event: MessageEvent<WorkerResponse>) => {
      worker.terminate()
      if (event.data.type === 'error') reject(new Error(event.data.message))
      else resolve(event.data.result)
    }
    worker.onerror = (event) => {
      worker.terminate()
      reject(new Error(event.message || 'IFC worker failed'))
    }
    worker.postMessage(request)
  })
}

function FileDrop({
  file,
  busy,
  onPick,
}: {
  file?: File
  busy: boolean
  onPick: (file: File) => void
}) {
  const input = useRef<HTMLInputElement>(null)
  const [dragging, setDragging] = useState(false)

  return (
    <section
      className={`drop${dragging ? ' drag' : ''}${file ? ' has-file' : ''}`}
      onDragOver={(event) => {
        event.preventDefault()
        if (!busy) setDragging(true)
      }}
      onDragLeave={(event) => {
        if (!(event.relatedTarget instanceof Node) || !event.currentTarget.contains(event.relatedTarget)) setDragging(false)
      }}
      onDrop={(event) => {
        event.preventDefault()
        setDragging(false)
        const dropped = event.dataTransfer.files[0]
        if (dropped && !busy) onPick(dropped)
      }}
    >
      <span className="drop-badge" aria-hidden>IFC</span>
      <div className="drop-info">
        {file ? (
          <>
            <p className="drop-name">{file.name}</p>
            <p className="drop-meta">{formatBytes(file.size)} · ready to convert</p>
          </>
        ) : dragging ? (
          <p className="drop-name">Drop to load</p>
        ) : (
          <>
            <p className="drop-name">Drop an .ifc file here</p>
            <p className="drop-meta">Nothing leaves your machine — conversion runs in this tab.</p>
          </>
        )}
      </div>
      <input
        ref={input}
        type="file"
        accept=".ifc"
        hidden
        onChange={(event) => {
          const picked = event.target.files?.[0]
          if (picked) onPick(picked)
          event.target.value = ''
        }}
      />
      <button type="button" className="ghost" disabled={busy} onClick={() => input.current?.click()}>
        {file ? 'Replace file' : 'Choose file'}
      </button>
    </section>
  )
}

export default function App() {
  const [file, setFile] = useState<File>()
  const [format, setFormat] = useState<IfcConversionFormat>('obj')
  const [scopes, setScopes] = useState<IfcConversionScope[]>(['building'])
  const [subtractOpenings, setSubtractOpenings] = useState(true)
  const [strict, setStrict] = useState(false)
  const [result, setResult] = useState<IfcConversionResult>()
  const [busy, setBusy] = useState(false)
  const [error, setError] = useState('')

  const chooseFile = (selected?: File) => {
    if (!selected) return
    setFile(selected)
    setResult(undefined)
    setError('')
  }

  const toggleScope = (scope: IfcConversionScope) => {
    setScopes((current) => current.includes(scope)
      ? current.filter((value) => value !== scope)
      : [...current, scope])
    setResult(undefined)
  }

  const convert = async () => {
    if (!file || scopes.length === 0) return
    setBusy(true)
    setResult(undefined)
    setError('')
    try {
      setResult(await convertInWorker({
        file,
        wasmUrl: new URL(`${import.meta.env.BASE_URL}slopifc.wasm`, window.location.href).href,
        options: { format, geometry: { scopes, subtractOpenings, diagnostics: strict ? 'strict' : 'best_effort' } },
      }))
    } catch (reason) {
      setError(reason instanceof Error ? reason.message : String(reason))
    } finally {
      setBusy(false)
    }
  }

  const downloadResult = () => {
    if (!result) return
    download(result.output.name, result.output.blob)
  }

  return (
    <main>
      <header>
        <p className="eyebrow">@aectooling/slopifc-wasm cookbook</p>
        <h1>IFC file converter</h1>
        <p>Convert an IFC file to OBJ, geometry STEP, DXF, or GLB entirely in your browser.</p>
      </header>

      <section className="converter">
        <FileDrop file={file} busy={busy} onPick={chooseFile} />

        <div className="field">
          <span>Output format</span>
          <div className="segments" role="radiogroup" aria-label="Output format">
            {formats.map((value) => (
              <button
                key={value}
                type="button"
                role="radio"
                aria-checked={value === format}
                className={value === format ? 'active' : ''}
                disabled={busy}
                onClick={() => {
                  setFormat(value)
                  setResult(undefined)
                }}
              >
                {value.toUpperCase()}
              </button>
            ))}
          </div>
        </div>

        <fieldset>
          <legend>Geometry scopes</legend>
          <div className="choices">
            {scopeOptions.map((scope) => (
              <label key={scope}>
                <input
                  type="checkbox"
                  checked={scopes.includes(scope)}
                  disabled={busy}
                  onChange={() => toggleScope(scope)}
                />
                {scope}
              </label>
            ))}
          </div>
        </fieldset>

        <label className="check">
          <input
            type="checkbox"
            checked={subtractOpenings}
            disabled={busy}
            onChange={(event) => {
              setSubtractOpenings(event.target.checked)
              setResult(undefined)
            }}
          />
          Subtract openings
        </label>

        <label className="check">
          <input type="checkbox" checked={strict} disabled={busy} onChange={(event) => {
            setStrict(event.target.checked)
            setResult(undefined)
          }} />
          Strict geometry (reject incomplete output)
        </label>
        <p>Best effort is the default. Geometry may be missing or approximate; review coverage before using the output.</p>
        {format === 'step' && <p>STEP applies additional geometry checks and can still fail in best-effort mode. Try OBJ or GLB if it rejects your model.</p>}

        <button className="primary" disabled={!file || busy || scopes.length === 0} onClick={() => void convert()}>
          {busy ? 'Converting…' : `Convert to ${format.toUpperCase()}`}
        </button>
        {scopes.length === 0 && <p className="error">Select at least one geometry scope.</p>}
        {error && <p className="error" role="alert">{error}</p>}
      </section>

      {result && (
        <section className="result">
          <h2>Ready to download</h2>
          <p role="status">{resultCoverage(result)}</p>
          {result.report?.mode === 'best_effort' && <p>Best-effort output can be incomplete. Exported does not mean complete.</p>}
          <p>
            {result.output.name} · {formatBytes(
              result.output.byteLength + (result.sidecar?.byteLength ?? 0),
            )}
          </p>
          <button className="primary" onClick={downloadResult}>
            Download {result.output.name}
          </button>
          {result.sidecar && <button className="ghost" onClick={() => download(result.sidecar!.name, result.sidecar!.blob)}>
            Download {result.sidecar.name} (required materials)
          </button>}
        </section>
      )}
    </main>
  )
}
