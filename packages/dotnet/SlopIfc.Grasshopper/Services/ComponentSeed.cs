using System.Security.Cryptography;
using System.Text;
using System.Windows.Forms;
using GH_IO.Serialization;
using Grasshopper.Kernel;

namespace SlopIfc.Grasshopper.Services;

/// <summary>A component's persisted 16-byte seed of new GlobalIds: drawn when the component is created,
/// saved with the definition, and drawn again by Reset seed or for a pasted copy.</summary>
internal sealed class ComponentSeed
{
    private const string Key = "Seed";
    internal byte[] Bytes { get; private set; } = RandomNumberGenerator.GetBytes(16);
    internal string Hex => Convert.ToHexString(Bytes).ToLowerInvariant();
    /// <summary>The saved seed could not be read and a new one was drawn; cleared by Reset seed.</summary>
    internal bool Redrawn { get; private set; }
    internal const string RedrawnWarning = "The saved seed was unreadable, so a new one was drawn: created GlobalIds differ from the saved definition's.";

    internal void Reset()
    {
        Bytes = RandomNumberGenerator.GetBytes(16);
        Redrawn = false;
    }

    internal void Write(GH_IWriter writer) => writer.SetString(Key, Hex);

    internal void Read(GH_IReader reader)
    {
        if (!reader.ItemExists(Key)) return;
        var text = reader.GetString(Key);
        Redrawn = !(text is { Length: 32 } && text.All(Uri.IsHexDigit));
        Bytes = Redrawn ? RandomNumberGenerator.GetBytes(16) : Convert.FromHexString(text);
    }

    /// <summary>Adds Reset seed to <paramref name="owner"/>'s menu.</summary>
    internal void AppendMenu(GH_Component owner, ToolStripDropDown menu, string tip) =>
        GH_DocumentObject.Menu_AppendItem(menu, "Reset seed", (_, _) =>
        {
            owner.RecordUndoEvent("Reset seed");
            Reset();
            owner.ExpireSolution(true);
        }).ToolTipText = tip;

    /// <summary>A Seed input's text: 32 hex digits, else any text, hashed.</summary>
    internal static byte[] Parse(string text)
    {
        var trimmed = text.Trim();
        if (trimmed.Length == 32 && trimmed.All(Uri.IsHexDigit)) return Convert.FromHexString(trimmed);
        return SHA256.HashData(Encoding.UTF8.GetBytes(text))[..16];
    }
}
