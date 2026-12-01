/// 串口服务: 跨平台串口扫描 / 打开 / 关闭 / 收发.
///
/// - 桌面 (Windows/macOS/Linux): 基于 flutter_libserialport (FFI 直连 libserialport.so/.dll);
/// - Android: 基于 usb_serial (USB Host API, CDC-ACM/CH34x/FTDI/CP210x).
///
/// 公开 API 与单文件早期版本完全一致, app_state / UI 无需改动. 平台分发
/// 在每个方法入口处通过 `Platform.isAndroid` 短路, 桌面字节级行为 0 变化.
///
/// 用法:
/// ```dart
/// final svc = SerialService();
/// final ports = await SerialService.listPortsAsync();
/// await svc.open(ports.first.name, baud: 1000000);
/// svc.bytesStream.listen((data) => parser.feed(data));
/// svc.writeString('GetSysInfo\n');
/// ```
library;

import 'dart:async';
import 'dart:io' show Platform;
import 'dart:isolate';
import 'dart:typed_data';

import 'package:flutter_libserialport/flutter_libserialport.dart';

import 'android_serial_impl.dart';
import 'serial_port_info.dart';
import 'windows_rx_buffer.dart';
import 'desktop_serial_reader.dart';
import 'identity_handshake.dart';
import 'serial_search_job.dart';

export 'serial_port_info.dart';

class SerialService {
  SerialService({void Function(String)? onPhase}) : _onPhase = onPhase {
    if (Platform.isAndroid) {
      _android = AndroidSerialImpl();
      // 透传 Android 后端字节流到外层 controller, 让监听方无差别拿到数据.
      _android!.bytesStream.listen(
        _byteCtrl.add,
        onError: (e) => _byteCtrl.addError(e),
      );
    }
  }

  AndroidSerialImpl? _android;
  final void Function(String)? _onPhase;

  SerialPort? _port;
  DesktopSerialReader? _reader;
  StreamSubscription<Uint8List>? _sub;
  final StreamController<Uint8List> _byteCtrl =
      StreamController<Uint8List>.broadcast();

  /// 字节流: 桌面来自 DesktopSerialReader, Android 来自 usb_serial inputStream.
  Stream<Uint8List> get bytesStream => _byteCtrl.stream;

  bool get isOpen => Platform.isAndroid
      ? (_android?.isOpen ?? false)
      : (_port?.isOpen ?? false);
  String? get currentPortName =>
      Platform.isAndroid ? _android?.currentPortName : _port?.name;

  /// 枚举系统所有可用串口. 桌面同步实现; **Android 上请改用 [listPortsAsync]**.
  /// 在 Android 调用本同步方法会返回空列表 (USB host 枚举必须 await).
  static List<SerialPortInfo> listPorts() {
    if (Platform.isAndroid) return const <SerialPortInfo>[];
    final result = <SerialPortInfo>[];
    for (final name in SerialPort.availablePorts) {
      SerialPort? p;
      try {
        p = SerialPort(name);
        result.add(
          SerialPortInfo(
            name: name,
            description: _safeAscii(p.description),
            manufacturer: _safeAscii(p.manufacturer),
            productName: _safeAscii(p.productName),
            vendorId: p.vendorId,
            productId: p.productId,
          ),
        );
      } catch (_) {
        result.add(SerialPortInfo(name: name, description: ''));
      } finally {
        // 必须显式 dispose, 否则 GC finalizer 跨线程释放 native handle
        // 会与后续打开的 reader 线程竞态, 在 Debug CRT 下触发 heap assert.
        try {
          p?.dispose();
        } catch (_) {}
      }
    }
    return result;
  }

  /// 异步枚举. 桌面包装同步 [listPorts]; Android 走 usb_serial.
  static Future<List<SerialPortInfo>> listPortsAsync() async {
    if (Platform.isAndroid) return AndroidSerialImpl.listPortsAsync();
    return listPorts();
  }

  /// Windows libserialport 返回的描述是 ANSI/GBK 编码,
  /// Dart 按 UTF-8 解码会乱码. 这里只保留可打印 ASCII,
  /// 非 ASCII 字节跳过. COM 编号本身是 ASCII, 不受影响.
  static String _safeAscii(String? s) {
    if (s == null || s.isEmpty) return '';
    final sb = StringBuffer();
    var dropped = false;
    for (final r in s.runes) {
      if (r == 0x09 || (r >= 0x20 && r < 0x7F)) {
        sb.writeCharCode(r);
      } else {
        dropped = true;
      }
    }
    final out = sb.toString().trim();
    return out.isEmpty && dropped ? '?' : out;
  }

  /// 打开串口. 失败抛 [SerialPortError] (桌面) / [StateError] (Android).
  Future<void> open(String name, {int baud = 115200}) async {
    if (Platform.isAndroid) {
      return _android!.open(name, baud: baud);
    }
    // A timed-out discovery may still own a native handle in its worker.
    await _searchJob?.cancel();
    await close();
    _onPhase?.call('打开串口句柄');
    final p = SerialPort(name);
    if (!p.openReadWrite()) {
      throw SerialPortError('无法打开串口 $name');
    }
    _port = p;
    try {
      _onPhase?.call('配置波特率与收发队列');
      final cfg = SerialPortConfig()
        ..baudRate = baud
        ..bits = 8
        ..stopBits = 1
        ..parity = SerialPortParity.none
        ..setFlowControl(SerialPortFlowControl.none)
        // 关键: 显式拉高 DTR / RTS, 唤醒 RP2040 + TinyUSB CDC 设备的 TX.
        // 多数 TinyUSB CDC 固件在 cdc_set_control_line_state(dtr=1) 回调里
        // 才把内部 cdc_connected 置 true, 否则 tud_cdc_write 全部丢弃.
        // 这也是为什么必须先用浏览器 Web Serial (默认拉 DTR) "唤一下"才有数据.
        ..dtr = SerialPortDtr.on
        ..rts = SerialPortRts.on;
      p.config = cfg;
      // 不调 cfg.dispose(): flutter_libserialport 在 Windows 上手动 dispose 后
      // GC finalizer 会二次释放同一 native handle, 造成闪退. 交给 GC.

      configureWindowsRxBuffer(p.address);
      _onPhase?.call('启动串口接收线程');
      _reader = await DesktopSerialReader.open(p.address);
      _sub = _reader!.stream.listen(
        _byteCtrl.add,
        onError: (e) => _byteCtrl.addError(e),
      );
    } catch (_) {
      await close();
      rethrow;
    }
  }

  Future<void> setBaud(int baud) async {
    if (Platform.isAndroid) return _android!.setBaud(baud);
    final port = _port;
    if (port == null || !port.isOpen) throw StateError('串口未打开');
    if (port.config.baudRate == baud && _reader != null) return;
    // Wait for the cooperative RX isolate to exit before reconfiguring the
    // handle: libserialport can otherwise report a negative read length from
    // the in-flight operation and terminate its reader isolate silently.
    await _sub?.cancel();
    await _reader?.close();
    _sub = null;
    _reader = null;
    try {
      final config = port.config;
      config.baudRate = baud;
      port.config = config;
    } finally {
      // A rejected driver setting must not leave RX stopped: recovery needs
      // to receive confirmations even when the old config remained unchanged.
      _reader = await DesktopSerialReader.open(port.address);
      _sub = _reader!.stream.listen(
        _byteCtrl.add,
        onError: (e) => _byteCtrl.addError(e),
      );
    }
  }

  Future<void> writeAll(Uint8List bytes) async {
    if (Platform.isAndroid) return _android!.writeAll(bytes);
    var offset = 0;
    while (offset < bytes.length) {
      final n = writeBytes(Uint8List.sublistView(bytes, offset));
      if (n <= 0) throw StateError('串口写入失败');
      offset += n;
    }
  }

  Future<void> close() async {
    if (Platform.isAndroid) {
      return _android!.close();
    }
    // 顺序: 取消上层 sub → 关 reader (停下 native 读线程) → 关 port.
    // 重点: 不调 port.dispose() / reader.dispose(),
    // flutter_libserialport 0.4.0 Windows 下手动 dispose 会和 finalizer 双释放闪退.
    try {
      await _sub?.cancel();
    } catch (_) {}
    _sub = null;
    try {
      if (_reader != null) _onPhase?.call('等待串口接收线程退出');
      await _reader?.close();
    } catch (_) {}
    _reader = null;
    final p = _port;
    _port = null;
    if (p != null) {
      try {
        _onPhase?.call('关闭串口句柄');
        if (p.isOpen) p.close();
      } catch (_) {}
    }
  }

  /// 写字符串 (UTF-8, 不附加换行; 调用方负责加 \n).
  int writeString(String s) {
    if (Platform.isAndroid) return _android!.writeString(s);
    final port = _port;
    if (port == null || !port.isOpen) return 0;
    final bytes = Uint8List.fromList(s.codeUnits);
    return port.write(bytes, timeout: 200);
  }

  /// 写原始字节.
  int writeBytes(List<int> bytes) {
    if (Platform.isAndroid) return _android!.writeBytes(bytes);
    final port = _port;
    if (port == null || !port.isOpen) return 0;
    return port.write(
      bytes is Uint8List ? bytes : Uint8List.fromList(bytes),
      timeout: 200,
    );
  }

  Future<void> dispose() async {
    if (Platform.isAndroid) {
      await _android!.dispose();
      await _byteCtrl.close();
      return;
    }
    await close();
    await _byteCtrl.close();
  }

  /// 对 RP2040 Arduino USB CDC 执行标准 1200-baud touch。
  ///
  /// 支持该机制的固件会在 1200 baud 下 DTR 从 on 变为 off 时重启到 UF2
  /// Bootloader。失败只返回 false，调用方仍可等待用户通过 BOOTSEL/RESET
  /// 手动进入，不能把普通串口设备误判为已经进入烧录模式。
  static Future<bool> touch1200Bootloader(String name) async {
    if (Platform.isAndroid) {
      return AndroidSerialImpl.touch1200Bootloader(name);
    }
    SerialPort? port;
    try {
      port = SerialPort(name);
      if (!port.openReadWrite()) return false;
      final active = SerialPortConfig()
        ..baudRate = 1200
        ..bits = 8
        ..stopBits = 1
        ..parity = SerialPortParity.none
        ..setFlowControl(SerialPortFlowControl.none)
        ..dtr = SerialPortDtr.on
        ..rts = SerialPortRts.off;
      port.config = active;
      await Future<void>.delayed(const Duration(milliseconds: 120));
      final released = SerialPortConfig()
        ..baudRate = 1200
        ..bits = 8
        ..stopBits = 1
        ..parity = SerialPortParity.none
        ..setFlowControl(SerialPortFlowControl.none)
        ..dtr = SerialPortDtr.off
        ..rts = SerialPortRts.off;
      port.config = released;
      await Future<void>.delayed(const Duration(milliseconds: 80));
      return true;
    } catch (_) {
      return false;
    } finally {
      try {
        if (port?.isOpen == true) port?.close();
      } catch (_) {}
      // 与 open/close 主路径一致，不手动 dispose，避免 Windows 上 finalizer
      // 与原生句柄发生二次释放竞态。
    }
  }

  // ============================================================
  // 自动探测设备 (参考全能上位机 _probe_device)
  // ============================================================

  /// 临时打开 [name] 端口, 发 `GetSysInfo\n`, 在 [timeout] 内等设备
  /// 返回 JSON 行 (包含 `Activated`/`Serial` 等字段).
  ///
  /// 成功返回解析后的 JSON Map, 失败 / 超时返回 null.
  /// 注意: 在主 isolate 调用会因 libserialport 同步 FFI 卡 UI 线程,
  /// 批量探测请改用 [searchTargetDevice] (内部跑后台 isolate).
  static Future<Map<String, dynamic>?> probeDevice(
    String name, {
    int baud = 115200,
    Duration timeout = const Duration(milliseconds: 1800),
  }) {
    if (Platform.isAndroid) {
      return AndroidSerialImpl.probeDevice(name, baud: baud, timeout: timeout);
    }
    return _probeDeviceCore(
      name,
      baud: baud,
      timeoutMs: timeout.inMilliseconds,
    );
  }

  /// 判断端口描述是否可能是热成像 USB CDC 设备 (优先尝试).
  /// 与 Python 上位机的过滤策略一致.
  static bool _isLikelyTarget(SerialPortInfo info) {
    final d = info.description.toUpperCase();
    final m = (info.manufacturer ?? '').toUpperCase();
    final blob = '$d $m';
    return blob.contains('USB') ||
        blob.contains('CDC') ||
        blob.contains('ACM') ||
        blob.contains('SERIAL') ||
        // RP2040 默认描述 "Board CDC"
        blob.contains('BOARD');
  }

  /// 扫描全部串口并探测目标设备. 返回 `(端口名, 设备JSON)`,
  /// 没找到返回 `(null, null)`.
  ///
  /// 探测顺序: 描述含 USB/CDC/ACM/BOARD 的端口优先, 其余端口兜底.
  /// 身份应答预算为 [perPortTimeout]，另留 5 秒打开/释放端口预算。
  ///
  /// 整个扫描通过 [Isolate.spawn] 跑在后台 isolate, 避免 libserialport 的
  /// 同步 FFI (openReadWrite / close 等) 卡住 UI 线程. 进度 / 结果通过
  /// SendPort 回主线程；失败不退回 UI isolate 执行阻塞式串口调用。
  static Future<({String? port, Map<String, dynamic>? info})>
  searchTargetDevice({
    int baud = 115200,
    Duration perPortTimeout = const Duration(milliseconds: 1500),
    void Function(String port)? onProbe,
    void Function(String message)? onLog,
    Set<String>? allowedPorts,
  }) async {
    if (Platform.isAndroid) {
      return AndroidSerialImpl.searchTargetDevice(
        baud: baud,
        perPortTimeout: perPortTimeout,
        onProbe: onProbe,
        onLog: onLog,
        allowedPorts: allowedPorts,
      );
    }
    final previous = _searchJob;
    if (previous != null && !previous.scanFinished) {
      throw StateError('上次串口探测尚未释放端口，请等待或拔插设备后重试；必要时重启上位机');
    }
    final job = _searchJob = SerialSearchJob(
      probeBudget: perPortTimeout + const Duration(seconds: 5),
      onProbe: onProbe,
      onLog: onLog,
      onPortAbandoned: (port) {
        if (_quarantinedSearchPorts.add(port)) {
          onLog?.call('$port：句柄尚未确认释放，后续扫描将暂时跳过此端口');
        }
      },
      onPortReleased: _quarantinedSearchPorts.remove,
    );
    // Enumeration runs in the coordinator; each port's native handle and RX
    // reader live in a separate worker so one stuck driver call cannot block
    // the remaining ports. Keep cleanup messages alive for late releases.
    unawaited(
      job.whenReleased.then((_) {
        if (identical(_searchJob, job)) _searchJob = null;
      }),
    );
    return job.run((messages) async {
      await Isolate.spawn<_SearchArgs>(
        _searchIsolateEntry,
        _SearchArgs(
          allowedPorts: allowedPorts?.toList(),
          quarantinedPorts: _quarantinedSearchPorts.toList(),
          baud: baud,
          timeoutMs: perPortTimeout.inMilliseconds,
          sendPort: messages,
        ),
        onError: messages,
        onExit: messages,
      );
    });
  }

  static SerialSearchJob? _searchJob;
  static final Set<String> _quarantinedSearchPorts = <String>{};
  static IdentityHandshake? _activeSearchProbe;
  static bool _searchCancelled = false;

  /// Wait for cooperative cleanup, with a bounded UI wait. The job retains
  /// ownership after a timeout; never kill a worker holding a borrowed handle.
  static Future<void> cancelSearch() async {
    if (Platform.isAndroid) return AndroidSerialImpl.cancelSearch();
    await _searchJob?.cancel();
  }

  /// probeDevice 的纯实现, 不依赖任何 isolate-bound 资源, 可在主或子 isolate 调用.
  static Future<Map<String, dynamic>?> _probeDeviceCore(
    String name, {
    required int baud,
    required int timeoutMs,
    void Function(String)? onLog,
  }) async {
    final service = SerialService(
      onPhase: (phase) => onLog?.call('$name：$phase'),
    );
    try {
      onLog?.call('$name：打开端口并启动接收');
      await service.open(name, baud: baud);
      final handshake = IdentityHandshake(
        bytes: service.bytesStream,
        write: service.writeAll,
        setBaud: service.setBaud,
        perBaudTimeout: Duration(milliseconds: timeoutMs),
        onLog: (message) => onLog?.call('$name：$message'),
      );
      _activeSearchProbe = handshake;
      if (_searchCancelled) handshake.cancel();
      return (await handshake.run([baud]))?.info;
    } catch (e) {
      onLog?.call('$name：探测未完成：$e');
      return null;
    } finally {
      _activeSearchProbe = null;
      onLog?.call('$name：停止接收并释放端口');
      await service.dispose();
      onLog?.call('$name：端口已释放');
    }
  }
}

// ============================================================
// 后台 isolate: 串口探测 worker
// ============================================================

class _SearchArgs {
  final List<String>? allowedPorts;
  final List<String> quarantinedPorts;
  final int baud;
  final int timeoutMs;
  final SendPort sendPort;
  const _SearchArgs({
    required this.allowedPorts,
    required this.quarantinedPorts,
    required this.baud,
    required this.timeoutMs,
    required this.sendPort,
  });
}

Future<void> _searchIsolateEntry(_SearchArgs args) async {
  final commands = ReceivePort();
  var cancelled = false;
  SendPort? activeChildCommands;
  Completer<void>? skipCurrent;
  Completer<void>? cancelCurrent;
  var activeAttempt = 0;
  commands.listen((message) {
    if (message == null) {
      cancelled = true;
      activeChildCommands?.send(null);
      if (cancelCurrent != null && !cancelCurrent.isCompleted) {
        cancelCurrent.complete();
      }
    } else if (message is Map &&
        message['skip'] == activeAttempt &&
        skipCurrent != null &&
        !skipCurrent.isCompleted) {
      skipCurrent.complete();
    }
  });
  args.sendPort.send(commands.sendPort);
  String? foundPort;
  Map<String, dynamic>? foundInfo;
  String? scanError;
  final pendingPortCleanup = <Future<void>>[];
  try {
    args.sendPort.send({'phase': '枚举串口'});
    final ports = SerialService.listPorts()
        .where(
          (p) =>
              (args.allowedPorts == null ||
                  args.allowedPorts!.contains(p.name)) &&
              !args.quarantinedPorts.contains(p.name),
        )
        .toList();
    final ordered = [
      ...ports.where(SerialService._isLikelyTarget),
      ...ports.where((p) => !SerialService._isLikelyTarget(p)),
    ];
    final seen = <String>{};
    var attempt = 0;
    for (final port in ordered) {
      if (cancelled) break;
      if (!seen.add(port.name)) continue;

      attempt++;
      activeAttempt = attempt;
      skipCurrent = Completer<void>();
      cancelCurrent = Completer<void>();
      activeChildCommands = null;
      args.sendPort.send({'probe': port.name, 'attempt': attempt});

      final resultPort = ReceivePort();
      final probeResult = Completer<Map<dynamic, dynamic>>();
      final cleanupDone = Completer<void>();
      var childReportedCompletion = false;
      resultPort.listen((message) {
        if (message is Map && message['commands'] is SendPort) {
          if (activeAttempt == attempt) {
            activeChildCommands = message['commands'] as SendPort;
            if (cancelled) activeChildCommands!.send(null);
          }
        } else if (message is Map && message['phase'] is String) {
          args.sendPort.send({'phase': message['phase'] as String});
        } else if (message is Map && message['probeDone'] == true) {
          childReportedCompletion = true;
          final released = message['released'] == true;
          args.sendPort.send({
            released ? 'portReleased' : 'portAbandoned': port.name,
          });
          if (!probeResult.isCompleted) probeResult.complete(message);
          if (!cleanupDone.isCompleted) cleanupDone.complete();
          resultPort.close();
        } else if (message == null || message is List) {
          // Exiting without an explicit dispose acknowledgement leaves this
          // endpoint quarantined, but the remaining ports can still be tested.
          if (!childReportedCompletion) {
            args.sendPort.send({'portAbandoned': port.name});
            if (!probeResult.isCompleted) {
              probeResult.complete(<dynamic, dynamic>{});
            }
            if (!cleanupDone.isCompleted) cleanupDone.complete();
          }
          resultPort.close();
        }
      });
      pendingPortCleanup.add(cleanupDone.future);

      try {
        await Isolate.spawn<_ProbePortArgs>(
          _probePortIsolateEntry,
          _ProbePortArgs(
            name: port.name,
            baud: args.baud,
            timeoutMs: args.timeoutMs,
            attempt: attempt,
            resultPort: resultPort.sendPort,
          ),
          onExit: resultPort.sendPort,
          onError: resultPort.sendPort,
        );
      } catch (error) {
        // No child was started, so this attempt cannot retain a native handle.
        args.sendPort.send({'portReleased': port.name});
        if (!probeResult.isCompleted) {
          probeResult.complete(<dynamic, dynamic>{});
        }
        if (!cleanupDone.isCompleted) cleanupDone.complete();
        resultPort.close();
        args.sendPort.send({'phase': '${port.name}：无法启动探测线程：$error'});
      }

      final outcome = await Future.any<Object>([
        probeResult.future,
        skipCurrent.future.then<Object>((_) => const _SkippedPort()),
        cancelCurrent.future.then<Object>((_) => const _CancelledPort()),
      ]);
      if (outcome is _CancelledPort) {
        activeChildCommands?.send(null);
        await probeResult.future;
        break;
      }
      if (outcome is _SkippedPort) {
        // Prefer a result that completed at the same time as the deadline.
        if (probeResult.isCompleted) {
          final result = await probeResult.future;
          if (!cancelled &&
              result['released'] == true &&
              result['info'] is Map) {
            foundPort = port.name;
            foundInfo = (result['info'] as Map).cast<String, dynamic>();
            break;
          }
        } else {
          args.sendPort.send({'portAbandoned': port.name});
        }
        activeChildCommands = null;
        continue;
      }

      final result = outcome as Map<dynamic, dynamic>;
      if (!cancelled && result['released'] == true && result['info'] is Map) {
        foundPort = port.name;
        foundInfo = (result['info'] as Map).cast<String, dynamic>();
        break;
      }
      activeChildCommands = null;
    }
  } catch (error) {
    scanError = '串口扫描失败：$error';
    args.sendPort.send({'phase': scanError});
  } finally {
    // Return the result promptly even if a timed-out native call is still
    // unwinding. Keep the channel and coordinator alive for late cleanup.
    args.sendPort.send({
      'scanDone': true,
      'port': foundPort,
      'info': foundInfo,
      'error': ?scanError,
    });
    await Future.wait(pendingPortCleanup);
    commands.close();
  }
  args.sendPort.send({'done': true, 'port': foundPort, 'info': foundInfo});
}

class _SkippedPort {
  const _SkippedPort();
}

class _CancelledPort {
  const _CancelledPort();
}

class _ProbePortArgs {
  const _ProbePortArgs({
    required this.name,
    required this.baud,
    required this.timeoutMs,
    required this.attempt,
    required this.resultPort,
  });

  final String name;
  final int baud, timeoutMs, attempt;
  final SendPort resultPort;
}

Future<void> _probePortIsolateEntry(_ProbePortArgs args) async {
  SerialService._searchCancelled = false;
  SerialService._activeSearchProbe = null;
  final commands = ReceivePort();
  commands.listen((_) {
    SerialService._searchCancelled = true;
    SerialService._activeSearchProbe?.cancel();
  });
  args.resultPort.send({'commands': commands.sendPort});
  Map<String, dynamic>? info;
  var released = false;
  try {
    info = await SerialService._probeDeviceCore(
      args.name,
      baud: args.baud,
      timeoutMs: args.timeoutMs,
      onLog: (message) => args.resultPort.send({'phase': message}),
    );
    // _probeDeviceCore returns only after SerialService.dispose completes.
    released = true;
  } catch (error) {
    args.resultPort.send({'phase': '${args.name}：探测或释放端口失败：$error'});
  } finally {
    args.resultPort.send({
      'probeDone': true,
      'attempt': args.attempt,
      'released': released,
      'info': info,
    });
    commands.close();
  }
}
