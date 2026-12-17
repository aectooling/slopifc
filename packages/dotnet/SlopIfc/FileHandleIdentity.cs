using System.IO.MemoryMappedFiles;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Text;
using Microsoft.Win32.SafeHandles;

namespace SlopIfc;

/// <summary>The identity of an open file, read from its handle rather than a path: Windows'
/// <c>FILE_ID_INFO</c> (volume serial number and 128-bit file ID, the same 24 bytes the native
/// coordinator keys entries by) and the handle's final path. Null where the platform or provider
/// gives none.</summary>
internal static partial class FileHandleIdentity
{
    [StructLayout(LayoutKind.Sequential)]
    private unsafe struct FileIdInfo { public ulong VolumeSerialNumber; public fixed byte FileId[16]; }

    [LibraryImport("kernel32", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static unsafe partial bool GetFileInformationByHandleEx(SafeFileHandle file, int fileInformationClass, void* information, uint size);

    [LibraryImport("kernel32", EntryPoint = "GetFinalPathNameByHandleW", SetLastError = true)]
    private static unsafe partial uint GetFinalPathNameByHandle(SafeFileHandle file, char* path, uint length, uint flags);

    /// <summary>Volume serial number (little-endian) followed by the 16-byte file ID.</summary>
    internal static unsafe byte[]? Of(SafeFileHandle handle)
    {
        if (!OperatingSystem.IsWindows()) return null;
        FileIdInfo info;
        if (!GetFileInformationByHandleEx(handle, 18, &info, (uint)sizeof(FileIdInfo))) return null; // FileIdInfo
        var bytes = new byte[24];
        BitConverter.TryWriteBytes(bytes.AsSpan(0, 8), info.VolumeSerialNumber);
        new ReadOnlySpan<byte>(info.FileId, 16).CopyTo(bytes.AsSpan(8));
        return bytes.AsSpan(8).IndexOfAnyExcept((byte)0) < 0 ? null : bytes;
    }

    /// <summary>The handle's final path with a DOS volume name (`\\?\C:\…` or `\\?\UNC\…`), or null
    /// when the volume has no DOS name or the platform gives none.</summary>
    internal static string? FinalPath(SafeFileHandle handle) => FinalPath(handle, 0); // VOLUME_NAME_DOS

    private static unsafe string? FinalPath(SafeFileHandle handle, uint flags)
    {
        if (!OperatingSystem.IsWindows()) return null;
        var buffer = new char[1024];
        for (var attempt = 0; attempt < 2; attempt++)
        {
            uint length;
            fixed (char* p = buffer) length = GetFinalPathNameByHandle(handle, p, (uint)buffer.Length, flags);
            if (length == 0) return null;
            if (length < buffer.Length) return new string(buffer, 0, (int)length);
            buffer = new char[length + 1];
        }
        return null;
    }

    [LibraryImport("kernel32", EntryPoint = "GetDriveTypeW", StringMarshalling = StringMarshalling.Utf16)]
    private static partial uint GetDriveType(string root);

    [LibraryImport("kernel32", EntryPoint = "GetShortPathNameW", StringMarshalling = StringMarshalling.Utf16, SetLastError = true)]
    private static unsafe partial uint GetShortPathName(string path, char* shortPath, uint length);

    private const uint DriveFixed = 3;

    /// <summary>Whether the handle's file is on a local fixed disk: the volume of its final path,
    /// named by GUID (`\\?\Volume{…}\`), so a folder mount or SUBST drive reports the volume that
    /// holds the file. Network files have no volume GUID and are not fixed. False off Windows.</summary>
    internal static bool OnFixedDisk(SafeFileHandle handle)
    {
        if (!OperatingSystem.IsWindows()) return false;
        if (FinalPath(handle, 1) is not { } final) return false; // VOLUME_NAME_GUID
        const string prefix = @"\\?\Volume{";
        if (!final.StartsWith(prefix, StringComparison.OrdinalIgnoreCase)) return false;
        var close = final.IndexOf("}\\", prefix.Length, StringComparison.Ordinal);
        return close > 0 && GetDriveType(final[..(close + 2)]) == DriveFixed;
    }

    /// <summary>The short (8.3) spelling of an existing path, or null when it has none or the
    /// platform gives none.</summary>
    internal static unsafe string? ShortPath(string path)
    {
        if (!OperatingSystem.IsWindows()) return null;
        var buffer = new char[path.Length + 16];
        for (var attempt = 0; attempt < 2; attempt++)
        {
            uint length;
            fixed (char* p = buffer) length = GetShortPathName(path, p, (uint)buffer.Length);
            if (length == 0) return null;
            if (length < buffer.Length) return new string(buffer, 0, (int)length);
            buffer = new char[length + 1];
        }
        return null;
    }
}

/// <summary>How <see cref="IfcModel.OpenHeld"/> read the file.</summary>
internal enum HeldRead { Mapped, Buffered }

public sealed partial class IfcModel
{
    /// <summary>Parses the bytes of an already open file and returns the SHA-256 of exactly those
    /// bytes. Whatever a path names later, the model, its digest and the handle's identity
    /// describe one file. See <see cref="HeldBytes"/> for how the bytes are read.</summary>
    internal static unsafe IfcModel OpenHeld(FileStream source, out byte[] sha256, out HeldRead read) =>
        HeldBytes.Open(source, (data, length) =>
        {
            Native.Check(Native.OpenBytes((byte*)data, (ulong)length, out var handle)); // Native copies the bytes.
            return new IfcModel(handle);
        }, out sha256, out read);
}

public sealed partial class IfcEditBase
{
    /// <summary>Opens and freezes the bytes of an already open file, as <see cref="IfcModel.OpenHeld"/>
    /// reads them, without an eager reader: the base holds the only parsed copy of the source.</summary>
    internal static unsafe IfcEditBase OpenHeld(FileStream source, out byte[] sha256, out HeldRead read,
        IfcEditBaseOptions? options = null, CancellationToken cancellationToken = default) =>
        HeldBytes.Open(source, (data, length) => Open((byte*)data, (ulong)length, fromPath: false, options, cancellationToken),
            out sha256, out read);
}

/// <summary>Reads the bytes of an already open file for a parser and hashes exactly those bytes.
/// <list type="bullet">
/// <item>On a local fixed disk the bytes are a read-only mapping of the handle; mapped pages
/// are file-backed, so they do not count as private commit. A hardware read failure while the
/// file is mapped (EXCEPTION_IN_PAGE_ERROR) cannot be caught and ends the process.</item>
/// <item>On a removable, network or unknown volume, a mapped read fault would end the process
/// on a disconnect, so the same handle is read into a native buffer instead, and a failing
/// read is an ordinary <see cref="IOException"/>.</item>
/// </list>
/// The opener must copy what it keeps: the bytes are released when it returns.</summary>
internal static class HeldBytes
{
    internal delegate T Opener<T>(nint data, long length);

    internal static unsafe T Open<T>(FileStream source, Opener<T> open, out byte[] sha256, out HeldRead read) where T : IDisposable
    {
        ArgumentNullException.ThrowIfNull(source);
        var length = source.Length;
        if (length == 0)
        {
            read = HeldRead.Buffered;
            sha256 = SHA256.HashData(ReadOnlySpan<byte>.Empty);
            byte empty = 0;
            return open((nint)(&empty), 0);
        }
        if (FileHandleIdentity.OnFixedDisk(source.SafeFileHandle))
        {
            read = HeldRead.Mapped;
            using var map = MemoryMappedFile.CreateFromFile(source, null, 0, MemoryMappedFileAccess.Read, HandleInheritability.None, leaveOpen: true);
            using var view = map.CreateViewAccessor(0, 0, MemoryMappedFileAccess.Read);
            byte* pointer = null;
            view.SafeMemoryMappedViewHandle.AcquirePointer(ref pointer);
            try { return OpenAndHash(pointer + view.PointerOffset, length, open, out sha256); }
            finally { view.SafeMemoryMappedViewHandle.ReleasePointer(); }
        }
        read = HeldRead.Buffered;
        var buffer = (byte*)NativeMemory.Alloc((nuint)length);
        try
        {
            for (long offset = 0; offset < length;)
            {
                var count = RandomAccess.Read(source.SafeFileHandle,
                    new Span<byte>(buffer + offset, (int)Math.Min(1 << 26, length - offset)), offset);
                if (count == 0) throw new IOException("The IFC source ended before its length while it was read.");
                offset += count;
            }
            return OpenAndHash(buffer, length, open, out sha256);
        }
        finally { NativeMemory.Free(buffer); }
    }

    private static unsafe T OpenAndHash<T>(byte* data, long length, Opener<T> open, out byte[] sha256) where T : IDisposable
    {
        var model = open((nint)data, length);
        try
        {
            using var hash = IncrementalHash.CreateHash(HashAlgorithmName.SHA256);
            for (long offset = 0; offset < length; offset += int.MaxValue / 2)
                hash.AppendData(new ReadOnlySpan<byte>(data + offset, (int)Math.Min(int.MaxValue / 2, length - offset)));
            sha256 = hash.GetHashAndReset();
            return model;
        }
        catch { model.Dispose(); throw; }
    }
}
