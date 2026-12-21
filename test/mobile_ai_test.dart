import 'dart:typed_data';

import 'package:banana_thermal/render/ai_super_resolution.dart';
import 'package:banana_thermal/render/mobile_ai_backend.dart';
import 'package:banana_thermal/render/photo_ai_model.dart';
import 'package:banana_thermal/render/render_params.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  test('mobile 3x uses board detail and reports the actual preview path', () {
    expect(PhotoAiModel.mobile3x.id, 'board3x');
    expect(mobilePreviewLabel('gpu', fallback: false), 'GPU 精细');
    expect(mobilePreviewLabel('cpu', fallback: false), 'CPU 轻量');
    expect(mobilePreviewLabel('cpu', fallback: true), 'CPU 轻量（回退）');
    expect(mobilePreviewLabel(null, fallback: false), isEmpty);
  });

  test('default to GPU and respect the stored processor', () async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    MobileAiSettings.load(prefs);
    expect(MobileAiSettings.preferred.value, MobileAiBackend.gpu);
    for (final backend in MobileAiBackend.values) {
      await MobileAiSettings.select(backend);
      MobileAiSettings.preferred.value = MobileAiBackend.values.firstWhere(
        (other) => other != backend,
      );
      MobileAiSettings.load(prefs);
      expect(MobileAiSettings.preferred.value, backend);
    }
  });

  PhotoRenderInput photo(Float32List data) => PhotoRenderInput(
    temperatures: data,
    width: 120,
    height: 90,
    params: const RenderParams(bilateralEnabled: true),
    aiModel: PhotoAiModel.mobile3x,
    min: 15,
    max: 35,
  );

  test(
    'native contrast reaches the model independently of the display range',
    () {
      final data = Float32List(120 * 90)..fillRange(0, 120 * 90, 20);
      data[6000] = 21;
      data[6001] = 20.5;
      final shot = photo(data);
      final source = shot.renderModelInput();
      expect(source.normalizedField.length, 120 * 90);
      expect(source.normalizedField.sublist(5999, 6003), [0, 1, 0.5, 0]);
      final measured = shot.render(scale: 3);
      expect([measured.tMin, measured.tMax], [15, 35]);
      expect(measured.width, 360);
      expect(measured.height, 270);
    },
  );

  test(
    'read-only mobile output maps to the photo window without changing measurements',
    () {
      final data = Float32List(120 * 90)..fillRange(0, 120 * 90, 25);
      data[1] = 5;
      data[2] = 45;
      final shot = photo(data);
      final source = shot.renderModelInput();
      final measured = shot.render(scale: 3);
      final values = Float32List(360 * 270)..setAll(0, [0, .375, .5, .625, 1]);
      final expected = Float32List(values.length)
        ..setAll(0, [0, .25, .5, .75, 1]);
      final result = applyAiDisplay(
        measured,
        values.asUnmodifiableView(),
        shot.params,
        sourceRange: (source.tMin, source.tMax),
      );
      expect(result.rgb, applyAiDisplay(measured, expected, shot.params).rgb);
      expect(result.temperatureField, same(measured.temperatureField));
      expect(result.normalizedField, same(measured.normalizedField));
      expect(result.thermalColorScaleRgb, same(measured.thermalColorScaleRgb));
      expect([result.tMin, result.tMax], [15, 35]);
    },
  );

  test('automatic filtered window accepts a read-only 3x frame', () {
    final data = Float32List(120 * 90)..fillRange(0, 120 * 90, 20);
    data[6000] = 21;
    final shot = PhotoRenderInput(
      temperatures: data,
      width: 120,
      height: 90,
      params: const RenderParams(bilateralEnabled: true),
      aiModel: PhotoAiModel.mobile3x,
    );
    final source = shot.renderModelInput();
    final measured = shot.render(scale: 3);
    expect(measured.tMax, lessThan(source.tMax));
    final peak = Float32List(360 * 270)..[54000] = 1;
    final result = applyAiDisplay(
      measured,
      peak.asUnmodifiableView(),
      shot.params,
      sourceRange: (source.tMin, source.tMax),
    );
    // Bicubic interpolation can put the display minimum below the 20°C
    // background. The 21°C peak must clip to the top of the narrower range.
    final background = (20 - measured.tMin) / (measured.tMax - measured.tMin);
    final expected = Float32List(peak.length)
      ..fillRange(0, peak.length, background.clamp(0.0, 1.0))
      ..[54000] = 1;
    expect(result.rgb, applyAiDisplay(measured, expected, shot.params).rgb);
    expect(result.temperatureField, same(measured.temperatureField));
  });

  test(
    'uniform mobile frame preserves the measured image without inference',
    () async {
      final shot = photo(Float32List(120 * 90)..fillRange(0, 120 * 90, 25));
      final stages = <String>[];
      final result = await shot.enhanceAsync(
        onProgress: (p) => stages.add(p.stage),
      );
      final expected = shot.render(scale: 3);
      expect(stages, ['preprocess', 'complete']);
      expect(result.rgb, expected.rgb);
      expect(result.temperatureField, expected.temperatureField);
    },
  );
}
