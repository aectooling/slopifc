import { prepareAssets } from '../../scripts/prepare-assets.mjs'

await prepareAssets(new URL('../', import.meta.url))
