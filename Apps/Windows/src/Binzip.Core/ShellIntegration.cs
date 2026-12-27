// SPDX-License-Identifier: MIT
// Binzip for Windows - Explorer integration in HKEY_CURRENT_USER (no administrator rights):
//  * archives:        right-click › "Extract with Binzip" › smart / here / to folder / open
//  * files & folders: right-click › "Compress with Binzip" › to ZIP / to 7Z / new archive…
//  * "Open with" entries for every readable archive type (ProgID Binzip.Archive)
// On Windows 11 these appear under "Show more options" (classic menu).

using System.Runtime.InteropServices;
using Binzip.Engine;
using Microsoft.Win32;

namespace Binzip.Core;

public static partial class ShellIntegration
{
    const string Classes = @"Software\Classes";
    const string ProgId = "Binzip.Archive";

    public static string ExePath => Environment.ProcessPath ?? "Binzip.exe";

    static void Set(string path, string? name, string value)
    {
        using var key = Registry.CurrentUser.CreateSubKey(path, true);
        key.SetValue(name ?? "", value, RegistryValueKind.String);
    }

    static void DeleteTree(string path)
    {
        try { Registry.CurrentUser.DeleteSubKeyTree(path, false); } catch { }
    }

    static string Command(string? verb)
    {
        var exe = $"\"{ExePath}\"";
        return verb != null ? $"{exe} {verb} \"%1\"" : $"{exe} \"%1\"";
    }

    public static bool IsRegistered
    {
        get
        {
            using var key = Registry.CurrentUser.OpenSubKey($@"{Classes}\{ProgId}\shell\open\command");
            return key?.GetValue("") is string s && s.Contains(ExePath, StringComparison.OrdinalIgnoreCase);
        }
    }

    public static void Register()
    {
        var exe = ExePath;
        var icon = $"\"{exe}\",0";

        // ProgID used for "Open with" / default app
        Set($@"{Classes}\{ProgId}", null, Strings.T("Archives") + " (Binzip)");
        Set($@"{Classes}\{ProgId}", "FriendlyTypeName", Strings.T("Archives") + " (Binzip)");
        var docIcon = Path.Combine(Path.GetDirectoryName(exe) ?? "", "Assets", "Archive.ico");
        var archiveIcon = File.Exists(docIcon) ? $"\"{docIcon}\",0" : icon;
        Set($@"{Classes}\{ProgId}\DefaultIcon", null, archiveIcon);
        Set($@"{Classes}\{ProgId}\shell\open\command", null, Command(null));

        // Registered application (shows up in Default Apps settings)
        Set(@"Software\Binzip\Capabilities", "ApplicationName", "Binzip");
        Set(@"Software\Binzip\Capabilities", "ApplicationDescription", Strings.T("Archive manager for Windows"));
        Set(@"Software\RegisteredApplications", "Binzip", @"Software\Binzip\Capabilities");
        Set($@"{Classes}\Applications\Binzip.exe\shell\open\command", null, Command(null));
        Set($@"{Classes}\Applications\Binzip.exe", "FriendlyAppName", "Binzip");
        // Choosing the executable through "Open with" can use Applications\Binzip.exe
        // instead of Binzip.Archive; both need the archive document icon.
        Set($@"{Classes}\Applications\Binzip.exe\DefaultIcon", null, archiveIcon);

        foreach (var ext in SupportedFormats.Readable)
        {
            Set($@"{Classes}\.{ext}\OpenWithProgids", ProgId, "");
            Set(@"Software\Binzip\Capabilities\FileAssociations", "." + ext, ProgId);
            Set($@"{Classes}\Applications\Binzip.exe\SupportedTypes", "." + ext, "");
            var b = $@"{Classes}\SystemFileAssociations\.{ext}\shell\Binzip";
            Set(b, "MUIVerb", Strings.T("Extract with Binzip"));
            Set(b, "Icon", icon);
            Set(b, "SubCommands", "");
            (string Key, string Title, string? Verb)[] items =
            [
                ("1smart", Strings.T("Extract Here (Smart)"), "--extract-smart"),
                ("2here", Strings.T("Extract Here"), "--extract-here"),
                ("3folder", Strings.T("Extract to Folder (Smart)"), "--extract-folder"),
                ("4to", Strings.T("Extract to…"), "--extract-to"),
                ("5open", Strings.T("Open Archive"), null),
            ];
            foreach (var (key, title, verb) in items)
            {
                Set($@"{b}\shell\{key}", "MUIVerb", title);
                Set($@"{b}\shell\{key}\command", null, Command(verb));
            }
        }

        foreach (var target in new[] { "*", "Directory" })
        {
            var b = $@"{Classes}\{target}\shell\BinzipCompress";
            Set(b, "MUIVerb", Strings.T("Compress with Binzip"));
            Set(b, "Icon", icon);
            Set(b, "SubCommands", "");
            Set($@"{b}\shell\1zip", "MUIVerb", Strings.T("Compress to ZIP"));
            Set($@"{b}\shell\1zip\command", null, Command("--compress-zip"));
            Set($@"{b}\shell\2seven", "MUIVerb", Strings.T("Compress to 7Z"));
            Set($@"{b}\shell\2seven\command", null, Command("--compress-7z"));
            Set($@"{b}\shell\3dialog", "MUIVerb", Strings.T("New Archive…"));
            Set($@"{b}\shell\3dialog\command", null, Command("--compress"));
        }
        NotifyShell();
    }

    public static void Unregister()
    {
        DeleteTree($@"{Classes}\{ProgId}");
        DeleteTree(@"Software\Binzip\Capabilities");
        DeleteTree($@"{Classes}\Applications\Binzip.exe");
        try
        {
            using var reg = Registry.CurrentUser.OpenSubKey(@"Software\RegisteredApplications", true);
            reg?.DeleteValue("Binzip", false);
        }
        catch { }
        foreach (var ext in SupportedFormats.Readable)
        {
            DeleteTree($@"{Classes}\SystemFileAssociations\.{ext}\shell\Binzip");
            try
            {
                using var key = Registry.CurrentUser.OpenSubKey($@"{Classes}\.{ext}\OpenWithProgids", true);
                key?.DeleteValue(ProgId, false);
            }
            catch { }
        }
        DeleteTree($@"{Classes}\*\shell\BinzipCompress");
        DeleteTree($@"{Classes}\Directory\shell\BinzipCompress");
        NotifyShell();
    }

    static void NotifyShell() => SHChangeNotify(0x08000000, 0, IntPtr.Zero, IntPtr.Zero); // SHCNE_ASSOCCHANGED

    [LibraryImport("shell32.dll")]
    private static partial void SHChangeNotify(int eventId, uint flags, IntPtr item1, IntPtr item2);
}
