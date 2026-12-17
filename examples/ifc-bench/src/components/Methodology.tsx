import { useState } from 'react'

const FILE_PHASES = [
  {
    name: 'init',
    what: 'After the worker module has loaded, construct and initialize the engine API. WASM engines compile and instantiate their module here.',
    how: [
      'slopifc — createSlopIfc({ wasmUrl })',
      'ifc-lite — new IfcParser() (pure TypeScript; no module to compile)',
      'web-ifc — new IfcAPI() + await api.Init(locateFile, true)',
    ],
  },
  {
    name: 'parse',
    what: 'Turn the file bytes into a model the engine can answer questions about.',
    how: [
      'slopifc — runtime.open(bytes)',
      'ifc-lite — parser.parseColumnar(bytes)',
      'web-ifc — api.OpenModel(new Uint8Array(bytes))',
    ],
  },
  {
    name: 'extract',
    what: 'Enumerate every IfcProduct instance, subtypes included, and read its class, GlobalId and Name.',
    how: [
      'slopifc — model.prepare({ metadata: { entityTypes: ["IFCPRODUCT"], includeSubtypes: true, attributes: ["GlobalId", "Name"] } }), read the columns, and build the lazy per-type index',
      'ifc-lite — walk entityIndex.byType for classes inheriting IfcProduct, then entities.getGlobalId/getName',
      'web-ifc — GetLineIDsWithType(model, IFCPRODUCT, true), then one bulk GetLines(model, expressIds) call',
    ],
  },
  {
    name: 'point',
    what: 'Model selection and lightweight details: repeat the same cycle of 2,048 seeded valid Express-ID lookups for at least 250 ms, reading class, GlobalId and Name.',
    how: [
      'slopifc — entities.get(expressId), then lazy attribute getters',
      'ifc-lite — entityIndex.byId.has(expressId), then columnar entity getters',
      'web-ifc — GetLine(modelID, expressId), which materializes one schema object',
    ],
  },
  {
    name: 'type query',
    what: 'Model class filters: repeatedly query the eight most common product classes plus up to four seeded rarer classes, consuming every returned Express ID.',
    how: [
      'slopifc — entities.byType(type).expressIDs() (answered from the lazy JS per-type index built during extract)',
      'ifc-lite — read entityIndex.byType',
      'web-ifc — GetLineIDsWithType(modelID, typeCode, false)',
    ],
  },
  {
    name: 'prep edit',
    what: 'Transition from the post-query state to an editable model handle and resolve OwnerHistory (preferring the first pset target’s OwnerHistory, else the lowest-ID IfcOwnerHistory).',
    how: [
      'slopifc — model.enterEditing() in place (no reparse), then resolve OwnerHistory',
      'ifc-lite — new MutablePropertyView + new StoreEditor (scans entity indexes for high-water ID) + resolve OwnerHistory',
      'web-ifc — resolve OwnerHistory + api.GetMaxExpressID(modelID) on the already-open handle',
    ],
  },
  {
    name: 'rename',
    what: 'Bulk attribute mutation: update Name on up to 1,000 deterministic IfcProduct instances, reserving one shared untouched control product (excluded from both rename and pset) when two or more products exist.',
    how: [
      'slopifc — editModel.edit.commit(edits) in one atomic WASM transaction',
      'ifc-lite — StoreEditor.setAttribute(expressId, "Name", newName) in @ifc-lite/mutations',
      'web-ifc — GetRawLineData, normalize numeric/label tokens, update arguments[2], then WriteRawLineData',
    ],
  },
  {
    name: 'add pset',
    what: 'Property authoring: create one shared five-property IfcPropertySet (IfcLabel, IfcInteger, IfcLengthMeasure, IfcBoolean, IfcText) with collision-free deterministic GlobalIds and attach it to up to 5,000 products.',
    how: [
      'slopifc — editModel.edit.addPropertySet({ products, name, properties, ownerHistory, randomBytes })',
      'ifc-lite — StoreEditor.addEntity for IfcPropertySingleValue ×5, IfcPropertySet and IfcRelDefinesByProperties',
      'web-ifc — CreateIfcEntity/WriteLine for typed IfcPropertySingleValue ×5 + WriteRawLineData for pset & relationship',
    ],
  },
  {
    name: 'save step',
    what: 'Serialize the entire edited model back to ISO-10303-21 STEP bytes, then reopen and verify schema, entity count delta, product GlobalId/Name/Description, and authored pset identity/ownership outside timers.',
    how: [
      'slopifc — editModel.edit.save()',
      'ifc-lite — new StepExporter(store, mutationView).export({ schema, applyMutations: true })',
      'web-ifc — api.SaveModel(modelID)',
    ],
  },
]

const AUTHOR_METHOD = [
  {
    name: 'author',
    what: 'Build a complete IFC4 spatial tree (Project, Site, Building, Storey) and N placed products — either rectangle-profile IfcExtrudedAreaSolid items or closed 502-vertex / 1,000-triangle IfcTriangulatedFaceSet meshes — with spatial containment.',
    how: [
      'slopifc — runtime.createModel({ schema: "IFC4" }), bootstrap(), addSweptSolids() or addTriangleMeshes(), addProducts()',
      'ifc-lite — createSyntheticDataStore({ schemaVersion: "IFC4" }) + StoreEditor.addEntity(...) per IFC record',
      'web-ifc — api.CreateModel({ schema: Schemas.IFC4 }) + api.WriteRawLineData(...) per IFC record',
    ],
  },
  {
    name: 'save step',
    what: 'Serialize the newly authored IFC4 model to a STEP Uint8Array, then reopen and verify valid derived "*" slots, Project → Site → Building → Storey hierarchy, storey containment, placements, and full extrusion or closed-mesh geometry outside timers.',
    how: [
      'slopifc — model.edit.save()',
      'ifc-lite — new StepExporter(store, mutationView).export({ schema: "IFC4", applyMutations: true })',
      'web-ifc — api.SaveModel(modelID)',
    ],
  },
]

const RULES = [
  'Each engine gets one unmeasured warm-up, followed by three measured runs. Results are medians with an interquartile range.',
  'The three rounds use a cyclic Latin-square order, so each engine occupies first, second and third position exactly once.',
  'Engines run one at a time in a freshly spawned worker. This isolates worker-local state without pretending to clear browser-wide caches.',
  'All adapters use a single-active-compute-thread budget: ifc-lite’s scan worker runs while its parent adapter worker awaits it, and web-ifc multithreading is disabled.',
  'Each worker receives its own transferred copy of the file bytes.',
  'Every .wasm is served from content-hashed immutable assets on this same origin, so no engine pays a CDN or revalidation round-trip the others avoid.',
  'Reading the file, building deterministic plans, capturing baseline product descriptions, sorting, hashing, round-trip verification of saved STEP output, counting total entities and disposing models all happen outside the timers.',
  'File mode times editable-handle setup explicitly as prep edit (in-place enterEditing() for slopifc, StoreEditor index scan for ifc-lite, OwnerHistory + max ID lookup for web-ifc) and reports both already-open edit + save and full post-query edit workflow totals.',
  'Author mode includes model creation (runtime.createModel, createSyntheticDataStore + StoreEditor, api.CreateModel) inside the timed author phase for all three engines.',
  'ifc-lite defers STEP line rewriting and new-entity serialization from edit/author into save (StepExporter.export). Headline write comparisons therefore use the combined edit + save (or author + save) totals.',
  'Startup, query, and edit/write workloads are isolated and gated independently: a save error, verification failure, or unstable editDigest withholds only the write leaderboard while preserving valid startup and query rankings.',
  'File-mode editDigest verifies schema preservation, total entity count delta, every product’s (Express ID, GlobalId, class, Name, Description), and the newly authored property set’s identity, OwnerHistory, typed values and targets; non-product attributes and decimal precision beyond IEEE-754 double on rewritten lines are outside the digest.',
  'Worker creation, module imports and module evaluation happen before the phase timers. Init is engine initialization, not full page-load startup.',
]

export function Methodology() {
  const [open, setOpen] = useState(false)

  return (
    <section className="panel-quiet overflow-hidden">
      <button
        type="button"
        onClick={() => setOpen((value) => !value)}
        className="flex w-full items-center justify-between gap-3 px-5 py-4 text-left transition-colors hover:bg-paper sm:px-6"
        aria-expanded={open}
      >
        <span className="section-label">What exactly is being measured</span>
        <span className="inline-flex items-center gap-2 font-mono text-[11px] text-mute">
          {open ? 'hide' : 'show'}
          <span
            className={`inline-block transition-transform duration-200 ${
              open ? 'rotate-180' : ''
            }`}
            aria-hidden
          >
            ▾
          </span>
        </span>
      </button>

      {open && (
        <div className="fade-up space-y-6 border-t border-line-soft px-5 py-4 sm:px-6">
          <div>
            <h3 className="mb-3 text-[11px] font-semibold tracking-[0.14em] text-mute uppercase">
              File workflow phases
            </h3>
            <div className="grid gap-4 md:grid-cols-2 xl:grid-cols-4">
              {FILE_PHASES.map((phase, index) => (
                <PhaseBox key={phase.name} index={index + 1} phase={phase} />
              ))}
            </div>
          </div>

          <div className="border-t border-line-soft pt-4">
            <h3 className="mb-3 text-[11px] font-semibold tracking-[0.14em] text-mute uppercase">
              Author-from-scratch phases
            </h3>
            <div className="grid gap-4 md:grid-cols-2">
              {AUTHOR_METHOD.map((phase, index) => (
                <PhaseBox key={phase.name} index={index + 1} phase={phase} />
              ))}
            </div>
          </div>

          <div className="border-t border-line-soft pt-4">
            <h3 className="text-[11px] font-semibold tracking-[0.14em] text-mute uppercase">
              Fairness rules
            </h3>
            <ul className="mt-3 space-y-2">
              {RULES.map((rule) => (
                <li
                  key={rule}
                  className="flex gap-2 text-xs leading-relaxed text-mute"
                >
                  <span className="mt-1.5 size-1.5 shrink-0 bg-ink" />
                  <span>{rule}</span>
                </li>
              ))}
            </ul>
          </div>

          <p className="border-t border-line-soft pt-4 text-xs leading-relaxed text-mute">
            This is a public-API workflow comparison, not a raw parser-algorithm
            benchmark. The engines divide and perform internal work differently:
            ifc-lite builds a columnar store on parse and defers STEP rewrites
            and entity formatting to StepExporter during save; web-ifc
            materializes schema objects and writes raw STEP tapes; slopifc
            projects columns on demand and commits edits directly in WASM before
            streaming STEP bytes. Startup compares init + parse + extract,
            queries report steady-state ops/s, and editing/authoring compare
            combined edit + save (or author + save) totals.
          </p>
        </div>
      )}
    </section>
  )
}

function PhaseBox({
  index,
  phase,
}: {
  index: number
  phase: { name: string; what: string; how: string[] }
}) {
  return (
    <div className="border-2 border-line-soft bg-paper p-4">
      <h4 className="font-mono text-xs text-soft">
        <span className="text-ink font-bold">{index}.</span> {phase.name}
      </h4>
      <p className="mt-2 text-xs leading-relaxed text-mute">{phase.what}</p>
      <ul className="mt-3 space-y-1.5">
        {phase.how.map((line) => {
          const idx = line.indexOf(' — ')
          const engine = idx >= 0 ? line.slice(0, idx) : ''
          const code = idx >= 0 ? line.slice(idx + 3) : line
          return (
            <li
              key={line}
              className="border border-line-soft bg-surface px-3 py-2 font-mono text-[11px] leading-relaxed break-words text-soft"
            >
              <span className="font-bold text-ink">{engine}</span>
              {' — '}
              {code}
            </li>
          )
        })}
      </ul>
    </div>
  )
}
