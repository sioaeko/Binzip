// SPDX-License-Identifier: MIT
// Binzip for Windows - large toolbar button: a colored pictogram over a small label, with a
// subtle rounded hover background (like the macOS app's toolbar).

using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;

namespace Binzip.App.Controls;

public sealed class ToolbarButton : Button
{
    readonly Pictogram _icon = new() { Width = 24, Height = 24, HorizontalAlignment = HorizontalAlignment.Center };
    readonly TextBlock _label = new() { FontSize = 12, TextAlignment = TextAlignment.Center, HorizontalAlignment = HorizontalAlignment.Center, TextTrimming = TextTrimming.CharacterEllipsis };
    readonly FontIcon _chevron = new() { Glyph = "", FontSize = 8, Margin = new Thickness(3, 1, 0, 0), Visibility = Visibility.Collapsed, VerticalAlignment = VerticalAlignment.Center };

    public static readonly DependencyProperty LabelProperty = DependencyProperty.Register(
        nameof(Label), typeof(string), typeof(ToolbarButton), new PropertyMetadata("", (d, e) => ((ToolbarButton)d).Update()));

    public static readonly DependencyProperty KindProperty = DependencyProperty.Register(
        nameof(Kind), typeof(PictogramKind), typeof(ToolbarButton), new PropertyMetadata(PictogramKind.None, (d, e) => ((ToolbarButton)d).Update()));

    public static readonly DependencyProperty ShowsMenuIndicatorProperty = DependencyProperty.Register(
        nameof(ShowsMenuIndicator), typeof(bool), typeof(ToolbarButton), new PropertyMetadata(false, (d, e) => ((ToolbarButton)d).Update()));

    public string Label { get => (string)GetValue(LabelProperty); set => SetValue(LabelProperty, value); }
    public PictogramKind Kind { get => (PictogramKind)GetValue(KindProperty); set => SetValue(KindProperty, value); }
    public bool ShowsMenuIndicator { get => (bool)GetValue(ShowsMenuIndicatorProperty); set => SetValue(ShowsMenuIndicatorProperty, value); }

    public ToolbarButton()
    {
        var labelRow = new StackPanel { Orientation = Orientation.Horizontal, HorizontalAlignment = HorizontalAlignment.Center };
        labelRow.Children.Add(_label);
        labelRow.Children.Add(_chevron);
        var stack = new StackPanel { Spacing = 3, HorizontalAlignment = HorizontalAlignment.Center };
        stack.Children.Add(_icon);
        stack.Children.Add(labelRow);
        Content = stack;

        MinWidth = 62;
        MaxWidth = 96;
        Padding = new Thickness(8, 6, 8, 5);
        CornerRadius = new CornerRadius(7);
        BorderThickness = new Thickness(0);
        Background = new SolidColorBrush(Microsoft.UI.Colors.Transparent);
        VerticalAlignment = VerticalAlignment.Stretch;

        // Lightweight styling: no resting background, subtle fills on hover / press.
        ApplyThemeBrushes();
        ActualThemeChanged += (_, _) => ApplyThemeBrushes();
        IsEnabledChanged += (_, _) => Update();
    }

    void ApplyThemeBrushes()
    {
        var clear = new SolidColorBrush(Microsoft.UI.Colors.Transparent);
        Resources["ButtonBackground"] = clear;
        Resources["ButtonBackgroundPointerOver"] = Services.ThemeResources.Brush(this, "SubtleFillColorSecondaryBrush");
        Resources["ButtonBackgroundPressed"] = Services.ThemeResources.Brush(this, "SubtleFillColorTertiaryBrush");
        Resources["ButtonBackgroundDisabled"] = clear;
        Resources["ButtonBorderBrush"] = clear;
        Resources["ButtonBorderBrushPointerOver"] = clear;
        Resources["ButtonBorderBrushPressed"] = clear;
        Resources["ButtonBorderBrushDisabled"] = clear;
        Resources["ButtonForegroundPressed"] = Services.ThemeResources.Brush(this, "TextFillColorPrimaryBrush");
    }

    void Update()
    {
        _label.Text = Label;
        _icon.Kind = Kind;
        _icon.Opacity = IsEnabled ? 1 : 0.35;
        _label.Opacity = IsEnabled ? 1 : 0.5;
        _chevron.Visibility = ShowsMenuIndicator ? Visibility.Visible : Visibility.Collapsed;
        _chevron.Opacity = IsEnabled ? 0.6 : 0.3;
        ToolTipService.SetToolTip(this, Label);
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(this, Label);
    }
}
