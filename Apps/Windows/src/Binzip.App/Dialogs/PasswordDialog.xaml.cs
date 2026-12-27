// SPDX-License-Identifier: MIT
// Binzip for Windows - asks for the password of an encrypted archive or entry.

using Binzip.Core;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Windows.System;

namespace Binzip.App.Dialogs;

public sealed partial class PasswordDialog : ContentDialog
{
    public PasswordDialog(XamlRoot root, string itemName, bool wrongBefore)
    {
        InitializeComponent();
        XamlRoot = root;
        Title = null;
        Headline.Text = Strings.T("This file is encrypted. Enter the password.");
        ItemName.Text = itemName;
        ItemName.Visibility = string.IsNullOrEmpty(itemName) ? Visibility.Collapsed : Visibility.Visible;
        WrongText.Text = Strings.T("The password is incorrect. Try again.");
        WrongText.Visibility = wrongBefore ? Visibility.Visible : Visibility.Collapsed;
        Input.PlaceholderText = Strings.T("Password");
        ShowBox.Content = Strings.T("Show password");
        SaveBox.Content = Strings.T("Save this password");
        ToolTipService.SetToolTip(SaveBox, Strings.T("Saved passwords are tried automatically next time. Manage them in Settings."));
        PrimaryButtonText = Strings.T("OK");
        CloseButtonText = Strings.T("Cancel");
        IsPrimaryButtonEnabled = false;
        Opened += (_, _) => Input.Focus(FocusState.Programmatic);
    }

    public string Password => Input.Password;

    void OnPasswordChanged(object sender, RoutedEventArgs e) => IsPrimaryButtonEnabled = Input.Password.Length > 0;

    void OnShowChanged(object sender, RoutedEventArgs e)
        => Input.PasswordRevealMode = ShowBox.IsChecked == true ? PasswordRevealMode.Visible : PasswordRevealMode.Peek;

    void OnKeyDown(object sender, KeyRoutedEventArgs e)
    {
        if (e.Key == VirtualKey.Enter && Input.Password.Length > 0)
        {
            e.Handled = true;
            Result = ContentDialogResult.Primary;
            Hide();
        }
    }

    public ContentDialogResult Result { get; private set; } = ContentDialogResult.None;

    /// <summary>
    /// Shows the dialog; returns the password (null when cancelled) and whether the user wants
    /// it saved once it turns out to be right.
    /// </summary>
    public static async Task<(string? Password, bool Save)> AskAsync(XamlRoot root, string itemName, bool wrongBefore)
    {
        var d = new PasswordDialog(root, itemName, wrongBefore);
        var r = await DialogQueue.ShowAsync(d);
        if (d.Result == ContentDialogResult.Primary) r = ContentDialogResult.Primary;
        var ok = r == ContentDialogResult.Primary && d.Password.Length > 0;
        return (ok ? d.Password : null, ok && d.SaveBox.IsChecked == true);
    }
}
