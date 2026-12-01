import '../logging/app_log_service.dart';
import 'dart:async';
import 'dart:typed_data';
import 'protocol.dart';
import 'baud_settings.dart';
import 'baud_text_probe.dart';
import '../serial/serial_trace.dart';

class BaudRecoveryError implements Exception {
  @override
  String toString() => '无法确认或恢复设备速率，请重新连接';
}

class DeviceApiError implements Exception {
  final String code;
  final String? api;
  DeviceApiError(this.code, {this.api});
  @override
  String toString() => api == null ? code : '$api: $code';
}

class SessionChanged implements Exception {
  @override
  String toString() => '设备会话已改变，请重新获取参数及照片';
}

class BaudQualification {
  const BaudQualification({
    required this.baud,
    required this.stable,
    required this.samples,
    required this.failures,
    required this.bytesPerSecond,
    this.tolerated = false,
  });

  final int baud, samples, failures;
  final bool stable;
  final bool tolerated;
  bool get accepted => stable || tolerated;
  final double bytesPerSecond;
}

class StarThermalClient {
  final Future<void> Function(String) write;
  final Future<void> Function(int) setHostBaud;
  final void Function(Uint8List) onStream;
  final ResponseParser _parser = ResponseParser();
  void Function(Uint8List)? exclusiveFeed;
  Completer<DeviceResponse>? _pending;
  String? _api;
  bool streaming = false, closed = false, _draining = false;
  int? sessionId, bootId;
  int baud, retries = 0;
  bool baudConfirmed = true;
  bool _changingBaud = false;
  final bool tolerateBaud;
  bool _confirmationTolerated = false;
  BaudTextProbe? _baudTextProbe;
  SerialTrace? _rxTrace;
  final Duration baudResponseTimeout;
  final Duration baudSettleTime;
  final void Function(String)? onSerialLog;
  DateTime _lastByte = DateTime.now();
  StarThermalClient({
    required this.write,
    required this.setHostBaud,
    required this.onStream,
    required this.baud,
    this.baudResponseTimeout = const Duration(milliseconds: 900),
    this.baudSettleTime = const Duration(milliseconds: 70),
    this.onSerialLog,
    this.tolerateBaud = defaultStarThermalBaudTolerance,
  });

  void _trace(String message) {
    AppLog.info('device.starthermal.serial', message);
    onSerialLog?.call(message);
  }

  void feed(Uint8List bytes) {
    if (exclusiveFeed != null) {
      exclusiveFeed!(bytes);
      return;
    }
    _lastByte = DateTime.now();
    _rxTrace?.add(bytes);
    if (closed || _draining) return;
    _baudTextProbe?.add(bytes);
    if (streaming) {
      onStream(bytes);
      return;
    }
    try {
      _parser.add(bytes);
      DeviceResponse? r;
      while ((r = _parser.next()) != null) {
        if (r!.header['api'] != _api) continue;
        final pending = _pending;
        if (pending == null || pending.isCompleted) continue;
        if (r.header['ok'] != true) {
          pending.completeError(
            DeviceApiError('${r.header['error']}', api: _api),
          );
        } else {
          if (_api == 'StartY16Stream') streaming = true;
          pending.complete(r);
        }
        if (streaming) {
          onStream(_parser.takeRemaining());
          break;
        }
      }
    } catch (e) {
      if (_pending != null && !_pending!.isCompleted) {
        _pending!.completeError(e);
      }
    }
  }

  Future<DeviceResponse> once(
    String command, {
    Duration timeout = const Duration(seconds: 8),
  }) => AppLog.run(
    'device.starthermal.protocol.once',
    'once $command; baud=$baud; session=$sessionId; boot=$bootId',
    () async {
      if (exclusiveFeed != null) throw StateError('USB 校准正在独占串口');
      if (closed) throw StateError('设备已断开');
      if (!baudConfirmed && !_changingBaud) throw BaudRecoveryError();
      if (streaming || _pending != null) throw StateError('串口忙');
      _api = command.trim().split(' ').first;
      final pending = _pending = Completer<DeviceResponse>();
      // Attach timeout handler before writing (a synchronous fake transport can reply).
      final response = pending.future.timeout(timeout);
      // A fast error reply can arrive before an asynchronous UART write returns.
      // Observe it immediately; awaiting response below still propagates the error.
      response.ignore();
      final context = 'RX baud=$baud api=$_api';
      _rxTrace = SerialTrace();
      try {
        _trace(
          'TX baud=$baud api=$_api ${formatSerialBytes('$command\n'.codeUnits)}',
        );
        await write('$command\n');
        return await response;
      } catch (e) {
        if (!pending.isCompleted) pending.completeError(e);
        rethrow;
      } finally {
        _rxTrace?.emit(context, _trace);
        _rxTrace = null;
        _pending = null;
        _api = null;
      }
    },
  );

  Future<void> drain() =>
      AppLog.run('device.starthermal.protocol.drain', 'drain', () async {
        _draining = true;
        final deadline = DateTime.now().add(const Duration(seconds: 8));
        _lastByte = DateTime.now();
        try {
          while (DateTime.now().difference(_lastByte).inMilliseconds < 300) {
            if (DateTime.now().isAfter(deadline)) {
              throw TimeoutException('串口未恢复空闲');
            }
            await Future<void>.delayed(const Duration(milliseconds: 40));
          }
        } finally {
          _parser.reset();
          _draining = false;
        }
      });

  void _checkSession(DeviceResponse r) {
    if (sessionId != null &&
        (r.header['sessionId'] != sessionId || r.header['bootId'] != bootId)) {
      throw SessionChanged();
    }
  }

  Future<DeviceResponse> request(String command) => AppLog.run(
    'device.starthermal.protocol.request',
    'request $command; baud=$baud; session=$sessionId; boot=$bootId',
    () async {
      for (var attempt = 0; ; attempt++) {
        try {
          final r = await once(command);
          _checkSession(r);
          return r;
        } on SessionChanged {
          rethrow;
        } on DeviceApiError catch (e) {
          if (e.code != 'BUSY' || attempt == 2) rethrow;
          retries++;
          await Future<void>.delayed(const Duration(milliseconds: 150));
        } catch (_) {
          if (attempt == 2 || closed) rethrow;
          retries++;
          await drain();
          // Never silently create a different context while retrying a deletion.
          final barrier = await once('\nBeginTransfer');
          if (sessionId != null &&
              (barrier.object['sessionId'] != sessionId ||
                  barrier.object['bootId'] != bootId)) {
            throw SessionChanged();
          }
          sessionId = barrier.object['sessionId'] as int;
          bootId = barrier.object['bootId'] as int;
        }
      }
    },
  );

  Future<void> begin() =>
      AppLog.run('device.starthermal.protocol.begin', 'begin', () async {
        final r = await once('BeginTransfer');
        if (r.object['protocolVersion'] != 2) {
          throw const FormatException('协议版本不支持');
        }
        sessionId = r.object['sessionId'] as int;
        bootId = r.object['bootId'] as int;
      });

  Future<void> end() =>
      AppLog.run('device.starthermal.protocol.end', 'end', () async {
        if (closed) return;
        try {
          for (var i = 0; ; i++) {
            try {
              await once('EndTransfer');
              break;
            } catch (_) {
              if (i == 2) rethrow;
              await drain();
            }
          }
        } finally {
          sessionId = null;
          bootId = null;
        }
      });

  Future<void> changeBaud(int target, {bool? allowPartial}) => AppLog.run(
    'device.starthermal.protocol.changeBaud',
    'changeBaud',
    () async {
      if (!starThermalSupportedBauds.contains(target)) {
        throw ArgumentError('不支持的速率');
      }
      if (!baudConfirmed) throw BaudRecoveryError();
      if (closed ||
          streaming ||
          exclusiveFeed != null ||
          _pending != null ||
          _changingBaud) {
        throw StateError('串口不可改速');
      }
      final previous = baud;
      _changingBaud = true;
      baudConfirmed = false;
      try {
        try {
          try {
            await once('SetBaud $target', timeout: baudResponseTimeout);
          } on DeviceApiError {
            // A valid negative acknowledgement means the device did not switch.
            baudConfirmed = true;
            rethrow;
          } catch (error) {
            _trace('SetBaud $target 应答异常，继续确认设备实际速率：$error');
          }
          await _selectHostBaud(target);
          if (await _confirmBaud(
            target,
            allowPartial: allowPartial ?? tolerateBaud,
          )) {
            baudConfirmed = true;
            _trace(
              '${_confirmationTolerated ? '容忍模式接受应答片段' : '改速完整校验通过'}：$previous -> $target bps',
            );
            return;
          }
        } catch (error) {
          if (baudConfirmed || closed) rethrow;
          _trace('改速异常：$error');
        }
        if (await _restoreBaud(previous, target)) {
          baudConfirmed = true;
          throw DeviceApiError('切换到 $target bps 失败，已确认恢复 $previous bps');
        }
        throw BaudRecoveryError();
      } finally {
        _changingBaud = false;
      }
    },
  );

  Future<void> _selectHostBaud(int speed) async {
    if (closed) throw StateError('设备已断开');
    _draining = true;
    final settling = _rxTrace = SerialTrace();
    try {
      await setHostBaud(speed);
      baud = speed;
      _trace('电脑串口切至 $speed bps，等待设备应答确认');
      await Future<void>.delayed(baudSettleTime);
    } finally {
      if (settling.length > 0) settling.emit('RX baud=$speed settle', _trace);
      _rxTrace = null;
      _parser.reset();
      _draining = false;
    }
  }

  Future<bool> _confirmBaud(int speed, {bool allowPartial = false}) async {
    _confirmationTolerated = false;
    var partialMatch = false;
    for (var attempt = 1; attempt <= 2 && !closed; attempt++) {
      _parser.reset();
      final probe = allowPartial ? BaudTextProbe(speed) : null;
      _baudTextProbe = probe;
      try {
        final response = await once('\nGetBaud', timeout: baudResponseTimeout);
        if (response.object['baud'] == speed) return true;
        _trace('速率确认不一致：电脑=$speed，设备=${response.object['baud']}');
        return false;
      } on DeviceApiError catch (error) {
        _trace('设备拒绝速率查询，不使用容忍判定：$error');
        return false;
      } catch (error) {
        _trace('确认 $speed bps 第 $attempt/2 次失败：$error');
        if (error is FormatException || error is TimeoutException) {
          partialMatch = partialMatch || (probe?.matches ?? false);
        }
      } finally {
        _baudTextProbe = null;
      }
      // Let a partial/late response finish before starting a fresh parser.
      await Future<void>.delayed(baudSettleTime);
    }
    if (allowPartial && partialMatch && !closed) {
      _confirmationTolerated = true;
      _parser.reset();
      _trace('容忍判定通过：识别到 GetBaud 成功应答片段及 baud=$speed，未通过完整校验');
      return true;
    }
    return false;
  }

  Future<bool> _restoreBaud(int previous, int target) async {
    // Even if every reply at the new rate is corrupt, its RX may still work.
    // Send the rollback AT that rate before changing the host back.
    for (var round = 1; round <= 2 && !closed; round++) {
      for (final source in {target, previous}) {
        if (closed) return false;
        try {
          _trace('回退第 $round/2 轮：在 $source bps 请求设备恢复 $previous bps');
          await _selectHostBaud(source);
          try {
            await once('\nSetBaud $previous', timeout: baudResponseTimeout);
          } catch (error) {
            _trace('回退命令应答异常，仍需在旧速率确认：$error');
          }
          await _selectHostBaud(previous);
          if (await _confirmBaud(previous)) {
            _trace('回退成功：设备与电脑均已确认 $previous bps');
            return true;
          }
        } catch (error) {
          _trace('回退失败：$error');
        }
      }
    }
    _trace('回退失败：速率未确认，停止后续设备命令');
    return false;
  }

  Future<BaudQualification> qualifyBaud(int target, {int samples = 8}) async {
    try {
      await changeBaud(target);
    } on BaudRecoveryError {
      rethrow;
    } catch (_) {
      return BaudQualification(
        baud: target,
        stable: false,
        samples: 0,
        failures: 1,
        bytesPerSecond: 0,
      );
    }
    if (tolerateBaud) {
      _trace('容忍模式通过 $target bps：仅确认速率应答，不执行连续完整响应测试，不缓存为稳定档');
      return BaudQualification(
        baud: target,
        stable: false,
        tolerated: true,
        samples: 0,
        failures: 0,
        bytesPerSecond: 0,
      );
    }
    final started = DateTime.now();
    var receivedBytes = 0;
    var failures = 0;
    for (var i = 0; i < samples; i++) {
      try {
        final response = await once('GetSysInfo');
        if (!isStarThermalInfo(response.object)) {
          throw const FormatException('设备身份响应不完整');
        }
        receivedBytes += (response.header['jsonLength'] as int?) ?? 0;
      } catch (_) {
        failures++;
        _parser.reset();
        break;
      }
    }
    final elapsed = DateTime.now().difference(started).inMicroseconds;
    return BaudQualification(
      baud: target,
      stable: failures == 0,
      samples: samples,
      failures: failures,
      bytesPerSecond: elapsed == 0 ? 0 : receivedBytes * 1000000 / elapsed,
    );
  }

  Future<void> stop() =>
      AppLog.run('device.starthermal.protocol.stop', 'stop', () async {
        if (closed) return;
        await write('StopY16Stream\n');
        streaming = false;
        await drain();
        final info = await once('GetSysInfo');
        if (info.object['y16Stream']?['active'] != false) {
          throw StateError('推流未停止');
        }
      });

  void close() {
    closed = true;
    streaming = false;
    if (_pending != null && !_pending!.isCompleted) {
      _pending!.completeError(StateError('设备已断开'));
    }
    _parser.reset();
  }
}
