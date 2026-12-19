using System.Buffers.Binary;
using System.Globalization;
using System.Runtime.InteropServices;
using System.Text;
using System.Text.Json;
using System.Text.RegularExpressions;
using System.Xml;
using System.Xml.Linq;

namespace SlopIfc;

/// <summary>Limits of one IDS evaluation. The work budget counts evaluator steps, not time.</summary>
public sealed record IfcIdsOptions
{
    /// <summary>Failures kept in the report; the total is always counted.</summary>
    public uint MaxFailures { get; init; } = 10_000;
    /// <summary>Null is unbounded.</summary>
    public ulong? WorkBudget { get; init; }
    public uint MemoryLimitBytes { get; init; } = 64 * 1024 * 1024;
}

/// <summary>One failed requirement of one applicable entity.</summary>
public sealed record IfcIdsFailure(ulong ExpressId, string? GlobalId, string EntityType, int SpecificationIndex,
    string SpecificationId, int FacetIndex, string FacetKind, string Cardinality, string Expected, string? Actual);

/// <summary>The outcome of one specification. <see cref="Status"/> is <c>pass</c>, <c>fail</c>,
/// <c>indeterminate</c> or <c>unsupported_pattern</c>. The IFC version is informational.</summary>
public sealed record IfcIdsSpecification(string Id, string Name, string Status, uint ApplicableCount, uint PassedCount,
    uint FailedCount, uint UnsupportedCount, uint MinOccurs, uint MaxOccurs)
{
    public bool Passed => Status == "pass";
    /// <summary>Entities with a reported failure, in report order. Truncated with the report.</summary>
    public IReadOnlyList<ulong> FailedEntityIds { get; init; } = [];
    /// <summary>One line per reported failure: entity, facet, expected and actual values.</summary>
    public IReadOnlyList<string> FailureReasons { get; init; } = [];
}

/// <summary>An IDS 1.0 report. <see cref="Verdict"/> is <c>pass</c>, <c>fail</c> or <c>indeterminate</c>
/// (a budget, memory limit or cancellation stopped it: see <see cref="Stop"/>).</summary>
public sealed record IfcIdsReport(string Verdict, string? Stop, string Schema, ulong ConsumedWork,
    IReadOnlyList<IfcIdsSpecification> Specifications, IReadOnlyList<IfcIdsFailure> Failures, ulong TotalFailures,
    bool Truncated, string RawJson)
{
    public bool Passed => Verdict == "pass";

    internal static IfcIdsReport Parse(string json)
    {
        using var document = JsonDocument.Parse(json);
        var root = document.RootElement;
        var failures = root.GetProperty("failures").EnumerateArray().Select(f => new IfcIdsFailure(
            ulong.Parse(f.GetProperty("expressId").GetString()!, CultureInfo.InvariantCulture),
            f.GetProperty("globalId").GetString(), f.GetProperty("entityType").GetString()!,
            f.GetProperty("specIndex").GetInt32(), f.GetProperty("specId").GetString()!,
            f.GetProperty("facetIndex").GetInt32(), f.GetProperty("facetKind").GetString()!,
            f.GetProperty("cardinality").GetString()!, f.GetProperty("expected").GetString()!,
            f.GetProperty("actual").GetString())).ToArray();
        var specifications = root.GetProperty("specifications").EnumerateArray().Select((s, index) =>
        {
            var own = failures.Where(f => f.SpecificationIndex == index).ToArray();
            return new IfcIdsSpecification(s.GetProperty("specId").GetString()!, s.GetProperty("name").GetString()!,
                s.GetProperty("status").GetString()!, s.GetProperty("applicableCount").GetUInt32(),
                s.GetProperty("passedCount").GetUInt32(), s.GetProperty("failedCount").GetUInt32(),
                s.GetProperty("unsupportedCount").GetUInt32(), s.GetProperty("minOccurs").GetUInt32(),
                s.GetProperty("maxOccurs").GetUInt32())
            {
                FailedEntityIds = own.Select(f => f.ExpressId).Distinct().ToArray(),
                FailureReasons = own.Select(f => $"#{f.ExpressId.ToString(CultureInfo.InvariantCulture)} {f.EntityType}: " +
                    $"{f.FacetKind} facet {f.FacetIndex} ({f.Cardinality}) expected {f.Expected}, found {f.Actual ?? "nothing"}").ToArray(),
            };
        }).ToArray();
        return new(root.GetProperty("verdict").GetString()!, root.GetProperty("stop").GetString(),
            root.GetProperty("schema").GetString()!, root.GetProperty("consumed_work").GetUInt64(), specifications, failures,
            root.GetProperty("totalFailures").GetUInt64(), root.GetProperty("truncated").GetBoolean(), json);
    }
}

/// <summary>An IDS 1.0 document compiled to the shared little-endian IDS1 program the native
/// evaluator runs (the same format Python's <c>compile_ids</c> and the WASM binding produce).</summary>
public sealed class IfcIdsProgram
{
    private readonly byte[] bytes;
    private IfcIdsProgram(byte[] bytes) => this.bytes = bytes;

    public ReadOnlySpan<byte> Bytes => bytes;

    /// <summary>Compiles IDS XML. Throws <see cref="ArgumentException"/> for invalid or unsupported IDS.</summary>
    public static IfcIdsProgram Compile(string xml)
    {
        ArgumentNullException.ThrowIfNull(xml);
        try { return new(IdsCompiler.Compile(xml)); }
        catch (Exception error) when (error is XmlException or FormatException or OverflowException or InvalidOperationException)
        {
            throw new ArgumentException("Invalid IDS XML: " + error.Message, nameof(xml), error);
        }
    }

    internal unsafe IfcIdsReport Evaluate(EditModelHandle handle, IfcIdsOptions? options, CancellationToken token)
    {
        options ??= new();
        using var lease = handle.Lease();
        using var cancellation = new EditCancellation(token);
        uint status;
        nint result, error;
        fixed (byte* program = bytes)
            status = EditNative.IdsEvaluate(handle, program, (uint)bytes.Length, options.MaxFailures,
                options.WorkBudget ?? ulong.MaxValue, options.MemoryLimitBytes, cancellation.Pointer, out result, out error);
        using var owned = new EditResult(result);
        EditNative.Check(status, error, token);
        return IfcIdsReport.Parse(Encoding.UTF8.GetString(Native.ReadSpan<byte>(owned.View().Bytes)));
    }
}

public sealed partial class IfcEditModel
{
    /// <summary>Evaluates IDS 1.0 against the committed revision.</summary>
    public IfcIdsReport EvaluateIds(string idsXml, IfcIdsOptions? options = null, CancellationToken cancellationToken = default) =>
        EvaluateIds(IfcIdsProgram.Compile(idsXml), options, cancellationToken);
    /// <inheritdoc cref="EvaluateIds(string, IfcIdsOptions?, CancellationToken)"/>
    public IfcIdsReport EvaluateIds(IfcIdsProgram program, IfcIdsOptions? options = null, CancellationToken cancellationToken = default)
    {
        ArgumentNullException.ThrowIfNull(program);
        return program.Evaluate(handle, options, cancellationToken);
    }
}

public sealed partial class IfcEditedModel
{
    /// <summary>Evaluates IDS 1.0 against this edited model.</summary>
    public IfcIdsReport EvaluateIds(string idsXml, IfcIdsOptions? options = null, CancellationToken cancellationToken = default) =>
        EvaluateIds(IfcIdsProgram.Compile(idsXml), options, cancellationToken);
    /// <inheritdoc cref="EvaluateIds(string, IfcIdsOptions?, CancellationToken)"/>
    public IfcIdsReport EvaluateIds(IfcIdsProgram program, IfcIdsOptions? options = null, CancellationToken cancellationToken = default)
    {
        ArgumentNullException.ThrowIfNull(program);
        ObjectDisposedException.ThrowIf(IsDisposed, this);
        return program.Evaluate(handle, options, cancellationToken);
    }
}

public sealed partial class IfcEditBase
{
    /// <summary>Evaluates IDS 1.0 against the unedited base, through a pristine overlay that shares its store.</summary>
    public IfcIdsReport EvaluateIds(string idsXml, IfcIdsOptions? options = null, CancellationToken cancellationToken = default) =>
        EvaluateIds(IfcIdsProgram.Compile(idsXml), options, cancellationToken);
    /// <inheritdoc cref="EvaluateIds(string, IfcIdsOptions?, CancellationToken)"/>
    public IfcIdsReport EvaluateIds(IfcIdsProgram program, IfcIdsOptions? options = null, CancellationToken cancellationToken = default)
    {
        ArgumentNullException.ThrowIfNull(program);
        using var pristine = Apply(IfcEditList.Empty, cancellationToken: cancellationToken);
        return pristine.EvaluateIds(program, options, cancellationToken);
    }
}

internal static unsafe partial class EditNative
{
    [LibraryImport(Library, EntryPoint = "slopifc_native_ids_evaluate")]
    internal static partial uint IdsEvaluate(EditModelHandle model, byte* program, uint length, uint maxFailures,
        ulong workBudget, uint memoryLimit, nint cancellation, out nint result, out nint error);
}

/// <summary>A line-for-line port of <c>packages/python/src/slopifc/ids.py</c>; keep the two in step.</summary>
internal static partial class IdsCompiler
{
    private const string IdsNamespace = "http://standards.buildingsmart.org/IDS";
    private const string XsNamespace = "http://www.w3.org/2001/XMLSchema";
    private static readonly string[] Kinds = ["entity", "attribute", "property", "material", "classification", "partOf"];
    private static readonly string[] Relations = ["", "IFCRELAGGREGATES", "IFCRELNESTS", "IFCRELASSIGNSTOGROUP",
        "IFCRELCONTAINEDINSPATIALSTRUCTURE", "IFCRELVOIDSELEMENT", "IFCRELFILLSELEMENT"];
    private static readonly string[][] Fields = [["name", "predefinedType"], ["name", "value"], ["propertySet", "baseName", "value"],
        ["value"], ["value", "system"], ["name", "predefinedType"]];
    private static readonly string[] Ops = ["any", "simpleValue", "enumeration", "minInclusive", "maxInclusive",
        "minExclusive", "maxExclusive", "length", "minLength", "maxLength"];
    private static readonly Dictionary<string, uint> Versions = new() { ["IFC2X3"] = 1, ["IFC4"] = 2, ["IFC4X3_ADD2"] = 4 };

    [GeneratedRegex("<!DOCTYPE|<!ENTITY", RegexOptions.IgnoreCase)] private static partial Regex Forbidden();
    [GeneratedRegex(@"^(\.\*)?([A-Za-z0-9 _-]+)(\.\*)?\z")] private static partial Regex FastPattern();
    [GeneratedRegex(@"\A[+-]?[0-9]+\z")] private static partial Regex IntegerLiteral();

    private static Exception Invalid(string message) => new FormatException(message);

    internal static byte[] Compile(string xml)
    {
        if (xml.Length > 8 * 1024 * 1024 || Forbidden().IsMatch(xml)) throw Invalid("invalid IDS XML");
        var settings = new XmlReaderSettings { DtdProcessing = DtdProcessing.Prohibit, XmlResolver = null };
        XElement root;
        using (var text = new StringReader(xml))
        using (var reader = XmlReader.Create(text, settings))
            root = XDocument.Load(reader, LoadOptions.PreserveWhitespace).Root ?? throw Invalid("expected IDS");
        var ns = root.Name.NamespaceName;
        if (ns.Length != 0 && ns != IdsNamespace) throw Invalid("unexpected IDS namespace");
        foreach (var element in root.DescendantsAndSelf())
            if (element.Name.NamespaceName != ns && element.Name.NamespaceName != XsNamespace) throw Invalid("unexpected element namespace");
        if (root.Name.LocalName != "ids") throw Invalid("expected IDS");

        var pool = new List<byte>();
        var strings = new Dictionary<string, uint>(StringComparer.Ordinal);
        var matchers = new List<uint[]> { new uint[] { 0, 0, 0, 0 } };
        var states = new List<uint[]>();
        var facets = new List<uint[]>();
        var specs = new List<uint[]>();

        uint Intern(string s)
        {
            if (!strings.TryGetValue(s, out var offset))
            {
                offset = (uint)pool.Count;
                strings[s] = offset;
                var encoded = Encoding.UTF8.GetBytes(s);
                Span<byte> length = stackalloc byte[4];
                BinaryPrimitives.WriteUInt32LittleEndian(length, (uint)encoded.Length);
                pool.AddRange(length.ToArray());
                pool.AddRange(encoded);
            }
            return offset;
        }
        Intern("");

        static XElement? Find(XElement? parent, string name) => parent?.Elements().FirstOrDefault(e => e.Name.LocalName == name);
        static string Tag(XElement element) => element.Name.LocalName;

        uint Matcher(XElement? element, bool integerValue)
        {
            if (element is null) return 0;
            if (matchers.Count >= 65536) throw Invalid("too many IDS matchers");
            var children = element.Elements().ToArray();
            if (children.Length != 1) throw Invalid("invalid IDS matcher");
            var node = children[0];
            var start = (uint)matchers.Count;
            var clauses = node.Elements().ToArray();
            if (Tag(node) == "simpleValue" && clauses.Length == 0)
            {
                if (integerValue && !IntegerLiteral().IsMatch(node.Value)) throw Invalid("invalid IDS integer literal");
                matchers.Add([1, Intern(node.Value), 0, 0]);
            }
            else if (Tag(node) == "restriction" && clauses.Length != 0)
            {
                if (matchers.Count + clauses.Length > 65536) throw Invalid("too many IDS matchers");
                // A stable sort: enumerations first, others in document order.
                foreach (var clause in clauses.OrderBy(c => Tag(c) != "enumeration"))
                {
                    var value = clause.Attribute("value")?.Value ?? throw Invalid("missing restriction value");
                    if (integerValue && Tag(clause) == "enumeration" && !IntegerLiteral().IsMatch(value))
                        throw Invalid("invalid IDS integer literal");
                    uint op, arg, count = 0;
                    if (Tag(clause) == "pattern")
                    {
                        var fast = FastPattern().Match(value);
                        var prefix = fast.Success && fast.Groups[1].Success;
                        var suffix = fast.Success && fast.Groups[3].Success;
                        if (prefix || suffix)
                        {
                            op = prefix ? (suffix ? 12u : 11u) : 10u;
                            arg = Intern(fast.Groups[2].Value);
                        }
                        else if (Pattern(value) is { Count: > 0 } code)
                        {
                            (op, arg, count) = (13, (uint)states.Count, (uint)code.Count);
                            if ((long)(states.Count + code.Count) * 16 > 8 * 1024 * 1024) throw Invalid("IDS program exceeds size limit");
                            states.AddRange(code);
                        }
                        else (op, arg) = (14, Intern(value));
                    }
                    else
                    {
                        var index = Array.IndexOf(Ops, Tag(clause));
                        if (index < 2) throw Invalid("invalid restriction");
                        (op, arg) = ((uint)index, Intern(value));
                    }
                    matchers.Add([op, arg, count, 1]);
                }
                matchers[^1][3] = 0;
            }
            else throw Invalid("invalid IDS matcher");
            return start;
        }

        (uint Start, uint Count) Group(XElement? container)
        {
            var start = (uint)facets.Count;
            foreach (var facet in container?.Elements() ?? [])
            {
                if (facets.Count >= 8192) throw Invalid("too many IDS facets");
                var kind = Array.IndexOf(Kinds, Tag(facet));
                if (kind < 0) throw Invalid("unknown IDS facet");
                var card = Array.IndexOf(["required", "optional", "prohibited"], facet.Attribute("cardinality")?.Value ?? "required");
                if (card < 0) throw Invalid("invalid IDS cardinality");
                var source = kind == 5 ? Find(facet, "entity") : facet;
                string[] required = kind is 0 or 1 or 5 ? ["name"] : kind == 2 ? ["propertySet", "baseName"] : [];
                if (source is null || required.Any(key => Find(source, key) is null)) throw Invalid("missing facet parameter");
                var parameters = source.Elements().Select(Tag).ToArray();
                if (parameters.Any(tag => !Fields[kind].Contains(tag)) || parameters.Distinct().Count() != parameters.Length)
                    throw Invalid("unexpected facet parameter");
                var integerValue = kind == 2 && facet.Attribute("dataType")?.Value.ToUpperInvariant()
                    is "INTEGER" or "IFCINTEGER" or "IFCPOSITIVEINTEGER";
                var args = Fields[kind].Select(field => Matcher(Find(source, field), integerValue && field == "value")).ToArray();
                uint extra;
                if (kind == 5)
                {
                    var relation = Array.IndexOf(Relations, facet.Attribute("relation")?.Value ?? "");
                    if (relation < 0) throw Invalid("unknown IDS relation");
                    extra = (uint)relation;
                }
                else extra = Intern(facet.Attribute("dataType")?.Value ?? "");
                var row = new uint[6];
                row[0] = (uint)kind; row[1] = (uint)card;
                args.CopyTo(row, 2);
                row[5] = extra;
                facets.Add(row);
            }
            return (start, (uint)facets.Count - start);
        }

        var specifications = root.Elements().Where(e => Tag(e) == "specifications")
            .SelectMany(e => e.Elements()).Where(e => Tag(e) == "specification");
        foreach (var spec in specifications)
        {
            if (specs.Count >= 64) throw Invalid("too many IDS specifications");
            var applicability = Find(spec, "applicability") ?? throw Invalid("missing applicability");
            uint mask = 0;
            var versions = spec.Attribute("ifcVersion")?.Value ?? throw Invalid("missing ifcVersion");
            foreach (var version in versions.Split((char[]?)null, StringSplitOptions.RemoveEmptyEntries))
                mask |= Versions.TryGetValue(version, out var bit) ? bit : throw Invalid("unknown IFC version " + version);
            var name = spec.Attribute("name")?.Value ?? throw Invalid("missing specification name");
            var minOccurs = long.Parse(applicability.Attribute("minOccurs")?.Value ?? "1", CultureInfo.InvariantCulture);
            var maximum = applicability.Attribute("maxOccurs")?.Value ?? "unbounded";
            var maxOccurs = maximum == "unbounded" ? 0xFFFFFFFFL : long.Parse(maximum, CultureInfo.InvariantCulture);
            if (!(0 <= minOccurs && minOccurs <= maxOccurs && maxOccurs <= 0xFFFFFFFFL)) throw Invalid("invalid IDS occurrence bounds");
            var id = Intern(spec.Attribute("identifier")?.Value ?? name);
            var label = Intern(name);
            var app = Group(applicability);
            var requirements = Group(Find(spec, "requirements"));
            specs.Add([id, label, mask, (uint)minOccurs, (uint)maxOccurs, app.Start, app.Count, requirements.Start, requirements.Count]);
        }
        if (specs.Count is 0 or > 64 || facets.Count > 8192 || matchers.Count > 65536) throw Invalid("IDS table limits exceeded");

        using var output = new MemoryStream();
        using (var writer = new BinaryWriter(output, Encoding.UTF8, leaveOpen: true))
        {
            writer.Write("IDS1"u8);
            foreach (var value in new[] { 1u, (uint)pool.Count, (uint)matchers.Count, (uint)states.Count, (uint)facets.Count, (uint)specs.Count })
                writer.Write(value);
            writer.Write(pool.ToArray());
            foreach (var table in new[] { matchers, states, facets, specs })
                foreach (var row in table)
                    foreach (var value in row) writer.Write(value);
        }
        if (output.Length > 8 * 1024 * 1024) throw Invalid("IDS program exceeds size limit");
        return output.ToArray();
    }

    private sealed class PatternError : Exception;

    private abstract record Node;
    private sealed record ClassNode(uint Code) : Node;
    private sealed record DotNode : Node;
    private sealed record RangesNode(List<(int Lo, int Hi)> Ranges) : Node;
    private sealed record RepeatNode(Node Item, int Low, int? High) : Node;
    private sealed record SeqNode(List<Node> Items) : Node;
    private sealed record AltNode(List<Node> Branches) : Node;

    /// <summary>Compiles sequence, choice, repetition and Unicode scalar ranges, or returns null.</summary>
    private static List<uint[]>? Pattern(string text)
    {
        var pattern = new List<int>();
        foreach (var rune in text.EnumerateRunes()) pattern.Add(rune.Value);
        if (pattern.Count > 4096) return null;
        var pos = 0;
        var states = new List<uint[]> { new uint[] { 4, 0, 0, 0 }, new uint[] { 0, 0, 0, 0 } };

        int At(int index) => index >= 0 && index < pattern.Count ? pattern[index] : throw new PatternError();
        int? Peek(int index) => index < pattern.Count ? pattern[index] : null;
        int Take() => At(pos++);

        List<(int, int)> Char()
        {
            var c = Take();
            if (c == '\\')
            {
                c = Take();
                if (c is 'p' or 'P')
                {
                    var negated = c == 'P';
                    if (Take() != '{') throw new PatternError();
                    var end = pattern.IndexOf('}', pos);
                    if (end < 0) throw new PatternError();
                    var block = string.Concat(pattern.GetRange(pos, end - pos).Select(char.ConvertFromUtf32));
                    pos = end + 1;
                    if (block == "IsBasicLatin") return negated ? [(128, 0x10FFFF)] : [(0, 127)];
                    if (block == "IsLatin-1Supplement") return negated ? [(0, 127), (256, 0x10FFFF)] : [(128, 255)];
                    throw new PatternError();
                }
                if (c == 'S') return [(0, 8), (11, 12), (14, 31), (33, 0x10FFFF)];
                if (c == 's') return [(9, 10), (13, 13), (32, 32)];
                if (c is 'n' or 'r' or 't') c = c == 'n' ? '\n' : c == 'r' ? '\r' : '\t';
                else if (c > 0xFFFF || !@"\/|.-?*+{}()[]^$".Contains((char)c)) throw new PatternError();
            }
            return [(c, c)];
        }

        Node Expr(int depth)
        {
            if (depth > 64) throw new PatternError();
            var branches = new List<Node>();
            while (true)
            {
                var nodes = new List<Node>();
                while (pos < pattern.Count && pattern[pos] is not (')' or '|'))
                {
                    Node node;
                    if (pattern[pos] == '(')
                    {
                        pos++;
                        node = Expr(depth + 1);
                        if (Take() != ')') throw new PatternError();
                    }
                    else if (pattern[pos] == '[')
                    {
                        pos++;
                        var negate = At(pos) == '^';
                        if (negate) pos++;
                        var ranges = new List<(int Lo, int Hi)>();
                        while (At(pos) != ']')
                        {
                            if (At(pos) == '[') throw new PatternError();
                            var r = Char();
                            if (At(pos) == '-' && At(pos + 1) != ']')
                            {
                                pos++;
                                if (At(pos) == '[') throw new PatternError();
                                var end = Char();
                                if (r.Count != 1 || end.Count != 1 || end[0].Item1 < r[0].Item1) throw new PatternError();
                                r = [(r[0].Item1, end[0].Item1)];
                            }
                            ranges.AddRange(r);
                        }
                        pos++;
                        if (ranges.Count == 0) throw new PatternError();
                        if (negate)
                        {
                            var inverse = new List<(int, int)>();
                            var lo = 0;
                            foreach (var (a, b) in ranges.OrderBy(x => x.Lo).ThenBy(x => x.Hi))
                            {
                                if (a > lo) inverse.Add((lo, a - 1));
                                lo = Math.Max(lo, b + 1);
                            }
                            if (lo <= 0x10FFFF) inverse.Add((lo, 0x10FFFF));
                            ranges = inverse;
                        }
                        node = new RangesNode(ranges);
                    }
                    else if (pattern[pos] == '\\' && Peek(pos + 1) is 'd' or 'D' or 'w' or 'W')
                    {
                        node = new ClassNode(5 + (uint)"dDwW".IndexOf((char)pattern[pos + 1]));
                        pos += 2;
                    }
                    else if (pattern[pos] == '.')
                    {
                        pos++;
                        node = new DotNode();
                    }
                    else
                    {
                        if (pattern[pos] is '?' or '*' or '+' or '{' or '}' or ']') throw new PatternError();
                        node = new RangesNode(Char());
                    }
                    var q = Peek(pos);
                    if (q is '+' or '?' or '*')
                    {
                        pos++;
                        node = new RepeatNode(node, q == '+' ? 1 : 0, q == '?' ? 1 : null);
                    }
                    else if (q == '{')
                    {
                        var rest = string.Concat(pattern.Skip(pos).Select(char.ConvertFromUtf32));
                        var m = Regex.Match(rest, @"^\{([0-9]+)(?:,([0-9]*))?\}");
                        if (!m.Success) throw new PatternError();
                        if (!int.TryParse(m.Groups[1].Value, NumberStyles.None, CultureInfo.InvariantCulture, out var low)) low = int.MaxValue;
                        int? high = !m.Groups[2].Success ? low
                            : m.Groups[2].Value.Length == 0 ? null
                            : int.TryParse(m.Groups[2].Value, NumberStyles.None, CultureInfo.InvariantCulture, out var h) ? h : int.MaxValue;
                        if (low > 512 || high is { } bound && !(low <= bound && bound <= 512)) throw new PatternError();
                        pos += m.Length;
                        node = new RepeatNode(node, low, high);
                    }
                    nodes.Add(node);
                }
                branches.Add(new SeqNode(nodes));
                if (Peek(pos) != '|') break;
                pos++;
            }
            return new AltNode(branches);
        }

        uint Add(uint op, uint a, uint b, uint c)
        {
            if (states.Count >= 512) throw new PatternError();
            states.Add([op, a, b, c]);
            return (uint)states.Count - 1;
        }

        var steps = 0;
        uint Emit(Node node, uint after)
        {
            if (++steps > 4096) throw new PatternError();
            switch (node)
            {
                case ClassNode c: return Add(c.Code, after, 0, 0);
                case DotNode: return Add(2, after, 0, 0);
                case SeqNode seq:
                    for (var i = seq.Items.Count - 1; i >= 0; i--) after = Emit(seq.Items[i], after);
                    return after;
                case RepeatNode repeat:
                    if (repeat.High is null)
                    {
                        var loop = Add(3, 0, after, 0);
                        states[(int)loop][1] = Emit(repeat.Item, loop);
                        after = loop;
                    }
                    else
                        for (var i = 0; i < repeat.High.Value - repeat.Low; i++)
                        {
                            var item = Emit(repeat.Item, after);
                            after = Add(3, item, after, 0);
                        }
                    for (var i = 0; i < repeat.Low; i++) after = Emit(repeat.Item, after);
                    return after;
            }
            var choices = new List<uint>();
            if (node is RangesNode ranges)
                foreach (var (lo, hi) in ranges.Ranges) choices.Add(Add(1, after, (uint)lo, (uint)hi));
            else
                foreach (var branch in ((AltNode)node).Branches) choices.Add(Emit(branch, after));
            var start = choices[0];
            for (var i = 1; i < choices.Count; i++) start = Add(3, start, choices[i], 0);
            return start;
        }

        try
        {
            var ast = Expr(0);
            if (pos != pattern.Count) return null;
            states[0][1] = Emit(ast, 1);
            return states;
        }
        catch (PatternError) { return null; }
    }
}
