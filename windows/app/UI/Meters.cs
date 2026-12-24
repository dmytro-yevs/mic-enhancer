using System.Globalization;
using System.Windows;
using System.Windows.Media;
using MicEnhancer.Audio;

namespace MicEnhancer.UI;

/// <summary>Base of the elements that draw levels; redraws when the theme changes.</summary>
public abstract class MeterElement : FrameworkElement
{
    protected MeterElement()
    {
        Loaded += (_, _) => Theme.Changed += InvalidateVisual;
        Unloaded += (_, _) => Theme.Changed -= InvalidateVisual;
    }

    protected override System.Windows.Automation.Peers.AutomationPeer OnCreateAutomationPeer() => new GroupPeer(this);

    /// <summary>Level-to-height curve of all waveforms: dB to 0...1, expanded so quiet noise stays visible.</summary>
    public static double Level(float db) => Math.Pow(Math.Clamp((db + 66) / 66, 0, 1), 1.6);

    protected static void Bar(StreamGeometryContext g, double centerX, double middle, double half, double width)
    {
        var r = Math.Min(width / 2, half);
        var (left, right, corner) = (centerX - width / 2, centerX + width / 2, new Size(width / 2, r));
        g.BeginFigure(new Point(left, middle - half + r), true, true);
        g.ArcTo(new Point(right, middle - half + r), corner, 0, false, SweepDirection.Clockwise, false, false);
        g.LineTo(new Point(right, middle + half - r), false, false);
        g.ArcTo(new Point(left, middle + half - r), corner, 0, false, SweepDirection.Clockwise, false, false);
    }

    protected static void Box(StreamGeometryContext g, double x, double y, double width, double height)
    {
        g.BeginFigure(new Point(x, y), true, true);
        g.LineTo(new Point(x + width, y), false, false);
        g.LineTo(new Point(x + width, y + height), false, false);
        g.LineTo(new Point(x, y + height), false, false);
    }

    protected static float Max(ReadOnlySpan<float> levels)
    {
        var max = -120f;
        foreach (var level in levels) max = Math.Max(max, level);
        return max;
    }
}

/// <summary>Scrolling strip of the last 4 s: grey = before noise removal, blue = after, pink = removed.</summary>
public sealed class LiveWaveform : MeterElement
{
    private const int Bars = 100, FramesPerBar = 4;
    private FrameMeters[] _records = [];
    private int _count;
    private ulong _total;

    public LiveWaveform()
    {
        // Fades out the oldest part on the left.
        SizeChanged += (_, _) => OpacityMask = new LinearGradientBrush(Colors.Transparent, Colors.Black, new Point(0, 0), new Point(28, 0))
            { MappingMode = BrushMappingMode.Absolute };
    }

    /// <summary>Shows the newest <paramref name="count"/> records; the element keeps no copy.</summary>
    public void Show(FrameMeters[] records, int count, ulong total)
    {
        (_records, _count, _total) = (records, count, total);
        InvalidateVisual();
    }

    protected override void OnRender(DrawingContext dc)
    {
        double w = ActualWidth, h = ActualHeight, mid = h / 2, half = h / 2 - 1, pitch = w / Bars;
        if (w <= 0) return;
        var first = (long)_total - _count; // frame number of _records[0]
        var fraction = _total % FramesPerBar / (double)FramesPerBar;
        var newest = (long)(_total / FramesPerBar) - 1;

        const int n = Bars + 2;
        Span<double> xs = stackalloc double[n], before = stackalloc double[n], after = stackalloc double[n];
        Span<bool> removed = stackalloc bool[n];
        for (var i = 0; i < n; i++)
        {
            var bar = newest - i;
            float maxBefore = -120, maxAfter = -120;
            for (var f = 0; bar >= 0 && f < FramesPerBar; f++)
            {
                var index = bar * FramesPerBar + f - first;
                if (index < 0 || index >= _count) continue;
                maxBefore = Math.Max(maxBefore, _records[index].BoostedRms);
                maxAfter = Math.Max(maxAfter, _records[index].DenoisedRms);
            }
            xs[i] = w - (i + 0.5 + fraction) * pitch;
            before[i] = Level(maxBefore) * half;
            after[i] = Level(maxAfter) * half;
            removed[i] = maxBefore - maxAfter > 6 && before[i] - after[i] > 0.8;
        }

        dc.PushClip(new RectangleGeometry(new Rect(0, 0, w, h)));
        dc.DrawRectangle(Theme.Hair, null, new Rect(0, mid - 0.25, w, 0.5));

        // Before: soft grey envelope.
        var envelope = new StreamGeometry();
        using (var g = envelope.Open())
        {
            g.BeginFigure(new Point(xs[0] + pitch / 2, mid - before[0]), true, true);
            for (var i = 0; i < n; i++) g.LineTo(new Point(xs[i], mid - before[i]), false, false);
            for (var i = n - 1; i >= 0; i--) g.LineTo(new Point(xs[i], mid + before[i]), false, false);
            g.LineTo(new Point(xs[0] + pitch / 2, mid + before[0]), false, false);
        }
        dc.DrawGeometry(Theme.Before, null, envelope);

        // Removed: the part of the grey that noise removal took away.
        var cut = new StreamGeometry { FillRule = FillRule.Nonzero };
        using (var g = cut.Open())
            for (var i = 0; i < n; i++)
            {
                if (!removed[i]) continue;
                Box(g, xs[i] - pitch / 2, mid - before[i], pitch + 0.3, before[i] - after[i]);
                Box(g, xs[i] - pitch / 2, mid + after[i], pitch + 0.3, before[i] - after[i]);
            }
        dc.DrawGeometry(Theme.WithOpacity(Theme.Removed, 0.38), null, cut);

        // After: accent bars.
        var bars = new StreamGeometry { FillRule = FillRule.Nonzero };
        using (var g = bars.Open())
            for (var i = 0; i < n; i++) Bar(g, xs[i], mid, Math.Max(0.6, after[i]), Math.Max(1.4, pitch * 0.55));
        dc.DrawGeometry(Theme.Accent, null, bars);
        dc.Pop();
    }
}

/// <summary>Raw microphone levels recorded so far, filling from the left, with a play head.</summary>
public sealed class RecordingStrip : MeterElement
{
    private const int Bars = 100, FramesPerBar = 5;
    private FrameMeters[] _records = [];
    private int _count;
    private double _progress;

    public void Show(FrameMeters[] records, int count, double progress)
    {
        (_records, _count, _progress) = (records, count, progress);
        InvalidateVisual();
    }

    protected override void OnRender(DrawingContext dc)
    {
        double w = ActualWidth, mid = ActualHeight / 2, half = mid - 1, pitch = w / Bars, width = Math.Max(1.1, pitch * 0.58);
        var path = new StreamGeometry { FillRule = FillRule.Nonzero };
        using (var g = path.Open())
            for (var i = 0; i < Bars && i * FramesPerBar < _count; i++)
            {
                var level = -120f;
                for (var f = i * FramesPerBar; f < Math.Min(_count, (i + 1) * FramesPerBar); f++) level = Math.Max(level, _records[f].RawRms);
                Bar(g, i * pitch + pitch / 2, mid, Math.Max(0.5, Level(level) * half), width);
            }
        dc.DrawGeometry(Theme.Tertiary, null, path);
        dc.DrawRectangle(Theme.Secondary, null, new Rect(Math.Max(0, Math.Round(_progress * w) - 0.5), 1, 1, ActualHeight - 2));
    }
}

/// <summary>Envelope of a take: the part not yet played is faded while this take plays.</summary>
public sealed class TakeStrip : MeterElement
{
    private const int Bars = 100;
    private float[] _levels = [];
    private bool _enhanced, _dimmed;
    private double? _progress;

    /// <param name="progress">Playback position while this take is audible, else null.</param>
    /// <param name="dimmed">The other take is audible.</param>
    public void Show(float[] levels, bool enhanced, double? progress, bool dimmed)
    {
        (_levels, _enhanced, _progress, _dimmed) = (levels, enhanced, progress, dimmed);
        InvalidateVisual();
    }

    protected override void OnRender(DrawingContext dc)
    {
        double w = ActualWidth, mid = ActualHeight / 2, half = mid - 1, pitch = w / Bars, width = Math.Max(1.1, pitch * 0.58);
        var perBar = Math.Max(1, _levels.Length / Bars);
        var played = new StreamGeometry { FillRule = FillRule.Nonzero };
        var rest = new StreamGeometry { FillRule = FillRule.Nonzero };
        using (var p = played.Open())
        using (var r = rest.Open())
            for (var i = 0; i < Bars && i * perBar < _levels.Length; i++)
            {
                var level = Max(_levels.AsSpan(i * perBar, Math.Min(perBar, _levels.Length - i * perBar)));
                Bar(_progress is { } at && (double)i / Bars > at ? r : p, i * pitch + pitch / 2, mid, Math.Max(0.5, Level(level) * half), width);
            }
        var color = _enhanced ? Theme.Accent : Theme.Secondary;
        var faded = Theme.WithOpacity(color, 0.4);
        dc.DrawGeometry(_dimmed ? faded : color, null, played);
        dc.DrawGeometry(faded, null, rest);
        if (_progress is { } position) dc.DrawRectangle(Theme.Primary, null, new Rect(Math.Max(0, Math.Round(position * w) - 0.5), 1, 1, ActualHeight - 2));
    }
}

/// <summary>Shared dB scale (-80...0) for both takes: a span from the noise floor (ring) to the voice level (dot).</summary>
public sealed class LevelMap : MeterElement
{
    private const double LabelColumn = 100; // row titles, then the scale
    private TakeResult? _result;
    private Take? _playing;
    private double _position;

    public void Show(TakeResult? result, Take? playing, double position)
    {
        if (result != _result && result is not null)
            System.Windows.Automation.AutomationProperties.SetName(this,
                $"Voice {Format.Signed(result.Enhanced.VoiceDb - result.Original.VoiceDb)} dB, noise {result.Original.NoiseDb - result.Enhanced.NoiseDb:0} dB quieter");
        (_result, _playing, _position) = (result, playing, position);
        InvalidateVisual();
    }

    protected override Size MeasureOverride(Size available) => new(0, 61);

    private static double Fraction(float db) => Math.Clamp((db + 80) / 80, 0, 1);
    private static string Label(float db) => db < -80 ? "<\u221280" : Format.Signed(db);

    protected override void OnRender(DrawingContext dc)
    {
        if (_result is not { } result) return;
        var w = Math.Max(1, ActualWidth - LabelColumn);
        double X(float db) => LabelColumn + Fraction(db) * w;

        DrawLegend(dc);
        foreach (var (title, y, take) in new[] { ("Original", 12.0, Take.Original), ("Enhanced", 34.0, Take.Enhanced) })
        {
            dc.PushOpacity(_playing is { } playing && playing != take ? 0.4 : 1);
            var text = Text(title, 10.5);
            dc.DrawText(text, new Point(92 - text.Width, y + (14 - text.Height) / 2));
            dc.Pop();
        }

        DrawValues(dc, result.Original, 0, w);
        DrawValues(dc, result.Enhanced, 49, w);

        dc.PushTransform(new TranslateTransform(0, 12));
        // Dashed links between the two lanes' markers.
        var dashed = new Pen(Theme.Tertiary, 1) { DashStyle = new DashStyle([2, 2.5], 0) };
        dc.DrawLine(dashed, new Point(X(result.Original.NoiseDb), 7), new Point(X(result.Enhanced.NoiseDb), 29));
        dc.DrawLine(dashed, new Point(X(result.Original.VoiceDb), 7), new Point(X(result.Enhanced.VoiceDb), 29));
        DrawLane(dc, result.Original, 0, Take.Original, X, w);
        DrawLane(dc, result.Enhanced, 22, Take.Enhanced, X, w);
        dc.Pop();
    }

    private void DrawLegend(DrawingContext dc)
    {
        FormattedText voice = Text("Voice", 10), noise = Text("Noise", 10);
        var x = 92 - voice.Width;
        dc.DrawText(voice, new Point(x, 6 - voice.Height / 2));
        dc.DrawEllipse(Theme.Tertiary, null, new Point(x - 6.5, 6), 3.5, 3.5);
        x -= 18 + noise.Width;
        dc.DrawText(noise, new Point(x, 6 - noise.Height / 2));
        dc.DrawEllipse(null, new Pen(Theme.Tertiary, 1.25), new Point(x - 6.5, 6), 2.9, 2.9);
    }

    private void DrawValues(DrawingContext dc, TakeLevels levels, double y, double w)
    {
        foreach (var db in new[] { levels.NoiseDb, levels.VoiceDb })
        {
            var text = Text(Label(db), 10);
            var center = LabelColumn + Math.Clamp(Fraction(db) * w, 10, Math.Max(10, w - 10));
            dc.DrawText(text, new Point(center - text.Width / 2, y + 6 - text.Height / 2));
        }
    }

    private void DrawLane(DrawingContext dc, TakeLevels levels, double top, Take take, Func<float, double> x, double w)
    {
        var enhanced = take == Take.Enhanced;
        dc.PushOpacity(_playing is { } other && other != take ? 0.4 : 1);
        dc.DrawRectangle(Theme.Hair, null, new Rect(LabelColumn, top + 6.75, w, 0.5));
        double a = x(levels.NoiseDb), b = x(levels.VoiceDb);
        var span = new Rect(Math.Min(a, b), top + 5, Math.Abs(b - a), 4);
        Brush fill = enhanced ? new LinearGradientBrush(Theme.WithAlpha(Theme.AccentColor, 0.15), Theme.AccentColor, 0) : Theme.Before;
        dc.DrawRoundedRectangle(fill, null, span, 2, 2);
        dc.DrawEllipse(null, new Pen(enhanced ? Theme.Accent : Theme.Tertiary, 1.5), new Point(a, top + 7), 3.75, 3.75);
        dc.DrawEllipse(enhanced ? Theme.Accent : Theme.WithOpacity(Theme.Secondary, 0.8), null, new Point(b, top + 7), 4.5, 4.5);
        if (_playing == take && levels.Frames.Length > 0) // live level while this take plays
        {
            var i = Math.Min(levels.Frames.Length - 1, (int)(_position * levels.Frames.Length));
            var from = Math.Max(0, i - 4);
            dc.DrawRoundedRectangle(Theme.WithOpacity(Theme.Primary, 0.92), null,
                new Rect(x(Max(levels.Frames.AsSpan(from, i - from + 1))) - 1, top, 2, 14), 1, 1);
        }
        dc.Pop();
    }

    private FormattedText Text(string text, double size) => new(text, CultureInfo.InvariantCulture, FlowDirection.LeftToRight,
        new Typeface((FontFamily)FindResource("AppFont"), FontStyles.Normal, FontWeights.Medium, FontStretches.Normal), size, Theme.Tertiary,
        VisualTreeHelper.GetDpi(this).PixelsPerDip);
}

/// <summary>Ring that fills while a take records; the seconds left are a text on top of it.</summary>
public sealed class CountdownRing : MeterElement
{
    private double _progress;

    public void Show(double progress)
    {
        _progress = progress;
        InvalidateVisual();
    }

    protected override void OnRender(DrawingContext dc)
    {
        var center = new Point(ActualWidth / 2, ActualHeight / 2);
        const double radius = 28;
        dc.DrawEllipse(null, new Pen(Theme.Track, 3), center, radius, radius);
        if (_progress <= 0) return;
        var pen = new Pen(Theme.Red, 3) { StartLineCap = PenLineCap.Round, EndLineCap = PenLineCap.Round };
        if (_progress >= 0.999)
        {
            dc.DrawEllipse(null, pen, center, radius, radius);
            return;
        }
        var angle = _progress * 2 * Math.PI;
        var arc = new StreamGeometry();
        using (var g = arc.Open())
        {
            g.BeginFigure(center + new Vector(0, -radius), false, false);
            g.ArcTo(center + new Vector(Math.Sin(angle) * radius, -Math.Cos(angle) * radius), new Size(radius, radius), 0,
                angle > Math.PI, SweepDirection.Clockwise, true, false);
        }
        dc.DrawGeometry(null, pen, arc);
    }
}

public static class Format
{
    /// <summary>"−24", "+6", "0" with a typographic minus.</summary>
    public static string Signed(float value)
    {
        var rounded = (int)MathF.Round(value, MidpointRounding.AwayFromZero);
        return rounded < 0 ? $"\u2212{-rounded}" : rounded > 0 ? $"+{rounded}" : "0";
    }

    /// <summary>Level in dB, or "–" for silence.</summary>
    public static string Level(float db) => db <= -119 ? "\u2013" : $"{Signed(db)} dB";
}
