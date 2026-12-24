using System.Diagnostics;
using System.IO;
using System.Runtime.InteropServices;
using System.Windows.Threading;
using Microsoft.Win32;

namespace MicEnhancer.Audio;

/// <param name="Model">Identifies the hardware model. Unlike the ID it stays the same on another USB port.</param>
public sealed record InputDevice(string Id, string Name, string Model, DeviceKind Kind);

/// <summary>State of the audio system at one moment.</summary>
public sealed record AudioSnapshot
{
    public IReadOnlyList<InputDevice> Devices { get; init; } = [];
    /// <summary>VB-CABLE capture side (what apps see as Enhanced Microphone); null when it is not installed.</summary>
    public string? CableMicId { get; init; }
    public string? CableSinkId { get; init; }
    public string? DefaultInputId { get; init; }
    public bool IsSystemMicrophone { get; init; }
    public string? DefaultOutputName { get; init; }
    /// <summary>Some app records from Enhanced Microphone.</summary>
    public bool ClientActive { get; init; }
    public IReadOnlyList<string> ClientNames { get; init; } = [];
    public bool PermissionDenied { get; init; }

    public static AudioSnapshot Take()
    {
        var list = new Native.Microphone[32];
        var count = Native.me_list_microphones(list, list.Length);
        var devices = list.Take(count).Select(m => new InputDevice(m.Id, m.Name, m.Model, m.Kind)).ToArray();

        var hasCable = Native.me_find_cable(out var cable) != 0;
        var input = Native.DefaultEndpoint(Native.Capture, Native.Console)?.Id;
        var active = 0;
        IReadOnlyList<string> names = [];
        if (hasCable)
        {
            var pids = new uint[32];
            active = Native.me_active_clients(cable.MicId, pids, pids.Length, out var known);
            names = pids.Take(known).Select(p => AppNames.Resolve((int)p)).OfType<string>().Distinct().ToArray();
        }
        return new AudioSnapshot
        {
            Devices = devices,
            CableMicId = hasCable ? cable.MicId : null,
            CableSinkId = hasCable ? cable.SinkId : null,
            DefaultInputId = input,
            IsSystemMicrophone = hasCable && input == cable.MicId &&
                                 Native.DefaultEndpoint(Native.Capture, Native.Communications)?.Id == cable.MicId,
            DefaultOutputName = Native.DefaultEndpoint(Native.Render, Native.Console)?.Name,
            ClientActive = active > 0,
            ClientNames = names,
            PermissionDenied = MicrophoneAccessDenied(),
        };
    }

    /// <summary>The switches in Windows Settings > Privacy &amp; security > Microphone that apply to desktop apps.</summary>
    private static bool MicrophoneAccessDenied()
    {
        const string store = @"Software\Microsoft\Windows\CurrentVersion\CapabilityAccessManager\ConsentStore\microphone";
        return Denied(Registry.LocalMachine, store) || Denied(Registry.CurrentUser, store) ||
               Denied(Registry.CurrentUser, store + @"\NonPackaged");

        static bool Denied(RegistryKey root, string path)
        {
            using var key = root.OpenSubKey(path);
            return key?.GetValue("Value") is "Deny";
        }
    }
}

/// <summary>
/// Takes audio snapshots on its own thread, on request and whenever Windows reports a change, and
/// delivers them on the UI thread. The audio service can be slow to answer, so the UI never waits for it.
/// </summary>
public sealed class AudioWatcher : IDisposable
{
    private readonly Dispatcher _dispatcher = Dispatcher.CurrentDispatcher;
    private readonly Action<AudioSnapshot> _deliver;
    private readonly AutoResetEvent _wake = new(false);
    private readonly Native.ChangeCallback _callback; // keeps the delegate alive while native code holds it
    private readonly Thread _thread;
    private volatile bool _stopping;

    public AudioWatcher(Action<AudioSnapshot> deliver)
    {
        _deliver = deliver;
        _callback = Refresh;
        _thread = new Thread(Run) { IsBackground = true, Name = "Audio watcher" };
        _thread.SetApartmentState(ApartmentState.MTA);
    }

    public void Start()
    {
        _thread.Start();
        Native.me_watch_start(_callback);
    }

    /// <summary>Asks for a fresh snapshot; requests made while one is being taken are merged.</summary>
    public void Refresh() => _wake.Set();

    private void Run()
    {
        while (true)
        {
            _wake.WaitOne();
            if (_stopping) return;
            try
            {
                var snapshot = AudioSnapshot.Take();
                _dispatcher.BeginInvoke(() => { if (!_stopping) _deliver(snapshot); });
            }
            catch (Exception e)
            {
                Log.Write($"Audio snapshot failed: {e.Message}");
            }
        }
    }

    public void Dispose()
    {
        _stopping = true;
        Native.me_watch_stop();
        _wake.Set();
        if (_thread.IsAlive) _thread.Join(2000);
    }
}

/// <summary>Resolves an audio client, often a helper process, to the name of the app the user sees.</summary>
internal static partial class AppNames
{
    private static readonly HashSet<string> Shells = new(StringComparer.OrdinalIgnoreCase)
        { "explorer", "services", "svchost", "sihost", "userinit", "winlogon", "wininit" };

    public static string? Resolve(int pid)
    {
        try
        {
            using var client = Process.GetProcessById(pid);
            var current = client;
            // The first process up the chain that owns a window is the app; helpers have none.
            for (var i = 0; i < 6; i++)
            {
                if (current.MainWindowHandle != IntPtr.Zero) return DisplayName(current);
                var parent = Parent(current);
                if (parent is null || Shells.Contains(parent.ProcessName)) break;
                current = parent;
            }
            return DisplayName(client);
        }
        catch (Exception e) when (e is ArgumentException or InvalidOperationException or System.ComponentModel.Win32Exception)
        {
            return null; // the process ended or is protected
        }
    }

    private static string DisplayName(Process process)
    {
        try
        {
            var description = process.MainModule?.FileVersionInfo.FileDescription;
            if (!string.IsNullOrWhiteSpace(description)) return description.Trim();
        }
        catch (Exception e) when (e is System.ComponentModel.Win32Exception or FileNotFoundException) { }
        return process.ProcessName;
    }

    private static Process? Parent(Process process)
    {
        try
        {
            var info = new ProcessBasicInformation();
            if (NtQueryInformationProcess(process.Handle, 0, ref info, Marshal.SizeOf<ProcessBasicInformation>(), out _) != 0) return null;
            var parent = Process.GetProcessById((int)info.ParentPid);
            return parent.StartTime <= process.StartTime ? parent : null; // a later start means the ID was reused
        }
        catch (Exception e) when (e is ArgumentException or InvalidOperationException or System.ComponentModel.Win32Exception)
        {
            return null;
        }
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct ProcessBasicInformation
    {
        public IntPtr ExitStatus, PebBaseAddress, AffinityMask, BasePriority, UniquePid, ParentPid;
    }

    [DllImport("ntdll.dll")]
    private static extern int NtQueryInformationProcess(IntPtr process, int infoClass, ref ProcessBasicInformation info, int size, out int written);
}
