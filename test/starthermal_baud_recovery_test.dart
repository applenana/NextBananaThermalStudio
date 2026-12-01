import 'dart:convert';
import 'dart:typed_data';

import 'package:banana_thermal/starthermal/client.dart';
import 'package:banana_thermal/starthermal/protocol.dart';
import 'package:flutter_test/flutter_test.dart';

class Wire {
  int host = 115200, device = 115200;
  int corruptQueries = 0, lostRollbacks = 0;
  bool silenceAtTarget = false, dropSetAck = false, unplugged = false;
  bool rejectSet = false, rejectHostOnce = false;
  bool tolerateBaud = false, corruptSysInfo = false;
  bool partialBaud = false;
  String? rawBaudResponse;
  final commands = <(int, String)>[];
  final logs = <String>[];
  late final StarThermalClient client = StarThermalClient(
    baud: host,
    baudResponseTimeout: const Duration(milliseconds: 10),
    baudSettleTime: Duration.zero,
    onSerialLog: logs.add,
    tolerateBaud: tolerateBaud,
    onStream: (_) {},
    setHostBaud: (value) async {
      if (value == 921600 && rejectHostOnce) {
        rejectHostOnce = false;
        throw StateError('driver rejected configuration');
      }
      host = value;
    },
    write: (line) async {
      final command = line.trim();
      commands.add((host, command));
      // A real UART cannot interpret commands sent at the wrong rate.
      if (host != device || unplugged) return;
      if (command.startsWith('SetBaud ')) {
        final target = int.parse(command.substring(8));
        if (target == 115200 && lostRollbacks > 0) {
          lostRollbacks--;
          return;
        }
        if (rejectSet) {
          reply('SetBaud', {}, ok: false);
          return;
        }
        if (!dropSetAck) reply('SetBaud', {'baud': target});
        device = target;
      } else if (command == 'GetBaud') {
        if (device == 921600 && silenceAtTarget) return;
        if (device == 921600 && rawBaudResponse != null) {
          client.feed(Uint8List.fromList(rawBaudResponse!.codeUnits));
          return;
        }
        if (device == 921600 && partialBaud) {
          client.feed(
            Uint8List.fromList(
              '{"api":"GetBaud","ok":true,"jsonLength":200,"binaryLength":0,"crc32":"00000000"}\n{"baud":921600,"active":'
                  .codeUnits,
            ),
          );
          return;
        }
        final corrupt = device == 921600 && corruptQueries > 0;
        if (corrupt) corruptQueries--;
        reply('GetBaud', {'baud': device}, corrupt: corrupt);
      } else if (command == 'GetSysInfo') {
        reply('GetSysInfo', {
          'deviceModel': 'StarThermal',
          'protocolVersion': 2,
        }, corrupt: corruptSysInfo);
      }
    },
  );

  void reply(
    String api,
    Map<String, dynamic> object, {
    bool corrupt = false,
    bool ok = true,
  }) {
    final body = utf8.encode(jsonEncode(object));
    client.feed(
      Uint8List.fromList([
        ...utf8.encode(
          '${jsonEncode({'api': api, 'ok': ok, 'error': ok ? null : 'BUSY', 'jsonLength': body.length, 'binaryLength': 0, 'crc32': corrupt ? '00000000' : crcHex(body)})}\n',
        ),
        ...body,
      ]),
    );
  }
}

void main() {
  test(
    'exclusive calibration transport prevents baud reconfiguration',
    () async {
      final wire = Wire();
      addTearDown(wire.client.close);
      wire.client.exclusiveFeed = (_) {};
      await expectLater(wire.client.changeBaud(921600), throwsStateError);
      expect(wire.commands, isEmpty);
      expect(wire.host, 115200);
      expect(wire.client.baudConfirmed, isTrue);
    },
  );

  test(
    'corrupt new-rate replies roll device back at its actual rate',
    () async {
      final wire = Wire()..corruptQueries = 100;
      addTearDown(wire.client.close);
      final result = await wire.client.qualifyBaud(921600);
      expect(result.stable, isFalse);
      expect(wire.commands, contains((921600, 'SetBaud 115200')));
      expect(wire.host, 115200);
      expect(wire.device, 115200);
      expect(wire.client.baudConfirmed, isTrue);
      expect(
        (await wire.client.once('GetSysInfo')).object['deviceModel'],
        'StarThermal',
      );
      expect(wire.logs.join('\n'), contains('回退成功'));
      expect(wire.logs.join('\n'), contains('expected=00000000'));
      expect(wire.logs.join('\n'), contains('HEX=[7B 22'));
      expect(wire.logs.join('\n'), contains(r'\"baud\":921600'));
    },
  );

  test(
    'one corrupt confirmation retries without unnecessary rollback',
    () async {
      final wire = Wire()..corruptQueries = 1;
      addTearDown(wire.client.close);
      await wire.client.changeBaud(921600);
      expect(wire.device, 921600);
      expect(wire.host, 921600);
      expect(wire.commands.where((c) => c.$2 == 'SetBaud 115200'), isEmpty);
    },
  );

  test(
    'missing SetBaud ack does not mean the device stayed at old rate',
    () async {
      final wire = Wire()..dropSetAck = true;
      addTearDown(wire.client.close);
      await wire.client.changeBaud(921600);
      expect(wire.client.baudConfirmed, isTrue);
      expect(wire.host, wire.device);
      expect(wire.device, 921600);
    },
  );

  test(
    'silent high-rate replies and lost rollback ack still recover',
    () async {
      final wire = Wire()
        ..silenceAtTarget = true
        ..dropSetAck = true;
      addTearDown(wire.client.close);
      await expectLater(
        wire.client.changeBaud(921600),
        throwsA(isA<DeviceApiError>()),
      );
      expect(wire.device, 115200);
      expect(wire.host, 115200);
      expect(wire.client.baudConfirmed, isTrue);
    },
  );

  test('lost first rollback command is retried at the device rate', () async {
    final wire = Wire()
      ..silenceAtTarget = true
      ..lostRollbacks = 1;
    addTearDown(wire.client.close);
    await expectLater(
      wire.client.changeBaud(921600),
      throwsA(isA<DeviceApiError>()),
    );
    expect(
      wire.commands.where((c) => c == (921600, 'SetBaud 115200')),
      hasLength(2),
    );
    expect(wire.device, 115200);
    expect(wire.client.baudConfirmed, isTrue);
  });

  test(
    'host configuration exception after device switch also recovers',
    () async {
      final wire = Wire()..rejectHostOnce = true;
      addTearDown(wire.client.close);
      await expectLater(
        wire.client.changeBaud(921600),
        throwsA(isA<DeviceApiError>()),
      );
      expect(wire.host, 115200);
      expect(wire.device, 115200);
      expect(wire.client.baudConfirmed, isTrue);
    },
  );

  test(
    'valid command rejection preserves confirmed old-rate connection',
    () async {
      final wire = Wire()..rejectSet = true;
      addTearDown(wire.client.close);
      await expectLater(
        wire.client.changeBaud(921600),
        throwsA(isA<DeviceApiError>()),
      );
      expect(wire.commands, [(115200, 'SetBaud 921600')]);
      expect(wire.client.baudConfirmed, isTrue);
    },
  );

  test(
    'unrecoverable link aborts qualification and blocks normal commands',
    () async {
      final wire = Wire()..unplugged = true;
      addTearDown(wire.client.close);
      await expectLater(
        wire.client.qualifyBaud(921600),
        throwsA(isA<BaudRecoveryError>()),
      );
      expect(wire.client.baudConfirmed, isFalse);
      final count = wire.commands.length;
      await expectLater(
        wire.client.once('GetSysInfo'),
        throwsA(isA<BaudRecoveryError>()),
      );
      await expectLater(
        wire.client.changeBaud(115200),
        throwsA(isA<BaudRecoveryError>()),
      );
      expect(wire.commands, hasLength(count));
    },
  );
}
