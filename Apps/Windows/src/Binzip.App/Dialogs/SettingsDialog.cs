// SPDX-License-Identifier: MIT
// Binzip for Windows - preferences: general (extract, overwrite, progress, code page, theme),
// compression defaults and Explorer integration.

using Binzip.Engine;
using Binzip.Core;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;

namespace Binzip.App.Dialogs;

public sealed class SettingsDialog : ContentDialog
{
    readonly Settings _s = Settings.Shared;
    readonly Grid _pages = new();
    readonly ThemeMode _startTheme;
    public bool ThemeChanged => _s.Theme != _startTheme;

    public SettingsDialog(XamlRoot root)
    {
        XamlRoot = root;
        Style = (Style)Application.Current.Resources["DefaultContentDialogStyle"];
        // The default 548 px limit leaves less than the 520 px page; let the dialog grow to fit it.
        Resources["ContentDialogMaxWidth"] = 600d;
        Title = Strings.T("Settings");
        CloseButtonText = Strings.T("Close");
        DefaultButton = ContentDialogButton.Close;
        _startTheme = _s.Theme;

        var bar = new SelectorBar();
        var general = new SelectorBarItem { Text = Strings.T("General"), Icon = new FontIcon { Glyph = "" }, IsSelected = true };
        var compression = new SelectorBarItem { Text = Strings.T("Compression"), Icon = new FontIcon { Glyph = "" } };
        var passwords = new SelectorBarItem { Text = Strings.T("Passwords"), Icon = new FontIcon { Glyph = "" } };
        var explorer = new SelectorBarItem { Text = Strings.T("Explorer"), Icon = new FontIcon { Glyph = "" } };
        bar.Items.Add(general);
        bar.Items.Add(compression);
        bar.Items.Add(passwords);
        bar.Items.Add(explorer);

        var pages = new[] { GeneralPage(), CompressionPage(), PasswordsPage(), ExplorerPage() };
        foreach (var p in pages) _pages.Children.Add(p);
        void Show(int i)
        {
            for (int k = 0; k < pages.Length; k++) pages[k].Visibility = k == i ? Visibility.Visible : Visibility.Collapsed;
        }
        bar.SelectionChanged += (_, _) => Show(bar.Items.IndexOf(bar.SelectedItem));
        Show(0);

        var panel = new StackPanel { Width = 520, Spacing = 12 };
        panel.Children.Add(bar);
        panel.Children.Add(_pages);
        Content = panel;
        Closed += (_, _) => _s.Save();
    }

    static Border Card(params UIElement[] children)
    {
        var stack = new StackPanel { Spacing = 12 };
        foreach (var c in children) stack.Children.Add(c);
        return new Border { Style = (Style)Application.Current.Resources["SettingsCardStyle"], Child = stack };
    }

    static Grid Labeled(string label, FrameworkElement control)
    {
        var g = new Grid { ColumnSpacing = 12 };
        g.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        g.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        var t = new TextBlock { Text = label, VerticalAlignment = VerticalAlignment.Center, TextWrapping = TextWrapping.Wrap };
        g.Children.Add(t);
        Grid.SetColumn(control, 1);
        control.MinWidth = 220;
        g.Children.Add(control);
        return g;
    }

    static ComboBox Combo(IEnumerable<string> items, int selected, Action<int> changed)
    {
        var c = new ComboBox();
        foreach (var i in items) c.Items.Add(i);
        c.SelectedIndex = selected;
        c.SelectionChanged += (_, _) => { if (c.SelectedIndex >= 0) changed(c.SelectedIndex); };
        return c;
    }

    static ToggleSwitch Toggle(bool on, Action<bool> changed)
    {
        var t = new ToggleSwitch { IsOn = on, OnContent = "", OffContent = "", MinWidth = 0 };
        t.Toggled += (_, _) => changed(t.IsOn);
        return t;
    }

    FrameworkElement GeneralPage()
    {
        var folder = Combo(new[] { "Smart (new folder only when needed)", "Always create a folder named after the archive", "Extract directly into the destination" }
            .Select(x => Strings.T(x)), (int)_s.FolderMode, i => _s.FolderMode = (FolderMode)i);
        var overwrite = Combo(new[] { "Ask", "Overwrite", "Skip", "Rename automatically", "Overwrite if newer" }.Select(x => Strings.T(x)),
            (int)_s.Overwrite, i => _s.Overwrite = (OverwritePolicy)i);
        var codePages = CodePage.All.ToList();
        var cp = Combo(codePages.Select(c => Strings.T(c.Label)), Math.Max(0, codePages.FindIndex(c => c.Id == _s.CodePage)), i => _s.CodePage = codePages[i].Id);
        var theme = Combo(new[] { "Use system setting", "Light", "Dark" }.Select(x => Strings.T(x)), (int)_s.Theme, i => _s.Theme = (ThemeMode)i);
        var langNote = new TextBlock
        {
            Text = Strings.T("Restart Binzip to apply the language."),
            Style = (Style)Application.Current.Resources["CaptionTextBlockStyle"],
            Visibility = Visibility.Collapsed,
        };
        var lang = Combo(new[] { Strings.T("Use system setting"), "English", "한국어" },
            _s.Language switch { "en" => 1, "ko" => 2, _ => 0 },
            i => { _s.Language = i switch { 1 => "en", 2 => "ko", _ => "" }; langNote.Visibility = Visibility.Visible; });
        var page = new StackPanel { Spacing = 8 };
        page.Children.Add(Card(
            Labeled(Strings.T("Extract into"), folder),
            Labeled(Strings.T("When a file exists"), overwrite),
            Labeled(Strings.T("Show extracted files in Explorer"), Toggle(_s.OpenFolderAfterExtract, v => _s.OpenFolderAfterExtract = v)),
            Labeled(Strings.T("Close the progress window when finished"), Toggle(_s.CloseProgressWhenDone, v => _s.CloseProgressWhenDone = v)),
            Labeled(Strings.T("Ignore system files (.DS_Store, __MACOSX, Thumbs.db)"), Toggle(_s.SkipSystemFiles, v => _s.SkipSystemFiles = v)),
            Labeled(Strings.T("Default code page for old archives"), cp)));
        page.Children.Add(Card(
            Labeled(Strings.T("Theme"), theme),
            Labeled(Strings.T("Language"), lang),
            langNote));
        return page;
    }

    FrameworkElement CompressionPage()
    {
        var formats = OutputFormats.All;
        var format = Combo(formats.Select(f => f.DisplayName()), Math.Max(0, Array.IndexOf(formats, _s.OutputFormat)), i => _s.DefaultFormat = formats[i].Id());
        var level = new NumberBox { Minimum = 0, Maximum = 9, Value = _s.DefaultLevel, SpinButtonPlacementMode = NumberBoxSpinButtonPlacementMode.Inline };
        level.ValueChanged += (_, _) => { if (!double.IsNaN(level.Value)) _s.DefaultLevel = (int)Math.Clamp(level.Value, 0, 9); };
        var enc = Combo(["AES-256", "AES-128", "ZipCrypto"], _s.ZipEncryption switch { "aes128" => 1, "zipcrypto" => 2, _ => 0 },
            i => _s.ZipEncryption = i switch { 1 => "aes128", 2 => "zipcrypto", _ => "aes256" });
        var page = new StackPanel { Spacing = 8 };
        page.Children.Add(Card(
            Labeled(Strings.T("Default format"), format),
            Labeled(Strings.T("Compression level"), level),
            Labeled(Strings.T("ZIP encryption"), enc)));
        return page;
    }

    /// <summary>The password manager: saved passwords are tried before Binzip asks for one.</summary>
    FrameworkElement PasswordsPage()
    {
        TextBlock Note(string key) => new()
        {
            Text = Strings.T(key),
            TextWrapping = TextWrapping.Wrap,
            Foreground = Services.ThemeResources.Brush(_pages, "TextFillColorSecondaryBrush"),
            Style = (Style)Application.Current.Resources["CaptionTextBlockStyle"],
        };

        var list = new StackPanel { Spacing = 2 };
        var empty = Note("No saved passwords.");
        var show = new CheckBox { Content = Strings.T("Show passwords") };
        var removeAll = new Button { Content = Strings.T("Remove All") };
        void Refresh()
        {
            list.Children.Clear();
            var all = SavedPasswords.All;
            foreach (var pw in all)
            {
                var row = new Grid { ColumnSpacing = 8 };
                row.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
                row.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
                var text = new TextBlock
                {
                    Text = show.IsChecked == true ? pw : new string('•', Math.Min(12, Math.Max(6, pw.Length))),
                    VerticalAlignment = VerticalAlignment.Center,
                    TextTrimming = TextTrimming.CharacterEllipsis,
                    FontFamily = new Microsoft.UI.Xaml.Media.FontFamily("Cascadia Mono, Consolas"),
                };
                var remove = new Button { Content = new FontIcon { Glyph = "", FontSize = 11 }, Padding = new Thickness(8, 6, 8, 6) };
                ToolTipService.SetToolTip(remove, Strings.T("Remove"));
                Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(remove, Strings.T("Remove"));
                var value = pw;
                remove.Click += (_, _) => { SavedPasswords.Remove(value); Refresh(); };
                Grid.SetColumn(remove, 1);
                row.Children.Add(text);
                row.Children.Add(remove);
                list.Children.Add(row);
            }
            empty.Visibility = all.Count == 0 ? Visibility.Visible : Visibility.Collapsed;
            removeAll.IsEnabled = all.Count > 0;
        }
        show.Checked += (_, _) => Refresh();
        show.Unchecked += (_, _) => Refresh();
        // A second click confirms (a dialog cannot open another dialog on top of itself).
        bool confirming = false;
        removeAll.Click += (_, _) =>
        {
            if (!confirming)
            {
                confirming = true;
                removeAll.Content = Strings.T("Click again to remove all");
                return;
            }
            confirming = false;
            removeAll.Content = Strings.T("Remove All");
            SavedPasswords.Clear();
            Refresh();
        };

        var input = new PasswordBox { PlaceholderText = Strings.T("New password"), PasswordRevealMode = PasswordRevealMode.Peek };
        var add = new Button { Content = Strings.T("Add"), IsEnabled = false };
        input.PasswordChanged += (_, _) => add.IsEnabled = input.Password.Length > 0;
        void AddPassword()
        {
            if (input.Password.Length == 0) return;
            SavedPasswords.Add(input.Password);
            input.Password = "";
            Refresh();
        }
        add.Click += (_, _) => AddPassword();
        input.KeyDown += (_, e) =>
        {
            if (e.Key == Windows.System.VirtualKey.Enter) { e.Handled = true; AddPassword(); }
        };
        var addRow = new Grid { ColumnSpacing = 8 };
        addRow.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        addRow.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        Grid.SetColumn(add, 1);
        addRow.Children.Add(input);
        addRow.Children.Add(add);

        var scroll = new ScrollViewer { Content = list, MaxHeight = 190 };
        var footer = new Grid();
        footer.Children.Add(show);
        removeAll.HorizontalAlignment = HorizontalAlignment.Right;
        footer.Children.Add(removeAll);
        Refresh();

        var page = new StackPanel { Spacing = 8 };
        page.Children.Add(Card(
            Labeled(Strings.T("Try saved passwords automatically"), Toggle(_s.TrySavedPasswords, v => _s.TrySavedPasswords = v)),
            Note("When an archive is encrypted, Binzip tries these passwords before asking. They are encrypted for your Windows account.")));
        page.Children.Add(Card(addRow, scroll, empty, footer));
        return page;
    }

    FrameworkElement ExplorerPage()
    {
        var status = new TextBlock { Style = (Style)Application.Current.Resources["CaptionTextBlockStyle"], TextWrapping = TextWrapping.Wrap };
        void Refresh() => status.Text = ShellIntegration.IsRegistered ? Strings.T("Shell integration registered.") : "";
        var register = new Button { Content = Strings.T("Register shell integration"), Style = (Style)Application.Current.Resources["AccentButtonStyle"] };
        register.Click += (_, _) =>
        {
            ShellIntegration.Register();
            Refresh();
        };
        var unregister = new Button { Content = Strings.T("Remove shell integration") };
        unregister.Click += (_, _) =>
        {
            ShellIntegration.Unregister();
            status.Text = Strings.T("Shell integration removed.");
        };
        var buttons = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8 };
        buttons.Children.Add(register);
        buttons.Children.Add(unregister);
        var defaults = new Button { Content = Strings.T("Open Default Apps Settings") };
        defaults.Click += (_, _) => Services.Shell.OpenUrl("ms-settings:defaultapps?registeredAppUser=Binzip");
        Refresh();

        TextBlock Note(string key) => new()
        {
            Text = Strings.T(key),
            TextWrapping = TextWrapping.Wrap,
            Foreground = Services.ThemeResources.Brush(_pages, "TextFillColorSecondaryBrush"),
        };
        TextBlock Header(string key) => new() { Text = Strings.T(key), Style = (Style)Application.Current.Resources["BodyStrongTextBlockStyle"] };

        var page = new StackPanel { Spacing = 8 };
        page.Children.Add(Card(
            Header("Explorer context menu"),
            Note("Add \"Extract with Binzip\" and \"Compress with Binzip\" to the right-click menu of Explorer. On Windows 11 they are under \"Show more options\"."),
            buttons,
            status));
        page.Children.Add(Card(
            Header("Default app"),
            Note("Binzip is listed under \"Open with\" for every archive type. Choose it as the default app in Windows Settings."),
            defaults));
        return page;
    }
}
