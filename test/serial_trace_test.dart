import 'package:banana_thermal/serial/serial_trace.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('wire diagnostics preserve control and non-UTF8 bytes', () {
    expect(
      formatSerialBytes([0x41, 0x0d, 0x0a, 0x00, 0xff, 0x5c]),
      r'HEX=[41 0D 0A 00 FF 5C] TEXT="A\r\n\x00\xFF\\"',
    );
  });

  test('large captures keep exact head and tail with omitted byte count', () {
    final capture = SerialTrace()
      ..add(List.filled(5000, 0x41))
      ..add([0, 0xfe, 0xff]);
    final lines = <String>[];
    capture.emit('RX baud=921600', lines.add);
    final text = lines.join('\n');
    expect(text, contains('total=5003 bytes'));
    expect(text, contains('中间省略 395 字节'));
    expect(text, contains('offset=4491'));
    expect(text, contains(r'\x00\xFE\xFF'));
    expect(lines.length, lessThanOrEqualTo(20));
  });
}
