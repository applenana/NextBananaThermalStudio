import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/foundation.dart' show setEquals;
import '../starthermal/calibration_math.dart';
import '../starthermal/calibration_service.dart';
import '../starthermal/controller.dart';

enum StarCalibrationMode { nuc, badPixels }

class StarThermalCalibrationPage extends StatefulWidget {
  const StarThermalCalibrationPage({
    super.key,
    required this.device,
    required this.mode,
  });
  final StarThermalController device;
  final StarCalibrationMode mode;
  @override
  State<StarThermalCalibrationPage> createState() => _CalibrationPageState();
}

class _CalibrationPageState extends State<StarThermalCalibrationPage> {
  StarThermalCalibration? _service;
  NucReference? _low, _high;
  List<int>? _gains;
  BadPixelDetection? _detection;
  final Set<int> _selected = {};
  final _coordinates = TextEditingController();
  bool _busy = false, _closing = false, _canPop = false, _exitAfterWork = false;
  bool _ignoreExisting = false;
  bool _responseCheck = true;
  bool _ownsSession = false;
  bool _confirming = false;
  Object? _existingBaseline;
  Set<int> _existingPoints = {};
  int _map = 0;
  String _message = '正在暂停实时热像', _error = '';
  double? _progress;
  bool get _nuc => widget.mode == StarCalibrationMode.nuc;
  bool get _editable =>
      !_busy &&
      !_closing &&
      _service != null &&
      widget.device.bridge?.ready == true &&
      !_service!.writeUnverified;

  @override
  void initState() {
    super.initState();
    widget.device.addListener(_deviceChanged);
    unawaited(
      _run(() async {
        if (widget.device.busy) throw StateError('设备已有其他操作，请返回后重试');
        _ownsSession = true;
        _service = await widget.device.beginCalibration(_onProgress);
      }),
    );
  }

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
    setState(() {
      _busy = true;
      _error = '';
      _progress = null;
    });
    _service?.resetCancellation();
    try {
      await action();
    } catch (e) {
      if (mounted) setState(() => _error = '$e');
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
    if (_confirming) {
      final page = ModalRoute.of(context);
      Navigator.of(context).popUntil((route) => identical(route, page));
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
        setState(() => _canPop = true);
        Navigator.of(context).pop();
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
    _confirming = true;
    try {
      return await showDialog<bool>(
            context: context,
            builder: (context) => AlertDialog(
              title: const Text('确认写入模组校准数据'),
              content: Text(
                '$details\n\n将保存备份、写入并回读核验。请保持供电，等待完成。\n备份目录：${_service!.directory.path}',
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
            ),
          ) ??
          false;
    } finally {
      _confirming = false;
    }
  }

  Future<void> _writeNuc() async {
    if (!await _confirm(
      '替换第 $_map 张 K 图的有效区（120×90）。该图原有坏点标记也将被替换；其他图及前两行保持原值。',
    )) {
      return;
    }
    if (!_editable) return;
    await _run(() async {
      final service = _service!;
      final desired = replaceGainMap(
        service.baseline!,
        service.mapCount,
        _map,
        _gains!,
      );
      await service.saveReport('nuc-gains', {
        'map': _map,
        'gains': _gains,
        'lowMean': _low!.average,
        'highMean': _high!.average,
      });
      await service.writeVerified(desired, 'nuc-map-$_map');
      _gains = null;
    });
  }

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

  Widget _nucContent() => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      const Text(
        '使用均匀且稳定的低温、高温目标，保持相同积分和工作参数。每点采集 100 张开快门原始帧。此功能写入两点增益 K 图，不是一次快门校正。',
      ),
      const SizedBox(height: 16),
      Wrap(
        spacing: 12,
        runSpacing: 12,
        children: [
          OutlinedButton(
            onPressed: !_editable
                ? null
                : () => _run(() async {
                    _low = null;
                    _gains = null;
                    _low = await _service!.captureReference('low-reference');
                  }),
            child: Text(
              _low == null
                  ? '1. 采集低温参考（100 帧）'
                  : '重新采集低温 · 均值 ${_low!.average.toStringAsFixed(1)}',
            ),
          ),
          OutlinedButton(
            onPressed: !_editable
                ? null
                : () => _run(() async {
                    _high = null;
                    _gains = null;
                    _high = await _service!.captureReference('high-reference');
                  }),
            child: Text(
              _high == null
                  ? '2. 采集高温参考（100 帧）'
                  : '重新采集高温 · 均值 ${_high!.average.toStringAsFixed(1)}',
            ),
          ),
          FilledButton.tonal(
            onPressed: !_editable || _low == null || _high == null
                ? null
                : () => _run(() async {
                    _gains = _service!.calculateNuc(_low!, _high!);
                    _message = '增益计算完成，请检查预览并选择目标 K 图';
                  }),
            child: const Text('3. 计算并预览'),
          ),
        ],
      ),
      if (_low != null) Text('低温帧均值波动：${_range(_low!.frameMeans)} AD'),
      if (_high != null) Text('高温帧均值波动：${_range(_high!.frameMeans)} AD'),
      if (_gains != null) ...[
        const SizedBox(height: 16),
        Text(
          'Q13 增益范围 ${_gains!.reduce(math.min)}–${_gains!.reduce(math.max)}，8192 表示 1 倍',
        ),
        _plane(
          _gains!.map((v) => v.toDouble()).toList(),
          const {},
          interactive: false,
        ),
        const SizedBox(height: 12),
        DropdownButton<int>(
          value: _map,
          items: List.generate(
            _service!.mapCount,
            (i) => DropdownMenuItem(value: i, child: Text('K 图 $i')),
          ),
          onChanged: !_editable ? null : (v) => setState(() => _map = v!),
        ),
        FilledButton(
          onPressed: _editable ? _writeNuc : null,
          child: const Text('4. 写入所选 K 图并校验'),
        ),
      ],
    ],
  );

  Widget _badContent() {
    final service = _service;
    if (service?.baseline != null &&
        !identical(service!.baseline, _existingBaseline)) {
      _existingBaseline = service.baseline;
      _existingPoints = existingBadPixels(service.baseline!, service.mapCount);
    }
    final existing = _existingPoints;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const Text(
          '采集 24 张关快门帧，检测持续性空间异常。响应检测另采集 24 张开快门帧，请对准稳定均匀目标，避免将场景边缘识别为坏点。默认先修复已有标记位置。点击图像或候选坐标选择写入位置。坐标为模组原始坐标，Y 从 2 开始。',
        ),
        Text('已有坏点：${existing.length} 个位置 · ${service?.mapCount ?? 0} 张 K 图'),
        CheckboxListTile(
          contentPadding: EdgeInsets.zero,
          title: const Text('忽略已有坏点预修复'),
          value: _ignoreExisting,
          onChanged: !_editable
              ? null
              : (v) => setState(() => _ignoreExisting = v!),
        ),
        CheckboxListTile(
          contentPadding: EdgeInsets.zero,
          title: const Text('同时检测开快门响应异常（请对准均匀目标）'),
          value: _responseCheck,
          onChanged: !_editable
              ? null
              : (v) => setState(() => _responseCheck = v!),
        ),
        Wrap(
          spacing: 12,
          runSpacing: 12,
          children: [
            FilledButton.tonal(
              onPressed: !_editable
                  ? null
                  : () => _run(() async {
                      _detection = null;
                      _selected.clear();
                      _detection = await service!.detect(
                        ignoreExisting: _ignoreExisting,
                        responseCheck: _responseCheck,
                      );
                      _selected.addAll(
                        _detection!.points.where(
                          (i) =>
                              flaggedMaps(
                                service.baseline!,
                                service.mapCount,
                                i,
                              ) <
                              service.mapCount,
                        ),
                      );
                      _message = '检测完成：${_detection!.points.length} 个候选，请审核后写入';
                    }),
              child: const Text('采集并检测坏点'),
            ),
            OutlinedButton(
              onPressed: !_editable || existing.isEmpty
                  ? null
                  : () => _writeBad(clear: true),
              child: const Text('清除已有坏点标记…'),
            ),
          ],
        ),
        if (_detection != null) ...[
          const SizedBox(height: 12),
          Text(
            '阈值 ${_detection!.threshold.toStringAsFixed(2)} AD · 持续率 ≥75% · 红色为选中位置',
          ),
          if (_detection!.responseThreshold != null)
            Text(
              '响应阈值 ${_detection!.responseThreshold!.toStringAsFixed(2)} AD · 响应候选按异常强度最多保留 200 个',
            ),
          _plane(_detection!.preview, _selected, interactive: _editable),
          const SizedBox(height: 12),
          Text('已选择 ${_selected.length} 个位置'),
          SizedBox(
            height: 150,
            child: SingleChildScrollView(
              child: Wrap(
                spacing: 6,
                runSpacing: 6,
                children: (_detection!.points.toList()..sort()).map((i) {
                  final marked = flaggedMaps(
                    service!.baseline!,
                    service.mapCount,
                    i,
                  );
                  return FilterChip(
                    label: Text(
                      '(${i % 120}, ${i ~/ 120}) · $marked/${service.mapCount}',
                    ),
                    selected: _selected.contains(i),
                    onSelected: !_editable || marked == service.mapCount
                        ? null
                        : (value) => setState(() {
                            if (value) {
                              _selected.add(i);
                            } else {
                              _selected.remove(i);
                            }
                          }),
                  );
                }).toList(),
              ),
            ),
          ),
        ],
        const SizedBox(height: 12),
        Row(
          children: [
            SizedBox(
              width: 180,
              child: TextField(
                controller: _coordinates,
                enabled: _editable,
                decoration: const InputDecoration(
                  labelText: '手动坐标 x,y',
                  hintText: '60,46',
                ),
              ),
            ),
            TextButton(
              onPressed: !_editable
                  ? null
                  : () {
                      final parts = _coordinates.text
                          .split(RegExp(r'[,，\s]+'))
                          .map(int.tryParse)
                          .toList();
                      if (parts.length != 2 ||
                          parts.any((v) => v == null) ||
                          parts[0]! < 0 ||
                          parts[0]! > 119 ||
                          parts[1]! < 2 ||
                          parts[1]! > 91) {
                        setState(() => _error = '坐标范围：X 0–119，Y 2–91');
                        return;
                      }
                      setState(() {
                        _selected.add(parts[1]! * 120 + parts[0]!);
                        _error = '';
                      });
                    },
              child: const Text('添加'),
            ),
            TextButton(
              onPressed: _editable ? () => setState(_selected.clear) : null,
              child: const Text('清空选择'),
            ),
          ],
        ),
        Text(
          '选中坐标：${(_selected.toList()..sort()).map((i) => "(${i % 120},${i ~/ 120})").join(" ")}',
        ),
        const SizedBox(height: 12),
        FilledButton(
          onPressed: !_editable || _selected.isEmpty ? null : () => _writeBad(),
          child: Text('写入 ${_selected.length} 个位置并校验'),
        ),
      ],
    );
  }

  String _range(List<double> values) =>
      '${values.reduce(math.min).toStringAsFixed(1)}–${values.reduce(math.max).toStringAsFixed(1)}';
  Widget _plane(
    List<double> values,
    Set<int> points, {
    required bool interactive,
  }) => ConstrainedBox(
    constraints: const BoxConstraints(maxWidth: 600),
    child: AspectRatio(
      aspectRatio: 120 / 90,
      child: LayoutBuilder(
        builder: (context, constraints) => GestureDetector(
          onTapDown: !interactive
              ? null
              : (event) {
                  final x =
                      (event.localPosition.dx / constraints.maxWidth * 120)
                          .floor()
                          .clamp(0, 119);
                  final y =
                      (event.localPosition.dy / constraints.maxHeight * 90)
                          .floor()
                          .clamp(0, 89) +
                      2;
                  final index = y * 120 + x;
                  setState(() {
                    if (!_selected.add(index)) _selected.remove(index);
                  });
                },
          child: CustomPaint(
            painter: _CalibrationPlane(values, Set.of(points)),
          ),
        ),
      ),
    ),
  );

  @override
  Widget build(BuildContext context) => PopScope(
    canPop: _canPop,
    onPopInvokedWithResult: (didPop, result) {
      if (!didPop) unawaited(_finish());
    },
    child: Scaffold(
      appBar: AppBar(
        title: Text('星象 · ${_nuc ? 'NUC 两点校正' : '坏点校正'}'),
        leading: IconButton(
          onPressed: _closing || _service?.writing == true ? null : _finish,
          icon: const Icon(Icons.arrow_back),
        ),
      ),
      body: SingleChildScrollView(
        padding: const EdgeInsets.all(24),
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 960),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text(
                  'USB 校准独占中 · 实时热像已暂停',
                  style: TextStyle(fontWeight: FontWeight.bold),
                ),
                const SizedBox(height: 8),
                Text(_message),
                if (_busy || _closing)
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 12),
                    child: LinearProgressIndicator(value: _progress),
                  ),
                if (_error.isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 12),
                    child: SelectableText(
                      _error,
                      style: TextStyle(
                        color: Theme.of(context).colorScheme.error,
                      ),
                    ),
                  ),
                if (_service?.backupPath != null)
                  SelectableText(
                    '原始备份：${_service!.backupPath}',
                    style: Theme.of(context).textTheme.bodySmall,
                  ),
                const SizedBox(height: 20),
                if (_service != null) (_nuc ? _nucContent() : _badContent()),
                const SizedBox(height: 24),
                Wrap(
                  spacing: 12,
                  children: [
                    if (_busy && _service != null && !_service!.writing)
                      TextButton(
                        onPressed: _service!.cancel,
                        child: const Text('取消采集'),
                      ),
                    OutlinedButton(
                      onPressed: _closing || _service?.writing == true
                          ? null
                          : _finish,
                      child: Text(
                        _error.startsWith('恢复失败') ? '重试恢复并退出' : '退出校准并恢复热像',
                      ),
                    ),
                  ],
                ),
                const Text('设备中键或触摸也可退出。已发送的校准写入不会因此撤销；写入过程中请等待回读校验完成。'),
              ],
            ),
          ),
        ),
      ),
    ),
  );

  @override
  void dispose() {
    widget.device.removeListener(_deviceChanged);
    _coordinates.dispose();
    super.dispose();
  }
}

class _CalibrationPlane extends CustomPainter {
  _CalibrationPlane(this.values, this.points);
  final List<double> values;
  final Set<int> points;
  @override
  void paint(Canvas canvas, Size size) {
    final low = values.reduce(math.min), high = values.reduce(math.max);
    final scale = high == low ? 0.0 : 255 / (high - low);
    final dx = size.width / 120, dy = size.height / 90;
    final paint = Paint()..isAntiAlias = false;
    for (var i = 0; i < values.length; i++) {
      final gray = high == low
          ? 128
          : ((values[i] - low) * scale).round().clamp(0, 255);
      paint.color = Color.fromARGB(255, gray, gray, gray);
      canvas.drawRect(
        Rect.fromLTWH(i % 120 * dx, i ~/ 120 * dy, dx + 0.2, dy + 0.2),
        paint,
      );
    }
    paint
      ..color = Colors.red
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.5;
    for (final i in points) {
      canvas.drawCircle(
        Offset((i % 120 + 0.5) * dx, (i ~/ 120 - 2 + 0.5) * dy),
        math.max(3, dx),
        paint,
      );
    }
  }

  @override
  bool shouldRepaint(covariant _CalibrationPlane old) =>
      !identical(values, old.values) || !setEquals(points, old.points);
}
