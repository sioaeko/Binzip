// SPDX-License-Identifier: MIT
// Binzip for Windows - vertical splitter between the folder tree and the file list.

using Microsoft.UI.Input;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Shapes;

namespace Binzip.App.Controls;

public sealed class Sizer : UserControl
{
    double _start;
    bool _dragging;

    /// <summary>Total horizontal movement since the drag started.</summary>
    public event Action<double>? DragDelta;
    public event Action? DragStarted;
    public event Action? DragCompleted;

    public Sizer()
    {
        Width = 7;
        Margin = new Thickness(-3, 0, -3, 0);
        Background = new SolidColorBrush(Microsoft.UI.Colors.Transparent);
        Content = new Rectangle
        {
            Width = 1,
            HorizontalAlignment = HorizontalAlignment.Center,
            Fill = (Brush)Application.Current.Resources["DividerStrokeColorDefaultBrush"],
        };
        ProtectedCursor = InputSystemCursor.Create(InputSystemCursorShape.SizeWestEast);
        PointerPressed += OnPressed;
        PointerMoved += OnMoved;
        PointerReleased += OnReleased;
        PointerCaptureLost += (_, _) => End();
    }

    void OnPressed(object sender, PointerRoutedEventArgs e)
    {
        _dragging = true;
        _start = e.GetCurrentPoint(null).Position.X;
        CapturePointer(e.Pointer);
        DragStarted?.Invoke();
        e.Handled = true;
    }

    void OnMoved(object sender, PointerRoutedEventArgs e)
    {
        if (!_dragging) return;
        DragDelta?.Invoke(e.GetCurrentPoint(null).Position.X - _start);
        e.Handled = true;
    }

    void OnReleased(object sender, PointerRoutedEventArgs e)
    {
        ReleasePointerCapture(e.Pointer);
        End();
    }

    void End()
    {
        if (!_dragging) return;
        _dragging = false;
        DragCompleted?.Invoke();
    }
}
