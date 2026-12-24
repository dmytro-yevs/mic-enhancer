using System.IO;
using System.Windows.Threading;
using Microsoft.Win32;
using MicEnhancer.Audio;

namespace MicEnhancer;

public enum StatusKind { Off, Standby, DriverMissing, NoDevice, DeviceLost, PermissionDenied, Failed, Running }

/// <param name="Detail">Device name, or the reason of a failure.</param>
/// <param name="Replacing">The chosen microphone that the running one stands in for.</param>
public sealed record AppStatus(StatusKind Kind, string Detail = "", string? Replacing = null)
{
    public bool IsRunning => Kind == StatusKind.Running;

    public string Text => Kind switch
    {
        StatusKind.Off => "Off",
        StatusKind.Standby => "Standby: waiting for an app to use Enhanced Microphone",
        StatusKind.DriverMissing => "Driver not installed",
        StatusKind.NoDevice => "No microphone available",
        StatusKind.DeviceLost => $"Microphone disconnected: {Detail}",
        StatusKind.PermissionDenied => "Microphone access denied in Windows Settings",
        StatusKind.Failed => $"Error: {Detail}",
        _ => Replacing is null ? $"Running: {Detail}" : $"Running: {Detail} ({Replacing} disconnected)",
    };
}

/// <summary>Noise reduction strength steps, mapped to the engine's attenuation limit.</summary>
public enum NoiseReductionLevel { Light, Balanced, Strong, Max }

public static class NoiseReductionLevels
{
    public static readonly NoiseReductionLevel[] All = Enum.GetValues<NoiseReductionLevel>();

    public static float AttenuationDb(this NoiseReductionLevel level) => level switch
    {
        NoiseReductionLevel.Light => 12,
        NoiseReductionLevel.Balanced => 24,
        NoiseReductionLevel.Strong => 40,
        _ => 100,
    };

    /// <summary>The step closest to a stored attenuation; ties go to the stronger step.</summary>
    public static NoiseReductionLevel Nearest(float db) => All.Reverse().MinBy(l => Math.Abs(l.AttenuationDb() - db));
}

/// <summary>
/// Owns the settings, the DSP chain and the audio pipeline, and keeps the actual audio state in line
/// with the desired one (<see cref="Reconcile"/>) after any device, power or settings change.
/// The pipeline runs on demand: while an app records from Enhanced Microphone, while the panel is
/// visible or while a mic test records. Otherwise the physical microphone is released.
/// Lives on the UI thread.
/// </summary>
public sealed class AppController : IDisposable
{
    /// <summary>How long the pipeline outlives its last client, so an app that restarts its stream does not make the microphone flap.</summary>
    private static readonly TimeSpan ReleaseDelay = TimeSpan.FromSeconds(1.5);
    private const int RecentDeviceLimit = 8;
    private const int AccessDenied = unchecked((int)0x80070005);
    private const int DeviceInUse = unchecked((int)0x8889000A); // AUDCLNT_E_DEVICE_IN_USE
    private static readonly HashSet<int> DeviceGone =
    [
        unchecked((int)0x88890004), // AUDCLNT_E_DEVICE_INVALIDATED: unplugged, disabled or its format changed
        unchecked((int)0x88890010), // AUDCLNT_E_SERVICE_NOT_RUNNING
        unchecked((int)0x88890026), // AUDCLNT_E_RESOURCES_INVALIDATED
        unchecked((int)0x80070490), // the endpoint no longer exists
    ];

    private readonly Settings _settings = Settings.Load();
    private readonly AudioWatcher _watcher;
    private readonly Dispatcher _dispatcher = Dispatcher.CurrentDispatcher;
    private readonly DispatcherTimer _saveTimer, _healthTimer, _pipelineTimer, _releaseTimer, _resumeTimer;

    private AudioSnapshot? _audio; // null until the first snapshot arrives
    private AppStatus _status = new(StatusKind.Off);
    private bool _suspended, _demanded, _panelVisible, _testDemand, _disposed, _changePending;

    private IntPtr _chain, _spareChain, _pipeline;
    private bool _preparingSpare, _chainFailed, _streaming;
    private DateTime _chainRetryAt, _guardAt;
    private AppStatus? _runningStatus;
    /// <summary>An app recorded from the chain, so it still holds that app's audio. Runs only for
    /// live monitoring or a mic test carry over just the user's own signal and do not count.</summary>
    private bool _chainUsed;
    private (string Mic, string Sink)? _running;
    private DateTime _retryAt = DateTime.MinValue;
    private (int In, int Out) _lastTicks;
    private int _stalledChecks, _healthTicks;

    public AppController()
    {
        _settings.DenoiseAttenDb = NoiseReduction.AttenuationDb();
        _watcher = new AudioWatcher(Apply);
        _saveTimer = Timer(0.4, () => { _saveTimer!.Stop(); _settings.Save(); });
        _healthTimer = Timer(2, HealthCheck);
        _pipelineTimer = Timer(0.1, CheckPipeline);
        _releaseTimer = Timer(ReleaseDelay.TotalSeconds, Release);
        _resumeTimer = Timer(1.5, () => { _resumeTimer!.Stop(); SetSuspended(false); });
        LaunchAtLogin = Autostart.IsEnabled;
    }

    /// <summary>Something the panel or the tray icon shows has changed. Changes made together raise it once.</summary>
    public event Action? Changed;

    public LiveMonitor Monitor { get; } = new();

    // ---- Settings ----

    public bool Enabled
    {
        get => _settings.Enabled;
        set { _settings.Enabled = value; Save(); Reconcile(); }
    }

    /// <summary>The microphone the user chose. While it is unavailable another one stands in (<see cref="ActiveDeviceId"/>).</summary>
    public string? DeviceId
    {
        get => _settings.DeviceId;
        set
        {
            _settings.DeviceId = value;
            if (value is not null)
            {
                _settings.RecentDeviceIds.Remove(value);
                _settings.RecentDeviceIds.Insert(0, value);
                if (_settings.RecentDeviceIds.Count > RecentDeviceLimit)
                    _settings.RecentDeviceIds.RemoveRange(RecentDeviceLimit, _settings.RecentDeviceIds.Count - RecentDeviceLimit);
                RememberDevices();
            }
            Save();
            Reconcile();
        }
    }

    public float InputGainDb { get => _settings.InputGainDb; set { _settings.InputGainDb = value; ParamsChanged(); } }
    public bool DenoiseEnabled { get => _settings.DenoiseEnabled; set { _settings.DenoiseEnabled = value; ParamsChanged(); } }
    public bool AgcEnabled { get => _settings.AgcEnabled; set { _settings.AgcEnabled = value; ParamsChanged(); } }

    public NoiseReductionLevel NoiseReduction
    {
        get => NoiseReductionLevels.Nearest(_settings.DenoiseAttenDb);
        set { _settings.DenoiseAttenDb = value.AttenuationDb(); ParamsChanged(); }
    }

    // ---- State ----

    public AppStatus Status
    {
        get => _status;
        private set
        {
            if (value == _status) return;
            _status = value;
            Log.Write($"Status: {value.Text}");
            RaiseChanged();
        }
    }

    public IReadOnlyList<InputDevice> Devices => _audio?.Devices ?? [];
    /// <summary>The available device that is the chosen microphone, possibly under a new ID; null while it is unavailable.</summary>
    public string? ChosenDeviceId { get; private set; }
    /// <summary>The device the pipeline uses: the chosen one or a stand-in.</summary>
    public string? ActiveDeviceId { get; private set; }
    public bool DriverInstalled => _audio?.CableMicId is not null;
    public bool IsSystemMicrophone => _audio?.IsSystemMicrophone ?? false;
    public string? DefaultOutputName => _audio?.DefaultOutputName;
    public bool ClientActive => _audio?.ClientActive ?? false;
    public IReadOnlyList<string> ClientNames => _audio?.ClientNames ?? [];
    public bool LaunchAtLogin { get; private set; }
    public string? LaunchAtLoginNote { get; private set; }

    /// <summary>The panel is on screen: the pipeline runs for live monitoring.</summary>
    public bool PanelVisible
    {
        get => _panelVisible;
        set
        {
            if (value == _panelVisible) return;
            _panelVisible = value;
            if (value)
            {
                LaunchAtLogin = Autostart.IsEnabled; // it can be changed in Windows Settings
                _watcher.Refresh();
            }
            Reconcile();
        }
    }

    /// <summary>A mic test records: the pipeline runs even if nothing else wants it.</summary>
    public bool TestDemand
    {
        get => _testDemand;
        set { if (value != _testDemand) { _testDemand = value; Reconcile(); } }
    }

    public string NameOf(string deviceId) =>
        Devices.FirstOrDefault(d => d.Id == deviceId)?.Name ?? _settings.DeviceNames.GetValueOrDefault(deviceId, "Microphone");

    // ---- Lifecycle ----

    public void Activate()
    {
        SystemEvents.PowerModeChanged += OnPowerModeChanged;
        PrepareSpare(); // loads the noise model, so the first start does not wait for it
        _healthTimer.Start();
        _watcher.Start();
        if (DriverSetup.IsUnfinished) Task.Run(() => { DriverSetup.FinishElevated(); _watcher.Refresh(); });
    }

    public void Dispose()
    {
        if (_disposed) return;
        _disposed = true;
        SystemEvents.PowerModeChanged -= OnPowerModeChanged;
        foreach (var timer in new[] { _saveTimer, _healthTimer, _pipelineTimer, _releaseTimer, _resumeTimer }) timer.Stop();
        _watcher.Dispose();
        StopPipeline();
        // A spare that is still loading is destroyed by its completion.
        foreach (var chain in new[] { _chain, _spareChain })
            if (chain != IntPtr.Zero) Native.vc_destroy(chain);
        _chain = _spareChain = IntPtr.Zero;
        Monitor.Dispose();
        _settings.Save();
    }

    // ---- Actions ----

    public void UseAsSystemMicrophone()
    {
        if (_audio?.CableMicId is not { } mic) return;
        foreach (var role in new[] { Native.Console, Native.Multimedia, Native.Communications })
        {
            var hr = Native.me_set_default_endpoint(mic, role);
            if (hr < 0) Log.Write($"Setting the default microphone (role {role}) failed: 0x{hr:X8}");
        }
        _watcher.Refresh();
    }

    public void SetLaunchAtLogin(bool on)
    {
        try
        {
            Autostart.Set(on);
            LaunchAtLoginNote = null;
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException or System.Security.SecurityException)
        {
            LaunchAtLoginNote = "Could not change it. Check Mic Enhancer in Windows Settings > Apps > Startup, then try again.";
            Log.Write($"Launch at login: {e.Message}");
        }
        LaunchAtLogin = Autostart.IsEnabled;
        RaiseChanged();
    }

    // ---- Audio and power events ----

    private void Apply(AudioSnapshot snapshot)
    {
        var first = _audio is null;
        var devicesChanged = first || !_audio!.Devices.SequenceEqual(snapshot.Devices);
        if (first || (_audio!.CableSinkId is null) != (snapshot.CableSinkId is null))
            Log.Write($"Driver {(snapshot.CableSinkId is null ? "missing" : "found")}");
        _audio = snapshot;
        if (devicesChanged)
        {
            Log.Write($"Input devices ({snapshot.Devices.Count}): {string.Join(", ", snapshot.Devices.Select(d => d.Name))}");
            RememberDevices();
        }
        GuardSonar(snapshot);
        if (DeviceId is null && PreferredDevice() is { } preferred) DeviceId = preferred; // reconciles
        else Reconcile();
        RaiseChanged();
    }

    /// <summary>
    /// Keeps Sonar away from our cable when the driver setup could not: Sonar was not running then, or was
    /// installed later. Tries once a minute until Sonar agrees.
    /// </summary>
    private void GuardSonar(AudioSnapshot snapshot)
    {
        if (snapshot.CableSinkId is not { } sink || _settings.GuardedCableId == sink || DateTime.UtcNow < _guardAt ||
            !SonarRouting.IsInstalled || !DriverSetup.OwnsCable) return;
        _guardAt = DateTime.UtcNow.AddMinutes(1);
        Task.Run(() => Native.me_find_cable(out var cable) != 0 && SonarRouting.Connect() is { } sonar &&
                       sonar.KeepAwayFrom(cable.MicId, cable.SinkId, cable.ExtraId))
            .ContinueWith(done => _dispatcher.BeginInvoke(() =>
            {
                if (_disposed || !done.IsCompletedSuccessfully || !done.Result) return;
                _settings.GuardedCableId = sink;
                Save();
            }));
    }

    private string? PreferredDevice() =>
        (Devices.FirstOrDefault(d => d.Id == _audio?.DefaultInputId) ?? Devices.FirstOrDefault())?.Id;

    /// <summary>Stores names and models of the microphones the user chose.</summary>
    private void RememberDevices()
    {
        var changed = false;
        foreach (var d in Devices.Where(d => _settings.RecentDeviceIds.Contains(d.Id)))
        {
            changed |= _settings.DeviceNames.GetValueOrDefault(d.Id) != d.Name || _settings.DeviceModels.GetValueOrDefault(d.Id) != d.Model;
            _settings.DeviceNames[d.Id] = d.Name;
            _settings.DeviceModels[d.Id] = d.Model;
        }
        foreach (var id in _settings.DeviceNames.Keys.Where(id => !_settings.RecentDeviceIds.Contains(id)).ToArray())
        {
            _settings.DeviceNames.Remove(id);
            _settings.DeviceModels.Remove(id);
        }
        if (changed) Save();
    }

    /// <summary>
    /// The available device that is <paramref name="id"/>: the same ID, or the same hardware under a new ID
    /// (it changes with the USB port), matched by model. The stored choice is not rewritten: an identical
    /// second unit can match too, and the exact ID wins once it is back.
    /// </summary>
    private InputDevice? AvailableDevice(string id) =>
        Devices.FirstOrDefault(d => d.Id == id) ??
        (_settings.DeviceModels.TryGetValue(id, out var model) && model.Length > 0 ? Devices.FirstOrDefault(d => d.Model == model) : null);

    /// <summary>
    /// Stands in for the chosen microphone: a previously chosen one, then the built-in one, then the system
    /// default, then any other. Bluetooth microphones the user never chose come last, as opening one switches
    /// the headset to its call profile.
    /// </summary>
    private InputDevice? StandInDevice(string id)
    {
        foreach (var recent in _settings.RecentDeviceIds.Where(r => r != id))
            if (AvailableDevice(recent) is { } device) return device;
        var quiet = Devices.Where(d => d.Kind != DeviceKind.Bluetooth).ToArray();
        return quiet.FirstOrDefault(d => d.Kind == DeviceKind.BuiltIn) ?? quiet.FirstOrDefault(d => d.Id == _audio?.DefaultInputId) ??
               quiet.FirstOrDefault() ?? Devices.FirstOrDefault();
    }

    private void OnPowerModeChanged(object sender, PowerModeChangedEventArgs e) => _dispatcher.BeginInvoke(() =>
    {
        if (_disposed) return;
        if (e.Mode == PowerModes.Suspend)
        {
            _resumeTimer.Stop();
            SetSuspended(true);
        }
        else if (e.Mode == PowerModes.Resume)
        {
            _resumeTimer.Stop();
            _resumeTimer.Start(); // gives Windows a moment to bring the devices back
        }
    });

    private void SetSuspended(bool value)
    {
        Log.Write(value ? "System sleep: stopping audio" : "System wake: resuming audio");
        _suspended = value;
        if (!value)
        {
            StopPipeline(); // start fresh after wake
            _watcher.Refresh();
        }
        Reconcile();
    }

    /// <summary>
    /// Restarts a pipeline whose device callbacks stopped, and re-reads the audio state in case a change
    /// was not reported: every 2 s while something depends on it, every 10 s otherwise.
    /// </summary>
    private void HealthCheck()
    {
        if (_pipeline != IntPtr.Zero)
        {
            Native.PipelineStatus(_pipeline, out var input, out var output, out _, out _);
            _stalledChecks = input == _lastTicks.In || output == _lastTicks.Out ? _stalledChecks + 1 : 0;
            _lastTicks = (input, output);
            if (_stalledChecks >= 2)
            {
                Log.Write("Audio callbacks stalled, restarting the pipeline");
                StopPipeline();
            }
        }
        if (_panelVisible || _demanded || Status.Kind is not (StatusKind.Standby or StatusKind.Off) || ++_healthTicks % 5 == 0) _watcher.Refresh();
    }

    /// <summary>The streams open and fail on their own threads; this picks up the result.</summary>
    private void CheckPipeline()
    {
        if (_pipeline == IntPtr.Zero) return;
        var state = Native.PipelineStatus(_pipeline, out _, out _, out var error, out var step);
        if (state == StreamState.Running && !_streaming)
        {
            _streaming = true;
            Status = _runningStatus!;
        }
        if (state != StreamState.Failed) return;
        Log.Write($"Audio failed: could not {step} (0x{error:X8})");
        StopPipeline();
        if (DeviceGone.Contains(error))
        {
            // Usually a device that was unplugged or reconfigured: a fresh snapshot decides what to run next.
            _retryAt = DateTime.UtcNow.AddSeconds(0.3);
        }
        else
        {
            _retryAt = DateTime.UtcNow.AddSeconds(2);
            Status = error switch
            {
                AccessDenied => new(StatusKind.PermissionDenied),
                DeviceInUse => new(StatusKind.Failed, "another app has exclusive use of the microphone"),
                _ => new(StatusKind.Failed, $"could not {step} (0x{error:X8})"),
            };
        }
        var retry = new DispatcherTimer { Interval = _retryAt - DateTime.UtcNow + TimeSpan.FromMilliseconds(50) };
        retry.Tick += (_, _) => { retry.Stop(); if (!_disposed) _watcher.Refresh(); };
        retry.Start();
    }

    // ---- Demand ----

    private bool Wanted => ClientActive || _testDemand || _panelVisible;

    /// <summary>Turning on is immediate; turning off waits <see cref="ReleaseDelay"/>.</summary>
    private void RefreshDemand()
    {
        if (ClientActive) _chainUsed = true;
        if (Wanted)
        {
            _releaseTimer.Stop();
            _demanded = true;
        }
        else if (_demanded && !_releaseTimer.IsEnabled) _releaseTimer.Start();
    }

    private void Release()
    {
        _releaseTimer.Stop();
        if (Wanted) return;
        _demanded = false;
        Reconcile();
    }

    // ---- Reconcile ----

    private void Reconcile()
    {
        if (_disposed || _audio is not { } audio) return;
        RefreshDemand();

        var chosen = DeviceId is { } id ? AvailableDevice(id) : null;
        var device = chosen ?? (DeviceId is { } missing ? StandInDevice(missing) : null);
        if (chosen?.Id != ChosenDeviceId || device?.Id != ActiveDeviceId)
        {
            if (device is not null && chosen is null && device.Id != ActiveDeviceId)
                Log.Write($"{NameOf(DeviceId!)} unavailable, using {device.Name}");
            ChosenDeviceId = chosen?.Id;
            ActiveDeviceId = device?.Id;
            RaiseChanged();
        }

        if (!Enabled || _suspended) Idle(new(StatusKind.Off));
        else if (audio.CableSinkId is null) Idle(new(StatusKind.DriverMissing));
        else if (DeviceId is null) Idle(new(StatusKind.NoDevice));
        else if (device is null) Idle(new(StatusKind.DeviceLost, NameOf(DeviceId)));
        else if (audio.PermissionDenied) Idle(new(StatusKind.PermissionDenied));
        else if (!_demanded) Idle(new(StatusKind.Standby));
        else
        {
            var status = new AppStatus(StatusKind.Running, device.Name, chosen is null ? NameOf(DeviceId) : null);
            if (_pipeline != IntPtr.Zero && _running == (device.Id, audio.CableSinkId))
            {
                _runningStatus = status;
                if (_streaming) Status = status; // until then the previous status stays
            }
            else if (DateTime.UtcNow >= _retryAt) Start(device.Id, audio.CableSinkId, status);
        }
    }

    private void Start(string micId, string sinkId, AppStatus status)
    {
        StopPipeline();
        if (_spareChain != IntPtr.Zero) // the pipeline is stopped, so the used chain can go
        {
            if (_chain != IntPtr.Zero) Native.vc_destroy(_chain);
            (_chain, _spareChain) = (_spareChain, IntPtr.Zero);
            _chainUsed = ClientActive;
            Monitor.LatencySamples = Native.vc_latency_samples(_chain);
        }
        if (_chain == IntPtr.Zero)
        {
            if (_chainFailed) Status = new(StatusKind.Failed, "could not load the noise model");
            PrepareSpare(); // starts once it is loaded
            return;
        }
        Monitor.ClearHistory(); // no audio thread runs between stop and start
        _pipeline = Native.me_pipeline_start(micId, sinkId, _chain, Monitor.History, Monitor.Recorder);
        if (_pipeline == IntPtr.Zero)
        {
            _retryAt = DateTime.UtcNow.AddSeconds(2);
            Status = new(StatusKind.Failed, "could not start audio");
            return;
        }
        _running = (micId, sinkId);
        _lastTicks = (-1, -1);
        _stalledChecks = 0;
        _streaming = false;
        _runningStatus = status;
        _pipelineTimer.Start();
    }

    /// <summary>Stops the pipeline and keeps the chain, so a restart resumes without loading the model.</summary>
    private void StopPipeline()
    {
        _pipelineTimer.Stop();
        if (_pipeline != IntPtr.Zero) Native.me_pipeline_stop(_pipeline);
        _pipeline = IntPtr.Zero;
        _running = null;
    }

    /// <summary>
    /// Stops with no restart to follow. If the chain holds an app's audio from the finished run, a clean
    /// spare is loaded in the background for the next start, so that run does not carry audio over from this one.
    /// </summary>
    private void Idle(AppStatus status)
    {
        StopPipeline();
        Status = status;
        if (_chainUsed && _spareChain == IntPtr.Zero) PrepareSpare();
    }

    // ---- DSP chain ----

    private void PrepareSpare()
    {
        if (_preparingSpare || DateTime.UtcNow < _chainRetryAt) return;
        _preparingSpare = true;
        var model = Path.Combine(AppContext.BaseDirectory, "DeepFilterNet3_onnx.tar.gz");
        var parameters = CurrentParams();
        Task.Run(() => Native.vc_create(model, parameters)).ContinueWith(loaded => _dispatcher.BeginInvoke(() =>
        {
            _preparingSpare = false;
            var chain = loaded.IsCompletedSuccessfully ? loaded.Result : IntPtr.Zero;
            if (_disposed)
            {
                if (chain != IntPtr.Zero) Native.vc_destroy(chain);
                return;
            }
            _chainFailed = chain == IntPtr.Zero;
            if (_chainFailed) Log.Write($"Could not load the noise model {model}: {loaded.Exception?.InnerException?.Message}");
            if (_chainFailed) _chainRetryAt = DateTime.UtcNow.AddSeconds(10);
            _spareChain = chain;
            ApplyParams(); // the settings may have changed while it loaded
            if (_pipeline == IntPtr.Zero) Reconcile();
        }));
    }

    private ChainParams CurrentParams()
    {
        Native.vc_default_params(out var p);
        p.InputGainDb = InputGainDb;
        p.DenoiseEnabled = DenoiseEnabled ? 1 : 0;
        p.DenoiseAttenDb = _settings.DenoiseAttenDb;
        p.AgcEnabled = AgcEnabled ? 1 : 0;
        return p;
    }

    private void ApplyParams()
    {
        var p = CurrentParams();
        foreach (var chain in new[] { _chain, _spareChain })
            if (chain != IntPtr.Zero) Native.vc_set_params(chain, p);
    }

    private void ParamsChanged()
    {
        ApplyParams();
        Save();
        RaiseChanged();
    }

    // ---- Helpers ----

    private void Save()
    {
        _saveTimer.Stop();
        _saveTimer.Start();
    }

    private void RaiseChanged()
    {
        if (_changePending) return;
        _changePending = true;
        _dispatcher.BeginInvoke(DispatcherPriority.DataBind, () =>
        {
            _changePending = false;
            if (!_disposed) Changed?.Invoke();
        });
    }

    private static DispatcherTimer Timer(double seconds, Action tick)
    {
        var timer = new DispatcherTimer { Interval = TimeSpan.FromSeconds(seconds) };
        timer.Tick += (_, _) => tick();
        return timer;
    }
}
