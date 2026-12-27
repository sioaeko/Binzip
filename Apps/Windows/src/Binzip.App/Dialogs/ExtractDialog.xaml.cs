// SPDX-License-Identifier: MIT
// Binzip for Windows - extract options: destination, folder mode, overwrite policy.

using Binzip.App.Services;
using Binzip.Engine;
using Binzip.Core;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;

namespace Binzip.App.Dialogs;

public sealed partial class ExtractDialog : ContentDialog
{
    readonly string _archivePath;

    public string Destination { get; private set; }
    public FolderMode FolderMode => (FolderMode)Math.Max(0, FolderModeBox.SelectedIndex);
    public OverwritePolicy Overwrite => (OverwritePolicy)Math.Max(0, OverwriteBox.SelectedIndex);
    public bool OnlySelection => SelectionBox.Visibility == Visibility.Visible && SelectionBox.IsChecked == true;
    public bool OpenAfter => OpenAfterBox.IsChecked == true;

    public ExtractDialog(XamlRoot root, string archivePath, int selectionCount, bool onlySelection)
    {
        InitializeComponent();
        XamlRoot = root;
        _archivePath = archivePath;
        Destination = Path.GetDirectoryName(archivePath)!;
        Title = Strings.T("Extract");
        PrimaryButtonText = Strings.T("Extract");
        CloseButtonText = Strings.T("Cancel");
        DestinationHeader.Text = Strings.T("Destination");
        OptionsHeader.Text = Strings.T("Options");
        ChooseButton.Content = Strings.T("Choose…");
        ArchiveFolderLink.Content = Strings.T("Archive's folder");
        DesktopLink.Content = Strings.T("Desktop");
        DownloadsLink.Content = Strings.T("Downloads");
        FolderLabel.Text = Strings.T("Folder");
        OverwriteLabel.Text = Strings.T("When a file exists");
        foreach (var t in new[] { "Smart (new folder only when needed)", "Always create a folder named after the archive", "Extract directly into the destination" })
            FolderModeBox.Items.Add(Strings.T(t));
        foreach (var t in new[] { "Ask", "Overwrite", "Skip", "Rename automatically", "Overwrite if newer" })
            OverwriteBox.Items.Add(Strings.T(t));
        var s = Settings.Shared;
        FolderModeBox.SelectedIndex = (int)s.FolderMode;
        OverwriteBox.SelectedIndex = (int)s.Overwrite;
        SelectionBox.Content = Strings.T("Only the %d selected item(s)", selectionCount);
        SelectionBox.Visibility = selectionCount > 0 ? Visibility.Visible : Visibility.Collapsed;
        SelectionBox.IsChecked = onlySelection;
        OpenAfterBox.Content = Strings.T("Show the files in Explorer when done");
        OpenAfterBox.IsChecked = s.OpenFolderAfterExtract;
        UpdateDestination();
        Opened += (_, _) => DialogQueue.FocusDefaultButton(this);
    }

    void UpdateDestination()
    {
        DestinationText.Text = Destination;
        ToolTipService.SetToolTip(DestinationText, Destination);
        FolderIcon.Source = ShellIcons.ForPath(Destination);
    }

    void OnChoose(object sender, RoutedEventArgs e)
    {
        var hwnd = App.Current.MainWindows.FirstOrDefault(w => w.Content?.XamlRoot == XamlRoot)?.Hwnd ?? IntPtr.Zero;
        var picked = FileDialogs.PickFolders(hwnd, Strings.T("Choose a destination folder"), false, Destination, Strings.T("Choose folder"));
        if (picked.Count == 0) return;
        Destination = picked[0];
        UpdateDestination();
    }

    void OnArchiveFolder(object sender, RoutedEventArgs e)
    {
        Destination = Path.GetDirectoryName(_archivePath)!;
        UpdateDestination();
    }

    void OnDesktop(object sender, RoutedEventArgs e)
    {
        Destination = Environment.GetFolderPath(Environment.SpecialFolder.DesktopDirectory);
        UpdateDestination();
    }

    void OnDownloads(object sender, RoutedEventArgs e)
    {
        Destination = KnownFolders.Downloads;
        UpdateDestination();
    }
}

static class KnownFolders
{
    [System.Runtime.InteropServices.DllImport("shell32.dll", CharSet = System.Runtime.InteropServices.CharSet.Unicode)]
    static extern int SHGetKnownFolderPath(ref Guid id, uint flags, IntPtr token, out IntPtr path);

    public static string Downloads
    {
        get
        {
            var id = new Guid("374DE290-123F-4565-9164-39C4925E467B");
            if (SHGetKnownFolderPath(ref id, 0, IntPtr.Zero, out var p) == 0)
            {
                var s = System.Runtime.InteropServices.Marshal.PtrToStringUni(p);
                System.Runtime.InteropServices.Marshal.FreeCoTaskMem(p);
                if (!string.IsNullOrEmpty(s)) return s;
            }
            return Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), "Downloads");
        }
    }
}
