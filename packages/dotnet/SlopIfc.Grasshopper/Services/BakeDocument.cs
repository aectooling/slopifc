using System.Drawing;
using Rhino;
using Rhino.DocObjects;
using Rhino.Geometry;

namespace SlopIfc.Grasshopper.Services;

public enum BakeColorSource { Material, Layer, PreviewColors }

/// <summary>Worker owns prepared attributes. UI duplicates only to set document table indices.</summary>
public sealed class BakePreparation : IDisposable
{
    public BakeMetadata[] Metadata { get; }
    public ObjectAttributes[] Attributes { get; }
    public BakePreparation(BakeMetadata[] metadata, CancellationToken token = default)
    {
        Metadata = metadata;
        var created = new List<ObjectAttributes>(metadata.Length);
        try
        {
            foreach (var item in metadata) { token.ThrowIfCancellationRequested(); created.Add(BakeAttributes.Create(item)); }
            Attributes = created.ToArray();
        }
        catch { foreach (var attributes in created) attributes.Dispose(); throw; }
    }
    public void Dispose() { foreach (var attributes in Attributes) attributes.Dispose(); }
}
public sealed record BakeSlot(GeometryBase Geometry, int Metadata, Color Color);
public sealed record BakeResult(Guid[] Ids, string[] Layers, int Groups, int Replaced);

/// <summary>All methods here run on the Rhino UI thread; no native IFC reads.</summary>
public static class BakeDocument
{
    public static Guid[] FindOwned(RhinoDoc doc, Guid owner, IEnumerable<Guid> tracked)
    {
        var tag = owner.ToString("D");
        var settings = new ObjectEnumeratorSettings { NormalObjects = true, LockedObjects = true, HiddenObjects = true, ReferenceObjects = false };
        // Always recover tags, including objects restored by Rhino Undo or a reopened .3dm.
        return tracked.Select(doc.Objects.FindId).OfType<RhinoObject>().Concat(doc.Objects.GetObjectList(settings))
            .Where(o => !o.IsDeleted && o.Attributes.GetUserString(BakeAttributes.OwnerKey) == tag).Select(o => o.Id).Distinct().ToArray();
    }

    private static int Layer(RhinoDoc doc, BakeMetadata metadata, Dictionary<string, int> cache, List<int> created)
    {
        if (cache.TryGetValue(metadata.LayerPath, out var cached)) return cached;
        var parent = Guid.Empty; var full = ""; var index = -1;
        var segments = metadata.LayerPath.Split("::");
        for (var i = 0; i < segments.Length; i++)
        {
            full = full.Length == 0 ? segments[i] : full + "::" + segments[i];
            if (!cache.TryGetValue(full, out index))
            {
                index = doc.Layers.FindByFullPath(full, -1);
                if (index < 0)
                {
                    using var layer = new Layer { Name = segments[i], ParentLayerId = parent, Color = metadata.LayerColors[i] };
                    index = doc.Layers.Add(layer);
                    if (index < 0) throw new InvalidOperationException("Cannot create layer " + full);
                    created.Add(index);
                }
                var existing = doc.Layers[index];
                if (existing.IsLocked || !existing.IsVisible)
                    throw new InvalidOperationException("Bake layer is hidden or locked: " + full);
                cache.Add(full, index);
            }
            parent = doc.Layers[index].Id;
        }
        return index;
    }

    public static BakeResult Write(RhinoDoc doc, Guid owner, IEnumerable<Guid> tracked, bool keepPrevious,
        BakePreparation preparation, IReadOnlyList<BakeSlot> slots, Transform world, BakeColorSource colorSource,
        Action<string>? report = null)
    {
        var determinant = world.Determinant;
        if (!world.IsValid || !world.IsAffine || !double.IsFinite(determinant) || determinant == 0) throw new ArgumentException("World from model must be a valid nonsingular affine transform.");
        if (preparation.Metadata.Any(m => !m.Element.Session.IsAlive)) throw new ObjectDisposedException("IFC model");
        var previous = keepPrevious ? [] : FindOwned(doc, owner, tracked);
        // Locked objects must not turn a replace into a partially successful duplicate bake.
        if (previous.Any(id => doc.Objects.FindId(id) is { } obj && (obj.IsLocked || !obj.IsDeletable))) throw new InvalidOperationException("Unlock previously baked objects before replacing them.");
        var undo = doc.BeginUndoRecord("IFC Bake");
        var redraw = doc.Views.RedrawEnabled; doc.Views.RedrawEnabled = false;
        var tag = owner.ToString("D");
        var created = new List<Guid>();
        var newLayers = new List<int>(); var newMaterials = new List<int>();
        var actualPaths = new Dictionary<int, string>();
        var layerCache = new Dictionary<string, int>(StringComparer.OrdinalIgnoreCase);
        var materialCache = new Dictionary<int, int>();
        var groups = new Dictionary<int, List<Guid>>();
        var groupIndices = new List<int>();
        var ids = new Guid[slots.Count]; var layers = new string[slots.Count];
        var progress = slots.Count >= 10000;
        try
        {
            if (progress) global::Rhino.UI.StatusBar.ShowProgressMeter(doc.RuntimeSerialNumber, 0, slots.Count, "IFC Bake: writing objects", true, true);
            for (var i = 0; i < slots.Count; i++)
            {
                var slot = slots[i]; var metadata = preparation.Metadata[slot.Metadata];
                if (!metadata.Element.Session.IsAlive) throw new ObjectDisposedException("IFC model");
                using var attributes = preparation.Attributes[slot.Metadata].Duplicate();
                attributes.SetUserString(BakeAttributes.OwnerKey, tag);
                attributes.LayerIndex = Layer(doc, metadata, layerCache, newLayers);
                if (colorSource == BakeColorSource.Layer) attributes.ColorSource = ObjectColorSource.ColorFromLayer;
                else
                {
                    attributes.ColorSource = ObjectColorSource.ColorFromObject; attributes.ObjectColor = Color.FromArgb(255, slot.Color);
                    // Object display and render material agree, including IFC material opacity.
                    if (!materialCache.TryGetValue(slot.Color.ToArgb(), out var materialIndex))
                    {
                        using var material = new Material { Name = "IFC " + slot.Color.ToArgb().ToString("X8"), DiffuseColor = Color.FromArgb(255, slot.Color), Transparency = 1 - slot.Color.A / 255.0 };
                        materialIndex = doc.Materials.Find(material, true);
                        if (materialIndex < 0) { materialIndex = doc.Materials.Add(material); if (materialIndex >= 0) newMaterials.Add(materialIndex); }
                        if (materialIndex < 0) throw new InvalidOperationException("Cannot create IFC display material.");
                        materialCache.Add(slot.Color.ToArgb(), materialIndex);
                    }
                    attributes.MaterialSource = ObjectMaterialSource.MaterialFromObject; attributes.MaterialIndex = materialIndex;
                }
                var id = BakeAttributes.Add(doc, slot.Geometry, attributes, world);
                if (id == Guid.Empty) throw new InvalidOperationException($"Rhino rejected geometry slot {i}.");
                ids[i] = id; created.Add(id);
                if (!actualPaths.TryGetValue(attributes.LayerIndex, out var fullPath))
                    actualPaths.Add(attributes.LayerIndex, fullPath = doc.Layers[attributes.LayerIndex].FullPath);
                layers[i] = fullPath;
                if (!groups.TryGetValue(slot.Metadata, out var members)) groups.Add(slot.Metadata, members = []);
                members.Add(id);
                if (i % 500 == 0) { report?.Invoke($"Writing objects {i}/{slots.Count}"); if (progress) global::Rhino.UI.StatusBar.UpdateProgressMeter(doc.RuntimeSerialNumber, i, true); }
            }
            foreach (var members in groups.Values.Where(g => g.Count > 1))
            {
                var index = doc.Groups.Add(members);
                if (index < 0) throw new InvalidOperationException("Cannot group baked element.");
                groupIndices.Add(index);
            }
            Remove(doc, previous);
            return new(ids, layers, groupIndices.Count, previous.Length);
        }
        catch
        {
            foreach (var id in created) doc.Objects.Delete(id, true);
            foreach (var group in groupIndices) doc.Groups.Delete(group);
            foreach (var index in newLayers.AsEnumerable().Reverse()) doc.Layers.Delete(index, true);
            foreach (var index in newMaterials) doc.Materials.DeleteAt(index);
            throw;
        }
        finally
        {
            if (progress) global::Rhino.UI.StatusBar.HideProgressMeter(doc.RuntimeSerialNumber);
            if (undo != 0) doc.EndUndoRecord(undo);
            doc.Views.RedrawEnabled = redraw; if (redraw) doc.Views.Redraw();
        }
    }

    private static void Remove(RhinoDoc doc, Guid[] ids)
    {
        var groups = ids.Select(doc.Objects.FindId).OfType<RhinoObject>().SelectMany(o => o.Attributes.GetGroupList() ?? []).Distinct().ToArray();
        var deleted = new List<RhinoObject>();
        try
        {
            foreach (var id in ids)
            {
                var obj = doc.Objects.FindId(id);
                if (obj is null || !doc.Objects.Delete(obj, true)) throw new InvalidOperationException("Cannot delete previously baked object " + id);
                deleted.Add(obj);
            }
        }
        catch
        {
            foreach (var obj in deleted) doc.Objects.Undelete(obj);
            throw;
        }
        foreach (var index in groups) if (doc.Groups.GroupObjectCount(index) == 0) doc.Groups.Delete(index);
    }
    public static int Delete(RhinoDoc doc, Guid owner, IEnumerable<Guid> tracked)
    {
        var ids = FindOwned(doc, owner, tracked);
        if (ids.Any(id => doc.Objects.FindId(id) is { } obj && (obj.IsLocked || !obj.IsDeletable))) throw new InvalidOperationException("Unlock baked objects before deleting them.");
        var undo = doc.BeginUndoRecord("Delete IFC baked objects");
        try { Remove(doc, ids); return ids.Length; }
        finally { if (undo != 0) doc.EndUndoRecord(undo); doc.Views.Redraw(); }
    }
}
