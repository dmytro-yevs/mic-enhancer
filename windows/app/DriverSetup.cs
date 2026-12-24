using System.Diagnostics;
using System.IO;
using System.IO.Compression;
using System.Net.Http;
using System.Security.AccessControl;
using System.Security.Cryptography;
using System.Security.Principal;
using Microsoft.Win32;
using MicEnhancer.Audio;

namespace MicEnhancer;

/// <summary>
/// Installs and removes VB-CABLE (www.vb-cable.com, donationware by VB-Audio), the virtual audio cable
/// behind Enhanced Microphone. Runs in an elevated process: "Mic Enhancer.exe" --install-driver or
/// --uninstall-driver. The pack is downloaded from the vendor and checked against a pinned hash.
/// </summary>
internal static class DriverSetup
{
    public const int Ok = 0, Failed = 1, RestartNeeded = 2;

    private const string PackUrl = "https://download.vb-audio.com/Download_CABLE/VBCABLE_Driver_Pack46.zip";
    private const string PackSha256 = "bc44e8974191a5a2427d6c979e2dab08dbb09925f3f435dfa2f0ba3e45b6eb90";
    private const string MicName = "Enhanced Microphone";
    private const string SinkName = "Mic Enhancer Feed (do not select)";
    private const string EndpointNameValue = "{a45c254e-df1c-4efd-8020-67d146a850e0},2"; // PKEY_Device_DeviceDesc

    /// <summary>
    /// Machine-wide state. InstalledCable: this app installed the cable, so it may rename and remove it.
    /// PendingDefaults: the setup still has to name the devices and put these default devices back.
    /// </summary>
    private const string StateKey = @"SOFTWARE\Mic Enhancer", OwnerValue = "InstalledCable", PendingValue = "PendingDefaults";

    /// <summary>Holds the vendor's pack for the removal, which must also work offline. Only administrators can write here.</summary>
    private static readonly string DriverFolder = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.ProgramFiles), "Mic Enhancer Driver");

    /// <summary>The driver is there and nothing is left to set up.</summary>
    public static bool IsReady => Native.me_cable_installed() != 0 && !IsUnfinished;

    public static bool OwnsCable => ReadState(OwnerValue) is not null;

    /// <summary>Installed by this app, but Windows had to restart before its devices could be set up.</summary>
    public static bool IsUnfinished => ReadState(PendingValue) is not null;

    public static int Install()
    {
        try
        {
            var sonar = SonarRouting.Connect();
            if (Native.me_cable_installed() == 0)
            {
                var defaults = CurrentDefaults();
                RunVendorSetup("-i -h");
                if (!WaitFor(() => Native.me_cable_installed() != 0, TimeSpan.FromSeconds(10)))
                {
                    Log.Write("The VB-CABLE setup did not install the driver");
                    return Failed;
                }
                using var state = Registry.LocalMachine.CreateSubKey(StateKey);
                state.SetValue(OwnerValue, 1);
                state.SetValue(PendingValue, defaults, RegistryValueKind.MultiString);
            }
            else if (!IsUnfinished)
            {
                Log.Write("VB-CABLE is already installed");
                return Ok;
            }

            if (!WaitFor(() => Native.me_find_cable(out _) != 0, TimeSpan.FromSeconds(30)))
            {
                Log.Write("VB-CABLE is installed, but its devices need a restart of Windows to appear");
                return RestartNeeded;
            }
            SetUpDevices(sonar);
            Log.Write("VB-CABLE installed");
            return Ok;
        }
        catch (Exception e)
        {
            Log.Write($"Driver installation failed: {e.Message}");
            return Failed;
        }
    }

    public static int Uninstall()
    {
        try
        {
            if (!OwnsCable)
            {
                Log.Write("VB-CABLE was not installed by Mic Enhancer; leaving it in place");
                return Ok;
            }
            if (Native.me_cable_installed() != 0) RunVendorSetup("-u -h");
            var gone = WaitFor(() => Native.me_cable_installed() == 0, TimeSpan.FromSeconds(20));
            Registry.LocalMachine.DeleteSubKey(StateKey, throwOnMissingSubKey: false);
            if (Directory.Exists(DriverFolder)) Directory.Delete(DriverFolder, recursive: true);
            Log.Write(gone ? "VB-CABLE removed" : "VB-CABLE goes away after a restart of Windows");
            return gone ? Ok : RestartNeeded;
        }
        catch (Exception e)
        {
            Log.Write($"Driver removal failed: {e.Message}");
            return Failed;
        }
    }

    /// <summary>Asks for administrator rights to finish a setup that needed a restart. Blocks until it is done.</summary>
    public static void FinishElevated()
    {
        try
        {
            using var setup = Process.Start(new ProcessStartInfo(Environment.ProcessPath!, "--install-driver") { UseShellExecute = true, Verb = "runas" });
            setup?.WaitForExit();
        }
        catch (System.ComponentModel.Win32Exception e)
        {
            Log.Write($"The driver setup was not finished: {e.Message}"); // the prompt was declined; asked again at the next start
        }
    }

    private static void SetUpDevices(SonarRouting? sonar)
    {
        var defaults = ReadState(PendingValue) as string[] ?? [];
        Native.me_find_cable(out var cable);
        RestoreDefaults(defaults);
        Rename("Capture", cable.MicId, MicName);
        Rename("Render", cable.SinkId, SinkName);
        // The second playback side can appear a little later than the first one.
        WaitFor(() => Native.me_find_cable(out cable) != 0 && cable.ExtraId.Length > 0, TimeSpan.FromSeconds(3));
        if (cable.ExtraId.Length > 0) Native.me_set_endpoint_visible(cable.ExtraId, 0);
        sonar?.KeepAwayFrom(cable.MicId, cable.SinkId, cable.ExtraId);
        RestoreDefaults(defaults); // Windows can move them a little later, too
        using var state = Registry.LocalMachine.CreateSubKey(StateKey);
        state.DeleteValue(PendingValue, throwOnMissingValue: false);
    }

    private static object? ReadState(string name)
    {
        using var key = Registry.LocalMachine.OpenSubKey(StateKey);
        return key?.GetValue(name);
    }

    private static void RunVendorSetup(string arguments)
    {
        var pack = GetPack();
        // Readable and writable by administrators only, so nothing can swap or add files before the setup runs.
        var access = new DirectorySecurity();
        access.SetAccessRuleProtection(isProtected: true, preserveInheritance: false);
        foreach (var account in new[] { WellKnownSidType.BuiltinAdministratorsSid, WellKnownSidType.LocalSystemSid })
            access.AddAccessRule(new FileSystemAccessRule(new SecurityIdentifier(account, null), FileSystemRights.FullControl,
                InheritanceFlags.ContainerInherit | InheritanceFlags.ObjectInherit, PropagationFlags.None, AccessControlType.Allow));
        var directory = access.CreateDirectory(Path.Combine(
            Environment.GetFolderPath(Environment.SpecialFolder.Windows), "Temp", $"MicEnhancerDriver-{Guid.NewGuid():N}"));
        try
        {
            using (var archive = new ZipArchive(new MemoryStream(pack))) archive.ExtractToDirectory(directory.FullName);

            var start = new ProcessStartInfo(Path.Combine(directory.FullName, "VBCABLE_Setup_x64.exe"), arguments)
            {
                WorkingDirectory = directory.FullName,
            };
            using var setup = Process.Start(start) ?? throw new InvalidOperationException("the VB-CABLE setup did not start");
            if (!setup.WaitForExit(TimeSpan.FromMinutes(3))) throw new TimeoutException("the VB-CABLE setup did not finish");
            Log.Write($"VB-CABLE setup {arguments} finished with exit code {setup.ExitCode}");
        }
        finally
        {
            try { directory.Delete(recursive: true); }
            catch (Exception e) when (e is IOException or UnauthorizedAccessException) { Log.Write($"Temporary files left in {directory}: {e.Message}"); }
        }
    }

    /// <summary>The vendor's pack: the copy from the installation when it is intact, else a download.</summary>
    private static byte[] GetPack()
    {
        var file = Path.Combine(DriverFolder, "VBCABLE_Driver_Pack46.zip");
        if (File.Exists(file) && File.ReadAllBytes(file) is var kept && IsExpected(kept)) return kept;

        using var http = new HttpClient { Timeout = TimeSpan.FromMinutes(2) };
        var pack = http.GetByteArrayAsync(PackUrl).GetAwaiter().GetResult();
        if (!IsExpected(pack)) throw new InvalidDataException("the downloaded VB-CABLE pack does not match the expected checksum");
        Directory.CreateDirectory(DriverFolder);
        File.WriteAllBytes(file, pack);
        return pack;

        static bool IsExpected(byte[] data) => Convert.ToHexString(SHA256.HashData(data)).Equals(PackSha256, StringComparison.OrdinalIgnoreCase);
    }

    /// <summary>Changes the first part of an endpoint's name, as the Sound control panel does; the device part stays "VB-Audio Virtual Cable".</summary>
    private static void Rename(string flow, string endpointId, string name)
    {
        var guid = endpointId[(endpointId.LastIndexOf('.') + 1)..];
        using var key = Registry.LocalMachine.OpenSubKey(
            $@"SOFTWARE\Microsoft\Windows\CurrentVersion\MMDevices\Audio\{flow}\{guid}\Properties",
            RegistryKeyPermissionCheck.ReadWriteSubTree, RegistryRights.QueryValues | RegistryRights.SetValue);
        if (key is null) throw new InvalidOperationException($"no settings for the {flow} endpoint");
        key.SetValue(EndpointNameValue, name, RegistryValueKind.String);
    }

    /// <summary>Default devices as "flow|role|ID".</summary>
    private static string[] CurrentDefaults() =>
        (from flow in new[] { Native.Render, Native.Capture }
         from role in new[] { Native.Console, Native.Multimedia, Native.Communications }
         let endpoint = Native.DefaultEndpoint(flow, role)
         where endpoint is not null
         select $"{flow}|{role}|{endpoint.Value.Id}").ToArray();

    /// <summary>A new audio device can become the default; system sound must not go into the microphone.</summary>
    private static void RestoreDefaults(string[] defaults)
    {
        foreach (var parts in defaults.Select(d => d.Split('|', 3)))
        {
            if (parts.Length != 3 || !int.TryParse(parts[0], out var flow) || !int.TryParse(parts[1], out var role)) continue;
            if (Native.DefaultEndpoint(flow, role)?.Id != parts[2]) Native.me_set_default_endpoint(parts[2], role);
        }
    }

    private static bool WaitFor(Func<bool> condition, TimeSpan timeout)
    {
        var watch = Stopwatch.StartNew();
        while (!condition())
        {
            if (watch.Elapsed > timeout) return false;
            Thread.Sleep(500);
        }
        return true;
    }
}
