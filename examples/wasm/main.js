import { createSlopIfc } from '../../packages/wasm/dist/index.js';

const $ = (id) => document.getElementById(id);

let runtime = null;
let activePrepared = null;
let activeSourceFile = null;

const ui = {
  file: $('file'),
  parseBtn: $('parse'),
  sampleBtn: $('sample'),
  wasmInfo: $('wasm-info'),
  status: $('status'),
  stats: $('stats'),
  statSchema: $('stat-schema'),
  statCount: $('stat-count'),
  statSize: $('stat-size'),
  statTime: $('stat-time'),
  typesCard: $('types-card'),
  typesTbody: $('types-table').querySelector('tbody'),
  entitiesCard: $('entities-card'),
  entityLimit: $('entity-limit'),
  entitiesTbody: $('entities-table').querySelector('tbody'),
  convertFormat: $('convert-format'),
  geometryOptions: $('geometry-options'),
  scopeBuilding: $('scope-building'),
  scopeAnalytical: $('scope-analytical'),
  scopeVoid: $('scope-void'),
  subtractOpenings: $('subtract-openings'),
  strictGeometry: $('strict-geometry'),
  convertBtn: $('convert'),
  convertStatus: $('convert-status'),
  convertDownloads: $('convert-downloads'),
};

function setStatus(message, className = '') {
  ui.status.className = `status${className ? ` ${className}` : ''}`;
  ui.status.textContent = message;
}

function fmtNum(value) {
  return value.toLocaleString('en-US');
}

function fmtBytes(value) {
  if (value < 1024) return `${value} B`;
  if (value < 1024 * 1024) return `${(value / 1024).toFixed(1)} KB`;
  return `${(value / 1024 / 1024).toFixed(2)} MB`;
}

function coverageSummary(report, failed = false) {
  const c = report.counts;
  const progress = failed
    ? `Observed before the failure: ${c.attempted_products} products attempted; ${c.skipped_products} skipped. No output file was produced. These counts may cover only part of the model. `
    : `${c.exported_products}/${c.attempted_products} products exported; ${c.skipped_products} skipped. `;
  return progress +
    Object.entries(c.products).map(([name, count]) => `${count} ${name}`).join(', ') +
    `; ${c.fallback_count} fallbacks. ${report.mode === 'best_effort' ? 'Best-effort output may be incomplete.' : 'Strict geometry.'}`;
}

function escapeHtml(value) {
  return String(value)
    .replace(/&/g, '&amp;')
    .replace(/</g, '&lt;')
    .replace(/>/g, '&gt;')
    .replace(/"/g, '&quot;');
}

function formatValue(value) {
  switch (value.kind) {
    case 'omitted': return '$';
    case 'derived': return '*';
    case 'integer':
    case 'real':
    case 'string':
    case 'enum':
      return String(value.value);
    case 'ref': return `#${value.expressID}`;
    case 'list': return `(${value.values.map(formatValue).join(', ')})`;
    case 'typed':
      return `${value.typeName}(${value.values.map(formatValue).join(', ')})`;
  }
}

async function loadRuntime() {
  try {
    runtime = await createSlopIfc();
    ui.wasmInfo.textContent = `slopifc ${runtime.version} · ABI ${runtime.abiVersion}`;
    ui.wasmInfo.className = 'status ok';
    ui.parseBtn.disabled = false;
    ui.convertBtn.disabled = activeSourceFile === null;
  } catch (error) {
    ui.wasmInfo.className = 'status err';
    ui.wasmInfo.textContent = `WASM load failed: ${error.message}`;
    console.error(error);
  }
}

async function parseFile(file) {
  if (runtime === null) {
    setStatus('WASM runtime is not loaded yet', 'err');
    return;
  }
  activePrepared?.dispose();
  activePrepared = null;
  activeSourceFile = file;
  ui.convertBtn.disabled = false;
  ui.parseBtn.disabled = true;
  const started = performance.now();
  setStatus(`parsing ${file.name} (${fmtBytes(file.size)})…`);

  let model;
  try {
    model = await runtime.open(file, { sourceName: file.name });
    const prepared = await model.prepare({ render: false, metadata: {} });
    const elapsed = performance.now() - started;
    activePrepared = prepared;

    ui.stats.style.display = '';
    ui.statSchema.textContent = model.getSchema() || '(none)';
    ui.statCount.textContent = fmtNum(model.getEntityCount());
    ui.statSize.textContent = fmtBytes(model.getSourceByteLength());
    ui.statTime.textContent = `${elapsed.toFixed(0)} ms`;
    setStatus(
      `parsed and sealed ${fmtNum(model.getEntityCount())} entities in ${elapsed.toFixed(0)} ms`,
      'ok',
    );

    renderTypeHistogram(model, prepared.getMetadata());
    renderEntitySample(model);
  } catch (error) {
    model?.close();
    setStatus(`error: ${String(error?.message ?? error)}`, 'err');
    console.error(error);
  } finally {
    ui.parseBtn.disabled = false;
  }
}

function isGeometryFormat(format) {
  return format === 'obj' || format === 'step' || format === 'dxf' || format === 'glb';
}

function updateGeometryControls() {
  const enabled = isGeometryFormat(ui.convertFormat.value);
  ui.geometryOptions.querySelectorAll('input').forEach((input) => {
    input.disabled = !enabled;
  });
}

function selectedScopes() {
  return [
    ...(ui.scopeBuilding.checked ? ['building'] : []),
    ...(ui.scopeAnalytical.checked ? ['analytical'] : []),
    ...(ui.scopeVoid.checked ? ['void'] : []),
  ];
}

function downloadOutput(output) {
  const url = URL.createObjectURL(output.blob);
  const link = document.createElement('a');
  link.href = url;
  link.download = output.name;
  link.click();
  setTimeout(() => URL.revokeObjectURL(url), 60_000);
}

function addDownloadButton(output) {
  const button = document.createElement('button');
  button.className = 'secondary';
  button.textContent = `Save ${output.name} (${fmtBytes(output.byteLength)})`;
  button.addEventListener('click', () => downloadOutput(output));
  ui.convertDownloads.appendChild(button);
}

async function convertFile() {
  if (runtime === null || activeSourceFile === null) {
    ui.convertStatus.textContent = 'Choose or load an IFC file first.';
    ui.convertStatus.className = 'status err';
    return;
  }
  const format = ui.convertFormat.value;
  const geometry = isGeometryFormat(format)
    ? {
        scopes: selectedScopes(),
        subtractOpenings: ui.subtractOpenings.checked,
        diagnostics: ui.strictGeometry.checked ? 'strict' : 'best_effort',
      }
    : undefined;
  ui.convertBtn.disabled = true;
  ui.convertDownloads.replaceChildren();
  ui.convertStatus.className = 'status';
  ui.convertStatus.textContent = `converting ${activeSourceFile.name} to ${format}…`;
  const started = performance.now();
  try {
    const result = await runtime.convert(activeSourceFile, {
      format,
      ...(geometry === undefined ? {} : { geometry }),
    });
    const elapsed = performance.now() - started;
    addDownloadButton(result.output);
    if (result.sidecar !== undefined) addDownloadButton(result.sidecar);
    const mode = result.stepMode === undefined ? '' : ` · ${result.stepMode}`;
    ui.convertStatus.className = 'status ok';
    ui.convertStatus.textContent =
      `converted in ${elapsed.toFixed(0)} ms · ${fmtBytes(result.output.byteLength)}${mode}`;
    if (result.report) {
      ui.convertStatus.textContent += ` · ${coverageSummary(result.report)}`;
    }
  } catch (error) {
    ui.convertStatus.className = 'status err';
    ui.convertStatus.textContent = `conversion error: ${String(error?.message ?? error)}`;
    if (error.report) ui.convertStatus.textContent += ` · ${coverageSummary(error.report, true)}`;
    if (format === 'step') ui.convertStatus.textContent += ' STEP has additional geometry checks; try OBJ or GLB.';
    console.error(error);
  } finally {
    ui.convertBtn.disabled = false;
  }
}

function renderTypeHistogram(model, metadata) {
  const counts = new Map();
  const firstEntity = new Map();
  metadata.typeIDs.forEach((typeID, row) => {
    counts.set(typeID, (counts.get(typeID) ?? 0) + 1);
    if (!firstEntity.has(typeID)) firstEntity.set(typeID, metadata.entityIndices[row]);
  });

  const top = [...counts]
    .sort((a, b) => b[1] - a[1])
    .slice(0, 12);
  ui.typesTbody.innerHTML = '';
  for (const [typeID, count] of top) {
    const entity = model.getEntities().at(firstEntity.get(typeID));
    const row = document.createElement('tr');
    row.innerHTML =
      `<td>${escapeHtml(entity?.getTypeName() ?? `type ${typeID}`)}</td>` +
      `<td class="mono" style="text-align:right">${fmtNum(count)}</td>`;
    ui.typesTbody.appendChild(row);
  }
  ui.typesCard.style.display = '';
}

function renderEntitySample(model) {
  const limit = Math.min(20, model.getEntityCount());
  ui.entityLimit.textContent = String(limit);
  ui.entitiesTbody.innerHTML = '';
  for (let entityIndex = 0; entityIndex < limit; entityIndex += 1) {
    const entity = model.getEntities().at(entityIndex);
    if (entity === undefined) continue;
    let name;
    try {
      name = entity.getString('Name');
    } catch {
      // PR 3 replaces the temporary common-attribute table with full schemas.
    }
    const row = document.createElement('tr');
    row.innerHTML =
      `<td class="mono">#${entity.getExpressID()}</td>` +
      `<td>${escapeHtml(entity.getTypeName())}</td>` +
      `<td>${escapeHtml(name ?? '—')}</td>`;
    row.style.cursor = 'pointer';
    row.title = 'click for typed attributes';
    row.addEventListener('click', () => showAttributes(entity));
    ui.entitiesTbody.appendChild(row);
  }
  ui.entitiesCard.style.display = '';
}

function showAttributes(entity) {
  const lines = [`#${entity.getExpressID()}  ${entity.getTypeName()}`, ''];
  for (let index = 0; index < entity.getAttributeCount(); index += 1) {
    lines.push(
      `${index.toString().padStart(2)}. _${index}` +
      ` = ${formatValue(entity.get(index))}`,
    );
  }
  alert(lines.join('\n'));
}

ui.parseBtn.addEventListener('click', () => {
  const file = ui.file.files?.[0];
  if (file === undefined) {
    setStatus('choose a file first', 'err');
    return;
  }
  void parseFile(file);
});

ui.file.addEventListener('change', () => {
  const file = ui.file.files?.[0];
  if (file !== undefined) {
    activeSourceFile = file;
    ui.convertBtn.disabled = runtime === null;
    setStatus(`${file.name} ready (${fmtBytes(file.size)}) — click Parse`);
  }
});

ui.convertFormat.addEventListener('change', updateGeometryControls);
ui.convertBtn.addEventListener('click', () => void convertFile());

window.addEventListener('pagehide', () => {
  activePrepared?.dispose();
  activePrepared = null;
});

ui.sampleBtn.addEventListener('click', () => {
  const sample = `ISO-10303-21;
HEADER;
FILE_DESCRIPTION((''),'2;1');
FILE_NAME('sample.ifc','2024-01-01',(''),(''),'','','');
FILE_SCHEMA(('IFC4'));
ENDSEC;
DATA;
#1=IFCPROJECT('00a',#2,'SampleProject',$,$,$,$,$,$);
#2=IFCOWNERHISTORY(#3,#4,$,.ADDED.,$,$,$,0);
#3=IFCPERSON($,$,'',$,$,$,$,$);
#4=IFCORGANIZATION($,'',$,$,$);
#5=IFCSIUNIT(*,.LENGTHUNIT.,$,.METRE.);
#6=IFCSIUNIT(*,.AREAUNIT.,$,.SQUARE_METRE.);
#7=IFCSIUNIT(*,.VOLUMEUNIT.,$,.CUBIC_METRE.);
#8=IFCUNITASSIGNMENT((#5,#6,#7));
#9=IFCCARTESIANPOINT((0.,0.,0.));
#10=IFCAXIS2PLACEMENT3D(#9,$,$);
#11=IFCLOCALPLACEMENT($,#10);
#12=IFCBUILDING('01b',#2,'SampleBuilding',$,$,#11,$,$,.ELEMENT.,$,$,$);
#13=IFCRELAGGREGATES('02a',#2,$,$,#1,(#12));
#14=IFCBUILDINGSTOREY('03a',#2,'Ground Floor',$,$,#11,$,$,.ELEMENT.,0.);
#15=IFCRELAGGREGATES('03b',#2,$,$,#12,(#14));
#16=IFCWALL('04a',#2,'Exterior Wall',$,$,#11,$,$,.STANDARD.);
#17=IFCRELCONTAINEDINSPATIALSTRUCTURE('05a',#2,$,$,(#16),#14);
#18=IFCMATERIAL('RedPaint',$,$);
#19=IFCMATERIALLAYER(#18,0.05,$);
#20=IFCMATERIALLAYERSET((#19),'WallFinish');
#21=IFCMATERIALLAYERSETUSAGE(#20,#16,.AXIS2.);
#22=IFCMATERIAL('Concrete',$,$);
#23=IFCMATERIALLAYER(#22,0.20,$);
#24=IFCMATERIALLAYERSET((#23),'Structure');
#25=IFCMATERIALLAYERSETUSAGE(#24,#16,.AXIS2.);
#26=IFCDOOR('06a',#2,'Entry Door',$,$,#11,$,$,.DOOR.,0.9,2.1,$,$,$);
#27=IFCRELCONTAINEDINSPATIALSTRUCTURE('06b',#2,$,$,(#26),#14);
ENDSEC;
END-ISO-10303-21;
`;
  void parseFile(
    new File([sample], 'sample.ifc', { type: 'application/x-step' }),
  );
});

void loadRuntime();
updateGeometryControls();
