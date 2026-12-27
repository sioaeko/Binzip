// SPDX-License-Identifier: MIT
// Binzip for Windows - one row of the file list and the shared column layout.

using System.ComponentModel;
using System.Runtime.CompilerServices;
using Binzip.App.Services;
using Binzip.Core;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Media;

namespace Binzip.App.ViewModels;

public enum SortColumn { Name, Size, Packed, Type, Modified, Method, Crc }

/// <summary>Widths of the list columns, shared by the header and every row.</summary>
public sealed class ColumnLayout : INotifyPropertyChanged
{
    public static readonly (SortColumn Column, string Key, double Default, double Min)[] Columns =
    [
        (SortColumn.Name, "name", 220, 140),
        (SortColumn.Size, "size", 88, 60),
        (SortColumn.Packed, "packed", 88, 60),
        (SortColumn.Type, "type", 120, 60),
        (SortColumn.Modified, "modified", 132, 90),
        (SortColumn.Method, "method", 104, 56),
        (SortColumn.Crc, "crc", 92, 72),
    ];

    readonly double[] _widths = Columns.Select(c => c.Default).ToArray();
    double _viewport;

    public event PropertyChangedEventHandler? PropertyChanged;

    public ColumnLayout()
    {
        var saved = Settings.Shared.ColumnWidths;
        for (int i = 0; i < Columns.Length; i++)
            if (saved.TryGetValue(Columns[i].Key, out var w) && w >= Columns[i].Min) _widths[i] = w;
    }

    /// <summary>Width as shown: the Name column also takes the space the others leave free.</summary>
    public double Width(SortColumn c)
    {
        if (c != SortColumn.Name) return _widths[(int)c];
        double others = _widths.Sum() - _widths[0];
        return Math.Max(_widths[0], _viewport - others - 56);
    }

    /// <summary>Width of the visible list area (the Name column stretches to fill it).</summary>
    public void SetViewport(double width)
    {
        if (Math.Abs(_viewport - width) < 0.5) return;
        _viewport = width;
        PropertyChanged?.Invoke(this, new PropertyChangedEventArgs(nameof(NameWidth)));
        PropertyChanged?.Invoke(this, new PropertyChangedEventArgs(nameof(TotalWidth)));
    }

    public void SetWidth(SortColumn c, double w)
    {
        var col = Columns[(int)c];
        w = Math.Max(col.Min, Math.Round(w));
        if (c == SortColumn.Name)
        {
            // dragging the stretched Name column: keep the stretch out of the stored width
            double others = _widths.Sum() - _widths[0];
            if (w <= _viewport - others - 56) w = col.Min;
        }
        if (Math.Abs(_widths[(int)c] - w) < 0.5) return;
        _widths[(int)c] = w;
        PropertyChanged?.Invoke(this, new PropertyChangedEventArgs(c + "Width"));
        if (c != SortColumn.Name) PropertyChanged?.Invoke(this, new PropertyChangedEventArgs(nameof(NameWidth)));
        PropertyChanged?.Invoke(this, new PropertyChangedEventArgs(nameof(TotalWidth)));
    }

    public void Save()
    {
        for (int i = 0; i < Columns.Length; i++) Settings.Shared.ColumnWidths[Columns[i].Key] = _widths[i];
        Settings.Shared.Save();
    }

    public GridLength NameWidth => new(Width(SortColumn.Name));
    public GridLength SizeWidth => new(_widths[1]);
    public GridLength PackedWidth => new(_widths[2]);
    public GridLength TypeWidth => new(_widths[3]);
    public GridLength ModifiedWidth => new(_widths[4]);
    public GridLength MethodWidth => new(_widths[5]);
    public GridLength CrcWidth => new(_widths[6]);
    public double TotalWidth => _widths.Sum() - _widths[0] + Width(SortColumn.Name) + 16;
}

public sealed class RowItem : INotifyPropertyChanged
{
    public TreeNode Node { get; }
    public ColumnLayout Layout { get; }
    readonly bool _showPath;
    ImageSource? _icon;
    bool _iconLoaded;

    public event PropertyChangedEventHandler? PropertyChanged;

    public RowItem(TreeNode node, ColumnLayout layout, bool showPath)
    {
        Node = node;
        Layout = layout;
        _showPath = showPath;
    }

    void Notify([CallerMemberName] string? name = null) => PropertyChanged?.Invoke(this, new PropertyChangedEventArgs(name));

    public string Name => _showPath ? Node.Id : Node.Name;
    public string Id => Node.Id;
    public bool IsDirectory => Node.IsDirectory;

    public ImageSource? Icon
    {
        get
        {
            if (!_iconLoaded)
            {
                _iconLoaded = true;
                _icon = Node.IsDirectory ? ShellIcons.Folder() : ShellIcons.ForName(Node.Name);
            }
            return _icon;
        }
    }

    public string SizeText => Node.IsDirectory && Node.Entry == null && Node.TotalSize == 0 ? "" : Format.Size(Node.Size);
    public string PackedText => Node.Packed >= 0 ? Format.Size(Node.Packed) : "";
    public string TypeText => ShellIcons.TypeName(Node.Name, Node.IsDirectory);
    public string ModifiedText => Format.Date(Node.Modified);
    public string MethodText => Node.IsDirectory ? "" : Node.Entry?.Method ?? "";
    public string CrcText => Node.IsDirectory ? "" : Format.Crc(Node.Entry?.Crc32);
    public Visibility LockVisibility => Node.IsEncrypted ? Visibility.Visible : Visibility.Collapsed;
    public double NameOpacity => Node.Name.StartsWith('.') ? 0.6 : 1;
    public string ToolTip => Node.Id;
}
