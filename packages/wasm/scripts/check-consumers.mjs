import { spawnSync } from 'node:child_process'
import { closeSync, existsSync, openSync, readFileSync, readSync, statSync } from 'node:fs'
import { createHash } from 'node:crypto'
import {
  access,
  cp,
  lstat,
  mkdir,
  mkdtemp,
  readFile,
  readdir,
  realpath,
  rm,
  writeFile,
} from 'node:fs/promises'
import { tmpdir } from 'node:os'
import { createRequire } from 'node:module'
import { dirname, isAbsolute, join, relative, resolve, sep } from 'node:path'
import { fileURLToPath } from 'node:url'

const packageDir = dirname(dirname(fileURLToPath(import.meta.url)))
const repositoryDir = dirname(dirname(packageDir))
const fixtureDir = join(packageDir, 'tests', 'consumer')
const exampleNames = ['ifc-viewer', 'ifc-converter', 'ifc-bench']
const packageName = '@aectooling/slopifc-wasm'

// Keep this resolver self-contained: release.yml copies this verifier alone
// into older release sources, including its post-publish verification job.
const pointerLimit = 1024 // Git LFS rejects pointer files at or above this size.

/** @param {string} path */
function pointer(path) {
  const size = statSync(path).size
  if (size >= pointerLimit) return
  const fd = openSync(path, 'r')
  let text
  try {
    const bytes = Buffer.alloc(pointerLimit)
    const count = readSync(fd, bytes)
    if (count !== size) return // A changing file must not become a skipped fixture.
    text = bytes.subarray(0, count).toString('utf8')
  } finally { closeSync(fd) }
  // Canonical v1 syntax: exact version, allowed ordered keys, lowercase SHA-256,
  // int64 byte count, Unix newlines, and no trailing data. See Git LFS spec.md.
  const match = /^version https:\/\/git-lfs\.github\.com\/spec\/v1\n((?:ext-[0-9]-[a-z0-9][a-z0-9.-]* sha256:[0-9a-f]{64}\n)*)oid sha256:([0-9a-f]{64})\nsize (0|[1-9][0-9]*)\n$/.exec(text)
  if (!match || match[0] !== text || BigInt(match[3]) > 0x7fff_ffff_ffff_ffffn) return
  let priority = -1
  for (const line of match[1].split('\n').filter(Boolean)) {
    const next = Number(line[4])
    if (next <= priority) return
    priority = next
  }
  return { oid: match[2], size: BigInt(match[3]), extensions: match[1] !== '' }
}

/** @param {string} path
 * @param {{ oid: string; size: bigint }} expected
 * @param {string} name */
function verifyCachedObject(path, expected, name) {
  const fd = openSync(path, 'r')
  try {
    const bytes = Buffer.alloc(1024 * 1024)
    const hash = createHash('sha256')
    let size = 0n
    for (;;) {
      const count = readSync(fd, bytes)
      if (count === 0) break
      size += BigInt(count)
      hash.update(bytes.subarray(0, count))
    }
    if (size !== expected.size) throw new Error(`Corrupt LFS cache object for ${name}: size mismatch (expected ${expected.size}, received ${size})`)
    if (hash.digest('hex') !== expected.oid) throw new Error(`Corrupt LFS cache object for ${name}: SHA-256 mismatch`)
  } finally { closeSync(fd) }
}

/** Resolve existing files/cache objects only; malformed inputs stay visible to the parser.
 * @param {string | URL} input */
export function corpusFixture(input) {
  const path = input instanceof URL ? fileURLToPath(input) : resolve(input)
  const name = relative(repositoryDir, path).replaceAll('\\', '/')
  try {
    const expected = pointer(path)
    if (expected === undefined) return { path }
    const objects = process.env.SLOPIFC_LFS_OBJECTS
    // Extensions can transform the stored object; only Git LFS can smudge them.
    if (objects && !expected.extensions) {
      const cached = resolve(objects, expected.oid.slice(0, 2), expected.oid.slice(2, 4), expected.oid)
      verifyCachedObject(cached, expected, name)
      return { path: cached }
    }
  } catch (error) {
    if (/** @type {NodeJS.ErrnoException} */ (error).code !== 'ENOENT') throw error
  }
  const reason = `Corpus fixture ${name} is missing or a Git LFS pointer. Download the optional GNI BIM Dataset as described in the root README.`
  if (process.env.SLOPIFC_REQUIRE_CORPUS === '1') throw new Error(reason)
  return { path, reason }
}

/** @param {string | URL} input
 * @param {(reason: string) => void} skip */
export function requireCorpusFixture(input, skip) {
  const fixture = corpusFixture(input)
  if (fixture.reason) {
    skip(fixture.reason)
    throw new Error(fixture.reason) // Stop before parsing even if a callback returns.
  }
  return fixture.path
}

/** @param {string | URL} input
 * @param {(reason: string) => void} skip */
export function readCorpusFixture(input, skip) {
  return readFileSync(requireCorpusFixture(input, skip))
}

function inside(root, path) {
  const rel = relative(root, path)
  return rel === '' || (!isAbsolute(rel) && rel !== '..' && !rel.startsWith(`..${sep}`))
}

// The trace proves that tsconfig aliases and nested dependencies did not make
// a consumer use repository sources or a different installed package.
export async function assertPackedResolutions(trace, installed) {
  const expected = await realpath(installed)
  const resolved = []
  const specifiers = new Set()
  const sourcePaths = new Map()
  let context
  for (const line of trace.split(/\r?\n/)) {
    const opening = /^======== Resolving module '([^']+)' from '([^']+)'\. ========$/.exec(line)
    if (opening) {
      context = { name: opening[1], from: opening[2] }
      continue
    }
    const match = /^======== Module name '([^']+)' was (.*)$/.exec(line)
    if (!match) continue
    const location = /^successfully resolved to '([^']+)'/.exec(match[2])?.[1]
    if (match[1] === packageName || match[1].startsWith(`${packageName}/`)) {
      if (!location) throw new Error(`example package import did not resolve: ${line}`)
      const actual = await realpath(location)
      if (!inside(expected, actual)) throw new Error(`example package import resolved outside the packed dependency: ${line}`)
      resolved.push(actual)
      specifiers.add(match[1])
    }
    if (context?.name === match[1] && (match[1].startsWith('.') || isAbsolute(match[1])) &&
        /slopifc-wasm/i.test(context.from) && /\.d\.(?:ts|mts|cts)$/.test(context.from)) {
      if (!sourcePaths.has(context.from)) sourcePaths.set(context.from, await realpath(context.from))
      if (inside(expected, sourcePaths.get(context.from))) {
        if (!location) throw new Error(`packed declaration dependency did not resolve: ${context.from}: ${line}`)
        const actual = await realpath(location)
        if (!inside(expected, actual) || !/\.d\.(?:ts|mts|cts)$/.test(actual)) {
          throw new Error(`packed declaration dependency did not resolve to a packed declaration: ${context.from}: ${line}`)
        }
      }
    }
    context = undefined
  }
  if (resolved.length === 0) throw new Error('TypeScript did not trace any example package imports')
  return { roots: resolved, specifiers: [...specifiers] }
}

// Check the installed artifact with both supported TypeScript resolution modes.
// Only diagnostics located in this package are inspected: dependency errors are
// not our baseline. A missing optional peer is allowed only when the consumer
// does not load the declaration that imports it.
export async function checkPackedDeclarations(installed, consumerDir, { roots, specifiers } = {}) {
  const ts = createRequire(join(consumerDir, 'package.json'))('typescript')
  const root = await realpath(installed)
  const manifest = JSON.parse(await readFile(join(root, 'package.json'), 'utf8'))
  const optional = Object.keys(manifest.peerDependenciesMeta ?? {})
    .filter((name) => manifest.peerDependenciesMeta[name]?.optional)
  const isOptionalPeer = (name) => optional.some((peer) =>
    name === peer || name.startsWith(`${peer}/`) || (peer.startsWith('@types/') && name === peer.slice('@types/'.length)))
  const declarations = []
  async function collect(directory) {
    for (const entry of await readdir(directory, { withFileTypes: true })) {
      const path = join(directory, entry.name)
      if (entry.isDirectory()) await collect(path)
      else if (entry.isFile() && /\.d\.(?:ts|mts|cts)$/.test(entry.name)) declarations.push(path)
      else if (entry.isSymbolicLink()) throw new Error(`packed declaration tree contains a link: ${path}`)
    }
  }
  await collect(root)
  if (declarations.length === 0) throw new Error(`packed dependency has no declarations: ${root}`)

  const failures = new Set()
  const unverifiedOptional = new Set()
  const fallbackRoots = roots ? await Promise.all(roots.map((file) => realpath(resolve(file)))) : []
  const imports = specifiers ?? (roots ? [] : [manifest.name])
  const publicImports = Object.keys(manifest.exports ?? {})
    .map((subpath) => subpath === '.' ? manifest.name : `${manifest.name}${subpath.slice(1)}`)
  const compilerOptions = {
    target: ts.ScriptTarget.ES2022, noEmit: true, strict: true, exactOptionalPropertyTypes: true, types: [],
    lib: ['lib.es2022.d.ts', 'lib.dom.d.ts', 'lib.dom.iterable.d.ts', 'lib.esnext.disposable.d.ts'],
  }
  const modes = [
    { name: 'Bundler', module: ts.ModuleKind.ESNext, moduleResolution: ts.ModuleResolutionKind.Bundler },
    { name: 'NodeNext', module: ts.ModuleKind.NodeNext, moduleResolution: ts.ModuleResolutionKind.NodeNext },
  ]

  for (const { name: mode, ...moduleOptions } of modes) {
    const options = { ...compilerOptions, ...moduleOptions }
    const entryRoots = []
    const publicRoots = []
    for (const name of new Set([...imports, ...publicImports])) {
      // These non-TypeScript exports have no declaration graph of their own.
      if (name === `${manifest.name}/package.json` || name.endsWith('.wasm')) continue
      const match = ts.resolveModuleName(name, join(consumerDir, '__packed_consumer.mts'), options, ts.sys,
        undefined, undefined, ts.ModuleKind.ESNext).resolvedModule
      if (!match || !/\.d\.(?:ts|mts|cts)$/.test(match.resolvedFileName)) {
        failures.add(`[${mode}] package import did not resolve to a declaration: ${name}`)
        continue
      }
      const actual = await realpath(match.resolvedFileName)
      if (!inside(root, actual)) failures.add(`[${mode}] package import resolved outside the packed dependency: ${name}`)
      else {
        publicRoots.push(actual)
        if (imports.includes(name)) entryRoots.push(actual)
      }
    }
    if (entryRoots.length === 0) entryRoots.push(...fallbackRoots)
    if (entryRoots.length === 0 && publicRoots.length === 0) continue

    const host = ts.createCompilerHost(options)
    host.getCurrentDirectory = () => consumerDir
    const entryProgram = ts.createProgram(entryRoots, options, host)
    const reachable = new Set(entryProgram.getSourceFiles()
      .map((file) => resolve(file.fileName)).filter((file) => inside(root, file)))
    // Each public entry must work without globals from unrelated entry graphs,
    // including subpaths the consumer never imports. Consumer reachability above
    // still determines whether a missing optional peer is an error or a warning.
    const programs = [...new Set([...publicRoots, ...entryRoots])].map((file) =>
      entryRoots.length === 1 && file === entryRoots[0] ? entryProgram : ts.createProgram([file], options, host))
    // Also check private declarations; this combined program cannot replace the
    // isolated public-entry programs because unrelated roots can inject globals.
    let completeProgram
    if (declarations.some((file) => !reachable.has(resolve(file)))) {
      completeProgram = ts.createProgram(declarations, options, host)
      programs.push(completeProgram)
    }
    for (const program of programs) {
      for (const file of declarations) {
        const source = program.getSourceFile(file)
        if (!source) {
          if (program === completeProgram) throw new Error(`cannot load packed declaration: ${file}`)
          continue
        }
        const diagnostics = [...program.getSyntacticDiagnostics(source), ...program.getSemanticDiagnostics(source)]
        const optionalMissing = (diagnostic) => {
          const span = source.text.slice(diagnostic.start, diagnostic.start + diagnostic.length)
          const quoted = /^['"]([^'"]+)['"]$/.exec(span)
          const missing = quoted?.[1] ?? (diagnostic.code === 2688 ? span : undefined)
          return [2307, 2688, 2792, 7016].includes(diagnostic.code) && missing && isOptionalPeer(missing)
        }
        const missingOptionalGlobalTypes = diagnostics.some((diagnostic) => diagnostic.code === 2688 && optionalMissing(diagnostic))
        for (const diagnostic of diagnostics) {
          const relativeFile = relative(root, file).split(sep).join('/')
          const message = ts.flattenDiagnosticMessageText(diagnostic.messageText, '\n')
          if (!reachable.has(resolve(file)) && optionalMissing(diagnostic)) {
            unverifiedOptional.add(relativeFile)
            continue
          }
          // Missing optional global types can cause follow-on unknown-global
          // errors in that same unused declaration. These globals cannot be
          // verified until the peer is installed; report that limitation below.
          // Other errors, including circular aliases, are checked normally.
          if (!reachable.has(resolve(file)) && missingOptionalGlobalTypes &&
              [2304, 2503, 2552, 2580, 2583, 2584, 2591, 2833].includes(diagnostic.code)) {
            unverifiedOptional.add(relativeFile)
            continue
          }
          const position = source.getLineAndCharacterOfPosition(diagnostic.start ?? 0)
          failures.add(`[${mode} TS${diagnostic.code}] ${relativeFile}:${position.line + 1}:${position.character + 1}: ${message}`)
        }
      }
    }
  }

  // Relative references must be declaration files in the archive, even if a
  // JavaScript fallback or a path outside the artifact happens to typecheck.
  const bundler = { module: ts.ModuleKind.ESNext, moduleResolution: ts.ModuleResolutionKind.Bundler }
  for (const file of declarations) {
    const info = ts.preProcessFile(await readFile(file, 'utf8'), true, true)
    for (const { fileName } of info.importedFiles) {
      if (!fileName.startsWith('.') && !isAbsolute(fileName)) continue
      const match = ts.resolveModuleName(fileName, file, bundler, ts.sys).resolvedModule
      const target = match && resolve(match.resolvedFileName)
      if (!match || !/\.d\.(?:ts|mts|cts)$/.test(match.resolvedFileName) || !inside(root, target)) {
        failures.add(`${relative(root, file)}: ${fileName}`)
      }
    }
    for (const { fileName } of info.referencedFiles) {
      const target = resolve(dirname(file), fileName)
      if (!inside(root, target) || !/\.d\.(?:ts|mts|cts)$/.test(target) || !ts.sys.fileExists(target)) {
        failures.add(`${relative(root, file)}: ${fileName}`)
      }
    }
  }
  if (failures.size > 0) throw new Error(`unresolved packed declaration dependencies:\n  ${[...failures].join('\n  ')}`)
  if (unverifiedOptional.size > 0) {
    console.warn(`Packed declarations not fully verified without optional peer types: ${[...unverifiedOptional].join(', ')}`)
  }
  return declarations.length
}

export function parsePackageInput(args, cwd = process.cwd()) {
  if (args.length === 0) return undefined
  if (args.length === 2 && args[0] === '--tarball' && args[1]) {
    return { kind: 'tarball', spec: resolve(cwd, args[1]) }
  }
  if (args.length === 1 && args[0] && !args[0].startsWith('-')) {
    return { kind: 'registry', spec: args[0] }
  }
  throw new Error('usage: check-consumers.mjs [PACKAGE_SPEC | --tarball PATH]')
}

export function parseConsumerArgs(args, cwd = process.cwd()) {
  const flag = '--skip-example-consumers'
  if (args.filter((arg) => arg === flag).length > 1) {
    throw new Error(`${flag} may only be supplied once`)
  }
  return {
    input: parsePackageInput(args.filter((arg) => arg !== flag), cwd),
    includeExamples: !args.includes(flag),
  }
}

export function commandForPlatform(command, args, platform = process.platform, path = process.env.PATH ?? '') {
  if (platform !== 'win32' || !['npm', 'npx'].includes(command)) return { command, args }
  // spawnSync cannot execute .cmd files directly. Resolve the npm CLI beside
  // the selected wrapper and let Node run it without shell interpolation.
  for (const directory of path.split(';')) {
    const wrapper = join(directory, `${command}.cmd`)
    if (!existsSync(wrapper)) continue
    const cli = join(directory, 'node_modules', 'npm', 'bin', `${command}-cli.js`)
    if (!existsSync(cli)) throw new Error(`npm CLI not found beside ${wrapper}`)
    return { command: 'node', args: [cli, ...args] }
  }
  throw new Error(`${command}.cmd is not on PATH`)
}

function run(command, args, cwd, { capture = false } = {}) {
  const invocation = commandForPlatform(command, args)
  const result = spawnSync(invocation.command, invocation.args, {
    cwd, encoding: 'utf8', stdio: capture ? 'pipe' : 'inherit', maxBuffer: 128 * 1024 * 1024,
  })
  if (result.error !== undefined) {
    throw new Error(`failed to run ${command}: ${result.error.message}`)
  }
  if (result.status !== 0) {
    if (capture) {
      const diagnostics = (result.stdout ?? '').split(/\r?\n/).filter((line) => /error TS\d+:/.test(line))
      console.error(`${diagnostics.join('\n')}\n${result.stderr ?? ''}`)
    }
    throw new Error(`${command} ${args.join(' ')} exited with ${result.status}`)
  }
  return result.stdout
}

// Examples can declare repository inputs outside their own directory. Mirror
// only those files, preserving relative imports without copying the repository.
export async function copyExampleSources(sourceDir, targetRoot, excluded = ['node_modules', 'dist']) {
  sourceDir = resolve(sourceDir)
  const manifest = JSON.parse(await readFile(join(sourceDir, 'package.json'), 'utf8'))
  const files = manifest.slopifc?.consumerFiles ?? []
  if (!Array.isArray(files) || files.some((file) => typeof file !== 'string' || !file || isAbsolute(file))) {
    throw new Error('slopifc.consumerFiles must be an array of relative file paths')
  }
  const sources = files.map((file) => resolve(sourceDir, file))
  let sourceRoot = sourceDir
  for (const source of sources) {
    while (!inside(sourceRoot, source)) {
      const parent = dirname(sourceRoot)
      if (parent === sourceRoot) throw new Error(`example input is on a different filesystem: ${source}`)
      sourceRoot = parent
    }
  }
  const targetDir = join(targetRoot, relative(sourceRoot, sourceDir))
  await mkdir(dirname(targetDir), { recursive: true })
  await cp(sourceDir, targetDir, {
    recursive: true,
    filter: (source) => !excluded.includes(relative(sourceDir, source).split(sep)[0]),
  })
  for (const source of sources) {
    if (!(await lstat(source)).isFile()) throw new Error(`example input must be a regular file: ${source}`)
    const target = join(targetRoot, relative(sourceRoot, source))
    await mkdir(dirname(target), { recursive: true })
    await cp(source, target)
  }
  return targetDir
}

export async function checkConsumers({
  input,
  fixtures = fixtureDir,
  repository = repositoryDir,
  runCommand = run,
  includeExamples = true,
  checkDeclarations = checkPackedDeclarations,
  checkResolutions = assertPackedResolutions,
} = {}) {
  const root = await mkdtemp(join(tmpdir(), 'slopifc-consumers-'))
  try {
    await cp(fixtures, join(root, 'fixtures'), { recursive: true })
    let selected = input
    if (selected === undefined) {
      const packDir = join(root, 'pack')
      await mkdir(packDir)
      runCommand('npm', ['pack', '--pack-destination', packDir], packageDir)
      const tarballs = (await readdir(packDir)).filter((name) => name.endsWith('.tgz'))
      if (tarballs.length !== 1) {
        throw new Error(`expected one npm tarball, found ${tarballs.length}`)
      }
      selected = { kind: 'tarball', spec: join(packDir, tarballs[0]) }
    }
    if (selected.kind === 'tarball') await access(selected.spec)
    const packageSpec = selected.spec

    const nodeDir = join(root, 'node')
    await mkdir(nodeDir)
    await cp(join(root, 'fixtures', 'node.mjs'), join(nodeDir, 'node.mjs'))
    await cp(
      join(root, 'fixtures', 'public-api.ts'),
      join(nodeDir, 'public-api.ts'),
    )
    await cp(join(root, 'fixtures', 'tsconfig.json'), join(nodeDir, 'tsconfig.json'))
    await writeFile(
      join(nodeDir, 'package.json'),
      '{"private":true,"type":"module"}\n',
    )
    const viteDir = join(root, 'vite')
    await cp(join(root, 'fixtures', 'vite'), viteDir, { recursive: true })
    runCommand(
      'npm',
      [
        'install',
        '--ignore-scripts',
        '--no-audit',
        '--no-fund',
        packageSpec,
        'typescript@5.8.3',
      ],
      nodeDir,
    )
    await checkDeclarations(join(nodeDir, 'node_modules', '@aectooling', 'slopifc-wasm'), nodeDir)
    runCommand('npx', ['--no-install', 'tsc', '-p', 'tsconfig.json'], nodeDir)
    runCommand('node', ['node.mjs'], nodeDir)

    // npm's file dependency syntax takes a filesystem path, not a percent-encoded
    // URL. Windows short temporary paths such as TOMOSA~1 must keep the literal ~.
    // A complete registry spec needs npm: in a manifest dependency value.
    const dependency =
      selected.kind === 'tarball'
        ? `file:${packageSpec.split(sep).join('/')}`
        : `npm:${packageSpec}`
    await writeFile(
      join(viteDir, 'package.json'),
      JSON.stringify({
        private: true,
        type: 'module',
        dependencies: {
          '@aectooling/slopifc-wasm': dependency,
          three: '0.178.0',
          vite: '8.2.1',
        },
        scripts: { build: 'vite build' },
      }),
    )
    runCommand('npm', ['install', '--ignore-scripts', '--no-audit', '--no-fund'], viteDir)
    runCommand('npm', ['run', 'build'], viteDir)

    if (includeExamples) {
      // Run the exact repository example in the independent Node consumer, so
      // self-reference cannot accidentally resolve to the local dist tree.
      await cp(join(root, 'fixtures', 'run-first-edit.mjs'), join(nodeDir, 'run-first-edit.mjs'))
      await cp(join(repository, 'packages', 'wasm', 'examples', 'first-edit.ts'), join(nodeDir, 'first-edit.ts'))
      const viewer = join(repository, 'examples', 'ifc-viewer')
      const fixture = join(viewer, 'tests', 'fixtures', 'viewer-simple.ifc.txt')
      // Older release trees still ship this fixture as their startup sample.
      const sample = corpusFixture(existsSync(fixture) ? fixture : join(viewer, 'public', 'sample.ifc'))
      if (sample.reason) console.log(`SKIP first-edit consumer smoke: ${sample.reason}`)
      else {
        await cp(sample.path, join(nodeDir, 'editing-sample.ifc'))
        runCommand('node', ['run-first-edit.mjs'], nodeDir)
      }
      for (const name of exampleNames) {
        const sourceDir = join(repository, 'examples', name)
        const targetDir = await copyExampleSources(sourceDir, join(root, 'examples', name))
        const packageJsonPath = join(targetDir, 'package.json')
        const packageJson = JSON.parse(await readFile(packageJsonPath, 'utf8'))
        packageJson.dependencies['@aectooling/slopifc-wasm'] = dependency
        await writeFile(packageJsonPath, `${JSON.stringify(packageJson, null, 2)}\n`)
        runCommand(
          'npm',
          ['install', '--ignore-scripts', '--no-audit', '--no-fund'],
          targetDir,
        )
        const trace = runCommand('npx', ['--no-install', 'tsc', '-b', '--pretty', 'false', '--traceResolution'], targetDir, { capture: true })
        const installed = join(targetDir, 'node_modules', '@aectooling', 'slopifc-wasm')
        const resolution = await checkResolutions(trace, installed)
        await checkDeclarations(installed, targetDir, resolution)
        console.log(`${name}: checked ${resolution.roots.length} packed TypeScript resolutions`)
      }
    }
  } finally {
    await rm(root, { recursive: true, force: true })
  }
}

if (process.argv[1] && resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  await checkConsumers(parseConsumerArgs(process.argv.slice(2)))
}
