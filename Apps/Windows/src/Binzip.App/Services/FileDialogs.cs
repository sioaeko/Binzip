// SPDX-License-Identifier: MIT
// Binzip for Windows - the common item dialog (IFileOpenDialog) for picking files and
// folders. It allows several folders at once, which the WinRT pickers do not.

using System.Runtime.InteropServices;
using Binzip.Engine;
using Binzip.Core;

namespace Binzip.App.Services;

public static class FileDialogs
{
    [ComImport, Guid("DC1C5A9C-E88A-4dde-A5A1-60F82A20AEF7")]
    class FileOpenDialogRCW { }

    [ComImport, Guid("43826D1E-E718-42EE-BC55-A1E261C37BFE"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    interface IShellItem
    {
        void BindToHandler(IntPtr pbc, ref Guid bhid, ref Guid riid, out IntPtr ppv);
        void GetParent(out IShellItem ppsi);
        void GetDisplayName(uint sigdnName, [MarshalAs(UnmanagedType.LPWStr)] out string ppszName);
        void GetAttributes(uint sfgaoMask, out uint psfgaoAttribs);
        void Compare(IShellItem psi, uint hint, out int piOrder);
    }

    [ComImport, Guid("B63EA76D-1F85-456F-A19C-48159EFA858B"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    interface IShellItemArray
    {
        void BindToHandler(IntPtr pbc, ref Guid bhid, ref Guid riid, out IntPtr ppvOut);
        void GetPropertyStore(int flags, ref Guid riid, out IntPtr ppv);
        void GetPropertyDescriptionList(IntPtr keyType, ref Guid riid, out IntPtr ppv);
        void GetAttributes(int attribFlags, uint sfgaoMask, out uint psfgaoAttribs);
        void GetCount(out uint pdwNumItems);
        void GetItemAt(uint dwIndex, out IShellItem ppsi);
        void EnumItems(out IntPtr ppenumShellItems);
    }

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    struct COMDLG_FILTERSPEC
    {
        [MarshalAs(UnmanagedType.LPWStr)] public string pszName;
        [MarshalAs(UnmanagedType.LPWStr)] public string pszSpec;
    }

    [ComImport, Guid("d57c7288-d4ad-4768-be02-9d969532d960"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    interface IFileOpenDialog
    {
        [PreserveSig] int Show(IntPtr parent);
        void SetFileTypes(uint cFileTypes, [MarshalAs(UnmanagedType.LPArray)] COMDLG_FILTERSPEC[] rgFilterSpec);
        void SetFileTypeIndex(uint iFileType);
        void GetFileTypeIndex(out uint piFileType);
        void Advise(IntPtr pfde, out uint pdwCookie);
        void Unadvise(uint dwCookie);
        void SetOptions(uint fos);
        void GetOptions(out uint pfos);
        void SetDefaultFolder(IShellItem psi);
        void SetFolder(IShellItem psi);
        void GetFolder(out IShellItem ppsi);
        void GetCurrentSelection(out IShellItem ppsi);
        void SetFileName([MarshalAs(UnmanagedType.LPWStr)] string pszName);
        void GetFileName([MarshalAs(UnmanagedType.LPWStr)] out string pszName);
        void SetTitle([MarshalAs(UnmanagedType.LPWStr)] string pszTitle);
        void SetOkButtonLabel([MarshalAs(UnmanagedType.LPWStr)] string pszText);
        void SetFileNameLabel([MarshalAs(UnmanagedType.LPWStr)] string pszLabel);
        void GetResult(out IShellItem ppsi);
        void AddPlace(IShellItem psi, int fdap);
        void SetDefaultExtension([MarshalAs(UnmanagedType.LPWStr)] string pszDefaultExtension);
        void Close(int hr);
        void SetClientGuid(ref Guid guid);
        void ClearClientData();
        void SetFilter(IntPtr pFilter);
        void GetResults(out IShellItemArray ppenum);
        void GetSelectedItems(out IShellItemArray ppsai);
    }

    [DllImport("shell32.dll", CharSet = CharSet.Unicode, PreserveSig = false)]
    static extern void SHCreateItemFromParsingName(string path, IntPtr pbc, ref Guid riid, out IShellItem item);

    const uint FOS_PICKFOLDERS = 0x20;
    const uint FOS_FORCEFILESYSTEM = 0x40;
    const uint FOS_ALLOWMULTISELECT = 0x200;
    const uint FOS_PATHMUSTEXIST = 0x800;
    const uint FOS_FILEMUSTEXIST = 0x1000;
    const uint SIGDN_FILESYSPATH = 0x80058000;

    static List<string> Run(IntPtr owner, string title, uint options, string? folder, string? okLabel, COMDLG_FILTERSPEC[]? filters, Guid client)
    {
        var dialog = (IFileOpenDialog)new FileOpenDialogRCW();
        try
        {
            dialog.GetOptions(out var fos);
            dialog.SetOptions(fos | options | FOS_FORCEFILESYSTEM | FOS_PATHMUSTEXIST);
            dialog.SetTitle(title);
            dialog.SetClientGuid(ref client);
            if (okLabel != null) dialog.SetOkButtonLabel(okLabel);
            if (filters != null) dialog.SetFileTypes((uint)filters.Length, filters);
            if (folder != null && Directory.Exists(folder))
            {
                var iid = typeof(IShellItem).GUID;
                try
                {
                    SHCreateItemFromParsingName(folder, IntPtr.Zero, ref iid, out var item);
                    dialog.SetFolder(item);
                }
                catch (COMException) { }
            }
            if (dialog.Show(owner) != 0) return [];
            dialog.GetResults(out var results);
            results.GetCount(out var count);
            var out_ = new List<string>();
            for (uint i = 0; i < count; i++)
            {
                results.GetItemAt(i, out var item);
                item.GetDisplayName(SIGDN_FILESYSPATH, out var path);
                if (!string.IsNullOrEmpty(path)) out_.Add(path);
            }
            return out_;
        }
        catch (COMException)
        {
            return [];
        }
        finally
        {
            Marshal.FinalReleaseComObject(dialog);
        }
    }

    static readonly Guid ArchivesClient = new("5b6c7a3e-0d6b-4b0e-9a1d-3c2f7f1f6a01");
    static readonly Guid FilesClient = new("5b6c7a3e-0d6b-4b0e-9a1d-3c2f7f1f6a02");
    static readonly Guid FoldersClient = new("5b6c7a3e-0d6b-4b0e-9a1d-3c2f7f1f6a03");

    static COMDLG_FILTERSPEC[] ArchiveFilters() =>
    [
        new() { pszName = Strings.T("Archives"), pszSpec = string.Join(';', SupportedFormats.Readable.Select(e => "*." + e)) + ";*.part1.rar;*.z01;*.a00" },
        new() { pszName = Strings.T("All files"), pszSpec = "*.*" },
    ];

    public static List<string> PickArchives(IntPtr owner, string title, bool multiple)
        => Run(owner, title, FOS_FILEMUSTEXIST | (multiple ? FOS_ALLOWMULTISELECT : 0), null, null, ArchiveFilters(), ArchivesClient);

    public static List<string> PickFiles(IntPtr owner, string title, string? okLabel = null, string? folder = null)
        => Run(owner, title, FOS_FILEMUSTEXIST | FOS_ALLOWMULTISELECT, folder, okLabel, null, FilesClient);

    public static List<string> PickFolders(IntPtr owner, string title, bool multiple, string? folder = null, string? okLabel = null)
        => Run(owner, title, FOS_PICKFOLDERS | (multiple ? FOS_ALLOWMULTISELECT : 0), folder, okLabel, null, FoldersClient);
}
