// SPDX-License-Identifier: MIT
// Binzip for Windows - preferences stored as JSON in %APPDATA%\Binzip\settings.json. The
// same file is read by the Explorer quick actions, which run as separate processes.

using System.Text.Json;
using System.Text.Json.Serialization;
using Binzip.Engine;

namespace Binzip.Core;

public enum FolderMode { Smart = 0, Always = 1, Never = 2 }

public enum ThemeMode { System = 0, Light = 1, Dark = 2 }

public sealed class Settings
{
    public FolderMode FolderMode { get; set; } = FolderMode.Smart;
    public OverwritePolicy Overwrite { get; set; } = OverwritePolicy.Ask;
    public bool OpenFolderAfterExtract { get; set; } = true;
    public bool CloseProgressWhenDone { get; set; } = true;
    public string DefaultFormat { get; set; } = "zip";
    public int DefaultLevel { get; set; } = 6;
    public string ZipEncryption { get; set; } = "aes256";
    public int CodePage { get; set; }
    /// <summary>Leave out .DS_Store, __MACOSX, Thumbs.db and similar files when compressing and extracting.</summary>
    public bool SkipSystemFiles { get; set; } = true;
    /// <summary>Try the saved passwords before asking for one.</summary>
    public bool TrySavedPasswords { get; set; } = true;
    public ThemeMode Theme { get; set; } = ThemeMode.System;
    public string Language { get; set; } = "";
    public List<string> Recent { get; set; } = [];
    public double WindowWidth { get; set; } = 1080;
    public double WindowHeight { get; set; } = 700;
    public double SidebarWidth { get; set; } = 240;
    public Dictionary<string, double> ColumnWidths { get; set; } = [];

    [JsonIgnore]
    public OutputFormat OutputFormat => OutputFormats.Parse(DefaultFormat) ?? OutputFormat.Zip;

    [JsonIgnore]
    public ZipEncryption Encryption => ZipEncryption switch
    {
        "zipcrypto" => Engine.ZipEncryption.ZipCrypto,
        "aes128" => Engine.ZipEncryption.Aes128,
        _ => Engine.ZipEncryption.Aes256,
    };

    static readonly JsonSerializerOptions Json = new()
    {
        WriteIndented = true,
        Converters = { new JsonStringEnumConverter() },
    };

    public static string FilePath
    {
        get
        {
            var appData = Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData);
            return Path.Combine(appData, "Binzip", "settings.json");
        }
    }

    static Settings? _shared;
    static readonly object Lock = new();

    /// <summary>The settings of this process (loaded once).</summary>
    public static Settings Shared
    {
        get
        {
            lock (Lock) return _shared ??= Load();
        }
    }

    public static Settings Load()
    {
        try
        {
            if (File.Exists(FilePath))
                return JsonSerializer.Deserialize<Settings>(File.ReadAllText(FilePath), Json) ?? new Settings();
        }
        catch (Exception e) when (e is IOException or JsonException or UnauthorizedAccessException) { }
        return new Settings();
    }

    public void Save()
    {
        try
        {
            Directory.CreateDirectory(Path.GetDirectoryName(FilePath)!);
            var tmp = FilePath + ".tmp";
            File.WriteAllText(tmp, JsonSerializer.Serialize(this, Json));
            File.Move(tmp, FilePath, true);
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException) { }
    }

    public void AddRecent(string path)
    {
        Recent.RemoveAll(p => string.Equals(p, path, StringComparison.OrdinalIgnoreCase));
        Recent.Insert(0, path);
        if (Recent.Count > 10) Recent.RemoveRange(10, Recent.Count - 10);
        Save();
    }

    public IEnumerable<string> ExistingRecent => Recent.Where(File.Exists);
}
