import { expect, it } from 'vitest'
import type { LoadedIfc } from '../types'
import { datumFootprint, gridDatumRange } from './viewer-spatial'

it('frames an empty model around the workspace offset or its actual grid axes', () => {
  const model = { instances:[], grids:[], bounds:{ minElevation:0, maxElevation:0 }, workspaceOffset:[12,0,20] } as unknown as LoadedIfc
  expect(datumFootprint(model,null)).toEqual({ centerX:12, centerZ:20, sizeX:12, sizeZ:12, rotationY:0 })
  model.grids = [{ name:'Test', expressID:8, axes:[{ expressID:9, tag:'A', points:Float64Array.of(100,0,200,130,0,240) }] }]
  expect(datumFootprint(model,null)).toEqual({ centerX:115, centerZ:220, sizeX:30, sizeZ:40, rotationY:0 })
  const levels = [null,NaN,5,12].map((e,i) => ({ expressID:i,name:String(i),elevation:e,ifcElevation:e }))
  expect(gridDatumRange(model.bounds,2,levels,false)).toEqual({bottom:4.5,top:17.5})
  expect(gridDatumRange(model.bounds,0,[],false)).toEqual({bottom:-.5,top:3.5})
})
