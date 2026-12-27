// SPDX-License-Identifier: MIT
// Binzip for Windows - state of one window: the opened archive, the current folder, search,
// sorting and the list rows.

using System.Collections.ObjectModel;
using System.ComponentModel;
using System.Runtime.CompilerServices;
using Binzip.Engine;
using Binzip.Core;

namespace Binzip.App.ViewModels;

public sealed class ArchiveViewModel : INotifyPropertyChanged
{
    Archive? _archive;
    TreeNode? _root;
    TreeNode? _currentFolder;
    string _searchText = "";
    SortColumn _sortColumn = SortColumn.Name;
    bool _sortAscending = true;
    bool _isLoading;

    public event PropertyChangedEventHandler? PropertyChanged;

    public ObservableCollection<RowItem> Rows { get; } = [];
    public ColumnLayout Layout { get; } = new();

    void Notify([CallerMemberName] string? name = null) => PropertyChanged?.Invoke(this, new PropertyChangedEventArgs(name));

    public Archive? Archive => _archive;
    public TreeNode? Root => _root;
    public bool IsOpen => _archive != null;
    public bool CanModify => _archive?.CanModify ?? false;

    public bool IsLoading
    {
        get => _isLoading;
        set { _isLoading = value; Notify(); }
    }

    public string Title => _archive != null ? Path.GetFileName(_archive.Path) : "Binzip";

    public TreeNode? CurrentFolder
    {
        get => _currentFolder;
        set
        {
            if (_currentFolder == value) return;
            _currentFolder = value;
            if (_searchText.Length > 0) _searchText = "";
            Notify();
            Notify(nameof(SearchText));
            Notify(nameof(CanGoUp));
            RebuildRows();
        }
    }

    public bool CanGoUp => _currentFolder?.Parent != null;

    public string SearchText
    {
        get => _searchText;
        set
        {
            if (_searchText == value) return;
            _searchText = value;
            Notify();
            RebuildRows();
        }
    }

    public SortColumn SortColumn => _sortColumn;
    public bool SortAscending => _sortAscending;

    public void SortBy(SortColumn column)
    {
        if (_sortColumn == column) _sortAscending = !_sortAscending;
        else
        {
            _sortColumn = column;
            _sortAscending = true;
        }
        Notify(nameof(SortColumn));
        Notify(nameof(SortAscending));
        RebuildRows();
    }

    public void Loaded(Archive archive)
    {
        _archive?.Dispose();
        _archive = archive;
        _root = TreeNode.Build(archive.Entries, Path.GetFileName(archive.Path));
        _currentFolder = _root;
        _searchText = "";
        IsLoading = false;
        NotifyAll();
        RebuildRows();
    }

    /// <summary>Rebuilds the tree after a code page change, keeping the current folder when possible.</summary>
    public void Rebuild()
    {
        if (_archive == null) return;
        var path = _currentFolder?.Id ?? "";
        _root = TreeNode.Build(_archive.Entries, Path.GetFileName(_archive.Path));
        _currentFolder = _root.Find(path) ?? _root;
        NotifyAll();
        RebuildRows();
    }

    public void Close()
    {
        _archive?.Dispose();
        _archive = null;
        _root = null;
        _currentFolder = null;
        _searchText = "";
        Rows.Clear();
        NotifyAll();
    }

    /// <summary>Releases the archive file (before it is rewritten) without forgetting the view state.</summary>
    public string? Detach()
    {
        var p = _archive?.Path;
        _archive?.Dispose();
        return p;
    }

    void NotifyAll()
    {
        Notify(nameof(Archive));
        Notify(nameof(Root));
        Notify(nameof(IsOpen));
        Notify(nameof(CanModify));
        Notify(nameof(Title));
        Notify(nameof(CurrentFolder));
        Notify(nameof(SearchText));
        Notify(nameof(CanGoUp));
        Notify(nameof(StatusText));
    }

    public void GoUp()
    {
        if (_currentFolder?.Parent is TreeNode p) CurrentFolder = p;
    }

    public bool IsSearching => _searchText.Length > 0;

    void RebuildRows()
    {
        Rows.Clear();
        var folder = _currentFolder;
        if (folder == null)
        {
            Notify(nameof(StatusText));
            return;
        }
        IEnumerable<TreeNode> nodes = folder.Children;
        bool searching = _searchText.Length > 0;
        if (searching) nodes = folder.Descendants().Where(n => n.Name.Contains(_searchText, StringComparison.CurrentCultureIgnoreCase));
        var list = nodes.ToList();
        list.Sort(Comparer);
        foreach (var n in list) Rows.Add(new RowItem(n, Layout, searching));
        Notify(nameof(StatusText));
    }

    int Comparer(TreeNode a, TreeNode b)
    {
        // Folders stay on top for name and type order, like Explorer.
        if (_sortColumn is SortColumn.Name or SortColumn.Type && a.IsDirectory != b.IsDirectory)
            return a.IsDirectory ? -1 : 1;
        int r = _sortColumn switch
        {
            SortColumn.Size => a.Size.CompareTo(b.Size),
            SortColumn.Packed => a.Packed.CompareTo(b.Packed),
            SortColumn.Type => string.Compare(a.Kind, b.Kind, StringComparison.CurrentCultureIgnoreCase),
            SortColumn.Modified => Nullable.Compare(a.Modified, b.Modified),
            SortColumn.Method => string.Compare(a.Entry?.Method ?? "", b.Entry?.Method ?? "", StringComparison.CurrentCultureIgnoreCase),
            SortColumn.Crc => Nullable.Compare(a.Entry?.Crc32, b.Entry?.Crc32),
            _ => 0,
        };
        if (r == 0) r = TreeNode.NaturalCompare(_searchText.Length > 0 ? a.Id : a.Name, _searchText.Length > 0 ? b.Id : b.Name);
        return _sortAscending ? r : -r;
    }

    // MARK: selection and status

    List<TreeNode> _selection = [];

    public IReadOnlyList<TreeNode> Selection => _selection;

    public void SetSelection(IEnumerable<TreeNode> nodes)
    {
        _selection = nodes.ToList();
        Notify(nameof(Selection));
        Notify(nameof(HasSelection));
        Notify(nameof(StatusText));
    }

    public bool HasSelection => _selection.Count > 0;

    /// <summary>Entries for the current selection (folders expanded), or null for everything.</summary>
    public List<ArchiveEntry>? SelectedEntries() => _selection.Count == 0 ? null : _selection.SelectMany(n => n.AllEntries()).ToList();

    public string StatusText
    {
        get
        {
            if (_archive == null || _root == null) return Strings.T("Drop files here to open or compress them");
            if (_selection.Count > 0)
                return Strings.T("%d selected, %@", _selection.Count, Format.Size(_selection.Sum(n => n.Size)));
            double ratio = _root.TotalSize > 0 ? (double)_archive.ArchiveFileSize / _root.TotalSize * 100 : 0;
            return Strings.T("%d files, %@ (compressed %@, %.0f%%)", _root.FileCount, Format.Size(_root.TotalSize),
                             Format.Size(_archive.ArchiveFileSize), ratio);
        }
    }

    public static bool LooksLikeArchive(string path)
    {
        var n = Path.GetFileName(path).ToLowerInvariant();
        return SupportedFormats.Readable.Any(e => n.EndsWith("." + e))
            || System.Text.RegularExpressions.Regex.IsMatch(n, @"\.(\d{3}|z\d\d|a\d\d|r\d\d)$");
    }
}
