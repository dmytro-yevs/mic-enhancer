using System.Windows;
using System.Windows.Controls.Primitives;
using System.Windows.Media;
using System.Windows.Media.Animation;

namespace MicEnhancer.UI;

/// <summary>Attached look of buttons: how far a press shrinks them and the corner radius of the hover fill.</summary>
public static class Press
{
    public static readonly DependencyProperty ScaleProperty = DependencyProperty.RegisterAttached("Scale", typeof(double), typeof(Press),
        new PropertyMetadata(1.0, OnScaleChanged));
    public static readonly DependencyProperty RadiusProperty = DependencyProperty.RegisterAttached("Radius", typeof(CornerRadius), typeof(Press),
        new PropertyMetadata(default(CornerRadius)));

    public static double GetScale(DependencyObject d) => (double)d.GetValue(ScaleProperty);
    public static void SetScale(DependencyObject d, double value) => d.SetValue(ScaleProperty, value);
    public static CornerRadius GetRadius(DependencyObject d) => (CornerRadius)d.GetValue(RadiusProperty);
    public static void SetRadius(DependencyObject d, CornerRadius value) => d.SetValue(RadiusProperty, value);

    private static void OnScaleChanged(DependencyObject d, DependencyPropertyChangedEventArgs e)
    {
        if (d is not ButtonBase button || button.RenderTransform is ScaleTransform) return;
        var scale = new ScaleTransform(1, 1);
        button.RenderTransform = scale;
        button.RenderTransformOrigin = new Point(0.5, 0.5);
        System.ComponentModel.DependencyPropertyDescriptor.FromProperty(ButtonBase.IsPressedProperty, typeof(ButtonBase))
            .AddValueChanged(button, (_, _) =>
            {
                var animation = new DoubleAnimation(button.IsPressed ? GetScale(button) : 1, TimeSpan.FromSeconds(0.12)) { EasingFunction = new QuadraticEase() };
                scale.BeginAnimation(ScaleTransform.ScaleXProperty, animation);
                scale.BeginAnimation(ScaleTransform.ScaleYProperty, animation);
            });
    }
}
