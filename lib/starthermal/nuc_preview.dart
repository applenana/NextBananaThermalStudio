import 'dart:math' as math;
import 'dart:typed_data';
import 'calibration_math.dart';

/// Local display arithmetic from cb360_nuc_math.py; never changes device tables.
List<int> applyNuc(
  List<int> source,
  List<int> reference,
  List<int> coefficients, {
  int width = 120,
  int height = 90,
}) {
  final count = width * height;
  if (width < 1 ||
      height < 1 ||
      [source, reference, coefficients].any((v) => v.length != count) ||
      source.any((v) => v < -32768 || v > 32767) ||
      reference.any((v) => v < -32768 || v > 32767) ||
      coefficients.any((v) => v < 0 || v > 65535)) {
    throw ArgumentError('NUC 预览数据尺寸或取值无效');
  }
  final average = reference.reduce((a, b) => a + b) ~/ count;
  final output = List<int>.generate(
    count,
    (i) =>
        (average +
                (source[i] - reference[i]) * (coefficients[i] & 0x7fff) ~/ 8192)
            .toSigned(16),
  );
  for (var i = 0; i < count; i++) {
    if (coefficients[i] & 0x8000 == 0) continue;
    final neighbors = <int>[];
    final x = i % width, y = i ~/ width;
    for (var ny = math.max(0, y - 1); ny <= math.min(height - 1, y + 1); ny++) {
      for (
        var nx = math.max(0, x - 1);
        nx <= math.min(width - 1, x + 1);
        nx++
      ) {
        final n = ny * width + nx;
        if (n != i && coefficients[n] & 0x8000 == 0) neighbors.add(output[n]);
      }
    }
    if (neighbors.isEmpty) continue;
    neighbors.sort();
    final mid = neighbors.length ~/ 2;
    output[i] = neighbors.length.isOdd
        ? neighbors[mid]
        : (neighbors[mid - 1] ~/ 2 + neighbors[mid] ~/ 2).toSigned(16);
  }
  return output;
}

/// Per-pixel median over closed-shutter frames; even counts round down like
/// Python's integer `(lower + upper) // 2`, including for negative samples.
List<int> medianShutterReference(
  List<List<int>> frames, {
  int pixelCount = visiblePixels,
}) {
  if (pixelCount < 1 ||
      frames.isEmpty ||
      frames.any((f) => f.length != pixelCount)) {
    throw ArgumentError('快门参考帧数量或尺寸无效');
  }
  return List<int>.generate(pixelCount, (pixel) {
    final samples = frames.map((frame) => frame[pixel]).toList()..sort();
    final middle = samples.length ~/ 2;
    return samples.length.isOdd
        ? samples[middle]
        : ((samples[middle - 1] + samples[middle]) / 2).floor();
  });
}

/// APK changeR interval selection, including its state-dependent 0.5 C band.
int selectNucMap(double fpa, List<int> knots, int current) {
  if (knots.isEmpty || !fpa.isFinite) throw ArgumentError('无效 FPA 温度或 K 图温区');
  for (var i = 1; i < knots.length; i++) {
    if (knots[i - 1] >= knots[i]) throw ArgumentError('K 图温区必须严格递增');
  }
  final t = fpa * 100;
  if (t <= knots.first) return 0;
  if (t >= knots.last) return knots.length - 1;
  for (var upper = 1; upper < knots.length; upper++) {
    if (t < knots[upper]) {
      final candidate = upper - 1;
      if (current == candidate && t - knots[candidate] < 50 ||
          current == upper + 1 && knots[upper] - t < 50) {
        return candidate;
      }
      return upper;
    }
  }
  throw StateError('无法选择 K 图');
}

double _percentile(List<double> sorted, double fraction) {
  final position = (sorted.length - 1) * fraction;
  final lower = position.floor(), upper = position.ceil();
  return sorted[lower] + (sorted[upper] - sorted[lower]) * (position - lower);
}

/// Nominal temperature interval for the runtime JwTab K-map selector.
String fpaMapRangeLabel(int map, List<int> knotsCentiC) {
  if (knotsCentiC.isEmpty || map < 0 || map >= knotsCentiC.length) {
    throw ArgumentError('无效 K 图 FPA 温区');
  }
  String celsius(int centi) =>
      '${(centi / 100).toStringAsFixed(2).replaceFirst(RegExp(r'\.?0+$'), '')}°C';
  if (knotsCentiC.length == 1) return '全部 FPA 温度';
  if (map == 0) return '≤ ${celsius(knotsCentiC.first)}';
  if (map == knotsCentiC.length - 1) {
    return '≥ ${celsius(knotsCentiC[map - 1])}';
  }
  return '${celsius(knotsCentiC[map - 1])} 至 ${celsius(knotsCentiC[map])}';
}

/// Python auto_display_range: 2/98 percentiles, reflected median noise floor,
/// and 15% headroom. Uniform-field noise must not fill the contrast range.
(double, double) nucDisplayRange(
  List<double> values, {
  int width = 120,
  int height = 90,
}) {
  if (width < 1 || height < 1 || values.length != width * height) {
    throw ArgumentError('预览尺寸无效');
  }
  int reflect(int i, int length) => length == 1
      ? 0
      : i < 0
      ? -i
      : i >= length
      ? 2 * length - i - 2
      : i;
  final residual = List<double>.generate(values.length, (i) {
    final neighbors = <double>[];
    for (var dy = -1; dy <= 1; dy++) {
      for (var dx = -1; dx <= 1; dx++) {
        neighbors.add(
          values[reflect(i ~/ width + dy, height) * width +
              reflect(i % width + dx, width)],
        );
      }
    }
    neighbors.sort();
    return values[i] - neighbors[4];
  })..sort();
  final center = _percentile(residual, .5);
  final deviations = residual.map((v) => (v - center).abs()).toList()..sort();
  final sorted = List<double>.of(values)..sort();
  final low = _percentile(sorted, .02), high = _percentile(sorted, .98);
  final span = math.max(
    1.0,
    math.max(high - low, 12 * 1.4826 * _percentile(deviations, .5)),
  );
  final padding = (span - (high - low)) / 2 + .15 * span;
  return (low - padding, high + padding);
}

class NucPreviewFrame {
  NucPreviewFrame(
    this.planes,
    this.low,
    this.high,
    this.fpa,
    this.map,
    this.number,
  );

  /// New gain, device current gain, unity gain; same source and shutter reference.
  final List<List<double>> planes;
  final double low, high, fpa;
  final int map, number;
}

NucPreviewFrame compareNucFrame(
  SensorFrame frame,
  List<int> reference,
  List<int> gains,
  Uint8List baseline,
  List<int> knots,
  int current,
  int number,
) {
  validateRegion(baseline, knots.length);
  final fpa =
      (0x142837a0 -
          ByteData.sublistView(frame.parameters).getInt16(22, Endian.little) *
              18181.8) /
      1000000;
  final map = selectNucMap(fpa, knots, current);
  final data = ByteData.sublistView(baseline);
  final currentGains = List<int>.generate(
    visiblePixels,
    (i) => data.getUint16(map * mapBytes + (240 + i) * 2, Endian.little),
  );
  final source = frame.pixels.sublist(240);
  final planes = [gains, currentGains, List<int>.filled(visiblePixels, 8192)]
      .map(
        (k) => applyNuc(source, reference, k).map((v) => v.toDouble()).toList(),
      )
      .toList();
  final ranges = planes.map(nucDisplayRange).toList();
  return NucPreviewFrame(
    planes,
    ranges.map((r) => r.$1).reduce(math.min),
    ranges.map((r) => r.$2).reduce(math.max),
    fpa,
    map,
    number,
  );
}
