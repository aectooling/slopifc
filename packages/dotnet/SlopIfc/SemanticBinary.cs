using System.Buffers.Binary;
using System.Text;

namespace SlopIfc;

/// <summary>The kind of an authored value in an <see cref="IfcSemanticBatch"/>.</summary>
public enum IfcSemanticValueKind : byte
{
    Omitted, Derived, Integer, Real, String,
    /// <summary>A string the file stores as bytes that are not valid UTF-8; read <see cref="IfcSemanticValue.Bytes"/>.</summary>
    InvalidUtf8String,
    Enumeration, Reference, Binary, List, Typed,
}

/// <summary>An owned semantic batch decoded in place from semantic binary format 1: the data of
/// the semantic JSON v1 batch without a JSON DOM. Each distinct string is decoded once per batch.
/// Views are cheap structs over the batch; status, kind and origin keep their JSON spellings.</summary>
public sealed class IfcSemanticBatch
{
    public const int FormatVersion = 1;
    internal const uint None = uint.MaxValue;
    private const int HeaderSize = 48, ProductSize = 32, AssignmentSize = 32, ProjectUnitsSize = 16,
        NodeSize = 32, ValueSize = 16, AttributeSize = 8, ChildSize = 8;
    internal static readonly string[] Statuses = ["complete", "partial", "missing", "wrong_type", "unsupported", "malformed", "cycle", "depth_limit", "ambiguous"];
    internal static readonly string[] Kinds = ["property_set", "quantity_set", "material"];
    internal static readonly string[] Origins = ["occurrence", "type"];

    private readonly byte[] data;
    private readonly int products, assignments, projectUnits, nodes, values, attributes, children, offsets, bytes;
    private readonly uint assignmentCount, nodeCount, valueCount, attributeCount, childCount, stringCount;
    private readonly string?[] strings;

    /// <summary>Validates the header, section bounds and string table; record indices are checked on access.</summary>
    public IfcSemanticBatch(byte[] data)
    {
        this.data = data ?? throw new ArgumentNullException(nameof(data));
        if (data.Length < HeaderSize || !data.AsSpan(0, 4).SequenceEqual("SLSB"u8) || U32(4) != FormatVersion || U32(44) != 0)
            throw new IfcException("Unsupported semantic binary format.");
        var counts = new uint[9];
        for (var i = 0; i < counts.Length; i++) counts[i] = U32(8 + 4 * i);
        long at = HeaderSize;
        int Section(uint count, int size)
        {
            var start = at;
            at += (long)count * size;
            if (at > data.Length) throw new IfcException("Truncated semantic binary batch.");
            return (int)start;
        }
        if (counts[0] > int.MaxValue || counts[2] > int.MaxValue)
            throw new IfcException("Semantic binary section count exceeds managed limit.");
        ProductCount = (int)counts[0];
        products = Section(counts[0], ProductSize);
        assignments = Section(assignmentCount = counts[1], AssignmentSize);
        ProjectUnitCount = (int)counts[2];
        projectUnits = Section(counts[2], ProjectUnitsSize);
        nodes = Section(nodeCount = counts[3], NodeSize);
        values = Section(valueCount = counts[4], ValueSize);
        attributes = Section(attributeCount = counts[5], AttributeSize);
        children = Section(childCount = counts[6], ChildSize);
        stringCount = counts[7] < uint.MaxValue ? counts[7] : throw new IfcException("Invalid semantic binary string table.");
        offsets = Section(stringCount + 1, 4);
        bytes = Section(counts[8], 1);
        if (at != data.Length) throw new IfcException("Semantic binary batch has trailing bytes.");
        var previous = 0u;
        for (var i = 0; i <= stringCount; i++)
        {
            var offset = U32(offsets + 4 * i);
            if (offset < previous || offset > counts[8] || (i == 0 && offset != 0)) throw new IfcException("Invalid semantic binary string table.");
            previous = offset;
        }
        if (previous != counts[8]) throw new IfcException("Invalid semantic binary string table.");
        strings = new string?[stringCount];
    }

    public int ProductCount { get; }
    public int ProjectUnitCount { get; }
    public IfcSemanticProduct Product(int index) => new(this, Row(products, ProductSize, index, ProductCount));
    public IfcSemanticProjectUnits ProjectUnits(int index) => new(this, Row(projectUnits, ProjectUnitsSize, index, ProjectUnitCount));

    internal uint U32(int offset) => BinaryPrimitives.ReadUInt32LittleEndian(data.AsSpan(offset, 4));
    internal ulong U64(int offset) => BinaryPrimitives.ReadUInt64LittleEndian(data.AsSpan(offset, 8));
    internal byte U8(int offset) => data[offset];

    private static int Row(int section, int size, long index, long count) =>
        index >= 0 && index < count ? section + (int)index * size : throw new IfcException("Semantic binary record index out of range.");
    /// <summary>A contiguous range of <paramref name="count"/> records from <paramref name="first"/>.</summary>
    internal static void Range(uint first, uint count, uint total)
    {
        if ((ulong)first + count > total) throw new IfcException("Semantic binary record range out of range.");
    }
    internal int AssignmentRow(uint index) => Row(assignments, AssignmentSize, index, assignmentCount);
    internal int NodeRow(uint index) => Row(nodes, NodeSize, index, nodeCount);
    internal uint NodeIndex(int row) => (uint)((row - nodes) / NodeSize);
    internal int ValueRow(uint index) => Row(values, ValueSize, index, valueCount);
    internal uint ValueIndex(int row) => (uint)((row - values) / ValueSize);
    internal int AttributeRow(uint index) => Row(attributes, AttributeSize, index, attributeCount);
    internal int ChildRow(uint index) => Row(children, ChildSize, index, childCount);
    internal uint AssignmentTotal => assignmentCount;
    internal uint AttributeTotal => attributeCount;
    internal uint ChildTotal => childCount;
    internal uint ValueTotal => valueCount;

    internal ReadOnlySpan<byte> Raw(uint index)
    {
        if (index >= stringCount) throw new IfcException("Semantic binary string index out of range.");
        var start = U32(offsets + 4 * (int)index);
        return data.AsSpan(bytes + (int)start, (int)(U32(offsets + 4 * (int)index + 4) - start));
    }
    internal string Text(uint index) => strings[index < stringCount ? index : throw new IfcException("Semantic binary string index out of range.")]
        ??= Encoding.UTF8.GetString(Raw(index));

    internal static string Name(string[] names, byte code) =>
        code < names.Length ? names[code] : throw new IfcException("Invalid semantic binary code.");
}

public readonly struct IfcSemanticProduct
{
    private readonly IfcSemanticBatch batch;
    private readonly int row;
    internal IfcSemanticProduct(IfcSemanticBatch batch, int row) { this.batch = batch; this.row = row; }
    public ulong ExpressId => batch.U64(row);
    public string Status => IfcSemanticBatch.Name(IfcSemanticBatch.Statuses, batch.U8(row + 24));
    public string ProjectStatus => IfcSemanticBatch.Name(IfcSemanticBatch.Statuses, batch.U8(row + 25));
    public ulong? ProjectId => batch.U8(row + 26) != 0 ? batch.U64(row + 8) : null;
    public int AssignmentCount
    {
        get
        {
            var count = batch.U32(row + 20);
            IfcSemanticBatch.Range(batch.U32(row + 16), count, batch.AssignmentTotal);
            return (int)count;
        }
    }
    public IfcSemanticAssignment Assignment(int index) =>
        (uint)index < (uint)AssignmentCount ? new(batch, batch.AssignmentRow(batch.U32(row + 16) + (uint)index)) : throw new ArgumentOutOfRangeException(nameof(index));
}

public readonly struct IfcSemanticAssignment
{
    private readonly IfcSemanticBatch batch;
    private readonly int row;
    internal IfcSemanticAssignment(IfcSemanticBatch batch, int row) { this.batch = batch; this.row = row; }
    public string Kind => IfcSemanticBatch.Name(IfcSemanticBatch.Kinds, batch.U8(row + 28));
    public string Origin => IfcSemanticBatch.Name(IfcSemanticBatch.Origins, batch.U8(row + 29));
    public ulong OwnerId => batch.U64(row);
    /// <summary>Null for the type object's direct HasPropertySets attribute.</summary>
    public ulong? RelationshipId => (batch.U8(row + 30) & 1) != 0 ? batch.U64(row + 8) : null;
    /// <summary>The occurrence's IfcRelDefinesByType when the origin is type.</summary>
    public ulong? TypeRelationshipId => (batch.U8(row + 30) & 2) != 0 ? batch.U64(row + 16) : null;
    public IfcSemanticNode Definition => new(batch, batch.NodeRow(batch.U32(row + 24)));
}

public readonly struct IfcSemanticProjectUnits
{
    private readonly IfcSemanticBatch batch;
    private readonly int row;
    internal IfcSemanticProjectUnits(IfcSemanticBatch batch, int row) { this.batch = batch; this.row = row; }
    public ulong ProjectId => batch.U64(row);
    public IfcSemanticNode Assignment => new(batch, batch.NodeRow(batch.U32(row + 8)));
}

/// <summary>An expanded semantic record: its authored attributes in schema order and the
/// semantic records it references, by attribute name.</summary>
public readonly struct IfcSemanticNode
{
    private readonly IfcSemanticBatch batch;
    private readonly int row;
    internal IfcSemanticNode(IfcSemanticBatch batch, int row) { this.batch = batch; this.row = row; }
    public ulong ExpressId => batch.U64(row);
    public string TypeName => batch.Text(batch.U32(row + 8));
    public string Status => IfcSemanticBatch.Name(IfcSemanticBatch.Statuses, batch.U8(row + 28));
    public int AttributeCount => Count(row + 12, batch.AttributeTotal);
    public int ChildCount => Count(row + 20, batch.ChildTotal);
    public string AttributeName(int index) => batch.Text(batch.U32(Attribute(index)));
    /// <summary>Null when the attribute is absent or malformed; authored $ and * are values.</summary>
    public IfcSemanticValue? AttributeValue(int index)
    {
        var value = batch.U32(Attribute(index) + 4);
        return value == IfcSemanticBatch.None ? null : new IfcSemanticValue(batch, batch.ValueRow(value));
    }
    public string ChildAttribute(int index) => batch.Text(batch.U32(ChildRow(index)));
    public IfcSemanticNode Child(int index)
    {
        var target = batch.U32(ChildRow(index) + 4);
        if (target <= batch.NodeIndex(row)) throw new IfcException("Cyclic semantic binary node reference.");
        return new(batch, batch.NodeRow(target));
    }

    private int Count(int at, uint total)
    {
        var count = batch.U32(at + 4);
        IfcSemanticBatch.Range(batch.U32(at), count, total);
        return (int)count;
    }
    private int Attribute(int index) => (uint)index < (uint)AttributeCount
        ? batch.AttributeRow(batch.U32(row + 12) + (uint)index) : throw new ArgumentOutOfRangeException(nameof(index));
    private int ChildRow(int index) => (uint)index < (uint)ChildCount
        ? batch.ChildRow(batch.U32(row + 20) + (uint)index) : throw new ArgumentOutOfRangeException(nameof(index));
}

/// <summary>An authored value. Integer, Real, Text, Bytes, ReferenceId and BitLength apply to their
/// kinds; a list or typed wrapper has <see cref="Count"/> items, and a typed wrapper a <see cref="Name"/>.</summary>
public readonly struct IfcSemanticValue
{
    private readonly IfcSemanticBatch batch;
    private readonly int row;
    internal IfcSemanticValue(IfcSemanticBatch batch, int row)
    {
        this.batch = batch;
        this.row = row;
        if (batch.U8(row + 12) > (byte)IfcSemanticValueKind.Typed) throw new IfcException("Invalid semantic binary value kind.");
    }
    public IfcSemanticValueKind Kind => (IfcSemanticValueKind)batch.U8(row + 12);
    public long Integer => Kind == IfcSemanticValueKind.Integer ? (long)batch.U64(row) : 0;
    public double Real => Kind == IfcSemanticValueKind.Real ? BitConverter.UInt64BitsToDouble(batch.U64(row)) : 0;
    /// <summary>String or enumeration text; empty for every other kind.</summary>
    public string Text => Kind is IfcSemanticValueKind.String or IfcSemanticValueKind.Enumeration ? batch.Text(batch.U32(row + 8)) : string.Empty;
    /// <summary>The raw bytes of an invalid UTF-8 string or a binary value.</summary>
    public ReadOnlySpan<byte> Bytes => Kind is IfcSemanticValueKind.InvalidUtf8String or IfcSemanticValueKind.Binary ? batch.Raw(batch.U32(row + 8)) : default;
    public ulong ReferenceId => Kind == IfcSemanticValueKind.Reference ? batch.U64(row) : 0;
    public ulong BitLength => Kind == IfcSemanticValueKind.Binary ? batch.U64(row) : 0;
    public string Name => Kind == IfcSemanticValueKind.Typed ? batch.Text(batch.U32(row + 8)) : string.Empty;
    public int Count
    {
        get
        {
            if (Kind is not (IfcSemanticValueKind.List or IfcSemanticValueKind.Typed)) return 0;
            var payload = batch.U64(row);
            var first = (uint)payload;
            var count = (uint)(payload >> 32);
            if (count > int.MaxValue) throw new IfcException("Semantic binary value list exceeds managed limit.");
            IfcSemanticBatch.Range(first, count, batch.ValueTotal);
            if (count > 0 && first <= batch.ValueIndex(row)) throw new IfcException("Cyclic semantic binary value reference.");
            return (int)count;
        }
    }
    public IfcSemanticValue Item(int index) => (uint)index < (uint)Count
        ? new(batch, batch.ValueRow((uint)batch.U64(row) + (uint)index)) : throw new ArgumentOutOfRangeException(nameof(index));
}
