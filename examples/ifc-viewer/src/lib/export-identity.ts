import type { IfcOwnedSnapshot } from '@aectooling/slopifc-wasm'

/** Prefer the project GlobalId; hash project-less inputs only on the first export.
 * The callback holds the existing session, never the source or a source copy. */
export function createExportIdentity(snapshot: IfcOwnedSnapshot, session: Pick<import('@aectooling/slopifc-wasm').IfcModelSession, 'getSourceDigest'>): () => Promise<string> {
  const table = snapshot.metadata
  const guids = table?.column('GlobalId')
  if (table && guids?.kind === 'utf8') {
    const projects: string[] = []
    for (let row = 0; row < table.count; row++) {
      if (snapshot.typeNames.get(table.typeIDs[row]!) !== 'IFCPROJECT') continue
      const guid = guids.get(row)
      if (guid) projects.push(guid)
    }
    if (projects.length) {
      const identity = `IfcProject:${JSON.stringify(projects.sort())}`
      return async () => identity
    }
  }
  let cached: string | undefined
  let pending: Promise<string> | undefined
  return () => {
    if (cached !== undefined) return Promise.resolve(cached)
    return pending ??= session.getSourceDigest().then(digest => {
      cached = `sha256:${digest}`
      pending = undefined
      return cached
    }, error => { pending = undefined; throw error })
  }
}
