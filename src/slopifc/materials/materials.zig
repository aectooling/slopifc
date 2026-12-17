//! IFC materials integration (color-only). Build `ColorIndex` once; `MaterialTable` interns MTL slots.

pub const color = @import("color.zig");
pub const Color = color.Color;
pub const ColorIndex = color.ColorIndex;
pub const colorFor = color.colorFor;
pub const colorForItem = color.colorForItem;

pub const material_table = @import("material_table.zig");
pub const MaterialEntry = material_table.MaterialEntry;
pub const MaterialTable = material_table.MaterialTable;
pub const DEFAULT_MATERIAL = material_table.DEFAULT_MATERIAL;
pub const colorForEntry = material_table.colorForEntry;
pub const colorForItemEntry = material_table.colorForItemEntry;
