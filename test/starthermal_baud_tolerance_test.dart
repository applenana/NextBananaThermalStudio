import 'dart:convert';
import 'dart:typed_data';

import 'package:banana_thermal/starthermal/baud_settings.dart';
import 'package:banana_thermal/starthermal/baud_text_probe.dart';
import 'package:banana_thermal/starthermal/client.dart';
import 'package:banana_thermal/starthermal/controller.dart';
import 'package:banana_thermal/starthermal/protocol.dart';
import 'package:flutter_test/flutter_test.dart';

import 'starthermal_baud_recovery_test.dart' show Wire;

void main() {
  test('tolerance is off by default', () {
    expect(defaultStarThermalBaudTolerance, isFalse);
    final wire = Wire();
    addTearDown(wire.client.close);
    expect(wire.client.tolerateBaud, isFalse);
  });

  test('partial response across packets identifies the exact target', () {
    final probe = BaudTextProbe(921600);
    for (final byte
        in '{"api":"GetBaud","ok":true}\n{"baud":921600,"active":'.codeUnits) {
      probe.add([byte]);
    }
    expect(probe.matches, isTrue);
  });

  for (final text in [
    'some readable text 921600',
    '{"api":"GetBaud","ok":true}\n{"baud":9216000}',
    '{"api":"GetBaud","ok":true}\n{"baud":115200}',
    '{"api":"SetBaud","ok":true}\n{"baud":921600}',
    '{"api":"GetBaud","ok":false}\n{"baud":921600}',
    '{"api":"GetBaud","ok":true}\n{"baud":921600',
    '{"api":"GetBaud","ok":true}\n{"api":"SetBaud","ok":true}\n{"baud":921600}',
  ]) {
    test('unrelated or contradictory text is rejected: $text', () {
      expect((BaudTextProbe(921600)..add(text.codeUnits)).matches, isFalse);
    });
  }

  test(
    'tolerance accepts damaged confirmation but does not certify stability',
    () async {
      final wire = Wire()
        ..tolerateBaud = true
        ..corruptQueries = 100;
      addTearDown(wire.client.close);
      final result = await wire.client.qualifyBaud(921600);
      expect(wire.host, 921600);
      expect(wire.device, 921600);
      expect(result.accepted, isTrue);
      expect(result.tolerated, isTrue);
      expect(result.stable, isFalse);
      expect(wire.commands.where((c) => c.$2 == 'GetSysInfo'), isEmpty);
      expect(wire.logs.join('\n'), contains('未通过完整校验'));
    },
  );

  test('truncated GetBaud response is accepted only with tolerance', () async {
    final wire = Wire()
      ..tolerateBaud = true
      ..partialBaud = true;
    addTearDown(wire.client.close);
    await wire.client.changeBaud(921600);
    expect(wire.device, 921600);
    expect(wire.client.baudConfirmed, isTrue);
  });

  test('readable noise still triggers real device rollback', () async {
    final wire = Wire()
      ..tolerateBaud = true
      ..rawBaudResponse = 'readable 921600\n';
    addTearDown(wire.client.close);
    final result = await wire.client.qualifyBaud(921600);
    expect(result.accepted, isFalse);
    expect(wire.host, 115200);
    expect(wire.device, 115200);
  });

  test(
    'tolerance never disables CRC on ordinary parameter responses',
    () async {
      final wire = Wire()
        ..tolerateBaud = true
        ..corruptQueries = 100
        ..corruptSysInfo = true;
      addTearDown(wire.client.close);
      await wire.client.changeBaud(921600);
      await expectLater(wire.client.once('GetSysInfo'), throwsFormatException);
    },
  );

  test('explicit strict confirmation overrides enabled tolerance', () async {
    final wire = Wire()
      ..tolerateBaud = true
      ..corruptQueries = 100;
    addTearDown(wire.client.close);
    await expectLater(
      wire.client.changeBaud(921600, allowPartial: false),
      throwsA(isA<DeviceApiError>()),
    );
    expect(wire.device, 115200);
    expect(wire.host, 115200);
  });

  test('failed initialization at tolerated baud restores initial rate', () async {
    var host = 115200, device = 115200;
    final beginRates = <int>[];
    final qualifications = <BaudQualification>[];
    late StarThermalController controller;
    void reply(
      String api,
      Map<String, dynamic> object, {
      bool ok = true,
      bool corrupt = false,
    }) {
      final body = utf8.encode(jsonEncode(object));
      controller.client.feed(
        Uint8List.fromList([
          ...utf8.encode(
            '${jsonEncode({'api': api, 'ok': ok, 'error': ok ? null : 'NOT_READY', 'jsonLength': body.length, 'binaryLength': 0, 'crc32': corrupt ? '00000000' : crcHex(body)})}\n',
          ),
          ...body,
        ]),
      );
    }

    controller = StarThermalController(
      info: {},
      onInfo: (_) {},
      onTemperature: (_, _, _, _) {},
      baud: 115200,
      tolerateBaud: true,
      autoProbeBaud: true,
      maxAutoBaud: 921600,
      // Cached rates must not bypass the new tolerance scan.
      cachedBaud: 921600,
      onBaudQualified: (result) async => qualifications.add(result),
      setBaud: (value) async => host = value,
      writeBytes: (_) async {},
      write: (line) async {
        if (host != device) return;
        final command = line.trim();
        if (command.startsWith('SetBaud ')) {
          final target = int.parse(command.substring(8));
          reply('SetBaud', {'baud': target});
          device = target;
        } else if (command == 'GetBaud') {
          reply('GetBaud', {'baud': device}, corrupt: device == 921600);
        } else if (command == 'BeginTransfer') {
          beginRates.add(device);
          reply('BeginTransfer', {}, ok: false);
        }
      },
    );
    addTearDown(controller.dispose);
    // The final low-rate NOT_READY is expected; no fake calibration data is
    // installed just to make initialization pass. Both attempts are observed.
    await expectLater(controller.initialize(), throwsA(isA<DeviceApiError>()));
    expect(beginRates, [921600, 115200]);
    expect(host, 115200);
    expect(device, 115200);
    expect(qualifications.single.tolerated, isTrue);
    expect(qualifications.single.stable, isFalse);
  });
}
