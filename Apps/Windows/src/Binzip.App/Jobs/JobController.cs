// SPDX-License-Identifier: MIT
// Binzip for Windows - runs engine jobs on a background thread and bridges progress, password
// and overwrite questions to the UI thread.

using System.ComponentModel;
using System.Runtime.CompilerServices;
using Binzip.Engine;
using Microsoft.UI.Dispatching;

namespace Binzip.App.Jobs;

public enum JobKind { Extract, Compress, Test, Modify }

public sealed class JobController : INotifyPropertyChanged
{
    public JobKind Kind { get; }
    public string Title { get; }

    long _done, _total;
    string _currentItem = "";
    bool _isPaused, _finished;
    JobReport? _report;
    DateTime _startDate = DateTime.Now;
    DateTime? _endDate;
    readonly DispatcherQueue _dispatcher;
    readonly DispatcherQueueTimer _timer;

    readonly ManualResetEventSlim _pauseGate = new(true);
    readonly SemaphoreSlim _answerSignal = new(0);
    object? _answer;
    volatile bool _cancelled;

    public event PropertyChangedEventHandler? PropertyChanged;

    /// <summary>Raised on the UI thread: (item name, wrong before). Answer with <see cref="AnswerPassword"/>.</summary>
    public event Action<string, bool>? PasswordRequested;

    /// <summary>Raised on the UI thread: (entry, existing file). Answer with <see cref="AnswerOverwrite"/>.</summary>
    public event Action<ArchiveEntry, string>? OverwriteRequested;

    /// <summary>Raised on the UI thread when the job ended.</summary>
    public event Action<JobReport>? Finished;

    public List<string> Messages { get; } = [];

    public JobController(JobKind kind, string title, DispatcherQueue dispatcher)
    {
        Kind = kind;
        Title = title;
        _dispatcher = dispatcher;
        // Speed and remaining time change even when no new progress arrives.
        _timer = dispatcher.CreateTimer();
        _timer.Interval = TimeSpan.FromMilliseconds(500);
        _timer.Tick += (_, _) => { Notify(nameof(Speed)); Notify(nameof(Remaining)); Notify(nameof(Elapsed)); };
    }

    void Notify([CallerMemberName] string? name = null) => PropertyChanged?.Invoke(this, new PropertyChangedEventArgs(name));

    public long Done { get => _done; private set { _done = value; Notify(); Notify(nameof(Fraction)); } }
    public long Total { get => _total; private set { _total = value; Notify(); Notify(nameof(Fraction)); } }
    public string CurrentItem { get => _currentItem; private set { _currentItem = value; Notify(); } }
    public bool IsPaused { get => _isPaused; private set { _isPaused = value; Notify(); } }
    public bool IsFinished { get => _finished; private set { _finished = value; Notify(); } }
    public JobReport? Report { get => _report; private set { _report = value; Notify(); } }
    public DateTime StartDate => _startDate;

    public double Fraction => _total > 0 ? Math.Min(1, (double)_done / _total) : 0;

    public TimeSpan Elapsed => (_endDate ?? DateTime.Now) - _startDate;

    public double Speed
    {
        get
        {
            double t = Elapsed.TotalSeconds;
            return t > 0.3 ? _done / t : 0;
        }
    }

    public TimeSpan? Remaining
    {
        get
        {
            var s = Speed;
            if (s <= 0 || _total <= _done || _finished) return null;
            return TimeSpan.FromSeconds((_total - _done) / s);
        }
    }

    public void Cancel()
    {
        _cancelled = true;
        _pauseGate.Set();
        IsPaused = false;
    }

    public void TogglePause()
    {
        IsPaused = !IsPaused;
        if (IsPaused) _pauseGate.Reset(); else _pauseGate.Set();
    }

    /// <summary>A password the user asked to keep; saved when the job succeeds with it.</summary>
    string? _passwordToSave;

    public void AnswerPassword(string? pw, bool save = false)
    {
        _answer = pw;
        // Only the last answer can be the password that worked.
        _passwordToSave = save ? pw : null;
        _answerSignal.Release();
    }

    public void AnswerOverwrite(OverwriteDecision d)
    {
        _answer = d;
        _answerSignal.Release();
    }

    /// <summary>Callbacks for the engine. They run on the worker thread.</summary>
    JobCallbacks MakeCallbacks()
    {
        var last = DateTime.MinValue;
        return new JobCallbacks
        {
            Progress = (done, total, item) =>
            {
                var now = DateTime.Now;
                if ((now - last).TotalSeconds < 0.05 && done < total) return;
                last = now;
                _dispatcher.TryEnqueue(() =>
                {
                    Done = done;
                    Total = total;
                    if (item.Length > 0) CurrentItem = item;
                });
            },
            IsCancelled = () => _cancelled,
            WaitIfPaused = () => _pauseGate.Wait(),
            Message = (text, _) => _dispatcher.TryEnqueue(() => { Messages.Add(text); Notify(nameof(Messages)); }),
            SavedPasswords = Core.SavedPasswords.ForJobs,
            AskPassword = (entry, attempt) =>
            {
                if (_cancelled) return null;
                var name = entry?.Path ?? "";
                _dispatcher.TryEnqueue(() => PasswordRequested?.Invoke(name, attempt > 0));
                _answerSignal.Wait();
                return _answer as string;
            },
            AskOverwrite = (entry, existing) =>
            {
                if (_cancelled) return OverwriteDecision.Cancel;
                _dispatcher.TryEnqueue(() => OverwriteRequested?.Invoke(entry, existing));
                _answerSignal.Wait();
                return _answer is OverwriteDecision d ? d : OverwriteDecision.Cancel;
            },
        };
    }

    /// <summary>Starts <paramref name="work"/> on a background thread.</summary>
    public void Start(Func<JobCallbacks, JobReport> work)
    {
        _startDate = DateTime.Now;
        _timer.Start();
        var callbacks = MakeCallbacks();
        var thread = new Thread(() =>
        {
            JobReport r;
            try { r = work(callbacks); }
            catch (Exception e)
            {
                r = new JobReport();
                r.Errors.Add(e.Message);
            }
            _dispatcher.TryEnqueue(() =>
            {
                _endDate = DateTime.Now;
                _timer.Stop();
                Report = r;
                if (r.Ok) Done = Total;
                if (r.Ok && _passwordToSave != null) Core.SavedPasswords.Add(_passwordToSave);
                IsFinished = true;
                Notify(nameof(Speed));
                Notify(nameof(Remaining));
                Notify(nameof(Elapsed));
                Finished?.Invoke(r);
            });
        })
        {
            IsBackground = true,
            Name = "Binzip job",
        };
        thread.SetApartmentState(ApartmentState.MTA);
        thread.Start();
    }
}
