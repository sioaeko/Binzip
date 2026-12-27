// SPDX-License-Identifier: MIT
// Binzip for Windows - large start page tile (Extract / New Archive / Open Archive) that tints
// itself with its accent color on hover.

using Microsoft.UI.Input;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Automation.Peers;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;
using Windows.System;
using Windows.UI;

namespace Binzip.App.Controls;

public sealed class StartTile : UserControl
{
    readonly Border _card;
    readonly Pictogram _icon = new() { Width = 64, Height = 64, HorizontalAlignment = HorizontalAlignment.Center };
    readonly TextBlock _title = new() { FontSize = 18, FontWeight = Microsoft.UI.Text.FontWeights.SemiBold, HorizontalAlignment = HorizontalAlignment.Center, TextAlignment = TextAlignment.Center };
    readonly TextBlock _subtitle = new() { FontSize = 13, TextWrapping = TextWrapping.WrapWholeWords, TextAlignment = TextAlignment.Center, HorizontalAlignment = HorizontalAlignment.Center, MaxWidth = 172 };
    bool _hover, _pressed;

    public event RoutedEventHandler? Click;

    public static readonly DependencyProperty KindProperty = DependencyProperty.Register(
        nameof(Kind), typeof(PictogramKind), typeof(StartTile), new PropertyMetadata(PictogramKind.None, (d, _) => ((StartTile)d).Update()));
    public static readonly DependencyProperty TintColorProperty = DependencyProperty.Register(
        nameof(TintColor), typeof(Color), typeof(StartTile), new PropertyMetadata(Microsoft.UI.Colors.Gray, (d, _) => ((StartTile)d).Update()));

    public PictogramKind Kind { get => (PictogramKind)GetValue(KindProperty); set => SetValue(KindProperty, value); }
    public Color TintColor { get => (Color)GetValue(TintColorProperty); set => SetValue(TintColorProperty, value); }

    public string Title { get => _title.Text; set { _title.Text = value; AutomationProperties.SetName(this, value); } }
    public string Subtitle { get => _subtitle.Text; set => _subtitle.Text = KeepWordsTogether(value); }

    /// <summary>
    /// Hangul may break between any two syllables; joining the letters of each word keeps line
    /// breaks at spaces, as Korean text is normally wrapped.
    /// </summary>
    static string KeepWordsTogether(string s)
    {
        var sb = new System.Text.StringBuilder(s.Length * 2);
        for (int i = 0; i < s.Length; i++)
        {
            sb.Append(s[i]);
            if (i + 1 < s.Length && !char.IsWhiteSpace(s[i]) && !char.IsWhiteSpace(s[i + 1])) sb.Append('\u2060');
        }
        return sb.ToString();
    }

    public StartTile()
    {
        var stack = new StackPanel { Spacing = 10, VerticalAlignment = VerticalAlignment.Top, HorizontalAlignment = HorizontalAlignment.Center, Margin = new Thickness(0, 34, 0, 0) };
        stack.Children.Add(_icon);
        stack.Children.Add(_title);
        stack.Children.Add(_subtitle);
        _card = new Border
        {
            Width = 196,
            Height = 196,
            CornerRadius = new CornerRadius(16),
            BorderThickness = new Thickness(1),
            Child = stack,
        };
        Content = _card;
        IsTabStop = true;
        UseSystemFocusVisuals = true;
        FocusVisualMargin = new Thickness(-3);
        PointerEntered += (_, _) => { _hover = true; Update(); };
        PointerExited += (_, _) => { _hover = false; _pressed = false; Update(); };
        PointerCanceled += (_, _) => { _pressed = false; Update(); };
        PointerPressed += (_, e) => { _pressed = true; Update(); };
        PointerReleased += OnReleased;
        KeyDown += OnKeyDown;
        ActualThemeChanged += (_, _) => Update();
        Loaded += (_, _) => Update();
        ProtectedCursor = InputSystemCursor.Create(InputSystemCursorShape.Hand);
    }

    void OnReleased(object sender, PointerRoutedEventArgs e)
    {
        bool fire = _pressed;
        _pressed = false;
        Update();
        if (fire) Click?.Invoke(this, new RoutedEventArgs());
    }

    void OnKeyDown(object sender, KeyRoutedEventArgs e)
    {
        if (e.Key is VirtualKey.Enter or VirtualKey.Space)
        {
            e.Handled = true;
            Click?.Invoke(this, new RoutedEventArgs());
        }
    }

    void Update()
    {
        _icon.Kind = Kind;
        _subtitle.Foreground = Services.ThemeResources.Brush(this, "TextFillColorSecondaryBrush");
        var c = TintColor;
        if (_hover)
        {
            _card.Background = new SolidColorBrush(Color.FromArgb((byte)(_pressed ? 52 : 31), c.R, c.G, c.B));
            _card.BorderBrush = new SolidColorBrush(Color.FromArgb(128, c.R, c.G, c.B));
        }
        else
        {
            _card.Background = Services.ThemeResources.Brush(this, "TileFillBrush");
            _card.BorderBrush = Services.ThemeResources.Brush(this, "TileStrokeBrush");
        }
        _card.Scale = _pressed ? new System.Numerics.Vector3(0.98f, 0.98f, 1) : System.Numerics.Vector3.One;
        _card.CenterPoint = new System.Numerics.Vector3(98, 98, 0);
    }

    protected override AutomationPeer OnCreateAutomationPeer() => new FrameworkElementAutomationPeer(this);
}
