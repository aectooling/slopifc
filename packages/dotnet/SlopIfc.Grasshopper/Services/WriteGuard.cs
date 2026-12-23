using Grasshopper.Kernel;

namespace SlopIfc.Grasshopper.Services;

/// <summary>What the source guard needs to know about a destination key. The real implementation
/// wraps #379's <c>path_identity</c>; host tests inject a weak key, because #379's provider-fault
/// fixture exists only in native test builds and the shipped library always reports the real
/// provider (E5 review decision 1).</summary>
internal interface IDestinationFacts
{
    IfcDestinationKey Key { get; }
    IfcIdentityStrength Strength { get; }
    bool Exists { get; }
    string ResolvedPath { get; }
    /// <summary>The existing entry's volume serial number and file ID, or null.</summary>
    byte[]? EntryIdentity { get; }
    /// <summary>Native <c>Destination.sameKey</c> semantics (see <see cref="IfcDestinationKey.SameKey"/>).</summary>
    bool SameKey(IDestinationFacts other);
}

internal sealed class DestinationFacts(IfcDestinationKey key) : IDestinationFacts
{
    public IfcDestinationKey Key => key;
    public IfcIdentityStrength Strength => key.Strength;
    public bool Exists => key.Exists;
    public string ResolvedPath => key.ResolvedPath;
    public byte[]? EntryIdentity => entryIdentity ??= key.EntryIdentity ?? HandleIdentity();
    private byte[]? entryIdentity;
    public bool SameKey(IDestinationFacts other) => other.Strength == Strength && key.SameKey(other.Key);

    /// <summary>A weak key carries no file ID, but an SMB server still reports its own
    /// <c>FILE_ID_INFO</c> through a handle, and the same for every spelling of one file (another
    /// host name, an IP address, the local path). So an existing weak destination is matched to the
    /// file an Open IFC read by that ID (E5 review round 5). Null when the destination cannot be
    /// opened for reading or the provider reports no ID; the write is then unguarded and says so.</summary>
    private byte[]? HandleIdentity()
    {
        if (!key.Exists || key.Strength == IfcIdentityStrength.FileId) return null;
        try
        {
            using var handle = File.OpenHandle(key.ResolvedPath, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete);
            return FileHandleIdentity.Of(handle);
        }
        catch (Exception problem) when (problem is IOException or UnauthorizedAccessException or ArgumentException or NotSupportedException) { return null; }
    }
}

/// <summary>One opened model: the destination key of the file Open IFC read (null when it could not
/// be identified from the read handle), that handle's file ID, the typed and final paths it was
/// opened by, and the SHA-256 of the bytes it holds.</summary>
/// <remarks>A <paramref name="Virtual"/> model was created in memory: it has no key because no file backs
/// it, so it is the source of no destination rather than a potential source of every one.</remarks>
internal sealed record OpenedSource(IDestinationFacts? Key, byte[]? FileId, IReadOnlyList<string> Paths, string? Digest, bool Virtual = false)
{
    internal static OpenedSource Of(ModelSession session) => new(session.SourceKey is { } key ? WriteGuard.Facts(key) : null,
        session.SourceFileIdentity, session.SourcePaths, session.SourceDigest, session.IsVirtual);
}

/// <summary>The press's decision for one destination (section 4, Destinations that are source files).</summary>
internal sealed record WriteDecision(IfcExportOptions? Options, string? Refusal, string? RefusalDetail, IReadOnlyList<string> Notes, bool InPlace)
{
    internal static WriteDecision Refuse(string message, string detail) => new(null, message, detail, [], false);
}

internal static class WriteGuard
{
    internal const string NotWrittenSource = "Not written: destination is a source file";
    internal const string UnknownSourceUnguarded = "an opened source's identity is unknown: source guard not applied";
    internal const string NotWrittenWeak = "Not written: weak destination identity";
    internal const string NotWrittenSourceChanged = "Not written: source changed on disk";
    internal const string WeakUnguarded = "weak destination identity: source guard not applied";
    internal const string WeakMatchedById = "weak destination identity: matched to an opened source";

    internal static IDestinationFacts Facts(IfcDestinationKey key) => new DestinationFacts(key);

    /// <summary>Decides how a press writes <paramref name="destination"/>. Every write binds the key
    /// it decided on (`ExpectedKey`); a destination absent at the press is written with no-replace;
    /// a source destination needs <paramref name="allowOverwrite"/> and then the expected digest.</summary>
    internal static WriteDecision Decide(IDestinationFacts destination, string destinationPath, OpenedSource model,
        IReadOnlyList<OpenedSource> sources, bool allowOverwrite)
    {
        // A destination is a source when its key is a source's key, when it is the very file Open
        // IFC read (same file ID), or, when it does not exist, when its path is a path a source
        // was opened by (a deleted source spelled by its short name has no key match). The path
        // check only adds refusals. A source whose key is unknown is a potential source of every
        // destination (E5 review rounds 2 and 3). A weak destination has no key match across
        // host names or share spellings; its file ID read through a handle still matches the file
        // Open IFC read (round 5), and when it cannot, the write is unguarded and says so.
        bool Holds(OpenedSource source) =>
            (source.Key is not null && destination.SameKey(source.Key)) ||
            (source.FileId is not null && destination.EntryIdentity is { } entry && entry.AsSpan().SequenceEqual(source.FileId)) ||
            (!destination.Exists && source.Paths.Any(path => SamePath(path, destinationPath) || SamePath(path, destination.ResolvedPath)));
        var holders = sources.Where(Holds).ToList();
        var unknown = sources.Any(s => s.Key is null && !s.Virtual) || (model.Key is null && !model.Virtual);
        var ownSource = Holds(model);
        var isSource = ownSource || holders.Count > 0;
        var weak = destination.Strength != IfcIdentityStrength.FileId;
        var notes = new List<string>();
        if (isSource && !allowOverwrite)
            return WriteDecision.Refuse(NotWrittenSource,
                "The destination is the source of an opened model. Turn on Allow overwriting a source file to write it in place.");
        if (unknown && !isSource && !allowOverwrite)
            return WriteDecision.Refuse(NotWrittenSource,
                "An opened model's file could not be identified, so this destination cannot be proven not to be its source. Turn on Allow overwriting a source file to write it.");
        if (weak && destination.Exists && !allowOverwrite)
            return WriteDecision.Refuse(NotWrittenWeak,
                "The destination's file system has no stable file IDs, so it cannot be proven not to be a source file. Turn on Allow overwriting a source file to write it unguarded.");
        byte[]? expectedDigest = null;
        if (isSource)
        {
            // The digest the destination must still hold right before the install: the written model's base
            // when it came from here, else the one Open IFC whose source this is.
            var digests = holders.Select(h => h.Digest).Distinct(StringComparer.OrdinalIgnoreCase).ToList();
            if (digests.Count > 1)
                return WriteDecision.Refuse(NotWrittenSourceChanged,
                    "Two Open IFC components hold this file at different contents, or one of them can no longer read it. Reload them.");
            var expected = ownSource ? model.Digest : digests[0];
            if (expected is null)
                return WriteDecision.Refuse(NotWrittenSourceChanged,
                    "The source file on disk changed or is gone since Open IFC read it. Reload Open IFC.");
            expectedDigest = Convert.FromHexString(expected);
            notes.Add("source guard: the destination must hold the opened source (SHA-256 " +
                Convert.ToHexString(expectedDigest).ToLowerInvariant() + ") when the write installs");
            if (weak && destination.Exists) notes.Add(WeakMatchedById);
        }
        else if (weak && destination.Exists) notes.Add(WeakUnguarded);
        if (unknown && !isSource) notes.Add(UnknownSourceUnguarded);
        var options = new IfcExportOptions
        {
            ExpectedKey = destination.Key,
            ExpectedDestinationDigest = expectedDigest,
            NoReplace = !destination.Exists && expectedDigest is null,
        };
        return new(options, null, null, notes, isSource);
    }

    private static bool SamePath(string left, string right)
    {
        static string? Normal(string path)
        {
            try { return Path.TrimEndingDirectorySeparator(Path.GetFullPath(ModelSession.OrdinaryPath(path))); }
            catch (Exception problem) when (problem is ArgumentException or NotSupportedException or PathTooLongException) { return null; }
        }
        return Normal(left) is { } a && Normal(right) is { } b && string.Equals(a, b, StringComparison.OrdinalIgnoreCase);
    }

    /// <summary>Whether any background component upstream of <paramref name="input"/>, walked
    /// recursively, has a request in flight or a ready result whose publication has not run.</summary>
    internal static bool UpstreamPending(IGH_Param input)
    {
        var visited = new HashSet<Guid>();
        var stack = new Stack<IGH_Param>(input.Sources);
        while (stack.Count > 0)
        {
            var parameter = stack.Pop();
            var owner = parameter.Attributes?.GetTopLevel?.DocObject;
            if (owner is null || !visited.Add(owner.InstanceGuid)) continue;
            if (owner is IAsyncWork { IsPending: true }) return true;
            if (owner is IGH_Component component)
                foreach (var upstream in component.Params.Input) foreach (var source in upstream.Sources) stack.Push(source);
            else if (owner is IGH_Param floating)
                foreach (var source in floating.Sources) stack.Push(source);
        }
        return false;
    }
}
