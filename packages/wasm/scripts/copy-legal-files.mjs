#!/usr/bin/env node

import { copyFile } from 'node:fs/promises'
import { dirname, join } from 'node:path'
import { fileURLToPath } from 'node:url'

const packageDir = dirname(dirname(fileURLToPath(import.meta.url)))
const repoRoot = dirname(dirname(packageDir))

for (const name of ['LICENSE', 'THIRD_PARTY_NOTICES.md']) {
  await copyFile(join(repoRoot, name), join(packageDir, name))
}
