using System.Windows;
using Microsoft.Win32;
using MicEnhancer.UI;

namespace MicEnhancer;

/// <summary>
/// Entry point: a notification area icon that toggles the panel. Command line, used by the installer:
/// --install-driver and --uninstall-driver (elevated; the exit code is a DriverSetup constant),
/// --has-driver and --owns-driver (exit code 0 means yes), --quit closes a running copy and waits for it.
/// </summary>
public partial class App : Application
{
    private const string InstanceName = @"Local\MicEnhancer";
    private Mutex? _instance;
    private EventWaitHandle? _showRequest, _quitRequest;
    private AppController? _controller;
    private MicTest? _test;
    private PanelWindow? _panel;
    private TrayIcon? _tray;
    /// <summary>The panel hid because the mouse went down on the icon; the click that follows must not reopen it.</summary>
    private bool _closedByIcon;

    protected override void OnStartup(StartupEventArgs e)
    {
        base.OnStartup(e);
        if (e.Args is ["--install-driver"]) { Shutdown(DriverSetup.Install()); return; }
        if (e.Args is ["--uninstall-driver"]) { Shutdown(DriverSetup.Uninstall()); return; }
        if (e.Args is ["--has-driver"]) { Shutdown(DriverSetup.IsReady ? 0 : 1); return; }
        if (e.Args is ["--owns-driver"]) { Shutdown(DriverSetup.OwnsCable ? 0 : 1); return; }

        _showRequest = new EventWaitHandle(false, EventResetMode.AutoReset, InstanceName + ".Show");
        _quitRequest = new EventWaitHandle(false, EventResetMode.AutoReset, InstanceName + ".Quit");
        _instance = new Mutex(true, InstanceName, out var first);
        if (!first)
        {
            if (e.Args is ["--quit"])
            {
                _quitRequest.Set();
                try { _instance.WaitOne(TimeSpan.FromSeconds(10)); }
                catch (AbandonedMutexException) { } // the other copy ended
            }
            else
            {
                Win32.AllowSetForegroundWindow(Win32.AnyProcess); // the panel of the other copy may take the focus
                _showRequest.Set();
            }
            _instance.Dispose();
            _instance = null;
            Shutdown();
            return;
        }
        if (e.Args is ["--quit"]) { Shutdown(); return; }

        DispatcherUnhandledException += (_, args) => Log.Write($"Unexpected error: {args.Exception}");
        Theme.Apply();
        _controller = new AppController();
        _test = new MicTest(_controller);
        _panel = new PanelWindow(_controller, _test);
        _panel.VisibilityChanged += visible =>
        {
            if (!visible)
            {
                _test.PanelClosed();
                _closedByIcon = _tray?.IsPressed ?? false;
            }
            _controller.PanelVisible = visible;
        };
        _tray = new TrayIcon();
        _tray.Clicked += () => TogglePanel(fromIcon: true);
        _controller.Changed += UpdateTray;
        UpdateTray();
        SystemEvents.UserPreferenceChanged += OnPreferenceChanged;
        ThreadPool.RegisterWaitForSingleObject(_showRequest, (_, _) => Dispatcher.BeginInvoke(() => TogglePanel(fromIcon: false)), null, Timeout.Infinite, false);
        ThreadPool.RegisterWaitForSingleObject(_quitRequest, (_, _) => Dispatcher.BeginInvoke(() => Shutdown()), null, Timeout.Infinite, true);
        _controller.Activate();
        Log.Write($"Mic Enhancer {typeof(App).Assembly.GetName().Version?.ToString(3)} started");
    }

    protected override void OnExit(ExitEventArgs e)
    {
        SystemEvents.UserPreferenceChanged -= OnPreferenceChanged;
        _tray?.Dispose();
        _test?.Dispose();
        _controller?.Dispose();
        _instance?.Dispose();
        base.OnExit(e);
    }

    private void TogglePanel(bool fromIcon)
    {
        if (_panel is null || _tray is null) return;
        var closing = fromIcon && _closedByIcon;
        _closedByIcon = false;
        if (closing) return;
        if (!_panel.IsVisible) _panel.ShowAt(_tray.Bounds());
        else if (fromIcon) _panel.HidePanel();
    }

    private void UpdateTray()
    {
        var status = _controller!.Status;
        var icon = status.Kind switch
        {
            StatusKind.Running => _controller.ClientActive ? IconKind.MicFilled : IconKind.Mic,
            StatusKind.Off => IconKind.MicOff,
            StatusKind.Standby => IconKind.Mic,
            _ => IconKind.Warning,
        };
        _tray?.Update(icon, $"Mic Enhancer: {status.Text}");
    }

    /// <summary>Windows raises this on its own thread when the light or dark theme changes.</summary>
    private void OnPreferenceChanged(object sender, UserPreferenceChangedEventArgs e)
    {
        if (e.Category != UserPreferenceCategory.General) return;
        Dispatcher.BeginInvoke(() =>
        {
            Theme.Apply();
            UpdateTray();
        });
    }
}
