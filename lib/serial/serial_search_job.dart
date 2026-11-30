import 'dart:async';
import 'dart:isolate';

typedef SerialSearchResult = ({String? port, Map<String, dynamic>? info});

/// Tracks a scan result separately from cleanup of ports abandoned by the scan.
/// A port worker that is stuck in native code must remain isolated and its port
/// quarantined, while the coordinator can move on to other ports.
class SerialSearchJob {
  SerialSearchJob({
    required this.probeBudget,
    this.cancelGrace = const Duration(seconds: 2),
    this.onProbe,
    this.onLog,
    this.onPortAbandoned,
    this.onPortReleased,
  });

  final Duration probeBudget, cancelGrace;
  final void Function(String)? onProbe, onLog;
  final void Function(String)? onPortAbandoned, onPortReleased;
  final _messages = ReceivePort();
  final _result = Completer<SerialSearchResult>();
  final _released = Completer<void>();
  SendPort? _commands;
  Timer? _deadline, _cancelDeadline, _skipDeadline;
  bool _cancelled = false;
  int _nextAttempt = 0;
  int? _activeAttempt;
  String? _activePort;

  bool get released => _released.isCompleted;
  bool get scanFinished => _result.isCompleted;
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
      _deadline = null;
      final port = _activePort;
      final attempt = _activeAttempt;
      if (port == null || attempt == null) {
        _failure = '串口扫描超时，停在：$_phase';
        onLog?.call(_failure!);
        _requestCancel();
        return;
      }

      onLog?.call('$port：身份探测超时，正在放弃此端口并继续扫描');
      _commands?.send({'skip': attempt});
      _skipDeadline?.cancel();
      _skipDeadline = Timer(cancelGrace, () {
        if (_result.isCompleted || released) return;
        _failure = '扫描线程未能跳过超时端口：$port';
        onLog?.call(_failure!);
        _requestCancel();
      });
    });
  }

  void _receive(dynamic message) {
    if (message is SendPort) {
      _commands = message;
      if (_cancelled) message.send(null);
    } else if (message is Map) {
      if (message['done'] == true) {
        // Sent only after the coordinator has finished and all orphan workers
        // have either released their handles or reported an unsafe cleanup.
        _finishReleased(message);
      } else if (message['scanDone'] == true) {
        _skipDeadline?.cancel();
        _skipDeadline = null;
        _activeAttempt = null;
        _activePort = null;
        _deadline?.cancel();
        _deadline = null;
        _finishScan(message);
      } else if (message['portAbandoned'] is String) {
        onPortAbandoned?.call(message['portAbandoned'] as String);
      } else if (message['portReleased'] is String) {
        onPortReleased?.call(message['portReleased'] as String);
      } else if (message['probe'] is String) {
        final port = message['probe'] as String;
        _skipDeadline?.cancel();
        _skipDeadline = null;
        _activeAttempt = message['attempt'] is int
            ? message['attempt'] as int
            : ++_nextAttempt;
        _activePort = port;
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
    if (released || _cancelled) return;
    _cancelled = true;
    _deadline?.cancel();
    _skipDeadline?.cancel();
    _commands?.send(null);
    _cancelDeadline ??= Timer(cancelGrace, () {
      if (!_result.isCompleted) {
        _result.completeError(
          StateError(
            '${_failure ?? '串口探测取消超时'}。底层尚未确认释放句柄，'
            '搜索任务仍保留资源所有权。',
          ),
        );
      }
    });
  }

  void _finishScan(Map<dynamic, dynamic>? message) {
    if (_result.isCompleted) return;
    if (_failure != null) {
      _result.completeError(StateError(_failure!));
      return;
    }
    if (_cancelled) {
      _result.complete((port: null, info: null));
      return;
    }
    final scanError = message?['error'];
    if (scanError is String && scanError.isNotEmpty) {
      _result.completeError(StateError(scanError));
      return;
    }
    final port = message?['port'], info = message?['info'];
    _result.complete((
      port: port is String ? port : null,
      info: info is Map ? info.cast<String, dynamic>() : null,
    ));
  }

  void _finishReleased(Map<dynamic, dynamic>? message) {
    if (released) return;
    _deadline?.cancel();
    _cancelDeadline?.cancel();
    _skipDeadline?.cancel();
    _finishScan(message);
    _messages.close();
    _released.complete();
  }

  Future<void> cancel() async {
    if (released) return;
    if (scanFinished) {
      try {
        await whenReleased.timeout(cancelGrace);
        return;
      } on TimeoutException {
        throw StateError('串口探测尚未释放端口（$_phase）；被放弃的端口已隔离，等待底层清理');
      }
    }
    _requestCancel();
    try {
      await whenReleased.timeout(cancelGrace);
    } on TimeoutException {
      throw StateError('串口探测尚未释放端口（$_phase），无法开始新的连接；请拔插设备，必要时重启上位机');
    }
  }
}
