// SPDX-License-Identifier: MIT
// Binzip for Windows - small standalone progress window used by the Explorer quick actions
// (extract here, compress to ZIP ...).

using Binzip.App.Controls;
using Binzip.App.Jobs;
using Binzip.Engine;
using Binzip.Core;
using Microsoft.UI;
using Microsoft.UI.Windowing;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;

namespace Binzip.App;

public sealed class ProgressWindow : Window
{
    readonly ProgressPanel _panel = new();
    readonly JobController _job;

    public JobController Job => _job;

    public ProgressWindow(JobKind kind, string title)
    {
        _job = new JobController(kind, title, Microsoft.UI.Dispatching.DispatcherQueue.GetForCurrentThread());
        Title = title;
        SystemBackdrop = new MicaBackdrop();
        ExtendsContentIntoTitleBar = true;
        var titleBar = new Grid { Height = 32, Padding = new Thickness(14, 0, 0, 0) };
        var titleRow = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 10, VerticalAlignment = VerticalAlignment.Center };
        titleRow.Children.Add(new Image
        {
            Source = new Microsoft.UI.Xaml.Media.Imaging.BitmapImage(new Uri(Path.Combine(AppContext.BaseDirectory, "Assets", "Icons", "app-32.png"))),
            Width = 16,
            Height = 16,
        });
        titleRow.Children.Add(new TextBlock { Text = "Binzip", Style = (Style)Application.Current.Resources["CaptionTextBlockStyle"], VerticalAlignment = VerticalAlignment.Center });
        titleBar.Children.Add(titleRow);
        var root = new Grid();
        root.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        root.RowDefinitions.Add(new RowDefinition());
        root.Children.Add(titleBar);
        Grid.SetRow(_panel, 1);
        root.Children.Add(_panel);
        Content = root;
        SetTitleBar(titleBar);
        ApplyTheme(root);

        var appWindow = AppWindow;
        appWindow.SetIcon(Path.Combine(AppContext.BaseDirectory, "Assets", "Binzip.ico"));
        if (appWindow.Presenter is OverlappedPresenter p)
        {
            p.IsResizable = false;
            p.IsMaximizable = false;
        }
        var scale = GetDpiForWindow(WinRT.Interop.WindowNative.GetWindowHandle(this)) / 96.0;
        int w = (int)(500 * scale), h = (int)(250 * scale);
        var area = DisplayArea.GetFromWindowId(appWindow.Id, DisplayAreaFallback.Primary).WorkArea;
        appWindow.MoveAndResize(new Windows.Graphics.RectInt32(area.X + (area.Width - w) / 2, area.Y + (area.Height - h) / 2, w, h));

        _panel.Job = _job;
        _panel.CloseRequested += () => Close();
        Closed += (_, _) => { if (!_job.IsFinished) _job.Cancel(); };
        _job.PropertyChanged += (_, e) =>
        {
            if (e.PropertyName == nameof(JobController.Report) || e.PropertyName == nameof(JobController.Messages)) Grow();
        };
    }

    [System.Runtime.InteropServices.DllImport("user32.dll")]
    static extern uint GetDpiForWindow(IntPtr hwnd);

    /// <summary>Makes room for the error list when a job reports problems.</summary>
    void Grow()
    {
        var scale = GetDpiForWindow(WinRT.Interop.WindowNative.GetWindowHandle(this)) / 96.0;
        bool messages = (_job.Report?.Errors.Count ?? 0) + (_job.Report?.Warnings.Count ?? 0) + _job.Messages.Count > 0;
        int h = (int)((messages ? 380 : 250) * scale);
        var size = AppWindow.Size;
        if (size.Height < h) AppWindow.Resize(new Windows.Graphics.SizeInt32(size.Width, h));
    }

    public static void ApplyTheme(FrameworkElement root)
    {
        root.RequestedTheme = Settings.Shared.Theme switch
        {
            ThemeMode.Light => ElementTheme.Light,
            ThemeMode.Dark => ElementTheme.Dark,
            _ => ElementTheme.Default,
        };
    }

    public string? ResultFolder
    {
        get => _panel.ResultFolder;
        set => _panel.ResultFolder = value;
    }

    public void Start(Func<JobCallbacks, JobReport> work, Action<JobReport>? then = null)
    {
        _job.Finished += r =>
        {
            then?.Invoke(r);
            if (r.Ok && r.Warnings.Count == 0 && Settings.Shared.CloseProgressWhenDone) Close();
        };
        Activate();
        _job.Start(work);
    }
}
