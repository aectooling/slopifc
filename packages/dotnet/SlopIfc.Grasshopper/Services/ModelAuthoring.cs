using System.Buffers.Binary;
using System.Globalization;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using Rhino;
using Rhino.Geometry;
using SlopIfc.Grasshopper.Types;
using SlopIfc.Rhino;

namespace SlopIfc.Grasshopper.Services;

/// <summary>What an authoring component publishes: the new model, its elements and per-item status
/// (aligned with the component's input slots, null where a slot produced nothing) and a summary.</summary>
public sealed record AuthoredModel(ModelSession Model, ElementGoo?[] Elements, string[] Status, string Summary, string[] Warnings);

/// <summary>How Create Elements writes Breps. Meshes are always triangle meshes.</summary>
public enum AuthoringEncoding { Auto = 0, Advanced = 1, Faceted = 2, Mesh = 3 }

/// <summary>Which storey a created element goes in: one named by GlobalId (an IFC Element) or by
/// Name (text), or the model's lowest storey when both are null.</summary>
public readonly record struct StoreyChoice(string? GlobalId, string? Name)
{
    public override string ToString() => GlobalId ?? (Name is null ? "lowest storey" : "'" + Name + "'");
}

/// <summary>One Create Elements item: a private copy of a Brep, extrusion, surface, SubD or mesh in
/// Rhino document units and model coordinates. The worker converts it and owns it.</summary>
public sealed record CreateSlot(GeometryBase Geometry, string Type, string? Name, StoreyChoice Storey);

/// <summary>One Replace Geometry item: the product's GlobalId and private copies of its new shapes
/// (joined; null where an input item had no geometry) in document units. The worker owns them.</summary>
public sealed record ReplaceSlot(string GlobalId, GeometryBase?[] Shapes, double[]? Rgba);

public sealed partial class ModelSession
{
    /// <summary>Created in memory by New IFC or an authoring component. Write IFC writes it to any
    /// destination: no file backs it, so it is the source of none.</summary>
    public bool IsVirtual => source.Virtual;

    /// <summary>Opens an immutable model over IFC bytes held in memory, with <paramref name="virtualLabel"/>
    /// as its display name. Every component reads it as it reads an opened file: Apply Edits attaches
    /// its frozen base to these bytes and Write IFC writes them byte for byte.</summary>
    public static ModelSession FromBytes(byte[] ifcBytes, string virtualLabel, CancellationToken token, Action<string>? report = null)
    {
        ArgumentNullException.ThrowIfNull(ifcBytes);
        ArgumentException.ThrowIfNullOrWhiteSpace(virtualLabel);
        token.ThrowIfCancellationRequested();
        report?.Invoke("Opening created model");
        var digest = Convert.ToHexString(SHA256.HashData(ifcBytes)).ToLowerInvariant();
        var model = IfcModel.Open(ifcBytes);
        ModelSource opened;
        try { opened = new(model) { Virtual = true }; }
        catch { model.Dispose(); throw; }
        try
        {
            return new ModelSession(opened, null, virtualLabel, new SourceStamp(ifcBytes.LongLength, default, default), token, report)
                { sourceDigest = digest };
        }
        catch { opened.Release(); throw; }
    }

    /// <summary>Runs <paramref name="work"/> on a private live copy of this model's current content and
    /// returns the copy's saved bytes. The copy is an edit session attached to the opened bytes (no
    /// second parse of the source), or, for an applied or Data only model, its exported content. This
    /// model never changes.</summary>
    internal (byte[] Bytes, T Result) Author<T>(Func<IfcEditModel, CancellationToken, T> work, CancellationToken token, Action<string>? report = null)
    {
        if (live is not null) throw new NotSupportedException("Authoring takes opened, created or applied models, not live edit sessions.");
        return WithContent((overlay, cancellation) =>
        {
            report?.Invoke("Copying model");
            using var copy = overlay is null ? source.Geometry.BeginEditing(cancellationToken: cancellation)
                : OverlayBytes(overlay, cancellation, bytes => IfcEditModel.Open(bytes, cancellationToken: cancellation));
            var result = work(copy, cancellation);
            cancellation.ThrowIfCancellationRequested();
            report?.Invoke("Saving model");
            using var saved = copy.SaveBuffered(cancellationToken: cancellation);
            return (saved.Bytes, result);
        }, token);
    }

    /// <summary>Runs <paramref name="work"/> under a lease and the session's lifetime on this model's
    /// current content: the overlay of an applied or Data only model, else null (the opened source).</summary>
    private T WithContent<T>(Func<IfcEditedModel?, CancellationToken, T> work, CancellationToken token)
    {
        using var lease = EnterLease();
        using var linked = CancellationTokenSource.CreateLinkedTokenSource(token, lifetime.Token);
        linked.Token.ThrowIfCancellationRequested();
        return work(edited ?? source.DataReader, linked.Token);
    }

    private delegate T BytesReader<T>(ReadOnlySpan<byte> bytes);

    /// <summary>Reads the bytes <paramref name="overlay"/> would write.</summary>
    private static T OverlayBytes<T>(IfcEditedModel overlay, CancellationToken token, BytesReader<T> read)
    {
        using var buffer = new MemoryStream();
        overlay.WriteTo(buffer, token);
        return read(buffer.GetBuffer().AsSpan(0, checked((int)buffer.Length)));
    }

    /// <summary>Metres per project length unit of an authoring copy (1 when the project authors none).</summary>
    internal double ProjectUnitMetres(IIfcReader copy, CancellationToken token)
    {
        var warnings = new HashSet<string>();
        double? scale;
        // The attribute-name cache is guarded by the session gate.
        lock (gate) scale = LengthScale(new ModelReader(copy), token, warnings);
        return scale ?? throw new InvalidOperationException(warnings.FirstOrDefault() ?? "The project length unit is unusable.");
    }

    /// <summary>The file name and edit count, as summaries name a model: <c>walls.ifc + 3 edits</c>.</summary>
    internal string DisplayName =>
        (System.IO.Path.GetFileName(Path) is { Length: > 0 } name ? name : Path) + (EditCount == 0 ? "" : " + " + ModelText.Count(EditCount, "edit"));

    /// <summary>A display name for a model derived from this one.</summary>
    internal string DerivedLabel(string what) => $"{DisplayName} + {what}";

    /// <summary>Elements of this model with the given GlobalIds, null where none is found.</summary>
    internal ElementGoo?[] ElementsByGlobalId(string?[] globalIds, CancellationToken token)
    {
        var present = globalIds.Select((g, i) => (g, i)).Where(p => p.g is not null).ToArray();
        var found = FindElements(present.Select(p => p.g!).ToArray(), [], token);
        var result = new ElementGoo?[globalIds.Length];
        for (var k = 0; k < present.Length; k++) result[present[k].i] = found[k];
        return result;
    }

    /// <summary>Validates this model's current content. An applied model with edits validates the
    /// bytes it would write, so validation covers opened, created and edited models alike.</summary>
    internal JsonElement ValidateContent(uint maxDiagnostics, CancellationToken token)
    {
        if (live is not null) return Read((_, cancellation) => live.Validate(maxDiagnostics, cancellationToken: cancellation), token);
        return WithContent((overlay, cancellation) =>
            overlay is null ? source.Geometry.Validate(maxDiagnostics, cancellationToken: cancellation)
            : !overlay.GetState().Dirty ? overlay.Validate(maxDiagnostics, cancellationToken: cancellation)
            : OverlayBytes(overlay, cancellation, bytes =>
            {
                using var written = IfcModel.Open(bytes);
                return written.Validate(maxDiagnostics, cancellationToken: cancellation);
            }), token);
    }
}

/// <summary>Resolves storey choices on an authoring copy to spatial containers of <paramref name="kind"/>,
/// each with a placement (added at the origin where one lacks it, with a note) and the transform from
/// model coordinates (project units) to its local frame.</summary>
internal sealed class StoreyContainers(IfcEditModel copy, string kind, List<string> warnings, CancellationToken token)
{
    private readonly Dictionary<StoreyChoice, (ulong Id, Transform ToLocal)> known = [];
    private IfcEntityRef[]? storeys;

    internal (ulong Id, Transform ToLocal) Resolve(StoreyChoice choice)
    {
        if (known.TryGetValue(choice, out var found)) return found;
        storeys ??= Authoring.Storeys(copy);
        IfcEntityRef entity;
        if (choice.GlobalId is { } guid)
            entity = copy.FindByGuid(guid) is { } match && match.IsA(kind) ? match
                : throw new InvalidOperationException($"Storey {guid} is not an {kind} of this model.");
        else if (choice.Name is { } name)
            entity = storeys.FirstOrDefault(s => Authoring.Text(s, "Name") == name) is { ExpressId: > 0 } named ? named
                : throw new InvalidOperationException($"The model has no storey named '{name}'.");
        else entity = storeys.Length > 0 ? storeys[0]
            : throw new InvalidOperationException("The model has no IfcBuildingStorey. Add one with New IFC or Add Storeys.");
        if (Authoring.EnsurePlacement(copy, entity.ExpressId, token) is { } note) warnings.Add(note);
        entity = copy.Find(entity.ExpressId)!.Value;
        if (!Authoring.ProductPlacement(copy, entity).TryGetInverse(out var inverse))
            throw new InvalidOperationException($"Storey #{entity.ExpressId} has a placement that cannot be inverted.");
        return known[choice] = (entity.ExpressId, inverse);
    }
}

/// <summary>Shared authoring rules: deterministic entropy, unit conversion, IFC context lookups and
/// the Rhino-to-IFC geometry pipeline.</summary>
internal static class Authoring
{
    /// <summary>The header timestamp of a new model: fixed, so one definition writes the same bytes on every solve.</summary>
    internal const string FixedTimestamp = "2000-01-01T00:00:00Z";

    /// <summary><paramref name="blocks"/> × 16 bytes derived from the seed and a scope. The scope names
    /// the component's purpose and its input model's content, so two components (or two inputs) that
    /// share a seed still mint different GlobalIds, while one input and one seed always mint the same.</summary>
    internal static byte[] Entropy(ReadOnlySpan<byte> seed, string scope, int blocks)
    {
        var output = new byte[checked(blocks * 16)];
        using var hmac = new HMACSHA256(seed.ToArray());
        var prefix = Encoding.UTF8.GetBytes(scope);
        var message = new byte[prefix.Length + 4];
        prefix.CopyTo(message, 0);
        for (var block = 0; block * 32 < output.Length; block++)
        {
            BinaryPrimitives.WriteInt32LittleEndian(message.AsSpan(prefix.Length), block);
            var hash = hmac.ComputeHash(message);
            hash.AsSpan(0, Math.Min(32, output.Length - block * 32)).CopyTo(output.AsSpan(block * 32));
        }
        return output;
    }

    /// <summary>The active document's units, which must be physical. Call it on the UI thread and pass the value to the worker.</summary>
    internal static UnitSystem DocumentUnits()
    {
        var units = RhinoDoc.ActiveDoc?.ModelUnitSystem ?? UnitSystem.Meters;
        if (units is UnitSystem.None or UnitSystem.CustomUnits or UnitSystem.Unset)
            throw new ArgumentException("Set the Rhino document to a supported physical unit system.");
        return units;
    }

    internal static double Metres(UnitSystem units) => RhinoMath.UnitScale(units, UnitSystem.Meters);

    private static readonly UnitSystem[] KnownUnits =
        [UnitSystem.Meters, UnitSystem.Millimeters, UnitSystem.Centimeters, UnitSystem.Decimeters, UnitSystem.Kilometers,
         UnitSystem.Feet, UnitSystem.Inches, UnitSystem.Yards, UnitSystem.Miles];

    /// <summary>The Rhino unit system of a project length unit, or Meters when it is none of them (the
    /// Brep tables then only use it for their certification tolerance).</summary>
    internal static UnitSystem UnitSystemFor(double metres) =>
        KnownUnits.FirstOrDefault(u => Math.Abs(Metres(u) - metres) <= 1e-12 * metres, UnitSystem.Meters);

    internal static IfcEditSchema ParseSchema(string? text) => (text ?? "").Trim().ToUpperInvariant().Replace(" ", "") switch
    {
        "" or "IFC4" => IfcEditSchema.Ifc4,
        "IFC2X3" or "IFC2X3TC1" => IfcEditSchema.Ifc2X3,
        "IFC4X3" or "IFC4X3ADD2" => IfcEditSchema.Ifc4X3,
        _ => throw new ArgumentException($"Schema '{text}' is not supported. Use IFC4, IFC2X3 or IFC4X3."),
    };

    // ------------------------------------------------------------------ IFC reads on an authoring copy

    private static ulong? AttributeIndex(IfcEntityRef entity, string name)
    {
        for (ulong i = 0; i < entity.AttributeCount; i++)
            if (entity.GetAttributeName(i).Equals(name, StringComparison.OrdinalIgnoreCase)) return i;
        return null;
    }

    internal static string? Text(IfcEntityRef entity, string name) =>
        AttributeIndex(entity, name) is { } i && entity.GetAttribute(i) is { Kind: IfcValueKind.String or IfcValueKind.Enumeration } v ? v.Text : null;

    private static IfcEntityRef? Ref(IIfcReader reader, IfcEntityRef entity, string name) =>
        AttributeIndex(entity, name) is { } i && entity.GetAttribute(i) is { Kind: IfcValueKind.Reference } v ? reader.Find(v.ReferenceId) : null;

    private static double[] Numbers(IfcEntityRef entity, string name)
    {
        if (AttributeIndex(entity, name) is not { } i) return [];
        var list = entity.GetAttribute(i);
        if (list.Kind != IfcValueKind.List) return [];
        var result = new double[list.ChildCount];
        for (ulong k = 0; k < list.ChildCount; k++)
        {
            var item = entity.GetAttribute(i, k);
            result[k] = item.Kind switch
            {
                IfcValueKind.Real => item.Real, IfcValueKind.Integer => item.Integer,
                _ => throw new InvalidOperationException($"#{entity.ExpressId} {name} holds a non-numeric value."),
            };
        }
        return result;
    }

    /// <summary>The project's 3D Model context's Body (MODEL_VIEW) subcontext, added (with the Model
    /// context when the project has none) where an incomplete file lacks it. Returns its id, which
    /// AddProducts and BYOG then share, and a note for the Summary when it added anything.
    /// <paramref name="metres"/> is metres per project length unit, which scales a new context's precision.</summary>
    internal static (ulong Body, string? Note) EnsureBodyContext(IfcEditModel model, double metres, CancellationToken token)
    {
        var project = model.QueryType("IfcProject") is { Count: > 0 } projects ? projects[0]
            : throw new InvalidOperationException("The model has no IfcProject.");
        var contextsIndex = AttributeIndex(project, "RepresentationContexts")!.Value;
        var contexts = new List<ulong>();
        var list = project.GetAttribute(contextsIndex);
        if (list.Kind == IfcValueKind.List)
            for (ulong k = 0; k < list.ChildCount; k++)
                if (project.GetAttribute(contextsIndex, k) is { Kind: IfcValueKind.Reference } item) contexts.Add(item.ReferenceId);
        var context = contexts.Select(model.Find).FirstOrDefault(c => c is { } e && e.TypeName.Equals("IfcGeometricRepresentationContext", StringComparison.OrdinalIgnoreCase) &&
            Text(e, "ContextType") == "Model" && AttributeIndex(e, "CoordinateSpaceDimension") is { } d && e.GetAttribute(d).Integer == 3);
        if (context is { } found && model.QueryType("IfcGeometricRepresentationSubContext").Where(sub =>
                Text(sub, "ContextIdentifier") == "Body" && Text(sub, "TargetView") == "MODEL_VIEW" &&
                AttributeIndex(sub, "ParentContext") is { } parent && sub.GetAttribute(parent).ReferenceId == found.ExpressId)
                .Select(sub => sub.ExpressId).DefaultIfEmpty().Min() is var body and > 0)
            return (body, null);
        using var transaction = model.BeginTransaction(cancellationToken: token);
        ulong parentId;
        if (context is { } existing) parentId = existing.ExpressId;
        else
        {
            // 1e-5 m in project units, as New IFC writes it.
            parentId = transaction.CreateTyped("IfcGeometricRepresentationContext", IfcEditValue.Omitted, IfcEditValue.Text("Model"), IfcEditValue.Integer(3),
                IfcEditValue.Real(1e-5 / metres), IfcEditValue.Reference(OriginAxis(transaction)), IfcEditValue.Omitted);
            transaction.StageAttributes([new IfcAttributeEdit(project.ExpressId, (uint)contextsIndex,
                IfcEditValue.List([.. contexts.Append(parentId).Select(IfcEditValue.Reference)]))]);
        }
        var added = transaction.CreateTyped("IfcGeometricRepresentationSubContext", IfcEditValue.Text("Body"), IfcEditValue.Text("Model"),
            IfcEditValue.Derived, IfcEditValue.Derived, IfcEditValue.Derived, IfcEditValue.Derived,
            IfcEditValue.Reference(parentId), IfcEditValue.Omitted, IfcEditValue.Enumeration("MODEL_VIEW"), IfcEditValue.Omitted);
        transaction.Publish();
        return (added, context is null ? "The project had no 3D Model context; a Model context and its Body subcontext were added."
            : "The Model context had no Body subcontext; one was added.");
    }

    /// <summary>The model's first IfcOwnerHistory, or 0 (IFC2X3 requires one on every new root entity).</summary>
    internal static ulong OwnerHistory(IIfcReader reader) =>
        reader.QueryType("IfcOwnerHistory") is { Count: > 0 } owners ? owners.Min(o => o.ExpressId) : 0;

    /// <summary>Storeys by Elevation, lowest first (those without one last), then by Express ID.</summary>
    internal static IfcEntityRef[] Storeys(IIfcReader reader) =>
        reader.QueryType("IfcBuildingStorey").OrderBy(s => Elevation(s) ?? double.PositiveInfinity).ThenBy(s => s.ExpressId).ToArray();

    private static double? Elevation(IfcEntityRef storey) =>
        AttributeIndex(storey, "Elevation") is { } i && storey.GetAttribute(i) is { Kind: IfcValueKind.Real or IfcValueKind.Integer } v
            ? (v.Kind == IfcValueKind.Real ? v.Real : v.Integer) : null;

    internal static ulong Building(IIfcReader reader) =>
        reader.QueryType("IfcBuilding") is { Count: > 0 } buildings ? buildings.Min(b => b.ExpressId)
            : throw new InvalidOperationException("The model has no IfcBuilding to hold storeys.");

    internal static string? GlobalId(IIfcReader reader, ulong id) => reader.Find(id)?.GlobalId;

    /// <summary>Gives a spatial container that has no ObjectPlacement an absolute placement at the origin,
    /// which is where an unplaced element already sits, so nothing moves. The native authoring helpers
    /// place new storeys and products relative to their container and refuse one without a placement.
    /// Returns a note for the Summary when it added one.</summary>
    internal static string? EnsurePlacement(IfcEditModel model, ulong container, CancellationToken token)
    {
        var entity = model.Find(container) ?? throw new InvalidOperationException($"#{container} is not in the model.");
        if (AttributeIndex(entity, "ObjectPlacement") is not { } index) throw new InvalidOperationException($"#{container} is an {entity.TypeName}, which has no placement.");
        if (entity.GetAttribute(index).Kind == IfcValueKind.Reference) return null;
        using var transaction = model.BeginTransaction(cancellationToken: token);
        var placement = transaction.CreateTyped("IfcLocalPlacement", IfcEditValue.Omitted, IfcEditValue.Reference(OriginAxis(transaction)));
        transaction.StageAttributes([new IfcAttributeEdit(container, (uint)index, IfcEditValue.Reference(placement))]);
        transaction.Publish();
        return $"{entity.TypeName} #{container} had no placement; it now has one at the origin (nothing moves).";
    }

    /// <summary>A new IfcAxis2Placement3D at height <paramref name="z"/> over the origin, with default axes.</summary>
    internal static ulong OriginAxis(IfcEditTransaction transaction, double z = 0)
    {
        var point = transaction.CreateTyped("IfcCartesianPoint", IfcEditValue.List([IfcEditValue.Real(0), IfcEditValue.Real(0), IfcEditValue.Real(z)]));
        return transaction.CreateTyped("IfcAxis2Placement3D", IfcEditValue.Reference(point), IfcEditValue.Omitted, IfcEditValue.Omitted);
    }

    /// <summary>The world transform of an IfcLocalPlacement chain, in project length units.</summary>
    internal static Transform Placement(IIfcReader reader, IfcEntityRef? placement, int depth = 0)
    {
        if (placement is not { } p) return Transform.Identity;
        if (depth > 48) throw new InvalidOperationException("Placement chain is too deep or cyclic.");
        if (!p.IsA("IfcLocalPlacement"))
            throw new InvalidOperationException($"#{p.ExpressId} is an {p.TypeName}; only local placements are supported.");
        return Placement(reader, Ref(reader, p, "PlacementRelTo"), depth + 1) * Axis(reader, Ref(reader, p, "RelativePlacement"));
    }

    /// <summary>The world transform of a product's ObjectPlacement, in project length units.</summary>
    internal static Transform ProductPlacement(IIfcReader reader, IfcEntityRef product) =>
        Placement(reader, Ref(reader, product, "ObjectPlacement"));

    private static Transform Axis(IIfcReader reader, IfcEntityRef? axis)
    {
        if (axis is not { } a) return Transform.Identity;
        var location = Ref(reader, a, "Location") is { } point ? Numbers(point, "Coordinates") : [];
        var origin = new Point3d(location.ElementAtOrDefault(0), location.ElementAtOrDefault(1), location.ElementAtOrDefault(2));
        Vector3d Direction(string name, Vector3d fallback)
        {
            if (Ref(reader, a, name) is not { } d) return fallback;
            var v = Numbers(d, "DirectionRatios");
            var result = new Vector3d(v.ElementAtOrDefault(0), v.ElementAtOrDefault(1), v.ElementAtOrDefault(2));
            return result.Unitize() ? result : throw new InvalidOperationException($"#{d.ExpressId} is a zero direction.");
        }
        var x = Direction("RefDirection", Vector3d.XAxis);
        var z = a.IsA("IfcAxis2Placement2D") ? Vector3d.ZAxis : Direction("Axis", Vector3d.ZAxis);
        var y = Vector3d.CrossProduct(z, x);
        if (!y.Unitize()) throw new InvalidOperationException($"#{a.ExpressId} has parallel axes.");
        x = Vector3d.CrossProduct(y, z);
        var t = Transform.Identity;
        for (var i = 0; i < 3; i++) { t[i, 0] = x[i]; t[i, 1] = y[i]; t[i, 2] = z[i]; t[i, 3] = origin[i]; }
        return t;
    }

    private static Transform Inverse(Transform transform, string what) =>
        transform.TryGetInverse(out var inverse) ? inverse : throw new InvalidOperationException($"The {what} placement is not invertible.");

    /// <summary>A rigid model-unit transform restated in metres.</summary>
    private static Transform InMetres(Transform transform, double metres)
    {
        var result = transform;
        for (var i = 0; i < 3; i++) result[i, 3] *= metres;
        return result;
    }

    // ------------------------------------------------------------------ geometry

    /// <summary>Welded positions (coincident topology vertices merged) and triangles of a mesh after
    /// <paramref name="transform"/>. Quads split on their first diagonal; degenerate triangles drop.</summary>
    internal static (double[] Positions, uint[] Triangles, bool Closed) Triangulate(Mesh mesh, Transform transform)
    {
        var topology = mesh.TopologyVertices;
        var positions = new double[topology.Count * 3];
        for (var i = 0; i < topology.Count; i++)
        {
            var p = (Point3d)topology[i];
            p.Transform(transform);
            positions[i * 3] = p.X; positions[i * 3 + 1] = p.Y; positions[i * 3 + 2] = p.Z;
        }
        var triangles = new List<uint>(mesh.Faces.Count * 6);
        void Add(int a, int b, int c)
        {
            int ta = topology.TopologyVertexIndex(a), tb = topology.TopologyVertexIndex(b), tc = topology.TopologyVertexIndex(c);
            if (ta == tb || tb == tc || ta == tc) return;
            triangles.Add((uint)ta); triangles.Add((uint)tb); triangles.Add((uint)tc);
        }
        foreach (var face in mesh.Faces)
        {
            Add(face.A, face.B, face.C);
            if (face.IsQuad) Add(face.A, face.C, face.D);
        }
        if (triangles.Count == 0) throw new InvalidOperationException("The mesh has no non-degenerate faces.");
        return (positions, triangles.ToArray(), mesh.IsClosed);
    }

    /// <summary>A render-quality mesh of a Brep, joined into one mesh.</summary>
    internal static Mesh MeshBrep(Brep brep)
    {
        var parts = Mesh.CreateFromBrep(brep, MeshingParameters.QualityRenderMesh);
        if (parts is not { Length: > 0 }) throw new InvalidOperationException("Rhino could not mesh the Brep.");
        var mesh = new Mesh();
        foreach (var part in parts) { mesh.Append(part); part.Dispose(); }
        mesh.Normals.ComputeNormals();
        mesh.Compact();
        return mesh;
    }

    /// <summary>A cheap content key for an input shape, taken on the UI thread without copying, converting
    /// or meshing it: its type, Rhino's data CRC and its bounding box.</summary>
    internal static string Fingerprint(GeometryBase? geometry)
    {
        if (geometry is null) return "null";
        var box = geometry.GetBoundingBox(false);
        return string.Create(CultureInfo.InvariantCulture,
            $"{geometry.GetType().Name}:{geometry.DataCRC(0):x8}:{box.Min.X:R},{box.Min.Y:R},{box.Min.Z:R},{box.Max.X:R},{box.Max.Y:R},{box.Max.Z:R}");
    }

    /// <summary>An owned input shape as a Brep or a mesh: extrusions, surfaces and SubDs become Breps.
    /// Takes ownership of <paramref name="geometry"/>: it is returned, or disposed when it is converted
    /// or refused.</summary>
    internal static (Brep? Brep, Mesh? Mesh, string? Problem) Normalize(GeometryBase? geometry)
    {
        if (geometry is null) return (null, null, "no geometry");
        if (geometry is Mesh mesh)
        {
            if (mesh.IsValid && mesh.Faces.Count > 0) return (null, mesh, null);
            mesh.Dispose();
            return (null, null, "invalid or empty mesh");
        }
        var brep = geometry switch
        {
            Brep b => b,
            Extrusion e => e.ToBrep(true),
            Surface s => s.ToBrep(),
            SubD d => d.ToBrep(SubDToBrepOptions.Default),
            _ => null,
        };
        var kind = geometry.GetType().Name;
        if (!ReferenceEquals(brep, geometry)) geometry.Dispose();
        if (brep is null) return (null, null, $"{kind} is not a Brep, extrusion, surface, SubD or mesh");
        if (brep.IsValid) return (brep, null, null);
        brep.Dispose();
        return (null, null, "invalid Brep");
    }

    // ------------------------------------------------------------------ Create Elements

    // Product kinds IfcEditModel.AddProducts writes (src/slopifc/edit/products.zig Kind).
    private static readonly Dictionary<string, byte> NativeKinds = new(StringComparer.OrdinalIgnoreCase)
    {
        ["IfcWall"] = 0, ["IfcBeam"] = 1, ["IfcColumn"] = 2, ["IfcSlab"] = 3, ["IfcBuildingElementProxy"] = 4,
        ["IfcFurniture"] = 5, ["IfcDoor"] = 6, ["IfcWindow"] = 7, ["IfcSpace"] = 8,
    };

    /// <summary>Common product classes for the Type menu. The first group carries exact Brep bodies; the
    /// rest are placed as triangle-mesh bodies (BYOG), which any IfcElement class can take.</summary>
    internal static readonly string[] TypePresets =
        ["IfcBuildingElementProxy", "IfcWall", "IfcSlab", "IfcBeam", "IfcColumn", "IfcDoor", "IfcWindow", "IfcSpace", "IfcFurniture",
         "IfcRoof", "IfcStair", "IfcRailing", "IfcCurtainWall", "IfcCovering", "IfcPlate", "IfcMember", "IfcFooting", "IfcPile", "IfcFurnishingElement"];

    /// <summary>"wall", "IFCWALL" and "IfcWall" all name IfcWall.</summary>
    internal static string CanonicalType(string? text)
    {
        var type = (text ?? "").Trim();
        if (type.Length == 0) return "IfcBuildingElementProxy";
        if (!type.StartsWith("Ifc", StringComparison.OrdinalIgnoreCase)) type = "Ifc" + type;
        var preset = TypePresets.FirstOrDefault(p => p.Equals(type, StringComparison.OrdinalIgnoreCase));
        return preset ?? "Ifc" + type[3..];
    }

    internal static bool HasExactBodies(string type) => NativeKinds.ContainsKey(type);


    private sealed class Prepared
    {
        public required int Slot;
        public required ulong Container;
        public byte? Kind;
        public Brep? Brep;
        public Mesh? Mesh;
        /// <summary>The product's placement in storey-local project units (exact kinds only).</summary>
        public Point3d Origin;
        public List<ulong> Items { get; } = [];
        public string Status = "";
    }

    /// <summary>Whether a Brep-table refusal's TableRow is an item row. Only the encoding columns index
    /// items; surface, curve, vertex and loop checks index their own sub-tables.</summary>
    private static bool IsItemRow(IfcEditException refusal) =>
        refusal.Details?.Column is "itemEncodings" or "item_encodings" or "encoding";

    /// <summary>The faceted encoder's refusal of a Brep with curved faces or curved edges.</summary>
    private static bool IsCurvedRefusal(string message) =>
        message.Contains("planar faces", StringComparison.Ordinal) && message.Contains("polygonal", StringComparison.Ordinal);

    /// <summary>Adds one product per non-null slot to <paramref name="copy"/>: Breps through the analytic
    /// Brep tables (exact Advanced or Faceted bodies), meshes and Brep fallbacks as triangle meshes, all
    /// in one AddProducts transaction; classes AddProducts does not write take a triangle-mesh body
    /// through BYOG. Returns each slot's product GlobalId (null when it made none) and status. Converts
    /// and disposes the slots' geometry.</summary>
    internal static (string?[] GlobalIds, string[] Status, string[] Warnings) CreateElements(ModelSession session, IfcEditModel copy,
        IReadOnlyList<CreateSlot?> slots, AuthoringEncoding encoding, UnitSystem documentUnits, byte[] seed,
        CancellationToken token, Action<string>? report)
    {
        var all = new List<Prepared>();
        try { return CreateElements(session, copy, slots, encoding, documentUnits, seed, all, token, report); }
        finally { foreach (var item in all) { item.Brep?.Dispose(); item.Mesh?.Dispose(); } }
    }

    private static (string?[] GlobalIds, string[] Status, string[] Warnings) CreateElements(ModelSession session, IfcEditModel copy,
        IReadOnlyList<CreateSlot?> slots, AuthoringEncoding encoding, UnitSystem documentUnits, byte[] seed, List<Prepared> all,
        CancellationToken token, Action<string>? report)
    {
        var metres = session.ProjectUnitMetres(copy, token);
        var modelUnits = UnitSystemFor(metres);
        var toModel = Transform.Scale(Point3d.Origin, Metres(documentUnits) / metres);
        var legacy = session.Schema.StartsWith("IFC2X3", StringComparison.OrdinalIgnoreCase);
        var scope = "create-elements\n" + session.ContentKey;
        var status = new string[slots.Count];
        var guids = new string?[slots.Count];
        var warnings = new List<string>();
        var containers = new StoreyContainers(copy, "IfcSpatialStructureElement", warnings, token);
        void Refuse(int slot, string problem)
        {
            status[slot] = "refused: " + problem;
            warnings.Add($"Item {slot}: {problem}");
        }

        // Each item in storey-local project units; exact kinds offset to an origin at their footprint centre and base.
        var prepared = new List<Prepared>();
        var byog = new List<Prepared>();
        for (var i = 0; i < slots.Count; i++)
        {
            token.ThrowIfCancellationRequested();
            if (slots[i] is not { } slot) { status[i] = "null: no geometry"; continue; }
            report?.Invoke($"Converting {i + 1:N0}/{slots.Count:N0}");
            var (container, inverse) = containers.Resolve(slot.Storey);
            var kind = NativeKinds.TryGetValue(slot.Type, out var k) ? k : (byte?)null;
            var item = new Prepared { Slot = i, Container = container, Kind = kind };
            all.Add(item);
            var (brep, mesh, problem) = Normalize(slot.Geometry);
            item.Brep = brep;
            item.Mesh = mesh;
            if (problem is not null) { Refuse(i, problem); continue; }
            if (item.Brep is not null && (kind is null || encoding == AuthoringEncoding.Mesh))
            {
                try { item.Mesh = MeshBrep(item.Brep); }
                catch (InvalidOperationException meshing) { Refuse(i, meshing.Message); continue; }
                finally { item.Brep.Dispose(); item.Brep = null; }
            }
            var local = inverse * toModel;
            item.Brep?.Transform(local);
            item.Mesh?.Transform(local);
            var box = item.Brep?.GetBoundingBox(true) ?? item.Mesh!.GetBoundingBox(true);
            if (!box.IsValid) { Refuse(i, "empty geometry"); continue; }
            if (kind is null) { byog.Add(item); continue; }
            item.Origin = new Point3d(box.Center.X, box.Center.Y, box.Min.Z);
            var back = Transform.Translation(-(Vector3d)item.Origin);
            item.Brep?.Transform(back);
            item.Mesh?.Transform(back);
            prepared.Add(item);
        }
        if (prepared.Count == 0 && byog.Count == 0) return (guids, status, warnings.ToArray());
        var (body, contextNote) = EnsureBodyContext(copy, metres, token);
        if (contextNote is not null) warnings.Add(contextNote);

        // Breps: one analytic transaction. A Brep the tables or the encoder refuse falls back to a mesh.
        var breps = prepared.Where(p => p.Brep is not null).ToList();
        if (breps.Count > 0) report?.Invoke($"Writing {breps.Count:N0} Breps");
        // Auto writes faceted B-reps and keeps curved Breps as meshes: the geometry kernel (Geometry, IFC
        // Preview, the viewer) does not mesh IfcAdvancedBrep yet, so an advanced body would not be drawn.
        var nativeEncoding = encoding == AuthoringEncoding.Advanced ? IfcBrepEncoding.Advanced : IfcBrepEncoding.Faceted;
        var options = new RhinoBrepOptions(modelUnits, modelUnits, nativeEncoding);
        void Fallback(Prepared item, string reason)
        {
            try { item.Mesh = MeshBrep(item.Brep!); }
            catch (InvalidOperationException meshing) { item.Status = "refused: " + meshing.Message; }
            finally { item.Brep!.Dispose(); item.Brep = null; }
            if (item.Mesh is null) return;
            var why = encoding == AuthoringEncoding.Auto && IsCurvedRefusal(reason)
                ? "curved faces or edges" + (legacy ? "" : "; right-click Encoding > Advanced B-rep writes it exactly")
                : reason.Trim().TrimEnd('.');
            item.Status = "mesh (fallback: " + why + ")";
        }
        bool WriteBreps(List<Prepared> batch)
        {
            IfcAnalyticBrepTables tables;
            IReadOnlyList<int> offsets;
            try { tables = RhinoBrepTables.FromBreps(batch.Select(p => p.Brep!), out offsets, options); }
            catch (Exception problem) when (problem is not OperationCanceledException)
            {
                if (batch.Count == 1) { Fallback(batch[0], problem.Message); return true; }
                return false;
            }
            try
            {
                var rows = copy.AddAnalyticBreps(tables.AsColumns(), nativeEncoding, cancellationToken: token).CreatedIds!.RowIds;
                for (var b = 0; b < batch.Count; b++)
                    for (var r = offsets[b]; r < offsets[b + 1]; r++) batch[b].Items.Add(rows[r]);
                return true;
            }
            catch (IfcEditException refusal)
            {
                if (batch.Count == 1) { Fallback(batch[0], refusal.Message); return true; }
                // An item row names the Brep to blame; any other refusal retries each Brep alone.
                if (IsItemRow(refusal) && refusal.Details?.TableRow is { } row && row < (ulong)offsets[^1])
                {
                    var failed = Enumerable.Range(0, batch.Count).First(b => (ulong)offsets[b + 1] > row);
                    Fallback(batch[failed], refusal.Message);
                    batch.RemoveAt(failed);
                    return batch.Count == 0 || WriteBreps(batch);
                }
                return false;
            }
        }
        if (breps.Count > 0 && !WriteBreps([.. breps]))
            foreach (var item in breps.Where(p => p.Brep is not null)) { token.ThrowIfCancellationRequested(); WriteBreps([item]); }
        foreach (var item in breps.Where(p => p.Brep is not null && p.Items.Count > 0))
        {
            var types = item.Items.Select(id => copy.Find(id)?.TypeName.ToUpperInvariant() switch
            {
                "IFCADVANCEDBREP" => "advanced_brep", "IFCFACETEDBREP" => "faceted_brep",
                { } other => other.ToLowerInvariant(), null => "item",
            }).Distinct();
            item.Status = string.Join("+", types);
        }
        if (breps.Any(p => p.Status.Contains("advanced_brep", StringComparison.Ordinal)))
            warnings.Add("Advanced B-reps are exact in the file, but Geometry, IFC Preview and the viewer do not draw them yet.");

        // Meshes, including Brep fallbacks: one triangle-mesh transaction.
        var meshes = prepared.Where(p => p.Mesh is not null).ToList();
        if (meshes.Count > 0)
        {
            report?.Invoke($"Writing {meshes.Count:N0} meshes");
            var positions = new List<double>();
            var indices = new List<uint>();
            var vertexOffsets = new List<ulong> { 0 };
            var triangleOffsets = new List<ulong> { 0 };
            var closed = new List<byte>();
            foreach (var item in meshes)
            {
                var (p, t, isClosed) = Triangulate(item.Mesh!, Transform.Identity);
                positions.AddRange(p);
                indices.AddRange(t);
                vertexOffsets.Add((ulong)(positions.Count / 3));
                triangleOffsets.Add((ulong)(indices.Count / 3));
                closed.Add(isClosed ? (byte)1 : (byte)0);
                if (item.Status.Length == 0) item.Status = isClosed ? "mesh" : "mesh (open)";
            }
            var rows = copy.AddTriangleMeshes(positions.ToArray().AsSpan(), indices.ToArray(), vertexOffsets.ToArray(), triangleOffsets.ToArray(),
                closed.ToArray(), cancellationToken: token).CreatedIds!.RowIds;
            for (var m = 0; m < meshes.Count; m++) meshes[m].Items.Add(rows[m]);
        }

        // One AddProducts transaction for every exact-kind product.
        var products = prepared.Where(p => p.Items.Count > 0).ToList();
        if (products.Count > 0)
        {
            report?.Invoke($"Writing {products.Count:N0} products");
            var itemOffsets = new List<ulong> { 0 };
            foreach (var item in products) itemOffsets.Add(itemOffsets[^1] + (ulong)item.Items.Count);
            var created = copy.AddProducts(new IfcProductColumns
            {
                BodyContext = body, OwnerHistory = OwnerHistory(copy),
                Kinds = products.Select(p => p.Kind!.Value).ToArray(),
                Placements = new(products.SelectMany(p => new[] { p.Origin.X, p.Origin.Y, p.Origin.Z }).ToArray()),
                Containers = products.Select(p => p.Container).ToArray(),
                Items = products.SelectMany(p => p.Items).ToArray(), ItemOffsets = itemOffsets.ToArray(),
                Names = products.Select(p => slots[p.Slot]!.Name).ToArray(),
                RandomBytes = Entropy(seed, scope + "\nproducts", products.Count * 2),
            }, cancellationToken: token).CreatedIds!.RowIds;
            for (var p = 0; p < products.Count; p++) guids[products[p].Slot] = GlobalId(copy, created[p]);
        }
        foreach (var item in prepared) status[item.Slot] = item.Status;

        // Other classes: a triangle-mesh body each, placed through BYOG in storey-local metres.
        if (byog.Count > 0) report?.Invoke($"Placing {byog.Count:N0} mesh products");
        foreach (var item in byog)
        {
            token.ThrowIfCancellationRequested();
            var slot = slots[item.Slot]!;
            try
            {
                if (copy.Find(item.Container) is not { } container || !container.IsA("IfcBuildingStorey"))
                    throw new InvalidOperationException($"{slot.Type} is placed with a mesh body, which needs an IfcBuildingStorey container.");
                var (positions, triangles, isClosed) = Triangulate(item.Mesh!, Transform.Scale(Point3d.Origin, metres));
                var placed = copy.PlaceGeometry(new IfcGeometryAsset(positions, triangles) { Closed = isClosed }, item.Container, slot.Name ?? "",
                    null, slot.Type, Entropy(seed, scope + "\nbyog " + item.Slot.ToString(CultureInfo.InvariantCulture), 2), cancellationToken: token);
                guids[item.Slot] = GlobalId(copy, placed.CreatedIds!.RowIds[0]);
                status[item.Slot] = isClosed ? "mesh" : "mesh (open)";
                if (slot.Geometry is not Mesh) status[item.Slot] += $" ({slot.Type} takes a mesh body)";
            }
            catch (Exception problem) when (problem is IfcEditException or InvalidOperationException)
            {
                Refuse(item.Slot, $"{slot.Type} was refused: {problem.Message}");
            }
        }
        return (guids, status, warnings.ToArray());
    }

    // ------------------------------------------------------------------ Replace Geometry

    /// <summary>One mesh from owned input shapes (Breps are meshed). Disposes the shapes.</summary>
    private static Mesh JoinedMesh(GeometryBase?[] shapes)
    {
        var joined = new Mesh();
        try
        {
            for (var k = 0; k < shapes.Length; k++)
            {
                var (brep, mesh, problem) = Normalize(shapes[k]);
                if (problem is not null)
                    throw new InvalidOperationException(shapes.Length == 1 ? problem : $"geometry item {k + 1} of {shapes.Length}: {problem}");
                if (brep is not null)
                {
                    try { mesh = MeshBrep(brep); }
                    finally { brep.Dispose(); }
                }
                joined.Append(mesh!);
                mesh!.Dispose();
            }
            return joined;
        }
        catch { joined.Dispose(); throw; }
    }

    /// <summary>Replaces each product's Body with its new shapes as one mesh, keeping its GlobalId,
    /// placement, attributes, containment and property sets. <paramref name="world"/> is applied to the
    /// input geometry as given, mapping it to model coordinates (Geometry's World from model when it was
    /// drawn near the origin). Converts and disposes the slots' geometry.</summary>
    internal static (string[] Status, string? Note) ReplaceGeometry(ModelSession session, IfcEditModel copy, IReadOnlyList<ReplaceSlot> slots,
        UnitSystem documentUnits, Transform world, CancellationToken token, Action<string>? report)
    {
        var metres = session.ProjectUnitMetres(copy, token);
        var toMetres = Transform.Scale(Point3d.Origin, Metres(documentUnits)) * world;
        var status = new string[slots.Count];
        var ready = new List<(int Slot, ulong Product, IfcGeometryAsset Asset, int Triangles)>();
        for (var i = 0; i < slots.Count; i++)
        {
            token.ThrowIfCancellationRequested();
            report?.Invoke($"Meshing {i + 1:N0}/{slots.Count:N0}");
            var slot = slots[i];
            try
            {
                if (copy.FindByGuid(slot.GlobalId) is not { } product)
                    throw new InvalidOperationException($"GlobalId {slot.GlobalId} is not in the model.");
                using var mesh = JoinedMesh(slot.Shapes);
                var local = Inverse(InMetres(ProductPlacement(copy, product), metres), "product") * toMetres;
                var (positions, triangles, closed) = Triangulate(mesh, local);
                ready.Add((i, product.ExpressId, new IfcGeometryAsset(positions, triangles) { Closed = closed, Rgba = slot.Rgba }, triangles.Length / 3));
            }
            catch (InvalidOperationException problem) { status[i] = "refused: " + problem.Message; }
        }
        // Nothing to write: leave the model's contexts as they are.
        if (ready.Count == 0) return (status, null);
        var (_, note) = EnsureBodyContext(copy, metres, token);
        for (var k = 0; k < ready.Count; k++)
        {
            token.ThrowIfCancellationRequested();
            report?.Invoke($"Replacing {k + 1:N0}/{ready.Count:N0}");
            var (slot, product, asset, triangles) = ready[k];
            try
            {
                copy.ReplaceProductGeometry(product, asset, preserveNonBody: true, allowVoidedProduct: true, cancellationToken: token);
                status[slot] = $"replaced: {triangles:N0} triangles" + (asset.Closed ? "" : " (open)");
            }
            catch (Exception problem) when (problem is IfcEditException or InvalidOperationException)
            {
                status[slot] = "refused: " + problem.Message;
            }
        }
        return (status, note);
    }
}
