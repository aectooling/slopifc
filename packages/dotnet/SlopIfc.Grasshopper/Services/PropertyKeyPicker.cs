using System.Windows.Forms;
using Grasshopper.Kernel;
using Grasshopper.Kernel.Types;
using SlopIfc.Grasshopper.Types;

namespace SlopIfc.Grasshopper.Services;

public sealed record KeyCoverage(string Key, int Count, int Total);

/// <summary>Shared lazy coverage/search picker for Property Value and IFC Bake.</summary>
public sealed class PropertyKeyPicker
{
    private KeyCoverage[] coverage = [];
    private object? coverageKey, inputKey;
    private bool includeType = true;
    private CancellationTokenSource? coverageCancellation;
    public IReadOnlyList<KeyCoverage> AvailableKeys => coverage;
    public void Update(ElementGoo[] elements, bool include = true)
    {
        var selection = (EntityInputs.Key(elements), include);
        if (!Equals(inputKey, selection)) { Clear(); inputKey = selection; }
        includeType = include;
    }
    public void Clear() { CancelCoverage(); coverage = []; coverageKey = inputKey = null; }
    private static KeyCoverage[] ComputeCoverage(ElementGoo[] elements, bool include, bool propertiesOnly, CancellationToken token)
    {
        var counts = new Dictionary<string, int>(StringComparer.OrdinalIgnoreCase);
        foreach (var group in elements.GroupBy(e => e.Value.Session))
        {
            var ids = group.Select(e => e.Value.ExpressId).ToArray();
            foreach (var property in group.Key.PropertyCoverage(ids, include, token)) counts[property.Key] = counts.GetValueOrDefault(property.Key) + property.Value;
            if (!propertiesOnly) foreach (var attribute in group.Key.AttributeCoverage(ids, token)) counts[attribute.Key] = counts.GetValueOrDefault(attribute.Key) + attribute.Value;
        }
        return counts.OrderBy(k => k.Key, StringComparer.OrdinalIgnoreCase).Select(k => new KeyCoverage(k.Key, k.Value, elements.Length)).ToArray();
    }
    private void CancelCoverage()
    {
        coverageCancellation?.Cancel(); coverageCancellation?.Dispose(); coverageCancellation = null;
    }
    public void Append(GH_Component owner, ToolStripDropDown menu, int parameterIndex, bool additive = false, bool propertiesOnly = false)
    {
        var picker = new ToolStripMenuItem(additive ? "Choose bake properties" : "Choose property key");
        menu.Items.Add(picker);
        var search = new ToolStripTextBox { AccessibleName = "Search property keys", ToolTipText = "Search keys and coverage on incoming elements" };
        picker.DropDown.Items.Add(search);
        var items = new List<ToolStripMenuItem>();
        var elements = owner.Params.Input[0].VolatileData.AllData(true).OfType<ElementGoo>().ToArray();
        if (propertiesOnly) elements = elements.DistinctBy(e => (e.Value.Session, e.Value.ExpressId)).ToArray();
        var liveSelection = elements.Length > 0 && elements.All(e => e.IsValid);
        object? selection = liveSelection ? (EntityInputs.Key(elements), includeType) : null;
        if (!liveSelection) { CancelCoverage(); coverage = []; coverageKey = null; }
        var document = owner.OnPingDocument();
        var include = includeType;
        CancellationTokenSource? menuSource = null;
        void Populate(string? status = null)
        {
            foreach (var item in items) { picker.DropDown.Items.Remove(item); item.Dispose(); }
            items.Clear();
            var alive = elements.Length > 0 && elements.All(e => e.IsValid) && Equals(coverageKey, selection);
            var choices = (propertiesOnly ? Array.Empty<string>() : new[] { "Name", "Type", "TypeName", "Storey", "Material" }).Where(k => !alive || !coverage.Any(c => c.Key.Equals(k, StringComparison.OrdinalIgnoreCase))).Select(k => (Key: k, Label: k))
                .Concat(alive ? coverage.Select(k => (k.Key, $"{k.Key} — {k.Count}/{k.Total}")) : []);
            foreach (var choice in choices)
            {
                var item = new ToolStripMenuItem(choice.Item2) { Tag = choice.Key, Enabled = owner.Params.Input[parameterIndex].SourceCount == 0 };
                item.Click += (_, _) =>
                {
                    owner.RecordUndoEvent("Choose property key");
                    var parameter = (global::Grasshopper.Kernel.Parameters.Param_String)owner.Params.Input[parameterIndex];
                    if (!additive) parameter.PersistentData.Clear();
                    else
                    {
                        var selected = parameter.PersistentData.AllData(true).OfType<GH_String>().Select(s => s.Value).ToArray();
                        if (selected.Any(s => s.Equals(choice.Key, StringComparison.OrdinalIgnoreCase))) return;
                        if (selected.Any(s => s.Trim() == "*" || s.Trim().Equals("true", StringComparison.OrdinalIgnoreCase)) ||
                            selected.All(s => string.IsNullOrWhiteSpace(s) || s.Trim().Equals("false", StringComparison.OrdinalIgnoreCase))) parameter.PersistentData.Clear();
                    }
                    parameter.PersistentData.Append(new GH_String(choice.Key));
                    parameter.ExpireSolution(false); owner.ExpireSolution(true);
                };
                picker.DropDown.Items.Add(item); items.Add(item);
            }
            if (status is not null)
            {
                var placeholder = new ToolStripMenuItem(status) { Enabled = false };
                picker.DropDown.Items.Add(placeholder); items.Add(placeholder);
            }
            Filter();
        }
        void Filter() { foreach (var item in items) item.Visible = item.Tag is null || (item.Text ?? "").Contains(search.Text.Trim(), StringComparison.OrdinalIgnoreCase); }
        Populate();
        search.TextChanged += (_, _) => Filter();
        picker.DropDownOpening += (_, _) =>
        {
            if (Equals(coverageKey, selection) || elements.Length == 0 || elements.Any(e => !e.IsValid)) { Populate(); return; }
            CancelCoverage();
            var source = menuSource = coverageCancellation = new();
            var token = source.Token;
            Populate("Computing keys…");
            _ = Task.Run(() =>
            {
                KeyCoverage[]? result = null; string? failure = null;
                try { result = ComputeCoverage(elements, include, propertiesOnly, token); }
                catch (OperationCanceledException) { }
                catch (Exception error) { failure = "Keys unavailable: " + Failures.Describe(error); }
                global::Rhino.RhinoApp.InvokeOnUiThread((Action)(() =>
                {
                    if (!ReferenceEquals(coverageCancellation, source)) return;
                    coverageCancellation = null; source.Dispose();
                    if (menu.IsDisposed || owner.OnPingDocument() != document || !Equals(inputKey, selection) || elements.Any(e => !e.IsValid)) return;
                    if (result is not null) { coverage = result; coverageKey = selection; }
                    Populate(failure);
                }));
            });
        };
        menu.Disposed += (_, _) => { if (ReferenceEquals(coverageCancellation, menuSource)) CancelCoverage(); };
        menu.Closed += (_, _) => { if (ReferenceEquals(coverageCancellation, menuSource)) CancelCoverage(); };
    }
}
