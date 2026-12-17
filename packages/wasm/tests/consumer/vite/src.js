import { createSlopIfc } from '@aectooling/slopifc-wasm'
import { createThreeScene } from '@aectooling/slopifc-wasm/three'
import '@aectooling/slopifc-wasm/parser.worker'

document.querySelector('#app').textContent = [
  typeof createSlopIfc,
  typeof createThreeScene,
].join(':')
