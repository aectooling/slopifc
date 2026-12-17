import { preparePlanExport, type PlanReply, type PlanRequest } from './plan-export'

let exporter: ReturnType<typeof preparePlanExport>
self.onmessage = async ({ data }: MessageEvent<PlanRequest>) => {
  if ('scene' in data) {
    exporter = preparePlanExport(data.scene, data.source)
    // A request may arrive after initialization has already failed.
    void exporter.catch(() => {})
    return
  }
  let reply: PlanReply
  try {
    reply = { id: data.id, result: (await exporter)(data.options) }
  } catch (error) {
    reply = { id: data.id, error: error instanceof Error ? error.message : String(error) }
  }
  self.postMessage(reply)
}
