using System.Diagnostics;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Controls.Primitives;
using System.Windows.Input;
using System.Windows.Interop;
using System.Windows.Media;
using System.Windows.Media.Animation;
using System.Windows.Threading;
using MicEnhancer.Audio;

namespace MicEnhancer.UI;

/// <summary>
/// The status panel: a borderless flyout at the notification area icon. It hides on Escape or when it
/// loses the focus, and always stays inside the work area of its screen; taller content scrolls.
/// Nothing redraws while it is hidden.
/// </summary>
public partial class PanelWindow : Window
{
    private const double ShadowMargin = 24, ScreenMargin = 8;
    private const int LiveFrames = 400; // 4 s of 10 ms records

    private readonly AppController _controller;
    private readonly MicTest _test;
    private readonly DispatcherTimer _frames = new(DispatcherPriority.Render) { Interval = TimeSpan.FromMilliseconds(33) };
    private readonly FrameMeters[] _live = new FrameMeters[LiveFrames];
    private readonly FrameMeters[] _take = new FrameMeters[(int)(LiveMonitor.TakeSeconds * 100)];
    private readonly TextBlock[] _detailValues;
    private readonly Stopwatch _clock = Stopwatch.StartNew();
    private FrameworkElement _card;
    private int _tick;
    private bool _refreshing, _showDetails;

    public PanelWindow(AppController controller, MicTest test)
    {
        InitializeComponent();
        (_controller, _test) = (controller, test);
        _card = LiveView;
        _detailValues = new[] { "Mic level", "After boost", "After noise removal", "Auto volume", "Output peak", "Latency" }.Select(AddDetail).ToArray();
        _controller.Changed += RefreshIfVisible;
        _test.Changed += RefreshIfVisible;
        Theme.Changed += RefreshIfVisible;
        _frames.Tick += (_, _) => DrawFrame();
        Strength.SelectionChanged += level => _controller.NoiseReduction = level;
        Deactivated += (_, _) => HidePanel();
        MouseLeftButtonDown += (_, e) => { if (e.Source == this) HidePanel(); }; // the shadow around the panel
        Refresh();
    }

    /// <summary>The panel appeared or went away.</summary>
    public event Action<bool>? VisibilityChanged;

    private bool Live => IsVisible && _controller.Status.IsRunning;

    // ---- Window ----

    protected override void OnSourceInitialized(EventArgs e)
    {
        base.OnSourceInitialized(e);
        // A tool window has no Alt+Tab entry.
        var handle = new WindowInteropHelper(this).Handle;
        Win32.SetWindowLong(handle, Win32.ExStyle, Win32.GetWindowLong(handle, Win32.ExStyle) | Win32.ToolWindow);
    }

    /// <summary>Shows the panel at the tray icon, whose screen rectangle is given in pixels.</summary>
    public void ShowAt(Win32.Rect anchor)
    {
        var screen = Win32.MonitorAt(anchor);
        var scale = screen.Scale;
        var work = screen.Work;
        // A taskbar that hides itself is not part of the work area: stay clear of the icon on it.
        var strip = 80 * scale;
        if (anchor.Bottom > screen.Bounds.Bottom - strip) work.Bottom = Math.Min(work.Bottom, anchor.Top);
        else if (anchor.Top < screen.Bounds.Top + strip) work.Top = Math.Max(work.Top, anchor.Bottom);
        var atTop = (anchor.Top + anchor.Bottom) / 2 < (work.Top + work.Bottom) / 2; // taskbar at the top

        Panel.VerticalAlignment = atTop ? VerticalAlignment.Top : VerticalAlignment.Bottom;
        Panel.Margin = new Thickness(ShadowMargin);
        var available = (work.Bottom - work.Top) / scale - 2 * ScreenMargin;
        Panel.MaxHeight = available;
        // The window is as tall as the panel can get; its empty part is transparent and lets clicks through.
        var height = Math.Min(available, 800) + 2 * ShadowMargin;
        var width = Panel.Width + 2 * ShadowMargin;

        var panelWidth = Panel.Width * scale;
        var left = Math.Clamp((anchor.Left + anchor.Right) / 2.0 - panelWidth / 2, work.Left + ScreenMargin * scale,
            Math.Max(work.Left + ScreenMargin * scale, work.Right - ScreenMargin * scale - panelWidth));
        var x = (int)Math.Round(left - ShadowMargin * scale);
        var y = (int)Math.Round(atTop ? work.Top + (ScreenMargin - ShadowMargin) * scale : work.Bottom + (ShadowMargin - ScreenMargin - height) * scale);

        Refresh();
        Glass.Background = Backdrop.Capture(new Int32Rect((int)left, (int)(y + ShadowMargin * scale), (int)panelWidth, (int)((height - 2 * ShadowMargin) * scale)));
        var handle = new WindowInteropHelper(this).EnsureHandle();
        // Twice: moving to a screen with another scale makes WPF resize the window.
        for (var i = 0; i < 2; i++) Win32.SetWindowPos(handle, IntPtr.Zero, x, y, (int)(width * scale), (int)(height * scale), Win32.NoZOrder | Win32.NoActivate);
        Scroller.ScrollToTop();
        Show();
        Activate();
        Win32.SetForegroundWindow(handle);
        _tick = 0;
        _frames.Start();
        VisibilityChanged?.Invoke(true);
    }

    public void HidePanel()
    {
        if (!IsVisible) return;
        _frames.Stop();
        Hide();
        VisibilityChanged?.Invoke(false);
    }

    protected override void OnClosing(System.ComponentModel.CancelEventArgs e)
    {
        // Alt+F4 hides the panel; the app keeps running.
        if (!Dispatcher.HasShutdownStarted) e.Cancel = true;
        HidePanel();
    }

    protected override void OnPreviewKeyDown(KeyEventArgs e)
    {
        if (e.Key == Key.Escape) HidePanel();
        else if (e.Key == Key.Q && Keyboard.Modifiers == ModifierKeys.Control) Application.Current.Shutdown();
        else
        {
            base.OnPreviewKeyDown(e);
            return;
        }
        e.Handled = true;
    }

    // ---- State ----

    /// <summary>Nothing is drawn while the panel is hidden; <see cref="ShowAt"/> catches up.</summary>
    private void RefreshIfVisible()
    {
        if (IsVisible) Refresh();
    }

    private void Refresh()
    {
        _refreshing = true;
        var on = _controller.Enabled;
        PowerSwitch.IsChecked = on;
        RefreshStatus();

        ShowCard(!on ? OffView : _test.Phase switch
        {
            TestPhase.Recording => RecordingView,
            TestPhase.Result => ResultView,
            _ => LiveView,
        });
        RefreshTestRow();
        RefreshResult();
        RefreshMicrophone();

        Controls.Opacity = on ? 1 : 0.55;
        Boost.Value = _controller.InputGainDb;
        BoostValue.Text = $"+{MathF.Round(_controller.InputGainDb)} dB";
        ShowToggle(DenoiseRow, DenoiseCircle, DenoiseIcon, _controller.DenoiseEnabled);
        ShowToggle(AgcRow, AgcCircle, AgcIcon, _controller.AgcEnabled);
        Strength.Selection = _controller.NoiseReduction;
        Strength.IsEnabled = _controller.DenoiseEnabled;
        Strength.Opacity = _controller.DenoiseEnabled ? 1 : 0.4;

        Show(IsSystemMicrophone, _controller.IsSystemMicrophone);
        Show(UseAsSystemMicrophone, !_controller.IsSystemMicrophone);
        UseAsSystemMicrophone.IsEnabled = _controller.DriverInstalled;
        UseAsSystemMicrophone.Opacity = _controller.DriverInstalled ? 1 : 0.45;

        LaunchAtLogin.IsChecked = _controller.LaunchAtLogin;
        LaunchBox.SetResourceReference(Border.BackgroundProperty, _controller.LaunchAtLogin ? "AccentBrush" : "Fill2Brush");
        Show(LaunchCheck, _controller.LaunchAtLogin);
        LaunchNoteText.Text = _controller.LaunchAtLoginNote ?? "";
        Show(LaunchNote, _controller.LaunchAtLoginNote is not null);

        DrawNumbers();
        if (!Live) Waveform.Show(_live, 0, 0);
        _refreshing = false;
    }

    private void RefreshStatus()
    {
        var status = _controller.Status;
        var running = status.IsRunning;
        (string text, Brush? dot, Brush? halo, bool ring) = 0 switch
        {
            _ when !_controller.Enabled => ("Off", Theme.Tertiary, null, false),
            _ when running && _test.Phase == TestPhase.Recording => ("Recording a test", Theme.Red, Theme.RedSoft, false),
            _ when running && _controller.ClientActive => (InUseText(_controller.ClientNames), Theme.Accent, Theme.AccentSoft, false),
            _ when running => ("Monitoring", (Brush?)null, (Brush?)null, true),
            _ when status.Kind == StatusKind.Standby => ("Standby", Theme.Tertiary, null, false),
            _ when status.Kind == StatusKind.Off => ("Off", Theme.Tertiary, null, false),
            _ => (status.Text, Theme.Orange, null, false),
        };
        StatusText.Text = text;
        StatusText.ToolTip = text.Length > 34 ? text : null;
        StatusDot.Fill = dot;
        StatusDot.Stroke = ring ? Theme.Secondary : null;
        StatusDot.StrokeThickness = 1.25;
        StatusHalo.Fill = halo;
    }

    private static string InUseText(IReadOnlyList<string> names) => names.Count switch
    {
        0 => "In use",
        1 => $"In use by {names[0]}",
        2 => $"In use by {names[0]} and {names[1]}",
        _ => $"In use by {names[0]} and {names.Count - 1} more",
    };

    /// <summary>Switches the content of the live card with a short fade.</summary>
    private void ShowCard(FrameworkElement card)
    {
        if (card == _card) return;
        Show(_card, false);
        Show(card, true);
        _card = card;
        FadeIn(card);
    }

    private static void FadeIn(UIElement element) =>
        element.BeginAnimation(OpacityProperty, new DoubleAnimation(0, 1, TimeSpan.FromSeconds(0.2)) { FillBehavior = FillBehavior.Stop });

    private void RefreshTestRow()
    {
        var available = _controller.Enabled && _controller.DriverInstalled;
        foreach (var (row, phase) in new (UIElement, TestPhase)[] { (TestStart, TestPhase.Idle), (TestRecording, TestPhase.Recording), (TestResult, TestPhase.Result) })
        {
            var show = phase == _test.Phase;
            if (show && row.Visibility != Visibility.Visible) FadeIn(row);
            Show(row, show);
        }
        TestStart.IsEnabled = TestAgain.IsEnabled = available;
        TestDot.Opacity = TestTitle.Opacity = available ? 1 : 0.45;
        TestSubtitle.Text = !_controller.Enabled ? "Turn on Mic Enhancer to run a test"
            : !_controller.DriverInstalled ? "Install the driver to run a test"
            : _test.Failure ?? "Record 5 seconds and hear the difference";
        System.Windows.Automation.AutomationProperties.SetName(TestStart, $"Test your mic. {TestSubtitle.Text}");
        TestSubtitle.SetResourceReference(TextBlock.ForegroundProperty, available && _test.Failure is not null ? "OrangeBrush" : "SecondaryBrush");
    }

    private void RefreshResult()
    {
        OriginalIcon.Kind = _test.Playing == Take.Original ? IconKind.Pause : IconKind.Play;
        EnhancedIcon.Kind = _test.Playing == Take.Enhanced ? IconKind.Pause : IconKind.Play;
        OriginalHalo.Opacity = _test.Playing == Take.Original ? 1 : 0;
        EnhancedHalo.Opacity = _test.Playing == Take.Enhanced ? 1 : 0;
        System.Windows.Automation.AutomationProperties.SetName(PlayOriginal, _test.Playing == Take.Original ? "Pause original" : "Play original");
        System.Windows.Automation.AutomationProperties.SetName(PlayEnhanced, _test.Playing == Take.Enhanced ? "Pause enhanced" : "Play enhanced");
        PlaybackHint.Text = _test.Playing switch
        {
            Take.Original => "Click Enhanced to switch",
            Take.Enhanced => "Click Original to switch",
            _ => _controller.DefaultOutputName is { } name ? $"Plays on {name}" : "Plays on the default output",
        };
        DrawResult();
    }

    private void RefreshMicrophone()
    {
        var chosen = _controller.DeviceId;
        var standIn = _controller.ChosenDeviceId is null ? _controller.ActiveDeviceId : null;
        MicrophoneName.Text = chosen is null ? "No microphone"
            : standIn is not null ? _controller.NameOf(standIn)
            : _controller.ChosenDeviceId is { } id ? _controller.NameOf(id)
            : $"{_controller.NameOf(chosen)} (disconnected)";
        System.Windows.Automation.AutomationProperties.SetName(MicrophoneButton, $"Microphone to enhance: {MicrophoneName.Text}");
        StandInNote.Text = chosen is not null && standIn is not null
            ? $"{_controller.NameOf(chosen)} is disconnected. Switches back when it reconnects." : "";
        Show(StandInNote, StandInNote.Text.Length > 0);
    }

    private static void ShowToggle(ToggleButton row, System.Windows.Shapes.Shape circle, Icon icon, bool on)
    {
        row.IsChecked = on;
        circle.SetResourceReference(System.Windows.Shapes.Shape.FillProperty, on ? "AccentBrush" : "Fill2Brush");
        if (on) icon.Brush = Brushes.White;
        else icon.SetResourceReference(UI.Icon.BrushProperty, "SecondaryBrush");
    }

    private static void Show(UIElement element, bool visible) => element.Visibility = visible ? Visibility.Visible : Visibility.Collapsed;

    // ---- Live drawing: up to 30 frames per second, the numbers at 5 Hz ----

    private void DrawFrame()
    {
        _tick++;
        if (_test.Phase == TestPhase.Recording && _controller.Enabled) DrawRecording();
        else if (_test.Phase == TestPhase.Result && _controller.Enabled)
        {
            if (_test.Playing is not null) DrawResult();
        }
        else if (Live)
        {
            var count = _controller.Monitor.Latest(_live, out var total);
            Waveform.Show(_live, count, total);
            if (_tick % 6 == 0) DrawNumbers();
        }
        Boost.Glow = Live ? BoostedLevel() : 0;
    }

    private readonly FrameMeters[] _newest = new FrameMeters[8];

    private double BoostedLevel()
    {
        var count = _controller.Monitor.Latest(_newest, out _);
        var level = -120f;
        for (var i = 0; i < count; i++) level = Math.Max(level, _newest[i].BoostedRms);
        return MeterElement.Level(level);
    }

    private void DrawNumbers()
    {
        var count = Live ? _controller.Monitor.Latest(_live, out _) : 0;
        var records = _live.AsSpan(0, count);

        // Attenuation the denoiser applies outside speech, averaged over the window.
        float sum = 0;
        var quiet = 0;
        foreach (ref readonly var r in records)
        {
            if (r.Speech != 0 || r.BoostedRms <= -100) continue;
            sum += Math.Max(0, r.BoostedRms - r.DenoisedRms);
            quiet++;
        }
        var on = _controller.DenoiseEnabled;
        RemovedValue.Text = !on ? "0" : quiet >= 10 ? Format.Signed(-sum / quiet) : "\u2013";
        RemovedValue.SetResourceReference(System.Windows.Documents.TextElement.ForegroundProperty, on ? "PrimaryBrush" : "TertiaryBrush");
        RemovedCaption.Text = on ? "Noise removed" : "Noise reduction is off";

        var voice = false;
        foreach (ref readonly var r in records[Math.Max(0, count - 20)..]) voice |= r.Speech != 0;
        SpeechText.Text = voice ? "Voice" : "Silence";
        SpeechText.Foreground = SpeechDot.Fill = voice ? Theme.Accent : Theme.Secondary;
        SpeechBadge.Background = voice ? Theme.AccentSoft : Theme.Fill;

        if (!_showDetails) return;
        float raw = -120, boosted = -120, denoised = -120, output = -120;
        foreach (ref readonly var r in records[Math.Max(0, count - 30)..])
        {
            raw = Math.Max(raw, r.RawPeak);
            boosted = Math.Max(boosted, r.BoostedRms);
            denoised = Math.Max(denoised, r.DenoisedRms);
            output = Math.Max(output, r.OutPeak);
        }
        _detailValues[0].Text = Format.Level(raw);
        _detailValues[1].Text = Format.Level(boosted);
        _detailValues[2].Text = Format.Level(denoised);
        _detailValues[3].Text = count == 0 ? "\u2013" : _controller.AgcEnabled ? $"{Format.Signed(records[^1].AgcGainDb)} dB" : "Off";
        _detailValues[4].Text = Format.Level(output);
        _detailValues[5].Text = $"{_controller.Monitor.LatencySamples * 1000.0 / LiveMonitor.SampleRate:0} ms";
    }

    private void DrawRecording()
    {
        var progress = _test.RecordingProgress;
        var wanted = (int)(progress * _take.Length);
        var count = _controller.Monitor.Latest(_take, out _);
        var skip = Math.Max(0, count - wanted); // older than the take
        count -= skip;
        Array.Copy(_take, skip, _take, 0, count);

        Countdown.Show(progress);
        CountdownText.Text = Math.Max(1, (int)Math.Ceiling(LiveMonitor.TakeSeconds * (1 - progress))).ToString();
        RecordingLevels.Show(_take, count, progress);
        RecordingDot.Opacity = 0.65 + 0.35 * Math.Cos(_clock.Elapsed.TotalSeconds * 2 * Math.PI);
        RecordingCaption.Text = _controller.Monitor.TakeState == TakeState.Armed ? "Starting the microphone\u2026" : "Your mic, as it is";
        var peak = -120f;
        for (var i = Math.Max(0, count - 30); i < count; i++) peak = Math.Max(peak, _take[i].RawPeak);
        RecordingLevel.Text = Format.Level(peak);
    }

    private void DrawResult()
    {
        if (_test.Result is not { } result) return;
        var playing = _test.Playing;
        var position = _test.PlaybackProgress;
        OriginalStrip.Show(result.Original.Frames, false, playing == Take.Original ? position : null, playing == Take.Enhanced);
        EnhancedStrip.Show(result.Enhanced.Frames, true, playing == Take.Enhanced ? position : null, playing == Take.Original);
        LevelScale.Show(result, playing, position);
    }

    private TextBlock AddDetail(string title)
    {
        var label = new TextBlock { Text = title, FontSize = 10 };
        label.SetResourceReference(TextBlock.ForegroundProperty, "TertiaryBrush");
        var value = new TextBlock { FontSize = 12, FontWeight = FontWeights.SemiBold, Margin = new Thickness(0, 1, 0, 0) };
        value.SetResourceReference(TextBlock.ForegroundProperty, "SecondaryBrush");
        DetailsGrid.Children.Add(new StackPanel { Margin = new Thickness(0, 0, 4, 8), Children = { label, value } });
        return value;
    }

    // ---- Actions ----

    private void OnPowerToggle(object? sender, EventArgs e)
    {
        _controller.Enabled = !_controller.Enabled;
        if (!_controller.Enabled) _test.Dismiss();
        Refresh();
    }

    private void OnTurnOnClick(object sender, RoutedEventArgs e)
    {
        _controller.Enabled = true;
        Refresh();
    }

    private void OnDetailsClick(object sender, RoutedEventArgs e)
    {
        _showDetails = !_showDetails;
        Show(Details, _showDetails);
        if (_showDetails) FadeIn(Details);
        DetailsArrow.BeginAnimation(RotateTransform.AngleProperty, new DoubleAnimation(_showDetails ? 180 : 0, TimeSpan.FromSeconds(0.22)) { EasingFunction = new CubicEase() });
        DrawNumbers();
    }

    private void OnMicrophoneClick(object sender, RoutedEventArgs e)
    {
        var menu = new ContextMenu
        {
            Style = (Style)FindResource("MenuPanel"), PlacementTarget = MicrophoneButton, Placement = PlacementMode.Bottom,
            HorizontalOffset = -14, VerticalOffset = -12, MinWidth = MicrophoneButton.ActualWidth + 28,
        };
        var selected = _controller.ChosenDeviceId ?? _controller.DeviceId;
        foreach (var device in _controller.Devices) Add(device.Name, device.Id);
        if (_controller.ChosenDeviceId is null && _controller.DeviceId is { } missing) Add($"{_controller.NameOf(missing)} (disconnected)", missing);
        if (menu.Items.Count > 0) menu.IsOpen = true;

        void Add(string name, string id)
        {
            var item = new MenuItem { Header = new TextBlock { Text = name }, IsChecked = id == selected, Style = (Style)FindResource("MenuRow") };
            System.Windows.Automation.AutomationProperties.SetName(item, id == selected ? $"{name}, selected" : name);
            item.Click += (_, _) => { if (id != selected) _controller.DeviceId = id; };
            menu.Items.Add(item);
        }
    }

    private void OnBoostChanged(object sender, RoutedPropertyChangedEventArgs<double> e)
    {
        if (_refreshing || _controller is null) return;
        _controller.InputGainDb = (float)e.NewValue;
        BoostValue.Text = $"+{e.NewValue:0} dB";
    }

    private void OnDenoiseToggle(object? sender, EventArgs e) => _controller.DenoiseEnabled = !_controller.DenoiseEnabled;
    private void OnAgcToggle(object? sender, EventArgs e) => _controller.AgcEnabled = !_controller.AgcEnabled;
    private void OnTestStartClick(object sender, RoutedEventArgs e) => _test.Start();
    private void OnTestCancelClick(object sender, RoutedEventArgs e) => _test.Cancel();
    private void OnTestDoneClick(object sender, RoutedEventArgs e) => _test.Dismiss();
    private void OnPlayOriginalClick(object sender, RoutedEventArgs e) => _test.Toggle(Take.Original);
    private void OnPlayEnhancedClick(object sender, RoutedEventArgs e) => _test.Toggle(Take.Enhanced);
    private void OnUseAsSystemMicrophoneClick(object sender, RoutedEventArgs e) => _controller.UseAsSystemMicrophone();
    private void OnLaunchAtLoginToggle(object? sender, EventArgs e) => _controller.SetLaunchAtLogin(!_controller.LaunchAtLogin);
    private void OnQuitClick(object sender, RoutedEventArgs e) => Application.Current.Shutdown();

    private void OnOpenStartupSettingsClick(object sender, RoutedEventArgs e) =>
        Process.Start(new ProcessStartInfo("ms-settings:startupapps") { UseShellExecute = true })?.Dispose();
}
