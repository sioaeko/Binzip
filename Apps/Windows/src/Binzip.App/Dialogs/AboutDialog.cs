// SPDX-License-Identifier: MIT
// Binzip for Windows - about box.

using Binzip.Core;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media.Imaging;

namespace Binzip.App.Dialogs;

public sealed class AboutDialog : ContentDialog
{
    public AboutDialog(XamlRoot root)
    {
        XamlRoot = root;
        Style = (Style)Application.Current.Resources["DefaultContentDialogStyle"];
        CloseButtonText = Strings.T("Close");
        DefaultButton = ContentDialogButton.Close;
        var version = typeof(AboutDialog).Assembly.GetName().Version?.ToString(3) ?? "0.2.0";
        var panel = new StackPanel { Spacing = 10, Width = 360, HorizontalAlignment = HorizontalAlignment.Center };
        panel.Children.Add(new Image
        {
            Source = new BitmapImage(new Uri(Path.Combine(AppContext.BaseDirectory, "Assets", "Icons", "app-256.png"))),
            Width = 96,
            Height = 96,
            HorizontalAlignment = HorizontalAlignment.Center,
        });
        panel.Children.Add(new TextBlock { Text = "Binzip", Style = (Style)Application.Current.Resources["SubtitleTextBlockStyle"], HorizontalAlignment = HorizontalAlignment.Center });
        panel.Children.Add(new TextBlock { Text = $"{Strings.T("Version")} {version}", HorizontalAlignment = HorizontalAlignment.Center, Foreground = Services.ThemeResources.Brush(panel, "TextFillColorSecondaryBrush") });
        panel.Children.Add(new TextBlock
        {
            Text = Strings.T("Archive manager for Windows") + "\nZIP · 7Z · RAR · ALZ · EGG · TAR · GZ · BZ2 · XZ",
            TextAlignment = TextAlignment.Center,
            TextWrapping = TextWrapping.Wrap,
            HorizontalAlignment = HorizontalAlignment.Center,
        });
        panel.Children.Add(new TextBlock
        {
            Text = "MIT License",
            Style = (Style)Application.Current.Resources["CaptionTextBlockStyle"],
            HorizontalAlignment = HorizontalAlignment.Center,
            Foreground = Services.ThemeResources.Brush(panel, "TextFillColorTertiaryBrush"),
        });
        var link = new HyperlinkButton { Content = Strings.T("Binzip on GitHub"), NavigateUri = new Uri("https://github.com/sioaeko/Binzip"), HorizontalAlignment = HorizontalAlignment.Center };
        panel.Children.Add(link);
        Content = panel;
    }
}
