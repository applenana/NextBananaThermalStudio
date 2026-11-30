import 'dart:math' as math;
import 'dart:typed_data';

const sensorWidth = 120, sensorHeight = 92, sensorPixels = 11040;
const visiblePixels = 10800, mapBytes = 22080, kRegionBytes = 153600;

class SensorFrame {
  SensorFrame(this.parameters, this.pixels);
  final Uint8List parameters;
  final Int16List pixels;
  int get shutter =>
      ByteData.sublistView(parameters).getInt16(24, Endian.little);
  int get integral =>
      ByteData.sublistView(parameters).getUint16(34, Endian.little);
}

class SensorFrameParser {
  final List<int> _buffer = [];
  List<SensorFrame> add(List<int> bytes) {
    _buffer.addAll(bytes);
    final frames = <SensorFrame>[];
    var offset = 0;
    while (_buffer.length - offset >= 8) {
      if (_buffer[offset] != 0x55 ||
          _buffer[offset + 1] != 0xaa ||
          _buffer[offset + 4] != 120 ||
          _buffer[offset + 5] != 0 ||
          _buffer[offset + 6] != 92 ||
          _buffer[offset + 7] != 0) {
        offset++;
        continue;
      }
      if (_buffer.length - offset < 22320) break;
      final raw = Uint8List.fromList(_buffer.sublist(offset, offset + 22320));
      final data = ByteData.sublistView(raw);
      frames.add(
        SensorFrame(
          Uint8List.sublistView(raw, 0, 240),
          Int16List.fromList(
            List.generate(
              sensorPixels,
              (i) => data.getInt16(240 + i * 2, Endian.little),
            ),
          ),
        ),
      );
      offset += 22320;
    }
    _buffer.removeRange(0, offset);
    return frames;
  }
}

/// Exact integer truncation and center normalization from gdGetGainMat.
List<int> vendorGainMap(
  List<int> low,
  List<int> high, {
  int width = 120,
  int height = 90,
}) {
  final count = width * height;
  if (width < 1 ||
      height < 1 ||
      low.length != count ||
      high.length != count ||
      [...low, ...high].any((v) => v < -32768 || v > 32767)) {
    throw ArgumentError('NUC 参考帧尺寸或取值无效');
  }
  final delta =
      high.reduce((a, b) => a + b) ~/ count -
      low.reduce((a, b) => a + b) ~/ count;
  if (delta <= 0) throw StateError('高温参考均值必须大于低温参考，请重新采集');
  var gains = List<int>.generate(count, (i) {
    final d = high[i] - low[i];
    return d <= 0 ? 8192 : (delta * 8192 ~/ d).clamp(4096, 16384);
  });
  final center = gains[((height - 1) ~/ 2) * width + (width - 1) ~/ 2];
  if (center != 8192) gains = gains.map((g) => g * 8192 ~/ center).toList();
  return gains;
}

void validateRegion(Uint8List region, int count) {
  if (region.length != kRegionBytes || count < 1 || count > 6) {
    throw ArgumentError('K 区必须为 153600 字节，图数为 1–6');
  }
}

int flaggedMaps(Uint8List region, int count, int index) {
  validateRegion(region, count);
  if (index < 240 || index >= sensorPixels) throw ArgumentError('无效坏点坐标');
  final d = ByteData.sublistView(region);
  var flags = 0;
  for (var m = 0; m < count; m++) {
    if ((d.getUint16(m * mapBytes + index * 2, Endian.little) & 0x8000) != 0) {
      flags++;
    }
  }
  return flags;
}

Set<int> existingBadPixels(Uint8List region, int count) => {
  for (var i = 240; i < sensorPixels; i++)
    if (flaggedMaps(region, count, i) > 0) i,
};

Uint8List replaceGainMap(
  Uint8List region,
  int count,
  int map,
  List<int> gains,
) {
  validateRegion(region, count);
  if (map < 0 ||
      map >= count ||
      gains.length != visiblePixels ||
      gains.any((g) => g < 0 || g > 65535)) {
    throw ArgumentError('无效 K 图');
  }
  final result = Uint8List.fromList(region);
  final data = ByteData.sublistView(result);
  for (var i = 0; i < gains.length; i++) {
    data.setUint16(map * mapBytes + 480 + i * 2, gains[i], Endian.little);
  }
  return result;
}

/// Vendor encoding is +32767 for positive unflagged entries, NOT bitwise OR.
Uint8List markBadPixels(Uint8List region, int count, Iterable<int> points) {
  validateRegion(region, count);
  final result = Uint8List.fromList(region);
  final d = ByteData.sublistView(result);
  for (final index in points.toSet()) {
    if (index < 240 || index >= sensorPixels) throw ArgumentError('无效坏点坐标');
    for (var m = 0; m < count; m++) {
      final offset = m * mapBytes + index * 2;
      final value = d.getUint16(offset, Endian.little);
      if (value > 0 && value < 0x8000) {
        d.setUint16(offset, value + 0x7fff, Endian.little);
      }
    }
  }
  return result;
}

Uint8List clearBadPixels(Uint8List region, int count) {
  validateRegion(region, count);
  final result = Uint8List.fromList(region);
  final d = ByteData.sublistView(result);
  for (var m = 0; m < count; m++) {
    for (var i = 240; i < sensorPixels; i++) {
      final offset = m * mapBytes + i * 2;
      final value = d.getUint16(offset, Endian.little);
      if ((value & 0x8000) != 0) {
        d.setUint16(offset, value - 0x7fff, Endian.little);
      }
    }
  }
  return result;
}

double median(List<double> values) {
  values.sort();
  final n = values.length;
  return n.isOdd ? values[n ~/ 2] : (values[n ~/ 2 - 1] + values[n ~/ 2]) / 2;
}

List<double> repairKnown(List<int> source, Set<int> points) {
  final result = source.map((v) => v.toDouble()).toList();
  if (points.length == visiblePixels) return result;
  for (final i in points) {
    final x = i % 120, y = i ~/ 120;
    for (var radius = 1; radius <= 120; radius++) {
      final neighbors = <double>[];
      for (
        var yy = math.max(2, y - radius);
        yy <= math.min(91, y + radius);
        yy++
      ) {
        for (
          var xx = math.max(0, x - radius);
          xx <= math.min(119, x + radius);
          xx++
        ) {
          final j = yy * 120 + xx;
          if (!points.contains(j)) neighbors.add(source[j].toDouble());
        }
      }
      if (neighbors.isNotEmpty) {
        final v = median(neighbors);
        // Python round() uses ties-to-even.
        final floor = v.floor();
        result[i] =
            (v - floor == 0.5 ? (floor.isEven ? floor : floor + 1) : v.round())
                .toDouble();
        break;
      }
    }
  }
  return result;
}

class BadPixelDetection {
  BadPixelDetection(
    this.points,
    this.threshold,
    this.preview, {
    this.responseThreshold,
  });
  final Set<int> points;
  final double threshold;
  final List<double> preview;
  final double? responseThreshold;
}

/// Python detect_corrected_outliers: edge-padded 3x3 median including center,
/// with a temporal shutter median and a 200-candidate score limit.
BadPixelDetection detectResponseOutliers(
  List<List<int>> closed,
  List<List<int>> opened, {
  Set<int> known = const {},
}) {
  if (closed.length < 8 ||
      opened.length < 8 ||
      [...closed, ...opened].any((f) => f.length != sensorPixels)) {
    throw ArgumentError('响应检测需要至少 8 张开、关快门帧');
  }
  double roundedMedian(List<double> v) {
    final m = median(v);
    final floor = m.floor();
    return (m - floor == 0.5 ? (floor.isEven ? floor : floor + 1) : m.round())
        .toDouble();
  }

  final repairedClosed = closed.map((f) => repairKnown(f, known)).toList();
  final reference = List.generate(
    sensorPixels,
    (i) => roundedMedian(repairedClosed.map((f) => f[i]).toList()),
  );
  final residuals = <List<double>>[], signals = <List<double>>[];
  for (final frame in opened) {
    final repaired = repairKnown(frame, known);
    final signal = List.generate(
      visiblePixels,
      (i) => repaired[i + 240] - reference[i + 240],
    );
    signals.add(signal);
    residuals.add(
      List.generate(visiblePixels, (i) {
        final x = i % 120, y = i ~/ 120;
        final neighbors = <double>[];
        for (var yy = y - 1; yy <= y + 1; yy++) {
          for (var xx = x - 1; xx <= x + 1; xx++) {
            neighbors.add(signal[yy.clamp(0, 89) * 120 + xx.clamp(0, 119)]);
          }
        }
        return signal[i] - median(neighbors);
      }),
    );
  }
  final temporal = List.generate(
    visiblePixels,
    (i) => median(residuals.map((f) => f[i]).toList()),
  );
  final center = median(List.of(temporal));
  final threshold = math.max(
    32.0,
    center.abs() +
        8 * 1.4826 * median(temporal.map((v) => (v - center).abs()).toList()),
  );
  final indices = <int>[];
  for (var i = 0; i < visiblePixels; i++) {
    if (residuals.where((r) => (r[i] - center).abs() > threshold).length >=
        (opened.length * 0.75).ceil()) {
      indices.add(i);
    }
  }
  indices.sort((a, b) {
    final score = temporal[b].abs().compareTo(temporal[a].abs());
    return score == 0 ? a.compareTo(b) : score;
  });
  return BadPixelDetection(
    indices.take(200).map((i) => i + 240).toSet(),
    threshold,
    List.generate(
      visiblePixels,
      (i) => roundedMedian(signals.map((f) => f[i]).toList()),
    ),
  );
}

/// Persistent 3x3-neighbour outliers: 75%, max(12, |median| + 8*1.4826*MAD).
BadPixelDetection detectBadPixels(
  List<List<int>> frames, {
  Set<int> known = const {},
}) {
  if (frames.length < 8 || frames.any((f) => f.length != sensorPixels)) {
    throw ArgumentError('坏点检测至少需要 8 张 120×92 帧');
  }
  final residuals = <List<double>>[];
  final all = <double>[];
  for (final frame in frames) {
    final values = repairKnown(frame, known);
    final residual = List<double>.filled(visiblePixels, 0);
    for (var y = 2; y < 92; y++) {
      for (var x = 0; x < 120; x++) {
        final neighbors = <double>[];
        for (var yy = math.max(2, y - 1); yy <= math.min(91, y + 1); yy++) {
          for (var xx = math.max(0, x - 1); xx <= math.min(119, x + 1); xx++) {
            if (x != xx || y != yy) neighbors.add(values[yy * 120 + xx]);
          }
        }
        residual[(y - 2) * 120 + x] = values[y * 120 + x] - median(neighbors);
      }
    }
    residuals.add(residual);
    all.addAll(residual);
  }
  final center = median(all);
  final mad = median(all.map((v) => (v - center).abs()).toList());
  final threshold = math.max(12.0, center.abs() + 8 * 1.4826 * mad);
  final required = (frames.length * 0.75).ceil();
  final points = <int>{};
  for (var i = 0; i < visiblePixels; i++) {
    if (residuals.where((r) => r[i].abs() > threshold).length >= required) {
      points.add(i + 240);
    }
  }
  return BadPixelDetection(points, threshold, residuals.last);
}
