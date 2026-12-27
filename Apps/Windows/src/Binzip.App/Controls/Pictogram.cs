// SPDX-License-Identifier: MIT
// Binzip for Windows - the app's two-tone icons (folder, archive box, extract, ...), rendered from
// the SVG sources in assets/icons into Assets/Icons/<name>[-dark]-<size>.png.
//
// The PNG closest above the on-screen pixel size is decoded at exactly that size, the dark set is
// used in dark theme, and in high contrast the icon becomes a single-color mask in the system
// highlight color.

using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Media.Imaging;
using Windows.UI.ViewManagement;

namespace Binzip.App.Controls;

/// <summary>Icon names; each maps to the kebab-case asset name (NewArchive → new-archive).</summary>
public enum PictogramKind
{
    None, Open, Extract, NewArchive, Add, Delete, Test, View, CodePage, Info, Settings,
    Success, Cancelled, Warning, Modify, Lock,
}

public sealed class Pictogram : UserControl
{
    static readonly int[] Sizes = [16, 20, 24, 32, 48, 64, 96, 256];
    static readonly AccessibilitySettings Accessibility = new();

    public static readonly DependencyProperty KindProperty = DependencyProperty.Register(
        nameof(Kind), typeof(PictogramKind), typeof(Pictogram), new PropertyMetadata(PictogramKind.None, (d, _) => ((Pictogram)d).Reload()));

    public PictogramKind Kind
    {
        get => (PictogramKind)GetValue(KindProperty);
        set => SetValue(KindProperty, value);
    }

    readonly Image _image = new() { Stretch = Stretch.Uniform };
    XamlRoot? _root;
    string? _loaded;

    public Pictogram()
    {
        IsTabStop = false;
        Content = _image;
        ActualThemeChanged += (_, _) => Reload();
        SizeChanged += (_, _) => Reload();
        Loaded += (_, _) =>
        {
            _root = XamlRoot;
            if (_root != null) _root.Changed += OnRootChanged;
            Reload();
        };
        Unloaded += (_, _) =>
        {
            if (_root != null) _root.Changed -= OnRootChanged;
            _root = null;
        };
    }

    void OnRootChanged(XamlRoot sender, XamlRootChangedEventArgs args) => Reload();

    public static string AssetName(PictogramKind kind) =>
        string.Concat(kind.ToString().Select((c, i) => char.IsUpper(c) && i > 0 ? "-" + char.ToLowerInvariant(c) : char.ToLowerInvariant(c).ToString()));

    void Reload()
    {
        if (Kind == PictogramKind.None)
        {
            Content = _image;
            _image.Source = null;
            _loaded = null;
            return;
        }

        double dip = !double.IsNaN(Width) ? Width : ActualWidth > 0 ? ActualWidth : 24;
        int px = Math.Max(1, (int)Math.Ceiling(dip * (XamlRoot?.RasterizationScale ?? 1)));
        int size = Sizes.FirstOrDefault(s => s >= px, Sizes[^1]);
        bool highContrast = Accessibility.HighContrast;
        string theme = !highContrast && ActualTheme == ElementTheme.Dark ? "-dark" : "";
        string file = Path.Combine(AppContext.BaseDirectory, "Assets", "Icons", $"{AssetName(Kind)}{theme}-{size}.png");

        string key = $"{file}|{px}|{highContrast}";
        if (key == _loaded) return;
        _loaded = key;

        if (highContrast)
        {
            Content = new BitmapIcon
            {
                UriSource = new Uri(file),
                ShowAsMonochrome = true,
                Foreground = new SolidColorBrush(new UISettings().UIElementColor(UIElementType.Highlight)),
            };
        }
        else
        {
            Content = _image;
            _image.Source = new BitmapImage(new Uri(file)) { DecodePixelWidth = px, DecodePixelHeight = px };
        }
    }
}
