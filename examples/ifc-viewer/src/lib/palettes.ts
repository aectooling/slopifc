// The lens palettes. They are data, shown only under their lens: low chroma
// (OKLCH C ≤ 0.07) and never red or pink, which mean failure in the viewer.

/** The Class lens's colour for each common IFC class (the design mock's set). */
export const CLASS_COLORS: Readonly<Record<string, string>> = {
  IfcWall: '#C9B79C',
  IfcWallStandardCase: '#C9B79C',
  IfcSlab: '#9FB3C8',
  IfcWindow: '#8FB8B0',
  IfcDoor: '#B8927A',
  IfcColumn: '#A39BC0',
  IfcBeam: '#98B498',
  IfcMember: '#959382',
  IfcPlate: '#AEC1CB',
  IfcStair: '#B5B98A',
  IfcStairFlight: '#B5B98A',
  IfcRailing: '#8E9AA8',
  IfcRoof: '#B0A48E',
  IfcCurtainWall: '#9EC2C9',
  IfcCovering: '#C7BDA8',
  IfcOpeningElement: '#CCCAC5',
  IfcSpace: '#BDD0C0',
  IfcFurnishingElement: '#BAA798',
  IfcBuildingElementProxy: '#B1B2AB',
  IfcFooting: '#A0978B',
  IfcDuctSegment: '#9DBBD3',
  IfcPipeSegment: '#D3B39D',
  IfcUnitaryEquipment: '#BFB2C9',
}

/** Other classes, rooms and unnamed materials, assigned by hash. */
export const CATEGORICAL_COLORS = [
  '#C5A793', '#B7AE8E', '#A5B496', '#94B7A7', '#8DB7B9', '#91B4C5',
  '#A0AECB', '#B2A8C7', '#B19A81', '#80A89F', '#88A2B9', '#9B9BBA',
] as const

export const GLAZING_COLOR = '#B9D0D6'

/** The Material lens's colour for a material whose name holds one of the words. */
export const MATERIAL_COLORS: readonly { words: readonly string[], color: string }[] = [
  // Insulation first: 'glass wool'. Then glazing, so 'graphite-tinted glass' stays glass.
  { words: ['INSULATION', 'FIBERGLASS', 'GLASS WOOL', 'MINERAL WOOL', 'ROCK WOOL'], color: '#C8BE9A' },
  { words: ['GLASS', 'GLAZING'], color: GLAZING_COLOR },
  { words: ['UNASSIGNED', 'DEFAULT'], color: '#BBBBBB' },
  { words: ['CONCRETE', 'CEMENT'], color: '#BDBDB6' },
  { words: ['GRAPHITE'], color: '#4A4A48' },
  { words: ['ZINC'], color: '#8E9496' },
  { words: ['STEEL', 'ALUMINIUM', 'ALUMINUM', 'IRON', 'METAL'], color: '#9AA3A8' },
  { words: ['TIMBER', 'WOOD', 'PLYWOOD'], color: '#A68970' },
  { words: ['BRICK', 'MASONRY'], color: '#B2907C' },
  { words: ['STONE', 'GRANITE', 'MARBLE'], color: '#A59D95' },
  { words: ['GYPSUM', 'PLASTER'], color: '#CDCAC3' },
  { words: ['ASPHALT', 'BITUMEN'], color: '#535659' },
  { words: ['EARTH', 'SOIL'], color: '#968B78' },
  { words: ['WATER'], color: '#9DBBD3' },
]
