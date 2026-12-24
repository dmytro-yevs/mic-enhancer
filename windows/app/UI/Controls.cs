using System.Windows;
using System.Windows.Automation;
using System.Windows.Automation.Peers;
using System.Windows.Controls;
using System.Windows.Controls.Primitives;
using System.Windows.Input;
using System.Windows.Media;
using System.Windows.Media.Animation;
using MicEnhancer.Audio;

namespace MicEnhancer.UI;

/// <summary>Animates its height when the content changes size, so cards grow and shrink smoothly.</summary>
public sealed class SmoothHeight : Decorator
{
    private static readonly DependencyProperty HeightNowProperty = DependencyProperty.Register(nameof(HeightNow), typeof(double), typeof(SmoothHeight),
        new FrameworkPropertyMetadata(0.0, FrameworkPropertyMetadataOptions.AffectsMeasure));

    private double _target = double.NaN;

    public SmoothHeight() => ClipToBounds = true;

    private double HeightNow => (double)GetValue(HeightNowProperty);

    protected override Size MeasureOverride(Size available)
    {
        if (Child is null) return default;
        Child.Measure(new Size(available.Width, double.PositiveInfinity));
        var wanted = Child.DesiredSize.Height;
        if (wanted != _target)
        {
            // While hidden (and the first time) take the size at once.
            var animate = IsVisible && !double.IsNaN(_target) && SystemParameters.ClientAreaAnimation;
            var from = HeightNow;
            _target = wanted;
            if (animate)
                BeginAnimation(HeightNowProperty, new DoubleAnimation(from, wanted, TimeSpan.FromSeconds(0.22)) { EasingFunction = new CubicEase() });
            else
            {
                BeginAnimation(HeightNowProperty, null);
                SetValue(HeightNowProperty, wanted);
            }
        }
        return new Size(Child.DesiredSize.Width, HeightNow);
    }

    protected override Size ArrangeOverride(Size size)
    {
        Child?.Arrange(new Rect(0, 0, size.Width, Child.DesiredSize.Height));
        return size;
    }
}

/// <summary>0...+36 dB pill slider. A soft accent glow inside the track follows the live level after boost.</summary>
public sealed class BoostSlider : Slider
{
    private double _glow;

    public BoostSlider()
    {
        Template = null;
        Minimum = 0;
        Maximum = 36;
        SmallChange = 1;
        LargeChange = 6;
        Height = 24;
        Focusable = true;
        Loaded += (_, _) => Theme.Changed += InvalidateVisual;
        Unloaded += (_, _) => Theme.Changed -= InvalidateVisual;
    }

    /// <summary>Level of the glow, 0...1.</summary>
    public double Glow
    {
        get => _glow;
        set { if (value != _glow) { _glow = value; InvalidateVisual(); } }
    }

    protected override void OnValueChanged(double oldValue, double newValue)
    {
        base.OnValueChanged(oldValue, newValue);
        InvalidateVisual();
    }

    protected override void OnPreviewMouseLeftButtonDown(MouseButtonEventArgs e)
    {
        Focus();
        CaptureMouse();
        Follow(e);
        e.Handled = true;
    }

    protected override void OnMouseMove(MouseEventArgs e)
    {
        if (IsMouseCaptured) Follow(e);
    }

    protected override void OnPreviewMouseLeftButtonUp(MouseButtonEventArgs e)
    {
        if (IsMouseCaptured) ReleaseMouseCapture();
        e.Handled = true;
    }

    private void Follow(MouseEventArgs e)
    {
        var fraction = Math.Clamp((e.GetPosition(this).X - 12) / Math.Max(1, ActualWidth - 24), 0, 1);
        SetCurrentValue(ValueProperty, Math.Round(Minimum + fraction * (Maximum - Minimum)));
    }

    protected override void OnRender(DrawingContext dc)
    {
        double w = ActualWidth, h = ActualHeight, r = h / 2;
        if (w < h) return;
        dc.PushClip(new RectangleGeometry(new Rect(0, 0, w, h), r, r));
        dc.DrawRectangle(Theme.Track, null, new Rect(0, 0, w, h));
        var filled = h + (w - h) * (Value - Minimum) / (Maximum - Minimum);
        dc.DrawRoundedRectangle(Theme.WithOpacity(Brushes.Black, 0.07), null, new Rect(0, 0.5, filled + 1, h + 0.5), r, r); // soft edge shadow
        dc.DrawRoundedRectangle(Theme.SliderFill, null, new Rect(0, 0, filled, h), r, r);
        if (_glow * w > 1)
            dc.DrawRoundedRectangle(new LinearGradientBrush(Theme.WithAlpha(Theme.AccentColor, 0.04), Theme.WithAlpha(Theme.AccentColor, 0.38), 0),
                null, new Rect(0, 0, _glow * w, h), r, r);
        dc.Pop();
        if (IsKeyboardFocused && InputManager.Current.MostRecentInputDevice is KeyboardDevice)
            dc.DrawRoundedRectangle(null, new Pen(Theme.Accent, 1.5), new Rect(0.75, 0.75, w - 1.5, h - 1.5), r, r);
    }

    protected override void OnIsKeyboardFocusedChanged(DependencyPropertyChangedEventArgs e)
    {
        base.OnIsKeyboardFocusedChanged(e);
        InvalidateVisual();
    }
}

/// <summary>Exposes the automation name of an element that has no automation peer of its own.</summary>
internal sealed class GroupPeer(FrameworkElement owner) : FrameworkElementAutomationPeer(owner)
{
    protected override AutomationControlType GetAutomationControlTypeCore() => AutomationControlType.Group;
    protected override string GetClassNameCore() => Owner.GetType().Name;
}

/// <summary>Light / Balanced / Strong / Max segmented control with a sliding thumb.</summary>
public sealed class StrengthPicker : Grid
{
    private readonly RadioButton[] _segments;
    private readonly TranslateTransform _offset = new();
    private readonly Border _thumb;
    private NoiseReductionLevel _selection;

    public StrengthPicker()
    {
        Height = 24;
        var track = new Border { CornerRadius = new CornerRadius(7) };
        track.SetResourceReference(Border.BackgroundProperty, "TrackBrush");
        Children.Add(track);

        _thumb = new Border
        {
            CornerRadius = new CornerRadius(5), Margin = new Thickness(2), HorizontalAlignment = HorizontalAlignment.Left, RenderTransform = _offset,
            Effect = new System.Windows.Media.Effects.DropShadowEffect { BlurRadius = 2, ShadowDepth = 1, Direction = 270, Opacity = 0.14 },
        };
        _thumb.SetResourceReference(Border.BackgroundProperty, "ThumbBrush");
        Children.Add(_thumb);

        var row = new UniformGrid { Rows = 1, Margin = new Thickness(2) };
        _segments = NoiseReductionLevels.All.Select(level =>
        {
            var button = new RadioButton { Content = level.ToString(), ToolTip = $"Removes up to {level.AttenuationDb():0} dB of noise" };
            button.SetResourceReference(StyleProperty, "SegmentButton");
            button.Checked += (_, _) => { if (level != _selection) SelectionChanged?.Invoke(level); };
            row.Children.Add(button);
            return button;
        }).ToArray();
        Children.Add(row);
        SizeChanged += (_, _) => MoveThumb(animate: false);
    }

    public event Action<NoiseReductionLevel>? SelectionChanged;

    protected override AutomationPeer OnCreateAutomationPeer() => new GroupPeer(this);

    public NoiseReductionLevel Selection
    {
        set
        {
            var moved = value != _selection;
            _selection = value;
            _segments[(int)value].IsChecked = true;
            if (moved) MoveThumb(animate: IsVisible && SystemParameters.ClientAreaAnimation);
        }
    }

    private void MoveThumb(bool animate)
    {
        var width = Math.Max(0, (ActualWidth - 4) / _segments.Length);
        _thumb.Width = width;
        var x = width * (int)_selection;
        if (animate) _offset.BeginAnimation(TranslateTransform.XProperty, new DoubleAnimation(x, TimeSpan.FromSeconds(0.22)) { EasingFunction = new CubicEase() });
        else
        {
            _offset.BeginAnimation(TranslateTransform.XProperty, null);
            _offset.X = x;
        }
    }
}

/// <summary>
/// Toggle that asks its owner to change the state instead of changing it itself. The request comes for
/// clicks, the keyboard and screen readers alike.
/// </summary>
public sealed class StateButton : ToggleButton
{
    public event EventHandler? ToggleRequested;

    protected override void OnToggle() => ToggleRequested?.Invoke(this, EventArgs.Empty);
}
