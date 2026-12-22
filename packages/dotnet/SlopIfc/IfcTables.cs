using System.Runtime.InteropServices;
using System.Text;

namespace SlopIfc;

/// <summary>A range of a table's text pool. Equal text in one table always has an equal range.</summary>
public readonly record struct IfcText(uint Offset, uint Length);

/// <summary>What an <see cref="IfcTableValue"/> holds. <c>Missing</c>: the entity has no such attribute, or its value is unreadable.</summary>
public enum IfcTableValueKind : uint
{
    Omitted, Derived, Integer, Real, String,
    /// <summary>A string whose bytes are not valid UTF-8; read them with <see cref="IfcTable.GetUtf8"/>.</summary>
    InvalidUtf8String,
    Enumeration, Reference, Binary, List, Typed, Missing,
}

/// <summary>One authored value. <see cref="Measure"/> is the symbol of the type written around it,
/// such as IFCLENGTHMEASURE, or <see cref="IfcTable.None"/>. Enumerations have no dots.</summary>
[StructLayout(LayoutKind.Sequential)]
public readonly struct IfcTableValue
{
    private readonly ulong payload;
    /// <summary>A string, an enumeration literal or the bytes of a binary.</summary>
    public readonly IfcText Text;
    public readonly uint Measure;
    public readonly IfcTableValueKind Kind;
    public long Integer => (long)payload;
    public double Real => BitConverter.UInt64BitsToDouble(payload);
    public ulong ReferenceId => payload;
    /// <summary>The length of a binary in bits.</summary>
    public ulong BitLength => payload;
    internal int FirstItem => (int)(uint)payload;
    internal int ItemCount => (int)(payload >> 32);
}

/// <summary>A selected entity and its range of <see cref="IfcPropertyTable.Assignments"/>.</summary>
[StructLayout(LayoutKind.Sequential)]
public readonly struct IfcTableProduct
{
    public readonly ulong ExpressId;
    internal readonly uint FirstAssignment, AssignmentCount;
}
/// <summary>One set on one product. <see cref="TypeId"/> is the type object a set is inherited from, or 0 for the
/// product's own set. <see cref="RelationshipId"/> connects the product to the set or the type; it is 0 when the
/// selected entity is a type object that lists the set itself.</summary>
[StructLayout(LayoutKind.Sequential)]
public readonly struct IfcTableAssignment
{
    public readonly ulong RelationshipId, TypeId;
    /// <summary>Indices into <see cref="IfcPropertyTable.Products"/> and <see cref="IfcPropertyTable.Sets"/>.</summary>
    public readonly uint Product, Set;
}
/// <summary>The kind of a set. Predefined sets, such as IfcDoorLiningProperties, have attributes for properties.</summary>
public enum IfcTableSetKind : uint { Properties, Quantities, Predefined }
/// <summary>One property or quantity set, however many products share it.</summary>
[StructLayout(LayoutKind.Sequential)]
public readonly struct IfcTableSet
{
    public readonly ulong ExpressId;
    public readonly IfcText Name;
    /// <summary>The symbol of the entity type.</summary>
    public readonly uint Type;
    public readonly IfcTableSetKind Kind;
    internal readonly uint FirstMember, MemberCount;
}
/// <summary>The kind of a property, which fixes its values (<see cref="IfcPropertyTable.Values"/>) and their order.</summary>
public enum IfcPropertyKind : uint
{
    /// <summary>The value.</summary>
    Single,
    /// <summary>The list of values; the enumeration as a reference.</summary>
    Enumerated,
    /// <summary>The list of values.</summary>
    List,
    /// <summary>Upper bound, lower bound, set point, description.</summary>
    Bounded,
    /// <summary>Defining values, defined values, expression, curve interpolation, description.</summary>
    Table,
    /// <summary>The referenced entity, usage name, description.</summary>
    Reference,
    /// <summary>Usage name, description. Has members.</summary>
    Complex,
    /// <summary>The value.</summary>
    Quantity,
    /// <summary>Discrimination, quality, usage, description. Has members.</summary>
    ComplexQuantity,
    /// <summary>The value of one attribute of a predefined set. The Express ID is 0.</summary>
    Attribute,
}
/// <summary>One property or quantity, however many sets share it. The units are indices into
/// <see cref="IfcPropertyTable.Units"/>, or <see cref="IfcTable.None"/> where the project's units apply.</summary>
[StructLayout(LayoutKind.Sequential)]
public readonly struct IfcTableProperty
{
    public readonly ulong ExpressId;
    public readonly IfcText Name;
    /// <summary>The symbol of the entity type.</summary>
    public readonly uint Type;
    public readonly IfcPropertyKind Kind;
    internal readonly uint FirstValue, ValueCount, FirstMember, MemberCount;
    /// <summary>The unit of the values, or of a table's defining values.</summary>
    public readonly uint Unit;
    /// <summary>The unit of a table's defined values.</summary>
    public readonly uint DefinedUnit;
}
/// <summary>An authored unit. <see cref="Name"/> is the SI name, the name of a conversion-based or
/// context-dependent unit, a derived unit's user-defined type or a currency.</summary>
[StructLayout(LayoutKind.Sequential)]
public readonly struct IfcTableUnit
{
    public readonly ulong ExpressId;
    public readonly IfcText UnitType, Prefix, Name;
    /// <summary>The symbol of the entity type.</summary>
    public readonly uint Type;
    private readonly uint reserved;
}

/// <summary>Flat rows that refer to each other by index, with one text pool that strings are decoded from on
/// demand. A table is a copy: it does not change with the model and stays valid after the model is closed.</summary>
public abstract class IfcTable
{
    /// <summary>An absent index.</summary>
    public const uint None = uint.MaxValue;
    private readonly IfcTableValue[] values;
    private readonly IfcText[] symbols;
    private readonly byte[] text;

    private protected IfcTable(in TableData data)
    {
        values = Copy<IfcTableValue>(data.Values, data.ValueCount);
        symbols = Copy<IfcText>(data.Symbols, data.SymbolCount);
        text = Copy<byte>(data.Text, data.TextLength);
        Skipped = data.Skipped;
    }
    private protected static unsafe T[] Copy<T>(nint rows, ulong count) where T : unmanaged =>
        new ReadOnlySpan<T>((void*)rows, checked((int)count)).ToArray();

    /// <summary>Every value of the table.</summary>
    public ReadOnlySpan<IfcTableValue> AllValues => values;
    /// <summary>Items the file refers to but that are absent, malformed or of a wrong type, and were left out.</summary>
    public ulong Skipped { get; }
    /// <summary>The items of a list or typed value; empty for other kinds.</summary>
    public ReadOnlySpan<IfcTableValue> Items(in IfcTableValue value) =>
        value.Kind is IfcTableValueKind.List or IfcTableValueKind.Typed ? AllValues.Slice(value.FirstItem, value.ItemCount) : default;
    public ReadOnlySpan<byte> GetUtf8(IfcText text) => this.text.AsSpan((int)text.Offset, (int)text.Length);
    /// <summary>Compares without decoding the text.</summary>
    private protected bool IsNamed(IfcText text, string name)
    {
        var bytes = GetUtf8(text);
        // UTF-8 has at least one byte for each UTF-16 unit and at most three.
        if (bytes.Length < name.Length || bytes.Length > 3 * name.Length) return false;
        Span<byte> wanted = name.Length <= 128 ? stackalloc byte[3 * name.Length] : new byte[3 * name.Length];
        return bytes.SequenceEqual(wanted[..Encoding.UTF8.GetBytes(name, wanted)]);
    }
    /// <summary>A new string on every call.</summary>
    public string GetString(IfcText text) => Encoding.UTF8.GetString(GetUtf8(text));
    /// <summary>The name of an entity type or measure.</summary>
    public string GetSymbol(uint symbol) => GetString(symbols[symbol]);
}

/// <summary>Every property and quantity set of the selected products as flat rows. Sets, properties and
/// units that products share are in the table once. Values are as authored: nothing is merged or converted.</summary>
public sealed class IfcPropertyTable : IfcTable
{
    private readonly IfcTableProduct[] products;
    private readonly IfcTableAssignment[] assignments;
    private readonly IfcTableSet[] sets;
    private readonly uint[] members;
    private readonly IfcTableProperty[] properties;
    private readonly IfcTableUnit[] units;

    internal IfcPropertyTable(in PropertyTableView view) : base(view.Data)
    {
        products = Copy<IfcTableProduct>(view.Products, view.ProductCount);
        assignments = Copy<IfcTableAssignment>(view.Assignments, view.AssignmentCount);
        sets = Copy<IfcTableSet>(view.Sets, view.SetCount);
        members = Copy<uint>(view.Members, view.MemberCount);
        properties = Copy<IfcTableProperty>(view.Properties, view.PropertyCount);
        units = Copy<IfcTableUnit>(view.Units, view.UnitCount);
    }

    public ReadOnlySpan<IfcTableProduct> Products => products;
    public ReadOnlySpan<IfcTableAssignment> Assignments => assignments;
    public ReadOnlySpan<IfcTableSet> Sets => sets;
    public ReadOnlySpan<IfcTableProperty> Properties => properties;
    public ReadOnlySpan<IfcTableUnit> Units => units;

    /// <summary>The sets of the product's type, then its own. Where sets or properties share a name, the last one
    /// is the product's value, so an occurrence wins over its type. <see cref="Find"/> applies this rule.</summary>
    public ReadOnlySpan<IfcTableAssignment> AssignmentsOf(in IfcTableProduct product) => Assignments.Slice((int)product.FirstAssignment, (int)product.AssignmentCount);
    /// <summary>The property or quantity with this name in the product's sets with this name, for example
    /// <c>Pset_WallCommon</c> and <c>FireRating</c>. The product's own property wins over that of its type, also
    /// when it has no value. Null when there is none.</summary>
    public IfcTableProperty? Find(in IfcTableProduct product, string set, string property)
    {
        var assigned = AssignmentsOf(product);
        for (var a = assigned.Length - 1; a >= 0; a--)
        {
            ref readonly var candidate = ref sets[assigned[a].Set];
            if (!IsNamed(candidate.Name, set)) continue;
            var held = Members(candidate);
            for (var m = held.Length - 1; m >= 0; m--)
            {
                ref readonly var found = ref properties[held[m]];
                // An unset attribute of a predefined set says nothing, unlike a property without a value.
                if (found.Kind == IfcPropertyKind.Attribute && Values(found)[0].Kind == IfcTableValueKind.Omitted) continue;
                if (IsNamed(found.Name, property)) return found;
            }
        }
        return null;
    }
    /// <summary>Indices into <see cref="Properties"/>.</summary>
    public ReadOnlySpan<uint> Members(in IfcTableSet set) => Members(set.FirstMember, set.MemberCount);
    /// <summary>Indices into <see cref="Properties"/> of a complex property or quantity; at most 32 levels deep.</summary>
    public ReadOnlySpan<uint> Members(in IfcTableProperty property) => Members(property.FirstMember, property.MemberCount);
    private ReadOnlySpan<uint> Members(uint first, uint count) => members.AsSpan((int)first, (int)count);
    /// <summary>The values that <see cref="IfcPropertyKind"/> documents for the property's kind.</summary>
    public ReadOnlySpan<IfcTableValue> Values(in IfcTableProperty property) => AllValues.Slice((int)property.FirstValue, (int)property.ValueCount);

    /// <summary>The range of a set or property name, to compare with <see cref="IfcTableSet.Name"/> and
    /// <see cref="IfcTableProperty.Name"/> instead of decoding them. Null when nothing has that name.</summary>
    public IfcText? FindName(string name)
    {
        foreach (ref readonly var set in Sets) if (IsNamed(set.Name, name)) return set.Name;
        foreach (ref readonly var property in Properties) if (IsNamed(property.Name, name)) return property.Name;
        return null;
    }
}

/// <summary>An attribute by name or by position. The name <c>type</c> is the entity type.</summary>
public readonly record struct IfcColumn
{
    public string? Name { get; }
    public uint Index { get; }
    public IfcColumn(string name) { ArgumentException.ThrowIfNullOrEmpty(name); Name = name; }
    public IfcColumn(int index) => Index = checked((uint)index);
    public static implicit operator IfcColumn(string name) => new(name);
    public static implicit operator IfcColumn(int index) => new(index);
}

/// <summary>Chosen attributes of many entities, column by column.</summary>
public sealed class IfcColumnTable : IfcTable
{
    internal IfcColumnTable(in ColumnTableView view) : base(view.Data)
    {
        (EntityCount, ColumnCount) = (checked((int)view.EntityCount), checked((int)view.ColumnCount));
    }
    public int EntityCount { get; }
    public int ColumnCount { get; }
    /// <summary>One value for each selected entity, in selection order. <see cref="IfcTableValueKind.Missing"/>
    /// where the entity's type has no such attribute.</summary>
    public ReadOnlySpan<IfcTableValue> Column(int column)
    {
        ArgumentOutOfRangeException.ThrowIfNegative(column);
        ArgumentOutOfRangeException.ThrowIfGreaterThanOrEqual(column, ColumnCount);
        return AllValues.Slice(column * EntityCount, EntityCount);
    }
}

[StructLayout(LayoutKind.Sequential)]
internal struct TableData
{
    public nint Values; public ulong ValueCount;
    public nint Symbols; public ulong SymbolCount;
    public nint Text; public ulong TextLength;
    public ulong Skipped;
}
[StructLayout(LayoutKind.Sequential)]
internal struct PropertyTableView
{
    public TableData Data;
    public nint Products; public ulong ProductCount;
    public nint Assignments; public ulong AssignmentCount;
    public nint Sets; public ulong SetCount;
    public nint Members; public ulong MemberCount;
    public nint Properties; public ulong PropertyCount;
    public nint Units; public ulong UnitCount;
}
[StructLayout(LayoutKind.Sequential)]
internal struct ColumnTableView
{
    public TableData Data;
    public ulong EntityCount, ColumnCount;
}
[StructLayout(LayoutKind.Sequential)]
internal unsafe struct NativeColumn
{
    public byte* Name;
    public uint NameLength, Index;
}

internal static unsafe partial class TableNative
{
    [LibraryImport(Native.Library, EntryPoint = "slopifc_property_table_create")] internal static partial uint Properties(ModelHandle model, ulong* ids, ulong count, uint all, uint includeType, nint token, out nint table);
    [LibraryImport(Native.Library, EntryPoint = "slopifc_property_table_close")] internal static partial void PropertiesClose(nint table);
    [LibraryImport(Native.Library, EntryPoint = "slopifc_column_table_create")] internal static partial uint Columns(ModelHandle model, ulong* ids, ulong count, NativeColumn* columns, ulong columnCount, nint token, out nint table);
    [LibraryImport(Native.Library, EntryPoint = "slopifc_column_table_close")] internal static partial void ColumnsClose(nint table);
    [LibraryImport(Native.Library, EntryPoint = "slopifc_native_edit_property_table")] internal static partial uint EditProperties(EditModelHandle model, ulong* ids, ulong count, uint all, uint includeType, nint token, out nint table, out nint error);
    [LibraryImport(Native.Library, EntryPoint = "slopifc_native_edit_column_table")] internal static partial uint EditColumns(EditModelHandle model, ulong* ids, ulong count, NativeColumn* columns, ulong columnCount, nint token, out nint table, out nint error);

    /// <summary>Copies a finished native table and frees it, so no managed object depends on native memory.</summary>
    internal static IfcPropertyTable TakeProperties(nint table)
    {
        try { return new(*(PropertyTableView*)table); }
        finally { PropertiesClose(table); }
    }
    internal static IfcColumnTable TakeColumns(nint table)
    {
        try { return new(*(ColumnTableView*)table); }
        finally { ColumnsClose(table); }
    }

    /// <summary>The columns with their names in one buffer. <see cref="Locate"/> then turns the offsets into pointers.</summary>
    internal static NativeColumn[] Pack(ReadOnlySpan<IfcColumn> columns, out byte[] names)
    {
        var rows = new NativeColumn[columns.Length];
        using var text = new MemoryStream();
        for (var i = 0; i < rows.Length; i++)
        {
            var name = Encoding.UTF8.GetBytes(columns[i].Name ?? "");
            rows[i] = new() { Name = (byte*)text.Length, NameLength = (uint)name.Length, Index = columns[i].Index };
            text.Write(name);
        }
        names = text.ToArray();
        return rows;
    }
    internal static void Locate(NativeColumn* rows, int count, byte* names)
    {
        for (var i = 0; i < count; i++) rows[i].Name = names + (nint)rows[i].Name;
    }
}

public sealed partial class IfcModel
{
    /// <summary>The property and quantity sets of every IfcProduct, in file order.</summary>
    public unsafe IfcPropertyTable ReadProperties(bool includeType = true, CancellationToken cancellationToken = default) =>
        ReadProperties(null, 0, 1, includeType, cancellationToken);
    /// <summary>The property and quantity sets of the given entities, in the given order. Type objects can be
    /// selected too. Throws when the file lacks an ID.</summary>
    public unsafe IfcPropertyTable ReadProperties(ReadOnlySpan<ulong> expressIds, bool includeType = true, CancellationToken cancellationToken = default)
    {
        fixed (ulong* ids = expressIds) return ReadProperties(ids, expressIds.Length, 0, includeType, cancellationToken);
    }
    private unsafe IfcPropertyTable ReadProperties(ulong* ids, int count, uint all, bool includeType, CancellationToken cancellationToken)
    {
        cancellationToken.ThrowIfCancellationRequested();
        lock (gate)
        {
            using var lease = new HandleLease(handle);
            CheckOpen();
            using var cancellation = cancellationToken.CanBeCanceled ? new NativeCancellationScope(cancellationToken) : null;
            Native.Check(TableNative.Properties(handle, ids, (ulong)count, all, includeType ? 1u : 0u,
                cancellation?.Handle.DangerousGetHandle() ?? 0, out var table), cancellationToken);
            return TableNative.TakeProperties(table);
        }
    }
    /// <summary>Attributes of many entities in one call. Throws when the file lacks an ID or no type in the
    /// schema has a named attribute.</summary>
    public unsafe IfcColumnTable ReadColumns(ReadOnlySpan<ulong> expressIds, ReadOnlySpan<IfcColumn> columns, CancellationToken cancellationToken = default)
    {
        cancellationToken.ThrowIfCancellationRequested();
        lock (gate)
        {
            using var lease = new HandleLease(handle);
            CheckOpen();
            using var cancellation = cancellationToken.CanBeCanceled ? new NativeCancellationScope(cancellationToken) : null;
            fixed (ulong* ids = expressIds)
            fixed (NativeColumn* rows = TableNative.Pack(columns, out var names))
            fixed (byte* text = names)
            {
                TableNative.Locate(rows, columns.Length, text);
                Native.Check(TableNative.Columns(handle, ids, (ulong)expressIds.Length, rows, (ulong)columns.Length,
                    cancellation?.Handle.DangerousGetHandle() ?? 0, out var table), cancellationToken);
                return TableNative.TakeColumns(table);
            }
        }
    }
}

internal sealed partial class EditReader
{
    public unsafe IfcPropertyTable ReadProperties(ReadOnlySpan<ulong> expressIds, bool all, bool includeType, CancellationToken cancellationToken)
    {
        using var lease = Lease();
        using var cancellation = new EditCancellation(cancellationToken);
        fixed (ulong* ids = expressIds)
        {
            var status = TableNative.EditProperties(handle, ids, (ulong)expressIds.Length, all ? 1u : 0u, includeType ? 1u : 0u,
                cancellation.Pointer, out var table, out var error);
            EditNative.Check(status, error, cancellationToken);
            return TableNative.TakeProperties(table);
        }
    }
    public unsafe IfcColumnTable ReadColumns(ReadOnlySpan<ulong> expressIds, ReadOnlySpan<IfcColumn> columns, CancellationToken cancellationToken)
    {
        using var lease = Lease();
        using var cancellation = new EditCancellation(cancellationToken);
        fixed (ulong* ids = expressIds)
        fixed (NativeColumn* rows = TableNative.Pack(columns, out var names))
        fixed (byte* text = names)
        {
            TableNative.Locate(rows, columns.Length, text);
            var status = TableNative.EditColumns(handle, ids, (ulong)expressIds.Length, rows, (ulong)columns.Length,
                cancellation.Pointer, out var table, out var error);
            EditNative.Check(status, error, cancellationToken);
            return TableNative.TakeColumns(table);
        }
    }
}

public sealed partial class IfcEditModel
{
    /// <summary>The property and quantity sets of every IfcProduct at the current revision.</summary>
    public IfcPropertyTable ReadProperties(bool includeType = true, CancellationToken cancellationToken = default) =>
        reader.ReadProperties(default, true, includeType, cancellationToken);
    /// <summary>The property and quantity sets of the given entities, in the given order.</summary>
    public IfcPropertyTable ReadProperties(ReadOnlySpan<ulong> expressIds, bool includeType = true, CancellationToken cancellationToken = default) =>
        reader.ReadProperties(expressIds, false, includeType, cancellationToken);
    /// <summary>Attributes of many entities in one call.</summary>
    public IfcColumnTable ReadColumns(ReadOnlySpan<ulong> expressIds, ReadOnlySpan<IfcColumn> columns, CancellationToken cancellationToken = default) =>
        reader.ReadColumns(expressIds, columns, cancellationToken);
}

public sealed partial class IfcEditedModel
{
    /// <summary>The property and quantity sets of every IfcProduct at the current revision.</summary>
    public IfcPropertyTable ReadProperties(bool includeType = true, CancellationToken cancellationToken = default) =>
        reader.ReadProperties(default, true, includeType, cancellationToken);
    /// <summary>The property and quantity sets of the given entities, in the given order.</summary>
    public IfcPropertyTable ReadProperties(ReadOnlySpan<ulong> expressIds, bool includeType = true, CancellationToken cancellationToken = default) =>
        reader.ReadProperties(expressIds, false, includeType, cancellationToken);
    /// <summary>Attributes of many entities in one call.</summary>
    public IfcColumnTable ReadColumns(ReadOnlySpan<ulong> expressIds, ReadOnlySpan<IfcColumn> columns, CancellationToken cancellationToken = default) =>
        reader.ReadColumns(expressIds, columns, cancellationToken);
}
