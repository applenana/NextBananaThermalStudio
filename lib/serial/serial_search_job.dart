import 'dart:async';
import 'dart:isolate';

typedef SerialSearchResult = ({String? port, Map<String, dynamic>? info});

/// The caller's deadline is separate from native resource ownership. A worker
/// stuck in a driver call cannot be killed safely while its RX child borrows the
/// port. Keep its channels alive for eventual cleanup and reject another search.
class SerialSearchJob {
  SerialSearchJob({
    required this.probeBudget,
    this.cancelGrace = const Duration(seconds: 2),
    this.onProbe,
    this.onLog,
  });
  final Duration probeBudget, cancelGrace;
  final void Function(String)? onProbe, onLog;
  final _messages = ReceivePort();
  final _result = Completer<SerialSearchResult>();
  final _released = Completer<void>();
  SendPort? _commands;
  Timer? _deadline, _cancelDeadline;
  bool _cancelled = false;
  bool get released => _released.isCompleted;
  Future<void> get whenReleased => _released.future;
  String _phase = '启动探测线程';
  String? _failure;

  Future<SerialSearchResult> run(
    Future<void> Function(SendPort messages) launch,
  ) async {
    // A delayed observer of the result must not cause an unhandled async error.
    _result.future.ignore();
    _messages.listen(_receive);
    _armDeadline();
    // Do not await launch before the deadline: startup itself can fail or stall.
    unawaited(
      Future<void>.sync(() => launch(_messages.sendPort)).catchError((
        Object e,
      ) {
        _failure = '无法启动串口探测线程：$e';
        _finishReleased(null);
      }),
    );
    return _result.future;
  }

  void _armDeadline() {
    _deadline?.cancel();
    _deadline = Timer(probeBudget, () {
      _failure = '串口探测超时，停在：$_phase';
      onLog?.call(_failure!);
      _requestCancel();
    });
  }

  void _receive(dynamic message) {
    if (message is SendPort) {
      _commands = message;
      if (_cancelled) message.send(null);
    } else if (message is Map) {
      if (message['done'] == true) {
        // Only sent after the worker has disposed its serial service.
        _finishReleased(message);
      } else if (message['probe'] is String) {
        final port = message['probe'] as String;
        _phase = '$port：打开端口';
        if (!_cancelled) {
          _armDeadline();
          onProbe?.call(port);
        }
      } else if (message['phase'] is String) {
        _phase = message['phase'] as String;
        if (!_result.isCompleted) onLog?.call(_phase);
        // Progress messages must not extend the total per-port deadline.
      }
    } else if (message == null || message is List) {
      if (released) return;
      _failure ??= '串口探测线程异常结束，未确认端口已释放：$_phase';
      _requestCancel();
    }
  }

  void _requestCancel() {
    if (released) return;
    _cancelled = true;
    _deadline?.cancel();
    _commands?.send(null);
    _cancelDeadline ??= Timer(cancelGrace, () {
      if (!_result.isCompleted) {
        _result.completeError(
          StateError(
            '${_failure ?? '串口探测取消超时'}。底层尚未确认释放端口，已停止扫描；'
            '请拔插设备后重试，若仍提示端口未释放，请重启上位机。',
          ),
        );
      }
    });
  }

  void _finishReleased(Map<dynamic, dynamic>? message) {
    if (released) return;
    _deadline?.cancel();
    _cancelDeadline?.cancel();
    _messages.close();
    _released.complete();
    if (_result.isCompleted) return;
    if (_failure != null) {
      _result.completeError(StateError(_failure!));
    } else if (_cancelled) {
      _result.complete((port: null, info: null));
    } else {
      final port = message?['port'], info = message?['info'];
      _result.complete((
        port: port is String ? port : null,
        info: info is Map ? info.cast<String, dynamic>() : null,
      ));
    }
  }

  Future<void> cancel() async {
    if (released) return;
    _requestCancel();
    try {
      await whenReleased.timeout(cancelGrace);
    } on TimeoutException {
      throw StateError('串口探测尚未释放端口（$_phase），无法开始新的连接；请拔插设备，必要时重启上位机');
    }
  }
}
