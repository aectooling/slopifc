/** Deterministic recursive IFC corpus discovery. */
import { readdirSync, existsSync, statSync } from 'node:fs'
import { resolve, relative, sep } from 'node:path'

export function discoverIfcFiles(corpusRoot: string, limit: number | null = null): string[] {
  const root = resolve(corpusRoot)
  if (!existsSync(root) || !statSync(root).isDirectory()) {
    throw new Error(`corpus not found: ${root}`)
  }

  const files: string[] = []
  const walk = (dir: string) => {
    for (const entry of readdirSync(dir, { withFileTypes: true })) {
      const full = resolve(dir, entry.name)
      if (entry.isSymbolicLink()) continue
      if (entry.isDirectory()) {
        walk(full)
      } else if (entry.isFile() && entry.name.toLowerCase().endsWith('.ifc')) {
        files.push(full)
      }
    }
  }
  walk(root)
  files.sort((a, b) => relativePosix(a, root).localeCompare(relativePosix(b, root)))
  if (limit != null) {
    if (limit < 0) throw new Error('--limit must be >= 0')
    return files.slice(0, limit)
  }
  return files
}

export function relativePosix(path: string, corpusRoot: string): string {
  return relative(resolve(corpusRoot), resolve(path)).split(sep).join('/')
}
