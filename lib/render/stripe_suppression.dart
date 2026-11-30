import 'dart:typed_data';

/// Removes narrow fixed row and column offsets from a thermal display field.
///
/// The thresholds match the device-side display correction: source temperatures
/// are in Celsius here, so 64 centi-degrees and 2 centi-degrees become 0.64 °C
/// and 0.02 °C. The input is never modified, allowing measurement data to stay
/// independent from the display correction.
Float32List suppressThermalStripes({
  required Float32List source,
  required int width,
  required int height,
  double maxCorrectionC = 0.64,
  double deadbandC = 0.02,
}) {
  if (width <= 0 || height <= 0 || source.length != width * height) {
    throw ArgumentError('Thermal field dimensions do not match its data.');
  }
  if (!maxCorrectionC.isFinite ||
      !deadbandC.isFinite ||
      maxCorrectionC <= 0 ||
      deadbandC < 0) {
    throw ArgumentError('Stripe correction thresholds are invalid.');
  }

  final columnMeans = Float64List(width);
  final rowMeans = Float64List(height);
  final columnCounts = Int32List(width);
  final rowCounts = Int32List(height);

  for (var y = 0; y < height; y++) {
    final rowOffset = y * width;
    var rowSum = 0.0;
    for (var x = 0; x < width; x++) {
      final value = source[rowOffset + x];
      if (!value.isFinite) continue;
      rowSum += value;
      rowCounts[y]++;
      columnMeans[x] += value;
      columnCounts[x]++;
    }
    if (rowCounts[y] > 0) rowMeans[y] = rowSum / rowCounts[y];
  }
  for (var x = 0; x < width; x++) {
    if (columnCounts[x] > 0) columnMeans[x] /= columnCounts[x];
  }

  final columnOffsets = Float64List(width);
  final rowOffsets = Float64List(height);
  final medianWindow = Float64List(5);
  for (var x = 0; x < width; x++) {
    columnOffsets[x] = _offsetFromLocalMedian(
      columnMeans,
      columnCounts,
      x,
      maxCorrectionC,
      deadbandC,
      medianWindow,
    );
  }
  for (var y = 0; y < height; y++) {
    rowOffsets[y] = _offsetFromLocalMedian(
      rowMeans,
      rowCounts,
      y,
      maxCorrectionC,
      deadbandC,
      medianWindow,
    );
  }

  final corrected = Float32List(source.length);
  for (var y = 0; y < height; y++) {
    final rowOffset = y * width;
    for (var x = 0; x < width; x++) {
      final index = rowOffset + x;
      final value = source[index];
      corrected[index] = value.isFinite
          ? value + columnOffsets[x] + rowOffsets[y]
          : value;
    }
  }
  return corrected;
}

double _offsetFromLocalMedian(
  Float64List means,
  Int32List counts,
  int index,
  double maxCorrectionC,
  double deadbandC,
  Float64List medianWindow,
) {
  if (counts[index] == 0) return 0;
  for (var i = 0; i < medianWindow.length; i++) {
    final position = (index + i - 2).clamp(0, means.length - 1);
    medianWindow[i] = counts[position] == 0 ? means[index] : means[position];
  }
  medianWindow.sort();
  var delta = means[index] - medianWindow[2];
  if (delta.abs() < deadbandC) return 0;
  delta = delta.clamp(-maxCorrectionC, maxCorrectionC);
  return -delta;
}
