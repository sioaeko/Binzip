// SPDX-License-Identifier: MIT
// Binzip for Windows - application object: starts the windows or quick actions requested on
// the command line and keeps track of open windows.

using Binzip.Engine;
using Binzip.Core;
using Microsoft.UI.Xaml;

namespace Binzip.App;

public partial class App : Application
{
    public static new App Current => (App)Application.Current;
    readonly List<Window> _windows = [];

    public App()
    {
        InitializeComponent();
        UnhandledException += (_, e) =>
        {
            e.Handled = true;
            System.Diagnostics.Debug.WriteLine(e.Exception);
        };
    }

    protected override void OnLaunched(LaunchActivatedEventArgs args)
    {
        var files = Program.Files;
        switch (Program.Verb)
        {
            case "--extract-smart":
                foreach (var f in files) QuickActions.Extract(f, ExtractMode.Smart);
                break;
            case "--extract-here":
                foreach (var f in files) QuickActions.Extract(f, ExtractMode.Here);
                break;
            case "--extract-folder":
                foreach (var f in files) QuickActions.Extract(f, ExtractMode.Folder);
                break;
            case "--extract-to":
                foreach (var f in files) QuickActions.ExtractTo(f);
                break;
            case "--compress-zip":
                QuickActions.Compress(files, OutputFormat.Zip);
                break;
            case "--compress-7z":
                QuickActions.Compress(files, OutputFormat.SevenZip);
                break;
            case "--compress":
                NewWindow().StartNewArchive(files);
                break;
            default:
                if (files.Count == 0) NewWindow();
                else foreach (var f in files) NewWindow().Open(f);
                break;
        }
        if (_windows.Count == 0) Exit();
    }

    public void Track(Window w)
    {
        _windows.Add(w);
        w.Closed += (_, _) =>
        {
            _windows.Remove(w);
            if (_windows.Count == 0) Exit();
        };
    }

    public MainWindow NewWindow()
    {
        var w = new MainWindow();
        Track(w);
        w.Activate();
        return w;
    }

    /// <summary>Opens an archive in an empty window if there is one, otherwise in a new window.</summary>
    public void OpenInWindow(string path)
    {
        var empty = _windows.OfType<MainWindow>().FirstOrDefault(w => !w.Model.IsOpen && !w.Model.IsLoading);
        if (empty != null)
        {
            empty.Open(path);
            empty.Activate();
        }
        else NewWindow().Open(path);
    }

    public IEnumerable<MainWindow> MainWindows => _windows.OfType<MainWindow>();
}
