using System.Runtime.InteropServices;

namespace MicEnhancer.Audio;

/// <summary>Engine parameters (vc_params in engine/include/voice_chain.h).</summary>
[StructLayout(LayoutKind.Sequential)]
public struct ChainParams
{
    public float InputGainDb;
    public int DenoiseEnabled;
    public float DenoiseAttenDb;
    public int AgcEnabled;
    public float AgcTargetDbfs;
    public float AgcMaxGainDb;
    public float LimiterCeilingDbfs;
}

/// <summary>Levels of one 10 ms frame in dBFS, -120 for silence (vc_frame_meters).</summary>
[StructLayout(LayoutKind.Sequential)]
public struct FrameMeters
{
    public float RawPeak;
    public float RawRms;
    public float BoostedRms;
    public float DenoisedRms;
    public float OutPeak;
    public float OutRms;
    public float AgcGainDb;
    public int Speech;
}

public enum DeviceKind { Other = 0, BuiltIn = 1, Bluetooth = 2 }

public enum StreamState { Starting = 0, Running = 1, Failed = 2 }

public enum TakeState { Idle = 0, Armed = 1, Recording = 2, Done = 3 }

/// <summary>P/Invoke declarations for mic_enhancer_core.dll; must match windows/core/audio_core.h.</summary>
internal static class Native
{
    private const string Dll = "mic_enhancer_core.dll";
    private const int IdChars = 128, NameChars = 128, ModelChars = 256;

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    public struct Microphone
    {
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = IdChars)] public string Id;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = NameChars)] public string Name;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = ModelChars)] public string Model;
        public DeviceKind Kind;
    }

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    public struct Cable
    {
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = IdChars)] public string MicId;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = IdChars)] public string SinkId;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = IdChars)] public string ExtraId;
    }

    [UnmanagedFunctionPointer(CallingConvention.StdCall)]
    public delegate void ChangeCallback();

    // Voice chain
    [DllImport(Dll)] public static extern void vc_default_params(out ChainParams p);
    [DllImport(Dll)] public static extern IntPtr vc_create([MarshalAs(UnmanagedType.LPUTF8Str)] string modelPath, in ChainParams p);
    [DllImport(Dll)] public static extern void vc_set_params(IntPtr chain, in ChainParams p);
    [DllImport(Dll)] public static extern int vc_latency_samples(IntPtr chain);
    [DllImport(Dll)] public static extern void vc_destroy(IntPtr chain);

    // Meter history
    [DllImport(Dll)] public static extern IntPtr me_meter_history_create(uint capacity);
    [DllImport(Dll)] public static extern void me_meter_history_destroy(IntPtr history);
    [DllImport(Dll)] public static extern uint me_meter_history_latest(IntPtr history, [Out] FrameMeters[] dst, uint n, out ulong endCount);
    [DllImport(Dll)] public static extern void me_meter_history_clear(IntPtr history);

    // Mic test recorder
    [DllImport(Dll)] public static extern IntPtr me_take_recorder_create(uint capacity);
    [DllImport(Dll)] public static extern void me_take_recorder_destroy(IntPtr recorder);
    [DllImport(Dll)] public static extern void me_take_recorder_start(IntPtr recorder, uint length, uint processedDelay);
    [DllImport(Dll)] public static extern void me_take_recorder_cancel(IntPtr recorder);
    [DllImport(Dll)] public static extern TakeState me_take_recorder_state(IntPtr recorder);
    [DllImport(Dll)] public static extern uint me_take_recorder_length(IntPtr recorder);
    [DllImport(Dll)] public static extern uint me_take_recorder_progress(IntPtr recorder);
    [DllImport(Dll)] public static extern IntPtr me_take_recorder_original(IntPtr recorder);
    [DllImport(Dll)] public static extern IntPtr me_take_recorder_processed(IntPtr recorder);

    // Endpoints
    [DllImport(Dll)] public static extern int me_list_microphones([Out] Microphone[] list, int capacity);
    [DllImport(Dll)] public static extern int me_find_cable(out Cable cable);
    [DllImport(Dll)] public static extern int me_cable_installed();
    [DllImport(Dll, CharSet = CharSet.Unicode)] private static extern int me_default_endpoint(int flow, int role, [Out] char[] id, [Out] char[] name);
    [DllImport(Dll, CharSet = CharSet.Unicode)] public static extern int me_set_default_endpoint(string id, int role);
    [DllImport(Dll, CharSet = CharSet.Unicode)] public static extern int me_set_endpoint_visible(string id, int visible);
    [DllImport(Dll, CharSet = CharSet.Unicode)] public static extern int me_active_clients(string id, [Out] uint[] pids, int capacity, out int pidCount);

    // Change notifications
    [DllImport(Dll)] public static extern int me_watch_start(ChangeCallback callback);
    [DllImport(Dll)] public static extern void me_watch_stop();

    // Pipeline
    [DllImport(Dll, CharSet = CharSet.Unicode)] public static extern IntPtr me_pipeline_start(string micId, string sinkId, IntPtr chain, IntPtr history, IntPtr recorder);
    [DllImport(Dll, CharSet = CharSet.Unicode)] private static extern StreamState me_pipeline_status(IntPtr p, out int inputTicks, out int outputTicks, out int error, [Out] char[] step, int stepCapacity);
    [DllImport(Dll)] public static extern void me_pipeline_stop(IntPtr p);

    // Mic test playback
    [DllImport(Dll)] public static extern IntPtr me_take_player_start(float[] first, float[] second, int length, int start, int audible);
    [DllImport(Dll)] public static extern void me_take_player_select(IntPtr p, int audible);
    [DllImport(Dll)] public static extern int me_take_player_position(IntPtr p);
    [DllImport(Dll)] public static extern int me_take_player_finished(IntPtr p);
    [DllImport(Dll)] public static extern void me_take_player_stop(IntPtr p);

    public const int Render = 0, Capture = 1;
    public const int Console = 0, Multimedia = 1, Communications = 2;

    /// <summary>ID and name of a default endpoint, or null when there is none.</summary>
    public static (string Id, string Name)? DefaultEndpoint(int flow, int role)
    {
        var id = new char[IdChars];
        var name = new char[NameChars];
        return me_default_endpoint(flow, role, id, name) != 0 ? (Text(id), Text(name)) : null;
    }

    public static StreamState PipelineStatus(IntPtr p, out int inputTicks, out int outputTicks, out int error, out string step)
    {
        var text = new char[64];
        var state = me_pipeline_status(p, out inputTicks, out outputTicks, out error, text, text.Length);
        step = Text(text);
        return state;
    }

    private static string Text(char[] buffer)
    {
        var end = Array.IndexOf(buffer, '\0');
        return new string(buffer, 0, end < 0 ? buffer.Length : end);
    }
}
