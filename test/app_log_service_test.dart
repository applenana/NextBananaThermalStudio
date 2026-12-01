import 'dart:convert';
import 'dart:io';

import 'package:banana_thermal/logging/app_log_service.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late Directory root;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('banana-app-log-');
  });

  tearDown(() async {
    if (await root.exists()) await root.delete(recursive: true);
  });

  test(
    'buffers startup entries and appends ordered structured events',
    () async {
      final service = AppLogService(rootDirectory: root);
      await service.write(
        level: 'tx',
        category: 'device.serial.command',
        message: '> GetSysInfo',
      );
      await service.initialize();
      await Future.wait([
        for (var i = 0; i < 24; i++)
          service.write(
            level: 'rx',
            category: 'device.serial.response',
            message: 'response $i',
          ),
      ]);

      final lines = utf8
          .decode(await service.readAllBytes())
          .trim()
          .split('\n')
          .map((line) => jsonDecode(line) as Map<String, dynamic>)
          .toList();
      expect(lines, hasLength(25));
      expect(lines.first['category'], 'device.serial.command');
      expect(lines.first['direction'], 'TX');
      expect(lines.skip(1).map((line) => line['message']), [
        for (var i = 0; i < 24; i++) 'response $i',
      ]);
      expect(lines.every((line) => line.containsKey('session')), isTrue);
    },
  );

  test('redacts credentials and omits long binary-like payloads', () {
    final secret = List.filled(300, 'A').join();
    final safe = AppLogService.sanitize(
      'token=abc123 activation_code: A1B2 $secret',
    );
    expect(safe, contains('[REDACTED]'));
    expect(safe, isNot(contains('abc123')));
    expect(safe, isNot(contains(secret)));
    expect(safe, contains('[binary omitted]'));
  });

  test('keeps one bounded log file and valid complete JSON lines', () async {
    final service = AppLogService(rootDirectory: root, maxFileBytes: 4096);
    await service.initialize();
    for (var i = 0; i < 120; i++) {
      await service.write(
        level: 'info',
        category: 'host.test.operation',
        message: 'entry $i ${List.filled(100, 'x').join()}',
      );
    }
    await service.flush();

    final files = await Directory('${root.path}/logs').list().toList();
    expect(files.whereType<File>(), hasLength(1));
    final file = files.whereType<File>().single;
    expect(await file.length(), lessThanOrEqualTo(4096));
    final records = (await file.readAsLines())
        .map((line) => jsonDecode(line) as Map<String, dynamic>)
        .toList();
    expect(records, isNotEmpty);
    expect(records.last['message'], contains('entry 119'));
  });

  test('reuses the same file across service instances', () async {
    final first = AppLogService(rootDirectory: root);
    await first.initialize();
    await first.write(
      level: 'info',
      category: 'host.lifecycle.startup',
      message: 'first launch',
    );

    final second = AppLogService(rootDirectory: root);
    await second.initialize();
    await second.write(
      level: 'error',
      category: 'host.exception.test',
      message: 'second launch',
    );
    final lines = (await File(second.filePath!).readAsLines())
        .map((line) => jsonDecode(line) as Map<String, dynamic>)
        .toList();
    expect(lines.map((line) => line['message']), [
      'first launch',
      'second launch',
    ]);
    expect(lines.first['session'], isNot(lines.last['session']));
  });
}
