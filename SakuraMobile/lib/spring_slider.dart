import 'dart:math' as math;

// Keep the Flutter SDK import for older stable toolchains.
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/physics.dart';
import 'package:flutter/services.dart';

/// A SwiftUI-inspired elastic capsule slider with spring expansion and edge rubber-banding.
class SpringPillSlider extends StatefulWidget {
  const SpringPillSlider({
    super.key,
    required this.value,
    required this.min,
    required this.max,
    required this.onChanged,
    this.step,
    this.anchor,
    this.enabled = true,
    this.semanticLabel,
    this.formatValue,
  });

  final double value;
  final double min;
  final double max;
  final ValueChanged<double> onChanged;
  final double? step;
  final double? anchor;
  final bool enabled;
  final String? semanticLabel;
  final String Function(double)? formatValue;

  @override
  State<SpringPillSlider> createState() => _SpringPillSliderState();
}

class _SpringPillSliderState extends State<SpringPillSlider>
    with TickerProviderStateMixin {
  static const _pressSpring = SpringDescription(
    mass: 1.0,
    stiffness: 420.0,
    damping: 26.0,
  );
  static const _stretchSpring = SpringDescription(
    mass: 1.0,
    stiffness: 360.0,
    damping: 22.0,
  );

  late final AnimationController _pressController;
  late final AnimationController _stretchController;

  bool _dragging = false;
  bool _edgeImpacted = false;
  double _dragWidth = 1.0;
  double _rawValue = 0.0;

  @override
  void initState() {
    super.initState();
    _pressController = AnimationController(
      vsync: this,
      lowerBound: 0.0,
      upperBound: 1.0,
      value: 0.0,
    );
    _stretchController = AnimationController.unbounded(vsync: this, value: 0.0);
  }

  @override
  void dispose() {
    _pressController.dispose();
    _stretchController.dispose();
    super.dispose();
  }

  double get _span => (widget.max - widget.min).abs() < 1e-9
      ? 1.0
      : (widget.max - widget.min);

  double _quantize(double raw) {
    final clamped = raw.clamp(widget.min, widget.max).toDouble();
    final step = widget.step;
    if (step != null && step > 0) {
      final snapped =
          widget.min + (((clamped - widget.min) / step).round() * step);
      final bounded = snapped.clamp(widget.min, widget.max).toDouble();
      return ((bounded * 1000).round() / 1000);
    }
    return ((clamped * 100).round() / 100);
  }

  void _animatePress(bool active, bool reduceMotion) {
    final target = active ? 1.0 : 0.0;
    if (reduceMotion) {
      _pressController.value = target;
      return;
    }
    _pressController.animateWith(
      SpringSimulation(_pressSpring, _pressController.value, target, 0.0),
    );
  }

  void _releaseStretch(bool reduceMotion) {
    if (reduceMotion || _stretchController.value.abs() < 0.01) {
      _stretchController.value = 0.0;
      return;
    }
    _stretchController.animateWith(
      SpringSimulation(_stretchSpring, _stretchController.value, 0.0, 0.0),
    );
  }

  double _rubberBand(double overshoot) {
    const maxPull = 14.0;
    final sign = overshoot.sign;
    final mag = overshoot.abs();
    return sign * maxPull * (1.0 - math.exp(-mag / 90.0));
  }

  void _emitFromRaw(double nextRaw, {bool allowHaptic = true}) {
    var candidate = nextRaw;
    final anchor = widget.anchor;
    if (anchor != null &&
        anchor > widget.min &&
        anchor < widget.max &&
        (candidate - anchor).abs() <= _span * 0.018) {
      candidate = anchor;
    }
    final nextValue = _quantize(candidate);
    final prevValue = _quantize(widget.value);
    if ((nextValue - prevValue).abs() >= 1e-6) {
      if (allowHaptic) {
        HapticFeedback.selectionClick();
      }
      widget.onChanged(nextValue);
    }
  }

  void _handleHorizontalStart(DragStartDetails details, double width) {
    if (!widget.enabled || width <= 0) return;
    final reduceMotion = MediaQuery.disableAnimationsOf(context);
    _dragging = true;
    _edgeImpacted = false;
    _dragWidth = width;
    _stretchController.stop();
    _animatePress(true, reduceMotion);
    final fraction = (details.localPosition.dx / width).clamp(0.0, 1.0);
    _rawValue = widget.min + fraction * _span;
    _emitFromRaw(_rawValue);
  }

  void _handleHorizontalUpdate(DragUpdateDetails details) {
    if (!_dragging || !widget.enabled) return;
    final reduceMotion = MediaQuery.disableAnimationsOf(context);
    final deltaFraction = details.delta.dx / _dragWidth;
    _rawValue += deltaFraction * _span;

    if (_rawValue < widget.min) {
      final overshootPx = ((widget.min - _rawValue) / _span) * _dragWidth;
      _stretchController.value = reduceMotion ? 0.0 : -_rubberBand(overshootPx);
      if (!_edgeImpacted) {
        _edgeImpacted = true;
        HapticFeedback.lightImpact();
      }
    } else if (_rawValue > widget.max) {
      final overshootPx = ((_rawValue - widget.max) / _span) * _dragWidth;
      _stretchController.value = reduceMotion ? 0.0 : _rubberBand(overshootPx);
      if (!_edgeImpacted) {
        _edgeImpacted = true;
        HapticFeedback.lightImpact();
      }
    } else {
      _edgeImpacted = false;
      _stretchController.value = 0.0;
    }

    _emitFromRaw(_rawValue);
  }

  void _handleHorizontalEnd([DragEndDetails? _]) {
    if (!_dragging) return;
    final reduceMotion = MediaQuery.disableAnimationsOf(context);
    _dragging = false;
    _edgeImpacted = false;
    _rawValue = _rawValue.clamp(widget.min, widget.max);
    _animatePress(false, reduceMotion);
    _releaseStretch(reduceMotion);
  }

  void _handleTapDown(TapDownDetails details, double width) {
    if (!widget.enabled || width <= 0) return;
    final reduceMotion = MediaQuery.disableAnimationsOf(context);
    _dragWidth = width;
    _animatePress(true, reduceMotion);
    final fraction = (details.localPosition.dx / width).clamp(0.0, 1.0);
    _rawValue = widget.min + fraction * _span;
    _emitFromRaw(_rawValue);
  }

  void _handleTapUp(TapUpDetails _) {
    if (!_dragging) {
      _animatePress(false, MediaQuery.disableAnimationsOf(context));
    }
  }

  void _handleTapCancel() {
    if (!_dragging) {
      _animatePress(false, MediaQuery.disableAnimationsOf(context));
    }
  }

  void _nudge(int direction) {
    if (!widget.enabled) return;
    final step = widget.step ?? (_span / 20);
    final next = _quantize(widget.value + direction * step);
    if ((next - widget.value).abs() >= 1e-6) {
      HapticFeedback.selectionClick();
      widget.onChanged(next);
    }
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final clamped = widget.value.clamp(widget.min, widget.max).toDouble();
    final formatted =
        widget.formatValue?.call(clamped) ?? clamped.toStringAsFixed(2);

    return Semantics(
      slider: true,
      enabled: widget.enabled,
      label: widget.semanticLabel,
      value: formatted,
      onIncrease: widget.enabled ? () => _nudge(1) : null,
      onDecrease: widget.enabled ? () => _nudge(-1) : null,
      child: LayoutBuilder(
        builder: (context, constraints) {
          final width = constraints.maxWidth;
          return GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTapDown: (d) => _handleTapDown(d, width),
            onTapUp: _handleTapUp,
            onTapCancel: _handleTapCancel,
            onHorizontalDragStart: (d) => _handleHorizontalStart(d, width),
            onHorizontalDragUpdate: _handleHorizontalUpdate,
            onHorizontalDragEnd: _handleHorizontalEnd,
            onHorizontalDragCancel: () => _handleHorizontalEnd(),
            child: SizedBox(
              height: 36,
              width: double.infinity,
              child: RepaintBoundary(
                child: AnimatedBuilder(
                  animation: Listenable.merge([
                    _pressController,
                    _stretchController,
                  ]),
                  builder: (context, _) {
                    return CustomPaint(
                      painter: _SpringPillPainter(
                        fraction: ((clamped - widget.min) / _span).clamp(
                          0.0,
                          1.0,
                        ),
                        anchorFraction: widget.anchor == null
                            ? null
                            : ((widget.anchor! - widget.min) / _span).clamp(
                                0.0,
                                1.0,
                              ),
                        press: _pressController.value.clamp(0.0, 1.0),
                        stretchPx: _stretchController.value,
                        enabled: widget.enabled,
                        colors: colors,
                      ),
                    );
                  },
                ),
              ),
            ),
          );
        },
      ),
    );
  }
}

class _SpringPillPainter extends CustomPainter {
  _SpringPillPainter({
    required this.fraction,
    required this.anchorFraction,
    required this.press,
    required this.stretchPx,
    required this.enabled,
    required this.colors,
  });

  final double fraction;
  final double? anchorFraction;
  final double press;
  final double stretchPx;
  final bool enabled;
  final ColorScheme colors;

  @override
  void paint(Canvas canvas, Size size) {
    final absStretch = stretchPx.abs();
    final squeeze = 1.0 - (absStretch / 14.0).clamp(0.0, 1.0) * 0.12;
    final trackHeight = (14.0 + 10.0 * press) * squeeze;
    final top = (size.height - trackHeight) / 2;

    final left = stretchPx < 0 ? stretchPx : 0.0;
    final right = size.width + (stretchPx > 0 ? stretchPx : 0.0);
    final trackRect = Rect.fromLTRB(left, top, right, top + trackHeight);
    final trackRadius = Radius.circular(trackHeight / 2);
    final trackRRect = RRect.fromRectAndRadius(trackRect, trackRadius);

    final trackBg = enabled
        ? Color.lerp(
            colors.surfaceContainerHighest,
            colors.surfaceContainerHigh,
            press,
          )!
        : colors.surfaceContainerHighest.withValues(alpha: 0.45);
    canvas.drawRRect(trackRRect, Paint()..color = trackBg);

    canvas.save();
    canvas.clipRRect(trackRRect);

    final trackWidth = trackRect.width;
    final fillPaint = Paint()
      ..color = enabled
          ? Color.lerp(
              colors.primary.withValues(alpha: 0.88),
              colors.primary,
              press,
            )!
          : colors.onSurfaceVariant.withValues(alpha: 0.35);

    final anchor = anchorFraction;
    if (anchor != null) {
      final anchorX = trackRect.left + trackWidth * anchor;
      final valueX = trackRect.left + trackWidth * fraction;
      final fillLeft = math.min(anchorX, valueX);
      final fillRight = math.max(anchorX, valueX);
      if (fillRight - fillLeft > 1.0) {
        canvas.drawRect(
          Rect.fromLTRB(fillLeft, trackRect.top, fillRight, trackRect.bottom),
          fillPaint,
        );
      }
      canvas.drawRect(
        Rect.fromCenter(
          center: Offset(anchorX, trackRect.center.dy),
          width: 2.0,
          height: trackHeight * 0.65,
        ),
        Paint()..color = colors.onSurface.withValues(alpha: 0.28),
      );
    } else {
      final fillRight = trackRect.left + trackWidth * fraction;
      if (fillRight > trackRect.left + 1.0) {
        canvas.drawRect(
          Rect.fromLTRB(
            trackRect.left,
            trackRect.top,
            fillRight,
            trackRect.bottom,
          ),
          fillPaint,
        );
      }
    }

    if (enabled) {
      final knobX = (trackRect.left + trackWidth * fraction).clamp(
        trackRect.left + 6.0,
        trackRect.right - 6.0,
      );
      final knobHeight = trackHeight * 0.56;
      final knobWidth = 3.0 + 1.5 * press;
      final knobRect = RRect.fromRectAndRadius(
        Rect.fromCenter(
          center: Offset(knobX, trackRect.center.dy),
          width: knobWidth,
          height: knobHeight,
        ),
        const Radius.circular(999),
      );
      canvas.drawRRect(
        knobRect,
        Paint()..color = colors.onPrimary.withValues(alpha: 0.85),
      );
    }

    canvas.restore();

    final borderPaint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.0
      ..color = enabled
          ? colors.outlineVariant.withValues(alpha: 0.7 + 0.3 * press)
          : colors.outlineVariant.withValues(alpha: 0.35);
    canvas.drawRRect(trackRRect, borderPaint);
  }

  @override
  bool shouldRepaint(_SpringPillPainter oldDelegate) =>
      oldDelegate.fraction != fraction ||
      oldDelegate.anchorFraction != anchorFraction ||
      oldDelegate.press != press ||
      oldDelegate.stretchPx != stretchPx ||
      oldDelegate.enabled != enabled ||
      oldDelegate.colors != colors;
}
