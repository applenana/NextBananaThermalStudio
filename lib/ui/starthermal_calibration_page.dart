import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import '../starthermal/calibration_math.dart';
import '../starthermal/calibration_service.dart';
import '../starthermal/nuc_preview.dart';
import '../starthermal/controller.dart';
import 'starthermal_nuc_editor.dart';
import 'starthermal_bad_pixel_editor.dart';

enum StarCalibrationMode { nuc, badPixels }

/// Settings-local workspace. The application shell and its navigation stay alive.
class StarThermalCalibrationWorkspace extends StatefulWidget {
  const StarThermalCalibrationWorkspace({
    super.key,
    required this.device,
    required this.mode,
    required this.connected,
    required this.onClose,
  });
  final StarThermalController device;
  final StarCalibrationMode mode;
  final bool connected;
  final VoidCallback onClose;
  @override
  State<StarThermalCalibrationWorkspace> createState() =>
      _CalibrationPageState();
}

class _CalibrationPageState extends State<StarThermalCalibrationWorkspace> {
  StarThermalCalibration? _service;
  NucReference? _low, _high;
  List<int>? _gains;
  final _preview = ValueNotifier<NucPreviewFrame?>(null);
  bool _previewActive = false, _previewStopping = false;
  BadPixelDetection? _detection;
  final Set<int> _selected = {};
  final _scroll = ScrollController();
  bool _busy = false, _closing = false, _exitAfterWork = false;
  bool _ignoreExisting = false;
  bool _responseCheck = true;
  bool _ownsSession = false;
  BuildContext? _confirmationContext;
  Object? _existingBaseline;
  Set<int> _existingPoints = {};
  final Set<int> _selectedMaps = {0};
  String _message = '准备完成后开始，系统将先读取并保存模组备份', _error = '';
  double? _progress;
  String? _backupPath;
  int? _deviceFpaCentiC;
  DateTime? _deviceFpaReadAt;
  String _anomalyBodyTemperatureC = '';
  bool get _nuc => widget.mode == StarCalibrationMode.nuc;
  bool get _editable =>
      !_busy &&
      !_closing &&
      widget.connected &&
      _ownsSession &&
      _service != null &&
      widget.device.bridge?.ready == true &&
      !_service!.writeUnverified &&
      !_service!.previewRecoveryRequired;

  @override
  void initState() {
    super.initState();
    widget.device.addListener(_deviceChanged);
  }

  Future<void> _start() => _run(() async {
    if (!widget.connected || widget.device.disposed) {
      throw StateError('设备已断开，请返回设置重新连接');
    }
    if (widget.device.busy) throw StateError('设备已有其他操作，请稍后开始');
    final parameters = widget.device.contextSnapshot?['parameters'];
    final fpa = parameters is Map ? parameters['fpa_centi_c'] : null;
    _deviceFpaCentiC = fpa is int ? fpa : null;
    _deviceFpaReadAt = widget.device.parametersAcquiredAt;
    _ownsSession = true;
    _message = '正在暂停热像并建立校准会话';
    _service = await widget.device.beginCalibration(_onProgress);
  });

  void _onProgress(String message, double? progress) {
    if (mounted) {
      setState(() {
        _message = message;
        _progress = progress;
      });
    }
  }

  void _deviceChanged() {
    if (!mounted) return;
    setState(() {});
    if (!_ownsSession) return;
    final stage = widget.device.bridge?.status['stage'] as int? ?? 0;
    if (stage >= 6 && !_closing) {
      _exitAfterWork = true;
      if (!_busy) unawaited(_finish());
    }
  }

  Future<void> _run(Future<void> Function() action) async {
    if (_busy || _closing) return;
    setState(() {
      _busy = true;
      _error = '';
      _progress = null;
    });
    _service?.resetCancellation();
    try {
      await action();
    } catch (e) {
      if (mounted) {
        setState(() {
          _error = '$e';
          _backupPath ??= widget.device.calibration?.backupPath;
          if ('$e'.contains('PAYLOAD_TIMEOUT')) {
            _error += '。固件已中止载荷接收，请先恢复热像；若使用初版透传固件，请更新包含计时修复的版本。';
          }
        });
      }
    } finally {
      if (mounted) {
        setState(() {
          _busy = false;
          _progress = null;
        });
      }
      if (_exitAfterWork && mounted && !_closing) await _finish();
    }
  }

  Future<void> _finish() async {
    if (_closing) return;
    final dialogContext = _confirmationContext;
    if (dialogContext != null && dialogContext.mounted) {
      Navigator.of(dialogContext).pop(false);
    }
    if (_busy) {
      if (_service?.writing == true) return;
      _exitAfterWork = true;
      widget.device.cancelCalibrationWork();
      _onProgress('正在取消采集，随后退出并恢复热像', null);
      return;
    }
    final previousError = _error;
    final interrupted = _exitAfterWork;
    setState(() {
      _closing = true;
      _message = '正在退出透传、刷新缓存并恢复热像';
    });
    try {
      if (_ownsSession) await widget.device.endCalibration();
      _ownsSession = false;
      if (mounted) {
        if (interrupted &&
            (previousError.isNotEmpty || _service?.writeUnverified == true)) {
          setState(() {
            _exitAfterWork = false;
            _message = '透传已结束；请检查中断结果及备份';
            _error = previousError;
          });
          return;
        }
        widget.onClose();
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          _error = '恢复失败：$e。可重试恢复，或在设备上操作退出。';
          _exitAfterWork = false;
        });
      }
    } finally {
      if (mounted) setState(() => _closing = false);
    }
  }

  Future<bool> _confirm(String details) async {
    try {
      return await showDialog<bool>(
            context: context,
            builder: (context) {
              _confirmationContext = context;
              return AlertDialog(
                scrollable: true,
                title: const Text('确认写入模组校准数据'),
                content: Text(
                  '$details\n\n将先保存并校验原始数据与事务清单，再写入并回读核验。请保持供电，等待完成。\n备份目录：${_service!.directory.path}\n每笔写入恢复包：${_service!.directory.path}${Platform.pathSeparator}recovery',
                ),
                actions: [
                  TextButton(
                    onPressed: () => Navigator.pop(context, false),
                    child: const Text('取消'),
                  ),
                  FilledButton(
                    onPressed: () => Navigator.pop(context, true),
                    child: const Text('确认写入'),
                  ),
                ],
              );
            },
          ) ??
          false;
    } finally {
      _confirmationContext = null;
    }
  }

  Future<void> _writeNuc() async {
    final maps = _selectedMaps.toList()..sort();
    if (maps.isEmpty) return;
    final anomalyTemperature = _anomalyBodyTemperatureC.trim();
    if (anomalyTemperature.isNotEmpty &&
        double.tryParse(anomalyTemperature) == null) {
      setState(() => _error = '请输入有效的异常机身温度，或清空该字段');
      return;
    }
    if (!await _confirm(
      '将更新 ${maps.map((i) => 'K 图 $i').join('、')} 的有效区（120×90）。每张图原有坏点标记也会被替换；其他图及前两行保持原值。写入前会逐张备份并校验原始数据，事务清单和完整 K 区备份保存在本地。',
    )) {
      return;
    }
    if (!_editable) return;
    await _run(() async {
      final service = _service!;
      var desired = Uint8List.fromList(service.baseline!);
      for (final map in maps) {
        desired = replaceGainMap(desired, service.mapCount, map, _gains!);
      }
      await service.saveReport('nuc-gains', {
        'maps': maps,
        'gains': _gains,
        'lowMean': _low!.average,
        'highMean': _high!.average,
        'deviceFpaCentiC': _deviceFpaCentiC,
        'deviceFpaReadAt': _deviceFpaReadAt?.toUtc().toIso8601String(),
        'anomalyBodyTemperatureC': anomalyTemperature.isEmpty
            ? null
            : double.parse(anomalyTemperature),
      });
      await service.writeVerified(
        desired,
        'nuc-maps-${maps.join('-')}',
        recoveryMetadata: {
          'selectedMaps': maps,
          'deviceFpaCentiC': _deviceFpaCentiC,
          'deviceFpaReadAt': _deviceFpaReadAt?.toUtc().toIso8601String(),
          'anomalyBodyTemperatureC': anomalyTemperature.isEmpty
              ? null
              : double.parse(anomalyTemperature),
        },
      );
      _gains = null;
      _preview.value = null;
    });
  }

  Future<void> _restoreHistoricalBackup() async {
    if (!_editable) return;
    await _run(() async {
      final service = _service!;
      final entries = await service.listHistoricalBackups();
      if (!mounted) return;
      CalibrationBackupEntry? initial;
      for (final entry in entries) {
        if (entry.restorable) {
          initial = entry;
          break;
        }
      }
      final selected = await showDialog<CalibrationBackupEntry>(
        context: context,
        builder: (dialogContext) {
          var chosen = initial;
          final maxHeight = MediaQuery.sizeOf(dialogContext).height * .62;
          return StatefulBuilder(
            builder: (context, setDialogState) => AlertDialog(
              scrollable: true,
              title: const Text('历史 K 区备份'),
              content: SizedBox(
                width: 720,
                child: entries.isEmpty
                    ? const Text('未找到本设备的历史完整 K 区备份。')
                    : ConstrainedBox(
                        constraints: BoxConstraints(maxHeight: maxHeight),
                        child: RadioGroup<CalibrationBackupEntry>(
                          groupValue: chosen,
                          onChanged: (value) =>
                              setDialogState(() => chosen = value),
                          child: ListView.builder(
                            shrinkWrap: true,
                            itemCount: entries.length,
                            itemBuilder: (context, index) {
                              final entry = entries[index];
                              return RadioListTile<CalibrationBackupEntry>(
                                value: entry,
                                enabled: entry.restorable,
                                title: Text(
                                  '${_formatHistoryTime(entry.savedAt)} · ${_backupOperationLabel(entry.operation)}',
                                ),
                                subtitle: Padding(
                                  padding: const EdgeInsets.only(top: 4),
                                  child: Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: [
                                      Text(
                                        '状态：${_backupStateLabel(entry.state)} · '
                                        '${entry.mapCount ?? '?'} 张 K 图 · '
                                        '${entry.bytes} 字节',
                                      ),
                                      Text(
                                        '文件修改：${_formatHistoryTime(entry.modifiedAt)}',
                                      ),
                                      SelectableText(entry.path),
                                      if (!entry.restorable)
                                        Text(
                                          '不可恢复：${entry.unavailableReason}',
                                          style: TextStyle(
                                            color: Theme.of(
                                              context,
                                            ).colorScheme.error,
                                          ),
                                        ),
                                    ],
                                  ),
                                ),
                                isThreeLine: true,
                              );
                            },
                          ),
                        ),
                      ),
              ),
              actions: [
                TextButton(
                  onPressed: () => Navigator.pop(dialogContext),
                  child: const Text('取消'),
                ),
                FilledButton.icon(
                  onPressed: chosen?.restorable == true
                      ? () => Navigator.pop(dialogContext, chosen)
                      : null,
                  icon: const Icon(Icons.restore_rounded),
                  label: const Text('选择此备份'),
                ),
              ],
            ),
          );
        },
      );
      if (selected == null || !mounted) return;
      if (!await _confirm(
        '将恢复 ${_formatHistoryTime(selected.savedAt)} 保存的完整 K 区备份。\n\n'
        '操作：${_backupOperationLabel(selected.operation)}\n'
        '文件：${selected.path}\n\n'
        '恢复前会重新核对设备身份与当前 K 区，并为当前数据创建新的本地恢复包；写入后完整回读校验。',
      )) {
        return;
      }
      final restored = await service.restoreHistoricalBackup(selected);
      if (restored) {
        if (_nuc) {
          _low = null;
          _high = null;
          _gains = null;
          _preview.value = null;
        } else {
          _detection = null;
          _selected.clear();
          _existingBaseline = null;
        }
        _message = '历史 K 区备份已恢复并通过完整回读校验';
      } else {
        _message = '所选备份与设备当前 K 区一致，无需写入';
      }
    });
  }

  static String _formatHistoryTime(DateTime value) {
    final local = value.toLocal();
    String two(int n) => n.toString().padLeft(2, '0');
    return '${local.year}-${two(local.month)}-${two(local.day)} '
        '${two(local.hour)}:${two(local.minute)}:${two(local.second)}';
  }

  static String _backupOperationLabel(String value) {
    if (value == 'initial-backup') return '校准会话原始备份';
    if (value == 'restore-historical-backup') return '历史备份恢复前快照';
    if (value.startsWith('nuc-maps')) return 'NUC K 图写入前';
    if (value == 'mark-bad-pixels') return '坏点标记写入前';
    if (value == 'clear-bad-pixels') return '清除坏点标记前';
    return value;
  }

  static String _backupStateLabel(String value) => switch (value) {
    'backup' => '完整原始备份',
    'prepared' => '写入前事务备份',
    'verified' => '事务已核验',
    'rolled-back' || 'rolledBack' => '已回滚并核验',
    'unverified' => '事务结果未核验',
    'legacy' => '旧版事务备份',
    _ => value,
  };

  Future<void> _writeBad({bool clear = false}) async {
    if (!await _confirm(
      clear
          ? '清除全部 ${_service!.mapCount} 张 K 图中的已有坏点标记。'
          : '将选中的 ${_selected.length} 个位置按厂家编码写入全部 ${_service!.mapCount} 张 K 图，零系数跳过。',
    )) {
      return;
    }
    if (!_editable) return;
    await _run(() async {
      final service = _service!;
      final desired = clear
          ? clearBadPixels(service.baseline!, service.mapCount)
          : markBadPixels(service.baseline!, service.mapCount, _selected);
      await service.saveReport('bad-pixels-selection', {
        'clearAll': clear,
        'points': _selected.toList(),
      });
      await service.writeVerified(
        desired,
        clear ? 'clear-bad-pixels' : 'mark-bad-pixels',
      );
      _selected.clear();
      _detection = null;
    });
  }

  Future<void> _captureReference(bool high) => _run(() async {
    _gains = null;
    _preview.value = null;
    if (high) {
      _high = null;
      _high = await _service!.captureReference('high-reference');
    } else {
      _low = null;
      _low = await _service!.captureReference('low-reference');
    }
  });

  Future<void> _startPreview() async {
    if (!_editable || _gains == null) return;
    setState(() {
      _previewActive = true;
      _previewStopping = false;
      _preview.value = null;
    });
    await _run(() async {
      try {
        await _service!.previewNuc(
          gains: _gains!,
          settings: _low!.settings.single,
          onFrame: (frame) {
            if (!mounted || _previewStopping || _exitAfterWork) return;
            _preview.value = frame;
            if (frame.number == 1) {
              _onProgress('NUC 效果实时预览中 · 本地计算，未写入模组', null);
            }
          },
        );
        _message = '预览已停止，可重新预览或确认写入';
      } finally {
        if (mounted) {
          setState(() {
            _previewActive = false;
            _previewStopping = false;
          });
        }
      }
    });
  }

  void _stopPreview() {
    if (!_previewActive || _previewStopping) return;
    setState(() => _previewStopping = true);
    _service?.cancel();
    _onProgress('正在停止预览并清理残帧，请稍候', null);
  }

  Future<void> _detect() => _run(() async {
    _detection = null;
    _selected.clear();
    final service = _service!;
    _detection = await service.detect(
      ignoreExisting: _ignoreExisting,
      responseCheck: _responseCheck,
    );
    _selected.addAll(
      _detection!.points.where(
        (i) =>
            flaggedMaps(service.baseline!, service.mapCount, i) <
            service.mapCount,
      ),
    );
    _message = '检测完成：${_detection!.points.length} 个候选，请审核后写入';
  });

  Widget _editor(double previewHeight) {
    final service = _service!;
    if (_nuc) {
      return StarThermalNucEditor(
        previewHeight: previewHeight,
        editable: _editable,
        low: _low,
        high: _high,
        gains: _gains,
        preview: _preview,
        previewActive: _previewActive,
        previewStopping: _previewStopping || _exitAfterWork,
        onStartPreview: _startPreview,
        onStopPreview: _stopPreview,
        selectedMaps: _selectedMaps,
        mapCount: service.mapCount,
        fpaKnotsCentiC: service.fpaKnotsCentiC,
        deviceFpaCentiC: _deviceFpaCentiC,
        deviceFpaReadAt: _deviceFpaReadAt,
        anomalyBodyTemperatureC: _anomalyBodyTemperatureC,
        onAnomalyBodyTemperatureChanged: (value) =>
            _anomalyBodyTemperatureC = value,
        onCapture: _captureReference,
        onCalculate: () => _run(() async {
          _preview.value = null;
          _gains = service.calculateNuc(_low!, _high!);
          _message = '增益计算完成，请检查预览并选择一个或多个目标 K 图';
        }),
        onMapsChanged: (maps) => setState(() {
          _selectedMaps
            ..clear()
            ..addAll(maps);
        }),
        onRestoreHistory: _restoreHistoricalBackup,
        onWrite: _writeNuc,
      );
    }
    if (!identical(service.baseline, _existingBaseline)) {
      _existingBaseline = service.baseline;
      _existingPoints = existingBadPixels(service.baseline!, service.mapCount);
    }
    return StarThermalBadPixelEditor(
      previewHeight: previewHeight,
      editable: _editable,
      detection: _detection,
      selected: _selected,
      existing: _existingPoints,
      mapCount: service.mapCount,
      markedMaps: (i) => flaggedMaps(service.baseline!, service.mapCount, i),
      ignoreExisting: _ignoreExisting,
      responseCheck: _responseCheck,
      onIgnoreExisting: (v) => setState(() => _ignoreExisting = v),
      onResponseCheck: (v) => setState(() => _responseCheck = v),
      onDetect: _detect,
      onSelection: (points) => setState(() {
        _selected.clear();
        _selected.addAll(points);
      }),
      onWrite: () => _writeBad(),
      onClearExisting: () => _writeBad(clear: true),
      onRestoreHistory: _restoreHistoricalBackup,
    );
  }

  @override
  void didUpdateWidget(covariant StarThermalCalibrationWorkspace oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.connected && !widget.connected) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        setState(() => _error = '设备连接已断开，当前校准结果可能未核验。请保留备份，返回设置后重新连接。');
        _exitAfterWork = true;
        widget.device.cancelCalibrationWork();
        if (!_busy) unawaited(_finish());
      });
    }
  }

  bool get _showExit => _ownsSession || _service != null || _error.isNotEmpty;
  String get _exitLabel => _error.startsWith('恢复失败')
      ? '重试恢复并返回设置'
      : _ownsSession
      ? (_busy ? '取消操作并恢复热像' : '结束校准并恢复热像')
      : '返回设置';

  Widget _exitButton() => OutlinedButton.icon(
    onPressed: _closing || _service?.writing == true ? null : _finish,
    icon: const Icon(Icons.exit_to_app_rounded, size: 18),
    label: Text(_exitLabel, textAlign: TextAlign.center),
  );

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, size) {
      final scale = MediaQuery.textScalerOf(context).scale(14) / 14;
      final dock =
          size.maxHeight >= 420 * scale && size.maxWidth >= 540 * scale;
      final previewHeight = (size.maxHeight * 0.55).clamp(160.0, 420.0);
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Expanded(
            child: Scrollbar(
              controller: _scroll,
              child: SingleChildScrollView(
                controller: _scroll,
                padding: const EdgeInsets.only(bottom: 12),
                child: Center(
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 1280),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Row(
                          children: [
                            IconButton(
                              tooltip: _ownsSession ? '结束校准并返回设置' : '返回设置',
                              onPressed: _closing || _service?.writing == true
                                  ? null
                                  : _finish,
                              icon: const Icon(Icons.arrow_back_rounded),
                            ),
                            const SizedBox(width: 8),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    '设置 / 星象模组校准',
                                    style: Theme.of(
                                      context,
                                    ).textTheme.labelMedium,
                                  ),
                                  Text(
                                    _nuc ? 'NUC 校准' : '坏点校正',
                                    style: Theme.of(
                                      context,
                                    ).textTheme.titleLarge,
                                  ),
                                ],
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 12),
                        _status(context, inlineExit: !dock),
                        const SizedBox(height: 12),
                        // Keep the editor at the same position through width/height changes.
                        if (_service != null)
                          _editor(previewHeight)
                        else
                          _preparation(context),
                        if (!dock && _showExit)
                          Padding(
                            padding: const EdgeInsets.only(top: 12),
                            child: Align(
                              alignment: Alignment.centerRight,
                              child: _exitButton(),
                            ),
                          ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
          if (dock && _showExit)
            Center(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 1280),
                child: Card(
                  margin: EdgeInsets.zero,
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 8,
                    ),
                    child: Row(
                      children: [
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              Text(
                                _error.isEmpty ? _message : '操作异常，请查看上方详情',
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  color: _error.isEmpty
                                      ? null
                                      : Theme.of(context).colorScheme.error,
                                ),
                              ),
                              if (_busy || _closing)
                                Padding(
                                  padding: const EdgeInsets.only(top: 6),
                                  child: LinearProgressIndicator(
                                    value: _closing ? null : _progress,
                                  ),
                                ),
                            ],
                          ),
                        ),
                        const SizedBox(width: 12),
                        Flexible(child: _exitButton()),
                      ],
                    ),
                  ),
                ),
              ),
            ),
        ],
      );
    },
  );

  Widget _status(BuildContext context, {required bool inlineExit}) {
    final backup =
        (_service ?? widget.device.calibration)?.backupPath ?? _backupPath;
    final recovery = _service?.lastRecoveryPath;
    return Card(
      margin: EdgeInsets.zero,
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              _ownsSession ? 'USB 校准会话 · 实时热像已暂停' : '校准准备与结果',
              style: Theme.of(context).textTheme.labelLarge,
            ),
            const SizedBox(height: 4),
            Text(_message),
            if (_busy || _closing)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 8),
                child: LinearProgressIndicator(
                  value: _closing ? null : _progress,
                ),
              ),
            if (_error.isNotEmpty)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 8),
                child: SelectableText(
                  _error,
                  style: TextStyle(color: Theme.of(context).colorScheme.error),
                ),
              ),
            if (backup != null || recovery != null || (inlineExit && _showExit))
              Wrap(
                spacing: 12,
                runSpacing: 8,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  if (backup != null)
                    TextButton.icon(
                      icon: const Icon(Icons.folder_outlined, size: 18),
                      label: const Text('查看备份位置'),
                      onPressed: () => showDialog<void>(
                        context: context,
                        builder: (c) => AlertDialog(
                          scrollable: true,
                          title: const Text('模组原始备份'),
                          content: SelectableText(backup),
                          actions: [
                            TextButton(
                              onPressed: () => Navigator.pop(c),
                              child: const Text('关闭'),
                            ),
                          ],
                        ),
                      ),
                    ),
                  if (recovery != null)
                    TextButton.icon(
                      icon: const Icon(Icons.restore_page_rounded, size: 18),
                      label: const Text('查看本次 K 图恢复包'),
                      onPressed: () => showDialog<void>(
                        context: context,
                        builder: (c) => AlertDialog(
                          scrollable: true,
                          title: const Text('K 图事务恢复包'),
                          content: SelectableText(
                            '$recovery\n\n'
                            'before-region.bin：写入前完整 K 区。\n'
                            'Kxx-before.bin：对应 K 图的原始完整数据。\n'
                            'manifest-prepared.json：写入前的身份、图号及校验清单。\n'
                            '请保留整个目录；若存在 manifest-unverified.json，表示写入结果需人工核对。',
                          ),
                          actions: [
                            TextButton(
                              onPressed: () => Navigator.pop(c),
                              child: const Text('关闭'),
                            ),
                          ],
                        ),
                      ),
                    ),
                  if (inlineExit && _showExit) _exitButton(),
                ],
              ),
          ],
        ),
      ),
    );
  }

  Widget _preparation(BuildContext context) => Card(
    child: Padding(
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(
            _nuc ? Icons.gradient_rounded : Icons.grid_on_rounded,
            size: 40,
            color: Theme.of(context).colorScheme.primary,
          ),
          const SizedBox(height: 16),
          Text(
            _nuc ? '使用不同温度的均匀参考，校正像素响应差异' : '先检测，再审核需要修复的像素',
            style: Theme.of(context).textTheme.titleMedium,
          ),
          const SizedBox(height: 12),
          Text(
            _nuc
                ? '准备稳定、均匀的低温与高温表面，最好使用相同材质、相同观测角度，保持距离和其他条件一致，控制变量，仅让温度相差约 10°C。每个参考采集 100 帧，完成后在增益核验中实时对比 NUC 效果，再选择要更新的 K 图。这是模组持久化增益校准。'
                : '将热成像对准稳定、均匀的目标。检测会采集关快门帧和可选的开快门响应帧；随后在图像与候选列表中选择位置，确认后才写入。',
          ),
          const SizedBox(height: 16),
          const Text('开始后暂停热像，先读取并保存完整 K 区备份。结束时刷新设备缓存并恢复热像。'),
          const SizedBox(height: 24),
          FilledButton.icon(
            onPressed:
                _busy ||
                    _closing ||
                    _ownsSession ||
                    !widget.connected ||
                    widget.device.busy
                ? null
                : _start,
            icon: const Icon(Icons.play_arrow_rounded),
            label: const Text('开始校准 · 读取备份'),
          ),
        ],
      ),
    ),
  );

  @override
  void dispose() {
    if (_previewActive) _service?.cancel();
    _preview.dispose();
    _scroll.dispose();
    widget.device.removeListener(_deviceChanged);
    super.dispose();
  }
}
