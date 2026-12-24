using System.IO;
using System.Runtime.InteropServices;
using System.Windows.Interop;
using System.Windows.Media;
using System.Windows.Media.Imaging;

namespace MicEnhancer.UI;

/// <summary>Icon in the notification area. A click, a right click or Enter raises <see cref="Clicked"/>.</summary>
public sealed class TrayIcon : IDisposable
{
    private const int CallbackMessage = 0x8001; // WM_APP + 1
    private const int Select = 0x400, KeySelect = 0x401, ContextMenu = 0x7B; // NIN_SELECT, NIN_KEYSELECT, WM_CONTEXTMENU
    private const uint Add = 0, Modify = 1, Delete = 2, SetVersion = 4;
    private const uint HasMessage = 0x1, HasIcon = 0x2, HasTip = 0x4, ShowTip = 0x80;

    private readonly HwndSource _window;
    private readonly int _taskbarCreated = RegisterWindowMessage("TaskbarCreated");
    private IntPtr _icon;
    private string _tip = "Mic Enhancer";
    private (IconKind Kind, bool Dark, int Size)? _shown;
    private IconKind _kind = IconKind.Mic;
    private long _lastKeySelect;

    public TrayIcon()
    {
        // A hidden top-level window: a message-only one would miss the TaskbarCreated broadcast.
        _window = new HwndSource(new HwndSourceParameters("Mic Enhancer tray") { WindowStyle = unchecked((int)0x80000000), Width = 0, Height = 0 });
        _window.AddHook(OnMessage);
        RenderIcon();
        AddToTaskbar();
    }

    public event Action? Clicked;

    /// <summary>A mouse button is down on the icon.</summary>
    public bool IsPressed
    {
        get
        {
            const int left = 1, right = 2;
            if (Win32.GetAsyncKeyState(left) >= 0 && Win32.GetAsyncKeyState(right) >= 0) return false;
            Win32.GetCursorPos(out var p);
            var icon = Bounds();
            return p.X >= icon.Left && p.X < icon.Right && p.Y >= icon.Top && p.Y < icon.Bottom;
        }
    }

    public void Update(IconKind kind, string tip)
    {
        _kind = kind;
        _tip = tip;
        RenderIcon();
        var data = Data(HasIcon | HasTip | ShowTip);
        Shell_NotifyIcon(Modify, ref data);
    }

    /// <summary>Screen rectangle of the icon in pixels, or of the mouse pointer when Windows does not tell.</summary>
    public Win32.Rect Bounds()
    {
        var id = new Identifier { Size = Marshal.SizeOf<Identifier>(), Window = _window.Handle, Id = 1 };
        if (Shell_NotifyIconGetRect(ref id, out var rect) == 0 && rect.Right > rect.Left) return rect;
        Win32.GetCursorPos(out var p);
        return new Win32.Rect { Left = p.X, Top = p.Y, Right = p.X + 1, Bottom = p.Y + 1 };
    }

    public void Dispose()
    {
        var data = Data(0);
        Shell_NotifyIcon(Delete, ref data);
        _window.Dispose();
        if (_icon != IntPtr.Zero) DestroyIcon(_icon);
        _icon = IntPtr.Zero;
    }

    private void AddToTaskbar()
    {
        var data = Data(HasMessage | HasIcon | HasTip | ShowTip);
        if (!Shell_NotifyIcon(Add, ref data)) Log.Write("The tray icon could not be added");
        data.Version = 4; // NOTIFYICON_VERSION_4
        Shell_NotifyIcon(SetVersion, ref data);
    }

    private IntPtr OnMessage(IntPtr window, int message, IntPtr wParam, IntPtr lParam, ref bool handled)
    {
        if (message == CallbackMessage)
        {
            var notification = lParam.ToInt64() & 0xFFFF;
            // Windows reports Enter twice.
            var repeated = notification == KeySelect && Environment.TickCount64 - _lastKeySelect < 200;
            if (notification == KeySelect) _lastKeySelect = Environment.TickCount64;
            if (notification is Select or KeySelect or ContextMenu && !repeated) Clicked?.Invoke();
            handled = true;
        }
        else if (message == _taskbarCreated) AddToTaskbar(); // Explorer restarted
        return IntPtr.Zero;
    }

    /// <summary>Draws the icon in the taskbar's text color at the system's small icon size.</summary>
    private void RenderIcon()
    {
        const int smallIconWidth = 49; // SM_CXSMICON
        var look = (_kind, Theme.IsTaskbarDark, Math.Max(16, GetSystemMetricsForDpi(smallIconWidth, GetDpiForWindow(_window.Handle))));
        if (look == _shown) return;
        _shown = look;
        var encoder = new PngBitmapEncoder { Frames = { BitmapFrame.Create(Icon.Render(look._kind, look.IsTaskbarDark ? Brushes.White : Brushes.Black, look.Item3, 1.35)) } };
        using var stream = new MemoryStream();
        encoder.Save(stream);
        var png = stream.ToArray();
        var icon = CreateIconFromResourceEx(png, png.Length, true, 0x00030000, look.Item3, look.Item3, 0);
        if (icon == IntPtr.Zero) return;
        if (_icon != IntPtr.Zero) DestroyIcon(_icon);
        _icon = icon;
    }

    private NotifyIconData Data(uint flags) => new()
    {
        Size = Marshal.SizeOf<NotifyIconData>(), Window = _window.Handle, Id = 1, Flags = flags,
        Message = CallbackMessage, Icon = _icon, Tip = _tip.Length > 127 ? _tip[..127] : _tip, Info = "", InfoTitle = "",
    };

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    private struct NotifyIconData
    {
        public int Size;
        public IntPtr Window;
        public uint Id, Flags, Message;
        public IntPtr Icon;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 128)] public string Tip;
        public uint State, StateMask;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 256)] public string Info;
        public uint Version;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 64)] public string InfoTitle;
        public uint InfoFlags;
        public Guid Guid;
        public IntPtr BalloonIcon;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct Identifier { public int Size; public IntPtr Window; public uint Id; public Guid Guid; }

    [DllImport("shell32.dll", EntryPoint = "Shell_NotifyIconW", CharSet = CharSet.Unicode)] private static extern bool Shell_NotifyIcon(uint message, ref NotifyIconData data);
    [DllImport("shell32.dll")] private static extern int Shell_NotifyIconGetRect(ref Identifier id, out Win32.Rect rect);
    [DllImport("user32.dll", EntryPoint = "RegisterWindowMessageW", CharSet = CharSet.Unicode)] private static extern int RegisterWindowMessage(string name);
    [DllImport("user32.dll")] private static extern IntPtr CreateIconFromResourceEx(byte[] data, int size, bool icon, int version, int width, int height, uint flags);
    [DllImport("user32.dll")] private static extern bool DestroyIcon(IntPtr icon);
    [DllImport("user32.dll")] private static extern int GetSystemMetricsForDpi(int index, uint dpi);
    [DllImport("user32.dll")] private static extern uint GetDpiForWindow(IntPtr window);
}
