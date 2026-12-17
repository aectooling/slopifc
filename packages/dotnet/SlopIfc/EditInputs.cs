using System.Collections.Immutable;
using System.Runtime.InteropServices;
using System.Text;

namespace SlopIfc;

public sealed partial class IfcEditValue
{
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

    public static IfcEditValue List(ReadOnlySpan<IfcEditValue> values) =>
        new(IfcEditValueKind.List, items: ImmutableArray.Create(values));

    internal byte[] Encode()
    {
        using var output = new MemoryStream();
        using var writer = new BinaryWriter(output);
        WriteWire(writer, 0);
        return output.ToArray();
    }

    internal static byte[] EncodeAttributes(IReadOnlyList<IfcEditValue> values)
    {
        using var output = new MemoryStream();
        using var writer = new BinaryWriter(output);
        writer.Write((uint)values.Count);
        foreach (var value in values) value.WriteWire(writer, 0);
        return output.ToArray();
    }

    private void WriteWire(BinaryWriter writer, int depth)
    {
        if (depth > 64) throw new ArgumentException("Edit value nesting is too deep.");
        void Text(string value)
        {
            var bytes = Encoding.UTF8.GetBytes(value);
            writer.Write((uint)bytes.Length);
            writer.Write(bytes);
        }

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
            case IfcEditValueKind.String: writer.Write((byte)7); Text(TextValue!); break;
            case IfcEditValueKind.Binary:
                writer.Write((byte)8); writer.Write(BitLength); writer.Write(BinaryBytes.AsSpan()); break;
            case IfcEditValueKind.Enumeration: writer.Write((byte)9); Text(TextValue!); break;
            case IfcEditValueKind.Reference: writer.Write((byte)10); writer.Write(ReferenceId); break;
            case IfcEditValueKind.Typed:
                writer.Write((byte)11); Text(TypeName!); Inner!.WriteWire(writer, depth + 1); break;
            case IfcEditValueKind.List:
                writer.Write((byte)12);
                writer.Write((uint)Items.Length);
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
