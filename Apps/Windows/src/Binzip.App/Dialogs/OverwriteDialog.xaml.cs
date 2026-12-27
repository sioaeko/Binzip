// SPDX-License-Identifier: MIT
// Binzip for Windows - "file already exists" question while extracting.

using Binzip.App.Services;
using Binzip.Engine;
using Binzip.Core;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;

namespace Binzip.App.Dialogs;

public sealed partial class OverwriteDialog : ContentDialog
{
    OverwriteDecision _decision = OverwriteDecision.Cancel;

    public OverwriteDialog(XamlRoot root, ArchiveEntry entry, string existing)
    {
        InitializeComponent();
        XamlRoot = root;
        Headline.Text = Strings.T("\"%@\" already exists.", Path.GetFileName(existing));
        Folder.Text = Path.GetDirectoryName(existing) ?? "";
        ExistingLabel.Text = Strings.T("Existing file:");
        NewLabel.Text = Strings.T("File in archive:");
        try
        {
            var fi = new FileInfo(existing);
            ExistingInfo.Text = $"{Format.Size(fi.Length)}   {Format.LongDate(fi.LastWriteTime)}";
        }
        catch (IOException) { }
        NewInfo.Text = $"{Format.Size(entry.Size)}   {Format.LongDate(entry.Modified)}";
        ExistingIcon.Source = ShellIcons.ForPath(existing);
        NewIcon.Source = ShellIcons.ForName(entry.Name);
        ApplyAll.Content = Strings.T("Do this for all remaining files");
        CancelButton.Content = Strings.T("Cancel");
        RenameButton.Content = Strings.T("Rename");
        SkipButton.Content = Strings.T("Skip");
        OverwriteButton.Content = Strings.T("Overwrite");
        Opened += (_, _) => OverwriteButton.Focus(FocusState.Programmatic);
    }

    bool All => ApplyAll.IsChecked == true;

    void Finish(OverwriteDecision d)
    {
        _decision = d;
        Hide();
    }

    void OnCancel(object sender, RoutedEventArgs e) => Finish(OverwriteDecision.Cancel);
    void OnRename(object sender, RoutedEventArgs e) => Finish(All ? OverwriteDecision.RenameAll : OverwriteDecision.Rename);
    void OnSkip(object sender, RoutedEventArgs e) => Finish(All ? OverwriteDecision.SkipAll : OverwriteDecision.Skip);
    void OnOverwrite(object sender, RoutedEventArgs e) => Finish(All ? OverwriteDecision.OverwriteAll : OverwriteDecision.Overwrite);

    public static async Task<OverwriteDecision> AskAsync(XamlRoot root, ArchiveEntry entry, string existing)
    {
        var d = new OverwriteDialog(root, entry, existing);
        await DialogQueue.ShowAsync(d);
        return d._decision;
    }
}
