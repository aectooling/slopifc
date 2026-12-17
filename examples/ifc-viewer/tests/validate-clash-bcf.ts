import { readFile } from 'node:fs/promises'
import { validateXML } from 'xmllint-wasm'
import { readStoreZip } from './read-store-zip'

/** Validate every archive document and require all four official schemas to be exercised. */
export async function validateClashBcf(bytes: Uint8Array) {
  const files = readStoreZip(bytes)
  const documents = new Map<string, string>()
  const schemas = new Map<string, string>()
  for (const [fileName, data] of files) {
    const schemaName = fileName === 'bcf.version' ? 'version' : fileName === 'project.bcfp' ? 'project' :
      fileName.endsWith('/markup.bcf') ? 'markup' : fileName.endsWith('.bcfv') ? 'visinfo' : undefined
    if (!schemaName) throw new Error('Unexpected BCF member ' + fileName)
    let schema = schemas.get(schemaName)
    if (!schema) {
      schema = await readFile(new URL('./bcf-2.1/' + schemaName + '.xsd', import.meta.url), 'utf8')
      schemas.set(schemaName, schema)
    }
    const contents = new TextDecoder().decode(data)
    const result = await validateXML({ xml: [{ fileName, contents }], schema: [schema] })
    if (!result.valid) throw new Error(fileName + ': ' + result.rawOutput)
    documents.set(fileName, contents)
  }
  if (schemas.size !== 4) throw new Error('Incomplete BCF 2.1 archive')
  return documents
}
