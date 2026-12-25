using System.Collections.Immutable;
using System.Globalization;
using System.Text;
using System.Text.Encodings.Web;
using System.Text.Json;

namespace SlopIfc;

public enum IfcEditValueKind { String, Integer, Real64, Boolean, Logical, Enumeration, Omitted, Typed, Derived, Real32, Reference, Binary, List }

/// <summary>An immutable native edit value. Edit-list JSON uses the scalar subset of these values.</summary>
public sealed partial class IfcEditValue : IEquatable<IfcEditValue>
{
    public IfcEditValueKind Kind { get; }
    /// <summary>The text of a string or enumeration (enumerations are upper-cased natively).</summary>
    public string? TextValue { get; }
    public long IntegerValue { get; }
    /// <summary>The real of a real64. Finite for every value built with <see cref="Real"/>; a parsed
    /// document can hold a non-finite real64, which Apply refuses with ValueKind as the C API does.</summary>
    public double RealValue { get; }
    /// <summary>Boolean value, or the logical value with null meaning UNKNOWN.</summary>
    public bool? BooleanValue { get; }
    /// <summary>The wrapper type of a typed value, such as IFCLABEL.</summary>
    public string? TypeName { get; }
    public IfcEditValue? Inner { get; }

    private IfcEditValue(IfcEditValueKind kind, string? text = null, long integer = 0, double real = 0,
        bool? boolean = null, string? type = null, IfcEditValue? inner = null, ulong reference = 0,
        ulong bitLength = 0, ImmutableArray<byte> binary = default, ImmutableArray<IfcEditValue> items = default)
    {
        Kind = kind; TextValue = text; IntegerValue = integer; RealValue = real; BooleanValue = boolean;
        TypeName = type; Inner = inner; ReferenceId = reference; BitLength = bitLength;
        BinaryBytes = binary.IsDefault ? [] : binary;
        Items = items.IsDefault ? [] : items;
    }

    public static IfcEditValue String(string value) => Text(value);
    public static IfcEditValue Text(string value) => new(IfcEditValueKind.String, value ?? throw new ArgumentNullException(nameof(value)));
    public static IfcEditValue Integer(long value) => new(IfcEditValueKind.Integer, integer: value);
    /// <summary>A finite binary64. NaN and infinities are refused here, as edit components refuse them with value_kind.</summary>
    public static IfcEditValue Real(double value) => double.IsFinite(value)
        ? new(IfcEditValueKind.Real64, real: value)
        : throw new ArgumentOutOfRangeException(nameof(value), "Edit list reals must be finite.");
    /// <summary>A parsed real64 that is not finite. It serializes as "NaN", the native canonical spelling.</summary>
    internal static IfcEditValue NonFinite(double value) => new(IfcEditValueKind.Real64, real: value);
    public static IfcEditValue Boolean(bool value) => new(IfcEditValueKind.Boolean, boolean: value);
    /// <summary>An IFC LOGICAL; null is UNKNOWN.</summary>
    public static IfcEditValue Logical(bool? value) => new(IfcEditValueKind.Logical, boolean: value);
    public static IfcEditValue Enumeration(string value)
    {
        ArgumentException.ThrowIfNullOrEmpty(value);
        return new(IfcEditValueKind.Enumeration, value.Trim('.'));
    }
    /// <summary>An explicitly omitted value ($).</summary>
    public static IfcEditValue Omitted { get; } = new(IfcEditValueKind.Omitted);
    /// <summary>A typed wrapper such as IFCLABEL('x'). The inner value can be an aggregate.</summary>
    public static IfcEditValue Typed(string typeName, IfcEditValue inner)
    {
        ArgumentException.ThrowIfNullOrEmpty(typeName);
        ArgumentNullException.ThrowIfNull(inner);
        if (inner.Kind is IfcEditValueKind.Omitted or IfcEditValueKind.Typed or IfcEditValueKind.Derived)
            throw new ArgumentException("A typed value wraps one STEP value.", nameof(inner));
        return new(IfcEditValueKind.Typed, type: typeName.ToUpperInvariant(), inner: inner);
    }

    internal void Write(Utf8JsonWriter json)
    {
        json.WriteStartObject();
        switch (Kind)
        {
            case IfcEditValueKind.Typed:
                json.WriteString("kind", "typed");
                json.WriteString("type", TypeName);
                json.WritePropertyName("value");
                Inner!.Write(json);
                break;
            case IfcEditValueKind.Omitted:
                json.WriteString("kind", "omitted");
                break;
            default:
                json.WriteString("kind", KindName(Kind));
                json.WritePropertyName("value");
                switch (Kind)
                {
                    case IfcEditValueKind.String: json.WriteStringValue(TextValue); break;
                    case IfcEditValueKind.Enumeration: json.WriteStringValue(TextValue!.ToUpperInvariant()); break;
                    case IfcEditValueKind.Integer: json.WriteStringValue(IntegerValue.ToString(CultureInfo.InvariantCulture)); break;
                    case IfcEditValueKind.Real64: json.WriteStringValue(double.IsFinite(RealValue) ? EcmaScriptNumber.Format(RealValue) : "NaN"); break;
                    case IfcEditValueKind.Boolean: json.WriteBooleanValue(BooleanValue!.Value); break;
                    case IfcEditValueKind.Logical: json.WriteStringValue(BooleanValue switch { true => "true", false => "false", null => "unknown" }); break;
                }
                break;
        }
        json.WriteEndObject();
    }

    internal static IfcEditValue Read(JsonElement value)
    {
        var kind = value.GetProperty("kind").GetString();
        return kind switch
        {
            "typed" => Typed(value.GetProperty("type").GetString()!, Read(value.GetProperty("value"))),
            "omitted" => Omitted,
            "string" => Text(value.GetProperty("value").GetString()!),
            "enumeration" => Enumeration(value.GetProperty("value").GetString()!),
            "integer" => Integer(long.Parse(Scalar(value.GetProperty("value")), NumberStyles.AllowLeadingSign, CultureInfo.InvariantCulture)),
            "real64" => ReadReal(Scalar(value.GetProperty("value"))),
            "boolean" => Boolean(value.GetProperty("value").GetBoolean()),
            "logical" => Logical(value.GetProperty("value").GetString() switch
            {
                "true" => true, "false" => false, "unknown" => null,
                var other => throw new IfcException($"Invalid logical value {other}."),
            }),
            _ => throw new IfcException($"Unsupported edit value kind {kind}."),
        };
    }
    internal static string Scalar(JsonElement value) => value.ValueKind == JsonValueKind.String ? value.GetString()! : value.GetRawText();

    // The native parser accepted the text already. A spelling .NET does not read throws, and
    // IfcEditList.Parse then reads that entry from its native canonical form instead.
    private static IfcEditValue ReadReal(string text)
    {
        if (text == "NaN") return NonFinite(double.NaN);
        var number = double.Parse(text, NumberStyles.AllowLeadingSign | NumberStyles.AllowDecimalPoint | NumberStyles.AllowExponent, CultureInfo.InvariantCulture);
        return double.IsFinite(number) ? Real(number) : NonFinite(number);
    }

    private static string KindName(IfcEditValueKind kind) => kind switch
    {
        IfcEditValueKind.String => "string", IfcEditValueKind.Integer => "integer", IfcEditValueKind.Real64 => "real64",
        IfcEditValueKind.Boolean => "boolean", IfcEditValueKind.Logical => "logical", IfcEditValueKind.Enumeration => "enumeration",
        _ => throw new ArgumentOutOfRangeException(nameof(kind)),
    };

    public bool Equals(IfcEditValue? other) => ReferenceEquals(this, other) || (other is not null && Kind == other.Kind &&
        StringComparer.Ordinal.Equals(TextValue, other.TextValue) && IntegerValue == other.IntegerValue &&
        ReferenceId == other.ReferenceId && BitLength == other.BitLength &&
        BinaryBytes.AsSpan().SequenceEqual(other.BinaryBytes.AsSpan()) && Items.SequenceEqual(other.Items) &&
        RealValue.Equals(other.RealValue) && BooleanValue == other.BooleanValue &&
        StringComparer.Ordinal.Equals(TypeName, other.TypeName) && Equals(Inner, other.Inner));
    public override bool Equals(object? obj) => Equals(obj as IfcEditValue);
    public static bool operator ==(IfcEditValue? left, IfcEditValue? right) => Equals(left, right);
    public static bool operator !=(IfcEditValue? left, IfcEditValue? right) => !Equals(left, right);
    public override int GetHashCode()
    {
        var hash = new HashCode();
        hash.Add(HashCode.Combine(Kind, TextValue, IntegerValue, RealValue, BooleanValue, TypeName, Inner));
        hash.Add(ReferenceId);
        hash.Add(BitLength);
        hash.Add(BinaryBytes.Length);
        foreach (var value in BinaryBytes) hash.Add(value);
        hash.Add(Items.Length);
        foreach (var value in Items) hash.Add(value);
        return hash.ToHashCode();
    }
    public override string ToString() => Kind switch
    {
        IfcEditValueKind.Typed => $"{TypeName}({Inner})",
        IfcEditValueKind.Omitted => "$",
        IfcEditValueKind.String => $"'{TextValue}'",
        IfcEditValueKind.Enumeration => $".{TextValue}.",
        IfcEditValueKind.Integer => IntegerValue.ToString(CultureInfo.InvariantCulture),
        IfcEditValueKind.Real64 => double.IsFinite(RealValue) ? EcmaScriptNumber.Format(RealValue) : "NaN",
        _ => BooleanValue switch { true => ".T.", false => ".F.", null => ".U." },
    };
}

/// <summary>A source-bound local target: an Express ID valid only in the file with this SHA-256.</summary>
public sealed record IfcLocalTarget
{
    public ImmutableArray<byte> SourceDigest { get; }
    public ulong ExpressId { get; }
    public IfcLocalTarget(ReadOnlySpan<byte> sourceDigest, ulong expressId)
    {
        if (sourceDigest.Length != 32) throw new ArgumentException("A source digest is 32 bytes.", nameof(sourceDigest));
        if (expressId == 0) throw new ArgumentOutOfRangeException(nameof(expressId));
        SourceDigest = [.. sourceDigest];
        ExpressId = expressId;
    }
    public bool Equals(IfcLocalTarget? other) => other is not null && ExpressId == other.ExpressId && SourceDigest.SequenceEqual(other.SourceDigest);
    public override int GetHashCode() => HashCode.Combine(ExpressId, SourceDigest.Length == 0 ? 0 : SourceDigest[0]);
}

/// <summary>An edit target: a GlobalId, a source-bound local target, or both (section 3.3).</summary>
public sealed record IfcEditTarget
{
    public string? GlobalId { get; }
    public IfcLocalTarget? Local { get; }
    public IfcEditTarget(string? globalId, IfcLocalTarget? local = null)
    {
        if (string.IsNullOrEmpty(globalId) && local is null) throw new ArgumentException("A target needs a GlobalId or a local target.");
        GlobalId = string.IsNullOrEmpty(globalId) ? null : globalId;
        Local = local;
    }
    public static implicit operator IfcEditTarget(string globalId) => new(globalId);
}

public enum IfcEditOperation { SetAttribute, SetProperty, RemovePropertySet, DeleteElement }
public enum IfcEditScope { OnlyThis, Shared }

/// <summary>One immutable edit of edit list v1.</summary>
public sealed record IfcEdit
{
    public IfcEditOperation Operation { get; init; }
    public required IfcEditTarget Target { get; init; }
    public string? Attribute { get; init; }
    public string? PropertySet { get; init; }
    public string? Property { get; init; }
    public IfcEditValue? Value { get; init; }
    /// <summary>The wrapper for an untyped Set Property value, such as IFCLABEL.</summary>
    public string? ValueType { get; init; }
    public IfcEditScope Scope { get; init; }
    /// <summary>Assert the value only where the cell is missing (absent or $).</summary>
    public bool Fill { get; init; }

    internal void Write(Utf8JsonWriter json)
    {
        json.WriteStartObject();
        if (Operation == IfcEditOperation.SetAttribute) json.WriteString("attribute", Attribute);
        json.WriteBoolean("fill", Fill);
        json.WriteString("op", Operation switch
        {
            IfcEditOperation.SetAttribute => "set_attribute", IfcEditOperation.SetProperty => "set_property",
            IfcEditOperation.RemovePropertySet => "remove_property_set", IfcEditOperation.DeleteElement => "delete_element",
            _ => throw new ArgumentOutOfRangeException(nameof(Operation)),
        });
        if (Operation == IfcEditOperation.SetProperty) json.WriteString("property", Property);
        if (Operation is IfcEditOperation.SetProperty or IfcEditOperation.RemovePropertySet) json.WriteString("pset", PropertySet);
        json.WriteString("scope", Scope == IfcEditScope.Shared ? "shared" : "only_this");
        json.WritePropertyName("target");
        json.WriteStartObject();
        if (Target.GlobalId is { } guid) json.WriteString("guid", guid);
        if (Target.Local is { } local)
        {
            json.WritePropertyName("local");
            json.WriteStartObject();
            json.WriteString("digest", Convert.ToHexString(local.SourceDigest.AsSpan()).ToLowerInvariant());
            json.WriteString("id", local.ExpressId.ToString(CultureInfo.InvariantCulture));
            json.WriteEndObject();
        }
        json.WriteEndObject();
        if (Operation is IfcEditOperation.SetAttribute or IfcEditOperation.SetProperty)
        {
            json.WritePropertyName("value");
            (Value ?? throw new InvalidOperationException("Set edits need a value.")).Write(json);
        }
        if (Operation == IfcEditOperation.SetProperty && ValueType is { } type) json.WriteString("valueType", type.ToUpperInvariant());
        json.WriteEndObject();
    }

    internal static IfcEdit Read(JsonElement entry)
    {
        var target = entry.GetProperty("target");
        IfcLocalTarget? local = null;
        if (target.TryGetProperty("local", out var l))
            local = new(Convert.FromHexString(l.GetProperty("digest").GetString()!),
                ulong.Parse(IfcEditValue.Scalar(l.GetProperty("id")), NumberStyles.AllowLeadingSign, CultureInfo.InvariantCulture));
        string? Text(string name) => entry.TryGetProperty(name, out var v) ? v.GetString() : null;
        return new IfcEdit
        {
            Operation = entry.GetProperty("op").GetString() switch
            {
                "set_attribute" => IfcEditOperation.SetAttribute, "set_property" => IfcEditOperation.SetProperty,
                "remove_property_set" => IfcEditOperation.RemovePropertySet, "delete_element" => IfcEditOperation.DeleteElement,
                var op => throw new IfcException($"Unsupported edit operation {op}."),
            },
            Target = new(target.TryGetProperty("guid", out var g) ? g.GetString() : null, local),
            Attribute = Text("attribute"),
            PropertySet = Text("pset"),
            Property = Text("property"),
            Value = entry.TryGetProperty("value", out var value) ? IfcEditValue.Read(value) : null,
            ValueType = Text("valueType"),
            Scope = Text("scope") == "shared" ? IfcEditScope.Shared : IfcEditScope.OnlyThis,
            Fill = entry.TryGetProperty("fill", out var fill) && fill.GetBoolean(),
        };
    }
}

/// <summary>An immutable edit list v1 layer. Builder methods return a new list; the list holds no
/// handle and belongs to no model, so it can be stored, serialized and applied to any base.</summary>
public sealed class IfcEditList
{
    private readonly ImmutableList<IfcEdit> edits;
    private byte[]? canonical;
    public static IfcEditList Empty { get; } = new(ImmutableList<IfcEdit>.Empty);
    public IfcEditList() : this(ImmutableList<IfcEdit>.Empty) { }
    private IfcEditList(ImmutableList<IfcEdit> edits) => this.edits = edits;
    public IfcEditList(IEnumerable<IfcEdit> edits) : this(ImmutableList.CreateRange(edits ?? throw new ArgumentNullException(nameof(edits)))) { }

    public IReadOnlyList<IfcEdit> Edits => edits;
    public int Count => edits.Count;

    public IfcEditList Add(IfcEdit edit) => new(edits.Add(edit ?? throw new ArgumentNullException(nameof(edit))));
    public IfcEditList AddRange(IEnumerable<IfcEdit> more) => new(edits.AddRange(more));
    public IfcEditList SetAttribute(IfcEditTarget target, string attribute, IfcEditValue value, bool fill = false)
    {
        ArgumentException.ThrowIfNullOrEmpty(attribute);
        return Add(new IfcEdit { Operation = IfcEditOperation.SetAttribute, Target = target, Attribute = attribute, Value = value, Fill = fill });
    }
    public IfcEditList SetProperty(IfcEditTarget target, string propertySet, string property, IfcEditValue value,
        IfcEditScope scope = IfcEditScope.OnlyThis, bool fill = false, string? valueType = null)
    {
        ArgumentException.ThrowIfNullOrEmpty(propertySet);
        ArgumentException.ThrowIfNullOrEmpty(property);
        return Add(new IfcEdit
        {
            Operation = IfcEditOperation.SetProperty, Target = target, PropertySet = propertySet, Property = property,
            Value = value, Scope = scope, Fill = fill, ValueType = valueType,
        });
    }
    /// <summary>Removes the target's own set named <paramref name="propertySet"/> through the core's
    /// removal helper (E9). An absent set is unchanged; a set the target only inherits is refused.</summary>
    public IfcEditList RemovePropertySet(IfcEditTarget target, string propertySet) =>
        Add(new IfcEdit { Operation = IfcEditOperation.RemovePropertySet, Target = target, PropertySet = propertySet });
    /// <summary>Deletes the target product through the core's product removal helper (E9). A delete
    /// another record still needs is refused NotEditable, and the report's detail names the record.</summary>
    public IfcEditList DeleteElement(IfcEditTarget target) =>
        Add(new IfcEdit { Operation = IfcEditOperation.DeleteElement, Target = target });

    /// <summary>A valid edit list v1 document in input order. Use <see cref="ToCanonicalBytes"/> for keys.</summary>
    public byte[] ToJsonBytes()
    {
        var buffer = new System.Buffers.ArrayBufferWriter<byte>(64 + 192 * edits.Count);
        using (var json = new Utf8JsonWriter(buffer, new JsonWriterOptions { Encoder = JavaScriptEncoder.UnsafeRelaxedJsonEscaping }))
        {
            json.WriteStartObject();
            json.WritePropertyName("edits");
            json.WriteStartArray();
            foreach (var edit in edits) edit.Write(json);
            json.WriteEndArray();
            json.WriteString("version", "1");
            json.WriteEndObject();
        }
        return buffer.WrittenSpan.ToArray();
    }
    public string ToJson() => Encoding.UTF8.GetString(ToJsonBytes());

    /// <summary>The native canonical bytes (sorted keys, no whitespace, entries sorted by their bytes):
    /// the request key and the saved form. Lists with the same canonical bytes apply identically.</summary>
    public byte[] ToCanonicalBytes()
    {
        var cached = Volatile.Read(ref canonical);
        if (cached is not null) return (byte[])cached.Clone();
        cached = Canonicalize(ToJsonBytes());
        Volatile.Write(ref canonical, cached);
        return (byte[])cached.Clone();
    }

    /// <summary>Parses an edit list v1 document. The native parser validates it first, so a malformed
    /// document throws <see cref="IfcEditException"/> with code InvalidArgument and the entry index.
    /// <see cref="Edits"/> keeps the document's input order, so report indices of an Apply of the parsed
    /// list name the same entries as an Apply of the document itself. Only the request key
    /// (<see cref="ToCanonicalBytes"/>) is canonical. A real64 that is not finite parses, and Apply
    /// refuses that edit with ValueKind.</summary>
    public static IfcEditList Parse(ReadOnlySpan<byte> utf8Json)
    {
        var bytes = Canonicalize(utf8Json);
        using var document = JsonDocument.Parse(utf8Json.ToArray());
        var entries = document.RootElement.GetProperty("edits");
        var builder = ImmutableList.CreateBuilder<IfcEdit>();
        foreach (var entry in entries.EnumerateArray()) builder.Add(ReadEntry(entry));
        return new(builder.ToImmutable()) { canonical = bytes };
    }

    // Reads one input entry. A spelling the native parser accepts but the managed reader does not
    // (such as a JSON number for a decimal string field, or a real64 spelling .NET does not parse) is
    // read from the native canonical form of that entry alone, which keeps its position.
    private static IfcEdit ReadEntry(JsonElement entry)
    {
        try { return IfcEdit.Read(entry); }
        catch (Exception error) when (error is FormatException or OverflowException or InvalidOperationException or KeyNotFoundException or ArgumentException or IfcException)
        {
            var single = Encoding.UTF8.GetBytes("{\"edits\":[" + entry.GetRawText() + "],\"version\":1}");
            using var canonical = JsonDocument.Parse(Canonicalize(single));
            return IfcEdit.Read(canonical.RootElement.GetProperty("edits")[0]);
        }
    }
    public static IfcEditList Parse(string json) => Parse(Encoding.UTF8.GetBytes(json));

    internal static unsafe byte[] Canonicalize(ReadOnlySpan<byte> utf8Json)
    {
        EditNative.EnsureFeatures();
        fixed (byte* data = utf8Json)
        {
            var status = EditNative.CanonicalEditList(data, (ulong)utf8Json.Length, out var result, out var error);
            using var owned = new EditResult(result);
            EditNative.Check(status, error);
            return owned.Bytes().ToArray();
        }
    }
}

/// <summary>ECMAScript Number.prototype.toString spelling of the shortest round-trip decimal; -0 stays "-0".</summary>
internal static class EcmaScriptNumber
{
    internal static string Format(double number)
    {
        if (!double.IsFinite(number)) throw new ArgumentOutOfRangeException(nameof(number));
        if (number == 0) return double.IsNegative(number) ? "-0" : "0";
        var text = number.ToString("R", CultureInfo.InvariantCulture);
        var negative = text[0] == '-';
        if (negative) text = text[1..];
        var e = text.IndexOfAny(['E', 'e']);
        var mantissa = e < 0 ? text : text[..e];
        var exponent = e < 0 ? 0 : int.Parse(text[(e + 1)..], NumberStyles.AllowLeadingSign, CultureInfo.InvariantCulture);
        var point = mantissa.IndexOf('.');
        var digits = point < 0 ? mantissa : mantissa.Remove(point, 1);
        var n = (point < 0 ? mantissa.Length : point) + exponent;
        var lead = 0;
        while (lead < digits.Length - 1 && digits[lead] == '0') lead++;
        digits = digits[lead..];
        n -= lead;
        digits = digits.TrimEnd('0');
        if (digits.Length == 0) digits = "0";
        var k = digits.Length;
        var output = new StringBuilder(32);
        if (negative) output.Append('-');
        if (k <= n && n <= 21) output.Append(digits).Append('0', n - k);
        else if (0 < n && n <= 21) output.Append(digits, 0, n).Append('.').Append(digits, n, k - n);
        else if (-6 < n && n <= 0) output.Append("0.").Append('0', -n).Append(digits);
        else
        {
            output.Append(digits[0]);
            if (k > 1) output.Append('.').Append(digits, 1, k - 1);
            output.Append('e').Append(n - 1 >= 0 ? '+' : '-').Append(Math.Abs(n - 1).ToString(CultureInfo.InvariantCulture));
        }
        return output.ToString();
    }
}
