// SPDX-License-Identifier: MIT
// Binzip for Windows - progress of a running job: title, current file, bar, amount, speed and
// remaining time, pause / cancel, then the result with errors and warnings.

using System.ComponentModel;
using Binzip.App.Dialogs;
using Binzip.App.Jobs;
using Binzip.App.Services;
using Binzip.Core;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;

namespace Binzip.App.Controls;

public sealed partial class ProgressPanel : UserControl
{
    JobController? _job;

    /// <summary>Raised when the user closes the finished panel or cancels.</summary>
    public event Action? CloseRequested;

    /// <summary>When set, a "Open Folder" button shows this path after a successful job.</summary>
    public string? ResultFolder { get; set; }

    public ProgressPanel()
    {
        InitializeComponent();
        PauseButton.Content = Strings.T("Pause");
        CancelButton.Content = Strings.T("Cancel");
        CloseButton.Content = Strings.T("Close");
        OpenFolderButton.Content = Strings.T("Open Folder");
    }

    public JobController? Job
    {
        get => _job;
        set
        {
            if (_job != null)
            {
                _job.PropertyChanged -= OnJobChanged;
                _job.PasswordRequested -= OnPasswordRequested;
                _job.OverwriteRequested -= OnOverwriteRequested;
            }
            _job = value;
            if (_job != null)
            {
                _job.PropertyChanged += OnJobChanged;
                _job.PasswordRequested += OnPasswordRequested;
                _job.OverwriteRequested += OnOverwriteRequested;
            }
            Refresh();
        }
    }

    async void OnPasswordRequested(string item, bool wrongBefore)
    {
        var (pw, save) = await PasswordDialog.AskAsync(XamlRoot, item, wrongBefore);
        _job?.AnswerPassword(pw, save);
    }

    async void OnOverwriteRequested(Engine.ArchiveEntry entry, string existing)
    {
        var d = await OverwriteDialog.AskAsync(XamlRoot, entry, existing);
        _job?.AnswerOverwrite(d);
    }

    void OnJobChanged(object? sender, PropertyChangedEventArgs e) => Refresh();

    void Refresh()
    {
        var job = _job;
        if (job == null) return;
        var report = job.Report;
        bool finished = job.IsFinished;
        bool ok = report?.Ok == true;

        if (finished)
        {
            StateIcon.Kind = ok ? PictogramKind.Success : report?.Cancelled == true ? PictogramKind.Cancelled : PictogramKind.Warning;
        }
        else
        {
            StateIcon.Kind = job.Kind switch
            {
                JobKind.Extract => PictogramKind.Extract,
                JobKind.Compress => PictogramKind.NewArchive,
                JobKind.Test => PictogramKind.Test,
                _ => PictogramKind.Modify,
            };
        }

        TitleText.Text = finished && ok ? job.Kind switch
        {
            JobKind.Extract => Strings.T("Extraction complete"),
            JobKind.Compress => Strings.T("Compression complete"),
            JobKind.Test => Strings.T("Test complete"),
            _ => Strings.T("Archive updated"),
        } : job.Title;

        if (finished && report != null)
        {
            DetailText.Text = report.Cancelled ? Strings.T("Cancelled")
                : report.Errors.Count > 0 ? Strings.T("Finished with %d error(s)", report.Errors.Count)
                : job.Kind == JobKind.Test ? Strings.T("No errors found in %d file(s)", report.ProcessedFiles)
                : Strings.T("Done");
        }
        else DetailText.Text = job.CurrentItem.Length == 0 ? Strings.T("Preparing…") : job.CurrentItem;
        ToolTipService.SetToolTip(DetailText, DetailText.Text);

        Bar.Value = finished && ok ? 1 : job.Fraction;
        Bar.ShowPaused = job.IsPaused;
        Bar.ShowError = finished && !ok;
        Bar.IsIndeterminate = !finished && job.Total == 0;

        AmountText.Text = $"{Format.Size(job.Done)} / {Format.Size(job.Total)}";
        if (!finished)
        {
            var parts = new List<string>();
            if (job.Speed > 0) parts.Add(Format.Size((long)job.Speed) + "/s");
            if (job.Remaining is TimeSpan r) parts.Add(Strings.T("%@ left", Format.Duration(r)));
            RateText.Text = string.Join("   ", parts);
        }
        else RateText.Text = Strings.T("Elapsed %@", Format.Duration(job.Elapsed));

        var messages = report != null ? report.Errors.Concat(report.Warnings).ToList() : job.Messages;
        MessageBox.Visibility = messages.Count > 0 ? Visibility.Visible : Visibility.Collapsed;
        MessageText.Text = string.Join("\n", messages);

        PauseButton.Content = job.IsPaused ? Strings.T("Resume") : Strings.T("Pause");
        PauseButton.Visibility = finished ? Visibility.Collapsed : Visibility.Visible;
        CancelButton.Visibility = finished ? Visibility.Collapsed : Visibility.Visible;
        CloseButton.Visibility = finished ? Visibility.Visible : Visibility.Collapsed;
        OpenFolderButton.Visibility = finished && ok && ResultFolder != null ? Visibility.Visible : Visibility.Collapsed;
        if (finished) CloseButton.Focus(FocusState.Programmatic);
    }

    void OnPause(object sender, RoutedEventArgs e) => _job?.TogglePause();

    void OnCancel(object sender, RoutedEventArgs e)
    {
        _job?.Cancel();
        CloseRequested?.Invoke();
    }

    void OnClose(object sender, RoutedEventArgs e) => CloseRequested?.Invoke();

    void OnOpenFolder(object sender, RoutedEventArgs e)
    {
        if (ResultFolder != null) Shell.ShowInExplorer(ResultFolder);
        CloseRequested?.Invoke();
    }
}
