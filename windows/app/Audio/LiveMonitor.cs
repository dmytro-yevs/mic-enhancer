using System.Runtime.InteropServices;

namespace MicEnhancer.Audio;

/// <summary>
/// Live data shared between the DSP thread and the UI without locks: a meter record per 10 ms
/// frame and the mic test take. The DSP thread only writes, the UI thread only reads.
/// </summary>
public sealed class LiveMonitor : IDisposable
{
    public const int SampleRate = 48_000;
    public const int FrameLength = 480;
    public const double TakeSeconds = 5;
    private const int HistoryFrames = 1024; // about 10 s

    internal IntPtr History { get; private set; } = Native.me_meter_history_create(HistoryFrames);
    internal IntPtr Recorder { get; private set; } = Native.me_take_recorder_create(SampleRate * 6);

    /// <summary>Constant chain latency; set once the chain exists.</summary>
    public int LatencySamples { get; set; } = 1536;

    /// <summary>Fills <paramref name="buffer"/> with the newest records, oldest first, and returns how many.</summary>
    public int Latest(FrameMeters[] buffer, out ulong total) => (int)Native.me_meter_history_latest(History, buffer, (uint)buffer.Length, out total);

    public void ClearHistory() => Native.me_meter_history_clear(History);

    public TakeState TakeState => Native.me_take_recorder_state(Recorder);

    /// <summary>0...1 of the take recorded so far.</summary>
    public double TakeProgress
    {
        get
        {
            var length = Native.me_take_recorder_length(Recorder);
            return length == 0 ? 0 : (double)Native.me_take_recorder_progress(Recorder) / length;
        }
    }

    public void StartTake() => Native.me_take_recorder_start(Recorder, (uint)(TakeSeconds * SampleRate), (uint)LatencySamples);

    public void CancelTake() => Native.me_take_recorder_cancel(Recorder);

    /// <summary>Copies a finished take and returns the recorder to idle; null when there is none.</summary>
    public (float[] Original, float[] Processed)? CollectTake()
    {
        if (TakeState != TakeState.Done) return null;
        var n = (int)Native.me_take_recorder_length(Recorder);
        var original = new float[n];
        var processed = new float[n];
        Marshal.Copy(Native.me_take_recorder_original(Recorder), original, 0, n);
        Marshal.Copy(Native.me_take_recorder_processed(Recorder), processed, 0, n);
        CancelTake();
        return (original, processed);
    }

    /// <summary>Call only after the pipeline stopped.</summary>
    public void Dispose()
    {
        if (History == IntPtr.Zero) return;
        Native.me_meter_history_destroy(History);
        Native.me_take_recorder_destroy(Recorder);
        History = Recorder = IntPtr.Zero;
    }
}
