/// 实时投屏 Tab - 现代扁平卡片布局.
library;

import 'dart:io' show Platform;
import 'dart:typed_data';

import 'package:fl_chart/fl_chart.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart'
    show DeviceOrientation, LogicalKeyboardKey, SystemChrome;
import 'package:provider/provider.dart';
import 'package:file_picker/file_picker.dart';

import '../app_state.dart';
import '../logging/app_log_service.dart';
import '../fusion/fusion.dart';
import '../main.dart'
    show
        appWideBreakpoint,
        appConsoleExpanded,
        appPhotoDownloadDir,
        setTemperatureRecordInterval;
import '../render/render_params.dart';
import '../render/render_pipeline.dart';
import '../render/realtime_render_cache.dart';
import '../render/ai_super_resolution.dart';
import '../render/photo_ai_model.dart';
import '../render/photo_ai_runtime.dart';
import 'ai_runtime_install_ui.dart';
import '../temperature/temperature_history_store.dart';
import '../temperature/temperature_recorder.dart';
import 'connection_bar.dart';
import 'app_font.dart';
import 'software_gallery_tab.dart' show softwareGalleryRefreshTrigger;
import 'banana_toast.dart';
import 'temperature_export_dialog.dart';
import 'widgets/rgb_image_view.dart';
import 'widgets/thermal_canvas.dart';

/// 主画面 marker / 光标模式存储 (文件级单例).
///
/// 提出 `_ThermalCardState` 之外, 是因为 Android 手机进入全屏会强制
/// `setPreferredOrientations(landscape)`, 触发 home_shell 的
/// LayoutBuilder narrow↔wide 切换, 整树重建, `_ThermalCardState` 被
/// dispose 重 mount, 列表清空, 且全屏路由内 `widget.onAddPoint` 闭包
/// 拿到的是已死的 state (mounted=false 直接 return) — 用户点击毫无反应.
/// 用 ChangeNotifier 单例兜底, 跨 state 生命周期持久, 全屏视图也直接
/// 读写它, 不再走父 state 回调.
class _ThermalMarkersStore extends ChangeNotifier {
  _ThermalMarkersStore._();
  static final _ThermalMarkersStore instance = _ThermalMarkersStore._();

  TemperatureRecorder get _recorder => TemperatureRecorder.instance;
  List<MeasurementPoint> get points => _recorder.points;
  MeasurementPoint? get singlePoint => _recorder.singlePoint;

  /// false=多点标签 (点击放置/移除 marker), true=单点测温光标.
  bool _cursorMode = !Platform.isAndroid;
  bool get cursorMode => _cursorMode;
  set cursorMode(bool v) {
    if (_cursorMode == v) return;
    _cursorMode = v;
    notifyListeners();
  }

  void add(int px, int py) {
    _recorder.addPoint(px, py);
    notifyListeners();
  }

  void setSingle(int px, int py) {
    _recorder.setSinglePoint(px, py);
    notifyListeners();
  }

  void removeAt(int i) {
    if (i < 0 || i >= _recorder.points.length) return;
    _recorder.removePointAt(i);
    notifyListeners();
  }

  void clear() {
    if (!_recorder.hasSelection) return;
    _recorder.clearSelections();
    notifyListeners();
  }

  bool get hasCursor => _recorder.hasSelection;
}

class RealtimeTab extends StatelessWidget {
  const RealtimeTab({super.key});

  @override
  Widget build(BuildContext context) {
    // 桌面/PC: 拍摄栏以"嵌入式 tab"形式贴挂在主画面 Card 底沿 (见 _ThermalCardState).
    // Android: 拍摄栏作为浮窗叠在画面内底部居中 (见 canvasArea).
    return ValueListenableBuilder<double>(
      valueListenable: appWideBreakpoint,
      builder: (context, breakpoint, _) => LayoutBuilder(
        builder: (context, c) {
          final wide = c.maxWidth > breakpoint;
          final body = wide
              ? Column(
                  children: [
                    if (Platform.isAndroid) ...const [
                      ConnectionBar(),
                      SizedBox(height: 12),
                    ],
                    const Expanded(
                      child: Row(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          Expanded(flex: 1, child: _ThermalCard()),
                          SizedBox(width: 12),
                          Expanded(flex: 1, child: _RightAside()),
                        ],
                      ),
                    ),
                    const SizedBox(height: 12),
                    const _CollapsibleConsole(expandedHeight: 180),
                  ],
                )
              : const _NarrowLayout();
          // 桌面拍摄栏不再外层悬浮: 已由 _ThermalCardState 挂在主画面 Card 底沿,
          // 与画面边框融合 (顶平底圆, 嵌入式 tab 风格).
          return body;
        },
      ),
    );
  }
}

/// 窄屏纵向堆叠. 用 SingleChildScrollView 保证小窗口可滚动到底.
class _NarrowLayout extends StatelessWidget {
  const _NarrowLayout();
  @override
  Widget build(BuildContext context) {
    if (Platform.isAndroid) {
      // Android 专用排版:
      //   1) ConnectionBar (随滚动, 带水平内边距)
      //   2) 主画面 (全宽, edgeToEdge 不几乎贴屏边)
      //   3) KPI 三温度 (与主画面与趋势接壤)
      //   4) 温度趋势 / 控制面板 / 串口控制台
      // 主画面以外的卡片给 12 边距, 主画面横向贴边 (将 home_shell 的 hPad 在
      // 该区域本地抵消 — 用 OverflowBox + MediaQuery 拉算达实际屏宽).
      const sidePad = EdgeInsets.symmetric(horizontal: 12);
      return SingleChildScrollView(
        child: Column(
          children: [
            const Padding(padding: sidePad, child: ConnectionBar()),
            const SizedBox(height: 12),
            // 全宽主画面: 抵消外部 home_shell 的两侧 hPad(12)
            const _ThermalCard(edgeToEdge: true),
            const SizedBox(height: 8),
            const Padding(padding: sidePad, child: _KpiRow()),
            const SizedBox(height: 8),
            const Padding(
              padding: sidePad,
              child: SizedBox(height: 160, child: _ChartCard()),
            ),
            const SizedBox(height: 12),
            const Padding(padding: sidePad, child: _ControlsCard()),
            const SizedBox(height: 12),
            const Padding(
              padding: sidePad,
              child: _CollapsibleConsole(expandedHeight: 200),
            ),
          ],
        ),
      );
    }
    // 桌面 narrow 模式 — 原版不动.
    return SingleChildScrollView(
      child: Column(
        children: const [
          _KpiRow(),
          SizedBox(height: 12),
          AspectRatio(aspectRatio: 4 / 3, child: _ThermalCard()),
          SizedBox(height: 12),
          SizedBox(height: 160, child: _ChartCard()),
          SizedBox(height: 12),
          _ControlsCard(),
          SizedBox(height: 12),
          _CollapsibleConsole(expandedHeight: 200),
        ],
      ),
    );
  }
}

class _KpiRow extends StatelessWidget {
  const _KpiRow();

  @override
  Widget build(BuildContext context) {
    final app = context.watch<AppState>();
    return Row(
      children: [
        Expanded(
          child: _KpiTile(
            label: '最高温度',
            value: app.tMax,
            color: const Color(0xFFFF5252),
            icon: Icons.local_fire_department_rounded,
          ),
        ),
        const SizedBox(width: 12),
        Expanded(
          child: _KpiTile(
            label: '最低温度',
            value: app.tMin,
            color: const Color(0xFF42A5F5),
            icon: Icons.ac_unit_rounded,
          ),
        ),
        const SizedBox(width: 12),
        Expanded(
          child: _KpiTile(
            label: '平均温度',
            value: app.tAvg,
            color: const Color(0xFF66BB6A),
            icon: Icons.analytics_rounded,
          ),
        ),
      ],
    );
  }
}

class _KpiTile extends StatelessWidget {
  final String label;
  final double value;
  final Color color;
  final IconData icon;
  const _KpiTile({
    required this.label,
    required this.value,
    required this.color,
    required this.icon,
  });

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    // 窄屏 (< 480) 紧凑模式: 缩小 padding / icon / 字体, 防止 3 列在手机挤爆.
    final compact = MediaQuery.of(context).size.width < 480;
    final hp = compact ? 10.0 : 18.0;
    final vp = compact ? 10.0 : 14.0;
    final iconSide = compact ? 32.0 : 42.0;
    final iconSize = compact ? 18.0 : 22.0;
    final valueSize = compact ? 17.0 : 22.0;
    final labelSize = compact ? 11.0 : 12.0;
    return Card(
      child: Padding(
        padding: EdgeInsets.symmetric(horizontal: hp, vertical: vp),
        child: Row(
          children: [
            Container(
              width: iconSide,
              height: iconSide,
              decoration: BoxDecoration(
                color: color.withValues(alpha: 0.16),
                borderRadius: BorderRadius.circular(compact ? 10 : 12),
              ),
              child: Icon(icon, color: color, size: iconSize),
            ),
            SizedBox(width: compact ? 8 : 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    label,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: labelSize,
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    '${value.toStringAsFixed(1)} °C',
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: valueSize,
                      fontWeight: FontWeight.w700,
                      fontFamily: currentAppFontFamily,
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _ThermalCard extends StatefulWidget {
  /// Android 紧贴屏边模式: 移除 Card 外边距/圆角, 收紧内边距, 启用悬浮按钮.
  final bool edgeToEdge;
  const _ThermalCard({this.edgeToEdge = false});

  @override
  State<_ThermalCard> createState() => _ThermalCardState();
}

class _ThermalCardState extends State<_ThermalCard> {
  final _renderCache = RealtimeRenderCache();

  /// 主画面 marker / 光标模式: 委托给文件级单例, 跨 state 重建持久.
  /// 详见 [_ThermalMarkersStore] 注释.
  _ThermalMarkersStore get _store => _ThermalMarkersStore.instance;

  @override
  void initState() {
    super.initState();
    _store.addListener(_onStoreChanged);
    TemperatureRecorder.instance.addListener(_onStoreChanged);
  }

  @override
  void dispose() {
    _store.removeListener(_onStoreChanged);
    TemperatureRecorder.instance.removeListener(_onStoreChanged);
    super.dispose();
  }

  void _onStoreChanged() {
    if (mounted) setState(() {});
  }

  /// 按当前帧生成实时 markers.
  List<TempMarker> _liveMarkers(RenderedFrame? frame) {
    if (frame == null) return const [];
    return [
      for (final p in _store.points)
        if (p.x >= 0 && p.x < frame.width && p.y >= 0 && p.y < frame.height)
          TempMarker(p.x, p.y, frame.temperatureField[p.y * frame.width + p.x]),
    ];
  }

  TempMarker? _liveSingleCursor(RenderedFrame? frame) {
    final p = _store.singlePoint;
    if (frame == null ||
        p == null ||
        p.x < 0 ||
        p.x >= frame.width ||
        p.y < 0 ||
        p.y >= frame.height) {
      return null;
    }
    return TempMarker(
      p.x,
      p.y,
      frame.temperatureField[p.y * frame.width + p.x],
    );
  }

  Future<void> _openFullscreen() async {
    // 全屏模式: Android 手机强制横屏 + 沉浸; 平板 (shortestSide >= 600)
    // 通常已是横屏使用, 不再强转向直接展开, 避免不必要的旋转动画 + 心跳
    // 漏拍. 退出时同样仅手机还原竖屏.
    //
    // 推流自停 bug: 旋转 + 路由 push 主线程阻塞数百毫秒, 500 ms 心跳漏拍
    // 超 1 s 固件保活超时自停. 入场和退场各用 `kickStreamsBurst()` 在
    // 0/150/400/800/1300 ms 五拨补发, 必然命中保活窗口拉回推流.
    final app = context.read<AppState>();
    final isTablet = MediaQuery.of(context).size.shortestSide >= 600;
    final rotateAndroidPhone = Platform.isAndroid && !isTablet;
    if (rotateAndroidPhone) {
      await SystemChrome.setPreferredOrientations([
        DeviceOrientation.landscapeLeft,
        DeviceOrientation.landscapeRight,
      ]);
    }
    if (!mounted) {
      if (rotateAndroidPhone) {
        await SystemChrome.setPreferredOrientations([
          DeviceOrientation.portraitUp,
          DeviceOrientation.portraitDown,
        ]);
      }
      return;
    }
    app.kickStreamsBurst();
    try {
      await Navigator.of(context).push(
        MaterialPageRoute(
          fullscreenDialog: true,
          builder: (_) => const _FullscreenThermalView(),
        ),
      );
    } finally {
      if (rotateAndroidPhone) {
        await SystemChrome.setPreferredOrientations([
          DeviceOrientation.portraitUp,
          DeviceOrientation.portraitDown,
        ]);
      }
    }
    if (!mounted) return;
    app.kickStreamsBurst();
  }

  @override
  Widget build(BuildContext context) {
    final app = context.watch<AppState>();
    final isAndroid = Platform.isAndroid;
    final isWindows = Platform.isWindows;
    final supportsViewTools = isAndroid || isWindows;
    final supportsVisibleLight = app.supportsVisibleLight;
    final edge = widget.edgeToEdge;

    RenderedFrame? frame;
    if (app.thermalFrame != null) {
      frame = _renderCache.render(
        PhotoRenderInput(
          temperatures: app.thermalFrame!,
          width: app.thermalWidth,
          height: app.thermalHeight,
          params: app.renderParams,
          visibleRgb: supportsVisibleLight ? app.visibleRgb888 : null,
          visibleW: supportsVisibleLight ? app.visibleWidth : 0,
          visibleH: supportsVisibleLight ? app.visibleHeight : 0,
        ),
      );
    } else {
      _renderCache.clear();
    }

    final headerPad = edge
        ? const EdgeInsets.fromLTRB(12, 10, 8, 4)
        : const EdgeInsets.fromLTRB(16, 16, 16, 0);
    final canvasPad = edge
        ? const EdgeInsets.fromLTRB(0, 0, 0, 0)
        : const EdgeInsets.fromLTRB(16, 12, 16, 16);

    Widget header = Padding(
      padding: headerPad,
      child: Row(
        children: [
          const Icon(Icons.thermostat_rounded, size: 18),
          const SizedBox(width: 8),
          const Text(
            '主画面',
            style: TextStyle(fontWeight: FontWeight.w700, fontSize: 15),
          ),
          const Spacer(),
          if (isAndroid) ...[
            const _StreamToggleIcon(
              icon: Icons.thermostat_rounded,
              tooltip: '热成像推流',
              channel: _StreamChannel.thermal,
            ),
            if (supportsVisibleLight) ...const [
              SizedBox(width: 8),
              _StreamToggleIcon(
                icon: Icons.photo_camera_rounded,
                tooltip: '可见光推流',
                channel: _StreamChannel.visible,
              ),
              SizedBox(width: 8),
              _VisibleFloatingLauncher(iconOnly: true),
            ],
          ] else ...[
            const _ThermalStreamSwitch(),
            if (supportsVisibleLight) ...const [
              SizedBox(width: 14),
              _VisibleStreamSwitch(),
              SizedBox(width: 14),
              _VisibleFloatingLauncher(),
            ],
          ],
        ],
      ),
    );

    // Android / Windows 双模式: false=多点标签 (点击放置/移除 marker),
    // true=单点测温。Windows 点击后固定光标，再次点击即可移动位置；
    // 模式和标记由单例保存，普通/全屏视图无缝共用。
    final cursorMode = _store.cursorMode;
    // 仅可见光路径: 用户只开了 vstream, 此时 frame 为 null, 直接走 RgbImageView
    // 显示纯可见光画面, 不走热像渲染管线 (避免假装等待热像数据).
    final visibleOnly =
        supportsVisibleLight && frame == null && app.visibleRgb888 != null;
    Widget canvas = visibleOnly
        ? RgbImageView(
            rgb: app.visibleRgb888,
            width: app.visibleWidth,
            height: app.visibleHeight,
            fit: BoxFit.contain,
          )
        : ThermalCanvas(
            frame: frame,
            displayFrame: app.realtimeAi.enhancedFrame,
            interpolate: app.interpolateLive,
            displayConfiguration: (
              app.renderParams,
              app.realtimeAiEnabled,
              app.currentPort,
            ),
            markers: cursorMode ? const [] : _liveMarkers(frame),
            onAddMarker: (supportsViewTools && !cursorMode)
                ? (px, py, _) => _store.add(px, py)
                : null,
            onRemoveMarker: (supportsViewTools && !cursorMode)
                ? _store.removeAt
                : null,
            fixedCursor: (supportsViewTools && cursorMode)
                ? _liveSingleCursor(frame)
                : null,
            onSetFixedCursor: (supportsViewTools && cursorMode)
                ? (px, py, _) => _store.setSingle(px, py)
                : null,
            showCursorTemp: isAndroid
                ? cursorMode
                : (cursorMode && app.renderParams.showCursorTemp),
            showHotSpot: app.renderParams.showHotSpot,
            showColdSpot: app.renderParams.showColdSpot,
            showTemperatureLegend: app.renderParams.showTemperatureLegend,
            temperatureLegendOrientation:
                app.renderParams.temperatureLegendOrientation,
            temperatureLegendSide: app.renderParams.temperatureLegendSide,
            temperatureLegendTransparency:
                app.renderParams.temperatureLegendTransparency,
            showTemperatureLegendDetails:
                app.renderParams.showTemperatureLegendDetails,
            temperatureLegendInsets:
                app.renderParams.temperatureLegendSide ==
                    TemperatureLegendSide.right
                ? EdgeInsets.fromLTRB(
                    12,
                    app.renderParams.temperatureLegendOrientation ==
                            TemperatureLegendOrientation.vertical
                        ? 132
                        : 12,
                    12,
                    66,
                  )
                : const EdgeInsets.all(12),
            onCloseTemperatureLegend: () => app.updateRenderParams(
              app.renderParams.copyWith(showTemperatureLegend: false),
            ),
            placeholder: '等待推流数据…',
          );

    final toolButtons = [
      _FloatingMiniButton(
        icon: Icons.fullscreen_rounded,
        tooltip: '全屏',
        onTap: (frame == null && !visibleOnly) ? null : _openFullscreen,
      ),
      _FloatingMiniButton(
        icon: cursorMode ? Icons.touch_app_rounded : Icons.my_location_rounded,
        tooltip: cursorMode ? '切到多点标签' : '切到单点光标',
        highlighted: cursorMode,
        onTap: () => _store.cursorMode = !cursorMode,
      ),
      _FloatingMiniButton(
        icon: Icons.cleaning_services_rounded,
        tooltip: '清理光标',
        onTap: _store.hasCursor ? _store.clear : null,
      ),
    ];
    final viewTools = Column(spacing: 8, children: toolButtons);

    if (edge) {
      final aspect = visibleOnly && app.visibleHeight > 0
          ? app.visibleWidth / app.visibleHeight
          : frame != null
          ? frame.width / frame.height
          : 4 / 3;
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          AspectRatio(aspectRatio: aspect, child: canvas),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
            child: Wrap(
              alignment: WrapAlignment.spaceBetween,
              crossAxisAlignment: WrapCrossAlignment.center,
              spacing: 8,
              runSpacing: 4,
              children: [
                Row(
                  mainAxisSize: MainAxisSize.min,
                  spacing: 4,
                  children: toolButtons,
                ),
                const _CaptureBar(embedded: true, compact: true),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12),
            child: Wrap(
              spacing: 8,
              runSpacing: 4,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                const _RealtimeAiSwitch(),
                const _StreamToggleIcon(
                  icon: Icons.thermostat_rounded,
                  tooltip: '热成像推流',
                  channel: _StreamChannel.thermal,
                ),
                if (supportsVisibleLight) ...const [
                  _StreamToggleIcon(
                    icon: Icons.photo_camera_rounded,
                    tooltip: '可见光推流',
                    channel: _StreamChannel.visible,
                  ),
                  _VisibleFloatingLauncher(iconOnly: true),
                ],
              ],
            ),
          ),
        ],
      );
    }

    Widget canvasArea;
    if (isAndroid) {
      canvasArea = Stack(
        children: [
          Positioned.fill(child: canvas),
          // 悬浮按钮: 全屏 / 模式切换 / 清理光标
          Positioned(right: 8, top: 8, child: viewTools),
          // 拍摄/录制栏: 主画面框内右下角嵌入挂载. 桌面与 Android 共用,
          // 蓝色胶囊 + 四角圆角, 与画面边缘留 12px 间距, 不溢出 Card 边框.
          // Android 端开启 compact 模式 (整体小一号).
          const Positioned(
            right: 8,
            bottom: 8,
            child: _CaptureBar(embedded: true, compact: true),
          ),
        ],
      );
    } else {
      // 桌面端: 同样在 canvas 内放右下角嵌入式拍摄栏, 与 Android 风格统一.
      canvasArea = Stack(
        children: [
          Positioned.fill(child: canvas),
          if (supportsViewTools)
            Positioned(right: 12, top: 12, child: viewTools),
          const Positioned(
            right: 12,
            bottom: 12,
            child: _CaptureBar(embedded: true),
          ),
        ],
      );
    }

    final inner = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        header,
        if (isWindows || isAndroid)
          const Padding(
            padding: EdgeInsets.symmetric(horizontal: 16),
            child: _RealtimeAiSwitch(),
          ),
        if (!edge) const SizedBox(height: 12),
        Expanded(
          child: Padding(padding: canvasPad, child: canvasArea),
        ),
      ],
    );

    return Card(child: inner);
  }
}

/// 主画面右上角悬浮迷你按钮 (Android / Windows 共用).
class _FloatingMiniButton extends StatelessWidget {
  final IconData icon;
  final String tooltip;
  final VoidCallback? onTap;

  /// 高亮态: 表示当前功能已激活 (例: 单点光标模式开启时).
  final bool highlighted;
  const _FloatingMiniButton({
    required this.icon,
    required this.tooltip,
    required this.onTap,
    this.highlighted = false,
  });
  @override
  Widget build(BuildContext context) {
    final disabled = onTap == null;
    final scheme = Theme.of(context).colorScheme;
    final bg = highlighted
        ? scheme.primary.withValues(alpha: disabled ? 0.4 : 0.85)
        : Colors.black.withValues(alpha: disabled ? 0.25 : 0.55);
    final fg = highlighted
        ? scheme.onPrimary
        : Colors.white.withValues(alpha: disabled ? 0.5 : 0.95);
    return Material(
      color: bg,
      shape: const CircleBorder(),
      clipBehavior: Clip.antiAlias,
      child: Tooltip(
        message: tooltip,
        child: InkWell(
          onTap: onTap,
          child: SizedBox(
            width: 36,
            height: 36,
            child: Icon(icon, size: 20, color: fg),
          ),
        ),
      ),
    );
  }
}

enum _StreamChannel { thermal, visible }

/// Android 紧凑切换按钮: 用图标代替 Switch, on/off 颜色区分, 节省横向空间.
class _StreamToggleIcon extends StatelessWidget {
  final IconData icon;
  final String tooltip;
  final _StreamChannel channel;
  const _StreamToggleIcon({
    required this.icon,
    required this.tooltip,
    required this.channel,
  });
  @override
  Widget build(BuildContext context) {
    final app = context.watch<AppState>();
    final scheme = Theme.of(context).colorScheme;
    final supported =
        channel == _StreamChannel.thermal || app.supportsVisibleLight;
    final enabled = app.status == ConnectionStatus.connected && supported;
    final on = channel == _StreamChannel.thermal
        ? app.thermalStreamEnabled
        : app.visibleStreamEnabled;
    final color = !enabled
        ? scheme.onSurfaceVariant.withValues(alpha: 0.4)
        : (on ? scheme.primary : scheme.onSurfaceVariant);
    final bg = !enabled
        ? Colors.transparent
        : (on
              ? scheme.primaryContainer.withValues(alpha: 0.6)
              : scheme.surfaceContainerHighest);
    return Tooltip(
      message: '$tooltip · ${on ? "开" : "关"}',
      child: Material(
        color: bg,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
        child: InkWell(
          borderRadius: BorderRadius.circular(8),
          onTap: enabled
              ? () {
                  if (channel == _StreamChannel.thermal) {
                    app.setThermalStream(!app.thermalStreamEnabled);
                  } else {
                    app.setVisibleStream(!app.visibleStreamEnabled);
                  }
                }
              : null,
          child: Padding(
            padding: const EdgeInsets.all(6),
            child: Icon(icon, size: 18, color: color),
          ),
        ),
      ),
    );
  }
}

/// 全屏热像视图 (Android / Windows). 顶部右侧浮按钮: 退出 / 光标模式 / 清理.
///
/// 不再接收外部 callbacks: 主画面 marker / 光标模式都委托给文件级单例
/// [_ThermalMarkersStore]. 这样手机端进入全屏强制旋转触发 home_shell
/// LayoutBuilder narrow↔wide 切换、_ThermalCardState 被 dispose 后,
/// 全屏视图仍能正常添加/删除 marker (单例对象不会随之销毁).
class _FullscreenThermalView extends StatefulWidget {
  const _FullscreenThermalView();
  @override
  State<_FullscreenThermalView> createState() => _FullscreenThermalViewState();
}

class _FullscreenThermalViewState extends State<_FullscreenThermalView> {
  final _renderCache = RealtimeRenderCache();
  _ThermalMarkersStore get _store => _ThermalMarkersStore.instance;

  // 浮窗位置 (左上角偏移). null 表示尚未基于布局尺寸初始化, 首次 build 时按
  // 默认位置 (left=8/top=8, right=8/top=64) 初始化. 用户拖动后保持自定义位置.
  Offset? _leftPos;
  Offset? _rightPos;
  // 手机进入全屏强制旋转, LayoutBuilder 会在旋转前后重发不同 maxW.
  // 仅在用户未手动拖动过右侧浮窗时, 让默认位置随 maxW 重算, 避免
  // 旋转前的窄屏 maxW 算出的位置留在画面中间贴着左侧浮窗.
  bool _rightDragged = false;
  bool _leftCollapsed = false;
  bool _rightCollapsed = false;
  static const double _panelW = 200;
  static const double _bottomMargin = 8;
  static const double _minPanelH = 120;
  static const double _collapsedH = 26;

  @override
  void initState() {
    super.initState();
    _store.addListener(_onStoreChanged);
    TemperatureRecorder.instance.addListener(_onStoreChanged);
    // 兜底: 首帧渲染完立即 kick 一次推流, 防止旋转动画卡顿造成心跳漏拍后
    // 固件已自停的情况.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      context.read<AppState>().kickStreamsBurst();
    });
  }

  @override
  void dispose() {
    _store.removeListener(_onStoreChanged);
    TemperatureRecorder.instance.removeListener(_onStoreChanged);
    super.dispose();
  }

  void _onStoreChanged() {
    if (mounted) setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final app = context.watch<AppState>();
    final supportsVisibleLight = app.supportsVisibleLight;
    final cursorMode = _store.cursorMode;
    RenderedFrame? frame;
    if (app.thermalFrame != null) {
      frame = _renderCache.render(
        PhotoRenderInput(
          temperatures: app.thermalFrame!,
          width: app.thermalWidth,
          height: app.thermalHeight,
          params: app.renderParams,
          visibleRgb: supportsVisibleLight ? app.visibleRgb888 : null,
          visibleW: supportsVisibleLight ? app.visibleWidth : 0,
          visibleH: supportsVisibleLight ? app.visibleHeight : 0,
        ),
      );
    } else {
      _renderCache.clear();
    }
    final liveMarkers = (frame == null || cursorMode)
        ? const <TempMarker>[]
        : [
            for (final p in _store.points)
              if (p.x >= 0 &&
                  p.x < frame.width &&
                  p.y >= 0 &&
                  p.y < frame.height)
                TempMarker(
                  p.x,
                  p.y,
                  frame.temperatureField[p.y * frame.width + p.x],
                ),
          ];
    final singlePoint = _store.singlePoint;
    final liveSingleCursor =
        (!cursorMode ||
            frame == null ||
            singlePoint == null ||
            singlePoint.x < 0 ||
            singlePoint.x >= frame.width ||
            singlePoint.y < 0 ||
            singlePoint.y >= frame.height)
        ? null
        : TempMarker(
            singlePoint.x,
            singlePoint.y,
            frame.temperatureField[singlePoint.y * frame.width + singlePoint.x],
          );
    // 仅可见光路径: 当无热像但有可见光数据时, 用 RgbImageView 替代 ThermalCanvas.
    final visibleOnly =
        supportsVisibleLight && frame == null && app.visibleRgb888 != null;
    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.escape): () =>
            Navigator.of(context).maybePop(),
      },
      child: Focus(
        autofocus: true,
        child: Scaffold(
          backgroundColor: Colors.black,
          body: SafeArea(
            child: Stack(
              children: [
                // 全屏底色: 纯黑容器, 不挂手势, 让点击事件能直达上层 ThermalCanvas.
                // (历史问题: 这里曾叠 GestureDetector(onTap: pop), 在 gesture
                //  arena 与 ThermalCanvas 的 TapGestureRecognizer 互抢, 导致
                //  多点 marker 点击无响应. 退出全屏改由右上角浮动按钮承担.)
                const Positioned.fill(child: ColoredBox(color: Colors.black)),
                // 画面区铺满: 热像 4:3 在 16:9 横屏屏幕上天然有左右黑边,
                // 透明浮窗正好飘在黑边之上, 不遮挡有效画面.
                Positioned.fill(
                  child: Padding(
                    padding: const EdgeInsets.all(8),
                    child: visibleOnly
                        ? RgbImageView(
                            rgb: app.visibleRgb888,
                            width: app.visibleWidth,
                            height: app.visibleHeight,
                            fit: BoxFit.contain,
                          )
                        : ThermalCanvas(
                            frame: frame,
                            displayFrame: app.realtimeAi.enhancedFrame,
                            interpolate: app.interpolateLive,
                            displayConfiguration: (
                              app.renderParams,
                              app.realtimeAiEnabled,
                              app.currentPort,
                            ),
                            markers: liveMarkers,
                            onAddMarker: cursorMode
                                ? null
                                : (px, py, _) => _store.add(px, py),
                            onRemoveMarker: cursorMode ? null : _store.removeAt,
                            fixedCursor: liveSingleCursor,
                            onSetFixedCursor:
                                ((Platform.isAndroid || Platform.isWindows) &&
                                    cursorMode)
                                ? (px, py, _) => _store.setSingle(px, py)
                                : null,
                            showCursorTemp: cursorMode,
                            showHotSpot: app.renderParams.showHotSpot,
                            showColdSpot: app.renderParams.showColdSpot,
                            showTemperatureLegend:
                                app.renderParams.showTemperatureLegend,
                            temperatureLegendOrientation:
                                app.renderParams.temperatureLegendOrientation,
                            temperatureLegendSide:
                                app.renderParams.temperatureLegendSide,
                            temperatureLegendTransparency:
                                app.renderParams.temperatureLegendTransparency,
                            showTemperatureLegendDetails:
                                app.renderParams.showTemperatureLegendDetails,
                            // 全屏左右各有 200px 可拖动面板。默认把色标停靠
                            // 在对应面板内侧，避免初始位置互相遮挡。
                            temperatureLegendInsets:
                                app.renderParams.temperatureLegendSide ==
                                    TemperatureLegendSide.left
                                ? const EdgeInsets.fromLTRB(212, 12, 12, 12)
                                : const EdgeInsets.fromLTRB(12, 12, 212, 12),
                            onCloseTemperatureLegend: () =>
                                app.updateRenderParams(
                                  app.renderParams.copyWith(
                                    showTemperatureLegend: false,
                                  ),
                                ),
                            placeholder: '等待推流数据…',
                          ),
                  ),
                ),
                // 左侧透明浮窗: 温度 KPI + 趋势曲线 (可拖动, 可折叠)
                // 右侧透明浮窗: 推流开关 + 融合参数 (可拖动, 可折叠)
                // 用 Positioned.fill 把 LayoutBuilder 撑满 Stack, 否则 LayoutBuilder
                // 作为 Stack 非定位子级时尺寸退化, 右侧默认位置算不准.
                Positioned.fill(
                  child: LayoutBuilder(
                    builder: (ctx, c) {
                      final maxW = c.maxWidth;
                      final maxH = c.maxHeight;
                      _leftPos ??= const Offset(8, 8);
                      // 右侧浮窗: 未被用户拖动过时, 随 maxW 动态重算 (修复旋转前后 maxW
                      // 变化导致默认位置贴着左侧浮窗的问题).
                      if (!_rightDragged) {
                        _rightPos = Offset(maxW - _panelW - 8, 64);
                      }
                      final lp = _leftPos!;
                      final rp = _rightPos!;
                      final leftH = _leftCollapsed
                          ? _collapsedH
                          : (maxH - lp.dy - _bottomMargin).clamp(
                              _minPanelH,
                              maxH,
                            );
                      final rightH = _rightCollapsed
                          ? _collapsedH
                          : (maxH - rp.dy - _bottomMargin).clamp(
                              _minPanelH,
                              maxH,
                            );
                      void dragLeft(Offset d) {
                        setState(() {
                          final nx = (lp.dx + d.dx).clamp(
                            0.0,
                            (maxW - _panelW).clamp(0.0, maxW),
                          );
                          final ny = (lp.dy + d.dy).clamp(
                            0.0,
                            (maxH - _collapsedH).clamp(0.0, maxH),
                          );
                          _leftPos = Offset(nx, ny);
                        });
                      }

                      void dragRight(Offset d) {
                        setState(() {
                          _rightDragged = true;
                          final nx = (rp.dx + d.dx).clamp(
                            0.0,
                            (maxW - _panelW).clamp(0.0, maxW),
                          );
                          final ny = (rp.dy + d.dy).clamp(
                            0.0,
                            (maxH - _collapsedH).clamp(0.0, maxH),
                          );
                          _rightPos = Offset(nx, ny);
                        });
                      }

                      return Stack(
                        children: [
                          Positioned(
                            left: lp.dx,
                            top: lp.dy,
                            width: _panelW,
                            height: leftH,
                            child: _FullscreenLeftPanel(
                              onDrag: dragLeft,
                              collapsed: _leftCollapsed,
                              onToggleCollapsed: () => setState(
                                () => _leftCollapsed = !_leftCollapsed,
                              ),
                            ),
                          ),
                          Positioned(
                            left: rp.dx,
                            top: rp.dy,
                            width: _panelW,
                            height: rightH,
                            child: _FullscreenRightPanel(
                              onDrag: dragRight,
                              collapsed: _rightCollapsed,
                              showVisibleLight: supportsVisibleLight,
                              onToggleCollapsed: () => setState(
                                () => _rightCollapsed = !_rightCollapsed,
                              ),
                            ),
                          ),
                        ],
                      );
                    },
                  ),
                ),
                Positioned(
                  right: 12,
                  top: 12,
                  child: Column(
                    children: [
                      _FloatingMiniButton(
                        icon: Icons.fullscreen_exit_rounded,
                        tooltip: '退出全屏',
                        onTap: () => Navigator.of(context).maybePop(),
                      ),
                      const SizedBox(height: 8),
                      _FloatingMiniButton(
                        icon: cursorMode
                            ? Icons.touch_app_rounded
                            : Icons.my_location_rounded,
                        tooltip: cursorMode ? '切到多点标签' : '切到单点光标',
                        highlighted: cursorMode,
                        onTap: () => _store.cursorMode = !cursorMode,
                      ),
                      const SizedBox(height: 8),
                      _FloatingMiniButton(
                        icon: Icons.cleaning_services_rounded,
                        tooltip: '清理光标',
                        onTap: _store.hasCursor ? _store.clear : null,
                      ),
                    ],
                  ),
                ),
                // 全屏右下角嵌入式拍摄/录制栏: 与非全屏 canvasArea 内的胶囊一致,
                // 满足 "全屏也能拍摄录像" 的需求.
                const Positioned(
                  right: 12,
                  bottom: 12,
                  child: _CaptureBar(embedded: true, compact: true),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

// =========================================================================
// 全屏视图左右透明浮窗 (Android / Windows 全屏路由共用)
// =========================================================================

/// 通用透明浮窗外壳: 半透明黑底 + 细边 + 圆角. 内部 child 自行处理布局.
class _GlassPanel extends StatelessWidget {
  final Widget child;
  final EdgeInsets padding;
  const _GlassPanel({
    required this.child,
    this.padding = const EdgeInsets.fromLTRB(10, 10, 10, 10),
  });

  @override
  Widget build(BuildContext context) {
    return DecoratedBox(
      decoration: BoxDecoration(
        color: Colors.black.withValues(alpha: 0.42),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(
          color: Colors.white.withValues(alpha: 0.10),
          width: 1,
        ),
      ),
      child: Padding(padding: padding, child: child),
    );
  }
}

/// 浮窗顶部拖把: 透明 hit area + 一条 28x3 的灰色短杠提示可拖动.
/// onPanUpdate 把增量回传给父 state, 由父 state 累加更新 Positioned 偏移.
/// onTap 则用于折叠/展开浮窗 (折叠态下短杠变浅).
class _DragHandle extends StatelessWidget {
  final ValueChanged<Offset> onDrag;
  final VoidCallback? onTap;
  final bool collapsed;
  const _DragHandle({required this.onDrag, this.onTap, this.collapsed = false});

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onPanUpdate: (d) => onDrag(d.delta),
      onTap: onTap,
      child: Container(
        height: collapsed ? 22 : 18,
        alignment: Alignment.center,
        child: Container(
          width: 28,
          height: 3,
          decoration: BoxDecoration(
            color: collapsed
                ? Colors.white.withValues(alpha: 0.55)
                : Colors.white.withValues(alpha: 0.35),
            borderRadius: BorderRadius.circular(2),
          ),
        ),
      ),
    );
  }
}

/// 玻璃风格推流开关行: 半透明胶囊 + 图标 + 标签 + 状态点 (绿亮 / 灰暗).
/// 与 _SwitchTile 区分: 此处主题为深色透明面板, 不复用 Material primary 色.
class _GlassStreamRow extends StatelessWidget {
  final IconData icon;
  final String label;
  final bool value;
  final ValueChanged<bool> onChanged;
  const _GlassStreamRow({
    required this.icon,
    required this.label,
    required this.value,
    required this.onChanged,
  });

  @override
  Widget build(BuildContext context) {
    final accent = value ? const Color(0xFFFFCC00) : Colors.white54;
    return Material(
      color: Colors.transparent,
      child: InkWell(
        borderRadius: BorderRadius.circular(8),
        onTap: () => onChanged(!value),
        child: Container(
          padding: const EdgeInsets.fromLTRB(8, 6, 8, 6),
          decoration: BoxDecoration(
            color: value
                ? Colors.white.withValues(alpha: 0.10)
                : Colors.white.withValues(alpha: 0.04),
            borderRadius: BorderRadius.circular(8),
            border: Border.all(
              color: value
                  ? Colors.white.withValues(alpha: 0.22)
                  : Colors.white.withValues(alpha: 0.08),
              width: 1,
            ),
          ),
          child: Row(
            children: [
              Icon(icon, size: 14, color: accent),
              const SizedBox(width: 5),
              Expanded(
                child: Text(
                  label,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    color: value ? Colors.white : Colors.white70,
                    fontSize: 11,
                    fontWeight: value ? FontWeight.w700 : FontWeight.w500,
                  ),
                ),
              ),
              Container(
                width: 7,
                height: 7,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: value ? const Color(0xFF66BB6A) : Colors.white24,
                  boxShadow: value
                      ? [
                          BoxShadow(
                            color: const Color(
                              0xFF66BB6A,
                            ).withValues(alpha: 0.55),
                            blurRadius: 6,
                          ),
                        ]
                      : null,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

List<FlSpot> _temperatureSpots(
  List<TemperatureSample> samples,
  double? Function(TemperatureSample sample) valueOf,
) {
  return [
    for (var i = 0; i < samples.length; i++)
      if (valueOf(samples[i]) case final double value)
        FlSpot(i.toDouble(), value),
  ];
}

LineChartBarData _temperatureLine(
  List<FlSpot> spots,
  Color color, {
  double width = 2,
}) {
  return LineChartBarData(
    spots: spots,
    color: color,
    barWidth: width,
    isCurved: true,
    dotData: const FlDotData(show: false),
  );
}

Future<void> _confirmClearTemperatureRecords(BuildContext context) async {
  final recorder = TemperatureRecorder.instance;
  final count = recorder.recordCount;
  if (count == 0) return;
  final nextRecordLabel = recorder.recordingPaused ? '恢复记录时' : '下一帧';
  final confirmed = await showDialog<bool>(
    context: context,
    builder: (dialogContext) => AlertDialog(
      title: const Text('开始新的测温记录？'),
      content: Text('当前 $count 条数据会保存到“历史”栏目，实时趋势随后清空并在$nextRecordLabel开始新会话。'),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(dialogContext).pop(false),
          child: const Text('取消'),
        ),
        FilledButton(
          onPressed: () => Navigator.of(dialogContext).pop(true),
          child: const Text('保存并新建'),
        ),
      ],
    ),
  );
  if (confirmed != true || !context.mounted) return;
  await TemperatureHistoryStore.instance.finishActiveSession();
  if (!context.mounted) return;
  recorder.clearRecords();
  BananaToast.show(
    context,
    '当前会话已保存，将在$nextRecordLabel开始新记录',
    icon: Icons.save_rounded,
  );
}

void _toggleTemperatureRecording(BuildContext context) {
  final recorder = TemperatureRecorder.instance;
  recorder.toggleRecordingPaused();
  BananaToast.show(
    context,
    recorder.recordingPaused ? '温度趋势记录已暂停，热成像画面继续显示' : '温度趋势记录已恢复，将继续当前会话',
    icon: recorder.recordingPaused
        ? Icons.pause_circle_outline_rounded
        : Icons.play_circle_outline_rounded,
  );
}

Future<void> _showTemperatureRecordSettings(BuildContext context) async {
  const options = <(int, String, String)>[
    (200, '5 次/秒', '高频，适合快速变化；数据量最大'),
    (500, '2 次/秒', '较高频率，兼顾细节与数据量'),
    (1000, '1 次/秒', '推荐，适合常规持续监测'),
    (2000, '每 2 秒一次', '适合较长时间记录'),
    (5000, '每 5 秒一次', '适合慢变化和长时间监测'),
    (10000, '每 10 秒一次', '最低数据量，适合超长时间记录'),
  ];
  final current = TemperatureRecorder.instance.sampleInterval.inMilliseconds;
  final selected = await showDialog<int>(
    context: context,
    builder: (dialogContext) => AlertDialog(
      title: const Row(
        children: [
          Icon(Icons.timer_outlined, size: 22),
          SizedBox(width: 10),
          Text('温度记录频率'),
        ],
      ),
      content: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 460),
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              for (final option in options)
                ListTile(
                  leading: Icon(
                    option.$1 == current
                        ? Icons.radio_button_checked_rounded
                        : Icons.radio_button_unchecked_rounded,
                    color: option.$1 == current
                        ? Theme.of(dialogContext).colorScheme.primary
                        : null,
                  ),
                  title: Text(option.$2),
                  subtitle: Text(option.$3),
                  selected: option.$1 == current,
                  onTap: () => Navigator.of(dialogContext).pop(option.$1),
                ),
              const SizedBox(height: 4),
              const Text(
                '修改后从下一帧立即生效，已有历史数据不会改变。',
                style: TextStyle(fontSize: 12),
              ),
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(dialogContext).pop(),
          child: const Text('取消'),
        ),
      ],
    ),
  );
  if (selected == null || selected == current || !context.mounted) return;
  await setTemperatureRecordInterval(selected);
  if (!context.mounted) return;
  BananaToast.show(
    context,
    '记录频率已改为 ${TemperatureRecorder.instance.sampleIntervalLabel}',
    icon: Icons.timer_outlined,
  );
}

/// 左侧透明浮窗: 当前最高/最低/平均温 + 趋势曲线.
class _FullscreenLeftPanel extends StatelessWidget {
  final ValueChanged<Offset>? onDrag;
  final bool collapsed;
  final VoidCallback? onToggleCollapsed;
  const _FullscreenLeftPanel({
    this.onDrag,
    this.collapsed = false,
    this.onToggleCollapsed,
  });

  @override
  Widget build(BuildContext context) {
    if (collapsed) {
      return _GlassPanel(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 2),
        child: _DragHandle(
          onDrag: onDrag ?? (_) {},
          onTap: onToggleCollapsed,
          collapsed: true,
        ),
      );
    }
    final app = context.watch<AppState>();
    final singlePointMode = _ThermalMarkersStore.instance.cursorMode;
    final records = TemperatureRecorder.instance.recentRecords();
    final selectedLabel = singlePointMode ? '单点' : '多点均值';
    final selectedSpots = _temperatureSpots(
      records,
      (sample) =>
          singlePointMode ? sample.singleTemperature : sample.multiPointAverage,
    );

    return _GlassPanel(
      padding: const EdgeInsets.fromLTRB(10, 4, 10, 10),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (onDrag != null)
            _DragHandle(onDrag: onDrag!, onTap: onToggleCollapsed),
          _GlassKpi(
            label: '最高',
            value: app.tMax,
            color: const Color(0xFFFF5252),
            icon: Icons.local_fire_department_rounded,
          ),
          const SizedBox(height: 6),
          _GlassKpi(
            label: '最低',
            value: app.tMin,
            color: const Color(0xFF42A5F5),
            icon: Icons.ac_unit_rounded,
          ),
          const SizedBox(height: 6),
          _GlassKpi(
            label: '平均',
            value: app.tAvg,
            color: const Color(0xFF66BB6A),
            icon: Icons.analytics_rounded,
          ),
          const SizedBox(height: 10),
          Row(
            children: [
              const Icon(
                Icons.show_chart_rounded,
                size: 14,
                color: Colors.white70,
              ),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  selectedSpots.isEmpty ? '温度趋势' : '温度趋势 · $selectedLabel',
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    color: Colors.white,
                    fontSize: 12,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
              AnimatedBuilder(
                animation: TemperatureRecorder.instance,
                builder: (context, _) {
                  final paused = TemperatureRecorder.instance.recordingPaused;
                  return IconButton(
                    tooltip: paused ? '恢复温度记录' : '暂停温度记录',
                    visualDensity: VisualDensity.compact,
                    padding: EdgeInsets.zero,
                    constraints: const BoxConstraints.tightFor(
                      width: 26,
                      height: 26,
                    ),
                    onPressed: () => _toggleTemperatureRecording(context),
                    icon: Icon(
                      paused ? Icons.play_arrow_rounded : Icons.pause_rounded,
                      size: 17,
                      color: paused ? Colors.amberAccent : Colors.white70,
                    ),
                  );
                },
              ),
              IconButton(
                tooltip:
                    '记录频率：${TemperatureRecorder.instance.sampleIntervalLabel}',
                visualDensity: VisualDensity.compact,
                padding: EdgeInsets.zero,
                constraints: const BoxConstraints.tightFor(
                  width: 26,
                  height: 26,
                ),
                onPressed: () => _showTemperatureRecordSettings(context),
                icon: const Icon(
                  Icons.timer_outlined,
                  size: 16,
                  color: Colors.white70,
                ),
              ),
              IconButton(
                tooltip: '保存当前会话并新建',
                visualDensity: VisualDensity.compact,
                padding: EdgeInsets.zero,
                constraints: const BoxConstraints.tightFor(
                  width: 26,
                  height: 26,
                ),
                onPressed: records.isEmpty
                    ? null
                    : () => _confirmClearTemperatureRecords(context),
                icon: const Icon(
                  Icons.save_as_rounded,
                  size: 16,
                  color: Colors.white70,
                ),
              ),
              IconButton(
                tooltip: '导出温度记录',
                visualDensity: VisualDensity.compact,
                padding: EdgeInsets.zero,
                constraints: const BoxConstraints.tightFor(
                  width: 26,
                  height: 26,
                ),
                onPressed: records.isEmpty
                    ? null
                    : () => showTemperatureExportDialog(
                        context,
                        singlePointMode: singlePointMode,
                        initialDirectory: appPhotoDownloadDir.value,
                      ),
                icon: const Icon(
                  Icons.download_rounded,
                  size: 16,
                  color: Colors.white70,
                ),
              ),
            ],
          ),
          const SizedBox(height: 4),
          Expanded(
            child: records.isEmpty
                ? const Center(
                    child: Text(
                      '暂无数据',
                      style: TextStyle(color: Colors.white54, fontSize: 11),
                    ),
                  )
                : LineChart(
                    LineChartData(
                      lineTouchData: const LineTouchData(enabled: false),
                      gridData: FlGridData(
                        show: true,
                        drawVerticalLine: false,
                        getDrawingHorizontalLine: (_) => FlLine(
                          color: Colors.white.withValues(alpha: 0.08),
                          strokeWidth: 1,
                        ),
                      ),
                      borderData: FlBorderData(show: false),
                      titlesData: const FlTitlesData(show: false),
                      lineBarsData: [
                        _temperatureLine(
                          _temperatureSpots(
                            records,
                            (sample) => sample.maximum,
                          ),
                          const Color(0xFFFF5252),
                          width: 1.6,
                        ),
                        _temperatureLine(
                          _temperatureSpots(
                            records,
                            (sample) => sample.minimum,
                          ),
                          const Color(0xFF42A5F5),
                          width: 1.6,
                        ),
                        _temperatureLine(
                          _temperatureSpots(
                            records,
                            (sample) => sample.average,
                          ),
                          const Color(0xFF66BB6A),
                          width: 1.6,
                        ),
                        if (selectedSpots.isNotEmpty)
                          _temperatureLine(
                            selectedSpots,
                            const Color(0xFFAB47BC),
                            width: 2,
                          ),
                      ],
                    ),
                  ),
          ),
        ],
      ),
    );
  }
}

class _GlassKpi extends StatelessWidget {
  final String label;
  final double value;
  final Color color;
  final IconData icon;
  const _GlassKpi({
    required this.label,
    required this.value,
    required this.color,
    required this.icon,
  });
  @override
  Widget build(BuildContext context) {
    return Row(
      children: [
        Container(
          width: 28,
          height: 28,
          decoration: BoxDecoration(
            color: color.withValues(alpha: 0.22),
            borderRadius: BorderRadius.circular(8),
          ),
          child: Icon(icon, color: color, size: 16),
        ),
        const SizedBox(width: 8),
        Text(
          label,
          style: const TextStyle(color: Colors.white70, fontSize: 11),
        ),
        const Spacer(),
        Text(
          '${value.toStringAsFixed(1)} °C',
          style: TextStyle(
            color: Colors.white,
            fontSize: 15,
            fontWeight: FontWeight.w800,
            fontFamily: currentAppFontFamily,
          ),
        ),
      ],
    );
  }
}

/// 右侧透明浮窗: 推流开关 + 融合参数. 复用现有 `_FusionModeDropdown` / `_FusionSliders`
/// 的逻辑, 但用浅色文字风格适配深色背景.
class _FullscreenRightPanel extends StatelessWidget {
  final ValueChanged<Offset>? onDrag;
  final bool collapsed;
  final bool showVisibleLight;
  final VoidCallback? onToggleCollapsed;
  const _FullscreenRightPanel({
    this.onDrag,
    this.collapsed = false,
    this.showVisibleLight = true,
    this.onToggleCollapsed,
  });

  @override
  Widget build(BuildContext context) {
    if (collapsed) {
      return _GlassPanel(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 2),
        child: _DragHandle(
          onDrag: onDrag ?? (_) {},
          onTap: onToggleCollapsed,
          collapsed: true,
        ),
      );
    }
    final app = context.watch<AppState>();
    final fp = app.renderParams.fusion;

    void setFusion(FusionParams Function(FusionParams p) update) {
      app.updateRenderParams(app.renderParams.copyWith(fusion: update(fp)));
    }

    return _GlassPanel(
      padding: const EdgeInsets.fromLTRB(10, 4, 10, 10),
      child: SingleChildScrollView(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (onDrag != null)
              _DragHandle(onDrag: onDrag!, onTap: onToggleCollapsed),
            Row(
              children: const [
                Icon(Icons.stream_rounded, size: 14, color: Colors.white70),
                SizedBox(width: 6),
                Text(
                  '推流',
                  style: TextStyle(
                    color: Colors.white,
                    fontSize: 12,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 6),
            Row(
              children: [
                Expanded(
                  child: _GlassStreamRow(
                    icon: Icons.local_fire_department_rounded,
                    label: '热成像',
                    value: app.thermalStreamEnabled,
                    onChanged: (v) => app.setThermalStream(v),
                  ),
                ),
                if (showVisibleLight) ...[
                  const SizedBox(width: 4),
                  Expanded(
                    child: _GlassStreamRow(
                      icon: Icons.photo_camera_outlined,
                      label: '可见光',
                      value: app.visibleStreamEnabled,
                      onChanged: (v) => app.setVisibleStream(v),
                    ),
                  ),
                ],
              ],
            ),
            if (showVisibleLight) ...[
              const SizedBox(height: 10),
              Container(height: 1, color: Colors.white.withValues(alpha: 0.08)),
              const SizedBox(height: 8),
              Row(
                children: const [
                  Icon(Icons.tune_rounded, size: 14, color: Colors.white70),
                  SizedBox(width: 6),
                  Text(
                    '融合参数',
                    style: TextStyle(
                      color: Colors.white,
                      fontSize: 12,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              _GlassModeChips(
                value: fp.mode,
                onChanged: (m) => setFusion(
                  (p) => FusionParams(
                    mode: m,
                    gamma: p.gamma,
                    alpha: p.alpha,
                    edgeStrength: p.edgeStrength,
                    edgeThresh: p.edgeThresh,
                    edgeWidth: p.edgeWidth,
                    edgeColor: p.edgeColor,
                  ),
                ),
              ),
              const SizedBox(height: 6),
              if (fp.mode == FusionMode.blend) ...[
                _GlassSlider(
                  label: 'Alpha',
                  value: fp.alpha,
                  onChanged: (v) => setFusion(
                    (p) => FusionParams(
                      mode: p.mode,
                      alpha: v,
                      gamma: p.gamma,
                      edgeStrength: p.edgeStrength,
                      edgeThresh: p.edgeThresh,
                      edgeWidth: p.edgeWidth,
                      edgeColor: p.edgeColor,
                    ),
                  ),
                ),
                _GlassSlider(
                  label: 'Gamma',
                  value: fp.gamma,
                  min: 0.2,
                  max: 3.0,
                  onChanged: (v) => setFusion(
                    (p) => FusionParams(
                      mode: p.mode,
                      alpha: p.alpha,
                      gamma: v,
                      edgeStrength: p.edgeStrength,
                      edgeThresh: p.edgeThresh,
                      edgeWidth: p.edgeWidth,
                      edgeColor: p.edgeColor,
                    ),
                  ),
                ),
              ] else if (fp.mode == FusionMode.edge) ...[
                _GlassSlider(
                  label: '强度',
                  value: fp.edgeStrength,
                  onChanged: (v) => setFusion(
                    (p) => FusionParams(
                      mode: p.mode,
                      alpha: p.alpha,
                      gamma: p.gamma,
                      edgeStrength: v,
                      edgeThresh: p.edgeThresh,
                      edgeWidth: p.edgeWidth,
                      edgeColor: p.edgeColor,
                    ),
                  ),
                ),
                _GlassSlider(
                  label: '阈值',
                  value: fp.edgeThresh,
                  max: 0.5,
                  onChanged: (v) => setFusion(
                    (p) => FusionParams(
                      mode: p.mode,
                      alpha: p.alpha,
                      gamma: p.gamma,
                      edgeStrength: p.edgeStrength,
                      edgeThresh: v,
                      edgeWidth: p.edgeWidth,
                      edgeColor: p.edgeColor,
                    ),
                  ),
                ),
                _GlassSlider(
                  label: '粗细',
                  value: fp.edgeWidth.clamp(1.0, 6.0),
                  min: 1,
                  max: 6,
                  divisions: 20,
                  valueLabel: '${fp.edgeWidth.toStringAsFixed(1)}px',
                  onChanged: (v) => setFusion(
                    (p) => FusionParams(
                      mode: p.mode,
                      alpha: p.alpha,
                      gamma: p.gamma,
                      edgeStrength: p.edgeStrength,
                      edgeThresh: p.edgeThresh,
                      edgeWidth: v,
                      edgeColor: p.edgeColor,
                    ),
                  ),
                ),
              ],
            ],
          ],
        ),
      ),
    );
  }
}

class _GlassModeChips extends StatelessWidget {
  final FusionMode value;
  final ValueChanged<FusionMode> onChanged;
  const _GlassModeChips({required this.value, required this.onChanged});

  @override
  Widget build(BuildContext context) {
    Widget chip(FusionMode m, String text) {
      final selected = value == m;
      return Expanded(
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 2),
          child: Material(
            color: selected
                ? Colors.white.withValues(alpha: 0.18)
                : Colors.white.withValues(alpha: 0.06),
            borderRadius: BorderRadius.circular(8),
            child: InkWell(
              borderRadius: BorderRadius.circular(8),
              onTap: () => onChanged(m),
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 6),
                child: Center(
                  child: Text(
                    text,
                    style: TextStyle(
                      color: selected ? Colors.white : Colors.white70,
                      fontSize: 11,
                      fontWeight: selected ? FontWeight.w800 : FontWeight.w500,
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      );
    }

    return Row(
      children: [
        chip(FusionMode.off, '关闭'),
        chip(FusionMode.blend, '混合'),
        chip(FusionMode.edge, '边缘'),
      ],
    );
  }
}

class _GlassSlider extends StatelessWidget {
  final String label;
  final double value;
  final double min;
  final double max;
  final int? divisions;
  final String? valueLabel;
  final ValueChanged<double> onChanged;
  const _GlassSlider({
    required this.label,
    required this.value,
    this.min = 0,
    this.max = 1,
    this.divisions,
    this.valueLabel,
    required this.onChanged,
  });
  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 0),
      child: Row(
        children: [
          SizedBox(
            width: 38,
            child: Text(
              label,
              style: const TextStyle(color: Colors.white70, fontSize: 11),
            ),
          ),
          Expanded(
            child: SliderTheme(
              data: SliderTheme.of(context).copyWith(
                trackHeight: 2,
                overlayShape: const RoundSliderOverlayShape(overlayRadius: 12),
                thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 6),
              ),
              child: Slider(
                value: value,
                min: min,
                max: max,
                divisions: divisions,
                onChanged: onChanged,
              ),
            ),
          ),
          SizedBox(
            width: 40,
            child: Text(
              valueLabel ?? value.toStringAsFixed(2),
              style: const TextStyle(
                color: Colors.white,
                fontFamily: 'monospace',
                fontSize: 11,
              ),
              textAlign: TextAlign.right,
            ),
          ),
        ],
      ),
    );
  }
}

class _ThermalStreamSwitch extends StatelessWidget {
  const _ThermalStreamSwitch();
  @override
  Widget build(BuildContext context) {
    final app = context.watch<AppState>();
    final enabled = app.status == ConnectionStatus.connected;
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(
          '热成像',
          style: TextStyle(
            fontSize: 12,
            color: Theme.of(context).colorScheme.onSurfaceVariant,
          ),
        ),
        const SizedBox(width: 6),
        Transform.scale(
          scale: 0.85,
          child: Switch(
            value: app.thermalStreamEnabled,
            onChanged: enabled ? app.setThermalStream : null,
          ),
        ),
      ],
    );
  }
}

class _RealtimeAiSwitch extends StatefulWidget {
  const _RealtimeAiSwitch();

  @override
  State<_RealtimeAiSwitch> createState() => _RealtimeAiSwitchState();
}

class _RealtimeAiSwitchState extends State<_RealtimeAiSwitch> {
  Future<PhotoAiCudaCapability>? _cuda;
  late bool _modelAvailable;

  @override
  void initState() {
    super.initState();
    _modelAvailable = PhotoAiRuntime.available(PhotoAiModel.platformDefault);
    if (Platform.isWindows) _cuda = PhotoAiRuntime.shared.checkCuda();
    PhotoAiRuntime.revision.addListener(_refreshRuntime);
  }

  void _refreshRuntime() {
    if (!mounted) return;
    setState(() {
      _modelAvailable = PhotoAiRuntime.available(PhotoAiModel.platformDefault);
      if (Platform.isWindows) _cuda = PhotoAiRuntime.shared.checkCuda();
    });
  }

  @override
  void dispose() {
    PhotoAiRuntime.revision.removeListener(_refreshRuntime);
    super.dispose();
  }

  Widget _info(double width, String text) => SizedBox(
    width: width,
    height: 24,
    child: Align(
      alignment: Alignment.centerLeft,
      child: Tooltip(
        message: text,
        child: Text(
          text,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: const TextStyle(
            fontSize: 11,
            fontFeatures: [FontFeature.tabularFigures()],
          ),
        ),
      ),
    ),
  );

  @override
  Widget build(BuildContext context) {
    final app = context.watch<AppState>();
    final enhanced = app.realtimeAi.enhancedFrame;
    final timings = app.realtimeAi.lastCompletedProgress;
    final connected = app.status == ConnectionStatus.connected;
    final interpolation = Tooltip(
      message: '在相邻热像之间生成一帧，仅用于实时显示',
      child: FilterChip(
        label: const Text('补帧 2×'),
        visualDensity: VisualDensity.compact,
        selected: app.interpolateLive,
        onSelected: app.setInterpolateLive,
      ),
    );
    if (Platform.isAndroid) {
      final details = [
        if (enhanced != null) '${enhanced.width}×${enhanced.height}',
        if (timings != null)
          timings.fallback == null ? timings.backendLabel : 'CPU（回退）',
        if (app.realtimeAi.outputFps != null)
          '${app.realtimeAi.outputFps!.toStringAsFixed(1)} FPS',
        if (app.realtimeAi.elapsedMs != null) '${app.realtimeAi.elapsedMs} ms',
      ].join(' · ');
      return Wrap(
        spacing: 6,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          const Text('AI 3×'),
          Switch(
            value: app.realtimeAiEnabled,
            onChanged: _modelAvailable && connected
                ? app.setRealtimeAiEnabled
                : null,
          ),
          if (app.realtimeAiEnabled)
            Text(
              app.realtimeAi.error ?? details,
              style: Theme.of(context).textTheme.labelSmall,
            ),
          interpolation,
        ],
      );
    }
    return Tooltip(
      message: _modelAvailable
          ? '${PhotoAiModel.platformDefault.label} 实时 3× 超分；温度测量仍使用原始帧'
                '${timings == null ? "" : "\n上帧预处理 ${timings.prepareMs} ms · 推理 ${timings.modelInferenceMs} ms · 着色 ${timings.colorMs} ms"}'
                '${timings?.fallback == null ? "" : "\nCPU 回退原因：${timings!.fallback}"}'
          : Platform.isAndroid
          ? '移动超分仅支持 64 位 ARM 设备'
          : '需要独立安装 Thermal-PFT AI 运行包，点击“安装 AI 运行包”即可检查并下载。',
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Wrap(
            spacing: 12,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    Platform.isAndroid
                        ? 'AI 实时超分 · 轻量 3×'
                        : 'AI 实时超分 · PFT TV 3×',
                    style: const TextStyle(fontSize: 12),
                  ),
                  Transform.scale(
                    scale: 0.85,
                    child: Switch(
                      value: app.realtimeAiEnabled,
                      onChanged: _modelAvailable && connected
                          ? app.setRealtimeAiEnabled
                          : null,
                    ),
                  ),
                ],
              ),
              if (!_modelAvailable) const AiRuntimeInstallButton(),
              interpolation,
              if (Platform.isWindows)
                FutureBuilder<PhotoAiCudaCapability>(
                  future: _cuda,
                  builder: (context, snapshot) {
                    final capability = snapshot.data;
                    final ready = capability?.available == true;
                    final dark =
                        Theme.of(context).brightness == Brightness.dark;
                    final gold = dark
                        ? const Color(0xFFE4C474)
                        : const Color(0xFF876316);
                    return Tooltip(
                      message: capability == null
                          ? '正在检测 CUDA 加速能力'
                          : !ready
                          ? capability.detail
                          : !connected
                          ? 'CUDA 已就绪，请连接设备'
                          : '${capability.detail}\n开启 PFT TV 3×；普通插值 2× 双三次\n双边滤波：空间 0.79 / 亮度 0.50\n温度卡尔曼开启，像素卡尔曼关闭',
                      child: OutlinedButton.icon(
                        onPressed: ready && connected
                            ? app.applyRealtimeAiPreset
                            : null,
                        icon: const Icon(Icons.auto_awesome_outlined, size: 16),
                        label: const Text('AI 预设'),
                        style: OutlinedButton.styleFrom(
                          foregroundColor: gold,
                          backgroundColor: ready
                              ? gold.withValues(alpha: 0.08)
                              : null,
                          side: BorderSide(
                            color: ready
                                ? gold.withValues(alpha: 0.5)
                                : Theme.of(context).disabledColor,
                          ),
                          padding: const EdgeInsets.symmetric(
                            horizontal: 12,
                            vertical: 8,
                          ),
                          textStyle: const TextStyle(fontSize: 12),
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(8),
                          ),
                        ),
                      ),
                    );
                  },
                ),
            ],
          ),
          if (app.realtimeAiEnabled)
            Wrap(
              spacing: 12,
              children: [
                _info(
                  112,
                  enhanced == null
                      ? 'AI 分辨率 —'
                      : 'AI ${enhanced.width}×${enhanced.height}',
                ),
                _info(
                  92,
                  '${app.realtimeAi.outputFps?.toStringAsFixed(1) ?? "—"} AI FPS',
                ),
                _info(104, '上帧 ${app.realtimeAi.elapsedMs ?? "—"} ms'),
                if (timings != null)
                  _info(
                    124,
                    timings.fallback == null
                        ? 'AI ${timings.backendLabel}'
                        : 'GPU 不可用 · CPU',
                  ),
                if (app.realtimeAi.error != null)
                  _info(180, app.realtimeAi.error!),
              ],
            ),
        ],
      ),
    );
  }
}

class _VisibleStreamSwitch extends StatelessWidget {
  const _VisibleStreamSwitch();
  @override
  Widget build(BuildContext context) {
    final app = context.watch<AppState>();
    final enabled =
        app.status == ConnectionStatus.connected && app.supportsVisibleLight;
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(
          '可见光',
          style: TextStyle(
            fontSize: 12,
            color: Theme.of(context).colorScheme.onSurfaceVariant,
          ),
        ),
        const SizedBox(width: 6),
        Transform.scale(
          scale: 0.85,
          child: Switch(
            value: app.visibleStreamEnabled,
            onChanged: enabled ? app.setVisibleStream : null,
          ),
        ),
      ],
    );
  }
}

class _ChartCard extends StatelessWidget {
  const _ChartCard();

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: Listenable.merge([
        _ThermalMarkersStore.instance,
        TemperatureRecorder.instance,
      ]),
      builder: (context, _) => _buildCard(context),
    );
  }

  Widget _buildCard(BuildContext context) {
    // AppState 每次收到热帧都会通知，从而刷新记录器刚追加的最新采样。
    context.watch<AppState>();
    final scheme = Theme.of(context).colorScheme;
    final singlePointMode = _ThermalMarkersStore.instance.cursorMode;
    final recorder = TemperatureRecorder.instance;
    final records = recorder.recentRecords();
    final selectedLabel = singlePointMode ? '单点' : '多点均值';
    final selectedSpots = _temperatureSpots(
      records,
      (sample) =>
          singlePointMode ? sample.singleTemperature : sample.multiPointAverage,
    );
    final labels = <String>['最高', '最低', '平均'];
    final bars = <LineChartBarData>[
      _temperatureLine(
        _temperatureSpots(records, (sample) => sample.maximum),
        const Color(0xFFFF5252),
      ),
      _temperatureLine(
        _temperatureSpots(records, (sample) => sample.minimum),
        const Color(0xFF42A5F5),
      ),
      _temperatureLine(
        _temperatureSpots(records, (sample) => sample.average),
        const Color(0xFF66BB6A),
      ),
      if (selectedSpots.isNotEmpty) ...[
        _temperatureLine(selectedSpots, const Color(0xFFAB47BC), width: 2.4),
      ],
    ];
    if (selectedSpots.isNotEmpty) labels.add(selectedLabel);

    return Card(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 8, 10, 10),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                const Icon(Icons.show_chart_rounded, size: 18),
                const SizedBox(width: 8),
                const Text(
                  '温度趋势',
                  style: TextStyle(fontWeight: FontWeight.w700, fontSize: 14),
                ),
                const Spacer(),
                Text(
                  recorder.recordingPaused
                      ? '已暂停 · ${recorder.recordCount} 条'
                      : '${recorder.recordCount} 条',
                  style: TextStyle(
                    color: recorder.recordingPaused
                        ? scheme.primary
                        : scheme.onSurfaceVariant,
                    fontSize: 11,
                  ),
                ),
                IconButton(
                  tooltip: recorder.recordingPaused ? '恢复温度记录' : '暂停温度记录',
                  visualDensity: VisualDensity.compact,
                  constraints: const BoxConstraints.tightFor(
                    width: 36,
                    height: 36,
                  ),
                  onPressed: () => _toggleTemperatureRecording(context),
                  icon: Icon(
                    recorder.recordingPaused
                        ? Icons.play_arrow_rounded
                        : Icons.pause_rounded,
                    size: 20,
                    color: recorder.recordingPaused ? scheme.primary : null,
                  ),
                ),
                IconButton(
                  tooltip: '记录频率：${recorder.sampleIntervalLabel}',
                  visualDensity: VisualDensity.compact,
                  constraints: const BoxConstraints.tightFor(
                    width: 36,
                    height: 36,
                  ),
                  onPressed: () => _showTemperatureRecordSettings(context),
                  icon: const Icon(Icons.timer_outlined, size: 19),
                ),
                IconButton(
                  tooltip: '保存当前会话并新建',
                  visualDensity: VisualDensity.compact,
                  constraints: const BoxConstraints.tightFor(
                    width: 36,
                    height: 36,
                  ),
                  onPressed: records.isEmpty
                      ? null
                      : () => _confirmClearTemperatureRecords(context),
                  icon: const Icon(Icons.save_as_rounded, size: 19),
                ),
                IconButton(
                  tooltip: '导出温度记录',
                  visualDensity: VisualDensity.compact,
                  constraints: const BoxConstraints.tightFor(
                    width: 36,
                    height: 36,
                  ),
                  onPressed: records.isEmpty
                      ? null
                      : () => showTemperatureExportDialog(
                          context,
                          singlePointMode: singlePointMode,
                          initialDirectory: appPhotoDownloadDir.value,
                        ),
                  icon: const Icon(Icons.download_rounded, size: 19),
                ),
              ],
            ),
            SizedBox(
              height: 18,
              child: SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                child: Row(
                  children: [
                    const _LegendDot(color: Color(0xFFFF5252), label: '最高'),
                    const SizedBox(width: 10),
                    const _LegendDot(color: Color(0xFF42A5F5), label: '最低'),
                    const SizedBox(width: 10),
                    const _LegendDot(color: Color(0xFF66BB6A), label: '平均'),
                    if (selectedSpots.isNotEmpty) ...[
                      const SizedBox(width: 10),
                      _LegendDot(
                        color: const Color(0xFFAB47BC),
                        label: selectedLabel,
                      ),
                    ],
                  ],
                ),
              ),
            ),
            const SizedBox(height: 2),
            Expanded(
              child: records.isEmpty
                  ? Center(
                      child: Text(
                        '暂无数据',
                        style: TextStyle(
                          color: scheme.onSurfaceVariant.withValues(alpha: 0.6),
                          fontSize: 12,
                        ),
                      ),
                    )
                  : LineChart(
                      LineChartData(
                        lineTouchData: LineTouchData(
                          touchTooltipData: LineTouchTooltipData(
                            getTooltipColor: (_) => scheme
                                .surfaceContainerHighest
                                .withValues(alpha: 0.92),
                            tooltipRoundedRadius: 8,
                            tooltipPadding: const EdgeInsets.symmetric(
                              horizontal: 10,
                              vertical: 6,
                            ),
                            getTooltipItems: (touchedSpots) {
                              return [
                                for (final spot in touchedSpots)
                                  LineTooltipItem(
                                    '${labels[spot.barIndex.clamp(0, labels.length - 1)]} '
                                    '${spot.y.toStringAsFixed(2)} °C',
                                    TextStyle(
                                      color: spot.bar.color ?? scheme.onSurface,
                                      fontSize: 11,
                                      fontWeight: FontWeight.w600,
                                      fontFamily: currentAppFontFamily,
                                    ),
                                  ),
                              ];
                            },
                          ),
                        ),
                        gridData: FlGridData(
                          show: true,
                          drawVerticalLine: false,
                          getDrawingHorizontalLine: (_) => FlLine(
                            color: scheme.outlineVariant.withValues(
                              alpha: 0.15,
                            ),
                            strokeWidth: 1,
                          ),
                        ),
                        borderData: FlBorderData(show: false),
                        titlesData: const FlTitlesData(show: false),
                        lineBarsData: bars,
                      ),
                    ),
            ),
          ],
        ),
      ),
    );
  }
}

class _LegendDot extends StatelessWidget {
  final Color color;
  final String label;
  const _LegendDot({required this.color, required this.label});

  @override
  Widget build(BuildContext context) {
    return Row(
      children: [
        Container(
          width: 8,
          height: 8,
          decoration: BoxDecoration(
            color: color,
            borderRadius: BorderRadius.circular(2),
          ),
        ),
        const SizedBox(width: 4),
        Text(label, style: const TextStyle(fontSize: 11)),
      ],
    );
  }
}

// =========================================================================
// 右侧栏: 可见光 + 控制面板
// =========================================================================

class _RightAside extends StatelessWidget {
  const _RightAside();

  @override
  Widget build(BuildContext context) {
    // 右侧栏: 温度 KPI / 温度趋势 / 控制面板 (可滚动)
    // 推流开关与可见光浮窗按钮已移至主画面卡标题栏.
    return SingleChildScrollView(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: const [
          _KpiRow(),
          SizedBox(height: 12),
          SizedBox(height: 140, child: _ChartCard()),
          SizedBox(height: 12),
          _ControlsCard(),
        ],
      ),
    );
  }
}

class _VisibleCard extends StatelessWidget {
  const _VisibleCard();

  @override
  Widget build(BuildContext context) {
    final app = context.watch<AppState>();
    if (!app.supportsVisibleLight) return const SizedBox.shrink();
    final scheme = Theme.of(context).colorScheme;

    Uint8List? rgb;
    int w = 0, h = 0;
    if (app.visibleRgb888 != null) {
      rgb = app.visibleRgb888;
      w = app.visibleWidth;
      h = app.visibleHeight;
    }
    final enabled = app.status == ConnectionStatus.connected;

    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                const Icon(Icons.photo_camera_rounded, size: 18),
                const SizedBox(width: 8),
                const Text(
                  '可见光',
                  style: TextStyle(fontWeight: FontWeight.w700, fontSize: 15),
                ),
                const Spacer(),
                Text(
                  '推流',
                  style: TextStyle(
                    fontSize: 12,
                    color: scheme.onSurfaceVariant,
                  ),
                ),
                const SizedBox(width: 6),
                Transform.scale(
                  scale: 0.85,
                  child: Switch(
                    value: app.visibleStreamEnabled,
                    onChanged: enabled ? app.setVisibleStream : null,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 12),
            Expanded(
              child: Container(
                decoration: BoxDecoration(
                  color: scheme.surface,
                  borderRadius: BorderRadius.circular(14),
                  border: Border.all(
                    color: scheme.outlineVariant.withValues(alpha: 0.15),
                  ),
                ),
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(14),
                  child: rgb == null
                      ? Center(
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(
                                Icons.camera_alt_outlined,
                                size: 40,
                                color: scheme.onSurfaceVariant.withValues(
                                  alpha: 0.4,
                                ),
                              ),
                              const SizedBox(height: 8),
                              Text(
                                '可见光待开启',
                                style: TextStyle(
                                  color: scheme.onSurfaceVariant,
                                  fontSize: 12,
                                ),
                              ),
                            ],
                          ),
                        )
                      : RgbImageView(
                          rgb: rgb,
                          width: w,
                          height: h,
                          fit: BoxFit.contain,
                          filterQuality: FilterQuality.medium,
                        ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _ControlsCard extends StatelessWidget {
  const _ControlsCard();

  @override
  Widget build(BuildContext context) {
    final showFusion = context.watch<AppState>().supportsVisibleLight;
    // 现代化布局: 常用项 (颜色 / 曲线 / 融合模式) 一行下拉直显;
    // 进阶项 (上采样, 滤波, 卡尔曼, 融合参数) 折叠收纳, 默认收起.
    return Card(
      clipBehavior: Clip.antiAlias,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: EdgeInsets.fromLTRB(16, 14, 16, 4),
            child: _QuickPanel(showFusion: showFusion),
          ),
          Divider(height: 1),
          _CollapseSection(
            icon: Icons.zoom_in_rounded,
            title: '上采样',
            child: Padding(
              padding: EdgeInsets.fromLTRB(16, 4, 16, 12),
              child: _UpsamplePicker(),
            ),
          ),
          _CollapseSection(
            icon: Icons.blur_on_rounded,
            title: '滤波',
            child: Padding(
              padding: EdgeInsets.fromLTRB(16, 4, 16, 12),
              child: _FilterSection(),
            ),
          ),
          if (showFusion)
            _CollapseSection(
              icon: Icons.tune_rounded,
              title: '融合参数',
              child: Padding(
                padding: const EdgeInsets.fromLTRB(16, 4, 16, 12),
                child: const _FusionSliders(),
              ),
            ),
          _CollapseSection(
            icon: Icons.visibility_outlined,
            title: '显示',
            child: Padding(
              padding: EdgeInsets.fromLTRB(16, 4, 16, 12),
              child: _DisplaySection(),
            ),
          ),
        ],
      ),
    );
  }
}

/// "显示" 折叠区: 控制温度追踪角标和悬浮温度色标。
class _DisplaySection extends StatelessWidget {
  const _DisplaySection();

  @override
  Widget build(BuildContext context) {
    final app = context.watch<AppState>();
    final p = app.renderParams;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Expanded(
              child: _SwitchTile(
                label: '最高温追踪',
                value: p.showHotSpot,
                onChanged: (v) =>
                    app.updateRenderParams(p.copyWith(showHotSpot: v)),
              ),
            ),
            const SizedBox(width: 6),
            Expanded(
              child: _SwitchTile(
                label: '最低温追踪',
                value: p.showColdSpot,
                onChanged: (v) =>
                    app.updateRenderParams(p.copyWith(showColdSpot: v)),
              ),
            ),
          ],
        ),
        const SizedBox(height: 6),
        Row(
          crossAxisAlignment: CrossAxisAlignment.end,
          children: [
            Expanded(
              child: _SwitchTile(
                label: '温度图例',
                value: p.showTemperatureLegend,
                onChanged: (v) => app.updateRenderParams(
                  p.copyWith(showTemperatureLegend: v),
                ),
              ),
            ),
            const SizedBox(width: 6),
            Expanded(
              child: IgnorePointer(
                ignoring: !p.showTemperatureLegend,
                child: Opacity(
                  opacity: p.showTemperatureLegend ? 1 : 0.45,
                  child: _LabeledDropdown<TemperatureLegendOrientation>(
                    label: '图例方向',
                    value: p.temperatureLegendOrientation,
                    items: const [
                      DropdownMenuItem(
                        value: TemperatureLegendOrientation.horizontal,
                        child: Text('横向'),
                      ),
                      DropdownMenuItem(
                        value: TemperatureLegendOrientation.vertical,
                        child: Text('纵向'),
                      ),
                    ],
                    onChanged: (v) => app.updateRenderParams(
                      p.copyWith(temperatureLegendOrientation: v),
                    ),
                  ),
                ),
              ),
            ),
            const SizedBox(width: 6),
            Expanded(
              child: IgnorePointer(
                ignoring: !p.showTemperatureLegend,
                child: Opacity(
                  opacity: p.showTemperatureLegend ? 1 : 0.45,
                  child: _LabeledDropdown<TemperatureLegendSide>(
                    label: '停靠位置',
                    value: p.temperatureLegendSide,
                    items: const [
                      DropdownMenuItem(
                        value: TemperatureLegendSide.left,
                        child: Text('左侧'),
                      ),
                      DropdownMenuItem(
                        value: TemperatureLegendSide.right,
                        child: Text('右侧'),
                      ),
                    ],
                    onChanged: (v) => app.updateRenderParams(
                      p.copyWith(temperatureLegendSide: v),
                    ),
                  ),
                ),
              ),
            ),
          ],
        ),
        const SizedBox(height: 6),
        IgnorePointer(
          ignoring: !p.showTemperatureLegend,
          child: Opacity(
            opacity: p.showTemperatureLegend ? 1 : 0.45,
            child: Row(
              children: [
                Expanded(
                  flex: 2,
                  child: _SliderRow(
                    label: '透明度',
                    value: p.temperatureLegendTransparency.toDouble(),
                    min: 0,
                    max: 100,
                    divisions: 100,
                    valueLabel: '${p.temperatureLegendTransparency}%',
                    onChanged: (v) => app.updateRenderParams(
                      p.copyWith(temperatureLegendTransparency: v.round()),
                    ),
                  ),
                ),
                const SizedBox(width: 6),
                Expanded(
                  child: _SwitchTile(
                    label: '数字与刻度',
                    value: p.showTemperatureLegendDetails,
                    onChanged: (v) => app.updateRenderParams(
                      p.copyWith(showTemperatureLegendDetails: v),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ],
    );
  }
}

/// 常驻面板: 颜色映射 / 映射曲线 / 融合模式 一行三下拉, 等宽自适应.
class _QuickPanel extends StatelessWidget {
  const _QuickPanel({required this.showFusion});

  final bool showFusion;

  @override
  Widget build(BuildContext context) {
    return Row(
      crossAxisAlignment: CrossAxisAlignment.center,
      children: [
        Expanded(child: _ColormapDropdown()),
        SizedBox(width: 8),
        Expanded(child: _CurveDropdown()),
        if (showFusion) ...[
          SizedBox(width: 8),
          Expanded(child: _FusionModeDropdown()),
        ],
      ],
    );
  }
}

class _CollapseSection extends StatelessWidget {
  final IconData icon;
  final String title;
  final Widget child;
  const _CollapseSection({
    required this.icon,
    required this.title,
    required this.child,
  });

  @override
  Widget build(BuildContext context) {
    return Theme(
      // 去掉 ExpansionTile 默认的上下分割线噪声
      data: Theme.of(context).copyWith(dividerColor: Colors.transparent),
      child: ExpansionTile(
        leading: Icon(icon, size: 18),
        title: Text(
          title,
          style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 13),
        ),
        tilePadding: const EdgeInsets.symmetric(horizontal: 16),
        childrenPadding: EdgeInsets.zero,
        children: [child],
      ),
    );
  }
}

class _UpsamplePicker extends StatelessWidget {
  const _UpsamplePicker();

  @override
  Widget build(BuildContext context) {
    final app = context.watch<AppState>();
    final p = app.renderParams;
    const scales = [1, 2, 4, 8, 16];
    return Row(
      children: [
        Expanded(
          child: _LabeledDropdown<int>(
            label: '倍率',
            value: p.upsampleScale,
            items: [
              for (final s in scales)
                DropdownMenuItem(value: s, child: Text('${s}x')),
            ],
            onChanged: (v) =>
                app.updateRenderParams(p.copyWith(upsampleScale: v)),
          ),
        ),
        const SizedBox(width: 10),
        Expanded(
          child: _LabeledDropdown<UpsampleMethod>(
            label: '方法',
            value: p.upsampleMethod,
            items: const [
              DropdownMenuItem(
                value: UpsampleMethod.nearest,
                child: Text('最近'),
              ),
              DropdownMenuItem(
                value: UpsampleMethod.bilinear,
                child: Text('双线性'),
              ),
              DropdownMenuItem(
                value: UpsampleMethod.bicubic,
                child: Text('双三次'),
              ),
            ],
            onChanged: (v) =>
                app.updateRenderParams(p.copyWith(upsampleMethod: v)),
          ),
        ),
      ],
    );
  }
}

/// 扭平风格下拉: 紧凑, 无边框, 圆角填充, 小 label 在上方.
/// 在 Row+Expanded 中能自适应列宽; isExpanded 使当前选项填满可用宽度.
class _LabeledDropdown<T> extends StatelessWidget {
  final String label;
  final T value;
  final List<DropdownMenuItem<T>> items;
  final ValueChanged<T> onChanged;
  const _LabeledDropdown({
    required this.label,
    required this.value,
    required this.items,
    required this.onChanged,
  });

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Container(
      decoration: BoxDecoration(
        color: scheme.surfaceContainerHigh,
        borderRadius: BorderRadius.circular(12),
      ),
      padding: const EdgeInsets.fromLTRB(12, 4, 8, 4),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            label,
            style: TextStyle(
              fontSize: 10,
              height: 1.0,
              color: scheme.onSurfaceVariant,
              letterSpacing: 0.3,
            ),
          ),
          DropdownButtonHideUnderline(
            child: DropdownButton<T>(
              value: value,
              isDense: true,
              isExpanded: true,
              // 弹出菜单圆角 + 限高滚动, 避免长列表占满屏幕.
              borderRadius: BorderRadius.circular(14),
              menuMaxHeight: 280,
              icon: Icon(
                Icons.expand_more_rounded,
                size: 18,
                color: scheme.onSurfaceVariant,
              ),
              style: TextStyle(
                fontSize: 13,
                fontWeight: FontWeight.w600,
                color: scheme.onSurface,
              ),
              items: items,
              onChanged: (v) {
                if (v != null) onChanged(v);
              },
            ),
          ),
        ],
      ),
    );
  }
}

/// 滤波合并区: 三个开关(双边 / 卡尔曼·温度 / 卡尔曼·像素) 同行;
/// 双边启用时 σ空间 + σ亮度 同行许.
class _FilterSection extends StatelessWidget {
  const _FilterSection();

  @override
  Widget build(BuildContext context) {
    final app = context.watch<AppState>();
    final p = app.renderParams;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Expanded(
              child: _SwitchTile(
                label: '双边滤波',
                value: p.bilateralEnabled,
                onChanged: (v) =>
                    app.updateRenderParams(p.copyWith(bilateralEnabled: v)),
              ),
            ),
            const SizedBox(width: 6),
            Expanded(
              child: _SwitchTile(
                label: '卡尔曼·温度',
                value: app.kalmanScalarEnabled,
                onChanged: app.setKalmanScalar,
              ),
            ),
            const SizedBox(width: 6),
            Expanded(
              child: _SwitchTile(
                label: '卡尔曼·像素',
                value: app.kalmanPixelEnabled,
                onChanged: app.setKalmanPixel,
              ),
            ),
          ],
        ),
        if (app.isStarThermal) ...[
          const SizedBox(height: 6),
          Row(
            children: [
              Expanded(
                child: _SwitchTile(
                  label: '横竖纹抑制',
                  value: p.stripeSuppressionEnabled,
                  onChanged: (v) => app.updateRenderParams(
                    p.copyWith(stripeSuppressionEnabled: v),
                  ),
                ),
              ),
              const Spacer(),
            ],
          ),
        ],
        if (p.bilateralEnabled) ...[
          const SizedBox(height: 6),
          Row(
            children: [
              Expanded(
                child: _SliderRow(
                  label: 'σ空间',
                  value: p.bilateralSigmaSpatial,
                  min: 0.5,
                  max: 4.0,
                  onChanged: (v) => app.updateRenderParams(
                    p.copyWith(bilateralSigmaSpatial: v),
                  ),
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: _SliderRow(
                  label: 'σ亮度',
                  value: p.bilateralSigmaIntensity,
                  min: 0.1,
                  max: 5.0,
                  onChanged: (v) => app.updateRenderParams(
                    p.copyWith(bilateralSigmaIntensity: v),
                  ),
                ),
              ),
            ],
          ),
        ],
      ],
    );
  }
}

/// 扭平风格 "小卡片 + 开关" 控件, 用于 滤波 区多开关同行.
class _SwitchTile extends StatelessWidget {
  final String label;
  final bool value;
  final ValueChanged<bool> onChanged;
  const _SwitchTile({
    required this.label,
    required this.value,
    required this.onChanged,
  });

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Material(
      color: value
          ? scheme.primary.withValues(alpha: 0.18)
          : scheme.surfaceContainerHigh,
      borderRadius: BorderRadius.circular(12),
      child: InkWell(
        borderRadius: BorderRadius.circular(12),
        onTap: () => onChanged(!value),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(10, 4, 4, 4),
          child: Row(
            children: [
              Expanded(
                child: Text(
                  label,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: value ? FontWeight.w700 : FontWeight.w500,
                    color: value ? scheme.primary : scheme.onSurfaceVariant,
                  ),
                ),
              ),
              Transform.scale(
                scale: 0.7,
                child: Switch(
                  value: value,
                  onChanged: onChanged,
                  materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _SectionTitle extends StatelessWidget {
  final IconData icon;
  final String text;
  const _SectionTitle({required this.icon, required this.text});

  @override
  Widget build(BuildContext context) {
    return Row(
      children: [
        Icon(icon, size: 16),
        const SizedBox(width: 8),
        Text(
          text,
          style: const TextStyle(fontWeight: FontWeight.w700, fontSize: 13),
        ),
      ],
    );
  }
}

class _ColormapDropdown extends StatelessWidget {
  const _ColormapDropdown();

  /// 色盘 key (英文, 与 colormap 查表保持一致) -> 中文显示名.
  static const _names = <String, String>{
    'iron': '铁热',
    'jet': '喷射',
    'hot': '热力',
    'inferno': '炽焰',
    'magma': '岩浆',
    'plasma': '等离子',
    'viridis': '翠绿',
    'cividis': '柠黄',
    'turbo': '涡轮',
    'gray': '灰阶',
    'cool': '冷色',
    'rainbow': '彩虹',
  };

  @override
  Widget build(BuildContext context) {
    final app = context.watch<AppState>();
    return _LabeledDropdown<String>(
      label: '颜色映射',
      value: app.renderParams.colormapName,
      items: [
        for (final e in _names.entries)
          DropdownMenuItem(value: e.key, child: Text(e.value)),
      ],
      onChanged: (v) =>
          app.updateRenderParams(app.renderParams.copyWith(colormapName: v)),
    );
  }
}

class _CurveDropdown extends StatelessWidget {
  const _CurveDropdown();

  @override
  Widget build(BuildContext context) {
    final app = context.watch<AppState>();
    return _LabeledDropdown<String>(
      label: '映射曲线',
      value: app.renderParams.mappingCurve,
      items: const [
        DropdownMenuItem(value: 'linear', child: Text('线性')),
        DropdownMenuItem(value: 'nonlinear', child: Text('S 曲线')),
      ],
      onChanged: (v) =>
          app.updateRenderParams(app.renderParams.copyWith(mappingCurve: v)),
    );
  }
}

// _KalmanRow 已合并到 _FilterSection, 不再单独使用.

class _FusionModeDropdown extends StatelessWidget {
  const _FusionModeDropdown();

  @override
  Widget build(BuildContext context) {
    final app = context.watch<AppState>();
    final fp = app.renderParams.fusion;
    return _LabeledDropdown<FusionMode>(
      label: '可见光融合',
      value: fp.mode,
      items: const [
        DropdownMenuItem(value: FusionMode.off, child: Text('关闭')),
        DropdownMenuItem(value: FusionMode.blend, child: Text('混合')),
        DropdownMenuItem(value: FusionMode.edge, child: Text('边缘叠加')),
      ],
      onChanged: (mode) {
        app.updateRenderParams(
          app.renderParams.copyWith(
            fusion: FusionParams(
              mode: mode,
              gamma: fp.gamma,
              alpha: fp.alpha,
              edgeStrength: fp.edgeStrength,
              edgeThresh: fp.edgeThresh,
              edgeWidth: fp.edgeWidth,
              edgeColor: fp.edgeColor,
            ),
          ),
        );
      },
    );
  }
}

class _FusionSliders extends StatelessWidget {
  const _FusionSliders();

  @override
  Widget build(BuildContext context) {
    final app = context.watch<AppState>();
    final p = app.renderParams.fusion;
    void set({
      double? alpha,
      double? gamma,
      double? es,
      double? et,
      double? ew,
    }) {
      app.updateRenderParams(
        app.renderParams.copyWith(
          fusion: FusionParams(
            mode: p.mode,
            alpha: alpha ?? p.alpha,
            gamma: gamma ?? p.gamma,
            edgeStrength: es ?? p.edgeStrength,
            edgeThresh: et ?? p.edgeThresh,
            edgeWidth: ew ?? p.edgeWidth,
            edgeColor: p.edgeColor,
          ),
        ),
      );
    }

    if (p.mode == FusionMode.blend) {
      return Column(
        children: [
          _SliderRow(
            label: 'Alpha',
            value: p.alpha,
            onChanged: (v) => set(alpha: v),
          ),
          _SliderRow(
            label: 'Gamma',
            value: p.gamma,
            min: 0.2,
            max: 3.0,
            onChanged: (v) => set(gamma: v),
          ),
        ],
      );
    } else if (p.mode == FusionMode.edge) {
      return Column(
        children: [
          _SliderRow(
            label: '强度',
            value: p.edgeStrength,
            onChanged: (v) => set(es: v),
          ),
          _SliderRow(
            label: '阈值',
            value: p.edgeThresh,
            max: 0.5,
            onChanged: (v) => set(et: v),
          ),
          _SliderRow(
            label: '粗细',
            value: p.edgeWidth.clamp(1.0, 6.0),
            min: 1,
            max: 6,
            divisions: 20,
            valueLabel: '${p.edgeWidth.toStringAsFixed(2)} px',
            onChanged: (v) => set(ew: v),
          ),
        ],
      );
    }
    return const SizedBox.shrink();
  }
}

class _SliderRow extends StatelessWidget {
  final String label;
  final double value;
  final double min;
  final double max;
  final int? divisions;
  final String? valueLabel;
  final ValueChanged<double> onChanged;
  const _SliderRow({
    required this.label,
    required this.value,
    this.min = 0,
    this.max = 1,
    this.divisions,
    this.valueLabel,
    required this.onChanged,
  });

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 2),
      child: Row(
        children: [
          SizedBox(
            width: 50,
            child: Text(
              label,
              style: TextStyle(fontSize: 12, color: scheme.onSurfaceVariant),
            ),
          ),
          Expanded(
            child: Slider(
              value: value,
              min: min,
              max: max,
              divisions: divisions,
              onChanged: onChanged,
            ),
          ),
          SizedBox(
            width: 48,
            child: Text(
              valueLabel ?? value.toStringAsFixed(2),
              style: const TextStyle(fontFamily: 'monospace', fontSize: 12),
              textAlign: TextAlign.right,
            ),
          ),
        ],
      ),
    );
  }
}

class _Chip extends StatelessWidget {
  final String label;
  final bool selected;
  final VoidCallback onTap;
  const _Chip({
    required this.label,
    required this.selected,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Material(
      color: selected
          ? scheme.primary.withValues(alpha: 0.18)
          : scheme.surfaceContainerHigh,
      borderRadius: BorderRadius.circular(10),
      child: InkWell(
        borderRadius: BorderRadius.circular(10),
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
          child: Text(
            label,
            style: TextStyle(
              fontSize: 12,
              fontWeight: selected ? FontWeight.w700 : FontWeight.w400,
              color: selected ? scheme.primary : scheme.onSurfaceVariant,
            ),
          ),
        ),
      ),
    );
  }
}

// =========================================================================
// 控制台
// =========================================================================

class _ConsoleCard extends StatefulWidget {
  const _ConsoleCard({this.onCollapse});
  final VoidCallback? onCollapse;

  @override
  State<_ConsoleCard> createState() => _ConsoleCardState();
}

class _ConsoleCardState extends State<_ConsoleCard> {
  final _ctrl = TextEditingController();
  final _scroll = ScrollController();

  Future<void> _exportLog() async {
    final messenger = ScaffoldMessenger.of(context);
    try {
      final bytes = await AppLogService.instance.readAllBytes();
      final date = DateTime.now();
      String two(int value) => value.toString().padLeft(2, '0');
      final name =
          'BananaThermalStudio_${date.year}${two(date.month)}${two(date.day)}_${two(date.hour)}${two(date.minute)}${two(date.second)}.log';
      final path = await FilePicker.platform.saveFile(
        dialogTitle: '导出上位机总日志',
        fileName: name,
        type: FileType.custom,
        allowedExtensions: const ['log'],
        bytes: bytes,
        lockParentWindow: Platform.isWindows,
      );
      if (path == null || path.isEmpty) {
        AppLog.info('host.logging.export', '用户取消导出总日志');
      } else {
        AppLog.info('host.logging.export', '总日志已导出：$path');
      }
    } catch (error, stackTrace) {
      AppLog.error('host.logging.export', error, stackTrace);
      messenger.showSnackBar(SnackBar(content: Text('导出日志失败：$error')));
    }
  }

  @override
  void dispose() {
    _ctrl.dispose();
    _scroll.dispose();
    super.dispose();
  }

  Color _logColor(String level, ColorScheme scheme) {
    switch (level) {
      case 'tx':
        return const Color(0xFFFFCA28);
      case 'rx':
        return const Color(0xFF81C784);
      case 'warn':
        return const Color(0xFFFFB74D);
      case 'err':
        return const Color(0xFFEF5350);
      default:
        return scheme.onSurfaceVariant;
    }
  }

  @override
  Widget build(BuildContext context) {
    final app = context.watch<AppState>();
    final scheme = Theme.of(context).colorScheme;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_scroll.hasClients) {
        _scroll.jumpTo(_scroll.position.maxScrollExtent);
      }
    });
    return Card(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
        child: Column(
          children: [
            Row(
              children: [
                const Icon(Icons.terminal_rounded, size: 18),
                const SizedBox(width: 8),
                const Text(
                  '串口控制台',
                  style: TextStyle(fontWeight: FontWeight.w700, fontSize: 14),
                ),
                const Spacer(),
                Text(
                  '${app.logs.length} 条',
                  style: TextStyle(
                    fontSize: 11,
                    color: scheme.onSurfaceVariant,
                  ),
                ),
                const SizedBox(width: 8),
                _MiniIcon(
                  icon: Icons.delete_sweep_rounded,
                  onTap: app.clearLogs,
                  tooltip: '清空',
                ),
                const SizedBox(width: 4),
                _MiniIcon(
                  icon: Icons.file_download_outlined,
                  onTap: _exportLog,
                  tooltip: '导出上位机总日志',
                ),
                if (widget.onCollapse != null) ...[
                  const SizedBox(width: 4),
                  _MiniIcon(
                    icon: Icons.keyboard_arrow_down_rounded,
                    onTap: widget.onCollapse!,
                    tooltip: '收起控制台',
                  ),
                ],
              ],
            ),
            const SizedBox(height: 8),
            Expanded(
              child: Container(
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: scheme.surface,
                  borderRadius: BorderRadius.circular(12),
                ),
                child: SelectionArea(
                  child: ListView.builder(
                    controller: _scroll,
                    itemCount: app.logs.length,
                    itemBuilder: (_, i) {
                      final e = app.logs[i];
                      final ts =
                          '${e.time.hour.toString().padLeft(2, '0')}:${e.time.minute.toString().padLeft(2, '0')}:${e.time.second.toString().padLeft(2, '0')}';
                      return Text(
                        '[$ts] ${e.text}',
                        style: TextStyle(
                          fontFamily: 'monospace',
                          fontSize: 11.5,
                          height: 1.45,
                          color: _logColor(e.level, scheme),
                        ),
                      );
                    },
                  ),
                ),
              ),
            ),
            const SizedBox(height: 8),
            Row(
              children: [
                Expanded(
                  child: TextField(
                    controller: _ctrl,
                    decoration: const InputDecoration(
                      hintText: '输入命令 (如 GetSysInfo) 回车发送',
                    ),
                    onSubmitted: (v) {
                      if (v.trim().isEmpty) return;
                      app.sendCommand(v);
                      _ctrl.clear();
                    },
                  ),
                ),
                const SizedBox(width: 8),
                FilledButton.icon(
                  onPressed: () {
                    if (_ctrl.text.trim().isEmpty) return;
                    app.sendCommand(_ctrl.text);
                    _ctrl.clear();
                  },
                  icon: const Icon(Icons.send_rounded, size: 16),
                  label: const Text('发送'),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

class _MiniIcon extends StatelessWidget {
  final IconData icon;
  final VoidCallback onTap;
  final String? tooltip;
  const _MiniIcon({required this.icon, required this.onTap, this.tooltip});

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    Widget w = Material(
      color: scheme.surface,
      borderRadius: BorderRadius.circular(8),
      child: InkWell(
        borderRadius: BorderRadius.circular(8),
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.all(6),
          child: Icon(icon, size: 15, color: scheme.onSurfaceVariant),
        ),
      ),
    );
    if (tooltip != null) w = Tooltip(message: tooltip!, child: w);
    return w;
  }
}

// =========================================================================
// 可见光浮窗: 工具栏按钮 + 可拖动的悬浮迷你窗
// =========================================================================

class _VisibleFloatingLauncher extends StatefulWidget {
  /// Android 上使用图标模式, 同桌面语义但只显示图标 (节省横向空间).
  final bool iconOnly;
  const _VisibleFloatingLauncher({this.iconOnly = false});
  @override
  State<_VisibleFloatingLauncher> createState() =>
      _VisibleFloatingLauncherState();
}

class _VisibleFloatingLauncherState extends State<_VisibleFloatingLauncher> {
  OverlayEntry? _entry;
  // 浮窗左上角偏移与尺寸 (跨开关持久化)
  Offset _pos = const Offset(80, 80);
  Size _size = const Size(360, 280);

  bool get _open => _entry != null;

  void _toggle() {
    if (_open) {
      _close();
    } else {
      _show();
    }
  }

  void _show() {
    _entry = OverlayEntry(
      builder: (ctx) => _VisibleFloatingPanel(
        initialOffset: _pos,
        initialSize: _size,
        onMove: (o) => _pos = o,
        onResize: (s) => _size = s,
        onClose: _close,
      ),
    );
    Overlay.of(context, rootOverlay: true).insert(_entry!);
    setState(() {});
  }

  void _close() {
    _entry?.remove();
    _entry = null;
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    _entry?.remove();
    _entry = null;
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (widget.iconOnly) {
      final scheme = Theme.of(context).colorScheme;
      final on = _open;
      return Tooltip(
        message: on ? '关闭可见光浮窗' : '可见光浮窗',
        child: Material(
          color: on
              ? scheme.primaryContainer.withValues(alpha: 0.6)
              : scheme.surfaceContainerHighest,
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
          child: InkWell(
            borderRadius: BorderRadius.circular(8),
            onTap: _toggle,
            child: Padding(
              padding: const EdgeInsets.all(6),
              child: Icon(
                on ? Icons.close_rounded : Icons.picture_in_picture_alt_rounded,
                size: 18,
                color: on ? scheme.primary : scheme.onSurfaceVariant,
              ),
            ),
          ),
        ),
      );
    }
    return FilledButton.tonalIcon(
      onPressed: _toggle,
      icon: Icon(
        _open ? Icons.close_rounded : Icons.photo_camera_rounded,
        size: 16,
      ),
      label: Text(_open ? '关闭可见光' : '可见光'),
    );
  }
}

class _VisibleFloatingPanel extends StatefulWidget {
  final Offset initialOffset;
  final Size initialSize;
  final ValueChanged<Offset> onMove;
  final ValueChanged<Size> onResize;
  final VoidCallback onClose;
  const _VisibleFloatingPanel({
    required this.initialOffset,
    required this.initialSize,
    required this.onMove,
    required this.onResize,
    required this.onClose,
  });

  @override
  State<_VisibleFloatingPanel> createState() => _VisibleFloatingPanelState();
}

class _VisibleFloatingPanelState extends State<_VisibleFloatingPanel> {
  late Offset _pos = widget.initialOffset;
  late Size _size = widget.initialSize;

  void _drag(DragUpdateDetails d) {
    setState(() {
      _pos = _pos + d.delta;
      widget.onMove(_pos);
    });
  }

  void _resize(DragUpdateDetails d) {
    setState(() {
      _size = Size(
        (_size.width + d.delta.dx).clamp(240.0, 1200.0),
        (_size.height + d.delta.dy).clamp(180.0, 900.0),
      );
      widget.onResize(_size);
    });
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final app = context.watch<AppState>();
    final rgb = app.visibleRgb888;

    return Positioned(
      left: _pos.dx,
      top: _pos.dy,
      child: Material(
        color: Colors.transparent,
        elevation: 18,
        shadowColor: Colors.black.withValues(alpha: 0.5),
        borderRadius: BorderRadius.circular(14),
        child: Container(
          width: _size.width,
          height: _size.height,
          decoration: BoxDecoration(
            color: scheme.surfaceContainerHigh,
            borderRadius: BorderRadius.circular(14),
            border: Border.all(
              color: scheme.outlineVariant.withValues(alpha: 0.3),
            ),
          ),
          child: Column(
            children: [
              // 标题栏: 可拖动
              GestureDetector(
                behavior: HitTestBehavior.opaque,
                onPanUpdate: _drag,
                child: Container(
                  height: 38,
                  padding: const EdgeInsets.symmetric(horizontal: 12),
                  decoration: BoxDecoration(
                    color: scheme.surfaceContainerHighest,
                    borderRadius: const BorderRadius.only(
                      topLeft: Radius.circular(14),
                      topRight: Radius.circular(14),
                    ),
                  ),
                  child: Row(
                    children: [
                      const Icon(Icons.photo_camera_rounded, size: 16),
                      const SizedBox(width: 6),
                      const Text(
                        '可见光',
                        style: TextStyle(
                          fontSize: 13,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      const Spacer(),
                      InkWell(
                        onTap: widget.onClose,
                        borderRadius: BorderRadius.circular(6),
                        child: const Padding(
                          padding: EdgeInsets.all(4),
                          child: Icon(Icons.close_rounded, size: 16),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              // 画面区
              Expanded(
                child: ClipRRect(
                  borderRadius: const BorderRadius.only(
                    bottomLeft: Radius.circular(14),
                    bottomRight: Radius.circular(14),
                  ),
                  child: Stack(
                    children: [
                      Container(
                        color: scheme.surface,
                        child: rgb == null
                            ? Center(
                                child: Text(
                                  '可见光待开启',
                                  style: TextStyle(
                                    color: scheme.onSurfaceVariant,
                                    fontSize: 12,
                                  ),
                                ),
                              )
                            : RgbImageView(
                                rgb: rgb,
                                width: app.visibleWidth,
                                height: app.visibleHeight,
                                fit: BoxFit.contain,
                                filterQuality: FilterQuality.medium,
                              ),
                      ),
                      // 右下角缩放手柄
                      Positioned(
                        right: 0,
                        bottom: 0,
                        child: GestureDetector(
                          behavior: HitTestBehavior.opaque,
                          onPanUpdate: _resize,
                          child: MouseRegion(
                            cursor: SystemMouseCursors.resizeDownRight,
                            child: Container(
                              width: 18,
                              height: 18,
                              alignment: Alignment.bottomRight,
                              padding: const EdgeInsets.all(2),
                              child: Icon(
                                Icons.south_east_rounded,
                                size: 12,
                                color: scheme.onSurfaceVariant.withValues(
                                  alpha: 0.7,
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// 折叠式串口控制台: 默认显示为一条底部灰色横条, 悬停高亮提示可点击,
/// 点击后展开为完整控制台, 再次点击右上角箭头收起. 展开/收起均带动画.
class _CollapsibleConsole extends StatelessWidget {
  const _CollapsibleConsole({required this.expandedHeight});
  final double expandedHeight;

  static const Duration _kAnim = Duration(milliseconds: 260);

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<bool>(
      valueListenable: appConsoleExpanded,
      builder: (context, expanded, _) {
        return AnimatedSize(
          duration: _kAnim,
          curve: Curves.easeOutCubic,
          alignment: Alignment.topCenter,
          child: SizedBox(
            width: double.infinity,
            height: expanded ? expandedHeight : 32,
            child: AnimatedSwitcher(
              duration: _kAnim,
              switchInCurve: Curves.easeOutCubic,
              switchOutCurve: Curves.easeInCubic,
              transitionBuilder: (child, anim) => FadeTransition(
                opacity: anim,
                child: SlideTransition(
                  position: Tween<Offset>(
                    begin: const Offset(0, 0.08),
                    end: Offset.zero,
                  ).animate(anim),
                  child: child,
                ),
              ),
              child: expanded
                  ? _ExpandedConsoleShell(
                      key: const ValueKey('expanded'),
                      onCollapse: () => appConsoleExpanded.value = false,
                    )
                  : _CollapsedConsoleBar(
                      key: const ValueKey('collapsed'),
                      onExpand: () => appConsoleExpanded.value = true,
                    ),
            ),
          ),
        );
      },
    );
  }
}

class _CollapsedConsoleBar extends StatefulWidget {
  const _CollapsedConsoleBar({super.key, required this.onExpand});
  final VoidCallback onExpand;

  @override
  State<_CollapsedConsoleBar> createState() => _CollapsedConsoleBarState();
}

class _CollapsedConsoleBarState extends State<_CollapsedConsoleBar> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final app = context.watch<AppState>();
    final base = scheme.surfaceContainerHigh;
    final hi = scheme.primary.withValues(alpha: 0.18);
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 180),
        curve: Curves.easeOut,
        decoration: BoxDecoration(
          color: _hover ? hi : base,
          borderRadius: BorderRadius.circular(16),
          border: Border.all(
            color: _hover
                ? scheme.primary.withValues(alpha: 0.5)
                : scheme.outlineVariant.withValues(alpha: 0.4),
            width: 1,
          ),
        ),
        child: Material(
          color: Colors.transparent,
          child: InkWell(
            borderRadius: BorderRadius.circular(16),
            onTap: widget.onExpand,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 14),
              child: Row(
                children: [
                  Icon(
                    Icons.terminal_rounded,
                    size: 16,
                    color: _hover ? scheme.primary : scheme.onSurfaceVariant,
                  ),
                  const SizedBox(width: 8),
                  Text(
                    '串口控制台',
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                      color: _hover ? scheme.primary : scheme.onSurfaceVariant,
                    ),
                  ),
                  const SizedBox(width: 10),
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 6,
                      vertical: 1,
                    ),
                    decoration: BoxDecoration(
                      color: scheme.surface,
                      borderRadius: BorderRadius.circular(6),
                    ),
                    child: Text(
                      '${app.logs.length} 条',
                      style: TextStyle(
                        fontSize: 10,
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                  ),
                  const Spacer(),
                  AnimatedOpacity(
                    duration: const Duration(milliseconds: 180),
                    opacity: _hover ? 1.0 : 0.55,
                    child: Row(
                      children: [
                        Text(
                          _hover ? '点击展开' : '点击展开控制台',
                          style: TextStyle(
                            fontSize: 11,
                            color: _hover
                                ? scheme.primary
                                : scheme.onSurfaceVariant,
                          ),
                        ),
                        const SizedBox(width: 4),
                        Icon(
                          Icons.keyboard_arrow_up_rounded,
                          size: 16,
                          color: _hover
                              ? scheme.primary
                              : scheme.onSurfaceVariant,
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 展开态: 复用 _ConsoleCard, header 末尾额外插一个收起按钮.
class _ExpandedConsoleShell extends StatelessWidget {
  const _ExpandedConsoleShell({super.key, required this.onCollapse});
  final VoidCallback onCollapse;

  @override
  Widget build(BuildContext context) {
    return _ConsoleCard(onCollapse: onCollapse);
  }
}

/// 实时画面右下角浮动的拍摄/录制按钮组.
/// - 左按钮: 拍照 (单帧 .btpkg, 文件名 IMG_yyyyMMdd_HHmmss.btpkg)
/// - 右按钮: 录制开始 / 停止 (帧序列 .btpkg, 文件名 VID_yyyyMMdd_HHmmss.btpkg)
/// 录制中右按钮变为红色方块, 旁显示帧计数 / 时长.
class _CaptureBar extends StatefulWidget {
  const _CaptureBar({this.embedded = false, this.compact = false});

  /// 嵌入式胶囊模式: 蓝色实色 + 四角圆角 + 紧凑控件, 用于桌面/Android 嵌挂在主画面 box 右下角.
  final bool embedded;

  /// 进一步压缩控件尺寸 (Android 端启用), 整体小一号.
  final bool compact;
  @override
  State<_CaptureBar> createState() => _CaptureBarState();
}

class _CaptureBarState extends State<_CaptureBar> {
  bool _busy = false;

  Future<bool> _confirmEmpty(String action) async {
    if (!mounted) return false;
    final supportsVisibleLight = context.read<AppState>().supportsVisibleLight;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(supportsVisibleLight ? '两路推流均已关闭' : '热成像推流未开启'),
        content: Text(
          supportsVisibleLight
              ? '当前热成像与可见光推流都未开启, 本次$action将得到一个空帧 '
                    '(仅时间戳, 无任何画面). \n\n'
                    '确认继续? 或先在实时画面打开任意一路推流后再$action.'
              : '当前热成像推流未开启, 本次$action将得到一个空帧 '
                    '(仅时间戳, 无任何画面). \n\n'
                    '确认继续? 或先在实时画面打开热成像推流后再$action.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: Text('仍然$action'),
          ),
        ],
      ),
    );
    return ok ?? false;
  }

  Future<void> _shot() async {
    if (_busy) return;
    final app = context.read<AppState>();
    final hasT = app.thermalFrame != null;
    final hasV = app.supportsVisibleLight && app.visibleWidth > 0;
    if (!hasT && !hasV) {
      final go = await _confirmEmpty('拍摄');
      if (!go) return;
    }
    setState(() => _busy = true);
    try {
      final path = await app.capturePhoto();
      softwareGalleryRefreshTrigger.value++;
      _toast('已保存: ${path.split(RegExp(r"[\\/]")).last}');
    } catch (e) {
      _toast('拍摄失败: $e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _toggleRecord() async {
    if (_busy) return;
    final app = context.read<AppState>();
    setState(() => _busy = true);
    try {
      if (app.isRecording) {
        final path = await app.stopRecording();
        if (path != null) {
          softwareGalleryRefreshTrigger.value++;
          _toast('录制已保存: ${path.split(RegExp(r"[\\/]")).last}');
        }
      } else {
        final hasT = app.thermalFrame != null;
        final hasV = app.supportsVisibleLight && app.visibleWidth > 0;
        if (!hasT && !hasV) {
          final go = await _confirmEmpty('录制');
          if (!go) return;
        }
        await app.startRecording();
        _toast('开始录制');
      }
    } catch (e) {
      _toast('录制失败: $e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  void _toast(String msg) {
    if (!mounted) return;
    BananaToast.show(context, msg);
  }

  @override
  Widget build(BuildContext context) {
    final app = context.watch<AppState>();
    final scheme = Theme.of(context).colorScheme;
    final recording = app.isRecording;
    final hasThermal = app.thermalFrame != null;
    final hasVisible = app.supportsVisibleLight && app.visibleWidth > 0;
    final showVisibleSlot = app.supportsVisibleLight;
    final embedded = widget.embedded;
    final compact = widget.compact;
    // 嵌入式胶囊 (Material LightBlue 系): 与画面边缘留 12px 嵌入主画面 box 右下角.
    //   - bg: LightBlue 400 + 10% alpha, 极轻盈半透明, 不遮画面
    //   - 高对比白色前景 + 阴影, 圆角 18 四角全圆 (与 Card 边角自然衔接)
    //   - 非 embedded 走旧的浅色 surface 样式 (保留兼容)
    //   - compact (Android): 整体小一号, padding/icon/gap 进一步压缩
    const skyBlue = Color(0xFF29B6F6);
    final Color bg = embedded
        ? skyBlue.withValues(alpha: 0.10)
        : scheme.surface.withValues(alpha: 0.86);
    final Color fg = embedded ? Colors.white : scheme.primary;
    final padH = embedded ? (compact ? 6.0 : 10.0) : 10.0;
    final padV = embedded ? (compact ? 2.0 : 4.0) : 6.0;
    final iconSize = embedded ? (compact ? 18.0 : 22.0) : 24.0;
    final gap = embedded ? (compact ? 2.0 : 4.0) : 8.0;
    final BorderRadius borderRadius = BorderRadius.circular(
      embedded ? (compact ? 14.0 : 18.0) : 28.0,
    );
    final Border? border = embedded
        ? null
        : Border.all(color: scheme.outlineVariant);
    final List<BoxShadow>? boxShadow = embedded
        ? const [
            BoxShadow(
              blurRadius: 10,
              color: Colors.black38,
              offset: Offset(0, 3),
            ),
          ]
        : const [
            BoxShadow(
              blurRadius: 6,
              color: Colors.black26,
              offset: Offset(0, 2),
            ),
          ];
    return Material(
      color: Colors.transparent,
      child: Container(
        padding: EdgeInsets.symmetric(horizontal: padH, vertical: padV),
        decoration: BoxDecoration(
          color: bg,
          borderRadius: borderRadius,
          border: border,
          boxShadow: boxShadow,
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            // 槽位指示灯 (始终显示, 录制中亦同步): 热=橙, 可见=青. 暗色=该槽位关闭.
            _SlotDot(
              active: hasThermal,
              color: const Color(0xFFFF8A65),
              tooltip: hasThermal ? '热成像槽位: 推流中' : '热成像槽位: 关闭',
            ),
            SizedBox(width: embedded ? 2 : 3),
            if (showVisibleSlot)
              _SlotDot(
                active: hasVisible,
                color: const Color(0xFF4DD0E1),
                tooltip: hasVisible ? '可见光槽位: 推流中' : '可见光槽位: 关闭',
              ),
            SizedBox(width: gap),
            if (recording) ...[
              Icon(
                Icons.fiber_manual_record,
                size: embedded ? 12 : 14,
                color: embedded ? Colors.white : scheme.error,
              ),
              const SizedBox(width: 4),
              Text(
                '${app.recordedFrameCount}帧',
                style: TextStyle(
                  color: embedded ? Colors.white : scheme.onSurface,
                  fontSize: embedded ? 11 : 12,
                  fontFeatures: const [FontFeature.tabularFigures()],
                ),
              ),
              SizedBox(width: gap),
            ],
            IconButton(
              onPressed: _busy || recording ? null : _shot,
              icon: const Icon(Icons.photo_camera_rounded),
              tooltip: '拍摄当前槽位',
              color: fg,
              iconSize: iconSize,
              padding: EdgeInsets.all(embedded ? (compact ? 2 : 4) : 8),
              constraints: embedded
                  ? BoxConstraints(
                      minWidth: compact ? 26 : 32,
                      minHeight: compact ? 26 : 32,
                    )
                  : const BoxConstraints(),
              visualDensity: embedded ? VisualDensity.compact : null,
            ),
            IconButton(
              onPressed: _busy ? null : _toggleRecord,
              icon: Icon(
                recording ? Icons.stop_circle_rounded : Icons.videocam_rounded,
              ),
              tooltip: recording ? '停止录制' : '开始录制 (跟随实时槽位)',
              color: recording ? (embedded ? Colors.white : scheme.error) : fg,
              iconSize: iconSize,
              padding: EdgeInsets.all(embedded ? (compact ? 2 : 4) : 8),
              constraints: embedded
                  ? BoxConstraints(
                      minWidth: compact ? 26 : 32,
                      minHeight: compact ? 26 : 32,
                    )
                  : const BoxConstraints(),
              visualDensity: embedded ? VisualDensity.compact : null,
            ),
          ],
        ),
      ),
    );
  }
}

/// 拍摄栏的"槽位指示灯": 小圆点 + 颜色, active=亮色, 否则灰度.
class _SlotDot extends StatelessWidget {
  const _SlotDot({
    required this.active,
    required this.color,
    required this.tooltip,
  });
  final bool active;
  final Color color;
  final String tooltip;
  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Tooltip(
      message: tooltip,
      child: Container(
        width: 8,
        height: 8,
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          color: active ? color : scheme.outlineVariant.withValues(alpha: 0.5),
          boxShadow: active
              ? [BoxShadow(color: color.withValues(alpha: 0.6), blurRadius: 4)]
              : null,
        ),
      ),
    );
  }
}
