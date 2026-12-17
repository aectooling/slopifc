import { readFile } from 'node:fs/promises'
import { validateXML } from 'xmllint-wasm'
import { readStoreZip } from './read-store-zip'

/** Validate the downloaded bytes independently of the codec that produced them. */
export async function validateIdsBcf(bytes: Uint8Array) {
  const schemas = new Map([
    ['bcf.version', 'version'], ['project.bcfp', 'project'], ['markup.bcf', 'markup'], ['bcfv', 'visinfo'],
  ])
  const validated = new Set<string>()
  for (const [path, data] of readStoreZip(bytes)) {
    if (path.endsWith('.png')) continue
    const name = path.split('/').at(-1)!
    const schema = schemas.get(name.endsWith('.bcfv') ? 'bcfv' : name)
    if (!schema) throw new Error(`Unexpected BCF entry ${path}`)
    const xsd = await readFile(new URL(`./bcf-2.1/${schema}.xsd`, import.meta.url), 'utf8')
    const result = await validateXML({ xml: [{ fileName: name, contents: new TextDecoder().decode(data) }], schema: [xsd] })
    if (!result.valid) throw new Error(`${path}: ${result.rawOutput}`)
    validated.add(schema)
  }
  if (validated.size !== schemas.size) throw new Error('Missing required IDS export document')
}
