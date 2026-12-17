/**
 * Optional Three.js adapter, exposed as `@aectooling/slopifc-wasm/three`.
 *
 * `three` is an optional peer dependency; the core package never imports it.
 */
export type { CreateThreeSceneOptions, IfcThreeScene } from './create-scene.js'
export { createThreeScene } from './create-scene.js'
