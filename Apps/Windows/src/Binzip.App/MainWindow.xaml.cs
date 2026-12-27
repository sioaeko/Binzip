// SPDX-License-Identifier: MIT
// Binzip for Windows - main window: toolbar, start page or archive browser (folder tree and
// file list), status bar, drag and drop, and the progress sheet.

using System.ComponentModel;
using Binzip.App.Controls;
using Binzip.App.Services;
using Binzip.App.ViewModels;
using Binzip.Core;
using Microsoft.UI.Windowing;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;
using Windows.ApplicationModel.DataTransfer;
using Windows.Storage;
using Windows.System;

namespace Binzip.App;

public sealed partial class MainWindow : Window
{
    public ArchiveViewModel Model { get; } = new();
    readonly IntPtr _hwnd;
    TreeNode? _treeRoot;
    bool _syncingSelection;

    public MainWindow()
    {
        InitializeComponent();
        _hwnd = WinRT.Interop.WindowNative.GetWindowHandle(this);

        // Window chrome: Mica, content in the title bar area, app icon, saved size.
        SystemBackdrop = new MicaBackdrop();
        ExtendsContentIntoTitleBar = true;
        SetTitleBar(AppTitleBar);
        AppWindow.SetIcon(Path.Combine(AppContext.BaseDirectory, "Assets", "Binzip.ico"));
        AppWindow.TitleBar.PreferredHeightOption = TitleBarHeightOption.Tall;
        ProgressWindow.ApplyTheme(Root);
        var s = Settings.Shared;
        var scale = ScaleFactor;
        int w = (int)(Math.Max(760, s.WindowWidth) * scale), h = (int)(Math.Max(480, s.WindowHeight) * scale);
        var area = DisplayArea.GetFromWindowId(AppWindow.Id, DisplayAreaFallback.Primary).WorkArea;
        int offset = App.Current.MainWindows.Count() * (int)(28 * scale);
        w = Math.Min(w, area.Width);
        h = Math.Min(h, area.Height);
        AppWindow.MoveAndResize(new Windows.Graphics.RectInt32(area.X + (area.Width - w) / 2 + offset, area.Y + (area.Height - h) / 2 + offset, w, h));
        SidebarColumn.Width = new GridLength(Math.Clamp(s.SidebarWidth, 160, 480));
        Closed += OnClosed;

        Localize();
        BuildMoreMenu();
        Header.Bind(Model);
        Header.SortRequested += c => Model.SortBy(c);
        FileList.ItemsSource = Model.Rows;
        Model.PropertyChanged += OnModelChanged;
        Model.Rows.CollectionChanged += (_, _) => UpdateEmptyText();
        Progress.CloseRequested += CloseSheet;
        ListScroller.SizeChanged += (_, _) => FitListWidth();
        Model.Layout.PropertyChanged += (_, _) => FitListWidth();
        SetUpSplitter();
        RefreshRecent();
        UpdateUi();
    }

    double ScaleFactor => GetDpiForWindow(_hwnd) / 96.0;

    [System.Runtime.InteropServices.DllImport("user32.dll")]
    static extern uint GetDpiForWindow(IntPtr hwnd);

    public IntPtr Hwnd => _hwnd;

    void OnClosed(object sender, WindowEventArgs e)
    {
        var size = AppWindow.Size;
        var s = Settings.Shared;
        s.WindowWidth = size.Width / ScaleFactor;
        s.WindowHeight = size.Height / ScaleFactor;
        s.SidebarWidth = SidebarColumn.ActualWidth > 0 ? SidebarColumn.ActualWidth : s.SidebarWidth;
        s.Save();
        _job?.Cancel();
        Model.Close();
    }

    // MARK: text

    void Localize()
    {
        OpenButton.Label = Strings.T("Open");
        ExtractButton.Label = Strings.T("Extract");
        NewButton.Label = Strings.T("New");
        AddButton.Label = Strings.T("Add");
        DeleteButton.Label = Strings.T("Delete");
        TestButton.Label = Strings.T("Test");
        ViewButton.Label = Strings.T("View");
        CodePageButton.Label = Strings.T("Code Page");
        InfoButton.Label = Strings.T("Info");
        SearchBox.PlaceholderText = Strings.T("Search");
        ToolTipService.SetToolTip(MoreButton, Strings.T("More"));
        ToolTipService.SetToolTip(UpButton, Strings.T("Up one level"));
        // Icon-only buttons: screen readers and UI Automation need a name too.
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(MoreButton, Strings.T("More"));
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(UpButton, Strings.T("Up one level"));
        ExtractTile.Title = Strings.T("Extract");
        ExtractTile.Subtitle = Strings.T("Unpack ZIP, 7Z, ALZ, EGG, TAR…").Replace("TAR…", "RAR…");
        NewTile.Title = Strings.T("New Archive");
        NewTile.Subtitle = Strings.T("Compress files and folders");
        OpenTile.Title = Strings.T("Open Archive");
        OpenTile.Subtitle = Strings.T("Browse an archive's contents");
        DragHint.Text = Strings.T("Or drag files and archives into this window.");
        RecentHeader.Text = Strings.T("Recent");
        ClearRecentButton.Content = Strings.T("Clear");
        LoadingText.Text = Strings.T("Opening…");
        EncryptedText.Text = Strings.T("Encrypted");
        SolidText.Text = Strings.T("Solid");
    }

    // MARK: state -> UI

    void OnModelChanged(object? sender, PropertyChangedEventArgs e)
    {
        switch (e.PropertyName)
        {
            case nameof(ArchiveViewModel.Root):
                RebuildTree();
                break;
            case nameof(ArchiveViewModel.CurrentFolder):
                SyncTreeSelection();
                UpdatePathBar();
                break;
            case nameof(ArchiveViewModel.StatusText):
                StatusText.Text = Model.StatusText;
                return;
            case nameof(ArchiveViewModel.SearchText):
                if (SearchBox.Text != Model.SearchText) SearchBox.Text = Model.SearchText;
                break;
        }
        UpdateUi();
    }

    void UpdateUi()
    {
        bool open = Model.IsOpen;
        StartPage.Visibility = open ? Visibility.Collapsed : Visibility.Visible;
        Browser.Visibility = open ? Visibility.Visible : Visibility.Collapsed;
        LoadingOverlay.Visibility = Model.IsLoading ? Visibility.Visible : Visibility.Collapsed;
        SearchBox.Visibility = open ? Visibility.Visible : Visibility.Collapsed;
        TitleText.Text = open ? $"{Model.Title} - Binzip" : "Binzip";
        Title = TitleText.Text;

        bool canModify = Model.CanModify;
        bool sel = Model.HasSelection;
        ExtractButton.ShowsMenuIndicator = open;
        AddButton.IsEnabled = canModify;
        DeleteButton.IsEnabled = canModify && sel;
        TestButton.IsEnabled = open;
        ViewButton.IsEnabled = open && Model.Selection.Any(n => !n.IsDirectory);
        CodePageButton.IsEnabled = open;
        CodePageButton.ShowsMenuIndicator = open;
        InfoButton.IsEnabled = open;
        UpButton.IsEnabled = Model.CanGoUp;

        StatusText.Text = Model.StatusText;
        var a = Model.Archive;
        EncryptedBadge.Visibility = a?.IsEncrypted == true ? Visibility.Visible : Visibility.Collapsed;
        SolidText.Visibility = a?.IsSolid == true ? Visibility.Visible : Visibility.Collapsed;
        VolumesText.Visibility = (a?.Volumes.Count ?? 0) > 1 ? Visibility.Visible : Visibility.Collapsed;
        VolumesText.Text = a != null ? Strings.T("%d volumes", a.Volumes.Count) : "";
        FormatPill.Visibility = a != null ? Visibility.Visible : Visibility.Collapsed;
        FormatText.Text = a?.FormatName ?? "";
        UpdateEmptyText();
    }

    void UpdateEmptyText()
    {
        bool empty = Model.IsOpen && Model.Rows.Count == 0;
        EmptyText.Visibility = empty ? Visibility.Visible : Visibility.Collapsed;
        EmptyText.Text = Model.IsSearching ? "∅  " + Model.SearchText : "";
    }

    void FitListWidth()
    {
        // The Name column stretches into free space; the list is at least as wide as the
        // viewport so that row highlights span it.
        Model.Layout.SetViewport(ListScroller.ActualWidth);
        FileList.Width = Math.Max(ListScroller.ActualWidth, Model.Layout.TotalWidth + 24);
    }

    void OnListHorizontalScroll(object? sender, ScrollViewerViewChangedEventArgs e)
        => HeaderScroller.ChangeView(ListScroller.HorizontalOffset, null, null, true);

    void UpdatePathBar()
    {
        var crumbs = Model.CurrentFolder?.Breadcrumb ?? [];
        PathBar.ItemsSource = crumbs.Select(n => n.Name).ToList();
    }

    void OnBreadcrumbClicked(BreadcrumbBar sender, BreadcrumbBarItemClickedEventArgs args)
    {
        var crumbs = Model.CurrentFolder?.Breadcrumb;
        if (crumbs != null && args.Index < crumbs.Count) Model.CurrentFolder = crumbs[args.Index];
    }

    void OnUpClick(object sender, RoutedEventArgs e) => Model.GoUp();

    // MARK: start page

    void RefreshRecent()
    {
        var items = Settings.Shared.ExistingRecent.Take(6).Select(p => new RecentItem(p)).ToList();
        RecentList.ItemsSource = items;
        RecentPanel.Visibility = items.Count > 0 ? Visibility.Visible : Visibility.Collapsed;
    }

    void OnRecentClick(object sender, RoutedEventArgs e)
    {
        if (sender is FrameworkElement { Tag: string path }) Open(path);
    }

    void OnClearRecent(object sender, RoutedEventArgs e)
    {
        Settings.Shared.Recent.Clear();
        Settings.Shared.Save();
        RefreshRecent();
    }

    // MARK: folder tree

    void RebuildTree()
    {
        FolderTree.RootNodes.Clear();
        _treeRoot = Model.Root;
        if (_treeRoot == null) return;
        var rootIcon = Model.Archive != null ? ShellIcons.ForPath(Model.Archive.Path) : null;
        var node = MakeTreeNode(_treeRoot, rootIcon);
        node.IsExpanded = true;
        FolderTree.RootNodes.Add(node);
        Realize(node);
        SyncTreeSelection();
    }

    static TreeViewNode MakeTreeNode(TreeNode n, ImageSource? icon = null)
    {
        var tv = new TreeViewNode { Content = new FolderItem(n, icon ?? ShellIcons.Folder()) };
        tv.HasUnrealizedChildren = n.HasFolders;
        return tv;
    }

    static void Realize(TreeViewNode tv)
    {
        if (!tv.HasUnrealizedChildren) return;
        tv.HasUnrealizedChildren = false;
        foreach (var f in ((FolderItem)tv.Content).Node.Folders) tv.Children.Add(MakeTreeNode(f));
    }

    void OnTreeExpanding(TreeView sender, TreeViewExpandingEventArgs args) => Realize(args.Node);

    void OnTreeItemInvoked(TreeView sender, TreeViewItemInvokedEventArgs args)
    {
        if (_syncingSelection) return;
        if (args.InvokedItem is TreeViewNode { Content: FolderItem f } && f.Node != Model.CurrentFolder) Model.CurrentFolder = f.Node;
    }

    /// <summary>Expands the tree down to the current folder and selects it.</summary>
    void SyncTreeSelection()
    {
        var cur = Model.CurrentFolder;
        if (cur == null || FolderTree.RootNodes.Count == 0) return;
        var tv = FolderTree.RootNodes[0];
        foreach (var part in cur.Breadcrumb.Skip(1))
        {
            Realize(tv);
            tv.IsExpanded = true;
            var next = tv.Children.FirstOrDefault(c => ((FolderItem)c.Content).Node == part);
            if (next == null) break;
            tv = next;
        }
        _syncingSelection = true;
        FolderTree.SelectedNode = tv;
        _syncingSelection = false;
    }

    // MARK: splitter

    double _splitWidth;

    void SetUpSplitter()
    {
        Splitter.DragStarted += () => _splitWidth = SidebarColumn.ActualWidth;
        Splitter.DragDelta += dx => SidebarColumn.Width = new GridLength(Math.Clamp(_splitWidth + dx, 160, 480));
    }

    // MARK: file list

    void OnSelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        Model.SetSelection(FileList.SelectedItems.OfType<RowItem>().Select(r => r.Node));
        UpdateUi();
    }

    void OnListDoubleTapped(object sender, DoubleTappedRoutedEventArgs e)
    {
        if ((e.OriginalSource as FrameworkElement)?.DataContext is RowItem row) Enter(row.Node);
    }

    void Enter(TreeNode node)
    {
        if (node.IsDirectory) Model.CurrentFolder = node;
        else View([node]);
    }

    void OnListKeyDown(object sender, KeyRoutedEventArgs e)
    {
        switch (e.Key)
        {
            case VirtualKey.Enter:
                if (FileList.SelectedItem is RowItem row) Enter(row.Node);
                e.Handled = true;
                break;
            case VirtualKey.Back:
                Model.GoUp();
                e.Handled = true;
                break;
            case VirtualKey.Delete:
                _ = DeleteSelectionAsync();
                e.Handled = true;
                break;
            case VirtualKey.Escape:
                FileList.SelectedItems.Clear();
                e.Handled = true;
                break;
        }
    }

    void OnListRightTapped(object sender, RightTappedRoutedEventArgs e)
    {
        var row = (e.OriginalSource as FrameworkElement)?.DataContext as RowItem;
        if (row != null && !FileList.SelectedItems.Contains(row))
        {
            FileList.SelectedItems.Clear();
            FileList.SelectedItems.Add(row);
        }
        var menu = BuildContextMenu(row != null);
        menu.ShowAt(FileList, e.GetPosition(FileList));
        e.Handled = true;
    }

    void OnSearchChanged(object sender, TextChangedEventArgs e) => Model.SearchText = SearchBox.Text;

    void OnSearchKeyDown(object sender, KeyRoutedEventArgs e)
    {
        if (e.Key == VirtualKey.Escape)
        {
            SearchBox.Text = "";
            FileList.Focus(FocusState.Keyboard);
            e.Handled = true;
        }
        else if (e.Key == VirtualKey.Down)
        {
            FileList.Focus(FocusState.Keyboard);
            if (FileList.Items.Count > 0 && FileList.SelectedIndex < 0) FileList.SelectedIndex = 0;
            e.Handled = true;
        }
    }

    // MARK: drag and drop

    void OnDragOver(object sender, DragEventArgs e)
    {
        if (_job != null || !e.DataView.Contains(StandardDataFormats.StorageItems) || _draggingOut) return;
        e.AcceptedOperation = DataPackageOperation.Copy;
        var text = Model.IsOpen ? Strings.T("Drop to add to this archive") : Strings.T("Drop to open or compress");
        e.DragUIOverride.Caption = text;
        e.DragUIOverride.IsGlyphVisible = true;
        DropText.Text = text;
        DropOverlay.Visibility = Visibility.Visible;
    }

    void OnDragLeave(object sender, DragEventArgs e) => DropOverlay.Visibility = Visibility.Collapsed;

    async void OnDrop(object sender, DragEventArgs e)
    {
        DropOverlay.Visibility = Visibility.Collapsed;
        if (_draggingOut || !e.DataView.Contains(StandardDataFormats.StorageItems)) return;
        var def = e.GetDeferral();
        try
        {
            var items = await e.DataView.GetStorageItemsAsync();
            var paths = items.Select(i => i.Path).Where(p => !string.IsNullOrEmpty(p)).ToList();
            if (paths.Count > 0) HandleDrop(paths);
        }
        finally { def.Complete(); }
    }

    bool _draggingOut;

    /// <summary>Dragging rows out to Explorer extracts them to a temporary folder first.</summary>
    void OnDragItemsStarting(object sender, DragItemsStartingEventArgs e)
    {
        var nodes = e.Items.OfType<RowItem>().Select(r => r.Node).ToList();
        if (nodes.Count == 0 || Model.Archive == null) { e.Cancel = true; return; }
        _draggingOut = true;
        e.Data.RequestedOperation = DataPackageOperation.Copy;
        e.Data.SetDataProvider(StandardDataFormats.StorageItems, async request =>
        {
            var deferral = request.GetDeferral();
            try
            {
                var paths = await Task.Run(() => FilesForDrag(nodes));
                var storage = new List<IStorageItem>();
                foreach (var p in paths)
                {
                    if (Directory.Exists(p)) storage.Add(await StorageFolder.GetFolderFromPathAsync(p));
                    else if (File.Exists(p)) storage.Add(await StorageFile.GetFileFromPathAsync(p));
                }
                request.SetData(storage);
            }
            catch (Exception) { }
            finally { deferral.Complete(); }
        });
    }

    void OnDragItemsCompleted(ListViewBase sender, DragItemsCompletedEventArgs args) => _draggingOut = false;
}
