import { rm } from 'node:fs/promises'

// TypeScript does not remove output for renamed or deleted source modules.
await rm(new URL('../dist/', import.meta.url), { recursive: true, force: true })
