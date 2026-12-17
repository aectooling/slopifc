using System.Drawing;
using System.Drawing.Drawing2D;
using System.Drawing.Imaging;

namespace SlopIfc.Grasshopper.Services;

// One ink, hard edges. The 22px live area is three 6px modules split by 2px voids;
// lines are 2px, walls 3px and anything heavier is mass. The outer pixel is kept for the keyline.
internal static class ComponentIcons
{
    private const int M = 6, A = 1, B = 9, C = 17;

    private static readonly string[] Names = ["Open IFC", "Model Info", "Select Elements", "Spatial Tree", "Filter Elements", "Group Elements", "Find Element", "Element Info", "Property Value", "Element Properties", "Element Inspector", "Attributes", "Set Attribute", "Set Property", "Remove Property Set", "Delete Elements", "Apply Edits", "Compare Edits", "Geometry", "Geometry Issues", "IFC Preview", "IFC Bake", "IFC Analytic", "Write IFC", "IFC Diff", "Diff Details", "New IFC", "Validate IFC", "Add Storeys", "Create Elements", "Replace Geometry", "IFC IDS Check", "IFC Clash Check", "Create Walls", "Place Openings", "Create Slabs", "Create Spaces", "Create Roof", "From Rhino", "IFC Model", "IFC Element", "IFC Edit", "IFC Comparison", "IFC Geometry Report", "SlopIfc"];
    private static readonly Lazy<Dictionary<string, Bitmap>> Icons = new(() => Names.ToDictionary(name => name, Draw));
    internal static Bitmap Get(string name) => Icons.Value[name];

    private static Bitmap Draw(string name)
    {
        var bitmap = new Bitmap(24, 24, PixelFormat.Format32bppArgb);
        using (var graphics = Graphics.FromImage(bitmap))
        {
            graphics.SmoothingMode = SmoothingMode.None;
            Sketch(graphics, name);
        }
        Keyline(bitmap);
        return bitmap;
    }

    private static void Sketch(Graphics graphics, string name)
    {
        void Ink(int x, int y, int w, int h) => graphics.FillRectangle(Brushes.Black, x, y, w, h);
        void Cut(int x, int y, int w, int h)
        {
            graphics.CompositingMode = CompositingMode.SourceCopy;
            using var clear = new SolidBrush(Color.Transparent);
            graphics.FillRectangle(clear, x, y, w, h);
            graphics.CompositingMode = CompositingMode.SourceOver;
        }

        switch (name)
        {
            case "IFC Model": // Three slabs of a model stack.
                Ink(4, 1, 16, 6);
                Ink(2, 9, 20, 6);
                Ink(1, 17, 22, 6);
                break;
            case "IFC Element": // A single recessed module.
                Ink(3, 3, 18, 18);
                Cut(7, 7, 10, 10);
                Ink(10, 10, 4, 4);
                break;
            case "IFC Edit": // The element module with one quadrant rewritten solid.
                Ink(3, 3, 18, 18);
                Cut(7, 7, 10, 10);
                Ink(7, 7, 5, 5);
                break;
            case "Set Attribute": // The attribute spine with one slot overwritten in a frame.
                Ink(1, 1, 4, 22);
                Ink(5, 1, M, 4);
                Ink(5, 6, 18, 7);
                Cut(7, 8, 8, 3);
                Ink(5, 15, M, 3);
                Ink(5, 20, M, 3);
                break;
            case "Set Property": // Property Value inverted: a framed key wired to a solid written value.
                Ink(1, 1, 10, 10);
                Cut(4, 4, 4, 4);
                Ink(11, 4, 7, 2);
                Ink(16, 6, 2, 7);
                Ink(13, 13, 10, 10);
                break;
            case "Remove Property Set": // Set Property with the written value left as wire only.
                Ink(1, 1, 10, 10);
                Cut(4, 4, 4, 4);
                Ink(11, 4, 7, 2);
                Ink(16, 6, 2, 7);
                Ink(13, 13, 10, 10);
                Cut(15, 15, 6, 6);
                break;
            case "Delete Elements": // The element module hollowed and struck through.
                Ink(3, 3, 18, 18);
                Cut(6, 6, 12, 12);
                Cut(3, 9, 18, 6);
                Ink(1, 10, 22, 4);
                break;
            case "Apply Edits": // The model stack with its middle slab hollowed by an overlay.
                Ink(4, 1, 16, 6);
                Ink(2, 9, 20, 6);
                Cut(5, 11, 14, 2);
                Ink(1, 17, 22, 6);
                break;
            case "IFC Diff": // Two slabs of one model, before solid, after hollow, split by a void.
                Ink(1, 1, 9, 22);
                Ink(13, 1, 10, 22);
                Cut(16, 4, 4, 16);
                Ink(16, 10, 4, 4);
                break;
            case "Diff Details": // A schedule: header band, then each row's before cell solid and after cell framed.
                Ink(1, 1, 22, 5);
                foreach (var y in new[] { 8, 13, 18 }) { Ink(1, y, 4, 4); Ink(7, y, 7, 4); Ink(16, y, 7, 4); Cut(18, y + 1, 3, 2); }
                break;
            case "Compare Edits": // Two edit modules side by side; one quadrant rewritten in each, not the same one.
                Ink(1, 6, 10, 10); Cut(3, 8, 6, 6); Ink(3, 8, 3, 3);
                Ink(13, 6, 10, 10); Cut(15, 8, 6, 6); Ink(18, 11, 3, 3);
                break;
            case "IFC Comparison": // One square split: the before half solid, the after half framed.
                Ink(3, 3, 8, 18);
                Ink(13, 3, 8, 18);
                Cut(15, 5, 4, 14);
                break;
            case "IFC Geometry Report": // Three coverage bars on a common baseline.
                Ink(1, 20, 22, 3);
                Ink(2, 9, 5, 9);
                Ink(9, 1, 5, 17);
                Ink(16, 5, 5, 13);
                Cut(16, 10, 5, 2);
                break;
            case "Open IFC": // A file slab with a hard dog-ear, its format stencilled out.
                Ink(1, 1, 22, 22);
                Cut(18, 1, 5, 5);
                Cut(4, 6, 2, 12);
                Cut(8, 6, 2, 12); Cut(10, 6, 3, 2); Cut(10, 11, 2, 2);
                Cut(15, 6, 2, 12); Cut(17, 6, 3, 2); Cut(17, 16, 3, 2);
                break;
            case "Write IFC": // The file slab with its dog-ear, a heavy arrow driven down into it.
                Ink(1, 1, 22, 22);
                Cut(18, 1, 5, 5);
                Cut(10, 4, 4, 9);
                Cut(5, 13, 14, 3);
                Cut(7, 16, 10, 2);
                Cut(9, 18, 6, 2);
                Cut(11, 20, 2, 1);
                break;
            case "New IFC": // The file slab with its dog-ear, a heavy plus stencilled out of it.
                Ink(1, 1, 22, 22);
                Cut(18, 1, 5, 5);
                Cut(10, 5, 4, 14);
                Cut(5, 10, 14, 4);
                break;
            case "Validate IFC": // The file slab with its dog-ear, a stepped check stencilled out of it.
                Ink(1, 1, 22, 22);
                Cut(18, 1, 5, 5);
                Cut(4, 11, 3, 3); Cut(6, 13, 3, 3); Cut(8, 15, 3, 3);
                Cut(10, 13, 3, 3); Cut(12, 11, 3, 3); Cut(14, 9, 3, 3); Cut(16, 7, 3, 3);
                break;
            case "Add Storeys": // Two solid floor slabs with a new framed slab set on top.
                Ink(1, 1, 22, 6);
                Cut(3, 3, 18, 2);
                Ink(1, 9, 22, 6);
                Ink(1, 17, 22, 6);
                break;
            case "Create Elements": // A framed footprint wired to the solid mass it becomes.
                Ink(1, 11, 10, 12);
                Cut(3, 13, 6, 8);
                Ink(11, 15, 4, 2);
                Ink(15, 1, 8, 22);
                break;
            case "Replace Geometry": // The element frame, its old body hollow and its new body solid.
                Ink(1, 1, 22, 22);
                Cut(3, 3, 18, 18);
                Ink(5, 5, 6, 14);
                Cut(7, 7, 2, 10);
                Ink(13, 5, 6, 14);
                break;
            case "Model Info": // A file slab backed by three exposed record bands.
                Ink(1, 1, 15, 22);
                Cut(12, 1, 4, 4);
                Cut(5, 6, 6, 3); Cut(5, 11, 6, 3); Cut(5, 16, 6, 3);
                Ink(18, 6, 5, 3); Ink(18, 11, 5, 3); Ink(18, 16, 5, 3);
                break;
            case "Select Elements": // One heavy element held in a marquee of corner brackets.
                foreach (var (x, y) in new[] { (1, 1), (16, 1), (1, 20), (16, 20) }) Ink(x, y, 7, 3);
                foreach (var (x, y) in new[] { (1, 1), (20, 1), (1, 16), (20, 16) }) Ink(x, y, 3, 7);
                Ink(6, 6, 12, 12);
                break;
            case "Spatial Tree": // One parent carried on a beam down to three children.
                Ink(8, 1, 8, M);
                Ink(11, 7, 2, 4);
                Ink(3, 11, 18, 2);
                Ink(3, 13, 2, 4); Ink(11, 13, 2, 4); Ink(19, 13, 2, 4);
                Ink(A, C, M, M); Ink(B, C, M, M); Ink(C, C, M, M);
                break;
            case "Filter Elements": // Inverted ziggurat: each tier passes less.
                Ink(1, A, 22, M);
                Ink(5, B, 14, M);
                Ink(B, C, M, M);
                break;
            case "Group Elements": // Plan: heavy walls partition one footprint into unequal rooms.
                Ink(1, 1, 22, 22);
                Cut(4, 4, 6, 16);
                Cut(13, 4, 7, 5);
                Cut(13, 12, 7, 8);
                break;
            case "Find Element": // A chamfered lens on a heavy handle, with the one element found inside it.
                Ink(1, 1, 16, 16);
                for (var i = 0; i < 3; i++)
                {
                    var w = 3 - i;
                    Cut(1, 1 + i, w, 1); Cut(17 - w, 1 + i, w, 1);
                    Cut(1, 16 - i, w, 1); Cut(17 - w, 16 - i, w, 1);
                }
                Cut(4, 4, 10, 10);
                Ink(6, 6, 6, 6);
                for (var i = 0; i <= 5; i++) Ink(14 + i, 14 + i, 4, 4);
                break;
            case "Element Info": // An "i" built like a column on a plinth.
                Ink(B, 1, M, M);
                Ink(5, B, 10, 4);
                Ink(B, 13, M, M);
                Ink(5, 19, 14, 4);
                break;
            case "Property Value": // One solid key wired to one framed value.
                Ink(1, 1, 10, 10);
                Ink(11, 4, 7, 2);
                Ink(16, 6, 2, 7);
                Ink(13, 13, 10, 10);
                Cut(16, 16, 4, 4);
                break;
            case "Element Properties": // A schedule: header band over key and value columns.
                Ink(1, 1, 22, 7);
                foreach (var y in new[] { 10, 15, 20 }) { Ink(A, y, M, 3); Ink(B, y, 14, 3); }
                break;
            case "Element Inspector": // A steel I-section sliced by the cut plane.
                Ink(1, 1, 22, 5);
                Ink(B, 6, M, 12);
                Ink(1, 18, 22, 5);
                Cut(B, 11, M, 2);
                Ink(1, 11, M, 2);
                Ink(17, 11, M, 2);
                break;
            case "Attributes": // A spine of slots with one attribute drawn out.
                Ink(1, 1, 4, 22);
                Ink(5, 1, M, 4);
                Ink(5, 7, 18, 4);
                Ink(5, 13, M, 4);
                Ink(5, 19, M, 4);
                break;
            case "Geometry": // A solid isometric block at the crisp 2:1 pixel slope; its faces part along a Y-shaped arris.
                for (var i = 0; i <= 10; i++)
                {
                    var top = 1 + (i + 1) / 2;
                    var low = 11 - i / 2;
                    var bottom = 22 - (i + 1) / 2;
                    Ink(11 - i, top, 1, bottom - top + 1);
                    Ink(12 + i, top, 1, bottom - top + 1);
                    Cut(11 - i, low + 1, 1, 2);
                    Cut(12 + i, low + 1, 1, 2);
                }
                Cut(11, 12, 2, 11);
                break;
            case "Geometry Issues": // A broken schedule, with an emphatic fault column.
                Ink(1, 1, 14, 2); Ink(1, 1, 2, 22); Ink(1, 21, 14, 2);
                Ink(5, 6, 8, 2); Ink(5, 11, 6, 2); Ink(5, 16, 8, 2);
                Ink(18, 3, 4, 12); Ink(18, 19, 4, 4);
                break;
            case "IFC Preview": // A hard-faceted eye: three-pixel rim, square pupil.
                int[] outer = [6, 10, 14, 18, 20, 22, 22, 22], inner = [4, 8, 12, 16, 18];
                for (var i = 0; i < outer.Length; i++)
                {
                    Ink(12 - outer[i] / 2, 4 + i, outer[i], 1);
                    Ink(12 - outer[i] / 2, 19 - i, outer[i], 1);
                }
                for (var i = 0; i < inner.Length; i++)
                {
                    Cut(12 - inner[i] / 2, 7 + i, inner[i], 1);
                    Cut(12 - inner[i] / 2, 16 - i, inner[i], 1);
                }
                Ink(B, B, M, M);
                break;
            case "IFC Bake": // Formwork: a block cast into a heavy U-section mould.
                Ink(7, 1, 10, 13);
                Ink(1, 6, 4, 17);
                Ink(19, 6, 4, 17);
                Ink(5, 19, 14, 4);
                break;
            case "IFC Analytic": // A hollow L-shaped form with its centre line running through and past both ends.
                Ink(1, 4, 10, 2); Ink(1, 4, 2, 19); Ink(9, 4, 2, 11);
                Ink(1, 21, 19, 2); Ink(9, 13, 11, 2); Ink(18, 13, 2, 10);
                Ink(5, 1, 2, 18); Ink(5, 17, 18, 2);
                break;
            case "IFC IDS Check": // A requirement sheet: three framed boxes, two ticked solid, each with its rule line.
                for (var row = 0; row < 3; row++)
                {
                    var y = A + row * 8;
                    Ink(1, y, M, M);
                    if (row < 2) Ink(3, y + 2, 2, 2); else Cut(3, y + 2, 2, 2);
                    Ink(9, y + 2, row == 2 ? 8 : 14, 2);
                }
                break;
            case "IFC Clash Check": // Two hollow modules driven into each other; the overlap is solid.
                Ink(1, 1, 14, 14); Cut(4, 4, 8, 8);
                Ink(9, 9, 14, 14); Cut(12, 12, 8, 8);
                Ink(9, 9, 6, 6);
                break;
            case "Create Walls": // A wall corner in plan: two 3px-thick runs meeting at a mitred corner, with a short tee.
                Ink(1, 1, 22, 5);
                Ink(1, 1, 5, 22);
                Ink(14, 6, 3, 8);
                break;
            case "Place Openings": // A wall elevation with a door cut to the floor and a window above the sill.
                Ink(1, 1, 22, 22);
                Cut(4, 9, 6, 14);
                Cut(14, 6, 6, 6);
                break;
            case "Create Slabs": // A thick slab edge with a void cut through it.
                Ink(1, 8, 22, 8);
                Cut(9, 10, 6, 4);
                Ink(1, 18, 22, 2);
                break;
            case "Create Spaces": // A room outline with a solid tag at its centre.
                Ink(1, 1, 22, 3); Ink(1, 20, 22, 3); Ink(1, 1, 3, 22); Ink(20, 1, 3, 22);
                Ink(B, B, M, M);
                break;
            case "Create Roof": // A stepped gable over a solid eave band.
                for (var i = 0; i < 11; i++) Ink(11 - i, 2 + i, 2 + 2 * i, 1);
                Ink(1, 13, 22, 3);
                Ink(4, 18, 3, 5); Ink(17, 18, 3, 5);
                break;
            case "From Rhino": // A wire arrow driving into a recessed element module.
                Ink(11, 3, 12, 18); Cut(14, 6, 6, 12); Ink(16, 10, 2, 4);
                Ink(1, 11, 8, 2);
                Ink(6, 8, 2, 8);
                break;
            case "SlopIfc": // An S stencilled out of a solid plate.
                Ink(1, 1, 22, 22);
                Cut(4, 4, 16, 4);
                Cut(4, 8, 4, 2);
                Cut(4, 10, 16, 4);
                Cut(16, 14, 4, 2);
                Cut(4, 16, 16, 4);
                break;
            default:
                throw new ArgumentOutOfRangeException(nameof(name), name, "No icon is drawn for this name.");
        }
    }

    // A hard, opaque white edge keeps the silhouette on dark canvases and stays quiet on light ones.
    // Any pocket it seals off is filled too, so stencils and rooms read as white rather than as a doubled outline.
    private static void Keyline(Bitmap bitmap)
    {
        var edge = Color.White;
        bool IsInk(int x, int y) => x is >= 0 and < 24 && y is >= 0 and < 24 && bitmap.GetPixel(x, y).ToArgb() == Color.Black.ToArgb();
        var outline = new List<Point>();
        for (var y = 0; y < 24; y++)
            for (var x = 0; x < 24; x++)
                if (!IsInk(x, y) && Enumerable.Range(-1, 3).Any(dy => Enumerable.Range(-1, 3).Any(dx => IsInk(x + dx, y + dy))))
                    outline.Add(new Point(x, y));
        foreach (var p in outline) bitmap.SetPixel(p.X, p.Y, edge);

        var open = new bool[24, 24];
        var pending = new Stack<Point>();
        for (var i = 0; i < 24; i++) { pending.Push(new(i, 0)); pending.Push(new(i, 23)); pending.Push(new(0, i)); pending.Push(new(23, i)); }
        while (pending.TryPop(out var p))
        {
            if (p.X is < 0 or > 23 || p.Y is < 0 or > 23 || open[p.X, p.Y] || bitmap.GetPixel(p.X, p.Y).A != 0) continue;
            open[p.X, p.Y] = true;
            pending.Push(new(p.X + 1, p.Y)); pending.Push(new(p.X - 1, p.Y)); pending.Push(new(p.X, p.Y + 1)); pending.Push(new(p.X, p.Y - 1));
        }
        for (var y = 0; y < 24; y++)
            for (var x = 0; x < 24; x++)
                if (!open[x, y] && bitmap.GetPixel(x, y).A == 0)
                    bitmap.SetPixel(x, y, edge);
    }
}
