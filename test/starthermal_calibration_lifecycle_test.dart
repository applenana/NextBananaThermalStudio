import 'dart:convert';
import 'dart:typed_data';
import 'package:flutter_test/flutter_test.dart';
import 'package:banana_thermal/starthermal/calibration_service.dart';
import 'package:banana_thermal/starthermal/controller.dart';
import 'package:banana_thermal/starthermal/usb_bridge.dart';

Uint8List reply(
  String api, {
  bool ok = true,
  int stage = 2,
  String status = 'READY',
}) => Uint8List.fromList(
  utf8.encode(
    '${jsonEncode({'api': api, 'ok': ok, 'error': ok ? 'NONE' : 'NOT_READY', 'status': status, 'sessionId': 7, 'sequence': 0, 'stage': stage, 'protocolVersion': 1, 'maxChunkBytes': 4096, 'jsonLength': 0, 'binaryLength': 0, 'crc32': '00000000'})}\n',
  ),
);

void main() {
  test('cancelled entry keeps exclusive ownership until recovery', () async {
    late StarThermalController device;
    device = StarThermalController(
      info: {},
      onInfo: (_) {},
      onTemperature: (_, _, _, _) {},
      write: (_) async => fail('normal command sent during bridge ownership'),
      writeBytes: (_) async {
        device.client.feed(
          reply('BeginUsbBridge', stage: 1, status: 'PREPARING'),
        );
        device.client.feed(reply('BeginUsbBridge'));
        device.cancelCalibrationWork();
      },
      setBaud: (_) async {},
      baud: 2000000,
    );
    addTearDown(device.dispose);
    await expectLater(
      device.beginCalibration((_, _) {}),
      throwsA(isA<CalibrationCancelled>()),
    );
    expect(device.busy, true);
    expect(device.client.exclusiveFeed, isNotNull);
    await expectLater(device.client.once('GetSysInfo'), throwsStateError);
    await expectLater(device.refresh(), throwsStateError);
    await expectLater(device.changeBaud(115200), throwsStateError);
    var idle = false;
    device.whenIdle().then((_) => idle = true);
    await Future<void>.delayed(Duration.zero);
    expect(idle, false);
  });

  test(
    'failed post-recovery parameter refresh retains lock and can be retried',
    () async {
      late StarThermalController device;
      var refreshAttempts = 0;
      device = StarThermalController(
        info: {},
        onInfo: (_) {},
        onTemperature: (_, _, _, _) {},
        write: (line) async {
          expect(line, 'BeginTransfer\n');
          refreshAttempts++;
          device.client.feed(reply('BeginTransfer', ok: false));
        },
        writeBytes: (_) async {},
        setBaud: (_) async {},
        baud: 2000000,
      );
      addTearDown(device.dispose);
      late UsbBridge bridge;
      bridge = UsbBridge(
        write: (bytes) async {
          final command = ascii.decode(bytes).trim();
          if (command == 'BeginUsbBridge') {
            bridge.feed(reply('BeginUsbBridge'));
          } else if (command == 'GetUsbBridgeStatus') {
            bridge.feed(reply('GetUsbBridgeStatus', status: 'STATUS'));
          } else {
            expect(command, 'EndUsbBridge 7 1');
            bridge.feed(reply('EndUsbBridge', status: 'COMPLETE', stage: 10));
          }
        },
      );
      device.bridge = bridge;
      device.busy = true;
      device.client.exclusiveFeed = bridge.feed;
      await bridge.begin();
      await expectLater(device.endCalibration(), throwsA(isA<Exception>()));
      expect(device.busy, true);
      expect(device.active, false);
      expect(device.bridge, isNull);
      expect(refreshAttempts, 1);
      await expectLater(device.endCalibration(), throwsA(isA<Exception>()));
      expect(refreshAttempts, 2);
      expect(device.busy, true);
    },
  );
}
