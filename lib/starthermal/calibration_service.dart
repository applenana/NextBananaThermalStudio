import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'calibration_math.dart';
import 'usb_bridge.dart';

class CalibrationCancelled implements Exception {
  @override
  String toString() => '已取消采集';
}

class NucReference {
  NucReference(this.mean, this.settings, this.frameMeans);
  final List<int> mean;
  final Set<String> settings;
  final List<double> frameMeans;
  double get average => mean.reduce((a, b) => a + b) / mean.length;
}

/// Sensor protocol and durable, verified K transactions. No serial reconnects
/// and no automatic retries of uncertain persistent writes.
class StarThermalCalibration {
  StarThermalCalibration({
    required this.usb,
    required this.directory,
    required this.serial,
    required this.baud,
    required this.onProgress,
    Future<void> Function(Duration)? delay,
  }) : delay = delay ?? Future<void>.delayed;
  final RawUsbTransport usb;
  final Directory directory;
  final String serial;
  final int baud;
  final void Function(String, double?) onProgress;
  final Future<void> Function(Duration) delay;
  Uint8List? baseline, identity;
  int mapCount = 0;
  bool cancelled = false, writing = false, writeUnverified = false;
  String? backupPath;
  void cancel() {
    if (!writing) cancelled = true;
  }

  void resetCancellation() {
    cancelled = false;
  }

  void _check() {
    if (!usb.ready) throw UsbBridgeException('会话已退出或设备断开');
    if (cancelled && !writing) throw CalibrationCancelled();
  }

  Future<void> command(String command) async {
    _check();
    await usb.bulkWrite(Uint8List.fromList(ascii.encode(command)));
  }

  static Uint8List pageCommand(String prefix, List<int> words) {
    final bytes = Uint8List(prefix.length + words.length * 2);
    bytes.setAll(0, ascii.encode(prefix));
    final data = ByteData.sublistView(bytes);
    for (var i = 0; i < words.length; i++) {
      data.setUint16(prefix.length + i * 2, words[i], Endian.little);
    }
    return bytes;
  }

  Future<Uint8List> readPage(
    int page,
    int length, {
    void Function(int)? onBytes,
  }) async {
    _check();
    await usb.bulkWrite(pageCommand('GetArmParam=', [page, 0, length]));
    final output = BytesBuilder(copy: false);
    final deadline = DateTime.now().add(
      Duration(seconds: 30 + (length * 30 / baud).ceil()),
    );
    while (output.length < length) {
      _check();
      if (DateTime.now().isAfter(deadline)) throw TimeoutException('读取校准页超时');
      try {
        output.add(await usb.bulkRead((length - output.length).clamp(1, 4096)));
        onBytes?.call(output.length);
      } on UsbBridgeException catch (e) {
        if (e.code != 'READ_TIMEOUT') rethrow;
        // The firmware retains the pending IN; the next read takes its result.
      }
    }
    return output.takeBytes();
  }

  Future<void> stopAndDrain() async {
    await command('StopX=1');
    await delay(const Duration(milliseconds: 100));
    await command('StopX=1');
    final deadline = DateTime.now().add(const Duration(seconds: 20));
    while (DateTime.now().isBefore(deadline)) {
      _check();
      try {
        if ((await usb.bulkRead(4096, timeoutMs: 200)).isEmpty) return;
      } on UsbBridgeException catch (e) {
        if (e.code == 'READ_TIMEOUT') return;
        rethrow;
      }
    }
    throw TimeoutException('残帧清理超时');
  }

  Future<Uint8List> readRegion({void Function(int, int)? onBytes}) async {
    await stopAndDrain();
    final out = BytesBuilder(copy: false);
    for (final page in [0x012c, 0x0145, 0x015e]) {
      final bytes = await readPage(
        page,
        51201,
        onBytes: (count) =>
            onBytes?.call(out.length + count.clamp(0, 51200), kRegionBytes),
      );
      out.add(Uint8List.sublistView(bytes, 0, 51200));
    }
    return out.takeBytes();
  }

  Future<void> initialize() async {
    onProgress('核对模组身份及 K 图数量', null);
    identity = await readPage(0x01e9, 14);
    final actual = ascii
        .decode(identity!, allowInvalid: true)
        .replaceAll('\u0000', '')
        .trim();
    if (actual.isEmpty || actual != serial) {
      throw StateError('模组序列号与连接信息不符，停止校准');
    }
    mapCount = ByteData.sublistView(
      await readPage(0x01e8, 2),
    ).getInt16(0, Endian.little);
    if (mapCount < 1 || mapCount > 6) throw StateError('不支持的 K 图数：$mapCount');
    onProgress('读取模组原始 K 区备份', 0);
    baseline = await readRegion(
      onBytes: (received, total) =>
          onProgress('读取原始备份：$received / $total 字节', received / total),
    );
    validateRegion(baseline!, mapCount);
    await directory.create(recursive: true);
    onProgress('保存备份并校验磁盘文件', null);
    await _saveBackup();
    onProgress('已备份 $mapCount 张 K 图，可以采集', 1);
  }

  Future<void> _saveBackup() async {
    final file = File('${directory.path}/k-original.bin');
    final bytes = baseline!;
    await file.writeAsBytes(bytes, flush: true);
    if (sha256.convert(await file.readAsBytes()) != sha256.convert(bytes)) {
      throw FileSystemException('备份回读校验失败', file.path);
    }
    backupPath = file.path;
    await saveReport('backup', {
      'serial': serial,
      'identity': base64Encode(identity!),
      'mapCount': mapCount,
      'bytes': bytes.length,
      'sha256': sha256.convert(bytes).toString(),
    });
  }

  Future<void> saveReport(String name, Map<String, dynamic> values) =>
      File('${directory.path}/$name.json')
          .writeAsString(
            const JsonEncoder.withIndent('  ').convert({
              'schema': 1,
              'createdUtc': DateTime.now().toUtc().toIso8601String(),
              ...values,
            }),
            flush: true,
          )
          .then((_) {});

  Future<List<SensorFrame>> capture({
    required bool closed,
    required int count,
  }) async {
    _check();
    final parser = SensorFrameParser();
    final frames = <SensorFrame>[];
    final deadline = DateTime.now().add(
      Duration(seconds: 60 + (count * 22320 * 30 / baud).ceil()),
    );
    var lastFrame = DateTime.now();
    try {
      await stopAndDrain();
      await command(closed ? 'ShutterOff=1' : 'ShutterOn=1');
      await delay(Duration(milliseconds: closed ? 300 : 390));
      await command('StartX=1');
      while (frames.length < count) {
        _check();
        if (DateTime.now().isAfter(deadline) ||
            DateTime.now().difference(lastFrame).inSeconds > 30) {
          throw TimeoutException(
            '有效${closed ? '关' : '开'}快门帧不足：${frames.length}/$count',
          );
        }
        try {
          final bytes = await usb.bulkRead(4096, timeoutMs: 2000);
          for (final frame in parser.add(bytes)) {
            if (frame.shutter != (closed ? 1 : 0)) continue;
            frames.add(frame);
            lastFrame = DateTime.now();
            onProgress(
              '采集${closed ? '关' : '开'}快门帧 ${frames.length}/$count',
              frames.length / count,
            );
            if (frames.length == count) break;
          }
        } on UsbBridgeException catch (e) {
          if (e.code != 'READ_TIMEOUT') rethrow;
        }
      }
      return frames;
    } finally {
      // Cleanup does not depend on the acquisition cancellation flag.
      final wasCancelled = cancelled;
      cancelled = false;
      try {
        if (usb.ready) {
          await stopAndDrain();
          await command('ShutterOn=1');
          await delay(const Duration(milliseconds: 390));
        }
      } finally {
        cancelled = wasCancelled;
      }
    }
  }

  Future<NucReference> captureReference(String name) async {
    final frames = await capture(closed: false, count: 100);
    final totals = List<int>.filled(visiblePixels, 0);
    final means = <double>[];
    final settings = <String>{};
    for (final frame in frames) {
      var sum = 0;
      for (var i = 0; i < visiblePixels; i++) {
        totals[i] += frame.pixels[i + 240];
        sum += frame.pixels[i + 240];
      }
      means.add(sum / visiblePixels);
      final d = ByteData.sublistView(frame.parameters);
      settings.add(
        [34, 38, 42, 46].map((o) => d.getInt16(o, Endian.little)).join(','),
      );
    }
    if (settings.length != 1) throw StateError('采集期间积分或工作参数发生变化，请重新采集');
    final reference = NucReference(
      totals.map((v) => v ~/ frames.length).toList(),
      settings,
      means,
    );
    _check();
    await saveReport(name, {
      'mean': reference.mean,
      'frameMeans': means,
      'settings': settings.toList(),
      'frames': 100,
    });
    return reference;
  }

  List<int> calculateNuc(NucReference low, NucReference high) {
    if (low.settings.single != high.settings.single) {
      throw StateError('低温与高温参考的积分或工作参数不同，请重新采集');
    }
    final gains = vendorGainMap(low.mean, high.mean);
    if (gains.any((v) => v >= 0x8000)) {
      throw StateError('归一化增益进入坏点编码范围，请重新检查温度源与参考帧');
    }
    return gains;
  }

  Future<BadPixelDetection> detect({
    bool ignoreExisting = false,
    bool responseCheck = true,
  }) async {
    final frames = await capture(closed: true, count: 24);
    final known = ignoreExisting
        ? <int>{}
        : existingBadPixels(baseline!, mapCount);
    onProgress('分析持续性空间异常', null);
    final pixels = frames.map((f) => f.pixels.toList()).toList();
    var result = await Isolate.run(() => detectBadPixels(pixels, known: known));
    if (responseCheck) {
      final opened = (await capture(
        closed: false,
        count: 24,
      )).map((f) => f.pixels.toList()).toList();
      onProgress('分析开快门响应异常', null);
      final response = await Isolate.run(
        () => detectResponseOutliers(pixels, opened, known: known),
      );
      result = BadPixelDetection(
        {...result.points, ...response.points},
        result.threshold,
        response.preview,
        responseThreshold: response.threshold,
      );
    }
    _check();
    await saveReport('bad-pixels', {
      'points': result.points.toList(),
      'threshold': result.threshold,
      'frames': frames.length,
      'ignoreExisting': ignoreExisting,
      'knownCount': known.length,
      'responseThreshold': result.responseThreshold,
    });
    return result;
  }

  Future<void> _validateCurrent() async {
    await stopAndDrain();
    if (!_equal(await readPage(0x01e9, 14), identity!) ||
        ByteData.sublistView(
              await readPage(0x01e8, 2),
            ).getInt16(0, Endian.little) !=
            mapCount) {
      throw StateError('模组身份或 K 图数已改变，请重新开始');
    }
    if (!_equal(await readRegion(), baseline!)) {
      throw StateError('模组 K 区已变化，请重新采集和审核');
    }
  }

  Future<void> _sendRegion(Uint8List desired, Uint8List original) async {
    await stopAndDrain();
    await delay(const Duration(milliseconds: 300));
    // Send only changed 2048-byte pages, with the complete original tail.
    final offsets = <int>[];
    for (var i = 0; i < desired.length; i += 2048) {
      if (!_equal(
        Uint8List.sublistView(desired, i, i + 2048),
        Uint8List.sublistView(original, i, i + 2048),
      )) {
        offsets.add(i);
      }
    }
    for (var n = 0; n < offsets.length; n++) {
      _check();
      final offset = offsets[n];
      onProgress('写入校准块 ${n + 1}/${offsets.length}', n / offsets.length);
      await usb.bulkWrite(
        pageCommand('SaveArmParam=', [0x012c + offset ~/ 2048, 2048]),
      );
      await delay(const Duration(milliseconds: 300));
      await usb.bulkWrite(
        Uint8List.sublistView(desired, offset, offset + 2048),
      );
      await delay(const Duration(milliseconds: 300));
    }
  }

  Future<void> writeVerified(Uint8List desired, String operation) async {
    _check();
    validateRegion(desired, mapCount);
    if (writing || writeUnverified) throw StateError('存在未核验写入，请退出恢复并保留备份');
    if (_equal(desired, baseline!)) throw StateError('没有可写入的变化（零系数不会被标记）');
    onProgress('重新核对模组身份及完整 K 区', null);
    await _validateCurrent();
    final original = Uint8List.fromList(baseline!);
    final transaction = '${DateTime.now().microsecondsSinceEpoch}';
    final beforeFile = File('${directory.path}/$transaction-before.bin');
    await beforeFile.writeAsBytes(original, flush: true);
    if (!_equal(await beforeFile.readAsBytes(), original)) {
      throw StateError('事务备份回读校验失败');
    }
    await File(
      '${directory.path}/$transaction-desired.bin',
    ).writeAsBytes(desired, flush: true);
    await saveReport(transaction, {
      'operation': operation,
      'state': 'prepared',
      'serial': serial,
      'beforeSha256': sha256.convert(original).toString(),
      'desiredSha256': sha256.convert(desired).toString(),
    });
    _check();
    writing = true;
    writeUnverified = true;
    try {
      await _sendRegion(desired, original);
      onProgress('回读完整 K 区核验', null);
      final actual = await readRegion();
      if (!_equal(actual, desired)) {
        // Only a completed, same-session readback mismatch permits rollback.
        // A timeout/disconnect/USER_EXIT never triggers blind repeated writes.
        if (!_equal(await readPage(0x01e9, 14), identity!)) {
          throw StateError('回读时身份变化，停止写入');
        }
        onProgress('回读不一致，正在恢复原 K 区', null);
        await _sendRegion(original, actual);
        if (!_equal(await readRegion(), original)) {
          throw StateError('回滚无法核验，请保留备份并停止校准');
        }
        writeUnverified = false;
        await saveReport(transaction, {
          'operation': operation,
          'state': 'rolledBack',
          'serial': serial,
        });
        throw StateError('写入校验失败，已回滚并核验原 K 区');
      }
      writeUnverified = false;
      baseline = Uint8List.fromList(desired);
      await saveReport(transaction, {
        'operation': operation,
        'state': 'verified',
        'serial': serial,
        'sha256': sha256.convert(actual).toString(),
      });
      onProgress('写入及完整回读校验通过；退出后刷新设备缓存', 1);
    } catch (e) {
      if (writeUnverified) {
        await saveReport('$transaction-failure', {
          'error': '$e',
          'state': 'unverified',
          'serial': serial,
        });
        throw StateError('写入结果未核验：$e。备份：$backupPath；未自动重发');
      }
      rethrow;
    } finally {
      writing = false;
    }
  }
}

bool _equal(List<int> a, List<int> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}
