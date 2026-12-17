// 1,000 walls sharing one type, classification, material and spatial group,
// plus project units and geometry rows. Twenty specs each inspect one of
// five requirements on every wall. XML compilation and IFC open are untimed.
export function benchmarkInputs(seed, xml) {
  const ids = [1],
    rows = []
  for (let id = 16; id <= 100000; id++) {
    if (id <= 1014) {
      ids.push(id)
      rows.push('#' + id + "=IFCWALL('" + String(id).padStart(22, '0') + "',$,'Wall 01',$,$,$,$,$,$);")
    } else rows.push('#' + id + '=IFCCARTESIANPOINT((' + id + '.,0.,0.));')
  }
  const source = seed
    .replaceAll('(#1)', '(' + ids.map((i) => '#' + i).join(',') + ')')
    .replace('ENDSEC;\nEND-ISO', rows.join('\n') + '\nENDSEC;\nEND-ISO')
  const requirements = xml.match(/<requirements>([\s\S]*?)<\/requirements>/)[1]
  const facets = [
    ...requirements.matchAll(/<(attribute|property|material|classification|partOf)\b[\s\S]*?<\/\1>/g),
  ].map((m) => m[0])
  const spec = xml.match(/<specification\s[\s\S]*?<\/specification>/)[0]
  const program = xml.replace(
    spec,
    Array.from({ length: 20 }, (_, i) =>
      spec.replace(requirements, facets[i % facets.length]).replace('"walls"', '"walls-' + i + '"')
    ).join('\n')
  )
  return { source, program }
}
