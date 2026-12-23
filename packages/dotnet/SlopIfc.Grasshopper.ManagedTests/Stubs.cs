// The parts of Grasshopper that the session layer names.
namespace GH_IO.Serialization { public interface GH_IWriter { } public interface GH_IReader { } }
namespace Grasshopper.Kernel
{
    public enum GH_ParamAccess { item, list, tree }
    public enum GH_RuntimeMessageLevel { Blank, Remark, Warning, Error }
#pragma warning disable CS9113
    public abstract class GH_Param<T>(string name, string nickname, string description, string category, string subcategory, GH_ParamAccess access)
    {
        public abstract Guid ComponentGuid { get; }
        protected virtual System.Drawing.Bitmap Icon => null!;
    }
#pragma warning restore CS9113
}
namespace Grasshopper.Kernel.Types
{
    public interface IGH_Goo { bool IsValid { get; } string IsValidWhyNot { get; } string TypeName { get; } string TypeDescription { get; } IGH_Goo Duplicate(); object? ScriptVariable(); }
    public abstract class GH_Goo<T> : IGH_Goo
    {
        public virtual T Value { get; set; } = default!;
        public abstract bool IsValid { get; }
        public virtual string IsValidWhyNot => "";
        public abstract string TypeName { get; }
        public abstract string TypeDescription { get; }
        public abstract IGH_Goo Duplicate();
        public virtual object? ScriptVariable() => Value;
        public virtual bool CastTo<Q>(ref Q target) => false;
        public virtual bool CastFrom(object source) => false;
        public override string ToString() => Value?.ToString() ?? "null";
    }
    public abstract class Plain<T> : GH_Goo<T>
    {
        public override bool IsValid => true;
        public override string TypeName => typeof(T).Name;
        public override string TypeDescription => "";
        public override IGH_Goo Duplicate() => (IGH_Goo)MemberwiseClone();
    }
    public class GH_String : Plain<string> { public GH_String() { } public GH_String(string? value) => Value = value!; }
    public class GH_Number : Plain<double> { public GH_Number() { } public GH_Number(double value) => Value = value; }
    public class GH_Integer : Plain<int> { public GH_Integer() { } public GH_Integer(int value) => Value = value; }
    public class GH_Boolean : Plain<bool> { public GH_Boolean() { } public GH_Boolean(bool value) => Value = value; }
    public class GH_ObjectWrapper : Plain<object> { }
}
namespace SlopIfc.Rhino
{
    public sealed record BestEffortBrepResult(global::Rhino.Geometry.Brep? Brep, string Status) { public bool VerifiedWithFinerWitness { get; init; } }
    // Rhino3dm has no Unweld; the meshes here keep their shared corners.
    internal static class RhinoOnly { internal static void Unweld(this global::Rhino.Geometry.Mesh mesh, double angle, bool modifyNormals) { } }
}
namespace SlopIfc.Grasshopper.Services
{
    internal static class ComponentIcons { internal static System.Drawing.Bitmap Get(string name) => null!; }
    public static class BakeAttributes { public static BakeMetadata[] Capture(IReadOnlyList<Types.ElementReference> elements, CancellationToken token) => throw new NotSupportedException(); }
    public sealed record BakeMetadata(Types.ElementReference Element, string GlobalId, string Storey, ulong? StoreyId, string ObjectName, string LayerPath,
        System.Drawing.Color[] LayerColors, IReadOnlyDictionary<string, string> UserText);
    // From ModelAuthoring.cs, which needs RhinoCommon.
    public sealed partial class ModelSession { public bool IsVirtual => source.Virtual; internal string DisplayName => Path; internal IfcModel EagerModel => source.Eager; }
}
