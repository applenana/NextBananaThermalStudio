import 'package:flutter_test/flutter_test.dart';
import 'package:banana_thermal/fusion/colormap.dart';
import 'package:banana_thermal/render/render_params.dart';
import 'package:banana_thermal/starthermal/render_config.dart';

void main() {
  test('StarThermal projection follows the shared thermal palette', () {
    for (final palette in kBuiltinColormaps) {
      final current = RenderParams(
        colormapName: palette,
        stripeSuppressionEnabled: false,
        bilateralEnabled: true,
        upsampleScale: 8,
      );
      final projection = starThermalProjectionParams(current);

      expect(projection.colormapName, palette);
      expect(projection.stripeSuppressionEnabled, isTrue);
      expect(projection.bilateralEnabled, isFalse);
      expect(projection.upsampleScale, 2);
    }
  });
}
