/// 应用级状态: 串口连接 / 设备激活 / 热像数据 / 显示参数. 用 ChangeNotifier
/// 暴露给 UI, 由 provider 注入.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io' show Platform, HttpClient;
import 'dart:math' as math;
import 'dart:typed_data';
import 'starthermal/controller.dart';
import 'starthermal/baud_settings.dart';
import 'starthermal/protocol.dart';
import 'starthermal/render_config.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:flutter/foundation.dart';

import 'audio/temperature_alarm_audio.dart';
import 'filters/kalman.dart';
import 'firmware/firmware_update.dart';
import 'fusion/fusion.dart';
import 'protocol/frame_parser.dart';
import 'protocol/temperature_calibration.dart';
import 'protocol/temperature_alarm.dart';
import 'protocol/thermal_view_config.dart';
import 'render/render_params.dart';
import 'render/realtime_ai_session.dart';
import 'render/photo_ai_runtime.dart';
import 'render/photo_ai_model.dart';
import 'render/mobile_ai_backend.dart';
import 'render/ai_super_resolution.dart';
import 'serial/serial_service.dart';
import 'serial/identity_handshake.dart';
import 'storage/capture_service.dart';
import 'logging/app_log_service.dart';
import 'temperature/temperature_history_store.dart';
import 'temperature/temperature_recorder.dart';
import 'package:geolocator/geolocator.dart' as geo;

enum ConnectionStatus { disconnected, scanning, connecting, connected }

class LogEntry {
  final DateTime time;
  final String level; // info / warn / err / tx / rx
  final String category;
  final String text;
  const LogEntry(
    this.time,
    this.level,
    this.text, {
    this.category = 'host.general',
  });
}

class AppState extends ChangeNotifier {
  final SerialService _serial = SerialService();
  StarThermalController? starthermal;
  bool get isStarThermal => starthermal != null;
  bool get requiresActivation => !isStarThermal;
  IdentityHandshake? _identityHandshake;
  int _connectionGeneration = 0;
  int _searchGeneration = 0;
  bool _connectInProgress = false;

  final SerialService _alarmModuleSerial = SerialService();
  final TemperatureAlarmAudioController _temperatureAlarmAudio =
      TemperatureAlarmAudioController();
  late final FrameParser _parser;
  bool _disposed = false;
  Timer? _renderLogTimer;
  String? _pendingRenderLog;

  StreamSubscription<Uint8List>? _byteSub;
  StreamSubscription<Uint8List>? _alarmModuleByteSub;
  Timer? _thermalHeartbeat;
  Timer? _visibleHeartbeat;

  /// 掩插检测: 周期查看 native port 是否还开着. libserialport
  /// 在 Windows 上设备拔出后不会立刻在读流上报错, 必须主动轮询.
  Timer? _portWatchdog;

  /// 自动重连计时器.
  Timer? _reconnectTimer;

  /// 是否为用户主动断开 (点击断开按钮). 为 true 时不启动重连.
  bool _userDisconnect = false;

  /// 上次成功连接的端口 / 波特率, 用于重连优先尝试同一个端口.
  String? _lastPort;
  int _lastBaud = 115200;
  int get currentBaud => starthermal?.client.baud ?? _lastBaud;

  // ---------------- 连接 ----------------
  ConnectionStatus status = ConnectionStatus.disconnected;
  String? currentPort;
  String? deviceSerial;
  bool isActivated = false;
  Map<String, dynamic>? deviceInfo;

  /// 激活时间 (设备 GetSysInfo 返回的 ActivateTime, 字符串原样保留).
  String? activateTime;

  /// 保修截止时间 (设备 GetSysInfo 返回的 WarrantyTime).
  String? warrantyTime;

  /// 当前连接设备的统一身份。设备信息尚未回读时返回未知身份。
  FirmwareDeviceIdentity get firmwareIdentity =>
      FirmwareDeviceIdentity.fromDeviceInfo(deviceInfo);

  /// standard 设备没有摄像头 / 可见光链路。
  ///
  /// 未知设备暂不主动隐藏功能，保持旧版 Studio 的兼容行为；只有明确
  /// 识别为 standard 后才启用限制。
  bool get isStandardThermalDevice =>
      status == ConnectionStatus.connected &&
      firmwareIdentity.hardwareProfile == FirmwareHardwareProfile.standard;

  bool get supportsVisibleLight => !isStandardThermalDevice && !isStarThermal;

  // ---------------- 推流 ----------------
  bool thermalStreamEnabled = false;
  bool visibleStreamEnabled = false;
  ThermalViewConfig? thermalViewConfig;
  TemperatureCalibration? deviceCalibration;
  CalibrationCurve deviceCalibrationCurve = CalibrationCurve.identity;
  bool deviceSupportsCalibrationV2 = false;
  Completer<TemperatureCalibration>? _calibrationCompleter;
  bool _awaitingLegacyCalibration = false;
  Completer<Map<String, dynamic>>? _calibrationV2Response;
  final List<CalibrationKnot> _calibrationV2ReadPoints = [];
  int? _calibrationV2ReadTransaction;
  TemperatureAlarmConfig? temperatureAlarmConfig;
  Completer<TemperatureAlarmConfig>? _alarmConfigCompleter;

  // Alarm event state is kept separately from configuration so the fixed !A
  // event can update the high-priority UI without waiting for a JSON roundtrip.
  bool highAlarmActive = false;
  bool lowAlarmActive = false;
  double? highAlarmTemperature;
  double? lowAlarmTemperature;
  int alarmTransitionSerial = 0;

  // Optional second USB serial port for a very small buzzer MCU. The host
  // forwards only the fixed !A event line; the module never has to understand
  // camera frames, JSON, or the configuration protocol.
  bool alarmModuleConnected = false;
  String? alarmModulePort;
  int alarmModuleBaud = 115200;
  String? alarmModuleLastError;

  bool get anyTemperatureAlarmActive => highAlarmActive || lowAlarmActive;
  TemperatureAlarmSound get temperatureAlarmSound =>
      _temperatureAlarmAudio.sound;
  double get temperatureAlarmVolume => _temperatureAlarmAudio.volume;
  bool get temperatureAlarmAudioReady => _temperatureAlarmAudio.ready;
  String? get temperatureAlarmAudioError => _temperatureAlarmAudio.lastError;

  // ---------------- 数据 ----------------
  double tMax = 0, tMin = 0, tAvg = 0;
  Float32List? thermalFrame; // 已垂直翻转到屏幕方向的原始温度矩阵
  int thermalWidth = 32;
  int thermalHeight = 24;
  Uint16List? visibleFrame; // 原始 RGB565 (未旋转, 仅供调试/导出使用)

  /// 可见光 RGB888 (顺时针旋转 90° 后), 长度 = visibleWidth * visibleHeight * 3.
  Uint8List? visibleRgb888;

  /// 旋转后的可见光宽 / 高 (原始宽高互换).
  int visibleWidth = 0;
  int visibleHeight = 0;

  // 滤波
  final KalmanFilter1D _kMax = KalmanFilter1D();
  final KalmanFilter1D _kMin = KalmanFilter1D();
  final KalmanFilter1D _kAvg = KalmanFilter1D();
  final KalmanFilter2D _kPix = KalmanFilter2D();
  bool kalmanScalarEnabled = true;
  bool kalmanPixelEnabled = false;

  // 平均温度异常剔除: 维护最近 7 帧, 若新值偏离中位数 > 阈值则替换为上次合法值.
  final List<double> _avgRecent = [];
  double? _lastValidAvg;

  /// 偏离中位数超过此值 (°C) 视为异常.
  double avgOutlierThreshold = 8.0;

  // ---------------- 显示 ----------------
  /// 统一的渲染参数 (插值+双边滤波+调色盘+融合). 实时画面与图片下载 Tab 共用同一份.
  RenderParams renderParams = const RenderParams();
  final RealtimeAiSession realtimeAi = RealtimeAiSession();
  bool _interpolateLive = false;
  bool get interpolateLive => _interpolateLive;
  void setInterpolateLive(bool value) {
    if (_interpolateLive == value) return;
    _interpolateLive = value;
    _log(
      'info',
      '实时画面插值${value ? '已开启' : '已关闭'}',
      category: 'host.display.interpolation',
    );
    notifyListeners();
  }

  bool get realtimeAiEnabled => realtimeAi.enabled;
  RenderParams? _beforeStarThermalRenderParams;

  // ---------------- 日志 ----------------
  final List<LogEntry> logs = [];
  static const int maxLogs = 500;

  // ---------------- 串口缓冲 (供命令行回显) ----------------
  final BytesBuilder _textBuf = BytesBuilder(copy: false);
  final List<int> _photoAlarmTapBytes = <int>[];
  bool _photoAlarmTapCapturing = false;
  // JSON 兜底 flush: 当 _textBuf 累计形如 "{..." 但尚未遇到 \n 时, 启一个
  // 100ms 定时器, 超时后强制把 buffer 作为一行送进 _consumeTextLine. 用于
  // 兼容固件 GetSysInfo 响应不带换行 / FrameParser 偶发滞留尾字节的情况.
  Timer? _jsonFlushTimer;

  AppState() {
    MobileAiSettings.preferred.addListener(_submitRealtimeAi);
    realtimeAi.addListener(_onRealtimeAiChanged);
    _parser = FrameParser(
      onThermal: _onThermalFrame,
      onVisible: _onVisibleFrame,
      onPassthrough: _onPassthrough,
    );
    // 后台周期刷新位置缓存. 拍摄/录制点击零延迟直接读取缓存,
    // 不再阻塞用户操作 (GPS+反向地理编码最长可能耗时 10s 量级).
    _refreshLocationCache();
    _locationRefreshTimer = Timer.periodic(
      const Duration(seconds: 60),
      (_) => _refreshLocationCache(),
    );
    unawaited(_initializeTemperatureAlarmAudio());
  }

  void _onRealtimeAiChanged() {
    if (!_disposed) notifyListeners();
  }

  PhotoAiModel _realtimeAiModel = PhotoAiModel.realtimeDefault;
  PhotoAiModel get realtimeAiModel => _realtimeAiModel;

  void setRealtimeAiModel(PhotoAiModel model) {
    if (_realtimeAiModel == model ||
        !PhotoAiModel.platformModels.contains(model)) {
      return;
    }
    _realtimeAiModel = model;
    realtimeAi.clear();
    _submitRealtimeAi();
    notifyListeners();
  }

  void setRealtimeAiEnabled(bool enabled) {
    if (enabled && !PhotoAiRuntime.available(_realtimeAiModel)) {
      return;
    }
    realtimeAi.setEnabled(enabled);
    _log(
      'info',
      '实时 AI${enabled ? '已开启' : '已关闭'}',
      category: 'host.display.ai',
    );
    _submitRealtimeAi();
  }

  /// Apply the user-selected live preset in one configuration change.
  void applyRealtimeAiPreset() {
    if (status != ConnectionStatus.connected ||
        PhotoAiRuntime.shared.cudaCapability?.available != true ||
        !PhotoAiRuntime.available(PhotoAiModel.calibratedLive)) {
      return;
    }
    _realtimeAiModel = PhotoAiModel.calibratedLive;
    renderParams = renderParams.copyWith(
      upsampleScale: 2,
      upsampleMethod: UpsampleMethod.bicubic,
      bilateralEnabled: false,
    );
    kalmanScalarEnabled = true;
    kalmanPixelEnabled = false;
    _kMax.reset();
    _kMin.reset();
    _kAvg.reset();
    _kPix.reset();
    AppLog.info('host.display.ai.preset', '应用实时 AI 预设');
    if (realtimeAiEnabled) {
      realtimeAi.clear();
    } else {
      realtimeAi.setEnabled(true);
    }
    _submitRealtimeAi();
    notifyListeners();
  }

  void _submitRealtimeAi() {
    final frame = thermalFrame;
    if (!realtimeAiEnabled || frame == null) return;
    realtimeAi.submit(
      PhotoRenderInput(
        temperatures: frame,
        aiModel: _realtimeAiModel,
        backend: MobileAiSettings.preferred.value,
        width: thermalWidth,
        height: thermalHeight,
        params: renderParams,
        visibleRgb: supportsVisibleLight ? visibleRgb888 : null,
        visibleW: supportsVisibleLight ? visibleWidth : 0,
        visibleH: supportsVisibleLight ? visibleHeight : 0,
      ),
    );
  }

  Future<void> _initializeTemperatureAlarmAudio() async {
    await _temperatureAlarmAudio.initialize();
    await _temperatureAlarmAudio.syncAlarm(active: anyTemperatureAlarmActive);
    if (!_disposed) notifyListeners();
  }

  // ---------------- 位置缓存 (供拍摄/录制即时使用) ----------------
  // 计时器引用必须保留以防被 GC; 用 ignore 抑制 unused_field 警告.
  // ignore: unused_field
  Timer? _locationRefreshTimer;
  double? _cachedLat;
  double? _cachedLng;
  double? _cachedAlt;
  String? _cachedPlace;
  Future<void>? _locationRefreshInFlight;

  Future<void> _refreshLocationCache() async {
    // 同时只允许一份刷新 in-flight; 后续触发直接 return.
    if (_locationRefreshInFlight != null) return;
    final f = () async {
      final loc = await _tryGetLocation();
      if (loc == null) return;
      _cachedLat = loc.$1;
      _cachedLng = loc.$2;
      _cachedAlt = loc.$3;
      final place = await _reverseGeocode(loc.$1, loc.$2);
      if (place != null && place.isNotEmpty) {
        _cachedPlace = place;
      }
    }();
    _locationRefreshInFlight = f;
    try {
      await f;
    } finally {
      _locationRefreshInFlight = null;
    }
  }

  // ============================================================
  // 串口控制
  // ============================================================

  List<SerialPortInfo> listPorts() => SerialService.listPorts();

  /// 自动搜索热成像设备并连接.
  ///
  /// 流程: 状态置为 scanning -> 枚举端口 -> 逐个发 `GetSysInfo` 探测 ->
  /// 找到目标后用 [open] 正常打开 + 沿用现有字节回调链.
  ///
  /// 返回 true 表示连接成功. 若已连接会先断开重连. 探测期间会刷新 UI 显示
  /// "正在搜索 COMx" 进度日志.
  Future<bool> autoSearchAndConnect({
    int baud = 115200,
  }) => AppLog.run('host.connection.scan', '自动搜索设备 @ $baud bps', () async {
    if (_disposed || _connectInProgress) return false;
    if (status == ConnectionStatus.connected) {
      await disconnect();
    }
    if (status == ConnectionStatus.scanning ||
        status == ConnectionStatus.connecting) {
      return false;
    }
    status = ConnectionStatus.scanning;
    final searchGeneration = ++_searchGeneration;
    _log('info', '开始自动搜索热成像设备...');
    notifyListeners();

    try {
      ({String? port, Map<String, dynamic>? info}) found = (
        port: null,
        info: null,
      );
      final probeBaud = baud;
      var foundBaud = probeBaud;
      final rates = {probeBaud, ...starThermalSupportedBauds};
      for (final speed in rates) {
        if (status != ConnectionStatus.scanning ||
            searchGeneration != _searchGeneration) {
          return false;
        }
        found = await SerialService.searchTargetDevice(
          baud: speed,
          onLog: (message) {
            if (!_disposed && searchGeneration == _searchGeneration) {
              _log('info', message);
            }
          },
          onProbe: (p) {
            if (_disposed || searchGeneration != _searchGeneration) return;
            _log('info', '探测 $p @ $speed ...');
            notifyListeners();
          },
        );
        if (searchGeneration != _searchGeneration) return false;
        if (found.port != null) {
          foundBaud = speed;
          break;
        }
      }

      if (found.port == null) {
        status = ConnectionStatus.disconnected;
        _log('warn', '未发现热成像设备（探测速率：${rates.join("、")}），请检查 USB 连接及授权');
        notifyListeners();
        return false;
      }

      _log('info', '发现设备 @ ${found.port}, 准备连接');
      notifyListeners();
      // 扫描隔中用户可能已手动连上, 这里二次判定, 避免反复抹去流.
      if (status == ConnectionStatus.connected ||
          status == ConnectionStatus.connecting) {
        _log('info', '扫描期间已有连接动作, 放弃自动结果');
        if (found.info != null) {
          _absorbDeviceInfo(found.info!);
          notifyListeners();
        }
        return status == ConnectionStatus.connected;
      }
      // The probe has released the port; this is a handoff, not a competing search.
      status = ConnectionStatus.disconnected;
      await connect(
        found.port!,
        baud: foundBaud,
        autoSelectBaud: baud == 115200 && isStarThermalInfo(found.info ?? {}),
      );
      return status == ConnectionStatus.connected;
    } catch (e) {
      if (!_disposed && searchGeneration == _searchGeneration) {
        if (status == ConnectionStatus.scanning) {
          status = ConnectionStatus.disconnected;
        }
        _log('err', '串口搜索失败：$e');
      }
      return false;
    }
  });

  Future<void> connect(
    String portName, {
    int baud = 115200,
    bool autoSelectBaud = false,
  }) => AppLog.run('host.device.connect', 'connect', () async {
    // Reserve the operation before its first await (scan cancellation or
    // disconnect), so repeated clicks cannot open/close the same handle twice.
    if (_disposed || _connectInProgress) return;
    _connectInProgress = true;
    try {
      await _connect(portName, baud: baud, autoSelectBaud: autoSelectBaud);
    } catch (e) {
      if (!_disposed) {
        if (status != ConnectionStatus.connected) {
          status = ConnectionStatus.disconnected;
        }
        _log('err', '连接未开始：$e');
      }
    } finally {
      _connectInProgress = false;
    }
  });

  Future<void> _connect(
    String portName, {
    required int baud,
    bool autoSelectBaud = false,
  }) async {
    if (alarmModuleConnected && alarmModulePort == portName) {
      throw StateError('该串口已连接为 USB 蜂鸣器模块，请选择热成像设备端口');
    }
    // 手动连接优先级最高: 如果正在自动扫描, 立即打断扫描后接手.
    if (status == ConnectionStatus.scanning) {
      _log('info', '手动连接请求, 中断自动搜索');
      ++_searchGeneration;
      await SerialService.cancelSearch();
      if (_disposed) return;
      status = ConnectionStatus.disconnected;
    }
    if (status == ConnectionStatus.connected) await disconnect();
    status = ConnectionStatus.connecting;
    final generation = ++_connectionGeneration;
    notifyListeners();
    try {
      final preferences = await SharedPreferences.getInstance();
      final initialBaud = autoSelectBaud ? 115200 : baud;
      await _serial.open(portName, baud: initialBaud);
      if (generation != _connectionGeneration) {
        await _serial.close();
        return;
      }
      currentPort = portName;
      _lastPort = portName;
      _lastBaud = initialBaud;
      _userDisconnect = false;
      _stopReconnectLoop();

      _byteSub = _serial.bytesStream.listen(
        _onBytes,
        onError: (e) {
          _log('err', '串口读错误: $e');
          if (_identityHandshake == null) _handleUnexpectedDisconnect();
        },
        onDone: () {
          _log('warn', '串口读流结束 (设备可能被拔出)');
          if (_identityHandshake == null) _handleUnexpectedDisconnect();
        },
        cancelOnError: false,
      );
      final handshake = _identityHandshake = IdentityHandshake(
        bytes: _serial.bytesStream,
        write: _serial.writeAll,
        setBaud: _serial.setBaud,
        onLog: (message) => _log('info', '$portName：$message'),
      );
      final rates = {initialBaud, ...starThermalSupportedBauds};
      final match = await handshake.run(rates);
      if (generation != _connectionGeneration) return;
      _identityHandshake = null;
      if (match == null) {
        throw StateError('串口已打开，但在 ${rates.join('、')} 均未收到有效设备信息');
      }
      final identity = match.info;
      _lastBaud = match.baud;
      status = ConnectionStatus.connected;
      if (isStarThermalInfo(identity)) {
        final serial =
            (identity['thermalModuleSerialNumber'] ??
                    identity['SerialNum'] ??
                    identity['Serial'])
                ?.toString();
        final cachedBaud = serial == null || serial.isEmpty
            ? null
            : preferences.getInt('starthermal.qualifiedBaud.$serial');
        final configuredMaxBaud = preferences.getInt(
          starThermalMaxBaudPreferenceKey,
        );
        final maxAutoBaud =
            starThermalMaxAutoBaudOptions.contains(configuredMaxBaud)
            ? configuredMaxBaud!
            : defaultStarThermalMaxAutoBaud;
        final manualKey = serial == null || serial.isEmpty
            ? null
            : 'starthermal.manualBaud.$serial';
        var manualBaud = manualKey == null
            ? null
            : preferences.getInt(manualKey);
        if (manualBaud == null && !autoSelectBaud && initialBaud != 115200) {
          manualBaud = initialBaud;
          if (manualKey != null) {
            await preferences.setInt(manualKey, manualBaud);
          }
        }
        final controller = StarThermalController(
          info: identity,
          onInfo: (value) {
            _absorbDeviceInfo(value);
            notifyListeners();
          },
          onTemperature: (temperatures, max, min, avg) {
            if (starthermal == null) return;
            thermalStreamEnabled = true;
            _onThermalFrame(max, min, avg, 120, 90, temperatures);
          },
          write: (line) => _serial.writeAll(Uint8List.fromList(line.codeUnits)),
          writeBytes: _serial.writeAll,
          setBaud: (value) async {
            await _serial.setBaud(value);
            _lastBaud = value;
          },
          baud: _lastBaud,
          autoProbeBaud:
              manualBaud == null && (autoSelectBaud || initialBaud == 115200),
          maxAutoBaud: maxAutoBaud,
          tolerateBaud:
              preferences.getBool(starThermalBaudTolerancePreferenceKey) ??
              defaultStarThermalBaudTolerance,
          cachedBaud: cachedBaud,
          manualBaud: manualBaud,
          onBaudQualified: (result) async {
            final sampleSummary = result.tolerated
                ? '容忍模式通过，未验证连续完整响应，不计入稳定缓存'
                : result.samples == 0
                ? '无法切换到该速率'
                : '${result.samples - result.failures}/${result.samples} 次完整响应';
            _log(
              result.stable ? 'info' : 'warn',
              '波特率试探 ${result.baud}: $sampleSummary，'
              '${result.tolerated ? '吞吐未测量' : '吞吐 ${result.bytesPerSecond.toStringAsFixed(0)} B/s'}',
            );
            if (result.stable && serial != null && serial.isNotEmpty) {
              await preferences.setInt(
                'starthermal.qualifiedBaud.$serial',
                result.baud,
              );
            }
          },
          onManualBaudChanged: (value) async {
            if (manualKey == null) return;
            if (value == 115200) {
              await preferences.remove(manualKey);
            } else {
              await preferences.setInt(manualKey, value);
            }
          },
        );
        starthermal = controller;
        thermalWidth = 120;
        thermalHeight = 90;
        _beforeStarThermalRenderParams = renderParams;
        renderParams = starThermalProjectionParams(renderParams);
        kalmanScalarEnabled = false;
        controller.addListener(_onStarThermalChanged);
        _absorbDeviceInfo(identity);
        _startPortWatchdog();
        notifyListeners();
        await controller.initialize();
      } else {
        _absorbDeviceInfo(identity);
        _startPortWatchdog();
        sendCommand('alarm get');
        if (Platform.isAndroid || Platform.isWindows) setThermalStream(true);
      }
      if (generation != _connectionGeneration) return;
      _log('info', '已连接 $portName @ $_lastBaud');
    } catch (e) {
      if (generation != _connectionGeneration) return;
      _identityHandshake = null;
      await _teardownConnection(reason: '连接失败');
      _log('err', '打开失败: $e');
    }
    notifyListeners();
  }

  void _onStarThermalChanged() {
    if (starthermal == null || _disposed) return;
    thermalStreamEnabled = starthermal!.active;
    if (!thermalStreamEnabled) {
      thermalFrame = null;
      realtimeAi.clear();
    }
    _lastBaud = starthermal!.client.baud;
    notifyListeners();
  }

  Future<void> disconnect() =>
      AppLog.run('host.device.disconnect', 'disconnect', () async {
        ++_searchGeneration;
        try {
          await SerialService.cancelSearch();
        } catch (e) {
          if (!_disposed) _log('err', '停止搜索：$e');
        }
        _userDisconnect = true;
        _stopReconnectLoop();
        await _teardownConnection(reason: '已断开串口');
      });

  /// 内部: 拆除当前连接资源 (不改 _userDisconnect / 不动重连逻辑).
  Future<void> _teardownConnection({required String reason}) async {
    ++_connectionGeneration;
    _identityHandshake?.cancel();
    _identityHandshake = null;
    realtimeAi.setEnabled(false);
    _stopPortWatchdog();
    final cb = starthermal;
    starthermal = null;
    if (cb != null) {
      cb.removeListener(_onStarThermalChanged);
      try {
        if (cb.bridge == null) {
          await _serial.writeAll(
            Uint8List.fromList('StopY16Stream\nEndTransfer\n'.codeUnits),
          );
        }
      } catch (_) {}
      cb.dispose();
      // Restore device-specific processing, while keeping the shared palette
      // the user selected for every live projection during this connection.
      final selectedPalette=renderParams.colormapName;
      renderParams=(_beforeStarThermalRenderParams ?? renderParams)
          .copyWith(colormapName:selectedPalette);
      _beforeStarThermalRenderParams = null;
    }
    _stopThermalHeartbeat();
    _stopVisibleHeartbeat();
    // 同步关闭推流开关, 避免下次连接后 UI 仍显示打开状态造成困惑.
    thermalStreamEnabled = false;
    visibleStreamEnabled = false;
    thermalViewConfig = null;
    thermalWidth = 32;
    thermalHeight = 24;
    deviceCalibration = null;
    deviceCalibrationCurve = CalibrationCurve.identity;
    deviceSupportsCalibrationV2 = false;
    temperatureAlarmConfig = null;
    // The thermal source is gone, so clear any latched buzzer state instead of
    // leaving a separately connected module sounding forever on stale data.
    _forwardTemperatureAlarmEvent(
      TemperatureAlarmEvent(
        kind: TemperatureAlarmKind.high,
        active: false,
        temperature: highAlarmTemperature ?? tMax,
      ),
    );
    _forwardTemperatureAlarmEvent(
      TemperatureAlarmEvent(
        kind: TemperatureAlarmKind.low,
        active: false,
        temperature: lowAlarmTemperature ?? tMin,
      ),
    );
    highAlarmActive = false;
    lowAlarmActive = false;
    highAlarmTemperature = null;
    lowAlarmTemperature = null;
    _syncTemperatureAlarmAudio();
    _photoAlarmTapBytes.clear();
    _photoAlarmTapCapturing = false;
    final alarmCompleter = _alarmConfigCompleter;
    _alarmConfigCompleter = null;
    if (alarmCompleter != null && !alarmCompleter.isCompleted) {
      alarmCompleter.completeError(StateError('设备已断开，温度报警操作已取消'));
    }
    _awaitingLegacyCalibration = false;
    final calibrationCompleter = _calibrationCompleter;
    _calibrationCompleter = null;
    if (calibrationCompleter != null && !calibrationCompleter.isCompleted) {
      calibrationCompleter.completeError(StateError('设备已断开，温度校准操作已取消'));
    }
    final calibrationV2 = _calibrationV2Response;
    _calibrationV2Response = null;
    if (calibrationV2 != null && !calibrationV2.isCompleted) {
      calibrationV2.completeError(StateError('设备已断开，分段校准操作已取消'));
    }
    renderParams = renderParams.copyWith(
      thermalView: const ThermalViewParams(),
    );
    try {
      await _byteSub?.cancel();
    } catch (_) {}
    _byteSub = null;
    await _serial.close();
    _parser.reset();
    status = ConnectionStatus.disconnected;
    currentPort = null;
    thermalFrame = null;
    realtimeAi.clear();
    visibleFrame = null;
    visibleRgb888 = null;
    visibleWidth = 0;
    visibleHeight = 0;
    isActivated = false;
    deviceInfo = null;
    deviceSerial = null;
    activateTime = null;
    warrantyTime = null;
    _log('info', reason);
    notifyListeners();
  }

  /// 检测到非主动断开 (读错/读完/watchdog) 后调用: 释放连接并启动自动重连循环.
  void _handleUnexpectedDisconnect() {
    if (status == ConnectionStatus.disconnected) return;
    _teardownConnection(reason: '设备已断开, 准备重连');
    if (!_userDisconnect) {
      _startReconnectLoop();
    }
  }

  // ============================================================
  // 掩插看门狗 + 重连循环
  // ============================================================

  void _startPortWatchdog() {
    _portWatchdog?.cancel();
    _portWatchdog = Timer.periodic(const Duration(milliseconds: 1500), (_) {
      if (status != ConnectionStatus.connected) return;
      if (!_serial.isOpen) {
        _log('warn', '检测到串口已关闭 (拔出?)');
        _handleUnexpectedDisconnect();
      }
    });
  }

  void _stopPortWatchdog() {
    _portWatchdog?.cancel();
    _portWatchdog = null;
  }

  void _startReconnectLoop() {
    if (_reconnectTimer != null) return;
    _log('info', '启动自动重连 (每 3s 重试)');
    _reconnectTimer = Timer.periodic(const Duration(seconds: 3), (_) async {
      if (_userDisconnect) {
        _stopReconnectLoop();
        return;
      }
      if (status == ConnectionStatus.connected ||
          status == ConnectionStatus.connecting ||
          status == ConnectionStatus.scanning) {
        return;
      }
      // 优先尝试上次端口, 失败再全局扫描.
      if (_lastPort != null) {
        final ports = SerialService.listPorts().map((e) => e.name).toList();
        if (ports.contains(_lastPort)) {
          await connect(
            _lastPort!,
            baud: _lastBaud,
            autoSelectBaud: isStarThermalInfo(deviceInfo ?? {}),
          );
          if (status == ConnectionStatus.connected) {
            _stopReconnectLoop();
            return;
          }
        }
      }
      final ok = await autoSearchAndConnect(baud: _lastBaud);
      if (ok) _stopReconnectLoop();
    });
  }

  void _stopReconnectLoop() {
    _reconnectTimer?.cancel();
    _reconnectTimer = null;
  }

  /// 发送一行命令 (自动加 \n, 同步回显日志).
  void sendCommand(String line) {
    if (!_serial.isOpen) {
      _log('warn', '串口未连接, 忽略: $line');
      return;
    }
    if (isStarThermal) {
      _log('warn', 'StarThermal 请使用设备控制入口');
      return;
    }
    final trimmed = line.trim();
    final normalized = trimmed.toLowerCase();
    if (isStandardThermalDevice &&
        (normalized == 'vstream' || normalized == 'vstream stoped')) {
      _log('warn', '普通热成像不支持可见光推流, 忽略: $trimmed');
      return;
    }
    _serial.writeString('$trimmed\n');
    _log('tx', '> $trimmed');
  }

  Future<Map<String, dynamic>> _sendCalibrationV2Command(
    String command, {
    Duration timeout = const Duration(milliseconds: 2500),
  }) async {
    if (status != ConnectionStatus.connected || !_serial.isOpen) {
      throw StateError('请先连接热成像设备');
    }
    if (_photoMode) throw StateError('设备图库正在传输，请稍后再试');
    if (_calibrationV2Response != null || _calibrationCompleter != null) {
      throw StateError('已有温度校准操作正在进行');
    }
    final completer = Completer<Map<String, dynamic>>();
    _calibrationV2Response = completer;
    sendCommand(command);
    try {
      return await completer.future.timeout(
        timeout,
        onTimeout: () => throw TimeoutException('设备未响应分段温度校准命令'),
      );
    } finally {
      if (identical(_calibrationV2Response, completer)) {
        _calibrationV2Response = null;
      }
    }
  }

  Future<CalibrationCurve> fetchTemperatureCalibrationCurve() async {
    _calibrationV2ReadPoints.clear();
    _calibrationV2ReadTransaction = null;
    try {
      final response = await _sendCalibrationV2Command(
        'calibration2 get',
        timeout: const Duration(milliseconds: 1600),
      );
      final state = CalibrationV2State.tryParse(response);
      if (state == null) throw const FormatException('设备返回了无效的 v2 校准状态');
      deviceSupportsCalibrationV2 = true;
      if (state.mode != 2 || state.pointCount == 0) {
        final curve = CalibrationCurve.linear(
          gain: state.fallbackGain,
          offset: state.fallbackOffset,
          persisted: state.persisted,
          crc32: state.crc32,
          generation: state.generation,
        );
        deviceCalibration = TemperatureCalibration(
          gain: state.fallbackGain,
          offset: state.fallbackOffset,
          persisted: state.persisted,
          operation: 'get_v2',
        );
        deviceCalibrationCurve = curve;
        notifyListeners();
        return curve;
      }
      final deadline = DateTime.now().add(const Duration(milliseconds: 2500));
      while (_calibrationV2ReadTransaction == state.transactionId &&
          _calibrationV2ReadPoints.length < state.pointCount &&
          DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      if (_calibrationV2ReadPoints.length != state.pointCount) {
        throw StateError(
          '分段校准回读不完整：收到 ${_calibrationV2ReadPoints.length}/${state.pointCount} 个折点',
        );
      }
      final curve = CalibrationCurve.piecewise(
        List<CalibrationKnot>.from(_calibrationV2ReadPoints),
        persisted: state.persisted,
        crc32: state.crc32,
        generation: state.generation,
      );
      if (curve.crc32 != computeCalibrationCurveCrc32(curve.knots)) {
        throw StateError('分段校准回读 CRC 校验失败');
      }
      final validation = curve.validate();
      if (!validation.valid) throw StateError(validation.errors.join('；'));
      deviceCalibrationCurve = curve;
      deviceCalibration = TemperatureCalibration(
        gain: state.fallbackGain,
        offset: state.fallbackOffset,
        persisted: state.persisted,
        operation: 'get_v2_piecewise',
      );
      notifyListeners();
      return curve;
    } on TimeoutException {
      deviceSupportsCalibrationV2 = false;
      final legacy = await fetchTemperatureCalibration();
      final curve = CalibrationCurve.linear(
        gain: legacy.gain,
        offset: legacy.offset,
        persisted: legacy.persisted,
      );
      deviceCalibrationCurve = curve;
      notifyListeners();
      return curve;
    }
  }

  Future<CalibrationCurve> resetTemperatureCalibrationCurve() async {
    if (deviceSupportsCalibrationV2) {
      final response = await _sendCalibrationV2Command(
        'calibration2 reset',
        timeout: const Duration(seconds: 5),
      );
      final state = CalibrationV2State.tryParse(response);
      if (state == null || !state.persisted) {
        throw StateError('设备未确认恢复默认校准');
      }
      deviceCalibrationCurve = CalibrationCurve.linear(
        gain: 1,
        offset: 0,
        persisted: true,
        crc32: state.crc32,
        generation: state.generation,
      );
      deviceCalibration = const TemperatureCalibration(
        gain: 1,
        offset: 0,
        persisted: true,
        operation: 'reset_v2',
      );
      notifyListeners();
      return deviceCalibrationCurve;
    }
    final result = await resetTemperatureCalibration();
    deviceCalibrationCurve = CalibrationCurve.linear(
      gain: result.gain,
      offset: result.offset,
      persisted: result.persisted,
    );
    return deviceCalibrationCurve;
  }

  Future<CalibrationCurve> applyTemperatureCalibrationCurve(
    CalibrationCurve curve, {
    required TemperatureCalibration fallbackLinear,
  }) async {
    // A device already identified as v1/legacy cannot understand the v2
    // transaction at all. Write the independently optimized compatibility
    // line immediately instead of validating or probing the piecewise curve.
    if (curve.kind == CalibrationCurveKind.piecewise &&
        !deviceSupportsCalibrationV2) {
      if (!fallbackLinear.isWithinDeviceLimits) {
        throw ArgumentError('兼容单直线超出设备允许的斜率或偏移范围');
      }
      final result = await applyTemperatureCalibration(
        gain: fallbackLinear.gain,
        offset: fallbackLinear.offset,
      );
      deviceCalibrationCurve = CalibrationCurve.linear(
        gain: result.gain,
        offset: result.offset,
        persisted: result.persisted,
      );
      notifyListeners();
      return deviceCalibrationCurve;
    }
    final validation = curve.validate();
    if (!validation.valid) throw ArgumentError(validation.errors.join('；'));
    if (curve.kind != CalibrationCurveKind.piecewise) {
      final result = await applyTemperatureCalibration(
        gain: curve.gain,
        offset: curve.offset,
      );
      deviceCalibrationCurve = CalibrationCurve.linear(
        gain: result.gain,
        offset: result.offset,
        persisted: result.persisted,
      );
      return deviceCalibrationCurve;
    }
    if (!fallbackLinear.isWithinDeviceLimits) {
      throw ArgumentError('最佳全局直线超出设备允许的斜率或偏移范围');
    }
    final wireKnots = curve.knots
        .map(
          (knot) => CalibrationKnot(
            raw: knot.rawMilliC / 1000,
            corrected: knot.correctedMilliC / 1000,
          ),
        )
        .toList(growable: false);

    final hadThermal = thermalStreamEnabled;
    final hadVisible = visibleStreamEnabled;
    final originalFusion = renderParams.fusion;
    if (hadThermal) setThermalStream(false);
    if (hadVisible) setVisibleStream(false);
    await Future<void>.delayed(const Duration(milliseconds: 160));
    final txid = DateTime.now().microsecondsSinceEpoch & 0xffffffff;
    final crc = computeCalibrationCurveCrc32(wireKnots);
    try {
      try {
        await _sendCalibrationV2Command(
          'calibration2 begin $txid ${wireKnots.length} $crc '
          '${fallbackLinear.gain.toStringAsFixed(8)} '
          '${fallbackLinear.offset.toStringAsFixed(8)}',
        );
      } on TimeoutException {
        _log('warn', '设备不支持分段校准，正在降级写入最佳全局直线');
        final result = await applyTemperatureCalibration(
          gain: fallbackLinear.gain,
          offset: fallbackLinear.offset,
        );
        deviceCalibrationCurve = CalibrationCurve.linear(
          gain: result.gain,
          offset: result.offset,
          persisted: result.persisted,
        );
        return deviceCalibrationCurve;
      }
      for (var start = 0; start < wireKnots.length; start += 8) {
        final end = math.min(wireKnots.length, start + 8);
        final values = <String>[];
        for (var index = start; index < end; index++) {
          values
            ..add(wireKnots[index].rawMilliC.toString())
            ..add(wireKnots[index].correctedMilliC.toString());
        }
        Map<String, dynamic>? response;
        Object? lastError;
        for (var attempt = 0; attempt < 3; attempt++) {
          try {
            response = await _sendCalibrationV2Command(
              'calibration2 chunk $txid $start ${values.join(' ')}',
            );
            break;
          } catch (error) {
            lastError = error;
          }
        }
        if (response == null) {
          throw StateError('第 ${start ~/ 8 + 1} 块传输失败：$lastError');
        }
        final next = (response['next'] as num?)?.toInt();
        if (next == null || next < end) {
          throw StateError('设备未完整确认第 ${start ~/ 8 + 1} 块');
        }
      }
      final committed = await _sendCalibrationV2Command(
        'calibration2 commit $txid',
        timeout: const Duration(seconds: 5),
      );
      final state = CalibrationV2State.tryParse(committed);
      if (state == null || !state.persisted || state.crc32 != crc) {
        throw StateError('设备提交校准曲线后回读校验失败');
      }
      deviceCalibrationCurve = CalibrationCurve.piecewise(
        wireKnots,
        persisted: true,
        crc32: state.crc32,
        generation: state.generation,
      );
      deviceCalibration = TemperatureCalibration(
        gain: fallbackLinear.gain,
        offset: fallbackLinear.offset,
        persisted: true,
        operation: 'piecewise_v2',
      );
      notifyListeners();
      return deviceCalibrationCurve;
    } catch (_) {
      if (_calibrationV2Response == null) {
        sendCommand('calibration2 abort $txid');
      }
      rethrow;
    } finally {
      if (hadThermal) setThermalStream(true);
      if (hadVisible) setVisibleStream(true);
      if (renderParams.fusion != originalFusion) {
        renderParams = renderParams.copyWith(fusion: originalFusion);
        notifyListeners();
      }
    }
  }

  Future<TemperatureCalibration> fetchTemperatureCalibration() async {
    try {
      return await _sendCalibrationCommand(
        'calibration get',
        timeout: const Duration(milliseconds: 1200),
      );
    } on TimeoutException {
      _log('info', '设备未响应校准协议 v1，正在探测旧版 cali 协议');
      return _fetchLegacyTemperatureCalibration();
    }
  }

  Future<TemperatureCalibration> applyTemperatureCalibration({
    required double gain,
    required double offset,
  }) async {
    if (!gain.isFinite ||
        !offset.isFinite ||
        gain < TemperatureCalibration.minimumGain ||
        gain > TemperatureCalibration.maximumGain ||
        offset < TemperatureCalibration.minimumOffset ||
        offset > TemperatureCalibration.maximumOffset) {
      throw RangeError('温度校准系数超出设备安全范围');
    }
    var current = deviceCalibration;
    current ??= await fetchTemperatureCalibration();
    if (current.protocol == TemperatureCalibrationProtocol.legacy) {
      return _applyLegacyTemperatureCalibration(gain: gain, offset: offset);
    }

    try {
      return await _sendCalibrationCommand(
        'calibration set ${gain.toStringAsFixed(8)} '
        '${offset.toStringAsFixed(8)}',
      );
    } on TimeoutException {
      // A device may have rebooted into older firmware after the initial
      // probe. Re-probe before giving up.
      final legacy = await _fetchLegacyTemperatureCalibration();
      if (legacy.protocol != TemperatureCalibrationProtocol.legacy) rethrow;
      return _applyLegacyTemperatureCalibration(gain: gain, offset: offset);
    }
  }

  Future<TemperatureCalibration> resetTemperatureCalibration() async {
    var current = deviceCalibration;
    current ??= await fetchTemperatureCalibration();
    if (current.protocol == TemperatureCalibrationProtocol.legacy) {
      return _applyLegacyTemperatureCalibration(gain: 1, offset: 0);
    }
    try {
      return await _sendCalibrationCommand('calibration reset');
    } on TimeoutException {
      await _fetchLegacyTemperatureCalibration();
      return _applyLegacyTemperatureCalibration(gain: 1, offset: 0);
    }
  }

  Future<TemperatureCalibration> _sendCalibrationCommand(
    String command, {
    Duration timeout = const Duration(milliseconds: 2500),
    bool legacy = false,
  }) async {
    if (status != ConnectionStatus.connected || !_serial.isOpen) {
      throw StateError('请先连接热成像设备');
    }
    if (_photoMode) {
      throw StateError('设备图库正在传输，请稍后再试');
    }
    if (_calibrationCompleter != null) {
      throw StateError('已有温度校准操作正在进行');
    }

    final completer = Completer<TemperatureCalibration>();
    _calibrationCompleter = completer;
    _awaitingLegacyCalibration = legacy;
    sendCommand(command);
    try {
      return await completer.future.timeout(
        timeout,
        onTimeout: () =>
            throw TimeoutException(legacy ? '设备未响应旧版温度校准命令' : '设备未响应温度校准命令'),
      );
    } finally {
      if (identical(_calibrationCompleter, completer)) {
        _calibrationCompleter = null;
        _awaitingLegacyCalibration = false;
      }
    }
  }

  Future<TemperatureCalibration> _fetchLegacyTemperatureCalibration() =>
      _sendCalibrationCommand(
        'cali -show',
        timeout: const Duration(milliseconds: 1800),
        legacy: true,
      );

  Future<TemperatureCalibration> _applyLegacyTemperatureCalibration({
    required double gain,
    required double offset,
  }) async {
    // The legacy firmware has no atomic set command and acknowledges neither
    // coefficient update in a machine-readable form. Keep the two writes close
    // together, then allow its blocking save routine to finish before readback.
    sendCommand('cali -w0 ${gain.toStringAsFixed(8)}');
    await Future<void>.delayed(const Duration(milliseconds: 120));
    sendCommand('cali -b0 ${offset.toStringAsFixed(8)}');
    await Future<void>.delayed(const Duration(milliseconds: 120));
    sendCommand('save');
    await Future<void>.delayed(const Duration(milliseconds: 1250));

    final readback = await _fetchLegacyTemperatureCalibration();
    // Old firmware prints only two decimal places, so verification cannot use
    // the precision of the values sent above.
    if ((readback.gain - gain).abs() > 0.011 ||
        (readback.offset - offset).abs() > 0.011) {
      throw StateError(
        '旧版固件回读校验失败：期望 ${gain.toStringAsFixed(4)}, '
        '${offset.toStringAsFixed(4)}，实际 '
        '${readback.gain.toStringAsFixed(2)}, '
        '${readback.offset.toStringAsFixed(2)}',
      );
    }
    final result = TemperatureCalibration(
      // We know the exact values sent in this session. Preserve them for a
      // subsequent calibration instead of degrading the composition to the
      // legacy response's two-decimal display precision.
      gain: gain,
      offset: offset,
      persisted: true,
      operation: gain == 1 && offset == 0 ? 'legacy_reset' : 'legacy_set',
      protocol: TemperatureCalibrationProtocol.legacy,
    );
    deviceCalibration = result;
    notifyListeners();
    return result;
  }

  // ============================================================
  // 设备温度报警配置
  // ============================================================

  Future<TemperatureAlarmConfig> fetchTemperatureAlarmConfig() =>
      _sendAlarmConfigCommand('alarm get');

  Future<TemperatureAlarmConfig> applyTemperatureAlarmConfig(
    TemperatureAlarmConfig config,
  ) async {
    final error = config.validationError;
    if (error != null) throw ArgumentError(error);
    final result = await _sendAlarmConfigCommand(config.toSetCommand());
    if (!result.persisted) {
      throw StateError('报警参数已到达设备，但持久化写入失败');
    }
    return result;
  }

  Future<TemperatureAlarmConfig> resetTemperatureAlarmConfig() async {
    final result = await _sendAlarmConfigCommand('alarm defaults');
    if (!result.persisted) {
      throw StateError('设备已恢复报警默认值，但持久化写入失败');
    }
    return result;
  }

  Future<TemperatureAlarmConfig> acknowledgeTemperatureAlarm() =>
      _sendAlarmConfigCommand('alarm ack');

  Future<void> setTemperatureAlarmSound(TemperatureAlarmSound sound) async {
    await _temperatureAlarmAudio.setSound(sound);
    if (!_disposed) notifyListeners();
  }

  Future<void> setTemperatureAlarmVolume(
    double volume, {
    bool persist = true,
  }) async {
    await _temperatureAlarmAudio.setVolume(volume, persist: persist);
    if (!_disposed) notifyListeners();
  }

  Future<void> previewTemperatureAlarmSound() async {
    await _temperatureAlarmAudio.preview();
    if (!_disposed) notifyListeners();
  }

  Future<void> resetTemperatureAlarmAudioSettings() async {
    await _temperatureAlarmAudio.resetSettings();
    if (!_disposed) notifyListeners();
  }

  void _syncTemperatureAlarmAudio() {
    unawaited(() async {
      try {
        await _temperatureAlarmAudio.syncAlarm(
          active: anyTemperatureAlarmActive,
        );
      } catch (error) {
        _log('warn', '报警音频状态同步失败: $error');
      }
      if (!_disposed) notifyListeners();
    }());
  }

  Future<List<SerialPortInfo>> listAlarmModulePorts() async {
    final ports = await SerialService.listPortsAsync();
    return ports
        .where((port) => port.name != currentPort)
        .toList(growable: false);
  }

  Future<void> connectAlarmModule(
    String portName, {
    int baud = 115200,
  }) => AppLog.run(
    'host.device.connectAlarmModule',
    'connectAlarmModule',
    () async {
      if (portName == currentPort) {
        throw StateError('蜂鸣器模块不能与热成像设备使用同一个串口');
      }
      await disconnectAlarmModule(clearBeforeClose: true);
      alarmModuleLastError = null;
      try {
        await _alarmModuleSerial.open(portName, baud: baud);
        _alarmModuleByteSub = _alarmModuleSerial.bytesStream.listen(
          (_) {},
          onError: (Object error) => _handleAlarmModuleDisconnect(error),
          onDone: () => _handleAlarmModuleDisconnect(StateError('串口读取已结束')),
          cancelOnError: false,
        );
        alarmModuleConnected = true;
        alarmModulePort = portName;
        alarmModuleBaud = baud;
        _log('info', 'USB 蜂鸣器模块已连接: $portName @ $baud');

        // A module can be hot-plugged while an alarm is active. Send both
        // channel snapshots immediately so its buzzer state is deterministic.
        _forwardTemperatureAlarmEvent(
          TemperatureAlarmEvent(
            kind: TemperatureAlarmKind.high,
            active: highAlarmActive,
            temperature: highAlarmTemperature ?? tMax,
          ),
        );
        _forwardTemperatureAlarmEvent(
          TemperatureAlarmEvent(
            kind: TemperatureAlarmKind.low,
            active: lowAlarmActive,
            temperature: lowAlarmTemperature ?? tMin,
          ),
        );
        notifyListeners();
      } catch (error) {
        alarmModuleConnected = false;
        alarmModulePort = null;
        alarmModuleLastError = error.toString();
        await _alarmModuleByteSub?.cancel();
        _alarmModuleByteSub = null;
        await _alarmModuleSerial.close();
        notifyListeners();
        rethrow;
      }
    },
  );

  Future<void> disconnectAlarmModule({
    bool clearBeforeClose = true,
  }) => AppLog.run(
    'host.device.disconnectAlarmModule',
    'disconnectAlarmModule',
    () async {
      if (clearBeforeClose && alarmModuleConnected) {
        _forwardTemperatureAlarmEvent(
          TemperatureAlarmEvent(
            kind: TemperatureAlarmKind.high,
            active: false,
            temperature: highAlarmTemperature ?? tMax,
          ),
        );
        _forwardTemperatureAlarmEvent(
          TemperatureAlarmEvent(
            kind: TemperatureAlarmKind.low,
            active: false,
            temperature: lowAlarmTemperature ?? tMin,
          ),
        );
        // Android USB writes are submitted asynchronously. Give the two tiny
        // clear packets a chance to leave before closing the port.
        if (Platform.isAndroid) {
          await Future<void>.delayed(const Duration(milliseconds: 40));
        }
      }
      await _alarmModuleByteSub?.cancel();
      _alarmModuleByteSub = null;
      await _alarmModuleSerial.close();
      final previous = alarmModulePort;
      alarmModuleConnected = false;
      alarmModulePort = null;
      if (previous != null) _log('info', 'USB 蜂鸣器模块已断开: $previous');
      notifyListeners();
    },
  );

  void _handleAlarmModuleDisconnect(Object error) {
    if (!alarmModuleConnected && alarmModulePort == null) return;
    final previous = alarmModulePort;
    alarmModuleConnected = false;
    alarmModulePort = null;
    alarmModuleLastError = error.toString();
    _log('warn', 'USB 蜂鸣器模块连接丢失${previous == null ? '' : ': $previous'}');
    notifyListeners();
  }

  void _forwardTemperatureAlarmEvent(TemperatureAlarmEvent event) {
    if (!alarmModuleConnected || !_alarmModuleSerial.isOpen) return;
    final line = event.toWireLine();
    final written = _alarmModuleSerial.writeString(line);
    if (written != line.length) {
      alarmModuleLastError = '报警帧写入不完整 ($written/${line.length})';
      _log('warn', 'USB 蜂鸣器模块报警帧写入不完整');
    }
  }

  Future<TemperatureAlarmConfig> _sendAlarmConfigCommand(
    String command, {
    Duration timeout = const Duration(milliseconds: 2500),
  }) async {
    if (status != ConnectionStatus.connected || !_serial.isOpen) {
      throw StateError('请先连接热成像设备');
    }
    if (_photoMode) throw StateError('设备图库正在传输，请稍后再试');
    if (_alarmConfigCompleter != null) {
      throw StateError('已有温度报警参数操作正在进行');
    }
    final completer = Completer<TemperatureAlarmConfig>();
    _alarmConfigCompleter = completer;
    sendCommand(command);
    try {
      return await completer.future.timeout(
        timeout,
        onTimeout: () => throw TimeoutException('设备未响应温度报警协议 v1'),
      );
    } finally {
      if (identical(_alarmConfigCompleter, completer)) {
        _alarmConfigCompleter = null;
      }
    }
  }

  // ============================================================
  // 字节流处理
  // ============================================================

  void _onBytes(Uint8List data) {
    if (status == ConnectionStatus.connecting) return;
    if (starthermal != null) {
      starthermal!.client.feed(data);
      return;
    }
    if (_photoMode) {
      // Photo list/download owns the normal parser, but fixed !A lines remain
      // highest priority. Tap (do not consume) only those exact short lines;
      // the photo parser safely ignores them outside JSON/hex records.
      _tapPhotoAlarmEvents(data);
      _onPhotoBytes(data);
      return;
    }
    _parser.feed(data);
  }

  void _tapPhotoAlarmEvents(Uint8List data) {
    for (final byte in data) {
      if (byte == 0x21 /* ! */ ) {
        _photoAlarmTapBytes
          ..clear()
          ..add(byte);
        _photoAlarmTapCapturing = true;
        continue;
      }
      if (!_photoAlarmTapCapturing) continue;
      if (byte == 0x0A) {
        final event = TemperatureAlarmEvent.tryParse(
          String.fromCharCodes(_photoAlarmTapBytes),
        );
        _photoAlarmTapBytes.clear();
        _photoAlarmTapCapturing = false;
        if (event != null) _consumeTemperatureAlarmEvent(event);
      } else if (byte == 0x0D) {
        continue;
      } else if (byte >= 0x20 &&
          byte < 0x7F &&
          _photoAlarmTapBytes.length < 64) {
        _photoAlarmTapBytes.add(byte);
      } else {
        _photoAlarmTapBytes.clear();
        _photoAlarmTapCapturing = false;
      }
    }
  }

  void _consumeTemperatureAlarmEvent(TemperatureAlarmEvent event) {
    // Forward before logging or rebuilding the UI: the external sounder is
    // the highest-priority host-side consumer.
    _forwardTemperatureAlarmEvent(event);
    final wasActive = event.kind == TemperatureAlarmKind.high
        ? highAlarmActive
        : lowAlarmActive;
    if (event.kind == TemperatureAlarmKind.high) {
      highAlarmActive = event.active;
      highAlarmTemperature = event.temperature;
    } else {
      lowAlarmActive = event.active;
      lowAlarmTemperature = event.temperature;
    }
    temperatureAlarmConfig = temperatureAlarmConfig?.copyWith(
      highActive: highAlarmActive,
      lowActive: lowAlarmActive,
    );
    _syncTemperatureAlarmAudio();

    // Active packets repeat for hot-plug reliability. Only a real state change
    // increments the transition serial or emits a log/sound trigger.
    if (wasActive != event.active) {
      alarmTransitionSerial++;
      final label = event.kind == TemperatureAlarmKind.high ? '过热' : '过冷';
      _log(
        event.active ? 'err' : 'info',
        '$label报警${event.active ? "触发" : "解除"}: '
        '${event.temperature.toStringAsFixed(1)} °C',
      );
    }
    notifyListeners();
  }

  /// 接收 FrameParser 认为不属于帧的字节(通常为 ASCII 响应文本).
  void _onPassthrough(Uint8List data) {
    _textBuf.add(data);
    final all = _textBuf.toBytes();
    int last = 0;
    for (int i = 0; i < all.length; i++) {
      if (all[i] == 0x0A) {
        final lineBytes = all.sublist(last, i);
        last = i + 1;
        _consumeTextLine(lineBytes);
      }
    }
    _textBuf.clear();
    if (last < all.length) {
      // 保留未遇 \n 的尾部(限长防爆)
      final tail = all.sublist(last);
      if (tail.length < 4096) {
        _textBuf.add(tail);
      }
    }
    _maybeScheduleJsonFlush();
  }

  /// 若 _textBuf 首字节是 '{', 安排 100ms 后 flush. flush 时交给
  /// _consumeTextLine 里的 jsonDecode 去验证: 合法 JSON 才消费, 否则丢弃.
  /// 不要求尾字节 '}' — FrameParser 最大会留 4 字节作跨 chunk 防护,
  /// 尾 '}\n' 可能被抦在里面, 不能误以此判定 JSON 未到齐.
  void _maybeScheduleJsonFlush() {
    _jsonFlushTimer?.cancel();
    _jsonFlushTimer = null;
    final buf = _textBuf.toBytes();
    if (buf.isEmpty) return;
    if (buf.first != 0x7B /* '{' */ ) return;
    _jsonFlushTimer = Timer(const Duration(milliseconds: 100), () {
      final cur = _textBuf.toBytes();
      if (cur.isEmpty) return;
      if (cur.first != 0x7B) return;
      _textBuf.clear();
      _consumeTextLine(cur);
    });
  }

  void _consumeTextLine(Uint8List bytes) {
    if (_awaitingLegacyCalibration) {
      final utf8Text = utf8.decode(bytes, allowMalformed: true).trim();
      final asciiText = String.fromCharCodes(
        bytes.where((b) => b == 0x09 || (b >= 0x20 && b < 0x7F)),
      ).trim();
      final legacy =
          TemperatureCalibration.tryParseLegacy(utf8Text) ??
          TemperatureCalibration.tryParseLegacy(
            asciiText,
            allowAsciiOnly: true,
          );
      if (legacy != null) {
        deviceCalibration = legacy;
        final pending = _calibrationCompleter;
        if (pending != null && !pending.isCompleted) {
          pending.complete(legacy);
        }
        _log(
          'info',
          '已启用旧版校准协议兼容模式: 增益=${legacy.gain.toStringAsFixed(2)}, '
              '偏移=${legacy.offset.toStringAsFixed(2)}℃',
        );
        notifyListeners();
        return;
      }
    }

    // 帧的 magic 是 'BEGIN' / 'VBEG', 不会以独立文本行出现; 但帧里偶尔会
    // 误命中 0x0A — 容忍并显示 ASCII 可打印部分.
    final asAscii = bytes
        .where((b) => b == 0x09 || (b >= 0x20 && b < 0x7F))
        .toList();
    if (asAscii.isEmpty) return;
    final text = String.fromCharCodes(asAscii).trimRight();
    if (text.isEmpty) return;

    final alarmEvent = TemperatureAlarmEvent.tryParse(text);
    if (alarmEvent != null) {
      _consumeTemperatureAlarmEvent(alarmEvent);
      return;
    }

    // 推流期间, 帧间夹缝里频繁出现 "伪 ASCII" 二进制残片 (温度场字节恰好
    // 落在 0x20-0x7E), 一秒可达数百条, 直接灌进日志会让 UI 卡顿.
    // 768 个 float 的高字节大量是 0x41 ('A') / 0x42 ('B') / 0x43 ('C'), "含字母"
    // 这类软伐点拦不住. 使用双骤: 长度 ≤ 256 且字母占比 ≥ 40% 才放行.
    // JSON / 真实文本响应占比远高于 40%, 伪 ASCII 残片纯字母占比约 15-25%.
    final streaming = thermalStreamEnabled || visibleStreamEnabled;
    final looksJson = text.startsWith('{') && text.endsWith('}');
    if (streaming && !looksJson) {
      if (text.length > 256) return;
      int letters = 0;
      for (final c in text.codeUnits) {
        if ((c >= 0x41 && c <= 0x5A) || (c >= 0x61 && c <= 0x7A)) letters++;
      }
      if (letters * 100 < text.length * 40) return;
    }

    _log('rx', text);

    // 设备信息 JSON
    if (text.startsWith('{') && text.endsWith('}')) {
      try {
        final j = jsonDecode(text) as Map<String, dynamic>;
        if (j['type'] == TemperatureAlarmConfig.responseType) {
          if (j['ok'] != true) {
            final message = j['error']?.toString() ?? '设备拒绝了温度报警参数';
            final pending = _alarmConfigCompleter;
            if (pending != null && !pending.isCompleted) {
              pending.completeError(FormatException(message));
            }
            _log('warn', message);
          } else {
            final alarmConfig = TemperatureAlarmConfig.tryParse(j);
            if (alarmConfig == null) {
              final pending = _alarmConfigCompleter;
              if (pending != null && !pending.isCompleted) {
                pending.completeError(const FormatException('设备返回了无效的温度报警参数'));
              }
              _log('warn', '设备返回了无效或不兼容的温度报警参数');
            } else {
              final activeChanged =
                  highAlarmActive != alarmConfig.highActive ||
                  lowAlarmActive != alarmConfig.lowActive;
              highAlarmActive = alarmConfig.highActive;
              lowAlarmActive = alarmConfig.lowActive;
              temperatureAlarmConfig = alarmConfig;
              _syncTemperatureAlarmAudio();
              if (activeChanged) alarmTransitionSerial++;
              final pending = _alarmConfigCompleter;
              if (pending != null && !pending.isCompleted) {
                pending.complete(alarmConfig);
              }
              _log(
                'info',
                '温度报警参数已同步: 总开关=${alarmConfig.masterEnabled ? "开" : "关"}, '
                    '过热=${alarmConfig.highEnabled ? "${alarmConfig.highThreshold.toStringAsFixed(1)}℃" : "关"}, '
                    '过冷=${alarmConfig.lowEnabled ? "${alarmConfig.lowThreshold.toStringAsFixed(1)}℃" : "关"}',
              );
              notifyListeners();
            }
          }
        } else if (j['type'] == TemperatureCalibration.responseType) {
          if ((j['version'] as num?)?.toInt() == 2) {
            final operation = j['operation']?.toString();
            final transaction = (j['tx'] as num?)?.toInt();
            if (j['error'] != null) {
              final pending = _calibrationV2Response;
              if (pending != null && !pending.isCompleted) {
                pending.completeError(
                  FormatException(j['error']?.toString() ?? '设备拒绝了分段校准参数'),
                );
              }
            } else if (operation == 'data') {
              final start = (j['start'] as num?)?.toInt();
              final values = j['values'];
              if (transaction == _calibrationV2ReadTransaction &&
                  start != null &&
                  values is List &&
                  values.length.isEven &&
                  start == _calibrationV2ReadPoints.length) {
                for (var i = 0; i < values.length; i += 2) {
                  final raw = values[i];
                  final corrected = values[i + 1];
                  if (raw is! num || corrected is! num) break;
                  _calibrationV2ReadPoints.add(
                    CalibrationKnot(
                      raw: raw.toInt() / 1000,
                      corrected: corrected.toInt() / 1000,
                    ),
                  );
                }
              }
            } else {
              if (operation == 'get' && transaction != null) {
                _calibrationV2ReadTransaction = transaction;
                _calibrationV2ReadPoints.clear();
              }
              final pending = _calibrationV2Response;
              if (pending != null && !pending.isCompleted) pending.complete(j);
            }
            return;
          }
          final calibration = TemperatureCalibration.tryParse(j);
          if (calibration != null) {
            deviceCalibration = calibration;
            final pending = _calibrationCompleter;
            if (pending != null && !pending.isCompleted) {
              pending.complete(calibration);
            }
            _log(
              'info',
              '温度校准参数已同步: 增益=${calibration.gain.toStringAsFixed(6)}, '
                  '偏移=${calibration.offset.toStringAsFixed(3)}℃',
            );
            notifyListeners();
          } else {
            final message = j['error']?.toString() ?? '设备返回了无效的温度校准参数';
            final pending = _calibrationCompleter;
            if (pending != null && !pending.isCompleted) {
              pending.completeError(FormatException(message));
            }
            _log('warn', message);
          }
        } else {
          final viewConfig = ThermalViewConfig.tryParse(j);
          if (viewConfig != null) {
            final previousView = thermalViewConfig;
            final geometryChanged =
                thermalWidth != viewConfig.thermalWidth ||
                thermalHeight != viewConfig.thermalHeight ||
                previousView?.sensor != viewConfig.sensor ||
                previousView?.screenMode != viewConfig.screenMode ||
                previousView?.sensorRotate180 != viewConfig.sensorRotate180;
            thermalViewConfig = viewConfig;
            thermalWidth = viewConfig.thermalWidth;
            thermalHeight = viewConfig.thermalHeight;
            _parser.configureThermalFrame(
              width: thermalWidth,
              height: thermalHeight,
            );
            if (geometryChanged) {
              thermalFrame = null;
              realtimeAi.clear();
              _kMax.reset();
              _kMin.reset();
              _kAvg.reset();
              _kPix.reset();
              _avgRecent.clear();
              _lastValidAvg = null;
            }
            renderParams = renderParams.copyWith(
              thermalView: ThermalViewParams(
                enabled: true,
                scale: viewConfig.scale,
                xOffset: viewConfig.xOffset,
                yOffset: viewConfig.yOffset,
                sensor: viewConfig.sensor,
                screenMode: viewConfig.screenMode,
                sensorRotate180: viewConfig.sensorRotate180,
                displayWidth: viewConfig.displayWidth,
                displayHeight: viewConfig.displayHeight,
              ),
            );
            _log(
              'info',
              '热像视图已同步: X=${viewConfig.xOffset}, '
                  'Y=${viewConfig.yOffset}, 缩放=${viewConfig.scale.toStringAsFixed(1)}x, '
                  '源=${viewConfig.thermalWidth}×${viewConfig.thermalHeight}, '
                  '模式=${viewConfig.screenMode.name}, 传感器=${viewConfig.sensor.name}',
            );
            notifyListeners();
          } else if (j['type'] == ThermalViewConfig.responseType) {
            _log('warn', '设备返回了无效或不兼容的热像视图参数');
          } else if (j.containsKey('Activated') ||
              j.containsKey('isActivated') ||
              j.containsKey('Serial') ||
              j.containsKey('SerialNum')) {
            _absorbDeviceInfo(j);
            _log('info', '设备信息更新, 激活=$isActivated, SN=$deviceSerial');
            notifyListeners();
          }
        }
      } catch (_) {}
    }
  }

  /// 统一吸收 GetSysInfo 返回的 JSON 字段, 兼容 Python/固件两套 key 命名.
  void _absorbDeviceInfo(Map<String, dynamic> j) {
    j = Map<String, dynamic>.from(j);
    if (isStarThermalInfo(j)) j['deviceModel'] = 'StarThermal';
    deviceInfo = j;
    _enforceStandardCapabilities();
    deviceSerial =
        (j['thermalModuleSerialNumber'] ?? j['Serial'] ?? j['SerialNum'])
            ?.toString() ??
        deviceSerial;
    final actField = j['Activated'] ?? j['isActivated'];
    isActivated =
        (actField == true) || (actField?.toString().toLowerCase() == 'true');
    final at = j['ActivateTime']?.toString();
    if (at != null && at.isNotEmpty) activateTime = at;
    final wt = j['WarrantyTime']?.toString();
    if (wt != null && wt.isNotEmpty) warrantyTime = wt;
  }

  /// 设备身份回读后，立即清理不属于 standard 硬件的运行态。
  ///
  /// 这一步不仅服务于 UI；它也防止从双光设备切换到普通热成像后，旧的
  /// 可见光缓存或融合状态继续被实时渲染、拍摄和录制路径消费。
  void _enforceStandardCapabilities() {
    if (!isStandardThermalDevice) return;
    _stopVisibleHeartbeat();
    visibleStreamEnabled = false;
    visibleFrame = null;
    visibleRgb888 = null;
    visibleWidth = 0;
    visibleHeight = 0;
    if (renderParams.fusion.mode != FusionMode.off) {
      renderParams = renderParams.copyWith(
        fusion: _fusionWithMode(FusionMode.off),
      );
    }
  }

  // ============================================================
  // 帧回调
  // ============================================================

  void _onThermalFrame(
    double mx,
    double mn,
    double av,
    int width,
    int height,
    Float32List frame,
  ) {
    // 推流已关闭: 固件心跳超时存在惯性, 仍可能发数据过来.
    // 直接丢弃, 避免画面残留与状态污染.
    if (!thermalStreamEnabled) return;
    // 新固件只负责传输真实温度；上位机从同一份 payload 重算统计值，避免
    // MLX 方屏的设备显示容器统计与线上 32x24 原始矩阵不一致。
    if ((thermalViewConfig?.version ?? 1) >= 2) {
      var payloadMin = double.infinity;
      var payloadMax = -double.infinity;
      var payloadSum = 0.0;
      var payloadCount = 0;
      for (final value in frame) {
        if (!value.isFinite || value <= -41 || value >= 301) continue;
        if (value < payloadMin) payloadMin = value;
        if (value > payloadMax) payloadMax = value;
        payloadSum += value;
        payloadCount++;
      }
      if (payloadCount > 0) {
        mn = payloadMin;
        mx = payloadMax;
        av = payloadSum / payloadCount;
      }
    }
    // 异常剔除: 平均温度偶发大跳变, 用滚动中位数过滤.
    if (!isStarThermal && _avgRecent.length >= 3) {
      final sorted = List<double>.from(_avgRecent)..sort();
      final median = sorted[sorted.length >> 1];
      if ((av - median).abs() > avgOutlierThreshold) {
        av = _lastValidAvg ?? median;
      }
    }
    _avgRecent.add(av);
    if (_avgRecent.length > 7) _avgRecent.removeAt(0);
    _lastValidAvg = av;
    if (kalmanScalarEnabled) {
      mx = _kMax.update(mx);
      mn = _kMin.update(mn);
      av = _kAvg.update(av);
    }
    final pix = kalmanPixelEnabled ? _kPix.filter(frame) : frame;
    // 垂直翻转 (上下镜像): 设备热像与显示方向上下相反.
    final mirrored = Float32List(width * height);
    for (int y = 0; y < height; y++) {
      final srcOff = (isStarThermal ? y : height - 1 - y) * width;
      final dstOff = y * width;
      for (int x = 0; x < width; x++) {
        mirrored[dstOff + x] = pix[srcOff + x];
      }
    }
    tMax = mx;
    tMin = mn;
    tAvg = av;
    thermalFrame = mirrored;
    thermalWidth = width;
    thermalHeight = height;
    _submitRealtimeAi();
    final recordedAt = DateTime.now();
    final recorder = TemperatureRecorder.instance;
    final history = TemperatureHistoryStore.instance;
    if (!recorder.recordingPaused) {
      if (history.prepareForSample(
        timestamp: recordedAt,
        deviceSerial: deviceSerial,
        ignoreAutomaticGap: recorder.takeResumeGapAllowance(),
      )) {
        recorder.clearRecords();
      }
    }
    final recorded = recorder.recordFrame(
      timestamp: recordedAt,
      deviceSerial: deviceSerial,
      maximum: mx,
      minimum: mn,
      average: av,
      thermalFrame: mirrored,
      srcWidth: width,
      srcHeight: height,
      renderParams: renderParams,
    );
    final sample = recorder.latestRecord;
    if (recorded && sample != null) {
      history.appendSample(
        sample,
        sampleIntervalMs: recorder.sampleInterval.inMilliseconds,
      );
    }
    // 录制由 30fps 计时器统一驱动 (见 _recordTick), 不再随热成像回调追加,
    // 这样关掉热成像后仍能继续录制纯可见光 / 空帧.
    notifyListeners();
  }

  void _onVisibleFrame(int w, int h, Uint16List frame) {
    // 推流已关闭: 同 _onThermalFrame, 直接丢弃, 防止残留.
    if (!visibleStreamEnabled) return;
    visibleFrame = frame;
    if (visibleRgb888 == null) {
      _log('info', '可见光首帧: 原始 ${w}x$h, 旋转后 ${h}x$w');
    }
    // 顺时针旋转 90°: 新宽 = h, 新高 = w
    // 反向映射: 新(xp, yp) <- 原(x=yp, y=h-1-xp)
    final newW = h, newH = w;
    final rgb = Uint8List(newW * newH * 3);
    for (int yp = 0; yp < newH; yp++) {
      for (int xp = 0; xp < newW; xp++) {
        final srcX = yp;
        final srcY = h - 1 - xp;
        final v = frame[srcY * w + srcX];
        final r5 = (v >> 11) & 0x1F;
        final g6 = (v >> 5) & 0x3F;
        final b5 = v & 0x1F;
        final dj = (yp * newW + xp) * 3;
        rgb[dj] = (r5 << 3) | (r5 >> 2);
        rgb[dj + 1] = (g6 << 2) | (g6 >> 4);
        rgb[dj + 2] = (b5 << 3) | (b5 >> 2);
      }
    }
    visibleRgb888 = rgb;
    visibleWidth = newW;
    visibleHeight = newH;
    notifyListeners();
  }

  // ============================================================
  // 推流心跳
  // ============================================================

  void setThermalStream(bool on) {
    if (starthermal != null) {
      final device = starthermal!;
      unawaited(
        () async {
          await device.whenIdle();
          if (identical(starthermal, device) && on != device.active) {
            await device.toggleStream();
          }
        }().catchError((Object e) {
          _log('err', '$e');
        }),
      );
      return;
    }
    AppLog.info('device.stream.thermal', '热像推流${on ? '开启' : '关闭'}');
    thermalStreamEnabled = on;
    if (on) {
      // 每次开启都重新查询，避免设备端在上次关闭期间通过菜单修改参数后，
      // 上位机继续沿用旧值。先查询再启动，固件会在首个 BEGIN 帧前返回 JSON。
      thermalViewConfig = null;
      thermalWidth = 32;
      thermalHeight = 24;
      _parser.useLegacyThermalFrame();
      renderParams = renderParams.copyWith(
        thermalView: const ThermalViewParams(),
      );
      sendCommand('thermal view');
      sendCommand('stream');
      _startThermalHeartbeat();
      // 对称于 setVisibleStream: 若可见光此时已在推流且 fusion=off,
      // 自动切换到 blend, 让双光开启顺序无关都能看到混合.
      if (visibleStreamEnabled && renderParams.fusion.mode == FusionMode.off) {
        renderParams = renderParams.copyWith(
          fusion: _fusionWithMode(FusionMode.blend),
        );
      }
    } else {
      _stopThermalHeartbeat();
      sendCommand('streaming stoped');
      // 关闭热像推流: 清空对应缓存, 避免画面残留 (需求: 关闭后不再保留旧帧).
      thermalFrame = null;
      realtimeAi.clear();
      // 同时若可见光仍在推流, 把融合模式拨回 off — 此时已无法做"热像+可见光"
      // 真融合, 强行保留 blend/edge 反而会导致下次只开热像时残留奇怪叠加.
      if (visibleStreamEnabled && renderParams.fusion.mode != FusionMode.off) {
        renderParams = renderParams.copyWith(
          fusion: _fusionWithMode(FusionMode.off),
        );
      }
    }
    notifyListeners();
  }

  void setVisibleStream(bool on) {
    if (!supportsVisibleLight) {
      _enforceStandardCapabilities();
      if (on) _log('warn', '普通热成像不支持可见光推流');
      notifyListeners();
      return;
    }
    AppLog.info('device.stream.visible', '可见光推流${on ? '开启' : '关闭'}');
    visibleStreamEnabled = on;
    if (on) {
      sendCommand('vstream');
      _startVisibleHeartbeat();
      // 打开可见光时, 若融合处于关闭 *且* 热像也在推流, 自动切换到 blend
      // 以便用户立刻看到混合效果. 若热像没开, 保持 off — 用户只想看可见光.
      if (thermalStreamEnabled && renderParams.fusion.mode == FusionMode.off) {
        renderParams = renderParams.copyWith(
          fusion: _fusionWithMode(FusionMode.blend),
        );
      }
    } else {
      _stopVisibleHeartbeat();
      sendCommand('vstream stoped');
      // 关闭可见光推流: 清空 RGB 缓存与尺寸, 避免画面残留.
      visibleRgb888 = null;
      visibleWidth = 0;
      visibleHeight = 0;
      // 若热像仍在推流, 同样把 fusion 拨回 off, 避免下次再开可见光时
      // 历史 mode 自动启用了用户不期望的混合.
      if (thermalStreamEnabled && renderParams.fusion.mode != FusionMode.off) {
        renderParams = renderParams.copyWith(
          fusion: _fusionWithMode(FusionMode.off),
        );
      }
    }
    notifyListeners();
  }

  /// 仅修改 FusionParams.mode, 其它字段沿用当前 renderParams.fusion 的值.
  FusionParams _fusionWithMode(FusionMode m) {
    final p = renderParams.fusion;
    return FusionParams(
      mode: m,
      gamma: p.gamma,
      alpha: p.alpha,
      edgeStrength: p.edgeStrength,
      edgeThresh: p.edgeThresh,
      edgeWidth: p.edgeWidth,
      edgeColor: p.edgeColor,
    );
  }

  void _startThermalHeartbeat() {
    _stopThermalHeartbeat();
    _thermalHeartbeat = Timer.periodic(
      const Duration(milliseconds: 500),
      (_) => sendCommand('stream'),
    );
  }

  void _stopThermalHeartbeat() {
    _thermalHeartbeat?.cancel();
    _thermalHeartbeat = null;
  }

  void _startVisibleHeartbeat() {
    _stopVisibleHeartbeat();
    _visibleHeartbeat = Timer.periodic(
      const Duration(milliseconds: 500),
      (_) => sendCommand('vstream'),
    );
  }

  void _stopVisibleHeartbeat() {
    _visibleHeartbeat?.cancel();
    _visibleHeartbeat = null;
  }

  /// 立即对已启用的推流补发一次命令并重启心跳 Timer.
  ///
  /// 用途: Android 全屏开关时 `setPreferredOrientations` 强转向 + 路由 push
  /// 会让主线程阻塞数百毫秒, 心跳 Timer 漏拍超过 1 s, 固件触发保活超时
  /// 自动停推流而上位机 `thermalStreamEnabled` 仍为 true (不一致).
  /// 旋转完成后调用本方法立即 kick 一次, 把推流拉回.
  /// 不修改 enabled 状态, 不触发 notifyListeners, 安全可重入.
  void kickStreamsIfEnabled() {
    if (!_serial.isOpen) return;
    if (thermalStreamEnabled) {
      sendCommand('stream');
      _startThermalHeartbeat();
    }
    if (visibleStreamEnabled && supportsVisibleLight) {
      sendCommand('vstream');
      _startVisibleHeartbeat();
    }
  }

  /// 分阶段连续补发推流命令, 覆盖旋转动画/路由切换期间主线程被阻塞的窗口.
  ///
  /// 旋转 + 路由 push 在 Android 手机上会产生 400-800 ms 的主线程繁忙期,
  /// 单次 kick 后下次心跳要等 500 ms, 期间若卡顿固件已自停. 本方法在
  /// 0 / 150 / 400 / 800 / 1300 ms 各补发一次, 五拨内必然命中固件保活窗口
  /// 把推流拉回. 每拨同时 _start 心跳 Timer 重置周期起点.
  void kickStreamsBurst() {
    kickStreamsIfEnabled();
    for (final ms in const [150, 400, 800, 1300]) {
      Future.delayed(Duration(milliseconds: ms), kickStreamsIfEnabled);
    }
  }

  // ============================================================
  // 显示参数 setter
  // ============================================================

  /// 更新渲染参数 (任意字段). UI 控件调用.
  void updateRenderParams(RenderParams p) {
    renderParams = p;
    _pendingRenderLog =
        'colormap=${p.colormapName}, curve=${p.mappingCurve}, '
        'scale=${p.upsampleScale}/${p.upsampleMethod.name}, '
        'bilateral=${p.bilateralEnabled}, stripes=${p.stripeSuppressionEnabled}, '
        'fusion=${p.fusion.mode.name}';
    _renderLogTimer?.cancel();
    _renderLogTimer = Timer(const Duration(milliseconds: 900), () {
      final message = _pendingRenderLog;
      if (message != null) AppLog.info('host.display.render', message);
      _pendingRenderLog = null;
    });
    realtimeAi.clear();
    _submitRealtimeAi();
    notifyListeners();
  }

  /// 当前正在下载的图片已累积字节快照. 供 UI 边收边解析展示部分画面.
  /// 未在下载或缓冲为空时返回 null.
  Uint8List? get photoPartialBytes {
    if (_photoCompleter == null) return null;
    if (_photoBuf.length == 0) return null;
    return _photoBuf.toBytes();
  }

  void setKalmanScalar(bool v) {
    kalmanScalarEnabled = v;
    if (!v) {
      _kMax.reset();
      _kMin.reset();
      _kAvg.reset();
    }
    _log('info', '温度统计平滑${v ? '已开启' : '已关闭'}', category: 'host.display.filter');
    notifyListeners();
  }

  void setKalmanPixel(bool v) {
    kalmanPixelEnabled = v;
    if (!v) _kPix.reset();
    _log('info', '像素平滑${v ? '已开启' : '已关闭'}', category: 'host.display.filter');
    notifyListeners();
  }

  // ============================================================
  // 日志
  // ============================================================

  /// 心跳相关流量(stream/vstream 命令及其状态回执): 默认隐藏防刷屏.
  bool hideHeartbeatLog = true;

  static const Set<String> _heartbeatTx = {
    '> stream',
    '> vstream',
    '> streaming stoped',
    '> vstream stoped',
  };
  static const Set<String> _heartbeatRx = {
    'streaming started',
    'streaming stoped',
    'vstream started',
    'vstream stoped',
    'stream started',
    'stream stoped',
  };

  bool _isHeartbeatTraffic(String level, String text) {
    final t = text.trim().toLowerCase();
    if (level == 'tx') return _heartbeatTx.contains(t);
    if (level == 'rx') return _heartbeatRx.contains(t);
    return false;
  }

  String _categoryForLog(String level, String text) {
    if (level == 'tx') return 'device.serial.command';
    if (level == 'rx') return 'device.serial.response';
    final value = text.toLowerCase();
    if (text.contains('校准') || value.contains('calibration')) {
      return 'device.calibration';
    }
    if (text.contains('报警') || text.contains('蜂鸣')) {
      return 'device.alarm';
    }
    if (text.contains('图库') || text.contains('图片') || text.contains('照片')) {
      return 'device.gallery';
    }
    if (text.contains('拍摄') || text.contains('录制')) {
      return 'device.capture';
    }
    if (text.contains('可见光')) return 'device.camera';
    if (text.contains('推流') || value.contains('stream')) {
      return 'device.stream';
    }
    if (text.contains('串口') ||
        text.contains('连接') ||
        text.contains('搜索') ||
        text.contains('重连') ||
        text.contains('探测') ||
        text.contains('断开')) {
      return 'host.connection.serial';
    }
    if (level == 'err') return 'host.error';
    if (text.contains('设备信息') || text.contains('激活')) {
      return 'device.identity';
    }
    return 'host.general';
  }

  void _log(String level, String text, {String? category}) {
    text = publicStarThermalText(text);
    final time = DateTime.now();
    final resolvedCategory = category ?? _categoryForLog(level, text);
    // Persist heartbeat traffic even when it is hidden from the live console:
    // stream start/stop feedback is often useful when diagnosing a failure.
    unawaited(
      AppLogService.instance.write(
        level: level,
        category: resolvedCategory,
        message: text,
      ),
    );
    if (hideHeartbeatLog && _isHeartbeatTraffic(level, text)) return;
    logs.add(LogEntry(time, level, text, category: resolvedCategory));
    while (logs.length > maxLogs) {
      logs.removeAt(0);
    }
    notifyListeners();
  }

  /// 一次性关闭所有推流 (进入图库 tab 时调用).
  void stopAllStreams() {
    if (thermalStreamEnabled) setThermalStream(false);
    if (visibleStreamEnabled) setVisibleStream(false);
  }

  void clearLogs() {
    logs.clear();
    unawaited(
      AppLogService.instance.write(
        level: 'info',
        category: 'host.logging.console',
        message: '用户清空了实时控制台；持久化日志文件仍保留完整记录',
      ),
    );
    notifyListeners();
  }

  // ============================================================
  // 图库: check / download 独占字节流
  // ============================================================

  bool _photoMode = false;
  bool _photoIsJson = false;
  bool _photoIsHexDump = false;
  bool _hexDumpStarted = false;

  /// 下载已被业务侧 abort: 仍要消费设备发来的 hex-dump 行直到 END FILE DATA,
  /// 但不再累积字节 / 不再回调 progress, 等 END 到达再 _finishPhoto 释放 _photoMode.
  bool _photoAborted = false;
  int _photoJsonDepth = 0;
  final BytesBuilder _photoBuf = BytesBuilder();
  final BytesBuilder _photoLineBuf = BytesBuilder();
  int _photoExpected = 0;
  Completer<Uint8List>? _photoCompleter;
  void Function(int received, int total)? _photoProgress;

  /// 缓存指纹用: 当 _photoBuf 首次累计到 [_photoEarlyThreshold] 字节时触发一次,
  /// 业务侧据此计算 sha256 并查 cache index. 触发后置 null 防重复.
  void Function(Uint8List headBytes)? _photoEarly;
  static const int _photoEarlyThreshold = 4096;

  /// 等待"图片下载/列表请求"全部释放的等待者. 用于业务侧排队下一张:
  /// abort 后设备仍在发送剩余 hex-dump, _photoMode 要等 END FILE DATA 才放,
  /// 直接发新 download 会抛 "图库忙". 业务侧 [waitForPhotoIdle] 即可串行化.
  final List<Completer<void>> _photoIdleWaiters = [];

  /// 等待 [_photoMode] 释放. 若当前已空闲立即返回.
  Future<void> waitForPhotoIdle() {
    if (!_photoMode) return Future.value();
    final c = Completer<void>();
    _photoIdleWaiters.add(c);
    return c.future;
  }

  void _signalPhotoIdle() {
    if (_photoIdleWaiters.isEmpty) return;
    final ws = List<Completer<void>>.from(_photoIdleWaiters);
    _photoIdleWaiters.clear();
    for (final w in ws) {
      if (!w.isCompleted) w.complete();
    }
  }

  void _onPhotoBytes(Uint8List data) {
    if (_photoCompleter == null) return;
    if (_photoIsJson) {
      // 累积直到大括号配对. 未见过 `{` 之前的字节(残余 stream 帧/文本提示)全部丢弃.
      for (final b in data) {
        if (_photoJsonDepth == 0 && b != 0x7B) continue;
        _photoBuf.addByte(b);
        if (b == 0x7B /* { */ ) {
          _photoJsonDepth++;
        } else if (b == 0x7D /* } */ ) {
          _photoJsonDepth--;
          if (_photoJsonDepth == 0) {
            _finishPhoto();
            return;
          }
        }
      }
      return;
    }
    if (_photoIsHexDump) {
      // 按 \n 拆行, 解析 hexdump 行: "00000000: 41 20 ... |A ...|"
      for (final b in data) {
        if (b == 0x0A) {
          final line = _photoLineBuf.toBytes();
          _photoLineBuf.clear();
          _consumeHexDumpLine(line);
          if (!_photoMode) return;
        } else if (b != 0x0D) {
          _photoLineBuf.addByte(b);
        }
      }
    }
  }

  void _consumeHexDumpLine(Uint8List lineBytes) {
    if (lineBytes.isEmpty) return;
    final text = String.fromCharCodes(
      lineBytes.where((b) => b >= 0x20 && b < 0x7F),
    );
    if (text.isEmpty) return;
    if (text.contains('BEGIN FILE DATA')) {
      _hexDumpStarted = true;
      return;
    }
    if (text.contains('END FILE DATA')) {
      _finishPhoto();
      return;
    }
    if (!_hexDumpStarted) return;
    // abort 模式: 不再累积字节, 也不回调进度, 仅等 END FILE DATA 释放占用.
    if (_photoAborted) return;
    // 格式: "00000000: 41 20 00 00 ... |A ...|"
    final colon = text.indexOf(':');
    if (colon < 0) return;
    var hexPart = text.substring(colon + 1);
    final bar = hexPart.indexOf('|');
    if (bar >= 0) hexPart = hexPart.substring(0, bar);
    final tokens = hexPart.split(RegExp(r'\s+'));
    for (final tk in tokens) {
      if (tk.length != 2) continue;
      final v = int.tryParse(tk, radix: 16);
      if (v == null) continue;
      _photoBuf.addByte(v);
    }
    final earlyCb = _photoEarly;
    if (earlyCb != null && _photoBuf.length >= _photoEarlyThreshold) {
      _photoEarly = null;
      try {
        earlyCb(_photoBuf.toBytes());
      } catch (_) {}
    }
    _photoProgress?.call(_photoBuf.length, _photoExpected);
  }

  void _finishPhoto() {
    final c = _photoCompleter;
    final out = _photoBuf.toBytes();
    _photoBuf.clear();
    _photoLineBuf.clear();
    _photoMode = false;
    _photoCompleter = null;
    _photoProgress = null;
    _photoEarly = null;
    _photoIsJson = false;
    _photoIsHexDump = false;
    _hexDumpStarted = false;
    _photoJsonDepth = 0;
    _photoAborted = false;
    _photoExpected = 0;
    if (c != null && !c.isCompleted) c.complete(out);
    _signalPhotoIdle();
  }

  void _abortPhoto(Object error) {
    final c = _photoCompleter;
    _photoBuf.clear();
    _photoLineBuf.clear();
    _photoMode = false;
    _photoCompleter = null;
    _photoProgress = null;
    _photoEarly = null;
    _photoIsJson = false;
    _photoIsHexDump = false;
    _hexDumpStarted = false;
    _photoJsonDepth = 0;
    _photoAborted = false;
    _photoExpected = 0;
    if (c != null && !c.isCompleted) c.completeError(error);
    _signalPhotoIdle();
  }

  /// 业务侧标记当前 download 已被取消 (例如指纹命中本地缓存, 不需要剩余字节).
  /// 仍保留 _photoMode=true 让设备发完剩余 hex-dump + END FILE DATA 后自然释放,
  /// 避免下一次 check 字节流被污染. 调用后立即抛 [PhotoDownloadAbortedException]
  /// 给 downloadPhoto 的 caller, 让其切到缓存读路径.
  void abortPhotoDownload() {
    if (!_photoMode || _photoCompleter == null) return;
    if (_photoAborted) return;
    _photoAborted = true;
    _photoBuf.clear();
    // 不再回调 progress / early 防止 UI 重复渲染.
    _photoProgress = null;
    _photoEarly = null;
    if (!_photoCompleter!.isCompleted) {
      _photoCompleter!.completeError(const PhotoDownloadAbortedException());
    }
    _log('info', '下载已取消 (缓存命中, 等待设备发完 END)');
  }

  /// 拉取片上图片列表. 发送 `check\n`, 等待 JSON 响应, 解析为 [PhotoMeta] 列表.
  Future<List<PhotoMeta>> fetchPhotoList({
    Duration timeout = const Duration(seconds: 4),
  }) => AppLog.run('host.device.fetchPhotoList', 'fetchPhotoList', () async {
    if (isStarThermal) throw StateError('请使用 StarThermal 设备入口');
    if (!_serial.isOpen) throw StateError('串口未连接');
    if (_photoMode) throw StateError('图库忙, 请稍候');
    // 暂停推流以减少干扰.
    final hadTherm = thermalStreamEnabled;
    final hadVis = visibleStreamEnabled;
    _stopThermalHeartbeat();
    _stopVisibleHeartbeat();
    _photoMode = true;
    _photoIsJson = true;
    _photoJsonDepth = 0;
    _photoBuf.clear();
    _photoCompleter = Completer<Uint8List>();
    _serial.writeString('check\n');
    _log('tx', '> check');
    Uint8List bytes;
    try {
      bytes = await _photoCompleter!.future.timeout(
        timeout,
        onTimeout: () {
          _abortPhoto(TimeoutException('check 超时'));
          throw TimeoutException('check 超时');
        },
      );
    } catch (e) {
      if (hadTherm) setThermalStream(true);
      if (hadVis) setVisibleStream(true);
      rethrow;
    }
    // 提取首个 { ... } 块.
    final s = String.fromCharCodes(bytes.where((b) => b >= 0x20 || b == 0x0A));
    final i = s.indexOf('{');
    final j = s.lastIndexOf('}');
    if (i < 0 || j <= i) {
      if (hadTherm) setThermalStream(true);
      if (hadVis) setVisibleStream(true);
      throw FormatException('未收到有效 JSON');
    }
    final j2 = s.substring(i, j + 1);
    // 设备发的 JSON 可能含 inf / -inf / nan (Python 风格), Dart 的 jsonDecode 不接受.
    // 用正则把这些非法值替换为 null 后再解析.
    final sanitized = j2.replaceAllMapped(
      RegExp(r':\s*(-?inf(?:inity)?|nan)\b', caseSensitive: false),
      (_) => ': null',
    );
    final root = jsonDecode(sanitized) as Map<String, dynamic>;
    final arr = (root['photos'] as List?) ?? const [];
    final out = <PhotoMeta>[];
    for (final e in arr) {
      if (e is Map) {
        out.add(PhotoMeta.fromJson(e.cast<String, dynamic>()));
      }
    }
    _log('info', '获取图片列表: ${out.length} 张');
    if (hadTherm) setThermalStream(true);
    if (hadVis) setVisibleStream(true);
    return out;
  });

  /// 下载一张图片原始数据 (size 字节). 通过 [onProgress] 回报进度.
  ///
  /// [onEarlyBytes] 在累积到 ~4 KB 时一次性回调, 业务侧据此算指纹查缓存,
  /// 命中可立即调 [abortPhotoDownload] 中止剩余传输.
  Future<Uint8List> downloadPhoto(
    String filename,
    int size, {
    void Function(int received, int total)? onProgress,
    void Function(Uint8List headBytes)? onEarlyBytes,
    Duration timeout = const Duration(seconds: 30),
  }) => AppLog.run('host.device.downloadPhoto', 'downloadPhoto', () async {
    if (isStarThermal) throw StateError('请使用 StarThermal 设备入口');
    if (!_serial.isOpen) throw StateError('串口未连接');
    if (_photoMode) throw StateError('图库忙, 请稍候');
    final hadTherm = thermalStreamEnabled;
    final hadVis = visibleStreamEnabled;
    _stopThermalHeartbeat();
    _stopVisibleHeartbeat();
    _photoMode = true;
    _photoIsJson = false;
    _photoIsHexDump = true;
    _hexDumpStarted = false;
    _photoAborted = false;
    _photoExpected = size;
    _photoBuf.clear();
    _photoLineBuf.clear();
    _photoProgress = onProgress;
    _photoEarly = onEarlyBytes;
    _photoCompleter = Completer<Uint8List>();
    _serial.writeString('download $filename\n');
    _log('tx', '> download $filename');
    try {
      final bytes = await _photoCompleter!.future.timeout(
        timeout,
        onTimeout: () {
          _abortPhoto(TimeoutException('download 超时'));
          throw TimeoutException('download 超时');
        },
      );
      _log('info', '下载完成: $filename (${bytes.length} B)');
      if (hadTherm) setThermalStream(true);
      if (hadVis) setVisibleStream(true);
      return bytes;
    } catch (e) {
      if (hadTherm) setThermalStream(true);
      if (hadVis) setVisibleStream(true);
      rethrow;
    }
  });

  // ============================================================

  @override
  Future<void> dispose() async {
    MobileAiSettings.preferred.removeListener(_submitRealtimeAi);
    _renderLogTimer?.cancel();
    _renderLogTimer = null;
    _disposed = true;
    ++_connectionGeneration;
    ++_searchGeneration;
    _identityHandshake?.cancel();
    _identityHandshake = null;
    try {
      await SerialService.cancelSearch();
    } catch (_) {
      // The search worker retains ownership until its native cleanup completes.
    }
    realtimeAi.removeListener(_onRealtimeAiChanged);
    realtimeAi.dispose();
    _awaitingLegacyCalibration = false;
    final calibrationCompleter = _calibrationCompleter;
    _calibrationCompleter = null;
    if (calibrationCompleter != null && !calibrationCompleter.isCompleted) {
      calibrationCompleter.completeError(StateError('应用已关闭'));
    }
    final alarmCompleter = _alarmConfigCompleter;
    _alarmConfigCompleter = null;
    if (alarmCompleter != null && !alarmCompleter.isCompleted) {
      alarmCompleter.completeError(StateError('应用已关闭'));
    }
    await _byteSub?.cancel();
    await _alarmModuleByteSub?.cancel();
    _alarmModuleByteSub = null;
    _stopThermalHeartbeat();
    _stopVisibleHeartbeat();
    await _temperatureAlarmAudio.dispose();
    await _alarmModuleSerial.dispose();
    starthermal?.removeListener(_onStarThermalChanged);
    starthermal?.dispose();
    starthermal = null;
    await _serial.dispose();
    await AppLogService.instance.flush();
    super.dispose();
  }

  // ============================================================
  // 拍摄 / 录制 (软件图库)
  // ============================================================

  /// 是否正在录制. 供 UI 切按钮图标 / 显示红点用.
  bool get isRecording =>
      CaptureService.instance.state == RecordingState.recording;
  int get recordedFrameCount => CaptureService.instance.frameCount;
  String? get recordingPath => CaptureService.instance.activePath;

  /// 把当前最新一帧打包成 photo `.btpkg`. 返回写入路径.
  /// 槽位独立: 当前没有热成像就只存可见光, 没有可见光就只存热成像,
  /// 两者都没有时会写出一个空帧 (slotMask=0) — 用户主动关停两路推流时仍可"占位拍摄".
  Future<String> capturePhoto({String note = ''}) => AppLog.run(
    'host.device.capturePhoto',
    'capturePhoto',
    () async {
      final tf = thermalFrame;
      final hasThermal = tf != null && tf.isNotEmpty;
      final hasVisible =
          supportsVisibleLight && visibleRgb888 != null && visibleWidth > 0;
      // 触发后台刷新, 不阻塞.
      unawaited(_refreshLocationCache());
      final path = await CaptureService.instance.takePhoto(
        thermal: hasThermal ? tf : null,
        thermalW: thermalWidth,
        thermalH: thermalHeight,
        visibleRgb888: hasVisible ? visibleRgb888 : null,
        visibleW: hasVisible ? visibleWidth : 0,
        visibleH: hasVisible ? visibleHeight : 0,
        lat: _cachedLat,
        lng: _cachedLng,
        alt: _cachedAlt,
        place: _cachedPlace,
        deviceSn: deviceSerial,
        note: note,
        renderParams: renderParams.toJson(),
      );
      final slotsLabel = [if (hasThermal) '热', if (hasVisible) '可见'].join('+');
      _log('info', '拍摄成功 [${slotsLabel.isEmpty ? "空帧" : slotsLabel}]: $path');
      notifyListeners();
      return path;
    },
  );

  /// 开始录制. 录制期间由内部 30fps 计时器周期采样当前槽位状态, 与推流开关无耦合.
  Future<String> startRecording({String note = ''}) =>
      AppLog.run('host.device.startRecording', 'startRecording', () async {
        if (isRecording) throw StateError('已经在录制中');
        unawaited(_refreshLocationCache());
        final path = await CaptureService.instance.startRecording(
          thermalW: thermalWidth,
          thermalH: thermalHeight,
          visibleW: supportsVisibleLight ? visibleWidth : 0,
          visibleH: supportsVisibleLight ? visibleHeight : 0,
          lat: _cachedLat,
          lng: _cachedLng,
          alt: _cachedAlt,
          place: _cachedPlace,
          deviceSn: deviceSerial,
          note: note,
          renderParams: renderParams.toJson(),
        );
        _startRecordTicker();
        _log('info', '开始录制: $path');
        notifyListeners();
        return path;
      });

  Future<String?> stopRecording() =>
      AppLog.run('host.device.stopRecording', 'stopRecording', () async {
        _stopRecordTicker();
        final path = await CaptureService.instance.stopRecording();
        if (path != null) {
          _log('info', '录制结束: $path');
        }
        notifyListeners();
        return path;
      });

  // 录制采样器: 固定 ~30 FPS, 每 tick 把当前槽位 (任一可缺席) 推给 CaptureService.
  Timer? _recordTicker;
  void _startRecordTicker() {
    _recordTicker?.cancel();
    _recordTicker = Timer.periodic(const Duration(milliseconds: 33), (_) {
      if (!isRecording) return;
      final tf = thermalFrame;
      final hasThermal = tf != null && tf.isNotEmpty;
      final hasVisible =
          supportsVisibleLight && visibleRgb888 != null && visibleWidth > 0;
      CaptureService.instance.pushFrame(
        thermal: hasThermal ? tf : null,
        visibleRgb888: hasVisible ? visibleRgb888 : null,
        visibleW: hasVisible ? visibleWidth : 0,
        visibleH: hasVisible ? visibleHeight : 0,
      );
    });
  }

  void _stopRecordTicker() {
    _recordTicker?.cancel();
    _recordTicker = null;
  }

  /// 尝试拿 GPS. 失败/拒绝/超时一律返回 null, 不阻塞拍摄主流程.
  /// 返回 (lat, lng, alt).
  Future<(double, double, double)?> _tryGetLocation() async {
    try {
      // 桌面端 geolocator 在无定位服务时直接抛, 一律 catch 兜底.
      var perm = await geo.Geolocator.checkPermission();
      if (perm == geo.LocationPermission.denied) {
        perm = await geo.Geolocator.requestPermission();
      }
      if (perm == geo.LocationPermission.denied ||
          perm == geo.LocationPermission.deniedForever) {
        return null;
      }
      final pos = await geo.Geolocator.getCurrentPosition(
        locationSettings: const geo.LocationSettings(
          accuracy: geo.LocationAccuracy.low,
        ),
      ).timeout(const Duration(milliseconds: 2000));
      return (pos.latitude, pos.longitude, pos.altitude);
    } catch (_) {
      return null;
    }
  }

  /// 反向地理编码: 把经纬度查成人读地名 (如 "广州市天河区").
  /// 通过 OpenStreetMap Nominatim HTTP 接口实现, 跨平台 (Windows/Android 均可).
  /// 失败/超时/无网一律返回 null, 不阻塞拍摄主流程.
  Future<String?> _reverseGeocode(double lat, double lng) async {
    HttpClient? client;
    try {
      client = HttpClient()
        ..connectionTimeout = const Duration(milliseconds: 2500);
      final uri = Uri.parse(
        'https://nominatim.openstreetmap.org/reverse'
        '?lat=$lat&lon=$lng&format=json&zoom=14&addressdetails=1'
        '&accept-language=zh-CN',
      );
      final req = await client
          .getUrl(uri)
          .timeout(const Duration(milliseconds: 2500));
      // Nominatim 政策要求 User-Agent.
      req.headers.set('User-Agent', 'BananaThermalStudio/1.0');
      final resp = await req.close().timeout(
        const Duration(milliseconds: 3500),
      );
      if (resp.statusCode != 200) return null;
      final body = await resp
          .transform(const Utf8Decoder())
          .join()
          .timeout(const Duration(milliseconds: 2500));
      final m = json.decode(body) as Map<String, dynamic>;
      final addr = (m['address'] as Map?)?.cast<String, dynamic>();
      if (addr != null) {
        // 按 "国 > 省/州 > 市 > 区/县 > 街道" 顺序拼.
        final parts = <String>[
          for (final k in const [
            'country',
            'state',
            'province',
            'city',
            'county',
            'district',
            'suburb',
            'town',
            'village',
            'road',
          ])
            if ((addr[k] as String?)?.isNotEmpty ?? false) addr[k] as String,
        ];
        final joined = parts.toSet().toList().join(' ');
        if (joined.isNotEmpty) return joined;
      }
      final display = (m['display_name'] as String?)?.trim();
      return (display == null || display.isEmpty) ? null : display;
    } catch (_) {
      return null;
    } finally {
      client?.close(force: true);
    }
  }
}

/// 标记 [AppState.downloadPhoto] 被业务侧 abort (例如指纹命中本地缓存,
/// 不再需要剩余字节). caller 应 catch 它并切换到本地缓存读路径.
class PhotoDownloadAbortedException implements Exception {
  const PhotoDownloadAbortedException();
  @override
  String toString() => 'PhotoDownloadAbortedException';
}

/// 片上单张图片元数据 (来自 `check` 命令返回的 JSON).
class PhotoMeta {
  final int index;
  final String filename;
  final int size;
  final String? mode; // 'thermal' / 'dual' 等
  final String? dataFormat; // 'HTPH-V2' / 'raw' 等
  final double? tempMax;
  final double? tempMin;

  /// Optional verified local StarThermal resource, displayed in the device gallery.
  final String? localPath;

  const PhotoMeta({
    required this.index,
    required this.filename,
    required this.size,
    this.mode,
    this.dataFormat,
    this.tempMax,
    this.tempMin,
    this.localPath,
  });

  factory PhotoMeta.fromJson(Map<String, dynamic> j) => PhotoMeta(
    index: (j['index'] as num?)?.toInt() ?? -1,
    filename:
        j['filename']?.toString() ??
        'photo_${(j['index'] as num?)?.toInt() ?? 0}.dat',
    size: (j['size'] as num?)?.toInt() ?? 0,
    mode: j['mode']?.toString(),
    dataFormat: j['dataFormat']?.toString(),
    tempMax: (j['temperatureMax'] as num?)?.toDouble(),
    tempMin: (j['temperatureMin'] as num?)?.toDouble(),
  );
}
