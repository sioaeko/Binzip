// SPDX-License-Identifier: MIT
// Binzip for Windows - file list column headers: click to sort (with a direction chevron),
// drag the edges to resize. Widths live in the shared ColumnLayout.

using Binzip.App.ViewModels;
using Binzip.Core;
using Microsoft.UI.Input;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Shapes;

namespace Binzip.App.Controls;

public sealed class ColumnHeader : UserControl
{
    readonly Grid _grid = new() { Height = 32 };
    readonly List<(Button Button, TextBlock Text, FontIcon Arrow)> _cells = [];
    ColumnLayout? _layout;
    ArchiveViewModel? _model;

    /// <summary>Raised when the user clicked a column to sort by it.</summary>
    public event Action<SortColumn>? SortRequested;

    static readonly string[] Titles = ["Name", "Size", "Packed", "Type", "Modified", "Method", "CRC32"];

    public ColumnHeader()
    {
        Content = _grid;
        for (int i = 0; i < ColumnLayout.Columns.Length; i++)
        {
            _grid.ColumnDefinitions.Add(new ColumnDefinition());
            var col = ColumnLayout.Columns[i].Column;
            bool right = col is SortColumn.Size or SortColumn.Packed;
            var text = new TextBlock
            {
                Text = Strings.T(Titles[i]),
                FontSize = 12,
                TextTrimming = TextTrimming.CharacterEllipsis,
                VerticalAlignment = VerticalAlignment.Center,
            };
            var arrow = new FontIcon { FontSize = 9, Glyph = "", Opacity = 0, VerticalAlignment = VerticalAlignment.Center, Margin = new Thickness(4, 1, 0, 0) };
            var inner = new Grid();
            inner.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
            inner.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
            inner.Children.Add(text);
            Grid.SetColumn(arrow, 1);
            inner.Children.Add(arrow);
            if (right) text.TextAlignment = TextAlignment.Right;
            var button = new Button
            {
                Content = inner,
                Style = (Style)Application.Current.Resources["ColumnHeaderButtonStyle"],
                Margin = new Thickness(0, 0, 2, 0),
            };
            button.Click += (_, _) => SortRequested?.Invoke(col);
            Grid.SetColumn(button, i);
            _grid.Children.Add(button);
            _cells.Add((button, text, arrow));

            // resize handle on the right edge
            var grip = new Border
            {
                Width = 9,
                HorizontalAlignment = HorizontalAlignment.Right,
                Margin = new Thickness(0, 0, -5, 0),
                Background = new SolidColorBrush(Microsoft.UI.Colors.Transparent),
                Child = new Rectangle
                {
                    Width = 1,
                    Height = 16,
                    HorizontalAlignment = HorizontalAlignment.Center,
                    Fill = (Brush)Application.Current.Resources["DividerStrokeColorDefaultBrush"],
                },
            };
            Canvas.SetZIndex(grip, 1);
            Grid.SetColumn(grip, i);
            AttachResize(grip, col);
            _grid.Children.Add(grip);
        }
        var line = new Rectangle
        {
            Height = 1,
            VerticalAlignment = VerticalAlignment.Bottom,
            Fill = (Brush)Application.Current.Resources["DividerStrokeColorDefaultBrush"],
        };
        Grid.SetColumnSpan(line, ColumnLayout.Columns.Length);
        _grid.Children.Add(line);
    }

    void AttachResize(Border grip, SortColumn col)
    {
        double startX = 0, startWidth = 0;
        bool dragging = false;
        grip.PointerEntered += (_, _) => ProtectedCursor = InputSystemCursor.Create(InputSystemCursorShape.SizeWestEast);
        grip.PointerExited += (_, _) => { if (!dragging) ProtectedCursor = null; };
        grip.PointerPressed += (s, e) =>
        {
            if (_layout == null) return;
            dragging = true;
            startX = e.GetCurrentPoint(this).Position.X;
            startWidth = _layout.Width(col);
            grip.CapturePointer(e.Pointer);
            e.Handled = true;
        };
        grip.PointerMoved += (s, e) =>
        {
            if (!dragging || _layout == null) return;
            var x = e.GetCurrentPoint(this).Position.X;
            _layout.SetWidth(col, startWidth + (x - startX));
            Relayout();
            e.Handled = true;
        };
        void End(object s, PointerRoutedEventArgs e)
        {
            if (!dragging) return;
            dragging = false;
            grip.ReleasePointerCapture(e.Pointer);
            ProtectedCursor = null;
            _layout?.Save();
        }
        grip.PointerReleased += End;
        grip.PointerCaptureLost += (s, e) => { dragging = false; ProtectedCursor = null; _layout?.Save(); };
        grip.DoubleTapped += (_, e) =>
        {
            // reset to the default width
            if (_layout == null) return;
            _layout.SetWidth(col, ColumnLayout.Columns[(int)col].Default);
            _layout.Save();
            Relayout();
            e.Handled = true;
        };
    }

    public void Bind(ArchiveViewModel model)
    {
        _model = model;
        _layout = model.Layout;
        _layout.PropertyChanged += (_, _) => Relayout();
        model.PropertyChanged += (_, e) =>
        {
            if (e.PropertyName is nameof(ArchiveViewModel.SortColumn) or nameof(ArchiveViewModel.SortAscending)) UpdateArrows();
        };
        Relayout();
        UpdateArrows();
    }

    void Relayout()
    {
        if (_layout == null) return;
        for (int i = 0; i < ColumnLayout.Columns.Length; i++)
            _grid.ColumnDefinitions[i].Width = new GridLength(_layout.Width(ColumnLayout.Columns[i].Column));
        _grid.Width = _layout.TotalWidth;
    }

    void UpdateArrows()
    {
        if (_model == null) return;
        for (int i = 0; i < _cells.Count; i++)
        {
            bool active = ColumnLayout.Columns[i].Column == _model.SortColumn;
            _cells[i].Arrow.Opacity = active ? 0.7 : 0;
            _cells[i].Arrow.Glyph = _model.SortAscending ? "" : "";
            _cells[i].Text.FontWeight = active ? Microsoft.UI.Text.FontWeights.SemiBold : Microsoft.UI.Text.FontWeights.Normal;
        }
    }
}
