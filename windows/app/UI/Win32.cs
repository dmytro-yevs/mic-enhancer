using System.Runtime.InteropServices;
using System.Windows;
using System.Windows.Interop;
using System.Windows.Media;
using System.Windows.Media.Imaging;

namespace MicEnhancer.UI;

/// <summary>User32 and GDI declarations used by the panel and the tray icon.</summary>
public static class Win32
{
    public const int ExStyle = -20, ToolWindow = 0x80;
    public const uint NoZOrder = 0x4, NoActivate = 0x10;

    [StructLayout(LayoutKind.Sequential)]
    public struct Rect { public int Left, Top, Right, Bottom; }

    [StructLayout(LayoutKind.Sequential)]
    public struct Point { public int X, Y; }

    [StructLayout(LayoutKind.Sequential)]
    private struct MonitorInfo { public int Size; public Rect Monitor, Work; public uint Flags; }

    public readonly record struct Screen(Rect Bounds, Rect Work, double Scale);

    /// <summary>Bounds and work area in pixels and scale factor of the monitor that shows <paramref name="rect"/>.</summary>
    public static Screen MonitorAt(Rect rect)
    {
        const uint nearest = 2;
        var monitor = MonitorFromRect(ref rect, nearest);
        var info = new MonitorInfo { Size = Marshal.SizeOf<MonitorInfo>() };
        GetMonitorInfo(monitor, ref info);
        return new Screen(info.Monitor, info.Work, GetDpiForMonitor(monitor, 0, out var dpi, out _) == 0 ? dpi / 96.0 : 1);
    }

    [DllImport("user32.dll")] public static extern int GetWindowLong(IntPtr window, int index);
    [DllImport("user32.dll")] public static extern int SetWindowLong(IntPtr window, int index, int value);
    [DllImport("user32.dll")] public static extern bool SetWindowPos(IntPtr window, IntPtr after, int x, int y, int width, int height, uint flags);
    [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr window);
    public const int AnyProcess = -1;
    [DllImport("user32.dll")] public static extern bool AllowSetForegroundWindow(int process);
    [DllImport("user32.dll")] public static extern short GetAsyncKeyState(int key);
    [DllImport("user32.dll")] public static extern bool GetCursorPos(out Point point);
    [DllImport("user32.dll")] private static extern IntPtr MonitorFromRect(ref Rect rect, uint flags);
    [DllImport("user32.dll", EntryPoint = "GetMonitorInfoW")] private static extern bool GetMonitorInfo(IntPtr monitor, ref MonitorInfo info);
    [DllImport("shcore.dll")] private static extern int GetDpiForMonitor(IntPtr monitor, int type, out uint x, out uint y);

    [DllImport("user32.dll")] public static extern IntPtr GetDC(IntPtr window);
    [DllImport("user32.dll")] public static extern int ReleaseDC(IntPtr window, IntPtr dc);
    [DllImport("gdi32.dll")] public static extern IntPtr CreateCompatibleDC(IntPtr dc);
    [DllImport("gdi32.dll")] public static extern IntPtr CreateCompatibleBitmap(IntPtr dc, int width, int height);
    [DllImport("gdi32.dll")] public static extern IntPtr SelectObject(IntPtr dc, IntPtr item);
    [DllImport("gdi32.dll")] public static extern bool DeleteObject(IntPtr item);
    [DllImport("gdi32.dll")] public static extern bool DeleteDC(IntPtr dc);
    [DllImport("gdi32.dll")] public static extern int SetStretchBltMode(IntPtr dc, int mode);
    [DllImport("gdi32.dll")] public static extern bool StretchBlt(IntPtr to, int x, int y, int width, int height, IntPtr from, int fromX, int fromY, int fromWidth, int fromHeight, uint operation);
}

/// <summary>
/// The blurred desktop behind the panel, like the macOS panel material. Windows can blur behind a
/// window only with its own 8 px corners, so this takes one tiny, heavily blurred copy of the area
/// when the panel opens. It stays in memory while the panel shows it.
/// </summary>
internal static class Backdrop
{
    private const int Reduction = 24;

    public static Brush Capture(Int32Rect area)
    {
        int width = Math.Max(2, area.Width / Reduction), height = Math.Max(2, area.Height / Reduction);
        var screen = Win32.GetDC(IntPtr.Zero);
        var memory = Win32.CreateCompatibleDC(screen);
        var bitmap = Win32.CreateCompatibleBitmap(screen, width, height);
        var previous = Win32.SelectObject(memory, bitmap);
        try
        {
            const int halftone = 4;
            const uint copy = 0x00CC0020;
            Win32.SetStretchBltMode(memory, halftone); // averages the pixels it merges
            if (!Win32.StretchBlt(memory, 0, 0, width, height, screen, area.X, area.Y, area.Width, area.Height, copy)) return Brushes.Gray;
            Win32.SelectObject(memory, previous);
            var source = new FormatConvertedBitmap(
                Imaging.CreateBitmapSourceFromHBitmap(bitmap, IntPtr.Zero, Int32Rect.Empty, BitmapSizeOptions.FromEmptyOptions()), PixelFormats.Bgr32, null, 0);
            var pixels = new byte[width * height * 4];
            source.CopyPixels(pixels, width * 4, 0);
            for (var pass = 0; pass < 3; pass++)
            {
                pixels = Blur(pixels, width, height, 4, width * 4);
                pixels = Blur(pixels, height, width, width * 4, 4);
            }
            var brush = new ImageBrush(BitmapSource.Create(width, height, 96, 96, PixelFormats.Bgr32, null, pixels, width * 4)) { Stretch = Stretch.Fill };
            RenderOptions.SetBitmapScalingMode(brush, BitmapScalingMode.HighQuality);
            brush.Freeze();
            return brush;
        }
        finally
        {
            Win32.SelectObject(memory, previous);
            Win32.DeleteObject(bitmap);
            Win32.DeleteDC(memory);
            Win32.ReleaseDC(IntPtr.Zero, screen);
        }
    }

    /// <summary>Box blur over 5 pixels along lines of <paramref name="length"/> pixels.</summary>
    private static byte[] Blur(byte[] source, int length, int lines, int step, int lineStep)
    {
        var result = new byte[source.Length];
        for (var line = 0; line < lines; line++)
            for (var i = 0; i < length; i++)
                for (var channel = 0; channel < 3; channel++)
                {
                    var sum = 0;
                    for (var k = -2; k <= 2; k++) sum += source[line * lineStep + Math.Clamp(i + k, 0, length - 1) * step + channel];
                    result[line * lineStep + i * step + channel] = (byte)(sum / 5);
                }
        return result;
    }
}
