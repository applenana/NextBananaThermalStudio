import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:flutter_test/flutter_test.dart';
import 'package:banana_thermal/starthermal/calibration_math.dart';

void main() {
  final fixture =
      jsonDecode(
            File(
              'test/fixtures/starthermal_calibration_vectors.json',
            ).readAsStringSync(),
          )
          as Map;
  test('vendor gain algorithm matches 16 Python vectors exactly', () {
    for (final vector in fixture['nuc'] as List) {
      expect(
        vendorGainMap(
          (vector['low'] as List).cast<int>(),
          (vector['high'] as List).cast<int>(),
          width: 5,
          height: 3,
        ),
        vector['expected'],
      );
    }
    expect(
      () => vendorGainMap([10], [9], width: 1, height: 1),
      throwsStateError,
    );
    expect(
      () => vendorGainMap([40000], [40001], width: 1, height: 1),
      throwsArgumentError,
    );
  });

  test(
    'offset and response detections match Python including edges and known repair',
    () {
      final closed = List.generate(
        8,
        (f) => List.generate(
          11040,
          (i) =>
              1000 +
              ((i * 7 + f * 3) % 11) +
              (i == 500 ? 1000 : 0) +
              (i == 600 && f < 5 ? 1000 : 0) +
              (i == 240 ? 900 : 0),
        ),
      );
      final opened = closed
          .map(
            (frame) => List.generate(
              11040,
              (i) => frame[i] + 300 + (i == 700 ? 800 : 0),
            ),
          )
          .toList();
      for (final vector in fixture['bad'] as List) {
        final known = (vector['known'] as List).cast<int>().toSet();
        final result = detectBadPixels(closed, known: known);
        expect(result.points.toList()..sort(), vector['expected']);
        expect(result.threshold, closeTo(vector['threshold'] as num, 1e-9));
        final response = detectResponseOutliers(closed, opened, known: known);
        expect(response.points.toList()..sort(), vector['response']);
        expect(
          response.threshold,
          closeTo(vector['responseThreshold'] as num, 1e-9),
        );
      }
    },
  );

  test('vendor bad-pixel encoding preserves zero and uses +0x7fff', () {
    final original = Uint8List(kRegionBytes);
    final d = ByteData.sublistView(original);
    for (var m = 0; m < 6; m++) {
      d.setUint16(
        m * mapBytes + 500 * 2,
        m == 0 ? 0 : (m == 1 ? 0x9000 : 8192),
        Endian.little,
      );
    }
    final updated = markBadPixels(original, 6, [500]);
    final u = ByteData.sublistView(updated);
    expect(u.getUint16(1000, Endian.little), 0);
    expect(u.getUint16(mapBytes + 1000, Endian.little), 0x9000);
    expect(u.getUint16(2 * mapBytes + 1000, Endian.little), 40959);
    expect(markBadPixels(updated, 6, [500]), updated);
    expect(flaggedMaps(updated, 6, 500), 5);
    final cleared = clearBadPixels(updated, 6);
    expect(flaggedMaps(cleared, 6, 500), 0);
    expect(
      ByteData.sublistView(
        cleared,
      ).getUint16(2 * mapBytes + 1000, Endian.little),
      8192,
    );
    expect(() => markBadPixels(original, 6, [239]), throwsArgumentError);
  });

  test(
    'map replacement preserves first two rows, other maps and full tail',
    () {
      final original = Uint8List.fromList(
        List.generate(kRegionBytes, (i) => i & 255),
      );
      final updated = replaceGainMap(
        original,
        6,
        5,
        List.filled(visiblePixels, 8192),
      );
      expect(
        updated.sublist(0, 5 * mapBytes + 480),
        original.sublist(0, 5 * mapBytes + 480),
      );
      expect(updated.sublist(6 * mapBytes), original.sublist(6 * mapBytes));
      expect(
        ByteData.sublistView(
          updated,
        ).getUint16(5 * mapBytes + 480, Endian.little),
        8192,
      );
    },
  );

  test(
    'raw frame parsing survives partial sync, junk and non-frame USB boundaries',
    () {
      final raw = Uint8List(22320);
      raw[0] = 0x55;
      raw[1] = 0xaa;
      raw[4] = 120;
      raw[6] = 92;
      final d = ByteData.sublistView(raw);
      d.setInt16(24, 1, Endian.little);
      d.setInt16(240, -32768, Endian.little);
      d.setInt16(22318, 32767, Endian.little);
      final parser = SensorFrameParser();
      final bytes = [42, 0x55, ...raw, ...raw];
      final frames = <SensorFrame>[];
      for (var i = 0; i < bytes.length; i += 307) {
        frames.addAll(
          parser.add(bytes.sublist(i, (i + 307).clamp(0, bytes.length))),
        );
      }
      expect(frames.length, 2);
      expect(frames[0].shutter, 1);
      expect(frames[0].pixels.first, -32768);
      expect(frames[0].pixels.last, 32767);
    },
  );
}
