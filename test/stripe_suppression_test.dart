import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:banana_thermal/render/render_params.dart';
import 'package:banana_thermal/render/render_pipeline.dart';
import 'package:banana_thermal/render/stripe_suppression.dart';

void main() {
  test('row and column stripes are suppressed for display only', () {
    const width = 120;
    const height = 90;
    const stripeColumn = 32;
    const stripeRow = 45;
    final temperatures = Float32List(width * height);
    for (var y = 0; y < height; y++) {
      for (var x = 0; x < width; x++) {
        var value = 30.0;
        if (x == stripeColumn) value += 0.5;
        if (y == stripeRow) value -= 0.3;
        temperatures[y * width + x] = value;
      }
    }
    final corrected = suppressThermalStripes(
      source: temperatures,
      width: width,
      height: height,
    );
    expect(corrected[stripeRow * width + stripeColumn], closeTo(30, 0.01));
    expect(corrected[stripeRow * width + 10], closeTo(30, 0.01));
    expect(corrected[10 * width + stripeColumn], closeTo(30, 0.01));

    final ordinary = renderPipeline(
      thermalFrame: temperatures,
      srcW: width,
      srcH: height,
      params: const RenderParams(upsampleScale: 1, bilateralEnabled: false),
    );
    final suppressed = renderPipeline(
      thermalFrame: temperatures,
      srcW: width,
      srcH: height,
      params: const RenderParams(
        upsampleScale: 1,
        bilateralEnabled: false,
        stripeSuppressionEnabled: true,
      ),
    );

    expect(
      suppressed.temperatureField[stripeRow * width + stripeColumn],
      temperatures[stripeRow * width + stripeColumn],
    );
    expect(suppressed.temperatureField, ordinary.temperatureField);
    expect(suppressed.normalizedField, ordinary.normalizedField);
    expect((suppressed.tMin, suppressed.tMax), (ordinary.tMin, ordinary.tMax));
    expect(
      suppressed.rgb,
      isNot(orderedEquals(ordinary.rgb)),
      reason: 'the stripe correction should change the displayed color image',
    );
    expect(temperatures[stripeRow * width + stripeColumn], closeTo(30.2, 1e-6));
  });

  test('stripe setting survives render parameter serialization', () {
    const enabled = RenderParams(stripeSuppressionEnabled: true);
    expect(
      RenderParams.fromJson(enabled.toJson()).stripeSuppressionEnabled,
      isTrue,
    );
    expect(RenderParams.fromJson({}).stripeSuppressionEnabled, isFalse);
  });
}
