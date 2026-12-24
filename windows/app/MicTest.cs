using System.Windows.Threading;
using MicEnhancer.Audio;

namespace MicEnhancer;

/// <summary>Levels of one take signal per 10 ms frame, plus its voice level and noise floor.</summary>
public sealed record TakeLevels(float[] Frames, float VoiceDb, float NoiseDb);

public sealed record TakeResult(TakeLevels Original, TakeLevels Enhanced);

public enum TestPhase { Idle, Recording, Result }

public enum Take { Original = 0, Enhanced = 1 }

/// <summary>
/// "Test your mic": records 5 s of the original microphone signal and the enhanced output, time-aligned
/// on the DSP thread, and plays them back with an A/B switch. The result lives only in memory.
/// </summary>
public sealed class MicTest : IDisposable
{
    /// <summary>How long a take may go without progress before the test gives up.</summary>
    private static readonly TimeSpan StallTimeout = TimeSpan.FromSeconds(3);

    private readonly AppController _controller;
    private readonly DispatcherTimer _timer = new() { Interval = TimeSpan.FromMilliseconds(100) };
    private float[] _original = [], _enhanced = [];
    private IntPtr _player;
    private int _startFrame;
    private double _lastProgress;
    private DateTime _lastAdvance;

    public MicTest(AppController controller)
    {
        _controller = controller;
        _timer.Tick += (_, _) => Tick();
    }

    public event Action? Changed;

    public TestPhase Phase { get; private set; }
    public TakeResult? Result { get; private set; }
    /// <summary>The take that is audible while playing, null when stopped.</summary>
    public Take? Playing { get; private set; }
    /// <summary>Why the last test could not record; shown until the next start.</summary>
    public string? Failure { get; private set; }

    /// <summary>0...1 of the take recorded so far; poll it.</summary>
    public double RecordingProgress => _controller.Monitor.TakeProgress;
    /// <summary>0...1 playback position; poll it.</summary>
    public double PlaybackProgress => _original.Length == 0 ? 0 : (double)Position / _original.Length;

    private int Position => _player == IntPtr.Zero ? _startFrame : Native.me_take_player_position(_player);

    public void Start()
    {
        if (!_controller.Enabled) return;
        StopPlayback();
        Result = null;
        Failure = null;
        _controller.Monitor.StartTake();
        Phase = TestPhase.Recording;
        _controller.TestDemand = true;
        _lastProgress = -1;
        _lastAdvance = DateTime.UtcNow;
        _timer.Start();
        Changed?.Invoke();
    }

    public void Cancel()
    {
        if (Phase != TestPhase.Recording) return;
        _timer.Stop();
        _controller.Monitor.CancelTake();
        _controller.TestDemand = false;
        Phase = TestPhase.Idle;
        Changed?.Invoke();
    }

    public void Dismiss()
    {
        Cancel();
        Failure = null;
        StopPlayback();
        Result = null;
        _original = _enhanced = [];
        _startFrame = 0;
        Phase = TestPhase.Idle;
        Changed?.Invoke();
    }

    /// <summary>Plays a take. The audible take pauses; the other one takes over at the same position.</summary>
    public void Toggle(Take take)
    {
        if (Playing == take) StopPlayback();
        else if (Playing is not null)
        {
            Native.me_take_player_select(_player, (int)take);
            Playing = take;
        }
        else
        {
            _player = Native.me_take_player_start(_original, _enhanced, _original.Length, _startFrame, (int)take);
            if (_player == IntPtr.Zero) return;
            Playing = take;
            _timer.Start();
        }
        Changed?.Invoke();
    }

    /// <summary>The panel closed: stops recording and playback, keeps a finished result.</summary>
    public void PanelClosed()
    {
        Cancel();
        if (Playing is null) return;
        StopPlayback();
        Changed?.Invoke();
    }

    public void Dispose()
    {
        _timer.Stop();
        StopPlayback();
    }

    private void Tick()
    {
        if (Phase == TestPhase.Recording) CheckRecording();
        else if (Playing is null) _timer.Stop();
        else if (Native.me_take_player_finished(_player) != 0)
        {
            StopPlayback();
            _startFrame = 0;
            Changed?.Invoke();
        }
    }

    private void CheckRecording()
    {
        if (_controller.Monitor.TakeState == TakeState.Done)
        {
            Finish();
            return;
        }
        var progress = RecordingProgress;
        if (progress != _lastProgress)
        {
            _lastProgress = progress;
            _lastAdvance = DateTime.UtcNow;
        }
        else if (DateTime.UtcNow - _lastAdvance > StallTimeout)
        {
            var status = _controller.Status;
            Cancel();
            Failure = status.Kind is StatusKind.Running or StatusKind.Standby ? "The microphone stopped. Try again." : status.Text;
            Log.Write($"Mic test stalled: {status.Text}");
            Changed?.Invoke();
        }
    }

    private void Finish()
    {
        _timer.Stop();
        _controller.TestDemand = false;
        if (_controller.Monitor.CollectTake() is { } take)
        {
            (_original, _enhanced) = take;
            _startFrame = 0;
            Result = Analyze(_original, _enhanced);
            Phase = TestPhase.Result;
        }
        else Phase = TestPhase.Idle;
        Changed?.Invoke();
    }

    private void StopPlayback()
    {
        if (_player == IntPtr.Zero) return;
        var reached = Position;
        Native.me_take_player_stop(_player);
        _player = IntPtr.Zero;
        _startFrame = reached >= _original.Length ? 0 : reached;
        Playing = null;
    }

    // ---- Analysis ----

    private static TakeResult Analyze(float[] original, float[] enhanced)
    {
        var a = FrameLevels(original);
        var b = FrameLevels(enhanced);
        // Frames of the original at least 12 dB above its noise floor (10th percentile) are voice.
        var floor = a.Order().ElementAt(a.Length / 10);
        var voice = a.Select(level => level > floor + 12).ToArray();
        return new TakeResult(Levels(a, voice), Levels(b, voice));
    }

    private static float[] FrameLevels(float[] signal)
    {
        var levels = new float[signal.Length / LiveMonitor.FrameLength];
        for (var f = 0; f < levels.Length; f++)
        {
            float energy = 0;
            foreach (var x in signal.AsSpan(f * LiveMonitor.FrameLength, LiveMonitor.FrameLength)) energy += x * x;
            levels[f] = MathF.Max(-120, 10 * MathF.Log10(MathF.Max(energy / LiveMonitor.FrameLength, 1e-12f)));
        }
        return levels;
    }

    /// <summary>Voice level: mean of the loudest fifth of the voice frames. Noise: median of the others.</summary>
    private static TakeLevels Levels(float[] frames, bool[] voice)
    {
        var voiced = frames.Where((_, i) => voice[i]).OrderDescending().ToArray();
        var quiet = frames.Where((_, i) => !voice[i]).Order().ToArray();
        var voiceDb = voiced.Length == 0 ? frames.Max() : voiced.Take(Math.Max(1, voiced.Length / 5)).Average();
        var noiseDb = quiet.Length == 0 ? frames.Min() : quiet[quiet.Length / 2];
        return new TakeLevels(frames, voiceDb, noiseDb);
    }
}
