import type { Material } from 'three'

import type { IfcRenderData } from '../tables/render-data.types.js'

export interface CreateThreeSceneOptions {
  materialFactory?: (
    materialIndex: number,
    renderData: IfcRenderData,
  ) => Material
  /** Store batch/offset identifiers in `Object3D.userData`. Defaults to true. */
  includeUserData?: boolean
}
