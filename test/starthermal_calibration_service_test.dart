import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:flutter_test/flutter_test.dart';
import 'package:banana_thermal/starthermal/calibration_math.dart';
import 'package:banana_thermal/starthermal/calibration_service.dart';
import 'package:banana_thermal/starthermal/usb_bridge.dart';

class SensorFake implements RawUsbTransport {
  @override
  bool ready = true;
  final region = Uint8List(kRegionBytes);
  final serial = '12345678901234';
  Uint8List pending = Uint8List(0);
  int? writePage;
  int writes = 0, shortRead = 4096, mapCount = 5;
  bool uncertain = false, corrupt = false, alwaysCorrupt = false;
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
      } else {
        expect(length, 51201);
        final offset = [0x012c, 0x0145, 0x015e].indexOf(page) * 51200;
        pending = Uint8List.fromList([
          ...region.sublist(offset, offset + 51200),
          0xa5,
        ]);
      }
    } else if (prefix.startsWith('SaveArmParam=')) {
      final d = ByteData.sublistView(data);
      writePage = d.getUint16(13, Endian.little);
      expect(d.getUint16(15, Endian.little), 2048);
    } else {
      commands.add(prefix);
      if (prefix == 'StopX=1') pending = Uint8List(0);
      if (prefix == 'StartX=1') {
        final raw = Uint8List(22320);
        final d = ByteData.sublistView(raw);
        raw[0] = 0x55;
        raw[1] = 0xaa;
        raw[4] = 120;
        raw[6] = 92;
        d.setInt16(
          24,
          commands.contains('ShutterOff=1') ? 1 : 0,
          Endian.little,
        );
        for (var i = 0; i < sensorPixels; i++) {
          d.setInt16(240 + 2 * i, -101, Endian.little);
        }
        pending = Uint8List.fromList([for (var i = 0; i < 100; i++) ...raw]);
      }
    }
  }

  @override
  Future<Uint8List> bulkRead(int length, {int timeoutMs = 8000}) async {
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
    await expectLater(
      service.writeVerified(markBadPixels(sensor.region, 5, [501]), 'test'),
      throwsStateError,
    );
    expect(sensor.writes, 1);
  });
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
}
