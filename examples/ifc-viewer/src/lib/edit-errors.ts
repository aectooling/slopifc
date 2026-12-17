import { ifcClassName, type IfcEditErrorCode, type IfcEditErrorDetails } from '@aectooling/slopifc-wasm'

const messages: Record<string, string> = {
  WriteCheckFailed: 'This value does not match the IFC attribute type or allowed range.',
  DuplicateOccurrenceSetName: 'A property set with this name already exists on this element. Choose another name.',
  DuplicateProperty: 'Property names must be unique within a set.',
  UnnamedInheritedPropertySet: 'This unnamed type set cannot have an occurrence override. Choose the shared set scope instead.',
  ExpectedTypedPropertyValue: 'Choose a value type for this property.',
  InvalidPropertyRequest: 'Check the property names, types and values, then try again.',
  AmbiguousOccurrenceSet: 'This element has several sets with the same name. The change cannot be applied unambiguously.',
  OwnerHistoryRequired: 'This IFC model needs author information before a new set can be added.',
}
// Stable HC1-B codes take precedence over diagnostic wording, which may change.
const typedMessages: Record<IfcEditErrorCode, string> = {
  product_has_openings: 'This product hosts openings. Confirm their treatment before replacing its body.',
  unsupported_byog_class: 'Choose a concrete element class supported by the project schema.',
  unknown_entity: 'This element no longer exists. Refresh changes and choose a current element.',
  wrong_value_kind: 'This value does not match the IFC attribute type or allowed range.',
  required_attribute: 'This change would leave a required IFC attribute empty.',
  derived_attribute: 'This attribute must keep its schema-defined derived value.',
  arity: "This field does not match the record's declared IFC layout. Choose another field or report the file.",
  attribute_index: 'This attribute is outside the IFC record layout.',
  missing_reference: 'A referenced IFC record no longer exists. Refresh changes and try again.',
  entity_referenced: 'Other IFC records still reference the records selected for deletion.',
  property_not_in_set: 'This property no longer belongs to that set. Refresh changes and try again.',
  product_not_owner: 'This element no longer uses that property set. Refresh changes and choose a current element.',
  inherited_property_set: 'This element inherits the set from its type. Remove it from the type to change what its elements inherit.',
  type_not_owner: 'This type does not have the selected property set.',
  required_inverse: 'A dependent IFC record needs this relationship. Include the dependent record in the deletion or keep the relationship.',
  duplicate_set_name: messages.DuplicateOccurrenceSetName,
  unnamed_inherited_set: messages.UnnamedInheritedPropertySet,
  property_type_change: 'Keep the existing IFC value type for this property.',
  out_of_memory: 'There is not enough memory to complete this change. Clear undo history if offered, then try again.',
  owner_history_required: messages.OwnerHistoryRequired,
  duplicate_property: messages.DuplicateProperty,
  ambiguous_occurrence_set: messages.AmbiguousOccurrenceSet,
  wrong_entity_type: 'This IFC record does not support the requested edit.',
  entity_not_editable: 'This IFC record has no editable simple attributes.',
  invalid_value: messages.WriteCheckFailed,
  string_too_long: 'Shorten this value to the character limit for its IFC field.',
  invalid_property_request: messages.InvalidPropertyRequest,
  invalid_property_graph: 'This property set has inconsistent IFC links. Refresh changes or report the file.',
  invalid_owner_history: 'The IFC author information is invalid for this change.',
  stale_revision: 'The model changed before this edit completed. Refresh changes and try again.',
  invalid_state: 'This document is no longer ready for this edit. Select the element again and retry.',
  closed_model: 'This document is closed. Open it again to continue editing.',
  invalid_entity_id: 'This IFC record ID cannot be represented safely.',
  empty_products: 'Select at least one element.',
  duplicate_product: 'Remove repeated elements from the selection.',
  empty_types: 'Select at least one IFC type.',
  duplicate_type: 'Remove repeated IFC types from the selection.',
  empty_properties: 'Add at least one property to the set.',
  duplicate_global_id: 'An IFC identifier already exists. Generate a new identifier and try again.',
  insufficient_entropy: 'Supply enough random bytes for new IFC identifiers, or use automatic generation.',
  missing_entropy: 'This browser cannot generate random IFC identifiers. Open the model in a browser with Web Crypto available.',
  attribute_not_found: 'Choose an editable attribute supported by this IFC schema.',
  identity_attribute: 'This identity field requires an explicit indexed edit.',
  structural_attribute: 'This structural field requires an explicit indexed edit.',
  duplicate_attribute: 'Supply one value for each element and field.',
  ambiguous_selection: 'Choose one explicit selection of elements.',
  property_not_found: 'This set or property is missing. Choose an existing property or add it with an explicit IFC value type.',
  invalid_argument: 'Check the field, value and selected elements, then try again.',
  internal_error: 'The IFC editing runtime failed. Download any available changes and reopen the model.',
  resource_limit: 'This change exceeds the browser editing limit. Download your current changes before continuing.',
  // Authoring builders.
  invalid_columns: 'The geometry input does not have one valid entry per element.',
  invalid_direction: 'A geometry direction is zero. Choose a nonzero direction.',
  invalid_placement: 'The placement axes are not perpendicular.',
  invalid_profile: 'The profile dimensions are invalid.',
  invalid_sweep: 'The extrusion or revolution settings are invalid.',
  revolution_axis_clearance: 'The revolution axis is too close to the profile. Move it farther away.',
  invalid_units: "The model's length or angle unit cannot be resolved.",
  invalid_body_context: 'Choose the 3D Body representation context.',
  invalid_representation: 'Choose geometry items of one representation type.',
  invalid_container: 'Place elements in a storey or other spatial element with a 3D placement.',
  invalid_mapping_scale: 'Use a positive scale.',
  invalid_topology: 'Check the Brep edges, loops and shell connections.',
  invalid_brep_geometry: 'Check the Brep radii, spline knots and weights.',
  brep_encoding_unavailable: 'Choose a Brep encoding supported by the item and IFC schema.',
  not_a_wall: 'Choose a wall to host this opening.',
  mesh_host: 'Choose a wall with an extruded rectangular body. This wall uses a different solid or mesh.',
  clipped_solid: 'Choose a wall with a single unclipped extrusion.',
  mapped_representation: 'This wall uses mapped geometry. Choose a directly represented wall.',
  non_rectangular_profile: 'Choose an extrusion with a rectangular profile.',
  non_vertical_extrusion: 'Choose a wall extruded along its local vertical axis.',
  unsupported_placement: 'The placement of this element is incompatible with this edit.',
  unsupported_window_frame: 'Resizing requires a rectangular four-member frame and a central pane.',
  not_a_storey: 'Choose a storey to edit.',
  not_a_grid: 'Choose a grid to edit.',
  not_a_slab: 'Choose a slab to edit.',
  not_a_door: 'Choose a hosted door to edit.',
  not_a_space: 'Choose a space to edit.',
  not_a_roof: 'Choose a roof to edit.',
  same_wall_join: 'Choose two distinct walls.',
  cross_storey_join: 'Choose walls on the same storey.',
  disjoint_wall_elevation: 'The walls need overlapping vertical extents.',
  parallel_or_collinear_walls: 'Choose walls whose centerlines meet at a corner.',
  acute_wall_join: 'Increase the angle between the walls.',
  walls_do_not_meet: 'Move the wall ends closer to the intersection.',
  ambiguous_wall_junction: 'Choose a free endpoint and a single adjoining wall.',
  invalid_join_geometry: 'Choose a join mode that fits this junction.',
  join_clips_opening: 'Move the opening clear of the trimmed end.',
  join_collapses_wall: 'Lengthen the wall to accommodate this join.',
  not_a_gable_roof: 'Choose a gable roof or one of its two slope slabs.',
  wall_outside_roof_footprint: 'Choose a roof that overlaps the wall in plan.',
  wall_below_roof: 'The wall already ends below the roof.',
  clip_erases_wall: 'Raise the roof above the base of the wall.',
  opening_intersects_roof_clip: 'Lower the opening head or raise the roof.',
  point_inside_wall: 'Click inside the room clear of its walls and boundary lines.',
  open_room_boundary: 'Close the room perimeter before selecting its interior.',
  degenerate_room_boundary: 'Remove narrow or self-touching parts of the perimeter.',
  room_boundary_too_complex: 'Reduce the number of edges or intersections on the storey.',
  not_a_curtain_wall: 'Choose a curtain wall or one of its members or panels.',
  empty_grid_axes: 'Provide at least one axis in each grid direction.',
  duplicate_grid_axis_tag: 'Give each axis in a direction a unique tag.',
  unsupported_grid_axis: 'Use distinct straight axes owned by this grid.',
  unsupported_door_frame: 'Only doors with a recognized frame and panel can be resized.',
  invalid_roof_pitch: 'Set the roof pitch between 0 and 75 degrees.',
  material_layer_set_thickness_locked: 'The associated material layers determine this wall thickness.',
  not_a_window: 'Choose a window to edit.',
  missing_opening: 'This window needs an associated opening before it can be edited.',
  opening_out_of_bounds: 'Keep the full opening inside the length and height of the wall.',
  overlapping_opening: 'Move or resize the opening so it clears the other openings in the wall.',
  ambiguous_parent: 'This element has several spatial parents. Choose an element with one parent.',
  missing_parent: 'This element needs a spatial parent linked to its project.',
  missing_model_context: 'The owning project needs a 3D Model representation context.',
  ambiguous_model_context: 'The owning project has several matching 3D Model contexts.',
  missing_body_context: 'The owning project needs a Body subcontext for model views.',
  ambiguous_body_context: 'The project has several matching Body subcontexts.',
  ambiguous_axis_context: 'The project has several matching Axis subcontexts.',
  unresolved_length_unit: 'Set a resolvable length unit on the owning project.',
  ambiguous_length_unit: 'The owning project must have a single length unit.',
  cyclic_aggregation: 'The spatial hierarchy contains a cycle. Correct its aggregation relationships.',
  invalid_dimensions: 'Enter positive finite dimensions that leave space for the frame and glass.',
  invalid_colour: 'Use finite red, green, blue and alpha values between zero and one.',
  missing_body: 'This element needs a Body representation.',
  unsupported_body: 'This body representation is incompatible with the requested edit.',
  ambiguous_body: 'This element has several Body representations.',
  ambiguous_host: 'This window or opening has conflicting host relationships.',
}
function valueFix(expected: string): string {
  const kind = expected.toLowerCase()
  if (/integer|bigint|count/.test(kind)) return 'whole numbers only (for example 2)'
  if (/label|text|identifier|string/.test(kind)) return 'enter text'
  if (/boolean/.test(kind)) return 'choose true or false'
  if (/logical/.test(kind)) return 'choose true, false or unknown'
  if (/real|number|measure/.test(kind)) return 'enter a finite number within the allowed range'
  if (/enum/.test(kind)) return 'choose a listed IFC value'
  if (/ref|entity/.test(kind)) return 'choose an existing IFC record'
  if (/binary/.test(kind)) return 'enter valid binary data'
  if (/list|aggregate/.test(kind)) return 'supply a list of the expected IFC values'
  return 'use a value matching this IFC type'
}
export function describeEditError(error: unknown, fieldLabel?: string): string {
  const code = error && typeof error === 'object' && 'code' in error ? error.code : undefined
  const details = error && typeof error === 'object' ? error as IfcEditErrorDetails : {}
  if (['wrong_value_kind', 'property_type_change', 'invalid_value'].includes(String(code)) && details.expectedKind) {
    const field = details.propertyName ?? details.attributeName ?? fieldLabel ?? 'Field'
    return `${field} is ${ifcClassName(details.expectedType ?? details.expectedKind!)}: ${valueFix(details.expectedType ?? details.expectedKind)}.`
  }
  if (code === 'wrong_entity_type' && details.expectedType) return `Expected ${ifcClassName(details.expectedType)}; this record is ${ifcClassName(details.entityType ?? 'another IFC type')}. Choose a record of type ${ifcClassName(details.expectedType)}.`
  const friendly = typeof code === 'string' ? typedMessages[code as IfcEditErrorCode] : undefined
  if (friendly) return friendly
  const message = error instanceof Error ? error.message : String(error)
  for (const [code, text] of Object.entries(messages)) if (message.includes(code)) return text
  const plain = message.replace(/^ERR_[A-Z_]+:\s*/i, '').replace(/^edit:\s*/i, '')
  if (/^[A-Z][a-z]+(?:[A-Z][a-z]+)+(?:;.*)?$/.test(plain)) return `The change could not be applied: ${plain.split(';')[0].replace(/([a-z])([A-Z])/g, '$1 $2').toLowerCase()}.`
  return plain
}
