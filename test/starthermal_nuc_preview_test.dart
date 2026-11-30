import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:flutter_test/flutter_test.dart';
import 'package:banana_thermal/starthermal/calibration_math.dart';
import 'package:banana_thermal/starthermal/nuc_preview.dart';

void main() {
  final fixture =
      jsonDecode(
            File(
              'test/fixtures/starthermal_calibration_vectors.json',
            ).readAsStringSync(),
          )
          as Map;
  test(
    'NUC integer arithmetic and shared-range inputs match Python vectors',
    () {
      for (final v in fixture['preview'] as List) {
        final output = applyNuc(
          (v['source'] as List).cast<int>(),
          (v['reference'] as List).cast<int>(),
          (v['coefficients'] as List).cast<int>(),
          width: 5,
          height: 3,
        );
        expect(output, v['expected']);
        final range = nucDisplayRange(
          output.map((v) => v.toDouble()).toList(),
          width: 5,
          height: 3,
        );
        expect(range.$1, closeTo(v['displayRange'][0], 1e-8));
        expect(range.$2, closeTo(v['displayRange'][1], 1e-8));
      }
    },
  );
  test('FPA interval and hysteresis selection match Python boundaries', () {
    for (final v in fixture['selection'] as List) {
      expect(
        selectNucMap(
          (v['fpa'] as num).toDouble(),
          (fixture['knots'] as List).cast<int>(),
          v['current'],
        ),
        v['expected'],
      );
    }
    expect(() => selectNucMap(20, [2000, 2000], 0), throwsArgumentError);
    expect(fpaMapRangeLabel(0, [-1250, 0, 750]), '≤ -12.5°C');
    expect(fpaMapRangeLabel(1, [-1250, 0, 750]), '-12.5°C 至 0°C');
    expect(fpaMapRangeLabel(2, [-1250, 0, 750]), '≥ 0°C');
    expect(fpaMapRangeLabel(0, [2700]), '全部 FPA 温度');
    expect(() => fpaMapRangeLabel(3, [0, 100, 200]), throwsArgumentError);
  });
  test(
    'even closed-shutter median floors negative half values like Python',
    () {
      final frames = (fixture['medianFrames'] as List)
          .map((frame) => (frame as List).cast<int>())
          .toList();
      expect(
        medianShutterReference(frames, pixelCount: 15),
        fixture['medianReference'],
      );
      expect(() => medianShutterReference([]), throwsArgumentError);
    },
  );
  test(
    'three outputs use same visible source and shutter with shared contrast',
    () {
      final p = Uint8List(240);
      ByteData.sublistView(p).setInt16(22, 17000, Endian.little);
      final pixels = Int16List.fromList([
        ...List.filled(240, 32767),
        ...List.generate(visiblePixels, (i) => 200 + i % 13),
      ]);
      final baseline = Uint8List(kRegionBytes);
      final data = ByteData.sublistView(baseline);
      for (var i = 0; i < baseline.length; i += 2) {
        data.setUint16(i, 8192, Endian.little);
      }
      final reference = List<int>.filled(visiblePixels, 100);
      final result = compareNucFrame(
        SensorFrame(p, pixels),
        reference,
        List.filled(visiblePixels, 16384),
        baseline,
        [-10000, 10000],
        -1,
        1,
      );
      expect(result.map, 1);
      expect(
        result.fpa,
        closeTo((0x142837a0 - 17000 * 18181.8) / 1000000, 1e-8),
      );
      expect(result.planes[0].first, 300);
      expect(result.planes[1].first, 200);
      expect(result.planes[1], result.planes[2]);
      for (final plane in result.planes) {
        final range = nucDisplayRange(plane);
        expect(result.low, lessThanOrEqualTo(range.$1));
        expect(result.high, greaterThanOrEqualTo(range.$2));
      }
    },
  );
  test(
    'uniform frame retains display headroom and invalid input is rejected',
    () {
      final range = nucDisplayRange(List.filled(15, 100), width: 5, height: 3);
      expect(range.$1, closeTo(99.35, 1e-8));
      expect(range.$2, closeTo(100.65, 1e-8));
      expect(
        () => applyNuc([32768], [0], [8192], width: 1, height: 1),
        throwsArgumentError,
      );
    },
  );
}
