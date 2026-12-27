// SPDX-License-Identifier: MIT
// Binzip for Windows - operations triggered from the toolbar, menus, keyboard and drag & drop:
// opening, extracting, testing, adding, deleting, viewing and compressing.

using Binzip.App.Dialogs;
using Binzip.App.Jobs;
using Binzip.App.Services;
using Binzip.Engine;
using Binzip.Core;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Controls.Primitives;
using Microsoft.UI.Xaml.Input;

namespace Binzip.App;

public sealed partial class MainWindow
{
    JobController? _job;

    XamlRoot XRoot => Root.XamlRoot;

    /// <summary>Completes once the window content is in the visual tree (dialogs need a XamlRoot).</summary>
    Task WhenLoadedAsync()
    {
        if (Root.XamlRoot != null && Root.IsLoaded) return Task.CompletedTask;
        var tcs = new TaskCompletionSource();
        void Handler(object s, RoutedEventArgs e)
        {
            Root.Loaded -= Handler;
            tcs.TrySetResult();
        }
        Root.Loaded += Handler;
        return tcs.Task;
    }

    // MARK: opening

    public async void Open(string path, int? codePage = null, string? password = null, bool savePassword = false)
    {
        await WhenLoadedAsync();
        Model.IsLoading = true;
        UpdateUi();
        int cp = codePage ?? Settings.Shared.CodePage;
        try
        {
            var saved = SavedPasswords.ForJobs;
            var archive = await Task.Run(() => Archive.Open(path, cp, password, savedPasswords: saved));
            if (password != null) archive.Password ??= password;
            if (savePassword && password != null && archive.Password == password) SavedPasswords.Add(password);
            Model.Loaded(archive);
            Settings.Shared.AddRecent(archive.Path);
            RefreshRecent();
            FileList.Focus(FocusState.Programmatic);
        }
        catch (ArchiveException e) when (e.Code is ArchiveErrorCode.PasswordRequired or ArchiveErrorCode.WrongPassword)
        {
            Model.IsLoading = false;
            var (pw, save) = await PasswordDialog.AskAsync(XRoot, Path.GetFileName(path), password != null);
            if (pw != null) Open(path, codePage, pw, save);
        }
        catch (Exception e)
        {
            Model.IsLoading = false;
            await DialogQueue.MessageAsync(XRoot, Strings.T("Error"), Strings.T("Cannot open %@:\n%@", Path.GetFileName(path), e.Message));
        }
        UpdateUi();
    }

    /// <summary>Re-opens the archive after it was modified, staying in the same folder.</summary>
    async void Reload(string path)
    {
        var folder = Model.CurrentFolder?.Id ?? "";
        var pw = Model.Archive?.Password;
        int cp = Model.Archive?.CodePage ?? Settings.Shared.CodePage;
        try
        {
            var archive = await Task.Run(() => Archive.Open(path, cp, pw));
            archive.Password ??= pw;
            Model.Loaded(archive);
            if (Model.Root?.Find(folder) is TreeNode n) Model.CurrentFolder = n;
        }
        catch (Exception e)
        {
            Model.Close();
            await DialogQueue.MessageAsync(XRoot, Strings.T("Error"), Strings.T("Cannot open %@:\n%@", Path.GetFileName(path), e.Message));
        }
        UpdateUi();
    }

    void CloseArchive()
    {
        Model.Close();
        UpdateUi();
    }

    void ChooseArchiveToOpen()
    {
        var files = FileDialogs.PickArchives(_hwnd, Strings.T("Open Archive"), true);
        if (files.Count == 0) return;
        Open(files[0]);
        foreach (var f in files.Skip(1)) App.Current.NewWindow().Open(f);
    }

    void ChooseArchivesToExtract()
    {
        var files = FileDialogs.PickArchives(_hwnd, Strings.T("Choose archives to extract"), true);
        foreach (var f in files) QuickActions.Extract(f, ExtractMode.Smart);
    }

    // MARK: jobs and the progress sheet

    void RunJob(JobKind kind, string title, Func<JobCallbacks, JobReport> work, Action<JobReport>? then = null, string? resultFolder = null)
    {
        var job = new JobController(kind, title, DispatcherQueue);
        _job = job;
        Progress.ResultFolder = resultFolder;
        Progress.Job = job;
        SheetLayer.Visibility = Visibility.Visible;
        job.Finished += r =>
        {
            then?.Invoke(r);
            // a test result is the point of the job, so it always stays visible
            if (kind != JobKind.Test && r.Ok && r.Warnings.Count == 0 && Settings.Shared.CloseProgressWhenDone) CloseSheet();
        };
        job.Start(work);
    }

    void CloseSheet()
    {
        if (_job != null && !_job.IsFinished) _job.Cancel();
        SheetLayer.Visibility = Visibility.Collapsed;
        Progress.Job = null;
        _job = null;
        if (Model.IsOpen) FileList.Focus(FocusState.Programmatic);
    }

    bool Busy => _job != null;

    // MARK: extract

    enum Target { Ask, Here, Smart }

    void Extract(Target target, bool onlySelection = true)
    {
        var a = Model.Archive;
        if (a == null || Busy) return;
        var bse = Path.GetDirectoryName(a.Path)!;
        switch (target)
        {
            case Target.Ask:
                _ = ShowExtractDialogAsync(onlySelection);
                break;
            case Target.Here:
                PerformExtract(bse, false, false, onlySelection);
                break;
            case Target.Smart:
                PerformExtract(bse, true, false, onlySelection);
                break;
        }
    }

    async Task ShowExtractDialogAsync(bool onlySelection)
    {
        var a = Model.Archive;
        if (a == null) return;
        var d = new ExtractDialog(XRoot, a.Path, Model.Selection.Count, onlySelection);
        if (await DialogQueue.ShowAsync(d) != ContentDialogResult.Primary) return;
        var s = Settings.Shared;
        s.FolderMode = d.FolderMode;
        s.Overwrite = d.Overwrite;
        s.OpenFolderAfterExtract = d.OpenAfter;
        s.Save();
        PerformExtract(d.Destination, d.FolderMode == FolderMode.Smart, d.FolderMode == FolderMode.Always, d.OnlySelection, d.Overwrite, d.OpenAfter);
    }

    void PerformExtract(string bse, bool smartFolder, bool alwaysNewFolder, bool onlySelection,
                        OverwritePolicy? overwrite = null, bool? openAfter = null)
    {
        var a = Model.Archive;
        if (a == null) return;
        var entries = onlySelection ? Model.SelectedEntries() : null;
        var dest = bse;
        if (alwaysNewFolder) dest = PathSafety.FolderNamedAfter(a.Path, bse);
        else if (smartFolder) dest = PathSafety.SmartDestination(a.Path, entries ?? (IEnumerable<ArchiveEntry>)a.Entries, bse);
        var opts = new ExtractOptions(dest) { Entries = entries, Overwrite = overwrite ?? Settings.Shared.Overwrite, SkipSystemFiles = Settings.Shared.SkipSystemFiles };
        var folder = Model.CurrentFolder;
        if (entries != null && folder != null && folder.Id.Length > 0 && entries.All(e => e.Path.StartsWith(folder.Id + "/", StringComparison.Ordinal)))
            opts.StripPrefix = folder.Id;
        bool open = openAfter ?? Settings.Shared.OpenFolderAfterExtract;
        RunJob(JobKind.Extract, Strings.T("Extracting %@", Path.GetFileName(a.Path)),
               cb => Extractor.Extract(a, opts, cb),
               r => { if (r.Ok && open) Shell.ShowInExplorer(dest, false); },
               dest);
    }

    void Test()
    {
        var a = Model.Archive;
        if (a == null || Busy) return;
        RunJob(JobKind.Test, Strings.T("Testing %@", Path.GetFileName(a.Path)), cb => Extractor.Test(a, cb));
    }

    // MARK: modify

    async void AddFiles(IReadOnlyList<string> paths)
    {
        var a = Model.Archive;
        if (a == null || Busy || paths.Count == 0) return;
        if (!a.CanModify)
        {
            await DialogQueue.MessageAsync(XRoot, Strings.T("Binzip can't modify this archive"),
                Strings.T("%@ archives cannot be modified. Create a new archive instead.", a.FormatName));
            return;
        }
        var folder = Model.CurrentFolder?.Id ?? "";
        var path = a.Path;
        RunJob(JobKind.Modify, Strings.T("Adding to %@", Path.GetFileName(path)),
               cb => ArchiveEditor.Modify(a, paths, folder, null, new CompressOptions { Level = Settings.Shared.DefaultLevel, SkipSystemFiles = Settings.Shared.SkipSystemFiles }, cb),
               r => Reload(path));
    }

    void ChooseFilesToAdd()
    {
        if (Model.Archive == null) return;
        var menu = new MenuFlyout();
        var files = new MenuFlyoutItem { Text = Strings.T("Add Files…"), Icon = new FontIcon { Glyph = "" } };
        files.Click += (_, _) => AddFiles(FileDialogs.PickFiles(_hwnd, Strings.T("Add Files…"), Strings.T("Add")));
        var folders = new MenuFlyoutItem { Text = Strings.T("Add Folder…"), Icon = new FontIcon { Glyph = "" } };
        folders.Click += (_, _) => AddFiles(FileDialogs.PickFolders(_hwnd, Strings.T("Add Folder…"), true, null, Strings.T("Add")));
        menu.Items.Add(files);
        menu.Items.Add(folders);
        menu.ShowAt(AddButton, new FlyoutShowOptions { Placement = FlyoutPlacementMode.BottomEdgeAlignedLeft });
    }

    async Task DeleteSelectionAsync()
    {
        var a = Model.Archive;
        var sel = Model.Selection.ToList();
        if (a == null || sel.Count == 0 || Busy) return;
        if (!a.CanModify)
        {
            await DialogQueue.MessageAsync(XRoot, Strings.T("Binzip can't modify this archive"),
                Strings.T("%@ archives cannot be modified. Create a new archive instead.", a.FormatName));
            return;
        }
        if (!await DialogQueue.ConfirmAsync(XRoot, Strings.T("Delete %d item(s) from the archive?", sel.Count),
                                            Strings.T("This cannot be undone."), Strings.T("Delete"), true)) return;
        var paths = sel.Select(n => n.Id).ToList();
        var path = a.Path;
        RunJob(JobKind.Modify, Strings.T("Deleting from %@", Path.GetFileName(path)),
               cb => ArchiveEditor.Modify(a, [], "", paths, new CompressOptions { Level = Settings.Shared.DefaultLevel }, cb),
               r => Reload(path));
    }

    // MARK: view and drag out

    /// <summary>Extracts to a temporary folder and opens with the default app.</summary>
    void View(IReadOnlyList<TreeNode>? nodes = null)
    {
        var a = Model.Archive;
        if (a == null || Busy) return;
        var files = (nodes ?? Model.Selection).Where(n => !n.IsDirectory && n.Entry != null).ToList();
        if (files.Count == 0) return;
        var temp = Path.Combine(Path.GetTempPath(), "Binzip", Guid.NewGuid().ToString("N")[..8]);
        var opts = new ExtractOptions(temp) { Entries = files.Select(n => n.Entry!).ToList(), Flatten = true, Overwrite = OverwritePolicy.Overwrite };
        RunJob(JobKind.Extract, Strings.T("Opening"), cb => Extractor.Extract(a, opts, cb), r =>
        {
            if (!r.Ok) return;
            CloseSheet();
            foreach (var n in files) Shell.Open(Path.Combine(temp, n.Name));
        });
    }

    /// <summary>Extracts the dragged rows to a temporary folder (runs on a worker thread).</summary>
    List<string> FilesForDrag(List<TreeNode> nodes)
    {
        var a = Model.Archive;
        if (a == null) return [];
        var temp = Path.Combine(Path.GetTempPath(), "Binzip", "drag-" + Guid.NewGuid().ToString("N")[..8]);
        var opts = new ExtractOptions(temp) { Entries = nodes.SelectMany(n => n.AllEntries()).ToList(), Overwrite = OverwritePolicy.Overwrite };
        var folder = nodes[0].Parent;
        if (folder != null && folder.Id.Length > 0) opts.StripPrefix = folder.Id;
        var pw = a.Password;
        var saved = SavedPasswords.ForJobs;
        lock (a) Extractor.Extract(a, opts, new JobCallbacks { SavedPasswords = saved, AskPassword = (_, attempt) => attempt == 0 ? pw : null });
        return nodes.Select(n => Path.Combine(temp, n.Name)).Where(p => File.Exists(p) || Directory.Exists(p)).ToList();
    }

    /// <summary>Files dropped on the window.</summary>
    void HandleDrop(List<string> paths)
    {
        if (Busy) return;
        if (!Model.IsOpen)
        {
            if (paths.Count == 1 && File.Exists(paths[0]) && ViewModels.ArchiveViewModel.LooksLikeArchive(paths[0])) Open(paths[0]);
            else StartNewArchive(paths);
        }
        else AddFiles(paths);
    }

    // MARK: new archive

    public async void StartNewArchive(IReadOnlyList<string>? sources = null)
    {
        await WhenLoadedAsync();
        if (Busy) return;
        var d = new NewArchiveDialog(XRoot, _hwnd, sources ?? []);
        if (await DialogQueue.ShowAsync(d) != ContentDialogResult.Primary || d.Request is not NewArchiveDialog.Result req) return;
        var path = req.Path;
        if (File.Exists(path))
        {
            var choice = await AskReplaceAsync(path);
            if (choice == null) return;
            if (choice == false) path = PathSafety.UniquePath(path);
        }
        RunJob(JobKind.Compress, Strings.T("Compressing %@", Path.GetFileName(path)),
               cb => Compressor.Create(path, req.Files, req.Options, cb),
               r =>
               {
                   if (!r.Ok) return;
                   if (req.OpenAfter) Shell.ShowInExplorer(r.OutputPaths.Count > 0 ? r.OutputPaths : [path]);
               },
               path);
    }

    /// <summary>true = replace, false = keep both, null = cancel.</summary>
    async Task<bool?> AskReplaceAsync(string path)
    {
        var d = new ContentDialog
        {
            XamlRoot = XRoot,
            Title = Strings.T("\"%@\" already exists. Replace it?", Path.GetFileName(path)),
            PrimaryButtonText = Strings.T("Replace"),
            SecondaryButtonText = Strings.T("Keep Both"),
            CloseButtonText = Strings.T("Cancel"),
            DefaultButton = ContentDialogButton.Secondary,
        };
        return await DialogQueue.ShowAsync(d) switch
        {
            ContentDialogResult.Primary => true,
            ContentDialogResult.Secondary => false,
            _ => null,
        };
    }

    // MARK: code page, info, settings

    void ShowCodePageMenu()
    {
        var a = Model.Archive;
        if (a == null) return;
        var menu = new MenuFlyout();
        foreach (var cp in CodePage.All)
        {
            var item = new ToggleMenuFlyoutItem { Text = Strings.T(cp.Label), IsChecked = a.CodePage == cp.Id };
            int id = cp.Id;
            item.Click += (_, _) => ChangeCodePage(id);
            menu.Items.Add(item);
        }
        menu.ShowAt(CodePageButton, new FlyoutShowOptions { Placement = FlyoutPlacementMode.BottomEdgeAlignedLeft });
    }

    async void ChangeCodePage(int cp)
    {
        var a = Model.Archive;
        if (a == null) return;
        try
        {
            a.SetCodePage(cp);
            Model.Rebuild();
        }
        catch (Exception e)
        {
            await DialogQueue.MessageAsync(XRoot, Strings.T("Error"), e.Message);
        }
    }

    async void ShowInfo()
    {
        if (Model.Archive == null || Model.Root == null) return;
        await DialogQueue.ShowAsync(new InfoDialog(XRoot, Model.Archive, Model.Root));
    }

    async void ShowSettings()
    {
        var d = new SettingsDialog(XRoot);
        await DialogQueue.ShowAsync(d);
        if (d.ThemeChanged)
            foreach (var w in App.Current.MainWindows) w.ApplyTheme();
    }

    public void ApplyTheme() => ProgressWindow.ApplyTheme(Root);

    async void ShowAbout() => await DialogQueue.ShowAsync(new AboutDialog(XRoot));

    // MARK: menus

    void BuildMoreMenu()
    {
        MoreMenu.Items.Clear();
        MenuFlyoutItem Item(string text, string glyph, Action action, VirtualKeyModifiersAndKey? key = null)
        {
            var i = new MenuFlyoutItem { Text = text, Icon = new FontIcon { Glyph = glyph } };
            if (key is { } k) i.KeyboardAcceleratorTextOverride = k.Text;
            i.Click += (_, _) => action();
            return i;
        }
        MoreMenu.Items.Add(Item(Strings.T("New Window"), "", () => App.Current.NewWindow(), new("Ctrl+Shift+N")));
        MoreMenu.Items.Add(Item(Strings.T("Open Archive…"), "", ChooseArchiveToOpen, new("Ctrl+O")));
        MoreMenu.Items.Add(Item(Strings.T("New Archive…"), "", () => StartNewArchive(), new("Ctrl+N")));
        MoreMenu.Items.Add(Item(Strings.T("Close Archive"), "", CloseArchive, new("Ctrl+W")));
        MoreMenu.Items.Add(new MenuFlyoutSeparator());
        MoreMenu.Items.Add(Item(Strings.T("Settings…"), "", ShowSettings));
        MoreMenu.Items.Add(Item(Strings.T("About Binzip"), "", ShowAbout));
    }

    readonly record struct VirtualKeyModifiersAndKey(string Text);

    MenuFlyout BuildContextMenu(bool onItems)
    {
        var menu = new MenuFlyout();
        MenuFlyoutItem Item(string text, string glyph, Action action, bool enabled = true)
        {
            var i = new MenuFlyoutItem { Text = text, Icon = new FontIcon { Glyph = glyph }, IsEnabled = enabled };
            i.Click += (_, _) => action();
            return i;
        }
        bool canModify = Model.CanModify;
        if (onItems)
        {
            bool hasFiles = Model.Selection.Any(n => !n.IsDirectory);
            var single = Model.Selection.Count == 1 ? Model.Selection[0] : null;
            if (single?.IsDirectory == true) menu.Items.Add(Item(Strings.T("Open"), "", () => Enter(single)));
            else menu.Items.Add(Item(Strings.T("Open"), "", () => View(), hasFiles));
            menu.Items.Add(new MenuFlyoutSeparator());
            menu.Items.Add(Item(Strings.T("Extract to…"), "", () => Extract(Target.Ask)));
            menu.Items.Add(Item(Strings.T("Extract Here"), "", () => Extract(Target.Here)));
            menu.Items.Add(Item(Strings.T("Extract to Folder (Smart)"), "", () => Extract(Target.Smart)));
            menu.Items.Add(new MenuFlyoutSeparator());
            menu.Items.Add(Item(Strings.T("Delete"), "", () => _ = DeleteSelectionAsync(), canModify));
            menu.Items.Add(Item(Strings.T("Copy Path"), "", () =>
            {
                var dp = new Windows.ApplicationModel.DataTransfer.DataPackage();
                dp.SetText(string.Join("\r\n", Model.Selection.Select(n => n.Id)));
                Windows.ApplicationModel.DataTransfer.Clipboard.SetContent(dp);
            }));
        }
        else
        {
            menu.Items.Add(Item(Strings.T("Add Files…"), "", ChooseFilesToAdd, canModify));
            menu.Items.Add(Item(Strings.T("Extract All…"), "", () => Extract(Target.Ask, false)));
            menu.Items.Add(new MenuFlyoutSeparator());
            menu.Items.Add(Item(Strings.T("Select All"), "", () => FileList.SelectAll()));
        }
        return menu;
    }

    void ShowExtractMenu()
    {
        var menu = new MenuFlyout();
        void Add(string text, string glyph, Action a)
        {
            var i = new MenuFlyoutItem { Text = text, Icon = new FontIcon { Glyph = glyph } };
            i.Click += (_, _) => a();
            menu.Items.Add(i);
        }
        Add(Strings.T("Extract to…"), "", () => Extract(Target.Ask));
        Add(Strings.T("Extract Here"), "", () => Extract(Target.Here));
        Add(Strings.T("Extract to Folder (Smart)"), "", () => Extract(Target.Smart));
        menu.ShowAt(ExtractButton, new FlyoutShowOptions { Placement = FlyoutPlacementMode.BottomEdgeAlignedLeft });
    }

    // MARK: toolbar

    void OnOpenClick(object sender, RoutedEventArgs e) => ChooseArchiveToOpen();

    void OnExtractClick(object sender, RoutedEventArgs e)
    {
        if (Model.IsOpen) ShowExtractMenu();
        else ChooseArchivesToExtract();
    }

    void OnExtractTileClick(object sender, RoutedEventArgs e) => ChooseArchivesToExtract();

    void OnNewClick(object sender, RoutedEventArgs e) => StartNewArchive();

    void OnAddClick(object sender, RoutedEventArgs e) => ChooseFilesToAdd();

    void OnDeleteClick(object sender, RoutedEventArgs e) => _ = DeleteSelectionAsync();

    void OnTestClick(object sender, RoutedEventArgs e) => Test();

    void OnViewClick(object sender, RoutedEventArgs e) => View();

    void OnCodePageClick(object sender, RoutedEventArgs e) => ShowCodePageMenu();

    void OnInfoClick(object sender, RoutedEventArgs e) => ShowInfo();

    // MARK: keyboard accelerators

    bool DialogOpen => Busy || Microsoft.UI.Xaml.Media.VisualTreeHelper.GetOpenPopupsForXamlRoot(XRoot).Any(p => p.Child is ContentDialog);

    void Accel(KeyboardAcceleratorInvokedEventArgs e, Action action)
    {
        e.Handled = true;
        if (!DialogOpen) action();
    }

    void OnOpenAccelerator(KeyboardAccelerator s, KeyboardAcceleratorInvokedEventArgs e) => Accel(e, ChooseArchiveToOpen);
    void OnNewAccelerator(KeyboardAccelerator s, KeyboardAcceleratorInvokedEventArgs e) => Accel(e, () => StartNewArchive());
    void OnNewWindowAccelerator(KeyboardAccelerator s, KeyboardAcceleratorInvokedEventArgs e) => Accel(e, () => App.Current.NewWindow());
    void OnExtractAccelerator(KeyboardAccelerator s, KeyboardAcceleratorInvokedEventArgs e) => Accel(e, () => Extract(Target.Ask));
    void OnExtractSmartAccelerator(KeyboardAccelerator s, KeyboardAcceleratorInvokedEventArgs e) => Accel(e, () => Extract(Target.Smart));
    void OnTestAccelerator(KeyboardAccelerator s, KeyboardAcceleratorInvokedEventArgs e) => Accel(e, Test);
    void OnInfoAccelerator(KeyboardAccelerator s, KeyboardAcceleratorInvokedEventArgs e) => Accel(e, ShowInfo);
    void OnCloseAccelerator(KeyboardAccelerator s, KeyboardAcceleratorInvokedEventArgs e) => Accel(e, () => { if (Model.IsOpen) CloseArchive(); else Close(); });
    void OnFindAccelerator(KeyboardAccelerator s, KeyboardAcceleratorInvokedEventArgs e) => Accel(e, () => { if (Model.IsOpen) SearchBox.Focus(FocusState.Keyboard); });
    void OnRefreshAccelerator(KeyboardAccelerator s, KeyboardAcceleratorInvokedEventArgs e) => Accel(e, () => { if (Model.Archive is Archive a) Reload(a.Path); });
    void OnUpAccelerator(KeyboardAccelerator s, KeyboardAcceleratorInvokedEventArgs e) => Accel(e, Model.GoUp);
}
