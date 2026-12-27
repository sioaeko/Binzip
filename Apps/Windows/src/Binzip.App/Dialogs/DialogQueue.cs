// SPDX-License-Identifier: MIT
// Binzip for Windows - WinUI allows one open ContentDialog per window; this queues the rest
// (for example a password question that arrives while another dialog is still closing).

using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;

namespace Binzip.App.Dialogs;

public static class DialogQueue
{
    static readonly Dictionary<XamlRoot, SemaphoreSlim> Gates = [];

    public static async Task<ContentDialogResult> ShowAsync(ContentDialog dialog)
    {
        var root = dialog.XamlRoot;
        if (!Gates.TryGetValue(root, out var gate))
        {
            gate = new SemaphoreSlim(1, 1);
            Gates[root] = gate;
        }
        await gate.WaitAsync();
        try
        {
            if (dialog.Style == null && Application.Current.Resources.TryGetValue("DefaultContentDialogStyle", out var style))
                dialog.Style = (Style)style;
            dialog.RequestedTheme = (root.Content as FrameworkElement)?.RequestedTheme ?? ElementTheme.Default;
            return await dialog.ShowAsync();
        }
        catch (Exception)
        {
            return ContentDialogResult.None;
        }
        finally
        {
            gate.Release();
        }
    }

    /// <summary>A simple message with one button.</summary>
    public static Task<ContentDialogResult> MessageAsync(XamlRoot root, string title, string text, string? closeText = null)
    {
        var d = new ContentDialog
        {
            XamlRoot = root,
            Title = title,
            Content = new TextBlock { Text = text, TextWrapping = TextWrapping.Wrap, IsTextSelectionEnabled = true, MaxWidth = 440 },
            CloseButtonText = closeText ?? Core.Strings.T("OK"),
            DefaultButton = ContentDialogButton.Close,
        };
        return ShowAsync(d);
    }

    /// <summary>A question with a primary and a cancel button.</summary>
    public static async Task<bool> ConfirmAsync(XamlRoot root, string title, string text, string primary, bool destructive = false)
    {
        var d = new ContentDialog
        {
            XamlRoot = root,
            Title = title,
            Content = new TextBlock { Text = text, TextWrapping = TextWrapping.Wrap, MaxWidth = 440 },
            PrimaryButtonText = primary,
            CloseButtonText = Core.Strings.T("Cancel"),
            DefaultButton = destructive ? ContentDialogButton.Close : ContentDialogButton.Primary,
        };
        return await ShowAsync(d) == ContentDialogResult.Primary;
    }

    /// <summary>
    /// Moves focus to the dialog's default button, so Enter confirms the dialog instead of
    /// pressing whatever control in the content happens to come first.
    /// </summary>
    public static void FocusDefaultButton(ContentDialog dialog)
    {
        var name = dialog.DefaultButton switch
        {
            ContentDialogButton.Primary => "PrimaryButton",
            ContentDialogButton.Secondary => "SecondaryButton",
            ContentDialogButton.Close => "CloseButton",
            _ => null,
        };
        if (name == null) return;
        // The dialog moves focus to its first control once it has opened; go after that.
        dialog.DispatcherQueue.TryEnqueue(Microsoft.UI.Dispatching.DispatcherQueuePriority.Low, () =>
        {
            if (Find(dialog, name) is Button button) button.Focus(FocusState.Keyboard);
        });

        static DependencyObject? Find(DependencyObject parent, string name)
        {
            for (int i = 0; i < VisualTreeHelper.GetChildrenCount(parent); i++)
            {
                var child = VisualTreeHelper.GetChild(parent, i);
                if (child is FrameworkElement f && f.Name == name) return child;
                if (Find(child, name) is { } found) return found;
            }
            return null;
        }
    }
}
