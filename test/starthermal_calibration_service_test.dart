import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:flutter_test/flutter_test.dart';
import 'package:banana_thermal/starthermal/calibration_math.dart';
import 'package:banana_thermal/starthermal/calibration_service.dart';
import 'package:banana_thermal/starthermal/usb_bridge.dart';
import 'package:banana_thermal/starthermal/nuc_preview.dart';

class SensorFake implements RawUsbTransport {
  @override
  bool ready = true;
  final region = Uint8List(kRegionBytes);
  final serial = '12345678901234';
  Uint8List pending = Uint8List(0);
  int? writePage;
  int writes = 0, shortRead = 4096, mapCount = 5;
  bool uncertain = false, corrupt = false, alwaysCorrupt = false;
  int shutter = 0, starts = 0;
  bool failStop = false, previewReadTimeout = false;
  bool changePreviewSettings = false;
  void Function()? onRead;
  Future<void> Function()? beforePageWrite;
  final commands = <String>[];
  SensorFake() {
    final d = ByteData.sublistView(region);
    for (var i = 0; i < kRegionBytes; i += 2) {
      d.setUint16(i, 8192, Endian.little);
    }
  }
  @override
  Future<void> bulkWrite(Uint8List data, {int timeoutMs = 8000}) async {
    if (writePage != null) {
      expect(data.length, 2048);
      final offset = (writePage! - 0x012c) * 2048;
      region.setRange(offset, offset + 2048, data);
      writes++;
      writePage = null;
      if (uncertain) throw UsbBridgeException('WRITE_UNCERTAIN');
      if (alwaysCorrupt || (corrupt && writes == 1)) region[offset] ^= 1;
      return;
    }
    final prefix = ascii.decode(data, allowInvalid: true);
    if (prefix.startsWith('GetArmParam=')) {
      final d = ByteData.sublistView(data);
      final page = d.getUint16(12, Endian.little),
          length = d.getUint16(16, Endian.little);
      if (page == 0x01e9) {
        pending = Uint8List.fromList(ascii.encode(serial));
      } else if (page == 0x01e8) {
        pending = Uint8List.fromList([mapCount, 0]);
      } else if (page == 0x01e7) {
        pending = Uint8List(mapCount * 2);
        for (var i = 0; i < mapCount; i++) {
          ByteData.sublistView(
            pending,
          ).setInt16(i * 2, i * 1000, Endian.little);
        }
      } else {
        expect(length, 51201);
        final offset = [0x012c, 0x0145, 0x015e].indexOf(page) * 51200;
        pending = Uint8List.fromList([
          ...region.sublist(offset, offset + 51200),
          0xa5,
        ]);
      }
    } else if (prefix.startsWith('SaveArmParam=')) {
      await beforePageWrite?.call();
      final d = ByteData.sublistView(data);
      writePage = d.getUint16(13, Endian.little);
      expect(d.getUint16(15, Endian.little), 2048);
    } else {
      commands.add(prefix);
      if (prefix == 'StopX=1' && failStop) {
        throw UsbBridgeException('WRITE_UNCERTAIN');
      }
      if (prefix == 'StopX=1') pending = Uint8List(0);
      if (prefix == 'ShutterOff=1') shutter = 1;
      if (prefix == 'ShutterOn=1') shutter = 0;
      if (prefix == 'StartX=1') {
        starts++;
        final raw = Uint8List(22320);
        final d = ByteData.sublistView(raw);
        raw[0] = 0x55;
        raw[1] = 0xaa;
        raw[4] = 120;
        raw[6] = 92;
        d.setInt16(24, shutter, Endian.little);
        if (starts > 1 && changePreviewSettings) {
          d.setInt16(34, 1, Endian.little);
        }
        for (var i = 0; i < sensorPixels; i++) {
          d.setInt16(240 + 2 * i, shutter == 1 ? -201 : -101, Endian.little);
        }
        pending = Uint8List.fromList([for (var i = 0; i < 100; i++) ...raw]);
      }
    }
  }

  @override
  Future<Uint8List> bulkRead(int length, {int timeoutMs = 8000}) async {
    onRead?.call();
    if (!ready) throw UsbBridgeException('DISCONNECTED');
    if (starts > 1 && previewReadTimeout && commands.last == 'StartX=1') {
      previewReadTimeout = false;
      throw UsbBridgeException('READ_TIMEOUT');
    }
    expect(length, inInclusiveRange(1, 4096));
    if (pending.isEmpty) throw UsbBridgeException('READ_TIMEOUT');
    final n = length.clamp(1, shortRead).clamp(1, pending.length);
    final value = Uint8List.sublistView(pending, 0, n);
    pending = Uint8List.sublistView(pending, n);
    return value;
  }
}

void main() {
  late Directory dir;
  late SensorFake sensor;
  late StarThermalCalibration service;
  setUp(() async {
    dir = await Directory.systemTemp.createTemp('star-calibration-test-');
    sensor = SensorFake();
    service = StarThermalCalibration(
      usb: sensor,
      directory: dir,
      serial: sensor.serial,
      baud: 115200,
      onProgress: (_, _) {},
      delay: (_) async {},
    );
    await service.initialize();
  });
  tearDown(() async => dir.delete(recursive: true));

  test(
    'full durable backup and 51201-byte page preserve trailer under short reads',
    () async {
      expect(await File(service.backupPath!).readAsBytes(), sensor.region);
      sensor.shortRead = 37;
      final page = await service.readPage(0x012c, 51201);
      expect(page.length, 51201);
      expect(page.last, 0xa5);
    },
  );
  test(
    'changed block write preserves other maps and tail and verifies all pages',
    () async {
      final before = Uint8List.fromList(sensor.region);
      final desired = markBadPixels(before, 5, [500]);
      await service.writeVerified(desired, 'test');
      expect(sensor.region, desired);
      expect(service.baseline, desired);
      expect(service.writeUnverified, false);
      expect(sensor.writes, 5);
      expect(await File(service.backupPath!).readAsBytes(), before);
    },
  );
  test(
    'backup progress counts all pages with short reads before saving',
    () async {
      sensor.shortRead = 701;
      final counts = <double>[];
      final messages = <String>[];
      final backup = StarThermalCalibration(
        usb: sensor,
        directory: dir,
        serial: sensor.serial,
        baud: 115200,
        delay: (_) async {},
        onProgress: (message, progress) {
          messages.add(message);
          if (message.startsWith('读取原始备份')) counts.add(progress!);
        },
      );
      await backup.initialize();
      expect(counts, isNotEmpty);
      expect(counts.last, 1);
      for (var i = 1; i < counts.length; i++) {
        expect(counts[i], greaterThanOrEqualTo(counts[i - 1]));
      }
      final saving = messages.indexOf('保存备份并校验磁盘文件');
      expect(
        saving,
        greaterThan(messages.indexOf('读取原始备份：153600 / 153600 字节')),
      );
      expect(messages.last, contains('已备份'));
      expect(await File(backup.backupPath!).readAsBytes(), sensor.region);
      expect(sensor.writes, 0);
    },
  );
  test(
    'history lists checked snapshots and restores through a new transaction',
    () async {
      final original = Uint8List.fromList(sensor.region);
      final changed = markBadPixels(original, sensor.mapCount, [500]);
      await service.writeVerified(changed, 'mark-bad-pixels');

      final history = await service.listHistoricalBackups();
      final initial = history.firstWhere(
        (entry) => entry.operation == 'initial-backup',
      );
      expect(initial.restorable, isTrue);
      expect(initial.serial, sensor.serial);
      expect(initial.mapCount, sensor.mapCount);
      expect(initial.bytes, kRegionBytes);
      expect(initial.savedAt, isA<DateTime>());
      expect(initial.modifiedAt, isA<DateTime>());

      expect(await service.restoreHistoricalBackup(initial), isTrue);
      expect(sensor.region, original);
      expect(service.baseline, original);
      expect(service.writeUnverified, isFalse);
      expect(
        await File(
          '${service.lastRecoveryPath}/manifest-verified.json',
        ).exists(),
        isTrue,
      );
      final manifest =
          jsonDecode(
                await File(
                  '${service.lastRecoveryPath}/manifest-prepared.json',
                ).readAsString(),
              )
              as Map<String, dynamic>;
      expect(manifest['operation'], 'restore-historical-backup');
      expect(manifest['restoredSha256'], initial.sha256);
    },
  );

  test('history rejects a modified backup before issuing USB writes', () async {
    final history = await service.listHistoricalBackups();
    final initial = history.firstWhere(
      (entry) => entry.operation == 'initial-backup',
    );
    final bytes = await initial.file.readAsBytes();
    bytes[0] ^= 1;
    await initial.file.writeAsBytes(bytes, flush: true);
    final writesBefore = sensor.writes;

    final refreshed = await service.listHistoricalBackups();
    final modified = refreshed.firstWhere(
      (entry) => entry.operation == 'initial-backup',
    );
    expect(modified.restorable, isFalse);
    expect(modified.unavailableReason, '文件 SHA-256 校验失败');
    await expectLater(
      service.restoreHistoricalBackup(modified),
      throwsStateError,
    );
    expect(sensor.writes, writesBefore);
  });
  test('readback mismatch rolls back and verifies original data', () async {
    final original = Uint8List.fromList(sensor.region);
    sensor.corrupt = true;
    await expectLater(
      service.writeVerified(markBadPixels(original, 5, [500]), 'test'),
      throwsStateError,
    );
    expect(sensor.region, original);
    expect(service.writeUnverified, false);
    expect(sensor.writes, greaterThan(5));
  });
  test('failed rollback remains explicitly unverified', () async {
    sensor.alwaysCorrupt = true;
    await expectLater(
      service.writeVerified(markBadPixels(sensor.region, 5, [500]), 'test'),
      throwsStateError,
    );
    expect(service.writeUnverified, true);
  });
  test('uncertain write is not retried or rolled back', () async {
    sensor.uncertain = true;
    await expectLater(
      service.writeVerified(markBadPixels(sensor.region, 5, [500]), 'test'),
      throwsStateError,
    );
    expect(sensor.writes, 1);
    expect(service.writeUnverified, true);
    final recovery = Directory(service.lastRecoveryPath!);
    expect(
      await File('${recovery.path}/before-region.bin').readAsBytes(),
      List.generate(kRegionBytes, (i) => i.isOdd ? 0x20 : 0),
    );
    expect(
      await File('${recovery.path}/K00-before.bin').readAsBytes(),
      List.generate(mapBytes, (i) => i.isOdd ? 0x20 : 0),
    );
    expect(
      await File('${recovery.path}/manifest-prepared.json').exists(),
      true,
    );
    expect(
      await File('${recovery.path}/manifest-unverified.json').exists(),
      true,
    );
    await expectLater(
      service.writeVerified(markBadPixels(sensor.region, 5, [501]), 'test'),
      throwsStateError,
    );
    expect(sensor.writes, 1);
  });

  test(
    'batched K writes durably save complete region and independent map backups',
    () async {
      final original = Uint8List.fromList(sensor.region);
      var desired = Uint8List.fromList(original);
      desired = replaceGainMap(
        desired,
        5,
        1,
        List.filled(visiblePixels, 12000),
      );
      desired = replaceGainMap(desired, 5, 3, List.filled(visiblePixels, 9000));
      sensor.beforePageWrite = () async {
        final folder = Directory(service.lastRecoveryPath!);
        expect(
          await File('${folder.path}/manifest-prepared.json').exists(),
          true,
        );
        expect(
          await File('${folder.path}/before-region.bin').length(),
          kRegionBytes,
        );
        expect(await File('${folder.path}/K01-before.bin').length(), mapBytes);
        expect(await File('${folder.path}/K03-before.bin').length(), mapBytes);
      };
      await service.writeVerified(
        desired,
        'nuc-maps-1-3',
        recoveryMetadata: {
          'selectedMaps': [1, 3],
        },
      );
      final folder = Directory(service.lastRecoveryPath!);
      expect(
        await File('${folder.path}/before-region.bin').readAsBytes(),
        original,
      );
      expect(
        await File('${folder.path}/desired-region.bin').readAsBytes(),
        desired,
      );
      for (final map in [1, 3]) {
        final offset = map * mapBytes;
        expect(
          await File(
            '${folder.path}/K${map.toString().padLeft(2, '0')}-before.bin',
          ).readAsBytes(),
          original.sublist(offset, offset + mapBytes),
        );
      }
      final manifest =
          jsonDecode(
                await File(
                  '${folder.path}/manifest-prepared.json',
                ).readAsString(),
              )
              as Map;
      expect(manifest['selectedMaps'], [1, 3]);
      expect(manifest['changedMaps'], [1, 3]);
      expect(
        await File('${folder.path}/manifest-verified.json').exists(),
        true,
      );
      expect(sensor.region, desired);
      expect(service.writeUnverified, false);
    },
  );
  test('changed K baseline or count prevents any write', () async {
    final desired = markBadPixels(sensor.region, 5, [500]);
    sensor.region[10] ^= 1;
    await expectLater(service.writeVerified(desired, 'test'), throwsStateError);
    sensor.region[10] ^= 1;
    sensor.mapCount = 4;
    await expectLater(service.writeVerified(desired, 'test'), throwsStateError);
    expect(sensor.writes, 0);
  });
  test('100-frame raw reference acquisition and cleanup', () async {
    final reference = await service.captureReference('low');
    expect(reference.mean, List.filled(10800, -101));
    expect(reference.frameMeans.length, 100);
    expect(sensor.commands.last, 'ShutterOn=1');
  });
  test('cancelled acquisition performs shutter and stream cleanup', () async {
    late StarThermalCalibration cancelling;
    cancelling = StarThermalCalibration(
      usb: sensor,
      directory: dir,
      serial: sensor.serial,
      baud: 115200,
      delay: (_) async {},
      onProgress: (_, progress) {
        if (progress != null && progress >= 3 / 24) cancelling.cancel();
      },
    );
    await expectLater(
      cancelling.capture(closed: true, count: 24),
      throwsA(isA<CalibrationCancelled>()),
    );
    expect(sensor.writes, 0);
    expect(sensor.commands, contains('ShutterOff=1'));
    expect(sensor.commands.last, 'ShutterOn=1');
    expect(sensor.pending, isEmpty);
  });

  test('foreign module identity prevents calibration initialization', () async {
    final foreign = StarThermalCalibration(
      usb: sensor,
      directory: dir,
      serial: '99999999999999',
      baud: 2000000,
      delay: (_) async {},
      onProgress: (_, _) {},
    );
    await expectLater(foreign.initialize(), throwsStateError);
    expect(sensor.writes, 0);
  });

  test('NUC references with changed integration are rejected', () {
    final low = NucReference(List.filled(10800, 100), {'1,2,3,4'}, [100]);
    final high = NucReference(List.filled(10800, 200), {'2,2,3,4'}, [200]);
    expect(() => service.calculateNuc(low, high), throwsStateError);
  });

  test(
    'live preview uses short reads, tolerates a late IN and stops without persistent writes',
    () async {
      sensor.shortRead = 701;
      sensor.previewReadTimeout = true;
      final frames = <NucPreviewFrame>[];
      await service.previewNuc(
        gains: List.filled(visiblePixels, 16384),
        settings: '0,0,0,0',
        onFrame: (frame) {
          frames.add(frame);
          if (frames.length == 3) service.cancel();
        },
      );
      expect(frames.map((f) => f.number), [1, 2, 3]);
      expect(frames.first.planes[0].first, -1);
      expect(frames.first.planes[1].first, -101);
      expect(frames.first.planes[1], frames.first.planes[2]);
      expect(sensor.commands.last, 'ShutterOn=1');
      expect(sensor.pending, isEmpty);
      expect(sensor.writes, 0);
      expect(service.previewing, false);
      expect(service.previewRecoveryRequired, false);
      service.resetCancellation();
      await service.previewNuc(
        gains: List.filled(visiblePixels, 8192),
        settings: '0,0,0,0',
        onFrame: (_) => service.cancel(),
      );
      expect(service.previewing, false);
      expect(sensor.writes, 0);
    },
  );

  test(
    'preview cancellation during shutter acquisition never starts playback',
    () async {
      sensor.onRead = () {
        if (sensor.starts == 1) service.cancel();
      };
      await service.previewNuc(
        gains: List.filled(visiblePixels, 8192),
        settings: '0,0,0,0',
        onFrame: (_) => fail('cancelled preview emitted a frame'),
      );
      expect(sensor.starts, 1);
      expect(sensor.shutter, 0);
      expect(sensor.pending, isEmpty);
      expect(service.previewing, false);
    },
  );

  test(
    'preview rejects concurrent captures and writes until cleanup finishes',
    () async {
      final attemptedWrites = <Future<void>>[];
      await service.previewNuc(
        gains: List.filled(visiblePixels, 8192),
        settings: '0,0,0,0',
        onFrame: (_) {
          expect(
            () => service.capture(closed: false, count: 1),
            throwsStateError,
          );
          attemptedWrites.add(
            expectLater(
              service.writeVerified(
                markBadPixels(sensor.region, 5, [500]),
                'conflict',
              ),
              throwsStateError,
            ),
          );
          service.cancel();
        },
      );
      await Future.wait(attemptedWrites);
      expect(sensor.writes, 0);
    },
  );

  test(
    'cleanup failure blocks subsequent preview and writes pending recovery',
    () async {
      await expectLater(
        service.previewNuc(
          gains: List.filled(visiblePixels, 8192),
          settings: '0,0,0,0',
          onFrame: (_) {
            sensor.failStop = true;
            service.cancel();
          },
        ),
        throwsA(isA<UsbBridgeException>()),
      );
      expect(service.previewRecoveryRequired, true);
      expect(service.previewing, false);
      service.resetCancellation();
      await expectLater(
        service.previewNuc(
          gains: List.filled(visiblePixels, 8192),
          settings: '0,0,0,0',
          onFrame: (_) {},
        ),
        throwsStateError,
      );
      await expectLater(
        service.writeVerified(
          markBadPixels(sensor.region, 5, [500]),
          'after-failure',
        ),
        throwsStateError,
      );
      expect(sensor.writes, 0);
    },
  );

  test(
    'disconnect during live read releases preview and does not send cleanup to a new session',
    () async {
      sensor.onRead = () {
        if (sensor.starts == 2) sensor.ready = false;
      };
      await expectLater(
        service.previewNuc(
          gains: List.filled(visiblePixels, 8192),
          settings: '0,0,0,0',
          onFrame: (_) => fail('disconnected'),
        ),
        throwsA(isA<UsbBridgeException>()),
      );
      expect(service.previewing, false);
      expect(sensor.commands.last, 'StartX=1');
      expect(sensor.writes, 0);
    },
  );

  test(
    'changed frame settings abort comparison and restore open shutter',
    () async {
      sensor.changePreviewSettings = true;
      await expectLater(
        service.previewNuc(
          gains: List.filled(visiblePixels, 8192),
          settings: '0,0,0,0',
          onFrame: (_) => fail('invalid comparison'),
        ),
        throwsStateError,
      );
      expect(sensor.commands.last, 'ShutterOn=1');
      expect(sensor.pending, isEmpty);
      expect(sensor.writes, 0);
    },
  );
}
