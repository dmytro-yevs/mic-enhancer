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
    /// <summary>Set when this app installed the cable: only then it renames or removes it.</summary>
    private const string OwnerKey = @"SOFTWARE\Mic Enhancer", OwnerValue = "InstalledCable";
    private const string EndpointNameValue = "{a45c254e-df1c-4efd-8020-67d146a850e0},2"; // PKEY_Device_DeviceDesc

    public static bool HasCable => Native.me_find_cable(out _) != 0;

    public static bool OwnsCable
    {
        get
        {
            using var owner = Registry.LocalMachine.OpenSubKey(OwnerKey);
            return owner?.GetValue(OwnerValue) is not null;
        }
    }

    public static int Install()
    {
        try
        {
            if (HasCable)
            {
                Log.Write("VB-CABLE is already installed; using it as it is");
                return Ok;
            }
            var defaults = SaveDefaults();
            var sonar = SonarRouting.Connect();
            RunVendorSetup("-i -h");
            using (var owner = Registry.LocalMachine.CreateSubKey(OwnerKey)) owner.SetValue(OwnerValue, 1);

            var cable = default(Native.Cable);
            if (!WaitFor(() => Native.me_find_cable(out cable) != 0, TimeSpan.FromSeconds(30)))
            {
                Log.Write("VB-CABLE is installed, but its devices need a restart of Windows to appear");
                return RestartNeeded;
            }
            RestoreDefaults(defaults);
            Rename("Capture", cable.MicId!, MicName);
            Rename("Render", cable.SinkId!, SinkName);
            if (sonar is null) Thread.Sleep(3000); // the other devices of the cable may still be appearing
            else sonar.KeepAwayFrom(cable.MicId!, cable.SinkId!);
            Native.me_find_cable(out cable);
            if (cable.ExtraId.Length > 0) Native.me_set_endpoint_visible(cable.ExtraId, 0);
            RestoreDefaults(defaults); // Windows can move them a little later, too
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
            RunVendorSetup("-u -h");
            var gone = WaitFor(() => !HasCable, TimeSpan.FromSeconds(20));
            Registry.LocalMachine.DeleteSubKey(OwnerKey, throwOnMissingSubKey: false);
            Log.Write(gone ? "VB-CABLE removed" : "VB-CABLE goes away after a restart of Windows");
            return gone ? Ok : RestartNeeded;
        }
        catch (Exception e)
        {
            Log.Write($"Driver removal failed: {e.Message}");
            return Failed;
        }
    }

    private static void RunVendorSetup(string arguments)
    {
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
            using var http = new HttpClient { Timeout = TimeSpan.FromMinutes(2) };
            var pack = http.GetByteArrayAsync(PackUrl).GetAwaiter().GetResult();
            if (!Convert.ToHexString(SHA256.HashData(pack)).Equals(PackSha256, StringComparison.OrdinalIgnoreCase))
                throw new InvalidDataException("the downloaded VB-CABLE pack does not match the expected checksum");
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

    private static List<(int Flow, int Role, string Id)> SaveDefaults()
    {
        var list = new List<(int, int, string)>();
        foreach (var flow in new[] { Native.Render, Native.Capture })
            foreach (var role in new[] { Native.Console, Native.Multimedia, Native.Communications })
                if (Native.DefaultEndpoint(flow, role) is { } endpoint) list.Add((flow, role, endpoint.Id));
        return list;
    }

    /// <summary>A new audio device can become the default; system sound must not go into the microphone.</summary>
    private static void RestoreDefaults(List<(int Flow, int Role, string Id)> defaults)
    {
        foreach (var (flow, role, id) in defaults)
            if (Native.DefaultEndpoint(flow, role)?.Id != id) Native.me_set_default_endpoint(id, role);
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
