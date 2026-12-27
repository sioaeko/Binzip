// SPDX-License-Identifier: MIT
// Binzip for Windows - entry point.
//
//   Binzip.exe [archive...]                open archives
//   Binzip.exe --extract-smart <archive>   new folder only when needed
//   Binzip.exe --extract-here <archive>
//   Binzip.exe --extract-folder <archive>
//   Binzip.exe --extract-to <archive>      ask for the destination
//   Binzip.exe --compress-zip <files>      create name.zip next to the files
//   Binzip.exe --compress-7z <files>       create name.7z next to the files
//   Binzip.exe --compress <files>          show the new archive dialog
//   Binzip.exe --register / --unregister   Explorer integration (used by the installer)

using System.Runtime.InteropServices;
using Binzip.Core;
using Microsoft.UI.Dispatching;
using Microsoft.UI.Xaml;

namespace Binzip.App;

public static class Program
{
    public static string? Verb { get; private set; }
    public static List<string> Files { get; } = [];

    [STAThread]
    static int Main(string[] args)
    {
        var list = args.ToList();
        if (list.Count > 0 && list[0].StartsWith("--"))
        {
            Verb = list[0].ToLowerInvariant();
            list.RemoveAt(0);
        }
        Files.AddRange(list.Where(a => a.Length > 0).Select(Path.GetFullPath));

        var lang = Settings.Shared.Language;
        if (lang.Length > 0) Strings.Language = lang;

        switch (Verb)
        {
            case "--register":
                ShellIntegration.Register();
                return 0;
            case "--unregister":
                ShellIntegration.Unregister();
                return 0;
        }

        // Explorer calls a verb once per selected file; gather them into one process.
        if (Verb is "--compress-zip" or "--compress-7z" or "--compress")
        {
            if (!MultiSelection.TryCollect(Verb, Files)) return 0;
        }

        WinRT.ComWrappersSupport.InitializeComWrappers();
        Application.Start(p =>
        {
            var context = new DispatcherQueueSynchronizationContext(DispatcherQueue.GetForCurrentThread());
            SynchronizationContext.SetSynchronizationContext(context);
            _ = new App();
        });
        return 0;
    }
}

/// <summary>
/// Explorer starts one process per selected item for "SubCommands" verbs. The first process
/// becomes the collector: it waits briefly for the others, which hand their paths over a
/// named pipe and exit.
/// </summary>
static class MultiSelection
{
    public static bool TryCollect(string verb, List<string> files)
    {
        var name = "Binzip-" + verb.TrimStart('-') + "-" + Environment.UserName;
        using var mutex = new Mutex(true, name + "-m", out bool first);
        if (!first)
        {
            // hand our files to the collector
            try
            {
                using var client = new System.IO.Pipes.NamedPipeClientStream(".", name, System.IO.Pipes.PipeDirection.Out);
                client.Connect(1500);
                using var w = new StreamWriter(client);
                foreach (var f in files) w.WriteLine(f);
                return false;
            }
            catch (Exception)
            {
                return true; // collector gone: handle our own files
            }
        }
        var deadline = DateTime.Now.AddMilliseconds(700);
        while (DateTime.Now < deadline)
        {
            using var server = new System.IO.Pipes.NamedPipeServerStream(name, System.IO.Pipes.PipeDirection.In, 1,
                System.IO.Pipes.PipeTransmissionMode.Byte, System.IO.Pipes.PipeOptions.Asynchronous);
            var wait = server.WaitForConnectionAsync();
            if (!wait.Wait(deadline - DateTime.Now > TimeSpan.Zero ? deadline - DateTime.Now : TimeSpan.Zero)) break;
            using var r = new StreamReader(server);
            string? line;
            while ((line = r.ReadLine()) != null)
                if (line.Length > 0 && !files.Contains(line, StringComparer.OrdinalIgnoreCase)) files.Add(line);
            deadline = DateTime.Now.AddMilliseconds(400);
        }
        mutex.ReleaseMutex();
        return true;
    }
}
