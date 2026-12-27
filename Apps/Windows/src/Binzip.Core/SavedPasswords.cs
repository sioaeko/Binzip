// SPDX-License-Identifier: MIT
// Binzip for Windows - the password manager: passwords the user chose to keep, tried before
// Binzip asks for one. Stored in %APPDATA%\Binzip\passwords.dat, encrypted with DPAPI so only
// this Windows account can read them.

using System.Runtime.InteropServices;
using System.Text;
using System.Text.Json;

namespace Binzip.Core;

public static class SavedPasswords
{
    const int Limit = 50;
    static readonly object Lock = new();

    static string FilePath => Path.Combine(Path.GetDirectoryName(Settings.FilePath)!, "passwords.dat");

    /// <summary>Saved passwords, most recently used first.</summary>
    public static List<string> All
    {
        get
        {
            lock (Lock)
            {
                try
                {
                    if (!File.Exists(FilePath)) return [];
                    var plain = Unprotect(File.ReadAllBytes(FilePath));
                    return JsonSerializer.Deserialize<List<string>>(plain) ?? [];
                }
                catch (Exception e) when (e is IOException or JsonException or UnauthorizedAccessException or CryptographicFailure) { return []; }
            }
        }
    }

    /// <summary>What jobs try before asking: the saved passwords, unless the user turned that off.</summary>
    public static IReadOnlyList<string> ForJobs => Settings.Shared.TrySavedPasswords ? All : [];

    /// <summary>Keeps <paramref name="password"/> (moved to the front if it was saved already).</summary>
    public static void Add(string password)
    {
        if (string.IsNullOrEmpty(password)) return;
        var list = All;
        list.Remove(password);
        list.Insert(0, password);
        if (list.Count > Limit) list.RemoveRange(Limit, list.Count - Limit);
        Write(list);
    }

    public static void Remove(string password)
    {
        var list = All;
        if (list.Remove(password)) Write(list);
    }

    public static void Clear() => Write([]);

    static void Write(List<string> list)
    {
        lock (Lock)
        {
            try
            {
                Directory.CreateDirectory(Path.GetDirectoryName(FilePath)!);
                if (list.Count == 0) { File.Delete(FilePath); return; }
                File.WriteAllBytes(FilePath, Protect(JsonSerializer.SerializeToUtf8Bytes(list)));
            }
            catch (Exception e) when (e is IOException or UnauthorizedAccessException or CryptographicFailure) { }
        }
    }

    // MARK: DPAPI (CryptProtectData, current user scope)

    sealed class CryptographicFailure(string message) : Exception(message);

    [StructLayout(LayoutKind.Sequential)]
    struct DataBlob
    {
        public int Size;
        public IntPtr Data;
    }

    [DllImport("crypt32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    static extern bool CryptProtectData(ref DataBlob input, string? description, IntPtr entropy, IntPtr reserved, IntPtr prompt, int flags, out DataBlob output);

    [DllImport("crypt32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    static extern bool CryptUnprotectData(ref DataBlob input, IntPtr description, IntPtr entropy, IntPtr reserved, IntPtr prompt, int flags, out DataBlob output);

    const int UiForbidden = 0x1;
    static readonly byte[] Entropy = Encoding.UTF8.GetBytes("Binzip saved passwords");

    static byte[] Protect(byte[] data) => Transform(data, protect: true);

    static byte[] Unprotect(byte[] data) => Transform(data, protect: false);

    static byte[] Transform(byte[] data, bool protect)
    {
        var input = GCHandle.Alloc(data, GCHandleType.Pinned);
        var entropy = GCHandle.Alloc(Entropy, GCHandleType.Pinned);
        try
        {
            var inBlob = new DataBlob { Size = data.Length, Data = input.AddrOfPinnedObject() };
            var entropyBlob = new DataBlob { Size = Entropy.Length, Data = entropy.AddrOfPinnedObject() };
            var entropyPtr = Marshal.AllocHGlobal(Marshal.SizeOf<DataBlob>());
            try
            {
                Marshal.StructureToPtr(entropyBlob, entropyPtr, false);
                bool ok = protect
                    ? CryptProtectData(ref inBlob, "Binzip", entropyPtr, IntPtr.Zero, IntPtr.Zero, UiForbidden, out var outBlob)
                    : CryptUnprotectData(ref inBlob, IntPtr.Zero, entropyPtr, IntPtr.Zero, IntPtr.Zero, UiForbidden, out outBlob);
                if (!ok) throw new CryptographicFailure($"DPAPI error {Marshal.GetLastWin32Error()}");
                try
                {
                    var result = new byte[outBlob.Size];
                    Marshal.Copy(outBlob.Data, result, 0, outBlob.Size);
                    return result;
                }
                finally { LocalFree(outBlob.Data); }
            }
            finally { Marshal.FreeHGlobal(entropyPtr); }
        }
        finally
        {
            input.Free();
            entropy.Free();
        }
    }

    [DllImport("kernel32.dll")]
    static extern IntPtr LocalFree(IntPtr mem);
}
