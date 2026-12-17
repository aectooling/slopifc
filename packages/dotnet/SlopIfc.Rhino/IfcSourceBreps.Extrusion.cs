using Rhino.Geometry;

namespace SlopIfc.Rhino;

internal sealed partial class IfcSourceBreps
{
    // Shared by source Breps and owned analytic records. Callers supply loops and tolerance
    // in the same coordinate system; no sampling, plane fitting or hole filling.
    internal static Brep ExtrudeLoops(IReadOnlyList<Curve> loops, Vector3d sweep, double tolerance, Action check, bool allowDisconnected = false)
    {
        var parts = new List<Brep>(); var tops = new List<Curve>();
        try
        {
            foreach (var loop in loops) { check(); var top = loop.DuplicateCurve(); tops.Add(top); top.Translate(sweep); }
            foreach (var capLoops in new[] { loops, tops })
            {
                check();
                var caps = Brep.CreatePlanarBreps(capLoops, tolerance);
                if (caps is null || caps.Length == 0) throw IfcSourceReader.Unsupported("extrusion cap failed");
                parts.AddRange(caps);
            }
            foreach (var loop in loops)
            {
                var segments = loop.DuplicateSegments();
                try
                {
                    foreach (var segment in segments)
                    {
                        check(); using var surface = Surface.CreateExtrusion(segment, sweep);
                        parts.Add(surface?.ToBrep() ?? throw IfcSourceReader.Unsupported("extrusion side failed"));
                    }
                }
                finally { foreach (var segment in segments) segment.Dispose(); }
            }
            check(); var joined = Brep.JoinBreps(parts, tolerance);
            if (joined is null || joined.Length == 0 || (!allowDisconnected && joined.Length != 1) || joined.Any(b => !b.IsSolid || !b.IsValid))
            {
                if (joined is not null) foreach (var b in joined) b.Dispose();
                throw IfcSourceReader.Unsupported("extrusion is not a closed Brep");
            }
            try
            {
                var result = Merge(joined);
                Outward(result); return result;
            }
            finally { foreach (var b in joined) b.Dispose(); }
        }
        finally { foreach (var b in parts) b.Dispose(); foreach (var c in tops) c.Dispose(); }
    }
}
