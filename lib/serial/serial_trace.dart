/// Bounded wire capture for command/identity diagnostics, never per-frame logs.
class SerialTrace {
  static const headLimit = 4096;
  static const tailLimit = 512;
  final List<int> _head = [];
  final List<int> _tail = [];
  int length = 0;

  void add(List<int> bytes) {
    length += bytes.length;
    final headCount = (headLimit - _head.length).clamp(0, bytes.length);
    _head.addAll(bytes.take(headCount));
    if (headCount == bytes.length) return;
    final remainder = bytes.length - headCount;
    if (remainder >= tailLimit) {
      _tail
        ..clear()
        ..addAll(bytes.skip(bytes.length - tailLimit));
    } else {
      _tail.addAll(bytes.skip(headCount));
      if (_tail.length > tailLimit) {
        _tail.removeRange(0, _tail.length - tailLimit);
      }
    }
  }

  void emit(String context, void Function(String) log) {
    log('$context total=$length bytes');
    void dump(List<int> data, int offset) {
      for (var at = 0; at < data.length; at += 256) {
        final chunk = data.sublist(at, (at + 256).clamp(0, data.length));
        log('$context offset=${offset + at} ${formatSerialBytes(chunk)}');
      }
    }

    dump(_head, 0);
    final omitted = length - _head.length - _tail.length;
    if (omitted > 0) log('$context 中间省略 $omitted 字节（保留首尾原始数据）');
    dump(_tail, length - _tail.length);
  }
}

String formatSerialBytes(List<int> bytes) {
  final hex = bytes
      .map((b) => b.toRadixString(16).padLeft(2, '0').toUpperCase())
      .join(' ');
  final text = StringBuffer();
  for (final byte in bytes) {
    text.write(switch (byte) {
      10 => r'\n',
      13 => r'\r',
      9 => r'\t',
      92 => r'\\',
      34 => r'\"',
      >= 32 && <= 126 => String.fromCharCode(byte),
      _ => '\\x${byte.toRadixString(16).padLeft(2, '0').toUpperCase()}',
    });
  }
  return 'HEX=[$hex] TEXT="$text"';
}
