// SPDX-License-Identifier: MIT
// Binzip for Windows - Explorer's icons and type names for files inside archives (looked up by
// extension, cached) and for files on disk.

using System.Runtime.InteropServices;
using System.Runtime.InteropServices.WindowsRuntime;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Media.Imaging;

namespace Binzip.App.Services;

public static partial class ShellIcons
{
    const uint SHGFI_ICON = 0x100;
    const uint SHGFI_TYPENAME = 0x400;
    const uint SHGFI_SYSICONINDEX = 0x4000;
    const uint SHGFI_USEFILEATTRIBUTES = 0x10;
    const uint FILE_ATTRIBUTE_DIRECTORY = 0x10;
    const uint FILE_ATTRIBUTE_NORMAL = 0x80;
    const int SHIL_LARGE = 0;       // 32 px
    const int SHIL_EXTRALARGE = 2;  // 48 px
    const int SHIL_JUMBO = 4;       // 256 px

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    struct SHFILEINFOW
    {
        public IntPtr hIcon;
        public int iIcon;
        public uint dwAttributes;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 260)] public string szDisplayName;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 80)] public string szTypeName;
    }

    [DllImport("shell32.dll", CharSet = CharSet.Unicode)]
    static extern IntPtr SHGetFileInfoW(string path, uint attrs, ref SHFILEINFOW info, uint size, uint flags);

    [DllImport("shell32.dll")]
    static extern int SHGetImageList(int iImageList, ref Guid riid, out IntPtr ppv);

    [DllImport("comctl32.dll")]
    static extern IntPtr ImageList_GetIcon(IntPtr himl, int i, uint flags);

    [LibraryImport("user32.dll")]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static partial bool DestroyIcon(IntPtr hIcon);

    [StructLayout(LayoutKind.Sequential)]
    struct ICONINFO
    {
        public int fIcon;
        public int xHotspot, yHotspot;
        public IntPtr hbmMask, hbmColor;
    }

    [DllImport("user32.dll")]
    static extern bool GetIconInfo(IntPtr hIcon, out ICONINFO info);

    [StructLayout(LayoutKind.Sequential)]
    struct BITMAP
    {
        public int bmType, bmWidth, bmHeight, bmWidthBytes;
        public ushort bmPlanes, bmBitsPixel;
        public IntPtr bmBits;
    }

    [DllImport("gdi32.dll")]
    static extern int GetObjectW(IntPtr h, int size, out BITMAP bmp);

    [StructLayout(LayoutKind.Sequential)]
    struct BITMAPINFOHEADER
    {
        public int biSize, biWidth, biHeight;
        public ushort biPlanes, biBitCount;
        public int biCompression, biSizeImage, biXPelsPerMeter, biYPelsPerMeter, biClrUsed, biClrImportant;
    }

    [DllImport("gdi32.dll")]
    static extern int GetDIBits(IntPtr hdc, IntPtr hbm, uint start, uint lines, byte[] bits, ref BITMAPINFOHEADER bmi, uint usage);

    [DllImport("gdi32.dll")]
    static extern bool DeleteObject(IntPtr h);

    [DllImport("user32.dll")]
    static extern IntPtr GetDC(IntPtr hwnd);

    [DllImport("user32.dll")]
    static extern int ReleaseDC(IntPtr hwnd, IntPtr hdc);

    static readonly Dictionary<string, ImageSource?> Cache = [];
    static readonly Dictionary<string, string> TypeNames = [];

    /// <summary>Converts an HICON to a premultiplied BGRA bitmap.</summary>
    static WriteableBitmap? ToBitmap(IntPtr hIcon)
    {
        if (hIcon == IntPtr.Zero || !GetIconInfo(hIcon, out var ii)) return null;
        try
        {
            if (ii.hbmColor == IntPtr.Zero) return null;
            GetObjectW(ii.hbmColor, Marshal.SizeOf<BITMAP>(), out var bmp);
            int w = bmp.bmWidth, h = bmp.bmHeight;
            var bmi = new BITMAPINFOHEADER { biSize = Marshal.SizeOf<BITMAPINFOHEADER>(), biWidth = w, biHeight = -h, biPlanes = 1, biBitCount = 32 };
            var px = new byte[w * h * 4];
            var dc = GetDC(IntPtr.Zero);
            GetDIBits(dc, ii.hbmColor, 0, (uint)h, px, ref bmi, 0);
            bool hasAlpha = false;
            for (int i = 3; i < px.Length; i += 4) if (px[i] != 0) { hasAlpha = true; break; }
            if (!hasAlpha && ii.hbmMask != IntPtr.Zero)
            {
                // Old style icon: derive alpha from the AND mask.
                var mask = new byte[w * h * 4];
                var mbi = new BITMAPINFOHEADER { biSize = Marshal.SizeOf<BITMAPINFOHEADER>(), biWidth = w, biHeight = -h, biPlanes = 1, biBitCount = 32 };
                GetDIBits(dc, ii.hbmMask, 0, (uint)h, mask, ref mbi, 0);
                for (int i = 0; i < px.Length; i += 4) px[i + 3] = mask[i] == 0 ? (byte)255 : (byte)0;
            }
            ReleaseDC(IntPtr.Zero, dc);
            // WriteableBitmap expects premultiplied alpha.
            for (int i = 0; i < px.Length; i += 4)
            {
                int a = px[i + 3];
                if (a == 255) continue;
                px[i] = (byte)(px[i] * a / 255);
                px[i + 1] = (byte)(px[i + 1] * a / 255);
                px[i + 2] = (byte)(px[i + 2] * a / 255);
            }
            var wb = new WriteableBitmap(w, h);
            using (var s = wb.PixelBuffer.AsStream()) s.Write(px, 0, px.Length);
            wb.Invalidate();
            return wb;
        }
        finally
        {
            if (ii.hbmColor != IntPtr.Zero) DeleteObject(ii.hbmColor);
            if (ii.hbmMask != IntPtr.Zero) DeleteObject(ii.hbmMask);
        }
    }

    static ImageSource? Load(string path, uint attrs, bool useAttributes, int list)
    {
        var info = new SHFILEINFOW();
        uint flags = SHGFI_SYSICONINDEX | (useAttributes ? SHGFI_USEFILEATTRIBUTES : 0);
        if (SHGetFileInfoW(path, attrs, ref info, (uint)Marshal.SizeOf<SHFILEINFOW>(), flags) == IntPtr.Zero) return null;
        var iid = new Guid("46EB5926-582E-4017-9FDF-E8998DAA0950"); // IImageList
        if (SHGetImageList(list, ref iid, out var himl) != 0 || himl == IntPtr.Zero) return null;
        var hIcon = ImageList_GetIcon(himl, info.iIcon, 1 /* ILD_TRANSPARENT */);
        try { return ToBitmap(hIcon); }
        finally
        {
            if (hIcon != IntPtr.Zero) DestroyIcon(hIcon);
            Marshal.Release(himl);
        }
    }

    /// <summary>Icon for a file name inside an archive (by extension). <paramref name="large"/> gives 48 px instead of 32 px.</summary>
    public static ImageSource? ForName(string name, bool large = false)
    {
        int dot = name.LastIndexOf('.');
        var ext = dot > 0 ? name[dot..].ToLowerInvariant() : ".";
        // Executables and shortcuts have per-file icons; show the generic one.
        if (ext is ".exe" or ".lnk" or ".ico" or ".url") ext = ext == ".exe" ? ".exe" : ".file";
        var key = (large ? "L" : "S") + ext;
        if (Cache.TryGetValue(key, out var img)) return img;
        img = Load("file" + ext, FILE_ATTRIBUTE_NORMAL, true, large ? SHIL_EXTRALARGE : SHIL_LARGE);
        Cache[key] = img;
        return img;
    }

    public static ImageSource? Folder(bool large = false)
    {
        var key = large ? "L/folder" : "S/folder";
        if (Cache.TryGetValue(key, out var img)) return img;
        img = Load("folder", FILE_ATTRIBUTE_DIRECTORY, true, large ? SHIL_EXTRALARGE : SHIL_LARGE);
        Cache[key] = img;
        return img;
    }

    /// <summary>Icon of a real file (archives in the recent list, the archive root in the tree).</summary>
    public static ImageSource? ForPath(string path, bool jumbo = false)
    {
        var key = (jumbo ? "J|" : "P|") + path.ToLowerInvariant();
        if (Cache.TryGetValue(key, out var img)) return img;
        img = File.Exists(path) || Directory.Exists(path)
            ? Load(path, 0, false, jumbo ? SHIL_JUMBO : SHIL_LARGE)
            : ForName(Path.GetFileName(path), jumbo);
        Cache[key] = img;
        return img;
    }

    /// <summary>Explorer's type name for an extension ("압축(ZIP) 파일", "Text Document" ...).</summary>
    public static string TypeName(string name, bool isDirectory)
    {
        if (isDirectory) return Core.Strings.T("Folder");
        int dot = name.LastIndexOf('.');
        var ext = dot > 0 ? name[dot..].ToLowerInvariant() : "";
        if (TypeNames.TryGetValue(ext, out var t)) return t;
        var info = new SHFILEINFOW();
        SHGetFileInfoW("file" + ext, FILE_ATTRIBUTE_NORMAL, ref info, (uint)Marshal.SizeOf<SHFILEINFOW>(), SHGFI_TYPENAME | SHGFI_USEFILEATTRIBUTES);
        t = string.IsNullOrEmpty(info.szTypeName)
            ? (ext.Length > 1 ? ext[1..].ToUpperInvariant() + " " + Core.Strings.T("File") : Core.Strings.T("File"))
            : info.szTypeName;
        TypeNames[ext] = t;
        return t;
    }
}
