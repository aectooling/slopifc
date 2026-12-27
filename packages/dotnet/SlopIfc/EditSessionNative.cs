using System.Runtime.InteropServices;

namespace SlopIfc;

[StructLayout(LayoutKind.Sequential)]
internal struct EditHeader
{
    public uint AbiVersion, DescriptorSize;
    public ulong Reserved;
    internal static unsafe EditHeader For<T>() where T : unmanaged => new() { AbiVersion = 1, DescriptorSize = (uint)sizeof(T) };
}

[StructLayout(LayoutKind.Sequential)]
internal unsafe struct EditAttachOptions
{
    public EditHeader Header;
    public delegate* unmanaged[Cdecl]<nint, void> Release;
    public nint Context;
}

[StructLayout(LayoutKind.Sequential)]
internal struct EditAttributeInput
{
    public EditHeader Header;
    public ulong Id;
    public uint Index, WireVersion;
    public NativeSpan Value;
}

[StructLayout(LayoutKind.Sequential)]
internal struct EditHelperOptions
{
    public EditHeader Header;
    public uint Flags, Reserved;
    public ulong ExpectedRevision;
    public NativeSpan Random;
    public nint Cancellation;
}

[StructLayout(LayoutKind.Sequential)]
internal struct EditOwnerHistory
{
    public uint Kind, Reserved;
    public ulong Id, User, Application;
    public long Timestamp;
}

[StructLayout(LayoutKind.Sequential)]
internal struct EditPropertyInput
{
    public EditHeader Header;
    public uint Flags, Scope;
    public ulong ExpectedRevision;
    public NativeSpan Products;
    public ulong Set, Property;
    public NativeSpan CreateName, ValueType;
    public uint WireVersion, Reserved;
    public NativeSpan Value;
    public EditOwnerHistory OwnerHistory;
}

[StructLayout(LayoutKind.Sequential)]
internal struct EditSingleValue
{
    public NativeSpan Name;
    public uint WireVersion, Reserved;
    public NativeSpan Value;
}

[StructLayout(LayoutKind.Sequential)]
internal struct EditAddSet
{
    public EditHeader Header;
    public uint Flags, Reserved;
    public ulong ExpectedRevision;
    public NativeSpan Products, Name, Properties;
    public EditOwnerHistory OwnerHistory;
    public NativeSpan Random;
}

[StructLayout(LayoutKind.Sequential)]
internal struct EditMembership
{
    public EditHeader Header;
    public ulong Relationship;
    public NativeSpan Add, Remove;
}

[StructLayout(LayoutKind.Sequential)]
internal struct EditNamedOptions
{
    public EditHeader Header;
    public uint Flags, Reserved;
    public ulong ExpectedRevision;
    public NativeSpan Products;
    public nint Cancellation;
}

[StructLayout(LayoutKind.Sequential)]
internal struct EditNamedAttribute
{
    public EditHeader Header;
    public uint Flags, Reserved;
    public ulong ExpectedRevision, Id;
    public NativeSpan Name, Products;
    public uint WireVersion, ReservedValue;
    public NativeSpan Value;
}

[StructLayout(LayoutKind.Sequential)]
internal struct EditNamedPropertyOptions
{
    public EditHeader Header;
    public uint Flags, Scope;
    public ulong ExpectedRevision;
    public NativeSpan Products, ValueType;
    public EditOwnerHistory OwnerHistory;
    public NativeSpan Random;
    public nint Cancellation;
}

[StructLayout(LayoutKind.Sequential)]
internal struct EditRoute { public ulong Product, PropertySet, Property; }

[StructLayout(LayoutKind.Sequential)]
internal struct EditHelperView
{
    public EditHeader Header;
    public ulong PropertySet;
    public uint Applied, Reserved;
    public NativeSpan Routes, Removed, Updated, Created;
}

[StructLayout(LayoutKind.Sequential)]
internal unsafe struct EditHelperCreated
{
    public ulong Id;
    public fixed byte Guid[22];
    public fixed byte Reserved[2];
}

[StructLayout(LayoutKind.Sequential)]
internal struct EditReferrerView
{
    public EditHeader Header;
    public ulong Total, Count;
    public nint Referrers;
}

[StructLayout(LayoutKind.Sequential)]
internal struct EditReferrer
{
    public ulong Entity, Target;
    public uint AttributeIndex, Reserved;
    public NativeSpan Type;
}

[StructLayout(LayoutKind.Sequential)]
internal struct EditTypedInput
{
    public EditHeader Header;
    public ulong Id;
    public NativeSpan Type;
    public uint WireVersion, Reserved;
    public NativeSpan Attributes;
}

[StructLayout(LayoutKind.Sequential)]
internal struct EditHeaderStamp
{
    public EditHeader Header;
    public NativeSpan Timestamp, Authors, OriginatingSystem;
}

[StructLayout(LayoutKind.Sequential)]
internal struct EditHeaderFields
{
    public ulong Flags;
    public NativeSpan Description, Organizations, PreprocessorVersion, Name;
}

[StructLayout(LayoutKind.Sequential)]
internal struct ExtendedHeaderStamp
{
    public EditHeaderStamp Prefix;
    public EditHeaderFields Fields;
}

[StructLayout(LayoutKind.Sequential)]
internal struct EditBootstrap
{
    public EditHeader Header;
    public uint Flags, Reserved;
    public NativeSpan ProjectName, LengthPrefix, Site, Building, Storey, Person, Organization, Application, ApplicationIdentifier, ApplicationVersion;
    public long OwnerTimestamp;
    public EditHeaderStamp HeaderStamp;
    public NativeSpan Random;
    public EditHeaderFields Fields;
}

[StructLayout(LayoutKind.Sequential)]
internal struct EditBootstrapIds
{
    public ulong Project, Units, ModelContext, BodyContext, AxisContext, Site, Building, Storey, OwnerHistory;
}

[StructLayout(LayoutKind.Sequential)]
internal struct EditStoreyRow
{
    public NativeSpan Name;
    public double Elevation;
}

[StructLayout(LayoutKind.Sequential)]
internal struct EditStoreyRequest
{
    public EditHeader Header;
    public uint Flags, Reserved;
    public ulong Building, OwnerHistory;
    public NativeSpan Rows, Random;
}

[StructLayout(LayoutKind.Sequential)]
internal struct EditCreatedView
{
    public EditHeader Header;
    public ulong FirstId, RecordCount, MapId;
    public NativeSpan RowIds;
    public EditBootstrapIds Bootstrap;
    public ulong UpperBound, BodyBytes;
}

[StructLayout(LayoutKind.Sequential)]
internal struct EditMeshColumns
{
    public EditHeader Header;
    public uint PositionWidth, Reserved;
    public nint Positions;
    public ulong VertexCount;
    public NativeSpan Indices, VertexOffsets, TriangleOffsets, Closed;
}

[StructLayout(LayoutKind.Sequential)]
internal struct EditFrames
{
    public NativeSpan Positions, Axes, RefDirections;
}

[StructLayout(LayoutKind.Sequential)]
internal struct EditSweepColumns
{
    public EditHeader Header;
    public NativeSpan ProfileKinds, ProfileParameters;
    public EditFrames Placements;
    public NativeSpan SweepKinds, Directions, AxisOrigins, DepthsOrAngles, RingPoints, RingOffsets, ProfileRingOffsets;
}

[StructLayout(LayoutKind.Sequential)]
internal struct EditProductColumns
{
    public EditHeader Header;
    public uint Flags, Reserved;
    public ulong BodyContext, OwnerHistory;
    public NativeSpan Kinds;
    public EditFrames Placements;
    public NativeSpan Containers, Items, ItemOffsets, Names, NameOffsets, NamePresent, Random;
}


[StructLayout(LayoutKind.Sequential)]
internal struct EditProductColumnsV2
{
    public EditProductColumns Base;
    public NativeSpan Attributes;
}

[StructLayout(LayoutKind.Sequential)]
internal struct EditBrepColumns
{
    public EditHeader Header;
    public uint TableVersion, Encoding, Flags, RealWidth;
    public NativeSpan ItemKinds;
    public NativeSpan ItemEncodings;
    public NativeSpan SurfaceOffsets;
    public NativeSpan CurveOffsets;
    public NativeSpan VertexOffsets;
    public NativeSpan EdgeOffsets;
    public NativeSpan ShellOffsets;
    public NativeSpan SurfaceKinds;
    public NativeSpan SurfaceRealOffsets;
    public NativeSpan SurfaceReals;
    public NativeSpan SurfaceIntOffsets;
    public NativeSpan SurfaceInts;
    public NativeSpan CurveKinds;
    public NativeSpan CurveRealOffsets;
    public NativeSpan CurveReals;
    public NativeSpan CurveIntOffsets;
    public NativeSpan CurveInts;
    public NativeSpan VertexPositions;
    public NativeSpan EdgeVertices;
    public NativeSpan EdgeCurves;
    public NativeSpan EdgeSameSense;
    public NativeSpan ShellClosed;
    public NativeSpan ShellFaceOffsets;
    public NativeSpan FaceSurfaces;
    public NativeSpan FaceSameSense;
    public NativeSpan FaceLoopOffsets;
    public NativeSpan LoopOrientations;
    public NativeSpan LoopOuter;
    public NativeSpan LoopEdgeOffsets;
    public NativeSpan LoopVertices;
    public NativeSpan UseEdges;
    public NativeSpan UseOrientations;
}

[StructLayout(LayoutKind.Sequential)]
internal struct EditMappedColumns
{
    public EditHeader Header;
    public ulong BodyContext;
    public NativeSpan Items;
    public EditFrames Transforms;
    public NativeSpan Scales, Mirrored;
}

[StructLayout(LayoutKind.Sequential)]
internal struct EditValidateRequest
{
    public uint AbiVersion, DescriptorSize, Profile, BudgetVersion, Flags, KeyLimit;
    public ulong MaxDiagnostics, WorkBudget, MemoryLimit, OwnerGeneration, Revision, StorageGeneration;
}

internal static unsafe partial class EditNative
{
    [LibraryImport(Library, EntryPoint = "slopifc_native_edit_attach")]
    internal static partial uint Attach(nint eager, EditAttachOptions* attach, EditOptions* options, out nint model, out nint error);

    [LibraryImport(Library, EntryPoint = "slopifc_native_edit_is_closed")]
    internal static partial uint IsClosed(EditModelHandle model);

    [LibraryImport(Library, EntryPoint = "slopifc_native_edit_get_revision")]
    internal static partial uint GetRevision(EditModelHandle model, out ulong revision, out nint error);

    [LibraryImport(Library, EntryPoint = "slopifc_native_edit_get_change_summary")]
    internal static partial uint GetChangeSummary(EditModelHandle model, out nint result, out nint error);

    [LibraryImport(Library, EntryPoint = "slopifc_native_edit_commit")]
    internal static partial uint Commit(EditModelHandle model, EditAttributeInput* edits, ulong count, EditOptions* options, out nint result, out nint error);

    [LibraryImport(Library, EntryPoint = "slopifc_native_edit_undo")]
    internal static partial uint Undo(EditModelHandle model, EditOptions* options, out nint result, out nint error);

    [LibraryImport(Library, EntryPoint = "slopifc_native_edit_redo")]
    internal static partial uint Redo(EditModelHandle model, EditOptions* options, out nint result, out nint error);

    [LibraryImport(Library, EntryPoint = "slopifc_native_edit_can_clear_history")]
    internal static partial uint CanClearHistory(EditModelHandle model, out nint result, out nint error);

    [LibraryImport(Library, EntryPoint = "slopifc_native_edit_clear_history")]
    internal static partial uint ClearHistory(EditModelHandle model, EditOptions* options, out nint result, out nint error);

    [LibraryImport(Library, EntryPoint = "slopifc_native_edit_diff")]
    internal static partial uint Diff(EditModelHandle model, uint baseline, out nint result, out nint error);

    [LibraryImport(Library, EntryPoint = "slopifc_native_edit_set_attribute")]
    internal static partial uint SetAttribute(EditModelHandle model, ulong id, byte* name, ulong nameLength, uint wireVersion, byte* value, ulong valueLength, EditNamedOptions* options, out nint result, out nint error);

    [LibraryImport(Library, EntryPoint = "slopifc_native_edit_set_attributes")]
    internal static partial uint SetAttributes(EditModelHandle model, EditNamedAttribute* edits, ulong count, EditNamedOptions* options, out nint result, out nint error);

    [LibraryImport(Library, EntryPoint = "slopifc_native_edit_set_property")]
    internal static partial uint SetProperty(EditModelHandle model, ulong id, byte* set, ulong setLength, byte* name, ulong nameLength, uint wireVersion, byte* value, ulong valueLength, EditNamedPropertyOptions* options, out nint result, out nint error);

    [LibraryImport(Library, EntryPoint = "slopifc_native_edit_set_property_value")]
    internal static partial uint SetPropertyValue(EditModelHandle model, EditPropertyInput* edit, EditHelperOptions* options, out nint result, out nint error);

    [LibraryImport(Library, EntryPoint = "slopifc_native_edit_set_property_values")]
    internal static partial uint SetPropertyValues(EditModelHandle model, EditPropertyInput* edits, ulong count, EditHelperOptions* options, out nint result, out nint error);

    [LibraryImport(Library, EntryPoint = "slopifc_native_edit_add_property_set")]
    internal static partial uint AddPropertySet(EditModelHandle model, EditAddSet* input, EditHelperOptions* options, out nint result, out nint error);

    [LibraryImport(Library, EntryPoint = "slopifc_native_edit_update_relationship_members")]
    internal static partial uint UpdateRelationshipMembers(EditModelHandle model, EditMembership* edits, ulong count, EditHelperOptions* options, out nint result, out nint error);

    [LibraryImport(Library, EntryPoint = "slopifc_native_edit_remove_added_property_set")]
    internal static partial uint RemoveAddedPropertySet(EditModelHandle model, ulong id, EditHelperOptions* options, out nint result, out nint error);

    [LibraryImport(Library, EntryPoint = "slopifc_native_edit_reference_owners")]
    internal static partial uint ReferenceOwners(EditModelHandle model, ulong id, uint role, nint cancellation, out nint result, out nint error);

    [LibraryImport(Library, EntryPoint = "slopifc_native_edit_get_owner_history")]
    internal static partial uint GetOwnerHistory(EditModelHandle model, ulong id, out nint result, out nint error);

    [LibraryImport(Library, EntryPoint = "slopifc_native_edit_get_reference_index_info")]
    internal static partial uint GetReferenceIndexInfo(EditModelHandle model, out nint result, out nint error);

    [LibraryImport(Library, EntryPoint = "slopifc_native_edit_release_reference_index")]
    internal static partial uint ReleaseReferenceIndex(EditModelHandle model, out nint result, out nint error);

    [LibraryImport(Library, EntryPoint = "slopifc_native_edit_inspect_edit")]
    internal static partial uint InspectEdit(EditModelHandle model, ulong id, nint cancellation, out nint result, out nint error);

    [LibraryImport(Library, EntryPoint = "slopifc_native_edit_inspect_edits")]
    internal static partial uint InspectEdits(EditModelHandle model, ulong* ids, ulong count, nint cancellation, out nint result, out nint error);

    [LibraryImport(Library, EntryPoint = "slopifc_native_edit_get_property_scope")]
    internal static partial uint GetPropertyScope(EditModelHandle model, ulong set, ulong property, ulong offset, uint includeIds, nint cancellation, out nint result, out nint error);

    [LibraryImport(Library, EntryPoint = "slopifc_native_edit_get_edit_ledger")]
    internal static partial uint GetEditLedger(EditModelHandle model, uint baseline, nint cancellation, out nint result, out nint error);

    [LibraryImport(Library, EntryPoint = "slopifc_native_edit_get_ledger_elements")]
    internal static partial uint GetLedgerElements(EditModelHandle model, ulong* ids, ulong count, byte* filter, ulong filterLength, ulong offset, ulong limit, nint cancellation, out nint result, out nint error);

    [LibraryImport(Library, EntryPoint = "slopifc_native_edit_result_placement_ids")]
    internal static partial nint PlacementIds(nint result);
    [LibraryImport(Library, EntryPoint = "slopifc_native_edit_type_attributes")]
    internal static partial uint TypeAttributes(uint schema, byte* name, ulong length, out nint result, out nint error);
    [LibraryImport(Library, EntryPoint = "slopifc_native_edit_enumeration_values")]
    internal static partial uint EnumerationValues(uint schema, byte* name, ulong length, out nint result, out nint error);

    [LibraryImport(Library, EntryPoint = "slopifc_native_edit_generate_global_id")]
    internal static partial uint GenerateGlobalId(byte* random, ulong length, uint flags, byte* output, out nint error);

    [LibraryImport(Library, EntryPoint = "slopifc_native_edit_get_element_data")]
    internal static partial uint GetElementData(EditModelHandle model, ulong id, uint flags, nint cancellation, out nint result, out nint error);

    [LibraryImport(Library, EntryPoint = "slopifc_native_edit_get_element_identity")]
    internal static partial uint GetElementIdentity(EditModelHandle model, ulong id, uint flags, out nint result, out nint error);

    [LibraryImport(Library, EntryPoint = "slopifc_native_edit_get_edit_context")]
    internal static partial uint GetEditContext(EditModelHandle model, ulong id, nint cancellation, out nint result, out nint error);

    [LibraryImport(Library, EntryPoint = "slopifc_native_edit_clear_cache")]
    internal static partial uint ClearCache(EditModelHandle model, out nint error);

    [LibraryImport(Library, EntryPoint = "slopifc_native_edit_delete")]
    internal static partial uint Delete(EditModelHandle model, ulong* ids, ulong count, EditHelperOptions* options, out nint result, out nint error);

    [LibraryImport(Library, EntryPoint = "slopifc_native_edit_remove_product")]
    internal static partial uint RemoveProduct(EditModelHandle model, ulong id, uint flags, EditHelperOptions* options, out nint result, out nint error);
    [LibraryImport(Library, EntryPoint = "slopifc_native_edit_remove_products")]
    internal static partial uint RemoveProducts(EditModelHandle model, ulong* ids, ulong count, uint flags, EditHelperOptions* options, out nint result, out nint error);

    [LibraryImport(Library, EntryPoint = "slopifc_native_edit_remove_relationship_member")]
    internal static partial uint RemoveRelationshipMember(EditModelHandle model, ulong relationship, ulong member, uint cascade, EditHelperOptions* options, out nint result, out nint error);

    [LibraryImport(Library, EntryPoint = "slopifc_native_edit_drop_property_set")]
    internal static partial uint DropPropertySet(EditModelHandle model, ulong set, uint scope, ulong* owners, ulong count, EditHelperOptions* options, out nint result, out nint error);

    [LibraryImport(Library, EntryPoint = "slopifc_native_edit_purge_unreferenced")]
    internal static partial uint PurgeUnreferenced(EditModelHandle model, NativeSpan* types, ulong count, EditHelperOptions* options, out nint result, out nint error);

    [LibraryImport(Library, EntryPoint = "slopifc_native_edit_create")]
    internal static partial uint Create(uint schema, byte* stamp, ulong length, EditOptions* options, out nint model, out nint error);

    [LibraryImport(Library, EntryPoint = "slopifc_native_edit_bootstrap")]
    internal static partial uint Bootstrap(EditModelHandle model, EditBootstrap* input, EditOptions* options, out nint result, out nint error);

    [LibraryImport(Library, EntryPoint = "slopifc_native_edit_storeys")]
    internal static partial uint Storeys(EditModelHandle model, EditStoreyRequest* request, EditOptions* options, out nint result, out nint error);

    [LibraryImport(Library, EntryPoint = "slopifc_native_edit_stamp_header")]
    internal static partial uint StampHeader(EditModelHandle model, EditHeaderStamp* input, EditOptions* options, out nint result, out nint error);

    [LibraryImport(Library, EntryPoint = "slopifc_native_edit_begin_transaction")]
    internal static partial uint BeginTransaction(EditModelHandle model, EditOptions* options, out ulong token, out nint error);

    [LibraryImport(Library, EntryPoint = "slopifc_native_edit_publish_transaction")]
    internal static partial uint PublishTransaction(EditModelHandle model, ulong token, EditOptions* options, out nint result, out nint error);

    [LibraryImport(Library, EntryPoint = "slopifc_native_edit_abort_transaction")]
    internal static partial uint AbortTransaction(EditModelHandle model, ulong token, out nint error);

    [LibraryImport(Library, EntryPoint = "slopifc_native_edit_reserve_ids")]
    internal static partial uint ReserveIds(EditModelHandle model, ulong token, ulong count, out ulong first, out nint error);

    [LibraryImport(Library, EntryPoint = "slopifc_native_edit_create_typed")]
    internal static partial uint CreateTyped(EditModelHandle model, ulong token, EditTypedInput* rows, ulong count, ulong* ids, out nint error);

    [LibraryImport(Library, EntryPoint = "slopifc_native_edit_create_typed_at")]
    internal static partial uint CreateTypedAt(EditModelHandle model, ulong token, EditTypedInput* rows, ulong count, out nint error);

    [LibraryImport(Library, EntryPoint = "slopifc_native_edit_stage_attributes")]
    internal static partial uint StageAttributes(EditModelHandle model, ulong token, EditAttributeInput* edits, ulong count, out nint error);

    [LibraryImport(Library, EntryPoint = "slopifc_native_edit_triangle_meshes")]
    internal static partial uint TriangleMeshes(EditModelHandle model, EditMeshColumns* columns, EditOptions* options, out nint result, out nint error);

    [LibraryImport(Library, EntryPoint = "slopifc_native_edit_swept_solids")]
    internal static partial uint SweptSolids(EditModelHandle model, EditSweepColumns* columns, EditOptions* options, out nint result, out nint error);

    [LibraryImport(Library, EntryPoint = "slopifc_native_edit_products_v2")]
    internal static partial uint ProductsV2(EditModelHandle model, EditProductColumnsV2* columns, EditOptions* options, out nint result, out nint error);
    [LibraryImport(Library, EntryPoint = "slopifc_native_edit_products")]
    internal static partial uint Products(EditModelHandle model, EditProductColumns* columns, EditOptions* options, out nint result, out nint error);

    [LibraryImport(Library, EntryPoint = "slopifc_native_edit_analytic_breps")]
    internal static partial uint AnalyticBreps(EditModelHandle model, EditBrepColumns* columns, EditOptions* options, out nint result, out nint error);

    [LibraryImport(Library, EntryPoint = "slopifc_native_edit_mapped_items")]
    internal static partial uint MappedItems(EditModelHandle model, EditMappedColumns* columns, EditOptions* options, out nint result, out nint error);

    [LibraryImport(Library, EntryPoint = "slopifc_native_edit_validate")]
    internal static partial uint Validate(EditModelHandle model, nint view, EditValidateRequest* request, nint cancellation, out nint result, out nint error);

    [LibraryImport(Library, EntryPoint = "slopifc_native_edit_mark_saved")]
    internal static partial uint MarkSaved(EditModelHandle model, EditSaveHandle save, EditOptions* options, out nint error);

    [LibraryImport(Library, EntryPoint = "slopifc_native_edit_result_helper_view")]
    internal static partial uint ResultHelperView(nint result, EditHelperView* view, uint capacity);

    [LibraryImport(Library, EntryPoint = "slopifc_native_edit_result_surviving_part_ids")]
    internal static partial uint ResultSurvivingPartIds(nint result, out nint ids, out ulong count);

    [LibraryImport(Library, EntryPoint = "slopifc_native_edit_result_created_view")]
    internal static partial uint ResultCreatedView(nint result, EditCreatedView* view, uint capacity);

    [LibraryImport(Library, EntryPoint = "slopifc_native_edit_error_referrers")]
    internal static partial uint ErrorReferrers(nint error, EditReferrerView* view, uint capacity);
}
