// SPDX-License-Identifier: MIT
// Binzip for Windows - new archive: name, folder, format, level, split volumes, password and
// the list of files to compress.

using System.Collections.ObjectModel;
using Binzip.App.Services;
using Binzip.Engine;
using Binzip.Core;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;

namespace Binzip.App.Dialogs;

public sealed class SourceFile(string path)
{
    public string Path { get; } = path;
    public string Name => System.IO.Path.GetFileName(Path.TrimEnd('\\')) is { Length: > 0 } n ? n : Path;
    public ImageSource? Icon => ShellIcons.ForPath(Path);
}

public sealed partial class NewArchiveDialog : ContentDialog
{
    public sealed record Result(string Path, List<string> Files, CompressOptions Options, bool OpenAfter);

    readonly IntPtr _owner;
    readonly ObservableCollection<SourceFile> _files = [];
    string _folder;
    static readonly (string Label, long Bytes)[] SplitChoices =
    [
        ("No split", 0), ("10 MB", 10L << 20), ("100 MB", 100L << 20), ("700 MB (CD)", 700L << 20),
        ("4,000 MB (FAT32)", 4000L << 20), ("4.7 GB (DVD)", 4_700_000_000), ("Custom…", -1),
    ];

    public Result? Request { get; private set; }

    public NewArchiveDialog(XamlRoot root, IntPtr owner, IReadOnlyList<string> sources)
    {
        InitializeComponent();
        XamlRoot = root;
        _owner = owner;
        Title = Strings.T("New Archive");
        PrimaryButtonText = Strings.T("Compress");
        CloseButtonText = Strings.T("Cancel");

        NameLabel.Text = Strings.T("Archive name");
        FolderLabel.Text = Strings.T("Save to");
        FormatLabel.Text = Strings.T("Format");
        LevelLabel.Text = Strings.T("Level");
        SplitLabel.Text = Strings.T("Split");
        ChangeFolderButton.Content = Strings.T("Change…");
        LevelStore.Text = Strings.T("Store");
        LevelFast.Text = Strings.T("Fast");
        LevelNormal.Text = Strings.T("Normal");
        LevelBest.Text = Strings.T("Best");
        EncryptionHeader.Text = Strings.T("Encryption");
        PasswordInput.PlaceholderText = Strings.T("Password");
        ConfirmInput.PlaceholderText = Strings.T("Confirm password");
        ShowPasswordBox.Content = Strings.T("Show password");
        MethodLabel.Text = Strings.T("Method");
        MethodBox.Items.Add("AES-256");
        MethodBox.Items.Add("AES-128");
        MethodBox.Items.Add(Strings.T("ZipCrypto (compatible, weak)"));
        EncryptNamesBox.Content = Strings.T("Encrypt file names");
        SolidBox.Content = Strings.T("Solid archive");
        ToolTipService.SetToolTip(SolidBox, Strings.T("Compress all files as one stream for a better ratio"));
        OpenAfterBox.Content = Strings.T("Show the archive in Explorer when done");
        AddFilesButton.Content = Strings.T("Add Files…");
        AddFolderButton.Content = Strings.T("Add Folder…");
        foreach (var f in OutputFormats.All) FormatBox.Items.Add(f.DisplayName());
        foreach (var (label, _) in SplitChoices) SplitBox.Items.Add(Strings.T(label));
        FilesList.ItemsSource = _files;

        var s = Settings.Shared;
        foreach (var src in sources) _files.Add(new SourceFile(src));
        _folder = sources.Count > 0
            ? Path.GetDirectoryName(sources[0].TrimEnd('\\')) ?? Environment.GetFolderPath(Environment.SpecialFolder.MyDocuments)
            : Environment.GetFolderPath(Environment.SpecialFolder.DesktopDirectory);
        NameBox.Text = sources.Count switch
        {
            0 => "Archive",
            1 => Directory.Exists(sources[0]) ? Path.GetFileName(sources[0].TrimEnd('\\')) : Path.GetFileNameWithoutExtension(sources[0]),
            _ => Path.GetFileName(_folder.TrimEnd('\\')) is { Length: > 0 } n ? n : "Archive",
        };
        FormatBox.SelectedIndex = Array.IndexOf(OutputFormats.All, s.OutputFormat);
        LevelSlider.Value = s.DefaultLevel;
        MethodBox.SelectedIndex = s.ZipEncryption switch { "aes128" => 1, "zipcrypto" => 2, _ => 0 };
        SplitBox.SelectedIndex = 0;
        SolidBox.IsChecked = true;
        OpenAfterBox.IsChecked = true;
        UpdateFolder();
        Update();
        PrimaryButtonClick += OnPrimary;
        _files.CollectionChanged += (_, _) => Update();
        Opened += (_, _) => { NameBox.Focus(FocusState.Programmatic); NameBox.SelectAll(); };
    }

    OutputFormat Format => OutputFormats.All[Math.Max(0, FormatBox.SelectedIndex)];

    long SplitBytes
    {
        get
        {
            var v = SplitChoices[Math.Max(0, SplitBox.SelectedIndex)].Bytes;
            return v < 0 ? (long)(Math.Max(1, double.IsNaN(CustomSplitBox.Value) ? 100 : CustomSplitBox.Value) * 1_048_576) : v;
        }
    }

    string OutputPath => Path.Combine(_folder, (NameBox.Text.Trim().Length == 0 ? "Archive" : NameBox.Text.Trim()) + "." + Format.FileExtension());

    string? Problem
    {
        get
        {
            if (_files.Count == 0) return Strings.T("Add files to compress.");
            if (Format.HoldsSingleFile() && (_files.Count != 1 || Directory.Exists(_files[0].Path)))
            {
                return Format switch
                {
                    OutputFormat.Xz => Strings.T("XZ holds a single file. Choose TXZ for folders or several files."),
                    OutputFormat.Bz2 => Strings.T("BZ2 holds a single file. Choose TBZ for folders or several files."),
                    _ => Strings.T("GZ holds a single file. Choose TGZ for folders or several files."),
                };
            }
            if (Format.SupportsPassword() && PasswordInput.Password.Length > 0 && PasswordInput.Password != ConfirmInput.Password && ShowPasswordBox.IsChecked != true)
                return Strings.T("The passwords do not match.");
            if (NameBox.Text.IndexOfAny(Path.GetInvalidFileNameChars()) >= 0) return Strings.T("Archive name") + ": \\ / : * ? \" < > |";
            return null;
        }
    }

    void Update()
    {
        var f = Format;
        ExtensionText.Text = "." + f.FileExtension();
        bool pw = f.SupportsPassword();
        EncryptionCard.Visibility = pw ? Visibility.Visible : Visibility.Collapsed;
        MethodLabel.Visibility = MethodBox.Visibility = f == OutputFormat.Zip ? Visibility.Visible : Visibility.Collapsed;
        EncryptNamesBox.Visibility = f == OutputFormat.SevenZip ? Visibility.Visible : Visibility.Collapsed;
        bool hasPassword = PasswordInput.Password.Length > 0;
        MethodBox.IsEnabled = hasPassword;
        EncryptNamesBox.IsEnabled = hasPassword;
        ConfirmInput.Visibility = ShowPasswordBox.IsChecked == true ? Visibility.Collapsed : Visibility.Visible;
        SolidBox.Visibility = f == OutputFormat.SevenZip ? Visibility.Visible : Visibility.Collapsed;
        SplitLabel.Visibility = SplitRow.Visibility = f.SupportsSplit() ? Visibility.Visible : Visibility.Collapsed;
        CustomSplitBox.Visibility = SplitChoices[Math.Max(0, SplitBox.SelectedIndex)].Bytes < 0 ? Visibility.Visible : Visibility.Collapsed;
        FilesHeader.Text = Strings.T("%d item(s) to compress", _files.Count);
        FilesList.Visibility = _files.Count > 0 ? Visibility.Visible : Visibility.Collapsed;
        var problem = Problem;
        ProblemBar.Message = problem ?? "";
        ProblemBar.IsOpen = problem != null;
        IsPrimaryButtonEnabled = problem == null;
    }

    void UpdateFolder()
    {
        FolderText.Text = _folder;
        ToolTipService.SetToolTip(FolderText, _folder);
        FolderIcon.Source = ShellIcons.ForPath(_folder);
    }

    void OnAnyChange(object sender, TextChangedEventArgs e) => Update();
    void OnFormatChanged(object sender, SelectionChangedEventArgs e) => Update();
    void OnSplitChanged(object sender, SelectionChangedEventArgs e) => Update();
    void OnPasswordChanged(object sender, RoutedEventArgs e) => Update();

    void OnLevelChanged(object sender, Microsoft.UI.Xaml.Controls.Primitives.RangeBaseValueChangedEventArgs e)
        => ToolTipService.SetToolTip(LevelSlider, Strings.T("Level %d", (int)LevelSlider.Value));

    void OnShowPassword(object sender, RoutedEventArgs e)
    {
        bool show = ShowPasswordBox.IsChecked == true;
        PasswordInput.PasswordRevealMode = show ? PasswordRevealMode.Visible : PasswordRevealMode.Peek;
        if (show) ConfirmInput.Password = PasswordInput.Password;
        Update();
    }

    void OnChangeFolder(object sender, RoutedEventArgs e)
    {
        var picked = FileDialogs.PickFolders(_owner, Strings.T("Choose folder"), false, _folder, Strings.T("Choose folder"));
        if (picked.Count == 0) return;
        _folder = picked[0];
        UpdateFolder();
    }

    void AddPaths(IEnumerable<string> paths)
    {
        foreach (var p in paths)
            if (!_files.Any(f => string.Equals(f.Path, p, StringComparison.OrdinalIgnoreCase))) _files.Add(new SourceFile(p));
        if (_files.Count > 0 && Directory.Exists(_folder) == false) { _folder = Path.GetDirectoryName(_files[0].Path) ?? _folder; UpdateFolder(); }
    }

    void OnAddFiles(object sender, RoutedEventArgs e) => AddPaths(FileDialogs.PickFiles(_owner, Strings.T("Choose files and folders to compress")));

    void OnAddFolder(object sender, RoutedEventArgs e) => AddPaths(FileDialogs.PickFolders(_owner, Strings.T("Choose files and folders to compress"), true));

    void OnRemoveFile(object sender, RoutedEventArgs e)
    {
        if (sender is FrameworkElement { Tag: string p } && _files.FirstOrDefault(f => f.Path == p) is SourceFile f) _files.Remove(f);
    }

    void OnPrimary(ContentDialog sender, ContentDialogButtonClickEventArgs args)
    {
        if (Problem != null)
        {
            args.Cancel = true;
            return;
        }
        var f = Format;
        var password = PasswordInput.Password;
        var o = new CompressOptions
        {
            Format = f,
            Level = (int)LevelSlider.Value,
            Password = f.SupportsPassword() && password.Length > 0 ? password : null,
            Encryption = MethodBox.SelectedIndex switch { 1 => ZipEncryption.Aes128, 2 => ZipEncryption.ZipCrypto, _ => ZipEncryption.Aes256 },
            EncryptHeaders = f == OutputFormat.SevenZip && EncryptNamesBox.IsChecked == true && password.Length > 0,
            Solid = SolidBox.IsChecked != false,
            SkipSystemFiles = Settings.Shared.SkipSystemFiles,
            SplitSize = f.SupportsSplit() ? SplitBytes : 0,
        };
        var s = Settings.Shared;
        s.DefaultFormat = f.Id();
        s.DefaultLevel = o.Level;
        s.ZipEncryption = MethodBox.SelectedIndex switch { 1 => "aes128", 2 => "zipcrypto", _ => "aes256" };
        s.Save();
        Request = new Result(OutputPath, _files.Select(x => x.Path).ToList(), o, OpenAfterBox.IsChecked == true);
    }
}
