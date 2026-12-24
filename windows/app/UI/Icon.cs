using System.Windows;
using System.Windows.Media;
using System.Windows.Media.Imaging;

namespace MicEnhancer.UI;

public enum IconKind
{
    Waveform, Mic, MicFilled, MicOff, Warning, ChevronRight, ChevronDown, ChevronUpDown,
    LevelBars, Gauge, CheckCircle, Check, Power, Play, Pause, Headphones,
}

/// <summary>Monochrome line icon, drawn as vectors on a 16 x 16 grid.</summary>
public sealed class Icon : FrameworkElement
{
    public static readonly DependencyProperty KindProperty = Register(nameof(Kind), typeof(IconKind), IconKind.Mic);
    public static readonly DependencyProperty BrushProperty = Register(nameof(Brush), typeof(Brush), null);
    /// <summary>Stroke width in units of the 16 x 16 grid.</summary>
    public static readonly DependencyProperty WeightProperty = Register(nameof(Weight), typeof(double), 1.3);

    public IconKind Kind { get => (IconKind)GetValue(KindProperty); set => SetValue(KindProperty, value); }
    public Brush? Brush { get => (Brush?)GetValue(BrushProperty); set => SetValue(BrushProperty, value); }
    public double Weight { get => (double)GetValue(WeightProperty); set => SetValue(WeightProperty, value); }

    private static DependencyProperty Register(string name, Type type, object? value) =>
        DependencyProperty.Register(name, type, typeof(Icon), new FrameworkPropertyMetadata(value, FrameworkPropertyMetadataOptions.AffectsRender));

    protected override void OnRender(DrawingContext dc)
    {
        if (Brush is null) return;
        var scale = Math.Min(ActualWidth, ActualHeight) / 16;
        dc.PushTransform(new MatrixTransform(scale, 0, 0, scale, (ActualWidth - 16 * scale) / 2, (ActualHeight - 16 * scale) / 2));
        Draw(dc, Kind, Brush, Weight);
        dc.Pop();
    }

    /// <summary>Renders an icon centred in a square bitmap, for the notification area.</summary>
    public static BitmapSource Render(IconKind kind, Brush brush, int pixels, double weight)
    {
        var visual = new DrawingVisual();
        using (var dc = visual.RenderOpen())
        {
            dc.PushTransform(new ScaleTransform(pixels / 16.0, pixels / 16.0));
            Draw(dc, kind, brush, weight);
            dc.Pop();
        }
        var bitmap = new RenderTargetBitmap(pixels, pixels, 96, 96, PixelFormats.Pbgra32);
        bitmap.Render(visual);
        return bitmap;
    }

    private static void Draw(DrawingContext dc, IconKind kind, Brush brush, double weight)
    {
        var pen = new Pen(brush, weight) { StartLineCap = PenLineCap.Round, EndLineCap = PenLineCap.Round, LineJoin = PenLineJoin.Round };
        void Line(double x1, double y1, double x2, double y2) => dc.DrawLine(pen, new Point(x1, y1), new Point(x2, y2));
        void Stroke(string path) => dc.DrawGeometry(null, pen, Geometry.Parse(path));
        void Fill(string path) => dc.DrawGeometry(brush, null, Geometry.Parse(path));

        switch (kind)
        {
            case IconKind.Waveform:
                double[] heights = [3.4, 7.4, 12.6, 7.4, 10, 4.4];
                for (var i = 0; i < heights.Length; i++) Line(1.75 + i * 2.5, 8 - heights[i] / 2, 1.75 + i * 2.5, 8 + heights[i] / 2);
                break;
            case IconKind.Mic:
            case IconKind.MicFilled:
            case IconKind.MicOff:
                dc.DrawRoundedRectangle(kind == IconKind.MicFilled ? brush : null, pen, new Rect(5.75, 1, 4.5, 8.6), 2.25, 2.25);
                Stroke("M3.4,7.4 V7.7 A4.6,4.6 0 0 0 12.6,7.7 V7.4");
                Line(8, 12.4, 8, 14.8);
                Line(5.6, 14.8, 10.4, 14.8);
                if (kind == IconKind.MicOff) Line(2, 1.6, 14, 14.4);
                break;
            case IconKind.Warning:
                Stroke("M8,1.8 L14.8,13.8 H1.2 Z");
                Line(8, 6.2, 8, 9.6);
                dc.DrawEllipse(brush, null, new Point(8, 11.8), 0.85, 0.85);
                break;
            case IconKind.ChevronRight: Stroke("M5.5,2.5 L11,8 L5.5,13.5"); break;
            case IconKind.ChevronDown: Stroke("M2.5,5.25 L8,10.75 L13.5,5.25"); break;
            case IconKind.ChevronUpDown: Stroke("M4,5.8 L8,1.8 L12,5.8 M4,10.2 L8,14.2 L12,10.2"); break;
            case IconKind.LevelBars:
                for (var i = 0; i < 4; i++) dc.DrawRoundedRectangle(brush, null, new Rect(0.6 + i * 4, 9.8 - i * 2.6, 2.8, 4 + i * 2.6), 1.2, 1.2);
                break;
            case IconKind.Gauge:
                dc.DrawEllipse(null, pen, new Point(8, 8), 6.8, 6.8);
                Line(5.1, 5.1, 8, 8);
                dc.DrawEllipse(brush, null, new Point(8, 8), 1.3, 1.3);
                break;
            case IconKind.CheckCircle:
                dc.DrawEllipse(null, pen, new Point(8, 8), 6.8, 6.8);
                Stroke("M5.2,8.3 L7.2,10.4 L10.9,5.6");
                break;
            case IconKind.Check: Stroke("M2.8,8.6 L6.4,12.4 L13.2,3.8"); break;
            case IconKind.Power:
                Stroke("M4.6,3.7 A6,6 0 1 0 11.4,3.7");
                Line(8, 1.4, 8, 7.4);
                break;
            case IconKind.Play: Fill("M3.6,2.6 C3.6,1.7 4.6,1.2 5.3,1.6 L13.6,6.9 C14.4,7.4 14.4,8.6 13.6,9.1 L5.3,14.4 C4.6,14.8 3.6,14.3 3.6,13.4 Z"); break;
            case IconKind.Pause:
                dc.DrawRoundedRectangle(brush, null, new Rect(3, 1.8, 3.6, 12.4), 1.1, 1.1);
                dc.DrawRoundedRectangle(brush, null, new Rect(9.4, 1.8, 3.6, 12.4), 1.1, 1.1);
                break;
            case IconKind.Headphones:
                Stroke("M1.9,10.4 V8.4 A6.1,6.1 0 0 1 14.1,8.4 V10.4");
                dc.DrawRoundedRectangle(brush, null, new Rect(1.2, 9.2, 3.2, 5.2), 1.3, 1.3);
                dc.DrawRoundedRectangle(brush, null, new Rect(11.6, 9.2, 3.2, 5.2), 1.3, 1.3);
                break;
        }
    }
}
