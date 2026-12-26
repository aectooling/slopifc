using System.Buffers.Text;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using System.Text;
using System.Text.Json;

namespace SlopIfc;

/// <summary>Shared committed reads over mutable edit models and frozen overlays.</summary>
internal sealed partial class EditReader(EditModelHandle handle, bool immutable) : IEntityBackend
{
    private readonly object indexGate = new();
    private (ulong[] Ids, IfcTypeSummary[] Types)? entities;
    private ulong indexRevision;
    private ulong indexStorageGeneration;

    private HandleLease Lease() => handle.Lease();
    public string Schema => EditReads.Schema(handle);
    public ulong Count => EditReads.NativeState(handle).EntityCount;

    private unsafe (ulong[] Ids, IfcTypeSummary[] Types) Entities(CancellationToken token = default)
    {
        using var lease = Lease();
        lock (indexGate)
        {
            if (entities is { } cached)
            {
                if (immutable) return cached;
                var state = EditReads.NativeState(handle);
                if (indexRevision == state.Revision && indexStorageGeneration == state.StorageGeneration)
                    return cached;
            }
            var ids = new List<ulong>();
            var types = new Dictionary<uint, (ulong Representative, ulong Count)>();
            EditCursor cursor;
            var status = EditNative.CursorBegin(handle, &cursor, (uint)sizeof(EditCursor), out var error);
            EditNative.Check(status, error);
            var revision = cursor.Revision;
            var storage = cursor.StorageGeneration;
            while (true)
            {
                token.ThrowIfCancellationRequested();
                status = EditNative.ReadEntities(handle, &cursor, 65536, out var result, out error);
                using var page = new EditResult(result);
                EditNative.Check(status, error);
                var rows = page.Rows();
                if (rows.Length == 0) break;
                foreach (var row in rows)
                {
                    ids.Add(row.Id);
                    types[row.TypeId] = types.TryGetValue(row.TypeId, out var type)
                        ? (type.Representative, type.Count + 1)
                        : (row.Id, 1);
                }
                cursor = page.Read().Cursor;
            }
            // Cursor rows omit the type-name bytes. Fetch one full metadata
            // row per concrete type and verify it belongs to the same revision.
            var groups = types.ToArray();
            var metadata = ProjectMetadata(groups.Select(pair => pair.Value.Representative).ToArray());
            if (!immutable && EditReads.NativeState(handle).Revision != revision)
                throw new IfcStaleRevisionException("The edit revision changed while reading type counts.", null);
            indexRevision = revision;
            indexStorageGeneration = storage;
            entities = (ids.ToArray(), groups.Select((pair, i) => new IfcTypeSummary(metadata.GetTypeName(i), pair.Value.Count, pair.Key))
                .OrderBy(type => type.Type, StringComparer.Ordinal).ToArray());
            return entities.Value;
        }
    }

    public IReadOnlyList<IfcTypeSummary> GetTypeCounts(CancellationToken cancellationToken = default,
        Action<ulong, ulong>? progress = null)
    {
        cancellationToken.ThrowIfCancellationRequested();
        var total = Count;
        progress?.Invoke(0, total);
        var (ids, types) = Entities(cancellationToken);
        if (ids.Length != 0) progress?.Invoke((ulong)ids.Length, (ulong)ids.Length);
        using var lease = Lease();
        cancellationToken.ThrowIfCancellationRequested();
        return Array.AsReadOnly(types);
    }

    public IfcEntityRef EntityAt(ulong index)
    {
        var ids = Entities().Ids;
        if (index >= (ulong)ids.Length) throw new IfcEditException(IfcEditErrorCode.UnknownEntity, $"No entity at index {index}.");
        return new(this, ids[index]);
    }

    private readonly record struct EntityRow(ulong Id, uint TypeId, uint AttributeCount, string TypeName, string? Guid);

    private EntityRow? Row(ulong id, bool required)
    {
        using var lease = Lease();
        return RowLeased(id, required);
    }

    private EntityRow? RowLeased(ulong id, bool required)
    {
        var status = EditNative.FindEntity(handle, id, out var result, out var error);
        using var owned = new EditResult(result);
        if (status == (uint)IfcEditErrorCode.UnknownEntity && !required) { EditNative.ErrorRelease(error); return null; }
        EditNative.Check(status, error);
        var row = owned.Rows()[0];
        return new(row.Id, row.TypeId, row.AttributeCount, Native.Decode(row.TypeName),
            row.Guid.Pointer == 0 ? null : Native.Decode(row.Guid));
    }

    public IfcEntityRef? Find(ulong expressId) => Row(expressId, false) is { } row ? new IfcEntityRef(this, row.Id) : null;

    /// <summary>M5 <c>findElementByGuid</c>: a 22-character GlobalId; if several records share it,
    /// the last in STEP output order wins. Anything else, or a miss, returns null.</summary>
    public unsafe IfcEntityRef? FindByGuid(string guid)
    {
        ArgumentNullException.ThrowIfNull(guid);
        var bytes = Encoding.UTF8.GetBytes(guid);
        using var lease = Lease();
        if (bytes.Length != 22) return null;
        fixed (byte* p = bytes)
        {
            var status = EditNative.FindElementByGuid(handle, p, (ulong)bytes.Length, out var result, out var error);
            using var owned = new EditResult(result);
            if (status == (uint)IfcEditErrorCode.UnknownEntity) { EditNative.ErrorRelease(error); return null; }
            EditNative.Check(status, error);
            return new IfcEntityRef(this, owned.Rows()[0].Id);
        }
    }

    public IReadOnlyList<IfcEntityRef> QueryType(string typeName, bool includeSubtypes = true) =>
        new EntityList(this, QueryTypeIds(typeName, includeSubtypes));

    private unsafe ulong[] QueryTypeIds(string typeName, bool includeSubtypes)
    {
        ArgumentException.ThrowIfNullOrEmpty(typeName);
        var bytes = Encoding.UTF8.GetBytes(typeName);
        using var lease = Lease();
        fixed (byte* name = bytes)
        {
            var status = EditNative.QueryType(handle, name, (ulong)bytes.Length, includeSubtypes ? 1u : 0u, out var result, out var error);
            using var owned = new EditResult(result);
            EditNative.Check(status, error);
            return owned.Integers().ToArray();
        }
    }

    public unsafe IfcMetadata ProjectMetadata(ReadOnlySpan<ulong> expressIds, CancellationToken cancellationToken = default)
    {
        using var lease = Lease();
        var metadata = new IfcMetadata(expressIds.Length);
        if (expressIds.Length == 0) return metadata;
        using var cancellation = new EditCancellation(cancellationToken);
        fixed (ulong* ids = expressIds)
        {
            var status = EditNative.ProjectMetadata(handle, ids, (ulong)expressIds.Length, cancellation.Pointer, out var result, out var error);
            using var owned = new EditResult(result);
            EditNative.Check(status, error, cancellationToken);
            var rows = owned.Rows();
            var copied = new NativeEntity[rows.Length];
            for (var i = 0; i < rows.Length; i++) copied[i] = rows[i].ToEntity();
            metadata.Fill(0, copied);
            return metadata;
        }
    }

    /// <summary>The authored properties, quantities, materials and project units of the selected products as records, decoded from semantic binary format 1.</summary>
    public unsafe IfcSemanticBatch QuerySemanticBatch(ReadOnlySpan<ulong> expressIds, bool includeType = true, CancellationToken cancellationToken = default)
    {
        using var lease = Lease();
        using var cancellation = new EditCancellation(cancellationToken);
        fixed (ulong* ids = expressIds)
        {
            var status = EditNative.QuerySemanticsBinary(handle, ids, (ulong)expressIds.Length, includeType ? 1u : 0u, cancellation.Pointer, out var result, out var error);
            using var owned = new EditResult(result);
            EditNative.Check(status, error, cancellationToken);
            return new IfcSemanticBatch(owned.Bytes().ToArray());
        }
    }

    public unsafe IfcPropertyMatch? FindPropertyByName(ulong expressId, string propertySet, string property)
    {
        ArgumentException.ThrowIfNullOrEmpty(propertySet);
        ArgumentException.ThrowIfNullOrEmpty(property);
        var set = Encoding.UTF8.GetBytes(propertySet);
        var name = Encoding.UTF8.GetBytes(property);
        using var lease = Lease();
        fixed (byte* s = set) fixed (byte* n = name)
        {
            var status = EditNative.FindPropertyByName(handle, expressId, s, (ulong)set.Length, n, (ulong)name.Length, out var result, out var error);
            using var owned = new EditResult(result);
            EditNative.Check(status, error);
            return Match(owned.Bytes());
        }
    }

    /// <summary>One match or null per input ID, in input order.</summary>
    public unsafe IReadOnlyList<IfcPropertyMatch?> FindPropertiesByName(ReadOnlySpan<ulong> expressIds, string propertySet, string property)
    {
        ArgumentException.ThrowIfNullOrEmpty(propertySet);
        ArgumentException.ThrowIfNullOrEmpty(property);
        var set = Encoding.UTF8.GetBytes(propertySet);
        var name = Encoding.UTF8.GetBytes(property);
        using var lease = Lease();
        fixed (ulong* ids = expressIds) fixed (byte* s = set) fixed (byte* n = name)
        {
            var status = EditNative.FindPropertiesByName(handle, ids, (ulong)expressIds.Length, s, (ulong)set.Length, n, (ulong)name.Length, out var result, out var error);
            using var owned = new EditResult(result);
            EditNative.Check(status, error);
            var json = new Utf8JsonReader(owned.Bytes());
            if (!json.Read() || json.TokenType != JsonTokenType.StartArray)
                throw new IfcException("Invalid batch property query result.");
            var matches = new IfcPropertyMatch?[expressIds.Length];
            for (var i = 0; i < matches.Length; i++)
            {
                if (!json.Read()) throw new IfcException("Incomplete batch property query result.");
                matches[i] = ReadMatch(ref json);
            }
            if (!json.Read() || json.TokenType != JsonTokenType.EndArray)
                throw new IfcException("Unexpected batch property query result count.");
            return Array.AsReadOnly(matches);
        }
    }

    private static IfcPropertyMatch? Match(ReadOnlySpan<byte> bytes)
    {
        // The native encoder writes this compact shape. Read it without
        // loading the JSON DOM on the first property lookup.
        if (bytes.SequenceEqual("null"u8)) return null;
        var prefix = "{\"propertySet\":\""u8;
        if (bytes.StartsWith(prefix))
        {
            var remaining = bytes[prefix.Length..];
            if (ReadCompactId(ref remaining, "\",\"property\":\""u8, out var set) &&
                ReadCompactId(ref remaining, "\",\"inherited\":"u8, out var property))
            {
                if (remaining.SequenceEqual("false}"u8)) return new(set, property, false);
                if (remaining.SequenceEqual("true}"u8)) return new(set, property, true);
            }
        }
        return MatchJson(bytes);
    }

    private static bool ReadCompactId(ref ReadOnlySpan<byte> bytes, ReadOnlySpan<byte> next, out ulong value)
    {
        if (!Utf8Parser.TryParse(bytes, out value, out var consumed) || !bytes[consumed..].StartsWith(next))
            return false;
        bytes = bytes[(consumed + next.Length)..];
        return true;
    }

    // Other valid JSON spellings still use the structured reader.
    [MethodImpl(MethodImplOptions.NoInlining)]
    private static IfcPropertyMatch? MatchJson(ReadOnlySpan<byte> bytes)
    {
        var json = new Utf8JsonReader(bytes);
        if (!json.Read()) throw new IfcException("Missing property query result.");
        return ReadMatch(ref json);
    }

    // The native result owns the JSON until it is released.
    // Parse the fields in place, then retain only the three managed values.
    private static IfcPropertyMatch? ReadMatch(ref Utf8JsonReader json)
    {
        if (json.TokenType == JsonTokenType.Null) return null;
        if (json.TokenType != JsonTokenType.StartObject) throw new IfcException("Invalid property query result.");
        ulong? set = null, property = null;
        bool? inherited = null;
        while (json.Read() && json.TokenType == JsonTokenType.PropertyName)
        {
            if (json.ValueTextEquals("propertySet"u8)) set = ReadId(ref json);
            else if (json.ValueTextEquals("property"u8)) property = ReadId(ref json);
            else if (json.ValueTextEquals("inherited"u8))
            {
                if (!json.Read()) throw new IfcException("Missing inherited property flag.");
                inherited = json.GetBoolean();
            }
            else json.Skip();
        }
        if (json.TokenType != JsonTokenType.EndObject || set is null || property is null || inherited is null)
            throw new IfcException("Incomplete property query result.");
        return new(set.Value, property.Value, inherited.Value);
    }

    private static ulong ReadId(ref Utf8JsonReader json)
    {
        if (!json.Read() || json.TokenType != JsonTokenType.String ||
            !Utf8Parser.TryParse(json.ValueSpan, out ulong value, out var consumed) || consumed != json.ValueSpan.Length)
            throw new IfcException("Invalid property query ID.");
        return value;
    }

    /// <summary>Products that read <paramref name="property"/> of <paramref name="propertySet"/>, sorted.</summary>
    public ulong[] VisiblePropertyUsers(ulong propertySet, ulong property, CancellationToken cancellationToken = default)
    {
        using var lease = Lease();
        using var cancellation = new EditCancellation(cancellationToken);
        var status = EditNative.VisiblePropertyUsers(handle, propertySet, property, cancellation.Pointer, out var result, out var error);
        using var owned = new EditResult(result);
        EditNative.Check(status, error, cancellationToken);
        return owned.Integers().ToArray();
    }

    public ulong VisiblePropertyUserCount(ulong propertySet, ulong property, CancellationToken cancellationToken = default)
    {
        using var lease = Lease();
        using var cancellation = new EditCancellation(cancellationToken);
        var status = EditNative.VisiblePropertyUserCount(handle, propertySet, property, cancellation.Pointer, out var result, out var error);
        using var owned = new EditResult(result);
        EditNative.Check(status, error, cancellationToken);
        return owned.Integers()[0];
    }

    /// <summary>Prepares this overlay's reference index for the helper reads (0 cap is uncapped).</summary>
    public unsafe IfcReferenceIndexInfo PrepareReferenceIndex(ulong capBytes = 0, CancellationToken cancellationToken = default)
    {
        using var lease = Lease();
        using var cancellation = new EditCancellation(cancellationToken);
        var status = EditNative.PrepareReferenceIndex(handle, capBytes, cancellation.Pointer, out var result, out var error);
        return ReferenceIndex(status, result, error, cancellationToken);
    }

    internal static unsafe IfcReferenceIndexInfo ReferenceIndex(uint status, nint result, nint error, CancellationToken token = default)
    {
        using var owned = new EditResult(result);
        EditNative.Check(status, error, token);
        var bytes = owned.Bytes();
        if (bytes.Length < sizeof(EditReferenceIndexInfo)) throw new IfcException("Incompatible reference index info.");
        var info = System.Runtime.InteropServices.MemoryMarshal.Read<EditReferenceIndexInfo>(bytes);
        return new(info.Present != 0, info.SegmentBytes, info.DeltaBytes, info.FilterBytes, info.CoveredTargets, info.Edges, info.BuildPeak)
        {
            ScanMode = (info.Flags & 1) != 0,
            LazyBuildDeferred = (info.Flags & 2) != 0,
            LazyBuildFallbacks = info.Flags >> 2,
            FallbackScans = info.FallbackScans,
            ScannedBodies = info.ScannedBodies,
            LinkOperations = info.LinkOperations,
        };
    }

    string IEntityBackend.EntityTypeName(ulong id) => Row(id, true)!.Value.TypeName;

    internal unsafe IfcOpenDiagnostics GetOpenDiagnostics()
    {
        using var lease = Lease();
        var status = EditNative.GetOpenDiagnostics(handle, out var result, out var error);
        using var owned = new EditResult(result);
        EditNative.Check(status, error);
        using var document = JsonDocument.Parse(owned.Bytes().ToArray());
        var root = document.RootElement;
        return new(root.GetProperty("opaqueCount").GetUInt32(),
            Array.AsReadOnly(root.GetProperty("opaqueTypes").EnumerateArray().Select(type => type.GetString()!).ToArray()));
    }

    private readonly AttributeIndices attributeIndices = new();
    uint IEntityBackend.EntityTypeId(ulong id) => Row(id, true)!.Value.TypeId;
    uint IEntityBackend.EntityAttributeCount(ulong id) => Row(id, true)!.Value.AttributeCount;
    string? IEntityBackend.EntityGlobalId(ulong id) => Row(id, true)!.Value.Guid;

    unsafe bool IEntityBackend.IsA(ulong id, string typeName)
    {
        ArgumentException.ThrowIfNullOrEmpty(typeName);
        var bytes = Encoding.UTF8.GetBytes(typeName);
        using var lease = Lease();
        fixed (byte* name = bytes)
        {
            var status = EditNative.IsA(handle, id, name, (ulong)bytes.Length, out var result, out var error);
            EditNative.Check(status, error);
            return result != 0;
        }
    }

    private unsafe string AttributeNameLeased(ulong id, uint index)
    {
        var status = EditNative.GetAttributeName(handle, id, index, out var result, out var error);
        using var owned = new EditResult(result);
        EditNative.Check(status, error);
        return Encoding.UTF8.GetString(owned.Bytes());
    }

    unsafe string IEntityBackend.AttributeName(ulong id, ulong index)
    {
        if (index > uint.MaxValue) throw new IfcEditException(IfcEditErrorCode.AttributeIndex, $"Attribute index {index} is out of range.");
        using var lease = Lease();
        return AttributeNameLeased(id, (uint)index);
    }

    private uint ResolveAttributeIndexLeased(ulong id, string name, out EntityRow row)
    {
        row = RowLeased(id, true)!.Value;
        return attributeIndices.Resolve(row.TypeId, row.AttributeCount, (reader: this, id, row.TypeName), name,
            static (s, i) => s.reader.AttributeNameLeased(s.id, i),
            static s => s.TypeName);
    }

    [LibraryImport(Native.Library, EntryPoint = "slopifc_native_edit_read_value")]
    private static unsafe partial uint ReadValueNative(EditModelHandle model, ulong id, uint* path, ulong count, out nint result, out nint error);

    unsafe IfcValue IEntityBackend.Value(ulong id, ReadOnlySpan<ulong> path)
    {
        if (path.IsEmpty) throw new ArgumentException("An attribute index is required.", nameof(path));
        Span<uint> indices = path.Length <= 16 ? stackalloc uint[path.Length] : new uint[path.Length];
        for (var i = 0; i < path.Length; i++)
            indices[i] = path[i] <= uint.MaxValue ? (uint)path[i] : throw new IfcEditException(IfcEditErrorCode.AttributeIndex, $"Value path index {path[i]} is out of range.");
        using var lease = Lease();
        return ValueLeased(id, indices);
    }

    private unsafe IfcValue ValueLeased(ulong id, ReadOnlySpan<uint> indices)
    {
        fixed (uint* p = indices)
        {
            // The result owns the text that the value points to.
            var status = EditNative.Value(handle, id, p, (ulong)indices.Length, out var value, out var result, out var error);
            using var owned = new EditResult(result);
            EditNative.Check(status, error);
            return value.Copy();
        }
    }

    unsafe IfcValue IEntityBackend.ReadNamedValue(ulong id, string name, ReadOnlySpan<ulong> subPath)
    {
        using var lease = Lease();
        var attributeIndex = ResolveAttributeIndexLeased(id, name, out _);
        Span<uint> indices = subPath.Length < 16 ? stackalloc uint[subPath.Length + 1] : new uint[subPath.Length + 1];
        indices[0] = attributeIndex;
        for (var i = 0; i < subPath.Length; i++)
            indices[i + 1] = subPath[i] <= uint.MaxValue ? (uint)subPath[i] : throw new IfcEditException(IfcEditErrorCode.AttributeIndex, $"Value path index {subPath[i]} is out of range.");
        return ValueLeased(id, indices);
    }

    unsafe IReadOnlyList<IfcValue> IEntityBackend.ReadNamedList(ulong id, string name, ReadOnlySpan<ulong> subPath)
    {
        // Single lease across name resolution and one locked native read against one committed revision,
        // decoded in a single O(N) pass.
        using var lease = Lease();
        var attributeIndex = ResolveAttributeIndexLeased(id, name, out var row);
        Span<ulong> basePath = subPath.Length < 16 ? stackalloc ulong[subPath.Length + 1] : new ulong[subPath.Length + 1];
        basePath[0] = attributeIndex;
        subPath.CopyTo(basePath[1..]);
        Span<uint> indices = basePath.Length <= 16 ? stackalloc uint[basePath.Length] : new uint[basePath.Length];
        indices[0] = attributeIndex;
        for (var i = 0; i < subPath.Length; i++)
            indices[i + 1] = subPath[i] <= uint.MaxValue ? (uint)subPath[i] : throw new IfcEditException(IfcEditErrorCode.AttributeIndex, $"Value path index {subPath[i]} is out of range.");
        fixed (uint* p = indices)
        {
            var status = ReadValueNative(handle, id, p, (ulong)indices.Length, out var result, out var error);
            using var owned = new EditResult(result);
            EditNative.Check(status, error);
            return DecodeListValueJson(owned.Bytes(), id, row.TypeName, name, basePath);
        }
    }

    private static IReadOnlyList<IfcValue> DecodeListValueJson(ReadOnlySpan<byte> bytes, ulong id, string typeName,
        string name, ReadOnlySpan<ulong> basePath)
    {
        var json = new Utf8JsonReader(bytes, new JsonReaderOptions { MaxDepth = 256 });
        if (!json.Read() || json.TokenType != JsonTokenType.StartObject)
            throw new IfcException("Invalid native value JSON.");
        IfcValueKind? kind = null;
        List<IfcValue>? items = null;
        while (json.Read() && json.TokenType == JsonTokenType.PropertyName)
        {
            if (json.ValueTextEquals("kind"u8))
            {
                if (!json.Read() || json.TokenType != JsonTokenType.String)
                    throw new IfcException("Invalid native value kind.");
                kind = ParseValueKind(ref json);
                if (kind == IfcValueKind.Omitted) return Array.Empty<IfcValue>();
                if (kind != IfcValueKind.List)
                    throw IfcEntityRef.NonListException(name, basePath, typeName, id, kind.Value);
            }
            else if (json.ValueTextEquals("values"u8))
            {
                if (!json.Read() || json.TokenType != JsonTokenType.StartArray)
                    throw new IfcException("Invalid native list values.");
                items = new List<IfcValue>(Math.Min(1024, bytes.Length / 64));
                while (json.Read() && json.TokenType != JsonTokenType.EndArray)
                    items.Add(ReadJsonElement(ref json));
            }
            else
            {
                if (!json.Read()) throw new IfcException("Incomplete native value JSON.");
                json.Skip();
            }
        }
        if (kind != IfcValueKind.List || items is null)
            throw new IfcException("Incomplete native list JSON.");
        return items.Count == 0 ? Array.Empty<IfcValue>() : items.AsReadOnly();
    }

    private static IfcValue ReadJsonElement(ref Utf8JsonReader json)
    {
        if (json.TokenType != JsonTokenType.StartObject)
            throw new IfcException("Invalid native list element JSON.");
        IfcValueKind? kind = null;
        ulong childCount = 0;
        long integer = 0;
        double real = 0;
        string text = "";
        ulong refId = 0;
        byte[]? hexBytes = null;
        ulong bitLength = 0;

        while (json.Read() && json.TokenType == JsonTokenType.PropertyName)
        {
            if (json.ValueTextEquals("kind"u8))
            {
                if (!json.Read() || json.TokenType != JsonTokenType.String)
                    throw new IfcException("Invalid native element kind.");
                kind = ParseValueKind(ref json);
            }
            else if (json.ValueTextEquals("value"u8))
            {
                if (!json.Read()) throw new IfcException("Missing native element value.");
                switch (kind)
                {
                    case IfcValueKind.Integer:
                        if (json.TokenType != JsonTokenType.String ||
                            !Utf8Parser.TryParse(json.ValueSpan, out integer, out var intConsumed) ||
                            intConsumed != json.ValueSpan.Length)
                            throw new IfcException("Invalid native integer value.");
                        break;
                    case IfcValueKind.Real:
                        real = ParseJsonDouble(ref json);
                        break;
                    case IfcValueKind.String:
                        text = json.GetString() ?? "";
                        break;
                    case IfcValueKind.Enumeration:
                        text = (json.GetString() ?? "").Trim('.');
                        break;
                    case IfcValueKind.Reference:
                        if (json.TokenType != JsonTokenType.String ||
                            !Utf8Parser.TryParse(json.ValueSpan, out refId, out var refConsumed) ||
                            refConsumed != json.ValueSpan.Length)
                            throw new IfcException("Invalid native reference value.");
                        break;
                    default:
                        json.Skip();
                        break;
                }
            }
            else if (json.ValueTextEquals("name"u8))
            {
                if (!json.Read() || json.TokenType != JsonTokenType.String)
                    throw new IfcException("Invalid native typed wrapper name.");
                text = json.GetString() ?? "";
            }
            else if (json.ValueTextEquals("bytes_hex"u8))
            {
                if (!json.Read() || json.TokenType != JsonTokenType.String)
                    throw new IfcException("Invalid native hex payload.");
                hexBytes = Convert.FromHexString(json.GetString() ?? "");
            }
            else if (json.ValueTextEquals("bit_length"u8))
            {
                if (!json.Read() || json.TokenType != JsonTokenType.String ||
                    !Utf8Parser.TryParse(json.ValueSpan, out bitLength, out var bitConsumed) ||
                    bitConsumed != json.ValueSpan.Length)
                    throw new IfcException("Invalid native binary bit length.");
            }
            else if (json.ValueTextEquals("values"u8))
            {
                if (!json.Read() || json.TokenType != JsonTokenType.StartArray)
                    throw new IfcException("Invalid native nested values.");
                while (json.Read() && json.TokenType != JsonTokenType.EndArray)
                {
                    childCount++;
                    json.Skip();
                }
            }
            else
            {
                if (!json.Read()) throw new IfcException("Incomplete native element JSON.");
                json.Skip();
            }
        }
        if (json.TokenType != JsonTokenType.EndObject || kind is null)
            throw new IfcException("Incomplete native element JSON.");
        if (kind.Value == IfcValueKind.String && hexBytes is not null)
            return IfcValue.FromNative(IfcValueKind.String, 0, 0, 0, hexBytes, 0, [], 0);
        if (kind.Value == IfcValueKind.Binary)
            return new IfcValue(IfcValueKind.Binary, 0, 0, 0, "", 0, hexBytes ?? [], bitLength);
        return new IfcValue(kind.Value, childCount, integer, real, text, refId, [], 0);
    }

    private static IfcValueKind ParseValueKind(ref Utf8JsonReader json)
    {
        if (json.ValueTextEquals("list"u8)) return IfcValueKind.List;
        if (json.ValueTextEquals("omitted"u8)) return IfcValueKind.Omitted;
        if (json.ValueTextEquals("derived"u8)) return IfcValueKind.Derived;
        if (json.ValueTextEquals("integer"u8)) return IfcValueKind.Integer;
        if (json.ValueTextEquals("real"u8)) return IfcValueKind.Real;
        if (json.ValueTextEquals("string"u8)) return IfcValueKind.String;
        if (json.ValueTextEquals("enumeration"u8)) return IfcValueKind.Enumeration;
        if (json.ValueTextEquals("reference"u8)) return IfcValueKind.Reference;
        if (json.ValueTextEquals("typed"u8)) return IfcValueKind.TypedWrapper;
        if (json.ValueTextEquals("binary"u8)) return IfcValueKind.Binary;
        throw new IfcException($"Unknown native value kind '{json.GetString()}'.");
    }

    private static double ParseJsonDouble(ref Utf8JsonReader json)
    {
        if (json.TokenType == JsonTokenType.Number) return json.GetDouble();
        if (json.TokenType == JsonTokenType.String)
        {
            if (json.ValueTextEquals("NaN"u8)) return double.NaN;
            if (json.ValueTextEquals("Infinity"u8)) return double.PositiveInfinity;
            if (json.ValueTextEquals("-Infinity"u8)) return double.NegativeInfinity;
        }
        throw new IfcException("Invalid native real value.");
    }
}
