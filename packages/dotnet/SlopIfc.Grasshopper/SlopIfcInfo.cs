using Grasshopper.Kernel;
using System.Reflection;

namespace SlopIfc.Grasshopper;

public sealed class SlopIfcInfo : GH_AssemblyInfo
{
    public override string Name => "SlopIfc";
    public override System.Drawing.Bitmap Icon => Services.ComponentIcons.Get("SlopIfc");
    public override string Description => "Native IFC read, immutable edit, diff, validation, IDS 1.0, clash detection and BIM/Rhino authoring for Grasshopper.";
    public override Guid Id => new("b18f1d3e-19b4-4c19-924b-1e355df73f1c");
    public override string AuthorName => "aectooling by tomoS";
    public override string AuthorContact => "https://github.com/aectooling/slopifc-public";
    public override string AssemblyVersion => typeof(SlopIfcInfo).Assembly
        .GetCustomAttribute<AssemblyInformationalVersionAttribute>()!.InformationalVersion.Split('+')[0];
}
