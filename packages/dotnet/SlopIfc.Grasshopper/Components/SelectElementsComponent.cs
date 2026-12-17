using System.Windows.Forms;
using Grasshopper.Kernel;
using Grasshopper.Kernel.Types;
using SlopIfc.Grasshopper.Services;
using SlopIfc.Grasshopper.Types;

namespace SlopIfc.Grasshopper.Components;

public sealed record SelectOutput(SelectionResult Selection, SelectionChoice[]? Choices);
public sealed class SelectElementsComponent : AsyncComponent<SelectOutput>
{
    private ModelSession? choiceSession;
    private SelectionChoice[]? choices = [];
    private Task? counting;
    // Counts an Apply result's types on a worker; the next opening of the menu lists them.
    private void CountChoices(ModelSession session)
    {
        if (counting is { IsCompleted: false }) return;
        counting = Task.Run(() =>
        {
            try
            {
                var counted = session.GetSelectionChoices();
                global::Rhino.RhinoApp.InvokeOnUiThread((Action)(() => { if (ReferenceEquals(choiceSession, session)) choices = counted; }));
            }
            catch (Exception) { } // A closed model leaves the menu on its message.
        });
    }
    public SelectElementsComponent() : base("Select Elements", "IFC Select", "Select products by multiple IFC types or Common families and storeys, including aggregated children. Right-click for a searchable checklist.", SelectGroup) { }
    public override Guid ComponentGuid => new("afbd3448-a953-47e5-8cb2-0294b327d9b8");
    public string[] SelectedTypes
    {
        get => GetValue("SelectedTypes", "").Split('\n', StringSplitOptions.RemoveEmptyEntries);
        set
        {
            var normalized = value.Select(t => t.Trim()).Where(t => t.Length > 0).Distinct(StringComparer.OrdinalIgnoreCase).ToArray();
            if (SelectedTypes.ToHashSet(StringComparer.OrdinalIgnoreCase).SetEquals(normalized)) return;
            RecordUndoEvent("Choose IFC types"); SetValue("SelectedTypes", string.Join("\n", normalized));
            Reset(); ExpireSolution(true);
        }
    }
    protected override void RegisterInputParams(GH_InputParamManager p)
    {
        p.AddParameter(new ModelParameter(), "Model", "Model", "One live model from Open IFC.", GH_ParamAccess.tree);
        p.AddTextParameter("Types", "Types", "Optional IFC type names or Common families (e.g. Walls, MEP). Empty selects IfcProduct except openings/virtual elements; storey filters also omit spatial elements unless explicitly requested. Wired values override the menu.", GH_ParamAccess.tree); p[1].Optional = true;
        p.AddGenericParameter("Storeys", "Storeys", "Optional storey names or storey Elements from this model; includes aggregated children.", GH_ParamAccess.tree); p[2].Optional = true;
        p.AddBooleanParameter("Include subtypes", "Subtypes", "Include subclasses of IFC type names. Common groups always include their complete family.", GH_ParamAccess.tree, true);
    }
    protected override void RegisterOutputParams(GH_OutputParamManager p)
    {
        p.AddParameter(new ElementParameter(), "Elements", "Elements", "Selected IFC Elements, ordered by Express ID and deduplicated.", GH_ParamAccess.list);
        p.AddIntegerParameter("Count", "Count", "Number of selected Elements.", GH_ParamAccess.item);
        p.AddTextParameter("Summary", "Summary", "Selection and result count.", GH_ParamAccess.item);
    }
    protected override void Solve(IGH_DataAccess data)
    {
        var model = Single<ModelGoo>(data, 0);
        if (!model.IsValid) throw new InvalidOperationException(model.IsValidWhyNot);
        var session = model.Value;
        var types = Items<GH_String>(data, 1).Select(s => s.Value).ToArray();
        if (types.Length == 0 && Params.Input[1].SourceCount == 0) types = SelectedTypes;
        var storeys = Items<IGH_Goo>(data, 2).Select(Unwrap).ToArray();
        var names = new List<string>(); var elements = new List<ElementGoo>();
        foreach (var item in storeys)
        {
            if (item is ElementGoo element) elements.Add(element);
            else if (item is GH_String name) names.Add(name.Value.Trim());
            else throw new ArgumentException("Storeys accepts names or storey Elements.");
        }
        EntityInputs.Validate(elements);
        var include = Single<GH_Boolean>(data, 3).Value;
        var summaryTypes = types.Length == 0 ? "products" : string.Join(", ", types);
        var summaryStoreys = string.Join(", ", names.Concat(elements.Select(e => e.Value.Name)));
        Compute((session, string.Join("\0", types), string.Join("\0", names), EntityInputs.Key(elements), include), (token, report) =>
            // An Apply result counts its types on first use, which enumerates every overlay row: the
            // selection does not wait for it. The menu counts them on a worker when first opened.
            new SelectOutput(session.SelectElements(types, names.ToArray(), elements.ToArray(), include, token, report),
                session.Chain is null || session.DetailsReady ? session.GetSelectionChoices(token) : null), output =>
        {
            ObjectDisposedException.ThrowIf(!session.IsAlive, session);
            choiceSession = session; choices = output.Choices;
            var selected = output.Selection.Elements;
            data.SetDataList(0, selected.Select(e => e.Duplicate())); data.SetData(1, selected.Length);
            var summary = (summaryStoreys.Length > 0 ? summaryStoreys + " · " : "") + $"{selected.Length:N0} {summaryTypes.ToLowerInvariant()}";
            data.SetData(2, summary); Message = summary;
            foreach (var warning in output.Selection.Warnings) AddRuntimeMessage(GH_RuntimeMessageLevel.Warning, warning);
        });
    }
    private static IGH_Goo Unwrap(IGH_Goo value) => value is GH_ObjectWrapper { Value: IGH_Goo goo } ? goo : value;
    protected override void AppendAdditionalComponentMenuItems(ToolStripDropDown menu)
    {
        base.AppendAdditionalComponentMenuItems(menu);
        var picker = Menu_AppendItem(menu, "Choose IFC types");
        var pending = SelectedTypes.ToHashSet(StringComparer.OrdinalIgnoreCase);
        var search = new ToolStripTextBox { AccessibleName = "Search IFC types", ToolTipText = "Search Common families, products and other entity types" };
        picker.DropDown.Items.Add(search);
        var wired = Params.Input[1].SourceCount > 0;
        picker.DropDown.Items.Add(new ToolStripMenuItem(wired ? "Wired Types overrides menu choices" : "Changes apply when this checklist closes") { Enabled = false });
        var all = new ToolStripMenuItem("All products (except openings/virtual)") { Checked = pending.Count == 0, Enabled = !wired };
        picker.DropDown.Items.Add(all);
        var clear = new ToolStripMenuItem("Clear") { Enabled = !wired };
        var selectVisible = new ToolStripMenuItem("Select all visible") { Enabled = !wired };
        picker.DropDown.Items.Add(clear); picker.DropDown.Items.Add(selectVisible);
        var common = new ToolStripMenuItem("Common"); picker.DropDown.Items.Add(common);
        var other = new ToolStripMenuItem("Other entity types"); picker.DropDown.Items.Add(other);
        var items = new List<(SelectionChoice Choice, ToolStripMenuItem Item)>();
        bool Matches(SelectionChoice choice) => choice.Name.Contains(search.Text.Trim(), StringComparison.OrdinalIgnoreCase);
        void RefreshChecks()
        {
            foreach (var row in items) row.Item.Checked = pending.Contains(row.Choice.Name);
            all.Checked = pending.Count == 0;
            search.Focus();
        }
        // Cancel item-click closure at each submenu; outside clicks/Escape/navigation
        // still close normally. Focus returns to search after every checklist action.
        foreach (var dropdown in new[] { picker.DropDown, common.DropDown, other.DropDown })
            dropdown.Closing += (_, e) => { if (e.CloseReason == ToolStripDropDownCloseReason.ItemClicked) e.Cancel = true; };
        picker.DropDown.Opened += (_, _) => search.Focus();
        picker.DropDown.Closed += (_, _) => { if (!wired) SelectedTypes = pending.ToArray(); };
        all.Click += (_, _) => { pending.Clear(); RefreshChecks(); };
        clear.Click += (_, _) => { pending.Clear(); RefreshChecks(); };
        selectVisible.Click += (_, _) =>
        {
            foreach (var row in items.Where(row => Matches(row.Choice))) pending.Add(row.Choice.Name);
            RefreshChecks();
        };
        var models = Params.Input[0].VolatileData.AllData(true).OfType<ModelGoo>().ToArray();
        var model = models.Length == 1 ? models[0] : null;
        if (model?.IsValid != true || !ReferenceEquals(model.Value, choiceSession))
        {
            common.Visible = other.Visible = false; selectVisible.Enabled = false;
            picker.DropDown.Items.Add(new ToolStripMenuItem("Solve with a live model to see types and counts") { Enabled = false }); return;
        }
        if (choices is null)
        {
            common.Visible = other.Visible = false; selectVisible.Enabled = false;
            picker.DropDown.Items.Add(new ToolStripMenuItem("Counting types in the edited model; reopen this menu") { Enabled = false });
            CountChoices(model.Value);
            return;
        }
        foreach (var choice in choices)
        {
            var item = new ToolStripMenuItem($"{choice.Name} ({choice.Count})") { Checked = pending.Contains(choice.Name), Enabled = !wired };
            item.Click += (_, _) =>
            {
                if (!pending.Remove(choice.Name)) pending.Add(choice.Name);
                RefreshChecks();
            };
            (choice.Common ? common.DropDown.Items : choice.Product ? picker.DropDown.Items : other.DropDown.Items).Add(item);
            items.Add((choice, item));
        }
        search.TextChanged += (_, _) =>
        {
            foreach (var row in items) row.Item.Visible = Matches(row.Choice);
            common.Visible = items.Any(row => row.Choice.Common && Matches(row.Choice));
            other.Visible = items.Any(row => !row.Choice.Common && !row.Choice.Product && Matches(row.Choice));
        };
    }
}
