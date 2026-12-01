import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';

/// One JSONL file shared by application modules, retained across launches.
/// Never call from per-frame render callbacks. Serial command diagnostics may
/// include bounded head/tail byte samples, never continuous image payloads.
class AppLogService {
  AppLogService({
    Directory? rootDirectory,
    this.maxFileBytes = 16 * 1024 * 1024,
  }) : assert(maxFileBytes >= 1024),
       _rootDirectory = rootDirectory;

  static final AppLogService instance = AppLogService();
  static const fileName = 'BananaThermalStudio.log';
  final Directory? _rootDirectory;
  final int maxFileBytes;
  final String session =
      '${DateTime.now().toUtc().microsecondsSinceEpoch}-$pid';
  final ValueNotifier<String?> lastError = ValueNotifier(null);
  File? _file;
  Future<void>? _initialization;
  Future<void> _tail = Future<void>.value();
  final List<String> _early = [];
  int _fileLength = 0, _sequence = 0, _queued = 0, _dropped = 0;
  bool _ready = false;
  String? get filePath => _file?.path;

  Future<void> initialize() => _initialization ??= _initialize().catchError((
    Object error,
    StackTrace stack,
  ) {
    _initialization = null;
    lastError.value = sanitize('$error');
    Error.throwWithStackTrace(error, stack);
  });

  Future<void> _initialize() async {
    final root = _rootDirectory ?? await getApplicationSupportDirectory();
    final directory = Directory('${root.path}/logs');
    await directory.create(recursive: true);
    final file = File('${directory.path}/$fileName');
    if (!await file.exists()) await file.create();
    _file = file;
    _fileLength = await file.length();
    if (_fileLength > maxFileBytes) await _trim(file);
    // Discard only an incomplete trailing record left by an interrupted write.
    if (_fileLength > 0) {
      final handle = await file.open(mode: FileMode.append);
      try {
        final bytes = await file.readAsBytes();
        if (bytes.last != 10) {
          final end = bytes.lastIndexOf(10) + 1;
          await handle.truncate(end);
          _fileLength = end;
        }
      } finally {
        await handle.close();
      }
    }
    // No await between switching state and queueing buffered events.
    _ready = true;
    for (final line in _early) {
      _enqueue(line);
    }
    _early.clear();
    await flush();
  }

  Future<void> write({
    required String level,
    required String category,
    required String message,
    StackTrace? stackTrace,
  }) {
    final normalizedLevel = level.toLowerCase();
    final line = jsonEncode({
      'time': DateTime.now().toUtc().toIso8601String(),
      'session': session,
      'seq': ++_sequence,
      'level': switch (normalizedLevel) {
        'err' || 'error' => 'ERROR',
        'warn' || 'warning' => 'WARN',
        'debug' => 'DEBUG',
        _ => 'INFO',
      },
      if (normalizedLevel == 'tx' || normalizedLevel == 'rx')
        'direction': normalizedLevel.toUpperCase(),
      'category': category,
      'message': sanitize(message),
      if (stackTrace != null) 'stack': sanitize('$stackTrace'),
    });
    if (!_ready) {
      if (_early.length >= 1000) {
        _early.removeAt(0);
        _dropped++;
      }
      _early.add(line);
      return Future<void>.value();
    }
    return _enqueue(line);
  }

  Future<void> writeError({
    required String category,
    required Object error,
    StackTrace? stackTrace,
  }) => write(
    level: 'error',
    category: category,
    message: '$error',
    stackTrace: stackTrace,
  );

  Future<void> _enqueue(String line) {
    if (_queued >= 1000) {
      _dropped++;
      return Future<void>.value();
    }
    _queued++;
    _tail = _tail.then((_) async {
      try {
        if (_dropped > 0) {
          final count = _dropped;
          _dropped = 0;
          await _append(
            jsonEncode({
              'time': DateTime.now().toUtc().toIso8601String(),
              'session': session,
              'level': 'WARN',
              'category': 'host.logging',
              'message': '日志缓冲区已满，丢弃 $count 条记录',
            }),
          );
        }
        await _append(line);
        lastError.value = null;
      } catch (error) {
        // Surface disk errors in settings. Never recurse through the logger.
        lastError.value = sanitize('$error');
      } finally {
        _queued--;
      }
    });
    return _tail;
  }

  Future<void> _append(String line) async {
    final file = _file!;
    final bytes = utf8.encode('$line\n');
    if (_fileLength + bytes.length > maxFileBytes) await _trim(file);
    await file.writeAsBytes(bytes, mode: FileMode.append, flush: true);
    _fileLength += bytes.length;
  }

  Future<void> _trim(File file) async {
    // Read only a bounded tail, starting at a complete UTF-8/JSON line.
    final input = await file.open();
    late Uint8List bytes;
    try {
      final length = await input.length();
      final start = (length - maxFileBytes ~/ 2).clamp(0, length);
      await input.setPosition(start);
      bytes = await input.read(length - start);
      if (start > 0) {
        final newline = bytes.indexOf(10);
        bytes = newline < 0
            ? Uint8List(0)
            : Uint8List.sublistView(bytes, newline + 1);
      }
      final end = bytes.lastIndexOf(10) + 1;
      bytes = Uint8List.sublistView(bytes, 0, end);
    } finally {
      await input.close();
    }
    await file.writeAsBytes(bytes, flush: true);
    _fileLength = bytes.length;
  }

  Future<void> flush() => _tail;

  /// Serialize a snapshot with writes/compaction so export cannot see half a line.
  Future<Uint8List> readAllBytes() async {
    await initialize();
    final result = Completer<Uint8List>();
    _tail = _tail.then((_) async {
      try {
        if (lastError.value != null) {
          throw FileSystemException(lastError.value!);
        }
        result.complete(await _file!.readAsBytes());
      } catch (error, stack) {
        result.completeError(error, stack);
      }
    });
    return result.future;
  }

  static String sanitize(String value) {
    var text = value.replaceAllMapped(
      RegExp(
        r'((?:"|\b)(?:password|passwd|token|secret|authorization|api[_-]?key|activation[_-]?(?:code|key)|license[_-]?key)(?:"|\b)\s*[:=]\s*)(?:"[^"\r\n]*"|[^\s,;}]+)',
        caseSensitive: false,
      ),
      (match) => '${match[1]}"[REDACTED]"',
    );
    text = text.replaceAll(
      RegExp(r'Bearer\s+[^\s";,}]+', caseSensitive: false),
      'Bearer [REDACTED]',
    );
    text = text.replaceAllMapped(
      RegExp(
        r'\b(activate|activation|SetActivationCode)\s+\S+',
        caseSensitive: false,
      ),
      (match) => '${match[1]} [REDACTED]',
    );
    // Do not allow arbitrary device output to put a binary/base64 blob in logs.
    text = text.replaceAll(RegExp(r'[A-Za-z0-9+/=]{256,}'), '[binary omitted]');
    final limit = 8192;
    return text.length <= limit
        ? text
        : '${text.substring(0, limit)}…[truncated]';
  }
}

/// Lightweight entry points; disk I/O never blocks the operation being logged.
class AppLog {
  static int _operation = 0;
  static final Map<String, String> _statuses = {};
  static void info(String category, String message) {
    unawaited(
      AppLogService.instance.write(
        level: 'info',
        category: category,
        message: message,
      ),
    );
  }

  static void warning(String category, String message) {
    unawaited(
      AppLogService.instance.write(
        level: 'warn',
        category: category,
        message: message,
      ),
    );
  }

  static void error(String category, Object error, [StackTrace? stack]) {
    unawaited(
      AppLogService.instance.writeError(
        category: category,
        error: error,
        stackTrace: stack,
      ),
    );
  }

  static void status(
    String category,
    String phase, {
    String? message,
    double? progress,
    bool error = false,
  }) {
    final bucket = progress == null
        ? null
        : (progress.clamp(0, 1) * 10).floor();
    final normalized = message?.replaceAll(
      RegExp(r'\d+(?:\.\d+)?%'),
      '<progress>',
    );
    final key = '$phase|$normalized|$bucket';
    if (_statuses[category] == key) return;
    _statuses[category] = key;
    unawaited(
      AppLogService.instance.write(
        level: error ? 'error' : 'info',
        category: category,
        message:
            '$phase: ${message ?? ""}${bucket == null ? "" : " (${bucket * 10}%)"}',
      ),
    );
  }

  static Future<T> run<T>(
    String category,
    String operation,
    Future<T> Function() action,
  ) async {
    final id = ++_operation;
    final watch = Stopwatch()..start();
    info(category, 'op=$id 开始 $operation');
    try {
      final result = await action();
      info(category, 'op=$id 完成 $operation (${watch.elapsedMilliseconds} ms)');
      return result;
    } catch (error, stack) {
      AppLog.error(
        category,
        'op=$id 失败 $operation (${watch.elapsedMilliseconds} ms): $error',
        stack,
      );
      rethrow;
    }
  }
}
