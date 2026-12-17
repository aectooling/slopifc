import type { Tool } from '../stores/authoring-store'

export const shellFields = {
  thickness: ['Thickness', 'length'], height: ['Height', 'length'], eaveZ: ['Eave elevation', 'length'],
  pitch: ['Pitch (°)', 'angle'], direction: ['Slope direction (° from local X)', 'angle'],
  columns: ['Columns', 'count'], rows: ['Rows', 'count'], mullionWidth: ['Mullion width', 'length'],
  mullionDepth: ['Mullion depth', 'length'], transomHeight: ['Transom height', 'length'],
  panelThickness: ['Panel thickness', 'length'], name: ['Name', 'text'], longName: ['Long name', 'text'],
  gablePitch: ['Pitch (°)', 'angle'], overhang: ['Overhang', 'length'],
} as const
export type ShellField = keyof typeof shellFields
/** Labels Find can match in the gable roof form, beside its shell fields. */
export const GABLE_LABELS = ['Ridge axis', 'Overhang', 'Walls under roof', 'Clip all walls to roof']
export const fieldsForTool: Partial<Record<Tool, ShellField[]>> = {
  slab: ['thickness'], room: ['name','longName','height'], roof: ['eaveZ','thickness','pitch','direction'],
  'gable-roof': ['gablePitch','eaveZ','thickness','overhang'],
  'curtain-wall': ['columns','rows','height','mullionWidth','mullionDepth','transomHeight','panelThickness'],
}
