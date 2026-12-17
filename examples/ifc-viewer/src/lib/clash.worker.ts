import { createSlopIfc, type IfcClashModel, type IfcClashOptions, type IfcClashReportSummaryAndRows, type IfcRenderData } from '@aectooling/slopifc-wasm'

type RenderColumns = Omit<IfcRenderData, 'materials'> & { materials: Omit<IfcRenderData['materials'], 'name'> }
export interface ClashWorkerRequest {
  wasmUrl: string
  models: (Omit<IfcClashModel, 'renderData'> & { renderData: RenderColumns })[]
  options: IfcClashOptions
}
export type ClashWorkerResult = { report: IfcClashReportSummaryAndRows } | { error: string }

self.onmessage = async ({ data }: MessageEvent<ClashWorkerRequest>) => {
  try {
    const runtime = await createSlopIfc({ wasmUrl: data.wasmUrl })
    const models = data.models.map(model => {
      const { materials } = model.renderData
      const name = (index: number) => index < 0 || index >= materials.count ? undefined :
        new TextDecoder().decode(materials.nameData.subarray(materials.nameOffsets[index], materials.nameOffsets[index + 1]))
      return { ...model, renderData: { ...model.renderData, materials: { ...materials, name } } }
    })
    self.postMessage({ report: await runtime.detectClashes(models, data.options) } satisfies ClashWorkerResult)
  } catch (error) {
    self.postMessage({ error: error instanceof Error ? error.message : String(error) } satisfies ClashWorkerResult)
  }
}
