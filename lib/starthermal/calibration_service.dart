import '../logging/app_log_service.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'calibration_math.dart';
import 'nuc_preview.dart';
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

/// A historical, complete K-region snapshot discovered on local storage.
/// [restorable] is true only when its saved identity, map count, size, and
/// digest match the connected module and the file currently on disk.
class CalibrationBackupEntry {
  const CalibrationBackupEntry({
    required this.file,
    required this.savedAt,
    required this.modifiedAt,
    required this.operation,
    required this.state,
    required this.serial,
    required this.identity,
    required this.mapCount,
    required this.bytes,
    required this.sha256,
    required this.restorable,
    required this.unavailableReason,
  });

  final File file;
  final DateTime savedAt;
  final DateTime modifiedAt;
  final String operation;
  final String state;
  final String? serial;
  final String? identity;
  final int? mapCount;
  final int bytes;
  final String? sha256;
  final bool restorable;
  final String? unavailableReason;

  String get path => file.path;
  String get fileName =>
      file.uri.pathSegments.isEmpty ? file.path : file.uri.pathSegments.last;
}

/// Sensor protocol and durable, verified K transactions. No serial reconnects
/// and no automatic retries of uncertain persistent writes.
class StarThermalCalibration {
  StarThermalCalibration({
    required this.usb,
    required this.directory,
    this.historyDirectory,
    required this.serial,
    required this.baud,
    required this.onProgress,
    Future<void> Function(Duration)? delay,
  }) : delay = delay ?? Future<void>.delayed;
  final RawUsbTransport usb;
  final Directory directory;

  /// Device-specific parent containing all timestamped calibration sessions.
  /// Tests and one-off callers may omit it to keep history local to [directory].
  final Directory? historyDirectory;
  final String serial;
  final int baud;
  final void Function(String, double?) onProgress;
  final Future<void> Function(Duration) delay;
  Uint8List? baseline, identity;
  int mapCount = 0;
  List<int> fpaKnotsCentiC = const [];
  String? lastRecoveryPath;
  bool cancelled = false, writing = false, writeUnverified = false;
  bool previewing = false, previewRecoveryRequired = false;
  int _cleanupDepth = 0;
  String? backupPath;
  void cancel() {
    if (!writing) cancelled = true;
  }

  void resetCancellation() {
    cancelled = false;
  }

  void _check() {
    if (!usb.ready) throw UsbBridgeException('会话已退出或设备断开');
    if (cancelled && !writing && _cleanupDepth == 0) {
      throw CalibrationCancelled();
    }
  }

  Future<void> command(String command) => AppLog.run(
    'device.starthermal.calibration.command',
    'command $command',
    () async {
      _check();
      await usb.bulkWrite(Uint8List.fromList(ascii.encode(command)));
    },
  );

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

  Future<void> initialize() => AppLog.run(
    'device.starthermal.calibration.initialize',
    'initialize',
    () async {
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
      final knotBytes = await readPage(0x01e7, mapCount * 2);
      final knotData = ByteData.sublistView(knotBytes);
      fpaKnotsCentiC = List<int>.generate(
        mapCount,
        (i) => knotData.getInt16(i * 2, Endian.little),
      );
      if (fpaKnotsCentiC
          .asMap()
          .entries
          .skip(1)
          .any((entry) => fpaKnotsCentiC[entry.key - 1] >= entry.value)) {
        throw StateError('模组 FPA 温区数据无效，停止校准');
      }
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
    },
  );

  Future<void> _saveBackup() async {
    var file = File('${directory.path}/k-original.bin');
    if (await file.exists()) {
      file = File(
        '${directory.path}/k-original-${DateTime.now().microsecondsSinceEpoch}.bin',
      );
    }
    final bytes = baseline!;
    await _writeDurableFile(file, bytes);
    backupPath = file.path;
    await saveReport('backup', {
      'serial': serial,
      'identity': base64Encode(identity!),
      'mapCount': mapCount,
      'fpaKnotsCentiC': fpaKnotsCentiC,
      'bytes': bytes.length,
      'sha256': sha256.convert(bytes).toString(),
    });
  }

  Future<Map<String, dynamic>?> _readJsonMap(File file) async {
    try {
      if (!await file.exists()) return null;
      final value = jsonDecode(await file.readAsString());
      if (value is! Map) return null;
      return value.cast<String, dynamic>();
    } catch (_) {
      return null;
    }
  }

  Future<List<CalibrationBackupEntry>> listHistoricalBackups() async {
    _check();
    final root = historyDirectory ?? directory;
    if (!await root.exists()) return const [];
    final entries = <CalibrationBackupEntry>[];
    await _scanBackupFolder(root, entries);
    await for (final entity in root.list(followLinks: false)) {
      if (entity is Directory && entity.path != root.path) {
        await _scanBackupFolder(entity, entries);
      }
    }
    entries.sort((a, b) => b.savedAt.compareTo(a.savedAt));
    return entries;
  }

  Future<void> _scanBackupFolder(
    Directory folder,
    List<CalibrationBackupEntry> output,
  ) async {
    final backupReport = await _readJsonMap(File('${folder.path}/backup.json'));
    await for (final entity in folder.list(followLinks: false)) {
      if (entity is File &&
          RegExp(
            r'^k-original(?:-\d+)?\.bin$',
          ).hasMatch(entity.uri.pathSegments.last)) {
        await _addBackupEntry(
          file: entity,
          metadata: backupReport,
          fallbackMetadata: backupReport,
          operation: 'initial-backup',
          state: 'backup',
          output: output,
        );
      } else if (entity is File &&
          RegExp(r'^\d+-before\.bin$').hasMatch(entity.uri.pathSegments.last)) {
        final transaction = entity.uri.pathSegments.last.replaceFirst(
          '-before.bin',
          '',
        );
        final report = await _readJsonMap(
          File('${folder.path}/$transaction.json'),
        );
        await _addBackupEntry(
          file: entity,
          metadata: report,
          fallbackMetadata: backupReport,
          operation: 'legacy-transaction',
          state: report?['state']?.toString() ?? 'legacy',
          output: output,
        );
      } else if (entity is Directory &&
          entity.uri.pathSegments.last == 'recovery') {
        await for (final recovery in entity.list(followLinks: false)) {
          if (recovery is! Directory) continue;
          final file = File('${recovery.path}/before-region.bin');
          final prepared = await _readJsonMap(
            File('${recovery.path}/manifest-prepared.json'),
          );
          final outcome =
              await _readJsonMap(
                File('${recovery.path}/manifest-unverified.json'),
              ) ??
              await _readJsonMap(
                File('${recovery.path}/manifest-rolled-back.json'),
              ) ??
              await _readJsonMap(
                File('${recovery.path}/manifest-verified.json'),
              );
          final manifest = <String, dynamic>{...?prepared, ...?outcome};
          if (prepared?['createdUtc'] != null) {
            manifest['createdUtc'] = prepared!['createdUtc'];
          }
          var state = 'prepared';
          for (final candidate in ['unverified', 'rolled-back', 'verified']) {
            if (await File(
              '${recovery.path}/manifest-$candidate.json',
            ).exists()) {
              state = candidate;
              break;
            }
          }
          if (await file.exists()) {
            await _addBackupEntry(
              file: file,
              metadata: manifest.isEmpty ? null : manifest,
              fallbackMetadata: backupReport,
              operation: manifest['operation']?.toString() ?? 'transaction',
              state: state,
              output: output,
            );
          }
        }
      }
    }
  }

  Future<void> _addBackupEntry({
    required File file,
    required Map<String, dynamic>? metadata,
    required Map<String, dynamic>? fallbackMetadata,
    required String operation,
    required String state,
    required List<CalibrationBackupEntry> output,
  }) async {
    final stat = await file.stat();
    final savedAt =
        DateTime.tryParse(
          metadata?['createdUtc']?.toString() ?? '',
        )?.toLocal() ??
        stat.modified;
    final serialValue = metadata?['serial'] ?? fallbackMetadata?['serial'];
    final identityValue =
        metadata?['identity'] ?? fallbackMetadata?['identity'];
    final countValue = metadata?['mapCount'] ?? fallbackMetadata?['mapCount'];
    final expectedHash =
        (metadata?['sha256'] ??
                metadata?['beforeSha256'] ??
                fallbackMetadata?['sha256'])
            ?.toString()
            .toLowerCase();
    final actualHash = await sha256.bind(file.openRead()).first;
    final serialMatches = serialValue?.toString() == serial;
    var identityMatches = false;
    if (identityValue is String) {
      try {
        identityMatches = _equal(
          base64Decode(identityValue),
          identity ?? const <int>[],
        );
      } catch (_) {
        identityMatches = false;
      }
    }
    final mapCountMatches = countValue is int && countValue == mapCount;
    final sizeMatches = stat.size == kRegionBytes;
    final hashValid =
        expectedHash != null && expectedHash == actualHash.toString();
    String? reason;
    if (metadata == null && fallbackMetadata == null) {
      reason = '缺少备份清单';
    } else if (!serialMatches) {
      reason = '模组序列号不匹配';
    } else if (!identityMatches) {
      reason = '模组身份不匹配或清单未记录身份';
    } else if (!mapCountMatches) {
      reason = 'K 图数量不匹配';
    } else if (!sizeMatches) {
      reason = '文件长度错误（${stat.size} 字节）';
    } else if (!hashValid) {
      reason = expectedHash == null ? '清单缺少 SHA-256' : '文件 SHA-256 校验失败';
    }
    output.add(
      CalibrationBackupEntry(
        file: file,
        savedAt: savedAt,
        modifiedAt: stat.modified,
        operation: operation,
        state: state,
        serial: serialValue?.toString(),
        identity: identityValue?.toString(),
        mapCount: countValue is int ? countValue : null,
        bytes: stat.size,
        sha256: expectedHash,
        restorable: reason == null,
        unavailableReason: reason,
      ),
    );
  }

  Future<bool> restoreHistoricalBackup(CalibrationBackupEntry backup) =>
      AppLog.run(
        'device.starthermal.calibration.restoreHistoricalBackup',
        'restoreHistoricalBackup',
        () async {
          _check();
          if (writing || writeUnverified) {
            throw StateError('当前存在未核验写入，不能恢复历史备份');
          }
          if (previewing || previewRecoveryRequired) {
            throw StateError('请先停止预览或恢复热像');
          }
          var backupIdentityMatches = false;
          if (backup.identity != null) {
            try {
              backupIdentityMatches = _equal(
                base64Decode(backup.identity!),
                identity ?? const <int>[],
              );
            } catch (_) {
              backupIdentityMatches = false;
            }
          }
          if (!backup.restorable ||
              backup.serial != serial ||
              backup.mapCount != mapCount ||
              !backupIdentityMatches) {
            throw StateError(backup.unavailableReason ?? '历史备份与当前模组不匹配');
          }
          final root = (historyDirectory ?? directory).absolute.path;
          final separator = Platform.pathSeparator;
          final rootPrefix = root.endsWith(separator)
              ? root
              : '$root$separator';
          if (!backup.file.absolute.path.toLowerCase().startsWith(
            rootPrefix.toLowerCase(),
          )) {
            throw StateError('备份文件不在当前设备的本地历史目录中');
          }
          onProgress('读取并校验所选历史 K 区备份', null);
          final restored = await backup.file.readAsBytes();
          validateRegion(restored, mapCount);
          final actualHash = sha256.convert(restored).toString();
          if (restored.length != backup.bytes ||
              backup.sha256 == null ||
              actualHash != backup.sha256) {
            throw StateError('历史备份文件已变化或 SHA-256 校验失败，未写入模组');
          }
          if (_equal(restored, baseline!)) {
            onProgress('所选历史备份与设备当前 K 区一致，无需写入', 1);
            return false;
          }
          await writeVerified(
            Uint8List.fromList(restored),
            'restore-historical-backup',
            recoveryMetadata: {
              'restoredFrom': backup.path,
              'restoredSavedAt': backup.savedAt.toUtc().toIso8601String(),
              'restoredOperation': backup.operation,
              'restoredState': backup.state,
              'restoredSha256': backup.sha256,
            },
          );
          return true;
        },
      );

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

  Future<File> _writeDurableFile(File file, List<int> bytes) async {
    await file.parent.create(recursive: true);
    if (await file.exists()) {
      throw FileSystemException('拒绝覆盖已有校准恢复文件', file.path);
    }
    final temporary = File(
      '${file.path}.tmp-${DateTime.now().microsecondsSinceEpoch}',
    );
    await temporary.writeAsBytes(bytes, flush: true);
    final actual = await temporary.readAsBytes();
    if (actual.length != bytes.length ||
        sha256.convert(actual) != sha256.convert(bytes)) {
      throw FileSystemException('校准恢复文件回读校验失败', file.path);
    }
    return temporary.rename(file.path);
  }

  Future<void> _writeRecoveryManifest(
    Directory folder,
    String state,
    Map<String, dynamic> values,
  ) async {
    final bytes = utf8.encode(
      const JsonEncoder.withIndent('  ').convert({
        'schema': 1,
        'state': state,
        'createdUtc': DateTime.now().toUtc().toIso8601String(),
        ...values,
      }),
    );
    await _writeDurableFile(File('${folder.path}/manifest-$state.json'), bytes);
  }

  Future<Directory> _prepareRecoveryBundle({
    required String transaction,
    required String operation,
    required Uint8List original,
    required Uint8List desired,
    required List<int> changedMaps,
    required Map<String, dynamic> metadata,
  }) async {
    final folder = Directory('${directory.path}/recovery/$transaction');
    await folder.create(recursive: true);
    final beforeFile = await _writeDurableFile(
      File('${folder.path}/before-region.bin'),
      original,
    );
    final desiredFile = await _writeDurableFile(
      File('${folder.path}/desired-region.bin'),
      desired,
    );
    final requested = (metadata['selectedMaps'] as List<dynamic>? ?? const [])
        .whereType<int>()
        .toSet();
    final backupMaps = {...changedMaps, ...requested}.toList()..sort();
    for (final map in backupMaps) {
      if (map < 0 || map >= mapCount) {
        throw ArgumentError('无效恢复 K 图编号：$map');
      }
      final offset = map * mapBytes;
      await _writeDurableFile(
        File('${folder.path}/K${map.toString().padLeft(2, '0')}-before.bin'),
        Uint8List.sublistView(original, offset, offset + mapBytes),
      );
    }
    await _writeDurableFile(
      File('${folder.path}/恢复说明.txt'),
      utf8.encode(
        '星象模组 K 图事务恢复包\n\n'
        'before-region.bin 是写入前完整 K 区（153600 字节）。\n'
        'Kxx-before.bin 是对应 K 图写入前的完整原始数据（22080 字节，小端 uint16，120×92）。\n'
        'manifest-prepared.json 在任何设备写入前保存，记录设备身份、图号与 SHA-256。\n'
        '若存在 manifest-verified.json，表示全区回读校验通过；若存在 manifest-unverified.json，写入结果需核对。\n'
        '恢复前请确认设备序列号与清单一致，并保留此目录内所有文件。\n',
      ),
    );
    await _writeRecoveryManifest(folder, 'prepared', {
      'operation': operation,
      'serial': serial,
      'identity': base64Encode(identity!),
      'mapCount': mapCount,
      'changedMaps': changedMaps,
      'backupMaps': backupMaps,
      'mapBytes': mapBytes,
      'mapEncoding': '120x92 unsigned little-endian 16-bit entries',
      'beforeRegion': beforeFile.path,
      'beforeSha256': sha256.convert(original).toString(),
      'desiredRegion': desiredFile.path,
      'desiredSha256': sha256.convert(desired).toString(),
      'selectedMaps': requested.toList()..sort(),
      ...metadata,
    });
    lastRecoveryPath = folder.path;
    return folder;
  }

  Future<List<SensorFrame>> capture({
    required bool closed,
    required int count,
  }) {
    if (previewing || previewRecoveryRequired) {
      throw StateError('请先停止预览或恢复热像');
    }
    return _capture(closed: closed, count: count);
  }

  Future<List<SensorFrame>> _capture({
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
      await _restoreShutter();
    }
  }

  Future<void> _restoreShutter() async {
    // Repeated stop/exit requests must not interrupt an in-progress cleanup.
    _cleanupDepth++;
    try {
      if (usb.ready) {
        await stopAndDrain();
        await command('ShutterOn=1');
        await delay(const Duration(milliseconds: 390));
      }
    } finally {
      _cleanupDepth--;
    }
  }

  Future<NucReference> captureReference(String name) => AppLog.run(
    'device.starthermal.calibration.captureReference',
    'captureReference',
    () async {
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
    },
  );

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

  /// One foreground operation owns capture, playback and cleanup. Cancellation
  /// is only complete after Stop/drain/open-shutter has finished.
  Future<void> previewNuc({
    required List<int> gains,
    required String settings,
    required void Function(NucPreviewFrame) onFrame,
  }) async {
    _check();
    if (previewing || writing || writeUnverified || previewRecoveryRequired) {
      throw StateError('当前状态不能启动预览，请先结束操作或恢复热像');
    }
    if (gains.length != visiblePixels ||
        gains.any((v) => v < 0 || v >= 0x8000)) {
      throw ArgumentError('请先计算有效的 NUC 增益');
    }
    validateRegion(baseline!, mapCount);
    final previewGains = List<int>.of(gains);
    final currentTables = Uint8List.fromList(baseline!);
    previewing = true;
    try {
      onProgress('采集预览快门参考（12 帧）', null);
      final closed = await _capture(closed: true, count: 12);
      final reference = medianShutterReference(
        closed.map((f) => f.pixels.sublist(240)).toList(),
      );
      String frameSettings(SensorFrame f) {
        final data = ByteData.sublistView(f.parameters);
        return [
          34,
          38,
          42,
          46,
        ].map((o) => data.getInt16(o, Endian.little)).join(',');
      }

      if (closed.any((f) => frameSettings(f) != settings)) {
        throw StateError('快门参考与低温/高温参考的工作参数不同，请重新采集');
      }
      _check();
      onProgress('载入 FPA 温区，准备三路实时对比', null);
      final knots = List<int>.of(fpaKnotsCentiC);
      selectNucMap(0, knots, -1); // Validate before starting the stream.
      await command('StartX=1');
      final parser = SensorFrameParser();
      var lastFrame = DateTime.now();
      var currentMap = -1, number = 0;
      while (true) {
        _check();
        if (DateTime.now().difference(lastFrame).inSeconds >= 30) {
          throw TimeoutException('实时预览连续 30 秒未收到有效开快门帧');
        }
        try {
          final bytes = await usb.bulkRead(4096, timeoutMs: 2000);
          _check();
          for (final frame in parser.add(bytes)) {
            _check();
            if (frame.shutter != 0) continue;
            if (frameSettings(frame) != settings) {
              throw StateError('预览期间工作参数发生变化，请重新采集低温和高温参考');
            }
            lastFrame = DateTime.now();
            final preview = compareNucFrame(
              frame,
              reference,
              previewGains,
              currentTables,
              knots,
              currentMap,
              ++number,
            );
            currentMap = preview.map;
            onFrame(preview);
          }
        } on UsbBridgeException catch (e) {
          if (e.code != 'READ_TIMEOUT') rethrow;
        }
        // Yield even for an immediately completed transport (including fakes).
        await Future<void>.delayed(Duration.zero);
      }
    } on CalibrationCancelled {
      // An explicit stop is a successful operation only after cleanup below.
    } finally {
      try {
        await _restoreShutter();
      } catch (_) {
        previewRecoveryRequired = true;
        rethrow;
      } finally {
        previewing = false;
      }
    }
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

  Future<void> writeVerified(
    Uint8List desired,
    String operation, {
    Map<String, dynamic> recoveryMetadata = const {},
  }) => AppLog.run(
    'device.starthermal.calibration.writeVerified',
    'writeVerified',
    () async {
      if (previewing || previewRecoveryRequired) {
        throw StateError('请先停止预览或恢复热像');
      }
      _check();
      validateRegion(desired, mapCount);
      if (writing || writeUnverified) throw StateError('存在未核验写入，请退出恢复并保留备份');
      if (_equal(desired, baseline!)) throw StateError('没有可写入的变化（零系数不会被标记）');
      onProgress('重新核对模组身份及完整 K 区', null);
      await _validateCurrent();
      final original = Uint8List.fromList(baseline!);
      final transaction = '${DateTime.now().microsecondsSinceEpoch}';
      final beforeFile = File('${directory.path}/$transaction-before.bin');
      await _writeDurableFile(beforeFile, original);
      final desiredFile = File('${directory.path}/$transaction-desired.bin');
      await _writeDurableFile(desiredFile, desired);
      final changedMaps = <int>[];
      for (var map = 0; map < mapCount; map++) {
        final offset = map * mapBytes;
        if (!_equal(
          Uint8List.sublistView(original, offset, offset + mapBytes),
          Uint8List.sublistView(desired, offset, offset + mapBytes),
        )) {
          changedMaps.add(map);
        }
      }
      final recoveryFolder = await _prepareRecoveryBundle(
        transaction: transaction,
        operation: operation,
        original: original,
        desired: desired,
        changedMaps: changedMaps,
        metadata: recoveryMetadata,
      );
      await saveReport(transaction, {
        'operation': operation,
        'state': 'prepared',
        'serial': serial,
        'beforeSha256': sha256.convert(original).toString(),
        'desiredSha256': sha256.convert(desired).toString(),
        'recoveryPath': recoveryFolder.path,
        'changedMaps': changedMaps,
        ...recoveryMetadata,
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
          await _writeRecoveryManifest(recoveryFolder, 'rolled-back', {
            'operation': operation,
            'serial': serial,
            'changedMaps': changedMaps,
            'beforeSha256': sha256.convert(original).toString(),
            'recoveryPath': recoveryFolder.path,
          });
          writeUnverified = false;
          await saveReport(transaction, {
            'operation': operation,
            'state': 'rolledBack',
            'serial': serial,
          });
          throw StateError('写入校验失败，已回滚并核验原 K 区');
        }
        await _writeRecoveryManifest(recoveryFolder, 'verified', {
          'operation': operation,
          'serial': serial,
          'changedMaps': changedMaps,
          'verifiedSha256': sha256.convert(actual).toString(),
          'recoveryPath': recoveryFolder.path,
        });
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
          try {
            await _writeRecoveryManifest(recoveryFolder, 'unverified', {
              'operation': operation,
              'serial': serial,
              'changedMaps': changedMaps,
              'error': '$e',
              'recoveryPath': recoveryFolder.path,
            });
          } catch (_) {
            // The durable prepared manifest and before-region remain recoverable.
          }
          await saveReport('$transaction-failure', {
            'error': '$e',
            'state': 'unverified',
            'serial': serial,
            'recoveryPath': recoveryFolder.path,
          });
          throw StateError('写入结果未核验：$e。备份：$backupPath；未自动重发');
        }
        rethrow;
      } finally {
        writing = false;
      }
    },
  );
}

bool _equal(List<int> a, List<int> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}
