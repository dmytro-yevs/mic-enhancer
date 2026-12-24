using System.IO;
using System.Net.Http;
using System.Text.Json;
using System.Text.Json.Nodes;

namespace MicEnhancer;

/// <summary>
/// Keeps SteelSeries Sonar away from the cable. Sonar routes all sound of the PC itself and moves to newly
/// added devices, so a fresh VB-CABLE would silence the headphones and feed the PC's sound into the microphone.
/// Uses the local web interface of Sonar's own window, which is not documented: every step is best effort.
/// </summary>
internal sealed class SonarRouting
{
    private static readonly string PropertiesFile =
        Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.CommonApplicationData), "SteelSeries", "GG", "coreProps.json");

    private readonly HttpClient _http;
    private readonly string _address;
    private Dictionary<string, string> _routes = [];

    private SonarRouting(HttpClient http, string address) => (_http, _address) = (http, address);

    public static bool IsInstalled => File.Exists(PropertiesFile);

    /// <summary>Connects to a running Sonar and remembers its routing; null when Sonar is not in use.</summary>
    public static SonarRouting? Connect()
    {
        try
        {
            if (!IsInstalled) return null;
            var engine = JsonNode.Parse(File.ReadAllText(PropertiesFile))?["ggEncryptedAddress"]?.GetValue<string>();
            if (!Uri.TryCreate($"https://{engine}/subApps", UriKind.Absolute, out var apps) || !apps.IsLoopback) return null;

            // The engine uses a self-signed certificate; only this machine is ever contacted.
            var http = new HttpClient(new HttpClientHandler { ServerCertificateCustomValidationCallback = (request, _, _, _) => request.RequestUri!.IsLoopback, UseProxy = false })
                { Timeout = TimeSpan.FromSeconds(5) };
            var sonar = JsonNode.Parse(Get(http, apps.ToString()))?["subApps"]?["sonar"];
            var address = sonar?["metadata"]?["webServerAddress"]?.GetValue<string>();
            if (sonar?["isRunning"]?.GetValue<bool>() != true || !Uri.TryCreate(address, UriKind.Absolute, out var web) || !web.IsLoopback) return null;
            var routing = new SonarRouting(http, address!.TrimEnd('/'));
            routing._routes = routing.Read();
            return routing;
        }
        catch (Exception e) when (IsExpected(e))
        {
            Log.Write($"SteelSeries Sonar could not be read: {e.Message}");
            return null;
        }
    }

    /// <summary>
    /// Takes the cable's devices out of Sonar's automatic switching and puts back the channels that moved to
    /// them. Sonar reacts to new devices with a delay, so this watches it for a few seconds. Returns whether Sonar accepted all of it.
    /// </summary>
    public bool KeepAwayFrom(params string[] deviceIds)
    {
        try
        {
            var devices = deviceIds.Where(id => id.Length > 0).ToArray();
            var pending = devices.ToHashSet();
            for (var second = 0; second < 8; second++)
            {
                // Sonar refuses devices it has not noticed yet.
                foreach (var id in pending.ToArray())
                    if (Put($"fallbackSettings/excludeDeviceFromAll/{Uri.EscapeDataString(id)}")) pending.Remove(id);
                foreach (var (channel, device) in Read())
                {
                    if (!devices.Contains(device)) continue;
                    if (_routes.TryGetValue(channel, out var before) && !devices.Contains(before))
                    {
                        var done = Put($"{channel}/deviceId/{Uri.EscapeDataString(before)}");
                        Log.Write($"Sonar moved {channel} to the cable; {(done ? "moved it back" : "moving it back failed")}");
                    }
                    else Log.Write($"Sonar uses the cable for {channel}; choose another device in Sonar");
                }
                Thread.Sleep(1000);
            }
            Log.Write(pending.Count == 0 ? "Sonar will not switch to the cable" : "Sonar did not accept the cable as excluded");
            return pending.Count == 0;
        }
        catch (Exception e) when (IsExpected(e))
        {
            Log.Write($"SteelSeries Sonar could not be adjusted: {e.Message}");
            return false;
        }
    }

    /// <summary>Device per channel in both of Sonar's modes; the key is the channel's path in the interface.</summary>
    private Dictionary<string, string> Read()
    {
        var routes = new Dictionary<string, string>();
        Add("classicRedirections", "id");
        Add("streamRedirections", "streamRedirectionId");
        return routes;

        void Add(string path, string idName)
        {
            if (JsonNode.Parse(Get(_http, $"{_address}/{path}")) is not JsonArray list) return;
            foreach (var entry in list)
                if (entry?[idName]?.GetValue<string>() is { Length: > 0 } channel && entry["deviceId"]?.GetValue<string>() is { Length: > 0 } device)
                    routes[$"{path}/{channel}"] = device;
        }
    }

    private bool Put(string path)
    {
        using var response = _http.PutAsync($"{_address}/{path}", null).GetAwaiter().GetResult();
        return response.IsSuccessStatusCode;
    }

    private static string Get(HttpClient http, string address) => http.GetStringAsync(address).GetAwaiter().GetResult();

    private static bool IsExpected(Exception e) =>
        e is HttpRequestException or TaskCanceledException or JsonException or IOException or UnauthorizedAccessException or InvalidOperationException or FormatException;
}
