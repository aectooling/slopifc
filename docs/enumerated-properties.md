# Editing an enumerated property

Use the same named setter as for a single value. For example, to mark a wall for demolition, pass the label as a string.

```ts
model.edit.setProperty(wall, 'Pset_WallCommon', 'Status', 'DEMOLISH')
await session.setProperty(wall, 'Pset_WallCommon', 'Status', 'DEMOLISH', {
  valueType: 'IFCLABEL', convert: true,
})
```

```python
model.set_property(wall, "Pset_WallCommon", "Status", "DEMOLISH")
```

```csharp
model.SetProperty(wall, "Pset_WallCommon", "Status", IfcEditValue.Text("DEMOLISH"));
```

The setter replaces the entire selection with one typed value. It preserves
the `IfcPropertyEnumeratedValue`, its description and its reference to the
original `IfcPropertyEnumeration`. The list of allowed values and its unit stay
unchanged. To author a selection containing several values, use a separate
attribute edit on the intended property record, taking sharing into account.

- With an `EnumerationReference`, the referenced list supplies the wrapper even
  if the selection is empty. Both the IFC type and the value must match a
  member. Labels are case-sensitive. An explicit type or conversion cannot
  bypass this check.
- Without a reference, the first selected value supplies the wrapper and
  there is no membership restriction. For an empty selection supply a typed
  input or an explicit wrapper (`valueType`, `value_type` or `ValueType`).
- The default scope isolates the selected products. A shared set splits,
  and a property used by another set is copied before writing. Shared scope
  updates the owners of the chosen set while preserving other sets.
- An invalid selection rejects the whole call. A successful multi-product
  edit can be undone and redone as one change.

Creating a missing property with the named setter still creates a single-value
property. To define new choices, create the enumeration and enumerated property
explicitly.
