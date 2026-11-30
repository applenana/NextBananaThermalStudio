import 'dart:async' show TimeoutException;
import 'dart:convert';
import 'dart:typed_data';
import 'package:flutter_test/flutter_test.dart';
import 'package:banana_thermal/starthermal/protocol.dart';
import 'package:banana_thermal/starthermal/usb_bridge.dart';

class Wire {
  late final UsbBridge bridge;
  final sent = <Uint8List>[];
  Future<void> Function(Uint8List)? handler;
  Wire({Duration keepAlive = const Duration(seconds: 5)}) {
    bridge = UsbBridge(
      write: (bytes) async {
        sent.add(Uint8List.fromList(bytes));
        await handler?.call(bytes);
      },
      replyMargin: const Duration(milliseconds: 100),
      keepAliveInterval: keepAlive,
    );
  }
  void reply(
    String api, {
    String status = 'OK',
    String error = 'NONE',
    int seq = 0,
    int stage = 2,
    int sid = 7,
    List<int> binary = const [],
    bool corrupt = false,
  }) {
    final bytes = [
      ...utf8.encode(
        '${jsonEncode({'api': api, 'ok': status != 'ERROR', 'status': status, 'error': error, 'sessionId': sid, 'sequence': seq, 'stage': stage, 'connected': stage != 11, 'protocolVersion': 1, 'maxChunkBytes': 4096, 'jsonLength': 0, 'binaryLength': binary.length, 'crc32': corrupt ? '12345678' : crcHex(binary)})}\r\n',
      ),
      ...binary,
    ];
    // Arbitrary UART fragmentation, including inside headers and raw payloads.
    for (var i = 0; i < bytes.length; i += 7) {
      bridge.feed(
        Uint8List.fromList(bytes.sublist(i, (i + 7).clamp(0, bytes.length))),
      );
    }
  }

  Future<void> begin() async {
    handler = (_) async {
      reply('BeginUsbBridge', status: 'PREPARING', stage: 1);
      reply('BeginUsbBridge', status: 'READY');
    };
    await bridge.begin();
  }
}

void main() {
  test(
    'keepalive runs while idle but never interleaves binary payload',
    () async {
      final wire = Wire(keepAlive: const Duration(milliseconds: 10));
      addTearDown(wire.bridge.close);
      await wire.begin();
      wire.handler = (_) async => wire.reply('UsbBridgeKeepAlive');
      await Future<void>.delayed(const Duration(milliseconds: 35));
      expect(wire.sent.length, greaterThan(1));
      wire.handler = (_) async {};
      final read = wire.bridge.bulkRead(1);
      await Future<void>.delayed(Duration.zero);
      final before = wire.sent.length;
      await Future<void>.delayed(const Duration(milliseconds: 35));
      expect(wire.sent.length, before);
      wire.reply('UsbBulkRead', binary: [1]);
      await read;
    },
  );

  test(
    'restore failure retains ownership and a later end can retry recovery',
    () async {
      final wire = Wire();
      addTearDown(wire.bridge.close);
      await wire.begin();
      var endCount = 0;
      wire.handler = (bytes) async {
        final command = ascii.decode(bytes).trim();
        if (command.startsWith('EndUsbBridge')) {
          endCount++;
          wire.reply('EndUsbBridge', stage: 6, status: 'EXITING');
        } else {
          wire.reply(
            'GetUsbBridgeStatus',
            status: 'STATUS',
            stage: endCount == 0 ? 2 : (endCount == 1 ? 9 : 10),
            error: endCount == 1 ? 'RESTORE_FAILED' : 'NONE',
          );
        }
      };
      await expectLater(wire.bridge.end(), throwsA(isA<UsbBridgeException>()));
      expect(wire.bridge.ended, false);
      expect(wire.bridge.ready, false);
      await wire.bridge.end();
      expect(wire.bridge.ended, true);
    },
  );

  test(
    'missing READY never transmits a payload or retries a command',
    () async {
      final wire = Wire();
      addTearDown(wire.bridge.close);
      await wire.begin();
      wire.handler = (_) async {};
      await expectLater(
        wire.bridge.bulkWrite(Uint8List(3), timeoutMs: 1),
        throwsA(isA<TimeoutException>()),
      );
      expect(wire.sent.length, 2);
      expect(wire.bridge.ready, false);
    },
  );

  test(
    'a missing IN reply becomes a retryable READ_TIMEOUT and advances sequence',
    () async {
      final wire = Wire();
      addTearDown(wire.bridge.close);
      await wire.begin();
      wire.handler = (_) async {};
      await expectLater(
        wire.bridge.bulkRead(1, timeoutMs: 1),
        throwsA(
          isA<UsbBridgeException>().having(
            (e) => e.code,
            'code',
            'READ_TIMEOUT',
          ),
        ),
      );
      expect(wire.bridge.sequence, 1);
      expect(wire.bridge.ready, true);

      wire.handler = (_) async =>
          wire.reply('UsbBulkRead', seq: 1, binary: [7]);
      expect(await wire.bridge.bulkRead(1, timeoutMs: 1), [7]);
      expect(wire.bridge.sequence, 2);
    },
  );

  test(
    'old firmware rejection can release ownership without sending raw USB commands',
    () async {
      final wire = Wire();
      addTearDown(wire.bridge.close);
      wire.handler = (_) async => wire.reply(
        'BeginUsbBridge',
        status: 'ERROR',
        error: 'UNKNOWN_COMMAND',
        stage: 0,
      );
      await expectLater(
        wire.bridge.begin(),
        throwsA(isA<UsbBridgeException>()),
      );
      await wire.bridge.end();
      expect(wire.sent.length, 1);
    },
  );
  test('waits for READY and receives all binary special bytes', () async {
    final wire = Wire();
    addTearDown(wire.bridge.close);
    await wire.begin();
    expect(wire.bridge.sessionId, 7);
    final payload = [
      0,
      10,
      13,
      255,
      123,
      125,
      ...utf8.encode('{"api":"EndUsbBridge"}\n'),
    ];
    wire.handler = (_) async => wire.reply('UsbBulkRead', binary: payload);
    expect(await wire.bridge.bulkRead(4096), payload);
    expect(wire.bridge.sequence, 1);
    expect(ascii.decode(wire.sent.last), 'UsbBulkRead 7 0 4096 8000\n');
  });

  test(
    'write sends exact payload only after READY and waits final result',
    () async {
      final wire = Wire();
      addTearDown(wire.bridge.close);
      await wire.begin();
      final bytes = Uint8List.fromList(List.generate(2048, (i) => i & 255));
      var payload = false;
      wire.handler = (data) async {
        if (!payload) {
          expect(
            ascii.decode(data),
            'UsbBulkWrite 7 0 2048 ${crcHex(bytes)} 8000\n',
          );
          payload = true;
          wire.reply('UsbBulkWrite', status: 'READY', stage: 3);
        } else {
          expect(data, bytes);
          wire.reply('UsbBulkWrite');
        }
      };
      await wire.bridge.bulkWrite(bytes);
      expect(wire.bridge.sequence, 1);
      expect(wire.sent.length, 3);
    },
  );

  test('completed duplicate write reply never sends payload again', () async {
    final wire = Wire();
    addTearDown(wire.bridge.close);
    await wire.begin();
    wire.handler = (_) async => wire.reply('UsbBulkWrite');
    await wire.bridge.bulkWrite(Uint8List.fromList([1, 2]));
    expect(wire.sent.length, 2);
  });

  test(
    'IN timeout consumes sequence and later IN returns delayed data; OUT is allowed',
    () async {
      final wire = Wire();
      addTearDown(wire.bridge.close);
      await wire.begin();
      wire.handler = (_) async =>
          wire.reply('UsbBulkRead', status: 'ERROR', error: 'READ_TIMEOUT');
      await expectLater(
        wire.bridge.bulkRead(4096),
        throwsA(isA<UsbBridgeException>()),
      );
      expect(wire.bridge.sequence, 1);
      wire.handler = (_) async => wire.reply('UsbBulkWrite', seq: 1);
      await wire.bridge.bulkWrite(Uint8List.fromList([1]));
      wire.handler = (_) async =>
          wire.reply('UsbBulkRead', seq: 2, binary: [42]);
      expect(await wire.bridge.bulkRead(1), [42]);
      expect(wire.bridge.sequence, 3);
    },
  );

  test(
    'CRC rejection consumes no sequence; uncertain OUT is never automatically resent',
    () async {
      final wire = Wire();
      addTearDown(wire.bridge.close);
      await wire.begin();
      wire.handler = (_) async =>
          wire.reply('UsbBulkWrite', status: 'ERROR', error: 'CRC_ERROR');
      await expectLater(
        wire.bridge.bulkWrite(Uint8List(2)),
        throwsA(isA<UsbBridgeException>()),
      );
      expect(wire.bridge.sequence, 0);
      wire.handler = (_) async =>
          wire.reply('UsbBulkWrite', status: 'ERROR', error: 'WRITE_UNCERTAIN');
      await expectLater(
        wire.bridge.bulkWrite(Uint8List(2)),
        throwsA(isA<UsbBridgeException>()),
      );
      expect(wire.bridge.sequence, 1);
      expect(wire.sent.length, 3);
    },
  );

  test('rejects bad CRC and prevents subsequent USB work', () async {
    final wire = Wire();
    addTearDown(wire.bridge.close);
    await wire.begin();
    wire.handler = (_) async =>
        wire.reply('UsbBulkRead', binary: [1], corrupt: true);
    await expectLater(wire.bridge.bulkRead(1), throwsFormatException);
    expect(wire.bridge.ready, false);
  });

  test(
    'USER_EXIT interrupts waiting operation and invalidates new operations',
    () async {
      final wire = Wire();
      addTearDown(wire.bridge.close);
      await wire.begin();
      wire.handler = (_) async => wire.reply(
        'EndUsbBridge',
        status: 'EXITING',
        error: 'USER_EXIT',
        stage: 6,
      );
      await expectLater(
        wire.bridge.bulkRead(1),
        throwsA(isA<UsbBridgeException>()),
      );
      await expectLater(
        wire.bridge.bulkWrite(Uint8List(1)),
        throwsA(isA<UsbBridgeException>()),
      );
      expect(wire.sent.length, 2);
      wire.reply(
        'EndUsbBridge',
        status: 'COMPLETE',
        error: 'USER_EXIT',
        stage: 10,
      );
      await wire.bridge.end();
      expect(wire.sent.length, 2);
    },
  );

  test('wrong session is rejected', () async {
    final wire = Wire();
    addTearDown(wire.bridge.close);
    await wire.begin();
    wire.handler = (_) async => wire.reply('UsbBulkRead', sid: 8, binary: [1]);
    await expectLater(
      wire.bridge.bulkRead(1),
      throwsA(isA<UsbBridgeException>()),
    );
  });

  test('length limits and one foreground operation are enforced', () async {
    final wire = Wire();
    addTearDown(wire.bridge.close);
    await wire.begin();
    await expectLater(wire.bridge.bulkRead(0), throwsArgumentError);
    await expectLater(wire.bridge.bulkRead(4097), throwsArgumentError);
    await expectLater(
      wire.bridge.bulkRead(1, timeoutMs: 12001),
      throwsArgumentError,
    );
    wire.handler = (_) async {};
    final pending = wire.bridge.bulkRead(1);
    await expectLater(
      wire.bridge.bulkRead(1),
      throwsA(isA<UsbBridgeException>()),
    );
    wire.reply('UsbBulkRead', binary: [1]);
    expect(await pending, [1]);
  });

  test('recovery waits for COMPLETE and always requests refresh', () async {
    final wire = Wire();
    addTearDown(wire.bridge.close);
    await wire.begin();
    var ended = false;
    wire.handler = (bytes) async {
      final cmd = ascii.decode(bytes).trim();
      if (cmd.startsWith('EndUsbBridge')) {
        expect(cmd, 'EndUsbBridge 7 1');
        ended = true;
        wire.reply('EndUsbBridge', status: 'EXITING', stage: 6);
      } else {
        wire.reply(
          'GetUsbBridgeStatus',
          status: 'STATUS',
          stage: ended ? 10 : 2,
        );
      }
    };
    await wire.bridge.end();
    expect(wire.bridge.ended, true);
  });

  test('disposal unblocks a pending read', () async {
    final wire = Wire();
    await wire.begin();
    wire.handler = (_) async {};
    final pending = wire.bridge.bulkRead(1);
    wire.bridge.close();
    await expectLater(pending, throwsA(isA<UsbBridgeException>()));
  });
}
