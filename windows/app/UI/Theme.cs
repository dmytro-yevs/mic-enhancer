using System.Windows;
using System.Windows.Media;
using Microsoft.Win32;

namespace MicEnhancer.UI;

/// <summary>
/// Colors of the panel, the same values as Palette in the macOS app. The brushes are application
/// resources (use DynamicResource in XAML) and follow the Windows light or dark app theme.
/// </summary>
public static class Theme
{
    /// <summary>The colors were replaced; elements that draw themselves must redraw.</summary>
    public static event Action? Changed;

    public static bool IsDark { get; private set; } = true;
    /// <summary>The taskbar has its own light or dark setting.</summary>
    public static bool IsTaskbarDark => ReadLightFlag("SystemUsesLightTheme") == 0;

    public static Brush Accent { get; private set; } = null!;
    public static Brush AccentSoft { get; private set; } = null!;
    public static Brush Red { get; private set; } = null!;
    public static Brush RedSoft { get; private set; } = null!;
    public static Brush Orange { get; private set; } = null!;
    public static Brush Primary { get; private set; } = null!;
    public static Brush Secondary { get; private set; } = null!;
    public static Brush Tertiary { get; private set; } = null!;
    public static Brush Card { get; private set; } = null!;
    public static Brush CardLine { get; private set; } = null!;
    public static Brush Fill { get; private set; } = null!;
    public static Brush Fill2 { get; private set; } = null!;
    public static Brush Hover { get; private set; } = null!;
    public static Brush Track { get; private set; } = null!;
    public static Brush Thumb { get; private set; } = null!;
    public static Brush SliderFill { get; private set; } = null!;
    public static Brush SliderIcon { get; private set; } = null!;
    public static Brush Hair { get; private set; } = null!;
    /// <summary>Signal before noise removal in the waveforms.</summary>
    public static Brush Before { get; private set; } = null!;
    /// <summary>Noise the denoiser removed.</summary>
    public static Brush Removed { get; private set; } = null!;
    /// <summary>Tint over the blurred desktop behind the panel.</summary>
    public static Brush PanelTint { get; private set; } = null!;
    public static Brush PanelLine { get; private set; } = null!;
    public static Brush Menu { get; private set; } = null!;
    public static Color AccentColor { get; private set; }

    /// <summary>Reads the Windows theme and publishes the brushes.</summary>
    public static void Apply()
    {
        IsDark = ReadLightFlag("AppsUseLightTheme") == 0;
        AccentColor = IsDark ? Rgb(0x0A, 0x7A, 0xFF) : Rgb(0x00, 0x7A, 0xFF);
        var red = IsDark ? Rgb(0xFF, 0x2A, 0x36) : Rgb(0xFF, 0x3B, 0x30);

        Accent = Solid(AccentColor);
        AccentSoft = Solid(AccentColor, IsDark ? 0.24 : 0.2);
        Red = Solid(red);
        RedSoft = Solid(red, 0.17);
        Orange = Solid(IsDark ? Rgb(0xFF, 0x9F, 0x0A) : Rgb(0xF0, 0x85, 0x00));
        Primary = Pick(White(0.92), Black(0.85));
        Secondary = Pick(White(0.8), Black(0.6));
        Tertiary = Pick(White(0.28), Black(0.32));
        Card = Pick(White(0.065), White(0.78));
        CardLine = Pick(White(0.07), Black(0.045));
        Fill = Pick(White(0.08), Black(0.05));
        Fill2 = Pick(White(0.15), Black(0.085));
        Hover = Pick(White(0.07), Black(0.045));
        Track = Pick(White(0.1), Black(0.07));
        Thumb = Pick(White(0.24), White(1));
        SliderFill = Pick(White(0.9), White(1));
        SliderIcon = Solid(Colors.Black, 0.5);
        Hair = Pick(White(0.09), Black(0.08));
        Before = Pick(Solid(Rgb(235, 235, 245), 0.26), Solid(Rgb(60, 60, 67), 0.2));
        Removed = Solid(IsDark ? Rgb(0xFF, 0x6B, 0x81) : Rgb(0xF0, 0x47, 0x6A));
        PanelTint = Pick(Solid(Rgb(38, 38, 40), 0.78), Solid(Rgb(240, 240, 242), 0.82));
        PanelLine = Pick(White(0.13), Black(0.16));
        Menu = Pick(Solid(Rgb(50, 50, 52)), Solid(Rgb(246, 246, 247)));

        var resources = Application.Current.Resources;
        foreach (var property in typeof(Theme).GetProperties().Where(p => p.PropertyType == typeof(Brush)))
            resources[property.Name + "Brush"] = property.GetValue(null);
        Changed?.Invoke();
    }

    public static Brush WithOpacity(Brush brush, double opacity)
    {
        var copy = brush.Clone();
        copy.Opacity *= opacity;
        copy.Freeze();
        return copy;
    }

    public static Color WithAlpha(Color color, double alpha) => Color.FromArgb((byte)Math.Round(alpha * 255), color.R, color.G, color.B);

    private static Brush Pick(Brush dark, Brush light) => IsDark ? dark : light;
    private static Brush White(double alpha) => Solid(Colors.White, alpha);
    private static Brush Black(double alpha) => Solid(Colors.Black, alpha);
    private static Color Rgb(byte r, byte g, byte b) => Color.FromRgb(r, g, b);

    private static Brush Solid(Color color, double alpha = 1)
    {
        var brush = new SolidColorBrush(WithAlpha(color, alpha));
        brush.Freeze();
        return brush;
    }

    private static int ReadLightFlag(string name)
    {
        using var key = Registry.CurrentUser.OpenSubKey(@"Software\Microsoft\Windows\CurrentVersion\Themes\Personalize");
        return key?.GetValue(name) is int value ? value : 1;
    }
}
