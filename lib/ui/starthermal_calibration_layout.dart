import 'package:flutter/material.dart';

/// Uses workspace constraints (already adjusted for application DPI), not the
/// physical window width. Text scaling can require an earlier single column.
class CalibrationColumns extends StatelessWidget {
  const CalibrationColumns({
    super.key,
    required this.main,
    required this.side,
    this.sideFirstWhenStacked = false,
  });
  final Widget main, side;
  final bool sideFirstWhenStacked;

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, size) {
      final scale = MediaQuery.textScalerOf(context).scale(14) / 14;
      if (size.maxWidth < 840 * scale) {
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            sideFirstWhenStacked ? side : main,
            const SizedBox(height: 12),
            sideFirstWhenStacked ? main : side,
          ],
        );
      }
      return Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Expanded(flex: 3, child: main),
          const SizedBox(width: 16),
          Expanded(flex: 2, child: side),
        ],
      );
    },
  );
}

class CalibrationPreviewBox extends StatelessWidget {
  const CalibrationPreviewBox({
    super.key,
    required this.height,
    required this.child,
  });
  final double height;
  final Widget child;
  @override
  Widget build(BuildContext context) => Align(
    alignment: Alignment.topCenter,
    child: ConstrainedBox(
      constraints: BoxConstraints(maxWidth: height * 4 / 3),
      child: child,
    ),
  );
}
