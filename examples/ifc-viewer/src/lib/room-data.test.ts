import { expect, it } from 'vitest'
import type { IfcProductStructureSnapshot } from '@aectooling/slopifc-wasm'
import type { ViewerInstance } from '../types'
import { buildRoomsFromSnapshots } from './room-data'

it('indexes live and meshless rooms with their current labels and storey', () => {
  expect(buildRoomsFromSnapshots([
    { expressID: 7, name:'101', longName:' Office ', levelExpressID:null },
    { expressID: 9, name:null, longName:null, levelExpressID:null },
    { expressID: 8, name:'Hall', longName:'Hall', levelExpressID:12 },
  ], [{ expressID:7, levelExpressID:20 } as IfcProductStructureSnapshot],
  [{ expressID:7, levelExpressID:10 }, { expressID:9, levelExpressID:15 }] as ViewerInstance[])).toEqual([
    { expressID:7, name:'101 · Office', levelExpressID:20, focusable:true },
    { expressID:8, name:'Hall', levelExpressID:12, focusable:false },
    { expressID:9, name:'Space #9', levelExpressID:15, focusable:true },
  ])
})
