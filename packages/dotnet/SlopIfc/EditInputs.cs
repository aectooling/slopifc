using System.Collections.Immutable;
using System.Runtime.InteropServices;
using System.Text;

namespace SlopIfc;

public sealed partial class IfcEditValue
{
    // Keep the same validation and representation as the explicit factories.
    public static implicit operator IfcEditValue(string? value) => value is null ? Omitted : Text(value);
    public static implicit operator IfcEditValue(bool value) => Boolean(value);
    public static implicit operator IfcEditValue(int value) => Integer(value);
    public static implicit operator IfcEditValue(long value) => Integer(value);
    public static implicit operator IfcEditValue(double value) => Real(value);
    public static implicit operator IfcEditValue(double[]? values) => values is null ? Omitted : List(Array.ConvertAll(values, Real));
    public static implicit operator IfcEditValue(int[]? values) => values is null ? Omitted : List(Array.ConvertAll(values, v => Integer(v)));
    public static implicit operator IfcEditValue(string[]? values) => values is null ? Omitted : List(Array.ConvertAll(values, Text));
    public static implicit operator IfcEditValue(IfcEditValue[]? values) => values is null ? Omitted : List(values);

    public ulong ReferenceId { get; }
    public ulong BitLength { get; }
    public ImmutableArray<byte> BinaryBytes { get; }
    public ImmutableArray<IfcEditValue> Items { get; }

    public static IfcEditValue Derived { get; } = new(IfcEditValueKind.Derived);

    public static IfcEditValue Real32(float value) => float.IsFinite(value)
        ? new(IfcEditValueKind.Real32, real: value)
        : throw new ArgumentOutOfRangeException(nameof(value), "Edit reals must be finite.");

    public static IfcEditValue Reference(ulong expressId) => expressId != 0
        ? new(IfcEditValueKind.Reference, reference: expressId)
        : throw new ArgumentOutOfRangeException(nameof(expressId));

    public static IfcEditValue Binary(ReadOnlySpan<byte> bytes, ulong bitLength)
    {
        if (bitLength / 8 + (bitLength % 8 == 0 ? 0UL : 1UL) != (ulong)bytes.Length)
            throw new ArgumentException("Binary data length must match its bit length.", nameof(bitLength));
        return new(IfcEditValueKind.Binary, bitLength: bitLength, binary: ImmutableArray.Create(bytes));
    }

    public static IfcEditValue List(ReadOnlySpan<IfcEditValue> values)
    {
        foreach (var item in values) ArgumentNullException.ThrowIfNull(item, nameof(values));
        return new(IfcEditValueKind.List, items: ImmutableArray.Create(values));
    }

    internal byte[] Encode()
    {
        using var output = new MemoryStream();
        using var writer = new BinaryWriter(output);
        WriteWire(writer, 0);
        return output.ToArray();
    }

    internal static byte[] EncodeAttributes(IReadOnlyList<IfcEditValue?> values)
    {
        using var output = new MemoryStream();
        using var writer = new BinaryWriter(output);
        writer.Write((uint)values.Count);
        foreach (var value in values) (value ?? Omitted).WriteWire(writer, 0);
        return output.ToArray();
    }

    // Stream the outer list so temporary row values do not accumulate across the batch.
    internal static byte[] EncodeProducts(IfcProductColumns columns, int count)
    {
        using var output = new MemoryStream(checked(5 + 13 * count));
        using var writer = new BinaryWriter(output);
        WriteListHeader(writer, count);
        for (int i = 0; i < count; i++)
        {
            WriteListHeader(writer, 8);
            WriteString(writer, columns.TypeNames?[i]);
            WriteString(writer, columns.Tags?[i]);
            WriteString(writer, columns.ObjectTypes?[i]);
            (columns.PredefinedTypes?[i] is { } label ? Enumeration(label.ToUpperInvariant()) : Omitted).WriteWire(writer, 2);
            WriteString(writer, columns.LongNames?[i]);
            (columns.OverallHeights?[i] is { } height ? Real(height) : Omitted).WriteWire(writer, 2);
            (columns.OverallWidths?[i] is { } width ? Real(width) : Omitted).WriteWire(writer, 2);
            if (columns.ExtraRepresentations?[i] is { Count: > 0 } extra)
            {
                WriteListHeader(writer, extra.Count);
                foreach (var id in extra) Reference(id).WriteWire(writer, 3);
            }
            else Omitted.WriteWire(writer, 2);
        }
        return output.ToArray();
    }

    private static void WriteListHeader(BinaryWriter writer, int count)
    {
        writer.Write((byte)12);
        writer.Write((uint)count);
    }

    private static void WriteText(BinaryWriter writer, string value)
    {
        int length = Encoding.UTF8.GetByteCount(value);
        writer.Write((uint)length);
        Span<byte> bytes = length <= 256 ? stackalloc byte[length] : new byte[length];
        Encoding.UTF8.GetBytes(value, bytes);
        writer.Write(bytes);
    }

    private static void WriteString(BinaryWriter writer, string? value)
    {
        if (value is null) writer.Write((byte)0);
        else
        {
            writer.Write((byte)7);
            WriteText(writer, value);
        }
    }

    private void WriteWire(BinaryWriter writer, int depth)
    {
        if (depth > 64) throw new ArgumentException("Edit value nesting is too deep.");
        switch (Kind)
        {
            case IfcEditValueKind.Omitted: writer.Write((byte)0); break;
            case IfcEditValueKind.Derived: writer.Write((byte)1); break;
            case IfcEditValueKind.Integer: writer.Write((byte)2); writer.Write(IntegerValue); break;
            case IfcEditValueKind.Real32: writer.Write((byte)3); writer.Write((float)RealValue); break;
            case IfcEditValueKind.Real64: writer.Write((byte)4); writer.Write(RealValue); break;
            case IfcEditValueKind.Boolean: writer.Write((byte)5); writer.Write(BooleanValue!.Value); break;
            case IfcEditValueKind.Logical:
                writer.Write((byte)6);
                writer.Write(BooleanValue switch { false => (byte)0, true => (byte)1, _ => (byte)2 });
                break;
            case IfcEditValueKind.String: WriteString(writer, TextValue!); break;
            case IfcEditValueKind.Binary:
                writer.Write((byte)8); writer.Write(BitLength); writer.Write(BinaryBytes.AsSpan()); break;
            case IfcEditValueKind.Enumeration: writer.Write((byte)9); WriteText(writer, TextValue!); break;
            case IfcEditValueKind.Reference: writer.Write((byte)10); writer.Write(ReferenceId); break;
            case IfcEditValueKind.Typed:
                writer.Write((byte)11); WriteText(writer, TypeName!); Inner!.WriteWire(writer, depth + 1); break;
            case IfcEditValueKind.List:
                WriteListHeader(writer, Items.Length);
                foreach (var item in Items) item.WriteWire(writer, depth + 1);
                break;
            default: throw new ArgumentOutOfRangeException(nameof(Kind));
        }
    }
}

/// <summary>Pins nested arrays referenced by a native input descriptor for a single synchronous call.</summary>
internal sealed class EditInputs : IDisposable
{
    private readonly List<GCHandle> pins = [];

    internal NativeSpan Pin<T>(T[]? values) where T : unmanaged
    {
        if (values is null || values.Length == 0) return default;
        var pin = GCHandle.Alloc(values, GCHandleType.Pinned);
        try { pins.Add(pin); }
        catch { pin.Free(); throw; }
        return new() { Pointer = pin.AddrOfPinnedObject(), Length = (ulong)values.Length };
    }

    // The ABI accepts a null pointer for zero-length spans. Where a field
    // distinguishes an empty string from absence, the request's flags carry presence.
    internal NativeSpan Text(string? value) => value is null ? default : Pin(Encoding.UTF8.GetBytes(value));
    internal NativeSpan Value(IfcEditValue value) => Pin(value.Encode());

    public void Dispose()
    {
        foreach (var pin in pins) pin.Free();
        pins.Clear();
    }

    internal EditAttributeInput[] Attributes(ReadOnlySpan<IfcAttributeEdit> edits)
    {
        var rows = new EditAttributeInput[edits.Length];
        for (var i = 0; i < rows.Length; i++)
        {
            var edit = edits[i];
            rows[i] = new()
            {
                Header = EditHeader.For<EditAttributeInput>(), Id = edit.ExpressId, Index = edit.AttributeIndex,
                WireVersion = 1, Value = Value(edit.Value),
            };
        }
        return rows;
    }
}
