import { writeBcfArchive, type BcfArchive } from '@aectooling/slopifc-wasm/bcf'
self.onmessage = async (event: MessageEvent<BcfArchive>) => {
  try {
    const { bytes } = await writeBcfArchive(event.data)
    self.postMessage({ bytes }, { transfer: [bytes.buffer] })
  } catch (error) { self.postMessage({ error: String(error) }) }
}
