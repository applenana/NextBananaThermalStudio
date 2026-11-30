import 'dart:math' as math;
import 'package:flutter/foundation.dart' show setEquals;
import 'package:flutter/material.dart';

/// Visible 120 x 90 sensor plane; selections retain original sensor coordinates.
class StarThermalCalibrationPreview extends StatelessWidget {
  const StarThermalCalibrationPreview({
    super.key,
    required this.values,
    this.points = const {},
    this.existing = const {},
    this.onToggle,
    this.displayLow,
    this.displayHigh,
  });
  final List<double> values;
  final Set<int> points, existing;
  final ValueChanged<int>? onToggle;
  final double? displayLow, displayHigh;

  @override
  Widget build(BuildContext context) => AspectRatio(
    aspectRatio: 120 / 90,
    child: LayoutBuilder(
      builder: (context, constraints) => GestureDetector(
        onTapDown: onToggle == null
            ? null
            : (event) {
                final x = (event.localPosition.dx / constraints.maxWidth * 120)
                    .floor()
                    .clamp(0, 119);
                final y =
                    (event.localPosition.dy / constraints.maxHeight * 90)
                        .floor()
                        .clamp(0, 89) +
                    2;
                onToggle!(y * 120 + x);
              },
        child: CustomPaint(
          painter: _SensorPlane(
            values,
            Set.of(points),
            Set.of(existing),
            displayLow,
            displayHigh,
          ),
        ),
      ),
    ),
  );
}

class _SensorPlane extends CustomPainter {
  _SensorPlane(
    this.values,
    this.points,
    this.existing,
    this.displayLow,
    this.displayHigh,
  );
  final List<double> values;
  final Set<int> points, existing;
  final double? displayLow, displayHigh;

  @override
  void paint(Canvas canvas, Size size) {
    final low = displayLow ?? values.reduce(math.min),
        high = displayHigh ?? values.reduce(math.max);
    final scale = high == low ? 0.0 : 255 / (high - low);
    final dx = size.width / 120, dy = size.height / 90;
    final paint = Paint()..isAntiAlias = false;
    for (var i = 0; i < values.length; i++) {
      final gray = high == low
          ? 128
          : ((values[i] - low) * scale).round().clamp(0, 255);
      paint.color = Color.fromARGB(255, gray, gray, gray);
      canvas.drawRect(
        Rect.fromLTWH(i % 120 * dx, i ~/ 120 * dy, dx + 0.2, dy + 0.2),
        paint,
      );
    }
    paint
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.5;
    for (final group in [existing, points]) {
      paint.color = identical(group, points)
          ? Colors.redAccent
          : Colors.cyanAccent;
      for (final i in group) {
        canvas.drawCircle(
          Offset((i % 120 + 0.5) * dx, (i ~/ 120 - 2 + 0.5) * dy),
          math.max(3, dx),
          paint,
        );
      }
    }
  }

  @override
  bool shouldRepaint(covariant _SensorPlane old) =>
      !identical(values, old.values) ||
      displayLow != old.displayLow ||
      displayHigh != old.displayHigh ||
      !setEquals(points, old.points) ||
      !setEquals(existing, old.existing);
}
