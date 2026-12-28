/** Canonical keys of the bundled schema tables and their release aliases. */
export function schemaRelease(schema: string): string {
  return schema.toUpperCase().replace(/^IFC2X3TC1$/, 'IFC2X3').replace(/^IFC4ADD2(?:TC1)?$/, 'IFC4')
}
