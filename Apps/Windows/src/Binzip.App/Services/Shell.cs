// SPDX-License-Identifier: MIT
// Binzip for Windows - opening files and showing them in Explorer.

using System.Diagnostics;
using System.Runtime.InteropServices;

namespace Binzip.App.Services;

public static partial class Shell
{
    [DllImport("shell32.dll", CharSet = CharSet.Unicode)]
    static extern int SHParseDisplayName(string name, IntPtr bindingContext, out IntPtr pidl, uint sfgaoIn, out uint psfgaoOut);

    [DllImport("shell32.dll")]
    static extern int SHOpenFolderAndSelectItems(IntPtr pidlFolder, uint cidl, IntPtr[] apidl, uint flags);

    [DllImport("ole32.dll")]
    static extern void CoTaskMemFree(IntPtr pv);

    /// <summary>Opens Explorer with the item selected (or the folder itself when it is a folder to show).</summary>
    public static void ShowInExplorer(string path, bool selectItem = true)
    {
        try
        {
            if (Directory.Exists(path) && !selectItem)
            {
                Process.Start(new ProcessStartInfo("explorer.exe", $"\"{path}\"") { UseShellExecute = true });
                return;
            }
            var folder = Path.GetDirectoryName(path);
            if (folder == null) return;
            if (SHParseDisplayName(folder, IntPtr.Zero, out var pidlFolder, 0, out _) != 0) return;
            try
            {
                if (SHParseDisplayName(path, IntPtr.Zero, out var pidlItem, 0, out _) != 0) return;
                try { SHOpenFolderAndSelectItems(pidlFolder, 1, [pidlItem], 0); }
                finally { CoTaskMemFree(pidlItem); }
            }
            finally { CoTaskMemFree(pidlFolder); }
        }
        catch (Exception) { }
    }

    /// <summary>Selects several items that live in one folder.</summary>
    public static void ShowInExplorer(IReadOnlyList<string> paths)
    {
        if (paths.Count == 0) return;
        if (paths.Count == 1) { ShowInExplorer(paths[0]); return; }
        var folder = Path.GetDirectoryName(paths[0]);
        if (folder == null) return;
        if (SHParseDisplayName(folder, IntPtr.Zero, out var pidlFolder, 0, out _) != 0) return;
        var items = new List<IntPtr>();
        try
        {
            foreach (var p in paths)
                if (SHParseDisplayName(p, IntPtr.Zero, out var pidl, 0, out _) == 0) items.Add(pidl);
            SHOpenFolderAndSelectItems(pidlFolder, (uint)items.Count, items.ToArray(), 0);
        }
        finally
        {
            foreach (var i in items) CoTaskMemFree(i);
            CoTaskMemFree(pidlFolder);
        }
    }

    public static void Open(string path)
    {
        try { Process.Start(new ProcessStartInfo(path) { UseShellExecute = true }); }
        catch (Exception) { }
    }

    public static void OpenUrl(string url) => Open(url);
}
