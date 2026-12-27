// SPDX-License-Identifier: MIT
// Binzip for Windows - archive information: format, sizes, ratio, flags, name encoding, comment.

using Binzip.App.Services;
using Binzip.Engine;
using Binzip.Core;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;

namespace Binzip.App.Dialogs;

public sealed class InfoDialog : ContentDialog
{
    public InfoDialog(XamlRoot root, Archive a, TreeNode tree)
    {
        XamlRoot = root;
        Style = (Style)Application.Current.Resources["DefaultContentDialogStyle"];
        CloseButtonText = Strings.T("Close");
        DefaultButton = ContentDialogButton.Close;

        var panel = new StackPanel { Spacing = 16, Width = 420 };
        var head = new Grid { ColumnSpacing = 14 };
        head.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        head.ColumnDefinitions.Add(new ColumnDefinition());
        head.Children.Add(new Image { Source = ShellIcons.ForPath(a.Path, true), Width = 48, Height = 48 });
        var names = new StackPanel { VerticalAlignment = VerticalAlignment.Center, Spacing = 2 };
        names.Children.Add(new TextBlock { Text = Path.GetFileName(a.Path), Style = (Style)Application.Current.Resources["BodyStrongTextBlockStyle"], TextWrapping = TextWrapping.Wrap, IsTextSelectionEnabled = true });
        names.Children.Add(new TextBlock
        {
            Text = Path.GetDirectoryName(a.Path) ?? "",
            Style = (Style)Application.Current.Resources["CaptionTextBlockStyle"],
            Foreground = ThemeResources.Brush(panel, "TextFillColorSecondaryBrush"),
            TextTrimming = TextTrimming.CharacterEllipsis,
        });
        Grid.SetColumn(names, 1);
        head.Children.Add(names);
        panel.Children.Add(head);

        var grid = new Grid { ColumnSpacing = 18, RowSpacing = 7 };
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        grid.ColumnDefinitions.Add(new ColumnDefinition());
        int row = 0;
        void Row(string key, string value)
        {
            grid.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
            var k = new TextBlock { Text = Strings.T(key), Foreground = ThemeResources.Brush(panel, "TextFillColorSecondaryBrush") };
            var v = new TextBlock { Text = value, IsTextSelectionEnabled = true, TextWrapping = TextWrapping.Wrap };
            Grid.SetRow(k, row);
            Grid.SetRow(v, row);
            Grid.SetColumn(v, 1);
            grid.Children.Add(k);
            grid.Children.Add(v);
            row++;
        }
        long size = a.ArchiveFileSize;
        Row("Format", a.FormatName);
        Row("Files", tree.FileCount.ToString("N0"));
        Row("Original size", $"{Format.Size(tree.TotalSize)}  ({tree.TotalSize:N0} B)");
        Row("Archive size", $"{Format.Size(size)}  ({size:N0} B)");
        Row("Ratio", tree.TotalSize > 0 ? $"{(double)size / tree.TotalSize * 100:0.0}%" : "-");
        Row("Solid", a.IsSolid ? Strings.T("Yes") : Strings.T("No"));
        Row("Encrypted", a.IsEncrypted ? Strings.T("Yes") : Strings.T("No"));
        Row("Volumes", a.Volumes.Count.ToString());
        var cp = a.CodePage == 0 ? "Unicode" : (CodePage.All.FirstOrDefault(c => c.Id == a.CodePage)?.Label is string l ? Strings.T(l) : $"CP{a.CodePage}");
        Row("Name encoding", cp);
        panel.Children.Add(new Border
        {
            Style = (Style)Application.Current.Resources["SettingsCardStyle"],
            Child = grid,
        });

        if (!string.IsNullOrEmpty(a.Comment))
        {
            panel.Children.Add(new TextBlock { Text = Strings.T("Comment"), Style = (Style)Application.Current.Resources["BodyStrongTextBlockStyle"] });
            panel.Children.Add(new TextBox
            {
                Text = a.Comment,
                IsReadOnly = true,
                IsTabStop = false,
                TextWrapping = TextWrapping.Wrap,
                AcceptsReturn = true,
                Height = 110,
                FontFamily = new FontFamily("Cascadia Mono, Consolas"),
                FontSize = 12,
            });
        }
        Content = panel;
        Title = Strings.T("Archive Info");
    }
}
