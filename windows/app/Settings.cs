using System.IO;
using System.Text.Json;

namespace MicEnhancer;

/// <summary>User settings, stored as JSON in %APPDATA%\Mic Enhancer.</summary>
public sealed class Settings
{
    public bool Enabled { get; set; } = true;
    public string? DeviceId { get; set; }
    public float InputGainDb { get; set; } = 18;
    public bool DenoiseEnabled { get; set; } = true;
    public float DenoiseAttenDb { get; set; } = 100;
    public bool AgcEnabled { get; set; } = true;
    /// <summary>Microphones the user chose, most recent first.</summary>
    public List<string> RecentDeviceIds { get; set; } = [];
    /// <summary>Names and models of the chosen microphones, to recognise them while disconnected or on another port.</summary>
    public Dictionary<string, string> DeviceNames { get; set; } = [];
    public Dictionary<string, string> DeviceModels { get; set; } = [];

    /// <summary>The cable that SteelSeries Sonar has agreed to stay away from.</summary>
    public string? GuardedCableId { get; set; }

    private static readonly string FilePath = Path.Combine(
        Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData), "Mic Enhancer", "settings.json");
    private static readonly JsonSerializerOptions Options = new() { WriteIndented = true };

    public static Settings Load()
    {
        try
        {
            if (File.Exists(FilePath)) return JsonSerializer.Deserialize<Settings>(File.ReadAllText(FilePath)) ?? new();
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException or JsonException)
        {
            Log.Write($"Settings could not be read, using defaults: {e.Message}");
        }
        return new();
    }

    public void Save()
    {
        try
        {
            Directory.CreateDirectory(Path.GetDirectoryName(FilePath)!);
            var temporary = FilePath + ".tmp";
            File.WriteAllText(temporary, JsonSerializer.Serialize(this, Options));
            File.Move(temporary, FilePath, overwrite: true);
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException)
        {
            Log.Write($"Settings could not be saved: {e.Message}");
        }
    }
}
