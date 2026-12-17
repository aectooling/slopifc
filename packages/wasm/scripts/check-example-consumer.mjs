#!/usr/bin/env node

// Typecheck a disposable copy of an already-installed example against the
// supplied npm artifact. The original dependency is never moved or modified.
// SIGINT/SIGTERM clean up the copy; an uncatchable kill can leave temporary
// files behind, but cannot leave the example's dependency swapped.
import { spawn } from 'node:child_process'
import { createHash } from 'node:crypto'
import { createReadStream } from 'node:fs'
import { cp, lstat, mkdir, mkdtemp, readdir, readFile, realpath, rm, stat, symlink } from 'node:fs/promises'
import { tmpdir } from 'node:os'
import { join, relative, resolve } from 'node:path'
import { fileURLToPath } from 'node:url'
import { assertPackedResolutions, checkPackedDeclarations, copyExampleSources } from './check-consumers.mjs'

const packageName = '@aectooling/slopifc-wasm'

async function hashFile(path) {
  const hash = createHash('sha256')
  for await (const chunk of createReadStream(path)) hash.update(chunk)
  return hash.digest('hex')
}

async function inventory(root, directory = root) {
  const files = new Map()
  for (const entry of await readdir(directory, { withFileTypes: true })) {
    const path = join(directory, entry.name)
    if (entry.isDirectory()) {
      for (const [name, hash] of await inventory(root, path)) files.set(name, hash)
    } else if (entry.isFile()) {
      files.set(relative(root, path), await hashFile(path))
    } else {
      throw new Error(`packed example dependency contains a link or special file: ${path}`)
    }
  }
  return files
}

async function assertInstalledArchive(unpacked, installed, expected) {
  const file = await lstat(installed)
  if (!file.isDirectory() || file.isSymbolicLink() || await realpath(installed) !== expected) {
    throw new Error(`example dependency is not an unpacked archive directory: ${installed}`)
  }
  const source = await inventory(unpacked)
  const copy = await inventory(installed)
  if (source.size !== copy.size || [...source].some(([name, hash]) => copy.get(name) !== hash)) {
    throw new Error(`installed example dependency differs from the unpacked archive: ${installed}`)
  }
}

class Interrupted extends Error {
  constructor(signal) {
    super(`packed example check interrupted by ${signal}`)
    this.signal = signal
  }
}

function throwIfInterrupted(state) {
  if (state.signal) throw new Interrupted(state.signal)
}

function runChild(command, args, options, state) {
  throwIfInterrupted(state)
  return new Promise((done, reject) => {
    const child = spawn(command, args, { ...options, stdio: ['ignore', 'pipe', 'pipe'] })
    state.child = child
    let stdout = ''
    let stderr = ''
    let tooLarge = false
    for (const [stream, append] of [
      [child.stdout, (chunk) => { stdout += chunk }],
      [child.stderr, (chunk) => { stderr += chunk }],
    ]) {
      stream.setEncoding('utf8')
      stream.on('data', (chunk) => {
        append(chunk)
        if (stdout.length + stderr.length > 128 * 1024 * 1024 && !tooLarge) {
          tooLarge = true
          child.kill()
        }
      })
    }
    child.on('error', reject)
    child.on('close', (status, signal) => {
      state.child = undefined
      if (state.signal) reject(new Interrupted(state.signal))
      else if (tooLarge) reject(new Error(`${command} output exceeded 128 MiB`))
      else done({ status, signal, stdout, stderr })
    })
  })
}

async function linkDirectory(source, destination) {
  const file = await stat(source)
  if (file.isDirectory()) await symlink(source, destination, 'junction')
}

// Link installed dependencies individually, leaving a real private package
// directory for the tarball and a private .tmp for TypeScript build info.
async function linkDependencies(original, target) {
  await mkdir(target)
  for (const entry of await readdir(original)) {
    if (entry.startsWith('.')) continue
    const source = join(original, entry)
    if (entry !== '@aectooling') {
      await linkDirectory(source, join(target, entry))
      continue
    }
    const scope = join(target, entry)
    await mkdir(scope)
    for (const name of await readdir(source)) {
      if (name !== 'slopifc-wasm') await linkDirectory(join(source, name), join(scope, name))
    }
  }
  await mkdir(join(target, '@aectooling'), { recursive: true })
}

export async function checkExampleConsumer({ tarball, example }) {
  const archive = resolve(tarball)
  const exampleDir = await realpath(resolve(example))
  const originalModules = join(exampleDir, 'node_modules')
  const temporary = await mkdtemp(join(tmpdir(), 'slopifc-example-pack-'))
  const state = { signal: undefined, child: undefined }
  const handlers = new Map()
  for (const signal of ['SIGINT', 'SIGTERM']) {
    const handler = () => {
      state.signal ??= signal
      if (state.child) state.child.kill('SIGTERM')
    }
    handlers.set(signal, handler)
    process.on(signal, handler)
  }
  try {
    const archiveHash = await hashFile(archive)
    throwIfInterrupted(state)
    const extraction = await runChild('tar', ['-xzf', archive, '-C', temporary], {}, state)
    if (extraction.status !== 0) {
      throw new Error(`cannot unpack ${archive}: ${extraction.stderr || extraction.signal}`)
    }
    const entries = await readdir(temporary)
    if (entries.length !== 1 || entries[0] !== 'package') throw new Error('npm archive must contain exactly one package directory')
    const unpacked = join(temporary, 'package')
    const manifest = JSON.parse(await readFile(join(unpacked, 'package.json'), 'utf8'))
    if (manifest.name !== packageName) throw new Error(`unexpected npm package: ${manifest.name}`)
    await inventory(unpacked) // Reject archive links before copying.

    const scratch = await copyExampleSources(exampleDir, join(temporary, 'example'), ['node_modules', 'dist', 'public'])
    const publicDir = join(exampleDir, 'public')
    if (await lstat(publicDir).catch((error) => error.code === 'ENOENT' ? undefined : Promise.reject(error))) {
      await linkDirectory(publicDir, join(scratch, 'public'))
    }
    const modules = join(scratch, 'node_modules')
    await linkDependencies(originalModules, modules)
    const installed = join(modules, '@aectooling', 'slopifc-wasm')
    await cp(unpacked, installed, { recursive: true, errorOnExist: true })
    const expected = join(await realpath(join(modules, '@aectooling')), 'slopifc-wasm')
    await assertInstalledArchive(unpacked, installed, expected)
    throwIfInterrupted(state)
    const compiler = join(modules, 'typescript', 'bin', 'tsc')
    const result = await runChild(process.execPath, [compiler, '-b', '--force', '--pretty', 'false', '--traceResolution'], {
      cwd: scratch,
    }, state)
    const resolution = await assertPackedResolutions(result.stdout, installed)
    await checkPackedDeclarations(installed, scratch, resolution)
    await assertInstalledArchive(unpacked, installed, expected)
    if (result.status !== 0) {
      const diagnostics = result.stdout.split(/\r?\n/).filter((line) => /error TS\d+:/.test(line))
      throw new Error(`packed example typecheck failed:\n${diagnostics.join('\n')}\n${result.stderr}`)
    }
    throwIfInterrupted(state)
    if (await hashFile(archive) !== archiveHash) throw new Error(`npm archive changed during the example check: ${archive}`)
    console.log(`${exampleDir}: checked ${resolution.roots.length} packed TypeScript resolutions (archive sha256 ${archiveHash})`)
  } finally {
    try {
      await rm(temporary, { recursive: true, force: true })
    } finally {
      for (const [signal, handler] of handlers) process.off(signal, handler)
    }
  }
  throwIfInterrupted(state)
}

if (process.argv[1] && resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  const args = process.argv.slice(2)
  if (args.length !== 4 || args[0] !== '--tarball' || !args[1] || args[2] !== '--example' || !args[3]) {
    throw new Error('usage: check-example-consumer.mjs --tarball PATH --example PATH')
  }
  try {
    await checkExampleConsumer({ tarball: args[1], example: args[3] })
  } catch (error) {
    if (!(error instanceof Interrupted)) throw error
    console.error(error.message)
    process.exitCode = error.signal === 'SIGINT' ? 130 : 143
  }
}
