import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:typed_data';

import 'protocol.dart';

class UsbBridgeException implements Exception {
  final String code;
  UsbBridgeException(this.code);
  @override
  String toString() => 'USB 透传：$code';
}

/// One owner, one foreground request. Binary data is never parsed as text.
/// A missing READY is not retried: the device could already be receiving data.
abstract interface class RawUsbTransport {
  bool get ready;
  Future<void> bulkWrite(Uint8List data, {int timeoutMs = 8000});
  Future<Uint8List> bulkRead(int length, {int timeoutMs = 8000});
}

class UsbBridge implements RawUsbTransport {
  UsbBridge({
    required this.write,
    this.onChanged,
    this.replyMargin = const Duration(seconds: 6),
    this.keepAliveInterval = const Duration(seconds: 5),
  });
  final Future<void> Function(Uint8List) write;
  final void Function()? onChanged;
  final Duration replyMargin;
  final Duration keepAliveInterval;
  final ResponseParser _parser = ResponseParser();
  final Queue<DeviceResponse> _queue = Queue();
  Completer<void>? _wake;
  Timer? _keepAlive;
  Future<void> _writeTail = Future<void>.value();
  Object? _failure;
  bool _working = false, _closed = false;
  int? sessionId;
  int sequence = 0;
  Map<String, dynamic> status = {};
  @override
  bool get ready =>
      !_closed && _failure == null && sessionId != null && status['stage'] == 2;
  bool get ended => status['stage'] == 10;
  bool get disconnected => _closed || status['stage'] == 11;
  String get reason => '${status['error'] ?? 'NONE'}';

  void _signal() {
    _wake?.complete();
    _wake = null;
    onChanged?.call();
  }

  void feed(Uint8List bytes) {
    if (_closed) return;
    try {
      _parser.add(bytes);
      DeviceResponse? reply;
      while ((reply = _parser.next()) != null) {
        final h = reply!.header;
        if (!{
          'BeginUsbBridge',
          'EndUsbBridge',
          'GetUsbBridgeStatus',
          'UsbBridgeKeepAlive',
          'UsbBulkWrite',
          'UsbBulkRead',
        }.contains(h['api'])) {
          continue;
        }
        if (sessionId != null && h['sessionId'] != sessionId) {
          throw UsbBridgeException('SESSION_CHANGED');
        }
        status = h;
        if (h['api'] != 'UsbBridgeKeepAlive') {
          if (_queue.length >= 64) {
            throw UsbBridgeException('RESPONSE_OVERFLOW');
          }
          _queue.add(reply);
        }
        _signal();
      }
    } catch (e) {
      _failure = e;
      _signal();
    }
  }

  Future<void> _write(Uint8List bytes) {
    final result = _writeTail.then((_) {
      if (_closed) throw UsbBridgeException('DISCONNECTED');
      return write(bytes);
    });
    _writeTail = result.catchError((Object _) {});
    return result;
  }

  Future<void> _send(String line) =>
      _write(Uint8List.fromList(ascii.encode('$line\n')));

  Future<DeviceResponse> _wait(
    String api,
    Duration timeout, {
    int? seq,
    bool recovery = false,
  }) async {
    final deadline = DateTime.now().add(timeout);
    while (true) {
      if (_closed) throw UsbBridgeException('DISCONNECTED');
      if (_failure != null && !recovery) throw _failure!;
      while (_queue.isNotEmpty) {
        final r = _queue.removeFirst();
        if (r.header['api'] == api &&
            (seq == null || r.header['sequence'] == seq)) {
          return r;
        }
        if (!recovery && (r.header['stage'] as int? ?? 0) >= 6) {
          throw UsbBridgeException('${r.header['error']}');
        }
      }
      if (!recovery && (status['stage'] as int? ?? 0) >= 6) {
        throw UsbBridgeException(reason);
      }
      final remaining = deadline.difference(DateTime.now());
      if (remaining <= Duration.zero) throw TimeoutException('$api 响应超时');
      final wake = _wake = Completer<void>();
      try {
        await wake.future.timeout(remaining);
      } on TimeoutException {
        // A raw IN read is allowed to time out without a reply arriving on
        // UART (for example while the module is busy finishing a USB
        // transfer).  The firmware consumes that read sequence and keeps the
        // IN endpoint owned for a later request.  Treat the missing reply as
        // the protocol's retryable READ_TIMEOUT instead of poisoning the
        // bridge with Dart's generic "Future not completed" timeout.
        if (api == 'UsbBulkRead' && !recovery) {
          throw UsbBridgeException('READ_TIMEOUT');
        }
        rethrow;
      } finally {
        if (identical(_wake, wake)) _wake = null;
      }
    }
  }

  Future<void> begin() async {
    if (_working || sessionId != null) throw StateError('透传已开始');
    _working = true;
    try {
      await _send('BeginUsbBridge');
      while (true) {
        final h = (await _wait(
          'BeginUsbBridge',
          const Duration(seconds: 40),
        )).header;
        if (h['ok'] != true) throw UsbBridgeException('${h['error']}');
        if (h['sessionId'] is! int ||
            h['protocolVersion'] != 1 ||
            h['maxChunkBytes'] != 4096) {
          throw const FormatException('设备不支持 USB 透传 V1，请更新固件');
        }
        if (sessionId != null && sessionId != h['sessionId']) {
          throw UsbBridgeException('SESSION_CHANGED');
        }
        sessionId = h['sessionId'] as int;
        if (h['status'] == 'READY') break;
      }
      _keepAlive = Timer.periodic(keepAliveInterval, (_) {
        if (_working || !ready) return;
        unawaited(
          _send('UsbBridgeKeepAlive $sessionId').catchError((Object e) {
            _failure = e;
            _signal();
          }),
        );
      });
    } finally {
      _working = false;
    }
  }

  Future<Uint8List> _bulk({
    Uint8List? payload,
    required int length,
    required int timeoutMs,
  }) async {
    if (_working || !ready) throw UsbBridgeException('NOT_READY: $reason');
    if (length < 1 || length > 4096 || timeoutMs < 1 || timeoutMs > 12000) {
      throw ArgumentError('透传长度或超时超出范围');
    }
    _working = true;
    final seq = sequence;
    final api = payload == null ? 'UsbBulkRead' : 'UsbBulkWrite';
    final timeout = Duration(milliseconds: timeoutMs) + replyMargin;
    var sequenceConsumed = false;
    try {
      await _send(
        '$api $sessionId $seq $length ${payload == null ? '' : '${crcHex(payload)} '}$timeoutMs',
      );
      var reply = await _wait(api, timeout, seq: seq);
      if (payload != null && reply.header['status'] == 'READY') {
        await _write(payload);
        reply = await _wait(api, timeout, seq: seq);
      }
      final code = '${reply.header['error']}';
      if (reply.header['status'] == 'OK' ||
          {'READ_TIMEOUT', 'WRITE_UNCERTAIN', 'USB_ERROR'}.contains(code)) {
        sequence++;
        sequenceConsumed = true;
      }
      if (reply.header['ok'] != true) throw UsbBridgeException(code);
      if (reply.header['status'] != 'OK' || reply.binary.length > length) {
        throw const FormatException('透传回复格式错误');
      }
      return reply.binary;
    } catch (e) {
      // If the UART reply itself was delayed past the host-side margin, the
      // firmware has still consumed an IN request.  Advance the local
      // sequence exactly once so the next read is accepted and can consume a
      // late response for the same session without entering a dead state.
      if (e is UsbBridgeException &&
          e.code == 'READ_TIMEOUT' &&
          !sequenceConsumed) {
        sequence++;
      }
      if (e is! UsbBridgeException ||
          !{'READ_TIMEOUT', 'CRC_ERROR', 'BUSY'}.contains(e.code)) {
        _failure = e;
      }
      rethrow;
    } finally {
      _working = false;
    }
  }

  @override
  Future<void> bulkWrite(Uint8List data, {int timeoutMs = 8000}) async {
    await _bulk(payload: data, length: data.length, timeoutMs: timeoutMs);
  }

  @override
  Future<Uint8List> bulkRead(int length, {int timeoutMs = 8000}) =>
      _bulk(length: length, timeoutMs: timeoutMs);

  /// Also used after a device-button exit. Never resume normal traffic until COMPLETE.
  Future<void> end() async {
    if (_working) throw StateError('正在完成当前传输');
    if (sessionId == null &&
        status['api'] == 'BeginUsbBridge' &&
        status['ok'] == false &&
        (status['stage'] as int? ?? 0) == 0) {
      return;
    }
    if (ended) return;
    if (disconnected) throw UsbBridgeException('DISCONNECTED');
    _keepAlive?.cancel();
    _working = true;
    try {
      // An interrupted payload may still own the UART parser for three seconds.
      if (_failure != null) {
        await Future<void>.delayed(const Duration(milliseconds: 3200));
      }
      _parser.reset();
      _queue.clear();
      await _send('\nGetUsbBridgeStatus');
      var h = (await _wait(
        'GetUsbBridgeStatus',
        replyMargin,
        recovery: true,
      )).header;
      sessionId ??= h['sessionId'] as int?;
      if (h['stage'] == 0 || h['stage'] == 10) return;
      await _send('EndUsbBridge $sessionId 1');
      final deadline = DateTime.now().add(const Duration(seconds: 180));
      while (DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 500));
        if (ended) return;
        if (disconnected) throw UsbBridgeException('DISCONNECTED');
        await _send('GetUsbBridgeStatus');
        h = (await _wait(
          'GetUsbBridgeStatus',
          replyMargin,
          recovery: true,
        )).header;
        if (h['stage'] == 10) return;
        if (h['stage'] == 9 || h['stage'] == 11) {
          throw UsbBridgeException('${h['error']}');
        }
      }
      throw TimeoutException('热像恢复超时，请在设备上重试恢复');
    } finally {
      _working = false;
    }
  }

  void close() {
    _closed = true;
    _keepAlive?.cancel();
    _signal();
  }
}
